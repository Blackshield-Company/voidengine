# Known gaps

What is known to be missing or rough today. Please check here before filing a bug; if a gap here blocks you, a
feature request saying what you are making helps us order the work. How to report everything else:
[QUICKSTART.md](QUICKSTART.md#7-report-a-bug).

## 2D genre kit

- **Metroidvania:** rooms are single screens, and there are no enemies.
- **Roguelike:** one floor only.
- **Fighter:** block figures, no throws and no meter.
- **Racer:** no split-screen.

## 3D tactics and CRPG

- **Figures:** capsule figures with no animation, and no fog of war.
- **Campaign:** battles are watched, not commanded (the company's battles are fought by the AI on both sides).
  The autopilot loses nobody to unpaid wages or desertion on seeds 1-60 (`campaign3d --sweep 1 60`, run by
  `make samples`), but its full seed check still fails on three of them for reasons of the map: seed 32 (two towns
  and no contract between them; it never hires), seed 36 (it never has the gold to hire) and seed 54 (every route
  is safe, so no ambush is fought). The autopilot judges ambushes by trial fights, so it is slower than the player's
  own decisions (about 0.2 s per 60-day run).
- **CRPG:** no inventory and no character sheets.
- **Balance:** AI-vs-AI battles in tactics3d are even (the side that moves first wins about half of seeds 1-100), but
  only because the opening side gets 1 AP (`Squad_Battle.opening_ap`); with full AP the opener is still favoured.

## Cinematics and auto quality

- **Sequencer:** sequences are authored as JSON or in code. There is no timeline editor in Studio, no curve editor,
  and no preview scrubbing outside the game. Camera roll is in the sample, but `R3D_Camera` has no roll, so nothing
  applies it yet. Transform tracks name targets that the game resolves itself; nothing binds them to Studio scene
  nodes or entities automatically. Cue positions are passed to the game, but tactics3d plays its cues without 3D
  placement. There is no blending between two sequences and no per-track looping. Events past 64 in one update are
  dropped and counted.
- **Auto quality:** frame time is the CPU frame time, so with vsync on it pins at the refresh and the governor steps
  down when frames are late but rarely finds the headroom to step back up (the GPU time helps only when timer
  queries are available). It changes the look tier and render scale only. The cascade shadow-map size is fixed when
  the game sets up its environment, and texture tiers and draw distance do not change. Only tactics3d uses it so far.
  The thresholds are tuned on synthetic streams and one desktop GPU, not across hardware.

## Menus

- **Controls page:** a long list scrolls with the cursor (keys, pad, or a click on the "more" line); there is no
  mouse-wheel scrolling. Up to 120 gameplay actions are listed.
- **Menu sounds:** only the 2D template and the topdown starter click on menu input; the other starters' menus are
  silent (the volume sliders still drive their sound).
- **Pause → Title:** Play on that Title page resumes the current run; no starter resets to a new game there.

## Platforms and sound

- **Windows:** built and smoke-tested only by cross-compiling and running under Wine, and in CI (native headless
  smoke plus the `windows-packages` zips). Nobody has played it on a real Windows machine yet.
- **Sound:** every game's sounds are checked by numbers only (`tools/audio-check.sh`: they load, peak below 0 dBFS,
  not silent). How they actually sound has not been reviewed by ear.

Details of each genre's coverage: [GENRES.md](GENRES.md).
