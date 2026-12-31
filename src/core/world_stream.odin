package voidengine

// ============================================================================
// world_stream: one open world built from the parts that already existed on
// their own. A world is declared once (World_Desc, in code or a .vworld.json
// file): its seed, square cells of cell_size metres, the height function
// (noise, ridges, an island falloff, authored shapes: roads, river beds and
// mounds, flattened points of interest), prop kinds
// scattered per cell, the stream radii and a memory budget. At run time a
// World_Stream keeps the cells around the focus loaded:
//
//   - the Streamer (streamer.odin) generates cells on worker threads, nearest
//     first: the cell's heightfield, its props and its ground splat;
//   - the main thread integrates at most `integrate_per_frame` finished cells
//     a frame: it replays the cell's edit log, builds the R3D_Terrain chunk
//     grid (geomipmap LOD with skirts sized from the cell's own LOD error) and
//     hands the heightfield to the collision world as one more terrain tile;
//   - cells past unload_radius, or the farthest ones when the budget is full,
//     are dropped (their edits stay);
//   - the World_Origin (floating_origin.odin) rebases far from zero: every
//     cell's heightfield and props follow, hooks (physics, cameras, the
//     game's own state) get the shift;
//   - player edits (World_Edits per cell: placed / moved / removed props and
//     height brushes) are applied at once to loaded cells, kept while a cell
//     is away and replayed when it streams back in; world_stream_save /
//     _load persist them all.
//
// Coordinates: "world" is f64 (x, y, z) with y up, "local" is the f32 space
// the simulation and renderer use (world - origin offset). A cell's props
// keep their x, z relative to the cell corner, so they never drift.
//
//   ws: World_Stream
//   world_stream_init(&ws, desc, &collision)          // collision optional
//   each frame:
//   world_stream_update(&ws, player_local_pos)        // may rebase: shift what you own by ws.shift
//   gl3d_world_sync(&gw, &ws); gl3d_world_draw(...)   // the GL view (gl3d_world.odin)
// ============================================================================

import "base:runtime"
import "core:encoding/json"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"

WORLD_STREAM_MAGIC   :: u32(0x4D525357) // "WSRM"
WORLD_STREAM_VERSION :: u32(1)
WORLD_SPLAT_RES      :: 32 // splat texels per cell side (World_Desc.splat_res 0)
WORLD_SPLAT_RES_MAX  :: 512

// The height function. Heights are metres above the world's zero.
World_Height_Desc :: struct {
    base:        f32, // mean height
    amplitude:   f32, // fbm amplitude
    frequency:   f32, // fbm frequency (1 / metres)
    octaves:     i32,
    ridge:       f32, // 0..1: share of ridged noise (sharp crests)
    ridge_amp:   f32, // ridged noise amplitude
    // island falloff: beyond island_radius from (0, 0) the ground sinks by
    // island_drop over island_falloff metres (0 = no island)
    island_radius:  f32,
    island_falloff: f32,
    island_drop:    f32,
}

// One scattered prop kind (trees, rocks, crates, asteroids ...).
World_Prop_Desc :: struct {
    name:       string,
    per_cell:   i32, // placement attempts per cell
    min_height: f32,
    max_height: f32,
    max_slope:  f32, // degrees (0 = any)
    scale_min:  f32,
    scale_max:  f32,
    spacing:    f32, // no two props of any kind closer than this (m)
    radius:     f32, // collision radius at scale 1 (world_stream_props_near)
    lift:       f32, // y above the ground (metres; floating props use the y range below)
    air_min:    f32, // air props: y uniformly in [air_min, air_max] instead of on the ground (air_max > air_min)
    air_max:    f32,
}

// A point of interest: a named place the ground is flattened around.
World_Poi_Desc :: struct {
    name:    string,
    kind:    string,
    pos:     [3]f64, // world; y is the flattened ground height when flatten
    radius:  f32,
    flatten: bool,
}

// An authored piece of ground, laid over the noise (and under the points of
// interest, which flatten last). Two kinds:
//   "path":  a line of points (x, y, z) with a flat bed `width` metres wide
//            that blends back to the ground over `falloff`: a road, a river
//            bed, a ditch, a causeway. With `follow` the bed keeps to the
//            ground under each point and a point's y is an offset from it;
//            without, y is the bed's height. `depth` lowers the bed below
//            its line (a river: 2; a raised causeway: -1).
//   "mound": one point; the ground rises by `depth` metres at it (negative:
//            a hollow) and eases to nothing at `width` / 2 + `falloff`.
// `paint` 1..4 paints the bed with that ground layer (1 grass, 2 rock, 3
// sand, 4 snow: what the layers show is the game's choice); `clear` keeps
// scattered props that far from the bed's edge (paths only; -1: props stay).
World_Shape_Desc :: struct {
    name:    string,
    kind:    string,
    points:  [][3]f64,
    follow:  bool,
    width:   f32,
    falloff: f32,
    depth:   f32,
    paint:   i32,
    clear:   f32,
}

// A painted piece of land: a height map and, if there is one, its splat map
// (heightmap3d.odin), laid over the noise and under the shapes and points of
// interest. File names go through asset_read, like every other asset's.
World_Heightmap_Desc :: struct {
    file:   string,  // greyscale PNG, 16-bit ("" = no height map)
    splat:  string,  // RGBA PNG, a ground layer per channel ("" = from height and slope, as elsewhere)
    corner: [2]f64,  // world (x, z) of the first pixel (north-west)
    size:   [2]f32,  // metres covered in x and z (z 0: from x and the image's shape)
    low:    f32,     // metres at value 0
    high:   f32,     // metres at the full value
    edge:   f32,     // metres inside the border over which it blends into the noise (0: it just ends)
}

World_Desc :: struct {
    name:          string,
    seed:          u64,
    cell_size:     f32, // metres per cell side
    cell_quads:    int, // heightfield quads per cell side (power of two)
    chunk_quads:   int, // terrain chunk quads (divides cell_quads)
    extent:        [2]i32, // cells loaded only in [-extent, extent) per axis (0 = unbounded)
    load_radius:   f32, // cells whose rectangle is within this of the focus stream in
    unload_radius: f32, // ... and out past this (hysteresis)
    full_radius:   f32, // props closer than this draw in full, beyond as impostors
    prop_radius:   f32, // props beyond this are not drawn
    budget_mb:     f32, // memory budget for loaded cells (CPU + GPU estimate)
    workers:       int,
    integrate_per_frame: int,
    water_level:   f32, // the sea's rest height (used by the water and the ground splat)
    has_water:     bool,
    no_terrain:    bool, // space: cells hold props only
    origin_threshold: f32,
    origin_snap:   f32,
    height:        World_Height_Desc,
    props:         []World_Prop_Desc,
    pois:          []World_Poi_Desc,
    shapes:        []World_Shape_Desc,
    heightmap:     World_Heightmap_Desc,
    splat_res:     int, // ground splat texels per cell side, a power of two (0: WORLD_SPLAT_RES)
}

world_desc_default :: proc() -> World_Desc {
    return {
        name = "world", seed = 1, cell_size = 128, cell_quads = 32, chunk_quads = 16,
        load_radius = 384, unload_radius = 480, full_radius = 90, prop_radius = 420, budget_mb = 64,
        workers = 2, integrate_per_frame = 2, origin_threshold = 1024, origin_snap = 64,
        height = {base = 8, amplitude = 26, frequency = 0.0035, octaves = 4, ridge = 0.35, ridge_amp = 18},
    }
}

