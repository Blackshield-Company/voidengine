package scale_lab

// CPU measurements (no window): ECS archetypes, the crowd grid, instancing
// build. Every number is a mean over repeated runs on this machine.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:time"
import ve "voidengine:core"

Pos :: struct { x, y, z: f32 }
Vel :: struct { x, y, z: f32 }
Health :: struct { hp, max: i32 }
Team :: struct { id: u8 }
Selected :: struct {}

integrate_chunk :: proc(user: rawptr, w: ^ve.Ecs_World, c: ve.Ecs_Chunk) {
    ps := ve.ecs_chunk_column(w, c, Pos)
    vs := ve.ecs_chunk_column(w, c, Vel)
    for i in 0 ..< len(ps) {
        for _ in 0 ..< 4 { // a few steps of work per entity, like a movement system with damping
            vs[i].x *= 0.999; vs[i].z *= 0.999
            vs[i].y -= 0.01
            ps[i].x += vs[i].x * 0.016; ps[i].y += vs[i].y * 0.016; ps[i].z += vs[i].z * 0.016
            if ps[i].y < 0 { ps[i].y = 0; vs[i].y = -vs[i].y * 0.5 }
        }
    }
}

ecs_build :: proc(w: ^ve.Ecs_World, n: int, tables: bool) {
    if tables { ve.ecs_init_tables(w) } else { ve.ecs_init(w) }
    for i in 0 ..< n {
        e := ve.ecs_create(w)
        ve.ecs_add(w, e, Pos{f32(i % 100), 1, f32(i / 100)})
        ve.ecs_add(w, e, Vel{1, f32(i % 7), -1})
        if i % 3 == 0 { ve.ecs_add(w, e, Health{100, 100}) }
        if i % 2 == 0 { ve.ecs_add(w, e, Team{u8(i % 4)}) }
    }
}

ecs_hash :: proc(w: ^ve.Ecs_World) -> u64 {
    h := u64(1469598103934665603)
    archs: [dynamic]^ve.Ecs_Archetype
    defer delete(archs)
    ve.ecs_arch_query(w, &archs, {Pos})
    for a in archs {
        for p in ve.ecs_column(w, a, Pos) { h = (h ~ u64(transmute(u32)p.x) ~ u64(transmute(u32)p.y) << 32) * 1099511628211 }
    }
    return h
}

