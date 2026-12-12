package voidengine_test

import "core:os"
import "core:path/filepath"
import "core:testing"
import engine "../src/core"

// game_find_root picks the first candidate that holds the marker, skips empty
// candidates, and returns "" when none does.
@(test)
test_game_find_root :: proc(t: ^testing.T) {
    base := "/tmp/ve_game_paths_test"
    a := filepath.join({base, "a"}, context.temp_allocator) or_else ""
    b := filepath.join({base, "b"}, context.temp_allocator) or_else ""
    os.make_directory_all(filepath.join({b, "assets"}, context.temp_allocator) or_else "")
    os.make_directory_all(a)
    defer os.remove_all(base)
    testing.expect_value(t, engine.game_find_root({"", a, b}, "assets"), b)
    testing.expect_value(t, engine.game_find_root({b, a}, "assets"), b)
    testing.expect_value(t, engine.game_find_root({a}, "assets"), "")
    testing.expect_value(t, engine.game_find_root({}, "assets"), "")
}

// VE_DATA_DIR overrides the per-user data directory (and is created).
@(test)
test_game_data_dir_override :: proc(t: ^testing.T) {
    dir := "/tmp/ve_game_data_dir_test/x"
    os.set_env("VE_DATA_DIR", dir)
    defer os.unset_env("VE_DATA_DIR")
    defer os.remove_all("/tmp/ve_game_data_dir_test")
    got := engine.game_data_dir("org", "app", context.temp_allocator)
    testing.expect_value(t, got, "/tmp/ve_game_data_dir_test/x/")
    testing.expect(t, os.is_dir(dir))
}
