package voidengine

// Editor components: typed schemas for the engine's systems, so the editor
// can place, inspect and edit them on scene nodes. A component on a node is
// ordinary properties, so the command layer (undo, merge, groups, save/load,
// prefabs, the live link) needs nothing new:
//
//   "@body3d": true            the marker: the node has the component
//   "body3d.mass": 12.5        one property per field, "<component>.<field>"
//
// The schemas name the engine struct each component configures (`system`) and
// the doc that explains it. Choice fields are strings checked against their
// choices; numbers are checked against their range. Games read the values
// with scene_doc_load and the scene_comp_* helpers (scene_doc.odin), or keep
// their own numbers in code and use the scene for what they bind.
//
// Project kinds: ED_KINDS lists every kind `make new` / tools/new-game.sh
// makes (the Makefile's KINDS, in order; a test keeps them equal), with the
// systems its starter uses. ed_kind_scene builds the kind's editor scene (the
// templates/scenes/<kind>.vscene.json files that new-game.sh copies to
// scenes/main.vscene.json; another test keeps those equal to what this builds).
//
// Protocol ops (editor_proto.odin, docs/EDITOR-PROTOCOL.md): components,
// component_add, component_set, component_remove, kinds, kind_scene.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"

Ed_Field_Kind :: enum u8 { Bool, Int, Float, String, Vec3, Choice }

Ed_Field :: struct {
    name:    string,
    kind:    Ed_Field_Kind,
    b:       bool,     // defaults by kind
    i:       i64,
    f:       f64,
    s:       string,   // String, and Choice (one of choices)
    v:       [3]f32,
    lo, hi:  f64,      // Int / Float range (lo == hi: any value)
    choices: []string, // Choice
    help:    string,
}

Ed_Component :: struct {
    id:       string, // lowercase, digits, _ (the property prefix)
    label:    string,
    category: string,
    dims:     u8,     // 2: 2D games, 3: 3D games, 0: both
    system:   string, // the engine source that runs it
    doc:      string, // docs/ page that explains it
    fields:   []Ed_Field,
}

ED_COMPONENT_MARK :: "@" // "@<id>": true marks a component on a node

ED_COMPONENT_CATEGORIES := [?]string{
    "Game", "Gameplay", "AI", "Physics", "Vehicles", "Characters", "Camera", "Environment", "Rendering",
    "Scale", "Online", "Open world", "Frontier", "Audio", "2D", "Level",
}


