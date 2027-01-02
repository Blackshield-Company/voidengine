package templar3d

// Knight ragdoll (src/core/ragdoll3d_character.odin): hit reactions on the
// limbs, a stumble the knight catches, death from the animated pose, and a
// get-up when the knight carries a get-up clip.
//
//   --ragdoll        scripted: the loop walk with two arm hits (3.0 s, 4.5 s), a
//                    shove at 6.5 s the knight catches, death mid-run at 9.5 s;
//                    with --shots: RAGDOLL_SHOTS; prints a RAGDOLL line and
//                    exits 1 when a socket parts, a body sinks or it never settles
//   --frames DIR     save every frame from --from S to --to S as PPM (clips)
// Keys (interactive): H = hit left arm, J = hit right forearm, G = shove,
// K = kill, U = get up, R = back on the loop.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import ve "../../src/core"

rag_debug := false

Knight_Rag :: struct {
    bodies:    ve.R3D_Body_World,
    ground:    ve.R3D_Collision_World,
    c:         ve.R3D_Char_Ragdoll,
    anim:      [dynamic]ve.R3D_Trs,
    on:        bool, // --ragdoll script
    dead:      bool,
    frozen:    bool, // the animation clock stops while the body is down
    blade, scabbard: int,
    clip_death, clip_getup_back, clip_getup_front: int,
    events:    int,
    // checks
    worst_socket, lowest: f32,
    settle_s:  f32,
    died_at:   f32,
    focus:     [3]f32, // eased camera target after a death
    have_focus: bool,
    reacts:    int,
    stumbled_up: bool,
}

RAG_SHOTS := [?]Shot{
    {t = 3.13, name = "rag-01-hit-left-arm", yaw = 250, pitch = 10, dist = 3.6},
    {t = 4.62, name = "rag-02-hit-right-forearm", yaw = 150, pitch = 10, dist = 3.6},
    {t = 6.75, name = "rag-03-shove-caught", yaw = 100, pitch = 10, dist = 4.2},
    {t = 9.72, name = "rag-04-death-fall", yaw = 120, pitch = 12, dist = 4.6},
    {t = 10.2, name = "rag-05-death-impact", yaw = 120, pitch = 16, dist = 4.6},
    {t = 12.5, name = "rag-06-lying", yaw = 160, pitch = 32, dist = 3.6},
}

knight_rag_init :: proc(g: ^Game) {
    k := &g.rag
    ve.r3d_bodies_init(&k.bodies)
    tris: [dynamic]ve.R3D_Tri
    append(&tris, ve.r3d_tri_make({-80, 0, -80}, {-80, 0, 80}, {80, 0, 80}, 0xffffffff),
        ve.r3d_tri_make({-80, 0, -80}, {80, 0, 80}, {80, 0, -80}, 0xffffffff))
    ve.r3d_world_add_mesh(&k.ground, tris)
    defs: [dynamic]ve.R3D_Ragdoll_Bone_Def
    defer delete(defs)
    ok, missing := ve.r3d_ragdoll_biped_defs(&g.knight.skeleton, &defs, 1.67 * g.knight_scale, {kg = 25, standoff_m = 0.03})
    if !ok { fmt.eprintln("templar3d: no ragdoll, missing joint", missing); return }
    // the sword in its scabbard swings on the hip hanger as its own body (the blade rides in it)
    gear := [1]ve.R3D_Ragdoll_Named_Bone{{node = "sword", parent = "Hips", radius = 0.035, mass = 2.5, cone_deg = 70, twist_deg = 40, nub = 0.85 * g.knight_scale}}
    ve.r3d_ragdoll_defs_from_names(&g.knight.skeleton, gear[:], &defs)
    ve.r3d_char_ragdoll_init(&k.c, &k.bodies, &g.knight, defs[:], 7, g.knight_scale)
    resize(&k.anim, len(g.knight.skeleton.parents))
    k.blade = ve.r3d_skeleton_find(&g.knight.skeleton, "Blade")
    k.scabbard = ve.r3d_skeleton_find(&g.knight.skeleton, "sword")
    k.clip_death = ve.r3d_anim_find_clip(g.knight.clips[:], "Death")
    k.clip_getup_back = ve.r3d_anim_find_clip(g.knight.clips[:], "GetUp_Back")
    k.clip_getup_front = ve.r3d_anim_find_clip(g.knight.clips[:], "GetUp_Front")
    k.lowest = 99
    rag_debug = len(os.get_env("TEMPLAR3D_RAGDEBUG", context.temp_allocator)) > 0
}

