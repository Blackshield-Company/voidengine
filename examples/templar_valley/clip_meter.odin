package templar_valley

// Clipping meter for the realistic knight and horse (showcase runs).
//
// Each frame the knight's LOD1 vertices are skinned on the CPU and tested
// against radial cross-section profiles built from the current pose: the
// horse's trunk and saddle (sliced along the horse's length), and the
// knight's own torso, thighs and shins (sliced along each segment). A
// profile slice stores, per angle around the slice's centre, the largest
// radius of the obstacle's vertices; a test vertex nearer the centre than
// that radius is inside by the difference. The meter reports, per pair, the
// worst depth, the frames with a vertex more than 1 cm in, and where.
//
// A star-shaped slice overestimates hollow sections; the obstacles chosen
// (the horse's barrel, a torso, a limb) are close to convex in section. The
// saddle's pommel and cantle (a hollow around the rider's hips) are left out
// of the horse, so contact with them is not measured; the seat, flaps, cloth
// and girth are in.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "../../src/core"

CM_SLICE :: f32(0.03)
CM_BINS :: 48
CM_MAX_SLICES :: 128
CM_MIN_PTS :: 6
CM_DEEP :: f32(0.01)
CM_DEBUG :: #config(CM_DEBUG, false)
CM_HORSE_REACH :: f32(0.9) // a frame "clips" when a vertex is this far inside (m)

Cm_Profile :: struct {
    o, axis, u, v: [3]f32,
    s0:  f32,
    n:   int,
    cnt: [CM_MAX_SLICES]int,
    lo, hi: [CM_MAX_SLICES][2]f32,
    c:   [CM_MAX_SLICES][2]f32,
    r:   [CM_MAX_SLICES][CM_BINS]f32,
}

// Obstacles
CM_HORSE :: 0
CM_TORSO :: 1
CM_THIGH_L :: 2
CM_THIGH_R :: 3
CM_SHIN_L :: 4
CM_SHIN_R :: 5
CM_NPROF :: 6
CM_FOOT_L :: 100 // parts without a profile of their own
CM_FOOT_R :: 101

// the profile of each own-body part (cm_knight_part)
CM_PART_PROF :: [7]int{CM_TORSO, CM_THIGH_L, CM_THIGH_R, CM_SHIN_L, CM_SHIN_R, CM_FOOT_L, CM_FOOT_R}

// Test vertex groups of the knight
Cm_Group :: enum { Legs, Feet, Hands, Arms, Body, Sword, Scabbard, Cloth, Shield } // Cloth: the surcoat; Shield: the heater shield

Cm_Pair :: struct {
    name:     string,
    group:    bit_set[Cm_Group],
    prof:     bit_set[0 ..< CM_NPROF],
    mounted:  int, // 0 on foot only, 1 mounted / climbing only, 2 both
    st:       [Cm_Phase]Cm_Stat,
}

// Mount / Mount_Off: climbing on from the near (left) / off (right) side; Dismount: getting
// down; Settle: the first CM_SETTLE_S seated after a mount (the seat swing, stirrups and
// skirt ease in); Seated: steady riding after that.
Cm_Phase :: enum { Foot, Mount, Mount_Off, Dismount, Settle, Seated }
CM_SETTLE_S :: f32(1.5)

Cm_Stat :: struct {
    frames, deep_frames: int,
    worst:    f32,
    worst_frame: int,
    worst_seg: string,
    sum:      f32, // sum of per-frame worst depths
}

Cm_Vert :: struct { prim, idx: int, group: Cm_Group, part: int }

Clip_Meter :: struct {
    ready, failed: bool,
    kverts: [dynamic]Cm_Vert,
    kpos:   [dynamic][3]f32, // skinned, world
    hverts: [dynamic][2]int, // prim, index
    hpos:   [dynamic][3]f32,
    hnear:  [dynamic][3]f32,
    hjoint: [2]int, // the horse's pelvis and its neck base (the profile's axis)
    kpart:  [dynamic]int, // per knight vertex: which own-body profile it belongs to (-1 none)
    prof:   [CM_NPROF]Cm_Profile,
    have:   [CM_NPROF]bool,
    pairs:  [dynamic]Cm_Pair,
    joints: struct { hips, chest, ul, ll, ft: [2]int, neck: int },
    mats:   [dynamic]linalg.Matrix4f32,
    frame:  int,
    seated_s: f32, // time seated since the last transition
}

