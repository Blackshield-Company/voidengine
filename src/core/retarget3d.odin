package voidengine

// ============================================================================
// retarget3d: copy an animation clip from one skeleton onto another with
// different bone names, proportions and rest pose (roadmap Phase 7, the
// Mixamo pipeline). Bones pair up by name (a map of source -> target names,
// or normalised name equality). Each paired rotation key becomes a change
// from the source rest pose, expressed in world space through the rest
// globals of the parent, and is reapplied to the target's rest pose, so a
// T-pose source drives an A-pose target. The root bone (the first paired
// bone whose parent is unpaired) also keeps its translation, scaled by the
// ratio of the two rest heights; other translation and all scale tracks are
// dropped (bone lengths stay the target's).
//
//   clip := r3d_retarget_clip(&mixamo_skel, &mixamo_clips[0], &king_skel, R3D_RETARGET_MIXAMO_QUATERNIUS[:])
//
// Mixamo exports name bones "mixamorig:Hips" (or "mixamorig_Hips" after some
// converters); r3d_retarget_norm drops that prefix, case and separators.
// ============================================================================

import "core:strings"

R3D_Retarget_Pair :: struct {
    src: string,
    dst: string,
}

// Mixamo humanoid -> Quaternius rigs (the templar_valley King and its kin).
// Toes and the fourth finger joints have no counterpart and stay at rest.
R3D_RETARGET_MIXAMO_QUATERNIUS := [?]R3D_Retarget_Pair{
    {"Hips", "Hips"}, {"Spine", "Abdomen"}, {"Spine1", "Torso"}, {"Spine2", "Chest"},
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
r3d_retarget_clip :: proc(src: ^R3D_Skeleton, clip: ^R3D_Anim_Clip, dst: ^R3D_Skeleton, pairs: []R3D_Retarget_Pair = nil, allocator := context.allocator) -> (out: R3D_Anim_Clip) {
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
                if r3d_retarget_norm(p.src) == key { to_dst[i] = find_dst(dst_norm, r3d_retarget_norm(p.dst)); break }
            }
        }
    }

    srot := make([][4]f32, ns, context.temp_allocator)
    spos := make([][3]f32, ns, context.temp_allocator)
    drot := make([][4]f32, nd, context.temp_allocator)
    dpos := make([][3]f32, nd, context.temp_allocator)
    r3d_skeleton_rest_globals(src, srot, spos)
    r3d_skeleton_rest_globals(dst, drot, dpos)

    // root: the first paired source bone whose parent chain has no pair
    root := -1
    for i in 0 ..< ns {
        if to_dst[i] < 0 { continue }
        paired_parent := false
        for p := src.parents[i]; p >= 0; p = src.parents[p] { if to_dst[p] >= 0 { paired_parent = true; break } }
        if !paired_parent { root = i; break }
    }
    // translation scale: rest height of the root above the skeleton origin
    scale := f32(1)
    if root >= 0 {
        hs, hd := spos[root].y, dpos[to_dst[root]].y
        if abs(hs) > 1e-4 && abs(hd) > 1e-4 { scale = hd / hs }
    }

    ident := R3D_Quat{0, 0, 0, 1}
    for &tr in clip.tracks {
        si := tr.node
        if si < 0 || si >= ns || to_dst[si] < 0 { continue }
        di := to_dst[si]
        nk := len(tr.times)
        if nk == 0 { continue }
        comps := tr.path == .Rotation ? 4 : 3
        stride := tr.interp == .Cubic ? 3 * comps : comps
        off := tr.interp == .Cubic ? comps : 0 // the value of {in, value, out}
        if nk * stride > len(tr.values) { continue }
        sp := src.parents[si] >= 0 ? srot[src.parents[si]] : ident
        dp := dst.parents[di] >= 0 ? drot[dst.parents[di]] : ident
        switch tr.path {
        case .Rotation:
            nt := R3D_Anim_Track{node = di, path = .Rotation, interp = tr.interp == .Step ? .Step : .Linear}
            nt.times = make([]f32, nk)
            nt.values = make([]f32, nk * 4)
            copy(nt.times, tr.times)
            rs_inv := r3d_quat_conj(r3d_quat_normalize(src.rest[si].r))
            prev: R3D_Quat
            for k in 0 ..< nk {
                v := tr.values[k * stride + off:]
                q := r3d_quat_normalize(R3D_Quat{v[0], v[1], v[2], v[3]})
                // change from rest in the parent frame, then in world space
                w := r3d_quat_mul(r3d_quat_mul(sp, r3d_quat_mul(q, rs_inv)), r3d_quat_conj(sp))
                // back into the target parent frame, on the target rest
                qd := r3d_quat_normalize(r3d_quat_mul(r3d_quat_mul(r3d_quat_mul(r3d_quat_conj(dp), w), dp), dst.rest[di].r))
                if k > 0 && r3d_quat_dot(qd, prev) < 0 { qd = -qd } // keep keys on one hemisphere
                prev = qd
                nt.values[k * 4 + 0], nt.values[k * 4 + 1], nt.values[k * 4 + 2], nt.values[k * 4 + 3] = qd.x, qd.y, qd.z, qd.w
            }
            append(&out.tracks, nt)
        case .Translation:
            if si != root { continue }
            nt := R3D_Anim_Track{node = di, path = .Translation, interp = tr.interp == .Step ? .Step : .Linear}
            nt.times = make([]f32, nk)
            nt.values = make([]f32, nk * 3)
            copy(nt.times, tr.times)
            // the move from rest, world space, scaled, into the target parent frame
            for k in 0 ..< nk {
                v := tr.values[k * stride + off:]
                d := ([3]f32{v[0], v[1], v[2]} - src.rest[si].t)
                wd := r3d_quat_rotate(sp, d) * scale
                t := dst.rest[di].t + r3d_quat_rotate(r3d_quat_conj(dp), wd)
                nt.values[k * 3 + 0], nt.values[k * 3 + 1], nt.values[k * 3 + 2] = t.x, t.y, t.z
            }
            append(&out.tracks, nt)
        case .Scale:
        }
    }
    return
}
