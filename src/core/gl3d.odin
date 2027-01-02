package voidengine

// ============================================================================
// gl3d — OpenGL 3.3 core backend for 3D sprite rendering
//
// Renders instanced, lit, normal-mapped billboard sprites into an HDR
// framebuffer, then runs a post chain (bright pass -> separable gaussian
// blur -> tonemap/bloom/vignette composite) to the default framebuffer.
//
// Usage:
//   config.use_opengl = true  (engine_init creates the GL context)
//   r := gl3d_init(width, height)
//   each frame:
//     gl3d_begin_frame(r)
//     gl3d_set_camera(r, &cam); gl3d_set_ambient(r, amb)
//     gl3d_clear_lights(r); gl3d_add_light(r, light); ...
//     gl3d_draw_sprite(r, diffuse_tex, normal_tex, pos, size, opts)  (xN)
//     gl3d_end_frame(r)   // flushes + post-processes to screen
// ============================================================================

import "core:fmt"
import "core:os"
import "core:strings"
import "core:math"
import "core:math/linalg"
import "base:intrinsics"
import "core:image"
import _ "core:image/png"
import gl "vendor:OpenGL"
import SDL "vendor:sdl2"

// Called by engine_init when use_opengl is set.
// Context version found by gl3d_load_gl_procs (3.3 unless the game asked for
// 4.6 with EngineConfig.gl_prefer_46 and the driver gave it).
gl3d_gl_major, gl3d_gl_minor: i32

gl3d_gl_version :: proc() -> (major, minor: i32) { return gl3d_gl_major, gl3d_gl_minor }

// Set from EngineConfig.gl_prefer_46: drivers often hand out 4.6 for a 3.3
// request, so the 4.3+ paths (GLSL 430, compute) stay off unless the game
// asked for them.
gl3d_gl46_opt_in: bool

// Compute shaders and SSBOs (GL 4.3+ and opted in): the clustered lights need them.
gl3d_has_compute :: proc() -> bool {
    return gl3d_gl46_opt_in && (gl3d_gl_major > 4 || (gl3d_gl_major == 4 && gl3d_gl_minor >= 3))
}

gl3d_load_gl_procs :: proc() {
    gl.load_up_to(4, 6, SDL.gl_set_proc_address)
    gl.GetIntegerv(gl.MAJOR_VERSION, &gl3d_gl_major)
    gl.GetIntegerv(gl.MINOR_VERSION, &gl3d_gl_minor)
    if gl3d_gl_major < 3 { gl3d_gl_major, gl3d_gl_minor = 3, 3 }
    report_gpu_from_gl() // GPU line of crash / bug reports (report.odin)
}

GL3D_Renderer :: struct {
    width, height:      i32,
    // split screen (gl3d_split.odin): the view being drawn (x, y from the
    // bottom-left, w, h in internal pixels) and views drawn this frame
    view_on:            bool,
    view_px:            [4]i32,
    views_frame:        int,
    post_w, post_h:     i32,

    // programs
    sprite_prog:        u32,
    bright_prog:        u32,
    blur_prog:          u32,
    composite_prog:     u32,
    mesh_prog:          u32,

    // geometry
    vao:                u32,
    quad_vbo:           u32,
    quad_ebo:           u32,
    inst_vbo:           u32,
    fs_vao:             u32,
    fs_vbo:             u32,
    ubo:                u32,

    // HDR scene target (full res) + depth
    scene_fbo:          u32,
    scene_tex:          u32,
    scene_depth_tex:    u32, // depth texture (read by SSAO in the composite)

    // TAA (high tier): jittered projection, depth reprojection of the
    // previous resolved frame, YCoCg neighbourhood clamp. History ping-pong.
    taa:                bool,
    taa_prog:           u32,
    taa_fbo:            [2]u32,
    taa_tex:            [2]u32,
    taa_cur:            int,
    taa_index:          int,
    taa_valid:          bool,             // history holds a usable previous frame
    taa_prev_vp:        linalg.Matrix4f32, // previous frame, unjittered
    taa_prev_pos:       linalg.Vector3f32,
    taa_blend:          f32,              // weight of the current frame (0.1 default)

    // post targets (half res)
    bright_fbo:         u32,
    bright_tex:         u32,
    blur_fbo:           [2]u32,
    blur_tex:           [2]u32,

    // batch state
    instances:          [dynamic]R3D_Instance,
    cur_diffuse:        u32,
    cur_normal:         u32,
    flat_normal_tex:    u32,

    // scene state
    camera:             R3D_Camera,
    ambient:            linalg.Vector3f32,
    lights:             [dynamic]R3D_Light,

    // post settings
    bloom:              bool,
    bloom_strength:     f32,
    bloom_threshold:    f32,
    exposure:           f32,
    saturation:         f32, // grade: 1 = untouched, 0 = grayscale
    tonemap:            i32, // 0: 1 - exp(-x) (default), 1: ACES fit
    grain:              f32, // grade: film grain amount (0 = off)
    frame_num:          f32, // monotonically increasing; drives grain animation
    vignette:           f32,
    grade:              R3D_Grade, // lift/gamma/gain + split toning (look3d.odin)
    fxaa:               bool,      // edge AA in the composite pass
    ssao_strength:      f32,       // screen-space AO in the composite (0 = off)
    ssao_radius:        f32,       // world metres
    ssao_samples:       i32,
    ssao_half:          bool,      // AO at half resolution (bilateral upsample in the composite)
    ssao_prog:          u32,       // AO pass: RG16F (ao, view depth)
    ssao_blur_prog:     u32,       // separable depth-aware blur of the AO target
    ao_fbo:             [2]u32,
    ao_tex:             [2]u32,
    ao_w, ao_h:         i32,
    ao_built_half:      bool,      // ssao_half the AO targets were made for
    vol_post:           bool,      // this frame's god rays run in the quarter-res pass (set by gl3d_env_update)
    vol_prog:           u32,
    vol_apply_prog:     u32,
    vol_fbo:            u32,
    vol_tex:            u32,       // RGBA16F: rgb in-scatter, a view depth
    vol_w, vol_h:       i32,
    vol_failed:         bool,
    motion_prog:        u32,       // per-object motion vectors for TAA (gl3d_motion.odin)
    motion_fbo:         u32,
    motion_tex:         u32,       // RGBA16F: xy motion (uv), a = 1 where an object wrote motion
    motion_w, motion_h: i32,
    motion_failed:      bool,
    motion_drawn:       bool,      // this frame has object motion
    motion_wind_prog:   u32,       // foliage motion: wind at this and last frame (gl3d_motion_foliage_begin)
    motion_wind_failed: bool,
    contact_strength:   f32,       // screen-space contact shadows toward the sun (0 = off)
    contact_length:     f32,       // world metres
    contact_steps:      i32,

    // sun + shadows
    sun:                R3D_Sun,
    atmosphere:         R3D_Atmosphere,
    shadow_fbo:         u32,
    shadow_tex:         u32,
    shadow_prog:        u32,
    shadow_res:         i32,

    // debug lines
    lines:              [dynamic]R3D_Debug_Vertex,
    line_prog:          u32,
    line_vao:           u32,
    sky_prog:           u32,
    sky_vao:            u32,
    line_vbo:           u32,

    // pixel-perfect present (2D): when present_w/h are set and differ from
    // the internal size, the frame is composited at internal resolution into
    // an LDR target and blitted to the window at the largest integer scale
    // that fits, letterboxed, with nearest sampling (see pixel_fit).
    present_w, present_h: i32,
    ldr_fbo:            u32,
    ldr_tex:            u32,
    present_fit:        Pixel_Fit,

    // UI overlay (gl3d_ui.odin): a ui.odin draw list in internal-resolution
    // pixels, drawn after the composite (so shots include it); cleared each frame.
    ui_cmds:            []Ui_Cmd,
    ui_prog:            u32,
    ui_vao:             u32,
    ui_vbo:             u32,

    // Phase 1 image pipeline (gl3d_post.odin): auto exposure, bloom chain, grade LUT
    post:               GL3D_Post,
    froxel:             GL3D_Froxel, // Phase 3a volumetric fog (gl3d_froxel.odin; GL 4.3+)
    cloud:              GL3D_Clouds, // Phase 3c volumetric clouds (gl3d_clouds.odin)
    ssgi:               GL3D_Ssgi,   // Phase 4b screen-space GI (gl3d_ssgi.odin)
    cine:               GL3D_Cine,   // Phase 5a cinematic post (gl3d_cine.odin; gl3d_set_cinematic)
    hiz:                GL3D_Hiz,     // Phase 8g depth pyramid (gl3d_hiz.odin; gl3d_hiz_enable)
    decals:             GL3D_Decals,  // Phase 7c projected decals (gl3d_decals.odin; gl3d_decals_submit)
    upscale:            GL3D_Upscale, // Phase 5b spatial upscaling (gl3d_upscale.odin; gl3d_set_upscale)
    ui_font_tex:        u32,          // HUD font atlas (gl3d_ui.odin)
    ui_font_version:    u32,
    ui_image_tex:       u32,          // UI image atlas (ui_image.odin)
    ui_image_version:   u32,
    particles:          GL3D_Particles, // 3D particles (gl3d_particles.odin; gl3d_particles_submit)
}

// ----------------------------------------------------------------------------
// Shaders (GLSL 330 core)
// ----------------------------------------------------------------------------

GL3D_SPRITE_VERT :: `#version 330 core
layout(location=0) in vec2 a_corner;   // quad corner, -0.5..0.5
layout(location=1) in vec2 a_uv;
layout(location=2) in vec3 a_origin;
layout(location=3) in vec3 a_right;
layout(location=4) in vec3 a_up;
layout(location=5) in vec3 a_normal;
layout(location=6) in vec4 a_uv_rect;
layout(location=7) in vec4 a_color;
layout(location=8) in vec4 a_params;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

out vec2 v_uv;
out vec3 v_world;
out vec3 v_normal;
out vec3 v_tangent;
out vec4 v_color;
out vec4 v_params;

void main() {
    vec3 world = a_origin + a_right * a_corner.x + a_up * a_corner.y;
    v_world   = world;
    v_uv      = a_uv_rect.xy + a_uv * a_uv_rect.zw;
    v_normal  = a_normal;
    v_tangent = normalize(a_right);
    v_color   = a_color;
    v_params  = a_params;
    gl_Position = u_view_proj * vec4(world, 1.0);
}
`

GL3D_SPRITE_FRAG :: `#version 330 core
in vec2 v_uv;
in vec3 v_world;
in vec3 v_normal;
in vec3 v_tangent;
in vec4 v_color;
in vec4 v_params;

uniform sampler2D u_diffuse;
uniform sampler2D u_normal_map;
uniform int u_use_normal_map;
uniform sampler2D u_shadow_map;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

out vec4 frag_color;

float shadow_factor(vec3 world) {
    if (u_shadow_params.x < 0.5) return 1.0;
    vec4 lp = u_light_view_proj * vec4(world, 1.0);
    vec3 proj = lp.xyz / lp.w;
    vec2 suv = proj.xy * 0.5 + 0.5;
    if (suv.x <= 0.0 || suv.x >= 1.0 || suv.y <= 0.0 || suv.y >= 1.0) return 1.0;
    float current = u_shadow_params.w > 0.5 ? proj.z * 0.5 + 0.5 : proj.z;
    float bias  = u_shadow_params.y;
    float texel = u_shadow_params.z;
    float sum = 0.0;
    for (int x = -1; x <= 1; ++x) {
        for (int y = -1; y <= 1; ++y) {
            float d = texture(u_shadow_map, suv + vec2(x, y) * texel).r;
            sum += (current - bias > d) ? 0.0 : 1.0;
        }
    }
    return sum / 9.0;
}

void main() {
    vec4 tex = texture(u_diffuse, v_uv);
    vec4 base = tex * v_color;
    if (base.a < 0.5) discard;  // alpha cutout: depth-write safe

    // Normal mapping in the sprite's tangent frame.
    vec3 N;
    if (u_use_normal_map == 1) {
        vec3 nm = texture(u_normal_map, v_uv).xyz * 2.0 - 1.0;
        vec3 T  = normalize(v_tangent);
        vec3 Ng = normalize(v_normal);
        vec3 B  = normalize(cross(Ng, T));
        N = normalize(mat3(T, B, Ng) * nm);
    } else {
        N = normalize(v_normal);
    }

    vec3 V = normalize(u_camera_pos.xyz - v_world);
    float spec_strength = v_params.x;
    float shininess     = v_params.y;
    float emissive      = v_params.z;

    vec3 diffuse_acc = u_ambient.rgb;
    vec3 spec_acc    = vec3(0.0);
    int num_lights = int(u_meta.x);
    for (int i = 0; i < num_lights; ++i) {
        vec3  lv     = u_light_pos[i].xyz - v_world;
        float dist   = length(lv);
        vec3  L      = lv / max(dist, 1e-4);
        float radius = max(u_light_pos[i].w, 1e-4);
        float att    = clamp(1.0 - dist / radius, 0.0, 1.0);
        att *= att;
        vec3 lc = u_light_color[i].rgb;
        diffuse_acc += lc * max(dot(N, L), 0.0) * att;
        vec3 H = normalize(L + V);
        spec_acc += lc * pow(max(dot(N, H), 0.0), shininess) * att;
    }

    // sun (directional, shadowed)
    {
        vec3 sunL = normalize(-u_sun_dir.xyz);
        float shadow = shadow_factor(v_world);
        diffuse_acc += u_sun_color.rgb * max(dot(N, sunL), 0.0) * shadow;
        vec3 Hs = normalize(sunL + V);
        spec_acc += u_sun_color.rgb * pow(max(dot(N, Hs), 0.0), shininess) * shadow;
    }
    vec3 lit = base.rgb * diffuse_acc;
    lit += spec_acc * spec_strength;
    lit += base.rgb * emissive;
    // squared-distance fog toward the horizon color
    float fog_dist = length(u_camera_pos.xyz - v_world);
    float fog_f = 1.0 - exp(-u_fog_params.x * u_fog_params.x * fog_dist * fog_dist);
    lit = mix(lit, u_fog_color.rgb, clamp(fog_f, 0.0, 1.0));

    frag_color = vec4(lit, base.a);
}
`

