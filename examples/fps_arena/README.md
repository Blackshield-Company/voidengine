## Playing Crossfire Yard

A first-person arena shooter: you and three bots (Blue, Amber, Green), free for all, in a seeded yard of
crates and cover walls. The bots share one behaviour tree: they fight what they see (you and each
other), investigate gunshots and footsteps, otherwise patrol. Shots are hitscan; cover stops them.

Your weapons come from `data/weapons.json` through the engine's weapon layer (docs/SHOOTER.md): you start
with a rifle (automatic, a climbing recoil pattern that pulls the view and recovers) and a pistol;
a shotgun (eight pellets) and a launcher (a slow round that bursts) lie in the yard as pickups, and
rifle and pistol ammo lie on the cross between the spawns (they come back after a while). Aiming
down the sights narrows the spread and the view; moving and jumping widen it. The weapon and your
arms are drawn in their own pass, so they never clip into a wall you stand against.

The fighters are Quaternius' King without his crown (CC0, `assets/character.glb`; in the engine tree the
sample reads templar3d's copy, see its ASSETS.md): idle, walk, run and strafe from the engine's
`ve.r3d_character_*`, the rifle aimed, and a ragdoll when they fall. Put your own rigged model in its place,
with its bone and clip names in `fighters_init` (render.odin).

**Loop:** Title, Play, a three second countdown, the round, the result screen (Play again, Title or
Quit). Esc / pad Start pauses (Resume, Settings, Controls, Title, Quit).

**Rule:** first to 10 frags wins. If a bot reaches 10 first, you lose. When the 4:00 clock runs out you
win only with strictly the most frags; otherwise you lose. Anyone fragged respawns after two seconds at
the spawn farthest from everyone else. You have 100 health; the rifle frags a bot in five hits up
close (less damage past 25 m); a bot needs nine hits on you.

### Controls

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move | W A S D / arrows | left stick, d-pad |
| Look | mouse | right stick |
| Fire | left mouse button, F | right trigger |
| Aim down the sights | right mouse button, E | left trigger |
| Reload (fire to cancel) | R | X |
| Next weapon / weapon 1-4 | Q, mouse wheel / 1 2 3 4 | Y |
| Jump | Space | A |
| Pause | Esc | Start |
| Menus | arrows / W S, Enter, Esc | d-pad, A, B |

Every action is on the Controls page (Esc, Controls) and can be rebound there; settings and bindings
are saved in this game's per-user data folder. The mouse is captured only while you play.
A pad rumbles when you are hit, die, frag or land a shot (Settings: Rumble, Rumble strength).

### Command line

    ./fps_arena                          the window, Title first
    ./fps_arena --seed N                 headless: four bots free for all (rerun identical, nobody inside
                                         cover or outside, someone scores), then the scripted input check
    ./fps_arena --input-check [--seed N] only the input check: a scripted player goes Title, Play, wins
                                         (first to 3), Play again, loses, Title, through the real bindings
    SDL_VIDEODRIVER=offscreen ./fps_arena --shot out.ppm [--size 1280x720]
                                         a gameplay frame; add --menu title|pause|settings|controls or
                                         --result win|lose for those screens; --ads aimed down the sights;
                                         --recoil-debug a rifle spray with its recoil pattern drawn over the
                                         crosshair
    ./fps_arena --map out.bmp [--seed N] the yard from above after the AI run (sight cones, tracers)

### Online (`--online`, the fpsonline starter)

The same game client-server (online.odin, docs/ONLINE.md). One process runs a listen server on
127.0.0.1 (the authoritative arena) and two clients on their own UDP sockets: you, and a bot client
(a sparring pilot with a slower aim) in the second seat; the last two seats are server bots. Packets
are sealed (an X25519 handshake against the server's pinned key, a connect token each,
ChaCha20-Poly1305). Every socket has simulated latency, jitter and loss (`--net-lag MS` one way,
default 30; `--net-loss PCT`, default 1).

- Your movement and weapon (recoil, ammo, reload, switching) are predicted: they answer at once; each
  snapshot (30 Hz) reconciles them with the server and smooths the difference.
- The others are drawn about 70 ms in the past, interpolated between snapshots (the delay adapts to
  the jitter); when a snapshot is late they are extrapolated for at most 0.1 s.
- Hits are the server's, with lag compensation: your shots hit the others where you saw them.
- F3 (or `--net-stats` for a shot) shows ping, loss, simulated conditions, the interpolation delay,
  corrections, replays, bandwidth and refused packets.

The rule is the same; the result screen is your own. In the fpsonline starter START_ONLINE is true, so
the window, the shots and the checks play online.

    ./fps_arena --online --seed N        the checks online, plus the online check: two bot clients at
                                         80 ms RTT, 5 % loss for 45 s, then a quiet phase after which each
                                         client's predicted fighter equals the server's exactly (rerun identical)
    ./fps_arena --online --bench         prediction error, corrections, interpolation and bandwidth at
                                         50 / 100 / 200 ms RTT and 0 / 5 / 20 % loss

### Gaps

- One arena layout per seed (the cover is mirrored into four quadrants). Bots carry one hitscan weapon
  each; only the player uses the weapon file.
- All fighters are one character model in four colours. They turn with their aim but do not lean up or down
  with it, and have no reload or hit animation. The first-person arms are blocks, moved procedurally (no
  skinned arms).
- Bots read the arena through perception only; they do not use cover tactically or jump.
- Online: a listen server in the game's process (no dedicated server binary, no host migration);
  snapshots are not delta-compressed (about 21 kB/s down per client); damage, hits and pickups are
  not predicted (the hit marker waits a round trip); pausing the menu pauses the whole local session.
- The scripted check wins against the bots on seeds 1 and 2 (CI); on a few other seeds the scripted
  player loses its winning round.
