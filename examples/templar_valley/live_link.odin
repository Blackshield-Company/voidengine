package templar_valley

// Editor live link (E-2): `--editor-link PORT` serves the editor protocol on
// 127.0.0.1:PORT (src/core/editor_link.odin). The document holds one "Look"
// node whose properties mirror the running look preset; any apply, undo or
// redo on it is re-read and applied to the renderer the same frame, so studio
// (or any client speaking docs/EDITOR-PROTOCOL.md) edits sun, fog and grade
// live and undoes them live.
//
// Look properties: sun_elevation_deg, sun_azimuth_deg (degrees; azimuth 0 =
// toward +Z, 90 = toward +X), sun_color (vec3, linear HDR), exposure,
// saturation, vignette, bloom_strength, fog_density, fog_sun_scatter.
//
// Props: a "Buildings" node holds one child per building ("Building <prop
// index>", property `asset`) whose node transform is the building's: pos
// (metres, base of the model), rot_deg.y (yaw, degrees), scale.x (uniform).
// Set_Transform on one (the studio scene view's drag, or any client) moves
// the building in the running game; undo moves it back.
//
// Spawning: a node a client creates (after the bound ones) with a string
// property `asset` naming a loaded model (house_1..3, crate, hay, barrel, the
// tree and rock models; `stats` lists nothing new, the Buildings asset props
// show the names) becomes a prop in the running game at the node transform
// (pos = base, rot_deg.y = yaw, scale.x = a multiple of the asset's typical
// scale in the valley, so 1 looks like the valley's own). Edits move it, deleting or
// undoing the creation hides it again.
//
// Scene-view mirror (src/core/editor_mirror.odin): after Look and Buildings the
// document also holds the rest of the running scene, so the studio Scene tab
// shows (and edits) all of it:
//   Terrain            extent, heightfield size/spacing, height range (read-only data)
//   Sun                directional light; rot_deg = (elevation, azimuth); editing it
//                      moves the sun (and the Look node follows, history-free)
//   Camera             the live camera (pose follows the game, history-free);
//                      set_transform switches to the fly camera at that pose
//   Characters/King, Characters/Horse
//                      live pose (follows the game); set_transform teleports the rider;
//                      King `gait` (0 halt, 1 walk, 2 trot) and `mounted` edit live
//   Trees, Clutter     one aggregate node per 64 m cell (instances, bounds_min/max);
//                      moving / turning / scaling it moves every member, undoable
//   Grass              streamed around the rider; counts only
// Live nodes refresh on `mirror_sync` (the studio polls it). Extra ops:
// `stats` (frame, fps, draw counts), `screenshot` {"path": "shots/x.png"} (renders the current state settled,
// project-relative or under /tmp).

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:time"
import ve "../../src/core"

Live_Link :: struct {
    on:    bool,
    proto: ve.Ed_Proto,
    link:  ve.Ed_Link,
    look:  ve.Ed_Id,
    buildings: ve.Ed_Id,
    prop_of:   map[ve.Ed_Id]int, // building node -> g.props index
    // scene-view mirror
    terrain, sun, camera, characters, king, horse, trees, clutter, grass: ve.Ed_Id,
    groups:    [dynamic]ve.Ed_Mirror_Group, // aggregate nodes over g.props (trees, clutter)
    group_of:  map[ve.Ed_Id]int,            // aggregate node -> groups index
    spawned:   map[ve.Ed_Id]int,            // client-created node with an `asset` -> g.props index
    asset_scale: []f32,                     // per asset: its mean uniform scale in the valley (spawn default)
    last_tick: time.Tick,
    fps:       f64, // smoothed, measured between polls
}

LIVE_HOST_OPS := [?]string{"stats", "screenshot", "quit"}

