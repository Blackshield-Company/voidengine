## Neon Steps (four-lane rhythm starter)

Notes fall down four lanes to the hit line in time with a generated synth
song (one bar of count-in clicks, then sixteen bars at 120 BPM). Hit each note
as it reaches the line; hold the long ones to their end. Every press is
judged PERFECT, GREAT, GOOD or MISS by how far off the beat it was; hits build
the combo, and the score grows with it.

**Controls** (all rebindable on the Controls page): D F J K, or the arrow
keys, or the pad's d-pad or face buttons for the four lanes; Esc / pad Start
pauses (the song stops and resumes where it was).

**Timing:** the game reads the time from the audio stream's sample clock,
and judges each press at the moment its key went down, not at the frame
that read it. Settings -> Calibrate timing measures your setup: first tap
along to a click (the audio offset), then to a flashing ring with no sound
(the video offset). Both are saved with the settings and used from then on.

**Win / lose:** the song is cleared with 70 % accuracy or more (grade C or
better); the result screen shows the score, accuracy, max combo, the count of
each judgement and your mean offset (early / late).

**Data:** `data/chart.json` holds the chart: BPM, the offset of beat 0 in
the song, the lanes, an optional tempo map, and the notes as `[beat, lane]`
or `[beat, lane, hold length in beats]` (docs/RHYTHM.md in the engine). It is
compiled in as a fallback and read from the file when present.

**Checks:** `make smoke` runs the scripted player on two seeds through the
game's own menus and bindings, on a virtual audio clock: a perfect run, runs
50 ms late and 90 ms early, a run with no presses, a seeded jitter run, a
pause and resume half way, the calibration (a player who hears 45 ms late and
sees 20 ms early) and the same late player again with the offsets applied,
and a rerun with the same hash.

**Intro:** a two-second intro video plays before the title (the engine's
own video format and player, docs/VIDEO.md): the four lights come on with a
rising chord, the picture timed by its sound. Any key, a click or a tap skips
it; `--no-intro` leaves it out, `--video FILE.vev` plays a file instead, and
`--make-video FILE.vev` writes the intro out. `make smoke` also prints the
VIDEO line (the intro decodes exactly, every frame shows with its sound,
skip, seek and a file round trip).
