package roguelike

// Meta progression between runs (the roguelite part): what the player has
// done across runs, kept in the save folder (engine save.odin, slot "meta")
// and the unlocks it earns. Each unlock changes how a new run starts:
//   Satchel    reach floor 2 once   -> start with a potion
//   Vigor      reach floor 4 once   -> +8 max hp
//   Whetstone  win once             -> +1 attack
// Shots and headless runs keep the meta in memory and never touch the folder.

import "core:fmt"
import ve "voidengine:core"

Meta_Unlock :: enum u8 { Satchel, Vigor, Whetstone }
Meta_Unlocks :: bit_set[Meta_Unlock; u8]

UNLOCK_NAMES := [Meta_Unlock]string{.Satchel = "Satchel: start with a potion", .Vigor = "Vigor: +8 max hp", .Whetstone = "Whetstone: +1 attack"}

Meta :: struct {
    runs, wins, best_depth, deaths, gold_total, kills_total: int,
    unlocks: Meta_Unlocks,
}

META_MAGIC :: u32(0x544d4c52) // "RLMT"
META_VERSION :: u32(1)
META_SLOT :: "meta"

// Fold a finished run into the meta; returns the unlocks earned by it.
meta_after_run :: proc(m: ^Meta, g: ^Game) -> (earned: Meta_Unlocks) {
    m.runs += 1
    if g.won { m.wins += 1 } else { m.deaths += 1 }
    m.best_depth = max(m.best_depth, g.depth)
    m.gold_total += g.gold
    m.kills_total += g.kills
    want: Meta_Unlocks
    if m.best_depth >= 2 { want += {.Satchel} }
    if m.best_depth >= 4 { want += {.Vigor} }
    if m.wins >= 1 { want += {.Whetstone} }
    earned = want - m.unlocks
    m.unlocks += want
    return
}

meta_encode :: proc(m: Meta, allocator := context.allocator) -> []u8 {
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    for v in ([?]int{m.runs, m.wins, m.best_depth, m.deaths, m.gold_total, m.kills_total}) { ve.ser_write_i32(&w, i32(v)) }
    ve.ser_write_u8(&w, transmute(u8)m.unlocks)
    return ve.save_encode(META_MAGIC, META_VERSION, meta_summary(m), w.buf[:], allocator)
}

meta_decode :: proc(blob: []u8) -> (m: Meta, ok: bool) {
    version, _, payload, decoded := ve.save_decode(blob, META_MAGIC)
    if !decoded || version != META_VERSION { return }
    r := ve.ser_reader(payload)
    v: [6]int
    for &x in v { x = int(ve.ser_read_i32(&r)) }
    m.runs, m.wins, m.best_depth, m.deaths, m.gold_total, m.kills_total = v[0], v[1], v[2], v[3], v[4], v[5]
    m.unlocks = transmute(Meta_Unlocks)ve.ser_read_u8(&r)
    ok = !r.err && r.pos == len(payload)
    return
}

meta_summary :: proc(m: Meta) -> string {
    return fmt.tprintf("%d runs, %d wins, best floor %d", m.runs, m.wins, m.best_depth)
}

meta_load :: proc(dir: string) -> (m: Meta) {
    if len(dir) == 0 { return }
    slot, err := ve.save_read(dir, META_SLOT, META_MAGIC)
    if err != .None { return }
    defer ve.save_slot_destroy(&slot)
    blob := ve.save_encode(META_MAGIC, slot.version, "", slot.payload, context.temp_allocator)
    m, _ = meta_decode(blob)
    return
}

meta_save :: proc(dir: string, m: Meta) -> bool {
    if len(dir) == 0 { return false }
    w: ve.Ser_Writer
    defer ve.ser_writer_destroy(&w)
    for v in ([?]int{m.runs, m.wins, m.best_depth, m.deaths, m.gold_total, m.kills_total}) { ve.ser_write_i32(&w, i32(v)) }
    ve.ser_write_u8(&w, transmute(u8)m.unlocks)
    return ve.save_write(dir, META_SLOT, META_MAGIC, META_VERSION, meta_summary(m), w.buf[:]) == .None
}
