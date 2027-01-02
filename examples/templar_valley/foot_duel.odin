package templar_valley

// ============================================================================
// Foot combat: a sparring knight of the order waits on the spur road; walk up
// to him on foot and the bout starts. The fight is the engine's melee_duel
// (src/core/melee_duel.odin), the same one dusk_chapel's guardian fights:
// directional blows, shield and sword guards, timed parries and ripostes,
// stamina, glancing blows on plate. He fences with a Duel_Brain; the player
// fences from the keyboard (FOOT_DUEL_CONTROLS) or, in --showcase duel, a
// second brain plays the player's side through the same steps.
// The arms of both knights are posed by the fencing layer
// (foot_duel_pose.odin); his body plays the knight's CMU clips (Idle_Sword,
// Walk, Run, HitRecieve, Death). A beaten knight goes down (Death clip) and
// gets up after FD_DOWN_S; the bout can start again.
// Off (no knight, nothing stepped) unless --duel or the duel showcase turns
// it on: the fixture routes and the other showcases do not see it.
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import ve "../../src/core"
import onfoot "onfoot"

FD_PLAYER :: ve.DUEL_KNIGHT
// the sparring brother: a little slower than the player, as heavily armoured
FD_FOE :: ve.Duel_Def{
    windup = 0.48, strike = 0.16, recover = 0.42, damage = 30, reach = 1.8,
    stamina = 105, regen = 22, regen_guard = 13, regen_delay = 0.6,
    cost_blow = 13, cost_block_shield = 0.35, cost_block_sword = 0.7, cost_parry = 6, cost_parried = 12,
    parry_window = 0.15, parry_relock = 0.45, riposte_window = 0.7, riposte_speed = 0.55,
    stagger = 0.5, parried_stagger = 0.6, broken = 1.1, recoil = 0.15,
    exhausted = 0.25, armour = 0.6,
}
FD_FOE_SKILL, FD_FOE_PARRY, FD_FOE_AGGRESSION :: f32(0.8), f32(0.6), f32(0.9)
FD_FOE_SEED :: u64(0x73706172) // "spar"
FD_HP :: f32(120) // a sparring bout: a little longer than a fight to the death
FD_ENGAGE :: f32(9)      // on foot inside this the brother squares up and comes on
FD_LOCK :: f32(3.5)      // inside this both face each other (the arms layer comes in)
FD_RANGE :: f32(2.2)     // the brain fences inside this
FD_MIN_GAP :: f32(1.1)   // bodies never closer (shield to shield)
FD_BODY_R :: f32(0.42)   // hit body of either knight
FD_WALK, FD_RUN :: f32(1.3), f32(3.2)
FD_DOWN_S :: f32(6)      // a beaten knight lies this long, then the bout can start again
FD_CAPTION_S :: f32(0.9)
FD_SPOT :: [2]f32{18, -1} // from TREK[0]: on the spur road (the stretch the foot showcase walks)

Fd_Clip :: enum { Idle, Walk, Run, Hurt, Death }

// What a knight telegraphs this frame (ve.duel_tell) and the caption it leaves.
Fd_Show :: struct {
    tell:  ve.Duel_Tell,
    side:  ve.Duel_Guard,
    cap:   ve.Duel_Tell,
    cap_s: f32,
    parries: int, // the fighter's parry count last frame (PARRY is captioned on a parry made, not on every raise)
    combo:   bool, // the riposte came out of this fighter's parry: "PARRY - RIPOSTE"
}

// The player's fencing for one step (keyboard or the showcase brain).
Fd_Input :: struct {
    attack: bool,
    dir:    ve.Duel_Dir,
    guard:  bool,
    side:   ve.Duel_Guard,
}

Foot_Duel :: struct {
    on, ready: bool,
    home:      [3]f32,
    home_face: f32,
    // the sparring knight
    pos:     [3]f32,
    facing:  f32, // heading: forward (cos, 0, sin), as g.heading
    speed:   f32,
    pose:    ve.R3D_Model_Pose,
    anim:    ve.R3D_Anim_Player,
    clip:    int,
    clips:   [Fd_Clip]int,
    motion:  ve.R3D_Motion_Track,
    arms:    [2]Duel_Pose, // player, brother
    // the fight
    duel:    [2]ve.Duel_Fighter,
    hp:      [2]f32,
    brain:   ve.Duel_Brain, // the brother's
    bot:     ve.Duel_Brain, // the player's, when a script fences (showcase)
    bot_on:  bool,
    engaged: bool,
    down:    [2]f32, // > 0: lying (seconds)
    hurt_s:  [2]f32,
    shows:   [2]Fd_Show,
    // counts (DUEL line)
    hits:    [2]int, // landed on the other
    bouts, wins: int,
    pending: Fd_Input, // keyboard blows between steps
}

