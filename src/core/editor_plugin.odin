package voidengine

// Editor plugin manifest: a JSON data file (*.plugin.json) declaring what a
// plugin adds to the editor — commands (routed through the command layer in
// editor_cmd.odin), tools that invoke them, asset types with their importer,
// and dockable panels. The editor loads and validates manifests before any
// plugin code runs, so a broken plugin is reported with a readable list of
// problems instead of failing at use time. Format: docs/EDITOR-ROADMAP.md.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

ED_PLUGIN_FORMAT :: 1

Ed_Plugin_Command :: struct {
    id:       string, // dotted lowercase, e.g. "templar.scatter_props"
    label:    string,
    shortcut: string, // optional, e.g. "Ctrl+Shift+S"
    undoable: bool,   // true: the command only edits through ed_apply
}

Ed_Plugin_Tool :: struct {
    id:      string,
    label:   string,
    command: string, // id of a command in this manifest
    icon:    string, // optional asset path
}

Ed_Plugin_Asset_Type :: struct {
    kind:       string,   // "model", "texture", "terrain", ...
    extensions: []string, // ".glb", ".png" (leading dot, lowercase)
    importer:   string,   // command id that imports one file
    settings:   []Ed_Plugin_Setting, // what the importer can be told per asset (editor_assets.odin)
}

Ed_Plugin_Setting :: struct {
    name:     string,
    type:     string,     // bool | int | float | string | vec3 | choice
    default:  json.Value,
    min, max: Maybe(f64), // int and float: both or neither
    choices:  []string,   // choice
    help:     string,
}

Ed_Plugin_Panel :: struct {
    id:    string,
    title: string,
    dock:  string, // left | right | bottom | center | float
}

Ed_Plugin_Manifest :: struct {
    format:      int,
    name:        string,
    version:     string,
    description: string,
    engine:      string, // minimum engine version, informative
    entry:       string, // shared library or script implementing the commands
    commands:    []Ed_Plugin_Command,
    tools:       []Ed_Plugin_Tool,
    asset_types: []Ed_Plugin_Asset_Type,
    panels:      []Ed_Plugin_Panel,
}

@(private)
ed_valid_id :: proc(id: string) -> bool {
    if len(id) == 0 || id[0] == '.' || id[len(id) - 1] == '.' { return false }
    for c in id {
        if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.') { return false }
    }
    return true
}

// Returns every problem found ("" list = valid). Messages are temp-allocated.
ed_plugin_validate :: proc(m: ^Ed_Plugin_Manifest, allocator := context.temp_allocator) -> []string {
    errs := make([dynamic]string, allocator)
    add :: proc(errs: ^[dynamic]string, allocator: mem.Allocator, format: string, args: ..any) {
        append(errs, fmt.aprintf(format, ..args, allocator = allocator))
    }
    if m.format != ED_PLUGIN_FORMAT { add(&errs, allocator, "format: expected %d, got %d", ED_PLUGIN_FORMAT, m.format) }
    if !ed_valid_id(m.name) { add(&errs, allocator, "name: %q must be lowercase letters, digits, '_' or '.'", m.name) }
    if len(m.version) == 0 { add(&errs, allocator, "version: missing") }
    seen := make(map[string]bool, allocator = allocator)
    commands := make(map[string]bool, allocator = allocator)
    for c, i in m.commands {
        if !ed_valid_id(c.id) { add(&errs, allocator, "commands[%d].id: %q is not a valid id", i, c.id) }
        if seen[c.id] { add(&errs, allocator, "commands[%d].id: duplicate id %q", i, c.id) }
        if len(c.label) == 0 { add(&errs, allocator, "commands[%d] (%s): missing label", i, c.id) }
        seen[c.id] = true
        commands[c.id] = true
    }
    for t, i in m.tools {
        if !ed_valid_id(t.id) { add(&errs, allocator, "tools[%d].id: %q is not a valid id", i, t.id) }
        if seen[t.id] { add(&errs, allocator, "tools[%d].id: duplicate id %q", i, t.id) }
        seen[t.id] = true
        if !commands[t.command] { add(&errs, allocator, "tools[%d] (%s): command %q is not declared in commands", i, t.id, t.command) }
    }
    for a, i in m.asset_types {
        if !ed_valid_id(a.kind) { add(&errs, allocator, "asset_types[%d].kind: %q is not a valid id", i, a.kind) }
        if len(a.extensions) == 0 { add(&errs, allocator, "asset_types[%d] (%s): no extensions", i, a.kind) }
        for x in a.extensions {
            if len(x) < 2 || x[0] != '.' || strings.to_lower(x, context.temp_allocator) != x {
                add(&errs, allocator, "asset_types[%d] (%s): extension %q must be lowercase with a leading dot", i, a.kind, x)
            }
        }
        if len(a.importer) > 0 && !commands[a.importer] { add(&errs, allocator, "asset_types[%d] (%s): importer %q is not declared in commands", i, a.kind, a.importer) }
        for s, j in a.settings {
            _, problems := ed_plugin_setting_field(s)
            for problem in problems { add(&errs, allocator, "asset_types[%d] (%s).settings[%d] (%s): %s", i, a.kind, j, s.name, problem) }
            for other in a.settings[:j] {
                if other.name == s.name { add(&errs, allocator, "asset_types[%d] (%s).settings[%d]: duplicate setting %q", i, a.kind, j, s.name); break }
            }
        }
    }
    for p, i in m.panels {
        if !ed_valid_id(p.id) { add(&errs, allocator, "panels[%d].id: %q is not a valid id", i, p.id) }
        if seen[p.id] { add(&errs, allocator, "panels[%d].id: duplicate id %q", i, p.id) }
        seen[p.id] = true
        switch p.dock {
        case "left", "right", "bottom", "center", "float":
        case: add(&errs, allocator, "panels[%d] (%s): dock %q must be left, right, bottom, center or float", i, p.id, p.dock)
        }
    }
    return errs[:]
}

// Parses manifest text. Strings and slices live in `allocator`.
ed_plugin_parse :: proc(text: string, allocator := context.allocator) -> (m: Ed_Plugin_Manifest, err: string) {
    if e := json_fill(text, &m, json.Specification.JSON5, allocator); e != nil {
        return {}, fmt.tprintf("not a valid manifest: %v", e)
    }
    return m, ""
}

// Loads, parses and validates a manifest file; `problems` lists everything
// wrong with it (empty = ok).
ed_plugin_load :: proc(path: string, allocator := context.allocator) -> (m: Ed_Plugin_Manifest, problems: []string) {
    data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
    if rerr != nil {
        out := make([]string, 1, context.temp_allocator)
        out[0] = fmt.tprintf("%s: cannot read (%v)", path, rerr)
        return {}, out
    }
    err: string
    m, err = ed_plugin_parse(string(data), allocator)
    if len(err) > 0 {
        out := make([]string, 1, context.temp_allocator)
        out[0] = fmt.tprintf("%s: %s", path, err)
        return {}, out
    }
    return m, ed_plugin_validate(&m)
}
