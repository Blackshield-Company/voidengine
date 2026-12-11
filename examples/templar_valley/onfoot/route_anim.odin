package onfoot

import "core:fmt"
import "core:os"
import "core:strings"
import ve "../../../src/core"

Anim_Row :: struct {
    t: f32,
    seg: string,
    state: int,
    state_name: string,
    clip: string,
    speed_mps: f32,
    yaw_rate: f32,
    jump: ve.R3D_King3d_Jump_Phase,
    mounted: bool,
    phase, fade_weight: f32,
    graph_state, blend_lo, blend_hi: int,
    blend_weight: f32,
    footsteps, takeoffs, landings, transitions: int,
}

Route_Animation :: struct {
    model: ^ve.R3D_Model,
    controller: ve.R3D_King3d,
    graph_ready: bool,
    ready: bool,
    rows: [dynamic]Anim_Row,
    previous_yaw: f32,
    judged, mismatches, unaligned: int,
    logged_speed_gap_max: f32,
    transitions: int,
    last_graph_state: int,
}

Route_Extra :: struct {
    anim: Route_Animation,
    ride: Ride_Extra,
}

route_extra_init :: proc(r: ^Run) {
    r.extra = {}
    r.extra.anim.last_graph_state = -1
}

route_extra_destroy :: proc(r: ^Run) {
    if r.extra.anim.graph_ready { ve.r3d_king3d_destroy(&r.extra.anim.controller) }
    delete(r.extra.anim.rows)
    delete(r.extra.ride.rows)
    r.extra = {}
}

animation_reset :: proc(r: ^Run) {
    a := &r.extra.anim
    a.previous_yaw = r.facing
    if a.graph_ready {
        a.controller.jump = .None
        a.controller.jump_age = 0
        a.controller.kcc_ready = false
        a.controller.last_jumps = r.kcc.jumps
    }
}

// The rider is drawn RIDER_HEIGHT_M tall (templar_valley RIDER_HEIGHT): the
// scale of one model unit, from the model's rest mesh bounds.
RIDER_HEIGHT_M :: f32(1.85)

rider_model_scale :: proc(model: ^ve.R3D_Model) -> f32 {
    if model == nil { return 1 }
    n := len(model.skeleton.parents)
    global := make([]matrix[4, 4]f32, n, context.temp_allocator)
    ve.r3d_pose_global(&model.skeleton, model.skeleton.rest[:], global)
    lo, hi := max(f32), -max(f32)
    for &p in model.prims {
        if p.gear { continue } // helmets and other attached gear do not change the body height
        for c in 0 ..< 8 {
            q := [3]f32{c & 1 != 0 ? p.bounds_max.x : p.bounds_min.x, c & 2 != 0 ? p.bounds_max.y : p.bounds_min.y, c & 4 != 0 ? p.bounds_max.z : p.bounds_min.z}
            if p.skin < 0 && p.node >= 0 && p.node < n { q = ve.r3d_mat4_transform_point(global[p.node], q) }
            lo = min(lo, q.y)
            hi = max(hi, q.y)
        }
    }
    if hi <= lo { return 1 }
    return RIDER_HEIGHT_M / max(hi - lo, 0.01)
}

run_set_animation_model :: proc(r: ^Run, model: ^ve.R3D_Model) -> bool {
    a := &r.extra.anim
    if a.graph_ready {
        ve.r3d_king3d_destroy(&a.controller)
        a.graph_ready = false
        a.ready = false
    }
    if model == nil { return false }
    a.model = model
    ok := ve.r3d_king3d_init(&a.controller, model, &r.kcc, rider_model_scale(model))
    a.graph_ready = true
    a.ready = ok
    a.last_graph_state = -1
    if !ok {
        ve.r3d_king3d_destroy(&a.controller)
        a.graph_ready = false
        a.model = nil
    }
    animation_reset(r)
    return ok
}