ED_COMPONENTS := [?]Ed_Component{
    // ---- Game -----------------------------------------------------------
    {id = "game_flow", label = "Game flow", category = "Game", system = "game_flow.odin, game_menu.odin, game_settings.odin", doc = "docs/GAME-READY.md", fields = {
        {name = "title", kind = .String, s = "My Game", help = "window and title screen text"},
        {name = "start", kind = .Choice, s = "title", choices = {"title", "play"}, help = "open on the title page or straight into a round"},
        {name = "time_limit", kind = .Float, f = 0, lo = 0, hi = 36000, help = "seconds per round (0 = none)"},
        {name = "seed", kind = .Int, i = 1, lo = 0, hi = 2147483647, help = "default --seed"},
        {name = "pause_menu", kind = .Bool, b = true},
        {name = "quality_row", kind = .Bool, b = true, help = "a Quality row on the Settings page (game_menu_enable_quality)"},
    }},
    // ---- Gameplay -------------------------------------------------------
    {id = "health", label = "Health", category = "Gameplay", system = "gameplay.odin", doc = "docs/GAME-READY.md", fields = {
        {name = "hp", kind = .Int, i = 100, lo = 1, hi = 1000000},
        {name = "regen", kind = .Float, f = 0, lo = 0, hi = 1000, help = "hp per second"},
        {name = "team", kind = .Choice, s = "player", choices = {"player", "enemy", "neutral"}},
        {name = "invulnerable_s", kind = .Float, f = 0.5, lo = 0, hi = 10, help = "after a hit"},
    }},
    {id = "abilities", label = "Abilities", category = "Gameplay", system = "abilities.odin (Ability_Def, abilities_json.odin)", doc = "docs/ABILITIES.md", fields = {
        {name = "file", kind = .String, s = "data/abilities.json", help = "ability definitions (abilities_json.odin)"},
        {name = "slots", kind = .Int, i = 4, lo = 1, hi = 12},
        {name = "gcd", kind = .Float, f = 1, lo = 0, hi = 5, help = "global cooldown, seconds"},
        {name = "resource", kind = .String, s = "mana"},
        {name = "resource_max", kind = .Float, f = 100, lo = 0, hi = 100000},
    }},
    {id = "inventory", label = "Inventory", category = "Gameplay", system = "inventory_grid.odin (Inv_Grid), ui_inventory.odin", doc = "docs/UI-KIT.md", fields = {
        {name = "cols", kind = .Int, i = 8, lo = 1, hi = 32},
        {name = "rows", kind = .Int, i = 4, lo = 1, hi = 32},
        {name = "equip", kind = .String, s = "Weapon,Armor", help = "equip slot labels, comma separated"},
        {name = "stack_max", kind = .Int, i = 20, lo = 1, hi = 9999},
    }},
    {id = "crafting", label = "Crafting station", category = "Gameplay", system = "craft.odin (Craft_Recipe)", doc = "docs/GENRES.md", fields = {
        {name = "station", kind = .String, s = "workbench", help = "recipes that name this station need it"},
        {name = "recipes", kind = .String, s = "data/recipes.json"},
        {name = "craft_s", kind = .Float, f = 1, lo = 0, hi = 600},
    }},
    {id = "dialogue", label = "Dialogue", category = "Gameplay", system = "dialogue.odin, quest.odin", doc = "docs/TEXT.md", fields = {
        {name = "file", kind = .String, s = "data/dialogue.json"},
        {name = "start", kind = .String, s = "start", help = "the first node"},
        {name = "quest", kind = .String, s = "", help = "quest started by talking (empty = none)"},
    }},
    // ---- AI ---------------------------------------------------------------
    {id = "ai_brain", label = "AI behaviour", category = "AI", system = "behavior.odin, entity_behaviour.odin", doc = "docs/ENTITIES.md", fields = {
        {name = "behaviour", kind = .Choice, s = "patrol", choices = {"idle", "patrol", "chase", "guard", "flee", "custom"}},
        {name = "tick_hz", kind = .Float, f = 10, lo = 1, hi = 60},
        {name = "aggro_range", kind = .Float, f = 12, lo = 0, hi = 1000},
        {name = "leash_range", kind = .Float, f = 30, lo = 0, hi = 5000},
        {name = "difficulty", kind = .Float, f = 0.5, lo = 0, hi = 1},
    }},
    {id = "perception", label = "Perception", category = "AI", system = "perception.odin (Perceiver)", doc = "docs/SHOOTER.md", fields = {
        {name = "sight_range", kind = .Float, f = 20, lo = 0, hi = 2000},
        {name = "fov_deg", kind = .Float, f = 110, lo = 1, hi = 360, help = "full cone angle"},
        {name = "hearing", kind = .Float, f = 1, lo = 0, hi = 10, help = "multiplier on sound radii"},
        {name = "mask", kind = .Int, i = 1, lo = 0, hi = 4294967295, help = "occluder layers for line of sight"},
    }},
    {id = "nav_agent", label = "Navigation agent", category = "AI", system = "navmesh.odin, pathfind.odin, crowd.odin", doc = "docs/SCALE.md", fields = {
        {name = "radius", kind = .Float, f = 0.4, lo = 0.05, hi = 20},
        {name = "height", kind = .Float, f = 1.8, lo = 0.1, hi = 50},
        {name = "max_speed", kind = .Float, f = 4, lo = 0, hi = 200},
        {name = "max_slope_deg", kind = .Float, f = 40, lo = 0, hi = 89},
        {name = "step_height", kind = .Float, f = 0.4, lo = 0, hi = 5},
        {name = "avoid", kind = .Bool, b = true, help = "local avoidance through the crowd"},
    }},
    // ---- Physics ------------------------------------------------------------
    {id = "body3d", label = "Rigid body 3D", category = "Physics", dims = 3, system = "rigid3d.odin (R3D_Body), rigid3d_shapes.odin", doc = "docs/PHYSICS3D.md", fields = {
        {name = "shape", kind = .Choice, s = "box", choices = {"sphere", "box", "capsule", "hull", "compound"}},
        {name = "mass", kind = .Float, f = 10, lo = 0, hi = 1000000, help = "kg (0 = static)"},
        {name = "radius", kind = .Float, f = 0.5, lo = 0.01, hi = 1000, help = "sphere, capsule"},
        {name = "half", kind = .Vec3, v = {0.5, 0.5, 0.5}, help = "box half extents, m"},
        {name = "restitution", kind = .Float, f = 0.2, lo = 0, hi = 1},
        {name = "friction", kind = .Float, f = 0.6, lo = 0, hi = 4},
        {name = "layer", kind = .Int, i = 1, lo = 0, hi = 4294967295},
        {name = "collision_group", kind = .Int, i = 0, lo = 0, hi = 4294967295, help = "same group: no collision (0 = none)"},
    }},
    {id = "joint3d", label = "Joint 3D", category = "Physics", dims = 3, system = "rigid3d_joint.odin (R3D_Body_Joint)", doc = "docs/PHYSICS3D.md", fields = {
        {name = "kind", kind = .Choice, s = "hinge", choices = {"ball", "hinge", "slider", "weld"}},
        {name = "other", kind = .String, s = "", help = "the node it joins (empty = the world)"},
        {name = "axis", kind = .Vec3, v = {0, 1, 0}},
        {name = "lower", kind = .Float, f = 1, lo = -1000, hi = 1000, help = "hinge: radians, slider: m; lower > upper = no limit"},
        {name = "upper", kind = .Float, f = 0, lo = -1000, hi = 1000},
        {name = "cone", kind = .Float, f = 0, lo = 0, hi = 3.1416, help = "ball: half angle (0 = free)"},
        {name = "motor", kind = .Bool},
        {name = "motor_speed", kind = .Float, f = 0, lo = -1000, hi = 1000},
        {name = "motor_max", kind = .Float, f = 0, lo = 0, hi = 1000000},
    }},
    {id = "body2d", label = "Body 2D", category = "Physics", dims = 2, system = "physics2d.odin (P2D_Body)", doc = "docs/PHYSICS2D.md", fields = {
        {name = "kind", kind = .Choice, s = "dynamic", choices = {"static", "dynamic", "kinematic"}},
        {name = "shape", kind = .Choice, s = "circle", choices = {"circle", "polygon", "segment"}},
        {name = "radius", kind = .Float, f = 8, lo = 0.1, hi = 10000, help = "px"},
        {name = "half", kind = .Vec3, v = {8, 8, 0}, help = "box half extents, px (x, y)"},
        {name = "friction", kind = .Float, f = 0.5, lo = 0, hi = 4},
        {name = "restitution", kind = .Float, f = 0.1, lo = 0, hi = 1},
        {name = "gravity_scale", kind = .Float, f = 1, lo = -10, hi = 10},
        {name = "lin_damping", kind = .Float, f = 0, lo = 0, hi = 100},
        {name = "layer", kind = .Int, i = 1, lo = 0, hi = 4294967295},
        {name = "mask", kind = .Int, i = 4294967295, lo = 0, hi = 4294967295},
        {name = "sensor", kind = .Bool},
        {name = "one_way", kind = .Bool},
        {name = "fixed_rotation", kind = .Bool},
    }},
    {id = "joint2d", label = "Joint 2D", category = "Physics", dims = 2, system = "physics2d.odin (P2D_Joint)", doc = "docs/PHYSICS2D.md", fields = {
        {name = "kind", kind = .Choice, s = "revolute", choices = {"revolute", "distance", "weld", "prismatic"}},
        {name = "other", kind = .String, s = "", help = "the node it joins (empty = the world)"},
        {name = "length", kind = .Float, f = 32, lo = 0, hi = 100000, help = "distance: rest length, px"},
        {name = "stiffness", kind = .Float, f = 0, lo = 0, hi = 1000, help = "distance: spring Hz (0 = rigid)"},
        {name = "damping", kind = .Float, f = 0, lo = 0, hi = 10},
        {name = "lower", kind = .Float, f = 1, lo = -100000, hi = 100000},
        {name = "upper", kind = .Float, f = 0, lo = -100000, hi = 100000},
        {name = "motor", kind = .Bool},
        {name = "motor_speed", kind = .Float, f = 0, lo = -100000, hi = 100000},
        {name = "motor_max", kind = .Float, f = 0, lo = 0, hi = 10000000},
    }},
    // ---- Vehicles -----------------------------------------------------------
    {id = "vehicle3d", label = "Vehicle 3D", category = "Vehicles", dims = 3, system = "vehicle3d.odin, vehicle3d_sim.odin (R3D_Engine, R3D_Gearbox, R3D_Tyre)", doc = "docs/VEHICLES.md", fields = {
        {name = "mass", kind = .Float, f = 1200, lo = 50, hi = 100000, help = "kg"},
        {name = "drive", kind = .Choice, s = "rwd", choices = {"rwd", "fwd", "awd"}},
        {name = "wheel_radius", kind = .Float, f = 0.34, lo = 0.05, hi = 3},
        {name = "idle_rpm", kind = .Float, f = 900, lo = 100, hi = 5000},
        {name = "redline_rpm", kind = .Float, f = 6800, lo = 1000, hi = 20000},
        {name = "gears", kind = .Int, i = 5, lo = 1, hi = 8},
        {name = "final_drive", kind = .Float, f = 3.9, lo = 0.5, hi = 20},
        {name = "gearbox", kind = .Choice, s = "auto", choices = {"auto", "manual"}},
        {name = "tyre_mu", kind = .Float, f = 1.1, lo = 0.1, hi = 3, help = "peak friction"},
        {name = "suspension_hz", kind = .Float, f = 1.6, lo = 0.2, hi = 10},
    }},
    {id = "vehicle2d", label = "Vehicle 2D", category = "Vehicles", dims = 2, system = "vehicle2d.odin (Vehicle2D_Params)", doc = "docs/VEHICLES.md", fields = {
        {name = "max_speed", kind = .Float, f = 230, lo = 0, hi = 5000},
        {name = "accel", kind = .Float, f = 170, lo = 0, hi = 5000},
        {name = "brake", kind = .Float, f = 320, lo = 0, hi = 5000},
        {name = "reverse", kind = .Float, f = 70, lo = 0, hi = 5000},
        {name = "grip", kind = .Float, f = 420, lo = 0, hi = 10000},
        {name = "drift_grip", kind = .Float, f = 0.45, lo = 0, hi = 1},
        {name = "max_steer", kind = .Float, f = 0.55, lo = 0, hi = 1.5, help = "radians"},
        {name = "wheelbase", kind = .Float, f = 14, lo = 1, hi = 500},
    }},
    {id = "flight", label = "Aircraft / spacecraft", category = "Vehicles", dims = 3, system = "flight3d.odin (Fly_Airframe, Fly_Assist)", doc = "docs/FLIGHT.md", fields = {
        {name = "model", kind = .Choice, s = "plane", choices = {"plane", "ship"}},
        {name = "mass", kind = .Float, f = 1100, lo = 1, hi = 1000000, help = "kg"},
        {name = "wing_area", kind = .Float, f = 16, lo = 0, hi = 1000, help = "m^2 (plane)"},
        {name = "thrust_max", kind = .Float, f = 9000, lo = 0, hi = 10000000, help = "N"},
        {name = "stall_alpha_deg", kind = .Float, f = 15, lo = 1, hi = 45},
        {name = "assist", kind = .Bool, b = true, help = "flight assist (ship)"},
        {name = "assist_speed", kind = .Float, f = 120, lo = 0, hi = 10000, help = "m/s at full stick"},
    }},
    // ---- Characters -----------------------------------------------------------
    {id = "character", label = "Character controller", category = "Characters", dims = 3, system = "kcc3d.odin (R3D_Kcc)", doc = "docs/GAME-READY.md", fields = {
        {name = "radius", kind = .Float, f = 0.35, lo = 0.05, hi = 10},
        {name = "height", kind = .Float, f = 1.8, lo = 0.2, hi = 20},
        {name = "walk_speed", kind = .Float, f = 2.2, lo = 0, hi = 100},
        {name = "run_speed", kind = .Float, f = 5.5, lo = 0, hi = 100},
        {name = "jump_height", kind = .Float, f = 1.1, lo = 0, hi = 50},
        {name = "gravity", kind = .Float, f = 22, lo = 0, hi = 200},
        {name = "max_floor_deg", kind = .Float, f = 50, lo = 0, hi = 89},
        {name = "step_height", kind = .Float, f = 0.35, lo = 0, hi = 5},
        {name = "air_control", kind = .Float, f = 0.35, lo = 0, hi = 1},
    }},
    {id = "animator", label = "Animator", category = "Characters", dims = 3, system = "anim3d.odin, skin3d.odin, ik3d.odin, face3d.odin", doc = "docs/MIXAMO.md", fields = {
        {name = "model", kind = .String, s = "", help = "a .glb under assets/"},
        {name = "clip", kind = .String, s = "Idle"},
        {name = "speed", kind = .Float, f = 1, lo = 0, hi = 10},
        {name = "blend_s", kind = .Float, f = 0.2, lo = 0, hi = 5},
        {name = "root_motion", kind = .Bool},
        {name = "foot_ik", kind = .Bool, b = true},
    }},
    {id = "cine_sequence", label = "Cinematic sequence", category = "Characters", dims = 3, system = "cine_seq.odin, cine_seq_json.odin, gl3d_cine.odin", doc = "docs/CINEMATICS.md", fields = {
        {name = "file", kind = .String, s = "scenes/intro.vseq.json"},
        {name = "autoplay", kind = .Bool, b = true},
        {name = "skippable", kind = .Bool, b = true},
        {name = "letterbox", kind = .Bool, b = true},
        {name = "cinematic_quality", kind = .Bool, b = true, help = "the cinematic quality path while it plays"},
    }},
    // ---- Camera ---------------------------------------------------------------
    {id = "camera3d", label = "Camera 3D", category = "Camera", dims = 3, system = "camera3d.odin, camera_rigs.odin, follow3d.odin", doc = "docs/GAME-READY.md", fields = {
        {name = "rig", kind = .Choice, s = "follow", choices = {"follow", "orbit", "first_person", "top_down", "chase", "free"}},
        {name = "fov_y_deg", kind = .Float, f = 60, lo = 10, hi = 150},
        {name = "near", kind = .Float, f = 0.1, lo = 0.001, hi = 100},
        {name = "far", kind = .Float, f = 2000, lo = 1, hi = 1000000},
        {name = "distance", kind = .Float, f = 6, lo = 0, hi = 1000},
        {name = "height", kind = .Float, f = 2, lo = -100, hi = 1000},
    }},
    {id = "camera2d", label = "Camera 2D", category = "Camera", dims = 2, system = "camera2d.odin", doc = "docs/GAME-READY.md", fields = {
        {name = "zoom", kind = .Float, f = 1, lo = 0.05, hi = 20},
        {name = "follow", kind = .Bool, b = true},
        {name = "deadzone", kind = .Vec3, v = {32, 24, 0}, help = "px (x, y)"},
        {name = "clamp_to_level", kind = .Bool, b = true},
        {name = "shake", kind = .Float, f = 1, lo = 0, hi = 10},
    }},
    // ---- Environment ------------------------------------------------------------
    {id = "env_clock", label = "Time of day", category = "Environment", system = "env_time.odin (Env_Clock)", doc = "docs/ENVIRONMENT.md", fields = {
        {name = "hour", kind = .Float, f = 9, lo = 0, hi = 23.99},
        {name = "scale", kind = .Float, f = 0.0166667, lo = 0, hi = 100, help = "game hours per real second (1/60: an hour a minute)"},
        {name = "paused", kind = .Bool},
        {name = "day", kind = .Int, i = 0, lo = 0, hi = 1000000},
        {name = "days_per_season", kind = .Int, i = 28, lo = 1, hi = 365},
    }},
    {id = "env_weather", label = "Weather", category = "Environment", system = "env_weather.odin (Env_Weather)", doc = "docs/ENVIRONMENT.md", fields = {
        {name = "start", kind = .Choice, s = "clear", choices = {"clear", "cloudy", "rain", "storm", "snow", "fog"}},
        {name = "auto", kind = .Bool, b = true, help = "the weather machine changes it over time"},
        {name = "fade_h", kind = .Float, f = 1, lo = 0, hi = 48, help = "hours a change takes"},
        {name = "wind_dir_deg", kind = .Float, f = 45, lo = 0, hi = 360},
    }},
    {id = "sky", label = "Sky and look", category = "Environment", dims = 3, system = "look3d.odin (R3D_Look), gl3d_atmo.odin, gl3d_clouds.odin, render_settings.odin", doc = "docs/RENDERING-LOOK.md", fields = {
        {name = "look", kind = .Choice, s = "game", choices = {"game", "neutral_day", "clear_day", "neon_night", "templar_dusk", "templar_night", "templar_rain"}, help = "game: the look the game picks"},
        {name = "sun", kind = .Choice, s = "look", choices = {"look", "custom", "clock"}, help = "look: the look's sun; custom: the angles below; clock: the Time of day hour"},
        {name = "sun_elevation_deg", kind = .Float, f = 42, lo = -90, hi = 90},
        {name = "sun_azimuth_deg", kind = .Float, f = 135, lo = 0, hi = 360},
        {name = "fog", kind = .Float, f = 1, lo = 0, hi = 20, help = "x the look's fog density"},
        {name = "atmosphere", kind = .Bool, b = true, help = "the physical sky (gl3d_atmo) where the look uses it"},
        {name = "clouds", kind = .Bool, b = true, help = "volumetric clouds where the look and tier have them"},
    }},
    {id = "light", label = "Light", category = "Environment", dims = 3, system = "gl3d_lights.odin, csm3d.odin", doc = "docs/RENDERING-LOOK.md", fields = {
        {name = "type", kind = .Choice, s = "point", choices = {"sun", "point", "spot"}},
        {name = "color", kind = .Vec3, v = {1, 0.9, 0.75}},
        {name = "intensity", kind = .Float, f = 4, lo = 0, hi = 100000},
        {name = "range", kind = .Float, f = 8, lo = 0, hi = 10000},
        {name = "cone_deg", kind = .Float, f = 45, lo = 1, hi = 179},
        {name = "shadows", kind = .Bool, b = true},
    }},
    {id = "procgen", label = "Procedural level", category = "Environment", system = "pcg_level.odin, pcg_wfc.odin, pcg_biome.odin, noise_fnl.odin", doc = "docs/PROCGEN.md", fields = {
        {name = "method", kind = .Choice, s = "rooms", choices = {"rooms", "wfc", "biome", "noise"}},
        {name = "seed", kind = .Int, i = 1, lo = 0, hi = 2147483647},
        {name = "size", kind = .Vec3, v = {64, 1, 64}, help = "cells"},
        {name = "density", kind = .Float, f = 0.5, lo = 0, hi = 1},
        {name = "biome", kind = .String, s = "temperate"},
    }},
    // ---- Rendering ----------------------------------------------------------------
    {id = "render", label = "Render settings", category = "Rendering", dims = 3, system = "render_settings.odin (Render_Settings, Scene_Gfx), quality_auto.odin, r3d_probegrid.odin, gl3d_refprobe.odin, gl3d_post.odin", doc = "docs/AUTO-QUALITY.md", fields = {
        {name = "quality", kind = .Choice, s = "auto", choices = {"auto", "performance", "low", "medium", "high", "very_high", "ultra"}, help = "auto: the governor (quality_auto) picks the tier; shots hold the start tier"},
        {name = "quality_start", kind = .Choice, s = "high", choices = {"performance", "low", "medium", "high", "very_high", "ultra"}, help = "the tier auto starts at (and shots use)"},
        {name = "quality_min", kind = .Choice, s = "performance", choices = {"performance", "low", "medium", "high", "very_high", "ultra"}},
        {name = "quality_max", kind = .Choice, s = "ultra", choices = {"performance", "low", "medium", "high", "very_high", "ultra"}},
        {name = "target_fps", kind = .Int, i = 0, lo = 0, hi = 500, help = "0 = the display refresh"},
        {name = "gi", kind = .Bool, b = true, help = "probe GI (r3d_probegrid) over the static level"},
        {name = "reflections", kind = .Bool, b = true, help = "a live reflection probe (gl3d_refprobe) where the tier has one"},
        {name = "shadows", kind = .Choice, s = "on", choices = {"on", "off"}, help = "the sun's cascaded shadows (resolution by tier)"},
        {name = "exposure", kind = .Float, f = 1, lo = 0.05, hi = 16, help = "x the look's exposure"},
        {name = "auto_exposure", kind = .Choice, s = "look", choices = {"look", "on", "off"}},
        {name = "bloom", kind = .Float, f = 1, lo = 0, hi = 10, help = "x the look's bloom"},
        {name = "tonemap", kind = .Choice, s = "look", choices = {"look", "exp", "aces", "agx", "agx_punchy"}},
        {name = "ao", kind = .Float, f = 1, lo = 0, hi = 4, help = "x the look's SSAO strength (0 = off)"},
        {name = "saturation", kind = .Float, f = 1, lo = 0, hi = 3, help = "x the look's saturation"},
        {name = "vignette", kind = .Float, f = 1, lo = 0, hi = 4, help = "x the look's vignette"},
        {name = "cinematic", kind = .Bool, b = true, help = "the Ultra tier renders the epic path (screen-space GI)"},
        {name = "instancing", kind = .Bool, b = true, help = "instanced batches (gl3d_inst) where the game has them"},
        {name = "gpu_cull", kind = .Bool, b = true, help = "GPU frustum / Hi-Z culling of static instanced batches (gl3d_cull)"},
        {name = "stats", kind = .Bool, help = "a render line on stdout each second (tier, probes, faces, frame ms)"},
    }},
    // ---- Scale ------------------------------------------------------------------------
    {id = "instancer", label = "Instanced batch", category = "Scale", dims = 3, system = "inst_set.odin, gl3d_inst.odin, inst_anim.odin", doc = "docs/SCALE.md", fields = {
        {name = "mesh", kind = .String, s = "", help = "model asset (empty: the game supplies it)"},
        {name = "count", kind = .Int, i = 256, lo = 0, hi = 1000000},
        {name = "spread", kind = .Float, f = 40, lo = 0, hi = 100000, help = "m"},
        {name = "cull_radius", kind = .Float, f = 1, lo = 0, hi = 1000, help = "bounding sphere per instance"},
        {name = "tint", kind = .Vec3, v = {1, 1, 1}},
        {name = "animated", kind = .Bool, help = "baked pose palettes (inst_anim)"},
        {name = "shadows", kind = .Bool, b = true},
    }},
    {id = "crowd", label = "Crowd", category = "Scale", system = "crowd.odin (Crowd), spatial_grid.odin", doc = "docs/SCALE.md", fields = {
        {name = "agents", kind = .Int, i = 200, lo = 0, hi = 1000000},
        {name = "time_horizon", kind = .Float, f = 2, lo = 0.1, hi = 20},
        {name = "neighbor_dist", kind = .Float, f = 6, lo = 0.1, hi = 1000},
        {name = "avoid_weight", kind = .Float, f = 1, lo = 0, hi = 10},
        {name = "max_neighbors", kind = .Int, i = 16, lo = 0, hi = 64},
        {name = "use_grid", kind = .Bool, b = true},
    }},
    {id = "formation", label = "Formation", category = "Scale", system = "formation.odin", doc = "docs/SCALE.md", fields = {
        {name = "shape", kind = .Choice, s = "ranks", choices = {"line", "column", "wedge", "box", "ranks"}},
        {name = "spacing", kind = .Float, f = 1.5, lo = 0.1, hi = 100},
        {name = "units", kind = .Int, i = 24, lo = 1, hi = 100000},
    }},
    // ---- Online -----------------------------------------------------------------------
    {id = "net_session", label = "Net session", category = "Online", system = "net_session.odin, netcode.odin, lockstep.odin, rollback.odin, net_secure.odin", doc = "docs/ONLINE.md", fields = {
        {name = "mode", kind = .Choice, s = "client_server", choices = {"offline", "client_server", "listen_server", "lockstep", "rollback"}},
        {name = "host", kind = .String, s = "127.0.0.1"},
        {name = "port", kind = .Int, i = 47810, lo = 1024, hi = 65535},
        {name = "tick_hz", kind = .Int, i = 60, lo = 5, hi = 240},
        {name = "snapshot_hz", kind = .Int, i = 20, lo = 1, hi = 120},
        {name = "interp_ms", kind = .Float, f = 100, lo = 0, hi = 1000},
        {name = "prediction", kind = .Bool, b = true},
        {name = "sealed", kind = .Bool, b = true, help = "sealed UDP (net_secure)"},
        {name = "max_players", kind = .Int, i = 8, lo = 1, hi = 256},
    }},
    {id = "lobby", label = "Lobby", category = "Online", system = "net_lobby.odin, platform_online.odin", doc = "docs/ONLINE.md", fields = {
        {name = "name", kind = .String, s = "Lobby"},
        {name = "max_members", kind = .Int, i = 4, lo = 1, hi = 64},
        {name = "bots", kind = .Int, i = 2, lo = 0, hi = 64, help = "bot clients that fill empty seats"},
        {name = "ready_check", kind = .Bool, b = true},
    }},
    // ---- Open world ---------------------------------------------------------------------
    {id = "world_stream", label = "World stream", category = "Open world", dims = 3, system = "world_stream.odin, streamer.odin, floating_origin.odin, world_gi.odin", doc = "docs/OPEN-WORLD.md", fields = {
        {name = "seed", kind = .Int, i = 1, lo = 0, hi = 2147483647},
        {name = "cell_size", kind = .Float, f = 64, lo = 8, hi = 4096, help = "m"},
        {name = "load_radius", kind = .Float, f = 384, lo = 0, hi = 100000},
        {name = "unload_radius", kind = .Float, f = 448, lo = 0, hi = 100000},
        {name = "workers", kind = .Int, i = 2, lo = 1, hi = 16},
        {name = "floating_origin", kind = .Bool, b = true},
        {name = "world_gi", kind = .Bool, b = true, help = "a probe grid that follows the camera (world_gi)"},
    }},
    {id = "world_cell", label = "World cell", category = "Open world", dims = 3, system = "world_stream.odin (World_Cell), world_edits.odin", doc = "docs/OPEN-WORLD.md", fields = {
        {name = "cell", kind = .Vec3, v = {0, 0, 0}, help = "cell coordinates (x, z)"},
        {name = "biome", kind = .String, s = "meadow"},
        {name = "pinned", kind = .Bool, help = "never streamed out"},
        {name = "poi", kind = .String, s = "", help = "a point of interest in the cell (empty = none)"},
    }},
    {id = "water", label = "Water", category = "Open world", dims = 3, system = "water3d.odin, gl3d_water.odin", doc = "docs/OPEN-WORLD.md", fields = {
        {name = "level", kind = .Float, f = 0, lo = -10000, hi = 10000, help = "m"},
        {name = "size", kind = .Vec3, v = {2048, 0, 2048}, help = "m (x, z; 0 = endless)"},
        {name = "wave_height", kind = .Float, f = 0.4, lo = 0, hi = 20},
        {name = "wave_speed", kind = .Float, f = 1, lo = 0, hi = 20},
        {name = "color", kind = .Vec3, v = {0.05, 0.2, 0.25}},
        {name = "swim", kind = .Bool, b = true, help = "characters swim in it"},
    }},
    // ---- Frontier (Phase 9) ---------------------------------------------------------------
    {id = "voxel_world", label = "Voxel world", category = "Frontier", dims = 3, system = "voxel.odin (Vox_Desc), gl3d_voxel.odin", doc = "docs/VOXELS.md", fields = {
        {name = "voxel_size", kind = .Float, f = 1, lo = 0.05, hi = 16, help = "m per voxel"},
        {name = "height_chunks", kind = .Int, i = 4, lo = 1, hi = 64},
        {name = "extent", kind = .Int, i = 0, lo = 0, hi = 100000, help = "columns per side (0 = unbounded)"},
        {name = "load_radius", kind = .Float, f = 96, lo = 8, hi = 4096},
        {name = "unload_radius", kind = .Float, f = 128, lo = 8, hi = 4096},
        {name = "workers", kind = .Int, i = 1, lo = 1, hi = 16},
        {name = "remesh_per_frame", kind = .Int, i = 0, lo = 0, hi = 4096, help = "0 = all dirty chunks"},
        {name = "ao", kind = .Bool, b = true},
        {name = "save", kind = .String, s = "world.vox", help = "edited chunks, under the save folder"},
    }},
    {id = "destructible", label = "Destructible", category = "Frontier", dims = 3, system = "fracture3d.odin (Frac_Desc)", doc = "docs/DESTRUCTION.md", fields = {
        {name = "pattern", kind = .Choice, s = "voronoi", choices = {"voronoi", "cuts"}},
        {name = "cells", kind = .Int, i = 12, lo = 1, hi = 256, help = "pieces (voronoi) or cuts"},
        {name = "seed", kind = .Int, i = 1, lo = 0, hi = 2147483647},
        {name = "half", kind = .Vec3, v = {2, 1.5, 0.25}, help = "box half extents, m"},
        {name = "max_debris", kind = .Int, i = 48, lo = 0, hi = 4096},
        {name = "lifetime", kind = .Float, f = 12, lo = 0, hi = 3600, help = "s (0 = until evicted)"},
        {name = "health_per_m3", kind = .Float, f = 400, lo = 1, hi = 1000000},
        {name = "density", kind = .Float, f = 600, lo = 1, hi = 100000, help = "kg / m^3"},
        {name = "min_split_volume", kind = .Float, f = 0.08, lo = 0, hi = 100},
        {name = "min_thickness", kind = .Float, f = 0.05, lo = 0, hi = 10},
    }},
    {id = "mod_runtime", label = "Mods", category = "Frontier", system = "mod.odin (Mod_Runtime), script.odin (Script_Limits)", doc = "docs/MODDING.md", fields = {
        {name = "dir", kind = .String, s = "mods"},
        {name = "data", kind = .String, s = "data/game.json", help = "the game data mod patches merge over (mod_data)"},
        {name = "reload", kind = .Bool, b = true, help = "reload a mod when its files change"},
        {name = "instructions", kind = .Int, i = 20000, lo = 100, hi = 100000000, help = "per tick"},
        {name = "memory", kind = .Int, i = 65536, lo = 1024, hi = 268435456, help = "bytes"},
        {name = "max_errors", kind = .Int, i = 8, lo = 1, hi = 1000},
    }},
    {id = "script", label = "Script", category = "Frontier", system = "script.odin", doc = "docs/MODDING.md", fields = {
        {name = "file", kind = .String, s = "scripts/rules.vsc"},
        {name = "events", kind = .String, s = "start", help = "events it handles, comma separated"},
    }},
    // ---- Audio -----------------------------------------------------------------------------
    {id = "audio_emitter", label = "Sound emitter", category = "Audio", system = "audio_3d.odin, audio_mix.odin, adaptive_music.odin", doc = "docs/AUDIO-3D.md", fields = {
        {name = "sound", kind = .String, s = ""},
        {name = "bus", kind = .Choice, s = "sfx", choices = {"sfx", "music", "ambience", "ui"}},
        {name = "volume", kind = .Float, f = 1, lo = 0, hi = 4},
        {name = "radius", kind = .Float, f = 20, lo = 0, hi = 10000},
        {name = "loop", kind = .Bool},
        {name = "spatial", kind = .Bool, b = true},
    }},
    // ---- 2D --------------------------------------------------------------------------------
    {id = "sprite", label = "Sprite", category = "2D", dims = 2, system = "sprite.odin, sprite_batch.odin, pixel_sprite.odin", doc = "docs/GAME-READY.md", fields = {
        {name = "image", kind = .String, s = ""},
        {name = "frame", kind = .Int, i = 0, lo = 0, hi = 100000},
        {name = "scale", kind = .Float, f = 1, lo = 0.01, hi = 100},
        {name = "flip", kind = .Bool},
        {name = "z", kind = .Int, i = 0, lo = -1000, hi = 1000},
    }},
    {id = "tilemap", label = "Tilemap", category = "2D", dims = 2, system = "tilemap.odin, tilemap_iso.odin, grid_hex.odin", doc = "docs/HEX-ISO.md", fields = {
        {name = "file", kind = .String, s = ""},
        {name = "grid", kind = .Choice, s = "square", choices = {"square", "iso", "hex"}},
        {name = "tile_size", kind = .Int, i = 16, lo = 1, hi = 1024, help = "px"},
        {name = "collision", kind = .Bool, b = true},
    }},
    // ---- Level --------------------------------------------------------------------------
    {id = "blockout", label = "Blockout piece", category = "Level", dims = 3, system = "editor_level.odin", doc = "docs/LEVEL-TOOLS.md", fields = {
        {name = "shape", kind = .Choice, s = "box", choices = {"box", "ramp", "stairs", "wall", "floor"}, help = "a unit shape: the node's scale is its size in metres; ramps and stairs climb towards -Z"},
        {name = "steps", kind = .Int, i = 8, lo = 2, hi = 64, help = "stairs: how many"},
    }},
    {id = "terrain", label = "Sculpted terrain", category = "Level", dims = 3, system = "editor_terrain.odin, terrain3d.odin (R3D_Heightfield)", doc = "docs/LEVEL-TOOLS.md", fields = {
        {name = "quads", kind = .Int, i = 64, lo = 8, hi = 256, help = "squares a side; the heights are kept when it grows"},
        {name = "spacing", kind = .Float, f = 1, lo = 0.25, hi = 16, help = "metres between two heights"},
    }},
}

