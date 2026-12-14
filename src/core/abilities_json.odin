package voidengine

// ============================================================================
// abilities_json: Ability_Db from JSON (docs/ABILITIES.md has the format and
// an example). Validation collects every error it finds, each naming its
// place: `abilities[2].costs[0].stat: unknown stat "manna" (known: hp, mana,
// stamina)`, `effects[1]: unknown field "duraton"`, `stats[4].derived[0]:
// "strength" must come before "attack"`. A file with any error loads
// nothing (the caller keeps its old data). Hot reload (ability_db_reload)
// swaps in edited numbers while the names and order stay the same; a change
// of structure reports that a restart is needed.
// ============================================================================

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

ABL_MAX_ERRORS :: 32

@(private = "file")
Abl_Parse :: struct {
    db:   ^Ability_Db,
    errs: [dynamic]string, // temp allocator
}

@(private = "file")
ap_fail :: proc(p: ^Abl_Parse, format: string, args: ..any) {
    if len(p.errs) < ABL_MAX_ERRORS { append(&p.errs, fmt.tprintf(format, ..args)) }
}

@(private = "file")
ap_known :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, fields: []string) {
    for k in obj {
        found := false
        for f in fields { if f == k { found = true; break } }
        if !found { ap_fail(p, "%s: unknown field %q (known: %s)", where_, k, strings.join(fields, ", ", context.temp_allocator)) }
    }
}

@(private = "file")
ap_num :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, key: string, def: f32, required := false) -> f32 {
    v, has := obj[key]
    if !has {
        if required { ap_fail(p, "%s: missing %q", where_, key) }
        return def
    }
    #partial switch x in v {
    case json.Integer: return f32(x)
    case json.Float: return f32(x)
    }
    ap_fail(p, "%s.%s: expected a number", where_, key)
    return def
}

@(private = "file")
ap_bool :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, key: string, def: bool) -> bool {
    v, has := obj[key]
    if !has { return def }
    if b, ok := v.(json.Boolean); ok { return b }
    ap_fail(p, "%s.%s: expected true or false", where_, key)
    return def
}

@(private = "file")
ap_str :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, key: string, required := false) -> string {
    v, has := obj[key]
    if !has {
        if required { ap_fail(p, "%s: missing %q", where_, key) }
        return ""
    }
    if s, ok := v.(json.String); ok { return s }
    ap_fail(p, "%s.%s: expected a string", where_, key)
    return ""
}

@(private = "file")
ap_arr :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, key: string) -> json.Array {
    v, has := obj[key]
    if !has { return nil }
    if a, ok := v.(json.Array); ok { return a }
    ap_fail(p, "%s.%s: expected a list", where_, key)
    return nil
}

@(private = "file")
ap_obj :: proc(p: ^Abl_Parse, where_: string, v: json.Value) -> (json.Object, bool) {
    if o, ok := v.(json.Object); ok { return o, true }
    ap_fail(p, "%s: expected an object", where_)
    return nil, false
}

@(private = "file")
ap_own :: proc(p: ^Abl_Parse, s: string) -> string {
    if len(s) == 0 { return "" }
    c := strings.clone(s)
    append(&p.db.strings, c)
    return c
}

@(private = "file")
ap_names :: proc(names: []string) -> string {
    if len(names) == 0 { return "none" }
    return strings.join(names, ", ", context.temp_allocator)
}

@(private = "file")
ap_stat :: proc(p: ^Abl_Parse, where_: string, name: string, want_resource := false) -> int {
    names := make([dynamic]string, context.temp_allocator)
    for s, i in p.db.stats {
        if s.name == name {
            if want_resource && !s.resource { ap_fail(p, "%s: %q is not a resource stat (resource: true)", where_, name); return -1 }
            return i
        }
        append(&names, s.name)
    }
    ap_fail(p, "%s: unknown stat %q (known: %s)", where_, name, ap_names(names[:]))
    return -1
}

