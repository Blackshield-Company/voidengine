package voidengine_test

import "core:strings"
import "core:testing"
import engine "../src/core"

@(test)
test_vkport_snippet :: proc(t: ^testing.T) {
    vert := `#version 330 core
layout(std140) uniform Frame { mat4 u_vp; };
layout(location = 0) in vec3 a_pos;
in vec2 a_uv;
uniform mat4 u_model;
uniform vec2 u_scale, u_off[2];
out vec2 v_uv;
out mat4 v_m;
flat out int v_id;
void main() { v_uv = a_uv * u_scale; v_id = gl_VertexID + gl_InstanceID; v_m = u_model; gl_Position = u_vp * u_model * vec4(a_pos, 1.0); }
`
    frag := `#version 330 core
uniform sampler2D u_base_tex;
uniform samplerCube u_custom;
uniform vec2 u_scale;
uniform float u_alpha;
in vec2 v_uv;
flat in int v_id;
out vec4 o_color;
void main() { o_color = texture(u_base_tex, v_uv) * u_alpha + texture(u_custom, vec3(u_scale, 1.0)); }
`
    out, rep := engine.r3d_glsl_vk_port_program({name = "snippet", vert = vert, frag = frag}, context.temp_allocator)
    v, f := out[.Vertex], out[.Fragment]
    testing.expect(t, strings.has_prefix(v, "#version 450\n#define VE_GL43 1\n#define VE_VULKAN 1\n"))
    testing.expect(t, strings.contains(v, "layout(std140, set = 0, binding = 0) uniform Frame"))
    testing.expect(t, strings.contains(v, "layout(location = 0) in vec3 a_pos;"))
    testing.expect(t, strings.contains(v, "layout(location = 1) in vec2 a_uv;"))
    testing.expect(t, strings.contains(v, "layout(location = 0) out vec2 v_uv;"))
    testing.expect(t, strings.contains(v, "layout(location = 1) out mat4 v_m;"))
    testing.expect(t, strings.contains(v, "layout(flat, location = 5) out int v_id;") || strings.contains(v, "layout(location = 5) flat out int v_id;"))
    testing.expect(t, strings.contains(f, "layout(location = 0) in vec2 v_uv;"))
    testing.expect(t, strings.contains(f, "location = 5)"))
    testing.expect(t, strings.contains(f, "layout(location = 0) out vec4 o_color;"))
    testing.expect(t, strings.contains(v, "gl_VertexIndex + gl_InstanceIndex"))
    testing.expect(t, strings.contains(f, "layout(set = 1, binding = 0) uniform sampler2D u_base_tex;"))
    testing.expect(t, strings.contains(f, "layout(set = 1, binding = 32) uniform samplerCube u_custom;"))
    // the same VeDraw block in both stages: mat4 u_model, vec2 u_scale, vec2 u_off[2], float u_alpha
    draw := "layout(std140, set = 3, binding = 0) uniform VeDraw {\n    mat4 u_model;\n    vec2 u_scale;\n    vec2 u_off[2];\n    float u_alpha;\n};\n"
    testing.expect(t, strings.contains(v, draw))
    testing.expect(t, strings.contains(f, draw))
    testing.expect_value(t, rep.loose, 4)
    testing.expect_value(t, rep.draw_bytes, 64 + 16 + 32 + 16) // u_scale at 64, u_off at 80 (16 each), u_alpha at 112
    testing.expect_value(t, rep.samplers, 2)
    testing.expect_value(t, len(rep.notes), 0)
}

