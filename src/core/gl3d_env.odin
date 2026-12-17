package voidengine

// ============================================================================
// gl3d_env — outdoor environment for the GL 3D path: cascaded sun shadows
// (csm3d.odin), an analytic sky, height fog with aerial perspective that
// fades into the sky colour at the horizon, and the shared GLSL lighting
// code used by gl3d_terrain and gl3d_pbr when an environment is bound.
//
// Bindings: UBO "Env" at binding 2, the cascade depth array at texture unit 6.
// Frame order:
//   gl3d_env_update(r, env, &csm, &cam)          // matrices + UBO
//   for c in 0..<3 { gl3d_env_shadow_begin(env, c); draw casters with
//                    env.csm.light_vp[c]; }  gl3d_env_shadow_end(r)
//   gl3d_begin_frame(r); gl3d_env_draw_sky(r, env); draw scene; gl3d_end_frame(r)
// ============================================================================

import "core:fmt"
import "core:math/linalg"
import gl "vendor:OpenGL"

GL3D_ENV_BINDING :: 2
GL3D_ENV_CSM_UNIT :: 6
GL3D_ENV_SSR_UNIT :: 14 // last frame's TAA resolve for the forward screen-space reflections
GL3D_ENV_CSM_RAW_UNIT :: 7 // same cascade array through a no-compare sampler (PCSS blocker search)
GL3D_ENV_HIZ_UNIT :: 21    // the Hi-Z pyramid for the screen-space reflection march

// Artist-facing environment settings (all linear colours).
R3D_Env_Settings :: struct {
    sky_zenith:      linalg.Vector3f32,
    sky_horizon:     linalg.Vector3f32,
    sky_ground:      linalg.Vector3f32,
    sky_curve:       f32, // horizon -> zenith gradient exponent (< 1: blue starts low)
    sun_disc_cos:    f32, // cos of the sun disc's angular radius
    sun_disc_power:  f32, // disc brightness x sun colour
    mie_strength:    f32, // forward-scatter glow around the sun
    mie_g:           f32, // Henyey-Greenstein g (0.7..0.9)
    fog_density:     f32, // extinction per metre at fog_base_height
    fog_falloff:     f32, // per metre of height (0 = uniform)
    fog_base_height: f32,
    fog_start:       f32, // metres of clear air in front of the camera
    fog_max:         f32, // max opacity (1 = fully hides at range)
    fog_sun_scatter: f32, // sun-coloured in-scatter toward the sun
    fog_sun_power:   f32,
    vol_density:     f32, // shadowed sun in-scatter ("god rays") per metre (0 = off)
    ambient_sky:     f32, // hemisphere ambient from the sky colours
    ambient_ground:  f32, // ... and from the ground bounce
    shadow_normal_offset: f32, // texels
    shadow_bias:     f32,      // depth units (0..1 range)
    shadow_blend:    f32,      // fraction of a cascade blended into the next
    shadow_pcf:      f32,      // PCF tap spacing in texels
    shadow_pcss:     f32,      // contact-hardening penumbra: tan of the sun's apparent radius (0 = plain PCF)
    ibl_blend:       f32,      // HDRI probe weight against the analytic sky (gl3d_env_load_hdri; 0 = analytic only)
    vol_light:       f32,      // froxel fog: in-scatter weight of the clustered lights (0 -> 1)
    atmo_blend:      f32,      // physically based sky (gl3d_atmo.odin) weight against the art gradient (0 = off)
    atmo_intensity:  f32,      // sky radiance per unit solar illuminance -> scene units
    atmo_altitude_km: f32,     // ground altitude of world y = 0 for the atmosphere (km)
    cloud_coverage:  f32,      // volumetric clouds (gl3d_clouds.odin): 0 = off .. 1 = overcast
    cloud_density:   f32,      // extinction scale (0 -> 1)
    cloud_base:      f32,      // slab bottom, world y (m; 0 -> 1500)
    cloud_thickness: f32,      // slab height (m; 0 -> 1200)
    cloud_wind:      [2]f32,   // drift in m/s (x, z)
    cloud_shadow:    f32,      // cloud shadow strength on the ground (0 = none)
    cloud_sun:       f32,      // sun light on the clouds (0 -> 1)
    ssr:             f32,      // screen-space reflections strength (0 = off; needs TAA, high quality)
    wetness:         f32,      // rain-wet surfaces: darker, glossier, puddles on flat ground (0 = dry)
    puddles:         f32,      // puddle amount 0..1 when wet (0 -> 0.5)
    gi:              f32,      // screen-space diffuse GI strength (0 = off; needs TAA, high quality)
    // Optional dynamic state (r3d_wetness_apply). When false, every surface
    // uses the authored wetness / puddles above; Default keeps the legacy look.
    wetness_surfaces: [R3D_Wet_Surface]R3D_Wetness_State,
    wetness_simulated: bool,
}

r3d_env_default :: proc "contextless" () -> R3D_Env_Settings {
    return {
        sky_zenith = {0.16, 0.32, 0.62}, sky_horizon = {0.58, 0.66, 0.76}, sky_ground = {0.26, 0.28, 0.25},
        sky_curve = 0.5, sun_disc_cos = 0.99988, sun_disc_power = 40, mie_strength = 0.12, mie_g = 0.8,
        fog_density = 0.0016, fog_falloff = 0.012, fog_base_height = 0, fog_start = 30, fog_max = 0.92,
        fog_sun_scatter = 0.35, fog_sun_power = 6,
        ambient_sky = 1.0, ambient_ground = 0.35,
        shadow_normal_offset = 1.5, shadow_bias = 0.0004, shadow_blend = 0.15, shadow_pcf = 1.0,
    }
}

// std140 mirror of the GLSL Env block (matrices first: Odin aligns them to 32).
GL3D_Env_Uniforms :: struct {
    csm_vp:      [R3D_CSM_CASCADES]linalg.Matrix4f32,
    csm_splits:  linalg.Vector4f32, // xyz cascade far depths, w = shadows on
    csm_params:  linalg.Vector4f32, // x normal offset (texels), y bias, z blend band, w pcf spacing
    csm_texel:   linalg.Vector4f32, // xyz metres per texel per cascade
    cam_fwd:     linalg.Vector4f32,
    fog:         linalg.Vector4f32, // density, falloff, base height, start
    fog2:        linalg.Vector4f32, // max, sun scatter, sun power, volumetric density
    sky:         linalg.Vector4f32, // disc cos, disc power, mie strength, mie g
    sky_ground:  linalg.Vector4f32, // rgb, w = ambient ground
    sky_zenith:  linalg.Vector4f32, // rgb, w = curve
    sky_horizon: linalg.Vector4f32, // rgb, w = ambient sky
    csm_pcss:    linalg.Vector4f32, // x tan(sun radius) (0 = PCF), y max filter radius (texels), z 1 = god rays in the post pass
    ibl:         linalg.Vector4f32, // x 1 = HDRI probe bound, y blend, z level scale, w max mip
    ibl_sh:      [9]linalg.Vector4f32, // SH9 irradiance / pi (rgb), world space
    cluster:     linalg.Vector4f32, // x 1 = clustered lights culled, y near, z far, w count
    cluster_screen: linalg.Vector4f32, // xy target size in pixels
    atmo:           linalg.Vector4f32, // x sky blend (0 = analytic), y radiance scale
    cloud:          linalg.Vector4f32, // coverage (0 = off), density, base y, thickness (m)
    cloud2:         linalg.Vector4f32, // xy weather offset (wind), z shadow strength, w sun scale
    prev_vp:        linalg.Matrix4f32, // previous frame's unjittered view-proj (screen-space reflections)
    ssr:            linalg.Vector4f32, // strength (0 = off), radiance clamp, frame jitter, roughness cutoff
    wet:            linalg.Vector4f32, // wetness, puddle amount
    gi:             linalg.Vector4f32, // x screen-space GI strength (0 = off)
    skyvis:         linalg.Matrix4f32, // world -> sky-visibility volume uvw (r3d_skyvis.odin)
    skyvis_p:       linalg.Vector4f32, // x 1 = volume bound, y normal offset (m), z edge fade (m)
    skyvis_size:    linalg.Vector4f32, // xyz volume extent (m)
    skyvis_rot:     linalg.Matrix4f32, // world -> volume rotation (directions)
    irr:            linalg.Matrix4f32, // world -> irradiance volume uvw (r3d_irradiance.odin)
    irr_p:          linalg.Vector4f32, // x 1 = volume bound, y normal offset (m), z edge fade (m), w strength
    irr_size:       linalg.Vector4f32, // xyz volume extent (m)
    irr_rot:        linalg.Matrix4f32, // world -> volume rotation (directions)
    refp:           [GL3D_ENV_REFPROBES]linalg.Matrix4f32, // world -> probe space (gl3d_env_set_reflection_probe)
    refp_min:       [GL3D_ENV_REFPROBES]linalg.Vector4f32, // xyz box min, w 1 = probe bound
    refp_max:       [GL3D_ENV_REFPROBES]linalg.Vector4f32, // xyz box max, w influence fade (m)
    refp_c:         [GL3D_ENV_REFPROBES]linalg.Vector4f32, // xyz capture point, w intensity
    refp_p:         linalg.Vector4f32, // x max mip
    hiz_vp:         linalg.Matrix4f32, // view-proj of the Hi-Z pyramid's frame (screen-space reflections)
    hiz_p:          linalg.Vector4f32, // xy level-0 size, z levels, w 1 = Hi-Z march
    pg_origin:      linalg.Vector4f32, // probe grid (gl3d_probegrid.odin): xyz probe (0, 0, 0) in world, w spacing (m)
    pg_res:         linalg.Vector4f32, // xyz probes per axis, w 1 = grid bound
    pg_p:           linalg.Vector4f32, // x normal bias (m), y strength (1 = replaces the sky ambient and bounce volume), z edge fade (m), w 1 = probes with the visibility test, 0 = filtered (trilinear SH)
    // Appended: existing std140 offsets stay stable. xyz wetness, puddles,
    // simulated flag; w is unused. Default remains in wet above.
    wet_pavement:   linalg.Vector4f32,
    wet_dirt:       linalg.Vector4f32,
}