cpu_bench :: proc(seed: u64) -> bool {
    ok := true
    js: ve.Job_System
    ve.jobs_init(&js)
    defer ve.jobs_destroy(&js)
    fmt.printfln("SCALE machine cores=%d workers=%d build=%s", os.get_processor_core_count(), js.workers, ODIN_DEBUG ? "debug" : "release")
    // ---- ECS
    for n in ([]int{1_000, 10_000, 50_000, 100_000}) {
        a, b, sp: ve.Ecs_World
        ecs_build(&a, n, true)
        ecs_build(&b, n, true)
        ecs_build(&sp, n, false)
        RUNS :: 20
        t0 := time.tick_now()
        chunks := 0
        for _ in 0 ..< RUNS { chunks = ve.ecs_parallel_chunks(&a, nil, {Pos, Vel}, nil, 4096, nil, integrate_chunk) }
        serial := time.duration_milliseconds(time.tick_since(t0)) / RUNS
        t0 = time.tick_now()
        for _ in 0 ..< RUNS { ve.ecs_parallel_chunks(&b, &js, {Pos, Vel}, nil, 4096, nil, integrate_chunk) }
        par := time.duration_milliseconds(time.tick_since(t0)) / RUNS
        same := ecs_hash(&a) == ecs_hash(&b)
        if !same { ok = false }
        // the sparse-set pools, same work through ecs_each2
        t0 = time.tick_now()
        for _ in 0 ..< RUNS {
            ve.ecs_each2(&sp, Pos, Vel, nil, proc(_: rawptr, _: ve.Ecs_Entity, p: ^Pos, v: ^Vel) {
                for _ in 0 ..< 4 {
                    v.x *= 0.999; v.z *= 0.999
                    v.y -= 0.01
                    p.x += v.x * 0.016; p.y += v.y * 0.016; p.z += v.z * 0.016
                    if p.y < 0 { p.y = 0; v.y = -v.y * 0.5 }
                }
            })
        }
        sparse := time.duration_milliseconds(time.tick_since(t0)) / RUNS
        // archetype moves: add then remove a tag on every entity
        ents: [dynamic]ve.Ecs_Entity
        ve.ecs_query(&a, &ents, {Pos})
        t0 = time.tick_now()
        for e in ents { ve.ecs_add(&a, e, Selected{}) }
        for e in ents { ve.ecs_remove(&a, e, Selected) }
        move_ns := f64(time.duration_nanoseconds(time.tick_since(t0))) / f64(2 * len(ents))
        // the same through a command buffer flushed at a sync point
        cmd: ve.Ecs_Commands
        for e in ents { ve.ecs_defer_add(&cmd, e, Health{1, 1}) }
        t0 = time.tick_now()
        ve.ecs_flush(&a, &cmd)
        flush_ns := f64(time.duration_nanoseconds(time.tick_since(t0))) / f64(len(ents))
        ve.ecs_commands_destroy(&cmd)
        fmt.printfln("SCALE ecs entities=%d archetypes=%d chunks=%d update_serial_ms=%.3f update_parallel_ms=%.3f sparse_each2_ms=%.3f add_remove_ns=%.0f cmd_flush_ns=%.0f parallel_equals_serial=%v",
            n, ve.ecs_arch_live(&a), chunks, serial, par, sparse, move_ns, flush_ns, same)
        delete(ents)
        ve.ecs_destroy(&a); ve.ecs_destroy(&b); ve.ecs_destroy(&sp)
    }
    // ---- crowd: two armies marching to a battle line
    for n in ([]int{100, 500, 1000, 2000, 5000}) {
        steps := n >= 2000 ? 10 : 30
        ms: [3]f64
        checks: [3]int
        for mode in 0 ..< 3 { // grid serial, grid parallel, brute force
            if mode == 2 && n > 2000 { ms[2] = -1; continue }
            a: Army
            army_make(&a, n, seed, mode < 2)
            if mode == 1 { a.crowd.jobs = &js }
            if mode == 2 { a.crowd.no_grid = true }
            for _ in 0 ..< 10 { ve.crowd_step(&a.crowd, 1.0 / 20) }
            t0 := time.tick_now()
            for _ in 0 ..< steps { ve.crowd_step(&a.crowd, 1.0 / 20) }
            ms[mode] = time.duration_milliseconds(time.tick_since(t0)) / f64(steps)
            checks[mode] = a.crowd.pair_checks
            army_destroy(&a)
        }
        brute := ms[2] >= 0 ? fmt.tprintf("%.3f", ms[2]) : "skipped"
        fmt.printfln("SCALE crowd agents=%d grid_ms=%.3f grid_parallel_ms=%.3f brute_ms=%s grid_pair_checks=%d brute_pair_checks=%d",
            n, ms[0], ms[1], brute, checks[0], n * n)
    }
    // ---- grid query against brute force (a check, not only a timing)
    {
        rng := ve.rng_make(seed)
        pts := make([][2]f32, 20000)
        defer delete(pts)
        for &p in pts { p = {ve.rng_range_f(&rng, -200, 200), ve.rng_range_f(&rng, -200, 200)} }
        g: ve.Spatial_Grid
        defer ve.spatial_grid_destroy(&g)
        t0 := time.tick_now()
        ve.spatial_grid_build(&g, pts, 4)
        build_ms := time.duration_milliseconds(time.tick_since(t0))
        x, y: [dynamic]i32
        defer { delete(x); delete(y) }
        bad := 0
        t0 = time.tick_now()
        for q in 0 ..< 2000 { ve.spatial_grid_query(&g, pts, pts[q], 6, &x, q) }
        grid_ms := time.duration_milliseconds(time.tick_since(t0))
        t0 = time.tick_now()
        for q in 0 ..< 2000 { ve.spatial_query_brute(pts, pts[q], 6, &y, q) }
        brute_ms := time.duration_milliseconds(time.tick_since(t0))
        for q in 0 ..< 200 {
            ve.spatial_grid_query(&g, pts, pts[q], 6, &x, q)
            ve.spatial_query_brute(pts, pts[q], 6, &y, q)
            if len(x) != len(y) { bad += 1; continue }
            for i in 0 ..< len(x) { if x[i] != y[i] { bad += 1; break } }
        }
        if bad > 0 { ok = false }
        fmt.printfln("SCALE grid points=20000 build_ms=%.3f queries=2000 grid_ms=%.3f brute_ms=%.3f equal=%v", build_ms, grid_ms, brute_ms, bad == 0)
    }
    // ---- instancing build (CPU): cull, LOD, pose rows, batches
    {
        m: ve.R3D_Model
        ve.r3d_mannequin_build(&m)
        defer ve.r3d_model_destroy(&m)
        bake: ve.R3D_Anim_Bake
        ve.r3d_anim_bake(&bake, &m, 30)
        defer ve.r3d_anim_bake_destroy(&bake)
        for n in ([]int{1000, 10_000, 50_000, 100_000}) {
            s: ve.Inst_Set
            ve.inst_set_init(&s)
            k := ve.inst_kind_from_model(&s, "unit", &m, &bake)
            side := int(math.sqrt(f32(n)))
            for i in 0 ..< n {
                xf := linalg.matrix4_translate_f32({f32(i % side) * 1.2 - f32(side) * 0.6, 0, -f32(i / side) * 1.2})
                ve.inst_set_add(&s, k, xf, {1, 1, 1, 1}, i % 4, f32(i) * 0.01)
            }
            cam := ve.R3D_Camera{position = {0, 30, 20}, pitch = -0.7, fov_y = 0.9, near_z = 0.3, far_z = 1000}
            vp := ve.r3d_camera_view_proj(&cam, 16.0 / 9, false)
            fr := ve.r3d_frustum_from_matrix(vp)
            RUNS :: 10
            ser, par: f64
            for _ in 0 ..< RUNS { ve.inst_set_build(&s, cam.position, &fr, nil); ser += f64(s.stats.build_ms) }
            for _ in 0 ..< RUNS { ve.inst_set_build(&s, cam.position, &fr, &js); par += f64(s.stats.build_ms) }
            fmt.printfln("SCALE inst_build items=%d serial_ms=%.3f parallel_ms=%.3f %s", n, ser / RUNS, par / RUNS, ve.inst_stats_line(s.stats))
            ve.inst_set_destroy(&s)
        }
    }
    return ok
}
