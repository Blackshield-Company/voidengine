package voidengine

// ============================================================================
// gl3d_pbr — PBR-lite + GPU skinning for R3D_Model on the OpenGL 3.3 backend.
//
// Additive to gl3d.odin: it reuses the renderer's Frame UBO (camera, sun,
// point lights, fog, sky), its sun shadow map and its HDR target + post
// chain, and brings its own programs, a joint-matrix UBO and model buffers.
//
// Shading: metallic-roughness GGX (Trowbridge-Reitz D, Smith-Schlick G,
// Schlick F), tangent-space normal maps, ORM / glTF metallic-roughness
// (G = roughness, B = metallic) and separate occlusion (R), emissive,
// alpha mask, double-sided. Color maps are sampled from sRGB textures, data
// maps from linear ones; lighting runs in linear HDR and the composite pass
// tonemaps + applies gamma.
//
// Frame order:
//   gl3d_shadow_pass_begin(r, center)
//   gl3d_pbr_shadow_begin(r, &pbr); gl3d_pbr_draw_model_shadow(...) (xN)
//   gl3d_shadow_pass_end(r)
//   gl3d_begin_frame(r); gl3d_pbr_draw_model(...) (xN); gl3d_end_frame(r)
// ============================================================================

import "core:fmt"
import "core:strings"
import "core:math"
import "core:math/linalg"
import "core:mem"
import gl "vendor:OpenGL"

GL3D_PBR_MAX_JOINTS :: 128

GL3D_PBR_FRAME_BLOCK :: `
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
`

GL3D_PBR_SKIN_BLOCK :: `
layout(location=0) in vec3  a_pos;
layout(location=1) in vec3  a_normal;
layout(location=2) in vec2  a_uv;
layout(location=3) in vec4  a_tangent;
layout(location=4) in uvec4 a_joints;
layout(location=5) in vec4  a_weights;
layout(location=6) in mat4  a_inst;   // per-instance model matrix (u_instanced)
layout(location=10) in vec4 a_color;  // COLOR_0; constant white when the mesh has none
layout(location=11) in vec4 a_inst_tint; // per-instance tint (u_inst_ext, gl3d_inst.odin)
layout(location=12) in vec4 a_inst_anim; // x: first palette row of the instance's pose (u_instanced == 2)
layout(std140) uniform Joints { mat4 u_joint[128]; };
uniform int  u_inst_ext;       // 1: the instance tint / pose attributes are bound
uniform samplerBuffer u_pal_tex; // baked pose palettes, 4 RGBA32F texels per matrix (GL3D_PAL_UNIT)
mat4 pal_joint(int row) {
    int t = row * 4;
    return mat4(texelFetch(u_pal_tex, t), texelFetch(u_pal_tex, t + 1), texelFetch(u_pal_tex, t + 2), texelFetch(u_pal_tex, t + 3));
}
uniform mat4 u_model;
uniform int  u_skinned;
uniform int  u_instanced;
uniform vec4 u_wind;     // x amplitude (m), y full-bend height (m), z time (s), w 0
uniform vec2 u_wind_dir; // xz, unit
// Foliage sway (r3d_wind_offset mirrors this on the CPU): the bend grows
// with the square of the height above the instance origin (stiff trunk,
// loose crown), a per-instance phase from the origin breaks up the forest,
// and a faster position-hashed flutter moves the leaf tips.
uniform vec4 u_push[2];  // bodies pushing plants aside: xyz centre, w radius (0 = off; roadmap Phase 8b)
// The sway at time t with the bodies p0, p1 (the foliage motion pass evaluates
// it at this frame's and last frame's time and bodies).
vec3 wind_offset_at(vec3 world, vec3 origin, float t, vec4 p0, vec4 p1) {
    if (u_wind.x <= 0.0) return vec3(0.0);
    float h = clamp((world.y - origin.y) / max(u_wind.y, 1e-3), 0.0, 1.0);
    float bend = h * h;
    float phase = dot(origin.xz, vec2(0.37, 0.71));
    float sway = sin(t * 1.1 + phase) * 0.6 + sin(t * 2.3 + phase * 1.7) * 0.25 + 0.15;
    float flutter = sin(t * 7.0 + dot(world, vec3(3.1, 1.7, 2.3)) + phase) * 0.15 * bend * h;
    vec3 off = vec3(u_wind_dir.x, 0.0, u_wind_dir.y) * (u_wind.x * (sway * bend + flutter));
    // interaction: short plants (full bend below 1.5 m) lean away from the
    // bodies and flatten a little; the plant's root decides the push so a
    // tuft bends as a whole
    if (u_wind.y < 1.5) {
        for (int i = 0; i < 2; i++) {
            vec4 pu = i == 0 ? p0 : p1;
            float r = pu.w;
            if (r <= 0.0 || abs(origin.y - pu.y) > 2.5) continue;
            vec2 d = origin.xz - pu.xz;
            float l = length(d);
            if (l >= r) continue;
            float k = 1.0 - l / r;
            k *= k;
            vec2 dir = l > 1e-3 ? d / l : vec2(1.0, 0.0);
            float above = max(world.y - origin.y, 0.0); // a lean of up to ~45 degrees
            off.xz += dir * (k * above * 0.9);
            off.y -= k * above * 0.35;
        }
    }
    return off;
}
vec3 wind_offset(vec3 world, vec3 origin) { return wind_offset_at(world, origin, u_wind.z, u_push[0], u_push[1]); }
// Blend shapes (morph3d.odin): the deltas of every target in a float texture
// buffer, texel (target * verts + vertex) * 2 = position delta, + 1 = normal
// delta; up to 8 active targets per draw, applied before skinning.
uniform samplerBuffer u_morph_tex; // unit GL3D_MORPH_UNIT
uniform int   u_morph_n;           // active targets (0 = none)
uniform int   u_morph_verts;
uniform ivec4 u_morph_i[2];        // target indices
uniform vec4  u_morph_w[2];        // their weights
vec3 morph_delta(int k) {
    vec3 d = vec3(0.0);
    for (int i = 0; i < u_morph_n; i++) {
        int t = u_morph_i[i >> 2][i & 3];
        d += u_morph_w[i >> 2][i & 3] * texelFetch(u_morph_tex, (t * u_morph_verts + gl_VertexID) * 2 + k).xyz;
    }
    return d;
}
vec3 morph_pos()    { return u_morph_n > 0 ? a_pos + morph_delta(0) : a_pos; }
vec3 morph_normal() { return u_morph_n > 0 ? a_normal + morph_delta(1) : a_normal; }
mat4 skin_matrix() {
    if (u_instanced == 1) return a_inst * u_model;
    if (u_instanced == 2) { // instanced and skinned from a baked pose palette
        int b = int(a_inst_anim.x + 0.5);
        mat4 p = a_weights.x * pal_joint(b + int(a_joints.x))
               + a_weights.y * pal_joint(b + int(a_joints.y))
               + a_weights.z * pal_joint(b + int(a_joints.z))
               + a_weights.w * pal_joint(b + int(a_joints.w));
        return a_inst * u_model * p;
    }
    if (u_skinned == 0) return u_model;
    mat4 s = a_weights.x * u_joint[a_joints.x]
           + a_weights.y * u_joint[a_joints.y]
           + a_weights.z * u_joint[a_joints.z]
           + a_weights.w * u_joint[a_joints.w];
    return u_model * s;
}
`

GL3D_PBR_VERT :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_PBR_SKIN_BLOCK + `
uniform vec2 u_uv_scale;
out vec3 v_world;
out vec3 v_normal;
out vec4 v_tangent;
out vec2 v_uv;
out vec4 v_color;
out vec4 v_tint;      // per-instance tint (white unless u_inst_ext)
out float v_origin_y; // instance / model origin height (weathering layers)
void main() {
    mat4 m = skin_matrix();
    v_origin_y = m[3].y;
    vec4 world = m * vec4(morph_pos(), 1.0);
    world.xyz += wind_offset(world.xyz, m[3].xyz);
    mat3 m3 = mat3(m);
    v_color   = a_color;
    v_tint    = u_inst_ext == 1 && u_instanced > 0 ? a_inst_tint : vec4(1.0);
    v_world   = world.xyz;
    v_normal  = m3 * morph_normal();
    v_tangent = vec4(m3 * a_tangent.xyz, a_tangent.w);
    v_uv      = a_uv * u_uv_scale;
    gl_Position = u_view_proj * world;
}
`