GL3D_ENV_BLOCK :: `
layout(std140) uniform Env {
    mat4 e_csm_vp[3];
    vec4 e_csm_splits;
    vec4 e_csm_params;
    vec4 e_csm_texel;
    vec4 e_cam_fwd;
    vec4 e_fog;
    vec4 e_fog2;
    vec4 e_sky;
    vec4 e_sky_ground;
    vec4 e_sky_zenith;
    vec4 e_sky_horizon;
    vec4 e_csm_pcss;
    vec4 e_ibl;
    vec4 e_ibl_sh[9];
    vec4 e_cluster;
    vec4 e_cluster_screen;
    vec4 e_atmo;
    vec4 e_cloud;
    vec4 e_cloud2;
    mat4 e_prev_vp;
    vec4 e_ssr;
    vec4 e_wet;
    vec4 e_gi;
    mat4 e_skyvis;
    vec4 e_skyvis_p;
    vec4 e_skyvis_size;
    mat4 e_skyvis_rot;
    mat4 e_irr;
    vec4 e_irr_p;
    vec4 e_irr_size;
    mat4 e_irr_rot;
    mat4 e_refp[4];
    vec4 e_refp_min[4];
    vec4 e_refp_max[4];
    vec4 e_refp_c[4];
    vec4 e_refp_p;
    mat4 e_hiz_vp;
    vec4 e_hiz_p;
    vec4 e_pg_origin;
    vec4 e_pg_res;
    vec4 e_pg_p;
    vec4 e_wet_pavement;
    vec4 e_wet_dirt;
};
uniform sampler2DArrayShadow u_csm;
uniform samplerCube u_ibl;
uniform samplerCube u_refp0; // local reflection probes (gl3d_refprobe.odin)
uniform samplerCube u_refp1;
uniform samplerCube u_refp2;
uniform samplerCube u_refp3;
uniform sampler2D u_pgrid; // the probe grid: 6 texels per probe (gl3d_probegrid.odin)
uniform sampler3D u_pgrid3; // ... its SH as three trilinear slabs (r, g, b along z) for the filtered mode
uniform sampler2DArray u_csm_raw;
uniform sampler2D u_skyview;
uniform sampler2D u_ssr_color;
uniform sampler2D u_hiz; // r farthest, g nearest depth mips (gl3d_hiz.odin), the SSR march
uniform sampler2D u_gi;
uniform sampler3D u_skyvis;
uniform sampler3D u_irr_r;
uniform sampler3D u_irr_g;
uniform sampler3D u_irr_b;
`

