package dusk_chapel

// --showcase DIR: the fight with the guardian played by a scripted player
// (input only, through the same Sim_Input as the keyboard) with the play
// camera and HUD, one simulation step per frame, every frame saved as
// DIR/f_NNNNN.ppm. The player walks up, trades blows, raises the guard on
// every other swing of the guardian and cuts it down; the run ends a few
// seconds after its death with a RAGDOLL line (exit 1 when it fails).

import "core:fmt"
import "core:math/linalg"
import "core:os"
import ve "voidengine:core"

SHOWCASE_AFTER_S :: f32(5)        // seconds kept after the guardian falls
SHOWCASE_MAX_FRAMES :: 60 * 45

Showcase_Bot :: struct {
    attack_mode: bool, // swinging (else: guard up, waiting for a blow to catch)
    blows_left:  int,  // landed blows before guarding again
    blocks, hits_taken, hits_given: int,
    foe_down:    int,  // frame of the guardian's death (0: standing)
    ok:          bool,
}

// Guard until a blow is caught, land two, guard again: what a careful player does.
showcase_input :: proc(s: ^Sim, b: ^Showcase_Bot) -> (in_: Sim_Input) {
    p, foe := &s.player, &s.foe
    // the camera follows from behind and to the right (the fight in profile), turned at the Q/E rate
    want := camera_behind(p.facing) + 1.0
    in_.cam_turn = clamp(ve.r3d_wrap_pi(want - s.yaw), -1.2 * STEP, 1.2 * STEP)
    if p.hp.dead || foe.hp.dead { return } // stands over the fallen guardian
    if .Blocked in s.events { b.attack_mode, b.blows_left = true, 2 }
    if .Hit_Foe in s.events && b.attack_mode {
        b.blows_left -= 1
        if b.blows_left <= 0 { b.attack_mode = false }
    }
    to := foe.body.pos - p.body.pos
    dist := linalg.length(to.xz)
    if !b.attack_mode && dist < 3.2 { in_.guard = true; return }
    if dist > 1.4 {
        in_.move_world = {to.x, 0, to.z}
        in_.run = dist > 5
        return
    }
    in_.attack = b.attack_mode
    return
}

// After a frame is drawn: save it, count what happened, decide when to stop.
showcase_frame :: proc(g: ^Game) -> bool {
    s := &g.sim
    b := &g.sc
    if g.frames == 1 { os.make_directory(g.showcase) }
    save_ppm(g.r, fmt.tprintf("%s/f_%05d.ppm", g.showcase, g.frames - 1))
    if .Blocked in s.events { b.blocks += 1 }
    if .Hit_Player in s.events { b.hits_taken += 1 }
    if .Hit_Foe in s.events { b.hits_given += 1 }
    if s.foe.hp.dead && b.foe_down == 0 { b.foe_down = g.frames }
    done := b.foe_down > 0 && f32(g.frames - b.foe_down) * STEP >= SHOWCASE_AFTER_S
    if !done && g.frames < SHOWCASE_MAX_FRAMES { return true }
    r := &g.foe.rag
    b.ok = b.foe_down > 0 && b.blocks > 0 && b.hits_given >= 3 && r.died && r.settle_s > 0 && r.worst_socket < 0.06 && r.lowest > -0.08 && s.deaths == 0
    fmt.printfln("RAGDOLL dusk_chapel frames=%d guardian_down=%.2fs blows=%d taken=%d blocked=%d reactions=%d/%d settle=%.2fs worst_socket=%.3fm lowest=%.3fm %s",
        g.frames, f32(b.foe_down) * STEP, b.hits_given, b.hits_taken, b.blocks, g.foe.rag.hits, g.hero.rag.hits, r.settle_s, r.worst_socket, r.lowest, b.ok ? "OK" : "FAIL")
    return false
}
