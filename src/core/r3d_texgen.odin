package voidengine

// Procedural PBR surfaces for games and samples that ship no texture files:
// tileable height fields for a few common materials, turned into a base
// colour image, a tangent-space normal map and an ORM image (R occlusion,
// G roughness, B metallic, glTF layout), added to a model as one material.
//
//   mat := ve.r3d_model_add_surface(&model, .Flagstones, 256, seed = 3, tint = {0.52, 0.50, 0.47})
//
// Everything wraps at the image edges (periodic lattice noise), so boxes
// with world-space UVs (r3d_box_world_uv) tile without seams. Deterministic
// per (kind, size, seed, tint).

import "core:math"

R3D_Surface_Kind :: enum u8 {
    Flagstones, // laid stone slabs with sunken grout
    Rock,       // rough natural stone
    Planks,     // wooden boards with grain and gaps
    Cloth,      // woven fabric
    Ground,     // dirt with patches of grass
    Plaster,    // weathered lime wash over stone
}

@(private = "file")
tg_hash :: proc "contextless" (x, y: int, seed: u32) -> f32 {
    h := u32(x) * 374761393 + u32(y) * 668265263 + seed * 2246822519
    h = (h ~ (h >> 13)) * 1274126177
    h ~= h >> 16
    return f32(h & 0xffffff) / f32(0xffffff)
}

// Periodic value noise in [0, 1]: lattice `period` cells across one tile.
@(private = "file")
tg_value :: proc "contextless" (u, v: f32, period: int, seed: u32) -> f32 {
    x, y := u * f32(period), v * f32(period)
    xi, yi := int(math.floor(x)), int(math.floor(y))
    fx, fy := x - f32(xi), y - f32(yi)
    sx, sy := fx * fx * (3 - 2 * fx), fy * fy * (3 - 2 * fy)
    w :: proc "contextless" (i, p: int) -> int { return ((i % p) + p) % p }
    a := tg_hash(w(xi, period), w(yi, period), seed)
    b := tg_hash(w(xi + 1, period), w(yi, period), seed)
    c := tg_hash(w(xi, period), w(yi + 1, period), seed)
    d := tg_hash(w(xi + 1, period), w(yi + 1, period), seed)
    return math.lerp(math.lerp(a, b, sx), math.lerp(c, d, sx), sy)
}

@(private = "file")
tg_fbm :: proc "contextless" (u, v: f32, period, octaves: int, seed: u32) -> f32 {
    sum, amp, norm := f32(0), f32(0.5), f32(0)
    p := period
    for o in 0 ..< octaves {
        sum += tg_value(u, v, p, seed + u32(o) * 101) * amp
        norm += amp
        amp *= 0.5
        p *= 2
    }
    return sum / norm
}

