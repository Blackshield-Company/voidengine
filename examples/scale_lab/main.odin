package scale_lab

// Debug views and measurements for genre Phase 6 (docs/SCALE.md): ECS
// archetypes, instancing and animated instancing, the crowd grid and
// formations, and the auto quality governor on a heavy scene. Not a starter:
// a tool to look at the scale systems and to measure them.
//
//   scale_lab --shot FILE.ppm --view units|instancing|crowd|formations|quality|archetypes [--seed N] [--units N]
//                     one 1280 x 720 frame offscreen (SDL_VIDEODRIVER=offscreen)
//       units        two armies of animated, instanced mannequins (4000 by default) marching to a battle line
//       instancing   the same, tinted by instance LOD, with the instancing stats panel
//       crowd        the crowd grid from above: cell occupancy, agents, one agent's neighbours
//       formations   line, column, wedge, box and blob forming up, slots ringed
//       quality      a heavy scene with the auto quality governor's state (a scripted frame-time trace)
//       archetypes   an ECS world's archetypes: signatures, rows, chunks, command buffer
//   scale_lab --bench [--seed N]
//                     SCALE lines: ECS update serial / parallel and archetype moves at 1k-100k entities,
//                     crowd step grid / brute force at 100-5000 agents, instancing build, then (offscreen GL)
//                     draw stats and frame times at several unit counts and the governor on a heavy scene
// Exit code 1 when a check breaks (parallel != serial, grid != brute force) or the shot cannot be written.

import "core:fmt"
import "core:os"
import "core:strconv"
import ve "voidengine:core"

main :: proc() {
    context.assertion_failure_proc = ve.report_assertion_failure
    if ve.report_start("") { return }
    seed := u64(1)
    shot, view := "", "units"
    units := 0
    bench := false
    args := os.args
    for i := 1; i < len(args); i += 1 {
        a := args[i]
        has := i + 1 < len(args)
        switch {
        case a == "--seed" && has: i += 1; seed, _ = strconv.parse_u64(args[i])
        case a == "--shot" && has: i += 1; shot = args[i]
        case a == "--view" && has: i += 1; view = args[i]
        case a == "--units" && has: i += 1; units, _ = strconv.parse_int(args[i])
        case a == "--bench": bench = true
        case:
            fmt.eprintln("usage: scale_lab [--seed N] (--shot FILE.ppm --view units|instancing|crowd|formations|quality|archetypes [--units N] | --bench)")
            os.exit(2)
        }
    }
    switch view {
    case "units", "instancing", "crowd", "formations", "quality", "archetypes":
    case:
        fmt.eprintln("scale_lab: --view units|instancing|crowd|formations|quality|archetypes")
        os.exit(2)
    }
    ok := true
    if bench {
        ok = cpu_bench(seed)
        ok = run_window(Lab_Mode.Bench, "", "units", seed, 0) && ok
    }
    if len(shot) > 0 { ok = run_window(.Shot, shot, view, seed, units) && ok }
    if !bench && len(shot) == 0 { fmt.eprintln("scale_lab: --shot or --bench"); os.exit(2) }
    os.exit(ok ? 0 : 1)
}
