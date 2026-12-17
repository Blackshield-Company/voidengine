# Templar Valley on foot and riding (3D-3/3D-4, legs 3D-5)

## Collision

`src/core/collide3d.odin` provides heightfield triangles, static triangle meshes, capsule/sphere sweeps, depenetration,
rays, and ground probes. Houses and clutter use every non-degenerate triangle from their actual static glTF primitives;
there is no mesh decimation. Trees use a closed eight-sided, 28-triangle tapered cylinder fitted to the lower and upper
trunk vertices of each tree model. Roots, branches, and foliage are not separate colliders.

Each unique model has one local BVH. Prop instances have world transforms and world bounds in a second BVH. A query
visits only overlapping instances, transforms the query into local space, and transforms only candidate triangles back
to world space. This avoids duplicating the 12.30 million logical instanced triangles while retaining full house and
clutter geometry.

Measured on this box (triangle/BVH/instance storage, excluding terrain, occluders, scratch, and render assets):

| collider set | triangles | stored size | build | valley sim |
|---|---:|---:|---:|---:|
| bounds hulls + fixed 0.6 m trunk boxes | 418,548 | 28.76 MiB | 195 ms | 0.0041 ms/step |
| full house/clutter meshes + fitted trunk cylinders | 12,298,930 logical / 20,626 unique | 7.39 MiB | 52–57 ms | 0.0045 ms/step |

The logical total is 6,203,600 building, 5,353,890 clutter, and 741,440 trunk triangles across 34,879 instances.
The valley avoidance probe is 3.0 m long with radius 0.46 m so the deterministic trek clears real roadside geometry.

## Controller tuning

`ve.r3d_kcc_default()` in `src/core/kcc3d.odin` is the tuning surface. The capsule feet are at `pos`.

| fields | defaults |
|---|---|
| `radius`, `height` | 0.4 m, 1.8 m |
| `walk_speed`, `run_speed` | 1.6, 4.5 m/s |
| `accel`, `decel` | 20, 30 m/s² |
| `gravity`, `max_fall` | 9.8 m/s², 50 m/s |
| `max_floor_deg`, `snap_len`, `step_height`, `skin` | 45°, 0.6 m, 0.35 m, 0.01 m |
| `jump_height`, `coyote_time`, `jump_buffer_time`, `air_control` | 1.0 m target, 0.1 s, 0.1 s, 0.35 |
| `max_step_dt` | 1/60 s |

Frame spans are limited to 0.5 s and subdivided to `max_step_dt`. Semi-implicit integration gives the default jump a
roughly 0.96–0.97 m measured apex. Call `ve.r3d_kcc_request_jump()` for a press. Jumping has no double jump, buffers
one press through landing, allows coyote jumps only after walkable ground, uses reduced air acceleration, refuses
non-walkable slopes, and zeroes upward velocity on ceilings. Ground landings do not bounce or trigger step-up.

Step probes may look beyond the requested motion to validate a landing, but applied horizontal movement is capped to
the requested amount. A 0.30 m step is accepted without the old 0.20 m over-advance; a 0.40 m step is refused.
Down-step snapping keeps floor state stable at stair lips.

## Animation graph and King

`src/core/anim3d.odin` is the backend-independent graph: clip and 1D blend-space states, ANDed transition conditions,
smoothstep crossfades with interruption snapshots, normalized phase synchronization, loop-aware root translation/yaw
extraction, normalized markers, and masked additive/override pose layers. A blend point records authored speed and
optional stride; otherwise stride is authored speed times clip duration. Shared phase rate is actual speed divided by
the blended stride, so endpoint playback is `actual_speed / authored_speed` and both source clips keep the same phase.

`src/core/king3d.odin` loads Idle/Walk/Run and classifies actual KCC horizontal speed as idle below 0.15 m/s, walk from
0.15 to below 3.0, and run from 3.0 upward. Yaw rate selects turn-in-place below 0.15 m/s. Walk/run poses share phase
and use speed-matched playback. Foot markers at phases 0.25 and 0.75 produce deterministic footstep events.

