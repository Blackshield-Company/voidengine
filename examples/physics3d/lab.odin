package physics3d

// The rigid-body lab (genre Phase 4): four small scenes that show and check
// what the gate yard level builds on.
//   hulls    a stack of hex slabs, a pile of seeded rocks (convex hulls) and
//            compound bodies (hammers, a dumbbell) dropped on the floor
//   joints   a motor-driven door with limits, a seesaw a crate drops on, a
//            spinning paddle on a motor, a piston on a slider, a chain of balls
//            on ball joints with cones
//   trigger  a zone the stones and a crate roll through: enter / stay / exit
//   ccd      a 1 cm wall and two 5 cm balls at 200 m/s: the swept one stops,
//            the plain one passes through (its trail goes on past the wall)
// `--lab-check` runs each twice and checks the result; the shots use
// `--lab NAME --at SECONDS`.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:time"
import ve "voidengine:core"

LAB_NAMES :: [4]string{"hulls", "joints", "trigger", "ccd"}
CCD_SPEED :: f32(200)
CCD_WALL_X :: f32(5)

Lab_Info :: struct {
    stack:       [6]int,
    door, seesaw, paddle, piston: int, // joints
    ccd_ball, plain_ball: int,
    enters, exits, stays: int,
    log:         [dynamic]string, // the trigger scene's recent events
    settle_s:    f32,             // hulls: the stack's first all-asleep time
    step_ms:     f64,             // mean step cost
    steps:       int,
}

lab_info: Lab_Info

