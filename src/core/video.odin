package voidengine

// Video: our own container and codec (".vev"), an encoder, and a player
// whose picture follows the audio stream's clock (audio_stream.odin), so
// sound and picture stay in step with or without a device.
//
//   enc: ve.Video_Encoder
//   ve.video_encoder_init(&enc, 400, 300, 30)             // width, height, frames per second
//   for each frame: ve.video_encoder_frame(&enc, rgba)     // RGBA8, width * height * 4 bytes
//   ve.video_encoder_audio(&enc, pcm, rate)                // mono i16 (optional)
//   data := ve.video_encoder_finish(&enc)                  // the file's bytes (os.write_entire_file to keep it)
//
//   p: ve.Video_Player
//   ve.video_player_open(&p, data, &stream)                // checks the file; the sound becomes a stream source
//   ve.video_player_play(&p)
//   every frame: if ve.video_player_update(&p) { ve.video_player_sdl_texture(&p, renderer, &tex) }
//   p.done: the last frame is showing; video_player_pause / resume / seek
//
// The format (little-endian):
//   header   "VEV1", u32 version (1), u16 width, u16 height, u32 fps_num, u32 fps_den,
//            u32 frames, u32 key_interval, u32 audio_rate, u32 audio_samples
//   index    frames x {u32 offset, u32 size}
//   audio    audio_samples x i16 (mono)
//   frames   each the RGB difference to the frame before (bytes, wrapping), a key
//            frame every key_interval the difference to black, stored as byte runs:
//            c < 128: c + 1 zero bytes; c >= 128: c - 127 bytes follow as they are
//   trailer  u32 FNV-1a of everything before it
// Lossless; still parts of the picture cost almost nothing, so it suits UI
// captures, generated intros and pixel art far better than filmed footage.
// No H.264 / VP9 / AV1 (docs/VIDEO.md).

import "core:mem"
import SDL "vendor:sdl2"

VIDEO_MAGIC :: "VEV1"
VIDEO_VERSION :: 1
VIDEO_HEADER_SIZE :: 4 + 4 + 2 + 2 + 4 * 6

Video_Info :: struct {
    width, height:  int,
    fps_num:        u32,
    fps_den:        u32,
    frames:         int,
    key_interval:   int,
    audio_rate:     int,
    audio_samples:  int,
}

Video_Error :: enum u8 { None, Bad_Magic, Bad_Version, Truncated, Bad_Size, Bad_Checksum, Bad_Frame }

Video_Index :: struct { offset, size: u32 }

// An opened file: info, the index and the sound, pointing into the bytes
// (which the caller keeps alive).
Video :: struct {
    info:  Video_Info,
    data:  []u8,
    index: []Video_Index,
    audio: []i16,
}

video_fps :: proc "contextless" (info: Video_Info) -> f64 { return f64(info.fps_num) / f64(max(info.fps_den, 1)) }

video_duration :: proc "contextless" (info: Video_Info) -> f64 { return f64(info.frames) / max(video_fps(info), 1e-9) }

@(private = "file")
fnv :: proc "contextless" (b: []u8) -> u32 {
    h := u32(0x811c9dc5)
    for x in b { h = (h ~ u32(x)) * 0x01000193 }
    return h
}

@(private = "file")
put_u32 :: proc(out: ^[dynamic]u8, v: u32) { append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)) }

@(private = "file")
put_u16 :: proc(out: ^[dynamic]u8, v: u16) { append(out, u8(v), u8(v >> 8)) }

@(private = "file")
get_u32 :: proc "contextless" (b: []u8, at: int) -> u32 {
    return u32(b[at]) | u32(b[at + 1]) << 8 | u32(b[at + 2]) << 16 | u32(b[at + 3]) << 24
}

@(private = "file")
get_u16 :: proc "contextless" (b: []u8, at: int) -> u16 { return u16(b[at]) | u16(b[at + 1]) << 8 }

// ---------------------------------------------------------------------------
// Encoder
// ---------------------------------------------------------------------------

Video_Encoder :: struct {
    info:   Video_Info,
    chunks: [dynamic][]u8, // the encoded frames
    prev:   []u8,          // the last frame (RGB)
    delta:  []u8,
    audio:  [dynamic]i16,
}

