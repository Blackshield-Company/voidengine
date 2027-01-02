package voidengine

// ============================================================================
// entity_behaviour — behaviours on entities (EC2): game code registers Odin
// procs by name; entities name the behaviours they run, usually from a scene
// prop, and behaviours read their data from the entity's props.
//
//   reg: ve.Ent_Behaviour_Registry
//   ve.ent_behaviour_registry_init(&reg)
//   ve.ent_behaviours_register_builtin(&reg)          // "spin", "bob"
//   ve.ent_behaviour_register(&reg, "patrol", {start = patrol_start, update = patrol_update})
//   ve.ent_behaviours_attach_from_props(&ents)        // prop "behaviour" = "patrol bob"
//   ...
//   ve.ent_behaviours_update(&ents, &reg, dt, time, &game)   // each fixed step
//
// Data: a behaviour reads "<behaviour>.<key>" from the entity's props first,
// then "<key>" (ent_behaviour_f32 and friends), so one node can configure
// several behaviours (Studio: add a prop "patrol.speed" = 2). State that must
// persist lives in components the behaviour adds (ecs_add on ctx.w.ecs), so it
// is saved with the entity and survives a reload.
//
// Hot reload: entities hold behaviour names, never proc pointers. After new
// game code is loaded, call ent_behaviour_registry_clear and register again;
// the next update runs the new procs on the same entities and state.
// Unknown names are skipped and listed in reg.missing (once each).
// Entities update in spawn order, behaviours in the order they were attached:
// deterministic for replays and lockstep.
// ============================================================================

import "core:math"
import "core:strings"

ENT_MAX_BEHAVIOURS :: 8
ENT_BEHAVIOUR_PROP :: "behaviour" // scene prop naming an entity's behaviours, separated by spaces or commas

Ent_Behaviour_Ctx :: struct {
    w:     ^Ent_World,
    e:     Ecs_Entity,
    name:  string,  // the running behaviour
    dt:    f32,
    time:  f32,     // the caller's clock (seconds)
    user:  rawptr,  // the game's state, as passed to ent_behaviours_update
}

Ent_Behaviour_Proc :: proc(ctx: ^Ent_Behaviour_Ctx)

Ent_Behaviour_Def :: struct {
    start:  Ent_Behaviour_Proc, // first update after attaching (or after a restart)
    update: Ent_Behaviour_Proc, // every update
    stop:   Ent_Behaviour_Proc, // on ent_behaviour_detach
}

Ent_Behaviour_Registry :: struct {
    defs:    map[string]Ent_Behaviour_Def,
    missing: [dynamic]string, // names entities asked for that are not registered
}

Ent_Behaviour_Slot :: struct {
    name:    string, // owned by the entity world's arena
    started: bool,
    enabled: bool,
}

// Component: the behaviours an entity runs.
Ent_Behaviours :: struct {
    slots: [ENT_MAX_BEHAVIOURS]Ent_Behaviour_Slot,
    count: int,
}

ent_behaviour_registry_init :: proc(r: ^Ent_Behaviour_Registry) {
    r.defs = make(map[string]Ent_Behaviour_Def)
}

ent_behaviour_registry_destroy :: proc(r: ^Ent_Behaviour_Registry) {
    for k in r.defs { delete(k) }
    delete(r.defs)
    for m in r.missing { delete(m) }
    delete(r.missing)
    r^ = {}
}

// Forget every registration (after a code reload, before registering again).
ent_behaviour_registry_clear :: proc(r: ^Ent_Behaviour_Registry) {
    for k in r.defs { delete(k) }
    clear(&r.defs)
    for m in r.missing { delete(m) }
    clear(&r.missing)
}

// Registers (or replaces) a behaviour.
ent_behaviour_register :: proc(r: ^Ent_Behaviour_Registry, name: string, def: Ent_Behaviour_Def) {
    if _, ok := r.defs[name]; ok { r.defs[name] = def; return }
    r.defs[strings.clone(name)] = def
}

ent_behaviour_registered :: proc(r: ^Ent_Behaviour_Registry, name: string) -> bool { return name in r.defs }

