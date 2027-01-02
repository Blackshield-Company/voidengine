package beacon_isle

// The simulation, without the renderer: a voxel island (voxel.odin) streamed
// in columns round the player, generated from the seed on the streamer's
// workers; the hero on the capsule controller (kcc3d) standing on the blocks
// through the collision world's triangle source; digging (hold, as long as
// the block's hardness) and placing on the face under the crosshair (the DDA
// ray cast vox_raycast); a day that ends in a cold night (env_time's clock).
//
// Rule: raise a beacon. Dig crystal out of the ground (it lies in clusters a
// few blocks under the grass) and place one at height BEACON_Y or above: the
// beacon lights and you win. Placed crystals are lamps: at night the cold
// takes health unless a lamp is near. Magma lies deep under some ground: it
// burns. Lose when health runs out.
//
// sim_step is the only thing that changes the world: fixed steps, the same
// input gives the same island, run after run.

import "core:math"
import "core:math/linalg"
import ve "voidengine:core"

STEP :: f32(1.0 / 60)
HOUR_S :: f32(10)        // real seconds per game hour
START_HOUR :: f32(7.5)
NIGHT_FROM :: f32(20)    // the cold from 20:00 ...
NIGHT_TO :: f32(5)       // ... to 05:00
BEACON_Y :: i32(30)      // a crystal placed at this block height or above lights the beacon
REACH :: f32(5)
LAMP_R :: f32(6)
COLD_DPS :: f32(2)
MAGMA_DPS :: f32(40)
SEA :: f32(11)           // the sea's surface (local y)
ISLAND_R :: f32(62)
HP_MAX :: f32(100)

Block :: enum u8 { Air, Grass, Dirt, Stone, Sand, Wood, Leaves, Crystal, Magma, Bedrock, Lamp, Beacon }

BLOCKS := [Block]ve.Vox_Block{
    .Air     = {name = "air"},
    .Grass   = {name = "grass", color = {0.30, 0.52, 0.20}, roughness = 0.9, solid = true, hardness = 0.35, surface = 1 + int(ve.R3D_Surface_Kind.Ground)},
    .Dirt    = {name = "dirt", color = {0.40, 0.27, 0.16}, roughness = 0.95, solid = true, hardness = 0.35},
    .Stone   = {name = "stone", color = {0.50, 0.50, 0.52}, roughness = 0.85, solid = true, hardness = 0.8, surface = 1 + int(ve.R3D_Surface_Kind.Rock)},
    .Sand    = {name = "sand", color = {0.80, 0.72, 0.50}, roughness = 0.95, solid = true, hardness = 0.25},
    .Wood    = {name = "wood", color = {0.45, 0.32, 0.18}, roughness = 0.8, solid = true, hardness = 0.6, surface = 1 + int(ve.R3D_Surface_Kind.Planks)},
    .Leaves  = {name = "leaves", color = {0.10, 0.30, 0.08}, roughness = 0.9, solid = true, hardness = 0.15},
    .Crystal = {name = "crystal", color = {0.45, 0.85, 1.0}, roughness = 0.2, solid = true, hardness = 1.0, emissive = {0.6, 1.6, 2.4}},
    .Magma   = {name = "magma", color = {0.9, 0.3, 0.05}, roughness = 0.6, solid = true, hardness = 99, emissive = {3.5, 0.9, 0.1}},
    .Bedrock = {name = "bedrock", color = {0.12, 0.12, 0.14}, roughness = 0.9, solid = true, hardness = 999},
    .Lamp    = {name = "lamp", color = {1.0, 0.9, 0.6}, roughness = 0.3, solid = true, hardness = 0.3, emissive = {4, 3.2, 1.6}},
    .Beacon  = {name = "beacon", color = {1.0, 1.0, 1.0}, roughness = 0.2, solid = true, hardness = 999, emissive = {6, 9, 12}},
}