live_link_start :: proc(g: ^Game, port: int) -> bool {
    ll := &g.live
    if !ve.ed_proto_init(&ll.proto, ".") { return false }
    if !ve.ed_link_open(&ll.link, port) {
        fmt.eprintfln("templar_valley: editor link: cannot listen on 127.0.0.1:%d", port)
        ve.ed_proto_destroy(&ll.proto)
        return false
    }
    // seed the document from the live look as one undo step
    p := &g.preset
    to_sun := -p.sun_direction
    l := math.sqrt(to_sun.x * to_sun.x + to_sun.y * to_sun.y + to_sun.z * to_sun.z)
    if l > 0 { to_sun /= l }
    ed := &ll.proto.ed
    ve.ed_begin_group(ed, "Live link: bind Look")
    ll.look, _ = ve.ed_create_node(ed, 0, "Look")
    ve.ed_set_prop(ed, ll.look, "sun_elevation_deg", f64(math.to_degrees(math.asin(to_sun.y))))
    ve.ed_set_prop(ed, ll.look, "sun_azimuth_deg", f64(math.to_degrees(math.atan2(to_sun.x, to_sun.z))))
    ve.ed_set_prop(ed, ll.look, "sun_color", p.sun_color)
    ve.ed_set_prop(ed, ll.look, "exposure", f64(p.exposure))
    ve.ed_set_prop(ed, ll.look, "saturation", f64(p.saturation))
    ve.ed_set_prop(ed, ll.look, "vignette", f64(p.vignette))
    ve.ed_set_prop(ed, ll.look, "bloom_strength", f64(p.bloom_strength))
    ve.ed_set_prop(ed, ll.look, "fog_density", f64(p.env.fog_density))
    ve.ed_set_prop(ed, ll.look, "fog_sun_scatter", f64(p.env.fog_sun_scatter))
    ll.buildings, _ = ve.ed_create_node(ed, 0, "Buildings")
    ll.prop_of = make(map[ve.Ed_Id]int)
    for &pr, i in g.props {
        if pr.kind != 'b' { continue }
        m := pr.mat
        s := math.sqrt(m[0, 0] * m[0, 0] + m[1, 0] * m[1, 0] + m[2, 0] * m[2, 0])
        yaw := math.atan2(-m[2, 0], m[0, 0])
        tr := ve.Ed_Transform{pos = {m[0, 3], m[1, 3], m[2, 3]}, rot_deg = {0, math.to_degrees(yaw), 0}, scale = {s, s, s}}
        id, ok := ve.ed_create_node(ed, ll.buildings, fmt.tprintf("Building %d", i), tr)
        if !ok { continue }
        ve.ed_set_prop(ed, id, "asset", g.assets[pr.asset].name)
        ll.prop_of[id] = i
    }
    live_link_bind_scene(g)
    ve.ed_end_group(ed)
    ve.ed_clear_history(ed) // the binding is the baseline, not an undoable edit
    ll.proto.dirty = false
    ll.proto.on_change_user = g
    ll.proto.on_change = proc(user: rawptr, ev: ve.Ed_Event, cmd: ^ve.Ed_Cmd) {
        g := (^Game)(user)
        if cmd.target == g.live.look { live_link_pull(g) }
        if pi, ok := g.live.prop_of[cmd.target]; ok { live_link_pull_prop(g, cmd.target, pi) }
        if gi, ok := g.live.group_of[cmd.target]; ok { live_link_pull_group(g, gi) }
        if cmd.target == g.live.sun { live_link_pull_sun(g) }
        if cmd.target == g.live.camera { live_link_pull_camera(g) }
        if cmd.target == g.live.king || cmd.target == g.live.horse { live_link_pull_rider(g, cmd) }
        if cmd.target > g.live.grass || cmd.target in g.live.spawned { live_link_pull_spawned(g, cmd.target) }
    }
    ll.proto.on_sync = proc(user: rawptr, p: ^ve.Ed_Proto) { live_link_sync((^Game)(user)) }
    ll.proto.host_ops = LIVE_HOST_OPS[:]
    ll.proto.host_op = live_link_host_op
    ll.on = true
    fmt.printfln("templar_valley: editor link on 127.0.0.1:%d (Look node %d, %d buildings under node %d, %d aggregates, %d nodes)",
        ll.link.port, ll.look, len(ll.prop_of), ll.buildings, len(ll.groups), len(ed.nodes))
    return true
}

