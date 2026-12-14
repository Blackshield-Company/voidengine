package main

import "core:fmt"
import SDL "vendor:sdl2"
import engine "../../src/core"
import "core:math/rand"
import "core:math"

// Shmup example — vertical scrolling shooter with full gameplay

// Game state (stored in engine.user_data to survive hot reload)
shmup_game :: struct {
    ship: Ship,
    bullets: [dynamic]Bullet,
    enemies: [dynamic]Enemy_ship,
    stars: [dynamic]Star,
    batch: engine.Sprite_Batch, // bullets + enemies, rebuilt every frame
    // v0.4 engine systems
    trail_emitter: ^engine.ParticleEmitter,
    fx_emitter: ^engine.ParticleEmitter,
    ship_anim: ^engine.Animation,
    enemy_tex: ^SDL.Texture,
    score: i32,
    wave: i32,
    lives: i32,
    game_over: bool,
    spawn_timer: f32,
    wave_timer: f32,
    screen_shake: f32,
    invuln_flash: f32,
    high_score: i32,
}

Ship :: struct {
    transform: ^engine.Transform,
    sprite: ^engine.Sprite,
    velocity: ^engine.Velocity,
    collider: ^engine.Collider,
    speed: f32,
    weapon_level: i32,
    invulnerable: f32,
    fire_cooldown: f32,
}

Bullet :: struct {
    transform: ^engine.Transform,
    sprite: ^engine.Sprite,
    velocity: ^engine.Velocity,
    collider: ^engine.Collider,
    active: bool,
    lifetime: f32,
    is_player: bool,
}

Enemy_ship :: struct {
    transform: ^engine.Transform,
    sprite: ^engine.Sprite,
    velocity: ^engine.Velocity,
    collider: ^engine.Collider,
    active: bool,
    health: i32,
    pattern: EnemyPattern,
    pattern_timer: f32,
    pattern_data: f32, // extra data per pattern (e.g. sine phase)
    fire_cooldown: f32,
    score_value: i32,
}

EnemyPattern :: enum {
    straight,
    sine_wave,
    dive,
    zigzag,
    boss,
}

Star :: struct {
    x: f32,
    y: f32,
    speed: f32,
    brightness: u8,
    size: u8,
}