// Needs GL3D_PBR_FRAME_BLOCK and GL3D_ENV_BLOCK before it.
GL3D_ENV_FUNCS :: "\nconst float ENV_PI = 3.14159265;\n" + GL3D_ATMO_LOOKUP_GLSL + GL3D_CLOUD_SHADOW_GLSL + `

vec3 env_sky(vec3 dir, bool with_sun) {
    vec3 L = normalize(-u_sun_dir.xyz);
    float e = dir.y;
    float up = clamp(e, 0.0, 1.0);
    vec3 col = mix(e_sky_horizon.rgb, e_sky_zenith.rgb, pow(up, e_sky_zenith.w));
    if (e < 0.0) col = mix(e_sky_horizon.rgb, e_sky_ground.rgb, 1.0 - exp(e * 10.0));
    float mu = dot(dir, L);
    float g = e_sky.w;
    float hg = (1.0 - g * g) / (4.0 * ENV_PI * pow(max(1.0 + g * g - 2.0 * g * mu, 1e-4), 1.5));
    col += u_sun_color.rgb * e_sky.z * hg * (0.35 + 0.65 * exp(-up * 4.0));
    if (e_atmo.x > 0.0) {
        // Hillaire sky-view LUT (gl3d_atmo.odin); below the horizon it fades back to the art ground colour
        col = mix(col, env_atmo_sky(dir, L) * e_atmo.y, e_atmo.x * smoothstep(-0.08, 0.0, e));
    }
    if (with_sun) {
        float disc = smoothstep(e_sky.x, e_sky.x + (1.0 - e_sky.x) * 0.35, mu);
        col += u_sun_color.rgb * disc * e_sky.y;
    }
    return col;
}

// Height fog: optical depth of an exponential-height medium along the ray.
float env_fog_amount(vec3 world, out vec3 rd) {
    vec3 ro = u_camera_pos.xyz;
    vec3 d3 = world - ro;
    float dist = length(d3);
    rd = d3 / max(dist, 1e-4);
    float d = max(dist - e_fog.w, 0.0);
    float a = e_fog.y;
    float dens = e_fog.x * exp(-a * (ro.y - e_fog.z));
    float dy = rd.y * d;
    float k = abs(a * dy) > 1e-4 ? (1.0 - exp(-a * dy)) / (a * dy) : 1.0;
    return min(1.0 - exp(-dens * d * k), e_fog2.x);
}

// Sun visibility for the volumetric march: one hardware-filtered tap of the
// cascade covering p (no normal offset, no cascade blend).
float env_vol_vis(vec3 p) {
    float depth = dot(p - u_camera_pos.xyz, e_cam_fwd.xyz);
    int c = depth < e_csm_splits.x ? 0 : (depth < e_csm_splits.y ? 1 : (depth < e_csm_splits.z ? 2 : 3));
    if (c > 2) return 1.0;
    vec4 lp = e_csm_vp[c] * vec4(p, 1.0);
    vec3 q = lp.xyz / lp.w * 0.5 + 0.5;
    if (q.x <= 0.0 || q.x >= 1.0 || q.y <= 0.0 || q.y >= 1.0 || q.z >= 1.0) return 1.0;
    return texture(u_csm, vec4(q.xy, float(c), q.z - e_csm_params.y));
}

// God rays: single scattering of the sun in the mist along the view ray,
// shadowed through the cascades (8 jittered steps over the first 150 m).
// env_volumetric_march is shared by the forward path and the quarter-res
// post pass (GL3D_VOL_FRAG), which sets e_csm_pcss.z so the forward shaders
// skip it.
vec3 env_volumetric_march(vec3 world, int steps, float jitter) {
    if (e_fog2.w <= 0.0 || e_csm_splits.w < 0.5) return vec3(0.0);
    vec3 ro = u_camera_pos.xyz;
    vec3 d3 = world - ro;
    float dist = length(d3);
    vec3 rd = d3 / max(dist, 1e-4);
    float len = min(dist, 150.0);
    float stepl = len / float(steps);
    float vis = 0.0;
    for (int i = 0; i < 32; i++) {
        if (i >= steps) break;
        vis += env_vol_vis(ro + rd * (stepl * (float(i) + jitter)));
    }
    vis /= float(steps);
    vec3 L = normalize(-u_sun_dir.xyz);
    float mu = dot(rd, L);
    float g = 0.55;
    float hg = (1.0 - g * g) / (4.0 * ENV_PI * pow(max(1.0 + g * g - 2.0 * g * mu, 1e-4), 1.5));
    float phase = 0.3 / (4.0 * ENV_PI) + 0.7 * hg;
    float dens = e_fog2.w * exp(-e_fog.y * max(ro.y - e_fog.z, 0.0) * 0.5);
    return u_sun_color.rgb * phase * dens * len * vis;
}
vec3 env_volumetric(vec3 world) {
    if (e_csm_pcss.z > 0.5) return vec3(0.0); // done in the post pass
    float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    return env_volumetric_march(world, 8, jitter);
}

float env_skyvis_fog(vec3 world);

vec3 env_apply_fog(vec3 col, vec3 world) {
    vec3 rd;
    float f = env_fog_amount(world, rd);
    vec3 L = normalize(-u_sun_dir.xyz);
    vec3 fc = env_sky(normalize(vec3(rd.x, max(rd.y, 0.0) * 0.35, rd.z)), false);
    fc += u_sun_color.rgb * e_fog2.y * pow(max(dot(rd, L), 0.0), e_fog2.z);
    fc *= env_skyvis_fog(world); // indoors the haze sees little sky (roadmap Phase 9d)
    return mix(col, fc, f) + env_volumetric(world) * (1.0 - f);
}

// PCSS (Fernando 2005) for the sun: average blocker depth over a search
// disc, penumbra width = receiver-blocker distance * tan(sun radius), then a
// rotated 16-tap Poisson PCF over that width. Contact shadows stay hard,
// shadows of tall trees and roofs soften with distance from the caster.
const vec2 ENV_POISSON[16] = vec2[16](
    vec2(-0.94201624, -0.39906216), vec2(0.94558609, -0.76890725), vec2(-0.09418410, -0.92938870), vec2(0.34495938, 0.29387760),
    vec2(-0.91588581, 0.45771432), vec2(-0.81544232, -0.87912464), vec2(-0.38277543, 0.27676845), vec2(0.97484398, 0.75648379),
    vec2(0.44323325, -0.97511554), vec2(0.53742981, -0.47373420), vec2(-0.26496911, -0.41893023), vec2(0.79197514, 0.19090188),
    vec2(-0.24188840, 0.99706507), vec2(-0.81409955, 0.91437590), vec2(0.19984126, 0.78641367), vec2(0.14383161, -0.14100790));
float env_pcss(int c, vec3 q, float ref) {
    vec2 res = vec2(textureSize(u_csm, 0).xy);
    float texel_m = e_csm_texel[c];
    // metres of light-space depth per unit of stored depth (orthographic cascade)
    float depth_m = 2.0 / max(abs(e_csm_vp[c][2][2]), 1e-6);
    float ang = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) * 6.2831853;
    mat2 rot = mat2(cos(ang), sin(ang), -sin(ang), cos(ang));
    float maxr = e_csm_pcss.y;
    // blocker search over the widest penumbra the filter allows
    float bsum = 0.0, bn = 0.0;
    for (int i = 0; i < 8; i++) {
        vec2 o = rot * ENV_POISSON[i * 2] * maxr / res;
        float d = texture(u_csm_raw, vec3(q.xy + o, float(c))).r;
        if (d < ref) { bsum += d; bn += 1.0; }
    }
    if (bn < 0.5) return 1.0;
    float blocker = bsum / bn;
    float pen_m = (ref - blocker) * depth_m * e_csm_pcss.x;
    float r = clamp(pen_m / texel_m, max(e_csm_params.w, 1.0), maxr);
    float sum = 0.0;
    for (int i = 0; i < 16; i++) {
        vec2 o = rot * ENV_POISSON[i] * r / res;
        sum += texture(u_csm, vec4(q.xy + o, float(c), ref));
    }
    return sum / 16.0;
}

float env_csm_tap(int c, vec3 world, vec3 n, float ndl) {
    float texel = e_csm_texel[c];
    vec3 p = world + n * texel * e_csm_params.x * (1.0 + 2.0 * (1.0 - ndl));
    vec4 lp = e_csm_vp[c] * vec4(p, 1.0);
    vec3 q = lp.xyz / lp.w * 0.5 + 0.5;
    if (q.x <= 0.0 || q.x >= 1.0 || q.y <= 0.0 || q.y >= 1.0 || q.z >= 1.0) return 1.0;
    float ref = q.z - e_csm_params.y;
    if (e_csm_pcss.x > 0.0) return env_pcss(c, q, ref);
    vec2 ts = e_csm_params.w / vec2(textureSize(u_csm, 0).xy);
    float sum = 0.0;
    for (int x = -1; x <= 1; ++x)
        for (int y = -1; y <= 1; ++y)
            sum += texture(u_csm, vec4(q.xy + vec2(x, y) * ts, float(c), ref));
    return sum / 9.0;
}

// Sun visibility 0..1 (geometric normal n, n.L = ndl).
float env_shadow_csm(vec3 world, vec3 n, float ndl);
// Sun visibility 0..1: the cascades times the cloud shadow.
float env_shadow(vec3 world, vec3 n, float ndl) {
    return env_shadow_csm(world, n, ndl) * env_cloud_shadow(world);
}
float env_shadow_csm(vec3 world, vec3 n, float ndl) {
    if (e_csm_splits.w < 0.5) return 1.0;
    float depth = dot(world - u_camera_pos.xyz, e_cam_fwd.xyz);
    int c = depth < e_csm_splits.x ? 0 : (depth < e_csm_splits.y ? 1 : (depth < e_csm_splits.z ? 2 : 3));
    if (c > 2) return 1.0;
    float s = env_csm_tap(c, world, n, ndl);
    float far_d = e_csm_splits[c];
    float near_d = c == 0 ? 0.0 : e_csm_splits[c - 1];
    float band = (far_d - near_d) * e_csm_params.z;
    float t = (depth - (far_d - band)) / max(band, 1e-3);
    if (t > 0.0) {
        float s2 = c < 2 ? env_csm_tap(c + 1, world, n, ndl) : 1.0;
        s = mix(s, s2, clamp(t, 0.0, 1.0));
    }
    return s;
}

// Anisotropic specular (roadmap Phase 7d): the PBR shader sets g_aniso to the
// surface tangent (xyz) and the anisotropy (w, -1..1; + stretches highlights
// along the tangent, - across it) before env_light; 0 = isotropic.
vec4 g_aniso = vec4(0.0);
// Screen-space reflections: the PBR shader clears it for alpha-masked
// materials (leaves, grass cards, fronds), which are not mirrors even wet.
float g_ssr_ok = 1.0;
// Burley's anisotropic GGX: at, ab are the alphas along T and B.
float env_D_ggx_aniso(float th, float bh, float nh, float at, float ab) {
    float d = th * th / (at * at) + bh * bh / (ab * ab) + nh * nh;
    return 1.0 / (ENV_PI * at * ab * d * d + 1e-7);
}
float env_D_ggx(float ndh, float a) {
    float a2 = a * a;
    float d = ndh * ndh * (a2 - 1.0) + 1.0;
    return a2 / (ENV_PI * d * d + 1e-7);
}
float env_G_smith(float ndv, float ndl, float rough) {
    float k = (rough + 1.0) * (rough + 1.0) / 8.0;
    return (ndv / (ndv * (1.0 - k) + k)) * (ndl / (ndl * (1.0 - k) + k));
}
vec3 env_F_schlick(float c, vec3 f0) {
    return f0 + (1.0 - f0) * pow(clamp(1.0 - c, 0.0, 1.0), 5.0);
}

float env_hash2(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float env_vnoise(vec2 p) {
    vec2 i = floor(p), f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(env_hash2(i), env_hash2(i + vec2(1.0, 0.0)), u.x), mix(env_hash2(i + vec2(0.0, 1.0)), env_hash2(i + vec2(1.0)), u.x), u.y);
}

// Screen-space reflection (roadmap Phase 4a), traced in the forward pass
// against last frame's TAA resolve (rgb HDR, a = view depth) through last
// frame's view-proj: geometric steps, thickness growing with distance,
// binary refinement; faded at the screen edges and with roughness.
// One bounce of diffuse light from gl3d_ssgi (last frame's space): the mean
// incoming radiance, rejected where the stored depth disagrees (disocclusion).
vec3 env_gi(vec3 world) {
    if (e_gi.x <= 0.0) return vec3(0.0);
    vec4 c = e_prev_vp * vec4(world, 1.0);
    if (c.w <= 0.05) return vec3(0.0);
    vec2 uv = c.xy / c.w * 0.5 + 0.5;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) return vec3(0.0);
    vec4 g = texture(u_gi, uv);
    return g.rgb * (1.0 - smoothstep(0.03, 0.08, abs(c.w - g.a) / c.w)) * e_gi.x;
}

// Hi-Z screen-space reflection (engine-next-2 step 3): the ray is projected
// with the pyramid's frame (last frame) and marched in screen space against
// the nearest-depth mips, skipping whole cells it passes in front of
// (r3d_hiz_trace mirrors it). A level-0 crossing is a hit when the ray is no
// more than a thickness behind the surface stored in last frame's resolve
// (its alpha: view depth); else the march goes on past it. rgb: reflected
// radiance, a: confidence (0 on a miss: the probes and sky stay).
vec4 env_ssr_hiz(vec3 o, vec3 R, float rough) {
    vec4 c0 = e_hiz_vp * vec4(o, 1.0);
    if (c0.w <= 0.05) return vec4(0.0);
    vec4 c1 = e_hiz_vp * vec4(o + R * 120.0, 1.0);
    if (c1.w < 0.05) c1 = mix(c0, c1, (c0.w - 0.05) / (c0.w - c1.w)); // stop at the near plane
    vec3 s0 = vec3(c0.xy / c0.w, c0.z / c0.w) * 0.5 + 0.5;
    vec3 s1 = vec3(c1.xy / c1.w, c1.z / c1.w) * 0.5 + 0.5;
    float k0 = 1.0 / c0.w, k1 = 1.0 / c1.w; // 1 / view depth, affine in screen space too
    vec3 d = s1 - s0;
    if (s0.x < 0.0 || s0.y < 0.0 || s0.x > 1.0 || s0.y > 1.0) return vec4(0.0);
    // leave at the screen edge
    float tmax = 1.0;
    if (d.x > 0.0) tmax = min(tmax, (1.0 - s0.x) / d.x); else if (d.x < 0.0) tmax = min(tmax, -s0.x / d.x);
    if (d.y > 0.0) tmax = min(tmax, (1.0 - s0.y) / d.y); else if (d.y < 0.0) tmax = min(tmax, -s0.y / d.y);
    vec2 size0 = e_hiz_p.xy;
    int levels = int(e_hiz_p.z);
    float px = length(d.xy * size0);
    if (px < 1.0) return vec4(0.0); // straight at the camera: nothing on screen to hit
    float t = 1.5 / px; // one and a half level-0 texels out: not the surface itself
    int level = 0;
    for (int i = 0; i < 64; i++) {
        if (t > tmax) return vec4(0.0);
        vec3 q = s0 + d * t;
        ivec2 sz = max(ivec2(size0) >> level, ivec2(1));
        vec2 fs = vec2(sz);
        ivec2 cell = clamp(ivec2(floor(q.xy * fs + sign(d.xy) * 1e-4)), ivec2(0), sz - 1);
        float zmin = texelFetch(u_hiz, cell, level).g;
        vec2 bound = (vec2(cell) + step(vec2(0.0), d.xy)) / fs;
        float tx = d.x != 0.0 ? (bound.x - s0.x) / d.x : 1e30;
        float ty = d.y != 0.0 ? (bound.y - s0.y) / d.y : 1e30;
        float texit = max(min(tx, ty), t);
        float zout = s0.z + d.z * texit;
        if (max(q.z, zout) < zmin) {
            t = texit + 1e-5;
            level = min(level + 1, levels - 1);
            continue;
        }
        float tc = q.z >= zmin ? t : (zmin - s0.z) / d.z;
        if (level > 0) { t = tc; level--; continue; }
        if (tc > tmax) return vec4(0.0);
        // level 0 (half resolution, nearest of 3 x 3): against the full
        // resolution view depth, still in front -> one texel on; just behind
        // -> hit; far behind a thin object -> march on past it
        vec2 uv = s0.xy + d.xy * tc;
        float vd_ray = 1.0 / max(k0 + (k1 - k0) * tc, 1e-6);
        float vd_scene = texture(u_ssr_color, uv).a;
        if (vd_ray < vd_scene) { t = tc + 0.5 / px; continue; }
        if (vd_ray - vd_scene < max(0.3, vd_ray * 0.04)) {
            vec2 edge = smoothstep(vec2(0.0), vec2(0.07), uv) * smoothstep(vec2(1.0), vec2(0.93), uv);
            float fade = edge.x * edge.y * (1.0 - smoothstep(e_ssr.w * 0.6, e_ssr.w, rough));
            return vec4(min(texture(u_ssr_color, uv).rgb, vec3(e_ssr.y)), clamp(fade * e_ssr.x, 0.0, 1.0));
        }
        t = texit + 1e-5; // passed behind a thin object: march on past it
    }
    return vec4(0.0);
}

// Fa: the split-sum specular weight; head-on dielectrics (a few % reflectance)
// skip the trace, their reflection would not show.
vec4 env_ssr(vec3 world, vec3 R, float rough, vec3 N, vec3 Fa) {
    if (e_ssr.x <= 0.0 || rough > e_ssr.w || g_ssr_ok <= 0.0) return vec4(0.0);
    if (max(Fa.r, max(Fa.g, Fa.b)) * (1.0 - rough) < 0.055) return vec4(0.0);
    float dist = length(world - u_camera_pos.xyz);
    if (e_hiz_p.w > 0.5) return env_ssr_hiz(world + N * (0.02 + dist * 0.002), R, rough);
    float jit = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))) + e_ssr.z);
    vec3 o = world + N * (0.02 + dist * 0.002);
    float t = 0.1 + 0.25 * jit, pt = 0.0;
    for (int i = 0; i < 18; i++) {
        vec4 c = e_prev_vp * vec4(o + R * t, 1.0);
        if (c.w <= 0.05) break;
        vec2 uv = c.xy / c.w * 0.5 + 0.5;
        if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) break;
        float dz = c.w - texture(u_ssr_color, uv).a;
        if (dz > 0.0 && dz < max(0.35, t * 0.06)) {
            float a = pt, b = t;
            for (int k = 0; k < 4; k++) {
                float m = 0.5 * (a + b);
                vec4 cm = e_prev_vp * vec4(o + R * m, 1.0);
                if (cm.w - texture(u_ssr_color, cm.xy / cm.w * 0.5 + 0.5).a > 0.0) b = m; else a = m;
            }
            vec4 cb = e_prev_vp * vec4(o + R * b, 1.0);
            uv = clamp(cb.xy / cb.w * 0.5 + 0.5, vec2(0.0), vec2(1.0));
            vec2 edge = smoothstep(vec2(0.0), vec2(0.07), uv) * smoothstep(vec2(1.0), vec2(0.93), uv);
            float fade = edge.x * edge.y * (1.0 - smoothstep(e_ssr.w * 0.6, e_ssr.w, rough)) * (1.0 - float(i) / 27.0);
            return vec4(min(texture(u_ssr_color, uv).rgb, vec3(e_ssr.y)), clamp(fade * e_ssr.x, 0.0, 1.0));
        }
        pt = t;
        t = t * 1.42 + 0.1;
    }
    return vec4(0.0);
}

` + GL3D_CLUSTER_GLSL + `
// Sky visibility (roadmap Phase 9d, r3d_skyvis.odin) for a surface at world
// facing dir: L0 + L1 of the baked escape function, 1 outside the volume and
// faded to 1 over its border.
float env_skyvis(vec3 world, vec3 Ng, vec3 dir) {
    if (e_skyvis_p.x <= 0.0) return 1.0;
    vec3 uvw = (e_skyvis * vec4(world + Ng * e_skyvis_p.y, 1.0)).xyz;
    vec3 inside = min(uvw, 1.0 - uvw) * e_skyvis_size.xyz;
    float edge = clamp(min(min(inside.x, inside.y), inside.z) / max(e_skyvis_p.z, 1e-3), 0.0, 1.0);
    if (edge <= 0.0) return 1.0;
    vec4 s = texture(u_skyvis, uvw);
    vec3 d = mat3(e_skyvis_rot) * dir;
    float v = clamp(s.r + 2.0 * dot(s.gba - 0.5, d), 0.0, 1.0);
    return mix(1.0, v, edge);
}

// Baked bounce light (r3d_irradiance.odin) at world for a surface facing
// dir, in the units of the ambient term; 0 outside the volume.
vec3 env_irradiance(vec3 world, vec3 Ng, vec3 dir) {
    if (e_irr_p.x <= 0.0) return vec3(0.0);
    vec3 uvw = (e_irr * vec4(world + Ng * e_irr_p.y, 1.0)).xyz;
    vec3 inside = min(uvw, 1.0 - uvw) * e_irr_size.xyz;
    float edge = clamp(min(min(inside.x, inside.y), inside.z) / max(e_irr_p.z, 1e-3), 0.0, 1.0);
    if (edge <= 0.0) return vec3(0.0);
    vec4 d = vec4(1.0, mat3(e_irr_rot) * dir);
    vec3 e = vec3(dot(texture(u_irr_r, uvw), d), dot(texture(u_irr_g, uvw), d), dot(texture(u_irr_b, uvw), d));
    return max(e, vec3(0.0)) * edge * e_irr_p.w;
}

// Mean sky visibility along the view ray (fog in-scatter): the isotropic
// term at four points between the camera and world.
float env_skyvis_fog(vec3 world) {
    if (e_skyvis_p.x <= 0.0) return 1.0;
    vec3 ua = (e_skyvis * vec4(u_camera_pos.xyz, 1.0)).xyz;
    vec3 ub = (e_skyvis * vec4(world, 1.0)).xyz;
    if (any(lessThan(max(ua, ub), vec3(0.0))) || any(greaterThan(min(ua, ub), vec3(1.0)))) return 1.0; // the ray misses the volume
    float sum = 0.0;
    for (int i = 0; i < 4; i++) {
        vec3 uvw = mix(ua, ub, (float(i) + 0.5) * 0.25);
        vec3 inside = min(uvw, 1.0 - uvw) * e_skyvis_size.xyz;
        float edge = clamp(min(min(inside.x, inside.y), inside.z) / max(e_skyvis_p.z, 1e-3), 0.0, 1.0);
        sum += edge > 0.0 ? mix(1.0, texture(u_skyvis, uvw).r, edge) : 1.0;
    }
    return sum * 0.25;
}

// Full outdoor lighting: shadowed sun (GGX), hemisphere sky/ground ambient,
// split-sum specular from the analytic sky probe, AO, fog. Ng = geometric normal.
// Local reflection probe k (gl3d_refprobe.odin): the reflection along R at
// world, parallax-corrected against the probe's box, mixed into spec by its
// influence weight; the sky the probe saw through openings comes from sky.
vec4 env_refprobe(samplerCube cube, int k, vec3 world, vec3 R, float rough, vec3 sky) {
    if (e_refp_min[k].w <= 0.0) return vec4(0.0);
    vec3 p = (e_refp[k] * vec4(world, 1.0)).xyz;
    vec3 bmin = e_refp_min[k].xyz, bmax = e_refp_max[k].xyz;
    vec3 inside = min(p - bmin, bmax - p);
    float w = clamp(1.0 + min(min(inside.x, inside.y), inside.z) / max(e_refp_max[k].w, 1e-3), 0.0, 1.0);
    if (w <= 0.0) return vec4(0.0);
    vec3 d = mat3(e_refp[k]) * R;
    vec3 far = vec3(
        d.x > 0.0 ? (bmax.x - p.x) / d.x : (d.x < 0.0 ? (bmin.x - p.x) / d.x : 1e30),
        d.y > 0.0 ? (bmax.y - p.y) / d.y : (d.y < 0.0 ? (bmin.y - p.y) / d.y : 1e30),
        d.z > 0.0 ? (bmax.z - p.z) / d.z : (d.z < 0.0 ? (bmin.z - p.z) / d.z : 1e30));
    float t = max(min(min(far.x, far.y), far.z), 0.0);
    vec3 dir = p + d * t - e_refp_c[k].xyz;
    // rough lobes are wide: fade the parallax correction toward the plain direction
    dir = mix(normalize(dir), d, clamp(rough * rough, 0.0, 1.0));
    vec4 s = textureLod(cube, dir, rough * e_refp_p.x);
    vec3 probe = s.rgb * e_refp_c[k].w + (1.0 - s.a) * sky;
    return vec4(probe * w, w);
}

// Irradiance / pi from the probe grid (r3d_probegrid.odin) at world for a
// surface facing N (geometric normal Ng): the eight probes around the biased
// point, each weighted trilinear x facing x Chebyshev visibility per axis
// lobe (r3d_probegrid_weights is the CPU mirror). a: the grid's share (edge
// fade x strength), 0 outside it or without data.
vec4 env_probegrid(vec3 world, vec3 Ng, vec3 N) {
    if (e_pg_res.w <= 0.0) return vec4(0.0);
    float sp = e_pg_origin.w;
    vec3 res = e_pg_res.xyz;
    vec3 pb = world + Ng * e_pg_p.x;
    vec3 g = (pb - e_pg_origin.xyz) / sp;
    vec3 inside = min(g + 0.5, res - 0.5 - g) * sp;
    float edge = clamp(min(min(inside.x, inside.y), inside.z) / max(e_pg_p.z, 1e-3), 0.0, 1.0);
    if (edge <= 0.0) return vec4(0.0);
    vec3 gc = clamp(g, vec3(0.0), res - 1.0);
    ivec3 ires = ivec3(res);
    ivec3 b = clamp(ivec3(floor(gc)), ivec3(0), max(ires - 2, ivec3(0)));
    vec3 f = clamp(gc - vec3(b), 0.0, 1.0);
    vec3 basis_n = N * (2.0 / 3.0 * 0.488603);
    vec4 basis = vec4(0.282095, basis_n);
    if (e_pg_p.w < 0.5) {
        // filtered (cheap tiers): hardware trilinear over the SH, three
        // fetches; no facing or visibility weights (probes inside geometry
        // were filled from their neighbours on upload)
        vec3 t = (gc + 0.5) / res;
        float z = t.z / 3.0;
        vec4 sr = texture(u_pgrid3, vec3(t.xy, z));
        vec4 sg = texture(u_pgrid3, vec3(t.xy, z + 1.0 / 3.0));
        vec4 sb = texture(u_pgrid3, vec3(t.xy, z + 2.0 / 3.0));
        return vec4(max(vec3(dot(sr, basis), dot(sg, basis), dot(sb, basis)), vec3(0.0)), edge * e_pg_p.y);
    }
    vec3 sum = vec3(0.0);
    float wsum = 0.0;
    for (int c = 0; c < 8; c++) {
        ivec3 o = ivec3(c & 1, (c >> 1) & 1, (c >> 2) & 1);
        ivec3 q = min(b + o, ires - 1);
        vec3 t3 = mix(1.0 - f, f, vec3(o));
        float tri = t3.x * t3.y * t3.z;
        if (tri <= 1e-3) continue;
        int px = q.x * 6;
        int py = q.z * ires.y + q.y;
        vec4 sr = texelFetch(u_pgrid, ivec2(px, py), 0);
        if (sr.x < 0.0) continue; // inside geometry, or no data yet
        vec3 dv = e_pg_origin.xyz + vec3(q) * sp - pb;
        float r = length(dv);
        vec3 u = r > 1e-4 ? dv / r : N;
        float wrap = (dot(u, N) + 1.0) * 0.5;
        float w = wrap * wrap + 0.2;
        if (e_pg_p.w > 0.5) { // visibility (the cheap tiers skip it: three fetches a probe instead of six)
            vec4 vx = texelFetch(u_pgrid, ivec2(px + 3, py), 0);
            vec4 vy = texelFetch(u_pgrid, ivec2(px + 4, py), 0);
            vec4 vz = texelFetch(u_pgrid, ivec2(px + 5, py), 0);
            vec3 a = -u; // from the probe toward the point
            vec3 a2 = a * a;
            vec3 a4 = a2 * a2;
            vec2 m[3];
            m[0] = a.x >= 0.0 ? vx.xy : vx.zw;
            m[1] = a.y >= 0.0 ? vy.xy : vy.zw;
            m[2] = a.z >= 0.0 ? vz.xy : vz.zw;
            float vis = 0.0;
            for (int i = 0; i < 3; i++) {
                float ch = 1.0;
                if (r > m[i].x) {
                    float var = abs(m[i].y - m[i].x * m[i].x);
                    float d = r - m[i].x;
                    ch = var / (var + d * d);
                    ch = ch * ch * ch;
                }
                vis += ch * a4[i];
            }
            w *= vis / max(a4.x + a4.y + a4.z, 1e-6);
        }
        w = max(w, 1e-6) * tri;
        vec4 sg = texelFetch(u_pgrid, ivec2(px + 1, py), 0);
        vec4 sb = texelFetch(u_pgrid, ivec2(px + 2, py), 0);
        sum += w * vec3(dot(sr, basis), dot(sg, basis), dot(sb, basis));
        wsum += w;
    }
    if (wsum <= 1e-5) return vec4(0.0);
    return vec4(max(sum / wsum, vec3(0.0)), edge * e_pg_p.y);
}

// Per-kind state and response shared by PBR materials and terrain layers.
// response = dry albedo factor, wet roughness factor, mud tint, puddle scale.
vec4 env_wet_state(int kind) {
    if (kind == 1) return e_wet_pavement;
    if (kind == 2) return e_wet_dirt;
    return e_wet;
}
vec4 env_wet_response(int kind) {
    if (kind == 1) return vec4(0.58, 0.32, 0.0, 1.0); // sealed stone: glossy, broad reflective pools
    if (kind == 2) return vec4(0.42, 0.82, 0.65, 0.12); // porous earth: muddy, mild sheen, few pools
    return vec4(0.6, 0.5, 0.0, 1.0);
}

// Custom surface response used only by an explicit kind or active simulation.
// The original env_light below is deliberately independent and unchanged.
vec3 env_light_custom(vec3 N, vec3 Ng, vec3 V, vec3 albedo, float metal, float rough, float ao, vec3 world, vec4 wet, vec4 response) {
    // PBR audit (roadmap Phase 1, HDRI path): keep albedo in the physical
    // range (charcoal ~0.02 .. fresh snow ~0.9) so nothing absorbs or
    // reflects more than real materials do
    if (e_ibl.x > 0.5) albedo = clamp(albedo, vec3(0.02), vec3(0.9));
    if (wet.x > 0.0) {
        float up = smoothstep(0.6, 0.9, Ng.y);
        float n = env_vnoise(world.xz * 0.22) * 0.65 + env_vnoise(world.xz * 0.9) * 0.35;
        float puddle = smoothstep(0.6, 0.65, n + (wet.y - 0.5) * 0.5) * up * min(wet.x * 1.2, 1.0);
        if (wet.z > 0.5) puddle *= smoothstep(0.0, 0.08, wet.y);
        puddle *= response.w;
        float damp = wet.x * mix(0.6, 1.0, up);
        albedo *= mix(1.0, response.x, damp * (1.0 - metal));
        if (response.z > 0.0) {
            vec3 muddy = albedo * vec3(0.72, 0.55, 0.38);
            albedo = mix(albedo, muddy, response.z * damp * (1.0 - metal));
        }
        rough = mix(rough, rough * response.y, damp);
        rough = mix(rough, 0.03, puddle);
        albedo *= 1.0 - 0.35 * puddle;
        N = normalize(mix(N, Ng, puddle));
        metal *= 1.0 - puddle;
    }
    vec3 f0 = mix(vec3(0.04), albedo, metal);
    vec3 L = normalize(-u_sun_dir.xyz);
    float ndl = max(dot(N, L), 0.0);
    vec3 lit = vec3(0.0);
    float sh = env_shadow(world, Ng, max(dot(Ng, L), 0.0));
    if (ndl > 0.0) {
        vec3 hv = L + V;
        vec3 H = hv / max(length(hv), 1e-5);
        float ndv = max(dot(N, V), 1e-4);
        float ndh = max(dot(N, H), 0.0);
        float vdh = clamp(dot(V, H), 0.0, 1.0);
        vec3 F = env_F_schlick(vdh, f0);
        float D = env_D_ggx(ndh, rough * rough);
        if (g_aniso.w != 0.0) {
            vec3 Ta = normalize(g_aniso.xyz - N * dot(N, g_aniso.xyz));
            vec3 Ba = cross(N, Ta);
            float a = rough * rough;
            float at = max(a * (1.0 + g_aniso.w), 0.002), ab = max(a * (1.0 - g_aniso.w), 0.002);
            D = env_D_ggx_aniso(dot(Ta, H), dot(Ba, H), ndh, at, ab);
        }
        vec3 spec = D * env_G_smith(ndv, ndl, rough) * F / (4.0 * ndv * ndl + 1e-4);
        vec3 kd = (1.0 - F) * (1.0 - metal);
        lit += (kd * albedo / ENV_PI + spec) * ndl * ENV_PI * u_sun_color.rgb * sh;
    }
    float hemi = N.y * 0.5 + 0.5;
    vec3 sky_amb = mix(e_sky_horizon.rgb, e_sky_zenith.rgb, 0.5) * e_sky_horizon.w;
    vec3 gnd_amb = e_sky_ground.rgb * e_sky_ground.w + u_sun_color.rgb * e_sky_ground.w * 0.08;
    vec3 amb = mix(gnd_amb, sky_amb, hemi) + u_ambient.rgb;
    // Image-based ambient from the analytic sky probe (split sum): the
    // reflection is prefiltered by fading the sharp sky toward the hemisphere
    // irradiance with roughness, below-horizon reflections take the ground
    // bounce, and Karis' analytic environment BRDF scales f0. Diffuse gets
    // what the specular lobe does not reflect (energy conserving).
    vec3 R = reflect(-V, N);
    if (g_aniso.w != 0.0) {
        // bent reflection vector (Revie 2012, as in Filament): reflect about
        // the normal tilted toward the plane of the stretch direction
        vec3 Ta = normalize(g_aniso.xyz - N * dot(N, g_aniso.xyz));
        vec3 dir = g_aniso.w >= 0.0 ? cross(N, Ta) : Ta;
        vec3 at = cross(dir, V);
        vec3 an = cross(at, dir);
        float bend = abs(g_aniso.w) * clamp(5.0 * rough, 0.0, 1.0);
        R = reflect(-V, normalize(mix(N, an, bend)));
    }
    float ndv = max(dot(N, V), 1e-4);
    float r2 = rough * rough;
    vec3 sky_R = env_sky(normalize(vec3(R.x, max(R.y, 0.02), R.z)), false);
    vec3 env_spec = mix(sky_R, mix(gnd_amb, sky_amb, R.y * 0.5 + 0.5), clamp(r2 * 1.4, 0.0, 1.0));
    env_spec = mix(gnd_amb, env_spec, smoothstep(-0.15, 0.1, R.y));
    vec4 rc = rough * vec4(-1.0, -0.0275, -0.572, 0.022) + vec4(1.0, 0.0425, 1.04, -0.04);
    float a004 = min(rc.x * rc.x, exp2(-9.28 * ndv)) * rc.x + rc.y;
    vec2 AB = vec2(-1.04, 1.04) * a004 + rc.zw;
    vec3 Fa = f0 * AB.x + AB.y;
    if (e_ibl.x > 0.5) {
        // HDRI probe (gl3d_ibl.odin): SH9 diffuse and the prefiltered GGX cube,
        // levelled to the look's sky ambient and blended with the analytic probe
        vec3 ibl_amb = vec3(0.0);
        float x = N.x, y = N.y, z = N.z;
        ibl_amb += e_ibl_sh[0].rgb * 0.282095;
        ibl_amb += e_ibl_sh[1].rgb * 0.488603 * y + e_ibl_sh[2].rgb * 0.488603 * z + e_ibl_sh[3].rgb * 0.488603 * x;
        ibl_amb += e_ibl_sh[4].rgb * 1.092548 * x * y + e_ibl_sh[5].rgb * 1.092548 * y * z;
        ibl_amb += e_ibl_sh[6].rgb * 0.315392 * (3.0 * z * z - 1.0) + e_ibl_sh[7].rgb * 1.092548 * x * z;
        ibl_amb += e_ibl_sh[8].rgb * 0.546274 * (x * x - y * y);
        ibl_amb = max(ibl_amb, vec3(0.0)) * e_ibl.z + u_ambient.rgb;
        vec3 ibl_spec = textureLod(u_ibl, R, rough * e_ibl.w).rgb * e_ibl.z;
        amb = mix(amb, ibl_amb, e_ibl.y);
        env_spec = mix(env_spec, ibl_spec, e_ibl.y);
        // multiple-scattering GGX energy compensation (Fdez-Aguera 2019):
        // rough metals no longer lose the energy single-scatter GGX drops
        float Ess = AB.x + AB.y;
        Fa *= 1.0 + f0 * (1.0 / max(Ess, 1e-3) - 1.0);
    }
    // baked sky visibility (interiors): the sky ambient seen along N, the
    // sky reflected along R (screen-space reflections are not occluded)
    vec3 sky_spec = env_spec;
    env_spec = env_spec * env_skyvis(world, Ng, R) + env_irradiance(world, Ng, R);
    // local reflection probes replace that inside their boxes: each weighs
    // its influence, normalised where they overlap past 1 (r3d_refprobe_blend)
    vec4 rp = env_refprobe(u_refp0, 0, world, R, rough, sky_spec)
            + env_refprobe(u_refp1, 1, world, R, rough, sky_spec)
            + env_refprobe(u_refp2, 2, world, R, rough, sky_spec)
            + env_refprobe(u_refp3, 3, world, R, rough, sky_spec);
    if (rp.w > 0.0) env_spec = mix(env_spec, rp.rgb / rp.w, min(rp.w, 1.0));
    vec4 ssr = env_ssr(world, R, rough, N, Fa);
    env_spec = mix(env_spec, ssr.rgb, ssr.a);
    vec3 kd = (1.0 - Fa) * (1.0 - metal);
    // occlude ambient a bit where the sun is shadowed (cheap sky occlusion);
    // specular occlusion follows Lagarde's approximation from the AO term
    float occ = ao * mix(0.75, 1.0, sh);
    float spec_occ = clamp(pow(ndv + occ, exp2(-16.0 * r2 - 1.0)) - 1.0 + occ, 0.0, 1.0);
    occ *= env_skyvis(world, Ng, N);
    // diffuse indirect: the sky ambient (sky-visibility occluded) and the
    // baked bounce volume, or inside the probe grid its irradiance, which
    // holds both (gl3d_probegrid.odin)
    vec3 ind = amb * occ + env_irradiance(world, Ng, N) * ao;
    vec4 pg = env_probegrid(world, Ng, N);
    if (pg.a > 0.0) ind = mix(ind, pg.rgb * ao, pg.a);
    lit += kd * albedo * ind + Fa * env_spec * spec_occ;
    lit += kd * albedo * env_gi(world) * ao; // screen-space bounce (roadmap Phase 4b)
    lit += env_cluster_lights(N, V, albedo, metal, rough, f0, world); // point and spot lights (GL 4.3+)
    return env_apply_fog(lit, world);
}

vec3 env_light_kind(vec3 N, vec3 Ng, vec3 V, vec3 albedo, float metal, float rough, float ao, vec3 world, int kind) {
    return env_light_custom(N, Ng, V, albedo, metal, rough, ao, world, env_wet_state(kind), env_wet_response(kind));
}
vec3 env_light_wet_response(vec3 N, vec3 Ng, vec3 V, vec3 albedo, float metal, float rough, float ao, vec3 world, vec4 wet, vec4 response) {
    return env_light_custom(N, Ng, V, albedo, metal, rough, ao, world, wet, response);
}

// Original static/default lighting, kept as a separate function so adding
// surface responses cannot change its arithmetic or shader optimization.
vec3 env_light(vec3 N, vec3 Ng, vec3 V, vec3 albedo, float metal, float rough, float ao, vec3 world) {
    // PBR audit (roadmap Phase 1, HDRI path): keep albedo in the physical
    // range (charcoal ~0.02 .. fresh snow ~0.9) so nothing absorbs or
    // reflects more than real materials do
    if (e_ibl.x > 0.5) albedo = clamp(albedo, vec3(0.02), vec3(0.9));
    if (e_wet.x > 0.0) {
        // rain (roadmap Phase 4a): porous surfaces darken and gloss up, flat
        // ground collects puddles (flat normal, mirror-smooth, non-metal)
        float up = smoothstep(0.6, 0.9, Ng.y);
        float n = env_vnoise(world.xz * 0.22) * 0.65 + env_vnoise(world.xz * 0.9) * 0.35;
        float puddle = smoothstep(0.6, 0.65, n + (e_wet.y - 0.5) * 0.5) * up * min(e_wet.x * 1.2, 1.0);
        float damp = e_wet.x * mix(0.6, 1.0, up);
        albedo *= mix(1.0, 0.6, damp * (1.0 - metal));
        rough = mix(rough, rough * 0.5, damp);
        rough = mix(rough, 0.03, puddle);
        albedo *= 1.0 - 0.35 * puddle;
        N = normalize(mix(N, Ng, puddle));
        metal *= 1.0 - puddle;
    }
    vec3 f0 = mix(vec3(0.04), albedo, metal);
    vec3 L = normalize(-u_sun_dir.xyz);
    float ndl = max(dot(N, L), 0.0);
    vec3 lit = vec3(0.0);
    float sh = env_shadow(world, Ng, max(dot(Ng, L), 0.0));
    if (ndl > 0.0) {
        vec3 hv = L + V;
        vec3 H = hv / max(length(hv), 1e-5);
        float ndv = max(dot(N, V), 1e-4);
        float ndh = max(dot(N, H), 0.0);
        float vdh = clamp(dot(V, H), 0.0, 1.0);
        vec3 F = env_F_schlick(vdh, f0);
        float D = env_D_ggx(ndh, rough * rough);
        if (g_aniso.w != 0.0) {
            vec3 Ta = normalize(g_aniso.xyz - N * dot(N, g_aniso.xyz));
            vec3 Ba = cross(N, Ta);
            float a = rough * rough;
            float at = max(a * (1.0 + g_aniso.w), 0.002), ab = max(a * (1.0 - g_aniso.w), 0.002);
            D = env_D_ggx_aniso(dot(Ta, H), dot(Ba, H), ndh, at, ab);
        }
        vec3 spec = D * env_G_smith(ndv, ndl, rough) * F / (4.0 * ndv * ndl + 1e-4);
        vec3 kd = (1.0 - F) * (1.0 - metal);
        lit += (kd * albedo / ENV_PI + spec) * ndl * ENV_PI * u_sun_color.rgb * sh;
    }
    float hemi = N.y * 0.5 + 0.5;
    vec3 sky_amb = mix(e_sky_horizon.rgb, e_sky_zenith.rgb, 0.5) * e_sky_horizon.w;
    vec3 gnd_amb = e_sky_ground.rgb * e_sky_ground.w + u_sun_color.rgb * e_sky_ground.w * 0.08;
    vec3 amb = mix(gnd_amb, sky_amb, hemi) + u_ambient.rgb;
    // Image-based ambient from the analytic sky probe (split sum): the
    // reflection is prefiltered by fading the sharp sky toward the hemisphere
    // irradiance with roughness, below-horizon reflections take the ground
    // bounce, and Karis' analytic environment BRDF scales f0. Diffuse gets
    // what the specular lobe does not reflect (energy conserving).
    vec3 R = reflect(-V, N);
    if (g_aniso.w != 0.0) {
        // bent reflection vector (Revie 2012, as in Filament): reflect about
        // the normal tilted toward the plane of the stretch direction
        vec3 Ta = normalize(g_aniso.xyz - N * dot(N, g_aniso.xyz));
        vec3 dir = g_aniso.w >= 0.0 ? cross(N, Ta) : Ta;
        vec3 at = cross(dir, V);
        vec3 an = cross(at, dir);
        float bend = abs(g_aniso.w) * clamp(5.0 * rough, 0.0, 1.0);
        R = reflect(-V, normalize(mix(N, an, bend)));
    }
    float ndv = max(dot(N, V), 1e-4);
    float r2 = rough * rough;
    vec3 sky_R = env_sky(normalize(vec3(R.x, max(R.y, 0.02), R.z)), false);
    vec3 env_spec = mix(sky_R, mix(gnd_amb, sky_amb, R.y * 0.5 + 0.5), clamp(r2 * 1.4, 0.0, 1.0));
    env_spec = mix(gnd_amb, env_spec, smoothstep(-0.15, 0.1, R.y));
    vec4 rc = rough * vec4(-1.0, -0.0275, -0.572, 0.022) + vec4(1.0, 0.0425, 1.04, -0.04);
    float a004 = min(rc.x * rc.x, exp2(-9.28 * ndv)) * rc.x + rc.y;
    vec2 AB = vec2(-1.04, 1.04) * a004 + rc.zw;
    vec3 Fa = f0 * AB.x + AB.y;
    if (e_ibl.x > 0.5) {
        // HDRI probe (gl3d_ibl.odin): SH9 diffuse and the prefiltered GGX cube,
        // levelled to the look's sky ambient and blended with the analytic probe
        vec3 ibl_amb = vec3(0.0);
        float x = N.x, y = N.y, z = N.z;
        ibl_amb += e_ibl_sh[0].rgb * 0.282095;
        ibl_amb += e_ibl_sh[1].rgb * 0.488603 * y + e_ibl_sh[2].rgb * 0.488603 * z + e_ibl_sh[3].rgb * 0.488603 * x;
        ibl_amb += e_ibl_sh[4].rgb * 1.092548 * x * y + e_ibl_sh[5].rgb * 1.092548 * y * z;
        ibl_amb += e_ibl_sh[6].rgb * 0.315392 * (3.0 * z * z - 1.0) + e_ibl_sh[7].rgb * 1.092548 * x * z;
        ibl_amb += e_ibl_sh[8].rgb * 0.546274 * (x * x - y * y);
        ibl_amb = max(ibl_amb, vec3(0.0)) * e_ibl.z + u_ambient.rgb;
        vec3 ibl_spec = textureLod(u_ibl, R, rough * e_ibl.w).rgb * e_ibl.z;
        amb = mix(amb, ibl_amb, e_ibl.y);
        env_spec = mix(env_spec, ibl_spec, e_ibl.y);
        // multiple-scattering GGX energy compensation (Fdez-Aguera 2019):
        // rough metals no longer lose the energy single-scatter GGX drops
        float Ess = AB.x + AB.y;
        Fa *= 1.0 + f0 * (1.0 / max(Ess, 1e-3) - 1.0);
    }
    // baked sky visibility (interiors): the sky ambient seen along N, the
    // sky reflected along R (screen-space reflections are not occluded)
    vec3 sky_spec = env_spec;
    env_spec = env_spec * env_skyvis(world, Ng, R) + env_irradiance(world, Ng, R);
    // local reflection probes replace that inside their boxes: each weighs
    // its influence, normalised where they overlap past 1 (r3d_refprobe_blend)
    vec4 rp = env_refprobe(u_refp0, 0, world, R, rough, sky_spec)
            + env_refprobe(u_refp1, 1, world, R, rough, sky_spec)
            + env_refprobe(u_refp2, 2, world, R, rough, sky_spec)
            + env_refprobe(u_refp3, 3, world, R, rough, sky_spec);
    if (rp.w > 0.0) env_spec = mix(env_spec, rp.rgb / rp.w, min(rp.w, 1.0));
    vec4 ssr = env_ssr(world, R, rough, N, Fa);
    env_spec = mix(env_spec, ssr.rgb, ssr.a);
    vec3 kd = (1.0 - Fa) * (1.0 - metal);
    // occlude ambient a bit where the sun is shadowed (cheap sky occlusion);
    // specular occlusion follows Lagarde's approximation from the AO term
    float occ = ao * mix(0.75, 1.0, sh);
    float spec_occ = clamp(pow(ndv + occ, exp2(-16.0 * r2 - 1.0)) - 1.0 + occ, 0.0, 1.0);
    occ *= env_skyvis(world, Ng, N);
    // diffuse indirect: the sky ambient (sky-visibility occluded) and the
    // baked bounce volume, or inside the probe grid its irradiance, which
    // holds both (gl3d_probegrid.odin)
    vec3 ind = amb * occ + env_irradiance(world, Ng, N) * ao;
    vec4 pg = env_probegrid(world, Ng, N);
    if (pg.a > 0.0) ind = mix(ind, pg.rgb * ao, pg.a);
    lit += kd * albedo * ind + Fa * env_spec * spec_occ;
    lit += kd * albedo * env_gi(world) * ao; // screen-space bounce (roadmap Phase 4b)
    lit += env_cluster_lights(N, V, albedo, metal, rough, f0, world); // point and spot lights (GL 4.3+)
    return env_apply_fog(lit, world);
}
`

