package voidengine

// Card piles for deck-builders, card battlers and other card games: a draw
// pile, a hand, a discard pile and an exhaust pile of the game's card ids, a
// seeded shuffle, drawing that reshuffles the discard pile when the draw pile
// runs out, a hand limit (cards drawn into a full hand are discarded), playing
// to any pile, gaining and removing cards, energy, save / load and a hash.
// Card meaning (cost, effects, targets) stays with the game: ids index its
// own table.
//
//   d := card_deck_make({0, 0, 0, 1, 1, 2}, seed)   // all in the draw pile, shuffled
//   card_draw(&d, 5)
//   id := card_play(&d, hand_index)                 // to the discard pile
//   card_play(&d, i, .Exhaust)                      // removed for this fight
//   card_discard_hand(&d)                           // end of turn
//   card_deck_reset(&d)                             // after a fight: all back, shuffled
// The top of the draw pile is its last element.

Card_Pile :: enum u8 { Draw, Hand, Discard, Exhaust }

Card_Deck :: struct {
    piles:    [Card_Pile][dynamic]u16,
    hand_max: int,
    rng:      Rng,
    shuffles: int, // times the discard pile became the draw pile
    burned:   int, // cards drawn into a full hand (went to the discard pile)
}

card_deck_make :: proc(cards: []u16, seed: u64, hand_max := 10, allocator := context.allocator) -> Card_Deck {
    d := Card_Deck{hand_max = hand_max, rng = rng_make(seed)}
    for &p in d.piles { p = make([dynamic]u16, allocator) }
    append(&d.piles[.Draw], ..cards)
    card_shuffle(&d.rng, d.piles[.Draw][:])
    return d
}

card_deck_destroy :: proc(d: ^Card_Deck) {
    for &p in d.piles { delete(p) }
    d^ = {}
}

// Fisher-Yates with the given generator.
card_shuffle :: proc(rng: ^Rng, cards: []u16) {
    for i := len(cards) - 1; i > 0; i -= 1 {
        j := rng_range_i(rng, 0, i)
        cards[i], cards[j] = cards[j], cards[i]
    }
}

card_count :: proc(d: ^Card_Deck, p: Card_Pile) -> int { return len(d.piles[p]) }

// Every card the deck owns, in any pile.
card_deck_total :: proc(d: ^Card_Deck) -> int {
    n := 0
    for p in d.piles { n += len(p) }
    return n
}

// Draw up to n cards; returns how many reached the hand. An empty draw pile
// takes the shuffled discard pile; with both empty drawing stops.
card_draw :: proc(d: ^Card_Deck, n: int) -> int {
    got := 0
    for _ in 0 ..< n {
        if len(d.piles[.Draw]) == 0 {
            if len(d.piles[.Discard]) == 0 { break }
            append(&d.piles[.Draw], ..d.piles[.Discard][:])
            clear(&d.piles[.Discard])
            card_shuffle(&d.rng, d.piles[.Draw][:])
            d.shuffles += 1
        }
        id := pop(&d.piles[.Draw])
        if d.hand_max > 0 && len(d.piles[.Hand]) >= d.hand_max {
            append(&d.piles[.Discard], id)
            d.burned += 1
        } else {
            append(&d.piles[.Hand], id)
            got += 1
        }
    }
    return got
}

// Move the card at `index` of pile `from` to the top of pile `to`.
card_move :: proc(d: ^Card_Deck, from: Card_Pile, index: int, to: Card_Pile) -> (id: u16, ok: bool) {
    if index < 0 || index >= len(d.piles[from]) { return 0, false }
    id = d.piles[from][index]
    ordered_remove(&d.piles[from], index)
    append(&d.piles[to], id)
    return id, true
}

// Play the hand card at `index` (it goes to `to`, the discard pile by default).
card_play :: proc(d: ^Card_Deck, index: int, to := Card_Pile.Discard) -> (u16, bool) {
    return card_move(d, .Hand, index, to)
}

card_discard_hand :: proc(d: ^Card_Deck) {
    append(&d.piles[.Discard], ..d.piles[.Hand][:])
    clear(&d.piles[.Hand])
}

// A new card joins the deck (rewards, curses).
card_gain :: proc(d: ^Card_Deck, id: u16, to := Card_Pile.Discard) { append(&d.piles[to], id) }

// A card leaves the deck for good.
card_remove :: proc(d: ^Card_Deck, from: Card_Pile, index: int) -> (id: u16, ok: bool) {
    if index < 0 || index >= len(d.piles[from]) { return 0, false }
    id = d.piles[from][index]
    ordered_remove(&d.piles[from], index)
    return id, true
}

// Between fights: every card back in the draw pile, shuffled.
card_deck_reset :: proc(d: ^Card_Deck) {
    for p in Card_Pile {
        if p == .Draw { continue }
        append(&d.piles[.Draw], ..d.piles[p][:])
        clear(&d.piles[p])
    }
    card_shuffle(&d.rng, d.piles[.Draw][:])
}

// Index of the first hand card matching `id`, -1 when none.
card_find :: proc(d: ^Card_Deck, p: Card_Pile, id: u16) -> int {
    for c, i in d.piles[p] { if c == id { return i } }
    return -1
}

// Energy (mana, action points) per turn.
Card_Energy :: struct { cur, max: int }

card_energy_refill :: proc(e: ^Card_Energy) { e.cur = e.max }
card_energy_spend :: proc(e: ^Card_Energy, cost: int) -> bool {
    if cost > e.cur { return false }
    e.cur -= cost
    return true
}

card_deck_save :: proc(d: ^Card_Deck, w: ^Ser_Writer) {
    for p in d.piles {
        ser_write_u32(w, u32(len(p)))
        for c in p { ser_write_u16(w, c) }
    }
    ser_write_u32(w, u32(d.hand_max))
    for s in d.rng.s { ser_write_u64(w, s) }
    ser_write_u32(w, u32(d.shuffles))
    ser_write_u32(w, u32(d.burned))
}

card_deck_load :: proc(d: ^Card_Deck, r: ^Ser_Reader) -> bool {
    for &p in d.piles {
        clear(&p)
        n := int(ser_read_u32(r))
        if n > 1 << 16 { return false }
        for _ in 0 ..< n { append(&p, ser_read_u16(r)) }
    }
    d.hand_max = int(ser_read_u32(r))
    for &s in d.rng.s { s = ser_read_u64(r) }
    d.shuffles = int(ser_read_u32(r))
    d.burned = int(ser_read_u32(r))
    return !r.err
}

card_deck_hash :: proc(d: ^Card_Deck) -> u64 {
    w: Ser_Writer
    defer ser_writer_destroy(&w)
    card_deck_save(d, &w)
    return ser_hash(w.buf[:])
}