// What digging a block gives (a placed lamp gives its crystal back).
DROP := [Block]Block{.Air = .Air, .Grass = .Dirt, .Dirt = .Dirt, .Stone = .Stone, .Sand = .Sand, .Wood = .Wood, .Leaves = .Air,
    .Crystal = .Crystal, .Magma = .Air, .Bedrock = .Air, .Lamp = .Crystal, .Beacon = .Air}

// The kinds the player carries and places (1-5 select).
HOTBAR := [5]Block{.Dirt, .Stone, .Wood, .Sand, .Crystal}

// ---------------------------------------------------------------------------
// The island generator (runs on the streamer's workers: pure, reads only Gen)

Gen :: struct { seed: u64 }

@(private="file")
hash3 :: proc "contextless" (seed: u64, x, y, z: i32) -> u64 {
    h := seed ~ (u64(u32(x)) * 0x9E3779B97F4A7C15) ~ (u64(u32(y)) * 0xC2B2AE3D27D4EB4F) ~ (u64(u32(z)) * 0x165667B19E3779F9)
    h ~= h >> 31
    h *= 0xBF58476D1CE4E5B9
    h ~= h >> 29
    return h
}

@(private="file")
hashf :: proc "contextless" (seed: u64, x, y, z: i32) -> f32 { return f32(hash3(seed, x, y, z) >> 40) / f32(1 << 24) }

@(private="file")
vnoise :: proc "contextless" (seed: u64, x, z, scale: f32) -> f32 {
    fx, fz := x / scale, z / scale
    ix, iz := i32(math.floor(fx)), i32(math.floor(fz))
    tx, tz := fx - f32(ix), fz - f32(iz)
    tx = tx * tx * (3 - 2 * tx)
    tz = tz * tz * (3 - 2 * tz)
    a := hashf(seed, ix, 0, iz); b := hashf(seed, ix + 1, 0, iz)
    c := hashf(seed, ix, 0, iz + 1); d := hashf(seed, ix + 1, 0, iz + 1)
    return math.lerp(math.lerp(a, b, tx), math.lerp(c, d, tx), tz)
}

// The grass height (block y of the top solid block) at column (x, z).
gen_height :: proc "contextless" (seed: u64, x, z: i32) -> i32 {
    fx, fz := f32(x) + 0.5, f32(z) + 0.5
    n := vnoise(seed, fx, fz, 28) * 0.6 + vnoise(seed + 1, fx, fz, 11) * 0.3 + vnoise(seed + 2, fx, fz, 5) * 0.1
    h := 14 + n * 9
    d := math.sqrt(fx * fx + fz * fz) / ISLAND_R
    t := clamp((d - 0.65) / 0.4, 0, 1)
    h = math.lerp(h, 5, t * t * (3 - 2 * t))
    return i32(h)
}

// A crystal cluster per 8 x 8 cell (about half the cells): its centre block.
gen_cluster :: proc "contextless" (seed: u64, cx, cz: i32) -> (c: [3]i32, ok: bool) {
    if hashf(seed + 7, cx, 1, cz) > 0.55 { return }
    h := hash3(seed + 8, cx, 2, cz)
    x := cx * 8 + 2 + i32(h % 4)
    z := cz * 8 + 2 + i32((h >> 8) % 4)
    gh := gen_height(seed, x, z)
    if gh < 13 { return }
    return {x, gh - 4 - i32((h >> 16) % 3), z}, true
}

@(private="file")
magma_at :: proc "contextless" (seed: u64, x, z: i32) -> bool {
    return vnoise(seed + 5, f32(x), f32(z), 9) > 0.58
}

// A tree per 6 x 6 cell (some cells): its trunk column and ground height.
@(private="file")
gen_tree :: proc "contextless" (seed: u64, cx, cz: i32) -> (x, z, h: i32, ok: bool) {
    if hashf(seed + 11, cx, 3, cz) > 0.3 { return }
    hh := hash3(seed + 12, cx, 4, cz)
    x = cx * 6 + 2 + i32(hh % 2)
    z = cz * 6 + 2 + i32((hh >> 8) % 2)
    h = gen_height(seed, x, z)
    return x, z, h, h >= 14
}

