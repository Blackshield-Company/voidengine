## Playing Tumble Works

A physics puzzle on the engine's 2D rigid-body world (`src/core/physics2d.odin`, docs/PHYSICS2D.md).
Each level is a small machine with a ball. You get a few pieces (a plank, a ramp, a bumper, a weight)
to place inside the dashed build area; then press Go: the ball is let go and the physics runs.

- **Loop:** Title -> Play -> level 1 "The gap" (bridge it, roll the ball into the pit), level 2
  "Dominoes" (get the ball over the wall, knock all three dominoes down), level 3 "Seesaw" (drop the
  weight on the seesaw, fling the ball into the basket on the shelf) -> result screen (levels cleared,
  runs, pieces placed, time) -> Play again, Title or Quit.
- **Win:** every level cleared. **Lose:** a level's three tries are used up.
- A run ends when its goal is met, when everything has come to rest, or after 9 seconds; a failed
  run costs a try and puts the level back as it was, with your pieces still placed.
- A piece can only go inside the build area and not into anything else (the ghost turns red).
  Pieces snap to a 5 px grid and turn in 15 degree steps. The weight hangs where you put it until Go.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move the cursor | WASD / arrows, or the mouse | left stick / d-pad |
| Place the piece | Space / left button | A |
| Remove the piece under the cursor | X / right button | X |
| Next piece kind | Tab | Y |
| Turn left / right | Q / E | shoulders |
| Go (let the ball go) | G | B |
| Clear all pieces (build) / give up this try (run) | R | Back |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A |

Every action, both cursor axes and the menu keys can be rebound on the Controls page (saved in this
game's per-user data folder with the Settings). Space is not a menu confirm key here.

Command line:

    ./physpuzzle                          play in a window
    ./physpuzzle --seed N                 headless: each level alone (its reference solution clears it on
                                          the first run, no pieces fail it, one piece fails the two-piece
                                          levels), then the good pilot plays the session (must win; a rerun
                                          is hash-identical), then the scripted input check
    ./physpuzzle --input-check [--seed N] only the scripted input check: Title -> Play -> win (the good
                                          pilot builds every solution through the bindings, the last one
                                          with the mouse) -> Play again -> lose (Go with no pieces, three
                                          times) -> Title
    ./physpuzzle --shot F.bmp [--at build|run] [--level 1..3] [--menu title|pause|settings|controls] [--result win|lose]
                                          one frame without a window (software renderer)

The levels do not depend on the seed: the puzzles are fixed; the seed only feeds the sparks.

Making levels: a level is a `Level` entry in game.odin (name, hint, goal, pieces, build area and a
reference solution) plus its scene in `level_build`. Keep the headless check honest: give every level
a solution that clears it and make sure an empty build fails it.

Gaps: three levels; the pieces are static except the weight (no springs, ropes or motors to place);
no level editor, no saved progress, no star ratings; art is drawn shapes.