GL3D_ENV_SKY_VERT :: `#version 330 core
out vec2 v_ndc;
void main() {
    vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
    v_ndc = p;
    gl_Position = vec4(p, 1.0, 1.0);
}
`

GL3D_ENV_SKY_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec2 v_ndc;
uniform mat4 u_inv_vp;
out vec4 frag_color;
void main() {
    vec4 far_pt = u_inv_vp * vec4(v_ndc, 1.0, 1.0);
    vec3 dir = normalize(far_pt.xyz / far_pt.w - u_camera_pos.xyz);
    frag_color = vec4(env_sky(dir, true), 1.0);
}
`

// Quarter-resolution god rays (half width x half height): reconstruct the
// world position from the scene depth, march 16 jittered shadow taps, store
// the fogged in-scatter + view depth; the composite upsamples it bilaterally.
// Same maths as the forward env_volumetric (sky pixels get none, as before).
GL3D_VOL_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec2 v_uv;
uniform sampler2D u_depth;
uniform mat4 u_inv_vp;
uniform vec2 u_near_far;
out vec4 frag_color;
void main() {
    float d = texture(u_depth, v_uv).r;
    if (d >= 0.99999) { frag_color = vec4(0.0, 0.0, 0.0, 1e6); return; }
    vec4 w = u_inv_vp * vec4(vec3(v_uv, d) * 2.0 - 1.0, 1.0);
    vec3 world = w.xyz / w.w;
    float n = u_near_far.x, f = u_near_far.y;
    float z = 2.0 * n * f / (f + n - (2.0 * d - 1.0) * (f - n));
    float jitter = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    vec3 rd;
    float fog = env_fog_amount(world, rd);
    frag_color = vec4(env_volumetric_march(world, 16, jitter) * (1.0 - fog), z);
}
`

