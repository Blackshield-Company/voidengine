package templar_valley

// ============================================================================
// templar_valley — Void Engine 3D-2 demo and the look test: Templar Valley's
// 2 x 2 km terrain rebuilt from the Godot build's own height and ground rules
// (bit-faithful noise), its four CC0 Poly Haven ground layers, the Godot
// prop layout (trees, houses, clutter) dressed with CC0 Quaternius models, a
// rider on a horse, sky, height fog and cascaded sun shadows. OpenGL backend.
//
// Usage:
//   templar_valley [--size WxH] [--ssaa N] [--shots DIR] [--bench N] [--bench-pitch DEG]
//                  [--onfoot] [--bench-onfoot N] [--fixture ROUTE|all [--csv DIR]]
//                  [--fixture-shots DIR] [--onfoot-shots DIR] [--leg-shots DIR]
//   --shots DIR   render the look-test shots (same camera poses as the Godot
//                 review shots) as PPM into DIR, then exit
//   --bench N     ride the east spur road for N frames with the riding camera,
//                 print frame-time stats (glFinish per frame), exit
//   --profile     with --bench / --bench-onfoot: per-section cost of draw_world
//                 (glFinish between sections; ranks sections, inflates the total)
//   --profile-cpu same, without the finishes: CPU submission per section
//   --bench-shot N PATH  with --bench: save frame N as PPM (TAA/motion in a moving frame)
//   --no-motion   TAA without per-object motion vectors (for comparison)
//   --no-foliage-motion  TAA without the wind motion of grass and leaves (A/B)
//   --tonemap T   exp | aces | agx | agx-punchy (A/B against the look's tonemap)
//   --fixed-exposure  auto exposure off (A/B; fixed exposure 0.78)
//   --no-ibl      no HDRI probe: the analytic sky only (A/B)
//   --no-atmo     art gradient sky instead of the physically based sky LUTs (A/B)
//   --no-clouds   no volumetric clouds or cloud shadows (A/B)
//   --no-ssr      no screen-space reflections (A/B)
//   --ssr-linear  screen-space reflections with the old linear march instead of Hi-Z (A/B)
//   --no-gi       no screen-space GI bounce (A/B)
//   --no-pom      no parallax occlusion on the ground layers (A/B)
//   --no-model-pom no parallax occlusion on walls, roofs and the other models (A/B)
//   --mixamo F    retarget the clips of a glTF-converted Mixamo export onto the King (repeatable; docs/MIXAMO.md)
//   --tree-impostors a baked impostor as the far level of the stand-in trees too (the scanned trees always have one)
//   --oct-impostors  hemi-octahedral impostors (8 x 8 views, baked normals) for the far trees (default on epic)
//   --gpu-cull    cull props on the GPU (frustum + last frame's Hi-Z), indirect draws
//   --gpu-meshlets  --gpu-cull plus per-meshlet culling of full-detail props (GL 4.6 multi-draw)
//   --cluster-lod   --gpu-meshlets with crack-free cluster LOD on heavy props (baked to assets/generated/clod)
//   --no-bc       uncompressed RGBA8 model and ground textures (default: BC7 / BC5, baked to assets/generated/tex; --bc accepted)
//   --hiz-stats   per shot: drawn props the Hi-Z depth pyramid would cull
//   --flythrough DIR  ride the proof-scene route (spur road west, north to the village) saving frames
//   --fly-chapel  with --flythrough: walk from the chapel yard through the door and down the nave instead
//   --no-push     grass does not lean away from the horse and rider (A/B)
//   --no-weather  no moss or dirt weathering layers on the houses (A/B)
//   --no-aniso    isotropic specular on the helm and mane (A/B)
//   --no-decals   no moss, damp or mud decals in the village (A/B)
//   --no-church   no chapel near the west village (assets/generated/church.glb, tools/gen_church.py)
//   --no-skyvis   no baked sky visibility inside the chapel (A/B)
//   --no-bounce   no baked bounce light inside the chapel (A/B)
//   --no-refprobe no reflection probe in the chapel nave (A/B)
//   --cinematic   cinematic post: depth of field on the rider, motion blur, flare, chromatic aberration
//   --render-scale S  render at S x the output size and upscale (Lanczos-2 + RCAS sharpening)
//   --upscale M   quality (0.67) | balanced (0.59) | performance (0.5) render scale
//   --no-taau     with --upscale / --render-scale: the spatial pass instead of temporal upscaling (default temporal
//                 when TAA is on, high or epic; --taau accepted; native rendering is unaffected)
//   --no-cliffs   no slope-driven triplanar rock on the terrain (A/B)
//   --no-point-shadows  torches without cube shadows (A/B)
//   --no-prepass  no depth pre-pass of the props and grass (A/B)
//   --gl33        OpenGL 3.3 context (default asks for 4.6: clustered torch lights)
//   --bench-lights N  N coloured lights around the rider, any look (clustered-light cost)
//   --no-lod      no decimated far LODs on the props (for comparison)
//   --no-detail-maps  procedural grain only, no authored detail maps (comparison)
//   --editor-link PORT  serve the editor protocol on 127.0.0.1:PORT: live look edits with undo (live_link.odin)
//   --no-stagger  redraw the far shadow cascade every frame (default: every other frame when still valid)
//   --no-wind     static foliage; --ground-1k  1k ground layers on every tier (cost comparisons)
//   --play-telemetry  keep per-step telemetry rows in live --onfoot play (off by default)
//   --ssaa N      render N x the size and box-filter the shots down (shot modes keep
//                 the render size when the compositor resizes the window)
//   --hud         on-screen panel (look, quality, tier, frame time) drawn with the engine UI
//   --empty-frame PATH [--backend gl|vk]   the frame with nothing in it (sky +
//                 tonemap) as a PNG, on OpenGL or Vulkan: the Vulkan port's
//                 first parity check (empty_frame.odin, `make vk-parity`)
//   --mesh-frame PATH [--backend gl|vk]    the same with three lit shapes in
//                 front of the camera: the second parity check (M2)
//   --skin-frame PATH [--backend gl|vk]    the same plus a rigged, textured figure
//                 in a pose of its first clip (needs examples/templar3d/assets; run from the repo root)
//   --scene-frame NAME PATH [--backend gl|vk]  a look shot (LOOK_SHOTS) of the valley itself with post
//                 off, as a PNG: the Vulkan port's acceptance scenes (vk_scene.odin, `make vk-scenes`)
//   --terrain-frame PATH [--backend gl|vk] the shapes on rolling ground: a heightfield
//                 terrain in three layers with its shadows
//   --frame-post  those four frames with bloom, FXAA, SSAO, contact shadows and auto exposure on
//   --frame-taa   those four frames with TAA, a drifting camera and moving shapes (motion vectors)
//   --frame-fog   the three frames with shapes in volumetric fog
//   --frame-clouds those four frames under volumetric clouds
//   --frame-ssr   those four frames at epic quality, wet, with screen-space reflections and GI (needs --frame-taa)
//   --frame-cine  those four frames with depth of field, motion blur, lens flare and chromatic aberration
//   --frame-upscale spatial|temporal  those four frames from two thirds of the size (temporal needs --frame-taa)
//   --look NAME   lighting/atmosphere/grade preset: templar_dusk (default,
//                 signature) or clear_day (Godot-matched reference)
//   --quality Q   low | medium (default) | high | epic (high + screen-space GI): shadow map size, PCF, bloom
//   --controls F  on-foot binding overrides, one "action: KEY PAD_BUTTON" per
//                 line (actions and defaults: ONFOOT_CONTROLS in onfoot_play.odin)
//   3D-3/3D-4 on foot and riding: see onfoot_play.odin and the onfoot package
//   for --onfoot, --bench-onfoot, --fixture, --fixture-shots and animation shots.
//   --realistic      Poly Haven trees and clutter (tools/fetch_assets.py --real); the
//                    default when fetched (medium/high tiers); --stylised keeps the Quaternius kit
//   --char-shots DIR the rider and horse close-ups (CHAR_SHOTS: knight front and 3/4,
//                    horse side, mounted side and front, a canter frame) as --shots does
//   --toy-rider      the Quaternius King and horse (fetched) instead of the realistic
//                    knight and horse (examples/templar3d/assets, ASSETS.md); the
//                    headless fixtures always use the Quaternius pair they were tuned on
//   --leg-shots DIR  3D-5 leg close-ups and leg metrics (see leg_shots.odin);
//                    mounted views also run the faded-occluder check (FADE lines)
//   --showcase NAME DIR  play a scripted piece of the riding / on-foot game (ride, foot,
//                    knock: the rider knocked off, ragdoll, get-up) saving every 60 Hz
//                    step as DIR/f_NNNNN.ppm (showcase.odin, rider_ragdoll.odin)
//   --no-char-fill   no camera-side fill light on the knights (A/B; char_fill)
//   --duel           on foot (as --onfoot) with a sparring knight on the spur road: walk up
//                    to him and fence (F/G/T/Y blows, H guard; foot_duel.odin)
//   --fade-blend     draw faded occluders with the old alpha blend (the FADE check fails)
// Controls: mouse drag = orbit, Z/X = zoom, F = free-fly (WASD QE, Shift),
//           1/2/3 = legacy horse halt/walk/trot demo; --onfoot controls are printed
// Assets: python3 examples/templar_valley/tools/fetch_assets.py then
//         python3 examples/templar_valley/tools/pack_ground.py (see ASSETS.md)
// ============================================================================

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import SDL "vendor:sdl2"
import IMG "vendor:sdl2/image"
import gl "vendor:OpenGL"
import ve "../../src/core"

ASSETS :: "examples/templar_valley/assets"
FETCHED :: ASSETS + "/fetched"
// --realistic tier (tools/fetch_assets.py --real): Poly Haven glTF models
REAL :: FETCHED + "/real"
HDRI_PATH :: FETCHED + "/hdri/spruit_sunrise_1k.hdr"
Real_Asset :: struct { file, node: string } // node "": the whole file
REAL_PINES := [?]Real_Asset{{"fir_sapling_medium", "fir_sapling_medium_b_LOD0"}, {"fir_sapling_medium", "fir_sapling_medium_c_LOD0"}, {"fir_sapling_medium", "fir_sapling_medium_a_LOD0"}}
REAL_BROADLEAF := [?]Real_Asset{{"island_tree_02", ""}}
// forest-floor ferns, scattered with the near-camera grass in forest areas
REAL_FERNS := [?]Real_Asset{{"fern_02", "fern_02_a"}, {"fern_02", "fern_02_b"}, {"fern_02", "fern_02_c"}, {"fern_02", "fern_02_d"}}
REAL_CLUTTER := [?]Real_Asset{{"wine_barrel_01", ""}, {"tree_stump_01", ""}, {"boulder_01", ""}, {"rock_moss_set_01", "rock_moss_set_01_rock01"}, {"rock_moss_set_01", "rock_moss_set_01_rock04"}}
// realistic trees: LOD 0 (full scan) to ~30 m, a fine clustered level to
// ~60 m, the baked impostor beyond (radius / distance thresholds)
REAL_TREE_LOD_CELLS := [1]f32{0.02}
REAL_TREE_LOD_SIZES := [2]f32{0.25, 0.12}
IMPOSTOR_VIEWS :: 3
IMPOSTOR_TILE :: 512
OCTIMP_GRID :: 8   // --oct-impostors: 8 x 8 hemi-octahedral views
OCTIMP_TILE :: 160 // texels per view (1280^2 atlases)
real_path :: proc(n: string) -> string { return fmt.tprintf("%s/%s/%s_1k.gltf", REAL, n, n) }
GENERATED :: ASSETS + "/generated"
// The realistic rider and horse (INKXO knight, Animal Animator horse, CC-BY 4.0;
// CMU motion capture; tack built for the horse; ASSETS.md). Both carry authored
// LOD meshes (LOD0_/LOD1_/LOD2_ node names) and the King's joint and clip names.
REAL_KNIGHT :: "examples/templar3d/assets/knight_k2.glb"
REAL_HORSE :: "examples/templar3d/assets/horse_h1.glb"
// projected size (bounding radius / distance) thresholds for the rider's and
// horse's LOD1 and LOD2: about 25 m and 60 m for the horse
CHAR_LOD_SIZES := [2]f32{0.06, 0.025}

RIDER_HEIGHT :: f32(1.85)
KNIGHT_FRAME_HEIGHT :: f32(1.9) // the realistic knight's model height the rider scale is based on
HORSE_BACK_HEIGHT :: f32(1.55)
// Realistic horse (horse_h1.glb): saddle seat relative to the "Back" joint, horse model space
// (+z forward), and how far the knight's hips joint sits above the seat leather.
REAL_SEAT_FROM_BACK :: [3]f32{0, 0.28, 0.20}
REAL_HIPS_ABOVE_SEAT :: f32(0.12)
TREE_RANGE :: f32(520)
BUILDING_RANGE :: f32(600)
CLUTTER_RANGE :: f32(140)
GRASS_RANGE :: f32(75)
GRASS_CELL :: f32(12)

// Godot FollowCamera (src/camera/follow_camera.gd) riding / on-foot numbers.
RIDING_PIVOT_HEIGHT :: f32(2.6)
ONFOOT_PIVOT_HEIGHT :: f32(1.6)
CAMERA_FOV_DEG :: f32(70)

Look_Shot :: struct {
    name:      string,
    ref:       string, // the Godot shot it matches (progress/runs/m1-terrain/shots-9830014/)
    at:        [2]f32, // rider/player x, z
    heading:   f32,    // radians, 0 = +x (east)
    mounted:   bool,
    yaw_deg:   f32,    // Godot camera yaw (snap index * 45)
    pitch_deg: f32,
    zoom:      f32,
    ahead:     f32,    // riding look-ahead (m, along heading)
    t:         f32,    // animation time
    look:      string, // look for this shot ("" = the --look preset)
    cine:      bool,   // cinematic post (depth of field focused on the rider) for this shot
    chapel:    bool,   // at, heading and yaw_deg are relative to the chapel (model space, chapel.odin)
    horse_clip, king_clip: string, // clip overrides for this shot ("" = by gait)
    no_rider:  bool,   // the horse alone (mounted pose, rider not drawn)
}

// --char-shots: the realistic rider and horse up close in the meadow light.
// Heading 0 faces +x; yaw 90 puts the camera in front, 0 on the rider's right.
CHAR_SHOTS := [?]Look_Shot{
    // heading pi/2 faces +z, toward a yaw-0 camera and the afternoon sun
    {name = "knight-front", at = {150, -560}, heading = math.PI / 2, mounted = false, yaw_deg = 0, pitch_deg = 2, zoom = 1.7, t = 1.0},
    {name = "knight-34", at = {150, -560}, heading = math.PI / 2, mounted = false, yaw_deg = 40, pitch_deg = 4, zoom = 1.8, t = 2.0},
    {name = "horse-side", at = {120, -562}, heading = 0, mounted = true, no_rider = true, yaw_deg = 0, pitch_deg = 3, zoom = 3.8, t = 2.0, horse_clip = "Idle"},
    {name = "rider-side", at = {120, -562}, heading = 0, mounted = true, yaw_deg = 0, pitch_deg = 3, zoom = 3.7, t = 2.0, horse_clip = "Idle"},
    {name = "rider-front", at = {120, -562}, heading = math.PI / 2, mounted = true, yaw_deg = 0, pitch_deg = 4, zoom = 3.4, t = 2.0, horse_clip = "Idle"},
    {name = "rider-canter", at = {120, -562}, heading = 0, mounted = true, yaw_deg = 25, pitch_deg = 4, zoom = 4.4, t = 2.27, horse_clip = "Canter"},
}

// --cinematic and cine shots: a fast lens focused on the rider, 180-degree
// shutter, light chromatic aberration and flare (gl3d_cine.odin).
CINE_LENS :: ve.R3D_Cinematic{enabled = true, f_stop = 1.4, focal_mm = 50, shutter = 0.5, chromatic = 1.5, flare = 0.4} // 50 mm: a portrait lens look regardless of the game fov

