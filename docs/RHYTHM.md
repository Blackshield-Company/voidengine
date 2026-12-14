# Rhythm timing

Everything a rhythm game needs to be fair: a clock that is the audio itself,
presses judged at the moment they happened, and a calibration that measures
the player's own setup. Built on the engine's audio (SDL_mixer and the
`Audio_Mixer` buses), the action map and the shared menus; the clock lives in
the engine's own software mix stream (`Audio_Stream`), which the adaptive
music ([ADAPTIVE-MUSIC.md](ADAPTIVE-MUSIC.md)) and the 3D audio
([AUDIO-3D.md](AUDIO-3D.md)) use too.

Files: `src/core/audio_stream.odin` (the stream, its clock, voices),
`src/core/rhythm.odin` (tempo, charts, judging, scoring, calibration,
timestamped input, a generated song and chart). Starter:
`tools/new-game.sh NAME --kind rhythm` (`examples/rhythm`).

## The clock

`Audio_Stream` mixes its voices inside SDL_mixer's post-mix hook
(`audio_stream_attach(&st, &e.audio)`): every block it adds to the device's
output advances `frames`. That count is the clock, so it moves exactly as fast
as the sound does and never drifts from it.

| Call | Gives |
|---|---|
| `audio_stream_now(&st)` | frames mixed so far (schedule on it: a voice's `at`, a bar line) |
| `audio_stream_time(&st)` | seconds, smooth between device callbacks (the frames at the last callback plus the time since, capped at one block) |
| `audio_stream_time_at_ms(&st, ms)` | the stream time of an SDL event timestamp |
| `audio_stream_latency(&st)` | the device block in seconds (what is queued and not yet heard) |
| `audio_stream_advance(&st, dt)` | virtual streams only: mix dt seconds now |

Without a device (headless checks, shots, tests) the stream is *virtual*:
`audio_stream_advance` mixes into a scratch buffer, so voices, the clock and
everything scheduled on it run exactly as with a device, deterministically.
`audio_stream_virtual_ms(&st, t)` gives the event timestamp a virtual stream
maps to time `t`, so a scripted player can stamp its presses.

Song time, as heard: `rhythm_song_time(&st, start_frame, audio_offset_ms)` is
the stream time less the song's start, less the output latency, less the
player's audio offset. `rhythm_song_time_at(&st, start_frame, event_ms,
audio_offset_ms)` is the same for an event's timestamp.

## Presses at their timestamps

A 60 Hz frame is 16.7 ms: judging a press at the frame that read it would
move every hit by up to a third of the PERFECT window. The game's event hook
records button events with their SDL timestamps; when an action is pressed
that frame, `rhythm_input_stamp` finds its earliest matching event:

```odin
log: ve.Rhythm_Input_Log
handle_event = proc(e: ^ve.Engine, ev: ^SDL.Event) -> bool { ve.rhythm_input_record(&log, ev); return true }
// in the frame
if ve.input_action_pressed(&controls, &input, "lane0") {
    ms, has := ve.rhythm_input_stamp(&log, &controls, "lane0")
    t := has ? ve.rhythm_song_time_at(&st, start, ms, audio_off) : ve.rhythm_song_time(&st, start, audio_off)
    ve.rhythm_press(&play, 0, t)
}
ve.rhythm_input_clear(&log) // end of frame
```

Keys, pad buttons and mouse buttons are matched against every binding of the
action, so rebinding keeps the timestamps. Key repeats are ignored.
`rhythm_input_script` is the scripted form: it holds the action through the
action map and logs a press at a given time.

## Tempo and charts

`Rhythm_Chart` holds a BPM, the offset of beat 0 in the song (seconds), the
lanes, a meter, a tempo map (`Rhythm_Tempo{beat, bpm}`; tempo changes land on
beats) and the notes (`Rhythm_Note{beat, lane, len}`; `len > 0` is a hold in
beats). `rhythm_chart_bake` sorts the notes and gives them times through the
tempo map; `rhythm_beat_time` / `rhythm_time_beat` convert both ways and
`rhythm_bpm_at` reads the tempo in force.

JSON (JSON5 is accepted: comments, trailing commas):

```json
{
  "title": "Neon Steps",
  "song": "free text: what plays under it",
  "bpm": 120, "offset": 2, "lanes": 4, "meter": 4,
  "tempo": [{"beat": 64, "bpm": 140}],
  "notes": [[0, 1], [1, 0], [2, 3, 1.5], {"beat": 4, "lane": 2}]
}
```

Notes are `[beat, lane]`, `[beat, lane, len]` or objects. `length` (seconds)
is optional: by default one bar after the last note ends.
`rhythm_chart_parse(text)` returns the chart and a list of errors naming the
field (an empty list on success); `rhythm_chart_json` writes one back.

## Judging and scoring

`RHYTHM_WINDOWS_DEFAULT` (half-widths): PERFECT within 35 ms, GREAT 70 ms,
GOOD 110 ms. A press up to 150 ms early that is outside GOOD is a MISS of that
note (mashing does not pay); a note the song passes by more than GOOD is
missed by `rhythm_update`. Holds: the head is judged as a tap; letting go more
than the GOOD window before the end drops the tail (a MISS, the combo
breaks).

| Call | |
|---|---|
| `rhythm_play_init(&p, &chart, windows)` | a run |
| `rhythm_press(&p, lane, t)` | returns the judgement (`None`: nothing near) |
| `rhythm_release(&p, lane, t)` | ends a hold |
| `rhythm_update(&p, t)` | every frame: misses, finished holds, `p.finished` at the chart's end |
| `rhythm_accuracy(&p)` | 0..1: PERFECT 1, GREAT 0.75, GOOD 0.5, MISS 0 |
| `rhythm_grade(&p)` | S (95 % and no miss), A 90, B 80, C 70, D |
| `rhythm_mean_offset_ms(&p)` | the mean early / late of hits: a calibration hint |
| `rhythm_max_score(&chart)` | every note PERFECT with full combo |

Points: 300 / 200 / 100, plus 1 % per 10 combo, up to +50 %. Every judgement
is kept in `p.hits` (note, lane, judgement, offset, time).

## Calibration

Two offsets, both stored in `Game_Settings` and the settings file
(`audio_offset_ms`, `video_offset_ms`, clamped to ±500):

- **Audio offset**: how late the sound reaches the player (output buffers,
  Bluetooth headphones). The player taps along to a click; the median of the
  tap offsets is the value. Judging subtracts it.
- **Video offset**: how late the picture is (display processing). The player
  taps to a flashing ring with the sound silent, on the clock already
  corrected for audio; notes are drawn at the judged time plus it
  (`rhythm_draw_time`).

```odin
cal: ve.Rhythm_Calibration
ve.rhythm_calibration_init(&cal, .Audio, 100, 8)   // 100 BPM click, 8 taps
ve.rhythm_calibration_tap(&cal, t)                 // t: seconds on the click track (beat 0 at 0)
if ve.rhythm_calibration_done(&cal) { ve.rhythm_calibration_apply(&cal, &menu.settings) }
```

The first beat is a lead-in and ignored; the median ignores a stray tap;
`rhythm_calibration_spread` (median absolute deviation) tells whether the
taps were steady. `Game_Menu` shows a "Calibrate timing" row in Settings with
`game_menu_enable_calibration`; choosing it sets `Game_Menu_Result.calibrate`
and the game shows its calibration screen.

## Generated material

`rhythm_song_samples(seed, bpm, bars, lead_bars)`: a count-in of clicks, then
the `Synth_Pulse` music style, faded at the end. `rhythm_click_samples(bpm,
beats)`: a click track with accents. `rhythm_chart_generate(seed, bpm, bars,
lead_bars, lanes)`: a chart that follows the song's kick and offbeats, with
holds, denser in the second half. The starter's `data/chart.json` was written
from it and is the file the game reads.

## The starter

`examples/rhythm` (`--kind rhythm`): four lanes (D F J K, the arrows, the
pad), the song and chart, combo, accuracy, grade and the result screen,
pause (the song stops and resumes at the same sample), Settings -> Calibrate
timing. `--seed N` runs the checks (see its README and
[TESTING.md](../TESTING.md)); `--shot FILE.bmp --view
title|play|results|calibration` draws one frame offscreen.

The check prints one line:

```
RHYTHM seed=1 notes=68 perfect=68/68 score=21012 grade=S late50=great:68 mean=+50.0ms early90=good:68 miss=68
  jitter=[... perfect=25 great=28 good=15 miss=0] pause=true uncal45=great:68 calib=audio:+45,video:-20 cal45=perfect:68 hash=... OK
```

## Gaps

- The clock's precision with a device is one callback block (about 23 ms at
  1024 frames) smoothed by the wall time since the last callback; the device's
  own hardware latency beyond the block is not reported by SDL2 and is what
  the audio offset calibrates away.
- Event timestamps are SDL's (millisecond resolution); presses are judged to
  1 ms with a device and exactly with a virtual stream.
- Touch lanes (tapping the lanes on a touch screen) are not wired in the
  starter; the touch input is there ([TOUCH.md](TOUCH.md)).
- No chart editor; charts are JSON or generated.
- The song is one generated track; loading a recorded song means adding its
  PCM as a stream source (`audio_stream_add_source`) and writing the chart's
  offset to match it.
