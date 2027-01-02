package stealth_yard

// The people of the yard: one animated model (character_file) on the engine's
// character helper (character3d.odin), drawn once per person in their own
// cloth. Idle, walk and run come from each controller's speed; crouching, the
// takedown and the arm that holds the torch are laid on top here. The agent
// and the handler wear the talking heads of the intro on that body. Reads the
// yard and never changes it.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import ve "voidengine:core"

Role :: enum { Guard, Agent, Handler }

// Jacket and trousers (linear colours).
CLOTH := [Role][2][3]f32{
    .Guard   = {{0.34, 0.07, 0.05}, {0.09, 0.075, 0.07}},
    .Agent   = {{0.05, 0.24, 0.27}, {0.05, 0.07, 0.085}},
    .Handler = {{0.33, 0.22, 0.12}, {0.12, 0.085, 0.06}},
}

FIGURE_H :: f32(1.9)      // the model's own height with the crown nobody wears
CROUCH_DROP :: f32(0.36)  // how far a crouch lowers the hips (m)
CROUCH_LEAN :: f32(0.62)  // and leans the back (radians)

Figure :: struct {
    c:   ve.R3D_Character,
    low: f32, // 0 standing .. 1 crouched, eased
}

Cast :: struct {
    body:    ve.R3D_Model,
    body_gl: ve.GL3D_Model,
    guards:  [GUARDS]Figure,
    agent, handler: Figure,
    neck:    int,                 // the joint the talking heads sit on
    neck_rest: linalg.Matrix4f32, // and where it is in the rest pose
}

// The model (ASSETS.md): assets/character.glb on disk or in the game's
// pack (run_window enters its folder); the engine's own copy of this sample
// uses templar3d's.
CHARACTER_FILE :: "assets/character.glb"

character_file :: proc() -> string {
    ENGINE_COPY :: #directory + "/../templar3d/assets/quaternius_king.glb"
    return !ve.asset_exists(CHARACTER_FILE) && ve.asset_exists(ENGINE_COPY) ? ENGINE_COPY : CHARACTER_FILE
}

cast_init :: proc(c: ^Cast) {
    ok: bool
    file := character_file()
    if c.body, ok = ve.r3d_model_load(file); !ok { fmt.eprintln("stealth_yard: cannot load", file); os.exit(1) }
    c.body_gl = ve.gl3d_model_upload(&c.body)
    k := ve.r3d_kcc_default()
    k.height = FIGURE_H
    init :: proc(f: ^Figure, c: ^Cast, k: ^ve.R3D_Kcc) -> bool { return ve.r3d_character_init(&f.c, &c.body, k) }
    ok = init(&c.agent, c, &k) && init(&c.handler, c, &k)
    for &g in c.guards {
        ok = ok && init(&g, c, &k) && ve.r3d_character_hold(&g.c, "Idle_Gun_Pointing", "Shoulder.R") // the torch held out
    }
    c.neck = ve.r3d_skeleton_find(&c.body.skeleton, "Neck")
    if !ok || c.neck < 0 { fmt.eprintln("stealth_yard: a clip or a bone is missing in", file); os.exit(1) }
    rest := make([]linalg.Matrix4f32, len(c.body.skeleton.parents), context.temp_allocator)
    ve.r3d_pose_global(&c.body.skeleton, c.body.skeleton.rest[:], rest)
    c.neck_rest = rest[c.neck]
}

cast_destroy :: proc(c: ^Cast) {
    for &g in c.guards { ve.r3d_character_destroy(&g.c) }
    ve.r3d_character_destroy(&c.agent.c)
    ve.r3d_character_destroy(&c.handler.c)
    ve.gl3d_model_destroy(&c.body_gl)
    ve.r3d_model_destroy(&c.body)
}

// Turn a joint about the character's sideways axis: + leans forward.
bend :: proc(c: ^ve.R3D_Character, joint: string, angle: f32) {
    s := &c.model.skeleton
    j := ve.r3d_skeleton_find(s, joint)
    if j < 0 || s.parents[j] < 0 { return }
    ve.r3d_pose_global(s, c.pose.local[:], c.pose.global[:])
    p := ve.r3d_trs_from_matrix(c.pose.global[s.parents[j]]).r
    turned := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({1, 0, 0}, angle), ve.r3d_quat_mul(p, c.pose.local[j].r))
    c.pose.local[j].r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.R3D_Quat{-p.x, -p.y, -p.z, p.w}, turned))
}

