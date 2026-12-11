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

import "core:fmt"
import "core:math"
import ve "../../src/core"

Live_Link :: struct {
    on:    bool,
    proto: ve.Ed_Proto,
    link:  ve.Ed_Link,
    look:  ve.Ed_Id,
}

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
    ve.ed_end_group(ed)
    ll.proto.dirty = false
    ll.proto.on_change_user = g
    ll.proto.on_change = proc(user: rawptr, ev: ve.Ed_Event, cmd: ^ve.Ed_Cmd) {
        g := (^Game)(user)
        if cmd.target == g.live.look { live_link_pull(g) }
    }
    ll.on = true
    fmt.printfln("templar_valley: editor link on 127.0.0.1:%d (Look node %d)", ll.link.port, ll.look)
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

live_link_poll :: proc(g: ^Game) {
    if g.live.on { ve.ed_link_poll(&g.live.link, &g.live.proto) }
}

live_link_stop :: proc(g: ^Game) {
    if !g.live.on { return }
    ve.ed_link_close(&g.live.link)
    ve.ed_proto_destroy(&g.live.proto)
    g.live.on = false
}