@(private="file")
cm: Clip_Meter

cm_dominant :: proc(v: ve.R3D_Skin_Vertex) -> u16 {
    best := 0
    for k in 1 ..< 4 { if v.weights[k] > v.weights[best] { best = k } }
    return v.joints[best]
}

cm_has_any :: proc(s: string, keys: []string) -> bool {
    for k in keys { if strings.contains(s, k) { return true } }
    return false
}

// own-body part of a knight vertex by its dominant joint: 0 torso, 1/2 thigh L/R, 3/4 shin L/R, -1 other
@(private="file")
cm_knight_part :: proc(name: string) -> int {
    switch name {
    case "Hips", "Abdomen", "Torso", "Chest", "breast.L", "breast.R", "pelvis.L", "pelvis.R": return 0
    case "UpperLeg.L", "kneeplate.L": return 1
    case "UpperLeg.R", "kneeplate.R": return 2
    case "LowerLeg.L": return 3
    case "LowerLeg.R": return 4
    case "Foot.L", "heel.02.L", "Toe.L": return 5
    case "Foot.R", "heel.02.R", "Toe.R": return 6
    }
    return -1
}

// The horse's trunk and saddle vertices (LOD1 body and tack, dominant joint on the trunk): not the
// stirrup irons, buckles and bit (Metal), nor the saddle bows (Wood): the pommel and the cantle wrap
// the rider's hips, a hollow the star-shaped slices cannot hold. Shared with mount_push.odin.
cm_horse_trunk :: proc(h: ^ve.R3D_Model, out: ^[dynamic][2]int) {
    hs := &h.skeleton
    hskin := &h.skins[0]
    trunk := []string{"DEF-pelvis", "DEF-femur", "DEF-spine_01", "Back", "DEF-belly", "DEF-spine_03", "DEF-girth",
        "DEF-neck_01", "DEF-neck_02", "DEF-neck_03", "DEF-pectoral", "DEF-scapula", "DEF-humerus", "DEF-shoulder_helper", "DEF-elbow_helper"}
    for &p, pi in h.prims {
        if p.lod != 1 || p.skin != 0 { continue }
        if !strings.contains(p.name, "Body") && !strings.contains(p.name, "Tack") { continue }
        if p.material >= 0 && cm_has_any(h.materials[p.material].name, {"Metal", "Wood"}) { continue }
        for v, i in p.vertices {
            jn := hs.names[hskin.joints[cm_dominant(v)]]
            ok := false
            for t in trunk { if jn == t || (strings.has_prefix(jn, t) && len(jn) == len(t) + 2) { ok = true; break } }
            if ok { append(out, [2]int{pi, i}) }
        }
    }
}

