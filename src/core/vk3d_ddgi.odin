package voidengine

// Vulkan port, M5: bounce light traced each frame. The probe grid's texture
// (gl3d_probegrid.odin: SH and visibility lobes, six texels a probe) written
// by a compute pass that traces the scene's acceleration structures, in a grid
// that follows the camera, so nothing is baked and the lit shaders read it as
// they read an R3D_Probe_Grid (env_probegrid).
//
//   w.ddgi.on = true // when r.ray_query; replaces a grid set by vk3d_world_set_probe_grid
//
// Every other probe traces VK3D_DDGI_RAYS each frame, the rest the next one, in
// directions turned at random, and blends the result into what it had. A hit is
// lit by the sun (with a shadow ray), its own emission and last frame's grid, so light goes on
// bouncing; a miss sees the sky ambient. Lamps do not light the hits, and skinned
// meshes and cut-out leaves are not seen. Outside the grid the sky ambient stays.

import "core:math/linalg"
import vk "vendor:vulkan"

VK3D_DDGI_RAYS :: 64
VK3D_DDGI_RES  :: [3]int{32, 8, 32}

VK3D_Ddgi :: struct {
    on:       bool,
    strength: f32, // 0: 1
    spacing:  f32, // metres between probes (0: 2)
    images:   [2]VK3D_Image, // this frame's and the last one's, in turns
    cur:      int,
    cell:     [3]int, // of probe (0, 0, 0), in spacings from the world's origin
    used:     f32,    // the spacing the images hold
    age:      int,    // frames blended so far (0: no history)
    seq:      u32,
    sky:      GL3D_Env_Uniforms, // the environment of the last trace
    prog:     ^VK3D_Program,
    failed:   bool,
}

@(private)
vk3d_ddgi_free :: proc(r: ^VK3D_Renderer, G: ^VK3D_Ddgi) {
    vk3d_program_destroy(r, G.prog)
    for &i in G.images { vk3d_image_destroy(r, &i) }
    G^ = {}
}

// Whether bounce light is traced this frame. Creates the program and the
// images on first use; the program then shades with the environment.
@(private)
vk3d_ddgi_on :: proc(w: ^VK3D_World) -> bool {
    r, G := w.r, &w.ddgi
    if !G.on || G.failed || w.rt.failed || !r.ray_query { G.age = 0; return false }
    if G.prog != nil { return true }
    G.prog = vk3d_program_create(r, {name = "ddgi", comp = DDGI_COMP, rt = {.Gi}})
    ok := G.prog != nil
    for &i in G.images {
        made: bool
        i, made = vk3d_image_create(r, u32(VK3D_DDGI_RES.x * GL3D_PROBEGRID_TEXELS), u32(VK3D_DDGI_RES.y * VK3D_DDGI_RES.z), 1, .R16G16B16A16_SFLOAT, {.STORAGE, .SAMPLED, .TRANSFER_SRC})
        ok &&= made
    }
    if !ok {
        report_eprintln("vk3d: traced bounce light failed to start; off")
        vk3d_ddgi_free(r, G)
        G.on, G.failed = true, true
    }
    return ok
}

