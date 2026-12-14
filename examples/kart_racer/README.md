## Playing Ridgeline Sprint

You drive the red car from pole against five AI drivers over three laps of a seeded track that climbs a hill.
A 3-2-1 countdown holds the grid; the HUD shows lap, position, the current, last and best lap times, speed
and a map of the track ("WRONG WAY" if you turn round). Leave the tarmac or roll over for three seconds, or
press reset, and the car is put back on the centre line where you were, facing along the track. Laps count
from progress along the centre line, so cutting a corner does not pay.

**Win:** finish the three laps in the top three. **Lose:** finish fourth to sixth, or still be racing 45 s
after the winner crosses the line (did not finish). The result screen offers Play again (same track),
Title or Quit.

| Action | Keyboard | Pad |
|---|---|---|
| Throttle | W / Up | right trigger |
| Brake, then reverse when stopped | S / Down | left trigger |
| Steer | A D / Left Right | left stick, d-pad |
| Handbrake (full brakes) | Space | X |
| Back on the track | R | Y |
| Chase / bumper camera | C | right shoulder |
| Gear up / down (sim car) | E / Q | B / left shoulder |
| Kart or sim car (on the title) | V | Back |
| Pause | Esc | Start |

**Two cars.** The default is the arcade kart (the engine's arcade vehicle model: no wheel spin, no
gearbox). Press V on the title (or start with `--car sim`) for the GT sim car, the engine's simulation
model (`src/core/vehicle3d_sim.odin`, docs/VEHICLES.md) set up from `data/sim_car.json`: a 300 N m
engine with a rev limiter, a six-speed manual box (E / Q; stopped, the brake picks reverse and the
throttle first), a limited-slip rear differential, traction control, tyres that slip and slide past
their peak, load transfer under braking and cornering. Its telemetry panel shows the revs (redline and
limiter), the gear, traction control, the clutch and each wheel's slip ratio and slip angle against the
tyre's peak; the engine sound's pitch follows the revs. The AI drivers keep their karts.

Every row is rebindable on the Controls page (menu keys too); settings and controls are saved in this
game's per-user data folder.

Command line:

    ./kart_racer                                  play (Title, race, result)
    ./kart_racer --seed N [--laps N] [--map F.bmp]  headless: AI race invariants, then the scripted player
                                                  (Title -> a win -> Play again -> a loss -> Title),
                                                  then the sim car picked on the title must win (SIM line)
    ./kart_racer --input-check [--seed N]         the scripted player check alone
    SDL_VIDEODRIVER=offscreen ./kart_racer --shot F.ppm [--size WxH] [--menu title|pause|settings|controls]
                                                  [--result win|lose|draw] [--cam chase|bumper]
                                                  [--car sim|kart] [--tyre-plot]  (the sim car; its tyre curves drawn large)

Gaps: one track shape family (seeded ellipse with a hill), no barriers or collisions with scenery, cars are
boxes with no damage (the sim car has wheel spin, the karts not), the sim car shares the kart's body
mesh and the AI drivers' corner speeds, no rubber-banding or difficulty setting, no split-screen or online play,
racing has no draws (`--result draw` only shows the screen).
