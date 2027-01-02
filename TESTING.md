# Testing Void Engine

A field guide for an outside tester. Start with [QUICKSTART](docs/QUICKSTART.md) for installation, then use this page
for coverage and bug reports. The feature inventory is [GAME-READY](docs/GAME-READY.md); recent changes are in
[CHANGELOG](CHANGELOG.md). Check [KNOWN-GAPS](docs/KNOWN-GAPS.md) before reporting a limitation.

Record the commit, OS, GPU/driver and Odin version with every run. Mark each check **PASS**, **FAIL**, **SKIPPED**
or **NOT RUN**, and keep the actual output; a command shown here is not a claim that it passed on your machine.

## 1. First pass: a clean Linux checkout

Install the pinned compiler and SDL development libraries exactly as in QUICKSTART. From the repository root:

```sh
make odin-version    # must accept the pin in .odin-version; also print the compiler path and version
make check           # type-check every engine package and sample
make test            # headless engine tests; record the Finished N tests line
make starter-menu-test # 2D template / topdown restart, rebinding, hints and original headless hashes
make                 # classic examples
make samples         # seeded 2D/3D samples, invariant checks and offscreen shots
make templates-check # create, check, smoke and shoot every template and genre starter
make editor-check    # every kind made and opened as Studio does (run by templates-check): EDITORCHECK ... OK per kind
sh tools/audio-check.sh /tmp/audio-levels.md   # after the two above: every game's sounds load, peak below 0 dBFS, not silent
sh tools/crash-sweep.sh                         # every sample and kind on seeds 1-5 plus 5 s in an offscreen window
```

The audio check measures levels only; listening to the sounds is a separate, manual check.

`make templates-check` runs `make starter-menu-test` first, so the full gate covers it; run it alone while working
on the 2D template or topdown menus. `make samples` includes `campaign3d --sweep 1 60`, which fails if any company
of seeds 1-60 loses a hand to unpaid wages or desertion, ends with an empty roster or does not last 60 days.

`make samples` writes binaries and images to `/tmp/voidengine-samples` by default. Its 3D shots use SDL's offscreen
video driver and still need working OpenGL drivers. `make templates-check` writes generated games under
`/tmp/voidengine-templates`. Neither command needs a real desktop. Do not replace a failed check with a screenshot
that merely looks plausible.

For the larger integration gate (assets already fetched where required), also run:

```sh
make templar_valley && ./templar_valley --fixture all   # must end with FIXTURE PASS (8 of 8 routes)
make studio-check                                        # must print studio-check: clean
make fbx-check                                           # requires Blender
make blender-check                                       # requires Blender
make plugin-check
```

Templar Valley and Dusk Chapel have downloaded asset prerequisites; see their READMEs and section 4. A source-only
clone is not evidence that those asset-dependent routes were tested: `--fixture all` then ends with
`FIXTURE INCOMPLETE` and names the skipped routes (its exit code stays 0; only a failed route exits 1).

## 2. Create every KIND as an outside developer

Test all 44 values, not just `2d` and `3d`:

| Group | KIND values |
|---|---|
| Base games | `3d`, `2d`, `tutorial2d` |
| 2D genre starters | `topdown`, `twinstick`, `tactics`, `novel`, `cards`, `racer`, `metroidvania`, `puzzle`, `roguelike`, `fighter`, `shmup`, `rhythm`, `physpuzzle`, `fourx`, `farm`, `towerdef`, `colony`, `moba`, `autobattler`, `coop` |
| 3D genre starters | `tactics3d`, `crpg`, `campaign`, `fps`, `racer3d`, `rts`, `sports`, `physics`, `stealth`, `flight`, `horde`, `city`, `fpsonline`, `rtsonline`, `openworld`, `survival`, `space`, `extraction`, `voxel`, `arena`, `modkit` |

This Bash loop creates separate, non-git projects in a fresh temporary directory and runs each one's own checks:

```sh
OUT=$(mktemp -d)
for kind in 3d 2d tutorial2d topdown twinstick tactics novel cards racer metroidvania puzzle roguelike fighter shmup rhythm physpuzzle fourx farm towerdef colony moba autobattler coop tactics3d crpg campaign fps racer3d rts sports physics stealth flight horde city fpsonline rtsonline openworld survival space extraction voxel arena modkit; do
    make new NAME="game_$kind" KIND="$kind" DIR="$OUT/game_$kind" TITLE="Test $kind" NOGIT=1
    make -C "$OUT/game_$kind" check smoke shot
done
printf 'Generated games: %s\n' "$OUT"
```