GL3D_SHADOW_VERT :: `#version 330 core
layout(location=0) in vec3 a_pos;
uniform mat4 u_light_vp;
uniform mat4 u_model;
void main() {
    gl_Position = u_light_vp * u_model * vec4(a_pos, 1.0);
}
`

GL3D_SHADOW_FRAG :: `#version 330 core
void main() {}
`

GL3D_LINE_VERT :: `#version 330 core
layout(location=0) in vec3 a_pos;
layout(location=1) in vec4 a_color;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

out vec4 v_color;

void main() {
    v_color = a_color;
    gl_Position = u_view_proj * vec4(a_pos, 1.0);
}
`

GL3D_LINE_FRAG :: `#version 330 core
in vec4 v_color;
out vec4 frag_color;
void main() {
    frag_color = v_color;
}
`

// Fullscreen sky: gradient + sun disc + stars, driven entirely by the Frame
// UBO (sun direction/color + atmosphere). Drawn first each frame with depth
// off; scene geometry renders over it.
GL3D_SKY_VERT :: `#version 330 core
out vec2 v_ndc;
void main() {
    vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
    v_ndc = p;
    gl_Position = vec4(p, 0.0, 1.0);
}
`

GL3D_SKY_FRAG :: `#version 330 core
in vec2 v_ndc;
out vec4 frag_color;
uniform mat4 u_inv_vp;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

void main() {
    vec4 far_pt = u_inv_vp * vec4(v_ndc, 1.0, 1.0);
    vec3 dir = normalize(far_pt.xyz / far_pt.w - u_camera_pos.xyz);
    float elev = dir.y;

    float t = pow(clamp(elev, 0.0, 1.0), 0.55);
    vec3 sky = mix(u_sky_horizon.rgb, u_sky_zenith.rgb, t);
    if (elev < 0.0) {
        sky = mix(u_sky_horizon.rgb, u_fog_color.rgb * 0.4, clamp(-elev * 4.0, 0.0, 1.0));
    }

    // sun disc + halo
    vec3 sun_l = -u_sun_dir.xyz;
    float sd = clamp(dot(dir, sun_l), 0.0, 1.0);
    sky += u_sun_color.rgb * (pow(sd, 900.0) * 2.5 + pow(sd, 20.0) * 0.20 * u_fog_params.y);

    // stars fade in when the sun is down
    float night = 1.0 - clamp(dot(u_sun_color.rgb, vec3(0.333)), 0.0, 1.0);
    if (night > 0.05 && elev > 0.02) {
        vec3 q = floor(dir * 240.0);
        float h = fract(sin(dot(q, vec3(12.9898, 78.233, 37.719))) * 43758.5453);
        sky += vec3(step(0.9986, h)) * night * 0.7;
    }

    frag_color = vec4(sky, 1.0);
}
`

GL3D_POST_VERT :: `#version 330 core
layout(location=0) in vec2 a_pos;
layout(location=1) in vec2 a_uv;
out vec2 v_uv;
void main() {
    v_uv = a_uv;
    gl_Position = vec4(a_pos, 0.0, 1.0);
}
`

GL3D_BRIGHT_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_tex;
uniform float u_threshold;
out vec4 frag_color;
void main() {
    vec3 c = texture(u_tex, v_uv).rgb;
    float br = max(max(c.r, c.g), c.b);
    float k = max(br - u_threshold, 0.0) / max(br, 1e-4);
    frag_color = vec4(c * k, 1.0);
}
`

GL3D_BLUR_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_dir;  // texel-scaled blur direction
out vec4 frag_color;
void main() {
    float w[5] = float[](0.227027, 0.1945946, 0.1216216, 0.054054, 0.016216);
    vec3 c = texture(u_tex, v_uv).rgb * w[0];
    for (int i = 1; i < 5; ++i) {
        c += texture(u_tex, v_uv + u_dir * float(i)).rgb * w[i];
        c += texture(u_tex, v_uv - u_dir * float(i)).rgb * w[i];
    }
    frag_color = vec4(c, 1.0);
}
`

GL3D_COMPOSITE_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_scene;
uniform sampler2D u_bloom;
uniform float u_bloom_enabled;
uniform float u_bloom_strength;
uniform float u_exposure;
uniform float u_vignette;
uniform float u_saturation;
uniform float u_grain;
uniform float u_frame;
uniform int   u_tonemap; // 0: 1 - exp(-x), 1: ACES (Narkowicz fit), 2: AgX, 3: AgX punchy
uniform float u_bloom_mix;  // > 0: multi-level bloom mixed in (u_bloom holds the level sum)
uniform float u_bloom_norm; // 1 / levels
uniform sampler3D u_lut;    // saturation + grade baked (gl3d_post.odin)
uniform float u_lut_on;
uniform vec3  u_lift;
uniform vec3  u_gamma;
uniform vec3  u_gain;
uniform vec3  u_shadow_tint;
uniform vec3  u_highlight_tint;
uniform float u_split_balance;
uniform float u_fxaa;
uniform sampler2D u_depth;
uniform vec4  u_ssao;     // strength (0 = off); AO comes from u_ao
uniform vec2  u_depth_snap; // temporal upscaling: internal size (0 = off)
uniform vec2  u_depth_jit;  // temporal upscaling: this frame's jitter in uv
uniform vec4  u_ssao_cam; // near, far, tan(fov/2), aspect
uniform sampler2D u_ao;   // blurred AO target: r = ao, g = view depth (m)
uniform vec2  u_ao_size;  // AO target size in texels
uniform vec4  u_contact;  // strength, ray length (m), steps, thickness (m)
uniform vec3  u_sun_view; // unit vector toward the sun, view space
uniform vec4  u_lens;     // chromatic aberration (px at the corners), flare strength, cinematic DoF on, -
out vec4 frag_color;
// AgX (Troy Sobotka; minimal fit by Benjamin Wrensch). Mirrored by r3d_agx.
vec3 agx_curve(vec3 x) {
    vec3 x2 = x * x;
    vec3 x4 = x2 * x2;
    return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
}
vec3 agx(vec3 v, bool punchy) {
    const mat3 m = mat3(0.842479062253094, 0.0423282422610123, 0.0423756549057051,
                        0.0784335999999992, 0.878468636469772, 0.0784336,
                        0.0792237451477643, 0.0791661274605434, 0.879142973793104);
    const mat3 mi = mat3(1.19687900512017, -0.0528968517574562, -0.0529716355144438,
                         -0.0980208811401368, 1.15190312990417, -0.0980434501171241,
                         -0.0990297440797205, -0.0989611768448433, 1.15107367264116);
    const float lo = -12.47393, hi = 4.026069;
    v = m * v;
    v = (clamp(log2(max(v, vec3(1e-10))), lo, hi) - lo) / (hi - lo);
    v = agx_curve(v);
    if (punchy) {
        float luma = dot(v, vec3(0.2126, 0.7152, 0.0722));
        v = luma + 1.4 * (pow(max(v, vec3(0.0)), vec3(1.35)) - luma);
    }
    return pow(max(mi * v, vec3(0.0)), vec3(2.2));
}
vec3 ssao_pos(vec2 uv) {
    float d = texture(u_depth, uv).r;
    float n = u_ssao_cam.x, f = u_ssao_cam.y;
    float z = 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
    vec2 ndc = uv * 2.0 - 1.0;
    return vec3(ndc.x * u_ssao_cam.z * u_ssao_cam.w * z, ndc.y * u_ssao_cam.z * z, -z);
}
// Joint bilateral upsample of the (half-resolution) blurred AO: the four
// nearest AO texels weighted bilinearly and by how close their stored view
// depth is to this pixel's, so AO does not bleed across silhouettes.
float ao_upsample(vec2 uv, float z) {
    vec2 pos = uv * u_ao_size - 0.5;
    vec2 base = floor(pos);
    vec2 f = pos - base;
    float sum = 0.0, wsum = 0.0;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            vec2 t = (base + vec2(i, j) + 0.5) / u_ao_size;
            vec2 s = texture(u_ao, t).rg;
            float wb = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y);
            float wd = 1.0 / (1e-3 + abs(s.g - z) / max(z * 0.02, 0.02));
            sum += s.r * wb * wd;
            wsum += wb * wd;
        }
    }
    return wsum > 0.0 ? sum / wsum : 1.0;
}
// Contact shadows: a short screen-space ray from the surface toward the sun
// against the scene depth. Catches the contact the cascades are too coarse
// for (feet on the ground, props on the road, roots, rocks). Applied to the
// lit HDR colour, scaled by how much the surface faces the sun.
// One ray, its steps shifted by jit (0..1 of a step): 0 = open, up to 1 = blocked.
float contact_ray(vec3 start, float jit) {
    int n = int(u_contact.z);
    float tz = u_ssao_cam.z, ta = u_ssao_cam.z * u_ssao_cam.w;
    for (int i = 0; i < 24; i++) {
        if (i >= n) break;
        float t = (float(i) + jit) / float(n) * u_contact.y;
        vec3 Q = start + u_sun_view * t;
        if (-Q.z <= u_ssao_cam.x) break;
        vec2 q = vec2(Q.x / (-Q.z * ta), Q.y / (-Q.z * tz)) * 0.5 + 0.5;
        if (q.x <= 0.0 || q.y <= 0.0 || q.x >= 1.0 || q.y >= 1.0) break;
        float dz = -Q.z - -ssao_pos(q).z;  // > 0: the ray point is behind the visible surface
        if (dz > 0.02 + 0.002 * -Q.z && dz < u_contact.w) return 1.0 - float(i) / float(n) * 0.6;  // softer toward the end of the ray
    }
    return 0.0;
}
float contact_shadow(vec2 uv, vec3 P, vec3 N) {
    if (texture(u_depth, uv).r >= 0.99999 || -P.z > 45.0) return 1.0;
    float ndl = dot(N, u_sun_view);
    if (ndl <= 0.0) return 1.0;
    float jit = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    vec3 start = P + N * (0.015 + 0.0015 * -P.z);
    // This runs after TAA, so nothing averages the jitter. Up close a step covers
    // many pixels and one ray a pixel shows as a dot pattern: take four there,
    // their steps interleaved.
    int rays = -P.z < 4.0 ? 4 : 1;
    float occ = 0.0;
    for (int r = 0; r < 4; r++) {
        if (r >= rays) break;
        occ += contact_ray(start, (float(r) + jit) / float(rays));
    }
    occ /= float(rays);
    float fade = 1.0 - smoothstep(25.0, 45.0, -P.z);
    return 1.0 - u_contact.x * occ * fade * smoothstep(0.0, 0.25, ndl);
}
// FXAA (Lottes' "PC lite" variant) on the HDR scene: edge direction from the
// compressed luma of the four diagonal neighbours, two/four taps along it.
float fx_luma(vec3 c) { float l = dot(c, vec3(0.299, 0.587, 0.114)); return l / (1.0 + l); }
vec3 fxaa(vec2 uv) {
    vec2 px = 1.0 / vec2(textureSize(u_scene, 0));
    vec3 cM = texture(u_scene, uv).rgb;
    float lNW = fx_luma(texture(u_scene, uv + vec2(-1.0, -1.0) * px).rgb);
    float lNE = fx_luma(texture(u_scene, uv + vec2( 1.0, -1.0) * px).rgb);
    float lSW = fx_luma(texture(u_scene, uv + vec2(-1.0,  1.0) * px).rgb);
    float lSE = fx_luma(texture(u_scene, uv + vec2( 1.0,  1.0) * px).rgb);
    float lM = fx_luma(cM);
    float lMin = min(lM, min(min(lNW, lNE), min(lSW, lSE)));
    float lMax = max(lM, max(max(lNW, lNE), max(lSW, lSE)));
    if (lMax - lMin < max(0.0312, lMax * 0.125)) { return cM; }
    vec2 dir = vec2(-((lNW + lNE) - (lSW + lSE)), (lNW + lSW) - (lNE + lSE));
    float reduce = max((lNW + lNE + lSW + lSE) * 0.25 * 0.125, 1.0 / 128.0);
    float rcp = 1.0 / (min(abs(dir.x), abs(dir.y)) + reduce);
    dir = clamp(dir * rcp, vec2(-8.0), vec2(8.0)) * px;
    vec3 a = 0.5 * (texture(u_scene, uv + dir * (1.0 / 3.0 - 0.5)).rgb + texture(u_scene, uv + dir * (2.0 / 3.0 - 0.5)).rgb);
    vec3 b = a * 0.5 + 0.25 * (texture(u_scene, uv - dir * 0.5).rgb + texture(u_scene, uv + dir * 0.5).rgb);
    float lB = fx_luma(b);
    return (lB < lMin || lB > lMax) ? a : b;
}
void main() {
    vec3 c = u_fxaa > 0.5 ? fxaa(v_uv) : texture(u_scene, v_uv).rgb;
    if (u_lens.x > 0.0) {
        // radial chromatic aberration (cinematic post, gl3d_cine.odin)
        vec2 dc = (v_uv - 0.5) * 2.0;
        vec2 off = dc * dot(dc, dc) * 0.5 * u_lens.x / vec2(textureSize(u_scene, 0));
        c = vec3(texture(u_scene, v_uv + off).r, c.g, texture(u_scene, v_uv - off).b);
    }
    // depth of field blurred this pixel: fade the sharp AO and contact shadows with it
    float lens_sharp = u_lens.z > 0.5 ? 1.0 - clamp(texture(u_scene, v_uv).a, 0.0, 1.0) : 1.0;
    vec2 duv = v_uv;
    vec3 P, N;
    if (u_depth_snap.x > 0.0) {
        // temporal upscaling (Phase 5d): this pass runs at the output size
        // but depth is internal and jittered; rebuild at the jittered
        // internal texel so position and depth agree (else contact shadows
        // and AO band where output rows share a depth texel)
        duv = (floor((v_uv + u_depth_jit) * u_depth_snap) + 0.5) / u_depth_snap;
        P = ssao_pos(duv);
        N = normalize(cross(ssao_pos(duv + vec2(1.0 / u_depth_snap.x, 0.0)) - P, ssao_pos(duv + vec2(0.0, 1.0 / u_depth_snap.y)) - P));
    } else {
        P = ssao_pos(v_uv);                      // derivatives in uniform control flow
        N = normalize(cross(dFdx(P), dFdy(P)));
    }
    if (u_ssao.x > 0.0 && texture(u_depth, duv).r < 0.99999) c *= mix(1.0, ao_upsample(duv, -P.z), lens_sharp);
    if (u_contact.x > 0.0) c *= mix(1.0, contact_shadow(duv, P, N), lens_sharp);
    if (u_bloom_enabled > 0.5) {
        if (u_bloom_mix > 0.0) c = mix(c, texture(u_bloom, v_uv).rgb * u_bloom_norm, u_bloom_mix);
        else c += texture(u_bloom, v_uv).rgb * u_bloom_strength;
        if (u_lens.y > 0.0) {
            // lens flare: 4 tinted ghosts mirrored through the centre and a halo
            float bn = u_bloom_mix > 0.0 ? u_bloom_norm : 1.0;
            vec2 g = vec2(1.0) - v_uv;
            vec2 gv = (vec2(0.5) - g) * 0.4;
            vec3 fl = vec3(0.0);
            for (int i = 0; i < 4; i++) {
                vec2 s = g + gv * float(i);
                float w = pow(max(1.0 - length(vec2(0.5) - s) / 0.7071, 0.0), 6.0);
                vec3 tint = i == 0 ? vec3(1.0, 0.8, 0.6) : (i == 1 ? vec3(0.6, 0.8, 1.0) : (i == 2 ? vec3(0.8, 1.0, 0.7) : vec3(1.0, 0.7, 0.9)));
                fl += texture(u_bloom, clamp(s, 0.0, 1.0)).rgb * w * tint;
            }
            vec2 hv = normalize(vec2(0.5) - g + 1e-5) * 0.45;
            float hw = pow(max(1.0 - length(vec2(0.5) - fract(g + hv)) / 0.7071, 0.0), 10.0);
            fl += texture(u_bloom, clamp(g + hv, 0.0, 1.0)).rgb * hw;
            c += fl * bn * u_lens.y * 0.25;
        }
    }
    if (u_tonemap >= 2) {
        c = agx(c * u_exposure, u_tonemap == 3);
    } else if (u_tonemap == 1) {
        vec3 x = c * u_exposure;
        c = clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
    } else {
        c = vec3(1.0) - exp(-c * u_exposure);      // filmic-ish tonemap
    }
    vec2 d = v_uv - 0.5;
    c *= 1.0 - u_vignette * dot(d, d);              // vignette
    if (u_lut_on > 0.5) {
        // saturation + grade from the 32^3 LUT (indexed in a 1/2.2 power encoding)
        vec3 e = pow(clamp(c, 0.0, 1.0), vec3(1.0 / 2.2));
        c = texture(u_lut, e * (31.0 / 32.0) + 0.5 / 32.0).rgb;
    } else {
        float lum = dot(c, vec3(0.299, 0.587, 0.114));  // grade: saturation
        c = mix(vec3(lum), c, u_saturation);
        // grade (mirrored by r3d_grade_apply): split toning, lift/gain, gamma
        float tl = clamp(dot(c, vec3(0.299, 0.587, 0.114)) + u_split_balance, 0.0, 1.0);
        c *= mix(u_shadow_tint, u_highlight_tint, tl * tl * (3.0 - 2.0 * tl));
        c = u_gain * (c + u_lift * (vec3(1.0) - c));
        c = pow(max(c, vec3(0.0)), vec3(1.0) / max(u_gamma, vec3(1e-3)));
    }
    float g = fract(sin(dot(v_uv + fract(u_frame * 0.61803), vec2(12.9898, 78.233))) * 43758.5453);
    c += (g - 0.5) * u_grain;                       // film grain
    c = pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));    // gamma
    frag_color = vec4(c, 1.0);
}
`

// SSAO pass: Scalable AO (McGuire et al. 2012, simplified): view-space
// positions from the depth texture, normal from screen derivatives, a
// golden-angle spiral of taps within a world-space radius. Writes (ao, view
// depth) at full or half resolution; GL3D_SSAO_BLUR_FRAG then smooths the
// interleaved-noise pattern and the composite upsamples it bilaterally.
GL3D_SSAO_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_depth;
uniform vec4  u_ssao;     // strength, radius (m), samples, projection scale (px per m at 1 m)
uniform vec4  u_ssao_cam; // near, far, tan(fov/2), aspect
out vec4 frag_color;
vec3 ssao_pos(vec2 uv) {
    float d = texture(u_depth, uv).r;
    float n = u_ssao_cam.x, f = u_ssao_cam.y;
    float z = 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
    vec2 ndc = uv * 2.0 - 1.0;
    return vec3(ndc.x * u_ssao_cam.z * u_ssao_cam.w * z, ndc.y * u_ssao_cam.z * z, -z);
}
float ssao(vec2 uv, vec3 P, vec3 N) {
    if (texture(u_depth, uv).r >= 0.99999) return 1.0;
    float R = u_ssao.y;
    float ssR = R * u_ssao.w / -P.z;
    // Up close the circle is capped in pixels. The radius has to shrink with it:
    // the estimate below assumes taps spread over all of R, and taps crowded
    // into its middle count the same crevice many times (black halos).
    if (ssR > 120.0) { R *= 120.0 / ssR; ssR = 120.0; }
    if (ssR < 1.5 || -P.z > 80.0) return 1.0;
    vec2 px = 1.0 / vec2(textureSize(u_depth, 0));
    // tap radius in full-resolution pixels; the AO target may be half size
    // interleaved gradient noise (Jimenez 2014): structured, far less visible than white noise
    float phi = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) * 6.2831853;
    int n = int(u_ssao.z);
    float sum = 0.0;
    float R2 = R * R;
    for (int i = 0; i < 32; i++) {
        if (i >= n) break;
        float a = (float(i) + 0.5) / float(n);
        float ang = a * 7.0 * 6.2831853 + phi;
        vec2 suv = uv + vec2(cos(ang), sin(ang)) * (ssR * a) * px;
        vec3 v = ssao_pos(suv) - P;
        float vv = dot(v, v);
        float vn = dot(v, N);
        float fall = max(R2 - vv, 0.0);
        sum += fall * fall * fall * max((vn - (0.01 + 0.0002 * -P.z)) / (0.01 + vv), 0.0);
    }
    float A = max(0.0, 1.0 - sum * u_ssao.x / (R2 * R2 * R2) * (5.0 / float(n)));
    // contact-scale effect: fade out with distance (foliage silhouettes far
    // away would only add speckle; the fog covers that range anyway)
    return mix(A, 1.0, smoothstep(35.0, 80.0, -P.z));
}
void main() {
    // In a half-size target a pixel centre sits exactly on the corner of four
    // depth texels, and which one a nearest lookup returns then depends on
    // rounding: it changes every few rows, the normal built from the depth
    // differences tilts with it, and flat ground gets dark bands. Read the
    // depth at one texel's centre instead, chosen a quarter texel away from
    // the corner, and rebuild the position at that same point.
    vec2 size = vec2(textureSize(u_depth, 0));
    vec2 uv = (floor(v_uv * size - 0.25) + 0.5) / size;
    vec3 P = ssao_pos(uv);
    vec3 N = normalize(cross(dFdx(P), dFdy(P)));
    frag_color = vec4(ssao(uv, P, N), -P.z, 0.0, 1.0);
}
`

