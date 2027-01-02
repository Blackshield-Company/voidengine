package voidengine_test

// The city starter (examples/city): tools cost what they say and refuse what
// they cannot do, only lots by a road that reaches the highway grow, a
// walker's path stays on the roads, the good pilot reaches the goal and the
// bad one goes bankrupt, a rerun is identical, the scripted input check
// passes.

import "core:testing"
import ct "../../examples/city"

@(test)
test_city_tools_and_growth :: proc(t: ^testing.T) {
    s: ct.Sim
    ct.sim_init(&s, 3)
    defer ct.sim_destroy(&s)
    y := ct.ENTRANCE.y
    // a road on from the highway (grass or woods: woods cost extra)
    x := 3
    m := s.money
    cost, ok0 := ct.tool_cost(&s, x, y, .Road)
    testing.expect(t, ok0 && cost >= ct.TOOL_COST[.Road], "a road can go east of the highway")
    testing.expect(t, ct.apply_tool(&s, x, y, .Road), "a road east of the highway")
    testing.expect_value(t, s.money, m - cost)
    testing.expect(t, !ct.apply_tool(&s, x, y, .House), "no homes on a road")
    testing.expect(t, ct.apply_tool(&s, x, y + 1, .House), "homes by the road")
    // a lot far from any road
    far := [2]int{ct.W - 2, 1}
    if ct.cell(&s, far.x, far.y).tile == .Grass { testing.expect(t, ct.apply_tool(&s, far.x, far.y, .House), "homes anywhere on grass") }
    for _ in 0 ..< 400 { ct.sim_step(&s, {}) }
    testing.expect(t, ct.cell(&s, x, y + 1).level >= 1, "the lot by the road grew")
    if ct.cell(&s, far.x, far.y).tile == .House { testing.expect_value(t, ct.cell(&s, far.x, far.y).level, u8(0)) }
    // clearing a road unlinks what lay beyond it
    testing.expect(t, ct.apply_tool(&s, x, y, .Clear), "clear the road")
    ct.sim_step(&s, {})
    testing.expect(t, !s.linked[ct.idx(x, y)], "the cleared tile is no road")
    s.money = 3
    testing.expect(t, !ct.apply_tool(&s, x, y, .Road), "no road without the money")
    ok, why := ct.sim_check(&s)
    testing.expect(t, ok, why)
}

@(test)
test_city_pilots_and_rerun :: proc(t: ^testing.T) {
    a := ct.play_run(1, true)
    b := ct.play_run(1, true)
    testing.expectf(t, a.outcome == .Win, "the good pilot won (%v %s month %d pop %d)", a.outcome, a.why, a.month, a.pop)
    testing.expect_value(t, a.hash, b.hash)
    testing.expect(t, a.walkers > 500, "hundreds out walking")
    bad := ct.play_run(1, false)
    testing.expect(t, bad.outcome == .Lose, "the bad pilot lost")
}

@(test)
test_city_walkers_on_roads :: proc(t: ^testing.T) {
    s: ct.Sim
    ct.sim_init(&s, 6)
    defer ct.sim_destroy(&s)
    ct.play_to_month(&s, 14)
    testing.expect(t, len(s.walkers) > 50, "citizens are out")
    for &w in s.walkers {
        for k in 0 ..< w.n {
            p := w.path[k]
            if ct.cell(&s, int(p.x), int(p.y)).tile != .Road { testing.fail_now(t, "a path off the road") }
            if k > 0 {
                q := w.path[k - 1]
                d := abs(int(p.x) - int(q.x)) + abs(int(p.y) - int(q.y))
                if d != 1 { testing.fail_now(t, "a path that jumps") }
            }
        }
    }
}

@(test)
test_city_input_check :: proc(t: ^testing.T) {
    c := ct.input_check(2)
    testing.expect(t, c.ok, c.why)
}