// ---------------------------------------------------------------------------
// Project kinds
// ---------------------------------------------------------------------------

Ed_Kind :: struct {
    kind:    string,   // --kind
    sample:  string,   // examples/<sample> the starter is copied from ("" = templates/)
    dims:    u8,       // 2 or 3
    genre:   string,   // what it is, for the New Project list
    look:    string,   // 3D: the look its sky starts from
    online:  bool,
    player:  []string, // components on the Player node
    enemy:   []string, // components on an Opponent node (empty = none)
    systems: []string, // one node each under Systems
}

// Makefile KINDS order: 3d 2d tutorial2d $(STARTERS2D) $(STARTERS3D).
ED_KINDS := [?]Ed_Kind{
    {kind = "3d", dims = 3, genre = "3D third-person template", look = "neutral_day", player = {"character", "animator", "health"}},
    {kind = "2d", dims = 2, genre = "2D platformer template", player = {"body2d", "sprite", "health"}, systems = {"tilemap"}},
    {kind = "tutorial2d", dims = 2, genre = "2D platformer, tutorial done", player = {"body2d", "sprite", "health"}, systems = {"tilemap", "audio_emitter"}},
    {kind = "topdown", sample = "topdown_rpg", dims = 2, genre = "Top-down action RPG", player = {"body2d", "sprite", "health", "abilities", "inventory"}, enemy = {"ai_brain", "body2d", "health"}, systems = {"tilemap", "dialogue"}},
    {kind = "twinstick", sample = "twinstick", dims = 2, genre = "Twin-stick shooter", player = {"body2d", "sprite", "health"}, enemy = {"ai_brain", "body2d", "health"}, systems = {"procgen"}},
    {kind = "tactics", sample = "tactics", dims = 2, genre = "Turn-based tactics", player = {"health", "abilities"}, enemy = {"ai_brain", "health"}, systems = {"tilemap"}},
    {kind = "novel", sample = "visual_novel", dims = 2, genre = "Visual novel", systems = {"dialogue", "audio_emitter"}},
    {kind = "cards", sample = "card_battle", dims = 2, genre = "Card battler", player = {"health"}, enemy = {"ai_brain", "health"}},
    {kind = "racer", sample = "topdown_racer", dims = 2, genre = "Top-down racing", player = {"vehicle2d", "sprite"}, enemy = {"ai_brain", "vehicle2d"}, systems = {"tilemap"}},
    {kind = "metroidvania", sample = "metroidvania", dims = 2, genre = "Metroidvania", player = {"body2d", "sprite", "health", "abilities"}, enemy = {"ai_brain", "body2d", "health"}, systems = {"tilemap"}},
    {kind = "puzzle", sample = "puzzle", dims = 2, genre = "Match-3 puzzle", systems = {"audio_emitter"}},
    {kind = "roguelike", sample = "roguelike", dims = 2, genre = "Roguelike", player = {"health", "inventory"}, enemy = {"ai_brain", "perception", "health"}, systems = {"procgen"}},
    {kind = "fighter", sample = "fighter", dims = 2, genre = "Fighting game (rollback)", player = {"body2d", "health", "abilities"}, enemy = {"ai_brain", "body2d", "health"}, systems = {"net_session"}},
    {kind = "shmup", sample = "shmup", dims = 2, genre = "Vertical shooter / bullet hell", player = {"body2d", "sprite", "health"}, enemy = {"ai_brain", "health"}},
    {kind = "rhythm", sample = "rhythm", dims = 2, genre = "Four-lane rhythm game", systems = {"audio_emitter"}},
    {kind = "physpuzzle", sample = "physpuzzle", dims = 2, genre = "Physics puzzle", player = {"body2d", "joint2d"}},
    {kind = "fourx", sample = "fourx", dims = 2, genre = "4X on a hex map", enemy = {"ai_brain"}, systems = {"procgen", "tilemap"}},
    {kind = "farm", sample = "farm", dims = 2, genre = "Farming / life sim", player = {"sprite", "inventory"}, systems = {"env_clock", "env_weather", "crafting", "tilemap"}},
    {kind = "towerdef", sample = "towerdef", dims = 2, genre = "Tower defense", enemy = {"nav_agent", "health"}, systems = {"crowd", "tilemap"}},
    {kind = "colony", sample = "colony", dims = 2, genre = "Colony sim", player = {"inventory"}, enemy = {"ai_brain", "nav_agent"}, systems = {"env_clock", "env_weather", "crafting", "procgen"}},
    {kind = "moba", sample = "moba", dims = 2, genre = "MOBA (online)", online = true, player = {"health", "abilities", "nav_agent"}, enemy = {"ai_brain", "nav_agent", "health"}, systems = {"net_session", "lobby"}},
    {kind = "autobattler", sample = "autobattler", dims = 2, genre = "Auto battler (online)", online = true, enemy = {"ai_brain", "health"}, systems = {"net_session", "lobby"}},
    {kind = "coop", sample = "coop", dims = 2, genre = "Co-op wave survival (online)", online = true, player = {"body2d", "health"}, enemy = {"ai_brain", "health"}, systems = {"net_session", "lobby"}},
    {kind = "tactics3d", sample = "tactics3d", dims = 3, genre = "Squad tactics with cover", look = "templar_dusk", player = {"health", "abilities", "animator"}, enemy = {"ai_brain", "perception", "health"}, systems = {"cine_sequence"}},
    {kind = "crpg", sample = "crpg3d", dims = 3, genre = "Party RPG", look = "templar_dusk", player = {"character", "health", "abilities", "inventory"}, enemy = {"ai_brain", "perception", "health"}, systems = {"dialogue"}},
    {kind = "campaign", sample = "campaign3d", dims = 3, genre = "Mercenary campaign", look = "templar_dusk", player = {"inventory"}, enemy = {"ai_brain"}, systems = {"procgen"}},
    {kind = "fps", sample = "fps_arena", dims = 3, genre = "Arena shooter", look = "neon_night", player = {"character", "health"}, enemy = {"ai_brain", "perception", "nav_agent", "health"}, systems = {"audio_emitter"}},
    {kind = "racer3d", sample = "kart_racer", dims = 3, genre = "3D lap racing", look = "clear_day", player = {"vehicle3d"}, enemy = {"ai_brain", "vehicle3d"}},
    {kind = "rts", sample = "rts_skirmish", dims = 3, genre = "Real-time strategy skirmish", look = "clear_day", enemy = {"ai_brain", "nav_agent"}, systems = {"crowd", "formation", "instancer"}},
    {kind = "sports", sample = "futsal", dims = 3, genre = "Five-a-side football", look = "clear_day", player = {"character"}, enemy = {"ai_brain", "character"}, systems = {"body3d"}},
    {kind = "physics", sample = "physics3d", dims = 3, genre = "Rigid-body target game", look = "neutral_day", systems = {"body3d", "joint3d"}},
    {kind = "stealth", sample = "stealth_yard", dims = 3, genre = "Third-person stealth", look = "templar_night", player = {"character", "animator", "health"}, enemy = {"ai_brain", "perception", "nav_agent"}, systems = {"cine_sequence"}},
    {kind = "flight", sample = "flight", dims = 3, genre = "Flight and space course", look = "clear_day", player = {"flight"}},
    {kind = "horde", sample = "horde", dims = 3, genre = "Horde survival", look = "templar_dusk", player = {"character", "health", "abilities"}, enemy = {"ai_brain", "nav_agent", "health"}, systems = {"crowd", "instancer"}},
    {kind = "city", sample = "city", dims = 3, genre = "City builder", look = "clear_day", systems = {"instancer", "crowd"}},
    {kind = "fpsonline", sample = "fps_arena", dims = 3, genre = "Arena shooter, client-server online", look = "neon_night", online = true, player = {"character", "health"}, enemy = {"ai_brain", "perception", "nav_agent", "health"}, systems = {"net_session", "lobby"}},
    {kind = "rtsonline", sample = "rts_skirmish", dims = 3, genre = "RTS skirmish in lockstep online", look = "clear_day", online = true, enemy = {"ai_brain", "nav_agent"}, systems = {"net_session", "crowd", "formation"}},
    {kind = "openworld", sample = "wilds", dims = 3, genre = "Open-world action on a streamed island", look = "clear_day", player = {"character", "health", "animator"}, enemy = {"ai_brain", "perception", "health"}, systems = {"world_stream", "world_cell", "water", "procgen"}},
    {kind = "survival", sample = "castaway", dims = 3, genre = "Survival crafting", look = "clear_day", player = {"character", "health", "inventory"}, systems = {"world_stream", "water", "crafting"}},
    {kind = "space", sample = "starlane", dims = 3, genre = "Space trading", look = "neon_night", player = {"flight", "inventory"}, enemy = {"ai_brain", "flight"}},
    {kind = "extraction", sample = "ashfall", dims = 3, genre = "Loot and extract", look = "clear_day", player = {"character", "health", "inventory"}, enemy = {"ai_brain", "perception", "health"}, systems = {"world_stream", "water"}},
    {kind = "voxel", sample = "beacon_isle", dims = 3, genre = "Block sandbox", look = "clear_day", player = {"character", "health", "inventory"}, systems = {"voxel_world"}},
    {kind = "arena", sample = "wreckyard", dims = 3, genre = "Destructible vehicle arena", look = "clear_day", player = {"vehicle3d", "health"}, enemy = {"ai_brain", "vehicle3d", "health"}, systems = {"destructible"}},
    {kind = "modkit", sample = "modkit", dims = 3, genre = "Moddable wave game", look = "clear_day", player = {"character", "health"}, enemy = {"ai_brain", "health"}, systems = {"mod_runtime", "script"}},
}

