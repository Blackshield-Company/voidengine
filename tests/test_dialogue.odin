package voidengine_test

import "core:testing"
import engine "../src/core"

TEST_DIALOGUE :: `
@start
bg room
show ana left smile
Ana: Hello, {name_count} times.
set trust += 2
* Ask about the key -> key ? trust >= 2
* Ask about the door -> door ? trust >= 5
* Leave -> bye
@key
cmd chime
Ana: It's under the mat.
set found = 1
goto bye
@door
Ana: Never.
@bye
if found -> happy
> She waves.
end
@happy
hide left
> You leave with the key.
end
`

// Dialogue: parse errors name unknown labels; the runner shows lines with
// interpolation, filters choices by condition, drives the stage and passes
// cmds through; the typewriter's first press completes the line; save in the
// middle and load into a fresh runner continues to the same ending.
@(test)
test_dialogue_script_choices_save :: proc(t: ^testing.T) {
    bad, bad_errs := engine.dialogue_parse("@a\ngoto nowhere\n")
    testing.expect_value(t, len(bad_errs), 1)
    for e in bad_errs { delete(e) }
    delete(bad_errs)
    engine.dialogue_script_destroy(&bad)

    s, errs := engine.dialogue_parse(TEST_DIALOGUE)
    defer engine.dialogue_script_destroy(&s)
    testing.expect_value(t, len(errs), 0)
    delete(errs)

    r: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&r)
    testing.expect(t, engine.dialogue_start(&r, &s, "start"))
    testing.expect_value(t, engine.dialogue_state(&r), engine.Dialogue_State.Line)
    testing.expect_value(t, r.speaker, "Ana")
    testing.expect_value(t, r.text, "Hello, 0 times.")
    testing.expect_value(t, r.bg, "room")
    testing.expect_value(t, r.slots[0].name, "ana")
    testing.expect_value(t, r.slots[0].expr, "smile")

    // typewriter: 5 chars after 0.5 s at 10 cps; the first press completes
    testing.expect_value(t, engine.dialogue_reveal(&r, 0.5, 10), "Hello")
    testing.expect(t, !engine.dialogue_advance(&r))
    testing.expect(t, engine.dialogue_revealed(&r))
    testing.expect(t, engine.dialogue_advance(&r))

    // trust is 2: the door choice (trust >= 5) is hidden
    testing.expect_value(t, engine.dialogue_state(&r), engine.Dialogue_State.Choice)
    choices := engine.dialogue_choices(&r)
    testing.expect_value(t, len(choices), 2)
    testing.expect_value(t, choices[0], "Ask about the key")

    // save at the menu, then pick the key path
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.dialogue_save(&r, &w)
    testing.expect(t, engine.dialogue_choose(&r, 0))
    testing.expect_value(t, r.text, "It's under the mat.")
    cmds := engine.dialogue_take_cmds(&r)
    testing.expect_value(t, len(cmds), 1)
    if len(cmds) == 1 { testing.expect_value(t, cmds[0], "chime") }
    for engine.dialogue_state(&r) == .Line { engine.dialogue_advance(&r); engine.dialogue_advance(&r) }
    testing.expect_value(t, engine.dialogue_state(&r), engine.Dialogue_State.End)
    testing.expect_value(t, engine.dialogue_var(&r, "found"), 1)
    testing.expect_value(t, r.slots[0].name, "")
    testing.expect_value(t, r.history[len(r.history) - 1].text, "You leave with the key.")

    // load the menu save into a fresh runner and take the same choice
    r2: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&r2)
    testing.expect(t, engine.dialogue_load(&r2, &s, w.buf[:]))
    testing.expect_value(t, engine.dialogue_state(&r2), engine.Dialogue_State.Choice)
    testing.expect_value(t, engine.dialogue_var(&r2, "trust"), 2)
    testing.expect_value(t, r2.slots[0].name, "ana")
    testing.expect(t, engine.dialogue_choose(&r2, 0))
    for engine.dialogue_state(&r2) == .Line { engine.dialogue_advance(&r2); engine.dialogue_advance(&r2) }
    testing.expect_value(t, engine.dialogue_state(&r2), engine.Dialogue_State.End)
    testing.expect_value(t, len(r2.history), len(r.history))
    testing.expect_value(t, r2.lines, r.lines)

    // a save against a different script is refused
    other, other_errs := engine.dialogue_parse("@start\nA: b\nend\n")
    defer engine.dialogue_script_destroy(&other)
    delete(other_errs)
    r3: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&r3)
    testing.expect(t, !engine.dialogue_load(&r3, &other, w.buf[:]))
}
