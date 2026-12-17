package voidengine

// ============================================================================
// mod: runtime mods for games (separate from the editor plugins of
// editor_plugin.odin: those extend the editor, these change a running game).
//
// A mod is a folder, or a .vpak archive (asset_pack.odin, tools/vpak), with a
// mod.json manifest at its root:
//
//   { "format": 1, "id": "harder_waves", "name": "Harder waves", "version": "1.2.0",
//     "description": "...", "depends": ["base_rules>=1.0"], "after": ["x"], "before": ["y"],
//     "priority": 0,
//     "data":    { "rules.json": "data/rules.json" },   // game data name -> file in the mod
//     "scripts": [ "scripts/waves.vsc" ] }
//
//   - Discovery: mod_set_scan(dir) reads every sub-folder with a mod.json and
//     every *.vpak holding one. A bad manifest marks that mod broken, with
//     the reasons, and the rest load.
//   - Enable / disable: the player's switches (mod_enable), kept with
//     mod_config_write / _read (a small JSON file in the game's data folder).
//   - Load order: dependencies (with a minimum version) and after / before
//     load first, then priority (low first), then id. Missing or switched off
//     dependencies, duplicates and cycles turn the mods involved off and are
//     reported (Mod_Set.report).
//   - Data: mod_data(set, "rules.json", base) applies each active mod's file
//     for that name over the game's JSON as a merge patch (objects merge key
//     by key, null deletes, anything else replaces), in load order. Two mods
//     that set the same key to different values are a conflict: the later one
//     wins and Mod_Set.conflicts names both.
//   - Scripts: Mod_Runtime compiles every active mod's scripts (script.odin)
//     with the mod API (say, log, emit, timer, every, cancel, time) and the
//     game's own functions (mod_runtime_api_add), runs them each tick under
//     their budgets, delivers events and timers, and keeps the game variables
//     ($name in scripts). A script that fails to compile breaks only its mod;
//     one that faults at run time is stopped and reported; the game goes on.
//   - Reload: mod_runtime_poll_reload checks the mods' file times (the way the
//     engine's code hot reload watches its library) and reloads the mods when
//     one changed, keeping the game variables; the game re-reads its data.
// ============================================================================

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

MOD_FORMAT   :: 1
MOD_MANIFEST :: "mod.json"

Mod_Manifest :: struct {
    format:      int,
    id:          string,
    name:        string,
    version:     string,
    description: string,
    engine:      string,
    depends:     []string, // "id" or "id>=1.2"
    after:       []string, // load after these when they are active
    before:      []string, // load before these when they are active
    priority:    int,      // lower loads first (after the constraints)
    data:        map[string]string,
    scripts:     []string,
}

Mod_State :: enum u8 { Ok, Disabled, Broken, Missing_Dependency, Duplicate, Cycle }

Mod :: struct {
    manifest: Mod_Manifest,
    path:     string, // the folder or the archive
    archive:  bool,
    enabled:  bool,   // the player's switch
    state:    Mod_State,
    problems: [dynamic]string,
    stamp:    i64,    // newest file time (reload)
}

Mod_Conflict :: struct {
    file:   string, // the game data name
    key:    string, // "waves.count"
    first:  string, // the mod whose value was replaced
    second: string, // the mod that won
}

Mod_Set :: struct {
    arena:     virtual.Arena,
    alloc:     mem.Allocator,
    dir:       string,
    mods:      [dynamic]Mod,
    order:     [dynamic]int, // the active mods, in load order
    report:    [dynamic]string,
    conflicts: [dynamic]Mod_Conflict,
    off:       map[string]bool, // switched off by the player (ids)
    load_us:   f64,
}

