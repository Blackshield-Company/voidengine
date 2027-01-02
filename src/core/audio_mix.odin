package voidengine

// ============================================================================
// audio_mix — buses, ducking and tracked channels over SDL_mixer.
//
// Every sound plays on a bus (Music, Sfx, Ui, Ambience, Voice). A channel's
// volume is master * bus * (1 - duck) * its own gain (* distance gain for
// positional sounds), recomputed by audio_mixer_apply each frame, so moving a
// settings slider or ducking the music under a voice line takes effect on
// sounds already playing. Music is a looping chunk on a reserved channel
// (crossfades work, unlike SDL_mixer's single music stream).
//
//   m := ve.audio_mixer_make()
//   ve.audio_mixer_music(&e.audio, &m, "theme", 0.8, fade_ms = 1500)
//   ve.audio_mixer_play(&e.audio, &m, "pickup_0", .Ui)
//   ve.audio_mixer_play_at(&e.audio, &m, "hit_1", .Sfx, listener, foe_pos)
//   ve.audio_mixer_duck(&m, .Music, 0.6, 1.0)      // a voice line: music to 40 % for 1 s
//   each frame: ve.audio_mixer_step(&m, dt); ve.audio_mixer_apply(&e.audio, &m)
//
// The gain maths (buses, ducks) is pure and tested; only _apply, _play* and
// _music touch the device.
// ============================================================================

import MIX "vendor:sdl2/mixer"

Audio_Bus :: enum u8 { Music, Sfx, Ui, Ambience, Voice }

AUDIO_MIX_CHANNELS :: 16  // matches audio_init's MIX.AllocateChannels
AUDIO_MUSIC_CHANNEL :: i32(0) // reserved (MIX.ReserveChannels) for audio_mixer_music; one-shots use 1..15

Audio_Duck :: struct {
    amount:  f32, // attenuation at full duck (0..1)
    attack:  f32, // seconds to reach it
    hold:    f32, // seconds left at full duck
    release: f32, // seconds to come back
    level:   f32, // current attenuation (0..1)
}

Audio_Mix_Channel :: struct {
    active:  bool,
    bus:     Audio_Bus,
    gain:    f32, // the sound's own gain
    spatial: f32, // distance gain (1 for non-positional)
}

Audio_Mixer :: struct {
    master:   f32,
    bus:      [Audio_Bus]f32,
    muted:    [Audio_Bus]bool,
    duck:     [Audio_Bus]Audio_Duck,
    channels: [AUDIO_MIX_CHANNELS]Audio_Mix_Channel,
    music:    string, // name of the sound on AUDIO_MUSIC_CHANNEL ("" = none)
}

audio_mixer_make :: proc() -> (m: Audio_Mixer) {
    m.master = 1
    for &b in m.bus { b = 1 }
    return
}

// Effective gain of a bus right now (master, bus volume, mute, duck).
audio_mixer_bus_gain :: proc(m: ^Audio_Mixer, bus: Audio_Bus) -> f32 {
    if m.muted[bus] { return 0 }
    return clamp(m.master, 0, 1) * clamp(m.bus[bus], 0, 1) * (1 - clamp(m.duck[bus].level, 0, 1))
}

// Duck a bus by `amount` (0..1) for `hold` seconds, ramping in over `attack`
// and back out over `release`. A deeper or longer duck extends the current one.
audio_mixer_duck :: proc(m: ^Audio_Mixer, bus: Audio_Bus, amount, hold: f32, attack: f32 = 0.08, release: f32 = 0.5) {
    d := &m.duck[bus]
    a := clamp(amount, 0, 1)
    d.amount = d.hold > 0 || d.level > 0 ? max(d.amount, a) : a
    d.hold = max(d.hold, hold)
    d.attack = max(attack, 1e-3)
    d.release = max(release, 1e-3)
}

// Advance ducks (pure).
audio_mixer_step :: proc(m: ^Audio_Mixer, dt: f32) {
    for &d in m.duck {
        if d.hold > 0 {
            d.level = min(d.level + dt * d.amount / d.attack, d.amount)
            if d.level >= d.amount { d.hold = max(d.hold - dt, 0) }
        } else if d.level > 0 {
            d.level = max(d.level - dt * max(d.amount, 1e-3) / d.release, 0)
            if d.level == 0 { d.amount = 0 }
        }
    }
}

// Volume (0..1) a tracked channel should have now.
audio_mixer_channel_gain :: proc(m: ^Audio_Mixer, ch: int) -> f32 {
    c := m.channels[ch]
    if !c.active { return 0 }
    return clamp(audio_mixer_bus_gain(m, c.bus) * c.gain * c.spatial, 0, 1)
}

