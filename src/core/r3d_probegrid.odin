package voidengine

// Dynamic irradiance probe grid (probe GI): a world-space lattice of probes,
// each holding the light arriving at it from every direction as first-order
// spherical harmonics (L0 + L1) per colour channel, plus what it can see: the
// mean hit distance and mean squared hit distance in six axis lobes. Shading
// (env_probegrid in gl3d_env.odin, r3d_probegrid_eval on the CPU) blends the
// eight probes around a point, weighting each by
//
//   trilinear x wrap(facing) x Chebyshev(visibility)
//
// so a probe on the far side of a wall, whose rays stop at the wall, gets
// almost no weight and light does not leak through it.
//
// Probes are traced on the CPU against static triangles (R3D_Tri_Mesh) with
// the bake lighting of the bounce volume (r3d_bake_radiance_indirect: the sun
// with its shadow, the bake's local lights, emissive materials), and a ray
// that leaves the geometry sees the sky ambient. At each hit the surface's
// own indirect light is the grid's previous state, so passes (and frames)
// add bounces. The grid's irradiance therefore holds the sky as well, with
// its occlusion: inside the grid it replaces the sky ambient and the baked
// bounce volume; outside it the env lighting falls back to them.
//
//   g: R3D_Probe_Grid
//   r3d_probegrid_init(&g, bmin, bmax, spacing)            // a placed volume
//   r3d_probegrid_bake(&jobs, &g, &mesh, &bake_env)        // full update at load
//   each frame:
//   r3d_probegrid_update(&jobs, &g, &mesh, &bake_env, cam) // a budget of probes, blended in
//   gl3d_env_set_probe_grid(&env, &g)                       // upload when it changed
//
// The incremental path retraces a rotating slice of probes each frame, with
// priority for probes marked dirty (moved or changed lights:
// r3d_probegrid_mark_dirty, or automatically when R3D_Bake_Env.lights change)
// and for probes near the camera. New results are blended over the old with
// hysteresis, so a change of sun or a moved light converges over frames
// instead of in one hitch. With rotate on, each trace turns the ray set by a
// rotation hashed from (seed, frame, probe): noise averages out over frames
// and runs stay deterministic. Guide: docs/PROBE-GI.md.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"

R3D_PROBE_RAYS :: 64
R3D_PROBE_SH_Y0 :: f32(0.282095) // Y00
R3D_PROBE_SH_Y1 :: f32(0.488603) // Y1m / axis component

R3D_PROBE_HAS_DATA :: u8(1) // holds light (traced, or seeded by a resize)
R3D_PROBE_TRACED   :: u8(2) // traced at least once at this position
R3D_PROBE_INSIDE   :: u8(4) // inside geometry (most rays hit back faces): never used for shading

R3D_Probe :: struct {
    sh:  [3][4]f32, // per colour channel: L0, then L1 along x, y, z (coefficients of 0.282095 and 0.488603 * d)
    vis: [6][2]f32, // per axis lobe (+x, -x, +y, -y, +z, -z): mean hit distance, mean squared hit distance
}

R3D_Probe_Grid :: struct {
    res:         [3]int,
    spacing:     f32,
    origin:      [3]f32, // world position of probe (0, 0, 0)
    extent:      [3]f32, // the volume asked for at init (resizes keep it)
    probes:      []R3D_Probe,
    state:       []u8,   // R3D_PROBE_* flags
    age:         []u64,  // frame of the last trace
    dirty:       []bool,
    rays:        int,
    max_dist:    f32,    // visibility distances are clamped here (0: 2 x spacing)
    normal_bias: f32,    // shading points move this far along the normal before weighting (0: 0.25 x spacing)
    hysteresis:  f32,    // incremental: share of the old value kept per retrace (0.8)
    budget:      int,    // incremental: probes retraced per frame
    near_radius: f32,    // probes this close to the camera get priority (m; 0: 2 x spacing)
    near_period: int,    // ... when not retraced for this many frames
    rotate:      bool,   // turn the ray set per trace (hashed rotation)
    no_visibility: bool, // shading skips the Chebyshev test (cheap tiers: half the texture fetches; light can leak through walls)
    seed:        u64,
    frame:       u64,
    cursor:      int,    // the rotating slice
    updated:     int,    // probes traced by the last update
    version:     u64,    // bumps when the data changes (the GPU side re-uploads)
    last_lights: [dynamic]R3D_Bake_Light,
    last_sun:    [6]f32,
    lights_seen: bool,
}

