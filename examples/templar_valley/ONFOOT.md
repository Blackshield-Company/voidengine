# Templar Valley on foot (3D-3)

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

## Controls

`./templar_valley --onfoot` spawns on the east spur road at `(100, -560)` and prints these controls:

| action | keyboard | SDL GameController |
|---|---|---|
| move | WASD / arrows | left stick, radial 0.2 deadzone and analog magnitude |
| run | left Shift | X |
| jump | Space | A |
| 45° camera snap | Q / E | right-stick left/right or LB / RB |
| zoom | Z / X | — |
| quit | Esc | — |

Controller add/remove events are handled without restarting; disconnecting clears pad state and leaves keyboard input
active. Physical controller and hot-plug verification still needs hardware; this box exercised the deterministic pad
path and compiled the SDL interactive path, not a physical device.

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

`--fixture all` runs `fixture`, `hill`, `jump`, `occlusion`, and `valley`. Their 35, 14, 15, 16, and 15 checks cover
walk/run and stop parity, keyboard/pad trajectories, slopes, walls, steps, camera clearance/retraction, occlusion,
interiors, jump ledges/ceilings/hills, stuck/fall/airborne limits, and the valley trek. Intentional jumps remain below
the existing one-second airborne limit; the jump route currently peaks at 0.73 s.

The engine tests additionally cover 50 m/s falls onto one-layer mesh and heightfield floors, 4.5 and 30 m/s thin-wall
impacts, 0.1/0.25/0.5 s frame spikes, ten seconds idle on a 30° slope, acute wedges, step overshoot/refusal, stair
snap, jump apex/buffer/coyote/no-double-jump behavior, reduced air control, ceilings, and slope/step-edge landings.

For software GL on this box:

```sh
LIBGL_ALWAYS_SOFTWARE=1 SDL_AUDIODRIVER=dummy \
  xvfb-run -s "-screen 0 1280x720x24" \
  nice -n 19 ./templar_valley --onfoot-shots /workspace/templar-void-port/shots --size 960x540
```

This writes real valley PNGs named `3d3b-standing.png`, `3d3b-walking-house.png`, `3d3b-mid-jump.png`, and
`3d3b-slope.png`. The mode exits nonzero if a capture fails, the jump frame is not airborne, or the slope frame is
not grounded above 20°.

## Remaining gaps

Valley houses still fade as whole models rather than separate roof pieces, and valley interiors exist only in the
fixture hall. The King has idle/walk presentation but no dedicated jump animation. Avoidance remains a whisker
driver, and parity is by deterministic checks rather than row-for-row Godot CSV equivalence. Trunk cylinders are
collision proxies fitted to trunk geometry, not exact root/branch meshes. 3D-4 animation and horse work is separate.
