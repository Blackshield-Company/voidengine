## Playing Riverline Skirmish

You command the blue army against the red army's AI commander on a seeded map of rock fields and a river
crossed by two bridges. Both HQs train a unit every three seconds (two soldiers, then an archer; at most 24
each). Fog of war hides what your units and HQ do not see: unscouted ground is dark, ground seen before is
dimmed, red units show only while you see them.

The loop: Title -> Play -> the battle -> the result screen (Play again, Title, Quit). Esc / pad Start pauses.

**Win:** destroy the red HQ. **Lose:** your HQ is destroyed. **Time limit:** at 10:00 the side with more HQ
hit points plus 10 per living unit wins; equal is a draw.

Orders: a right click on the ground moves the selection there (it shoots what comes in range on the way but
does not chase); on a red unit, attacks it (chasing it while it is seen); on the red HQ, attack-moves to it
(fighting everything seen on the way) and besieges it. Units without an order hold where they stand and
defend the ground around them. The red HQ's place is known from the start, scouted or not.

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Pan the camera | W A S D / arrows | left stick |
| Turn the camera | Q / E | LB / RB |
| Zoom | mouse wheel | RT (in) / LT (out) |
| Select (click a unit, drag a box) | left mouse | A (press, move the cursor, release for a box) |
| Order (move / attack) | right mouse | X |
| Select every unit | Tab | Y |
| Add to the selection | hold Shift while selecting | |
| Camera to your HQ | H | Back |
| Pointer | the mouse | right stick moves a cursor |
| Pause | Esc | Start |

Every row is on the Controls page and can be rebound (saved in this game's per-user data folder).

Command line:

    rts_skirmish                               play (the window opens on Title)
    rts_skirmish --seed N [--seconds N]        headless: AI vs AI twice (hash-identical, nobody in rock or
                                               water), then the scripted input check twice (identical)
    rts_skirmish --input-check [--seed N]      only the scripted check: a scripted player (keys, mouse, pad
                                               presses through the controls above) wins a round, picks
                                               Play again, loses one, goes back to Title
    rts_skirmish --shot F.ppm [--size WxH] [--menu title|pause|settings|controls] [--result win|lose|draw]
                                               one frame offscreen (SDL_VIDEODRIVER=offscreen)
    rts_skirmish --map F.bmp [--seed N]        the AI-vs-AI end as a top-down map, no window

Gaps: no edge scrolling, no control groups or shift-queued orders, no building or economy (the HQs train on
a timer), no formation picker (a group move forms a line up to eight, ranks above), units are blocky stand-ins, no minimap
clicks, a pad cursor rather than snapping to units, and the AI has one commander strategy.