ed_component_find :: proc(id: string) -> ^Ed_Component {
    for &c in ED_COMPONENTS {
        if c.id == id { return &c }
    }
    return nil
}

ed_component_field :: proc(c: ^Ed_Component, name: string) -> ^Ed_Field {
    for &f in c.fields {
        if f.name == name { return &f }
    }
    return nil
}

ed_kind_find :: proc(kind: string) -> ^Ed_Kind {
    for &k in ED_KINDS {
        if k.kind == kind { return &k }
    }
    return nil
}

// "@<id>"
ed_component_mark :: proc(id: string, allocator := context.temp_allocator) -> string {
    return strings.concatenate({ED_COMPONENT_MARK, id}, allocator)
}

// "<id>.<field>"
ed_component_key :: proc(id, field: string, allocator := context.temp_allocator) -> string {
    return strings.concatenate({id, ".", field}, allocator)
}

ed_field_default :: proc(f: ^Ed_Field) -> Ed_Value {
    switch f.kind {
    case .Bool: return f.b
    case .Int: return f.i
    case .Float: return f.f
    case .String, .Choice: return f.s
    case .Vec3: return f.v
    }
    return nil
}

// The components on a node (schema order).
ed_node_components :: proc(n: ^Ed_Node, allocator := context.temp_allocator) -> []string {
    out := make([dynamic]string, allocator)
    for &c in ED_COMPONENTS {
        if b, ok := n.props[ed_component_mark(c.id)].(bool); ok && b { append(&out, c.id) }
    }
    return out[:]
}

