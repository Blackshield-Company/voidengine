package voidengine

import "core:math"
import "core:math/linalg"

// ============================================================================
// cover3d: third-person shooter pieces (CSH).
//
//   R3D_Shoulder_Rig  an over-the-shoulder camera: orbit (yaw, pitch) about
//                     a pivot above the character's feet, offset to one
//                     shoulder, pulled in by a sphere sweep so it never ends
//                     inside a wall; the shoulder swaps smoothly, and an aim
//                     blend brings it closer with a narrower FOV.
//   Cover             found from the collision world alone (no authored cover
//                     markers): r3d_cover_probe casts rays at waist height
//                     toward a wall, measures its height (low cover can be
//                     vaulted and fired over, high cover only round an edge)
//                     and walks along it to find the edges either side.
//   R3D_Cover         a small state machine on top of the character
//                     controller (kcc3d): snap to cover, slide along it
//                     clamped to its edges, peek (step out at an edge, or
//                     rise over low cover), blind fire, vault low cover, and
//                     leave.
//
// Pure CPU and deterministic; the camera rig only writes an R3D_Camera.
// Guide: docs/SHOOTER.md.
// ============================================================================

R3D_Shoulder_Rig :: struct {
    yaw, pitch:  f32, // R3D_Camera convention (yaw 0 looks down -Z)
    sensitivity: f32, // radians per mouse pixel
    pitch_min, pitch_max: f32,
    pivot_height: f32, // above the feet
    distance:    f32, // behind the pivot
    shoulder:    f32, // to the side of the pivot
    aim_distance, aim_shoulder, aim_fov: f32, // while aiming (fov radians)
    fov_y:       f32,
    radius:      f32, // the camera's collision sphere
    side:        f32, // +1 right shoulder, -1 left (target)
    side_now:    f32, // eased
    aim:         f32, // 0..1 eased aim blend
    pull:        f32, // last collision distance (eased back out)
}

r3d_shoulder_rig_default :: proc() -> R3D_Shoulder_Rig {
    return {
        sensitivity = 0.0025, pitch_min = math.to_radians(f32(-60)), pitch_max = math.to_radians(f32(55)),
        pivot_height = 1.55, distance = 2.6, shoulder = 0.55, aim_distance = 1.3, aim_shoulder = 0.6,
        aim_fov = math.to_radians(f32(45)), fov_y = math.to_radians(f32(65)), radius = 0.22, side = 1, side_now = 1, pull = -1,
    }
}

r3d_shoulder_rig_look :: proc(r: ^R3D_Shoulder_Rig, dx, dy: f32) {
    r.yaw = math.mod(r.yaw + dx * r.sensitivity + 3 * math.PI, 2 * math.PI) - math.PI
    r.pitch = clamp(r.pitch - dy * r.sensitivity, r.pitch_min, r.pitch_max)
}

r3d_shoulder_rig_swap :: proc(r: ^R3D_Shoulder_Rig) { r.side = -r.side }

// The view direction (unit, from yaw and pitch).
r3d_shoulder_rig_forward :: proc(r: ^R3D_Shoulder_Rig) -> [3]f32 {
    c := math.cos(r.pitch)
    return {math.sin(r.yaw) * c, math.sin(r.pitch), -math.cos(r.yaw) * c}
}

// Ground-plane basis of the view (forward, right) for movement.
r3d_shoulder_rig_ground :: proc(r: ^R3D_Shoulder_Rig) -> (fwd, right: [3]f32) {
    return {math.sin(r.yaw), 0, -math.cos(r.yaw)}, {math.cos(r.yaw), 0, math.sin(r.yaw)}
}

// Place the camera for this frame: aiming (0..1 target) eases in, the
// shoulder eases across, and the boom from the pivot to the shoulder point
// and back is swept against w so the camera stops short of walls; it comes
// back out slowly. Returns the pivot.
r3d_shoulder_rig_apply :: proc(r: ^R3D_Shoulder_Rig, cam: ^R3D_Camera, w: ^R3D_Collision_World, mask: u32, feet: [3]f32, aiming: bool, dt: f32) -> (pivot: [3]f32) {
    r.aim = clamp(r.aim + (aiming ? dt : -dt) * 6, 0, 1)
    r.side_now += (r.side - r.side_now) * min(dt * 10, 1)
    a := r3d_ease(.Smoothstep, r.aim)
    dist := math.lerp(r.distance, r.aim_distance, a)
    sh := math.lerp(r.shoulder, r.aim_shoulder, a) * r.side_now
    pivot = feet + {0, r.pivot_height, 0}
    fwd := r3d_shoulder_rig_forward(r)
    _, right := r3d_shoulder_rig_ground(r)
    // the shoulder point first (a wall beside the character pulls it in), then back
    side := right * sh
    reach := linalg.length(side)
    if w != nil && reach > 1e-4 {
        h := r3d_sweep_sphere(w, pivot, r.radius, side, mask)
        if h.hit { side *= max(h.t - 0.02, 0) }
    }
    shoulder := pivot + side
    back := -fwd * dist
    want := dist
    if w != nil {
        h := r3d_sweep_sphere(w, shoulder, r.radius, back, mask)
        if h.hit { want = max(h.t * dist - 0.05, 0.1) }
    }
    // pull in at once, ease back out
    if r.pull < 0 || want < r.pull { r.pull = want } else { r.pull += (want - r.pull) * min(dt * 4, 1) }
    cam.position = shoulder - fwd * r.pull
    cam.yaw = r.yaw
    cam.pitch = r.pitch
    cam.fov_y = math.lerp(r.fov_y, r.aim_fov, a)
    if cam.near_z <= 0 { cam.near_z = 0.05 }
    if cam.far_z <= 0 { cam.far_z = 500 }
    return
}

