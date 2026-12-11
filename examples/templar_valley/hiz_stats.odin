package templar_valley

// --hiz-stats (rendering roadmap Phase 8g): after each shot, read the depth
// pyramid back and count the props the shot drew (in range and in the
// frustum) that the Hi-Z test would have culled against that frame's depth:
// the headroom GPU occlusion culling has on that view.

import "core:fmt"
import "core:math/linalg"
import ve "../../src/core"

hiz_report :: proc(g: ^Game, label: string) {
    r := g.r
    if !r.hiz.valid { fmt.printfln("templar_valley: %s hiz: no pyramid (needs GL 4.3+)", label); return }
    levels := make([][]f32, int(r.hiz.levels), context.temp_allocator)
    sizes := make([][2]i32, int(r.hiz.levels), context.temp_allocator)
    for l in 0 ..< r.hiz.levels {
        px, w, h := ve.gl3d_hiz_read_level(r, l, context.temp_allocator)
        levels[l] = px
        sizes[l] = {w, h}
    }
    vp := r.hiz.vp
    fr := ve.r3d_frustum_from_matrix(vp, true)
    eye := g.cam.position
    tested, occluded: [3]int // trees, buildings, clutter
    for &p in g.props {
        k := p.kind == 't' ? 0 : (p.kind == 'b' ? 1 : 2)
        rng := p.kind == 't' ? TREE_RANGE : (p.kind == 'b' ? BUILDING_RANGE : CLUTTER_RANGE)
        if linalg.length(p.center - eye) - p.radius > rng || !ve.r3d_frustum_sphere(&fr, p.center, p.radius) { continue }
        tested[k] += 1
        lo, hi, z, ok := ve.r3d_hiz_project_sphere(p.center, p.radius, vp)
        if !ok { continue }
        lo = linalg.clamp(lo, [2]f32{0, 0}, [2]f32{1, 1})
        hi = linalg.clamp(hi, [2]f32{0, 0}, [2]f32{1, 1})
        l := ve.r3d_hiz_pick_level(lo, hi, r.hiz.size, r.hiz.levels)
        sz := sizes[l]
        tx := proc(u: f32, n: i32) -> i32 { return max(min(i32(u * f32(n)), n - 1), 0) }
        ax, ay, bx, by := tx(lo.x, sz.x), tx(lo.y, sz.y), tx(hi.x, sz.x), tx(hi.y, sz.y)
        px := levels[l]
        at := proc(px: []f32, w, x, y: i32) -> f32 { return px[y * w + x] }
        if ve.r3d_hiz_occluded(z, {at(px, sz.x, ax, ay), at(px, sz.x, bx, ay), at(px, sz.x, ax, by), at(px, sz.x, bx, by)}) { occluded[k] += 1 }
    }
    fmt.printfln("templar_valley: %s hiz %dx%d/%d occluded trees %d/%d buildings %d/%d clutter %d/%d", label,
        r.hiz.size.x, r.hiz.size.y, r.hiz.levels, occluded[0], tested[0], occluded[1], tested[1], occluded[2], tested[2])
}
