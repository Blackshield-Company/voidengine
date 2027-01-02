package metroidvania

// Sound (engine game_sfx.odin): generated effects for what the simulation
// reports each step (Sim.events) plus footsteps, the map and quick save /
// load, and a modal drone music loop. Two hooks: sound_init once the window is
// up, sound_step after each simulation step in game_update. Headless runs and
// shots never call them; without an audio device they do nothing. A settings
// page sets the volumes on sfx.mixer (ve.game_settings_apply_audio).

import ve "voidengine:core"

sfx: ve.Game_Sfx

// What sound_step saw last step.
Sound_Seen :: struct {
    big_map: bool,
}

heard: Sound_Seen

JUMP_CHIRP :: ve.Audio_Sfx_Recipe{length = 0.14, attack = 0.003, tone_gain = 0.4, tone_wave = .Triangle, tone_hz = {260, 620}, tone_decay = 10,
    noise_gain = 0.25, noise_hz = {1800, 3000}, noise_q = 0.4, noise_decay = 30, spread = 0.06}
AIR_JUMP_CHIRP :: ve.Audio_Sfx_Recipe{length = 0.18, attack = 0.003, tone_gain = 0.4, tone_wave = .Triangle, tone_hz = {420, 1000}, tone_decay = 9,
    noise_gain = 0.35, noise_hz = {2500, 5000}, noise_q = 0.3, noise_decay = 20, spread = 0.06}
LAND_THUMP :: ve.Audio_Sfx_Recipe{length = 0.14, attack = 0.002, tone_gain = 0.6, tone_wave = .Sine, tone_hz = {120, 60}, tone_decay = 22,
    noise_gain = 0.5, noise_hz = {700, 300}, noise_q = 0.7, noise_decay = 30, spread = 0.1}
FOOTSTEP :: ve.Audio_Sfx_Recipe{length = 0.06, attack = 0.002, tone_gain = 0.2, tone_wave = .Sine, tone_hz = {150, 90}, tone_decay = 40,
    noise_gain = 0.6, noise_hz = {1400, 800}, noise_q = 0.5, noise_decay = 60, spread = 0.15}
DOOR_WHOOSH :: ve.Audio_Sfx_Recipe{length = 0.45, attack = 0.08, tone_gain = 0.2, tone_wave = .Sine, tone_hz = {180, 260}, tone_decay = 3,
    noise_gain = 0.7, noise_hz = {400, 1600}, noise_q = 0.3, noise_decay = 4, spread = 0.05}
BELL :: ve.Audio_Sfx_Recipe{length = 2.2, attack = 0.002, tone_gain = 0.7, tone_wave = .Sine, tone_hz = {392, 390}, tone_decay = 1.6,
    noise_gain = 0.1, noise_hz = {3000, 2000}, noise_q = 0.2, noise_decay = 20, spread = 0.01}

sound_init :: proc(e: ^ve.Engine) {
    heard = {}
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add_recipe(&sfx, "jump", JUMP_CHIRP, variants = 2, gain = 0.45, gap = 0.06)
    ve.game_sfx_add_recipe(&sfx, "air_jump", AIR_JUMP_CHIRP, variants = 2, gain = 0.5, gap = 0.06)
    ve.game_sfx_add_recipe(&sfx, "land", LAND_THUMP, variants = 3, gain = 0.45, gap = 0.08)
    ve.game_sfx_add_recipe(&sfx, "step", FOOTSTEP, variants = 4, gain = 0.25, gap = 0.26)
    ve.game_sfx_add(&sfx, "dash", .Swing, variants = 2, gain = 0.6, gap = 0.1)
    ve.game_sfx_add(&sfx, "wall_break", .Explosion, variants = 1, gain = 0.7, gap = 0.5)
    ve.game_sfx_add(&sfx, "ability", .Power_Up, variants = 1, gain = 0.7, gap = 0.5)
    ve.game_sfx_add(&sfx, "shrine", .Pickup, variants = 1, gain = 0.6, gap = 0.5)
    ve.game_sfx_add_recipe(&sfx, "door", DOOR_WHOOSH, variants = 2, gain = 0.4, gap = 0.3)
    ve.game_sfx_add_recipe(&sfx, "bell", BELL, variants = 1, gain = 0.7, gap = 1)
    ve.game_sfx_add(&sfx, "map", .Click, variants = 2, gain = 0.4, gap = 0.08, bus = .Ui)
    ve.game_sfx_add(&sfx, "save", .Beep, variants = 1, gain = 0.5, gap = 0.2, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 4, bpm = 66, gain = 0.32)
}

sound_step :: proc(g: ^Game, dt: f32) {
    s := &g.sim
    ev := s.events
    if .Jump in ev { ve.game_sfx_play(&sfx, "jump") }
    if .Air_Jump in ev { ve.game_sfx_play(&sfx, "air_jump") }
    if .Dash in ev { ve.game_sfx_play(&sfx, "dash") }
    if .Land in ev { ve.game_sfx_play(&sfx, "land") }
    if .Wall_Break in ev { ve.game_sfx_play(&sfx, "wall_break") }
    if .Pickup in ev { ve.game_sfx_play(&sfx, "shrine"); ve.game_sfx_play(&sfx, "ability") }
    if .Door in ev { ve.game_sfx_play(&sfx, "door") }
    if .Bell in ev { ve.game_sfx_play(&sfx, "bell") }
    // footsteps: on the ground and walking
    if s.state.grounded && abs(s.state.vel.x) > 20 && !ve.room_transition_busy(&s.rt) { ve.game_sfx_play(&sfx, "step") }
    if g.big_map != heard.big_map { ve.game_sfx_play(&sfx, "map") }
    if ve.input_is_key_pressed(&g.e.input, .F5) || ve.input_is_key_pressed(&g.e.input, .F9) { ve.game_sfx_play(&sfx, "save") }
    heard.big_map = g.big_map
    ve.game_sfx_step(&sfx, dt)
}
