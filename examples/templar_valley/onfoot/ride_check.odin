package onfoot

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import ve "../../../src/core"

horse_first_run :: proc(rows: []Horse_Row, seg: string) -> []Horse_Row {
    start := -1
    for row, i in rows {
        if start < 0 {
            if row.seg == seg { start = i }
        } else if row.seg != seg {
            return rows[start:i]
        }
    }
    if start >= 0 { return rows[start:] }
    return nil
}

horse_settled_speed :: proc(run: []Horse_Row, skip_s: f32 = 1) -> f32 {
    if len(run) == 0 { return 0 }
    values := make([dynamic]f32, context.temp_allocator)
    for row in run {
        if row.present && row.t - run[0].t >= skip_s { append(&values, row.speed_mps) }
    }
    if len(values) == 0 { return 0 }
    slice.sort(values[:])
    n := len(values)
    return n % 2 == 1 ? values[n / 2] : (values[n / 2 - 1] + values[n / 2]) * 0.5
}

horse_seg_stop_count :: proc(rows: []Horse_Row, seg: string) -> int {
    before, last := 0, -1
    inside := false
    for row in rows {
        if row.seg == seg {
            inside = true
            if row.present { last = row.edge_stops }
        } else if inside {
            break
        } else if row.present {
            before = row.edge_stops
        }
    }
    return last < 0 ? -1 : last - before
}

horse_held_gait_changes :: proc(rows: []Horse_Row, seg: string) -> int {
    before := 0
    for row in rows {
        if row.seg == seg { break }
        if row.present { before = row.edge_stops }
    }
    run := horse_first_run(rows, seg)
    stopped := false
    first, last := 0, 0
    for row in run {
        if !row.present { continue }
        if !stopped && row.edge_stops > before {
            stopped = true
            first = row.gait_changes
        }
        if stopped { last = row.gait_changes }
    }
    return stopped ? last - first : -1
}

judge_gait_speed :: proc(r: ^Run, seg: string, gait: ve.R3D_Horse_Gait) {
    speed := horse_settled_speed(horse_first_run(r.extra.ride.rows[:], seg))
    target := ve.r3d_horse_target_speed(gait)
    add_check(r, fmt.tprintf("gait_speed_%s", seg), abs(speed - target) <= target * 0.05,
        fmt.tprintf("%.3f", speed), fmt.tprintf("%.1f +-5%%", target))
}

