package voidengine

// ============================================================================
// r3d — shared 3D sprite rendering core (backend-agnostic)
//
// Used by both the OpenGL (gl3d) and Vulkan (vk3d) backends. Contains the
// camera model, light model, billboard math, and the GPU instance layout that
// both backends upload to the vertex stage.
//
// Design: sprites are 3D quads. The CPU resolves each sprite into a world
// space basis (right/up vectors, scaled and rotated) so the vertex shader is
// trivial and identical across backends.
// ============================================================================

import "core:math"
import "core:math/linalg"

R3D_MAX_LIGHTS :: 16

// How a sprite quad orients itself in 3D space.
R3D_Billboard :: enum i32 {
    Spherical,   // fully camera-facing (classic billboard)
    Cylindrical, // camera-facing around the world Y axis only (trees, characters)
    FlatXZ,      // horizontal quad in world space (floors, ground decals), normal +Y
    FlatXY,      // vertical quad in world space (walls, backdrop), normal +Z
}

R3D_Camera :: struct {
    position: linalg.Vector3f32,
    yaw:      f32, // radians; 0 looks down -Z, positive turns toward +X
    pitch:    f32, // radians; positive looks up
    fov_y:    f32, // radians
    near_z:   f32,
    far_z:    f32,
    // Orthographic mode (2D games): when > 0 the camera projects an ortho box
    // ortho_height world units tall (width = height * aspect), centered on
    // position, instead of using fov_y. 0 keeps the perspective camera.
    ortho_height: f32,
    // Sub-pixel projection offset in NDC units (TAA jitter; the renderer sets
    // it on its own copy each frame). Zero for game-side cameras and picking.
    jitter: [2]f32,
    // Bank about the view direction (radians; positive: the right side goes
    // down, as an aircraft rolling right). 0 keeps the world-up view.
    roll: f32,
}

// Point light. color is linear HDR intensity (values > 1 feed bloom).
R3D_Light :: struct {
    position: linalg.Vector3f32,
    color:    linalg.Vector3f32,
    radius:   f32, // attenuation range; intensity falls to 0 at this distance
}

R3D_Sprite_Options :: struct {
    color:         linalg.Vector4f32, // RGBA tint (linear-ish; multiplies texture)
    rotation:      f32,               // in-plane rotation, radians
    uv_rect:       linalg.Vector4f32, // u, v, u_size, v_size (atlas subrect or tiling)
    spec_strength: f32,               // Blinn-Phong specular multiplier
    shininess:     f32,               // specular exponent
    emissive:      f32,               // self-illumination multiplier (feeds bloom)
    billboard:     R3D_Billboard,
}

r3d_default_sprite_options :: proc "contextless" () -> R3D_Sprite_Options {
    return R3D_Sprite_Options{
        color         = {1, 1, 1, 1},
        rotation      = 0,
        uv_rect       = {0, 0, 1, 1},
        spec_strength = 0.5,
        shininess     = 32,
        emissive      = 0,
        billboard     = .Spherical,
    }
}

// GPU instance layout — uploaded verbatim as per-instance vertex attributes.
// Stride is 96 bytes; attribute offsets are shared by both backends.
R3D_Instance :: struct {
    origin:  linalg.Vector3f32, // world center
    right:   linalg.Vector3f32, // world right basis, scaled by width
    up:      linalg.Vector3f32, // world up basis, scaled by height
    normal:  linalg.Vector3f32, // geometric normal (pre normal-map)
    uv_rect: linalg.Vector4f32,
    color:   linalg.Vector4f32,
    params:  linalg.Vector4f32, // x: spec_strength, y: shininess, z: emissive, w: unused
}

R3D_INSTANCE_STRIDE :: size_of(R3D_Instance) // 96

// CPU-side debug line vertex — accumulated per frame by both backends and
// drawn depth-tested after all scene geometry, then cleared.
R3D_Debug_Vertex :: struct {
    pos:   linalg.Vector3f32,
    color: linalg.Vector4f32,
}

R3D_DEBUG_VERTEX_STRIDE :: size_of(R3D_Debug_Vertex) // 28