@(private="file")
World_Desc_Json :: struct {
    name:          string,
    seed:          u64,
    cell_size:     f32,
    cell_quads:    int,
    chunk_quads:   int,
    extent:        [2]i32,
    load_radius:   f32,
    unload_radius: f32,
    full_radius:   f32,
    prop_radius:   f32,
    budget_mb:     f32,
    workers:       int,
    integrate_per_frame: int,
    water_level:   f32,
    has_water:     bool,
    no_terrain:    bool,
    origin_threshold: f32,
    origin_snap:   f32,
    height:        World_Height_Desc,
    props:         []World_Prop_Desc,
    pois:          []World_Poi_Desc,
    shapes:        []World_Shape_Desc,
    heightmap:     World_Heightmap_Desc,
    splat_res:     int, // ground splat texels per cell side, a power of two (0: WORLD_SPLAT_RES)
}

// Parse a world description (JSON5). Missing fields keep world_desc_default;
// strings and slices go to `allocator` (world_desc_destroy frees them).
world_desc_parse :: proc(text: string, allocator := context.allocator) -> (d: World_Desc, err: string) {
    j: World_Desc_Json
    if e := json.unmarshal_string(text, &j, json.Specification.JSON5, allocator); e != nil {
        return {}, "world: bad JSON"
    }
    d = world_desc_default()
    d.name = j.name
    if j.seed != 0 { d.seed = j.seed }
    if j.cell_size > 0 { d.cell_size = j.cell_size }
    if j.cell_quads > 0 { d.cell_quads = j.cell_quads }
    if j.chunk_quads > 0 { d.chunk_quads = j.chunk_quads }
    d.extent = j.extent
    if j.load_radius > 0 { d.load_radius = j.load_radius }
    if j.unload_radius > 0 { d.unload_radius = j.unload_radius }
    if j.full_radius > 0 { d.full_radius = j.full_radius }
    if j.prop_radius > 0 { d.prop_radius = j.prop_radius }
    if j.budget_mb > 0 { d.budget_mb = j.budget_mb }
    if j.workers > 0 { d.workers = j.workers }
    if j.integrate_per_frame > 0 { d.integrate_per_frame = j.integrate_per_frame }
    d.water_level, d.has_water = j.water_level, j.has_water
    d.no_terrain = j.no_terrain
    if j.origin_threshold > 0 { d.origin_threshold = j.origin_threshold }
    if j.origin_snap > 0 { d.origin_snap = j.origin_snap }
    if j.height != {} { d.height = j.height }
    d.props = j.props
    d.pois = j.pois
    d.shapes = j.shapes
    d.heightmap = j.heightmap
    d.splat_res = j.splat_res
    if msg := world_desc_validate(&d); msg != "" { world_desc_destroy(&d, allocator); return {}, msg }
    return d, ""
}

world_desc_load :: proc(path: string, allocator := context.allocator) -> (d: World_Desc, err: string) {
    data, rerr := os.read_entire_file(path, context.temp_allocator)
    if rerr != nil { return {}, "world: cannot read the file" }
    return world_desc_parse(string(data), allocator)
}

world_desc_destroy :: proc(d: ^World_Desc, allocator := context.allocator) {
    delete(d.name, allocator)
    for p in d.props { delete(p.name, allocator) }
    delete(d.props, allocator)
    for p in d.pois { delete(p.name, allocator); delete(p.kind, allocator) }
    delete(d.pois, allocator)
    for sh in d.shapes { delete(sh.name, allocator); delete(sh.kind, allocator); delete(sh.points, allocator) }
    delete(d.shapes, allocator)
    delete(d.heightmap.file, allocator)
    delete(d.heightmap.splat, allocator)
    d^ = {}
}

world_desc_validate :: proc(d: ^World_Desc) -> string {
    if d.cell_size <= 0 { return "world: cell_size must be > 0" }
    if d.cell_quads < 2 || d.cell_quads & (d.cell_quads - 1) != 0 { return "world: cell_quads must be a power of two >= 2" }
    if d.chunk_quads < 1 || d.cell_quads % d.chunk_quads != 0 { return "world: chunk_quads must divide cell_quads" }
    if d.unload_radius < d.load_radius { return "world: unload_radius must be >= load_radius" }
    if len(d.props) > 0xffff { return "world: too many prop kinds" }
    for &sh in d.shapes {
        switch sh.kind {
        case "path":  if len(sh.points) < 2 { return "world: a path shape needs two points or more" }
        case "mound": if len(sh.points) != 1 { return "world: a mound shape needs one point" }
        case:         return "world: a shape's kind must be \"path\" or \"mound\""
        }
        if sh.width <= 0 { return "world: a shape's width must be > 0" }
        if sh.paint < 0 || sh.paint > 4 { return "world: a shape's paint must be 0 to 4" }
    }
    hm := &d.heightmap
    if hm.file != "" {
        if hm.size.x <= 0 || hm.size.y < 0 { return "world: a heightmap's size must be > 0 metres" }
        if hm.high <= hm.low { return "world: a heightmap's high must be above its low" }
        if hm.edge < 0 { return "world: a heightmap's edge must be >= 0" }
    } else if hm.splat != "" {
        return "world: a splat map needs a heightmap file"
    }
    if d.splat_res != 0 && (d.splat_res < 2 || d.splat_res > WORLD_SPLAT_RES_MAX || d.splat_res & (d.splat_res - 1) != 0) {
        return "world: splat_res must be a power of two from 2 to 512"
    }
    return ""
}

// ---------------------------------------------------------------------------
// Height function (pure; workers call it)

World_Noise :: struct {
    fbm, ridge: FNL_Noise,
    shapes:     []World_Shape, // the desc's shapes, resolved (world_noise_destroy frees them)
    hmap:       R3D_Heightmap, // the desc's height map and splat map, read in (likewise)
    hsplat:     R3D_Splatmap,
    map_size:   [2]f64, // metres the map covers
    map_error:  string, // why a map file did not load ("" = fine); world_stream_init refuses the world
}

// A shape ready for the height function: bed heights worked out, a box to
// reject far samples with.
World_Shape :: struct {
    mound:   bool,
    pts:     [][3]f64, // x, bed height, z
    half:    f32,
    falloff: f32,
    depth:   f32,
    paint:   i32,
    clear:   f32,
    lo, hi:  [2]f64,   // x, z box round the whole reach
}

