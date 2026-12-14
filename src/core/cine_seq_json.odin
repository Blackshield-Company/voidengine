package voidengine

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ============================================================================
// cine_seq_json: *.vseq.json files for the cinematic sequencer
// (cine_seq.odin). One object:
//
//   {"format": "vseq", "version": 1, "name": "intro", "duration": 12,
//    "loop": false, "letterbox": 0.1, "skippable": true,
//    "camera": [{"time": 0, "eye": [x,y,z], "target": [x,y,z], "fov": 50,
//                "roll": 0, "ease": "smoothstep"}, ...],
//    "transforms": [{"target": "banner", "keys": [{"time": 0,
//                "position": [..], "rotation": [x,y,z,w], "scale": [..],
//                "ease": "linear"}]}],
//    "events": [{"time": 1, "kind": "title", "name": "show", "args": "...",
//                "must_fire": false}],
//    "cues": [{"time": 0.5, "cue": "horn", "volume": 0.8, "position": [..]}],
//    "fade": [{"time": 0, "amount": 1, "color": [0,0,0], "ease": "linear"}]}
//
// Optional fields keep their defaults (fov 0 = carry, roll 0, ease linear,
// rotation identity, scale 1, volume 1, no position, colour black). Every
// error names the place: "camera[2].time: keys out of order (3 after 4)",
// "events[0]: unknown field \"tme\"", "fade[1].ease: unknown easing \"fast\"
// (linear, smoothstep, ...)". The writer is deterministic (fixed field order,
// shortest round-tripping numbers), so save -> load -> save is identical.
// ============================================================================

R3D_SEQ_EXT :: ".vseq.json"

@(private = "file")
Seq_Parse :: struct {
    err: string,
}

@(private = "file")
sp_fail :: proc(p: ^Seq_Parse, format: string, args: ..any) {
    if len(p.err) == 0 { p.err = fmt.tprintf(format, ..args) }
}

@(private = "file")
sp_known :: proc(p: ^Seq_Parse, where_: string, obj: json.Object, fields: []string) {
    for k in obj {
        found := false
        for f in fields { if f == k { found = true; break } }
        if !found {
            sp_fail(p, "%s: unknown field %q (known: %s)", where_, k, strings.join(fields, ", ", context.temp_allocator))
            return
        }
    }
}

@(private = "file")
sp_num :: proc(p: ^Seq_Parse, where_: string, obj: json.Object, key: string, def: f32, required := false) -> f32 {
    v, has := obj[key]
    if !has {
        if required { sp_fail(p, "%s: missing %q", where_, key) }
        return def
    }
    #partial switch x in v {
    case json.Integer: return f32(x)
    case json.Float: return f32(x)
    }
    sp_fail(p, "%s.%s: expected a number", where_, key)
    return def
}

@(private = "file")
sp_bool :: proc(p: ^Seq_Parse, where_: string, obj: json.Object, key: string, def: bool) -> bool {
    v, has := obj[key]
    if !has { return def }
    if b, ok := v.(json.Boolean); ok { return b }
    sp_fail(p, "%s.%s: expected true or false", where_, key)
    return def
}

@(private = "file")
sp_str :: proc(p: ^Seq_Parse, where_: string, obj: json.Object, key: string, required := false) -> string {
    v, has := obj[key]
    if !has {
        if required { sp_fail(p, "%s: missing %q", where_, key) }
        return ""
    }
    if s, ok := v.(json.String); ok { return s }
    sp_fail(p, "%s.%s: expected a string", where_, key)
    return ""
}

