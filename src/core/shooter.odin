package voidengine

import "core:math"
import "core:math/linalg"

// ============================================================================
// shooter: the weapon layer of a shooter (genre Phase 3, CSH). Data-driven
// weapons (Weapon_Db, from JSON in shooter_json.odin) carried in a
// Weapon_Rig: fire modes (semi, auto, burst), rate of fire, spread (hip, aimed,
// moving, airborne, bloom per shot with recovery), a recoil pattern per shot
// that kicks the view and recovers, magazine and reserve with reload (a
// tactical and an empty time) and reload cancel, aiming down sights (a 0..1
// blend with its own FOV), weapon switching, and pickups.
//
// Pure CPU, fixed step and deterministic: the rig's spread comes from its own
// Rng, so the same seed and inputs give the same shots. The rig does not know
// the world: weapon_rig_update returns the shots of this step as angular
// offsets from the aim; the game turns them into rays (weapon_shot_dir), then
// hits with r3d_hitscan (weapon_hitscan applies the damage falloff) or
// launches an R3D_Projectile (projectile3d.odin) for projectile weapons.
// The view offset of the recoil (rig.recoil, degrees) is added to the
// camera by the game: the aim is the view plus the recoil, and it recovers.
//
//   db, errs := ve.weapon_db_parse(text)              // shooter_json.odin
//   rig := ve.weapon_rig_make(seed)
//   ve.weapon_rig_give(&rig, &db, ve.weapon_find(&db, "rifle"), 90)
//   st := ve.weapon_rig_update(&rig, &db, {trigger = fire_held, ads = aim_held, reload = r_pressed, switch_to = -1, move = speed_frac}, dt)
//   for s in st.shots[:st.n] { dir := ve.weapon_shot_dir(fwd, {0, 1, 0}, s.yaw, s.pitch); ... }
//
// Viewmodel motion (sway, bob, kick, reload and switch) is in
// shooter_view.odin; the over-the-shoulder camera and cover in cover3d.odin.
// Guide: docs/SHOOTER.md.
// ============================================================================

WEAPON_MAX_SLOTS :: 8
WEAPON_MAX_SHOTS :: 32 // shots one update can report (pellets x rounds)

Weapon_Fire_Mode :: enum u8 { Semi, Auto, Burst }
Weapon_Delivery :: enum u8 { Hitscan, Projectile }

WEAPON_MODE_NAMES := [Weapon_Fire_Mode]string{.Semi = "semi", .Auto = "auto", .Burst = "burst"}
WEAPON_DELIVERY_NAMES := [Weapon_Delivery]string{.Hitscan = "hitscan", .Projectile = "projectile"}

// One weapon. Angles in degrees, times in seconds, distances in metres.
Weapon_Def :: struct {
    name:     string,
    look:     string, // free-form hint for the game's model ("rifle", "pistol", ...)
    mode:     Weapon_Fire_Mode,
    delivery: Weapon_Delivery,
    interval: f32, // seconds between rounds (60 / rate in rounds per minute)
    burst:    int, // rounds per burst (Burst mode)
    burst_gap: f32, // extra wait after a burst
    // damage per pellet: full to falloff_start, then down to damage *
    // falloff_min at falloff_end, flat after; nothing past range
    damage:   f32,
    falloff_start, falloff_end, falloff_min: f32,
    range:    f32,
    pellets:  int,
    proj_speed, proj_gravity: f32,
    // spread cone (half angle): hip / aimed blend, plus moving (at full run
    // speed) and airborne, plus bloom (per shot, up to spread_max, recovers)
    spread_hip, spread_ads, spread_move, spread_air: f32,
    spread_bloom, spread_max, spread_recover: f32,
    // recoil: per shot a kick of the view (pitch up, yaw right); the last
    // entry repeats. Recovers at recoil_recover deg/s after recoil_delay;
    // aimed fire kicks recoil_ads times as much.
    recoil:   [dynamic][2]f32,
    recoil_recover, recoil_delay, recoil_ads: f32,
    magazine, reserve: int, // reserve: the most spare rounds carried
    reload_s, reload_empty_s: f32,
    ads_fov:  f32, // vertical FOV aimed (0 = no zoom)
    ads_time: f32, // seconds from hip to aimed
    switch_s: f32, // seconds to put the old weapon away and draw this one
    pickup:   int, // rounds a pickup of this weapon gives
}

