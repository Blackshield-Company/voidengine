package voidengine_test

// The farming starter (examples/farm): the crop rules (till, plant, water,
// a day of growth per watered night, three dry days kill a crop, a crop out
// of its season withers, regrowing crops, rain waters the field), shipping,
// passing out, the goal and the winter deadline, a save round trip, and a
// seeded farm played by the pilot through input frames is identical on a
// rerun.

import "core:testing"
import ve "voidengine:core"
import farm "../../examples/farm"

@(private = "file")
calm_farm :: proc(w: ^farm.World, seed: u64) {
    farm.world_init(w, seed)
    ve.env_weather_force(&w.env.weather, .Clear, 0, 10_000) // no rain unless a test asks
    w.rain_h = 0
    w.pos, w.face = {farm.FIELD_X0, farm.FIELD_Y0}, {0, 1} // a field cell, facing more field
}

@(test)
test_farm_crop_growth :: proc(t: ^testing.T) {
    w: farm.World
    calm_farm(&w, 3)
    defer farm.world_destroy(&w)
    i := farm.idx(w.pos)
    testing.expect(t, farm.use(&w), "till")
    testing.expect(t, w.plots[i].tilled && w.energy == farm.ENERGY_MAX - 2)
    testing.expect(t, !farm.use(&w), "no seed packet: nothing to plant")
    w.selected = .Turnip
    w.seeds[.Turnip] = 1
    testing.expect(t, farm.use(&w), "plant")
    testing.expect(t, w.plots[i].crop == .Turnip && w.seeds[.Turnip] == 0)
    testing.expect(t, farm.use(&w), "water")
    testing.expect(t, w.plots[i].watered && w.can == farm.CAN_MAX - 1)
    farm.sleep(&w, false)
    testing.expect_value(t, int(w.plots[i].age), 1)
    testing.expect(t, !w.plots[i].watered, "watering lasts one day")
    farm.sleep(&w, false) // dry night: no growth
    testing.expect(t, w.plots[i].age == 1 && w.plots[i].dry == 1)
    for _ in 0 ..< 2 {
        w.pos = {farm.FIELD_X0, farm.FIELD_Y0}
        testing.expect(t, farm.use(&w), "water")
        farm.sleep(&w, false)
    }
    testing.expect(t, farm.crop_ripe(w.plots[i]), "a turnip ripens after three watered nights")
    w.pos = {farm.FIELD_X0, farm.FIELD_Y0}
    testing.expect(t, farm.use(&w), "harvest")
    testing.expect(t, w.carried[.Turnip] == 1 && w.plots[i].crop == .None && w.plots[i].tilled)
    // ship at the bin: sold overnight
    w.pos, w.face = farm.BIN_POS + {0, 1}, {0, -1}
    gold := w.gold
    testing.expect(t, farm.use(&w), "ship")
    testing.expect(t, w.bin[.Turnip] == 1 && w.carried[.Turnip] == 0)
    farm.sleep(&w, false)
    testing.expect_value(t, w.gold, gold + farm.CROPS[.Turnip].sell)
    testing.expect_value(t, w.shipped, 1)
    testing.expect_value(t, farm.world_check(&w), "")
}

