package voidengine

// Sound for a game in a few lines: generated effects (audio_sfx_gen.odin, no
// files to ship or license) with a few variants each, played through an
// Audio_Mixer on the right bus, with a per-sound minimum gap so rapid events
// (a machine gun, ten hits in one step) do not stack into one loud burst, and
// an optional generated music loop.
//
//   sfx: ve.Game_Sfx
//   ve.game_sfx_init(&sfx, &e.audio)                       // after engine_init
//   ve.game_sfx_add(&sfx, "shot", .Shot, variants = 3, gain = 0.5, gap = 0.05)
//   ve.game_sfx_music(&sfx, .Synth_Pulse, seed = 3, bpm = 112, gain = 0.35)
//   ve.game_sfx_play(&sfx, "shot")                         // from what the sim reports
//   ve.game_sfx_step(&sfx, dt)                             // once a frame
//
// Without an audio device (headless runs, shots) every call is a no-op. Games
// with a settings page point it at sfx.mixer (game_settings_apply_audio).

import "core:fmt"

Game_Sfx_Def :: struct {
    name:     string,
    variants: int,
    gain:     f32,
    gap:      f32, // seconds between two plays of this sound (0: none)
    bus:      Audio_Bus,
    wait:     f32, // time until it may play again
    next:     int, // next variant
}

Game_Sfx :: struct {
    audio:   ^AudioEngine,
    mixer:   Audio_Mixer,
    defs:    [dynamic]Game_Sfx_Def, // as many sounds as the game adds
    music:   string,
}

// Ready when an audio device is open (false headless: the rest no-ops).
game_sfx_init :: proc(s: ^Game_Sfx, audio: ^AudioEngine) -> bool {
    game_sfx_destroy(s)
    s.mixer = audio_mixer_make()
    if audio == nil || !audio.initialized { return false }
    s.audio = audio
    return true
}

// Forgets the sounds (the audio engine frees what was synthesised). Optional: a
// game that keeps its kit until it quits need not call it.
game_sfx_destroy :: proc(s: ^Game_Sfx) {
    delete(s.defs)
    s^ = {}
}

@(private = "file")
game_sfx_find :: proc(s: ^Game_Sfx, name: string) -> ^Game_Sfx_Def {
    for &d in s.defs { if d.name == name { return &d } }
    return nil
}

@(private = "file")
game_sfx_define :: proc(s: ^Game_Sfx, name: string, variants: int, gain, gap: f32, bus: Audio_Bus) -> bool {
    def := Game_Sfx_Def{name = name, variants = max(variants, 1), gain = gain, gap = gap, bus = bus}
    if d := game_sfx_find(s, name); d != nil { d^ = def } else { append(&s.defs, def) }
    return true
}

// A generated effect of `kind` as `variants` sounds (name_0, name_1, ...).
game_sfx_add :: proc(s: ^Game_Sfx, name: string, kind: Audio_Sfx_Kind, variants := 2, gain: f32 = 1, gap: f32 = 0.03, bus := Audio_Bus.Sfx) -> bool {
    if s.audio == nil { return false }
    if audio_sfx_register(s.audio, name, kind, max(variants, 1)) == 0 { return false }
    return game_sfx_define(s, name, variants, gain, gap, bus)
}

// The same from a recipe (Audio_Sfx_Recipe: tone + noise).
game_sfx_add_recipe :: proc(s: ^Game_Sfx, name: string, recipe: Audio_Sfx_Recipe, variants := 2, gain: f32 = 1, gap: f32 = 0.03, bus := Audio_Bus.Sfx) -> bool {
    if s.audio == nil { return false }
    if audio_sfx_register_recipe(s.audio, name, recipe, max(variants, 1)) == 0 { return false }
    return game_sfx_define(s, name, variants, gain, gap, bus)
}

// Start a generated music loop on the Music bus (replaces the current one).
game_sfx_music :: proc(s: ^Game_Sfx, style: Audio_Music_Style, seed: u32 = 1, bpm: f32 = 72, bars := 8, gain: f32 = 0.4, fade_ms: i32 = 1500) -> bool {
    if s.audio == nil { return false }
    name := "game_sfx_music"
    if !audio_music_register_style(s.audio, name, style, seed, bpm, bars) { return false }
    s.music = name
    return audio_mixer_music(s.audio, &s.mixer, name, gain, fade_ms)
}

// Play one variant of a sound (round robin) unless it played less than its
// gap ago. gain multiplies the sound's own gain. Returns the channel or -1.
game_sfx_play :: proc(s: ^Game_Sfx, name: string, gain: f32 = 1) -> i32 {
    if s.audio == nil { return -1 }
    d := game_sfx_find(s, name)
    if d == nil || d.wait > 0 { return -1 }
    v := d.next % d.variants
    d.next += 1
    d.wait = d.gap
    return audio_mixer_play(s.audio, &s.mixer, fmt.tprintf("%s_%d", d.name, v), d.bus, clamp(d.gain * gain, 0, 1))
}

// Once a frame: gaps count down, ducks advance, channel volumes follow the mixer.
game_sfx_step :: proc(s: ^Game_Sfx, dt: f32) {
    for &d in s.defs { d.wait = max(d.wait - dt, 0) }
    audio_mixer_step(&s.mixer, dt)
    if s.audio != nil { audio_mixer_apply(s.audio, &s.mixer) }
}
