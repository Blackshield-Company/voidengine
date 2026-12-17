package voidengine

// Asset packs: a game's run-time files in one file (data.vpak) instead of a
// loose assets/ tree, so a shipped build has fewer files to scan, copy and
// tamper with, and loading does not depend on the case or layout of the
// player's file system. Loaders read through asset_read: mounted packs first
// (the latest mount wins), then the disk, so development keeps loose files and
// a packaged build swaps in the pack with no code change. game_enter_dir
// mounts <assets>/data.vpak when there is one; tools/package.sh --pack builds
// it (asset_pack_build) from assets/ and scenes/, keeping the paths games
// already use ("assets/hero.glb").
//
// Format (little endian): "VPAK" magic, u32 version, u32 file count, u64 index
// offset; the file bytes, each 16-byte aligned; then the index, sorted by path:
// per file u16 path length + path (relative, '/' separated), u64 offset,
// u64 size, u64 FNV-1a hash of the bytes. Stored uncompressed: files are read
// straight from the pack (one seek and read each), and PNG / OGG / GLB are
// already compressed.

import "base:runtime"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "vendor:cgltf"

ASSET_PACK_MAGIC :: u32(0x4B415056) // "VPAK"
ASSET_PACK_VERSION :: u32(1)
ASSET_PACK_FILE :: "data.vpak"
ASSET_PACK_MAX_MOUNTS :: 8

Asset_Pack_Entry :: struct {
    path:   string,
    offset: u64,
    size:   u64,
    hash:   u64,
}

Asset_Pack :: struct {
    path:    string,
    file:    ^os.File,
    entries: []Asset_Pack_Entry, // sorted by path
    names:   []u8,               // backing store of the entry paths
}

@(private = "file")
asset_packs: [ASSET_PACK_MAX_MOUNTS]Asset_Pack
@(private = "file")
asset_pack_count: int

// "./a\b//c.png" -> "a/b/c.png" (temp allocator).
asset_path_normalize :: proc(path: string) -> string {
    p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
    for strings.has_prefix(p, "./") { p = p[2:] }
    for strings.contains(p, "//") { p, _ = strings.replace_all(p, "//", "/", context.temp_allocator) }
    if strings.contains(p, "/./") { p, _ = strings.replace_all(p, "/./", "/", context.temp_allocator) }
    // fold "dir/../" so cgltf's joined buffer paths match the index
    if strings.contains(p, "../") {
        parts := strings.split(p, "/", context.temp_allocator)
        out := make([dynamic]string, 0, len(parts), context.temp_allocator)
        for s in parts {
            if s == ".." && len(out) > 0 && out[len(out) - 1] != ".." { pop(&out); continue }
            append(&out, s)
        }
        p = strings.join(out[:], "/", context.temp_allocator)
    }
    return p
}

asset_pack_hash :: proc "contextless" (data: []u8) -> u64 { return hash.fnv64a(data) }

// Pack every file under root/dirs[i] (recursively, sorted, deterministic)
// into `out`, with paths relative to root ("assets/hero.glb"). An existing
// data.vpak inside them is skipped. Returns the file count.
asset_pack_build :: proc(root: string, dirs: []string, out: string) -> (files: int, ok: bool) {
    paths := make([dynamic]string, context.temp_allocator)
    for d in dirs { if !asset_pack_collect(root, asset_path_normalize(d), &paths) { return 0, false } }
    dir := root
    for &p in paths { p = asset_path_normalize(p) } // "./a" (a pack of ".") -> "a"
    slice.sort(paths[:])
    // Overlapping input directories contribute each relative path only once.
    unique := 0
    for p, i in paths {
        if i > 0 && p == paths[i - 1] { continue }
        paths[unique] = p
        unique += 1
    }
    resize(&paths, unique)
    buf := make([dynamic]u8, context.temp_allocator)
    w32 :: proc(b: ^[dynamic]u8, v: u32) { x := transmute([4]u8)v; append(b, ..x[:]) }
    w64 :: proc(b: ^[dynamic]u8, v: u64) { x := transmute([8]u8)v; append(b, ..x[:]) }
    w32(&buf, ASSET_PACK_MAGIC); w32(&buf, ASSET_PACK_VERSION); w32(&buf, u32(len(paths))); w64(&buf, 0)
    entries := make([]Asset_Pack_Entry, len(paths), context.temp_allocator)
    for p, i in paths {
        full, _ := filepath.join({dir, p}, context.temp_allocator)
        data, err := os.read_entire_file_from_path(full, context.temp_allocator)
        if err != nil { return 0, false }
        for len(buf) % 16 != 0 { append(&buf, 0) }
        entries[i] = {path = p, offset = u64(len(buf)), size = u64(len(data)), hash = asset_pack_hash(data)}
        append(&buf, ..data)
    }
    index := u64(len(buf))
    for e in entries {
        x := transmute([2]u8)u16(len(e.path)); append(&buf, ..x[:])
        append(&buf, e.path)
        w64(&buf, e.offset); w64(&buf, e.size); w64(&buf, e.hash)
    }
    idx := transmute([8]u8)index
    copy(buf[12:20], idx[:])
    tmp := strings.concatenate({out, ".tmp"}, context.temp_allocator)
    if os.write_entire_file(tmp, buf[:]) != nil { os.remove(tmp); return 0, false }
    os.remove(out)
    if os.rename(tmp, out) != nil { os.remove(tmp); return 0, false }
    return len(paths), true
}