// Game API functions exported for hot reload
@(export)
game_init :: proc(e: ^engine.Engine) {
    fmt.println("🚀 Shmup example initialized")
    
    game := new(shmup_game)
    e.user_data = game
    
    config := e.config
    
    // Create scene for ECS first
    scene := engine.scene_create(e, "shmup")
    engine.scene_switch(e, scene)
    
    // Create player ship
    ship_entity := engine.entity_create(scene)
    ship_transform := new(engine.Transform)
    ship_transform^ = engine.make_transform(f32(config.width) / 2, f32(config.height) - 60)
    ship_sprite := new(engine.Sprite)
    ship_sprite^ = engine.make_sprite(32, 32, engine.color(255, 255, 255, 255))
    ship_velocity := new(engine.Velocity)
    ship_velocity^ = engine.make_velocity(0, 0)
    ship_collider := new(engine.Collider)
    ship_collider^ = engine.make_collider(24, 24, engine.CollisionLayer.Player, 
        engine.CollisionMask{engine.CollisionLayer.Enemy, engine.CollisionLayer.EnemyBullet})
    
    engine.entity_add_component(ship_entity, engine.Transform, ship_transform)
    engine.entity_add_component(ship_entity, engine.Sprite, ship_sprite)
    engine.entity_add_component(ship_entity, engine.Velocity, ship_velocity)
    engine.entity_add_component(ship_entity, engine.Collider, ship_collider)
    
    // Textures (fall back to colored rects if assets are missing)
    // Versioned sheets (run from repo root via `make run`)
    ship_tex := engine.texture_load(e, "ship", "examples/shmup/assets/ship_sheet.png")
    game_enemy_tex := engine.texture_load(e, "enemy", "examples/shmup/assets/enemy_sheet.png")
    if ship_tex != nil {
        ship_sprite.texture = ship_tex
    } else {
        ship_sprite.color = engine.color(0, 200, 255, 255) // legacy cyan fallback
    }
    
    // Ship flame animation (2 frames from the sheet)
    ship_anim := new(engine.Animation)
    anim_frames := make([]i32, 2)
    anim_frames[0] = 0
    anim_frames[1] = 1
    ship_anim^ = engine.make_animation(32, 32, 2, anim_frames, 0.12, true)
    engine.entity_add_component(ship_entity, engine.Animation, ship_anim)
    
    // Engine trail emitter attached to the ship (follows its Transform)
    trail := new(engine.ParticleEmitter)
    trail^ = engine.make_particle_emitter(90, 256)
    trail.offset = {0, 18}
    trail.angle_min = math.PI / 2 - 0.35  // downward cone
    trail.angle_max = math.PI / 2 + 0.35
    trail.speed_min = 60
    trail.speed_max = 140
    trail.lifetime_min = 0.15
    trail.lifetime_max = 0.35
    trail.size_start = 5
    trail.size_end = 1
    trail.color_start = engine.color(0, 220, 255, 220)
    trail.color_end = engine.color(255, 0, 255, 0)
    engine.entity_add_component(ship_entity, engine.ParticleEmitter, trail)
    
    // FX emitter entity for explosion bursts
    fx_entity := engine.entity_create(scene)
    fx := new(engine.ParticleEmitter)
    fx^ = engine.make_particle_emitter(0, 512) // bursts only
    fx.speed_min = 50
    fx.speed_max = 220
    fx.lifetime_min = 0.3
    fx.lifetime_max = 0.8
    fx.size_start = 5
    fx.size_end = 1
    engine.entity_add_component(fx_entity, engine.ParticleEmitter, fx)
    
    game.ship = Ship{
        transform = ship_transform,
        sprite = ship_sprite,
        velocity = ship_velocity,
        collider = ship_collider,
        speed = 400.0,
        weapon_level = 1,
        invulnerable = 2.0,
        fire_cooldown = 0,
    }
    
    game.bullets = make([dynamic]Bullet)
    game.enemies = make([dynamic]Enemy_ship)
    game.stars = make([dynamic]Star)
    game.trail_emitter = trail
    game.fx_emitter = fx
    game.ship_anim = ship_anim
    game.enemy_tex = game_enemy_tex
    game.lives = 3
    game.score = 0
    game.wave = 1
    game.spawn_timer = 1.0
    game.wave_timer = 0
    game.screen_shake = 0
    game.invuln_flash = 0
    game.high_score = 0
    game.game_over = false
    
    // Initialize starfield
    for _ in 0..<150 {
        star := Star{
            x = rand.float32() * f32(config.width),
            y = rand.float32() * f32(config.height),
            speed = 30.0 + rand.float32() * 200.0,
            brightness = u8(80 + rand.int_max(175)),
            size = u8(1 + rand.int_max(3)),
        }
        append(&game.stars, star)
    }
    
    // Generated sounds (audio_sfx_gen.odin): no sample files to ship or license
    engine.audio_register_pcm(&e.audio, "shoot", engine.audio_sfx_samples(.Shot, 7919, context.temp_allocator))
    engine.audio_register_pcm(&e.audio, "explosion", engine.audio_sfx_samples(.Explosion, 7919, context.temp_allocator))
    engine.audio_register_pcm(&e.audio, "hit", engine.audio_sfx_samples(.Hit, 7919, context.temp_allocator))
    
    fmt.println("Controls: WASD/Arrows to move, Space to shoot, R to restart")
}

