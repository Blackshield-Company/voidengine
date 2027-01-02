## Wreckyard

A destructible vehicle arena starter on the engine's raycast vehicle (`src/core/vehicle3d.odin`) and
breakable structures (`src/core/fracture3d.odin`, docs/DESTRUCTION.md). Four cars in a walled yard: brick
walls pre-fractured into Voronoi cells, concrete pillars cut into slabs, a low block in the middle. A hard
enough hit breaks pieces loose. The support graph lets go of whatever loses its footing. Loose pieces are
rigid bodies (`rigid3d`) in a pooled debris budget (64 at once, 14 s each, the oldest recycled first), and
the cars shove them about. Chips and dust fly where pieces break, soot marks stay on the ground (decals),
and wrecks smoke.

**Loop:** Title -> Play -> ram, smash, survive -> result screen -> Play again, Title or Quit.
**Win:** last car standing, or the most health when the bell goes at 2:30.
**Lose:** your car is wrecked, or another car has more health at the bell.

What a car hits with its nose costs it a third of what the car it hits loses, so meet them nose first and
catch them side-on. The concrete barrier round the yard hurts past 4 m/s, and so does cover that does not
break. Your car is plated against rams: it takes 60 % of what another car does to it. The other three
drivers each have a rival among themselves and settle that first, but any car that comes within 9 m is
fair game.

| Action | Keyboard | Pad |
|---|---|---|
| Accelerate | W, Up | right trigger, left stick up |
| Reverse / brake | S, Down | left trigger, left stick down |
| Steer | A / D, Left / Right | left stick |
| Handbrake | Space | A |
| Pause | Esc | Start |

Every action and axis can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./wreckyard                          play in a window
    ./wreckyard --seed N                 headless: the good pilot (lurks round the edge while the others fight,
                                         meets a car coming for it nose first, finishes off the last one)
                                         must win; the bad pilot drives into the barrier until it is a wreck
                                         (must lose); invariants every step (the debris budget among them);
                                         every run twice for identical hashes; the break check (a wall's base
                                         knocked out the same way twice breaks the same way, and the support
                                         graph lets go of the rest); then the scripted input check
    ./wreckyard --input-check [--seed N] only the scripted input check: Title -> Play -> won -> Play again ->
                                         wrecked -> Title -> Play -> pause -> Title, through the game's own bindings
    ./wreckyard --shot F.ppm [--size WxH] [--at SECONDS] [--view fracture] [--menu title|pause|settings|controls] [--result win|lose]
                                         one frame offscreen (SDL_VIDEODRIVER=offscreen); by default another car
                                         right in front of yours; --view fracture: a wall the moment a car
                                         smashes through it

The seed places the cover and breaks it: the same seed and the same driving give the same fight, piece for
piece. The scripted good pilot wins on seeds 1, 2 and 4 (the checks use them). A four-car brawl is chaotic,
and on some other seeds the pilot is wrecked: it is a script, not a solver.

Where to change things: `game.odin` holds the yard (`sim_init`: walls, pillars, the cars), the damage rules
(the constants at the top), the drivers (`drive`, `steer_to`) and the pilots; `render.odin` holds the
camera, the effects and the HUD.
