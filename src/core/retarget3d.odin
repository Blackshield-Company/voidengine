package voidengine

// ============================================================================
// retarget3d: copy an animation clip from one skeleton onto another with
// different bone names, proportions and rest pose (roadmap Phase 7, the
// Mixamo pipeline). Bones pair up by name (a map of source -> target names,
// or normalised name equality). At every key of the source each paired bone's
// turn from its rest pose is taken in model space and given to its partner, so
// the two hierarchies may differ (the Quaternius King's legs hang from Body and
// his feet from Root). When the two rest in different poses (a T-pose source, a
// target with lowered arms), `aim` first turns the target's limbs to the
// source's rest directions. The root bone (the first paired bone whose parent
// is unpaired) also moves as the source's does, scaled by the ratio of the two
// rest heights, and a bone that hangs loose on the target only is carried by
// the limb it belongs to on the source. Other translation and all scale are
// dropped (bone lengths stay the target's).
//
//   clip := r3d_retarget_clip(&mixamo_skel, &mixamo_clips[0], &king_skel, R3D_RETARGET_MIXAMO_QUATERNIUS[:], aim = R3D_RETARGET_MIXAMO_AIM[:])
//
// Mixamo exports name bones "mixamorig:Hips" (or "mixamorig_Hips" after some
// converters); r3d_retarget_norm drops that prefix, case and separators.
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

R3D_Retarget_Pair :: struct {
    src: string,
    dst: string,
}

// Mixamo humanoid -> Quaternius rigs (the templar_valley King and its kin).
// Toes and the fourth finger joints have no counterpart and stay at rest.
R3D_RETARGET_MIXAMO_QUATERNIUS := [?]R3D_Retarget_Pair{
    {"Hips", "Body"}, {"Hips", "Hips"}, {"Spine", "Abdomen"}, {"Spine1", "Torso"}, {"Spine2", "Chest"},
    {"Neck", "Neck"}, {"Head", "Head"},
    {"LeftShoulder", "Shoulder.L"}, {"LeftArm", "UpperArm.L"}, {"LeftForeArm", "LowerArm.L"}, {"LeftHand", "Wrist.L"},
    {"RightShoulder", "Shoulder.R"}, {"RightArm", "UpperArm.R"}, {"RightForeArm", "LowerArm.R"}, {"RightHand", "Wrist.R"},
    {"LeftHandThumb1", "Thumb1.L"}, {"LeftHandThumb2", "Thumb2.L"}, {"LeftHandThumb3", "Thumb3.L"},
    {"LeftHandIndex1", "Index1.L"}, {"LeftHandIndex2", "Index2.L"}, {"LeftHandIndex3", "Index3.L"},
    {"LeftHandMiddle1", "Middle1.L"}, {"LeftHandMiddle2", "Middle2.L"}, {"LeftHandMiddle3", "Middle3.L"},
    {"LeftHandRing1", "Ring1.L"}, {"LeftHandRing2", "Ring2.L"}, {"LeftHandRing3", "Ring3.L"},
    {"LeftHandPinky1", "Pinky1.L"}, {"LeftHandPinky2", "Pinky2.L"}, {"LeftHandPinky3", "Pinky3.L"},
    {"RightHandThumb1", "Thumb1.R"}, {"RightHandThumb2", "Thumb2.R"}, {"RightHandThumb3", "Thumb3.R"},
    {"RightHandIndex1", "Index1.R"}, {"RightHandIndex2", "Index2.R"}, {"RightHandIndex3", "Index3.R"},
    {"RightHandMiddle1", "Middle1.R"}, {"RightHandMiddle2", "Middle2.R"}, {"RightHandMiddle3", "Middle3.R"},
    {"RightHandRing1", "Ring1.R"}, {"RightHandRing2", "Ring2.R"}, {"RightHandRing3", "Ring3.R"},
    {"RightHandPinky1", "Pinky1.R"}, {"RightHandPinky2", "Pinky2.R"}, {"RightHandPinky3", "Pinky3.R"},
    {"LeftUpLeg", "UpperLeg.L"}, {"LeftLeg", "LowerLeg.L"}, {"LeftFoot", "Foot.L"},
    {"RightUpLeg", "UpperLeg.R"}, {"RightLeg", "LowerLeg.R"}, {"RightFoot", "Foot.R"},
}

