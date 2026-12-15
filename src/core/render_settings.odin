package voidengine

// ============================================================================
// render_settings — the editor's Render and Sky components as a game reads
// them, and Scene_Gfx: probe GI, a live reflection probe and the auto quality
// governor for a 3D game in a few calls (docs/AUTO-QUALITY.md, docs/PROBE-GI.md).
//
// A game made with make new has scenes/main.vscene.json with a Render node
// (component render) and an Environment node (env_clock, env_weather, sky);
// the Studio's Render tab edits them. render_settings_load reads them (every
// field missing from the scene takes the schema default from
// editor_components.odin, so a game without the scene file gets the same
// defaults), render_settings_args applies the command-line overrides
//
//     --gi on|off  --refl on|off  --quality auto|performance|low|medium|high|very_high|ultra
//
// and render_settings_look puts the settings onto a game's own R3D_Look: the
// look fields of the Render component are multipliers of the look (1 = the
// look as the game ships it) and the sky's look = game keeps the game's choice.
//
// Scene_Gfx is the shared set-up the 3D starters use:
//
//     ve.scene_gfx_init(&g.gfx, rs, &g.env, lo, hi)        // after gl3d_env_init
//     ve.scene_gfx_add_model(&g.gfx, &g.level, xform)       // static geometry for the probes
//     ve.scene_gfx_build(&g.gfx)
//     // each frame
//     ve.scene_gfx_look(&g.gfx, g.r, &g.env, look)          // instead of gl3d_look_apply(..., .Medium)
//     ve.gl3d_env_update(...)
//     ve.scene_gfx_frame(&g.gfx, g.r, &g.env, cam_pos, dt)  // probe update and upload, the governor
//     ... shadow cascades ...
//     ve.scene_gfx_capture(&g.gfx, g.r, &g.env, draw, g)    // a live probe face, when one is due
//     ve.gl3d_begin_frame(...)
//
// Streamed worlds use scene_gfx_init_world instead (world_gi.odin: the grid
// follows the camera over the streamed cells, World_Refl the live probe).
// Shots (a fixed --seed and --shot) hold quality_start: no tier changes from
// frame timing, so a shot is the same on every run.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:time"

RENDER_SETTINGS_SCENE :: "scenes/main.vscene.json"
SCENE_GFX_MAX_PROBES :: 4096 // the static grid's spacing grows until it fits (load-time bake cost)

Render_Settings :: struct {
    quality:      R3D_Quality_Mode, // Auto or Fixed
    tier:         R3D_Quality_Tier, // the start tier (Auto) or the tier (Fixed)
    tier_min:     R3D_Quality_Tier,
    tier_max:     R3D_Quality_Tier,
    target_fps:   int,
    gi:           bool,
    reflections:  bool,
    shadows:      bool,
    exposure:     f32, // x the look's
    auto_exposure: int, // -1 the look's, 0 off, 1 on
    bloom:        f32, // x the look's
    tonemap:      i32, // -1 the look's, else R3D_Look.tonemap
    ao:           f32, // x the look's
    saturation:   f32, // x the look's
    vignette:     f32, // x the look's
    cinematic:    bool, // Ultra renders the epic path
    instancing:   bool,
    gpu_cull:     bool,
    stats:        bool,
    look:         string, // "" = the game's look (static string)
    sun:          int,    // 0 the look's, 1 custom angles, 2 the clock hour
    sun_elevation_deg, sun_azimuth_deg: f32,
    fog:          f32, // x the look's fog density
    atmosphere:   bool,
    clouds:       bool,
    hour:         f32,    // env_clock
    weather:      string, // env_weather start (static string)
    from_scene:   bool,   // a Render node was read
}

@(private = "file")
RS_TIER_NAMES := [R3D_Quality_Tier]string{.Performance = "performance", .Low = "low", .Medium = "medium", .High = "high", .Very_High = "very_high", .Ultra = "ultra"}

render_settings_tier_parse :: proc(s: string) -> (R3D_Quality_Tier, bool) {
    for name, t in RS_TIER_NAMES { if name == s { return t, true } }
    return .High, false
}

render_settings_tier_name :: proc(t: R3D_Quality_Tier) -> string { return RS_TIER_NAMES[t] }

// A field of a component from a scene node (nil: the schema default).
@(private = "file")
rs_value :: proc(n: ^Scene_Doc_Node, comp, field: string) -> Ed_Value {
    if n != nil {
        if v, ok := n.props^[ed_component_key(comp, field)]; ok { return v }
    }
    c := ed_component_find(comp)
    if c == nil { return nil }
    f := ed_component_field(c, field)
    if f == nil { return nil }
    return ed_field_default(f)
}