GL3D_PBR_FRAG :: "#version 330 core\n" + GL3D_PBR_FRAME_BLOCK + GL3D_ENV_BLOCK + GL3D_ENV_FUNCS + `
in vec3 v_world;
in vec3 v_normal;
in vec4 v_tangent;
in vec2 v_uv;
in vec4 v_color;
in vec4 v_tint;
in float v_origin_y;

uniform sampler2D u_base_tex;   // unit 0, sRGB
uniform sampler2D u_mr_tex;     // unit 1, linear (G rough, B metal; ORM R = AO)
uniform sampler2D u_shadow_map; // unit 2
uniform sampler2D u_normal_tex; // unit 3, linear
uniform int u_normal_rg;        // the normal map stores x, y only (BC5): rebuild z
uniform sampler2D u_occ_tex;    // unit 4, linear (R)
uniform sampler2D u_emis_tex;   // unit 5, sRGB

uniform vec4  u_base_color;
uniform vec4  u_mat;       // x metallic, y roughness, z normal scale, w occlusion strength
uniform vec3  u_emissive;
uniform float u_alpha_cutoff; // < 0: opaque
uniform int   u_double_sided;
uniform int   u_blend;
uniform int   u_env;       // 1: outdoor lighting from gl3d_env (CSM, sky, fog)
uniform int   u_vertex_color; // 1: multiply base color by COLOR_0 (off: many packs store wind masks there)
uniform int   u_depth_only;   // 1: depth pre-pass (gl3d_pbr_depth_prepass_begin): alpha test only
uniform float u_detail;    // procedural close-range detail normal strength (0 = off; static outdoor meshes)
uniform int   u_skinned;   // shared with the vertex stage (set per primitive)
uniform vec4  u_cloth;     // x sheen, y wrap, z subsurface tint, w sheen roughness (cloth / skin; 0 = plain PBR)
uniform vec2  u_coat;      // x clearcoat (0 = off), y clearcoat roughness
uniform float u_aniso;     // anisotropy -1..1 along the uv tangent (0 = isotropic; roadmap Phase 7d)
uniform sampler2DArray u_detail_map; // unit 8: authored detail maps (RG normal, A height), r3d_detail.odin
uniform vec4  u_detail_mat; // x layer (< 0: none), y world repeats per metre, z strength
uniform sampler2D u_height_tex; // unit 30, linear (R, 1 = the surface, 0 = the deepest point)
uniform vec4  u_parallax;   // depth in metres of x the detail map, y the height map (0: off); z where it has faded out (m)
uniform vec2  u_weather;    // x weathering strength (0 = off), y model-space height of the ground contact (roadmap Phase 7g)
uniform vec3  u_fade;       // x screen-door coverage in (0, 1) (>= 1: solid; occlusion fades keep the full material), yz pattern shift
// 4x4 ordered-dither threshold in [1/32, 31/32]; the pattern shifts per TAA
// frame so the history resolves the stipple into an even see-through
float fade_threshold(vec2 fc) {
    ivec2 q = (ivec2(fc) + ivec2(u_fade.yz)) & 3;
    int i = q.x + q.y * 4;
    const float B[16] = float[16](0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0, 3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0);
    return (B[i] + 0.5) / 16.0;
}
// 3D value noise with its analytic gradient (Quilez): fine world-space grain
// for the detail normal, no texture fetch and no UV dependence.
float dn_hash(vec3 p) { p = fract(p * 0.1031); p += dot(p, p.zyx + 31.32); return fract((p.x + p.y) * p.z); }
vec3 dn_grad(vec3 x) {
    vec3 p = floor(x), w = fract(x);
    vec3 u = w * w * (3.0 - 2.0 * w), du = 6.0 * w * (1.0 - w);
    float a = dn_hash(p), b = dn_hash(p + vec3(1, 0, 0)), c = dn_hash(p + vec3(0, 1, 0)), d = dn_hash(p + vec3(1, 1, 0));
    float e = dn_hash(p + vec3(0, 0, 1)), f = dn_hash(p + vec3(1, 0, 1)), g = dn_hash(p + vec3(0, 1, 1)), h = dn_hash(p + vec3(1, 1, 1));
    float k1 = b - a, k2 = c - a, k3 = e - a, k4 = a - b - c + d, k5 = a - c - e + g, k6 = a - b - e + f, k7 = -a + b + c - d + e - f - g + h;
    return du * vec3(k1 + k4 * u.y + k6 * u.z + k7 * u.y * u.z,
                     k2 + k5 * u.z + k4 * u.x + k7 * u.z * u.x,
                     k3 + k6 * u.x + k5 * u.y + k7 * u.x * u.y);
}

out vec4 frag_color;

const float PI = 3.14159265;

float shadow_factor(vec3 world, float ndl) {
    if (u_shadow_params.x < 0.5) return 1.0;
    vec4 lp = u_light_view_proj * vec4(world, 1.0);
    vec3 proj = lp.xyz / lp.w;
    vec2 suv = proj.xy * 0.5 + 0.5;
    if (suv.x <= 0.0 || suv.x >= 1.0 || suv.y <= 0.0 || suv.y >= 1.0) return 1.0;
    float current = u_shadow_params.w > 0.5 ? proj.z * 0.5 + 0.5 : proj.z;
    if (current >= 1.0) return 1.0;
    float texel = u_shadow_params.z;
    float bias  = u_shadow_params.y * (1.0 + 3.0 * (1.0 - clamp(ndl, 0.0, 1.0)));
    float sum = 0.0;
    for (int x = -2; x <= 2; ++x) {
        for (int y = -2; y <= 2; ++y) {
            float d = texture(u_shadow_map, suv + vec2(x, y) * texel * 0.75).r;
            sum += (current - bias > d) ? 0.0 : 1.0;
        }
    }
    return sum / 25.0;
}

float D_ggx(float ndh, float a) {
    float a2 = a * a;
    float d = ndh * ndh * (a2 - 1.0) + 1.0;
    return a2 / (PI * d * d + 1e-7);
}
float G_smith(float ndv, float ndl, float rough) {
    float k = (rough + 1.0) * (rough + 1.0) / 8.0;
    float gv = ndv / (ndv * (1.0 - k) + k);
    float gl1 = ndl / (ndl * (1.0 - k) + k);
    return gv * gl1;
}
vec3 F_schlick(float c, vec3 f0) {
    return f0 + (1.0 - f0) * pow(clamp(1.0 - c, 0.0, 1.0), 5.0);
}
vec3 F_schlick_rough(float c, vec3 f0, float rough) {
    return f0 + (max(vec3(1.0 - rough), f0) - f0) * pow(clamp(1.0 - c, 0.0, 1.0), 5.0);
}

// Light colors are treated as irradiance scale (x PI), matching the
// Blinn-Phong paths' brightness so scenes can mix both shaders.
vec3 shade(vec3 N, vec3 V, vec3 L, vec3 albedo, float metal, float rough, vec3 f0) {
    float ndl = max(dot(N, L), 0.0);
    if (ndl <= 0.0) return vec3(0.0);
    vec3  hv  = L + V;
    vec3  H   = hv / max(length(hv), 1e-5);
    float ndv = max(dot(N, V), 1e-4);
    float ndh = max(dot(N, H), 0.0);
    float vdh = clamp(dot(V, H), 0.0, 1.0);
    float a   = rough * rough;
    vec3  F   = F_schlick(vdh, f0);
    vec3  spec = D_ggx(ndh, a) * G_smith(ndv, ndl, rough) * F / (4.0 * ndv * ndl + 1e-4);
    vec3  kd  = (1.0 - F) * (1.0 - metal);
    return (kd * albedo / PI + spec) * ndl * PI;
}

// Parallax occlusion (roadmap Phase 7b, on models): how far below the surface
// a height field is at one place, 0 at the top. Mode 0 is the height map at a
// uv, mode 1 the detail map blended over its three planes at a world point.
float par_depth(int mode, vec3 q, vec3 dx, vec3 dy, vec3 w) {
    if (mode == 0) return 1.0 - textureGrad(u_height_tex, q.xy, dx.xy, dy.xy).r;
    float h = 0.0, L = u_detail_mat.x;
    if (w.x > 0.02) h += w.x * textureGrad(u_detail_map, vec3(q.zy, L), dx.zy, dy.zy).a;
    if (w.y > 0.02) h += w.y * textureGrad(u_detail_map, vec3(q.xz, L), dx.xz, dy.xz).a;
    if (w.z > 0.02) h += w.z * textureGrad(u_detail_map, vec3(q.xy, L), dx.xy, dy.xy).a;
    return 1.0 - h;
}
// March the view ray from q along dq (its travel over the full depth); returns
// the share of dq at which it meets the height field.
float par_march(int mode, vec3 q, vec3 dq, vec3 dx, vec3 dy, vec3 w, float nv) {
    int n = int(mix(20.0, 8.0, nv));
    float stp = 1.0 / float(n), cur = 0.0, prev = 0.0;
    float d = par_depth(mode, q, dx, dy, w), pd = d;
    for (int i = 0; i < 20; ++i) {
        if (i >= n || cur >= d) break;
        pd = d; prev = cur;
        cur += stp;
        d = par_depth(mode, q + dq * cur, dx, dy, w);
    }
    float a = d - cur, b = pd - prev; // linear between the last two steps
    return mix(cur, prev, clamp(a / min(a - b, -1e-5), 0.0, 1.0));
}

void main() {
    // where the textures are read: parallax moves both away from the surface
    // point. Cutout materials keep theirs, the depth pre-pass discards by v_uv
    vec2 uv = v_uv;
    vec3 wp = v_world;
    if (u_parallax.z > 0.0 && u_depth_only == 0 && u_alpha_cutoff < 0.0) {
        vec3 dpx = dFdx(v_world), dpy = dFdy(v_world);
        vec2 dux = dFdx(v_uv), duy = dFdy(v_uv);
        vec3 Vp = u_camera_pos.xyz - v_world;
        float dist = length(Vp);
        float fade = 1.0 - smoothstep(u_parallax.z * 0.6, u_parallax.z, dist);
        vec3 Np = normalize(v_normal);
        if (u_double_sided == 1 && !gl_FrontFacing) Np = -Np;
        Vp /= max(dist, 1e-4);
        float nv = dot(Np, Vp);
        if (fade > 0.0 && nv > 0.02) {
            vec3 S = -(Vp - Np * nv) / max(nv, 0.25) * fade; // sideways metres per metre of depth
            if (u_parallax.y > 0.0) {
                // the uv gradient over the surface turns metres into uv, whatever the tiling
                vec3 r1 = cross(dpy, Np), r2 = cross(Np, dpx);
                float det = dot(dpx, r1);
                if (abs(det) > 1e-14) {
                    vec3 gu = (r1 * dux.x + r2 * duy.x) / det, gv = (r1 * dux.y + r2 * duy.y) / det;
                    vec3 dq = vec3(dot(S, gu), dot(S, gv), 0.0) * u_parallax.y;
                    uv += dq.xy * par_march(0, vec3(v_uv, 0.0), dq, vec3(dux, 0.0), vec3(duy, 0.0), vec3(0.0), nv);
                }
            }
            if (u_parallax.x > 0.0 && u_detail > 0.0 && u_skinned == 0 && u_detail_mat.x >= 0.0) {
                vec3 w = abs(Np); w *= w; w *= w; w /= (w.x + w.y + w.z);
                vec3 dq = S * u_parallax.x;
                float k = u_detail_mat.y;
                wp += dq * par_march(1, v_world * k, dq * k, dpx * k, dpy * k, w, nv);
            }
        }
    }
    vec4 base = u_base_color * texture(u_base_tex, uv);
    if (u_vertex_color == 1) base *= v_color;
    base *= v_tint;
    if (u_alpha_cutoff >= 0.0 && base.a < u_alpha_cutoff) discard;
    if (u_fade.x < 1.0 && u_fade.x <= fade_threshold(gl_FragCoord.xy)) discard;
    if (u_depth_only == 1) { frag_color = vec4(0.0); return; }

    vec4  mr    = texture(u_mr_tex, uv);
    float rough = clamp(u_mat.y * mr.g, 0.045, 1.0);
    float metal = clamp(u_mat.x * mr.b, 0.0, 1.0);
    float ao    = mix(1.0, texture(u_occ_tex, uv).r, u_mat.w);

    vec3 N = normalize(v_normal);
    vec3 T = v_tangent.xyz;
    if (u_double_sided == 1 && !gl_FrontFacing) { N = -N; T = -T; }
    T = T - N * dot(N, T);
    float tlen = length(T);
    if (u_alpha_cutoff >= 0.0) g_ssr_ok = 0.0; // cutout foliage: no screen-space reflection
    if (u_aniso != 0.0) {
        // stretch along the uv tangent; meshes without one brush around the vertical
        vec3 ta = tlen > 1e-5 ? T / tlen : cross(vec3(0.0, 1.0, 0.0), N);
        if (dot(ta, ta) < 1e-6) ta = vec3(1.0, 0.0, 0.0);
        g_aniso = vec4(normalize(ta), clamp(u_aniso, -0.95, 0.95));
    }
    if (tlen > 1e-5) { // skip normal mapping where the tangent frame is degenerate
        T /= tlen;
        vec3 B = cross(N, T) * (v_tangent.w < 0.0 ? -1.0 : 1.0);
        vec3 tn = texture(u_normal_tex, uv).xyz * 2.0 - 1.0;
        if (u_normal_rg == 1) tn.z = sqrt(max(1.0 - dot(tn.xy, tn.xy), 0.0)); // BC5: x, y only
        tn.xy *= u_mat.z;
        N = normalize(mat3(T, B, N) * tn);
    }
    // detail normal: perturb by the tangential part of a two-octave noise
    // gradient near the camera (stone grit, bark, leaf breakup); skinned
    // characters are left alone
    float d_cav = 0.0; // authored detail height - 0.5, scaled (albedo / roughness cavity)
    if (u_detail > 0.0 && u_skinned == 0 && u_detail_mat.x >= 0.0) {
        // authored map, triplanar in world space (kit materials have palette
        // UVs); world Y is V on the side planes so ridges and rows stand up
        float dk = u_detail * u_detail_mat.z * (1.0 - smoothstep(6.0, 32.0, length(u_camera_pos.xyz - v_world)));
        if (dk > 0.0) {
            vec3 w = abs(N); w *= w; w *= w; w /= (w.x + w.y + w.z);
            vec3 p = wp * u_detail_mat.y;
            float L = u_detail_mat.x;
            vec3 g = vec3(0.0);
            float h = 0.0;
            if (w.x > 0.02) { vec4 t = texture(u_detail_map, vec3(p.z, p.y, L)); vec2 d = t.xy * 2.0 - 1.0; g += w.x * vec3(0.0, d.y, d.x); h += w.x * t.a; }
            if (w.y > 0.02) { vec4 t = texture(u_detail_map, vec3(p.x, p.z, L)); vec2 d = t.xy * 2.0 - 1.0; g += w.y * vec3(d.x, 0.0, d.y); h += w.y * t.a; }
            if (w.z > 0.02) { vec4 t = texture(u_detail_map, vec3(p.x, p.y, L)); vec2 d = t.xy * 2.0 - 1.0; g += w.z * vec3(d.x, d.y, 0.0); h += w.z * t.a; }
            g -= N * dot(g, N);
            N = normalize(N + g * dk);
            d_cav = (h - 0.5) * dk;
        }
    } else if (u_detail > 0.0 && u_skinned == 0) {
        float dk = u_detail * (1.0 - smoothstep(3.0, 18.0, length(u_camera_pos.xyz - v_world)));
        if (dk > 0.0) {
            vec3 g = dn_grad(v_world * 7.0) * 0.6 + dn_grad(v_world * 19.0 + 3.7) * 0.4;
            g -= N * dot(g, N);
            N = normalize(N - g * (0.35 * dk));
        }
    }

    vec3 V = normalize(u_camera_pos.xyz - v_world);
    vec3 albedo = base.rgb * clamp(1.0 + d_cav * 0.55, 0.6, 1.3);
    rough = clamp(rough - d_cav * 0.25, 0.045, 1.0);
    if (u_weather.x > 0.0 && u_skinned == 0) {
        // weathering blend layers (roadmap Phase 7g), procedural in world
        // space: splash dirt and damp rising from the ground contact on walls,
        // moss in patches on surfaces facing the sky (roofs, ledges, sills)
        vec3 Nw = normalize(v_normal);
        float hb = v_world.y - (v_origin_y + u_weather.y);
        float nb = env_vnoise(v_world.xz * 1.7 + v_world.y * 0.9) * 0.6 + env_vnoise(v_world.xz * 6.0 + v_world.y * 4.0) * 0.4;
        float dirt = (1.0 - smoothstep(0.3, 1.6, hb + (nb - 0.5) * 0.8)) * (1.0 - smoothstep(0.55, 0.9, Nw.y)) * u_weather.x;
        albedo *= mix(vec3(1.0), vec3(0.52, 0.47, 0.4), clamp(dirt, 0.0, 1.0) * 0.85);
        rough = mix(rough, min(rough + 0.15, 1.0), clamp(dirt, 0.0, 1.0));
        vec2 mp = v_world.xz + v_world.y * 0.37;
        float nm = env_vnoise(mp * 1.6) * 0.5 + env_vnoise(mp * 4.3) * 0.3 + env_vnoise(mp * 13.0) * 0.2;
        float moss = smoothstep(0.4, 0.75, Nw.y) * smoothstep(0.55, 0.66, nm) * u_weather.x;
        vec3 moss_col = vec3(0.05, 0.075, 0.022) * (0.7 + 0.6 * env_vnoise(mp * 23.0));
        albedo = mix(albedo, moss_col, clamp(moss, 0.0, 1.0) * 0.85);
        rough = mix(rough, 0.9, clamp(moss, 0.0, 1.0));
        metal *= 1.0 - clamp(moss + dirt, 0.0, 1.0);
    }
    vec3 f0 = mix(vec3(0.04), albedo, metal);
    if (u_env == 1) {
        vec3 Ng = normalize(v_normal);
        if (u_double_sided == 1 && !gl_FrontFacing) Ng = -Ng;
        vec3 lit_e = env_light(N, Ng, V, albedo, metal, rough, ao, v_world);
        if (u_cloth.x > 0.0 || u_cloth.y > 0.0) {
            // Cheap cloth / skin terms on top of the GGX lobe: wrap diffuse
            // lets sunlight bleed past the terminator (tinted warm for skin,
            // a stand-in for subsurface scattering), and a grazing sheen
            // lifts woven fabric at silhouettes. Faded by the same fog
            // amount env_light applied.
            vec3 Ls = normalize(-u_sun_dir.xyz);
            float nl = dot(N, Ls);
            float w = u_cloth.y;
            float wrapd = max((nl + w) / (1.0 + w), 0.0) / (1.0 + w) - max(nl, 0.0);
            float shw = env_shadow(v_world, Ng, max(dot(Ng, Ls), 0.0));
            vec3 sss = mix(vec3(1.0), vec3(1.0, 0.45, 0.32), u_cloth.z);
            float ndv = max(dot(N, V), 0.0);
            vec3 sky = mix(e_sky_horizon.rgb, e_sky_zenith.rgb, 0.5) * e_sky_horizon.w;
            // Charlie sheen (Estevez & Kulla 2017) with Neubelt visibility
            // (roadmap Phase 7a): the fibre-scattering lobe of woven cloth
            vec3 sheen = vec3(0.0);
            if (u_cloth.x > 0.0) {
                vec3 sc = u_cloth.x * mix(albedo, vec3(1.0), 0.4);
                float a = max(u_cloth.w * u_cloth.w, 0.01);
                vec3 Hs = normalize(Ls + V);
                float nh = max(dot(N, Hs), 0.0);
                float sin2 = max(1.0 - nh * nh, 0.0);
                float Dc = (2.0 + 1.0 / a) * pow(sin2, 0.5 / a) / (2.0 * ENV_PI);
                float nls = max(nl, 0.0);
                float Vn = 1.0 / max(4.0 * (nls + ndv - nls * ndv), 1e-3);
                sheen = sc * Dc * Vn * nls * ENV_PI * u_sun_color.rgb * shw
                      + sc * sky * ao * mix(0.1, 0.6, pow(1.0 - ndv, 3.0)); // ambient: brightens towards grazing
            }
            vec3 extra = max(wrapd, 0.0) * albedo * sss * u_sun_color.rgb * mix(0.35, 1.0, shw) + sheen;
            if (u_cloth.z > 0.0) {
                // skin (roadmap Phase 7e): pre-integrated style scattering in the
                // forward pass. Light diffuses further in red than in green and
                // blue, and further on tightly curved parts (nose, ears, lips):
                // a per-channel wrap scaled by screen-space curvature replaces
                // the single warm wrap; thin back-lit parts transmit red light.
                float curv = length(fwidth(Ng)) / max(length(fwidth(v_world)), 1e-5); // 1 / radius (1/m)
                vec3 wc = w * vec3(1.0, 0.45, 0.3) * mix(0.6, 1.5, clamp(curv * 0.05, 0.0, 1.0));
                vec3 wrapc = max((vec3(nl) + wc) / (1.0 + wc), 0.0) / (1.0 + wc) - max(nl, 0.0);
                vec3 Lt = normalize(Ls + N * 0.35);
                float tr = pow(clamp(dot(V, -Lt), 0.0, 1.0), 6.0) * clamp(curv * 0.04, 0.2, 1.0);
                vec3 skin = max(wrapc, vec3(0.0)) * albedo * mix(0.35, 1.0, shw)
                          + tr * vec3(1.0, 0.28, 0.16) * albedo * 0.6 * mix(0.25, 1.0, shw);
                extra = mix(extra - sheen, skin * u_sun_color.rgb, u_cloth.z) + sheen;
            }
            vec3 fog_rd;
            lit_e += extra * (1.0 - clamp(env_fog_amount(v_world, fog_rd), 0.0, 1.0));
        }
        if (u_coat.x > 0.0) {
            // clearcoat (roadmap Phase 7a): a smooth dielectric layer on the
            // geometric normal (lacquer, polish, a wet film); takes its
            // Fresnel share from everything underneath
            vec3 Nc = Ng;
            float cr = clamp(u_coat.y, 0.03, 1.0);
            float nvc = max(dot(Nc, V), 1e-4);
            float Fcv = (0.04 + 0.96 * pow(1.0 - nvc, 5.0)) * u_coat.x;
            vec3 Lc = normalize(-u_sun_dir.xyz);
            vec3 Hc = normalize(Lc + V);
            float nlc = max(dot(Nc, Lc), 0.0);
            float lh = max(dot(Lc, Hc), 1e-3);
            float Fcl = (0.04 + 0.96 * pow(1.0 - lh, 5.0)) * u_coat.x;
            float coat_sun = env_D_ggx(max(dot(Nc, Hc), 0.0), cr * cr) * 0.25 / (lh * lh) * Fcl * nlc * ENV_PI;
            vec3 Rc = reflect(-V, Nc);
            vec3 coat_env = env_sky(normalize(vec3(Rc.x, max(Rc.y, 0.02), Rc.z)), false);
            if (e_ibl.x > 0.5) coat_env = mix(coat_env, textureLod(u_ibl, Rc, cr * e_ibl.w).rgb * e_ibl.z, e_ibl.y);
            coat_env = mix(e_sky_ground.rgb * e_sky_ground.w, coat_env, smoothstep(-0.15, 0.1, Rc.y));
            float shc = env_shadow(v_world, Ng, nlc);
            vec3 fog_rc;
            float keep = 1.0 - clamp(env_fog_amount(v_world, fog_rc), 0.0, 1.0);
            lit_e = lit_e * (1.0 - Fcv) + (coat_sun * u_sun_color.rgb * shc + coat_env * Fcv * ao) * keep;
        }
        lit_e += u_emissive * texture(u_emis_tex, uv).rgb;
        if (any(isnan(lit_e)) || any(isinf(lit_e))) lit_e = vec3(0.0);
        frag_color = vec4(max(lit_e, vec3(0.0)), u_blend == 1 ? clamp(base.a, 0.0, 1.0) : 1.0);
        return;
    }

    vec3 lit = vec3(0.0);
    int num_lights = int(u_meta.x);
    for (int i = 0; i < num_lights; ++i) {
        vec3  lv     = u_light_pos[i].xyz - v_world;
        float dist   = length(lv);
        vec3  L      = lv / max(dist, 1e-4);
        float radius = max(u_light_pos[i].w, 1e-4);
        float att    = clamp(1.0 - dist / radius, 0.0, 1.0);
        att *= att;
        lit += shade(N, V, L, albedo, metal, rough, f0) * u_light_color[i].rgb * att;
    }

    vec3 sunL = normalize(-u_sun_dir.xyz);
    float sh = shadow_factor(v_world, dot(normalize(v_normal), sunL));
    lit += shade(N, V, sunL, albedo, metal, rough, f0) * u_sun_color.rgb * sh;

    // ambient: sky/ground hemisphere for diffuse, sky gradient for specular
    float hemi = N.y * 0.5 + 0.5;
    vec3 amb_d = u_ambient.rgb * mix(0.45, 1.0, hemi);
    vec3 R = reflect(-V, N);
    vec3 env = mix(u_sky_horizon.rgb, u_sky_zenith.rgb, clamp(R.y, 0.0, 1.0));
    env = mix(amb_d, env, 0.5);
    vec3 Fa = F_schlick_rough(max(dot(N, V), 0.0), f0, rough);
    vec3 kd = (1.0 - Fa) * (1.0 - metal);
    lit += (kd * albedo * amb_d + Fa * env * (1.0 - rough * 0.7)) * ao;

    lit += u_emissive * texture(u_emis_tex, uv).rgb;

    // squared-distance fog, tinted toward the sun (in-scatter)
    vec3  to_frag = v_world - u_camera_pos.xyz;
    float fog_dist = length(to_frag);
    float fog_f = 1.0 - exp(-u_fog_params.x * u_fog_params.x * fog_dist * fog_dist);
    float sun_amt = pow(max(dot(to_frag / max(fog_dist, 1e-4), sunL), 0.0), 8.0) * u_fog_params.y;
    vec3  fog_col = u_fog_color.rgb + u_sun_color.rgb * 0.08 * sun_amt;
    lit = mix(lit, fog_col, clamp(fog_f, 0.0, 1.0));

    // pow() of a negative base or a zero-length normalize gives NaN, and one
    // NaN pixel turns into a black block after the bloom blur: never emit one
    if (any(isnan(lit)) || any(isinf(lit))) lit = vec3(0.0);
    // glTF: OPAQUE and MASK ignore alpha (and must not blend)
    frag_color = vec4(max(lit, vec3(0.0)), u_blend == 1 ? clamp(base.a, 0.0, 1.0) : 1.0);
}
`

