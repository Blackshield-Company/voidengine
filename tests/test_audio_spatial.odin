package voidengine_test

import "core:math"
import "core:testing"
import engine "../src/core"

@(test)
test_audio_attenuation_curve :: proc(t: ^testing.T) {
    f := engine.AUDIO_FALLOFF_DEFAULT
    testing.expect(t, engine.audio_attenuation(0, f) == 1)
    testing.expect(t, engine.audio_attenuation(f.min_distance, f) == 1)
    testing.expect(t, engine.audio_attenuation(f.max_distance, f) == 0)
    testing.expect(t, engine.audio_attenuation(f.max_distance * 3, f) == 0)
    // inverse distance: twice the min distance -> half volume (rolloff 1)
    testing.expect(t, abs(engine.audio_attenuation(2 * f.min_distance, f) - 0.5) < 1e-5)
    prev := f32(2)
    for d := f32(0); d <= f.max_distance + 1; d += 0.25 {
        g := engine.audio_attenuation(d, f)
        testing.expectf(t, g <= prev + 1e-6 && g >= 0 && g <= 1, "not monotonic at %v: %v after %v", d, g, prev)
        prev = g
    }
    // lower rolloff carries further
    soft := f
    soft.rolloff = 0.5
    testing.expect(t, engine.audio_attenuation(10, soft) > engine.audio_attenuation(10, f))
}

@(test)
test_audio_pan_follows_listener_orientation :: proc(t: ^testing.T) {
    l := engine.audio_listener_default({0, 0, 0})
    f := engine.AUDIO_FALLOFF_DEFAULT
    f.pan_width = 1
    right := engine.audio_spatialize(l, {10, 0, 0}, f)
    left := engine.audio_spatialize(l, {-10, 0, 0}, f)
    front := engine.audio_spatialize(l, {0, 0, -10}, f)
    behind := engine.audio_spatialize(l, {0, 0, 10}, f)
    testing.expect(t, abs(right.pan - 1) < 1e-5 && abs(left.pan + 1) < 1e-5)
    testing.expect(t, abs(front.pan) < 1e-5 && abs(behind.pan) < 1e-5)
    testing.expect(t, right.right > 0.999 && right.left < 1e-3)
    for s in ([]engine.Audio_Spatial{right, left, front, behind}) {
        testing.expect(t, abs(s.left * s.left + s.right * s.right - 1) < 1e-5) // equal power
        testing.expect(t, abs(s.gain - engine.audio_attenuation(10, f)) < 1e-6)
    }
    // turn the listener to face +X: the source at +X is now straight ahead
    l.forward = {1, 0, 0}
    ahead := engine.audio_spatialize(l, {10, 0, 0}, f)
    testing.expect(t, abs(ahead.pan) < 1e-5)
    testing.expect(t, engine.audio_spatialize(l, {0, 0, 10}, f).pan > 0.99) // +Z is now on the right
    // a source on top of the listener is centred and full volume
    on := engine.audio_spatialize(l, l.position, f)
    testing.expect(t, on.pan == 0 && on.gain == 1)
}

@(test)
test_audio_earshot_and_camera_listener :: proc(t: ^testing.T) {
    cam: engine.R3D_Camera
    cam.position = {5, 2, 5}
    cam.yaw = math.PI / 2 // looking down +X
    cam.fov_y = 1
    l := engine.audio_listener_from_camera(&cam)
    f := engine.AUDIO_FALLOFF_DEFAULT
    near := engine.audio_spatialize(l, {12, 2, 5}, f)
    far := engine.audio_spatialize(l, {5 + f.max_distance + 1, 2, 5}, f)
    testing.expect(t, near.audible && near.gain > 0 && abs(near.pan) < 1e-4)
    testing.expect(t, !far.audible && far.gain == 0)
    // right of a camera facing +X is +Z
    testing.expect(t, engine.audio_spatialize(l, {5, 2, 15}, f).pan > 0.5)
}
