package voidengine

// ============================================================================
// craft: recipes over the Phase 1 Inventory (gameplay.odin). A recipe turns
// input stacks into one output stack, optionally only at a station (a
// campfire, a bench: the game says which stations are in reach). Crafting is
// all or nothing: either every input is there and they are all taken, or the
// inventory is not touched.
//
//   RECIPES := [?]Craft_Recipe{
//       {id = "axe", name = "Stone axe", inputs = {0 = {"wood", 3}, 1 = {"stone", 2}}, output = {"axe", 1}},
//       {id = "stew", name = "Berry stew", inputs = {0 = {"berries", 2}}, output = {"stew", 1}, station = "campfire"},
//   }
//   if craft_can(&inv, RECIPES[0], stations) { craft_make(&inv, RECIPES[0], stations) }
// ============================================================================

CRAFT_INPUTS :: 4

Craft_Recipe :: struct {
    id:      string,
    name:    string,
    inputs:  [CRAFT_INPUTS]Item_Stack, // unused entries have count 0
    output:  Item_Stack,
    station: string, // "" = anywhere
}

Craft_Check :: enum u8 { Ok, Missing, No_Station }

// Whether `stations` (the ones in reach) holds the recipe's station.
craft_station_ok :: proc(r: Craft_Recipe, stations: []string) -> bool {
    if r.station == "" { return true }
    for s in stations { if s == r.station { return true } }
    return false
}

craft_check :: proc(inv: ^Inventory, r: Craft_Recipe, stations: []string = nil) -> Craft_Check {
    if !craft_station_ok(r, stations) { return .No_Station }
    for in_, i in r.inputs {
        if in_.count <= 0 { continue }
        needed := in_.count
        for j in 0 ..< i {
            prev := r.inputs[j]
            if prev.id == in_.id && prev.count > 0 { needed += prev.count }
        }
        if inventory_count(inv, in_.id) < needed { return .Missing }
    }
    return .Ok
}

craft_can :: proc(inv: ^Inventory, r: Craft_Recipe, stations: []string = nil) -> bool {
    return craft_check(inv, r, stations) == .Ok
}

// How many of each input are still missing (count 0 for the ones there).
craft_missing :: proc(inv: ^Inventory, r: Craft_Recipe) -> (missing: [CRAFT_INPUTS]Item_Stack) {
    for in_, i in r.inputs {
        if in_.count <= 0 { continue }
        missing[i] = {in_.id, max(in_.count - inventory_count(inv, in_.id), 0)}
    }
    return
}

// Craft once: takes the inputs and adds the output, or changes nothing.
craft_make :: proc(inv: ^Inventory, r: Craft_Recipe, stations: []string = nil) -> bool {
    if !craft_can(inv, r, stations) { return false }
    for in_ in r.inputs { if in_.count > 0 { inventory_remove(inv, in_.id, in_.count) } }
    inventory_add(inv, r.output.id, max(r.output.count, 1))
    return true
}

// The recipes that can be made now (indices into recipes), in order.
craft_available :: proc(inv: ^Inventory, recipes: []Craft_Recipe, stations: []string, out: ^[dynamic]int) {
    clear(out)
    for r, i in recipes { if craft_can(inv, r, stations) { append(out, i) } }
}

craft_find :: proc(recipes: []Craft_Recipe, id: string) -> int {
    for r, i in recipes { if r.id == id { return i } }
    return -1
}
