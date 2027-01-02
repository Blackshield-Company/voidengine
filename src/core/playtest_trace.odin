package voidengine

// ============================================================================
// Playtest event trace: what fired and when, each event with whether the
// player could see it (inside the camera's view and not hidden behind
// something) and hear it (inside the sound's range of the listener). "The
// generator started, but off screen and out of earshot" is then one line of
// the trace. Events go into a Playtest_Recorder (playtest_rec.odin) at the
// tick being stepped.
//
//   rec.view = playtest_view_2d(camera2d_view_rect(&cam))             // or playtest_view_3d(&cam, aspect)
//   playtest_trace(rec, .Script, "generator_on", "generator", pos)
//   playtest_trace_quests(rec, &sim.quests)
//   playtest_trace_triggers(rec, &sim.bodies)
//
// The taps below read the event lists the engine's systems already keep for
// the last step (quests, 3D and 2D physics, animation graphs, sequences);
// call each after its system stepped and before its list is cleared.
// ============================================================================

import "core:fmt"
import "core:math/linalg"

Playtest_View_Kind :: enum u8 { None, Rect, Camera }

Playtest_View :: struct {
    kind:       Playtest_View_Kind, // None: nothing counts as on screen or heard
    rect:       Rect2,              // Rect: the part of a 2D world on screen
    frustum:    R3D_Frustum,        // Camera
    eye:        [3]f32,
    listener:   Audio_Listener,
    falloff:    Audio_Falloff,      // of events that bring none (zero: AUDIO_FALLOFF_DEFAULT)
    sight:      Audio_Occlusion_Proc, // optional: 0 clear .. 1 hidden, from the eye to a point (audio_box_occlusion fits)
    sight_user: rawptr,
}

// A 2D view: a world rectangle, heard from its centre unless a listener is set.
// Distances are world pixels, so give a falloff in pixels.
playtest_view_2d :: proc(rect: Rect2, falloff: Audio_Falloff = {}) -> Playtest_View {
    return {kind = .Rect, rect = rect, falloff = falloff,
            listener = audio_listener_default({rect.x + rect.w / 2, rect.y + rect.h / 2, 0})}
}

// A 3D view: the camera's frustum, heard from the camera unless a listener is set.
playtest_view_3d :: proc(cam: ^R3D_Camera, aspect: f32, falloff: Audio_Falloff = {}) -> Playtest_View {
    return {kind = .Camera, frustum = r3d_frustum_from_matrix(r3d_camera_view_proj(cam, aspect, false), true),
            eye = cam.position, listener = audio_listener_from_camera(cam), falloff = falloff}
}

// Ready sight hook: the level's collision world. user is a ^R3D_Collision_World.
// The last 2% of the way is not tested, so a thing does not hide behind itself.
playtest_sight_world :: proc(user: rawptr, from, to: [3]f32) -> f32 {
    w := (^R3D_Collision_World)(user)
    if w == nil { return 0 }
    _, _, hit := r3d_raycast(w, from, to - from, 0.98, 0xffffffff)
    return hit ? 1 : 0
}

// Can a thing of this radius at pos be seen, and a sound from there be heard?
playtest_view_test :: proc(v: ^Playtest_View, pos: [3]f32, radius: f32 = 0, falloff: Audio_Falloff = {}) -> (on_screen, in_earshot: bool, gain: f32) {
    if v.kind == .None { return }
    switch v.kind {
    case .None:
    case .Rect:
        r := v.rect
        on_screen = pos.x >= r.x - radius && pos.x <= r.x + r.w + radius && pos.y >= r.y - radius && pos.y <= r.y + r.h + radius
    case .Camera:
        on_screen = r3d_frustum_sphere(&v.frustum, pos, radius)
        if on_screen && v.sight != nil { on_screen = v.sight(v.sight_user, v.eye, pos) < 0.5 }
    }
    f := falloff != {} ? falloff : v.falloff
    if f == {} { f = AUDIO_FALLOFF_DEFAULT }
    gain = audio_attenuation(linalg.length(pos - v.listener.position), f)
    return on_screen, gain > 0, gain
}

// An event at a place; its flags come from the recorder's view.
playtest_trace :: proc(r: ^Playtest_Recorder, kind: Playtest_Event_Kind, name, subject: string, pos: [3]f32, radius: f32 = 0, falloff: Audio_Falloff = {}) {
    e := Playtest_Event{tick = r.last_tick, name = name, kind = kind, subject = subject, has_pos = true, pos = pos}
    e.on_screen, e.in_earshot, e.gain = playtest_view_test(&r.view, pos, radius, falloff)
    playtest_event_add(r, e)
}

// An event with no place in the world: a quest step (neither seen nor heard by
// itself), a sound played without a position (heard at `gain`).
playtest_trace_global :: proc(r: ^Playtest_Recorder, kind: Playtest_Event_Kind, name, subject: string, gain: f32 = 0) {
    playtest_event_add(r, {tick = r.last_tick, name = name, kind = kind, subject = subject, in_earshot = gain > 0, gain = gain})
}

// Quest log events of this step: subject "quest" or "quest/objective".
playtest_trace_quests :: proc(r: ^Playtest_Recorder, log: ^Quest_Log) {
    NAMES := [Quest_Event_Kind]string{.Started = "quest_started", .Progress = "quest_progress", .Objective_Done = "objective_done",
        .Completed = "quest_completed", .Failed = "quest_failed", .Tracked = "quest_tracked"}
    for e in quest_events(log) {
        q := &log.quests[e.quest]
        subject := e.objective >= 0 ? fmt.tprintf("%s/%s", q.id, q.objectives[e.objective].id) : q.id
        playtest_trace_global(r, .Quest, NAMES[e.kind], subject)
    }
}

