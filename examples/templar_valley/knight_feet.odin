package templar_valley

// On-foot foot-slide meter for the showcase (KNIGHT line): a foot counts as
// planted while its ankle is within KF_PLANT_H of the ground under it on two
// frames in a row; its horizontal travel over such a pair is its slide.

import "core:fmt"
import "core:math/linalg"
import ve "../../src/core"

KF_PLANT_H :: f32(0.12) // ankle height above the ground when the sole is down (rest 0.10)
KF_DEBUG :: #config(KF_DEBUG, false)
KF_SLIP_M :: f32(0.004) // per 60 Hz frame (0.24 m/s)

Knight_Feet :: struct {
    prev:     [2][3]f32,
    prev_h:   [2]f32,
    planted:  [2]bool,
    frames, planted_frames, slipping: int,
    max_slide, max_sink, sum_slide: f32,
}

kf_update :: proc(g: ^Game) {
    m := &g.mmo
    k := &g.kfeet
    if !m.ready || g.mounted || rider_down(g) || !g.of.run.kcc.on_floor {
        k.planted = {}
        return
    }
    k.frames += 1
    rm := rider_matrix(g)
    for i in 0 ..< 2 {
        p := ve.r3d_mat4_transform_point(rm * g.king_pose.global[m.foot[i]], {0, 0, 0})
        ground := ve.r3d_hf_height(&g.hf, p.x, p.z)
        h := p.y - ground
        down := h < KF_PLANT_H && abs(h - k.prev_h[i]) < 0.004
        when KF_DEBUG { fmt.printfln("KFDBG %d %d %.4f %.4f %.4f", k.frames, i, h, p.x, p.z) }
        if down && k.planted[i] {
            slide := linalg.length([2]f32{p.x - k.prev[i].x, p.z - k.prev[i].z})
            k.planted_frames += 1
            k.sum_slide += slide
            k.max_slide = max(k.max_slide, slide)
            if slide > KF_SLIP_M { k.slipping += 1 }
        }
        if down { k.max_sink = max(k.max_sink, 0.06 - h) } // ankle under 6 cm: the sole is in the ground
        k.planted[i] = down
        k.prev[i] = p
        k.prev_h[i] = h
    }
}

kf_report :: proc(g: ^Game) {
    k := &g.kfeet
    if k.frames == 0 { return }
    mean := k.planted_frames > 0 ? k.sum_slide / f32(k.planted_frames) : 0
    fmt.printfln("KNIGHT on_foot_frames=%d planted_foot_frames=%d slipping(>%.0fmm)=%d mean_slide=%.4fm max_slide=%.4fm/frame max_sink=%.3fm",
        k.frames, k.planted_frames, KF_SLIP_M * 1000, k.slipping, mean, k.max_slide, max(k.max_sink, 0))
}
