package neon_relay

// The pixel art, all of it ours: text sprites (rows of characters, one per
// pixel, coloured by a palette) turned into textures by the engine's
// ve.pixel_sprite_texture. The merc faces right; the droid is the same rows
// in black with a magenta visor. Palette: neon cyan #00E5FF and magenta
// #FF2BD6 over matte black (the engine's R3D_NEON_* colours).

import "core:strings"
import ve "voidengine:core"

MERC_IDLE := []string{
    "................",
    ".....kkkkk......",
    "....khhhhhk.....",
    "....khhhhhhk....",
    "....khhvvvvk....",
    "....khhhhhhk....",
    ".....kkhhkk.....",
    "....kAAAAAAk....",
    "...kmAaaaaAmk...",
    "...kmaaaaaaagggc",
    "...kaaaaaaaaggk.",
    "...kaaaaaaaak...",
    "....kaaAAaak....",
    "....kkkkkkkk....",
    "....kllllllk....",
    "....kllkkllk....",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "...kbbbk.kbbbk..",
    "...kbbbk.kbbbk..",
    "................",
}

MERC_WALK_A := []string{
    "................",
    ".....kkkkk......",
    "....khhhhhk.....",
    "....khhhhhhk....",
    "....khhvvvvk....",
    "....khhhhhhk....",
    ".....kkhhkk.....",
    "....kAAAAAAk....",
    "...kmAaaaaAmk...",
    "...kmaaaaaaagggc",
    "...kaaaaaaaaggk.",
    "...kaaaaaaaak...",
    "....kaaAAaak....",
    "....kkkkkkkk....",
    "....kllllllk....",
    "...kllkkkllk....",
    "...kllk..kllk...",
    "..kllk....kllk..",
    "..kllk....kllk..",
    ".kllk......kllk.",
    ".kllk......kllk.",
    "kbbbk.....kbbbk.",
    "kbbbk.....kbbbk.",
    "................",
}

MERC_WALK_B := []string{
    "................",
    ".....kkkkk......",
    "....khhhhhk.....",
    "....khhhhhhk....",
    "....khhvvvvk....",
    "....khhhhhhk....",
    ".....kkhhkk.....",
    "....kAAAAAAk....",
    "...kmAaaaaAmk...",
    "...kmaaaaaaagggc",
    "...kaaaaaaaaggk.",
    "...kaaaaaaaak...",
    "....kaaAAaak....",
    "....kkkkkkkk....",
    "....kllllllk....",
    "....kllkkllk....",
    ".....kllkllk....",
    ".....kllkllk....",
    ".....kllkllk....",
    "......kllllk....",
    "......kllllk....",
    ".....kbbbbbbk...",
    ".....kbbbbbbk...",
    "................",
}

MERC_SHOOT := []string{
    "................",
    ".....kkkkk......",
    "....khhhhhk.....",
    "....khhhhhhk....",
    "....khhvvvvk....",
    "....khhhhhhk....",
    ".....kkhhkk.....",
    "....kAAAAAAk....",
    "...kmAaaaaAmk..y",
    "...kmaaaaaaggggY",
    "...kaaaaaaaakk.y",
    "...kaaaaaaaak...",
    "....kaaAAaak....",
    "....kkkkkkkk....",
    "....kllllllk....",
    "...kllkkkllk....",
    "...kllk..kllk...",
    "...kllk...kllk..",
    "...kllk...kllk..",
    "...kllk...kllk..",
    "...kllk...kllk..",
    "..kbbbk..kbbbk..",
    "..kbbbk..kbbbk..",
    "................",
}

MERC_DEAD := []string{
    "........................",
    "........................",
    "..........kkkkkkkk......",
    "kbbkllllkkaaaaAAmkhhhk..",
    "kbbkllllkaaaaaaaamkhvvk.",
    "kbbkllllkkaaaaaaakkhhhk.",
    ".kkkkkkkk.kkkkkkk..kkk..",
    "........................",
}

// The hurt frame: idle with the upper body knocked back a pixel.
merc_hurt_rows :: proc(allocator := context.temp_allocator) -> []string {
    out := make([]string, len(MERC_IDLE), allocator)
    for row, i in MERC_IDLE {
        out[i] = i < 13 ? strings.concatenate({row[1:], "."}, allocator) : row
    }
    return out
}

MERC_PALETTE := []ve.Pixel_Color{
    {'k', {7, 7, 10, 255}},
    {'h', {46, 48, 60, 255}},
    {'v', {0, 229, 255, 255}},
    {'a', {58, 61, 74, 255}},
    {'A', {92, 96, 112, 255}},
    {'m', {255, 43, 214, 255}},
    {'g', {107, 112, 128, 255}},
    {'c', {0, 229, 255, 255}},
    {'l', {40, 42, 54, 255}},
    {'b', {20, 20, 27, 255}},
    {'y', {170, 250, 255, 200}},
    {'Y', {240, 255, 255, 255}},
}

DROID_PALETTE := []ve.Pixel_Color{
    {'k', {3, 3, 5, 255}},
    {'h', {22, 22, 28, 255}},
    {'v', {255, 43, 214, 255}},
    {'a', {28, 28, 36, 255}},
    {'A', {54, 54, 66, 255}},
    {'m', {255, 43, 214, 255}},
    {'g', {70, 70, 84, 255}},
    {'c', {255, 43, 214, 255}},
    {'l', {24, 24, 30, 255}},
    {'b', {12, 12, 16, 255}},
    {'y', {255, 170, 240, 200}},
    {'Y', {255, 235, 250, 255}},
}

