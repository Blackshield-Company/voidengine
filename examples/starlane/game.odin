package starlane

// The simulation: a 6DOF hauler (flight3d.odin, space mode with flight
// assist) in a system of three stations about 200 km apart, 300,000 km from
// the world's origin (Fly_Origin keeps the numbers small round the ship). A
// cruise drive covers the distances (it cannot start within 2 km of a station
// and drops out 5 km from one), a docking computer flies the last kilometres
// into a station's slot (fly_space_steer, fly_dock_check), and every station
// runs a market (trade.odin): it makes one good cheap and wants another dear.
// Win: pay off the ship (credits >= GOAL). Lose: the hull breaks (hitting a
// station too fast), the tank runs dry far from any station, or the loan
// comes due (TIME_LIMIT). Fixed 60 Hz steps, deterministic per seed.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1) / 60

GOAL :: 12000
START_CREDITS :: 1500
TIME_LIMIT :: f32(1500)
CAPACITY :: 40         // cargo units
TANK :: f32(60)        // fuel units: one per 10 km of cruise
FUEL_PRICE :: 8
HULL :: f32(100)
CRUISE_MAX :: f32(6000) // m/s
CRUISE_ACCEL :: f32(900) // m/s^2 spooling up
MASS_LOCK :: f32(1500)  // no cruise this close to a station
CRUISE_DROP :: f32(5000) // the drive drops out this close to one
DOCK_RANGE :: f32(8000) // the docking computer takes over within this
STRANDED :: f32(20000) // an empty tank farther than this from every station
SHIP_R :: f32(7)
HUB_HALF :: [3]f32{70, 45, 70}
SLOT_HALF :: [3]f32{20, 12, 30} // the slot runs from z = 10 to the front face at z = 70
SLOT_Z :: f32(40)
SYSTEM_AT :: [3]f64{2.6e8, 4.0e6, -1.1e8} // the system's centre in world metres

STATIONS :: 3
GOODS :: 3
GOOD_NAMES := [GOODS]string{"ore", "food", "machinery"}
GOOD_BASE := [GOODS]f32{40, 60, 110}

Station :: struct {
    name:   string,
    world:  [3]f64,
    yaw:    f32,
    makes:  int, // cheap here
    wants:  int, // dear here
    market: ve.Trade_Market,
}

STATION_DEFS := [STATIONS]struct { name: string, at: [3]f64, yaw: f32, makes, wants: int }{
    {"Halden Yard", {0, 0, 0}, 0.4, 0, 1},
    {"Corvin Works", {150e3, 8e3, -90e3}, 2.1, 2, 0},
    {"Tessaly Farms", {-60e3, -5e3, -160e3}, -1.3, 1, 2},
}

Sim_Event :: enum u8 { Dock, Undock, Cruise, Drop, Bump, Buy, Sell, Refuel, Autodock, Rebase, Win, Lose }

Sim_Input :: struct {
    move:     [3]f32, // strafe right, lift up, thrust forward: -1..1
    turn:     [3]f32, // pitch up, yaw right, roll right: -1..1
    cruise:   bool,   // press: engage / drop the cruise drive
    nav:      bool,   // press: the next station as the nav target
    autodock: bool,   // press: the docking computer on / off
    good:     int,    // docked, press: select a good 1..3
    buy:      bool,   // docked, press: buy five of the selected good
    sell:     bool,   // docked, press: sell five
    refuel:   bool,   // docked, press: fill the tank
    undock:   bool,   // docked, press
}

Sim :: struct {
    seed:     u64,
    craft:    ve.Fly_Craft,
    origin:   ve.Fly_Origin,
    stations: [STATIONS]Station,
    hold:     ve.Inventory,
    credits:  int,
    fuel:     f32,
    hull:     f32,
    docked:   int, // the station we are in, or -1
    nav:      int, // the nav target
    sel:      int, // the selected good (docked)
    cruise:   bool,
    cruise_v: f32,
    autodock: bool,
    launch:   f32, // seconds since undocking left before the slot can take the ship again
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    shift:    [3]f32, // this step's floating-origin shift
    // the record
    travelled: f64,
    trades:   int,
    docks:    int,
    bumps:    int,
    top_speed: f32,
    earned:   int, // sales total
}

ship_airframe :: proc() -> ve.Fly_Airframe {
    af := ve.fly_airframe_trainer()
    af.mass = 6000
    af.inertia = {12000, 14000, 9000}
    af.thrust_axes = {60000, 60000, 120000}
    af.torque_axes = {16000, 16000, 12000}
    af.assist_speed = 200
    af.assist_rate = {0.9, 0.8, 1.6}
    return af
}

