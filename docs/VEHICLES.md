# Vehicles

The engine has one ground vehicle, `R3D_Vehicle` (`src/core/vehicle3d.odin`), with two models for its
handling. Both share the suspension: four rays from the chassis into the collision world, a spring and
a damper per wheel, giving each wheel its load and the body its pitch and roll.

| Model | Set by | What it is | Where |
|---|---|---|---|
| Arcade (default) | `r3d_vehicle_default` | a planar bicycle model: linear cornering stiffness saturating at `mu * load` per axle, an engine force, brakes, drag; no wheel spin, no gearbox | `vehicle3d.odin` |
| Sim | `r3d_vehicle_sim_default`, a setup file, or `model = .Sim` | four wheels with their own spin; engine, clutch, gearbox, differential, tyre curves with combined slip, load transfer, aero | `vehicle3d_sim.odin` |

The arcade model is unchanged by the sim; `model` and `sim` are the last fields of `R3D_Vehicle`, so
older code that builds the struct keeps working.

```odin
car := ve.r3d_vehicle_sim_default({0, 1, 0})       // a 1300 kg rear-drive coupe, auto box
car.sim.gearbox.mode = .Manual
car.throttle, car.brake, car.steer = 1, 0, 0       // steer positive = left
car.sim.shift_up = true                            // one press; cleared by the step
car.sim.handbrake = 0
ve.r3d_vehicle_step(&car, &collision_world, 1.0 / 120)
car.sim.rpm, car.sim.gear, car.sim.slip_ratio[2], car.sim.slip_angle[0]   // telemetry

car, errs := ve.r3d_vehicle_setup_load("data/sim_car.json", {0, 1, 0})  // a setup file
for e in errs { fmt.eprintln(e) }                  // "vehicle.gearbox.ratios[2]: 0 must be more than 0"
```

## The step

`r3d_vehicle_step` casts the suspension rays and computes the wheel loads, then for the sim model runs
`vehicle_sim_planar` in eight substeps per step:

1. **Gearbox** (once per step): manual presses, or the auto box's shift points; a shift takes
   `shift_time` with no drive. Stopped (|speed| < 0.5 m/s), a negative throttle picks reverse and a
   positive one first gear, in either mode, so a brake-to-reverse control scheme works with a manual box.
2. **Engine and clutch** (each substep): in gear, the engine turns at the driven wheels' speed times the
   ratio. Below the launch rpm with throttle the clutch slips and holds the engine at the launch rpm,
   passing at most `clutch_torque`; below idle with no throttle it is declutched. The torque is
   `throttle * curve(rpm)` minus engine braking `(1 - throttle) * brake_torque * rpm / redline`; the
   limiter fades the fuel out over the last 100 rpm below `limiter_rpm`, so the revs never pass it.
   Traction control (if `traction_control` > 0) scales the throttle down while a driven wheel's slip
   ratio is over the target.
3. **Differential**: the axle torque is split between left and right. Open: half each. Limited slip:
   half each plus a transfer to the slower wheel, proportional to the speed difference and capped at
   `lsd_preload + lsd_ratio * |torque|`. Locked: half each, then both wheels are given their mean speed.
   AWD splits front / rear by `awd_front` first.
4. **Wheel spin**: each wheel's spin changes by drive torque minus tyre force times radius, over the
   wheel inertia, integrated with implicit damping (the tyre's slope at zero slip as a stiffness: stable
   at walking pace and at 280 km/h); brakes then remove up to their torque without turning the wheel
   backwards. The handbrake acts on the rear.
5. **Tyre forces** at each contact from the slip ratio and slip angle (below), turned into the car frame
   by the steering angle; drag and rolling resistance; the body's forward, sideways and yaw motion.
6. **Load transfer** for the next step: the body's measured acceleration moves load from front to rear
   (`mass * ax * mass_height / wheelbase`) and from the inner to the outer side
   (`mass * ay * mass_height / track`, shared `roll_front` : `1 - roll_front` between the axles).
   Downforce `downforce * v^2` adds load, shared by `downforce_front`.

## The tyre

Our own curve. With `u` the slip over the peak slip:

```
f(u) = u (2 - u)                          u <= 1   (slope 2 at 0, peak 1 at u = 1, flat there)
f(u) = s + (1 - s) exp(-k (u - 1)^2)      u > 1    (a bell down to the sliding share s, rate k = falloff)
```

* Longitudinal slip: the slip ratio `(wheel speed - ground speed) / max(|ground speed|, 1 m/s)`,
  normalised by `peak_slip`.
* Lateral slip: `tan(slip angle) / tan(peak_angle)`.
* **Combined slip**: the two normalised slips form a vector of length `rho`; the tyre gives
  `f(rho)` of its grip along that vector, split by its direction, so
  `(Fx / mu_x Fz)^2 + (Fy / mu_y Fz)^2 = f(rho)^2 <= 1`: the friction ellipse. Braking in a corner
  leaves less side force; past the peak in one direction the other falls too. The sliding share blends
  `slide_x` and `slide_y` by the squared direction cosines.
