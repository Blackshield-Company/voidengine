package voidengine_test

// Model files that are legal but unusual, or damaged: glTF animations with one
// key, cubic splines or a sampler that points past its buffer, meshes without
// normals, OBJ files with relative indices and degenerate faces. Loading gives
// usable numbers or a refusal, never a crash or a NaN.

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import engine "../src/core"

// Writes a .gltf whose one buffer holds `floats`; `body` is the rest of the JSON.
@(private="file")
write_gltf :: proc(t: ^testing.T, name: string, floats: []f32, body: string) -> string {
    bytes := (cast([^]u8)raw_data(floats))[:len(floats) * 4]
    text := fmt.tprintf(`{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":%d,"uri":"data:application/octet-stream;base64,%s"}}],%s}}`,
        len(bytes), base64.encode(bytes, allocator = context.temp_allocator), body)
    path := test_tmpfile(test_tmpdir(t, "model_files"), name)
    testing.expect(t, os.write_entire_file(path, text) == nil)
    return path
}

// One node "Arm" moved by one sampler: `keys` times, then `values` vec3 values.
@(private="file")
write_anim :: proc(t: ^testing.T, name, interpolation: string, times, values: []f32, claim_keys := 0) -> string {
    all := make([dynamic]f32, context.temp_allocator)
    append(&all, ..times)
    append(&all, ..values)
    nk, nv := claim_keys > 0 ? claim_keys : len(times), claim_keys > 0 ? claim_keys : len(values) / 3
    return write_gltf(t, name, all[:], fmt.tprintf(
        `"nodes":[{{"name":"Arm"}}],"scenes":[{{"nodes":[0]}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}}],` +
        `"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"SCALAR","min":[0],"max":[1]}},{{"bufferView":1,"componentType":5126,"count":%d,"type":"VEC3"}}],` +
        `"animations":[{{"name":"move","samplers":[{{"input":0,"output":1,"interpolation":"%s"}}],"channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}}]}}]`,
        len(times) * 4, len(times) * 4, len(values) * 4, nk, nv, interpolation))
}

@(private="file")
finite :: proc(v: [3]f32) -> bool {
    for c in v { if math.is_nan(c) || math.is_inf(c) { return false } }
    return true
}

@(test)
test_gltf_anim_one_key :: proc(t: ^testing.T) {
    anims, ok := engine.r3d_gltf_load_anims(write_anim(t, "one_key.gltf", "LINEAR", {0.5}, {1, 2, 3}))
    if !testing.expect(t, ok) { return }
    defer engine.r3d_gltf_anims_destroy(anims)
    for at in ([]f32{0, 0.5, 9}) {
        v := engine.r3d_gltf_channel_sample(&anims[0].channels[0], at)
        testing.expect_value(t, v.xyz, [3]f32{1, 2, 3})
    }
}

// A cubic spline stores in-tangent, value, out-tangent for every key.
@(test)
test_gltf_anim_cubic_spline_values :: proc(t: ^testing.T) {
    path := write_anim(t, "cubic.gltf", "CUBICSPLINE", {0, 1},
        {90, 90, 90, 1, 2, 3, 91, 91, 91, 92, 92, 92, 5, 6, 7, 93, 93, 93})
    anims, ok := engine.r3d_gltf_load_anims(path)
    if !testing.expect(t, ok) { return }
    defer engine.r3d_gltf_anims_destroy(anims)
    c := &anims[0].channels[0]
    testing.expect_value(t, engine.r3d_gltf_channel_sample(c, 0).xyz, [3]f32{1, 2, 3})
    testing.expect_value(t, engine.r3d_gltf_channel_sample(c, 1).xyz, [3]f32{5, 6, 7})
}

// A STEP channel holds each key until the next one.
@(test)
test_gltf_anim_step :: proc(t: ^testing.T) {
    anims, ok := engine.r3d_gltf_load_anims(write_anim(t, "step.gltf", "STEP", {0, 1}, {1, 2, 3, 5, 6, 7}))
    if !testing.expect(t, ok) { return }
    defer engine.r3d_gltf_anims_destroy(anims)
    c := &anims[0].channels[0]
    testing.expect_value(t, engine.r3d_gltf_channel_sample(c, 0.9).xyz, [3]f32{1, 2, 3})
    testing.expect_value(t, engine.r3d_gltf_channel_sample(c, 1).xyz, [3]f32{5, 6, 7})
}

