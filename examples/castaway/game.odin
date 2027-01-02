package castaway

// The simulation: an island streamed round the player (world_stream.odin)
// with its own clock and weather (env_time.odin, env_weather.odin: an hour
// every ten seconds), gathering from the island's props (a tree, a boulder or
// a berry bush is removed from the world when taken: a per-cell edit, kept
// across unload and in the save), crafting (craft.odin on the Phase 1
// Inventory), hunger and health, and a shelter and a campfire placed as world
// props. Cold nights, rain and snow hurt away from the shelter or the fire.
// Fixed 60 Hz steps, deterministic per seed (the sim only looks NEAR metres
// round the player and those cells are always loaded).

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1) / 60
WORLD_TEXT :: #load("data/castaway.vworld.json", string)

NEAR :: f32(140)
NIGHTS_TO_WIN :: 3
HOURS_PER_SECOND :: f32(0.1) // a day in four minutes
START_HOUR :: f32(8)
GATHER_S :: f32(0.8)
REACH :: f32(1.6) // beyond the prop's radius
SHELTER_WARM :: f32(3.5)
FIRE_WARM :: f32(5)

KIND_CONIFER :: 0
KIND_BROADLEAF :: 1
KIND_BOULDER :: 2
KIND_BUSH :: 3
KIND_SHELTER :: 4
KIND_CAMPFIRE :: 5

RECIPES := [?]ve.Craft_Recipe{
    {id = "axe", name = "Stone axe", inputs = {{"wood", 3}, {"stone", 2}, {}, {}}, output = {"axe", 1}},
    {id = "shelter", name = "Shelter kit", inputs = {{"wood", 8}, {"stone", 3}, {}, {}}, output = {"shelter kit", 1}},
    {id = "campfire", name = "Campfire kit", inputs = {{"wood", 4}, {"stone", 3}, {}, {}}, output = {"campfire kit", 1}},
    {id = "stew", name = "Berry stew", inputs = {{"berries", 3}, {}, {}, {}}, output = {"stew", 1}, station = "campfire"},
}

Sim_Event :: enum u8 { Gather, Craft, Build, Eat, Hurt, Dawn, Dusk, Saved, Win, Lose }

Sim_Input :: struct {
    move:     [2]f32,
    look:     f32,
    sprint:   bool,
    interact: bool, // held: gather
    craft:    int,  // press: recipe 1..4 (0: none)
    build:    bool, // press: place a kit (shelter first)
    eat:      bool, // press: stew, else berries
}

Sim :: struct {
    seed:     u64,
    desc:     ve.World_Desc,
    level:    ve.Scene_Level_Source, // Studio's Level tab pieces, and where their origin is
    col:      ve.R3D_Collision_World,
    ws:       ve.World_Stream,
    ww:       ve.Water_World,
    env:      ve.Env_State,
    kcc:      ve.R3D_Kcc,
    yaw:      f32,
    cam_yaw:  f32,
    hp:       ve.Health,
    hunger:   f32, // 100 full .. 0 starving
    inv:      ve.Inventory,
    gather_t: f32,
    target:   ve.World_Prop_Hit, // the prop being gathered (dist < 0: none)
    has_target: bool,
    shelter:  [3]f64, // world positions of the placed ones (valid when built)
    fire:     [3]f64,
    built:    bit_set[enum u8 { Shelter, Fire }],
    nights:   int,    // nights survived
    was_night: bool,
    warm:     bool,
    cold:     bool,
    time:     f32,
    steps:    int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    shift:    [3]f32,
    gathered: [4]int, // per kind
    crafted:  int,
    primes:   int,
}

fwd_of :: proc "contextless" (yaw: f32) -> [3]f32 { return {-math.sin(yaw), 0, -math.cos(yaw)} }
yaw_of :: proc "contextless" (d: [3]f32) -> f32 { return math.atan2(-d.x, -d.z) }