// Probes of a grid over [bmin, bmax] spaced `spacing` metres (at least two
// per axis that has extent). All probes start without data: shading falls
// back to the sky ambient until they are traced.
r3d_probegrid_init :: proc(g: ^R3D_Probe_Grid, bmin, bmax: [3]f32, spacing: f32, rays := R3D_PROBE_RAYS) {
    r3d_probegrid_destroy(g)
    sp := max(spacing, 0.05)
    ext := linalg.max(bmax - bmin, [3]f32{0, 0, 0})
    res := [3]int{int(math.ceil(ext.x / sp)) + 1, int(math.ceil(ext.y / sp)) + 1, int(math.ceil(ext.z / sp)) + 1}
    g^ = {
        res = res, spacing = sp, origin = bmin, extent = ext, rays = max(rays, 6), hysteresis = 0.8, budget = 64,
        near_period = 8, rotate = true, seed = 1,
    }
    probegrid_alloc(g)
}

@(private="file")
probegrid_alloc :: proc(g: ^R3D_Probe_Grid) {
    n := g.res.x * g.res.y * g.res.z
    g.probes = make([]R3D_Probe, n)
    g.state = make([]u8, n)
    g.age = make([]u64, n)
    g.dirty = make([]bool, n)
}

r3d_probegrid_destroy :: proc(g: ^R3D_Probe_Grid) {
    delete(g.probes)
    delete(g.state)
    delete(g.age)
    delete(g.dirty)
    delete(g.last_lights)
    g^ = {}
}

r3d_probegrid_count :: proc "contextless" (g: ^R3D_Probe_Grid) -> int { return g.res.x * g.res.y * g.res.z }

r3d_probegrid_index :: proc "contextless" (g: ^R3D_Probe_Grid, i, j, k: int) -> int { return (k * g.res.y + j) * g.res.x + i }

r3d_probegrid_cell :: proc "contextless" (g: ^R3D_Probe_Grid, idx: int) -> [3]int {
    return {idx % g.res.x, (idx / g.res.x) % g.res.y, idx / (g.res.x * g.res.y)}
}

r3d_probegrid_pos :: proc "contextless" (g: ^R3D_Probe_Grid, idx: int) -> [3]f32 {
    c := r3d_probegrid_cell(g, idx)
    return g.origin + [3]f32{f32(c.x), f32(c.y), f32(c.z)} * g.spacing
}

r3d_probegrid_max_dist :: proc "contextless" (g: ^R3D_Probe_Grid) -> f32 { return g.max_dist > 0 ? g.max_dist : 2 * g.spacing }
r3d_probegrid_bias :: proc "contextless" (g: ^R3D_Probe_Grid) -> f32 { return g.normal_bias > 0 ? g.normal_bias : 0.25 * g.spacing }

// ---------------------------------------------------------------------------
// Spherical harmonics (L0 + L1). Coefficients are c = integral L(w) Y(w) dw;
// the irradiance a surface facing n receives, divided by pi (the units of the
// ambient term), is the cosine-convolved reconstruction
//   E(n) / pi = 0.282095 c0 + (2/3) 0.488603 dot(c1, n)

// Add a radiance sample `value` along unit d with quadrature weight w
// (4 pi / N for N evenly spread directions).
r3d_sh1_add :: #force_inline proc "contextless" (sh: ^[4]f32, d: [3]f32, value, w: f32) {
    sh[0] += value * R3D_PROBE_SH_Y0 * w
    k := value * R3D_PROBE_SH_Y1 * w
    sh[1] += k * d.x
    sh[2] += k * d.y
    sh[3] += k * d.z
}

// Irradiance / pi for a surface facing unit n.
r3d_sh1_irradiance :: #force_inline proc "contextless" (sh: [4]f32, n: [3]f32) -> f32 {
    return R3D_PROBE_SH_Y0 * sh[0] + (2.0 / 3.0) * R3D_PROBE_SH_Y1 * (sh[1] * n.x + sh[2] * n.y + sh[3] * n.z)
}

