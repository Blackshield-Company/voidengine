package dusk_chapel

// Ragdolls for the two knights (the engine's character ragdoll,
// src/core/ragdoll3d_character.odin). Drawing only: the simulation
// (game.odin) and its saves and hashes do not see them. A blow makes the
// struck limb chain go physical and spring back to the animation; a death
// hands the body over to physics with its animated velocities; a respawn or
// a loaded save switches it off again. The bodies collide with the level's
// collision world and with each other.

import "core:fmt"
import "core:math/linalg"
import "core:os"
import ve "voidengine:core"

Knight_Rag :: struct {
    on:       bool,
    c:        ve.R3D_Char_Ragdoll,
    anim:     [dynamic]ve.R3D_Trs,
    blade:    int, // joint "Blade" (the sword, keyed in the fist in the sword clips)
    hits:     int,
    // measurements of the last death (--showcase report)
    died:     bool,
    down_s:   f32,
    settle_s: f32,
    worst_socket, lowest: f32,
}

rag_debug := false // DUSK_RAGDEBUG=1: per-frame lines while a body is down

knight_rag_init :: proc(k: ^Knight, bodies: ^ve.R3D_Body_World, group: u32) {
    m := &k.mesh.model
    defs: [dynamic]ve.R3D_Ragdoll_Bone_Def
    defer delete(defs)
    ok, missing := ve.r3d_ragdoll_biped_defs(&m.skeleton, &defs, 1.67 * k.scale, {kg = 25, standoff_m = 0.03})
    if !ok { fmt.eprintln("dusk_chapel: no ragdoll for this knight, missing joint", missing); return }
    if ve.r3d_skeleton_find(&m.skeleton, "sword") >= 0 { // the realistic knight's scabbard swings on the hip
        gear := [1]ve.R3D_Ragdoll_Named_Bone{{node = "sword", parent = "Hips", radius = 0.035, mass = 2.5, cone_deg = 70, twist_deg = 40, nub = 0.85 * k.scale}}
        ve.r3d_ragdoll_defs_from_names(&m.skeleton, gear[:], &defs)
    }
    ve.r3d_char_ragdoll_init(&k.rag.c, bodies, m, defs[:], group, k.scale)
    resize(&k.rag.anim, len(m.skeleton.parents))
    k.rag.blade = ve.r3d_skeleton_find(&m.skeleton, "Blade")
    k.rag.on = true
    rag_debug = len(os.get_env("DUSK_RAGDEBUG", context.temp_allocator)) > 0
    k.rag.settle_s = -1
    k.rag.lowest = 99
}

knight_rag_destroy :: proc(k: ^Knight) {
    if !k.rag.on { return }
    ve.r3d_char_ragdoll_destroy(&k.rag.c)
    delete(k.rag.anim)
}

// Where a knight's sword is (world), for picking the limb it strikes.
knight_blade_point :: proc(k: ^Knight, m: linalg.Matrix4f32) -> [3]f32 {
    j := k.rag.blade
    if j < 0 { j = ve.r3d_skeleton_find(&k.mesh.model.skeleton, "Wrist.R") }
    if j < 0 { return {m[0, 3], m[1, 3] + 1.2, m[2, 3]} }
    w := m * k.mesh.pose.global[j]
    // the middle of the blade, about 0.55 m from the joint along its +Y
    return ve.r3d_mat4_transform_point(w, {0, 0.55 / max(k.scale, 1e-3), 0})
}

// A blow on `k` from a sword at `from` pushing along `dir`.
// Only an arm or a leg goes physical: a struck torso or head (whose chain holds the
// arms, the shield and the helm on weak motors) folded the whole upper body for
// half a second; those blows are the spine recoil's (fight_fx.odin).
knight_rag_hit :: proc(k: ^Knight, from, dir: [3]f32, strength: f32) {
    if !k.rag.on { return }
    bone := ve.r3d_char_ragdoll_bone_near(&k.rag.c, from)
    if bone < 0 { return }
    switch k.mesh.model.skeleton.names[k.rag.c.rag.defs[bone].node] {
    case "Root", "Hips", "Abdomen", "Torso", "Chest", "Neck", "Head": return
    }
    d := linalg.normalize0([3]f32{dir.x, 0, dir.z})
    ve.r3d_char_ragdoll_hit(&k.rag.c, bone, d * strength + {0, strength * 0.2, 0}, STEP)
    k.rag.hits += 1
}

knight_rag_kill :: proc(k: ^Knight, dir: [3]f32, strength: f32) {
    if !k.rag.on || k.rag.c.state == .Ragdoll { return }
    d := linalg.normalize0([3]f32{dir.x, 0, dir.z})
    chest := ve.r3d_char_ragdoll_bone(&k.rag.c, &k.mesh.model, "Chest")
    ve.r3d_char_ragdoll_kill(&k.rag.c, d * strength + {0, strength * 0.15, 0}, chest, STEP, 0.12)
    k.rag.died, k.rag.down_s, k.rag.settle_s = true, 0, -1
}