// 3D trigger volumes of the last r3d_bodies_step: enter and exit, at the body.
playtest_trace_triggers :: proc(r: ^Playtest_Recorder, bw: ^R3D_Body_World) {
    for e in bw.trigger_events {
        if e.kind == .Stay || int(e.body) >= len(bw.bodies) { continue }
        b := &bw.bodies[e.body]
        playtest_trace(r, .Trigger, e.kind == .Enter ? "trigger_enter" : "trigger_exit", fmt.tprintf("trigger:%d body:%d", e.trigger, e.body), b.pos, b.radius)
    }
}

// The pairs of bodies pressing on each other (b = -1: the level), from the
// solver's contact memory. Boxes, capsules, hulls and spheres touching them;
// sphere against sphere or level keeps no such memory and is not listed.
// Take this before r3d_bodies_step and hand it to playtest_trace_contacts after.
playtest_contact_pairs :: proc(bw: ^R3D_Body_World, allocator := context.temp_allocator) -> [][2]int {
    out := make([dynamic][2]int, allocator)
    search: for c in bw.shape_cache {
        for p in out { if p == {c.lo, c.hi} { continue search } }
        append(&out, [2]int{c.lo, c.hi})
    }
    return out[:]
}

// Contacts that began in the last step (not in `before`), at the first body's
// contact point.
playtest_trace_contacts :: proc(r: ^Playtest_Recorder, bw: ^R3D_Body_World, before: [][2]int) {
    done := make([dynamic][2]int, context.temp_allocator)
    append(&done, ..before)
    search: for c in bw.shape_cache {
        for p in done { if p == {c.lo, c.hi} { continue search } }
        append(&done, [2]int{c.lo, c.hi})
        b := &bw.bodies[c.lo]
        q := b.rot == {} ? R3D_QUAT_IDENTITY : b.rot
        subject := c.hi >= 0 ? fmt.tprintf("body:%d body:%d", c.lo, c.hi) : fmt.tprintf("body:%d level", c.lo)
        playtest_trace(r, .Contact, "contact", subject, b.pos + r3d_quat_rotate(q, c.local))
    }
}

// 2D physics of the last p2d_step: sensors entered and left, and contacts that
// began at min_speed or faster.
playtest_trace_p2d :: proc(r: ^Playtest_Recorder, w: ^P2D_World, min_speed: f32 = 0) {
    for e in w.events {
        if e.kind == .Stay || int(e.body) >= len(w.bodies) { continue }
        b := &w.bodies[e.body]
        playtest_trace(r, .Trigger, e.kind == .Enter ? "trigger_enter" : "trigger_exit", fmt.tprintf("sensor:%d body:%d", e.sensor, e.body), {b.pos.x, b.pos.y, 0}, b.radius)
    }
    for h in w.hits {
        if h.speed < min_speed { continue }
        playtest_trace(r, .Contact, "contact", fmt.tprintf("body:%d body:%d", h.a, h.b), {h.point.x, h.point.y, 0})
    }
}

// An animation graph's states entered and markers passed since its events were
// cleared, for the character `subject` at pos.
playtest_trace_anim :: proc(r: ^Playtest_Recorder, g: ^R3D_Anim3d_Graph, subject: string, pos: [3]f32, radius: f32 = 1) {
    for e in g.events { playtest_trace(r, .Anim, e.kind == .Marker ? fmt.tprintf("marker:%s", e.name) : fmt.tprintf("state:%s", e.name), subject, pos, radius) }
}

// What a sequence fired this update: its events as scripted events, its cues
// as sounds (at their place, or everywhere), then lines, clips and moves.
playtest_trace_sequence :: proc(r: ^Playtest_Recorder, seq_name: string, fired: []R3D_Seq_Fired) {
    for f in fired {
        switch f.kind {
        case .Event:
            if f.event != nil { playtest_trace_global(r, .Script, f.skipped ? fmt.tprintf("%s (skipped)", f.event.kind) : f.event.kind, fmt.tprintf("%s/%s", seq_name, f.event.name)) }
        case .Cue:
            if f.cue == nil { continue }
            subject := fmt.tprintf("%s/cue:%d", seq_name, f.index)
            if f.cue.has_pos { playtest_trace(r, .Sound, f.cue.cue, subject, f.cue.position) } else { playtest_trace_global(r, .Sound, f.cue.cue, subject, f.cue.volume) }
        case .Line: playtest_trace_global(r, .Script, "line", fmt.tprintf("%s/line:%d", seq_name, f.index))
        case .Anim: playtest_trace_global(r, .Anim, "clip", fmt.tprintf("%s/anim:%d", seq_name, f.index))
        case .Move: playtest_trace_global(r, .Script, "move", fmt.tprintf("%s/move:%d", seq_name, f.index))
        }
    }
}

// The trace as text, one event a line (temp allocator):
//   "   512  12.4s  Script   generator_on       generator            off screen, out of earshot"
playtest_trace_text :: proc(events: []Playtest_Event, start_tick: u64 = 0, hz := 60) -> string {
    lines := make([dynamic]u8, context.temp_allocator)
    for e in events {
        t := f64(i64(e.tick) - i64(start_tick)) / f64(max(hz, 1))
        seen := e.has_pos ? (e.on_screen ? "on screen" : "off screen") : "no place"
        heard := e.in_earshot ? fmt.tprintf("heard %.0f%%", e.gain * 100) : "out of earshot"
        if !e.has_pos && !e.in_earshot { heard = "silent" }
        append(&lines, fmt.tprintf("%6s %7s  %-8v %-18s %-24s %s, %s\n", fmt.tprint(e.tick), fmt.tprintf("%.2fs", t), e.kind, e.name, e.subject, seen, heard))
    }
    return string(lines[:])
}
