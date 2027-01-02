package voidengine

// ============================================================================
// inventory_grid: slots for the bag (gameplay.odin's Inventory is the "how
// many of each item" view; Inv_Grid is where each stack sits). A grid of
// cols x rows bag slots plus optional equip slots that accept one item of a
// kind. Items are Item_Def rows of an Item_Db (name, description, a stats
// line, max stack, icon, equip kind). Every operation is plain logic with
// no rendering (ui_inventory.odin draws it), so it is unit tested:
//
//   inv_grid_add       fill matching stacks up to max_stack, then empty slots
//   inv_grid_move      a whole stack or part of one from a slot to a slot:
//                      into an empty slot (part: a split), onto the same item
//                      (merged up to max_stack, the rest stays), onto another
//                      item (whole stacks swap; a part cannot)
//   inv_grid_split     half of a stack into a free slot
//   inv_grid_from_inventory / inv_grid_to_inventory   sync with Inventory
//
// Equip slots are indices after the bag (inv_grid_equip_index). An item goes
// into an equip slot only if its equip kind matches, one at a time.
// ============================================================================

import "core:strings"

Item_Def :: struct {
    id:          string, // the Inventory id ("slime_gel")
    name:        string, // shown ("Slime gel")
    description: string,
    stats:       string, // one line of numbers for the tooltip ("+1 attack")
    max_stack:   int,    // 1 = does not stack
    icon:        Ui_Icon,
    color:       Ui_Color,
    image:       Ui_Image, // drawn instead of the icon when set
    equip:       u8,       // equip kind (0: cannot be equipped)
}

// Items of a game: definitions added in code or loaded by the game.
Item_Db :: struct {
    items: [dynamic]Item_Def,
}

item_db_add :: proc(db: ^Item_Db, def: Item_Def) -> int {
    d := def
    d.max_stack = clampv(d.max_stack, 1, int(max(i32)))
    if d.color == {} { d.color = {255, 255, 255, 255} }
    append(&db.items, d)
    return len(db.items) - 1
}

item_db_find :: proc(db: ^Item_Db, id: string) -> int {
    for d, i in db.items { if d.id == id { return i } }
    return -1
}

item_db_destroy :: proc(db: ^Item_Db) { delete(db.items); db^ = {} }

Inv_Slot :: struct {
    item:  i32, // Item_Db index, -1 empty
    count: i32,
}

INV_EMPTY :: Inv_Slot{item = -1}

Inv_Grid :: struct {
    cols, rows: int,
    slots:      [dynamic]Inv_Slot, // bag (cols * rows) then equip slots
    equip_kind: [dynamic]u8,       // per equip slot: the kind it accepts
    equip_name: [dynamic]string,   // per equip slot: its label ("Weapon")
}

inv_grid_make :: proc(cols, rows: int, allocator := context.allocator) -> (g: Inv_Grid) {
    g.cols, g.rows = max(cols, 1), max(rows, 1)
    g.slots = make([dynamic]Inv_Slot, g.cols * g.rows, allocator)
    for &s in g.slots { s = INV_EMPTY }
    g.equip_kind = make([dynamic]u8, allocator)
    g.equip_name = make([dynamic]string, allocator)
    return
}

inv_grid_destroy :: proc(g: ^Inv_Grid) {
    delete(g.slots); delete(g.equip_kind); delete(g.equip_name)
    g^ = {}
}

// Adds an equip slot that accepts items of `kind`; returns its slot index.
inv_grid_add_equip :: proc(g: ^Inv_Grid, kind: u8, label: string) -> int {
    append(&g.slots, INV_EMPTY)
    append(&g.equip_kind, kind)
    append(&g.equip_name, label)
    return len(g.slots) - 1
}

inv_grid_bag_size :: proc "contextless" (g: ^Inv_Grid) -> int { return g.cols * g.rows }
inv_grid_equip_count :: proc "contextless" (g: ^Inv_Grid) -> int { return len(g.slots) - g.cols * g.rows }
inv_grid_equip_index :: proc "contextless" (g: ^Inv_Grid, e: int) -> int { return g.cols * g.rows + e }
inv_grid_is_equip :: proc "contextless" (g: ^Inv_Grid, slot: int) -> bool { return slot >= g.cols * g.rows && slot < len(g.slots) }

