# Adaptive music

Music that follows the game: layers that fade in as things get tense,
sections that change on the bar line when a fight starts, stingers that land
on the beat. It runs on the engine's software mix stream (`Audio_Stream`,
[RHYTHM.md](RHYTHM.md) describes its clock), so every boundary is a sample
number scheduled ahead, not "about the next frame".

File: `src/core/adaptive_music.odin`. Wired into the topdown starter
(`examples/topdown_rpg/music.odin`).

## Model

- **Section**: a set of layers (stream sources of the same length, a whole
  number of bars) that loop together, sample-locked. Each layer has a
  threshold: it plays while the intensity is at or above it.
- **Intensity** 0..1: layers whose threshold it crosses fade in or out
  starting on the next beat, over `fade_beats` beats (1).
- **Section change** (`adaptive_music_goto(&m, section, quant)`): on the next
  `Beat`, `Bar` or `Section` end (or `Now`) the current layers stop and the new
  section's layers start on the same sample. A change asked for and taken back
  before its boundary is cancelled (the old layers' scheduled stop is undone).
- **Stinger** (`adaptive_music_stinger(&m, src, .Beat | .Bar)`): a one-shot on
  the next boundary; when the music has a mixer, its bus is ducked under the
  stinger as it starts.
- **States**: a name, a section, an intensity and an `enter` value of the game
  parameter. `adaptive_music_set_param(&m, danger)` picks the state with the
  highest `enter` the parameter reaches; the current state holds until the
  parameter falls `hysteresis` (0.1) under its enter, so the music does not
  flap at a threshold.

```odin
m: ve.Adaptive_Music
ve.adaptive_music_init(&m, &stream, bpm = 105, meter = 4, mixer = &sfx.mixer, gain = 0.8)
ve.adaptive_music_section(&m, "calm", 4, {pad, arp, pulse}, thresholds = {0, 0.3, 0.6})
ve.adaptive_music_section(&m, "fight", 4, {bass, drums, lead}, thresholds = {0, 0, 0.8})
ve.adaptive_music_state(&m, "explore", "calm", intensity = 0.1, enter = 0)
ve.adaptive_music_state(&m, "wary", "calm", 0.7, 0.2)
ve.adaptive_music_state(&m, "combat", "fight", 0.5, 0.5)
ve.adaptive_music_start(&m, "explore")
// every frame, after the stream advanced (a device advances it; headless: audio_stream_advance)
ve.adaptive_music_set_param(&m, danger)
ve.adaptive_music_update(&m)
```

The music plays on the `Music` bus of the stream; `audio_stream_sync_mixer`
each frame applies the player's volume settings and ducks from the
`Audio_Mixer`.

## Timing

`adaptive_music_boundary(&m, quant, from)` gives the first boundary at or after
a frame, on the grid of the section playing (beat 0 is the sample its loop
started on). Beats are `60 / bpm * rate` samples; at 44.1 kHz tempos whose
beat is a whole number of samples (105, 120, 126, 140 BPM, ...) keep every
loop and boundary exact. Other tempos round each boundary to the nearest
sample from the exact grid, so they never drift.

A change is scheduled at least one device block ahead (`block_frames`) when
the stream is on a device, so the mixer has not passed the boundary by the
time both the stop and the start are in. A virtual stream only mixes when
advanced, so it schedules from the current frame.

Layer fades start when `adaptive_music_update` sees the beat has come, so a
fade begins within one frame of its beat; section changes and stingers are
sample-exact.

Every request is logged (`m.log`, `adaptive_music_last(&m, kind)`):
`Music_Event{kind, from, to, requested, at}` with the frame of the call and
the frame it takes effect.

## Generated stems

`music_stem_samples(kind, chords, seed, bpm, bars)`: loopable mono stems (tails
wrap to the start) over one chord per bar: `Pad`, `Arp`, `Bass`, `Drums`,
`Pulse` (light percussion), `Lead`. `MUSIC_CHORDS_CALM` (Dm Bb F C) and
`MUSIC_CHORDS_TENSE` (Am F G E). `music_stinger_samples(.Rise | .Hit, root,
bpm)`. All peak under -3 dBFS; with a device, `audio_stream_add_source` also
registers them as sounds, so the audio check measures each one.

## Debug

`adaptive_music_debug_lines(&m)` and `adaptive_music_debug_draw(&m, ui, pos,
scale)`: the state, parameter, intensity, section, bar and beat, a pending
change and when it lands, the last change and stinger with the frames they
were asked for and landed on, and a bar per layer with its gain now.
`topdown_rpg --music-debug` shows it (in the window and in `--shot`).

## topdown

The cellar plays "calm" (pad, plucked arp, a soft pulse) while exploring.
Danger comes from the slimes: one that sees the hero counts by how close it
is, a near one that does not see adds a little, two chasing push it up; it
rises fast and falls slowly. "wary" (0.2) brings in the arp and pulse,
"combat" (0.5) moves to "fight" (bass, drums) on the next bar line, "frenzy"
(0.85) adds the lead. Each finished quest plays a rising stinger on the bar
line with the music ducked. The pause menu blends the stream to
`AUDIO_SNAPSHOT_PAUSED` (world and music lower and muffled).

`topdown_rpg --seed N` ends with the music check:

```
MUSIC seed=1 states=3 section_changes=2 first_change_wait=36855 samples stingers=2 fight_at_step=87 end=explore OK
```

The autopilot clears the cellar with the music on a virtual stream; the fight
music must come when slimes chase, every section change and stinger must land
on a bar line of the section before it to the sample and within a bar of the
request, the calm must come back after, and a rerun must give the same log.

## Gaps

- Transitions are cuts on the boundary (sample-exact, from loop start); there
  are no transition segments or crossfades between sections yet, and a new
  section always starts at its first bar.
- One meter and tempo per `Adaptive_Music`; sections at other tempos need
  another instance.
- Layer fades begin on the frame after their beat (within 16.7 ms), not on
  the sample.
- No authoring format: sections and states are set up in code.
