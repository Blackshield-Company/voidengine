package fighter

// Sound (engine game_sfx.odin): generated effects for both fighters' moves,
// hits, blocks, jumps and knockdowns, the rounds, and a synth music loop. Two
// hooks in the local window (window.odin): sound_init once the engine is up,
// sound_step after each match_step. The local window has no rollback, so every
// state it sees is final; the headless rollback / network match never calls
// these. The match has no event list, so sound_step compares the state with
// the previous step (heard). Without an audio device they do nothing. A
// settings page sets the volumes on sfx.mixer (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What sound_step saw last step.
Sound_Seen :: struct {
    ready:      bool,
    frame:      int,
    m:          Match, // plain data, a copy
}

heard: Sound_Seen

LUNGE_WHOOSH :: ve.Audio_Sfx_Recipe{length = 0.38, attack = 0.02, tone_gain = 0.2, tone_wave = .Saw, tone_hz = {180, 90}, tone_decay = 5,
    noise_gain = 0.9, noise_hz = {600, 2600}, noise_q = 0.35, noise_decay = 5, spread = 0.06}
JUMP_HOP :: ve.Audio_Sfx_Recipe{length = 0.13, attack = 0.003, tone_gain = 0.35, tone_wave = .Triangle, tone_hz = {200, 420}, tone_decay = 12,
    noise_gain = 0.3, noise_hz = {1500, 2500}, noise_q = 0.4, noise_decay = 30, spread = 0.06}
LAND_THUD :: ve.Audio_Sfx_Recipe{length = 0.14, attack = 0.002, tone_gain = 0.6, tone_wave = .Sine, tone_hz = {110, 55}, tone_decay = 22,
    noise_gain = 0.45, noise_hz = {600, 250}, noise_q = 0.7, noise_decay = 30, spread = 0.1}
BLOCK_CLACK :: ve.Audio_Sfx_Recipe{length = 0.12, attack = 0.001, tone_gain = 0.35, tone_wave = .Square, tone_hz = {700, 520}, tone_decay = 30,
    noise_gain = 0.7, noise_hz = {3200, 2200}, noise_q = 0.5, noise_decay = 45, spread = 0.06}
LAUNCH_RISE :: ve.Audio_Sfx_Recipe{length = 0.3, attack = 0.003, tone_gain = 0.4, tone_wave = .Triangle, tone_hz = {180, 900}, tone_decay = 6,
    noise_gain = 0.5, noise_hz = {800, 3500}, noise_q = 0.4, noise_decay = 8, spread = 0.05}
ROUND_LOST :: ve.Audio_Sfx_Recipe{length = 0.6, attack = 0.01, tone_gain = 0.45, tone_wave = .Triangle, tone_hz = {520, 180}, tone_decay = 2.5, spread = 0.02}

sound_init :: proc(e: ^ve.Engine) {
    heard = {}
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "jab", .Swing, variants = 3, gain = 0.35, gap = 0.05)
    ve.game_sfx_add(&sfx, "heavy", .Swing, variants = 2, gain = 0.6, gap = 0.08)
    ve.game_sfx_add_recipe(&sfx, "lunge", LUNGE_WHOOSH, variants = 2, gain = 0.55, gap = 0.12)
    ve.game_sfx_add_recipe(&sfx, "launcher", LAUNCH_RISE, variants = 2, gain = 0.5, gap = 0.12)
    ve.game_sfx_add(&sfx, "cancel", .Power_Up, variants = 1, gain = 0.35, gap = 0.2)
    ve.game_sfx_add(&sfx, "hit", .Hit, variants = 3, gain = 0.65, gap = 0.04)
    ve.game_sfx_add(&sfx, "hurt", .Hurt, variants = 2, gain = 0.6, gap = 0.12)
    ve.game_sfx_add_recipe(&sfx, "block", BLOCK_CLACK, variants = 3, gain = 0.5, gap = 0.05)
    ve.game_sfx_add_recipe(&sfx, "jump", JUMP_HOP, variants = 2, gain = 0.4, gap = 0.06)
    ve.game_sfx_add_recipe(&sfx, "land", LAND_THUD, variants = 2, gain = 0.4, gap = 0.06)
    ve.game_sfx_add(&sfx, "knockdown", .Death, variants = 2, gain = 0.65, gap = 0.2)
    ve.game_sfx_add(&sfx, "ko", .Explosion, variants = 1, gain = 0.6, gap = 0.5)
    ve.game_sfx_add(&sfx, "round_won", .Power_Up, variants = 1, gain = 0.7, gap = 0.5, bus = .Ui)
    ve.game_sfx_add_recipe(&sfx, "round_lost", ROUND_LOST, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "fight", .Beep, variants = 1, gain = 0.6, gap = 0.3, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 8, bpm = 132, gain = 0.28)
}

// After each match_step of the local window.
sound_step :: proc(m: ^Match, dt: f32) {
    h := &heard
    if !h.ready || m.frame < h.frame { // first step or a new match (R)
        h^ = {ready = true, frame = m.frame, m = m^}
        ve.game_sfx_play(&sfx, "fight")
        ve.game_sfx_step(&sfx, dt)
        return
    }
    o := &h.m
    for p in 0 ..< 2 {
        f, was := &m.f[p], &o.f[p]
        loud: f32 = p == 0 ? 1 : 0.8 // player 1 a little in front
        // a move starts (a cancel restarts the move without leaving Startup)
        if f.state == .Startup && (was.state != .Startup || f.move != was.move) {
            switch Move(max(f.move, 0)) {
            case .Jab, .Air_Kick: ve.game_sfx_play(&sfx, "jab", loud)
            case .Heavy, .Sweep: ve.game_sfx_play(&sfx, "heavy", loud)
            case .Lunge: ve.game_sfx_play(&sfx, "lunge", loud)
            case .Rising: ve.game_sfx_play(&sfx, "launcher", loud)
            }
        }
        if m.cancels[p] > o.cancels[p] { ve.game_sfx_play(&sfx, "cancel", loud) }
        if m.hits[p] > o.hits[p] {
            ve.game_sfx_play(&sfx, "hit", loud)
            if p == 1 { ve.game_sfx_play(&sfx, "hurt") } // the CPU / player 2 hit player 1
        }
        if m.blocks[p] > o.blocks[p] { ve.game_sfx_play(&sfx, "block", loud) }
        if m.jumps[p] > o.jumps[p] { ve.game_sfx_play(&sfx, "jump", loud) }
        if m.knockdowns[p] > o.knockdowns[p] { ve.game_sfx_play(&sfx, "knockdown", loud) } else if was.airborne && !f.airborne && m.round == o.round { ve.game_sfx_play(&sfx, "land", loud) }
    }
    if m.ko_wait > 0 && o.ko_wait == 0 {
        ve.game_sfx_play(&sfx, "ko")
        if m.wins[0] > o.wins[0] { ve.game_sfx_play(&sfx, "round_won") } else if m.wins[1] > o.wins[1] { ve.game_sfx_play(&sfx, "round_lost") }
    }
    if m.round > o.round { ve.game_sfx_play(&sfx, "fight") }
    h.frame = m.frame
    h.m = m^
    ve.game_sfx_step(&sfx, dt)
}
