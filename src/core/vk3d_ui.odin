package voidengine

// ============================================================================
// vk3d_ui — the UI / HUD overlay on the Vulkan path, the counterpart of
// gl3d_ui.odin: rects, HUD font glyphs and images (ui_image.odin) of a ui.odin
// draw list, drawn with alpha blending over the composited frame inside the
// composite pass. Set r.ui_cmds before vk3d_end_frame; it is drawn and cleared
// there. Shaders: vk_ui.vert / vk_ui.frag (compiled like the other vk_*
// shaders); when their SPIR-V is missing the renderer still runs, without UI.
// The font and image atlases are uploaded as textures and replaced (after a
// device wait) when their version changes, which happens only while new
// glyphs or images arrive.
// ============================================================================

import "core:fmt"
import vk "vendor:vulkan"

VK3D_Ui :: struct {
    layout:        vk.PipelineLayout,
    pipeline:      vk.Pipeline,
    font:          VK3D_Texture,
    images:        VK3D_Texture,
    font_version:  u32,
    image_version: u32,
    bufs:          [VK3D_FRAMES_IN_FLIGHT]VK3D_Ui_Buffer,
}

VK3D_Ui_Buffer :: struct {
    buf:      vk.Buffer,
    mem:      vk.DeviceMemory,
    mapped:   rawptr,
    capacity: int, // vertices
}

// Creates the overlay pipeline (vk_ui.vert/.frag from shader_dir). Returns
// false, leaving the overlay off, when the shaders are not there.
@(private)
vk3d_ui_init :: proc(r: ^VK3D_Renderer, shader_dir: string) -> bool {
    vert, ok_v := vk3d_load_shader_module(r, shader_dir, "vk_ui.vert")
    frag, ok_f := vk3d_load_shader_module(r, shader_dir, "vk_ui.frag")
    defer {
        if ok_v { vk.DestroyShaderModule(r.device, vert, nil) }
        if ok_f { vk.DestroyShaderModule(r.device, frag, nil) }
    }
    if !ok_v || !ok_f {
        report_eprintln("vk3d: vk_ui shaders missing, UI overlay off (make vk-shaders)")
        return false
    }
    sets := [1]vk.DescriptorSetLayout{r.tex_set_layout}
    push := vk.PushConstantRange{stageFlags = {.VERTEX}, offset = 0, size = 16}
    lci := vk.PipelineLayoutCreateInfo{
        sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
        setLayoutCount         = 1,
        pSetLayouts            = &sets[0],
        pushConstantRangeCount = 1,
        pPushConstantRanges    = &push,
    }
    if vk.CreatePipelineLayout(r.device, &lci, nil, &r.ui.layout) != .SUCCESS {
        report_eprintln("vk3d: ui pipeline layout failed")
        return false
    }
    stages := [2]vk.PipelineShaderStageCreateInfo{
        {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vert, pName = "main"},
        {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = frag, pName = "main"},
    }
    binding := vk.VertexInputBindingDescription{binding = 0, stride = size_of(Ui_Vertex), inputRate = .VERTEX}
    attrs := [3]vk.VertexInputAttributeDescription{
        {location = 0, binding = 0, format = .R32G32_SFLOAT, offset = u32(offset_of(Ui_Vertex, pos))},
        {location = 1, binding = 0, format = .R8G8B8A8_UNORM, offset = u32(offset_of(Ui_Vertex, col))},
        {location = 2, binding = 0, format = .R32G32_SFLOAT, offset = u32(offset_of(Ui_Vertex, uv))},
    }
    vi := vk.PipelineVertexInputStateCreateInfo{
        sType                           = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
        vertexBindingDescriptionCount   = 1,
        pVertexBindingDescriptions      = &binding,
        vertexAttributeDescriptionCount = 3,
        pVertexAttributeDescriptions    = &attrs[0],
    }
    ia := vk.PipelineInputAssemblyStateCreateInfo{sType = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, topology = .TRIANGLE_LIST}
    vp := vk.PipelineViewportStateCreateInfo{sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO, viewportCount = 1, scissorCount = 1}
    rs := vk.PipelineRasterizationStateCreateInfo{
        sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        polygonMode = .FILL,
        cullMode    = {},
        frontFace   = .COUNTER_CLOCKWISE,
        lineWidth   = 1.0,
    }
    ms := vk.PipelineMultisampleStateCreateInfo{sType = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, rasterizationSamples = {._1}}
    ds := vk.PipelineDepthStencilStateCreateInfo{sType = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO}
    blend_att := vk.PipelineColorBlendAttachmentState{
        blendEnable         = true,
        srcColorBlendFactor = .SRC_ALPHA,
        dstColorBlendFactor = .ONE_MINUS_SRC_ALPHA,
        colorBlendOp        = .ADD,
        srcAlphaBlendFactor = .ONE,
        dstAlphaBlendFactor = .ONE_MINUS_SRC_ALPHA,
        alphaBlendOp        = .ADD,
        colorWriteMask      = {.R, .G, .B, .A},
    }
    cb := vk.PipelineColorBlendStateCreateInfo{sType = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, attachmentCount = 1, pAttachments = &blend_att}
    dyn_states := [2]vk.DynamicState{.VIEWPORT, .SCISSOR}
    dyn := vk.PipelineDynamicStateCreateInfo{sType = .PIPELINE_DYNAMIC_STATE_CREATE_INFO, dynamicStateCount = 2, pDynamicStates = &dyn_states[0]}
    color_formats := [1]vk.Format{r.swap_format}
    rendering := vk3d_rendering_info(color_formats[:])
    ci := vk.GraphicsPipelineCreateInfo{
        sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
        stageCount          = 2,
        pStages             = &stages[0],
        pVertexInputState   = &vi,
        pInputAssemblyState = &ia,
        pViewportState      = &vp,
        pRasterizationState = &rs,
        pMultisampleState   = &ms,
        pDepthStencilState  = &ds,
        pColorBlendState    = &cb,
        pDynamicState       = &dyn,
        layout              = r.ui.layout,
        pNext               = &rendering,
    }
    if vk.CreateGraphicsPipelines(r.device, 0, 1, &ci, nil, &r.ui.pipeline) != .SUCCESS {
        report_eprintln("vk3d: ui pipeline creation failed")
        vk.DestroyPipelineLayout(r.device, r.ui.layout, nil)
        r.ui.layout = 0
        return false
    }
    return true
}