// Mixamo humanoid -> the "game_engine" rig of MPFB (the MakeHuman add-on for
// Blender): 53 bones, of which only its Root has no counterpart.
R3D_RETARGET_MIXAMO_MAKEHUMAN := [?]R3D_Retarget_Pair{
    {"Hips", "pelvis"}, {"Spine", "spine_01"}, {"Spine1", "spine_02"}, {"Spine2", "spine_03"},
    {"Neck", "neck_01"}, {"Head", "head"},
    {"LeftShoulder", "clavicle_l"}, {"LeftArm", "upperarm_l"}, {"LeftForeArm", "lowerarm_l"}, {"LeftHand", "hand_l"},
    {"RightShoulder", "clavicle_r"}, {"RightArm", "upperarm_r"}, {"RightForeArm", "lowerarm_r"}, {"RightHand", "hand_r"},
    {"LeftHandThumb1", "thumb_01_l"}, {"LeftHandThumb2", "thumb_02_l"}, {"LeftHandThumb3", "thumb_03_l"},
    {"LeftHandIndex1", "index_01_l"}, {"LeftHandIndex2", "index_02_l"}, {"LeftHandIndex3", "index_03_l"},
    {"LeftHandMiddle1", "middle_01_l"}, {"LeftHandMiddle2", "middle_02_l"}, {"LeftHandMiddle3", "middle_03_l"},
    {"LeftHandRing1", "ring_01_l"}, {"LeftHandRing2", "ring_02_l"}, {"LeftHandRing3", "ring_03_l"},
    {"LeftHandPinky1", "pinky_01_l"}, {"LeftHandPinky2", "pinky_02_l"}, {"LeftHandPinky3", "pinky_03_l"},
    {"RightHandThumb1", "thumb_01_r"}, {"RightHandThumb2", "thumb_02_r"}, {"RightHandThumb3", "thumb_03_r"},
    {"RightHandIndex1", "index_01_r"}, {"RightHandIndex2", "index_02_r"}, {"RightHandIndex3", "index_03_r"},
    {"RightHandMiddle1", "middle_01_r"}, {"RightHandMiddle2", "middle_02_r"}, {"RightHandMiddle3", "middle_03_r"},
    {"RightHandRing1", "ring_01_r"}, {"RightHandRing2", "ring_02_r"}, {"RightHandRing3", "ring_03_r"},
    {"RightHandPinky1", "pinky_01_r"}, {"RightHandPinky2", "pinky_02_r"}, {"RightHandPinky3", "pinky_03_r"},
    {"LeftUpLeg", "thigh_l"}, {"LeftLeg", "calf_l"}, {"LeftFoot", "foot_l"}, {"LeftToeBase", "ball_l"},
    {"RightUpLeg", "thigh_r"}, {"RightLeg", "calf_r"}, {"RightFoot", "foot_r"}, {"RightToeBase", "ball_r"},
}

// Which way a bone points at rest: from `bone` to its child `toward` (source
// names). "" keeps the target's own rest direction whatever its parent does.
R3D_Retarget_Aim :: struct {
    bone:   string,
    toward: string,
}