@(private="file")
mod_valid_id :: proc(id: string) -> bool {
    if len(id) == 0 || len(id) > 64 { return false }
    for c in id { if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.') { return false } }
    return true
}

// "1.2.10" -> {1, 2, 10}; ok = false when a part is not a number.
mod_version_parse :: proc(v: string) -> (parts: [3]int, ok: bool) {
    s := v
    for i in 0 ..< 3 {
        if len(s) == 0 { return parts, i > 0 }
        j := strings.index_byte(s, '.')
        part := j < 0 ? s : s[:j]
        n, pok := strconv.parse_int(part)
        if !pok || n < 0 { return parts, false }
        parts[i] = n
        s = j < 0 ? "" : s[j + 1:]
    }
    return parts, len(s) == 0
}

mod_version_less :: proc(a, b: string) -> bool {
    pa, _ := mod_version_parse(a)
    pb, _ := mod_version_parse(b)
    for i in 0 ..< 3 { if pa[i] != pb[i] { return pa[i] < pb[i] } }
    return false
}

@(private="file")
dep_split :: proc(d: string) -> (id, min_version: string) {
    if i := strings.index(d, ">="); i >= 0 { return strings.trim_space(d[:i]), strings.trim_space(d[i + 2:]) }
    return strings.trim_space(d), ""
}

// The bytes of a file of mod m (relative path; '..' is refused).
mod_read :: proc(ms: ^Mod_Set, m: ^Mod, rel: string, allocator := context.allocator) -> (data: []u8, ok: bool) {
    if strings.contains(rel, "..") || strings.has_prefix(rel, "/") || strings.contains(rel, ":") { return nil, false }
    if m.archive {
        pk, pok := asset_pack_open(m.path)
        if !pok { return nil, false }
        defer asset_pack_close(&pk)
        return asset_pack_read_file(&pk, rel, allocator)
    }
    full, _ := filepath.join({m.path, rel}, context.temp_allocator)
    d, err := os.read_entire_file_from_path(full, allocator)
    return d, err == nil
}

@(private="file")
mod_problem :: proc(ms: ^Mod_Set, m: ^Mod, state: Mod_State, format: string, args: ..any) {
    msg := fmt.aprintf(format, ..args, allocator = ms.alloc)
    append(&m.problems, msg)
    if m.state == .Ok { m.state = state }
}

@(private="file")
mod_stamp :: proc(m: ^Mod) -> i64 {
    newest: i64
    stamp_of :: proc(p: string) -> i64 {
        st, err := os.stat(p, context.temp_allocator)
        if err != nil { return 0 }
        return st.modification_time._nsec
    }
    if m.archive { return stamp_of(m.path) }
    newest = stamp_of(fmt.tprintf("%s/%s", m.path, MOD_MANIFEST))
    for _, f in m.manifest.data { newest = max(newest, stamp_of(fmt.tprintf("%s/%s", m.path, f))) }
    for f in m.manifest.scripts { newest = max(newest, stamp_of(fmt.tprintf("%s/%s", m.path, f))) }
    return newest
}

@(private="file")
mod_load_one :: proc(ms: ^Mod_Set, path: string, archive: bool) {
    m := Mod{path = strings.clone(path, ms.alloc), archive = archive, enabled = true}
    m.problems = make([dynamic]string, ms.alloc)
    text, ok := mod_read(ms, &m, MOD_MANIFEST, context.temp_allocator)
    if !ok {
        if archive {
            m.manifest.id = strings.clone(filepath.stem(path), ms.alloc)
            mod_problem(ms, &m, .Broken, "%s: no mod.json in the archive", path)
            m.stamp = mod_stamp(&m)
            append(&ms.mods, m)
        }
        return
    }
    if err := json.unmarshal(text, &m.manifest, json.DEFAULT_SPECIFICATION, ms.alloc); err != nil {
        m.manifest = {}
        m.manifest.id = strings.clone(filepath.stem(path), ms.alloc)
        mod_problem(ms, &m, .Broken, "%s/mod.json: %v", filepath.base(path), err)
        m.stamp = mod_stamp(&m)
        append(&ms.mods, m)
        return
    }
    mf := &m.manifest
    if mf.format != MOD_FORMAT { mod_problem(ms, &m, .Broken, "format: expected %d, got %d", MOD_FORMAT, mf.format) }
    if !mod_valid_id(mf.id) {
        mod_problem(ms, &m, .Broken, "id: %q must be lowercase letters, digits, '_', '-' or '.'", mf.id)
        if len(mf.id) == 0 { mf.id = strings.clone(filepath.stem(path), ms.alloc) }
    }
    if _, vok := mod_version_parse(mf.version); !vok { mod_problem(ms, &m, .Broken, "version: %q is not like 1.2.0", mf.version) }
    if len(mf.name) == 0 { mf.name = mf.id }
    for _, f in mf.data { if _, rok := mod_read(ms, &m, f, context.temp_allocator); !rok { mod_problem(ms, &m, .Broken, "data file %s is missing", f) } }
    for f in mf.scripts { if _, rok := mod_read(ms, &m, f, context.temp_allocator); !rok { mod_problem(ms, &m, .Broken, "script %s is missing", f) } }
    m.stamp = mod_stamp(&m)
    append(&ms.mods, m)
}

// Finds the mods in dir (sub-folders with a mod.json, *.vpak archives) and
// works out the load order. Returns how many were found.
mod_set_scan :: proc(ms: ^Mod_Set, dir: string) -> int {
    t0 := time.tick_now()
    off := ms.off
    ms.off = nil
    mod_set_destroy(ms)
    ms.off = off
    _ = virtual.arena_init_growing(&ms.arena)
    ms.alloc = virtual.arena_allocator(&ms.arena)
    ms.dir = strings.clone(dir, ms.alloc)
    ms.mods = make([dynamic]Mod, ms.alloc)
    ms.order = make([dynamic]int, ms.alloc)
    ms.report = make([dynamic]string, ms.alloc)
    ms.conflicts = make([dynamic]Mod_Conflict, ms.alloc)
    if ms.off == nil { ms.off = make(map[string]bool) }
    fd, err := os.open(dir)
    if err == nil {
        infos, _ := os.read_dir(fd, -1, context.temp_allocator)
        os.close(fd)
        slice.sort_by(infos, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
        for fi in infos {
            full, _ := filepath.join({dir, fi.name}, context.temp_allocator)
            if fi.type == .Directory {
                mf, _ := filepath.join({full, MOD_MANIFEST}, context.temp_allocator)
                if os.exists(mf) { mod_load_one(ms, full, false) }
            } else if strings.has_suffix(fi.name, ".vpak") {
                mod_load_one(ms, full, true)
            }
        }
    }
    for &m in ms.mods { m.enabled = !ms.off[m.manifest.id] }
    mod_resolve(ms)
    ms.load_us = time.duration_microseconds(time.tick_since(t0))
    return len(ms.mods)
}

mod_set_destroy :: proc(ms: ^Mod_Set) {
    if ms.alloc.procedure != nil { virtual.arena_destroy(&ms.arena) }
    for k in ms.off { delete(k) }
    delete(ms.off)
    ms^ = {}
}

mod_find :: proc(ms: ^Mod_Set, id: string) -> int {
    for m, i in ms.mods { if m.manifest.id == id && m.state != .Duplicate { return i } }
    return -1
}

// The player's switch; the order is worked out again.
mod_enable :: proc(ms: ^Mod_Set, id: string, on: bool) -> bool {
    i := mod_find(ms, id)
    if i < 0 { return false }
    ms.mods[i].enabled = on
    if on {
        if id in ms.off { k, _ := delete_key(&ms.off, id); delete(k) }
    } else if !(id in ms.off) {
        ms.off[strings.clone(id)] = true
    }
    mod_resolve(ms)
    return true
}

// States and the load order from the manifests and the switches.
mod_resolve :: proc(ms: ^Mod_Set) {
    clear(&ms.order)
    clear(&ms.report)
    for &m in ms.mods {
        // keep the manifest problems (broken); recompute the rest
        if m.state != .Broken { m.state = .Ok }
        if m.state == .Ok && !m.enabled { m.state = .Disabled }
    }
    // duplicates: the first by path wins
    for &m, i in ms.mods {
        for j in 0 ..< i {
            if ms.mods[j].manifest.id == m.manifest.id && m.state != .Duplicate {
                m.state = .Duplicate
                append(&ms.report, fmt.aprintf("%s (%s): the id is already used by %s", m.manifest.id, filepath.base(m.path), filepath.base(ms.mods[j].path), allocator = ms.alloc))
                break
            }
        }
    }
    // dependencies, to a fixed point (a mod off turns off what needs it)
    for changed := true; changed; {
        changed = false
        for &m in ms.mods {
            if m.state != .Ok { continue }
            for d in m.manifest.depends {
                id, minv := dep_split(d)
                di := mod_find(ms, id)
                why := ""
                switch {
                case di < 0: why = fmt.tprintf("needs %s, which is not installed", id)
                case ms.mods[di].state != .Ok: why = fmt.tprintf("needs %s, which is %v", id, ms.mods[di].state)
                case minv != "" && mod_version_less(ms.mods[di].manifest.version, minv): why = fmt.tprintf("needs %s %s or newer, found %s", id, minv, ms.mods[di].manifest.version)
                }
                if why != "" {
                    m.state = .Missing_Dependency
                    append(&ms.report, fmt.aprintf("%s: %s", m.manifest.id, why, allocator = ms.alloc))
                    changed = true
                    break
                }
            }
        }
    }
    for &m in ms.mods {
        if m.state == .Broken { for p in m.problems { append(&ms.report, fmt.aprintf("%s: %s", m.manifest.id, p, allocator = ms.alloc)) } }
    }
    // order: Kahn over the active mods; ready ones by (priority, id)
    n := len(ms.mods)
    indeg := make([]int, n, context.temp_allocator)
    edges := make([][dynamic]int, n, context.temp_allocator)
    for i in 0 ..< n { edges[i] = make([dynamic]int, context.temp_allocator) }
    edge :: proc(edges: [][dynamic]int, indeg: []int, from, to: int) {
        for e in edges[from] { if e == to { return } }
        append(&edges[from], to)
        indeg[to] += 1
    }
    for &m, i in ms.mods {
        if m.state != .Ok { continue }
        for d in m.manifest.depends { id, _ := dep_split(d); if j := mod_find(ms, id); j >= 0 && ms.mods[j].state == .Ok { edge(edges, indeg, j, i) } }
        for a in m.manifest.after { if j := mod_find(ms, a); j >= 0 && ms.mods[j].state == .Ok { edge(edges, indeg, j, i) } }
        for b in m.manifest.before { if j := mod_find(ms, b); j >= 0 && ms.mods[j].state == .Ok { edge(edges, indeg, i, j) } }
    }
    done := make([]bool, n, context.temp_allocator)
    for {
        best := -1
        for &m, i in ms.mods {
            if m.state != .Ok || done[i] || indeg[i] > 0 { continue }
            if best < 0 { best = i; continue }
            b := &ms.mods[best]
            if m.manifest.priority < b.manifest.priority || (m.manifest.priority == b.manifest.priority && m.manifest.id < b.manifest.id) { best = i }
        }
        if best < 0 { break }
        done[best] = true
        append(&ms.order, best)
        for e in edges[best] { indeg[e] -= 1 }
    }
    for &m, i in ms.mods {
        if m.state == .Ok && !done[i] {
            m.state = .Cycle
            append(&ms.report, fmt.aprintf("%s: its load order has a cycle (depends / after / before)", m.manifest.id, allocator = ms.alloc))
        }
    }
}

// The player's switches as a small JSON file.
mod_config_write :: proc(ms: ^Mod_Set, path: string) -> bool {
    ids := make([dynamic]string, context.temp_allocator)
    for k in ms.off { append(&ids, k) }
    slice.sort(ids[:])
    sb := strings.builder_make(context.temp_allocator)
    strings.write_string(&sb, "{\"disabled\": [")
    for id, i in ids { fmt.sbprintf(&sb, "%s%q", i > 0 ? ", " : "", id) }
    strings.write_string(&sb, "]}\n")
    return os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) == nil
}

mod_config_read :: proc(ms: ^Mod_Set, path: string) -> bool {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil { return false }
    Cfg :: struct { disabled: []string }
    c: Cfg
    if json.unmarshal(data, &c, json.DEFAULT_SPECIFICATION, context.temp_allocator) != nil { return false }
    for k in ms.off { delete(k) }
    clear(&ms.off)
    if ms.off == nil { ms.off = make(map[string]bool) }
    for id in c.disabled { ms.off[strings.clone(id)] = true }
    for &m in ms.mods { m.enabled = !ms.off[m.manifest.id] }
    if len(ms.mods) > 0 { mod_resolve(ms) }
    return true
}

// ---------------------------------------------------------------------------
// Data: merge patches over the game's JSON

// JSON text of a value, object keys sorted (stable output).
json_write_value :: proc(sb: ^strings.Builder, v: json.Value) {
    switch x in v {
    case json.Null: strings.write_string(sb, "null")
    case json.Integer: fmt.sbprintf(sb, "%d", x)
    case json.Float:
        if x == f64(i64(x)) && abs(x) < 1e15 { fmt.sbprintf(sb, "%d", i64(x)) } else { fmt.sbprintf(sb, "%v", x) }
    case json.Boolean: strings.write_string(sb, x ? "true" : "false")
    case json.String: fmt.sbprintf(sb, "%q", x)
    case json.Array:
        strings.write_byte(sb, '[')
        for e, i in x { if i > 0 { strings.write_string(sb, ", ") }; json_write_value(sb, e) }
        strings.write_byte(sb, ']')
    case json.Object:
        keys := make([dynamic]string, context.temp_allocator)
        for k in x { append(&keys, k) }
        slice.sort(keys[:])
        strings.write_byte(sb, '{')
        for k, i in keys { if i > 0 { strings.write_string(sb, ", ") }; fmt.sbprintf(sb, "%q: ", k); json_write_value(sb, x[k]) }
        strings.write_byte(sb, '}')
    }
}

@(private="file")
json_text :: proc(v: json.Value) -> string {
    sb := strings.builder_make(context.temp_allocator)
    json_write_value(&sb, v)
    return strings.to_string(sb)
}

@(private="file")
Merge :: struct {
    ms:     ^Mod_Set,
    file:   string,
    mod:    string,
    set_by: ^map[string]string, // key path -> the mod that last set it
}

// RFC 7386 merge patch (everything on the temp allocator).
@(private="file")
merge_patch :: proc(mg: ^Merge, target: json.Value, patch: json.Value, path: string) -> json.Value {
    po, is_obj := patch.(json.Object)
    if !is_obj {
        old := mg.set_by[path] or_else ""
        if old != "" && old != mg.mod && json_text(target) != json_text(patch) {
            append(&mg.ms.conflicts, Mod_Conflict{
                file = strings.clone(mg.file, mg.ms.alloc), key = strings.clone(path, mg.ms.alloc),
                first = strings.clone(old, mg.ms.alloc), second = strings.clone(mg.mod, mg.ms.alloc)})
            append(&mg.ms.report, fmt.aprintf("conflict in %s at %s: %s replaces %s's value", mg.file, path, mg.mod, old, allocator = mg.ms.alloc))
        }
        mg.set_by[strings.clone(path, context.temp_allocator)] = mg.mod
        return patch
    }
    to, t_obj := target.(json.Object)
    out := make(json.Object, 16, context.temp_allocator)
    if t_obj { for k, v in to { out[k] = v } }
    for k, v in po {
        sub := len(path) > 0 ? fmt.tprintf("%s.%s", path, k) : k
        if _, null := v.(json.Null); null {
            delete_key(&out, k)
            mg.set_by[sub] = mg.mod
            continue
        }
        out[k] = merge_patch(mg, out[k] or_else nil, v, sub)
    }
    return out
}

// The game's data file `name` with every active mod's patch for it applied
// in load order. base is the game's own JSON. A mod file that is not JSON is
// skipped and reported (the mod is marked broken). ok = false only when base
// itself is not JSON. The text is in allocator.
mod_data :: proc(ms: ^Mod_Set, name: string, base: []u8, allocator := context.allocator) -> (text: string, ok: bool) {
    v, err := json.parse(base, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    if err != nil { return "", false }
    set_by := make(map[string]string, 16, context.temp_allocator)
    for mi in ms.order {
        m := &ms.mods[mi]
        f, has := m.manifest.data[name]
        if !has { continue }
        data, rok := mod_read(ms, m, f, context.temp_allocator)
        if !rok { mod_problem(ms, m, .Broken, "data file %s could not be read", f); continue }
        p, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
        if perr != nil {
            mod_problem(ms, m, .Broken, "%s: not valid JSON (%v)", f, perr)
            append(&ms.report, fmt.aprintf("%s: %s is not valid JSON (%v): skipped", m.manifest.id, f, perr, allocator = ms.alloc))
            continue
        }
        mg := Merge{ms = ms, file = name, mod = m.manifest.id, set_by = &set_by}
        v = merge_patch(&mg, v, p, "")
    }
    return strings.clone(json_text(v), allocator), true
}

// ---------------------------------------------------------------------------
// The runtime: scripts, events, timers, UI text and game variables

Mod_Message :: struct {
    text: string, // owned
    left: f32,    // seconds on screen
    mod:  string, // owned
}

@(private="file")
Mod_Timer :: struct { name: string, vm: int, left, every: f32 }

Mod_Event :: struct {
    name: string, // owned
    arg:  Script_Value, // string owned
    from: string, // the mod id (owned)
}

Mod_Runtime :: struct {
    set:      ^Mod_Set,
    host:     Script_Host,
    limits:   Script_Limits,
    vms:      [dynamic]^Script_VM,
    vm_mod:   [dynamic]int,      // mod index per VM
    vars:     map[string]Script_Value, // game variables (keys and strings owned)
    locked:   map[string]bool,   // read-only to scripts
    timers:   [dynamic]Mod_Timer,
    queue:    [dynamic]Mod_Event, // emitted by scripts, delivered next tick
    emitted:  [dynamic]Mod_Event, // also for the game to read (mod_runtime_events_clear)
    messages: [dynamic]Mod_Message,
    errors:   [dynamic]string,   // run-time problems (owned, the last 32)
    time:     f64,
    seed:     u64,
    user:     rawptr,            // the game's state for its API functions
    stats:    struct { ticks: int, tick_instructions, peak_tick: int, stopped, faulted: int, load_us, tick_us: f64 },
}

@(private="file")
rt_of :: proc(vm: ^Script_VM) -> ^Mod_Runtime { return (^Mod_Runtime)(vm.user) }

@(private="file")
vm_index :: proc(rt: ^Mod_Runtime, vm: ^Script_VM) -> int {
    for v, i in rt.vms { if v == vm { return i } }
    return -1
}

// The game's state, from inside a game API function.
mod_runtime_user :: proc(vm: ^Script_VM) -> rawptr { return rt_of(vm).user }

@(private="file")
value_own :: proc(v: Script_Value) -> Script_Value {
    o := v
    if v.kind == .Str { o.s = strings.clone(v.s) }
    return o
}

@(private="file")
value_free :: proc(v: Script_Value) { if v.kind == .Str { delete(v.s) } }

mod_runtime_init :: proc(rt: ^Mod_Runtime, ms: ^Mod_Set, user: rawptr = nil, limits := Script_Limits{}, seed: u64 = 1) {
    rt.set = ms
    rt.user = user
    rt.seed = seed
    rt.limits = limits.instructions > 0 ? limits : script_limits_default()
    h := &rt.host
    script_host_std(h)
    script_host_add(h, "log", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        rt := rt_of(vm)
        rt_error(rt, fmt.tprintf("%s: %s", rt.set.mods[rt.vm_mod[vm_index(rt, vm)]].manifest.id, script_to_string(a[0])))
        return {}, ""
    }, 1, 1, "log(x): a line in the mod log")
    script_host_add(h, "say", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        rt := rt_of(vm)
        secs := f32(3)
        if len(a) > 1 { if a[1].kind != .Num { return {}, "seconds must be a number" }; secs = f32(min(max(a[1].n, 0.5), 30)) }
        if len(rt.messages) >= 8 { m := rt.messages[0]; delete(m.text); delete(m.mod); ordered_remove(&rt.messages, 0) }
        t := script_to_string(a[0])
        if len(t) > 200 { t = t[:200] }
        append(&rt.messages, Mod_Message{text = strings.clone(t), left = secs, mod = strings.clone(rt.set.mods[rt.vm_mod[vm_index(rt, vm)]].manifest.id)})
        return {}, ""
    }, 1, 2, "say(text, seconds = 3): show text on the game's screen (at most 8 at once, 200 bytes each)")
    script_host_add(h, "emit", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        rt := rt_of(vm)
        if a[0].kind != .Str || len(a[0].s) == 0 { return {}, "the event name must be a string" }
        if len(rt.queue) >= 64 { return {}, "too many events queued this tick" }
        arg := len(a) > 1 ? a[1] : Script_Value{}
        from := rt.set.mods[rt.vm_mod[vm_index(rt, vm)]].manifest.id
        append(&rt.queue, Mod_Event{strings.clone(a[0].s), value_own(arg), strings.clone(from)})
        append(&rt.emitted, Mod_Event{strings.clone(a[0].s), value_own(arg), strings.clone(from)})
        return {}, ""
    }, 1, 2, "emit(name, arg): fire event name (to every script next tick, and to the game)")
    timer_fn :: proc(vm: ^Script_VM, a: []Script_Value, repeat: bool) -> (Script_Value, string) {
        rt := rt_of(vm)
        if a[0].kind != .Str || a[1].kind != .Num || a[1].n < 0.05 { return {}, "needs a name and seconds >= 0.05" }
        vi := vm_index(rt, vm)
        for &t in rt.timers { if t.vm == vi && t.name == a[0].s { t.left = f32(a[1].n); t.every = repeat ? f32(a[1].n) : 0; return {}, "" } }
        n := 0
        for t in rt.timers { if t.vm == vi { n += 1 } }
        if n >= 16 { return {}, "at most 16 timers per script" }
        append(&rt.timers, Mod_Timer{strings.clone(a[0].s), vi, f32(a[1].n), repeat ? f32(a[1].n) : 0})
        return {}, ""
    }
    script_host_add(h, "timer", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) { return timer_fn(vm, a, false) }, 2, 2,
        "timer(name, seconds): fire event name once, seconds from now")
    script_host_add(h, "every", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) { return timer_fn(vm, a, true) }, 2, 2,
        "every(name, seconds): fire event name every seconds")
    script_host_add(h, "cancel", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        rt := rt_of(vm)
        vi := vm_index(rt, vm)
        for t, i in rt.timers { if t.vm == vi && a[0].kind == .Str && t.name == a[0].s { delete(t.name); ordered_remove(&rt.timers, i); break } }
        return {}, ""
    }, 1, 1, "cancel(name): stop a timer")
    script_host_add(h, "time", proc(vm: ^Script_VM, a: []Script_Value) -> (Script_Value, string) {
        return script_num(rt_of(vm).time), ""
    }, 0, 0, "time(): seconds since the mods loaded")
    h.get_var = proc(vm: ^Script_VM, name: string) -> Script_Value {
        return rt_of(vm).vars[name] or_else script_num(0) // an unset game variable reads 0
    }
    h.set_var = proc(vm: ^Script_VM, name: string, v: Script_Value) -> string {
        rt := rt_of(vm)
        if rt.locked[name] { return fmt.tprintf("$%s is read-only", name) }
        if !(name in rt.vars) && len(rt.vars) >= 256 { return "too many game variables" }
        mod_var_set(rt, name, v)
        return ""
    }
}