@(private="file")
cm_init :: proc(g: ^Game) {
    cm.ready = true
    k := &g.assets[g.king].model
    h := &g.assets[g.horse].model
    ks := &k.skeleton
    if len(k.skins) == 0 || len(h.skins) == 0 { cm.failed = true; return }
    kskin := &k.skins[0]
    for &p, pi in k.prims {
        if p.lod != 1 || p.skin != 0 || p.gear { continue }
        grp := Cm_Group.Body
        switch {
        case strings.contains(p.name, "Scabbard"): grp = .Scabbard
        case strings.contains(p.name, "Surcoat"): grp = .Cloth
        case strings.contains(p.name, "HeaterShield"): grp = .Shield
        case strings.contains(p.name, "Type_Xiiia"): grp = .Sword
        case cm_has_any(p.name, {"Gauntlet", "Glove"}): grp = .Hands
        case strings.contains(p.name, "FootLeather"): grp = .Feet
        case strings.contains(p.name, "legArmor"): grp = .Legs
        case strings.contains(p.name, "ArmMetal"): grp = .Arms
        }
        for v, i in p.vertices {
            jn := ks.names[kskin.joints[cm_dominant(v)]]
            gg := grp
            part := cm_knight_part(jn)
            if gg == .Body {
                // the body's loose parts by their joint
                switch {
                case cm_has_any(jn, {"LowerArm", "Wrist", "elbowplate"}): gg = .Arms
                case cm_has_any(jn, {"palm", "Index", "Thumb", "Middle", "Ring", "Pinky"}): gg = .Hands
                case cm_has_any(jn, {"UpperLeg", "LowerLeg", "kneeplate"}): gg = .Legs
                case cm_has_any(jn, {"Foot", "heel", "Toe"}): gg = .Feet
                }
            }
            if gg == .Arms && strings.contains(jn, "UpperArm") { part = -2 } // the shoulder end of the arm: skip (continuous with the torso)
            append(&cm.kverts, Cm_Vert{prim = pi, idx = i, group = gg, part = part})
        }
    }
    resize(&cm.kpos, len(cm.kverts))
    cm_horse_trunk(h, &cm.hverts)
    hs := &h.skeleton
    resize(&cm.hpos, len(cm.hverts))
    cm.hjoint = {ve.r3d_skeleton_find(hs, "DEF-pelvis"), ve.r3d_skeleton_find(hs, "DEF-neck_01")}
    for s in 0 ..< 2 {
        sfx := s == 0 ? ".L" : ".R"
        cm.joints.ul[s] = ve.r3d_skeleton_find(ks, fmt.tprintf("UpperLeg%s", sfx))
        cm.joints.ll[s] = ve.r3d_skeleton_find(ks, fmt.tprintf("LowerLeg%s", sfx))
        cm.joints.ft[s] = ve.r3d_skeleton_find(ks, fmt.tprintf("Foot%s", sfx))
    }
    cm.joints.hips = {ve.r3d_skeleton_find(ks, "Hips"), ve.r3d_skeleton_find(ks, "Hips")}
    cm.joints.chest = {ve.r3d_skeleton_find(ks, "Chest"), ve.r3d_skeleton_find(ks, "Chest")}
    cm.joints.neck = ve.r3d_skeleton_find(ks, "Neck")
    if cm.joints.hips[0] < 0 || cm.joints.neck < 0 || cm.joints.ul[0] < 0 || cm.joints.ft[1] < 0 { cm.failed = true; return }
    P :: proc(name: string, grp: bit_set[Cm_Group], prof: bit_set[0 ..< CM_NPROF], mounted: int) {
        append(&cm.pairs, Cm_Pair{name = name, group = grp, prof = prof, mounted = mounted})
    }
    LEGS :: bit_set[0 ..< CM_NPROF]{CM_THIGH_L, CM_THIGH_R, CM_SHIN_L, CM_SHIN_R}
    P("horse/legs", {.Legs, .Feet}, {CM_HORSE}, 1)
    P("horse/body", {.Body}, {CM_HORSE}, 1)
    P("horse/hands_arms", {.Hands, .Arms}, {CM_HORSE}, 1)
    P("horse/scabbard", {.Scabbard}, {CM_HORSE}, 1)
    P("horse/sword", {.Sword}, {CM_HORSE}, 1)
    P("arms/torso", {.Arms, .Hands}, {CM_TORSO}, 2)
    P("hands/legs", {.Hands}, LEGS, 2)
    P("sword/torso", {.Sword}, {CM_TORSO}, 2)
    P("sword/legs", {.Sword}, LEGS, 2)
    P("scabbard/legs", {.Scabbard}, LEGS, 2)
    P("leg/leg", {.Legs, .Feet}, LEGS, 0)
    P("horse/surcoat", {.Cloth}, {CM_HORSE}, 1)
    P("horse/shield", {.Shield}, {CM_HORSE}, 1)
    P("shield/torso", {.Shield}, {CM_TORSO}, 2)
    P("shield/legs", {.Shield}, LEGS, 2)
}

// croup (pelvis joint) to withers (neck base), world; the horse's +z if either is missing
@(private="file")
cm_horse_axis :: proc(g: ^Game, hm: linalg.Matrix4f32) -> [3]f32 {
    if cm.hjoint[0] < 0 || cm.hjoint[1] < 0 { return ve.r3d_mat4_transform_point(hm, {0, 0, 1}) - ve.r3d_mat4_transform_point(hm, {0, 0, 0}) }
    a := ve.r3d_mat4_transform_point(hm * g.horse_pose.global[cm.hjoint[0]], {0, 0, 0})
    b := ve.r3d_mat4_transform_point(hm * g.horse_pose.global[cm.hjoint[1]], {0, 0, 0})
    return b - a
}

