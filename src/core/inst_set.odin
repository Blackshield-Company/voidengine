package voidengine

// ============================================================================
// inst_set — instancing at unit counts (genre Phase 6, docs/SCALE.md). A
// frame's things (units, buildings, creeps) are added as items: a kind (one
// model), a transform, a tint and, for animated kinds, a clip and a time.
// inst_set_build culls them against the view (the sphere test of the GPU
// cull pass, r3d_cull_instance), picks a LOD by distance, picks the pose
// palette row (pose LOD: coarser frame steps further out) and bins them into
// batches by (kind, LOD) with a counting sort, so a batch is one contiguous
// run of instance matrices and tint / pose records: one instanced draw per
// primitive of that LOD. The per-item pass runs in chunks on the job system;
// the binning is serial and keeps submission order inside a batch, so the
// result is the same with or without workers.
//
//   inst_set_init(&s)
//   k := inst_kind_from_model(&s, "unit", &model, &bake)     // once
//   inst_set_clear(&s)                                       // each frame
//   inst_set_add(&s, k, xform, tint, clip, time)
//   inst_set_build(&s, eye, &frustum, js)
//   gl3d_inst_draw(r, &pbr, &s, models, palettes)            // gl3d_inst.odin
//
// Stats (Inst_Stats): submitted, visible, culled by frustum / distance,
// batches, draw calls, triangles, per-LOD counts; inst_stats_overlay_draw
// shows them on a debug panel. The quality controller (quality_auto.odin)
// scales the LOD distances (lod_scale), the pose steps (pose_scale) and the
// LODs that cast shadows (shadow_lods) through quality_scale.odin.
// ============================================================================

import "core:fmt"
import "core:math/linalg"
import "core:time"

INST_LODS :: 4

Inst_Kind :: struct {
    name:     string,
    center:   [3]f32, // model-space bounding sphere
    radius:   f32,
    mesh_lod: [INST_LODS]u8,   // the model LOD level each instance LOD draws (GL3D_Model.lod)
    skinned:  [INST_LODS]bool, // the LOD reads the pose palette (else rigid)
    tris:     [INST_LODS]int,  // triangles per instance at each LOD
    prims:    [INST_LODS]int,  // draw calls per batch at each LOD
    bake:     ^R3D_Anim_Bake,  // nil: a static kind
}

Inst_Lod_Settings :: struct {
    dist:      [INST_LODS]f32, // LOD l is used up to dist[l] metres from the eye; beyond the last: culled
    pose_step: [INST_LODS]int, // pose frames on multiples of this (1 = every baked frame)
}

INST_LOD_DEFAULT :: Inst_Lod_Settings{dist = {30, 70, 140, 400}, pose_step = {1, 2, 4, 8}}

Inst_Item :: struct {
    xform: linalg.Matrix4f32,
    tint:  [4]f32,
    kind:  i32,
    clip:  i32,
    time:  f32,
    once:  bool, // the clip does not loop (holds its last frame)
}

// The second instance stream (locations 11-12): tint, x = palette row.
Inst_Ext :: struct {
    tint: [4]f32,
    anim: [4]f32,
}

Inst_Batch :: struct {
    kind, lod:   int,
    first, count: int, // into Inst_Set.mats / ext
}

Inst_Stats :: struct {
    submitted:       int,
    visible:         int,
    culled_frustum:  int,
    culled_distance: int,
    batches:         int,
    draw_calls:      int, // instanced draws of the colour pass (one per primitive per batch)
    triangles:       int,
    by_lod:          [INST_LODS]int,
    build_ms:        f32, // CPU time of the last inst_set_build
    gpu_ms:          f32, // set by the caller when it has a timer (0 = unknown)
    frame_ms:        f32, // set by the caller (0 = unknown)
}

Inst_Set :: struct {
    kinds:      [dynamic]Inst_Kind,
    items:      [dynamic]Inst_Item,
    lod:        Inst_Lod_Settings,
    lod_scale:  f32, // multiplies every LOD distance (quality knob; 0 = 1)
    pose_scale: int, // multiplies every pose step (quality knob; 0 = 1)
    mats:       [dynamic]linalg.Matrix4f32,
    ext:        [dynamic]Inst_Ext,
    batches:    [dynamic]Inst_Batch,
    stats:      Inst_Stats,
    item_lod:   [dynamic]i8,  // per item: LOD, -1 frustum culled, -2 too far
    item_row:   [dynamic]i32, // per item: palette row
    shadow_lods: int, // instance LODs below this cast shadows (gl3d_inst_draw shadow pass; quality knob)
}

inst_set_init :: proc(s: ^Inst_Set, lod := INST_LOD_DEFAULT) {
    s.lod = lod
    s.lod_scale = 1
    s.pose_scale = 1
    s.shadow_lods = INST_LODS
}

inst_set_destroy :: proc(s: ^Inst_Set) {
    delete(s.kinds); delete(s.items); delete(s.mats); delete(s.ext)
    delete(s.batches); delete(s.item_lod); delete(s.item_row)
    s^ = {}
}

