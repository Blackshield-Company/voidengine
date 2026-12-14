## Playing Crossfire Yard

A first-person arena shooter: you and three bots (Blue, Amber, Green), free for all, in a seeded yard of
crates and cover walls. The bots share one behaviour tree: they fight what they see (you and each
other), investigate gunshots and footsteps, otherwise patrol. Shots are hitscan; cover stops them.

**Loop:** Title, Play, a three second countdown, the round, the result screen (Play again, Title or
Quit). Esc / pad Start pauses (Resume, Settings, Controls, Title, Quit).

**Rule:** first to 10 frags wins. If a bot reaches 10 first, you lose. When the 4:00 clock runs out you
win only with strictly the most frags; otherwise you lose. Anyone fragged respawns after two seconds at
the spawn farthest from everyone else. You have 100 health and a 12 round magazine (four hits frag a
bot; a bot needs nine on you).

### Controls

| Action | Keyboard / mouse | Pad |
|---|---|---|
| Move | W A S D / arrows | left stick, d-pad |
| Look | mouse | right stick |
| Fire | left mouse button, F | right trigger |
| Reload | R | X |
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
                                         --result win|lose for those screens
    ./fps_arena --map out.bmp [--seed N] the yard from above after the AI run (sight cones, tracers)

### Gaps

- One weapon, one arena layout per seed (the cover is mirrored into four quadrants); no pickups.
- Fighters are capsules with a visor; no character models or animation yet.
- Bots read the arena through perception only; they do not use cover tactically or jump.
- The scripted check wins against the bots on seeds 1 and 2 (CI); on a few other seeds the scripted
  player loses its winning round.
