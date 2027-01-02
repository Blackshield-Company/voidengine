package voidengine

// ============================================================================
// gl3d_inst — the GL side of instancing at unit counts (inst_set.odin,
// docs/SCALE.md). Every batch of an Inst_Set is drawn with the PBR program's
// instanced path: the instance matrices go through the existing instance ring
// (locations 6-9) and a second ring carries one Inst_Ext per instance
// (location 11: tint, 12: x = pose palette row). Skinned LODs read their four
// joints from the kind's baked pose palette (R3D_Anim_Bake uploaded as a
// RGBA32F texture buffer, unit GL3D_PAL_UNIT): u_instanced = 2 in the shader.
// Rigid LODs (the far box) draw with u_instanced = 1 and the tint. Shadow
// casters use the same path (gl3d_inst_draw(..., shadow = true) between
// gl3d_pbr_shadow_begin_vp and the cascade's end).
//
// Culling of these batches happens on the CPU in inst_set_build with the
// same sphere test as the GPU cull pass (r3d_cull_instance); the GPU cull /
// Hi-Z path (gl3d_cull.odin) compacts matrices only and stays for untinted
// static batches (docs/SCALE.md, gaps).
// ============================================================================

import "core:math/linalg"
import "core:mem"
import gl "vendor:OpenGL"

GL3D_PAL_UNIT :: 27 // pose palettes (vertex stage; free in every pass)
GL3D_INST_EXT_RING :: 65536 // Inst_Ext records (2 MiB)

GL3D_Anim_Palette :: struct {
    buf, tex: u32,
    rows:     int,
}

// Upload a bake's palette (all clips) as a texture buffer.
gl3d_anim_palette_upload :: proc(b: ^R3D_Anim_Bake) -> (p: GL3D_Anim_Palette) {
    if len(b.rows) == 0 { return }
    p.rows = len(b.rows)
    gl.GenBuffers(1, &p.buf)
    gl.BindBuffer(gl.TEXTURE_BUFFER, p.buf)
    gl.BufferData(gl.TEXTURE_BUFFER, len(b.rows) * size_of(linalg.Matrix4f32), raw_data(b.rows), gl.STATIC_DRAW)
    gl.GenTextures(1, &p.tex)
    gl.BindTexture(gl.TEXTURE_BUFFER, p.tex)
    gl.TexBuffer(gl.TEXTURE_BUFFER, gl.RGBA32F, p.buf)
    gl.BindTexture(gl.TEXTURE_BUFFER, 0)
    gl.BindBuffer(gl.TEXTURE_BUFFER, 0)
    return
}

gl3d_anim_palette_destroy :: proc(p: ^GL3D_Anim_Palette) {
    if p.tex != 0 { gl.DeleteTextures(1, &p.tex) }
    if p.buf != 0 { gl.DeleteBuffers(1, &p.buf) }
    p^ = {}
}

// Instancing plus the tint / pose stream (locations 11-12) for a model.
gl3d_model_enable_instancing_ext :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model) {
    if !gm.instancing { gl3d_model_enable_instancing(pbr, gm) }
    if pbr.ext_vbo == 0 {
        gl.GenBuffers(1, &pbr.ext_vbo)
        gl.BindBuffer(gl.ARRAY_BUFFER, pbr.ext_vbo)
        pbr.ext_cap = GL3D_INST_EXT_RING
        gl.BufferData(gl.ARRAY_BUFFER, pbr.ext_cap * size_of(Inst_Ext), nil, gl.STREAM_DRAW)
    }
    for &g in gm.prims {
        gl.BindVertexArray(g.vao)
        gl.BindBuffer(gl.ARRAY_BUFFER, pbr.ext_vbo)
        for c in 0 ..< 2 {
            loc := u32(11 + c)
            gl.EnableVertexAttribArray(loc)
            gl.VertexAttribPointer(loc, 4, gl.FLOAT, false, size_of(Inst_Ext), uintptr(c * 16))
            gl.VertexAttribDivisor(loc, 1)
            gl.DisableVertexAttribArray(loc)
        }
    }
    gm.inst_ext = true
    gl.BindVertexArray(0)
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
}