// Document -> live look (missing or wrongly typed properties keep the current value).
live_link_pull :: proc(g: ^Game) {
    n := ve.ed_node(&g.live.proto.ed, g.live.look)
    if n == nil || !n.alive { return }
    num :: proc(n: ^ve.Ed_Node, key: string, cur: f32) -> f32 {
        if v, ok := n.props[key]; ok {
            #partial switch x in v {
            case f64: return f32(x)
            case i64: return f32(x)
            }
        }
        return cur
    }
    p := &g.preset
    to_sun := -p.sun_direction
    el := math.asin(math.clamp(to_sun.y, -1, 1))
    az := math.atan2(to_sun.x, to_sun.z)
    el = math.to_radians(num(n, "sun_elevation_deg", math.to_degrees(el)))
    az = math.to_radians(num(n, "sun_azimuth_deg", math.to_degrees(az)))
    p.sun_direction = -[3]f32{math.cos(el) * math.sin(az), math.sin(el), math.cos(el) * math.cos(az)}
    if v, ok := n.props["sun_color"]; ok { if c, isv := v.([3]f32); isv { p.sun_color = c } }
    p.exposure = num(n, "exposure", p.exposure)
    p.saturation = num(n, "saturation", p.saturation)
    p.vignette = num(n, "vignette", p.vignette)
    p.bloom_strength = num(n, "bloom_strength", p.bloom_strength)
    p.env.fog_density = max(num(n, "fog_density", p.env.fog_density), 0)
    p.env.fog_sun_scatter = num(n, "fog_sun_scatter", p.env.fog_sun_scatter)
    setup_lighting(g)
}

// Building node transform -> the prop's matrix and culling bounds. The prop
// stays in its grid cell; the cell's bounds grow to cover the new place so
// frustum and range culling keep finding it.
live_link_pull_prop :: proc(g: ^Game, id: ve.Ed_Id, pi: int) {
    defer fmt.printfln("templar_valley: live link: building %d (node %d) at %v", pi, id, g.props[pi].center)
    n := ve.ed_node(&g.live.proto.ed, id)
    if n == nil || !n.alive || pi < 0 || pi >= len(g.props) { return }
    p := &g.props[pi]
    a := g.assets[p.asset]
    t := n.transform
    s := max(t.scale.x, 0.01)
    p.mat = yaw_scale_matrix(t.pos, math.to_radians(t.rot_deg.y), {s, s, s})
    p.radius = linalg.length(a.bmax - a.bmin) * s * 0.5
    p.center = t.pos + {0, (a.bmax.y - a.bmin.y) * s * 0.5, 0}
    for &c in g.cells {
        for q in c.props {
            if int(q) != pi { continue }
            c.bmin = linalg.min(c.bmin, p.center - p.radius)
            c.bmax = linalg.max(c.bmax, p.center + p.radius)
        }
    }
}

live_link_poll :: proc(g: ^Game) {
    if !g.live.on { return }
    if g.live.last_tick._nsec != 0 {
        dt := time.duration_seconds(time.tick_since(g.live.last_tick))
        if dt > 0 { g.live.fps = g.live.fps == 0 ? 1 / dt : g.live.fps * 0.95 + 0.05 / dt }
    }
    g.live.last_tick = time.tick_now()
    ve.ed_link_poll(&g.live.link, &g.live.proto)
}

live_link_stop :: proc(g: ^Game) {
    if !g.live.on { return }
    ve.ed_link_close(&g.live.link)
    delete(g.live.prop_of)
    delete(g.live.group_of)
    delete(g.live.spawned)
    delete(g.live.asset_scale)
    ve.ed_mirror_groups_destroy(&g.live.groups)
    ve.ed_proto_destroy(&g.live.proto)
    g.live.on = false
}

// ---------------------------------------------------------------------------
// Scene-view mirror
// ---------------------------------------------------------------------------

@(private="file")
yaw_deg_of :: proc(heading: f32) -> f32 { return math.to_degrees(heading) }

@(private="file")
sun_rot :: proc(g: ^Game) -> [3]f32 {
    to_sun := -g.preset.sun_direction
    l := linalg.length(to_sun)
    if l > 0 { to_sun /= l }
    return {math.to_degrees(math.asin(math.clamp(to_sun.y, -1, 1))), math.to_degrees(math.atan2(to_sun.x, to_sun.z)), 0}
}

@(private="file")
camera_transform :: proc(g: ^Game) -> ve.Ed_Transform {
    return {pos = g.cam.position, rot_deg = {math.to_degrees(g.cam.pitch), math.to_degrees(g.cam.yaw), 0}, scale = {1, 1, 1}}
}

@(private="file")
rider_transform :: proc(g: ^Game) -> ve.Ed_Transform {
    return {pos = ground_pos(g, g.pos), rot_deg = {0, yaw_deg_of(g.heading), 0}, scale = {1, 1, 1}}
}