@(private = "file")
rs_bool :: proc(n: ^Scene_Doc_Node, comp, field: string) -> bool {
    b, _ := rs_value(n, comp, field).(bool)
    return b
}

@(private = "file")
rs_f32 :: proc(n: ^Scene_Doc_Node, comp, field: string) -> f32 {
    #partial switch v in rs_value(n, comp, field) {
    case f64: return f32(v)
    case i64: return f32(v)
    }
    return 0
}

// Choice strings come back as the schema's own (static) strings, so the
// settings outlive the scene document.
@(private = "file")
rs_choice :: proc(n: ^Scene_Doc_Node, comp, field: string) -> string {
    s, _ := rs_value(n, comp, field).(string)
    if c := ed_component_find(comp); c != nil {
        if f := ed_component_field(c, field); f != nil {
            for ch in f.choices { if ch == s { return ch } }
            return f.s
        }
    }
    return ""
}

@(private = "file")
rs_find :: proc(doc: ^Scene_Doc, comp: string) -> ^Scene_Doc_Node {
    if doc == nil { return nil }
    mark := ed_component_mark(comp)
    for &n in doc.nodes {
        if b, ok := n.props^[mark].(bool); ok && b { return &n }
    }
    return nil
}

// The settings from a parsed scene (nil: the defaults).
render_settings_from_doc :: proc(doc: ^Scene_Doc) -> (rs: Render_Settings) {
    r := rs_find(doc, "render")
    sky := rs_find(doc, "sky")
    clock := rs_find(doc, "env_clock")
    weather := rs_find(doc, "env_weather")
    rs.from_scene = r != nil
    q := rs_choice(r, "render", "quality")
    rs.quality = q == "auto" ? .Auto : .Fixed
    rs.tier, _ = render_settings_tier_parse(q == "auto" ? rs_choice(r, "render", "quality_start") : q)
    rs.tier_min, _ = render_settings_tier_parse(rs_choice(r, "render", "quality_min"))
    rs.tier_max, _ = render_settings_tier_parse(rs_choice(r, "render", "quality_max"))
    if rs.tier_min > rs.tier_max { rs.tier_min, rs.tier_max = rs.tier_max, rs.tier_min }
    rs.target_fps = int(rs_f32(r, "render", "target_fps"))
    rs.gi = rs_bool(r, "render", "gi")
    rs.reflections = rs_bool(r, "render", "reflections")
    rs.shadows = rs_choice(r, "render", "shadows") != "off"
    rs.exposure = rs_f32(r, "render", "exposure")
    switch rs_choice(r, "render", "auto_exposure") {
    case "on": rs.auto_exposure = 1
    case "off": rs.auto_exposure = 0
    case: rs.auto_exposure = -1
    }
    rs.bloom = rs_f32(r, "render", "bloom")
    switch rs_choice(r, "render", "tonemap") {
    case "exp": rs.tonemap = 0
    case "aces": rs.tonemap = 1
    case "agx": rs.tonemap = 2
    case "agx_punchy": rs.tonemap = 3
    case: rs.tonemap = -1
    }
    rs.ao = rs_f32(r, "render", "ao")
    rs.saturation = rs_f32(r, "render", "saturation")
    rs.vignette = rs_f32(r, "render", "vignette")
    rs.cinematic = rs_bool(r, "render", "cinematic")
    rs.instancing = rs_bool(r, "render", "instancing")
    rs.gpu_cull = rs_bool(r, "render", "gpu_cull")
    rs.stats = rs_bool(r, "render", "stats")
    look := rs_choice(sky, "sky", "look")
    rs.look = look == "game" ? "" : look
    switch rs_choice(sky, "sky", "sun") {
    case "custom": rs.sun = 1
    case "clock": rs.sun = 2
    case: rs.sun = 0
    }
    rs.sun_elevation_deg = rs_f32(sky, "sky", "sun_elevation_deg")
    rs.sun_azimuth_deg = rs_f32(sky, "sky", "sun_azimuth_deg")
    rs.fog = rs_f32(sky, "sky", "fog")
    rs.atmosphere = rs_bool(sky, "sky", "atmosphere")
    rs.clouds = rs_bool(sky, "sky", "clouds")
    rs.hour = rs_f32(clock, "env_clock", "hour")
    rs.weather = rs_choice(weather, "env_weather", "start")
    return
}