GL3D_Env :: struct {
    settings:   R3D_Env_Settings,
    vol_post:   bool, // god rays in the renderer's quarter-res pass (default) instead of per lit pixel
    csm:        R3D_Csm,
    ubo:        u32,
    csm_tex:    u32,
    csm_fbo:    u32,
    csm_raw_sampler: u32, // nearest, no depth compare (PCSS blocker search)
    sky_prog:   u32,
    sky_vao:    u32,
    loc_inv_vp: i32,
    shadows:    bool,
    uniforms:   GL3D_Env_Uniforms,
    stagger:    R3D_Csm_Stagger, // opt-in far-cascade staggering (stagger.on)
    ibl:        GL3D_Ibl,        // HDRI probe (gl3d_ibl.odin)
    lights:     GL3D_Lights,     // clustered point/spot lights (gl3d_lights.odin)
    atmo:       GL3D_Atmo,       // Hillaire sky LUTs (gl3d_atmo.odin), built when atmo_blend > 0
    skyvis_tex: u32,             // sky-visibility volume (gl3d_env_set_sky_vis), 0 = none
    irr_tex:    [3]u32,          // irradiance volume per colour channel (gl3d_env_set_irradiance)
    refp_tex:   [GL3D_ENV_REFPROBES]u32, // local reflection probes (gl3d_env_set_reflection_probe, gl3d_refprobe_live_*)
    refp_size:  [GL3D_ENV_REFPROBES]i32, // face size of each slot's cube (0: unallocated)
    refp_prog:  u32,             // the GGX prefilter (built on first use)
    pg_tex:     u32,             // probe grid data (gl3d_env_set_probe_grid)
    pg_w, pg_h: i32,
    pg_version: u64,             // the grid version last uploaded
    pg_tex3:    u32,             // the SH slabs for the filtered mode (no visibility)
    pg_filtered: bool,           // the last upload was for the filtered mode
    ssr_linear: bool,            // screen-space reflections: the old linear march instead of Hi-Z (A/B)
}

