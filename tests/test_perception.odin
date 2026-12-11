package voidengine_test

import "core:testing"
import engine "../src/core"

@(private="file")
wall_world :: proc(w: ^engine.R3D_Collision_World) {
    tris: [dynamic]engine.R3D_Tri
    // a wall across x = 10 (z -5..5, y 0..4), facing both ways
    append(&tris, engine.r3d_tri_make({10, 0, -5}, {10, 4, -5}, {10, 4, 5}, 1), engine.r3d_tri_make({10, 0, -5}, {10, 4, 5}, {10, 0, 5}, 1))
    append(&tris, engine.r3d_tri_make({10, 0, -5}, {10, 4, 5}, {10, 4, -5}, 1), engine.r3d_tri_make({10, 0, -5}, {10, 0, 5}, {10, 4, 5}, 1))
    engine.r3d_world_add_mesh(w, tris)
}

@(test)
test_perception_senses :: proc(t: ^testing.T) {
    w: engine.R3D_Collision_World
    defer engine.r3d_world_destroy(&w)
    wall_world(&w)
    guard := engine.Perceiver{eye = {0, 1.6, 0}, forward = {1, 0, 0}, sight_range = 30, fov_deg = 110, hearing = 1, mask = 0xffffffff}
    // in the cone and in the open: seen, stronger up close
    near := engine.perceive_sight(&guard, &w, {5, 1.6, 6})
    far := engine.perceive_sight(&guard, &w, {20, 1.6, 20})
    testing.expectf(t, near > far && far > 0, "near %v far %v", near, far)
    // behind the guard, outside the cone, beyond range, behind the wall: not seen
    testing.expect(t, engine.perceive_sight(&guard, &w, {-5, 1.6, 0}) == 0)
    testing.expect(t, engine.perceive_sight(&guard, &w, {2, 1.6, 6}) == 0)  // 72 deg off-axis > 55
    testing.expect(t, engine.perceive_sight(&guard, &w, {40, 1.6, 0}) == 0)
    testing.expect(t, engine.perceive_sight(&guard, &w, {15, 1.6, 0}) == 0)
    // a sound behind is heard (no cone); through the wall it is quieter
    behind := engine.perceive_sound(&guard, &w, {-6, 0, 0}, 12)
    through := engine.perceive_sound(&guard, &w, {16, 0, 0}, 30)
    open := engine.perceive_sound(&guard, nil, {16, 0, 0}, 30)
    testing.expect(t, behind > 0.4)
    testing.expectf(t, through > 0 && abs(through - open * 0.5) < 1e-3, "through %v open %v", through, open)
    testing.expect(t, engine.perceive_sound(&guard, &w, {0, 0, 20}, 10) == 0)
}

@(test)
test_perception_memory :: proc(t: ^testing.T) {
    p: engine.Perception
    engine.perception_init(&p)
    defer engine.perception_destroy(&p)
    DT :: f32(0.1)
    // a target seen at the edge of vision takes a while to become fully aware; close it is quick
    frames_far, frames_near := 0, 0
    aw :: proc(p: ^engine.Perception, id: u64) -> f32 { m, _ := engine.perception_get(p, id); return m.awareness }
    for aw(&p, 1) < 1 && frames_far < 200 { engine.perception_sense(&p, 1, {20, 0, 0}, 0.3, 0, DT); engine.perception_update(&p, DT); frames_far += 1 }
    for aw(&p, 2) < 1 && frames_near < 200 { engine.perception_sense(&p, 2, {2, 0, 0}, 1.0, 0, DT); engine.perception_update(&p, DT); frames_near += 1 }
    testing.expectf(t, frames_near < frames_far && frames_near <= 5, "near %d far %d", frames_near, frames_far)
    // out of sight: awareness decays, the last known position stays
    for _ in 0 ..< 20 { engine.perception_update(&p, DT) }
    m, ok := engine.perception_get(&p, 2)
    testing.expect(t, ok && m.awareness < 1 && m.awareness > 0.5 && m.last_pos == {2, 0, 0} && abs(m.last_seen_s - 2) < 1e-3)
    // a couple of loud sounds make an unaware guard suspicious, not fully aware
    for _ in 0 ..< 2 { engine.perception_sense(&p, 3, {7, 0, 7}, 0, 0.9, DT); engine.perception_update(&p, DT) }
    s, _ := engine.perception_get(&p, 3)
    testing.expectf(t, s.awareness >= 0.5 && s.awareness < 1, "after two sounds %v", s.awareness)
    // long enough unsensed at zero: forgotten
    for _ in 0 ..< 1000 { engine.perception_update(&p, DT) }
    _, still := engine.perception_get(&p, 3)
    testing.expect(t, !still)
}