// Pose a figure for where its controller is. Crouched: the same walk with the
// hips lowered and the back bent; the ground IK puts the feet back on the
// floor, so the knees fold.
figure_step :: proc(f: ^Figure, k: ^ve.R3D_Kcc, world: ^ve.R3D_Collision_World, yaw, dt: f32, crouch := false, strafe := false) {
    f.low += ((crouch && k.on_floor ? 1 : 0) - f.low) * (1 - math.exp(-10 * dt))
    heading := math.PI / 2 - yaw // the yard's yaw 0 faces +x, a character's +z
    if f.low < 0.01 { ve.r3d_character_step(&f.c, k, world, heading, dt, strafe); return }
    ve.r3d_character_step(&f.c, k, nil, heading, dt, strafe)
    bend(&f.c, "Abdomen", CROUCH_LEAN * f.low)
    bend(&f.c, "Neck", -CROUCH_LEAN * 0.8 * f.low) // eyes ahead
    f.c.world[1, 3] -= CROUCH_DROP * f.low
    options := ve.r3d_humanoid3d_ground_options(f.c.world)
    options.mask = k.mask
    ve.r3d_humanoid3d_ground_ik(&f.c.motion, &f.c.pose, f.c.model, world, options)
}

// Everyone's animation for this frame. While the yard is not stepping (menus,
// countdown, result) people stand: their controllers keep the last speed.
cast_step :: proc(g: ^Game, dt: f32) {
    c, p := &g.people, &g.play
    y := p.yard
    moving := ve.game_flow_playing(&p.flow) && (len(g.shot) > 0 || !p.menu.open && !p.result.open)
    now :: proc(k: ve.R3D_Kcc, moving: bool) -> ve.R3D_Kcc {
        k := k
        if !moving { k.vel = {} }
        return k
    }
    for &gd, i in y.guards {
        if gd.down {
            ve.r3d_character_fall(&c.guards[i].c, &y.ragdolls[i], &y.rag_skeleton, gd.k.pos, gd.yaw)
        } else {
            k := now(gd.k, moving)
            figure_step(&c.guards[i], &k, &y.world, gd.yaw, dt)
        }
    }
    it := &p.intro
    if it.on { // the intro moves its actors by the timeline: a controller stands in for each
        actor :: proc(f: ^Figure, a: Intro_Actor, world: ^ve.R3D_Collision_World, dt: f32) {
            k := ve.r3d_kcc_default()
            k.pos, k.on_floor = a.pos, true
            if a.clip.clip == "walk" { k.vel = fwd_of(a.yaw) * 0.9 }
            figure_step(f, &k, world, a.yaw, dt)
        }
        ag, h := intro_agent(it), intro_handler(it)
        ve.r3d_character_hold(&c.agent.c, "", "")
        point := h.clip.clip == "point" ? h.clip.weight : h.clip.prev_clip == "point" ? 1 - h.clip.weight : 0
        ve.r3d_character_hold(&c.handler.c, "Idle_Gun_Pointing", "Shoulder.R", weight = point)
        actor(&c.agent, ag, &y.world, dt)
        actor(&c.handler, h, &y.world, dt)
        return
    }
    me := &y.player
    t := TAKEDOWN_S - me.busy
    ve.r3d_character_hold(&c.agent.c, me.busy > 0 ? "Punch_Right" : "", "Abdomen", t, min(t / 0.08, me.busy / 0.2, 1))
    k := now(me.k, moving)
    figure_step(&c.agent, &k, &y.world, me.yaw, dt, crouching(me), me.cover.phase != .None)
}

// Down low: by the crouch key, or in cover behind a low wall until he peeks.
crouching :: proc(me: ^Player) -> bool {
    return me.crouch || (me.cover.phase != .None && me.cover.spot.low && me.cover.phase != .Peek)
}

draw_figure :: proc(g: ^Game, f: ^Figure, role: Role, shadow: bool) {
    body, gl := &g.people.body, &g.people.body_gl
    for &m in body.materials {
        switch m.name {
        case "Blue", "Metal", "Metal_Dark": m.base_color.rgb = CLOTH[role][0] * (m.name == "Blue" ? 1 : 0.55)
        case "DarkBrown": m.base_color.rgb = CLOTH[role][1]
        }
    }
    for &pr, i in body.prims { // nobody wears the crown; the talkers bring their own heads
        gl.hidden[i] = pr.name == "King_Head" && (role != .Guard || body.materials[pr.material].name == "Gold")
    }
    if shadow { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, gl, &f.c.pose, f.c.world) } else { ve.gl3d_pbr_draw_model(g.r, &g.pbr, gl, &f.c.pose, f.c.world) }
}

// Where a talking head (built facing +z, the neck's base at its origin) sits
// on a figure: it follows the neck joint from its rest pose.
figure_neck :: proc(g: ^Game, f: ^Figure) -> matrix[4, 4]f32 {
    c := &g.people
    seat := [3]f32{0, HEAD_NECK_Y, 0}
    return f.c.world * f.c.pose.global[c.neck] * linalg.inverse(c.neck_rest) * linalg.matrix4_translate_f32(seat)
}

// The torch in a guard's right hand, its beam along `dir`.
guard_torch :: proc(g: ^Game, i: int) -> (pos, dir: [3]f32) {
    hand, _ := ve.r3d_character_joint(&g.people.guards[i].c, "Middle1.R")
    f := fwd_of(g.play.yard.guards[i].yaw)
    dir = linalg.normalize(f + {0, -0.28, 0})
    return [3]f32{hand[0, 3], hand[1, 3], hand[2, 3]} + dir * 0.08, dir
}