sim_init :: proc(s: ^Sim, seed: u64) {
    s^ = {seed = seed}
    err: string
    s.desc, err = ve.world_desc_parse(WORLD_TEXT)
    assert(err == "", err)
    ve.world_stream_init(&s.ws, s.desc, &s.col)
    ve.water_add_ocean(&s.ww, s.desc.water_level)
    land := ve.world_stream_poi_local(&s.ws, ve.world_stream_poi_find(&s.ws, "landing"))
    ve.world_stream_prime(&s.ws, land)
    s.level = {level = &studio_level, offset = land} // the Level tab's origin is here
    ve.scene_level_collide_moving(&s.level, &s.col)
    s.kcc = ve.r3d_kcc_default()
    s.kcc.walk_speed, s.kcc.run_speed, s.kcc.swim_speed = 3, 5.5, 2.2
    // the seed moves where you wash up on the landing and the weather of the first day
    a := f32(seed % 16) / 16 * math.TAU
    start := land + {math.cos(a) * 9, 2, math.sin(a) * 9}
    start.y = ve.world_stream_height(&s.ws, start.x, start.z) + 1
    ve.r3d_kcc_place(&s.kcc, &s.col, start)
    s.yaw, s.cam_yaw = a, a
    s.hp = ve.health_make(100)
    s.hunger = 80
    first := [4]ve.Weather{.Clear, .Cloudy, .Clear, .Rain}
    s.env = ve.env_state_make(ve.rng_seed_derive(seed, 0xCA57), hour = START_HOUR, scale = HOURS_PER_SECOND, days_per_season = 28, start = first[seed % 4])
    s.was_night = is_night(s)
}

sim_destroy :: proc(s: ^Sim) {
    ve.world_stream_destroy(&s.ws)
    ve.r3d_world_destroy(&s.col)
    ve.world_desc_destroy(&s.desc)
    ve.water_destroy(&s.ww)
    ve.inventory_destroy(&s.inv)
}

is_night :: proc(s: ^Sim) -> bool { return s.env.sky.daylight < 0.35 }

bad_weather :: proc(s: ^Sim) -> bool {
    w := ve.env_weather_now(&s.env.weather)
    return w == .Rain || w == .Storm || w == .Snow
}

shelter_local :: proc(s: ^Sim) -> [3]f32 { return ve.world_stream_local_pos(&s.ws, s.shelter) }
fire_local :: proc(s: ^Sim) -> [3]f32 { return ve.world_stream_local_pos(&s.ws, s.fire) }

CAMPFIRE_STATION := [1]string{"campfire"}

// Stations in reach (the campfire).
stations :: proc(s: ^Sim) -> []string {
    if .Fire in s.built && linalg.length((fire_local(s) - s.kcc.pos).xz) < FIRE_WARM { return CAMPFIRE_STATION[:] }
    return nil
}

@(private="file")
ensure_near :: proc(s: ^Sim, p: [3]f32) {
    for dz in -1 ..= 1 {
        for dx in -1 ..= 1 {
            q := p + {f32(dx) * NEAR, 0, f32(dz) * NEAR} * 0.7071
            if ve.world_stream_cell(&s.ws, ve.world_stream_key_at_local(&s.ws, q)) == nil {
                ve.world_stream_prime(&s.ws, p)
                s.primes += 1
                return
            }
        }
    }
}

