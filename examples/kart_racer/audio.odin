package kart_racer

// Sound (engine game_sfx.odin): generated effects for the player's car and
// the race, and a synth music loop; the engines of every car are 3D on the
// audio stream (audio3d.odin). Two hooks: sound_init once the window is
// up, sound_step once a frame after play_frame (it reads Play.events and the
// countdown). Headless runs and shots never call them; without an audio
// device they do nothing. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx

GRAVEL :: ve.Audio_Sfx_Recipe{length = 0.3, attack = 0.02, noise_gain = 1.0, noise_hz = {460, 240}, noise_q = 0.6, noise_decay = 4, spread = 0.1}
TYRES :: ve.Audio_Sfx_Recipe{length = 0.26, attack = 0.01, tone_gain = 0.12, tone_wave = .Triangle, tone_hz = {880, 740}, tone_decay = 5,
    noise_gain = 0.85, noise_hz = {2100, 1500}, noise_q = 0.25, noise_decay = 5, spread = 0.08}

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add_recipe(&sfx, "gravel", GRAVEL, variants = 2, gain = 0.4, gap = 0.25)
    ve.game_sfx_add_recipe(&sfx, "tyres", TYRES, variants = 2, gain = 0.3, gap = 0.22)
    ve.game_sfx_add(&sfx, "bump", .Hit, variants = 3, gain = 0.55, gap = 0.15)
    ve.game_sfx_add(&sfx, "reset", .Swing, variants = 1, gain = 0.5, gap = 0.5)
    ve.game_sfx_add(&sfx, "countdown", .Beep, variants = 1, gain = 0.5, gap = 0.3, bus = .Ui)
    ve.game_sfx_add(&sfx, "go", .Power_Up, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "lap", .Pickup, variants = 1, gain = 0.6, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "finish", .Power_Up, variants = 1, gain = 0.8, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 1, gain = 0.4, gap = 0.04, bus = .Ui)
    ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 9, bpm = 126, gain = 0.26)
    car_audio_init(&car_audio, &e.audio) // audio3d.odin
}

last_count: int
last_cam: [3]f32

sound_step :: proc(g: ^Game, dt: f32) {
    p := &g.p
    r := &p.race
    // a beep on each number of the countdown, a chirp on go
    if p.flow.state == .Countdown && p.countdown != last_count { ve.game_sfx_play(&sfx, "countdown") }
    if g.go_flash > 0.98 { ve.game_sfx_play(&sfx, "go") }
    last_count = p.flow.state == .Countdown ? p.countdown : 0
    if p.flow.state == .Play && r.player >= 0 && !p.menu.open && !p.result.open {
        c := &r.cars[r.player]
        speed := ve.r3d_vehicle_speed(&c.v)
        if abs(c.v.vy) > 3 && speed > 8 { ve.game_sfx_play(&sfx, "tyres") }
    }
    if .Offroad in p.events && ve.r3d_vehicle_speed(&r.cars[max(r.player, 0)].v) > 4 { ve.game_sfx_play(&sfx, "gravel") }
    if .Bump in p.events { ve.game_sfx_play(&sfx, "bump") }
    if .Reset in p.events { ve.game_sfx_play(&sfx, "reset") }
    if .Lap in p.events { ve.game_sfx_play(&sfx, "lap") }
    if .Finish in p.events { ve.game_sfx_play(&sfx, "finish") }
    // the engines: heard from the camera, moving with it
    cam_vel := dt > 0 ? (g.cam_pos - last_cam) / dt : [3]f32{}
    last_cam = g.cam_pos
    car_audio_step(&car_audio, r, ve.audio_listener_from_camera(&g.cam), cam_vel, dt, p.menu.open, &sfx.mixer)
    ve.game_sfx_step(&sfx, dt)
}
