package ashen_keep

// The pixel art, all of it ours: text sprites (rows of characters, one per
// pixel, coloured by a palette) turned into textures by the engine's
// ve.pixel_sprite_texture. The knights are drawn facing right; the guard is
// the same rows with a darker palette.

import ve "voidengine:core"

HERO_IDLE := []string{
    "......kkkk......",
    ".....khhhhk.....",
    "....khhhhhhk....",
    "....khvvvvhk....",
    "....khhhhhhk....",
    ".....kHHHHk.....",
    "....kmssssmk..w.",
    "...kmssrrssmk.w.",
    "...kmsrrrrsmk.w.",
    "...kmssrrssmk.w.",
    "...kmssrrssmk.w.",
    "...kmssssssmk.w.",
    "...kkSSSSSSkkgw.",
    "....kSSSSSSkgg..",
    "....kSSSSSSk.g..",
    "....kmmkkmmk....",
    "....kmmk.kmmk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "...kbbbk.kbbbk..",
    "...kbbbk.kbbbk..",
    "................",
}

HERO_WALK_A := []string{
    "......kkkk......",
    ".....khhhhk.....",
    "....khhhhhhk....",
    "....khvvvvhk....",
    "....khhhhhhk....",
    ".....kHHHHk.....",
    "....kmssssmk..w.",
    "...kmssrrssmk.w.",
    "...kmsrrrrsmk.w.",
    "...kmssrrssmk.w.",
    "...kmssrrssmk.w.",
    "...kmssssssmk.w.",
    "...kkSSSSSSkkgw.",
    "....kSSSSSSkgg..",
    "....kSSSSSSk.g..",
    "....kmmkkmmk....",
    "...kmmk..kmmk...",
    "...kllk...kllk..",
    "..kllk....kllk..",
    "..kllk.....kllk.",
    "..kllk.....kllk.",
    ".kbbbk....kbbbk.",
    ".kbbbk....kbbbk.",
    "................",
}

HERO_WALK_B := []string{
    "......kkkk......",
    ".....khhhhk.....",
    "....khhhhhhk....",
    "....khvvvvhk....",
    "....khhhhhhk....",
    ".....kHHHHk.....",
    "....kmssssmk..w.",
    "...kmssrrssmk.w.",
    "...kmsrrrrsmk.w.",
    "...kmssrrssmk.w.",
    "...kmssrrssmk.w.",
    "...kmssssssmk.w.",
    "...kkSSSSSSkkgw.",
    "....kSSSSSSkgg..",
    "....kSSSSSSk.g..",
    "....kmmkkmmk....",
    "....kmmkkmmk....",
    ".....kllkllk....",
    ".....kllkllk....",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "...kbbbkkbbbk...",
    "...kbbbkkbbbk...",
    "................",
}

HERO_SLASH := []string{
    "......kkkk......",
    ".....khhhhk.....",
    "....khhhhhhk....",
    "....khvvvvhk....",
    "....khhhhhhk....",
    ".....kHHHHk.....",
    "....kmssssmk....",
    "...kmssrrssmkk..",
    "...kmsrrrrsmmgk.",
    "...kmssrrssmkgwwwwwwwwwwwwwwwww",
    "...kmssrrssk.k..",
    "...kmssssssk....",
    "...kkSSSSSSkk...",
    "....kSSSSSSk....",
    "....kSSSSSSk....",
    "....kmmkkmmk....",
    "....kmmk.kmmk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "....kllk.kllk...",
    "...kbbbk.kbbbk..",
    "...kbbbk.kbbbk..",
    "................",
}

HERO_HURT := []string{
    "................",
    "......kkkk......",
    ".....khhhhk.....",
    "....khhhhhhk....",
    "....khvvvvhk....",
    "....khhhhhhk....",
    ".....kHHHHk.....",
    "...kmssssmk.....",
    "..kmssrrssmk..w.",
    "..kmsrrrrsmk.w..",
    "..kmssrrssmkw...",
    "..kmssrrssmk....",
    "..kmssssssmk....",
    "..kkSSSSSSkk....",
    "...kSSSSSSk.....",
    "...kSSSSSSk.....",
    "...kmmkkmmk.....",
    "...kmmk.kmmk....",
    "...kllk.kllk....",
    "...kllk.kllk....",
    "..kllk...kllk...",
    "..kbbbk..kbbbk..",
    "..kbbbk..kbbbk..",
    "................",
}

HERO_DEAD := []string{
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "..kkkkkkkkkkkk..",
    ".khhvkssrrsslbk.",
    ".khhvkSSrrSSlbkw",
    "..kkkkkkkkkkkk.w",
    "................",
}

RELIC := []string{
    "......kk......",
    ".....kyyk.....",
    "..kk.kyyk.kk..",
    ".kyykkyykkyyk.",
    ".kyyyyyyyyyyk.",
    "..kk.kyyk.kk..",
    ".....kyyk.....",
    "....kyyyyk....",
    "...kyYYYYyk...",
    "..kyYyyyyYyk..",
    "..kkkkkkkkkk..",
}