judge_ride_fixture :: proc(r: ^Run) {
    e := &r.extra.ride
    s := &e.stats
    rows := e.rows[:]
    add_check(r, "fixture_mounts", e.ride.mounts >= 3 && e.ride.dismounts >= 3,
        fmt.tprintf("[%d, %d]", e.ride.mounts, e.ride.dismounts), fmt.tprint(">= 3 mounts and dismounts"))
    names := [4]string{"", "walk", "trot", "canter"}
    for index in 1 ..< 4 {
        add_check(r, fmt.tprintf("gait_used_%s", names[index]), s.gait_s[index] > 0.5,
            fmt.tprintf("%.2f s", s.gait_s[index]), fmt.tprint("> 0.5 s"))
    }
    judge_gait_speed(r, "lane_walk", .Walk)
    judge_gait_speed(r, "lane_trot", .Trot)
    judge_gait_speed(r, "lane_canter", .Canter)
    cliff := s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.Cliff)] + s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.Drop)]
    add_check(r, "stop_cliff", cliff >= 1, fmt.tprint(cliff), fmt.tprint("cliff or drop >= 1"))
    add_check(r, "stop_no_horse", s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.No_Horse)] >= 1,
        fmt.tprint(s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.No_Horse)]), fmt.tprint(">= 1"))
    add_check(r, "stop_low_clearance", s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.Low_Clearance)] >= 1,
        fmt.tprint(s.stop_reasons[int(ve.R3D_Horse_Stop_Reason.Low_Clearance)]), fmt.tprint(">= 1"))
    ramp: [dynamic]Horse_Row
    defer delete(ramp)
    for row in rows {
        if row.seg == "ramp_canter" && row.present && row.floor_deg > 20 { append(&ramp, row) }
    }
    fast := f32(0)
    settled := 0
    gait_ok := len(ramp) > 1
    for row, i in ramp {
        if i > 0 && row.gait > int(ve.R3D_Horse_Gait.Trot) { gait_ok = false }
        if row.t >= ramp[0].t + 0.5 {
            settled += 1
            fast = max(fast, row.speed_mps)
        }
    }
    add_check(r, "ramp_capped_to_trot", settled > 0 && fast <= 4.5 && gait_ok,
        fmt.tprintf("%.3f m/s", fast), fmt.tprint("gait <= trot after first slope row, <= 4.5 after 0.5 s"))
    over := horse_first_run(rows, "overhang_halt")
    over_x := min(f32)
    over_present := 0
    for row in over {
        if row.present {
            over_x = max(over_x, row.pos.x)
            over_present += 1
        }
    }
    add_check(r, "beam_halt_x", over_present > 0 && over_x <= ORIGIN.x + 24 - 0.5,
        fmt.tprintf("%.3f", over_x), fmt.tprintf("<= %.3f", ORIGIN.x + 23.5))
    for seg in ([]string{"cliff_edge", "overhang_halt", "no_horse_zone"}) {
        stops := horse_seg_stop_count(rows, seg)
        quiet := horse_held_gait_changes(rows, seg)
        add_check(r, fmt.tprintf("one_stop_%s", seg), stops == 1, fmt.tprint(stops), fmt.tprint("== 1"))
        add_check(r, fmt.tprintf("quiet_hold_%s", seg), quiet == 0, fmt.tprint(quiet), fmt.tprint("0 gait changes after stop"))
    }
    turn := horse_first_run(rows, "edge_turn")
    early: [dynamic]Horse_Row
    defer delete(early)
    if len(turn) > 0 {
        for row in turn {
            if row.present && row.t <= turn[0].t + 1 { append(&early, row) }
        }
    }
    moved, turned := f32(99), f32(0)
    if len(early) > 0 {
        moved = 0
        for row in early { moved = max(moved, linalg.length([2]f32{row.pos.x - early[0].pos.x, row.pos.z - early[0].pos.z})) }
        turned = abs(ve.r3d_wrap_pi(early[len(early) - 1].yaw - early[0].yaw))
    }
    add_check(r, "edge_turn_in_place", len(early) > 1 && moved <= 0.1 && turned >= 0.8,
        fmt.tprintf("moved %.3f m, turned %.3f rad", moved, turned), fmt.tprint("first 1 s <= 0.1 m, >= 0.8 rad"))
    steep := horse_first_run(rows, "steep_refused")
    rise := f32(99)
    reach := min(f32)
    if len(steep) > 0 {
        high := steep[0].pos.y
        for row in steep {
            if row.present {
                high = max(high, row.pos.y)
                reach = max(reach, row.pos.z)
            }
        }
        rise = high - steep[0].pos.y
    }
    add_check(r, "steep_climb_refused_rise_m", len(steep) > 0 && rise <= 0.5, fmt.tprintf("%.3f", rise), fmt.tprint("<= 0.5"))
    foot := ORIGIN.z + 26 - 1.1 - 0.5
    add_check(r, "steep_reached_foot_z", len(steep) > 0 && reach >= foot, fmt.tprintf("%.3f", reach), fmt.tprintf(">= %.3f", foot))
    add_check(r, "steep_no_edge_stop", horse_seg_stop_count(rows, "steep_refused") == 0,
        fmt.tprint(horse_seg_stop_count(rows, "steep_refused")), fmt.tprint("== 0"))
    climb_rise := f32(0)
    started := false
    base, high := f32(0), f32(0)
    for row in rows {
        if row.present && (row.seg == "ramp_canter" || row.seg == "ramp_down") {
            if !started { base, high, started = row.pos.y, row.pos.y, true }
            high = max(high, row.pos.y)
        }
    }
    if started { climb_rise = high - base }
    add_check(r, "ramp_climbed_rise_m", climb_rise >= 2.5, fmt.tprintf("%.3f", climb_rise), fmt.tprint(">= 2.5"))
}

ride_cell_crossings :: proc(rows: []Row) -> int {
    count := 0
    previous := [2]int{min(int), min(int)}
    for row, i in rows {
        cell := [2]int{row.cell_x, row.cell_z}
        if i > 0 && cell != previous { count += 1 }
        previous = cell
    }
    return count
}

