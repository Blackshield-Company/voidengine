package voidengine_test

import "base:runtime"

// Delegates to another allocator and overwrites freed bytes. This makes
// use-after-free reads deterministic in ownership regressions.
Poison_Allocator :: struct {
    base: runtime.Allocator,
}

poison_allocator :: proc(p: ^Poison_Allocator, base: runtime.Allocator) -> runtime.Allocator {
    p.base = base
    return {procedure = poison_allocator_proc, data = p}
}

poison_allocator_proc :: proc(
    allocator_data: rawptr,
    mode: runtime.Allocator_Mode,
    size, alignment: int,
    old_memory: rawptr,
    old_size: int,
    location: runtime.Source_Code_Location = #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
    p := (^Poison_Allocator)(allocator_data)
    if mode == .Free && old_memory != nil && old_size > 0 {
        bytes := ([^]u8)(old_memory)[:old_size]
        for &b in bytes { b = 0xdd }
    }
    return p.base.procedure(p.base.data, mode, size, alignment, old_memory, old_size, location)
}
