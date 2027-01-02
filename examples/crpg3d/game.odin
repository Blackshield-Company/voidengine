package crpg3d

// The simulation: a party of four on the village navmesh. Real time while
// exploring (nav agents, formation, bandit perception), turns once a hostile
// is aware (initiative, a movement budget per turn on navmesh paths, d20
// attacks and heals), and back. Interactables run dialogue scripts with d20
// skill checks. Deterministic from the seed; no drawing (render.odin).

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "voidengine:core"

STEP :: f32(1) / 30
NAV_MASK :: u32(1 << 7)
REACH :: f32(1.9)   // melee reach, metres
SPEED :: f32(9)     // metres of movement per turn
WALK :: f32(3.2)    // m/s while exploring

Kind :: enum u8 { Fighter, Rogue, Cleric, Ranger, Captain, Cutthroat, Archer, Villager }

Actor :: struct {
    name:     string,
    kind:     Kind,
    hostile:  bool,
    hp, hp_max, ac, attack: int,
    damage:   ve.Dice,
    range:    f32,    // > REACH: ranged
    init_bonus: int,
    heals:    int,    // healing left (the cleric)
    skills:   [Skill]int,
    agent:    ve.Nav_Agent,
    facing:   f32,    // yaw, 0 = +Z
    alive:    bool,
    sense:    ve.Perception, // hostiles
    last_path: [dynamic][3]f32, // the last turn's move (drawing)
}

Skill :: enum u8 { Persuasion, Lockpick, Athletics, Perception }
SKILL_NAMES := [Skill]string{.Persuasion = "persuasion", .Lockpick = "lockpick", .Athletics = "athletics", .Perception = "perception"}

Flag :: enum u8 { Quest, Reward, Chest, Knows, Road_Clear, Potion, Done }
FLAG_VARS := [Flag]string{.Quest = "quest", .Reward = "reward", .Chest = "chest", .Knows = "knows", .Road_Clear = "road_clear", .Potion = "potion", .Done = "done"}

Interactable :: struct { name, label: string, pos, stand: [3]f32, used: bool }

Box :: struct { lo, hi: [3]f32, kind: u8 } // kind: 0 wall, 1 roof, 2 stone, 3 wood

Sim :: struct {
    seed:     u64,
    rng:      ve.Rng,
    boxes:    [dynamic]Box,
    world:    ve.R3D_Collision_World,
    nav:      ve.Nav_Mesh,
    actors:   [dynamic]Actor,
    party:    ve.Party,
    enc:      ve.Encounter,
    init:     ve.Initiative,
    budget:   f32,  // metres left for the actor whose turn it is
    acted:    bool, // its action is spent
    turns:    int,
    stage:    int,  // autopilot: 0 Ilse, 1 chest, 2 camp, 3 gate, 4 done
    flags:    [Flag]int,
    things:   [dynamic]Interactable,
    script:   ve.Dialogue_Script,
    talk:     ve.Dialogue_Runner,
    talking:  bool,
    talker:   string, // who made the last check
    time:     f32,
    steps:    int,
    checks, passes, attacks, hits, crits, heals: int,
    log:      [dynamic]string,
    bad:      [dynamic]string,
    choice_rng: ve.Rng, // the autopilot's dialogue choices
}

V :: proc(x, z: f32) -> [3]f32 { return {x, 0, z} }

