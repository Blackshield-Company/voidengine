package voidengine

// Audio levels check: every sound and music track a game registered, decoded
// offline to the samples SDL_mixer would play, measured for peak and RMS
// level, clipping and silence; files that failed to load count as failures.
//
// Any game on engine_run gets it with no code of its own: run it with
//   VOIDENGINE_AUDIO_CHECK=1 SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy ./game
// and after a few frames (once start-up registration is done) it prints one
// AUDIO line per sound / track and an AUDIOCHECK summary, then exits (0 when
// every sound passes). tools/audio-check.sh runs it over the templates,
// starters, samples and slices and writes a levels table.
//
// A sound passes when it decodes, its peak is below 0 dBFS (no sample at full
// scale, i.e. nothing clipped) and it is not silent (peak at or above
// AUDIO_CHECK_SILENT_DBFS). The levels are of the sound alone at full volume;
// what the mixer adds (bus gains, several sounds at once) is not part of it.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import SDL "vendor:sdl2"
import MIX "vendor:sdl2/mixer"

AUDIO_CHECK_ENV :: "VOIDENGINE_AUDIO_CHECK"
AUDIO_CHECK_SILENT_DBFS :: f32(-45) // a peak below this is "silent"
AUDIO_CHECK_FRAME :: 3              // engine_run frame the check runs on

Audio_Level :: struct {
    peak:     f32, // 0..1 of full scale
    rms:      f32, // 0..1 of full scale
    clipped:  int, // samples at full scale
    samples:  int, // all channels
}

Audio_Check_Entry :: struct {
    name:      string,
    kind:      string, // "sound", "music" or "missing"
    seconds:   f32,
    level:     Audio_Level,
    peak_dbfs: f32,
    rms_dbfs:  f32,
    ok:        bool,
    why:       string,
}

// Names and paths of music loaded from files (audio_load_music), so the check
// can decode them; and files that failed to load.
@(private = "package")
audio_check_music_src: map[string]int // name -> index into audio_music_blobs
@(private = "package")
audio_check_failed: [dynamic]string   // paths

audio_check_requested :: proc() -> bool {
    v := os.get_env(AUDIO_CHECK_ENV, context.temp_allocator)
    return len(v) > 0 && v != "0"
}

audio_dbfs :: proc "contextless" (x: f32) -> f32 {
    return x > 0 ? 20 * math.log10(x) : -200
}

// Levels of interleaved 16-bit PCM (a sample at +-32767 / -32768 is clipped).
audio_level_i16 :: proc "contextless" (pcm: []i16) -> (l: Audio_Level) {
    sum: f64
    peak: i32
    for s in pcm {
        a := abs(i32(s))
        if a > peak { peak = a }
        if a >= 32767 { l.clipped += 1 }
        sum += f64(s) * f64(s)
    }
    l.samples = len(pcm)
    l.peak = f32(peak) / 32768
    if len(pcm) > 0 { l.rms = f32(math.sqrt(sum / f64(len(pcm)))) / 32768 }
    return
}

@(private = "file")
audio_level_bytes :: proc(buf: []u8, format: u16) -> (l: Audio_Level, ok: bool) {
    switch format {
    case SDL.AUDIO_S16LSB:
        return audio_level_i16(([^]i16)(raw_data(buf))[:len(buf) / 2]), true
    case SDL.AUDIO_F32LSB:
        f := ([^]f32)(raw_data(buf))[:len(buf) / 4]
        sum: f64
        for s in f {
            a := abs(s)
            if a > l.peak { l.peak = a }
            if a >= 32767.0 / 32768 { l.clipped += 1 }
            sum += f64(s) * f64(s)
        }
        l.samples = len(f)
        if len(f) > 0 { l.rms = f32(math.sqrt(sum / f64(len(f)))) }
        return l, true
    case SDL.AUDIO_S32LSB:
        v := ([^]i32)(raw_data(buf))[:len(buf) / 4]
        sum: f64
        for s in v {
            a := abs(f64(s)) / 2147483648.0
            if f32(a) > l.peak { l.peak = f32(a) }
            if s >= 2147483647 - 65536 || s <= -2147483647 + 65536 { l.clipped += 1 }
            sum += a * a
        }
        l.samples = len(v)
        if len(v) > 0 { l.rms = f32(math.sqrt(sum / f64(len(v)))) }
        return l, true
    }
    return {}, false
}

// Judge one level (sets peak/rms dBFS, ok, why).
audio_check_judge :: proc(e: ^Audio_Check_Entry) {
    e.peak_dbfs = audio_dbfs(e.level.peak)
    e.rms_dbfs = audio_dbfs(e.level.rms)
    e.ok = true
    if e.level.clipped > 0 {
        e.ok, e.why = false, fmt.tprintf("clipped (%d samples at full scale)", e.level.clipped)
    } else if e.peak_dbfs < AUDIO_CHECK_SILENT_DBFS {
        e.ok, e.why = false, "silent"
    }
}