@(private="file")
cm_skin_mats :: proc(model: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose) {
    sk := &model.skins[0]
    resize(&cm.mats, len(sk.joints))
    ve.r3d_skin_matrices(sk, pose.global[:], cm.mats[:])
}

cm_build :: proc(p: ^Cm_Profile, pts: [][3]f32, o, axis: [3]f32) -> bool {
    if len(pts) < CM_MIN_PTS * 4 { return false }
    p.o = o
    p.axis = linalg.normalize(axis)
    ref := abs(p.axis.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}
    p.u = linalg.normalize(linalg.cross(ref, p.axis))
    p.v = linalg.cross(p.axis, p.u)
    smin, smax := f32(1e9), f32(-1e9)
    for q in pts { s := linalg.dot(q - o, p.axis); smin = min(smin, s); smax = max(smax, s) }
    p.s0 = smin
    p.n = min(int((smax - smin) / CM_SLICE) + 1, CM_MAX_SLICES)
    for i in 0 ..< p.n { p.cnt[i] = 0; p.lo[i] = {1e9, 1e9}; p.hi[i] = {-1e9, -1e9}; p.r[i] = {} }
    for q in pts {
        d := q - o
        i := int((linalg.dot(d, p.axis) - p.s0) / CM_SLICE)
        if i < 0 || i >= p.n { continue }
        a := [2]f32{linalg.dot(d, p.u), linalg.dot(d, p.v)}
        p.cnt[i] += 1
        p.lo[i] = linalg.min(p.lo[i], a); p.hi[i] = linalg.max(p.hi[i], a)
    }
    for i in 0 ..< p.n { p.c[i] = 0.5 * (p.lo[i] + p.hi[i]) }
    for q in pts {
        d := q - o
        i := int((linalg.dot(d, p.axis) - p.s0) / CM_SLICE)
        if i < 0 || i >= p.n { continue }
        a := [2]f32{linalg.dot(d, p.u), linalg.dot(d, p.v)} - p.c[i]
        b := cm_bin(a)
        p.r[i][b] = max(p.r[i][b], linalg.length(a))
    }
    // empty bins: the smaller of the nearest filled bins either way (never grows the section)
    for i in 0 ..< p.n {
        if p.cnt[i] < CM_MIN_PTS { p.cnt[i] = 0; continue }
        src := p.r[i]
        for b in 0 ..< CM_BINS {
            if src[b] > 0 { continue }
            l, r := f32(0), f32(0)
            for k in 1 ..< CM_BINS / 2 { if x := src[(b - k + CM_BINS) % CM_BINS]; x > 0 { l = x; break } }
            for k in 1 ..< CM_BINS / 2 { if x := src[(b + k) % CM_BINS]; x > 0 { r = x; break } }
            p.r[i][b] = min(l, r)
        }
    }
    return true
}

cm_bin :: proc(a: [2]f32) -> int {
    t := math.atan2(a.y, a.x) / (2 * math.PI) + 0.5 // 0..1
    return clamp(int(t * CM_BINS), 0, CM_BINS - 1)
}

// how far inside the profile q is (m; <= 0 outside)
cm_depth :: proc(p: ^Cm_Profile, q: [3]f32) -> f32 {
    d := q - p.o
    i := int((linalg.dot(d, p.axis) - p.s0) / CM_SLICE)
    if i < 0 || i >= p.n || p.cnt[i] == 0 { return 0 }
    a := [2]f32{linalg.dot(d, p.u), linalg.dot(d, p.v)} - p.c[i]
    r := linalg.length(a)
    // the radius between the two nearest bin centres
    t := (math.atan2(a.y, a.x) / (2 * math.PI) + 0.5) * CM_BINS - 0.5
    b0 := int(math.floor(t))
    f := t - f32(b0)
    R := p.r[i][(b0 + CM_BINS) % CM_BINS] * (1 - f) + p.r[i][(b0 + 1) % CM_BINS] * f
    return R - r
}