@(export)
game_update :: proc(e: ^engine.Engine, dt: f64) {
    game := cast(^shmup_game)e.user_data
    if game == nil {
        return
    }
    
    dt_f32 := f32(dt)
    config := e.config
    
    // Engine v0.4 systems always tick (even on the game-over screen,
    // so explosions finish playing out)
    engine.particle_update(e.scene.current_scene, dt)
    engine.animation_update(e.scene.current_scene, dt)
    
    if game.game_over {
        if engine.input_is_key_pressed(&e.input, SDL.Scancode.R) {
            restart_game(e, game)
        }
        return
    }
    
    // Update invulnerability
    if game.ship.invulnerable > 0 {
        game.ship.invulnerable -= dt_f32
        game.invuln_flash += dt_f32 * 10
        // Blink the ship via texture alpha modulation
        game.ship.sprite.color.a = int(game.invuln_flash) % 2 == 0 ? 255 : 70
    } else {
        game.ship.sprite.color.a = 255
    }
    
    // Player movement
    move_x: f32 = 0
    move_y: f32 = 0
    if engine.input_is_key_held(&e.input, SDL.Scancode.A) || engine.input_is_key_held(&e.input, SDL.Scancode.LEFT) {
        move_x -= 1
    }
    if engine.input_is_key_held(&e.input, SDL.Scancode.D) || engine.input_is_key_held(&e.input, SDL.Scancode.RIGHT) {
        move_x += 1
    }
    if engine.input_is_key_held(&e.input, SDL.Scancode.W) || engine.input_is_key_held(&e.input, SDL.Scancode.UP) {
        move_y -= 1
    }
    if engine.input_is_key_held(&e.input, SDL.Scancode.S) || engine.input_is_key_held(&e.input, SDL.Scancode.DOWN) {
        move_y += 1
    }
    
    // Normalize diagonal movement
    if move_x != 0 && move_y != 0 {
        move_x *= 0.707
        move_y *= 0.707
    }
    
    game.ship.velocity.linear.x = move_x * game.ship.speed
    game.ship.velocity.linear.y = move_y * game.ship.speed
    
    // Clamp to screen
    ship_entity := e.scene.current_scene.entities[0]
    engine.clamp_to_screen(ship_entity, config.width, config.height)
    
    // Shooting
    game.ship.fire_cooldown -= dt_f32
    if engine.input_is_key_held(&e.input, SDL.Scancode.SPACE) && game.ship.fire_cooldown <= 0 {
        spawn_bullet(e, game, game.ship.transform.position.x, game.ship.transform.position.y - 20, true)
        if game.ship.weapon_level >= 2 {
            spawn_bullet(e, game, game.ship.transform.position.x - 12, game.ship.transform.position.y - 10, true)
            spawn_bullet(e, game, game.ship.transform.position.x + 12, game.ship.transform.position.y - 10, true)
        }
        if game.ship.weapon_level >= 3 {
            spawn_bullet(e, game, game.ship.transform.position.x - 20, game.ship.transform.position.y, true)
            spawn_bullet(e, game, game.ship.transform.position.x + 20, game.ship.transform.position.y, true)
        }
        game.ship.fire_cooldown = 0.12
        engine.audio_play_sound(&e.audio, "shoot", -1)
    }
    
    // Spawn enemies
    game.spawn_timer -= dt_f32
    if game.spawn_timer <= 0 {
        spawn_enemy(e, game)
        game.spawn_timer = math.max(0.3, 1.5 - f32(game.wave) * 0.1)
    }
    
    // Wave progression
    game.wave_timer += dt_f32
    if game.wave_timer > 15.0 {
        game.wave += 1
        game.wave_timer = 0
        fmt.println("Wave", game.wave, "!")
    }
    
    // Update physics
    engine.physics_update(e.scene.current_scene, dt)
    
    // Update bullets
    for i := len(game.bullets) - 1; i >= 0; i -= 1 {
        bullet := &game.bullets[i]
        bullet.lifetime -= dt_f32
        if bullet.lifetime <= 0 || bullet.transform.position.y < -20 || bullet.transform.position.y > f32(config.height) + 20 {
            bullet.active = false
        }
    }
    
    // Update enemies
    for i := len(game.enemies) - 1; i >= 0; i -= 1 {
        enemy := &game.enemies[i]
        if !enemy.active {
            continue
        }
        
        // Pattern movement
        enemy.pattern_timer += dt_f32
        switch enemy.pattern {
        case .sine_wave:
            enemy.velocity.linear.x = math.sin(enemy.pattern_timer * 3) * 80
        case .dive:
            if enemy.pattern_timer > 1.0 {
                enemy.velocity.linear.y += 100 * dt_f32
            }
        case .zigzag:
            enemy.velocity.linear.x = math.sin(enemy.pattern_timer * 5) * 120
        case .boss:
            enemy.velocity.linear.x = math.sin(enemy.pattern_timer) * 60
            enemy.velocity.linear.y = math.sin(enemy.pattern_timer * 0.5) * 30
            enemy.fire_cooldown -= dt_f32
            if enemy.fire_cooldown <= 0 {
                spawn_bullet(e, game, enemy.transform.position.x, enemy.transform.position.y + 30, false)
                enemy.fire_cooldown = 0.8
            }
        case .straight:
            // No extra movement
        }
        
        // Remove off-screen enemies
        if enemy.transform.position.y > f32(config.height) + 50 {
            enemy.active = false
        }
    }
    
    // Update stars
    for &star in game.stars {
        star.y += star.speed * dt_f32
        if star.y > f32(config.height) {
            star.y = 0
            star.x = rand.float32() * f32(config.width)
        }
    }
    
    // Collision detection
    check_collisions(e, game)
    
    // Screen shake decay
    if game.screen_shake > 0 {
        game.screen_shake -= dt_f32 * 5
        if game.screen_shake < 0 {
            game.screen_shake = 0
        }
    }
    
    // Cleanup inactive entities
    cleanup_entities(e, game)
}