// _clip_terrain in src/telemetry/onfoot_routes.gd: on foot on the east ridge
// (yaw index 2, zoom 20); mounted trotting east on the spur road (yaw 0,
// zoom 8, pitch 55); then at the 25 deg riding pitch.
LOOK_SHOTS := [?]Look_Shot{
    {name = "look-mounted-55", ref = "after-mounted.png", at = {120, -562}, heading = 0, mounted = true, yaw_deg = 0, pitch_deg = 55, zoom = 8, ahead = 1.5, t = 2.3},
    {name = "look-mounted-25", ref = "after-mounted-horizon-25deg.png", at = {150, -560}, heading = 0, mounted = true, yaw_deg = 0, pitch_deg = 25, zoom = 8, ahead = 1.5, t = 3.1},
    {name = "look-onfoot", ref = "after-onfoot.png", at = {790, -480}, heading = math.PI, mounted = false, yaw_deg = 90, pitch_deg = 55, zoom = 20, ahead = 0, t = 1.0},
    {name = "rider-close", ref = "", at = {120, -562}, heading = 0, mounted = true, yaw_deg = -60, pitch_deg = 12, zoom = 5, ahead = 0, t = 2.3},
    {name = "meadow-close", ref = "", at = {60, -470}, heading = 0, mounted = false, yaw_deg = 30, pitch_deg = 20, zoom = 6, ahead = 0, t = 1.0},
    {name = "valley-north-low", ref = "", at = {6, -300}, heading = -math.PI / 2, mounted = true, yaw_deg = 180, pitch_deg = 14, zoom = 11, ahead = 1.5, t = 0.7},
    // toward the templar_dusk sun (azimuth of R3D_Look sun_direction) through the tree line: god-ray tuning view
    // timber-framed house in the west village, sunlit side: stone, plaster, timber, roof tiles and bark up close
    {name = "village-close", ref = "", at = {-521, -774}, heading = math.PI, mounted = false, yaw_deg = 330, pitch_deg = 10, zoom = 4, ahead = 0, t = 1.0},
    {name = "toward-sun-trees", ref = "", at = {150, -560}, heading = 0, mounted = true, yaw_deg = 150, pitch_deg = 10, zoom = 9, ahead = 0, t = 3.1},
    // rendering roadmap shot set (docs/RENDERING-ROADMAP.md): face and armour, the horse, a long view, the forest floor
    {name = "knight-close", ref = "", at = {150, -560}, heading = 0, mounted = false, yaw_deg = 90, pitch_deg = 6, zoom = 2.4, ahead = 0, t = 1.0},
    {name = "horse-close", ref = "", at = {120, -562}, heading = 0, mounted = true, yaw_deg = 100, pitch_deg = 8, zoom = 4.5, ahead = 0, t = 2.3},
    {name = "wide-vista", ref = "", at = {6, -300}, heading = -math.PI / 2, mounted = true, yaw_deg = 200, pitch_deg = 6, zoom = 26, ahead = 0, t = 0.7},
    // night look: the west village by torchlight (clustered lights; GL 4.3+)
    {name = "night-torches", ref = "", at = {6, -300}, heading = -math.PI / 2, mounted = true, yaw_deg = 180, pitch_deg = 12, zoom = 11, ahead = 1.5, t = 0.7, look = "templar_night"},
    {name = "night-village-close", ref = "", at = {-521, -774}, heading = math.PI, mounted = false, yaw_deg = 330, pitch_deg = 10, zoom = 4, ahead = 0, t = 1.0, look = "templar_night"},
    // rain look: puddles on the village ground reflecting the houses (screen-space reflections, high)
    // cinematic: knight-close with a fast lens (depth of field, flare)
    {name = "knight-bokeh", ref = "", at = {150, -560}, heading = 0, mounted = false, yaw_deg = 90, pitch_deg = 6, zoom = 2.4, ahead = 0, t = 1.0, cine = true},
    // chapel proof scene (roadmap Phase 9c): the west front, the nave by day, the nave by candle and sconce light
    {name = "chapel-exterior", ref = "", at = {2, 9}, heading = -math.PI / 2, mounted = false, yaw_deg = 30, pitch_deg = 8, zoom = 14, ahead = 0, t = 1.0, chapel = true},
    {name = "interior-day", ref = "", at = {1.2, -3}, heading = -math.PI / 2, mounted = false, yaw_deg = 0, pitch_deg = 10, zoom = 2.2, ahead = 0, t = 1.0, chapel = true},
    {name = "interior-night", ref = "", at = {1.2, -3}, heading = -math.PI / 2, mounted = false, yaw_deg = 0, pitch_deg = 10, zoom = 2.2, ahead = 0, t = 1.0, look = "templar_night", chapel = true},
    {name = "wet-stone", ref = "", at = {150, -560}, heading = 0, mounted = false, yaw_deg = 90, pitch_deg = 4, zoom = 4, ahead = 0, t = 1.0, look = "templar_rain"},
    // grass interaction (roadmap Phase 8b): the horse standing in the meadow, plants leaning away
    {name = "grass-push", ref = "", at = {60, -470}, heading = 0, mounted = true, yaw_deg = 60, pitch_deg = 22, zoom = 5, ahead = 0, t = 1.0},
    {name = "forest-floor", ref = "", at = {60, -470}, heading = 0, mounted = false, yaw_deg = 250, pitch_deg = 28, zoom = 4, ahead = 0, t = 1.0},
}

Asset :: struct {
    name:   string,
    model:  ve.R3D_Model,
    gl:     ve.GL3D_Model,
    vk:     ve.VK3D_Model, // --scene-frame on Vulkan
    pose:   ve.R3D_Model_Pose,
    bmin, bmax: [3]f32,
    inst:   [dynamic]linalg.Matrix4f32,     // level 0 instances this frame
    inst_lod: [LOD_MAX][dynamic]linalg.Matrix4f32, // levels 1..LOD_MAX
    lods:   int, // decimated levels built (r3d_model_build_lods; the last may be a baked impostor)
    cull_h: [LOD_MAX + 1]int, // --gpu-cull: this frame's batch per LOD level (-1: none)
    vk_oct: ve.VK3D_Octimp, // the same on Vulkan
    oct:    ve.GL3D_Octimp, // --oct-impostors: hemi-octahedral impostor drawn instead of the crossed quads (shadows keep them)
    lod_sizes: []f32, // switch thresholds (radius / distance) per level
}

LOD_MAX :: 2

// The instance list of an asset at a LOD level.
asset_list :: proc(a: ^Asset, level: u8) -> ^[dynamic]linalg.Matrix4f32 {
    return level == 0 ? &a.inst : &a.inst_lod[level - 1]
}

// LOD of a prop seen from `eye` (hysteresis against its last level).
prop_lod :: proc(g: ^Game, p: ^Prop, eye: [3]f32) -> u8 {
    a := g.assets[p.asset]
    if a.lods == 0 { return 0 }
    d := max(linalg.length(p.center - eye), 1)
    p.lod = ve.r3d_lod_select(p.lod, p.radius / d, a.lod_sizes, a.lods)
    return p.lod
}

Prop :: struct {
    asset:  int,
    mat:    linalg.Matrix4f32,
    center: [3]f32,
    radius: f32,
    kind:   u8,
    lod:    u8, // current LOD level (hysteresis state)
}

Game :: struct {
    e:      ^ve.Engine,
    r:      ^ve.GL3D_Renderer,
    pbr:    ve.GL3D_Pbr,
    env:    ve.GL3D_Env,
    valley: Valley,
    hf:     ve.R3D_Heightfield,
    ter:    ve.R3D_Terrain,
    gter:   ve.GL3D_Terrain,
    splat:  []u8,

    assets: [dynamic]^Asset, // heap: GL3D_Model keeps a pointer to its R3D_Model
    props:  [dynamic]Prop,
    cells:  []Prop_Cell,      // PROP_GRID^2 buckets for culling
    // --scene-frame (vk_scene.odin)
    scene_name, scene_path: string,
    scene_on, use_vk: bool,
    scene_post: bool, // --scene-post
    scene_bench: int, // --scene-bench N
    scene_gpu_time: bool, // --gpu-time
    rt_check: bool, // --rt-check
    rt_shadows: bool, // --rt-shadows
    rt_reflections: bool, // --rt-reflections
    wet: bool, // --wet
    rt_gi: bool, // --rt-gi
    vkr: ^ve.VK3D_Renderer,
    vkw: ^ve.VK3D_World,
    vk_ter: ve.VK3D_Terrain,
    shadow_lists: [dynamic][dynamic]linalg.Matrix4f32, // per asset x LOD level (ai * (LOD_MAX + 1) + lod), reused per cascade
    a_pine, a_common, a_house, a_clutter, a_grass: [dynamic]int,
    a_fern:    [dynamic]int, // realistic tier: forest-floor ferns (empty otherwise)

    // grass cells: key -> instances
    grass_cells: map[[2]i32][dynamic]Prop,

    // rider + horse
    king, horse: int, // asset indices
    king_pose, horse_pose: ve.R3D_Model_Pose,
    king_player, horse_player: ve.R3D_Anim_Player,
    hmo: Horse_Motion, // realistic horse gaits, hoof planting, lean (horse_motion.odin)
    klean: Knight_Lean, // on-foot weight: start / stop pitch, turn lean (knight_feet.odin)
    kplant: Knight_Plant, // on-foot heel / toe pivot planting (knight_feet.odin)
    kfeet: Knight_Feet, // on-foot foot-slide meter (knight_feet.odin)
    mmo: Mount_Motion, // realistic knight's climb into / out of the saddle (mount_motion.odin)
    rseat: Rider_Seat, // realistic knight seated: stirrup and rein IK (rider_seat.odin)
    fd:    Foot_Duel,  // foot combat with a sparring knight (foot_duel.odin; --duel, --showcase duel)
    duel_flag: bool,   // --duel: on foot, with the sparring knight on the spur road
    no_char_fill: bool, // --no-char-fill: no fill light on the knights (A/B, char_fill)
    char_fill:   f32,   // --char-fill S: its strength (0: CHAR_FILL_STRENGTH)
    duel_seed: u64,    // --duel-seed N: the showcase fencer's seed (0: SD_SEED)
    mpush: Mount_Push, // realistic knight: pushed out of the horse while climbing (mount_push.odin)
    mgear: Mount_Gear, // realistic knight: shield slung and surcoat lifted while climbing (mount_gear.odin)
    skirt: Skirt, // the surcoat back-panel hinges (rider_seat.odin)
    scabbard: Scabbard, // the realistic knight's scabbard hang (rider_seat.odin)
    king_scale, horse_scale: f32,
    king_hips: [3]f32,
    horse_back_node: int,
    clip_horse_idle, clip_horse_walk, clip_horse_gallop: int,
    clip_king_idle, clip_king_walk: int,
    clip_king_ride, clip_horse_trot: int, // the realistic pair: seated clip, trot gait (-1: none)
    real_chars: bool, // the realistic rider and horse are loaded (not --toy-rider, not headless)
    toy_rider:  bool, // --toy-rider
    look_shots: []Look_Shot, // --shots: LOOK_SHOTS, --char-shots: CHAR_SHOTS
    shot_horse_clip, shot_king_clip: int, // per-shot clip overrides (-1: by gait)
    hide_rider: bool,
    king_lods, horse_lods: int, // authored LOD levels
    king_radius, horse_radius: f32,
    pos:     [2]f32,
    heading: f32,
    mounted: bool,
    gait:    int, // 0 halt, 1 walk, 2 trot
    anim_t:  f32,

    cam:     ve.R3D_Camera,
    orbit:   ve.R3D_Orbit_Camera,
    fly:     ve.R3D_Fly_Camera,
    use_fly: bool,
    look:    Look_Shot,
    follow:  bool, // Godot follow-camera pose (shots/bench)

    shots_dir: string,
    fly_dir: string,       // --flythrough DIR: ride the proof-scene route and save frames (flythrough.odin)
    fly_chapel: bool,      // --fly-chapel: the flythrough walks into the chapel instead
    next_shot: int,
    ssaa:      int,
    fixed_size: bool, // shot modes: window resizes do not change the render size
    preset:    ve.R3D_Look,    // --look (templar_dusk | clear_day)
    quality:   ve.R3D_Quality, // --quality (low | medium | high | epic)
    controls_path: string,     // --controls FILE (on-foot binding overrides)
    out_w, out_h: int,
    bench:     int,
    bench_pitch: f32,
    bench_shot:  int,    // --bench-shot N PATH: save frame N of the riding bench (TAA in motion)
    bench_shot_path: string,
    frame_ms:  [dynamic]f64, // draw_world + glFinish
    cpu_ms:    [dynamic]f64, // draw_world submission only
    frame:     int,
    deterministic: bool,
    last_ns:   i64,
    stats:     Draw_Stats,
    prof:      Prof, // --profile
    horse_motion, king_motion: ve.R3D_Motion_Track, // TAA per-object motion (previous transforms)
    snd:       Sound, // footsteps / hooves (sound.odin)
    no_motion: bool,
    no_foliage_motion: bool, // --no-foliage-motion: grass and leaves keep the static-world reprojection (A/B)
    motion_inst: [dynamic]linalg.Matrix4f32, // scratch: the near foliage instances of the motion pass
    tonemap_override: int, // --tonemap: 0 none, 1 + R3D tonemap id (A/B against ACES)
    fixed_exposure: bool,  // --fixed-exposure: auto exposure off (A/B)
    no_ibl: bool,          // --no-ibl: analytic sky probe only (A/B)
    no_atmo: bool,         // --no-atmo: art gradient sky instead of the Hillaire LUT sky (A/B)
    no_clouds: bool,       // --no-clouds: no volumetric clouds or cloud shadows (A/B)
    no_ssr: bool,          // --no-ssr: no screen-space reflections (A/B)
    ssr_linear: bool,      // --ssr-linear: the old linear SSR march instead of the Hi-Z one (A/B)
    no_gi: bool,           // --no-gi: no screen-space GI bounce (A/B)
    cinematic: bool,       // --cinematic: depth of field on the rider, motion blur, lens effects
    no_pom: bool,          // --no-pom: no parallax occlusion on the ground (A/B)
    no_model_pom: bool,    // --no-model-pom: nor on models (A/B)
    mixamo: [dynamic]string, // --mixamo FILE.glb (repeatable): retarget its clips onto the King (mixamo.odin)
    gpu_cull: bool,        // --gpu-cull: props culled on the GPU (frustum + Hi-Z) with indirect draws
    gpu_meshlets: bool,    // --gpu-meshlets: LOD 0 props also culled per meshlet (roadmap Phase 8i)
    cluster_lod: bool,     // --cluster-lod: heavy LOD 0 props draw a cluster-LOD cut (roadmap Phase 8k, cluster_lod.odin)
    bc_textures: bool,     // default on (--no-bc off): BC7 / BC5 model and ground textures, baked under assets/generated/tex (roadmap Phase 9)
    meshlets_built: bool,
    pbr_cull_stats: bool,  // --hiz-stats with --gpu-cull: per-shot cull counts (reads counters back)
    hiz_stats: bool,       // --hiz-stats: per shot, how many drawn props the Hi-Z pyramid would cull (hiz_stats.odin)
    tree_imp: bool,        // --tree-impostors: the stand-in trees get a baked impostor as their far level too (the scanned ones always do)
    oct_imp: bool,         // --oct-impostors: hemi-octahedral impostors for the far trees (roadmap Phase 8c)
    no_push: bool,         // --no-push: grass does not lean away from the horse and rider (A/B)
    no_weather: bool,      // --no-weather: no moss / dirt weathering layers on the houses (A/B)
    no_aniso: bool,        // --no-aniso: isotropic specular on the helm and mane (A/B)
    no_decals: bool,       // --no-decals: no moss, damp or mud decals in the village (A/B)
    decals: [dynamic]ve.R3D_Decal, // village decals (place_decals), the ones near the camera drawn each frame
    render_scale: f32,     // --render-scale S (or --upscale quality|balanced|performance): internal size / output size
    taau: bool,            // default on (--no-taau off): temporal upscaling when render_scale < 1 (TAA resolves at the output size; needs TAA, high or epic)
    no_cliffs: bool,       // --no-cliffs: no slope-driven triplanar rock on the terrain (A/B)
    gl33: bool,            // --gl33: stay on an OpenGL 3.3 context (no clustered lights)
    no_prepass: bool,      // --no-prepass: no depth pre-pass of the props (A/B)
    no_point_shadows: bool, // --no-point-shadows: torches without cube shadows (A/B)
    bench_lights: int,     // --bench-lights N: N extra lights around the rider (clustered-light cost)
    torches: [dynamic][3]f32, // village torch positions (lit in the night look)
    chapel: Chapel,        // chapel proof scene (chapel.odin)
    no_church: bool,       // --no-church: no chapel even when assets/generated/church.glb exists
    no_skyvis: bool,       // --no-skyvis: no baked sky visibility in the chapel (A/B)
    no_bounce: bool,       // --no-bounce: no baked bounce light (irradiance volume) in the chapel (A/B)
    no_refprobe: bool,     // --no-refprobe: no reflection probe in the chapel nave (A/B)
    jobs: ve.Job_System,   // worker pool for bakes (started on first use)
    shot_look: string,     // look of the current shot ("" = g.preset)
    saved_preset: ve.R3D_Look, // the --look preset while a shot overrides it
    editor_link_port: int, // --editor-link PORT: serve the editor protocol on 127.0.0.1:PORT (live_link.odin)
    live:      Live_Link,
    no_stagger: bool, // --no-stagger: redraw every shadow cascade every frame
    no_wind:   bool, // --no-wind: static foliage (cost comparison)
    ground_1k: bool, // --ground-1k: 1k ground layers on every tier (cost comparison)
    play_telemetry: bool, // --play-telemetry: keep per-step telemetry rows in live --onfoot play
    realistic:     bool, // Poly Haven trees and clutter (fetch_assets.py --real; default when fetched)
    stylised:      bool, // --stylised: the Quaternius kit even when the realistic tier is fetched
    no_detail_maps: bool, // --no-detail-maps: procedural grain only (comparison)
    no_lod:    bool, // --no-lod: full detail at every distance (comparison) // --no-motion: TAA without per-object motion (comparison)

    // 3D-3 on foot
    headless:      bool, // CPU only (--fixture): no GL uploads
    of:            Onfoot,
    of_t0:         i64,
    onfoot_mode:   bool,
    onfoot_shots:  string,
    showcase:      string, // --showcase NAME DIR (showcase.odin)
    showcase_dir:  string,
    showcase_every: int,   // --showcase-every N: save every Nth frame only (previews)
    rr:            Rider_Rag, // the rider's ragdoll (rider_ragdoll.odin)
    leg_shots:     string,
    bench_onfoot:  int,
    use_feet:      bool, // rider model at feet_y (controller) not the terrain
    feet_y:        f32,
    fixture_shots: string,
    fxs:           Fx_Scene,
    exit_code:     int,
    // --hud: a small on-screen panel (ui.odin through the GL overlay)
    hud:       bool,
    ui:        ve.Ui,
    hud_tick:  time.Tick,
    hud_ms:    f64,
}

PROP_CELL :: f32(64)
PROP_GRID :: 32 // 2048 m / 64 m

Prop_Cell :: struct {
    props:      [dynamic]i32,
    bmin, bmax: [3]f32,
}

build_prop_grid :: proc(g: ^Game) {
    g.cells = make([]Prop_Cell, PROP_GRID * PROP_GRID)
    for &c in g.cells { c.bmin = {max(f32), max(f32), max(f32)}; c.bmax = {min(f32), min(f32), min(f32)} }
    for &p, i in g.props {
        cx := clamp(int((p.center.x + HALF_EXTENT) / PROP_CELL), 0, PROP_GRID - 1)
        cz := clamp(int((p.center.z + HALF_EXTENT) / PROP_CELL), 0, PROP_GRID - 1)
        c := &g.cells[cz * PROP_GRID + cx]
        append(&c.props, i32(i))
        c.bmin = linalg.min(c.bmin, p.center - p.radius)
        c.bmax = linalg.max(c.bmax, p.center + p.radius)
    }
}