judge_ride_valley :: proc(r: ^Run) {
    s := &r.extra.ride.stats
    add_check(r, "duration_s", r.sum.duration_s >= 570, fmt.tprintf("%.2f", r.sum.duration_s), fmt.tprint(">= 570 simulated"))
    crossings := ride_cell_crossings(r.rows[:])
    add_check(r, "cell_crossings", crossings >= 3, fmt.tprint(crossings), fmt.tprint(">= 3"))
    add_check(r, "gallop_s", s.gait_s[int(ve.R3D_Horse_Gait.Gallop)] >= 120,
        fmt.tprintf("%.2f", s.gait_s[int(ve.R3D_Horse_Gait.Gallop)]), fmt.tprint(">= 120"))
    for index in ([]int{1, 2, 3}) {
        names := [4]string{"", "walk", "trot", "canter"}
        add_check(r, fmt.tprintf("gait_used_%s", names[index]), s.gait_s[index] > 0.5,
            fmt.tprintf("%.2f s", s.gait_s[index]), fmt.tprint("> 0.5 s"))
    }
    add_check(r, "gallop_speed", s.max_speed_mps >= 11.8, fmt.tprintf("%.3f", s.max_speed_mps), fmt.tprint(">= 11.8"))
    low_s := f32(0)
    for i in 0 ..< max(len(r.rows) - 1, 0) {
        if r.rows[i].pitch_deg <= 25.5 { low_s += r.rows[i + 1].t - r.rows[i].t }
    }
    add_check(r, "low_pitch_s", low_s >= 30, fmt.tprintf("%.2f", low_s), fmt.tprint(">= 30 at <= 25.5 deg"))
    s.low_pitch_s = low_s
    end := len(r.rows) > 0 ? r.rows[len(r.rows) - 1].pitch_deg : 0
    add_check(r, "pitch_restored_deg", len(r.rows) > 0 && abs(end - 55) <= 0.5, fmt.tprintf("%.2f", end), fmt.tprint("55 at end +-0.5"))
}

judge_leave :: proc(r: ^Run) {
    e := &r.extra.ride
    s := &e.stats
    rows := e.rows[:]
    add_check(r, "stashed", e.keeper.stashes >= 1, fmt.tprint(e.keeper.stashes), fmt.tprint(">= 1"))
    add_check(r, "evicted_while_stashed", s.evicted_while_stashed >= 1, fmt.tprint(s.evicted_while_stashed), fmt.tprint(">= 1"))
    before, after, absent := -1, -1, -1
    for i in 0 ..< max(len(rows) - 1, 0) {
        if before < 0 && rows[i].present && !rows[i + 1].present { before, absent = i, i + 1 }
        if before >= 0 && after < 0 && !rows[i].present && rows[i + 1].present { after = i + 1 }
    }
    add_check(r, "present_absent_present", before >= 0 && absent > before && after > absent,
        fmt.tprintf("[%d, %d, %d]", before, absent, after), fmt.tprint("present -> absent -> present"))
    if before < 0 || after < 0 {
        add_check(r, "restored_pose", false, fmt.tprint("no pair"), fmt.tprint("stash then restore"))
        return
    }
    b, a := rows[before], rows[after]
    dpos := linalg.length(a.pos - b.pos)
    dyaw := math.to_degrees(abs(ve.r3d_wrap_pi(a.yaw - b.yaw)))
    add_check(r, "restored_pos_m", dpos <= 0.05, fmt.tprintf("%.4f", dpos), fmt.tprint("<= 0.05"))
    add_check(r, "restored_yaw_deg", dyaw <= 1, fmt.tprintf("%.4f", dyaw), fmt.tprint("<= 1"))
    add_check(r, "stash_fade_out", b.fade_alpha <= 0.1, fmt.tprintf("%.3f", b.fade_alpha), fmt.tprint("last present alpha <= 0.1"))
    fade_start := before
    for fade_start > 0 && rows[fade_start - 1].present && rows[fade_start - 1].fade_state == .Out { fade_start -= 1 }
    fade_out_s := rows[absent].t - rows[fade_start].t
    add_check(r, "stash_fade_out_s", fade_out_s > 0 && fade_out_s <= 0.75, fmt.tprintf("%.3f", fade_out_s), fmt.tprint("0.5 + 0.25 slack"))
    monotonic, done := true, false
    previous := a.fade_alpha
    took := f32(0)
    for i in after ..< len(rows) {
        row := rows[i]
        if !row.present { break }
        if row.fade_alpha < previous - 1e-6 { monotonic = false }
        previous = row.fade_alpha
        if row.fade_alpha >= 1 {
            done = true
            took = row.t - a.t
            break
        }
    }
    add_check(r, "restore_fade_in", a.fade_alpha <= 0.1 && monotonic && done && took <= 0.75,
        fmt.tprintf("first %.3f, monotonic %v, took %.3f s", a.fade_alpha, monotonic, took), fmt.tprint("first <= 0.1, non-decreasing, full within 0.75 s"))
}