@(export)
game_render :: proc(e: ^engine.Engine, renderer: ^SDL.Renderer) {
    game := cast(^shmup_game)e.user_data
    if game == nil {
        return
    }
    
    config := e.config
    
    // Screen shake offset
    shake_x: i32 = 0
    shake_y: i32 = 0
    if game.screen_shake > 0 {
        shake_x = i32(rand.float32() * game.screen_shake * 4 - game.screen_shake * 2)
        shake_y = i32(rand.float32() * game.screen_shake * 4 - game.screen_shake * 2)
    }
    
    // Draw starfield
    for star in game.stars {
        brightness := star.brightness
        if star.size > 1 {
            engine.draw_rect(renderer, i32(star.x) + shake_x, i32(star.y) + shake_y, i32(star.size), i32(star.size), 
                engine.color(brightness, brightness, brightness + 20, 255))
        } else {
            SDL.SetRenderDrawColor(renderer, brightness, brightness, brightness + 20, 255)
            SDL.RenderDrawPoint(renderer, i32(star.x) + shake_x, i32(star.y) + shake_y)
        }
    }
    
    // Draw player ship (textured + animated; alpha-blinks while invulnerable)
    if !game.game_over {
        engine.sprite_render(e.scene.current_scene, renderer)
    }
    
    // Bullets and textured enemies go through one sprite batch: layer 1
    // (bullets) then layer 2 (enemies) keeps the old painter's order, the
    // enemy sheet draws as one texture run, and off-screen items are culled.
    batch := &game.batch
    engine.sprite_batch_begin(batch, {-64, -64, config.width + 128, config.height + 128})
    for bullet in game.bullets {
        if !bullet.active {
            continue
        }
        col := bullet.sprite.color
        bx := i32(bullet.transform.position.x - 3) + shake_x
        if bullet.is_player {
            engine.sprite_batch_add(batch, {layer = 1, dst = {bx, i32(bullet.transform.position.y - 8) + shake_y, 6, 16}, color = col})
        } else {
            engine.sprite_batch_add(batch, {layer = 1, dst = {bx, i32(bullet.transform.position.y) + shake_y, 6, 12}, color = col})
        }
    }
    for enemy in game.enemies {
        if !enemy.active || game.enemy_tex == nil {
            continue
        }
        // 2-frame pulse animation driven by the pattern timer
        frame := i32(int(enemy.pattern_timer * 8) % 2)
        w := enemy.sprite.width
        h := enemy.sprite.height
        c := enemy.sprite.color
        engine.sprite_batch_add(batch, {
            texture = game.enemy_tex, layer = 2,
            src = {x = frame * 32, y = 0, w = 32, h = 32},
            dst = {x = i32(enemy.transform.position.x) - w / 2 + shake_x, y = i32(enemy.transform.position.y) - h / 2 + shake_y, w = w, h = h},
            color = {c.r, c.g, c.b, 255},
        })
    }
    engine.sprite_batch_flush(batch, renderer)
    for enemy in game.enemies {
        if !enemy.active {
            continue
        }
        if game.enemy_tex != nil {
            if enemy.pattern == .boss {
                cx := i32(enemy.transform.position.x) + shake_x
                cy := i32(enemy.transform.position.y) + shake_y
                SDL.SetRenderDrawColor(renderer, 255, 0, 0, 255)
                SDL.RenderDrawLine(renderer, cx - 20, cy - 35, cx - 20 + 40 * enemy.health / 10, cy - 35)
            }
        } else {
            draw_enemy(renderer, enemy.transform.position.x, enemy.transform.position.y, 
                enemy.sprite.color, enemy.pattern, shake_x, shake_y)
        }
    }
    
    // Draw engine particles (trail + explosions)
    engine.particle_render(e.scene.current_scene, renderer)
    
    // HUD
    draw_hud(renderer, game, config.width, config.height)
    
    // Game over screen
    if game.game_over {
        draw_game_over(renderer, game, config.width, config.height)
    }
}

@(export)
game_shutdown :: proc(e: ^engine.Engine) {
    game := cast(^shmup_game)e.user_data
    if game == nil {
        return
    }
    
    delete(game.bullets)
    delete(game.enemies)
    delete(game.stars)
    engine.sprite_batch_destroy(&game.batch)
    
    // Engine frees the emitter structs during scene teardown,
    // but their particle arrays are ours to release
    if game.trail_emitter != nil {
        engine.particle_emitter_destroy(game.trail_emitter)
    }
    if game.fx_emitter != nil {
        engine.particle_emitter_destroy(game.fx_emitter)
    }
    if game.ship_anim != nil {
        delete(game.ship_anim.frames)
    }
    free(game)
    
    fmt.println("Shmup example shutdown")
}

@(export)
game_handle_event :: proc(e: ^engine.Engine, event: ^SDL.Event) -> bool {
    if event.type == SDL.EventType.KEYDOWN {
        if event.key.keysym.scancode == SDL.Scancode.ESCAPE {
            return false // Quit
        }
    }
    return true // Continue running
}

// ============================================================================
// Spawning
// ============================================================================

spawn_bullet :: proc(e: ^engine.Engine, game: ^shmup_game, x, y: f32, is_player: bool) {
    if len(game.bullets) >= 100 {
        return
    }
    
    bullet := Bullet{
        transform = new(engine.Transform),
        sprite = new(engine.Sprite),
        velocity = new(engine.Velocity),
        collider = new(engine.Collider),
        active = true,
        lifetime = 3.0,
        is_player = is_player,
    }
    
    bullet.transform^ = engine.make_transform(x, y)
    if is_player {
        bullet.sprite^ = engine.make_sprite(6, 16, engine.color(100, 255, 100, 255))
        bullet.velocity^ = engine.make_velocity(0, -600)
        bullet.collider^ = engine.make_collider(6, 16, engine.CollisionLayer.PlayerBullet, 
            engine.CollisionMask{engine.CollisionLayer.Enemy})
    } else {
        bullet.sprite^ = engine.make_sprite(6, 12, engine.color(255, 100, 100, 255))
        bullet.velocity^ = engine.make_velocity(0, 250)
        bullet.collider^ = engine.make_collider(6, 12, engine.CollisionLayer.EnemyBullet, 
            engine.CollisionMask{engine.CollisionLayer.Player})
    }
    
    append(&game.bullets, bullet)
}