// Checks a value for a field: the right type, in range, one of the choices.
// Ints arrive as i64 (or an integral f64 from JSON numbers).
ed_field_check :: proc(f: ^Ed_Field, v: Ed_Value) -> (out: Ed_Value, problem: string) {
    in_range :: proc(f: ^Ed_Field, x: f64) -> bool { return f.lo == f.hi || (x >= f.lo && x <= f.hi) }
    switch f.kind {
    case .Bool:
        if b, ok := v.(bool); ok { return b, "" }
    case .Int:
        x: i64
        switch n in v {
        case i64: x = n
        case f64:
            if n != math.trunc(n) || abs(n) > 9e15 { return nil, fmt.tprintf("%s must be a whole number", f.name) }
            x = i64(n)
        case bool, string, [3]f32: return nil, fmt.tprintf("%s must be a whole number", f.name)
        case: return nil, fmt.tprintf("%s needs a value", f.name)
        }
        if !in_range(f, f64(x)) { return nil, fmt.tprintf("%s must be in %v..%v", f.name, f.lo, f.hi) }
        return x, ""
    case .Float:
        x: f64
        switch n in v {
        case f64: x = n
        case i64: x = f64(n)
        case bool, string, [3]f32: return nil, fmt.tprintf("%s must be a number", f.name)
        case: return nil, fmt.tprintf("%s needs a value", f.name)
        }
        if math.is_nan(x) || math.is_inf(x) { return nil, fmt.tprintf("%s must be finite", f.name) }
        if !in_range(f, x) { return nil, fmt.tprintf("%s must be in %v..%v", f.name, f.lo, f.hi) }
        return x, ""
    case .String:
        if s, ok := v.(string); ok { return s, "" }
    case .Choice:
        if s, ok := v.(string); ok {
            for c in f.choices {
                if c == s { return s, "" }
            }
            return nil, fmt.tprintf("%s must be one of %s", f.name, strings.join(f.choices, ", ", context.temp_allocator))
        }
    case .Vec3:
        if x, ok := v.([3]f32); ok {
            for c in x {
                if math.is_nan(c) || math.is_inf(c) { return nil, fmt.tprintf("%s must be finite", f.name) }
            }
            return x, ""
        }
    }
    return nil, fmt.tprintf("%s must be a %s", f.name, ED_FIELD_KIND_NAMES[f.kind])
}

