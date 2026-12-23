package stealth_yard

// The intro cutscene (engine cine_seq.odin and cine_seq_tracks.odin).
//
// scenes/intro.vseq.json is the authored timeline (built in with #load): a
// camera rail over the yard looking at the gate, camera keys on the handler,
// a fade in, clips and move-to markers for the two characters, a caption,
// sound cues and the must_fire "state play" event that hands over to the
// round. scenes/intro.dlg is the conversation: r3d_seq_add_dialogue lays its
// lines on the timeline from 2.6 s (timed by length; `cmd voice NAME` gives
// a line its voice cue), so the subtitles come from the dialogue system.
// The camera blends back into the shoulder camera over the sequence's last
// 1.6 s (blend_out). Skip with Esc / Enter / pad A or Start: the hand-off
// still fires. In a window the playhead follows the audio stream's clock, so
// the voices stay on the pictures.
//
// The two characters talk with blend-shape faces (engine face3d.odin): the
// line on screen gives its speaker visemes from the text at the typewriter's
// rate, and a lip-sync track from the same murmur the audio stream plays for
// that line (audio.odin) opens and closes the mouth with the voice; both
// blink, the handler stays stern, the agent lifts the brows at a question
// and smiles at the last line (intro_faces; render.odin draws the heads).
//
// The first round of a session opens with it; Play again goes straight in.
// `--cutscene FILE.vev` renders it offscreen to the engine's video format
// (render.odin); `--shot FILE --view intro --at T` shoots one frame of it.

import "core:fmt"
import "core:math"
import "core:strings"
import ve "voidengine:core"

INTRO_JSON :: #load("scenes/intro.vseq.json", string)
INTRO_DIALOGUE :: #load("scenes/intro.dlg", string)
INTRO_LINES_AT :: f32(2.6) // the first line
INTRO_CPS :: f32(18)
INTRO_CAPTION_S :: f32(3)

Intro :: struct {
    seq:       ve.R3D_Sequence,
    player:    ve.R3D_Seq_Player,
    script:    ve.Dialogue_Script,
    on:        bool,
    done:      bool,  // the hand-off fired
    skipped:   bool,
    caption:   string,
    caption_t: f32,
    fired:     [ve.R3D_Seq_Fire_Kind]int, // counted for the check
    handoffs:  int,
    voices:    [dynamic]string, // voice cues fired (in order: the check)
    faces:     [2]Intro_Face, // handler, agent
    lipsync:   [dynamic]ve.R3D_Lipsync_Track, // per line, from its voice
}

Intro_Face :: struct {
    name: string,
    face: ve.R3D_Face,
    line: int, // the line it is speaking (-1 = none)
}

// Pitch of a character's murmur (audio.odin voice_samples).
voice_pitch :: proc(voice: string) -> f32 { return voice == "handler" ? 118 : 156 }

// Load the timeline and lay the dialogue on it; any error is the author's
// (the message names the place) and stops the game.
intro_load :: proc(it: ^Intro) -> (err: string) {
    if e := ve.r3d_seq_parse(INTRO_JSON, &it.seq); e != "" { return fmt.tprintf("scenes/intro.vseq.json: %s", e) }
    errs: [dynamic]string
    it.script, errs = ve.dialogue_parse(INTRO_DIALOGUE)
    if len(errs) > 0 { return fmt.tprintf("scenes/intro.dlg: %s", errs[0]) }
    delete(errs)
    end, n := ve.r3d_seq_add_dialogue(&it.seq, &it.script, "intro", INTRO_LINES_AT, INTRO_CPS)
    if n == 0 { return "scenes/intro.dlg: no lines under @intro" }
    if end > it.seq.duration - 1.2 { return fmt.tprintf("scenes/intro.dlg: the lines end at %.1f s, the timeline at %.1f s", end, it.seq.duration) }
    if e := ve.r3d_seq_validate(&it.seq); e != "" { return e }
    // the faces: a lip-sync track per line from the murmur its voice plays
    for &l, i in it.seq.lines {
        pcm := voice_samples(l.text, voice_pitch(l.voice), u32(i + 1), l.duration)
        append(&it.lipsync, ve.r3d_lipsync_from_pcm(pcm, ve.AUDIO_SYNTH_RATE))
        delete(pcm)
    }
    for &f, i in it.faces {
        f.name = i == 0 ? "handler" : "agent"
        ve.r3d_face_init(&f.face, u64(5 + 4 * i))
        f.line = -1
    }
    return ""
}