@(private="file")
floor_div :: proc "contextless" (a, b: i32) -> i32 { return a >= 0 ? a / b : -((-a + b - 1) / b) }

gen_block :: proc "contextless" (seed: u64, x, y, z: i32, h: i32) -> Block {
    if y == 0 { return .Bedrock }
    if y <= h {
        if y < 4 && magma_at(seed, x, z) { return .Magma }
        if y <= h - 3 {
            if c, ok := gen_cluster(seed, floor_div(x, 8), floor_div(z, 8)); ok {
                d := [3]f32{f32(x - c.x), f32(y - c.y), f32(z - c.z)}
                if linalg.dot(d, d) <= 2.2 { return .Crystal }
            }
            return .Stone
        }
        if h <= 12 { return .Sand }
        return y == h ? .Grass : .Dirt
    }
    if tx, tz, th, ok := gen_tree(seed, floor_div(x, 6), floor_div(z, 6)); ok {
        if x == tx && z == tz && y > th && y <= th + 4 { return .Wood }
        d := [3]f32{f32(x - tx), f32(y - (th + 5)), f32(z - tz)}
        if linalg.dot(d, d) <= 5.5 && y > th + 2 { return .Leaves }
    }
    return .Air
}

gen_chunk :: proc(user: rawptr, key: [3]i32, out: []u8) {
    g := (^Gen)(user)
    for z in 0 ..< ve.VOX_N { for x in 0 ..< ve.VOX_N {
        wx := key.x * ve.VOX_N + i32(x)
        wz := key.z * ve.VOX_N + i32(z)
        h := gen_height(g.seed, wx, wz)
        for y in 0 ..< ve.VOX_N {
            wy := key.y * ve.VOX_N + i32(y)
            out[x + z * ve.VOX_N + y * ve.VOX_N * ve.VOX_N] = u8(gen_block(g.seed, wx, wy, wz, h))
        }
    } }
}

// ---------------------------------------------------------------------------
// The game state

Sim_Event :: enum { Dig, Break, Place, Hurt, Burn, Jump, Night, Dawn, Select, Full, Win, Lose }

Sim_Input :: struct {
    move:   [2]f32,
    look:   [2]f32, // turn rates -1..1 (yaw, pitch)
    sprint: bool,
    jump:   bool,
    dig:    bool, // held
    place:  bool, // pressed
    select: int,  // 1..5 a hotbar slot, 0 none
    cycle:  int,  // -1 / +1
}

Sim :: struct {
    gen:      Gen,
    vw:       ve.Vox_World,
    level:    ve.Scene_Level_Source, // Studio's Level tab pieces, and where their origin is
    col:      ve.R3D_Collision_World,
    kcc:      ve.R3D_Kcc,
    yaw:      f32,
    pitch:    f32,
    clock:    ve.Env_Clock,
    hp:       f32,
    bag:      [Block]int,
    slot:     int, // hotbar index
    dig_v:    [3]i32,
    dig_t:    f32,
    digging:  bool,
    target:   ve.Vox_Hit, // under the crosshair (within REACH)
    lamps:    [dynamic][3]i32,
    beacon:   [3]i32,
    lit:      bool,
    dug:      int,
    placed:   int,
    time:     f32,
    steps:    int,
    primes:   int,
    night:    bool,
    nights:   int,
    outcome:  ve.Game_Outcome,
    why:      string,
    events:   bit_set[Sim_Event],
    spawn:    [3]f32,
}

// The block under the crosshair: from the eye along yaw / pitch.
eye_of :: proc(s: ^Sim) -> [3]f32 { return s.kcc.pos + {0, 1.6, 0} }

// The controller's yaw: forward is (-sin yaw, 0, -cos yaw) (r3d_move_direction).
look_dir :: proc(yaw, pitch: f32) -> [3]f32 {
    return {-math.sin(yaw) * math.cos(pitch), math.sin(pitch), -math.cos(yaw) * math.cos(pitch)}
}

