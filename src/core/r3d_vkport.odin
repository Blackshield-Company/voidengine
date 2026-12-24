package voidengine

// ============================================================================
// Vulkan port groundwork (docs/VULKAN-PORT.md, rendering roadmap Phase 6).
//
// 1. Shader portability. The gl3d shaders are GLSL 330/430 strings written
//    for OpenGL: default-block uniforms set by glUniform*, implicit sampler
//    units, varyings matched by name, gl_VertexID. r3d_glsl_vk_port_program
//    rewrites one program mechanically into Vulkan GLSL 450 (compilable to
//    SPIR-V with glslc) so the shading code can stay shared:
//      - #version 450 with VE_GL43 and VE_VULKAN defined;
//      - uniform blocks: set 0 at their GL binding (Frame 0, Joints 1, Env 2,
//        PrevJoints 5, others from 8); storage buffers and images: set 2 at
//        their GL binding;
//      - samplers: set 1 at the GL texture unit the engine binds them to
//        (u_csm 6 ... u_hiz 21), others from 32, shared by name across stages;
//      - default-block uniforms: gathered from every stage into one std140
//        block VeDraw (set 3, binding 0), identical in each stage;
//      - in / out: vertex inputs and fragment outputs numbered in order,
//        varyings numbered from the vertex outputs and matched by name;
//      - gl_VertexID / gl_InstanceID -> gl_VertexIndex / gl_InstanceIndex;
//      - clip depth: every vertex main ends by mapping z from GL's -w..w to
//        Vulkan's 0..w, so the matrices stay GL's and the depth buffer holds
//        the values GL's holds (shared depth reads in post, same shadow maps).
//    The report counts what moved and notes what needs a hand (initialisers,
//    a Draw block over the 128-byte push-constant floor, inputs without a
//    matching output). gl3d_shader_catalog lists every gl3d program;
//    tools/vkport dumps them ported and `make vk-port-check` compiles them.
//
// 2. Device requirements. R3D_Vk_Caps is what the port needs from a device;
//    r3d_vk_caps_verdict names what is missing (required) and which Phase 6
//    extras are unavailable. vk3d_query_caps (vk3d_caps.odin) fills it.
// ============================================================================

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

R3D_Shader_Stage :: enum u8 { Vertex, Fragment, Compute }

// One gl3d program: vertex + fragment, or compute.
R3D_Rt_Use :: enum u8 { Shadows, Reflections, Gi }
R3D_Rt_Uses :: bit_set[R3D_Rt_Use; u8]

GL3D_Shader_Source :: struct {
    name: string,
    vert: string,
    frag: string,
    comp: string,
    rt:   R3D_Rt_Uses, // what is traced where a stage has GL3D_ENV_FUNCS (VE_RT)
}

R3D_Vk_Port_Report :: struct {
    blocks:     int, // uniform blocks given a set and binding
    storage:    int, // storage buffers and images
    samplers:   int, // distinct samplers bound
    loose:      int, // default-block uniforms moved into VeDraw
    draw_bytes: int, // VeDraw's std140 size
    varyings:   int,
    attributes: int, // vertex inputs that needed a location
    notes:      [dynamic]string,
    // what a host needs to feed the ported program (vk3d_program.odin)
    members:    [dynamic]R3D_Vk_Port_Member,  // VeDraw's members in declaration order
    bindings:   [dynamic]R3D_Vk_Port_Binding, // uniform blocks, samplers, storage
    depth_fixed: bool, // the vertex stage's main ends with VK_PORT_DEPTH_FIX
}

// One member of the VeDraw block (std140).
R3D_Vk_Port_Member :: struct {
    name:   string,
    type:   string, // "float", "vec3", "mat4" ...
    offset: int,    // bytes from the start of the block
    size:   int,    // bytes, all elements
    count:  int,    // 1, or the array length
    stride: int,    // bytes from one array element to the next
}

// One descriptor of the ported program.
R3D_Vk_Port_Binding :: struct {
    name:    string,
    type:    string, // "block", "buffer", or the GLSL type ("sampler2D", "image2D" ...)
    set:     int,
    binding: int,
}

r3d_vk_port_report_destroy :: proc(r: ^R3D_Vk_Port_Report) {
    for n in r.notes { delete(n) }
    delete(r.notes)
    for m in r.members { delete(m.name); delete(m.type) }
    delete(r.members)
    for b in r.bindings { delete(b.name); delete(b.type) }
    delete(r.bindings)
    r^ = {}
}

