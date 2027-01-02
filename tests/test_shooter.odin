package voidengine_test

// Shooter controller (src/core/shooter.odin, shooter_json.odin,
// shooter_view.odin, cover3d.odin): recoil determinism, the spread
// distribution, damage falloff, the reload state machine (tactical, empty,
// cancel), burst and auto fire, switching, pickups, the JSON loader and its
// errors, the viewmodel motions, the shoulder camera against a wall, and
// cover found on test geometry (low and high walls, edges, vault).

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import engine "../src/core"

@(private = "file")
starter_db :: proc(t: ^testing.T) -> engine.Weapon_Db {
    db, errs := engine.weapon_db_parse(engine.WEAPONS_STARTER_JSON)
    testing.expectf(t, len(errs) == 0, "starter weapons: %v", errs)
    return db
}

@(private = "file")
DT :: f32(1) / 60

@(test)
test_shooter_json_loads_starter :: proc(t: ^testing.T) {
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    testing.expect_value(t, len(db.weapons), 5)
    r := &db.weapons[engine.weapon_find(&db, "rifle")]
    testing.expect_value(t, r.mode, engine.Weapon_Fire_Mode.Auto)
    testing.expect(t, abs(r.interval - 0.1) < 1e-5)
    testing.expect_value(t, len(r.recoil), 14)
    testing.expect_value(t, r.magazine, 30)
    s := &db.weapons[engine.weapon_find(&db, "shotgun")]
    testing.expect_value(t, s.pellets, 8)
    l := &db.weapons[engine.weapon_find(&db, "launcher")]
    testing.expect_value(t, l.delivery, engine.Weapon_Delivery.Projectile)
    testing.expect(t, abs(l.proj_speed - 28) < 1e-5)
}

@(test)
test_shooter_json_errors :: proc(t: ^testing.T) {
    bad := `{"format": "weapons", "version": 1, "weapons": [
      {"name": "a", "mode": "full", "rate": 600, "damage": 10, "magazine": 30, "spread": {"hipp": 1}},
      {"name": "a", "rate": 600, "damage": 10, "magazine": 30, "falloff": [40, 20, 0.5], "recoil": {"pattern": [[1, 2], [3]]}},
      {"name": "b", "rate": 0, "damage": 10}
    ]}`
    db, errs := engine.weapon_db_parse(bad)
    defer engine.weapon_db_destroy(&db)
    testing.expect_value(t, len(db.weapons), 0)
    all := strings.join(errs, "\n", context.temp_allocator)
    want := []string{
        `weapons[0].mode: unknown fire mode "full" (semi, auto, burst)`,
        `weapons[0].spread: unknown field "hipp"`,
        `weapons[1].name: "a" is used twice`,
        `weapons[1].falloff: the end (20) must not come before the start (40)`,
        `weapons[1].recoil.pattern[1]: expected [pitch, yaw]`,
        `weapons[2].rate: 0 is outside 1..3000`,
        `weapons[2]: missing "magazine"`,
    }
    for w in want { testing.expectf(t, strings.contains(all, w), "missing error %q in:\n%s", w, all) }
    _, e2 := engine.weapon_db_parse(`{"format": "abilities", "version": 2, "weapons": []}`)
    a2 := strings.join(e2, "\n", context.temp_allocator)
    testing.expect(t, strings.contains(a2, `file.format: expected "weapons"`))
    testing.expect(t, strings.contains(a2, "file.version: 2 is not supported"))
    testing.expect(t, strings.contains(a2, `"weapons" must list at least one weapon`))
}