King has no jump clip. Takeoff, airborne, fall, and landing therefore use a procedural pose over the graph: pelvis
crouch/squash, spine and arm compensation, leg tuck, and detached foot-control adjustment driven by vertical velocity,
actual jump count, air time, and landing. No clip was downloaded. Two-bone IK in `src/core/ik3d.odin` supports both
attached end joints and King's root-parented `Foot.L/R` controls. Grounding raycasts each foot, applies a capped pelvis
drop, and disables correction in the air. The real-rig 25° test measures 0.000 m endpoint error with a 0.0563 m pelvis
correction; the generic slope fixture measures 0.00000003 m.

## Horse, mounting, and fade

`src/core/horse3d.odin` uses two upright radius-0.4 m, height-1.7 m capsule proxies at local z ±0.7 m. It ports the 30°
climb limit, 15° fast-gait slope cap, acceleration 4 / braking 9 / blocked braking 18 m/s², 0.6 s release step-down,
0.45 s halt presentation, pivot-before-walk, quiet held stops, and 20° hold-release direction threshold.

| gait | target m/s | minimum turn radius m | visual source |
|---|---:|---:|---|
| halt | 0 | 0 | Idle |
| walk | 1.8 | 1.5 | Walk |
| trot | 4.0 | 4 | synthetic: 2/3 Walk + 1/3 Gallop |
| canter | 7.0 | 8 | synthetic: 1/3 Walk + 2/3 Gallop |
| gallop | 12.0 | 16 | Gallop |

The source clips share normalized phase, use speed/nominal playback clamped to 0.5–1.4, and crossfade for 0.15 s.
Trot and canter are synthesized because `horse.glb` contains Idle, Walk, and Gallop but no separate trot/canter clips.
The real asset is 2,182 triangles and 50 skin joints, below the 25,000-triangle/64-bone limits.

`src/core/ride3d.odin` implements 0.9 s smoothstep mounting and 0.8 s dismounting. Mount requires a horse within 2.5 m,
height difference at most 1.5 m, speed at most 1.9 m/s, and clear sight. Dismount tries horse-local left (-1.4 m), right
(1.4 m), then behind (2.4 m), with ground within 1.5 m and standing-capsule clearance. No-horse, cliff, and low-clearance
refusals are counted. The rider follows the animated saddle with the seated pose.

