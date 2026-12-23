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

## Characters: rest limits, handover, hit reactions, motors (`ragdoll3d_drive.odin`)

The pieces above are enough for a body that drops. A skinned character that dies mid-swing, flinches when struck and
tries to stay on its feet needs four more:

| Call | What it does |
| --- | --- |
| `r3d_ragdoll_init(..., limits_from_init = true)` | cone, twist and hinge ranges are measured from the init pose (pass the bind pose, model space, facing +Z), not from the pose at death, so a knee bends one way whatever pose the character died in. A pose already past a limit at activation is not snapped back: that joint gets the slack it needs, and the range ratchets closed as the joint moves inside on its own (`r3d_ragdoll_update`). These ragdolls also solve their limits as velocity rows next to the contacts and get a final push-out from the static world, so a leg lying at its knee and ankle limits is not turned through the floor |
| `R3D_Ragdoll_Bone_Def.hinge_min_deg / hinge_max_deg / bend` | a hinge with a range (flexion positive). The axis comes from the bind pose when the joint is bent there (parent segment x child segment), else from the `bend` hint (the direction the segment's end moves when the joint flexes: a shin back, a forearm forward), else the node's local +X. `cone_deg` on a hinge makes it loose: the axes may wander that far (retargeted mocap elbows are 15-35 degrees off a pure hinge) |
| `r3d_ragdoll_activate_pose(r, global, prev_global, dt, blend_s)` | hand over from the animation with every bone's own velocity, taken from the last two animated poses: no pop. `r3d_ragdoll_update` then returns a weight that eases from the animation to the bodies over `blend_s` |
| `r3d_ragdoll_hit(r, global, prev_global, dt, bone, impulse, hold_s, fade_s, rate)` | a hit reaction on the living: the struck bone and the bones below it go physical (the push, then motors pull them back toward the animation), every other bone follows the animation kinematically (carrying its velocity, so the physical limb hangs off a moving shoulder). After `hold_s` the limb's weight fades to 0 over `fade_s` while the motors tighten, then the ragdoll switches off. A second hit adds its chain and restarts the clock |
| `r3d_ragdoll_set_motors(r, rate, torque_per_kg, balance)` | a powered ragdoll: each joint's motor drives the child's rotation relative to its parent toward the animated one (velocity rows in the joint solve, torque capped per kg of the child, equal and opposite, so motors alone never lift the body). `balance` (0..1) adds a PD force and torque on the root bone, sized to the whole body, toward the animated root: a shoved body stumbles and stays up while balance holds, and falls when the game lowers it |
| `r3d_ragdoll_drive(r, global, dt)` | before `r3d_bodies_step`: kinematic bones take the animated pose, motor targets become the animated relative rotations, balance acts |
| `r3d_ragdoll_update(r, dt) -> weight` | after the step: age, slack ratchet, hit-reaction fade; returns the weight for `r3d_ragdoll_apply` |
| `r3d_ragdoll_apply(..., model)` | `model` is the matrix the skinned model is drawn with when the ragdoll was activated from world-space globals (model x pose globals); the root's local transform comes back relative to it |
| `r3d_ragdoll_follow(r, node, carrier)` | gear keyed under one bone that should ride on another while physical (a sheathed sword keyed under the hand, hanging at the hip): it keeps its animated offset from the carrier |
| `r3d_ragdoll_lying(r, front, up)` | where a fallen body lies, whether its front faces up and its heading on the ground, to place and pick a get-up clip |
| `r3d_ragdoll_biped_defs(skeleton, out, height_m, armour)` | 16 bones (pelvis, belly, chest, head, upper arms, forearms, hands, thighs, shins, feet) for skeletons with the common humanoid joint names (`Hips`, `Abdomen`, `Chest`, `Neck`, `Head`, `UpperArm.L`, `LowerArm.L`, `Wrist.L`, `Middle1.L`, `UpperLeg.L`, `LowerLeg.L`, `Foot.L`, `Toe.L` and `.R`), 75 kg at 1.75 m, scaled to `height_m`; `armour = {kg, standoff_m}` adds a harness by body part (cuirass, helm, pauldrons, cuisses, greaves, sabatons) and the plates' stand-off to the radii. `r3d_ragdoll_defs_from_names` resolves any named table |

Per frame, for a character that can be struck or killed:

```odin
// world-space globals of the animated pose: model * pose.global, this frame and last
ve.r3d_ragdoll_drive(&r, world[:], dt)             // no-op while inactive
ve.r3d_bodies_step(&bodies, &collision, dt)
w := ve.r3d_ragdoll_update(&r, dt)
ve.r3d_ragdoll_apply(&r, &model.skeleton, anim_local[:], w, pose.local[:], model_matrix)
ve.r3d_model_pose_finish(&pose, &model)
// on a hit:   ve.r3d_ragdoll_hit(&r, world[:], prev_world[:], dt, bone, push)
// on death:   ve.r3d_ragdoll_activate_pose(&r, world[:], prev_world[:], dt, blend_s = 0.12, impulse = push, hit_bone = bone)
```

### Gear and settling

- World push-out (rest-limit ragdolls): at most 2 cm per step, so a standing body that goes limp with its feet a
  little in the ground lifts them over a few steps instead of tearing the ankle sockets open (dusk_chapel's
  guardian: 7.5 cm sockets before, 4.1 cm after).
- `R3D_Ragdoll_Bone_Def.nub` (and `R3D_Ragdoll_Named_Bone.nub`): a bone with no end joint (`end < 0`) is a segment of
  that length along the node's local +Y. Used for gear that should collide and lie down rather than follow rigidly: a
  scabbarded sword on a hip joint is a 2.5 kg capsule hanging off the pelvis by a cone, so a fallen body does not
  hold its sword straight up.
- Settle assist: a plain death ragdoll (no motors, no partial reaction) whose awake bodies have all stayed under
  0.35 m/s and 2 rad/s for `R3D_RAGDOLL_CALM_S` (0.8 s) is put to sleep together. Without it heavy armoured feet and
  wrists resting at their limits on the floor trade tiny impulses forever.

### Character controller (`ragdoll3d_character.odin`)

`R3D_Char_Ragdoll` wraps the calls above into one state machine for a skinned character: `Animated`, `Reacting`
(partial hit), `Stumbling` (powered, balanced), `Ragdoll` and `Getting_Up`. It keeps the last two world-space animated
poses itself, so the game only says what happened:

```odin
ve.r3d_char_ragdoll_init(&c, &bodies, &model, defs[:], group, scale)   // bind pose x scale, limits from it
// each frame, anim_local = the animation's local pose, model_matrix = where the model is drawn
ve.r3d_char_ragdoll_pre(&c, &model, anim_local[:], model_matrix, dt)
ve.r3d_bodies_step(&bodies, &collision, dt)
ve.r3d_char_ragdoll_post(&c, &model, anim_local[:], model_matrix, dt, pose.local[:])
// events
ve.r3d_char_ragdoll_hit(&c, ve.r3d_char_ragdoll_bone_near(&c, contact), push, dt)
ve.r3d_char_ragdoll_stumble(&c, push, bone, dt, balance = 1, seconds = 1.2)   // falls if it tips past 50 degrees
ve.r3d_char_ragdoll_kill(&c, push, bone, dt, extra_velocity = mount_velocity)
_, face_up, _ := ve.r3d_char_ragdoll_lying(&c)                                // pick a get-up clip
pos, yaw := ve.r3d_char_ragdoll_get_up_place(&c, &model, &clip, scale, ground_y, hips, head)  // its first frame on the body
ve.r3d_char_ragdoll_get_up(&c, &model, new_model_matrix, blend_s)              // blends lying pose -> clip
```

A kill during a reaction or stumble turns the kinematic bones dynamic where they are (no second handover); a stumble
that ends upright blends back to the animation over 0.35 s; `extra_velocity` adds a carrier's velocity (a horse) to
every bone at the handover.

## Where it is used

- **fps starter** (`examples/fps_arena`, `--kind fps`): every fighter owns a ragdoll in one body world; a death
  switches it on with the fighter's run and the shot's push spread over the bones, the respawn switches it off. The
  skinned character is posed by its ragdoll (`ve.r3d_character_fall`, character3d.odin: any humanoid model on the
  generic seven-bone humanoid, so knees and elbows stay straight). `--shot FILE --ragdoll death|pile` stages a bot falling and three bots dropped
  on one spot; `--seed N` prints a `RAGDOLL` line (deaths, those asleep before the 2 s respawn, worst socket and limit
  error) and fails above 0.1 m / 0.12 rad.
- **stealth starter** (`examples/stealth_yard`, `--kind stealth`): a takedown switches the guard's ragdoll on with
  its velocity and the push; the yard hash covers the bodies; `--seed N` adds a `RAGDOLL` check (two takedowns, one by
  a wall: settle time, sleep, joint error, nothing under the floor, rerun identical).

- **templar3d** (`examples/templar3d/ragdoll.odin`): the realistic knight (`knight_k2.glb`) with the biped table,
  a 25 kg harness and the scabbard as a gear bone; the blade follows the hand or the scabbard. Keys: H/J arm hits, G
  stumble, K kill, U get up (CMU mocap `GetUp_Back` / `GetUp_Front`), R revive. `--ragdoll` runs a scripted sequence
  (two arm hits, a caught stumble, a death, the get-up)
  and prints a `RAGDOLL` line (reactions, stumble caught, settle time, worst socket, lowest point) that fails the run
  when out of bounds; `--frames DIR --from T --to T` saves the frames for a clip.

- **templar_valley** (`examples/templar_valley/rider_ragdoll.odin`): the rider knocked off the horse (K while
  riding, `--showcase knock DIR`): the seated pose is handed over with its velocities (the horse's speed included),
  the riderless horse runs on and slows a gait at a time, the body falls against the terrain, houses and trunks of
  the on-foot collision world, settles, and the knight gets up with `GetUp_Back` / `GetUp_Front`. The follow camera
  keeps its riding framing while the rider is down.
- **dusk_chapel** (`examples/dusk_chapel/ragdoll.odin`): both knights; a blow makes the limb nearest the striking
  blade react, a blow caught on the guard rocks the sword arm, a death falls with the animated velocities; a
  respawn or a loaded save switches the ragdoll off. Drawing only: the simulation, its saves and its smoke run do
  not see the bodies. `--showcase DIR` plays the fight with scripted input and prints a `RAGDOLL` line.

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

- drive (`tests/test_ragdoll3d_drive.odin`): a knee measured from the bind pose holds -6 degrees against a 40 degree
  hyperextension, flexes freely to 100 and reads the same activated bent; a spine activated 60 degrees past its 30
  degree cone is not snapped, stays put while nothing moves it, ratchets closed once motors bring it home and then
  holds the cone; one step after a handover with pose velocities every body is within 6 mm of the animation (at
  least twice as close as one shared root velocity); a hit on the upper arm moves the hand more than 5 cm off the
  animation while the spine, head and leg stay on it to 0.5 mm, and 0.7 s later the ragdoll is off and the hand is
  back on the animation; motors return a shoved forearm to its pose; balance keeps a shoved one-legged figure's head
  above 1.6 m where the limp one falls; drawing with a model matrix puts every bone on its body and follow gear keeps
  its carrier offset; the realistic knight (`knight_k2.glb`, 16 bones, 85-115 kg with a 25 kg harness) handed over
  from its Death clip falls on a floor, keeps sockets within 5 cm, sinks nothing more than 6 cm, settles inside 9 s,
  ends with knees and elbows inside their ranges, and reruns bit-identical; the character controller on the knight
  walking: a forearm hit reacts and returns to the animation exactly, a light shove is caught, a heavy one with little
  balance ends in `Ragdoll`, the body settles low, and the get-up starts from the lying pose (no pop) and ends with
  every body disabled; a get-up clip placed on the body starts with its hips within 1 cm of the body's.

## Measured (shots/phase3/measurements.txt)

fps starter, seed 1, 120 s of bots: 46 deaths, worst socket gap 0.027 m, limits held; stealth takedowns settle and
sleep in 1.78 s with a worst socket gap of 0.012 m.

## Gaps

- Get-up is a blend from the lying pose into a get-up clip the game supplies (`r3d_char_ragdoll_get_up`), placed so
  the clip's first frame covers the body (`r3d_char_ragdoll_get_up_place`); it is not a powered get-up, the clip is
  not adapted to the ground or to the body's exact limbs (the blend covers that). A get-up clip that travels leaves
  the hips off the root at its end: templar3d moves the root under the hips and blends again (`knight_reroot`).
- Balance is a hand-of-god force on the root, not a foot-placement controller: a balanced body does not step to catch
  itself, it leans and is held.
- Joint limits are projected; only ragdolls with `limits_from_init` also solve them as velocity rows. Very fast
  impacts can show a frame of overshoot before the projection (bounded by the checks above).
- The stealth starter draws the bodies as capsules; the fps starter and templar3d drive a skinned character.
- Vulkan: nothing renderer-specific; the bodies are drawn by whichever backend draws the models.
