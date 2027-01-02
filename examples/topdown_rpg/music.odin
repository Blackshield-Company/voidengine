package topdown_rpg

// Adaptive music (engine adaptive_music.odin) on the engine's audio stream:
// two sections of generated stems at 105 BPM. "calm" (pad, plucked arp, a
// soft pulse) plays while exploring; as slimes see the hero and close in, a
// danger value 0..1 raises its intensity (the arp, then the pulse fade in on
// the beat) and past half way the music changes to "fight" (bass, drums, a
// lead at the top) on the next bar line. A finished quest plays a stinger on
// the next bar, with the music ducked under it. The pause menu muffles the
// world and the music (an Audio_Stream snapshot).
//
// Hooks: music_setup once (with the audio device in a window, without in
// checks and shots: the stream is then virtual and advanced by music_step),
// music_step once a 60 Hz step. --music-debug draws the music's state.

import "core:fmt"
import ve "voidengine:core"

MUSIC_BPM :: 105.0 // a beat is exactly 25200 samples at 44.1 kHz
MUSIC_BARS :: 4

music_debug := false

Music :: struct {
    ready:       bool,
    stream:      ve.Audio_Stream,
    am:          ve.Adaptive_Music,
    sting_quest: int,
    danger:      f32, // smoothed
    raw:         f32, // this step's
    quests_done: int,
    paused:      bool,
    // what the check reads
    states_seen: bit_set[0 ..< 8],
    combat_step: int, // sim step the fight section was asked for (-1 never)
    stingers:    int,
}

music_setup :: proc(mu: ^Music, audio: ^ve.AudioEngine, mixer: ^ve.Audio_Mixer) {
    mu^ = {combat_step = -1}
    st := &mu.stream
    ve.audio_stream_init(st)
    if audio != nil { ve.audio_stream_attach(st, audio) }
    stem :: proc(st: ^ve.Audio_Stream, name: string, kind: ve.Music_Stem_Kind, chords: [4][3]f32, seed: u32) -> int {
        pcm := ve.music_stem_samples(kind, chords, seed, MUSIC_BPM, MUSIC_BARS, context.temp_allocator)
        return ve.audio_stream_add_source(st, name, pcm)
    }
    calm := [?]int{
        stem(st, "music_calm_pad", .Pad, ve.MUSIC_CHORDS_CALM, 11),
        stem(st, "music_calm_arp", .Arp, ve.MUSIC_CHORDS_CALM, 12),
        stem(st, "music_calm_pulse", .Pulse, ve.MUSIC_CHORDS_CALM, 13),
    }
    fight := [?]int{
        stem(st, "music_fight_bass", .Bass, ve.MUSIC_CHORDS_TENSE, 21),
        stem(st, "music_fight_drums", .Drums, ve.MUSIC_CHORDS_TENSE, 22),
        stem(st, "music_fight_lead", .Lead, ve.MUSIC_CHORDS_TENSE, 23),
    }
    mu.sting_quest = ve.audio_stream_add_source(st, "music_sting_quest", ve.music_stinger_samples(.Rise, 62, MUSIC_BPM, context.temp_allocator))
    am := &mu.am
    ve.adaptive_music_init(am, st, MUSIC_BPM, 4, mixer, gain = 0.8)
    ve.adaptive_music_section(am, "calm", MUSIC_BARS, calm[:], {0, 0.3, 0.6}, {0.8, 0.7, 0.8})
    ve.adaptive_music_section(am, "fight", MUSIC_BARS, fight[:], {0, 0, 0.8}, {0.8, 0.8, 0.6})
    ve.adaptive_music_state(am, "explore", "calm", 0.1, 0)
    ve.adaptive_music_state(am, "wary", "calm", 0.7, 0.2)
    ve.adaptive_music_state(am, "combat", "fight", 0.5, 0.5)
    ve.adaptive_music_state(am, "frenzy", "fight", 1, 0.85)
    ve.adaptive_music_start(am, "explore")
    mu.states_seen += {am.state}
    mu.ready = true
}

music_teardown :: proc(mu: ^Music) {
    if !mu.ready { return }
    ve.audio_stream_destroy(&mu.stream)
    mu.ready = false
}

// Danger 0..1 from the slimes: one that sees the hero counts by how close it
// is (0.45 at the edge of its sight, 1 at contact); one near but not seeing
// adds a little; two or more chasing push it up.
music_danger :: proc(s: ^Sim) -> f32 {
    hc := ve.topdown_centre(s.hero.body)
    d, chasing: f32 = 0, 0
    for &a in s.slimes {
        if a.hp.dead { continue }
        ac := ve.topdown_centre(a.body)
        r := dist(ac, hc)
        sight := 7 * TILE
        if r < sight && ve.nav_line_clear(&s.nav, ve.nav_cell_of(&s.nav, ac), ve.nav_cell_of(&s.nav, hc)) {
            d = max(d, 1 - 0.55 * r / sight)
            chasing += 1
        } else if r < 10 * TILE {
            d = max(d, 0.25 * (1 - r / (10 * TILE)))
        }
    }
    if chasing >= 2 { d += 0.15 }
    return min(d, 1)
}