The realistic knight on the realistic horse (`rider_seat.odin`): the seated base is the authored Ride clip (the
controller's generic seat bends Idle and moved the sheathed sword with the arms); each leg is solved to its stirrup tread
(ball of the foot on the tread, heel down, knee forward and out), the long-legged seat of the period, and the hands
take the reins over the withers. `horse_h1.glb` hangs each stirrup leather from a hinge joint (`Stirrup.L/R`), swung
out 0.24 rad under the seated rider so armoured shins clear the flap and girth. The scabbard (joint `sword`) hangs
steeply on foot and down the flank when mounted; the sheathed sword (`Blade`, under the right wrist) is put back into
it after every pose change of the frame. On foot the upper arms are carried 0.16 rad out so the elbow cops clear the
faulds. The Templar kit rides with it: the heater shield (joint `Shield`, on the left forearm) is turned 0.55 rad
point-out and 6 cm off the thigh in the saddle; the surcoat's split back panels (`Skirt.L/R`, hinged at the back of
the belt) swing with the thighs on foot and lift 1.2 rad back over the croup when seated. The knight's size comes from
`KNIGHT_FRAME_HEIGHT` (1.9 m, the model's frame), not from its bounds, which shrank when the plumed helmet gave way
to the great helm. `clip_meter.odin` measures penetration in the showcase runs (`CLIP` lines, per pair and phase: on foot,
climbing, seated): the knight's LOD1 vertices, skinned on the CPU, against radial cross-section profiles of the
horse's trunk and saddle and of the knight's own torso, thighs and shins built from the current pose (the surcoat and
shield have their own pairs: horse/surcoat, horse/shield, shield/torso, shield/legs). `--showcase seat`
films the seated rider close from four sides and at each gait.

Climbing on and off (`mount_push.odin`, `mount_gear.odin`), from either side (the off-side climb is the CMU clip
mirrored): the horse's trunk and saddle profile is rebuilt from its current pose each frame; the knight's root is
pushed out of it before the foot and hand IK, and the surcoat panels (front `SkirtFront.L/R` and back `Skirt.L/R`),
the scabbard and the shield turn by the smallest angle that clears it. The shield is slung on the back by its guige
for the climb (in a torso frame built from joint positions, so the mirrored clip carries it too) and comes back to
the arm after the settle. The clip meter's phases split the near and the off side (`Mount`, `Mount_Off`) and the
first 1.5 s in the saddle (`Settle`).

The riding camera blends for 0.4 s, uses a 2.6 m pivot and 18 m default zoom, and smooths requested pitch with a 0.12 s
time constant. Pitch is clamped to 20–55° while riding and returns to exactly 55° on foot. Non-riding routes assert a
minimum of 55°. Velocity look-ahead is `velocity / 12 * 3`, capped at 3 m. Camera ground clearance remains enforced
while the boom retracts or recovers, including non-monotonic terrain along the boom.

A parked riderless horse beyond 200 m fades out for 0.5 s before its record is stashed. Returning within 180 m restores
position, yaw, readiness, and physics from that record and fades in from hidden for 0.5 s. Reversing a fade continues
from its current alpha; mounting finishes a restore fade immediately. The `leave` route explicitly models a cell eviction
only after the horse is stashed and verifies that the horse record survives it.

## Controls

`./templar_valley --onfoot` spawns on the east spur road at `(100, -560)` and prints these controls:

| action | keyboard | SDL GameController |
|---|---|---|
| move / riding steer | WASD / arrows | left stick, radial 0.2 deadzone and analog magnitude |
| run on foot / gait up while riding | left Shift | X |
| mount / dismount | E | Y, or X when standing still near the horse (X while moving is run; riding: X is gait up) |
| gait down while riding | left Ctrl | B; low analog stick also steps down |
| jump on foot | Space | A |
| 45° camera snap | Q / C | right-stick left/right or LB / RB |
| riding horizon / elevated pitch | R / V | right-stick up / down |
| zoom | Z / X | — |
| blows (`--duel`): cut, backhand, overhead, thrust | F, G, T, Y | — |
| guard (`--duel`, held; + W high, A left, D right) | H | — |
| quit | Esc | — |

Live play starts the follow camera at 7.5 m and lets Z zoom in to 4.5 m (X out to 20 m); the scripted routes
and shot modes keep the Godot-parity 8-20 m range and the 14 m default (`R3D_FOLLOW_PLAY_ZOOM_*` in follow3d.odin).
At 55 deg pitch and 70 deg FOV the knight is about 40 px tall at 14 m in a 734 px window, about 75 px at 7.5 m.

The orbit viewer's debug keys (F free-fly, 1/2/3 legacy gaits) are ignored while on foot.

Bindings are data (`ONFOOT_CONTROLS` in onfoot_play.odin, src/core/input_actions.odin): `--controls FILE` overrides
actions, one `action: KEY PAD_BUTTON ...` per line (e.g. `jump: J PAD_A`); an unknown name stops with the line number.

Rendering options: `--look templar_dusk|clear_day` and `--quality low|medium|high` (see docs/RENDERING-LOOK.md).
In the day looks a narrow warm spot from the camera's side fills each knight's chest (`char_fill` in main.odin: the
light the sunlit ground would bounce onto the white surcoat); `--no-char-fill` and `--char-fill S` compare it.

## Foot combat

`./templar_valley --duel` starts on foot (as `--onfoot`) with a sparring knight of the order on the spur road at
`(118, -561)`. Walk up to him and the bout starts (`foot_duel.odin`): the engine's melee duel (src/core/melee_duel.odin,
the one dusk_chapel's guardian fights), directional blows, shield and sword guards, timed parries and ripostes,
stamina, glancing blows on plate. He fences with a `Duel_Brain`; both knights' arms are posed by the fencing layer
(`foot_duel_pose.odin`, the same as dusk_chapel's) and what each telegraphs (`duel_tell`: the side read while timing a
parry, the parry, the riposte) is captioned over his head. The beaten knight goes down (the player yields) and after
6 s the bout can start again. `--showcase duel DIR` films a bout with a second brain on the player's side (seed
`SD_SEED`, `--duel-seed N`); it fails unless the player wins and the sparring knight parries and ripostes at least once.
Off unless `--duel` or the duel showcase: the fixture routes and other showcases do not see him.

Full stick magnitude raises the riding gait after a 0.35 s cooldown; a low nonzero magnitude lowers faster gaits.
Controller add/remove events are handled without restarting; disconnecting clears pad state and leaves keyboard input
active. Physical controller and hot-plug verification still needs hardware; this box exercised deterministic pad input
and compiled/ran the SDL interactive path, not a physical device.