// q and -q are the same rotation: between them the sample stays there instead
// of turning the long way round.
@(test)
test_gltf_rotation_takes_the_short_way :: proc(t: ^testing.T) {
    times, values := [2]f32{0, 1}, [8]f32{0, 0, 0, 1, 0, 0, -0.1, -0.995}
    c := engine.R3D_Gltf_Anim_Channel{is_rotation = true, times = times[:], values = values[:]}
    v := engine.r3d_gltf_channel_sample(&c, 0.5)
    testing.expectf(t, abs(v.w) > 0.99, "%v", v)
}

// Accessors that claim more keys than the buffer holds are a damaged file.
@(test)
test_gltf_anim_past_the_buffer :: proc(t: ^testing.T) {
    anims, ok := engine.r3d_gltf_load_anims(write_anim(t, "short.gltf", "LINEAR", {0, 1}, {1, 2, 3, 5, 6, 7}, 100_000))
    testing.expect(t, !ok)
    if ok { engine.r3d_gltf_anims_destroy(anims) }
}

// No normals in the file: a face that looks down gets a normal that points
// down, and a triangle without area does not put NaN into the mesh.
@(test)
test_gltf_mesh_without_normals :: proc(t: ^testing.T) {
    path := write_gltf(t, "no_normals.gltf", {0, 0, 0, 1, 0, 0, 0, 0, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2}, // down, then a point
        `"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],` +
        `"bufferViews":[{"buffer":0,"byteLength":72}],"accessors":[{"bufferView":0,"componentType":5126,"count":6,"type":"VEC3","min":[0,0,0],"max":[2,2,2]}]`)
    m, ok := engine.r3d_gltf_load(path)
    defer engine.r3d_gltf_destroy(&m)
    if !testing.expect(t, ok) { return }
    vs := m.meshes[0].data.vertices[:]
    for i in 0 ..< 3 { testing.expect_value(t, vs[i].normal, [3]f32{0, -1, 0}) }
    for v in vs { testing.expect(t, finite(v.normal)) }
}

// Relative indices (-1 is the newest vertex) are part of the format and what
// several exporters write.
@(test)
test_obj_relative_indices :: proc(t: ^testing.T) {
    m, ok := engine.r3d_load_obj("v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nvn 0 0 1\nf -3/-3/-1 -2/-2/-1 -1/-1/-1\n" +
        "v 0 0 5\nv 1 0 5\nv 0 1 5\nf -3 -2 -1\n")
    defer engine.r3d_mesh_data_destroy(&m)
    testing.expect(t, ok)
    testing.expect_value(t, len(m.vertices), 6)
    testing.expect_value(t, len(m.indices), 6)
    if len(m.vertices) == 6 {
        testing.expect_value(t, m.vertices[1].pos, [3]f32{1, 0, 0})
        testing.expect_value(t, m.vertices[1].uv, [2]f32{1, 0})
        testing.expect_value(t, m.vertices[2].normal, [3]f32{0, 0, 1})
        testing.expect_value(t, m.vertices[4].pos, [3]f32{1, 0, 5})
    }
}

// Two corners are the same vertex only when all three indices are equal, also
// past 2^20 of them.
@(test)
test_obj_large_indices_stay_apart :: proc(t: ^testing.T) {
    N :: 1 << 20
    sb := strings.builder_make(0, N * 7 + 200, context.allocator)
    defer strings.builder_destroy(&sb)
    strings.write_string(&sb, "v 0 0 0\nv 1 0 0\nv 0 1 0\n")
    strings.write_string(&sb, "vt 0 0\n")
    for _ in 1 ..< N { strings.write_string(&sb, "vn 0 0 1\n") }
    strings.write_string(&sb, "vn 1 0 0\nvn 0 1 0\n") // N, N + 1
    fmt.sbprintf(&sb, "f 1/1/1 2/1/1 3/1/1\nf 1//%d 2//%d 3//%d\n", N + 1, N + 1, N + 1)
    m, ok := engine.r3d_load_obj(strings.to_string(sb))
    defer engine.r3d_mesh_data_destroy(&m)
    testing.expect(t, ok)
    testing.expect_value(t, len(m.vertices), 6)
    if len(m.vertices) == 6 { testing.expect_value(t, m.vertices[3].normal, [3]f32{0, 1, 0}) }
}