// The nearest gatherable prop (trees, boulders, bushes) in reach.
gather_target :: proc(s: ^Sim, kind := -1) -> (hit: ve.World_Prop_Hit, ok: bool) {
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&s.ws, s.kcc.pos, 4, &hits)
    for h in hits {
        pr := &s.ws.cells[h.key].props[h.index]
        k := int(pr.kind)
        if k > KIND_BUSH || (kind >= 0 && k != kind && !(kind == KIND_CONIFER && k == KIND_BROADLEAF)) { continue }
        if h.dist <= s.desc.props[k].radius * pr.scale + REACH { return h, true }
    }
    return
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    s.shift = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    ve.world_stream_update(&s.ws, s.kcc.pos)
    if sh := s.ws.shift; sh != {} {
        s.kcc.pos -= sh
        s.level.offset -= sh
        ve.water_origin_hook(sh, &s.ww)
        s.shift += sh
    }
    ensure_near(s, s.kcc.pos)
    ve.water_step(&s.ww, STEP)
    // the clock and the weather
    days := ve.env_state_step(&s.env, STEP)
    _ = days
    night := is_night(s)
    if s.was_night && !night { s.nights += 1; s.events += {.Dawn} }
    if !s.was_night && night { s.events += {.Dusk} }
    s.was_night = night
    // moving
    s.cam_yaw += in_.look * 2.4 * STEP
    wish := ve.r3d_kcc_wish(&s.kcc, in_.move, in_.sprint, s.cam_yaw)
    if in_.interact { wish = {} } // gathering stands still
    ve.r3d_kcc_swim_step(&s.kcc, &s.col, &s.ww, wish, 0, STEP)
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&s.ws, s.kcc.pos, 3, &hits)
    for h in hits {
        pr := &s.ws.cells[h.key].props[h.index]
        if int(pr.kind) >= KIND_SHELTER { continue } // walk into the shelter, round the fire
        r := s.desc.props[pr.kind].radius * pr.scale + s.kcc.radius
        d := (s.kcc.pos - h.pos).xz
        if l := linalg.length(d); l < r && l > 1e-4 { s.kcc.pos.xz += d / l * (r - l) }
    }
    if linalg.length(wish.xz) > 0.2 {
        s.yaw += clamp(ve.r3d_wrap_pi(yaw_of(wish) - s.yaw), -10 * STEP, 10 * STEP)
    }
    // gathering: hold interact next to a tree, a boulder or a bush
    if in_.interact {
        if h, ok := gather_target(s); ok {
            if !s.has_target || h.key != s.target.key || h.index != s.target.index { s.gather_t = 0 }
            s.target, s.has_target = h, true
            s.yaw = yaw_of(h.pos - s.kcc.pos)
            s.gather_t += STEP
            if s.gather_t >= GATHER_S {
                pr := s.ws.cells[h.key].props[h.index]
                switch int(pr.kind) {
                case KIND_CONIFER, KIND_BROADLEAF: ve.inventory_add(&s.inv, "wood", ve.inventory_count(&s.inv, "axe") > 0 ? 3 : 1)
                case KIND_BOULDER: ve.inventory_add(&s.inv, "stone", 2)
                case KIND_BUSH: ve.inventory_add(&s.inv, "berries", 3)
                }
                s.gathered[min(int(pr.kind), 3)] += 1
                ve.world_stream_remove(&s.ws, h.key, pr.id)
                s.gather_t, s.has_target = 0, false
                s.events += {.Gather}
            }
        } else {
            s.gather_t, s.has_target = 0, false
        }
    } else {
        s.gather_t, s.has_target = 0, false
    }
    // crafting and building
    if in_.craft >= 1 && in_.craft <= len(RECIPES) {
        if ve.craft_make(&s.inv, RECIPES[in_.craft - 1], stations(s)) { s.crafted += 1; s.events += {.Craft} }
    }
    if in_.build {
        f := fwd_of(s.yaw)
        if .Shelter not_in s.built && ve.inventory_count(&s.inv, "shelter kit") > 0 {
            at := s.kcc.pos + f * 3
            at.y = ve.world_stream_height(&s.ws, at.x, at.z)
            ve.world_stream_place(&s.ws, KIND_SHELTER, at, s.yaw)
            ve.inventory_remove(&s.inv, "shelter kit")
            s.shelter = ve.world_stream_world_pos(&s.ws, at)
            s.built += {.Shelter}
            s.events += {.Build}
        } else if .Fire not_in s.built && ve.inventory_count(&s.inv, "campfire kit") > 0 {
            at := s.kcc.pos + f * 2
            at.y = ve.world_stream_height(&s.ws, at.x, at.z)
            ve.world_stream_place(&s.ws, KIND_CAMPFIRE, at, 0)
            ve.inventory_remove(&s.inv, "campfire kit")
            s.fire = ve.world_stream_world_pos(&s.ws, at)
            s.built += {.Fire}
            s.events += {.Build}
        }
    }
    if in_.eat {
        if ve.inventory_remove(&s.inv, "stew") {
            s.hunger = min(s.hunger + 45, 100)
            s.events += {.Eat}
        } else if ve.inventory_remove(&s.inv, "berries") {
            s.hunger = min(s.hunger + 10, 100)
            s.events += {.Eat}
        }
    }
    // body: hunger, warmth, health
    ve.health_tick(&s.hp, STEP)
    s.hunger = max(s.hunger - 0.18 * STEP, 0)
    p := s.kcc.pos
    s.warm = (.Shelter in s.built && linalg.length((shelter_local(s) - p).xz) < SHELTER_WARM) || (.Fire in s.built && linalg.length((fire_local(s) - p).xz) < FIRE_WARM)
    s.cold = (night || bad_weather(s) || s.kcc.swimming) && !s.warm
    hurt := f32(0)
    if s.cold { hurt += night ? 1.2 : 0.5 }
    if s.hunger <= 0 { hurt += 0.6 }
    if hurt > 0 {
        s.hp.hp = max(s.hp.hp - hurt * STEP, 0)
        if s.steps % 60 == 0 { s.events += {.Hurt} }
        if s.hp.hp <= 0 { s.hp.dead = true }
    } else if s.hunger > 40 {
        ve.health_heal(&s.hp, 0.5 * STEP)
    }
    switch {
    case s.hp.dead:
        s.outcome = .Lose
        s.why = s.hunger <= 0 ? "starved" : "the cold"
        s.events += {.Lose}
    case s.nights >= NIGHTS_TO_WIN && .Shelter in s.built:
        s.outcome, s.why = .Win, "rescued"
        s.events += {.Win}
    }
}