inv_grid_valid :: proc "contextless" (g: ^Inv_Grid, slot: int) -> bool { return slot >= 0 && slot < len(g.slots) }

// Can this item sit in this slot (bag: any; equip: its kind)?
inv_grid_accepts :: proc(g: ^Inv_Grid, db: ^Item_Db, slot: int, item: i32) -> bool {
    if !inv_grid_valid(g, slot) { return false }
    if item < 0 || !inv_grid_is_equip(g, slot) { return true }
    k := g.equip_kind[slot - inv_grid_bag_size(g)]
    return int(item) < len(db.items) && db.items[item].equip == k && k != 0
}

@(private = "file")
inv_max :: proc(g: ^Inv_Grid, db: ^Item_Db, slot: int, item: i32) -> i32 {
    if item < 0 || int(item) >= len(db.items) { return 0 }
    if inv_grid_is_equip(g, slot) { return 1 }
    return i32(db.items[item].max_stack)
}

inv_grid_count :: proc(g: ^Inv_Grid, item: i32) -> int {
    n := 0
    for s in g.slots { if s.item == item { n += int(s.count) } }
    return n
}

// Adds count of an item to the bag (not equip slots): existing stacks fill
// up to max_stack first, then empty slots in order. Returns what did not fit.
inv_grid_add :: proc(g: ^Inv_Grid, db: ^Item_Db, item: i32, count: int) -> (left: int) {
    left = count
    if item < 0 || int(item) >= len(db.items) || count <= 0 { return }
    bag := inv_grid_bag_size(g)
    mx := i32(db.items[item].max_stack)
    for &s in g.slots[:bag] {
        if left <= 0 { break }
        if s.item != item || s.count >= mx { continue }
        n := i32(min(left, int(mx - s.count)))
        s.count += n
        left -= int(n)
    }
    for &s in g.slots[:bag] {
        if left <= 0 { break }
        if s.item >= 0 { continue }
        n := i32(min(left, int(mx)))
        s = {item, n}
        left -= int(n)
    }
    return
}

// Removes count of an item, from the last stacks first; false (no change)
// when there are fewer.
inv_grid_remove :: proc(g: ^Inv_Grid, item: i32, count: int) -> bool {
    if count <= 0 { return count == 0 }
    if inv_grid_count(g, item) < count { return false }
    left := i32(count)
    for i := len(g.slots) - 1; i >= 0 && left > 0; i -= 1 {
        s := &g.slots[i]
        if s.item != item { continue }
        n := min(left, s.count)
        s.count -= n
        left -= n
        if s.count == 0 { s^ = INV_EMPTY }
    }
    return true
}

Inv_Move :: enum u8 {
    None,    // nothing happened (bad slots, nothing there, does not fit)
    Moved,   // into an empty slot (the whole stack)
    Split,   // part of a stack into an empty slot
    Merged,  // onto the same item (count_moved may be less than asked: max stack)
    Swapped, // whole stacks traded places
}

// Moves count (0 or more than there is: all) from slot `from` to slot `to`.
inv_grid_move :: proc(g: ^Inv_Grid, db: ^Item_Db, from, to: int, count := 0) -> (res: Inv_Move, moved: int) {
    if !inv_grid_valid(g, from) || !inv_grid_valid(g, to) || from == to { return .None, 0 }
    a, b := &g.slots[from], &g.slots[to]
    if a.item < 0 || a.count <= 0 { return .None, 0 }
    n := count <= 0 || count >= int(a.count) ? a.count : i32(count)
    whole := n == a.count
    if !inv_grid_accepts(g, db, to, a.item) { return .None, 0 }
    switch {
    case b.item < 0:
        n = min(n, inv_max(g, db, to, a.item))
        b^ = {a.item, n}
        a.count -= n
        if a.count == 0 { a^ = INV_EMPTY; return .Moved, int(n) }
        return .Split, int(n)
    case b.item == a.item:
        room := inv_max(g, db, to, b.item) - b.count
        n = min(n, room)
        if n <= 0 { return .None, 0 }
        b.count += n
        a.count -= n
        if a.count == 0 { a^ = INV_EMPTY }
        return .Merged, int(n)
    case:
        // different items: only whole stacks swap, and each must fit where it goes
        if !whole || !inv_grid_accepts(g, db, from, b.item) { return .None, 0 }
        if b.count > inv_max(g, db, from, b.item) || a.count > inv_max(g, db, to, a.item) { return .None, 0 }
        a^, b^ = b^, a^
        return .Swapped, int(b.count)
    }
}