world_noise_make :: proc(d: ^World_Desc, allocator := context.allocator) -> (n: World_Noise) {
    h := d.height
    n.fbm = fnl_godot(i32(d.seed & 0x7fffffff), h.frequency > 0 ? h.frequency : 0.003, .FBm, h.octaves > 0 ? h.octaves : 4)
    n.ridge = fnl_godot(i32((d.seed >> 17) & 0x7fffffff) ~ 0x5bd1e995, (h.frequency > 0 ? h.frequency : 0.003) * 1.7, .FBm, 3)
    if d.no_terrain { return }
    if d.heightmap.file != "" {
        n.hmap, n.map_error = r3d_heightmap_load(d.heightmap.file, allocator)
        if n.map_error == "" && d.heightmap.splat != "" { n.hsplat, n.map_error = r3d_splatmap_load(d.heightmap.splat, allocator) }
        if n.map_error == "" {
            n.map_size = {f64(d.heightmap.size.x), f64(d.heightmap.size.y)}
            if n.map_size.y == 0 { n.map_size.y = n.map_size.x * f64(n.hmap.h - 1) / f64(n.hmap.w - 1) }
        }
    }
    if len(d.shapes) == 0 { return }
    shapes := make([]World_Shape, len(d.shapes), allocator)
    // mounds first, so a path that follows the ground follows the mounds too
    k := 0
    for pass in 0 ..< 2 {
        for &sd in d.shapes {
            if (sd.kind == "mound") != (pass == 0) { continue }
            sh := World_Shape{mound = pass == 0, half = sd.width * 0.5, falloff = max(sd.falloff, 0), depth = sd.depth, paint = sd.paint, clear = sd.clear}
            sh.pts = make([][3]f64, len(sd.points), allocator)
            reach := f64(sh.half + sh.falloff + max(sh.clear, 0) + 2)
            sh.lo, sh.hi = {math.F64_MAX, math.F64_MAX}, {-math.F64_MAX, -math.F64_MAX}
            n.shapes = shapes[:k]
            for p, i in sd.points {
                y := p.y
                if sd.follow && !sh.mound { y += f64(world_ground_at(d, &n, p.x, p.z, false)) }
                sh.pts[i] = {p.x, y, p.z}
                sh.lo = {min(sh.lo.x, p.x - reach), min(sh.lo.y, p.z - reach)}
                sh.hi = {max(sh.hi.x, p.x + reach), max(sh.hi.y, p.z + reach)}
            }
            shapes[k] = sh
            k += 1
        }
    }
    n.shapes = shapes
    return
}

world_noise_destroy :: proc(n: ^World_Noise, allocator := context.allocator) {
    for &sh in n.shapes { delete(sh.pts, allocator) }
    delete(n.shapes, allocator)
    r3d_heightmap_destroy(&n.hmap, allocator)
    r3d_splatmap_destroy(&n.hsplat, allocator)
    n.shapes = nil
}

// Where (x, z) lies against a path: the distance to its centre line and the
// bed's height at the nearest point of it.
world_path_near :: proc "contextless" (sh: ^World_Shape, x, z: f64) -> (dist: f32, bed: f32) {
    best := math.F64_MAX
    for i in 0 ..< len(sh.pts) - 1 {
        a, b := sh.pts[i], sh.pts[i + 1]
        ex, ez := b.x - a.x, b.z - a.z
        l2 := ex * ex + ez * ez
        t := l2 > 0 ? min(max(((x - a.x) * ex + (z - a.z) * ez) / l2, 0), 1) : 0
        dx, dz := x - (a.x + ex * t), z - (a.z + ez * t)
        d2 := dx * dx + dz * dz
        if d2 < best { best = d2; bed = f32(a.y + (b.y - a.y) * t) }
    }
    return f32(math.sqrt(best)), bed
}

// How much of a shape there is at (x, z): 1 on the bed, easing to 0 over
// `soft` metres past its edge (the shape's own falloff when soft < 0).
world_shape_weight :: proc "contextless" (sh: ^World_Shape, x, z: f64, soft: f32 = -1) -> (w: f32, bed: f32) {
    if x < sh.lo.x || x > sh.hi.x || z < sh.lo.y || z > sh.hi.y { return 0, 0 }
    dist: f32
    if sh.mound {
        dx, dz := x - sh.pts[0].x, z - sh.pts[0].z
        dist = f32(math.sqrt(dx * dx + dz * dz))
    } else {
        dist, bed = world_path_near(sh, x, z)
    }
    f := soft >= 0 ? soft : sh.falloff
    if dist <= sh.half { return 1, bed }
    if f <= 0 || dist >= sh.half + f { return 0, bed }
    t := 1 - (dist - sh.half) / f
    return t * t * (3 - 2 * t), bed
}

// The ground layer (1..4) painted at (x, z) and how strongly; 0 for none.
world_paint_at :: proc "contextless" (n: ^World_Noise, x, z: f64) -> (layer: i32, w: f32) {
    for &sh in n.shapes {
        if sh.paint == 0 { continue }
        if sw, _ := world_shape_weight(&sh, x, z, 1.5); sw > w { layer, w = sh.paint, sw }
    }
    return
}

// True where a path keeps scattered props away.
world_path_clears :: proc "contextless" (n: ^World_Noise, x, z: f64) -> bool {
    for &sh in n.shapes {
        if sh.mound || sh.clear < 0 { continue }
        if x < sh.lo.x || x > sh.hi.x || z < sh.lo.y || z > sh.hi.y { continue }
        if dist, _ := world_path_near(&sh, x, z); dist < sh.half + sh.clear { return true }
    }
    return false
}

// Where (x, z) lies on the height map (0..1 each way) and how much the map
// counts there: 1 inside, easing to 0 over `edge` metres at the border.
world_map_at :: proc "contextless" (d: ^World_Desc, n: ^World_Noise, x, z: f64) -> (u, v: f64, w: f32) {
    if len(n.hmap.samples) == 0 || n.map_size.x <= 0 || n.map_size.y <= 0 { return }
    px, pz := x - d.heightmap.corner.x, z - d.heightmap.corner.y
    in_ := min(px, n.map_size.x - px, pz, n.map_size.y - pz) // metres inside the border
    if in_ < 0 { return }
    u, v, w = px / n.map_size.x, pz / n.map_size.y, 1
    if d.heightmap.edge > 0 {
        t := math.clamp(f32(in_) / d.heightmap.edge, 0, 1)
        w = t * t * (3 - 2 * t)
    }
    return
}

// Ground height at world (x, z).
world_height_at :: proc(d: ^World_Desc, n: ^World_Noise, x, z: f64) -> f32 {
    return world_ground_at(d, n, x, z, true)
}

// The height function; `paths` false stops after the noise and the mounds
// (what a path that follows the ground follows).
world_ground_at :: proc(d: ^World_Desc, n: ^World_Noise, x, z: f64, paths: bool) -> f32 {
    if d.no_terrain { return 0 }
    h := d.height
    // noise coordinates wrap at 2^20 m so f32 keeps sub-millimetre steps far out
    WRAP :: 1048576.0
    fx := f32(x - math.floor(x / WRAP) * WRAP)
    fz := f32(z - math.floor(z / WRAP) * WRAP)
    y := h.base + h.amplitude * fnl_noise_2d(&n.fbm, fx, fz)
    if h.ridge > 0 {
        r := 1 - abs(fnl_noise_2d(&n.ridge, fx, fz))
        y += h.ridge * h.ridge_amp * (r * r - 0.4)
    }
    if h.island_radius > 0 {
        d0 := f32(math.sqrt(x * x + z * z))
        t := clamp((d0 - h.island_radius) / max(h.island_falloff, 1), 0, 1)
        y -= h.island_drop * t * t * (3 - 2 * t)
    }
    if u, v, w := world_map_at(d, n, x, z); w > 0 {
        y = math.lerp(y, math.lerp(d.heightmap.low, d.heightmap.high, r3d_heightmap_sample(&n.hmap, u, v)), w)
    }
    for &sh in n.shapes {
        if sh.mound {
            if w, _ := world_shape_weight(&sh, x, z); w > 0 { y += sh.depth * w }
        } else if paths {
            if w, bed := world_shape_weight(&sh, x, z); w > 0 { y = math.lerp(y, bed - sh.depth, w) }
        }
    }
    if !paths { return y }
    for &p in d.pois {
        if !p.flatten || p.radius <= 0 { continue }
        dx, dz := x - p.pos.x, z - p.pos.z
        dd := f32(math.sqrt(dx * dx + dz * dz))
        if dd >= p.radius { continue }
        t := clamp((p.radius - dd) / (p.radius * 0.45), 0, 1)
        y = math.lerp(y, f32(p.pos.y), t * t * (3 - 2 * t))
    }
    return y
}