// Separable bilateral blur of the AO target: 9 taps along u_dir, Gaussian
// weights times a depth weight (relative view-depth difference), so the AO
// noise averages out within a surface but not across depth edges.
GL3D_SSAO_BLUR_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_ao;
uniform vec2 u_dir; // one texel along the blur axis
out vec4 frag_color;
void main() {
    vec2 c = texture(u_ao, v_uv).rg;
    if (c.g <= 0.0) { frag_color = vec4(c, 0.0, 1.0); return; }
    float sum = c.r, wsum = 1.0;
    for (int i = -4; i <= 4; i++) {
        if (i == 0) continue;
        vec2 s = texture(u_ao, v_uv + u_dir * float(i)).rg;
        float wg = exp(-float(i * i) / 12.5);
        float wd = max(0.0, 1.0 - abs(s.g - c.g) / max(c.g * 0.03, 0.05));
        sum += s.r * wg * wd;
        wsum += wg * wd;
    }
    frag_color = vec4(sum / wsum, c.g, 0.0, 1.0);
}
`

// Adds the quarter-res god rays into the HDR scene target (additive blend)
// before TAA and bloom, like the forward path did: joint bilateral upsample
// of the four nearest texels by their stored view depth.
GL3D_VOL_APPLY_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_vol;   // rgb in-scatter, a view depth
uniform sampler2D u_depth;
uniform vec2 u_vol_size;
uniform vec2 u_near_far;
out vec4 frag_color;
// Bilateral upsample of the quarter-res god rays (same weights as the AO).
vec3 vol_upsample(vec2 uv, float z) {
    vec2 pos = uv * u_vol_size.xy - 0.5;
    vec2 base = floor(pos);
    vec2 f = pos - base;
    vec3 sum = vec3(0.0);
    float wsum = 0.0;
    for (int j = 0; j < 2; j++) {
        for (int i = 0; i < 2; i++) {
            vec4 s = texture(u_vol, (base + vec2(i, j) + 0.5) / u_vol_size.xy);
            float wb = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y);
            float wd = 1.0 / (1e-3 + abs(s.a - z) / max(z * 0.02, 0.02));
            sum += s.rgb * wb * wd;
            wsum += wb * wd;
        }
    }
    return wsum > 0.0 ? sum / wsum : vec3(0.0);
}
void main() {
    float d = texture(u_depth, v_uv).r;
    if (d >= 0.99999) discard;
    float n = u_near_far.x, f = u_near_far.y;
    float z = 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
    frag_color = vec4(vol_upsample(v_uv, z), 0.0);
}
`