// Attaches a behaviour by name (not yet started). False if the entity is
// gone, already runs it, or has ENT_MAX_BEHAVIOURS.
ent_behaviour_attach :: proc(w: ^Ent_World, e: Ecs_Entity, name: string) -> bool {
    if !ecs_alive(&w.ecs, e) || len(name) == 0 { return false }
    b := ecs_get(&w.ecs, e, Ent_Behaviours)
    if b == nil { b = ecs_add(&w.ecs, e, Ent_Behaviours{}) }
    for i in 0 ..< b.count { if b.slots[i].name == name { return false } }
    if b.count >= ENT_MAX_BEHAVIOURS { return false }
    b.slots[b.count] = {name = strings.clone(name, ent_allocator(w)), enabled = true}
    b.count += 1
    return true
}

// Detaches a behaviour, calling its stop proc if it had started.
ent_behaviour_detach :: proc(w: ^Ent_World, r: ^Ent_Behaviour_Registry, e: Ecs_Entity, name: string, user: rawptr = nil) -> bool {
    b := ecs_get(&w.ecs, e, Ent_Behaviours)
    if b == nil { return false }
    for i in 0 ..< b.count {
        if b.slots[i].name != name { continue }
        if def, ok := r.defs[name]; ok && b.slots[i].started && def.stop != nil {
            ctx := Ent_Behaviour_Ctx{w = w, e = e, name = name, user = user}
            def.stop(&ctx)
        }
        b = ecs_get(&w.ecs, e, Ent_Behaviours) // stop may have added components
        if b == nil { return false }
        copy(b.slots[i:b.count - 1], b.slots[i + 1:b.count])
        b.count -= 1
        b.slots[b.count] = {}
        return true
    }
    return false
}

// Pauses or resumes a behaviour (paused ones are not updated).
ent_behaviour_enable :: proc(w: ^Ent_World, e: Ecs_Entity, name: string, on: bool) -> bool {
    b := ecs_get(&w.ecs, e, Ent_Behaviours)
    if b == nil { return false }
    for i in 0 ..< b.count {
        if b.slots[i].name == name { b.slots[i].enabled = on; return true }
    }
    return false
}

ent_behaviour_has :: proc(w: ^Ent_World, e: Ecs_Entity, name: string) -> bool {
    b := ecs_get(&w.ecs, e, Ent_Behaviours)
    if b == nil { return false }
    for i in 0 ..< b.count { if b.slots[i].name == name { return true } }
    return false
}

// Attaches the behaviours every entity names in its "behaviour" prop
// (separated by spaces or commas). Returns how many were attached.
ent_behaviours_attach_from_props :: proc(w: ^Ent_World) -> (n: int) {
    for e in ent_all(w, context.temp_allocator) {
        list := ent_prop_string(w, e, ENT_BEHAVIOUR_PROP)
        if len(list) == 0 { continue }
        for name in strings.split_multi(list, {" ", ","}, context.temp_allocator) {
            if len(name) > 0 && ent_behaviour_attach(w, e, name) { n += 1 }
        }
    }
    return
}

// Runs every enabled behaviour of every entity once (start first when new).
ent_behaviours_update :: proc(w: ^Ent_World, r: ^Ent_Behaviour_Registry, dt, time: f32, user: rawptr = nil) {
    raw, ok := w.ecs.pools[Ent_Behaviours]
    if !ok { return }
    // snapshot: behaviours may spawn or destroy entities
    ents := make([dynamic]Ecs_Entity, 0, len((^Ecs_Pool(Ent_Behaviours))(raw).entities), context.temp_allocator)
    append(&ents, ..(^Ecs_Pool(Ent_Behaviours))(raw).entities[:])
    sort_entities(ents[:])
    for e in ents {
        for i := 0; ; i += 1 {
            b := ecs_get(&w.ecs, e, Ent_Behaviours) // re-fetched: procs may add components
            if b == nil || i >= b.count { break }
            slot := b.slots[i]
            if !slot.enabled { continue }
            def, found := r.defs[slot.name]
            if !found { note_missing(r, slot.name); continue }
            ctx := Ent_Behaviour_Ctx{w = w, e = e, name = slot.name, dt = dt, time = time, user = user}
            if !slot.started {
                b.slots[i].started = true
                if def.start != nil { def.start(&ctx) }
                if !ecs_alive(&w.ecs, e) { break }
            }
            if def.update != nil { def.update(&ctx) }
            if !ecs_alive(&w.ecs, e) { break }
        }
    }
}

// Marks every behaviour as not started, so start runs again on the next
// update (after loading a save, for behaviours that cache derived state).
ent_behaviours_restart :: proc(w: ^Ent_World) {
    raw, ok := w.ecs.pools[Ent_Behaviours]
    if !ok { return }
    for &b in (^Ecs_Pool(Ent_Behaviours))(raw).data {
        for i in 0 ..< b.count { b.slots[i].started = false }
    }
}

