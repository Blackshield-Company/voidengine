# 2D rigid bodies (genre Phase 4, P2D)

`P2D_World` (src/core/physics2d.odin) is a rigid-body world for 2D games. It sits next to collision2d.odin
(tile grids, AABB sweeps, character movement) and keeps its conventions: units are pixels, y grows down,
angles are radians, and a positive angle turns +x toward +y (clockwise on screen). collision2d stays the tool for
tile-based character controllers. P2D is for things that tumble, swing, bounce and stack. It uses the same
solver ideas as the 3D world (docs/PHYSICS3D.md): sequential impulses, warm starting by feature id, Baumgarte
with a slop, island sleeping. The code is separate because 2D has no quaternions or inertia tensors.

```odin
w: ve.P2D_World
ve.p2d_world_init(&w)                                   // gravity {0, 980} px/s^2
defer ve.p2d_world_destroy(&w)
ground := ve.p2d_add_box(&w, {400, 580}, {400, 20}, mass = 0)   // mass 0 = static
crate  := ve.p2d_add_box(&w, {400, 200}, {20, 20})              // half extents; mass 1
ball   := ve.p2d_add_circle(&w, {300, 100}, 12, mass = 0.5)
gem    := ve.p2d_add_polygon(&w, {500, 100}, points[:])         // convex hull of up to 8 points
ve.p2d_add_segment(&w, {0, 400}, {200, 400}, one_way = true)    // a platform you land on from above
ve.p2d_add_grid(&w, &collision_grid)                            // static colliders from a tile grid
for _ in 0 ..< n { ve.p2d_step(&w, 1.0 / 60) }
w.bodies[crate].pos, w.bodies[crate].angle
```

Bodies live in `w.bodies` (a dynamic array; indices are stable, nothing is removed: set `disabled` to take a body
out). Each body has `friction` (0.6; a pair uses the geometric mean), `restitution` (0; a pair uses the larger),
`gravity_scale`, `lin_damping`, `ang_damping`, `layer` / `mask` (both must agree), `sensor`, `fixed_rotation`,
`disabled` and `user`.

## Shapes

| Shape | Add with | Notes |
|---|---|---|
| Circle | `p2d_add_circle(w, pos, radius, mass, angle)` | |
| Box | `p2d_add_box(w, pos, half, mass, angle)` | a 4-point polygon |
| Convex polygon | `p2d_add_polygon(w, pos, points, mass, angle)` | the hull of the points (up to `P2D_MAX_POLY` = 8). Returns -1 for fewer than 3 points or no area. `pos` moves to the centroid. Mass, centroid and inertia come from the triangle fan |
| Segment | `p2d_add_segment(w, a, b, one_way)` | always static. Normal `(d.y, -d.x)`, which points up for a left-to-right segment. A one-way segment stops only bodies that come from the normal side |
| Chain | `p2d_add_chain(w, points, loop)` | static segments along the points |
| Tile grid | `p2d_add_grid(w, &grid, origin)` | the same `Collision_Grid` as collision2d. Solid tiles are merged into as few boxes as rows and columns allow (so nothing snags on tile seams), slopes become triangles, one-way tiles (`'='` in the text form) become one-way segments on their top edge |

`mass = 0` makes a static body. `p2d_body_set_kinematic` makes a kinematic one: it is moved by its velocity,
pushes dynamic bodies and is never pushed. `p2d_body_set(w, i, pos, angle, vel, ang_vel)` teleports a body and
wakes it. `p2d_apply_impulse` and `p2d_apply_force` act at a world point.

## The step

`p2d_step(w, dt)` does the following:

1. **Pairs.** A sweep along x over the AABBs, grown by `margin` (4 px). Bodies are insertion-sorted, which is
   cheap because the order is nearly the same from step to step. The pair filter: not both static, layers agree,
   not two sensors, not two segments.
