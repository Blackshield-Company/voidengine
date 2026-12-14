package voidengine

// Player settings that every game has: volumes and the window mode, kept as a
// small text file in the per-user data dir (game_data_dir) next to the saves,
// with the controls (input_action_map_to_text) in a second file. Plain
// `key value` lines, so players and support can read and fix them; unknown
// keys are ignored and missing ones keep their defaults, so a newer game reads
// an older file and the other way round.
//
//   settings.cfg:  master 1.00 / music 0.60 / sfx 1.00 / fullscreen off /
//                  quality auto / quality_tier high / quality_min performance /
//                  quality_max ultra / target_fps 0 / language en
//   controls.cfg:  input_action_map_to_text output

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import SDL "vendor:sdl2"

Game_Settings :: struct {
    master:     f32, // 0..1
    music:      f32, // 0..1, the Music bus
    sfx:        f32, // 0..1, the Sfx, Ui, Ambience and Voice buses
    fullscreen: bool,
    // render quality (quality_auto.odin): Auto governs between quality_min and
    // quality_max, Fixed holds quality_tier, Off leaves the game's own quality
    quality:      R3D_Quality_Mode,
    quality_tier: R3D_Quality_Tier,
    quality_min:  R3D_Quality_Tier,
    quality_max:  R3D_Quality_Tier,
    target_fps:   int, // 0 = the display refresh (60 when unknown)
    language:     Game_Lang, // the shared menus' language (game_text.odin; `language en|ru|el|cs`)
}

GAME_SETTINGS_DEFAULT :: Game_Settings{master = 1, music = 0.6, sfx = 1, fullscreen = false, quality = .Auto, quality_tier = .High, quality_min = .Performance, quality_max = .Ultra}
GAME_SETTINGS_FILE :: "settings.cfg"
GAME_CONTROLS_FILE :: "controls.cfg"

game_settings_to_text :: proc(s: Game_Settings, allocator := context.allocator) -> string {
    return fmt.aprintf("master %.2f\nmusic %.2f\nsfx %.2f\nfullscreen %s\nquality %s\nquality_tier %s\nquality_min %s\nquality_max %s\ntarget_fps %d\nlanguage %s\n",
        s.master, s.music, s.sfx, s.fullscreen ? "on" : "off", R3D_QUALITY_MODE_KEYS[s.quality], R3D_QUALITY_TIER_KEYS[s.quality_tier],
        R3D_QUALITY_TIER_KEYS[s.quality_min], R3D_QUALITY_TIER_KEYS[s.quality_max], max(s.target_fps, 0), GAME_LANG_KEYS[s.language], allocator = allocator)
}

// Parse settings text over the defaults. ok is false when a line is
// malformed (the rest still applies).
game_settings_from_text :: proc(text: string) -> (s: Game_Settings, ok: bool) {
    s = GAME_SETTINGS_DEFAULT
    ok = true
    rest := text
    for line in strings.split_lines_iterator(&rest) {
        l := strings.trim_space(line)
        if len(l) == 0 || l[0] == '#' { continue }
        sp := strings.index_any(l, " \t=")
        if sp < 0 { ok = false; continue }
        key := l[:sp]
        val := strings.trim_space(strings.trim_left(l[sp:], " \t="))
        switch key {
        case "master", "music", "sfx":
            v, vok := strconv.parse_f32(val)
            if !vok { ok = false; continue }
            v = clamp(v, 0, 1)
            switch key {
            case "master": s.master = v
            case "music": s.music = v
            case: s.sfx = v
            }
        case "fullscreen":
            switch val {
            case "on", "true", "1": s.fullscreen = true
            case "off", "false", "0": s.fullscreen = false
            case: ok = false
            }
        case "quality":
            found := false
            for name, m in R3D_QUALITY_MODE_KEYS { if name == val { s.quality, found = m, true } }
            if !found { ok = false }
        case "quality_tier", "quality_min", "quality_max":
            t, tok := r3d_quality_tier_from_key(val)
            if !tok { ok = false; continue }
            switch key {
            case "quality_tier": s.quality_tier = t
            case "quality_min": s.quality_min = t
            case: s.quality_max = t
            }
        case "target_fps":
            v, vok := strconv.parse_int(val)
            if !vok || v < 0 || v > 1000 { ok = false; continue }
            s.target_fps = v
        case "language":
            l, lok := game_lang_from_key(val)
            if !lok { ok = false; continue }
            s.language = l
        }
    }
    return
}

@(private = "file")
game_settings_write_file :: proc(dir, name, text: string) -> bool {
    os.make_directory_all(dir)
    path := strings.concatenate({dir, "/", name}, context.temp_allocator)
    tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
    if os.write_entire_file(tmp, transmute([]u8)text) != nil { os.remove(tmp); return false }
    os.remove(path)
    if os.rename(tmp, path) != nil { os.remove(tmp); return false }
    return true
}

// Write settings.cfg (and controls.cfg when controls is given) atomically.
game_settings_save :: proc(dir: string, s: Game_Settings, controls: ^Input_Action_Map = nil) -> bool {
    text := game_settings_to_text(s, context.temp_allocator)
    ok := game_settings_write_file(dir, GAME_SETTINGS_FILE, text)
    if controls != nil {
        ok = game_settings_write_file(dir, GAME_CONTROLS_FILE, input_action_map_to_text(controls, context.temp_allocator)) && ok
    }
    return ok
}

// Read settings.cfg (defaults when missing) and, when controls is given and
// controls.cfg exists and parses, its bindings replace those of the actions it
// names (input_action_map_merge_text; other actions keep the game's defaults).
// found is false when there was no settings file yet.
game_settings_load :: proc(dir: string, controls: ^Input_Action_Map = nil) -> (s: Game_Settings, found: bool) {
    s = GAME_SETTINGS_DEFAULT
    path := strings.concatenate({dir, "/", GAME_SETTINGS_FILE}, context.temp_allocator)
    if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
        s, _ = game_settings_from_text(string(data))
        found = true
    }
    if controls != nil {
        cpath := strings.concatenate({dir, "/", GAME_CONTROLS_FILE}, context.temp_allocator)
        if data, err := os.read_entire_file(cpath, context.temp_allocator); err == nil {
            input_action_map_merge_text(controls, string(data)) // a bad file leaves the defaults
        }
    }
    return
}

// Volumes onto a mixer (apply with audio_mixer_apply as usual).
game_settings_apply_audio :: proc "contextless" (s: Game_Settings, m: ^Audio_Mixer) {
    m.master = s.master
    m.bus[.Music] = s.music
    m.bus[.Sfx], m.bus[.Ui], m.bus[.Ambience], m.bus[.Voice] = s.sfx, s.sfx, s.sfx, s.sfx
}

// Window mode (desktop fullscreen or windowed). nil window: no-op.
game_settings_apply_window :: proc(s: Game_Settings, window: ^SDL.Window) {
    if window == nil { return }
    flags := transmute(SDL.WindowFlags)SDL.GetWindowFlags(window)
    is_full := SDL.WINDOW_FULLSCREEN_DESKTOP <= flags
    if s.fullscreen == is_full { return }
    SDL.SetWindowFullscreen(window, s.fullscreen ? SDL.WINDOW_FULLSCREEN_DESKTOP : {})
}