spawn_enemy :: proc(e: ^engine.Engine, game: ^shmup_game) {
    if len(game.enemies) >= 30 {
        return
    }
    
    config := e.config
    
    // Choose pattern based on wave
    pattern: EnemyPattern
    if game.wave >= 5 && rand.float32() < 0.05 {
        pattern = .boss
    } else if game.wave >= 3 && rand.float32() < 0.3 {
        pattern = .dive
    } else if game.wave >= 2 && rand.float32() < 0.4 {
        pattern = .zigzag
    } else if rand.float32() < 0.5 {
        pattern = .sine_wave
    } else {
        pattern = .straight
    }
    
    enemy := Enemy_ship{
        transform = new(engine.Transform),
        sprite = new(engine.Sprite),
        velocity = new(engine.Velocity),
        collider = new(engine.Collider),
        active = true,
        health = 1,
        pattern = pattern,
        pattern_timer = 0,
        pattern_data = rand.float32() * 6.28,
        fire_cooldown = 1.0 + rand.float32() * 2.0,
        score_value = 100,
    }
    
    x := rand.float32() * f32(config.width - 40) + 20
    y: f32 = -30
    speed: f32 = 80 + f32(game.wave) * 10 + rand.float32() * 50
    
    switch pattern {
    case .straight:
        enemy.sprite^ = engine.make_sprite(28, 28, engine.color(255, 80, 80, 255))
        enemy.velocity^ = engine.make_velocity(0, speed)
        enemy.collider^ = engine.make_collider(24, 24, engine.CollisionLayer.Enemy, 
            engine.CollisionMask{engine.CollisionLayer.Player, engine.CollisionLayer.PlayerBullet})
    case .sine_wave:
        enemy.sprite^ = engine.make_sprite(24, 24, engine.color(255, 150, 50, 255))
        enemy.velocity^ = engine.make_velocity(0, speed * 0.8)
        enemy.collider^ = engine.make_collider(20, 20, engine.CollisionLayer.Enemy, 
            engine.CollisionMask{engine.CollisionLayer.Player, engine.CollisionLayer.PlayerBullet})
    case .dive:
        enemy.sprite^ = engine.make_sprite(26, 26, engine.color(200, 50, 200, 255))
        enemy.velocity^ = engine.make_velocity(0, speed * 0.5)
        enemy.collider^ = engine.make_collider(22, 22, engine.CollisionLayer.Enemy, 
            engine.CollisionMask{engine.CollisionLayer.Player, engine.CollisionLayer.PlayerBullet})
    case .zigzag:
        enemy.sprite^ = engine.make_sprite(22, 22, engine.color(50, 255, 150, 255))
        enemy.velocity^ = engine.make_velocity(0, speed * 0.9)
        enemy.collider^ = engine.make_collider(18, 18, engine.CollisionLayer.Enemy, 
            engine.CollisionMask{engine.CollisionLayer.Player, engine.CollisionLayer.PlayerBullet})
    case .boss:
        enemy.health = 10
        enemy.score_value = 1000
        enemy.sprite^ = engine.make_sprite(60, 60, engine.color(255, 50, 50, 255))
        enemy.velocity^ = engine.make_velocity(0, speed * 0.3)
        enemy.collider^ = engine.make_collider(50, 50, engine.CollisionLayer.Enemy, 
            engine.CollisionMask{engine.CollisionLayer.Player, engine.CollisionLayer.PlayerBullet})
    }
    
    enemy.transform^ = engine.make_transform(x, y)
    append(&game.enemies, enemy)
}

spawn_explosion :: proc(game: ^shmup_game, x, y: f32, color: SDL.Color, count: int) {
    if game.fx_emitter == nil {
        return
    }
    // Tint the burst with the victim's color, fading to dark + transparent
    game.fx_emitter.color_start = color
    game.fx_emitter.color_end = SDL.Color{color.r / 3, color.g / 6, 0, 0}
    engine.particle_burst(game.fx_emitter, {x, y}, count)
}

// ============================================================================
// Collision
// ============================================================================

