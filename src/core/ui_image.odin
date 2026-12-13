package voidengine

// ============================================================================
// ui_image — images and icons in the UI draw list (HUD portraits, item
// icons, button glyphs, a minimap frame). Images are packed into one shared
// RGBA atlas (like the HUD font's glyph atlas), so every renderer draws them
// from a single texture: ui_draw_sdl on the 2D path, gl3d_ui on GL 3D and the
// Vulkan overlay (vk3d_ui.odin). A draw command keeps the image handle and a
// pixel region of it; renderers resolve it against the atlas when they draw.
//
//   heart := ve.ui_icon(.Heart)                         // built-in, drawn in code
//   portrait, _ := ve.ui_image_load("assets/ui/hero.png")
//   ve.ui_image(&ui, {24, 24, 48, 48}, portrait)
//   ve.ui_icon_label(&ui, 24, 90, heart, "3", 2, {220, 60, 60, 255})
//
// Images are tinted by the command colour (white = as is). Built-in icons are
// white shapes with a dark rim and soft top-down shading, made to be tinted.
// ui_images_clear drops every image (handles become invalid).
// ============================================================================

import "base:intrinsics"
import "core:image"
import _ "core:image/png"
import "core:math"
import "core:reflect"
import "core:strings"

UI_IMAGE_ATLAS_SIZE :: 1024
UI_IMAGE_PAD        :: 4 // edge texels repeated around each image (no bleeding when filtered or mipmapped)

// Handle of an image in the atlas; 0 = none.
Ui_Image :: distinct u16

Ui_Image_Entry :: struct { x, y, w, h: i32 } // inside the atlas, without padding

Ui_Image_Atlas :: struct {
    pixels:  []u8, // RGBA8, straight alpha, UI_IMAGE_ATLAS_SIZE squared (allocated on first use)
    entries: [dynamic]Ui_Image_Entry,
    shelf_x, shelf_y, shelf_h: i32,
    version: u32, // bumps whenever pixels change (renderers re-upload)
    icons:   [Ui_Icon]Ui_Image,
}

@(private="file")
ui_image_atlas_data: Ui_Image_Atlas

// The shared atlas (renderers read pixels/version; tests inspect it).
ui_image_atlas :: proc() -> ^Ui_Image_Atlas { return &ui_image_atlas_data }

// Adds an RGBA8 image (w*h*4 bytes, straight alpha). Fails when the atlas is full.
ui_image_add :: proc(pixels: []u8, w, h: int) -> (img: Ui_Image, ok: bool) {
    a := &ui_image_atlas_data
    if w <= 0 || h <= 0 || len(pixels) < w * h * 4 { return 0, false }
    pw, ph := i32(w) + 2 * UI_IMAGE_PAD, i32(h) + 2 * UI_IMAGE_PAD
    if pw > UI_IMAGE_ATLAS_SIZE || ph > UI_IMAGE_ATLAS_SIZE || len(a.entries) >= int(max(u16)) - 1 { return 0, false }
    if a.shelf_x + pw > UI_IMAGE_ATLAS_SIZE { a.shelf_x = 0; a.shelf_y += a.shelf_h; a.shelf_h = 0 }
    if a.shelf_y + ph > UI_IMAGE_ATLAS_SIZE { return 0, false }
    if a.pixels == nil { a.pixels = make([]u8, UI_IMAGE_ATLAS_SIZE * UI_IMAGE_ATLAS_SIZE * 4) }
    ox, oy := a.shelf_x, a.shelf_y
    for y in 0 ..< ph {
        sy := math.clamp(int(y) - UI_IMAGE_PAD, 0, h - 1)
        for x in 0 ..< pw {
            sx := math.clamp(int(x) - UI_IMAGE_PAD, 0, w - 1)
            d := (int(oy + y) * UI_IMAGE_ATLAS_SIZE + int(ox + x)) * 4
            s := (sy * w + sx) * 4
            copy(a.pixels[d:d + 4], pixels[s:s + 4])
        }
    }
    a.shelf_x += pw
    a.shelf_h = max(a.shelf_h, ph)
    append(&a.entries, Ui_Image_Entry{ox + UI_IMAGE_PAD, oy + UI_IMAGE_PAD, i32(w), i32(h)})
    a.version += 1
    return Ui_Image(len(a.entries)), true
}