knight_rag_destroy :: proc(g: ^Game) {
    k := &g.rag
    ve.r3d_char_ragdoll_destroy(&k.c)
    ve.r3d_bodies_destroy(&k.bodies)
    ve.r3d_world_destroy(&k.ground)
    delete(k.anim)
}

knight_forward :: proc(g: ^Game) -> [3]f32 { return {math.sin(g.heading), 0, math.cos(g.heading)} }
knight_left :: proc(g: ^Game) -> [3]f32 { return {math.cos(g.heading), 0, -math.sin(g.heading)} } // +X of a +Z facing glTF character

knight_bone :: proc(g: ^Game, name: string) -> int { return ve.r3d_char_ragdoll_bone(&g.rag.c, &g.knight, name) }

knight_hit :: proc(g: ^Game, bone: string, push: [3]f32) {
    ve.r3d_char_ragdoll_hit(&g.rag.c, knight_bone(g, bone), push, 1.0 / 60)
    g.rag.reacts += 1
}

knight_kill :: proc(g: ^Game, push: [3]f32, bone: string) {
    k := &g.rag
    if k.dead { return }
    // a sheathed sword is keyed under the hand: keep it on the scabbard while the body falls
    if k.blade >= 0 && k.scabbard >= 0 {
        bp := k.c.world[k.blade]; sp := k.c.world[k.scabbard]
        if linalg.length([3]f32{bp[0, 3] - sp[0, 3], bp[1, 3] - sp[1, 3], bp[2, 3] - sp[2, 3]}) < 0.05 {
            ve.r3d_ragdoll_follow(&k.c.rag, k.blade, k.scabbard)
        }
    }
    ve.r3d_char_ragdoll_kill(&k.c, push, knight_bone(g, bone), 1.0 / 60, 0.1)
    k.dead, k.frozen, k.died_at, k.settle_s = true, true, g.sim_t, -1
}

knight_get_up :: proc(g: ^Game) {
    k := &g.rag
    if !k.dead { return }
    _, face_up, _ := ve.r3d_char_ragdoll_lying(&k.c)
    clip := face_up ? k.clip_getup_back : k.clip_getup_front
    if clip < 0 { clip = k.clip_getup_back >= 0 ? k.clip_getup_back : k.clip_getup_front }
    if clip < 0 { fmt.println("templar3d: no get-up clip in this knight; stays down"); return }
    // stand the clip where its first (lying) frame covers the body: hips on hips, hips->head along the body
    hips := ve.r3d_skeleton_find(&g.knight.skeleton, "Hips")
    head := ve.r3d_skeleton_find(&g.knight.skeleton, "Head")
    g.pos, g.heading = ve.r3d_char_ragdoll_get_up_place(&k.c, &g.knight, &g.knight.clips[clip], g.knight_scale, 0, hips, head)
    g.player.sync_phase = false // start the get-up at its first frame
    ve.r3d_anim_play(&g.player, g.knight.clips[:], clip, 0, loop = false)
    ve.r3d_char_ragdoll_get_up(&k.c, &g.knight, knight_matrix(g), 0.45)
    k.dead, k.frozen = false, false
    g.override = 1 // idle where it stands once up
}

// End of a get-up clip that moved off its root: move the root under the hips,
// face where the hips face and blend from the drawn pose into what plays next.
knight_reroot :: proc(g: ^Game) {
    k := &g.rag
    hips := ve.r3d_skeleton_find(&g.knight.skeleton, "Hips")
    if hips < 0 || len(k.c.drawn) <= hips { return }
    m := k.c.drawn[hips]
    // turn by how far the clip turned the hips from their bind heading (their X axis, level when standing)
    ang :: proc(m: linalg.Matrix4f32) -> f32 { return math.atan2(m[0, 0], m[2, 0]) }
    rest := make([]linalg.Matrix4f32, len(g.knight.skeleton.rest), context.temp_allocator)
    ve.r3d_pose_global(&g.knight.skeleton, g.knight.skeleton.rest[:], rest)
    g.heading += ang(g.pose.global[hips]) - ang(rest[hips])
    g.pos = {m[0, 3], g.pos.y, m[2, 3]}
    ve.r3d_char_ragdoll_get_up(&k.c, &g.knight, knight_matrix(g), 0.5)
}

knight_revive :: proc(g: ^Game) {
    k := &g.rag
    ve.r3d_char_ragdoll_reset(&k.c)
    k.dead, k.frozen = false, false
    g.override = 0
}

