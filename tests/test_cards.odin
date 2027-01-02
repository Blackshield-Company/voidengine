package voidengine_test

import "core:slice"
import "core:testing"
import engine "../src/core"

// Card piles: the seeded shuffle is a permutation and repeats per seed;
// drawing moves cards to the hand, reshuffles the discard pile when the draw
// pile is empty and burns cards drawn into a full hand; play / exhaust /
// gain / remove keep the books; reset gathers everything; save / load
// round-trips including the generator; energy refuses overspending.
@(test)
test_cards_piles_shuffle_draw_save :: proc(t: ^testing.T) {
    cards := []u16{0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
    d := engine.card_deck_make(cards, 42, hand_max = 6)
    defer engine.card_deck_destroy(&d)
    d2 := engine.card_deck_make(cards, 42, hand_max = 6)
    defer engine.card_deck_destroy(&d2)
    testing.expect(t, slice.equal(d.piles[.Draw][:], d2.piles[.Draw][:])) // same seed, same order
    sorted := slice.clone(d.piles[.Draw][:])
    defer delete(sorted)
    slice.sort(sorted)
    testing.expect(t, slice.equal(sorted, cards)) // a permutation
    testing.expect(t, !slice.equal(d.piles[.Draw][:], cards))

    top := d.piles[.Draw][9]
    testing.expect_value(t, engine.card_draw(&d, 5), 5)
    testing.expect_value(t, d.piles[.Hand][0], top) // the top is the last element
    testing.expect_value(t, engine.card_count(&d, .Draw), 5)

    // play one, exhaust one, discard the rest
    id, ok := engine.card_play(&d, 0)
    testing.expect(t, ok)
    testing.expect_value(t, d.piles[.Discard][0], id)
    _, ok = engine.card_play(&d, 0, .Exhaust)
    testing.expect(t, ok)
    _, ok = engine.card_play(&d, 9)
    testing.expect(t, !ok)
    engine.card_discard_hand(&d)
    testing.expect_value(t, engine.card_count(&d, .Discard), 4)
    testing.expect_value(t, engine.card_count(&d, .Exhaust), 1)

    // 9 cards to draw: 5 from the draw pile, then the 4 discards come back
    testing.expect_value(t, engine.card_draw(&d, 9), 6)  // hand limit 6
    testing.expect_value(t, d.shuffles, 1)
    testing.expect_value(t, d.burned, 3)                 // 3 drawn into a full hand
    testing.expect_value(t, engine.card_count(&d, .Hand), 6)
    testing.expect_value(t, engine.card_deck_total(&d), 10)
    testing.expect_value(t, engine.card_draw(&d, 1), 0) // the hand is full: burned again
    testing.expect_value(t, engine.card_deck_total(&d), 10)

    engine.card_gain(&d, 77)
    testing.expect_value(t, engine.card_deck_total(&d), 11)
    hi := engine.card_find(&d, .Hand, d.piles[.Hand][2])
    testing.expect_value(t, hi, 2)
    _, ok = engine.card_remove(&d, .Hand, 2)
    testing.expect(t, ok)
    testing.expect_value(t, engine.card_deck_total(&d), 10)

    // save, keep going, load, the same draws follow
    w: engine.Ser_Writer
    defer engine.ser_writer_destroy(&w)
    engine.card_deck_save(&d, &w)
    engine.card_deck_reset(&d)
    testing.expect_value(t, engine.card_count(&d, .Draw), 10)
    first := d.piles[.Draw][:]
    first_copy := slice.clone(first)
    defer delete(first_copy)
    r := engine.ser_reader(w.buf[:])
    d3: engine.Card_Deck
    defer engine.card_deck_destroy(&d3)
    testing.expect(t, engine.card_deck_load(&d3, &r))
    engine.card_deck_reset(&d3)
    testing.expect(t, slice.equal(d3.piles[.Draw][:], first_copy))
    testing.expect_value(t, engine.card_deck_hash(&d3), engine.card_deck_hash(&d))
    bad := engine.ser_reader(w.buf[:4])
    d4: engine.Card_Deck
    defer engine.card_deck_destroy(&d4)
    testing.expect(t, !engine.card_deck_load(&d4, &bad))

    e := engine.Card_Energy{max = 3}
    engine.card_energy_refill(&e)
    testing.expect(t, engine.card_energy_spend(&e, 2))
    testing.expect(t, !engine.card_energy_spend(&e, 2))
    testing.expect_value(t, e.cur, 1)
}