station_rot :: proc(st: ^Station) -> ve.R3D_Quat { return ve.r3d_quat_axis_angle({0, 1, 0}, st.yaw) }
station_local :: proc(s: ^Sim, i: int) -> [3]f32 { return ve.fly_origin_to_local(&s.origin, s.stations[i].world) }

station_port :: proc(s: ^Sim, i: int) -> ve.Fly_Dock_Port {
    q := station_rot(&s.stations[i])
    n := ve.r3d_quat_rotate(q, {0, 0, 1})
    return {pos = station_local(s, i) + n * SLOT_Z, normal = n, up = {0, 1, 0}, half = SLOT_HALF, max_speed = 6}
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {}
    s.seed = seed
    s.origin = {offset = SYSTEM_AT, threshold = 2000}
    rng := seed * 6364136223846793005 + 1442695040888963407
    rnd :: proc(r: ^u64) -> f32 { r^ = r^ * 6364136223846793005 + 1442695040888963407; return f32(r^ >> 40) / f32(1 << 24) }
    for d, i in STATION_DEFS {
        st := &s.stations[i]
        st.name, st.yaw, st.makes, st.wants = d.name, d.yaw, d.makes, d.wants
        st.world = SYSTEM_AT + d.at
        st.market.spread = 0.08
        for g in 0 ..< GOODS {
            f := f32(1)
            if g == d.makes { f = 0.6 } else if g == d.wants { f = 1.6 }
            // the seed moves the stock a little round the target: the opening prices differ
            stock := 200 + int((rnd(&rng) - 0.5) * 60)
            ve.trade_market_add(&st.market, GOOD_NAMES[g], GOOD_BASE[g] * f, stock, 200, restock = 0.25)
        }
    }
    s.credits, s.fuel, s.hull = START_CREDITS, TANK, HULL
    s.craft = ve.fly_craft_make(ship_airframe(), {}, 0)
    ve.fly_set_mode(&s.craft, .Space)
    s.craft.space_assist = true
    dock_at(s, 0)
    s.nav = 1
    s.events = {}
    s.docks = 0
}

sim_destroy :: proc(s: ^Sim) {
    for &st in s.stations { ve.trade_market_destroy(&st.market) }
    ve.inventory_destroy(&s.hold)
}

// Parks the ship in station i's slot.
dock_at :: proc(s: ^Sim, i: int) {
    port := station_port(s, i)
    c := &s.craft
    c.pos = port.pos
    c.vel, c.omega = {}, {}
    // nose into the slot (-normal), top up
    c.rot = ve.r3d_quat_axis_angle({0, 1, 0}, s.stations[i].yaw)
    s.docked = i
    s.cruise, s.cruise_v, s.autodock = false, 0, false
    s.docks += 1
    s.events += {.Dock}
}

undock :: proc(s: ^Sim) {
    if s.docked < 0 { return }
    port := station_port(s, s.docked)
    // the station turns the ship round on its cradle: nose out
    s.craft.rot = ve.r3d_quat_axis_angle({0, 1, 0}, s.stations[s.docked].yaw + math.PI)
    s.launch = 5 // no docking again until clear
    s.craft.vel = port.normal * 25
    s.nav = s.nav == s.docked ? (s.docked + 1) % STATIONS : s.nav
    s.docked = -1
    s.events += {.Undock}
}

// The nearest station and its distance.
nearest_station :: proc(s: ^Sim) -> (best: int, dist: f32) {
    dist = max(f32)
    for i in 0 ..< STATIONS {
        d := linalg.length(station_local(s, i) - s.craft.pos)
        if d < dist { best, dist = i, d }
    }
    return
}

cargo :: proc(s: ^Sim) -> int { return ve.trade_cargo(&s.stations[0].market, &s.hold) }

