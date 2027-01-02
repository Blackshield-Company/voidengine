package voidengine_test

// Files and messages that are read back into game state, damaged on purpose:
// a cached navigation mesh, a saved campaign. The reader refuses them; it does
// not crash, and a refused file leaves the state as it was.

import "core:slice"
import "core:testing"
import engine "../src/core"

@(private="file")
put_u32 :: proc(b: []u8, at: int, v: u32) { for i in 0 ..< 4 { b[at + i] = u8(v >> uint(i * 8)) } }
@(private="file")
get_u32 :: proc(b: []u8, at: int) -> (v: u32) { for i in 0 ..< 4 { v |= u32(b[at + i]) << uint(i * 8) }; return }

@(private="file")
small_navmesh :: proc(t: ^testing.T) -> []u8 {
    tris := make([dynamic]engine.R3D_Tri, context.temp_allocator)
    append(&tris, engine.r3d_tri_make({-4, 0, -4}, {-4, 0, 4}, {4, 0, 4}, 1), engine.r3d_tri_make({-4, 0, -4}, {4, 0, 4}, {4, 0, -4}, 1))
    m, ok := engine.nav_mesh_build_tris(tris[:], {-5, -1, -5}, {5, 3, 5})
    testing.expect(t, ok && len(m.polys) > 0)
    defer engine.nav_mesh_destroy(&m)
    return engine.nav_mesh_save(&m, context.temp_allocator)
}

@(private="file")
NAV_SIZE_AT :: 1 + len(engine.NAV_MESH_MAGIC) + 4 + 8 + 7 * 4 + 3 * 4 // width, height, cells, polys, links

@(test)
test_navmesh_load_hostile_sizes :: proc(t: ^testing.T) {
    good := small_navmesh(t)
    w, h := get_u32(good, NAV_SIZE_AT), get_u32(good, NAV_SIZE_AT + 4)
    testing.expect(t, w > 10 && w < 1000 && h == w) // the offsets are right
    sizes := [][2]u32{{max(u32), max(u32)}, {1 << 31, 1 << 31}, {max(u32), 1}, {1 << 31, 1 << 30}, {0, 0}, {w, h + 1}, {w + 1, h}}
    for s in sizes {
        bad := slice.clone(good, context.temp_allocator)
        put_u32(bad, NAV_SIZE_AT, s[0]); put_u32(bad, NAV_SIZE_AT + 4, s[1])
        m, ok := engine.nav_mesh_load(bad)
        testing.expectf(t, !ok, "%v x %v", s[0], s[1])
        if ok { engine.nav_mesh_destroy(&m) }
    }
    for i in 0 ..< 3 {
        for v in ([]u32{max(u32), 1 << 31, 1 << 29}) {
            bad := slice.clone(good, context.temp_allocator)
            put_u32(bad, NAV_SIZE_AT + 8 + i * 4, v)
            m, ok := engine.nav_mesh_load(bad)
            testing.expect(t, !ok)
            if ok { engine.nav_mesh_destroy(&m) }
        }
    }
}

// first_link + link_count wraps past the largest i32.
@(test)
test_navmesh_load_hostile_links :: proc(t: ^testing.T) {
    good := small_navmesh(t)
    w, h, nc := int(get_u32(good, NAV_SIZE_AT)), int(get_u32(good, NAV_SIZE_AT + 4)), int(get_u32(good, NAV_SIZE_AT + 8))
    poly0 := NAV_SIZE_AT + 20 + (w * h + 1) * 4 + nc * 8
    for v in ([][2]u32{{max(u32) >> 1, 1}, {1, max(u32) >> 1}, {max(u32) >> 1, max(u32) >> 1}, {max(u32), 1}}) {
        bad := slice.clone(good, context.temp_allocator)
        put_u32(bad, poly0 + 16, v[0]); put_u32(bad, poly0 + 20, v[1])
        m, ok := engine.nav_mesh_load(bad)
        testing.expectf(t, !ok, "first %d count %d", v[0], v[1])
        if ok { engine.nav_mesh_destroy(&m) }
    }
}

@(private="file")
campaign_on_the_road :: proc(t: ^testing.T, c: ^engine.Campaign) {
    engine.campaign_init(c, 3, 9)
    c.gold = 777
    append(&c.roster, engine.Campaign_Member{id = 1, hp = 9, hp_max = 9, wage = 4, morale = 50})
    far := -1
    for i in 1 ..< len(c.world.nodes) {
        path, _, ok := engine.overworld_route(&c.world, 0, i, context.temp_allocator)
        if ok && len(path) >= 2 { far = i }
    }
    testing.expect(t, far > 0 && engine.campaign_set_route(c, far) && len(c.route) >= 2)
}

// Every cut of the file is refused and leaves the running campaign alone.
@(test)
test_campaign_load_truncated_changes_nothing :: proc(t: ^testing.T) {
    c, d: engine.Campaign
    campaign_on_the_road(t, &c)
    defer engine.campaign_destroy(&c)
    sw: engine.Ser_Writer
    defer engine.ser_writer_destroy(&sw)
    engine.campaign_write(&c, &sw)
    engine.campaign_init(&d, 3, 9)
    defer engine.campaign_destroy(&d)
    d.gold = 5
    before := engine.campaign_hash(&d)
    for n in 0 ..< len(sw.buf) {
        testing.expectf(t, !engine.campaign_load(&d, sw.buf[:n]), "%d of %d bytes", n, len(sw.buf))
        testing.expectf(t, engine.campaign_hash(&d) == before, "%d of %d bytes changed the campaign", n, len(sw.buf))
        if testing.failed(t) { return }
    }
    testing.expect(t, engine.campaign_load(&d, sw.buf[:]))
    testing.expect_value(t, engine.campaign_hash(&d), engine.campaign_hash(&c))
}

// A route over nodes that do not exist, or that no road joins, is refused:
// the next day would index with it.
@(test)
test_campaign_load_bad_route :: proc(t: ^testing.T) {
    unlinked :: proc(c: ^engine.Campaign, from: int) -> int {
        for i in 0 ..< len(c.world.nodes) { if i != from && engine.overworld_road(&c.world, from, i) < 0 { return i } }
        return -1
    }
    for kind in 0 ..< 4 {
        c, d: engine.Campaign
        campaign_on_the_road(t, &c)
        defer engine.campaign_destroy(&c)
        switch kind {
        case 0: c.route[0] = 100_000
        case 1: c.route[1] = len(c.world.nodes)
        case 2: c.route[1] = unlinked(&c, c.route[0])
        case 3: c.route[0] = unlinked(&c, c.at)
        }
        sw: engine.Ser_Writer
        defer engine.ser_writer_destroy(&sw)
        engine.campaign_write(&c, &sw)
        engine.campaign_init(&d, 3, 9)
        defer engine.campaign_destroy(&d)
        ok := engine.campaign_load(&d, sw.buf[:])
        testing.expectf(t, !ok, "route %d", kind)
    }
}
