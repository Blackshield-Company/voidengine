package voidengine_test

import "core:fmt"
import "core:os"
import "core:testing"
import MIX "vendor:sdl2/mixer"
import engine "../src/core"

// Every sound a game adds plays, however many there are (the kit once held 24
// and dropped the rest). On SDL's dummy device, so it needs no sound card.
@(test)
test_game_sfx_holds_every_sound :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    os.set_env("SDL_AUDIODRIVER", "dummy")
    defer os.unset_env("SDL_AUDIODRIVER")
    audio: engine.AudioEngine
    engine.audio_init(&audio)
    if !testing.expect(t, audio.initialized, "the dummy audio device opens") { return }
    defer engine.audio_shutdown(&audio)

    N :: 100
    sfx: engine.Game_Sfx
    testing.expect(t, engine.game_sfx_init(&sfx, &audio))
    for i in 0 ..< N { testing.expect(t, engine.game_sfx_add(&sfx, fmt.tprintf("s%d", i), .Click, variants = 1, gap = 0.5)) }
    testing.expect_value(t, len(sfx.defs), N)

    for i in 0 ..< N {
        name := fmt.tprintf("s%d", i)
        testing.expectf(t, engine.game_sfx_play(&sfx, name) >= 0, "%s plays", name)
        testing.expectf(t, engine.game_sfx_play(&sfx, name) < 0, "%s waits for its gap", name)
        MIX.HaltChannel(-1)
    }
    engine.game_sfx_step(&sfx, 1)
    testing.expect(t, engine.game_sfx_play(&sfx, "s99") >= 0, "the last one plays again after its gap")
    testing.expect(t, engine.game_sfx_play(&sfx, "nobody") < 0)

    // the same name again replaces the sound
    testing.expect(t, engine.game_sfx_add(&sfx, "s99", .Hit, variants = 3))
    testing.expect_value(t, len(sfx.defs), N)
    testing.expect_value(t, sfx.defs[N - 1].variants, 3)

    engine.game_sfx_destroy(&sfx)
    testing.expect_value(t, len(sfx.defs), 0)
    testing.expect(t, engine.game_sfx_play(&sfx, "s0") < 0, "nothing plays after destroy")
}