Keep this output directory for bug reports. Confirm that each generated project has the requested title, a unique
window app ID and its own per-user data folder. A genre starter has `make check`, `make smoke`, `make shot` and
`make run`; it intentionally has no `make package`. The base `2d`, `3d` and `tutorial2d` games also have packaging
and hot-reload targets where documented.

The genre Phase 0 starters (`fps`, `racer3d`, `rts`, `sports`, `physics`, `shmup`) play full rounds. Their
`make smoke` (`--seed 1`, `--seed 2`) runs the sample's AI invariants and a scripted input check that goes
Title -> Play -> a win -> Play again -> a loss -> Title through the game's own bindings, twice, and must end on
the same hash; the summary line then reads `input_check=win,lose restarts=1 ... OK`. `--input-check` runs only
that part. The result screens render offscreen like the menus:

```sh
SDL_VIDEODRIVER=offscreen ./game_fps --seed 1 --shot win.ppm --result win --size 960x540
SDL_VIDEODRIVER=offscreen ./game_fps --seed 1 --shot lose.ppm --result lose --size 960x540
./game_shmup --seed 1 --shot lose.bmp --result lose       # 2D: no window at all
```

`make templates-check` shoots each one's title and both result screens. By hand, check in a window that Play
starts a round, the round ends by its rule (README section of the starter), Play again starts a fresh round,
Title returns to the title, Esc / pad Start pauses, and the result screen ignores the fire button still held at
the end of the round. Engine unit tests for the shared pieces: tests/test_game_flow.odin.

The tactics3d starter's `make smoke` also plays its opening cinematic headless to the end and skipped (`intro=ok`
on its `TACTICS3D` line); `./game_tactics3d --intro-check` runs only that. In a window, the intro should skip on Esc,
pad B or pad Start and land on the title, Settings should show a Quality row (Auto, six tiers, Off), and F3 should
toggle the auto quality readout.

Useful individual checks:

```sh
make new NAME=mygame KIND=3d
make -C ../mygame check smoke shot reload-check hot-check package
make new NAME=my2d KIND=2d DIR=../my2d
make -C ../my2d check smoke shot package package-windows
```

Use a new destination for each run. Packaging performs a release build and runs the unpacked game from another
working directory; a Windows package needs the pinned cross-build inputs and uses Wine for its optional local smoke.

### The game kit (genre Phase 1) in the topdown starter

`./game_topdown --seed 1` prints two lines: the autopilot's `TOPDOWN ... casts=a/b/c quests=2/2 ... OK` (it now
equips the iron blade and uses abilities and draughts; rerun and mid-run save / load identical) and the scripted
input check `TOPDOWN input_check=bag,abilities,quests,journal,save ... OK`: Tab, the arrow keys and Enter swap the
iron blade into the Weapon slot, the mouse drags the charm into the Charm slot and right-drags half the draughts
into an empty slot, 2 casts Battle cry (30 stamina, cooldown running, Fury on, attack 3, gone after five
seconds), 3 casts Ember at a slime (12 mana, a charge used, the slime burns), the quest objectives tick, L / Esc
open and close the journal, and F5 / F9 (into a temporary folder) restore the saved simulation. Shots:

```sh
./game_topdown --shot bag.bmp --panel inventory          # a stack mid-drag over the Charm slot
./game_topdown --shot journal.bmp --panel journal
./game_topdown --shot hit.bmp --at hit                   # damage numbers, squash and a flash
./game_topdown --shot menu.bmp --menu pause --tween-at 0.12   # the menu mid-slide
./game_topdown --shot ru.bmp --menu settings --lang ru   # Russian menus, Language row, sample text
./game_topdown --shot text.bmp --panel text              # Unicode samples
```

By hand in a window: Tab and L open panels that pause the game and close with Esc; dragging with the mouse and
moving with the keys both work, a refused drop puts the stack back; 1 2 3 show cooldown sweeps and the Ember
cast bar; R drinks; Settings -> Language switches every menu page and saves; editing `data/abilities.json`
while the game runs reloads the numbers (a line at the bottom left says so). Engine tests: tests/test_text.odin,
test_tween.odin, test_abilities.odin, test_ui_kit.odin.

## 3. Menus, rebinding and headless compatibility

Test these interactively in every genre starter and the 3D template:

1. Startup shows **Title** with Play / Settings / Controls / Quit.
2. Play enters the game without also jumping, attacking, selecting a card or advancing dialogue. Simulation is
   frozen while a menu is open and on opening/closing/release frames.