// The ship against a station's hub and slot walls: pushed out, the speed into
// the wall mostly lost; over 4 m/s it costs hull.
collide :: proc(s: ^Sim, i: int) {
    c := &s.craft
    q := station_rot(&s.stations[i])
    inv := ve.r3d_quat_conj(q)
    o := station_local(s, i)
    p := ve.r3d_quat_rotate(inv, c.pos - o)
    v := ve.r3d_quat_rotate(inv, c.vel)
    r := SHIP_R
    n: [3]f32
    depth := f32(0)
    if abs(p.x) < SLOT_HALF.x && abs(p.y) < SLOT_HALF.y && p.z > SLOT_Z - SLOT_HALF.z && p.z < HUB_HALF.z + r {
        // in the slot: its side walls and its back wall
        switch {
        case p.x > SLOT_HALF.x - r: n, depth = {-1, 0, 0}, p.x - (SLOT_HALF.x - r)
        case p.x < -(SLOT_HALF.x - r): n, depth = {1, 0, 0}, -(SLOT_HALF.x - r) - p.x
        case p.y > SLOT_HALF.y - r: n, depth = {0, -1, 0}, p.y - (SLOT_HALF.y - r)
        case p.y < -(SLOT_HALF.y - r): n, depth = {0, 1, 0}, -(SLOT_HALF.y - r) - p.y
        case p.z < SLOT_Z - SLOT_HALF.z + r: n, depth = {0, 0, 1}, SLOT_Z - SLOT_HALF.z + r - p.z
        }
    } else {
        e := HUB_HALF + {r, r, r}
        if abs(p.x) < e.x && abs(p.y) < e.y && abs(p.z) < e.z {
            pen := e - {abs(p.x), abs(p.y), abs(p.z)}
            k := 0
            if pen.y < pen[k] { k = 1 }
            if pen.z < pen[k] { k = 2 }
            n[k] = p[k] >= 0 ? 1 : -1
            depth = pen[k]
        }
    }
    if depth <= 0 { return }
    p += n * depth
    vn := linalg.dot(v, n)
    if vn < 0 {
        v -= n * vn * 1.3 // a dull bounce
        if -vn > 4 {
            s.hull = max(s.hull - (-vn - 4) * 0.8, 0)
            s.bumps += 1
            s.events += {.Bump}
        }
    }
    c.pos = o + ve.r3d_quat_rotate(q, p)
    c.vel = ve.r3d_quat_rotate(q, v)
    s.cruise = false
}

// Where the Level tab's origin is: 400 m in front of the first station's slot.
level_at :: proc(s: ^Sim) -> [3]f32 {
    port := station_port(s, 0)
    return port.pos + port.normal * 400
}

// The ship against Level tab pieces: pushed out, the speed into them lost.
level_collide :: proc(s: ^Sim) {
    if ve.scene_level_empty(&studio_level) { return }
    c := &s.craft
    p := c.pos - level_at(s)
    d := ve.r3d_capsule_depenetrate(&studio_level.col, p, p, SHIP_R, 0xffffffff)
    l := linalg.length(d)
    if l < 1e-4 { return }
    n := d / l
    c.pos += d
    if vn := linalg.dot(c.vel, n); vn < 0 { c.vel -= n * vn }
    s.cruise = false
}

// The docking computer: round the hub by a point off to the side if the ship
// is not in front of the slot yet, then to a point 250 m in front of the
// slot, then in along its axis, slowing.
autodock_controls :: proc(s: ^Sim, i: int) -> ve.Fly_Controls {
    c := &s.craft
    port := station_port(s, i)
    st := ve.fly_dock_check(c, port)
    o := station_local(s, i)
    mouth := port.pos + port.normal * port.half.z
    approach := mouth + port.normal * 250
    rel := c.pos - o
    front := linalg.dot(rel, port.normal)
    side := rel - port.normal * front
    want: [3]f32
    dir: [3]f32
    if front < 150 && linalg.length(side) > 40 {
        // not in front of the slot yet: round the hub by a point 450 m to the side, 300 m out
        out := linalg.normalize0(side)
        to := o + out * 450 + port.normal * 300 - c.pos
        want = linalg.normalize0(to) * clamp(linalg.length(to) * 0.35, 30, c.af.assist_speed)
        dir = to
    } else if st.along > 260 || st.lateral > 25 {
        to := approach - c.pos
        d := linalg.length(to)
        want = linalg.normalize0(to) * clamp(d * 0.35, 4, c.af.assist_speed)
        dir = d > 80 ? to : -port.normal
    } else {
        // in along the axis, slower while off it
        off := c.pos - port.pos
        off -= port.normal * linalg.dot(off, port.normal)
        speed := clamp(st.along * 0.1 + 3, 3, 25) * (st.lateral > 6 ? 0.3 : 1)
        want = -port.normal * speed - off * 0.4
        dir = -port.normal
    }
    return ve.fly_space_steer(c, dir, want, port.up)
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.shift = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    for &st in s.stations { ve.trade_restock(&st.market, STEP) }
    if in_.nav { s.nav = (s.nav + 1) % STATIONS }
    if s.docked >= 0 {
        m := &s.stations[s.docked].market
        if in_.good >= 1 && in_.good <= GOODS { s.sel = in_.good - 1 }
        id := GOOD_NAMES[s.sel]
        if in_.buy {
            if n := ve.trade_buy(m, &s.hold, &s.credits, id, 5, CAPACITY); n > 0 { s.trades += 1; s.events += {.Buy} }
        }
        if in_.sell {
            before := s.credits
            if n := ve.trade_sell(m, &s.hold, &s.credits, id, 5); n > 0 { s.trades += 1; s.earned += s.credits - before; s.events += {.Sell} }
        }
        if in_.refuel {
            need := int(math.ceil(TANK - s.fuel))
            n := min(need, s.credits / FUEL_PRICE)
            if n > 0 { s.credits -= n * FUEL_PRICE; s.fuel = min(s.fuel + f32(n), TANK); s.events += {.Refuel} }
        }
        if in_.undock { undock(s) }
    } else {
        fly(s, in_)
    }
    // the round
    _, near := nearest_station(s)
    switch {
    case s.credits >= GOAL:
        s.outcome, s.why = .Win, "paid off"
        s.events += {.Win}
    case s.hull <= 0:
        s.outcome, s.why = .Lose, "hull breached"
        s.events += {.Lose}
    case s.fuel <= 0 && near > STRANDED && s.docked < 0:
        s.outcome, s.why = .Lose, "out of fuel"
        s.events += {.Lose}
    case s.time >= TIME_LIMIT:
        s.outcome, s.why = .Lose, "the loan came due"
        s.events += {.Lose}
    }
}

