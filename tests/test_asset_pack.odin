package voidengine_test

import "core:os"
import "core:testing"
import engine "../src/core"

@(private = "file")
pack_u64 :: proc(b: []u8, at: int) -> u64 {
    v: u64
    for k in 0 ..< 8 { v |= u64(b[at + k]) << uint(k * 8) }
    return v
}

@(private = "file")
pack_put_u64 :: proc(b: []u8, at: int, v: u64) {
    for k in 0 ..< 8 { b[at + k] = u8(v >> uint(k * 8)) }
}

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
    overlap := [?]string{"vpak_test_assets", "vpak_test_assets/sub"}
    n2, ok2 := engine.asset_pack_build(root, overlap[:], out2)
    testing.expect(t, ok2 && n2 == 3) // overlapping roots do not duplicate entries
    missing_dirs := [?]string{"vpak_test_assets", "does_not_exist"}
    _, missing_ok := engine.asset_pack_build(root, missing_dirs[:], P(root, "missing.vpak"))
    testing.expect(t, !missing_ok)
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
    // An offset + size wrap is not a valid range.
    bad3 := make([]u8, len(b1), context.temp_allocator)
    copy(bad3, b1)
    index := int(pack_u64(bad3, 12))
    path_len := int(bad3[index]) | int(bad3[index + 1]) << 8
    pack_put_u64(bad3, index + 2 + path_len, max(u64))
    _ = os.write_entire_file(P(root, "bad3.vpak"), bad3)
    testing.expect(t, !engine.asset_pack_mount(P(root, "bad3.vpak")))
    _, bad3_verify := engine.asset_pack_verify(P(root, "bad3.vpak"))
    testing.expect(t, !bad3_verify)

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
    // Mounted reads verify the per-file hash just like standalone pack reads.
    changed := make([]u8, len(b1), context.temp_allocator)
    copy(changed, b1)
    changed[32] ~= 1
    testing.expect(t, os.write_entire_file(out1, changed) == nil)
    _, hash_ok := engine.asset_read("vpak_test_assets/a.txt", context.temp_allocator)
    testing.expect(t, !hash_ok)
    testing.expect(t, os.write_entire_file(out1, b1) == nil)

    m, mok := engine.r3d_model_load("vpak_test_assets/sub/king.glb")
    defer engine.r3d_model_destroy(&m)
    testing.expect(t, mok)
    testing.expect(t, len(m.prims) > 0 && len(m.skeleton.names) > 0 && len(m.clips) > 0)
}