3. Escape or pad Start opens **Pause**: Resume / Settings / Controls / Title / Quit. Escape must never quit
   instantly. Resume must not leak the same press into gameplay. In the visual novel, Escape closes an open backlog
   first; in card battle it cancels targeting first.
4. Change master/music/effects volume and fullscreen. Apply is immediate; Back saves `settings.cfg` in the game's
   own per-user data folder. Restart the game and verify persistence.
5. On Controls, rebind a keyboard action, a mouse action, a pad action and an analog axis where offered. Rebind at
   least one `menu_*` action and use it to navigate. Confirm that gameplay keys and menu keys follow the action map,
   that binding a gameplay action to a menu key (Up, Space, Enter) does not take it away from the menus, that the
   on-screen key hints show the new key, then use Reset to defaults. Back saves `controls.cfg`; restart and verify both persistence and reset.
6. Title returns to the title page. Quit is an explicit item on Title and Pause; no single key is an instant quit.
7. Hold a key across a slow/catch-up frame: one press must not activate twice or open and immediately close Pause.
8. Give a game more rebindable actions than fit on screen (or play at a small window size): the Controls page
   shrinks, then scrolls with the cursor, with "↑ / ↓ n more" lines. A click on a "more" line moves into the
   hidden rows. The selected row must always be visible. Mouse-wheel scrolling is not supported yet.
9. In the 2D template and topdown, menu moves, choices and opening Pause play a click at the effects volume.

`make starter-menu-test` exercises the actual 2D-template and topdown wrappers: all three volume rows reach the
mixer, keyboard/mouse/pad and menu-action captures work, settings and bindings reload in a fresh game, hints follow
rebinding, and the original seed 1 / seed 2 routes keep their step counts with the game kit unused (the
autopilot without equipping or abilities; state hashes pinned for that route and for the route with the kit). Its file tests use the
same portable `test_tmpdir` implementation as the engine suite.

For deterministic compatibility, run the original checks with no menu option:

```sh
./game --seed 1
./game --seed 2
./game --seed 1 --shot gameplay.bmp       # 2D software-rendered gameplay frame
SDL_VIDEODRIVER=offscreen ./game3d --seed 1 --shot gameplay.ppm --size 960x540
```

Every genre starter can render a page offscreen without loading the tester's personal settings:

```sh
./game --shot title.bmp --menu title
./game --shot pause.bmp --menu pause
./game --shot settings.bmp --menu settings
./game --shot controls.bmp --menu controls
SDL_VIDEODRIVER=offscreen ./game3d --shot title.ppm --menu title --size 960x540
```

Both templates accept those named pages and preserve bare `--menu` (Pause) and `--controls`. Ordinary `--seed`,
autopilot and plain `--shot` runs must still skip menus and retain their invariant results. Convert BMP/PPM evidence to PNG with `magick input.bmp -strip out.png`
(or the corresponding `.ppm`); never substitute a desktop screenshot for an offscreen `--shot` result.

## 4. Vertical slices and asset-dependent routes

Dusk Chapel needs its pinned CC0 assets fetched first. From the repository root:

```sh
make -C examples/dusk_chapel assets
make -C examples/dusk_chapel check smoke package reload-check hot-check bake
make -C examples/ashen_keep check smoke package
make -C examples/neon_relay check smoke package package-windows
make templar_valley && ./templar_valley --fixture all
```

Check the actual slice README for asset size and tool prerequisites. Record package paths, smoke summaries, all eight
Templar Valley routes and whether the unpacked package—not merely the in-tree executable—was run.

## 5. Studio

Install Node.js 22+, Rust stable and the Linux Tauri libraries listed in QUICKSTART, then:

```sh
cd studio
npm ci
npm run build
cd ..
make studio-check    # require the exact success line: studio-check: clean
cd studio && npm run tauri:dev
```

In the editor, open a generated 3D game's `scenes/level.vscene.json`, move/add a block, undo/redo, save, reload the
scene and run the game. Check the console for build errors and confirm the running game sees the saved scene. Also:

- Edit a node's position and add a property, then Ctrl+S twice in a row. Both saves must go to the same file, and
  the window title must keep the scene's path.
- Quit, relaunch, reopen the scene and confirm both edits.
- Change an engine editor source (for example touch `src/core/editor_proto.odin`) and relaunch Studio on the game
  project. It must rebuild the project's `edserver` by itself.
- `cd studio/src-tauri && cargo test --lib edserver` runs the Rust unit tests. `make studio-check` covers only
  TypeScript and lint, not these tests.