// The radiance itself along unit d (the band-limited reconstruction).
r3d_sh1_radiance :: #force_inline proc "contextless" (sh: [4]f32, d: [3]f32) -> f32 {
    return R3D_PROBE_SH_Y0 * sh[0] + R3D_PROBE_SH_Y1 * (sh[1] * d.x + sh[2] * d.y + sh[3] * d.z)
}

// Radiance from a direction that leaves the geometry: chosen so an open probe
// reproduces the bake's hemisphere ambient exactly (amb(n) = a + (2/3) b n.y
// for L(d) = a + b d.y).
r3d_probe_sky :: proc "contextless" (env: ^R3D_Bake_Env, d: [3]f32) -> [3]f32 {
    a := (env.amb_up + env.amb_down) * 0.5
    b := (env.amb_up - env.amb_down) * 0.75
    return a + b * d.y
}

// Chebyshev visibility of one lobe (mean, mean squared) at distance r: 1 in
// front of what the probe saw, falling off fast behind it (cubed bound).
r3d_probe_chebyshev :: #force_inline proc "contextless" (m: [2]f32, r: f32) -> f32 {
    if r <= m.x { return 1 }
    variance := abs(m.y - m.x * m.x)
    d := r - m.x
    ch := variance / (variance + d * d)
    return ch * ch * ch
}

// How visible a point at distance r along unit a (from the probe) is to the
// probe: the Chebyshev test of each facing axis lobe, blended by a's
// components to the fourth (sharp, so an open lobe beside a blocked one does
// not let light through). Mirrors env_probegrid.
r3d_probe_visibility :: proc "contextless" (p: ^R3D_Probe, a: [3]f32, r: f32) -> f32 {
    a2 := a * a
    a4 := a2 * a2
    s := a4.x + a4.y + a4.z
    vx := r3d_probe_chebyshev(a.x >= 0 ? p.vis[0] : p.vis[1], r)
    vy := r3d_probe_chebyshev(a.y >= 0 ? p.vis[2] : p.vis[3], r)
    vz := r3d_probe_chebyshev(a.z >= 0 ? p.vis[4] : p.vis[5], r)
    return (vx * a4.x + vy * a4.y + vz * a4.z) / max(s, 1e-6)
}

// The eight probes around p (a surface point facing unit n) and their
// normalised weights (trilinear x facing x visibility); ok is false outside
// the grid or when no probe around p has data. Mirrors env_probegrid.
r3d_probegrid_weights :: proc(g: ^R3D_Probe_Grid, p, n: [3]f32) -> (idx: [8]int, w: [8]f32, ok: bool) {
    if len(g.probes) == 0 { return }
    pb := p + n * r3d_probegrid_bias(g)
    gp := (pb - g.origin) / g.spacing
    resf := [3]f32{f32(g.res.x), f32(g.res.y), f32(g.res.z)}
    if gp.x < -0.5 || gp.y < -0.5 || gp.z < -0.5 || gp.x > resf.x - 0.5 || gp.y > resf.y - 0.5 || gp.z > resf.z - 0.5 { return }
    gc := linalg.clamp(gp, [3]f32{0, 0, 0}, resf - 1)
    base: [3]int
    for a in 0 ..< 3 { base[a] = math.clamp(int(math.floor(gc[a])), 0, max(g.res[a] - 2, 0)) }
    f := linalg.clamp(gc - [3]f32{f32(base.x), f32(base.y), f32(base.z)}, [3]f32{0, 0, 0}, [3]f32{1, 1, 1})
    sum: f32
    for c in 0 ..< 8 {
        o := [3]int{c & 1, (c >> 1) & 1, (c >> 2) & 1}
        q := linalg.min(base + o, g.res - 1)
        id := r3d_probegrid_index(g, q.x, q.y, q.z)
        idx[c] = id
        tri := (o.x == 1 ? f.x : 1 - f.x) * (o.y == 1 ? f.y : 1 - f.y) * (o.z == 1 ? f.z : 1 - f.z)
        st := g.state[id]
        if tri <= 0 || st & R3D_PROBE_HAS_DATA == 0 || st & R3D_PROBE_INSIDE != 0 { continue }
        P := g.origin + [3]f32{f32(q.x), f32(q.y), f32(q.z)} * g.spacing
        dv := P - pb
        r := linalg.length(dv)
        u := r > 1e-4 ? dv / r : n
        wrap := (linalg.dot(u, n) + 1) * 0.5
        ww := wrap * wrap + 0.2
        ww *= r3d_probe_visibility(&g.probes[id], -u, r)
        ww = max(ww, 1e-6) * tri
        w[c] = ww
        sum += ww
    }
    if sum <= 0 { return }
    for c in 0 ..< 8 { w[c] /= sum }
    return idx, w, true
}