lab_init :: proc(s: ^Scene, name: string) {
    scene_destroy(s)
    s.lab = name
    ve.r3d_bodies_init(&s.bodies)
    delete(lab_info.log)
    lab_info = {}
    rng := ve.rng_make(7)
    switch name {
    case "hulls":
        hex: [12][3]f32
        for i in 0 ..< 6 {
            a := f32(i) * math.PI / 3
            hex[i] = {math.cos(a) * 0.45, -0.12, math.sin(a) * 0.45}
            hex[i + 6] = {math.cos(a) * 0.45, 0.12, math.sin(a) * 0.45}
        }
        hx, _ := ve.r3d_hull_add(&s.bodies, hex[:])
        for i in 0 ..< 6 {
            lab_info.stack[i] = scene_add(s, .Rock, ve.r3d_body_add_hull(&s.bodies, hx, {-1.6, 0.12 + f32(i) * 0.242, 0}, 6))
        }
        for i in 0 ..< 7 {
            pts := rock_points(&rng, {0.3, 0.22, 0.26} * ve.rng_range_f(&rng, 0.7, 1.2))
            h, _ := ve.r3d_hull_add(&s.bodies, pts[:])
            p := [3]f32{1.2 + ve.rng_range_f(&rng, -0.5, 0.5), 0.6 + f32(i) * 0.55, 0.2 + ve.rng_range_f(&rng, -0.5, 0.5)}
            tilt := ve.r3d_quat_axis_angle(linalg.normalize([3]f32{ve.rng_range_f(&rng, -1, 1), 0.3, ve.rng_range_f(&rng, -1, 1)}), ve.rng_range_f(&rng, 0, 2))
            scene_add(s, .Rock, ve.r3d_body_add_hull(&s.bodies, h, p, 6, rot = tilt))
        }
        hammer := []ve.R3D_Compound_Part{
            {shape = .Box, half = {0.04, 0.4, 0.04}, mass = 1},
            {shape = .Box, pos = {0, 0.45, 0}, half = {0.2, 0.08, 0.08}, mass = 3},
        }
        scene_add(s, .Statue, ve.r3d_body_add_compound(&s.bodies, hammer, {0, 1.2, 1.6}, ve.r3d_quat_axis_angle({0, 0, 1}, 1.3)))
        scene_add(s, .Statue, ve.r3d_body_add_compound(&s.bodies, hammer, {0.4, 2.0, -1.5}, ve.r3d_quat_axis_angle({1, 0, 0}, 1.0)))
        bell := []ve.R3D_Compound_Part{
            {shape = .Capsule, half = {0, 0.3, 0}, radius = 0.05, mass = 1, rot = ve.r3d_quat_axis_angle({0, 0, 1}, math.PI / 2)},
            {shape = .Sphere, pos = {-0.4, 0, 0}, radius = 0.15, mass = 3},
            {shape = .Sphere, pos = {0.4, 0, 0}, radius = 0.15, mass = 3},
        }
        scene_add(s, .Statue, ve.r3d_body_add_compound(&s.bodies, bell, {-0.2, 0.9, -1.4}))
        floor_world(s, 30)
    case "joints":
        // the door: a panel on a vertical hinge at its post, a motor opens it to its limit
        append(&s.boxes, Box{{-3.1, 0, -0.1}, {-2.9, 2.2, 0.1}})
        d := scene_add(s, .Door, ve.r3d_body_add_box(&s.bodies, {-3.0, 1.05, 0.6}, {0.04, 1.0, 0.48}, 12))
        lab_info.door = ve.r3d_body_joint_hinge(&s.bodies, d, -1, {-3.0, 1.05, 0.1}, {0, 1, 0}, 0, 1.6)
        ve.r3d_body_joint_motor(&s.bodies, lab_info.door, 0.8, 60)
        // the seesaw: a crate drops on its raised end
        append(&s.boxes, Box{{-0.15, 0, -0.3}, {0.15, 0.4, 0.3}})
        pl := scene_add(s, .Plank, ve.r3d_body_add_box(&s.bodies, {0, 0.46, 0}, {1.3, 0.05, 0.28}, 6))
        lab_info.seesaw = ve.r3d_body_joint_hinge(&s.bodies, pl, -1, {0, 0.43, 0}, {0, 0, 1}, -0.3, 0.3)
        scene_add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {1.0, 1.8, 0}, {0.22, 0.22, 0.22}, 12))
        scene_add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {-1.05, 0.8, 0}, {0.18, 0.18, 0.18}, 2))
        // a paddle spinning on a motor about x
        append(&s.boxes, Box{{2.5, 0, -0.1}, {2.7, 1.3, 0.1}})
        pd := scene_add(s, .Wheel, ve.r3d_body_add_compound(&s.bodies, []ve.R3D_Compound_Part{
            {shape = .Box, half = {0.04, 0.6, 0.08}, mass = 2}, {shape = .Box, half = {0.04, 0.08, 0.6}, mass = 2}}, {2.85, 1.3, 0}))
        lab_info.paddle = ve.r3d_body_joint_hinge(&s.bodies, pd, -1, {2.85, 1.3, 0}, {1, 0, 0})
        ve.r3d_body_joint_motor(&s.bodies, lab_info.paddle, 2.5, 40)
        // a piston on a slider: driven out to its upper limit
        ps := scene_add(s, .Wheel, ve.r3d_body_add_box(&s.bodies, {4.6, 0.3, 0}, {0.25, 0.25, 0.25}, 8))
        append(&s.boxes, Box{{4.2, 0, -0.45}, {5.0, 0.05, 0.45}})
        lab_info.piston = ve.r3d_body_joint_slider(&s.bodies, ps, -1, {4.6, 0.3, 0}, {0, 1, 0}, 0, 1.2)
        ve.r3d_body_joint_motor(&s.bodies, lab_info.piston, 0.6, 400)
        // a chain of balls on ball joints with 35 degree cones, hanging from a pin
        pin := [3]f32{-5.5, 2.6, 0}
        scene_add(s, .Pin, ve.r3d_body_add(&s.bodies, pin, 0.06, 0))
        prev := -1
        for i in 0 ..< 6 {
            p := pin + {0.28 * f32(i + 1), 0, 0}
            b := scene_add(s, .Stone, ve.r3d_body_add(&s.bodies, p, 0.1, 1))
            at := p - {0.14, 0, 0}
            if prev < 0 { ve.r3d_body_joint_ball(&s.bodies, b, -1, at, {1, 0, 0}) } else { ve.r3d_body_joint_ball(&s.bodies, b, prev, at, {1, 0, 0}, 0.6) }
            prev = b
        }
        floor_world(s, 30)
    case "trigger":
        ve.r3d_trigger_add_box(&s.bodies, {0, 0.6, 0}, {1.2, 0.6, 1.2})
        for i in 0 ..< 3 {
            b := scene_add(s, .Stone, ve.r3d_body_add(&s.bodies, {-4 - f32(i) * 1.3, 0.2, -0.6 + f32(i) * 0.6}, 0.2, 2, vel = {3.2 + f32(i) * 0.6, 0, 0}))
            s.bodies.bodies[b].friction = 0.1
        }
        c := scene_add(s, .Crate, ve.r3d_body_add_box(&s.bodies, {-3, 0.25, 1.9}, {0.25, 0.25, 0.25}, 6, vel = {3, 0, -1.8}))
        s.bodies.bodies[c].friction = 0.1
        floor_world(s, 30)
    case "ccd":
        tris: [dynamic]ve.R3D_Tri
        floor_tris(&tris, 30)
        append(&s.boxes, Box{{CCD_WALL_X - 0.005, 0, -1.5}, {CCD_WALL_X + 0.005, 3, 1.5}})
        for b in s.boxes { slab_tris(&tris, b) }
        ve.r3d_world_add_mesh(&s.world, tris)
        lab_info.ccd_ball = scene_add(s, .Ball, ve.r3d_body_add(&s.bodies, {-9.6, 1.6, -0.4}, 0.05, 0.05))
        lab_info.plain_ball = scene_add(s, .Stone, ve.r3d_body_add(&s.bodies, {-9.6, 1.6, 0.4}, 0.05, 0.05))
        for i in ([2]int{lab_info.ccd_ball, lab_info.plain_ball}) {
            b := &s.bodies.bodies[i]
            b.vel = {CCD_SPEED, 0, 0}
            b.restitution = 0
        }
        s.bodies.bodies[lab_info.ccd_ball].ccd = true
    }
}

