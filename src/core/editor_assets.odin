package voidengine

// Assets of the open scene (E-4): import settings that a plugin's manifest
// describes. An importer plugin declares, per asset type, typed settings with a
// default and a range (Ed_Plugin_Setting); an asset stores only the ones that
// were changed (Ed_Asset.settings), so a new default reaches the others.
//
// Protocol ops (editor_proto.odin, docs/EDITOR-PROTOCOL.md "Import settings"):
// asset_settings, asset_set.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

ED_PLUGIN_DIRS := [?]string{"examples/plugins"} // where manifests are when a request names no "dirs"

// A manifest file found in a plugin folder.
Ed_Plugin_Found :: struct {
    manifest: Ed_Plugin_Manifest,
    dir:      string, // the folder, below the project root's path
    file:     string,
    problems: []string,
}

// The manifests in dirs (below the project), in the order of dirs, then by file name.
ed_proto_manifests :: proc(p: ^Ed_Proto, dirs: []string, allocator := context.temp_allocator) -> (found: []Ed_Plugin_Found, problem: string) {
    out := make([dynamic]Ed_Plugin_Found, allocator)
    for dir in dirs {
        if !ed_proto_rel_ok(dir) { return nil, fmt.tprintf("%s: plugin dirs must be relative to the project, without '..'", dir) }
        full := fmt.aprintf("%s/%s", p.root, dir, allocator = allocator)
        entries, _ := os.read_all_directory_by_path(full, context.temp_allocator)
        names := make([dynamic]string, context.temp_allocator)
        for fi in entries { if strings.has_suffix(fi.name, ".plugin.json") { append(&names, fi.name) } }
        slice.sort(names[:])
        for name in names {
            m, problems := ed_plugin_load(fmt.tprintf("%s/%s", full, name), allocator)
            append(&out, Ed_Plugin_Found{m, full, strings.clone(name, allocator), problems})
        }
    }
    return out[:], ""
}

// The asset type that takes this file, and its plugin: the first with the kind
// ("" = any) and the extension. nil when there is none; a problem when that
// plugin's manifest is not valid.
ed_proto_asset_type :: proc(p: ^Ed_Proto, dirs: []string, kind, path: string) -> (type: ^Ed_Plugin_Asset_Type, plugin: ^Ed_Plugin_Found, problem: string) {
    found, err := ed_proto_manifests(p, dirs)
    if len(err) > 0 { return nil, nil, err }
    ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
    for &f in found {
        for &a in f.manifest.asset_types {
            if len(kind) > 0 && a.kind != kind || !slice.contains(a.extensions, ext) { continue }
            if len(f.problems) > 0 { return nil, nil, fmt.tprintf("%s: %s", f.file, strings.join(f.problems, "; ", context.temp_allocator)) }
            return &a, &f, ""
        }
    }
    return nil, nil, ""
}

// A manifest setting as a typed field; every problem of it is listed (temp).
ed_plugin_setting_field :: proc(s: Ed_Plugin_Setting) -> (f: Ed_Field, problems: []string) {
    out := make([dynamic]string, context.temp_allocator)
    f = Ed_Field{name = s.name, choices = s.choices, help = s.help}
    if !ed_valid_id(s.name) { append(&out, fmt.tprintf("name: %q is not a valid id", s.name)) }
    known := false
    for name, k in ED_FIELD_KIND_NAMES { if name == s.type { f.kind, known = k, true } }
    if !known {
        append(&out, fmt.tprintf("type %q must be bool, int, float, string, vec3 or choice", s.type))
        return f, out[:]
    }
    lo, has_lo := s.min.?
    hi, has_hi := s.max.?
    if has_lo || has_hi {
        if f.kind != .Int && f.kind != .Float {
            append(&out, "only int and float have a range")
        } else if !has_lo || !has_hi {
            append(&out, "give both min and max")
        } else if !(lo < hi) {
            append(&out, "min must be below max")
        } else {
            f.lo, f.hi = lo, hi
        }
    }
    if f.kind == .Choice && len(s.choices) == 0 { append(&out, "a choice needs choices") }
    v, problem := ed_field_check(&f, ed_value_from_json(s.default))
    if len(problem) > 0 { append(&out, fmt.tprintf("default: %s", problem)) }
    switch d in v {
    case bool: f.b = d
    case i64: f.i = d
    case f64: f.f = d
    case string: f.s = d
    case [3]f32: f.v = d
    }
    return f, out[:]
}