// Mixamo rests in a T-pose. A target that rests with its arms lowered would
// lower them twice in every clip, so arms, fingers and legs start from the
// source's directions. Feet keep their own: both rigs stand flat at rest,
// whatever the height of the heel. Thumbs follow the hand, the spine and
// shoulders keep the target's posture.
R3D_RETARGET_MIXAMO_AIM := [?]R3D_Retarget_Aim{
    {"LeftArm", "LeftForeArm"}, {"LeftForeArm", "LeftHand"}, {"LeftHand", "LeftHandMiddle1"},
    {"LeftHandIndex1", "LeftHandIndex2"}, {"LeftHandIndex2", "LeftHandIndex3"},
    {"LeftHandMiddle1", "LeftHandMiddle2"}, {"LeftHandMiddle2", "LeftHandMiddle3"},
    {"LeftHandRing1", "LeftHandRing2"}, {"LeftHandRing2", "LeftHandRing3"},
    {"LeftHandPinky1", "LeftHandPinky2"}, {"LeftHandPinky2", "LeftHandPinky3"},
    {"LeftUpLeg", "LeftLeg"}, {"LeftLeg", "LeftFoot"}, {"LeftFoot", ""},
    {"RightArm", "RightForeArm"}, {"RightForeArm", "RightHand"}, {"RightHand", "RightHandMiddle1"},
    {"RightHandIndex1", "RightHandIndex2"}, {"RightHandIndex2", "RightHandIndex3"},
    {"RightHandMiddle1", "RightHandMiddle2"}, {"RightHandMiddle2", "RightHandMiddle3"},
    {"RightHandRing1", "RightHandRing2"}, {"RightHandRing2", "RightHandRing3"},
    {"RightHandPinky1", "RightHandPinky2"}, {"RightHandPinky2", "RightHandPinky3"},
    {"RightUpLeg", "RightLeg"}, {"RightLeg", "RightFoot"}, {"RightFoot", ""},
}

// The Mixamo table that fits this skeleton, by how many of its bones it has.
r3d_retarget_mixamo_pairs :: proc(dst: ^R3D_Skeleton) -> []R3D_Retarget_Pair {
    count :: proc(dst: ^R3D_Skeleton, pairs: []R3D_Retarget_Pair) -> (n: int) {
        for name in dst.names {
            key := r3d_retarget_norm(name)
            for p in pairs { if r3d_retarget_norm(p.dst) == key { n += 1; break } }
        }
        return
    }
    if count(dst, R3D_RETARGET_MIXAMO_MAKEHUMAN[:]) > count(dst, R3D_RETARGET_MIXAMO_QUATERNIUS[:]) { return R3D_RETARGET_MIXAMO_MAKEHUMAN[:] }
    return R3D_RETARGET_MIXAMO_QUATERNIUS[:]
}

// Lower case, without a "mixamorig" prefix (":" or "_" separated) and
// without separators: "mixamorig:LeftArm" and "left_arm" both give "leftarm".
r3d_retarget_norm :: proc(name: string, allocator := context.temp_allocator) -> string {
    s := name
    if i := strings.last_index_byte(s, ':'); i >= 0 { s = s[i + 1:] }
    lower := strings.to_lower(s, context.temp_allocator)
    if strings.has_prefix(lower, "mixamorig") { lower = lower[len("mixamorig"):] }
    b := strings.builder_make(allocator)
    for c in lower {
        if c == '_' || c == ' ' || c == '.' || c == '-' { continue }
        strings.write_rune(&b, c)
    }
    return strings.to_string(b)
}

r3d_quat_conj :: proc "contextless" (q: R3D_Quat) -> R3D_Quat { return {-q.x, -q.y, -q.z, q.w} }

// Global rest rotations and positions (parents always precede children).
r3d_skeleton_rest_globals :: proc(s: ^R3D_Skeleton, rot: [][4]f32, pos: [][3]f32) {
    for i in 0 ..< len(s.names) {
        r := s.rest[i]
        p := s.parents[i]
        if p < 0 {
            rot[i] = r.r
            pos[i] = r.t
        } else {
            rot[i] = r3d_quat_normalize(r3d_quat_mul(rot[p], r.r))
            pos[i] = pos[p] + r3d_quat_rotate(rot[p], r.t * s.rest[p].s)
        }
    }
}

