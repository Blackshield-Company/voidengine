package voidengine

// Assets of the open scene (E-4): import settings that a plugin's manifest
// describes. An importer plugin declares, per asset type, typed settings with a
// default and a range (Ed_Plugin_Setting); an asset stores only the ones that
// were changed (Ed_Asset.settings), so a new default reaches the others.
//
// Protocol ops (editor_proto.odin, docs/EDITOR-PROTOCOL.md "Import settings"):
// asset_settings, asset_set, asset_sources, asset_import, asset_reimport.
//
// An import runs the plugin's importer with the settings and stores a
// fingerprint of the source file and of the settings beside them
// (ED_ASSET_SOURCE, ED_ASSET_SETTINGS), all in one undo step. asset_sources compares the files on disk with those fingerprints; a file
// that is missing or damaged is reported and never imported, so the document
// keeps what the last good import made.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import vp "../plugin_sdk"

ED_ASSET_SOURCE :: "@source" // the setting that holds the fingerprint of the imported file
ED_ASSET_SETTINGS :: "@settings" // and of the settings it was imported with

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
    switch req.op {
    case "asset_sources":
        ed_proto_write_sources(b, p)
        return "", ""
    case "asset_import":
        return ed_proto_asset_import(p, req, dirs, nil, b)
    }
    a := ed_asset(&p.ed, Ed_Id(req.target))
    if a == nil { return "refused", "asset does not exist" }
    if req.op == "asset_reimport" { return ed_proto_asset_import(p, req, dirs, a, b) }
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

// Fingerprint of the settings stored in an asset, without the editor's own.
@(private="file")
ed_asset_settings_print :: proc(a: ^Ed_Asset) -> string {
    own := make(map[string]Ed_Value, context.temp_allocator)
    for k, v in a.settings { if !strings.has_prefix(k, "@") { own[k] = v } }
    b := strings.builder_make(context.temp_allocator)
    ed_proto_write_props(&b, own)
    return fmt.tprintf("%016x", ser_hash(b.buf[:]))
}

// {"assets":[{"id","path","kind","state","settings","problem"}]}: how every
// asset's file and settings compare with what was imported.
@(private="file")
ed_proto_write_sources :: proc(b: ^strings.Builder, p: ^Ed_Proto) {
    strings.write_string(b, `{"assets":[`)
    first := true
    for &a in p.ed.assets {
        if !a.alive { continue }
        s := ed_proto_source(p, a.path)
        imported, tracked := a.settings[ED_ASSET_SOURCE].(string)
        state := !tracked ? "untracked" : "changed"
        message := s.message
        if tracked && len(s.print) > 0 && imported == s.print {
            state, message = "same", "" // also a file our checks do not like: it is the one that was imported
        } else {
            switch s.problem {
            case .None:
            case .Missing: state = "missing"
            case .Broken: state = "broken"
            case .Busy: state = "busy"
            }
        }
        settings := "unknown" // never imported, or before this was kept
        if with, kept := a.settings[ED_ASSET_SETTINGS].(string); kept { settings = with == ed_asset_settings_print(&a) ? "same" : "changed" }
        if !first { strings.write_byte(b, ',') }
        first = false
        fmt.sbprintf(b, `{{"id":%d,"path":%s,"kind":%s,"state":%s,"settings":%s,"problem":%s}}`, a.id, pj_tstr(a.path), pj_tstr(a.kind), pj_tstr(state), pj_tstr(settings), pj_tstr(message))
    }
    strings.write_string(b, "]}")
}

@(private="file")
Ed_Import :: struct {
    id:       Ed_Id, // 0: a new asset
    path:     string,
    kind:     string,
    print:    string, // of the source file
    with:     string, // of the settings
    again:    bool, // it was imported before
    settings: []Ed_Asset_Field,
}

