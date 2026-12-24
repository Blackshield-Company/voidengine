package voidengine

// ============================================================================
// gl3d_world: the GL view of a World_Stream (world_stream.odin).
//
// Ground: one GL3D_Terrain (gl3d_terrain_init_grid: its programs, the shared
// chunk grid and LOD index buffers, the four ground layers) draws every cell;
// each cell keeps its own R32F height texture and RGBA8 splat, uploaded when
// the cell streams in and again when its version changes (an edit), freed
// when it streams out. Per cell the chunks pick their LOD from the eye
// distance and are frustum culled (r3d_terrain_update); the skirts the
// stream sized from each cell's own LOD error hide the steps between LODs
// and between neighbouring cells.
//
// Props: one GL3D_Model per prop kind (gl3d_world_set_kind). Props within
// desc.full_radius draw at LOD 0, out to desc.prop_radius at the kind's far
// level (a baked impostor, gl3d_impostor.odin, or a decimated LOD), all
// instanced through the PBR path; hidden (removed) props are skipped.
//
//   gw: GL3D_World
//   gl3d_world_init(&gw, &ws)                       // after world_stream_init, GL context current
//   gl3d_world_kind_build(&gw, &pbr, kind, &model, true)  // per prop kind (bakes an impostor level)
//   each frame, after world_stream_update:
//   gl3d_world_sync(&gw, &ws)                       // uploads, frees, gpu bytes for the budget
//   gl3d_world_prepare(&gw, &ws, &cam, aspect)      // LOD, culling, instance lists
//   shadow pass: gl3d_world_draw_shadow(r, &gw, &ws, &pbr, light_vp, eye)
//   main pass:   gl3d_world_draw(r, &gw, &ws, &pbr, &env)
// ============================================================================

import "core:math"
import "core:math/linalg"
import "core:time"
import gl "vendor:OpenGL"

GL3D_World_Cell :: struct {
    height_tex: u32,
    splat_tex:  u32,
    version:    u64,
    size:       int,
}

GL3D_World_Kind :: struct {
    model:   ^R3D_Model, // the caller's (or gl3d_world_kind_build's) model, kept alive
    gm:      GL3D_Model,
    far_lod: u8,         // drawn beyond full_radius (0: LOD 0 everywhere)
    owned:   bool,
    near:    [dynamic]linalg.Matrix4f32,
    far:     [dynamic]linalg.Matrix4f32,
}

GL3D_World_Stats :: struct {
    cells:      int, // with GPU data
    drawn:      int, // cells with a visible chunk
    chunks:     int,
    chunk_lod:  [8]int,
    near:       int, // props drawn at LOD 0
    far:        int, // props drawn at the far level
    uploads:    int, // this frame
    upload_us:  f64,
    gpu_bytes:  int,
}

GL3D_World :: struct {
    ter:     GL3D_Terrain,
    cells:   map[Stream_Key]GL3D_World_Cell,
    kinds:   [dynamic]GL3D_World_Kind,
    frustum: R3D_Frustum,
    eye:     [3]f32,
    ready:   bool,
    stats:   GL3D_World_Stats,
}

// The streamed world's four ground layers (grass, rock, sand, snow) as RGBA8
// arrays, one layer after the other: shared by both backends.
r3d_world_ground_layers :: proc(layer_res: int, allocator := context.temp_allocator) -> (albedo, normal, orm: []u8, layers: int) {
    R :: 4
    kinds := [R]R3D_Surface_Kind{.Ground, .Rock, .Ground, .Plaster}
    tints := [R][3]f32{{0.34, 0.46, 0.2}, {0.46, 0.44, 0.41}, {0.78, 0.7, 0.52}, {0.93, 0.94, 0.97}}
    n := layer_res * layer_res * 4
    albedo = make([]u8, n * R, allocator)
    normal = make([]u8, n * R, allocator)
    orm = make([]u8, n * R, allocator)
    for i in 0 ..< R {
        a, nm, o := r3d_surface_images(kinds[i], layer_res, u32(11 + i * 7), tints[i], 0, context.temp_allocator)
        copy(albedo[i * n:], a)
        copy(normal[i * n:], nm)
        copy(orm[i * n:], o)
    }
    return albedo, normal, orm, R
}