aabb_distance :: proc(p, bmin, bmax: [3]f32) -> f32 {
    q := linalg.clamp(p, bmin, bmax)
    return linalg.length(p - q)
}

Draw_Stats :: struct { chunks, trees, buildings, clutter, grass: int, lod: [LOD_MAX]int }

// only: keep just the primitives of the node with this name and move that
// node to the origin (packs that lay several variants out side by side).
load_asset :: proc(g: ^Game, name: string, path: string, lods := false, only := "", impostor := false) -> int {
    a := new(Asset)
    a.name = name
    ok: bool
    a.model, ok = ve.r3d_model_load(path)
    if !ok { fmt.eprintln("templar_valley: cannot load", path, "(run tools/fetch_assets.py)"); os.exit(1) }
    if len(only) > 0 {
        kept := 0
        for i in 0 ..< len(a.model.prims) {
            p := a.model.prims[i]
            if p.name != only { delete(p.name); delete(p.vertices); delete(p.indices); delete(p.colors); continue }
            if p.node >= 0 && p.node < len(a.model.skeleton.rest) { a.model.skeleton.rest[p.node].t = {0, 0, 0} }
            a.model.prims[kept] = p
            kept += 1
        }
        resize(&a.model.prims, kept)
        if kept == 0 { fmt.eprintln("templar_valley: no node", only, "in", path); os.exit(1) }
    }
    // decimated far levels for the props (render only: colliders use level 0)
    a.lod_sizes = ve.R3D_LOD_SIZES_DEFAULT[:]
    if impostor && !g.headless && !g.no_lod {
        // heavy scanned foliage: one fine clustered level for the middle
        // distance, then a baked impostor (gl3d_impostor.odin)
        a.lods = min(ve.r3d_model_build_lods(&a.model, REAL_TREE_LOD_CELLS[:]), LOD_MAX - 1)
        baked := g.use_vk ? ve.vk3d_impostor_bake(g.vkr, &a.model, IMPOSTOR_VIEWS, IMPOSTOR_TILE, u8(a.lods + 1)) : ve.gl3d_impostor_bake(&a.model, IMPOSTOR_VIEWS, IMPOSTOR_TILE, u8(a.lods + 1))
        if baked {
            a.lods += 1
            if g.oct_imp || g.quality == .Epic {
                if g.use_vk { a.vk_oct, _ = ve.vk3d_octimp_bake(g.vkr, &a.model, OCTIMP_GRID, OCTIMP_TILE) } else { a.oct, _ = ve.gl3d_octimp_bake(&a.model, OCTIMP_GRID, OCTIMP_TILE) }
            }
        }
        a.lod_sizes = a.lods == 2 ? REAL_TREE_LOD_SIZES[:] : REAL_TREE_LOD_SIZES[1:]
    } else if lods && !g.headless && !g.no_lod { a.lods = min(ve.r3d_model_build_lods(&a.model, ve.R3D_LOD_CELLS_DEFAULT[:]), LOD_MAX) }
    if g.use_vk {
        up: bool
        a.vk, up = ve.vk3d_model_upload(g.vkr, &a.model)
        if !up { fmt.eprintln("templar_valley: cannot upload", path); os.exit(1) }
    } else if !g.headless { a.gl = ve.gl3d_model_upload(&a.model) }
    ve.r3d_model_pose_init(&a.pose, &a.model)
    a.bmin = {max(f32), max(f32), max(f32)}
    a.bmax = {min(f32), min(f32), min(f32)}
    for &p in a.model.prims {
        m := linalg.MATRIX4F32_IDENTITY
        if p.skin < 0 && p.node >= 0 { m = a.pose.global[p.node] }
        for c in 0 ..< 8 {
            q := [3]f32{c & 1 != 0 ? p.bounds_max.x : p.bounds_min.x, c & 2 != 0 ? p.bounds_max.y : p.bounds_min.y, c & 4 != 0 ? p.bounds_max.z : p.bounds_min.z}
            w := ve.r3d_mat4_transform_point(m, q)
            a.bmin = linalg.min(a.bmin, w)
            a.bmax = linalg.max(a.bmax, w)
        }
    }
    if !g.headless && !g.use_vk { ve.gl3d_model_enable_instancing(&g.pbr, &a.gl) }
    append(&g.assets, a)
    return len(g.assets) - 1
}

// The Quaternius horse is low-poly and flat-shaded, and no realistic CC0 /
// CC-BY rigged horse exists (ASSETS.md). Render-only refinement: weld and
// smooth the facets, two Phong subdivision steps (rounded silhouette, skin
// weights carried; mane and tail keep their ridges), a bay coat (black points on the lower legs, slight
// dappled variation via vertex colour) and a soft sheen on the coat and hair.
// Bounds (and so the horse scale and seat) are taken before, from the file.
horse_refine :: proc(g: ^Game) {
    a := g.assets[g.horse]
    m := &a.model
    lo, hi := a.bmin.y, a.bmax.y
    tris := 0
    for &p in m.prims {
        if p.skin < 0 { continue }
        mt := p.material >= 0 && p.material < len(m.materials) ? m.materials[p.material].name : ""
        // eyes stay as they are; the mane and tail are thin ridges that
        // subdivision would melt into the neck
        if mt == "Eye_White" || mt == "Eye_Black" || mt == "Hair" { tris += len(p.indices) / 3; continue }
        ve.r3d_prim_weld_smooth(&p, mt == "Hooves" ? 40 : 65)
        for _ in 0 ..< 2 { ve.r3d_prim_subdivide_phong(&p, 0.75) }
        tris += len(p.indices) / 3
        if mt == "Main" || mt == "Main_Dark" || mt == "Main_Light" {
            resize(&p.colors, len(p.vertices))
            for v, i in p.vertices {
                h := (v.pos.y - lo) / max(hi - lo, 1e-3)
                // black points below the knees (bay), blended over ~8% of the height
                pts := 1 - math.smoothstep(f32(0.27), f32(0.35), h)
                n := 0.94 + 0.08 * hash01(u32(i32(v.pos.x * 9)) * 73856093 ~ u32(i32(v.pos.y * 9)) * 19349663 ~ u32(i32(v.pos.z * 9)) * 83492791)
                k := (1 - pts) * n + pts * 0.16
                p.colors[i] = {k, k * (1 - 0.25 * pts), k * (1 - 0.35 * pts), 1}
            }
        }
    }
    for &mt in m.materials {
        switch mt.name {
        case "Main", "Main_Dark", "Main_Light":
            mt.vertex_color = true; mt.roughness = 0.62; mt.sheen = 0.35; mt.wrap = 0.2
            mt.clearcoat = 0.35; mt.clearcoat_roughness = 0.32 // a groomed coat: soft gloss over the hair
        case "Hair":
            mt.roughness = 0.5; mt.sheen = 0.6; mt.wrap = 0.3; mt.sheen_roughness = 0.35
            mt.anisotropy = 0.7 // highlight streaks across the strands
        case "Hooves":
            mt.roughness = 0.7
        case "Eye_Black":
            mt.roughness = 0.08
        }
    }
    ve.gl3d_model_destroy(&a.gl)
    a.gl = ve.gl3d_model_upload(m)
    fmt.printfln("templar_valley: horse refined (smooth + 2x Phong subdivision, bay coat): %d triangles", tris)
}

hash32 :: proc(a: u32) -> u32 {
    x := a
    x ~= x >> 16; x *= 0x7feb352d
    x ~= x >> 15; x *= 0x846ca68b
    x ~= x >> 16
    return x
}
hash01 :: proc(a: u32) -> f32 { return f32(hash32(a) & 0xffffff) / f32(0x1000000) }

yaw_scale_matrix :: proc(pos: [3]f32, yaw: f32, s: [3]f32) -> linalg.Matrix4f32 {
    return ve.r3d_trs_matrix(ve.R3D_Trs{t = pos, r = ve.r3d_quat_axis_angle({0, 1, 0}, yaw), s = s})
}

// Props from the Godot bake (tools/bake_valley.gd): same positions/sizes,
// greybox boxes replaced by CC0 models.
load_props :: proc(g: ^Game) {
    data, err := os.read_entire_file_from_path(ASSETS + "/valley_props.csv", context.allocator)
    if err != nil { fmt.eprintln("templar_valley: no valley_props.csv"); os.exit(1) }
    defer delete(data)
    text := string(data)
    line_no := 0
    for line in strings.split_lines_iterator(&text) {
        line_no += 1
        if line_no == 1 || len(line) < 3 { continue }
        f := strings.split(line, ",", context.temp_allocator)
        if len(f) < 7 { continue }
        v: [6]f32
        for k in 0 ..< 6 { x, _ := strconv.parse_f32(f[k + 1]); v[k] = x }
        pos := [3]f32{v[0], v[1], v[2]}
        size := [3]f32{v[3], v[4], v[5]}
        id := u32(line_no) * 2654435761
        p: Prop
        p.kind = f[0][0]
        switch p.kind {
        case 't':
            forest := is_forest(&g.valley, pos.x, pos.z)
            list := forest || hash01(id) < 0.3 ? g.a_pine[:] : g.a_common[:]
            p.asset = list[int(hash32(id + 1)) % len(list)]
            a := g.assets[p.asset]
            hgt := a.bmax.y - a.bmin.y
            s := size.y / max(hgt, 0.01)
            pos.y = ve.r3d_hf_height(&g.hf, pos.x, pos.z) - 0.1
            p.mat = yaw_scale_matrix(pos, hash01(id + 2) * math.TAU, {s, s * (0.92 + 0.16 * hash01(id + 3)), s})
            p.radius = max(a.bmax.x - a.bmin.x, a.bmax.z - a.bmin.z) * s * 0.5 + hgt * s * 0.5
            p.center = pos + {0, hgt * s * 0.5, 0}
        case 'b':
            p.asset = g.a_house[int(hash32(id + 1)) % len(g.a_house)]
            a := g.assets[p.asset]
            fx, fz := a.bmax.x - a.bmin.x, a.bmax.z - a.bmin.z
            s := math.clamp(math.sqrt((size.x * size.z) / max(fx * fz, 0.01)), 0.5, 2.0)
            yaw := f32(int(hash32(id + 2)) % 4) * math.PI / 2
            // sit on the lowest corner so no side floats on a slope
            lo := max(f32)
            for c in 0 ..< 4 {
                cx := pos.x + (c & 1 != 0 ? 1 : -1) * fx * s * 0.5
                cz := pos.z + (c & 2 != 0 ? 1 : -1) * fz * s * 0.5
                lo = min(lo, ve.r3d_hf_height(&g.hf, cx, cz))
            }
            pos.y = lo - a.bmin.y * s - 0.05
            p.mat = yaw_scale_matrix(pos, yaw, {s, s, s})
            p.radius = linalg.length(a.bmax - a.bmin) * s * 0.5
            p.center = pos + {0, (a.bmax.y - a.bmin.y) * s * 0.5, 0}
        case 'c':
            p.asset = g.a_clutter[int(hash32(id + 1)) % len(g.a_clutter)]
            a := g.assets[p.asset]
            ext := max(a.bmax.x - a.bmin.x, a.bmax.y - a.bmin.y, a.bmax.z - a.bmin.z)
            s := 1.0 / max(ext, 0.01)
            pos.y = ve.r3d_hf_height(&g.hf, pos.x, pos.z) - a.bmin.y * s - 0.03
            p.mat = yaw_scale_matrix(pos, hash01(id + 2) * math.TAU, {s, s, s})
            p.radius = 0.9
            p.center = pos + {0, 0.5, 0}
        case:
            continue
        }
        append(&g.props, p)
    }
    fmt.printfln("templar_valley: %d props from the Godot bake", len(g.props))
    chapel_props(g)
    place_torches(g)
    place_decals(g)
}

splat_at :: proc(g: ^Game, x, z: f32) -> [4]f32 {
    i := clamp(int(x + HALF_EXTENT), 0, SPLAT_RES - 1)
    j := clamp(int(z + HALF_EXTENT), 0, SPLAT_RES - 1)
    o := (j * SPLAT_RES + i) * 4
    return {f32(g.splat[o]), f32(g.splat[o + 1]), f32(g.splat[o + 2]), f32(g.splat[o + 3])} / 255
}

// Grass and small bushes for one cell, deterministic.
grass_cell :: proc(g: ^Game, key: [2]i32) -> [dynamic]Prop {
    out: [dynamic]Prop
    step: f32 = 0.85
    n := int(GRASS_CELL / step)
    seed := u32(key.x) * 73856093 ~ u32(key.y) * 19349663
    for j in 0 ..< n {
        for i in 0 ..< n {
            id := seed + u32(j * n + i) * 2246822519
            x := f32(key.x) * GRASS_CELL + (f32(i) + hash01(id)) * step
            z := f32(key.y) * GRASS_CELL + (f32(j) + hash01(id + 1)) * step
            w := splat_at(g, x, z)
            green := w[GRASS] + w[FOREST]
            if green < 0.7 || w[DIRT] > 0.12 || w[ROCK] > 0.2 { continue }
            // clumps: low-frequency density so the meadow is patchy
            dens := 0.35 + 0.65 * math.clamp(ve.fnl_noise_2d(&g.valley.patch_noise, x * 7, z * 7) * 1.4 + 0.5, 0, 1)
            if hash01(id + 2) > dens * green { continue }
            p: Prop
            p.asset = g.a_grass[int(hash32(id + 4)) % len(g.a_grass)]
            target := 0.35 + 0.35 * hash01(id + 5)
            // realistic tier: ferns take some of the forest floor
            if len(g.a_fern) > 0 && w[FOREST] > 0.45 && hash01(id + 7) < 0.3 * w[FOREST] {
                p.asset = g.a_fern[int(hash32(id + 8)) % len(g.a_fern)]
                target = 0.45 + 0.4 * hash01(id + 5)
            }
            a := g.assets[p.asset]
            s := target / max(a.bmax.y - a.bmin.y, 0.01)
            y := ve.r3d_hf_height(&g.hf, x, z) - 0.02
            p.mat = yaw_scale_matrix({x, y, z}, hash01(id + 6) * math.TAU, {s, s, s})
            p.center = {x, y + target * 0.5, z}
            p.radius = max(a.bmax.x - a.bmin.x, a.bmax.z - a.bmin.z) * s * 0.5 + target * 0.5
            p.kind = 'g'
            append(&out, p)
        }
    }
    return out
}

update_grass :: proc(g: ^Game, focus: [3]f32) {
    r := GRASS_RANGE
    c0 := [2]i32{i32(math.floor((focus.x - r) / GRASS_CELL)), i32(math.floor((focus.z - r) / GRASS_CELL))}
    c1 := [2]i32{i32(math.floor((focus.x + r) / GRASS_CELL)), i32(math.floor((focus.z + r) / GRASS_CELL))}
    for cz in c0.y ..= c1.y {
        for cx in c0.x ..= c1.x {
            k := [2]i32{cx, cz}
            if k in g.grass_cells { continue }
            g.grass_cells[k] = grass_cell(g, k)
        }
    }
    // drop far cells
    drop: [dynamic][2]i32
    defer delete(drop)
    for k in g.grass_cells {
        if k.x < c0.x - 2 || k.x > c1.x + 2 || k.y < c0.y - 2 || k.y > c1.y + 2 { append(&drop, k) }
    }
    for k in drop {
        v := g.grass_cells[k]
        delete(v)
        delete_key(&g.grass_cells, k)
    }
}