// fps as a fraction (30, 1) or (30000, 1001); key frames every key_interval
// (seeking decodes from the key frame before the target).
video_encoder_init :: proc(enc: ^Video_Encoder, width, height: int, fps_num: u32, fps_den: u32 = 1, key_interval := 30) {
    enc^ = {}
    enc.info = {width = width, height = height, fps_num = max(fps_num, 1), fps_den = max(fps_den, 1), key_interval = max(key_interval, 1)}
    enc.prev = make([]u8, width * height * 3)
    enc.delta = make([]u8, width * height * 3)
}

video_encoder_destroy :: proc(enc: ^Video_Encoder) {
    for c in enc.chunks { delete(c) }
    delete(enc.chunks)
    delete(enc.prev)
    delete(enc.delta)
    delete(enc.audio)
    enc^ = {}
}

// Byte runs of a difference (see the format above).
@(private = "file")
video_runs :: proc(d: []u8, allocator := context.allocator) -> []u8 {
    out := make([dynamic]u8, 0, len(d) / 8 + 16, allocator)
    i := 0
    for i < len(d) {
        if d[i] == 0 {
            n := 0
            for i + n < len(d) && d[i + n] == 0 && n < 128 { n += 1 }
            append(&out, u8(n - 1))
            i += n
            continue
        }
        // literal bytes up to the next run of 3 zeros (shorter zero runs stay inside)
        j := i
        for j < len(d) && j - i < 128 {
            if d[j] == 0 && j + 2 < len(d) && d[j + 1] == 0 && d[j + 2] == 0 { break }
            j += 1
        }
        append(&out, u8(127 + (j - i)))
        append(&out, ..d[i:j])
        i = j
    }
    return out[:]
}

// Add a frame (RGBA8 rows, pitch in bytes; 0 = width * 4).
video_encoder_frame :: proc(enc: ^Video_Encoder, rgba: []u8, pitch := 0) {
    w, h := enc.info.width, enc.info.height
    pitch := pitch > 0 ? pitch : w * 4
    key := enc.info.frames % enc.info.key_interval == 0
    if key { mem.zero_slice(enc.prev) }
    for y in 0 ..< h {
        row := rgba[y * pitch:]
        for x in 0 ..< w {
            o := (y * w + x) * 3
            for c in 0 ..< 3 {
                v := row[x * 4 + c]
                enc.delta[o + c] = v - enc.prev[o + c]
                enc.prev[o + c] = v
            }
        }
    }
    append(&enc.chunks, video_runs(enc.delta))
    enc.info.frames += 1
}

// The sound (mono i16 at rate); replaces any set before. A non-positive rate uses the default.
video_encoder_audio :: proc(enc: ^Video_Encoder, pcm: []i16, rate := AUDIO_SYNTH_RATE) {
    clear(&enc.audio)
    append(&enc.audio, ..pcm)
    enc.info.audio_rate = rate > 0 ? rate : AUDIO_SYNTH_RATE
}

