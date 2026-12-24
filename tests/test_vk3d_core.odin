package voidengine_test

// The Vulkan 1.3 base (vk3d_core.odin, vk3d_spirv.odin, vk3d_program.odin):
// the parts that are plain data and need no device.

import "core:strings"
import "core:math"
import "core:math/linalg"
import "core:testing"
import ve "../src/core"
import vk "vendor:vulkan"

@(test)
test_vk3d_sampler_keys_tell_descriptions_apart :: proc(t: ^testing.T) {
    descs := [?]ve.VK3D_Sampler_Desc{
        ve.vk3d_sampler_desc_linear(.REPEAT),
        ve.vk3d_sampler_desc_linear(.CLAMP_TO_EDGE),
        ve.vk3d_sampler_desc_target(),
        ve.vk3d_sampler_desc_nearest(),
    }
    for a, i in descs {
        testing.expect_value(t, ve.vk3d_sampler_key(a), ve.vk3d_sampler_key(a))
        for b, j in descs {
            if i != j { testing.expect(t, ve.vk3d_sampler_key(a) != ve.vk3d_sampler_key(b), "two descriptions share a key") }
        }
    }
    shadow := ve.vk3d_sampler_desc_nearest()
    shadow.compare = true
    shadow.compare_op = .LESS_OR_EQUAL
    testing.expect(t, ve.vk3d_sampler_key(shadow) != ve.vk3d_sampler_key(ve.vk3d_sampler_desc_nearest()))
    wrap_w := ve.vk3d_sampler_desc_target()
    wrap_w.wrap_w = .REPEAT
    testing.expect(t, ve.vk3d_sampler_key(wrap_w) != ve.vk3d_sampler_key(ve.vk3d_sampler_desc_target()))
}

@(test)
test_vk3d_ring_aligns_and_refuses_overflow :: proc(t: ^testing.T) {
    off, head, ok := ve.vk3d_ring_take(0, 800, 256, 4096)
    testing.expect(t, ok)
    testing.expect_value(t, off, 0)
    testing.expect_value(t, head, 800)
    off, head, ok = ve.vk3d_ring_take(head, 100, 256, 4096)
    testing.expect(t, ok)
    testing.expect_value(t, off, 1024)
    testing.expect_value(t, head, 1124)
    // exactly to the end fits, one byte more does not and leaves the head alone
    _, head2, ok2 := ve.vk3d_ring_take(0, 4096, 256, 4096)
    testing.expect(t, ok2)
    testing.expect_value(t, head2, 4096)
    _, head3, ok3 := ve.vk3d_ring_take(1124, 4096 - 1280 + 1, 256, 4096)
    testing.expect(t, !ok3)
    testing.expect_value(t, head3, 1124)
    testing.expect_value(t, ve.vk3d_ring_grown(4096, 4096), 4096)
    testing.expect_value(t, ve.vk3d_ring_grown(4096, 4097), 8192)
    testing.expect_value(t, ve.vk3d_ring_grown(1 << 20, 5 << 20), 8 << 20)
}

@(test)
test_vk3d_layout_use_matches_the_layout :: proc(t: ^testing.T) {
    stage, access := ve.vk3d_layout_use(.UNDEFINED)
    testing.expect(t, access == {}, "nothing has touched an undefined image")
    stage, access = ve.vk3d_layout_use(.COLOR_ATTACHMENT_OPTIMAL)
    testing.expect(t, .COLOR_ATTACHMENT_OUTPUT in stage && .COLOR_ATTACHMENT_WRITE in access)
    stage, access = ve.vk3d_layout_use(.SHADER_READ_ONLY_OPTIMAL)
    testing.expect(t, .FRAGMENT_SHADER in stage && .SHADER_SAMPLED_READ in access)
    stage, access = ve.vk3d_layout_use(.TRANSFER_SRC_OPTIMAL)
    testing.expect(t, .TRANSFER_READ in access)
    stage, access = ve.vk3d_layout_use(.TRANSFER_DST_OPTIMAL)
    testing.expect(t, .TRANSFER_WRITE in access)
    stage, access = ve.vk3d_layout_use(.DEPTH_STENCIL_ATTACHMENT_OPTIMAL)
    testing.expect(t, .DEPTH_STENCIL_ATTACHMENT_WRITE in access)
    stage, access = ve.vk3d_layout_use(.PRESENT_SRC_KHR)
    testing.expect(t, access == {}, "presenting needs no access")
}