@(private = "file")
ap_effect :: proc(p: ^Abl_Parse, where_: string, name: string) -> int {
    names := make([dynamic]string, context.temp_allocator)
    for e, i in p.db.effects {
        if e.name == name { return i }
        append(&names, e.name)
    }
    ap_fail(p, "%s: unknown effect %q (known: %s)", where_, name, ap_names(names[:]))
    return -1
}

@(private = "file")
ap_color :: proc(p: ^Abl_Parse, where_: string, obj: json.Object, def: Ui_Color) -> Ui_Color {
    v, has := obj["color"]
    if !has { return def }
    arr, ok := v.(json.Array)
    if !ok || (len(arr) != 3 && len(arr) != 4) { ap_fail(p, "%s.color: expected [r, g, b] or [r, g, b, a] (0..255)", where_); return def }
    out := Ui_Color{0, 0, 0, 255}
    for e, i in arr {
        n, isn := e.(json.Integer)
        if !isn || n < 0 || n > 255 { ap_fail(p, "%s.color[%d]: expected an integer 0..255", where_, i); return def }
        out[i] = u8(n)
    }
    return out
}

@(private = "file")
ap_name_ok :: proc(p: ^Abl_Parse, where_: string, name: string, seen: ^[dynamic]string) {
    if len(name) == 0 { return }
    for c in name {
        if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {
            ap_fail(p, "%s.name: %q must be lowercase letters, digits and _", where_, name)
            break
        }
    }
    for s in seen { if s == name { ap_fail(p, "%s.name: %q is used twice", where_, name); break } }
    append(seen, name)
}

STAT_MOD_OP_NAMES := [Stat_Mod_Op]string{.Flat = "flat", .Percent_Add = "percent_add", .Multiply = "multiply", .Override = "override"}
EFFECT_STACKING_NAMES := [Effect_Stacking]string{.Refresh = "refresh", .Stack = "stack", .Independent = "independent"}
ABILITY_TARGET_NAMES := [Ability_Target_Kind]string{.Self = "self", .Unit = "unit", .Point = "point", .Area = "area"}