check_collisions :: proc(e: ^engine.Engine, game: ^shmup_game) {
    // Bullet vs Enemy
    for i := len(game.bullets) - 1; i >= 0; i -= 1 {
        bullet := &game.bullets[i]
        if !bullet.active || !bullet.is_player {
            continue
        }
        
        for j := len(game.enemies) - 1; j >= 0; j -= 1 {
            enemy := &game.enemies[j]
            if !enemy.active {
                continue
            }
            
            if bullet_enemy_collide(bullet, enemy) {
                bullet.active = false
                enemy.health -= 1
                if enemy.health <= 0 {
                    enemy.active = false
                    game.score += enemy.score_value
                    game.screen_shake = 0.5
                    spawn_explosion(game, enemy.transform.position.x, enemy.transform.position.y, 
                        enemy.sprite.color, 15)
                    engine.audio_play_sound(&e.audio, "explosion", -1)
                    
                    // Powerup drop chance
                    if rand.float32() < 0.1 {
                        game.ship.weapon_level = math.min(3, game.ship.weapon_level + 1)
                    }
                } else {
                    spawn_explosion(game, bullet.transform.position.x, bullet.transform.position.y, 
                        engine.color(255, 255, 100, 255), 3)
                    engine.audio_play_sound(&e.audio, "hit", -1)
                }
                break
            }
        }
    }
    
    // Enemy bullet vs Player
    for i := len(game.bullets) - 1; i >= 0; i -= 1 {
        bullet := &game.bullets[i]
        if !bullet.active || bullet.is_player {
            continue
        }
        
        if bullet_player_collide(bullet, &game.ship) {
            bullet.active = false
            if game.ship.invulnerable <= 0 {
                player_hit(e, game)
            }
        }
    }
    
    // Enemy vs Player (collision)
    for i := len(game.enemies) - 1; i >= 0; i -= 1 {
        enemy := &game.enemies[i]
        if !enemy.active {
            continue
        }
        
        if enemy_player_collide(enemy, &game.ship) {
            enemy.active = false
            spawn_explosion(game, enemy.transform.position.x, enemy.transform.position.y, 
                enemy.sprite.color, 10)
            if game.ship.invulnerable <= 0 {
                player_hit(e, game)
            }
        }
    }
}

bullet_enemy_collide :: proc(bullet: ^Bullet, enemy: ^Enemy_ship) -> bool {
    dx := bullet.transform.position.x - enemy.transform.position.x
    dy := bullet.transform.position.y - enemy.transform.position.y
    dist := math.sqrt(dx*dx + dy*dy)
    return dist < (f32(bullet.sprite.width) + f32(enemy.sprite.width)) / 2
}

bullet_player_collide :: proc(bullet: ^Bullet, ship: ^Ship) -> bool {
    dx := bullet.transform.position.x - ship.transform.position.x
    dy := bullet.transform.position.y - ship.transform.position.y
    dist := math.sqrt(dx*dx + dy*dy)
    return dist < (f32(bullet.sprite.width) + f32(ship.sprite.width)) / 2
}

enemy_player_collide :: proc(enemy: ^Enemy_ship, ship: ^Ship) -> bool {
    dx := enemy.transform.position.x - ship.transform.position.x
    dy := enemy.transform.position.y - ship.transform.position.y
    dist := math.sqrt(dx*dx + dy*dy)
    return dist < (f32(enemy.sprite.width) + f32(ship.sprite.width)) / 2
}

player_hit :: proc(e: ^engine.Engine, game: ^shmup_game) {
    game.lives -= 1
    game.screen_shake = 1.0
    spawn_explosion(game, game.ship.transform.position.x, game.ship.transform.position.y, 
        engine.color(0, 200, 255, 255), 20)
    engine.audio_play_sound(&e.audio, "explosion", -1)
    
    if game.lives <= 0 {
        game.game_over = true
        if game.trail_emitter != nil {
            game.trail_emitter.emitting = false
        }
        if game.score > game.high_score {
            game.high_score = game.score
        }
    } else {
        game.ship.invulnerable = 2.0
        game.ship.transform.position.x = f32(e.config.width) / 2
        game.ship.transform.position.y = f32(e.config.height) - 60
        game.ship.weapon_level = math.max(1, game.ship.weapon_level - 1)
    }
}

// ============================================================================
// Cleanup
// ============================================================================

cleanup_entities :: proc(e: ^engine.Engine, game: ^shmup_game) {
    // Remove inactive bullets
    for i := len(game.bullets) - 1; i >= 0; i -= 1 {
        if !game.bullets[i].active {
            free(game.bullets[i].transform)
            free(game.bullets[i].sprite)
            free(game.bullets[i].velocity)
            free(game.bullets[i].collider)
            unordered_remove(&game.bullets, i)
        }
    }
    
    // Remove inactive enemies
    for i := len(game.enemies) - 1; i >= 0; i -= 1 {
        if !game.enemies[i].active {
            free(game.enemies[i].transform)
            free(game.enemies[i].sprite)
            free(game.enemies[i].velocity)
            free(game.enemies[i].collider)
            unordered_remove(&game.enemies, i)
        }
    }
}

