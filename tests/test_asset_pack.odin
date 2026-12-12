package voidengine_test

import "core:os"
import "core:testing"
import engine "../src/core"

// Paths in a pack are relative to the build root; reads normalise slashes.
@(test)
test_asset_path_normalize :: proc(t: ^testing.T) {
    testing.expect_value(t, engine.asset_path_normalize("./assets\\ui//font.png"), "assets/ui/font.png")
    testing.expect_value(t, engine.asset_path_normalize("assets/models/../tex/a.png"), "assets/tex/a.png")
    testing.expect_value(t, engine.asset_path_normalize("assets/./a.bin"), "assets/a.bin")
}

// Build is deterministic and verifiable; a mounted pack serves its files
// (shadowing loose ones), other paths fall back to the disk, a damaged pack
// is refused, and models load through the pack (cgltf file callbacks).
@(test)
test_asset_pack_roundtrip :: proc(t: ^testing.T) {
    ROOT :: "/tmp/ve_vpak_test"
    root := ROOT
    os.remove_all(root)
    defer os.remove_all(root)
    os.make_directory_all(ROOT + "/vpak_test_assets/sub")
    _ = os.write_entire_file(ROOT + "/vpak_test_assets/a.txt", transmute([]u8)string("alpha"))
    _ = os.write_entire_file(ROOT + "/vpak_test_assets/sub/b.txt", transmute([]u8)string("bravo!"))
    king, kerr := os.read_entire_file_from_path("examples/templar3d/assets/quaternius_king.glb", context.temp_allocator)
    testing.expect(t, kerr == nil)
    _ = os.write_entire_file(ROOT + "/vpak_test_assets/sub/king.glb", king)

    out1 := ROOT + "/one.vpak"
    out2 := ROOT + "/two.vpak"
    dirs := [?]string{"vpak_test_assets"}
    n, ok := engine.asset_pack_build(root, dirs[:], out1)
    testing.expect(t, ok)
    testing.expect_value(t, n, 3)
    engine.asset_pack_build(root, dirs[:], out2)
    b1, _ := os.read_entire_file_from_path(out1, context.temp_allocator)
    b2, _ := os.read_entire_file_from_path(out2, context.temp_allocator)
    testing.expect(t, string(b1) == string(b2)) // byte-identical rebuild
    vn, vok := engine.asset_pack_verify(out1)
    testing.expect(t, vok)
    testing.expect_value(t, vn, 3)

    // a flipped byte in a file fails verification; a bad magic fails to mount
    bad := make([]u8, len(b1), context.temp_allocator)
    copy(bad, b1)
    bad[32] ~= 0xff // the first file starts at 32 (after the 20-byte header, 16-aligned)
    _ = os.write_entire_file(ROOT + "/bad.vpak", bad)
    _, bok := engine.asset_pack_verify(ROOT + "/bad.vpak")
    testing.expect(t, !bok)
    bad2 := make([]u8, len(b1), context.temp_allocator)
    copy(bad2, b1)
    bad2[0] = 'X'
    _ = os.write_entire_file(ROOT + "/bad2.vpak", bad2)
    testing.expect(t, !engine.asset_pack_mount(ROOT + "/bad2.vpak"))

    testing.expect(t, engine.asset_pack_mount(out1))
    defer engine.asset_pack_unmount_all()
    // the loose files are not where the paths point (cwd is the repo): only the pack has them
    d, rok := engine.asset_read("vpak_test_assets/sub/b.txt", context.temp_allocator)
    testing.expect(t, rok)
    testing.expect_value(t, string(d), "bravo!")
    d, rok = engine.asset_read("./vpak_test_assets\\a.txt", context.temp_allocator)
    testing.expect(t, rok)
    testing.expect_value(t, string(d), "alpha")
    testing.expect(t, engine.asset_exists("vpak_test_assets/sub/king.glb"))
    testing.expect(t, !engine.asset_exists("vpak_test_assets/missing.txt"))
    // disk fallback
    d, rok = engine.asset_read("examples/templar3d/assets/quaternius_king.glb", context.temp_allocator)
    testing.expect(t, rok && len(d) == len(king))

    m, mok := engine.r3d_model_load("vpak_test_assets/sub/king.glb")
    defer engine.r3d_model_destroy(&m)
    testing.expect(t, mok)
    testing.expect(t, len(m.prims) > 0 && len(m.skeleton.names) > 0 && len(m.clips) > 0)
}