// Retarget `clip` (animating `src`) onto `dst`. `pairs` maps source to target
// bone names (normalised before matching); nil pairs bones whose normalised
// names are equal. Returns a new clip on `dst` (free with
// r3d_anim_clip_destroy); bones with no pair keep the target's rest pose.
// `aim` (R3D_RETARGET_MIXAMO_AIM) lines the rest poses up first; without it
// the two must rest in the same pose for the limbs to end up where they do on
// the source. `src_ref` and `dst_ref` are the poses to measure from when a file
// rests in some other one (r3d_model_bind_pose); nil takes the rest.
r3d_retarget_clip :: proc(src: ^R3D_Skeleton, clip: ^R3D_Anim_Clip, dst: ^R3D_Skeleton, pairs: []R3D_Retarget_Pair = nil, allocator := context.allocator, aim: []R3D_Retarget_Aim = nil, src_ref: []R3D_Trs = nil, dst_ref: []R3D_Trs = nil) -> (out: R3D_Anim_Clip) {
    context.allocator = allocator
    out.name = strings.clone(clip.name)
    out.duration = clip.duration
    ns, nd := len(src.names), len(dst.names)
    if ns == 0 || nd == 0 { return }

    // source bone -> target bone
    to_dst := make([]int, ns, context.temp_allocator)
    for &v in to_dst { v = -1 }
    dst_norm := make([]string, nd, context.temp_allocator)
    for n, i in dst.names { dst_norm[i] = r3d_retarget_norm(n) }
    find_dst :: proc(dst_norm: []string, key: string) -> int {
        for n, i in dst_norm { if n == key { return i } }
        return -1
    }
    for n, i in src.names {
        key := r3d_retarget_norm(n)
        if pairs == nil {
            to_dst[i] = find_dst(dst_norm, key)
        } else {
            for p in pairs {
                if r3d_retarget_norm(p.src) != key { continue }
                to_dst[i] = find_dst(dst_norm, r3d_retarget_norm(p.dst))
                if to_dst[i] >= 0 { break } // a bone may be listed twice: the first the target has
            }
        }
    }

    // the poses both sides are measured from
    sfk, dfk := fk_make(src), fk_make(dst)
    fk_run(&sfk, src_ref != nil ? src_ref : src.rest[:])
    fk_run(&dfk, dst_ref != nil ? dst_ref : dst.rest[:])
    srot, drot := slice.clone(sfk.rot, context.temp_allocator), slice.clone(dfk.rot, context.temp_allocator)
    spos, dpos := slice.clone(sfk.pos, context.temp_allocator), slice.clone(dfk.pos, context.temp_allocator)

    // the target's global rest once its limbs point as the source's do
    arot := make([][4]f32, nd, context.temp_allocator)
    aim_at := make([]int, nd, context.temp_allocator) // source bone aimed by, -1 none, -2 keep
    aim_to := make([]int, nd, context.temp_allocator) // source bone aimed at
    for &v in aim_at { v = -1 }
    for a in aim {
        si := find_src(src, a.bone)
        if si < 0 || to_dst[si] < 0 { continue }
        if a.toward == "" { aim_at[to_dst[si]] = -2; continue }
        ti := find_src(src, a.toward)
        if ti >= 0 && to_dst[ti] >= 0 { aim_at[to_dst[si]], aim_to[to_dst[si]] = si, ti }
    }
    for i in 0 ..< nd {
        arot[i] = drot[i]
        p := dst.parents[i]
        if p < 0 || aim_at[i] == -2 { continue }
        turn := r3d_quat_mul(arot[p], r3d_quat_conj(drot[p])) // what the parent was turned by
        if s := aim_at[i]; s >= 0 {
            t := aim_to[i]
            turn = r3d_quat_mul(quat_between(r3d_quat_rotate(turn, dpos[to_dst[t]] - dpos[i]), spos[t] - spos[s]), turn)
        }
        arot[i] = r3d_quat_normalize(r3d_quat_mul(turn, drot[i]))
    }

    // root: the first paired source bone whose parent chain has no pair
    root := -1
    for i in 0 ..< ns { if to_dst[i] >= 0 && paired_above(src, to_dst, i) < 0 { root = i; break } }
    // translation scale: rest height of the root above the skeleton origin
    scale := f32(1)
    if root >= 0 {
        hs, hd := spos[root].y, dpos[to_dst[root]].y
        if abs(hs) > 1e-4 && abs(hd) > 1e-4 { scale = hd / hs }
    }

    // how each target bone gets its place: with its parent, by the source's own
    // move, carried by the limb it belongs to on the source (the King's feet
    // hang from his Root, a Mixamo foot from the shin), or copied as it is from
    // a source bone that rests at the same offset (two copies of one rig)
    Place :: enum { Parent, Move, Carry, Copy }
    from := make([]int, nd, context.temp_allocator) // the paired source bone, -1 none
    place := make([]Place, nd, context.temp_allocator)
    carrier := make([]int, nd, context.temp_allocator)
    for &v in from { v = -1 }
    for di, si in to_dst { if di >= 0 && from[di] < 0 { from[di] = si } }
    for i in 0 ..< nd {
        si := from[i]
        if si < 0 { continue }
        if si == root { place[i] = .Move; continue }
        sa := paired_above(src, to_dst, si)
        if sa < 0 { place[i] = .Move; continue } // loose on the source: checked against the target below
        if !is_above(dst, to_dst[sa], i) { place[i], carrier[i] = .Carry, to_dst[sa] }
    }
    // a bone loose on the source but part of a limb on the target keeps the limb's length
    if root >= 0 { for i in 0 ..< nd { if place[i] == .Move && from[i] != root && is_above(dst, to_dst[root], i) { place[i] = .Parent } } }

    for i in 0 ..< nd {
        si := from[i]
        if si < 0 || place[i] != .Parent || src.parents[si] < 0 || dst.parents[i] < 0 { continue }
        if to_dst[src.parents[si]] == dst.parents[i] && linalg.length(src.rest[si].t - dst.rest[i].t) < 1e-4 { place[i] = .Copy }
    }

    // one set of keys: every time a source bone that matters turns or moves
    times := make([dynamic]f32, context.temp_allocator)
    turns := make([]bool, ns, context.temp_allocator)
    moves := make([]bool, ns, context.temp_allocator)
    step := true
    for &tr in clip.tracks {
        if tr.node < 0 || tr.node >= ns || len(tr.times) == 0 { continue }
        matters := to_dst[tr.node] >= 0
        if !matters { for i in 0 ..< ns { if to_dst[i] >= 0 && is_above(src, tr.node, i) { matters = true; break } } }
        if !matters || tr.path == .Scale { continue }
        if tr.path == .Rotation { turns[tr.node] = true } else { moves[tr.node] = true }
        if tr.interp != .Step { step = false }
        append(&times, ..tr.times)
    }
    if len(times) == 0 { append(&times, 0) }
    slice.sort(times[:])
    nk := 1
    for t in times[1:] { if t - times[nk - 1] > 1e-5 { times[nk] = t; nk += 1 } }
    resize(&times, nk)

    local := make([]R3D_Trs, ns, context.temp_allocator)
    rots := make([]R3D_Quat, nk * nd, context.temp_allocator)
    locs := make([][3]f32, nk * nd, context.temp_allocator)
    turn := make([]R3D_Quat, nd, context.temp_allocator) // from arot, in world space
    for t, k in times {
        r3d_anim_clip_sample(src, clip, t, false, local)
        fk_run(&sfk, local)
        for i in 0 ..< nd {
            p := dst.parents[i]
            si := from[i]
            up, up_pos, up_scale := R3D_Quat{0, 0, 0, 1}, [3]f32{}, [3]f32{1, 1, 1}
            if p >= 0 { up, up_pos, up_scale = dfk.rot[p], dfk.pos[p], dfk.scale[p] }
            if si >= 0 { turn[i] = r3d_quat_mul(sfk.rot[si], r3d_quat_conj(srot[si])) } else { turn[i] = p >= 0 ? turn[p] : R3D_Quat{0, 0, 0, 1} }
            dfk.rot[i] = r3d_quat_normalize(r3d_quat_mul(turn[i], arot[i]))
            rots[k * nd + i] = r3d_quat_normalize(r3d_quat_mul(r3d_quat_conj(up), dfk.rot[i]))
            at := (dst_ref != nil ? dst_ref : dst.rest[:])[i].t
            if place[i] == .Move { at = r3d_quat_rotate(r3d_quat_conj(up), dpos[i] + (sfk.pos[si] - spos[si]) * scale - up_pos) / up_scale }
            if place[i] == .Copy { at = local[si].t }
            locs[k * nd + i] = at
            dfk.pos[i] = up_pos + r3d_quat_rotate(up, at * up_scale)
        }
        for i in 0 ..< nd { // carriers may come later in the list than what they carry
            if place[i] != .Carry { continue }
            c := carrier[i]
            rested := r3d_quat_mul(arot[c], r3d_quat_conj(drot[c]))
            dfk.pos[i] = dfk.pos[c] + r3d_quat_rotate(turn[c], r3d_quat_rotate(rested, dpos[i] - dpos[c]))
            if p := dst.parents[i]; p >= 0 { locs[k * nd + i] = r3d_quat_rotate(r3d_quat_conj(dfk.rot[p]), dfk.pos[i] - dfk.pos[p]) / dfk.scale[p] } else { locs[k * nd + i] = dfk.pos[i] }
        }
    }

    // tracks for what the source keys, and for what no longer sits as the target rests
    interp: R3D_Anim_Interp = step ? .Step : .Linear
    for i in 0 ..< nd {
        still, moved := true, false
        for k in 0 ..< nk {
            q := &rots[k * nd + i]
            if k > 0 && r3d_quat_dot(q^, rots[(k - 1) * nd + i]) < 0 { q^ = -q^ } // keep keys on one hemisphere
            if abs(r3d_quat_dot(q^, rots[i])) < 1 - 1e-7 { still = false }
        }
        if abs(r3d_quat_dot(rots[i], r3d_quat_normalize(dst.rest[i].r))) < 1 - 1e-6 { moved = true }
        if !still || moved || (from[i] >= 0 && turns[from[i]]) {
            tr := track_make(i, .Rotation, interp, times[:still ? 1 : nk], 4)
            for k in 0 ..< len(tr.times) { v := rots[k * nd + i]; copy(tr.values[k * 4:], v[:]) }
            append(&out.tracks, tr)
        }
        if place[i] == .Parent { continue }
        still, moved = true, linalg.length(locs[i] - dst.rest[i].t) > 1e-5
        for k in 1 ..< nk { if linalg.length(locs[k * nd + i] - locs[i]) > 1e-6 { still = false; break } }
        if !still || moved || moves[from[i]] {
            tr := track_make(i, .Translation, interp, times[:still ? 1 : nk], 3)
            for k in 0 ..< len(tr.times) { v := locs[k * nd + i]; copy(tr.values[k * 3:], v[:]) }
            append(&out.tracks, tr)
        }
    }
    return
}

