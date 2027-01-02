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
    root := test_tmpdir(t, "vpak")
    P :: proc(root, rel: string) -> string { return test_tmpfile(root, rel) }
    testing.expect(t, os.make_directory_all(P(root, "vpak_test_assets/sub")) == nil, "make the fixture dirs")
    testing.expect(t, os.write_entire_file(P(root, "vpak_test_assets/a.txt"), transmute([]u8)string("alpha")) == nil, "write a.txt")
    testing.expect(t, os.write_entire_file(P(root, "vpak_test_assets/sub/b.txt"), transmute([]u8)string("bravo!")) == nil, "write b.txt")
    king, kerr := os.read_entire_file_from_path("examples/templar3d/assets/quaternius_king.glb", context.temp_allocator)
    testing.expect(t, kerr == nil)
    testing.expect(t, os.write_entire_file(P(root, "vpak_test_assets/sub/king.glb"), king) == nil, "write king.glb")

    out1 := P(root, "one.vpak")
    out2 := P(root, "two.vpak")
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
    // the checks below poke at the first file's bytes: stop cleanly when the
    // pack came out empty (fixture not written or not found)
    if n != 3 || len(b1) <= 32 { testing.expectf(t, false, "pack holds %d files in %d bytes; want 3 files", n, len(b1)); return }

    // a flipped byte in a file fails verification; a bad magic fails to mount
    bad := make([]u8, len(b1), context.temp_allocator)
    copy(bad, b1)
    bad[32] ~= 0xff // the first file starts at 32 (after the 20-byte header, 16-aligned)
    _ = os.write_entire_file(P(root, "bad.vpak"), bad)
    _, bok := engine.asset_pack_verify(P(root, "bad.vpak"))
    testing.expect(t, !bok)
    bad2 := make([]u8, len(b1), context.temp_allocator)
    copy(bad2, b1)
    bad2[0] = 'X'
    _ = os.write_entire_file(P(root, "bad2.vpak"), bad2)
    testing.expect(t, !engine.asset_pack_mount(P(root, "bad2.vpak")))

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

// A header that claims more files than the index has room for is refused
// before anything is allocated for them, and an empty file is a file.
@(test)
test_asset_pack_hostile_and_empty :: proc(t: ^testing.T) {
    root := test_tmpdir(t, "vpak_hostile")
    testing.expect(t, os.make_directory_all(test_tmpfile(root, "d")) == nil)
    testing.expect(t, os.write_entire_file(test_tmpfile(root, "d/empty.txt"), []u8{}) == nil)
    testing.expect(t, os.write_entire_file(test_tmpfile(root, "d/one.txt"), "1") == nil)
    out := test_tmpfile(root, "p.vpak")
    n, ok := engine.asset_pack_build(root, {"d"}, out)
    testing.expect(t, ok && n == 2)

    pk, pok := engine.asset_pack_open(out)
    testing.expect(t, pok)
    data, rok := engine.asset_pack_read_file(&pk, "d/empty.txt", context.temp_allocator)
    testing.expect(t, rok && len(data) == 0)
    data, rok = engine.asset_pack_read_file(&pk, "d/one.txt", context.temp_allocator)
    testing.expect(t, rok && string(data) == "1")
    engine.asset_pack_close(&pk)
    _, vok := engine.asset_pack_verify(out)
    testing.expect(t, vok)

    good, err := os.read_entire_file(out, context.temp_allocator)
    testing.expect(t, err == nil)
    for count in ([]u32{3, 1 << 16, 1 << 31, max(u32)}) {
        bad := make([]u8, len(good), context.temp_allocator)
        copy(bad, good)
        for i in 0 ..< 4 { bad[8 + i] = u8(count >> uint(i * 8)) }
        path := test_tmpfile(root, "bad.vpak")
        testing.expect(t, os.write_entire_file(path, bad) == nil)
        m, mok := engine.asset_pack_open(path)
        testing.expectf(t, !mok, "%d files", count)
        if mok { engine.asset_pack_close(&m) }
    }
    for cut in 0 ..< len(good) { // a download that stopped early
        path := test_tmpfile(root, "cut.vpak")
        testing.expect(t, os.write_entire_file(path, good[:cut]) == nil)
        m, mok := engine.asset_pack_open(path)
        testing.expectf(t, !mok, "%d of %d bytes", cut, len(good))
        if mok { engine.asset_pack_close(&m) }
    }
}