@(private = "file")
fly :: proc(s: ^Sim, in_: Sim_Input) {
    c := &s.craft
    near_i, near := nearest_station(s)
    if in_.autodock {
        s.autodock = !s.autodock && !s.cruise && linalg.length(station_local(s, s.nav) - c.pos) < DOCK_RANGE
        s.events += {.Autodock}
    }
    if in_.cruise {
        if s.cruise {
            s.cruise = false
            s.events += {.Drop}
        } else if near > MASS_LOCK && s.fuel > 0 {
            s.cruise, s.autodock = true, false
            s.cruise_v = max(linalg.dot(c.vel, ve.fly_forward(c)), 0)
            s.events += {.Cruise}
        }
    }
    ctl := ve.Fly_Controls{move = in_.move, turn = in_.turn}
    if s.autodock {
        ctl = autodock_controls(s, s.nav)
        // the pilot can still take over by steering hard
        if linalg.length(in_.turn) > 0.5 || linalg.length(in_.move) > 0.5 { s.autodock = false; ctl = {move = in_.move, turn = in_.turn} }
    }
    if s.cruise {
        // the drive: speed by the distance to the nearest station, out at CRUISE_DROP
        want := min(CRUISE_MAX, max(500, (near - CRUISE_DROP + 1000) * 0.8))
        if want > s.cruise_v { s.cruise_v = min(s.cruise_v + CRUISE_ACCEL * STEP, want) } else { s.cruise_v = want }
        ctl.move = {}
        ve.fly_step(c, ctl, STEP)
        c.vel = ve.fly_forward(c) * s.cruise_v
        s.fuel = max(s.fuel - s.cruise_v * STEP / 10000, 0)
        closing := linalg.dot(c.vel, station_local(s, near_i) - c.pos) > 0
        if (near < CRUISE_DROP && closing) || s.fuel <= 0 {
            s.cruise = false
            c.vel = ve.fly_forward(c) * min(s.cruise_v, c.af.assist_speed)
            s.events += {.Drop}
        }
    } else {
        ve.fly_step(c, ctl, STEP)
    }
    s.travelled += f64(linalg.length(c.vel) * STEP)
    s.top_speed = max(s.top_speed, linalg.length(c.vel))
    for i in 0 ..< STATIONS {
        if linalg.length(station_local(s, i) - c.pos) < 400 { collide(s, i) }
    }
    level_collide(s)
    s.launch = max(s.launch - STEP, 0)
    if near < 400 && s.launch <= 0 {
        if st := ve.fly_dock_check(c, station_port(s, near_i)); st.docked { dock_at(s, near_i) }
    }
    if sh, moved := ve.fly_origin_follow(&s.origin, c); moved {
        s.shift += sh
        s.events += {.Rebase}
    }
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    c := &s.craft
    for v in c.pos { if math.is_nan(v) || math.is_inf(v) { return false, "the ship position is not finite" } }
    if linalg.length(c.pos) > 2000 + 200 { return false, "the floating origin fell behind the ship" }
    if s.credits < 0 { return false, "negative credits" }
    if cargo(s) > CAPACITY { return false, "the hold is over capacity" }
    if s.fuel < 0 || s.fuel > TANK + 1e-3 { return false, "the fuel is out of range" }
    for &st in s.stations { for g in st.market.goods { if g.stock < 0 { return false, "a market stock went negative" } } }
    if s.docked >= 0 {
        if st := ve.fly_dock_check(c, station_port(s, s.docked)); !st.inside { return false, "docked outside the slot" }
    }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := ve.fly_hash(&s.craft)
    mix :: proc(h: u64, v: u64) -> u64 { return (h ~ v) * 1099511628211 }
    h = mix(h, u64(s.credits))
    h = mix(h, u64(transmute(u32)s.fuel))
    h = mix(h, u64(transmute(u32)s.hull))
    h = mix(h, u64(s.origin.rebases))
    for v in s.origin.offset { h = mix(h, transmute(u64)v) }
    for &st in s.stations { for g in st.market.goods { h = mix(h, u64(g.stock)) } }
    for g in GOOD_NAMES { h = mix(h, u64(ve.inventory_count(&s.hold, g))) }
    return h
}