// The real PBR program ports with every uniform in a block and every in/out
// located, and the catalog covers the engine's compute shaders too.
@(test)
test_vkport_catalog :: proc(t: ^testing.T) {
    cat := engine.gl3d_shader_catalog()
    testing.expect(t, len(cat) >= 50)
    computes := 0
    for s in cat {
        if len(s.comp) > 0 { computes += 1; continue }
        testing.expectf(t, len(s.vert) > 0 && len(s.frag) > 0, "%s: missing a stage", s.name)
    }
    testing.expect_value(t, computes, 11)
    for s in cat {
        if s.name != "pbr" { continue }
        out, rep := engine.r3d_glsl_vk_port_program(s, context.temp_allocator)
        testing.expect(t, rep.loose > 10)
        testing.expect(t, rep.blocks >= 2)
        for stage in ([]engine.R3D_Shader_Stage{.Vertex, .Fragment}) {
            src := out[stage]
            text := src
            for line in strings.split_lines_iterator(&text) {
                l := strings.trim_space(line)
                if strings.has_prefix(l, "uniform ") {
                    testing.expectf(t, false, "%v: loose uniform left: %s", stage, l)
                }
                if strings.has_prefix(l, "in ") || strings.has_prefix(l, "out ") {
                    testing.expectf(t, false, "%v: unlocated in/out: %s", stage, l)
                }
            }
        }
        testing.expect(t, strings.contains(out[.Fragment], "layout(std140, set = 0, binding = 2) uniform Env"))
        testing.expect(t, strings.contains(out[.Vertex], "layout(std140, set = 0, binding = 0) uniform Frame"))
        testing.expect(t, strings.contains(out[.Fragment], "binding = 21) uniform sampler2D u_hiz;"))
    }
}

// Storage buffers and images go to set 2 at their GL binding, memory
// qualifiers after `uniform` included; a shared binding is reported.
@(test)
test_vkport_compute :: proc(t: ^testing.T) {
    comp := `#version 430 core
layout(local_size_x = 8) in;
layout(std430, binding = 3) buffer Items { uint items[]; };
layout(rgba16f, binding = 0) uniform readonly image3D u_src;
layout(rgba16f, binding = 3) uniform writeonly image3D u_dst;
uniform int u_count;
void main() { imageStore(u_dst, ivec3(0), imageLoad(u_src, ivec3(u_count))); items[0] = 1u; }
`
    out, rep := engine.r3d_glsl_vk_port_program({name = "c", comp = comp}, context.temp_allocator)
    c := out[.Compute]
    testing.expect(t, strings.contains(c, "layout(std430, set = 2, binding = 3) buffer Items"))
    testing.expect(t, strings.contains(c, "layout(rgba16f, set = 2, binding = 0) uniform readonly image3D u_src;"))
    testing.expect(t, strings.contains(c, "layout(local_size_x = 8) in;"))
    testing.expect(t, strings.contains(c, "uniform VeDraw {\n    int u_count;\n};"))
    testing.expect_value(t, rep.storage, 3)
    testing.expect_value(t, len(rep.notes), 1) // Items and u_dst both at binding 3
}

@(test)
test_vk_caps_verdict :: proc(t: ^testing.T) {
    c := engine.R3D_Vk_Caps{
        api_major = 1, api_minor = 3, dynamic_rendering = true, synchronization2 = true, descriptor_indexing = true,
        timeline_semaphore = true, shader_draw_parameters = true, multi_draw_indirect = true, indirect_first_instance = true, draw_indirect_count = true,
        sampler_anisotropy = true, texture_compression_bc = true, image_cube_array = true, storage_image_formats = true,
        max_bound_sets = 8, max_push_constants = 256, max_sampled_images_stage = 1 << 20,
        buffer_device_address = true, ray_query = true, acceleration_structure = true, mesh_shader = true,
    }
    missing, optional := engine.r3d_vk_caps_verdict(&c, context.temp_allocator)
    testing.expect_value(t, len(missing), 0)
    testing.expect_value(t, len(optional), 0)
    c.api_minor = 2
    c.texture_compression_bc = false
    c.mesh_shader = false
    missing, optional = engine.r3d_vk_caps_verdict(&c, context.temp_allocator)
    testing.expect_value(t, len(missing), 2)
    testing.expect_value(t, len(optional), 1)
    testing.expect_value(t, missing[0], "Vulkan 1.3")
}