// Loads a PNG (any core:image format) into the atlas.
ui_image_load :: proc(path: string) -> (img: Ui_Image, ok: bool) {
    im, err := image.load_from_file(path, {.alpha_add_if_missing})
    if err != nil { return 0, false }
    defer image.destroy(im)
    if im.channels != 4 || im.depth != 8 { return 0, false }
    // core:image kept pixels in a bytes.Buffer (read via .buf) through Odin
    // dev-2026-10; dev-2026-12 made it a [dynamic]u8. Pick the access at
    // compile time so this builds on both.
    px: []u8
    when intrinsics.type_has_field(intrinsics.type_field_type(image.Image, "pixels"), "buf") {
        px = im.pixels.buf[:]
    } else {
        px = im.pixels[:]
    }
    return ui_image_add(px, im.width, im.height)
}

ui_image_entry :: proc(img: Ui_Image) -> (e: Ui_Image_Entry, ok: bool) {
    a := &ui_image_atlas_data
    if img == 0 || int(img) > len(a.entries) { return {}, false }
    return a.entries[int(img) - 1], true
}

ui_image_size :: proc(img: Ui_Image) -> [2]f32 {
    e, _ := ui_image_entry(img)
    return {f32(e.w), f32(e.h)}
}

// Drops every image and icon; earlier handles become invalid.
ui_images_clear :: proc() {
    a := &ui_image_atlas_data
    delete(a.pixels)
    delete(a.entries)
    v := a.version
    a^ = {}
    a.version = v + 1
}

// Atlas texel rect of a command's image (its `src` region, or all of it).
ui_image_cmd_texels :: proc(c: Ui_Cmd) -> (x, y, w, h: f32, ok: bool) {
    e := ui_image_entry(c.image) or_return
    if c.src.w > 0 && c.src.h > 0 { return f32(e.x) + c.src.x, f32(e.y) + c.src.y, c.src.w, c.src.h, true }
    return f32(e.x), f32(e.y), f32(e.w), f32(e.h), true
}

// Draws an image (or `src`, a pixel region of it, e.g. a sprite sheet frame)
// stretched over r, tinted (white = unchanged). Clipped like ui_rect.
ui_image :: proc(ui: ^Ui, r: Ui_Rect, img: Ui_Image, tint := Ui_Color{255, 255, 255, 255}, src := Ui_Rect{}) {
    if img == 0 || r.w <= 0 || r.h <= 0 { return }
    r, src := r, src
    if src.w <= 0 || src.h <= 0 { sz := ui_image_size(img); src = {0, 0, sz.x, sz.y} }
    if ui.clipping {
        x0, y0 := max(r.x, ui.clip.x), max(r.y, ui.clip.y)
        x1, y1 := min(r.x + r.w, ui.clip.x + ui.clip.w), min(r.y + r.h, ui.clip.y + ui.clip.h)
        if x1 <= x0 || y1 <= y0 { return }
        kx, ky := src.w / r.w, src.h / r.h
        src = {src.x + (x0 - r.x) * kx, src.y + (y0 - r.y) * ky, (x1 - x0) * kx, (y1 - y0) * ky}
        r = {x0, y0, x1 - x0, y1 - y0}
    }
    append(&ui.cmds, Ui_Cmd{rect = r, color = tint, image = img, src = src})
}

// An icon at line height (12 * scale) followed by text, both in `color`; the
// usual HUD counter ("heart 3", "coin 120"). Returns the width used.
ui_icon_label :: proc(ui: ^Ui, x, y: f32, icon: Ui_Image, text: string, scale: f32, color: Ui_Color, shadow := Ui_Color{0, 0, 0, 170}) -> f32 {
    h := 12 * scale
    ui_image(ui, {x, y - h * 0.1, h * 1.2, h * 1.2}, icon, color)
    tx := x + h * 1.2 + h * 0.3
    ui_text_scaled(ui, tx, y, text, color, scale, shadow)
    return tx - x + ui_text_size(ui, text, scale).x
}

// ---------------------------------------------------------------------------
// Built-in icons: signed-distance shapes rasterised once into the atlas.
// ---------------------------------------------------------------------------

Ui_Icon :: enum u8 { Heart, Shield, Coin, Key, Star, Gem, Potion, Sword, Skull, Gear }

UI_ICON_PX :: 64

// Icon by its lower-case name, for data files ("heart", "potion").
ui_icon_from_name :: proc(name: string) -> (Ui_Icon, bool) {
    for i in Ui_Icon {
        n, _ := strings.to_lower(reflect.enum_string(i), context.temp_allocator)
        if n == name { return i, true }
    }
    return .Heart, false
}