// Rotation, position and scale of every bone in model space.
@(private="file")
Fk :: struct {
    s:     ^R3D_Skeleton,
    rot:   []R3D_Quat,
    pos:   [][3]f32,
    scale: [][3]f32,
}

@(private="file")
fk_make :: proc(s: ^R3D_Skeleton) -> Fk {
    n := len(s.names)
    return {s, make([]R3D_Quat, n, context.temp_allocator), make([][3]f32, n, context.temp_allocator), make([][3]f32, n, context.temp_allocator)}
}

@(private="file")
fk_run :: proc(f: ^Fk, local: []R3D_Trs) {
    for l, i in local {
        p := f.s.parents[i]
        f.rot[i], f.pos[i], f.scale[i] = r3d_quat_normalize(l.r), l.t, l.s
        if p < 0 { continue }
        f.rot[i] = r3d_quat_normalize(r3d_quat_mul(f.rot[p], f.rot[i]))
        f.pos[i] = f.pos[p] + r3d_quat_rotate(f.rot[p], l.t * f.scale[p])
        f.scale[i] = f.scale[p] * l.s
    }
}

@(private="file")
is_above :: proc(s: ^R3D_Skeleton, above, bone: int) -> bool {
    for p := s.parents[bone]; p >= 0; p = s.parents[p] { if p == above { return true } }
    return false
}

