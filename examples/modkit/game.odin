package modkit

// The game without a renderer: a round keep where waves of wisps and brutes
// drift in from the rim and the warden strikes them down. Everything a mod
// may change lives in data/game.json (the player, the enemy kinds, the
// waves), read through the engine's mod layer (mod.odin): every active mod's
// patch for game.json is merged over it in load order. The mods' scripts run
// on the engine's script VM (script.odin) under their budgets; the game hands
// them events (start, wave, kill, hurt, clear), game variables ($hp is
// theirs to change; $hp_max, $wave, $waves, $kills and $alive are read-only)
// and two functions of its own: spawn(kind, degrees) and count(kind).

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import ve "voidengine:core"

STEP        :: f32(1.0 / 60)
ARENA       :: f32(15)  // the keep's floor: a disc of this radius
PLAYER_R    :: f32(0.5)
MAX_ENEMIES :: 64
SPAWN_R     :: ARENA - 0.5
TIME_LIMIT  :: f32(240)

BASE_JSON :: #load("data/game.json")

// The folder the example mods ship in, next to these sources (a game made
// with tools/new-game.sh --kind modkit brings its own copy).
mods_dir_default :: proc() -> string {
    p, _ := filepath.join({#directory, "mods"}, context.temp_allocator)
    return p
}

Player_Def :: struct {
    hp:              f32,
    speed:           f32,
    strike_radius:   f32,
    strike_cooldown: f32,
    strike_damage:   f32,
    drain:           f32, // health the night cold takes each second
}

Enemy_Def :: struct {
    hp:     f32,
    speed:  f32,
    damage: f32,
    radius: f32,
    score:  int,
    color:  [3]f32,
}

Wave_Def :: struct {
    wisp:  int,
    brute: int,
    gap:   f32, // seconds between spawns
    burst: int, // enemies per spawn (from around the rim at once)
}

Game_Data :: struct {
    title_line: string,
    player:     Player_Def,
    enemies:    map[string]Enemy_Def,
    waves:      []Wave_Def,
    rest:       f32, // seconds between waves
}

Kind :: struct { name: string, def: Enemy_Def }

Enemy :: struct {
    kind:   int,
    pos:    [2]f32,
    vel:    [2]f32, // knockback
    hp:     f32,
    flash:  f32,
    by_mod: bool, // spawned by a script
}

Sim_Event :: enum { Strike, Kill, Hurt, Wave, Mod_Say, Win, Lose }

Sim_Input :: struct {
    move:   [2]f32, // x right, y forward (towards -z)
    strike: bool,
}

Sim :: struct {
    arena:     virtual.Arena,
    alloc:     mem.Allocator,
    data:      Game_Data,
    kinds:     [dynamic]Kind, // sorted by name
    mods_on:   bool,
    mods:      Mod_Info,
    set:       ve.Mod_Set,
    rt:        ve.Mod_Runtime,
    seed:      u64,
    rng:       ve.Rng,
    pos:       [2]f32,
    facing:    f32, // radians: 0 looks towards -z
    hp:        f32,
    cooldown:  f32,
    swing:     f32, // seconds since the last strike (for the renderer)
    enemies:   [dynamic]Enemy,
    wave:      int, // 1-based; 0 before the first
    queue:     [dynamic]int, // kinds left to spawn this wave
    spawn_t:   f32,
    rest_t:    f32,
    time:      f32,
    steps:     int,
    kills:     int,
    score:     int,
    hurt:      f32, // damage taken
    mod_spawns: int,
    mod_heal:  f32, // health the scripts gave back
    outcome:   ve.Game_Outcome,
    why:       string,
    events:    bit_set[Sim_Event],
    struck:    [dynamic][2]f32, // this step's kills (the renderer's bursts)
    script_peak: int, // the most script instructions in one step (timers, events and handlers)
}

Mod_Info :: struct {
    found, active, scripts: int,
    load_us: f64,
    patched: bool, // a mod changed game.json
}

// The data: game.json with every active mod's patch over it.
data_load :: proc(s: ^Sim) -> bool {
    text := string(BASE_JSON)
    if s.mods_on {
        t, ok := ve.mod_data(&s.set, "game.json", BASE_JSON, s.alloc)
        if !ok { return false }
        for mi in s.set.order { if "game.json" in s.set.mods[mi].manifest.data { s.mods.patched = true } }
        text = t
    }
    if err := json.unmarshal_string(text, &s.data, allocator = s.alloc); err != nil {
        fmt.eprintln("modkit: game.json:", err)
        return false
    }
    clear(&s.kinds)
    for name, def in s.data.enemies { append(&s.kinds, Kind{name, def}) }
    slice.sort_by(s.kinds[:], proc(a, b: Kind) -> bool { return a.name < b.name })
    return len(s.kinds) > 0 && len(s.data.waves) > 0 && s.data.player.hp > 0
}

kind_index :: proc(s: ^Sim, name: string) -> int {
    for k, i in s.kinds { if k.name == name { return i } }
    return -1
}

// mods_dir "" plays the game as shipped, without mods.
// off: the ids of mods the player switched off.
sim_init :: proc(s: ^Sim, seed: u64, mods_dir: string, off: []string = nil) {
    _ = virtual.arena_init_growing(&s.arena)
    s.alloc = virtual.arena_allocator(&s.arena)
    s.seed = seed
    s.rng = ve.rng_make(ve.rng_seed_derive(seed, 7))
    s.mods_on = len(mods_dir) > 0
    if s.mods_on {
        s.mods.found = ve.mod_set_scan(&s.set, mods_dir)
        for id in off { ve.mod_enable(&s.set, id, false) }
        s.mods.active = len(s.set.order)
    }
    if !data_load(s) {
        // a mod broke the data: play the game as shipped (the report says why)
        free_all(s.alloc)
        s.data = {}
        s.mods.patched = false
        _ = json.unmarshal(BASE_JSON, &s.data, allocator = s.alloc)
        clear(&s.kinds)
        for name, def in s.data.enemies { append(&s.kinds, Kind{name, def}) }
        slice.sort_by(s.kinds[:], proc(a, b: Kind) -> bool { return a.name < b.name })
    }
    s.hp = s.data.player.hp
    s.rest_t = 1.5
    if s.mods_on {
        ve.mod_runtime_init(&s.rt, &s.set, s, seed = seed)
        ve.mod_runtime_api_add(&s.rt, "spawn", api_spawn, 1, 2, "spawn(kind, degrees = random): an enemy of that kind on the rim; false when the keep is full")
        ve.mod_runtime_api_add(&s.rt, "count", api_count, 0, 1, "count(kind = all): the enemies alive (of that kind)")
        vars_sync(s)
        s.mods.scripts = ve.mod_runtime_load(&s.rt)
        s.mods.load_us = s.set.load_us + s.rt.stats.load_us
        fire(s, "start")
    }
}

sim_destroy :: proc(s: ^Sim) {
    if s.mods_on {
        ve.mod_runtime_destroy(&s.rt)
        ve.mod_set_destroy(&s.set)
    }
    delete(s.kinds); delete(s.enemies); delete(s.queue); delete(s.struck)
    virtual.arena_destroy(&s.arena)
    s^ = {}
}

// --- the mods' side -----------------------------------------------------------

api_spawn :: proc(vm: ^ve.Script_VM, a: []ve.Script_Value) -> (ve.Script_Value, string) {
    s := (^Sim)(ve.mod_runtime_user(vm))
    if a[0].kind != .Str { return {}, "spawn: the kind must be a string" }
    k := kind_index(s, a[0].s)
    if k < 0 { return {}, fmt.tprintf("spawn: no enemy kind %q", a[0].s) }
    ang := ve.rng_range_f(&s.rng, 0, math.TAU)
    if len(a) > 1 {
        if a[1].kind != .Num { return {}, "spawn: degrees must be a number" }
        ang = f32(math.to_radians(a[1].n))
    }
    if !spawn(s, k, ang, true) { return ve.script_bool(false), "" }
    s.mod_spawns += 1
    return ve.script_bool(true), ""
}

api_count :: proc(vm: ^ve.Script_VM, a: []ve.Script_Value) -> (ve.Script_Value, string) {
    s := (^Sim)(ve.mod_runtime_user(vm))
    k := -1
    if len(a) > 0 && a[0].kind == .Str && len(a[0].s) > 0 {
        k = kind_index(s, a[0].s)
        if k < 0 { return {}, fmt.tprintf("count: no enemy kind %q", a[0].s) }
    }
    n := 0
    for e in s.enemies { if k < 0 || e.kind == k { n += 1 } }
    return ve.script_num(f64(n)), ""
}

vars_sync :: proc(s: ^Sim) {
    rt := &s.rt
    ve.mod_var_set(rt, "hp", ve.script_num(f64(s.hp)))
    ve.mod_var_set(rt, "hp_max", ve.script_num(f64(s.data.player.hp)), locked = true)
    ve.mod_var_set(rt, "wave", ve.script_num(f64(s.wave)), locked = true)
    ve.mod_var_set(rt, "waves", ve.script_num(f64(len(s.data.waves))), locked = true)
    ve.mod_var_set(rt, "kills", ve.script_num(f64(s.kills)), locked = true)
    ve.mod_var_set(rt, "alive", ve.script_num(f64(len(s.enemies))), locked = true)
}

// The scripts may change $hp: read it back (clamped to the player's range).
vars_back :: proc(s: ^Sim) {
    hp := f32(ve.mod_var_num(&s.rt, "hp", f64(s.hp)))
    hp = clamp(hp, 0, s.data.player.hp)
    if hp > s.hp { s.mod_heal += hp - s.hp }
    s.hp = hp
}

fire :: proc(s: ^Sim, event: string, args: ..ve.Script_Value) {
    if !s.mods_on { return }
    vars_sync(s)
    n := len(s.rt.messages)
    ve.mod_runtime_fire(&s.rt, event, ..args)
    vars_back(s)
    if len(s.rt.messages) != n { s.events += {.Mod_Say} }
}

// --- the round ------------------------------------------------------------------

spawn :: proc(s: ^Sim, kind: int, ang: f32, by_mod := false) -> bool {
    if len(s.enemies) >= MAX_ENEMIES { return false }
    d := s.kinds[kind].def
    append(&s.enemies, Enemy{kind = kind, pos = {math.sin(ang), -math.cos(ang)} * SPAWN_R, hp = d.hp, by_mod = by_mod})
    return true
}

wave_start :: proc(s: ^Sim) {
    s.wave += 1
    w := s.data.waves[s.wave - 1]
    clear(&s.queue)
    wisp, brute := kind_index(s, "wisp"), kind_index(s, "brute")
    // brutes come in the middle of the wave, the wisps around them
    for i in 0 ..< max(w.wisp, 0) {
        if brute >= 0 && w.brute > 0 && i == w.wisp / 2 { for _ in 0 ..< w.brute { append(&s.queue, brute) } }
        if wisp >= 0 { append(&s.queue, wisp) }
    }
    if brute >= 0 && w.wisp == 0 { for _ in 0 ..< w.brute { append(&s.queue, brute) } }
    s.spawn_t = 0
    s.events += {.Wave}
    fire(s, "wave", ve.script_num(f64(s.wave)))
}

// Out of the Level tab's pieces (the arena floor is flat: anything too tall to step over is a wall).
level_push :: proc(p: [2]f32, r: f32) -> [2]f32 { return ve.scene_level_push(&studio_level, {p.x, 0, p.y}, r, 1.8).xz }

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    clear(&s.struck)
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    s.swing += STEP
    if s.mods_on {
        n := len(s.rt.messages)
        vars_sync(s)
        ve.mod_runtime_tick(&s.rt, STEP)
        vars_back(s)
        if len(s.rt.messages) > n { s.events += {.Mod_Say} }
        ve.mod_runtime_events_clear(&s.rt)
    }
    pd := s.data.player
    // the warden
    mv := in_.move
    if l := linalg.length(mv); l > 1 { mv /= l }
    if linalg.length(mv) > 0.05 { s.facing = math.atan2(mv.x, mv.y) }
    s.pos = level_push(s.pos + {mv.x, -mv.y} * pd.speed * STEP, PLAYER_R)
    if l := linalg.length(s.pos); l > ARENA - PLAYER_R { s.pos *= (ARENA - PLAYER_R) / l }
    s.cooldown = max(s.cooldown - STEP, 0)
    if s.wave > 0 { s.hp = max(s.hp - pd.drain * STEP, 0) }
    if in_.strike && s.cooldown <= 0 {
        s.cooldown = pd.strike_cooldown
        s.swing = 0
        s.events += {.Strike}
        for &e in s.enemies {
            d := e.pos - s.pos
            l := linalg.length(d)
            if l > pd.strike_radius + s.kinds[e.kind].def.radius { continue }
            e.hp -= pd.strike_damage
            e.flash = 0.15
            if l > 1e-3 { e.vel += d / l * 9 / max(s.kinds[e.kind].def.radius * 2, 0.5) }
        }
    }
    // the enemies
    for i := 0; i < len(s.enemies); {
        e := &s.enemies[i]
        d := s.kinds[e.kind].def
        e.flash = max(e.flash - STEP, 0)
        if e.hp <= 0 {
            s.kills += 1
            s.score += d.score
            s.events += {.Kill}
            append(&s.struck, e.pos)
            name := s.kinds[e.kind].name
            ordered_remove(&s.enemies, i)
            fire(s, "kill", ve.script_str(name))
            continue
        }
        to := s.pos - e.pos
        l := linalg.length(to)
        if l < d.radius + PLAYER_R {
            s.hp = max(s.hp - d.damage, 0)
            s.hurt += d.damage
            s.events += {.Hurt}
            append(&s.struck, e.pos)
            ordered_remove(&s.enemies, i)
            fire(s, "hurt", ve.script_num(f64(d.damage)))
            continue
        }
        e.pos += (to / max(l, 1e-3) * d.speed + e.vel) * STEP
        e.vel *= math.exp(-STEP * 6)
        i += 1
    }
    // keep them apart
    for i in 0 ..< len(s.enemies) {
        for j in i + 1 ..< len(s.enemies) {
            a, b := &s.enemies[i], &s.enemies[j]
            r := s.kinds[a.kind].def.radius + s.kinds[b.kind].def.radius
            d := b.pos - a.pos
            l := linalg.length(d)
            if l >= r || l < 1e-4 { continue }
            push := d / l * (r - l) * 0.5
            a.pos -= push
            b.pos += push
        }
    }
    for &e in s.enemies {
        e.pos = level_push(e.pos, s.kinds[e.kind].def.radius)
        if l := linalg.length(e.pos); l > ARENA { e.pos *= ARENA / l }
    }
    // the waves
    if len(s.queue) > 0 {
        s.spawn_t -= STEP
        if s.spawn_t <= 0 {
            w := s.data.waves[s.wave - 1]
            base := ve.rng_range_f(&s.rng, 0, math.TAU)
            n := max(w.burst, 1)
            for k in 0 ..< n {
                if len(s.queue) == 0 { break }
                if !spawn(s, s.queue[0], base + f32(k) * math.TAU / f32(n) + ve.rng_range_f(&s.rng, -0.3, 0.3)) { break }
                ordered_remove(&s.queue, 0)
            }
            s.spawn_t = max(w.gap, 0.05)
        }
    } else if len(s.enemies) == 0 {
        if s.wave > 0 && s.rest_t <= 0 { fire(s, "clear", ve.script_num(f64(s.wave))) }
        if s.wave >= len(s.data.waves) {
            s.outcome, s.why = .Win, "every wave held"
            s.events += {.Win}
        } else {
            if s.rest_t <= 0 { s.rest_t = max(s.data.rest, 0.5) }
            s.rest_t -= STEP
            if s.rest_t <= 0 { wave_start(s) }
        }
    }
    if s.mods_on {
        n := 0
        for vm in s.rt.vms { n += vm.stats.tick_instructions }
        s.script_peak = max(s.script_peak, n)
    }
    if s.hp <= 0 {
        s.outcome, s.why = .Lose, "overrun"
        s.events += {.Lose}
    } else if s.time >= TIME_LIMIT && s.outcome == .None {
        s.outcome, s.why = .Lose, "out of time"
        s.events += {.Lose}
    }
}

sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    if s.hp < 0 || s.hp > s.data.player.hp { return false, "health out of range" }
    if len(s.enemies) > MAX_ENEMIES { return false, "too many enemies" }
    if linalg.length(s.pos) > ARENA + 1e-3 { return false, "the warden left the keep" }
    for e in s.enemies {
        if !(linalg.length(e.pos) <= ARENA + 1e-3) { return false, "an enemy left the keep" }
    }
    if s.mods_on && s.script_peak > s.rt.limits.instructions * max(len(s.rt.vms), 1) { return false, "the scripts ran past their budget" }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := u64(14695981039346656037)
    mix :: proc(h: ^u64, v: u64) { h^ = (h^ ~ v) * 1099511628211 }
    q :: proc(f: f32) -> u64 { return u64(i64(f * 1000)) }
    mix(&h, q(s.pos.x)); mix(&h, q(s.pos.y)); mix(&h, q(s.hp))
    mix(&h, u64(s.kills)); mix(&h, u64(s.wave)); mix(&h, u64(s.steps)); mix(&h, u64(s.mod_spawns))
    for e in s.enemies { mix(&h, u64(e.kind)); mix(&h, q(e.pos.x)); mix(&h, q(e.pos.y)); mix(&h, q(e.hp)) }
    if s.mods_on { for k in ([?]string{"hp", "heals", "brutes"}) { mix(&h, u64(i64(ve.mod_var_num(&s.rt, k) * 1000))) } }
    return h
}

