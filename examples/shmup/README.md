## Playing Starfall Run

A vertical shooter. The ship flies up through five waves of fighters (straight runs, sine weavers,
divers, zigzaggers, parked turrets that fire aimed fans) to the dreadnought, a boss with a health bar
and two firing phases. Every fifth fighter carries a power-up (weapon level 1-3) or a bomb.

- **Loop:** Title -> Play -> five waves -> the dreadnought -> result screen (score, best this session,
  how far you got, enemies down, lives left, bombs used, time) -> Play again, Title or Quit.
- **Win:** the dreadnought is destroyed. **Lose:** the last of three lives is gone.
- A hit costs a life and a weapon level, with two seconds of invulnerability (the ship blinks).
  Only the cockpit is the hurtbox. Ramming a fighter destroys it but costs a life.
- A bomb clears every enemy bullet and damages everything on screen (2 at the start, up to 3).

| Action | Keyboard | Pad |
|---|---|---|
| Move | WASD / arrows | left stick / d-pad |
| Fire (hold) | Space / J | A / right trigger |
| Focus (slow, precise) | Shift | X / left trigger |
| Bomb | B / K | Y |
| Pause | Esc | Start |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B |

Every action, both move axes and the menu keys can be rebound on the Controls page (saved in this
game's per-user data folder with the Settings). Space is not a menu confirm key here, so holding fire
through the end of a round never chooses on the result screen.

Command line:

    ./shmup                          play in a window
    ./shmup --seed N [--steps N]     headless: the autopilot plays to the end and must win, invariants
                                     every step, a rerun is hash-identical; then the scripted input check
    ./shmup --input-check [--seed N] only the scripted input check: Title -> Play -> win (good pilot) ->
                                     Play again -> lose (a pilot that never fires) -> Title, through the
                                     game's own key bindings
    ./shmup --shot F.bmp [--at wave1|wave3|boss] [--menu title|pause|settings|controls] [--result win|lose]
                                     one frame without a window (software renderer)

Gaps: one stage and one boss; no continues, no high-score table on disk, no scoring for grazing or
chains; art is drawn shapes, not sprites; the autopilot plays better than a first-time player.