// The defaults (the schema's), as a game without a scene file gets them.
render_settings_default :: proc() -> Render_Settings { return render_settings_from_doc(nil) }

// The settings from a scene file; a missing or broken file gives the defaults
// (ok = false, with the reason in err).
render_settings_load :: proc(path := RENDER_SETTINGS_SCENE) -> (rs: Render_Settings, ok: bool, err: string) {
    doc, e := scene_doc_load(path)
    if len(e) > 0 { return render_settings_default(), false, e }
    defer scene_doc_destroy(&doc)
    return render_settings_from_doc(&doc), true, ""
}

// The command-line overrides (see the header); other arguments are left alone.
// --scene PATH is read by render_settings_load_args.
render_settings_args :: proc(rs: ^Render_Settings, args: []string) {
    for i in 0 ..< len(args) - 1 {
        a, v := args[i], args[i + 1]
        switch a {
        case "--gi": rs.gi = v != "off"
        case "--refl": rs.reflections = v != "off"
        case "--quality":
            if v == "auto" { rs.quality = .Auto; continue }
            if t, ok := render_settings_tier_parse(v); ok { rs.quality, rs.tier = .Fixed, t }
        }
    }
}

// A render flag that takes a value (--gi, --refl, --quality, --scene): a
// game's own argument loop skips it and its value, and reads them all with
// render_settings_load_args.
render_settings_flag :: proc(a: string) -> bool {
    return a == "--gi" || a == "--refl" || a == "--quality" || a == "--scene"
}

// render_settings_load from --scene PATH (default scenes/main.vscene.json),
// then the overrides.
render_settings_load_args :: proc(args: []string) -> Render_Settings {
    path := RENDER_SETTINGS_SCENE
    for i in 0 ..< len(args) - 1 { if args[i] == "--scene" { path = args[i + 1] } }
    rs, _, _ := render_settings_load(path)
    render_settings_args(&rs, args)
    return rs
}

// The look tier a quality tier renders (cinematic: Ultra takes the epic path).
render_settings_look_quality :: proc(rs: Render_Settings, t: R3D_Quality_Tier) -> R3D_Quality {
    if rs.cinematic && t == .Ultra { return .Epic }
    return R3D_QUALITY_TIERS[t].look
}

// The cascade map size for gl3d_env_init at a tier.
render_settings_shadow_res :: proc(rs: Render_Settings) -> int {
    return r3d_quality_settings(render_settings_look_quality(rs, rs.tier)).shadow_res
}

// The sun direction (the way light travels) from elevation and azimuth in degrees.
render_settings_sun_dir :: proc "contextless" (elevation_deg, azimuth_deg: f32) -> [3]f32 {
    el := elevation_deg * math.RAD_PER_DEG
    az := azimuth_deg * math.RAD_PER_DEG
    to_sun := [3]f32{math.cos(el) * math.sin(az), math.sin(el), math.cos(el) * math.cos(az)}
    return -to_sun
}

// The game's look with the settings on it: the sky's look (when not "game"),
// the sun, fog, sky and the post multipliers.
render_settings_look :: proc(rs: Render_Settings, game_look: R3D_Look) -> R3D_Look {
    l := game_look
    if len(rs.look) > 0 {
        if named, ok := r3d_look_by_name(rs.look); ok { l = named }
    }
    switch rs.sun {
    case 1: l.sun_direction = render_settings_sun_dir(rs.sun_elevation_deg, rs.sun_azimuth_deg)
    case 2:
        d := env_sun_dir(rs.hour, 0.25)
        if d.y > 0.02 { l.sun_direction = -d } // above the horizon; at night the look's sun stays (moonlight)
    }
    l.exposure *= rs.exposure
    switch rs.auto_exposure {
    case 0: l.auto_exposure = {}
    case 1: if l.auto_exposure == {} { l.auto_exposure = R3D_Auto_Exposure{enabled = true} }
    }
    l.bloom_strength *= rs.bloom
    l.bloom_mix *= rs.bloom
    if rs.tonemap >= 0 { l.tonemap = rs.tonemap }
    l.ssao_strength *= rs.ao
    l.saturation *= rs.saturation
    l.vignette *= rs.vignette
    l.env.fog_density *= rs.fog
    if !rs.atmosphere { l.env.atmo_blend = 0 }
    if !rs.clouds { l.env.cloud_coverage = 0 }
    return l
}

// ---------------------------------------------------------------------------
// Scene_Gfx
// ---------------------------------------------------------------------------

