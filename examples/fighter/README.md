## Playing the one-on-one match

Two block figures, 100 health each. By default you play the left one against the computer.

- **Loop:** Title -> Play -> knock the other out -> a second's pause -> the next round. The score counts rounds won.
- **Win a round:** the other side's health is gone. Rounds go on until you quit or start a new match.
- Hold away from the opponent to block (down and away blocks low). You cannot block in the air. A blocked kick or
  lunge still chips a little health.

| Action | Player 1 | Pad (player 1) | Player 2 (`--play 2`) |
|---|---|---|---|
| Walk | A D | d-pad left / right | Left Right |
| Jump | W | d-pad up | Up |
| Crouch | S | d-pad down | Down |
| Punch | F | X | K |
| Kick | G | B | L |
| New match | R | | R |
| Pause | Esc | Start | |
| Menus | arrows / WASD, Enter, Esc | d-pad, A, B | |

| Move | Input |
|---|---|
| Jab (quick; can go straight into the lunge) | punch |
| Heavy kick | kick |
| Sweep | down + kick |
| Launcher (lifts the opponent for a juggle) | down + punch |
| Air jab / air kick | punch / kick in the air |
| Lunge | down, down-forward, forward + punch |

Every play key can be rebound on the Controls page (saved in this game's per-user data folder).

Command line:

    ./fighter --play                 play in a window against the computer (also the default)
    ./fighter --play 2               two players on one keyboard
    ./fighter --seed N [--frames N] [--latency N] [--udp]
                                     headless: two peers play the same match over a laggy link with rollback and
                                     must stay in step
    ./fighter --shot F.bmp [--menu title|pause|settings|controls]
                                     one frame without a window (software renderer)

Gaps: no match end or round clock, no throws, no meter, one character; online play is tested headless but has no
menu; the pad plays player 1 only.