// Whether cascade c must be drawn this frame (always, unless staggering skips it).
gl3d_env_cascade_due :: proc(env: ^GL3D_Env, c: int) -> bool {
    return !env.stagger.on || env.stagger.due[c]
}

// Bind the Env block and the cascade sampler of a program that includes
// GL3D_ENV_BLOCK (no-op for programs without them).
gl3d_env_bind_program :: proc(prog: u32) {
    bi := gl.GetUniformBlockIndex(prog, "Env")
    if bi != gl.INVALID_INDEX { gl.UniformBlockBinding(prog, bi, GL3D_ENV_BINDING) }
    fi := gl.GetUniformBlockIndex(prog, "Frame")
    if fi != gl.INVALID_INDEX { gl.UniformBlockBinding(prog, fi, 0) }
    if sv := gl.GetUniformLocation(prog, "u_skyview"); sv >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(sv, GL3D_ENV_SKYVIEW_UNIT)
        gl.UseProgram(0)
    }
    if gi := gl.GetUniformLocation(prog, "u_gi"); gi >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(gi, GL3D_ENV_GI_UNIT)
        gl.UseProgram(0)
    }
    if sv := gl.GetUniformLocation(prog, "u_skyvis"); sv >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(sv, GL3D_ENV_SKYVIS_UNIT)
        gl.UseProgram(0)
    }
    for name, c in ([3]cstring{"u_irr_r", "u_irr_g", "u_irr_b"}) {
        if loc := gl.GetUniformLocation(prog, name); loc >= 0 {
            gl.UseProgram(prog)
            gl.Uniform1i(loc, i32(GL3D_ENV_IRR_UNIT + c))
            gl.UseProgram(0)
        }
    }
    for name, k in ([GL3D_ENV_REFPROBES]cstring{"u_refp0", "u_refp1", "u_refp2", "u_refp3"}) {
        if loc := gl.GetUniformLocation(prog, name); loc >= 0 {
            gl.UseProgram(prog)
            gl.Uniform1i(loc, i32(GL3D_ENV_REFPROBE_UNITS[k]))
            gl.UseProgram(0)
        }
    }
    if pg := gl.GetUniformLocation(prog, "u_pgrid"); pg >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(pg, GL3D_ENV_PGRID_UNIT)
        gl.UseProgram(0)
    }
    if pg := gl.GetUniformLocation(prog, "u_pgrid3"); pg >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(pg, GL3D_ENV_PGRID3_UNIT)
        gl.UseProgram(0)
    }
    if hz := gl.GetUniformLocation(prog, "u_hiz"); hz >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(hz, GL3D_ENV_HIZ_UNIT)
        gl.UseProgram(0)
    }
    if sr := gl.GetUniformLocation(prog, "u_ssr_color"); sr >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(sr, GL3D_ENV_SSR_UNIT)
        gl.UseProgram(0)
    }
    if cw := gl.GetUniformLocation(prog, "u_cloud_weather"); cw >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(cw, GL3D_ENV_CLOUD_UNIT)
        gl.UseProgram(0)
    }
    loc := gl.GetUniformLocation(prog, "u_csm")
    if loc >= 0 {
        gl.UseProgram(prog)
        gl.Uniform1i(loc, GL3D_ENV_CSM_UNIT)
        if raw := gl.GetUniformLocation(prog, "u_csm_raw"); raw >= 0 { gl.Uniform1i(raw, GL3D_ENV_CSM_RAW_UNIT) }
        if ibl := gl.GetUniformLocation(prog, "u_ibl"); ibl >= 0 { gl.Uniform1i(ibl, GL3D_ENV_IBL_UNIT) }
        if ps := gl.GetUniformLocation(prog, "u_point_shadow"); ps >= 0 { gl.Uniform1i(ps, GL3D_ENV_POINT_SHADOW_UNIT) }
        gl.UseProgram(0)
    }
}