Scene_Gfx :: struct {
    rs:       Render_Settings,
    quality:  R3D_Quality_Auto,
    shot:     bool, // hold the tier (shots)
    jobs:     Job_System,
    jobs_on:  bool,
    // static mode: a grid over the level box from its triangles
    lo, hi:   [3]f32,
    spacing:  f32, // the base spacing (High tier) after the probe cap
    tris:     [dynamic]R3D_Tri,
    albedo:   [dynamic][3]f32,
    mesh:     R3D_Tri_Mesh,
    bake:     R3D_Bake_Env,
    grid:     R3D_Probe_Grid,
    baked:    bool,
    // world mode (world_gi.odin)
    world:    ^World_Gi,
    ws:       ^World_Stream,
    wrefl:    World_Refl,
    // the live reflection probe
    live:     GL3D_Refprobe_Live,
    refl_on:  bool,
    settings: R3D_Probe_Settings,
    applied:  R3D_Quality_Tier,
    // readout
    bake_ms:  f64,
    update_ms, capture_ms: f64,
    stats_t:  f32,
}

// The probe settings of the tier the governor (or the fixed setting) holds.
scene_gfx_tier :: proc(sg: ^Scene_Gfx) -> R3D_Quality_Tier {
    return sg.quality.mode == .Off ? sg.rs.tier : sg.quality.tier
}

@(private = "file")
scene_gfx_quality_init :: proc(sg: ^Scene_Gfx, rs: Render_Settings, shot: bool) {
    sg.rs, sg.shot = rs, shot
    r3d_quality_auto_init(&sg.quality, rs.tier, f32(rs.target_fps))
    sg.quality.min_tier, sg.quality.max_tier = rs.tier_min, rs.tier_max
    sg.quality.mode = (rs.quality == .Auto && !shot) ? .Auto : .Fixed
    sg.quality.tier = rs.tier
    sg.applied = sg.quality.tier
    sg.settings = r3d_probe_settings_for_tier(sg.quality.tier)
    sg.refl_on = rs.reflections
}

// A static level inside lo..hi (world metres). The live reflection probe sits
// at refl_center (zero: the box centre, 1.5 m up) and parallax-corrects to
// the box. shot: hold the start tier.
scene_gfx_init :: proc(sg: ^Scene_Gfx, rs: Render_Settings, env: ^GL3D_Env, lo, hi: [3]f32, shot := false, base_spacing: f32 = 2, refl_center := [3]f32{}) {
    sg^ = {}
    scene_gfx_quality_init(sg, rs, shot)
    sg.lo, sg.hi = linalg.min(lo, hi), linalg.max(lo, hi)
    size := sg.hi - sg.lo
    sg.spacing = max(base_spacing, 0.25)
    for {
        n := (int(size.x / sg.spacing) + 2) * (int(size.y / sg.spacing) + 2) * (int(size.z / sg.spacing) + 2)
        if n <= SCENE_GFX_MAX_PROBES { break }
        sg.spacing *= 1.25
    }
    if rs.gi {
        jobs_init(&sg.jobs)
        sg.jobs_on = true
        s := sg.settings
        r3d_probegrid_init(&sg.grid, sg.lo, sg.hi, sg.spacing * s.grid_scale, s.rays)
        sg.grid.budget, sg.grid.hysteresis, sg.grid.no_visibility = s.budget, s.hysteresis, !s.visibility
    }
    if sg.refl_on {
        c := refl_center != {} ? refl_center : (sg.lo + sg.hi) * 0.5 + {0, 1.5, 0}
        c.y = clamp(c.y, sg.lo.y + 0.5, sg.hi.y - 0.25)
        gl3d_refprobe_live_add(&sg.live, 0, c, sg.lo, sg.hi, max(size.x, size.z) * 0.1)
        gl3d_refprobe_live_set_quality(&sg.live, sg.settings.refl_size, sg.settings.refl_interval, env)
    }
}

// A streamed world (world_gi.odin): the grid follows the camera over the
// cells, the live probe re-centres on it (World_Refl). Call after the world
// has streamed in around its focus.
scene_gfx_init_world :: proc(sg: ^Scene_Gfx, rs: Render_Settings, env: ^GL3D_Env, ws: ^World_Stream, shot := false, size := [3]f32{128, 32, 128}) {
    sg^ = {}
    scene_gfx_quality_init(sg, rs, shot)
    sg.ws = ws
    if rs.gi {
        jobs_init(&sg.jobs)
        sg.jobs_on = true
        sg.world = new(World_Gi)
        world_gi_init(sg.world, ws, &sg.jobs, 4 * sg.settings.grid_scale, size, sg.settings.rays)
        sg.world.grid.budget = max(sg.settings.budget * 3, 32)
    }
    if sg.refl_on {
        sg.wrefl = {half = {70, 30, 70}, lift = 3}
        gl3d_refprobe_live_set_quality(&sg.live, sg.settings.refl_size, sg.settings.refl_interval, env)
    }
}