// ---------------------------------------------------------------------------
// Cells

World_Prop :: struct {
    id:     u64,    // stable: generated ids < WORLD_EDIT_FIRST_ID, placed ones from the cell's edit log
    kind:   u16,
    pos:    [3]f32, // x, z relative to the cell corner; y absolute (local y = world y)
    yaw:    f32,
    scale:  f32,
    placed: bool,   // placed by the player (y kept as placed; generated props follow the ground)
    hidden: bool,   // removed by an edit
}

World_Cell :: struct {
    key:      Stream_Key,
    corner:   [2]f64,          // world x, z of the cell's corner
    hf:       R3D_Heightfield, // origin in local coordinates (follows rebases)
    terrain:  R3D_Terrain,
    props:    [dynamic]World_Prop,
    splat:    []u8,            // world_splat_res^2 RGBA ground weights (grass, rock, sand, snow)
    bytes:    int,             // CPU bytes
    gpu_bytes: int,            // set by the renderer (gl3d_world_sync)
    version:  u64,             // bumps when heights or props change (the renderer re-uploads)
    gen_us:   f64,             // generation time on the worker
    dist:     f32,             // focus to the cell rectangle (m), this frame
    lod_err:  [8]f32,          // max height error of each terrain LOD (m)
}

World_Stream_Stats :: struct {
    cells:          int, // loaded
    pending:        int, // requested, not yet integrated
    bytes:          int, // loaded CPU + GPU estimate
    peak_bytes:     int,
    budget_bytes:   int,
    cell_estimate:  int, // bytes a cell is expected to need
    max_cells:      int, // what the budget allows
    loaded_total:   int,
    unloaded_total: int,
    live_cells:     int, // allocated and not yet freed (0 after destroy: no leaks)
    gen_us_sum:     f64, gen_us_max: f64,
    integrate_us_sum: f64, integrate_us_max: f64,
    unload_us_sum:  f64, unload_us_max: f64,
    update_us_last: f64, update_us_max: f64,
    rebases:        int,
    rebase_us_last: f64, rebase_us_max: f64,
    edit_us_last:   f64,
    budget_evictions: int,
}

World_Stream :: struct {
    desc:     World_Desc,
    noise:    World_Noise,
    origin:   World_Origin,
    streamer: Streamer,
    cells:    map[Stream_Key]^World_Cell,
    requested: map[Stream_Key]bool,
    edits:    map[Stream_Key]World_Edits,
    col:      ^R3D_Collision_World,
    focus:    [3]f32,  // local, last update
    shift:    [3]f32,  // the rebase applied by the last update (zero if none)
    stats:    World_Stream_Stats,
    live:     int,     // atomic: cells allocated by workers and not yet freed
    started:  bool,
}

@(private="file")
cell_free :: proc(ws: ^World_Stream, c: ^World_Cell) {
    heap := runtime.heap_allocator()
    delete(c.hf.heights, heap)
    delete(c.terrain.chunks)
    delete(c.props)
    delete(c.splat, heap)
    free(c, heap)
    sync.atomic_sub(&ws.live, 1)
}

@(private="file")
world_stream_load_proc :: proc(user: rawptr, key: Stream_Key) -> (data: rawptr, ok: bool) {
    ws := (^World_Stream)(user)
    t0 := time.tick_now()
    heap := runtime.heap_allocator()
    context.allocator = heap
    c := new(World_Cell, heap)
    sync.atomic_add(&ws.live, 1)
    c.key = key
    c.corner = world_stream_cell_corner(ws, key)
    d := &ws.desc
    n := d.cell_quads
    sp := d.cell_size / f32(n)
    if !d.no_terrain {
        c.hf = {size = n + 1, spacing = sp, heights = make([]f32, (n + 1) * (n + 1), heap)}
        noise := ws.noise
        for j in 0 ..= n {
            for i in 0 ..= n {
                wx := c.corner.x + f64(i) * f64(sp)
                wz := c.corner.y + f64(j) * f64(sp)
                c.hf.heights[j * (n + 1) + i] = world_height_at(d, &noise, wx, wz)
            }
        }
    }
    cell_scatter(ws, c)
    c.gen_us = f64(time.duration_microseconds(time.tick_since(t0)))
    return c, true
}

@(private="file")
world_stream_free_proc :: proc(user: rawptr, key: Stream_Key, data: rawptr) {
    cell_free((^World_Stream)(user), (^World_Cell)(data))
}

// Generated prop id of index i in cell key (< WORLD_EDIT_FIRST_ID).
world_prop_gen_id :: proc "contextless" (key: Stream_Key, i: int) -> u64 {
    return (u64(u32(key.x) & 0xfff) << 28) | (u64(u32(key.y) & 0xfff) << 16) | u64(i & 0xffff)
}

// Cell-relative ground height of the cell's own heightfield (0 without terrain).
@(private="file")
cell_ground :: proc(c: ^World_Cell, rx, rz: f32) -> f32 {
    if len(c.hf.heights) == 0 { return 0 }
    view := c.hf
    view.origin = {}
    return r3d_hf_height(&view, rx, rz)
}

@(private="file")
cell_scatter :: proc(ws: ^World_Stream, c: ^World_Cell) {
    d := &ws.desc
    rng := rng_make(rng_seed_chunk(d.seed ~ 0x9E3779B97F4A7C15, i64(c.key.x), i64(c.key.y)))
    idx := 0
    for &k, ki in d.props {
        for _ in 0 ..< k.per_cell {
            rx := rng_f32(&rng) * d.cell_size
            rz := rng_f32(&rng) * d.cell_size
            yaw := rng_f32(&rng) * math.TAU
            sc := math.lerp(k.scale_min > 0 ? k.scale_min : 1, k.scale_max > 0 ? k.scale_max : 1, rng_f32(&rng))
            ay := rng_f32(&rng)
            wx, wz := c.corner.x + f64(rx), c.corner.y + f64(rz)
            y: f32
            if k.air_max > k.air_min {
                y = math.lerp(k.air_min, k.air_max, ay)
            } else {
                y = cell_ground(c, rx, rz)
                if k.max_height > k.min_height && (y < k.min_height || y > k.max_height) { continue }
                if k.max_slope > 0 && len(c.hf.heights) > 0 {
                    view := c.hf
                    view.origin = {}
                    if r3d_hf_slope_deg(&view, rx, rz) > k.max_slope { continue }
                }
                y += k.lift
            }
            // clearings round the points of interest
            clear_ := false
            for &p in d.pois {
                dx, dz := wx - p.pos.x, wz - p.pos.z
                if f32(math.sqrt(dx * dx + dz * dz)) < p.radius * 0.8 { clear_ = true; break }
            }
            if clear_ { continue }
            if k.air_max <= k.air_min && world_path_clears(&ws.noise, wx, wz) { continue }
            if k.spacing > 0 {
                near := false
                for &o in c.props {
                    if linalg.length(o.pos.xz - [2]f32{rx, rz}) < k.spacing { near = true; break }
                }
                if near { continue }
            }
            append(&c.props, World_Prop{id = world_prop_gen_id(c.key, idx), kind = u16(ki), pos = {rx, y, rz}, yaw = yaw, scale = sc})
            idx += 1
        }
    }
}

