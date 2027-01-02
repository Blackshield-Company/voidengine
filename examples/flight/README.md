## Flying Skyline Rings

A flight starter on the engine's flight model (`src/core/flight3d.odin`, docs/FLIGHT.md). Two courses,
picked on the title with V (or `--course`):

- **Valley run.** Take off from the runway and fly the eight rings down a winding valley in order. The
  orange ring is the next one, and the pink one is the finish. The arcade assist is on: the stick asks for
  roll and pitch rates, the wings level themselves when you let go, the rudder keeps turns coordinated, and
  the stick cannot pull past the stall. T switches the assist off so you fly the raw airframe: the elevator,
  ailerons and rudder act directly, it can stall, and you need the rudder.
- **Orbit gates.** A 6DOF craft flies eight gates among the rocks, 4,000 km from the world's origin. Flight
  assist is on: the stick asks for turn rates and the thrust asks for a speed, and letting go stops the spin
  and the drift. T switches it off for Newtonian flight, where thrust is thrust and a spin keeps spinning.
  The HUD shows the world position and how often the floating origin has moved.

**Loop:** Title -> Play -> the course -> result screen (rings, time, top speed) -> Play again, Title or Quit.
**Win:** through the finish ring. **Lose:** a crash (the ground, a hard landing over 4.5 m/s of sink, a
wing tip or the tail on the ground, a rock) or the time limit (200 s for the valley, 180 s for the orbit).

| Action | Keyboard | Pad |
|---|---|---|
| Pitch (nose down / up) | W / S, arrows | left stick |
| Roll | A / D, arrows | left stick |
| Rudder / yaw | Q / E | shoulders, right stick |
| Throttle up / down (orbit: thrust) | Left Shift / Left Ctrl | A / X |
| Wheel brakes (orbit: reverse thrust) | B | B |
| Flaps | F | d-pad down |
| Strafe and lift (orbit) | J L I K | d-pad, right stick |
| Assist on / off | T | Y |
| Chase / cockpit camera | C | right stick press |
| Course (on the title) | V | Back |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./flight                          play in a window
    ./flight --seed N                 headless: the good pilot flies both courses (must win; the orbit must
                                      rebase the floating origin), the bad pilot must crash in the valley,
                                      invariants every step, every run twice for identical hashes; then the
                                      scripted input check
    ./flight --input-check [--seed N] only the scripted input check: Title -> Play (valley) -> win -> Play
                                      again -> crash -> Title -> V (orbit) -> Play -> win -> Title, all
                                      through the game's own bindings
    ./flight --shot F.ppm [--size WxH] [--course valley|orbit] [--cam chase|cockpit] [--at SECONDS]
             [--menu title|pause|settings|controls] [--result win|lose]
                                      one frame offscreen (SDL_VIDEODRIVER=offscreen)

The good pilot flies the raw airframe (it switches the assist off first) with the engine's autopilot,
`fly_autopilot`, set for heading and height, so the check also proves the raw flight model can fly the
course. The seed moves the orbit's rocks; the course stays clear of them.

Gaps: one aircraft and one ship; no wind or turbulence; no damage model (any crash ends the run); the
gear is fixed; no landing scoring; no AI traffic; art is boxes; GL renderer only (Vulkan: see docs/FLIGHT.md).

### Day-night and weather (valley)

The valley can run under the engine's environment kit (`src/core/env_time.odin`, `src/core/env_weather.odin`,
docs/ENVIRONMENT.md; the code is `sky.odin`): `--daynight` in a window runs the clock (an hour every ten
seconds) and the seeded weather machine; the sun and moon move, the physically based sky fades into the
night colours, stars come out, and clouds, fog, wet ground, rain and snow follow the weather. For a still
frame: `--shot out.ppm --seed N --sky dawn|noon|dusk|night|HOUR [--weather clear|cloudy|rain|storm|snow|fog]`
(the spring equinox; clear unless a weather is given; the camera looks a little up the valley).
