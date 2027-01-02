package voidengine

import "core:fmt"
import "core:os"
import "core:strings"
import "core:dynlib"
import "core:time"
import "core:math/rand"
import "core:math/linalg"
import SDL "vendor:sdl2"
import MIX "vendor:sdl2/mixer"

// ============================================================================
// Engine Configuration
// ============================================================================
EngineConfig :: struct {
    title: string,
    width: i32,
    height: i32,
    target_fps: f64,
    enable_hot_reload: bool,
    asset_path: string,
    // Wayland app_id / desktop-file id (for taskbar icon association); may be empty
    app_id: string,
    // Linux shared library path for hot reload
    game_so_path: string,
    // OpenGL 3.3 core mode (unlocks the gl3d renderer: lit/normal-mapped 3D
    // billboards, HDR + bloom). When true, no SDL_Renderer is created and
    // render callbacks receive nil for the renderer argument.
    use_opengl: bool,
    gl_vsync:   i32, // 0 = off, anything else = on
    // Ask for an OpenGL 4.6 core context first (compute shaders, SSBOs: the
    // clustered lights in gl3d_lights.odin); falls back to 3.3 core when the
    // driver refuses. gl3d_gl_version() reports what was created.
    gl_prefer_46: bool,
    // Vulkan mode (unlocks the vk3d renderer, same feature set as gl3d).
    // Game code is responsible for initializing vk3d against engine.window.
    use_vulkan: bool,
    // Hot reload: keep each replaced game library mapped instead of unloading
    // it, so strings and procs the game state still points at stay valid
    // until the new code has re-bound them (a few MB per reload; dev builds).
    hot_reload_keep_old: bool,
    // Key that shows / hides the profiler overlay (profiler.odin); UNKNOWN =
    // F10. VOID_PROFILE=1 in the environment starts with it on.
    profiler_key: SDL.Scancode,
    // engine_run frees context.temp_allocator at the end of every frame. Set
    // this for a game that keeps temp-allocated data from one frame to the
    // next and frees it itself.
    keep_frame_temp: bool,
}

// ============================================================================
// Main Engine Struct
// ============================================================================
Engine :: struct {
    config: EngineConfig,
    profiler: ^Profiler, // shared with a hot-reloaded game library
    window: ^SDL.Window,
    renderer: ^SDL.Renderer,
    running: bool,
    delta_time: f64,
    last_frame_time: f64,
    
    // Subsystems
    input: InputState,
    scene: SceneManager,
    audio: AudioEngine,
    textures: TextureManager,
    
    // OpenGL (when config.use_opengl)
    gl_context: SDL.GLContext,
    gl_enabled: bool,
    // Vulkan (when config.use_vulkan; context owned by game code)
    vk_enabled: bool,
    
    // Hot reload
    game_dll: dynlib.Library,
    game_api: GameAPI,
    last_dll_write_time: time.Time,
    
    // Frame timing
    accumulator: f64,
    fixed_timestep: f64,
    
    // User data pointer for game state (avoids global state)
    user_data: rawptr,

    // Game libraries replaced by a reload but kept mapped (config.hot_reload_keep_old)
    old_game_dlls: [dynamic]dynlib.Library,
    // Reloads done since start (game code can show it)
    hot_reloads: int,
    // Set by game code or tools to load this library on the next frame instead
    // of waiting for game_so_path to change (cleared when taken). Needs
    // config.enable_hot_reload.
    hot_reload_request: string,
}

// ============================================================================
// Game API for Hot-Reloadable Game Code
// ============================================================================
GameAPI :: struct {
    init: proc(^Engine),
    update: proc(^Engine, f64),
    render: proc(^Engine, ^SDL.Renderer),
    shutdown: proc(^Engine),
    handle_event: proc(^Engine, ^SDL.Event) -> bool,
    // State-preserving reload (optional, both or neither):
    //   game_memory_size() -> int   size of the game's state block, which
    //                               lives in engine.user_data (host-owned heap)
    //   game_hot_reloaded(^Engine)  called on the NEW code instead of
    //                               shutdown + init when the size is unchanged
    memory_size: proc() -> int,
    hot_reloaded: proc(^Engine),
}

Hot_Reload_Plan :: enum { Restart, Preserve }

// State survives a reload only when both libraries opt in and the state
// layout size is unchanged; otherwise the old code shuts down and the new
// code starts fresh (a changed struct would read garbage).
hot_reload_plan :: proc(old_api, new_api: GameAPI, has_old: bool) -> Hot_Reload_Plan {
    if !has_old || old_api.memory_size == nil || new_api.memory_size == nil || new_api.hot_reloaded == nil {
        return .Restart
    }
    return old_api.memory_size() == new_api.memory_size() ? .Preserve : .Restart
}

// ============================================================================
// Input State Tracking
// ============================================================================
InputState :: struct {
    keys: [512]bool,
    keys_prev: [512]bool,
    mouse_x: i32,
    mouse_y: i32,
    mouse_dx: i32,
    mouse_dy: i32,
    mouse_buttons: [8]bool,
    mouse_buttons_prev: [8]bool,
    // gamepad (first connected controller, hot-polled each frame)
    pad: ^SDL.GameController,
    pad_buttons: [15]bool,
    pad_prev: [15]bool,
    pad_lx: f32,
    pad_ly: f32,
    // every pad axis, -1..1 (triggers 0..1), no deadzone: SDL.GameControllerAxis order
    pad_axes: [6]f32,
    pad_axes_prev: [6]f32,
    // mouse wheel this frame, in notches (positive = up / away from the player)
    wheel: f32,
    // every connected pad by slot (input_players.odin): local multiplayer reads
    // one slot per player; the pad / pad_* fields above mirror the first
    // connected slot. Hot-plug fills and frees slots (CONTROLLERDEVICEADDED /
    // REMOVED); pads_changed is set on the frame one comes or goes.
    pads: [INPUT_MAX_PADS]Input_Pad,
    pads_changed: bool,
    pad_serial: u32, // counts pad connections (Input_Pad.serial)
    // touch fingers this frame (input_touch.odin): SDL finger events, or the
    // mouse acting as a finger when touch_from_mouse is set
    touch: Input_Touch,
}