// The same seed and inputs give bit-identical shots and recoil; the pattern
// climbs as authored; it recovers to zero after the trigger is let go.
@(test)
test_shooter_recoil_determinism :: proc(t: ^testing.T) {
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    rifle := engine.weapon_find(&db, "rifle")
    run :: proc(db: ^engine.Weapon_Db, def: int, seed: u64) -> (shots: [dynamic][2]f32, recoil: [dynamic][2]f32) {
        rig := engine.weapon_rig_make(seed)
        engine.weapon_rig_give(&rig, db, def, 0)
        for i in 0 ..< 100 {
            st := engine.weapon_rig_update(&rig, db, {trigger = i < 40, switch_to = -1, move = 0.3}, DT)
            for s in st.shots[:st.n] { append(&shots, [2]f32{s.yaw, s.pitch}) }
            append(&recoil, rig.recoil)
        }
        return
    }
    a, ra := run(&db, rifle, 7)
    b, rb := run(&db, rifle, 7)
    c, rc := run(&db, rifle, 8)
    defer { delete(a); delete(b); delete(c); delete(ra); delete(rb); delete(rc) }
    testing.expect_value(t, len(a), len(b))
    for i in 0 ..< len(a) { testing.expect(t, a[i] == b[i]) }
    for i in 0 ..< len(ra) { testing.expect(t, ra[i] == rb[i]) }
    differs := false
    for i in 0 ..< min(len(a), len(c)) { if a[i] != c[i] { differs = true } }
    testing.expect(t, differs) // a different seed: different spread
    // 40 steps at 600 rpm = 0.666 s: 7 rounds (one per 6 steps, the first at once)
    testing.expect_value(t, len(a), 7)
    // the view climbed while firing and came back after
    testing.expect(t, ra[38].x > 3)
    testing.expect(t, ra[len(ra) - 1].x < ra[38].x * 0.5)
    // the authored pattern: without recovery (delay longer than the burst) the
    // offset is the sum of the first n entries
    d := &db.weapons[rifle]
    d.recoil_delay = 10
    rig := engine.weapon_rig_make(1)
    engine.weapon_rig_give(&rig, &db, rifle, 0)
    sum: [2]f32
    fired := 0
    for _ in 0 ..< 30 {
        st := engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
        for k in 0 ..< st.n { _ = k; sum += d.recoil[min(fired, len(d.recoil) - 1)]; fired += 1 }
    }
    testing.expectf(t, linalg.length(rig.recoil - sum) < 1e-4, "recoil %v != pattern sum %v", rig.recoil, sum)
}

// Pellets fall uniformly over the spread disc: all inside the cone, the mean
// radius 2/3 of the cone, the centroid near the middle, and the four
// quadrants about even. Aiming tightens the cone; moving and jumping widen it.
@(test)
test_shooter_spread_distribution :: proc(t: ^testing.T) {
    rng := engine.rng_make(99)
    N :: 20000
    cone := f32(3)
    sum_r: f32
    c: [2]f32
    quad: [4]int
    for _ in 0 ..< N {
        o := engine.weapon_spread_sample(&rng, cone)
        r := linalg.length(o)
        testing.expect(t, r <= cone + 1e-4)
        sum_r += r
        c += o
        quad[(o.x >= 0 ? 1 : 0) + (o.y >= 0 ? 2 : 0)] += 1
    }
    mean := sum_r / N
    testing.expectf(t, abs(mean - cone * 2 / 3) < 0.03, "mean radius %v (want %v)", mean, cone * 2 / 3)
    testing.expect(t, linalg.length(c / N) < 0.05)
    for q in quad { testing.expectf(t, abs(f32(q) / N - 0.25) < 0.02, "quadrants %v", quad) }
    // the cone itself
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    d := &db.weapons[engine.weapon_find(&db, "rifle")]
    rig := engine.weapon_rig_make(1)
    hip := engine.weapon_spread(&rig, d, 0, false)
    move := engine.weapon_spread(&rig, d, 1, false)
    air := engine.weapon_spread(&rig, d, 0, true)
    rig.ads = 1
    ads := engine.weapon_spread(&rig, d, 0, false)
    testing.expect(t, abs(hip - d.spread_hip) < 1e-5 && abs(ads - d.spread_ads) < 1e-5)
    testing.expect(t, move > hip && air > hip && ads < hip)
    // a shot direction is the cone's angle off the aim
    dir := engine.weapon_shot_dir({0, 0, -1}, {0, 1, 0}, 2, 0)
    ang := math.to_degrees(math.acos(linalg.dot(dir, [3]f32{0, 0, -1})))
    testing.expect(t, abs(ang - 2) < 1e-3 && dir.x > 0) // yaw right is +x looking down -z
}

