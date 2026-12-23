package wilds

// The hero and the raiders: one animated model (character_file) on the
// engine's character helper (character3d.odin), drawn once per person in
// their own cloth, a sword in the right hand. Reads the simulation and never
// changes it: idle, walk and run come from how fast each one moves, the
// strike from its Attack_State, the saddle from Sim.riding.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import ve "voidengine:core"

PEOPLE_IK_R :: f32(60) // feet are fitted to the ground this close to the camera (m)
PEOPLE_R :: f32(260)   // and people are drawn this close
SADDLE :: [3]f32{0, 0.95, 0} // from the horse's feet to the rider's (the seated hips are 0.9 m up)

// Coat and trousers (linear colours).
HERO_CLOTH := [2][3]f32{{0.05, 0.17, 0.42}, {0.13, 0.085, 0.055}}
RAIDER_CLOTH := [2][3]f32{{0.36, 0.05, 0.035}, {0.06, 0.05, 0.05}}
HIT_CLOTH := [2][3]f32{{1, 0.8, 0.7}, {1, 0.8, 0.7}}

People :: struct {
    body:    ve.R3D_Model,
    body_gl: ve.GL3D_Model,
    hero:    ve.R3D_Character,
    raiders: [dynamic]ve.R3D_Character, // one per Sim.foes
}

// The model (ASSETS.md): assets/character.glb on disk or in the game's pack
// (run_window enters its folder); the engine's own copy of this sample uses
// templar3d's.
CHARACTER_FILE :: "assets/character.glb"

character_file :: proc() -> string {
    ENGINE_COPY :: #directory + "/../templar3d/assets/quaternius_king.glb"
    return !ve.asset_exists(CHARACTER_FILE) && ve.asset_exists(ENGINE_COPY) ? ENGINE_COPY : CHARACTER_FILE
}

person_init :: proc(c: ^ve.R3D_Character, body: ^ve.R3D_Model) {
    k := ve.r3d_kcc_default()
    if !ve.r3d_character_init(c, body, &k) || !ve.r3d_character_hold(c, "Idle_Sword", "Shoulder.R") || !ve.r3d_character_hold(c, "Sword_Slash", "Abdomen") {
        fmt.eprintln("wilds: a clip or a bone is missing in", character_file()); os.exit(1)
    }
}

people_init :: proc(p: ^People) {
    ok: bool
    file := character_file()
    if p.body, ok = ve.r3d_model_load(file); !ok { fmt.eprintln("wilds: cannot load", file); os.exit(1) }
    p.body_gl = ve.gl3d_model_upload(&p.body)
    for &pr, i in p.body.prims { // no king out here: no crown
        if pr.material >= 0 && p.body.materials[pr.material].name == "Gold" { p.body_gl.hidden[i] = true }
    }
    person_init(&p.hero, &p.body)
}

people_destroy :: proc(p: ^People) {
    ve.r3d_character_destroy(&p.hero)
    for &c in p.raiders { ve.r3d_character_destroy(&c) }
    delete(p.raiders)
    ve.gl3d_model_destroy(&p.body_gl)
    ve.r3d_model_destroy(&p.body)
}

// The sword arm: held ready, or the whole upper body through a slash that
// lasts as long as the attack.
person_swing :: proc(c: ^ve.R3D_Character, atk: ^ve.Attack_State) {
    if atk.phase == .Idle { ve.r3d_character_hold(c, "Idle_Sword", "Shoulder.R"); return }
    d := &atk.def
    done := atk.t
    if atk.phase >= .Active { done += d.windup }
    if atk.phase == .Recovery { done += d.active }
    clip := &c.model.clips[ve.r3d_anim_find_clip(c.model.clips[:], "Sword_Slash")]
    ve.r3d_character_hold(c, "Sword_Slash", "Abdomen", clip.duration * done / (d.windup + d.active + d.recovery))
}