// Parses ability data from JSON text. On any error db is empty and errs
// lists them (temp allocator). The db owns its strings (ability_db_destroy).
ability_db_parse :: proc(text: string) -> (db: Ability_Db, errs: []string) {
    p := Abl_Parse{db = &db}
    p.errs = make([dynamic]string, context.temp_allocator)
    root, perr := json.parse_string(text, .JSON5, parse_integers = true, allocator = context.temp_allocator)
    if perr != .None {
        ap_fail(&p, "not valid JSON: %v", perr)
        return db, p.errs[:]
    }
    top, ok := root.(json.Object)
    if !ok { ap_fail(&p, "the file must hold one object"); return db, p.errs[:] }
    ap_known(&p, "file", top, {"format", "version", "global_cooldown", "tags", "stats", "effects", "abilities", "blocks"})
    if f := ap_str(&p, "file", top, "format"); len(f) > 0 && f != "abilities" { ap_fail(&p, "file.format: expected \"abilities\", found %q", f) }
    if v := ap_num(&p, "file", top, "version", 1); v != 1 { ap_fail(&p, "file.version: %v is newer than this engine reads (1)", v) }
    db.global_cooldown = ap_num(&p, "file", top, "global_cooldown", 0)
    if db.global_cooldown < 0 { ap_fail(&p, "file.global_cooldown: must be 0 or more") }

    // tags: declared, or collected from the effects in order of first use
    for t, i in ap_arr(&p, "file", top, "tags") {
        s, isstr := t.(json.String)
        if !isstr { ap_fail(&p, "tags[%d]: expected a string", i); continue }
        if ability_db_tag(&db, s) < 0 { append(&db.tags, ap_own(&p, s)) }
    }

    seen := make([dynamic]string, context.temp_allocator)
    // stats
    stats := ap_arr(&p, "file", top, "stats")
    if len(stats) == 0 { ap_fail(&p, "file: \"stats\" must list at least one stat") }
    if len(stats) > ABL_MAX_STATS { ap_fail(&p, "stats: %d stats, at most %d", len(stats), ABL_MAX_STATS) }
    for v, i in stats {
        if i >= ABL_MAX_STATS { break }
        w := fmt.tprintf("stats[%d]", i)
        o, isobj := ap_obj(&p, w, v)
        if !isobj { append(&db.stats, Stat_Def{regen = -1}); continue }
        ap_known(&p, w, o, {"name", "base", "min", "max", "resource", "regen", "start", "derived"})
        d := Stat_Def{regen = -1, start_full = true}
        d.name = ap_own(&p, ap_str(&p, w, o, "name", true))
        ap_name_ok(&p, w, d.name, &seen)
        d.base = ap_num(&p, w, o, "base", 0)
        d.min = ap_num(&p, w, o, "min", -1e9)
        d.max = ap_num(&p, w, o, "max", 1e9)
        if d.min > d.max { ap_fail(&p, "%s: min %v is above max %v", w, d.min, d.max) }
        d.resource = ap_bool(&p, w, o, "resource", false)
        if _, has := o["start"]; has {
            d.start_full = false
            d.start = ap_num(&p, w, o, "start", 0)
            if !d.resource { ap_fail(&p, "%s.start: only a resource stat has a start value", w) }
        }
        append(&db.stats, d)
    }
    // second pass: regen and derived refer to other stats by name
    for v, i in stats {
        if i >= len(db.stats) { break }
        w := fmt.tprintf("stats[%d]", i)
        o, isobj := v.(json.Object)
        if !isobj { continue }
        d := &db.stats[i]
        if rn := ap_str(&p, w, o, "regen"); len(rn) > 0 {
            if !d.resource { ap_fail(&p, "%s.regen: only a resource stat regenerates", w) }
            d.regen = ap_stat(&p, fmt.tprintf("%s.regen", w), rn)
        }
        for dv, k in ap_arr(&p, w, o, "derived") {
            dw := fmt.tprintf("%s.derived[%d]", w, k)
            if k >= ABL_MAX_DERIVED { ap_fail(&p, "%s: at most %d derived terms", dw, ABL_MAX_DERIVED); break }
            dobj, dok := ap_obj(&p, dw, dv)
            if !dok { continue }
            ap_known(&p, dw, dobj, {"from", "scale"})
            from := ap_str(&p, dw, dobj, "from", true)
            fi := len(from) > 0 ? ap_stat(&p, fmt.tprintf("%s.from", dw), from) : -1
            if fi >= i { ap_fail(&p, "%s: %q must come before %q (stats derive from earlier stats)", dw, from, d.name); fi = -1 }
            if fi >= 0 {
                d.derived[d.nderived] = {from = fi, scale = ap_num(&p, dw, dobj, "scale", 1)}
                d.nderived += 1
            }
        }
    }

    // effects
    clear(&seen)
    for v, i in ap_arr(&p, "file", top, "effects") {
        w := fmt.tprintf("effects[%d]", i)
        o, isobj := ap_obj(&p, w, v)
        if !isobj { continue }
        ap_known(&p, w, o, {"name", "title", "description", "icon", "color", "tags", "duration", "apply", "tick", "mods", "stacking", "max_stacks"})
        d := Effect_Def{apply_stat = -1, tick_stat = -1, max_stacks = 1, color = {200, 200, 210, 255}}
        d.name = ap_own(&p, ap_str(&p, w, o, "name", true))
        ap_name_ok(&p, w, d.name, &seen)
        d.title = ap_own(&p, ap_str(&p, w, o, "title"))
        if len(d.title) == 0 { d.title = d.name }
        d.description = ap_own(&p, ap_str(&p, w, o, "description"))
        d.icon = ap_own(&p, ap_str(&p, w, o, "icon"))
        d.color = ap_color(&p, w, o, d.color)
        d.duration = ap_num(&p, w, o, "duration", 0, true)
        for t, k in ap_arr(&p, w, o, "tags") {
            s, isstr := t.(json.String)
            if !isstr { ap_fail(&p, "%s.tags[%d]: expected a string", w, k); continue }
            ti := ability_db_tag(&db, s)
            if ti < 0 {
                if len(db.tags) >= ABL_MAX_TAGS { ap_fail(&p, "%s.tags[%d]: more than %d tags in the file", w, k, ABL_MAX_TAGS); continue }
                append(&db.tags, ap_own(&p, s))
                ti = len(db.tags) - 1
            }
            d.tags += {ti}
        }
        if av, has := o["apply"]; has {
            aw := fmt.tprintf("%s.apply", w)
            if ao, aok := ap_obj(&p, aw, av); aok {
                ap_known(&p, aw, ao, {"stat", "amount"})
                d.apply_stat = ap_stat(&p, fmt.tprintf("%s.stat", aw), ap_str(&p, aw, ao, "stat", true), true)
                d.apply_amount = ap_num(&p, aw, ao, "amount", 0, true)
            }
        }
        if tv, has := o["tick"]; has {
            tw := fmt.tprintf("%s.tick", w)
            if to, tok := ap_obj(&p, tw, tv); tok {
                ap_known(&p, tw, to, {"every", "stat", "amount"})
                d.tick_every = ap_num(&p, tw, to, "every", 0, true)
                if d.tick_every <= 0 { ap_fail(&p, "%s.every: must be above 0", tw) }
                d.tick_stat = ap_stat(&p, fmt.tprintf("%s.stat", tw), ap_str(&p, tw, to, "stat", true), true)
                d.tick_amount = ap_num(&p, tw, to, "amount", 0, true)
                if d.duration == 0 { ap_fail(&p, "%s: an instant effect (duration 0) cannot tick", tw) }
            }
        }
        for mv, k in ap_arr(&p, w, o, "mods") {
            mw := fmt.tprintf("%s.mods[%d]", w, k)
            if k >= ABL_MAX_EFFECT_MODS { ap_fail(&p, "%s: at most %d modifiers", mw, ABL_MAX_EFFECT_MODS); break }
            mo, mok := ap_obj(&p, mw, mv)
            if !mok { continue }
            ap_known(&p, mw, mo, {"stat", "op", "value"})
            m := Stat_Mod{stat = ap_stat(&p, fmt.tprintf("%s.stat", mw), ap_str(&p, mw, mo, "stat", true))}
            opn := ap_str(&p, mw, mo, "op", true)
            found := false
            for name, op in STAT_MOD_OP_NAMES { if name == opn { m.op = op; found = true } }
            if !found && len(opn) > 0 { ap_fail(&p, "%s.op: unknown %q (flat, percent_add, multiply, override)", mw, opn) }
            m.value = ap_num(&p, mw, mo, "value", 0, true)
            if m.stat >= 0 { d.mods[d.nmods] = m; d.nmods += 1 }
        }
        if d.duration == 0 && d.nmods > 0 { ap_fail(&p, "%s.mods: an instant effect (duration 0) cannot hold modifiers", w) }
        if sn := ap_str(&p, w, o, "stacking"); len(sn) > 0 {
            found := false
            for name, st in EFFECT_STACKING_NAMES { if name == sn { d.stacking = st; found = true } }
            if !found { ap_fail(&p, "%s.stacking: unknown %q (refresh, stack, independent)", w, sn) }
        }
        d.max_stacks = int(ap_num(&p, w, o, "max_stacks", 1))
        if d.max_stacks < 1 || d.max_stacks > 255 { ap_fail(&p, "%s.max_stacks: must be 1..255", w) }
        if d.max_stacks > 1 && d.stacking != .Stack { ap_fail(&p, "%s.max_stacks: only \"stacking\": \"stack\" uses it", w) }
        append(&db.effects, d)
    }

    // abilities
    clear(&seen)
    for v, i in ap_arr(&p, "file", top, "abilities") {
        w := fmt.tprintf("abilities[%d]", i)
        o, isobj := ap_obj(&p, w, v)
        if !isobj { continue }
        ap_known(&p, w, o, {"name", "title", "description", "icon", "costs", "cooldown", "gcd", "charges", "cast_time", "target", "range", "radius", "effects", "self_effects"})
        d := Ability_Def{charges = 1, gcd = true}
        d.name = ap_own(&p, ap_str(&p, w, o, "name", true))
        ap_name_ok(&p, w, d.name, &seen)
        d.title = ap_own(&p, ap_str(&p, w, o, "title"))
        if len(d.title) == 0 { d.title = d.name }
        d.description = ap_own(&p, ap_str(&p, w, o, "description"))
        d.icon = ap_own(&p, ap_str(&p, w, o, "icon"))
        for cv, k in ap_arr(&p, w, o, "costs") {
            cw := fmt.tprintf("%s.costs[%d]", w, k)
            if k >= ABL_MAX_COSTS { ap_fail(&p, "%s: at most %d costs", cw, ABL_MAX_COSTS); break }
            co, cok := ap_obj(&p, cw, cv)
            if !cok { continue }
            ap_known(&p, cw, co, {"stat", "amount"})
            st := ap_stat(&p, fmt.tprintf("%s.stat", cw), ap_str(&p, cw, co, "stat", true), true)
            amt := ap_num(&p, cw, co, "amount", 0, true)
            if amt < 0 { ap_fail(&p, "%s.amount: must be 0 or more", cw) }
            if st >= 0 { d.costs[d.ncosts] = {st, amt}; d.ncosts += 1 }
        }
        d.cooldown = ap_num(&p, w, o, "cooldown", 0)
        if d.cooldown < 0 { ap_fail(&p, "%s.cooldown: must be 0 or more", w) }
        d.gcd = ap_bool(&p, w, o, "gcd", true)
        d.charges = int(ap_num(&p, w, o, "charges", 1))
        if d.charges < 1 || d.charges > 255 { ap_fail(&p, "%s.charges: must be 1..255", w) }
        if d.charges > 1 && d.cooldown <= 0 { ap_fail(&p, "%s.charges: charges need a cooldown to recharge in", w) }
        d.cast_time = ap_num(&p, w, o, "cast_time", 0)
        if d.cast_time < 0 { ap_fail(&p, "%s.cast_time: must be 0 or more", w) }
        tn := ap_str(&p, w, o, "target")
        if len(tn) > 0 {
            found := false
            for name, k in ABILITY_TARGET_NAMES { if name == tn { d.target = k; found = true } }
            if !found { ap_fail(&p, "%s.target: unknown %q (self, unit, point, area)", w, tn) }
        }
        d.range = ap_num(&p, w, o, "range", 0)
        d.radius = ap_num(&p, w, o, "radius", 0)
        if d.target == .Area && d.radius <= 0 { ap_fail(&p, "%s.radius: an area ability needs a radius above 0", w) }
        for ev, k in ap_arr(&p, w, o, "effects") {
            ew := fmt.tprintf("%s.effects[%d]", w, k)
            if k >= ABL_MAX_ABILITY_EFFECTS { ap_fail(&p, "%s: at most %d effects", ew, ABL_MAX_ABILITY_EFFECTS); break }
            s, isstr := ev.(json.String)
            if !isstr { ap_fail(&p, "%s: expected an effect name", ew); continue }
            if e := ap_effect(&p, ew, s); e >= 0 { d.effects[d.neffects] = e; d.neffects += 1 }
        }
        for ev, k in ap_arr(&p, w, o, "self_effects") {
            ew := fmt.tprintf("%s.self_effects[%d]", w, k)
            if k >= ABL_MAX_ABILITY_EFFECTS { ap_fail(&p, "%s: at most %d effects", ew, ABL_MAX_ABILITY_EFFECTS); break }
            s, isstr := ev.(json.String)
            if !isstr { ap_fail(&p, "%s: expected an effect name", ew); continue }
            if e := ap_effect(&p, ew, s); e >= 0 { d.self_effects[d.nself] = e; d.nself += 1 }
        }
        if d.neffects == 0 && d.nself == 0 { ap_fail(&p, "%s: does nothing (no effects or self_effects)", w) }
        append(&db.abilities, d)
    }

    // stat blocks
    clear(&seen)
    if bv, has := top["blocks"]; has {
        bo, bok := ap_obj(&p, "blocks", bv)
        if bok {
            // map order is not the file's: sort the names for a stable order
            names := make([dynamic]string, context.temp_allocator)
            for k in bo { append(&names, k) }
            for a in 1 ..< len(names) {
                k := names[a]
                j := a
                for j > 0 && names[j - 1] > k { names[j] = names[j - 1]; j -= 1 }
                names[j] = k
            }
            for name in names {
                w := fmt.tprintf("blocks.%s", name)
                o, ok := ap_obj(&p, w, bo[name])
                if !ok { continue }
                b := Stat_Block_Def{name = ap_own(&p, name)}
                for key, val in o {
                    if key == "abilities" {
                        arr, isarr := val.(json.Array)
                        if !isarr { ap_fail(&p, "%s.abilities: expected a list of ability names", w); continue }
                        for av, k in arr {
                            s, isstr := av.(json.String)
                            if !isstr { ap_fail(&p, "%s.abilities[%d]: expected an ability name", w, k); continue }
                            if k >= CASTER_MAX_ABILITIES { ap_fail(&p, "%s.abilities: at most %d", w, CASTER_MAX_ABILITIES); break }
                            ai := ability_db_ability(&db, s)
                            if ai < 0 {
                                known := make([dynamic]string, context.temp_allocator)
                                for a in db.abilities { append(&known, a.name) }
                                ap_fail(&p, "%s.abilities[%d]: unknown ability %q (known: %s)", w, k, s, ap_names(known[:]))
                                continue
                            }
                            b.abilities[b.nabilities] = ai
                            b.nabilities += 1
                        }
                        continue
                    }
                    si := ap_stat(&p, fmt.tprintf("%s.%s", w, key), key)
                    if si < 0 { continue }
                    #partial switch x in val {
                    case json.Integer: b.base[si] = f32(x); b.has_base[si] = true
                    case json.Float: b.base[si] = f32(x); b.has_base[si] = true
                    case: ap_fail(&p, "%s.%s: expected a number (the stat's base)", w, key)
                    }
                }
                append(&db.blocks, b)
            }
        }
    }
    if len(p.errs) > 0 { ability_db_destroy(&db) }
    return db, p.errs[:]
}