GL3D_PBR_SHADOW_VERT :: "#version 330 core\n" + GL3D_PBR_SKIN_BLOCK + `
uniform mat4 u_light_vp;
uniform vec2 u_uv_scale;
out vec2 v_uv;
void main() {
    v_uv = a_uv * u_uv_scale;
    mat4 m = skin_matrix();
    vec4 world = m * vec4(morph_pos(), 1.0);
    world.xyz += wind_offset(world.xyz, m[3].xyz);
    gl_Position = u_light_vp * world;
}
`

GL3D_PBR_SHADOW_FRAG :: `#version 330 core
in vec2 v_uv;
uniform sampler2D u_base_tex;
uniform float u_alpha_cutoff; // < 0: opaque caster
uniform vec4 u_base_color;
void main() {
    if (u_alpha_cutoff >= 0.0 && u_base_color.a * texture(u_base_tex, v_uv).a < u_alpha_cutoff) discard;
}
`

GL3D_Pbr :: struct {
    prog:            u32,
    shadow_prog:     u32,
    joint_ubo:       u32, // ring of joint palettes, bound by range per skinned draw
    joint_off:       int,
    joint_align:     int,
    white_tex:       u32,
    flat_normal_tex: u32,
    detail_tex:      u32, // GL_TEXTURE_2D_ARRAY, one layer per R3D_Detail kind after None
    loc_detail_mat:  i32,
    // uniform locations (main program)
    loc_model, loc_skinned, loc_uv_scale, loc_base_color, loc_mat, loc_emissive: i32,
    loc_alpha_cutoff, loc_double_sided, loc_blend: i32,
    loc_instanced, loc_env, loc_detail, loc_wind, loc_wind_dir, loc_cloth, loc_vertex_color, loc_coat, loc_aniso, loc_weather, loc_push, sloc_push: i32,
    loc_normal_rg: i32,
    loc_depth_only: i32,
    depth_only:     bool, // inside gl3d_pbr_depth_prepass_begin/end
    loc_fade:        i32,
    // Screen-door fade for the next draws (occluders faded out of the way of
    // the camera): coverage in (0, 1); 1 = solid. Unlike alpha blending this
    // keeps the material, depth, shadows and post effects of the solid draw.
    fade:            f32,
    detail_normal: f32, // procedural detail normal strength on static outdoor meshes (0 = off)
    // blend shapes (main, shadow): count, vertex count, indices, weights
    loc_morph, sloc_morph: [4]i32,
    morph_draws: int, // morphed primitive draws so far (all passes; for logs)
    // shadow program
    sloc_model, sloc_skinned, sloc_light_vp: i32,
    sloc_instanced, sloc_uv_scale, sloc_alpha_cutoff, sloc_base_color, sloc_wind, sloc_wind_dir: i32,
    // foliage wind (materials with wind > 0): time in seconds, xz direction
    wind_time:       f32,
    wind_dir:        [2]f32,
    push:            [2][4]f32, // plant interaction: xyz centre, w radius (0 = off); short wind plants lean away
    // foliage motion vectors (gl3d_motion_foliage_begin): last frame's wind
    // time and bodies, kept by gl3d_motion_begin
    wind_prev:       R3D_Wind_State,
    wind_last:       R3D_Wind_State,
    motion_mode:     bool, // inside gl3d_motion_foliage_begin/end: instanced draws write motion
    // instancing (gl3d_model_enable_instancing) and outdoor lighting
    inst_vbo:        u32,
    inst_cap:        int, // instance ring size in matrices
    inst_off:        int, // next free byte in the ring
    inst_base:       int, // byte offset of the instances being drawn
    env:             ^GL3D_Env,
    cull:            GL3D_Pbr_Cull, // GPU instance culling + indirect draws (gl3d_cull.odin)
    // instance tint and pose attributes (gl3d_inst.odin): a second ring of
    // GL3D_Inst_Ext records, locations 11-12
    ext_vbo:         u32,
    ext_cap:         int, // records
    ext_off:         int, // next free byte
    ext_base:        int, // byte offset of the records being drawn
    ext_on:          bool, // the next instanced draws read the ext ring
    pal_tex:         u32,  // the pose palette (GL_TEXTURE_BUFFER) of the next instanced draws, 0 = rigid
    loc_inst_ext, sloc_inst_ext: i32,
    inst_draws:      int, // instanced draw calls issued (all passes; gl3d_inst stats)
    // parallax occlusion on models: scales every material's depth (0 = off, 1
    // = as authored) and where it has faded out in metres (0 -> 20)
    parallax:          f32,
    parallax_distance: f32,
    loc_parallax:      i32,
}