// The nearest paired bone up the chain, -1 none.
@(private="file")
paired_above :: proc(s: ^R3D_Skeleton, to_dst: []int, bone: int) -> int {
    for p := s.parents[bone]; p >= 0; p = s.parents[p] { if to_dst[p] >= 0 { return p } }
    return -1
}

@(private="file")
track_make :: proc(node: int, path: R3D_Anim_Path, interp: R3D_Anim_Interp, times: []f32, comps: int) -> R3D_Anim_Track {
    return {node = node, path = path, interp = interp, times = slice.clone(times), values = make([]f32, len(times) * comps)}
}

@(private="file")
find_src :: proc(s: ^R3D_Skeleton, name: string) -> int {
    key := r3d_retarget_norm(name)
    for n, i in s.names { if r3d_retarget_norm(n) == key { return i } }
    return -1
}

// The shortest turn that takes direction a to direction b.
@(private="file")
quat_between :: proc(a, b: [3]f32) -> R3D_Quat {
    la, lb := linalg.length(a), linalg.length(b)
    if la < 1e-6 || lb < 1e-6 { return {0, 0, 0, 1} }
    u, v := a / la, b / lb
    d := linalg.dot(u, v)
    if d < -0.9999 { // opposite: half a turn about anything square to it
        axis := linalg.cross(u, abs(u.x) < 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0})
        return r3d_quat_axis_angle(linalg.normalize(axis), math.PI)
    }
    c := linalg.cross(u, v)
    return r3d_quat_normalize({c.x, c.y, c.z, 1 + d})
}