// A game function for scripts (before mod_runtime_load). The function reaches
// the game with mod_runtime_user(vm).
mod_runtime_api_add :: proc(rt: ^Mod_Runtime, name: string, fn: Script_Host_Fn, min_args, max_args: int, doc := "") {
    script_host_add(&rt.host, name, fn, min_args, max_args, doc)
}

// A game variable ($name in scripts); locked: scripts may read, not write.
mod_var_set :: proc(rt: ^Mod_Runtime, name: string, v: Script_Value, locked := false) {
    // v can borrow the old map value through $name = $name: own it first.
    owned := value_own(v)
    if old, had := rt.vars[name]; had {
        value_free(old)
        rt.vars[name] = owned
    } else {
        rt.vars[strings.clone(name)] = owned
    }
    if locked && !(name in rt.locked) {
        // the lock borrows the variable's own key
        for key in rt.vars { if key == name { rt.locked[key] = true; break } }
    }
}

mod_var_num :: proc(rt: ^Mod_Runtime, name: string, def: f64 = 0) -> f64 {
    v, ok := rt.vars[name]
    return ok && v.kind == .Num ? v.n : def
}

@(private="file")
rt_error :: proc(rt: ^Mod_Runtime, msg: string) {
    if len(rt.errors) >= 32 { delete(rt.errors[0]); ordered_remove(&rt.errors, 0) }
    append(&rt.errors, strings.clone(msg))
}

