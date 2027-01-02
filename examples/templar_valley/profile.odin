package templar_valley

// --profile (with --bench or --bench-onfoot): per-section frame cost of
// draw_world. Each mark calls glFinish first, so a section's time is its CPU
// submission plus the GPU work it queued. The finishes serialise CPU and GPU,
// so the profiled frame total is higher than an unprofiled bench; use it to
// rank sections, and the plain bench for frame numbers. --profile-cpu skips
// the finishes: CPU submission per section only (driver stalls included).

import "core:fmt"
import "core:strings"
import "core:time"
import gl "vendor:OpenGL"

Prof_Section :: enum {
    Gather,     // grass streaming + camera culling of props/grass
    Shadow_Prep, // cascade fit + mantle sim/upload
    Shadow,     // 3 cascades: terrain, props, characters
    Terrain_Lod, // terrain LOD/cull update
    Prepass,    // depth pre-pass of the props and grass (sky before it)
    Terrain,    // terrain (sky too without the pre-pass)
    Props,      // instanced props and grass
    Characters, // horse, rider, mantle, faded props
    Post,       // end_frame: TAA, bloom, composite
}

Prof :: struct {
    on:     bool,
    cpu:    bool, // no glFinish between sections
    last:   time.Tick,
    sum:    [Prof_Section]f64,
    frames: int,
}

prof_begin :: proc(p: ^Prof) {
    if !p.on { return }
    if !p.cpu { gl.Finish() }
    p.last = time.tick_now()
}

prof_mark :: proc(p: ^Prof, s: Prof_Section) {
    if !p.on { return }
    if !p.cpu { gl.Finish() }
    now := time.tick_now()
    p.sum[s] += time.duration_milliseconds(time.tick_diff(p.last, now))
    p.last = now
    if s == .Post { p.frames += 1 }
}

prof_print :: proc(p: ^Prof, label: string) {
    if !p.on || p.frames == 0 { return }
    sb := strings.builder_make(context.temp_allocator)
    total: f64
    for s in Prof_Section {
        ms := p.sum[s] / f64(p.frames)
        total += ms
        fmt.sbprintf(&sb, " %v=%.2f", s, ms)
    }
    fmt.printfln("PROFILE%s %s frames=%d%s total=%.2f", p.cpu ? "_CPU" : "", label, p.frames, strings.to_string(sb), total)
}