// ============================================================================
// Scene Management
// ============================================================================
SceneManager :: struct {
    current_scene: ^Scene,
    scenes: [dynamic]^Scene,
    transition_active: bool,
    transition_time: f64,
}

Scene :: struct {
    name: string,
    init: proc(^Scene),
    update: proc(^Scene, f64),
    render: proc(^Scene, ^SDL.Renderer),
    shutdown: proc(^Scene),
    entities: [dynamic]^Entity,
    engine: ^Engine,
}

// ============================================================================
// Entity-Component-System (ECS)
// The original per-entity component map, kept for code that uses it (the
// shmup example). New games use Ent_World (entity.odin, docs/ENTITIES.md).
// ============================================================================
Entity :: struct {
    id: u64,
    active: bool,
    components: map[typeid]rawptr,
}

// --- Common Components ---

// 2D position, rotation, and scale
Transform :: struct {
    position: linalg.Vector2f32,
    rotation: f32,       // radians
    scale: linalg.Vector2f32,
}

// Sprite rendering info.
// If texture is nil the sprite renders as a filled colored rect.
// color doubles as RGBA modulation for textured sprites.
Sprite :: struct {
    color: SDL.Color,
    width: i32,
    height: i32,
    texture: ^SDL.Texture,
    flip: SDL.RendererFlip,
}

// 2D linear velocity
Velocity :: struct {
    linear: linalg.Vector2f32,
    angular: f32,
}

// Axis-aligned bounding box collider
Collider :: struct {
    width: f32,
    height: f32,
    offset: linalg.Vector2f32,  // offset from transform position
    layer: CollisionLayer,
    mask: CollisionMask,
}

CollisionLayer :: enum {
    None,
    Player,
    PlayerBullet,
    Enemy,
    EnemyBullet,
    PowerUp,
    Wall,
}

CollisionMask :: bit_set[CollisionLayer]

// ============================================================================
// Audio Engine (SDL_mixer)
// ============================================================================
AudioEngine :: struct {
    initialized: bool,
    master_volume: f32,
    sfx_volume: f32,
    // Loaded sounds and music
    sounds: map[string]^MIX.Chunk,
    music: map[string]^MIX.Music,
    // Current music track
    current_music: ^MIX.Music,
}

// ============================================================================
// Engine Initialization
// ============================================================================
engine_init :: proc(config: EngineConfig) -> ^Engine {
    report_install_hooks() // crash reports for every game (report.odin)
    engine := new(Engine)
    engine.config = config
    engine.profiler = new(Profiler)
    engine.profiler.enabled = true
    engine.profiler.overlay = len(os.get_env("VOID_PROFILE", context.temp_allocator)) > 0
    prof_active = engine.profiler
    engine.fixed_timestep = 1.0 / 60.0
    
    // Set the app id (Wayland app_id via sdl2-compat -> SDL3) so the window
    // associates with its .desktop entry on Linux. Must be set before SDL.Init.
    if config.app_id != "" {
        SDL.SetHint("SDL_APP_ID", strings.clone_to_cstring(config.app_id))
    }

    // Initialize SDL
    if SDL.Init(SDL.INIT_VIDEO | SDL.INIT_AUDIO | SDL.INIT_TIMER | SDL.INIT_GAMECONTROLLER) != 0 {
        report_eprintln("SDL_Init failed:", SDL.GetError())
        os.exit(1)
    }
    
    // Create window
    window_flags := SDL.WINDOW_SHOWN | SDL.WINDOW_RESIZABLE
    if config.use_opengl {
        SDL.GL_SetAttribute(.CONTEXT_MAJOR_VERSION, config.gl_prefer_46 ? 4 : 3)
        SDL.GL_SetAttribute(.CONTEXT_MINOR_VERSION, config.gl_prefer_46 ? 6 : 3)
        SDL.GL_SetAttribute(.CONTEXT_PROFILE_MASK, i32(SDL.GLprofile.CORE))
        SDL.GL_SetAttribute(.DOUBLEBUFFER, 1)
        SDL.GL_SetAttribute(.DEPTH_SIZE, 24)
        window_flags |= SDL.WINDOW_OPENGL
    } else if config.use_vulkan {
        window_flags |= SDL.WINDOW_VULKAN
    }
    engine.window = SDL.CreateWindow(
        strings.clone_to_cstring(config.title),
        SDL.WINDOWPOS_CENTERED,
        SDL.WINDOWPOS_CENTERED,
        config.width,
        config.height,
        window_flags,
    )
    if engine.window == nil {
        report_eprintln("SDL_CreateWindow failed:", SDL.GetError())
        os.exit(1)
    }
    
    if config.use_opengl {
        engine.gl_context = SDL.GL_CreateContext(engine.window)
        if engine.gl_context == nil && config.gl_prefer_46 {
            report_eprintln("OpenGL 4.6 context refused; falling back to 3.3 core:", SDL.GetError())
            SDL.GL_SetAttribute(.CONTEXT_MAJOR_VERSION, 3)
            SDL.GL_SetAttribute(.CONTEXT_MINOR_VERSION, 3)
            engine.gl_context = SDL.GL_CreateContext(engine.window)
        }
        if engine.gl_context == nil {
            report_eprintln("SDL_GL_CreateContext failed:", SDL.GetError())
            os.exit(1)
        }
        SDL.GL_MakeCurrent(engine.window, engine.gl_context)
        SDL.GL_SetSwapInterval(config.gl_vsync == 0 ? 0 : 1)
        gl3d_gl46_opt_in = config.gl_prefer_46
        gl3d_load_gl_procs()
        engine.gl_enabled = true
    } else if config.use_vulkan {
        engine.vk_enabled = true
    }
    
    // Create renderer (2D/SDL mode only; gl3d/vk3d games render via GPU APIs)
    if !engine.gl_enabled && !engine.vk_enabled {
        engine.renderer = SDL.CreateRenderer(
            engine.window,
            -1,
            SDL.RENDERER_ACCELERATED | SDL.RENDERER_PRESENTVSYNC,
        )
        if engine.renderer == nil {
            report_eprintln("SDL_CreateRenderer failed:", SDL.GetError())
            os.exit(1)
        }
        // GPU line of crash / bug reports (report.odin): the SDL renderer, and
        // the GL strings when SDL renders through OpenGL
        rinfo: SDL.RendererInfo
        if SDL.GetRendererInfo(engine.renderer, &rinfo) == 0 {
            rname := string(rinfo.name)
            if rname == "opengl" || rname == "opengles2" {
                report_gpu_from_sdl_gl()
            }
            report_set_gpu(len(report_gpu()) > 0 ? fmt.tprintf("%s (SDL renderer %s)", report_gpu(), rname) : fmt.tprintf("SDL renderer %s", rname))
        }

        // Enable alpha blending so draw_rect alpha (HUD panels, overlays,
        // particles) actually blends instead of rendering opaque.
        SDL.SetRenderDrawBlendMode(engine.renderer, .BLEND)
    }
    
    // Initialize input
    engine.input = InputState{}

    // every connected gamepad into a slot (the first is also input.pad);
    // later ones arrive as CONTROLLERDEVICEADDED (input_pads_event)
    for i in 0 ..< SDL.NumJoysticks() {
        if SDL.IsGameController(i) { input_pads_open(&engine.input, i) }
    }
    
    // Initialize scene manager
    engine.scene = SceneManager{
        scenes = make([dynamic]^Scene),
    }
    
    // Initialize audio
    audio_init(&engine.audio)
    
    // Initialize texture manager
    texture_manager_init(&engine.textures, engine.renderer)
    
    engine.running = true
    engine.last_frame_time = f64(time.now()._nsec) / 1e9
    
    report_println("VoidEngine initialized")
    report_println("   Resolution:", config.width, "x", config.height)
    report_println("   Hot reload:", config.enable_hot_reload)
    
    return engine
}