fd_matrix :: proc(g: ^Game) -> linalg.Matrix4f32 {
    fd := &g.fd
    return yaw_scale_matrix(fd.pos, math.PI / 2 - fd.facing, {g.king_scale, g.king_scale, g.king_scale})
}

fd_fwd :: proc(heading: f32) -> [3]f32 { return {math.cos(heading), 0, math.sin(heading)} }

fd_player_pos :: proc(g: ^Game) -> [3]f32 { return g.of.run.kcc.pos }

// Place the brother at a spot on the ground, facing `face` (heading).
fd_init :: proc(g: ^Game, at: [2]f32, face: f32) {
    fd := &g.fd
    fd.on = true
    fd.home = ground_pos(g, at)
    fd.home_face = face
    fd.pos, fd.facing = fd.home, face
    for i in 0 ..< 2 { fd.hp[i] = FD_HP; fd.down[i] = 0 }
    fd.duel[0] = ve.duel_fighter_make(FD_PLAYER)
    fd.duel[1] = ve.duel_fighter_make(FD_FOE)
    fd.brain = ve.duel_brain_make(FD_FOE_SEED, FD_FOE_SKILL, FD_FOE_PARRY, FD_FOE_AGGRESSION)
    if !g.real_chars || fd.ready { return }
    model := &g.assets[g.king].model
    ve.r3d_model_pose_init(&fd.pose, model)
    names := [Fd_Clip]string{.Idle = "Idle_Sword", .Walk = "Walk", .Run = "Run", .Hurt = "HitRecieve", .Death = "Death"}
    for n, c in names {
        fd.clips[c] = ve.r3d_anim_find_clip(model.clips[:], n)
        if fd.clips[c] < 0 { fd.clips[c] = ve.r3d_anim_find_clip(model.clips[:], "Idle") }
    }
    ve.r3d_anim_player_init(&fd.anim, fd.clips[.Idle])
    fd.clip = fd.clips[.Idle]
    fd.ready = true
}

fd_destroy :: proc(g: ^Game) {
    if g.fd.ready { ve.r3d_model_pose_destroy(&g.fd.pose) }
}

// The player stands to fence (the sword drawn, facing the brother).
fd_squared :: proc(g: ^Game) -> bool {
    fd := &g.fd
    if !fd.on || g.mounted || g.mmo.use_m || rider_down(g) { return false }
    if fd.down[0] > 0 || fd.down[1] > 0 { return false }
    d := fd.pos - fd_player_pos(g)
    return fd.engaged && linalg.length(d.xz) < FD_LOCK
}

// The sword stays drawn while a bout is on (sb_begin: not sheathed).
fd_drawn :: proc(g: ^Game) -> bool { return g.fd.on && g.fd.engaged && !g.mounted && !g.mmo.use_m && g.fd.down[0] <= 0 }

// Heading from the player to the brother.
fd_face_foe :: proc(g: ^Game) -> f32 {
    d := g.fd.pos - fd_player_pos(g)
    return math.atan2(d.z, d.x)
}

// The showcase's player: a careful fencer.
fd_bot_input :: proc(g: ^Game, skill, parry, aggression: f32, seed: u64) -> (it: Fd_Input, move: [2]f32) {
    fd := &g.fd
    if !fd.bot_on { fd.bot = ve.duel_brain_make(seed, skill, parry, aggression); fd.bot_on = true }
    to := fd.pos - fd_player_pos(g)
    dist := linalg.length(to.xz)
    if fd.down[1] > 0 || fd.down[0] > 0 { return }
    if dist > FD_RANGE {
        move = linalg.normalize([2]f32{to.x, to.z}) * (dist > 5 ? 1 : 0.6)
        return
    }
    b := ve.duel_brain_step(&fd.bot, &fd.duel[0], &fd.duel[1], dist, onfoot.DT)
    it = {attack = b.attack, dir = b.dir, guard = b.guard, side = b.side}
    // the brother closes in himself: step in only when out of reach, so the bout does not drift down the road
    adv := b.advance
    if adv > 0 && dist < fd.duel[0].def.reach { adv = 0 }
    if abs(adv) > 0.01 && dist > 1e-3 { move = [2]f32{to.x, to.z} / dist * adv * 0.6 }
    return
}