// Height (0..1), colour (linear-ish 0..1) and roughness of one texel.
@(private = "file")
tg_sample :: proc "contextless" (kind: R3D_Surface_Kind, u, v: f32, seed: u32, tint: [3]f32) -> (h: f32, col: [3]f32, rough: f32) {
    n := tg_fbm(u, v, 8, 5, seed)
    fine := tg_fbm(u, v, 32, 3, seed + 7)
    switch kind {
    case .Flagstones:
        // 4 rows of slabs, each row offset, slab widths vary
        rows :: 4
        ry := v * rows
        row := int(math.floor(ry))
        fy := ry - f32(row)
        off := tg_hash(row % rows, 0, seed) * 0.5
        cols := 3 + int(tg_hash(row % rows, 1, seed) * 2.0)
        rx := math.mod(u + off, 1) * f32(cols)
        col_i := int(math.floor(rx))
        fx := rx - f32(col_i)
        edge := min(min(fx, 1 - fx) / f32(cols) * rows, min(fy, 1 - fy)) // distance to the grout, in row units
        grout := math.smoothstep(f32(0.006), f32(0.03), edge + (n - 0.5) * 0.025)
        slab := tg_hash(row % rows, col_i % cols + 10, seed)
        h = grout * (0.75 + 0.15 * slab + 0.1 * fine) + (1 - grout) * 0.1 * n
        shade := 0.7 + 0.45 * slab + 0.35 * (n - 0.5) + 0.2 * (fine - 0.5)
        warm := [3]f32{1 + 0.12 * (slab - 0.5), 1, 1 - 0.12 * (slab - 0.5)}
        col = tint * warm * shade * (0.3 + 0.7 * grout)
        rough = 0.92 - 0.12 * grout * slab
    case .Rock:
        ridge := 1 - abs(2 * n - 1)
        h = 0.6 * n + 0.25 * ridge + 0.15 * fine
        col = tint * (0.7 + 0.5 * (n - 0.5) + 0.25 * fine)
        rough = 0.9
    case .Planks:
        boards :: 6
        rv := v * boards
        b := int(math.floor(rv))
        fv := rv - f32(b)
        shift := tg_hash(b % boards, 3, seed)
        grain := tg_fbm(math.mod(u + shift, 1), v * 0.5, 2, 4, seed + 31) // long, stretched along u
        rings := 0.5 + 0.5 * math.sin((grain * 18 + fv * 2) * math.PI)
        gap := math.smoothstep(f32(0.0), f32(0.06), min(fv, 1 - fv))
        jt := math.mod(u + shift, 1) // one butt joint per board
        joint := math.smoothstep(f32(0.0), f32(0.01), min(jt, 1 - jt))
        gap *= joint
        board := 0.8 + 0.35 * tg_hash(b % boards, 4, seed)
        h = gap * (0.8 + 0.1 * rings + 0.1 * fine)
        col = tint * board * (0.75 + 0.25 * rings) * (0.35 + 0.65 * gap)
        rough = 0.72 + 0.12 * (1 - rings)
    case .Cloth:
        weave := 0.5 + 0.25 * math.sin(u * 128 * math.PI) + 0.25 * math.sin(v * 128 * math.PI)
        h = 0.5 * weave + 0.3 * n + 0.2 * fine
        col = tint * (0.82 + 0.2 * weave + 0.2 * (n - 0.5))
        rough = 0.95
    case .Ground:
        grass := math.smoothstep(f32(0.45), f32(0.62), tg_fbm(u, v, 4, 4, seed + 77))
        pebble := math.smoothstep(f32(0.72), f32(0.8), fine)
        h = 0.5 * n + 0.3 * pebble + 0.2 * grass * fine
        dirt := tint * (0.8 + 0.4 * (n - 0.5))
        green := [3]f32{0.20, 0.30, 0.11} * (0.7 + 0.6 * fine)
        col = dirt * (1 - grass) + green * grass
        col = col * (1 - pebble * 0.3) + [3]f32{0.5, 0.48, 0.45} * pebble * 0.3
        rough = 0.95 - 0.1 * grass
    case .Plaster:
        flake := math.smoothstep(f32(0.58), f32(0.66), n)
        h = 0.6 + 0.2 * fine - 0.4 * flake
        stone := [3]f32{0.42, 0.40, 0.37}
        col = (tint * (0.9 + 0.15 * (fine - 0.5))) * (1 - flake) + stone * (0.8 + 0.3 * fine) * flake
        rough = 0.88
    }
    return
}

// Base colour (sRGB), normal and ORM images of one surface, size x size RGBA8.
r3d_surface_images :: proc(kind: R3D_Surface_Kind, size: int, seed: u32, tint: [3]f32, metallic: f32 = 0, allocator := context.allocator) -> (albedo, normal, orm: []u8) {
    n := size * size
    hgt := make([]f32, n, context.temp_allocator)
    albedo = make([]u8, n * 4, allocator)
    normal = make([]u8, n * 4, allocator)
    orm = make([]u8, n * 4, allocator)
    rough := make([]f32, n, context.temp_allocator)
    to8 :: proc "contextless" (x: f32) -> u8 { return u8(max(0, min(1, x)) * 255 + 0.5) }
    for y in 0 ..< size {
        for x in 0 ..< size {
            u, v := (f32(x) + 0.5) / f32(size), (f32(y) + 0.5) / f32(size)
            h, c, r := tg_sample(kind, u, v, seed, tint)
            i := y * size + x
            hgt[i], rough[i] = h, r
            albedo[i * 4 + 0] = to8(math.pow(max(c.r, 0), 1 / 2.2))
            albedo[i * 4 + 1] = to8(math.pow(max(c.g, 0), 1 / 2.2))
            albedo[i * 4 + 2] = to8(math.pow(max(c.b, 0), 1 / 2.2))
            albedo[i * 4 + 3] = 255
        }
    }
    strength := f32(size) / 64 // height in texels per unit
    for y in 0 ..< size {
        for x in 0 ..< size {
            at :: proc "contextless" (h: []f32, x, y, s: int) -> f32 { return h[((y + s) % s) * s + ((x + s) % s)] }
            dx := (at(hgt, x + 1, y, size) - at(hgt, x - 1, y, size)) * strength
            dy := (at(hgt, x, y + 1, size) - at(hgt, x, y - 1, size)) * strength
            l := math.sqrt(dx * dx + dy * dy + 1)
            i := y * size + x
            normal[i * 4 + 0] = to8(-dx / l * 0.5 + 0.5)
            normal[i * 4 + 1] = to8(dy / l * 0.5 + 0.5) // OpenGL convention (+Y up the image)
            normal[i * 4 + 2] = to8(1 / l * 0.5 + 0.5)
            normal[i * 4 + 3] = 255
            // occlusion: how far below its neighbourhood a texel sits
            avg := (at(hgt, x + 2, y, size) + at(hgt, x - 2, y, size) + at(hgt, x, y + 2, size) + at(hgt, x, y - 2, size)) * 0.25
            ao := 1 - max(0, avg - hgt[i]) * 2.5
            orm[i * 4 + 0] = to8(ao)
            orm[i * 4 + 1] = to8(rough[i])
            orm[i * 4 + 2] = to8(metallic)
            orm[i * 4 + 3] = 255
        }
    }
    return
}