Weapon_Db :: struct {
    weapons: [dynamic]Weapon_Def,
    strings: [dynamic]string, // owned names
}

weapon_db_destroy :: proc(db: ^Weapon_Db) {
    for &w in db.weapons { delete(w.recoil) }
    delete(db.weapons)
    for s in db.strings { delete(s) }
    delete(db.strings)
    db^ = {}
}

weapon_find :: proc(db: ^Weapon_Db, name: string) -> int {
    for w, i in db.weapons { if w.name == name { return i } }
    return -1
}

// Defaults for a code-built weapon (the JSON loader starts from these too).
weapon_def_default :: proc() -> Weapon_Def {
    return {
        mode = .Semi, delivery = .Hitscan, interval = 0.15, burst = 3, burst_gap = 0.25,
        damage = 20, falloff_start = 20, falloff_end = 50, falloff_min = 0.5, range = 150, pellets = 1,
        proj_speed = 60, proj_gravity = 9.8,
        spread_hip = 1.5, spread_ads = 0.3, spread_move = 1.5, spread_air = 4, spread_bloom = 0.3, spread_max = 6, spread_recover = 8,
        recoil_recover = 10, recoil_delay = 0.1, recoil_ads = 0.7,
        magazine = 12, reserve = 60, reload_s = 1.4, reload_empty_s = 1.8,
        ads_fov = 50, ads_time = 0.18, switch_s = 0.5, pickup = 24,
    }
}

Weapon_Slot :: struct {
    def:     int,
    mag:     int,
    reserve: int,
}

Weapon_Phase :: enum u8 { Ready, Reloading, Switching }

Weapon_Event :: enum u8 { Fire, Dry_Fire, Reload_Start, Reload_Done, Reload_Cancel, Switch_Start, Switch_Done, Burst_Done }

// A round (or pellet) leaving the barrel: offsets in degrees from the aim
// (the view plus the recoil), right and up.
Weapon_Shot :: struct {
    yaw, pitch: f32,
    pellet:     int,
    round:      int, // rounds fired by this rig so far (1-based)
}

Weapon_Input :: struct {
    trigger:   bool, // held
    ads:       bool, // held
    reload:    bool, // pressed this step
    switch_to: int,  // slot to switch to (-1: none)
    move:      f32,  // speed as a fraction of the run speed (0..1)
    airborne:  bool,
}

Weapon_Step :: struct {
    events: bit_set[Weapon_Event],
    shots:  [WEAPON_MAX_SHOTS]Weapon_Shot,
    n:      int,
    def:    int, // the weapon that fired (current at the start of the step)
}

Weapon_Rig :: struct {
    slots:       [WEAPON_MAX_SLOTS]Weapon_Slot,
    count:       int,
    current:     int,
    pending:     int, // switch target
    phase:       Weapon_Phase,
    phase_left:  f32,
    phase_total: f32,
    cool:        f32, // seconds until the next round may leave
    burst_left:  int,
    trigger_was: bool,
    shot_index:  int, // into the recoil pattern
    since_shot:  f32,
    recoil:      [2]f32, // view offset now, degrees (pitch up, yaw right)
    bloom:       f32,
    ads:         f32, // 0 hip .. 1 aimed
    kick:        f32, // 1 on a shot, decays (viewmodel)
    rounds:      int, // fired in total
    rng:         Rng,
}

weapon_rig_make :: proc(seed: u64) -> Weapon_Rig {
    return {rng = rng_make(seed ~ 0x5eed_9a7f_11c3), pending = -1, since_shot = 10}
}

weapon_rig_def :: proc(rig: ^Weapon_Rig, db: ^Weapon_Db) -> ^Weapon_Def {
    if rig.count == 0 { return nil }
    return &db.weapons[rig.slots[rig.current].def]
}

weapon_rig_slot :: proc(rig: ^Weapon_Rig) -> ^Weapon_Slot {
    if rig.count == 0 { return nil }
    return &rig.slots[rig.current]
}

// The slot holding weapon def (-1: not carried).
weapon_rig_find :: proc(rig: ^Weapon_Rig, def: int) -> int {
    for i in 0 ..< rig.count { if rig.slots[i].def == def { return i } }
    return -1
}