// One simulation step of the bout, after the player's controller step.
fd_step :: proc(g: ^Game, in_: Fd_Input) {
    fd := &g.fd
    if !fd.on { return }
    dt := onfoot.DT
    pp := fd_player_pos(g)
    to_p := pp - fd.pos
    dist := linalg.length(to_p.xz)
    on_foot := !g.mounted && !g.mmo.use_m && !rider_down(g)
    for i in 0 ..< 2 { fd.hurt_s[i] += dt }
    // lying after a lost bout; then back on the feet and to the start
    for i in 0 ..< 2 {
        if fd.down[i] <= 0 { continue }
        fd.down[i] += dt
        if fd.down[i] >= FD_DOWN_S {
            fd.down = {}
            fd.hp = {FD_HP, FD_HP}
            fd.duel[0] = ve.duel_fighter_make(FD_PLAYER)
            fd.duel[1] = ve.duel_fighter_make(FD_FOE)
            fd.engaged = false
        }
        return
    }
    if !fd.engaged && on_foot && dist < FD_ENGAGE {
        fd.engaged = true
        fd.bouts += 1
    }
    if fd.engaged && (!on_foot || dist > FD_ENGAGE * 2) { fd.engaged = false }
    pd, bd := &fd.duel[0], &fd.duel[1]
    // the player's side
    if fd.engaged {
        ve.duel_guard_set(pd, in_.guard, in_.side)
        if in_.attack { ve.duel_attack(pd, in_.dir) }
    } else {
        ve.duel_guard_set(pd, false, .Left)
    }
    // the brother: walks up, then fences
    wish: [3]f32
    if fd.engaged {
        if dist > FD_RANGE {
            wish = to_p / max(dist, 1e-3) * (dist > 5 ? FD_RUN : FD_WALK)
            ve.duel_guard_set(bd, false, .Left)
        } else {
            it := ve.duel_brain_step(&fd.brain, bd, pd, dist, dt)
            ve.duel_guard_set(bd, it.guard, it.side)
            if it.attack { ve.duel_attack(bd, it.dir) }
            wish = dist > 1e-3 ? to_p / dist * it.advance * FD_WALK : {}
        }
        if bd.state == .Guard { wish *= 0.35 }
        if ve.duel_busy(bd) { wish *= 0.25 }
        if bd.state == .Stagger || bd.state == .Broken { wish *= 0.15 }
        if bd.state != .Strike && dist > 0.01 {
            want := math.atan2(to_p.z, to_p.x)
            fd.facing += clamp(ve.r3d_wrap_pi(want - fd.facing), -8 * dt, 8 * dt)
        }
    } else {
        // back to his mark, then face the road
        home := fd.home - fd.pos
        hd := linalg.length(home.xz)
        if hd > 0.3 {
            wish = home / hd * FD_WALK
            fd.facing += clamp(ve.r3d_wrap_pi(math.atan2(home.z, home.x) - fd.facing), -6 * dt, 6 * dt)
        } else {
            fd.facing += clamp(ve.r3d_wrap_pi(fd.home_face - fd.facing), -3 * dt, 3 * dt)
        }
        ve.duel_guard_set(bd, false, .Left)
    }
    wish.y = 0
    fd.pos += wish * dt
    fd.speed = linalg.length(wish.xz)
    // the bodies do not overlap (the brother steps back; the player's controller is not pushed)
    d := fd.pos - pp
    if l := linalg.length(d.xz); l < FD_MIN_GAP && on_foot {
        n := l > 1e-4 ? [3]f32{d.x, 0, d.z} / l : [3]f32{1, 0, 0}
        fd.pos += n * (FD_MIN_GAP - l)
    }
    fd.pos.y = ve.r3d_hf_height(&g.hf, fd.pos.x, fd.pos.z)
    // blows: each in its strike window, once it reaches the other's body
    pface := g.of.face
    fd_blow(g, 0, pp, pface, fd.pos, fd.facing)
    fd_blow(g, 1, fd.pos, fd.facing, pp, pface)
    for i in 0 ..< 2 {
        if fd.hp[i] <= 0 && fd.down[i] <= 0 {
            // the bout is over: the beaten knight goes down (the player yields), both lower their swords
            fd.down[i] = 1e-3
            if i == 1 { fd.wins += 1 }
            for &f in fd.duel { f.state, f.t, f.dur, f.riposte = .Ready, 0, 0, false }
        }
    }
}