game_init :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.use_vk { scene_vk_init(g, e) }
    if !g.use_vk {
    g.r = ve.gl3d_init(e.config.width, e.config.height)
    if g.r == nil { fmt.eprintln("templar_valley: gl3d_init failed"); os.exit(1) }
    apply_render_scale(g, e.config.width, e.config.height)
    if g.hiz_stats || g.gpu_cull { ve.gl3d_hiz_enable(g.r, true) }
    g.pbr_cull_stats = g.hiz_stats && g.gpu_cull
    fmt.printfln("templar_valley: GL renderer %s | %s", gl.GetString(gl.RENDERER), gl.GetString(gl.VERSION))
    ok: bool
    g.pbr, ok = ve.gl3d_pbr_init()
    if !ok { os.exit(1) }
    if !ve.gl3d_env_init(&g.env, ve.r3d_quality_settings(g.quality).shadow_res) { os.exit(1) }
    ve.gl3d_pbr_use_env(&g.pbr, &g.env)
    if !ve.gl3d_env_lights_supported() {
        maj, mnr := ve.gl3d_gl_version()
        fmt.eprintfln("templar_valley: OpenGL %d.%d, 4.3 paths off (--gl33 or an older driver): no clustered lights", maj, mnr)
    }
    // image-based lighting from the fetched sunrise HDRI (aligned to the look's sun)
    if !g.no_ibl && !g.headless {
        if !ve.gl3d_env_load_hdri(g.r, &g.env, HDRI_PATH, g.preset.sun_direction) {
            fmt.eprintln("templar_valley: no HDRI (tools/fetch_assets.py); analytic sky probe only")
        }
    }
    g.env.stagger.on = !g.no_stagger
    g.pbr.detail_normal = ve.r3d_quality_settings(g.quality).detail_normal
    g.pbr.parallax = g.no_model_pom ? 0 : ve.r3d_quality_settings(g.quality).parallax
    }
    if len(g.fixture_shots) > 0 {
        setup_lighting(g)
        g.cam = ve.R3D_Camera{fov_y = math.to_radians(CAMERA_FOV_DEG), near_z = 0.2, far_z = 3000}
        fx_scene_init(g)
        return
    }

    t0 := time.tick_now()
    valley_init(&g.valley)
    g.hf = build_heightfield(&g.valley)
    chapel_site(g)
    if !ve.r3d_terrain_init(&g.ter, &g.hf, 64, 80) { fmt.eprintln("terrain init failed"); os.exit(1) }
    if g.use_vk { scene_vk_terrain(g) } else if !ve.gl3d_terrain_init(&g.gter, &g.ter) { os.exit(1) }
    g.splat = build_splat(&g.valley, &g.hf)
    chapel_paint_splat(g)
    if g.use_vk {
        if !ve.vk3d_terrain_set_splat(g.vkr, &g.vk_ter, g.splat, SPLAT_RES, SPLAT_RES, {-HALF_EXTENT, -HALF_EXTENT}, {2 * HALF_EXTENT, 2 * HALF_EXTENT}) { os.exit(1) }
    } else {
        ve.gl3d_terrain_set_splat(&g.gter, g.splat, SPLAT_RES, SPLAT_RES, {-HALF_EXTENT, -HALF_EXTENT}, {2 * HALF_EXTENT, 2 * HALF_EXTENT})
    }
    fmt.printfln("templar_valley: terrain %dx%d @ %.0f m, %d chunks, %d LODs, splat %d^2 built in %.0f ms",
        HF_SIZE, HF_SIZE, HF_SPACING, len(g.ter.chunks), g.ter.lod_count, SPLAT_RES, time.duration_milliseconds(time.tick_since(t0)))

    // ground layers (Templar's slots: grass, rock, forest floor, dirt)
    {
        // 2k tier (fetch_assets.py --hq) on medium/high when packed and the
        // GL limit allows it; the 1k layers are the fallback
        HQ :: GENERATED + "/hq"
        hq_ok := os.exists(HQ + "/layer0_albedo.png") && os.exists(HQ + "/layer3_orm.png")
        avail := []int{1024, hq_ok && !g.ground_1k ? 2048 : 0}
        LW := ve.r3d_pick_texture_res(ve.r3d_quality_settings(g.quality).texture_res, (g.use_vk ? 16384 : ve.gl3d_max_texture_size()), avail)
        layer_dir := LW == 2048 ? HQ : GENERATED
        fmt.printfln("templar_valley: ground layers %d^2 (%s)", LW, LW == 2048 ? "2k tier" : "1k tier")
        albedo := make([]u8, LW * LW * 4 * 4); defer delete(albedo)
        normal := make([]u8, LW * LW * 4 * 4); defer delete(normal)
        orm := make([]u8, LW * LW * 4 * 4); defer delete(orm)
        for i in 0 ..< 4 {
            for kind, k in ([]string{"albedo", "normal", "orm"}) {
                path := fmt.tprintf("%s/layer%d_%s.png", layer_dir, i, kind)
                bytes, rerr := os.read_entire_file_from_path(path, context.allocator)
                if rerr != nil {
                    fmt.eprintln("templar_valley: missing", path)
                    fmt.eprintln("The assets are downloads, not part of the repo. From the engine root, once:")
                    fmt.eprintln(FETCH_COMMANDS)
                    os.exit(1)
                }
                px, w, h := ve.r3d_decode_rgba8(bytes)
                delete(bytes)
                if w != LW || h != LW { fmt.eprintln("bad layer size", path); os.exit(1) }
                dst := k == 0 ? albedo : (k == 1 ? normal : orm)
                copy(dst[i * LW * LW * 4:], px)
                delete(px)
            }
        }
        if g.bc_textures {
            // Phase 9: the ground layer arrays block-compressed too (baked under generated/tex)
            _ = os.make_directory_all(GENERATED + "/tex")
            ve.gl3d_tex_compression = true
            ve.gl3d_tex_cache_dir = GENERATED + "/tex"
            st0 := ve.gl3d_tex_stats
            ter_t0 := time.now()
            terrain_set_layers(g, albedo, normal, orm, LW)
            ve.gl3d_tex_compression = false
            st := ve.gl3d_tex_stats
            fmt.printfln("templar_valley: bc ground layers: %d compressed, %d loaded, %.1f MB -> %.1f MB in %.1f s",
                st.compressed - st0.compressed, st.loaded - st0.loaded, f64(st.bytes_raw - st0.bytes_raw) / 1048576,
                f64(st.bytes_bc - st0.bytes_bc) / 1048576, time.duration_seconds(time.since(ter_t0)))
            ve.gl3d_tex_stats = st0 // the models' line below counts the models only
        } else {
            terrain_set_layers(g, albedo, normal, orm, LW)
        }
        // Terrain3D samples at world_xz * uv_scale * 0.5 (its shader halves
        // the asset scale), so the effective repeat per metre is half.
        g.gter.uv_scale = UV_SCALES * 0.5
        g.gter.layer_tint = {{1.0, 1.02, 0.95, 1}, {0.95, 0.95, 0.95, 1}, {1.0, 1.0, 1.0, 1}, {1.0, 0.97, 0.93, 1}}
        g.gter.macro = 0.55
        g.gter.normal_strength = 1.35
        g.gter.detail_normal = ve.r3d_quality_settings(g.quality).detail_normal
        // parallax occlusion on the ground layers up close (high and epic)
        if !g.no_pom && (g.quality == .High || g.quality == .Epic) { g.gter.pom_depth = 0.06 }
        // rock (slot 1) takes the steep slopes, triplanar (roadmap Phase 1)
        if !g.no_cliffs { g.gter.cliff_layer = 2; g.gter.cliff_slope = {0.9, 0.8} } // 26-37 deg: the valley rarely goes steeper
    }

    // models
    if g.bc_textures {
        // Phase 9: BC7 / BC5 model textures, baked once under generated/tex
        _ = os.make_directory_all(GENERATED + "/tex")
        ve.gl3d_tex_compression = true
        ve.gl3d_tex_cache_dir = GENERATED + "/tex"
    }
    tex_t0 := time.now()
    g.real_chars = !g.headless && !g.toy_rider && os.exists(REAL_KNIGHT) && os.exists(REAL_HORSE)
    g.king = load_asset(g, "king", g.real_chars ? REAL_KNIGHT : FETCHED + "/king.glb")
    for f in g.mixamo { mixamo_import(&g.assets[g.king].model, f) }
    // Templar kit (helm, coif, surcoat cross) on the King's own skeleton;
    // render-only, so the headless fixtures keep the plain rig. The asset
    // bounds (rider scale) are taken before the gear is added.
    if !g.headless && !g.real_chars && !g.scene_on {
        ka := g.assets[g.king]
        if n := knight_gear_apply(&ka.model); n > 0 {
            ve.gl3d_model_destroy(&ka.gl)
            ka.gl = ve.gl3d_model_upload(&ka.model)
            knight_gear_hide(&ka.model, &ka.gl)
            fmt.printfln("templar_valley: templar kit on the rider (%d pieces)", n)
        }
    }
    g.horse = load_asset(g, "horse", g.real_chars ? REAL_HORSE : FETCHED + "/horse.glb")
    if !g.headless && !g.stylised && !g.real_chars && (g.quality != .Low || g.realistic) { horse_refine(g) }
    if g.real_chars {
        // authored LOD meshes, picked by screen size each frame (char_lods)
        ka, ha := g.assets[g.king], g.assets[g.horse]
        // the scan's metal map calls the coat 0.72 metal, so it shone like copper
        for &mt in ha.model.materials { if mt.name == "Akhal_Teke_Baked_Mat" { mt.metallic = 0 } }
        g.king_lods = ve.r3d_model_tag_authored_lods(&ka.model)
        g.horse_lods = ve.r3d_model_tag_authored_lods(&ha.model)
        g.king_radius = ve.r3d_model_lod_radius(&ka.model)
        g.horse_radius = ve.r3d_model_lod_radius(&ha.model)
        fmt.printfln("templar_valley: realistic rider (%d LODs) and horse (%d LODs)", g.king_lods, g.horse_lods)
    }
    if g.no_aniso {
        for id in ([]int{g.king, g.horse}) { for &mt in g.assets[id].model.materials { mt.anisotropy = 0 } }
    }
    // the realistic tier is the default when it has been fetched (render
    // only: the headless fixtures keep the kit they were tuned on)
    // on the medium and high tiers; low keeps the light kit unless asked
    if !g.stylised && !g.headless && g.quality != .Low && os.exists(real_path(REAL_PINES[0].file)) { g.realistic = true }
    if g.realistic && (g.headless || !os.exists(real_path(REAL_PINES[0].file))) {
        if !g.headless { fmt.eprintln("templar_valley: --realistic needs tools/fetch_assets.py --real; using the stylised kit") }
        g.realistic = false
    }
    if g.realistic {
        // Poly Haven scans/models (CC0, ASSETS.md): conifers and a broadleaf,
        // realistic clutter; crate and hay have no realistic CC0 match yet
        for r in REAL_PINES { append(&g.a_pine, load_asset(g, len(r.node) > 0 ? r.node : r.file, real_path(r.file), true, r.node, true)) }
        for r in REAL_BROADLEAF { append(&g.a_common, load_asset(g, len(r.node) > 0 ? r.node : r.file, real_path(r.file), true, r.node, true)) }
        for r in REAL_CLUTTER { append(&g.a_clutter, load_asset(g, len(r.node) > 0 ? r.node : r.file, real_path(r.file), true, r.node)) }
        for n in ([]string{"crate", "hay"}) { append(&g.a_clutter, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n), true)) }
        if os.exists(real_path(REAL_FERNS[0].file)) {
            for r in REAL_FERNS { append(&g.a_fern, load_asset(g, r.node, real_path(r.file), false, r.node)) }
        }
        // foliage: alpha-tested cards (blend would need sorting and casts no
        // shadow); trunks and branches stay opaque
        for list in ([][]int{g.a_pine[:], g.a_common[:], g.a_fern[:]}) {
            for ai in list {
                for &mt in g.assets[ai].model.materials {
                    if mt.alpha_mode == .Blend { mt.alpha_mode = .Mask; mt.alpha_cutoff = 0.5 }
                    if mt.alpha_mode == .Mask { mt.double_sided = true; mt.wrap = 0.4 }
                }
            }
        }
    } else {
        for n in ([]string{"pine_1", "pine_2"}) { append(&g.a_pine, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n), true, "", g.tree_imp)) }
        for n in ([]string{"common_tree_1", "common_tree_2"}) { append(&g.a_common, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n), true, "", g.tree_imp)) }
        for n in ([]string{"crate", "barrel", "hay", "rock_medium_1"}) { append(&g.a_clutter, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n), true)) }
    }
    for n in ([]string{"house_1", "house_2", "house_3"}) { append(&g.a_house, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n), true)) }
    // Realistic tier: the house kit is flat colours in a toy palette (teal
    // roofs, yellow plaster, orange timber). Re-colour it to measured-ish
    // linear albedos for lime plaster, weathered oak, limestone and aged
    // terracotta, all matte; the detail maps add the grain on top.
    if g.realistic {
        for ai in g.a_house {
            for &mt in g.assets[ai].model.materials {
                c: [3]f32; r: f32 = 0.88; ok := true
                switch mt.name {
                case "Plaster", "Beige": c = {0.35, 0.325, 0.275}; r = 0.92
                case "Wood":             c = {0.065, 0.048, 0.034}
                case "Wood_Light":       c = {0.12, 0.085, 0.058}
                case "Wood_Side":        c = {0.19, 0.15, 0.105}
                case "RoofTiles":        c = {0.18, 0.088, 0.058}; r = 0.8
                case "Stone":            c = {0.15, 0.142, 0.125}
                case "Stone_Dark":       c = {0.105, 0.10, 0.092}
                case "Stone_Light":      c = {0.24, 0.226, 0.20}
                case:                    ok = false
                }
                if ok { mt.base_color = {c.x, c.y, c.z, 1}; mt.roughness = r; mt.metallic = 0 }
            }
        }
    }
    for n in ([]string{"grass_common_short", "grass_wispy_short"}) { append(&g.a_grass, load_asset(g, n, fmt.tprintf("%s/%s.glb", FETCHED, n))) }
    if g.bc_textures {
        ve.gl3d_tex_compression = false
        st := ve.gl3d_tex_stats
        fmt.printfln("templar_valley: bc textures: %d compressed, %d loaded, %.1f MB -> %.1f MB (models loaded in %.1f s)",
            st.compressed, st.loaded, f64(st.bytes_raw) / 1048576, f64(st.bytes_bc) / 1048576, time.duration_seconds(time.since(tex_t0)))
    }
    // The kit's grass atlas is bright stylised yellow-green; pull it toward
    // the Poly Haven meadow so the blades sit in the photo ground.
    grass_tint: [4]f32 = g.realistic ? {0.5, 0.56, 0.36, 1} : {0.62, 0.74, 0.46, 1} // realistic: less neon at the sunlit tips
    for ai in g.a_grass { for &mt in g.assets[ai].model.materials { mt.base_color = grass_tint } }
    // Wind sway (vertex shader): trunk and crown share one bend so the leaves
    // stay on the branches; the grass tips move, the roots stay put.
    // (the realistic scans are modelled at true size, so their bend height
    // is in their own metres: firs 5-9 m, the broadleaf 3.4 m)
    for ai in g.a_pine { for &mt in g.assets[ai].model.materials { mt.wind = g.realistic ? 0.1 : 0.16; mt.wind_height = g.realistic ? 6 : 9 } }
    for ai in g.a_common { for &mt in g.assets[ai].model.materials { mt.wind = g.realistic ? 0.06 : 0.2; mt.wind_height = g.realistic ? 3 : 8 } }
    for ai in g.a_grass { for &mt in g.assets[ai].model.materials { mt.wind = 0.07; mt.wind_height = 0.6 } }
    for ai in g.a_fern { for &mt in g.assets[ai].model.materials { mt.wind = 0.05; mt.wind_height = 0.8 } }
    if g.no_wind { for &a in g.assets { for &mt in a.model.materials { mt.wind = 0 } } }
    // Authored detail maps (r3d_detail.odin) by material name on the static
    // kit: stone, plaster walls, timber, roof tiles, bark, hay. The rock keeps
    // its own texture, so its stone grit is lighter.
    if !g.no_detail_maps && g.pbr.detail_normal > 0 && !g.headless {
        if g.use_vk { ve.vk3d_pbr_detail_maps_init(g.vkr, &g.vkw.pbr) } else { ve.gl3d_pbr_detail_maps_init(&g.pbr) }
        statics := [?][]int{g.a_pine[:], g.a_common[:], g.a_house[:], g.a_clutter[:]}
        for list in statics {
            for ai in list {
                for &mt in g.assets[ai].model.materials {
                    mt.detail = ve.r3d_detail_for_name(mt.name)
                    if mt.detail == .None && mt.name == "Beige" { mt.detail = .Plaster } // house_2 walls
                    if mt.name == "Rocks" { mt.detail_strength = 0.5 }
                }
            }
        }
    }
    // Weathering layers (roadmap Phase 7g): moss on the roofs and sills,
    // splash dirt and damp up the walls from the ground; medium and up
    if !g.no_weather && !g.headless && g.quality != .Low {
        for ai in g.a_house {
            for &mt in g.assets[ai].model.materials { mt.weathering = 1; mt.weather_base = g.assets[ai].bmin.y }
        }
    }
    // Cloth and skin terms on the rider (wrap diffuse, grazing sheen, warm
    // wrap on skin); the metal stays plain GGX.
    for &mt in g.assets[g.king].model.materials {
        switch mt.name {
        case "Beige", "DarkBrown": mt.sheen = 0.6; mt.wrap = 0.35
        case "Skin":                        mt.wrap = 0.5; mt.subsurface = 1
        }
    }
    for a in g.assets { fmt.printfln("  asset %-20s bounds %v .. %v", a.name, a.bmin, a.bmax) }
    load_props(g)
    build_prop_grid(g)
    if g.fly_chapel && !flythrough_chapel_route(g) { fmt.eprintln("templar_valley: --fly-chapel needs the chapel (tools/gen_church.py)"); os.exit(1) }

    // rider (Quaternius King) and horse
    king := g.assets[g.king]
    g.king_scale = RIDER_HEIGHT / max(king.bmax.y - king.bmin.y, 0.01)
    // the realistic knight: his size comes from the frame the seat, stirrups and fixtures were tuned
    // on (1.9 m with the old plumed helmet), not from the bounds, which change with the helmet
    if g.real_chars { g.king_scale = RIDER_HEIGHT / KNIGHT_FRAME_HEIGHT }
    ve.r3d_model_pose_init(&g.king_pose, &king.model)
    g.clip_king_idle = ve.r3d_anim_find_clip(king.model.clips[:], "Idle")
    g.clip_king_walk = ve.r3d_anim_find_clip(king.model.clips[:], "Walk")
    g.clip_king_ride = g.real_chars ? ve.r3d_anim_find_clip(king.model.clips[:], "Ride") : -1
    ve.r3d_anim_player_init(&g.king_player, g.clip_king_idle)
    hips := ve.r3d_skeleton_find(&king.model.skeleton, "Hips")
    if hips >= 0 { g.king_hips = ve.r3d_mat4_transform_point(g.king_pose.global[hips], {0, 0, 0}) }
    horse := g.assets[g.horse]
    ve.r3d_model_pose_init(&g.horse_pose, &horse.model)
    g.horse_back_node = ve.r3d_skeleton_find(&horse.model.skeleton, "Back")
    back_y: f32 = horse.bmax.y * 0.6
    if g.horse_back_node >= 0 { back_y = ve.r3d_mat4_transform_point(g.horse_pose.global[g.horse_back_node], {0, 0, 0}).y }
    g.horse_scale = HORSE_BACK_HEIGHT / max(back_y, 0.01)
    if g.real_chars { g.horse_scale = 1 } // the realistic horse is authored in metres (withers about 1.6 m)
    g.clip_horse_idle = ve.r3d_anim_find_clip(horse.model.clips[:], "Idle")
    g.clip_horse_walk = ve.r3d_anim_find_clip(horse.model.clips[:], "Walk")
    g.clip_horse_gallop = ve.r3d_anim_find_clip(horse.model.clips[:], "Gallop")
    g.clip_horse_trot = g.real_chars ? ve.r3d_anim_find_clip(horse.model.clips[:], "Trot") : -1
    ve.r3d_anim_player_init(&g.horse_player, g.clip_horse_walk)
    if g.real_chars { hm_init(g); mm_init(g) }
    fmt.printfln("templar_valley: rider scale %.3f (hips %v), horse scale %.3f (back %.2f)", g.king_scale, g.king_hips, g.horse_scale, back_y)

    setup_lighting(g)
    if g.editor_link_port > 0 && !live_link_start(g, g.editor_link_port) { os.exit(2) }

    g.orbit = ve.r3d_orbit_camera_default()
    g.orbit.want_dist = 12
    g.orbit.want_pitch = math.to_radians(f32(30))
    g.fly = ve.r3d_fly_camera_default()
    g.cam = ve.R3D_Camera{fov_y = math.to_radians(CAMERA_FOV_DEG), near_z = 0.2, far_z = 3000}
    g.pos = {100, -562}
    g.mounted = true
    g.gait = 2
    g.follow = g.deterministic
    if g.onfoot_mode || g.bench_onfoot > 0 { onfoot_start(g) }
}

