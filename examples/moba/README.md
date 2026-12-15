## moba: Ember Crossing (MOBA starter, online)

Two heroes a side on a square map with three lanes from the blue base (south west) to the red base (north
east): two towers a lane a side and a nexus in each base. Minion waves (three melee, one ranged a lane a side)
leave every 24 s and fight whatever they meet. You play one blue hero with a bot teammate against two red bots.

- **Win:** destroy the red nexus. **Lose:** yours falls. After 12 minutes the nexus with more health wins.
- An inner tower can be hit only after the outer one of its lane falls, a nexus only after one of its team's
  inner towers falls. Towers shoot minions first, and a hero that hits one of their heroes.
- Heroes auto-attack the nearest foe in reach (heroes first; a tower your minions are tanking before minions).
  Kills and minions nearby give experience; each level adds health, mana and power. A fallen hero respawns at
  the fountain, which heals.
- Abilities come from `data/abilities.json` (engine abilities.odin: costs, cooldowns, a cast time, effects
  that tick and change stats): Flare (a bolt at the nearest foe that burns), Ward (heal over time), Rush
  (half again as fast for 3 s), Cinderfall (after 0.5 s, fire on a circle).

Controls: WASD / arrows / left stick move, Space / J / pad A attack (held), Q E R F (or 1-4, pad X Y LB RB)
the abilities, F3 the network panel, Esc / pad Start pause. Every action is rebindable in Controls.

### Online (always)

The match is server-authoritative over the engine's client-server netcode (docs/ONLINE.md): one process
runs a listen server (the World; the red heroes are its bots) and two clients (you and the bot teammate) on
their own UDP sockets on 127.0.0.1 with sealed packets and connect tokens; simulated latency, jitter and loss
on every socket (`--net-lag MS` one way, default 30; `--net-loss PCT`, default 1).

- Your hero's movement is predicted and reconciled (Net_Smooth hides the corrections); attacks and abilities
  are the server's, their results arrive in the snapshot. The other heroes and the minions are interpolated
  from 20 Hz snapshots; the server sends each client the minions in its area of interest (engine aoi.odin,
  radius 30, the nearest 56), tower health, the scoreboard, its own health / mana / cooldowns, its events and
  the effects.
- F3 (`--net-stats` in a shot) shows ping, loss, corrections, interpolation delay and bandwidth.

    moba --seed N          the good pilot wins a match (rerun identical; after a minute the world freezes
                           2.5 s and every client's predicted hero must equal the server's), the bad pilot
                           (stays home) loses one, the scripted input check; 80 ms RTT, 5 % loss
    moba --sweep A B       both pilots over seeds A..B
    moba --bench           prediction error, corrections, interpolation delay and bandwidth at
                           50 / 100 / 200 ms RTT and 0 / 5 / 20 % loss
    moba --shot F.bmp [--time S] [--menu title] [--result win|lose] [--net-stats]

The pilots: the good one split-pushes the hero-free top lane (siege when its minions tank a tower, Flare and
Cinderfall on waves and heroes, Rush back to lane, Ward when hurt) and fights a hero that comes to defend;
the bots hold their lane, trade, defend a tower an enemy hero is at (the nearest goes) and retreat when hurt.

Gaps: one hero kind (no picks, items or shop), no fog of war (the AOI filter only trims what is sent), no
jungle, bots without last-hitting or ganks, the second seat is a bot client (no lobby in the starter: the
engine's lobby / matchmaking is in docs/ONLINE.md), abilities choose their own targets (no aiming).