ED_FIELD_KIND_NAMES := [Ed_Field_Kind]string{.Bool = "bool", .Int = "int", .Float = "float", .String = "string", .Vec3 = "vec3", .Choice = "choice"}

// A JSON value as an Ed_Value (numbers stay f64 / i64 as parsed).
ed_value_from_json :: proc(j: json.Value) -> Ed_Value {
    #partial switch v in j {
    case json.Boolean: return bool(v)
    case json.Integer: return i64(v)
    case json.Float: return f64(v)
    case json.String: return string(v)
    case json.Array:
        if len(v) != 3 { return nil }
        out: [3]f32
        for e, i in v {
            #partial switch n in e {
            case json.Integer: out[i] = f32(n)
            case json.Float: out[i] = f32(n)
            case: return nil
            }
        }
        return out
    }
    return nil
}

// Adds a component with its defaults (marker first, then the fields in
// schema order) through the command layer. The caller wraps it in a group to
// make it one undo step. Refuses a missing node or a component already there.
ed_component_add :: proc(e: ^Ed_Editor, id: Ed_Id, comp: string) -> (problem: string) {
    c := ed_component_find(comp)
    if c == nil { return fmt.tprintf("unknown component %q", comp) }
    n := ed_node(e, id)
    if n == nil { return "node does not exist" }
    if ed_node_has_component(n, comp) { return fmt.tprintf("%s already has %s", n.name, c.label) }
    if !ed_set_prop(e, id, ed_component_mark(comp), true) { return e.error }
    for &f in c.fields {
        if !ed_set_prop(e, id, ed_component_key(comp, f.name), ed_field_default(&f)) { return e.error }
    }
    return ""
}

