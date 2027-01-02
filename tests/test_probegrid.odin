package voidengine_test

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import engine "../src/core"

// A closed box with outward faces.
@(private="file")
pg_box :: proc(out: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32, mask: u32) {
    c := (lo + hi) * 0.5
    v := [8][3]f32{
        {lo.x, lo.y, lo.z}, {hi.x, lo.y, lo.z}, {hi.x, hi.y, lo.z}, {lo.x, hi.y, lo.z},
        {lo.x, lo.y, hi.z}, {hi.x, lo.y, hi.z}, {hi.x, hi.y, hi.z}, {lo.x, hi.y, hi.z},
    }
    faces := [6][4]int{{0, 1, 2, 3}, {4, 5, 6, 7}, {0, 1, 5, 4}, {3, 2, 6, 7}, {0, 3, 7, 4}, {1, 2, 6, 5}}
    for f in faces {
        for tri in ([2][3]int{{f[0], f[1], f[2]}, {f[0], f[2], f[3]}}) {
            t := engine.r3d_tri_make(v[tri[0]], v[tri[1]], v[tri[2]], mask)
            if linalg.dot(t.n, (t.a + t.b + t.c) / 3 - c) < 0 { t = engine.r3d_tri_make(v[tri[0]], v[tri[2]], v[tri[1]], mask) }
            append(out, t)
        }
    }
}

// L0 + L1 projection of a known function: L(d) = a + b d.y reconstructs
// exactly, and its irradiance / pi is a + (2/3) b n.y (the cosine lobe).
// The sky radiance of an open probe reproduces the bake hemisphere ambient.
@(test)
test_probegrid_sh :: proc(t: ^testing.T) {
    dirs := engine.r3d_sphere_dirs(4096, context.temp_allocator)
    w := 4 * math.PI / f32(len(dirs))
    a, b := f32(0.6), f32(0.4)
    sh: [4]f32
    for d in dirs { engine.r3d_sh1_add(&sh, d, a + b * d.y, w) }
    for n in ([?][3]f32{{0, 1, 0}, {0, -1, 0}, {1, 0, 0}, {0, 0.6, 0.8}}) {
        e := engine.r3d_sh1_irradiance(sh, n)
        testing.expectf(t, abs(e - (a + 2.0 / 3.0 * b * n.y)) < 1e-3, "irradiance at %v: %v", n, e)
        l := engine.r3d_sh1_radiance(sh, n)
        testing.expectf(t, abs(l - (a + b * n.y)) < 1e-3, "radiance at %v: %v", n, l)
    }
    env := engine.R3D_Bake_Env{amb_up = {0.5, 0.6, 0.8}, amb_down = {0.1, 0.09, 0.07}}
    s: [3][4]f32
    for d in dirs {
        L := engine.r3d_probe_sky(&env, d)
        for ch in 0 ..< 3 { engine.r3d_sh1_add(&s[ch], d, L[ch], w) }
    }
    for n in ([?][3]f32{{0, 1, 0}, {0, -1, 0}, {1, 0, 0}}) {
        want := engine.r3d_bake_ambient(&env, n)
        for ch in 0 ..< 3 {
            got := engine.r3d_sh1_irradiance(s[ch], n)
            testing.expectf(t, abs(got - want[ch]) < 2e-3, "sky irradiance %v ch %d: %v want %v", n, ch, got, want[ch])
        }
    }
}

