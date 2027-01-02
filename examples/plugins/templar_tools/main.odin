package templar_tools

// templar_tools — the example editor plugin (manifest: ../templar_tools.plugin.json).
// Level tools that edit the open scene through the editor protocol
// (src/plugin_sdk): every command is one undo step.
//
//   templar.scatter_props  around each selected node: "scatter.count" (6)
//                          instances of "scatter.prefab" (prefabs/fir.vprefab.json)
//                          within "scatter.radius" m (the node's bounds, else 6),
//                          at least "scatter.spacing" m (2.5) apart, random yaw;
//                          seeded by the node id ("scatter.seed" to vary).
//                          args {"prefab", "count", "radius", "seed"} override
//   templar.paint_road     a "Road" node through the selected nodes (in selection
//                          order) with a road_point child every 2 m
//   templar.set_look       sets "look" on every bake_lighting node (adding one when
//                          none): args {"look"}, or the next preset in turn
//   templar.import_glb     a node for a model file: args {"path"} (a .glb/.gltf
//                          under the project), named after the file, selected.
//                          The import setting "scale" sizes it. A reimport
//                          resizes the nodes that use the file, by what the
//                          setting changed, and keeps everything else of them
//
// Build: odin build examples/plugins/templar_tools -build-mode:shared
//        -out:examples/plugins/templar_tools.so   (make plugins)

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:path/filepath"
import "core:strings"
import vp "../../../src/plugin_sdk"

@(export)
void_plugin_run :: proc "c" (host: ^vp.Host, command, args: cstring) -> cstring {
    context = vp.plugin_context()
    free_all(context.temp_allocator)
    if host.version != vp.ABI_VERSION { return "templar_tools: host ABI mismatch" }
    a, _ := json.parse_string(string(args), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
    ao, _ := a.(json.Object)
    err := ""
    switch string(command) {
    case "templar.scatter_props": err = scatter_props(host, ao)
    case "templar.paint_road":    err = paint_road(host)
    case "templar.set_look":      err = set_look(host, ao)
    case "templar.import_glb":    err = import_glb(host, ao)
    case: err = fmt.tprintf("templar_tools: unknown command %s", command)
    }
    return len(err) > 0 ? strings.clone_to_cstring(err, context.temp_allocator) : nil
}

str_arg :: proc(o: json.Object, key, default: string) -> string {
    if s, ok := o[key].(json.String); ok { return s }
    return default
}

num_arg :: proc(o: json.Object, key: string, default: f64) -> f64 {
    #partial switch v in o[key] {
    case json.Integer: return f64(v)
    case json.Float: return v
    }
    return default
}

scatter_props :: proc(host: ^vp.Host, args: json.Object) -> string {
    nodes, sel, err := vp.snapshot(host)
    if len(err) > 0 { return err }
    if len(sel) == 0 { return "select the nodes to scatter around" }
    placed := 0
    for id in sel {
        n: ^vp.Node
        for &x in nodes { if x.id == id { n = &x } }
        if n == nil { continue }
        prefab := str_arg(args, "prefab", vp.prop_string(n, "scatter.prefab", "prefabs/fir.vprefab.json"))
        count := int(num_arg(args, "count", f64(vp.prop_f32(n, "scatter.count", 6))))
        b := vp.prop_vec3(n, "bounds")
        radius := f32(num_arg(args, "radius", f64(vp.prop_f32(n, "scatter.radius", b.x > 0 ? min(b.x * n.scale.x, b.z * n.scale.z) : 6))))
        spacing := vp.prop_f32(n, "scatter.spacing", 2.5)
        seed := u64(num_arg(args, "seed", f64(vp.prop_f32(n, "scatter.seed", 0)))) * 7919 + u64(n.id)
        state := rand.create(seed)
        gen := rand.default_random_generator(&state)
        spots := make([dynamic][2]f32, context.temp_allocator)
        for tries := 0; len(spots) < count && tries < count * 40; tries += 1 {
            // uniform in the disc, away from the centre's own prop and each other
            r := radius * math.sqrt(rand.float32(gen))
            a := rand.float32(gen) * math.TAU
            p := [2]f32{math.cos(a) * r, math.sin(a) * r}
            ok := linalg.length(p) >= spacing * 0.5
            for s in spots { if linalg.length(s - p) < spacing { ok = false; break } }
            if !ok { continue }
            append(&spots, p)
            pos := n.pos + {p.x, 0, p.y}
            yaw := rand.float32(gen) * 360
            _, perr := vp.request(host, fmt.tprintf(`{{"op":"prefab_place","path":%q,"parent":%d,"pos":[%f,%f,%f],"rot_deg":[0,%f,0]}}`,
                prefab, n.parent, pos.x, pos.y, pos.z, yaw))
            if len(perr) > 0 { return fmt.tprintf("scatter: %s", perr) }
            placed += 1
        }
    }
    vp.log(host, "templar_tools: scattered %d props", placed)
    return ""
}