sim_init :: proc(s: ^Sim, seed: u64) {
    s.gen = Gen{seed = seed}
    d := ve.vox_desc_default()
    d.height_chunks = 3
    d.extent = {5, 5}
    d.load_radius = 60
    d.unload_radius = 90
    d.workers = 2
    d.integrate_per_frame = 4
    ve.vox_world_init(&s.vw, d, gen_chunk, &s.gen)
    for b in Block { if b != .Air { ve.vox_block_add(&s.vw, BLOCKS[b]) } }
    ve.vox_world_attach(&s.vw, &s.col)
    s.kcc = ve.r3d_kcc_default()
    s.kcc.jump_height = 1.3
    s.kcc.walk_speed, s.kcc.run_speed = 2.6, 5
    s.kcc.radius = 0.35
    // spawn on the grass near the middle: the highest column in a small square
    best := [3]i32{0, 0, 0}
    for z in i32(-6) ..= 6 { for x in i32(-6) ..= 6 {
        h := gen_height(seed, x, z)
        if h > best.y && gen_block(seed, x, h + 1, z, h) == .Air && gen_block(seed, x, h + 2, z, h) == .Air { best = {x, h, z} }
    } }
    s.spawn = {f32(best.x) + 0.5, f32(best.y) + 1.02, f32(best.z) + 0.5}
    ve.vox_world_prime(&s.vw, s.spawn)
    s.primes += 1
    s.level = {level = &studio_level, offset = s.spawn - {0, 0.02, 0}} // the Level tab's origin is the grass you start on
    ve.scene_level_collide_moving(&s.level, &s.col)
    ve.r3d_kcc_place(&s.kcc, &s.col, s.spawn)
    s.clock = ve.env_clock_make(START_HOUR, 1 / HOUR_S)
    s.hp = HP_MAX
    s.bag[.Dirt] = 4
    s.pitch = -0.25
}

sim_destroy :: proc(s: ^Sim) {
    ve.vox_world_destroy(&s.vw)
    ve.r3d_world_destroy(&s.col)
    delete(s.lamps)
    s^ = {}
}

is_night :: proc(hour: f32) -> bool { return hour >= NIGHT_FROM || hour < NIGHT_TO }

lamp_near :: proc(s: ^Sim, p: [3]f32, r: f32) -> bool {
    for l in s.lamps {
        c := ve.vox_voxel_pos(&s.vw, l) + 0.5
        if linalg.length(c - p) <= r { return true }
    }
    return false
}

// Would a block at v overlap the hero's capsule?
blocks_hero :: proc(s: ^Sim, v: [3]i32) -> bool {
    lo := ve.vox_voxel_pos(&s.vw, v)
    hi := lo + 1
    p := s.kcc.pos
    r := s.kcc.radius - 0.02
    if p.y + s.kcc.height <= lo.y + 0.01 || p.y >= hi.y - 0.01 { return false }
    cx := clamp(p.x, lo.x, hi.x)
    cz := clamp(p.z, lo.z, hi.z)
    return (p.x - cx) * (p.x - cx) + (p.z - cz) * (p.z - cz) < r * r
}

block_at :: proc(s: ^Sim, v: [3]i32) -> Block {
    b, _ := ve.vox_get(&s.vw, v)
    return Block(b)
}

bag_total :: proc(s: ^Sim) -> int {
    n := 0
    for b in HOTBAR { n += s.bag[b] }
    return n
}