@(private="file")
rt_unload :: proc(rt: ^Mod_Runtime) {
    for vm in rt.vms { script_vm_destroy(vm); free(vm) }
    clear(&rt.vms); clear(&rt.vm_mod)
    for t in rt.timers { delete(t.name) }
    clear(&rt.timers)
    for e in rt.queue { delete(e.name); delete(e.from); value_free(e.arg) }
    clear(&rt.queue)
}

// Compiles and starts the scripts of every active mod, in load order. A
// script that does not compile, or whose top level fails, breaks its mod
// (reported); the others run. Returns the scripts running.
mod_runtime_load :: proc(rt: ^Mod_Runtime) -> int {
    t0 := time.tick_now()
    rt_unload(rt)
    ms := rt.set
    for mi in ms.order {
        m := &ms.mods[mi]
        for f, si in m.manifest.scripts {
            src, ok := mod_read(ms, m, f, context.temp_allocator)
            if !ok { mod_problem(ms, m, .Broken, "script %s could not be read", f); continue }
            vm := new(Script_VM)
            vm.user = rt
            vm.owner = mi
            append(&rt.vms, vm)
            append(&rt.vm_mod, mi)
            seed := rng_seed_derive(rt.seed, u64(mi) * 131 + u64(si))
            if err := script_vm_init(vm, string(src), fmt.tprintf("%s/%s", m.manifest.id, f), &rt.host, rt.limits, seed); err != "" {
                mod_problem(ms, m, .Broken, "%s", err)
                append(&ms.report, fmt.aprintf("%s: %s", m.manifest.id, err, allocator = ms.alloc))
                // Top-level code may have scheduled timers before failing.
                // Remove them before the next script reuses this VM index.
                vi := len(rt.vms) - 1
                for i := 0; i < len(rt.timers); {
                    if rt.timers[i].vm != vi { i += 1; continue }
                    delete(rt.timers[i].name)
                    ordered_remove(&rt.timers, i)
                }
                script_vm_destroy(vm)
                free(vm)
                pop(&rt.vms); pop(&rt.vm_mod)
            }
        }
    }
    rt.stats.load_us = time.duration_microseconds(time.tick_since(t0))
    return len(rt.vms)
}