// ---------------------------------------------------------------------------
// The island saved: the stream's edits (felled trees, the shelter, the fire),
// the bag, the body, the clock and where the player stands.

SAVE_MAGIC :: 0x43535459 // "CSTY"
SAVE_VERSION :: 1

island_save :: proc(s: ^Sim, allocator := context.allocator) -> []u8 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    world := ve.world_stream_save(&s.ws, context.temp_allocator)
    ve.ser_write_bytes(&w, world)
    ve.inventory_write(&w, &s.inv)
    pw := ve.world_stream_world_pos(&s.ws, s.kcc.pos)
    for v in pw { ve.ser_write_f64(&w, v) }
    ve.ser_write_f32(&w, s.yaw)
    ve.ser_write_f32(&w, s.hp.hp)
    ve.ser_write_f32(&w, s.hunger)
    ve.ser_write_i32(&w, i32(s.env.clock.day))
    ve.ser_write_f32(&w, s.env.clock.hour)
    ve.ser_write_i32(&w, i32(s.nights))
    ve.ser_write_u8(&w, transmute(u8)s.built)
    for v in s.shelter { ve.ser_write_f64(&w, v) }
    for v in s.fire { ve.ser_write_f64(&w, v) }
    return ve.ser_container_pack(SAVE_MAGIC, SAVE_VERSION, w.buf[:], allocator)
}

