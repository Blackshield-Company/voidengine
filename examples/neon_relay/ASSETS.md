# Assets

Neon Relay ships no third-party files. Everything is made by this project:

| What | Where | How |
|---|---|---|
| Sprites (merc, security droid, data core, metal panels, server racks, grating, neon tubes, skyline window, holo sign) | `art.odin` | hand-made pixel rows + palettes, turned into textures with the engine's `pixel_sprite_texture` |
| Backdrop (night sky, horizon haze, two layers of city towers with lit windows, rain), bolts, glows, sparks | `render.odin` | drawn in code |
| Sound effects (steps, landing, blaster shots, hits, hurt, explosion, data core, UI beep) | `render.odin` | generated at start-up with `audio_sfx_register` / `audio_synth_register` |
| Music | `render.odin` | generated at start-up with `audio_music_register_style(.Synth_Pulse)` (seed 7, 112 bpm) |
| Font | engine | the engine's own HUD font |

| File | Source | Author | Licence | sha256 |
|---|---|---|---|---|