// Push every tracked channel's volume to the device and forget channels that
// finished.
audio_mixer_apply :: proc(audio: ^AudioEngine, m: ^Audio_Mixer) {
    if audio == nil || !audio.initialized { return }
    for &c, i in m.channels {
        if !c.active { continue }
        if MIX.Playing(i32(i)) == 0 {
            c.active = false
            if i32(i) == AUDIO_MUSIC_CHANNEL { m.music = "" }
            continue
        }
        MIX.Volume(i32(i), i32(audio_mixer_channel_gain(m, i) * 128))
    }
}

@(private="file")
mix_start :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, name: string, bus: Audio_Bus, gain, spatial: f32, loops: i32, channel: i32 = -1) -> i32 {
    if audio == nil || !audio.initialized { return -1 }
    chunk, ok := audio.sounds[name]
    if !ok { return -1 }
    // one-shots never take the music channel
    ch := channel
    if ch < 0 {
        for i in AUDIO_MUSIC_CHANNEL + 1 ..< AUDIO_MIX_CHANNELS {
            if MIX.Playing(i) == 0 { ch = i; break }
        }
        if ch < 0 { return -1 } // all busy: drop rather than cut a playing sound
    }
    m.channels[ch] = {active = true, bus = bus, gain = gain, spatial = spatial}
    MIX.Volume(ch, i32(audio_mixer_channel_gain(m, int(ch)) * 128))
    MIX.SetPanning(ch, 255, 255)
    return MIX.PlayChannel(ch, chunk, loops)
}

// Play a loaded sound on a bus. Returns the channel or -1.
audio_mixer_play :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, name: string, bus: Audio_Bus = .Sfx, gain: f32 = 1, loops: i32 = 0) -> i32 {
    return mix_start(audio, m, name, bus, gain, 1, loops)
}

// Play at a world position (distance gain and pan from audio_spatial.odin).
// -1 when out of earshot.
audio_mixer_play_at :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, name: string, bus: Audio_Bus, listener: Audio_Listener, position: [3]f32, falloff: Audio_Falloff = AUDIO_FALLOFF_DEFAULT, gain: f32 = 1) -> i32 {
    s := audio_spatialize(listener, position, falloff)
    if !s.audible { return -1 }
    ch := mix_start(audio, m, name, bus, gain, s.gain, 0)
    if ch >= 0 {
        mx := max(s.left, s.right, 1e-6)
        MIX.SetPanning(ch, u8(clamp(s.left / mx, 0, 1) * 255), u8(clamp(s.right / mx, 0, 1) * 255))
    }
    return ch
}

// Loop a sound as music on the reserved channel, fading in; replaces the
// current track (fade it out first with audio_mixer_music_stop for a gap-free
// change, or just call this for a cut).
audio_mixer_music :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, name: string, gain: f32 = 1, fade_ms: i32 = 0) -> bool {
    if audio == nil || !audio.initialized { return false }
    chunk, ok := audio.sounds[name]
    if !ok { return false }
    MIX.ReserveChannels(1) // keep audio_play_sound(-1) off the music channel
    MIX.HaltChannel(AUDIO_MUSIC_CHANNEL)
    m.channels[AUDIO_MUSIC_CHANNEL] = {active = true, bus = .Music, gain = gain, spatial = 1}
    MIX.Volume(AUDIO_MUSIC_CHANNEL, i32(audio_mixer_channel_gain(m, int(AUDIO_MUSIC_CHANNEL)) * 128))
    MIX.SetPanning(AUDIO_MUSIC_CHANNEL, 255, 255)
    got := fade_ms > 0 ? MIX.FadeInChannelTimed(AUDIO_MUSIC_CHANNEL, chunk, -1, fade_ms, -1) : MIX.PlayChannel(AUDIO_MUSIC_CHANNEL, chunk, -1)
    if got < 0 { m.channels[AUDIO_MUSIC_CHANNEL] = {}; return false }
    m.music = name
    return true
}

audio_mixer_music_stop :: proc(audio: ^AudioEngine, m: ^Audio_Mixer, fade_ms: i32 = 0) {
    if audio == nil || !audio.initialized { return }
    if fade_ms > 0 { MIX.FadeOutChannel(AUDIO_MUSIC_CHANNEL, fade_ms) } else { MIX.HaltChannel(AUDIO_MUSIC_CHANNEL) }
}

// Volumes as settings (master, then each bus, then mutes).
audio_mixer_write :: proc(w: ^Ser_Writer, m: ^Audio_Mixer) {
    ser_write_f32(w, m.master)
    for b in m.bus { ser_write_f32(w, b) }
    for b in m.muted { ser_write_bool(w, b) }
}

audio_mixer_read :: proc(r: ^Ser_Reader, m: ^Audio_Mixer) -> bool {
    master := ser_read_f32(r)
    bus: [Audio_Bus]f32
    muted: [Audio_Bus]bool
    for &b in bus { b = ser_read_f32(r) }
    for &b in muted { b = ser_read_bool(r) }
    if r.err { return false }
    m.master, m.bus, m.muted = clamp(master, 0, 1), bus, muted
    return true
}