// Into a fresh sim (sim_init with the same seed).
island_load :: proc(s: ^Sim, blob: []u8) -> bool {
    payload, _, err := ve.ser_container_open(blob, SAVE_MAGIC)
    if err != .None { return false }
    r := ve.ser_reader(payload)
    world := ve.ser_read_bytes(&r)
    if r.err || !ve.world_stream_load(&s.ws, world) { return false }
    if !ve.inventory_read(&r, &s.inv) { return false }
    pw: [3]f64
    for &v in pw { v = ve.ser_read_f64(&r) }
    s.yaw = ve.ser_read_f32(&r)
    s.hp.hp = ve.ser_read_f32(&r)
    s.hunger = ve.ser_read_f32(&r)
    day := int(ve.ser_read_i32(&r))
    hour := ve.ser_read_f32(&r)
    s.nights = int(ve.ser_read_i32(&r))
    s.built = transmute(type_of(s.built))ve.ser_read_u8(&r)
    for &v in s.shelter { v = ve.ser_read_f64(&r) }
    for &v in s.fire { v = ve.ser_read_f64(&r) }
    if r.err { return false }
    ve.env_clock_set(&s.env.clock, day, hour)
    s.env.sky = ve.env_sky(s.env.clock, s.env.params)
    s.was_night = is_night(s)
    p := ve.world_stream_local_pos(&s.ws, pw)
    ve.world_stream_prime(&s.ws, p)
    p = ve.world_stream_local_pos(&s.ws, pw) // the prime may have moved the origin
    ve.r3d_kcc_place(&s.kcc, &s.col, p + {0, 0.6, 0})
    return true
}

sim_check :: proc(s: ^Sim) -> (bool, string) {
    p := s.kcc.pos
    for v in p { if !(abs(v) < 1e5) { return false, "the player's position blew up" } }
    if abs(p.x) > s.desc.origin_threshold + 64 || abs(p.z) > s.desc.origin_threshold + 64 { return false, "the floating origin fell behind" }
    if s.hp.hp < 0 || s.hp.hp > s.hp.max_hp || s.hunger < 0 || s.hunger > 100 { return false, "health or hunger out of range" }
    if !s.kcc.swimming {
        g := ve.world_stream_height(&s.ws, p.x, p.z)
        if p.y < g - 0.6 { return false, "the player fell under the ground" }
    }
    for st in s.inv.stacks { if st.count <= 0 { return false, "an empty stack in the bag" } }
    if len(s.col.tiles) != len(s.ws.cells) { return false, "collision tiles out of step with the cells" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: u64) { h^ = (h^ ~ v) * 1099511628211 }
    w := ve.world_stream_world_pos(&s.ws, s.kcc.pos)
    mix(&h, transmute(u64)w.x); mix(&h, transmute(u64)w.z)
    mix(&h, u64(transmute(u32)s.hp.hp)); mix(&h, u64(transmute(u32)s.hunger))
    for st in s.inv.stacks { mix(&h, u64(len(st.id))); mix(&h, u64(st.count)) }
    mix(&h, u64(s.steps)); mix(&h, u64(s.nights)); mix(&h, u64(transmute(u8)s.built))
    // the edit logs (what was taken and placed), in any order (map order)
    sum := u64(0)
    for k, we in s.ws.edits {
        e := (u64(u32(k.x)) * 0x9E3779B1 + u64(u32(k.y))) * 1099511628211
        for ed in we.edits { e = (e ~ ed.id ~ u64(ed.kind) << 56 ~ u64(transmute(u32)ed.pos.x) << 20) * 1099511628211 }
        sum += e
    }
    mix(&h, sum)
    return h
}

// ---------------------------------------------------------------------------
// Pilots: the good one makes an axe, gathers for a shelter and a campfire,
// builds them, keeps fed (berries, then stew at the fire) and spends nights
// and bad weather inside; the bad one stands on the beach.