// depth (m, <= 0 outside) and the outward direction across the slice at q
cm_depth_dir :: proc(p: ^Cm_Profile, q: [3]f32) -> (depth: f32, out: [3]f32) {
    d := q - p.o
    i := int((linalg.dot(d, p.axis) - p.s0) / CM_SLICE)
    if i < 0 || i >= p.n || p.cnt[i] == 0 { return 0, {} }
    a := [2]f32{linalg.dot(d, p.u), linalg.dot(d, p.v)} - p.c[i]
    l := max(linalg.length(a), 1e-5)
    return cm_depth(p, q), (p.u * a.x + p.v * a.y) / l
}

@(private="file")
cm_joint_pos :: proc(g: ^Game, j: int) -> [3]f32 {
    return ve.r3d_mat4_transform_point(rider_matrix(g) * g.king_pose.global[j], {0, 0, 0})
}

cm_update :: proc(g: ^Game, seg: string) {
    if !g.real_chars || g.hide_rider { return }
    if !cm.ready { cm_init(g) }
    if cm.failed { return }
    if rider_down(g) { return } // the ragdoll has its own contacts
    cm.frame += 1
    {
        ride := g.of.active && g.of.run.extra.ride.enabled
        st := g.of.run.extra.ride.ride.state
        if ride && st == .Mounted && !g.mmo.use_m { cm.seated_s += 1.0 / 60 } else { cm.seated_s = 0 }
    }
    k := &g.assets[g.king].model
    h := &g.assets[g.horse].model
    rm := rider_matrix(g)
    cm_skin_mats(k, &g.king_pose)
    for v, i in cm.kverts {
        sv := k.prims[v.prim].vertices[v.idx]
        cm.kpos[i] = ve.r3d_mat4_transform_point(rm, ve.r3d_skin_point(cm.mats[:], sv.pos, sv.joints, sv.weights))
    }
    ride := g.of.active && g.of.run.extra.ride.enabled
    on_horse := g.mounted || g.mmo.use_m || (ride && g.of.run.extra.ride.ride.state != .On_Foot)
    cm.have = {}
    if on_horse {
        hm := horse_matrix(g)
        cm_skin_mats(h, &g.horse_pose)
        for v, i in cm.hverts {
            sv := h.prims[v[0]].vertices[v[1]]
            cm.hpos[i] = ve.r3d_mat4_transform_point(hm, ve.r3d_skin_point(cm.mats[:], sv.pos, sv.joints, sv.weights))
        }
        // sliced along the line from the croup to the withers through the Back joint (it
        // follows the spine's bend and pitch in turns and on slopes); only the trunk within
        // CM_HORSE_REACH of the Back joint along it (the rider's reach)
        bm := hm * g.horse_pose.global[g.horse_back_node]
        o := ve.r3d_mat4_transform_point(bm, {0, 0, 0})
        fwd := linalg.normalize(cm_horse_axis(g, hm))
        clear(&cm.hnear)
        for q in cm.hpos { if abs(linalg.dot(q - o, fwd)) < CM_HORSE_REACH { append(&cm.hnear, q) } }
        cm.have[CM_HORSE] = cm_build(&cm.prof[CM_HORSE], cm.hnear[:], o, fwd)
    }
    // the knight's own segments
    pts := make([dynamic][3]f32, context.temp_allocator)
    own := [CM_NPROF][2][3]f32{} // origin, axis end
    own[CM_TORSO] = {cm_joint_pos(g, cm.joints.hips[0]), cm_joint_pos(g, cm.joints.neck)}
    for s in 0 ..< 2 {
        own[CM_THIGH_L + s] = {cm_joint_pos(g, cm.joints.ul[s]), cm_joint_pos(g, cm.joints.ll[s])}
        own[CM_SHIN_L + s] = {cm_joint_pos(g, cm.joints.ll[s]), cm_joint_pos(g, cm.joints.ft[s])}
    }
    part_prof := CM_PART_PROF
    for pp, part in part_prof[:5] {
        clear(&pts)
        for v, i in cm.kverts { if v.part == part && (v.group == .Body || v.group == .Legs) { append(&pts, cm.kpos[i]) } }
        cm.have[pp] = cm_build(&cm.prof[pp], pts[:], own[pp][0], own[pp][1] - own[pp][0])
    }
    for &pr in cm.pairs {
        if pr.mounted == 1 && !on_horse { continue }
        if pr.mounted == 0 && on_horse { continue }
        worst := f32(0)
        wi, wp := -1, -1
        for v, i in cm.kverts {
            if v.group not_in pr.group { continue }
            for pi in 0 ..< CM_NPROF {
                if pi not_in pr.prof || !cm.have[pi] { continue }
                // a segment does not clip itself or its neighbours along the chain
                if pi != CM_HORSE {
                    if v.part == -2 { continue }
                    if v.part >= 0 && cm_adjacent(part_prof[v.part], pi) { continue }
                }
                if d := cm_depth(&cm.prof[pi], cm.kpos[i]); d > worst { worst = d; wi = i; wp = pi }
            }
        }
        ph := cm_phase(g, on_horse)
        stt := &pr.st[ph]
        stt.frames += 1
        when CM_DEBUG {
            if worst > 0.05 {
                v := cm.kverts[wi]
                pf := &cm.prof[wp]
                d := cm.kpos[wi] - pf.o
                si := int((linalg.dot(d, pf.axis) - pf.s0) / CM_SLICE)
                a := [2]f32{linalg.dot(d, pf.u), linalg.dot(d, pf.v)} - pf.c[si]
                kk := &g.assets[g.king].model
                fmt.printfln("CMDBG %d %s %s %.3f bind %v prim %s joint %s local s %.3f u %.3f v %.3f slice %d/%d n %d c %v rel %v",
                    cm.frame, seg, pr.name, worst, kk.prims[v.prim].vertices[v.idx].pos, kk.prims[v.prim].name,
                    kk.skeleton.names[kk.skins[0].joints[cm_dominant(kk.prims[v.prim].vertices[v.idx])]],
                    linalg.dot(d, pf.axis), linalg.dot(d, pf.u), linalg.dot(d, pf.v), si, pf.n, pf.cnt[si], pf.c[si], a)
            }
        }
        stt.sum += worst
        if worst > CM_DEEP { stt.deep_frames += 1 }
        if worst > stt.worst { stt.worst = worst; stt.worst_frame = cm.frame; stt.worst_seg = seg }
    }
}