ed_node_has_component :: proc(n: ^Ed_Node, comp: string) -> bool {
    b, ok := n.props[ed_component_mark(comp)].(bool)
    return ok && b
}

// Removes a component: its marker and every "<id>.*" property.
ed_component_remove :: proc(e: ^Ed_Editor, id: Ed_Id, comp: string) -> (problem: string) {
    c := ed_component_find(comp)
    if c == nil { return fmt.tprintf("unknown component %q", comp) }
    n := ed_node(e, id)
    if n == nil { return "node does not exist" }
    if !ed_node_has_component(n, comp) { return fmt.tprintf("%s has no %s", n.name, c.label) }
    prefix := strings.concatenate({comp, "."}, context.temp_allocator)
    keys := make([dynamic]string, context.temp_allocator)
    for k in n.props {
        if strings.has_prefix(k, prefix) { append(&keys, strings.clone(k, context.temp_allocator)) }
    }
    // schema order first, then any extra keys, so undo restores them in a stable order
    for k in keys {
        if !ed_set_prop(e, id, k, nil) { return e.error }
    }
    if !ed_set_prop(e, id, ed_component_mark(comp), nil) { return e.error }
    return ""
}

// Sets one field, checked against its schema. merge_key as for set_prop.
ed_component_set :: proc(e: ^Ed_Editor, id: Ed_Id, comp, field: string, value: Ed_Value, merge_key: u64 = 0, label := "") -> (problem: string) {
    c := ed_component_find(comp)
    if c == nil { return fmt.tprintf("unknown component %q", comp) }
    f := ed_component_field(c, field)
    if f == nil { return fmt.tprintf("%s has no field %q", c.label, field) }
    n := ed_node(e, id)
    if n == nil { return "node does not exist" }
    if !ed_node_has_component(n, comp) { return fmt.tprintf("%s has no %s", n.name, c.label) }
    v, p := ed_field_check(f, value)
    if len(p) > 0 { return p }
    if _, ok := ed_apply(e, {kind = .Set_Prop, target = id, key = ed_component_key(comp, field), value = v, merge_key = merge_key}, label); !ok { return e.error }
    return ""
}

// ---------------------------------------------------------------------------
// Kind scenes
// ---------------------------------------------------------------------------

// Builds the editor scene of a kind into an empty document (the history is
// cleared afterwards, so the scene is the baseline). Layout:
//   Game (game_flow; props kind, sample, genre)
//   3D: Environment (env_clock, env_weather, sky), Render (render), Sun (light), Camera (camera3d)
//   2D: Camera (camera2d)
//   Player (the kind's player components), Opponent (its enemy components)
//   Systems (a folder) with one node per system component, named by its label
ed_kind_scene :: proc(e: ^Ed_Editor, kind: string) -> (problem: string) {
    k := ed_kind_find(kind)
    if k == nil { return fmt.tprintf("unknown kind %q", kind) }
    place :: proc(e: ^Ed_Editor, parent: Ed_Id, name: string, pos, rot: [3]f32, comps: []string) -> (Ed_Id, string) {
        tf := ED_TRANSFORM_IDENTITY
        tf.pos, tf.rot_deg = pos, rot
        id, ok := ed_create_node(e, parent, name, tf)
        if !ok { return 0, e.error }
        for c in comps {
            if p := ed_component_add(e, id, c); len(p) > 0 { return 0, p }
        }
        return id, ""
    }
    set :: proc(e: ^Ed_Editor, id: Ed_Id, comp, field: string, v: Ed_Value) -> string {
        return ed_component_set(e, id, comp, field, v)
    }
    game, p := place(e, 0, "Game", {-12, 0, -12}, {}, {"game_flow"})
    if len(p) > 0 { return p }
    if p = set(e, game, "game_flow", "title", k.genre); len(p) > 0 { return p }
    ed_set_prop(e, game, "kind", k.kind)
    ed_set_prop(e, game, "sample", k.sample)
    ed_set_prop(e, game, "dims", i64(k.dims))
    ed_set_prop(e, game, "oracle_ignore", true)
    if k.dims == 3 {
        env: Ed_Id
        if env, p = place(e, 0, "Environment", {-8, 0, -12}, {}, {"env_clock", "env_weather", "sky"}); len(p) > 0 { return p }
        ed_set_prop(e, env, "oracle_ignore", true)
        // the sky keeps look = game: the starter picks its own look (render_settings.odin)
        if k.look == "neon_night" || k.look == "templar_night" { set(e, env, "env_clock", "hour", f64(22)) }
        if k.look == "templar_dusk" { set(e, env, "env_clock", "hour", f64(18.5)) }
        rs: Ed_Id
        if rs, p = place(e, 0, "Render", {-4, 0, -12}, {}, {"render"}); len(p) > 0 { return p }
        ed_set_prop(e, rs, "oracle_ignore", true)
        sun: Ed_Id
        if sun, p = place(e, 0, "Sun", {0, 8, -12}, {-42, 135, 0}, {"light"}); len(p) > 0 { return p }
        set(e, sun, "light", "type", "sun")
        set(e, sun, "light", "intensity", f64(3))
        set(e, sun, "light", "color", [3]f32{1, 0.95, 0.85})
        cam: Ed_Id
        if cam, p = place(e, 0, "Camera", {0, 6, -10}, {-20, 0, 0}, {"camera3d"}); len(p) > 0 { return p }
        _ = cam
    } else {
        if _, p = place(e, 0, "Camera", {0, 4, -12}, {}, {"camera2d"}); len(p) > 0 { return p }
    }
    if len(k.player) > 0 {
        if _, p = place(e, 0, "Player", {}, {}, k.player); len(p) > 0 { return p }
    }
    if len(k.enemy) > 0 {
        opp: Ed_Id
        if opp, p = place(e, 0, "Opponent", {6, 0, -4}, {}, k.enemy); len(p) > 0 { return p }
        if ed_node_has_component(ed_node(e, opp), "health") { set(e, opp, "health", "team", "enemy") }
    }
    if len(k.systems) > 0 {
        sys: Ed_Id
        if sys, p = place(e, 0, "Systems", {-6, 0, 5}, {}, {}); len(p) > 0 { return p }
        ed_set_prop(e, sys, "oracle_ignore", true)
        for c, i in k.systems {
            comp := ed_component_find(c)
            if comp == nil { return fmt.tprintf("kind %s: unknown component %q", k.kind, c) }
            id: Ed_Id
            if id, p = place(e, sys, comp.label, {f32(i) * 4, 0, 3}, {}, {c}); len(p) > 0 { return p }
            if c == "net_session" && k.kind == "rtsonline" { set(e, id, "net_session", "mode", "lockstep") }
            if c == "net_session" && k.kind == "fighter" { set(e, id, "net_session", "mode", "rollback") }
            if c == "net_session" && (k.kind == "moba" || k.kind == "autobattler" || k.kind == "coop") { set(e, id, "net_session", "mode", "listen_server") }
        }
    }
    ed_clear_history(e)
    return ""
}