BRICK := []string{
    "aaaaaaabkaaaaaab",
    "accccccbkacccccb",
    "accccccbkacccccb",
    "abbbbbbbkabbbbbb",
    "kkkkkkkkkkkkkkkk",
    "aaabkaaaaaaabkaa",
    "cccbkaccccccbkac",
    "cccbkaccccccbkac",
    "bbbbkabbbbbbbkab",
    "kkkkkkkkkkkkkkkk",
    "aaaaaaabkaaaaaab",
    "accccccbkacdcccb",
    "acdccccbkacccccb",
    "abbbbbbbkabbbbbb",
    "kkkkkkkkkkkkkkkk",
    "aaabkaaaaaaabkaa",
}

LEDGE := []string{
    "wwwwwwwwwwwwwwww",
    "WwwWwwwWwwwWwwwW",
    "kkkkkkkkkkkkkkkk",
    "..k..........k..",
    "..k..........k..",
}

TORCH := []string{
    "...yy...",
    "..yYYy..",
    "..yYYy..",
    "...yy...",
    "..kggk..",
    "...gg...",
    "...ww...",
    "...ww...",
    "...ww...",
    "..kwwk..",
}

WINDOW := []string{
    "....kkkkkk....",
    "..kkmmmmmmkk..",
    ".kmmmmmmmmmmk.",
    ".kmmmmmmmmmmk.",
    "kmmmmmmmmmmmmk",
    "kmmmmmkkmmmmmk",
    "kmmmmmkkmmmmmk",
    "kkkkkkkkkkkkkk",
    "kmmmmmkkmmmmmk",
    "kmmmmmkkmmmmmk",
    "kmmmmmkkmmmmmk",
    "kmmmmmkkmmmmmk",
    "kmmmmmkkmmmmmk",
    "kkkkkkkkkkkkkk",
}

BANNER := []string{
    "kkkkkkkkkkkk",
    "krrrrrrrrrrk",
    "krrrrwwrrrrk",
    "krrrrwwrrrrk",
    "krrwwwwwwrrk",
    "krrwwwwwwrrk",
    "krrrrwwrrrrk",
    "krrrrwwrrrrk",
    "krrrrwwrrrrk",
    "krrrrrrrrrrk",
    "krrrrrrrrrrk",
    ".krrrrrrrrk.",
    "..krrrrrrk..",
    "...krrrrk...",
    "....krrk....",
    ".....kk.....",
}

// Palettes: k outline, h/H helm, v visor, s/S surcoat, r cross, m mail, l legs,
// b boots, w blade, g hilt; y/Y gold (relic, flame).
HERO_PALETTE := []ve.Pixel_Color{
    {'k', {22, 20, 28, 255}}, {'h', {176, 178, 188, 255}}, {'H', {112, 114, 124, 255}}, {'v', {28, 28, 36, 255}},
    {'s', {222, 214, 194, 255}}, {'S', {168, 160, 142, 255}}, {'r', {176, 22, 30, 255}}, {'m', {118, 120, 130, 255}},
    {'l', {74, 64, 56, 255}}, {'b', {44, 36, 32, 255}}, {'w', {214, 218, 228, 255}}, {'g', {204, 162, 62, 255}},
}
GUARD_PALETTE := []ve.Pixel_Color{
    {'k', {8, 6, 10, 255}}, {'h', {58, 58, 66, 255}}, {'H', {36, 36, 42, 255}}, {'v', {200, 40, 30, 255}},
    {'s', {40, 34, 38, 255}}, {'S', {26, 22, 26, 255}}, {'r', {90, 12, 16, 255}}, {'m', {50, 50, 58, 255}},
    {'l', {34, 30, 30, 255}}, {'b', {18, 14, 14, 255}}, {'w', {150, 150, 160, 255}}, {'g', {110, 90, 50, 255}},
}
RELIC_PALETTE := []ve.Pixel_Color{{'k', {60, 36, 10, 255}}, {'y', {236, 186, 70, 255}}, {'Y', {255, 236, 150, 255}}}
STONE_PALETTE := []ve.Pixel_Color{{'a', {84, 78, 96, 255}}, {'b', {58, 54, 70, 255}}, {'c', {72, 67, 84, 255}}, {'d', {96, 90, 110, 255}}, {'k', {34, 31, 42, 255}}}
LEDGE_PALETTE := []ve.Pixel_Color{{'w', {132, 98, 58, 255}}, {'W', {100, 72, 42, 255}}, {'k', {50, 36, 24, 255}}}
TORCH_PALETTE := []ve.Pixel_Color{{'y', {255, 170, 50, 255}}, {'Y', {255, 240, 170, 255}}, {'g', {120, 90, 40, 255}}, {'w', {80, 56, 34, 255}}, {'k', {30, 22, 16, 255}}}
WINDOW_PALETTE := []ve.Pixel_Color{{'k', {30, 28, 40, 255}}, {'m', {60, 80, 140, 255}}}
BANNER_PALETTE := []ve.Pixel_Color{{'k', {30, 10, 14, 255}}, {'r', {120, 16, 24, 255}}, {'w', {214, 200, 170, 255}}}
