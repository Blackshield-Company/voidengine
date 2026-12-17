package dusk_chapel

// --showcase DIR: the fight with the guardian played by a scripted player
// (input only, through the same Sim_Input as the keyboard) with the play
// camera and HUD, one simulation step per frame, every frame saved as
// DIR/f_NNNNN.ppm. The player walks up and fences with the guardian (the
// engine's duel brain: blocks, parries, ripostes; both sides parry and
// riposte at least once, with their telegraphs) until it falls; the run ends a few
// seconds after its death with a RAGDOLL line (exit 1 when it fails).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import ve "voidengine:core"

SHOWCASE_AFTER_S :: f32(5)        // seconds kept after the guardian falls
SHOWCASE_MAX_FRAMES :: 60 * 45

Showcase_Bot :: struct {
    fence:       ve.Duel_Brain,
    fencing:     bool,
    blocks, hits_taken, hits_given: int,
    parries, glances: int,
    foe_down:    int,  // frame of the guardian's death (0: standing)
    ok:          bool,
}

// A careful fencer (the engine's duel brain): reads most blows, parries some
// and ripostes, attacks the side the guardian's guard leaves open.
SHOWCASE_SKILL, SHOWCASE_PARRY, SHOWCASE_AGGRESSION :: f32(0.85), f32(0.35), f32(0.9)
SHOWCASE_SEED :: u64(7) // a bout of about 23 s: the guardian parries (5.3 s) and ripostes, blocks, the player parries and ripostes too

showcase_input :: proc(s: ^Sim, b: ^Showcase_Bot) -> (in_: Sim_Input) {
    p, foe := &s.player, &s.foe
    // the camera follows from behind and to the right (the fight in profile), turned at the Q/E rate
    want := camera_behind(p.facing) + 1.0
    in_.cam_turn = clamp(ve.r3d_wrap_pi(want - s.yaw), -1.2 * STEP, 1.2 * STEP)
    if p.hp.dead || foe.hp.dead { return } // stands over the fallen guardian
    if !b.fencing { b.fence = ve.duel_brain_make(SHOWCASE_SEED, SHOWCASE_SKILL, SHOWCASE_PARRY, SHOWCASE_AGGRESSION); b.fencing = true }
    to := foe.body.pos - p.body.pos
    dist := linalg.length(to.xz)
    if dist > 2.4 {
        in_.move_world = {to.x, 0, to.z}
        in_.run = dist > 5
        return
    }
    it := ve.duel_brain_step(&b.fence, &p.duel, &foe.duel, dist, STEP)
    in_.attack, in_.attack_dir = it.attack, it.dir
    in_.guard, in_.guard_side = it.guard, it.side
    if abs(it.advance) > 0.01 && dist > 1e-3 { in_.move_world = [3]f32{to.x, 0, to.z} / dist * it.advance }
    return
}

// After a frame is drawn: save it, count what happened, decide when to stop.
showcase_frame :: proc(g: ^Game) -> bool {
    s := &g.sim
    b := &g.sc
    if g.frames == 1 { os.make_directory(g.showcase) }
    save_ppm(g.r, fmt.tprintf("%s/f_%05d.ppm", g.showcase, g.frames - 1))
    duel_ev := s.events & {.Hit_Foe, .Hit_Player, .Blocked, .Foe_Blocked, .Parried, .Foe_Parried, .Guard_Broken, .Glance, .Swing, .Foe_Swing}
    if duel_ev != {} { fmt.printfln("SCEV frame=%d t=%.2f %v", g.frames - 1, f32(g.frames - 1) * STEP, duel_ev) }
    if .Blocked in s.events || .Parried in s.events { b.blocks += 1 }
    if .Parried in s.events { b.parries += 1 }
    if .Glance in s.events { b.glances += 1 }
    if .Hit_Player in s.events { b.hits_taken += 1 }
    if .Hit_Foe in s.events { b.hits_given += 1 }
    if s.foe.hp.dead && b.foe_down == 0 { b.foe_down = g.frames }
    done := b.foe_down > 0 && f32(g.frames - b.foe_down) * STEP >= SHOWCASE_AFTER_S
    if !done && g.frames < SHOWCASE_MAX_FRAMES { return true }
    r := &g.foe.rag
    b.ok = b.foe_down > 0 && b.blocks > 0 && b.hits_given >= 3 && s.foe.duel.parries >= 1 && s.foe.duel.ripostes >= 1 && r.died && r.settle_s > 0 && r.worst_socket < 0.06 && r.lowest > -0.08 && s.deaths == 0
    fmt.printfln("RAGDOLL dusk_chapel frames=%d guardian_down=%.2fs blows=%d taken=%d blocked=%d reactions=%d/%d settle=%.2fs worst_socket=%.3fm lowest=%.3fm %s",
        g.frames, f32(b.foe_down) * STEP, b.hits_given, b.hits_taken, b.blocks, g.foe.rag.hits, g.hero.rag.hits, r.settle_s, r.worst_socket, r.lowest, b.ok ? "OK" : "FAIL")
    pd, fd := &s.player.duel, &s.foe.duel
    fmt.printfln("DUEL dusk_chapel blows=%d/%d hits=%d/%d glances=%d/%d blocks=%d/%d parries=%d/%d ripostes=%d/%d breaks=%d/%d (player/guardian)",
        pd.blows, fd.blows, fd.hits, pd.hits, fd.glances, pd.glances, pd.blocks, fd.blocks, pd.parries, fd.parries, pd.ripostes, fd.ripostes, pd.breaks, fd.breaks)
    for k, i in ([2]^Knight{g.hero, g.foe}) {
        fmt.printfln("CONTACT dusk_chapel %s blade_contact_frames=%d max_depth_before=%.3fm after=%.3fm", i == 0 ? "hero" : "guardian", k.fx.contact_frames, k.fx.max_pen_in, k.fx.max_pen_out)
    }
    return false
}

// The showcase camera (replaces the play camera's view in --showcase only):
// the two fighters in profile, from the side the sun lights, a little behind
// the player, close enough to read the blows. Smoothed so it drifts with the
// fight instead of cutting.
@(private="file")
sc_eye, sc_look: [3]f32
@(private="file")
sc_cam_on: bool

showcase_camera :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    p := s.player.body.pos
    f := s.foe.body.pos
    axis := f - p
    axis.y = 0
    dist := linalg.length(axis)
    // walking up: behind the player toward the guardian; then the fight in profile
    if dist < 1e-3 { axis = {0, 0, 1} } else { axis /= dist }
    n := [3]f32{axis.z, 0, -axis.x}
    to_sun := -g.look.sun_direction
    if linalg.dot(n, [3]f32{to_sun.x, 0, to_sun.z}) < 0 { n = -n }
    mid := dist < 6 ? (p + f) * 0.5 : p + axis * 2.5
    span := clamp(dist, 1.5, 6)
    eye := mid + n * (1.75 + span * 0.4) - axis * 0.6 + {0, 1.45, 0}
    look := mid + {0, 1.15, 0}
    k := 1 - math.exp(-dt * 3)
    if !sc_cam_on { sc_eye, sc_look, sc_cam_on = eye, look, true }
    sc_eye += (eye - sc_eye) * k
    sc_look += (look - sc_look) * k
    g.cam.position = sc_eye
    d := linalg.normalize(sc_look - sc_eye)
    g.cam.yaw = math.atan2(d.x, -d.z)
    g.cam.pitch = math.asin(clamp(d.y, -1, 1))
}