// Lighting, atmosphere, tonemap and grade all come from the selected look
// preset (src/core/look3d.odin); clear_day is the Godot-matched reference.
setup_lighting :: proc(g: ^Game) {
    if g.tonemap_override > 0 { g.preset.tonemap = i32(g.tonemap_override - 1) }
    if g.fixed_exposure && g.preset.auto_exposure.enabled {
        g.preset.auto_exposure.enabled = false
        g.preset.exposure = 0.78
    }
    if g.use_vk { scene_vk_look(g); return }
    ve.gl3d_look_apply(g.r, &g.env, g.preset, g.quality)
    if g.scene_on { scene_gl_post_off(g) }
    if g.no_atmo { g.env.settings.atmo_blend = 0 }
    if g.no_clouds { g.env.settings.cloud_coverage = 0 }
    if g.no_ssr { g.env.settings.ssr = 0 }
    g.env.ssr_linear = g.ssr_linear
    if g.no_gi { g.env.settings.gi = 0 }
}

apply_model_rotation :: proc(m: ^ve.R3D_Model, pose: ^ve.R3D_Model_Pose, joint: int, axis: [3]f32, angle: f32) {
    if joint < 0 { return }
    ve.r3d_pose_global(&m.skeleton, pose.local[:], pose.global[:])
    parent := m.skeleton.parents[joint]
    pq := ve.R3D_QUAT_IDENTITY
    if parent >= 0 { pq = ve.r3d_trs_from_matrix(pose.global[parent]).r }
    pinv := ve.R3D_Quat{-pq.x, -pq.y, -pq.z, pq.w}
    R := ve.r3d_quat_axis_angle(axis, angle)
    l := &pose.local[joint]
    l.r = ve.r3d_quat_normalize(ve.r3d_quat_mul(ve.r3d_quat_mul(pinv, R), ve.r3d_quat_mul(pq, l.r)))
}

// Seated riding pose over the sampled idle: thighs forward and apart, knees bent.
seat_pose :: proc(g: ^Game) {
    king := &g.assets[g.king].model
    sk := &king.skeleton
    for side in ([]string{"L", "R"}) {
        ul := ve.r3d_skeleton_find(sk, fmt.tprintf("UpperLeg.%s", side))
        ll := ve.r3d_skeleton_find(sk, fmt.tprintf("LowerLeg.%s", side))
        if ul < 0 || ll < 0 { continue }
        ve.r3d_pose_global(sk, g.king_pose.local[:], g.king_pose.global[:])
        x := ve.r3d_mat4_transform_point(g.king_pose.global[ul], {0, 0, 0}).x
        out: f32 = x > 0 ? 1 : -1
        apply_model_rotation(king, &g.king_pose, ul, {0, 0, 1}, out * math.to_radians(f32(24)))
        apply_model_rotation(king, &g.king_pose, ul, {1, 0, 0}, -math.to_radians(f32(72)))
        apply_model_rotation(king, &g.king_pose, ll, {1, 0, 0}, math.to_radians(f32(78)))
    }
    for side in ([]string{"L", "R"}) {
        ua := ve.r3d_skeleton_find(sk, fmt.tprintf("UpperArm.%s", side))
        la := ve.r3d_skeleton_find(sk, fmt.tprintf("LowerArm.%s", side))
        if ua < 0 || la < 0 { continue }
        apply_model_rotation(king, &g.king_pose, ua, {1, 0, 0}, -math.to_radians(f32(25)))
        apply_model_rotation(king, &g.king_pose, la, {1, 0, 0}, -math.to_radians(f32(45)))
    }
    ve.r3d_model_pose_finish(&g.king_pose, king)
}

// Authored LODs of the realistic rider and horse by projected size.
char_lods :: proc(g: ^Game, eye: [3]f32, hm, rm: linalg.Matrix4f32) {
    if !g.real_chars || g.no_lod { return }
    for c in ([2]struct{ a: ^Asset, m: linalg.Matrix4f32, r: f32, n: int, s: f32 }{
        {g.assets[g.horse], hm, g.horse_radius, g.horse_lods, g.horse_scale},
        {g.assets[g.king], rm, g.king_radius, g.king_lods, g.king_scale},
    }) {
        if c.n == 0 { continue }
        d := max(linalg.length(eye - [3]f32{c.m[3].x, c.m[3].y, c.m[3].z}), 0.1)
        defer c.a.vk.lod = c.a.gl.lod
        c.a.gl.lod = ve.r3d_lod_select(c.a.gl.lod, c.r * c.s / d, CHAR_LOD_SIZES[:], c.n)
    }
}

ground_pos :: proc(g: ^Game, xz: [2]f32) -> [3]f32 { return {xz.x, ve.r3d_hf_height(&g.hf, xz.x, xz.y), xz.y} }

horse_visible :: proc(g: ^Game) -> bool {
    if g.of.active && g.of.run.extra.ride.enabled {
        return g.of.run.extra.ride.keeper.horse != nil && g.of.run.extra.ride.ride.fade.alpha > 0.001
    }
    return g.mounted
}

horse_matrix :: proc(g: ^Game) -> linalg.Matrix4f32 {
    if g.of.active && g.of.run.extra.ride.enabled {
        if h := g.of.run.extra.ride.keeper.horse; h != nil {
            tilt, drop := hm_tilt(g)
            r := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({0, 1, 0}, h.yaw + math.PI), tilt)
            return ve.r3d_trs_matrix(ve.R3D_Trs{t = h.pos - {0, drop, 0}, r = r, s = {g.horse_scale, g.horse_scale, g.horse_scale}})
        }
    }
    // model faces +z; heading 0 = +x
    return yaw_scale_matrix(ground_pos(g, g.pos), math.PI / 2 - g.heading, {g.horse_scale, g.horse_scale, g.horse_scale})
}

// Rider root (feet) while mounted, in world space. Horizontally the knight's hips
// sit on the saddle point R3D_RIDE_SADDLE_LOCAL (the ride controller's saddle, same
// rest point as the Godot saddle bone), shifted by the hips' offset inside the King
// model so the hips, not the root, are centred on the saddle fore-aft and laterally.
// Vertically the seat follows the animated horse "Back" bone so the rider bobs with
// the horse's back. (The old seat was the Back bone minus 0.15 m, which put the
// knight on the rump, about 0.8 m behind the saddle.)
mounted_rider_feet :: proc(g: ^Game, hm: linalg.Matrix4f32) -> [3]f32 {
    if g.real_chars && g.horse_back_node >= 0 {
        // Realistic horse: the deepest point of its saddle is REAL_SEAT_FROM_BACK from the
        // animated "Back" joint (measured on the tack in the asset build), so the rider
        // rides the saddle through every gait.
        back_m := g.horse_pose.global[g.horse_back_node]
        seat_model := ve.r3d_mat4_transform_point(back_m, {0, 0, 0}) + REAL_SEAT_FROM_BACK
        root_model := ve.r3d_ride_rider_root_model(seat_model, seat_model.y, g.king_hips, g.king_scale, g.horse_scale)
        seat := ve.r3d_mat4_transform_point(hm, root_model)
        return seat - [3]f32{0, g.king_hips.y * g.king_scale - REAL_HIPS_ABOVE_SEAT, 0}
    }
    back := [3]f32{0, HORSE_BACK_HEIGHT / g.horse_scale, 0}
    if g.horse_back_node >= 0 { back = ve.r3d_mat4_transform_point(g.horse_pose.global[g.horse_back_node], {0, 0, 0}) }
    saddle := ve.r3d_ride_local_to_horse_model(ve.R3D_RIDE_SADDLE_LOCAL, g.horse_scale)
    seat_model := ve.r3d_ride_rider_root_model(saddle, back.y, g.king_hips, g.king_scale, g.horse_scale)
    seat := ve.r3d_mat4_transform_point(hm, seat_model)
    return seat - [3]f32{0, g.king_hips.y * g.king_scale - 0.12, 0}
}

rider_matrix :: proc(g: ^Game) -> linalg.Matrix4f32 {
    if g.hide_rider { return yaw_scale_matrix(ground_pos(g, g.pos) - {0, 50, 0}, 0, {1e-4, 1e-4, 1e-4}) } // --char-shots horse alone
    if g.of.active && g.of.run.extra.ride.enabled {
        ride := &g.of.run.extra.ride.ride
        if !g.mounted {
            feet := [3]f32{g.pos.x, g.feet_y, g.pos.y}
            return yaw_scale_matrix(feet, math.PI / 2 - g.heading, {g.king_scale, g.king_scale, g.king_scale})
        }
        if g.mmo.use_m { return g.mmo.m } // mount_motion.odin draws the climb
        target := mounted_rider_feet(g, horse_matrix(g))
        at := target
        if ride.state == .Mounting {
            u := clamp(ride.transition_s / max(ride.mount_s, 1e-3), 0, 1)
            at = ride.transition_from + (target - ride.transition_from) * (u * u * (3 - 2 * u))
        } else if ride.state == .Dismounting {
            u := clamp(ride.transition_s / max(ride.dismount_s, 1e-3), 0, 1)
            at = target + (ride.landing - target) * (u * u * (3 - 2 * u))
        }
        // the rider leans and pitches with the horse (lean into turns, slopes)
        tilt, _ := hm_tilt(g)
        r := ve.r3d_quat_mul(ve.r3d_quat_axis_angle({0, 1, 0}, ride.yaw + math.PI), tilt)
        return ve.r3d_trs_matrix(ve.R3D_Trs{t = at, r = r, s = {g.king_scale, g.king_scale, g.king_scale}})
    }
    hm := horse_matrix(g)
    if !g.mounted {
        feet := g.use_feet ? [3]f32{g.pos.x, g.feet_y, g.pos.y} : ground_pos(g, g.pos)
        return yaw_scale_matrix(feet, math.PI / 2 - g.heading, {g.king_scale, g.king_scale, g.king_scale})
    }
    pos := mounted_rider_feet(g, hm)
    return yaw_scale_matrix(pos, math.PI / 2 - g.heading, {g.king_scale, g.king_scale, g.king_scale})
}

step_sim :: proc(g: ^Game, dt: f32) {
    g.anim_t += dt
    speeds := [3]f32{0, 1.8, 4.0} // Templar gait speeds (halt, walk, trot)
    horse := &g.assets[g.horse].model
    clip := g.gait == 0 ? g.clip_horse_idle : g.clip_horse_walk
    rate: f32 = g.gait == 2 ? 1.7 : 1.0
    if g.gait == 2 && g.clip_horse_trot >= 0 { clip = g.clip_horse_trot; rate = 1 }
    // the realistic horse's Walk covers 0.57 m/s at rate 1 (short H2 stride): quicken it
    // toward the 1.8 m/s walk; some hoof slide remains (NOTES: open)
    if g.gait == 1 && g.real_chars { rate = 1.8 }
    if g.shot_horse_clip >= 0 { clip = g.shot_horse_clip; rate = 1 }
    ve.r3d_anim_play(&g.horse_player, horse.clips[:], clip, 0.3, true, rate)
    ve.r3d_anim_update(&g.horse_player, dt)
    ve.r3d_anim_evaluate(&g.horse_player, &horse.skeleton, horse.clips[:], g.horse_pose.local[:])
    ve.r3d_model_pose_finish(&g.horse_pose, horse)
    king := &g.assets[g.king].model
    kclip := g.mounted || g.gait == 0 ? g.clip_king_idle : g.clip_king_walk
    ride_clip := g.mounted && g.clip_king_ride >= 0 // the realistic knight has its own seated clip
    if ride_clip { kclip = g.clip_king_ride }
    if g.shot_king_clip >= 0 { kclip = g.shot_king_clip }
    ve.r3d_anim_play(&g.king_player, king.clips[:], kclip, 0.25)
    ve.r3d_anim_update(&g.king_player, dt)
    ve.r3d_anim_evaluate(&g.king_player, &king.skeleton, king.clips[:], g.king_pose.local[:])
    if g.mounted && !ride_clip { seat_pose(g) } else { ve.r3d_model_pose_finish(&g.king_pose, king) }
    if !g.follow {
        g.pos += [2]f32{math.cos(g.heading), math.sin(g.heading)} * speeds[g.gait] * dt
    }
}

// Godot FollowCamera pose: pivot over the target + boom at yaw/pitch/zoom.
// Village torches: front and back of every building, lit in the night look.
// The 256 nearest within 160 m go to the clustered lights each frame, with a
// two-sine flicker per torch (shots use the fixed wind clock).
TORCH_RANGE :: f32(160)
TORCH_MAX :: 256

place_torches :: proc(g: ^Game) {
    clear(&g.torches)
    for &p in g.props {
        if p.kind != 'b' { continue }
        a := g.assets[p.asset]
        for z in ([]f32{a.bmax.z + 0.25, a.bmin.z - 0.25}) { // front and back
            w := p.mat * linalg.Vector4f32{(a.bmin.x + a.bmax.x) * 0.5, a.bmin.y + (a.bmax.y - a.bmin.y) * 0.3, z, 1}
            append(&g.torches, [3]f32{w.x, w.y, w.z})
        }
    }
}

// Village decals (Phase 7c): rising damp or moss along the base of every
// building wall and a trodden mud patch outside the front and back doors.
DECAL_RANGE :: f32(110)

place_decals :: proc(g: ^Game) {
    clear(&g.decals)
    for &p, pi in g.props {
        if p.kind != 'b' { continue }
        a := g.assets[p.asset]
        corner := [4][2]f32{{a.bmin.x, a.bmin.z}, {a.bmax.x, a.bmin.z}, {a.bmax.x, a.bmax.z}, {a.bmin.x, a.bmax.z}}
        wc: [4][3]f32
        for c, k in corner {
            w := p.mat * linalg.Vector4f32{c.x, a.bmin.y, c.y, 1}
            wc[k] = {w.x, w.y, w.z}
        }
        h := u32(pi) * 2654435761
        for k in 0 ..< 4 {
            p0, p1 := wc[k], wc[(k + 1) % 4]
            d := p1 - p0
            l := math.sqrt(d.x * d.x + d.z * d.z)
            if l < 0.5 { continue }
            mid := (p0 + p1) * 0.5
            gy := ve.r3d_hf_height(&g.hf, mid.x, mid.z)
            kind: ve.R3D_Decal_Kind = ((h >> u32(k * 3)) & 3) == 0 ? .Moss : .Damp
            append(&g.decals, ve.R3D_Decal{
                center = {mid.x, max(gy, mid.y) + 0.35, mid.z}, half = {l * 0.5 + 0.2, 1.1, 1.8},
                yaw = math.atan2(-d.z, d.x), kind = kind, opacity = 0.85, seed = f32(pi % 97) * 0.37 + f32(k),
            })
        }
        // doors: front (+z) and back (-z) mid-wall, 1.3 m out
        for z, side in ([]f32{a.bmax.z + 1.3, a.bmin.z - 1.3}) {
            w := p.mat * linalg.Vector4f32{(a.bmin.x + a.bmax.x) * 0.5, a.bmin.y, z, 1}
            f := p.mat * linalg.Vector4f32{1, 0, 0, 0}
            gy := ve.r3d_hf_height(&g.hf, w.x, w.z)
            append(&g.decals, ve.R3D_Decal{
                center = {w.x, gy, w.z}, half = {1.9, 0.8, 1.6}, yaw = math.atan2(-f.z, f.x),
                kind = .Mud, opacity = 0.8, seed = f32(pi % 89) * 0.53 + f32(side) * 5,
            })
        }
    }
}

submit_decals :: proc(g: ^Game, r: ^ve.GL3D_Renderer, eye: [3]f32) {
    if g.no_decals || g.quality == .Low || len(g.decals) == 0 { return }
    near := make([dynamic]ve.R3D_Decal, 0, 256, context.temp_allocator)
    for d in g.decals {
        e := d.center - eye
        if e.x * e.x + e.z * e.z < DECAL_RANGE * DECAL_RANGE { append(&near, d) }
    }
    if g.use_vk { ve.vk3d_world_decals_submit(g.vkw, near[:]); return }
    ve.gl3d_decals_submit(r, near[:])
    ve.gl3d_decals_flush(r)
}

update_torches :: proc(g: ^Game, eye: [3]f32) {
    lights_clear(g)
    if !g.headless && g.bench_lights > 0 {
        // a ring of lights 6-40 m around the rider, 1.5 m up, all in range of the camera
        c := ground_pos(g, g.pos)
        for k in 0 ..< g.bench_lights {
            a := f32(k) * 2.39996
            rr := 6 + 34 * math.sqrt((f32(k) + 0.5) / f32(g.bench_lights))
            p := [3]f32{c.x + math.cos(a) * rr, 0, c.z + math.sin(a) * rr}
            p.y = ve.r3d_hf_height(&g.hf, p.x, p.z) + 1.5
            col := [3]f32{0.5 + 0.5 * math.sin(a), 0.5 + 0.5 * math.sin(a + 2.1), 0.5 + 0.5 * math.sin(a + 4.2)} * 3
            light_add(g, {position = p, radius = 12, color = col})
        }
    }
    if !g.headless { chapel_lights(g, eye) }
    if !g.headless { char_fill(g, eye) }
    if g.headless || g.preset.name != "templar_night" || len(g.torches) == 0 { return }
    Near :: struct { d2: f32, i: int }
    near := make([dynamic]Near, 0, 512, context.temp_allocator)
    for t, i in g.torches {
        d := t - eye
        d2 := linalg.dot(d, d)
        if d2 < TORCH_RANGE * TORCH_RANGE { append(&near, Near{d2, i}) }
    }
    slice.sort_by(near[:], proc(a, b: Near) -> bool { return a.d2 < b.d2 })
    tm := g.pbr.wind_time
    for n in near[:min(len(near), TORCH_MAX)] {
        fi := f32(n.i)
        f := 0.84 + 0.1 * math.sin(tm * 9.1 + fi * 1.7) + 0.06 * math.sin(tm * 23.3 + fi * 4.1)
        light_add(g, {position = g.torches[n.i], radius = 16, color = [3]f32{5.0, 2.3, 0.75} * f, cast_shadows = true})
    }
}