// Static triangles for the probes (call before scene_gfx_build).
scene_gfx_add_model :: proc(sg: ^Scene_Gfx, m: ^R3D_Model, world: matrix[4, 4]f32) {
    if !sg.rs.gi || sg.world != nil || m == nil { return }
    r3d_bake_add_model(&sg.tris, &sg.albedo, m, world)
}

// The triangle mesh from what was added (the bake runs on the first frame).
// rebake = false after a level edit: the probes keep their light and the
// regions marked with scene_gfx_mark_dirty relight through the update.
scene_gfx_build :: proc(sg: ^Scene_Gfx, rebake := true) {
    if !sg.rs.gi || sg.world != nil { return }
    r3d_tri_mesh_destroy(&sg.mesh)
    sg.mesh = r3d_tri_mesh_build(sg.tris)
    sg.tris = nil // the mesh owns the triangles now
    sg.bake.albedo = sg.albedo[:]
    if rebake { sg.baked = false }
}

// Start a new static set: the triangles and albedo added so far are dropped
// (the built mesh stays in use until the next scene_gfx_build).
scene_gfx_clear_static :: proc(sg: ^Scene_Gfx) {
    clear(&sg.tris)
    clear(&sg.albedo)
}

// Bake the whole grid again on the next scene_gfx_frame (a new level).
scene_gfx_rebake :: proc(sg: ^Scene_Gfx) { sg.baked = false }

// Static geometry changed inside radius of p: rebuild after adding the new
// set (scene_gfx_add_model ... scene_gfx_build) and relight the probes there.
scene_gfx_mark_dirty :: proc(sg: ^Scene_Gfx, p: [3]f32, radius: f32) {
    if sg.rs.gi && sg.world == nil && len(sg.grid.probes) > 0 { r3d_probegrid_mark_dirty(&sg.grid, p, radius) }
}

scene_gfx_destroy :: proc(sg: ^Scene_Gfx) {
    gl3d_refprobe_live_destroy(&sg.live)
    if sg.world != nil {
        world_gi_destroy(sg.world)
        free(sg.world)
        sg.world = nil
    }
    r3d_probegrid_destroy(&sg.grid)
    r3d_tri_mesh_destroy(&sg.mesh)
    delete(sg.tris)
    delete(sg.albedo)
    if sg.jobs_on { jobs_destroy(&sg.jobs) }
    sg.jobs_on = false
}

// The look of the frame: the settings on the game's look at the tier's look
// quality, the sun's shadows on or off. Replaces gl3d_look_apply(r, env, look, .Medium).
scene_gfx_look :: proc(sg: ^Scene_Gfx, r: ^GL3D_Renderer, env: ^GL3D_Env, game_look: R3D_Look) {
    look := render_settings_look(sg.rs, game_look)
    gl3d_look_apply(r, env, look, render_settings_look_quality(sg.rs, scene_gfx_tier(sg)))
    if !sg.rs.shadows {
        sun := r.sun
        sun.cast_shadows = false
        gl3d_set_sun(r, sun)
    }
}

