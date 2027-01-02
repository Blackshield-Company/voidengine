#version 450
// UI overlay (Vulkan): the ui.odin draw list in pixels, origin top-left,
// drawn over the composited frame. Same vertices as gl3d_ui's UI_VERT.

layout(location=0) in vec2 a_pos;
layout(location=1) in vec4 a_col;
layout(location=2) in vec2 a_uv;

layout(push_constant) uniform Push {
    vec4 u_size; // xy: framebuffer size in pixels
};

layout(location=0) out vec4 v_col;
layout(location=1) out vec2 v_uv;

void main() {
    v_col = a_col;
    v_uv = a_uv;
    gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, a_pos.y / u_size.y * 2.0 - 1.0, 0.0, 1.0);
}
