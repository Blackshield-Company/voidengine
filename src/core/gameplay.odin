package voidengine

// ============================================================================
// gameplay — the small pieces every action game rewrites: health and damage
// with invulnerability frames, an attack timeline (wind-up, active, recovery),
// 3D melee arcs, trigger volumes with enter/exit events (3D boxes and
// spheres, 2D rects), an item inventory, and a melee enemy brain (idle,
// chase, attack, return home). All of it is plain data stepped with explicit
// dt and inputs, so it runs in a fixed-step simulation, saves with
// serialize.odin and replays bit for bit.
//
//   atk := ve.attack_start(&hero.attack, MELEE)         // on the attack button
//   phase, hit_now := ve.attack_step(&hero.attack, STEP)
//   if hit_now { for i in ve.melee_arc_hits(swing, targets, &hero.attack.hit_mask) { ve.health_damage(&foes[i].hp, MELEE.damage) } }
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:strings"

// ---------------------------------------------------------------------------
// Health
// ---------------------------------------------------------------------------

Health :: struct {
    hp, max_hp: f32,
    invuln_s:   f32, // seconds of invulnerability left (after a hit)
    dead:       bool,
    hits_taken: int,
}

health_make :: proc "contextless" (max_hp: f32) -> Health { return {hp = max_hp, max_hp = max_hp} }

// Apply damage unless dead or invulnerable; starts `invuln` seconds of
// invulnerability. Returns the damage actually applied and whether it killed.
health_damage :: proc "contextless" (h: ^Health, amount: f32, invuln: f32 = 0.4) -> (applied: f32, killed: bool) {
    if h.dead || h.invuln_s > 0 || amount <= 0 { return 0, false }
    applied = min(amount, h.hp)
    h.hp -= applied
    h.hits_taken += 1
    h.invuln_s = invuln
    if h.hp <= 0 { h.hp = 0; h.dead = true; killed = true }
    return
}

health_heal :: proc "contextless" (h: ^Health, amount: f32) {
    if h.dead || amount <= 0 { return }
    h.hp = min(h.hp + amount, h.max_hp)
}

health_tick :: proc "contextless" (h: ^Health, dt: f32) { h.invuln_s = max(h.invuln_s - dt, 0) }

health_fraction :: proc "contextless" (h: Health) -> f32 { return h.max_hp > 0 ? h.hp / h.max_hp : 0 }

health_write :: proc(w: ^Ser_Writer, h: ^Health) {
    ser_write_f32(w, h.hp); ser_write_f32(w, h.max_hp); ser_write_f32(w, h.invuln_s)
    ser_write_bool(w, h.dead); ser_write_i32(w, i32(h.hits_taken))
}

health_read :: proc "contextless" (r: ^Ser_Reader, h: ^Health) {
    h.hp = ser_read_f32(r); h.max_hp = ser_read_f32(r); h.invuln_s = ser_read_f32(r)
    h.dead = ser_read_bool(r); h.hits_taken = int(ser_read_i32(r))
}

// ---------------------------------------------------------------------------
// Attack timeline
// ---------------------------------------------------------------------------

Attack_Def :: struct {
    windup, active, recovery: f32, // seconds
    damage:   f32,
    reach:    f32, // melee: metres from the attacker's origin
    arc_deg:  f32, // melee: full horizontal arc
    height:   f32, // melee: vertical band above the origin the swing covers
}

Attack_Phase :: enum u8 { Idle, Windup, Active, Recovery }

Attack_State :: struct {
    def:      Attack_Def,
    phase:    Attack_Phase,
    t:        f32, // seconds in the current phase
    hit_mask: u64, // targets already hit by this swing (index < 64)
    count:    int, // attacks started
}

// Start an attack when idle. Returns false while another one runs.
attack_start :: proc "contextless" (a: ^Attack_State, def: Attack_Def) -> bool {
    if a.phase != .Idle { return false }
    a^ = {def = def, phase = .Windup, count = a.count + 1}
    if def.windup <= 0 { a.phase = .Active }
    return true
}

// Advance; `hitting` is true on every step of the active window (test hits
// then: hit_mask keeps one swing from hitting a target twice).
attack_step :: proc "contextless" (a: ^Attack_State, dt: f32) -> (phase: Attack_Phase, hitting: bool) {
    if a.phase == .Idle { return .Idle, false }
    a.t += dt
    for {
        dur: f32
        switch a.phase {
        case .Idle: return .Idle, false
        case .Windup: dur = a.def.windup
        case .Active: dur = a.def.active
        case .Recovery: dur = a.def.recovery
        }
        if a.t < dur { break }
        a.t -= dur
        a.phase = a.phase == .Recovery ? .Idle : Attack_Phase(u8(a.phase) + 1)
        if a.phase == .Idle { a.t = 0; return .Idle, false }
    }
    return a.phase, a.phase == .Active
}

