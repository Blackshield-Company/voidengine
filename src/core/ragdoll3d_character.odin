package voidengine

// ============================================================================
// ragdoll3d_character: one skinned character's ragdoll states, for any game.
//
//   Animated    the animation drives the model; bodies off
//   Reacting    a hit reaction: the struck limb is physical and fades back
//   Stumbling   powered ragdoll with balance: shoved, tries to stay up; it
//               recovers (blends back to the animation) or, when the push
//               was too much, goes limp
//   Ragdoll     dead or knocked down: physics only
//   Getting_Up  bodies off; the captured lying pose blends into the game's
//               get-up clip (or any animation)
//
// The game owns the body world (one for every character) and steps it:
//
//   r3d_char_ragdoll_pre(&c, &model, anim_local, model_matrix, dt)
//   r3d_bodies_step(&bodies, &collision, dt)
//   r3d_char_ragdoll_post(&c, &model, anim_local, model_matrix, dt, pose.local[:])
//   r3d_model_pose_finish(&pose, &model)
//
// anim_local is the animated local pose (what the game would have drawn);
// post writes the pose to draw. Events: r3d_char_ragdoll_hit, _kill, _stumble,
// _get_up, _reset.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_Char_Ragdoll_State :: enum u8 { Animated, Reacting, Stumbling, Ragdoll, Getting_Up }

R3D_Char_Ragdoll :: struct {
    rag:       R3D_Ragdoll,
    state:     R3D_Char_Ragdoll_State,
    world:     [dynamic]linalg.Matrix4f32, // animated pose this frame (model * globals)
    prev:      [dynamic]linalg.Matrix4f32, // and the frame before
    have_prev: bool,
    drawn:     [dynamic]linalg.Matrix4f32, // world globals of the last drawn pose (get-up source)
    from:      [dynamic]R3D_Trs,           // get-up: the captured pose in the new model frame
    getup_t, getup_s: f32,
    stumble_t, stumble_s: f32,
    out_t, out_s: f32,                     // blend back to the animation after a recovered stumble
    time_dead: f32,                        // seconds in Ragdoll
}

// Bodies for the character's skeleton, sized from its bind pose scaled by
// `scale` (the size it is drawn at), joint limits measured from that pose.
r3d_char_ragdoll_init :: proc(c: ^R3D_Char_Ragdoll, bw: ^R3D_Body_World, m: ^R3D_Model, defs: []R3D_Ragdoll_Bone_Def, group: u32, scale: f32 = 1) {
    n := len(m.skeleton.parents)
    rest := make([]linalg.Matrix4f32, n, context.temp_allocator)
    r3d_pose_global(&m.skeleton, m.skeleton.rest[:], rest)
    s := linalg.matrix4_scale_f32({scale, scale, scale})
    for i in 0 ..< n { rest[i] = s * rest[i] }
    r3d_ragdoll_init(&c.rag, bw, rest, defs, group, limits_from_init = true)
    resize(&c.world, n); resize(&c.prev, n); resize(&c.drawn, n); resize(&c.from, n)
    c.state = .Animated
}

r3d_char_ragdoll_destroy :: proc(c: ^R3D_Char_Ragdoll) {
    r3d_ragdoll_destroy(&c.rag)
    delete(c.world); delete(c.prev); delete(c.drawn); delete(c.from)
    c^ = {}
}

// Definition index of the ragdoll bone on skeleton node `name`, or -1.
r3d_char_ragdoll_bone :: proc(c: ^R3D_Char_Ragdoll, m: ^R3D_Model, name: string) -> int {
    node := r3d_skeleton_find(&m.skeleton, name)
    for d, i in c.rag.defs { if d.node == node && node >= 0 { return i } }
    return -1
}

// The ragdoll bone whose segment passes closest to a world point (where a
// blade or a bolt struck), from the current animated pose.
r3d_char_ragdoll_bone_near :: proc(c: ^R3D_Char_Ragdoll, at: [3]f32) -> int {
    best, best_d := -1, f32(1e9)
    for d, i in c.rag.defs {
        if c.rag.bones[i].body < 0 { continue }
        p := rag_matrix_position(c.world[d.node])
        e := p
        if d.end >= 0 && d.end < len(c.world) { e = rag_matrix_position(c.world[d.end]) }
        q := p
        if seg := e - p; linalg.length2(seg) > 1e-10 { q = p + seg * clamp(linalg.dot(at - p, seg) / linalg.length2(seg), 0, 1) }
        if dd := linalg.length(q - at) - d.radius; dd < best_d { best, best_d = i, dd }
    }
    return best
}