// Whether a cell can hold a prop within the prop radius of the eye.
r3d_world_cell_in_prop_range :: proc(ws: ^World_Stream, c: ^World_Cell, eye: [3]f32) -> bool {
    d := &ws.desc
    o := world_stream_corner_local(ws, c)
    mn := [3]f32{o.x, -1e5, o.y}
    mx := [3]f32{o.x + d.cell_size, 1e5, o.y + d.cell_size}
    return r3d_aabb_distance(mn, mx, {eye.x, 0, eye.z}) <= d.prop_radius
}

// A prop's matrix when it is drawn for this frustum, and whether it is within
// the full-detail radius (near) or beyond it.
r3d_world_prop_place :: proc(ws: ^World_Stream, c: ^World_Cell, p: ^World_Prop, fr: ^R3D_Frustum, eye: [3]f32) -> (m: linalg.Matrix4f32, near: bool, ok: bool) {
    d := &ws.desc
    if p.hidden { return }
    lp := world_prop_local(ws, c, p)
    dx, dz := lp.x - eye.x, lp.z - eye.z
    dd := dx * dx + dz * dz
    if dd > d.prop_radius * d.prop_radius { return }
    r := max(p.scale, 1) * 6
    if !r3d_frustum_sphere(fr, lp + {0, r * 0.5, 0}, r) { return }
    m = linalg.matrix4_translate_f32(lp) * linalg.matrix4_rotate_f32(p.yaw, {0, 1, 0}) * linalg.matrix4_scale_f32({p.scale, p.scale, p.scale})
    return m, dd <= d.full_radius * d.full_radius, true
}

// The ground layers (grass, rock, sand, snow) from the procedural surfaces,
// matching the splat the stream paints; tints can be changed afterwards.
gl3d_world_init :: proc(gw: ^GL3D_World, ws: ^World_Stream, layer_res := 256) -> bool {
    gw^ = {}
    d := &ws.desc
    if !d.no_terrain {
        lods := 0
        for q := d.chunk_quads; q >= 1 && lods < 8; q /= 2 { lods += 1 }
        if !gl3d_terrain_init_grid(&gw.ter, d.chunk_quads, lods) { return false }
        albedo, normal, orm, R := r3d_world_ground_layers(layer_res, context.temp_allocator)
        gl3d_terrain_set_layers(&gw.ter, albedo, normal, orm, layer_res, layer_res, R)
        gw.ter.uv_scale = {0.25, 0.12, 0.3, 0.2}
        gw.ter.macro = 0.5
        gw.ter.normal_strength = 1.1
        gw.ter.cliff_layer = 2
    }
    gw.ready = true
    return true
}

gl3d_world_destroy :: proc(gw: ^GL3D_World) {
    if !gw.ready { return }
    for _, &c in gw.cells { gl3d_world_cell_free(&c) }
    delete(gw.cells)
    for &k in gw.kinds {
        delete(k.near)
        delete(k.far)
        if k.owned {
            gl3d_model_destroy(&k.gm)
            r3d_model_destroy(k.model)
            free(k.model)
        }
    }
    delete(gw.kinds)
    if gw.ter.prog != 0 {
        gw.ter.height_tex, gw.ter.splat_tex = 0, 0 // the cells' (freed above)
        gl3d_terrain_destroy(&gw.ter)
    }
    gw^ = {}
}

// Drop every cell's textures (the kinds and the ground layers stay): for a
// new World_Stream of the same description (a new round, a loaded game),
// whose cells may share keys and versions with the old one.
gl3d_world_forget :: proc(gw: ^GL3D_World) {
    for _, &c in gw.cells { gl3d_world_cell_free(&c) }
    clear(&gw.cells)
    gw.stats.gpu_bytes = 0
}

@(private="file")
gl3d_world_cell_free :: proc(c: ^GL3D_World_Cell) {
    if c.height_tex != 0 { gl.DeleteTextures(1, &c.height_tex) }
    if c.splat_tex != 0 { gl.DeleteTextures(1, &c.splat_tex) }
    c^ = {}
}

@(private="file")
kind_slot :: proc(gw: ^GL3D_World, kind: int) -> ^GL3D_World_Kind {
    for len(gw.kinds) <= kind { append(&gw.kinds, GL3D_World_Kind{}) }
    return &gw.kinds[kind]
}

// Use an uploaded model for a prop kind (the caller keeps model and gm alive
// and uploaded with instancing on); far_lod is the level drawn beyond
// full_radius (0 = none).
gl3d_world_set_kind :: proc(gw: ^GL3D_World, kind: int, model: ^R3D_Model, gm: GL3D_Model, far_lod: u8 = 0) {
    k := kind_slot(gw, kind)
    k.model, k.gm, k.far_lod, k.owned = model, gm, far_lod, false
}