// Irradiance / pi (the units of the ambient term: sky and bounce) at p for a
// surface facing unit n; ok false outside the grid or without data.
r3d_probegrid_eval :: proc(g: ^R3D_Probe_Grid, p, n: [3]f32) -> (e: [3]f32, ok: bool) {
    idx, w, wok := r3d_probegrid_weights(g, p, n)
    if !wok { return }
    for c in 0 ..< 8 {
        if w[c] <= 0 { continue }
        pr := &g.probes[idx[c]]
        for ch in 0 ..< 3 { e[ch] += w[c] * r3d_sh1_irradiance(pr.sh[ch], n) }
    }
    return linalg.max(e, [3]f32{0, 0, 0}), true
}

// ---------------------------------------------------------------------------
// Tracing

@(private="file")
Probe_Job :: struct {
    g:       ^R3D_Probe_Grid, // read only while the job runs
    mesh:    ^R3D_Tri_Mesh,
    env:     ^R3D_Bake_Env,
    dirs:    [][3]f32,
    list:    []int,       // probes to trace (nil: all, in index order)
    out:     []R3D_Probe, // one per list entry
    inside:  []bool,
    far:     f32,
    rotate:  bool,
}

@(private="file")
splitmix :: proc "contextless" (x: ^u64) -> u64 {
    x^ += 0x9E3779B97F4A7C15
    z := x^
    z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ~ (z >> 27)) * 0x94D049BB133111EB
    return z ~ (z >> 31)
}

// A uniformly random rotation (unit quaternion, Shoemake) from a hash.
@(private="file")
probe_rotation :: proc "contextless" (seed, frame: u64, idx: int) -> quaternion128 {
    s := seed * 0x100000001B3 ~ frame * 0xD6E8FEB86659FD93 ~ u64(idx) * 0xA0761D6478BD642F
    u1 := f32(splitmix(&s) >> 40) / f32(1 << 24)
    u2 := f32(splitmix(&s) >> 40) / f32(1 << 24)
    u3 := f32(splitmix(&s) >> 40) / f32(1 << 24)
    a, b := math.sqrt(1 - u1), math.sqrt(u1)
    t2, t3 := 2 * math.PI * u2, 2 * math.PI * u3
    q: quaternion128
    q.x, q.y, q.z, q.w = a * math.sin(t2), a * math.cos(t2), b * math.sin(t3), b * math.cos(t3)
    return q
}

// One probe: light arriving from each ray direction (hits: the surface's
// outgoing radiance; misses: the sky) into SH, hit distances into the lobes.
@(private="file")
probe_trace :: proc(j: ^Probe_Job, id: int) -> (pr: R3D_Probe, inside: bool) {
    g := j.g
    p := r3d_probegrid_pos(g, id)
    maxd := r3d_probegrid_max_dist(g)
    q: quaternion128 = 1
    if j.rotate { q = probe_rotation(g.seed, g.frame, id) }
    wq := 4 * math.PI / f32(len(j.dirs))
    lw, lm, lm2: [6]f32
    back := 0
    for d0 in j.dirs {
        d := j.rotate ? linalg.quaternion128_mul_vector3(q, d0) : d0
        rad: [3]f32
        dist := maxd
        t, tri, bk, hit := r3d_tri_mesh_raycast(j.mesh, p, d, j.far)
        if hit && bk {
            back += 1
            dist = min(t, maxd) * 0.2 // a back face close by: the probe is likely inside, shorten what it sees
        } else if hit {
            tr := &j.mesh.tris[tri]
            x := p + d * t
            ind, iok := r3d_probegrid_eval(g, x, tr.n)
            if !iok { ind = r3d_bake_ambient(j.env, tr.n) } // first pass, or outside the grid
            rad = r3d_bake_radiance_indirect(j.mesh, j.env, j.far, x, tr.n, tr.mask, ind)
            dist = min(t, maxd)
        } else {
            rad = r3d_probe_sky(j.env, d)
        }
        for ch in 0 ..< 3 { r3d_sh1_add(&pr.sh[ch], d, rad[ch], wq) }
        for a in 0 ..< 6 {
            c := d[a / 2] * (a % 2 == 0 ? 1 : -1)
            if c <= 0 { continue }
            c2 := c * c
            w := c2 * c2
            lw[a] += w
            lm[a] += w * dist
            lm2[a] += w * dist * dist
        }
    }
    for a in 0 ..< 6 {
        if lw[a] > 0 { pr.vis[a] = {lm[a] / lw[a], lm2[a] / lw[a]} } else { pr.vis[a] = {maxd, maxd * maxd} }
    }
    inside = f32(back) > 0.25 * f32(len(j.dirs))
    return
}