@(private = "file")
sp_vec :: proc(p: ^Seq_Parse, where_: string, obj: json.Object, key: string, $N: int, def: [N]f32, required := false) -> (out: [N]f32, has: bool) {
    v, present := obj[key]
    if !present {
        if required { sp_fail(p, "%s: missing %q", where_, key) }
        return def, false
    }
    arr, ok := v.(json.Array)
    if !ok || len(arr) != N { sp_fail(p, "%s.%s: expected %d numbers", where_, key, N); return def, false }
    for e, i in arr {
        #partial switch x in e {
        case json.Integer: out[i] = f32(x)
        case json.Float: out[i] = f32(x)
        case: sp_fail(p, "%s.%s[%d]: expected a number", where_, key, i); return def, false
        }
    }
    return out, true
}

@(private = "file")
sp_ease :: proc(p: ^Seq_Parse, where_: string, obj: json.Object) -> R3D_Ease {
    name := sp_str(p, where_, obj, "ease")
    if len(name) == 0 { return .Linear }
    e, ok := r3d_ease_from_name(name)
    if !ok {
        names := make([dynamic]string, context.temp_allocator)
        for n in R3D_EASE_NAMES { append(&names, n) }
        sp_fail(p, "%s.ease: unknown easing %q (%s)", where_, name, strings.join(names[:], ", ", context.temp_allocator))
    }
    return e
}

@(private = "file")
sp_list :: proc(p: ^Seq_Parse, root: json.Object, key: string) -> json.Array {
    v, has := root[key]
    if !has { return nil }
    arr, ok := v.(json.Array)
    if !ok { sp_fail(p, "%s: expected a list", key) }
    return arr
}

@(private = "file")
sp_obj :: proc(p: ^Seq_Parse, where_: string, v: json.Value) -> (json.Object, bool) {
    o, ok := v.(json.Object)
    if !ok { sp_fail(p, "%s: expected an object", where_) }
    return o, ok
}

