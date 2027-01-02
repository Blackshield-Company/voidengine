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

### Online (`--online`, the rtsonline starter)

The same skirmish in lockstep (online.odin, docs/ONLINE.md): only orders travel. Two peers each run the
whole world on 127.0.0.1 over UDP with simulated latency, jitter and loss (`--net-lag MS` one way, default
30; `--net-loss PCT`, default 2): you (the blue army; your peer holds the lockstep host) and a bot peer
commanding the red army with the commander's choices turned into orders.

- An order is queued for the turn two turns ahead (one turn = one 100 ms tick): 200 ms of input delay hides
  the round trip. The host bundles each turn's orders of both peers and sends the bundle to both; a peer runs
  a turn only when its bundle is there (else it waits: a stall). Late orders slide into the next open turn.
- Each peer sends its world's hash every turn; the host compares them and names the first turn that differs
  and the peer. F3 (or `--net-stats` for a shot) shows turn, delay, turn time, input latency, ping, stalls
  and the desync report; `--desync-at TURN` changes the bot peer's world at that turn to show it.

In the rtsonline starter START_ONLINE is true, so the window, the shots and the checks play online.

    rts_skirmish --online --seed N         the checks online, plus the lockstep check: two bot peers at
                                           60 ms RTT, 2 % loss for 120 s (same hash every turn, rerun
                                           identical), then a run with a planted desync found at its turn
    rts_skirmish --online --bench          turn time, input latency and stalls at 50 / 100 / 200 ms RTT
                                           and 0 / 5 / 20 % loss

Gaps: no edge scrolling, no control groups or shift-queued orders, no building or economy (the HQs train on
a timer), no formation picker (a group move forms a line up to eight, ranks above), units are blocky stand-ins, no minimap
clicks, a pad cursor rather than snapping to units, and the AI has one commander strategy. Online: two peers only, the host lives in a peer (it leaving ends
the game; no host migration), no rejoin in the starter (the engine's lockstep supports it: docs/ONLINE.md),
the bot peer stands in for a second person.