@(test)
test_vk_port_vertex_main_ends_with_the_depth_fix :: proc(t: ^testing.T) {
    fix := strings.trim_space(engine.VK_PORT_DEPTH_FIX)
    // main over several lines with a helper before it, and a one-line main
    cases := [?]string{
        "#version 330 core\nvec4 f(vec4 v) {\n    return v;\n}\nvoid main()\n{\n    if (true) { gl_Position = f(vec4(0.0)); }\n} // end\n",
        "#version 330 core\nvoid main() { gl_Position = vec4(0.0); }\n",
    }
    for vert in cases {
        src := engine.GL3D_Shader_Source{name = "t", vert = vert, frag = "#version 330 core\nout vec4 o;\nvoid main() { o = vec4(1.0); }\n"}
        ported, rep := engine.r3d_glsl_vk_port_program(src)
        defer {
            for s in ported { delete(s) }
            engine.r3d_vk_port_report_destroy(&rep)
        }
        v := ported[.Vertex]
        testing.expect(t, rep.depth_fixed)
        testing.expect_value(t, strings.count(v, fix), 1)
        // after the last write to gl_Position, before main's closing brace
        at := strings.index(v, fix)
        testing.expect(t, at > strings.last_index(v, "gl_Position = "))
        testing.expect(t, strings.last_index(v, "}") > at)
        testing.expect_value(t, len(rep.notes), 0)
        testing.expect(t, !strings.contains(ported[.Fragment], fix), "the fragment stage has no clip position")
    }
    // every vertex stage of the catalog gets it
    for prog in engine.gl3d_shader_catalog() {
        if len(prog.vert) == 0 { continue }
        ported, rep := engine.r3d_glsl_vk_port_program(prog)
        testing.expectf(t, rep.depth_fixed, "%s: no depth fix", prog.name)
        testing.expectf(t, strings.count(ported[.Vertex], fix) == 1, "%s: the fix is not there exactly once", prog.name)
        for s in ported { delete(s) }
        engine.r3d_vk_port_report_destroy(&rep)
    }
}

@(test)
test_vkport_keeps_460_for_ray_queries :: proc(t: ^testing.T) {
    body := " core\nlayout(local_size_x = 1) in;\nuniform uvec2 u_tlas;\nvoid main() {}\n"
    for c in ([2][2]string{{"#version 460", "#version 460\n#define VE_GL43 1\n"}, {"#version 430", "#version 450\n#define VE_GL43 1\n"}}) {
        src := strings.concatenate({c[0], body}, context.temp_allocator)
        out, _ := engine.r3d_glsl_vk_port_program({name = "v", comp = src}, context.temp_allocator)
        testing.expect(t, strings.has_prefix(out[.Compute], c[1]), out[.Compute])
    }
}

// Traced sun shadows change the shaders that read the sun's shadow, only when asked.
@(test)
test_vkport_traced_shadows_are_opt_in :: proc(t: ^testing.T) {
    src := engine.GL3D_Shader_Source{name = "pbr", vert = engine.GL3D_PBR_VERT, frag = engine.GL3D_PBR_FRAG}
    off, _ := engine.r3d_glsl_vk_port_program(src, context.temp_allocator)
    testing.expect(t, strings.has_prefix(off[.Fragment], "#version 450\n") && !strings.contains(off[.Fragment], "#define VE_RT 1"))
    src.rt = {.Shadows}
    on, _ := engine.r3d_glsl_vk_port_program(src, context.temp_allocator)
    testing.expect(t, strings.has_prefix(on[.Fragment], "#version 460\n#extension GL_EXT_ray_query : require\n#define VE_RT 1\n#define VE_RT_SHADOWS 1\n"))
    testing.expect(t, !strings.contains(on[.Fragment], "#define VE_RT_REFLECT 1"))
    testing.expect_value(t, on[.Vertex], off[.Vertex])
    src.rt = {.Reflections}
    // the texels a mesh uses, not the whole atlas
    img := engine.R3D_Image{width = 2, height = 1, pixels = {255, 0, 0, 255, 0, 255, 0, 255}}
    prim: engine.R3D_Model_Prim
    for uv in ([3][2]f32{{0.6, 0.1}, {0.9, 0.1}, {0.7, 0.9}}) { append(&prim.vertices, engine.R3D_Skin_Vertex{uv = uv}) }
    append(&prim.indices, 0, 1, 2)
    defer { delete(prim.vertices); delete(prim.indices) }
    testing.expect_value(t, engine.r3d_average_used(&prim, &img, {1, 1}), [3]f32{0, 1, 0})
    refl, rep := engine.r3d_glsl_vk_port_program(src, context.temp_allocator)
    testing.expect(t, strings.contains(refl[.Fragment], "#define VE_RT_REFLECT 1\n") && !strings.contains(refl[.Fragment], "#define VE_RT_SHADOWS 1"))
    testing.expect(t, strings.contains(refl[.Fragment], "\nlayout(buffer_reference, std430, buffer_reference_align = 4) readonly buffer RtWords"))
    for b in rep.bindings { testing.expect(t, b.name != "RtWords") }
}