// Frame uniforms — std140-compatible, bound as a UBO on both backends.
R3D_Frame_Uniforms :: struct {
    // NOTE: both Matrix4f32 members FIRST — Odin aligns matrices to 32 bytes,
    // std140 aligns mat4 to 16. Keeping matrices at offsets 0 and 64 makes the
    // Odin struct layout identical to the GLSL std140 block (800 bytes).
    view_proj:       linalg.Matrix4f32,
    light_view_proj: linalg.Matrix4f32,
    camera_pos:      linalg.Vector4f32, // xyz = position
    ambient:         linalg.Vector4f32, // rgb = ambient light
    light_pos:       [R3D_MAX_LIGHTS]linalg.Vector4f32,   // xyz = pos, w = radius
    light_color:     [R3D_MAX_LIGHTS]linalg.Vector4f32,   // rgb = HDR intensity
    meta:            linalg.Vector4f32, // x = num_lights
    sun_dir:         linalg.Vector4f32, // xyz = direction light travels
    sun_color:       linalg.Vector4f32, // rgb = HDR intensity
    shadow_params:   linalg.Vector4f32, // x = shadows on, y = bias, z = texel, w = 1 if NDC z needs remap (GL)
    fog_color:       linalg.Vector4f32, // rgb = distance fog color
    fog_params:      linalg.Vector4f32, // x = density (squared-distance), y = sun halo scale
    sky_zenith:      linalg.Vector4f32, // rgb = sky color overhead
    sky_horizon:     linalg.Vector4f32, // rgb = sky color at the horizon
}

// Directional light (the "sun") with optional shadow casting.
R3D_Sun :: struct {
    direction:      linalg.Vector3f32, // direction light travels (from sun toward scene)
    color:          linalg.Vector3f32, // linear HDR intensity
    enabled:        bool,
    cast_shadows:   bool,
    shadow_radius:  f32,  // ortho half-extent of the shadow frustum
    shadow_bias:    f32,  // depth bias when sampling
    // computed each frame via r3d_sun_view_proj:
    light_view_proj: linalg.Matrix4f32,
    shadow_texel:    f32, // 1 / shadow map resolution
}

// Atmosphere: sky gradient + distance fog + sun halo, shared by both
// backends. The sky program and the lit shaders read these from the Frame UBO.
R3D_Atmosphere :: struct {
    sky_zenith:  linalg.Vector4f32, // rgb at the top of the sky
    sky_horizon: linalg.Vector4f32, // rgb at the horizon
    fog_color:   linalg.Vector4f32, // rgb distance fog (usually ~horizon)
    fog_density: f32,               // squared-distance density (0 = off)
    sun_halo:    f32,               // halo glow scale around the sun disc
    _:           [3]f32,
}

// Void-purple defaults: dusky indigo sky, faint violet fog.
r3d_default_atmosphere :: proc "contextless" () -> R3D_Atmosphere {
    return R3D_Atmosphere{
        sky_zenith  = {0.03, 0.02, 0.10, 1},
        sky_horizon = {0.35, 0.12, 0.38, 1},
        fog_color   = {0.20, 0.08, 0.26, 1},
        fog_density = 0.008,
        sun_halo    = 1.0,
    }
}

// Right-handed orthographic projection, OpenGL clip conventions (z in [-1,1]).
// NOTE: Odin matrix comma-indexing is m[row, column] — translation belongs in
// column 3, i.e. m[0,3]/m[1,3]/m[2,3] (NOT m[3,0..2], which is the w-row).
r3d_ortho_gl :: proc "contextless" (left, right, bottom, top, near_z, far_z: f32) -> (m: linalg.Matrix4f32) {
    m[0, 0] = 2 / (right - left)
    m[1, 1] = 2 / (top - bottom)
    m[2, 2] = -2 / (far_z - near_z)
    m[0, 3] = -(right + left) / (right - left)
    m[1, 3] = -(top + bottom) / (top - bottom)
    m[2, 3] = -(far_z + near_z) / (far_z - near_z)
    m[3, 3] = 1
    return
}

