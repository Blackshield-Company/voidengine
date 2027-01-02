## Starlane

A space trading starter on the engine's 6DOF flight code (`src/core/flight3d.odin`, docs/FLIGHT.md) and
market kit (`src/core/trade.odin`). Three stations sit about 200 km apart, 300,000 km out from the world's
origin; a floating origin (`Fly_Origin`) keeps the numbers round the ship small. You start docked at
Halden Yard with 1,500 credits and a loan on the ship. Each station makes one good cheap and wants another
dear: Halden Yard mines ore and wants food, Corvin Works makes machinery and wants ore, Tessaly Farms grows
food and wants machinery. Prices move with each station's stock, so buying pushes a price up, selling
pushes it down, and stocks drift back over time.

**Loop:** Title -> Play -> trade, undock, cruise, dock -> result screen (credits, trades, dockings, distance)
-> Play again, Title or Quit.
**Win:** 12,000 credits (the ship paid off). **Lose:** the hull breaks (hitting a station faster than
4 m/s costs hull), the tank runs dry more than 20 km from any station, or 1,500 s pass (the loan comes due).

Flight is Newtonian 6DOF with flight assist (`space_assist`): the sticks ask for a velocity and turn rates,
and letting go stops the drift and the spin. The cruise drive covers the distances at up to 6 km/s. It
cannot start within 1.5 km of a station (mass lock), slows as you near one and drops out 5 km from it. It
burns a unit of fuel per 10 km, and a full tank (60) costs 8 credits a unit. Dock by flying into a
station's slot, nose first, under 6 m/s (`fly_dock_check`). Within 8 km of the nav target the docking
computer (`fly_space_steer`) flies the approach for you; steering hard takes it back.

| Action | Keyboard | Pad |
|---|---|---|
| Thrust forward / back | W / S | right / left trigger |
| Strafe, lift | A D, R F | right stick |
| Pitch, yaw | arrows | left stick |
| Roll | Q / E | shoulders |
| Cruise drive on / off | J | Y |
| Docking computer on / off | G | X |
| Next nav target | T | Back |
| Docked: select a good | 1 2 3 | d-pad left, up, right |
| Docked: buy 5 / sell 5 | B / N | A / B |
| Docked: fill the tank | V | d-pad down |
| Docked: undock | Space | left stick press |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./starlane                          play in a window
    ./starlane --seed N                 headless: the good pilot trades round the three stations until the
                                        ship is paid off (must win, dock four times and rebase the floating
                                        origin), the bad pilot rams the station it left (must lose: hull
                                        breached), invariants every step, every run twice for identical
                                        hashes; then the scripted input check
    ./starlane --input-check [--seed N] only the scripted input check: Title -> Play -> paid off -> Play
                                        again -> hull breached -> Title -> Play -> undock -> pause -> Title,
                                        all through the game's own bindings
    ./starlane --shot F.ppm [--size WxH] [--at SECONDS] [--menu title|pause|settings|controls] [--result win|lose]
                                        one frame offscreen (SDL_VIDEODRIVER=offscreen); by default the good
                                        pilot's first approach to Corvin Works

The seed moves each market's opening stock round its target, so the opening prices differ; the stations
and the loop stay the same.

Gaps: one ship and no upgrades; no combat, pirates or police; the stations do not orbit or spin; the cruise
drive is a speed rule, not a physical drive; no save mid-round; markets know nothing of each other (no
events, no supply chains); art is boxes; GL renderer only.