// Character fill (day looks): a soft spot from the camera's side onto each
// knight's chest, standing in for the light the sunlit ground and sky bounce
// back onto him. Without it a knight seen against the sun, or with the great
// helm's and pauldrons' shadow over the chest, reads grey-blue: the shaded
// white surcoat only had the sky ambient (no ground bounce on the high tier).
// The cone is narrow and short so it lights the knight, not the road around
// him. --no-char-fill turns it off (A/B).
CHAR_FILL_COLOR :: [3]f32{1.0, 0.92, 0.80} // warm, like sunlit earth
CHAR_FILL_STRENGTH :: f32(5) // the shaded chest of the white surcoat 0.19 -> ~0.34 grey level (sunlit skirt 0.5), the road under it +3 %
CHAR_FILL_DIST :: f32(2.2)   // metres from the chest toward the camera
CHAR_FILL_RISE :: f32(0.5)   // ... and above it
CHAR_FILL_RADIUS :: f32(4.5)

char_fill :: proc(g: ^Game, eye: [3]f32) {
    if g.no_char_fill || !g.real_chars || g.preset.name == "templar_night" { return }
    chests := make([dynamic][3]f32, 0, 2, context.temp_allocator)
    rm := rider_matrix(g)
    append(&chests, [3]f32{rm[3].x, rm[3].y, rm[3].z} + {0, 1.35, 0})
    if g.fd.on && g.fd.ready { append(&chests, g.fd.pos + {0, 1.35, 0}) }
    for c in chests {
        to := eye - c
        to.y = 0
        l := linalg.length(to)
        if l < 0.1 || l > 40 { continue }
        p := c + to / l * CHAR_FILL_DIST + {0, CHAR_FILL_RISE, 0}
        light_add(g, {position = p, radius = CHAR_FILL_RADIUS, color = CHAR_FILL_COLOR * (g.char_fill > 0 ? g.char_fill : CHAR_FILL_STRENGTH),
            spot_dir = linalg.normalize(c - p), spot_outer = 0.42, spot_inner = 0.22})
    }
}

// Cube shadows of the nearest torches (roadmap Phase 2c): props within the
// light's radius and the horse and rider, into each of the 6 faces.
draw_point_shadows :: proc(g: ^Game, eye: [3]f32) {
    n := ve.gl3d_env_point_shadows_pick(&g.env, eye)
    if n == 0 { return }
    hm := horse_matrix(g)
    rm := rider_matrix(g)
    if len(g.shadow_lists) != len(g.assets) * (LOD_MAX + 1) { resize(&g.shadow_lists, len(g.assets) * (LOD_MAX + 1)) }
    Caster :: struct { asset: int, lod: int, mat: linalg.Matrix4f32, center: [3]f32, radius: f32 }
    casters := make([dynamic]Caster, 0, 256, context.temp_allocator)
    for slot in 0 ..< n {
        _, lp, lr := ve.gl3d_env_point_shadow_face(&g.env, slot, 0)
        clear(&casters)
        for &cell in g.cells {
            if len(cell.props) == 0 || aabb_distance(lp, cell.bmin, cell.bmax) > lr { continue }
            for pi in cell.props {
                p := &g.props[pi]
                if linalg.length(p.center - lp) - p.radius > lr { continue }
                a := g.assets[p.asset]
                // one level coarser than the camera's (the scanned trees' full mesh x 6 faces is too much)
                lod := min(int(prop_lod(g, p, eye)) + 1, a.lods)
                append(&casters, Caster{p.asset, lod, p.mat, p.center, p.radius})
            }
        }
        chars := linalg.length(ground_pos(g, g.pos) - lp) < lr + 3
        for face in 0 ..< 6 {
            vp, _, _ := ve.gl3d_env_point_shadow_face(&g.env, slot, face)
            fr := ve.r3d_frustum_from_matrix(vp, true)
            for &l in g.shadow_lists { clear(&l) }
            for c in casters {
                if !ve.r3d_frustum_sphere(&fr, c.center, c.radius) { continue }
                append(&g.shadow_lists[c.asset * (LOD_MAX + 1) + c.lod], c.mat)
            }
            ve.gl3d_pbr_shadow_begin_vp(&g.pbr, vp)
            for ai in 0 ..< len(g.assets) {
                if ai == g.king || ai == g.horse { continue }
                a := g.assets[ai]
                for lev in 0 ..= a.lods {
                    if len(g.shadow_lists[ai * (LOD_MAX + 1) + lev]) == 0 { continue }
                    a.gl.lod = u8(lev)
                    ve.gl3d_pbr_draw_model_shadow_instanced(&g.pbr, &a.gl, &a.pose, g.shadow_lists[ai * (LOD_MAX + 1) + lev][:])
                }
                a.gl.lod = 0
            }
            if chars {
                if horse_visible(g) { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm) }
                ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.assets[g.king].gl, &g.king_pose, rm)
                if g.fd.on && g.fd.ready { ve.gl3d_pbr_draw_model_shadow(g.r, &g.pbr, &g.assets[g.king].gl, &g.fd.pose, fd_matrix(g)) }
            }
        }
    }
    ve.gl3d_env_shadow_end(g.r)
}

follow_camera :: proc(g: ^Game, s: ^Look_Shot) {
    pivot_h := s.mounted ? RIDING_PIVOT_HEIGHT : ONFOOT_PIVOT_HEIGHT
    base := ground_pos(g, g.pos)
    ahead := [3]f32{math.cos(g.heading), 0, math.sin(g.heading)} * s.ahead
    pivot := base + {0, pivot_h, 0} + ahead
    yaw := math.to_radians(s.yaw_deg)
    p := math.to_radians(s.pitch_deg)
    // boom_direction: Basis(UP, yaw) * (0, sin p, cos p)
    boom := [3]f32{math.cos(p) * math.sin(yaw), math.sin(p), math.cos(p) * math.cos(yaw)}
    g.cam.position = pivot + boom * s.zoom
    g.cam.pitch = -p
    // camera looks along -boom horizontally: (sin y, -cos y) == (-boom.x, -boom.z)
    g.cam.yaw = math.atan2(-boom.x, boom.z)
}

// --gpu-meshlets, --cluster-lod: the static props' meshlets, once.
props_build_meshlets :: proc(g: ^Game) {
    if g.gpu_meshlets && !g.meshlets_built {
        g.meshlets_built = true
        n := 0
        for ai in 0 ..< len(g.assets) {
            if ai == g.king || ai == g.horse { continue }
            n += g.use_vk ? ve.vk3d_model_build_meshlets(g.vkr, &g.assets[ai].vk, 0) : ve.gl3d_model_build_meshlets(&g.assets[ai].gl, 0)
        }
        multi := g.use_vk || ve.gl3d_cull_has_meshlets()
        fmt.printfln("templar_valley: meshlets: %d at LOD 0 (multi-draw %v)", n, multi)
        if g.cluster_lod && multi { cluster_lod_attach(g) }
    }
}

// --gpu-cull: every static batch (asset x LOD) culled in one GPU pass; the
// depth pre-pass and the colour pass then draw the survivors.
cull_static_props :: proc(g: ^Game) {
    props_build_meshlets(g)
    ve.gl3d_cull_begin(&g.pbr)
    for ai in 0 ..< len(g.assets) {
        a := g.assets[ai]
        for &h in a.cull_h { h = -1 }
        if ai == g.king || ai == g.horse { continue }
        for lev in 0 ..= a.lods {
            if lev == a.lods && a.oct.albedo != 0 { continue } // octahedral billboards draw their own way
            a.gl.lod = u8(lev)
            a.cull_h[lev] = ve.gl3d_cull_add(&g.pbr, &a.gl, &a.pose, asset_list(a, u8(lev))[:], g.gpu_meshlets && lev == 0)
        }
        a.gl.lod = 0
    }
    ve.gl3d_cull_run(g.r, &g.pbr)
}

// prepass: depth only. motion (inside gl3d_motion_foliage_begin): the wind
// motion of the swaying assets only.
draw_static_props :: proc(g: ^Game, prepass := false, motion := false) {
    for ai in 0 ..< len(g.assets) {
        if ai == g.king || ai == g.horse { continue }
        a := g.assets[ai]
        if motion && !asset_has_wind(a) { continue }
        for lev in 0 ..= a.lods {
            if lev == a.lods && a.oct.albedo != 0 {
                // the impostor level as octahedral billboards (not in the depth pre-pass)
                if !prepass { ve.gl3d_octimp_draw(g.r, &a.oct, &g.env, asset_list(a, u8(lev))[:]) }
                continue
            }
            a.gl.lod = u8(lev)
            if motion {
                // only the near instances: farther out the sway is well under
                // a pixel a frame and the static reprojection plus the TAA
                // clamp are enough
                clear(&g.motion_inst)
                eye := g.r.camera.position
                rad := linalg.length(a.bmax - a.bmin) * 0.5 // a big tree's crown reaches the camera from far
                for m in asset_list(a, u8(lev)) {
                    sc := linalg.length([3]f32{m[0].x, m[0].y, m[0].z})
                    if linalg.length([3]f32{m[3].x, m[3].y, m[3].z} - eye) - rad * sc < FOLIAGE_MOTION_RANGE { append(&g.motion_inst, m) }
                }
                if len(g.motion_inst) > 0 { ve.gl3d_pbr_draw_model_instanced(g.r, &g.pbr, &a.gl, &a.pose, g.motion_inst[:]) }
            } else if g.gpu_cull {
                ve.gl3d_pbr_draw_culled(g.r, &g.pbr, &a.gl, &a.pose, a.cull_h[lev])
            } else {
                ve.gl3d_pbr_draw_model_instanced(g.r, &g.pbr, &a.gl, &a.pose, asset_list(a, u8(lev))[:])
            }
        }
        a.gl.lod = 0
    }
}

FOLIAGE_MOTION_RANGE :: f32(10) // m: the instances whose wind motion the TAA pass gets (draw_static_props, motion)

asset_has_wind :: proc(a: ^Asset) -> bool {
    for mt in a.model.materials { if mt.wind > 0 { return true } }
    return false
}

// This frame's instances of every asset, per LOD level, for the camera.
gather_instances :: proc(g: ^Game, fr_in: ^ve.R3D_Frustum, eye: [3]f32) {
    fr := fr_in^
    // gather instances for the camera
    for a in g.assets {
        clear(&a.inst)
        for &l in a.inst_lod { clear(&l) }
    }
    g.stats = {}
    for &cell in g.cells {
        if len(cell.props) == 0 || aabb_distance(eye, cell.bmin, cell.bmax) > BUILDING_RANGE { continue }
        if !ve.r3d_frustum_aabb(&fr, cell.bmin, cell.bmax) { continue }
        for pi in cell.props {
            p := &g.props[pi]
            d := linalg.length(p.center - eye) - p.radius
            rng := p.kind == 't' ? TREE_RANGE : (p.kind == 'b' || p.kind == 'h' ? BUILDING_RANGE : CLUTTER_RANGE)
            if d > rng || !ve.r3d_frustum_sphere(&fr, p.center, p.radius) { continue }
            if g.of.active {
                if a := prop_alpha(g, int(pi)); a < 0.99 { append(&g.of.faded, Faded{pi, a}); continue }
            }
            append(asset_list(g.assets[p.asset], prop_lod(g, p, eye)), p.mat)
            if p.lod > 0 { g.stats.lod[p.lod - 1] += 1 }
            switch p.kind { case 't': g.stats.trees += 1; case 'b', 'h': g.stats.buildings += 1; case 'c': g.stats.clutter += 1 }
        }
    }
    for _, &cell in g.grass_cells {
        for &p in cell {
            if linalg.length(p.center - eye) > GRASS_RANGE + 10 || !ve.r3d_frustum_sphere(&fr, p.center, p.radius) { continue }
            append(&g.assets[p.asset].inst, p.mat)
            g.stats.grass += 1
        }
    }
}

// g.shadow_lists for one sun cascade: the props (and for the first cascade the
// grass) inside the light's frustum lf and within `reach` of the eye.
cascade_casters :: proc(g: ^Game, lf_in: ^ve.R3D_Frustum, reach: f32, c: int, eye: [3]f32) {
    lf := lf_in^
    for &l in g.shadow_lists { clear(&l) }
    for &cell in g.cells {
        if len(cell.props) == 0 || aabb_distance(eye, cell.bmin, cell.bmax) > reach { continue }
        if !ve.r3d_frustum_aabb(&lf, cell.bmin, cell.bmax) { continue }
        for pi in cell.props {
            p := &g.props[pi]
            if linalg.length(p.center - eye) - p.radius > reach { continue }
            if !ve.r3d_frustum_sphere(&lf, p.center, p.radius) { continue }
            append(&g.shadow_lists[p.asset * (LOD_MAX + 1) + int(prop_lod(g, p, eye))], p.mat)
        }
    }
    if c == 0 {
        for _, &cell in g.grass_cells {
            for &p in cell {
                if !ve.r3d_frustum_sphere(&lf, p.center, p.radius) { continue }
                append(&g.shadow_lists[p.asset * (LOD_MAX + 1)], p.mat)
            }
        }
    }
}

draw_world :: proc(g: ^Game) {
    g.pbr.cull.stats = g.pbr_cull_stats
    r := g.r
    cam := &g.cam
    aspect := f32(r.width) / f32(max(r.height, 1))
    vp := ve.r3d_camera_view_proj(cam, aspect, false)
    fr := ve.r3d_frustum_from_matrix(vp, true)
    prof_begin(&g.prof)
    focus := ground_pos(g, g.pos)
    update_grass(g, focus)
    // fixed wind phase for deterministic shots, wall clock otherwise
    g.pbr.wind_time = len(g.fly_dir) > 0 ? f32(g.frame) / FLY_HZ : (g.deterministic ? 1.7 : f32(SDL.GetTicks()) / 1000)
    clear(&g.of.faded)

    eye := cam.position
    gather_instances(g, &fr, eye)

    prof_mark(&g.prof, .Gather)
    update_torches(g, eye)
    if !g.no_point_shadows { draw_point_shadows(g, eye) } // picks the hero lights before the upload
    // shadows: cascades
    ve.gl3d_env_update(r, &g.env, cam)
    if chapel_irradiance(g, r, eye) { ve.gl3d_env_upload_uniforms(&g.env) } // a new bake: in this frame's Env block
    hm := horse_matrix(g)
    rm := rider_matrix(g)
    char_lods(g, eye, hm, rm)
    // the templar cloak is cut for the King; the realistic knight has its own plate and tassets
    if !g.real_chars { cloak_update_and_upload(g, rm, hm) }
    // grass interaction (roadmap Phase 8b): the horse and the rider push plants aside
    g.pbr.push = {}
    if !g.no_push {
        if horse_visible(g) { g.pbr.push[0] = {hm[3].x, hm[3].y, hm[3].z, 1.6} }
        g.pbr.push[1] = {rm[3].x, rm[3].y, rm[3].z, 0.7}
    }
    if len(g.shadow_lists) != len(g.assets) * (LOD_MAX + 1) { resize(&g.shadow_lists, len(g.assets) * (LOD_MAX + 1)) }
    prof_mark(&g.prof, .Shadow_Prep)
    for c in 0 ..< ve.R3D_CSM_CASCADES {
        if !ve.gl3d_env_cascade_due(&g.env, c) { continue } // staggered far cascade: last frame's map still matches
        lvp := g.env.csm.light_vp[c]
        lf := ve.r3d_frustum_from_matrix(lvp, true)
        ve.gl3d_env_shadow_begin(&g.env, c)
        ve.gl3d_terrain_draw_shadow(&g.gter, &g.ter, lvp, eye)
        ve.gl3d_pbr_shadow_begin_vp(&g.pbr, lvp)
        cascade_casters(g, &lf, g.env.csm.splits[c + 1] + 40, c, eye)
        for ai in 0 ..< len(g.assets) {
            if ai == g.king || ai == g.horse { continue }
            a := g.assets[ai]
            for lev in 0 ..= a.lods {
                a.gl.lod = u8(lev)
                ve.gl3d_pbr_draw_model_shadow_instanced(&g.pbr, &a.gl, &a.pose, g.shadow_lists[ai * (LOD_MAX + 1) + lev][:])
            }
            a.gl.lod = 0
        }
        if horse_visible(g) && (!g.of.active || g.of.run.extra.ride.ride.fade.alpha >= 0.999) {
            ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm)
        }
        ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.assets[g.king].gl, &g.king_pose, rm)
        if g.fd.on && g.fd.ready { ve.gl3d_pbr_draw_model_shadow(r, &g.pbr, &g.assets[g.king].gl, &g.fd.pose, fd_matrix(g)) }
        if !g.real_chars { cloak_draw_shadow(r, g) }
    }
    ve.gl3d_env_shadow_end(r)
    prof_mark(&g.prof, .Shadow)

    ve.r3d_terrain_update(&g.ter, eye, &fr)
    g.stats.chunks = g.ter.drawn
    prof_mark(&g.prof, .Terrain_Lod)
    ve.gl3d_set_camera(r, cam)
    ve.gl3d_begin_frame(r)
    ve.gl3d_env_draw_sky(r, &g.env)
    if g.gpu_cull { cull_static_props(g) }
    if !g.no_prepass && g.quality != .Low {
        // depth pre-pass of the props and grass: the terrain under them is
        // then rejected before shading (roadmap Phase 2b)
        ve.gl3d_pbr_depth_prepass_begin(&g.pbr)
        draw_static_props(g, prepass = true)
        ve.gl3d_pbr_depth_prepass_end(&g.pbr)
        prof_mark(&g.prof, .Prepass)
    }
    ve.gl3d_terrain_draw(r, &g.gter, &g.ter, &g.env)
    prof_mark(&g.prof, .Terrain)
    draw_static_props(g)
    submit_decals(g, r, r.camera.position)
    prof_mark(&g.prof, .Props)
    if horse_visible(g) {
        if g.of.active && g.of.run.extra.ride.ride.fade.alpha < 0.999 {
            draw_model_alpha(r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm, g.of.run.extra.ride.ride.fade.alpha)
        } else {
            ve.gl3d_pbr_draw_model(r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm)
        }
    }
    ve.gl3d_pbr_draw_model(r, &g.pbr, &g.assets[g.king].gl, &g.king_pose, rm)
    if g.fd.on && g.fd.ready { ve.gl3d_pbr_draw_model(r, &g.pbr, &g.assets[g.king].gl, &g.fd.pose, fd_matrix(g)) }
    if !g.real_chars { cloak_draw(r, g) }
    draw_faded_props(g)
    // TAA (high): per-object motion for the characters
    if !g.no_motion && ve.gl3d_motion_begin(r, &g.pbr) {
        if horse_visible(g) { ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm, &g.horse_motion) }
        ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.king].gl, &g.king_pose, rm, &g.king_motion)
        if g.fd.on && g.fd.ready { ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.king].gl, &g.fd.pose, fd_matrix(g), &g.fd.motion) }
        // grass and leaves: their wind sway between the frames
        if !g.no_foliage_motion && ve.gl3d_motion_foliage_begin(r, &g.pbr) {
            draw_static_props(g, motion = true)
            ve.gl3d_motion_foliage_end(r, &g.pbr)
        }
        ve.gl3d_motion_end(r)
    } else {
        ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.horse].gl, &g.horse_pose, hm, &g.horse_motion)
        ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.king].gl, &g.king_pose, rm, &g.king_motion)
        if g.fd.on && g.fd.ready { ve.gl3d_motion_draw(r, &g.pbr, &g.assets[g.king].gl, &g.fd.pose, fd_matrix(g), &g.fd.motion) }
    }
    prof_mark(&g.prof, .Characters)
    if g.hud { hud_build(g) } else if g.fd.on { fd_captions(g) } // foot combat: PARRY / RIPOSTE over the knights
    ve.gl3d_end_frame(r)
    prof_mark(&g.prof, .Post)
}

