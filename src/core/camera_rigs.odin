package voidengine

import "core:math"
import "core:math/linalg"

// ============================================================================
// Camera rigs beyond the free-fly / orbit cameras (camera3d.odin) and the
// riding follow camera (follow3d.odin):
//
//   FPS:  R3D_Fps_Rig (mouse look with a pitch clamp, eye height, yaw-relative
//         movement), r3d_hitscan (world + target spheres, nearest wins), and
//         R3D_Lag_Track (a short position history per target so a server can
//         test a shot against where targets were when the shooter fired:
//         the lag-compensation primitive).
//   RTS:  R3D_Rts_Rig (top-down: pan scaled by height, zoom, rotate, edge
//         scroll), ground picking from the mouse, box selection by projecting
//         unit positions, and a per-unit order queue (shift-queue semantics).
//
// All backend-agnostic; they only write an R3D_Camera.
// ============================================================================

R3D_Fps_Rig :: struct {
    yaw, pitch:  f32, // radians (R3D_Camera convention: yaw 0 looks down -Z)
    sensitivity: f32, // radians per mouse pixel
    pitch_limit: f32, // radians either way
    eye_height:  f32, // metres above the feet
    fov_y:       f32,
}

r3d_fps_rig_default :: proc "contextless" () -> R3D_Fps_Rig {
    return {sensitivity = 0.0022, pitch_limit = math.to_radians(f32(88)), eye_height = 1.62, fov_y = math.to_radians(f32(75))}
}

// Mouse delta in pixels (y down = look down).
r3d_fps_rig_look :: proc "contextless" (r: ^R3D_Fps_Rig, dx, dy: f32) {
    r.yaw += dx * r.sensitivity
    r.pitch = min(max(r.pitch - dy * r.sensitivity, -r.pitch_limit), r.pitch_limit)
    r.yaw = math.mod(r.yaw + math.PI, 2 * math.PI)
    if r.yaw < 0 { r.yaw += 2 * math.PI }
    r.yaw -= math.PI
}

r3d_fps_rig_apply :: proc "contextless" (r: ^R3D_Fps_Rig, cam: ^R3D_Camera, feet: [3]f32) {
    cam.position = feet + {0, r.eye_height, 0}
    cam.yaw = r.yaw
    cam.pitch = r.pitch
    cam.fov_y = r.fov_y
    if cam.near_z <= 0 { cam.near_z = 0.05 }
    if cam.far_z <= 0 { cam.far_z = 1000 }
}

// Movement stick / WASD (x right, y forward) -> world XZ direction on the
// ground plane, independent of pitch; length <= 1.
r3d_fps_rig_wish :: proc "contextless" (r: ^R3D_Fps_Rig, move: [2]f32) -> [3]f32 {
    fwd := [3]f32{math.sin(r.yaw), 0, -math.cos(r.yaw)}
    right := [3]f32{math.cos(r.yaw), 0, math.sin(r.yaw)}
    v := right * move.x + fwd * move.y
    l := linalg.length(v)
    return l > 1 ? v / l : v
}

R3D_Hit_Target :: struct {
    center: [3]f32,
    radius: f32,
}

R3D_Hitscan_Result :: struct {
    hit:    bool,
    target: int, // index into targets; -1 = world geometry
    t:      f32,
    point:  [3]f32,
    normal: [3]f32,
}

// Nearest of: world triangles (mask) and target spheres along the ray. A
// target behind a wall is not hit.
r3d_hitscan :: proc(w: ^R3D_Collision_World, origin, dir: [3]f32, range: f32, mask: u32, targets: []R3D_Hit_Target) -> (res: R3D_Hitscan_Result) {
    d := linalg.normalize(dir)
    res.target = -1
    res.t = range
    if w != nil {
        t, n, hit := r3d_raycast(w, origin, d, range, mask)
        if hit { res = {hit = true, target = -1, t = t, normal = n} }
    }
    for tg, i in targets {
        t, hit := ray3d_sphere({origin = origin, dir = d}, tg.center, tg.radius)
        if hit && t >= 0 && t < res.t {
            res = {hit = true, target = i, t = t, normal = linalg.normalize(origin + d * t - tg.center)}
        }
    }
    res.point = origin + d * res.t
    return
}

