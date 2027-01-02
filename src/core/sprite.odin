package voidengine

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl2"
import IMG "vendor:sdl2/image"

// ============================================================================
// Texture Manager — loads and caches SDL textures by name
// ============================================================================
TextureManager :: struct {
    textures: map[string]^SDL.Texture,
    renderer: ^SDL.Renderer,
}

texture_manager_init :: proc(tm: ^TextureManager, renderer: ^SDL.Renderer) {
    tm.textures = make(map[string]^SDL.Texture)
    tm.renderer = renderer
    IMG.Init(IMG.INIT_PNG | IMG.INIT_JPG)
}

texture_manager_shutdown :: proc(tm: ^TextureManager) {
    for _, texture in tm.textures {
        SDL.DestroyTexture(texture)
    }
    delete(tm.textures)
    IMG.Quit()
}

// texture_load loads an image file (PNG/JPG/BMP) and caches it under `name`.
// Loading the same name twice returns the cached texture.
texture_load :: proc(engine: ^Engine, name, path: string) -> ^SDL.Texture {
    tm := &engine.textures
    if texture, ok := tm.textures[name]; ok {
        return texture
    }

    // through asset_read (packs or disk)
    bytes, rok := asset_read(path, context.temp_allocator)
    surface := rok ? IMG.Load_RW(SDL.RWFromConstMem(raw_data(bytes), i32(len(bytes))), true) : nil
    if surface == nil {
        report_eprintln("Failed to load image:", path, "-", IMG.GetError())
        return nil
    }
    defer SDL.FreeSurface(surface)

    texture := SDL.CreateTextureFromSurface(tm.renderer, surface)
    if texture == nil {
        report_eprintln("Failed to create texture:", path, "-", SDL.GetError())
        return nil
    }

    // Caller keeps `name` alive or we clone it for the map key
    key := strings.clone(name)
    tm.textures[key] = texture
    return texture
}

texture_get :: proc(engine: ^Engine, name: string) -> ^SDL.Texture {
    if texture, ok := engine.textures.textures[name]; ok {
        return texture
    }
    return nil
}

// ============================================================================
// Animation — frame-based sprite sheet animation component
// ============================================================================
Animation :: struct {
    frame_width: i32,
    frame_height: i32,
    columns: i32,        // sprite sheet columns (frames laid out row-major)
    frames: []i32,       // frame indices to play, in order
    frame_time: f32,     // seconds per frame
    timer: f32,
    current: int,        // index into frames
    loop: bool,
    playing: bool,
}

make_animation :: proc(frame_width, frame_height, columns: i32,
    frames: []i32, frame_time: f32, loop: bool = true) -> Animation {
    return Animation{
        frame_width = frame_width,
        frame_height = frame_height,
        columns = columns,
        frames = frames,
        frame_time = frame_time,
        timer = 0,
        current = 0,
        loop = loop,
        playing = true,
    }
}

animation_play :: proc(anim: ^Animation) {
    anim.playing = true
}

animation_pause :: proc(anim: ^Animation) {
    anim.playing = false
}

animation_reset :: proc(anim: ^Animation) {
    anim.current = 0
    anim.timer = 0
}

// animation_frame_index returns the current sprite-sheet frame index.
animation_frame_index :: proc(anim: ^Animation) -> i32 {
    if len(anim.frames) == 0 {
        return 0
    }
    return anim.frames[anim.current]
}

// animation_src_rect computes the source rect for the current frame.
animation_src_rect :: proc(anim: ^Animation) -> SDL.Rect {
    frame := animation_frame_index(anim)
    col := frame % max(anim.columns, 1)
    row := frame / max(anim.columns, 1)
    return SDL.Rect{
        x = col * anim.frame_width,
        y = row * anim.frame_height,
        w = anim.frame_width,
        h = anim.frame_height,
    }
}

// animation_update advances all Animation components in a scene.
// Call once per frame (render-rate) or per fixed update for deterministic timing.
animation_update :: proc(scene: ^Scene, dt: f64) {
    dt_f32 := f32(dt)
    for entity in scene.entities {
        if !entity.active {
            continue
        }
        anim := entity_get_component(entity, Animation)
        if anim == nil || !anim.playing || len(anim.frames) == 0 {
            continue
        }
        anim.timer += dt_f32
        for anim.timer >= anim.frame_time {
            anim.timer -= anim.frame_time
            anim.current += 1
            if anim.current >= len(anim.frames) {
                if anim.loop {
                    anim.current = 0
                } else {
                    anim.current = len(anim.frames) - 1
                    anim.playing = false
                }
            }
        }
    }
}

// ============================================================================
// Sprite Rendering System
// ============================================================================

// sprite_render draws every entity with Transform + Sprite, in entity order.
// Textured sprites use the Animation src rect when present; untextured sprites
// fall back to filled colored rects (legacy behavior). It goes through a
// keep-order Sprite_Batch: same painter's order and pixels as before, plus
// view culling and no redundant colour/alpha mod calls. Games that want
// texture grouping submit into their own batch with sprite_render_batched.
sprite_render :: proc(scene: ^Scene, renderer: ^SDL.Renderer) {
    b := Sprite_Batch{keep_order = true}
    defer sprite_batch_destroy(&b)
    view: SDL.Rect
    if renderer != nil {
        vp: SDL.Rect
        SDL.RenderGetViewport(renderer, &vp)
        if vp.w > 0 && vp.h > 0 {
            m :: 64 // margin: never cull anything that could touch the view
            view = {-m, -m, vp.w + 2 * m, vp.h + 2 * m}
        }
    }
    sprite_batch_begin(&b, view)
    sprite_render_batched(scene, &b)
    sprite_batch_flush(&b, renderer)
}

// sprite_render_batched submits every active Transform + Sprite entity to `b`
// on `layer` (draw with sprite_batch_flush).
sprite_render_batched :: proc(scene: ^Scene, b: ^Sprite_Batch, layer: i32 = 0) {
    for entity in scene.entities {
        if !entity.active {
            continue
        }
        transform := entity_get_component(entity, Transform)
        sprite := entity_get_component(entity, Sprite)
        if transform == nil || sprite == nil {
            continue
        }
        w := i32(f32(sprite.width) * transform.scale.x)
        h := i32(f32(sprite.height) * transform.scale.y)
        item := Sprite_Batch_Item{
            texture = sprite.texture,
            layer   = layer,
            dst     = {x = i32(transform.position.x) - w / 2, y = i32(transform.position.y) - h / 2, w = w, h = h},
            color   = sprite.color,
        }
        if sprite.texture != nil {
            if anim := entity_get_component(entity, Animation); anim != nil { item.src = animation_src_rect(anim) }
            item.angle = f64(transform.rotation) * 57.29578 // rad -> deg
            item.flip = sprite.flip
        }
        sprite_batch_add(b, item)
    }
}