// Reads and parses a file (ability_db_parse); a missing file is an error.
ability_db_load_file :: proc(path: string) -> (db: Ability_Db, errs: []string) {
    data, err := os.read_entire_file(path, context.temp_allocator)
    if err != nil {
        e := make([]string, 1, context.temp_allocator)
        e[0] = fmt.tprintf("%s: cannot read the file", path)
        return {}, e
    }
    db, errs = ability_db_parse(string(data))
    if len(errs) > 0 {
        prefixed := make([]string, len(errs), context.temp_allocator)
        for e, i in errs { prefixed[i] = fmt.tprintf("%s: %s", path, e) }
        errs = prefixed
    }
    return
}

Ability_Reload :: enum u8 {
    Unchanged,   // same numbers
    Reloaded,    // new numbers swapped in; casters keep working
    Invalid,     // the new text has errors: the old data stays (errs)
    Restart,     // names or order changed: the old data stays; restart to use it
}

// Hot reload from new text: swaps the definitions in when every stat,
// effect, ability and block keeps its name and place (tuning numbers,
// texts, icons, costs and effect lists may change).
ability_db_reload :: proc(db: ^Ability_Db, text: string) -> (res: Ability_Reload, errs: []string) {
    nd, e := ability_db_parse(text)
    if len(e) > 0 { return .Invalid, e }
    same := len(nd.stats) == len(db.stats) && len(nd.effects) == len(db.effects) && len(nd.abilities) == len(db.abilities) && len(nd.blocks) == len(db.blocks) && len(nd.tags) == len(db.tags)
    if same {
        for s, i in nd.stats { if s.name != db.stats[i].name { same = false } }
        for s, i in nd.effects { if s.name != db.effects[i].name { same = false } }
        for s, i in nd.abilities { if s.name != db.abilities[i].name { same = false } }
        for s, i in nd.blocks { if s.name != db.blocks[i].name { same = false } }
        for s, i in nd.tags { if s != db.tags[i] { same = false } }
    }
    if !same { ability_db_destroy(&nd); return .Restart, nil }
    w1, w2: Ser_Writer
    defer { ser_writer_destroy(&w1); ser_writer_destroy(&w2) }
    ability_db_digest(&w1, db)
    ability_db_digest(&w2, &nd)
    if string(w1.buf[:]) == string(w2.buf[:]) { ability_db_destroy(&nd); return .Unchanged, nil }
    ability_db_destroy(db)
    db^ = nd
    return .Reloaded, nil
}