game_update :: proc(e: ^ve.Engine, dt: f64) {}

game_render :: proc(e: ^ve.Engine, _: ^SDL.Renderer) {
    g := cast(^Game)e.user_data
    live_link_poll(g)
    in_ := &e.input
    dt: f32 = 1.0 / 60
    if len(g.fixture_shots) > 0 {
        if !fixture_shots_run(g) { g.exit_code = 1 }
        e.running = false
        return
    }
    if len(g.onfoot_shots) > 0 {
        if !onfoot_shots_run(g) { g.exit_code = 1 }
        e.running = false
        return
    }
    if len(g.showcase) > 0 {
        if !showcase_run(g) { g.exit_code = 1 }
        e.running = false
        return
    }
    if len(g.leg_shots) > 0 {
        if !leg_shots_run(g) { g.exit_code = 1 }
        e.running = false
        return
    }
    if g.bench_onfoot > 0 {
        onfoot_bench(g)
        e.running = false
        return
    }
    if !g.deterministic {
        now := time.tick_now()._nsec
        if g.last_ns != 0 { dt = clamp(f32(now - g.last_ns) / 1e9, 0, 0.1) }
        g.last_ns = now
        if ve.input_is_key_pressed(in_, .ESCAPE) { e.running = false }
        // the debug fly camera and legacy gait keys belong to the orbit viewer;
        // on foot they would fight the follow camera and the controller
        if !g.of.active && ve.input_is_key_pressed(in_, .F) { g.use_fly = !g.use_fly
            if g.use_fly { g.fly.position = g.cam.position; g.fly.yaw = g.cam.yaw; g.fly.pitch = g.cam.pitch } }
        if !g.of.active { for k, i in ([]SDL.Scancode{.NUM1, .NUM2, .NUM3}) { if ve.input_is_key_pressed(in_, k) { g.gait = i } } }
        drag := in_.mouse_buttons[1] || in_.mouse_buttons[3]
        if g.use_fly {
            mv: [3]f32
            if ve.input_is_key_held(in_, .W) { mv.z += 1 }
            if ve.input_is_key_held(in_, .S) { mv.z -= 1 }
            if ve.input_is_key_held(in_, .D) { mv.x += 1 }
            if ve.input_is_key_held(in_, .A) { mv.x -= 1 }
            if ve.input_is_key_held(in_, .E) { mv.y += 1 }
            if ve.input_is_key_held(in_, .Q) { mv.y -= 1 }
            look := drag ? [2]f32{f32(in_.mouse_dx), f32(in_.mouse_dy)} : {}
            ve.r3d_fly_camera_update(&g.fly, mv, look, ve.input_is_key_held(in_, .LSHIFT), dt)
        } else {
            if drag { ve.r3d_orbit_camera_input(&g.orbit, f32(in_.mouse_dx) * 0.005, f32(in_.mouse_dy) * 0.004, 0) }
            if ve.input_is_key_held(in_, .Z) { ve.r3d_orbit_camera_input(&g.orbit, 0, 0, -10 * dt) }
            if ve.input_is_key_held(in_, .X) { ve.r3d_orbit_camera_input(&g.orbit, 0, 0, 10 * dt) }
        }
    }

    shot := -1
    if len(g.shots_dir) > 0 {
        shot = g.next_shot
        s := g.look_shots[shot]
        if s.chapel { s = chapel_shot(g, s) }
        if s.look != g.shot_look {
            if len(g.shot_look) == 0 { g.saved_preset = g.preset }
            if len(s.look) > 0 { g.preset, _ = ve.r3d_look_by_name(s.look) } else { g.preset = g.saved_preset }
            g.shot_look = s.look
            setup_lighting(g)
        }
        if !g.use_vk { ve.gl3d_exposure_reset(g.r) }
        g.pos = s.at
        g.heading = s.heading
        g.mounted = s.mounted
        g.gait = s.mounted ? 2 : 0
        g.follow = true
        g.hide_rider = s.no_rider
        g.shot_horse_clip = len(s.horse_clip) > 0 ? ve.r3d_anim_find_clip(g.assets[g.horse].model.clips[:], s.horse_clip) : -1
        g.shot_king_clip = len(s.king_clip) > 0 ? ve.r3d_anim_find_clip(g.assets[g.king].model.clips[:], s.king_clip) : -1
        // settle the animation at the shot's time
        ve.r3d_anim_player_destroy(&g.horse_player)
        ve.r3d_anim_player_destroy(&g.king_player)
        g.horse_player = {}; g.king_player = {}
        ve.r3d_anim_player_init(&g.horse_player, g.clip_horse_walk)
        ve.r3d_anim_player_init(&g.king_player, g.clip_king_idle)
        step_sim(g, s.t)
        follow_camera(g, &s)
        // the grass streams around the target; build it fully for the shot
        update_grass(g, ground_pos(g, g.pos))
    } else if len(g.fly_dir) > 0 {
        flythrough_step(g)
    } else if g.bench > 0 {
        // ride east along the spur road at trot speed
        t := f32(g.frame) / 60
        a := [2]f32{100, -562}
        b := [2]f32{240, -556}
        c := [2]f32{400, -532}
        d := t * 4.0
        l1 := linalg.length(b - a)
        if d < l1 { g.pos = a + (b - a) * (d / l1); g.heading = math.atan2(b.y - a.y, b.x - a.x) }
        else { u := math.min((d - l1) / linalg.length(c - b), 1); g.pos = b + (c - b) * u; g.heading = math.atan2(c.y - b.y, c.x - b.x) }
        g.mounted = true
        g.gait = 2
        step_sim(g, dt)
        ls := Look_Shot{mounted = true, yaw_deg = 0, pitch_deg = g.bench_pitch, zoom = 8, ahead = 1.5}
        follow_camera(g, &ls)
    } else if g.of.active {
        onfoot_interactive(g, dt)
    } else {
        g.follow = false
        step_sim(g, dt)
        g.orbit.target = ground_pos(g, g.pos) + {0, g.mounted ? RIDING_PIVOT_HEIGHT : ONFOOT_PIVOT_HEIGHT, 0}
        g.orbit.ground_y = ve.r3d_hf_height(&g.hf, g.cam.position.x, g.cam.position.z)
        ve.r3d_orbit_camera_update(&g.orbit, dt)
        if g.use_fly { ve.r3d_fly_camera_apply(&g.fly, &g.cam) } else { ve.r3d_orbit_camera_apply(&g.orbit, &g.cam) }
    }

    if g.cinematic || (shot >= 0 && g.look_shots[shot].cine) {
        c := CINE_LENS
        focus := ground_pos(g, g.pos) + {0, g.mounted ? RIDING_PIVOT_HEIGHT : ONFOOT_PIVOT_HEIGHT, 0}
        c.focus_distance = linalg.length(g.cam.position - focus)
        ve.gl3d_set_cinematic(g.r, c)
    } else if !g.use_vk && g.r.cine.settings.enabled {
        ve.gl3d_set_cinematic(g.r, {})
    }
    t0 := time.tick_now()
    if g.scene_on { if !scene_draw(g) { g.exit_code = 1 } } else if shot >= 0 { draw_world_settled(g) } else { draw_world(g) }
    if g.bench > 0 {
        append(&g.cpu_ms, time.duration_milliseconds(time.tick_since(t0)))
        gl.Finish()
        append(&g.frame_ms, time.duration_milliseconds(time.tick_since(t0)))
    }
    if g.bench > 0 && g.bench_shot > 0 && g.frame == g.bench_shot { save_ppm(g, g.bench_shot_path) }
    if len(g.fly_dir) > 0 && !flythrough_save(g) { e.running = false }
    g.frame += 1

    if shot >= 0 {
        path := fmt.tprintf("%s/%s.ppm", g.shots_dir, g.look_shots[shot].name)
        if g.scene_on { if !scene_save(g) { g.exit_code = 1 } } else { save_ppm(g, path) }
        if g.hiz_stats && !g.use_vk { hiz_report(g, g.look_shots[shot].name) }
        if g.pbr_cull_stats && !g.use_vk {
            fmt.printfln("templar_valley: %s gpu cull: %d of %d instances drawn (camera pass + depth pre-pass)", g.look_shots[shot].name, g.pbr.cull.survived, g.pbr.cull.submitted)
            if g.gpu_meshlets {
                fmt.printfln("templar_valley: %s gpu meshlets: %d draws (merged runs) for %d instance meshlets, %d triangles", g.look_shots[shot].name, g.pbr.cull.mesh_survived, g.pbr.cull.mesh_submitted, g.pbr.cull.mesh_tris)
            }
        }
        fmt.printfln("templar_valley: %s stats chunks=%d trees=%d buildings=%d clutter=%d grass=%d", g.look_shots[shot].name,
            g.stats.chunks, g.stats.trees, g.stats.buildings, g.stats.clutter, g.stats.grass)
        g.next_shot += 1
        if g.next_shot >= len(g.look_shots) { e.running = false }
    }
    if g.bench > 0 && g.frame >= g.bench {
        ms := g.frame_ms[bench_warmup(len(g.frame_ms)):] // skip warm-up
        sorted := slice.clone(ms, context.temp_allocator)
        slice.sort(sorted)
        sum: f64 = 0
        for v in ms { sum += v }
        csum: f64 = 0
        cms := g.cpu_ms[bench_warmup(len(g.cpu_ms)):]
        for v in cms { csum += v }
        pct :: proc(s: []f64, p: f64) -> f64 { return s[min(int(p * f64(len(s))), len(s) - 1)] }
        fmt.printfln("BENCH templar_valley %dx%d pitch=%.0f frames=%d avg_ms=%.2f cpu_submit_ms=%.2f p50=%.2f p95=%.2f p99=%.2f max=%.2f fps_avg=%.1f chunks=%d trees=%d buildings=%d grass=%d lod1=%d lod2=%d csm_skips=%d lights=%d",
            g.r.width, g.r.height, g.bench_pitch, len(ms), sum / f64(len(ms)), csum / f64(max(len(cms), 1)), pct(sorted, 0.5), pct(sorted, 0.95), pct(sorted, 0.99), sorted[len(sorted) - 1],
            1000.0 * f64(len(ms)) / sum, g.stats.chunks, g.stats.trees, g.stats.buildings, g.stats.grass, g.stats.lod[0], g.stats.lod[1], g.env.stagger.skipped, g.env.lights.culled)
        prof_print(&g.prof, "ride")
        e.running = false
    }
}

// Frames skipped as warm-up in the bench stats: 10, but never all of them
// (short runs such as --bench-onfoot 3 used to index an empty slice).
bench_warmup :: proc(n: int) -> int { return n > 10 ? 10 : 0 }

// Still captures: with TAA on, the history from the previous pose is useless
// (camera cut), so start it over and render the same pose for a full jitter
// cycle; without TAA this is a single draw_world.
TAA_SETTLE_FRAMES :: 8
draw_world_settled :: proc(g: ^Game) {
    if !g.r.taa { draw_world(g); return }
    ve.gl3d_taa_reset(g.r)
    for _ in 0 ..< TAA_SETTLE_FRAMES { draw_world(g) }
}

save_ppm :: proc(g: ^Game, path: string, quiet := false) {
    r := g.r
    ow32, oh32 := ve.gl3d_output_size(r)
    w, h := int(ow32), int(oh32)
    pixels := make([]u8, w * h * 4)
    defer delete(pixels)
    ve.gl3d_read_output(r, pixels) // the upscaled frame with --render-scale
    k := max(g.ssaa, 1)
    ow, oh := w / k, h / k
    sb := strings.builder_make()
    defer strings.builder_destroy(&sb)
    fmt.sbprintf(&sb, "P6\n%d %d\n255\n", ow, oh)
    out := make([dynamic]u8, 0, ow * oh * 3 + 32)
    defer delete(out)
    append(&out, ..transmute([]u8)strings.to_string(sb))
    for y in 0 ..< oh {
        for x in 0 ..< ow {
            acc: [3]int
            for dy in 0 ..< k {
                sy := h - 1 - (y * k + dy)
                for dx in 0 ..< k {
                    i := (sy * w + x * k + dx) * 4
                    acc += {int(pixels[i]), int(pixels[i + 1]), int(pixels[i + 2])}
                }
            }
            n := k * k
            append(&out, u8(acc[0] / n), u8(acc[1] / n), u8(acc[2] / n))
        }
    }
    if os.write_entire_file(path, out[:]) != nil { fmt.eprintln("templar_valley: cannot write", path); return }
    if !quiet { fmt.println("templar_valley: shot ->", path) }
}

save_png :: proc(g: ^Game, path: string) -> bool {
    r := g.r
    ow32, oh32 := ve.gl3d_output_size(r)
    w, h := int(ow32), int(oh32)
    pixels := make([]u8, w * h * 4)
    defer delete(pixels)
    ve.gl3d_read_output(r, pixels) // the upscaled frame with --render-scale
    k := max(g.ssaa, 1)
    ow, oh := w / k, h / k
    out := make([]u8, ow * oh * 4)
    defer delete(out)
    for y in 0 ..< oh {
        for x in 0 ..< ow {
            acc: [4]int
            for dy in 0 ..< k {
                sy := h - 1 - (y * k + dy)
                for dx in 0 ..< k {
                    i := (sy * w + x * k + dx) * 4
                    acc += {int(pixels[i]), int(pixels[i + 1]), int(pixels[i + 2]), int(pixels[i + 3])}
                }
            }
            n := k * k
            o := (y * ow + x) * 4
            out[o] = u8(acc[0] / n)
            out[o + 1] = u8(acc[1] / n)
            out[o + 2] = u8(acc[2] / n)
            out[o + 3] = u8(acc[3] / n)
        }
    }
    surface := SDL.CreateRGBSurfaceWithFormatFrom(raw_data(out), i32(ow), i32(oh), 32, i32(ow * 4), u32(SDL.PixelFormatEnum.RGBA32))
    if surface == nil { fmt.eprintln("templar_valley: cannot create PNG surface"); return false }
    defer SDL.FreeSurface(surface)
    cpath := strings.clone_to_cstring(path, context.temp_allocator)
    if IMG.SavePNG(surface, cpath) != 0 {
        fmt.eprintfln("templar_valley: cannot write %s: %s", path, IMG.GetError())
        return false
    }
    fmt.println("templar_valley: shot ->", path)
    return true
}

game_shutdown :: proc(e: ^ve.Engine) {
    g := cast(^Game)e.user_data
    if g.use_vk { scene_vk_shutdown(g); return }
    live_link_stop(g)
    onfoot_input_shutdown(g)
    ve.ui_destroy(&g.ui)
    if len(g.fixture_shots) > 0 {
        fx_scene_destroy(g)
        ve.gl3d_env_destroy(&g.env)
        ve.gl3d_pbr_destroy(&g.pbr)
        ve.gl3d_shutdown(g.r)
        return
    }
    if g.of.active { destroy_valley_onfoot(g) }
    cloak_destroy()
    rider_rag_destroy(g)
    for a in g.assets {
        ve.gl3d_octimp_destroy(&a.oct)
        ve.gl3d_model_destroy(&a.gl)
        ve.r3d_model_pose_destroy(&a.pose)
        ve.r3d_model_destroy(&a.model)
        delete(a.inst)
        for l in a.inst_lod { delete(l) }
        free(a)
    }
    for _, v in g.grass_cells { delete(v) }
    for &c in g.cells { delete(c.props) }
    delete(g.cells)
    for l in g.shadow_lists { delete(l) }
    delete(g.shadow_lists)
    delete(g.grass_cells)
    ve.r3d_model_pose_destroy(&g.king_pose)
    ve.r3d_model_pose_destroy(&g.horse_pose)
    ve.r3d_anim_player_destroy(&g.king_player)
    ve.r3d_anim_player_destroy(&g.horse_player)
    ve.gl3d_terrain_destroy(&g.gter)
    ve.r3d_terrain_destroy(&g.ter)
    ve.r3d_heightfield_destroy(&g.hf)
    delete(g.splat)
    valley_destroy(&g.valley)
    ve.gl3d_env_destroy(&g.env)
    ve.gl3d_pbr_destroy(&g.pbr)
    ve.gl3d_shutdown(g.r)
}

