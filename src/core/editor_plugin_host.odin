package voidengine

// Running editor plugins (E6): the "plugin_run" request loads a plugin's
// shared library (its manifest's "entry", next to the manifest; the extension
// is the platform's), calls its `void_plugin_run` with a host that answers
// editor protocol requests (src/plugin_sdk), and makes everything the command
// did one undo step issued by "plugin". A command that returns an error has
// its edits undone. The library is copied to the temp directory before it is
// loaded and loaded again when the file changes, so a plugin can be rebuilt
// while the editor runs.
//
//   {"id":7,"op":"plugin_run","plugin":"templar_tools","command":"templar.scatter_props","args":{"count":4}}
//   -> {"id":7,"ok":true,"result":{"plugin":"templar_tools","command":"templar.scatter_props","log":["..."],"revision":12,...}}

import "core:dynlib"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import vp "../plugin_sdk"

Ed_Plugin_Lib :: struct {
    name:     string, // plugin name
    path:     string, // the library the manifest names
    modified: i64,    // its modification time when loaded (ns)
    lib:      dynlib.Library,
    run:      vp.Run_Proc,
    copy:     string, // the loaded copy
}

// A plugin implemented in the host program (tests, tools): used instead of
// loading the manifest's entry.
ed_plugin_register :: proc(p: ^Ed_Proto, name: string, run: vp.Run_Proc) {
    append(&p.plugin_builtin, Ed_Plugin_Builtin{strings.clone(name), run})
}

ed_plugin_libs_destroy :: proc(p: ^Ed_Proto) {
    for &l in p.plugin_libs { ed_plugin_lib_unload(&l) }
    delete(p.plugin_libs)
    for b in p.plugin_builtin { delete(b.name) }
    delete(p.plugin_builtin)
}

@(private="file")
ed_plugin_lib_unload :: proc(l: ^Ed_Plugin_Lib) {
    if l.lib != nil { dynlib.unload_library(l.lib) }
    if len(l.copy) > 0 { os.remove(l.copy) }
    delete(l.name); delete(l.path); delete(l.copy)
    l^ = {}
}

ED_PLUGIN_LIB_EXT :: ".dll" when ODIN_OS == .Windows else (".dylib" when ODIN_OS == .Darwin else ".so")

// The run proc of a plugin: built in, or its library loaded (again when changed).
@(private="file")
ed_plugin_resolve :: proc(p: ^Ed_Proto, name, lib_path: string) -> (run: vp.Run_Proc, err: string) {
    for b in p.plugin_builtin { if b.name == name { return b.run, "" } }
    st, serr := os.stat(lib_path, context.temp_allocator)
    if serr != nil { return nil, fmt.tprintf("plugin library %s not found (build the plugin first)", lib_path) }
    mod := st.modification_time._nsec
    slot := -1
    for &l, i in p.plugin_libs {
        if l.name != name { continue }
        if l.path == lib_path && l.modified == mod { return l.run, "" }
        ed_plugin_lib_unload(&l)
        slot = i
    }
    p.plugin_gen += 1
    // the OS temp folder (TMPDIR on Unix; TMP / TEMP on Windows, where a Git
    // Bash TMPDIR=/tmp is not a Windows path)
    tmpdir, _ := os.temp_directory(context.temp_allocator)
    if len(tmpdir) == 0 { tmpdir = "." }
    tmp := fmt.aprintf("%s/voidengine-plugin-%s-%d-%d%s", tmpdir, name, os.get_pid(), p.plugin_gen, ED_PLUGIN_LIB_EXT)
    data, rerr := os.read_entire_file_from_path(lib_path, context.temp_allocator)
    if rerr != nil || os.write_entire_file(tmp, data) != nil {
        delete(tmp)
        return nil, fmt.tprintf("cannot copy %s for loading", lib_path)
    }
    lib, ok := dynlib.load_library(tmp)
    if !ok {
        os.remove(tmp); delete(tmp)
        return nil, fmt.tprintf("cannot load %s (%s)", lib_path, dynlib.last_error())
    }
    sym, found := dynlib.symbol_address(lib, vp.RUN_SYMBOL)
    if !found {
        dynlib.unload_library(lib); os.remove(tmp); delete(tmp)
        return nil, fmt.tprintf("%s has no %s", lib_path, vp.RUN_SYMBOL)
    }
    l := Ed_Plugin_Lib{name = strings.clone(name), path = strings.clone(lib_path), modified = mod, lib = lib, run = vp.Run_Proc(sym), copy = tmp}
    if slot >= 0 { p.plugin_libs[slot] = l } else { append(&p.plugin_libs, l) }
    return l.run, ""
}

// The host the plugin sees: the protocol handle plus what the run collects.
@(private="file")
Ed_Plugin_Call :: struct {
    host:     vp.Host, // first: the plugin's ^Host is this struct
    p:        ^Ed_Proto,
    events:   [dynamic]string, // document events of the nested requests (sent with the response)
    log:      [dynamic]string,
    response: cstring,
}

@(private="file")
ED_PLUGIN_REFUSED_OPS := [?]string{"plugin_run", "load", "new", "save", "shutdown", "undo", "redo", "begin_group", "end_group", "hello"}