// Right-handed orthographic projection, Vulkan clip conventions (z in [0,1], Y flipped).
r3d_ortho_vk :: proc "contextless" (left, right, bottom, top, near_z, far_z: f32) -> (m: linalg.Matrix4f32) {
    m[0, 0] = 2 / (right - left)
    m[1, 1] = -2 / (top - bottom)
    m[2, 2] = -1 / (far_z - near_z)
    m[0, 3] = -(right + left) / (right - left)
    m[1, 3] = -(top + bottom) / (top - bottom)
    m[2, 3] = -near_z / (far_z - near_z)
    m[3, 3] = 1
    return
}

// Build the sun's shadow view-projection: an ortho box of `shadow_radius`
// around `center`, looking along the sun direction. Result is also stored
// in sun.light_view_proj.
r3d_sun_view_proj :: proc "contextless" (sun: ^R3D_Sun, center: linalg.Vector3f32, vulkan: bool) -> linalg.Matrix4f32 {
    radius := max(sun.shadow_radius, 1.0)
    dir := linalg.normalize(sun.direction)
    eye := center - dir * (radius * 2)
    view := linalg.matrix4_look_at(eye, center, linalg.Vector3f32{0, 1, 0})
    near_z: f32 = 0.1
    far_z  := radius * 4
    proj := vulkan ? r3d_ortho_vk(-radius, radius, -radius, radius, near_z, far_z) :
                     r3d_ortho_gl(-radius, radius, -radius, radius, near_z, far_z)
    sun.light_view_proj = proj * view
    return sun.light_view_proj
}

// Camera basis vectors from yaw/pitch, then roll about forward.
// yaw=0, pitch=0, roll=0 -> right=(1,0,0), up=(0,1,0), forward=(0,0,-1)
r3d_camera_basis :: proc "contextless" (cam: ^R3D_Camera) -> (right, up, forward: linalg.Vector3f32) {
    cp := math.cos(cam.pitch)
    sp := math.sin(cam.pitch)
    cy := math.cos(cam.yaw)
    sy := math.sin(cam.yaw)
    forward = {cp * sy, sp, -cp * cy}
    right   = {cy, 0, sy}
    up      = linalg.normalize(linalg.cross(right, forward))
    if cam.roll != 0 {
        cr, sr := math.cos(cam.roll), math.sin(cam.roll)
        right, up = right * cr - up * sr, up * cr + right * sr
    }
    return
}

// The up vector the view matrix is built with: world up, or the rolled one.
r3d_camera_view_up :: proc "contextless" (cam: ^R3D_Camera) -> linalg.Vector3f32 {
    if cam.roll == 0 { return {0, 1, 0} }
    _, up, _ := r3d_camera_basis(cam)
    return up
}

// Resolve a sprite into a GPU instance: billboard orientation, in-plane
// rotation, and scale baked into the right/up basis vectors.
r3d_make_instance :: proc "contextless" (
    cam:  ^R3D_Camera,
    pos:  linalg.Vector3f32,
    size: linalg.Vector2f32,
    opts: R3D_Sprite_Options,
) -> (inst: R3D_Instance) {
    right, up: linalg.Vector3f32

    cam_right, cam_up, _ := r3d_camera_basis(cam)

    switch opts.billboard {
    case .Spherical:
        right = cam_right
        up    = cam_up
    case .Cylindrical:
        // Face the camera, but stay upright on the world Y axis.
        to_cam := cam.position - pos
        to_cam.y = 0
        len_xz := linalg.length(to_cam)
        facing: linalg.Vector3f32 = {0, 0, 1}
        if len_xz > 1e-5 {
            facing = to_cam / len_xz
        }
        right = linalg.normalize(linalg.cross(linalg.Vector3f32{0, 1, 0}, facing))
        up    = {0, 1, 0}
    case .FlatXZ:
        // up = -Z so that cross(right, up) = +Y (floor lit from above)
        right = {1, 0, 0}
        up    = {0, 0, -1}
    case .FlatXY:
        right = {1, 0, 0}
        up    = {0, 1, 0}
    }

    // In-plane rotation: rotate the basis within its own plane.
    c := math.cos(opts.rotation)
    s := math.sin(opts.rotation)
    r2 := right * c + up * s
    u2 := up * c - right * s

    inst.origin  = pos
    inst.right   = r2 * size.x
    inst.up      = u2 * size.y
    inst.normal  = linalg.normalize(linalg.cross(r2, u2))
    inst.uv_rect = opts.uv_rect
    inst.color   = opts.color
    inst.params  = {opts.spec_strength, opts.shininess, opts.emissive, 0}
    return
}