@(private="file")
probe_body :: proc(user: rawptr, start, end: int) {
    j := (^Probe_Job)(user)
    for k in start ..< end {
        id := j.list != nil ? j.list[k] : k
        j.out[k], j.inside[k] = probe_trace(j, id)
    }
}

@(private="file")
probe_far :: proc(g: ^R3D_Probe_Grid, m: ^R3D_Tri_Mesh) -> f32 {
    ext := [3]f32{f32(g.res.x), f32(g.res.y), f32(g.res.z)} * g.spacing
    return linalg.length(m.bmax - m.bmin) + linalg.length(ext) + 1
}

// Full update: every probe, `bounces` passes (each pass lights the hits with
// the previous one), spread over the job workers (js nil: serial). Clears the
// dirty marks; deterministic (rays are not rotated).
r3d_probegrid_bake :: proc(js: ^Job_System, g: ^R3D_Probe_Grid, m: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, bounces := 2) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // per-frame callers: nothing piles up in the temp arena
    n := r3d_probegrid_count(g)
    if n == 0 { return }
    dirs := r3d_sphere_dirs(g.rays, context.temp_allocator)
    out := make([]R3D_Probe, n, context.temp_allocator)
    inside := make([]bool, n, context.temp_allocator)
    for &s in g.state { s = 0 }
    for pass in 0 ..< max(bounces, 1) {
        _ = pass
        job := Probe_Job{g = g, mesh = m, env = env, dirs = dirs, out = out, inside = inside, far = probe_far(g, m)}
        jobs_parallel_for(js, n, 8, &job, probe_body)
        copy(g.probes, out)
        for id in 0 ..< n {
            g.state[id] = R3D_PROBE_HAS_DATA | R3D_PROBE_TRACED | (inside[id] ? R3D_PROBE_INSIDE : 0)
            g.age[id] = g.frame
        }
    }
    for &d in g.dirty { d = false }
    probegrid_note_env(g, env, false)
    g.version += 1
}

// Mark every probe within radius of center (m) for retracing first.
r3d_probegrid_mark_dirty :: proc(g: ^R3D_Probe_Grid, center: [3]f32, radius: f32) {
    rr := radius + g.spacing
    lo := linalg.floor((center - rr - g.origin) / g.spacing)
    hi := linalg.ceil((center + rr - g.origin) / g.spacing)
    for k in max(int(lo.z), 0) ..= min(int(hi.z), g.res.z - 1) {
        for j in max(int(lo.y), 0) ..= min(int(hi.y), g.res.y - 1) {
            for i in max(int(lo.x), 0) ..= min(int(hi.x), g.res.x - 1) {
                id := r3d_probegrid_index(g, i, j, k)
                if linalg.length(r3d_probegrid_pos(g, id) - center) <= rr { g.dirty[id] = true }
            }
        }
    }
}

// Compare the bake lighting with what the grid last saw: moved, recoloured,
// added or removed lights mark their old and new spheres dirty.
@(private="file")
probegrid_note_env :: proc(g: ^R3D_Probe_Grid, env: ^R3D_Bake_Env, mark: bool) {
    if mark && g.lights_seen {
        same :: proc(a, b: R3D_Bake_Light) -> bool { return a.pos == b.pos && a.color == b.color && a.radius == b.radius }
        n := max(len(env.lights), len(g.last_lights))
        for i in 0 ..< n {
            has_new, has_old := i < len(env.lights), i < len(g.last_lights)
            if has_new && has_old && same(env.lights[i], g.last_lights[i]) { continue }
            if has_old { r3d_probegrid_mark_dirty(g, g.last_lights[i].pos, g.last_lights[i].radius) }
            if has_new { r3d_probegrid_mark_dirty(g, env.lights[i].pos, env.lights[i].radius) }
        }
    }
    clear(&g.last_lights)
    append(&g.last_lights, ..env.lights)
    g.last_sun = {env.sun_dir.x, env.sun_dir.y, env.sun_dir.z, env.sun_color.x, env.sun_color.y, env.sun_color.z}
    g.lights_seen = true
}