inst_kind_add :: proc(s: ^Inst_Set, k: Inst_Kind) -> int {
    append(&s.kinds, k)
    return len(s.kinds) - 1
}

// A kind from a model: bounds of its LOD 0 primitives; instance LODs 0..3
// draw model LODs `levels` (default: 0, 1, 1, 2 — full, reduced, reduced at a
// coarser pose rate, rigid). A model LOD with no skinned primitive is rigid.
inst_kind_from_model :: proc(s: ^Inst_Set, name: string, m: ^R3D_Model, bake: ^R3D_Anim_Bake = nil, levels := [INST_LODS]u8{0, 1, 1, 2}) -> int {
    k := Inst_Kind{name = name, bake = bake}
    mn, mx := [3]f32{1e30, 1e30, 1e30}, [3]f32{-1e30, -1e30, -1e30}
    for &p in m.prims {
        if p.lod != 0 || len(p.indices) == 0 { continue }
        mn = linalg.min(mn, p.bounds_min)
        mx = linalg.max(mx, p.bounds_max)
    }
    if mn.x > mx.x { mn, mx = {}, {} }
    k.center = (mn + mx) * 0.5
    k.radius = linalg.length(mx - mn) * 0.5
    if bake != nil { k.radius += 0.5 } // limbs swing out of the bind pose
    for l in 0 ..< INST_LODS {
        lv := levels[l]
        if r3d_model_lod_prims(m, lv) == 0 { lv = 0 } // the model has no such LOD
        k.mesh_lod[l] = lv
        k.tris[l] = r3d_model_lod_tris_exact(m, lv)
        k.prims[l] = r3d_model_lod_prims(m, lv)
        skinned := false
        for &p in m.prims { if p.lod == lv && p.skin >= 0 { skinned = true } }
        k.skinned[l] = skinned && bake != nil && bake.joints > 0
    }
    return inst_kind_add(s, k)
}

inst_set_clear :: proc(s: ^Inst_Set) { clear(&s.items) }

inst_set_add :: proc(s: ^Inst_Set, kind: int, xform: linalg.Matrix4f32, tint := [4]f32{1, 1, 1, 1}, clip := 0, t: f32 = 0, once := false) {
    append(&s.items, Inst_Item{xform, tint, i32(kind), i32(clip), t, once})
}

@(private = "file")
Inst_Build_Ctx :: struct {
    s:       ^Inst_Set,
    eye:     [3]f32,
    frustum: ^R3D_Frustum,
    dist2:   [INST_LODS]f32,
    step:    [INST_LODS]int,
}

// Cull, pick LODs and pose rows, and bin into batches (see the header).
// frustum = nil: no view culling (headless counts). js = nil: serial.
inst_set_build :: proc(s: ^Inst_Set, eye: [3]f32, frustum: ^R3D_Frustum, js: ^Job_System = nil) {
    t0 := time.tick_now()
    n := len(s.items)
    resize(&s.item_lod, n)
    resize(&s.item_row, n)
    ctx := Inst_Build_Ctx{s = s, eye = eye, frustum = frustum}
    ls := s.lod_scale > 0 ? s.lod_scale : 1
    ps := max(s.pose_scale, 1)
    for l in 0 ..< INST_LODS {
        d := s.lod.dist[l] * ls
        ctx.dist2[l] = d * d
        ctx.step[l] = max(s.lod.pose_step[l], 1) * ps
    }
    jobs_parallel_for(js, n, 2048, &ctx, proc(raw: rawptr, start, end: int) {
        c := (^Inst_Build_Ctx)(raw)
        s := c.s
        for i in start ..< end {
            it := &s.items[i]
            if it.kind < 0 || int(it.kind) >= len(s.kinds) { s.item_lod[i] = -2; continue }
            k := &s.kinds[it.kind]
            center: [3]f32
            visible := true
            if c.frustum != nil {
                center, _, visible = r3d_cull_instance(it.xform, k.center, k.radius, c.frustum)
            } else {
                w := it.xform * linalg.Vector4f32{k.center.x, k.center.y, k.center.z, 1}
                center = w.xyz
            }
            if !visible { s.item_lod[i] = -1; continue }
            d := center - c.eye
            d2 := linalg.dot(d, d)
            lod := i8(-2)
            for l in 0 ..< INST_LODS { if d2 <= c.dist2[l] { lod = i8(l); break } }
            s.item_lod[i] = lod
            s.item_row[i] = 0
            if lod >= 0 && k.skinned[lod] && k.bake != nil {
                s.item_row[i] = i32(r3d_anim_bake_row(k.bake, int(it.clip), it.time, !it.once, c.step[lod]))
            }
        }
    })
    // counting sort by (kind, lod)
    nk := len(s.kinds)
    counts := make([]int, nk * INST_LODS, context.temp_allocator)
    st := Inst_Stats{submitted = n, gpu_ms = s.stats.gpu_ms, frame_ms = s.stats.frame_ms}
    for i in 0 ..< n {
        l := s.item_lod[i]
        switch {
        case l == -1: st.culled_frustum += 1
        case l < 0:   st.culled_distance += 1
        case:         counts[int(s.items[i].kind) * INST_LODS + int(l)] += 1
        }
    }
    clear(&s.batches)
    first := make([]int, nk * INST_LODS, context.temp_allocator)
    total := 0
    for b in 0 ..< nk * INST_LODS {
        first[b] = total
        if counts[b] > 0 {
            kind, lod := b / INST_LODS, b % INST_LODS
            append(&s.batches, Inst_Batch{kind, lod, total, counts[b]})
            k := &s.kinds[kind]
            st.draw_calls += k.prims[lod]
            st.triangles += counts[b] * k.tris[lod]
            st.by_lod[lod] += counts[b]
        }
        total += counts[b]
    }
    resize(&s.mats, total)
    resize(&s.ext, total)
    for i in 0 ..< n {
        l := s.item_lod[i]
        if l < 0 { continue }
        b := int(s.items[i].kind) * INST_LODS + int(l)
        at := first[b]
        first[b] += 1
        s.mats[at] = s.items[i].xform
        s.ext[at] = {s.items[i].tint, {f32(s.item_row[i]), 0, 0, 0}}
    }
    st.visible = total
    st.batches = len(s.batches)
    st.build_ms = f32(time.duration_milliseconds(time.tick_since(t0)))
    s.stats = st
}