@(test)
test_shooter_damage_falloff :: proc(t: ^testing.T) {
    d := engine.weapon_def_default()
    d.damage, d.falloff_start, d.falloff_end, d.falloff_min, d.range = 30, 10, 30, 0.5, 50
    testing.expect_value(t, engine.weapon_damage_at(&d, 0), 30)
    testing.expect_value(t, engine.weapon_damage_at(&d, 10), 30)
    testing.expect(t, abs(engine.weapon_damage_at(&d, 20) - 22.5) < 1e-4)
    testing.expect_value(t, engine.weapon_damage_at(&d, 30), 15)
    testing.expect_value(t, engine.weapon_damage_at(&d, 45), 15)
    testing.expect_value(t, engine.weapon_damage_at(&d, 51), 0)
    prev := f32(1e9)
    for x := f32(0); x < 50; x += 0.5 {
        v := engine.weapon_damage_at(&d, x)
        testing.expect(t, v <= prev + 1e-5) // never rises with distance
        prev = v
    }
}

// Reload: tactical and empty times, ammo moved from the reserve, cancel by
// the trigger with rounds left, auto reload on empty, dry fire with nothing
// left, a switch cancels a reload.
@(test)
test_shooter_reload_state_machine :: proc(t: ^testing.T) {
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    p := engine.weapon_find(&db, "pistol")
    d := &db.weapons[p]
    rig := engine.weapon_rig_make(3)
    engine.weapon_rig_give(&rig, &db, p, 20)
    slot := engine.weapon_rig_slot(&rig)
    testing.expect_value(t, slot.mag, 12)
    // full: reload does nothing
    st := engine.weapon_rig_update(&rig, &db, {reload = true, switch_to = -1}, DT)
    testing.expect(t, .Reload_Start not_in st.events && rig.phase == .Ready)
    // fire 3 (semi: one per press)
    for _ in 0 ..< 3 {
        st = engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
        testing.expect(t, .Fire in st.events)
        for _ in 0 ..< 12 { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT) }
    }
    testing.expect_value(t, slot.mag, 9)
    // tactical reload: the short time, 3 rounds moved
    st = engine.weapon_rig_update(&rig, &db, {reload = true, switch_to = -1}, DT)
    testing.expect(t, .Reload_Start in st.events && rig.phase == .Reloading)
    testing.expect(t, abs(rig.phase_total - d.reload_s) < 1e-5)
    steps := 0
    for rig.phase == .Reloading && steps < 400 { st = engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT); steps += 1 }
    testing.expect(t, .Reload_Done in st.events)
    testing.expect(t, abs(f32(steps + 1) * DT - d.reload_s) < 2 * DT)
    testing.expect_value(t, slot.mag, 12)
    testing.expect_value(t, slot.reserve, 17)
    // cancel: fire 1, reload, pull the trigger mid-way: fires, no rounds moved
    engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    for _ in 0 ..< 12 { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT) }
    engine.weapon_rig_update(&rig, &db, {reload = true, switch_to = -1}, DT)
    for _ in 0 ..< 20 { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT) }
    st = engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    testing.expect(t, .Reload_Cancel in st.events && .Fire in st.events)
    testing.expect_value(t, slot.mag, 10)
    testing.expect_value(t, slot.reserve, 17)
    // empty the magazine: the last round starts the empty reload by itself
    for slot.mag > 0 {
        engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
        for _ in 0 ..< 12 { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT); if rig.phase == .Reloading { break } }
    }
    testing.expect(t, rig.phase == .Reloading)
    testing.expect(t, abs(rig.phase_total - d.reload_empty_s) < 1e-5)
    // the trigger cannot cancel an empty reload
    st = engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    testing.expect(t, .Reload_Cancel not_in st.events && rig.phase == .Reloading)
    for rig.phase == .Reloading { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT) }
    testing.expect_value(t, slot.mag, 12)
    testing.expect_value(t, slot.reserve, 5)
    // drain everything: dry fire with nothing left
    slot.mag, slot.reserve = 0, 0
    engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT)
    st = engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    testing.expect(t, .Dry_Fire in st.events && .Fire not_in st.events && rig.phase == .Ready)
    // a switch cancels a reload
    r := engine.weapon_find(&db, "rifle")
    engine.weapon_rig_give(&rig, &db, r, 60)
    slot.mag, slot.reserve = 3, 30
    engine.weapon_rig_update(&rig, &db, {reload = true, switch_to = -1}, DT)
    testing.expect(t, rig.phase == .Reloading)
    st = engine.weapon_rig_update(&rig, &db, {switch_to = 1}, DT)
    testing.expect(t, .Reload_Cancel in st.events && .Switch_Start in st.events)
    testing.expect_value(t, slot.mag, 3)
    for rig.phase == .Switching { st = engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT) }
    testing.expect(t, .Switch_Done in st.events)
    testing.expect_value(t, rig.current, 1)
    testing.expect_value(t, engine.weapon_rig_def(&rig, &db).name, "rifle")
}

