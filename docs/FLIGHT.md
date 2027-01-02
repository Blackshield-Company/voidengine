# Flight (genre Phase 4, FLY)

`Fly_Craft` (src/core/flight3d.odin) is an aircraft or a spacecraft. Each craft is a single rigid body with its
own integrator, the same arrangement as `R3D_Vehicle` (docs/VEHICLES.md). The forces are the model. The ground
comes from a height callback (a heightfield, a flat plane, anything you can sample). The craft is not a body in
`R3D_Body_World`, so it does not collide with crates or ragdolls (see Gaps). Conventions are the engine's usual
3D ones: metres, Y up. In the body frame, +X is right, +Y is up and the nose points along -Z, the same way an
`R3D_Camera` with yaw 0 looks.

```odin
c := ve.fly_craft_make(ve.fly_airframe_trainer(), {0, 0, 0}, yaw = 0)   // on its wheels
c.ground, c.ground_user = my_height, &terrain                            // nil: flat ground at y = 0
c.assist = ve.fly_assist_arcade()                                        // optional
ve.fly_step(&c, ve.Fly_Controls{pitch = 0.2, throttle = 0.8}, 1.0 / 60)
c.pos, c.rot, c.vel, c.airspeed, c.alpha, c.stalled, c.on_ground, c.crashed, c.crash_reason
```

`fly_craft_flying(af, pos, yaw, speed)` makes a craft already in level flight at that speed, with trimmed
attitude, elevator and thrust. `fly_set_mode(&c, .Space)` switches a craft to 6DOF space flight.

## Atmosphere mode

**Air data.** The air's velocity in the body frame (craft velocity minus `wind`) gives the airspeed, the angle
of attack `alpha = atan2(-v.y, -v.z)` and the sideslip `beta = asin(v.x / V)`. Density follows altitude
(`fly_density`: 1.225 kg/m^3 at sea level, scale height 8,500 m).

**Lift with a stall.** We use our own curve. Below the stall it is linear: `CL = cl0 + cl_alpha * alpha`
(+ `flap_cl` per unit of flaps). Past `stall_alpha` it blends over `stall_width` (a smoothstep) to a flat
plate, `cl_flat * sin(2 alpha)`. The blend works on either sign of alpha, and flaps lower the stall angle by
`flap_stall`. `fly_lift_coefficient` and `fly_stall_blend` are public, so a game can plot the curve or warn
before the stall.

**Drag.** `CD = cd0 + CL^2 / (pi e AR) + stall_share * cd_stall * sin^2(alpha)`, plus `flap_cd` for flaps. That
is parasitic drag, induced drag from the aspect ratio `span^2 / wing_area`, and the extra drag of a stalled wing.

**Forces.** Lift acts perpendicular to the airflow in the symmetry plane (`cross(right, airflow)`), drag acts
along the airflow, and side force is `cy_beta * beta`. Thrust acts along the nose. It follows the throttle with
a first-order lag (`spool_time`), falls with speed (`thrust_fade` per 100 m/s) and falls with density.
Gravity uses `c.gravity`, which defaults to 9.81.

**Moments (stability derivatives).** Rates are non-dimensional: p and r by `span / 2V`, q by `chord / 2V`.

| Axis | Coefficient |
|---|---|
| Pitch (+ nose up) | `cm0 + cm_alpha * alpha + cm_q * q^ + cm_elevator * elevator`. Alpha is clamped to 1.5 x the stall angle here, so the tail keeps working past the stall |
| Roll (+ right wing down) | `cl_beta * beta + cl_p * p^ + cl_aileron * aileron`. The ailerons lose 60 % of their power when fully stalled |
| Yaw (+ nose right) | `cn_beta * beta + cn_r * r^ + cn_rudder * rudder` |

**Control surfaces.** Each surface moves toward the commanded angle (stick times `*_max`) at `servo_rate`.
Flaps move at 0.5 per second.