// Builds Terrain, Sun, Camera, Characters, Trees, Clutter and Grass (inside the binding group).
live_link_bind_scene :: proc(g: ^Game) {
    ll := &g.live
    ed := &ll.proto.ed
    hf := &g.hf
    hmin, hmax := max(f32), min(f32)
    for h in hf.heights { hmin = min(hmin, h); hmax = max(hmax, h) }
    if len(hf.heights) == 0 { hmin, hmax = 0, 0 }
    ll.terrain, _ = ve.ed_create_node(ed, 0, "Terrain")
    ve.ed_set_prop(ed, ll.terrain, "extent_m", f64(HALF_EXTENT * 2))
    ve.ed_set_prop(ed, ll.terrain, "heightfield_size", i64(hf.size))
    ve.ed_set_prop(ed, ll.terrain, "spacing_m", f64(hf.spacing))
    ve.ed_set_prop(ed, ll.terrain, "height_min", f64(hmin))
    ve.ed_set_prop(ed, ll.terrain, "height_max", f64(hmax))
    ve.ed_set_prop(ed, ll.terrain, "bounds_min", [3]f32{-HALF_EXTENT, hmin, -HALF_EXTENT})
    ve.ed_set_prop(ed, ll.terrain, "bounds_max", [3]f32{HALF_EXTENT, hmax, HALF_EXTENT})
    ve.ed_set_prop(ed, ll.terrain, "oracle_ignore", true) // everything stands inside its box

    ll.sun, _ = ve.ed_create_node(ed, 0, "Sun", {pos = {0, 400, 0}, rot_deg = sun_rot(g), scale = {1, 1, 1}})
    ve.ed_set_prop(ed, ll.sun, "light", "directional")
    ve.ed_set_prop(ed, ll.sun, "color", g.preset.sun_color)
    ve.ed_set_prop(ed, ll.sun, "ambient", g.preset.ambient)
    ve.ed_set_prop(ed, ll.sun, "shadow_cascades", i64(ve.R3D_CSM_CASCADES))
    ve.ed_set_prop(ed, ll.sun, "oracle_ignore", true)

    ll.camera, _ = ve.ed_create_node(ed, 0, "Camera", camera_transform(g))
    ve.ed_set_prop(ed, ll.camera, "fov_y_deg", f64(math.to_degrees(g.cam.fov_y)))
    ve.ed_set_prop(ed, ll.camera, "near", f64(g.cam.near_z))
    ve.ed_set_prop(ed, ll.camera, "far", f64(g.cam.far_z))
    ve.ed_set_prop(ed, ll.camera, "mode", g.use_fly ? "fly" : "orbit")
    ve.ed_set_prop(ed, ll.camera, "oracle_ignore", true)

    ll.characters, _ = ve.ed_create_node(ed, 0, "Characters")
    ve.ed_set_prop(ed, ll.characters, "oracle_ignore", true) // folder
    rt := rider_transform(g)
    ll.king, _ = ve.ed_create_node(ed, ll.characters, "King", rt)
    ve.ed_set_prop(ed, ll.king, "asset", g.assets[g.king].name)
    ve.ed_set_prop(ed, ll.king, "mounted", g.mounted)
    ve.ed_set_prop(ed, ll.king, "gait", i64(g.gait))
    ve.ed_set_prop(ed, ll.king, "bounds_min", [3]f32{-0.4, 0, -0.4})
    ve.ed_set_prop(ed, ll.king, "bounds_max", [3]f32{0.4, 1.9, 0.4})
    ll.horse, _ = ve.ed_create_node(ed, ll.characters, "Horse", rt)
    ve.ed_set_prop(ed, ll.horse, "asset", g.assets[g.horse].name)
    ve.ed_set_prop(ed, ll.horse, "bounds_min", [3]f32{-0.5, 0, -1.3})
    ve.ed_set_prop(ed, ll.horse, "bounds_max", [3]f32{0.5, 1.8, 1.3})

    // building boxes for the editor view (model bounds relative to the base, node-local: the node scale applies)
    for id, pi in ll.prop_of {
        p := &g.props[pi]
        a := g.assets[p.asset]
        n := ve.ed_node(ed, id)
        if n == nil { continue }
        ve.ed_set_prop(ed, id, "bounds_min", [3]f32{a.bmin.x, 0, a.bmin.z})
        ve.ed_set_prop(ed, id, "bounds_max", [3]f32{a.bmax.x, a.bmax.y - a.bmin.y, a.bmax.z})
    }

    // instanced props: one aggregate per (kind, 64 m cell)
    ll.group_of = make(map[ve.Ed_Id]int)
    ll.groups = make([dynamic]ve.Ed_Mirror_Group)
    kinds := [?]struct { k: u8, label: string, id: ^ve.Ed_Id }{{'t', "Trees", &ll.trees}, {'c', "Clutter", &ll.clutter}}
    for kd in kinds {
        idx := make([dynamic]int, context.temp_allocator)
        centers := make([dynamic][3]f32, context.temp_allocator)
        radii := make([dynamic]f32, context.temp_allocator)
        for &p, i in g.props {
            if p.kind != kd.k { continue }
            append(&idx, i); append(&centers, p.center); append(&radii, p.radius)
        }
        kd.id^, _ = ve.ed_create_node(ed, 0, kd.label)
        ve.ed_set_prop(ed, kd.id^, "instances", i64(len(idx)))
        ve.ed_set_prop(ed, kd.id^, "oracle_ignore", true) // folder of aggregates
        groups := ve.ed_mirror_build_groups(ed, kd.id^, kd.label, kd.label == "Trees" ? "tree" : "clutter", centers[:], radii[:],
            PROP_CELL, {-HALF_EXTENT, -HALF_EXTENT}, context.temp_allocator)
        for gr in groups {
            if gr.node == 0 { continue }
            mg := ve.Ed_Mirror_Group{node = gr.node, cell = gr.cell, last = gr.last, bmin = gr.bmin, bmax = gr.bmax}
            mg.members = make([dynamic]i32, 0, len(gr.members))
            for m in gr.members { append(&mg.members, i32(idx[m])) } // group index -> g.props index
            ll.group_of[gr.node] = len(ll.groups)
            append(&ll.groups, mg)
        }
    }
    // typical scale per asset (kit models are unit-less; spawned props default to it)
    ll.asset_scale = make([]f32, len(g.assets))
    counts := make([]int, len(g.assets), context.temp_allocator)
    for &p in g.props {
        m := p.mat
        ll.asset_scale[p.asset] += math.sqrt(m[0, 0] * m[0, 0] + m[1, 0] * m[1, 0] + m[2, 0] * m[2, 0])
        counts[p.asset] += 1
    }
    for &v, i in ll.asset_scale { v = counts[i] > 0 ? v / f32(counts[i]) : 1 }
    ll.grass, _ = ve.ed_create_node(ed, 0, "Grass")
    ve.ed_set_prop(ed, ll.grass, "streamed", true)
    ve.ed_set_prop(ed, ll.grass, "oracle_ignore", true)
    ve.ed_set_prop(ed, ll.grass, "range_m", f64(GRASS_RANGE))
    ve.ed_set_prop(ed, ll.grass, "cells", i64(len(g.grass_cells)))
}