attack_busy :: proc "contextless" (a: ^Attack_State) -> bool { return a.phase != .Idle }

// ---------------------------------------------------------------------------
// 3D melee
// ---------------------------------------------------------------------------

// Targets (sphere-ish bodies) inside a horizontal arc in front of `origin`:
// within reach + radius, within half the arc of `forward` (XZ plane), and
// overlapping the band [origin.y, origin.y + height]. Skips targets already
// in `mask` and adds the new ones. Indices >= 64 are never hit (mask width).
melee_arc_hits :: proc(origin, forward: [3]f32, def: Attack_Def, targets: []R3D_Hit_Target, mask: ^u64, allocator := context.temp_allocator) -> []int {
    out := make([dynamic]int, allocator)
    f := linalg.normalize0([2]f32{forward.x, forward.z})
    half_cos := math.cos(math.to_radians(def.arc_deg * 0.5))
    for tg, i in targets {
        if i >= 64 || mask^ & (u64(1) << uint(i)) != 0 { continue }
        if tg.center.y + tg.radius < origin.y || tg.center.y - tg.radius > origin.y + def.height { continue }
        d := [2]f32{tg.center.x - origin.x, tg.center.z - origin.z}
        dist := linalg.length(d)
        if dist > def.reach + tg.radius { continue }
        // inside the attacker (or touching): always in the arc
        if dist > tg.radius {
            // widen the arc by the target's angular radius
            c := linalg.dot(d / dist, f)
            ang := math.acos(clamp(c, -1, 1)) - math.asin(min(tg.radius / dist, 1))
            if math.cos(max(ang, 0)) < half_cos { continue }
        }
        mask^ |= u64(1) << uint(i)
        append(&out, i)
    }
    return out[:]
}

// ---------------------------------------------------------------------------
// 2D melee (side view, y down)
// ---------------------------------------------------------------------------

// The hit box of a swing: `def.reach` wide in front of the body (facing < 0
// = left), `def.height` tall (0 = the body's height) centred on the body.
melee_rect2d :: proc "contextless" (body: Rect2, facing: f32, def: Attack_Def) -> Rect2 {
    h := def.height > 0 ? def.height : body.h
    y := body.y + (body.h - h) * 0.5
    x := facing < 0 ? body.x - def.reach : body.x + body.w
    return {x, y, def.reach, h}
}

// Targets overlapping a hit box, skipping (and then adding) those already in
// `mask`, as melee_arc_hits does for 3D. Indices >= 64 are never hit.
melee_rect2d_hits :: proc(hit: Rect2, targets: []Rect2, mask: ^u64, allocator := context.temp_allocator) -> []int {
    out := make([dynamic]int, allocator)
    for tg, i in targets {
        if i >= 64 || mask^ & (u64(1) << uint(i)) != 0 { continue }
        if !rect2_overlaps(hit, tg) { continue }
        mask^ |= u64(1) << uint(i)
        append(&out, i)
    }
    return out[:]
}

// ---------------------------------------------------------------------------
// Triggers
// ---------------------------------------------------------------------------

Trigger_Shape :: enum u8 { Box, Sphere }

Trigger :: struct {
    name:    string,
    shape:   Trigger_Shape,
    center:  [3]f32,
    extents: [3]f32, // Box: half extents; Sphere: x = radius
    once:    bool,   // disable after the first enter (pickups, one-shot events)
    enabled: bool,
    inside:  bool,
}

Trigger_Event_Kind :: enum u8 { Enter, Exit }

Trigger_Event :: struct {
    trigger: int,
    kind:    Trigger_Event_Kind,
}

trigger_box :: proc "contextless" (name: string, center, half: [3]f32, once := false) -> Trigger {
    return {name = name, shape = .Box, center = center, extents = half, once = once, enabled = true}
}

trigger_sphere :: proc "contextless" (name: string, center: [3]f32, radius: f32, once := false) -> Trigger {
    return {name = name, shape = .Sphere, center = center, extents = {radius, 0, 0}, once = once, enabled = true}
}

// Does a sphere (center, radius) overlap the trigger? A capsule-shaped actor
// can test its centre with radius = capsule radius + half height slack.
trigger_overlaps :: proc "contextless" (t: ^Trigger, p: [3]f32, radius: f32) -> bool {
    switch t.shape {
    case .Sphere:
        r := t.extents.x + radius
        d := p - t.center
        return linalg.dot(d, d) <= r * r
    case .Box:
        q := linalg.clamp(p, t.center - t.extents, t.center + t.extents)
        d := p - q
        return linalg.dot(d, d) <= radius * radius
    }
    return false
}