// ============================================================================
// Engine Shutdown
// ============================================================================
engine_shutdown :: proc(engine: ^Engine) {
    if engine.game_api.shutdown != nil {
        engine.game_api.shutdown(engine)
    }
    if engine.profiler != nil {
        if len(os.get_env("VOID_PROFILE", context.temp_allocator)) > 0 { fmt.print(prof_summary()) }
        if engine.profiler.ui_ready { ui_destroy(&engine.profiler.ui) }
        if prof_active == engine.profiler { prof_active = nil }
        free(engine.profiler)
        engine.profiler = nil
    }
    
    if engine.game_dll != nil {
        dynlib.unload_library(engine.game_dll)
    }
    for lib in engine.old_game_dlls { dynlib.unload_library(lib) }
    delete(engine.old_game_dlls)
    
    audio_shutdown(&engine.audio)
    
    // Tear down all scenes (frees entities, components, scene structs)
    for len(engine.scene.scenes) > 0 {
        scene_destroy(engine.scene.scenes[len(engine.scene.scenes) - 1])
    }
    delete(engine.scene.scenes)
    
    texture_manager_shutdown(&engine.textures)
    
    if engine.gl_enabled {
        SDL.GL_DeleteContext(engine.gl_context)
    } else {
        SDL.DestroyRenderer(engine.renderer)
    }
    SDL.DestroyWindow(engine.window)
    SDL.Quit()
    
    free(engine)
    report_println("VoidEngine shutdown complete")
    report_exit() // VOIDENGINE_REPORT=1: one report at normal exit (report.odin)
}