**Integration.** `fly_step` runs `FLY_SUBSTEPS` (4) substeps, which keeps the gear springs stable. Each substep
integrates the world force, the body moment with the gyroscopic term `w x Iw` on a diagonal inertia, and the
quaternion. The step also reports the g load along the body's up axis.

## Ground handling

The three gear legs (`af.gear`: nose, left main, right main) are spring-dampers against the ground callback.
The normal force is `gear_k * depth - gear_c * sink`, never pulling. Each wheel rolls along the nose direction
projected on the ground. The nose wheel steers with the rudder, up to `steer_max`, fading with speed. Rolling
resistance is `roll_mu`. The mains brake with `brake_mu * brake`. Side grip `side_mu` uses a smooth
`v / (|v| + 0.3)` law, so a craft at rest does not jitter.

The craft crashes (`crashed`, `crash_reason`) in four cases:
- a wheel touches down sinking faster than `crash_sink` ("hard landing")
- a leg compresses past `gear_travel` ("the gear collapsed")
- one of the `crash_points` (wing tips, fin, nose, belly, tail) goes below the ground ("struck the ground")
- the game says so (the starter sets it for rocks and for leaving the map)

A crashed craft no longer steps.

## Trim and helpers

- `fly_trim(af, speed, altitude) -> {alpha, elevator, throttle, ok}`: steady level flight. A bisection on alpha
  makes lift plus the thrust's lift share carry the weight. The thrust matches the drag, and the elevator
  cancels the pitching moment. `ok` is false when the alpha would be past the stall or the throttle over 1.
- `fly_stall_speed(af, altitude)`: the slowest clean level flight, from the top of the lift curve.
- `fly_thrust_available`, `fly_density`, `fly_drag_coefficient`.
- Attitude: `fly_bank` (+ right), `fly_pitch`, `fly_heading` (the R3D_Camera yaw), `fly_forward`, `fly_up`,
  `fly_right`.

## Arcade assist

`Fly_Assist` (`fly_assist_arcade()` turns all of it on) works on the stick before the surfaces see it:

- **rate_mode.** The stick asks for a roll rate (`roll_rate`) and a pitch rate (`pitch_rate`), not a surface
  angle. At neutral pitch stick in a bank it adds the pitch rate a level turn needs, so a turn holds.
- **auto_level.** Without roll stick the wings come back level.
- **coordinate.** The rudder cancels sideslip.
- **stall_guard.** Near the stall angle (`guard_margin` below it) the stick cannot ask for more elevator than
  holds that alpha. Beyond it, the guard lowers the nose.

`fly_airframe_arcade()` is the trainer with more thrust and control power and a gentler stall. The starter
uses both for its default, and T switches the assist off so you fly the raw airframe.

## Autopilot

`Fly_Autopilot` (`fly_autopilot_make(altitude, speed)`, then `fly_autopilot(&ap, &c, dt) -> Fly_Controls`)
holds three things:
- a bank angle, or a heading through the bank (`use_heading`, up to `max_bank`)
- an altitude, through a climb rate (up to `climb_max`), the flight-path angle and the alpha that the load
  factor needs, with an integral term
- a speed, through the trim throttle plus a correction

It flies the raw airframe, which makes it useful for AI aircraft and for tests. The starter's check pilot uses
it to fly every ring.

## Space mode (6DOF)

