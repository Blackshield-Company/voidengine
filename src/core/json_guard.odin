package voidengine

// JSON from files and other programs: core:encoding/json reads nested values
// by recursion, so a file of nothing but "[[[[..." runs the stack out and ends
// the program. Everything the engine parses goes through json_read / json_fill,
// which refuse text nested deeper than JSON_MAX_DEPTH first.

import "core:encoding/json"

JSON_MAX_DEPTH :: 200

// Is `text` nested at most JSON_MAX_DEPTH deep? Knows strings and JSON5
// comments; says nothing about whether the text is valid otherwise.
json_depth_ok :: proc "contextless" (text: string) -> bool {
    depth := 0
    for i := 0; i < len(text); i += 1 {
        switch text[i] {
        case '[', '{':
            depth += 1
            if depth > JSON_MAX_DEPTH { return false }
        case ']', '}':
            depth -= 1
        case '"', '\'':
            quote := text[i]
            for i += 1; i < len(text) && text[i] != quote; i += 1 { if text[i] == '\\' { i += 1 } }
        case '/':
            if i + 1 >= len(text) { break }
            if text[i + 1] == '/' {
                for i < len(text) && text[i] != '\n' { i += 1 }
            } else if text[i + 1] == '*' {
                for i += 2; i + 1 < len(text) && !(text[i] == '*' && text[i + 1] == '/'); i += 1 {}
                i += 1
            }
        }
    }
    return true
}

@(private)
json_read :: proc(text: string, spec := json.DEFAULT_SPECIFICATION, parse_integers := false, allocator := context.allocator) -> (json.Value, json.Error) {
    if !json_depth_ok(text) { return nil, .Unexpected_Token }
    return json.parse_string(text, spec, parse_integers, allocator)
}

@(private)
json_fill :: proc(text: string, ptr: ^$T, spec := json.DEFAULT_SPECIFICATION, allocator := context.allocator) -> json.Unmarshal_Error {
    if !json_depth_ok(text) { return json.Error.Unexpected_Token }
    return json.unmarshal_string(text, ptr, spec, allocator)
}
