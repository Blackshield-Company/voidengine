package voidengine_test

import "core:testing"
import testutil "./testutil"

// Keep the original helper names for engine tests; starter integration suites
// use the same portable implementation through tests/testutil.
test_tmpdir :: proc(t: ^testing.T, name: string) -> string {
    return testutil.test_tmpdir(t, name)
}

test_tmpfile :: proc(dir: string, name: string) -> string {
    return testutil.test_tmpfile(dir, name)
}