gl3d_env_init :: proc(env: ^GL3D_Env, csm_res := 2048) -> bool {
    env.settings = r3d_env_default()
    env.csm = r3d_csm_default()
    env.csm.res = csm_res
    env.shadows = true
    env.vol_post = true

    ok: bool
    env.sky_prog, ok = gl3d_build_program(GL3D_ENV_SKY_VERT, GL3D_ENV_SKY_FRAG)
    if !ok { report_eprintln("gl3d_env: sky program failed"); return false }
    gl3d_env_bind_program(env.sky_prog)
    env.loc_inv_vp = gl.GetUniformLocation(env.sky_prog, "u_inv_vp")
    gl.GenVertexArrays(1, &env.sky_vao)

    gl.GenBuffers(1, &env.ubo)
    gl.BindBuffer(gl.UNIFORM_BUFFER, env.ubo)
    gl.BufferData(gl.UNIFORM_BUFFER, size_of(GL3D_Env_Uniforms), nil, gl.DYNAMIC_DRAW)
    gl.BindBuffer(gl.UNIFORM_BUFFER, 0)

    res := i32(csm_res)
    gl.GenTextures(1, &env.csm_tex)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, env.csm_tex)
    gl.TexImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.DEPTH_COMPONENT24, res, res, R3D_CSM_CASCADES, 0, gl.DEPTH_COMPONENT, gl.FLOAT, nil)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_COMPARE_FUNC, gl.LEQUAL)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, 0)
    gl.GenFramebuffers(1, &env.csm_fbo)
    gl.BindFramebuffer(gl.FRAMEBUFFER, env.csm_fbo)
    gl.FramebufferTextureLayer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, env.csm_tex, 0, 0)
    gl.DrawBuffer(gl.NONE)
    gl.ReadBuffer(gl.NONE)
    status := gl.CheckFramebufferStatus(gl.FRAMEBUFFER)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
    if status != gl.FRAMEBUFFER_COMPLETE { report_eprintln("gl3d_env: cascade framebuffer incomplete", status); return false }
    return true
}

gl3d_env_destroy :: proc(env: ^GL3D_Env) {
    gl.DeleteProgram(env.sky_prog)
    gl.DeleteVertexArrays(1, &env.sky_vao)
    gl.DeleteBuffers(1, &env.ubo)
    gl.DeleteTextures(1, &env.csm_tex)
    if env.csm_raw_sampler != 0 { gl.DeleteSamplers(1, &env.csm_raw_sampler) }
    gl.DeleteFramebuffers(1, &env.csm_fbo)
    gl3d_env_free_hdri(env)
    gl3d_lights_free(&env.lights)
    gl3d_atmo_free(&env.atmo)
    if env.skyvis_tex != 0 { gl.DeleteTextures(1, &env.skyvis_tex) }
    for &t in env.irr_tex { if t != 0 { gl.DeleteTextures(1, &t) } }
    for &t in env.refp_tex { if t != 0 { gl.DeleteTextures(1, &t) } }
    if env.refp_prog != 0 { gl.DeleteProgram(env.refp_prog) }
    if env.pg_tex != 0 { gl.DeleteTextures(1, &env.pg_tex) }
    if env.pg_tex3 != 0 { gl.DeleteTextures(1, &env.pg_tex3) }
    env^ = {}
}

// Fit the cascades to the camera and upload the Env block (and the Frame
// block, so the sun and camera match this frame). Binds both.
gl3d_env_update :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, cam: ^R3D_Camera) {
    aspect := gl3d_aspect(r)
    r3d_csm_update(&env.csm, cam, aspect, r.sun.direction)
    r3d_csm_stagger_apply(&env.stagger, &env.csm)
    s := &env.settings
    u := &env.uniforms
    for i in 0 ..< R3D_CSM_CASCADES { u.csm_vp[i] = env.csm.light_vp[i] }
    u.csm_splits = {env.csm.splits[1], env.csm.splits[2], env.csm.splits[3], env.shadows ? 1 : 0}
    u.csm_params = {s.shadow_normal_offset, s.shadow_bias, s.shadow_blend, s.shadow_pcf}
    u.csm_texel = {env.csm.texel_world[0], env.csm.texel_world[1], env.csm.texel_world[2], 0}
    _, _, fwd := r3d_camera_basis(cam)
    u.cam_fwd = {fwd.x, fwd.y, fwd.z, 0}
    u.fog = {s.fog_density, s.fog_falloff, s.fog_base_height, s.fog_start}
    u.fog2 = {s.fog_max, s.fog_sun_scatter, s.fog_sun_power, env.shadows ? s.vol_density : 0}
    u.sky = {s.sun_disc_cos, s.sun_disc_power, s.mie_strength, s.mie_g}
    u.sky_ground = {s.sky_ground.x, s.sky_ground.y, s.sky_ground.z, s.ambient_ground}
    u.sky_zenith = {s.sky_zenith.x, s.sky_zenith.y, s.sky_zenith.z, s.sky_curve}
    u.sky_horizon = {s.sky_horizon.x, s.sky_horizon.y, s.sky_horizon.z, s.ambient_sky}
    vol_on := env.shadows && s.vol_density > 0
    post := vol_on && env.vol_post && gl3d_vol_ready(r)
    u.csm_pcss = {s.shadow_pcss, GL3D_PCSS_MAX_TEXELS, post ? 1 : 0, 0}
    r.vol_post = post
    r.froxel.light_scale = s.vol_light > 0 ? s.vol_light : 1
    ibl_on := env.ibl.ok && s.ibl_blend > 0
    u.ibl = {ibl_on ? 1 : 0, s.ibl_blend, ibl_on ? r3d_ibl_level(env.ibl.sh, s, r.ambient) : 0, GL3D_IBL_MIPS - 1}
    for k in 0 ..< 9 { u.ibl_sh[k] = {env.ibl.sh[k].x, env.ibl.sh[k].y, env.ibl.sh[k].z, 0} }
    lights_on := gl3d_lights_cull(&env.lights, cam, aspect)
    far := env.lights.far > 0 ? env.lights.far : 300
    u.cluster = {lights_on ? 1 : 0, max(cam.near_z, 0.05), min(far, cam.far_z), f32(env.lights.culled)}
    u.cluster_screen = {f32(r.width), f32(r.height), 0, 0}
    atmo_on := false
    if s.atmo_blend > 0 {
        sd := r.sun.direction
        atmo_on = gl3d_atmo_update(r, &env.atmo, s.atmo_altitude_km + cam.position.y * 0.001, {-sd.x, -sd.y, -sd.z})
    }
    u.atmo = {atmo_on ? s.atmo_blend : 0, s.atmo_intensity > 0 ? s.atmo_intensity : 1, 0, 0}
    C := &r.cloud
    C.coverage = 0
    if s.cloud_coverage > 0 && gl3d_clouds_prepare(r) {
        C.coverage = s.cloud_coverage
        C.density = s.cloud_density > 0 ? s.cloud_density : 1
        C.base = s.cloud_base > 0 ? s.cloud_base : 1500
        C.thickness = s.cloud_thickness > 0 ? s.cloud_thickness : 1200
        C.wind_x, C.wind_z = s.cloud_wind.x, s.cloud_wind.y
    }
    tsec := f32(C.frame) / 60
    u.cloud = {C.coverage, C.density, C.base, C.thickness}
    u.cloud2 = {C.wind_x * tsec, C.wind_z * tsec, s.cloud_shadow, s.cloud_sun > 0 ? s.cloud_sun : 1}
    ssr_on := s.ssr > 0 && r.taa && r.taa_valid && r.taa_tex[0] != 0
    if ssr_on {
        gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_SSR_UNIT)
        gl.BindTexture(gl.TEXTURE_2D, r.taa_tex[1 - r.taa_cur]) // last frame's resolve (a = view depth)
        gl.ActiveTexture(gl.TEXTURE0)
    }
    u.prev_vp = r.taa_prev_vp
    u.ssr = {ssr_on ? s.ssr : 0, 40, fract_f32(f32(r.taa_index) * 0.618034), 0.3} // foliage (rough >= 0.3) never traces
    // Hi-Z march (GL 4.3+): the pyramid is built at the end of every frame
    // while SSR wants it; the linear march stays the fallback
    r.hiz.ssr = s.ssr > 0 && r.taa && !env.ssr_linear && gl3d_has_compute()
    H := &r.hiz
    hiz_on := ssr_on && H.ssr && H.valid && H.tex != 0
    u.hiz_p = {}
    if hiz_on {
        u.hiz_vp = H.vp
        u.hiz_p = {f32(H.size.x), f32(H.size.y), f32(H.levels), 1}
        gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_HIZ_UNIT)
        gl.BindTexture(gl.TEXTURE_2D, H.tex)
        gl.BindSampler(GL3D_ENV_HIZ_UNIT, 0)
        gl.ActiveTexture(gl.TEXTURE0)
    }
    u.wet = {s.wetness, s.puddles > 0 ? s.puddles : 0.5, 0, 0}
    // Static looks feed the same authored state to every kind. Simulated zero
    // puddles stay zero (z marks dynamic mode); no values leak across toggles.
    u.wet_pavement, u.wet_dirt = u.wet, u.wet
    if s.wetness_simulated {
        d := s.wetness_surfaces[.Default]
        p := s.wetness_surfaces[.Pavement]
        e := s.wetness_surfaces[.Dirt]
        u.wet = {d.wetness, d.puddles, 1, 0}
        u.wet_pavement = {p.wetness, p.puddles, 1, 0}
        u.wet_dirt = {e.wetness, e.puddles, 1, 0}
    }
    gi_on := s.gi > 0 && gl3d_ssgi_update(r)
    u.gi = {gi_on ? s.gi : 0, 0, 0, 0}
    gl.BindBuffer(gl.UNIFORM_BUFFER, env.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(GL3D_Env_Uniforms), u)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, GL3D_ENV_BINDING, env.ubo)
    gl3d_env_upload_frame(r)
}