mod_runtime_destroy :: proc(rt: ^Mod_Runtime) {
    rt_unload(rt)
    delete(rt.vms); delete(rt.vm_mod); delete(rt.timers); delete(rt.queue)
    mod_runtime_events_clear(rt)
    delete(rt.emitted)
    for m in rt.messages { delete(m.text); delete(m.mod) }
    delete(rt.messages)
    for e in rt.errors { delete(e) }
    delete(rt.errors)
    for k, v in rt.vars { delete(k); value_free(v) }
    delete(rt.vars)
    delete(rt.locked)
    script_host_destroy(&rt.host)
    rt^ = {}
}

@(private="file")
collect_errors :: proc(rt: ^Mod_Runtime, vi: int, err: string) {
    if err == "" { return }
    vm := rt.vms[vi]
    id := rt.set.mods[rt.vm_mod[vi]].manifest.id
    rt_error(rt, fmt.tprintf("%s: %s", id, err))
    if vm.faulted {
        rt.stats.faulted += 1
        rt_error(rt, fmt.tprintf("%s: stopped after %d errors", id, vm.stats.errors))
    }
}

// The game fires an event to every running script (now, in load order).
mod_runtime_fire :: proc(rt: ^Mod_Runtime, event: string, args: ..Script_Value) {
    for vm, vi in rt.vms {
        if vm.faulted || !script_has_handler(vm, event) { continue }
        collect_errors(rt, vi, script_fire(vm, event, ..args))
    }
}

