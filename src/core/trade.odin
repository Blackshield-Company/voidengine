package voidengine

// ============================================================================
// trade: a market over the Phase 1 Inventory (gameplay.odin). Each good has
// a base price and a stock that the market wants to hold (target); the price
// rises as the stock runs short and falls as it piles up, so buying pushes
// the price up and selling pushes it down. The market buys below and sells
// above that price by its spread. Stock drifts back toward the target over
// time (trade_restock). Credits are whole numbers; the cargo hold is the
// caller's Inventory with an optional capacity in units.
//
//   m: Trade_Market
//   trade_market_add(&m, "ore", base = 40, stock = 120, target = 60) // a mine: ore is cheap here
//   n := trade_buy(&m, &hold, &credits, "ore", 10, capacity = 20)
//   n = trade_sell(&m, &hold, &credits, "ore", 5)
//   trade_restock(&m, dt)
// ============================================================================

import "core:math"

Trade_Good :: struct {
    id:      string,
    base:    f32, // the price when stock == target
    stock:   int,
    target:  int,
    elastic: f32, // how hard the price follows the stock (0.6 when 0)
    restock: f32, // units per second back toward the target (0.05 when 0)
    drift:   f32, // the part of a unit restocked so far
}

Trade_Market :: struct {
    goods:  [dynamic]Trade_Good,
    spread: f32, // the market buys at price * (1 - spread/2), sells at price * (1 + spread/2); 0.1 when 0
}

trade_market_add :: proc(m: ^Trade_Market, id: string, base: f32, stock, target: int, elastic: f32 = 0, restock: f32 = 0) {
    append(&m.goods, Trade_Good{id = id, base = base, stock = stock, target = target, elastic = elastic, restock = restock})
}

trade_market_destroy :: proc(m: ^Trade_Market) {
    delete(m.goods)
    m^ = {}
}

// The index of a good, or -1.
trade_find :: proc(m: ^Trade_Market, id: string) -> int {
    for g, i in m.goods { if g.id == id { return i } }
    return -1
}

// The mid price of a good at a stock level: base * (1 + elastic * (target -
// stock) / target), kept within 0.35..3 times the base.
trade_price_at :: proc(g: Trade_Good, stock: int) -> f32 {
    e := g.elastic > 0 ? g.elastic : 0.6
    t := f32(max(g.target, 1))
    f := 1 + e * (t - f32(stock)) / t
    return g.base * clamp(f, 0.35, 3)
}

@(private = "file")
trade_spread :: proc(m: ^Trade_Market) -> f32 { return m.spread > 0 ? m.spread : 0.1 }

// What the market asks for one unit now (what the player pays).
trade_ask :: proc(m: ^Trade_Market, i: int) -> int {
    g := m.goods[i]
    return max(int(math.round(trade_price_at(g, g.stock) * (1 + trade_spread(m) / 2))), 1)
}

// What the market pays for one unit now (what the player gets).
trade_bid :: proc(m: ^Trade_Market, i: int) -> int {
    g := m.goods[i]
    return max(int(math.round(trade_price_at(g, g.stock + 1) * (1 - trade_spread(m) / 2))), 1)
}

// Units in an inventory over every good of the market (for a hold's capacity).
trade_cargo :: proc(m: ^Trade_Market, inv: ^Inventory) -> (units: int) {
    for st in inv.stacks { units += st.count }
    return
}

// Buys up to n units one at a time (each at the asking price of the moment),
// stopping when the credits, the market's stock or the hold (capacity units
// in total; 0: no limit) run out. Returns the units bought.
trade_buy :: proc(m: ^Trade_Market, inv: ^Inventory, credits: ^int, id: string, n: int, capacity := 0) -> (bought: int) {
    i := trade_find(m, id)
    if i < 0 { return }
    for bought < n {
        g := &m.goods[i]
        if g.stock <= 0 { break }
        if capacity > 0 && trade_cargo(m, inv) >= capacity { break }
        price := trade_ask(m, i)
        if credits^ < price { break }
        credits^ -= price
        g.stock -= 1
        inventory_add(inv, id, 1)
        bought += 1
    }
    return
}

// Sells up to n units one at a time (each at the bid of the moment). Returns
// the units sold.
trade_sell :: proc(m: ^Trade_Market, inv: ^Inventory, credits: ^int, id: string, n: int) -> (sold: int) {
    i := trade_find(m, id)
    if i < 0 { return }
    for sold < n && inventory_count(inv, id) > 0 {
        price := trade_bid(m, i)
        inventory_remove(inv, id, 1)
        credits^ += price
        m.goods[i].stock += 1
        sold += 1
    }
    return
}

// Stock drifts toward each good's target (whole units).
trade_restock :: proc(m: ^Trade_Market, dt: f32) {
    for &g in m.goods {
        if g.stock == g.target { g.drift = 0; continue }
        rate := g.restock > 0 ? g.restock : 0.05
        g.drift += rate * dt
        for g.drift >= 1 && g.stock != g.target {
            g.drift -= 1
            g.stock += g.stock < g.target ? 1 : -1
        }
    }
}

// The market's state as numbers (stock, drift) for a save or a hash.
trade_write :: proc(w: ^Ser_Writer, m: ^Trade_Market) {
    ser_write_u32(w, u32(len(m.goods)))
    for g in m.goods {
        ser_write_i32(w, i32(g.stock))
        ser_write_f32(w, g.drift)
    }
}

// Reads what trade_write wrote into a market with the same goods.
trade_read :: proc(r: ^Ser_Reader, m: ^Trade_Market) -> bool {
    n := ser_read_u32(r)
    if r.err || int(n) != len(m.goods) { return false }
    stocks := make([]int, len(m.goods), context.temp_allocator)
    drifts := make([]f32, len(m.goods), context.temp_allocator)
    for _, i in m.goods {
        stocks[i] = int(ser_read_i32(r))
        drifts[i] = ser_read_f32(r)
    }
    if r.err { return false }
    for &g, i in m.goods { g.stock, g.drift = stocks[i], drifts[i] }
    return true
}