// --render-scale: render and composite at a fraction of the output size and
// upscale to it (Lanczos-2 + RCAS, gl3d_upscale.odin).
apply_render_scale :: proc(g: ^Game, out_w, out_h: i32) {
    if g.render_scale >= 1 || g.render_scale <= 0 { return }
    iw := max(i32(f32(out_w) * g.render_scale + 0.5), 1)
    ih := max(i32(f32(out_h) * g.render_scale + 0.5), 1)
    ve.gl3d_resize(g.r, iw, ih)
    ve.gl3d_set_upscale(g.r, out_w, out_h)
    if g.taau { ve.gl3d_set_upscale_temporal(g.r, true) }
}

game_handle_event :: proc(e: ^ve.Engine, event: ^SDL.Event) -> bool {
    g := cast(^Game)e.user_data
    if event.type == .WINDOWEVENT && event.window.event == .RESIZED && g.r != nil {
        w, h := event.window.data1, event.window.data2
        if w > 0 && h > 0 {
            // shot modes keep the requested render size (x ssaa) whatever the
            // compositor does to the window: the frame is presented into the
            // window and the shots read the internal frame
            if g.fixed_size {
                if !g.r.upscale.on { ve.gl3d_set_present(g.r, w, h) }
            } else if g.render_scale < 1 {
                apply_render_scale(g, w, h)
            } else {
                ve.gl3d_resize(g.r, w, h)
            }
        }
    }
    onfoot_controller_event(g, event)
    return true
}

main :: proc() {
    g := new(Game)
    g.look_shots = LOOK_SHOTS[:]
    g.shot_horse_clip, g.shot_king_clip = -1, -1
    g.ssaa = 1
    g.bench_pitch = 25
    g.preset = ve.r3d_look_templar_dusk()
    g.quality = .Medium
    g.bc_textures = true // BC7 / BC5 textures by default (--no-bc for RGBA8)
    g.taau = true        // temporal upscaling whenever render_scale < 1 (--no-taau for the spatial pass)
    width, height: i32 = 1280, 720
    fixture_route, csv_dir: string
    args := os.args
    empty_shot: string
    empty_vk: bool
    empty_mesh: bool
    empty_skin: bool
    empty_terrain: bool
    empty_post, empty_taa, empty_cine: bool
    empty_upscale: int
    empty_fog, empty_clouds, empty_ssr: bool
    for i := 1; i < len(args); i += 1 {
        switch {
        case args[i] == "--empty-frame" && i + 1 < len(args):
            i += 1; empty_shot = args[i]
        case args[i] == "--mesh-frame" && i + 1 < len(args):
            i += 1; empty_shot = args[i]; empty_mesh = true
        case args[i] == "--skin-frame" && i + 1 < len(args):
            i += 1; empty_shot = args[i]; empty_mesh = true; empty_skin = true
        case args[i] == "--terrain-frame" && i + 1 < len(args):
            i += 1; empty_shot = args[i]; empty_mesh = true; empty_terrain = true
        case args[i] == "--frame-post":
            empty_post = true
        case args[i] == "--frame-taa":
            empty_taa = true
        case args[i] == "--frame-fog":
            empty_fog = true
        case args[i] == "--frame-clouds":
            empty_clouds = true
        case args[i] == "--frame-ssr":
            empty_ssr = true
        case args[i] == "--frame-cine":
            empty_cine = true
        case args[i] == "--frame-upscale" && i + 1 < len(args):
            empty_upscale = args[i + 1] == "temporal" ? 2 : 1
            i += 1
        case args[i] == "--backend" && i + 1 < len(args):
            i += 1
            if args[i] != "gl" && args[i] != "vk" {
                fmt.eprintfln("templar_valley: unknown backend %q (gl | vk)", args[i])
                os.exit(2)
            }
            empty_vk = args[i] == "vk"
        case args[i] == "--scene-frame" && i + 2 < len(args):
            g.scene_name, g.scene_path = args[i + 1], args[i + 2]; i += 2; g.shots_dir = "."
        case args[i] == "--scene-post": // with --scene-frame: the look's post passes and TAA on
            g.scene_post = true
        case args[i] == "--rt-shadows": // the sun's shadows traced, on a Vulkan device with ray queries
            g.rt_shadows = true
        case args[i] == "--rt-reflections": // likewise, the reflections the screen cannot show
            g.rt_reflections = true
        case args[i] == "--rt-gi-check": // the GPU's bounce light against the CPU tracer (gi_check.odin)
            os.exit(gi_check_run(g.preset))
        case args[i] == "--rt-gi": // likewise, the light that bounces off the scene
            g.rt_gi = true
        case args[i] == "--wet": // --scene-frame after rain: puddles to reflect in
            g.wet = true
        case args[i] == "--rt-check": // --scene-frame on Vulkan: camera rays against the drawn depth
            g.rt_check = true
        case args[i] == "--gpu-time": // with --scene-bench on Vulkan: GPU time per pass
            g.scene_gpu_time = true
        case args[i] == "--scene-bench" && i + 1 < len(args):
            i += 1; g.scene_bench, _ = strconv.parse_int(args[i])
        case args[i] == "--shots" && i + 1 < len(args):
            i += 1; g.shots_dir = args[i]; g.deterministic = true
        case args[i] == "--char-shots" && i + 1 < len(args):
            i += 1; g.shots_dir = args[i]; g.deterministic = true; g.look_shots = CHAR_SHOTS[:]
        case args[i] == "--flythrough" && i + 1 < len(args):
            i += 1; g.fly_dir = args[i]; g.deterministic = true
        case args[i] == "--fly-chapel":
            g.fly_chapel = true
        case args[i] == "--bench" && i + 1 < len(args):
            i += 1; g.bench, _ = strconv.parse_int(args[i]); g.deterministic = true
        case args[i] == "--bench-shot" && i + 2 < len(args):
            g.bench_shot, _ = strconv.parse_int(args[i + 1]); g.bench_shot_path = args[i + 2]; i += 2
        case args[i] == "--no-lod":
            g.no_lod = true
        case args[i] == "--mixamo" && i + 1 < len(args):
            i += 1; append(&g.mixamo, args[i])
        case args[i] == "--editor-link" && i + 1 < len(args):
            i += 1; g.editor_link_port, _ = strconv.parse_int(args[i])
        case args[i] == "--no-stagger":
            g.no_stagger = true
        case args[i] == "--no-wind":
            g.no_wind = true
        case args[i] == "--ground-1k":
            g.ground_1k = true
        case args[i] == "--play-telemetry":
            g.play_telemetry = true
        case args[i] == "--realistic":
            g.realistic = true
        case args[i] == "--stylised":
            g.stylised = true
        case args[i] == "--toy-rider":
            g.toy_rider = true
        case args[i] == "--hud":
            g.hud = true
        case args[i] == "--no-char-fill":
            g.no_char_fill = true
        case args[i] == "--char-fill" && i + 1 < len(args):
            i += 1; g.char_fill, _ = strconv.parse_f32(args[i]) // fill strength (A/B; default CHAR_FILL_STRENGTH)
        case args[i] == "--duel":
            g.duel_flag = true; g.onfoot_mode = true
        case args[i] == "--duel-seed" && i + 1 < len(args):
            i += 1; n, _ := strconv.parse_int(args[i]); g.duel_seed = u64(max(n, 0)) // --showcase duel: the player fencer's seed (0: SD_SEED)
        case args[i] == "--no-detail-maps":
            g.no_detail_maps = true
        case args[i] == "--tonemap" && i + 1 < len(args):
            i += 1
            switch args[i] {
            case "exp": g.tonemap_override = 1
            case "aces": g.tonemap_override = 2
            case "agx": g.tonemap_override = 3
            case "agx-punchy": g.tonemap_override = 4
            case:
                fmt.eprintfln("templar_valley: unknown tonemap %q (exp, aces, agx, agx-punchy)", args[i])
                os.exit(2)
            }
        case args[i] == "--bench-lights" && i + 1 < len(args):
            i += 1; g.bench_lights, _ = strconv.parse_int(args[i])
        case args[i] == "--no-point-shadows":
            g.no_point_shadows = true
        case args[i] == "--no-prepass":
            g.no_prepass = true
        case args[i] == "--gl33":
            g.gl33 = true
        case args[i] == "--no-cliffs":
            g.no_cliffs = true
        case args[i] == "--no-ibl":
            g.no_ibl = true
        case args[i] == "--no-atmo":
            g.no_atmo = true
        case args[i] == "--no-clouds":
            g.no_clouds = true
        case args[i] == "--ssr-linear":
            g.ssr_linear = true
        case args[i] == "--no-ssr":
            g.no_ssr = true
        case args[i] == "--no-gi":
            g.no_gi = true
        case args[i] == "--cinematic":
            g.cinematic = true
        case args[i] == "--gpu-cull":
            g.gpu_cull = true
        case args[i] == "--gpu-meshlets":
            g.gpu_cull = true
            g.gpu_meshlets = true
        case args[i] == "--bc": // the default since BC went on by default; kept so old commands still work
            g.bc_textures = true
        case args[i] == "--no-bc":
            g.bc_textures = false
        case args[i] == "--cluster-lod":
            g.gpu_cull = true
            g.gpu_meshlets = true
            g.cluster_lod = true
        case args[i] == "--hiz-stats":
            g.hiz_stats = true
        case args[i] == "--tree-impostors":
            g.tree_imp = true
        case args[i] == "--oct-impostors":
            g.oct_imp = true
        case args[i] == "--no-push":
            g.no_push = true
        case args[i] == "--no-weather":
            g.no_weather = true
        case args[i] == "--no-aniso":
            g.no_aniso = true
        case args[i] == "--no-decals":
            g.no_decals = true
        case args[i] == "--no-church":
            g.no_church = true
        case args[i] == "--no-skyvis":
            g.no_skyvis = true
        case args[i] == "--no-bounce":
            g.no_bounce = true
        case args[i] == "--no-refprobe":
            g.no_refprobe = true
        case args[i] == "--no-pom":
            g.no_pom = true
        case args[i] == "--no-model-pom":
            g.no_model_pom = true
        case args[i] == "--render-scale" && i + 1 < len(args):
            i += 1
            v, _ := strconv.parse_f32(args[i])
            g.render_scale = clamp(v, 0.25, 1)
        case args[i] == "--taau": // the default; kept so old commands still work
            g.taau = true
        case args[i] == "--no-taau":
            g.taau = false
        case args[i] == "--upscale" && i + 1 < len(args):
            i += 1
            switch args[i] {
            case "quality": g.render_scale = ve.R3D_UPSCALE_QUALITY
            case "balanced": g.render_scale = ve.R3D_UPSCALE_BALANCED
            case "performance": g.render_scale = ve.R3D_UPSCALE_PERFORMANCE
            case: fmt.eprintln("templar_valley: --upscale quality | balanced | performance"); os.exit(2)
            }
        case args[i] == "--fixed-exposure":
            g.fixed_exposure = true
        case args[i] == "--no-motion":
            g.no_motion = true
        case args[i] == "--no-foliage-motion":
            g.no_foliage_motion = true
        case args[i] == "--profile":
            g.prof.on = true
        case args[i] == "--profile-cpu":
            g.prof.on = true; g.prof.cpu = true
        case args[i] == "--bench-pitch" && i + 1 < len(args):
            i += 1; g.bench_pitch, _ = strconv.parse_f32(args[i])
        case args[i] == "--fixture" && i + 1 < len(args):
            i += 1; fixture_route = args[i]
        case args[i] == "--csv" && i + 1 < len(args):
            i += 1; csv_dir = args[i]
        case args[i] == "--fixture-shots" && i + 1 < len(args):
            i += 1; g.fixture_shots = args[i]; g.deterministic = true
        case args[i] == "--onfoot":
            g.onfoot_mode = true
        case args[i] == "--onfoot-shots" && i + 1 < len(args):
            i += 1; g.onfoot_shots = args[i]; g.onfoot_mode = true; g.deterministic = true
        case args[i] == "--showcase" && i + 2 < len(args):
            g.showcase, g.showcase_dir = args[i + 1], args[i + 2]; i += 2; g.onfoot_mode = true; g.deterministic = true
        case args[i] == "--showcase-every" && i + 1 < len(args):
            g.showcase_every, _ = strconv.parse_int(args[i + 1]); i += 1
        case args[i] == "--fade-blend":
            fade_mode = .Blend
        case args[i] == "--leg-shots" && i + 1 < len(args):
            i += 1; g.leg_shots = args[i]; g.onfoot_mode = true; g.deterministic = true
        case args[i] == "--bench-onfoot" && i + 1 < len(args):
            i += 1; g.bench_onfoot, _ = strconv.parse_int(args[i]); g.deterministic = true
        case args[i] == "--look" && i + 1 < len(args):
            i += 1
            ok: bool
            if g.preset, ok = ve.r3d_look_by_name(args[i]); !ok {
                fmt.eprintfln("templar_valley: unknown look %q (have %v)", args[i], ve.R3D_LOOK_NAMES)
                os.exit(2)
            }
        case args[i] == "--quality" && i + 1 < len(args):
            i += 1
            ok: bool
            if g.quality, ok = ve.r3d_quality_from_name(args[i]); !ok {
                fmt.eprintfln("templar_valley: unknown quality %q (low | medium | high)", args[i])
                os.exit(2)
            }
        case args[i] == "--controls" && i + 1 < len(args):
            i += 1; g.controls_path = args[i]
        case args[i] == "--ssaa" && i + 1 < len(args):
            i += 1; g.ssaa, _ = strconv.parse_int(args[i]); g.ssaa = clamp(g.ssaa, 1, 4)
        case args[i] == "--size" && i + 1 < len(args):
            i += 1
            parts := strings.split(args[i], "x", context.temp_allocator)
            if len(parts) == 2 {
                w, _ := strconv.parse_int(parts[0]); h, _ := strconv.parse_int(parts[1])
                width, height = i32(w), i32(h)
            }
        }
    }
    if len(fixture_route) > 0 { os.exit(run_fixture_headless(g, fixture_route, csv_dir)) }
    if len(g.fly_dir) > 0 { os.make_directory(g.fly_dir) }
    if len(g.shots_dir) > 0 { os.make_directory(g.shots_dir) }
    else if len(g.fixture_shots) > 0 { os.make_directory(g.fixture_shots) }
    else if len(g.onfoot_shots) > 0 { os.make_directory(g.onfoot_shots) }
    else if len(g.leg_shots) > 0 { os.make_directory(g.leg_shots) }
    else { g.ssaa = 1 }
    if len(g.scene_name) > 0 { scene_setup(g, empty_vk) }
    g.fixed_size = len(g.shots_dir) > 0 || len(g.fly_dir) > 0 || len(g.fixture_shots) > 0 || len(g.onfoot_shots) > 0 || len(g.leg_shots) > 0
    width *= i32(g.ssaa)
    height *= i32(g.ssaa)
    if len(empty_shot) > 0 {
        os.exit(empty_frame_run(empty_vk, g.preset, g.quality, width, height, empty_shot, empty_mesh, empty_skin, empty_terrain, empty_post, empty_taa, empty_cine, empty_upscale, empty_fog, empty_clouds, empty_ssr))
    } else if empty_vk && len(g.scene_name) == 0 {
        fmt.eprintln("templar_valley: --backend vk draws only --empty-frame and --mesh-frame so far (docs/VULKAN-PORT.md)")
        os.exit(2)
    }
    config := ve.EngineConfig{
        title = "templar_valley — Void Engine 3D-4 (terrain, animation, riding)",
        width = width, height = height,
        target_fps = g.deterministic ? 1000.0 : 240.0,
        enable_hot_reload = false,
        asset_path = "assets",
        app_id = "voidengine-templar-valley",
        use_opengl = !g.use_vk,
        use_vulkan = g.use_vk,
        gl_prefer_46 = !g.gl33, // clustered lights; 3.3 fallback
        gl_vsync = g.deterministic ? 0 : 1,
    }
    e := ve.engine_init(config)
    defer ve.engine_shutdown(e)
    g.e = e
    e.user_data = g
    e.game_api = ve.GameAPI{
        init = game_init, update = game_update, render = game_render,
        shutdown = game_shutdown, handle_event = game_handle_event,
    }
    ve.engine_run(e)
    if g.exit_code != 0 { os.exit(g.exit_code) }
}

// --hud: tier, look, quality and frame time, drawn with the engine UI over the
// composited frame (so --shots include it).
hud_build :: proc(g: ^Game) {
    if g.ui.theme.widget_h == 0 {
        th := ve.UI_THEME_DEFAULT
        th.panel = {12, 14, 18, 170}
        ve.ui_init(&g.ui, th)
    }
    now := time.tick_now()
    if g.hud_tick != {} {
        ms := time.duration_milliseconds(time.tick_diff(g.hud_tick, now))
        g.hud_ms = g.hud_ms == 0 ? ms : g.hud_ms * 0.9 + ms * 0.1
    }
    g.hud_tick = now
    ve.ui_begin(&g.ui, {}, 16, 16, 420)
    ve.ui_label(&g.ui, "VoidEngine - templar_valley")
    ve.ui_label(&g.ui, fmt.tprintf("look %s  quality %v", g.preset.name, g.quality))
    ve.ui_label(&g.ui, fmt.tprintf("tier %s", g.realistic ? "realistic" : "stylised"))
    ve.ui_label(&g.ui, g.hud_ms > 0 ? fmt.tprintf("frame %.1f ms (%.0f fps)", g.hud_ms, 1000 / g.hud_ms) : "frame -")
    g.r.ui_cmds = ve.ui_end(&g.ui)
}