// Aggregate node transform -> every member prop (delta from the last applied transform).
live_link_pull_group :: proc(g: ^Game, gi: int) {
    gr := &g.live.groups[gi]
    n := ve.ed_node(&g.live.proto.ed, gr.node)
    if n == nil || !n.alive { return }
    t := n.transform
    if t.scale.x <= 0.001 { t.scale.x = 0.001 }
    d := ve.ed_mirror_delta(gr.last, t)
    s := t.scale.x / max(gr.last.scale.x, 0.001)
    for m in gr.members {
        p := &g.props[m]
        p.mat = d * p.mat
        c := d * [4]f32{p.center.x, p.center.y, p.center.z, 1}
        p.center = c.xyz
        p.radius *= s
    }
    gr.last = t
    // cell culling bounds follow the members (props stay in their bind-time cell)
    for &c in g.cells {
        touched := false
        for q in c.props { for m in gr.members { if q == m { touched = true; break } }; if touched { break } }
        if !touched { continue }
        c.bmin = {max(f32), max(f32), max(f32)}; c.bmax = {min(f32), min(f32), min(f32)}
        for q in c.props {
            p := &g.props[q]
            c.bmin = linalg.min(c.bmin, p.center - p.radius)
            c.bmax = linalg.max(c.bmax, p.center + p.radius)
        }
    }
}

