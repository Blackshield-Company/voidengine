package voidengine

// ============================================================================
// save — game save slots on disk, on top of serialize.odin's container.
//
//   dir := ve.game_data_dir("Blackshield", "mygame")     // per-user, created
//   w: ve.Ser_Writer; write_my_state(&w, &state)
//   ok := ve.save_write(dir, "slot1", MY_MAGIC, MY_VERSION, "Docks - 12 min", w.buf[:])
//   ...
//   s, err := ve.save_read(dir, "slot1", MY_MAGIC)
//   if err == .None { payload := ve.save_migrate(s.payload, s.version, MY_VERSION, MY_STEPS[:]) ... }
//
// A slot is <dir>/<slot>.sav: the checksummed container (magic, version,
// length, FNV-1a) around a short summary line (for load menus) and the game's
// payload. Writes are atomic: the new file is written next to the slot, the
// old one becomes <slot>.sav.bak, then the new one is renamed into place. A
// read that finds the slot missing or damaged falls back to the backup and
// says so (`recovered`), so a crash or power cut mid-save loses one save at
// most, never the game.
// ============================================================================

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

SAVE_EXT :: ".sav"
SAVE_MAX_SLOT_NAME :: 64

Save_Error :: enum u8 {
    None,
    Bad_Slot_Name, // empty, too long, or not [A-Za-z0-9_-]
    Not_Found,
    Damaged,       // truncated, wrong magic or bad checksum (and no usable backup)
    Write_Failed,
    Migration_Failed,
}

// A loaded slot. payload and summary borrow from `blob` (free with save_slot_destroy).
Save_Slot :: struct {
    slot:      string,
    version:   u32,
    summary:   string,
    payload:   []u8,
    recovered: bool, // read from the backup: the slot file was missing or damaged
    blob:      []u8,
}

// What a load menu shows, without keeping the payload.
Save_Info :: struct {
    slot:     string,
    version:  u32,
    summary:  string,
    modified: time.Time,
    size:     int,
    ok:       bool, // the slot (or its backup) opens with this magic
}

save_slot_destroy :: proc(s: ^Save_Slot) {
    delete(s.blob)
    delete(s.slot)
    s^ = {}
}

save_info_destroy :: proc(infos: []Save_Info) {
    for i in infos { delete(i.slot); delete(i.summary) }
    delete(infos)
}

save_slot_name_ok :: proc "contextless" (slot: string) -> bool {
    if len(slot) == 0 || len(slot) > SAVE_MAX_SLOT_NAME { return false }
    for c in transmute([]u8)slot {
        switch c {
        case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
        case: return false
        }
    }
    return true
}

// <dir>/<slot>.sav (temp allocator).
save_slot_path :: proc(dir, slot: string) -> string {
    p, _ := filepath.join({dir, strings.concatenate({slot, SAVE_EXT}, context.temp_allocator)}, context.temp_allocator)
    return p
}

// The bytes written to disk for one save (allocated with `allocator`).
save_encode :: proc(magic, version: u32, summary: string, payload: []u8, allocator := context.allocator) -> []u8 {
    w := Ser_Writer{buf = make([dynamic]u8, 0, len(summary) + len(payload) + 16, context.temp_allocator)}
    ser_write_string(&w, summary)
    ser_write_bytes(&w, payload)
    return ser_container_pack(magic, version, w.buf[:], allocator)
}

// Inverse of save_encode; summary and payload borrow from blob.
save_decode :: proc "contextless" (blob: []u8, magic: u32) -> (version: u32, summary: string, payload: []u8, ok: bool) {
    inner, v, err := ser_container_open(blob, magic)
    if err != .None { return 0, "", nil, false }
    r := ser_reader(inner)
    summary = ser_read_string(&r)
    payload = ser_read_bytes(&r)
    if r.err { return 0, "", nil, false }
    return v, summary, payload, true
}

// Write a slot atomically, keeping the previous save as <slot>.sav.bak.
save_write :: proc(dir, slot: string, magic, version: u32, summary: string, payload: []u8) -> Save_Error {
    if !save_slot_name_ok(slot) { return .Bad_Slot_Name }
    os.make_directory_all(dir)
    path := save_slot_path(dir, slot)
    tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
    bak := strings.concatenate({path, ".bak"}, context.temp_allocator)
    blob := save_encode(magic, version, summary, payload, context.temp_allocator)
    if os.write_entire_file(tmp, blob) != nil { os.remove(tmp); return .Write_Failed }
    if os.exists(path) {
        // only a slot that still opens replaces the backup: a damaged slot
        // must not push out the last good save
        if old, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
            if _, _, _, ok := save_decode(old, magic); ok {
                os.remove(bak)
                if os.rename(path, bak) != nil { os.remove(tmp); return .Write_Failed }
            }
        }
    }
    os.remove(path) // a damaged slot (renames over an existing file fail on some platforms)
    if os.rename(tmp, path) != nil { os.remove(tmp); return .Write_Failed }
    return .None
}