// Probe weights sum to 1, and a probe on the far side of a wall gets about
// none: its rays stop at the wall (Chebyshev visibility test).
@(test)
test_probegrid_weights_wall :: proc(t: ^testing.T) {
    alb := [][3]f32{{0.5, 0.5, 0.5}}
    env := engine.R3D_Bake_Env{sun_dir = {0.3, -1, 0.2}, sun_color = {1, 1, 1}, amb_up = {0.3, 0.3, 0.3}, amb_down = {0.1, 0.1, 0.1}, albedo = alb}
    tris: [dynamic]engine.R3D_Tri
    pg_box(&tris, {0.9, -5, -5}, {1.1, 5, 5}, 0)
    m := engine.r3d_tri_mesh_build(tris)
    defer engine.r3d_tri_mesh_destroy(&m)
    g: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g, {0, 0, 0}, {2, 0, 0}, 2, 128)
    defer engine.r3d_probegrid_destroy(&g)
    testing.expect_value(t, g.res, [3]int{2, 1, 1})
    engine.r3d_probegrid_bake(nil, &g, &m, &env, 1)
    for id in 0 ..< 2 { testing.expect(t, g.state[id] & engine.R3D_PROBE_INSIDE == 0) }
    up := [3]f32{0, 1, 0}
    {
        idx, w, ok := engine.r3d_probegrid_weights(&g, {0.5, 0, 0}, up)
        testing.expect(t, ok)
        sum: f32
        for c in 0 ..< 8 { sum += w[c] }
        testing.expectf(t, abs(sum - 1) < 1e-5, "weights sum %v", sum)
        behind: f32
        for c in 0 ..< 8 { if idx[c] == 1 { behind += w[c] } }
        testing.expectf(t, behind < 0.02, "probe behind the wall: %v", behind)
    }
    {
        idx, w, ok := engine.r3d_probegrid_weights(&g, {1.5, 0, 0}, up)
        testing.expect(t, ok)
        behind: f32
        for c in 0 ..< 8 { if idx[c] == 0 { behind += w[c] } }
        testing.expectf(t, behind < 0.02, "probe behind the wall (other side): %v", behind)
    }
    // without the wall both probes count, and the weights still sum to 1
    {
        empty: [dynamic]engine.R3D_Tri
        pg_box(&empty, {50, 50, 50}, {51, 51, 51}, 0) // far away
        m2 := engine.r3d_tri_mesh_build(empty)
        defer engine.r3d_tri_mesh_destroy(&m2)
        engine.r3d_probegrid_bake(nil, &g, &m2, &env, 1)
        for x in ([?]f32{0.1, 0.5, 1.0, 1.5, 1.9}) {
            _, w, ok := engine.r3d_probegrid_weights(&g, {x, 0, 0.3}, up)
            testing.expect(t, ok)
            sum: f32
            for c in 0 ..< 8 { sum += w[c] }
            testing.expectf(t, abs(sum - 1) < 1e-5, "open weights at %v sum %v", x, sum)
        }
        _, w, _ := engine.r3d_probegrid_weights(&g, {1.0, 0, 0}, up)
        testing.expectf(t, w[0] > 0.2 && w[1] > 0.2, "open middle weights %v", w)
        // an open probe sees the sky: irradiance facing up = amb_up
        e, ok := engine.r3d_probegrid_eval(&g, {1, 0, 0}, up)
        testing.expect(t, ok)
        testing.expectf(t, abs(e.x - 0.3) < 0.01, "open sky irradiance %v", e)
    }
}

@(private="file")
pg_scene :: proc(m: ^engine.R3D_Tri_Mesh) {
    tris: [dynamic]engine.R3D_Tri
    pg_box(&tris, {-6, -1, -6}, {6, 0, 6}, 0)        // floor slab
    pg_box(&tris, {1.2, 0, -3}, {1.5, 3, 3}, 1)      // a red wall
    pg_box(&tris, {-1.5, 2.2, -1.5}, {0.6, 2.4, 1.5}, 0) // a roof over part of it
    m^ = engine.r3d_tri_mesh_build(tris)
}