// GL bindings of the engine's uniform blocks and the texture units of its
// samplers (gl3d_env_bind_program and friends): the Vulkan port keeps them.
@(private="file")
VK_PORT_BLOCK_BINDINGS := [?]struct { name: string, binding: int }{
    {"Frame", 0}, {"Joints", 1}, {"Env", GL3D_ENV_BINDING}, {"PrevJoints", GL3D_MOTION_PREV_BINDING},
}
@(private="file")
VK_PORT_SAMPLER_UNITS := [?]struct { name: string, unit: int }{
    {"u_base_tex", 0}, {"u_mr_tex", 1}, {"u_shadow_map", 2}, {"u_normal_tex", 3}, {"u_occ_tex", 4}, {"u_emis_tex", 5},
    {"u_csm", GL3D_ENV_CSM_UNIT}, {"u_csm_raw", GL3D_ENV_CSM_RAW_UNIT}, {"u_detail_map", GL3D_DETAIL_UNIT},
    {"u_skyvis", GL3D_ENV_SKYVIS_UNIT}, {"u_ibl", GL3D_ENV_IBL_UNIT}, {"u_point_shadow", GL3D_ENV_POINT_SHADOW_UNIT},
    {"u_skyview", GL3D_ENV_SKYVIEW_UNIT}, {"u_cloud_weather", GL3D_ENV_CLOUD_UNIT}, {"u_ssr_color", GL3D_ENV_SSR_UNIT},
    {"u_gi", GL3D_ENV_GI_UNIT}, {"u_irr_r", GL3D_ENV_IRR_UNIT}, {"u_irr_g", GL3D_ENV_IRR_UNIT + 1},
    {"u_irr_b", GL3D_ENV_IRR_UNIT + 2}, {"u_refp0", GL3D_ENV_REFPROBE_UNIT}, {"u_refp1", GL3D_ENV_REFPROBE_UNIT + 1},
    {"u_refp2", 23}, {"u_refp3", 24}, {"u_pgrid", GL3D_ENV_PGRID_UNIT}, {"u_pgrid3", GL3D_ENV_PGRID3_UNIT},
    {"u_hiz", GL3D_ENV_HIZ_UNIT}, {"u_morph_tex", GL3D_MORPH_UNIT},
}

VK_PORT_SET_FRAME :: 0   // uniform blocks
VK_PORT_SET_TEXTURES :: 1 // combined image samplers
VK_PORT_SET_STORAGE :: 2  // storage buffers and images
VK_PORT_SET_DRAW :: 3     // VeDraw (the former default-block uniforms)
VK_PORT_FIRST_FREE_BLOCK :: 8
VK_PORT_FIRST_FREE_SAMPLER :: 32
VK_PUSH_CONSTANT_FLOOR :: 128 // bytes every Vulkan device guarantees
// Appended to every vertex main: clip z from GL's -w..w to Vulkan's 0..w.
// The depth buffer then holds the values GL's does ((z/w + 1) / 2).
VK_PORT_DEPTH_FIX :: "    gl_Position.z = (gl_Position.z + gl_Position.w) * 0.5;\n"

@(private="file")
Port_State :: struct {
    rt: R3D_Rt_Uses,
    loose:      [dynamic][2]string, // type, declarator (name with array suffix)
    loose_seen: map[string]string,  // name -> type
    samplers:   map[string]int,
    next_sampler: int,
    blocks:     map[string]int,
    next_block: int,
    varyings:   map[string]int,
    next_varying: int,
    storage_used: map[int]string, // set 2 binding -> resource (buffers and images share the set)
    rep:        ^R3D_Vk_Port_Report,
    alloc:      runtime.Allocator, // the caller's (report notes)
}