@(private)
vk3d_ui_shutdown :: proc(r: ^VK3D_Renderer) {
    for &b in r.ui.bufs {
        if b.buf != 0 { vk.DestroyBuffer(r.device, b.buf, nil); vk.FreeMemory(r.device, b.mem, nil) }
        b = {}
    }
    if r.ui.font.image != 0 { vk3d_destroy_texture(r, r.ui.font) }
    if r.ui.images.image != 0 { vk3d_destroy_texture(r, r.ui.images) }
    if r.ui.pipeline != 0 { vk.DestroyPipeline(r.device, r.ui.pipeline, nil) }
    if r.ui.layout != 0 { vk.DestroyPipelineLayout(r.device, r.ui.layout, nil) }
    r.ui = {}
}

// Re-uploads the font / image atlases that changed (called before the
// frame's command buffer records, while nothing of this frame is in flight;
// replacing a texture waits for the device, which vk3d_destroy_texture does).
@(private)
vk3d_ui_prepare :: proc(r: ^VK3D_Renderer) -> (verts: [dynamic]Ui_Vertex, ok: bool) {
    cmds := r.ui_cmds
    r.ui_cmds = nil
    if overlay := prof_overlay_cmds({f32(r.width), f32(r.height)}); len(overlay) > 0 {
        all := make([]Ui_Cmd, len(cmds) + len(overlay), context.temp_allocator)
        copy(all, cmds)
        copy(all[len(cmds):], overlay)
        cmds = all
    }
    if r.ui.pipeline == 0 || len(cmds) == 0 { return }
    has_glyphs, has_images := ui_cmds_bake(cmds)
    if has_glyphs || r.ui.font.image == 0 {
        a := ui_font_atlas()
        if r.ui.font.image == 0 || r.ui.font_version != a.version {
            rgba := make([]u8, UI_FONT_ATLAS_SIZE * UI_FONT_ATLAS_SIZE * 4, context.temp_allocator)
            for v, i in a.pixels { rgba[i * 4] = 255; rgba[i * 4 + 1] = 255; rgba[i * 4 + 2] = 255; rgba[i * 4 + 3] = v }
            if r.ui.font.image != 0 { vk3d_destroy_texture(r, r.ui.font) }
            r.ui.font = vk3d_upload_pixels(r, rgba, UI_FONT_ATLAS_SIZE, UI_FONT_ATLAS_SIZE, false)
            r.ui.font_version = a.version
        }
    }
    {
        a := ui_image_atlas()
        if has_images && a.pixels != nil && (r.ui.images.image == 0 || r.ui.image_version != a.version) {
            if r.ui.images.image != 0 { vk3d_destroy_texture(r, r.ui.images) }
            r.ui.images = vk3d_upload_pixels(r, a.pixels, UI_IMAGE_ATLAS_SIZE, UI_IMAGE_ATLAS_SIZE, false)
            r.ui.image_version = a.version
        }
    }
    verts = ui_cmds_vertices(cmds)
    return verts, len(verts) > 0
}

// Records the overlay into the open composite pass.
@(private)
vk3d_ui_record :: proc(r: ^VK3D_Renderer, cmd: vk.CommandBuffer, verts: []Ui_Vertex) {
    b := &r.ui.bufs[r.frame_index]
    if len(verts) > b.capacity {
        // this frame's previous buffer finished with the fence wait in begin_frame
        if b.buf != 0 { vk.DestroyBuffer(r.device, b.buf, nil); vk.FreeMemory(r.device, b.mem, nil) }
        b.capacity = max(len(verts), b.capacity * 2, 6 * 1024)
        b.buf, b.mem = vk3d_create_buffer(r, vk.DeviceSize(b.capacity * size_of(Ui_Vertex)), {.VERTEX_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
        vk.MapMemory(r.device, b.mem, 0, vk.DeviceSize(vk.WHOLE_SIZE), {}, &b.mapped)
    }
    copy(([^]Ui_Vertex)(b.mapped)[:len(verts)], verts)
    images := r.ui.images.image != 0 ? r.ui.images : r.flat_normal
    set, ok := vk3d_get_tex_set(r, r.ui.font, images)
    if !ok { return }
    vk.CmdBindPipeline(cmd, .GRAPHICS, r.ui.pipeline)
    vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.ui.layout, 0, 1, &set, 0, nil)
    size := [4]f32{f32(r.width), f32(r.height), 0, 0}
    vk.CmdPushConstants(cmd, r.ui.layout, {.VERTEX}, 0, 16, &size)
    offset := vk.DeviceSize(0)
    vk.CmdBindVertexBuffers(cmd, 0, 1, &b.buf, &offset)
    vk.CmdDraw(cmd, u32(len(verts)), 1, 0, 0)
}