// Right-handed perspective projection, OpenGL clip conventions
// (camera looks down -Z, NDC z in [-1, 1]).
r3d_perspective_gl :: proc "contextless" (fov_y, aspect, near_z, far_z: f32) -> (m: linalg.Matrix4f32) {
    f := 1.0 / math.tan(0.5 * fov_y)
    m[0, 0] = f / aspect
    m[1, 1] = f
    m[2, 2] = (far_z + near_z) / (near_z - far_z)
    m[3, 2] = -1
    m[2, 3] = 2 * far_z * near_z / (near_z - far_z)
    return
}

// Right-handed perspective projection, Vulkan clip conventions
// (camera looks down -Z, NDC z in [0, 1], Y flipped to match GL orientation).
r3d_perspective_vk :: proc "contextless" (fov_y, aspect, near_z, far_z: f32) -> (m: linalg.Matrix4f32) {
    f := 1.0 / math.tan(0.5 * fov_y)
    m[0, 0] = f / aspect
    m[1, 1] = -f
    m[2, 2] = far_z / (near_z - far_z)
    m[3, 2] = -1
    m[2, 3] = far_z * near_z / (near_z - far_z)
    return
}

// World-space direction expressed in the camera's view space (right-handed,
// -Z forward), normalised. Used for screen-space effects such as contact
// shadows that march toward the sun from view-space positions.
r3d_dir_to_view :: proc "contextless" (cam: ^R3D_Camera, dir: linalg.Vector3f32) -> linalg.Vector3f32 {
    _, _, forward := r3d_camera_basis(cam)
    view := linalg.matrix4_look_at(cam.position, cam.position + forward, r3d_camera_view_up(cam))
    v := view * linalg.Vector4f32{dir.x, dir.y, dir.z, 0}
    l := linalg.length(v.xyz)
    return l > 1e-6 ? v.xyz / l : linalg.Vector3f32{0, 0, -1}
}

// View matrix (world -> view space, -z forward) of a camera.
r3d_camera_view :: proc "contextless" (cam: ^R3D_Camera) -> linalg.Matrix4f32 {
    _, _, forward := r3d_camera_basis(cam)
    return linalg.matrix4_look_at(cam.position, cam.position + forward, r3d_camera_view_up(cam))
}

// View-projection matrix for the given camera and backend clip conventions.
r3d_camera_view_proj :: proc "contextless" (cam: ^R3D_Camera, aspect: f32, vulkan: bool) -> linalg.Matrix4f32 {
    _, _, forward := r3d_camera_basis(cam)
    view := linalg.matrix4_look_at(cam.position, cam.position + forward, r3d_camera_view_up(cam))
    proj: linalg.Matrix4f32
    if cam.ortho_height > 0 {
        hh := cam.ortho_height * 0.5
        hw := hh * aspect
        near_z := cam.near_z
        far_z  := cam.far_z > near_z ? cam.far_z : near_z + 1000
        proj = vulkan ? r3d_ortho_vk(-hw, hw, -hh, hh, near_z, far_z) :
                        r3d_ortho_gl(-hw, hw, -hh, hh, near_z, far_z)
    } else {
        proj = vulkan ? r3d_perspective_vk(cam.fov_y, aspect, cam.near_z, cam.far_z) :
                        r3d_perspective_gl(cam.fov_y, aspect, cam.near_z, cam.far_z)
    }
    if cam.jitter != {0, 0} {
        // clip.xy += jitter * clip.w: a pure screen-space shift for both projections
        for c in 0 ..< 4 {
            proj[0, c] += cam.jitter[0] * proj[3, c]
            proj[1, c] += cam.jitter[1] * proj[3, c]
        }
    }
    return proj * view
}