// Takes `model` over (moved into the world: do not destroy it), bakes an
// impostor level when asked (a GL context is needed) and uploads it.
// textures: see gl3d_impostor_bake.
gl3d_world_kind_build :: proc(gw: ^GL3D_World, pbr: ^GL3D_Pbr, kind: int, model: ^R3D_Model, impostor := true, views := 3, tile := 128, textures: []u32 = nil) {
    k := kind_slot(gw, kind)
    k.model = new_clone(model^)
    model^ = {}
    k.owned = true
    k.far_lod = 0
    if impostor {
        lod := u8(r3d_model_lod_count(k.model) + 1) // the next level after the model's own
        if gl3d_impostor_bake(k.model, views, tile, lod, textures) { k.far_lod = lod }
    }
    k.gm = gl3d_model_upload(k.model)
    gl3d_model_enable_instancing(pbr, &k.gm)
}

// Uploads cells that streamed in or changed, frees the ones that left, and
// reports each cell's GPU bytes to the stream (its budget counts them).
gl3d_world_sync :: proc(gw: ^GL3D_World, ws: ^World_Stream) {
    gw.stats.uploads = 0
    gw.stats.upload_us = 0
    gone := make([dynamic]Stream_Key, context.temp_allocator)
    for k in gw.cells { if _, ok := ws.cells[k]; !ok { append(&gone, k) } }
    for k in gone {
        c := &gw.cells[k]
        gl3d_world_cell_free(c)
        delete_key(&gw.cells, k)
    }
    if ws.desc.no_terrain { return }
    t0 := time.tick_now()
    gpu := 0
    for k, c in ws.cells {
        if len(c.hf.heights) == 0 { continue }
        g, have := &gw.cells[k]
        if !have {
            gw.cells[k] = {}
            g = &gw.cells[k]
        }
        if g.height_tex == 0 || g.version != c.version {
            size := c.hf.size
            if g.height_tex == 0 || g.size != size {
                if g.height_tex != 0 { gl.DeleteTextures(1, &g.height_tex) }
                gl.GenTextures(1, &g.height_tex)
                gl.BindTexture(gl.TEXTURE_2D, g.height_tex)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
                gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R32F, i32(size), i32(size), 0, gl.RED, gl.FLOAT, nil)
                g.size = size
            }
            gl.BindTexture(gl.TEXTURE_2D, g.height_tex)
            gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
            gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, i32(size), i32(size), gl.RED, gl.FLOAT, raw_data(c.hf.heights))
            if g.splat_tex == 0 {
                gl.GenTextures(1, &g.splat_tex)
                gl.BindTexture(gl.TEXTURE_2D, g.splat_tex)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
                gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
            }
            gl.BindTexture(gl.TEXTURE_2D, g.splat_tex)
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, WORLD_SPLAT_RES, WORLD_SPLAT_RES, 0, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(c.splat))
            gl.GenerateMipmap(gl.TEXTURE_2D)
            gl.BindTexture(gl.TEXTURE_2D, 0)
            g.version = c.version
            gw.stats.uploads += 1
        }
        c.gpu_bytes = g.size * g.size * 4 + WORLD_SPLAT_RES * WORLD_SPLAT_RES * 4 * 4 / 3
        gpu += c.gpu_bytes
    }
    gw.stats.cells = len(gw.cells)
    gw.stats.gpu_bytes = gpu
    if gw.stats.uploads > 0 { gw.stats.upload_us = time.duration_microseconds(time.tick_since(t0)) }
}

// Terrain LOD and culling per cell, and the prop instance lists, for a
// camera (aspect: the view's width / height).
gl3d_world_prepare :: proc(gw: ^GL3D_World, ws: ^World_Stream, cam: ^R3D_Camera, aspect: f32) {
    vp := r3d_camera_view_proj(cam, aspect, false)
    gw.frustum = r3d_frustum_from_matrix(vp, true)
    gw.eye = cam.position
    world_prepare_lists(gw, ws, &gw.frustum, gw.eye)
}

