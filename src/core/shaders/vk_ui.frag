#version 450
// UI overlay (Vulkan): u < 0 plain colour, 0..1 HUD font atlas (alpha),
// 2..3 image atlas (u - 2), tinted by the vertex colour. As gl3d_ui's UI_FRAG.

layout(location=0) in vec4 v_col;
layout(location=1) in vec2 v_uv;

layout(set=0, binding=0) uniform sampler2D u_font;
layout(set=0, binding=1) uniform sampler2D u_images;

layout(location=0) out vec4 frag_color;

void main() {
    if (v_uv.x >= 2.0) {
        frag_color = texture(u_images, vec2(v_uv.x - 2.0, v_uv.y)) * v_col;
    } else {
        float a = v_uv.x < 0.0 ? 1.0 : textureLod(u_font, v_uv, 0.0).a;
        frag_color = vec4(v_col.rgb, v_col.a * a);
    }
}