// The world corner (x, z) of a cell.
world_stream_cell_corner :: proc "contextless" (ws: ^World_Stream, key: Stream_Key) -> [2]f64 {
    s := f64(ws.desc.cell_size)
    return {f64(key.x) * s, f64(key.y) * s}
}

// The cell holding world (x, z).
world_stream_key_at :: proc "contextless" (ws: ^World_Stream, x, z: f64) -> Stream_Key {
    s := f64(ws.desc.cell_size)
    return {i32(math.floor(x / s)), i32(math.floor(z / s))}
}

world_stream_key_at_local :: proc "contextless" (ws: ^World_Stream, p: [3]f32) -> Stream_Key {
    w := local_to_world(&ws.origin, p)
    return world_stream_key_at(ws, w.x, w.z)
}

// The local position of a cell's corner (x, z).
world_stream_corner_local :: proc "contextless" (ws: ^World_Stream, c: ^World_Cell) -> [2]f32 {
    return {f32(c.corner.x - ws.origin.offset.x), f32(c.corner.y - ws.origin.offset.z)}
}

// A prop's local position.
world_prop_local :: proc "contextless" (ws: ^World_Stream, c: ^World_Cell, p: ^World_Prop) -> [3]f32 {
    o := world_stream_corner_local(ws, c)
    return {o.x + p.pos.x, p.pos.y - f32(ws.origin.offset.y), o.y + p.pos.z}
}

world_stream_world_pos :: proc "contextless" (ws: ^World_Stream, local: [3]f32) -> [3]f64 { return local_to_world(&ws.origin, local) }
world_stream_local_pos :: proc "contextless" (ws: ^World_Stream, world: [3]f64) -> [3]f32 { return world_to_local(&ws.origin, world) }

// Ground splat texels per cell side.
world_splat_res :: proc "contextless" (d: ^World_Desc) -> int { return d.splat_res > 0 ? d.splat_res : WORLD_SPLAT_RES }

// Expected bytes of one loaded cell (heights, splat, props, chunks, and the
// GPU copies: an R32F height texture and an RGBA8 splat).
world_stream_cell_estimate :: proc(d: ^World_Desc) -> int {
    n := d.cell_quads + 1
    props := 0
    for k in d.props { props += int(k.per_cell) }
    hf := d.no_terrain ? 0 : n * n * 4
    res := world_splat_res(d)
    splat := d.no_terrain ? 0 : res * res * 4
    chunks := d.no_terrain ? 0 : (d.cell_quads / d.chunk_quads) * (d.cell_quads / d.chunk_quads) * size_of(R3D_Terrain_Chunk)
    return size_of(World_Cell) + hf * 2 + splat * 2 + chunks + props * size_of(World_Prop)
}

world_stream_init :: proc(ws: ^World_Stream, desc: World_Desc, col: ^R3D_Collision_World = nil) -> bool {
    ws^ = {}
    ws.desc = desc
    if world_desc_validate(&ws.desc) != "" { return false }
    ws.noise = world_noise_make(&ws.desc)
    if ws.noise.map_error != "" {
        report_eprintln("world: height map", ws.desc.heightmap.file, ws.desc.heightmap.splat, "-", ws.noise.map_error)
        world_noise_destroy(&ws.noise)
        return false
    }
    ws.origin = {threshold = desc.origin_threshold, snap = desc.origin_snap}
    ws.col = col
    ws.stats.budget_bytes = max(int(f64(desc.budget_mb > 0 ? desc.budget_mb : 64) * 1024 * 1024), 1)
    ws.stats.cell_estimate = world_stream_cell_estimate(&ws.desc)
    ws.stats.max_cells = max(ws.stats.budget_bytes / max(ws.stats.cell_estimate, 1), 1)
    stream_init(&ws.streamer, world_stream_load_proc, world_stream_free_proc, ws, max(desc.workers, 1))
    ws.started = true
    return true
}

// Frees every cell (in flight ones too) and the edit logs. ws.stats.live_cells
// is 0 afterwards when nothing leaked.
world_stream_destroy :: proc(ws: ^World_Stream) {
    if !ws.started { return }
    stream_destroy(&ws.streamer) // joins the workers, frees undelivered cells
    for _, c in ws.cells {
        if ws.col != nil { r3d_world_remove_heightfield(ws.col, &c.hf) }
        cell_free(ws, c)
    }
    delete(ws.cells)
    delete(ws.requested)
    for _, &e in ws.edits { world_edits_destroy(&e) }
    delete(ws.edits)
    world_origin_destroy(&ws.origin)
    world_noise_destroy(&ws.noise)
    live := sync.atomic_load(&ws.live)
    ws.cells, ws.requested, ws.edits = nil, nil, nil
    ws.started = false
    ws.stats.live_cells = live
}

world_stream_cell :: proc(ws: ^World_Stream, key: Stream_Key) -> ^World_Cell {
    return ws.cells[key] or_else nil
}

// Distance from (x, z) local to a cell's rectangle.
@(private="file")
cell_rect_dist :: proc(ws: ^World_Stream, key: Stream_Key, fx, fz: f64) -> f32 {
    s := f64(ws.desc.cell_size)
    x0, z0 := f64(key.x) * s, f64(key.y) * s
    dx := max(x0 - fx, 0, fx - (x0 + s))
    dz := max(z0 - fz, 0, fz - (z0 + s))
    return f32(math.sqrt(dx * dx + dz * dz))
}

@(private="file")
key_in_extent :: proc(ws: ^World_Stream, k: Stream_Key) -> bool {
    e := ws.desc.extent
    if e.x > 0 && (k.x < -e.x || k.x >= e.x) { return false }
    if e.y > 0 && (k.y < -e.y || k.y >= e.y) { return false }
    return true
}

// Rebuilds what follows the cell's heights: terrain chunks and LOD error,
// the skirt, ground-hugging props, the splat, the local origin.
@(private="file")
cell_refresh :: proc(ws: ^World_Stream, c: ^World_Cell) {
    d := &ws.desc
    if len(c.hf.heights) > 0 {
        o := world_stream_corner_local(ws, c)
        c.hf.origin = o
        delete(c.terrain.chunks)
        c.terrain = {}
        r3d_terrain_init(&c.terrain, &c.hf, d.chunk_quads, d.cell_size * 0.5)
        // the skirt hides the step between neighbouring LODs: at least the
        // largest height error of any LOD at this cell, per 2^lod
        c.lod_err = world_terrain_lod_error(&c.hf, d.chunk_quads, c.terrain.lod_count)
        sk := 2 * c.hf.spacing
        for l in 1 ..< c.terrain.lod_count { sk = max(sk, c.lod_err[l] * 1.25 / f32(int(1) << uint(l))) }
        c.terrain.skirt = sk
        for &p in c.props {
            if p.placed || d.props[p.kind].air_max > d.props[p.kind].air_min { continue }
            p.pos.y = cell_ground(c, p.pos.x, p.pos.z) + d.props[p.kind].lift
        }
        cell_splat(ws, c)
    }
    c.bytes = size_of(World_Cell) + len(c.hf.heights) * 4 + len(c.splat) + len(c.terrain.chunks) * size_of(R3D_Terrain_Chunk) + cap(c.props) * size_of(World_Prop)
    c.version += 1
}