// ---------------------------------------------------------------------------
// JSON for the protocol
// ---------------------------------------------------------------------------

ed_components_write :: proc(b: ^strings.Builder) {
    strings.write_string(b, `{"components":[`)
    for &c, ci in ED_COMPONENTS {
        if ci > 0 { strings.write_byte(b, ',') }
        strings.write_string(b, `{"id":`)
        pj_str(b, c.id)
        strings.write_string(b, `,"label":`)
        pj_str(b, c.label)
        strings.write_string(b, `,"category":`)
        pj_str(b, c.category)
        fmt.sbprintf(b, `,"dims":%d,"system":`, c.dims)
        pj_str(b, c.system)
        strings.write_string(b, `,"doc":`)
        pj_str(b, c.doc)
        strings.write_string(b, `,"fields":[`)
        for &f, fi in c.fields {
            if fi > 0 { strings.write_byte(b, ',') }
            strings.write_byte(b, '{')
            ed_field_write(b, &f)
            strings.write_byte(b, '}')
        }
        strings.write_string(b, "]}")
    }
    strings.write_string(b, `],"categories":`)
    pj_strs(b, ED_COMPONENT_CATEGORIES[:])
    strings.write_byte(b, '}')
}

// The members that describe a field: name, type, default, range, choices, help.
@(private)
ed_field_write :: proc(b: ^strings.Builder, f: ^Ed_Field) {
    strings.write_string(b, `"name":`)
    pj_str(b, f.name)
    strings.write_string(b, `,"type":`)
    pj_str(b, ED_FIELD_KIND_NAMES[f.kind])
    strings.write_string(b, `,"default":`)
    ed_value_write(b, ed_field_default(f))
    if (f.kind == .Int || f.kind == .Float) && f.lo != f.hi {
        strings.write_string(b, `,"min":`)
        ed_json_number(b, f.lo)
        strings.write_string(b, `,"max":`)
        ed_json_number(b, f.hi)
    }
    if f.kind == .Choice {
        strings.write_string(b, `,"choices":`)
        pj_strs(b, f.choices)
    }
    if len(f.help) > 0 {
        strings.write_string(b, `,"help":`)
        pj_str(b, f.help)
    }
}

// A value as plain JSON.
@(private)
ed_value_write :: proc(b: ^strings.Builder, value: Ed_Value) {
    switch v in value {
    case bool: fmt.sbprintf(b, "%v", v)
    case i64: fmt.sbprintf(b, "%d", v)
    case f64: ed_json_number(b, v)
    case string: pj_str(b, v)
    case [3]f32:
        strings.write_byte(b, '[')
        for x, i in v {
            if i > 0 { strings.write_byte(b, ',') }
            ed_json_number(b, f64(x))
        }
        strings.write_byte(b, ']')
    case: strings.write_string(b, "null")
    }
}

ed_kinds_write :: proc(b: ^strings.Builder) {
    strings.write_string(b, `{"kinds":[`)
    for &k, i in ED_KINDS {
        if i > 0 { strings.write_byte(b, ',') }
        strings.write_string(b, `{"kind":`)
        pj_str(b, k.kind)
        strings.write_string(b, `,"sample":`)
        pj_str(b, k.sample)
        fmt.sbprintf(b, `,"dims":%d,"online":%v,"genre":`, k.dims, k.online)
        pj_str(b, k.genre)
        strings.write_string(b, `,"scene":`)
        pj_str(b, ED_KIND_SCENE_PATH)
        strings.write_string(b, `,"components":`)
        all := make([dynamic]string, context.temp_allocator)
        append(&all, ..k.player)
        append(&all, ..k.enemy)
        append(&all, ..k.systems)
        pj_strs(b, all[:])
        strings.write_byte(b, '}')
    }
    strings.write_string(b, "]}")
}

ED_KIND_SCENE_PATH :: "scenes/main.vscene.json" // where new-game.sh puts a kind's scene

@(private="file")
ed_json_number :: proc(b: ^strings.Builder, f: f64) {
    if math.is_nan(f) || math.is_inf(f) { strings.write_byte(b, '0'); return }
    if f == math.trunc(f) && abs(f) < 1e15 { strings.write_i64(b, i64(f)); return }
    strings.write_float(b, f, 'g', -1, 64)
}

// component_add / component_set / component_remove over the protocol. Add and
// remove are one undo step each (a group; inside an open group they join it);
// set is one set_prop (merge_key collapses a scrub). component_add with target
// 0 places a new node (name, parent, pos) with the component, in the same step.
ed_proto_component_op :: proc(p: ^Ed_Proto, req: Ed_Proto_Request, obj: json.Object) -> (target: Ed_Id, code, message: string) {
    c := ed_component_find(req.component)
    if c == nil { return 0, "not_found", fmt.tprintf("unknown component %q", req.component) }
    target = Ed_Id(req.target)
    if req.op != "component_add" || target != 0 {
        if ed_node(&p.ed, target) == nil { return 0, "refused", "node does not exist" }
    }
    switch req.op {
    case "component_set":
        jv, has := obj["value"]
        if !has { return 0, "bad_request", "component_set needs a \"value\"" }
        v := ed_value_from_json(jv)
        cursor_before, depth_before := p.ed.cursor, len(p.ed.history)
        label := len(req.label) > 0 ? req.label : fmt.tprintf("Set %s %s", c.label, req.field)
        if prob := ed_component_set(&p.ed, target, req.component, req.field, v, req.merge_key, label); len(prob) > 0 {
            return 0, "refused", prob
        }
        ed_proto_note_issuer(p, p.ed.cursor != cursor_before || len(p.ed.history) != depth_before)
        return target, "", ""
    case "component_add", "component_remove":
        if p.ed.group_depth == 0 && req.op == "component_add" && target != 0 {
            if ed_node_has_component(ed_node(&p.ed, target), req.component) {
                return 0, "refused", fmt.tprintf("%s already has %s", ed_node(&p.ed, target).name, c.label)
            }
        }
        if req.op == "component_remove" && !ed_node_has_component(ed_node(&p.ed, target), req.component) {
            return 0, "refused", fmt.tprintf("%s has no %s", ed_node(&p.ed, target).name, c.label)
        }
        opened := p.ed.group_depth == 0
        depth_before := len(p.ed.history)
        verb := req.op == "component_add" ? "Add" : "Remove"
        label := len(req.label) > 0 ? req.label : fmt.tprintf("%s %s", verb, c.label)
        ed_begin_group(&p.ed, label)
        prob := ""
        if req.op == "component_add" {
            if target == 0 {
                tf := ED_TRANSFORM_IDENTITY
                tf.pos, tf.rot_deg = req.pos, req.rot_deg
                ok: bool
                target, ok = ed_create_node(&p.ed, Ed_Id(req.parent), len(req.name) > 0 ? req.name : c.label, tf)
                if !ok { prob = p.ed.error }
            }
            if len(prob) == 0 { prob = ed_component_add(&p.ed, target, req.component) }
        } else {
            prob = ed_component_remove(&p.ed, target, req.component)
        }
        ed_end_group(&p.ed)
        if len(prob) > 0 {
            // nothing half done stays: drop the step this request opened
            if opened && len(p.ed.history) > depth_before && ed_undo(&p.ed) { ed_truncate_redo(&p.ed) }
            return 0, "refused", prob
        }
        ed_proto_note_issuer(p, opened)
        return target, "", ""
    }
    return 0, "bad_request", fmt.tprintf("unknown op %q", req.op)
}