// The height the normal map of r3d_surface_images is made from, as an image
// (grey, white = the surface): R3D_Material.height_tex for parallax.
r3d_surface_height_image :: proc(kind: R3D_Surface_Kind, size: int, seed: u32, allocator := context.allocator) -> []u8 {
    px := make([]u8, size * size * 4, allocator)
    for y in 0 ..< size {
        for x in 0 ..< size {
            h, _, _ := tg_sample(kind, (f32(x) + 0.5) / f32(size), (f32(y) + 0.5) / f32(size), seed, {1, 1, 1})
            i := (y * size + x) * 4
            v := u8(max(0, min(1, h)) * 255 + 0.5)
            px[i], px[i + 1], px[i + 2], px[i + 3] = v, v, v, 255
        }
    }
    return px
}

// Add the surface's three images and a material using them; returns the
// material index. `scale`: texture repeats per metre with r3d_box_world_uv.
// `relief` > 0 adds its height image too, that many metres deep (parallax).
r3d_model_add_surface :: proc(m: ^R3D_Model, kind: R3D_Surface_Kind, size: int, seed: u32, tint: [3]f32, metallic: f32 = 0, relief: f32 = 0) -> int {
    a, nrm, o := r3d_surface_images(kind, size, seed, tint, metallic)
    base := len(m.images)
    append(&m.images, R3D_Image{name = "", width = size, height = size, pixels = a})
    append(&m.images, R3D_Image{name = "", width = size, height = size, pixels = nrm})
    append(&m.images, R3D_Image{name = "", width = size, height = size, pixels = o})
    mt := r3d_default_material()
    mt.base_color = {1, 1, 1, 1}
    mt.roughness = 1
    mt.metallic = 1 // scaled by the ORM image
    mt.base_color_tex = base
    mt.normal_tex = base + 1
    mt.metal_rough_tex = base + 2
    mt.occlusion_tex = base + 2
    mt.normal_scale = 1
    mt.occlusion_strength = 1
    if relief > 0 {
        append(&m.images, R3D_Image{name = "", width = size, height = size, pixels = r3d_surface_height_image(kind, size, seed)})
        mt.height_tex = base + 3
        mt.parallax = relief
    }
    append(&m.materials, mt)
    return len(m.materials) - 1
}

// A box mesh (centre, half extents, yaw about +Y) with world-space UVs:
// `tiling` texture repeats per metre on every face, so stacked and resized
// boxes share one continuous texture.
r3d_box_world_uv :: proc(centre, half: [3]f32, yaw: f32 = 0, tiling: f32 = 0.5) -> (m: R3D_Mesh_Data) {
    m = r3d_mesh_cube()
    c, s := math.cos(yaw), math.sin(yaw)
    for &v in m.vertices {
        p := v.pos * 2 * half // local, scaled
        // UVs from the face plane, in metres
        n := v.normal
        if abs(n.y) > 0.5 { v.uv = {p.x, p.z} } else if abs(n.x) > 0.5 { v.uv = {p.z, -p.y} } else { v.uv = {p.x, -p.y} }
        v.uv *= tiling
        v.pos = centre + {p.x * c + p.z * s, p.y, -p.x * s + p.z * c}
        v.normal = {n.x * c + n.z * s, n.y, -n.x * s + n.z * c}
    }
    return
}