@(private)
gl3d_inst_upload_ext :: proc(pbr: ^GL3D_Pbr, ext: []Inst_Ext) {
    SZ :: size_of(Inst_Ext)
    gl.BindBuffer(gl.ARRAY_BUFFER, pbr.ext_vbo)
    bytes := len(ext) * SZ
    if len(ext) > pbr.ext_cap {
        for pbr.ext_cap < len(ext) { pbr.ext_cap *= 2 }
        gl.BufferData(gl.ARRAY_BUFFER, pbr.ext_cap * SZ, nil, gl.STREAM_DRAW)
        pbr.ext_off = 0
    } else if pbr.ext_off + bytes > pbr.ext_cap * SZ {
        gl.BufferData(gl.ARRAY_BUFFER, pbr.ext_cap * SZ, nil, gl.STREAM_DRAW) // orphan
        pbr.ext_off = 0
    }
    dst := gl.MapBufferRange(gl.ARRAY_BUFFER, pbr.ext_off, bytes, gl.MAP_WRITE_BIT | gl.MAP_INVALIDATE_RANGE_BIT | gl.MAP_UNSYNCHRONIZED_BIT)
    if dst != nil {
        mem.copy_non_overlapping(dst, raw_data(ext), bytes)
        gl.UnmapBuffer(gl.ARRAY_BUFFER)
    } else {
        gl.BufferSubData(gl.ARRAY_BUFFER, pbr.ext_off, bytes, raw_data(ext))
    }
    pbr.ext_base = pbr.ext_off
    pbr.ext_off += (bytes + 255) &~ 255
    gl.BindBuffer(gl.ARRAY_BUFFER, 0)
}

// Point the bound VAO's tint / pose attributes at this draw's ring range (or
// switch them off).
@(private)
gl3d_inst_ext_attribs :: proc(gm: ^GL3D_Model, on: bool, pbr: ^GL3D_Pbr) {
    if !gm.inst_ext { return }
    if on {
        gl.BindBuffer(gl.ARRAY_BUFFER, pbr.ext_vbo)
        for c in 0 ..< 2 {
            gl.VertexAttribPointer(u32(11 + c), 4, gl.FLOAT, false, size_of(Inst_Ext), uintptr(pbr.ext_base + c * 16))
            gl.EnableVertexAttribArray(u32(11 + c))
        }
        gl.BindBuffer(gl.ARRAY_BUFFER, 0)
    } else {
        for c in 0 ..< 2 { gl.DisableVertexAttribArray(u32(11 + c)) }
    }
}

@(private)
gl3d_inst_bind_palette :: proc(pbr: ^GL3D_Pbr, instanced: bool) {
    if !instanced || !pbr.ext_on || pbr.pal_tex == 0 { return }
    gl.ActiveTexture(gl.TEXTURE0 + GL3D_PAL_UNIT)
    gl.BindTexture(gl.TEXTURE_BUFFER, pbr.pal_tex)
    gl.ActiveTexture(gl.TEXTURE0)
}

// Does primitive pi of this draw skin from the pose palette?
@(private)
gl3d_inst_prim_skinned :: proc(pbr: ^GL3D_Pbr, gm: ^GL3D_Model, pi: int) -> bool {
    return pbr.ext_on && pbr.pal_tex != 0 && gm.inst_ext && gm.src.prims[pi].skin >= 0
}

// Draw every batch of a built set: models[kind] (gl3d_model_enable_instancing_ext
// done), palettes[kind] (nil for static kinds). shadow = true draws casters
// (inside a shadow pass). Returns the instanced draw calls issued.
gl3d_inst_draw :: proc(r: ^GL3D_Renderer, pbr: ^GL3D_Pbr, s: ^Inst_Set, models: []^GL3D_Model, palettes: []^GL3D_Anim_Palette, shadow := false) -> int {
    before := pbr.inst_draws
    for b in s.batches {
        if b.kind >= len(models) || models[b.kind] == nil { continue }
        gm := models[b.kind]
        if !gm.inst_ext { continue }
        if shadow && b.lod >= s.shadow_lods { continue } // far units cast no shadow (quality knob)
        k := &s.kinds[b.kind]
        keep := gm.lod
        gm.lod = k.mesh_lod[b.lod]
        pal := b.kind < len(palettes) ? palettes[b.kind] : nil
        pbr.ext_on = true
        pbr.pal_tex = k.skinned[b.lod] && pal != nil ? pal.tex : 0
        gl3d_inst_upload_ext(pbr, s.ext[b.first:][:b.count])
        mats := s.mats[b.first:][:b.count]
        if shadow { gl3d_pbr_draw_model_shadow_instanced(pbr, gm, nil, mats) } else { gl3d_pbr_draw_model_instanced(r, pbr, gm, nil, mats) }
        gm.lod = keep
    }
    pbr.ext_on = false
    pbr.pal_tex = 0
    return pbr.inst_draws - before
}
