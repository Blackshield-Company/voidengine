package voidengine_test

// Video (video.odin): the codec is lossless across key frames, still parts
// cost almost nothing, damaged files are refused, seeking equals playing
// through, and the picture follows the audio clock to the frame (pause,
// resume, seek, a slow caller dropping frames).

import "core:testing"
import engine "../src/core"

@(private = "file")
video_test_fnv :: proc "contextless" (bytes: []u8) -> u32 {
    h := u32(0x811c9dc5)
    for b in bytes { h = (h ~ u32(b)) * 0x01000193 }
    return h
}

@(private = "file")
W :: 64
@(private = "file")
H :: 48

// A moving square over a still gradient, with frame-dependent noise in one corner.
@(private = "file")
test_frame :: proc(k: int, out: []u8) {
    for y in 0 ..< H {
        for x in 0 ..< W {
            o := (y * W + x) * 4
            out[o + 0] = u8(x * 3)
            out[o + 1] = u8(y * 5)
            out[o + 2] = 90
            out[o + 3] = 255
            if x >= (k * 2) % W && x < (k * 2) % W + 8 && y >= 10 && y < 18 { out[o + 0], out[o + 1], out[o + 2] = 250, 240, 20 }
            if x < 4 && y < 4 { out[o + 1] = u8((k * 37 + x * 11 + y * 7) & 255) }
        }
    }
}

@(private = "file")
make_video :: proc(frames: int, fps: u32, key: int, audio_s: f64) -> []u8 {
    enc: engine.Video_Encoder
    engine.video_encoder_init(&enc, W, H, fps, 1, key)
    defer engine.video_encoder_destroy(&enc)
    buf := make([]u8, W * H * 4)
    defer delete(buf)
    for k in 0 ..< frames {
        test_frame(k, buf)
        engine.video_encoder_frame(&enc, buf)
    }
    if audio_s > 0 {
        pcm := make([]i16, int(audio_s * 44100))
        defer delete(pcm)
        for &s, i in pcm { s = i16((i * 97) % 2000 - 1000) }
        engine.video_encoder_audio(&enc, pcm, 44100)
    }
    return engine.video_encoder_finish(&enc)
}

@(test)
test_video_lossless_and_compact :: proc(t: ^testing.T) {
    data := make_video(40, 30, 16, 0)
    defer delete(data)
    v, err := engine.video_open(data)
    defer engine.video_close(&v)
    testing.expect_value(t, err, engine.Video_Error.None)
    testing.expect_value(t, v.info.frames, 40)
    testing.expect_value(t, v.info.width, W)
    rgb := make([]u8, W * H * 3)
    defer delete(rgb)
    want := make([]u8, W * H * 4)
    defer delete(want)
    exact := 0
    for k in 0 ..< 40 {
        testing.expect(t, engine.video_decode_frame(&v, k, rgb))
        test_frame(k, want)
        same := true
        for i in 0 ..< W * H { for c in 0 ..< 3 { if rgb[i * 3 + c] != want[i * 4 + c] { same = false } } }
        if same { exact += 1 }
    }
    testing.expect_value(t, exact, 40) // every frame, across key frames 0, 16 and 32
    // a delta frame costs a small part of a key frame (most of the picture is still)
    testing.expect(t, v.index[5].size * 4 < v.index[0].size)
    testing.expect(t, len(data) < 40 * W * H * 3 / 4)
}