// ============================================================================
// Main Game Loop
// ============================================================================
engine_run :: proc(engine: ^Engine) {
    event: SDL.Event

    if engine.game_api.init != nil {
        engine.game_api.init(engine)
    }

    audio_check_frame := 0
    for engine.running {
        audio_check_frame += 1
        audio_check_maybe_run(engine, audio_check_frame) // VOIDENGINE_AUDIO_CHECK (audio_check.odin)
        prof_frame()
        prof_begin("events")
        // Calculate delta time
        current_time := f64(time.now()._nsec) / 1e9
        engine.delta_time = current_time - engine.last_frame_time
        engine.last_frame_time = current_time
        
        // Cap delta time to prevent spiral of death
        if engine.delta_time > 0.25 {
            engine.delta_time = 0.25
        }
        
        // Process input
        input_update_prev_state(&engine.input)
        input_poll_pad(&engine.input)
        
        for SDL.PollEvent(&event) {
            if event.type == SDL.EventType.QUIT {
                engine.running = false
            }
            
            input_process_event(&engine.input, &event)
            if event.type == .KEYDOWN && event.key.repeat == 0 && engine.profiler != nil {
                key := engine.config.profiler_key != .UNKNOWN ? engine.config.profiler_key : .F10
                if event.key.keysym.scancode == key { engine.profiler.overlay = !engine.profiler.overlay }
            }
            
            // Pass to game code
            if engine.game_api.handle_event != nil {
                if !engine.game_api.handle_event(engine, &event) {
                    engine.running = false
                }
            }
        }
        
        // Hot reload check
        if engine.config.enable_hot_reload {
            engine_check_hot_reload(engine)
        }
        
        prof_end() // events
        // Fixed timestep update
        prof_begin("update")
        engine.accumulator += engine.delta_time
        for engine.accumulator >= engine.fixed_timestep {
            if engine.game_api.update != nil {
                engine.game_api.update(engine, engine.fixed_timestep)
            }
            
            if engine.scene.current_scene != nil && engine.scene.current_scene.update != nil {
                engine.scene.current_scene.update(engine.scene.current_scene, engine.fixed_timestep)
            }
            
            engine.accumulator -= engine.fixed_timestep
        }
        prof_end() // update
        
        // Render (gl3d / vk3d draw the profiler overlay with the game's UI)
        prof_begin("render")
        if engine.gl_enabled {
            // GL mode: game code renders via the gl3d module; engine only swaps.
            if engine.game_api.render != nil {
                engine.game_api.render(engine, nil)
            }
            prof_end()
            prof_begin("present")
            SDL.GL_SwapWindow(engine.window)
        } else if engine.vk_enabled {
            // Vulkan mode: game code renders AND presents via vk3d.
            if engine.game_api.render != nil {
                engine.game_api.render(engine, nil)
            }
            prof_end()
            prof_begin("present")
        } else {
            SDL.SetRenderDrawColor(engine.renderer, 20, 20, 30, 255)
            SDL.RenderClear(engine.renderer)
            
            if engine.game_api.render != nil {
                engine.game_api.render(engine, engine.renderer)
            }
            
            if engine.scene.current_scene != nil && engine.scene.current_scene.render != nil {
                engine.scene.current_scene.render(engine.scene.current_scene, engine.renderer)
            }
            engine_draw_profiler_sdl(engine.renderer)
            prof_end()
            prof_begin("present")
            
            SDL.RenderPresent(engine.renderer)
        }
        prof_end() // present

        // Per-frame scratch memory (context.temp_allocator: tprintf, temp
        // slices in the renderers and the UI) ends with the frame. Without
        // this a game that never frees it grows by tens of KB every frame.
        if !engine.config.keep_frame_temp { free_all(context.temp_allocator) }

        // Frame rate limiting
        frame_time := f64(time.now()._nsec) / 1e9 - current_time
        target_frame_time := 1.0 / engine.config.target_fps
        if frame_time < target_frame_time {
            sleep_time := target_frame_time - frame_time
            time.sleep(time.Duration(sleep_time * 1e9))
        }
    }
}

// ============================================================================
// Input Helpers
// ============================================================================
input_update_prev_state :: proc(input: ^InputState) {
    input.keys_prev = input.keys
    input.mouse_buttons_prev = input.mouse_buttons
    input.mouse_dx = 0
    input.mouse_dy = 0
    input.wheel = 0
    input.pad_prev = input.pad_buttons
    input.pad_axes_prev = input.pad_axes
    for &p in input.pads { p.prev = p.buttons; p.axes_prev = p.axes }
    input.pads_changed = false
    input_touch_frame(&input.touch)
}

PAD_DEADZONE :: 0.25

// hot-poll the pad once per frame (call after input_update_prev_state)
input_poll_pad :: proc(input: ^InputState) {
    input_pads_poll(input)
    if input.pad == nil do return
    for b in 0 ..< 15 {
        input.pad_buttons[b] = SDL.GameControllerGetButton(input.pad, SDL.GameControllerButton(b)) != 0
    }
    DEAD :: 8000
    ax := SDL.GameControllerGetAxis(input.pad, .LEFTX)
    ay := SDL.GameControllerGetAxis(input.pad, .LEFTY)
    input.pad_lx = abs(i32(ax)) > DEAD ? f32(ax) / 32767 : 0
    input.pad_ly = abs(i32(ay)) > DEAD ? f32(ay) / 32767 : 0
    for a in 0 ..< len(input.pad_axes) {
        input.pad_axes[a] = clamp(f32(SDL.GameControllerGetAxis(input.pad, SDL.GameControllerAxis(a))) / 32767, -1, 1)
    }
}

input_pad_held :: proc(input: ^InputState, button: SDL.GameControllerButton) -> bool {
    idx := int(button)
    if idx < 0 || idx >= 15 do return false
    return input.pad_buttons[idx]
}

input_pad_pressed :: proc(input: ^InputState, button: SDL.GameControllerButton) -> bool {
    idx := int(button)
    if idx < 0 || idx >= 15 do return false
    return input.pad_buttons[idx] && !input.pad_prev[idx]
}

input_pad_move :: proc(input: ^InputState) -> (x, y: f32) {
    return input.pad_lx, input.pad_ly
}

input_process_event :: proc(input: ^InputState, event: ^SDL.Event) {
    input_pads_event(input, event)  // hot-plug (input_players.odin)
    input_touch_event(input, event) // fingers, mouse as a finger (input_touch.odin)
    #partial switch event.type {
    case SDL.EventType.KEYDOWN:
        if u32(event.key.keysym.scancode) < u32(SDL.NUM_SCANCODES) {
            input.keys[event.key.keysym.scancode] = true
        }
    case SDL.EventType.KEYUP:
        if u32(event.key.keysym.scancode) < u32(SDL.NUM_SCANCODES) {
            input.keys[event.key.keysym.scancode] = false
        }
    case SDL.EventType.MOUSEMOTION: // several motion events can arrive in one frame
        input.mouse_dx += event.motion.xrel
        input.mouse_dy += event.motion.yrel
        input.mouse_x = event.motion.x
        input.mouse_y = event.motion.y
    case SDL.EventType.MOUSEBUTTONDOWN:
        if event.button.button < 8 {
            input.mouse_buttons[event.button.button] = true
        }
    case SDL.EventType.MOUSEBUTTONUP:
        if event.button.button < 8 {
            input.mouse_buttons[event.button.button] = false
        }
    case SDL.EventType.MOUSEWHEEL:
        y := f32(event.wheel.y)
        if event.wheel.direction == u32(SDL.MouseWheelDirection.FLIPPED) { y = -y }
        input.wheel += y
    }
}

