# 3D rigid bodies (genre Phase 4, P3D)

One rigid-body world for every 3D game: `R3D_Body_World` (src/core/rigid3d.odin). Spheres, boxes and capsules
were there (rigid3d.odin, rigid3d_shapes.odin), ragdolls run on it (docs/RAGDOLL.md); Phase 4 adds convex hulls,
compound bodies, layers, materials, triggers, general joints, continuous collision and body queries. Everything
steps inside `r3d_bodies_step` with the same contact list and the same sequential-impulse passes, so there is no
second physics loop to keep in sync. All new struct fields are at the end of their structs; old scenes behave as
before (a body without a material or layer keeps the old rules).

| File | What |
|---|---|
| rigid3d_hull.odin | `R3D_Hull` (build, mass properties, mesh), compound bodies, convex contacts |
| rigid3d_joint.odin | `R3D_Body_Joint`: hinge, slider, weld, ball (+ cone), limits, motors |
| rigid3d_query.odin | materials, triggers, continuous collision, raycasts and sphere casts against bodies |
| rigid3d.odin, rigid3d_shapes.odin | the step, the contact dispatch (now every pair of sphere, box, capsule, hull, compound parts) |

## Convex hulls

```odin
h, ok := ve.r3d_hull_add(&bw, points)            // build once; bodies share it by index
rock  := ve.r3d_body_add_hull(&bw, h, {0, 2, 0}, mass = 40, rot = q)
mesh  := ve.r3d_mesh_hull(&bw.hulls[h])          // flat-shaded mesh in the body's frame
```

**Build.** Points within 1e-4 of the cloud's size are merged. Clouds of more than 64 points are first reduced
to their extreme points along 98 fixed directions (a Fibonacci sphere). Every plane through three points with all
points on one side is a face plane (duplicates merged); the points on a plane become one convex polygon by a 2D
monotone chain, so points inside a face or on an edge drop out and coplanar triangles never appear as separate
faces. Shared polygon sides become edges (each with its two faces); an edge with one or three faces fails the
build, as do fewer than four points and flat clouds. It is O(n^4) on at most 64 points: a load-time cost.

**Mass properties.** The hull is cut into tetrahedra from the vertex mean; their signed volumes give the volume
and centre of mass and their covariance the inertia tensor, which is shifted to the centre and diagonalised
(cyclic Jacobi). The stored vertices are centred and rotated onto the principal axes, so `inv_inertia` stays the
diagonal every other shape uses; `com` and `frame` map the input frame to that one, and `r3d_body_add_hull`
places the body so the hull sits where its points were given. Checked: a 2 m cube (volume 8, 2/3 kg m^2 per kg),
an octahedron (m a^2 / 5), an offset box (centre), a rotated long box (its long axis comes back as a principal
axis), a tetrahedron (1/6), a 400-point sphere cloud.

**Contacts.** Hull or box against hull or box (a box is viewed as a hull, `convex_view`): separating axes over both
shapes' face normals and over the edge pairs whose Gauss-map arcs cross (the only edge pairs that can be a face
of the Minkowski difference; parallel edges are left to the faces). A face axis clips the most opposed face of
the other shape against the side planes of the reference face; up to eight points are kept, spread out with the
deepest first (a hexagon on a hexagon keeps all six: dropping two of them changes from step to step and rocks the
stack). An edge axis gives one point between the two edges. Faces of B win over A's only when clearly better
(2 mm), and edges over faces by 5 mm, so the manifold does not flip between steps. Spheres and capsules use the
closest point on the hull (or the nearest face from inside); hulls meet world triangles like boxes (corners over
the triangle, triangle corners inside the hull).

## Compound bodies

```odin
parts := []ve.R3D_Compound_Part{
    {shape = .Box, half = {0.04, 0.4, 0.04}, mass = 1},
    {shape = .Box, pos = {0, 0.45, 0}, half = {0.2, 0.08, 0.08}, mass = 3},
}
hammer := ve.r3d_body_add_compound(&bw, parts, at, rot)
p := ve.r3d_body_part(&bw, hammer, 1)            // part 1 as a stand-in body (draw with r3d_body_matrix)
```

