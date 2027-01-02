package voidengine

import "core:math"
import "core:math/linalg"
import MIX "vendor:sdl2/mixer"

// ============================================================================
// Positional audio: distance attenuation and stereo pan for a sound source
// relative to a listener (the camera, or the player in 2D). Pure math first
// (audio_spatialize, tested headless), then thin SDL_mixer wrappers that
// apply the result to a channel (volume + equal-power panning).
//
// Attenuation is the inverse-distance-clamped model (as in OpenAL):
//   d <= min_distance          -> 1
//   min < d < max_distance     -> min / (min + rolloff * (d - min))
//   d >= max_distance          -> 0 (out of earshot; the last 10% fades out
//                                    so sources do not pop at the edge)
// 2D games pass positions with z = 0 and the default listener (facing -Z,
// right = +X) so pan follows screen x.
// ============================================================================

Audio_Listener :: struct {
    position: [3]f32,
    forward:  [3]f32, // facing direction (need not be normalised)
    up:       [3]f32,
}

Audio_Falloff :: struct {
    min_distance: f32, // full volume inside this radius (metres / world units)
    max_distance: f32, // silent beyond this (the "within earshot" radius)
    rolloff:      f32, // 1 = physical inverse distance, lower = carries further
    pan_width:    f32, // 0..1: how far sources pan (1 = hard left/right at 90 deg)
}

Audio_Spatial :: struct {
    distance: f32,
    gain:     f32, // 0..1
    pan:      f32, // -1 left .. +1 right
    left:     f32, // equal-power channel gains (left^2 + right^2 = 1), before gain
    right:    f32,
    audible:  bool, // within earshot (gain > 0)
}

AUDIO_FALLOFF_DEFAULT :: Audio_Falloff{min_distance = 2, max_distance = 40, rolloff = 1, pan_width = 0.8}

audio_listener_default :: proc "contextless" (position: [3]f32 = {}) -> Audio_Listener {
    return {position = position, forward = {0, 0, -1}, up = {0, 1, 0}}
}

// Listener from a 3D camera: position and facing.
audio_listener_from_camera :: proc "contextless" (cam: ^R3D_Camera) -> Audio_Listener {
    _, up, forward := r3d_camera_basis(cam)
    return {position = cam.position, forward = forward, up = up}
}

audio_attenuation :: proc (distance: f32, f: Audio_Falloff) -> f32 {
    lo := max(f.min_distance, 1e-4)
    hi := max(f.max_distance, lo)
    d := max(distance, 0)
    if d <= lo { return 1 }
    if d >= hi { return 0 }
    g := lo / (lo + max(f.rolloff, 0) * (d - lo))
    // fade the last 10% of the range to zero
    edge := hi - 0.1 * (hi - lo)
    if d > edge { g *= (hi - d) / max(hi - edge, 1e-6) }
    return clamp(g, 0, 1)
}

audio_spatialize :: proc (l: Audio_Listener, source: [3]f32, f: Audio_Falloff = AUDIO_FALLOFF_DEFAULT) -> (s: Audio_Spatial) {
    to := source - l.position
    s.distance = linalg.length(to)
    s.gain = audio_attenuation(s.distance, f)
    s.audible = s.gain > 0
    fwd := linalg.length(l.forward) > 1e-6 ? linalg.normalize(l.forward) : [3]f32{0, 0, -1}
    up := linalg.length(l.up) > 1e-6 ? linalg.normalize(l.up) : [3]f32{0, 1, 0}
    right := linalg.cross(fwd, up)
    if linalg.length(right) < 1e-6 { right = {1, 0, 0} } else { right = linalg.normalize(right) }
    if s.distance > 1e-4 {
        s.pan = clamp(linalg.dot(to / s.distance, right) * clamp(f.pan_width, 0, 1), -1, 1)
        // inside the full-volume radius the image widens toward the centre
        s.pan *= clamp(s.distance / max(f.min_distance, 1e-4), 0, 1)
    }
    a := (s.pan + 1) * (math.PI / 4)
    s.left = math.cos(a)
    s.right = math.sin(a)
    return
}

// Play a sound at a world position; returns the mixer channel (-1 when not
// played: no audio, unknown sound or out of earshot).
audio_play_sound_at :: proc(audio: ^AudioEngine, name: string, listener: Audio_Listener, position: [3]f32, falloff: Audio_Falloff = AUDIO_FALLOFF_DEFAULT) -> i32 {
    if audio == nil || !audio.initialized { return -1 }
    s := audio_spatialize(listener, position, falloff)
    if !s.audible { return -1 }
    chunk, ok := audio.sounds[name]
    if !ok { return -1 }
    ch := MIX.PlayChannel(-1, chunk, 0)
    if ch < 0 { return -1 }
    audio_apply_spatial(audio, ch, s)
    return ch
}

// Re-apply volume and pan to a playing channel (moving source or listener).
audio_update_channel_at :: proc(audio: ^AudioEngine, channel: i32, listener: Audio_Listener, position: [3]f32, falloff: Audio_Falloff = AUDIO_FALLOFF_DEFAULT) {
    if audio == nil || !audio.initialized || channel < 0 { return }
    audio_apply_spatial(audio, channel, audio_spatialize(listener, position, falloff))
}

@(private="file")
audio_apply_spatial :: proc(audio: ^AudioEngine, channel: i32, s: Audio_Spatial) {
    MIX.Volume(channel, i32(clamp(s.gain * audio.sfx_volume, 0, 1) * 128))
    // SDL_mixer panning is per-channel 0..255; normalise so the louder side is 255
    m := max(s.left, s.right, 1e-6)
    MIX.SetPanning(channel, u8(clamp(s.left / m, 0, 1) * 255), u8(clamp(s.right / m, 0, 1) * 255))
}