// Position history of one target (ring buffer, oldest overwritten).
R3D_LAG_SAMPLES :: 64

R3D_Lag_Track :: struct {
    time:  [R3D_LAG_SAMPLES]f64,
    pos:   [R3D_LAG_SAMPLES][3]f32,
    count: int,
    head:  int, // next write
}

r3d_lag_record :: proc "contextless" (l: ^R3D_Lag_Track, time: f64, pos: [3]f32) {
    l.time[l.head] = time
    l.pos[l.head] = pos
    l.head = (l.head + 1) % R3D_LAG_SAMPLES
    l.count = min(l.count + 1, R3D_LAG_SAMPLES)
}

// Position at `time`, interpolated between the bracketing samples; clamped to
// the oldest / newest sample outside the history.
r3d_lag_sample :: proc "contextless" (l: ^R3D_Lag_Track, time: f64) -> [3]f32 {
    if l.count == 0 { return {} }
    newest := (l.head - 1 + R3D_LAG_SAMPLES) % R3D_LAG_SAMPLES
    oldest := (l.head - l.count + R3D_LAG_SAMPLES) % R3D_LAG_SAMPLES
    if time >= l.time[newest] { return l.pos[newest] }
    if time <= l.time[oldest] { return l.pos[oldest] }
    for k in 0 ..< l.count - 1 {
        a := (oldest + k) % R3D_LAG_SAMPLES
        b := (a + 1) % R3D_LAG_SAMPLES
        if time >= l.time[a] && time <= l.time[b] {
            span := l.time[b] - l.time[a]
            f := span > 0 ? f32((time - l.time[a]) / span) : 0
            return l.pos[a] + (l.pos[b] - l.pos[a]) * f
        }
    }
    return l.pos[newest]
}

// ---------------------------------------------------------------------------
// RTS / top-down
// ---------------------------------------------------------------------------

R3D_Rts_Rig :: struct {
    focus:       [3]f32, // ground point under the screen centre
    yaw:         f32,
    pitch:       f32,    // radians below the horizon (positive = looking down)
    height:      f32,    // camera distance along the view ray (zoom)
    min_height, max_height: f32,
    pan_speed:   f32,    // screen-heights per second
    fov_y:       f32,
}

r3d_rts_rig_default :: proc "contextless" () -> R3D_Rts_Rig {
    return {pitch = math.to_radians(f32(55)), height = 40, min_height = 8, max_height = 120, pan_speed = 0.9, fov_y = math.to_radians(f32(45))}
}

// pan: x right, y up-screen (forward on the ground); zoom: + = closer;
// rotate: radians.
r3d_rts_rig_input :: proc "contextless" (r: ^R3D_Rts_Rig, pan: [2]f32, zoom, rotate, dt: f32) {
    r.yaw += rotate
    fwd := [3]f32{math.sin(r.yaw), 0, -math.cos(r.yaw)}
    right := [3]f32{math.cos(r.yaw), 0, math.sin(r.yaw)}
    speed := r.pan_speed * r.height * dt // pan in proportion to the view size
    r.focus += (right * pan.x + fwd * pan.y) * speed
    r.height = min(max(r.height * math.pow(0.85, zoom), r.min_height), r.max_height)
}

// Edge scrolling: -1..1 per axis when the mouse is within `margin` pixels of
// a screen edge (y up-screen positive).
r3d_rts_edge_pan :: proc "contextless" (mx, my, w, h, margin: f32) -> (pan: [2]f32) {
    if mx < margin { pan.x = -1 } else if mx > w - margin { pan.x = 1 }
    if my < margin { pan.y = 1 } else if my > h - margin { pan.y = -1 }
    return
}

