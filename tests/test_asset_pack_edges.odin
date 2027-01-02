package voidengine_test

import "core:os"
import "core:testing"
import engine "../src/core"

@(private = "file")
pack_edge_put_u32 :: proc(buf: []u8, at: int, v: u32) {
    for i in 0 ..< 4 { buf[at + i] = u8(v >> uint(i * 8)) }
}

@(private = "file")
pack_edge_put_u64 :: proc(buf: []u8, at: int, v: u64) {
    for i in 0 ..< 8 { buf[at + i] = u8(v >> uint(i * 8)) }
}

@(private = "file")
pack_edge_get_u64 :: proc(buf: []u8, at: int) -> (v: u64) {
    for i in 0 ..< 8 { v |= u64(buf[at + i]) << uint(i * 8) }
    return
}

@(private = "file")
pack_edge_clone :: proc(buf: []u8) -> []u8 {
    out := make([]u8, len(buf), context.temp_allocator)
    copy(out, buf)
    return out
}

// Direct open/read/close plus malformed indexes. Offset arithmetic must be
// checked before addition so a wrapping file range cannot become a slice.
@(test)
test_asset_pack_open_and_hostile_indexes :: proc(t: ^testing.T) {
    root := test_tmpdir(t, "vpak_edges")
    testing.expect(t, os.make_directory_all(test_tmpfile(root, "assets")) == nil)
    testing.expect(t, os.write_entire_file(test_tmpfile(root, "assets/a.txt"), transmute([]u8)string("alpha")) == nil)
    path := test_tmpfile(root, "one.vpak")
    dirs := [?]string{"assets"}
    n, built := engine.asset_pack_build(root, dirs[:], path)
    testing.expect(t, built && n == 1)

    pk, opened := engine.asset_pack_open(path)
    testing.expect(t, opened)
    if opened {
        testing.expect_value(t, len(pk.entries), 1)
        data, read := engine.asset_pack_read_file(&pk, "./assets\\a.txt", context.temp_allocator)
        testing.expect(t, read)
        testing.expect_value(t, string(data), "alpha")
        _, missing := engine.asset_pack_read_file(&pk, "assets/missing", context.temp_allocator)
        testing.expect(t, !missing)
    }
    engine.asset_pack_close(&pk)
    testing.expect(t, pk.file == nil && len(pk.entries) == 0 && len(pk.names) == 0)

    original, read_err := os.read_entire_file(path, context.temp_allocator)
    testing.expect(t, read_err == nil)
    index := int(pack_edge_get_u64(original, 12))

    version := pack_edge_clone(original)
    pack_edge_put_u32(version, 4, 2)
    version_path := test_tmpfile(root, "version.vpak")
    _ = os.write_entire_file(version_path, version)
    _, version_open := engine.asset_pack_open(version_path)
    testing.expect(t, !version_open)
    _, version_verify := engine.asset_pack_verify(version_path)
    testing.expect(t, !version_verify)

    no_index := pack_edge_clone(original)
    pack_edge_put_u64(no_index, 12, u64(len(no_index)))
    no_index_path := test_tmpfile(root, "no-index.vpak")
    _ = os.write_entire_file(no_index_path, no_index)
    _, no_index_open := engine.asset_pack_open(no_index_path)
    testing.expect(t, !no_index_open)
    _, no_index_verify := engine.asset_pack_verify(no_index_path)
    testing.expect(t, !no_index_verify)

    overflow := pack_edge_clone(original)
    entry := index + 2 + len("assets/a.txt")
    pack_edge_put_u64(overflow, entry, max(u64))
    pack_edge_put_u64(overflow, entry + 8, 2)
    overflow_path := test_tmpfile(root, "overflow.vpak")
    _ = os.write_entire_file(overflow_path, overflow)
    _, overflow_open := engine.asset_pack_open(overflow_path)
    testing.expect(t, !overflow_open)
    _, overflow_verify := engine.asset_pack_verify(overflow_path)
    testing.expect(t, !overflow_verify)

    past := pack_edge_clone(original)
    pack_edge_put_u64(past, 12, u64(len(past) + 1))
    past_path := test_tmpfile(root, "past.vpak")
    _ = os.write_entire_file(past_path, past)
    _, past_open := engine.asset_pack_open(past_path)
    testing.expect(t, !past_open)
    _, past_verify := engine.asset_pack_verify(past_path)
    testing.expect(t, !past_verify)
}