Parts are spheres, boxes, capsules or hulls at local poses with their own masses. Masses add; the centre of mass
is the mass-weighted mean; each part's inertia is rotated into the build frame and moved to the centre (parallel
axis theorem); the sum is diagonalised like a hull's. Every part meets everything else as a body of its own that
moves with the compound (contacts carry the compound's index, so the solver sees one body).

## Layers and groups

`layer` (bits, 0 = layer 1) and `layer_mask` (layers it collides with, 0 = all): two bodies collide when each
one's layer is in the other's mask and they are not in the same nonzero `collision_group` (one ragdoll).
`r3d_bodies_collide(A, B)` is the rule; the sphere pairs, the shape pairs, triggers (`layers`), queries
(`layers` argument) and ccd all use it.

## Materials

```odin
ice := ve.r3d_material_add(&bw, friction = 0.02, restitution = 0, friction_combine = .Min)
bw.bodies[crate].material = ice
bw.world_material = ve.r3d_material_add(&bw, 0.5, 0)
```

Combine rules: Average, Geometric, Min, Multiply, Max; when two sides disagree the later one in that list wins.
A side without a material offers its own `friction` / `restitution`. Contacts where neither body (nor the world)
has a material keep the old rules (sqrt(f1 f2) for friction; max restitution for shapes, min for sphere pairs).

## Triggers

```odin
zone := ve.r3d_trigger_add_box(&bw, {0, 0.6, 0}, {1.2, 0.6, 1.2})
ve.r3d_trigger_attach(&bw, aura, player_body)    // moves with a body
// after r3d_bodies_step:
for e in bw.trigger_events { if e.kind == .Enter && int(e.trigger) == zone { ... } }
```

Boxes, spheres, capsules or hulls that report and never push. After each step the overlaps (any part, exact shape
tests) are compared with the last step's: `trigger_events` holds Enter, Stay and Exit sorted by trigger then body
index, so the order never depends on the solver. `count` is how many bodies are inside.

## Joints

```odin
door := ve.r3d_body_joint_hinge(&bw, panel, -1, hinge_point, {0, 1, 0}, lower = 0, upper = 1.6)
ve.r3d_body_joint_motor(&bw, door, speed = 0.8, max_force = 60)      // rad/s, N m
lift := ve.r3d_body_joint_slider(&bw, platform, -1, at, {0, 1, 0}, lower = 0, upper = 1.2)
weld := ve.r3d_body_joint_weld(&bw, a, b, at)
chain := ve.r3d_body_joint_ball(&bw, link, prev, at, axis, cone = 0.6)
ve.r3d_body_joint_angle(&bw, door)  /  ve.r3d_body_joint_offset(&bw, lift)
```

`b = -1` joins to the world. Angles, offsets and motor speeds are body A relative to B, 0 where the joint was
made. Rows (sequential impulses with a 0.2 Baumgarte share, solved in every contact pass):

- the point (ball, hinge, weld): the two anchors meet, one 3x3 block;
- hinge: two angular rows keep the axes aligned; the angle (reference perpendiculars of both bodies, signed about
  A's axis, the ragdoll hinge's convention) has lower / upper rows with accumulated one-sided impulses
  (speculative: a gap may close within the step) and a motor row whose impulse is clamped to `max_force * dt`;
- slider: two linear rows across the axis, three angular rows that keep the rest orientation, a limit and a motor
  along the axis;
- weld: the point and three angular rows; ball: the point and an optional cone on the angle between the axes.

After integration the anchors are pulled together by inverse mass (as the ragdoll sockets are). Jointed bodies
sleep as one island (the joint edges join the contact islands) and a running motor keeps them awake. The ragdoll's
own `R3D_Angular_Joint` stays as it was.

Measured (tests/test_rigid3d_hull.odin, physics3d --lab-check): a hinged bar stops within 0.04 rad of its limit and
its pivot drifts < 1 cm; a motor wheel spins at 3.00 +- 0.06 rad/s; a slider rests at its lower limit within 3 cm;
a weld holds its offset within 3 cm while swinging; a cone holds within 0.06 rad; the lab door reaches 1.60 rad,
the seesaw 0.30, the piston 1.20 m, the paddle 2.50 rad/s.

## Continuous collision and queries

`body.ccd = true`: a body that moves more than half its radius in a step is swept as a sphere (its radius; boxes and
hulls their inner radius) against the world triangles (`r3d_sweep_sphere`) and against every other body's parts
(conservative advancement on the exact signed distance). It stops at the first time of impact and bounces with the
combined restitution and friction (a 1D impulse shared with a dynamic body it hits); the rest of that step's motion
is dropped. Fast ccd spheres skip the predicted-position world contacts, which would otherwise push a body beyond a
thin wall out of its far side. Tested at 60, 150 and 300 m/s for a 2 cm ball against a 1 cm world wall and a 1 cm
static box (a plain ball passes the wall at all three).

```odin
hit := ve.r3d_bodies_raycast(&bw, origin, dir, max_dist, layers = 0, skip = -1)  // bodies only; the world: r3d_raycast
hit  = ve.r3d_bodies_sphere_cast(&bw, from, radius, motion)                      // t = fraction of motion
copy := ve.r3d_bodies_clone(&bw)                                                 // deep copy to try a move on
```

Rays are exact against spheres, boxes and hulls (plane clipping) and use conservative advancement on capsules;
sphere casts use conservative advancement for every shape. Box and capsule casts are not there yet.

## Measurements

| What | Value |
|---|---|
| hull slab stack (6 hex slabs, aligned) settles and sleeps | 3.17 s, top drift 14.3 mm (physics3d --lab-check) |
| 5-slab stack in the test | asleep < 4 s, top within 2 cm |
| lab step cost | hulls 0.23 ms, joints 0.09 ms, trigger 0.02 ms, ccd < 0.01 ms per 60 Hz step |
| ccd max speed tested | 300 m/s (2 cm ball, 1 cm wall: 5 m per step) |

## Where it is wired

examples/physics3d (`--kind physics`): the fourth level, The gate yard (hull rocks on a hinged seesaw, a compound
statue behind a hinged gate, a trigger pit), and the lab (`--lab hulls|joints|trigger|ccd`, `--lab-check`, also
run by `--check` and `--seed`). The scripted pilot plans each shot on `r3d_bodies_clone` copies.

## Gaps

- A hull rotated on a hull with many sides (a hexagon on a hexagon turned 15 degrees: a 12-gon of contact) wobbles
  for a few seconds before it sleeps; aligned stacks and boxes are steady.
- Hull building is O(n^4) on up to 64 points (fine at load, not per frame); no hull simplification or convex
  decomposition of concave meshes (use compounds of hulls).
- ccd drops the rest of the step after a hit and sweeps a sphere only (boxes and hulls by their inner radius); no
  rotational sweep.
- No box or capsule casts; no joint breaking forces; no warm starting of joint impulses.
- Vulkan: physics is renderer-independent; the lab draws through the GL path like the rest of physics3d.