@(private="file")
fd_blow :: proc(g: ^Game, i: int, apos: [3]f32, aface: f32, dpos: [3]f32, dface: f32) {
    fd := &g.fd
    if !ve.duel_step(&fd.duel[i], onfoot.DT) || fd.hp[0] <= 0 || fd.hp[1] <= 0 { return }
    a, d := &fd.duel[i], &fd.duel[1 - i]
    mask: u64
    targets := [1]ve.R3D_Hit_Target{{center = dpos + {0, 0.9, 0}, radius = FD_BODY_R}}
    swing := ve.Attack_Def{reach = a.def.reach, arc_deg = a.dir == .Thrust ? 50 : 130, height = 1.9, damage = a.def.damage}
    if len(ve.melee_arc_hits(apos, fd_fwd(aface), swing, targets[:], &mask)) == 0 { return }
    geo := ve.duel_blow_geometry(a.dir, apos, fd_fwd(aface), dpos, fd_fwd(dface), ve.duel_landing(a, d))
    r := ve.duel_resolve(a, d, geo)
    if r.damage > 0 {
        fd.hp[1 - i] -= r.damage
        fd.hurt_s[1 - i] = 0
        fd.hits[i] += 1
    }
}

// Per frame, after the player's pose: the brother's body and both knights' arms.
fd_pose :: proc(g: ^Game, dt: f32) {
    fd := &g.fd
    if !fd.on || !fd.ready { return }
    model := &g.assets[g.king].model
    // telegraphs and captions
    f := [2]^ve.Duel_Fighter{&fd.duel[0], &fd.duel[1]}
    brain := [2]^ve.Duel_Brain{fd.bot_on ? &fd.bot : nil, &fd.brain}
    for i in 0 ..< 2 {
        sh := &fd.shows[i]
        sh.tell, sh.side = ve.duel_tell(f[i], f[1 - i], brain[i])
        if !fd.engaged || fd.down[0] > 0 || fd.down[1] > 0 { sh.tell = .None; sh.cap_s = min(sh.cap_s, 0.25) }
        sh.cap_s = max(sh.cap_s - dt, 0)
        // a parry made, or a riposte under way, takes over the caption; timing a parry shows while it lasts
        if f[i].parries > sh.parries { sh.cap, sh.cap_s = .Parry, FD_CAPTION_S; sh.combo = false }
        sh.parries = f[i].parries
        #partial switch sh.tell {
        case .Riposte:
            if sh.cap != .Riposte { sh.combo = sh.cap == .Parry && sh.cap_s > 0; sh.cap, sh.cap_s = .Riposte, FD_CAPTION_S } else { sh.cap_s = max(sh.cap_s, FD_CAPTION_S * 0.5) }
        case .Parry_Wait:
            if sh.cap_s <= 0 || sh.cap == .Parry_Wait { sh.cap, sh.cap_s = .Parry_Wait, 0.2 }
        }
    }
    // the brother's clip
    bd := &fd.duel[1]
    want, loop, fade := fd.clips[.Idle], true, f32(0.2)
    switch {
    case fd.down[1] > 0: want, loop, fade = fd.clips[.Death], false, 0.15
    case ve.duel_busy(bd) || bd.state == .Guard: want, loop, fade = fd.clips[.Idle], true, 0.12
    case bd.state == .Stagger || bd.state == .Broken || fd.hurt_s[1] < 0.35: want, loop, fade = fd.clips[.Hurt], false, 0.06
    case fd.speed > 2.6: want = fd.clips[.Run]
    case fd.speed > 0.25: want = fd.clips[.Walk]
    }
    if want != fd.clip {
        ve.r3d_anim_play(&fd.anim, model.clips[:], want, fade, loop, 1)
        fd.clip = want
    }
    ve.r3d_anim_update(&fd.anim, dt)
    ve.r3d_anim_evaluate(&fd.anim, &model.skeleton, model.clips[:], fd.pose.local[:])
    ve.r3d_model_pose_finish(&fd.pose, model)
    squared := fd.engaged && linalg.length((fd.pos - fd_player_pos(g)).xz) < FD_LOCK && fd.down[0] <= 0 && fd.down[1] <= 0
    fd_arms_pose({model, &fd.pose, g.king_scale, &fd.arms[1], true}, bd, fd.down[1] > 0, squared, fd.shows[1].tell, fd.shows[1].side, dt)
}

