package voidengine

// Small verlet cloth (cloaks, banners): a w x h particle grid with structural
// and shear distance constraints, pinned particles driven by the caller
// (e.g. shoulder bones), and capsule colliders (body, horse back). Fixed
// step, fixed iteration order, no allocation per step: the same inputs give
// bit-identical results, so it can run inside deterministic fixtures.

import "core:math/linalg"

R3D_Cloth_Capsule :: struct {
    a, b:   [3]f32,
    radius: f32,
}

R3D_Cloth :: struct {
    w, h:        int,
    pos, prev:   [dynamic][3]f32,
    pinned:      [dynamic]bool,
    links:       [dynamic]R3D_Cloth_Link,
    damping:     f32, // velocity kept per step (0..1)
    iterations:  int,
    gravity:     [3]f32,
}

R3D_Cloth_Link :: struct {
    a, b: i32,
    rest: f32,
}

// Grid laid out from `origin` along `right` (columns) and `down` (rows),
// `spacing` metres apart; the top row is pinned.
r3d_cloth_init :: proc(c: ^R3D_Cloth, w, h: int, origin, right, down: [3]f32, spacing: f32) {
    c.w, c.h = max(w, 2), max(h, 2)
    c.damping = 0.985
    c.iterations = 6
    c.gravity = {0, -9.81, 0}
    n := c.w * c.h
    resize(&c.pos, n); resize(&c.prev, n); resize(&c.pinned, n)
    clear(&c.links)
    r := linalg.normalize(right); d := linalg.normalize(down)
    for y in 0 ..< c.h {
        for x in 0 ..< c.w {
            i := y * c.w + x
            c.pos[i] = origin + r * (f32(x) * spacing) + d * (f32(y) * spacing)
            c.prev[i] = c.pos[i]
            c.pinned[i] = y == 0
        }
    }
    link :: proc(c: ^R3D_Cloth, a, b: int) {
        append(&c.links, R3D_Cloth_Link{i32(a), i32(b), linalg.length(c.pos[a] - c.pos[b])})
    }
    for y in 0 ..< c.h {
        for x in 0 ..< c.w {
            i := y * c.w + x
            if x + 1 < c.w { link(c, i, i + 1) }
            if y + 1 < c.h { link(c, i, i + c.w) }
            if x + 1 < c.w && y + 1 < c.h { link(c, i, i + c.w + 1); link(c, i + 1, i + c.w) }
        }
    }
}

r3d_cloth_destroy :: proc(c: ^R3D_Cloth) {
    delete(c.pos); delete(c.prev); delete(c.pinned); delete(c.links)
    c^ = {}
}

// Move the pinned top row to `pins` (one per column) and teleport the whole
// cloth by the same offset as pin 0 when it jumped more than `snap` metres
// (respawn, mount), so it never stretches across the map.
r3d_cloth_set_pins :: proc(c: ^R3D_Cloth, pins: [][3]f32, snap: f32 = 2) {
    if len(pins) == 0 { return }
    jump := pins[0] - c.pos[0]
    if linalg.length(jump) > snap {
        for i in 0 ..< len(c.pos) { c.pos[i] += jump; c.prev[i] += jump }
    }
    for x in 0 ..< min(c.w, len(pins)) {
        c.pos[x] = pins[x]
        c.prev[x] = pins[x]
    }
}

@(private="file")
cloth_push_out_capsule :: proc(p: [3]f32, cap: R3D_Cloth_Capsule) -> [3]f32 {
    ab := cap.b - cap.a
    l2 := linalg.dot(ab, ab)
    t: f32 = 0
    if l2 > 1e-9 { t = clamp(linalg.dot(p - cap.a, ab) / l2, 0, 1) }
    q := cap.a + ab * t
    d := p - q
    dist := linalg.length(d)
    if dist >= cap.radius { return p }
    if dist < 1e-6 { return q + [3]f32{0, 0, -cap.radius} } // degenerate: push backward
    return q + d * (cap.radius / dist)
}

// One fixed step: verlet integrate free particles, then relax the links and
// push particles out of the capsules.
r3d_cloth_step :: proc(c: ^R3D_Cloth, dt: f32, capsules: []R3D_Cloth_Capsule, wind: [3]f32 = {}) {
    acc := c.gravity + wind
    for i in 0 ..< len(c.pos) {
        if c.pinned[i] { continue }
        p := c.pos[i]
        v := (p - c.prev[i]) * c.damping
        c.prev[i] = p
        c.pos[i] = p + v + acc * (dt * dt)
    }
    for _ in 0 ..< c.iterations {
        for l in c.links {
            a, b := int(l.a), int(l.b)
            d := c.pos[b] - c.pos[a]
            len_d := linalg.length(d)
            if len_d < 1e-7 { continue }
            diff := (len_d - l.rest) / len_d
            pa, pb := c.pinned[a], c.pinned[b]
            if pa && pb { continue }
            if pa {
                c.pos[b] -= d * diff
            } else if pb {
                c.pos[a] += d * diff
            } else {
                c.pos[a] += d * (diff * 0.5)
                c.pos[b] -= d * (diff * 0.5)
            }
        }
        for i in 0 ..< len(c.pos) {
            if c.pinned[i] { continue }
            for cap in capsules { c.pos[i] = cloth_push_out_capsule(c.pos[i], cap) }
        }
    }
}

// Triangle mesh of the cloth (two-sided cloak: one sheet, the material is
// double-sided), smooth normals from the grid; uv u across, v down.
r3d_cloth_mesh :: proc(c: ^R3D_Cloth, m: ^R3D_Mesh_Data) {
    clear(&m.vertices); clear(&m.indices)
    for y in 0 ..< c.h {
        for x in 0 ..< c.w {
            i := y * c.w + x
            xl := max(x - 1, 0); xr := min(x + 1, c.w - 1)
            yu := max(y - 1, 0); yd := min(y + 1, c.h - 1)
            tx := c.pos[y * c.w + xr] - c.pos[y * c.w + xl]
            ty := c.pos[yd * c.w + x] - c.pos[yu * c.w + x]
            n := linalg.cross(ty, tx)
            ln := linalg.length(n)
            n = ln > 1e-8 ? n / ln : [3]f32{0, 0, -1}
            append(&m.vertices, R3D_Vertex{pos = c.pos[i], normal = n, uv = {f32(x) / f32(c.w - 1), f32(y) / f32(c.h - 1)}})
        }
    }
    for y in 0 ..< c.h - 1 {
        for x in 0 ..< c.w - 1 {
            i := u32(y * c.w + x); w := u32(c.w)
            append(&m.indices, i, i + w, i + 1, i + 1, i + w, i + w + 1)
        }
    }
}