@(test)
test_vk3d_spirv_key_follows_the_source :: proc(t: ^testing.T) {
    a := ve.vk3d_spirv_key("void main() {}", .Vertex)
    testing.expect_value(t, ve.vk3d_spirv_key("void main() {}", .Vertex), a)
    testing.expect(t, ve.vk3d_spirv_key("void main() { }", .Vertex) != a, "a changed source keeps its key")
    testing.expect(t, ve.vk3d_spirv_key("void main() {}", .Fragment) != a, "two stages share a key")
    name := ve.vk3d_spirv_file_name("env_sky", .Fragment, 0xabc)
    testing.expect_value(t, name, "env_sky.frag.0000000000000abc.spv")
}

@(test)
test_vk3d_spirv_words_refuses_broken_files :: proc(t: ^testing.T) {
    good := [6]u32{ve.VK3D_SPIRV_MAGIC, 0x00010600, 0, 10, 0, 0}
    bytes := (cast([^]u8)&good[0])[:size_of(good)]
    words, ok := ve.vk3d_spirv_words(bytes)
    testing.expect(t, ok)
    testing.expect_value(t, len(words), 6)
    delete(words)
    _, ok = ve.vk3d_spirv_words(bytes[:size_of(good) - 1]) // cut off
    testing.expect(t, !ok)
    _, ok = ve.vk3d_spirv_words(bytes[:8]) // shorter than a header
    testing.expect(t, !ok)
    bad := good
    bad[0] = 0x12345678
    _, ok = ve.vk3d_spirv_words((cast([^]u8)&bad[0])[:size_of(bad)])
    testing.expect(t, !ok)
}

@(test)
test_vk3d_spirv_bindings_lists_decorated_descriptors :: proc(t: ^testing.T) {
    // header, then: id 7 in set 1 binding 4; id 9 with only a binding
    // (not a descriptor); an instruction of another kind in between
    words := [?]u32{
        ve.VK3D_SPIRV_MAGIC, 0x00010600, 0, 20, 0,
        (4 << 16) | 71, 7, 34, 1,
        (3 << 16) | 72, 7, 0,
        (4 << 16) | 71, 7, 33, 4,
        (4 << 16) | 71, 9, 33, 2,
    }
    live: map[[2]u32]bool
    defer delete(live)
    ve.vk3d_spirv_bindings(words[:], &live)
    testing.expect_value(t, len(live), 1)
    testing.expect(t, [2]u32{1, 4} in live)
}

@(test)
test_vk_port_report_places_loose_uniforms_std140 :: proc(t: ^testing.T) {
    src := ve.GL3D_Shader_Source{
        name = "t",
        vert = "#version 330 core\nuniform mat4 u_mvp;\nvoid main() { gl_Position = u_mvp * vec4(0.0); }\n",
        frag = "#version 330 core\nuniform float u_a;\nuniform vec3 u_b;\nuniform float u_c;\nuniform vec2 u_d;\nuniform float u_w[3];\nuniform sampler2D u_tex;\nuniform sampler3D u_lut;\nout vec4 o;\nvoid main() { o = vec4(u_a + u_c + u_w[1]) + vec4(u_b, 1.0) + vec4(u_d, 0.0, 0.0) + texture(u_tex, vec2(0.0)) + texture(u_lut, vec3(0.0)); }\n",
    }
    ported, rep := ve.r3d_glsl_vk_port_program(src)
    defer {
        for s in ported { delete(s) }
        ve.r3d_vk_port_report_destroy(&rep)
    }
    expect := [?]struct { name: string, offset, size, count: int }{
        {"u_mvp", 0, 64, 1}, {"u_a", 64, 4, 1}, {"u_b", 80, 12, 1}, {"u_c", 92, 4, 1}, {"u_d", 96, 8, 1}, {"u_w", 112, 48, 3},
    }
    testing.expect_value(t, len(rep.members), len(expect))
    if len(rep.members) == len(expect) {
        for e, i in expect {
            m := rep.members[i]
            testing.expect_value(t, m.name, e.name)
            testing.expect_value(t, m.offset, e.offset)
            testing.expect_value(t, m.size, e.size)
            testing.expect_value(t, m.count, e.count)
        }
        testing.expect_value(t, rep.members[5].stride, 16)
    }
    testing.expect_value(t, rep.draw_bytes, 160)
    found_tex, found_lut := false, false
    for b in rep.bindings {
        if b.name == "u_tex" { found_tex = b.set == ve.VK_PORT_SET_TEXTURES && b.type == "sampler2D" && b.binding >= ve.VK_PORT_FIRST_FREE_SAMPLER }
        if b.name == "u_lut" { found_lut = b.set == ve.VK_PORT_SET_TEXTURES && b.type == "sampler3D" }
    }
    testing.expect(t, found_tex && found_lut, "the samplers are missing from the report")
    testing.expect(t, strings.contains(ported[.Fragment], "uniform VeDraw"))
}