@(private="file")
cm_phase :: proc(g: ^Game, on_horse: bool) -> Cm_Phase {
    if !on_horse { return .Foot }
    st := g.of.run.extra.ride.ride.state
    if g.mmo.use_m || st == .Mounting || st == .Dismounting {
        if st == .Dismounting { return .Dismount }
        return g.mmo.side < 0 ? .Mount_Off : .Mount
    }
    return cm.seated_s < CM_SETTLE_S ? .Settle : .Seated
}

// a vertex's own profile and the next segment along the chain share a joint
@(private="file")
cm_adjacent :: proc(own, other: int) -> bool {
    if own == other { return true }
    if own == CM_FOOT_L { return other == CM_SHIN_L }
    if own == CM_FOOT_R { return other == CM_SHIN_R }
    if own == CM_TORSO { return other == CM_THIGH_L || other == CM_THIGH_R }
    if other == CM_TORSO { return own == CM_THIGH_L || own == CM_THIGH_R }
    return (own == CM_THIGH_L && other == CM_SHIN_L) || (own == CM_SHIN_L && other == CM_THIGH_L) ||
        (own == CM_THIGH_R && other == CM_SHIN_R) || (own == CM_SHIN_R && other == CM_THIGH_R)
}

cm_report :: proc(g: ^Game) {
    if !cm.ready || cm.failed || cm.frame == 0 { return }
    fmt.printfln("CLIP meter: %d knight vertices (LOD1), %d horse trunk / saddle vertices", len(cm.kverts), len(cm.hverts))
    for pr in cm.pairs {
        for st, ph in pr.st {
            if st.frames == 0 { continue }
            fmt.printfln("CLIP %-17s %-9v worst %.1f cm  mean %.1f cm  frames>%.0fcm %4d/%-5d worst at frame %d (%s)",
                pr.name, ph, max(st.worst, 0) * 100, st.sum / f32(st.frames) * 100, CM_DEEP * 100, st.deep_frames, st.frames, st.worst_frame, st.worst_seg)
        }
    }
}
