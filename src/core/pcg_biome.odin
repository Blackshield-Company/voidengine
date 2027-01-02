package voidengine

import "core:math"

// ============================================================================
// pcg_biome — noise-driven maps (genre Phase 5, docs/PROCGEN.md): height,
// moisture and temperature fields from the engine's noise (noise_fnl.odin),
// classified into biomes by a small height x moisture x temperature table.
// The same Biome_Map feeds a 2D tile grid (biome_map_to_tilemap, or just
// biome_at) and the 3D terrain (biome_map_to_heightfield fills an
// R3D_Heightfield of terrain3d.odin). Deterministic for the seed: each field
// has its own sub-seed (rng_seed_derive).
//
//   m := biome_map_generate(96, 64, BIOME_PARAMS_DEFAULT, seed)
//   b := biome_at(&m, x, y)            // .Grassland, .Forest, .Ocean ...
//   c := BIOME_COLORS[b]
//   biome_map_destroy(&m)
// ============================================================================

Biome :: enum u8 {
    Ocean,       // deep water
    Coast,       // shallow water
    Beach,
    Desert,
    Savanna,
    Grassland,
    Forest,
    Rainforest,
    Swamp,
    Taiga,
    Tundra,
    Snow,
    Hills,
    Mountain,
}

BIOME_NAMES := [Biome]string{
    .Ocean = "ocean", .Coast = "coast", .Beach = "beach", .Desert = "desert", .Savanna = "savanna",
    .Grassland = "grassland", .Forest = "forest", .Rainforest = "rainforest", .Swamp = "swamp",
    .Taiga = "taiga", .Tundra = "tundra", .Snow = "snow", .Hills = "hills", .Mountain = "mountain",
}

BIOME_COLORS := [Biome][3]u8{
    .Ocean = {22, 48, 96}, .Coast = {44, 92, 150}, .Beach = {216, 200, 150}, .Desert = {222, 186, 112},
    .Savanna = {178, 176, 84}, .Grassland = {112, 168, 74}, .Forest = {52, 118, 58}, .Rainforest = {28, 92, 52},
    .Swamp = {70, 96, 72}, .Taiga = {74, 110, 96}, .Tundra = {150, 158, 140}, .Snow = {236, 240, 246},
    .Hills = {128, 132, 96}, .Mountain = {120, 112, 108},
}

biome_is_water :: proc "contextless" (b: Biome) -> bool { return b == .Ocean || b == .Coast }

Biome_Params :: struct {
    frequency:     f32, // base noise frequency in cells (height)
    octaves:       i32,
    sea_level:     f32, // height 0..1 below which is water
    shallow:       f32, // band above deep water that is coast
    beach:         f32, // band above the sea that is beach
    hill_level:    f32,
    mountain_level: f32,
    island:        f32, // 0 = none, 1 = strong falloff towards the edges (an island / continent)
    moisture_freq: f32,
    temp_lapse:    f32, // how much colder per unit of height above the sea
    latitude:      f32, // 0 = no north-south gradient, 1 = cold poles at top and bottom
}

BIOME_PARAMS_DEFAULT :: Biome_Params{
    frequency = 0.035, octaves = 5, sea_level = 0.42, shallow = 0.06, beach = 0.025,
    hill_level = 0.68, mountain_level = 0.78, island = 0.7, moisture_freq = 0.05, temp_lapse = 0.9, latitude = 0.6,
}

Biome_Map :: struct {
    w, h:        int,
    height:      []f32, // 0..1
    moisture:    []f32, // 0..1
    temperature: []f32, // 0..1
    biome:       []Biome,
}

// The table: height bands first (water, beach, mountains), then temperature
// and moisture pick the land biome.
biome_classify :: proc "contextless" (p: Biome_Params, height, moisture, temperature: f32) -> Biome {
    if height < p.sea_level - p.shallow { return .Ocean }
    if height < p.sea_level { return .Coast }
    if height < p.sea_level + p.beach { return temperature < 0.2 ? .Tundra : .Beach }
    if height >= p.mountain_level { return temperature < 0.35 ? .Snow : .Mountain }
    if height >= p.hill_level { return temperature < 0.25 ? .Snow : .Hills }
    switch {
    case temperature < 0.18: return moisture < 0.5 ? .Tundra : .Snow
    case temperature < 0.36: return moisture < 0.35 ? .Tundra : .Taiga
    case temperature < 0.68:
        switch {
        case moisture < 0.25: return .Desert
        case moisture < 0.5: return .Grassland
        case moisture < 0.78: return .Forest
        case: return .Swamp
        }
    case:
        switch {
        case moisture < 0.3: return .Desert
        case moisture < 0.5: return .Savanna
        case moisture < 0.72: return .Forest
        case: return .Rainforest
        }
    }
}

@(private = "file")
noise01 :: proc(n: ^FNL_Noise, x, y: f32) -> f32 { return math.clamp(fnl_noise_2d(n, x, y) * 0.5 + 0.5, 0, 1) }

