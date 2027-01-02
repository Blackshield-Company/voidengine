package voidengine

// ============================================================================
// quality_scale — the auto quality governor's knobs for heavy scenes (genre
// Phase 6, docs/AUTO-QUALITY.md "Scale knobs", docs/SCALE.md). The tier the
// governor (quality_auto.odin) picks from frame times also sets, per tier:
//
//   inst_lod_scale   Inst_Set.lod_scale: LOD distances (smaller: units drop to
//                    cheaper meshes and poses closer to the camera)
//   pose_scale       Inst_Set.pose_scale: pose frame steps (2: half the pose rate)
//   shadow_lods      Inst_Set.shadow_lods: instanced LODs that cast shadows
//   crowd_every      steer the crowd every N simulation frames (dt * N)
//   crowd_neighbors  Crowd.max_neighbors on the grid path
//   particle_budget  live particles per emitter (ParticleEmitter.max_particles)
//   shadow_cascades  cascades redrawn per frame for heavy instanced casters
//
// The same hysteresis applies (a window of frames, confirmations, cooldowns,
// no step up soon after a step down), so the knobs do not flip on noise.
// Lock the quality with the settings (Fixed: one tier, the knobs follow that
// tier; Off: the High row). Apply with r3d_quality_scale_apply_inst /
// _crowd / _particles after a tier change, or every frame (they are cheap).
// ============================================================================

R3D_Quality_Scale :: struct {
    inst_lod_scale:  f32,
    pose_scale:      int,
    shadow_lods:     int,
    crowd_every:     int,
    crowd_neighbors: int,
    particle_budget: int,
    shadow_cascades: int,
}

R3D_QUALITY_SCALE := [R3D_Quality_Tier]R3D_Quality_Scale{
    .Performance = {inst_lod_scale = 0.45, pose_scale = 4, shadow_lods = 1, crowd_every = 3, crowd_neighbors = 5, particle_budget = 64, shadow_cascades = 1},
    .Low         = {inst_lod_scale = 0.6, pose_scale = 2, shadow_lods = 1, crowd_every = 2, crowd_neighbors = 6, particle_budget = 128, shadow_cascades = 2},
    .Medium      = {inst_lod_scale = 0.8, pose_scale = 2, shadow_lods = 2, crowd_every = 2, crowd_neighbors = 8, particle_budget = 192, shadow_cascades = 2},
    .High        = {inst_lod_scale = 1.0, pose_scale = 1, shadow_lods = 2, crowd_every = 1, crowd_neighbors = 10, particle_budget = 256, shadow_cascades = 3},
    .Very_High   = {inst_lod_scale = 1.25, pose_scale = 1, shadow_lods = 3, crowd_every = 1, crowd_neighbors = 12, particle_budget = 384, shadow_cascades = 4},
    .Ultra       = {inst_lod_scale = 1.5, pose_scale = 1, shadow_lods = 4, crowd_every = 1, crowd_neighbors = 16, particle_budget = 512, shadow_cascades = 4},
}

// The knobs of the governor's current tier (Off: the High row).
r3d_quality_scale :: proc "contextless" (q: ^R3D_Quality_Auto) -> R3D_Quality_Scale {
    if q == nil || q.mode == .Off { return R3D_QUALITY_SCALE[.High] }
    return R3D_QUALITY_SCALE[q.tier]
}

r3d_quality_scale_apply_inst :: proc "contextless" (k: R3D_Quality_Scale, s: ^Inst_Set) {
    s.lod_scale = k.inst_lod_scale
    s.pose_scale = k.pose_scale
    s.shadow_lods = k.shadow_lods
}

r3d_quality_scale_apply_crowd :: proc "contextless" (k: R3D_Quality_Scale, c: ^Crowd) {
    c.max_neighbors = k.crowd_neighbors
}

r3d_quality_scale_apply_particles :: proc "contextless" (k: R3D_Quality_Scale, e: ^ParticleEmitter) {
    e.max_particles = k.particle_budget
}

// A crowd stepped every `every` frames: accumulates dt and says when to step
// and with how much time (the skipped frames' dt summed, capped at 0.1 s so a
// long hitch does not throw agents across the map).
Crowd_Pacer :: struct {
    frame: int,
    acc:   f32,
}

crowd_pacer_due :: proc "contextless" (p: ^Crowd_Pacer, every: int, dt: f32) -> (step_dt: f32, due: bool) {
    p.acc += dt
    p.frame += 1
    if p.frame < max(every, 1) { return 0, false }
    step_dt = min(p.acc, 0.1)
    p.frame, p.acc = 0, 0
    return step_dt, true
}
