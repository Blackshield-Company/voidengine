package voidengine

// ============================================================================
// shooter_json: Weapon_Db from JSON (format "weapons", version 1; the format
// and an example are in docs/SHOOTER.md). Like the abilities file, the
// loader collects every error it finds, each naming its place:
// `weapons[1].mode: unknown fire mode "full" (semi, auto, burst)`,
// `weapons[0].spread: unknown field "hipp" (known: hip, ads, ...)`,
// `weapons[2].recoil.pattern[3]: expected [pitch, yaw]`. A file with any
// error loads nothing.
// ============================================================================

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

WEAPON_MAX_ERRORS :: 32
WEAPON_MAX_WEAPONS :: 64

@(private = "file")
Wp_Parse :: struct {
    db:   ^Weapon_Db,
    errs: [dynamic]string,
}

@(private = "file")
wp_fail :: proc(p: ^Wp_Parse, format: string, args: ..any) {
    if len(p.errs) < WEAPON_MAX_ERRORS { append(&p.errs, fmt.tprintf(format, ..args)) }
}

@(private = "file")
wp_known :: proc(p: ^Wp_Parse, where_: string, obj: json.Object, fields: []string) {
    // report in the order of the known list's absence, deterministic: sort the unknown keys
    unknown := make([dynamic]string, context.temp_allocator)
    for k in obj {
        found := false
        for f in fields { if f == k { found = true; break } }
        if !found { append(&unknown, k) }
    }
    for i in 1 ..< len(unknown) { for j := i; j > 0 && unknown[j] < unknown[j - 1]; j -= 1 { unknown[j], unknown[j - 1] = unknown[j - 1], unknown[j] } }
    for k in unknown { wp_fail(p, "%s: unknown field %q (known: %s)", where_, k, strings.join(fields, ", ", context.temp_allocator)) }
}

@(private = "file")
wp_num :: proc(p: ^Wp_Parse, where_: string, obj: json.Object, key: string, def: f32, lo: f32 = 0, hi: f32 = max(f32), required := false) -> f32 {
    v, has := obj[key]
    if !has {
        if required { wp_fail(p, "%s: missing %q", where_, key) }
        return def
    }
    x: f32
    #partial switch n in v {
    case json.Integer: x = f32(n)
    case json.Float: x = f32(n)
    case:
        wp_fail(p, "%s.%s: expected a number", where_, key)
        return def
    }
    if x < lo || x > hi {
        if hi == max(f32) { wp_fail(p, "%s.%s: %v must be %v or more", where_, key, x, lo) } else { wp_fail(p, "%s.%s: %v is outside %v..%v", where_, key, x, lo, hi) }
        return def
    }
    return x
}

@(private = "file")
wp_str :: proc(p: ^Wp_Parse, where_: string, obj: json.Object, key: string, required := false) -> string {
    v, has := obj[key]
    if !has {
        if required { wp_fail(p, "%s: missing %q", where_, key) }
        return ""
    }
    if s, ok := v.(json.String); ok { return s }
    wp_fail(p, "%s.%s: expected a string", where_, key)
    return ""
}

@(private = "file")
wp_own :: proc(p: ^Wp_Parse, s: string) -> string {
    if len(s) == 0 { return "" }
    c := strings.clone(s)
    append(&p.db.strings, c)
    return c
}

@(private = "file")
wp_sub :: proc(p: ^Wp_Parse, where_: string, obj: json.Object, key: string) -> (json.Object, bool) {
    v, has := obj[key]
    if !has { return nil, false }
    if o, ok := v.(json.Object); ok { return o, true }
    wp_fail(p, "%s.%s: expected an object", where_, key)
    return nil, false
}

