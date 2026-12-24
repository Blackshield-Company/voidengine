package voidengine

// GPU time per pass on Vulkan: a timestamp where each pass ends, read back
// when the frame's slot comes round again (no stall). Off unless asked for.

import "core:fmt"
import vk "vendor:vulkan"

VK3D_GPU_MARKS :: 32

VK3D_Gpu_Time :: struct {
    on:     bool,
    pool:   [VK3D_FRAMES_IN_FLIGHT]vk.QueryPool,
    names:  [VK3D_FRAMES_IN_FLIGHT][VK3D_GPU_MARKS]string, // of the pass ending at each mark
    count:  [VK3D_FRAMES_IN_FLIGHT]int,
    period: f64, // ns per tick
    sum:    map[string]f64, // ms
    order:  [dynamic]string,
    frames: int,
}

// Read the slot's last frame and open this one's. After vk3d_frame_acquire.
@(private)
vk3d_gputime_begin :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer) {
    r, G := w.r, &w.gputime
    if !G.on { return }
    s := r.frame_index
    if G.pool[s] == 0 {
        props: vk.PhysicalDeviceProperties
        vk.GetPhysicalDeviceProperties(r.physical_device, &props)
        G.period = f64(props.limits.timestampPeriod)
        ci := vk.QueryPoolCreateInfo{sType = .QUERY_POOL_CREATE_INFO, queryType = .TIMESTAMP, queryCount = VK3D_GPU_MARKS}
        if vk.CreateQueryPool(r.device, &ci, nil, &G.pool[s]) != .SUCCESS { G.on = false; return }
    } else if n := G.count[s]; n > 1 {
        t: [VK3D_GPU_MARKS]u64
        if vk.GetQueryPoolResults(r.device, G.pool[s], 0, u32(n), size_of(t), &t, size_of(u64), {._64}) == .SUCCESS {
            for i in 1 ..< n {
                name := G.names[s][i]
                if name not_in G.sum { append(&G.order, name) }
                G.sum[name] += f64(t[i] - t[i - 1]) * G.period * 1e-6
            }
            G.frames += 1
        }
    }
    G.count[s] = 0
    vk.CmdResetQueryPool(cmd, G.pool[s], 0, VK3D_GPU_MARKS)
    vk3d_gputime_mark(w, cmd, "")
}

// The pass `name` (a literal) ends here.
@(private)
vk3d_gputime_mark :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, name: string) {
    G := &w.gputime
    s := w.r.frame_index
    if !G.on || G.pool[s] == 0 || G.count[s] >= VK3D_GPU_MARKS { return }
    vk.CmdWriteTimestamp2(cmd, {.ALL_COMMANDS}, G.pool[s], u32(G.count[s]))
    G.names[s][G.count[s]] = name
    G.count[s] += 1
}

// Forget what was measured so far (after a warm-up).
vk3d_gputime_reset :: proc(w: ^VK3D_World) {
    clear(&w.gputime.sum)
    clear(&w.gputime.order)
    w.gputime.frames = 0
}

vk3d_gputime_print :: proc(w: ^VK3D_World) {
    G := &w.gputime
    if G.frames == 0 { return }
    total := 0.0
    for name in G.order { total += G.sum[name] }
    fmt.printfln("vk3d: GPU %.3f ms a frame over %d frames", total / f64(G.frames), G.frames)
    for name in G.order { fmt.printfln("vk3d:   %-12s %.3f ms", name, G.sum[name] / f64(G.frames)) }
}

@(private)
vk3d_gputime_free :: proc(r: ^VK3D_Renderer, G: ^VK3D_Gpu_Time) {
    for p in G.pool { if p != 0 { vk.DestroyQueryPool(r.device, p, nil) } }
    delete(G.sum)
    delete(G.order)
    G^ = {}
}