// The file's bytes (allocator's); the encoder can then be destroyed.
video_encoder_finish :: proc(enc: ^Video_Encoder, allocator := context.allocator) -> []u8 {
    out := make([dynamic]u8, 0, 1024, allocator)
    i := enc.info
    append(&out, ..transmute([]u8)string(VIDEO_MAGIC))
    put_u32(&out, VIDEO_VERSION)
    put_u16(&out, u16(i.width))
    put_u16(&out, u16(i.height))
    put_u32(&out, i.fps_num)
    put_u32(&out, i.fps_den)
    put_u32(&out, u32(i.frames))
    put_u32(&out, u32(i.key_interval))
    put_u32(&out, u32(i.audio_rate))
    put_u32(&out, u32(len(enc.audio)))
    at := VIDEO_HEADER_SIZE + 8 * len(enc.chunks) + 2 * len(enc.audio)
    for c in enc.chunks {
        put_u32(&out, u32(at))
        put_u32(&out, u32(len(c)))
        at += len(c)
    }
    for s in enc.audio { put_u16(&out, u16(s)) }
    for c in enc.chunks { append(&out, ..c) }
    put_u32(&out, fnv(out[:]))
    return out[:]
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

// Check and open a file's bytes (kept by the caller). The sound is copied
// out (aligned); free it with video_close.
video_open :: proc(data: []u8) -> (v: Video, err: Video_Error) {
    if len(data) < VIDEO_HEADER_SIZE + 4 { return {}, .Truncated }
    if string(data[:4]) != VIDEO_MAGIC { return {}, .Bad_Magic }
    if get_u32(data, 4) != VIDEO_VERSION { return {}, .Bad_Version }
    if get_u32(data, len(data) - 4) != fnv(data[:len(data) - 4]) { return {}, .Bad_Checksum }
    i := Video_Info{
        width = int(get_u16(data, 8)), height = int(get_u16(data, 10)),
        fps_num = get_u32(data, 12), fps_den = get_u32(data, 16),
        frames = int(get_u32(data, 20)), key_interval = int(get_u32(data, 24)),
        audio_rate = int(get_u32(data, 28)), audio_samples = int(get_u32(data, 32)),
    }
    if i.width == 0 || i.height == 0 || i.fps_num == 0 || i.fps_den == 0 || i.key_interval == 0 || (i.audio_samples > 0 && i.audio_rate <= 0) { return {}, .Bad_Size }
    body := len(data) - 4
    idx_end := VIDEO_HEADER_SIZE + 8 * i.frames
    aud_end := idx_end + 2 * i.audio_samples
    if idx_end > body || aud_end > body { return {}, .Truncated }
    v.info, v.data = i, data
    v.index = make([]Video_Index, i.frames)
    for k in 0 ..< i.frames {
        o := VIDEO_HEADER_SIZE + 8 * k
        v.index[k] = {get_u32(data, o), get_u32(data, o + 4)}
        if int(v.index[k].offset) < aud_end || int(v.index[k].offset) + int(v.index[k].size) > body {
            delete(v.index)
            return {}, .Truncated
        }
    }
    v.audio = make([]i16, i.audio_samples)
    for k in 0 ..< i.audio_samples { v.audio[k] = i16(get_u16(data, idx_end + 2 * k)) }
    return v, .None
}

video_close :: proc(v: ^Video) {
    delete(v.index)
    delete(v.audio)
    v^ = {}
}

// Apply frame k onto rgb (width * height * 3): onto the frame before it, or
// onto anything for a key frame (cleared first). False on a damaged frame.
video_decode_frame :: proc(v: ^Video, k: int, rgb: []u8) -> bool {
    if k < 0 || k >= v.info.frames || len(rgb) < v.info.width * v.info.height * 3 { return false }
    n := v.info.width * v.info.height * 3
    if k % v.info.key_interval == 0 { mem.zero_slice(rgb[:n]) }
    e := v.index[k]
    src := v.data[e.offset:][:e.size]
    o, i := 0, 0
    for i < len(src) {
        c := int(src[i])
        i += 1
        if c < 128 { o += c + 1; continue }
        m := c - 127
        if i + m > len(src) || o + m > n { return false }
        for j in 0 ..< m { rgb[o + j] += src[i + j] }
        o += m
        i += m
    }
    return o == n
}

video_key_before :: proc "contextless" (info: Video_Info, k: int) -> int { return k - k % max(info.key_interval, 1) }

// ---------------------------------------------------------------------------
// Player
// ---------------------------------------------------------------------------

Video_Player :: struct {
    video:     Video,
    st:        ^Audio_Stream,
    src:       int,                // the sound as a stream source (-1: none)
    voice:     Audio_Voice_Handle,
    bus:       Audio_Bus,
    gain:      f32,
    rgb:       []u8,               // the decoded frame
    rgba:      []u8,               // the frame shown (what video_player_sdl_texture uploads)
    decoded:   int,                // the frame in rgb (-1: none)
    shown:     int,                // the frame in rgba (-1: none)
    start:     i64,                // the stream frame the video's time 0 stands for (can be before 0)
    playing:   bool,
    paused_t:  f64,                // the video time while paused / before play
    done:      bool,               // the last frame was reached
    presented: int,                // frames shown
    dropped:   int,                // frames decoded but never shown (the picture caught up with the sound)
    seeks:     int,
    seeking:   bool,               // the next update jumps (no frames count as dropped)
}

// Open a file's bytes on a stream (the bytes stay the caller's). The sound
// is added to the stream as a source ("video_audio").
video_player_open :: proc(p: ^Video_Player, data: []u8, st: ^Audio_Stream, bus := Audio_Bus.Music, gain: f32 = 1) -> Video_Error {
    p^ = {st = st, src = -1, voice = AUDIO_VOICE_NONE, bus = bus, gain = gain, decoded = -1, shown = -1}
    v, err := video_open(data)
    if err != .None { return err }
    p.video = v
    n := v.info.width * v.info.height
    p.rgb = make([]u8, n * 3)
    p.rgba = make([]u8, n * 4)
    if len(v.audio) > 0 && st != nil { p.src = audio_stream_add_source(st, "video_audio", v.audio, v.info.audio_rate) }
    return .None
}

video_player_destroy :: proc(p: ^Video_Player) {
    if p.st != nil && p.voice != AUDIO_VOICE_NONE { audio_stream_stop(p.st, p.voice) }
    video_close(&p.video)
    delete(p.rgb)
    delete(p.rgba)
    p^ = {}
}

// The video's time now (seconds), read from the stream's clock.
video_player_time :: proc(p: ^Video_Player) -> f64 {
    if !p.playing || p.st == nil { return p.paused_t }
    t := audio_stream_time(p.st) - f64(p.start) / f64(max(p.st.rate, 1))
    return clampv(t, 0, video_duration(p.video.info))
}

// The frame for a time.
video_player_frame_at :: proc(p: ^Video_Player, t: f64) -> int {
    k := int(t * video_fps(p.video.info) + 1e-9)
    return clampv(k, 0, max(p.video.info.frames - 1, 0))
}

// Start (or resume) from paused_t: the sound starts on the next mixed sample
// and the picture's time 0 is set from that sample.
video_player_play :: proc(p: ^Video_Player) {
    if p.playing || p.st == nil { return }
    now := audio_stream_now(p.st)
    p.start = i64(now) - i64(p.paused_t * f64(p.st.rate) + 0.5)
    if p.src >= 0 {
        // source frames: the sound's own rate, played at the stream's
        off := p.paused_t * f64(p.video.info.audio_rate)
        if off < f64(p.video.info.audio_samples) {
            p.voice = audio_stream_play(p.st, p.src, {bus = p.bus, gain = p.gain, at = now, offset = off, priority = 20})
        }
    }
    p.playing = true
    p.done = false
}

video_player_pause :: proc(p: ^Video_Player) {
    if !p.playing { return }
    p.paused_t = video_player_time(p)
    if p.voice != AUDIO_VOICE_NONE { audio_stream_stop(p.st, p.voice) }
    p.voice = AUDIO_VOICE_NONE
    p.playing = false
}

// Jump to t seconds (decodes from the key frame before it on the next update).
video_player_seek :: proc(p: ^Video_Player, t: f64) {
    was := p.playing
    video_player_pause(p)
    p.paused_t = clampv(t, 0, video_duration(p.video.info))
    p.seeks += 1
    p.seeking = true
    p.done = false
    if was { video_player_play(p) }
}

// Bring the picture to the sound: decode up to the frame for the clock's
// time (frames passed over count as dropped). True when a new frame shows.
video_player_update :: proc(p: ^Video_Player) -> bool {
    info := p.video.info
    if info.frames == 0 { return false }
    t := video_player_time(p)
    want := video_player_frame_at(p, t)
    if p.playing && t >= video_duration(info) - 1e-9 { p.done = true }
    if want == p.shown { return false }
    if want < p.decoded || p.decoded < 0 || want - p.decoded > info.key_interval {
        // back, first, or far ahead: from the key frame before it
        k := video_key_before(info, want)
        if p.decoded < 0 || want < p.decoded || k > p.decoded { p.decoded = k - 1 }
    }
    for p.decoded < want {
        if !video_decode_frame(&p.video, p.decoded + 1, p.rgb) { return false }
        p.decoded += 1
        if p.decoded < want && p.decoded > p.shown && !p.seeking { p.dropped += 1 }
    }
    p.seeking = false
    n := info.width * info.height
    for i in 0 ..< n {
        p.rgba[i * 4 + 0] = p.rgb[i * 3 + 0]
        p.rgba[i * 4 + 1] = p.rgb[i * 3 + 1]
        p.rgba[i * 4 + 2] = p.rgb[i * 3 + 2]
        p.rgba[i * 4 + 3] = 255
    }
    p.shown = want
    p.presented += 1
    return true
}

// Upload the shown frame to an SDL streaming texture (made on first use);
// draw it with SDL.RenderCopy.
video_player_sdl_texture :: proc(p: ^Video_Player, ren: ^SDL.Renderer, tex: ^^SDL.Texture) -> bool {
    w, h := i32(p.video.info.width), i32(p.video.info.height)
    if tex^ == nil {
        tex^ = SDL.CreateTexture(ren, .RGBA32, .STREAMING, w, h)
        if tex^ == nil { return false }
    }
    return SDL.UpdateTexture(tex^, nil, raw_data(p.rgba), w * 4) == 0
}