// Upload the renderer's Frame block for its current camera and sun.
gl3d_env_upload_frame :: proc(r: ^GL3D_Renderer) {
    aspect := gl3d_aspect(r)
    frame := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &frame)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, 0, r.ubo)
}

// Bind the cascade array and Env block for drawing lit geometry.
gl3d_env_bind :: proc(env: ^GL3D_Env) {
    gl.BindBufferBase(gl.UNIFORM_BUFFER, GL3D_ENV_BINDING, env.ubo)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_CSM_UNIT)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, env.csm_tex)
    if env.csm_raw_sampler == 0 {
        gl.GenSamplers(1, &env.csm_raw_sampler)
        gl.SamplerParameteri(env.csm_raw_sampler, gl.TEXTURE_COMPARE_MODE, gl.NONE)
        gl.SamplerParameteri(env.csm_raw_sampler, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.SamplerParameteri(env.csm_raw_sampler, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.SamplerParameteri(env.csm_raw_sampler, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.SamplerParameteri(env.csm_raw_sampler, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_CSM_RAW_UNIT)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, env.csm_tex)
    gl.BindSampler(GL3D_ENV_CSM_RAW_UNIT, env.csm_raw_sampler)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_IBL_UNIT)
    gl.BindTexture(gl.TEXTURE_CUBE_MAP, env.ibl.cube)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_SKYVIS_UNIT)
    gl.BindTexture(gl.TEXTURE_3D, env.skyvis_tex)
    for c in 0 ..< 3 {
        gl.ActiveTexture(gl.TEXTURE0 + u32(GL3D_ENV_IRR_UNIT + c))
        gl.BindTexture(gl.TEXTURE_3D, env.irr_tex[c])
    }
    for k in 0 ..< GL3D_ENV_REFPROBES {
        gl.ActiveTexture(gl.TEXTURE0 + u32(GL3D_ENV_REFPROBE_UNITS[k]))
        gl.BindTexture(gl.TEXTURE_CUBE_MAP, env.refp_tex[k])
    }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_PGRID_UNIT)
    gl.BindTexture(gl.TEXTURE_2D, env.pg_tex)
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_PGRID3_UNIT)
    gl.BindTexture(gl.TEXTURE_3D, env.pg_tex3)
    if gl3d_has_compute() {
        gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_POINT_SHADOW_UNIT)
        gl.BindTexture(gl.TEXTURE_CUBE_MAP_ARRAY, env.lights.shadow_tex)
    }
    gl.ActiveTexture(gl.TEXTURE0)
}

// Largest PCSS filter radius in cascade texels (bounds the blocker search).
GL3D_PCSS_MAX_TEXELS :: 10.0

// Render target for cascade c; draw casters with env.csm.light_vp[c].
gl3d_env_shadow_begin :: proc(env: ^GL3D_Env, c: int) {
    gl3d_prof_shadows_begin()
    // the array is about to be a render target: unbind it from the sampling units
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_ENV_CSM_RAW_UNIT)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, 0)
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindFramebuffer(gl.FRAMEBUFFER, env.csm_fbo)
    gl.FramebufferTextureLayer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, env.csm_tex, 0, i32(c))
    res := i32(env.csm.res)
    gl.Viewport(0, 0, res, res)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthFunc(gl.LESS)
    gl.DepthMask(true)
    gl.Disable(gl.BLEND)
    gl.Disable(gl.CULL_FACE)
    gl.Clear(gl.DEPTH_BUFFER_BIT)
    gl.Enable(gl.POLYGON_OFFSET_FILL)
    gl.PolygonOffset(1.5, 2.0)
}

gl3d_env_shadow_end :: proc(r: ^GL3D_Renderer) {
    gl3d_prof_shadows_end()
    gl.Disable(gl.POLYGON_OFFSET_FILL)
    gl.BindFramebuffer(gl.FRAMEBUFFER, 0)
}

// Draw the sky behind everything. Call right after gl3d_begin_frame.
gl3d_env_draw_sky :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env) {
    gl3d_env_upload_frame(r)
    gl3d_env_bind(env)
    aspect := gl3d_aspect(r)
    vp := r3d_camera_view_proj(&r.camera, aspect, false)
    inv := linalg.inverse(vp)
    gl.DepthMask(false)
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.BLEND)
    gl.UseProgram(env.sky_prog)
    gl.UniformMatrix4fv(env.loc_inv_vp, 1, false, &inv[0][0])
    gl.BindVertexArray(env.sky_vao)
    gl.DrawArrays(gl.TRIANGLES, 0, 3)
    gl.BindVertexArray(0)
    gl.Enable(gl.DEPTH_TEST)
    gl.DepthMask(true)
    gl.Enable(gl.BLEND)
}

GL3D_ENV_SKYVIS_UNIT :: 9

// Sky-visibility volume (roadmap Phase 9d): upload a baked volume placed in
// the world by `model` (volume space -> world, rigid). The env lighting then
// scales the sky ambient and image-based light by it. One volume at a time;
// nil clears it.
gl3d_env_set_sky_vis :: proc(env: ^GL3D_Env, sv: ^R3D_Sky_Vis, model := linalg.MATRIX4F32_IDENTITY, normal_offset: f32 = 0, edge_fade: f32 = 1) {
    u := &env.uniforms
    if sv == nil || len(sv.data) == 0 {
        if env.skyvis_tex != 0 { gl.DeleteTextures(1, &env.skyvis_tex); env.skyvis_tex = 0 }
        u.skyvis_p = {}
        return
    }
    if env.skyvis_tex == 0 { gl.GenTextures(1, &env.skyvis_tex) }
    gl.BindTexture(gl.TEXTURE_3D, env.skyvis_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RGBA8, i32(sv.res.x), i32(sv.res.y), i32(sv.res.z), 0, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(sv.data))
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
    gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    gl.BindTexture(gl.TEXTURE_3D, 0)
    ext := r3d_skyvis_extent(sv)
    inv := linalg.matrix4_inverse(model)
    to_uvw := linalg.matrix4_scale(1 / ext) * linalg.matrix4_translate(-sv.origin)
    u.skyvis = to_uvw * inv
    rot := inv
    rot[0, 3], rot[1, 3], rot[2, 3] = 0, 0, 0
    u.skyvis_rot = rot
    u.skyvis_p = {1, normal_offset > 0 ? normal_offset : sv.voxel * 0.6, edge_fade, 0}
    u.skyvis_size = {ext.x, ext.y, ext.z, 0}
}

GL3D_ENV_IRR_UNIT :: 16 // 16, 17, 18: the irradiance volume's r, g, b

// Baked irradiance volume (r3d_irradiance.odin): upload one placed in the
// world by `model` (volume space -> world, rigid); the env lighting adds its
// bounce light to the ambient, scaled by strength. nil clears it.
gl3d_env_set_irradiance :: proc(env: ^GL3D_Env, v: ^R3D_Irradiance_Volume, model := linalg.MATRIX4F32_IDENTITY, strength: f32 = 1, normal_offset: f32 = 0, edge_fade: f32 = 1) {
    u := &env.uniforms
    if v == nil || len(v.data[0]) == 0 {
        for &t in env.irr_tex { if t != 0 { gl.DeleteTextures(1, &t); t = 0 } }
        u.irr_p = {}
        return
    }
    for c in 0 ..< 3 {
        if env.irr_tex[c] == 0 { gl.GenTextures(1, &env.irr_tex[c]) }
        gl.BindTexture(gl.TEXTURE_3D, env.irr_tex[c])
        gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RGBA16F, i32(v.res.x), i32(v.res.y), i32(v.res.z), 0, gl.RGBA, gl.FLOAT, raw_data(v.data[c]))
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
    }
    gl.BindTexture(gl.TEXTURE_3D, 0)
    ext := [3]f32{f32(v.res.x), f32(v.res.y), f32(v.res.z)} * v.voxel
    inv := linalg.matrix4_inverse(model)
    u.irr = linalg.matrix4_scale(1 / ext) * linalg.matrix4_translate(-v.origin) * inv
    rot := inv
    rot[0, 3], rot[1, 3], rot[2, 3] = 0, 0, 0
    u.irr_rot = rot
    u.irr_p = {1, normal_offset > 0 ? normal_offset : v.voxel * 0.6, edge_fade, strength}
    u.irr_size = {ext.x, ext.y, ext.z, 0}
}

// Sky ambient (the env_light term before occlusion) seen by a surface facing
// n, from this frame's Env and Frame uniforms (after gl3d_env_update): for
// bakes that must match the live lighting.
gl3d_env_ambient :: proc(r: ^GL3D_Renderer, env: ^GL3D_Env, n: [3]f32) -> [3]f32 {
    u := &env.uniforms
    sun := r.sun.color
    hemi := n.y * 0.5 + 0.5
    sky := linalg.lerp(u.sky_horizon.xyz, u.sky_zenith.xyz, 0.5) * u.sky_horizon.w
    gnd := u.sky_ground.xyz * u.sky_ground.w + sun * u.sky_ground.w * 0.08
    amb := linalg.lerp(gnd, sky, hemi) + r.ambient
    if u.ibl.x > 0.5 {
        sh: R3D_SH9
        for k in 0 ..< 9 { sh[k] = u.ibl_sh[k].xyz }
        ibl := linalg.max(r3d_sh9_eval(sh, n), [3]f32{0, 0, 0}) * u.ibl.z + r.ambient
        amb = linalg.lerp(amb, ibl, u.ibl.y)
    }
    return amb
}

// Upload env.uniforms again (after gl3d_env_set_sky_vis or
// gl3d_env_set_irradiance between gl3d_env_update and the draws).
gl3d_env_upload_uniforms :: proc(env: ^GL3D_Env) {
    gl.BindBuffer(gl.UNIFORM_BUFFER, env.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(GL3D_Env_Uniforms), &env.uniforms)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, GL3D_ENV_BINDING, env.ubo)
}