// CPU mirror of the shader's wind_offset (tests, and gameplay that needs to
// know where a swaying crown is): world-space offset of a vertex at `world`
// on an instance whose origin is `origin`.
r3d_wind_offset :: proc (world, origin: [3]f32, amp, height, t: f32, dir: [2]f32) -> [3]f32 {
    if amp <= 0 { return {} }
    h := clamp((world.y - origin.y) / max(height, 1e-3), 0, 1)
    bend := h * h
    phase := origin.x * 0.37 + origin.z * 0.71
    sway := math.sin(t * 1.1 + phase) * 0.6 + math.sin(t * 2.3 + phase * 1.7) * 0.25 + 0.15
    flutter := math.sin(t * 7.0 + world.x * 3.1 + world.y * 1.7 + world.z * 2.3 + phase) * 0.15 * bend * h
    k := amp * (sway * bend + flutter)
    return {dir.x * k, 0, dir.y * k}
}

// CPU mirror of the interaction part of wind_offset (roadmap Phase 8b):
// the extra offset of a vertex of a short plant (full bend `height` < 1.5 m)
// rooted at `origin` from bodies `push` (xyz centre, w radius; 0 = off).
r3d_plant_push :: proc "contextless" (world, origin: [3]f32, height: f32, push: [2][4]f32) -> (off: [3]f32) {
    if height >= 1.5 { return }
    for p in push {
        r := p.w
        if r <= 0 || abs(origin.y - p.y) > 2.5 { continue }
        d := [2]f32{origin.x - p.x, origin.z - p.z}
        l := math.sqrt(d.x * d.x + d.y * d.y)
        if l >= r { continue }
        k := 1 - l / r
        k *= k
        dir := l > 1e-3 ? d / l : [2]f32{1, 0}
        above := max(world.y - origin.y, 0)
        off.x += dir.x * k * above * 0.9
        off.z += dir.y * k * above * 0.9
        off.y -= k * above * 0.35
    }
    return
}