* **Load sensitivity**: `mu` is scaled by `1 - load_sens * (load / nominal_load - 1)` (clamped to
  0.5..1.2), so twice the load gives less than twice the grip.
* **Surface grip**: `sim.grip(sim.grip_user, contact_point)` returns a multiplier per wheel per step
  (nil = 1): ice, gravel, a wet patch. `rear_grip` scales the rear tyres (wider rear tyres).

`r3d_tyre_curve(u, slide, falloff)` and `r3d_tyre_force(tyre, slip_ratio, slip_angle, load, grip)` are
public and pure, for tools and tests. The kart racer's `--tyre-plot` draws both curves (at the nominal
load and at twice it) and the ellipse with combined-slip rings and the four wheels' forces.

## Helpers

| Proc | Does |
|---|---|
| `r3d_engine_torque(&engine, rpm)` | full-throttle torque (linear between curve points, 0 past the end) |
| `r3d_gear_ratio(&gearbox, gear)` | ratio times final drive; negative in reverse, 0 in neutral |
| `r3d_gear_speed(&v, gear, rpm)`, `r3d_gear_rpm(&v, gear, speed)` | road speed at engine rpm and back |
| `r3d_diff_split(diff, torque, omega_l, omega_r, preload, ratio)` | the differential's left / right torque |
| `r3d_vehicle_predict_0_100(&v)` | 0-100 km/h from a 1D model: full throttle, the auto shift points and shift time, traction of the driven axle (static load plus load transfer, load sensitivity, rear grip), drag, rolling, wheel inertia |

## Setup files

Format `"vehicle"`, version 1. Every field is optional; missing ones keep the
`r3d_vehicle_sim_default` value. `r3d_vehicle_setup_parse(text, pos, yaw)` returns the vehicle and the
errors (strings in the temp allocator); a file with any error gives the default car and all its errors
(up to 32), each naming its place:

```
vehicle: unknown field "wings" (known: format, version, name, mass, ...)
vehicle.mass: -3 must be more than 1
vehicle.drive: unknown value "6wd" (rwd, fwd, awd)
vehicle.engine.curve[1]: rpm 900 must rise (after 1000)
vehicle.gearbox.ratios[1]: 0 must be more than 0
vehicle.gearbox.efficiency: 7 is outside 0.1..1
vehicle.tyre.mu_x: expected a number
```

| Field | Default | Meaning |
|---|---|---|
| `mass`, `yaw_inertia` | 1300, 1900 | kg, kg m^2 |
| `cg_front`, `cg_rear`, `half_track`, `cg_height` | 1.25, 1.35, 0.78, 0.6 | geometry (m); `cg_height` is the chassis origin's ride height |
| `max_steer` | 0.5 | rad |
| `spring`, `damper`, `rest_len`, `max_len` | 35000, 3500, 0.6, 0.9 | suspension per wheel |
| `drag`, `downforce`, `downforce_front` | 0.38, 0.6, 0.45 | N per (m/s)^2; front share |
| `brake_force`, `brake_front` | 11000, 0.7 | N at full brake; front share |
| `drive`, `diff` | `"rwd"`, `"lsd"` | `rwd fwd awd`; `open locked lsd` |
| `awd_front`, `lsd_preload`, `lsd_ratio` | 0.4, 60, 0.3 | AWD front share; LSD N m and share |
| `traction_control` | 0.12 | target slip ratio (0 = off) |
| `mass_height`, `roll_front`, `rear_grip` | 0.45, 0.7, 1.1 | load transfer height (m), front share of the sideways transfer, rear tyre grip |
| `engine.curve` | 8 points, 300 N m peak | `[[rpm, N m], ...]`, 2..12 points, rpm rising |
| `engine.idle_rpm`, `redline_rpm`, `limiter_rpm` | 900, 7000, 7200 | the limiter at or over the redline |
| `engine.brake_torque`, `engine.inertia` | 70, 0.25 | engine braking at the redline (N m); kg m^2 |
| `gearbox.ratios` | 3.4 2.2 1.6 1.25 1.0 0.82 | 1..8 forward ratios, falling |
| `gearbox.reverse`, `final_drive`, `efficiency` | 3.2, 3.7, 0.88 | |
| `gearbox.shift_time`, `mode` | 0.25, `"auto"` | s; `auto manual` |
| `gearbox.up_rpm`, `down_rpm` | 6800, 3000 | the auto box's shift points (on road speed, not wheel spin) |
| `gearbox.clutch_torque`, `launch_rpm` | 420, 2800 | |
| `tyre.mu_x`, `mu_y`, `peak_slip`, `peak_angle` | 1.15, 1.05, 0.1, 0.14 | peak grip and where it is |
| `tyre.slide_x`, `slide_y`, `falloff` | 0.75, 0.8, 0.5 | the curve past the peak |
| `tyre.load_sens`, `nominal_load` | 0.08, 3200 | load sensitivity |
| `tyre.radius`, `inertia`, `rolling` | 0.32, 1.1, 0.012 | m, kg m^2 per wheel, rolling coefficient |