// The probes to retrace this frame, at most g.budget: dirty probes first (up
// to half the budget, in index order), then probes within near_radius of the
// camera not retraced for near_period frames (up to a quarter, nearest
// first), then the rotating slice. Pure apart from the cursor and the dirty
// marks it consumes; deterministic.
r3d_probegrid_schedule :: proc(g: ^R3D_Probe_Grid, cam: [3]f32, out: ^[dynamic]int) {
    clear(out)
    n := r3d_probegrid_count(g)
    B := min(g.budget, n)
    if B <= 0 { return }
    picked := make([]bool, n, context.temp_allocator)
    // 1. dirty
    for id in 0 ..< n {
        if len(out) >= B / 2 { break }
        if !g.dirty[id] { continue }
        g.dirty[id] = false
        picked[id] = true
        append(out, id)
    }
    // 2. near the camera
    nr := g.near_radius > 0 ? g.near_radius : 2 * g.spacing
    Near :: struct { id: int, d: f32 }
    near := make([dynamic]Near, context.temp_allocator)
    lo := linalg.floor((cam - nr - g.origin) / g.spacing)
    hi := linalg.ceil((cam + nr - g.origin) / g.spacing)
    for k in max(int(lo.z), 0) ..= min(int(hi.z), g.res.z - 1) {
        for j in max(int(lo.y), 0) ..= min(int(hi.y), g.res.y - 1) {
            for i in max(int(lo.x), 0) ..= min(int(hi.x), g.res.x - 1) {
                id := r3d_probegrid_index(g, i, j, k)
                if picked[id] { continue }
                d := linalg.length(r3d_probegrid_pos(g, id) - cam)
                stale := g.state[id] & R3D_PROBE_TRACED == 0 || g.frame - g.age[id] >= u64(max(g.near_period, 1))
                if d <= nr && stale { append(&near, Near{id, d}) }
            }
        }
    }
    slice.sort_by(near[:], proc(a, b: Near) -> bool { return a.d < b.d || (a.d == b.d && a.id < b.id) })
    quota := len(out) + B / 4
    for nb in near {
        if len(out) >= quota { break }
        picked[nb.id] = true
        append(out, nb.id)
    }
    // 3. the rotating slice
    for steps := 0; len(out) < B && steps < n; steps += 1 {
        id := g.cursor
        g.cursor = (g.cursor + 1) % n
        if picked[id] { continue }
        picked[id] = true
        append(out, id)
    }
}

// Incremental update: retrace this frame's probes (r3d_probegrid_schedule)
// on the job workers and blend them in with hysteresis (a probe without data
// takes the new value as is). Returns the number traced.
r3d_probegrid_update :: proc(js: ^Job_System, g: ^R3D_Probe_Grid, m: ^R3D_Tri_Mesh, env: ^R3D_Bake_Env, cam: [3]f32) -> int {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // runs every frame: release its scratch on return
    g.frame += 1
    g.updated = 0
    if r3d_probegrid_count(g) == 0 { return 0 }
    probegrid_note_env(g, env, true)
    list := make([dynamic]int, context.temp_allocator)
    r3d_probegrid_schedule(g, cam, &list)
    if len(list) == 0 { return 0 }
    out := make([]R3D_Probe, len(list), context.temp_allocator)
    inside := make([]bool, len(list), context.temp_allocator)
    dirs := r3d_sphere_dirs(g.rays, context.temp_allocator)
    job := Probe_Job{g = g, mesh = m, env = env, dirs = dirs, list = list[:], out = out, inside = inside, far = probe_far(g, m), rotate = g.rotate}
    jobs_parallel_for(js, len(list), 2, &job, probe_body)
    h := clamp(g.hysteresis, 0, 0.99)
    for id, k in list {
        pr := &g.probes[id]
        if g.state[id] & R3D_PROBE_HAS_DATA == 0 {
            pr^ = out[k]
        } else {
            for ch in 0 ..< 3 { for c in 0 ..< 4 { pr.sh[ch][c] = pr.sh[ch][c] * h + out[k].sh[ch][c] * (1 - h) } }
            for a in 0 ..< 6 { pr.vis[a] = pr.vis[a] * h + out[k].vis[a] * (1 - h) }
        }
        g.state[id] = R3D_PROBE_HAS_DATA | R3D_PROBE_TRACED | (inside[k] ? R3D_PROBE_INSIDE : 0)
        g.age[id] = g.frame
    }
    g.updated = len(list)
    g.version += 1
    return len(list)
}

