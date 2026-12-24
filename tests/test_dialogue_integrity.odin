package voidengine_test

import "core:testing"
import engine "../src/core"

// A save's script fingerprint covers every field that changes execution, not
// only spoken text. In particular, a changed constant or condition invalidates
// a save just as a changed line does.
@(test)
test_dialogue_hash_covers_execution_fields :: proc(t: ^testing.T) {
    base_source := "@start\nset trust = 1\nif trust >= 1 -> end\nshow ana left smile\n@end\nend\n"
    base, base_errs := engine.dialogue_parse(base_source)
    defer engine.dialogue_script_destroy(&base)
    testing.expect_value(t, len(base_errs), 0)
    delete(base_errs)
    base_hash := engine.dialogue_script_hash(&base)
    variants := []string{
        "@start\nset trust = 2\nif trust >= 1 -> end\nshow ana left smile\n@end\nend\n",
        "@start\nset other = 1\nif trust >= 1 -> end\nshow ana left smile\n@end\nend\n",
        "@start\nset trust += 1\nif trust >= 1 -> end\nshow ana left smile\n@end\nend\n",
        "@start\nset trust = 1\nif trust >= 2 -> end\nshow ana left smile\n@end\nend\n",
        "@start\nset trust = 1\nif trust >= 1 -> end\nshow ana right smile\n@end\nend\n",
        "@start\nset trust = 1\nif trust >= 1 -> end\nshow ana left frown\n@end\nend\n",
        "@start\nset trust = 1\nif trust >= 1 -> end\nshow bob left smile\n@end\nend\n",
    }
    for source in variants {
        other, errs := engine.dialogue_parse(source)
        testing.expect_value(t, len(errs), 0)
        delete(errs)
        testing.expectf(t, engine.dialogue_script_hash(&other) != base_hash, "unchanged hash for %q", source)
        engine.dialogue_script_destroy(&other)
    }

    original, errs1 := engine.dialogue_parse("@start\nset trust = 1\n> trust={trust}\nend\n")
    defer engine.dialogue_script_destroy(&original)
    delete(errs1)
    r: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&r)
    testing.expect(t, engine.dialogue_start(&r, &original, "start"))
    testing.expect_value(t, r.text, "trust=1")
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.dialogue_save(&r, &w)

    changed, errs2 := engine.dialogue_parse("@start\nset trust = 2\n> trust={trust}\nend\n")
    defer engine.dialogue_script_destroy(&changed)
    delete(errs2)
    loaded: engine.Dialogue_Runner
    defer engine.dialogue_runner_destroy(&loaded)
    testing.expect(t, !engine.dialogue_load(&loaded, &changed, w.buf[:]))

    engine.dialogue_set_var(&r, "name_count", 3)
    formatted := engine.dialogue_format(&r, "{name_count}/{missing}/{unterminated", context.temp_allocator)
    testing.expect_value(t, formatted, "3/0/{unterminated")
    slot, centre_ok := engine.dialogue_slot_parse("centre")
    testing.expect(t, centre_ok && slot == 1)
    _, slot_ok := engine.dialogue_slot_parse("middle")
    testing.expect(t, !slot_ok)
}