DATA_CORE := []string{
    "....kk....",
    "...kcCk...",
    "..kcCCCk..",
    ".kcCwCCCk.",
    "kcCwCCCCck",
    "kcCCCCCCck",
    "kcCCCCCcck",
    ".kcCCCcck.",
    "..kcCcck..",
    "...kcck...",
    "....kk....",
    "..kggggk..",
    ".kgGGGGgk.",
    "kkkkkkkkkk",
}

CORE_PALETTE := []ve.Pixel_Color{
    {'k', {4, 30, 40, 255}},
    {'c', {0, 150, 190, 255}},
    {'C', {0, 229, 255, 255}},
    {'w', {220, 255, 255, 255}},
    {'g', {50, 52, 64, 255}},
    {'G', {90, 94, 110, 255}},
}

PANEL := []string{
    "kkkkkkkkkkkkkkkk",
    "kaaaaaaaaaaaaaad",
    "karbbbbbbbbbbbrd",
    "kabbbbbbbbbbbbbd",
    "kabbbbbbbbbbbbbd",
    "kabbbbbbbbbbbbbd",
    "kabbbbbbbbbbbbbd",
    "kabbbbbbbbbbbbbd",
    "kkkkkkkkkkkkkkkk",
    "kaaaaaadkaaaaaad",
    "kabbbbbdkabbbbbd",
    "kabbbbbdkabbbbbd",
    "kabbbbbdkabbbbbd",
    "kabrbbbdkabbbrbd",
    "kdddddddkddddddd",
    "kkkkkkkkkkkkkkkk",
}

PANEL_PALETTE := []ve.Pixel_Color{
    {'k', {9, 9, 13, 255}},
    {'a', {46, 47, 60, 255}},
    {'b', {28, 29, 38, 255}},
    {'d', {18, 18, 25, 255}},
    {'r', {70, 72, 88, 255}},
}

RACK := []string{
    "kkkkkkkkkkkkkkkk",
    "kssssssssssssssk",
    "ksLsssssssssslsk",
    "kssssssssssssssk",
    "kkkkkkkkkkkkkkkk",
    "kssssssssssssssk",
    "kssssssssssssssk",
    "kssssssssssssssk",
    "kkkkkkkkkkkkkkkk",
    "kssssssssssssssk",
    "kslssssssssLsssk",
    "kssssssssssssssk",
    "kkkkkkkkkkkkkkkk",
    "kssssssssssssssk",
    "ksssssssssssslsk",
    "kssssssssssssssk",
}

RACK_PALETTE := []ve.Pixel_Color{
    {'k', {6, 6, 9, 255}},
    {'s', {17, 17, 24, 255}},
    {'L', {0, 229, 255, 255}},
    {'l', {255, 43, 214, 255}},
}

GRATING := []string{
    "cccccccccccccccc",
    "kgkgkgkgkgkgkgkg",
    "gkgkgkgkgkgkgkgk",
    "kkkkkkkkkkkkkkkk",
    "..k..........k..",
}

GRATING_PALETTE := []ve.Pixel_Color{
    {'c', {0, 229, 255, 255}},
    {'k', {9, 9, 13, 255}},
    {'g', {60, 62, 76, 255}},
}

NEON_TUBE := []string{
    ".kk.",
    "kCCk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCwk",
    "kCCk",
    ".kk.",
}

NEON_CYAN_PALETTE := []ve.Pixel_Color{
    {'k', {10, 30, 36, 255}},
    {'C', {0, 229, 255, 255}},
    {'w', {210, 255, 255, 255}},
}

NEON_MAGENTA_PALETTE := []ve.Pixel_Color{
    {'k', {36, 10, 32, 255}},
    {'C', {255, 43, 214, 255}},
    {'w', {255, 215, 248, 255}},
}

SKY_WINDOW := []string{
    "kkkkkkkkkkkkkkkk",
    "knnnnnnnnnnnnnnk",
    "knnnnnnnnnnnnnnk",
    "knnnnnnmnnnnnnnk",
    "knnnbbnnnnnnbnnk",
    "knnnbbnnnbbnbnnk",
    "knbnbbnnnbbnbbnk",
    "knbybbnbnbbybbnk",
    "kbbbbbybbbbbbbbk",
    "kbbybbbbbbybbbbk",
    "kbbbbbbbybbbbbbk",
    "kkkkkkkkkkkkkkkk",
}

SKY_WINDOW_PALETTE := []ve.Pixel_Color{
    {'k', {9, 9, 13, 255}},
    {'n', {28, 12, 44, 255}},
    {'m', {255, 43, 214, 255}},
    {'b', {10, 10, 16, 255}},
    {'y', {0, 200, 230, 255}},
}

HOLO_SIGN := []string{
    "mmmmmmmmmmmm",
    "m..........m",
    "m.MM....MM.m",
    "m..MM..MM..m",
    "m...MMMM...m",
    "m....MM....m",
    "m..........m",
    "m.MMMMMMMM.m",
    "m..........m",
    "m.MM.MM.MM.m",
    "m..........m",
    "mmmmmmmmmmmm",
}

HOLO_PALETTE := []ve.Pixel_Color{
    {'m', {255, 43, 214, 150}},
    {'M', {255, 120, 230, 210}},
}