// Move a camera-following grid: snap the origin so `center` sits in the
// middle (x and z; y stays), shifting the probes that stay in range and
// clearing the ones that enter (they wait for a trace). True when it moved.
r3d_probegrid_follow :: proc(g: ^R3D_Probe_Grid, center: [3]f32) -> bool {
    if r3d_probegrid_count(g) == 0 { return false }
    half := [3]f32{f32(g.res.x - 1), 0, f32(g.res.z - 1)} * g.spacing * 0.5
    want := center - half
    sx := int(math.round((want.x - g.origin.x) / g.spacing))
    sz := int(math.round((want.z - g.origin.z) / g.spacing))
    if sx == 0 && sz == 0 { return false }
    n := r3d_probegrid_count(g)
    probes := make([]R3D_Probe, n)
    state := make([]u8, n)
    age := make([]u64, n)
    dirty := make([]bool, n)
    for k in 0 ..< g.res.z {
        for j in 0 ..< g.res.y {
            for i in 0 ..< g.res.x {
                oi, ok := i + sx, k + sz
                if oi < 0 || ok < 0 || oi >= g.res.x || ok >= g.res.z { continue }
                src := r3d_probegrid_index(g, oi, j, ok)
                dst := r3d_probegrid_index(g, i, j, k)
                probes[dst], state[dst], age[dst], dirty[dst] = g.probes[src], g.state[src], g.age[src], g.dirty[src]
            }
        }
    }
    delete(g.probes); delete(g.state); delete(g.age); delete(g.dirty)
    g.probes, g.state, g.age, g.dirty = probes, state, age, dirty
    g.origin += [3]f32{f32(sx), 0, f32(sz)} * g.spacing
    g.cursor = 0
    g.version += 1
    return true
}

// Change the lattice (a quality tier): new probes over the same volume at
// `spacing`, each seeded from the nearest old probe so the lighting does not
// drop while the new ones are traced (they are not marked traced, so the
// rotating slice and the near-camera pass pick them up). No hitch: no tracing
// here.
r3d_probegrid_resize :: proc(g: ^R3D_Probe_Grid, spacing: f32, rays: int) {
    sp := max(spacing, 0.05)
    if sp == g.spacing && rays == g.rays { return }
    g.rays = max(rays, 6)
    if sp == g.spacing { return }
    old := g^
    ext := g.extent
    g.spacing = sp
    g.res = {int(math.ceil(ext.x / sp)) + 1, int(math.ceil(ext.y / sp)) + 1, int(math.ceil(ext.z / sp)) + 1}
    probegrid_alloc(g)
    g.cursor = 0
    for id in 0 ..< r3d_probegrid_count(g) {
        p := r3d_probegrid_pos(g, id)
        c := linalg.clamp(linalg.round((p - old.origin) / old.spacing), [3]f32{0, 0, 0}, [3]f32{f32(old.res.x - 1), f32(old.res.y - 1), f32(old.res.z - 1)})
        src := (int(c.z) * old.res.y + int(c.y)) * old.res.x + int(c.x)
        g.probes[id] = old.probes[src]
        g.state[id] = old.state[src] & ~R3D_PROBE_TRACED
    }
    delete(old.probes); delete(old.state); delete(old.age); delete(old.dirty)
    g.version += 1
}

// ---------------------------------------------------------------------------
// Scene triangles

