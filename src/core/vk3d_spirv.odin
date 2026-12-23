package voidengine

// ============================================================================
// SPIR-V for the ported gl3d programs (docs/VULKAN-PORT.md, M1).
//
// The gl3d shaders stay GLSL strings in the engine. For Vulkan each stage is
// ported (r3d_glsl_vk_port_program) and compiled with glslc, and the result
// is kept in a cache keyed by a hash of the ported source, so a shader is
// compiled once per machine and again only when its text changes.
//
// Where the cache lives:
//   - vk3d_spirv_shipped_dir (a game sets it, e.g. "assets/spirv"): read
//     first and never written. A shipped game carries its SPIR-V there and
//     needs no compiler on the player's machine.
//   - VE_SPIRV_CACHE, else <user cache dir>/voidengine/spirv: read and written.
//
// Files are <program>.<stage>.<hash>.spv; old hashes are left behind
// and can be removed at any time.
// ============================================================================

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"

// Part of every key: change it when the compiler flags or the port change in
// a way the ported text does not show.
VK3D_SPIRV_FLAVOUR :: "glslc vulkan1.3 -O v1"
VK3D_SPIRV_MAGIC :: 0x07230203

// Set by a game that ships its SPIR-V ("" = none).
vk3d_spirv_shipped_dir: string

@(private="file")
STAGE_NAMES := [R3D_Shader_Stage]string{.Vertex = "vert", .Fragment = "frag", .Compute = "comp"}

// The cache key of one ported stage.
vk3d_spirv_key :: proc(ported: string, stage: R3D_Shader_Stage) -> u64 {
    h := hash.fnv64a(transmute([]u8)string(VK3D_SPIRV_FLAVOUR))
    h = hash.fnv64a(transmute([]u8)STAGE_NAMES[stage], h)
    return hash.fnv64a(transmute([]u8)ported, h)
}

// File name of a cached stage.
vk3d_spirv_file_name :: proc(name: string, stage: R3D_Shader_Stage, key: u64, allocator := context.temp_allocator) -> string {
    return fmt.aprintf("%s.%s.%016x.spv", name, STAGE_NAMES[stage], key, allocator = allocator)
}

// The writable cache directory ("" when none can be found).
vk3d_spirv_cache_dir :: proc(allocator := context.temp_allocator) -> string {
    if dir := os.get_env("VE_SPIRV_CACHE", allocator); len(dir) > 0 { return dir }
    base, err := os.user_cache_dir(allocator)
    if err != nil || len(base) == 0 { return "" }
    return strings.concatenate({base, "/voidengine/spirv"}, allocator)
}

// SPIR-V words from file bytes; ok is false for anything that is not a
// whole SPIR-V module (a cut-off file from a crashed write, a stray file).
vk3d_spirv_words :: proc(data: []u8, allocator := context.allocator) -> (words: []u32, ok: bool) {
    if len(data) < 20 || len(data) % 4 != 0 { return nil, false }
    words = make([]u32, len(data) / 4, allocator)
    copy((cast([^]u8)raw_data(words))[:len(data)], data)
    if words[0] != VK3D_SPIRV_MAGIC {
        delete(words, allocator)
        return nil, false
    }
    return words, true
}

@(private="file")
read_cached :: proc(dir, file: string, allocator := context.allocator) -> ([]u32, bool) {
    if len(dir) == 0 { return nil, false }
    data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, file), context.temp_allocator)
    if err != nil { return nil, false }
    return vk3d_spirv_words(data, allocator)
}