// Before drawing: animation in, physics, pose out. Every knight's `pre`
// runs, then one step of the shared body world, then every `post`.
knights_physics :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    ks := [2]^Knight{g.hero, g.foe}
    fs := [2]^Fighter{&s.player, &s.foe}
    any := false
    for k, i in ks {
        if !k.rag.on { continue }
        f := fs[i]
        // a loaded save or a respawn: alive again; a save of a fallen knight: down at once
        if !f.hp.dead && k.rag.c.state == .Ragdoll { ve.r3d_char_ragdoll_reset(&k.rag.c); k.rag.died = false }
        if f.hp.dead && k.rag.c.state != .Ragdoll && k.rag.c.have_prev { knight_rag_kill(k, {}, 0) }
        if !f.hp.dead { knight_fx_recoil(k, dt) } // the blow's recoil under the physics (fight_fx.odin)
        copy(k.rag.anim[:], k.mesh.pose.local[:])
        ve.r3d_char_ragdoll_pre(&k.rag.c, &k.mesh.model, k.rag.anim[:], knight_matrix(k, f), dt)
        any |= k.rag.c.rag.active
    }
    if any && dt > 0 { ve.r3d_bodies_step(&g.bodies, &s.world, dt) }
    for k, i in ks {
        if !k.rag.on { continue }
        m := &k.mesh.model
        ve.r3d_char_ragdoll_post(&k.rag.c, m, k.rag.anim[:], knight_matrix(k, fs[i]), dt, k.mesh.pose.local[:])
        ve.r3d_model_pose_finish(&k.mesh.pose, m)
        r := &k.rag
        if r.died && r.c.rag.active && r.c.state == .Ragdoll {
            r.down_s += dt
            sock, ang := ve.r3d_ragdoll_joint_error(&r.c.rag)
            r.worst_socket = max(r.worst_socket, sock)
            if rag_debug {
                asleep := 0
                for rb in r.c.rag.bones { if rb.body >= 0 && g.bodies.bodies[rb.body].sleeping { asleep += 1 } }
                fmt.printfln("RAGDBG %s t=%.2f socket=%.3f ang=%.3f asleep=%d/%d", k == g.foe ? "foe" : "hero", r.down_s, sock, ang, asleep, len(r.c.rag.bones))
            }
            for rb in r.c.rag.bones {
                if rb.body < 0 { continue }
                b := &g.bodies.bodies[rb.body]
                r.lowest = min(r.lowest, b.pos.y - b.radius - ground_height(b.pos.x, b.pos.z))
            }
            if r.settle_s < 0 && ve.r3d_ragdoll_settled(&r.c.rag) { r.settle_s = r.down_s }
        }
    }
}

// Hit reactions and deaths for what the simulation did this frame (the blow
// itself is s.blow: outcome, damage, which side made it).
knights_react :: proc(g: ^Game, ev: bit_set[Sim_Event]) {
    s := &g.sim
    hm := knight_matrix(g.hero, &s.player)
    fm := knight_matrix(g.foe, &s.foe)
    dmg := s.blow.damage
    // a killing blow is the death's push, not a reaction on top of it;
    // the push grows with the blow's damage (a glance barely moves him)
    if .Hit_Foe in ev && .Foe_Died not_in ev {
        from := knight_blade_point(g.hero, hm)
        knight_rag_hit(g.foe, from, heading_dir(s.player.facing), 8 + dmg * 1.3)
        knight_fx_blow(g.foe, fm, from, heading_dir(s.player.facing), dmg)
    }
    if .Hit_Player in ev && .Player_Died not_in ev {
        from := knight_blade_point(g.foe, fm)
        knight_rag_hit(g.hero, from, heading_dir(s.foe.facing), 8 + dmg * 1.3)
        knight_fx_blow(g.hero, hm, from, heading_dir(s.foe.facing), dmg)
    }
    // stopped on a guard: the arm that took it gives (shield or sword arm),
    // and the striker's own sword arm rebounds toward him
    guard_give :: proc(def: ^Knight, att: ^Knight, att_f: ^Fighter, shield: bool, strength: f32) {
        if !def.rag.on || !att.rag.on { return }
        push := heading_dir(att_f.facing)
        if b := ve.r3d_char_ragdoll_bone(&def.rag.c, &def.mesh.model, shield ? "LowerArm.L" : "LowerArm.R"); b >= 0 {
            ve.r3d_char_ragdoll_hit(&def.rag.c, b, push * strength + {0, 1.5, 0}, STEP, 0.12, 0.4)
        }
        if b := ve.r3d_char_ragdoll_bone(&att.rag.c, &att.mesh.model, "LowerArm.R"); b >= 0 {
            ve.r3d_char_ragdoll_hit(&att.rag.c, b, -push * strength * 0.8 + {0, 2, 0}, STEP, 0.12, 0.4)
        }
    }
    if .Blocked in ev || (.Guard_Broken in ev && s.blow.by_foe) { guard_give(g.hero, g.foe, &s.foe, s.blow.shield, .Guard_Broken in ev ? 12 : 7) }
    if .Foe_Blocked in ev || (.Guard_Broken in ev && !s.blow.by_foe) { guard_give(g.foe, g.hero, &s.player, s.blow.shield, .Guard_Broken in ev ? 12 : 7) }
    // parried: the striker is thrown off balance (the spine recoil, away from the parry)
    if .Parried in ev {
        guard_give(g.hero, g.foe, &s.foe, s.blow.shield, 5)
        knight_fx_blow(g.foe, fm, knight_blade_point(g.hero, hm), heading_dir(s.player.facing), 18)
    }
    if .Foe_Parried in ev {
        guard_give(g.foe, g.hero, &s.player, s.blow.shield, 5)
        knight_fx_blow(g.hero, hm, knight_blade_point(g.foe, fm), heading_dir(s.foe.facing), 18)
    }
    if .Foe_Died in ev { knight_rag_kill(g.foe, heading_dir(s.player.facing), 45) }
    if .Player_Died in ev { knight_rag_kill(g.hero, heading_dir(s.foe.facing), 35) }
}