input_is_key_pressed :: proc(input: ^InputState, scancode: SDL.Scancode) -> bool {
    idx := int(scancode)
    if idx < 0 || idx >= 512 {
        return false
    }
    return input.keys[idx] && !input.keys_prev[idx]
}

input_is_key_held :: proc(input: ^InputState, scancode: SDL.Scancode) -> bool {
    idx := int(scancode)
    if idx < 0 || idx >= 512 {
        return false
    }
    return input.keys[idx]
}

input_is_mouse_pressed :: proc(input: ^InputState, button: u8) -> bool {
    if button >= 8 {
        return false
    }
    return input.mouse_buttons[button] && !input.mouse_buttons_prev[button]
}

// ============================================================================
// Hot Reload System (Linux .so)
// ============================================================================
engine_check_hot_reload :: proc(engine: ^Engine) {
    if len(engine.hot_reload_request) > 0 {
        path := engine.hot_reload_request
        engine.hot_reload_request = ""
        engine_reload_game_code(engine, path)
        return
    }
    so_path := engine.config.game_so_path
    if so_path == "" {
        so_path = strings.concatenate({engine.config.asset_path, "/game.so"})
    }
    defer if engine.config.game_so_path == "" { delete(so_path) }
    
    if os.exists(so_path) {
        mod_time, err := os.modification_time_by_path(so_path)
        if err == nil && mod_time != engine.last_dll_write_time {
            engine.last_dll_write_time = mod_time
            engine_reload_game_code(engine, so_path)
        }
    }
}