// Each frame after gl3d_env_update: the governor, a tier change onto the
// probes, the load-time bake once, then the budgeted update, the grid onto the
// env lighting. dt in seconds.
scene_gfx_frame :: proc(sg: ^Scene_Gfx, r: ^GL3D_Renderer, env: ^GL3D_Env, cam: [3]f32, dt: f32) {
    if sg.quality.mode == .Auto {
        cpu, gpu := r3d_quality_profiler_sample()
        r3d_quality_auto_frame(&sg.quality, cpu, gpu, dt)
    }
    if t := scene_gfx_tier(sg); t != sg.applied {
        if sg.quality.changed && sg.quality.reason_len > 0 { fmt.printfln("quality: %s (%s)", R3D_QUALITY_TIER_NAMES[t], r3d_quality_reason(&sg.quality)) }
        sg.quality.changed = false
        sg.applied = t
        sg.settings = r3d_probe_settings_for_tier(t)
        if sg.rs.gi && sg.world == nil && len(sg.grid.probes) > 0 { r3d_probegrid_apply_settings(&sg.grid, sg.settings, sg.spacing) }
        if sg.refl_on { gl3d_refprobe_live_set_quality(&sg.live, sg.settings.refl_size, sg.settings.refl_interval, env) }
    }
    sg.update_ms = 0
    if sg.rs.gi {
        t0 := time.tick_now()
        sun_dir, sun_col := r.sun.direction, r.sun.color
        up, down := gl3d_env_ambient(r, env, {0, 1, 0}), gl3d_env_ambient(r, env, {0, -1, 0})
        grid: ^R3D_Probe_Grid
        if sg.world != nil {
            if !sg.baked {
                world_gi_bake(sg.world, sg.ws, cam, sun_dir, sun_col, up, down)
                sg.bake_ms = time.duration_milliseconds(time.tick_since(t0))
                sg.baked = true
                if sg.quality.mode == .Auto { r3d_quality_auto_hitch(&sg.quality) }
            } else {
                world_gi_update(sg.world, sg.ws, cam, sun_dir, sun_col, up, down)
            }
            grid = &sg.world.grid
        } else if len(sg.mesh.tris) > 0 {
            sg.bake.sun_dir, sg.bake.sun_color, sg.bake.amb_up, sg.bake.amb_down = sun_dir, sun_col, up, down
            if !sg.baked {
                r3d_probegrid_bake(&sg.jobs, &sg.grid, &sg.mesh, &sg.bake, 2)
                sg.bake_ms = time.duration_milliseconds(time.tick_since(t0))
                sg.baked = true
                if sg.quality.mode == .Auto { r3d_quality_auto_hitch(&sg.quality) }
            } else {
                r3d_probegrid_update(&sg.jobs, &sg.grid, &sg.mesh, &sg.bake, cam)
            }
            grid = &sg.grid
        }
        if grid != nil {
            gl3d_env_set_probe_grid(env, grid)
            gl3d_env_upload_uniforms(env)
        }
        sg.update_ms = time.duration_milliseconds(time.tick_since(t0))
    }
    if sg.rs.stats {
        sg.stats_t += dt
        if sg.stats_t >= 1 {
            sg.stats_t = 0
            fmt.println(scene_gfx_readout(sg))
        }
    }
}

// Between the shadow passes and the main pass: the live probe's face of the
// frame, if one is due; draw renders the scene's static and dynamic models
// for the probe's camera (r.camera is set to it).
scene_gfx_capture :: proc(sg: ^Scene_Gfx, r: ^GL3D_Renderer, env: ^GL3D_Env, cam: [3]f32, draw: proc(user: rawptr), user: rawptr) {
    sg.capture_ms = 0
    if !sg.refl_on || sg.settings.refl_size <= 0 || draw == nil { return }
    t0 := time.tick_now()
    if sg.ws != nil { world_refl_update(&sg.wrefl, &sg.live, cam) }
    if gl3d_refprobe_live_begin(r, env, &sg.live) {
        draw(user)
        gl3d_refprobe_live_end(r, env, &sg.live)
    }
    sg.capture_ms = time.duration_milliseconds(time.tick_since(t0))
}

// The probe grid in use (nil: GI off or nothing baked yet).
scene_gfx_grid :: proc(sg: ^Scene_Gfx) -> ^R3D_Probe_Grid {
    if !sg.rs.gi { return nil }
    if sg.world != nil { return &sg.world.grid }
    return len(sg.grid.probes) > 0 ? &sg.grid : nil
}

// One line: tier, GI, reflections, timings (temp allocator).
scene_gfx_readout :: proc(sg: ^Scene_Gfx) -> string {
    g := scene_gfx_grid(sg)
    probes := g != nil ? r3d_probegrid_count(g) : 0
    spacing := g != nil ? g.spacing : 0
    mode := sg.quality.mode == .Auto ? "auto" : "fixed"
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "RENDER quality=%s tier=%s look=%v gi=%v probes=%d spacing=%.2f bake_ms=%.1f update_ms=%.2f refl=%v refl_size=%d faces=%d capture_ms=%.2f",
        mode, RS_TIER_NAMES[scene_gfx_tier(sg)], render_settings_look_quality(sg.rs, scene_gfx_tier(sg)), sg.rs.gi, probes, spacing, sg.bake_ms, sg.update_ms,
        sg.refl_on && sg.settings.refl_size > 0, sg.refl_on ? sg.settings.refl_size : 0, sg.live.faces, sg.capture_ms)
    return strings.to_string(b)
}