// One tick: budgets refill, due timers fire, the events scripts emitted last
// tick are delivered, the on-screen messages age.
mod_runtime_tick :: proc(rt: ^Mod_Runtime, dt: f32) {
    t0 := time.tick_now()
    rt.time += f64(dt)
    rt.stats.ticks += 1
    for vm in rt.vms { script_tick_begin(vm) }
    // timers (in creation order)
    for i := 0; i < len(rt.timers); {
        t := &rt.timers[i]
        t.left -= dt
        if t.left > 0 { i += 1; continue }
        name := strings.clone(t.name, context.temp_allocator)
        vi := t.vm
        repeating := t.every > 0
        if repeating {
            t.left += t.every
            if t.left <= 0 { t.left = t.every }
        } else {
            delete(t.name)
            ordered_remove(&rt.timers, i)
        }
        if vi < len(rt.vms) && !rt.vms[vi].faulted { collect_errors(rt, vi, script_fire(rt.vms[vi], name)) }
        // The handler may cancel this timer (or an earlier one), shifting the
        // next timer into slot i. Advance only when the same timer remains.
        if repeating && i < len(rt.timers) && rt.timers[i].vm == vi && rt.timers[i].name == name { i += 1 }
    }
    // last tick's emitted events
    q := rt.queue
    rt.queue = {}
    for e in q {
        for vm, vi in rt.vms {
            if vm.faulted || !script_has_handler(vm, e.name) { continue }
            collect_errors(rt, vi, script_fire(vm, e.name, e.arg))
        }
        delete(e.name); delete(e.from); value_free(e.arg)
    }
    delete(q)
    for i := 0; i < len(rt.messages); {
        rt.messages[i].left -= dt
        if rt.messages[i].left <= 0 { delete(rt.messages[i].text); delete(rt.messages[i].mod); ordered_remove(&rt.messages, i) } else { i += 1 }
    }
    n, stopped := 0, 0
    for vm in rt.vms { n += vm.stats.tick_instructions; stopped += vm.stats.stopped }
    rt.stats.tick_instructions = n
    rt.stats.peak_tick = max(rt.stats.peak_tick, n)
    rt.stats.stopped = stopped
    rt.stats.tick_us = time.duration_microseconds(time.tick_since(t0))
}

