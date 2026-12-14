package farm

// Sound (engine game_sfx.odin) and the weather beds (env_weather.odin):
// generated effects for what each frame did (World.events), a calm drone,
// and rain and wind loops on the Ambience bus whose volumes follow the
// weather mix (quieter indoors: on the result and menu screens). sound_init
// once the window is up, sound_step after each frame; headless runs and
// shots never call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx
beds: ve.Env_Audio_Beds

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "step", .Click, variants = 2, gain = 0.12, gap = 0.08)
    ve.game_sfx_add(&sfx, "till", .Hit, variants = 2, gain = 0.35, gap = 0.05)
    ve.game_sfx_add(&sfx, "plant", .Pickup, variants = 2, gain = 0.25, gap = 0.05)
    ve.game_sfx_add(&sfx, "water", .Swing, variants = 2, gain = 0.3, gap = 0.05)
    ve.game_sfx_add(&sfx, "harvest", .Pickup, variants = 3, gain = 0.45, gap = 0.05)
    ve.game_sfx_add(&sfx, "coin", .Pickup, variants = 1, gain = 0.4, gap = 0.05, bus = .Ui)
    ve.game_sfx_add(&sfx, "sleep", .Power_Up, variants = 1, gain = 0.4, gap = 0.5, bus = .Ui)
    ve.game_sfx_add(&sfx, "deny", .Hurt, variants = 1, gain = 0.25, gap = 0.2)
    ve.game_sfx_add(&sfx, "thunder", .Explosion, variants = 2, gain = 0.5, gap = 0.5, bus = .Ambience)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 33, bpm = 66, gain = 0.2)
    beds = ve.env_audio_beds_start(&e.audio, &sfx.mixer, 5)
}

sound_shutdown :: proc() { beds = {} }

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32, playing: bool) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    ev := w.events
    if .Step in ev { ve.game_sfx_play(&sfx, "step") }
    if .Till in ev || .Clear in ev { ve.game_sfx_play(&sfx, "till") }
    if .Plant in ev { ve.game_sfx_play(&sfx, "plant") }
    if .Water in ev || .Refill in ev { ve.game_sfx_play(&sfx, "water") }
    if .Harvest in ev { ve.game_sfx_play(&sfx, "harvest") }
    if .Buy in ev || .Ship in ev { ve.game_sfx_play(&sfx, "coin") }
    if .Sleep in ev || .Passed_Out in ev { ve.game_sfx_play(&sfx, "sleep") }
    if .Deny in ev { ve.game_sfx_play(&sfx, "deny") }
    if .Thunder in ev { ve.game_sfx_play(&sfx, "thunder") }
    if .Won in ev { ve.game_sfx_play(&sfx, "won") }
    if .Lost in ev { ve.game_sfx_play(&sfx, "lost") }
    w.events = {}
    ve.env_audio_beds_update(&beds, &sfx.mixer, w.env.weather.mix, dt, playing ? 0 : 0.7)
    ve.game_sfx_step(&sfx, dt)
}