// SPIR-V for one ported stage of program `name`: from the shipped directory,
// from the cache, or compiled now with glslc and cached.
vk3d_spirv_get :: proc(name, ported: string, stage: R3D_Shader_Stage, allocator := context.allocator) -> (words: []u32, ok: bool) {
    key := vk3d_spirv_key(ported, stage)
    file := vk3d_spirv_file_name(name, stage, key)
    if words, ok = read_cached(vk3d_spirv_shipped_dir, file, allocator); ok { return }
    dir := vk3d_spirv_cache_dir()
    if words, ok = read_cached(dir, file, allocator); ok { return }
    if len(dir) == 0 {
        report_eprintln("vk3d: no SPIR-V cache directory (set VE_SPIRV_CACHE)")
        return nil, false
    }
    if err := os.make_directory_all(dir); err != nil && !os.exists(dir) {
        report_eprintln("vk3d: cannot create the SPIR-V cache", dir, err)
        return nil, false
    }
    // compile beside the final file, then rename: a reader never sees half a file
    src_path := fmt.tprintf("%s/%s.%s.%016x.glsl", dir, name, STAGE_NAMES[stage], key)
    tmp_path := fmt.tprintf("%s/%s.tmp", dir, file)
    out_path := fmt.tprintf("%s/%s", dir, file)
    if err := os.write_entire_file(src_path, transmute([]u8)ported); err != nil {
        report_eprintln("vk3d: cannot write", src_path, err)
        return nil, false
    }
    defer os.remove(src_path)
    cmd := []string{
        "glslc", fmt.tprintf("-fshader-stage=%s", STAGE_NAMES[stage]), "--target-env=vulkan1.3", "-O",
        "-o", tmp_path, src_path,
    }
    state, _, stderr, err := os.process_exec({command = cmd}, context.temp_allocator)
    if err != nil {
        report_eprintln("vk3d: glslc could not be run (install shaderc, or ship the SPIR-V: vk3d_spirv_shipped_dir):", err)
        return nil, false
    }
    if !state.success {
        report_eprintln("vk3d: shader", name, STAGE_NAMES[stage], "does not compile:")
        report_eprintln(string(stderr))
        os.remove(tmp_path)
        return nil, false
    }
    if rerr := os.rename(tmp_path, out_path); rerr != nil {
        report_eprintln("vk3d: cannot store", out_path, rerr)
        return nil, false
    }
    return read_cached(dir, file, allocator)
}

// The (set, binding) pairs a compiled stage still has. The optimiser drops
// every descriptor the code does not reach, so these are the ones a draw must
// provide; the others may stay unbound.
vk3d_spirv_bindings :: proc(words: []u32, out: ^map[[2]u32]bool) {
    OP_DECORATE :: 71
    DECORATION_BINDING :: 33
    DECORATION_DESCRIPTOR_SET :: 34
    sets := make(map[u32]u32, context.temp_allocator)
    binds := make(map[u32]u32, context.temp_allocator)
    i := 5 // after the header
    for i < len(words) {
        count := int(words[i] >> 16)
        op := words[i] & 0xffff
        if count == 0 || i + count > len(words) { break }
        if op == OP_DECORATE && count >= 4 {
            switch words[i + 2] {
            case DECORATION_DESCRIPTOR_SET: sets[words[i + 1]] = words[i + 3]
            case DECORATION_BINDING:        binds[words[i + 1]] = words[i + 3]
            }
        }
        i += count
    }
    for id, set in sets {
        if binding, ok := binds[id]; ok { out[[2]u32{set, binding}] = true }
    }
}

// The input locations a compiled vertex stage reads (a matrix takes one per
// column). A pipeline must describe exactly these attributes.
vk3d_spirv_inputs :: proc(words: []u32, out: ^map[u32]bool) {
    OP_TYPE_MATRIX :: 24
    OP_TYPE_POINTER :: 32
    OP_VARIABLE :: 59
    OP_DECORATE :: 71
    DECORATION_LOCATION :: 30
    STORAGE_INPUT :: 1
    locations := make(map[u32]u32, context.temp_allocator) // id -> location
    columns := make(map[u32]u32, context.temp_allocator)   // matrix type -> columns
    pointee := make(map[u32]u32, context.temp_allocator)   // pointer type -> type
    inputs := make(map[u32]u32, context.temp_allocator)    // variable -> pointer type
    i := 5
    for i < len(words) {
        count := int(words[i] >> 16)
        op := words[i] & 0xffff
        if count == 0 || i + count > len(words) { break }
        switch {
        case op == OP_DECORATE && count >= 4 && words[i + 2] == DECORATION_LOCATION:
            locations[words[i + 1]] = words[i + 3]
        case op == OP_TYPE_MATRIX && count >= 4:
            columns[words[i + 1]] = words[i + 3]
        case op == OP_TYPE_POINTER && count >= 4:
            pointee[words[i + 1]] = words[i + 3]
        case op == OP_VARIABLE && count >= 4 && words[i + 3] == STORAGE_INPUT:
            inputs[words[i + 2]] = words[i + 1]
        }
        i += count
    }
    for id, ptr in inputs {
        loc, ok := locations[id]
        if !ok { continue } // a built-in
        n := columns[pointee[ptr]] or_else 1
        for c in 0 ..< n { out[loc + c] = true }
    }
}