// Trace this frame's probes and give the Env block and the lit programs their
// grid. After vk3d_rt_update, before the block goes up.
@(private)
vk3d_ddgi_update :: proc(w: ^VK3D_World, cmd: vk.CommandBuffer, frame: VK3D_Block_Bind, u: ^GL3D_Env_Uniforms, lit: []^VK3D_Program) {
    r, G := w.r, &w.ddgi
    if !w.rt.ready { G.age = 0; return }
    res, sp := VK3D_DDGI_RES, G.spacing > 0 ? G.spacing : 2
    // the camera in the middle, a little below it in height; whole cells, so a
    // probe stays where it is
    c := w.camera.position / sp
    cell := [3]int{int(linalg.floor(c.x)) - res.x / 2 + 1, int(linalg.floor(c.y)) - res.y / 2 + 1, int(linalg.floor(c.z)) - res.z / 2 + 1}
    if sp != G.used { G.age = 0 }
    shift := cell - G.cell
    origin := [3]f32{f32(cell.x), f32(cell.y), f32(cell.z)} * sp
    old := &G.images[G.cur]
    dst := &G.images[1 - G.cur]
    nearest := vk3d_sampler(r, vk3d_sampler_desc_nearest())
    grid :: proc(u: ^GL3D_Env_Uniforms, G: ^VK3D_Ddgi, origin: [3]f32, sp: f32) {
        res := VK3D_DDGI_RES
        u.pg_origin = {origin.x, origin.y, origin.z, sp}
        u.pg_res = {f32(res.x), f32(res.y), f32(res.z), 1}
        u.pg_p = {0.25 * sp, G.strength > 0 ? G.strength : 1, 3 * sp, 1}
    }

    // the probes' own hits are lit by last frame's grid, where that was
    before := u^
    G.sky = u^
    before.pg_res.w = 0
    if G.age > 0 { grid(&before, G, origin - [3]f32{f32(shift.x), f32(shift.y), f32(shift.z)} * sp, sp) }
    env, pushed := vk3d_block_push(r, "Env", &before, size_of(before))
    if !pushed { G.age = 0; return }
    p := G.prog
    vk3d_program_set(p, "u_origin", origin)
    vk3d_program_set(p, "u_spacing", sp)
    ires, ishift := [3]i32{i32(res.x), i32(res.y), i32(res.z)}, [3]i32{i32(shift.x), i32(shift.y), i32(shift.z)}
    vk3d_program_set_raw(p, "u_res", "ivec3", &ires, size_of(ires))
    vk3d_program_set_raw(p, "u_shift", "ivec3", &ishift, size_of(ishift))
    vk3d_program_set(p, "u_history", G.age > 0 ? 1 - max(1 / f32((G.age + 1) / 2 + 1), 0.06) : f32(0))
    vk3d_program_set(p, "u_seq", i32(G.seq))
    vk3d_program_texture(p, "u_pgrid", G.age > 0 ? old.view : 0, nearest)
    vk3d_transition(cmd, dst.image, &dst.layout, .GENERAL, discard = true)
    vk3d_program_image(p, "u_dst", dst.view)
    if w.lights.culled == 0 {
        vk3d_program_storage(p, "VeLights", r.prog.zero, 0, VK3D_ZERO_BYTES)
        vk3d_program_storage(p, "VeGrid", r.prog.zero, 0, VK3D_ZERO_BYTES)
    }
    blocks := [2]VK3D_Block_Bind{frame, env}
    done := vk3d_program_dispatch(r, cmd, p, blocks[:], u32(res.x * res.y * res.z), 1, 1)
    vk3d_transition(cmd, dst.image, &dst.layout, .SHADER_READ_ONLY_OPTIMAL)
    if !done { G.age = 0; return }
    G.cur, G.cell, G.used = 1 - G.cur, cell, sp
    G.age += 1
    G.seq += 1
    grid(u, G, origin, sp)
    for lp in lit { if lp != p { vk3d_program_texture(lp, "u_pgrid", dst.view, nearest) } }
}

// The light the last frame's probes were traced under, for the CPU tracer
// (albedo is left to the caller).
vk3d_ddgi_bake_env :: proc(w: ^VK3D_World) -> (env: R3D_Bake_Env) {
    u, f := &w.ddgi.sky, r3d_make_frame_uniforms(&w.camera, 1, false, w.ambient, nil, &w.sun, &w.atmosphere)
    env.sun_dir, env.sun_color = f.sun_dir.xyz, f.sun_color.rgb
    env.amb_up = (u.sky_horizon.rgb + u.sky_zenith.rgb) * 0.5 * u.sky_horizon.w + f.ambient.rgb
    env.amb_down = u.sky_ground.rgb * u.sky_ground.w + f.sun_color.rgb * u.sky_ground.w * 0.08 + f.ambient.rgb
    return
}