// The built-in icon (rasterised into the atlas on first use; 0 if full).
ui_icon :: proc(icon: Ui_Icon) -> Ui_Image {
    a := &ui_image_atlas_data
    if a.icons[icon] != 0 { return a.icons[icon] }
    px := make([]u8, UI_ICON_PX * UI_ICON_PX * 4, context.temp_allocator)
    ui_icon_raster(icon, px, UI_ICON_PX)
    img, ok := ui_image_add(px, UI_ICON_PX, UI_ICON_PX)
    if !ok { return 0 }
    a.icons[icon] = img
    return img
}

// Shape of an icon at p (unit square, y down, centre 0.5): distance to the
// outline (negative inside, in units of the icon size) and a shade 0..1 for
// inner detail (1 = plain).
@(private="file")
ui_icon_shape :: proc(icon: Ui_Icon, p: [2]f32) -> (d: f32, shade: f32) {
    shade = 1
    switch icon {
    case .Heart:
        q := [2]f32{abs(p.x - 0.5) * 1.45, (0.84 - p.y) * 1.45} // iq's heart, point down
        if q.x + q.y > 1 {
            d = math.sqrt(dot2(q - {0.25, 0.75})) - math.SQRT_TWO / 4
        } else {
            k := 0.5 * max(q.x + q.y, 0)
            d = math.sqrt(min(dot2(q - {0, 1}), dot2(q - {k, k}))) * (q.x - q.y < 0 ? -1 : 1)
        }
        d /= 1.45
    case .Shield:
        // heater shield: flat top, straight sides, two arcs meeting in a point
        box := sd_box(p - {0.5, 0.5}, {0.34, 0.38})
        arcs := max(length2(p - {0.6688, 0.42}) - 0.5088, length2(p - {0.3312, 0.42}) - 0.5088)
        d = p.y > 0.42 ? max(box, arcs) : box
        if d > -0.075 { shade = 0.74 } // raised border
        else if abs(p.x - 0.5) < 0.035 || abs(p.y - 0.4) < 0.035 { shade = 0.86 } // cross
    case .Coin:
        r := length2(p - {0.5, 0.5})
        d = r - 0.4
        if abs(r - 0.31) < 0.025 { shade = 0.7 }
    case .Key:
        bow := abs(length2(p - {0.3, 0.32}) - 0.13) - 0.06
        shaft := sd_segment(p, {0.38, 0.42}, {0.78, 0.82}) - 0.055
        bit1 := sd_segment(p, {0.62, 0.66}, {0.52, 0.76}) - 0.05
        bit2 := sd_segment(p, {0.72, 0.76}, {0.62, 0.86}) - 0.05
        d = min(min(bow, shaft), min(bit1, bit2))
    case .Star:
        d = sd_star5(p - {0.5, 0.53}, 0.42, 0.45)
    case .Gem:
        q := [2]f32{abs(p.x - 0.5), p.y}
        crown := max(max(q.y - 0.4, 0.16 - q.y), (q.x - 0.38 + (0.4 - q.y) * 0.4) * 0.93)
        pav := max(0.4 - q.y, (q.x * 0.7 + (q.y - 0.4) * 0.75 - 0.27))
        d = min(crown, pav)
        if q.y > 0.38 && q.y < 0.42 { shade = 0.75 }
        if q.y < 0.4 && abs(q.x - 0.14) < 0.02 { shade = 0.82 }
    case .Potion:
        body := length2(p - {0.5, 0.62}) - 0.28
        neck := sd_box(p - {0.5, 0.3}, {0.09, 0.14})
        lip := sd_box(p - {0.5, 0.15}, {0.14, 0.04})
        d = min(min(body, neck), lip)
        if p.y > 0.58 && body < -0.03 { shade = 0.78 } // the liquid
    case .Sword:
        blade := max(sd_segment(p, {0.22, 0.22}, {0.66, 0.66}) - 0.075, -(p.x + p.y - 0.36))
        tip := sd_segment(p, {0.14, 0.14}, {0.24, 0.24}) - 0.03
        guard := sd_segment(p, {0.55, 0.79}, {0.79, 0.55}) - 0.05
        grip := sd_segment(p, {0.68, 0.68}, {0.82, 0.82}) - 0.035
        pommel := length2(p - {0.86, 0.86}) - 0.055
        d = min(min(min(blade, tip), min(guard, grip)), pommel)
        if blade < 0 && abs((p.x - p.y)) < 0.012 { shade = 0.8 } // fuller
    case .Skull:
        cranium := length2(p - {0.5, 0.42}) - 0.3
        jaw := sd_box(p - {0.5, 0.7}, {0.17, 0.11}) - 0.03
        d = min(cranium, jaw)
        eye := min(length2(p - {0.38, 0.46}) - 0.08, length2(p - {0.62, 0.46}) - 0.08)
        nose := sd_segment(p, {0.5, 0.56}, {0.5, 0.62}) - 0.025
        d = max(d, -min(eye, nose))
        if p.y > 0.66 && abs(math.mod(p.x - 0.5 + 1, 0.085) - 0.042) < 0.008 { shade = 0.6 } // teeth
    case .Gear:
        q := p - {0.5, 0.5}
        r := length2(q)
        ang := math.atan2(q.y, q.x)
        teeth := math.clamp(math.cos(ang * 8) * 2.2, -1, 1) * 0.05
        d = r - (0.35 + teeth)
        d = max(d, -(r - 0.12))
    }
    return
}