gl3d_pbr_init :: proc() -> (p: GL3D_Pbr, ok: bool) {
    p.prog, ok = gl3d_build_program(GL3D_PBR_VERT, GL3D_PBR_FRAG)
    if !ok { report_eprintln("gl3d_pbr: program failed"); return }
    p.shadow_prog, ok = gl3d_build_program(GL3D_PBR_SHADOW_VERT, GL3D_PBR_SHADOW_FRAG)
    if !ok { report_eprintln("gl3d_pbr: shadow program failed"); return }

    bind_blocks :: proc(prog: u32) {
        fi := gl.GetUniformBlockIndex(prog, "Frame")
        if fi != gl.INVALID_INDEX { gl.UniformBlockBinding(prog, fi, 0) }
        ji := gl.GetUniformBlockIndex(prog, "Joints")
        if ji != gl.INVALID_INDEX { gl.UniformBlockBinding(prog, ji, 1) }
    }
    bind_blocks(p.prog)
    bind_blocks(p.shadow_prog)
    gl3d_env_bind_program(p.prog)

    gl.UseProgram(p.prog)
    units := [?]struct{name: cstring, unit: i32}{
        {"u_base_tex", 0}, {"u_mr_tex", 1}, {"u_shadow_map", 2},
        {"u_normal_tex", 3}, {"u_occ_tex", 4}, {"u_emis_tex", 5}, {"u_detail_map", GL3D_DETAIL_UNIT},
        {"u_height_tex", GL3D_HEIGHT_UNIT},
    }
    for u in units { gl.Uniform1i(gl.GetUniformLocation(p.prog, u.name), u.unit) }
    p.loc_model        = gl.GetUniformLocation(p.prog, "u_model")
    p.loc_skinned      = gl.GetUniformLocation(p.prog, "u_skinned")
    p.loc_uv_scale     = gl.GetUniformLocation(p.prog, "u_uv_scale")
    p.loc_base_color   = gl.GetUniformLocation(p.prog, "u_base_color")
    p.loc_mat          = gl.GetUniformLocation(p.prog, "u_mat")
    p.loc_emissive     = gl.GetUniformLocation(p.prog, "u_emissive")
    p.loc_alpha_cutoff = gl.GetUniformLocation(p.prog, "u_alpha_cutoff")
    p.loc_double_sided = gl.GetUniformLocation(p.prog, "u_double_sided")
    p.loc_blend        = gl.GetUniformLocation(p.prog, "u_blend")
    p.sloc_model    = gl.GetUniformLocation(p.shadow_prog, "u_model")
    p.sloc_skinned  = gl.GetUniformLocation(p.shadow_prog, "u_skinned")
    p.sloc_light_vp = gl.GetUniformLocation(p.shadow_prog, "u_light_vp")
    p.loc_instanced = gl.GetUniformLocation(p.prog, "u_instanced")
    p.loc_env = gl.GetUniformLocation(p.prog, "u_env")
    p.loc_detail = gl.GetUniformLocation(p.prog, "u_detail")
    p.loc_detail_mat = gl.GetUniformLocation(p.prog, "u_detail_mat")
    p.loc_parallax = gl.GetUniformLocation(p.prog, "u_parallax")
    p.loc_weather = gl.GetUniformLocation(p.prog, "u_weather")
    p.loc_push = gl.GetUniformLocation(p.prog, "u_push")
    p.loc_wind = gl.GetUniformLocation(p.prog, "u_wind")
    p.loc_wind_dir = gl.GetUniformLocation(p.prog, "u_wind_dir")
    p.loc_cloth = gl.GetUniformLocation(p.prog, "u_cloth")
    p.loc_coat = gl.GetUniformLocation(p.prog, "u_coat")
    p.loc_aniso = gl.GetUniformLocation(p.prog, "u_aniso")
    p.loc_vertex_color = gl.GetUniformLocation(p.prog, "u_vertex_color")
    p.loc_normal_rg = gl.GetUniformLocation(p.prog, "u_normal_rg")
    p.loc_depth_only = gl.GetUniformLocation(p.prog, "u_depth_only")
    p.loc_fade = gl.GetUniformLocation(p.prog, "u_fade")
    p.fade = 1
    p.sloc_wind = gl.GetUniformLocation(p.shadow_prog, "u_wind")
    p.sloc_push = gl.GetUniformLocation(p.shadow_prog, "u_push")
    p.sloc_wind_dir = gl.GetUniformLocation(p.shadow_prog, "u_wind_dir")
    p.wind_dir = {0.8, 0.6}
    p.sloc_instanced = gl.GetUniformLocation(p.shadow_prog, "u_instanced")
    p.sloc_uv_scale = gl.GetUniformLocation(p.shadow_prog, "u_uv_scale")
    p.sloc_alpha_cutoff = gl.GetUniformLocation(p.shadow_prog, "u_alpha_cutoff")
    p.sloc_base_color = gl.GetUniformLocation(p.shadow_prog, "u_base_color")
    gl.UseProgram(p.shadow_prog)
    gl.Uniform1i(gl.GetUniformLocation(p.shadow_prog, "u_base_tex"), 0)
    morph_locs :: proc(prog: u32) -> [4]i32 {
        gl.Uniform1i(gl.GetUniformLocation(prog, "u_morph_tex"), GL3D_MORPH_UNIT)
        return {gl.GetUniformLocation(prog, "u_morph_n"), gl.GetUniformLocation(prog, "u_morph_verts"),
                gl.GetUniformLocation(prog, "u_morph_i"), gl.GetUniformLocation(prog, "u_morph_w")}
    }
    p.sloc_morph = morph_locs(p.shadow_prog)
    gl.Uniform1i(gl.GetUniformLocation(p.shadow_prog, "u_pal_tex"), GL3D_PAL_UNIT)
    p.sloc_inst_ext = gl.GetUniformLocation(p.shadow_prog, "u_inst_ext")
    gl.UseProgram(p.prog)
    p.loc_morph = morph_locs(p.prog)
    gl.Uniform1i(gl.GetUniformLocation(p.prog, "u_pal_tex"), GL3D_PAL_UNIT)
    p.loc_inst_ext = gl.GetUniformLocation(p.prog, "u_inst_ext")
    gl.UseProgram(0)

    gl.GenBuffers(1, &p.inst_vbo)
    gl.BindBuffer(gl.ARRAY_BUFFER, p.inst_vbo)
    p.inst_cap = GL3D_INST_RING_MATS
    gl.BufferData(gl.ARRAY_BUFFER, p.inst_cap * size_of(linalg.Matrix4f32), nil, gl.STREAM_DRAW)
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)

    gl.GenBuffers(1, &p.joint_ubo)
    gl.BindBuffer(gl.UNIFORM_BUFFER, p.joint_ubo)
    gl.BufferData(gl.UNIFORM_BUFFER, GL3D_JOINT_RING_BYTES, nil, gl.STREAM_DRAW)
    gl.BindBuffer(gl.UNIFORM_BUFFER, 0)
    align: i32
    gl.GetIntegerv(gl.UNIFORM_BUFFER_OFFSET_ALIGNMENT, &align)
    p.joint_align = max(int(align), 16)

    white := [4]u8{255, 255, 255, 255}
    // 1x1 fallbacks without mipmaps/anisotropy: untextured meshes have
    // constant uvs (zero derivatives), which llvmpipe's anisotropic path
    // turns into NaN texels.
    p.white_tex = gl3d_upload_texture(white[:], 1, 1, true, true)
    flat := [4]u8{128, 128, 255, 255}
    p.flat_normal_tex = gl3d_upload_texture(flat[:], 1, 1, true, true)
    ok = true
    return
}

gl3d_pbr_destroy :: proc(p: ^GL3D_Pbr) {
    gl.DeleteProgram(p.prog)
    gl.DeleteProgram(p.shadow_prog)
    gl.DeleteBuffers(1, &p.joint_ubo)
    gl.DeleteBuffers(1, &p.inst_vbo)
    if p.ext_vbo != 0 { gl.DeleteBuffers(1, &p.ext_vbo) }
    gl3d_cull_free(p)
    gl3d_destroy_texture(p.white_tex)
    gl3d_destroy_texture(p.flat_normal_tex)
    if p.detail_tex != 0 { gl.DeleteTextures(1, &p.detail_tex) }
    p^ = {}
}

GL3D_Model_Prim :: struct {
    vao, vbo, ebo: u32,
    cbo:           u32, // COLOR_0 stream (0 = none)
    index_count:   i32,
    morph_buf:     u32, // blend shape deltas (r3d_morph_texels), 0 = no targets
    morph_tex:     u32, // GL_TEXTURE_BUFFER view of it (RGBA32F)
    morph_verts:   i32,
}

// Texture unit of the blend shape deltas (vertex stage; free in every pass).
GL3D_MORPH_UNIT :: 26

GL3D_Model :: struct {
    src:        ^R3D_Model,
    prims:      [dynamic]GL3D_Model_Prim,
    hidden:     [dynamic]bool, // per primitive
    tex_srgb:   [dynamic]u32,  // per image (0 = not uploaded in this space)
    tex_linear: [dynamic]u32,
    instancing: bool, // per-instance matrix attributes (locations 6..9) set up
    lod:        u8,   // draw only primitives of this LOD level (r3d_lod.odin; 0 = full detail)
    meshlets:   [dynamic]GL3D_Model_Meshlets, // per primitive, empty until gl3d_model_build_meshlets
    tex_rg:     [dynamic]bool, // per image: its linear texture is BC5 (normal map x, y)
    inst_ext:   bool, // instance tint / pose attributes (locations 11-12) set up (gl3d_inst.odin)
}

// Phase 9: block-compress the textures of models uploaded while this is on
// (BC7 for colour and data maps, BC5 for normal maps; needs GL 4.2), baked
// as tex_compress.odin files in gl3d_tex_cache_dir ("" = compress every time).
gl3d_tex_compression: bool
gl3d_tex_cache_dir: string
// statistics of the compressed uploads (for logs)
gl3d_tex_stats: struct { compressed, loaded, bytes_raw, bytes_bc: int }

// Compress an RGBA8 image (with mips) for upload, through the bake cache in
// gl3d_tex_cache_dir when set; counts into gl3d_tex_stats.
gl3d_tex_compress_cached :: proc(pixels: []u8, w, h: i32, format: R3D_Tex_Format, srgb: bool) -> (ct: R3D_Compressed_Tex) {
    src := r3d_tex_source_hash(pixels, w, h, format, srgb)
    path := len(gl3d_tex_cache_dir) > 0 ? fmt.tprintf("%s/%16x.vetx", gl3d_tex_cache_dir, src) : ""
    ok := false
    if len(path) > 0 { ct, ok = r3d_tex_load(path, src) }
    if ok {
        gl3d_tex_stats.loaded += 1
    } else {
        ct = r3d_tex_compress(pixels, w, h, format, srgb)
        if len(path) > 0 { _ = r3d_tex_save(&ct, src, path) }
        gl3d_tex_stats.compressed += 1
    }
    gl3d_tex_stats.bytes_raw += int(w * h * 4) * 4 / 3
    for l in ct.levels { gl3d_tex_stats.bytes_bc += len(l.data) }
    return
}

// Instance attributes are only enabled while an instanced draw reads them;
// a plain draw must not fetch from the (possibly empty) instance buffer.
@(private="file")
gl3d_set_instance_attribs :: proc(gm: ^GL3D_Model, on: bool, pbr: ^GL3D_Pbr = nil) {
    if !gm.instancing { return }
    if on && pbr != nil {
        // point the bound VAO's instance attributes at this draw's ring range
        // culled draws read the compacted instances the cull pass wrote
        buf, base := pbr.inst_vbo, pbr.inst_base
        if pbr.cull.indirect { buf, base = pbr.cull.out_buf, pbr.cull.out_base }
        gl.BindBuffer(gl.ARRAY_BUFFER, buf)
        for c in 0 ..< 4 {
            gl.VertexAttribPointer(u32(6 + c), 4, gl.FLOAT, false, size_of(linalg.Matrix4f32), uintptr(base + c * 16))
        }
        gl.BindBuffer(gl.ARRAY_BUFFER, 0)
    }
    for c in 0 ..< 4 {
        if on { gl.EnableVertexAttribArray(u32(6 + c)) } else { gl.DisableVertexAttribArray(u32(6 + c)) }
    }
    gl3d_inst_ext_attribs(gm, on && pbr != nil && pbr.ext_on, pbr)
    if on && pbr != nil { pbr.inst_draws += 1 }
}