2. **Contacts.** Circle / circle, polygon / circle, and polygon / polygon. Segments count as two-point polygons.
   Polygon / polygon uses separating axes. B's face is chosen over A's only when it is clearly better, so the
   manifold does not flip between steps. The most opposed face of the other shape is clipped against the
   reference face's sides. A manifold keeps up to two points, each with a feature id. Contacts begin up to
   `margin` before touching (speculative): the solver lets the gap close in one step but no further, so a puzzle
   ball at a few hundred px/s does not pass through a 10 px plank.
3. **Substeps** (`substeps`, 2). Each substep integrates gravity, forces and damping, then refreshes the contact
   points from the current poses. It warm-starts each point with last step's impulse when the pair and the
   feature id match. Then it runs `iterations` (10) passes of joints followed by contacts. After that it
   integrates the positions.
4. **Contacts in the solver.** A normal impulse is clamped to push only. Coulomb friction is limited to
   mu times the normal impulse. Restitution applies only above `rest_speed` (40 px/s), which keeps resting stacks
   quiet. Position error beyond `slop` (0.5 px) is corrected with a Baumgarte bias (0.2).
5. **Sleeping.** Islands are built from touching contacts and joints. An island sleeps when every body in it has
   stayed under `sleep_lin` (6 px/s) and `sleep_ang` (0.08 rad/s) for `sleep_time` (0.5 s). A contact from an
   awake body, an impulse, `p2d_body_set` or a new joint wakes the whole island.
6. **Events.** `w.hits` lists the contacts that began this step, with their approach speed (for sounds, sparks
   and damage). `w.events` holds the sensor events: Enter, Stay and Exit, sorted by (sensor, body).

Determinism: indices and sorting fix the order everywhere, and no map is iterated. `p2d_hash(w)` covers every
body's pose and velocity. `p2d_world_clone` copies a world exactly, which helps for "what if" probes; the
puzzle starter uses one to test whether a piece fits.

## Joints

| Joint | Make | Value (`p2d_joint_value`) | Extras |
|---|---|---|---|
| Revolute | `p2d_joint_revolute(w, a, b, anchor)` | a's turn relative to b since creation | `p2d_joint_limits(w, j, lower, upper)` in radians; `p2d_joint_motor(w, j, speed, max_torque)` |
| Distance | `p2d_joint_distance(w, a, b, anchor_a, anchor_b, rope)` | the length | rope: a maximum only. A spring: set `stiffness` (Hz) and `damping` (ratio) on the joint |
| Weld | `p2d_joint_weld(w, a, b, anchor)` | the turn | glues a to b as they are now |
| Prismatic | `p2d_joint_prismatic(w, a, b, anchor, axis)` | the offset along the axis | limits in px; a motor with a force |

`b = -1` attaches to the world. Anchors are given as world points at creation. Limits are off while `lower >
upper` (the default). Joints solve in the same passes as the contacts, so a pendulum hitting a wall or a seesaw
with a weight dropped on it needs no special handling. `disabled` turns a joint off.

## Queries

- `p2d_raycast(w, origin, dir, max_dist, layers, skip) -> P2D_Ray_Hit{hit, body, t, point, normal}`: the
  nearest hit. Sensors are skipped. `layers` 0 means every layer.
- `p2d_query_point(w, p, out) -> int`: the bodies containing a point, sensors included. Use it for picking.
- `p2d_overlaps(w, &body, skip) -> bool`: whether a shape placed here would overlap any non-sensor body.
- `p2d_body_verts(&body)`: world vertices for drawing. `p2d_body_aabb`, `p2d_world_point`, `p2d_local_point`
  and `p2d_point_vel` are also available.
- `p2d_energy(w)` returns the kinetic energy, for settling checks.

## Tests (tests/test_physics2d.odin)