sim_step :: proc(s: ^Sim, in_: Sim_Input) {
    s.events = {}
    if s.outcome != .None { return }
    s.steps += 1
    s.time += STEP
    // streaming: the columns round the hero, primed so worker timing never shows
    ve.vox_world_update(&s.vw, s.kcc.pos)
    if len(s.vw.requested) > 0 { ve.vox_world_prime(&s.vw, s.kcc.pos); s.primes += 1 }
    // turning and the hotbar
    s.yaw += in_.look.x * 2.6 * STEP
    s.pitch = clamp(s.pitch + in_.look.y * 2.0 * STEP, -1.55, 1.4)
    if in_.select >= 1 && in_.select <= len(HOTBAR) && in_.select - 1 != s.slot { s.slot = in_.select - 1; s.events += {.Select} }
    if in_.cycle != 0 { s.slot = (s.slot + in_.cycle + len(HOTBAR)) % len(HOTBAR); s.events += {.Select} }
    // moving
    if in_.jump && s.kcc.on_floor { ve.r3d_kcc_request_jump(&s.kcc); s.events += {.Jump} }
    wish := ve.r3d_kcc_wish(&s.kcc, in_.move, in_.sprint, s.yaw)
    ve.r3d_kcc_step(&s.kcc, &s.col, wish, STEP)
    // what the crosshair is on
    s.target = ve.vox_raycast(&s.vw, eye_of(s), look_dir(s.yaw, s.pitch), REACH)
    // digging: hold on one block for its hardness
    s.digging = false
    if in_.dig && s.target.hit {
        b := Block(s.target.block)
        if s.target.voxel != s.dig_v { s.dig_v = s.target.voxel; s.dig_t = 0 }
        if BLOCKS[b].hardness < 50 {
            s.digging = true
            s.dig_t += STEP
            if s.steps % 12 == 0 { s.events += {.Dig} }
            if s.dig_t >= BLOCKS[b].hardness {
                ve.vox_set(&s.vw, s.target.voxel, u8(Block.Air))
                if d := DROP[b]; d != .Air { s.bag[d] += 1 }
                if b == .Lamp { for l, i in s.lamps { if l == s.target.voxel { unordered_remove(&s.lamps, i); break } } }
                s.dug += 1
                s.dig_t = 0
                s.events += {.Break}
            }
        }
    } else {
        s.dig_t = 0
    }
    // placing on the face under the crosshair
    if in_.place && s.target.hit {
        kind := HOTBAR[s.slot]
        v := s.target.voxel + s.target.normal
        if s.bag[kind] <= 0 {
            s.events += {.Full}
        } else if v.y >= 0 && v.y < s.vw.desc.height_chunks * ve.VOX_N && block_at(s, v) == .Air && !blocks_hero(s, v) {
            put := kind == .Crystal ? Block.Lamp : kind
            lit := kind == .Crystal && v.y >= BEACON_Y
            if lit { put = .Beacon }
            if ve.vox_set(&s.vw, v, u8(put)) {
                s.bag[kind] -= 1
                s.placed += 1
                s.events += {.Place}
                if put == .Lamp { append(&s.lamps, v) }
                if lit { s.lit, s.beacon = true, v; append(&s.lamps, v) }
            }
        }
    }
    // the day
    ve.env_clock_step(&s.clock, STEP)
    night := is_night(s.clock.hour)
    if night && !s.night { s.events += {.Night}; s.nights += 1 }
    if !night && s.night { s.events += {.Dawn} }
    s.night = night
    // harm: the cold at night far from a lamp, magma under or beside the feet
    feet := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, -0.05, 0})
    burn := block_at(s, feet) == .Magma
    for d in ([4][3]i32{{1, 0, 0}, {-1, 0, 0}, {0, 0, 1}, {0, 0, -1}}) {
        if block_at(s, feet + d + {0, 1, 0}) == .Magma && linalg.length(ve.vox_voxel_pos(&s.vw, feet + d + {0, 1, 0}).xz + 0.5 - s.kcc.pos.xz) < 0.5 + s.kcc.radius + 0.05 { burn = true }
    }
    if burn { s.hp -= MAGMA_DPS * STEP; s.events += {.Burn} }
    if night && !lamp_near(s, s.kcc.pos, LAMP_R) {
        s.hp -= COLD_DPS * STEP
        if s.steps % 30 == 0 { s.events += {.Hurt} }
    }
    if s.kcc.pos.y < SEA - 1.2 && !burn && s.kcc.pos.y < 4 { s.hp -= 5 * STEP }
    switch {
    case s.lit:
        s.outcome, s.why = .Win, "the beacon is lit"
        s.events += {.Win}
    case s.hp <= 0:
        s.hp = 0
        s.outcome = .Lose
        s.why = burn ? "burned in the magma" : "the night cold"
        s.events += {.Lose}
    }
}