// Everyone's animation for this frame. While the simulation is not stepping
// (menus, result) they stand: the controllers keep the last speed.
people_step :: proc(g: ^Game, dt: f32) {
    p, s := &g.people, &g.play.sim
    moving := ve.game_flow_playing(&g.play.flow) && (len(g.shot.path) > 0 || !g.play.menu.open && !g.play.result.open)
    k := s.kcc
    if !moving { k.vel = {} }
    world := &s.col
    person_swing(&p.hero, &s.atk)
    ve.r3d_humanoid3d_set_mounted(&p.hero.motion, s.riding)
    if s.riding {
        k.pos, k.on_floor, world = s.horse.pos + SADDLE, true, nil
    } else if k.swimming { // low in the water, the legs walking
        k.pos.y -= 0.9
        k.on_floor, world = true, nil
    }
    ve.r3d_character_step(&p.hero, &k, world, heading_of(s.yaw), dt)
    for len(p.raiders) < len(s.foes) {
        append(&p.raiders, ve.R3D_Character{})
        person_init(&p.raiders[len(p.raiders) - 1], &p.body)
    }
    for &f, i in s.foes {
        if !person_seen(g, &f) { continue }
        person_swing(&p.raiders[i], &f.atk)
        stand := ve.r3d_kcc_default() // a raider has no controller of its own: this one stands in
        stand.pos, stand.vel, stand.on_floor = f.pos, moving ? f.vel : {}, true
        near := linalg.length((f.pos - g.cam.position).xz) < PEOPLE_IK_R
        ve.r3d_character_step(&p.raiders[i], &stand, near ? &s.col : nil, heading_of(f.yaw), dt)
    }
}

// The simulation's yaw 0 looks down -z, a character's heading 0 along +z.
heading_of :: proc(yaw: f32) -> f32 { return yaw + math.PI }

person_seen :: proc(g: ^Game, f: ^Foe) -> bool { return !f.hp.dead && linalg.length((f.pos - g.cam.position).xz) < PEOPLE_R }

draw_person :: proc(g: ^Game, c: ^ve.R3D_Character, cloth: [2][3]f32, shadow: bool) {
    p := &g.people
    for &m in p.body.materials {
        switch m.name {
        case "Blue":      m.base_color.rgb = cloth[0]
        case "DarkBrown": m.base_color.rgb = cloth[1]
        }
    }
    // the sword lies across the fist: from the little finger's knuckle to the first
    at :: proc(c: ^ve.R3D_Character, joint: string) -> [3]f32 {
        m, _ := ve.r3d_character_joint(c, joint)
        return {m[0, 3], m[1, 3], m[2, 3]}
    }
    first, last, wrist := at(c, "Index2.R"), at(c, "Pinky2.R"), at(c, "Wrist.R")
    grip := (first + last) / 2
    y := linalg.normalize0(first - last)
    x := linalg.normalize0(linalg.cross(y, grip - wrist))
    z := linalg.cross(x, y)
    t := grip + z * 0.03
    sword := matrix[4, 4]f32{
        x.x, y.x, z.x, t.x,
        x.y, y.y, z.y, t.y,
        x.z, y.z, z.z, t.z,
        0, 0, 0, 1,
    }
    if shadow {
        ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &p.body_gl, &c.pose, c.world)
        ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.gls[.Sword], nil, sword)
    } else {
        ve.gl3d_pbr_draw_model(g.r, &g.pbr, &p.body_gl, &c.pose, c.world)
        ve.gl3d_pbr_draw_model(g.r, &g.pbr, &g.gls[.Sword], nil, sword)
    }
}

draw_people :: proc(g: ^Game, shadow: bool) {
    p, s := &g.people, &g.play.sim
    draw_person(g, &p.hero, HERO_CLOTH, shadow)
    for &f, i in s.foes {
        if i < len(p.raiders) && p.raiders[i].placed && person_seen(g, &f) { draw_person(g, &p.raiders[i], f.flash > 0 ? HIT_CLOTH : RAIDER_CLOTH, shadow) }
    }
}