@(test)
test_farm_dry_season_regrow_rain :: proc(t: ^testing.T) {
    plant :: proc(w: ^farm.World, c: farm.Crop) -> int {
        i := farm.idx(w.pos)
        w.plots[i] = {tilled = true}
        w.selected = c
        w.seeds[c] += 1
        farm.use(w)
        return i
    }
    {
        // three dry nights kill a crop; a dead crop is cleared back to soil
        w: farm.World
        calm_farm(&w, 4)
        defer farm.world_destroy(&w)
        i := plant(&w, .Turnip)
        for _ in 0 ..< 3 { farm.sleep(&w, false) }
        testing.expect(t, w.plots[i].dead, "dead after three dry days")
        w.pos = {farm.FIELD_X0, farm.FIELD_Y0}
        testing.expect(t, farm.use(&w), "clear")
        testing.expect(t, w.plots[i] == farm.Plot{tilled = true})
    }
    {
        // a spring crop withers when summer comes
        w: farm.World
        calm_farm(&w, 5)
        defer farm.world_destroy(&w)
        w.day = 6
        ve.env_clock_set(&w.env.clock, 6, 8)
        i := plant(&w, .Potato)
        farm.use(&w) // water
        farm.sleep(&w, false)
        testing.expect(t, ve.env_date(w.env.clock).season == .Summer)
        testing.expect(t, w.plots[i].dead, "out of season")
        // the stall sells only seeds in season
        w.pos, w.face = farm.SHOP_POS + {0, 1}, {0, -1}
        w.selected = .Potato
        testing.expect(t, !farm.use(&w), "no potatoes in summer")
        w.selected = .Tomato
        testing.expect(t, farm.use(&w) && w.seeds[.Tomato] == 1, "tomatoes in summer")
    }
    {
        // a regrowing crop goes back a few days after a harvest
        w: farm.World
        calm_farm(&w, 6)
        defer farm.world_destroy(&w)
        w.day = 7
        ve.env_clock_set(&w.env.clock, 7, 8)
        i := plant(&w, .Tomato)
        w.plots[i].age = u8(farm.CROPS[.Tomato].days)
        testing.expect(t, farm.use(&w), "harvest")
        testing.expect_value(t, int(w.plots[i].age), farm.CROPS[.Tomato].days - farm.CROPS[.Tomato].regrow)
        testing.expect(t, w.plots[i].crop == .Tomato)
    }
    {
        // rain waters every crop
        w: farm.World
        calm_farm(&w, 7)
        defer farm.world_destroy(&w)
        i := plant(&w, .Turnip)
        testing.expect(t, !w.plots[i].watered)
        ve.env_weather_force(&w.env.weather, .Rain, 0, 10)
        for _ in 0 ..< 60 * farm.HOUR_SECONDS { farm.world_tick(&w) } // an hour of rain
        testing.expect(t, w.plots[i].watered, "rain watered the crop")
        testing.expect(t, w.rain_h >= 0.5)
    }
}

@(test)
test_farm_goal_deadline_and_save :: proc(t: ^testing.T) {
    {
        w: farm.World
        calm_farm(&w, 8)
        defer farm.world_destroy(&w)
        w.gold = farm.GOAL - 10
        w.bin[.Turnip] = 1
        farm.sleep(&w, false)
        testing.expect(t, w.over && w.won, "the goal reached by a morning wins")
    }
    {
        w: farm.World
        calm_farm(&w, 8)
        defer farm.world_destroy(&w)
        w.day = farm.FARM_DAYS - 1
        ve.env_clock_set(&w.env.clock, farm.FARM_DAYS - 1, 20)
        farm.sleep(&w, false)
        testing.expect(t, w.over && !w.won, "the first morning of winter loses")
        testing.expect_value(t, w.end_kind, "winter came")
    }
    {
        // staying up past 02:00: passed out, a tenth of the gold gone
        w: farm.World
        calm_farm(&w, 9)
        defer farm.world_destroy(&w)
        w.gold = 1000
        ve.env_clock_set(&w.env.clock, w.day + 1, 1.99)
        for _ in 0 ..< 10 { farm.world_tick(&w) }
        testing.expect(t, w.passed_out == 1 && w.gold == 900 && w.day == 1 && w.energy == farm.ENERGY_MAX / 2)
        testing.expect_value(t, farm.world_check(&w), "")
    }
    {
        // a save mid-farm loads back to the same world and plays on the same
        a: farm.World
        farm.world_init(&a, 10)
        defer farm.world_destroy(&a)
        ps: farm.Pilot
        defer farm.pilot_destroy(&ps)
        farm.play_to(&a, &ps, 4, 7)
        for ps.head < len(ps.queue) { farm.sim_apply(&a, farm.good_pilot(&a, &ps)) }
        blob := farm.world_encode(&a, context.temp_allocator)
        b: farm.World
        defer farm.world_destroy(&b)
        testing.expect(t, farm.world_decode(&b, blob), "decodes")
        testing.expect_value(t, farm.world_hash(&b), farm.world_hash(&a))
        farm.autoplay(&a, true)
        farm.autoplay(&b, true)
        testing.expect(t, a.over && a.won, "the pilot wins")
        testing.expect_value(t, farm.world_hash(&b), farm.world_hash(&a))
        bad := blob[:len(blob) - 3]
        c: farm.World
        defer farm.world_destroy(&c)
        testing.expect(t, !farm.world_decode(&c, bad), "a cut save is refused")
    }
}

@(test)
test_farm_seeded_farm_deterministic :: proc(t: ^testing.T) {
    run :: proc(seed: u64) -> (hash: u64, won: bool) {
        w: farm.World
        farm.world_init(&w, seed)
        defer farm.world_destroy(&w)
        _, why := farm.autoplay(&w, true)
        if why != "" { return 0, false }
        return farm.world_hash(&w), w.won
    }
    a, wa := run(11)
    b, _ := run(11)
    c, _ := run(12)
    testing.expect(t, wa, "the pilot wins seed 11")
    testing.expect_value(t, a, b)
    testing.expect(t, a != c, "another seed plays another farm")
}
