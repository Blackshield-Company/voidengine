# Lantern Yard (`--kind stealth`)

A small third-person stealth round in a walled yard at night. Cross three courts to the lit gate in the east wall while four guards walk seeded patrols. Crouch behind low walls, take cover and peek, vault low cover, or take a guard down from behind. Guards use sight cones, collision-tested line of sight, hearing and a shared behaviour tree; a fully aware guard catches you. Bodies can be found and make the other guards search harder.

**Win:** reach the east gate without being caught. **Lose:** a guard becomes fully aware of you, or dawn arrives after eight minutes. The shared title, pause, settings, controls and result menus support Play again and Title.

## Controls

| Action | Keyboard / mouse | Pad |
| --- | --- | --- |
| Move / look | WASD / mouse | Left / right stick |
| Crouch (toggle) | C or Left Ctrl | B |
| Run | Left Shift | Left-stick button |
| Take / leave cover | Space | A |
| Peek while in cover | Right mouse | Left trigger |
| Vault low cover | E | Y |
| Takedown | F or left mouse | X |
| Swap shoulder | Q | Right shoulder |
| Skip the intro | Enter or Esc | A or Start |
| Pause | Esc | Start |

The first round opens with a skippable in-engine cutscene: an arc-length camera rail, dialogue-derived subtitles, generated voices and cues on the audio-stream clock, character clip/move tracks, and a blend back to the shoulder camera. The handler and the agent talk with blend-shape faces (engine `face3d.odin`): visemes from each line's text at the subtitle typewriter's rate, gated by a lip-sync track analysed from the same generated voice the audio stream plays, plus blinks and expressions (the handler stern, the agent surprised at the question and smiling at the last line). Later rounds go straight to the countdown.

You, the guards and the handler are Quaternius' King without his crown (CC0, `assets/character.glb`; in the engine tree the sample reads templar3d's copy, see its ASSETS.md) on the engine's `ve.r3d_character_*`: idle, walk and run from each controller's speed, the takedown laid over it, a ragdoll for a guard who goes down (`cast.odin`). The model has no crouch clip, so crouching lowers the hips and bends the back and the ground IK folds the knees. You and the handler wear the intro's talking heads. The yard stays dark; two short lights follow only you (`hero_light` in `render.odin`), and the guards do not see by them. Put your own rigged model in its place, with its bone and clip names in `cast_init`.

## Checks and evidence

```sh
stealth_yard --seed 1
stealth_yard --input-check --seed 1
SDL_VIDEODRIVER=offscreen stealth_yard --shot game.ppm --size 1280x720
SDL_VIDEODRIVER=offscreen stealth_yard --shot title.ppm --menu title
SDL_VIDEODRIVER=offscreen stealth_yard --shot win.ppm --result win
SDL_VIDEODRIVER=offscreen stealth_yard --shot cover.ppm --view cover
SDL_VIDEODRIVER=offscreen stealth_yard --shot guard.ppm --view guard
SDL_VIDEODRIVER=offscreen stealth_yard --shot takedown.ppm --view takedown
SDL_VIDEODRIVER=offscreen stealth_yard --shot rail.ppm --view intro --at 4.2
SDL_VIDEODRIVER=offscreen stealth_yard --shot talk.ppm --view talk --at 13.6
SDL_VIDEODRIVER=offscreen stealth_yard --shot faces.ppm --view faces
SDL_VIDEODRIVER=offscreen stealth_yard --cutscene intro.vev --size 1280x720
```

`--seed` checks patrol determinism and collision, the complete and skipped intro, collision-derived cover / peek / vault, then runs the real menu and binding script twice. The careful pilot uses the southern route on odd seeds and northern route on even seeds, wins with takedowns, selects Play again, and a careless runner is caught before returning to Title. `make samples`, `make templates-check` and `make new NAME=... KIND=stealth` include the starter; its `scenes/` data is copied into generated games.

`--seed` also takes two guards down and checks their ragdolls (`RAGDOLL`: settle time, sleep, joint error, nothing under the floor, rerun identical). A takedown switches the guard to a ragdoll in the yard's body world (engine `ragdoll3d.odin`).

`--seed` then plays the intro twice for the faces (`FACE`): every speaker's jaw opens on its lines, the listener's stays shut, both mouths shut between lines, both faces blink, the handler's loudest frame opens the procedural head's mouth through its blend shapes (CPU morph), and the rerun matches. `--view faces` draws the head nine times: the rest pose and each of the eight shapes at weight 1.

**Known gap:** the scripted careful pilot is a simple wait-and-sneak script, not a planner. It wins on seeds 1, 2, 7 and 9 (the samples, templates and gate use 1 and 2); on other seeds a guard's starting point puts it at a gap the pilot crosses and it is caught, and the check reports `FAIL the careful pilot was caught`. The game itself plays on any seed.