@(test)
test_shooter_modes_and_pickups :: proc(t: ^testing.T) {
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    // burst: one press fires exactly three
    c := engine.weapon_find(&db, "carbine")
    rig := engine.weapon_rig_make(5)
    engine.weapon_rig_give(&rig, &db, c, 0)
    fired := 0
    for i in 0 ..< 60 {
        st := engine.weapon_rig_update(&rig, &db, {trigger = i < 50, switch_to = -1}, DT)
        fired += st.n
    }
    testing.expect_value(t, fired, 3)
    // shotgun: 8 pellets per round
    s := engine.weapon_find(&db, "shotgun")
    rig2 := engine.weapon_rig_make(5)
    engine.weapon_rig_give(&rig2, &db, s, 0)
    st := engine.weapon_rig_update(&rig2, &db, {trigger = true, switch_to = -1}, DT)
    testing.expect_value(t, st.n, 8)
    // aiming blends in over ads_time and narrows the FOV
    for _ in 0 ..< 30 { engine.weapon_rig_update(&rig2, &db, {ads = true, switch_to = -1}, DT) }
    testing.expect_value(t, rig2.ads, 1)
    fov := engine.weapon_fov(&rig2, &db, math.to_radians(f32(75)))
    testing.expect(t, abs(fov - math.to_radians(db.weapons[s].ads_fov)) < 1e-4)
    // pickups: a new weapon, then ammo up to the reserve, then nothing (stays)
    r := engine.weapon_find(&db, "rifle")
    picks := []engine.Weapon_Pickup{{pos = {1, 0, 0}, def = r, respawn_s = 5}, {pos = {1, 0, 0}, def = r, ammo = 500}, {pos = {9, 0, 0}, def = s}}
    taken := engine.weapon_pickups_update(picks, &rig2, &db, {0, 0, 0}, 1.5, DT)
    testing.expect_value(t, taken, u64(0b011))
    slot := &rig2.slots[engine.weapon_rig_find(&rig2, r)]
    testing.expect_value(t, slot.mag, 30)
    testing.expect_value(t, slot.reserve, db.weapons[r].reserve)
    testing.expect(t, !engine.weapon_pickup_available(&picks[0]))
    for _ in 0 ..< 301 { engine.weapon_pickups_update(picks, &rig2, &db, {50, 0, 0}, 1.5, DT) }
    testing.expect(t, engine.weapon_pickup_available(&picks[0])) // respawned after 5 s
    testing.expect(t, !engine.weapon_pickup_available(&picks[1])) // taken for good
    taken = engine.weapon_pickups_update(picks, &rig2, &db, {0, 0, 0}, 1.5, DT)
    testing.expect_value(t, taken, u64(0)) // full: it stays
}