| Test | Checks |
|---|---|
| polygon_mass | box inertia and triangle centroid against the formulas (points in any order); normals point out; a hull of many points keeps only its corners, too many corners fail |
| stack_stability | 10 boxes for 10 s: the top drifts under 1.5 px and the stack sleeps. A 15-box pyramid stands. A ball dropped on the sleeping stack wakes it |
| pendulum_period | a revolute and a distance pendulum (small angle) are within 1 % of the compound-pendulum period at 240 Hz; the amplitude holds |
| restitution_and_friction | e = 0 / 0.5 / 0.8 bounce heights are e^2 within 0.04. A box on a 20 degree ramp holds with mu 0.6 and slides with 0.1 |
| joints | a pinned plank swings down to its limit, a wheel motor reaches its speed, a slider stops at its limit and its motor pulls it back, two welded boxes hang from a rope at its length |
| triggers_and_queries | enter / stay / exit, sorted, the sensor pushes nothing; ray casts at the floor, a circle and a segment (the sensor skipped); point query |
| grid_and_one_way | tile-grid colliders merge into few bodies; a ball lands on a one-way platform from above, another thrown from below passes up through it and then lands on it |
| determinism | two runs of a mixed scene give the same hash, and a clone stepped alongside stays equal; nothing falls through or flies away |

## Measurements

Debug build unless noted, on the development machine. The numbers are in `voidengine-q-notes/shots/phase4/measurements.txt`.

| What | Result |
|---|---|
| 10-box stack (30 px boxes, 60 Hz, 10 iterations, 2 substeps) | asleep after 0.60 s; top drift 0.91 px across, 0.39 px down; 5.0 us a step (1.2 us with -o:speed) |
| 200 boxes and circles falling into a bin, awake | 720 us a step (244 us with -o:speed) |
| puzzle starter, a whole run (30 to 40 bodies, one joint) | 7 to 23 us a step |
| pendulum period error | under 1 % (revolute and distance) |

## Where it is wired

- **`--kind physpuzzle`** (examples/physpuzzle, "Tumble Works") has three levels. On each you place a limited
  set of pieces (plank, ramp, bumper, weight) in a build area, then press Go and the ball is let go. Level 1:
  bridge a gap into a pit. Level 2: topple three dominoes beyond a wall (the goal is read from their
  angles, no sensor). Level 3: drop the weight on a seesaw (a revolute joint with limits and a welded stop) to fling the ball
  into a basket (the goal is a sensor's Enter event). Pieces are checked with `p2d_world_clone` and
  `p2d_overlaps`. Removing a piece uses `p2d_query_point`. Sparks and sounds come from `w.hits`. The headless
  check plays each level's reference solution (must clear), an empty build and a partial one (must fail).
- The starter shows the API in one place: game.odin `level_build` (scene), `run_begin` (Go) and `run_step` (goal
  and fail rules).

## Gaps

- No continuous collision beyond the speculative margin. A bullet-speed body (over about margin x 60 px/s plus
  the shape size per step) can tunnel through thin static pieces. Raise `margin` or substeps for such games, or
  ray-cast bullets.
- Convex shapes only. Build concave pieces from several bodies welded together (`p2d_joint_weld`); there is no
  compound body as in 3D.
- At most 8 polygon vertices, and manifolds have at most two points.
- No mouse joint, gear or pulley joints, motor on distance joints, or soft bodies. A rope of many links is a
  chain of distance joints.
- The broadphase is a single sweep along x, fine for hundreds of bodies. Thousands spread along y would want a
  grid.
- Bodies are never removed (disable them). There are no per-pair callbacks (filter with layers, react to
  `hits` and `events` after the step).
- Not wired into the tile platformer starters: those keep the kinematic collision2d controller, which is the
  right tool for a player character. A crate-pushing or physics-prop platformer would add a P2D world next to it.
- Drawing is the game's business (`p2d_body_verts`). There is no debug-draw helper in the engine.
- Vulkan: not involved (CPU only). The starter draws with the SDL 2D renderer like the other 2D starters.