// Max vertical error of each LOD (k: every 2^k-th vertex) against LOD 0, at
// the cells of the chunk grid: the gap a skirt has to cover.
world_terrain_lod_error :: proc(hf: ^R3D_Heightfield, chunk_quads, lods: int) -> (err: [8]f32) {
    n := hf.size - 1
    for l in 1 ..< min(lods, 8) {
        step := 1 << uint(l)
        if step > chunk_quads { break }
        e: f32
        for j in 0 ..= n {
            for i in 0 ..= n {
                i0 := (i / step) * step; j0 := (j / step) * step
                i1 := min(i0 + step, n); j1 := min(j0 + step, n)
                fx := i1 > i0 ? f32(i - i0) / f32(i1 - i0) : 0
                fz := j1 > j0 ? f32(j - j0) / f32(j1 - j0) : 0
                h00 := r3d_hf_at(hf, i0, j0); h10 := r3d_hf_at(hf, i1, j0)
                h01 := r3d_hf_at(hf, i0, j1); h11 := r3d_hf_at(hf, i1, j1)
                // the coarse quad's two triangles (diagonal (i1, j0) - (i0, j1))
                coarse: f32
                if fx + fz <= 1 { coarse = h00 + (h10 - h00) * fx + (h01 - h00) * fz } else { coarse = h11 + (h01 - h11) * (1 - fx) + (h10 - h11) * (1 - fz) }
                e = max(e, abs(coarse - r3d_hf_at(hf, i, j)))
            }
        }
        err[l] = e
    }
    return
}

// Ground weights from height and slope: grass, rock (steep), sand (near the
// water), snow (high). One texel per splat cell, edges shared with neighbours.
@(private="file")
cell_splat :: proc(ws: ^World_Stream, c: ^World_Cell) {
    heap := runtime.heap_allocator()
    R := world_splat_res(&ws.desc)
    if len(c.splat) == 0 { c.splat = make([]u8, R * R * 4, heap) }
    d := &ws.desc
    view := c.hf
    view.origin = {}
    top := d.height.base + d.height.amplitude * 0.8 + d.height.ridge_amp * 0.3
    for j in 0 ..< R {
        for i in 0 ..< R {
            rx := f32(i) / f32(R - 1) * d.cell_size
            rz := f32(j) / f32(R - 1) * d.cell_size
            h := r3d_hf_height(&view, rx, rz)
            s := r3d_hf_slope_deg(&view, rx, rz)
            rock := clamp((s - 26) / 12, 0, 1)
            sand := d.has_water ? clamp((d.water_level + 2.5 - h) / 2, 0, 1) : 0
            snow := clamp((h - top) / 6, 0, 1) * (1 - rock * 0.6)
            grass := max(1 - rock - sand - snow, 0)
            if len(ws.noise.hsplat.pixels) > 0 {
                if u, v, mw := world_map_at(d, &ws.noise, c.corner.x + f64(rx), c.corner.y + f64(rz)); mw > 0 {
                    p := r3d_splatmap_sample(&ws.noise.hsplat, u, v)
                    grass, rock = math.lerp(grass, p[0], mw), math.lerp(rock, p[1], mw)
                    sand, snow = math.lerp(sand, p[2], mw), math.lerp(snow, p[3], mw)
                }
            }
            if layer, pw := world_paint_at(&ws.noise, c.corner.x + f64(rx), c.corner.y + f64(rz)); layer > 0 {
                grass, rock, sand, snow = grass * (1 - pw), rock * (1 - pw), sand * (1 - pw), snow * (1 - pw)
                switch layer {
                case 1: grass += pw
                case 2: rock += pw
                case 3: sand += pw
                case 4: snow += pw
                }
            }
            k := (j * R + i) * 4
            c.splat[k + 0] = u8(clamp(grass, 0, 1) * 255)
            c.splat[k + 1] = u8(clamp(rock, 0, 1) * 255)
            c.splat[k + 2] = u8(clamp(sand, 0, 1) * 255)
            c.splat[k + 3] = u8(clamp(snow, 0, 1) * 255)
        }
    }
}

// Replays a cell's edit log on a freshly generated cell.
@(private="file")
cell_apply_edits :: proc(ws: ^World_Stream, c: ^World_Cell) {
    we, ok := &ws.edits[c.key]
    if !ok { return }
    if len(c.hf.heights) > 0 {
        view := c.hf
        view.origin = {}
        world_edits_apply_heights(we, &view)
    }
    for e in we.edits {
        switch e.kind {
        case .Place:
            append(&c.props, World_Prop{id = e.id, kind = u16(e.asset), pos = e.pos, yaw = e.yaw, scale = e.scale > 0 ? e.scale : 1, placed = true})
        case .Move:
            for &p in c.props { if p.id == e.id { p.pos = e.pos; p.yaw = e.yaw; p.placed = true } }
        case .Remove:
            for &p in c.props { if p.id == e.id { p.hidden = true } }
        case .Height:
        }
    }
}

@(private="file")
cell_integrate :: proc(ws: ^World_Stream, c: ^World_Cell) {
    cell_apply_edits(ws, c)
    cell_refresh(ws, c)
    ws.cells[c.key] = c
    if ws.col != nil && len(c.hf.heights) > 0 { r3d_world_add_heightfield(ws.col, &c.hf) }
    ws.stats.loaded_total += 1
    ws.stats.gen_us_sum += c.gen_us
    ws.stats.gen_us_max = max(ws.stats.gen_us_max, c.gen_us)
}

@(private="file")
cell_unload :: proc(ws: ^World_Stream, key: Stream_Key) {
    c := ws.cells[key] or_else nil
    if c == nil { return }
    t0 := time.tick_now()
    if ws.col != nil { r3d_world_remove_heightfield(ws.col, &c.hf) }
    delete_key(&ws.cells, key)
    cell_free(ws, c)
    stream_forget(&ws.streamer, key)
    ws.stats.unloaded_total += 1
    us := f64(time.duration_microseconds(time.tick_since(t0)))
    ws.stats.unload_us_sum += us
    ws.stats.unload_us_max = max(ws.stats.unload_us_max, us)
}

@(private="file")
Want :: struct { key: Stream_Key, d: f32 }