// Append a model's static triangles (rest pose, LOD 0, no skinned parts)
// placed by `world`, with one bake albedo per material (mask = albedo index),
// to build an R3D_Tri_Mesh and the R3D_Bake_Env.albedo the probes trace.
r3d_bake_add_model :: proc(tris: ^[dynamic]R3D_Tri, albedo: ^[dynamic][3]f32, m: ^R3D_Model, world: matrix[4, 4]f32) {
    base := len(albedo)
    for &mt in m.materials { append(albedo, bake_material_albedo(m, &mt)) }
    if len(m.materials) == 0 { append(albedo, [3]f32{0.5, 0.5, 0.5}) }
    pose: R3D_Model_Pose
    r3d_model_pose_init(&pose, m)
    defer r3d_model_pose_destroy(&pose)
    for &prim in m.prims {
        if prim.skin >= 0 || prim.lod != 0 { continue }
        mat := world
        if prim.node >= 0 && prim.node < len(pose.global) { mat = world * pose.global[prim.node] }
        for i := 0; i + 2 < len(prim.indices); i += 3 {
            p0 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i]].pos)
            p1 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 1]].pos)
            p2 := r3d_mat4_transform_point(mat, prim.vertices[prim.indices[i + 2]].pos)
            if linalg.length2(linalg.cross(p1 - p0, p2 - p0)) < 1e-14 { continue }
            append(tris, r3d_tri_make(p0, p1, p2, u32(base + max(prim.material, 0))))
        }
    }
}

// ---------------------------------------------------------------------------
// Quality tiers

// What a quality tier spends on probe GI and live reflection probes.
R3D_Probe_Settings :: struct {
    grid_scale:    f32, // probe spacing x the game's base spacing (1 full resolution, 2 half)
    rays:          int, // rays per probe trace
    budget:        int, // probes retraced per frame
    hysteresis:    f32,
    visibility:    bool, // the Chebyshev visibility test in shading (off: half the fetches, light can leak through thin walls)
    refl_size:     int, // live reflection probe face size (0: no live capture; baked or sky reflections only)
    refl_interval: int, // frames between captured cube faces (1: a face every frame, a full cube in 6)
}

// The six auto-quality tiers.
R3D_PROBE_TIER_SETTINGS := [R3D_Quality_Tier]R3D_Probe_Settings{
    .Performance = {grid_scale = 2,   rays = 24, budget = 8,  hysteresis = 0.85, visibility = false, refl_size = 0,   refl_interval = 0},
    .Low         = {grid_scale = 2,   rays = 32, budget = 16, hysteresis = 0.85, visibility = false, refl_size = 0,   refl_interval = 0},
    .Medium      = {grid_scale = 1.5, rays = 48, budget = 24, hysteresis = 0.8,  visibility = false, refl_size = 64,  refl_interval = 4},
    .High        = {grid_scale = 1,   rays = 64, budget = 32, hysteresis = 0.8,  visibility = true,  refl_size = 64,  refl_interval = 2},
    .Very_High   = {grid_scale = 1,   rays = 64, budget = 48, hysteresis = 0.8,  visibility = true,  refl_size = 128, refl_interval = 1},
    .Ultra       = {grid_scale = 1,   rays = 96, budget = 64, hysteresis = 0.8,  visibility = true,  refl_size = 128, refl_interval = 1},
}

r3d_probe_settings_for_tier :: proc "contextless" (t: R3D_Quality_Tier) -> R3D_Probe_Settings {
    return R3D_PROBE_TIER_SETTINGS[t]
}

// The look tiers (look3d.odin): low, medium and high = the auto tiers of the
// same name, epic = Ultra.
r3d_probe_settings :: proc "contextless" (q: R3D_Quality) -> R3D_Probe_Settings {
    switch q {
    case .Low: return R3D_PROBE_TIER_SETTINGS[.Low]
    case .Medium: return R3D_PROBE_TIER_SETTINGS[.Medium]
    case .High: return R3D_PROBE_TIER_SETTINGS[.High]
    case .Epic: return R3D_PROBE_TIER_SETTINGS[.Ultra]
    }
    return R3D_PROBE_TIER_SETTINGS[.High]
}

// Apply a tier to a grid built at `base_spacing`: spacing, rays, budget,
// hysteresis (r3d_probegrid_resize keeps the light while the new lattice
// converges).
r3d_probegrid_apply_settings :: proc(g: ^R3D_Probe_Grid, s: R3D_Probe_Settings, base_spacing: f32) {
    r3d_probegrid_resize(g, base_spacing * max(s.grid_scale, 0.25), s.rays)
    g.budget = s.budget
    g.hysteresis = s.hysteresis
    g.no_visibility = !s.visibility
}