live_link_pull_sun :: proc(g: ^Game) {
    ll := &g.live
    n := ve.ed_node(&ll.proto.ed, ll.sun)
    if n == nil || !n.alive { return }
    el, az := math.to_radians(n.transform.rot_deg.x), math.to_radians(n.transform.rot_deg.y)
    g.preset.sun_direction = -[3]f32{math.cos(el) * math.sin(az), math.sin(el), math.cos(el) * math.cos(az)}
    if v, ok := n.props["color"]; ok { if c, isv := v.([3]f32); isv { g.preset.sun_color = c } }
    setup_lighting(g)
    // the Look node shows the same sun (history-free)
    ve.ed_mirror_set_prop(&ll.proto, ll.look, "sun_elevation_deg", f64(n.transform.rot_deg.x))
    ve.ed_mirror_set_prop(&ll.proto, ll.look, "sun_azimuth_deg", f64(n.transform.rot_deg.y))
    ve.ed_mirror_set_prop(&ll.proto, ll.look, "sun_color", g.preset.sun_color)
}

live_link_pull_camera :: proc(g: ^Game) {
    n := ve.ed_node(&g.live.proto.ed, g.live.camera)
    if n == nil || !n.alive { return }
    g.use_fly = true
    g.fly.position = n.transform.pos
    g.fly.pitch = math.to_radians(n.transform.rot_deg.x)
    g.fly.yaw = math.to_radians(n.transform.rot_deg.y)
    if v, ok := n.props["fov_y_deg"]; ok { if f, isf := v.(f64); isf && f > 5 && f < 170 { g.cam.fov_y = math.to_radians(f32(f)) } }
    ve.r3d_fly_camera_apply(&g.fly, &g.cam)
}

// King / Horse: set_transform teleports the rider (pos, rot_deg.y = heading);
// King props `gait` (0 halt, 1 walk, 2 trot) and `mounted` apply live.
live_link_pull_rider :: proc(g: ^Game, cmd: ^ve.Ed_Cmd) {
    n := ve.ed_node(&g.live.proto.ed, cmd.target)
    if n == nil || !n.alive { return }
    #partial switch cmd.kind {
    case .Set_Transform:
        g.pos = {n.transform.pos.x, n.transform.pos.z}
        g.heading = math.to_radians(n.transform.rot_deg.y)
    case .Set_Prop:
        if v, ok := n.props["gait"].(i64); ok && cmd.key == "gait" { g.gait = clamp(int(v), 0, 2) }
        if v, ok := n.props["mounted"].(bool); ok && cmd.key == "mounted" { g.mounted = v }
    }
}

// mirror_sync: live nodes follow the game (no history, no events).
live_link_sync :: proc(g: ^Game) {
    ll := &g.live
    p := &ll.proto
    ve.ed_mirror_set_transform(p, ll.camera, camera_transform(g))
    ve.ed_mirror_set_prop(p, ll.camera, "mode", g.use_fly ? "fly" : "orbit")
    ve.ed_mirror_set_prop(p, ll.camera, "fov_y_deg", f64(math.to_degrees(g.cam.fov_y)))
    ve.ed_mirror_set_prop(p, ll.camera, "near", f64(g.cam.near_z))
    ve.ed_mirror_set_prop(p, ll.camera, "far", f64(g.cam.far_z))
    rt := rider_transform(g)
    ve.ed_mirror_set_transform(p, ll.king, rt)
    ve.ed_mirror_set_transform(p, ll.horse, rt)
    ve.ed_mirror_set_prop(p, ll.king, "mounted", g.mounted)
    ve.ed_mirror_set_prop(p, ll.king, "gait", i64(g.gait))
    ve.ed_mirror_set_prop(p, ll.grass, "cells", i64(len(g.grass_cells)))
    ve.ed_mirror_set_transform(p, ll.sun, {pos = {0, 400, 0}, rot_deg = sun_rot(g), scale = {1, 1, 1}})
}

live_link_host_op :: proc(user: rawptr, p: ^ve.Ed_Proto, op: string, req: json.Object, out: ^strings.Builder) -> (code: string, message: string) {
    g := (^Game)(user)
    switch op {
    case "stats":
        st := g.stats
        fmt.sbprintf(out, `{{"frame":%d,"fps":%.1f,"width":%d,"height":%d,"quality":"%v","look":"%s","chunks":%d,"trees":%d,"buildings":%d,"clutter":%d,"grass":%d,"props":%d,"aggregates":%d,"nodes":%d}}`,
            g.frame, g.live.fps, g.r == nil ? 0 : g.r.width, g.r == nil ? 0 : g.r.height, g.quality, g.preset.name,
            st.chunks, st.trees, st.buildings, st.clutter, st.grass, len(g.props), len(g.live.groups), len(p.ed.nodes))
        return "", ""
    case "quit":
        g.e.running = false
        strings.write_string(out, "{}")
        return "", ""
    case "screenshot":
        path, _ := req["path"].(json.String)
        if !live_shot_path_ok(path) { return "bad_path", "path must end in .png and be project-relative (no ..) or under /tmp/ (Windows: the temp folder)" }
        if g.headless || g.r == nil { return "io", "no renderer (headless)" }
        draw_world_settled(g) // a fresh, settled frame of the current state (the last one may be stale)
        if !save_png(g, path) { return "io", fmt.tprintf("cannot write %s", path) }
        fmt.sbprintf(out, `{{"path":"%s","width":%d,"height":%d,"frame":%d}}`, path, g.r.width / i32(max(g.ssaa, 1)), g.r.height / i32(max(g.ssaa, 1)), g.frame)
        return "", ""
    }
    return "unknown_op", op
}