// One frame: rebase if the focus went far, pick the wanted cells (within
// load_radius, nearest first, as many as the budget allows), request /
// cancel / unload, then integrate at most integrate_per_frame finished cells.
// ws.shift holds this frame's rebase (subtract it from what you own; the
// origin hooks have already run).
world_stream_update :: proc(ws: ^World_Stream, focus: [3]f32) {
    t0 := time.tick_now()
    ws.shift = {}
    f := focus
    tr := time.tick_now()
    // the origin moves in x and z only: heights stay world heights
    if shift, moved := world_origin_update(&ws.origin, {f.x, 0, f.z}); moved {
        ws.shift = shift
        f -= shift
        for _, c in ws.cells {
            if len(c.hf.heights) > 0 { c.hf.origin = world_stream_corner_local(ws, c) }
        }
        ws.stats.rebases += 1
        us := f64(time.duration_microseconds(time.tick_since(tr)))
        ws.stats.rebase_us_last = us
        ws.stats.rebase_us_max = max(ws.stats.rebase_us_max, us)
    }
    ws.focus = f
    d := &ws.desc
    fw := local_to_world(&ws.origin, f)
    fk := world_stream_key_at(ws, fw.x, fw.z)
    reach := i32(math.ceil(f64(d.unload_radius) / f64(d.cell_size))) + 1
    wants := make([dynamic]Want, context.temp_allocator)
    for dz in -reach ..= reach {
        for dx in -reach ..= reach {
            k := Stream_Key{fk.x + dx, fk.y + dz}
            if !key_in_extent(ws, k) { continue }
            dist := cell_rect_dist(ws, k, fw.x, fw.z)
            if dist <= d.load_radius { append(&wants, Want{k, dist}) }
        }
    }
    slice.sort_by(wants[:], proc(a, b: Want) -> bool {
        if a.d != b.d { return a.d < b.d }
        if a.key.y != b.key.y { return a.key.y < b.key.y }
        return a.key.x < b.key.x
    })
    // the budget: measured cells where loaded, the estimate otherwise
    per := ws.stats.cell_estimate
    if len(ws.cells) > 0 {
        sum := 0
        for _, c in ws.cells { sum += c.bytes + c.gpu_bytes }
        per = max(per, sum / len(ws.cells))
    }
    ws.stats.max_cells = max(ws.stats.budget_bytes / max(per, 1), 1)
    keep := min(len(wants), ws.stats.max_cells)
    want_set := make(map[Stream_Key]f32, keep, context.temp_allocator)
    for w in wants[:keep] { want_set[w.key] = w.d }
    // unload: past unload_radius; then, while the wanted cells still to come
    // would not fit the budget, the farthest loaded cells that are not wanted
    // (kept so far by the unload hysteresis)
    drop := make([dynamic]Want, context.temp_allocator)
    spare := make([dynamic]Want, context.temp_allocator)
    for k, c in ws.cells {
        c.dist = cell_rect_dist(ws, k, fw.x, fw.z)
        _, wanted := want_set[k]
        if c.dist > d.unload_radius { append(&drop, Want{k, c.dist}) } else if !wanted { append(&spare, Want{k, c.dist}) }
    }
    for w in drop { cell_unload(ws, w.key) }
    missing := 0
    for w in wants[:keep] { if _, ok := ws.cells[w.key]; !ok { missing += 1 } }
    slice.sort_by(spare[:], proc(a, b: Want) -> bool { return a.d > b.d })
    for w in spare {
        if len(ws.cells) + missing <= ws.stats.max_cells { break }
        cell_unload(ws, w.key)
        ws.stats.budget_evictions += 1
    }
    // requests: wanted and neither loaded nor asked for
    for w in wants[:keep] {
        if _, ok := ws.cells[w.key]; ok { continue }
        stream_request(&ws.streamer, w.key, w.d)
        ws.requested[w.key] = true
    }
    for k in ws.requested {
        if _, ok := want_set[k]; !ok {
            stream_cancel(&ws.streamer, k)
        }
    }
    // integrate
    ti := time.tick_now()
    got := stream_poll(&ws.streamer, max(d.integrate_per_frame, 1))
    for r in got {
        delete_key(&ws.requested, r.key)
        if !r.ok { stream_forget(&ws.streamer, r.key); continue }
        c := (^World_Cell)(r.data)
        _, wanted := want_set[r.key]
        if !wanted || len(ws.cells) >= ws.stats.max_cells {
            cell_free(ws, c)
            stream_forget(&ws.streamer, r.key)
            continue
        }
        cell_integrate(ws, c)
    }
    if len(got) > 0 {
        us := f64(time.duration_microseconds(time.tick_since(ti)))
        ws.stats.integrate_us_sum += us
        ws.stats.integrate_us_max = max(ws.stats.integrate_us_max, us / f64(len(got)))
    }
    // cancelled requests stay in `requested` until delivered or dropped
    gone := make([dynamic]Stream_Key, context.temp_allocator)
    for k in ws.requested {
        if _, ok := want_set[k]; !ok && !stream_is_active(&ws.streamer, k) { append(&gone, k) }
    }
    for k in gone { delete_key(&ws.requested, k) }
    world_stream_count(ws)
    us := f64(time.duration_microseconds(time.tick_since(t0)))
    ws.stats.update_us_last = us
    ws.stats.update_us_max = max(ws.stats.update_us_max, us)
}

@(private="file")
world_stream_count :: proc(ws: ^World_Stream) {
    b := 0
    for _, c in ws.cells { b += c.bytes + c.gpu_bytes }
    ws.stats.cells = len(ws.cells)
    ws.stats.pending = len(ws.requested)
    ws.stats.bytes = b
    ws.stats.peak_bytes = max(ws.stats.peak_bytes, b)
    ws.stats.live_cells = sync.atomic_load(&ws.live)
}

// Blocks until every wanted cell around `focus` is loaded (a level start,
// a teleport, tests). Returns false after `timeout_ms`.
world_stream_prime :: proc(ws: ^World_Stream, focus: [3]f32, timeout_ms := 20000) -> bool {
    t0 := time.tick_now()
    keep := ws.desc.integrate_per_frame
    ws.desc.integrate_per_frame = 64
    defer ws.desc.integrate_per_frame = keep
    f := focus
    for {
        world_stream_update(ws, f)
        f = ws.focus
        if len(ws.requested) == 0 && stream_idle(&ws.streamer) { return true }
        if time.duration_milliseconds(time.tick_since(t0)) > f64(timeout_ms) { return false }
        time.sleep(200 * time.Microsecond)
    }
}

// ---------------------------------------------------------------------------
// Queries

// Ground height at local (x, z): the loaded cell's heightfield (edits
// included), else the height function (no edits).
world_stream_height :: proc(ws: ^World_Stream, x, z: f32) -> f32 {
    w := local_to_world(&ws.origin, {x, 0, z})
    k := world_stream_key_at(ws, w.x, w.z)
    if c, ok := ws.cells[k]; ok && len(c.hf.heights) > 0 { return r3d_hf_height_tri(&c.hf, x, z) - f32(ws.origin.offset.y) }
    return world_height_at(&ws.desc, &ws.noise, w.x, w.z) - f32(ws.origin.offset.y)
}

World_Prop_Hit :: struct {
    key:   Stream_Key,
    index: int,      // into the cell's props
    pos:   [3]f32,   // local
    dist:  f32,      // horizontal
}