@(private = "file")
asset_pack_collect :: proc(root, rel: string, out: ^[dynamic]string) -> bool {
    dir, _ := filepath.join({root, rel}, context.temp_allocator)
    f, err := os.open(dir)
    if err != nil { return false }
    defer os.close(f)
    infos, rerr := os.read_all_directory(f, context.temp_allocator)
    if rerr != nil { return false }
    for fi in infos {
        name := fi.name
        if name == ASSET_PACK_FILE || strings.has_suffix(name, ".tmp") { continue }
        r := len(rel) > 0 ? strings.concatenate({rel, "/", name}, context.temp_allocator) : strings.clone(name, context.temp_allocator)
        if fi.type == .Directory { if !asset_pack_collect(root, r, out) { return false } } else { append(out, r) }
    }
    return true
}

// Mount a pack (it stays open until asset_pack_unmount_all). Later mounts
// shadow earlier ones and loose files.
asset_pack_mount :: proc(path: string) -> bool {
    if asset_pack_count >= ASSET_PACK_MAX_MOUNTS { return false }
    pk, ok := asset_pack_open(path)
    if !ok { return false }
    asset_packs[asset_pack_count] = pk
    asset_pack_count += 1
    return true
}

// Open a pack on its own, without mounting it (runtime mods read their
// archive this way: mod.odin); close it with asset_pack_close.
asset_pack_open :: proc(path: string) -> (pk: Asset_Pack, ok: bool) {
    f, err := os.open(path)
    if err != nil { return }
    head: [20]u8
    if n, rerr := os.read_at(f, head[:], 0); rerr != nil || n != 20 { os.close(f); return }
    magic := (transmute([^]u32)&head[0])[0]
    version := (transmute([^]u32)&head[4])[0]
    count := int((transmute([^]u32)&head[8])[0])
    index := (transmute([^]u64)&head[12])[0]
    size, serr := os.file_size(f)
    if magic != ASSET_PACK_MAGIC || version != ASSET_PACK_VERSION || serr != nil || index > u64(size) { os.close(f); return }
    names := make([]u8, int(u64(size) - index))
    if n, rerr := os.read_at(f, names, i64(index)); rerr != nil || n != len(names) { delete(names); os.close(f); return }
    if u64(count) > u64(len(names)) / 26 { delete(names); os.close(f); return }
    entries := make([]Asset_Pack_Entry, count)
    at := 0
    bad := false
    prev := ""
    for i in 0 ..< count {
        if at + 2 > len(names) { bad = true; break }
        l := int((transmute([^]u16)&names[at])[0]); at += 2
        if at + l + 24 > len(names) { bad = true; break }
        e := &entries[i]
        e.path = string(names[at:at + l]); at += l
        e.offset = (transmute([^]u64)&names[at])[0]
        e.size = (transmute([^]u64)&names[at + 8])[0]
        e.hash = (transmute([^]u64)&names[at + 16])[0]
        at += 24
        if e.offset > index || e.size > index - e.offset || (i > 0 && e.path <= prev) { bad = true; break }
        prev = e.path
    }
    if bad { delete(entries); delete(names); os.close(f); return }
    return {path = strings.clone(path), file = f, entries = entries, names = names}, true
}

asset_pack_close :: proc(pk: ^Asset_Pack) {
    if pk.file != nil { os.close(pk.file) }
    delete(pk.entries); delete(pk.names); delete(pk.path)
    pk^ = {}
}

