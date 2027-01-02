package colony

// Sound (engine game_sfx.odin) and the weather beds (env_weather.odin):
// generated effects for what each frame did (World.events), a slow drone,
// and rain and wind loops on the Ambience bus whose volumes follow the
// weather mix (quieter on the result and menu screens). sound_init once the
// window is up, sound_step after each frame; headless runs and shots never
// call them. The Settings page sets the volumes on sfx.mixer.

import ve "voidengine:core"

sfx: ve.Game_Sfx
beds: ve.Env_Audio_Beds

sound_init :: proc(e: ^ve.Engine) {
    if !ve.game_sfx_init(&sfx, &e.audio) { return }
    ve.game_sfx_add(&sfx, "chop", .Hit, variants = 3, gain = 0.3, gap = 0.08)
    ve.game_sfx_add(&sfx, "mine", .Hit, variants = 2, gain = 0.35, gap = 0.08)
    ve.game_sfx_add(&sfx, "gather", .Pickup, variants = 2, gain = 0.22, gap = 0.08)
    ve.game_sfx_add(&sfx, "harvest", .Pickup, variants = 2, gain = 0.3, gap = 0.08)
    ve.game_sfx_add(&sfx, "sow", .Swing, variants = 2, gain = 0.2, gap = 0.08)
    ve.game_sfx_add(&sfx, "build", .Power_Up, variants = 1, gain = 0.35, gap = 0.2)
    ve.game_sfx_add(&sfx, "eat", .Pickup, variants = 1, gain = 0.18, gap = 0.2)
    ve.game_sfx_add(&sfx, "order", .Click, variants = 2, gain = 0.3, gap = 0.03, bus = .Ui)
    ve.game_sfx_add(&sfx, "deny", .Beep, variants = 1, gain = 0.2, gap = 0.15, bus = .Ui)
    ve.game_sfx_add(&sfx, "death", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "dawn", .Power_Up, variants = 1, gain = 0.25, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "thunder", .Explosion, variants = 2, gain = 0.5, gap = 0.5, bus = .Ambience)
    ve.game_sfx_add(&sfx, "won", .Power_Up, variants = 1, gain = 0.7, gap = 1, bus = .Ui)
    ve.game_sfx_add(&sfx, "lost", .Death, variants = 1, gain = 0.6, gap = 1)
    ve.game_sfx_add(&sfx, "click", .Click, variants = 2, gain = 0.45, bus = .Ui)
    ve.game_sfx_music(&sfx, .Modal_Drone, seed = 57, bpm = 60, gain = 0.2)
    beds = ve.env_audio_beds_start(&e.audio, &sfx.mixer, 9)
}

sound_shutdown :: proc() { beds = {} }

sound_step :: proc(w: ^World, fr: Frame_Result, dt: f32, playing: bool) {
    if fr.click { ve.game_sfx_play(&sfx, "click") }
    names := [Event]string{.Chop = "chop", .Mine = "mine", .Gather = "gather", .Harvest = "harvest", .Sow = "sow", .Build = "build", .Eat = "eat", .Order = "order", .Deny = "deny", .Death = "death", .Dawn = "dawn", .Won = "won", .Lost = "lost", .Thunder = "thunder"}
    for e in Event { if e in w.events { ve.game_sfx_play(&sfx, names[e]) } }
    w.events = {}
    ve.env_audio_beds_update(&beds, &sfx.mixer, w.env.weather.mix, dt, playing ? 0 : 0.7)
    ve.game_sfx_step(&sfx, dt)
}