// The faces at intro time t: the speaker of the line on screen talks (text
// visemes, gated by its voice's loudness), the other listens; expressions
// follow the lines.
intro_faces :: proc(it: ^Intro, t: f32) {
    ls := ve.r3d_seq_line_at(&it.seq, t)
    for &f, fi in it.faces {
        speaking := ls.active && strings.equal_fold(ls.face, f.name)
        if speaking && f.line != ls.index {
            f.line = ls.index
            l := &it.seq.lines[ls.index]
            ve.r3d_face_say(&f.face, l.text, l.time, INTRO_CPS)
            if ls.index < len(it.lipsync) { ve.r3d_face_say_audio(&f.face, &it.lipsync[ls.index], l.time, .Both) }
            expr := ve.R3D_Expression.Neutral
            if fi == 0 { expr = .Stern }
            else if strings.contains(l.text, "?") { expr = .Surprise }
            else if ls.index == len(it.seq.lines) - 1 { expr = .Smile }
            ve.r3d_face_set_expression(&f.face, expr, t, 0.3)
        } else if !speaking && f.line >= 0 {
            f.line = -1
            ve.r3d_face_hush(&f.face)
            if fi == 1 && f.face.expr == .Surprise { ve.r3d_face_set_expression(&f.face, .Neutral, t, 0.4) }
        }
        ve.r3d_face_eval(&f.face, t)
    }
}

intro_destroy :: proc(it: ^Intro) {
    ve.r3d_seq_destroy(&it.seq)
    ve.dialogue_script_destroy(&it.script)
    delete(it.voices)
    for &tr in it.lipsync { ve.r3d_lipsync_destroy(&tr) }
    delete(it.lipsync)
    for &f in it.faces { ve.r3d_face_destroy(&f.face) }
}

intro_start :: proc(it: ^Intro) {
    ve.r3d_seq_play(&it.player, &it.seq)
    it.on, it.done, it.skipped = true, false, false
    it.caption, it.caption_t = "", 0
    it.fired = {}
    clear(&it.voices)
    for &f in it.faces {
        f.line = -1
        ve.r3d_face_hush(&f.face)
        f.face.expr, f.face.expr_from = .Neutral, .Neutral
    }
}

// What fired: counts, the caption, voices; the hand-off ends the intro.
intro_fire :: proc(it: ^Intro, fired: []ve.R3D_Seq_Fired) {
    for f in fired {
        it.fired[f.kind] += 1
        switch f.kind {
        case .Event:
            e := f.event
            switch e.kind {
            case "caption": it.caption, it.caption_t = e.args, INTRO_CAPTION_S
            case "state": if e.name == "play" { it.done = true; it.handoffs += 1 }
            }
        case .Line:
            if !f.skipped && f.line.voice != "" { append(&it.voices, f.line.voice) }
        case .Cue, .Anim, .Move: // cues: sounds (audio.odin); clips and moves are sampled each frame
        }
    }
}

// One frame: by dt, or following an external clock when clock >= 0.
intro_update :: proc(it: ^Intro, dt: f32, clock: f64 = -1) -> []ve.R3D_Seq_Fired {
    if !it.on { return nil }
    it.caption_t = max(it.caption_t - dt, 0)
    fired := clock >= 0 ? ve.r3d_seq_update_clock(&it.player, clock) : ve.r3d_seq_update(&it.player, dt)
    intro_fire(it, fired)
    intro_faces(it, it.player.time)
    // the blend out still runs after the hand-off; the intro ends with it
    if ve.r3d_seq_is_done(&it.player) { it.on = false }
    return fired
}

intro_skip :: proc(it: ^Intro) -> []ve.R3D_Seq_Fired {
    if !it.on { return nil }
    fired, ok := ve.r3d_seq_skip(&it.player)
    if !ok { return nil }
    it.skipped = true
    intro_fire(it, fired)
    it.on = false
    return fired
}

// Where a character of the intro stands and faces at the playhead: the
// move-to markers from its game position; its clip and the blend.
Intro_Actor :: struct {
    pos:    [3]f32,
    yaw:    f32, // the game's convention: facing (cos yaw, 0, sin yaw)
    clip:   ve.R3D_Seq_Anim_Sample,
    talk:   f32, // 0..1: the line on screen is this actor's (progress-shaped)
    line:   ve.R3D_Seq_Line_Sample,
}

HANDLER_POS :: [3]f32{4.4, 0, 13.6}

intro_actor :: proc(it: ^Intro, name: string, home: [3]f32, home_yaw: f32) -> (a: Intro_Actor) {
    t := it.player.time
    a.pos, a.yaw = home, home_yaw
    if pos, face, _, ok := ve.r3d_seq_move_at(&it.seq, name, t, home); ok {
        a.pos = pos
        a.yaw = (face - 90) * (3.14159265 / 180) // camera yaw (0 looks down -z) to the game's
    }
    a.clip = ve.r3d_seq_anim_at(&it.seq, name, t)
    a.line = ve.r3d_seq_line_at(&it.seq, t)
    if a.line.active && strings.equal_fold(a.line.face, name) { a.talk = 1 }
    return
}

intro_agent :: proc(it: ^Intro) -> Intro_Actor { return intro_actor(it, "agent", START, 0) }
intro_handler :: proc(it: ^Intro) -> Intro_Actor { return intro_actor(it, "handler", HANDLER_POS, math.atan2(START.z - HANDLER_POS.z, START.x - HANDLER_POS.x)) }