@(private="file") dot2 :: proc "contextless" (v: [2]f32) -> f32 { return v.x * v.x + v.y * v.y }
@(private="file") length2 :: proc "contextless" (v: [2]f32) -> f32 { return math.sqrt(dot2(v)) }

@(private="file")
sd_box :: proc "contextless" (p, b: [2]f32) -> f32 {
    q := [2]f32{abs(p.x) - b.x, abs(p.y) - b.y}
    return length2({max(q.x, 0), max(q.y, 0)}) + min(max(q.x, q.y), 0)
}

@(private="file")
sd_segment :: proc "contextless" (p, a, b: [2]f32) -> f32 {
    pa, ba := p - a, b - a
    h := math.clamp((pa.x * ba.x + pa.y * ba.y) / dot2(ba), 0, 1)
    return length2(pa - ba * h)
}

// Five-pointed star, point up: outer radius r, inner ratio k (fraction of r).
@(private="file")
sd_star5 :: proc "contextless" (p: [2]f32, r, k: f32) -> f32 {
    ang := math.atan2(p.x, -p.y) // 0 at the top
    seg := f32(math.TAU / 5)
    a := math.mod(ang + seg * 10 + seg * 0.5, seg) - seg * 0.5 // -half..half around a point
    rr := length2(p)
    q := [2]f32{abs(a), 0}
    q = {rr * math.sin(q.x), rr * math.cos(q.x)}
    // edge from the point (0, r) to the inner vertex at angle seg/2
    tip := [2]f32{0, r}
    inner := [2]f32{r * k * math.sin(seg * 0.5), r * k * math.cos(seg * 0.5)}
    e := inner - tip
    w := q - tip
    h := math.clamp((w.x * e.x + w.y * e.y) / dot2(e), 0, 1)
    dist := length2(w - e * h)
    side := e.x * w.y - e.y * w.x // > 0 outside
    return side > 0 ? dist : -dist
}

// Fills px (size*size RGBA) with the icon: white body shaded top to bottom,
// inner detail, a 2 px dark rim, antialiased edges.
@(private)
ui_icon_raster :: proc(icon: Ui_Icon, px: []u8, size: int) {
    s := f32(size)
    rim := 2.2 / s
    for y in 0 ..< size {
        for x in 0 ..< size {
            // 4 samples per pixel for the inner detail; the edge from the distance
            p := [2]f32{(f32(x) + 0.5) / s, (f32(y) + 0.5) / s}
            d, _ := ui_icon_shape(icon, p)
            shade: f32 = 0
            for sy in 0 ..< 2 { for sx in 0 ..< 2 {
                _, sh := ui_icon_shape(icon, p + {(f32(sx) - 0.5) * 0.5 / s, (f32(sy) - 0.5) * 0.5 / s})
                shade += sh * 0.25
            } }
            dp := d * s // in pixels
            fill := math.clamp(0.5 - dp - rim * s, 0, 1)      // body, inside the rim
            cover := math.clamp(0.5 - dp, 0, 1)               // body + rim
            light := 1.0 - 0.28 * p.y                    // soft top-down shading
            v := (0.16 + (light * shade - 0.16) * fill)  // rim is dark grey
            i := (y * size + x) * 4
            c := u8(math.clamp(v, 0, 1) * 255 + 0.5)
            px[i], px[i + 1], px[i + 2] = c, c, c
            px[i + 3] = u8(cover * 255 + 0.5)
        }
    }
}