// One line for logs and benches.
inst_stats_line :: proc(st: Inst_Stats) -> string {
    return fmt.tprintf("instances=%d visible=%d culled_frustum=%d culled_distance=%d batches=%d draws=%d triangles=%d lod=%d/%d/%d/%d build_ms=%.3f",
        st.submitted, st.visible, st.culled_frustum, st.culled_distance, st.batches, st.draw_calls, st.triangles,
        st.by_lod[0], st.by_lod[1], st.by_lod[2], st.by_lod[3], st.build_ms)
}

// The instancing debug panel: counts, draw calls, triangles, per-LOD bars.
// Returns the panel's height.
inst_stats_overlay_draw :: proc(ui: ^Ui, st: Inst_Stats, x0, y0: f32, scale: f32 = 1, title := "Instancing") -> f32 {
    line := 17 * scale
    w := 300 * scale
    h := 10 * scale + line * 9 + 14 * scale
    ui_rect(ui, {x0, y0, w, h}, {10, 12, 16, 210})
    ink := Ui_Color{226, 228, 232, 255}
    dim := Ui_Color{150, 156, 166, 255}
    x, y := x0 + 10 * scale, y0 + 8 * scale
    ui_text_scaled(ui, x, y, title, {150, 200, 240, 255}, 1.25 * scale)
    y += line
    row :: proc(ui: ^Ui, x, y, scale: f32, k, v: string, ink, dim: Ui_Color) {
        ui_text_scaled(ui, x, y, k, dim, 1.1 * scale)
        ui_text_scaled(ui, x + 150 * scale, y, v, ink, 1.1 * scale)
    }
    row(ui, x, y, scale, "instances", fmt.tprintf("%d", st.submitted), ink, dim); y += line
    row(ui, x, y, scale, "visible after cull", fmt.tprintf("%d", st.visible), ink, dim); y += line
    row(ui, x, y, scale, "culled view / far", fmt.tprintf("%d / %d", st.culled_frustum, st.culled_distance), ink, dim); y += line
    row(ui, x, y, scale, "batches / draws", fmt.tprintf("%d / %d", st.batches, st.draw_calls), ink, dim); y += line
    row(ui, x, y, scale, "triangles", fmt.tprintf("%d", st.triangles), ink, dim); y += line
    row(ui, x, y, scale, "build cpu", fmt.tprintf("%.2f ms", st.build_ms), ink, dim); y += line
    frame := st.frame_ms > 0 ? fmt.tprintf("%.2f ms", st.frame_ms) : "-"
    if st.gpu_ms > 0 { frame = fmt.tprintf("%s  gpu %.2f", frame, st.gpu_ms) }
    row(ui, x, y, scale, "frame", frame, ink, dim); y += line + 2 * scale
    // per-LOD bar
    bw := w - 20 * scale
    cols := [INST_LODS]Ui_Color{{90, 190, 120, 255}, {120, 170, 230, 255}, {220, 180, 70, 255}, {200, 110, 90, 255}}
    if st.visible > 0 {
        bx := x
        for l in 0 ..< INST_LODS {
            ww := bw * f32(st.by_lod[l]) / f32(st.visible)
            ui_rect(ui, {bx, y, ww, 8 * scale}, cols[l])
            bx += ww
        }
    }
    y += 10 * scale
    ui_text_scaled(ui, x, y, fmt.tprintf("LOD %d / %d / %d / %d", st.by_lod[0], st.by_lod[1], st.by_lod[2], st.by_lod[3]), dim, 1.0 * scale)
    return h
}