@(private="file")
pg_close :: proc(a, b: ^engine.R3D_Probe_Grid) -> (worst: f32) {
    pts := [?][3]f32{{0, 0.1, 0}, {-0.8, 0.1, 0.5}, {1.1, 1, 0}, {0.5, 0.1, -0.7}, {-1, 1.5, -1}, {0.9, 0.5, 0.9}}
    nrm := [?][3]f32{{0, 1, 0}, {0, 1, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {1, 0, 0}}
    for p, i in pts {
        ea, _ := engine.r3d_probegrid_eval(a, p, nrm[i])
        eb, _ := engine.r3d_probegrid_eval(b, p, nrm[i])
        for ch in 0 ..< 3 { worst = max(worst, abs(ea[ch] - eb[ch]) / max(eb[ch], 0.05)) }
    }
    return
}

// The incremental path converges to the full bake: bake with one sun, change
// the sun and a light, and a few hundred frames of budgeted, blended updates
// land within 3 % of a full bake under the new lighting. Runs are
// deterministic (threads or not, rotated rays or not).
@(test)
test_probegrid_incremental :: proc(t: ^testing.T) {
    m: engine.R3D_Tri_Mesh
    pg_scene(&m)
    defer engine.r3d_tri_mesh_destroy(&m)
    alb := [][3]f32{{0.5, 0.5, 0.5}, {0.7, 0.2, 0.15}}
    lights_a := []engine.R3D_Bake_Light{{pos = {-1, 1, 0}, color = {2, 1.5, 1}, radius = 4}}
    lights_b := []engine.R3D_Bake_Light{{pos = {0.5, 1, 1}, color = {1, 1.5, 3}, radius = 4}}
    env_a := engine.R3D_Bake_Env{sun_dir = {0.5, -1, 0.3}, sun_color = {2, 2, 2}, amb_up = {0.3, 0.35, 0.4}, amb_down = {0.1, 0.1, 0.1}, albedo = alb, lights = lights_a}
    env_b := env_a
    env_b.sun_dir, env_b.sun_color, env_b.lights = {-0.6, -0.7, 0.1}, {2.5, 1.8, 1.2}, lights_b
    mk :: proc(g: ^engine.R3D_Probe_Grid) { engine.r3d_probegrid_init(g, {-1.5, 0.5, -1.5}, {1.5, 2, 1.5}, 0.75, 64) }

    ref: engine.R3D_Probe_Grid
    mk(&ref)
    defer engine.r3d_probegrid_destroy(&ref)
    engine.r3d_probegrid_bake(nil, &ref, &m, &env_b, 8)

    run :: proc(m: ^engine.R3D_Tri_Mesh, env_a, env_b: ^engine.R3D_Bake_Env, g: ^engine.R3D_Probe_Grid, js: ^engine.Job_System, frames: int, rotate: bool) {
        engine.r3d_probegrid_init(g, {-1.5, 0.5, -1.5}, {1.5, 2, 1.5}, 0.75, 64)
        engine.r3d_probegrid_bake(js, g, m, env_a, 3)
        g.budget, g.hysteresis, g.rotate = 12, 0.7, rotate
        for _ in 0 ..< frames {
            n := engine.r3d_probegrid_update(js, g, m, env_b, {0, 1, 0})
            assert(n <= 12)
        }
    }
    g: engine.R3D_Probe_Grid
    run(&m, &env_a, &env_b, &g, nil, 1, false)
    early := pg_close(&g, &ref)
    engine.r3d_probegrid_destroy(&g)
    testing.expectf(t, early > 0.1, "one frame in is not converged yet (%v)", early)
    run(&m, &env_a, &env_b, &g, nil, 400, false)
    late := pg_close(&g, &ref)
    testing.expectf(t, late < 0.03, "converged within 400 frames: worst relative error %v", late)
    engine.r3d_probegrid_destroy(&g)

    // determinism: serial and threaded, rotated rays
    js: engine.Job_System
    engine.jobs_init(&js, 3)
    defer engine.jobs_destroy(&js)
    a, b: engine.R3D_Probe_Grid
    run(&m, &env_a, &env_b, &a, nil, 60, true)
    run(&m, &env_a, &env_b, &b, &js, 60, true)
    defer engine.r3d_probegrid_destroy(&a)
    defer engine.r3d_probegrid_destroy(&b)
    testing.expect(t, slice.equal(slice.to_bytes(a.probes), slice.to_bytes(b.probes)), "rotated runs differ between serial and threaded")
    testing.expect(t, pg_close(&a, &ref) < 0.1, "rotated rays converge too")
}

// The schedule never exceeds the budget, covers every probe within
// ceil(n / budget) frames, takes dirty probes first and probes near the
// camera next.
@(test)
test_probegrid_schedule :: proc(t: ^testing.T) {
    g: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g, {0, 0, 0}, {3, 1, 3}, 1, 16) // 4 x 2 x 4
    defer engine.r3d_probegrid_destroy(&g)
    n := engine.r3d_probegrid_count(&g)
    testing.expect_value(t, n, 32)
    g.budget = 6
    far := [3]f32{100, 100, 100}
    seen := make([]bool, n, context.temp_allocator)
    list: [dynamic]int
    defer delete(list)
    frames := (n + g.budget - 1) / g.budget
    for _ in 0 ..< frames {
        engine.r3d_probegrid_schedule(&g, far, &list)
        testing.expect(t, len(list) <= g.budget)
        for id in list { seen[id] = true }
    }
    all := true
    for s in seen { all &&= s }
    testing.expectf(t, all, "every probe within %d frames", frames)
    // dirty first
    engine.r3d_probegrid_mark_dirty(&g, {3, 0, 3}, 0.1) // the far corner and its neighbours within a spacing
    engine.r3d_probegrid_schedule(&g, far, &list)
    testing.expect(t, len(list) <= g.budget)
    corner := engine.r3d_probegrid_index(&g, 3, 0, 3)
    testing.expectf(t, slice.contains(list[:g.budget / 2], corner), "dirty corner first: %v", list[:])
    // near the camera: untraced probes around it come before the rotating slice
    g2: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g2, {0, 0, 0}, {7, 1, 7}, 1, 16)
    defer engine.r3d_probegrid_destroy(&g2)
    g2.budget = 8
    g2.cursor = 0
    engine.r3d_probegrid_schedule(&g2, {6, 0, 6}, &list)
    testing.expect_value(t, list[0], engine.r3d_probegrid_index(&g2, 6, 0, 6)) // the nearest first
    testing.expect(t, len(list) == 8)
}