// The player's arms (inside onfoot_pose, after the feet, before the scabbard).
fd_player_arms :: proc(g: ^Game, dt: f32) {
    fd := &g.fd
    if !fd.on || !fd.ready || g.mounted || g.mmo.use_m || rider_down(g) { return }
    model := &g.assets[g.king].model
    fd_arms_pose({model, &g.king_pose, g.king_scale, &fd.arms[0], false}, &fd.duel[0], fd.down[0] > 0, fd_squared(g), fd.shows[0].tell, fd.shows[0].side, dt)
}

// The captions over the knights' heads ("PARRY", "RIPOSTE", the side read).
fd_captions :: proc(g: ^Game) {
    fd := &g.fd
    if !fd.on || !fd.ready { return }
    if g.ui.theme.widget_h == 0 { ve.ui_init(&g.ui, ve.UI_THEME_DEFAULT) }
    screen := [2]f32{f32(g.r.width), f32(g.r.height)}
    sc := max(screen.y / 720, 1)
    ve.ui_hud_begin(&g.ui)
    vp := ve.r3d_camera_view_proj(&g.cam, screen.x / max(screen.y, 1), false)
    pos := [2][3]f32{fd_player_pos(g), fd.pos}
    for i in 0 ..< 2 {
        sh := &fd.shows[i]
        if sh.cap_s <= 0 { continue }
        text: string
        col := ve.Ui_Color{240, 232, 210, 255}
        #partial switch sh.cap {
        case .Parry_Wait: text, col = fmt.tprintf("reads %s", fd_side_name(sh.side)), {200, 210, 230, 230}
        case .Parry: text, col = "PARRY", {255, 226, 140, 255}
        case .Riposte: text, col = sh.combo ? "PARRY - RIPOSTE" : "RIPOSTE", {255, 150, 110, 255}
        case: continue
        }
        a := min(sh.cap_s / 0.25, 1)
        col.a = u8(f32(col.a) * a)
        p := pos[i] + {0, 2.2, 0}
        c := vp * [4]f32{p.x, p.y, p.z, 1}
        if c.w < 0.5 { continue }
        x, y := (c.x / c.w * 0.5 + 0.5) * screen.x, (0.5 - c.y / c.w * 0.5) * screen.y
        tw := ve.ui_text_size(&g.ui, text, 1.6 * sc)
        ve.ui_text_scaled(&g.ui, x - tw.x / 2, y, text, col, 1.6 * sc, {0, 0, 0, u8(170 * a)})
    }
    g.r.ui_cmds = ve.ui_end(&g.ui)
}

fd_side_name :: proc(s: ve.Duel_Guard) -> string {
    switch s {
    case .Left: return "left"
    case .Right: return "right"
    case .High: return "high"
    case .Centre: return "thrust"
    }
    return ""
}

// DUEL line (showcase and --duel runs).
fd_report :: proc(g: ^Game) {
    fd := &g.fd
    if !fd.on { return }
    pd, bd := &fd.duel[0], &fd.duel[1]
    fmt.printfln("DUEL templar_valley bouts=%d won=%d blows=%d/%d hits=%d/%d glances=%d/%d blocks=%d/%d parries=%d/%d ripostes=%d/%d breaks=%d/%d hp=%.0f/%.0f (player/brother)",
        fd.bouts, fd.wins, pd.blows, bd.blows, fd.hits[0], fd.hits[1], bd.glances, pd.glances, pd.blocks, bd.blocks, pd.parries, bd.parries, pd.ripostes, bd.ripostes, pd.breaks, bd.breaks, fd.hp[0], fd.hp[1])
}
