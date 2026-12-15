# Destruction

Breakable structures on the rigid-body world: walls, pillars and cover cut into convex pieces that break loose
when hit, fall when nothing holds them up, and lie about as debris under a budget. Engine code:
`src/core/fracture3d.odin` (on `rigid3d.odin` and the hulls of `rigid3d_hull.odin`). Tests:
`tests/test_fracture3d.odin`. Starter: `--kind arena` (examples/wreckyard, "Wreckyard").

## The pieces

| Part | How |
|---|---|
| Pre-fracture | `frac_add_box_voronoi(fw, half, pos, rot, cells, seed)` cuts a box into Voronoi cells (seeds from the structure's seed; each cell is the box clipped by the bisector planes to every other seed). `frac_add_box_cuts(fw, half, pos, rot, cuts, seed)` cuts it by random planes into slabs. The same seed gives the same pieces. Each piece is a convex hull (`r3d_hull_build`) with health from its volume (`health_per_m3`). |
| Support graph | Pieces that share a face are neighbours, and pieces on the structure's base are anchored. After every break, the intact pieces no longer connected to an anchor through intact neighbours fall (a Fall event). |
| Static collision | While a piece is intact it is part of the static world: `frac_attach(fw, col)` makes the Frac_World a triangle source of the collision world, so controllers, vehicles and bodies meet the wall. |
| Damage | `frac_damage(fw, bw, point, radius, amount, push)` takes health from the pieces in reach. A piece at 0 breaks loose as a rigid hull body pushed away from the hit. It returns how many broke. |
| Runtime fracture | A loose piece at least `min_split_volume` big breaks again when destroyed: it is cut into `split_pieces` Voronoi cells of its own hull (up to `max_gen` splits of splits). |
| Slivers | A piece whose hull is thinner than `min_thickness` (default 5 cm, measured by the hull's inner radius) crumbles to dust when it comes loose (a Crumble event, `stats.crumbled`). It does not become a body, because slivers are too thin for the contact solver. |
| Debris pool | Loose pieces take slots of a pool of `max_debris` bodies. A piece over the budget takes the slot of the oldest debris (Evict), and a piece older than `lifetime` expires (Expire). A freed slot's body and hull are reused, so the body world never grows past the budget. |
| Events | `fw.events` (Break, Split, Fall, Expire, Evict, Crumble, each with a point, a normal and a size) feed the game's effects: chips and dust as particles, soot decals (`gl3d_decals`), sound. Clear them with `frac_events_clear`. |
| Drawing | `frac_piece_mesh(&piece)` gives the piece's mesh once, and `frac_piece_matrix(fw, bw, i)` places it, static or loose alike. `Frac_Piece.id` is unique and stable, so a GL cache can key on it. |

Deterministic: fixed piece order, seeds from the structure's seed, no timing. `frac_hash` hashes the pieces' states
and poses.

## Using it

```odin
fw: ve.Frac_World
d := ve.frac_desc_default()   // 48 debris, 12 s each, 400 health per m^3, splits down to 0.08 m^3, slivers under 5 cm crumble
ve.frac_world_init(&fw, d)
ve.frac_attach(&fw, &collision)
wall := ve.frac_add_box_voronoi(&fw, half = {3, 1.5, 0.2}, pos = {0, 1.5, 0}, rot = {}, cells = 24, seed = 7)

// on a hit (a shell, a car at speed)
ve.frac_damage(&fw, &bodies, point, 1.2, 80, push = 4)

// each step
ve.r3d_bodies_step(&bodies, &collision, dt)
ve.frac_step(&fw, &bodies, dt)
for ev in fw.events { /* chips, decals, sound */ }
ve.frac_events_clear(&fw)
```

`frac_structure_intact(fw, s)` gives the share of a structure still standing. `Frac_World.stats` counts pieces,
static and live pieces, the live peak, breaks, falls, splits, evictions, expiries and crumbles, plus the slowest
fracture and the last damage and step times.

## How Wreckyard uses it

Six brick walls (24 Voronoi cells each), four concrete pillars (plane cuts) and a low block in the middle stand in a
fenced yard. A car's hit becomes `frac_damage` at the contact, scaled by speed, so a hard hit breaks pieces loose and
hurts the car, while unbroken cover hurts it more. Loose pieces are bodies in a 64-piece pool that the cars shove
about. Break events throw chips and dust and leave soot decals on the ground. `--view fracture` stops on a wall the
moment a car smashes through it. The break check in `--seed` knocks out a wall's base twice for the same pieces and
counts what the support graph lets go.

## Tests

`tests/test_fracture3d.odin`:
- Voronoi cells fill the box (volumes sum to the box) and are symmetric neighbours;
- a wall breaks the same way twice for a seed (same pieces, same hash) and another way for another seed;
- unsupported pieces fall: knocking out the base drops what stood on it;
- the debris budget holds: never more live pieces than `max_debris`, the oldest are evicted, hull slots are reused,
  and the rest expire on time;
- a runtime split keeps the volume and the centre of mass;
- a 4 cm wall breaks into dust only (slivers crumble);
- a thin plate dropped fast lands on the floor.

## Measured

On a Ryzen 7 9800X3D with an `-o:speed` build:
- pre-fracturing a 4 x 3 x 0.4 m wall takes 174 us for 12 cells, 529 us for 24 and 1.6 ms for 48;
- a runtime split takes up to 0.6 ms;
- a 60 Hz step with the pool full (bodies plus `frac_step`) is 235 us at 32 live pieces, 657 us at 64 and 1.6 ms
  at 128. `frac_step` alone is about 1 us.

## Gaps

- Boxes only: pre-fracture takes a box (Voronoi or cuts). There is no fracture of an arbitrary mesh, and no
  authoring tool for hand-made fracture patterns.
- Health is per piece with no stress model: the support graph is connectivity to an anchor, not load. A thin
  bridge of one piece holds any weight.
- Debris are convex hulls on the engine's own solver. Stacks of many loose pieces jitter more than a
  production physics engine would, and the 128-piece step costs 1.6 ms.
- The `test_hull_thin_plate_lands` test passes with or without the `hull_tri` fix it was written for: it does not
  reproduce the original fall-through. The fix was checked in the Wreckyard runs (no debris below the floor).
- Vulkan: fracture is renderer-independent; the pieces draw through the GL PBR path only.
