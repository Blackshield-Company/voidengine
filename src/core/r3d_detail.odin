package voidengine

import "core:math"

// Authored detail maps: small tileable surface patterns (stone grit and
// cracks, plaster, wood grain, bark ridges, roof tile rows, straw fibre)
// generated here from seeded periodic noise, so they ship as code and not as
// downloaded images. A material picks one with `R3D_Material.detail`; the PBR
// shader samples it triplanar in world space near the camera (most kit
// materials are flat colours with palette UVs, so UV tiling would not work).
//
// Texel layout (RGBA8): RG = tangent-space normal XY (0.5 = flat), B = 1,
// A = height (cavity; the shader darkens and roughens the low parts).

R3D_Detail :: enum u8 {
    None,
    Stone,
    Plaster,
    Wood,
    Bark,
    Tiles,
    Fibre,
}

R3D_DETAIL_SIZE :: 256

// Default world-space repeats per metre and strength per kind (used when the
// material leaves detail_scale / detail_strength at 0).
r3d_detail_defaults :: proc "contextless" (k: R3D_Detail) -> (scale, strength: f32) {
    switch k {
    case .None:    return 0, 0
    case .Stone:   return 0.8, 1.0
    case .Plaster: return 0.6, 0.7
    case .Wood:    return 0.7, 0.8
    case .Bark:    return 0.9, 1.0
    case .Tiles:   return 1.0, 1.0
    case .Fibre:   return 1.5, 0.8
    }
    return 0, 0
}

// Default relief in metres between the highest and lowest point of a kind, for
// parallax on models (R3D_Material.parallax overrides it).
r3d_detail_relief :: proc "contextless" (k: R3D_Detail) -> f32 {
    switch k {
    case .None:    return 0
    case .Stone:   return 0.03
    case .Plaster: return 0.008
    case .Wood:    return 0.01
    case .Bark:    return 0.03
    case .Tiles:   return 0.04
    case .Fibre:   return 0.03
    }
    return 0
}

@(private="file")
dt_hash :: proc "contextless" (x, y: int, seed: u32) -> f32 {
    h := u32(x) * 0x8da6b343 ~ u32(y) * 0xd8163841 ~ seed * 0xcb1ab31f
    h ~= h >> 13
    h *= 0x5bd1e995
    h ~= h >> 15
    return f32(h & 0xffffff) / f32(0xffffff)
}

// Value noise with the lattice wrapped at (px, py) cells: tiles over [0,1)^2.
@(private="file")
dt_noise :: proc "contextless" (u, v: f32, px, py: int, seed: u32) -> f32 {
    x := u * f32(px)
    y := v * f32(py)
    xi := int(math.floor(x)); yi := int(math.floor(y))
    fx := x - f32(xi); fy := y - f32(yi)
    sx := fx * fx * (3 - 2 * fx); sy := fy * fy * (3 - 2 * fy)
    w :: proc "contextless" (i, p: int) -> int { return ((i % p) + p) % p }
    x0 := w(xi, px); x1 := w(xi + 1, px); y0 := w(yi, py); y1 := w(yi + 1, py)
    a := dt_hash(x0, y0, seed); b := dt_hash(x1, y0, seed)
    c := dt_hash(x0, y1, seed); d := dt_hash(x1, y1, seed)
    return math.lerp(math.lerp(a, b, sx), math.lerp(c, d, sx), sy)
}

@(private="file")
dt_fbm :: proc "contextless" (u, v: f32, px, py, octaves: int, seed: u32) -> f32 {
    s, amp, tot: f32 = 0, 1, 0
    ppx, ppy := px, py
    for o in 0 ..< octaves {
        s += dt_noise(u, v, ppx, ppy, seed + u32(o) * 101) * amp
        tot += amp
        amp *= 0.5
        ppx *= 2; ppy *= 2
    }
    return s / tot
}

// Tileable cellular noise: distance to the nearest and second-nearest of one
// jittered point per cell (n x n cells), in cell units.
@(private="file")
dt_cells :: proc "contextless" (u, v: f32, n: int, seed: u32) -> (f1, f2: f32) {
    x := u * f32(n); y := v * f32(n)
    xi := int(math.floor(x)); yi := int(math.floor(y))
    f1, f2 = 9, 9
    for oy in -1 ..= 1 {
        for ox in -1 ..= 1 {
            cx := xi + ox; cy := yi + oy
            wx := ((cx % n) + n) % n; wy := ((cy % n) + n) % n
            px := f32(cx) + 0.15 + 0.7 * dt_hash(wx, wy, seed)
            py := f32(cy) + 0.15 + 0.7 * dt_hash(wx, wy, seed + 7)
            d := math.sqrt((px - x) * (px - x) + (py - y) * (py - y))
            if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
        }
    }
    return
}