floor_world :: proc(s: ^Scene, half: f32) {
    tris: [dynamic]ve.R3D_Tri
    floor_tris(&tris, half)
    for b in s.boxes { box_tris(&tris, b) }
    ve.r3d_world_add_mesh(&s.world, tris)
}

// A closed slab (all six faces: a wall hit from either side).
slab_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, b: Box) {
    l, h := b.lo, b.hi
    c := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, h.y, l.z}, {l.x, h.y, l.z}, {l.x, l.y, h.z}, {h.x, l.y, h.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [6][4]int{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 4, 7, 3}, {1, 2, 6, 5}, {3, 7, 6, 2}, {0, 1, 5, 4}}
    for q in faces { append(tris, ve.r3d_tri_make(c[q[0]], c[q[1]], c[q[2]], 1), ve.r3d_tri_make(c[q[0]], c[q[2]], c[q[3]], 1)) }
}

lab_step :: proc(s: ^Scene) {
    t0 := time.tick_now()
    ve.r3d_bodies_step(&s.bodies, &s.world, STEP)
    lab_info.step_ms += time.duration_milliseconds(time.tick_since(t0))
    lab_info.steps += 1
    s.time += STEP
    switch s.lab {
    case "hulls":
        if lab_info.settle_s == 0 {
            all := true
            for i in lab_info.stack { if !s.bodies.bodies[i].sleeping { all = false } }
            if all { lab_info.settle_s = s.time }
        }
    case "trigger":
        for e in s.bodies.trigger_events {
            switch e.kind {
            case .Enter: lab_info.enters += 1
            case .Exit: lab_info.exits += 1
            case .Stay: lab_info.stays += 1
            }
            if e.kind != .Stay {
                append(&lab_info.log, fmt.aprintf("%.2f s  %s  body %d", s.time, e.kind == .Enter ? "enter" : "exit", e.body))
            }
        }
    case "ccd":
        for i in ([2]int{lab_info.ccd_ball, lab_info.plain_ball}) {
            p := s.bodies.bodies[i].pos
            append(&s.trail, [4]f32{p.x, p.y, p.z, i == lab_info.ccd_ball ? 1 : 0})
        }
    }
}