// Upload all primitives and the images their materials use (color slots as
// sRGB, data slots as linear). The R3D_Model must outlive the GL3D_Model and
// must not move: the GL model keeps a pointer to it (gm.src), so keep both in
// one heap-allocated struct rather than returning them by value.
gl3d_model_upload :: proc(m: ^R3D_Model) -> (gm: GL3D_Model) {
    gm.src = m
    resize(&gm.tex_srgb, len(m.images))
    resize(&gm.tex_linear, len(m.images))
    resize(&gm.tex_rg, len(m.images))
    up :: proc(m: ^R3D_Model, gm: ^GL3D_Model, list: ^[dynamic]u32, idx: int, srgb: bool, normal := false) {
        if idx < 0 || idx >= len(m.images) || list[idx] != 0 { return }
        im := &m.images[idx]
        if im.pixels == nil { return }
        w, h := i32(im.width), i32(im.height)
        if gl3d_tex_compression && gl3d_has_bptc() && w >= 4 && h >= 4 {
            ct := gl3d_tex_compress_cached(im.pixels, w, h, normal ? .BC5 : .BC7, srgb)
            list[idx] = gl3d_upload_texture_compressed(&ct, srgb, true)
            r3d_compressed_tex_destroy(&ct)
            if normal { gm.tex_rg[idx] = true }
            return
        }
        list[idx] = gl3d_upload_texture(im.pixels, w, h, true, false, srgb)
    }
    for &mt in m.materials {
        up(m, &gm, &gm.tex_srgb, mt.base_color_tex, true)
        up(m, &gm, &gm.tex_srgb, mt.emissive_tex, true)
        up(m, &gm, &gm.tex_linear, mt.metal_rough_tex, false)
        up(m, &gm, &gm.tex_linear, mt.normal_tex, false, true)
        up(m, &gm, &gm.tex_linear, mt.occlusion_tex, false)
        if mt.parallax > 0 { up(m, &gm, &gm.tex_linear, mt.height_tex, false) }
    }
    for &p in m.prims {
        g: GL3D_Model_Prim
        g.index_count = i32(len(p.indices))
        gl.GenVertexArrays(1, &g.vao)
        gl.BindVertexArray(g.vao)
        gl.GenBuffers(1, &g.vbo)
        gl.BindBuffer(gl.ARRAY_BUFFER, g.vbo)
        gl.BufferData(gl.ARRAY_BUFFER, len(p.vertices) * R3D_SKIN_VERTEX_STRIDE, raw_data(p.vertices), gl.STATIC_DRAW)
        gl.GenBuffers(1, &g.ebo)
        gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, g.ebo)
        gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, len(p.indices) * size_of(u32), raw_data(p.indices), gl.STATIC_DRAW)
        S :: R3D_SKIN_VERTEX_STRIDE
        gl.EnableVertexAttribArray(0)
        gl.VertexAttribPointer(0, 3, gl.FLOAT, false, S, offset_of(R3D_Skin_Vertex, pos))
        gl.EnableVertexAttribArray(1)
        gl.VertexAttribPointer(1, 3, gl.FLOAT, false, S, offset_of(R3D_Skin_Vertex, normal))
        gl.EnableVertexAttribArray(2)
        gl.VertexAttribPointer(2, 2, gl.FLOAT, false, S, offset_of(R3D_Skin_Vertex, uv))
        gl.EnableVertexAttribArray(3)
        gl.VertexAttribPointer(3, 4, gl.FLOAT, false, S, offset_of(R3D_Skin_Vertex, tangent))
        gl.EnableVertexAttribArray(4)
        gl.VertexAttribIPointer(4, 4, gl.UNSIGNED_SHORT, S, offset_of(R3D_Skin_Vertex, joints))
        gl.EnableVertexAttribArray(5)
        gl.VertexAttribPointer(5, 4, gl.FLOAT, false, S, offset_of(R3D_Skin_Vertex, weights))
        if len(p.colors) == len(p.vertices) && len(p.colors) > 0 {
            gl.GenBuffers(1, &g.cbo)
            gl.BindBuffer(gl.ARRAY_BUFFER, g.cbo)
            gl.BufferData(gl.ARRAY_BUFFER, len(p.colors) * size_of([4]f32), raw_data(p.colors), gl.STATIC_DRAW)
            gl.EnableVertexAttribArray(10)
            gl.VertexAttribPointer(10, 4, gl.FLOAT, false, size_of([4]f32), 0)
        }
        gl.BindVertexArray(0)
        if len(p.targets) > 0 {
            texels := r3d_morph_texels(&p, context.temp_allocator)
            gl.GenBuffers(1, &g.morph_buf)
            gl.BindBuffer(gl.TEXTURE_BUFFER, g.morph_buf)
            gl.BufferData(gl.TEXTURE_BUFFER, len(texels) * size_of([4]f32), raw_data(texels), gl.STATIC_DRAW)
            gl.GenTextures(1, &g.morph_tex)
            gl.BindTexture(gl.TEXTURE_BUFFER, g.morph_tex)
            gl.TexBuffer(gl.TEXTURE_BUFFER, gl.RGBA32F, g.morph_buf)
            gl.BindTexture(gl.TEXTURE_BUFFER, 0)
            gl.BindBuffer(gl.TEXTURE_BUFFER, 0)
            g.morph_verts = i32(len(p.vertices))
        }
        append(&gm.prims, g)
        append(&gm.hidden, false)
    }
    return
}

// Re-upload primitive `pi`'s vertices after the CPU copy changed (cloth,
// procedural meshes). The vertex count must match the original upload.
gl3d_model_update_vertices :: proc(gm: ^GL3D_Model, pi: int) {
    if pi < 0 || pi >= len(gm.prims) || gm.src == nil || pi >= len(gm.src.prims) { return }
    p := &gm.src.prims[pi]
    gl.BindBuffer(gl.ARRAY_BUFFER, gm.prims[pi].vbo)
    gl.BufferSubData(gl.ARRAY_BUFFER, 0, len(p.vertices) * R3D_SKIN_VERTEX_STRIDE, raw_data(p.vertices))
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
}

gl3d_model_destroy :: proc(gm: ^GL3D_Model) {
    for &g in gm.prims {
        gl.DeleteBuffers(1, &g.vbo)
        gl.DeleteBuffers(1, &g.ebo)
        if g.cbo != 0 { gl.DeleteBuffers(1, &g.cbo) }
        if g.morph_tex != 0 { gl.DeleteTextures(1, &g.morph_tex) }
        if g.morph_buf != 0 { gl.DeleteBuffers(1, &g.morph_buf) }
        gl.DeleteVertexArrays(1, &g.vao)
    }
    for t in gm.tex_srgb { if t != 0 { gl3d_destroy_texture(t) } }
    for t in gm.tex_linear { if t != 0 { gl3d_destroy_texture(t) } }
    gl3d_model_free_meshlets(gm)
    delete(gm.prims)
    delete(gm.hidden)
    delete(gm.tex_srgb)
    delete(gm.tex_linear)
    delete(gm.tex_rg)
    gm^ = {}
}

// Show or hide every primitive whose node name equals `name` (or starts
// with it when prefix = true). Returns how many matched.
gl3d_model_set_visible :: proc(gm: ^GL3D_Model, name: string, visible: bool, prefix := false) -> int {
    n := 0
    for &p, i in gm.src.prims {
        if p.name == name || (prefix && strings.has_prefix(p.name, name)) {
            gm.hidden[i] = !visible
            n += 1
        }
    }
    return n
}

// Joint palettes stream through a ring: each skinned draw writes its own
// range (unsynchronised map) and binds it with glBindBufferRange. Rewriting
// one small UBO per draw made the driver wait for the previous draws that
// still read it: ~4.8 ms of CPU per frame for the horse and rider over the
// shadow cascades and the main pass on an RX 9070 XT.
GL3D_JOINT_RING_BYTES :: 1 << 20

@(private)
gl3d_pbr_upload_joints :: proc(pbr: ^GL3D_Pbr, mats: []linalg.Matrix4f32, binding: u32 = 1) {
    BLOCK :: GL3D_PBR_MAX_JOINTS * size_of(linalg.Matrix4f32) // bound size = the shader's block
    bytes := len(mats) * size_of(linalg.Matrix4f32)
    gl.BindBuffer(gl.UNIFORM_BUFFER, pbr.joint_ubo)
    if pbr.joint_off + BLOCK > GL3D_JOINT_RING_BYTES {
        gl.BufferData(gl.UNIFORM_BUFFER, GL3D_JOINT_RING_BYTES, nil, gl.STREAM_DRAW) // orphan
        pbr.joint_off = 0
    }
    dst := gl.MapBufferRange(gl.UNIFORM_BUFFER, pbr.joint_off, bytes, gl.MAP_WRITE_BIT | gl.MAP_INVALIDATE_RANGE_BIT | gl.MAP_UNSYNCHRONIZED_BIT)
    if dst != nil {
        mem.copy_non_overlapping(dst, raw_data(mats), bytes)
        gl.UnmapBuffer(gl.UNIFORM_BUFFER)
    } else {
        gl.BufferSubData(gl.UNIFORM_BUFFER, pbr.joint_off, bytes, raw_data(mats))
    }
    gl.BindBufferRange(gl.UNIFORM_BUFFER, binding, pbr.joint_ubo, pbr.joint_off, BLOCK)
    a := pbr.joint_align
    pbr.joint_off += (bytes + a - 1) / a * a
}

// Blend shape uniforms of primitive pi for this draw: the pose's weights
// (the mesh defaults without a pose); nothing active for instanced draws.
@(private)
gl3d_pbr_prim_morph :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pi: int, pose: ^R3D_Model_Pose, locs: [4]i32, instanced: bool) {
    g := &gm.prims[pi]
    n := 0
    if g.morph_tex != 0 && !instanced {
        p := &gm.src.prims[pi]
        weights := p.weights[:]
        if pose != nil && pi < len(pose.weights) && len(pose.weights[pi]) == len(p.targets) { weights = pose.weights[pi][:] }
        idx, w, k := r3d_morph_active(weights)
        n = k
        if n > 0 {
            gl.Uniform1i(locs[1], g.morph_verts)
            gl.Uniform4iv(locs[2], 2, &idx[0])
            gl.Uniform4fv(locs[3], 2, &w[0])
            gl.ActiveTexture(gl.TEXTURE0 + GL3D_MORPH_UNIT)
            gl.BindTexture(gl.TEXTURE_BUFFER, g.morph_tex)
            gl.ActiveTexture(gl.TEXTURE0)
            pbr.morph_draws += 1
        }
    }
    gl.Uniform1i(locs[0], i32(n))
}