// The pilots for the checks and the shots. The good one keeps to the middle,
// backs away from a crowd and strikes when something is in reach; the bad
// one walks to the rim and never strikes.
Pilot :: struct { good: bool }

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    pd := s.data.player
    if !pl.good {
        goal := [2]f32{ARENA - 1.5, 0}
        d := goal - s.pos
        if linalg.length(d) > 0.3 { d = linalg.normalize(d); in_.move = {d.x, -d.y} }
        return
    }
    away := [2]f32{}
    reach := 0
    near := f32(1e9)
    for e in s.enemies {
        r := s.kinds[e.kind].def.radius
        d := s.pos - e.pos
        l := linalg.length(d)
        if l <= pd.strike_radius + r - 0.15 { reach += 1 }
        near = min(near, l - r)
        if l < pd.strike_radius * 2.2 { away += d / max(l * l, 0.25) }
    }
    in_.strike = reach > 0 && s.cooldown <= 0
    mv := [2]f32{}
    if s.cooldown > 0.05 && near < pd.strike_radius + 0.4 {
        mv = away
    } else if reach == 0 && near < pd.strike_radius * 2 {
        mv = -away * 0.5 // step into reach of the nearest
    }
    mv += -s.pos * 0.08 // home to the middle
    if l := linalg.length(mv); l > 0.05 { mv /= max(l, 1) } else { mv = {} }
    in_.move = {mv.x, -mv.y}
    return
}
