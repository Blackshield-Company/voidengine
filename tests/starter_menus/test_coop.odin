package voidengine_test

// The co-op starter (examples/coop): waves through the gates, shots, the
// lantern, downs, revives and bleeding out, the input on the wire with the
// predicted dash, and whole matches over loopback UDP with three headless
// clients against the listen server (the good team wins with an exact
// prediction after the quiet phase, an idle player costs the team the
// match); the couch session takes a second local player's input.

import "core:testing"
import co "../../examples/coop"

@(test)
test_coop_waves_and_lantern :: proc(t: ^testing.T) {
    w: co.World
    co.world_init(&w, 5, co.SEATS)
    defer co.world_destroy(&w)
    testing.expect(t, co.world_check(&w) == "", co.world_check(&w))
    ins: [co.MAX_PLAYERS]co.Player_Input
    for k := 0; k < 10 * co.HZ && w.wave == 0; k += 1 { co.world_step(&w, ins[:]) }
    testing.expect_value(t, w.wave, 1)
    for _ in 0 ..< 2 * co.HZ { co.world_step(&w, ins[:]) }
    testing.expect(t, len(w.enemies) > 0, "creatures come through the gates")
    for &e in w.enemies { testing.expect(t, int(e.gate) < co.SEATS, "only the players' gates are open") }
    // a shot: the nearest creature in reach takes the damage
    e := &w.enemies[0]
    p := &w.players[int(e.gate)]
    p.pos = e.pos + {2, 0}
    hp := e.hp
    ins[int(e.gate)].shoot = true
    co.world_step(&w, ins[:])
    ins = {}
    testing.expect(t, w.enemies[0].hp < hp, "the shot hits")
    // nobody shoots: the lantern takes the hits
    for k := 0; k < 120 * co.HZ && !w.over; k += 1 { co.world_step(&w, ins[:]); if k % 60 == 0 { testing.expect(t, co.world_check(&w) == "") } }
    testing.expect(t, w.over && !w.won, "an idle team loses")
    testing.expect(t, w.lantern < co.LANTERN_HP)
}

@(test)
test_coop_down_revive_bleed :: proc(t: ^testing.T) {
    w: co.World
    co.world_init(&w, 6, co.SEATS)
    defer co.world_destroy(&w)
    w.break_t = 1000 // no waves
    ins: [co.MAX_PLAYERS]co.Player_Input
    a, b := &w.players[0], &w.players[1]
    co.hurt_player(&w, 0, 999)
    testing.expect(t, a.down && a.hp == 0 && a.downs == 1)
    // a teammate by them for two seconds: back up at half health
    b.pos = a.pos + {1, 0}
    for k := 0; k < 3 * co.HZ && a.down; k += 1 { co.world_step(&w, ins[:]) }
    testing.expect(t, !a.down && co.player_up(a))
    testing.expect_value(t, a.hp, co.PLAYER_HP * 0.5)
    testing.expect_value(t, b.revives, 1)
    // alone: bleeds out, back at the next wave
    co.hurt_player(&w, 0, 999)
    b.pos = a.pos + {10, 0}
    for k := 0; k < 25 * co.HZ && a.down; k += 1 { co.world_step(&w, ins[:]) }
    testing.expect(t, a.dead && !a.down)
    w.break_t = 0.01
    co.world_step(&w, ins[:])
    testing.expect(t, co.player_up(a) && a.hp == co.PLAYER_HP)
    // everyone down at once: the team loses
    for i in 0 ..< co.SEATS { co.hurt_player(&w, i, 999) }
    co.world_step(&w, ins[:])
    testing.expect(t, w.over && !w.won)
}

@(test)
test_coop_wire_and_dash :: proc(t: ^testing.T) {
    in_ := co.Player_Input{move = {-0.5, 1}, shoot = true, dash = true}
    out := co.input_decode(co.input_encode(in_))
    testing.expect(t, abs(out.move.x + 0.5) < 1e-3 && abs(out.move.y - 1) < 1e-3)
    testing.expect(t, out.shoot && out.dash)
    // the shared movement rule: a dash is three times the walk, then a cooldown
    dt, cd: f32
    p := co.player_move({10, 10}, &dt, &cd, {move = {1, 0}, dash = true})
    testing.expect(t, abs(p.x - (10 + co.SPEED * co.DASH_SPEED * co.DT)) < 1e-4)
    testing.expect(t, cd > co.DASH_COOL - 0.1)
    q := co.player_move(p, &dt, &cd, {move = {1, 0}, dash = true})
    testing.expect(t, cd < co.DASH_COOL, "no second dash during the cooldown")
    _ = q
    testing.expect_value(t, co.player_move({1.05, 10}, &dt, &cd, {move = {-1, 0}}).x, f32(1))
}

@(test)
test_coop_online_matches :: proc(t: ^testing.T) {
    good := co.match_run(21, .Good, co.CHECK_COND)
    testing.expect(t, good.ok, good.why)
    testing.expect_value(t, good.joined, co.SEATS)
    testing.expect(t, good.won, "the good team wins")
    testing.expect(t, good.exact, "prediction == server after the quiet phase")
    testing.expect_value(t, good.rejected, 0)
    testing.expect_value(t, good.unsent, 0)
    testing.expect(t, good.interp_delay > 0.05, "interpolation runs behind")
    bad := co.match_run(21, .Idle, co.CHECK_COND, quiet_at = 0)
    testing.expect(t, bad.ok, bad.why)
    testing.expect(t, bad.over && !bad.won, "an idle player costs the team the match")
}

@(test)
test_coop_couch_session :: proc(t: ^testing.T) {
    p := new(co.Session)
    defer free(p)
    defer co.session_destroy(p)
    testing.expect(t, co.session_init(p, 3, false, couch = true))
    testing.expect(t, !p.o.clients[0].pilot && !p.o.clients[1].pilot && p.o.clients[2].pilot, "two local players and a bot client")
}