r3d_rts_rig_apply :: proc "contextless" (r: ^R3D_Rts_Rig, cam: ^R3D_Camera) {
    fwd := [3]f32{math.sin(r.yaw) * math.cos(r.pitch), -math.sin(r.pitch), -math.cos(r.yaw) * math.cos(r.pitch)}
    cam.position = r.focus - fwd * r.height
    cam.yaw = r.yaw
    cam.pitch = -r.pitch
    cam.fov_y = r.fov_y
    if cam.near_z <= 0 { cam.near_z = 0.5 }
    if cam.far_z <= 0 { cam.far_z = 2000 }
}

// Ground point under a screen pixel: the collision world when given (mask),
// else the plane y = plane_y.
r3d_pick_ground :: proc(cam: ^R3D_Camera, sx, sy, w, h: f32, world: ^R3D_Collision_World = nil, mask: u32 = 0, plane_y: f32 = 0) -> (p: [3]f32, ok: bool) {
    ray := ray3d_from_screen(cam, sx, sy, w, h, false)
    if world != nil {
        t, _, hit := r3d_raycast(world, ray.origin, ray.dir, cam.far_z, mask)
        if hit { return ray.origin + ray.dir * t, true }
    }
    t, hit := ray3d_plane(ray, {0, plane_y, 0}, {0, 1, 0})
    if !hit || t < 0 { return {}, false }
    return ray3d_at(ray, t), true
}

// Screen pixel (y down) of a world point; ok = false behind the camera.
r3d_project_to_screen :: proc "contextless" (cam: ^R3D_Camera, p: [3]f32, w, h: f32) -> (s: [2]f32, ok: bool) {
    vp := r3d_camera_view_proj(cam, w / max(h, 1), false)
    c := vp * [4]f32{p.x, p.y, p.z, 1}
    if c.w <= 1e-6 { return {}, false }
    nx, ny := c.x / c.w, c.y / c.w
    return {(nx + 1) * 0.5 * w, (1 - ny) * 0.5 * h}, true
}

// Box select: indices of `points` whose projection falls inside the screen
// rectangle spanned by a and b (any corner order). Appends to `out`.
r3d_select_in_rect :: proc(cam: ^R3D_Camera, w, h: f32, a, b: [2]f32, points: [][3]f32, out: ^[dynamic]int) {
    lo := [2]f32{min(a.x, b.x), min(a.y, b.y)}
    hi := [2]f32{max(a.x, b.x), max(a.y, b.y)}
    for p, i in points {
        s, ok := r3d_project_to_screen(cam, p, w, h)
        if ok && s.x >= lo.x && s.x <= hi.x && s.y >= lo.y && s.y <= hi.y { append(out, i) }
    }
}

R3D_Order_Kind :: enum u8 {
    Move,
    Attack,
    Hold,
    Stop,
}

R3D_Order :: struct {
    kind:   R3D_Order_Kind,
    point:  [3]f32,
    target: int, // unit id for Attack; -1 = none
}

R3D_ORDER_QUEUE_MAX :: 16

// Per-unit order queue: a plain click replaces the queue, shift-click
// appends (up to the cap); Stop clears it.
R3D_Order_Queue :: struct {
    items: [R3D_ORDER_QUEUE_MAX]R3D_Order,
    count: int,
}

r3d_order_issue :: proc "contextless" (q: ^R3D_Order_Queue, o: R3D_Order, queued: bool) -> bool {
    if o.kind == .Stop { q.count = 0; return true }
    if !queued { q.count = 0 }
    if q.count >= R3D_ORDER_QUEUE_MAX { return false }
    q.items[q.count] = o
    q.count += 1
    return true
}

r3d_order_current :: proc "contextless" (q: ^R3D_Order_Queue) -> (R3D_Order, bool) {
    if q.count == 0 { return {}, false }
    return q.items[0], true
}

// The unit finished its current order: advance to the next.
r3d_order_complete :: proc "contextless" (q: ^R3D_Order_Queue) {
    if q.count == 0 { return }
    for i in 0 ..< q.count - 1 { q.items[i] = q.items[i + 1] }
    q.count -= 1
}