// The script of --ragdoll, by sim time.
knight_rag_script :: proc(g: ^Game) {
    k := &g.rag
    if !k.on { return }
    fwd, left := knight_forward(g), knight_left(g)
    at := [?]f32{3.0, 4.5, 6.5, 9.5, 13.0}
    for k.events < len(at) && g.sim_t >= at[k.events] {
        switch k.events {
        case 0: knight_hit(g, "UpperArm.L", -left * 14 + {0, 2, 0})          // struck on the left arm from the side
        case 1: knight_hit(g, "LowerArm.R", -fwd * 9 + left * 3 + {0, 3, 0}) // a blow on the right forearm from the front
        case 2: ve.r3d_char_ragdoll_stumble(&k.c, -left * 28 + fwd * 8, knight_bone(g, "Chest"), 1.0 / 60, 1, 1.3)
        case 3: knight_kill(g, -fwd * 55 + {0, 6, 0}, "Chest")                // cut down mid-run, thrown back
        case 4: knight_get_up(g)
        }
        k.events += 1
    }
}

// Between the animation and the draw: physics for the knight's bodies.
knight_rag_step :: proc(g: ^Game, dt: f32) {
    k := &g.rag
    if len(k.anim) == 0 { return }
    km := knight_matrix(g)
    copy(k.anim[:], g.pose.local[:])
    ve.r3d_char_ragdoll_pre(&k.c, &g.knight, k.anim[:], km, dt)
    ve.r3d_bodies_step(&k.bodies, &k.ground, dt)
    ve.r3d_char_ragdoll_post(&k.c, &g.knight, k.anim[:], km, dt, g.pose.local[:])
    if k.c.state == .Stumbling && k.c.out_s > 0 { k.stumbled_up = true }
    // measurements
    if k.c.rag.active && k.c.state == .Ragdoll { // reactions keep kinematic joints on the mocap, which may sit past a limit
        s, _ := ve.r3d_ragdoll_joint_error(&k.c.rag)
        k.worst_socket = max(k.worst_socket, s)
        for rb in k.c.rag.bones {
            if rb.body < 0 || rb.kinematic { continue }
            b := &k.bodies.bodies[rb.body]
            k.lowest = min(k.lowest, b.pos.y - b.radius)
        }
        if k.dead && k.settle_s < 0 && ve.r3d_ragdoll_settled(&k.c.rag) { k.settle_s = g.sim_t - k.died_at }
    }
    if rag_debug && k.c.rag.active {
        s, a := ve.r3d_ragdoll_joint_error(&k.c.rag)
        asleep := 0
        for rb in k.c.rag.bones { if rb.body >= 0 && k.bodies.bodies[rb.body].sleeping { asleep += 1 } }
        fmt.printfln("RAGDBG t=%.3f state=%v socket=%.3f ang=%.3f asleep=%d settled=%v", g.sim_t, k.c.state, s, a, asleep, ve.r3d_ragdoll_settled(&k.c.rag))
    }
}

// The camera looks at the body once it is down.
knight_focus :: proc(g: ^Game) -> [3]f32 {
    k := &g.rag
    want := g.pos + {0, 1.15, 0}
    if k.dead || k.c.state == .Getting_Up {
        hips := ve.r3d_skeleton_find(&g.knight.skeleton, "Hips")
        if hips >= 0 {
            m := k.c.drawn[hips]
            want = {m[0, 3], max(m[1, 3], 0.4), m[2, 3]}
        }
    }
    // from the death on the camera eases between the body and the root (no cut when the get-up re-roots)
    if k.died_at <= 0 || !k.have_focus { k.focus, k.have_focus = want, true; return want }
    k.focus += (want - k.focus) * (1 - math.exp(-4 * f32(1.0 / 60)))
    return k.focus
}

knight_rag_report :: proc(g: ^Game) -> bool {
    k := &g.rag
    ok := k.worst_socket < 0.06 && k.lowest > -0.06 && k.settle_s > 0 && k.settle_s < 6 && k.reacts == 2 && k.stumbled_up
    fmt.printfln("RAGDOLL knight reacts=%d stumble_caught=%v died_at=%.2fs settle=%.2fs worst_socket=%.3fm lowest=%.3fm %s",
        k.reacts, k.stumbled_up, k.died_at, k.settle_s, k.worst_socket, k.lowest, ok ? "OK" : "FAIL")
    return ok
}