// Invariants after every step.
sim_check :: proc(s: ^Sim) -> (ok: bool, why: string) {
    if s.hp < 0 || s.hp > HP_MAX { return false, "health out of range" }
    for b in Block { if s.bag[b] < 0 { return false, "a negative stack" } }
    if !s.kcc.on_floor && s.kcc.pos.y < -5 { return false, "fell out of the world" }
    // the hero never stands inside a solid block
    for dy in 0 ..< 2 {
        v := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, 0.3 + f32(dy), 0})
        if BLOCKS[block_at(s, v)].solid {
            c := ve.vox_voxel_pos(&s.vw, v) + 0.5
            if abs(c.x - s.kcc.pos.x) < 0.3 && abs(c.z - s.kcc.pos.z) < 0.3 { return false, "the hero is inside a block" }
        }
    }
    // the ground under the hero is loaded
    if ve.vox_chunk_at(&s.vw, ve.vox_chunk_key_of(ve.vox_voxel_at(&s.vw, s.kcc.pos))) == nil && s.kcc.pos.y < f32(s.vw.desc.height_chunks * ve.VOX_N) {
        return false, "the hero's chunk is not loaded"
    }
    for l in s.lamps { if b := block_at(s, l); b != .Lamp && b != .Beacon { return false, "a lamp went missing" } }
    return true, ""
}

sim_hash :: proc(s: ^Sim) -> u64 {
    h := ve.vox_world_hash(&s.vw)
    q := [8]i32{i32(s.kcc.pos.x * 1000), i32(s.kcc.pos.y * 1000), i32(s.kcc.pos.z * 1000), i32(s.hp * 100), i32(s.dug), i32(s.placed), i32(s.steps), i32(s.slot)}
    h = ve.ser_hash(([^]u8)(&q)[:size_of(q)], h)
    bag := s.bag
    return ve.ser_hash(([^]u8)(&bag)[:size_of(bag)], h)
}

// ---------------------------------------------------------------------------
// The scripted pilots (checks, shots). The good one finds crystal, digs to it
// (whatever lies on the line from the eye to the crystal is dug), keeps
// enough blocks to build, then pillars up (jump, place a block under the
// feet) to BEACON_Y and places a crystal there. The bad one walks to ground
// with magma under it and digs straight down.

Pilot :: struct {
    good:   bool,
    phase:  int, // 0 gather, 1 build, 2 done
    goal:   [3]i32,
    has_goal: bool,
    stuck:  f32,
    last:   [3]f32,
    hops:   int,
    tunnel: f32, // seconds left digging a way through
    tunnels: int,
    stocked: bool, // enough blocks for the pillar
}

NEED_CRYSTAL :: 2

@(private="file")
aim_at :: proc(s: ^Sim, p: [3]f32) -> (look: [2]f32, err: f32) {
    d := p - eye_of(s)
    yaw := math.atan2(-d.x, -d.z)
    pitch := math.atan2(d.y, linalg.length(d.xz))
    dy := yaw - s.yaw
    for dy > math.PI { dy -= math.TAU }
    for dy < -math.PI { dy += math.TAU }
    dp := pitch - s.pitch
    look = {clamp(dy / (2.6 * STEP), -1, 1), clamp(dp / (2.0 * STEP), -1, 1)}
    return look, abs(dy) + abs(dp)
}

@(private="file")
find_crystal :: proc(s: ^Sim) -> (v: [3]i32, ok: bool) {
    p := ve.vox_voxel_at(&s.vw, s.kcc.pos)
    best := max(f32)
    cx, cz := floor_div(p.x, 8), floor_div(p.z, 8)
    for dz in i32(-3) ..= 3 { for dx in i32(-3) ..= 3 {
        c, cok := gen_cluster(s.gen.seed, cx + dx, cz + dz)
        if !cok { continue }
        // a crystal block of the cluster still in the ground
        for oy in i32(-1) ..= 1 { for oz in i32(-1) ..= 1 { for ox in i32(-1) ..= 1 {
            q := c + {ox, oy, oz}
            if block_at(s, q) != .Crystal { continue }
            d := linalg.length(ve.vox_voxel_pos(&s.vw, q) - s.kcc.pos)
            if d < best { best, v, ok = d, q, true }
        } } }
    } }
    return
}

