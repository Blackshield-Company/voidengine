## autobattler: Clockwork Brawl (auto battler starter, online)

Four players, 30 health each. Every round opens with a shop (20 s, or until everyone is ready): gold (5 a
round plus interest, 1 for every 10 held, up to 3), five offers, buy, bench, sell, reroll (1 gold). Then the
players are paired and every pair's boards fight by themselves on a 7 x 6 arena: each unit picks the
nearest enemy, steps toward it and attacks in range. The loser loses 2 health plus half of what survived
(tier x stars). Three copies of a unit of one star merge into the next star (x1.8). Two different units of a
trait on the board turn its bonus on: Iron +3 armour, Ember attacks burn, Wild attacks a quarter faster. The
board holds 2 + round / 2 units (up to 7), melee in the front row, ranged at the back.

- **Win:** be the last one standing. **Lose:** your health reaches 0.

Controls: 1-5 buy an offer (pad: LB picks the offer, Y buys), Left / Right (A / D, d-pad) move the cursor
over your board and bench, Space / pad A moves the piece between bench and board, X / Delete / pad Back sells
it, R / pad X rerolls, F / pad RB is ready, F3 the network panel, Esc / pad Start pause. All rebindable.

### Online (always)

The match is server-authoritative and turn based over the engine's client-server session (docs/ONLINE.md),
with reliable game messages only: one process runs a listen server (the match; two of the seats are its
bots) and two clients (you and a bot client) on their own UDP sockets on 127.0.0.1 with sealed packets and
connect tokens; simulated latency, jitter and loss on every socket (`--net-lag MS`, `--net-loss PCT`).

- A command (buy, sell, bench / board, reroll, ready) goes to the server; the server answers with the
  client's state (round, phase, timer, everyone's health and place, its gold, shop, board and bench).
- When the battles start, each client gets its battle: both boards, the seed and its side. A battle is a
  pure function of those, so the client replays it to draw it and checks the result hash against the
  server's (`mismatches` in the result screen and the checks must stay 0).

    autobattler --seed N          the good pilot wins a match (rerun identical, no replay mismatch), the bad
                                  pilot (buys nothing) loses one, the scripted input check; 80 ms RTT, 5 % loss
    autobattler --sweep A B       both pilots over seeds A..B
    autobattler --bench           command round trip and bandwidth at 50 / 100 / 200 ms RTT, 0 / 5 / 20 % loss
    autobattler --shot F.bmp [--round R] [--at shop|battle] [--menu title] [--result win|lose] [--net-stats]

The pilots: the good one buys toward merges and traits, rerolls for copies from round 3, keeps interest
from round 6 and swaps stronger bench pieces in; the bots take the first offer they can afford.

Gaps: a shared unlimited pool (no copies taken out of it), no items, no player levels to buy, no positioning
by hand (the formation is automatic), no scouting of other boards, the second seat is a bot client (the
engine's lobby / matchmaking is in docs/ONLINE.md).