// Every registered sound and music track of audio, decoded and judged, plus a
// "missing" entry for each file that failed to load. Entries are sorted by
// kind and name; strings are temp-allocated.
audio_check_engine :: proc(audio: ^AudioEngine) -> (entries: []Audio_Check_Entry, ok: bool) {
    out := make([dynamic]Audio_Check_Entry, context.temp_allocator)
    ok = true
    if audio == nil || !audio.initialized { return out[:], false }
    freq: i32
    format: u16
    channels: i32
    MIX.QuerySpec(&freq, &format, &channels)
    bytes_per_frame := f32(max(channels, 1)) * f32(SDL.AUDIO_BITSIZE(SDL.AudioFormat(format)) / 8)
    add_chunk :: proc(out: ^[dynamic]Audio_Check_Entry, name, kind: string, chunk: ^MIX.Chunk, format: u16, freq: i32, bpf: f32) {
        e := Audio_Check_Entry{name = name, kind = kind}
        if chunk == nil || chunk.abuf == nil {
            e.why = "did not decode"
        } else if l, lok := audio_level_bytes(chunk.abuf[:chunk.alen], format); lok {
            e.level = l
            e.seconds = f32(chunk.alen) / bpf / f32(max(freq, 1))
            audio_check_judge(&e)
        } else {
            e.why = fmt.tprintf("device format 0x%x not measured", format)
        }
        append(out, e)
    }
    names := make([dynamic]string, context.temp_allocator)
    for name in audio.sounds { append(&names, name) }
    slice_sort_strings(names[:])
    for name in names { add_chunk(&out, name, "sound", audio.sounds[name], format, freq, bytes_per_frame) }
    clear(&names)
    for name in audio.music { append(&names, name) }
    slice_sort_strings(names[:])
    for name in names {
        idx, has := audio_check_music_src[name]
        if !has || idx >= len(audio_music_blobs) {
            append(&out, Audio_Check_Entry{name = name, kind = "music", why = "source bytes unknown"})
            continue
        }
        b := audio_music_blobs[idx]
        chunk := MIX.LoadWAV_RW(SDL.RWFromConstMem(raw_data(b), i32(len(b))), true)
        add_chunk(&out, name, "music", chunk, format, freq, bytes_per_frame)
        if chunk != nil { MIX.FreeChunk(chunk) }
    }
    for p in audio_check_failed {
        append(&out, Audio_Check_Entry{name = p, kind = "missing", why = "failed to load"})
    }
    for e in out { if !e.ok { ok = false } }
    return out[:], ok
}

@(private = "file")
slice_sort_strings :: proc(s: []string) {
    for i in 1 ..< len(s) {
        for j := i; j > 0 && s[j] < s[j - 1]; j -= 1 { s[j], s[j - 1] = s[j - 1], s[j] }
    }
}

// Print the AUDIO lines and the AUDIOCHECK summary for app; returns pass.
audio_check_print :: proc(audio: ^AudioEngine, app: string) -> bool {
    entries, ok := audio_check_engine(audio)
    if audio == nil || !audio.initialized {
        fmt.printfln("AUDIOCHECK %s no audio device (SDL_AUDIODRIVER=dummy works headless) FAIL", app)
        return false
    }
    ns, nm, nf: int
    for e in entries {
        switch e.kind {
        case "sound": ns += 1
        case "music": nm += 1
        case: nf += 1
        }
        if e.kind == "missing" {
            fmt.printfln("AUDIO %s missing %s FAIL %s", app, e.name, e.why)
        } else if len(e.why) > 0 && e.level.samples == 0 {
            fmt.printfln("AUDIO %s %s %s FAIL %s", app, e.kind, e.name, e.why)
        } else {
            fmt.printfln("AUDIO %s %s %s %.2fs peak %.1f dBFS rms %.1f dBFS %s%s%s", app, e.kind, e.name, e.seconds,
                e.peak_dbfs, e.rms_dbfs, e.ok ? "OK" : "FAIL", len(e.why) > 0 ? " " : "", e.why)
        }
    }
    if ns + nm == 0 { ok = false }
    fmt.printfln("AUDIOCHECK %s sounds=%d music=%d failed_loads=%d %s%s", app, ns, nm, nf, ok ? "OK" : "FAIL",
        ns + nm == 0 ? " (no sounds registered)" : "")
    return ok
}

// engine_run's hook: on AUDIO_CHECK_FRAME with VOIDENGINE_AUDIO_CHECK set,
// print the report and exit.
@(private = "package")
audio_check_maybe_run :: proc(engine: ^Engine, frame: int) {
    if frame != AUDIO_CHECK_FRAME || !audio_check_requested() { return }
    app := len(engine.config.app_id) > 0 ? engine.config.app_id : engine.config.title
    ok := audio_check_print(&engine.audio, strings.clone(app, context.temp_allocator))
    os.exit(ok ? 0 : 1)
}
