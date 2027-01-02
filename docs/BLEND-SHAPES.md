# Blend shapes, lip-sync and talking faces

`src/core/morph3d.odin` (morph targets on `R3D_Model` primitives, weights, weight tracks, the CPU reference) and
`src/core/face3d.odin` (visemes, lip-sync, blinks, expressions, a procedural head) give characters faces that move.
The GL renderer morphs on the GPU inside the existing skinned PBR path (`gl3d_pbr.odin`); there is no second mesh or
animation system. The reference use is the talking intro of Lantern Yard (`examples/stealth_yard`, `--kind stealth`).

## Morph targets

A primitive (`R3D_Model_Prim`) may carry `targets: [dynamic]R3D_Morph_Target` (`name`, `pos` deltas, optional `normal`
deltas, one per vertex) and `weights` (its default weight per target). The morphed vertex is

```
pos    = base.pos    + sum_i w_i * target_i.pos[v]
normal = normalize(base.normal + sum_i w_i * target_i.normal[v])
```

and skinning runs on the morphed vertex (the glTF order: morph, then skin). UVs, tangents and skin weights are not
morphed.

**Loading.** `r3d_model_load` reads glTF morph targets: `POSITION` and `NORMAL` deltas of every target of a triangle
primitive (sparse accessors too, through cgltf), the names from the mesh's `extras.targetNames` (else `target0`,
`target1`, ...), the default weights from the node's `weights` or else the mesh's, and every animation channel whose
path is `weights` as an `R3D_Morph_Track` (`node`, `interp` step / linear / cubic, `count` values per key) in the
clip's new `morphs` list (next to its T/R/S `tracks`). `r3d_morph_add_target(prim, name, pos, normal)` adds a target
to a procedural mesh.

**Weights live on the pose**, so many characters share one model and one GPU upload: `R3D_Model_Pose.weights` holds
one list per primitive, filled from the defaults by `r3d_model_pose_init`.

```odin
ve.r3d_model_set_weight(&model, &pose, "smile", 0.8)           // every primitive with that target (or one: prim = i)
w := ve.r3d_model_get_weight(&model, &pose, "smile", prim)
ve.r3d_model_sample_weights(&model, &model.clips[c], t, &pose) // a clip's weights channels into the pose
ve.r3d_model_reset_weights(&model, &pose)                      // back to the mesh defaults
ve.gl3d_pbr_draw_model(r, &pbr, &gm, &pose, mat)               // draws with the pose's weights
```

`r3d_morph_apply(prim, weights, out)` is the CPU reference of the shader (tests, picking, a CPU fallback).
`r3d_morph_track_sample(track, t, out)` samples one weights track (clamped to its keys; cubic uses the glTF Hermite
tangents scaled by the key interval).

## The GPU path (GL)

`gl3d_model_upload` packs every primitive's deltas (`r3d_morph_texels`) into an RGBA32F texture buffer: texel
`(target * verts + vertex) * 2` is the position delta and the next one the normal delta. The shared skin block of the
PBR shaders (`GL3D_PBR_SKIN_BLOCK`) declares `u_morph_tex` (texture unit `GL3D_MORPH_UNIT` = 26, free in every pass),
`u_morph_n`, `u_morph_verts`, `u_morph_i[2]` and `u_morph_w[2]`, and `morph_pos()` / `morph_normal()` fetch by
`gl_VertexID`. The lit pass, the depth pre-pass and the shadow casters use them, so a talking mouth also changes its
shadow. Per draw, `r3d_morph_active` picks the up to `R3D_MORPH_MAX_ACTIVE` (8) largest non-zero weights (|w| > 1e-4),
largest first; a primitive with no active target pays one uniform and a branch. `GL3D_Pbr.morph_draws` counts the
morphed draws.

Limits: at most 8 targets active per draw (a face rig with more must budget); instanced draws do not morph (they share
one pose); the foliage and skinned motion-vector passes do not apply the morph (TAA sees a talking mouth as unmoving
skin, which only matters for fast, large deltas); targets * vertices * 2 must stay under the device's texture buffer
size (65536 texels is the GL 3.3 minimum; desktop drivers allow millions; the procedural head uses 48880).

## Faces (`face3d.odin`)

A face is driven through eight named shapes, `R3D_Face_Shape`: `jaw_open`, `wide`, `round`, `closed` (the mouth),
`blink_l`, `blink_r`, `smile`, `brow_up` (`R3D_FACE_SHAPE_NAMES`). Any model whose primitive has targets with those
names can be driven (`r3d_face_bind` picks the primitive with the most of them); `r3d_face_head_build` makes one.

Layers, summed each frame by `r3d_face_eval(face, t)` into `face.weights`:

- **Speech from text.** `r3d_visemes_from_text(&keys, text, start, cps)` gives one key per sound at the dialogue
  typewriter's rate (letter i at `start + i / cps`): eight visemes (`Rest`, `AA`, `EE`, `OO`, `MBP`, `FV`, `LTD`, `S`),
  digraphs merged (`th`, `sh`, `ch`, `ph`, `oo`, `ou`, `ee`), doubled letters held, a rest at spaces and punctuation and
  at the end. `r3d_viseme_mouth_at(keys, t)` crossfades each key in from the one before over 70 ms (smoothstep) into
  the four mouth weights (`R3D_VISEME_MOUTH`). `r3d_face_say(face, text, start, cps)` does both for a face.
