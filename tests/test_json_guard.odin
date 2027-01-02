package voidengine_test

// JSON nested without end is refused by every reader (json_guard.odin); the
// parser below them would run out of stack.

import "core:fmt"
import "core:strings"
import "core:testing"
import engine "../src/core"
import mcp "../tools/voidmcp/lib"

@(test)
test_json_depth_ok :: proc(t: ^testing.T) {
    nest :: proc(n: int) -> string {
        return strings.concatenate({strings.repeat("[", n, context.temp_allocator), strings.repeat("]", n, context.temp_allocator)}, context.temp_allocator)
    }
    many := strings.repeat("[", 500, context.temp_allocator)
    testing.expect(t, engine.json_depth_ok(nest(engine.JSON_MAX_DEPTH)))
    testing.expect(t, !engine.json_depth_ok(nest(engine.JSON_MAX_DEPTH + 1)))
    testing.expect(t, engine.json_depth_ok(strings.repeat("[]{}", 5000, context.temp_allocator))) // long, not deep
    // brackets in strings and comments do not count, those behind them do
    for form in ([]string{`"%s"`, `"\"%s"`, `'%s'`, "// %s\n", "/* %s */", "/* \" */ \"%s\""}) {
        quiet := strings.concatenate({strings.replace_all(form, "%s", many, context.temp_allocator) or_else form}, context.temp_allocator)
        testing.expectf(t, engine.json_depth_ok(quiet), "%s", form)
        testing.expectf(t, !engine.json_depth_ok(strings.concatenate({quiet, many}, context.temp_allocator)), "%s, then deep", form)
    }
    for odd in ([]string{"", `"`, `"\`, "/", "/*", "//", "]]]]", "'"}) { testing.expect(t, engine.json_depth_ok(odd)) }
}

@(test)
test_json_deep_nesting_refused_everywhere :: proc(t: ^testing.T) {
    for open in ([]string{"[", `{"a":`}) {
        deep := strings.repeat(open, 200_000, context.temp_allocator)
        doc, err := engine.scene_doc_parse(deep)
        testing.expect(t, err != "")
        engine.scene_doc_destroy(&doc)
        _, werr := engine.world_desc_parse(deep, context.temp_allocator)
        testing.expect(t, werr != "")
        _, perr := engine.ed_plugin_parse(deep, context.temp_allocator)
        testing.expect(t, perr != "")
        _, cok := engine.ed_cmd_from_json(deep)
        testing.expect(t, !cok)
        seq: engine.R3D_Sequence
        testing.expect(t, engine.r3d_seq_parse(deep, &seq) != "")
        wdb, w := engine.weapon_db_parse(deep)
        engine.weapon_db_destroy(&wdb)
        adb, a := engine.ability_db_parse(deep)
        engine.ability_db_destroy(&adb)
        chart, c := engine.rhythm_chart_parse(deep)
        engine.rhythm_chart_destroy(&chart)
        _, v := engine.r3d_vehicle_setup_parse(deep)
        testing.expect(t, len(w) > 0 && len(a) > 0 && len(c) > 0 && len(v) > 0)

        // one line sent to the editor protocol, bare and inside a request
        p: engine.Ed_Proto
        engine.ed_proto_init(&p, test_tmpdir(t, "deep_json"))
        defer engine.ed_proto_destroy(&p)
        for line in ([]string{deep, fmt.tprintf(`{{"id":1,"op":"apply","cmd":%s`, deep)}) {
            out := engine.ed_proto_handle(&p, line)
            testing.expect(t, len(out) == 1 && strings.contains(out[0], "bad_json"))
        }
        s: mcp.Server
        out := mcp.mcp_handle(&s, deep, context.temp_allocator)
        testing.expect(t, strings.contains(out, "parse error"))
        free_all(context.temp_allocator)
    }
}