@(private="file")
find_magma :: proc(s: ^Sim) -> (v: [3]i32, ok: bool) {
    best := max(f32)
    p := ve.vox_voxel_at(&s.vw, s.kcc.pos)
    for dz in i32(-30) ..= 30 { for dx in i32(-30) ..= 30 {
        x, z := p.x + dx, p.z + dz
        if !magma_at(s.gen.seed, x, z) || gen_height(s.gen.seed, x, z) < 13 { continue }
        d := f32(dx * dx + dz * dz)
        if d < best { best, v, ok = d, {x, gen_height(s.gen.seed, x, z), z}, true }
    } }
    return
}

// The move that walks the hero onto mid (x, z), while on the floor and off it.
@(private="file")
centre_move :: proc(s: ^Sim, mid: [2]f32) -> (move: [2]f32, off: bool) {
    d := mid - s.kcc.pos.xz
    if !s.kcc.on_floor || linalg.length(d) <= 0.12 { return }
    // the move input is relative to the yaw: turn the offset into it
    fw := [2]f32{-math.sin(s.yaw), -math.cos(s.yaw)}
    rt := [2]f32{math.cos(s.yaw), -math.sin(s.yaw)}
    return {clamp(linalg.dot(d, rt) * 3, -0.5, 0.5), clamp(linalg.dot(d, fw) * 3, -0.5, 0.5)}, true
}