// The point the crosshair is on: a ray from the camera along the view,
// against the world and the targets (so a shot from the character's muzzle
// can aim at what the camera sees).
r3d_shoulder_aim_point :: proc(cam: ^R3D_Camera, w: ^R3D_Collision_World, mask: u32, range: f32 = 200) -> [3]f32 {
    _, _, fwd := r3d_camera_basis(cam)
    t := range
    if w != nil {
        if tt, _, hit := r3d_raycast(w, cam.position, fwd, range, mask); hit { t = tt }
    }
    return cam.position + fwd * t
}

// ---------------------------------------------------------------------------
// Cover
// ---------------------------------------------------------------------------

R3D_COVER_LOW :: f32(1.25)   // below this the cover is low (crouch behind it, fire over it)
R3D_COVER_VAULT :: f32(1.1)  // at most this high can be vaulted
R3D_COVER_MIN :: f32(0.7)    // lower than this is no cover

R3D_Cover_Spot :: struct {
    point:   [3]f32, // on the wall at waist height
    normal:  [3]f32, // horizontal, out of the wall toward the character
    height:  f32,    // of the wall's top above the feet
    low:     bool,
    vault:   bool,   // low enough to vault (and room on the far side)
    left, right: f32, // distance along the wall to its edges (x of the normal's right hand)
    thickness: f32,  // how deep the wall is (for the vault)
}

@(private = "file")
cover_ray :: proc(w: ^R3D_Collision_World, o, d: [3]f32, reach: f32, mask: u32) -> (t: f32, n: [3]f32, hit: bool) {
    return r3d_raycast(w, o, d, reach, mask)
}

// Probe for cover from `feet` toward dir (horizontal) within reach. A wall
// counts when a ray at 0.5 m hits a face that is close to vertical. The
// height is the lowest probe (0.1 m steps up to 2.4 m) that clears the wall;
// the edges come from probes along the wall every 0.1 m up to max_edge.
r3d_cover_probe :: proc(w: ^R3D_Collision_World, mask: u32, feet, dir: [3]f32, reach: f32 = 1.2, max_edge: f32 = 6) -> (s: R3D_Cover_Spot, ok: bool) {
    d := linalg.normalize([3]f32{dir.x, 0, dir.z})
    if linalg.length2(d) < 0.5 { return }
    o := feet + {0, 0.5, 0}
    t, n, hit := cover_ray(w, o, d, reach, mask)
    if !hit || abs(n.y) > 0.3 { return }
    nh := linalg.normalize([3]f32{n.x, 0, n.z})
    s.normal = nh
    s.point = o + d * t
    // height: step up until the probe along -normal passes over the wall
    into := -nh
    from := s.point + nh * 0.3 // start just in front of the wall
    s.height = 2.5
    for k in 1 ..= 24 {
        y := feet.y + f32(k) * 0.1
        p := [3]f32{from.x, y, from.z}
        if _, _, h := cover_ray(w, p, into, 0.6, mask); !h { s.height = f32(k) * 0.1; break }
    }
    if s.height < R3D_COVER_MIN { return }
    s.low = s.height < R3D_COVER_LOW
    // edges: walk along the wall at waist height
    right := linalg.cross(into, [3]f32{0, 1, 0}) // the character's right while facing the wall
    edge :: proc(w: ^R3D_Collision_World, mask: u32, from, along, into: [3]f32, max_edge: f32) -> f32 {
        for k in 1 ..= int(max_edge * 10) {
            p := from + along * (f32(k) * 0.1)
            if _, _, h := r3d_raycast(w, p, into, 0.6, mask); !h { return f32(k - 1) * 0.1 }
        }
        return max_edge
    }
    s.right = edge(w, mask, from, right, into, max_edge)
    s.left = edge(w, mask, from, -right, into, max_edge)
    // thickness and room on the far side (for a vault)
    if s.low && s.height <= R3D_COVER_VAULT {
        over := [3]f32{s.point.x, feet.y + s.height + 0.15, s.point.z}
        // from beyond the wall back toward us: where its far face is
        far := over + into * 1.5 - [3]f32{0, s.height - 0.35, 0}
        if tt, _, h := cover_ray(w, far, nh, 1.6, mask); h {
            s.thickness = max(1.5 - tt, 0)
            land := s.point + into * (s.thickness + 0.6)
            land.y = feet.y + 0.9
            s.vault = !r3d_sphere_overlaps(w, land, 0.35, mask) && s.thickness < 1
        }
    }
    ok = true
    return
}