// Parse and validate *.vseq.json text into seq (owned; r3d_seq_destroy).
// On error seq is left empty and err says what and where (temp allocator).
r3d_seq_parse :: proc(text: string, seq: ^R3D_Sequence) -> (err: string) {
    seq^ = {}
    ta := context.allocator // owns the sequence; the JSON tree and messages are temp
    v, jerr := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    if jerr != nil { return fmt.tprintf("not valid JSON (%v)", jerr) }
    root, ok := v.(json.Object)
    if !ok { return "the file must hold one JSON object" }
    p: Seq_Parse
    sp_known(&p, "sequence", root, {"format", "version", "name", "duration", "loop", "letterbox", "skippable", "camera", "transforms", "events", "cues", "fade",
        "blend_in", "blend_out", "rails", "lines", "anims", "moves"})
    if f, has := root["format"]; has {
        if s, sok := f.(json.String); !sok || s != "vseq" { sp_fail(&p, "format must be \"vseq\"") }
    }
    ver := sp_num(&p, "sequence", root, "version", 0, required = true)
    if len(p.err) == 0 && ver != R3D_SEQ_VERSION { sp_fail(&p, "version %v is not supported (this engine reads version %d)", ver, R3D_SEQ_VERSION) }
    out: R3D_Sequence
    name := sp_str(&p, "sequence", root, "name")
    out.duration = sp_num(&p, "sequence", root, "duration", 0, required = true)
    out.loop = sp_bool(&p, "sequence", root, "loop", false)
    out.letterbox = sp_num(&p, "sequence", root, "letterbox", 0)
    out.skippable = sp_bool(&p, "sequence", root, "skippable", true)
    out.camera = make([dynamic]R3D_Seq_Cam_Key, ta)
    out.transforms = make([dynamic]R3D_Seq_Xform_Track, ta)
    out.events = make([dynamic]R3D_Seq_Event, ta)
    out.cues = make([dynamic]R3D_Seq_Cue, ta)
    out.fade = make([dynamic]R3D_Seq_Fade_Key, ta)
    for item, i in sp_list(&p, root, "camera") {
        w := fmt.tprintf("camera[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "eye", "target", "fov", "roll", "ease"})
        k := R3D_Seq_Cam_Key{time = sp_num(&p, w, o, "time", 0, required = true)}
        k.eye, _ = sp_vec(&p, w, o, "eye", 3, [3]f32{}, required = true)
        k.target, _ = sp_vec(&p, w, o, "target", 3, [3]f32{}, required = true)
        k.fov = sp_num(&p, w, o, "fov", 0)
        k.roll = sp_num(&p, w, o, "roll", 0)
        k.ease = sp_ease(&p, w, o)
        append(&out.camera, k)
    }
    for item, i in sp_list(&p, root, "transforms") {
        w := fmt.tprintf("transforms[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"target", "keys"})
        tr := R3D_Seq_Xform_Track{target = strings.clone(sp_str(&p, w, o, "target", required = true), ta), keys = make([dynamic]R3D_Seq_Xform_Key, ta)}
        keys, _ := o["keys"].(json.Array)
        if _, has := o["keys"]; has && keys == nil { sp_fail(&p, "%s.keys: expected a list", w) }
        for kv, j in keys {
            kw := fmt.tprintf("%s.keys[%d]", w, j)
            ko := sp_obj(&p, kw, kv) or_continue
            sp_known(&p, kw, ko, {"time", "position", "rotation", "scale", "ease"})
            k := R3D_Seq_Xform_Key{time = sp_num(&p, kw, ko, "time", 0, required = true)}
            k.position, _ = sp_vec(&p, kw, ko, "position", 3, [3]f32{})
            q, _ := sp_vec(&p, kw, ko, "rotation", 4, [4]f32{0, 0, 0, 1})
            k.rotation = R3D_Quat(q)
            k.scale, _ = sp_vec(&p, kw, ko, "scale", 3, [3]f32{1, 1, 1})
            k.ease = sp_ease(&p, kw, ko)
            append(&tr.keys, k)
        }
        append(&out.transforms, tr)
    }
    for item, i in sp_list(&p, root, "events") {
        w := fmt.tprintf("events[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "kind", "name", "args", "must_fire"})
        e := R3D_Seq_Event{time = sp_num(&p, w, o, "time", 0, required = true), must_fire = sp_bool(&p, w, o, "must_fire", false)}
        e.kind = strings.clone(sp_str(&p, w, o, "kind", required = true), ta)
        e.name = strings.clone(sp_str(&p, w, o, "name"), ta)
        e.args = strings.clone(sp_str(&p, w, o, "args"), ta)
        append(&out.events, e)
    }
    for item, i in sp_list(&p, root, "cues") {
        w := fmt.tprintf("cues[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "cue", "volume", "position"})
        c := R3D_Seq_Cue{time = sp_num(&p, w, o, "time", 0, required = true), volume = sp_num(&p, w, o, "volume", 1)}
        c.cue = strings.clone(sp_str(&p, w, o, "cue", required = true), ta)
        c.position, c.has_pos = sp_vec(&p, w, o, "position", 3, [3]f32{})
        append(&out.cues, c)
    }
    for item, i in sp_list(&p, root, "fade") {
        w := fmt.tprintf("fade[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "amount", "color", "ease"})
        k := R3D_Seq_Fade_Key{time = sp_num(&p, w, o, "time", 0, required = true), amount = sp_num(&p, w, o, "amount", 0, required = true)}
        k.color, _ = sp_vec(&p, w, o, "color", 3, [3]f32{})
        k.ease = sp_ease(&p, w, o)
        append(&out.fade, k)
    }
    out.blend_in = sp_num(&p, "sequence", root, "blend_in", 0)
    out.blend_out = sp_num(&p, "sequence", root, "blend_out", 0)
    out.rails = make([dynamic]R3D_Seq_Rail, ta)
    out.lines = make([dynamic]R3D_Seq_Line, ta)
    out.anims = make([dynamic]R3D_Seq_Anim, ta)
    out.moves = make([dynamic]R3D_Seq_Move, ta)
    for item, i in sp_list(&p, root, "rails") {
        w := fmt.tprintf("rails[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "end", "points", "look_at", "look_track", "look_offset", "fov", "ease"})
        r := R3D_Seq_Rail{time = sp_num(&p, w, o, "time", 0, required = true), end = sp_num(&p, w, o, "end", 0, required = true)}
        r.look_at, _ = sp_vec(&p, w, o, "look_at", 3, [3]f32{})
        r.look_offset, _ = sp_vec(&p, w, o, "look_offset", 3, [3]f32{})
        r.look_track = strings.clone(sp_str(&p, w, o, "look_track"), ta)
        r.fov = sp_num(&p, w, o, "fov", 0)
        r.ease = sp_ease(&p, w, o)
        r.points = make([dynamic][3]f32, ta)
        pts, isarr := o["points"].(json.Array)
        if !isarr { sp_fail(&p, "%s.points: expected a list of [x, y, z]", w) }
        for pv, j in pts {
            a, isa := pv.(json.Array)
            q: [3]f32
            good := isa && len(a) == 3
            if good {
                for x, c in a {
                    #partial switch n in x {
                    case json.Integer: q[c] = f32(n)
                    case json.Float: q[c] = f32(n)
                    case: good = false
                    }
                }
            }
            if !good { sp_fail(&p, "%s.points[%d]: expected 3 numbers", w, j); continue }
            append(&r.points, q)
        }
        append(&out.rails, r)
    }
    for item, i in sp_list(&p, root, "lines") {
        w := fmt.tprintf("lines[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "duration", "speaker", "text", "voice", "face"})
        l := R3D_Seq_Line{time = sp_num(&p, w, o, "time", 0, required = true), duration = sp_num(&p, w, o, "duration", 0, required = true)}
        l.text = strings.clone(sp_str(&p, w, o, "text", required = true), ta)
        l.speaker = strings.clone(sp_str(&p, w, o, "speaker"), ta)
        l.voice = strings.clone(sp_str(&p, w, o, "voice"), ta)
        l.face = strings.clone(sp_str(&p, w, o, "face"), ta)
        append(&out.lines, l)
    }
    for item, i in sp_list(&p, root, "anims") {
        w := fmt.tprintf("anims[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "target", "clip", "loop", "speed", "blend"})
        a := R3D_Seq_Anim{time = sp_num(&p, w, o, "time", 0, required = true), loop = sp_bool(&p, w, o, "loop", true), speed = sp_num(&p, w, o, "speed", 1), blend = sp_num(&p, w, o, "blend", 0.25)}
        a.target = strings.clone(sp_str(&p, w, o, "target", required = true), ta)
        a.clip = strings.clone(sp_str(&p, w, o, "clip", required = true), ta)
        append(&out.anims, a)
    }
    for item, i in sp_list(&p, root, "moves") {
        w := fmt.tprintf("moves[%d]", i)
        o := sp_obj(&p, w, item) or_continue
        sp_known(&p, w, o, {"time", "duration", "target", "from", "to", "face", "ease"})
        m := R3D_Seq_Move{time = sp_num(&p, w, o, "time", 0, required = true), duration = sp_num(&p, w, o, "duration", 0, required = true), face = sp_num(&p, w, o, "face", 0)}
        m.target = strings.clone(sp_str(&p, w, o, "target", required = true), ta)
        m.from, m.has_from = sp_vec(&p, w, o, "from", 3, [3]f32{})
        m.to, _ = sp_vec(&p, w, o, "to", 3, [3]f32{}, required = true)
        m.ease = sp_ease(&p, w, o)
        append(&out.moves, m)
    }
    out.name = strings.clone(name, ta)
    if len(p.err) == 0 { p.err = r3d_seq_validate(&out) }
    if len(p.err) > 0 {
        r3d_seq_destroy(&out)
        return p.err
    }
    seq^ = out
    return ""
}

// The rules a sequence must keep, whether loaded or built in code: a
// positive duration, keys inside it, interpolated keys strictly in time
// order, events and cues in order (ties allowed), amounts and volumes in
// range, at most R3D_SEQ_MAX_XFORMS transform tracks. "" when it is fine;
// the message is in the temp allocator.
r3d_seq_validate :: proc(seq: ^R3D_Sequence) -> string {
    d := seq.duration
    if !(d > 0) { return fmt.tprintf("duration must be above 0 (got %v)", d) }
    if !(seq.letterbox >= 0 && seq.letterbox <= 0.5) { return fmt.tprintf("letterbox must be 0..0.5 of the screen (got %v)", seq.letterbox) }
    if m := seq_tracks_validate(seq); len(m) > 0 { return m }
    if len(seq.transforms) > R3D_SEQ_MAX_XFORMS { return fmt.tprintf("transforms: at most %d tracks (got %d)", R3D_SEQ_MAX_XFORMS, len(seq.transforms)) }
    check_time :: proc(where_: string, i: int, t, prev, d: f32, strict: bool) -> string {
        if !(t >= 0 && t <= d) { return fmt.tprintf("%s[%d].time: %v is outside the sequence (0..%v)", where_, i, t, d) }
        if i > 0 && (strict ? t <= prev : t < prev) { return fmt.tprintf("%s[%d].time: keys out of order (%v after %v)", where_, i, t, prev) }
        return ""
    }
    for k, i in seq.camera {
        if m := check_time("camera", i, k.time, i > 0 ? seq.camera[i - 1].time : 0, d, true); len(m) > 0 { return m }
        if k.fov < 0 || k.fov >= 180 { return fmt.tprintf("camera[%d].fov: %v degrees is not a field of view (0 = carry, else 1..179)", i, k.fov) }
    }
    for &tr, ti in seq.transforms {
        if len(tr.target) == 0 { return fmt.tprintf("transforms[%d].target: empty", ti) }
        where_ := fmt.tprintf("transforms[%d].keys", ti)
        for k, i in tr.keys {
            if m := check_time(where_, i, k.time, i > 0 ? tr.keys[i - 1].time : 0, d, true); len(m) > 0 { return m }
        }
    }
    for e, i in seq.events {
        if m := check_time("events", i, e.time, i > 0 ? seq.events[i - 1].time : 0, d, false); len(m) > 0 { return m }
        if len(e.kind) == 0 { return fmt.tprintf("events[%d].kind: empty", i) }
    }
    for c, i in seq.cues {
        if m := check_time("cues", i, c.time, i > 0 ? seq.cues[i - 1].time : 0, d, false); len(m) > 0 { return m }
        if len(c.cue) == 0 { return fmt.tprintf("cues[%d].cue: empty", i) }
        if !(c.volume >= 0 && c.volume <= 4) { return fmt.tprintf("cues[%d].volume: %v is outside 0..4", i, c.volume) }
    }
    for k, i in seq.fade {
        if m := check_time("fade", i, k.time, i > 0 ? seq.fade[i - 1].time : 0, d, true); len(m) > 0 { return m }
        if !(k.amount >= 0 && k.amount <= 1) { return fmt.tprintf("fade[%d].amount: %v is outside 0..1", i, k.amount) }
    }
    return ""
}

@(private = "file")
sw_vec :: proc(b: ^strings.Builder, v: []f32) {
    strings.write_byte(b, '[')
    for x, i in v {
        if i > 0 { strings.write_string(b, ", ") }
        fmt.sbprintf(b, "%v", x)
    }
    strings.write_byte(b, ']')
}

@(private = "file")
sw_str :: proc(b: ^strings.Builder, s: string) {
    data, _ := json.marshal(s, {}, context.temp_allocator)
    strings.write_string(b, string(data))
}

// The *.vseq.json text of seq (allocator). Defaults are written out too, so
// the file shows every knob.
r3d_seq_to_json :: proc(seq: ^R3D_Sequence, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    w := &b
    fmt.sbprintf(w, "{{\n  \"format\": \"vseq\",\n  \"version\": %d,\n  \"name\": ", R3D_SEQ_VERSION)
    sw_str(w, seq.name)
    fmt.sbprintf(w, ",\n  \"duration\": %v,\n  \"loop\": %v,\n  \"letterbox\": %v,\n  \"skippable\": %v,\n  \"camera\": [", seq.duration, seq.loop, seq.letterbox, seq.skippable)
    for k, i in seq.camera {
        fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"eye\": ", i > 0 ? "," : "", k.time)
        e, t := k.eye, k.target
        sw_vec(w, e[:]); strings.write_string(w, ", \"target\": "); sw_vec(w, t[:])
        fmt.sbprintf(w, ", \"fov\": %v, \"roll\": %v, \"ease\": %q}}", k.fov, k.roll, R3D_EASE_NAMES[k.ease])
    }
    strings.write_string(w, len(seq.camera) > 0 ? "\n  ],\n  \"transforms\": [" : "],\n  \"transforms\": [")
    for &tr, i in seq.transforms {
        fmt.sbprintf(w, "%s\n    {{\"target\": ", i > 0 ? "," : "")
        sw_str(w, tr.target)
        strings.write_string(w, ", \"keys\": [")
        for k, j in tr.keys {
            fmt.sbprintf(w, "%s\n      {{\"time\": %v, \"position\": ", j > 0 ? "," : "", k.time)
            p, r, s := k.position, k.rotation, k.scale
            sw_vec(w, p[:]); strings.write_string(w, ", \"rotation\": "); sw_vec(w, r[:])
            strings.write_string(w, ", \"scale\": "); sw_vec(w, s[:])
            fmt.sbprintf(w, ", \"ease\": %q}}", R3D_EASE_NAMES[k.ease])
        }
        strings.write_string(w, len(tr.keys) > 0 ? "\n    ]}" : "]}")
    }
    strings.write_string(w, len(seq.transforms) > 0 ? "\n  ],\n  \"events\": [" : "],\n  \"events\": [")
    for e, i in seq.events {
        fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"kind\": ", i > 0 ? "," : "", e.time)
        sw_str(w, e.kind); strings.write_string(w, ", \"name\": "); sw_str(w, e.name)
        strings.write_string(w, ", \"args\": "); sw_str(w, e.args)
        fmt.sbprintf(w, ", \"must_fire\": %v}}", e.must_fire)
    }
    strings.write_string(w, len(seq.events) > 0 ? "\n  ],\n  \"cues\": [" : "],\n  \"cues\": [")
    for c, i in seq.cues {
        fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"cue\": ", i > 0 ? "," : "", c.time)
        sw_str(w, c.cue)
        fmt.sbprintf(w, ", \"volume\": %v", c.volume)
        if c.has_pos { strings.write_string(w, ", \"position\": "); p := c.position; sw_vec(w, p[:]) }
        strings.write_string(w, "}")
    }
    strings.write_string(w, len(seq.cues) > 0 ? "\n  ],\n  \"fade\": [" : "],\n  \"fade\": [")
    for k, i in seq.fade {
        fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"amount\": %v, \"color\": ", i > 0 ? "," : "", k.time, k.amount)
        c := k.color
        sw_vec(w, c[:])
        fmt.sbprintf(w, ", \"ease\": %q}}", R3D_EASE_NAMES[k.ease])
    }
    strings.write_string(w, len(seq.fade) > 0 ? "\n  ]" : "]")
    // genre Phase 3 tracks: written only when used, so older files save as before
    if seq.blend_in > 0 || seq.blend_out > 0 { fmt.sbprintf(w, ",\n  \"blend_in\": %v,\n  \"blend_out\": %v", seq.blend_in, seq.blend_out) }
    if len(seq.rails) > 0 {
        strings.write_string(w, ",\n  \"rails\": [")
        for &r, i in seq.rails {
            fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"end\": %v, \"points\": [", i > 0 ? "," : "", r.time, r.end)
            for pt, j in r.points { if j > 0 { strings.write_string(w, ", ") }; q := pt; sw_vec(w, q[:]) }
            strings.write_string(w, "], \"look_at\": "); la := r.look_at; sw_vec(w, la[:])
            strings.write_string(w, ", \"look_track\": "); sw_str(w, r.look_track)
            strings.write_string(w, ", \"look_offset\": "); lo := r.look_offset; sw_vec(w, lo[:])
            fmt.sbprintf(w, ", \"fov\": %v, \"ease\": %q}}", r.fov, R3D_EASE_NAMES[r.ease])
        }
        strings.write_string(w, "\n  ]")
    }
    if len(seq.lines) > 0 {
        strings.write_string(w, ",\n  \"lines\": [")
        for l, i in seq.lines {
            fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"duration\": %v, \"speaker\": ", i > 0 ? "," : "", l.time, l.duration)
            sw_str(w, l.speaker); strings.write_string(w, ", \"text\": "); sw_str(w, l.text)
            strings.write_string(w, ", \"voice\": "); sw_str(w, l.voice)
            strings.write_string(w, ", \"face\": "); sw_str(w, l.face)
            strings.write_string(w, "}")
        }
        strings.write_string(w, "\n  ]")
    }
    if len(seq.anims) > 0 {
        strings.write_string(w, ",\n  \"anims\": [")
        for a, i in seq.anims {
            fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"target\": ", i > 0 ? "," : "", a.time)
            sw_str(w, a.target); strings.write_string(w, ", \"clip\": "); sw_str(w, a.clip)
            fmt.sbprintf(w, ", \"loop\": %v, \"speed\": %v, \"blend\": %v}}", a.loop, a.speed, a.blend)
        }
        strings.write_string(w, "\n  ]")
    }
    if len(seq.moves) > 0 {
        strings.write_string(w, ",\n  \"moves\": [")
        for m, i in seq.moves {
            fmt.sbprintf(w, "%s\n    {{\"time\": %v, \"duration\": %v, \"target\": ", i > 0 ? "," : "", m.time, m.duration)
            sw_str(w, m.target)
            if m.has_from { strings.write_string(w, ", \"from\": "); f := m.from; sw_vec(w, f[:]) }
            strings.write_string(w, ", \"to\": "); tt := m.to; sw_vec(w, tt[:])
            fmt.sbprintf(w, ", \"face\": %v, \"ease\": %q}}", m.face, R3D_EASE_NAMES[m.ease])
        }
        strings.write_string(w, "\n  ]")
    }
    strings.write_string(w, "\n}\n")
    return strings.to_string(b)
}

// Load a *.vseq.json file (owned; r3d_seq_destroy). err names the file.
r3d_seq_load :: proc(path: string, seq: ^R3D_Sequence) -> (err: string) {
    data, rerr := os.read_entire_file(path, context.temp_allocator)
    if rerr != nil { return fmt.tprintf("%s: cannot read (%v)", path, rerr) }
    if e := r3d_seq_parse(string(data), seq); len(e) > 0 { return fmt.tprintf("%s: %s", path, e) }
    return ""
}

// Validate and write seq to path (atomically: a .tmp file renamed over it).
r3d_seq_save :: proc(path: string, seq: ^R3D_Sequence) -> (err: string) {
    if e := r3d_seq_validate(seq); len(e) > 0 { return fmt.tprintf("%s: %s", path, e) }
    text := r3d_seq_to_json(seq, context.temp_allocator)
    tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
    if os.write_entire_file(tmp, transmute([]u8)text) != nil { os.remove(tmp); return fmt.tprintf("%s: cannot write", path) }
    os.remove(path)
    if os.rename(tmp, path) != nil { os.remove(tmp); return fmt.tprintf("%s: cannot replace", path) }
    return ""
}