mod_runtime_events_clear :: proc(rt: ^Mod_Runtime) {
    for e in rt.emitted { delete(e.name); delete(e.from); value_free(e.arg) }
    clear(&rt.emitted)
}

// Reloads the mods when a manifest, data file or script changed on disk
// (newer file time): the set is scanned again (the player's switches kept),
// the scripts recompile, the game variables stay. Returns true when it
// reloaded: the game should read its data again through mod_data.
mod_runtime_poll_reload :: proc(rt: ^Mod_Runtime) -> bool {
    ms := rt.set
    changed := false
    for &m in ms.mods { if mod_stamp(&m) != m.stamp { changed = true; break } }
    if !changed {
        // a new mod folder or archive
        fd, err := os.open(ms.dir)
        if err == nil {
            infos, _ := os.read_dir(fd, -1, context.temp_allocator)
            os.close(fd)
            n := 0
            for fi in infos {
                if fi.type == .Directory {
                    mf, _ := filepath.join({ms.dir, fi.name, MOD_MANIFEST}, context.temp_allocator)
                    if os.exists(mf) { n += 1 }
                } else if strings.has_suffix(fi.name, ".vpak") { n += 1 }
            }
            changed = n != len(ms.mods)
        }
    }
    if !changed { return false }
    dir := strings.clone(ms.dir, context.temp_allocator)
    rt_unload(rt)
    mod_set_scan(ms, dir)
    mod_runtime_load(rt)
    return true
}