R3D_Cover_Phase :: enum u8 { None, In, Peek, Vault }

R3D_Cover :: struct {
    phase:   R3D_Cover_Phase,
    spot:    R3D_Cover_Spot,
    along:   f32,    // offset along the wall from the spot (+ right)
    peek:    f32,    // 0..1 eased (out from an edge or up over low cover)
    peek_side: f32,  // -1 left edge, +1 right edge, 0 over the top
    blind:   bool,   // firing blind this step
    vault_t: f32,    // 0..1 through a vault
    vault_from, vault_to: [3]f32,
    stand_off: f32,  // distance of the capsule's centre from the wall
}

R3D_Cover_Input :: struct {
    take:    bool,   // pressed: take or leave cover
    move:    [2]f32, // x along the wall (+ right), y toward (+) or away (-)
    aim:     bool,   // held: peek and aim
    fire:    bool,   // held: blind fire when not aiming
    vault:   bool,   // pressed: vault low cover
    facing:  [3]f32, // where the character looks (the probe direction to take cover)
}

R3D_Cover_Event :: enum u8 { Entered, Left, Vaulted, Peeked, Blind_Fire }

// One step of cover on top of the character controller. Out of cover it
// only looks for cover when `take` is pressed; in cover it moves the
// controller itself (along the wall, clamped to the edges) and returns
// moved = true, so the game skips its own movement that step.
r3d_cover_update :: proc(c: ^R3D_Cover, k: ^R3D_Kcc, w: ^R3D_Collision_World, mask: u32, in_: R3D_Cover_Input, dt: f32) -> (moved: bool, ev: bit_set[R3D_Cover_Event]) {
    switch c.phase {
    case .None:
        if !in_.take { return }
        s, ok := r3d_cover_probe(w, mask, k.pos, in_.facing)
        if !ok { return }
        c^ = {phase = .In, spot = s, stand_off = k.radius + 0.05}
        ev += {.Entered}
        fallthrough
    case .In, .Peek:
        s := &c.spot
        into := -s.normal
        right := linalg.cross(into, [3]f32{0, 1, 0})
        if in_.take && .Entered not_in ev {
            c.phase = .None
            ev += {.Left}
            return
        }
        if in_.move.y < -0.6 { c.phase = .None; ev += {.Left}; return } // pull away
        if in_.vault && s.vault {
            c.phase = .Vault
            c.vault_t = 0
            c.vault_from = k.pos
            c.vault_to = k.pos + into * (s.thickness + 2 * c.stand_off + 0.3)
            ev += {.Vaulted}
            return true, ev
        }
        // slide along the wall, kept between the edges
        speed := k.walk_speed * 0.8
        c.along = clamp(c.along + in_.move.x * speed * dt, -s.left, s.right)
        // peek: aiming at an edge steps out past it; low cover rises over the top
        at_edge: f32 = 0
        if c.along >= s.right - 0.05 { at_edge = 1 } else if c.along <= -s.left + 0.05 { at_edge = -1 }
        want_peek := in_.aim && (s.low || at_edge != 0)
        if want_peek && c.peek == 0 { ev += {.Peeked} }
        c.peek_side = s.low ? 0 : at_edge
        c.peek = clamp(c.peek + (want_peek ? dt : -dt) * 6, 0, 1)
        c.phase = c.peek > 0 ? .Peek : .In
        c.blind = in_.fire && !in_.aim
        if c.blind { ev += {.Blind_Fire} }
        // the controller's target: against the wall, along it, out at a peek
        base := s.point + s.normal * c.stand_off + right * c.along
        out := right * (c.peek_side * 0.6 * c.peek)
        goal := [3]f32{base.x + out.x, k.pos.y, base.z + out.z}
        wish := (goal - k.pos) / max(dt, 1e-4)
        wish.y = 0
        if l := linalg.length(wish); l > k.run_speed { wish *= k.run_speed / l }
        r3d_kcc_step(k, w, wish, dt)
        return true, ev
    case .Vault:
        // a scripted hop over: up and across in 0.45 s, the controller placed on landing
        c.vault_t += dt / 0.45
        t := min(c.vault_t, 1)
        p := linalg.lerp(c.vault_from, c.vault_to, t)
        p.y += math.sin(t * math.PI) * (c.spot.height + 0.15)
        k.pos = p
        k.vel = {}
        if c.vault_t >= 1 {
            r3d_kcc_place(k, w, c.vault_to + {0, 0.1, 0})
            c.phase = .None
            ev += {.Left}
        }
        return true, ev
    }
    return
}

// Where the character's eye and aim come from in cover: crouched behind low
// cover unless peeking, and the peek height over it.
r3d_cover_eye_height :: proc(c: ^R3D_Cover, standing: f32) -> f32 {
    if c.phase == .None || c.phase == .Vault || !c.spot.low { return standing }
    crouch := c.spot.height - 0.2
    over := c.spot.height + 0.25
    return math.lerp(crouch, max(over, crouch), r3d_ease(.Smoothstep, c.peek))
}