// Update inside flags for one actor and report enters and exits.
triggers_update :: proc(triggers: []Trigger, p: [3]f32, radius: f32, allocator := context.temp_allocator) -> []Trigger_Event {
    out := make([dynamic]Trigger_Event, allocator)
    for &t, i in triggers {
        if !t.enabled { continue }
        now := trigger_overlaps(&t, p, radius)
        if now && !t.inside {
            append(&out, Trigger_Event{i, .Enter})
            if t.once { t.enabled = false }
        } else if !now && t.inside {
            append(&out, Trigger_Event{i, .Exit})
        }
        t.inside = now && t.enabled
    }
    return out[:]
}

trigger_find :: proc(triggers: []Trigger, name: string) -> int {
    for t, i in triggers { if t.name == name { return i } }
    return -1
}

// 2D (pixels, y down): rect triggers against an actor's box.
Trigger2D :: struct {
    name:    string,
    rect:    Rect2,
    once:    bool,
    enabled: bool,
    inside:  bool,
}

trigger2d_make :: proc "contextless" (name: string, rect: Rect2, once := false) -> Trigger2D {
    return {name = name, rect = rect, once = once, enabled = true}
}

triggers2d_update :: proc(triggers: []Trigger2D, body: Rect2, allocator := context.temp_allocator) -> []Trigger_Event {
    out := make([dynamic]Trigger_Event, allocator)
    for &t, i in triggers {
        if !t.enabled { continue }
        now := rect2_overlaps(t.rect, body)
        if now && !t.inside {
            append(&out, Trigger_Event{i, .Enter})
            if t.once { t.enabled = false }
        } else if !now && t.inside {
            append(&out, Trigger_Event{i, .Exit})
        }
        t.inside = now && t.enabled
    }
    return out[:]
}

// Save only what changes in play (enabled, inside); the level rebuilds the rest.
trigger_state_write :: proc(w: ^Ser_Writer, triggers: []Trigger) {
    ser_write_u32(w, u32(len(triggers)))
    for t in triggers { ser_write_bool(w, t.enabled); ser_write_bool(w, t.inside) }
}

// False when the saved count differs from the level's (a changed level).
trigger_state_read :: proc "contextless" (r: ^Ser_Reader, triggers: []Trigger) -> bool {
    n := int(ser_read_u32(r))
    if n != len(triggers) { return false }
    for &t in triggers { t.enabled = ser_read_bool(r); t.inside = ser_read_bool(r) }
    return !r.err
}

trigger2d_state_write :: proc(w: ^Ser_Writer, triggers: []Trigger2D) {
    ser_write_u32(w, u32(len(triggers)))
    for t in triggers { ser_write_bool(w, t.enabled); ser_write_bool(w, t.inside) }
}

trigger2d_state_read :: proc "contextless" (r: ^Ser_Reader, triggers: []Trigger2D) -> bool {
    n := int(ser_read_u32(r))
    if n != len(triggers) { return false }
    for &t in triggers { t.enabled = ser_read_bool(r); t.inside = ser_read_bool(r) }
    return !r.err
}

// ---------------------------------------------------------------------------
// Inventory
// ---------------------------------------------------------------------------

Item_Stack :: struct {
    id:    string,
    count: int,
}

Inventory :: struct {
    stacks: [dynamic]Item_Stack,
}

inventory_destroy :: proc(inv: ^Inventory) {
    for s in inv.stacks { delete(s.id) }
    delete(inv.stacks)
    inv^ = {}
}

inventory_count :: proc(inv: ^Inventory, id: string) -> int {
    for s in inv.stacks { if s.id == id { return s.count } }
    return 0
}

inventory_add :: proc(inv: ^Inventory, id: string, n := 1) {
    if n <= 0 { return }
    for &s in inv.stacks { if s.id == id { s.count += n; return } }
    append(&inv.stacks, Item_Stack{strings.clone(id), n})
}

// Remove n; false (and no change) when there are fewer than n.
inventory_remove :: proc(inv: ^Inventory, id: string, n := 1) -> bool {
    if n <= 0 { return true } // non-positive removal is a no-op, never an increase
    for &s, i in inv.stacks {
        if s.id != id { continue }
        if s.count < n { return false }
        s.count -= n
        if s.count == 0 { delete(s.id); ordered_remove(&inv.stacks, i) }
        return true
    }
    return n <= 0
}