@(private)
gl3d_pbr_prim_matrix :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pi: int, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, skin_loc: i32, model_loc: i32) {
    p := &gm.src.prims[pi]
    if p.skin >= 0 && pose != nil && p.skin < len(pose.joints) {
        mats := pose.joints[p.skin][:]
        n := min(len(mats), GL3D_PBR_MAX_JOINTS)
        gl3d_pbr_upload_joints(pbr, mats[:n])
        m := model
        gl.UniformMatrix4fv(model_loc, 1, false, &m[0][0])
        gl.Uniform1i(skin_loc, 1)
    } else {
        m := model
        if pose != nil && p.node >= 0 && p.node < len(pose.global) {
            m = model * pose.global[p.node]
        }
        gl.UniformMatrix4fv(model_loc, 1, false, &m[0][0])
        gl.Uniform1i(skin_loc, 0)
    }
}

// Draw a model (skinned and static primitives) at `model`. pose may be nil
// for static models (node transforms are then ignored).
gl3d_pbr_draw_model :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32) {
    gl3d_pbr_draw_impl(r, pbr, gm, pose, model, nil)
}

// Depth pre-pass (rendering roadmap Phase 2b): draws between begin and end
// write depth only (same program and vertex path as the lit pass, so the
// depth is bit-identical; alpha-tested cutouts still discard). end switches
// the depth test to LEQUAL, so the lit pass of the same geometry passes and
// everything drawn after (terrain first) is rejected early behind it.
gl3d_pbr_depth_prepass_begin :: proc(pbr: ^GL3D_Pbr) {
    pbr.depth_only = true
    gl.ColorMask(false, false, false, false)
    gl.DepthMask(true)
    gl.DepthFunc(gl.LESS)
}

gl3d_pbr_depth_prepass_end :: proc(pbr: ^GL3D_Pbr) {
    pbr.depth_only = false
    gl.ColorMask(true, true, true, true)
    gl.DepthFunc(gl.LEQUAL)
}

// Use gl3d_env lighting (cascaded shadows, sky ambient, height fog) for
// every following draw; nil goes back to the Frame-block lighting.
gl3d_pbr_use_env :: proc(pbr: ^GL3D_Pbr, env: ^GL3D_Env) {
    pbr.env = env
}

// Give a model's primitives the per-instance matrix attribute (locations
// 6-9, from the shared instance buffer) so it can be drawn instanced. Without
// it gl3d_pbr_draw_model_instanced draws nothing visible.
gl3d_model_enable_instancing :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model) {
    for &g in gm.prims {
        gl.BindVertexArray(g.vao)
        gl.BindBuffer(gl.ARRAY_BUFFER, pbr.inst_vbo)
        for c in 0 ..< 4 {
            loc := u32(6 + c)
            gl.EnableVertexAttribArray(loc)
            gl.VertexAttribPointer(loc, 4, gl.FLOAT, false, size_of(linalg.Matrix4f32), uintptr(c * 16))
            gl.VertexAttribDivisor(loc, 1)
            gl.DisableVertexAttribArray(loc)
        }
    }
    gm.instancing = true
    gl.BindVertexArray(0)
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
}

// Instance matrices stream through one ring buffer: each instanced draw maps
// only its own range (unsynchronised, nothing in flight is overwritten) and
// the ring is orphaned when it wraps, so a frame of ~60 instanced draws costs
// a few small copies instead of re-allocating the whole buffer per draw.
GL3D_INST_RING_MATS :: 65536 // 4 MiB of mat4

@(private)
gl3d_pbr_upload_instances :: proc(pbr: ^GL3D_Pbr, mats: []linalg.Matrix4f32) {
    MAT :: size_of(linalg.Matrix4f32)
    gl.BindBuffer(gl.ARRAY_BUFFER, pbr.inst_vbo)
    bytes := len(mats) * MAT
    if len(mats) > pbr.inst_cap {
        for pbr.inst_cap < len(mats) { pbr.inst_cap *= 2 }
        gl.BufferData(gl.ARRAY_BUFFER, pbr.inst_cap * MAT, nil, gl.STREAM_DRAW)
        pbr.inst_off = 0
    } else if pbr.inst_off + bytes > pbr.inst_cap * MAT {
        gl.BufferData(gl.ARRAY_BUFFER, pbr.inst_cap * MAT, nil, gl.STREAM_DRAW) // orphan
        pbr.inst_off = 0
    }
    dst := gl.MapBufferRange(gl.ARRAY_BUFFER, pbr.inst_off, bytes, gl.MAP_WRITE_BIT | gl.MAP_INVALIDATE_RANGE_BIT | gl.MAP_UNSYNCHRONIZED_BIT)
    if dst != nil {
        mem.copy_non_overlapping(dst, raw_data(mats), bytes)
        gl.UnmapBuffer(gl.ARRAY_BUFFER)
    } else {
        gl.BufferSubData(gl.ARRAY_BUFFER, pbr.inst_off, bytes, raw_data(mats))
    }
    pbr.inst_base = pbr.inst_off
    pbr.inst_off += (bytes + 255) &~ 255
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
}

// Draw many copies of a static model (gl3d_model_enable_instancing first):
// each primitive at instance * node transform (rest pose).
gl3d_pbr_draw_model_instanced :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) {
    if len(instances) == 0 { return }
    gl3d_pbr_upload_instances(pbr, instances)
    gl3d_pbr_draw_impl(r, pbr, gm, pose, linalg.MATRIX4F32_IDENTITY, instances)
}

@(private)
gl3d_pbr_draw_impl :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, instances: []linalg.Matrix4f32) {
    if pbr.motion_mode { gl3d_motion_foliage_impl(r, pbr, gm, pose, model, instances); return }
    gl3d_flush(r) // keep sprite batches in submission order
    gl.UseProgram(pbr.prog)
    gl.VertexAttrib4f(10, 1, 1, 1, 1) // vertex color for meshes without COLOR_0
    aspect := gl3d_aspect(r)
    uniforms := r3d_make_frame_uniforms(&r.camera, aspect, false, r.ambient, r.lights[:], &r.sun, &r.atmosphere)
    gl.BindBuffer(gl.UNIFORM_BUFFER, r.ubo)
    gl.BufferSubData(gl.UNIFORM_BUFFER, 0, size_of(R3D_Frame_Uniforms), &uniforms)
    gl.BindBufferBase(gl.UNIFORM_BUFFER, 0, r.ubo)
    if pbr.env != nil { gl3d_env_bind(pbr.env) }
    gl.Uniform1i(pbr.loc_env, pbr.env != nil ? 1 : 0)
    gl.Uniform1f(pbr.loc_detail, pbr.env != nil ? pbr.detail_normal : 0)
    instanced := instances != nil
    gl.Uniform1i(pbr.loc_instanced, instanced ? 1 : 0)
    gl.Uniform1i(pbr.loc_inst_ext, instanced && pbr.ext_on ? 1 : 0)
    gl3d_inst_bind_palette(pbr, instanced)
    gl.Uniform1i(pbr.loc_depth_only, pbr.depth_only ? 1 : 0)
    {
        FADE_SHIFT := [8][2]f32{{0, 0}, {2, 2}, {1, 3}, {3, 1}, {1, 0}, {3, 2}, {0, 3}, {2, 1}}
        sh := r.taa ? FADE_SHIFT[r.taa_index & 7] : [2]f32{0, 0}
        gl.Uniform3f(pbr.loc_fade, pbr.fade > 0 && pbr.fade < 1 ? pbr.fade : 1, sh.x, sh.y)
    }

    gl.ActiveTexture(gl.TEXTURE2)
    gl.BindTexture(gl.TEXTURE_2D, r.shadow_tex)
    if pbr.detail_tex != 0 {
        gl.ActiveTexture(gl.TEXTURE0 + GL3D_DETAIL_UNIT)
        gl.BindTexture(gl.TEXTURE_2D_ARRAY, pbr.detail_tex)
    }

    tex :: proc(list: []u32, idx: int, fallback: u32) -> u32 {
        if idx >= 0 && idx < len(list) && list[idx] != 0 { return list[idx] }
        return fallback
    }
    def := r3d_default_material()
    for pi in 0 ..< len(gm.prims) {
        if gm.hidden[pi] || gm.prims[pi].index_count == 0 || gm.src.prims[pi].lod != gm.lod { continue }
        p := &gm.src.prims[pi]
        mt := &def
        if p.material >= 0 && p.material < len(gm.src.materials) { mt = &gm.src.materials[p.material] }
        if pbr.depth_only && mt.alpha_mode == .Blend { continue } // blended surfaces never write depth

        if instanced {
            m := linalg.MATRIX4F32_IDENTITY
            if pose != nil && p.node >= 0 && p.node < len(pose.global) { m = pose.global[p.node] }
            if gl3d_inst_prim_skinned(pbr, gm, pi) { m = linalg.MATRIX4F32_IDENTITY } // the palette holds model space
            gl.UniformMatrix4fv(pbr.loc_model, 1, false, &m[0][0])
            gl.Uniform1i(pbr.loc_skinned, 0)
            gl.Uniform1i(pbr.loc_instanced, gl3d_inst_prim_skinned(pbr, gm, pi) ? 2 : 1)
        } else {
            gl3d_pbr_prim_matrix(pbr, gm, pi, pose, model, pbr.loc_skinned, pbr.loc_model)
        }
        gl3d_pbr_prim_morph(pbr, gm, pi, pose, pbr.loc_morph, instanced)
        gl.Uniform2f(pbr.loc_uv_scale, mt.uv_scale.x, mt.uv_scale.y)
        gl.Uniform4f(pbr.loc_base_color, mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w)
        gl.Uniform4f(pbr.loc_mat, mt.metallic, mt.roughness, mt.normal_scale, mt.occlusion_tex >= 0 ? mt.occlusion_strength : 0)
        gl.Uniform3f(pbr.loc_emissive, mt.emissive.x, mt.emissive.y, mt.emissive.z)
        gl.Uniform1f(pbr.loc_alpha_cutoff, mt.alpha_mode == .Mask ? mt.alpha_cutoff : -1)
        gl.Uniform1i(pbr.loc_double_sided, mt.double_sided ? 1 : 0)
        gl.Uniform1i(pbr.loc_blend, mt.alpha_mode == .Blend ? 1 : 0)
        gl.Uniform4f(pbr.loc_wind, mt.wind, mt.wind_height, pbr.wind_time, 0)
        gl.Uniform4fv(pbr.loc_push, 2, &pbr.push[0][0])
        gl.Uniform2f(pbr.loc_wind_dir, pbr.wind_dir.x, pbr.wind_dir.y)
        gl.Uniform4f(pbr.loc_cloth, mt.sheen, mt.wrap, mt.subsurface, mt.sheen_roughness > 0 ? mt.sheen_roughness : 0.5)
        gl.Uniform2f(pbr.loc_coat, mt.clearcoat, mt.clearcoat_roughness > 0 ? mt.clearcoat_roughness : 0.08)
        gl.Uniform1f(pbr.loc_aniso, mt.anisotropy)
        gl.Uniform2f(pbr.loc_weather, mt.weathering, mt.weather_base)
        {
            ds, dstr := r3d_detail_defaults(mt.detail)
            if mt.detail_scale > 0 { ds = mt.detail_scale }
            if mt.detail_strength > 0 { dstr = mt.detail_strength }
            layer: f32 = mt.detail != .None && pbr.detail_tex != 0 ? f32(int(mt.detail) - 1) : -1
            gl.Uniform4f(pbr.loc_detail_mat, layer, ds, dstr, 0)
            has_height := mt.height_tex >= 0 && mt.height_tex < len(gm.tex_linear) && gm.tex_linear[mt.height_tex] != 0
            par := r3d_parallax_uniform(mt, pbr.env != nil ? pbr.parallax : 0, pbr.parallax_distance, layer >= 0, has_height)
            gl.Uniform4f(pbr.loc_parallax, par.x, par.y, par.z, par.w)
            if par.y > 0 {
                gl.ActiveTexture(gl.TEXTURE0 + GL3D_HEIGHT_UNIT)
                gl.BindTexture(gl.TEXTURE_2D, gm.tex_linear[mt.height_tex])
            }
        }
        gl.Uniform1i(pbr.loc_vertex_color, mt.vertex_color && gm.prims[pi].cbo != 0 ? 1 : 0)
        gl.Uniform1i(pbr.loc_normal_rg, mt.normal_tex >= 0 && mt.normal_tex < len(gm.tex_rg) && gm.tex_rg[mt.normal_tex] ? 1 : 0)

        gl.ActiveTexture(gl.TEXTURE0)
        gl.BindTexture(gl.TEXTURE_2D, tex(gm.tex_srgb[:], mt.base_color_tex, pbr.white_tex))
        gl.ActiveTexture(gl.TEXTURE1)
        gl.BindTexture(gl.TEXTURE_2D, tex(gm.tex_linear[:], mt.metal_rough_tex, pbr.white_tex))
        gl.ActiveTexture(gl.TEXTURE3)
        gl.BindTexture(gl.TEXTURE_2D, tex(gm.tex_linear[:], mt.normal_tex, pbr.flat_normal_tex))
        gl.ActiveTexture(gl.TEXTURE4)
        gl.BindTexture(gl.TEXTURE_2D, tex(gm.tex_linear[:], mt.occlusion_tex, pbr.white_tex))
        gl.ActiveTexture(gl.TEXTURE5)
        gl.BindTexture(gl.TEXTURE_2D, tex(gm.tex_srgb[:], mt.emissive_tex, pbr.white_tex))
        gl.ActiveTexture(gl.TEXTURE0)

        if mt.double_sided { gl.Disable(gl.CULL_FACE) } else { gl.Enable(gl.CULL_FACE); gl.CullFace(gl.BACK) }
        gl3d_pbr_issue_draw(pbr, gm, pi, instanced, len(instances))
    }
    gl.BindVertexArray(0)
    gl.Disable(gl.CULL_FACE) // gl3d's sprite paths expect culling off
}