animation_state_name :: proc(r: ^Run, state: ve.R3D_King3d_State, jump: ve.R3D_King3d_Jump_Phase) -> string {
    if r.extra.ride.enabled {
        switch r.extra.ride.ride.state {
        case .Mounting: return "mounting"
        case .Mounted: return "mounted"
        case .Dismounting: return "dismounting"
        case .On_Foot:
        }
    }
    switch jump {
    case .Takeoff: return "jump_takeoff"
    case .Airborne: return "jump_airborne"
    case .Fall: return "jump_fall"
    case .Land: return "jump_land"
    case .None:
    }
    switch state {
    case .Idle: return "idle"
    case .Walk: return "walk"
    case .Run: return "run"
    case .Turn_In_Place: return "turn"
    }
    return "idle"
}

expected_animation_state :: proc(speed: f32) -> string {
    if speed < ve.R3D_KING3D_IDLE_MAX_SPEED { return "idle" }
    if speed < ve.R3D_KING3D_RUN_MIN_SPEED { return "walk" }
    return "run"
}

route_animation_update :: proc(r: ^Run) {
    a := &r.extra.anim
    yaw := r.facing
    yaw_rate := ve.r3d_wrap_pi(yaw - a.previous_yaw) / DT
    a.previous_yaw = yaw
    mounted := r.extra.ride.enabled && r.extra.ride.ride.state != .On_Foot
    state: ve.R3D_King3d_State
    jump: ve.R3D_King3d_Jump_Phase
    speed := ve.r3d_kcc_horizontal_speed(&r.kcc)
    phase, fade_weight: f32
    graph_state, blend_lo, blend_hi := -1, -1, -1
    blend_weight: f32
    clip := ""
    if a.ready {
        ve.r3d_king3d_set_mounted(&a.controller, mounted)
        ve.r3d_king3d_update(&a.controller, a.model, &r.kcc, DT, yaw_rate)
        state = a.controller.state
        jump = a.controller.jump
        phase = a.controller.graph.current.phase
        fade_weight = ve.r3d_anim3d_fade_weight(&a.controller.graph)
        current := a.controller.graph.current.state
        graph_state = current
        blend_lo = a.controller.locomotion.lo
        blend_hi = a.controller.locomotion.hi
        blend_weight = a.controller.locomotion.weight
        if current >= 0 && current < len(a.controller.graph.states) { clip = a.controller.graph.states[current].name }
        if current != a.last_graph_state {
            if a.last_graph_state >= 0 { a.transitions += 1 }
            a.last_graph_state = current
        }
    } else {
        state = mounted ? .Idle : ve.r3d_king3d_classify(speed, yaw_rate)
        if !mounted && !r.kcc.on_floor {
            jump = r.kcc.vel.y >= -0.15 ? .Airborne : .Fall
        }
        clip = animation_state_name(r, state, jump)
    }
    name := animation_state_name(r, state, jump)
    append(&a.rows, Anim_Row{
        t = r.t, seg = "", state = int(state), state_name = name, clip = clip,
        speed_mps = speed, yaw_rate = yaw_rate, jump = jump, mounted = mounted,
        phase = phase, fade_weight = fade_weight, transitions = a.transitions,
        graph_state = graph_state, blend_lo = blend_lo, blend_hi = blend_hi, blend_weight = blend_weight,
        footsteps = a.ready ? a.controller.footstep_count : 0,
        takeoffs = a.ready ? a.controller.takeoff_count : 0,
        landings = a.ready ? a.controller.land_count : 0,
    })
}

route_animation_set_segment :: proc(r: ^Run, seg: string) {
    if len(r.extra.anim.rows) > 0 { r.extra.anim.rows[len(r.extra.anim.rows) - 1].seg = seg }
}