@(test)
test_obj_degenerate_faces_have_no_nan :: proc(t: ^testing.T) {
    files := []string{
        "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 1 1\nf 1 2 3\n",          // a face without area, normals made here
        "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\nf 1 1 1\n",          // after the good one
        "v 0 0 0\nv 1 0 0\nv 0 1 0\nvn 0 0 0\nf 1//1 2//1 3//1\n", // a zero normal in the file
    }
    for f, i in files {
        m, ok := engine.r3d_load_obj(f)
        defer engine.r3d_mesh_data_destroy(&m)
        testing.expect(t, ok)
        for v in m.vertices { testing.expectf(t, finite(v.normal), "file %d: normal %v", i, v.normal) }
        for v in m.vertices { testing.expectf(t, v.normal == {0, 0, 1}, "file %d: normal %v", i, v.normal) }
    }
}

// One triangle in the plane x + y = 1 under a node with this transform.
@(private="file")
load_slope :: proc(t: ^testing.T, name, node: string) -> (normal, face: [3]f32, ok: bool) {
    h := f32(math.SQRT_TWO / 2)
    path := write_gltf(t, name, {1, 0, 0, 0, 1, 0, 0, 1, 1, h, h, 0, h, h, 0, h, h, 0}, fmt.tprintf(
        `"nodes":[%s],"scenes":[{{"nodes":[0]}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1}}}}]}}],` +
        `"bufferViews":[{{"buffer":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":36}}],` +
        `"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,1]}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}}]`, node))
    m, loaded := engine.r3d_gltf_load(path)
    defer engine.r3d_gltf_destroy(&m)
    if !testing.expect(t, loaded) { return }
    vs := m.meshes[0].data.vertices[:]
    return vs[0].normal, linalg.normalize0(linalg.cross(vs[1].pos - vs[0].pos, vs[2].pos - vs[0].pos)), true
}

// A normal stays square to its face when the node is scaled unevenly, is
// sheared by its parent, mirrored or flattened. Uniform scale gives exactly
// the rotated normal.
@(test)
test_gltf_normals_under_scale :: proc(t: ^testing.T) {
    for c, i in ([]struct { node: string, side: f32 }{
        {`{"mesh":0,"scale":[4,1,1]}`, 1},
        {`{"mesh":0,"scale":[1,1e-12,1e12]}`, 1},
        {`{"mesh":0,"scale":[-4,1,1]}`, -1}, // a mirrored face turns its corners round, its outside stays outside
        {`{"scale":[3,1,1],"children":[1]},{"mesh":0,"rotation":[0,0,0.25881905,0.96592583]}`, 1},
    }) {
        n, face, ok := load_slope(t, fmt.tprintf("slope%d.gltf", i), c.node)
        if ok { testing.expectf(t, linalg.dot(n, face) * c.side > 0.9999, "%s: normal %v, face %v", c.node, n, face) }
    }
    n, _, _ := load_slope(t, "flat.gltf", `{"mesh":0,"scale":[0,1,1]}`)
    testing.expectf(t, abs(n.x) > 0.9999, "%v", n)

    h := f32(math.SQRT_TWO / 2)
    unit := linalg.normalize([3]f32{h, h, 0})
    for s, i in ([]string{"1,1,1", "2,2,2", "0.01,0.01,0.01"}) {
        n, _, _ = load_slope(t, fmt.tprintf("even%d.gltf", i), fmt.tprintf(`{{"mesh":0,"scale":[%s]}}`, s))
        k: f32 = i == 0 ? 1 : i == 1 ? 2 : 0.01
        testing.expect_value(t, n, linalg.normalize([3]f32{h * k, h * k, 0}))
        testing.expect(t, linalg.distance(n, unit) < 1e-6)
    }
    n, _, _ = load_slope(t, "mirror_all.gltf", `{"mesh":0,"scale":[-2,-2,-2]}`)
    testing.expect(t, linalg.distance(n, -unit) < 1e-6)
}