engine_reload_game_code :: proc(engine: ^Engine, so_path: string) {
    report_println("[Hot Reload] Reloading game code...")
    
    // Load the new library before touching the old one, so a half-written or
    // broken .so leaves the running game code in place instead of leaving
    // game_api pointing into an unloaded library. Each reload copies to a
    // fresh temp path: dlopen on a path that is still loaded returns the old
    // handle.
    temp_path := fmt.aprintf("%s.%d.tmp", so_path, time.to_unix_nanoseconds(time.now()))
    defer delete(temp_path)
    
    copy_ok := copy_file(so_path, temp_path)
    if !copy_ok {
        os.remove(temp_path)
        report_eprintln("[Hot Reload] Failed to copy .so to temp path; keeping the current game code")
        return
    }
    
    lib, ok := dynlib.load_library(temp_path)
    // The mapping stays valid after unlink on Linux, so temp copies don't pile up.
    os.remove(temp_path)
    if !ok {
        report_eprintln("[Hot Reload] Failed to load game .so:", dynlib.last_error(), "- keeping the current game code")
        return
    }
    
    // Load symbols individually via dynlib.symbol_address
    api := GameAPI{}
    
    if sym, found := dynlib.symbol_address(lib, "game_init"); found {
        api.init = (proc(^Engine))(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_update"); found {
        api.update = (proc(^Engine, f64))(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_render"); found {
        api.render = (proc(^Engine, ^SDL.Renderer))(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_shutdown"); found {
        api.shutdown = (proc(^Engine))(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_handle_event"); found {
        api.handle_event = (proc(^Engine, ^SDL.Event) -> bool)(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_memory_size"); found {
        api.memory_size = (proc() -> int)(sym)
    }
    if sym, found := dynlib.symbol_address(lib, "game_hot_reloaded"); found {
        api.hot_reloaded = (proc(^Engine))(sym)
    }
    plan := hot_reload_plan(engine.game_api, api, engine.game_dll != nil)
    
    // Swap: shut down and unload the old library only now that the new one loaded
    if engine.game_dll != nil {
        if plan == .Restart && engine.game_api.shutdown != nil {
            engine.game_api.shutdown(engine)
        }
        if engine.config.hot_reload_keep_old {
            append(&engine.old_game_dlls, engine.game_dll)
        } else {
            dynlib.unload_library(engine.game_dll)
        }
    }
    engine.game_dll = lib
    engine.game_api = api
    engine.hot_reloads += 1
    
    if plan == .Preserve {
        // same state layout: keep engine.user_data, let the new code re-bind
        api.hot_reloaded(engine)
        report_println("[Hot Reload] Game code reloaded, state preserved")
        return
    }
    if api.init != nil {
        api.init(engine)
    }
    
    report_println("[Hot Reload] Game code reloaded (state reset)")
}

// Game code built as a library (hot reload) carries its own copy of the
// engine package, so engine state that lives in package variables starts
// empty there. Call this first in game_init and game_hot_reloaded of a game
// library: it loads the OpenGL entry points into this copy and takes the
// context options from the host. Harmless in a normal (static) build.
// Asset packs are not shared: hot reload is for development with loose files.
engine_game_module_attach :: proc(engine: ^Engine) {
    prof_active = engine.profiler // the library's scopes go to the host's profiler
    if engine.gl_enabled {
        gl3d_gl46_opt_in = engine.config.gl_prefer_46
        gl3d_load_gl_procs()
    }
}

// The profiler overlay on the 2D path, in window pixels whatever logical size
// the game renders at (games with their own loop call it before presenting).
engine_draw_profiler_sdl :: proc(renderer: ^SDL.Renderer) {
    p := prof_get()
    if !p.overlay || renderer == nil { return }
    lw, lh: i32
    sx, sy: f32
    SDL.RenderGetLogicalSize(renderer, &lw, &lh)
    SDL.RenderGetScale(renderer, &sx, &sy)
    ow, oh: i32
    SDL.GetRendererOutputSize(renderer, &ow, &oh)
    SDL.RenderSetLogicalSize(renderer, 0, 0)
    SDL.RenderSetScale(renderer, 1, 1)
    ui_draw_sdl(prof_overlay_cmds({f32(ow), f32(oh)}), renderer)
    if lw > 0 && lh > 0 { SDL.RenderSetLogicalSize(renderer, lw, lh) } else { SDL.RenderSetScale(renderer, sx, sy) }
}

// A game library loaded by hand (headless reload checks, tools): the file is
// copied to a unique temp path first, like engine_reload_game_code, so the
// same path can be loaded again after it is rebuilt.
Game_Lib :: struct {
    lib: dynlib.Library,
}

game_lib_load :: proc(path: string) -> (l: Game_Lib, ok: bool) {
    temp := fmt.tprintf("%s.%d.tmp", path, time.to_unix_nanoseconds(time.now()))
    if !copy_file(path, temp) { os.remove(temp); return {}, false }
    lib, loaded := dynlib.load_library(temp)
    os.remove(temp)
    if !loaded { return {}, false }
    return {lib}, true
}

// Address of an exported symbol (nil when missing).
game_lib_symbol :: proc(l: Game_Lib, name: string) -> rawptr {
    if l.lib == nil { return nil }
    sym, found := dynlib.symbol_address(l.lib, name)
    return found ? sym : nil
}

game_lib_unload :: proc(l: ^Game_Lib) {
    if l.lib != nil { dynlib.unload_library(l.lib) }
    l^ = {}
}

// Simple file copy helper for Linux
@(private)
copy_file :: proc(src, dst: string) -> bool {
    data, err_read := os.read_entire_file_from_path(src, context.temp_allocator)
    if err_read != nil {
        return false
    }
    
    err_write := os.write_entire_file_from_bytes(dst, data)
    return err_write == nil
}

// ============================================================================
// Scene Management Helpers
// ============================================================================
scene_create :: proc(engine: ^Engine, name: string) -> ^Scene {
    scene := new(Scene)
    scene.name = name
    scene.engine = engine
    scene.entities = make([dynamic]^Entity)
    append(&engine.scene.scenes, scene)
    return scene
}

scene_switch :: proc(engine: ^Engine, scene: ^Scene) {
    if engine.scene.current_scene != nil && engine.scene.current_scene.shutdown != nil {
        engine.scene.current_scene.shutdown(engine.scene.current_scene)
    }
    
    engine.scene.current_scene = scene
    
    if scene.init != nil {
        scene.init(scene)
    }
    
    report_println("Switched to scene:", scene.name)
}

// ============================================================================
// Entity Helpers
// ============================================================================
entity_create :: proc(scene: ^Scene) -> ^Entity {
    // Heap-allocated so the returned pointer stays valid forever —
    // appending more entities can never realloc-move existing ones.
    entity := new(Entity)
    entity.id = u64(len(scene.entities))
    entity.active = true
    entity.components = make(map[typeid]rawptr)
    append(&scene.entities, entity)
    return entity
}

// entity_add_component attaches a component to an entity.
// OWNERSHIP: the engine takes ownership of `component` — it must be
// heap-allocated (e.g. via `new(T)`) and will be freed by entity_destroy
// or scene_destroy. Do not free it yourself after adding.
entity_add_component :: proc(entity: ^Entity, $T: typeid, component: ^T) {
    entity.components[T] = component
}

entity_get_component :: proc(entity: ^Entity, $T: typeid) -> ^T {
    if ptr, ok := entity.components[T]; ok {
        return (^T)(ptr)
    }
    return nil
}

// entity_destroy frees all components owned by the entity, deletes the
// component map, and marks the entity inactive. The entity slot stays in
// scene.entities so existing pointers into the array remain stable.
// Safe to call multiple times.
entity_destroy :: proc(scene: ^Scene, entity: ^Entity) {
    if entity == nil || !entity.active {
        return
    }
    for _, component in entity.components {
        free(component)
    }
    delete(entity.components)
    entity.components = nil
    entity.active = false
}

// scene_cleanup destroys every entity and frees the entities array.
// Works for stack-allocated scenes (e.g. tests) — does NOT free the
// Scene struct itself or unregister it from the engine.
scene_cleanup :: proc(scene: ^Scene) {
    if scene == nil {
        return
    }
    for entity in scene.entities {
        entity_destroy(scene, entity)
        free(entity)
    }
    delete(scene.entities)
    scene.entities = nil
}

// scene_destroy fully tears down a scene created by scene_create:
// cleans up entities, unregisters from the engine, frees the Scene.
scene_destroy :: proc(scene: ^Scene) {
    if scene == nil {
        return
    }
    scene_cleanup(scene)
    if scene.engine != nil {
        for s, i in scene.engine.scene.scenes {
            if s == scene {
                unordered_remove(&scene.engine.scene.scenes, i)
                break
            }
        }
    }
    free(scene)
}

// ============================================================================
// Component Helpers
// ============================================================================
make_transform :: proc(x, y: f32) -> Transform {
    return Transform{
        position = {x, y},
        rotation = 0,
        scale = {1, 1},
    }
}

make_sprite :: proc(width, height: i32, color: SDL.Color) -> Sprite {
    return Sprite{
        width = width,
        height = height,
        color = color,
    }
}

make_velocity :: proc(vx, vy: f32) -> Velocity {
    return Velocity{
        linear = {vx, vy},
        angular = 0,
    }
}

make_collider :: proc(width, height: f32, layer: CollisionLayer, mask: CollisionMask) -> Collider {
    return Collider{
        width = width,
        height = height,
        offset = {0, 0},
        layer = layer,
        mask = mask,
    }
}

// ============================================================================
// 2D Physics / Collision System
// ============================================================================

// Update positions based on velocity
physics_update :: proc(scene: ^Scene, dt: f64) {
    dt_f32 := f32(dt)
    for entity in scene.entities {
        if !entity.active {
            continue
        }
        transform := entity_get_component(entity, Transform)
        velocity := entity_get_component(entity, Velocity)
        if transform != nil && velocity != nil {
            transform.position.x += velocity.linear.x * dt_f32
            transform.position.y += velocity.linear.y * dt_f32
            transform.rotation += velocity.angular * dt_f32
        }
    }
}

// Simple AABB collision check between two entities
entities_collide :: proc(a, b: ^Entity) -> bool {
    ta := entity_get_component(a, Transform)
    ca := entity_get_component(a, Collider)
    tb := entity_get_component(b, Transform)
    cb := entity_get_component(b, Collider)
    
    if ta == nil || ca == nil || tb == nil || cb == nil {
        return false
    }
    
    // Check layer mask
    if ca.layer not_in cb.mask && cb.layer not_in ca.mask {
        return false
    }
    
    ax := ta.position.x + ca.offset.x - ca.width / 2
    ay := ta.position.y + ca.offset.y - ca.height / 2
    aw := ca.width
    ah := ca.height
    
    bx := tb.position.x + cb.offset.x - cb.width / 2
    by := tb.position.y + cb.offset.y - cb.height / 2
    bw := cb.width
    bh := cb.height
    
    return ax < bx + bw && ax + aw > bx && ay < by + bh && ay + ah > by
}

// Get all colliding pairs in a scene
find_collisions :: proc(scene: ^Scene, allocator := context.allocator) -> [][2]^Entity {
    pairs := make([dynamic][2]^Entity, allocator)
    
    count := len(scene.entities)
    for i in 0..<count {
        a := scene.entities[i]
        if !a.active {
            continue
        }
        for j in i + 1..<count {
            b := scene.entities[j]
            if !b.active {
                continue
            }
            if entities_collide(a, b) {
                append(&pairs, [2]^Entity{a, b})
            }
        }
    }
    
    return pairs[:]
}

// Clamp an entity to screen bounds
clamp_to_screen :: proc(entity: ^Entity, screen_w, screen_h: i32) {
    transform := entity_get_component(entity, Transform)
    collider := entity_get_component(entity, Collider)
    if transform == nil {
        return
    }
    
    half_w: f32 = 0
    half_h: f32 = 0
    if collider != nil {
        half_w = collider.width / 2
        half_h = collider.height / 2
    }
    
    transform.position.x = clamp(transform.position.x, half_w, f32(screen_w) - half_w)
    transform.position.y = clamp(transform.position.y, half_h, f32(screen_h) - half_h)
}

// ============================================================================
// Audio Engine (SDL_mixer)
// ============================================================================

audio_init :: proc(audio: ^AudioEngine) {
    // Initialize SDL_mixer with standard frequency, stereo, 16-bit, 4096 chunk size
    if MIX.Init(MIX.INIT_MP3 | MIX.INIT_OGG) == 0 {
        report_println("MIX.Init warning:", MIX.GetError())
        // Non-fatal; we can still use WAV
    }
    
    // 1024-frame buffer (~23 ms at 44.1 kHz): footsteps and hits must land on
    // the frame they happen (4096 was ~93 ms late)
    if MIX.OpenAudio(44100, MIX.DEFAULT_FORMAT, 2, 1024) != 0 {
        report_eprintln("MIX.OpenAudio failed:", MIX.GetError())
        audio.initialized = false
        return
    }
    
    audio.initialized = true
    MIX.AllocateChannels(16) // headroom: SFX bursts can't steal loop-layer channels
    audio.master_volume = 1.0
    audio.sfx_volume = 1.0
    audio.sounds = make(map[string]^MIX.Chunk)
    audio.music = make(map[string]^MIX.Music)
    
    report_println("Audio engine initialized")
}

audio_shutdown :: proc(audio: ^AudioEngine) {
    if !audio.initialized {
        return
    }
    
    // Free all sounds
    for _, chunk in audio.sounds {
        MIX.FreeChunk(chunk)
    }
    delete(audio.sounds)
    
    // Free all music
    for _, music in audio.music {
        MIX.FreeMusic(music)
    }
    delete(audio.music)
    for b in audio_music_blobs { delete(b) }
    delete(audio_music_blobs)
    audio_music_blobs = nil
    
    MIX.CloseAudio()
    MIX.Quit()
    audio.initialized = false
    report_println("Audio engine shutdown")
}

audio_load_sound :: proc(audio: ^AudioEngine, name, path: string) -> bool {
    if !audio.initialized {
        return false
    }
    
    // through asset_read (packs or disk); the chunk keeps its own decoded copy
    bytes, rok := asset_read(path, context.temp_allocator)
    chunk := rok ? MIX.LoadWAV_RW(SDL.RWFromConstMem(raw_data(bytes), i32(len(bytes))), true) : nil
    if chunk == nil {
        report_eprintln("Failed to load sound:", path, "-", MIX.GetError())
        append(&audio_check_failed, strings.clone(path))
        return false
    }
    
    audio.sounds[name] = chunk
    return true
}

// Bytes of music loaded from memory (asset_read): SDL_mixer streams from them.
@(private = "package")
audio_music_blobs: [dynamic][]u8

audio_load_music :: proc(audio: ^AudioEngine, name, path: string) -> bool {
    if !audio.initialized {
        return false
    }
    
    // through asset_read (packs or disk); music streams from memory, so the
    // bytes live as long as the engine (freed with the audio engine's music)
    bytes, rok := asset_read(path)
    music := rok ? MIX.LoadMUS_RW(SDL.RWFromConstMem(raw_data(bytes), i32(len(bytes))), true) : nil
    if music == nil {
        if rok { delete(bytes) }
        report_eprintln("Failed to load music:", path, "-", MIX.GetError())
        append(&audio_check_failed, strings.clone(path))
        return false
    }
    append(&audio_music_blobs, bytes)
    audio_check_music_src[strings.clone(name)] = len(audio_music_blobs) - 1
    
    audio.music[name] = music
    return true
}

audio_play_sound :: proc(audio: ^AudioEngine, name: string, channel: i32 = -1) {
    if !audio.initialized {
        return
    }
    
    if chunk, ok := audio.sounds[name]; ok {
        MIX.PlayChannel(channel, chunk, 0)
    }
}

audio_play_music :: proc(audio: ^AudioEngine, name: string, loops: i32 = -1) {
    if !audio.initialized {
        return
    }
    
    if music, ok := audio.music[name]; ok {
        MIX.PlayMusic(music, loops)
        audio.current_music = music
    }
}

audio_stop_music :: proc(audio: ^AudioEngine) {
    if audio.initialized {
        MIX.HaltMusic()
    }
}

// fade the current music out over ms, then silence. Schedules only — the
// channel keeps sounding until the fade completes (poll audio_music_playing).
audio_fade_out_music :: proc(audio: ^AudioEngine, ms: i32) {
    if !audio.initialized do return
    MIX.FadeOutMusic(ms)
    audio.current_music = nil
}

// start a track with a fade-in over fade_ms. SDL_mixer has ONE music channel,
// so a "crossfade" is fade-out-then-fade-in: pair with audio_fade_out_music
// and start this when the old track goes silent.
audio_play_music_fade :: proc(audio: ^AudioEngine, name: string, loops: i32 = -1, fade_ms: i32 = 0) {
    if !audio.initialized do return
    if music, ok := audio.music[name]; ok {
        if fade_ms > 0 {
            MIX.FadeInMusic(music, loops, fade_ms)
        } else {
            MIX.PlayMusic(music, loops)
        }
        audio.current_music = music
    }
}

// is anything still sounding on the music channel (fades count until done)
audio_music_playing :: proc(audio: ^AudioEngine) -> bool {
    return audio.initialized && MIX.PlayingMusic() != 0
}

// track length in seconds — harness verification of generated libraries
audio_music_duration :: proc(audio: ^AudioEngine, name: string) -> f64 {
    if !audio.initialized do return 0
    if music, ok := audio.music[name]; ok {
        return MIX.MusicDuration(music)
    }
    return 0
}

// play a chunk looping forever on a dedicated channel (music layers, ambience)
audio_play_loop :: proc(audio: ^AudioEngine, name: string, channel: i32) {
    if !audio.initialized do return
    if chunk, ok := audio.sounds[name]; ok {
        MIX.PlayChannel(channel, chunk, -1)
    }
}

// per-channel volume (0..1) for looped layers. NOTE: audio_set_sfx_volume
// stomps every channel (-1), so layered loops should re-apply each frame.
audio_set_channel_volume :: proc(audio: ^AudioEngine, channel: i32, volume: f32) {
    if audio.initialized {
        MIX.Volume(channel, i32(clamp(volume, 0.0, 1.0) * 128))
    }
}

audio_set_master_volume :: proc(audio: ^AudioEngine, volume: f32) {
    audio.master_volume = clamp(volume, 0.0, 1.0)
    if audio.initialized {
        MIX.VolumeMusic(i32(audio.master_volume * 128))
    }
}

// SFX volume — applies to all mixer channels (-1 = every channel)
audio_set_sfx_volume :: proc(audio: ^AudioEngine, volume: f32) {
    audio.sfx_volume = clamp(volume, 0.0, 1.0)
    if audio.initialized {
        MIX.Volume(-1, i32(audio.sfx_volume * 128))
    }
}

// ============================================================================
// Math & Drawing Helpers
// ============================================================================
vec2 :: proc(x, y: f32) -> linalg.Vector2f32 {
    return {x, y}
}

vec3 :: proc(x, y, z: f32) -> linalg.Vector3f32 {
    return {x, y, z}
}

color :: proc(r, g, b, a: u8) -> SDL.Color {
    return SDL.Color{r, g, b, a}
}

draw_rect :: proc(renderer: ^SDL.Renderer, x, y, w, h: i32, col: SDL.Color) {
    SDL.SetRenderDrawColor(renderer, col.r, col.g, col.b, col.a)
    rect := SDL.Rect{x, y, w, h}
    SDL.RenderFillRect(renderer, &rect)
}

draw_line :: proc(renderer: ^SDL.Renderer, x1, y1, x2, y2: i32, col: SDL.Color) {
    SDL.SetRenderDrawColor(renderer, col.r, col.g, col.b, col.a)
    SDL.RenderDrawLine(renderer, x1, y1, x2, y2)
}

draw_rect_outline :: proc(renderer: ^SDL.Renderer, x, y, w, h: i32, col: SDL.Color) {
    SDL.SetRenderDrawColor(renderer, col.r, col.g, col.b, col.a)
    rect := SDL.Rect{x, y, w, h}
    SDL.RenderDrawRect(renderer, &rect)
}

lerp :: proc(a, b, t: f32) -> f32 {
    return a + (b - a) * t
}

clamp :: proc(value, min, max: f32) -> f32 {
	if value < min {
		return min
	}
	if value > max {
		return max
	}
	return value
}

// ============================================================================
// Random Helpers
// ============================================================================
rand_range :: proc(min, max: f32) -> f32 {
    return min + (f32(rand.uint32()) / 4294967295.0) * (max - min)
}

rand_int_range :: proc(min, max: int) -> int {
    if max <= min {
        return min
    }
    return min + rand.int_max(max - min)
}