judge_horse_route :: proc(r: ^Run) {
    e := &r.extra.ride
    s := &e.stats
    add_check(r, "horse_triangles", s.metadata.triangles > 0 && s.metadata.triangles <= 25000,
        fmt.tprint(s.metadata.triangles), fmt.tprint("0 < triangles <= 25000"))
    add_check(r, "horse_bones", s.metadata.bones > 0 && s.metadata.bones <= 64,
        fmt.tprint(s.metadata.bones), fmt.tprint("0 < bones <= 64"))
    add_check(r, "horse_airborne_max_s", s.max_air_s <= 1, fmt.tprintf("%.3f", s.max_air_s), fmt.tprint("<= 1"))
    add_check(r, "horse_falls", s.falls == 0, fmt.tprint(s.falls), fmt.tprint("== 0"))
    add_check(r, "mounts", e.ride.mounts >= 1, fmt.tprint(e.ride.mounts), fmt.tprint(">= 1"))
    ratio_ok := !s.have_turn_ratio || s.turn_ratio_min >= 0.9
    ratio_text := s.have_turn_ratio ? fmt.tprintf("%.3f", s.turn_ratio_min) : "n/a"
    add_check(r, "turn_radius_ratio_min", ratio_ok, ratio_text, fmt.tprint(">= 0.9 x limit"))
    switch r.route {
    case "ride_fixture": judge_ride_fixture(r)
    case "ride": judge_ride_valley(r)
    case "leave": judge_leave(r)
    }
}

write_horse_csv :: proc(r: ^Run, path: string) -> bool {
    sb := strings.builder_make()
    defer strings.builder_destroy(&sb)
    strings.write_string(&sb, "t_s,seg,present,ridden,mount_state,gait,speed_mps,x,y,z,yaw,on_floor,air_s,floor_deg,stop_reason,edge_stops,step_us,anim_us,stashes,restores,cell_loaded,gait_changes,fade_alpha,actual_speed_mps,fade_state,anim_rate,anim_idle,anim_walk,anim_gallop,anim_fade,anim_w0,anim_w1,anim_w2,anim_w3,pen_m\n")
    b :: proc(v: bool) -> int { return v ? 1 : 0 }
    for x in r.extra.ride.rows {
        fmt.sbprintf(&sb, "%.4f,%s,%d,%d,%s,%d,%.4f,%.4f,%.4f,%.4f,%.5f,%d,%.3f,%.2f,%s,%d,0,0,%d,%d,%d,%d,%.3f,%.4f,%d,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.3f\n",
            x.t, x.seg, b(x.present), b(x.ridden), x.mount_state, x.gait, x.speed_mps, x.pos.x, x.pos.y, x.pos.z, x.yaw,
            b(x.on_floor), x.air_s, x.floor_deg, x.stop_reason, x.edge_stops, x.stashes, x.restores, b(x.cell_loaded), x.gait_changes,
            x.fade_alpha, x.actual_speed_mps, int(x.fade_state), x.anim_rate, x.anim_idle, x.anim_walk, x.anim_gallop, x.anim_fade,
            x.anim_weights[0], x.anim_weights[1], x.anim_weights[2], x.anim_weights[3], x.pen_m)
    }
    return os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) == nil
}