`fly_set_mode(&c, .Space)`: no air and no gravity (set `c.gravity` for a planet's pull). Thrusters act along
the body axes, up to `thrust_axes` N (x strafe, y vertical, z forward / back). Torques act about the body axes,
up to `torque_axes` N m (pitch, yaw, roll). `Fly_Controls.move` and `.turn` hold the stick for each axis.

- **Flight assist off** (`space_assist = false`): Newtonian. Thrust is thrust, so a push keeps the craft
  drifting and a spin keeps spinning. With an asymmetric inertia the spin precesses, but the angular momentum
  is kept.
- **Flight assist on**: the stick becomes commands. Move asks for a body-frame velocity (up to
  `assist_speed`) and turn asks for a turn rate (up to `assist_rate`). The thrusters and torques push toward
  those within their limits, with a time constant of 0.25 s. Zero stick stops the drift and the spin.

### Steering and docking (genre Phase 8)

- `fly_space_steer(&c, want_dir, want_vel, want_up, gain)` returns `Fly_Controls` for a craft in space mode with
  assist: turn rates toward a wanted nose direction (and roll toward `want_up` if given) and a body-frame velocity
  command toward `want_vel`. AI pilots and docking computers fly through the same controls as the player.
- `Fly_Dock_Port{pos, normal, up, half, vel, max_speed, max_angle, max_roll}` is a slot: `normal` points out of
  it, `half` is its half size, `vel` its own velocity. `fly_dock_check(&c, port)` returns `Fly_Dock_Status`:
  along / lateral offsets, closing speed, relative speed, nose angle and roll, and `inside`, `aligned`, `slow`,
  `docked` (all three).

Starlane (`--kind space`, [OPEN-WORLD](OPEN-WORLD.md)) uses both: its docking computer flies round a station's hub
when behind it, to an approach point on the slot axis, then in.

## Floating origin

The engine's positions are f32, which far from the origin cannot hold small steps. At 10,000 km one f32 step
is 1 m, so a craft moving 8 mm a frame never moves at all. `Fly_Origin` keeps local positions small and an
f64 `offset` for where the local origin sits in the world:

```odin
o := ve.Fly_Origin{offset = {4.2e6, 1.5e6, -3.1e6}, threshold = 1000}
if shift, moved := ve.fly_origin_follow(&o, &craft); moved { /* subtract shift from every other local position (cameras, effects) */ }
local := ve.fly_origin_to_local(&o, thing_world_f64)
world := ve.fly_origin_to_world(&o, craft.pos)
```

A rebase happens when the craft is more than `threshold` metres from the local origin. The shift is whole
metres, so the offsets stay exact. The starter's orbit course keeps every gate and rock in f64 world
coordinates and converts them each frame. Only the camera has to follow the shift.

## Cameras

The engine's camera rigs gain a roll. `R3D_Camera.roll` (a new trailing field; 0 keeps the old world-up view)
banks the view about the view direction, positive meaning the right side goes down.
`r3d_camera_basis`, `r3d_camera_view`, `r3d_camera_view_proj` and `r3d_dir_to_view` apply it, so every
renderer that goes through them (GL and Vulkan) supports it.

- `fly_cockpit_camera(&c, eye, &cam)`: the camera at a body-frame eye point, matching the craft's yaw, pitch
  and roll.
- `Fly_Chase` (`fly_chase_default()`, `fly_chase_update(&ch, &c, &cam, dt)`): behind and above along the
  flight path (along the nose when slow). It lags by `lag` seconds, banks with `roll_share` of the craft's bank
  and stays over the ground.

## Tests (tests/test_flight3d.odin)

| Test | Checks |
|---|---|
| lift_curve_and_stall | the slope at small alpha equals `cl_alpha` within 2 %. The peak is between the stall angle and the end of the blend. 10 degrees past it the lift is under 75 % of the peak, and the negative side stalls too. Drag at 25 degrees is over 3 x drag at 5. Flaps add lift and drag. The stall speed is 24 to 29 m/s; level flight trims at 1.05 x it and cannot at 0.9 x |
| trim_level_flight | at 40, 50 and 60 m/s the trimmed craft flies 30 s with fixed controls within 2 m of its altitude, 0.5 m/s of its speed and 1 degree of bank |
| turn_rate | the autopilot holds 20, 30 and 45 degrees of bank at 50 m/s. The turn rate is g tan(bank) / V within 5 %, and the altitude stays within 10 m |
| stall_and_assist | full back stick stalls the raw airframe. The arcade assist keeps alpha under the stall angle with the same stick, and levels the wings within 3 degrees 4 s after a full roll |
| ground_handling | the gear carries the weight within 1 %. The take-off roll lifts off after 150 to 600 m. A 1.5 m/s touchdown stops on the brakes, a 7 m/s one is a "hard landing", and a dive crashes. Full rudder turns the taxiing craft over 20 degrees in 2 s |
| space_6dof | without assist the velocity and the angular momentum are kept (within 1 %). With assist zero stick stops both within the time the torques need plus 1.5 s. Full stick reaches the assist speed along the nose and the assist yaw rate. Without assist, 1 s of full thrust adds thrust / mass along the nose |
| floating_origin | 10,000 km out, 600 steps at 0.5 m/s move the craft 5 m (within 1 mm) with the origin; the raw f32 position does not move. A rebase keeps the world position and the local / world round trip |
| determinism_and_camera | two runs give the same hash. Roll 0 leaves the view matrix as before. Roll 90 degrees turns the basis as documented. The cockpit camera's forward, up and bank match the craft |
| space_dock | a craft steered by `fly_space_steer` from 600 m off docks in a slot; arriving too fast or with the nose wrong is not docked |

## Measurements

Debug build, development machine; also in `voidengine-q-notes/shots/phase4/measurements.txt`.

| What | Result |
|---|---|
| Trainer lift curve | CL max 1.559 at 15.0 degrees; CL 0.69 at 25 degrees |
| Stall speed (sea level, clean) | 26.5 m/s |
| Trim at 500 m | 40 m/s: alpha 5.4 degrees, throttle 0.35. 50 m/s: 2.5 degrees, 0.42. 60 m/s: 0.9 degrees, 0.56. 70 m/s: -0.1 degrees, 0.76 |
| Level flight on the trim, 30 s | altitude and speed unchanged to the printed digit (500.0 m, 50.00 m/s) |
| 30 degree turn at 50 m/s | 0.1119 rad/s against 0.1142 predicted (2 %) |
| Take-off roll (full throttle, rotate at 30 m/s) | lift-off after 325 m |
| Space assist stop (spin 1 rad/s, drift 10 m/s) | 1.25 s |
| Step cost, starter | valley 5.2 us per 1/60 s step (4 substeps, terrain samples), orbit 0.9 us |

## Where it is wired

**`--kind flight`** (examples/flight, "Skyline Rings") has two courses:
- **Valley run.** A take-off from a runway on a generated 6 km heightfield, then eight rings down a winding
  valley. It uses the arcade assist by default (T for the raw airframe) and has a stall warning, flaps and
  brakes.
- **Orbit gates.** Eight gates among seeded rocks 4,000 km from the origin, with the floating origin and
  flight assist (T for Newtonian flight).

C switches between the chase and cockpit cameras. The cockpit has a rolled view, a horizon line projected from
the scene and an instrument panel. Crashing or running out of time loses; the finish ring wins. The headless
check flies both courses with the autopilot on the raw airframe. A rerun must be hash-identical, and the
scripted input check plays the valley, a crash and the orbit through the bindings.

## Gaps

- The craft is not in `R3D_Body_World`: it collides only with the ground callback (and whatever the game tests,
  such as the starter's rock spheres). Hitting a building means the game tests its own shapes.
- One rigid body: no flexible wings, no damage model, no fuel burn (mass is constant), no propeller torque or
  P-factor, no ground effect, no adverse yaw, no spin model beyond what the coefficients give.
- Wind is a constant `wind` vector: no turbulence, gusts or thermals.
- The gear is fixed (no retraction) and there are no floats or skis.
- The atmosphere is exponential density only: no temperature, Mach effects or compressibility (fine to a few
  hundred km/h).
- The space mode has no orbital mechanics (no central-body gravity unless the game sets `gravity` as a
  constant), no RCS fuel and no docking.
- The floating origin is per game: the engine does not rebase other systems for you. The starter keeps world
  positions in f64 and converts them; a game with many moving bodies shifts them by the returned amount.
- Helicopters and gliders: no rotor model. A glider is the trainer with `thrust_max = 0`.
- Vulkan: the camera roll is shared (it goes through `r3d_camera_view`), but the flight starter draws with the
  GL renderer, like the other 3D starters.
