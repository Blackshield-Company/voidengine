## Playing Boardside Five

Five-a-side indoor football. You play the Reds (attacking right); you control one player at a time, the
team-mate nearest the ball (marked with a ring, an arrow and YOU). Everyone else, both teams, plays the team AI:
the nearest player chases, the others hold a diamond shape that shifts with the ball, the keepers track the
ball across their goal mouth.

**Loop:** Title -> Play -> kick-off (a short pause, then the whistle) -> one period of 4:00 game time with a
kick-off after every goal -> full time -> result screen (score, shots, passes, possession, tackles won, your
season record) -> Play again (a new match from the next seed) / Title / Quit. Esc or pad Start pauses
(Resume, Settings, Controls, Title, Quit).

**Win / lose:** at full time more goals than Gold wins, fewer loses, level is a draw.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move | W A S D (or arrows) | Left stick / d-pad |
| Pass (to the open team-mate you face) | Space | A |
| Shoot (hold to charge, release to strike; the stick aims across the goal) | J / left mouse | X |
| Tackle (a short lunge; wins the ball off a close carrier) | K / right mouse | B |
| Switch player (nearest the ball) | Q | LB |
| Sprint | Left Shift | RB |
| Pause | Esc | Start |

Without the ball you switch to the team-mate nearest it automatically (held off for 0.7 s so it does not
flicker). Every action, both stick axes and the six menu actions are rebindable on the Controls page; settings
and bindings are saved in the game's per-user data folder.

Command line:

    futsal                          the window, on Title
    futsal --seed N [--seconds N] [--map FILE.bmp]
                                    headless: the AI-vs-AI match twice (hash-identical, the ball never leaves
                                    the hall or sinks) and the scripted input check: a won and a lost match
                                    through the real bindings, Play again, back to Title (one FUTSAL line)
    futsal --input-check [--seed N] the input check alone
    futsal --shot FILE.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw]
                                    one frame offscreen (SDL_VIDEODRIVER=offscreen)

The scripted check plays shorter matches (1:30) and uses `Session.skill` to slow one side (the opponents in
the match it must win, your own team in the one it must lose) so both outcomes are certain; the game itself
always plays both teams at full pace.

Gaps: one period, no halves, fouls, free kicks, kick-ins or corners (the boards and the netting above them
keep the ball in); no goalkeeper control; passes are ground passes only (no lob or through ball); players are
capsules without animation; one camera; no difficulty setting in the menu yet (`Session.skill` exists).
