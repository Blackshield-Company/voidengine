# Templar Valley on foot and riding (3D-3/3D-4)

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
| mount / dismount | E / Y | Y, or X when near the horse (riding: X is gait up) |
| gait down while riding | left Ctrl | B; low analog stick also steps down |
| jump on foot | Space | A |
| 45° camera snap | Q / C | right-stick left/right or LB / RB |
| riding horizon / elevated pitch | R / V | right-stick up / down |
| zoom | Z / X | — |
| quit | Esc | — |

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

## Remaining gaps

Jump and rider poses remain procedural rather than authored clips, and trot/canter are explicit source blends rather
than separate captured gaits. IK does not align foot orientation to the ground normal and assumes rigid, direct
upper/lower leg parenting. Horse collision uses static-world sweeps; exact trajectories are deterministic but not
bit-identical to Godot physics. Avoidance remains a simplified whisker driver, and the riding route omits Godot's random
waypoint jitter. The keeper test route models cell eviction explicitly; real cell streaming belongs to 3D-5, and full
telemetry-schema/tooling parity belongs to 3D-7. Valley houses still fade as whole models, valley interiors are
fixture-only, trunk cylinders are fitted proxies, and physical gamepad hot-plug needs hardware verification. PNGs were
captured with llvmpipe and checked by their scene-state gates; they are functional evidence, not a GPU look review.