live_shot_path_ok :: proc(path: string) -> bool {
    if !strings.has_suffix(path, ".png") || strings.contains(path, "..") || strings.contains(path, "\\") || strings.contains(path, "\"") { return false }
    when ODIN_OS == .Windows { // the temp folder is the /tmp of Windows; no other drive path
        if strings.contains(path, ":") {
            tmp, _ := os.temp_directory(context.temp_allocator)
            tmp, _ = strings.replace_all(tmp, "\\", "/", context.temp_allocator)
            tmp = strings.trim_right(tmp, "/")
            return len(tmp) > 0 && len(path) > len(tmp) + 1 && strings.equal_fold(path[:len(tmp)], tmp) && path[len(tmp)] == '/' && !strings.contains(path[len(tmp):], ":")
        }
        if strings.has_prefix(path, "/") { return false }
    }
    if strings.has_prefix(path, "/") { return strings.has_prefix(path, "/tmp/") }
    return len(path) > 4
}

// A client-created node -> a spawned prop (created, moved or hidden).
live_link_pull_spawned :: proc(g: ^Game, id: ve.Ed_Id) {
    ll := &g.live
    n := ve.ed_node(&ll.proto.ed, id)
    asset := -1
    if n != nil && n.alive {
        if v, ok := n.props["asset"]; ok {
            if name, isn := v.(string); isn {
                for a, i in g.assets { if a.name == name && i != g.king && i != g.horse { asset = i; break } }
            }
        }
    }
    pi, had := ll.spawned[id]
    if asset < 0 {
        if had { // hide: zero size, out of every range test
            p := &g.props[pi]
            p.mat = yaw_scale_matrix({0, -10000, 0}, 0, {0, 0, 0})
            p.radius = 0
            p.center = {0, -10000, 0}
        }
        return
    }
    if !had {
        pi = len(g.props)
        append(&g.props, Prop{asset = asset})
        ll.spawned[id] = pi
    }
    p := &g.props[pi]
    a := g.assets[asset]
    p.asset = asset
    is_house := strings.has_prefix(a.name, "house")
    p.kind = is_house ? 'b' : 'c'
    t := n.transform
    sc := max(t.scale.x, 0.01) * (asset < len(ll.asset_scale) ? ll.asset_scale[asset] : 1)
    base := t.pos
    p.mat = yaw_scale_matrix(base - {0, a.bmin.y * sc, 0}, math.to_radians(t.rot_deg.y), {sc, sc, sc})
    p.radius = linalg.length(a.bmax - a.bmin) * sc * 0.5
    p.center = base + {0, (a.bmax.y - a.bmin.y) * sc * 0.5, 0}
    // into the culling grid cell of its place (once), bounds grown to cover it
    cx := clamp(int((p.center.x + HALF_EXTENT) / PROP_CELL), 0, PROP_GRID - 1)
    cz := clamp(int((p.center.z + HALF_EXTENT) / PROP_CELL), 0, PROP_GRID - 1)
    for &oc in g.cells { // a move may change the cell: keep it in exactly one
        for q, k in oc.props { if int(q) == pi { unordered_remove(&oc.props, k); break } }
    }
    c := &g.cells[cz * PROP_GRID + cx]
    append(&c.props, i32(pi))
    c.bmin = linalg.min(c.bmin, p.center - p.radius)
    c.bmax = linalg.max(c.bmax, p.center + p.radius)
    fmt.printfln("templar_valley: live link: spawned %s (node %d) at %v, model bounds %v..%v x %.2f", a.name, id, base, a.bmin, a.bmax, sc)
}