// Give a weapon (a new one comes loaded, with `ammo` spare rounds) or, when
// already carried, `ammo` more spare rounds up to its reserve. Returns the
// rounds taken plus one for a new weapon (0: nothing taken, the pickup stays).
weapon_rig_give :: proc(rig: ^Weapon_Rig, db: ^Weapon_Db, def: int, ammo: int) -> int {
    if def < 0 || def >= len(db.weapons) { return 0 }
    d := &db.weapons[def]
    if s := weapon_rig_find(rig, def); s >= 0 {
        sl := &rig.slots[s]
        take := min(max(d.reserve - sl.reserve, 0), ammo)
        sl.reserve += take
        return take
    }
    if rig.count >= WEAPON_MAX_SLOTS { return 0 }
    rig.slots[rig.count] = {def = def, mag = d.magazine, reserve = min(ammo, d.reserve)}
    rig.count += 1
    return min(ammo, d.reserve) + 1
}

// The half angle of the spread cone now (degrees).
weapon_spread :: proc(rig: ^Weapon_Rig, d: ^Weapon_Def, move: f32, airborne: bool) -> f32 {
    base := math.lerp(d.spread_hip, d.spread_ads, rig.ads) + clamp(move, 0, 1) * d.spread_move * (1 - 0.5 * rig.ads)
    if airborne { base += d.spread_air }
    return min(base + rig.bloom, max(d.spread_max, base))
}

// The vertical FOV now: the game's own FOV blended toward the weapon's aimed FOV.
weapon_fov :: proc(rig: ^Weapon_Rig, db: ^Weapon_Db, base_fov_rad: f32) -> f32 {
    d := weapon_rig_def(rig, db)
    if d == nil || d.ads_fov <= 0 { return base_fov_rad }
    e := r3d_ease(.Smoothstep, rig.ads)
    return math.lerp(base_fov_rad, math.to_radians(d.ads_fov), e)
}

// Damage of one pellet at a distance (falloff; 0 past the range).
weapon_damage_at :: proc(d: ^Weapon_Def, dist: f32) -> f32 {
    if dist > d.range { return 0 }
    if dist <= d.falloff_start || d.falloff_end <= d.falloff_start { return d.damage }
    if dist >= d.falloff_end { return d.damage * d.falloff_min }
    k := (dist - d.falloff_start) / (d.falloff_end - d.falloff_start)
    return d.damage * math.lerp(f32(1), d.falloff_min, k)
}

// A point in the spread cone: uniform over the disc of half angle `cone`
// (degrees), so the density is even across the circle the player sees.
weapon_spread_sample :: proc(rng: ^Rng, cone: f32) -> [2]f32 {
    r := cone * math.sqrt(rng_range_f(rng, 0, 1))
    a := rng_range_f(rng, 0, 2 * math.PI)
    return {r * math.cos(a), r * math.sin(a)}
}

// The ray of a shot: the aim direction turned right by yaw and up by pitch
// (degrees). up is the world up (or the camera's).
weapon_shot_dir :: proc(fwd, up: [3]f32, yaw_deg, pitch_deg: f32) -> [3]f32 {
    f := linalg.normalize(fwd)
    right := linalg.cross(f, up)
    if linalg.length2(right) < 1e-8 { right = {1, 0, 0} }
    right = linalg.normalize(right)
    u := linalg.cross(right, f)
    ty, tp := math.tan(math.to_radians(yaw_deg)), math.tan(math.to_radians(pitch_deg))
    return linalg.normalize(f + right * ty + u * tp)
}

// A hitscan shot with the weapon's range and falloff: the nearest of the
// world and the targets (r3d_hitscan), and the damage it does.
weapon_hitscan :: proc(w: ^R3D_Collision_World, d: ^Weapon_Def, origin, dir: [3]f32, mask: u32, targets: []R3D_Hit_Target) -> (res: R3D_Hitscan_Result, damage: f32) {
    res = r3d_hitscan(w, origin, dir, d.range, mask, targets)
    if res.hit && res.target >= 0 { damage = weapon_damage_at(d, res.t) }
    return
}