// The pose a model was skinned in, as local transforms for its skeleton (caller
// frees). Some files rest in a frame of a clip instead: the King's nodes hold
// the start of Idle, though he was made in a T-pose. Nodes outside the first
// skin keep their rest. Reads the skin's space as model space.
r3d_model_bind_pose :: proc(m: ^R3D_Model, allocator := context.allocator) -> []R3D_Trs {
    s := &m.skeleton
    n := len(s.names)
    out := make([]R3D_Trs, n, allocator)
    copy(out, s.rest[:])
    if len(m.skins) == 0 { return out }
    g := make([]linalg.Matrix4f32, n, context.temp_allocator)
    joint := make([]int, n, context.temp_allocator)
    for &j in joint { j = -1 }
    for node, i in m.skins[0].joints { if node >= 0 && node < n && i < len(m.skins[0].inverse_bind) { joint[node] = i } }
    for i in 0 ..< n {
        p := s.parents[i]
        up := p >= 0 ? g[p] : linalg.MATRIX4F32_IDENTITY
        if joint[i] < 0 {
            g[i] = up * r3d_trs_matrix(s.rest[i])
            continue
        }
        g[i] = linalg.matrix4_inverse_f32(m.skins[0].inverse_bind[joint[i]])
        l := linalg.matrix4_inverse_f32(up) * g[i]
        r: linalg.Matrix3f32
        for c in 0 ..< 3 {
            out[i].s[c] = linalg.length(l[c].xyz)
            r[c] = l[c].xyz / max(out[i].s[c], 1e-9)
        }
        q := linalg.quaternion_from_matrix3_f32(r)
        out[i].t, out[i].r = l[3].xyz, r3d_quat_normalize({q.x, q.y, q.z, q.w})
    }
    return out
}
