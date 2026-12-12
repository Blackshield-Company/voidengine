package voidengine

// UI overlay on the GL 3D path: draws a ui.odin draw list (rects in pixels,
// origin top-left) over the composited frame with alpha blending. Set
// r.ui_cmds before gl3d_end_frame; it is drawn and cleared there. HUD font
// glyphs sample the shared atlas (ui_font.odin), baked at their exact size.

import "core:math"
import gl "vendor:OpenGL"

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
UI_VERT :: `#version 330 core
layout(location = 0) in vec2 a_pos;
layout(location = 1) in vec4 a_col;
layout(location = 2) in vec2 a_uv;
uniform vec2 u_size;
out vec4 v_col;
out vec2 v_uv;
void main() {
    v_col = a_col;
    v_uv = a_uv;
    gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, 1.0 - a_pos.y / u_size.y * 2.0, 0.0, 1.0);
}`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
UI_FRAG :: `#version 330 core
in vec4 v_col;
in vec2 v_uv;
uniform sampler2D u_font;
out vec4 o_col;
void main() {
    float a = v_uv.x < 0.0 ? 1.0 : texture(u_font, v_uv).r;
    o_col = vec4(v_col.rgb, v_col.a * a);
}`

@(private="file")
Ui_Vertex :: struct { pos: [2]f32, col: [4]u8, uv: [2]f32 }

gl3d_ui_flush :: proc(r: ^GL3D_Renderer) {
    cmds := r.ui_cmds
    r.ui_cmds = nil
    if len(cmds) == 0 { return }
    if r.ui_prog == 0 {
        ok: bool
        r.ui_prog, ok = gl3d_build_program(UI_VERT, UI_FRAG)
        if !ok { r.ui_prog = 0; return }
        gl.GenVertexArrays(1, &r.ui_vao)
        gl.GenBuffers(1, &r.ui_vbo)
        gl.BindVertexArray(r.ui_vao)
        gl.BindBuffer(gl.ARRAY_BUFFER, r.ui_vbo)
        gl.EnableVertexAttribArray(0)
        gl.VertexAttribPointer(0, 2, gl.FLOAT, false, size_of(Ui_Vertex), 0)
        gl.EnableVertexAttribArray(1)
        gl.VertexAttribPointer(1, 4, gl.UNSIGNED_BYTE, true, size_of(Ui_Vertex), offset_of(Ui_Vertex, col))
        gl.EnableVertexAttribArray(2)
        gl.VertexAttribPointer(2, 2, gl.FLOAT, false, size_of(Ui_Vertex), offset_of(Ui_Vertex, uv))
        gl.BindVertexArray(0)
    }
    // bake the glyphs first (the atlas may reset once when full), then upload
    has_glyphs := false
    for attempt in 0 ..< 2 {
        resets := ui_font_atlas().resets
        for c in cmds { if c.glyph > 0 { has_glyphs = true; ui_font_atlas_glyph(int(c.glyph) - 1, ui_font_px_at(c.glyph_px, 1)) } }
        if ui_font_atlas().resets == resets { break }
        _ = attempt
    }
    if has_glyphs { gl3d_ui_font_upload(r) }
    S :: f32(UI_FONT_ATLAS_SIZE)
    verts := make([dynamic]Ui_Vertex, 0, len(cmds) * 6, context.temp_allocator)
    for c in cmds {
        if c.color[3] == 0 { continue }
        if c.glyph > 0 {
            e, ok := ui_font_atlas_glyph(int(c.glyph) - 1, ui_font_px_at(c.glyph_px, 1))
            if !ok { continue }
            ex := f32(ui_font_px_at(c.glyph_px, 1)) / c.glyph_px
            x0 := math.round(c.rect.x) + f32(e.ox) / ex
            y0 := math.round(c.rect.y) + f32(e.oy) / ex
            x1, y1 := x0 + f32(e.w) / ex, y0 + f32(e.h) / ex
            u0, v0 := f32(e.x) / S, f32(e.y) / S
            u1, v1 := f32(e.x + e.w) / S, f32(e.y + e.h) / S
            append(&verts, Ui_Vertex{{x0, y0}, c.color, {u0, v0}}, Ui_Vertex{{x1, y0}, c.color, {u1, v0}}, Ui_Vertex{{x1, y1}, c.color, {u1, v1}},
                           Ui_Vertex{{x0, y0}, c.color, {u0, v0}}, Ui_Vertex{{x1, y1}, c.color, {u1, v1}}, Ui_Vertex{{x0, y1}, c.color, {u0, v1}})
            continue
        }
        if c.rect.w <= 0 || c.rect.h <= 0 { continue }
        x0, y0, x1, y1 := c.rect.x, c.rect.y, c.rect.x + c.rect.w, c.rect.y + c.rect.h
        NO :: [2]f32{-1, -1}
        append(&verts, Ui_Vertex{{x0, y0}, c.color, NO}, Ui_Vertex{{x1, y0}, c.color, NO}, Ui_Vertex{{x1, y1}, c.color, NO},
                       Ui_Vertex{{x0, y0}, c.color, NO}, Ui_Vertex{{x1, y1}, c.color, NO}, Ui_Vertex{{x0, y1}, c.color, NO})
    }
    if len(verts) == 0 { return }
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.CULL_FACE)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.UseProgram(r.ui_prog)
    gl.Uniform2f(gl.GetUniformLocation(r.ui_prog, "u_size"), f32(r.width), f32(r.height))
    gl.ActiveTexture(gl.TEXTURE0)
    gl.BindTexture(gl.TEXTURE_2D, r.ui_font_tex)
    gl.Uniform1i(gl.GetUniformLocation(r.ui_prog, "u_font"), 0)
    gl.BindVertexArray(r.ui_vao)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.ui_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, len(verts) * size_of(Ui_Vertex), raw_data(verts), gl.STREAM_DRAW)
    gl.DrawArrays(gl.TRIANGLES, 0, i32(len(verts)))
    gl.BindVertexArray(0)
    gl.Disable(gl.BLEND)
}