// ---------------------------------------------------------------------------
// Pilots for the checks. The good one trades round the loop: at each station
// it sells what the station wants, buys what it makes, refuels, and sets the
// nav to the station that wants the cargo; it flies out of the slot, turns,
// cruises, and hands the approach to the docking computer. The bad one
// leaves the slot, turns round and rams the station.

Pilot :: struct {
    good:  bool,
    phase: int,
    t:     f32,
    press: int, // alternate frames so presses register
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    pl.press += 1
    tap := pl.press % 2 == 0
    if !pl.good { return bad_input(pl, s, tap) }
    c := &s.craft
    if s.docked >= 0 {
        here := &s.stations[s.docked]
        if !tap { return }
        // sell what is in the hold (all of it: the loop carries one good at a time)
        for g in 0 ..< GOODS {
            if ve.inventory_count(&s.hold, GOOD_NAMES[g]) > 0 && g != here.makes {
                if s.sel != g { in_.good = g + 1; return }
                in_.sell = true
                return
            }
        }
        if s.fuel < TANK - 1 && s.credits >= FUEL_PRICE * 4 { in_.refuel = true; return }
        // buy what this station makes while the hold and the credits last (keep some for fuel)
        mk := here.makes
        ask := ve.trade_ask(&here.market, mk)
        if cargo(s) + 5 <= CAPACITY && s.credits - 5 * ask >= 250 && here.market.goods[mk].stock >= 5 {
            if s.sel != mk { in_.good = mk + 1; return }
            in_.buy = true
            return
        }
        // the next stop: the station that wants the cargo
        want := 0
        for i in 0 ..< STATIONS { if s.stations[i].wants == mk { want = i } }
        if s.nav != want { in_.nav = true; return }
        in_.undock = true
        pl.phase = 0
        pl.t = 0
        return
    }
    pl.t += STEP
    target := station_local(s, s.nav)
    to := target - c.pos
    d := linalg.length(to)
    _, near := nearest_station(s)
    if s.autodock { return }
    switch {
    case d < DOCK_RANGE - 500 && !s.cruise:
        // close: the docking computer
        if tap { in_.autodock = true }
        ctl := ve.fly_space_steer(c, to, {})
        in_.turn = ctl.turn * 0.4
    case s.cruise:
        ctl := ve.fly_space_steer(c, to, {})
        in_.turn = ctl.turn
    case:
        // out of the slot, away from the station, then turn to the target and cruise
        ctl := ve.fly_space_steer(c, near < 600 ? c.vel : to, near < 600 ? linalg.normalize0(c.vel) * c.af.assist_speed : linalg.normalize0(to) * c.af.assist_speed)
        in_.move, in_.turn = ctl.move, ctl.turn
        if near > MASS_LOCK + 50 && linalg.dot(ve.fly_forward(c), linalg.normalize0(to)) > 0.995 && tap { in_.cruise = true }
    }
    return
}

@(private = "file")
bad_input :: proc(pl: ^Pilot, s: ^Sim, tap: bool) -> (in_: Sim_Input) {
    c := &s.craft
    if s.docked >= 0 {
        if tap { in_.undock = true }
        return
    }
    pl.t += STEP
    o := station_local(s, 0)
    if pl.t < 8 { in_.move = {0, 0, 1}; return } // out of the slot
    ctl := ve.fly_space_steer(c, o - c.pos, linalg.normalize0(o - c.pos) * 150)
    in_.move, in_.turn = ctl.move, ctl.turn
    in_.move.z = 1
    return
}