// asset_import (a == nil: the file req.path becomes a new asset) and
// asset_reimport. Everything that can be refused is, before the document changes.
@(private="file")
ed_proto_asset_import :: proc(p: ^Ed_Proto, req: Ed_Proto_Request, dirs: []string, a: ^Ed_Asset, b: ^strings.Builder) -> (code, message: string) {
    if p.plugin_running { return "refused", "a plugin is already running" }
    if p.ed.group_depth > 0 { return "group_open", "end the open group first" }
    im: Ed_Import
    if a != nil {
        im = {id = a.id, path = a.path, kind = a.kind, again = ED_ASSET_SOURCE in a.settings}
    } else {
        if !ed_proto_rel_ok(req.path) { return "bad_path", fmt.tprintf("%q must be relative to the project, without '..'", req.path) }
        im.path = ed_asset_path_clean(req.path)
        im.kind = req.kind
        for &x in p.ed.assets {
            if x.alive && ed_asset_path_clean(x.path) == im.path { return "refused", fmt.tprintf("%s is already asset %d: reimport it", im.path, x.id) }
        }
    }
    type, plugin, problem := ed_proto_asset_type(p, dirs, im.kind, im.path)
    if len(problem) > 0 { return "bad_plugin", problem }
    if type == nil { return "not_found", fmt.tprintf("no plugin in %v takes %s", dirs, im.path) }
    im.kind = type.kind
    none: Ed_Asset
    im.settings = ed_asset_fields(a != nil ? a : &none, type)
    im.with = ed_asset_settings_print(a != nil ? a : &none)
    for f in im.settings { if len(f.problem) > 0 { return "refused", fmt.tprintf("import settings of %s: %s", im.path, f.problem) } }

    src := ed_proto_source(p, im.path, fresh = true)
    switch src.problem {
    case .None:
    case .Missing: return "source_missing", src.message
    case .Broken: return "source_broken", src.message
    case .Busy: return "source_busy", src.message
    }
    im.print = strings.clone(src.print, context.temp_allocator)

    run: vp.Run_Proc // stays nil when the type names no importer: the asset is only recorded
    if len(type.importer) > 0 {
        run, _, code, message = ed_proto_plugin_open(p, plugin, type.importer)
        if run == nil { return }
    }

    around := Ed_Plugin_Around{data = &im}
    around.before = proc(p: ^Ed_Proto, data: rawptr) -> (args, problem: string) {
        im := (^Ed_Import)(data)
        if im.id == 0 {
            id, ok := ed_apply(&p.ed, Ed_Cmd{kind = .Asset_Add, name = im.path, key = im.kind})
            if !ok { return "", p.ed.error }
            im.id = id
        }
        b := strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&b, `{{"path":%s,"asset":%d,"kind":%s,"reimport":%v,"settings":{{`, pj_tstr(im.path), im.id, pj_tstr(im.kind), im.again)
        for f, i in im.settings {
            if i > 0 { strings.write_byte(&b, ',') }
            pj_str(&b, f.field.name)
            strings.write_byte(&b, ':')
            ed_value_write(&b, f.value)
        }
        strings.write_string(&b, "}}")
        return strings.to_string(b), ""
    }
    around.after = proc(p: ^Ed_Proto, data: rawptr) -> (problem: string) {
        im := (^Ed_Import)(data)
        a := ed_asset(&p.ed, im.id)
        if a == nil { return "the importer removed the asset" }
        // what the importer read must be what was checked
        if s := ed_proto_source(p, im.path, fresh = true); s.print != im.print {
            return fmt.tprintf("%s changed while it was imported: import it again", im.path)
        }
        for kept in ([2][2]string{{ED_ASSET_SOURCE, im.print}, {ED_ASSET_SETTINGS, im.with}}) {
            if old, _ := a.settings[kept[0]].(string); old == kept[1] { continue }
            if _, ok := ed_apply(&p.ed, Ed_Cmd{kind = .Asset_Prop, target = im.id, key = kept[0], value = kept[1]}); !ok { return p.ed.error }
        }
        return ""
    }
    label := len(req.label) > 0 ? req.label : fmt.tprintf("%s %s", a != nil ? "Reimport" : "Import", filepath.base(im.path))
    log, made, failure := ed_proto_plugin_step(p, run, type.importer, "", label, around)
    if len(failure) > 0 { return "plugin_failed", fmt.tprintf("%s: %s", im.path, failure) }
    fmt.sbprintf(b, `{{"target":%d,"plugin":%s,"changed":%v,"log":`, im.id, pj_tstr(plugin.manifest.name), made)
    pj_strs(b, log)
    ed_proto_write_tail(b, p)
    return "", ""
}

@(private="file")
ed_asset_path_clean :: proc(path: string) -> string {
    clean, err := filepath.clean(path, context.temp_allocator)
    if err != nil { return path }
    out, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
    return out
}