restart_game :: proc(e: ^engine.Engine, game: ^shmup_game) {
    game.score = 0
    game.wave = 1
    game.lives = 3
    game.game_over = false
    game.spawn_timer = 1.0
    game.wave_timer = 0
    game.screen_shake = 0
    game.ship.weapon_level = 1
    game.ship.invulnerable = 2.0
    game.ship.fire_cooldown = 0
    
    game.ship.transform.position.x = f32(e.config.width) / 2
    game.ship.transform.position.y = f32(e.config.height) - 60
    
    // Free components of everything still on the field
    for bullet in game.bullets {
        free(bullet.transform); free(bullet.sprite); free(bullet.velocity); free(bullet.collider)
    }
    for enemy in game.enemies {
        free(enemy.transform); free(enemy.sprite); free(enemy.velocity); free(enemy.collider)
    }
    clear(&game.bullets)
    clear(&game.enemies)
    
    if game.trail_emitter != nil {
        clear(&game.trail_emitter.particles)
        game.trail_emitter.emitting = true
    }
    if game.fx_emitter != nil {
        clear(&game.fx_emitter.particles)
    }
}

// ============================================================================
// Drawing
// ============================================================================

draw_ship :: proc(renderer: ^SDL.Renderer, x, y: f32, color: SDL.Color, shake_x, shake_y: i32) {
    cx := i32(x) + shake_x
    cy := i32(y) + shake_y
    
    // Main body (triangle)
    SDL.SetRenderDrawColor(renderer, color.r, color.g, color.b, color.a)
    SDL.RenderDrawLine(renderer, cx, cy - 16, cx - 12, cy + 12)
    SDL.RenderDrawLine(renderer, cx - 12, cy + 12, cx, cy + 8)
    SDL.RenderDrawLine(renderer, cx, cy + 8, cx + 12, cy + 12)
    SDL.RenderDrawLine(renderer, cx + 12, cy + 12, cx, cy - 16)
    
    // Engine glow
    engine_color := engine.color(100, 200, 255, 200)
    SDL.SetRenderDrawColor(renderer, engine_color.r, engine_color.g, engine_color.b, engine_color.a)
    SDL.RenderDrawLine(renderer, cx - 4, cy + 12, cx - 6, cy + 18 + i32(rand.int_max(4)))
    SDL.RenderDrawLine(renderer, cx + 4, cy + 12, cx + 6, cy + 18 + i32(rand.int_max(4)))
}

draw_enemy :: proc(renderer: ^SDL.Renderer, x, y: f32, color: SDL.Color, pattern: EnemyPattern, shake_x, shake_y: i32) {
    cx := i32(x) + shake_x
    cy := i32(y) + shake_y
    
    SDL.SetRenderDrawColor(renderer, color.r, color.g, color.b, color.a)
    
    switch pattern {
    case .straight:
        // Inverted triangle
        SDL.RenderDrawLine(renderer, cx - 14, cy - 14, cx + 14, cy - 14)
        SDL.RenderDrawLine(renderer, cx + 14, cy - 14, cx, cy + 14)
        SDL.RenderDrawLine(renderer, cx, cy + 14, cx - 14, cy - 14)
    case .sine_wave:
        // Diamond
        SDL.RenderDrawLine(renderer, cx, cy - 12, cx + 12, cy)
        SDL.RenderDrawLine(renderer, cx + 12, cy, cx, cy + 12)
        SDL.RenderDrawLine(renderer, cx, cy + 12, cx - 12, cy)
        SDL.RenderDrawLine(renderer, cx - 12, cy, cx, cy - 12)
    case .dive:
        // Arrow pointing down
        SDL.RenderDrawLine(renderer, cx - 10, cy - 10, cx + 10, cy - 10)
        SDL.RenderDrawLine(renderer, cx + 10, cy - 10, cx + 10, cy + 5)
        SDL.RenderDrawLine(renderer, cx + 10, cy + 5, cx, cy + 15)
        SDL.RenderDrawLine(renderer, cx, cy + 15, cx - 10, cy + 5)
        SDL.RenderDrawLine(renderer, cx - 10, cy + 5, cx - 10, cy - 10)
    case .zigzag:
        // Zigzag shape
        SDL.RenderDrawLine(renderer, cx - 10, cy - 10, cx, cy)
        SDL.RenderDrawLine(renderer, cx, cy, cx + 10, cy - 10)
        SDL.RenderDrawLine(renderer, cx + 10, cy - 10, cx + 10, cy + 10)
        SDL.RenderDrawLine(renderer, cx + 10, cy + 10, cx, cy)
        SDL.RenderDrawLine(renderer, cx, cy, cx - 10, cy + 10)
        SDL.RenderDrawLine(renderer, cx - 10, cy + 10, cx - 10, cy - 10)
    case .boss:
        // Large hexagon
        for i in 0..<6 {
            angle1 := f32(i) * 1.047
            angle2 := f32(i + 1) * 1.047
            x1 := cx + i32(math.cos(angle1) * 28)
            y1 := cy + i32(math.sin(angle1) * 28)
            x2 := cx + i32(math.cos(angle2) * 28)
            y2 := cy + i32(math.sin(angle2) * 28)
            SDL.RenderDrawLine(renderer, x1, y1, x2, y2)
        }
        // Boss health indicator
        SDL.SetRenderDrawColor(renderer, 255, 0, 0, 255)
        SDL.RenderDrawLine(renderer, cx - 20, cy - 35, cx + 20, cy - 35)
    }
}