// One file of an open pack (the caller owns the bytes).
asset_pack_read_file :: proc(pk: ^Asset_Pack, path: string, allocator := context.allocator) -> (data: []u8, ok: bool) {
    p := asset_path_normalize(path)
    j, found := slice.binary_search_by(pk.entries, p, proc(e: Asset_Pack_Entry, key: string) -> slice.Ordering {
        return slice.cmp(e.path, key)
    })
    if !found { return nil, false }
    e := &pk.entries[j]
    data = make([]u8, int(e.size), allocator)
    n, err := os.read_at(pk.file, data, i64(e.offset))
    if err != nil || n != len(data) || asset_pack_hash(data) != e.hash { delete(data, allocator); return nil, false }
    return data, true
}

asset_pack_unmount_all :: proc() {
    for i in 0 ..< asset_pack_count {
        p := &asset_packs[i]
        os.close(p.file)
        delete(p.entries); delete(p.names); delete(p.path)
        p^ = {}
    }
    asset_pack_count = 0
}

asset_pack_mounted :: proc() -> int { return asset_pack_count }

@(private = "file")
asset_pack_find :: proc(path: string) -> (^Asset_Pack, ^Asset_Pack_Entry) {
    if asset_pack_count == 0 { return nil, nil }
    p := asset_path_normalize(path)
    for i := asset_pack_count - 1; i >= 0; i -= 1 {
        pk := &asset_packs[i]
        j, found := slice.binary_search_by(pk.entries, p, proc(e: Asset_Pack_Entry, key: string) -> slice.Ordering {
            return slice.cmp(e.path, key)
        })
        if found { return pk, &pk.entries[j] }
    }
    return nil, nil
}

// The bytes of an asset: from a mounted pack when it holds `path`, else from
// the disk. The caller owns the result (allocator).
asset_read :: proc(path: string, allocator := context.allocator) -> (data: []u8, ok: bool) {
    if pk, e := asset_pack_find(path); e != nil {
        return asset_pack_read_file(pk, path, allocator)
    }
    d, err := os.read_entire_file_from_path(path, allocator)
    return d, err == nil
}

asset_exists :: proc(path: string) -> bool {
    if _, e := asset_pack_find(path); e != nil { return true }
    return os.exists(path)
}

// Check every file of a pack against its hash (packaging and tests).
asset_pack_verify :: proc(path: string) -> (files: int, ok: bool) {
    data, err := os.read_entire_file_from_path(path, context.temp_allocator)
    if err != nil || len(data) < 20 { return 0, false }
    if (transmute([^]u32)&data[0])[0] != ASSET_PACK_MAGIC || (transmute([^]u32)&data[4])[0] != ASSET_PACK_VERSION { return 0, false }
    count := int((transmute([^]u32)&data[8])[0])
    at := (transmute([^]u64)&data[12])[0]
    if at > u64(len(data)) { return 0, false }
    prev := ""
    for _ in 0 ..< count {
        if at + 2 > u64(len(data)) { return 0, false }
        l := int((transmute([^]u16)&data[at])[0]); at += 2
        if at + u64(l) + 24 > u64(len(data)) { return 0, false }
        p := string(data[at:at + u64(l)]); at += u64(l)
        off := (transmute([^]u64)&data[at])[0]
        size := (transmute([^]u64)&data[at + 8])[0]
        h := (transmute([^]u64)&data[at + 16])[0]
        at += 24
        if off > u64(len(data)) || size > u64(len(data)) - off || p <= prev { return 0, false }
        if asset_pack_hash(data[off:off + size]) != h { return 0, false }
        prev = p
        files += 1
    }
    return files, true
}

// cgltf file callbacks, so models and their external buffers load through
// asset_read (packs or disk).
asset_cgltf_file_options :: proc() -> cgltf.file_options {
    return {read = asset_cgltf_read, release = asset_cgltf_release}
}

@(private = "file")
asset_cgltf_read :: proc "c" (mo: ^cgltf.memory_options, fo: ^cgltf.file_options, path: cstring, size: ^uint, data: ^rawptr) -> cgltf.result {
    context = runtime.default_context()
    bytes, ok := asset_read(string(path), runtime.heap_allocator())
    if !ok { return .file_not_found }
    expected := int(size^)
    if expected > 0 && len(bytes) < expected {
        delete(bytes, runtime.heap_allocator())
        return .data_too_short
    }
    size^ = uint(len(bytes))
    data^ = raw_data(bytes)
    return .success
}

@(private = "file")
asset_cgltf_release :: proc "c" (mo: ^cgltf.memory_options, fo: ^cgltf.file_options, data: rawptr) {
    context = runtime.default_context()
    if data != nil { free(data, runtime.heap_allocator()) }
}

// The index of mounted pack i (0 = first mounted), for tools and debugging.
asset_pack_entries :: proc(i: int) -> []Asset_Pack_Entry {
    if i < 0 || i >= asset_pack_count { return nil }
    return asset_packs[i].entries
}