judge_animation :: proc(r: ^Run) {
    a := &r.extra.anim
    a.unaligned = abs(len(a.rows) - len(r.rows))
    a.judged = 0
    a.mismatches = 0
    a.logged_speed_gap_max = 0
    n := min(len(a.rows), len(r.rows))
    for i in 0 ..< n {
        row := a.rows[i]
        speed := r.rows[i].speed_h
        if abs(row.t - r.rows[i].t) > 0.00005 || row.seg != r.rows[i].seg { a.unaligned += 1 }
        a.logged_speed_gap_max = max(a.logged_speed_gap_max, abs(row.speed_mps - speed))
        if row.state_name != "idle" && row.state_name != "walk" && row.state_name != "run" { continue }
        near := abs(speed - ve.R3D_KING3D_IDLE_MAX_SPEED) <= 0.01 || abs(speed - ve.R3D_KING3D_RUN_MIN_SPEED) <= 0.01
        if near { continue }
        a.judged += 1
        expected := expected_animation_state(speed)
        matches := row.state_name == expected && row.clip == expected
        if a.ready {
            expected_state := a.controller.graph_idle
            if expected != "idle" { expected_state = a.controller.graph_move }
            matches = row.state_name == expected && row.graph_state == expected_state
            if expected_state >= 0 && expected_state < len(a.controller.graph.states) {
                matches = matches && row.clip == a.controller.graph.states[expected_state].name
            } else {
                matches = false
            }
            if expected != "idle" && a.controller.graph_move >= 0 && a.controller.graph_move < len(a.controller.graph.states) {
                wanted := ve.r3d_anim3d_blend1d(&a.controller.graph.states[a.controller.graph_move], a.model.clips[:], speed)
                matches = matches && row.blend_lo == wanted.lo && row.blend_hi == wanted.hi && abs(row.blend_weight - wanted.weight) <= 0.0001
            }
        }
        if !matches { a.mismatches += 1 }
    }
    add_check(r, "anim_rows_aligned", len(a.rows) > 0 && a.unaligned == 0, fmt.tprint(a.unaligned), fmt.tprintf("0 of %d unaligned", len(a.rows)))
    add_check(r, "anim_state_matches_speed", a.judged > 0 && a.mismatches == 0, fmt.tprintf("%d mismatches of %d judged", a.mismatches, a.judged), fmt.tprint("idle < 0.15 <= walk < 3 <= run"))
}

judge_pitch :: proc(r: ^Run) {
    if r.extra.ride.enabled { return }
    low := max(f32)
    for row in r.rows { low = min(low, row.pitch_deg) }
    if len(r.rows) == 0 { low = 0 }
    add_check(r, "on_foot_pitch_min_deg", len(r.rows) > 0 && low >= 54.99, fmt.tprintf("%.2f", low), fmt.tprint(">= 55 (no tilt on foot)"))
}

write_anim_csv :: proc(r: ^Run, path: string) -> bool {
    sb := strings.builder_make()
    defer strings.builder_destroy(&sb)
    strings.write_string(&sb, "t_s,seg,state,state_name,clip,speed_mps,anim_us,step_us,yaw_rate,jump,mounted,phase,fade_weight,footsteps,takeoffs,landings,transitions\n")
    jump_name :: proc(j: ve.R3D_King3d_Jump_Phase) -> string {
        switch j {
        case .None: return "none"
        case .Takeoff: return "takeoff"
        case .Airborne: return "airborne"
        case .Fall: return "fall"
        case .Land: return "land"
        }
        return "none"
    }
    for x in r.extra.anim.rows {
        fmt.sbprintf(&sb, "%.4f,%s,%d,%s,%s,%.4f,0,0,%.5f,%s,%d,%.5f,%.5f,%d,%d,%d,%d\n",
            x.t, x.seg, x.state, x.state_name, x.clip, x.speed_mps, x.yaw_rate, jump_name(x.jump), x.mounted ? 1 : 0,
            x.phase, x.fade_weight, x.footsteps, x.takeoffs, x.landings, x.transitions)
    }
    return os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) == nil
}