// Read a slot; falls back to the backup when the slot is missing or damaged.
save_read :: proc(dir, slot: string, magic: u32, allocator := context.allocator) -> (s: Save_Slot, err: Save_Error) {
    if !save_slot_name_ok(slot) { return {}, .Bad_Slot_Name }
    path := save_slot_path(dir, slot)
    bak := strings.concatenate({path, ".bak"}, context.temp_allocator)
    found := false
    for p, i in ([2]string{path, bak}) {
        blob, rerr := os.read_entire_file(p, allocator)
        if rerr != nil { continue }
        found = true
        v, summary, payload, ok := save_decode(blob, magic)
        if !ok { delete(blob, allocator); continue }
        return Save_Slot{slot = strings.clone(slot, allocator), version = v, summary = summary, payload = payload, recovered = i == 1, blob = blob}, .None
    }
    return {}, found ? .Damaged : .Not_Found
}

save_exists :: proc(dir, slot: string) -> bool {
    if !save_slot_name_ok(slot) { return false }
    path := save_slot_path(dir, slot)
    return os.exists(path) || os.exists(strings.concatenate({path, ".bak"}, context.temp_allocator))
}

// Remove a slot and its backup.
save_delete :: proc(dir, slot: string) -> Save_Error {
    if !save_slot_name_ok(slot) { return .Bad_Slot_Name }
    path := save_slot_path(dir, slot)
    os.remove(path)
    os.remove(strings.concatenate({path, ".bak"}, context.temp_allocator))
    return .None
}

// Every slot in dir (sorted by name), for load menus. Free with save_info_destroy.
save_list :: proc(dir: string, magic: u32, allocator := context.allocator) -> []Save_Info {
    out := make([dynamic]Save_Info, allocator)
    f, err := os.open(dir)
    if err != nil { return out[:] }
    defer os.close(f)
    entries, rerr := os.read_dir(f, -1, context.temp_allocator)
    if rerr != nil { return out[:] }
    // Primaries first, then backup-only slots: a missing primary must not hide a recoverable save.
    for backup_pass in 0 ..< 2 {
        for e in entries {
            backup := strings.has_suffix(e.name, SAVE_EXT + ".bak")
            if (backup_pass == 1) != backup { continue }
            suffix := backup ? SAVE_EXT + ".bak" : SAVE_EXT
            if !backup && !strings.has_suffix(e.name, suffix) { continue }
            slot := e.name[:len(e.name) - len(suffix)]
            if !save_slot_name_ok(slot) { continue }
            seen := false
            for old in out { if old.slot == slot { seen = true; break } }
            if seen { continue }
            info := Save_Info{slot = strings.clone(slot, allocator), modified = e.modification_time, size = int(e.size)}
            if s, serr := save_read(dir, slot, magic, context.temp_allocator); serr == .None {
                info.version = s.version
                info.summary = strings.clone(s.summary, allocator)
                info.ok = true
            }
            append(&out, info)
        }
    }
    // insertion sort by slot name (few slots)
    for i in 1 ..< len(out) {
        for j := i; j > 0 && out[j].slot < out[j - 1].slot; j -= 1 { out[j], out[j - 1] = out[j - 1], out[j] }
    }
    return out[:]
}

// One upgrade step: the payload of version v in, version v + 1 out.
Save_Migration :: #type proc(payload: []u8, allocator: runtime.Allocator) -> (out: []u8, ok: bool)

// Bring a payload from `from` up to `to` with steps[v - first] upgrading v to
// v + 1 (steps start at version `first`, default 1). Returns a copy even when
// no step runs. Fails for a payload newer than `to` or a missing step.
save_migrate :: proc(payload: []u8, from, to: u32, steps: []Save_Migration, first: u32 = 1, allocator := context.allocator) -> (out: []u8, err: Save_Error) {
    if from > to || from < first { return nil, .Migration_Failed }
    cur := make([]u8, len(payload), allocator)
    copy(cur, payload)
    for v := from; v < to; v += 1 {
        i := int(v - first)
        if i >= len(steps) || steps[i] == nil { delete(cur, allocator); return nil, .Migration_Failed }
        next, ok := steps[i](cur, allocator)
        delete(cur, allocator)
        if !ok { return nil, .Migration_Failed }
        cur = next
    }
    return cur, .None
}