// Before the body step: this frame's animated pose in world space; drives
// kinematic bones, motors and balance. Stumbles that run out of balance go limp.
r3d_char_ragdoll_pre :: proc(c: ^R3D_Char_Ragdoll, m: ^R3D_Model, anim_local: []R3D_Trs, model: linalg.Matrix4f32, dt: f32) {
    n := len(c.world)
    if c.have_prev { copy(c.prev[:], c.world[:]) }
    r3d_pose_global(&m.skeleton, anim_local[:n], c.world[:])
    for i in 0 ..< n { c.world[i] = model * c.world[i] }
    if !c.have_prev { copy(c.prev[:], c.world[:]); c.have_prev = true }
    if c.state == .Stumbling {
        c.stumble_t += dt
        if c.out_s == 0 && r3d_char_ragdoll_fallen(c) {
            // the push beat the balance: it goes down
            r3d_ragdoll_set_motors(&c.rag, 0, 0, 0)
            c.state, c.time_dead = .Ragdoll, 0
        } else if c.stumble_t >= c.stumble_s && c.out_s == 0 {
            c.out_t, c.out_s = 0, 0.35 // caught: blend back to the animation
        }
    }
    r3d_ragdoll_drive(&c.rag, c.world[:], dt)
}

// After the body step: the pose to draw (out, local, for `model`).
r3d_char_ragdoll_post :: proc(c: ^R3D_Char_Ragdoll, m: ^R3D_Model, anim_local: []R3D_Trs, model: linalg.Matrix4f32, dt: f32, out: []R3D_Trs) {
    n := len(c.world)
    w := r3d_ragdoll_update(&c.rag, dt)
    switch c.state {
    case .Animated:
        copy(out[:n], anim_local[:n])
    case .Reacting:
        r3d_ragdoll_apply(&c.rag, &m.skeleton, anim_local[:n], w, out[:n], model)
        if !c.rag.active { c.state = .Animated }
    case .Stumbling:
        if c.out_s > 0 {
            c.out_t += dt
            w *= 1 - clamp(c.out_t / c.out_s, 0, 1)
        }
        r3d_ragdoll_apply(&c.rag, &m.skeleton, anim_local[:n], w, out[:n], model)
        if c.out_s > 0 && c.out_t >= c.out_s { r3d_ragdoll_deactivate(&c.rag); c.state = .Animated; c.out_s = 0 }
    case .Ragdoll:
        c.time_dead += dt
        r3d_ragdoll_apply(&c.rag, &m.skeleton, anim_local[:n], w, out[:n], model)
    case .Getting_Up:
        c.getup_t += dt
        f := clamp(c.getup_t / max(c.getup_s, 1e-3), 0, 1)
        r3d_pose_blend(c.from[:n], anim_local[:n], f * f * (3 - 2 * f), out[:n])
        if f >= 1 { c.state = .Animated }
    }
    // remember what was drawn, in world space (a get-up starts from it)
    r3d_pose_global(&m.skeleton, out[:n], c.drawn[:])
    for i in 0 ..< n { c.drawn[i] = model * c.drawn[i] }
}

// A hit on the living: the limb from `bone` down reacts. Ignored while down.
r3d_char_ragdoll_hit :: proc(c: ^R3D_Char_Ragdoll, bone: int, impulse: [3]f32, dt: f32, hold_s: f32 = 0.18, fade_s: f32 = 0.5) {
    switch c.state {
    case .Animated, .Reacting:
        r3d_ragdoll_hit(&c.rag, c.world[:], c.prev[:], dt, bone, impulse, hold_s, fade_s)
        c.state = .Reacting
    case .Stumbling, .Ragdoll:
        if bone >= 0 && bone < len(c.rag.bones) && c.rag.bones[bone].body >= 0 {
            b := &c.rag.world.bodies[c.rag.bones[bone].body]
            b.vel += impulse * b.inv_mass
            b.sleeping, b.rest_s = false, 0
        }
    case .Getting_Up:
    }
}

// Death or a knock-down: physics from the animated pose with its velocities
// (a reaction in progress hands over from where its limb is).
r3d_char_ragdoll_kill :: proc(c: ^R3D_Char_Ragdoll, impulse: [3]f32 = {}, bone := -1, dt: f32 = 1.0 / 60, blend_s: f32 = 0.1, extra_velocity: [3]f32 = {}) {
    if c.state == .Ragdoll { return }
    keep := c.state == .Reacting || c.state == .Stumbling
    if keep {
        // limbs already physical stay where they are; the rest join from the animation
        for &rb in c.rag.bones {
            if rb.body < 0 || !rb.kinematic { continue }
            b := &c.rag.world.bodies[rb.body]
            b.inv_mass, b.inv_inertia = rb.inv_mass, rb.inv_inertia
            rb.kinematic, rb.weight = false, 1
        }
        for &rb in c.rag.bones { rb.weight = 1 }
        r3d_ragdoll_set_motors(&c.rag, 0, 0, 0)
        c.rag.partial, c.rag.blend_s, c.rag.age = false, 0, 0
        if bone >= 0 && bone < len(c.rag.bones) && c.rag.bones[bone].body >= 0 {
            b := &c.rag.world.bodies[c.rag.bones[bone].body]
            b.vel += impulse * b.inv_mass
        }
    } else {
        r3d_ragdoll_activate_pose(&c.rag, c.world[:], c.prev[:], dt, blend_s, impulse, bone)
    }
    if extra_velocity != {} {
        for rb in c.rag.bones { if rb.body >= 0 { c.rag.world.bodies[rb.body].vel += extra_velocity } }
    }
    c.state, c.time_dead = .Ragdoll, 0
}

