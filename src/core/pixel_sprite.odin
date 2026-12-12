package voidengine

// Pixel art from text: a sprite is rows of characters, each mapped to a colour
// by a palette ('.' or ' ' = transparent unless the palette says otherwise).
// Lets a 2D game ship its own art with no image files to fetch or license.
//
//   KNIGHT := []string{
//       "..hh..",
//       ".hssh.",
//       "..bb..",
//   }
//   PAL := []ve.Pixel_Color{{'h', {150, 150, 160, 255}}, {'s', {220, 180, 140, 255}}, {'b', {120, 20, 30, 255}}}
//   tex := ve.pixel_sprite_texture(renderer, KNIGHT, PAL)
//   ve.pixel_sprite_draw(renderer, tex, x, y, scale = 2, flip = facing < 0)
//
// Frames of an animation are separate row sets of the same size.

import SDL "vendor:sdl2"

Pixel_Color :: struct {
    ch:    u8,
    color: [4]u8, // RGBA
}

// RGBA8 pixels (w x h, rows top to bottom) for a text sprite. Rows shorter
// than the widest are padded transparent; unknown characters are transparent.
pixel_sprite_pixels :: proc(rows: []string, palette: []Pixel_Color, allocator := context.allocator) -> (px: []u8, w, h: int) {
    h = len(rows)
    for r in rows { w = max(w, len(r)) }
    if w == 0 || h == 0 { return nil, 0, 0 }
    px = make([]u8, w * h * 4, allocator)
    for r, y in rows {
        for x in 0 ..< len(r) {
            c := r[x]
            for p in palette {
                if p.ch != c { continue }
                i := (y * w + x) * 4
                px[i], px[i + 1], px[i + 2], px[i + 3] = p.color.r, p.color.g, p.color.b, p.color.a
                break
            }
        }
    }
    return
}

// An SDL texture (blended, nearest filtering) for a text sprite; nil on error.
pixel_sprite_texture :: proc(ren: ^SDL.Renderer, rows: []string, palette: []Pixel_Color) -> ^SDL.Texture {
    px, w, h := pixel_sprite_pixels(rows, palette, context.temp_allocator)
    if w == 0 { return nil }
    surf := SDL.CreateRGBSurfaceWithFormatFrom(raw_data(px), i32(w), i32(h), 32, i32(w * 4), u32(SDL.PixelFormatEnum.RGBA32))
    if surf == nil { return nil }
    defer SDL.FreeSurface(surf)
    SDL.SetHint(SDL.HINT_RENDER_SCALE_QUALITY, "0")
    tex := SDL.CreateTextureFromSurface(ren, surf)
    if tex != nil { SDL.SetTextureBlendMode(tex, .BLEND) }
    return tex
}

// Draw a sprite texture with its top-left at (x, y), scaled by an integer
// factor, mirrored horizontally when `flip`, tinted by `tint` (white = none).
pixel_sprite_draw :: proc(ren: ^SDL.Renderer, tex: ^SDL.Texture, x, y: i32, scale: i32 = 1, flip := false, tint := [4]u8{255, 255, 255, 255}) {
    if tex == nil { return }
    w, h: i32
    SDL.QueryTexture(tex, nil, nil, &w, &h)
    SDL.SetTextureColorMod(tex, tint.r, tint.g, tint.b)
    SDL.SetTextureAlphaMod(tex, tint.a)
    dst := SDL.Rect{x, y, w * scale, h * scale}
    SDL.RenderCopyEx(ren, tex, nil, &dst, 0, nil, flip ? .HORIZONTAL : .NONE)
}
