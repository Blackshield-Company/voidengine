package voidengine_test

import "core:strings"
import "core:testing"
import engine "../src/core"

@(test)
test_editor_plugin_example_manifest_is_valid :: proc(t: ^testing.T) {
    m, problems := engine.ed_plugin_load("examples/plugins/templar_tools.plugin.json", context.temp_allocator)
    testing.expectf(t, len(problems) == 0, "problems: %v", problems)
    testing.expect_value(t, m.name, "templar_tools")
    testing.expect_value(t, len(m.commands), 4)
    testing.expect_value(t, len(m.tools), 2)
    testing.expect_value(t, m.asset_types[0].extensions[0], ".glb")
}

@(test)
test_editor_plugin_reports_every_problem :: proc(t: ^testing.T) {
    text := `{"format": 1, "name": "Bad Name", "version": "",
        "commands": [{"id": "a.cmd", "label": "A"}, {"id": "a.cmd", "label": ""}],
        "tools": [{"id": "a.tool", "label": "T", "command": "a.missing"}],
        "asset_types": [{"kind": "model", "extensions": ["GLB"]}],
        "panels": [{"id": "a.panel", "title": "P", "dock": "top"}]}`
    m, err := engine.ed_plugin_parse(text, context.temp_allocator)
    testing.expect_value(t, err, "")
    problems := engine.ed_plugin_validate(&m)
    joined := strings.join(problems, "\n", context.temp_allocator)
    for want in ([]string{"name:", "version: missing", "duplicate id \"a.cmd\"", "missing label", "a.missing", "\"GLB\"", "dock \"top\""}) {
        testing.expectf(t, strings.contains(joined, want), "missing problem %q in:\n%s", want, joined)
    }
    _, perr := engine.ed_plugin_parse("{not json", context.temp_allocator)
    testing.expect(t, len(perr) > 0)
    _, missing := engine.ed_plugin_load("examples/plugins/nope.plugin.json", context.temp_allocator)
    testing.expect_value(t, len(missing), 1)
}
