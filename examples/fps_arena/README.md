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

### Gaps

- One arena layout per seed (the cover is mirrored into four quadrants). Bots carry one hitscan weapon
  each; only the player uses the weapon file.
- Fighters are capsules with a visor; no character models or animation yet. The first-person arms are
  blocks, moved procedurally (no skinned arms).
- Bots read the arena through perception only; they do not use cover tactically or jump.
- The scripted check wins against the bots on seeds 1 and 2 (CI); on a few other seeds the scripted
  player loses its winning round.
