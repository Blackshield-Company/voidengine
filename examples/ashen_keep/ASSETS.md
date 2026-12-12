# Assets

Ashen Keep ships no third-party files. Everything is made by this project:

| What | Where | How |
|---|---|---|
| Sprites (templar, guard, relic, bricks, ledge, torch, window, banner) | `art.odin` | hand-made pixel rows + palettes, turned into textures with the engine's `pixel_sprite_texture` |
| Backdrop (sky, stars, moon, hills, tower), torch glow, sparks | `render.odin` | drawn in code |
| Sound effects (steps, landing, swing, hit, hurt, death, pickup, click) | `render.odin` | generated at start-up with `audio_sfx_register` |
| Music | `render.odin` | generated at start-up with `audio_music_register` (seed 11, 84 bpm) |
| Font | engine | the engine's built-in bitmap font |

| File | Source | Author | Licence | sha256 |
|---|---|---|---|---|