@(test)
test_vk_port_report_names_the_sky_blocks :: proc(t: ^testing.T) {
    src := ve.GL3D_Shader_Source{name = "env_sky", vert = ve.GL3D_ENV_SKY_VERT, frag = ve.GL3D_ENV_SKY_FRAG}
    ported, rep := ve.r3d_glsl_vk_port_program(src)
    defer {
        for s in ported { delete(s) }
        ve.r3d_vk_port_report_destroy(&rep)
    }
    frame, env := -1, -1
    for b in rep.bindings {
        if b.set != ve.VK_PORT_SET_FRAME { continue }
        if b.name == "Frame" { frame = b.binding }
        if b.name == "Env" { env = b.binding }
    }
    testing.expect_value(t, frame, 0)
    testing.expect_value(t, env, ve.GL3D_ENV_BINDING)
    testing.expect_value(t, len(rep.members), 1)
    if len(rep.members) == 1 {
        testing.expect_value(t, rep.members[0].name, "u_inv_vp")
        testing.expect_value(t, rep.members[0].type, "mat4")
    }
}

@(test)
test_vk3d_pipeline_state_key_covers_every_field :: proc(t: ^testing.T) {
    base := ve.VK3D_Pipeline_State{color_count = 1, depth_compare = .LESS}
    base.color_formats[0] = .R16G16B16A16_SFLOAT
    key := ve.vk3d_pipeline_state_key(base)
    testing.expect_value(t, ve.vk3d_pipeline_state_key(base), key)
    variants: [10]ve.VK3D_Pipeline_State
    for &v in variants { v = base }
    variants[0].color_formats[0] = vk.Format.R8G8B8A8_UNORM
    variants[1].color_count = 2
    variants[2].depth_format = .D32_SFLOAT
    variants[3].depth_test = true
    variants[4].depth_write = true
    variants[5].depth_compare = .LESS_OR_EQUAL
    variants[6].vertex = .Post
    variants[7].blend = .Alpha
    variants[8].no_color = true
    variants[9].strip = true
    for v, i in variants {
        testing.expectf(t, ve.vk3d_pipeline_state_key(v) != key, "variant %d has the base key", i)
        for u, j in variants {
            if i < j { testing.expectf(t, ve.vk3d_pipeline_state_key(v) != ve.vk3d_pipeline_state_key(u), "variants %d and %d share a key", i, j) }
        }
    }
    culled := base
    culled.cull = .Back
    testing.expect(t, ve.vk3d_pipeline_state_key(culled) != key)
    // formats beyond color_count are not part of the pipeline
    ignored := base
    ignored.color_formats[1] = .R8_UNORM
    testing.expect_value(t, ve.vk3d_pipeline_state_key(ignored), key)
}

@(test)
test_r3d_env_uniforms_sky_fills_the_settings_part :: proc(t: ^testing.T) {
    look := ve.r3d_look_templar_dusk()
    cam := ve.R3D_Camera{position = {0, 30, 0}, fov_y = 1, near_z = 0.1, far_z = 100}
    u: ve.GL3D_Env_Uniforms
    ve.r3d_env_uniforms_sky(&u, &look.env, &cam, 0.25)
    s := look.env
    testing.expect_value(t, u.cam_fwd, [4]f32{0, 0, -1, 0})
    testing.expect_value(t, u.fog, [4]f32{s.fog_density, s.fog_falloff, s.fog_base_height, s.fog_start})
    testing.expect_value(t, u.fog2.w, f32(0.25))
    testing.expect_value(t, u.sky, [4]f32{s.sun_disc_cos, s.sun_disc_power, s.mie_strength, s.mie_g})
    testing.expect_value(t, u.sky_zenith.w, s.sky_curve)
    testing.expect_value(t, u.sky_horizon.w, s.ambient_sky)
    testing.expect_value(t, u.sky_ground.w, s.ambient_ground)
}

