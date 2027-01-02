package voidengine_test

import "core:testing"
import engine "../src/core"

// Campaign layer: cheapest routes, generated maps are connected and repeat
// from their seed, travel takes the road's days and feeds everyone, hunger
// hurts, pay days pay or cost morale (and members leave at zero), hiring
// pays the fee, prices follow scarcity, markets drift back, dangerous roads
// meet more encounters, and a save loads back to the same hash.
@(test)
test_campaign_overworld_upkeep_market_save :: proc(t: ^testing.T) {
    // routes on a hand-made map: 0-1 (5 days) vs 0-2-1 (2 + 2)
    w: engine.Overworld
    defer engine.overworld_destroy(&w)
    for _ in 0 ..< 4 { append(&w.nodes, engine.Overworld_Node{}) }
    engine.overworld_link(&w, 0, 1, 5)
    engine.overworld_link(&w, 0, 2, 2)
    engine.overworld_link(&w, 2, 1, 2)
    path, days, ok := engine.overworld_route(&w, 0, 1)
    defer delete(path)
    testing.expect(t, ok && days == 4 && len(path) == 2 && path[0] == 2 && path[1] == 1)
    _, _, ok = engine.overworld_route(&w, 0, 3) // island
    testing.expect(t, !ok)

    // generated: connected, deterministic
    for seed in 1 ..= 6 {
        a, b: engine.Overworld
        engine.overworld_generate(&a, u64(seed), 14, 100, 14, 10)
        engine.overworld_generate(&b, u64(seed), 14, 100, 14, 10)
        comp := engine.overworld_components(&a, context.temp_allocator)
        connected := true
        for c in comp { if c != 0 { connected = false } }
        testing.expectf(t, connected && len(a.nodes) >= 10, "seed %d: %d nodes, connected %v", seed, len(a.nodes), connected)
        testing.expect(t, len(a.nodes) == len(b.nodes) && len(a.roads) == len(b.roads) && a.nodes[0].kind == .Town && a.nodes[0].danger == 0)
        for n, i in a.nodes { testing.expect(t, n == b.nodes[i]) }
        engine.overworld_destroy(&a); engine.overworld_destroy(&b)
    }

    // the company
    c: engine.Campaign
    engine.campaign_init(&c, 3, 9)
    defer engine.campaign_destroy(&c)
    c.make_recruit = proc(c: ^engine.Campaign, r: ^engine.Rng) -> engine.Campaign_Member {
        hp := engine.rng_range_i(r, 8, 11)
        return {id = u32(engine.rng_range_i(r, 0, 99)), level = 1, hp = hp, hp_max = hp, wage = engine.rng_range_i(r, 4, 6), morale = 70}
    }
    c.gold = 100
    c.cargo[.Food] = 3
    offer := engine.campaign_recruits(&c, 0)
    testing.expect_value(t, len(offer), engine.CAMPAIGN_RECRUITS)
    fee := offer[0].wage * c.hire_fee
    testing.expect(t, engine.campaign_hire(&c, 0))
    testing.expect(t, !engine.campaign_hire(&c, 0)) // taken
    testing.expect(t, engine.campaign_hire(&c, 1))
    testing.expect_value(t, len(c.roster), 2)
    testing.expect(t, c.gold < 100 - fee + 1)
    // the same week offers the same (remaining) recruits
    again := engine.campaign_recruits(&c, 0)
    testing.expect(t, again[2] == offer[2])
    // looking at another town's tavern changes nothing that is saved
    h0 := engine.campaign_hash(&c)
    for i in 1 ..< len(c.world.nodes) { _ = engine.campaign_recruits(&c, i) }
    testing.expect_value(t, engine.campaign_hash(&c), h0)
    // the game pays a reward: gold and an event
    g0 := c.gold
    engine.campaign_reward(&c, 40)
    testing.expect(t, c.gold == g0 + 40 && c.events[len(c.events) - 1].kind == .Reward)
    c.gold = g0
    // travel: two members eat 2 food a day; the third day is hungry
    far := -1
    for n, i in c.world.nodes { if i > 0 && engine.overworld_road(&c.world, 0, i) >= 0 { far = i; break } }
    testing.expect(t, far > 0 && engine.campaign_set_route(&c, far))
    road_days := c.world.roads[engine.overworld_road(&c.world, 0, far)].days
    morale0 := c.roster[1].morale
    for d in 0 ..< road_days { engine.campaign_day(&c); _ = d }
    testing.expect_value(t, c.at, far)
    testing.expect(t, !engine.campaign_travelling(&c))
    testing.expect(t, c.cargo[.Food] == max(0, 3 - 2 * road_days))
    for c.day < 3 { engine.campaign_day(&c) }
    testing.expect(t, c.roster[1].morale < morale0)
    // pay day with no gold: morale falls by 25, and at zero they leave
    c.gold = 0
    c.cargo[.Food] = 100
    for c.day % c.pay_every != c.pay_every - 1 { engine.campaign_day(&c) }
    m_before := c.roster[0].morale
    engine.campaign_day(&c)
    testing.expect(t, c.roster[0].morale <= m_before - 25 + 0)
    c.roster[0].morale = 1
    for _ in 0 ..< c.pay_every { engine.campaign_day(&c) }
    testing.expect(t, len(c.roster) <= 1)
    // markets: scarcity raises the price, buying raises it, selling pays less
    mk := engine.Market{stock = {.Food = 20, .Hides = 0, .Iron = 40, .Wine = 20}, level = {.Food = 20, .Hides = 20, .Iron = 20, .Wine = 20}, base = {.Food = 4, .Hides = 10, .Iron = 10, .Wine = 10}}
    testing.expect_value(t, engine.market_price(&mk, .Food), 4)
    testing.expect_value(t, engine.market_price(&mk, .Hides), 20) // none left: double
    testing.expect_value(t, engine.market_price(&mk, .Iron), 5)   // twice the level: half
    testing.expect(t, engine.market_price(&mk, .Wine, true) < engine.market_price(&mk, .Wine))
    before := engine.market_price(&mk, .Wine)
    mk.stock[.Wine] -= 10
    testing.expect(t, engine.market_price(&mk, .Wine) > before)
    for _ in 0 ..< 60 { engine.market_day(&mk) }
    testing.expect(t, mk.stock == mk.level)
    // buying in town moves gold, cargo and stock
    c.at = 0
    c.gold = 500
    food0, stock0 := c.cargo[.Food], c.markets[0].stock[.Food]
    testing.expect(t, engine.campaign_buy(&c, .Food, 5))
    testing.expect(t, c.cargo[.Food] == food0 + 5 && c.markets[0].stock[.Food] == stock0 - 5 && c.gold < 500)
    testing.expect(t, engine.campaign_sell(&c, .Food, 5) && c.cargo[.Food] == food0)
    // battle result: the dead leave, the rest gain xp
    for len(c.roster) < 2 { append(&c.roster, engine.Campaign_Member{id = 7, hp = 9, hp_max = 9, wage = 4, morale = 50}) }
    engine.campaign_battle_result(&c, {0, 5}, 30, 120)
    testing.expect(t, len(c.roster) == 1 && c.roster[0].level >= 1 && c.roster[0].hp == 5)

    // save / load
    sw: engine.Ser_Writer
    defer engine.ser_writer_destroy(&sw)
    engine.campaign_write(&c, &sw)
    d: engine.Campaign
    engine.campaign_init(&d, 3, 9)
    defer engine.campaign_destroy(&d)
    testing.expect(t, engine.campaign_load(&d, sw.buf[:]))
    testing.expect_value(t, engine.campaign_hash(&d), engine.campaign_hash(&c))

    // encounters follow danger
    count :: proc(danger: int) -> int {
        c: engine.Campaign
        engine.campaign_init(&c, 5, 11)
        defer engine.campaign_destroy(&c)
        for &n in c.world.nodes { n.danger = danger }
        hits := 0
        for _ in 0 ..< 400 {
            clear(&c.route)
            append(&c.route, 1)
            c.road_left = 1000
            if engine.campaign_day(&c) > 0 { hits += 1 }
        }
        return hits
    }
    low, high := count(1), count(5)
    testing.expectf(t, low > 10 && high > low * 3, "encounters low %d high %d", low, high)
}