inventory_write :: proc(w: ^Ser_Writer, inv: ^Inventory) {
    ser_write_u32(w, u32(len(inv.stacks)))
    for s in inv.stacks { ser_write_string(w, s.id); ser_write_i32(w, i32(s.count)) }
}

// Replaces the inventory's contents.
inventory_read :: proc(r: ^Ser_Reader, inv: ^Inventory) -> bool {
    n := int(ser_read_u32(r))
    if r.err || n > 4096 { return false }
    next: Inventory
    for _ in 0 ..< n {
        id := ser_read_string(r)
        c := int(ser_read_i32(r))
        if r.err { inventory_destroy(&next); return false }
        if c > 0 { append(&next.stacks, Item_Stack{strings.clone(id), c}) }
    }
    inventory_destroy(inv)
    inv^ = next
    return true
}

// ---------------------------------------------------------------------------
// Melee enemy brain
// ---------------------------------------------------------------------------

Foe_State :: enum u8 { Idle, Chase, Attack, Return, Dead }

// A melee foe that guards a spot: notices the target inside aggro range (when
// `sees` says it can), chases, attacks inside attack range, gives up past the
// leash and walks home. Movement is returned as a wish direction; the caller
// moves the body (KCC, platformer, or straight lines) and owns the attack.
Foe_Brain :: struct {
    state:        Foe_State,
    home:         [3]f32,
    aggro_range:  f32,
    attack_range: f32,
    leash:        f32, // give up beyond this distance from home
    lose_s:       f32, // seconds without sight before giving up
    unseen_s:     f32,
    cooldown:     f32, // seconds between attacks
    cooldown_s:   f32,
}

foe_brain_make :: proc "contextless" (home: [3]f32) -> Foe_Brain {
    return {home = home, aggro_range = 8, attack_range = 1.6, leash = 16, lose_s = 3, cooldown = 0.6}
}

// One step. `busy` = the foe's attack is still running (no new decisions);
// `dead` locks the brain in Dead. Returns the horizontal direction to move
// (unit or zero) and whether to start an attack now.
foe_brain_step :: proc "contextless" (b: ^Foe_Brain, self, target: [3]f32, sees, busy, dead: bool, dt: f32) -> (move: [3]f32, attack: bool) {
    if dead { b.state = .Dead; return }
    if b.state == .Dead { return }
    b.cooldown_s = max(b.cooldown_s - dt, 0)
    to := target - self
    to.y = 0
    dist := linalg.length(to)
    home_d := linalg.length((b.home - self).xz)
    b.unseen_s = sees ? 0 : b.unseen_s + dt
    switch b.state {
    case .Idle:
        if sees && dist <= b.aggro_range { b.state = .Chase }
    case .Chase, .Attack:
        if busy { b.state = .Attack; return }
        if b.unseen_s > b.lose_s || home_d > b.leash { b.state = .Return; break }
        if dist <= b.attack_range {
            b.state = .Attack
            if b.cooldown_s <= 0 { attack = true; b.cooldown_s = b.cooldown }
        } else {
            b.state = .Chase
            move = to / dist
        }
    case .Return:
        if sees && dist <= b.aggro_range && home_d < b.leash * 0.5 { b.state = .Chase; move = to / max(dist, 1e-6) }
    case .Dead:
    }
    if b.state == .Return { // walk home (also on the step that gave up)
        if home_d < 0.3 { b.state = .Idle; return }
        h := b.home - self
        h.y = 0
        move = h / linalg.length(h)
    }
    return
}

foe_brain_write :: proc(w: ^Ser_Writer, b: ^Foe_Brain) {
    ser_write_u8(w, u8(b.state)); ser_write_f32(w, b.unseen_s); ser_write_f32(w, b.cooldown_s)
}

foe_brain_read :: proc "contextless" (r: ^Ser_Reader, b: ^Foe_Brain) {
    b.state = Foe_State(min(ser_read_u8(r), u8(Foe_State.Dead))); b.unseen_s = ser_read_f32(r); b.cooldown_s = ser_read_f32(r)
}

attack_write :: proc(w: ^Ser_Writer, a: ^Attack_State) {
    ser_write_u8(w, u8(a.phase)); ser_write_f32(w, a.t); ser_write_u64(w, a.hit_mask); ser_write_i32(w, i32(a.count))
}

// The definition is not saved: pass the one the attack was started with.
attack_read :: proc "contextless" (r: ^Ser_Reader, a: ^Attack_State, def: Attack_Def) {
    a.def = def
    a.phase = Attack_Phase(min(ser_read_u8(r), u8(Attack_Phase.Recovery))); a.t = ser_read_f32(r)
    a.hit_mask = ser_read_u64(r); a.count = int(ser_read_i32(r))
}