Components, kinds and render settings (the handoff pass, [HANDOFF](docs/HANDOFF.md#3-the-editor)):

- File > New project lists 44 kinds (Templates, 2D starters, 3D starters; online ones marked). Create one; Studio
  opens it with `scenes/main.vscene.json` (Game, Environment, Render, Sun, Camera, Player, Opponent, Systems for 3D).
- Select Player: the Inspector shows one box per component. Scrub a number: one undo step. Type an out-of-range
  value: refused with the reason in the console. Add a component by category, remove it, undo both.
- Render tab: set quality `low`, untick `gi`, set exposure 1.5, save. Play, or Engine frame: the frame is
  brighter and flatter (no probe GI). The game also prints its `RENDER ...` line each second with `stats` on.
- `make editor-check` prints `EDITORCHECK k_<kind> ... OK` for every kind, then `editor-check: OK (44 kinds)`.
- Headless, in a browser: `env -u LD_LIBRARY_PATH python3 tools/studio-web.py --project ../mygame --panel render`,
  then open `http://127.0.0.1:47900/` (or `chromium --headless=new --screenshot=out.png --timeout=12000 URL`).

Report front-end, native build and interactive editor results separately. A successful TypeScript build is not a
native editor launch test.

## 6. Windows

Use a real x64 Windows machine for the platform sign-off; Linux CI and Wine are useful but are not substitutes.
Follow QUICKSTART's pinned Windows Odin and Visual Studio Build Tools setup, then in Git Bash:

```sh
bash tools/windows/ci-build.sh
odin test tests/ -out:build-win/voidengine-test.exe
odin version
git rev-parse --short HEAD
```

A test run that ends or stops without a `Finished N tests` line had a test crash: on Windows the crash can take the
whole runner down (and a crash dialog can hold it open), so the later tests never report. Keep the last lines, then
name the test and rule out machine load by running again on fewer threads:

```sh
odin test tests/ -out:build-win/voidengine-test.exe -define:ODIN_TEST_THREADS=4 -define:ODIN_TEST_LOG_STATE_CHANGES=true -define:ODIN_TEST_FANCY=false
```

Run native windowed menu/rebinding checks and native sample smokes. Test at least one generated 2D and one 3D game,
including an offscreen or windowed screenshot with GPU/driver details. Record whether the run was native Windows,
Windows CI, a Linux cross-build or Wine; do not merge those categories.

The CI artifacts `windows-packages` (zips of Neon Relay and a generated 2D game) and `windows-smoke` (logs and shots
of the CI runner's headless smoke) are the quickest native test: unzip a package on Windows and run it.

Linux-hosted supporting checks:

```sh
bash tools/windows/ci-build.sh --cross
bash tools/windows/test-wine.sh
WINE=wine bash tools/windows/smoke.sh build-win   # the CI smoke under Wine, after a cross-build
```

### Local play and feel (genre Phase 2)

Every line below is printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`);
all of them use synthetic input and a virtual audio clock, no device:

```sh
./game_racer3d --seed 1      # LOCAL (2 players join, race, pad pause, unplug / replug, rerun identical),
                             # AUDIO3D (passes with doppler above 1 closing / below 1 leaving, peak under the limiter)
./game_rhythm --seed 1       # RHYTHM (perfect 68/68, late50 all great, early90 all good, miss, calibrated 45 ms)
                             # and VIDEO (the intro decodes exactly, each frame shows with its sound, skip, seek, file)
./game_topdown --seed 1      # MUSIC (fight on bar lines, a stinger, calm again) and TOUCH (stick, Attack, Dash, pause)
./game_puzzle --seed 1       # TOUCH (12 moves by swipe / tap / drag / mouse drag end identical to the autopilot)
./game_fps --seed 1          # ARENA ... rumble=N/N hurt (a rumble for every hit on the player) and AUDIO3D
                             # (occlusion in dB behind cover, hall / room zones and their RT60, no clipping)
```

Shots: `./game_racer3d --shot s.ppm --players 2|3|4`, `--join`, `--audio-debug`; `./game_rhythm --shot r.bmp --view
play|results|calibration|intro`; `./game_topdown --shot m.bmp --at fight --music-debug`, `--touch`; `./game_puzzle --shot
p.bmp --touch`. `tools/audio-check.sh` covers the rhythm starter and the stream sounds of topdown, racer3d and the
fps arena.

By hand in a window: plug in two pads and choose Local multiplayer in racer3d (pad A or Start joins on that pad,
Space and Enter join the keyboard's left and right halves; the same key again starts), pull a pad mid-race (the
race pauses until a pad comes back); in the rhythm starter run Settings > Calibrate timing and tap along, then check that notes feel on time; in topdown,
walk into the slimes and hear the music change on a bar, and open the pause menu (the music muffles); in racer3d
listen to a car pass (pitch drops) and in the fps arena listen to a bot behind a crate (muffled). On a touch screen
(or with Settings > Touch controls On, the mouse as a finger): swipe gems in the puzzle and play topdown with the
on-screen stick and buttons. With a pad that rumbles: get hit in the fps arena, bump a car in racer3d, and set
Settings > Rumble strength. Engine tests: tests/test_split_screen.odin, test_rhythm.odin, test_adaptive_music.odin,
test_audio_3d.odin, test_touch.odin, test_video.odin. The rhythm starter's intro plays before the title in a window
(any key skips; `--no-intro`); `--make-video f.vev` then `--video f.vev` plays a written file.

### Characters and cinematics (genre Phase 3)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless and without a
sound device:

```sh
./game_fps --seed 1          # WEAPONS (rifle spray climb and 20 m group, shotgun pellet cone, burst, reload,
                             # switch, falloff, a launcher round), RAGDOLL (deaths, asleep before the respawn,
                             # worst socket and limit error) next to ARENA
./game_stealth --seed 1      # PATROL, INTRO (the cutscene to the end and skipped half way), COVER (take, slide,
                             # hidden, peek seen, vault), RAGDOLL (two takedowns settle and sleep on the floor),
                             # FACE (speakers open, listener and gaps shut, blinks, the head's mouth opens through
                             # its blend shapes, rerun identical), then the scripted input check (win and loss)
```

Shots (offscreen): `./game_fps --shot f.ppm`, `--ads`, `--recoil-debug`, `--ragdoll death|pile`;
`./game_stealth --shot s.ppm --view cover|intro|talk|faces --at SECONDS`, `--result win|lose`, `--menu title`;
`./game_stealth --cutscene intro.vev` bakes the whole intro. The careful stealth pilot wins on seeds 1, 2, 7 and 9
(the samples and templates use 1 and 2); other seeds report it caught (KNOWN-GAPS).

By hand in a window: in the fps starter switch weapons (1-4, Q or the wheel), hold the right mouse button to aim, spray the
rifle at a wall and watch the climb, shoot a bot and watch it fall; in the stealth starter watch the intro (the
handler and the agent talk with moving mouths and blink; Enter skips), crouch behind a low wall, take cover (Space),
peek (right mouse), vault (E) and take a guard down from behind (F). Engine tests: tests/test_shooter.odin,
test_cine_tracks.odin, test_ragdoll3d.odin, test_face3d.odin.

### Physics and vehicles (genre Phase 4)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless and without a
sound device:

```sh
./physics3d --seed 1         # LAB (hull stack asleep, drift, hinge / slider / weld / ball joint errors, trigger
                             # enter / stay / exit, ccd: a fast ball stopped by a thin wall) next to the stacks
./kart_racer --seed 1         # SIM next to RACE: the GT sim car with manual gears must win, rerun identical
./game_physpuzzle --seed 1   # PHYSPUZZLE: each level's reference solution clears it, an empty build and a
                             # one-piece build fail, reruns identical; then the scripted input check
./game_flight --seed 1       # FLIGHT: the autopilot pilot wins the valley and the orbit course, the bad pilot
                             # crashes, rerun identical; then the scripted input check (win, Play again, crash,
                             # Title, course, orbit win)
```

Shots (offscreen): `./physics3d --shot p.ppm --lab hulls|joints|trigger|ccd --at SECONDS`;
`./kart_racer --shot k.ppm --car sim [--tyre-plot]`; `./game_physpuzzle --shot p.bmp --at build|run --level 1..3`,
`--menu title`, `--result win|lose`; `./game_flight --shot f.ppm --course valley|orbit --cam chase|cockpit --at
SECONDS`, `--menu title`, `--result win|lose`. Measurements are in PHYSICS3D, VEHICLES, PHYSICS2D and FLIGHT.

By hand in a window: in Tumble Works place pieces with the mouse (Q / E turn them), press Go and watch the
run; in Skyline Rings take off (throttle up, pull back gently), follow the marker through the rings, press C for
the cockpit and T to fly the raw airframe without the assist; pick the orbit course on the title. Engine tests:
tests/test_rigid3d_hull.odin, test_vehicle_sim.odin, test_physics2d.odin, test_flight3d.odin.

### Procgen and environment (genre Phase 5)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless and without a
sound device:

```sh
./game_roguelike --seed 1    # ROGUELIKE: every floor of the first run connected with the stairs and the amulet
                             # reachable, a pilot run (rerun identical, a save at turn 150 loads and replays to
                             # the same end), the meta save round trip, then the scripted input check
./game_fourx --seed 1        # FOURX: the pilot plays a whole game (every invariant each frame, rerun identical,
                             # turn_ms), the bad pilot loses, then the scripted input check (win, Play again,
                             # loss, Title)
./game_farm --seed 1         # FARM: the pilot farms to the goal (save / load replay, rerun identical, step_us),
                             # the bad pilot reaches winter, then the scripted input check
./pcg_lab --bench --seed 1   # WFC 64x64 time and restarts, generation per floor, connectivity over 1000 seeds,
                             # biomes, hex A* on 256x256, environment step cost (make check compiles it)
```

`--sweep A B` runs the pilots over seeds A..B in each starter. Shots (offscreen): `./game_roguelike --shot r.bmp
--at play|floor2`, `./game_fourx --shot f.bmp --turn T`, `./game_farm --shot f.bmp --day D --hour H --weather W`,
each with `--menu title` and `--result win|lose`; `./game_flight --shot s.ppm --sky dawn|noon|dusk|night|HOUR
--weather clear|cloudy|rain|storm|snow|fog`; `./pcg_lab --shot p.bmp --view wfc|dungeon|biomes|hex|iso`.
Measurements are in PROCGEN, HEX-ISO and ENVIRONMENT.

By hand in a window: in Deepwell walk down the stairs (G) and watch the floor kind change; in Shardlands found a
city (F), set its build (1-4), end turns (E) and push into the fog; in Brightacre till, plant, water and sleep
through a rainy day; `./game_flight --daynight` runs the clock and the weather over the valley. Engine tests:
tests/test_pcg.odin, test_grid_hex.odin, test_env.odin; tests/starter_menus/test_fourx.odin and test_farm.odin.

### Scale (genre Phase 6)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless and without a
sound device:

```sh
./game_towerdef --seed 1     # TOWERDEF: the good pilot holds 15 waves, the bad pilot loses its lives, rerun
                             # identical, then the scripted input check (win, Play again, loss, Title)
./game_colony --seed 1       # COLONY: the good pilot reaches the second spring with three alive, the bad pilot
                             # loses the colony, then the scripted input check
./game_shmup --seed 1        # SHMUP: the waves and the boss, then the bullet-hell run (four phases, grazes)
./game_horde --seed 1        # HORDE: the good pilot holds until dawn, the bad pilot falls, every run twice,
                             # then the scripted input check (level-up picks through the bindings)
./game_city --seed 1         # CITY: the good pilot reaches 2,500 people, the bad pilot goes bankrupt, every run
                             # twice, then the scripted input check (cursor, number keys, place, fast)
./scale_lab --bench --seed 1 # SCALE lines: ECS serial / parallel, crowd grid vs brute force, grid queries,
                             # instance build, draw at 1k-40k units, the governor (make check compiles it)
./game_shmup --hell-bench    # the spatial grid against a pass over the bullet pool
```

`--sweep A B` runs the pilots over seeds A..B in each starter. Shots (offscreen):

- `./game_towerdef --shot t.bmp --wave W`;
- `./game_colony --shot c.bmp --day D --hour H --weather W`;
- `./game_shmup --hell --shot h.bmp --at phase1..4`;
- `./game_horde --shot h.ppm --at SECONDS`;
- `./game_city --shot c.ppm --month M`;
- each with `--menu title` and `--result win|lose`;
- `./scale_lab --shot s.ppm --view units|instancing|crowd|formations|quality|archetypes`;
- `./rts_skirmish --seed 1 --shot r.ppm --formations`.

`--bench` in the horde and city runs the governor in Auto on measured frames. Measurements are in SCALE.

By hand in a window:

- Lantern Tide: survive past the 60 s ring and the Warden at 100 s; watch the Quality line in the HUD step down
  as the horde grows. Settings -> Quality locks a tier.
- Riverbend: lay a street off the highway, zone homes and workshops beside it, and watch the demand bars. Hold
  Space and move to paint; F fast-forwards.

Engine tests: tests/test_ecs_archetype.odin, test_inst_scale.odin, test_crowd_scale.odin, test_quality_scale.odin;
tests/starter_menus/test_towerdef.odin, test_colony.odin, test_shmup_hell.odin, test_horde.odin, test_city.odin.

### Online (genre Phase 7)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless, without a
sound device, every socket on 127.0.0.1 with simulated latency and loss:

```sh
./fps_arena --online --seed 1   # ONLINE: two bot clients at 80 ms RTT and 5 % loss, a quiet phase after which the
                                # predicted fighters equal the server's, rerun identical, the online input check
./rts_skirmish --online --seed 1 # LOCKSTEP: two peers 120 s with the same hashes every turn, rerun identical, a
                                # planted desync found at its turn and peer
./game_moba --seed 1            # MOBA: the good pilot wins (prediction exact after the quiet phase), the bad one
                                # loses, then the scripted input check (win, Play again, loss, Title)
./game_autobattler --seed 1     # AUTOBATTLER: the good pilot places first, 0 replay mismatches, the bad one is out
./game_coop --seed 1            # COOP: three clients, the good team clears ten waves, an idle player costs the match
./net_lab --seed 1              # NETLAB: lobbies, start with credentials, matchmaking, punch, relay (make check compiles it)
```

`--sweep A B` runs both pilots over seeds A..B; `--bench` prints the RTT (50 / 100 / 200 ms) x loss (0 / 5 / 20 %)
matrix (`fps_arena --online --bench`, `rts_skirmish --online --bench`, `moba`, `autobattler`, `coop`), and
`net_lab --bench --reps N` the loopback lobby round trips. Shots (offscreen): each starter with `--menu title`,
`--result win|lose` and `--net-stats`; `./game_moba --shot m.bmp --time S`; `./game_autobattler --shot a.bmp
--round R --at shop|battle`; `./game_coop --shot c.bmp --time S`; `./rts_skirmish --online --desync-at 40
--net-stats --shot d.ppm`; `./net_lab --shot l.bmp --view lobby`. `--net-lag MS` and `--net-loss PCT` set the
simulated link for the window and shots. Measurements are in ONLINE.

By hand in a window: in Ember Crossing press F3 and watch ping, corrections and bandwidth while you push a lane;
in Lantern Watch let yourself go down and watch a bot client come over to revive you; `./game_coop --couch` plays
with a second person on the keypad.

Engine tests: tests/test_net_secure.odin, test_net_cs.odin, test_lockstep.odin, test_net_lobby.odin;
tests/starter_menus/test_moba.odin, test_autobattler.odin, test_coop.odin (whole matches with 2-3 headless
clients against the local server).

### Frontier: voxels, destruction, mods (genre Phase 9)

Printed by `--seed N` (run by `make samples` and `make templates-check`), headless, without a sound device:

```sh
./game_voxel --seed 1           # BEACON: the good pilot digs crystal, stocks blocks, pillars up and lights the beacon,
                                # the bad one digs into magma; reruns identical; the island saved to a temp folder and
                                # loaded back block for block; edits streamed out and back; input check
./game_arena --seed 1           # WRECK: the good pilot is the last car standing (seeds 1, 2, 4), the bad one drives into
                                # the barrier until wrecked; the debris budget every step; the break check; input check
./game_modkit --seed 1          # KEEP: the good pilot holds the keep and the bad one is overrun, with the example mod
                                # and without mods; the mod check (found, patched, scripted, nothing reported); input check
```

Engine tests: tests/test_voxel.odin (palette, watertight meshes, edits remesh only the touched chunks, streaming
and save / load, collision), test_fracture3d.odin (cells fill the box, a wall breaks the same way for a seed,
unsupported pieces fall, the debris budget, runtime splits, slivers), test_script.odin (the language, compile errors
with lines, every limit stops a call while the host goes on), test_mod.odin (discovery, order, conflicts, broken
mods, data merge, switches, events, timers, read-only variables, reload, a runaway mod). Starter tests:
tests/starter_menus/test_beacon_isle.odin, test_wreckyard.odin, test_modkit.odin (a broken manifest, a script that
does not compile, a runaway script and a read-only write while the game plays on; an edited script reloads).

Shots (offscreen): each starter with `--shot F.ppm --seed N` and `--menu title`, `--result win|lose`; also
`beacon_isle --view edit`, `wreckyard --view fracture`, `modkit --view mods`. Measurements are in VOXELS,
DESTRUCTION and MODDING.

By hand in a window: in Beacon Isle dig a tunnel, walk away until it streams out and come back (it is still dug);
in Wreckyard ram a wall at speed and watch what stands on the broken pieces fall; in Wisp Keep press F2, then edit
`mods/ember_rules/scripts/rules.vsc` while a round runs (it reloads), and make a syntax error on purpose (the panel
shows it with its line and the game goes on).

### Open worlds (genre Phase 8)

Printed by `--seed N` (run by `make samples` and, for the starters, `make templates-check`), headless, without a
sound device:

```sh
./world_lab --seed 1            # WORLD: a 23 km trip at 80 m/s with 20 rebases: the budget kept, no missing cell
                                # under the player, edits kept across unload / reload and save / load, rerun identical
./game_openworld --seed 1       # WILDS: the good pilot rides and lights the three beacons, the bad one falls, rerun
                                # identical, then the scripted input check
./game_survival --seed 1        # CASTAWAY: three nights survived, the bad pilot lost to the cold, the island saved,
                                # loaded, walked past the unload radius and a rebase and back; input check
./game_space --seed 1           # STARLANE: the good pilot trades round three stations and pays off the ship over
                                # hundreds of rebases, the bad one rams the station; input check
./game_extraction --seed 1      # ASHFALL: loot and extract, the bad pilot falls, the stash through a temp folder;
                                # input check
```

`world_lab --bench` adds the drawn trip (offscreen GL), `world_lab --gi-bench` the probe grid over streamed cells.
Shots (offscreen): `world_lab --seed 1 --shot w.ppm --view streaming|ground|water|underwater|gi [--hour H]`; each
starter with `--shot F.ppm --seed N` and `--menu title`, `--result win|lose`, `--at S` (Castaway also `--hour H`
and `--weather W`); the shot line adds the CPU time of the shot frames. Measurements are in OPEN-WORLD.

By hand in a window: in Emberwild ride the horse along the coast and watch the cells come in ahead; swim out and
dive; in Castaway fell a tree, walk away and come back (it stays felled), quit at dawn and continue from the
title; in Starlane dock by hand (slot under 6 m/s, nose in) and let the docking computer do the next; in Ashfall
extract once, then lose a raid and check the stash on the title.

Engine tests: tests/test_world_stream.odin, test_water3d.odin, test_world_gi.odin, test_craft.odin,
test_trade.odin, the docking test in test_flight3d.odin; tests/starter_menus/test_wilds.odin, test_castaway.odin,
test_starlane.odin, test_ashfall.odin.

## 7. Known-broken or incomplete areas

- [KNOWN-GAPS](docs/KNOWN-GAPS.md) is the authoritative list for genre depth, the campaign autopilot, 3D figures, CRPG
  inventory/character sheets and other known limitations.
- [TOOLCHAIN](docs/TOOLCHAIN.md#sdl2-over-sdl3-sdl2-compat) documents the sdl2-compat software-renderer caveat and
  which engine draws are unaffected.
- Real Windows GPU/driver coverage must be reported separately from Wine and CI.
- Downloaded-asset, Blender, Vulkan and native editor checks are NOT RUN until their prerequisites and commands have
  actually completed on the test machine.

## 8. Report a bug

First search [KNOWN-GAPS](docs/KNOWN-GAPS.md) and existing issues. Collect the exact failing command and its complete
log. Every template and starter can write a report containing engine/Odin versions, OS, CPU, GPU, arguments and the
recent log tail:

```sh
SDL_VIDEODRIVER=offscreen ./game --dump-report  # writes voidengine-report-<time>.txt and exits
VOIDENGINE_REPORT=1 ./game                       # writes a report on normal exit
```

Crashes write `voidengine-report-<time>.txt` automatically. Reports go to the working directory;
`VOIDENGINE_REPORT_DIR` selects another directory. Remove any personal paths or sensitive values that are not needed
for reproduction before attaching logs. Never attach credentials.

Open an issue at <https://github.com/Blackshield-Company/voidengine/issues/new/choose> and use this text:

```markdown
## Summary
<!-- One sentence: what broke, and where. -->

## Environment
- OS and version:
- GPU and driver version:
- Odin version (`make odin-version` on Linux; `odin version` on Windows):
- Engine commit (`git rev-parse --short HEAD`):
- KIND / sample / template:
- Native OS, CI, cross-build, or Wine:
- Clean clone or modified tree:

## Steps to reproduce
1.
2.
3.

Include the exact command line and whether this happens every time or only sometimes.

## Expected

## Actual

## Logs and crash report
<!-- Attach the complete command output and voidengine-report-*.txt, if present. -->

## Offscreen image
<!-- Attach a failing --shot image when rendering is involved, plus its exact command. -->

## Additional context
<!-- First known good commit, frequency, hardware details, or a minimal generated project. -->
```

A useful rendering report includes both the invariant/headless result and the offscreen image. A useful gameplay
report includes the seed, KIND, engine commit and whether the result repeats on that seed.
