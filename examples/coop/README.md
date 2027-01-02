## coop: Lantern Watch (co-op starter, online)

Three players on one team hold the lantern in the middle of a walled yard against ten waves of creatures
that come through the gates, one open gate a player (west, north, east). Crawlers are quick, brutes slow and
tough, spitters stop at range and lob acid that lands where it was aimed 0.8 s later (the circle shows
where). Creatures go for a player within reach, otherwise for the lantern.

- **Win:** clear the tenth wave. **Lose:** the lantern breaks, or the whole team is down at once.
- Shots aim themselves at the nearest creature within 12; a dash (three times the speed for 0.2 s, 3 s
  cooldown) gets you out of trouble.
- At 0 health a player goes down and bleeds out in 20 s unless a teammate stands by them for 2 s (a revive,
  back up at half health). A player who bled out is back at the next wave; between waves the standing patch up.
- Every player holds a gate: an idle player leaves theirs open and the team loses the lantern.

Controls: WASD / arrows / left stick move, Space / J / pad A shoot (held), Left Shift / K / pad B dash,
F3 the network panel, Esc / pad Start pause. With `--couch` a second local player plays on the keypad
(8 4 5 6 move, 0 shoot, . dash) in place of a bot client. Every action is rebindable in Controls.

### Online (always)

The match is server-authoritative over the engine's client-server netcode (docs/ONLINE.md): one process
runs a listen server (the World, the creatures) and three clients (you and two bot clients, or you, a second
local player and a bot client) on their own UDP sockets on 127.0.0.1 with sealed packets and connect tokens;
simulated latency, jitter and loss on every socket (`--net-lag MS` one way, default 30; `--net-loss PCT`,
default 1).

- Your movement and dash are predicted and reconciled (Net_Smooth hides the corrections); shots, hits, downs
  and revives are the server's. Teammates and creatures are interpolated from 20 Hz snapshots (the nearest 56
  creatures); the extras carry the clock, the wave, the lantern, the team board (kills, downs, revives,
  bleed-out and revive timers), your health, your events, the acid in the air and the effects.
- F3 (`--net-stats` in a shot) shows ping, loss, corrections, interpolation delay and bandwidth.

    coop --seed N          the good team wins a match (rerun identical; 40 s in the world freezes 2.5 s and
                           every client's predicted player must equal the server's), an idle player costs the
                           team a match, the scripted input check; 80 ms RTT, 5 % loss
    coop --sweep A B       both pilots over seeds A..B
    coop --bench           prediction error, corrections, interpolation delay and bandwidth at
                           50 / 100 / 200 ms RTT and 0 / 5 / 20 % loss
    coop --shot F.bmp [--time S] [--menu title] [--result win|lose] [--net-stats]

The pilots: the good one holds a point between its gate and the lantern, shoots, backs off melee creatures,
steps out of landing acid and dashes when hurt; for a downed teammate only the nearest one standing goes.

Gaps: one player kind (no classes, loadouts or upgrades), no friendly fire or aiming, no drop-in / drop-out
mid match (seats are fixed at three; the engine's lobby / matchmaking is in docs/ONLINE.md), the couch mode
shares one screen and one keyboard (no split screen), creatures walk straight lines (no pathfinding around
each other).