@(test)
test_video_refuses_damage :: proc(t: ^testing.T) {
    data := make_video(6, 30, 4, 0.1)
    defer delete(data)
    _, err := engine.video_open(data[:20])
    testing.expect_value(t, err, engine.Video_Error.Truncated)
    bad := make([]u8, len(data))
    defer delete(bad)
    copy(bad, data)
    bad[0] = 'X'
    _, err = engine.video_open(bad)
    testing.expect_value(t, err, engine.Video_Error.Bad_Magic)
    copy(bad, data)
    bad[len(bad) / 2] ~= 0x40 // a flipped bit anywhere
    _, err = engine.video_open(bad)
    testing.expect_value(t, err, engine.Video_Error.Bad_Checksum)
    v, ok := engine.video_open(data)
    defer engine.video_close(&v)
    testing.expect_value(t, ok, engine.Video_Error.None)
    testing.expect_value(t, len(v.audio), 4410)
    testing.expect_value(t, v.audio[3], i16((3 * 97) % 2000 - 1000))
    // Nonempty PCM at rate zero is invalid even when the checksum is repaired.
    copy(bad, data)
    for i in 28 ..< 32 { bad[i] = 0 }
    sum := video_test_fnv(bad[:len(bad) - 4])
    for i in 0 ..< 4 { bad[len(bad) - 4 + i] = u8(sum >> uint(i * 8)) }
    _, err = engine.video_open(bad)
    testing.expect_value(t, err, engine.Video_Error.Bad_Size)
    // The encoder normalizes an invalid rate to its default instead of emitting such a file.
    enc: engine.Video_Encoder
    engine.video_encoder_init(&enc, W, H, 30)
    defer engine.video_encoder_destroy(&enc)
    frame := make([]u8, W * H * 4)
    defer delete(frame)
    engine.video_encoder_frame(&enc, frame)
    pcm := []i16{1, 2, 3}
    engine.video_encoder_audio(&enc, pcm, 0)
    valid := engine.video_encoder_finish(&enc)
    defer delete(valid)
    normalized, nerr := engine.video_open(valid)
    defer engine.video_close(&normalized)
    testing.expect(t, nerr == .None && normalized.info.audio_rate == engine.AUDIO_SYNTH_RATE)
}

@(test)
test_video_player_follows_the_audio_clock :: proc(t: ^testing.T) {
    data := make_video(48, 24, 12, 2.0) // 2 s at 24 fps, 2 s of sound
    defer delete(data)
    st: engine.Audio_Stream
    engine.audio_stream_init(&st)
    defer engine.audio_stream_destroy(&st)
    engine.audio_stream_advance(&st, 0.37) // the stream has been running a while
    p: engine.Video_Player
    testing.expect_value(t, engine.video_player_open(&p, data, &st), engine.Video_Error.None)
    defer engine.video_player_destroy(&p)
    engine.video_player_play(&p)
    // 60 Hz updates: the frame shown is always the one for the sound's position
    worst := 0.0
    for _ in 0 ..< 90 {
        engine.audio_stream_advance(&st, 1.0 / 60)
        engine.video_player_update(&p)
        sound := engine.audio_stream_voice_pos(&st, p.voice) / 44100 // seconds of sound played
        frame_t := f64(p.shown) / 24
        testing.expect_value(t, p.shown, int(sound * 24 + 1e-9))
        worst = max(worst, sound - frame_t)
    }
    testing.expect(t, worst < 1.0 / 24)
    testing.expect_value(t, p.dropped, 0)
    // pause: the picture and the sound stop together; resume continues from there
    engine.video_player_pause(&p)
    held := p.shown
    engine.audio_stream_advance(&st, 0.5)
    engine.video_player_update(&p)
    testing.expect_value(t, p.shown, held)
    engine.video_player_play(&p)
    engine.audio_stream_advance(&st, 0.25)
    engine.video_player_update(&p)
    testing.expect_value(t, p.shown, held + 6)
    testing.expect_value(t, p.dropped, 5) // one update after a quarter second: 5 frames passed over
    // seek back: the same pixels as decoding from the start
    engine.video_player_seek(&p, 0.5) // frame 12, a key frame
    engine.audio_stream_advance(&st, 5.0 / 24 + 0.001)
    engine.video_player_update(&p)
    testing.expect_value(t, p.shown, 17)
    v, _ := engine.video_open(data)
    defer engine.video_close(&v)
    rgb := make([]u8, W * H * 3)
    defer delete(rgb)
    for k in 0 ..= 17 { engine.video_decode_frame(&v, k, rgb) }
    same := true
    for i in 0 ..< W * H { for c in 0 ..< 3 { if p.rgba[i * 4 + c] != rgb[i * 3 + c] { same = false } } }
    testing.expect(t, same)
    testing.expect_value(t, p.dropped, 5) // the jump dropped nothing
    // a caller updating 6 times a second: the picture still lands on the sound's frame, the rest are dropped
    for _ in 0 ..< 3 {
        engine.audio_stream_advance(&st, 1.0 / 6)
        engine.video_player_update(&p)
    }
    testing.expect_value(t, p.shown, 29)
    testing.expect_value(t, p.dropped, 5 + 9)
    // to the end: done, the last frame stays
    engine.audio_stream_advance(&st, 2)
    engine.video_player_update(&p)
    testing.expect(t, p.done)
    testing.expect_value(t, p.shown, 47)
}
