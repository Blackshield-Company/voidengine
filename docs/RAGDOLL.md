# Ragdolls

`src/core/ragdoll3d.odin` turns an animated skeleton into physical bodies on the engine's existing rigid-body world
(`rigid3d.odin`, `rigid3d_shapes.odin`). It adds no second physics world or step: a ragdoll is a set of capsules,
boxes or spheres in the same `R3D_Body_World` as every crate and ball, joined by angular joints that the same
`r3d_bodies_step` solves.

## Pieces

| Piece | What it is |
| --- | --- |
| `R3D_Angular_Joint` | a ball socket (two local pivots that must meet) with a **cone** limit (the angle between the two bone axes) and a **twist** limit (rotation about the parent's axis, measured from the pose at activation), or a **hinge** (axes kept parallel, free about them). Added with `r3d_angular_joint_add`; stored in `R3D_Body_World.angular_joints` |
| `R3D_Body.collision_group` | nonzero: bodies with the same group do not collide (a ragdoll's own limbs); different groups do (piles) |
| `R3D_Body.disabled` | takes no part in the step (an inactive ragdoll's bones are not invisible obstacles) |
| `R3D_Ragdoll_Bone_Def` | one bone: skeleton `node` to `end` node (or a short nub when `end < 0`), `parent` bone, `radius`, `mass`, `shape` (Capsule, Box, Sphere), `joint` (Ball or Hinge), `cone_deg`, `twist_deg` |
| `R3D_Ragdoll` | the bones, their bodies and joints in a world it does not own |

The solver: each step the sockets get velocity impulses with the contacts; after integration and the world push-out
the sockets and limits are projected (positions and rotations, three passes) and the angular speed that would leave a
limit is removed. Projection comes after the push-out so a limb pushed out of a crate does not pull its neighbour
apart. Bodies in a ragdoll get extra linear and angular damping and a higher rest speed, and a ragdoll sleeps as one
island (`angular_sleep_islands`) once every bone has been slow for `sleep_after`; a sleeping ragdoll costs nothing.

## Use

```odin
// once: bodies and joints for the skeleton in any pose (inactive: disabled, static)
ve.r3d_ragdoll_init(&r, &world, global[:], defs[:], group = 7)
// on death: from the animated pose, with the character's velocity and a push on a bone
ve.r3d_ragdoll_activate(&r, global[:], velocity = k.vel + push, impulse = push * 2, hit_bone = 1)
// every step (the same call that moves every other body)
ve.r3d_bodies_step(&world, &collision, dt)
// drawing: either each body (r3d_body_matrix) or a skinned mesh posed from the bodies:
ve.r3d_ragdoll_apply(&r, &skeleton, animated_local[:], weight, out_local[:]) // weight 0 = animation, 1 = physics
// on respawn: the same bodies are reused (the world does not grow)
ve.r3d_ragdoll_deactivate(&r)
```

`r3d_ragdoll_settled`, `r3d_ragdoll_joint_error` (worst socket gap in metres and limit excess in radians) and
`r3d_ragdoll_kinetic_energy` are for checks and tests.

A generic humanoid for games without a skinned asset: `r3d_ragdoll_humanoid_skeleton` (11 nodes: pelvis, spine,
head, upper arms and hands, upper legs and feet), `r3d_ragdoll_humanoid_pose(skeleton, feet, yaw, local, global)` (the
game convention: facing +X at yaw 0) and `R3D_RAGDOLL_HUMANOID_DEFS` (seven bones: pelvis, spine, a sphere head, arms
and legs; ball sockets with cones; shoulders are balls with 80 degree cones; a hinge shoulder fights the floor and
never sleeps).

World triangles must face outward (`r3d_tri_make` takes its normal from the winding): a ragdoll that crosses a thin
face is recovered toward the front of it, so an inward-wound wall pulls bones in. Raycasts flip normals toward the
ray, so a mesh that only ever met raycasts and character controllers may be wound either way; check it before adding
ragdolls (the fps and stealth starters had their box sides wound inward and were fixed).

## Where it is used

- **fps starter** (`examples/fps_arena`, `--kind fps`): every fighter owns a ragdoll in one body world; a death
  switches it on with the fighter's run and the shot's push spread over the bones, the respawn switches it off. The
  bodies are drawn as tinted capsules. `--shot FILE --ragdoll death|pile` stages a bot falling and three bots dropped
  on one spot; `--seed N` prints a `RAGDOLL` line (deaths, those asleep before the 2 s respawn, worst socket and limit
  error) and fails above 0.1 m / 0.12 rad.
- **stealth starter** (`examples/stealth_yard`, `--kind stealth`): a takedown switches the guard's ragdoll on with
  its velocity and the push; the yard hash covers the bodies; `--seed N` adds a `RAGDOLL` check (two takedowns, one by
  a wall: settle time, sleep, joint error, nothing under the floor, rerun identical).

## Tests (`tests/test_ragdoll3d.odin`)

- rest: activated without gravity the sockets meet, the pose maps back through `r3d_ragdoll_apply`, the ragdoll
  sleeps and stays bit-identical; weight 0 is exactly the animation;
- limits: a spine forced 100 degrees off its parent is held to its 55 degree cone, an excess twist to 25 degrees, a
  hinge keeps its axes parallel;
- death: a ragdoll thrown onto a floor stays finite (no body below the floor, no speed explosion), its energy never
  rises far above the start, the worst joint errors stay under 0.08, it settles before 10 s, two runs are
  bit-identical;
- pile and reuse: two ragdolls in different groups land on each other and both sleep; reactivation reuses the same
  bodies; a deactivated ragdoll is disabled.

## Measured (shots/phase3/measurements.txt)

fps starter, seed 1, 120 s of bots: 46 deaths, worst socket gap 0.027 m, limits held; stealth takedowns settle and
sleep in 1.78 s with a worst socket gap of 0.012 m.

## Gaps

- No hit reactions on the living (partial ragdoll on a hit bone) and no get-up blend: a ragdoll ends asleep or is
  switched off at a respawn. `r3d_ragdoll_apply` with a weight is the hook a game would blend a get-up with.
- No motors or powered joints (an active ragdoll that tries to stand).
- Joint limits are projected, not solved as velocity constraints: very fast impacts can show a frame of overshoot
  before the projection (bounded by the checks above).
- The starters draw the bodies as capsules; no skinned mesh is driven from a ragdoll yet in a sample
  (`r3d_ragdoll_apply` produces the local pose for one).
- Vulkan: nothing renderer-specific; the bodies are drawn by whichever backend draws the models.