@(private="file")
world_prepare_lists :: proc(gw: ^GL3D_World, ws: ^World_Stream, fr: ^R3D_Frustum, eye: [3]f32) {
    gw.stats.drawn, gw.stats.chunks, gw.stats.chunk_lod = 0, 0, {}
    gw.stats.near, gw.stats.far = 0, 0
    for &k in gw.kinds { clear(&k.near); clear(&k.far) }
    for _, c in ws.cells {
        if len(c.hf.heights) > 0 {
            n := r3d_terrain_update(&c.terrain, eye, fr)
            if n > 0 {
                gw.stats.drawn += 1
                gw.stats.chunks += n
                for l in 0 ..< 8 { gw.stats.chunk_lod[l] += c.terrain.drawn_lod[l] }
            }
        }
        if !r3d_world_cell_in_prop_range(ws, c, eye) { continue }
        for &p in c.props {
            if int(p.kind) >= len(gw.kinds) { continue }
            k := &gw.kinds[p.kind]
            if k.model == nil { continue }
            m, near, ok := r3d_world_prop_place(ws, c, &p, fr, eye)
            if !ok { continue }
            if near || k.far_lod == 0 {
                append(&k.near, m)
                gw.stats.near += 1
            } else {
                append(&k.far, m)
                gw.stats.far += 1
            }
        }
    }
}

@(private="file")
world_bind_cell :: proc(gw: ^GL3D_World, ws: ^World_Stream, c: ^World_Cell, g: ^GL3D_World_Cell) {
    gw.ter.height_tex = g.height_tex
    gw.ter.splat_tex = g.splat_tex
    gw.ter.hf_params = {c.hf.origin[0], c.hf.origin[1], c.hf.spacing, f32(c.hf.size)}
    s := ws.desc.cell_size
    gw.ter.splat_rect = {c.hf.origin[0], c.hf.origin[1], 1 / s, 1 / s}
}

// The ground and the props (gl3d_world_prepare first).
gl3d_world_draw :: proc(r: ^GL3D_Renderer, gw: ^GL3D_World, ws: ^World_Stream, pbr: ^GL3D_Pbr, env: ^GL3D_Env) {
    if !ws.desc.no_terrain {
        gl3d_terrain_draw_begin(r, &gw.ter, env)
        for k, c in ws.cells {
            g := gw.cells[k] or_else {}
            if g.height_tex == 0 || c.terrain.drawn == 0 { continue }
            world_bind_cell(gw, ws, c, &g)
            gl3d_terrain_draw_part(&gw.ter, &c.terrain)
        }
        gl3d_terrain_draw_end()
        gw.ter.height_tex, gw.ter.splat_tex = 0, 0
    }
    for &k in gw.kinds {
        if k.model == nil { continue }
        k.gm.lod = 0
        gl3d_pbr_draw_model_instanced(r, pbr, &k.gm, nil, k.near[:])
        if len(k.far) > 0 {
            k.gm.lod = k.far_lod
            gl3d_pbr_draw_model_instanced(r, pbr, &k.gm, nil, k.far[:])
            k.gm.lod = 0
        }
    }
}

// Shadow casters for one cascade (inside gl3d_env_shadow_begin and
// gl3d_pbr_shadow_begin_vp): the ground at a coarser LOD and the props near
// the eye. Call gl3d_world_prepare again for the camera afterwards.
gl3d_world_draw_shadow :: proc(r: ^GL3D_Renderer, gw: ^GL3D_World, ws: ^World_Stream, pbr: ^GL3D_Pbr, light_vp: linalg.Matrix4f32, eye: [3]f32) {
    fr := r3d_frustum_from_matrix(light_vp, true)
    world_prepare_lists(gw, ws, &fr, eye)
    if !ws.desc.no_terrain {
        for k, c in ws.cells {
            g := gw.cells[k] or_else {}
            if g.height_tex == 0 || c.terrain.drawn == 0 { continue }
            world_bind_cell(gw, ws, c, &g)
            gl3d_terrain_draw_shadow(&gw.ter, &c.terrain, light_vp, eye, 0)
        }
        gw.ter.height_tex, gw.ter.splat_tex = 0, 0
    }
    // the props, and whatever the caller draws next, through the PBR shadow
    // program (the terrain pass bound its own)
    gl3d_pbr_shadow_begin_vp(pbr, light_vp)
    for &k in gw.kinds {
        if k.model == nil { continue }
        k.gm.lod = 0
        gl3d_pbr_draw_model_shadow_instanced(pbr, &k.gm, nil, k.near[:])
        if len(k.far) > 0 {
            k.gm.lod = k.far_lod
            gl3d_pbr_draw_model_shadow_instanced(pbr, &k.gm, nil, k.far[:])
            k.gm.lod = 0
        }
    }
}