@(test)
test_vk3d_spirv_inputs_lists_locations_and_matrix_columns :: proc(t: ^testing.T) {
    op :: proc(code: u32, operands: ..u32) -> [dynamic]u32 {
        out := make([dynamic]u32, context.temp_allocator)
        append(&out, u32(len(operands) + 1) << 16 | code)
        append(&out, ..operands)
        return out
    }
    words := make([dynamic]u32, context.temp_allocator)
    append(&words, 0x07230203, 0x00010600, 0, 100, 0) // header
    // ids: 1 float, 2 vec4, 3 mat4, 4 ptr(vec4), 5 ptr(mat4), 10 a_pos, 11 a_inst, 12 a built-in, 13 an output
    append(&words, ..op(71, 10, 30, 0)[:])  // OpDecorate a_pos Location 0
    append(&words, ..op(71, 11, 30, 6)[:])  // OpDecorate a_inst Location 6
    append(&words, ..op(71, 13, 30, 2)[:])  // an output at location 2: not an input
    append(&words, ..op(24, 3, 2, 4)[:])    // OpTypeMatrix mat4 = 4 columns of vec4
    append(&words, ..op(32, 4, 1, 2)[:])    // OpTypePointer Input vec4
    append(&words, ..op(32, 5, 1, 3)[:])    // OpTypePointer Input mat4
    append(&words, ..op(32, 6, 3, 2)[:])    // OpTypePointer Output vec4
    append(&words, ..op(59, 4, 10, 1)[:])   // OpVariable a_pos Input
    append(&words, ..op(59, 5, 11, 1)[:])   // OpVariable a_inst Input
    append(&words, ..op(59, 4, 12, 1)[:])   // an Input without a location (gl_VertexIndex)
    append(&words, ..op(59, 6, 13, 3)[:])   // OpVariable Output
    got: map[u32]bool
    defer delete(got)
    ve.vk3d_spirv_inputs(words[:], &got)
    testing.expect_value(t, len(got), 5)
    for loc in ([5]u32{0, 6, 7, 8, 9}) { testing.expectf(t, loc in got, "location %d missing", loc) }
}

@(test)
test_vk3d_mip_count_is_the_full_chain :: proc(t: ^testing.T) {
    testing.expect_value(t, ve.vk3d_mip_count(1, 1), u32(1))
    testing.expect_value(t, ve.vk3d_mip_count(2, 1), u32(2))
    testing.expect_value(t, ve.vk3d_mip_count(256, 256), u32(9))
    testing.expect_value(t, ve.vk3d_mip_count(300, 100), u32(9))
    testing.expect_value(t, ve.vk3d_mip_count(1024, 4), u32(11))
}

@(test)
test_vk3d_vertex_constants_match_gl_defaults :: proc(t: ^testing.T) {
    // the mesh pipeline reads these offsets (vk3d_program.odin)
    testing.expect_value(t, offset_of(ve.VK3D_Vertex_Constants, color), uintptr(0))
    testing.expect_value(t, offset_of(ve.VK3D_Vertex_Constants, inst), uintptr(16))
    testing.expect_value(t, offset_of(ve.VK3D_Vertex_Constants, tint), uintptr(80))
    testing.expect_value(t, offset_of(ve.VK3D_Vertex_Constants, anim), uintptr(96))
    a := ve.VK3D_Pipeline_State{vertex = .Skin}
    b := ve.VK3D_Pipeline_State{vertex = .Skin_Color}
    testing.expect(t, ve.vk3d_pipeline_state_key(a) != ve.vk3d_pipeline_state_key(b))
}

@(test)
test_light_pack :: proc(t: ^testing.T) {
    // a point light: no cone, the shadow slot in colour.w
    p := ve.r3d_light_pack({position = {1, 2, 3}, radius = 0, color = {4, 5, 6}}, -1)
    testing.expect_value(t, p[0], [4]f32{1, 2, 3, 0.01}) // the radius never reaches zero
    testing.expect_value(t, p[1], [4]f32{4, 5, 6, -1})
    testing.expect_value(t, p[2].w, f32(0))
    testing.expect_value(t, p[3].x, f32(1))
    // a spot: direction normalised, cosines of the cone, inner kept inside outer
    s := ve.r3d_light_pack({radius = 5, spot_dir = {0, -2, 0}, spot_outer = 0.5, spot_inner = 0.9}, 2)
    testing.expect_value(t, s[2].xyz, [3]f32{0, -1, 0})
    testing.expect(t, abs(s[2].w - 0.87758255) < 1e-5)
    testing.expect(t, s[3].x > s[2].w)
    testing.expect_value(t, s[1].w, f32(2))
}