## Routes, shots, and gates

```sh
nice -n 19 make test
nice -n 19 make check
nice -n 19 make templar_valley
./templar_valley --fixture all
./templar_valley --fixture jump
./templar_valley --fixture all --csv /tmp/onfoot-csv
./templar_valley --onfoot
./templar_valley --bench-onfoot 1800
./templar_valley --fixture-shots /tmp/fixture-shots
./templar_valley --onfoot-shots /tmp/valley-shots --size 960x540
```

`--onfoot-shots` saves every shot twice: the gameplay camera (`<name>.png`) and a close over-the-shoulder third-person
camera at the same moment (`<name>-close.png`, `close_camera` in onfoot_play.odin) for marketing-style framing.

`--fixture all` runs eight deterministic routes. Counts include common animation-state/timing and on-foot-pitch checks:

| route | checks | coverage |
|---|---:|---|
| `fixture` | 38 | walk/run/stop and keyboard/pad parity, slopes, walls, steps, boom recovery, speed/state animation |
| `hill` | 17 | 25° traversal and all-yaw camera clearance, non-walkable 50° bank, animation |
| `jump` | 18 | ledges, ceiling, 25° landing, exactly three jumps, procedural animation state |
| `occlusion` | 19 | readability, fades/cuts, interiors, camera zoom/pitch, animation |
| `valley` | 18 | real valley trek, collision, occlusion, slope and camera clearance, animation |
| `ride_fixture` | 41 | four mounts/dismounts, gait speeds, turn radii, ramp cap, quiet cliff/no-horse/low-clearance stops |
| `ride` | 27 | seven real-valley laps, duration/cells, all gaits, 25° riding pitch and 55° restoration |
| `leave` | 26 | park, 0.5 s stash fade, absence, restore position/yaw, 0.5 s restore fade, remount |

All animation rows align one-to-one with fixed-step telemetry. Locomotion rows must match idle < 0.15 <= walk < 3.0 <=
run m/s; threshold bands and non-locomotion mount/jump/turn states follow the Godot checker. Intentional jumps remain
below the one-second airborne limit; the jump route peaks at 0.73 s. `--csv DIR` writes `onfoot-ROUTE.csv`, matching
`.anim.csv` files, and `.horse.csv` for riding routes. Animation/horse timing-cost columns are currently zero placeholders.

The 213 engine tests additionally cover graph determinism/root motion/layers, real King transitions and events,
reachable/unreachable and detached-control IK, horse speed/radius/slope/edge cases, mount refusal and landing order,
fade reversal/restoration, 50 m/s falls, thin walls, frame spikes, acute wedges, steps, and KCC jump buffering/coyote rules.

For software GL on this box:

```sh
LIBGL_ALWAYS_SOFTWARE=1 SDL_AUDIODRIVER=dummy \
  xvfb-run -s "-screen 0 1280x720x24" \
  nice -n 19 ./templar_valley --onfoot-shots /workspace/templar-void-port/shots --size 960x540
```

This writes eight real-valley PNGs: the 3D-3 `3d3b-standing`, `3d3b-walking-house`, `3d3b-mid-jump`, and `3d3b-slope`
views plus `3d4-walking.png`, `3d4-mid-jump.png`, `3d4-gallop.png`, and `3d4-dismount.png`. The mode exits nonzero on
a failed write or invalid scene state: jumps must be airborne with a procedural pose, walking must use the locomotion
state, gallop must be mounted at 11.8 m/s or faster, and dismount must finish beside a present horse.

## Leg rig and grounding (3D-5)

Playtesting showed knees bending backwards, feet skating and soles sinking, on foot and mounted. `--leg-shots DIR`
(`leg_shots.odin`, use `--size 1280x720`; templar_valley --leg-shots) renders side/3-4 close-ups (plus rear when mounted) of standing, walking,
running, mid-jump, landing, the ~25 deg slope and mounted idle/walk/gallop, and prints `LEG` lines from
`r3d_king3d_leg_metrics`: `knee_fwd` (knee offset from the hip-ankle line along the facing, < 0 = bent backwards) and
`sole` (lowest sole point above the ground, < 0 = sunk). Sole points are the lowest rest-mesh vertices skinned to each
foot. Root causes and fixes:

- King faces +Z in model space, but the ground IK pole sat 1 m behind the knee (-Z), so every grounded solve folded the
  knees backwards (stand -0.11 m, walk -0.24 m, run -0.40 m). The pole is now `R3D_KING3D_FORWARD`.
- Ground IK pulled each foot bone to `ground + 0.02 m` every frame, swing feet included, and ignored that the foot bone
  sits 2.6 cm above the sole and that a flat foot on a slope buries its heel or toe (walk -0.13 m, slope -0.08 m). Feet
  now keep their animated height above the ground below them (flat ground leaves the clip untouched); feet whose
  animated sole is under `plant_height` (6 cm) are turned onto the ground normal and their lowest sole point is put on
  the ground plane.
- Blend points used the KCC speeds as clip speeds, but the clips' planted feet travel 1.36 (Walk) and 2.95 (Run) model
  units/s, so at 1.6 and 4.5 m/s the stance foot skated ~0.3 and ~1.6 m/s. `r3d_king3d_clip_ground_speed` measures
  the stance speed at init and the blend strides use it times the model scale (`r3d_king3d_init(..., model_scale)`;
  the routes pass `onfoot.rider_model_scale`; the realistic knight's mocap clips use `r3d_king3d_use_median_strides`: the
  median of the band's stance speeds, since the band also holds the heel strike and toe roll, which read the mocap
  walk 23 % slow, so it played too fast and slid; the run is blended with a phase offset that lines its left-foot
  stance up with the walk's). A stance-foot lock then holds a planted foot where it touched down
  (released after the foot lifts and eased back over a few frames; a lock trailing the clip by more than 0.25 m, e.g.
  after a teleport, re-plants under the foot), which takes the residual planted slide from 0.17/0.64 m/s to about
  0.05 m/s at walk/run speed.
- `Foot.L/R` are Root children (IK controls), so the seated and jump poses rotated thighs and shins while the feet
  stayed at the Idle positions: mounted feet hung through the horse's belly and crouches detached the shin from the
  foot. Feet now ride on the shins after seated/air rotations (`king3d_carry_feet`), and takeoff/landing crouches drop
  the pelvis and bend the knees forward with two-bone IK onto the planted feet.

`tests/test_king3d.odin` walks the real rig over flat and 25 deg ground at 0, 1.6 and 4.5 m/s and requires
knees never behind the hip-ankle line, planted soles above -2 cm and mean planted-foot slide under 0.1 m/s, and
checks the seated legs bend forward with the feet carried on the shins. After the fix the leg shots read knee_fwd
+0.07..+0.31 m in every pose and sole 0.000 m standing on flat ground and on the slope (llvmpipe captures).

## Audio (interactive play)

`sound.odin`: footsteps and hoof beats through the engine's positional audio (`audio_spatial.odin`), with sounds
synthesised in code (`audio_synth.odin`; nothing to fetch). Rider steps come from the King controller's `Footstep`
and `Land` events (one sim step at a time); hoof beats from the horse clip phase crossing the footfall phases of the
current gait: four-beat walk (0, .25, .5, .75), two-beat trot (diagonal pairs land together), three-beat canter
(0, .18, .36) and four-beat gallop (0, .1, .32, .42). The listener is the follow camera, so the player's own steps keep
full volume out to the camera distance. Benches, shots and the headless fixtures stay silent (deterministic).

## Remaining gaps

Jump and rider poses remain procedural rather than authored clips, and trot/canter are explicit source blends rather
than separate captured gaits. Foot orientation follows the ground normal only for planted feet; the seated leg angles are hand-tuned
rotations checked against shots, not a measured stirrup/barrel fit; landing (squash) skips ground IK, so a landing on
uneven ground can float or sink a few cm for 0.24 s; there is no headless step fixture for the legs yet. Horse collision uses static-world sweeps; exact trajectories are deterministic but not
bit-identical to Godot physics. Avoidance remains a simplified whisker driver, and the riding route omits Godot's random
waypoint jitter. The keeper test route models cell eviction explicitly; real cell streaming belongs to 3D-5, and full
telemetry-schema/tooling parity belongs to 3D-7. Valley houses still fade as whole models, valley interiors are
fixture-only, trunk cylinders are fitted proxies, and physical gamepad hot-plug needs hardware verification. PNGs were
captured with llvmpipe and checked by their scene-state gates; they are functional evidence, not a GPU look review.