@(private="file")
note_missing :: proc(r: ^Ent_Behaviour_Registry, name: string) {
    for m in r.missing { if m == name { return } }
    append(&r.missing, strings.clone(name))
}

@(private="file")
sort_entities :: proc(es: []Ecs_Entity) {
    // insertion sort by index: small lists, stable, no allocation
    for i in 1 ..< len(es) {
        x := es[i]
        j := i - 1
        for j >= 0 && es[j].index > x.index { es[j + 1] = es[j]; j -= 1 }
        es[j + 1] = x
    }
}

// ---- behaviour data: "<behaviour>.<key>" first, then "<key>" ----

@(private="file")
behaviour_key :: proc(ctx: ^Ent_Behaviour_Ctx, key: string) -> string {
    k := strings.concatenate({ctx.name, ".", key}, context.temp_allocator)
    if ent_has_prop(ctx.w, ctx.e, k) { return k }
    return key
}

ent_behaviour_f32 :: proc(ctx: ^Ent_Behaviour_Ctx, key: string, default: f32 = 0) -> f32 { return ent_prop_f32(ctx.w, ctx.e, behaviour_key(ctx, key), default) }
ent_behaviour_int :: proc(ctx: ^Ent_Behaviour_Ctx, key: string, default := 0) -> int { return ent_prop_int(ctx.w, ctx.e, behaviour_key(ctx, key), default) }
ent_behaviour_bool :: proc(ctx: ^Ent_Behaviour_Ctx, key: string, default := false) -> bool { return ent_prop_bool(ctx.w, ctx.e, behaviour_key(ctx, key), default) }
ent_behaviour_string :: proc(ctx: ^Ent_Behaviour_Ctx, key: string, default := "") -> string { return ent_prop_string(ctx.w, ctx.e, behaviour_key(ctx, key), default) }
ent_behaviour_vec3 :: proc(ctx: ^Ent_Behaviour_Ctx, key: string, default := [3]f32{}) -> [3]f32 { return ent_prop_vec3(ctx.w, ctx.e, behaviour_key(ctx, key), default) }

// ---- built-in behaviours (genre neutral) ----

// Component: the local transform an animating built-in started from.
Ent_Rest_Pose :: struct { local: Ed_Transform }

@(private="file")
rest_pose :: proc(ctx: ^Ent_Behaviour_Ctx) -> Ed_Transform {
    if r := ecs_get(&ctx.w.ecs, ctx.e, Ent_Rest_Pose); r != nil { return r.local }
    t := ent_transform(ctx.w, ctx.e)
    local := t != nil ? t.local : ED_TRANSFORM_IDENTITY
    ecs_add(&ctx.w.ecs, ctx.e, Ent_Rest_Pose{local})
    return local
}

// "spin": turns about the local Y axis. Props: deg_per_s (default 45).
// Driven by the clock, so the pose is a pure function of time (replays and
// loads agree without saving it).
ent_behaviour_spin :: proc(ctx: ^Ent_Behaviour_Ctx) {
    rest := rest_pose(ctx)
    t := ent_transform(ctx.w, ctx.e)
    if t == nil { return }
    l := t.local
    l.rot_deg.y = rest.rot_deg.y + math.mod(ent_behaviour_f32(ctx, "deg_per_s", 45) * ctx.time, 360)
    ent_set_local(ctx.w, ctx.e, l)
}

// "bob": rises and falls about its rest height. Props: height (metres,
// default 0.1), hz (default 0.5).
ent_behaviour_bob :: proc(ctx: ^Ent_Behaviour_Ctx) {
    rest := rest_pose(ctx)
    t := ent_transform(ctx.w, ctx.e)
    if t == nil { return }
    l := t.local
    l.pos.y = rest.pos.y + ent_behaviour_f32(ctx, "height", 0.1) * math.sin(2 * math.PI * ent_behaviour_f32(ctx, "hz", 0.5) * ctx.time)
    ent_set_local(ctx.w, ctx.e, l)
}

ent_behaviours_register_builtin :: proc(r: ^Ent_Behaviour_Registry) {
    ent_behaviour_register(r, "spin", {update = ent_behaviour_spin})
    ent_behaviour_register(r, "bob", {update = ent_behaviour_bob})
}
