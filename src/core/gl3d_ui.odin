package voidengine

// UI overlay on the GL 3D path: draws a ui.odin draw list (rects in pixels,
// origin top-left) over the composited frame with alpha blending. Set
// r.ui_cmds before gl3d_end_frame; it is drawn and cleared there.

import gl "vendor:OpenGL"

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
UI_VERT :: `#version 330 core
layout(location = 0) in vec2 a_pos;
layout(location = 1) in vec4 a_col;
uniform vec2 u_size;
out vec4 v_col;
void main() {
    v_col = a_col;
    gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, 1.0 - a_pos.y / u_size.y * 2.0, 0.0, 1.0);
}`

@(private) // package-wide: the Vulkan port catalog reads it (r3d_vkport.odin)
UI_FRAG :: `#version 330 core
in vec4 v_col;
out vec4 o_col;
void main() { o_col = v_col; }`

@(private="file")
Ui_Vertex :: struct { pos: [2]f32, col: [4]u8 }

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
        gl.BindVertexArray(0)
    }
    verts := make([dynamic]Ui_Vertex, 0, len(cmds) * 6, context.temp_allocator)
    for c in cmds {
        if c.rect.w <= 0 || c.rect.h <= 0 || c.color[3] == 0 { continue }
        x0, y0, x1, y1 := c.rect.x, c.rect.y, c.rect.x + c.rect.w, c.rect.y + c.rect.h
        append(&verts, Ui_Vertex{{x0, y0}, c.color}, Ui_Vertex{{x1, y0}, c.color}, Ui_Vertex{{x1, y1}, c.color},
                       Ui_Vertex{{x0, y0}, c.color}, Ui_Vertex{{x1, y1}, c.color}, Ui_Vertex{{x0, y1}, c.color})
    }
    if len(verts) == 0 { return }
    gl.Disable(gl.DEPTH_TEST)
    gl.Disable(gl.CULL_FACE)
    gl.Enable(gl.BLEND)
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA)
    gl.UseProgram(r.ui_prog)
    gl.Uniform2f(gl.GetUniformLocation(r.ui_prog, "u_size"), f32(r.width), f32(r.height))
    gl.BindVertexArray(r.ui_vao)
    gl.BindBuffer(gl.ARRAY_BUFFER, r.ui_vbo)
    gl.BufferData(gl.ARRAY_BUFFER, len(verts) * size_of(Ui_Vertex), raw_data(verts), gl.STREAM_DRAW)
    gl.DrawArrays(gl.TRIANGLES, 0, i32(len(verts)))
    gl.BindVertexArray(0)
    gl.Disable(gl.BLEND)
}

gl3d_ui_destroy :: proc(r: ^GL3D_Renderer) {
    if r.ui_prog != 0 { gl.DeleteProgram(r.ui_prog); r.ui_prog = 0 }
    if r.ui_vao != 0 { gl.DeleteVertexArrays(1, &r.ui_vao); r.ui_vao = 0 }
    if r.ui_vbo != 0 { gl.DeleteBuffers(1, &r.ui_vbo); r.ui_vbo = 0 }
}