// One 60 Hz step: the danger (rising fast, falling slowly, so a fight does
// not drop out the moment a slime turns), quests finished, the stream.
music_step :: proc(mu: ^Music, s: ^Sim, mixer: ^ve.Audio_Mixer, paused := false) {
    if !mu.ready { return }
    ve.audio_stream_advance(&mu.stream, f64(STEP)) // virtual streams only
    if mixer != nil { ve.audio_stream_sync_mixer(&mu.stream, mixer) }
    if paused != mu.paused { // the pause menu muffles the world
        ve.audio_stream_snapshot(&mu.stream, paused ? ve.AUDIO_SNAPSHOT_PAUSED : ve.AUDIO_SNAPSHOT_DEFAULT, 0.25)
        mu.paused = paused
    }
    if !paused {
        mu.raw = s.hero.hp.dead || s.done ? 0 : music_danger(s)
        rate: f32 = mu.raw > mu.danger ? 4 : 0.35
        mu.danger += (mu.raw - mu.danger) * min(rate * STEP, 1)
        before := mu.am.pending >= 0 ? mu.am.pending : mu.am.section
        ve.adaptive_music_set_param(&mu.am, mu.danger)
        mu.states_seen += {mu.am.state}
        after := mu.am.pending >= 0 ? mu.am.pending : mu.am.section
        if after != before && mu.am.sections[after].name == "fight" && mu.combat_step < 0 { mu.combat_step = s.steps }
        done := 0
        for &q in s.quests.quests { if q.state == .Complete { done += 1 } }
        if done > mu.quests_done {
            ve.adaptive_music_stinger(&mu.am, mu.sting_quest, .Bar, 0.9)
            mu.stingers += 1
        }
        mu.quests_done = done
    }
    ve.adaptive_music_update(&mu.am)
}

music_draw_debug :: proc(mu: ^Music, ui: ^ve.Ui) {
    if !mu.ready { return }
    ve.adaptive_music_debug_draw(&mu.am, ui, {6, VIEW_H - 112}, 0.75)
    ve.ui_text_scaled(ui, 10, VIEW_H - 124, fmt.tprintf("danger %.2f (now %.2f)", mu.danger, mu.raw), {255, 214, 120, 255}, 0.75, {0, 0, 0, 180})
}

// The headless music check: the autopilot plays the cellar with the music
// on a virtual stream. The fight music must come when slimes chase, every
// section change must land on a bar line of the section before it (sample-
// exact), the quest's stinger on a bar line, the calm music must come back
// after the last slime, and a rerun must match.
music_check :: proc(seed: u64) -> bool {
    Result :: struct { log: [64]ve.Music_Event, n: int, combat_step, stingers: int, seen: bit_set[0 ..< 8], why: string, final_state: string }
    run :: proc(seed: u64) -> (r: Result) {
        s: Sim
        sim_init(&s, seed)
        defer sim_destroy(&s)
        mu: Music
        music_setup(&mu, nil, nil)
        defer music_teardown(&mu)
        bar := ve.adaptive_music_bar_frames(&mu.am)
        origin := mu.am.origin
        seen_log := 0
        for i := 0; i < 60 * 120 && !s.done; i += 1 {
            sim_step(&s, autopilot(&s))
            music_step(&mu, &s, nil)
            for seen_log < mu.am.nlog { // every new event, checked as it is logged
                e := mu.am.log[seen_log % ve.MUSIC_LOG]
                seen_log += 1
                if r.n < len(r.log) { r.log[r.n] = e; r.n += 1 }
                #partial switch e.kind {
                case .Section, .Stinger:
                    if e.at < e.requested { r.why = "a change scheduled in the past" }
                    k := f64(e.at - origin) / bar
                    if abs(k - f64(i64(k + 0.5))) * bar > 0.5 { r.why = fmt.tprintf("a %v off the bar line by %.1f samples", e.kind, (k - f64(i64(k + 0.5))) * bar) }
                    if f64(e.at - e.requested) > bar { r.why = "a change waited more than a bar" }
                }
            }
            if mu.am.pending < 0 { origin = mu.am.origin } // bar lines of the section playing
        }
        // after the fight: the danger falls and the calm returns
        for _ in 0 ..< 60 * 20 { music_step(&mu, &s, nil) }
        r.final_state = mu.am.states[mu.am.state].name
        r.combat_step, r.stingers, r.seen = mu.combat_step, mu.stingers, mu.states_seen
        return
    }
    a := run(seed)
    b := run(seed)
    why := a.why
    if why == "" && a.combat_step < 0 { why = "the fight music never came" }
    if why == "" && a.stingers < 1 { why = "no stinger for the finished quest" }
    if why == "" && a.final_state != "explore" { why = fmt.tprintf("the music did not calm down (%s)", a.final_state) }
    if why == "" && (a.n != b.n || a.log != b.log) { why = "rerun differs" }
    sections, stingers := 0, 0
    first_wait: u64
    for e in a.log[:a.n] {
        if e.kind == .Section { sections += 1; if sections == 1 { first_wait = e.at - e.requested } }
        if e.kind == .Stinger { stingers += 1 }
    }
    states := 0
    for i in 0 ..< 8 { if i in a.seen { states += 1 } }
    fmt.printfln("MUSIC seed=%d states=%d section_changes=%d first_change_wait=%d samples stingers=%d fight_at_step=%d end=%s %s%s",
        seed, states, sections, first_wait, stingers, a.combat_step, a.final_state, why == "" ? "OK" : "FAIL ", why)
    return why == ""
}