// The settings an importer takes for an asset: every field with the value that
// counts (the stored one, else the default).
Ed_Asset_Field :: struct {
    field:   Ed_Field,
    value:   Ed_Value,
    set:     bool,   // stored in the asset
    problem: string, // the stored value does not fit the field (any more)
}

ed_asset_fields :: proc(a: ^Ed_Asset, type: ^Ed_Plugin_Asset_Type) -> []Ed_Asset_Field {
    if type == nil { return nil }
    out := make([]Ed_Asset_Field, len(type.settings), context.temp_allocator)
    for s, i in type.settings {
        o := &out[i]
        o.field, _ = ed_plugin_setting_field(s)
        o.value = ed_field_default(&o.field)
        if stored, ok := a.settings[s.name]; ok {
            o.value, o.set = stored, true
            v, problem := ed_field_check(&o.field, stored)
            if len(problem) > 0 { o.problem = problem } else { o.value = v }
        }
    }
    return out
}

ed_proto_asset_op :: proc(p: ^Ed_Proto, req: Ed_Proto_Request, obj: json.Object, b: ^strings.Builder) -> (code, message: string) {
    dirs := len(req.dirs) > 0 ? req.dirs : ED_PLUGIN_DIRS[:]
    a := ed_asset(&p.ed, Ed_Id(req.target))
    if a == nil { return "refused", "asset does not exist" }
    type, plugin, problem := ed_proto_asset_type(p, dirs, a.kind, a.path)
    if len(problem) > 0 { return "bad_plugin", problem }
    fields := ed_asset_fields(a, type)
    switch req.op {
    case "asset_settings":
        fmt.sbprintf(b, `{{"target":%d,"path":%s,"kind":%s,"plugin":%s,"importer":%s,"fields":[`, req.target, pj_tstr(a.path), pj_tstr(a.kind),
            pj_tstr(plugin != nil ? plugin.manifest.name : ""), pj_tstr(type != nil ? type.importer : ""))
        for &f, i in fields {
            if i > 0 { strings.write_byte(b, ',') }
            strings.write_byte(b, '{')
            ed_field_write(b, &f.field)
            strings.write_string(b, `,"value":`)
            ed_value_write(b, f.value)
            fmt.sbprintf(b, `,"set":%v,"problem":%s}}`, f.set, pj_tstr(f.problem))
        }
        strings.write_string(b, `],"unknown":`)
        unknown := make([dynamic]string, context.temp_allocator)
        stored: for k in a.settings {
            if strings.has_prefix(k, "@") { continue }
            for f in fields { if f.field.name == k { continue stored } }
            append(&unknown, k)
        }
        slice.sort(unknown[:])
        pj_strs(b, unknown[:])
        strings.write_byte(b, '}')
    case "asset_set":
        jv, has := obj["value"]
        if !has { return "bad_request", "asset_set needs a \"value\" (null for the default)" }
        value: Ed_Value
        f: ^Ed_Asset_Field
        for &x in fields { if x.field.name == req.field { f = &x } }
        if f == nil { return "refused", fmt.tprintf("%s has no import setting %q", a.path, req.field) }
        if _, null := jv.(json.Null); !null {
            v, bad := ed_field_check(&f.field, ed_value_from_json(jv))
            if len(bad) > 0 { return "refused", bad }
            value = v
        }
        if stored, set := a.settings[req.field]; set != (value != nil) || set && stored != value {
            cursor_before, depth_before := p.ed.cursor, len(p.ed.history)
            label := len(req.label) > 0 ? req.label : fmt.tprintf("Set %s of %s", req.field, filepath.base(a.path))
            cmd := Ed_Cmd{kind = .Asset_Prop, target = a.id, key = req.field, value = value, merge_key = req.merge_key}
            if _, ok := ed_apply(&p.ed, cmd, label); !ok { return "refused", p.ed.error }
            ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        }
        fmt.sbprintf(b, `{{"target":%d`, req.target)
        ed_proto_write_tail(b, p)
    }
    return "", ""
}