// Height in [0,1] at (u, v) in [0,1)^2; periodic in both axes. The V axis is
// "up" on walls (the shader maps world Y to V on the side planes), so bark
// ridges and straw run vertically and tile rows horizontally.
r3d_detail_height :: proc (k: R3D_Detail, u, v: f32) -> f32 {
    switch k {
    case .None:
        return 0.5
    case .Stone:
        f1, f2 := dt_cells(u, v, 6, 11)
        crack := math.smoothstep(f32(0.0), f32(0.12), f2 - f1)
        grit := dt_fbm(u, v, 8, 8, 5, 12)
        return clamp(0.55 * grit + 0.45 * crack * (0.7 + 0.3 * dt_noise(u, v, 6, 6, 13)), 0, 1)
    case .Plaster:
        n := dt_fbm(u, v, 6, 6, 6, 21)
        pits := math.smoothstep(f32(0.72), f32(0.8), dt_noise(u, v, 24, 24, 22))
        return clamp(n * n * 1.3 - 0.35 * pits, 0, 1)
    case .Wood:
        // grain along U: stretched noise warps parallel lines
        warp := dt_fbm(u, v, 2, 12, 3, 31)
        lines := 0.5 + 0.5 * math.sin((v * 24 + warp * 3.2) * 2 * math.PI)
        fine := dt_noise(u, v, 4, 96, 32)
        return clamp(0.65 * lines * lines + 0.35 * fine, 0, 1)
    case .Bark:
        // vertical ridges (along V), ridged noise stretched 8:1
        r := dt_fbm(u, v, 14, 2, 4, 41)
        ridge := 1 - abs(2 * r - 1)
        fine := dt_fbm(u, v, 16, 16, 3, 42)
        return clamp(0.75 * ridge * ridge + 0.25 * fine, 0, 1)
    case .Tiles:
        // 8 rows of 6 tiles, every other row offset half a tile; each tile
        // slopes down toward its lower edge with a dark gap above the next row
        rows :: 8
        cols :: 6
        y := v * rows
        row := int(math.floor(y))
        fy := y - f32(row)
        x := u * cols + (row % 2 == 1 ? 0.5 : 0)
        col := int(math.floor(x))
        fx := x - f32(col)
        edge := math.smoothstep(f32(0), f32(0.06), fx) * (1 - math.smoothstep(f32(0.94), f32(1), fx))
        slope := 0.35 + 0.65 * fy
        jit := dt_hash(((col % cols) + cols) % cols, row % rows, 51) * 0.15
        grain := dt_noise(u, v, 32, 32, 52) * 0.15
        return clamp((slope - jit) * edge * 0.85 + grain, 0, 1)
    case .Fibre:
        s := dt_fbm(u, v, 48, 3, 3, 61)
        return clamp(s * s * 1.4, 0, 1)
    }
    return 0.5
}

// Bump amplitude (height units per texel gradient -> normal tilt).
@(private="file")
dt_bump :: proc "contextless" (k: R3D_Detail) -> f32 {
    switch k {
    case .None:    return 0
    case .Stone:   return 3.0
    case .Plaster: return 1.6
    case .Wood:    return 1.4
    case .Bark:    return 3.4
    case .Tiles:   return 2.6
    case .Fibre:   return 2.0
    }
    return 0
}

// RGBA8 texels, size x size, for one kind (caller deletes). None -> nil.
r3d_detail_generate :: proc(k: R3D_Detail, size: int = R3D_DETAIL_SIZE, allocator := context.allocator) -> []u8 {
    if k == .None || size < 4 { return nil }
    hs := make([]f32, size * size)
    defer delete(hs)
    inv := 1 / f32(size)
    for y in 0 ..< size {
        for x in 0 ..< size {
            hs[y * size + x] = r3d_detail_height(k, (f32(x) + 0.5) * inv, (f32(y) + 0.5) * inv)
        }
    }
    out := make([]u8, size * size * 4, allocator)
    amp := dt_bump(k) * f32(size) / 256
    for y in 0 ..< size {
        for x in 0 ..< size {
            at :: proc(hs: []f32, size, x, y: int) -> f32 {
                return hs[(((y % size) + size) % size) * size + (((x % size) + size) % size)]
            }
            dx := (at(hs, size, x + 1, y) - at(hs, size, x - 1, y)) * 0.5 * amp
            dy := (at(hs, size, x, y + 1) - at(hs, size, x, y - 1)) * 0.5 * amp
            n := [3]f32{-dx, -dy, 1}
            l := math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
            n /= l
            i := (y * size + x) * 4
            out[i + 0] = u8(clamp(n.x * 0.5 + 0.5, 0, 1) * 255 + 0.5)
            out[i + 1] = u8(clamp(n.y * 0.5 + 0.5, 0, 1) * 255 + 0.5)
            out[i + 2] = u8(clamp(n.z, 0, 1) * 255 + 0.5)
            out[i + 3] = u8(clamp(hs[y * size + x], 0, 1) * 255 + 0.5)
        }
    }
    return out
}

// Material name -> detail kind for kit-style names ("Stone_Dark", "Wood_Side",
// "Bark_NormalTree", "RoofTiles", "Plaster", "Hay"...). Unknown -> None.
r3d_detail_for_name :: proc(name: string) -> R3D_Detail {
    has :: proc(s, sub: string) -> bool {
        if len(sub) > len(s) { return false }
        for i in 0 ..= len(s) - len(sub) {
            ok := true
            for j in 0 ..< len(sub) {
                a := s[i + j]; b := sub[j]
                if a >= 'A' && a <= 'Z' { a += 32 }
                if a != b { ok = false; break }
            }
            if ok { return true }
        }
        return false
    }
    switch {
    case has(name, "roof") || has(name, "tile"): return .Tiles
    case has(name, "bark"):                      return .Bark
    case has(name, "wood") || has(name, "plank"): return .Wood
    case has(name, "stone") || has(name, "rock") || has(name, "brick"): return .Stone
    case has(name, "plaster") || has(name, "stucco"): return .Plaster
    case has(name, "hay") || has(name, "straw") || has(name, "thatch"): return .Fibre
    }
    return .None
}