Pilot :: struct {
    good:  bool,
    stuck: f32,
    last:  [3]f32,
    side:  f32,
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    if !pl.good { return }
    p := s.kcc.pos
    steer :: proc(s: ^Sim, in_: ^Sim_Input, dir: [3]f32) {
        if linalg.length(dir.xz) < 1e-4 { return }
        in_.look = clamp(ve.r3d_wrap_pi(yaw_of(dir) - s.cam_yaw) * 4, -1, 1)
        f := fwd_of(s.cam_yaw)
        r := [3]f32{-f.z, 0, f.x}
        d := linalg.normalize(dir)
        in_.move = {linalg.dot(d, r), linalg.dot(d, f)}
    }
    go :: proc(pl: ^Pilot, s: ^Sim, in_: ^Sim_Input, to: [3]f32) {
        p := s.kcc.pos
        d := to - p
        d.y = 0
        steer(s, in_, d)
        in_.sprint = linalg.length(d) > 6
        if s.steps % 60 == 0 {
            if linalg.length((p - pl.last).xz) < 1 { pl.stuck = 1.2; pl.side = pl.side >= 0 ? -1 : 1 }
            pl.last = p
        }
        if pl.stuck > 0 {
            pl.stuck -= STEP
            r := [3]f32{-d.z, 0, d.x} * pl.side
            steer(s, in_, linalg.normalize(d) + linalg.normalize(r) * 1.5)
        }
    }
    press := s.steps % 2 == 0 // presses, not holds
    count :: proc(s: ^Sim, id: string) -> int { return ve.inventory_count(&s.inv, id) }
    // eat when hungry
    if s.hunger < 60 && (count(s, "stew") > 0 || count(s, "berries") > 0) && press { in_.eat = true; return }
    // nights and bad weather: home
    if .Shelter in s.built && (is_night(s) || bad_weather(s) || s.hp.hp < 40) {
        // a stew first, when at the fire with berries
        if .Fire in s.built && count(s, "berries") >= 3 && len(stations(s)) > 0 && press { in_.craft = 4; return }
        sh := shelter_local(s)
        if linalg.length((sh - p).xz) > 1.5 { go(pl, s, &in_, sh) }
        return
    }
    // craft what can be made, in order
    for want, i in ([?]string{"axe", "shelter kit", "campfire kit"}) {
        if count(s, want) > 0 { continue }
        if i == 1 && .Shelter in s.built { continue }
        if i == 2 && .Fire in s.built { continue }
        if ve.craft_can(&s.inv, RECIPES[i]) && press { in_.craft = i + 1; return }
    }
    // build what is in the bag (the shelter where we stand, the fire beside it)
    if count(s, "shelter kit") > 0 && press { in_.build = true; return }
    if count(s, "campfire kit") > 0 && .Shelter in s.built {
        sh := shelter_local(s)
        if linalg.length((sh - p).xz) > 4.5 { go(pl, s, &in_, sh); return }
        if press { in_.build = true }
        return
    }
    // what to gather next
    kind := -1
    m: [ve.CRAFT_INPUTS]ve.Item_Stack
    switch {
    case count(s, "axe") == 0: m = ve.craft_missing(&s.inv, RECIPES[0])
    case .Shelter not_in s.built: m = ve.craft_missing(&s.inv, RECIPES[1])
    case .Fire not_in s.built: m = ve.craft_missing(&s.inv, RECIPES[2])
    }
    for st in m {
        if st.count <= 0 { continue }
        kind = st.id == "wood" ? KIND_CONIFER : KIND_BOULDER
        break
    }
    if kind < 0 && (count(s, "berries") < 9 || s.hunger < 70) { kind = KIND_BUSH }
    if kind < 0 {
        // stocked: wait by the shelter
        if .Shelter in s.built {
            sh := shelter_local(s)
            if linalg.length((sh - p).xz) > 2 { go(pl, s, &in_, sh) }
        }
        return
    }
    if _, ok := gather_target(s, kind); ok { in_.interact = true; return }
    // walk to the nearest of that kind
    hits := make([dynamic]ve.World_Prop_Hit, context.temp_allocator)
    ve.world_stream_props_near(&s.ws, p, 90, &hits)
    for h in hits {
        k := int(s.ws.cells[h.key].props[h.index].kind)
        if k == kind || (kind == KIND_CONIFER && k == KIND_BROADLEAF) {
            if abs(ve.world_stream_height(&s.ws, h.pos.x, h.pos.z) - p.y) > 12 { continue } // not up a cliff
            go(pl, s, &in_, h.pos)
            return
        }
    }
    return
}