// Splits half (rounded down) of a stack into slot `to`, or the first empty
// bag slot when to < 0. Returns the slot it went to (-1: nothing to split or
// no room).
inv_grid_split :: proc(g: ^Inv_Grid, db: ^Item_Db, from: int, to := -1) -> int {
    if !inv_grid_valid(g, from) || g.slots[from].count < 2 { return -1 }
    dst := to
    if dst < 0 {
        for s, i in g.slots[:inv_grid_bag_size(g)] { if s.item < 0 { dst = i; break } }
    }
    if dst < 0 || !inv_grid_valid(g, dst) || g.slots[dst].item >= 0 { return -1 }
    res, _ := inv_grid_move(g, db, from, dst, int(g.slots[from].count / 2))
    return res == .Split ? dst : -1
}

// Sorts the bag: by item index, full stacks merged (equip slots stay).
inv_grid_sort :: proc(g: ^Inv_Grid, db: ^Item_Db) {
    bag := inv_grid_bag_size(g)
    totals := make([dynamic]int, len(db.items), context.temp_allocator)
    for s in g.slots[:bag] { if s.item >= 0 { totals[s.item] += int(s.count) } }
    for &s in g.slots[:bag] { s = INV_EMPTY }
    for n, item in totals { if n > 0 { inv_grid_add(g, db, i32(item), n) } }
}

// Places the counts of an Inventory into the bag (cleared first; equip
// slots keep what they hold and count). Unknown ids are skipped and listed
// in `unknown`; what does not fit is `overflow`.
inv_grid_from_inventory :: proc(g: ^Inv_Grid, db: ^Item_Db, inv: ^Inventory) -> (overflow, unknown: int) {
    bag := inv_grid_bag_size(g)
    for &s in g.slots[:bag] { s = INV_EMPTY }
    for st in inv.stacks {
        item := item_db_find(db, st.id)
        if item < 0 { unknown += 1; continue }
        n := st.count - inv_grid_count(g, i32(item)) // equipped ones are part of the count
        if n > 0 { overflow += inv_grid_add(g, db, i32(item), n) }
    }
    return
}

// Writes the grid's totals (bag and equip) into an Inventory.
inv_grid_to_inventory :: proc(g: ^Inv_Grid, db: ^Item_Db, inv: ^Inventory) {
    for s in inv.stacks { delete(s.id) }
    clear(&inv.stacks)
    for d, i in db.items {
        if n := inv_grid_count(g, i32(i)); n > 0 { inventory_add(inv, d.id, n) }
    }
}

// Saves slots by item id, so a save survives a reordered item list.
inv_grid_write :: proc(w: ^Ser_Writer, g: ^Inv_Grid, db: ^Item_Db) {
    ser_write_u32(w, u32(len(g.slots)))
    for s in g.slots {
        ser_write_string(w, s.item >= 0 ? db.items[s.item].id : "")
        ser_write_i32(w, s.count)
    }
}

// Reads over a grid of the same shape; unknown ids empty their slot.
inv_grid_read :: proc(r: ^Ser_Reader, g: ^Inv_Grid, db: ^Item_Db) -> bool {
    n := int(ser_read_u32(r))
    if r.err || n != len(g.slots) { return false }
    for i in 0 ..< n {
        id := ser_read_string(r)
        c := ser_read_i32(r)
        if r.err { return false }
        item := len(id) > 0 ? item_db_find(db, id) : -1
        g.slots[i] = item >= 0 && c > 0 ? Inv_Slot{i32(item), c} : INV_EMPTY
    }
    return true
}

// The tooltip text of an item: name, description and stats lines.
inv_item_tooltip :: proc(db: ^Item_Db, s: Inv_Slot, allocator := context.temp_allocator) -> string {
    if s.item < 0 || int(s.item) >= len(db.items) { return "" }
    d := db.items[s.item]
    b := strings.builder_make(allocator)
    strings.write_string(&b, d.name)
    if len(d.description) > 0 { strings.write_byte(&b, '\n'); strings.write_string(&b, d.description) }
    if len(d.stats) > 0 { strings.write_byte(&b, '\n'); strings.write_string(&b, d.stats) }
    return strings.to_string(b)
}