// Read the traced grid back into g (made here; the caller destroys it), as the
// CPU has one: r3d_probegrid_eval then gives the light at a point. Waits for the GPU.
vk3d_ddgi_read :: proc(w: ^VK3D_World, g: ^R3D_Probe_Grid) -> bool {
    r, G := w.r, &w.ddgi
    if G.age == 0 { return false }
    res, sp := VK3D_DDGI_RES, G.used
    lo := [3]f32{f32(G.cell.x), f32(G.cell.y), f32(G.cell.z)} * sp
    r3d_probegrid_init(g, lo, lo + [3]f32{f32(res.x - 1), f32(res.y - 1), f32(res.z - 1)} * sp, sp)
    if g.res != res { return false }
    W, H := res.x * GL3D_PROBEGRID_TEXELS, res.y * res.z
    bytes := vk.DeviceSize(W * H * 8)
    buf, memory := vk3d_create_buffer(r, bytes, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
    defer { vk.DestroyBuffer(r.device, buf, nil); vk.FreeMemory(r.device, memory, nil) }
    vk.DeviceWaitIdle(r.device)
    img := &G.images[G.cur]
    cmd := vk3d_begin_one_shot(r)
    vk3d_transition(cmd, img.image, &img.layout, .TRANSFER_SRC_OPTIMAL)
    region := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {width = u32(W), height = u32(H), depth = 1}}
    vk.CmdCopyImageToBuffer(cmd, img.image, .TRANSFER_SRC_OPTIMAL, buf, 1, &region)
    vk3d_transition(cmd, img.image, &img.layout, .SHADER_READ_ONLY_OPTIMAL)
    vk3d_end_one_shot(r, cmd)
    p: rawptr
    if vk.MapMemory(r.device, memory, 0, bytes, {}, &p) != .SUCCESS { return false }
    defer vk.UnmapMemory(r.device, memory)
    t := ([^][4]f16)(p)
    for id in 0 ..< r3d_probegrid_count(g) {
        c := r3d_probegrid_cell(g, id)
        at := t[(c.z * res.y + c.y) * W + c.x * GL3D_PROBEGRID_TEXELS:]
        pr := &g.probes[id]
        for ch in 0 ..< 3 { for k in 0 ..< 4 { pr.sh[ch][k] = f32(at[ch][k]) } }
        for a in 0 ..< 3 {
            pr.vis[a * 2] = {f32(at[3 + a].x), f32(at[3 + a].y)}
            pr.vis[a * 2 + 1] = {f32(at[3 + a].z), f32(at[3 + a].w)}
        }
        g.state[id] = R3D_PROBE_HAS_DATA | R3D_PROBE_TRACED | (at[0].x < 0 ? R3D_PROBE_INSIDE : 0)
    }
    return true
}

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
DDGI_COMP :: "#version 460 core\n#define VE_GL43 1\n#define gl_FragCoord vec4(0.0)\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
layout(local_size_x = 64) in; // one group a probe, one ray an invocation
layout(rgba16f, binding = 0) uniform writeonly image2D u_dst;
uniform vec3  u_origin;
uniform float u_spacing;
uniform ivec3 u_res;
uniform ivec3 u_shift;   // cells the grid moved since the last frame
uniform float u_history; // share of the last frame's value kept
uniform int   u_seq;
#ifdef VE_RT_HIT
const int RAYS = 64;
shared vec4 g_ray[RAYS]; // radiance, distance (negative: a back face)
uint g_rng;
float rnd() { // PCG
    g_rng = g_rng * 747796405u + 2891336453u;
    uint h = ((g_rng >> ((g_rng >> 28u) + 4u)) ^ g_rng) * 277803737u;
    return float(((h >> 22u) ^ h) >> 8u) / 16777216.0;
}
vec3 ray_dir(int i, vec4 qt) {
    float y = 1.0 - (2.0 * float(i) + 1.0) / float(RAYS), a = 2.3999632 * float(i);
    vec3 d = vec3(cos(a), 0.0, sin(a)) * sqrt(max(1.0 - y * y, 0.0)) + vec3(0.0, y, 0.0);
    return d + 2.0 * cross(qt.xyz, cross(qt.xyz, d) + qt.w * d);
}
void main() {
    int id = int(gl_WorkGroupID.x);
    ivec3 q = ivec3(id % u_res.x, (id / u_res.x) % u_res.y, id / (u_res.x * u_res.y));
    ivec2 to = ivec2(q.x * 6, q.z * u_res.y + q.y);
    // what this probe had, wherever the grid was; a new one or one inside something has nothing
    ivec3 oq = q + u_shift;
    ivec2 at = ivec2(oq.x * 6, oq.z * u_res.y + oq.y);
    bool in_range = u_history > 0.0 && all(greaterThanEqual(oq, ivec3(0))) && all(lessThan(oq, u_res));
    bool known = in_range && texelFetch(u_pgrid, at, 0).x >= 0.0;
    ivec3 wc = ivec3(floor(u_origin / u_spacing + 0.5)) + q;
    if (in_range && ((wc.x + wc.y + wc.z + u_seq) & 1) != 0) { // half of them each frame, by world cell: carry this one over
        if (gl_LocalInvocationID.x == 0u) for (int k = 0; k < 6; k++) imageStore(u_dst, to + ivec2(k, 0), texelFetch(u_pgrid, at + ivec2(k, 0), 0));
        return;
    }
    vec3 p = u_origin + vec3(q) * u_spacing;
    g_rng = uint(id) * 1973u + uint(u_seq) * 9277u + 26699u;
    rnd();
    // a random turn of the ray set
    float u1 = rnd(), t2 = 6.2831853 * rnd(), t3 = 6.2831853 * rnd();
    vec4 qt = vec4(sqrt(1.0 - u1) * vec2(sin(t2), cos(t2)), sqrt(u1) * vec2(sin(t3), cos(t3)));
    vec3 sky = mix(e_sky_horizon.rgb, e_sky_zenith.rgb, 0.5) * e_sky_horizon.w + u_ambient.rgb;
    vec3 gnd = e_sky_ground.rgb * e_sky_ground.w + u_sun_color.rgb * e_sky_ground.w * 0.08 + u_ambient.rgb;
    float maxd = 2.0 * u_spacing;
    {
        vec3 d = ray_dir(int(gl_LocalInvocationID.x), qt);
        vec4 res;
        RtHit h;
        if (!env_rt_hit(p, d, 13u, 0u, 200.0, h)) {
            // the sky ambient as the lit shaders have it: this comes out as their hemisphere
            res = vec4(max((sky + gnd) * 0.5 + (sky - gnd) * 0.75 * d.y, vec3(0.0)), maxd);
            if (e_ibl.x > 0.5) res.rgb = mix(res.rgb, textureLod(u_ibl, d, e_ibl.w).rgb * e_ibl.z + u_ambient.rgb, e_ibl.y);
        } else if (h.back) {
            res = vec4(0.0, 0.0, 0.0, -max(min(h.t, maxd) * 0.2, 1e-4)); // likely inside something: shorten what it sees
        } else {
            res = vec4(min(env_rt_shade(h), vec3(20.0)), min(h.t, maxd));
        }
        g_ray[gl_LocalInvocationID.x] = res;
    }
    memoryBarrierShared();
    barrier();
    if (gl_LocalInvocationID.x != 0u) return;
    vec4 sh[3] = vec4[3](vec4(0.0), vec4(0.0), vec4(0.0));
    vec3 wp = vec3(0.0), wn = vec3(0.0); // lobe weights: +axes, -axes
    vec3 mp = vec3(0.0), mn = vec3(0.0), sp = vec3(0.0), sn = vec3(0.0);
    float back = 0.0;
    for (int i = 0; i < RAYS; i++) {
        vec3 d = ray_dir(i, qt), rad = g_ray[i].rgb;
        float dist = abs(g_ray[i].a);
        if (g_ray[i].a < 0.0) back += 1.0;
        vec4 b = vec4(0.282095, 0.488603 * d) * (12.5663706 / float(RAYS));
        sh[0] += rad.r * b; sh[1] += rad.g * b; sh[2] += rad.b * b;
        vec3 w2 = d * d, w4 = w2 * w2;
        vec3 pos = w4 * step(vec3(0.0), d), neg = w4 - pos;
        wp += pos; mp += pos * dist; sp += pos * dist * dist;
        wn += neg; mn += neg * dist; sn += neg * dist * dist;
    }
    mp /= max(wp, vec3(1e-6)); sp /= max(wp, vec3(1e-6));
    mn /= max(wn, vec3(1e-6)); sn /= max(wn, vec3(1e-6));
    vec4 o[6];
    o[0] = sh[0]; o[1] = sh[1]; o[2] = sh[2];
    for (int k = 0; k < 3; k++) o[3 + k] = vec4(mp[k], sp[k], mn[k], sn[k]);
    if (known) { for (int k = 0; k < 6; k++) o[k] = mix(o[k], texelFetch(u_pgrid, at + ivec2(k, 0), 0), u_history); }
    o[0].x = back > 0.25 * float(RAYS) ? -1.0 : max(o[0].x, 0.0); // inside geometry: never used
    for (int k = 0; k < 6; k++) imageStore(u_dst, to + ivec2(k, 0), o[k]);
}
#else
void main() { imageStore(u_dst, ivec2(gl_GlobalInvocationID.xy), vec4(0.0)); }
#endif
`