`name` is free text. The kart racer's car is `examples/kart_racer/data/sim_car.json` (`#load`ed, so
`tools/new-game.sh --kind racer3d` copies it with the game).

## Where it is used

`examples/kart_racer` (the racer3d starter): **V** on the title (pad Back) or `--car sim` gives the
player the GT sim car from `data/sim_car.json` with a manual box (**E / Q**, pad B / left shoulder),
next to the arcade kart the AI drivers keep. The HUD adds a telemetry panel (revs with redline and
limiter, gear, traction control, clutch, each wheel's slip ratio and slip angle against the peak).
The engine sound is the existing 3D audio emitter; its pitch is `0.4 + 1.3 * rpm / redline` for the sim
car (speed for karts). The `--seed` check prints a `SIM` line: the sim car picked with the car action on
the title, driven by the scripted pilot through the same bindings (shift up 300 rpm under the shift
point, down 300 under the down point, on road-speed rpm), must win, use the gearbox past 2nd, keep the
revs under the limiter and sweep the engine pitch; rerun hash-identical.

Shots: `sim-car-telemetry.png` (`kart_racer --seed 4 --car sim --shot F --size 1280x720`) and
`tyre-curves.png` (the same with `--tyre-plot`).

## Tests

`tests/test_vehicle_sim.odin`:

* engine and gears: curve points and blends, ratios, redline speed per gear by hand, rpm from speed;
* the tyre curve: 0 at 0, peak 1 at the peak, never above 1, the sliding share far out; the force peaks
  at `peak_slip` / `peak_angle` with `mu * load`; the combined-slip ellipse (inside for 24 directions x
  4 slips, on it at the peak); braking in a corner loses side force; load sensitivity; surface grip;
* the differential: open half / half, limited slip transfer and its cap, on a split-grip surface (one
  side ice) locked keeps one speed, open spins the ice wheel most and the limited slip and locked cars
  pull away faster;
* shifts: the auto box goes up one gear at a time to 5th or 6th without passing the limiter; engine
  braking slows more than neutral; a manual box stays in 1st on the limiter, a press takes `shift_time`
  with no drive, then 2nd; the auto box picks reverse when stopped and backs up;
* 0-100 km/h for RWD, FWD and AWD within 12 % of `r3d_vehicle_predict_0_100`, straight; top speed
  under the top gear's limiter speed and over 160 km/h; a steady corner holds;
* determinism: a run with throttle, brake, steering, manual shifts and the handbrake twice: identical;
* setup files: a good file read field by field; a bad one gives every error with its place; not JSON.

## Measurements

The default sim car on a flat floor (120 Hz, eight substeps, `-o:speed` build, one core):

| | computed | simulated |
|---|---|---|
| 0-100 km/h RWD | 5.01 s | 5.07 s (+1.4 %) |
| 0-100 km/h FWD | 6.27 s | 6.64 s (+6.0 %) |
| 0-100 km/h AWD | 4.94 s | 5.03 s (+1.7 %) |
| speed at the limiter, gears 1-6 | 69, 107, 147, 188, 235, 286 km/h | 227 km/h after 30 s full throttle (drag) |
| step cost | | 1.4 us per car per step (arcade: 0.1 us) |
| steady cornering at 25 m/s | | about 9.5 m/s^2 lateral at the limit, sideslip under 0.07 rad, no spin when full throttle follows |

The kart racer's sim car (seeds 1-8) wins every scripted race; 1 lap in 27-32 s, top 107-126 km/h on
these short tracks, the revs peak at 7068-7135 rpm under the 7200 limiter.

## Gaps

* **Bike lean**: not done (no two-wheel model; the arcade or sim car only). **Boats** are Phase 8 (no
  buoyancy or water forces here).
* No clutch pedal or engine stall; the engine follows the wheels in gear (its inertia is only used out
  of gear), so a downshift is instant once the shift time ends (no rev-matching blip).
* No tyre temperature, wear, pressure, camber or relaxation length; no suspension geometry (each wheel
  is a vertical spring), no anti-roll bar stiffness (`roll_front` stands in for it).
* The aero is a downforce and a drag coefficient; no ride-height sensitivity, no slipstream.
* No ABS (the brakes can lock: the tyre then slides on its sliding share); traction control is one
  target slip for all driven wheels.
* Load transfer uses the last step's acceleration (one step of lag, smoothed), not the suspension's
  pitch and roll.
* In the kart racer the sim car shares the kart's body and the AI karts' corner speed table; the AI
  drivers never drive the sim model.
* Vulkan: nothing renderer-specific in the model (CPU-side); the telemetry and the tyre plot are plain
  UI rectangles and text, but the kart racer itself runs on the GL 3D renderer only.