- **Speech from audio.** `r3d_lipsync_from_pcm(samples, rate, hop)` analyses a voice clip into an
  `R3D_Lipsync_Track` (60 frames a second by default): the RMS loudness through an attack (25 ms) / release (70 ms)
  envelope, normalised by the clip's loud level (the 90th percentile of the voiced frames) and gated below 8 % of it,
  opens the jaw; the share of energy above 1.5 kHz (a one-pole band split) spreads the lips when bright (EE, S) and
  rounds them when dark (OO). `r3d_face_say_audio(face, &track, start, mode)`: `Audio` uses the track alone, `Both`
  keeps the text's mouth shapes and lets the voice's loudness open or shut them (`0.25 + 0.95 * level`; lips meet in
  the voice's pauses). The track is analysed from the same samples the audio stream plays, and sampled on the same
  clock as the sequence, so mouth and sound agree; shots and exports, which run without a device, get the same mouths.
- **Blinks.** `r3d_face_blink_at(seed, t)`: deterministic from the seed, the first within 0.5 to 2.5 s, then every 2.2
  to 5 s, each 70 ms closing, 40 ms shut, 110 ms opening. `face.blinks = false` turns them off.
- **Expressions.** `R3D_Expression` (`Neutral`, `Smile`, `Surprise`, `Stern`; `r3d_expression_shapes`) crossfaded by
  `r3d_face_set_expression(face, e, t, fade)`. Speech adds to the mouth; a rounded mouth flattens a smile.

`r3d_face_write(face, &pose)` copies the weights into the bound primitive's pose weights; `r3d_face_hush` stops
talking. Everything is a pure function of time, so seeking a cutscene or baking it offline gives the same face.

## The procedural head

`r3d_face_head_build(&model, style) -> R3D_Head_Parts` builds a stylised head into any model, no asset files: a polar
grid (44 rows denser over the face, 64 columns denser at the front) with doubled rows along the eye and mouth lines
whose quads are left out inside the eye and mouth windows, so lids and lips are real slits; eyeballs (sclera, iris,
pupil in vertex colours) sit under the lid slits; a dark mouth pocket with a band of upper teeth and a tongue sits
behind the lip slit; a hair cap; a neck tube blended over two joints (`neck`, `head`) of its own skin, so a nod is
skinning while the face is morphing. Every target is the head surface evaluated with one parameter changed minus the
rest pose (lids pushed open in the rest pose and closed by the blink targets, the jaw turning about a hinge in front
of the ears, the lip band moving sideways for `wide` and `round`, the mouth corners for `smile`, the brows for
`brow_up`), with normal deltas from the regenerated normals and the doubled rows welded where they meet. 3055 vertices
on the face, 8 targets. `R3D_Head_Style` sets the scale (1 = a 0.25 m head) and the skin, lip, hair, iris and brow
colours.

## Where it is wired

**Lantern Yard** (`examples/stealth_yard`): the handler and the agent wear the head (two styles) on their box bodies.
`intro_faces` (`intro.odin`) runs each frame of the intro (and after a seek, and per frame of the export): the line on
screen (`r3d_seq_line_at`) gives its speaker `r3d_face_say` at the typewriter's 18 characters a second plus the
lip-sync track of that line's generated voice (`voice_samples`, the murmur the audio stream plays) in `Both` mode; the
other face listens and blinks; the handler stays stern, the agent lifts its brows at its question and smiles at the
last line. `draw_head` (`render.odin`) nods the head joint while talking and draws through `gl3d_pbr_draw_model` with
the pose. The agent keeps the head (and blinks) in play. `--view faces` draws the nine-head grid.

## Tests and checks

- `tests/test_face3d.odin`: a glTF written in the test (a triangle with two targets, names, default weights and a
  linear weights clip in a base64 buffer) loads back with its deltas, names and track, the clip drives the pose and
  the CPU morph matches the formula, the weight API and the GPU texel layout; the active-target pick; step, linear and
  cubic weight tracks; viseme timing (keys at the typewriter's times, digraphs, crossfades, the rest at the end);
  lip-sync from samples (silence shut, a dark tone round, a bright tone spread, the release); blinks (count, length,
  determinism per seed); the head (eight targets, the jaw moves only the lower face, a blink only one side, the
  texel budget) and the face controller (speech, expression crossfade, pose write, a silent voice keeps the jaw low).
- `stealth_yard --seed N` prints `FACE`: the intro played twice; every line's speaker opens the jaw (the smallest
  per-line peak is 0.41), the listener's jaw stays at 0.01, both mouths are shut mid-way
  between lines, both faces blink 5 times, the handler's loudest frame opens the head's mouth 24.5 mm through the CPU
  morph, and the rerun matches.

## Measurements

Morph cost (a throwaway benchmark: 400 draws of the head model with no active target and with all 8 active, best of
5, `glFinish` around each batch; AMD Ryzen 7 9800X3D iGPU, radeonsi, offscreen): 23.5 microseconds more per morphed
head draw (0.024 ms per head per pass), so a talking head in the lit pass and three shadow cascades costs about
0.1 ms a frame. `r3d_face_eval` is under 0.1 microseconds per face; the CPU reference `r3d_morph_apply` takes
0.038 ms for the head with all 8 targets.

## Gaps

- **Vulkan:** the shader path is shared. The Vulkan port of the PBR programs maps `u_morph_tex` to set 1, binding 26
  (a uniform texel buffer) and `make vk-port-check` compiles all 96 stages, but `vk3d` has no model / PBR path yet (it
  draws sprites, meshes and the HUD), so nothing morphs on Vulkan until that path lands (docs/VULKAN-PORT.md).
- No per-vertex sparse upload: weights change per draw, deltas are static after upload.
- Tangents are not morphed (normal maps on a strongly morphed area shade slightly off).
- The lip-sync analyses a clip ahead of time; there is no live tap on the mixed output (a streamed or recorded voice
  needs its samples first). The text visemes are letter based, not phoneme based (English spelling heuristics).
- The motion-vector passes ignore the morph (see the limits above).
- Spring bones (hair, cloth tails) are not done; see docs/KNOWN-GAPS.md.
