package voidengine_test

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import engine "../src/core"

// game_find_root picks the first candidate that holds the marker, skips empty
// candidates, and returns "" when none does.
@(test)
test_game_find_root :: proc(t: ^testing.T) {
    base := test_tmpdir(t, "game_paths")
    a := filepath.join({base, "a"}, context.temp_allocator) or_else ""
    b := filepath.join({base, "b"}, context.temp_allocator) or_else ""
    os.make_directory_all(filepath.join({b, "assets"}, context.temp_allocator) or_else "")
    os.make_directory_all(a)
    testing.expect_value(t, engine.game_find_root({"", a, b}, "assets"), b)
    testing.expect_value(t, engine.game_find_root({b, a}, "assets"), b)
    testing.expect_value(t, engine.game_find_root({a}, "assets"), "")
    testing.expect_value(t, engine.game_find_root({}, "assets"), "")
}

// VE_DATA_DIR overrides the per-user data directory (and is created).
@(test)
test_game_data_dir_override :: proc(t: ^testing.T) {
    dir := test_tmpfile(test_tmpdir(t, "game_data_dir"), "x")
    os.set_env("VE_DATA_DIR", dir)
    defer os.unset_env("VE_DATA_DIR")
    got := engine.game_data_dir("org", "app", context.temp_allocator)
    testing.expect_value(t, got, strings.concatenate({dir, "/"}, context.temp_allocator))
    testing.expect(t, os.is_dir(dir))
}