// Parses weapons from JSON text. On any error db is empty and errs lists
// them (temp allocator). The db owns its strings (weapon_db_destroy).
weapon_db_parse :: proc(text: string) -> (db: Weapon_Db, errs: []string) {
    p := Wp_Parse{db = &db}
    p.errs = make([dynamic]string, context.temp_allocator)
    root, perr := json.parse_string(text, .JSON5, parse_integers = true, allocator = context.temp_allocator)
    if perr != .None {
        wp_fail(&p, "not valid JSON: %v", perr)
        return db, p.errs[:]
    }
    top, ok := root.(json.Object)
    if !ok { wp_fail(&p, "the file must hold one object"); return db, p.errs[:] }
    wp_known(&p, "file", top, {"format", "version", "weapons"})
    if f := wp_str(&p, "file", top, "format"); len(f) > 0 && f != "weapons" { wp_fail(&p, "file.format: expected \"weapons\", found %q", f) }
    if v := wp_num(&p, "file", top, "version", 1); v != 1 { wp_fail(&p, "file.version: %v is not supported (this engine reads 1)", v) }
    list: json.Array
    if v, has := top["weapons"]; has {
        if a, isarr := v.(json.Array); isarr { list = a } else { wp_fail(&p, "file.weapons: expected a list") }
    }
    if len(list) == 0 { wp_fail(&p, "file: \"weapons\" must list at least one weapon") }
    if len(list) > WEAPON_MAX_WEAPONS { wp_fail(&p, "weapons: %d weapons, at most %d", len(list), WEAPON_MAX_WEAPONS) }
    for v, i in list {
        if i >= WEAPON_MAX_WEAPONS { break }
        w := fmt.tprintf("weapons[%d]", i)
        o, isobj := v.(json.Object)
        if !isobj { wp_fail(&p, "%s: expected an object", w); continue }
        wp_known(&p, w, o, {"name", "look", "mode", "delivery", "rate", "burst", "burst_gap", "damage", "falloff", "range", "pellets",
            "projectile", "spread", "recoil", "magazine", "reserve", "reload", "reload_empty", "ads_fov", "ads_time", "switch", "pickup"})
        d := weapon_def_default()
        name := wp_str(&p, w, o, "name", true)
        if len(name) > 0 {
            if weapon_find(&db, name) >= 0 { wp_fail(&p, "%s.name: %q is used twice", w, name) }
            d.name = wp_own(&p, name)
        }
        d.look = wp_own(&p, wp_str(&p, w, o, "look"))
        if m := wp_str(&p, w, o, "mode"); len(m) > 0 {
            found := false
            for n, k in WEAPON_MODE_NAMES { if n == m { d.mode = k; found = true } }
            if !found { wp_fail(&p, "%s.mode: unknown fire mode %q (semi, auto, burst)", w, m) }
        }
        if m := wp_str(&p, w, o, "delivery"); len(m) > 0 {
            found := false
            for n, k in WEAPON_DELIVERY_NAMES { if n == m { d.delivery = k; found = true } }
            if !found { wp_fail(&p, "%s.delivery: unknown delivery %q (hitscan, projectile)", w, m) }
        }
        rate := wp_num(&p, w, o, "rate", 60 / d.interval, 1, 3000, true)
        d.interval = 60 / rate
        d.burst = int(wp_num(&p, w, o, "burst", f32(d.burst), 1, 16))
        d.burst_gap = wp_num(&p, w, o, "burst_gap", d.burst_gap)
        d.damage = wp_num(&p, w, o, "damage", d.damage, 0, max(f32), true)
        d.range = wp_num(&p, w, o, "range", d.range, 0.1)
        d.pellets = int(wp_num(&p, w, o, "pellets", f32(d.pellets), 1, 16))
        if v, has := o["falloff"]; has {
            a, isarr := v.(json.Array)
            if !isarr || len(a) != 3 {
                wp_fail(&p, "%s.falloff: expected [start, end, min fraction]", w)
            } else {
                fo: [3]f32
                good := true
                for e, k in a {
                    #partial switch n in e {
                    case json.Integer: fo[k] = f32(n)
                    case json.Float: fo[k] = f32(n)
                    case: good = false
                    }
                }
                switch {
                case !good: wp_fail(&p, "%s.falloff: expected [start, end, min fraction]", w)
                case fo[0] < 0 || fo[1] < fo[0]: wp_fail(&p, "%s.falloff: the end (%v) must not come before the start (%v)", w, fo[1], fo[0])
                case fo[2] < 0 || fo[2] > 1: wp_fail(&p, "%s.falloff: min fraction %v is outside 0..1", w, fo[2])
                case: d.falloff_start, d.falloff_end, d.falloff_min = fo[0], fo[1], fo[2]
                }
            }
        }
        if po, has := wp_sub(&p, w, o, "projectile"); has {
            pw := fmt.tprintf("%s.projectile", w)
            wp_known(&p, pw, po, {"speed", "gravity"})
            d.proj_speed = wp_num(&p, pw, po, "speed", d.proj_speed, 0.1)
            d.proj_gravity = wp_num(&p, pw, po, "gravity", d.proj_gravity)
        }
        if so, has := wp_sub(&p, w, o, "spread"); has {
            sw := fmt.tprintf("%s.spread", w)
            wp_known(&p, sw, so, {"hip", "ads", "move", "air", "bloom", "max", "recover"})
            d.spread_hip = wp_num(&p, sw, so, "hip", d.spread_hip, 0, 45)
            d.spread_ads = wp_num(&p, sw, so, "ads", d.spread_ads, 0, 45)
            d.spread_move = wp_num(&p, sw, so, "move", d.spread_move, 0, 45)
            d.spread_air = wp_num(&p, sw, so, "air", d.spread_air, 0, 45)
            d.spread_bloom = wp_num(&p, sw, so, "bloom", d.spread_bloom, 0, 45)
            d.spread_max = wp_num(&p, sw, so, "max", d.spread_max, 0, 45)
            d.spread_recover = wp_num(&p, sw, so, "recover", d.spread_recover)
        }
        if ro, has := wp_sub(&p, w, o, "recoil"); has {
            rw := fmt.tprintf("%s.recoil", w)
            wp_known(&p, rw, ro, {"pattern", "recover", "delay", "ads_scale"})
            d.recoil_recover = wp_num(&p, rw, ro, "recover", d.recoil_recover)
            d.recoil_delay = wp_num(&p, rw, ro, "delay", d.recoil_delay)
            d.recoil_ads = wp_num(&p, rw, ro, "ads_scale", d.recoil_ads, 0, 2)
            if v, has2 := ro["pattern"]; has2 {
                a, isarr := v.(json.Array)
                if !isarr { wp_fail(&p, "%s.pattern: expected a list of [pitch, yaw]", rw) }
                for e, k in a {
                    pair, ispair := e.(json.Array)
                    kk: [2]f32
                    good := ispair && len(pair) == 2
                    if good {
                        for x, c in pair {
                            #partial switch n in x {
                            case json.Integer: kk[c] = f32(n)
                            case json.Float: kk[c] = f32(n)
                            case: good = false
                            }
                        }
                    }
                    if !good { wp_fail(&p, "%s.pattern[%d]: expected [pitch, yaw]", rw, k); continue }
                    append(&d.recoil, kk)
                }
            }
        }
        d.magazine = int(wp_num(&p, w, o, "magazine", f32(d.magazine), 1, 1000, true))
        d.reserve = int(wp_num(&p, w, o, "reserve", f32(d.reserve), 0, 10000))
        d.reload_s = wp_num(&p, w, o, "reload", d.reload_s)
        d.reload_empty_s = wp_num(&p, w, o, "reload_empty", d.reload_s)
        d.ads_fov = wp_num(&p, w, o, "ads_fov", d.ads_fov, 0, 120)
        d.ads_time = wp_num(&p, w, o, "ads_time", d.ads_time)
        d.switch_s = wp_num(&p, w, o, "switch", d.switch_s)
        d.pickup = int(wp_num(&p, w, o, "pickup", f32(d.magazine * 2), 0, 10000))
        append(&db.weapons, d)
    }
    if len(p.errs) > 0 { weapon_db_destroy(&db) }
    return db, p.errs[:]
}