biome_map_generate :: proc(w, h: int, p: Biome_Params, seed: u64, allocator := context.allocator) -> (m: Biome_Map) {
    m.w, m.h = w, h
    m.height = make([]f32, w * h, allocator)
    m.moisture = make([]f32, w * h, allocator)
    m.temperature = make([]f32, w * h, allocator)
    m.biome = make([]Biome, w * h, allocator)
    hn := fnl_godot(i32(rng_seed_derive(seed, 1) & 0x7fffffff), p.frequency, .FBm, p.octaves)
    mn := fnl_godot(i32(rng_seed_derive(seed, 2) & 0x7fffffff), p.moisture_freq, .FBm, 4)
    tn := fnl_godot(i32(rng_seed_derive(seed, 3) & 0x7fffffff), p.moisture_freq * 0.6, .FBm, 3)
    for y in 0 ..< h {
        for x in 0 ..< w {
            i := y * w + x
            hv := noise01(&hn, f32(x), f32(y))
            // stretch the FBm (it rarely reaches its ends) and shape the edges
            hv = math.clamp((hv - 0.5) * 1.6 + 0.5, 0, 1)
            if p.island > 0 {
                nx := 2 * (f32(x) + 0.5) / f32(w) - 1
                ny := 2 * (f32(y) + 0.5) / f32(h) - 1
                dd := min(1, math.sqrt(nx * nx + ny * ny) / math.SQRT_TWO * 1.25)
                hv = hv * (1 - p.island * dd * dd) + p.island * 0.18 * (1 - dd)
            }
            hv = math.clamp(hv, 0, 1)
            mv := math.clamp((noise01(&mn, f32(x), f32(y)) - 0.5) * 1.5 + 0.5, 0, 1)
            // wetter by the sea
            if hv < p.sea_level + 0.08 { mv = min(1, mv + 0.15) }
            lat: f32 = 0.5
            if p.latitude > 0 {
                fy := (f32(y) + 0.5) / f32(h)
                lat = 1 - abs(fy - 0.5) * 2 // 1 at the equator row, 0 at the poles
            }
            tv := 0.5 * (1 - p.latitude) + p.latitude * lat
            tv += (noise01(&tn, f32(x), f32(y)) - 0.5) * 0.35
            if hv > p.sea_level { tv -= (hv - p.sea_level) * p.temp_lapse }
            tv = math.clamp(tv, 0, 1)
            m.height[i], m.moisture[i], m.temperature[i] = hv, mv, tv
            m.biome[i] = biome_classify(p, hv, mv, tv)
        }
    }
    return
}

biome_map_destroy :: proc(m: ^Biome_Map) {
    delete(m.height); delete(m.moisture); delete(m.temperature); delete(m.biome)
    m^ = {}
}

biome_at :: proc "contextless" (m: ^Biome_Map, x, y: int) -> Biome {
    xx := math.clamp(x, 0, m.w - 1)
    yy := math.clamp(y, 0, m.h - 1)
    return m.biome[yy * m.w + xx]
}

// Bilinear height at a fractional cell position (for terrain).
biome_height_at :: proc "contextless" (m: ^Biome_Map, fx, fy: f32) -> f32 {
    x := math.clamp(fx, 0, f32(m.w - 1))
    y := math.clamp(fy, 0, f32(m.h - 1))
    x0, y0 := int(x), int(y)
    x1, y1 := min(x0 + 1, m.w - 1), min(y0 + 1, m.h - 1)
    tx, ty := x - f32(x0), y - f32(y0)
    a := m.height[y0 * m.w + x0] * (1 - tx) + m.height[y0 * m.w + x1] * tx
    b := m.height[y1 * m.w + x0] * (1 - tx) + m.height[y1 * m.w + x1] * tx
    return a * (1 - ty) + b * ty
}

// Cells of each biome (for tests and map summaries).
biome_histogram :: proc(m: ^Biome_Map) -> (counts: [Biome]int) {
    for b in m.biome { counts[b] += 1 }
    return
}

// Fill a tile grid: tile id per biome (ids[b]); solid ids are the caller's
// choice (tilemap_set_solid). The map must be at least the tilemap's size.
biome_map_to_tilemap :: proc(m: ^Biome_Map, tm: ^Tilemap, ids: [Biome]i32) {
    for y in 0 ..< min(int(tm.height), m.h) {
        for x in 0 ..< min(int(tm.width), m.w) {
            tilemap_set(tm, i32(x), i32(y), ids[m.biome[y * m.w + x]])
        }
    }
}

// Fill a terrain heightfield (terrain3d.odin) from the height field: the map
// is stretched over the heightfield's vertices; water is flattened to the
// sea level so lakes and coasts sit flat. Heights in metres:
// (height - sea_level) * vertical.
biome_map_to_heightfield :: proc(m: ^Biome_Map, hf: ^R3D_Heightfield, p: Biome_Params, vertical: f32) {
    n := hf.size
    if n < 2 { return }
    for j in 0 ..< n {
        for i in 0 ..< n {
            fx := f32(i) / f32(n - 1) * f32(m.w - 1)
            fy := f32(j) / f32(n - 1) * f32(m.h - 1)
            hv := max(biome_height_at(m, fx, fy), p.sea_level - 0.02)
            hf.heights[j * n + i] = (hv - p.sea_level) * vertical
        }
    }
}