@(test)
test_point_shadows_pick :: proc(t: ^testing.T) {
    lights := make([]ve.R3D_Point_Light, 7)
    defer delete(lights)
    for &l, i in lights { l = {position = {f32(i) * 10, 0, 0}, radius = 5, cast_shadows = i != 1} }
    // nearest first, the light that casts none skipped, no more than there are slots
    slots, count := ve.r3d_point_shadows_pick(lights, {21, 0, 0})
    testing.expect_value(t, count, ve.GL3D_POINT_SHADOWS)
    testing.expect_value(t, slots, [ve.GL3D_POINT_SHADOWS]int{2, 3, 4, 0})
    none, n0 := ve.r3d_point_shadows_pick(lights[1:2], {0, 0, 0})
    testing.expect_value(t, n0, 0)
    testing.expect_value(t, none[0], -1)
    // the two bias settings are different pipelines
    a := ve.VK3D_Pipeline_State{depth_bias = true}
    b := a
    b.depth_bias_point = true
    testing.expect(t, ve.vk3d_pipeline_state_key(a) != ve.vk3d_pipeline_state_key(b))
}

@(test)
test_volume_placement :: proc(t: ^testing.T) {
    // a volume from (1, 2, 3) of extent (4, 2, 8), turned a quarter about +Y and moved
    model := linalg.matrix4_translate_f32({10, 0, -5}) * linalg.matrix4_rotate_f32(math.PI / 2, {0, 1, 0})
    to_uvw, rot := ve.r3d_volume_placement({1, 2, 3}, {4, 2, 8}, model)
    near :: proc(a, b: [3]f32) -> bool { d := a - b; return abs(d.x) < 1e-4 && abs(d.y) < 1e-4 && abs(d.z) < 1e-4 }
    lo := model * [4]f32{1, 2, 3, 1}
    hi := model * [4]f32{5, 4, 11, 1}
    testing.expect(t, near((to_uvw * lo).xyz, {0, 0, 0}), "the min corner maps to uvw 0")
    testing.expect(t, near((to_uvw * hi).xyz, {1, 1, 1}), "the max corner maps to uvw 1")
    // a world direction comes back in volume space, and a translation does not move it
    world_x := (model * [4]f32{1, 0, 0, 0}).xyz
    testing.expect(t, near((rot * [4]f32{world_x.x, world_x.y, world_x.z, 1}).xyz, {1, 0, 0}), "rot undoes the model's turn only")
}

@(test)
test_vk3d_static_memory_type :: proc(t: ^testing.T) {
    // heap 0: system memory; heap 1: video memory; heap 2: the CPU's window on it
    props: vk.PhysicalDeviceMemoryProperties
    props.memoryHeapCount, props.memoryTypeCount = 3, 3
    props.memoryHeaps[0] = {size = 16 << 30}
    props.memoryHeaps[1] = {size = 8 << 30, flags = {.DEVICE_LOCAL}}
    props.memoryHeaps[2] = {size = 256 << 20, flags = {.DEVICE_LOCAL}}
    props.memoryTypes[0] = {propertyFlags = {.HOST_VISIBLE, .HOST_COHERENT}, heapIndex = 0}
    props.memoryTypes[1] = {propertyFlags = {.DEVICE_LOCAL}, heapIndex = 1}
    props.memoryTypes[2] = {propertyFlags = {.DEVICE_LOCAL, .HOST_VISIBLE, .HOST_COHERENT}, heapIndex = 2}
    type, direct, ok := ve.vk3d_static_memory_type(&props, 0b111)
    testing.expect(t, ok && type == 1 && !direct, "a 256 MB window: video memory through staging")
    props.memoryHeaps[2].size = 8 << 30
    type, direct, ok = ve.vk3d_static_memory_type(&props, 0b111)
    testing.expect(t, ok && type == 2 && direct, "all of it reachable: written directly")
    type, direct, ok = ve.vk3d_static_memory_type(&props, 0b011)
    testing.expect(t, ok && type == 1 && !direct, "the buffer's own type bits decide")
    _, _, ok = ve.vk3d_static_memory_type(&props, 0b001)
    testing.expect(t, !ok, "never system memory")
}