// A projectile for a projectile weapon's shot (projectile3d.odin).
weapon_projectile :: proc(d: ^Weapon_Def, origin, dir: [3]f32, mask: u32) -> R3D_Projectile {
    return r3d_projectile_make(origin, linalg.normalize(dir) * d.proj_speed, 0.03, d.proj_gravity, mask, d.range / max(d.proj_speed, 1) + 1)
}

@(private = "file")
weapon_fire_round :: proc(rig: ^Weapon_Rig, d: ^Weapon_Def, in_: Weapon_Input, st: ^Weapon_Step) {
    slot := &rig.slots[rig.current]
    slot.mag -= 1
    rig.rounds += 1
    cone := weapon_spread(rig, d, in_.move, in_.airborne)
    for p in 0 ..< max(d.pellets, 1) {
        o := weapon_spread_sample(&rig.rng, cone)
        if st.n < WEAPON_MAX_SHOTS { st.shots[st.n] = {yaw = o.x, pitch = o.y, pellet = p, round = rig.rounds}; st.n += 1 }
    }
    if len(d.recoil) > 0 {
        k := d.recoil[min(rig.shot_index, len(d.recoil) - 1)]
        rig.recoil += k * math.lerp(f32(1), d.recoil_ads, rig.ads)
    }
    rig.shot_index += 1
    rig.bloom = min(rig.bloom + d.spread_bloom, max(d.spread_max, 0))
    rig.since_shot = 0
    rig.kick = 1
    st.events += {.Fire}
}

@(private = "file")
weapon_reload_start :: proc(rig: ^Weapon_Rig, d: ^Weapon_Def, st: ^Weapon_Step) -> bool {
    slot := &rig.slots[rig.current]
    if rig.phase != .Ready || slot.mag >= d.magazine || slot.reserve <= 0 { return false }
    rig.phase = .Reloading
    rig.phase_total = slot.mag == 0 ? d.reload_empty_s : d.reload_s
    rig.phase_left = rig.phase_total
    rig.burst_left = 0
    st.events += {.Reload_Start}
    return true
}