// Tier mapping: cheaper tiers never spend more; the two lowest have no live
// reflections; the look tiers map onto them. A resize keeps the light (no
// drop to the sky while the new lattice converges) and leaks nothing.
@(test)
test_probegrid_tiers :: proc(t: ^testing.T) {
    prev := engine.r3d_probe_settings_for_tier(.Performance)
    for tier in engine.R3D_Quality_Tier.Low ..= engine.R3D_Quality_Tier.Ultra {
        s := engine.r3d_probe_settings_for_tier(tier)
        testing.expectf(t, s.rays >= prev.rays && s.budget >= prev.budget && s.grid_scale <= prev.grid_scale && s.refl_size >= prev.refl_size, "%v spends less than the tier below", tier)
        prev = s
    }
    testing.expect_value(t, engine.r3d_probe_settings_for_tier(.Low).refl_size, 0)
    testing.expect_value(t, engine.r3d_probe_settings_for_tier(.Performance).refl_size, 0)
    testing.expect_value(t, engine.r3d_probe_settings_for_tier(.Ultra).refl_interval, 1)
    testing.expect_value(t, engine.r3d_probe_settings(.Low), engine.r3d_probe_settings_for_tier(.Low))
    testing.expect_value(t, engine.r3d_probe_settings(.High), engine.r3d_probe_settings_for_tier(.High))
    testing.expect_value(t, engine.r3d_probe_settings(.Epic), engine.r3d_probe_settings_for_tier(.Ultra))
    testing.expect_value(t, engine.r3d_probe_settings(.Medium), engine.r3d_probe_settings_for_tier(.Medium))
    // the visibility test (the costly shading) from High up only
    testing.expect(t, !engine.r3d_probe_settings_for_tier(.Medium).visibility && engine.r3d_probe_settings_for_tier(.High).visibility)

    m: engine.R3D_Tri_Mesh
    pg_scene(&m)
    defer engine.r3d_tri_mesh_destroy(&m)
    alb := [][3]f32{{0.5, 0.5, 0.5}, {0.7, 0.2, 0.15}}
    env := engine.R3D_Bake_Env{sun_dir = {0.5, -1, 0.3}, sun_color = {2, 2, 2}, amb_up = {0.3, 0.35, 0.4}, amb_down = {0.1, 0.1, 0.1}, albedo = alb}
    g: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g, {-1.5, 0.5, -1.5}, {1.5, 2, 1.5}, 0.5, 48)
    defer engine.r3d_probegrid_destroy(&g)
    engine.r3d_probegrid_bake(nil, &g, &m, &env, 2)
    before, _ := engine.r3d_probegrid_eval(&g, {0, 0.6, 0}, {0, 1, 0})
    n0 := engine.r3d_probegrid_count(&g)
    engine.r3d_probegrid_apply_settings(&g, engine.r3d_probe_settings_for_tier(.Low), 0.5)
    testing.expect(t, engine.r3d_probegrid_count(&g) < n0)
    testing.expect_value(t, g.budget, engine.r3d_probe_settings_for_tier(.Low).budget)
    for s in g.state { testing.expect(t, s & engine.R3D_PROBE_HAS_DATA != 0 && s & engine.R3D_PROBE_TRACED == 0) }
    after, ok := engine.r3d_probegrid_eval(&g, {0, 0.6, 0}, {0, 1, 0})
    testing.expect(t, ok)
    testing.expectf(t, abs(after.x - before.x) < 0.35 * before.x, "light kept over a resize: %v -> %v", before, after)
    engine.r3d_probegrid_apply_settings(&g, engine.r3d_probe_settings_for_tier(.Ultra), 0.5)
    testing.expect_value(t, engine.r3d_probegrid_count(&g), n0)
}

