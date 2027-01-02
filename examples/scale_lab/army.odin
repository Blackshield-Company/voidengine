package scale_lab

// The scale scene's simulation: two armies in blocks of ranks marching to a
// battle line through one crowd (grid path, parked units step aside); the
// front ranks attack once they stand. Deterministic for a seed.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

Army :: struct {
    crowd: ve.Crowd,
    team:  [dynamic]u8,
    phase: [dynamic]f32, // animation time offset (s)
    yaw:   [dynamic]f32,
    front: [dynamic]bool, // first rank: attacks when it stands
    t:     f32,
}

TEAM_TINT := [2][4]f32{{0.30, 0.48, 1.0, 1}, {1.0, 0.32, 0.26, 1}}

army_make :: proc(a: ^Army, n: int, seed: u64, grid := true, formed := false) {
    ve.crowd_init(&a.crowd)
    a.crowd.use_grid = grid
    a.crowd.parked_yield = true
    rng := ve.rng_make(seed)
    per := max(n / 2, 1)
    cols := max(int(math.ceil(math.sqrt(f32(per) * 3))), 1)
    for team in 0 ..< 2 {
        count := team == 0 ? per : n - per
        f: ve.Formation
        ve.formation_make(&f, .Box, count, 1.1, cols)
        ranks := (count + cols - 1) / cols
        depth := f32(ranks) * 1.1
        side: f32 = team == 0 ? -1 : 1
        facing := team == 0 ? f32(math.PI / 2) : f32(-math.PI / 2)
        ve.formation_place(&f, {side * (depth * 0.5 + (formed ? 2.5 : 34)), 0}, facing)
        start := make([][2]f32, count, context.temp_allocator)
        for p, i in f.world { start[i] = p + {ve.rng_range_f(&rng, -0.08, 0.08), ve.rng_range_f(&rng, -0.08, 0.08)} }
        ve.formation_place(&f, {side * (depth * 0.5 + 2.5), 0}, facing)
        assign: [dynamic]int
        ve.formation_assign(&f, start, &assign)
        for i in 0 ..< count {
            ve.crowd_add(&a.crowd, start[i], f.world[assign[i]], 0.35, ve.rng_range_f(&rng, 1.45, 1.75))
            append(&a.team, u8(team))
            append(&a.phase, ve.rng_range_f(&rng, 0, 3))
            append(&a.yaw, facing)
            append(&a.front, assign[i] < cols)
        }
        delete(assign)
        ve.formation_destroy(&f)
    }
}

army_destroy :: proc(a: ^Army) {
    ve.crowd_destroy(&a.crowd)
    delete(a.team); delete(a.phase); delete(a.yaw); delete(a.front)
    a^ = {}
}

army_step :: proc(a: ^Army, dt: f32) {
    ve.crowd_step(&a.crowd, dt)
    a.t += dt
    for ag, i in a.crowd.agents { // face the way they walk; turn smoothly
        if linalg.length(ag.vel) < 0.3 { continue }
        want := math.atan2(ag.vel.x, ag.vel.y)
        d := want - a.yaw[i]
        for d > math.PI { d -= math.TAU }
        for d < -math.PI { d += math.TAU }
        a.yaw[i] += d * min(dt * 6, 1)
    }
}

// Every unit into the instance set: walk / run while moving, attack on the
// front line, idle otherwise.
army_instances :: proc(a: ^Army, s: ^ve.Inst_Set, kind: int, lod_tint := false) {
    ve.inst_set_clear(s)
    C :: ve.R3D_Mannequin_Clip
    for ag, i in a.crowd.agents {
        speed := linalg.length(ag.vel)
        clip := C.Idle
        t := a.t + a.phase[i]
        switch {
        case speed > 1.2: clip = .Walk; t = a.t * speed / 1.5 + a.phase[i]
        case speed > 0.3: clip = .Walk; t = a.t * speed / 1.5 + a.phase[i]
        case a.front[i] && ag.arrived: clip = .Attack
        }
        xf := linalg.matrix4_translate_f32({ag.pos.x, 0, ag.pos.y}) * linalg.matrix4_rotate_f32(a.yaw[i], {0, 1, 0})
        tint := TEAM_TINT[a.team[i]]
        v := 0.9 + 0.2 * f32((i * 2654435761) >> 7 & 255) / 255
        tint.rgb *= v
        ve.inst_set_add(s, kind, xf, tint, int(clip), t)
    }
}
