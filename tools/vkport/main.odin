package main

// Vulkan port helper (docs/VULKAN-PORT.md).
//   vkport --out DIR   write every gl3d program ported to Vulkan GLSL 450
//                      (DIR/<name>.vert|.frag|.comp) plus DIR/report.txt
//   vkport --caps      list the Vulkan devices and what the port is missing
//                      (headless: no window, no surface)
// `make vk-port-check` runs --out and compiles the result with glslc.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import engine "../../src/core"

main :: proc() {
    out_dir := ""
    caps := false
    args := os.args[1:]
    for i := 0; i < len(args); i += 1 {
        switch args[i] {
        case "--out":
            if i + 1 < len(args) { out_dir = args[i + 1]; i += 1 }
        case "--caps":
            caps = true
        case:
            fmt.eprintln("usage: vkport [--out DIR] [--caps]")
            os.exit(2)
        }
    }
    if out_dir == "" && !caps {
        fmt.eprintln("usage: vkport [--out DIR] [--caps]")
        os.exit(2)
    }
    if out_dir != "" { os.exit(dump(out_dir) ? 0 : 1) }
    if caps { os.exit(probe() ? 0 : 1) }
}

dump :: proc(dir: string) -> bool {
    os.make_directory(dir)
    report := strings.builder_make()
    defer strings.builder_destroy(&report)
    ext := [engine.R3D_Shader_Stage]string{.Vertex = "vert", .Fragment = "frag", .Compute = "comp"}
    n, notes := 0, 0
    for s in engine.gl3d_shader_catalog() {
        out, rep := engine.r3d_glsl_vk_port_program(s, context.temp_allocator)
        for src, stage in out {
            if len(src) == 0 { continue }
            path, _ := filepath.join({dir, fmt.tprintf("%s.%s", s.name, ext[stage])}, context.temp_allocator)
            if os.write_entire_file(path, src) != nil {
                fmt.eprintln("vkport: cannot write", path)
                return false
            }
            n += 1
        }
        fmt.sbprintf(&report, "%-20s blocks %d storage %d samplers %d draw %d (%d B) varyings %d attrs %d\n",
            s.name, rep.blocks, rep.storage, rep.samplers, rep.loose, rep.draw_bytes, rep.varyings, rep.attributes)
        for x in rep.notes { fmt.sbprintf(&report, "    note: %s\n", x); notes += 1 }
        free_all(context.temp_allocator)
    }
    fmt.sbprintf(&report, "%d stages, %d notes\n", n, notes)
    rpath, _ := filepath.join({dir, "report.txt"}, context.temp_allocator)
    if os.write_entire_file(rpath, strings.to_string(report)) != nil { return false }
    fmt.printf("vkport: %d stages written to %s (%d notes, see report.txt)\n", n, dir, notes)
    return true
}

probe :: proc() -> bool {
    devs, ok := engine.vk3d_query_caps(context.temp_allocator)
    if !ok {
        fmt.println("vkport: no Vulkan loader or instance")
        return false
    }
    ready := false
    for &d in devs {
        missing, optional := engine.r3d_vk_caps_verdict(&d, context.temp_allocator)
        fmt.printf("%s: Vulkan %d.%d, %s\n", d.device_name, d.api_major, d.api_minor, len(missing) == 0 ? "ready for the port" : "missing required features")
        for m in missing { fmt.println("  missing:", m) }
        for o in optional { fmt.println("  optional, unavailable:", o) }
        if len(missing) == 0 { ready = true }
    }
    return ready
}
