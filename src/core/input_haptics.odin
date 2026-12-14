package voidengine

// Haptics: pad rumble through SDL (GameControllerRumble, with the SDL
// haptic API as a fallback for joysticks that only expose that), scaled by
// the player's settings (haptics on / off and a strength, Game_Settings).
// Every request is also counted (Haptics.count, last_*), so a scripted
// check can see that a hit asked for a rumble without a real pad.
//
//   h := ve.haptics_from_settings(menu.settings)
//   ve.haptics_rumble(&h, &e.input, slot = 0, low = 0.6, high = 0.3, seconds = 0.15)   // a hit
//
// Touch devices (phones) have no rumble through SDL 2 here; that is a gap
// (docs/TOUCH.md).

import SDL "vendor:sdl2"

Haptics :: struct {
    enabled:   bool,
    strength:  f32, // 0..1, multiplies every request
    count:     int, // requests that passed the toggle (sent or not)
    sent:      int, // requests a device took
    last_low:  f32, // the last request after scaling
    last_high: f32,
    last_ms:   u32,
    last_slot: int,
    haptic:    [INPUT_MAX_PADS]^SDL.Haptic, // fallback devices, opened on demand
}

haptics_from_settings :: proc "contextless" (s: Game_Settings) -> Haptics {
    return {enabled = s.haptics, strength = min(max(s.haptics_strength, 0), 1), last_slot = -1}
}

haptics_apply_settings :: proc "contextless" (h: ^Haptics, s: Game_Settings) {
    h.enabled, h.strength = s.haptics, min(max(s.haptics_strength, 0), 1)
}

// Rumble pad slot (low = the heavy motor, high = the light one, 0..1) for
// seconds. False when haptics are off, the strength is 0, or no device took it.
haptics_rumble :: proc(h: ^Haptics, input: ^InputState, slot: int, low, high: f32, seconds: f32) -> bool {
    if !h.enabled || h.strength <= 0 || slot < 0 || slot >= INPUT_MAX_PADS { return false }
    lo := clamp(low * h.strength, 0, 1)
    hi := clamp(high * h.strength, 0, 1)
    ms := u32(max(seconds, 0) * 1000)
    h.count += 1
    h.last_low, h.last_high, h.last_ms, h.last_slot = lo, hi, ms, slot
    p := &input.pads[slot]
    if !p.connected || p.ctrl == nil { return false }
    if SDL.GameControllerRumble(p.ctrl, u16(lo * 65535), u16(hi * 65535), ms) == 0 { h.sent += 1; return true }
    // fallback: the SDL haptic device behind the pad's joystick
    if h.haptic[slot] == nil {
        js := SDL.GameControllerGetJoystick(p.ctrl)
        if js != nil && SDL.JoystickIsHaptic(js) == 1 {
            h.haptic[slot] = SDL.HapticOpenFromJoystick(js)
            if h.haptic[slot] != nil { SDL.HapticRumbleInit(h.haptic[slot]) }
        }
    }
    if h.haptic[slot] != nil && SDL.HapticRumblePlay(h.haptic[slot], max(lo, hi), ms) == 0 { h.sent += 1; return true }
    return false
}

haptics_close :: proc(h: ^Haptics) {
    for &d in h.haptic { if d != nil { SDL.HapticClose(d); d = nil } }
}