@(test)
test_shooter_viewmodel_motion :: proc(t: ^testing.T) {
    db := starter_db(t)
    defer engine.weapon_db_destroy(&db)
    rig := engine.weapon_rig_make(1)
    engine.weapon_rig_give(&rig, &db, engine.weapon_find(&db, "rifle"), 60)
    vm := engine.viewmodel_default()
    for _ in 0 ..< 30 { engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT) }
    rest := vm.offset
    testing.expect(t, linalg.length(rest - vm.hip) < 1e-3)
    // a shot kicks it back (+z toward the eye)
    engine.weapon_rig_update(&rig, &db, {trigger = true, switch_to = -1}, DT)
    engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT)
    max_back: f32
    for _ in 0 ..< 10 {
        engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT)
        engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT)
        max_back = max(max_back, vm.offset.z - rest.z)
    }
    testing.expect(t, max_back > 0.01)
    for _ in 0 ..< 120 { engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT); engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT) }
    testing.expect(t, linalg.length(vm.offset - rest) < 2e-3) // settles back
    // turning right sways it left
    for _ in 0 ..< 10 { engine.viewmodel_update(&vm, &rig, &db, {0.03, 0}, 0, true, DT) }
    testing.expect(t, vm.offset.x < rest.x - 0.005)
    // aimed: the sights come to the centre
    for _ in 0 ..< 120 { engine.weapon_rig_update(&rig, &db, {ads = true, switch_to = -1}, DT); engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT) }
    testing.expect(t, abs(vm.offset.x - vm.aimed.x) < 2e-3)
    // reloading lowers it
    rig.slots[0].mag = 5
    engine.weapon_rig_update(&rig, &db, {reload = true, switch_to = -1}, DT)
    low := f32(0)
    for rig.phase == .Reloading {
        engine.weapon_rig_update(&rig, &db, {switch_to = -1}, DT)
        engine.viewmodel_update(&vm, &rig, &db, {}, 0, true, DT)
        low = min(low, vm.offset.y - vm.hip.y)
    }
    testing.expect(t, low < -0.05)
}

// A room: floor, a low wall (0.9 m, 4 m long) and a high wall (2.2 m, 3 m).
@(private = "file")
cover_world :: proc() -> (w: engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    box :: proc(tris: ^[dynamic]engine.R3D_Tri, lo, hi: [3]f32) {
        l, h := lo, hi
        v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
        faces := [5][4]int{{4, 7, 6, 5}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
        for f in faces {
            append(tris, engine.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], 0xffffffff), engine.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], 0xffffffff))
        }
    }
    box(&tris, {-20, -1, -20}, {20, 0, 20})
    box(&tris, {-2, 0, -0.2}, {2, 0.9, 0.2})   // low wall along x at z = 0
    box(&tris, {6, 0, -0.3}, {9, 2.2, 0.3})    // high wall along x at z = 0
    engine.r3d_world_add_mesh(&w, tris)
    return
}