pilot_input :: proc(pl: ^Pilot, s: ^Sim) -> (in_: Sim_Input) {
    if s.outcome != .None { return }
    // stuck: no progress for a while -> hop
    if linalg.length(s.kcc.pos - pl.last) > 0.6 { pl.last = s.kcc.pos; pl.stuck = 0 } else { pl.stuck += STEP }
    if !pl.good {
        if !pl.has_goal { pl.goal, pl.has_goal = find_magma(s) }
        g := ve.vox_voxel_pos(&s.vw, pl.goal) + 0.5
        if linalg.length((g - s.kcc.pos).xz) > 0.6 {
            look, _ := aim_at(s, g + {0, s.kcc.pos.y - g.y + 1.6, 0})
            in_.look.x = look.x
            in_.move = {0, 1}
            if s.target.hit && s.target.t < 1.4 { in_.dig = true }
            if pl.stuck > 0.8 { in_.jump = true }
            in_.look.y = clamp((-0.2 - s.pitch) * 4, -1, 1)
        } else {
            in_.look.y = clamp((-1.55 - s.pitch) * 4, -1, 1) // straight down
            if mv, off := centre_move(s, g.xz); off { in_.move = mv; return } // in the middle of the column, so the hole takes the hero
            in_.dig = true
        }
        return
    }
    switch pl.phase {
    case 0: // gather crystal (and building blocks on the way)
        if s.bag[.Crystal] >= NEED_CRYSTAL {
            pl.phase = 1
            break
        }
        if !pl.has_goal || block_at(s, pl.goal) != .Crystal { pl.goal, pl.has_goal = find_crystal(s) }
        if !pl.has_goal { in_.move = {0, 1}; in_.look.x = 0.3; break }
        g := ve.vox_voxel_pos(&s.vw, pl.goal) + 0.5
        if pl.tunnel > 0 {
            // stuck: dig a way through toward the goal, at head then at knee height
            pl.tunnel -= STEP
            eye := eye_of(s)
            look, _ := aim_at(s, {g.x, eye.y - (pl.tunnels % 2 == 0 ? 0.3 : 1.3), g.z})
            in_.look = look
            in_.move = {0, 1}
            if s.target.hit && s.target.t < 2.6 { in_.dig = true }
            in_.jump = pl.tunnel < 0.8 // a step up is the usual block in the way
            break
        }
        look, err := aim_at(s, g)
        in_.look = look
        if err < 0.25 && s.target.hit {
            in_.dig = true
        } else if err < 0.25 && linalg.length((g - s.kcc.pos).xz) > 1 {
            in_.move = {0, 1}
        }
        if s.target.hit && s.target.t > REACH - 0.5 { in_.move = {0, 1} }
        if pl.stuck > 1.5 { pl.tunnel = 1.6; pl.tunnels += 1; pl.stuck = 0 }
    case 1: // pillar up and light the beacon
        feet := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, 0.02, 0})
        // enough blocks for the pillar first: dig round the hero (knees, head, then the floor ring)
        if !pl.stocked && s.kcc.on_floor {
            if bag_total(s) - s.bag[.Crystal] >= int(BEACON_Y - feet.y) + 2 {
                pl.stocked = true
            } else {
                dirs := [4][3]i32{{1, 0, 0}, {0, 0, 1}, {-1, 0, 0}, {0, 0, -1}}
                levels := [3]i32{0, 1, -1}
                for k in 0 ..< 12 {
                    v := feet + dirs[k % 4] + {0, levels[k / 4], 0}
                    b := block_at(s, v)
                    if !BLOCKS[b].solid || BLOCKS[b].hardness >= 50 { continue }
                    look, err := aim_at(s, ve.vox_voxel_pos(&s.vw, v) + 0.5)
                    in_.look = look
                    in_.dig = err < 0.15 && s.target.hit && s.target.t < 3
                    return
                }
                // nothing left round the hero: step to a neighbour with air at the knees and the head
                for d in dirs {
                    n := feet + d
                    if BLOCKS[block_at(s, n)].solid || BLOCKS[block_at(s, n + {0, 1, 0})].solid { continue }
                    if mv, off := centre_move(s, (ve.vox_voxel_pos(&s.vw, n) + 0.5).xz); off { in_.move = mv; return }
                }
                pl.stocked = true
            }
        }
        in_.look.y = clamp((-1.55 - s.pitch) * 4, -1, 1)
        // stand in the middle of the column first
        mid := ve.vox_voxel_pos(&s.vw, feet) + 0.5
        if mv, off := centre_move(s, mid.xz); off { in_.move = mv; return }
        // a roof over the column (the pit ran under a tree or an overhang): dig it, the jump needs two blocks of air
        if s.kcc.on_floor && feet.y < BEACON_Y {
            for dy in i32(2) ..= 3 {
                if !BLOCKS[block_at(s, feet + {0, dy, 0})].solid { continue }
                in_.look.y = clamp((1.4 - s.pitch) * 4, -1, 1)
                in_.dig = s.pitch > 1.3
                return
            }
        }
        building := HOTBAR[s.slot]
        if feet.y >= BEACON_Y {
            if s.slot != 4 { in_.select = 5 }
        } else if building == .Crystal || s.bag[building] == 0 {
            for b, i in HOTBAR[:4] { if s.bag[b] > 0 { in_.select = i + 1; break } }
            if bag_total(s) - s.bag[.Crystal] == 0 {
                // out of blocks: dig the one in front at the knees (no fall)
                in_.look.y = clamp((0.1 - s.pitch) * 4, -1, 1)
                in_.dig = true
                in_.look.x = 0.4
                return
            }
        }
        if s.pitch > -1.5 { return }
        if s.kcc.on_floor { in_.jump = true; pl.hops += 1 }
        // airborne a block's height above the floor: put one under the feet
        fv := ve.vox_voxel_at(&s.vw, s.kcc.pos + {0, -0.02, 0})
        under := fv - {0, 1, 0}
        if !s.kcc.on_floor && block_at(s, under) == .Air && block_at(s, under - {0, 1, 0}) != .Air && !blocks_hero(s, under) {
            in_.place = true
        }
        if s.lit { pl.phase = 2 }
    }
    return
}