Lab_Result :: struct { ok: bool, line: string, hash: u64 }

lab_run :: proc(name: string, secs: f32) -> (r: Lab_Result) {
    s: Scene
    s.pit, s.seesaw, s.gate = -1, -1, -1
    lab_init(&s, name)
    defer scene_destroy(&s)
    for s.time < secs { lab_step(&s) }
    r.hash = scene_hash(&s)
    bw := &s.bodies
    ms := lab_info.step_ms / f64(max(lab_info.steps, 1))
    switch name {
    case "hulls":
        top := bw.bodies[lab_info.stack[5]].pos
        drift := linalg.length(top.xz - {-1.6, 0})
        sunk := 0
        for &b in bw.bodies { if b.pos.y < 0.02 { sunk += 1 } }
        r.ok = lab_info.settle_s > 0 && lab_info.settle_s < 5 && drift < 0.025 && sunk == 0
        r.line = fmt.tprintf("hulls: stack asleep at %.2f s, top drift %.1f mm, sunk %d, %.3f ms/step", lab_info.settle_s, drift * 1000, sunk, ms)
    case "joints":
        door := ve.r3d_body_joint_angle(bw, lab_info.door)
        see := ve.r3d_body_joint_angle(bw, lab_info.seesaw)
        off := ve.r3d_body_joint_offset(bw, lab_info.piston)
        spin := 0
        pd := &bw.bodies[s.bodies.body_joints[lab_info.paddle].a]
        if abs(pd.ang_vel.x - 2.5) < 0.1 { spin = 1 }
        r.ok = abs(door - 1.6) < 0.06 && abs(abs(see) - 0.3) < 0.06 && abs(off - 1.2) < 0.03 && spin == 1
        r.line = fmt.tprintf("joints: door %.2f rad (limit 1.60), seesaw %.2f rad (limit 0.30), piston %.2f m (limit 1.20), paddle %.2f rad/s (motor 2.50), %.3f ms/step",
            door, see, off, pd.ang_vel.x, ms)
    case "trigger":
        r.ok = lab_info.enters == 4 && lab_info.exits >= 3
        r.line = fmt.tprintf("trigger: enter %d, stay %d, exit %d, %.3f ms/step", lab_info.enters, lab_info.stays, lab_info.exits, ms)
    case "ccd":
        cx := bw.bodies[lab_info.ccd_ball].pos.x
        px := bw.bodies[lab_info.plain_ball].pos.x
        r.ok = cx < CCD_WALL_X && px > CCD_WALL_X
        r.line = fmt.tprintf("ccd: at %.0f m/s the swept ball stopped at x %.2f (wall %.2f), the plain one reached x %.1f, %.3f ms/step", CCD_SPEED, cx, CCD_WALL_X, px, ms)
    }
    return
}

// Every lab scene twice: the checks hold and the reruns match.
lab_check :: proc() -> (ok: bool, line: string) {
    ok = true
    parts := make([dynamic]string, context.temp_allocator)
    for name in LAB_NAMES {
        a := lab_run(name, 6)
        b := lab_run(name, 6)
        if !a.ok || a.hash != b.hash { ok = false }
        append(&parts, fmt.tprintf("%s%s", a.line, a.hash == b.hash ? "" : " RERUN DIFFERS"))
    }
    delete(lab_info.log)
    lab_info = {}
    line = fmt.tprintf("%s; %s; %s; %s", parts[0], parts[1], parts[2], parts[3])
    return
}