// A camera-following grid shifts its probes with the snapped origin.
@(test)
test_probegrid_follow :: proc(t: ^testing.T) {
    g: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g, {0, 0, 0}, {4, 1, 4}, 1, 8)
    defer engine.r3d_probegrid_destroy(&g)
    for id in 0 ..< engine.r3d_probegrid_count(&g) {
        g.probes[id].sh[0][0] = f32(id)
        g.state[id] = engine.R3D_PROBE_HAS_DATA
    }
    testing.expect(t, !engine.r3d_probegrid_follow(&g, {2, 0, 2})) // already centred
    testing.expect(t, engine.r3d_probegrid_follow(&g, {3, 0, 2}))  // one cell along +x
    testing.expect_value(t, g.origin, [3]f32{1, 0, 0})
    // the probe now at cell (0, 0, 0) was cell (1, 0, 0); the new column has no data
    testing.expect_value(t, g.probes[0].sh[0][0], f32(1))
    last := engine.r3d_probegrid_index(&g, 4, 0, 0)
    testing.expect_value(t, g.state[last], u8(0))
}


// The GPU layouts: six texels a probe with the no-data flag in t0.x; the
// filtered slabs (red, green, blue along z) with probes inside geometry
// filled from their neighbours.
@(test)
test_probegrid_pack :: proc(t: ^testing.T) {
    g: engine.R3D_Probe_Grid
    engine.r3d_probegrid_init(&g, {0, 0, 0}, {2, 0, 1}, 1, 8) // 3 x 1 x 2
    defer engine.r3d_probegrid_destroy(&g)
    for id in 0 ..< engine.r3d_probegrid_count(&g) {
        g.state[id] = engine.R3D_PROBE_HAS_DATA
        for ch in 0 ..< 3 { g.probes[id].sh[ch] = {f32(ch + 1), 0, f32(id), 0} }
        g.probes[id].vis[0] = {1, 2}
    }
    inside := engine.r3d_probegrid_index(&g, 1, 0, 1)
    g.state[inside] |= engine.R3D_PROBE_INSIDE
    data, w, h := engine.r3d_probegrid_pack(&g, context.temp_allocator)
    testing.expect_value(t, w, 18)
    testing.expect_value(t, h, 2)
    // probe (2, 0, 0): row 0, texels 12 ..< 18
    testing.expect_value(t, data[(0 * w + 2 * 6 + 1) * 4 + 0], f32(2)) // green L0
    testing.expect_value(t, data[(0 * w + 2 * 6 + 3) * 4 + 1], f32(2)) // +x lobe mean squared
    testing.expect_value(t, data[(1 * w + 1 * 6) * 4], f32(-1))       // the probe inside geometry
    f := engine.r3d_probegrid_pack_filtered(&g, context.temp_allocator)
    testing.expect_value(t, len(f), 6 * 3 * 4)
    // blue slab (z = 2 res.z + k), probe (1, 0, 1): the mean of the L1 y of its five neighbours (ids 0, 1, 2, 3, 5)
    o := (((2 * 2 + 1) * 1 + 0) * 3 + 1) * 4
    testing.expect_value(t, f[o + 0], f32(3))
    testing.expectf(t, abs(f[o + 2] - (0 + 1 + 2 + 3 + 5) / 5.0) < 1e-5, "filled from neighbours: %v", f[o + 2])
}