// Reads and parses a file (weapon_db_parse); a missing file is an error.
weapon_db_load_file :: proc(path: string) -> (db: Weapon_Db, errs: []string) {
    data, err := os.read_entire_file(path, context.temp_allocator)
    if err != nil {
        e := make([]string, 1, context.temp_allocator)
        e[0] = fmt.tprintf("%s: cannot read the file", path)
        return {}, e
    }
    db, errs = weapon_db_parse(string(data))
    if len(errs) > 0 {
        prefixed := make([]string, len(errs), context.temp_allocator)
        for e, i in errs { prefixed[i] = fmt.tprintf("%s: %s", path, e) }
        errs = prefixed
    }
    return
}

// A starter set of weapons (the fps starter's weapons.json holds the same):
// a semi-automatic pistol, an automatic rifle with a climbing recoil
// pattern, a burst carbine, a pump shotgun of eight pellets and a slow
// projectile launcher.
WEAPONS_STARTER_JSON :: `{
  "format": "weapons",
  "version": 1,
  "weapons": [
    {"name": "pistol", "look": "pistol", "mode": "semi", "rate": 400, "damage": 26, "falloff": [15, 40, 0.6], "range": 90,
     "spread": {"hip": 0.9, "ads": 0.15, "move": 1.2, "air": 3, "bloom": 0.5, "max": 4, "recover": 10},
     "recoil": {"pattern": [[1.6, 0.2], [1.7, -0.3], [1.8, 0.25]], "recover": 14, "delay": 0.08, "ads_scale": 0.7},
     "magazine": 12, "reserve": 72, "reload": 1.2, "reload_empty": 1.5, "ads_fov": 55, "ads_time": 0.14, "switch": 0.4, "pickup": 24},
    {"name": "rifle", "look": "rifle", "mode": "auto", "rate": 600, "damage": 22, "falloff": [25, 60, 0.55], "range": 150,
     "spread": {"hip": 1.6, "ads": 0.2, "move": 1.8, "air": 5, "bloom": 0.22, "max": 5, "recover": 7},
     "recoil": {"pattern": [[0.54, 0.0], [0.6, 0.09], [0.63, 0.18], [0.66, 0.12], [0.6, -0.12], [0.57, -0.27], [0.54, -0.3], [0.48, -0.12], [0.48, 0.15], [0.45, 0.3], [0.42, 0.27], [0.42, 0.06], [0.39, -0.18], [0.39, -0.3]],
                "recover": 11, "delay": 0.12, "ads_scale": 0.6},
     "magazine": 30, "reserve": 150, "reload": 1.7, "reload_empty": 2.2, "ads_fov": 45, "ads_time": 0.2, "switch": 0.5, "pickup": 60},
    {"name": "carbine", "look": "carbine", "mode": "burst", "rate": 900, "burst": 3, "burst_gap": 0.28, "damage": 24, "falloff": [30, 70, 0.6], "range": 160,
     "spread": {"hip": 1.3, "ads": 0.12, "move": 1.5, "air": 4, "bloom": 0.15, "max": 4, "recover": 8},
     "recoil": {"pattern": [[0.7, 0.1], [0.8, -0.1], [0.9, 0.15]], "recover": 12, "delay": 0.1, "ads_scale": 0.55},
     "magazine": 24, "reserve": 120, "reload": 1.6, "reload_empty": 2.0, "ads_fov": 40, "ads_time": 0.2, "switch": 0.5, "pickup": 48},
    {"name": "shotgun", "look": "shotgun", "mode": "semi", "rate": 75, "pellets": 8, "damage": 11, "falloff": [6, 18, 0.25], "range": 40,
     "spread": {"hip": 5, "ads": 3.5, "move": 1, "air": 2, "bloom": 0, "max": 8, "recover": 6},
     "recoil": {"pattern": [[4.5, 0.6]], "recover": 16, "delay": 0.2, "ads_scale": 0.8},
     "magazine": 6, "reserve": 30, "reload": 2.4, "reload_empty": 2.8, "ads_fov": 60, "ads_time": 0.18, "switch": 0.6, "pickup": 12},
    {"name": "launcher", "look": "launcher", "mode": "semi", "delivery": "projectile", "rate": 50, "damage": 90, "falloff": [0, 0, 1], "range": 80,
     "projectile": {"speed": 28, "gravity": 6},
     "spread": {"hip": 0.8, "ads": 0.3, "move": 1, "air": 2, "bloom": 0, "max": 3, "recover": 4},
     "recoil": {"pattern": [[6, 0]], "recover": 12, "delay": 0.25, "ads_scale": 0.8},
     "magazine": 1, "reserve": 6, "reload": 2.0, "reload_empty": 2.0, "ads_fov": 50, "ads_time": 0.22, "switch": 0.7, "pickup": 2}
  ]
}`