// TAA resolve: reproject the previous resolved frame through the depth
// buffer and the camera matrices (static-world motion; moving characters are
// held in by the neighbourhood clamp), clamp it to the current 3x3
// neighbourhood in YCoCg (variance-tightened min/max) and blend. Works on
// range-compressed HDR so bright sun pixels do not dominate.
GL3D_TAA_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_scene;
uniform sampler2D u_history;
uniform sampler2D u_depth;
uniform mat4  u_reproj;   // previous unjittered view-proj * inverse(current jittered view-proj)
uniform float u_valid;
uniform float u_blend;    // weight of the current frame
uniform sampler2D u_motion; // per-object motion (xy uv, a = present); see gl3d_motion.odin
uniform float u_has_motion;
uniform vec2 u_near_far;
uniform float u_upscale;    // 1: resolve at the output size (temporal upscaling, Phase 5d)
uniform vec2 u_jitter_uv;   // this frame's jitter in uv (upscaling: the un-jittered fetch offset)
out vec4 frag_color;
// alpha of the resolved target: linear view depth (metres), read by the
// forward screen-space reflections of the next frame (env_ssr)
float view_depth(float d) {
    if (d >= 0.99999) return 60000.0;
    float n = u_near_far.x, f = u_near_far.y;
    return 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
}
vec3 comp(vec3 c) { return c / (1.0 + max(c.r, max(c.g, c.b))); }
vec3 decomp(vec3 c) { return c / max(1.0 - max(c.r, max(c.g, c.b)), 1e-4); }
vec3 to_ycocg(vec3 c) { return vec3(0.25 * c.r + 0.5 * c.g + 0.25 * c.b, 0.5 * c.r - 0.5 * c.b, -0.25 * c.r + 0.5 * c.g - 0.25 * c.b); }
vec3 from_ycocg(vec3 c) { return vec3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z); }
// 5-tap Catmull-Rom history fetch (bilinear taps at combined weights): keeps
// the history sharp instead of blurring it a little every frame.
vec3 history_catmull_rom(vec2 uv) {
    vec2 size = vec2(textureSize(u_history, 0));
    vec2 pos = uv * size;
    vec2 c = floor(pos - 0.5) + 0.5;
    vec2 f = pos - c;
    vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    vec2 w3 = f * f * (-0.5 + 0.5 * f);
    vec2 w12 = w1 + w2;
    vec2 tc0 = (c - 1.0) / size, tc3 = (c + 2.0) / size, tc12 = (c + w2 / w12) / size;
    vec3 r = texture(u_history, vec2(tc12.x, tc0.y)).rgb * (w12.x * w0.y)
           + texture(u_history, vec2(tc0.x, tc12.y)).rgb * (w0.x * w12.y)
           + texture(u_history, tc12).rgb * (w12.x * w12.y)
           + texture(u_history, vec2(tc3.x, tc12.y)).rgb * (w3.x * w12.y)
           + texture(u_history, vec2(tc12.x, tc3.y)).rgb * (w12.x * w3.y);
    float wsum = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return max(r / max(wsum, 1e-4), vec3(0.0));
}
void main() {
    vec2 px = 1.0 / vec2(textureSize(u_scene, 0));
    // where this output pixel's surface lies in the jittered internal frame
    // (the native resolve keeps v_uv: same as before)
    vec2 t = u_upscale > 0.5 ? v_uv + u_jitter_uv : v_uv;
    vec3 cur = comp(max(texture(u_scene, t).rgb, vec3(0.0)));
    float vz = view_depth(texture(u_depth, t).r);
    if (u_valid < 0.5) { frag_color = vec4(decomp(cur), vz); return; }
    vec3 m1 = vec3(0.0), m2 = vec3(0.0);
    vec3 mn = vec3(1e9), mx = vec3(-1e9);
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            vec3 sy = to_ycocg(comp(max(texture(u_scene, t + vec2(x, y) * px).rgb, vec3(0.0))));
            m1 += sy; m2 += sy * sy;
            mn = min(mn, sy); mx = max(mx, sy);
        }
    }
    m1 /= 9.0;
    vec3 sigma = sqrt(max(m2 / 9.0 - m1 * m1, vec3(0.0)));
    mn = max(mn, m1 - 1.25 * sigma);
    mx = min(mx, m1 + 1.25 * sigma);
    float d = texture(u_depth, t).r;
    vec4 p = u_reproj * vec4(t * 2.0 - 1.0, d * 2.0 - 1.0, 1.0);
    vec2 puv = p.xy / p.w * 0.5 + 0.5;
    if (u_has_motion > 0.5) {
        // moving objects: their own motion instead of the static-world reprojection
        // (max over the 3x3 so the silhouette edge follows the object)
        vec4 best = texture(u_motion, t);
        for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
            vec4 m = texture(u_motion, t + vec2(x, y) * px);
            if (m.a > 0.5 && dot(m.xy, m.xy) > dot(best.xy, best.xy)) best = m;
        }
        if (best.a > 0.5) { puv = v_uv - best.xy; p.w = 1.0; }
    }
    if (p.w <= 0.0 || puv.x < 0.0 || puv.y < 0.0 || puv.x > 1.0 || puv.y > 1.0) {
        frag_color = vec4(decomp(cur), vz); return;
    }
    vec3 hraw = to_ycocg(comp(history_catmull_rom(puv)));
    vec3 hist = clamp(hraw, mn, mx);
    // more of the current frame where the history moved a lot (less smearing)
    float motion = length((puv - v_uv) / px);
    float a = clamp(u_blend + motion * 0.01, u_blend, 0.5);
    if (u_upscale > 0.5) {
        // trust the current frame where an internal sample landed close to
        // this output pixel, the history where none did
        // (that weight beats with the output / internal grid, so where the
        // clamp rejected the history, disocclusions and moving shadow
        // edges, take the current frame evenly instead of in bands)
        vec2 f = fract(t / px) - 0.5;
        float rej = clamp(length(hraw - hist) * 10.0, 0.0, 1.0);
        a = clamp(a * mix(0.5, 1.4, exp(-4.0 * dot(f, f))), 0.04, 0.6);
        a = mix(a, max(a, 0.5), rej);
    }
    vec3 outc = mix(from_ycocg(hist), cur, a);
    vec3 res = decomp(clamp(outc, vec3(0.0), vec3(0.999)));
    if (any(isnan(res))) res = decomp(cur);
    frag_color = vec4(res, vz);
}
`

// ----------------------------------------------------------------------------
// Shader compilation helpers
// ----------------------------------------------------------------------------

@(private)
// On a GL 4.3+ context every "#version 330 core" shader is compiled as GLSL
// 430 with VE_GL43 defined (same code; the env lighting then adds the
// clustered lights from gl3d_lights.odin).
GL3D_GLSL_330 :: "#version 330 core\n"
GL3D_GLSL_430 :: "#version 430 core\n#define VE_GL43 1\n"

gl3d_compile :: proc(src: string, kind: u32) -> (u32, bool) {
    shader := gl.CreateShader(kind)
    src := src
    if gl3d_has_compute() && strings.has_prefix(src, GL3D_GLSL_330) {
        src = strings.concatenate({GL3D_GLSL_430, src[len(GL3D_GLSL_330):]}, context.temp_allocator)
    }
    csrc := strings.clone_to_cstring(src)
    arr := [1]cstring{csrc}
    gl.ShaderSource(shader, 1, &arr[0], nil)
    gl.CompileShader(shader)
    status: i32
    gl.GetShaderiv(shader, gl.COMPILE_STATUS, &status)
    if status == 0 {
        buf: [1024]u8
        n: i32
        gl.GetShaderInfoLog(shader, 1024, &n, &buf[0])
        report_eprintln("gl3d shader compile error:", string(buf[:n]))
        return 0, false
    }
    return shader, true
}

@(private)
gl3d_link :: proc(vs, fs: u32) -> (u32, bool) {
    prog := gl.CreateProgram()
    gl.AttachShader(prog, vs)
    gl.AttachShader(prog, fs)
    gl.LinkProgram(prog)
    status: i32
    gl.GetProgramiv(prog, gl.LINK_STATUS, &status)
    if status == 0 {
        buf: [1024]u8
        n: i32
        gl.GetProgramInfoLog(prog, 1024, &n, &buf[0])
        report_eprintln("gl3d program link error:", string(buf[:n]))
        return 0, false
    }
    gl.DeleteShader(vs)
    gl.DeleteShader(fs)
    return prog, true
}

@(private)
gl3d_build_program :: proc(vert_src, frag_src: string) -> (u32, bool) {
    vs, ok_vs := gl3d_compile(vert_src, gl.VERTEX_SHADER)
    if !ok_vs { return 0, false }
    fs, ok_fs := gl3d_compile(frag_src, gl.FRAGMENT_SHADER)
    if !ok_fs { return 0, false }
    return gl3d_link(vs, fs)
}

// ----------------------------------------------------------------------------
// Init / shutdown
// ----------------------------------------------------------------------------

gl3d_init :: proc(width, height: i32) -> ^GL3D_Renderer {
    r := new(GL3D_Renderer)
    r.atmosphere = r3d_default_atmosphere()
    r.width  = width
    r.height = height
    r.instances = make([dynamic]R3D_Instance)
    r.lights    = make([dynamic]R3D_Light)

    // sensible synthwave defaults
    r.ambient         = {0.10, 0.07, 0.16}
    r.bloom           = true
    r.bloom_strength  = 0.7
    r.bloom_threshold = 1.0
    r.exposure        = 1.1
    r.saturation      = 1.0
    r.grain           = 0
    r.vignette        = 0.35
    r.grade           = r3d_grade_neutral()

    ok: bool
    r.sprite_prog, ok = gl3d_build_program(GL3D_SPRITE_VERT, GL3D_SPRITE_FRAG)
    if !ok { report_eprintln("gl3d: sprite program failed"); return nil }
    r.bright_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_BRIGHT_FRAG)
    if !ok { return nil }
    r.blur_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_BLUR_FRAG)
    if !ok { return nil }
    r.composite_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_COMPOSITE_FRAG)
    if !ok { return nil }
    r.ssao_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_SSAO_FRAG)
    if !ok { return nil }
    r.ssao_blur_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_SSAO_BLUR_FRAG)
    if !ok { return nil }
    if !gl3d_init_mesh_pipeline(r) { return nil }
    r.shadow_prog, ok = gl3d_build_program(GL3D_SHADOW_VERT, GL3D_SHADOW_FRAG)
    if !ok { return nil }
    r.line_prog, ok = gl3d_build_program(GL3D_LINE_VERT, GL3D_LINE_FRAG)
    if !ok { return nil }
    r.sky_prog, ok = gl3d_build_program(GL3D_SKY_VERT, GL3D_SKY_FRAG)
    if !ok { return nil }

    // UBO: frame uniforms at binding point 0 in both sprite programs
    gl.GenBuffers(1, &r.ubo)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferData(gl.UNIFORM_BUFFER, size_of(R3D_Frame_Uniforms), nil, gl.DYNAMIC_DRAW)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, 0, r.ubo)
    block_idx := gl.GetUniformBlockIndex(r.sprite_prog, "Frame")
    if block_idx != gl.INVALID_INDEX {
        gl.UniformBlockBinding(r.sprite_prog, block_idx, 0)
    }
    line_block := gl.GetUniformBlockIndex(r.line_prog, "Frame")
    if line_block != gl.INVALID_INDEX {
        gl.UniformBlockBinding(r.line_prog, line_block, 0)
    }
    sky_block := gl.GetUniformBlockIndex(r.sky_prog, "Frame")
    if sky_block != gl.INVALID_INDEX {
        gl.UniformBlockBinding(r.sky_prog, sky_block, 0)
    }
    gl.GenVertexArrays(1, &r.sky_vao) // dummy VAO for the attribute-less sky draw

    // --- debug line geometry (streaming pos+color pairs) ---
    gl.GenVertexArrays(1, &r.line_vao)
    gl.BindVertexArray(r.line_vao)
    gl.GenBuffers(1, &r.line_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.line_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, 65536 * R3D_DEBUG_VERTEX_STRIDE, nil, gl.STREAM_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 3, gl.FLOAT, false, R3D_DEBUG_VERTEX_STRIDE, offset_of(R3D_Debug_Vertex, pos))
    gl.EnableVertexAttribArray(1)
    gl.VertexAttribPointer(1, 4, gl.FLOAT, false, R3D_DEBUG_VERTEX_STRIDE, offset_of(R3D_Debug_Vertex, color))
    gl.BindVertexArray(0)

    // --- sprite quad geometry (corner + uv interleaved, 4 verts) ---
    // uv y=0 maps to the first uploaded row (top of a PNG), so v is flipped
    // here to keep sprites right-side up. Normal maps generated by our tools
    // share the same convention.
    quad_verts := [?]f32{
        // corner x, corner y, u, v
        -0.5, -0.5, 0, 1,
         0.5, -0.5, 1, 1,
         0.5,  0.5, 1, 0,
        -0.5,  0.5, 0, 0,
    }
    quad_idx := [?]u16{0, 1, 2, 2, 3, 0}

    gl.GenVertexArrays(1, &r.vao)
    gl.BindVertexArray(r.vao)

    gl.GenBuffers(1, &r.quad_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.quad_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, size_of(quad_verts), &quad_verts[0], gl.STATIC_DRAW)

    gl.GenBuffers(1, &r.quad_ebo)
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, r.quad_ebo)
    gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, size_of(quad_idx), &quad_idx[0], gl.STATIC_DRAW)

    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 2, gl.FLOAT, false, 16, 0)
    gl.EnableVertexAttribArray(1)
    gl.VertexAttribPointer(1, 2, gl.FLOAT, false, 16, 8)

    // --- instance buffer (streaming) ---
    gl.GenBuffers(1, &r.inst_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.inst_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, 65536 * R3D_INSTANCE_STRIDE, nil, gl.STREAM_DRAW)

    stride := i32(R3D_INSTANCE_STRIDE)
    inst_attrs := [?]struct{loc: u32, size: i32, offset: uintptr}{
        {2, 3, offset_of(R3D_Instance, origin)},
        {3, 3, offset_of(R3D_Instance, right)},
        {4, 3, offset_of(R3D_Instance, up)},
        {5, 3, offset_of(R3D_Instance, normal)},
        {6, 4, offset_of(R3D_Instance, uv_rect)},
        {7, 4, offset_of(R3D_Instance, color)},
        {8, 4, offset_of(R3D_Instance, params)},
    }
    for a in inst_attrs {
        gl.EnableVertexAttribArray(a.loc)
        gl.VertexAttribPointer(a.loc, a.size, gl.FLOAT, false, stride, a.offset)
        gl.VertexAttribDivisor(a.loc, 1)
    }
    gl.BindVertexArray(0)

    // --- fullscreen triangle list (post passes), NDC positions + uv ---
    fs_verts := [?]f32{
        // x, y, u, v
        -1, -1, 0, 0,
         1, -1, 1, 0,
         1,  1, 1, 1,
        -1, -1, 0, 0,
         1,  1, 1, 1,
        -1,  1, 0, 1,
    }
    gl.GenVertexArrays(1, &r.fs_vao)
    gl.BindVertexArray(r.fs_vao)
    gl.GenBuffers(1, &r.fs_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.fs_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, size_of(fs_verts), &fs_verts[0], gl.STATIC_DRAW)
    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 2, gl.FLOAT, false, 16, 0)
    gl.EnableVertexAttribArray(1)
    gl.VertexAttribPointer(1, 2, gl.FLOAT, false, 16, 8)
    gl.BindVertexArray(0)

    // sampler uniforms are fixed: unit 0 diffuse/scene, unit 1 normal/bloom
    gl.UseProgram(r.sprite_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.sprite_prog, "u_diffuse"), 0)
    gl.Uniform1i(gl.GetUniformLocation(r.sprite_prog, "u_normal_map"), 1)
    gl.UseProgram(r.bright_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.bright_prog, "u_tex"), 0)
    gl.UseProgram(r.blur_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.blur_prog, "u_tex"), 0)
    gl.UseProgram(r.composite_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_scene"), 0)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_bloom"), 1)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_depth"), 2)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_ao"), 3)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_lut"), 4)
    gl.UseProgram(r.ssao_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.ssao_prog, "u_depth"), 0)
    gl.UseProgram(r.ssao_blur_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.ssao_blur_prog, "u_ao"), 0)

    // flat normal map fallback (tangent-space up)
    flat := [?]u8{128, 128, 255, 255}
    gl.GenTextures(1, &r.flat_normal_tex)
    gl.BindTexture(gl.TEXTURE_2D, r.flat_normal_tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, &flat[0])
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)

    // shadow map depth target
    r.shadow_res = 2048
    gl.GenTextures(1, &r.shadow_tex)
    gl.BindTexture(gl.TEXTURE_2D, r.shadow_tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT24, r.shadow_res, r.shadow_res, 0, gl.DEPTH_COMPONENT, gl.FLOAT, nil)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.GenFramebuffers(1, &r.shadow_fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.shadow_fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, r.shadow_tex, 0)
    gl.DrawBuffer(gl.NONE)
    gl.ReadBuffer(gl.NONE)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)

    // shadow map sampler binding is fixed at unit 2 in both lit programs
    gl.UseProgram(r.sprite_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.sprite_prog, "u_shadow_map"), 2)
    gl.UseProgram(r.mesh_prog)
    gl.Uniform1i(gl.GetUniformLocation(r.mesh_prog, "u_shadow_map"), 2)

    gl3d_create_targets(r, width, height)
    return r
}

@(private)
gl3d_make_hdr_target :: proc(w, h: i32) -> (fbo, tex: u32) {
    gl.GenTextures(1, &tex)
    gl.BindTexture(gl.TEXTURE_2D, tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, nil)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.GenFramebuffers(1, &fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    return
}

@(private)
gl3d_create_targets :: proc(r: ^GL3D_Renderer, w, h: i32) {
    r.width, r.height = w, h
    r.post_w  = max(w / 2, 1)
    r.post_h  = max(h / 2, 1)

    // scene target + depth renderbuffer
    if r.scene_fbo != 0 {
        gl.DeleteFramebuffers(1, &r.scene_fbo)
        gl.DeleteTextures(1, &r.scene_tex)
        gl.DeleteTextures(1, &r.scene_depth_tex)
    }
    r.scene_fbo, r.scene_tex = gl3d_make_hdr_target(w, h)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.GenTextures(1, &r.scene_depth_tex)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.TexImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT24, w, h, 0, gl.DEPTH_COMPONENT, gl.UNSIGNED_INT, nil)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, r.scene_depth_tex, 0)
    if gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE {
        report_eprintln("gl3d: scene framebuffer incomplete")
    }
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)

    if r.bright_fbo != 0 {
        gl.DeleteFramebuffers(1, &r.bright_fbo)
        gl.DeleteTextures(1, &r.bright_tex)
        for i in 0 ..< 2 {
            gl.DeleteFramebuffers(1, &r.blur_fbo[i])
            gl.DeleteTextures(1, &r.blur_tex[i])
        }
    }
    r.bright_fbo, r.bright_tex = gl3d_make_hdr_target(r.post_w, r.post_h)
    for i in 0 ..< 2 {
        r.blur_fbo[i], r.blur_tex[i] = gl3d_make_hdr_target(r.post_w, r.post_h)
    }
    gl3d_taa_targets(r)
    gl3d_ao_free(r) // rebuilt at the next frame's size and resolution
    gl3d_vol_free(r)
    gl3d_motion_free_target(r) // it shares the scene depth texture
}

@(private)
gl3d_vol_free :: proc(r: ^GL3D_Renderer) {
    if r.vol_fbo != 0 {
        gl.DeleteFramebuffers(1, &r.vol_fbo)
        gl.DeleteTextures(1, &r.vol_tex)
        r.vol_fbo, r.vol_tex = 0, 0
    }
}

// Build the god-ray program on first use (it needs the env blocks); false if
// it cannot be built, so gl3d_env keeps the forward path.
@(private)
gl3d_vol_ready :: proc(r: ^GL3D_Renderer) -> bool {
    if r.vol_failed { return false }
    if r.vol_prog == 0 {
        ok: bool
        r.vol_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_VOL_FRAG)
        if !ok { report_eprintln("gl3d: god-ray pass failed; per-pixel fallback"); r.vol_failed = true; return false }
        gl3d_env_bind_program(r.vol_prog)
        gl.UseProgram(r.vol_prog)
        gl.Uniform1i(gl.GetUniformLocation(r.vol_prog, "u_depth"), 0)
        r.vol_apply_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_VOL_APPLY_FRAG)
        if !ok { report_eprintln("gl3d: god-ray apply failed; per-pixel fallback"); r.vol_failed = true; return false }
        gl.UseProgram(r.vol_apply_prog)
        gl.Uniform1i(gl.GetUniformLocation(r.vol_apply_prog, "u_vol"), 0)
        gl.Uniform1i(gl.GetUniformLocation(r.vol_apply_prog, "u_depth"), 1)
        gl.UseProgram(0)
    }
    return true
}

// Quarter-resolution god rays into vol_tex. Returns false when off.
@(private)
gl3d_vol_pass :: proc(r: ^GL3D_Renderer) -> bool {
    if !r.vol_post || r.vol_prog == 0 { return false }
    if gl3d_froxel_pass(r) { return true } // froxel fog replaces the march when compute is available
    w, h := max(r.width / 2, 1), max(r.height / 2, 1)
    if r.vol_fbo == 0 || r.vol_w != w || r.vol_h != h {
        gl3d_vol_free(r)
        r.vol_w, r.vol_h = w, h
        r.vol_fbo, r.vol_tex = gl3d_make_hdr_target(w, h)
        gl.BindTexture(gl.TEXTURE_2D, r.vol_tex)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.BindTexture(gl.TEXTURE_2D, 0)
    }
    aspect := gl3d_aspect(r)
    inv := linalg.inverse(r3d_camera_view_proj(&r.camera, aspect, false))
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.vol_fbo)
    gl.Viewport(0, 0, w, h)
    gl.UseProgram(r.vol_prog)
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.vol_prog, "u_inv_vp"), 1, false, &inv[0][0])
    gl.Uniform2f(gl.GetUniformLocation(r.vol_prog, "u_near_far"), r.camera.near_z, r.camera.far_z)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl3d_draw_fullscreen(r)

    // add into the scene target (before TAA and bloom)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.UseProgram(r.vol_apply_prog)
    gl.Uniform2f(gl.GetUniformLocation(r.vol_apply_prog, "u_vol_size"), f32(w), f32(h))
    gl.Uniform2f(gl.GetUniformLocation(r.vol_apply_prog, "u_near_far"), r.camera.near_z, r.camera.far_z)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.vol_tex)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.ONE, gl.ONE)
    gl3d_draw_fullscreen(r)
    gl.Disable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    return true
}

@(private)
gl3d_ao_free :: proc(r: ^GL3D_Renderer) {
    for i in 0 ..< 2 {
        if r.ao_fbo[i] != 0 {
            gl.DeleteFramebuffers(1, &r.ao_fbo[i])
            gl.DeleteTextures(1, &r.ao_tex[i])
            r.ao_fbo[i], r.ao_tex[i] = 0, 0
        }
    }
}

// AO ping-pong targets (RG16F: ao, view depth), at half or full resolution.
@(private)
gl3d_ao_targets :: proc(r: ^GL3D_Renderer) {
    if r.ao_fbo[0] != 0 && r.ao_built_half == r.ssao_half { return }
    gl3d_ao_free(r)
    r.ao_built_half = r.ssao_half
    r.ao_w = r.ssao_half ? max(r.width / 2, 1) : r.width
    r.ao_h = r.ssao_half ? max(r.height / 2, 1) : r.height
    for i in 0 ..< 2 {
        gl.GenTextures(1, &r.ao_tex[i])
        gl.BindTexture(gl.TEXTURE_2D, r.ao_tex[i])
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RG16F, r.ao_w, r.ao_h, 0, gl.RG, gl.FLOAT, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.GenFramebuffers(1, &r.ao_fbo[i])
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.ao_fbo[i])
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, r.ao_tex[i], 0)
    }
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// SSAO + bilateral blur into ao_tex[0]. Returns false when AO is off.
@(private)
gl3d_ssao_pass :: proc(r: ^GL3D_Renderer) -> bool {
    on_cam := r.camera.ortho_height <= 0 && r.camera.fov_y > 0 && r.camera.far_z > r.camera.near_z && r.camera.near_z > 0
    if r.ssao_strength <= 0 || r.ssao_samples <= 0 || !on_cam || r.ssao_prog == 0 { return false }
    gl3d_ao_targets(r)
    tan_half := math.tan(r.camera.fov_y * 0.5)
    gl.Viewport(0, 0, r.ao_w, r.ao_h)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.ao_fbo[0])
    gl.UseProgram(r.ssao_prog)
    // projection scale stays in full-resolution pixels: the taps step in
    // full-resolution texel units of the depth texture
    gl.Uniform4f(gl.GetUniformLocation(r.ssao_prog, "u_ssao"), r.ssao_strength, r.ssao_radius, f32(r.ssao_samples), f32(r.height) / (2 * max(tan_half, 1e-4)))
    gl.Uniform4f(gl.GetUniformLocation(r.ssao_prog, "u_ssao_cam"), r.camera.near_z, r.camera.far_z, tan_half, gl3d_aspect(r))
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl3d_draw_fullscreen(r)
    gl.UseProgram(r.ssao_blur_prog)
    loc := gl.GetUniformLocation(r.ssao_blur_prog, "u_dir")
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.ao_fbo[1])
    gl.Uniform2f(loc, 1 / f32(r.ao_w), 0)
    gl.BindTexture(gl.TEXTURE_2D, r.ao_tex[0])
    gl3d_draw_fullscreen(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.ao_fbo[0])
    gl.Uniform2f(loc, 0, 1 / f32(r.ao_h))
    gl.BindTexture(gl.TEXTURE_2D, r.ao_tex[1])
    gl3d_draw_fullscreen(r)
    return true
}

// (Re)create the TAA history targets when TAA is on; drop them when off.
@(private)
gl3d_taa_targets :: proc(r: ^GL3D_Renderer) {
    for i in 0 ..< 2 {
        if r.taa_fbo[i] != 0 {
            gl.DeleteFramebuffers(1, &r.taa_fbo[i])
            gl.DeleteTextures(1, &r.taa_tex[i])
            r.taa_fbo[i], r.taa_tex[i] = 0, 0
        }
    }
    r.taa_valid = false
    if !r.taa || r.width <= 0 || r.height <= 0 { return }
    w, h := r.width, r.height
    if r.upscale.on && r.upscale.temporal && r.upscale.w > 0 { w, h = r.upscale.w, r.upscale.h } // Phase 5d: output-size history
    for i in 0 ..< 2 {
        r.taa_fbo[i], r.taa_tex[i] = gl3d_make_hdr_target(w, h)
    }
}

// Turn temporal AA on or off (quality tier). Allocates two full-size HDR
// history targets while on.
gl3d_set_taa :: proc(r: ^GL3D_Renderer, on: bool) {
    if r.taa == on { return }
    r.taa = on
    if r.taa_blend <= 0 { r.taa_blend = 0.1 }
    if on && r.taa_prog == 0 {
        ok: bool
        r.taa_prog, ok = gl3d_build_program(GL3D_POST_VERT, GL3D_TAA_FRAG)
        if !ok { report_eprintln("gl3d: TAA program failed; TAA off"); r.taa = false; return }
        gl.UseProgram(r.taa_prog)
        gl.Uniform1i(gl.GetUniformLocation(r.taa_prog, "u_scene"), 0)
        gl.Uniform1i(gl.GetUniformLocation(r.taa_prog, "u_history"), 1)
        gl.Uniform1i(gl.GetUniformLocation(r.taa_prog, "u_depth"), 2)
        gl.Uniform1i(gl.GetUniformLocation(r.taa_prog, "u_motion"), 3)
        gl.UseProgram(0)
    }
    gl3d_taa_targets(r)
}

// Drop the TAA history (call on camera cuts; teleports are also detected).
gl3d_taa_reset :: proc(r: ^GL3D_Renderer) {
    r.taa_valid = false
    r.post.ae_snap = true // a cut: auto exposure adapts instantly too
    r.cloud.valid = false
}

gl3d_resize :: proc(r: ^GL3D_Renderer, w, h: i32) {
    if w <= 0 || h <= 0 { return }
    gl3d_create_targets(r, w, h)
    if r.ldr_fbo != 0 { // internal size changed: rebuild the present target
        gl.DeleteFramebuffers(1, &r.ldr_fbo)
        gl.DeleteTextures(1, &r.ldr_tex)
        r.ldr_fbo, r.ldr_tex = 0, 0
        if r.upscale.on { gl3d_set_upscale(r, r.present_w, r.present_h, r.upscale.sharpness) } else { gl3d_set_present(r, r.present_w, r.present_h) }
    }
}

gl3d_shutdown :: proc(r: ^GL3D_Renderer) {
    if r == nil { return }
    gl3d_prof_destroy()
    gl.DeleteFramebuffers(1, &r.scene_fbo)
    gl.DeleteTextures(1, &r.scene_tex)
    gl.DeleteTextures(1, &r.scene_depth_tex)
    gl.DeleteFramebuffers(1, &r.bright_fbo)
    gl.DeleteTextures(1, &r.bright_tex)
    for i in 0 ..< 2 {
        gl.DeleteFramebuffers(1, &r.blur_fbo[i])
        gl.DeleteTextures(1, &r.blur_tex[i])
        if r.taa_fbo[i] != 0 {
            gl.DeleteFramebuffers(1, &r.taa_fbo[i])
            gl.DeleteTextures(1, &r.taa_tex[i])
        }
    }
    if r.taa_prog != 0 { gl.DeleteProgram(r.taa_prog) }
    gl.DeleteBuffers(1, &r.quad_vbo)
    gl.DeleteBuffers(1, &r.quad_ebo)
    gl.DeleteBuffers(1, &r.inst_vbo)
    gl.DeleteBuffers(1, &r.fs_vbo)
    gl.DeleteBuffers(1, &r.ubo)
    gl.DeleteVertexArrays(1, &r.vao)
    gl.DeleteVertexArrays(1, &r.fs_vao)
    gl.DeleteTextures(1, &r.flat_normal_tex)
    gl.DeleteProgram(r.sprite_prog)
    gl.DeleteProgram(r.bright_prog)
    gl.DeleteProgram(r.blur_prog)
    gl.DeleteProgram(r.composite_prog)
    gl.DeleteProgram(r.ssao_prog)
    gl.DeleteProgram(r.ssao_blur_prog)
    gl3d_ao_free(r)
    gl3d_vol_free(r)
    if r.vol_prog != 0 { gl.DeleteProgram(r.vol_prog) }
    if r.vol_apply_prog != 0 { gl.DeleteProgram(r.vol_apply_prog) }
    gl3d_motion_free_target(r)
    if r.motion_prog != 0 { gl.DeleteProgram(r.motion_prog) }
    if r.motion_wind_prog != 0 { gl.DeleteProgram(r.motion_wind_prog) }
    gl.DeleteProgram(r.mesh_prog)
    gl.DeleteProgram(r.shadow_prog)
    gl.DeleteFramebuffers(1, &r.shadow_fbo)
    gl.DeleteTextures(1, &r.shadow_tex)
    gl.DeleteProgram(r.line_prog)
    gl.DeleteVertexArrays(1, &r.line_vao)
    gl.DeleteProgram(r.sky_prog)
    gl.DeleteVertexArrays(1, &r.sky_vao)
    gl.DeleteBuffers(1, &r.line_vbo)
    if r.ldr_fbo != 0 {
        gl.DeleteFramebuffers(1, &r.ldr_fbo)
        gl.DeleteTextures(1, &r.ldr_tex)
    }
    gl3d_ui_destroy(r)
    gl3d_post_shutdown(r)
    gl3d_froxel_free(r)
    gl3d_clouds_free(r)
    gl3d_decals_free(r)
    gl3d_particles_free(r)
    gl3d_hiz_free(r)
    gl3d_ssgi_free(r)
    gl3d_cine_free(r)
    gl3d_upscale_free(r)
    delete(r.lines)
    delete(r.instances)
    delete(r.lights)
    free(r)
}

// ----------------------------------------------------------------------------
// Textures
// ----------------------------------------------------------------------------

// Upload raw RGBA8 pixels as a texture. repeat enables tiling (for uv_rect
// values > 1); mipmaps are generated for minification quality.
//
// pixel_art = true keeps texels crisp: nearest filtering, no mipmaps, no
// anisotropy (use it for pixel-art sprites, tiles and their normal maps).
//
// srgb = true stores color art as sRGB so the GPU linearizes it before
// lighting (the composite pass re-applies gamma): authored palette colors
// come out as drawn under neutral light. Never use it for normal maps.
gl3d_upload_texture :: proc(pixels: []u8, w, h: i32, repeat := false, pixel_art := false, srgb := false) -> u32 {
    tex: u32
    gl.GenTextures(1, &tex)
    gl.BindTexture(gl.TEXTURE_2D, tex)
    internal: i32 = srgb ? gl.SRGB8_ALPHA8 : gl.RGBA8
    gl.TexImage2D(gl.TEXTURE_2D, 0, internal, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
    if pixel_art {
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        wrap_pa: i32 = repeat ? gl.REPEAT : gl.CLAMP_TO_EDGE
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, wrap_pa)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, wrap_pa)
        return tex
    }
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    wrap: i32 = repeat ? gl.REPEAT : gl.CLAMP_TO_EDGE
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, wrap)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, wrap)
    gl.TexParameterf(gl.TEXTURE_2D, gl.TEXTURE_MAX_ANISOTROPY, 8)
    gl.GenerateMipmap(gl.TEXTURE_2D)
    return tex
}

// BPTC (BC7) needs GL 4.2; RGTC (BC5) is core since 3.0.
gl3d_has_bptc :: proc() -> bool {
    return gl3d_gl_major > 4 || (gl3d_gl_major == 4 && gl3d_gl_minor >= 2)
}

// Upload a block-compressed texture (tex_compress.odin) with its mip chain;
// sampling state as gl3d_upload_texture (trilinear, 8x anisotropy).
gl3d_upload_texture_compressed :: proc(ct: ^R3D_Compressed_Tex, srgb := false, repeat := true) -> u32 {
    if len(ct.levels) == 0 { return 0 }
    internal: u32 = ct.format == .BC5 ? gl.COMPRESSED_RG_RGTC2 : (srgb ? gl.COMPRESSED_SRGB_ALPHA_BPTC_UNORM : gl.COMPRESSED_RGBA_BPTC_UNORM)
    tex: u32
    gl.GenTextures(1, &tex)
    gl.BindTexture(gl.TEXTURE_2D, tex)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, i32(len(ct.levels) - 1))
    for &l, i in ct.levels {
        gl.CompressedTexImage2D(gl.TEXTURE_2D, i32(i), internal, l.w, l.h, 0, i32(len(l.data)), raw_data(l.data))
    }
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    wrap: i32 = repeat ? gl.REPEAT : gl.CLAMP_TO_EDGE
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, wrap)
    gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, wrap)
    gl.TexParameterf(gl.TEXTURE_2D, gl.TEXTURE_MAX_ANISOTROPY, 8)
    return tex
}

// GL_MAX_TEXTURE_SIZE of the current context (2D and array layers).
gl3d_max_texture_size :: proc() -> int {
    v: i32
    gl.GetIntegerv(gl.MAX_TEXTURE_SIZE, &v)
    return int(v)
}

// Load a PNG (or other image format) from disk as an RGBA8 texture.
gl3d_load_texture :: proc(path: string, repeat := false, pixel_art := false, srgb := false) -> (tex: u32, w, h: i32, ok: bool) {
    data, read_ok := asset_read(path, context.allocator)
    if !read_ok {
        report_eprintln("gl3d: cannot read texture file:", path)
        return 0, 0, 0, false
    }
    defer delete(data)

    img, err := image.load_from_bytes(data)
    if err != nil || img == nil {
        report_eprintln("gl3d: cannot decode texture:", path)
        return 0, 0, 0, false
    }
    w = i32(img.width)
    h = i32(img.height)
    // core:image kept pixels in a bytes.Buffer (read via .buf) through Odin
    // dev-2026-10; dev-2026-12 made it a [dynamic]u8. Pick the access at
    // compile time so this builds on both.
    src: []u8
    when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf") {
        src = img.pixels.buf[:]
    } else {
        src = img.pixels[:]
    }

    rgba: []u8
    // The expanded buffer must outlive the upload below, so free it at proc
    // exit: a defer inside the else-if block ran before the upload.
    expanded := false
    defer if expanded { delete(rgba) }
    if img.channels == 4 {
        rgba = src
    } else if img.channels == 3 {
        rgba = make([]u8, w * h * 4)
        expanded = true
        for i in 0 ..< int(w * h) {
            rgba[i * 4 + 0] = src[i * 3 + 0]
            rgba[i * 4 + 1] = src[i * 3 + 1]
            rgba[i * 4 + 2] = src[i * 3 + 2]
            rgba[i * 4 + 3] = 255
        }
    } else {
        report_eprintln("gl3d: unsupported channel count in:", path)
        return 0, 0, 0, false
    }

    tex = gl3d_upload_texture(rgba, w, h, repeat, pixel_art, srgb)
    return tex, w, h, true
}

gl3d_destroy_texture :: proc(tex: u32) {
    t := tex
    gl.DeleteTextures(1, &t)
}

// ----------------------------------------------------------------------------
// Frame API
// ----------------------------------------------------------------------------

gl3d_set_camera :: proc(r: ^GL3D_Renderer, cam: ^R3D_Camera) {
    r.camera = cam^
    r.camera.jitter = r.taa ? r3d_taa_jitter(r.taa_index, r.width, r.height) : {0, 0}
    if r.taa && gl3d_taau_active(r) {
        // more phases to cover each output pixel (about 8 x the area ratio)
        ratio := f32(r.upscale.w * r.upscale.h) / f32(max(r.width * r.height, 1))
        r.camera.jitter = r3d_taa_jitter_phases(r.taa_index, r.width, r.height, min(max(int(math.ceil(8 * ratio)), 8), 32))
    }
}

gl3d_set_ambient :: proc(r: ^GL3D_Renderer, ambient: linalg.Vector3f32) {
    r.ambient = ambient
}

// Set the color grade: saturation (1 = untouched, 0 = grayscale) and film
// grain amount (0 = off, 0.05 = subtle grit).
gl3d_set_grade :: proc(r: ^GL3D_Renderer, saturation, grain: f32) {
    r.saturation = saturation
    r.grain = grain
}

// Set the atmosphere (sky gradient + fog + sun halo) packed into the Frame UBO.
gl3d_set_atmosphere :: proc(r: ^GL3D_Renderer, atmo: R3D_Atmosphere) {
    r.atmosphere = atmo
}

gl3d_clear_lights :: proc(r: ^GL3D_Renderer) {
    clear(&r.lights)
}

gl3d_add_light :: proc(r: ^GL3D_Renderer, light: R3D_Light) {
    if len(r.lights) < R3D_MAX_LIGHTS {
        append(&r.lights, light)
    }
}

// Queue a world-space debug line. Lines are drawn depth-tested at end_frame
// (after all scene geometry) and cleared — re-submit every frame.
gl3d_debug_line :: proc(r: ^GL3D_Renderer, a, b: linalg.Vector3f32, color: linalg.Vector4f32) {
    append(&r.lines, R3D_Debug_Vertex{pos = a, color = color})
    append(&r.lines, R3D_Debug_Vertex{pos = b, color = color})
}

// Convenience: wireframe AABB from min/max corners.
gl3d_debug_aabb :: proc(r: ^GL3D_Renderer, bmin, bmax: linalg.Vector3f32, color: linalg.Vector4f32) {
    c := [8]linalg.Vector3f32{
        {bmin.x, bmin.y, bmin.z}, {bmax.x, bmin.y, bmin.z},
        {bmax.x, bmin.y, bmax.z}, {bmin.x, bmin.y, bmax.z},
        {bmin.x, bmax.y, bmin.z}, {bmax.x, bmax.y, bmin.z},
        {bmax.x, bmax.y, bmax.z}, {bmin.x, bmax.y, bmax.z},
    }
    edges := [12][2]int{
        {0, 1}, {1, 2}, {2, 3}, {3, 0}, // bottom
        {4, 5}, {5, 6}, {6, 7}, {7, 4}, // top
        {0, 4}, {1, 5}, {2, 6}, {3, 7}, // verticals
    }
    for e in edges {
        gl3d_debug_line(r, c[e[0]], c[e[1]], color)
    }
}

// Convenience: RGB axis tripod (x=red, y=green, z=blue).
gl3d_debug_axes :: proc(r: ^GL3D_Renderer, origin: linalg.Vector3f32, size: f32) {
    gl3d_debug_line(r, origin, origin + {size, 0, 0}, {1, 0.2, 0.2, 1})
    gl3d_debug_line(r, origin, origin + {0, size, 0}, {0.2, 1, 0.2, 1})
    gl3d_debug_line(r, origin, origin + {0, 0, size}, {0.3, 0.5, 1, 1})
}

gl3d_begin_frame :: proc(r: ^GL3D_Renderer) {
    r.frame_num += 1
    r.views_frame = 0
    r.view_on = false
    gl3d_prof_shadows_end()
    gl3d_prof_gpu_begin("scene")
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.scene_fbo)
    gl.Viewport(0, 0, r.width, r.height)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthFunc(gl.LESS)
    gl.DepthMask(true)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.Disable(gl.CULL_FACE)
    gl.ClearColor(0.02, 0.01, 0.05, 1.0)
    gl.Clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT)
    clear(&r.instances)
    r.cur_diffuse = 0
    r.cur_normal  = 0

    // sky: fullscreen gradient from the Frame UBO (sun + atmosphere). The UBO
    // still holds last frame's values — upload fresh ones first so the sky
    // matches this frame's sun/fog.
    if r.sky_prog != 0 {
        aspect := gl3d_aspect(r)
        uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
        gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
        gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)

        vp := r3d_camera_view_proj(&r.camera, aspect, false)
        inv := linalg.inverse(vp)
        gl.DepthMask(false)
        gl.Disable(gl.DEPTH_TEST)
        gl.UseProgram(r.sky_prog)
        gl.UniformMatrix4fv(gl.GetUniformLocation(r.sky_prog, "u_inv_vp"), 1, false, &inv[0][0])
        gl.BindVertexArray(r.sky_vao)
        gl.DrawArrays(gl.TRIANGLES, 0, 3)
        gl.BindVertexArray(0)
        gl.Enable(gl.DEPTH_TEST)
        gl.DepthMask(true)
    }
}

// Queue a sprite for rendering. diffuse is required; normal may be 0 (flat).
gl3d_draw_sprite_opts :: proc(
    r:       ^GL3D_Renderer,
    diffuse: u32,
    normal:  u32,
    pos:     linalg.Vector3f32,
    size:    linalg.Vector2f32,
    opts:    R3D_Sprite_Options,
) {
    if diffuse != r.cur_diffuse || normal != r.cur_normal {
        gl3d_flush(r)
        r.cur_diffuse = diffuse
        r.cur_normal  = normal
    }
    append(&r.instances, r3d_make_instance(&r.camera, pos, size, opts))
}

// Queue a sprite with default options.
gl3d_draw_sprite :: proc(r: ^GL3D_Renderer, diffuse: u32, normal: u32, pos: linalg.Vector3f32, size: linalg.Vector2f32) {
    gl3d_draw_sprite_opts(r, diffuse, normal, pos, size, r3d_default_sprite_options())
}

// Draw everything queued so far (called automatically on texture switch and
// at end_frame; call manually to force a batch boundary).
gl3d_flush :: proc(r: ^GL3D_Renderer) {
    if len(r.instances) == 0 || r.cur_diffuse == 0 { return }

    gl.UseProgram(r.sprite_prog)

    // frame uniforms
    aspect := gl3d_aspect(r)
    uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)

    normal_tex := r.cur_normal != 0 ? r.cur_normal : r.flat_normal_tex
    gl.Uniform1i(gl.GetUniformLocation(r.sprite_prog, "u_use_normal_map"), r.cur_normal != 0 ? 1 : 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.cur_diffuse)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, normal_tex)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, r.shadow_tex)
    gl.ActiveTexture(gl.TEXTURE0)

    // stream instances (orphan + upload)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.inst_vbo)
    n := len(r.instances)
    gl.BufferData(gl.ARRAY_BUFFER, n * R3D_INSTANCE_STRIDE, nil, gl.STREAM_DRAW)
    gl.BufferSubData(gl.ARRAY_BUFFER, 0, n * R3D_INSTANCE_STRIDE, raw_data(r.instances))

    gl.BindVertexArray(r.vao)
    gl.DrawElementsInstanced(gl.TRIANGLES, 6, gl.UNSIGNED_SHORT, nil, i32(n))
    gl.BindVertexArray(0)

    clear(&r.instances)
}

@(private)
gl3d_draw_fullscreen :: proc(r: ^GL3D_Renderer) {
    gl.BindVertexArray(r.fs_vao)
    gl.DrawArrays(gl.TRIANGLES, 0, 6)
    gl.BindVertexArray(0)
}

gl3d_end_frame :: proc(r: ^GL3D_Renderer) {
    gl3d_flush(r)
    gl3d_prof_gpu_end() // scene
    gl3d_prof_gpu_begin("post")

    // debug lines: depth-tested, into the scene target before post
    if len(r.lines) > 0 {
        gl.UseProgram(r.line_prog)
        aspect := gl3d_aspect(r)
        uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
        gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
        gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)
        gl.BindBuffer(gl.ARRAY_BUFFER, r.line_vbo)
        n := len(r.lines)
        gl.BufferData(gl.ARRAY_BUFFER, n * R3D_DEBUG_VERTEX_STRIDE, nil, gl.STREAM_DRAW)
        gl.BufferSubData(gl.ARRAY_BUFFER, 0, n * R3D_DEBUG_VERTEX_STRIDE, raw_data(r.lines))
        gl.BindVertexArray(r.line_vao)
        gl.DrawArrays(gl.LINES, 0, i32(n))
        gl.BindVertexArray(0)
        clear(&r.lines)
    }

    split := r.views_frame > 1 // split screen: camera-bound post is off
    if r.views_frame == 0 { // with views, gl3d_view_end drew these per view
        gl3d_decals_draw(r) // Phase 7c: projected decals tint the opaque scene
        gl3d_particles_draw(r) // transparent particles over the opaque scene
        gl3d_hiz_build(r)   // Phase 8g: depth pyramid for next frame's occlusion culling (opt-in)
    }

    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    if !split {
        gl3d_clouds_pass(r)
        gl3d_vol_pass(r)
    }

    // TAA resolve (scene + history -> taa_tex[cur]); later passes read it
    scene_src := r.scene_tex
    taa_ran := false
    if split { r.taa_valid = false } // history is of other cameras: start over after the split
    if r.taa && !split && r.taa_prog != 0 && r.taa_fbo[0] != 0 {
        aspect := gl3d_aspect(r)
        vp_jit := r3d_camera_view_proj(&r.camera, aspect, false)
        unjit := r.camera
        unjit.jitter = {0, 0}
        vp := r3d_camera_view_proj(&unjit, aspect, false)
        // camera cut / teleport: start the history over
        if linalg.length(r.camera.position - r.taa_prev_pos) > 6 { r.taa_valid = false; r.post.ae_snap = true }
        reproj := r.taa_prev_vp * linalg.inverse(vp_jit)
        cur, prev := r.taa_cur, 1 - r.taa_cur
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.taa_fbo[cur])
        taau := gl3d_taau_active(r)
        if taau { gl.Viewport(0, 0, r.upscale.w, r.upscale.h) } else { gl.Viewport(0, 0, r.width, r.height) }
        gl.UseProgram(r.taa_prog)
        gl.Uniform1f(gl.GetUniformLocation(r.taa_prog, "u_upscale"), taau ? 1 : 0)
        gl.Uniform2f(gl.GetUniformLocation(r.taa_prog, "u_jitter_uv"), taau ? r.camera.jitter.x * 0.5 : 0, taau ? r.camera.jitter.y * 0.5 : 0)
        gl.UniformMatrix4fv(gl.GetUniformLocation(r.taa_prog, "u_reproj"), 1, false, &reproj[0][0])
        gl.Uniform1f(gl.GetUniformLocation(r.taa_prog, "u_valid"), r.taa_valid ? 1 : 0)
        gl.Uniform1f(gl.GetUniformLocation(r.taa_prog, "u_blend"), r.taa_blend)
        gl.Uniform2f(gl.GetUniformLocation(r.taa_prog, "u_near_far"), r.camera.near_z, r.camera.far_z)
        gl.ActiveTexture(gl.TEXTURE0)
        gl.BindTexture(gl.TEXTURE_2D, r.scene_tex)
        gl.ActiveTexture(gl.TEXTURE1)
        gl.BindTexture(gl.TEXTURE_2D, r.taa_tex[prev])
        gl.ActiveTexture(gl.TEXTURE2)
        gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
        has_motion := r.motion_drawn && r.motion_tex != 0
        gl.Uniform1f(gl.GetUniformLocation(r.taa_prog, "u_has_motion"), has_motion ? 1 : 0)
        gl.ActiveTexture(gl.TEXTURE3)
        gl.BindTexture(gl.TEXTURE_2D, has_motion ? r.motion_tex : 0)
        gl3d_draw_fullscreen(r)
        gl.ActiveTexture(gl.TEXTURE3)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.ActiveTexture(gl.TEXTURE2)
        gl.BindTexture(gl.TEXTURE_2D, 0)
        gl.ActiveTexture(gl.TEXTURE0)
        scene_src = r.taa_tex[cur]
        r.taa_cur = prev
        r.taa_prev_vp = vp
        r.taa_prev_pos = r.camera.position
        r.taa_valid = true
        r.taa_index += 1
        taa_ran = true
    }
    had_motion := r.motion_drawn && r.motion_tex != 0
    r.motion_drawn = false
    if !split { scene_src = gl3d_cine_pass(r, scene_src, had_motion) } // depth of field, motion blur (cinematics)

    gl3d_auto_exposure(r, scene_src)

    // multi-level bloom (looks with bloom_mix > 0), else the threshold bloom
    src := r.bright_tex
    bloom_norm: f32 = 1
    chain := false
    if r.bloom && r.post.bloom_mix > 0 {
        src, bloom_norm, chain = gl3d_bloom_chain(r, scene_src)
    }
    if !chain {
    // bright pass (scene -> bright, half res)
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.bright_fbo)
    gl.Viewport(0, 0, r.post_w, r.post_h)
    gl.UseProgram(r.bright_prog)
    gl.Uniform1f(gl.GetUniformLocation(r.bright_prog, "u_threshold"), r.bloom_threshold)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, scene_src)
    gl3d_draw_fullscreen(r)

    // separable blur ping-pong (2 iterations)
    src = r.bright_tex
    for i in 0 ..< 4 {
        dst := i % 2
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.blur_fbo[dst])
        gl.UseProgram(r.blur_prog)
        texel_x := 1.0 / f32(r.post_w)
        texel_y := 1.0 / f32(r.post_h)
        if i % 2 == 0 {
            gl.Uniform2f(gl.GetUniformLocation(r.blur_prog, "u_dir"), texel_x * 1.5, 0)
        } else {
            gl.Uniform2f(gl.GetUniformLocation(r.blur_prog, "u_dir"), 0, texel_y * 1.5)
        }
        gl.BindTexture(gl.TEXTURE_2D, src)
        gl3d_draw_fullscreen(r)
        src = r.blur_tex[dst]
    }
    }

    ao_ran := !split && gl3d_ssao_pass(r)

    // composite to screen (or to the LDR target when presenting pixel-perfect)
    presenting := gl3d_presenting(r)
    gl.BindFramebuffer(gl.FRAMEBUFFER, presenting ? r.ldr_fbo : 0)
    gl.Viewport(0, 0, r.width, r.height)
    taau_post := presenting && taa_ran && gl3d_taau_active(r)
    if taau_post {
        // temporal upscaling: post and UI at the output size, straight into the RCAS input
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.upscale.fbo[0])
        gl.Viewport(0, 0, r.upscale.w, r.upscale.h)
    }
    gl.UseProgram(r.composite_prog)
    gl.Uniform2f(gl.GetUniformLocation(r.composite_prog, "u_depth_snap"), taau_post ? f32(r.width) : 0, taau_post ? f32(r.height) : 0)
    gl.Uniform2f(gl.GetUniformLocation(r.composite_prog, "u_depth_jit"), taau_post ? r.camera.jitter.x * 0.5 : 0, taau_post ? r.camera.jitter.y * 0.5 : 0)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_bloom_enabled"), r.bloom ? 1.0 : 0.0)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_bloom_strength"), r.bloom_strength)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_exposure"), r.post.exposure_eff)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_bloom_mix"), chain ? r.post.bloom_mix : 0)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_bloom_norm"), bloom_norm)
    cs := r.cine.settings
    gl.Uniform4f(gl.GetUniformLocation(r.composite_prog, "u_lens"), cs.enabled ? cs.chromatic : 0, cs.enabled ? cs.flare : 0, cs.enabled && cs.focus_distance > 0 ? 1 : 0, 0)
    lut := gl3d_grade_lut(r)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_lut_on"), lut != 0 ? 1 : 0)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_vignette"), r.vignette)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_saturation"), r.saturation)
    gl.Uniform1i(gl.GetUniformLocation(r.composite_prog, "u_tonemap"), r.tonemap)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_grain"), r.grain)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_lift"), r.grade.lift.r, r.grade.lift.g, r.grade.lift.b)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_gamma"), r.grade.gamma.r, r.grade.gamma.g, r.grade.gamma.b)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_gain"), r.grade.gain.r, r.grade.gain.g, r.grade.gain.b)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_shadow_tint"), r.grade.shadow_tint.r, r.grade.shadow_tint.g, r.grade.shadow_tint.b)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_highlight_tint"), r.grade.highlight_tint.r, r.grade.highlight_tint.g, r.grade.highlight_tint.b)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_split_balance"), r.grade.split_balance)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_fxaa"), r.fxaa && !taa_ran ? 1.0 : 0.0)
    ssao_on_cam := r.camera.ortho_height <= 0 && r.camera.fov_y > 0 && r.camera.far_z > r.camera.near_z && r.camera.near_z > 0
    tan_half := math.tan(r.camera.fov_y * 0.5)
    gl.Uniform4f(gl.GetUniformLocation(r.composite_prog, "u_ssao"), ao_ran ? r.ssao_strength : 0, r.ssao_radius, f32(r.ssao_samples), 0)
    gl.Uniform2f(gl.GetUniformLocation(r.composite_prog, "u_ao_size"), f32(r.ao_w), f32(r.ao_h))
    gl.Uniform4f(gl.GetUniformLocation(r.composite_prog, "u_ssao_cam"), r.camera.near_z, r.camera.far_z, tan_half, gl3d_aspect(r))
    contact_on := !split && ssao_on_cam && r.contact_strength > 0 && r.contact_steps > 0 && r.contact_length > 0
    sun_view := r3d_dir_to_view(&r.camera, -r.sun.direction)
    gl.Uniform4f(gl.GetUniformLocation(r.composite_prog, "u_contact"), contact_on ? r.contact_strength : 0, r.contact_length, f32(r.contact_steps), 0.35)
    gl.Uniform3f(gl.GetUniformLocation(r.composite_prog, "u_sun_view"), sun_view.x, sun_view.y, sun_view.z)
    gl.Uniform1f(gl.GetUniformLocation(r.composite_prog, "u_frame"), r.frame_num)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, scene_src)
    gl.ActiveTexture(gl.TEXTURE1)
    gl.BindTexture(gl.TEXTURE_2D, src)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, r.scene_depth_tex)
    gl.ActiveTexture(gl.TEXTURE3)
    gl.BindTexture(gl.TEXTURE_2D, ao_ran ? r.ao_tex[0] : 0)
    gl.ActiveTexture(gl.TEXTURE4)
    gl.BindTexture(gl.TEXTURE_3D, lut)
    gl3d_draw_fullscreen(r)
    gl.ActiveTexture(gl.TEXTURE4)
    gl.BindTexture(gl.TEXTURE_3D, 0)
    gl.ActiveTexture(gl.TEXTURE3)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl3d_prof_gpu_end() // post
    gl3d_prof_gpu_begin("ui")
    gl3d_ui_flush(r) // UI overlay on the composited frame (same target; the profiler overlay on top)
    gl3d_prof_gpu_end()

    if presenting && r.upscale.on {
        gl3d_upscale_present(r)
    } else if presenting {
        fit := r.present_fit
        gl.BindFramebuffer(gl.READ_FRAMEBUFFER, r.ldr_fbo)
        gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, 0)
        gl.Viewport(0, 0, r.present_w, r.present_h)
        gl.ClearColor(0, 0, 0, 1)
        gl.Clear(gl.COLOR_BUFFER_BIT)
        // GL's origin is bottom-left; pixel_fit's y is from the top.
        y0 := r.present_h - fit.y - fit.h
        gl.BlitFramebuffer(0, 0, r.width, r.height,
                           fit.x, y0, fit.x + fit.w, y0 + fit.h,
                           gl.COLOR_BUFFER_BIT, gl.NEAREST)
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    }
    gl3d_prof_frame_end()
}

@(private)
gl3d_presenting :: proc(r: ^GL3D_Renderer) -> bool {
    return r.ldr_fbo != 0 && r.present_w > 0 && r.present_h > 0 &&
           (r.present_w != r.width || r.present_h != r.height)
}

// Present the internal-resolution frame pixel-perfect into a window of
// win_w x win_h: largest integer scale that fits, centered, black bars.
// Call once after gl3d_init and again whenever the window resizes. Pass the
// internal size (or 0, 0) to draw straight to the window again.
gl3d_set_present :: proc(r: ^GL3D_Renderer, win_w, win_h: i32) {
    r.present_w, r.present_h = win_w, win_h
    r.present_fit = pixel_fit(win_w, win_h, r.width, r.height)
    if r.ldr_fbo == 0 {
        gl.GenTextures(1, &r.ldr_tex)
        gl.BindTexture(gl.TEXTURE_2D, r.ldr_tex)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, r.width, r.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.GenFramebuffers(1, &r.ldr_fbo)
        gl.BindFramebuffer(gl.FRAMEBUFFER, r.ldr_fbo)
        gl.FramebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, r.ldr_tex, 0)
        if gl.CheckFramebufferStatus(gl.FRAMEBUFFER) != gl.FRAMEBUFFER_COMPLETE {
            report_eprintln("gl3d: present framebuffer incomplete")
        }
        gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    }
}

// Read the internal-resolution frame (width x height, bottom row first).
// Works with or without pixel-perfect present; call after end_frame.
gl3d_read_internal :: proc(r: ^GL3D_Renderer, pixels: []u8) {
    gl.BindFramebuffer(gl.FRAMEBUFFER, gl3d_presenting(r) ? r.ldr_fbo : 0)
    gl.ReadPixels(0, 0, r.width, r.height, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// Read the back buffer (call between end_frame and the window swap).
// Pixels come out bottom-row first (GL convention); flip if needed.
gl3d_read_screen :: proc(r: ^GL3D_Renderer, pixels: []u8) {
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    gl.ReadPixels(0, 0, r.width, r.height, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(pixels))
}

// ----------------------------------------------------------------------------
// Meshes
// ----------------------------------------------------------------------------

GL3D_MESH_VERT :: `#version 330 core
layout(location=0) in vec3 a_pos;
layout(location=1) in vec3 a_normal;
layout(location=2) in vec2 a_uv;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