@(private="file")
gl3d_ui_font_upload :: proc(r: ^GL3D_Renderer) {
    a := ui_font_atlas()
    if r.ui_font_tex == 0 {
        gl.GenTextures(1, &r.ui_font_tex)
        gl.BindTexture(gl.TEXTURE_2D, r.ui_font_tex)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
        gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
        gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
        gl.TexImage2D(gl.TEXTURE_2D, 0, gl.R8, UI_FONT_ATLAS_SIZE, UI_FONT_ATLAS_SIZE, 0, gl.RED, gl.UNSIGNED_BYTE, &a.pixels[0])
        gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
        r.ui_font_version = a.version
        return
    }
    if r.ui_font_version == a.version { return }
    gl.BindTexture(gl.TEXTURE_2D, r.ui_font_tex)
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
    gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, UI_FONT_ATLAS_SIZE, UI_FONT_ATLAS_SIZE, gl.RED, gl.UNSIGNED_BYTE, &a.pixels[0])
    gl.PixelStorei(gl.UNPACK_ALIGNMENT, 4)
    r.ui_font_version = a.version
}

gl3d_ui_destroy :: proc(r: ^GL3D_Renderer) {
    if r.ui_font_tex != 0 { gl.DeleteTextures(1, &r.ui_font_tex); r.ui_font_tex = 0 }
    if r.ui_prog != 0 { gl.DeleteProgram(r.ui_prog); r.ui_prog = 0 }
    if r.ui_vao != 0 { gl.DeleteVertexArrays(1, &r.ui_vao); r.ui_vao = 0 }
    if r.ui_vbo != 0 { gl.DeleteBuffers(1, &r.ui_vbo); r.ui_vbo = 0 }
}