paint_road :: proc(host: ^vp.Host) -> string {
    nodes, sel, err := vp.snapshot(host)
    if len(err) > 0 { return err }
    if len(sel) < 2 { return "select two or more nodes, in road order" }
    pts := make([dynamic][3]f32, context.temp_allocator)
    for id in sel { for &x in nodes { if x.id == id { append(&pts, x.pos) } } }
    road, aerr := vp.apply(host, `"op":"create_node","parent":0,"name":"Road"`, "Road")
    if len(aerr) > 0 { return aerr }
    if _, e := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"kind","vtype":"string","s":"road"`, road)); len(e) > 0 { return e }
    if _, e := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"width","vtype":"float","f":3`, road)); len(e) > 0 { return e }
    STEP :: f32(2)
    k := 0
    for i in 0 ..< len(pts) - 1 {
        a, b := pts[i], pts[i + 1]
        steps := max(int(math.ceil(linalg.length(b - a) / STEP)), 1)
        last := i == len(pts) - 2
        for s in 0 ..< (last ? steps + 1 : steps) {
            p := linalg.lerp(a, b, f32(s) / f32(steps))
            id, e := vp.apply(host, fmt.tprintf(`"op":"create_node","parent":%d,"name":"Road %d","pos":[%f,%f,%f]`, road, k, p.x, p.y, p.z))
            if len(e) > 0 { return e }
            if _, e2 := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"kind","vtype":"string","s":"road_point"`, id)); len(e2) > 0 { return e2 }
            k += 1
        }
    }
    vp.log(host, "templar_tools: road with %d points", k)
    return ""
}

LOOKS := [?]string{"templar_dusk", "clear_day", "neutral_day", "templar_rain", "templar_night"}

set_look :: proc(host: ^vp.Host, args: json.Object) -> string {
    nodes, _, err := vp.snapshot(host)
    if len(err) > 0 { return err }
    targets := make([dynamic]i64, context.temp_allocator)
    current := ""
    for &n in nodes {
        if vp.prop_string(&n, "kind") == "bake_lighting" {
            append(&targets, n.id)
            if len(current) == 0 { current = vp.prop_string(&n, "look") }
        }
    }
    look := str_arg(args, "look", "")
    if len(look) == 0 {
        look = LOOKS[0]
        for l, i in LOOKS { if l == current { look = LOOKS[(i + 1) % len(LOOKS)] } }
    }
    if len(targets) == 0 {
        id, e := vp.apply(host, `"op":"create_node","parent":0,"name":"Bake lighting"`)
        if len(e) > 0 { return e }
        if _, e2 := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"kind","vtype":"string","s":"bake_lighting"`, id)); len(e2) > 0 { return e2 }
        append(&targets, id)
    }
    for id in targets {
        if _, e := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"look","vtype":"string","s":%q`, id, look)); len(e) > 0 { return e }
    }
    vp.log(host, "templar_tools: look %s on %d node(s)", look, len(targets))
    return ""
}

import_glb :: proc(host: ^vp.Host, args: json.Object) -> string {
    path := str_arg(args, "path", "")
    ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
    if ext != ".glb" && ext != ".gltf" { return "import_glb needs args {\"path\": \"models/thing.glb\"}" }
    if filepath.is_abs(path) || strings.contains(path, "..") { return "the model path must be relative to the project" }
    settings, _ := args["settings"].(json.Object)
    scale := f32(num_arg(settings, "scale", 1))
    if again, _ := args["reimport"].(json.Boolean); again { return reimport_glb(host, path, scale) }
    name := filepath.stem(path)
    id, e := vp.apply(host, fmt.tprintf(`"op":"create_node","parent":0,"name":%q`, name), "Import model")
    if len(e) > 0 { return e }
    if _, e2 := vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"model","vtype":"string","s":%q`, id, path)); len(e2) > 0 { return e2 }
    if scale != 1 {
        n := vp.Node{id = id, scale = {1, 1, 1}}
        if e3 := resize_node(host, &n, scale); len(e3) > 0 { return e3 }
    }
    if _, e4 := vp.request(host, fmt.tprintf(`{{"op":"select","ids":[%d]}}`, id)); len(e4) > 0 { return e4 }
    return ""
}

reimport_glb :: proc(host: ^vp.Host, path: string, scale: f32) -> string {
    nodes, _, err := vp.snapshot(host)
    if len(err) > 0 { return err }
    used := 0
    for &n in nodes {
        if vp.prop_string(&n, "model") != path { continue }
        used += 1
        if vp.prop_f32(&n, "import.scale", 1) == scale { continue }
        if e := resize_node(host, &n, scale); len(e) > 0 { return e }
    }
    vp.log(host, "templar_tools: %d node(s) use %s", used, path)
    return ""
}

// Applies the import setting "scale" to a node and notes it ("import.scale"), so
// the next change of the setting leaves a size set by hand in place.
resize_node :: proc(host: ^vp.Host, n: ^vp.Node, scale: f32) -> string {
    s := n.scale * (scale / vp.prop_f32(n, "import.scale", 1))
    _, e := vp.apply(host, fmt.tprintf(`"op":"set_transform","target":%d,"pos":[%v,%v,%v],"rot_deg":[%v,%v,%v],"scale":[%v,%v,%v]`,
        n.id, n.pos.x, n.pos.y, n.pos.z, n.rot_deg.x, n.rot_deg.y, n.rot_deg.z, s.x, s.y, s.z))
    if len(e) == 0 { _, e = vp.apply(host, fmt.tprintf(`"op":"set_prop","target":%d,"key":"import.scale","vtype":"float","f":%v`, n.id, scale)) }
    return e
}
