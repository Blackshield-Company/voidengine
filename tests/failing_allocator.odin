package voidengine_test

import "base:runtime"

// An allocator that runs out of memory: allocation number `fail_at` (counted
// from 0) and every one after it fails, or only that one with `once`. Several
// can share one counter, so a test can walk the failure through every
// allocation a procedure makes, temporary ones included.
Failing_Allocator :: struct {
    backing: runtime.Allocator,
    count:   ^int,
    fail_at: int,
    once:    bool,
}

failing_allocator :: proc(f: ^Failing_Allocator) -> runtime.Allocator {
    return {data = f, procedure = failing_allocator_proc}
}

@(private="file")
failing_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
                               old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
    f := (^Failing_Allocator)(data)
    #partial switch mode {
    case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
        if size > 0 {
            i := f.count^
            f.count^ += 1
            if f.fail_at >= 0 && (f.once ? i == f.fail_at : i >= f.fail_at) { return nil, .Out_Of_Memory }
        }
    }
    return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}
