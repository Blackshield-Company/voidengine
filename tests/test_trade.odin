package voidengine_test

import "core:testing"
import engine "../src/core"

// The market: prices follow the stock (short stock costs more), the ask is
// above the bid, buying stops at the credits, the stock or the hold, selling
// pays the bid and raises the stock, restock drifts back to the target, and
// the state round-trips through a save.
@(test)
test_trade_market :: proc(t: ^testing.T) {
    m: engine.Trade_Market
    defer engine.trade_market_destroy(&m)
    engine.trade_market_add(&m, "ore", 40, 120, 60)
    engine.trade_market_add(&m, "food", 30, 10, 60)
    ore, food := engine.trade_find(&m, "ore"), engine.trade_find(&m, "food")
    testing.expect_value(t, engine.trade_find(&m, "gold"), -1)
    testing.expect(t, engine.trade_ask(&m, ore) < 40, "plenty of ore: cheap")
    testing.expect(t, engine.trade_ask(&m, food) > 30, "little food: dear")
    for i in 0 ..< len(m.goods) { testing.expect(t, engine.trade_ask(&m, i) > engine.trade_bid(&m, i)) }
    hold: engine.Inventory
    defer engine.inventory_destroy(&hold)
    credits := 1000
    ask0 := engine.trade_ask(&m, ore)
    n := engine.trade_buy(&m, &hold, &credits, "ore", 50, capacity = 20)
    testing.expect_value(t, n, 20)
    testing.expect_value(t, engine.inventory_count(&hold, "ore"), 20)
    testing.expect_value(t, m.goods[ore].stock, 100)
    testing.expect(t, engine.trade_ask(&m, ore) > ask0, "buying raised the price")
    testing.expect(t, credits < 1000 && credits > 1000 - 20 * engine.trade_ask(&m, ore))
    // the credits run out
    poor := 50
    n = engine.trade_buy(&m, &hold, &poor, "food", 10)
    testing.expect(t, n == 1 && poor < engine.trade_ask(&m, food))
    // the stock runs out
    rich := 1_000_000
    n = engine.trade_buy(&m, &hold, &rich, "food", 100)
    testing.expect_value(t, n, 9)
    testing.expect_value(t, m.goods[food].stock, 0)
    // selling pays the bid of the moment
    bid := engine.trade_bid(&m, ore)
    c0 := credits
    n = engine.trade_sell(&m, &hold, &credits, "ore", 1)
    testing.expect(t, n == 1 && credits == c0 + bid)
    n = engine.trade_sell(&m, &hold, &credits, "ore", 100)
    testing.expect_value(t, n, 19)
    testing.expect_value(t, engine.inventory_count(&hold, "ore"), 0)
    // restock: food back up toward 60 at the default rate (0.05 / s)
    for _ in 0 ..< 60 * 100 { engine.trade_restock(&m, 1.0 / 60) }
    testing.expect(t, m.goods[food].stock >= 4 && m.goods[food].stock <= 6, "five units in 100 s")
    // save and load
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.trade_write(&w, &m)
    m2: engine.Trade_Market
    defer engine.trade_market_destroy(&m2)
    engine.trade_market_add(&m2, "ore", 40, 0, 60)
    engine.trade_market_add(&m2, "food", 30, 0, 60)
    r := engine.Ser_Reader{data = w.buf[:]}
    testing.expect(t, engine.trade_read(&r, &m2))
    for g, i in m.goods { testing.expect_value(t, m2.goods[i].stock, g.stock) }
    m2.goods[0].stock, m2.goods[0].drift = 7, 0.25
    m2.goods[1].stock, m2.goods[1].drift = 8, 0.5
    truncated := engine.Ser_Reader{data = w.buf[:len(w.buf) - 1]}
    testing.expect(t, !engine.trade_read(&truncated, &m2))
    testing.expect(t, m2.goods[0].stock == 7 && m2.goods[0].drift == 0.25)
    testing.expect(t, m2.goods[1].stock == 8 && m2.goods[1].drift == 0.5)
}