// Every definition as bytes (reload comparison, determinism checks).
ability_db_digest :: proc(w: ^Ser_Writer, db: ^Ability_Db) {
    ser_write_f32(w, db.global_cooldown)
    for &s in db.stats {
        ser_write_string(w, s.name); ser_write_f32(w, s.base); ser_write_f32(w, s.min); ser_write_f32(w, s.max)
        ser_write_bool(w, s.resource); ser_write_i32(w, i32(s.regen)); ser_write_bool(w, s.start_full); ser_write_f32(w, s.start)
        for k in 0 ..< s.nderived { ser_write_i32(w, i32(s.derived[k].from)); ser_write_f32(w, s.derived[k].scale) }
    }
    for &e in db.effects {
        ser_write_string(w, e.name); ser_write_string(w, e.title); ser_write_string(w, e.description); ser_write_string(w, e.icon)
        ser_write_u32(w, transmute(u32)e.color); ser_write_u32(w, transmute(u32)e.tags); ser_write_f32(w, e.duration)
        ser_write_i32(w, i32(e.apply_stat)); ser_write_f32(w, e.apply_amount)
        ser_write_f32(w, e.tick_every); ser_write_i32(w, i32(e.tick_stat)); ser_write_f32(w, e.tick_amount)
        for m in e.mods[:e.nmods] { ser_write_i32(w, i32(m.stat)); ser_write_u8(w, u8(m.op)); ser_write_f32(w, m.value) }
        ser_write_u8(w, u8(e.stacking)); ser_write_i32(w, i32(e.max_stacks))
    }
    for &a in db.abilities {
        ser_write_string(w, a.name); ser_write_string(w, a.title); ser_write_string(w, a.description); ser_write_string(w, a.icon)
        for c in a.costs[:a.ncosts] { ser_write_i32(w, i32(c.stat)); ser_write_f32(w, c.amount) }
        ser_write_f32(w, a.cooldown); ser_write_bool(w, a.gcd); ser_write_i32(w, i32(a.charges)); ser_write_f32(w, a.cast_time)
        ser_write_u8(w, u8(a.target)); ser_write_f32(w, a.range); ser_write_f32(w, a.radius)
        for e in a.effects[:a.neffects] { ser_write_i32(w, i32(e)) }
        ser_write_u8(w, 0xff)
        for e in a.self_effects[:a.nself] { ser_write_i32(w, i32(e)) }
    }
    for &b in db.blocks {
        ser_write_string(w, b.name)
        for v, i in b.base { if b.has_base[i] { ser_write_i32(w, i32(i)); ser_write_f32(w, v) } }
        for k in 0 ..< b.nabilities { ser_write_i32(w, i32(b.abilities[k])) }
    }
}
