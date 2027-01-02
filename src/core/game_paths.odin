package voidengine

// ============================================================================
// game_paths — where a shipped game finds its assets and writes its data.
//
// A packaged game is started from a desktop shortcut, a file manager or a
// terminal in any directory, so "assets/..." relative paths only work after
// the game makes the folder holding its assets the working directory:
//
//   if !ve.game_enter_dir("assets") { report_eprintln("assets/ not found"); os.exit(1) }
//
// It tries the current directory, then the executable's directory and its
// parent (SDL base path), so both `./mygame` from the repo and
// `/opt/mygame/mygame` from a package work. game_data_dir gives the per-user
// writable directory (XDG on Linux, %APPDATA% on Windows, Application Support
// on macOS) for saves, settings and logs; VE_DATA_DIR overrides it (tests,
// portable installs).
// ============================================================================

import "core:os"
import "core:path/filepath"
import "core:strings"
import SDL "vendor:sdl2"

// The executable's directory (with a trailing separator), or "" when SDL
// cannot tell. Allocated with `allocator`.
game_base_dir :: proc(allocator := context.allocator) -> string {
    p := SDL.GetBasePath()
    if p == nil { return "" }
    defer SDL.free(rawptr(p))
    return strings.clone(string(p), allocator)
}

// First directory of `candidates` that contains `marker` (a file or a
// directory name), or "" when none does. Pure: the testable half of
// game_enter_dir.
game_find_root :: proc(candidates: []string, marker: string) -> string {
    for dir in candidates {
        if len(dir) == 0 { continue }
        p, err := filepath.join({dir, marker}, context.temp_allocator)
        if err == nil && os.exists(p) { return dir }
    }
    return ""
}

// Make the directory holding `marker` (default "assets") the working
// directory: the current one, else the executable's directory, else its
// parent. Returns false (and leaves the working directory alone) when none
// holds it.
game_enter_dir :: proc(marker := "assets") -> bool {
    cwd, _ := os.get_working_directory(context.temp_allocator)
    base := game_base_dir(context.temp_allocator)
    parent := ""
    if len(base) > 0 {
        parent = filepath.dir(strings.trim_right(base, "/\\"))
    }
    root := game_find_root({cwd, base, parent}, marker)
    if len(root) == 0 { return false }
    if root != cwd && os.set_working_directory(root) != nil { return false }
    // a packaged build may hold its files in one pack (asset_pack.odin)
    pack := strings.concatenate({marker, "/", ASSET_PACK_FILE}, context.temp_allocator)
    if os.exists(pack) && asset_pack_mounted() == 0 { asset_pack_mount(pack) }
    return true
}

// The per-user writable directory for this game (created if missing), with a
// trailing separator; VE_DATA_DIR overrides it. "" when neither works.
// Allocated with `allocator`.
game_data_dir :: proc(org, app: string, allocator := context.allocator) -> string {
    if env := os.get_env("VE_DATA_DIR", context.temp_allocator); len(env) > 0 {
        os.make_directory_all(env)
        if strings.has_suffix(env, "/") || strings.has_suffix(env, "\\") { return strings.clone(env, allocator) }
        return strings.concatenate({env, "/"}, allocator)
    }
    corg := strings.clone_to_cstring(org, context.temp_allocator)
    capp := strings.clone_to_cstring(app, context.temp_allocator)
    p := SDL.GetPrefPath(corg, capp)
    if p == nil { return "" }
    defer SDL.free(rawptr(p))
    return strings.clone(string(p), allocator)
}
