package voidengine_test

// The voxel starter (examples/beacon_isle): digging takes the block's
// hardness and fills the bag, placing a crystal high enough lights the
// beacon, standing on magma burns and the night cold spares the hero near a
// lamp; the pilots win and lose and reruns are identical; the island saves to
// a temp folder and loads back block for block; whole rounds play through the
// game's own bindings.

import "core:testing"
import bi "../../examples/beacon_isle"
import testutil "../testutil"
import ve "voidengine:core"

@(test)
test_beacon_isle_dig_place_and_harm :: proc(t: ^testing.T) {
    s := new(bi.Sim)
    defer free(s)
    bi.sim_init(s, 5)
    defer bi.sim_destroy(s)
    // look straight down and dig: the grass under the feet comes out after its hardness
    under := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, -0.05, 0})
    testing.expect(t, bi.block_at(s, under) != .Air, "ground under the spawn")
    s.pitch = -1.55
    dirt := s.bag[.Dirt]
    steps := 0
    for steps < 120 && s.dug == 0 { bi.sim_step(s, {dig = true}); steps += 1 }
    testing.expect_value(t, s.dug, 1)
    testing.expect(t, steps >= int(bi.BLOCKS[.Grass].hardness * 60) - 1, "digging takes the block's hardness")
    testing.expect_value(t, s.bag[.Dirt], dirt + 1)
    // a crystal placed high lights the beacon
    s.bag[.Crystal] = 1
    s.slot = 4
    top := [3]i32{under.x, bi.BEACON_Y, under.z}
    ve.vox_set(&s.vw, top, u8(bi.Block.Stone))
    s.kcc.pos = ve.vox_voxel_pos(&s.vw, top) + {0.5, 1.02, 0.5}
    ve.r3d_kcc_place(&s.kcc, &s.col, s.kcc.pos)
    s.pitch, s.yaw = -1.0, 0 // forward is -z: the top of the block in front
    ve.vox_set(&s.vw, top + {0, 0, -1}, u8(bi.Block.Stone)) // something to place on, in front
    s.kcc.vel = {}
    bi.sim_step(s, {})
    testing.expect(t, s.target.hit, "a block under the crosshair")
    bi.sim_step(s, {place = true})
    testing.expect_value(t, s.outcome, ve.Game_Outcome.Win)
    testing.expect(t, s.beacon.y >= bi.BEACON_Y, "the beacon is high enough")
}

@(test)
test_beacon_isle_night_and_magma :: proc(t: ^testing.T) {
    s := new(bi.Sim)
    defer free(s)
    bi.sim_init(s, 6)
    defer bi.sim_destroy(s)
    // night: the cold hurts away from lamps, not beside one
    s.clock.hour = 21
    hp := s.hp
    for _ in 0 ..< 60 { bi.sim_step(s, {}) }
    testing.expect(t, s.hp < hp - 1, "the night cold hurts")
    feet := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, 0.02, 0})
    lamp := feet + {2, 0, 0}
    ve.vox_set(&s.vw, lamp, u8(bi.Block.Lamp))
    append(&s.lamps, lamp)
    hp = s.hp
    for _ in 0 ..< 60 { bi.sim_step(s, {}) }
    testing.expect_value(t, s.hp, hp)
    // magma under the feet burns to death
    under := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, -0.05, 0})
    ve.vox_set(&s.vw, under, u8(bi.Block.Magma))
    for _ in 0 ..< 600 { bi.sim_step(s, {}); if s.outcome != .None { break } }
    testing.expect_value(t, s.outcome, ve.Game_Outcome.Lose)
    testing.expect_value(t, s.why, "burned in the magma")
}

@(test)
test_beacon_isle_pilots_and_save :: proc(t: ^testing.T) {
    a := bi.play_run(1, true)
    b := bi.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot lit the beacon (%v %s at %v s)", a.outcome, a.why, a.time)
    testing.expect_value(t, a.hash, b.hash)
    bad := bi.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose && bad.why == "burned in the magma", "the bad pilot burned")
    dir := testutil.test_tmpdir(t, "beacon_isle_world")
    c := bi.world_check(2, dir)
    testing.expect(t, c.ok, c.why)
}

@(test)
test_beacon_isle_input_check :: proc(t: ^testing.T) {
    c := bi.input_check(3)
    testing.expect(t, c.ok, c.why)
}