@(private="file")
is_ident_char :: proc(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

@(private="file")
is_opaque_type :: proc(t: string) -> bool {
    for p in ([]string{"sampler", "isampler", "usampler", "image", "iimage", "uimage"}) {
        if strings.has_prefix(t, p) { return true }
    }
    return false
}

// Locations a varying or attribute of this type takes (mat4: 4, arrays: n x).
@(private="file")
location_size :: proc(typ, decl: string) -> int {
    n := 1
    switch {
    case strings.has_prefix(typ, "mat4") || strings.has_prefix(typ, "dmat4"): n = 4
    case strings.has_prefix(typ, "mat3"): n = 3
    case strings.has_prefix(typ, "mat2"): n = 2
    }
    if i := strings.index_byte(decl, '['); i >= 0 {
        if j := strings.index_byte(decl[i:], ']'); j > 1 {
            if v, ok := strconv.parse_int(strings.trim_space(decl[i + 1:][:j - 1])); ok { n *= v }
        }
    }
    return n
}

// std140 size and alignment of a scalar / vector / matrix type.
@(private="file")
std140_type :: proc(t: string) -> (size, align: int) {
    switch t {
    case "float", "int", "uint", "bool": return 4, 4
    case "vec2", "ivec2", "uvec2", "bvec2": return 8, 8
    case "vec3", "ivec3", "uvec3", "bvec3": return 12, 16
    case "vec4", "ivec4", "uvec4", "bvec4": return 16, 16
    case "mat2": return 32, 16
    case "mat3": return 48, 16
    case "mat4": return 64, 16
    }
    return 16, 16
}

// std140 size of the VeDraw block for these members (type, declarator).
r3d_std140_block_size :: proc(members: [][2]string) -> int {
    return r3d_std140_block_layout(members, nil)
}

// The same, also appending each member's place to `out` (names and types
// cloned with `allocator`).
r3d_std140_block_layout :: proc(members: [][2]string, out: ^[dynamic]R3D_Vk_Port_Member, allocator := context.allocator) -> int {
    off := 0
    for m in members {
        size, align := std140_type(m[0])
        count := 1
        stride := size
        if i := strings.index_byte(m[1], '['); i >= 0 {
            if j := strings.index_byte(m[1][i:], ']'); j > 1 {
                if v, ok := strconv.parse_int(strings.trim_space(m[1][i + 1:][:j - 1])); ok { count = v }
            }
            align = max(align, 16)
            stride = ((size + 15) / 16) * 16
            size = stride * count
        }
        start := (off + align - 1) / align * align
        if out != nil {
            append(out, R3D_Vk_Port_Member{
                name = strings.clone(decl_name(m[1]), allocator), type = strings.clone(m[0], allocator),
                offset = start, size = size, count = count, stride = stride,
            })
        }
        off = start + size
    }
    return (off + 15) / 16 * 16
}

// Name of a declarator ("u_push[2]" -> "u_push").
@(private="file")
decl_name :: proc(d: string) -> string {
    d := strings.trim_space(d)
    if i := strings.index_byte(d, '['); i >= 0 { d = d[:i] }
    if i := strings.index_byte(d, '='); i >= 0 { d = d[:i] }
    return strings.trim_space(d)
}

// Split "layout(a, b = 1) rest" into the layout qualifiers and the rest.
@(private="file")
split_layout :: proc(code: string) -> (quals: [dynamic]string, rest: string, had: bool) {
    quals = make([dynamic]string, context.temp_allocator)
    c := strings.trim_space(code)
    if !strings.has_prefix(c, "layout") { return quals, c, false }
    open := strings.index_byte(c, '(')
    close := strings.index_byte(c, ')')
    if open < 0 || close < open { return quals, c, false }
    for q in strings.split(c[open + 1:close], ",", context.temp_allocator) {
        q := strings.trim_space(q)
        if len(q) > 0 { append(&quals, q) }
    }
    return quals, strings.trim_space(c[close + 1:]), true
}

@(private="file")
qual_value :: proc(quals: []string, key: string) -> (int, bool) {
    for q in quals {
        if i := strings.index_byte(q, '='); i >= 0 && strings.trim_space(q[:i]) == key {
            v, ok := strconv.parse_int(strings.trim_space(q[i + 1:]))
            return v, ok
        }
    }
    return 0, false
}

@(private="file")
build_layout :: proc(quals: []string, set, binding: int) -> string {
    b := strings.builder_make(context.temp_allocator)
    strings.write_string(&b, "layout(")
    first := true
    for q in quals {
        k := q
        if i := strings.index_byte(q, '='); i >= 0 { k = strings.trim_space(q[:i]) }
        if k == "binding" || k == "set" { continue }
        if !first { strings.write_string(&b, ", ") }
        strings.write_string(&b, q)
        first = false
    }
    if !first { strings.write_string(&b, ", ") }
    fmt.sbprintf(&b, "set = %d, binding = %d)", set, binding)
    return strings.to_string(b)
}

// Words of a declaration before ';' (qualifiers, type, declarators).
@(private="file")
decl_words :: proc(rest: string) -> []string {
    r := rest
    if i := strings.index_byte(r, ';'); i >= 0 { r = r[:i] }
    return strings.fields(r, context.temp_allocator)
}

@(private="file")
STORAGE_WORDS := [?]string{"readonly", "writeonly", "coherent", "volatile", "restrict", "highp", "mediump", "lowp"}

@(private="file")
skip_qualifiers :: proc(words: []string) -> []string {
    w := words
    outer: for len(w) > 0 {
        for q in STORAGE_WORDS { if w[0] == q { w = w[1:]; continue outer } }
        break
    }
    return w
}

@(private="file")
note :: proc(st: ^Port_State, format: string, args: ..any) {
    append(&st.rep.notes, fmt.aprintf(format, ..args, allocator = st.alloc))
}

// Pass 1: gather the default-block uniforms of a stage.
@(private="file")
gather_loose :: proc(st: ^Port_State, src: string) {
    text := src
    for line in strings.split_lines_iterator(&text) {
        code := line
        if i := strings.index(code, "//"); i >= 0 { code = code[:i] }
        quals, rest, _ := split_layout(code)
        // quals live in the temp allocator
        if !strings.has_prefix(rest, "uniform ") || strings.contains(rest, "{") { continue }
        w := skip_qualifiers(decl_words(rest)[1:])
        if len(w) < 2 || is_opaque_type(w[0]) { continue }
        typ := w[0]
        decls := strings.join(w[1:], " ", context.temp_allocator)
        for d in strings.split(decls, ",", context.temp_allocator) {
            d := strings.trim_space(d)
            if len(d) == 0 { continue }
            if strings.contains(d, "=") {
                note(st, "uniform %s has an initialiser (dropped; set it from the host)", decl_name(d))
                d = strings.trim_space(d[:strings.index_byte(d, '=')])
            }
            name := decl_name(d)
            if prev, seen := st.loose_seen[name]; seen {
                if prev != typ { note(st, "uniform %s is %s in one stage and %s in another", name, prev, typ) }
                continue
            }
            st.loose_seen[name] = typ
            append(&st.loose, [2]string{typ, d})
        }
    }
}

// Remember a descriptor for the report (once per set and name).
@(private="file")
record_binding :: proc(st: ^Port_State, name, typ: string, set, binding: int) {
    for b in st.rep.bindings { if b.set == set && b.name == name { return } }
    append(&st.rep.bindings, R3D_Vk_Port_Binding{
        name = strings.clone(name, st.alloc), type = strings.clone(typ, st.alloc), set = set, binding = binding,
    })
}

@(private="file")
sampler_binding :: proc(st: ^Port_State, name: string) -> int {
    if b, ok := st.samplers[name]; ok { return b }
    b := -1
    for s in VK_PORT_SAMPLER_UNITS { if s.name == name { b = s.unit } }
    if b < 0 { b = st.next_sampler; st.next_sampler += 1 }
    st.samplers[name] = b
    return b
}

@(private="file")
block_binding :: proc(st: ^Port_State, name: string) -> int {
    if b, ok := st.blocks[name]; ok { return b }
    b := -1
    for s in VK_PORT_BLOCK_BINDINGS { if s.name == name { b = s.binding } }
    if b < 0 { b = st.next_block; st.next_block += 1 }
    st.blocks[name] = b
    return b
}

@(private="file")
replace_word :: proc(s, from, to: string) -> string {
    if !strings.contains(s, from) { return s }
    b := strings.builder_make(context.temp_allocator)
    i := 0
    for i < len(s) {
        if strings.has_prefix(s[i:], from) && (i == 0 || !is_ident_char(s[i - 1])) &&
           (i + len(from) >= len(s) || !is_ident_char(s[i + len(from)])) {
            strings.write_string(&b, to)
            i += len(from)
        } else {
            strings.write_byte(&b, s[i])
            i += 1
        }
    }
    return strings.to_string(b)
}

@(private="file")
claim_storage :: proc(st: ^Port_State, binding: int, name: string) {
    if prev, ok := st.storage_used[binding]; ok {
        if prev != name { note(st, "set %d binding %d is used by both %s and %s", VK_PORT_SET_STORAGE, binding, prev, name) }
        return
    }
    st.storage_used[binding] = name
}

// Pass 2: rewrite one stage.
@(private="file")
port_stage :: proc(st: ^Port_State, src: string, stage: R3D_Shader_Stage, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    draw_done := len(st.loose) == 0
    depth := 0
    in_main := false
    next_attr := 0
    used_attr: [64]bool
    next_out := 0
    // vertex inputs that already have a location
    {
        text := src
        for line in strings.split_lines_iterator(&text) {
            quals, rest, had := split_layout(line)
            // quals live in the temp allocator
            if had && stage == .Vertex && strings.has_prefix(rest, "in ") {
                if l, ok := qual_value(quals[:], "location"); ok {
                    n := location_size(decl_words(rest)[1], "")
                    for k in l ..< min(l + n, 64) { used_attr[k] = true }
                }
            }
        }
    }
    text := src
    for line in strings.split_lines_iterator(&text) {
        code := line
        comment := ""
        if i := strings.index(code, "//"); i >= 0 { comment = code[i:]; code = code[:i] }
        trimmed := strings.trim_space(code)
        out_line := line
        if strings.has_prefix(trimmed, "#version") {
            // ray queries need 460; everything else stays at 450
            rt := st.rt != {} && strings.contains(src, "env_rt_ray")
            strings.write_string(&b, rt || strings.contains(trimmed, "460") ? "#version 460\n" : "#version 450\n")
            if rt {
                strings.write_string(&b, "#extension GL_EXT_ray_query : require\n")
                hits := st.rt & {.Reflections, .Gi} != {}
                if hits { strings.write_string(&b, "#extension GL_EXT_buffer_reference : require\n#extension GL_EXT_buffer_reference_uvec2 : require\n") }
                strings.write_string(&b, "#define VE_RT 1\n")
                if hits { strings.write_string(&b, "#define VE_RT_HIT 1\n") }
                if .Shadows in st.rt { strings.write_string(&b, "#define VE_RT_SHADOWS 1\n") }
                if .Reflections in st.rt { strings.write_string(&b, "#define VE_RT_REFLECT 1\n") }
            }
            strings.write_string(&b, "#define VE_GL43 1\n#define VE_VULKAN 1\n")
            continue
        }
        if !draw_done && len(trimmed) > 0 && trimmed[0] != '#' {
            // the gathered default-block uniforms, the same block in every stage
            fmt.sbprintf(&b, "layout(std140, set = %d, binding = 0) uniform VeDraw {{\n", VK_PORT_SET_DRAW)
            for m in st.loose { fmt.sbprintf(&b, "    %s %s;\n", m[0], m[1]) }
            strings.write_string(&b, "};\n")
            draw_done = true
        }
        // a buffer reference is a type, not a binding
        if depth == 0 && len(trimmed) > 0 && !strings.has_prefix(trimmed, "layout(buffer_reference") {
            quals, rest, _ := split_layout(trimmed)
            // quals live in the temp allocator
            w := skip_qualifiers(decl_words(rest))
            is_block := strings.contains(rest, "{") || (len(w) >= 2 && !strings.contains(rest, ";") && (w[0] == "uniform" || w[0] == "buffer"))
            switch {
            case len(w) >= 2 && (w[0] == "uniform" || w[0] == "buffer") && is_block:
                name := w[1]
                if i := strings.index_byte(name, '{'); i >= 0 { name = name[:i] }
                if w[0] == "buffer" {
                    bnd, ok := qual_value(quals[:], "binding")
                    if !ok { bnd = block_binding(st, name) }
                    claim_storage(st, bnd, name)
                    record_binding(st, name, "buffer", VK_PORT_SET_STORAGE, bnd)
                    out_line = strings.concatenate({build_layout(quals[:], VK_PORT_SET_STORAGE, bnd), " ", rest, comment}, context.temp_allocator)
                    st.rep.storage += 1
                } else {
                    bnd, ok := qual_value(quals[:], "binding")
                    if !ok { bnd = block_binding(st, name) }
                    record_binding(st, name, "block", VK_PORT_SET_FRAME, bnd)
                    q := quals
                    has_std := false
                    for x in q { if x == "std140" || x == "std430" { has_std = true } }
                    if !has_std { append(&q, "std140") }
                    out_line = strings.concatenate({build_layout(q[:], VK_PORT_SET_FRAME, bnd), " ", rest, comment}, context.temp_allocator)
                    st.rep.blocks += 1
                }
            case len(w) >= 3 && w[0] == "uniform" && len(skip_qualifiers(w[1:])) >= 2 && is_opaque_type(skip_qualifiers(w[1:])[0]):
                uw := skip_qualifiers(w[1:]) // memory qualifiers may sit after `uniform`
                name := decl_name(uw[1])
                if strings.has_prefix(uw[0], "image") || strings.has_prefix(uw[0], "iimage") || strings.has_prefix(uw[0], "uimage") {
                    bnd, ok := qual_value(quals[:], "binding")
                    if !ok { bnd = sampler_binding(st, name) }
                    claim_storage(st, bnd, name)
                    record_binding(st, name, uw[0], VK_PORT_SET_STORAGE, bnd)
                    out_line = strings.concatenate({build_layout(quals[:], VK_PORT_SET_STORAGE, bnd), " ", rest, comment}, context.temp_allocator)
                    st.rep.storage += 1
                } else {
                    _, known := st.samplers[name]
                    bnd := sampler_binding(st, name)
                    record_binding(st, name, uw[0], VK_PORT_SET_TEXTURES, bnd)
                    if !known { st.rep.samplers += 1 }
                    out_line = strings.concatenate({build_layout(quals[:], VK_PORT_SET_TEXTURES, bnd), " ", rest, comment}, context.temp_allocator)
                }
            case len(w) >= 2 && w[0] == "uniform":
                out_line = strings.concatenate({"// (in VeDraw) ", trimmed}, context.temp_allocator)
            case len(w) >= 3 && (w[0] == "in" || w[0] == "out" || ((w[0] == "flat" || w[0] == "smooth" || w[0] == "noperspective") && (w[1] == "in" || w[1] == "out"))) && strings.has_suffix(trimmed, ";"):
                io := w[0] == "in" || w[0] == "out" ? w[0] : w[1]
                tw := w[0] == io ? w[1:] : w[2:]
                typ, d := tw[0], tw[len(tw) - 1]
                name := decl_name(d)
                if _, has := qual_value(quals[:], "location"); has { break }
                loc := -1
                switch {
                case stage == .Vertex && io == "in":
                    n := location_size(typ, d)
                    for next_attr < 64 && used_attr[next_attr] { next_attr += 1 }
                    loc = next_attr
                    for k in loc ..< min(loc + n, 64) { used_attr[k] = true }
                    st.rep.attributes += 1
                case stage == .Fragment && io == "out":
                    loc = next_out
                    next_out += location_size(typ, d)
                case stage == .Vertex && io == "out":
                    if v, ok := st.varyings[name]; ok { loc = v } else {
                        loc = st.next_varying
                        st.varyings[name] = loc
                        st.next_varying += location_size(typ, d)
                        st.rep.varyings += 1
                    }
                case stage == .Fragment && io == "in":
                    if v, ok := st.varyings[name]; ok { loc = v } else {
                        note(st, "fragment input %s has no vertex output", name)
                        loc = st.next_varying
                        st.varyings[name] = loc
                        st.next_varying += location_size(typ, d)
                    }
                }
                if loc >= 0 {
                    lay := fmt.tprintf("location = %d", loc)
                    q := quals
                    append(&q, lay)
                    lq := strings.join(q[:], ", ", context.temp_allocator)
                    out_line = strings.concatenate({"layout(", lq, ") ", rest, comment}, context.temp_allocator)
                }
            }
        }
        depth_before := depth
        for c in code {
            if c == '{' { depth += 1 } else if c == '}' { depth -= 1 }
        }
        if stage == .Vertex {
            if depth_before == 0 && strings.contains(code, "void main") { in_main = true }
            if in_main && depth == 0 && strings.contains(code, "}") {
                // the end of main: GL's clip depth to Vulkan's (see the file comment)
                at := strings.last_index_byte(code, '}')
                if at >= 0 && strings.has_prefix(out_line, code[:at]) {
                    out_line = strings.concatenate({out_line[:at], VK_PORT_DEPTH_FIX, out_line[at:]}, context.temp_allocator)
                    st.rep.depth_fixed = true
                }
                in_main = false
            } else if in_main && depth > 0 && replace_word(code, "return", "") != code {
                note(st, "vertex main returns early: that path keeps GL clip depth")
            }
        }
        out_line = replace_word(out_line, "gl_VertexID", "gl_VertexIndex")
        out_line = replace_word(out_line, "gl_InstanceID", "gl_InstanceIndex")
        strings.write_string(&b, out_line)
        strings.write_byte(&b, '\n')
    }
    return strings.to_string(b)
}

// Port one program (see the file comment). out[stage] is "" for absent
// stages. Strings and notes are allocated with `allocator`.
r3d_glsl_vk_port_program :: proc(src: GL3D_Shader_Source, allocator := context.allocator) -> (out: [R3D_Shader_Stage]string, rep: R3D_Vk_Port_Report) {
    rep.notes = make([dynamic]string, allocator)
    rep.members = make([dynamic]R3D_Vk_Port_Member, allocator)
    rep.bindings = make([dynamic]R3D_Vk_Port_Binding, allocator)
    st := Port_State{rt = src.rt, rep = &rep, alloc = allocator, next_sampler = VK_PORT_FIRST_FREE_SAMPLER, next_block = VK_PORT_FIRST_FREE_BLOCK}
    st.loose_seen = make(map[string]string, context.temp_allocator)
    st.samplers = make(map[string]int, context.temp_allocator)
    st.blocks = make(map[string]int, context.temp_allocator)
    st.varyings = make(map[string]int, context.temp_allocator)
    st.storage_used = make(map[int]string, context.temp_allocator)
    st.loose = make([dynamic][2]string, context.temp_allocator)
    {
        context.allocator = allocator
        for s in ([]string{src.vert, src.frag, src.comp}) { if len(s) > 0 { gather_loose(&st, s) } }
    }
    rep.loose = len(st.loose)
    rep.draw_bytes = r3d_std140_block_layout(st.loose[:], &rep.members, allocator)
    if rep.draw_bytes > VK_PUSH_CONSTANT_FLOOR {
        append(&rep.notes, fmt.aprintf("VeDraw is %d bytes: over the %d-byte push-constant floor, keep it a uniform buffer", rep.draw_bytes, VK_PUSH_CONSTANT_FLOOR, allocator = allocator))
    }
    if len(src.vert) > 0 { out[.Vertex] = port_stage(&st, src.vert, .Vertex, allocator) }
    if len(src.frag) > 0 { out[.Fragment] = port_stage(&st, src.frag, .Fragment, allocator) }
    if len(src.comp) > 0 { out[.Compute] = port_stage(&st, src.comp, .Compute, allocator) }
    return
}

// Every gl3d program, as the engine builds them (for the port tools).
gl3d_shader_catalog :: proc() -> []GL3D_Shader_Source {
    @(static) cat := [?]GL3D_Shader_Source{
        {name = "pbr", vert = GL3D_PBR_VERT, frag = GL3D_PBR_FRAG},
        {name = "pbr_shadow", vert = GL3D_PBR_SHADOW_VERT, frag = GL3D_PBR_SHADOW_FRAG},
        {name = "terrain", vert = GL3D_TERRAIN_VERT, frag = GL3D_TERRAIN_FRAG},
        {name = "terrain_shadow", vert = GL3D_TERRAIN_VERT, frag = GL3D_TERRAIN_SHADOW_FRAG},
        {name = "motion", vert = GL3D_MOTION_VERT, frag = GL3D_MOTION_FRAG},
        {name = "motion_wind", vert = GL3D_MOTION_WIND_VERT, frag = GL3D_MOTION_WIND_FRAG},
        {name = "decal", vert = GL3D_DECAL_VERT, frag = GL3D_DECAL_FRAG},
        {name = "env_sky", vert = GL3D_ENV_SKY_VERT, frag = GL3D_ENV_SKY_FRAG},
        {name = "octimp", vert = OCTIMP_VERT, frag = OCTIMP_FRAG},
        {name = "octimp_bake", vert = OCTIMP_BAKE_VERT, frag = OCTIMP_BAKE_FRAG},
        {name = "impostor", vert = IMPOSTOR_VERT, frag = IMPOSTOR_FRAG},
        {name = "sprite", vert = GL3D_SPRITE_VERT, frag = GL3D_SPRITE_FRAG},
        {name = "shadow", vert = GL3D_SHADOW_VERT, frag = GL3D_SHADOW_FRAG},
        {name = "line", vert = GL3D_LINE_VERT, frag = GL3D_LINE_FRAG},
        {name = "sky", vert = GL3D_SKY_VERT, frag = GL3D_SKY_FRAG},
        {name = "mesh", vert = GL3D_MESH_VERT, frag = GL3D_MESH_FRAG},
        {name = "ui", vert = UI_VERT, frag = UI_FRAG},
        {name = "bright", vert = GL3D_POST_VERT, frag = GL3D_BRIGHT_FRAG},
        {name = "blur", vert = GL3D_POST_VERT, frag = GL3D_BLUR_FRAG},
        {name = "composite", vert = GL3D_POST_VERT, frag = GL3D_COMPOSITE_FRAG},
        {name = "ssao", vert = GL3D_POST_VERT, frag = GL3D_SSAO_FRAG},
        {name = "ssao_blur", vert = GL3D_POST_VERT, frag = GL3D_SSAO_BLUR_FRAG},
        {name = "vol", vert = GL3D_POST_VERT, frag = GL3D_VOL_FRAG},
        {name = "vol_apply", vert = GL3D_POST_VERT, frag = GL3D_VOL_APPLY_FRAG},
        {name = "taa", vert = GL3D_POST_VERT, frag = GL3D_TAA_FRAG},
        {name = "clouds", vert = GL3D_POST_VERT, frag = GL3D_CLOUD_FRAG},
        {name = "clouds_apply", vert = GL3D_POST_VERT, frag = GL3D_CLOUD_APPLY_FRAG},
        {name = "ibl_prefilter", vert = GL3D_POST_VERT, frag = GL3D_IBL_PREFILTER_FRAG},
        {name = "refprobe_prefilter", vert = GL3D_POST_VERT, frag = GL3D_REFPROBE_PREFILTER_FRAG},
        {name = "auto_exposure", vert = GL3D_POST_VERT, frag = GL3D_AE_FRAG},
        {name = "bloom_down", vert = GL3D_POST_VERT, frag = GL3D_BLOOM_DOWN_FRAG},
        {name = "bloom_up", vert = GL3D_POST_VERT, frag = GL3D_BLOOM_UP_FRAG},
        {name = "atmo_trans", vert = GL3D_POST_VERT, frag = GL3D_ATMO_TRANS_FRAG},
        {name = "atmo_ms", vert = GL3D_POST_VERT, frag = GL3D_ATMO_MS_FRAG},
        {name = "atmo_sky", vert = GL3D_POST_VERT, frag = GL3D_ATMO_SKY_FRAG},
        {name = "upscale", vert = GL3D_POST_VERT, frag = GL3D_UPSCALE_FRAG},
        {name = "rcas", vert = GL3D_POST_VERT, frag = GL3D_RCAS_FRAG},
        {name = "cine_coc", vert = GL3D_POST_VERT, frag = GL3D_CINE_COC_FRAG},
        {name = "cine_bokeh", vert = GL3D_POST_VERT, frag = GL3D_CINE_BOKEH_FRAG},
        {name = "cine_blend", vert = GL3D_POST_VERT, frag = GL3D_CINE_BLEND_FRAG},
        {name = "cine_mb", vert = GL3D_POST_VERT, frag = GL3D_CINE_MB_FRAG},
        {name = "froxel_apply", vert = GL3D_POST_VERT, frag = GL3D_FROXEL_APPLY_FRAG},
        {name = "ssgi_trace", vert = GL3D_POST_VERT, frag = GL3D_SSGI_TRACE_FRAG},
        {name = "ssgi_blur", vert = GL3D_POST_VERT, frag = GL3D_SSGI_BLUR_FRAG},
        {name = "froxel_inject", comp = GL3D_FROXEL_INJECT_COMP},
        {name = "froxel_integrate", comp = GL3D_FROXEL_INTEGRATE_COMP},
        {name = "cluster", comp = GL3D_CLUSTER_COMP},
        {name = "cull", comp = CULL_COMP},
        {name = "cull_finalize", comp = CULL_FINALIZE_COMP},
        {name = "cull_meshlet", comp = CULL_MESHLET_COMP},
        {name = "hiz_init", comp = HIZ_INIT_COMP},
        {name = "hiz_reduce", comp = HIZ_REDUCE_COMP},
        {name = "rt_check", comp = RT_CHECK_COMP},
        {name = "rt_skin", comp = RT_SKIN_COMP},
        {name = "ddgi", comp = DDGI_COMP, rt = {.Gi}},
    }
    return cat[:]
}

// What the Vulkan 1.3 port needs from a device (vk3d_query_caps fills it).
R3D_Vk_Caps :: struct {
    api_major, api_minor:     u32,
    device_name:              string,
    dynamic_rendering:        bool, // 1.3 core
    synchronization2:         bool, // 1.3 core
    descriptor_indexing:      bool, // runtime arrays, partially bound, update after bind (bindless materials)
    timeline_semaphore:       bool,
    shader_draw_parameters:   bool, // gl_DrawID / base instance (indirect draws)
    multi_draw_indirect:      bool,
    indirect_first_instance:  bool, // meshlet commands name their instance
    draw_indirect_count:      bool, // GPU-driven culling (gl3d_cull's count buffer)
    sampler_anisotropy:       bool,
    texture_compression_bc:   bool, // BC7 / BC5 (Phase 9e)
    image_cube_array:         bool, // point-light shadow cubes
    storage_image_formats:    bool, // the depth pyramid's rg32f storage image
    max_bound_sets:           u32,
    max_push_constants:       u32,
    max_sampled_images_stage: u32,
    buffer_device_address:    bool, // Phase 6 extras (optional):
    ray_query:                bool, //   ray-query reflections and DDGI
    acceleration_structure:   bool,
    mesh_shader:              bool, //   meshlet rendering
}

// Missing required features (the port cannot run) and missing Phase 6
// extras (it runs without them). Strings are constants.
r3d_vk_caps_verdict :: proc(c: ^R3D_Vk_Caps, allocator := context.allocator) -> (missing, optional: [dynamic]string) {
    missing = make([dynamic]string, allocator)
    optional = make([dynamic]string, allocator)
    if c.api_major < 1 || (c.api_major == 1 && c.api_minor < 3) { append(&missing, "Vulkan 1.3") }
    if !c.dynamic_rendering { append(&missing, "dynamicRendering") }
    if !c.synchronization2 { append(&missing, "synchronization2") }
    if !c.descriptor_indexing { append(&missing, "descriptorIndexing (runtime arrays, partially bound)") }
    if !c.timeline_semaphore { append(&missing, "timelineSemaphore") }
    if !c.shader_draw_parameters { append(&missing, "shaderDrawParameters") }
    if !c.multi_draw_indirect { append(&missing, "multiDrawIndirect") }
    if !c.indirect_first_instance { append(&missing, "drawIndirectFirstInstance") }
    if !c.draw_indirect_count { append(&missing, "drawIndirectCount") }
    if !c.sampler_anisotropy { append(&missing, "samplerAnisotropy") }
    if !c.texture_compression_bc { append(&missing, "textureCompressionBC") }
    if !c.image_cube_array { append(&missing, "imageCubeArray") }
    if !c.storage_image_formats { append(&missing, "shaderStorageImageExtendedFormats") }
    if c.max_bound_sets < 4 { append(&missing, "maxBoundDescriptorSets >= 4") }
    if c.max_push_constants < VK_PUSH_CONSTANT_FLOOR { append(&missing, "maxPushConstantsSize >= 128") }
    if c.max_sampled_images_stage < 32 { append(&missing, "maxPerStageDescriptorSampledImages >= 32") }
    if !c.buffer_device_address { append(&optional, "bufferDeviceAddress") }
    if !c.ray_query || !c.acceleration_structure { append(&optional, "VK_KHR_ray_query + VK_KHR_acceleration_structure") }
    if !c.mesh_shader { append(&optional, "VK_EXT_mesh_shader") }
    return
}
