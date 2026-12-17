package voidengine_test

import "base:runtime"
import "core:os"
import "core:testing"
import engine "../src/core"

@(private="file")
SAVE_MAGIC :: u32(0x54534554) // "TEST"


@(test)
test_save_roundtrip_and_backup :: proc(t: ^testing.T) {
    dir := test_tmpfile(test_tmpdir(t, "save_a"), "saves") // save_write makes the folder
    testing.expect_value(t, engine.save_write(dir, "slot1", SAVE_MAGIC, 3, "Chapel - 1 min", transmute([]u8)string("first")), engine.Save_Error.None)
    testing.expect_value(t, engine.save_write(dir, "slot1", SAVE_MAGIC, 3, "Chapel - 2 min", transmute([]u8)string("second")), engine.Save_Error.None)
    s, err := engine.save_read(dir, "slot1", SAVE_MAGIC)
    testing.expect_value(t, err, engine.Save_Error.None)
    testing.expect_value(t, string(s.payload), "second")
    testing.expect_value(t, s.summary, "Chapel - 2 min")
    testing.expect_value(t, s.version, 3)
    testing.expect(t, !s.recovered)
    engine.save_slot_destroy(&s)

    // damage the slot: the read falls back to the backup (the first save)
    path := engine.save_slot_path(dir, "slot1")
    data, _ := os.read_entire_file(path, context.temp_allocator)
    data[len(data) - 1] ~= 0xff
    _ = os.write_entire_file(path, data)
    s, err = engine.save_read(dir, "slot1", SAVE_MAGIC)
    testing.expect_value(t, err, engine.Save_Error.None)
    testing.expect_value(t, string(s.payload), "first")
    testing.expect(t, s.recovered)
    engine.save_slot_destroy(&s)

    // saving over a damaged slot keeps the good backup
    testing.expect_value(t, engine.save_write(dir, "slot1", SAVE_MAGIC, 3, "third", transmute([]u8)string("third")), engine.Save_Error.None)
    s, err = engine.save_read(dir, "slot1", SAVE_MAGIC)
    testing.expect_value(t, string(s.payload), "third")
    engine.save_slot_destroy(&s)
    os.remove(path) // lose the slot: the backup is still the last good save before the damage
    s, err = engine.save_read(dir, "slot1", SAVE_MAGIC)
    testing.expect_value(t, string(s.payload), "first")
    testing.expect(t, s.recovered)
    engine.save_slot_destroy(&s)

    // wrong magic, missing slot, bad names
    _, err = engine.save_read(dir, "slot1", 0x1234)
    testing.expect_value(t, err, engine.Save_Error.Damaged)
    _, err = engine.save_read(dir, "nope", SAVE_MAGIC)
    testing.expect_value(t, err, engine.Save_Error.Not_Found)
    testing.expect_value(t, engine.save_write(dir, "../evil", SAVE_MAGIC, 1, "", nil), engine.Save_Error.Bad_Slot_Name)
    testing.expect_value(t, engine.save_write(dir, "", SAVE_MAGIC, 1, "", nil), engine.Save_Error.Bad_Slot_Name)
}

@(test)
test_save_list_and_delete :: proc(t: ^testing.T) {
    dir := test_tmpfile(test_tmpdir(t, "save_b"), "saves")
    engine.save_write(dir, "b", SAVE_MAGIC, 1, "second", nil)
    engine.save_write(dir, "a", SAVE_MAGIC, 2, "first", transmute([]u8)string("x"))
    _ = os.write_entire_file(test_tmpfile(dir, "junk.sav"), "not a save")
    infos := engine.save_list(dir, SAVE_MAGIC)
    defer engine.save_info_destroy(infos)
    testing.expect_value(t, len(infos), 3)
    testing.expect_value(t, infos[0].slot, "a")
    testing.expect_value(t, infos[0].summary, "first")
    testing.expect_value(t, infos[0].version, 2)
    testing.expect(t, infos[0].ok && infos[1].ok)
    testing.expect_value(t, infos[2].slot, "junk")
    testing.expect(t, !infos[2].ok)
    testing.expect(t, engine.save_exists(dir, "a"))
    engine.save_delete(dir, "a")
    testing.expect(t, !engine.save_exists(dir, "a"))
    // A backup with no primary still appears in the load menu.
    engine.save_write(dir, "backup", SAVE_MAGIC, 4, "older", transmute([]u8)string("old"))
    engine.save_write(dir, "backup", SAVE_MAGIC, 4, "newer", transmute([]u8)string("new"))
    os.remove(engine.save_slot_path(dir, "backup"))
    recovered := engine.save_list(dir, SAVE_MAGIC)
    defer engine.save_info_destroy(recovered)
    found := false
    for info in recovered { if info.slot == "backup" { found = info.ok && info.summary == "older" && info.version == 4 } }
    testing.expect(t, found)
}

@(private="file")
add_byte :: proc(p: []u8, a: runtime.Allocator) -> ([]u8, bool) {
    out := make([]u8, len(p) + 1, a)
    copy(out, p)
    out[len(p)] = u8(len(p))
    return out, true
}

@(test)
test_save_migrate :: proc(t: ^testing.T) {
    steps := []engine.Save_Migration{add_byte, add_byte, add_byte}
    out, err := engine.save_migrate([]u8{9}, 1, 4, steps)
    testing.expect_value(t, err, engine.Save_Error.None)
    testing.expect_value(t, len(out), 4)
    testing.expect_value(t, out[3], 3)
    delete(out)
    out, err = engine.save_migrate([]u8{9}, 4, 4, steps)
    testing.expect_value(t, len(out), 1)
    delete(out)
    _, err = engine.save_migrate([]u8{9}, 5, 4, steps)
    testing.expect_value(t, err, engine.Save_Error.Migration_Failed)
    _, err = engine.save_migrate([]u8{9}, 1, 5, steps)
    testing.expect_value(t, err, engine.Save_Error.Migration_Failed)
}
