package templar_valley

// Footsteps and hoof beats through the engine's positional audio
// (audio_spatial.odin), with procedurally synthesised sounds
// (audio_synth.odin): nothing to fetch. Interactive play only (the benches,
// shots and headless fixtures stay silent).
//
// Rider steps come from the King controller's Footstep / Land events (one
// sim step at a time); hoof beats from the horse clip phase crossing the
// footfall phases of the current gait.

import "core:fmt"
import ve "../../src/core"

SOUND_VARIANTS :: 4

// The listener is the follow camera, a few metres behind the knight: keep the
// player's own steps at full volume out to the camera distance.
SOUND_FALLOFF_PLAYER :: ve.Audio_Falloff{min_distance = 12, max_distance = 45, rolloff = 1, pan_width = 0.5}

Sound :: struct {
    ready:      bool,
    step_n:     int,
    hoof_n:     int,
    last_phase: f32, // horse clip phase at the last hoof check
    last_gait:  ve.R3D_Horse_Gait,
}

sound_init :: proc(g: ^Game) {
    a := &g.e.audio
    if g.headless || g.deterministic || !a.initialized { return }
    n := ve.audio_synth_register(a, "tv_step", .Footstep, SOUND_VARIANTS)
    n += ve.audio_synth_register(a, "tv_land", .Land, 2)
    n += ve.audio_synth_register(a, "tv_hoof", .Hoof, SOUND_VARIANTS)
    g.snd.ready = n == SOUND_VARIANTS * 2 + 2
    fmt.printfln("templar_valley: %d synthesised sounds (footsteps, landing, hooves)%s", n, g.snd.ready ? "" : " - incomplete, audio off")
}

// Footfall phases (0..1 of the clip cycle) per gait: four-beat walk,
// two-beat trot (diagonal pairs land together), three-beat canter,
// four-beat gallop.
hoof_beats :: proc(gait: ve.R3D_Horse_Gait) -> []f32 {
    @(static) walk := [4]f32{0, 0.25, 0.5, 0.75}
    @(static) trot := [2]f32{0, 0.5}
    @(static) canter := [3]f32{0, 0.18, 0.36}
    @(static) gallop := [4]f32{0, 0.1, 0.32, 0.42}
    switch gait {
    case .Halt:   return nil
    case .Walk:   return walk[:]
    case .Trot:   return trot[:]
    case .Canter: return canter[:]
    case .Gallop: return gallop[:]
    }
    return nil
}


// After each sim step: the rider's footstep / landing events.
sound_after_step :: proc(g: ^Game) {
    if !g.snd.ready || !g.of.run.extra.anim.ready { return }
    k := &g.of.run.extra.anim.controller
    if k.mounted { return }
    lis := ve.audio_listener_from_camera(&g.cam)
    feet := g.of.run.kcc.pos
    for ev in k.events {
        switch ev.kind {
        case .Footstep:
            ve.audio_play_sound_at(&g.e.audio, SOUND_STEP_NAMES[g.snd.step_n % SOUND_VARIANTS], lis, feet, SOUND_FALLOFF_PLAYER)
            g.snd.step_n += 1
        case .Land:
            ve.audio_play_sound_at(&g.e.audio, SOUND_LAND_NAMES[g.snd.step_n % 2], lis, feet, SOUND_FALLOFF_PLAYER)
            g.snd.step_n += 1
        case .Takeoff:
        }
    }
}

// After the horse pose: hoof beats when the clip phase crossed a footfall.
sound_hooves :: proc(g: ^Game, phase: f32, key: ve.R3D_Horse_Anim_Key) {
    if !g.snd.ready { return }
    h := g.of.run.extra.ride.keeper.horse
    if h == nil { return }
    prev := g.snd.last_phase
    g.snd.last_phase = phase
    if key.idle || key.halt || key.gait != g.snd.last_gait { g.snd.last_gait = key.gait; return }
    lis := ve.audio_listener_from_camera(&g.cam)
    for beat in hoof_beats(key.gait) {
        if ve.audio_phase_crossed(prev, phase, beat) {
            ve.audio_play_sound_at(&g.e.audio, SOUND_HOOF_NAMES[g.snd.hoof_n % SOUND_VARIANTS], lis, h.pos, SOUND_FALLOFF_PLAYER)
            g.snd.hoof_n += 1
        }
    }
}

SOUND_STEP_NAMES := [SOUND_VARIANTS]string{"tv_step_0", "tv_step_1", "tv_step_2", "tv_step_3"}
SOUND_LAND_NAMES := [2]string{"tv_land_0", "tv_land_1"}
SOUND_HOOF_NAMES := [SOUND_VARIANTS]string{"tv_hoof_0", "tv_hoof_1", "tv_hoof_2", "tv_hoof_3"}