uniform mat4 u_model;
uniform vec4 u_color;
uniform vec4 u_params;    // spec_strength, shininess, emissive, -
uniform vec2 u_uv_tiling;

out vec2 v_uv;
out vec3 v_world;
out vec3 v_normal;
out vec4 v_color;
out vec4 v_params;

void main() {
    vec4 world = u_model * vec4(a_pos, 1.0);
    v_world  = world.xyz;
    v_normal = normalize(mat3(u_model) * a_normal);  // ok for rotation/uniform scale
    v_uv     = a_uv * u_uv_tiling;
    v_color  = u_color;
    v_params = u_params;
    gl_Position = u_view_proj * world;
}
`

GL3D_MESH_FRAG :: `#version 330 core
in vec2 v_uv;
in vec3 v_world;
in vec3 v_normal;
in vec4 v_color;
in vec4 v_params;

uniform sampler2D u_diffuse;
uniform int u_has_texture;
uniform sampler2D u_shadow_map;

layout(std140) uniform Frame {
    mat4 u_view_proj;
    mat4 u_light_view_proj;
    vec4 u_camera_pos;
    vec4 u_ambient;
    vec4 u_light_pos[16];
    vec4 u_light_color[16];
    vec4 u_meta;
    vec4 u_sun_dir;
    vec4 u_sun_color;
    vec4 u_shadow_params;
    vec4 u_fog_color;
    vec4 u_fog_params;
    vec4 u_sky_zenith;
    vec4 u_sky_horizon;
};