// Halton(2, 3) sub-pixel offset in [-0.5, 0.5) pixels for TAA frame `index`
// (8-frame cycle), converted to NDC units for a width x height target.
r3d_taa_jitter :: proc "contextless" (index: int, width, height: i32) -> [2]f32 {
    halton :: proc "contextless" (i, base: int) -> f32 {
        f: f32 = 1
        r: f32 = 0
        n := i
        for n > 0 {
            f /= f32(base)
            r += f * f32(n % base)
            n /= base
        }
        return r
    }
    i := index % 8 + 1
    jx := halton(i, 2) - 0.5
    jy := halton(i, 3) - 0.5
    return {2 * jx / f32(max(width, 1)), 2 * jy / f32(max(height, 1))}
}

// r3d_taa_jitter over `phases` Halton (2, 3) points instead of 8: temporal
// upscaling needs about 8 x (output / internal pixels) to cover each output
// pixel's footprint (Phase 5d).
r3d_taa_jitter_phases :: proc "contextless" (index: int, width, height: i32, phases: int) -> [2]f32 {
    halton :: proc "contextless" (i, base: int) -> f32 {
        f: f32 = 1
        r: f32 = 0
        n := i
        for n > 0 {
            f /= f32(base)
            r += f * f32(n % base)
            n /= base
        }
        return r
    }
    i := index % max(phases, 1) + 1
    return {2 * (halton(i, 2) - 0.5) / f32(max(width, 1)), 2 * (halton(i, 3) - 0.5) / f32(max(height, 1))}
}

// CPU mirror of the static-depth TAA history fetch. `uv` is the output pixel,
// `depth` is the current GL depth, `reproj` is previous unjittered VP times
// inverse current jittered VP, and `jitter_uv` is current NDC jitter times 0.5.
// Native resolves compensate after the perspective divide so they agree with
// object motion; temporal upscaling already includes that offset in its fetch.
r3d_taa_reproject_uv :: proc "contextless" (uv: [2]f32, depth: f32, reproj: linalg.Matrix4f32, jitter_uv: [2]f32, temporal_upscale: bool) -> (history: [2]f32, w: f32) {
    t := temporal_upscale ? uv + jitter_uv : uv
    p := reproj * [4]f32{t.x * 2 - 1, t.y * 2 - 1, depth * 2 - 1, 1}
    w = p.w
    history = {p.x, p.y}
    history = history / w * 0.5 + 0.5
    if !temporal_upscale { history += jitter_uv }
    return
}

// Fill a frame-uniform block from scene state.
r3d_make_frame_uniforms :: proc "contextless" (
    cam:       ^R3D_Camera,
    aspect:    f32,
    vulkan:    bool,
    ambient:   linalg.Vector3f32,
    lights:    []R3D_Light,
    sun:       ^R3D_Sun = nil,
    atmo:      ^R3D_Atmosphere = nil,
) -> (u: R3D_Frame_Uniforms) {
    u.view_proj  = r3d_camera_view_proj(cam, aspect, vulkan)
    u.camera_pos = {cam.position.x, cam.position.y, cam.position.z, 0}
    u.ambient    = {ambient.x, ambient.y, ambient.z, 0}
    n := min(len(lights), R3D_MAX_LIGHTS)
    for i in 0 ..< n {
        u.light_pos[i]   = {lights[i].position.x, lights[i].position.y, lights[i].position.z, lights[i].radius}
        u.light_color[i] = {lights[i].color.x, lights[i].color.y, lights[i].color.z, 0}
    }
    u.meta = {f32(n), 0, 0, 0}
    if sun != nil && sun.enabled {
        u.light_view_proj = sun.light_view_proj
        dir := linalg.normalize(sun.direction)
        u.sun_dir   = {dir.x, dir.y, dir.z, 0}
        u.sun_color = {sun.color.x, sun.color.y, sun.color.z, 0}
        z_remap: f32 = vulkan ? 0 : 1
        on: f32 = sun.cast_shadows ? 1 : 0
        u.shadow_params = {on, sun.shadow_bias, sun.shadow_texel, z_remap}
    }
    if atmo != nil {
        u.fog_color   = atmo.fog_color
        u.fog_params  = {atmo.fog_density, atmo.sun_halo, 0, 0}
        u.sky_zenith  = atmo.sky_zenith
        u.sky_horizon = atmo.sky_horizon
    }
    return
}