// Bind one primitive and draw it: plain, instanced, GPU-culled indirect or
// per meshlet (the colour, depth pre-pass and foliage motion paths share it).
@(private)
gl3d_pbr_issue_draw :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pi: int, instanced: bool, count: int) {
    gl.BindVertexArray(gm.prims[pi].vao)
    gl3d_set_instance_attribs(gm, instanced, pbr)
    if instanced && pbr.cull.indirect && pbr.cull.mesh_draw >= 0 {
        gl3d_cull_draw_meshlets(pbr, gm, pi)
    } else if instanced && pbr.cull.indirect {
        gl.BindBuffer(gl.DRAW_INDIRECT_BUFFER, pbr.cull.cmd_buf)
        gl.DrawElementsIndirect(gl.TRIANGLES, gl.UNSIGNED_INT, (^gl.DrawElementsIndirectCommand)(uintptr(pbr.cull.cmd_base + pi * GL3D_CULL_CMD_SIZE)))
        gl.BindBuffer(gl.DRAW_INDIRECT_BUFFER, 0)
    } else if instanced {
        gl.DrawElementsInstanced(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil, i32(count))
    } else {
        gl.DrawElements(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil)
    }
}

// Switch the shadow pass to the skinning-aware caster program. Call after
// gl3d_shadow_pass_begin (which binds the shadow target and light matrix).
gl3d_pbr_shadow_begin :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr) {
    if !r.sun.enabled || !r.sun.cast_shadows { return }
    gl3d_pbr_shadow_begin_vp(pbr, r.sun.light_view_proj)
}

// Same with an explicit light matrix (a gl3d_env cascade).
gl3d_pbr_shadow_begin_vp :: proc(pbr: ^GL3D_Pbr, light_vp: linalg.Matrix4f32) {
    gl.UseProgram(pbr.shadow_prog)
    lvp := light_vp
    gl.UniformMatrix4fv(pbr.sloc_light_vp, 1, false, &lvp[0][0])
}

gl3d_pbr_draw_model_shadow :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32) {
    if pbr.env == nil && (!r.sun.enabled || !r.sun.cast_shadows) { return }
    gl3d_pbr_shadow_impl(pbr, gm, pose, model, nil)
}

gl3d_pbr_draw_model_shadow_instanced :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, instances: []linalg.Matrix4f32) {
    if len(instances) == 0 { return }
    gl3d_pbr_upload_instances(pbr, instances)
    gl3d_pbr_shadow_impl(pbr, gm, pose, linalg.MATRIX4F32_IDENTITY, instances)
}

@(private="file")
gl3d_pbr_shadow_impl :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pose: ^R3D_Model_Pose, model: linalg.Matrix4f32, instances: []linalg.Matrix4f32) {
    instanced := instances != nil
    gl.Uniform1i(pbr.sloc_instanced, instanced ? 1 : 0)
    gl.Uniform1i(pbr.sloc_inst_ext, instanced && pbr.ext_on ? 1 : 0)
    gl3d_inst_bind_palette(pbr, instanced)
    def := r3d_default_material()
    for pi in 0 ..< len(gm.prims) {
        if gm.hidden[pi] || gm.prims[pi].index_count == 0 || gm.src.prims[pi].lod != gm.lod { continue }
        p := &gm.src.prims[pi]
        mt := &def
        if p.material >= 0 && p.material < len(gm.src.materials) { mt = &gm.src.materials[p.material] }
        if instanced {
            m := linalg.MATRIX4F32_IDENTITY
            if pose != nil && p.node >= 0 && p.node < len(pose.global) { m = pose.global[p.node] }
            if gl3d_inst_prim_skinned(pbr, gm, pi) { m = linalg.MATRIX4F32_IDENTITY }
            gl.UniformMatrix4fv(pbr.sloc_model, 1, false, &m[0][0])
            gl.Uniform1i(pbr.sloc_skinned, 0)
            gl.Uniform1i(pbr.sloc_instanced, gl3d_inst_prim_skinned(pbr, gm, pi) ? 2 : 1)
        } else {
            gl3d_pbr_prim_matrix(pbr, gm, pi, pose, model, pbr.sloc_skinned, pbr.sloc_model)
        }
        gl3d_pbr_prim_morph(pbr, gm, pi, pose, pbr.sloc_morph, instanced)
        masked := mt.alpha_mode == .Mask && mt.base_color_tex >= 0 && mt.base_color_tex < len(gm.tex_srgb) && gm.tex_srgb[mt.base_color_tex] != 0
        gl.Uniform1f(pbr.sloc_alpha_cutoff, masked ? mt.alpha_cutoff : -1)
        gl.Uniform2f(pbr.sloc_uv_scale, mt.uv_scale.x, mt.uv_scale.y)
        gl.Uniform4f(pbr.sloc_base_color, mt.base_color.x, mt.base_color.y, mt.base_color.z, mt.base_color.w)
        gl.Uniform4f(pbr.sloc_wind, mt.wind, mt.wind_height, pbr.wind_time, 0)
        gl.Uniform4fv(pbr.sloc_push, 2, &pbr.push[0][0])
        gl.Uniform2f(pbr.sloc_wind_dir, pbr.wind_dir.x, pbr.wind_dir.y)
        if masked {
            gl.ActiveTexture(gl.TEXTURE0)
            gl.BindTexture(gl.TEXTURE_2D, gm.tex_srgb[mt.base_color_tex])
        }
        gl.BindVertexArray(gm.prims[pi].vao)
        gl3d_set_instance_attribs(gm, instanced, pbr)
        if instanced {
            gl.DrawElementsInstanced(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil, i32(len(instances)))
        } else {
            gl.DrawElements(gl.TRIANGLES, gm.prims[pi].index_count, gl.UNSIGNED_INT, nil)
        }
    }
    gl.BindVertexArray(0)
}

GL3D_DETAIL_UNIT :: 8
GL3D_HEIGHT_UNIT :: 30 // R3D_Material.height_tex

// Builds the authored detail map array (r3d_detail.odin, one layer per kind)
// and keeps it on the renderer; materials with `detail != .None` sample it.
// Opt-in: CPU generation takes a few tens of ms.
gl3d_pbr_detail_maps_init :: proc(p: ^GL3D_Pbr, size: int = R3D_DETAIL_SIZE) {
    if p.detail_tex != 0 { return }
    layers := len(R3D_Detail) - 1
    gl.GenTextures(1, &p.detail_tex)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, p.detail_tex)
    gl.TexImage3D(gl.TEXTURE_2D_ARRAY, 0, gl.RGBA8, i32(size), i32(size), i32(layers), 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
    for k in R3D_Detail {
        if k == .None { continue }
        px := r3d_detail_generate(k, size)
        defer delete(px)
        gl.TexSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, i32(int(k) - 1), i32(size), i32(size), 1, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(px))
    }
    gl.GenerateMipmap(gl.TEXTURE_2D_ARRAY)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_S, gl.REPEAT)
    gl.TexParameteri(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_WRAP_T, gl.REPEAT)
    gl.TexParameterf(gl.TEXTURE_2D_ARRAY, gl.TEXTURE_MAX_ANISOTROPY, 8)
    gl.BindTexture(gl.TEXTURE_2D_ARRAY, 0)
}