// Visible props of loaded cells within radius of local p (horizontal), nearest first.
world_stream_props_near :: proc(ws: ^World_Stream, p: [3]f32, radius: f32, out: ^[dynamic]World_Prop_Hit) {
    clear(out)
    w := local_to_world(&ws.origin, p)
    k0 := world_stream_key_at(ws, w.x - f64(radius), w.z - f64(radius))
    k1 := world_stream_key_at(ws, w.x + f64(radius), w.z + f64(radius))
    for kz in k0.y ..= k1.y {
        for kx in k0.x ..= k1.x {
            c := ws.cells[{kx, kz}] or_else nil
            if c == nil { continue }
            for &pr, i in c.props {
                if pr.hidden { continue }
                lp := world_prop_local(ws, c, &pr)
                dd := linalg.length(lp.xz - p.xz)
                if dd <= radius { append(out, World_Prop_Hit{c.key, i, lp, dd}) }
            }
        }
    }
    slice.sort_by(out[:], proc(a, b: World_Prop_Hit) -> bool { return a.dist < b.dist || (a.dist == b.dist && a.pos.x < b.pos.x) })
}

// The local position of a point of interest.
world_stream_poi_local :: proc(ws: ^World_Stream, i: int) -> [3]f32 {
    return world_to_local(&ws.origin, ws.desc.pois[i].pos)
}

world_stream_poi_find :: proc(ws: ^World_Stream, name: string) -> int {
    for p, i in ws.desc.pois { if p.name == name { return i } }
    return -1
}

// ---------------------------------------------------------------------------
// Edits

@(private="file")
cell_edits :: proc(ws: ^World_Stream, key: Stream_Key) -> ^World_Edits {
    if _, ok := ws.edits[key]; !ok { ws.edits[key] = {} }
    return &ws.edits[key]
}

// A height brush at local (x, z): recorded in every cell it touches (in that
// cell's coordinates, so neighbours agree on their shared edge) and applied
// at once to the loaded ones.
world_stream_edit_height :: proc(ws: ^World_Stream, x, z, radius, delta: f32) {
    t0 := time.tick_now()
    w := local_to_world(&ws.origin, {x, 0, z})
    k0 := world_stream_key_at(ws, w.x - f64(radius), w.z - f64(radius))
    k1 := world_stream_key_at(ws, w.x + f64(radius), w.z + f64(radius))
    for kz in k0.y ..= k1.y {
        for kx in k0.x ..= k1.x {
            key := Stream_Key{kx, kz}
            corner := world_stream_cell_corner(ws, key)
            cx, cz := f32(w.x - corner.x), f32(w.z - corner.y)
            we := cell_edits(ws, key)
            world_edits_height(we, cx, cz, radius, delta)
            if c := ws.cells[key] or_else nil; c != nil && len(c.hf.heights) > 0 {
                one := World_Edits{}
                world_edits_height(&one, cx, cz, radius, delta)
                view := c.hf
                view.origin = {}
                world_edits_apply_heights(&one, &view)
                world_edits_destroy(&one)
                cell_refresh(ws, c)
            }
        }
    }
    ws.stats.edit_us_last = f64(time.duration_microseconds(time.tick_since(t0)))
}

// Place a prop at a local position (y as given). Returns its cell and id.
world_stream_place :: proc(ws: ^World_Stream, kind: int, pos: [3]f32, yaw: f32 = 0, scale: f32 = 1) -> (key: Stream_Key, id: u64) {
    t0 := time.tick_now()
    w := local_to_world(&ws.origin, pos)
    key = world_stream_key_at(ws, w.x, w.z)
    corner := world_stream_cell_corner(ws, key)
    rel := [3]f32{f32(w.x - corner.x), f32(w.y), f32(w.z - corner.y)}
    id = world_edits_place(cell_edits(ws, key), u32(kind), rel, yaw, scale)
    if c := ws.cells[key] or_else nil; c != nil {
        append(&c.props, World_Prop{id = id, kind = u16(kind), pos = rel, yaw = yaw, scale = scale, placed = true})
        c.version += 1
    }
    ws.stats.edit_us_last = f64(time.duration_microseconds(time.tick_since(t0)))
    return
}

// Remove a prop (generated or placed) by cell and id.
world_stream_remove :: proc(ws: ^World_Stream, key: Stream_Key, id: u64) {
    world_edits_remove(cell_edits(ws, key), id)
    if c := ws.cells[key] or_else nil; c != nil {
        for &p in c.props { if p.id == id { p.hidden = true } }
        c.version += 1
    }
}

// Every loaded cell is generated again from its seed and its edits (after a load).
world_stream_reload :: proc(ws: ^World_Stream) {
    keys := make([dynamic]Stream_Key, context.temp_allocator)
    for k in ws.cells { append(&keys, k) }
    for k in keys { cell_unload(ws, k) }
}

// The edit logs of every cell (compacted), versioned and checksummed.
world_stream_save :: proc(ws: ^World_Stream, allocator := context.allocator) -> []u8 {
    keys := make([dynamic]Stream_Key, context.temp_allocator)
    for k, &e in ws.edits {
        world_edits_compact(&e)
        if len(e.edits) > 0 { append(&keys, k) }
    }
    slice.sort_by(keys[:], proc(a, b: Stream_Key) -> bool { return a.y < b.y || (a.y == b.y && a.x < b.x) })
    body: Ser_Writer
    defer ser_writer_destroy(&body)
    ser_write_u64(&body, ws.desc.seed)
    ser_write_uvar(&body, u64(len(keys)))
    for k in keys {
        ser_write_i32(&body, k.x)
        ser_write_i32(&body, k.y)
        blob := world_edits_save(&ws.edits[k], context.temp_allocator)
        ser_write_bytes(&body, blob)
    }
    return ser_container_pack(WORLD_STREAM_MAGIC, WORLD_STREAM_VERSION, body.buf[:], allocator)
}

// Replaces the edits with a saved set and regenerates the loaded cells.
world_stream_load :: proc(ws: ^World_Stream, blob: []u8) -> bool {
    payload, version, err := ser_container_open(blob, WORLD_STREAM_MAGIC)
    if err != nil || version != WORLD_STREAM_VERSION { return false }
    r := ser_reader(payload)
    if ser_read_u64(&r) != ws.desc.seed { return false }
    n := ser_read_uvar(&r)
    if r.err || n > u64(len(payload)) { return false }
    loaded := make(map[Stream_Key]World_Edits)
    for _ in 0 ..< n {
        k := Stream_Key{ser_read_i32(&r), ser_read_i32(&r)}
        we, ok := world_edits_load(ser_read_bytes(&r))
        if r.err || !ok {
            for _, &e in loaded { world_edits_destroy(&e) }
            delete(loaded)
            return false
        }
        loaded[k] = we
    }
    for _, &e in ws.edits { world_edits_destroy(&e) }
    delete(ws.edits)
    ws.edits = loaded
    world_stream_reload(ws)
    return true
}

// A hash of the loaded cells' heights and visible props (tests, determinism).
world_stream_cell_hash :: proc(ws: ^World_Stream, key: Stream_Key) -> u64 {
    c := ws.cells[key] or_else nil
    if c == nil { return 0 }
    h := ser_hash(slice.to_bytes(c.hf.heights))
    for &p in c.props {
        if p.hidden { continue }
        v := [6]f32{f32(p.id & 0xffffff), f32(p.kind), p.pos.x, p.pos.y, p.pos.z, p.yaw}
        h = ser_hash(slice.to_bytes(v[:]), h)
    }
    return h
}