@(test)
test_shooter_cover_detection :: proc(t: ^testing.T) {
    w := cover_world()
    defer engine.r3d_world_destroy(&w)
    // facing the low wall from z = 1 (looking down -z), 0.5 m right of its middle
    s, ok := engine.r3d_cover_probe(&w, 0xffffffff, {0.5, 0, 1}, {0, 0, -1})
    testing.expect(t, ok)
    testing.expectf(t, abs(s.height - 0.9) <= 0.1 + 1e-4, "low wall height %v", s.height)
    testing.expect(t, s.low && s.vault)
    testing.expect(t, linalg.length(s.normal - [3]f32{0, 0, 1}) < 1e-3)
    testing.expect(t, abs(s.point.z - 0.2) < 1e-3)
    // edges: 1.5 m to the right end (x = 2), 2.5 m to the left (x = -2)
    testing.expectf(t, abs(s.right - 1.5) <= 0.1 + 1e-4 && abs(s.left - 2.5) <= 0.1 + 1e-4, "edges left %v right %v", s.left, s.right)
    testing.expect(t, abs(s.thickness - 0.4) < 0.1)
    // the high wall: not low, no vault, edges from x = 7
    h, ok2 := engine.r3d_cover_probe(&w, 0xffffffff, {7, 0, 1}, {0, 0, -1})
    testing.expect(t, ok2 && !h.low && !h.vault)
    testing.expect(t, h.height >= 2.2 - 1e-4)
    testing.expectf(t, abs(h.right - 2) <= 0.1 + 1e-4 && abs(h.left - 1) <= 0.1 + 1e-4, "edges left %v right %v", h.left, h.right)
    // nothing in reach
    _, ok3 := engine.r3d_cover_probe(&w, 0xffffffff, {0, 0, 5}, {0, 0, -1})
    testing.expect(t, !ok3)
    // the state machine: take cover, slide right to the edge and stop there, peek, vault over
    k := engine.r3d_kcc_default()
    k.mask = 0xffffffff
    engine.r3d_kcc_place(&k, &w, {0.5, 0.1, 1})
    c: engine.R3D_Cover
    moved, ev := engine.r3d_cover_update(&c, &k, &w, 0xffffffff, {take = true, facing = {0, 0, -1}}, DT)
    testing.expect(t, moved && .Entered in ev && c.phase == .In)
    for _ in 0 ..< 240 { engine.r3d_cover_update(&c, &k, &w, 0xffffffff, {move = {1, 0}, facing = {0, 0, -1}}, DT) }
    testing.expectf(t, abs(k.pos.x - 2) < 0.1, "slid to x %v (edge at 2)", k.pos.x)
    testing.expect(t, k.pos.z > 0.2 + k.radius - 0.02 && k.pos.z < 0.9)
    for _ in 0 ..< 30 { engine.r3d_cover_update(&c, &k, &w, 0xffffffff, {aim = true, facing = {0, 0, -1}}, DT) }
    testing.expect(t, c.phase == .Peek && c.peek == 1)
    testing.expect(t, engine.r3d_cover_eye_height(&c, 1.6) > 0.9) // over the low wall
    _, ev = engine.r3d_cover_update(&c, &k, &w, 0xffffffff, {vault = true, facing = {0, 0, -1}}, DT)
    testing.expect(t, .Vaulted in ev)
    for i := 0; i < 60 && c.phase == .Vault; i += 1 { engine.r3d_cover_update(&c, &k, &w, 0xffffffff, {}, DT) }
    testing.expectf(t, c.phase == .None && k.pos.z < -0.2 - k.radius + 0.05, "after the vault at %v", k.pos)
}

@(test)
test_shooter_shoulder_camera :: proc(t: ^testing.T) {
    w := cover_world()
    defer engine.r3d_world_destroy(&w)
    rig := engine.r3d_shoulder_rig_default()
    cam: engine.R3D_Camera
    // open ground: the full boom, right shoulder
    rig.yaw = 0 // looking down -z
    pivot := engine.r3d_shoulder_rig_apply(&rig, &cam, &w, 0xffffffff, {0, 0, 10}, false, DT)
    d := linalg.length(cam.position - pivot)
    testing.expect(t, abs(d - math.sqrt(rig.distance * rig.distance + rig.shoulder * rig.shoulder)) < 0.02)
    testing.expect(t, cam.position.x > 0.4) // right shoulder is +x looking down -z
    // backed against the high wall (the camera would end inside it): pulled in, outside the wall
    rig2 := engine.r3d_shoulder_rig_default()
    rig2.yaw = math.PI // looking down +z, the wall behind
    engine.r3d_shoulder_rig_apply(&rig2, &cam, &w, 0xffffffff, {7.5, 0, 1.2}, false, DT)
    testing.expectf(t, cam.position.z > 0.3 + rig2.radius - 0.03, "camera at %v inside the wall", cam.position)
    // swap shoulders: eases to the other side
    engine.r3d_shoulder_rig_swap(&rig)
    for _ in 0 ..< 60 { engine.r3d_shoulder_rig_apply(&rig, &cam, &w, 0xffffffff, {0, 0, 10}, false, DT) }
    testing.expect(t, cam.position.x < -0.4)
    // aiming comes in and narrows the FOV
    for _ in 0 ..< 60 { engine.r3d_shoulder_rig_apply(&rig, &cam, &w, 0xffffffff, {0, 0, 10}, true, DT) }
    testing.expect(t, abs(cam.fov_y - rig.aim_fov) < 1e-4)
    testing.expect(t, linalg.length(cam.position - ([3]f32{0, rig.pivot_height, 10})) < 1.6)
}