out vec4 frag_color;

float shadow_factor(vec3 world) {
    if (u_shadow_params.x < 0.5) return 1.0;
    vec4 lp = u_light_view_proj * vec4(world, 1.0);
    vec3 proj = lp.xyz / lp.w;
    vec2 suv = proj.xy * 0.5 + 0.5;
    if (suv.x <= 0.0 || suv.x >= 1.0 || suv.y <= 0.0 || suv.y >= 1.0) return 1.0;
    float current = u_shadow_params.w > 0.5 ? proj.z * 0.5 + 0.5 : proj.z;
    float bias  = u_shadow_params.y;
    float texel = u_shadow_params.z;
    float sum = 0.0;
    for (int x = -1; x <= 1; ++x) {
        for (int y = -1; y <= 1; ++y) {
            float d = texture(u_shadow_map, suv + vec2(x, y) * texel).r;
            sum += (current - bias > d) ? 0.0 : 1.0;
        }
    }
    return sum / 9.0;
}

void main() {
    vec4 base = v_color;
    if (u_has_texture == 1) {
        base *= texture(u_diffuse, v_uv);
    }
    if (base.a < 0.5) discard;

    vec3 N = normalize(v_normal);
    vec3 V = normalize(u_camera_pos.xyz - v_world);
    float spec_strength = v_params.x;
    float shininess     = v_params.y;
    float emissive      = v_params.z;

    vec3 diffuse_acc = u_ambient.rgb;
    vec3 spec_acc    = vec3(0.0);
    int num_lights = int(u_meta.x);
    for (int i = 0; i < num_lights; ++i) {
        vec3  lv     = u_light_pos[i].xyz - v_world;
        float dist   = length(lv);
        vec3  L      = lv / max(dist, 1e-4);
        float radius = max(u_light_pos[i].w, 1e-4);
        float att    = clamp(1.0 - dist / radius, 0.0, 1.0);
        att *= att;
        vec3 lc = u_light_color[i].rgb;
        diffuse_acc += lc * max(dot(N, L), 0.0) * att;
        vec3 H = normalize(L + V);
        spec_acc += lc * pow(max(dot(N, H), 0.0), shininess) * att;
    }

    // sun (directional, shadowed)
    {
        vec3 sunL = normalize(-u_sun_dir.xyz);
        float shadow = shadow_factor(v_world);
        diffuse_acc += u_sun_color.rgb * max(dot(N, sunL), 0.0) * shadow;
        vec3 Hs = normalize(sunL + V);
        spec_acc += u_sun_color.rgb * pow(max(dot(N, Hs), 0.0), shininess) * shadow;
    }
    vec3 lit = base.rgb * diffuse_acc;
    lit += spec_acc * spec_strength;
    lit += base.rgb * emissive;
    // squared-distance fog toward the horizon color
    float fog_dist = length(u_camera_pos.xyz - v_world);
    float fog_f = 1.0 - exp(-u_fog_params.x * u_fog_params.x * fog_dist * fog_dist);
    lit = mix(lit, u_fog_color.rgb, clamp(fog_f, 0.0, 1.0));

    frag_color = vec4(lit, base.a);
}
`

GL3D_Mesh :: struct {
    vao:         u32,
    vbo:         u32,
    ebo:         u32,
    index_count: i32,
}

// Upload mesh data to the GPU. Indices are u32.
gl3d_upload_mesh :: proc(data: ^R3D_Mesh_Data) -> GL3D_Mesh {
    mesh: GL3D_Mesh
    mesh.index_count = i32(len(data.indices))

    gl.GenVertexArrays(1, &mesh.vao)
    gl.BindVertexArray(mesh.vao)

    gl.GenBuffers(1, &mesh.vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, mesh.vbo)
    gl.BufferData(gl.ARRAY_BUFFER, len(data.vertices) * R3D_VERTEX_STRIDE, raw_data(data.vertices), gl.STATIC_DRAW)

    gl.GenBuffers(1, &mesh.ebo)
    gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, mesh.ebo)
    gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, len(data.indices) * size_of(u32), raw_data(data.indices), gl.STATIC_DRAW)

    gl.EnableVertexAttribArray(0)
    gl.VertexAttribPointer(0, 3, gl.FLOAT, false, R3D_VERTEX_STRIDE, offset_of(R3D_Vertex, pos))
    gl.EnableVertexAttribArray(1)
    gl.VertexAttribPointer(1, 3, gl.FLOAT, false, R3D_VERTEX_STRIDE, offset_of(R3D_Vertex, normal))
    gl.EnableVertexAttribArray(2)
    gl.VertexAttribPointer(2, 2, gl.FLOAT, false, R3D_VERTEX_STRIDE, offset_of(R3D_Vertex, uv))
    gl.BindVertexArray(0)
    return mesh
}

gl3d_destroy_mesh :: proc(mesh: ^GL3D_Mesh) {
    gl.DeleteBuffers(1, &mesh.vbo)
    gl.DeleteBuffers(1, &mesh.ebo)
    gl.DeleteVertexArrays(1, &mesh.vao)
    mesh^ = {}
}

// Draw a mesh immediately (depth-tested against sprites; texture may be 0
// for flat color). model is the full model matrix.
gl3d_draw_mesh_opts :: proc(r: ^GL3D_Renderer, mesh: ^GL3D_Mesh, texture: u32, model: linalg.Matrix4f32, opts: R3D_Mesh_Options) {
    if mesh.index_count == 0 { return }
    gl3d_flush(r)  // keep sprite batches in submission order

    gl.UseProgram(r.mesh_prog)

    aspect := gl3d_aspect(r)
    uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)

    m := model
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.mesh_prog, "u_model"), 1, false, &m[0][0])
    color := opts.color
    gl.Uniform4f(gl.GetUniformLocation(r.mesh_prog, "u_color"), color.x, color.y, color.z, color.w)
    gl.Uniform4f(gl.GetUniformLocation(r.mesh_prog, "u_params"), opts.spec_strength, opts.shininess, opts.emissive, 0)
    gl.Uniform2f(gl.GetUniformLocation(r.mesh_prog, "u_uv_tiling"), opts.uv_tiling.x, opts.uv_tiling.y)
    gl.Uniform1i(gl.GetUniformLocation(r.mesh_prog, "u_has_texture"), texture != 0 ? 1 : 0)
    gl.Uniform1i(gl.GetUniformLocation(r.mesh_prog, "u_diffuse"), 0)

    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, texture)
    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, r.shadow_tex)
    gl.ActiveTexture(gl.TEXTURE0)

    gl.BindVertexArray(mesh.vao)
    gl.DrawElements(gl.TRIANGLES, mesh.index_count, gl.UNSIGNED_INT, nil)
    gl.BindVertexArray(0)
}

// Draw a mesh with default options.
gl3d_draw_mesh :: proc(r: ^GL3D_Renderer, mesh: ^GL3D_Mesh, texture: u32, model: linalg.Matrix4f32) {
    gl3d_draw_mesh_opts(r, mesh, texture, model, r3d_default_mesh_options())
}

// ----------------------------------------------------------------------------
// Shadow pass (sun): depth-only rendering of shadow casters from the sun's
// orthographic view. Call BEFORE gl3d_begin_frame; draw casters with
// gl3d_draw_mesh_shadow; then begin the normal frame.
// ----------------------------------------------------------------------------

gl3d_set_sun :: proc(r: ^GL3D_Renderer, sun: R3D_Sun) {
    r.sun = sun
    if r.sun.shadow_bias == 0 { r.sun.shadow_bias = 0.0025 }
    if r.sun.shadow_radius == 0 { r.sun.shadow_radius = 12 }
}

gl3d_shadow_pass_begin :: proc(r: ^GL3D_Renderer, center: linalg.Vector3f32) {
    if !r.sun.enabled || !r.sun.cast_shadows { return }
    gl3d_prof_shadows_begin()
    r3d_sun_view_proj(&r.sun, center, false)
    r.sun.shadow_texel = 1.0 / f32(r.shadow_res)

    gl.BindFramebuffer(gl.FRAMEBUFFER, r.shadow_fbo)
    gl.Viewport(0, 0, r.shadow_res, r.shadow_res)
    gl.Enable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.Clear(gl.DEPTH_BUFFER_BIT)
    gl.Enable(gl.POLYGON_OFFSET_FILL)
    gl.PolygonOffset(2.0, 4.0)
    gl.UseProgram(r.shadow_prog)
    lvp := r.sun.light_view_proj
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.shadow_prog, "u_light_vp"), 1, false, &lvp[0][0])
}

gl3d_draw_mesh_shadow :: proc(r: ^GL3D_Renderer, mesh: ^GL3D_Mesh, model: linalg.Matrix4f32) {
    if !r.sun.enabled || !r.sun.cast_shadows || mesh.index_count == 0 { return }
    m := model
    gl.UniformMatrix4fv(gl.GetUniformLocation(r.shadow_prog, "u_model"), 1, false, &m[0][0])
    gl.BindVertexArray(mesh.vao)
    gl.DrawElements(gl.TRIANGLES, mesh.index_count, gl.UNSIGNED_INT, nil)
    gl.BindVertexArray(0)
}

gl3d_shadow_pass_end :: proc(r: ^GL3D_Renderer) {
    gl.Disable(gl.POLYGON_OFFSET_FILL)
    // gl3d_begin_frame rebinds the scene target, viewport, and state
}

// Debug: read the shadow map depth back (shadow_res^2 floats). Call after
// gl3d_shadow_pass_end. min==1.0 means no casters were recorded.
gl3d_read_shadow_map :: proc(r: ^GL3D_Renderer, pixels: []f32) {
    gl.BindFramebuffer(gl.FRAMEBUFFER, r.shadow_fbo)
    gl.ReadPixels(0, 0, r.shadow_res, r.shadow_res, gl.DEPTH_COMPONENT, gl.FLOAT, raw_data(pixels))
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// Init the mesh program (called from gl3d_init).
@(private)
gl3d_init_mesh_pipeline :: proc(r: ^GL3D_Renderer) -> bool {
    prog, ok := gl3d_build_program(GL3D_MESH_VERT, GL3D_MESH_FRAG)
    if !ok {
        report_eprintln("gl3d: mesh program failed")
        return false
    }
    r.mesh_prog = prog
    block_idx := gl.GetUniformBlockIndex(r.mesh_prog, "Frame")
    if block_idx != gl.INVALID_INDEX {
        gl.UniformBlockBinding(r.mesh_prog, block_idx, 0)
    }
    return true
}