party_def := [4]Actor{
    {name = "Aldric", kind = .Fighter, hp = 26, ac = 17, attack = 5, damage = {1, 10, 3}, range = REACH, init_bonus = 1, skills = #partial {.Athletics = 5, .Persuasion = 1}},
    {name = "Sera", kind = .Rogue, hp = 19, ac = 14, attack = 6, damage = {1, 6, 4}, range = REACH, init_bonus = 4, skills = #partial {.Lockpick = 7, .Persuasion = 4, .Athletics = 1}},
    {name = "Brother Osk", kind = .Cleric, hp = 21, ac = 16, attack = 4, damage = {1, 8, 2}, range = REACH, init_bonus = 0, heals = 3, skills = #partial {.Persuasion = 3}},
    {name = "Wren", kind = .Ranger, hp = 20, ac = 14, attack = 6, damage = {1, 8, 3}, range = 18, init_bonus = 3, skills = #partial {.Perception = 5}},
}
bandit_def := [4]Actor{
    {name = "Brannoc", kind = .Captain, hostile = true, hp = 30, ac = 15, attack = 5, damage = {1, 10, 3}, range = REACH, init_bonus = 2},
    {name = "Cutthroat", kind = .Cutthroat, hostile = true, hp = 13, ac = 13, attack = 4, damage = {1, 6, 2}, range = REACH, init_bonus = 2},
    {name = "Cutthroat", kind = .Cutthroat, hostile = true, hp = 13, ac = 13, attack = 4, damage = {1, 6, 2}, range = REACH, init_bonus = 2},
    {name = "Archer", kind = .Archer, hostile = true, hp = 11, ac = 12, attack = 4, damage = {1, 8, 2}, range = 16, init_bonus = 3},
}

CAMP :: [3]f32{15, 0, 7}

sim_init :: proc(s: ^Sim, seed: u64) -> bool {
    s^ = {}
    s.seed = seed
    s.rng = ve.rng_make(seed)
    s.choice_rng = ve.rng_make(seed * 31 + 7)
    // the village: houses (walls + roofs), the shrine, the old mill, a well, the gate posts
    house :: proc(s: ^Sim, x, z, w, d: f32) {
        append(&s.boxes, Box{lo = {x - w / 2, 0, z - d / 2}, hi = {x + w / 2, 3.2, z + d / 2}, kind = 0})
        append(&s.boxes, Box{lo = {x - w / 2 - 0.4, 3.2, z - d / 2 - 0.4}, hi = {x + w / 2 + 0.4, 3.7, z + d / 2 + 0.4}, kind = 1})
    }
    house(s, -11, -9, 6, 5)
    house(s, 7, -12, 5, 6)
    house(s, -13, 5, 5, 5)
    house(s, 1, 11, 6, 4)
    append(&s.boxes, Box{lo = {-6, 0, -15.5}, hi = {-2, 2.6, -13.5}, kind = 2})  // shrine wall
    append(&s.boxes, Box{lo = {19, 0, 9}, hi = {24, 6.5, 15}, kind = 2})         // the old mill
    append(&s.boxes, Box{lo = {-1, 0, -1}, hi = {1, 0.9, 1}, kind = 2})          // the well
    append(&s.boxes, Box{lo = {17.5, 0, -17}, hi = {18.3, 3.2, -16.2}, kind = 3}) // gate posts
    append(&s.boxes, Box{lo = {21.7, 0, -17}, hi = {22.5, 3.2, -16.2}, kind = 3})
    append(&s.boxes, Box{lo = {13, 0, 1}, hi = {15.5, 1.1, 2.2}, kind = 3})      // camp crates
    tris := make([dynamic]ve.R3D_Tri)
    append(&tris, ve.r3d_tri_make({-26, 0, -26}, {-26, 0, 26}, {26, 0, 26}, NAV_MASK), ve.r3d_tri_make({-26, 0, -26}, {26, 0, 26}, {26, 0, -26}, NAV_MASK))
    for b in s.boxes { if b.kind != 1 { box_tris(&tris, b.lo, b.hi) } }
    ve.r3d_world_add_mesh(&s.world, tris)
    ve.scene_level_collide(&studio_level, &s.world, NAV_MASK) // before the navmesh, so paths go round and over it
    ok: bool
    if s.nav, ok = ve.nav_mesh_build(&s.world, {-26, -1, -26}, {26, 8, 26}, NAV_MASK); !ok { return false }
    // actors
    starts := [4][3]f32{V(-17, 15), V(-18.5, 16.5), V(-16, 16.8), V(-19, 14)}
    for a, i in party_def {
        v := a
        v.hp_max, v.alive = v.hp, true
        v.agent = {pos = starts[i], speed = WALK, radius = 0.45}
        v.facing = math.PI * 0.75
        append(&s.actors, v)
        append(&s.party.members, i)
    }
    ve.party_select_all(&s.party)
    camp := [4][3]f32{CAMP + {0.8, 0, 1.8}, CAMP + {-1.6, 0, -0.8}, CAMP + {-0.4, 0, -2.6}, CAMP + {2.4, 0, -1.2}}
    for a, i in bandit_def {
        v := a
        v.hp_max, v.alive = v.hp, true
        v.agent = {pos = camp[i], speed = WALK, radius = 0.45}
        v.facing = -math.PI / 2 - 0.3 + f32(i) * 0.25 // watching the village road (west)
        ve.perception_init(&v.sense)
        append(&s.actors, v)
    }
    append(&s.things, Interactable{name = "Ilse", label = "ilse", pos = V(-3, 3), stand = V(-4.6, 4.4)})
    append(&s.things, Interactable{name = "Shrine chest", label = "chest", pos = V(-4, -12.8), stand = V(-4, -11.2)})
    append(&s.things, Interactable{name = "Mill road gate", label = "gate", pos = V(20, -16.6), stand = V(20, -14.6)})
    errs: [dynamic]string
    s.script, errs = ve.dialogue_parse(STORY)
    defer delete(errs)
    if len(errs) > 0 { for e in errs { fmt.eprintln("crpg3d story:", e) }; return false }
    return true
}

sim_destroy :: proc(s: ^Sim) {
    for &a in s.actors { ve.nav_agent_destroy(&a.agent); ve.perception_destroy(&a.sense); delete(a.last_path) }
    delete(s.actors); delete(s.boxes); delete(s.things)
    ve.party_destroy(&s.party)
    ve.initiative_destroy(&s.init)
    ve.nav_mesh_destroy(&s.nav)
    ve.r3d_world_destroy(&s.world)
    ve.dialogue_runner_destroy(&s.talk)
    ve.dialogue_script_destroy(&s.script)
    delete(s.log); delete(s.bad)
}

box_tris :: proc(tris: ^[dynamic]ve.R3D_Tri, l, h: [3]f32) {
    v := [8][3]f32{{l.x, l.y, l.z}, {h.x, l.y, l.z}, {h.x, l.y, h.z}, {l.x, l.y, h.z}, {l.x, h.y, l.z}, {h.x, h.y, l.z}, {h.x, h.y, h.z}, {l.x, h.y, h.z}}
    faces := [5][4]int{{4, 7, 6, 5}, {0, 1, 5, 4}, {1, 2, 6, 5}, {2, 3, 7, 6}, {3, 0, 4, 7}}
    for f in faces {
        append(tris, ve.r3d_tri_make(v[f[0]], v[f[1]], v[f[2]], NAV_MASK), ve.r3d_tri_make(v[f[0]], v[f[2]], v[f[3]], NAV_MASK))
    }
}

say :: proc(s: ^Sim, format: string, args: ..any) {
    append(&s.log, fmt.aprintf(format, ..args))
}

bad :: proc(s: ^Sim, format: string, args: ..any) {
    if len(s.bad) < 10 { append(&s.bad, fmt.aprintf(format, ..args)) }
}

flat_dist :: proc(a, b: [3]f32) -> f32 { return linalg.length(a.xz - b.xz) }

// ---------------------------------------------------------------------------
// Dialogue and checks
// ---------------------------------------------------------------------------

start_talk :: proc(s: ^Sim, label: string) {
    ve.dialogue_runner_destroy(&s.talk)
    s.talk = {}
    for f in Flag { ve.dialogue_set_var(&s.talk, FLAG_VARS[f], s.flags[f]) }
    if !ve.dialogue_start(&s.talk, &s.script, label) { bad(s, "no label %s", label); return }
    s.talking = true
    talk_cmds(s)
}

// Run the script's commands: checks, loot, done.
talk_cmds :: proc(s: ^Sim) {
    for c in ve.dialogue_take_cmds(&s.talk) {
        f := strings.fields(c, context.temp_allocator)
        if len(f) >= 3 && f[0] == "check" {
            skill := Skill.Perception
            for k in Skill { if SKILL_NAMES[k] == f[1] { skill = k } }
            dc := num(f[2])
            adv, dis := 0, 0
            for i := 3; i + 1 < len(f); i += 2 {
                if f[i] == "adv_if" && ve.dialogue_eval(&s.talk, f[i + 1]) { adv += 1 }
                if f[i] == "dis_if" && ve.dialogue_eval(&s.talk, f[i + 1]) { dis += 1 }
            }
            // the best of the living party at it; tools give the rogue advantage on locks
            best := -1
            for a, i in s.actors {
                if a.hostile || !a.alive { continue }
                if best < 0 || a.skills[skill] > s.actors[best].skills[skill] { best = i }
            }
            if skill == .Lockpick && s.actors[best].kind == .Rogue { adv += 1 }
            mode := ve.roll_mode_from(adv, dis)
            c := ve.d20_check(&s.rng, s.actors[best].skills[skill], dc, mode)
            s.checks += 1
            if c.success { s.passes += 1 }
            s.talker = s.actors[best].name
            rolls := mode == .Normal ? fmt.tprintf("%d", c.rolls[0]) : fmt.tprintf("%d/%d %s", c.rolls[0], c.rolls[1], mode == .Advantage ? "adv" : "dis")
            say(s, "%s: %s check d20(%s) %+d = %d vs DC %d: %s", s.talker, f[1], rolls, c.modifier, c.total, dc, c.success ? "success" : "failure")
            ve.dialogue_set_var(&s.talk, "passed", c.success ? 1 : 0)
        } else if len(f) >= 2 && f[0] == "loot" {
            ve.dialogue_set_var(&s.talk, FLAG_VARS[.Potion], ve.dialogue_var(&s.talk, FLAG_VARS[.Potion]) + 1)
            say(s, "The party takes a %s", f[1])
        } else if len(f) >= 1 && f[0] == "done" {
            ve.dialogue_set_var(&s.talk, FLAG_VARS[.Done], 1)
        }
    }
}

// Autopilot / player: advance a line, or pick a choice.
talk_step :: proc(s: ^Sim, choice := -1) {
    switch ve.dialogue_state(&s.talk) {
    case .Line: ve.dialogue_advance(&s.talk)
    case .Choice:
        n := len(ve.dialogue_choices(&s.talk))
        pick := choice >= 0 ? choice : ve.rng_range_i(&s.choice_rng, 0, n - 1)
        ve.dialogue_choose(&s.talk, min(pick, n - 1))
    case .End:
    }
    talk_cmds(s)
    if ve.dialogue_state(&s.talk) == .End {
        for f in Flag { s.flags[f] = ve.dialogue_var(&s.talk, FLAG_VARS[f]) }
        s.talking = false
    }
}

// ---------------------------------------------------------------------------
// Exploring (real time)
// ---------------------------------------------------------------------------

leader :: proc(s: ^Sim) -> ^Actor {
    for m, i in s.party.members { if s.actors[m].alive && (i == s.party.leader || !s.actors[s.party.members[s.party.leader]].alive) { return &s.actors[m] } }
    return &s.actors[0]
}

// Send the party: the leader to `goal`, the others to formation slots behind it.
party_goto :: proc(s: ^Sim, goal: [3]f32) {
    l := leader(s)
    ve.nav_agent_set_target(&s.nav, &l.agent, goal)
}

explore_step :: proc(s: ^Sim) {
    l := leader(s)
    // followers: formation behind the leader, facing where it walks
    if linalg.length(l.agent.vel.xz) > 0.2 { l.facing = math.atan2(l.agent.vel.x, l.agent.vel.z) }
    slots := ve.party_formation(l.agent.pos, l.facing, len(s.party.members) - 1)
    k := 0
    others := make([dynamic]^ve.Nav_Agent, context.temp_allocator)
    for m in s.party.members { if s.actors[m].alive { append(&others, &s.actors[m].agent) } }
    for m in s.party.members {
        a := &s.actors[m]
        if a == l || !a.alive { continue }
        if q, _, ok := ve.nav_mesh_nearest(&s.nav, slots[k], 3); ok && flat_dist(q, a.agent.pos) > 0.6 {
            ve.nav_agent_set_target(&s.nav, &a.agent, q, 0.8)
        }
        k += 1
    }
    for m in s.party.members {
        a := &s.actors[m]
        if !a.alive { continue }
        ve.nav_agent_step(&s.nav, &a.agent, STEP, others[:])
        if a != l && linalg.length(a.agent.vel.xz) > 0.2 { a.facing = math.atan2(a.agent.vel.x, a.agent.vel.z) }
    }
    // the bandits watch the road: sight cones with line of sight (perception.odin)
    aware := false
    for &b in s.actors {
        if !b.hostile || !b.alive { continue }
        pc := ve.Perceiver{eye = b.agent.pos + {0, 1.6, 0}, forward = {math.sin(b.facing), 0, math.cos(b.facing)}, sight_range = 13, fov_deg = 150, hearing = 1, mask = NAV_MASK}
        for m in s.party.members {
            p := &s.actors[m]
            if !p.alive { continue }
            sight := ve.perceive_sight(&pc, &s.world, p.agent.pos + {0, 1.2, 0})
            ve.perception_sense(&b.sense, u64(m + 1), p.agent.pos, sight, 0, STEP)
        }
        ve.perception_update(&b.sense, STEP)
        for mem in b.sense.memories { if mem.awareness >= 1 { aware = true } }
    }
    if aware { begin_fight(s) }
    s.time += STEP
}

hostiles_left :: proc(s: ^Sim) -> int {
    n := 0
    for a in s.actors { if a.hostile && a.alive { n += 1 } }
    return n
}

begin_fight :: proc(s: ^Sim) {
    ve.encounter_update(&s.enc, true, hostiles_left(s))
    if !s.enc.changed { return }
    ids := make([dynamic]int, context.temp_allocator)
    bonus := make([dynamic]int, context.temp_allocator)
    for &a, i in s.actors {
        ve.nav_agent_stop(&a.agent)
        if a.alive { append(&ids, i); append(&bonus, a.init_bonus) }
    }
    ve.initiative_roll(&s.init, &s.rng, ids[:], bonus[:])
    say(s, "Brannoc's men spot the party! Roll initiative.")
    order := strings.builder_make(context.temp_allocator)
    for e, i in s.init.order { fmt.sbprintf(&order, "%s%s %d", i > 0 ? ", " : "", s.actors[e.actor].name, e.roll) }
    say(s, "Initiative: %s", strings.to_string(order))
    s.budget, s.acted = SPEED, false
}

// ---------------------------------------------------------------------------
// Turns
// ---------------------------------------------------------------------------

alive_mask :: proc(s: ^Sim) -> []bool {
    m := make([]bool, len(s.actors), context.temp_allocator)
    for a, i in s.actors { m[i] = a.alive }
    return m
}

line_clear :: proc(s: ^Sim, a, b: [3]f32) -> bool {
    from, to := a + {0, 1.4, 0}, b + {0, 1.2, 0}
    d := to - from
    dist := linalg.length(d)
    _, _, hit := ve.r3d_raycast(&s.world, from, d / dist, dist - 0.3, NAV_MASK)
    return !hit
}

can_attack :: proc(s: ^Sim, who, target: int) -> bool {
    a, t := s.actors[who], s.actors[target]
    if !a.alive || !t.alive || a.hostile == t.hostile { return false }
    d := flat_dist(a.agent.pos, t.agent.pos)
    return d <= a.range && (a.range <= REACH || line_clear(s, a.agent.pos, t.agent.pos))
}

// Move `who` toward `goal` along the navmesh, at most the budget left.
turn_move :: proc(s: ^Sim, who: int, goal: [3]f32, stop_short: f32 = 0) -> bool {
    a := &s.actors[who]
    full, found := ve.nav_mesh_find_path(&s.nav, a.agent.pos, goal, context.temp_allocator)
    if !found || len(full) < 2 { return false }
    want := max(ve.nav_path_length(full[:]) - stop_short, 0)
    clip, used := ve.nav_path_clip(full[:], min(want, s.budget))
    defer delete(clip)
    if used < 0.05 { return false }
    // never end inside someone else
    end := clip[len(clip) - 1]
    // on Level tab terrain the way between two corners is not straight: stand on the ground there
    if !ve.scene_level_empty(&studio_level) { if y, ok := ve.nav_mesh_height(&s.nav, end); ok { end.y = y } }
    for o, oi in s.actors {
        if oi != who && o.alive && flat_dist(o.agent.pos, end) < 0.8 { return false }
    }
    if used > s.budget + 1e-3 { bad(s, "%s moved %.2f m with %.2f m left", a.name, used, s.budget) }
    if ve.nav_mesh_poly_at(&s.nav, end, 0.6) < 0 { bad(s, "%s left the navmesh at %v", a.name, end) }
    s.budget -= used
    d := end - a.agent.pos
    if linalg.length(d.xz) > 0.01 { a.facing = math.atan2(d.x, d.z) }
    a.agent.pos = end
    clear(&a.last_path)
    append(&a.last_path, ..clip[:])
    return true
}

turn_attack :: proc(s: ^Sim, who, target: int) {
    a, t := &s.actors[who], &s.actors[target]
    if s.acted || !can_attack(s, who, target) { bad(s, "%s attacked out of turn or reach", a.name); return }
    s.acted = true
    // shooting with a foe at arm's length: disadvantage; a rogue with an ally
    // beside the target: advantage (and a sneak attack)
    adv, dis := 0, 0
    ally_close := false
    for o, oi in s.actors {
        if !o.alive || oi == who { continue }
        if o.hostile != a.hostile && a.range > REACH && flat_dist(o.agent.pos, a.agent.pos) <= REACH { dis += 1 }
        if o.hostile == a.hostile && flat_dist(o.agent.pos, t.agent.pos) <= REACH { ally_close = true }
    }
    if a.kind == .Rogue && ally_close { adv += 1 }
    mode := ve.roll_mode_from(adv, dis)
    c := ve.d20_attack(&s.rng, a.attack, t.ac, mode)
    s.attacks += 1
    d := t.agent.pos - a.agent.pos
    if linalg.length(d.xz) > 0.01 { a.facing = math.atan2(d.x, d.z) }
    rolls := mode == .Normal ? fmt.tprintf("%d", c.rolls[0]) : fmt.tprintf("%d/%d %s", c.rolls[0], c.rolls[1], mode == .Advantage ? "adv" : "dis")
    if !c.success {
        say(s, "%s attacks %s: d20(%s) %+d = %d vs AC %d, miss", a.name, t.name, rolls, a.attack, c.total, t.ac)
        return
    }
    dice := a.damage
    if c.natural_20 { dice.count *= 2; s.crits += 1 }
    dmg := ve.dice_roll(&s.rng, dice)
    if a.kind == .Rogue && adv > 0 { dmg += ve.dice_roll(&s.rng, {c.natural_20 ? 2 : 1, 6, 0}) }
    s.hits += 1
    t.hp = max(t.hp - dmg, 0)
    say(s, "%s attacks %s: d20(%s) %+d = %d vs AC %d, %s %d", a.name, t.name, rolls, a.attack, c.total, t.ac, c.natural_20 ? "CRITICAL" : "hit", dmg)
    if t.hp == 0 {
        t.alive = false
        say(s, "%s falls", t.name)
    }
}

turn_heal :: proc(s: ^Sim, who, target: int) {
    a, t := &s.actors[who], &s.actors[target]
    s.acted = true
    a.heals -= 1
    v := ve.dice_roll(&s.rng, {1, 8, 3})
    t.hp = min(t.hp + v, t.hp_max)
    s.heals += 1
    say(s, "%s heals %s for %d", a.name, t.name, v)
}

// The AI's (and autopilot's) turn for `who`.
ai_turn :: proc(s: ^Sim, who: int) {
    a := s.actors[who]
    // the cleric patches up a badly hurt friend in reach of a short walk
    if a.heals > 0 {
        for t, ti in s.actors {
            if !t.alive || t.hostile != a.hostile || t.hp * 100 > t.hp_max * 45 { continue }
            if flat_dist(t.agent.pos, a.agent.pos) > REACH { turn_move(s, who, t.agent.pos, REACH * 0.8) }
            if flat_dist(t.agent.pos, s.actors[who].agent.pos) <= REACH + 0.3 { turn_heal(s, who, ti); return }
        }
    }
    // target: the weakest foe I can reach this turn, else the nearest
    best, best_v := -1, f32(1e9)
    for t, ti in s.actors {
        if !t.alive || t.hostile == a.hostile { continue }
        d := flat_dist(t.agent.pos, a.agent.pos)
        v := d + f32(t.hp) * (d <= a.range + SPEED ? 0.6 : 0)
        if v < best_v { best, best_v = ti, v }
    }
    if best < 0 { return }
    if !can_attack(s, who, best) {
        stop := a.range > REACH ? a.range * 0.6 : REACH * 0.75
        if !turn_move(s, who, s.actors[best].agent.pos, stop) {
            // blocked (someone stands there): try from the side
            side := s.actors[best].agent.pos + {f32(who % 2 == 0 ? 1.4 : -1.4), 0, 1.0}
            turn_move(s, who, side, 0)
        }
    }
    if can_attack(s, who, best) { turn_attack(s, who, best); return }
    for t, ti in s.actors { if can_attack(s, who, ti) && t.alive { turn_attack(s, who, ti); return } }
}

// End the current actor's turn; the fight may end.
end_turn :: proc(s: ^Sim) {
    s.turns += 1
    left := hostiles_left(s)
    party_up := false
    for m in s.party.members { if s.actors[m].alive { party_up = true } }
    if !party_up { left = 0 } // nobody left to fight: the fight is over (the game is lost)
    ve.encounter_update(&s.enc, left > 0, left)
    if s.enc.mode == .Explore {
        s.flags[.Road_Clear] = hostiles_left(s) == 0 ? 1 : 0
        say(s, "The fight is over after %d rounds.", s.init.round)
        return
    }
    ve.initiative_next(&s.init, alive_mask(s))
    s.budget, s.acted = SPEED, false
}

// ---------------------------------------------------------------------------
// Autopilot: one step of the whole run
// ---------------------------------------------------------------------------

sim_step :: proc(s: ^Sim) {
    s.steps += 1
    if s.talking { talk_step(s); return }
    if s.enc.mode == .Turns {
        who := ve.initiative_actor(&s.init)
        if who >= 0 && !s.actors[who].alive { bad(s, "the dead %s got a turn", s.actors[who].name) }
        ai_turn(s, who)
        end_turn(s)
        return
    }
    // exploring: walk to the next thing, use it
    l := leader(s)
    target: ^Interactable
    switch s.stage {
    case 0: target = &s.things[0]
    case 1: target = &s.things[1]
    case 2: // toward the camp until the bandits notice
        party_goto(s, CAMP + {-9, 0, -1})
    case 3: target = &s.things[2]
    }
    if target != nil {
        party_goto(s, target.stand)
        if flat_dist(l.agent.pos, target.stand) < 1.2 {
            target.used = true
            start_talk(s, target.label)
            s.stage += 1
            return
        }
    }
    if s.stage == 2 && hostiles_left(s) == 0 { s.stage = 3 }
    explore_step(s)
}

sim_done :: proc(s: ^Sim) -> bool { return s.stage >= 4 && !s.talking }

// ---------------------------------------------------------------------------
// Hash, save, load
// ---------------------------------------------------------------------------

sim_write :: proc(s: ^Sim, w: ^ve.Ser_Writer) {
    for v in s.rng.s { ve.ser_write_u64(w, v) }
    for v in s.choice_rng.s { ve.ser_write_u64(w, v) }
    ve.ser_write_uvar(w, u64(s.steps)); ve.ser_write_uvar(w, u64(s.stage)); ve.ser_write_uvar(w, u64(s.turns))
    ve.ser_write_f32(w, s.time); ve.ser_write_f32(w, s.budget); ve.ser_write_bool(w, s.acted)
    ve.ser_write_u8(w, u8(s.enc.mode)); ve.ser_write_uvar(w, u64(s.enc.fights))
    for f in Flag { ve.ser_write_i32(w, i32(s.flags[f])) }
    for a in s.actors {
        ve.ser_write_f32(w, a.agent.pos.x); ve.ser_write_f32(w, a.agent.pos.y); ve.ser_write_f32(w, a.agent.pos.z)
        ve.ser_write_f32(w, a.facing)
        ve.ser_write_i32(w, i32(a.hp)); ve.ser_write_i32(w, i32(a.heals)); ve.ser_write_bool(w, a.alive)
    }
    for t in s.things { ve.ser_write_bool(w, t.used) }
    ve.ser_write_uvar(w, u64(len(s.init.order)))
    for e in s.init.order { ve.ser_write_i32(w, i32(e.actor)); ve.ser_write_i32(w, i32(e.roll)); ve.ser_write_i32(w, i32(e.bonus)) }
    ve.ser_write_uvar(w, u64(s.init.current)); ve.ser_write_uvar(w, u64(s.init.round))
    ve.ser_write_uvar(w, u64(s.checks)); ve.ser_write_uvar(w, u64(s.passes)); ve.ser_write_uvar(w, u64(s.attacks))
    ve.ser_write_uvar(w, u64(s.hits)); ve.ser_write_uvar(w, u64(s.crits)); ve.ser_write_uvar(w, u64(s.heals))
}

sim_hash :: proc(s: ^Sim) -> u64 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    sim_write(s, &w)
    return ve.ser_hash(w.buf[:])
}

// Load into a sim made from the same seed. Saves are taken in turns or while
// exploring between conversations (no dialogue running).
sim_load :: proc(s: ^Sim, data: []u8) -> bool {
    r := ve.ser_reader(data)
    for &v in s.rng.s { v = ve.ser_read_u64(&r) }
    for &v in s.choice_rng.s { v = ve.ser_read_u64(&r) }
    s.steps = int(ve.ser_read_uvar(&r)); s.stage = int(ve.ser_read_uvar(&r)); s.turns = int(ve.ser_read_uvar(&r))
    s.time = ve.ser_read_f32(&r); s.budget = ve.ser_read_f32(&r); s.acted = ve.ser_read_bool(&r)
    s.enc.mode = ve.Encounter_Mode(ve.ser_read_u8(&r)); s.enc.fights = int(ve.ser_read_uvar(&r))
    for f in Flag { s.flags[f] = int(ve.ser_read_i32(&r)) }
    for &a in s.actors {
        ve.nav_agent_stop(&a.agent)
        a.agent.pos = {ve.ser_read_f32(&r), ve.ser_read_f32(&r), ve.ser_read_f32(&r)}
        a.facing = ve.ser_read_f32(&r)
        a.hp = int(ve.ser_read_i32(&r)); a.heals = int(ve.ser_read_i32(&r)); a.alive = ve.ser_read_bool(&r)
    }
    for &t in s.things { t.used = ve.ser_read_bool(&r) }
    clear(&s.init.order)
    n := int(ve.ser_read_uvar(&r))
    for _ in 0 ..< n { append(&s.init.order, ve.Initiative_Entry{actor = int(ve.ser_read_i32(&r)), roll = int(ve.ser_read_i32(&r)), bonus = int(ve.ser_read_i32(&r))}) }
    s.init.current = int(ve.ser_read_uvar(&r)); s.init.round = int(ve.ser_read_uvar(&r))
    s.checks = int(ve.ser_read_uvar(&r)); s.passes = int(ve.ser_read_uvar(&r)); s.attacks = int(ve.ser_read_uvar(&r))
    s.hits = int(ve.ser_read_uvar(&r)); s.crits = int(ve.ser_read_uvar(&r)); s.heals = int(ve.ser_read_uvar(&r))
    return !r.err
}

num :: proc(s: string) -> int {
    v := 0
    neg := false
    for c, i in s {
        if i == 0 && c == '-' { neg = true; continue }
        if c < '0' || c > '9' { break }
        v = v * 10 + int(c - '0')
    }
    return neg ? -v : v
}