// One fixed step of the rig. Order: switching, reload (start, finish,
// cancel), firing, then recovery of recoil, bloom and the aim blend.
weapon_rig_update :: proc(rig: ^Weapon_Rig, db: ^Weapon_Db, in_: Weapon_Input, dt: f32) -> (st: Weapon_Step) {
    st.def = -1
    if rig.count == 0 { rig.trigger_was = in_.trigger; return }
    st.def = rig.slots[rig.current].def
    pressed := in_.trigger && !rig.trigger_was
    rig.trigger_was = in_.trigger
    rig.since_shot += dt
    rig.cool = max(rig.cool - dt, -dt) // a little credit carries a high rate across steps

    // switching: half the time puts the old weapon away, half draws the new
    if in_.switch_to >= 0 && in_.switch_to < rig.count && in_.switch_to != rig.current && rig.phase != .Switching {
        if rig.phase == .Reloading { st.events += {.Reload_Cancel} }
        rig.phase = .Switching
        rig.pending = in_.switch_to
        rig.phase_total = db.weapons[rig.slots[in_.switch_to].def].switch_s
        rig.phase_left = rig.phase_total
        rig.burst_left = 0
        st.events += {.Switch_Start}
    }
    if rig.phase == .Switching {
        half := rig.phase_total / 2
        before := rig.phase_left
        rig.phase_left -= dt
        if before > half && rig.phase_left <= half && rig.pending >= 0 {
            rig.current = rig.pending
            rig.pending = -1
            rig.shot_index, rig.bloom, rig.cool = 0, 0, 0
        }
        if rig.phase_left <= 0 {
            if rig.pending >= 0 { rig.current = rig.pending; rig.pending = -1 }
            rig.phase = .Ready
            rig.phase_left = 0
            st.events += {.Switch_Done}
        }
    }
    d := &db.weapons[rig.slots[rig.current].def]
    slot := &rig.slots[rig.current]

    // reload
    if in_.reload { weapon_reload_start(rig, d, &st) }
    if rig.phase == .Reloading {
        if pressed && slot.mag > 0 {
            // reload cancel: pulling the trigger with rounds left fires them
            rig.phase = .Ready
            rig.phase_left = 0
            st.events += {.Reload_Cancel}
        } else {
            rig.phase_left -= dt
            if rig.phase_left <= 0 {
                take := min(d.magazine - slot.mag, slot.reserve)
                slot.mag += take
                slot.reserve -= take
                rig.phase = .Ready
                rig.phase_left = 0
                st.events += {.Reload_Done}
            }
        }
    }

    // fire
    if rig.phase == .Ready {
        if d.mode == .Burst && pressed && rig.burst_left == 0 && rig.cool <= 0 { rig.burst_left = max(d.burst, 1) }
        want: bool
        switch d.mode {
        case .Semi: want = pressed
        case .Auto: want = in_.trigger
        case .Burst: want = rig.burst_left > 0
        }
        for guard := 0; want && rig.cool <= 0 && guard < 8; guard += 1 {
            if slot.mag <= 0 {
                if pressed { st.events += {.Dry_Fire} }
                rig.burst_left = 0
                weapon_reload_start(rig, d, &st) // reload on empty
                break
            }
            weapon_fire_round(rig, d, in_, &st)
            rig.cool += d.interval
            if d.mode == .Burst {
                rig.burst_left -= 1
                if rig.burst_left == 0 { rig.cool += d.burst_gap; st.events += {.Burst_Done} }
            }
            if slot.mag == 0 { rig.burst_left = 0; weapon_reload_start(rig, d, &st); break }
            if d.mode == .Semi || (d.mode == .Burst && rig.burst_left == 0) { break }
        }
    }
    if rig.cool < 0 && !(d.mode == .Auto && in_.trigger) && rig.burst_left == 0 { rig.cool = 0 }

    // recovery
    if rig.since_shot > d.recoil_delay {
        l := linalg.length(rig.recoil)
        step := d.recoil_recover * dt
        rig.recoil = l <= step ? {} : rig.recoil * (1 - step / l)
        if !in_.trigger && rig.burst_left == 0 && (rig.recoil == {} || rig.since_shot > d.recoil_delay + 0.35) { rig.shot_index = 0 }
    }
    rig.bloom = max(rig.bloom - d.spread_recover * dt, 0)
    aim := in_.ads && rig.phase != .Switching
    if d.ads_time <= 0 {
        rig.ads = aim ? 1 : 0
    } else {
        rig.ads = clamp(rig.ads + (aim ? dt : -dt) / d.ads_time, 0, 1)
    }
    rig.kick *= math.pow(f32(0.0005), dt) // about 0.1 s to a third
    return
}

// 0..1 through the current reload or switch (0 when ready).
weapon_rig_phase_progress :: proc(rig: ^Weapon_Rig) -> f32 {
    if rig.phase == .Ready || rig.phase_total <= 0 { return 0 }
    return clamp(1 - rig.phase_left / rig.phase_total, 0, 1)
}

// ---------------------------------------------------------------------------
// Pickups: weapons and ammo lying in the world
// ---------------------------------------------------------------------------

Weapon_Pickup :: struct {
    pos:       [3]f32,
    def:       int,
    ammo:      int, // rounds it gives (0: the weapon's pickup amount)
    respawn_s: f32, // 0: taken for good
    wait:      f32, // > 0: taken, back in wait seconds
}

// Collect the pickups within `radius` of pos that give something; returns a
// bit set of the pickups taken this step (first 64). Taken pickups respawn
// after respawn_s.
weapon_pickups_update :: proc(pickups: []Weapon_Pickup, rig: ^Weapon_Rig, db: ^Weapon_Db, pos: [3]f32, radius: f32, dt: f32) -> (taken: u64) {
    for &p, i in pickups {
        if p.wait > 0 {
            if p.respawn_s > 0 { p.wait = max(p.wait - dt, 0) }
            continue
        }
        if linalg.length(p.pos - pos) > radius { continue }
        ammo := p.ammo > 0 ? p.ammo : (p.def >= 0 && p.def < len(db.weapons) ? db.weapons[p.def].pickup : 0)
        if weapon_rig_give(rig, db, p.def, ammo) > 0 {
            p.wait = p.respawn_s > 0 ? p.respawn_s : max(f32)
            if i < 64 { taken |= 1 << uint(i) }
        }
    }
    return
}

weapon_pickup_available :: proc(p: ^Weapon_Pickup) -> bool { return p.wait <= 0 }