// ---------------------------------------------------------------------------
// Procedural prop models for worlds that ship no meshes (samples, starters):
// a conifer (trunk + three stacked crowns), a broadleaf tree, a boulder, a
// bush. Units: metres, the base at y = 0.

R3D_World_Prop_Shape :: enum u8 { Conifer, Broadleaf, Boulder, Bush, Crate, Rock_Spire }

r3d_world_prop_model :: proc(shape: R3D_World_Prop_Shape, tint: [3]f32 = {1, 1, 1}) -> (m: R3D_Model) {
    mat :: proc(m: ^R3D_Model, col: [3]f32, rough: f32) -> int {
        mt := r3d_default_material()
        mt.base_color = {col.r, col.g, col.b, 1}
        mt.roughness = rough
        append(&m.materials, mt)
        return len(m.materials) - 1
    }
    add :: proc(m: ^R3D_Model, mesh: R3D_Mesh_Data, xf: linalg.Matrix4f32, mi: int) {
        md := mesh
        nm := linalg.transpose(linalg.inverse(xf))
        for &v in md.vertices {
            v.pos = r3d_mat4_transform_point(xf, v.pos)
            v.normal = linalg.normalize((nm * [4]f32{v.normal.x, v.normal.y, v.normal.z, 0}).xyz)
        }
        r3d_model_add_mesh(m, "part", &md, mi)
        r3d_mesh_data_destroy(&md)
    }
    T :: linalg.matrix4_translate_f32
    S :: linalg.matrix4_scale_f32
    switch shape {
    case .Conifer:
        bark := mat(&m, [3]f32{0.3, 0.2, 0.13} * tint, 0.9)
        leaf := mat(&m, [3]f32{0.13, 0.27, 0.12} * tint, 0.85)
        add(&m, r3d_mesh_capsule(0.18, 1.4, 8, 3), T({0, 1.4, 0}), bark)
        for i in 0 ..< 3 {
            fi := f32(i)
            add(&m, r3d_mesh_crystal(8, 1.7 - fi * 0.4, 2.2 - fi * 0.3, 0.3), T({0, 2.2 + fi * 1.5, 0}), leaf)
        }
    case .Broadleaf:
        bark := mat(&m, [3]f32{0.32, 0.23, 0.15} * tint, 0.9)
        leaf := mat(&m, [3]f32{0.2, 0.34, 0.12} * tint, 0.8)
        add(&m, r3d_mesh_capsule(0.22, 1.5, 8, 3), T({0, 1.5, 0}), bark)
        add(&m, r3d_mesh_capsule(1.0, 0, 12, 6), T({0, 4.0, 0}) * S({2.2, 1.7, 2.2}), leaf)
        add(&m, r3d_mesh_capsule(1.0, 0, 10, 5), T({0.9, 3.4, 0.5}) * S({1.3, 1.1, 1.3}), leaf)
    case .Boulder:
        stone := mat(&m, [3]f32{0.44, 0.42, 0.39} * tint, 0.92)
        add(&m, r3d_mesh_capsule(1.0, 0, 9, 5), T({0, 0.45, 0}) * S({1.3, 0.85, 1.05}), stone)
        add(&m, r3d_mesh_capsule(1.0, 0, 7, 4), T({0.7, 0.3, 0.4}) * S({0.6, 0.5, 0.55}), stone)
    case .Bush:
        leaf := mat(&m, [3]f32{0.18, 0.32, 0.13} * tint, 0.85)
        add(&m, r3d_mesh_capsule(1.0, 0, 9, 5), T({0, 0.5, 0}) * S({0.9, 0.6, 0.9}), leaf)
    case .Crate:
        wood := mat(&m, [3]f32{0.5, 0.36, 0.2} * tint, 0.8)
        add(&m, r3d_mesh_cube(), T({0, 0.5, 0}), wood)
    case .Rock_Spire:
        stone := mat(&m, [3]f32{0.4, 0.38, 0.36} * tint, 0.9)
        add(&m, r3d_mesh_crystal(6, 1.0, 3.5, 0.4), T({0, 0.4, 0}), stone)
    }
    return
}

// One-cell-per-ring colour for debug views: the LOD a cell's nearest chunk
// would get at distance d.
world_ring_of :: proc(ws: ^World_Stream, d: f32) -> int {
    base := ws.desc.cell_size * 0.5
    if d <= base { return 0 }
    return min(int(math.floor(math.log2(d / base))) + 1, 7)
}