// A shove the character may catch: a powered ragdoll with `balance` (0..1)
// for `seconds`, then it blends back to the animation; if the push tips the
// root past 50 degrees or drops it below 60% of its animated height first, it
// goes limp instead (Ragdoll).
r3d_char_ragdoll_stumble :: proc(c: ^R3D_Char_Ragdoll, impulse: [3]f32, bone := -1, dt: f32 = 1.0 / 60, balance: f32 = 1, seconds: f32 = 1.2) {
    if c.state == .Ragdoll || c.state == .Stumbling || c.state == .Getting_Up { return }
    if c.state == .Reacting { r3d_ragdoll_deactivate(&c.rag) }
    r3d_ragdoll_activate_pose(&c.rag, c.world[:], c.prev[:], dt, 0, impulse, bone)
    r3d_ragdoll_set_motors(&c.rag, 12, 220, balance)
    c.state = .Stumbling
    c.stumble_t, c.stumble_s = 0, seconds
    c.out_t, c.out_s = 0, 0
}

// From the ground back to animation: captures the drawn pose for the new
// model matrix (where the game put the character to get up), switches the
// bodies off and blends into the animation over `blend_s`.
r3d_char_ragdoll_get_up :: proc(c: ^R3D_Char_Ragdoll, m: ^R3D_Model, model: linalg.Matrix4f32, blend_s: f32 = 0.4) {
    n := len(c.drawn)
    inv := linalg.inverse(model)
    for i in 0 ..< n {
        p := m.skeleton.parents[i]
        local := p < 0 ? inv * c.drawn[i] : linalg.inverse(c.drawn[p]) * c.drawn[i]
        c.from[i] = rag_matrix_trs(local)
    }
    r3d_ragdoll_deactivate(&c.rag)
    c.state, c.getup_t, c.getup_s = .Getting_Up, 0, blend_s
    c.have_prev = false
}

// Back to plain animation at once (a respawn).
r3d_char_ragdoll_reset :: proc(c: ^R3D_Char_Ragdoll) {
    r3d_ragdoll_deactivate(&c.rag)
    c.state, c.have_prev, c.time_dead, c.out_s = .Animated, false, 0, 0
}

// Has a powered body lost its feet: root tipped past 50 degrees from the
// animated root or below 60% of its animated height?
r3d_char_ragdoll_fallen :: proc(c: ^R3D_Char_Ragdoll) -> bool {
    if !c.rag.active || len(c.rag.bones) == 0 || c.rag.bones[0].body < 0 { return false }
    b := &c.rag.world.bodies[c.rag.bones[0].body]
    rb := &c.rag.bones[0]
    want := rb.anim_pos
    up_body := r3d_quat_rotate(rag_body_rot(b), {0, 1, 0})
    up_anim := r3d_quat_rotate(rb.anim_rot, {0, 1, 0})
    feet := c.world[0]
    base := feet[1, 3] // the skeleton root node sits at the feet for a glTF character
    tipped := linalg.dot(up_body, up_anim) < math.cos(f32(50) * math.PI / 180)
    low := b.pos.y - base < (want.y - base) * 0.6
    return tipped || low
}

// Where the fallen body lies (see r3d_ragdoll_lying), for placing a get-up.
r3d_char_ragdoll_lying :: proc(c: ^R3D_Char_Ragdoll) -> (pelvis: [3]f32, face_up: bool, heading: f32) {
    return r3d_ragdoll_lying(&c.rag)
}

// Where to stand a get-up clip so its first frame lies on top of the fallen
// body: the yaw (about +Y, the model's heading) that turns the clip's `a`->`b`
// line (say hips->head) onto the body's, and the root position that puts the
// clip's `a` joint over the body's. `scale` is the model matrix scale, the
// root's height is `ground_y`. Pass the result to the model matrix given to
// r3d_char_ragdoll_get_up, so the blend from the lying pose is short.
r3d_char_ragdoll_get_up_place :: proc(c: ^R3D_Char_Ragdoll, m: ^R3D_Model, clip: ^R3D_Anim_Clip, scale: f32, ground_y: f32, a, b: int) -> (pos: [3]f32, yaw: f32) {
    n := len(m.skeleton.parents)
    if a < 0 || b < 0 || a >= n || b >= n || len(c.drawn) != n { return }
    local := make([]R3D_Trs, n, context.temp_allocator)
    global := make([]linalg.Matrix4f32, n, context.temp_allocator)
    r3d_anim_clip_sample(&m.skeleton, clip, 0, false, local)
    r3d_pose_global(&m.skeleton, local, global)
    ca := rag_matrix_position(global[a]); cb := rag_matrix_position(global[b])
    da := rag_matrix_position(c.drawn[a]); db := rag_matrix_position(c.drawn[b])
    dc := cb - ca
    dr := db - da
    yaw = math.atan2(dr.x, dr.z) - math.atan2(dc.x, dc.z)
    off := r3d_quat_rotate(r3d_quat_axis_angle({0, 1, 0}, yaw), ca * scale)
    pos = {da.x - off.x, ground_y, da.z - off.z}
    return
}
