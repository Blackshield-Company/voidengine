package vpak

// Asset packs from the command line (the engine's asset_pack.odin):
//
//   vpak build OUT ROOT DIR...   pack ROOT/DIR... into OUT (paths relative to ROOT)
//   vpak verify PACK             check every file against its hash
//   vpak list PACK               print path and size of every file
//
// tools/package.sh --pack and tools/windows/package-windows.sh --pack run it.

import "core:fmt"
import "core:os"
import engine "../../src/core"

main :: proc() {
    args := os.args
    usage :: proc() {
        fmt.eprintln("usage: vpak build OUT ROOT DIR... | vpak verify PACK | vpak list PACK")
        os.exit(2)
    }
    if len(args) < 3 { usage() }
    switch args[1] {
    case "build":
        if len(args) < 5 { usage() }
        n, ok := engine.asset_pack_build(args[3], args[4:], args[2])
        if !ok { fmt.eprintln("vpak: build failed"); os.exit(1) }
        size, _ := os.stat(args[2], context.temp_allocator)
        fmt.printfln("vpak: %s, %d files, %d bytes", args[2], n, size.size)
    case "verify":
        n, ok := engine.asset_pack_verify(args[2])
        if !ok { fmt.eprintln("vpak: damaged pack", args[2]); os.exit(1) }
        fmt.printfln("vpak: %s OK, %d files", args[2], n)
    case "list":
        if !engine.asset_pack_mount(args[2]) { fmt.eprintln("vpak: cannot open", args[2]); os.exit(1) }
        for e in engine.asset_pack_entries(0) { fmt.printfln("%12d  %s", e.size, e.path) }
    case:
        usage()
    }
}