@(private="file")
ed_plugin_host_request :: proc "c" (host: ^vp.Host, line: cstring) -> cstring {
    call := (^Ed_Plugin_Call)(host)
    context = call.p.plugin_context
    p := call.p
    text := strings.trim_space(string(line))
    // refuse what would break the run's undo step or the session
    if v, perr := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, context.temp_allocator); perr == nil {
        o, _ := v.(json.Object)
        op, _ := o["op"].(json.String)
        id, _ := o["id"].(json.Integer)
        for r in ED_PLUGIN_REFUSED_OPS {
            if op == r {
                call.response = strings.clone_to_cstring(fmt.tprintf(`{{"id":%d,"ok":false,"error":{{"code":"refused","message":"%s is not available to plugins"}}}}`, id, op), context.temp_allocator)
                return call.response
            }
        }
    }
    if len(text) > 1 && text[0] == '{' { text = fmt.tprintf(`{{"issuer":"plugin",%s`, text[1:]) }
    // a nested request: keep the outer request's output and issuer
    out, alloc, issuer := p.out, p.out_alloc, p.issuer
    lines := ed_proto_handle(p, text, context.temp_allocator)
    p.out, p.out_alloc = out, alloc
    ed_proto_set_issuer(p, issuer)
    if len(lines) == 0 { return "" }
    for l in lines[:len(lines) - 1] { append(&call.events, l) }
    call.response = strings.clone_to_cstring(lines[len(lines) - 1], context.temp_allocator)
    return call.response
}

@(private="file")
ed_plugin_host_log :: proc "c" (host: ^vp.Host, message: cstring) {
    call := (^Ed_Plugin_Call)(host)
    context = call.p.plugin_context
    append(&call.log, strings.clone(string(message), context.temp_allocator))
}

// "plugin_run": finds the plugin's manifest in dirs, checks the command, runs
// it as one undo step. Writes the result object into b, or returns an error.
ed_proto_plugin_run :: proc(p: ^Ed_Proto, plugin, command, args: string, dirs: []string, b: ^strings.Builder) -> (code, message: string) {
    if p.plugin_running { return "refused", "a plugin is already running" }
    if p.ed.group_depth > 0 { return "group_open", "end the open group first" }
    // the manifest
    manifest: Ed_Plugin_Manifest
    manifest_dir := ""
    found := false
    for dir in dirs {
        if !ed_proto_rel_ok(dir) { return "bad_request", fmt.tprintf("%s: plugin dirs must be relative to the project, without '..'", dir) }
        full := fmt.tprintf("%s/%s", p.root, dir)
        entries, _ := os.read_all_directory_by_path(full, context.temp_allocator)
        for fi in entries {
            if !strings.has_suffix(fi.name, ".plugin.json") { continue }
            m, problems := ed_plugin_load(fmt.tprintf("%s/%s", full, fi.name), context.temp_allocator)
            if m.name != plugin { continue }
            if len(problems) > 0 { return "bad_plugin", fmt.tprintf("%s: %s", fi.name, strings.join(problems, "; ", context.temp_allocator)) }
            manifest, manifest_dir, found = m, full, true
            break
        }
        if found { break }
    }
    if !found { return "not_found", fmt.tprintf("no plugin %q in %v", plugin, dirs) }
    label := ""
    for c in manifest.commands { if c.id == command { label = c.label } }
    if len(label) == 0 { return "not_found", fmt.tprintf("plugin %s has no command %q", plugin, command) }
    if len(manifest.entry) == 0 && !ed_plugin_has_builtin(p, plugin) { return "bad_plugin", fmt.tprintf("plugin %s names no entry", plugin) }
    entry := manifest.entry
    if !filepath.is_abs(entry) { entry = fmt.tprintf("%s/%s", manifest_dir, entry) }
    entry = fmt.tprintf("%s%s", strings.trim_suffix(entry, filepath.ext(entry)), ED_PLUGIN_LIB_EXT)
    run, err := ed_plugin_resolve(p, plugin, entry)
    if run == nil { return "load_failed", err }

    // run it as one undo step
    call := Ed_Plugin_Call{p = p, host = {version = vp.ABI_VERSION, request = ed_plugin_host_request, log = ed_plugin_host_log}}
    call.events = make([dynamic]string, context.temp_allocator)
    call.log = make([dynamic]string, context.temp_allocator)
    p.plugin_context = context
    depth_before := len(p.ed.history)
    issuer := p.issuer
    ed_proto_set_issuer(p, "plugin")
    ed_begin_group(&p.ed, label)
    ed_proto_note_issuer(p, true)
    p.plugin_running = true
    failure := string(run(&call.host, strings.clone_to_cstring(command, context.temp_allocator), strings.clone_to_cstring(len(args) > 0 ? args : "{}", context.temp_allocator)))
    p.plugin_running = false
    ed_end_group(&p.ed)
    made := len(p.ed.history) > depth_before
    if len(failure) > 0 {
        failure = strings.clone(failure, context.temp_allocator) // the plugin's memory may go with its next call
        // the edits' events, then their undo (as "plugin"), and no redo of a failed run
        for e in call.events { ed_proto_emit(p, e) }
        if made {
            ed_undo(&p.ed)
            ed_truncate_redo(&p.ed)
        }
        resize(&p.issuers, len(p.ed.history))
        ed_proto_set_issuer(p, issuer)
        return "plugin_failed", failure
    }
    resize(&p.issuers, len(p.ed.history))
    ed_proto_set_issuer(p, issuer)
    for e in call.events { ed_proto_emit(p, e) }
    strings.write_string(b, `{"plugin":`)
    pj_str(b, plugin)
    strings.write_string(b, `,"command":`)
    pj_str(b, command)
    strings.write_string(b, `,"changed":`)
    strings.write_string(b, made ? "true" : "false")
    strings.write_string(b, `,"log":`)
    pj_strs(b, call.log[:])
    ed_proto_write_tail(b, p)
    return "", ""
}

@(private="file")
ed_plugin_has_builtin :: proc(p: ^Ed_Proto, name: string) -> bool {
    for b in p.plugin_builtin { if b.name == name { return true } }
    return false
}