draw_hud :: proc(renderer: ^SDL.Renderer, game: ^shmup_game, screen_w, screen_h: i32) {
    // Simple text rendering via SDL (would use TTF in production)
    // For now, draw a simple bar
    
    // Lives
    for i in 0..<game.lives {
        draw_ship(renderer, f32(20 + i * 25), f32(screen_h - 30), 
            engine.color(0, 200, 255, 255), 0, 0)
    }
    
    // Wave indicator
    wave_y := i32(20)
    SDL.SetRenderDrawColor(renderer, 255, 255, 255, 200)
    SDL.RenderDrawLine(renderer, 10, wave_y, 10 + game.wave * 8, wave_y)
    
    // Weapon level indicator
    if game.ship.weapon_level > 1 {
        SDL.SetRenderDrawColor(renderer, 100, 255, 100, 200)
        for i in 0..<game.ship.weapon_level {
            rect := SDL.Rect{screen_w - 30 - i * 12, screen_h - 20, 8, 8}
            SDL.RenderFillRect(renderer, &rect)
        }
    }
}

draw_game_over :: proc(renderer: ^SDL.Renderer, game: ^shmup_game, screen_w, screen_h: i32) {
    // Dark overlay
    SDL.SetRenderDrawColor(renderer, 0, 0, 0, 180)
    SDL.RenderFillRect(renderer, &SDL.Rect{0, 0, screen_w, screen_h})
    
    // Game over text (represented as lines for now)
    cx := screen_w / 2
    cy := screen_h / 2 - 40
    
    SDL.SetRenderDrawColor(renderer, 255, 50, 50, 255)
    // G
    SDL.RenderDrawLine(renderer, cx - 60, cy - 10, cx - 50, cy - 10)
    SDL.RenderDrawLine(renderer, cx - 60, cy - 10, cx - 60, cy + 10)
    SDL.RenderDrawLine(renderer, cx - 60, cy + 10, cx - 50, cy + 10)
    SDL.RenderDrawLine(renderer, cx - 50, cy, cx - 50, cy + 10)
    SDL.RenderDrawLine(renderer, cx - 55, cy, cx - 50, cy)
    
    // A
    SDL.RenderDrawLine(renderer, cx - 40, cy + 10, cx - 35, cy - 10)
    SDL.RenderDrawLine(renderer, cx - 35, cy - 10, cx - 30, cy + 10)
    SDL.RenderDrawLine(renderer, cx - 38, cy, cx - 32, cy)
    
    // M
    SDL.RenderDrawLine(renderer, cx - 20, cy + 10, cx - 20, cy - 10)
    SDL.RenderDrawLine(renderer, cx - 20, cy - 10, cx - 15, cy)
    SDL.RenderDrawLine(renderer, cx - 15, cy, cx - 10, cy - 10)
    SDL.RenderDrawLine(renderer, cx - 10, cy - 10, cx - 10, cy + 10)
    
    // E
    SDL.RenderDrawLine(renderer, cx, cy - 10, cx, cy + 10)
    SDL.RenderDrawLine(renderer, cx, cy - 10, cx + 10, cy - 10)
    SDL.RenderDrawLine(renderer, cx, cy, cx + 8, cy)
    SDL.RenderDrawLine(renderer, cx, cy + 10, cx + 10, cy + 10)
    
    // Score display
    SDL.SetRenderDrawColor(renderer, 255, 255, 255, 255)
    SDL.RenderDrawLine(renderer, cx - 40, cy + 30, cx + 40, cy + 30)
    
    // Restart prompt
    SDL.SetRenderDrawColor(renderer, 200, 200, 200, 255)
    SDL.RenderDrawLine(renderer, cx - 30, cy + 50, cx + 30, cy + 50)
}

// ============================================================================
// Entry Point
// ============================================================================

main :: proc() {
    config := engine.EngineConfig{
        title = "VoidEngine — Shmup",
        width = 800,
        height = 600,
        target_fps = 60.0,
        enable_hot_reload = true,
        asset_path = "assets",
        app_id = "voidengine-shmup",
        game_so_path = "",
    }
    
    e := engine.engine_init(config)
    defer engine.engine_shutdown(e)
    
    // Set up game API for hot reload
    e.game_api = engine.GameAPI{
        init = game_init,
        update = game_update,
        render = game_render,
        shutdown = game_shutdown,
        handle_event = game_handle_event,
    }
    
    // Initialize game
    game_init(e)
    
    // Run engine
    engine.engine_run(e)
}
