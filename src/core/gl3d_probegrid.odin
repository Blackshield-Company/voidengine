package voidengine

// The probe grid on the GPU (r3d_probegrid.odin traces it): one RGBA16F 2D
// texture, six texels per probe in a row (x = probe x * 6 + t, y = probe z *
// res.y + probe y):
//
//   t 0, 1, 2   SH of red, green, blue: L0, L1 x, y, z
//   t 3, 4, 5   visibility lobes +x -x, +y -y, +z -z: (mean, mean squared) twice
//
// A probe that has no data yet or sits inside geometry stores -1 in t0.x (its
// red L0, never negative otherwise) and is skipped.
//
// Without the visibility test (R3D_Probe_Grid.no_visibility, the cheap
// tiers) the grid goes up instead as one 3D texture of res.x x res.y x
// 3 res.z (the red, green and blue SH one slab after the other) that the
// shader samples with hardware trilinear filtering: three fetches a pixel
// instead of up to 48, no facing or visibility weights, and probes without
// data take the mean of their neighbours (r3d_probegrid_pack_filtered). env_probegrid (gl3d_env.odin) blends the eight probes around a
// shaded point; inside the grid its irradiance replaces the sky ambient and
// the baked bounce volume (strength 1) or mixes with them (below 1); near the
// edge it fades out over edge_fade metres to the plain sky ambient.
//
//   gl3d_env_set_probe_grid(&env, &grid)   // after r3d_probegrid_bake / _update; uploads when the grid changed
//   gl3d_env_set_probe_grid(&env, nil)     // off (the texture is freed)

import "base:runtime"
import gl "vendor:OpenGL"

GL3D_PROBEGRID_TEXELS :: 6

// Pack a grid into the texture layout above (w x h RGBA floats).
r3d_probegrid_pack :: proc(g: ^R3D_Probe_Grid, allocator := context.allocator) -> (data: []f32, w, h: int) {
    w = g.res.x * GL3D_PROBEGRID_TEXELS
    h = g.res.y * g.res.z
    data = make([]f32, w * h * 4, allocator)
    for id in 0 ..< r3d_probegrid_count(g) {
        c := r3d_probegrid_cell(g, id)
        row := c.z * g.res.y + c.y
        base := (row * w + c.x * GL3D_PROBEGRID_TEXELS) * 4
        p := &g.probes[id]
        for ch in 0 ..< 3 { for k in 0 ..< 4 { data[base + ch * 4 + k] = p.sh[ch][k] } }
        for a in 0 ..< 3 {
            o := base + (3 + a) * 4
            data[o + 0], data[o + 1] = p.vis[a * 2].x, p.vis[a * 2].y
            data[o + 2], data[o + 3] = p.vis[a * 2 + 1].x, p.vis[a * 2 + 1].y
        }
        st := g.state[id]
        if st & R3D_PROBE_HAS_DATA == 0 || st & R3D_PROBE_INSIDE != 0 { data[base] = -1 }
    }
    return
}

// The filtered layout: SH only, w = res.x, h = res.y, d = 3 res.z (red,
// green, blue slabs). Probes without data or inside geometry take the mean
// of their valid neighbours (26-connected; a few passes), so the hardware
// filter does not pull dark values out of walls.
r3d_probegrid_pack_filtered :: proc(g: ^R3D_Probe_Grid, allocator := context.allocator) -> []f32 {
    n := r3d_probegrid_count(g)
    sh := make([][3][4]f32, n, context.temp_allocator)
    ok := make([]bool, n, context.temp_allocator)
    next := make([]bool, n, context.temp_allocator)
    for id in 0 ..< n {
        sh[id] = g.probes[id].sh
        st := g.state[id]
        ok[id] = st & R3D_PROBE_HAS_DATA != 0 && st & R3D_PROBE_INSIDE == 0
    }
    for _ in 0 ..< 4 {
        copy(next, ok)
        changed := false
        for id in 0 ..< n {
            if ok[id] { continue }
            c := r3d_probegrid_cell(g, id)
            sum: [3][4]f32
            cnt := 0
            for dz in -1 ..= 1 { for dy in -1 ..= 1 { for dx in -1 ..= 1 {
                q := c + {dx, dy, dz}
                if q.x < 0 || q.y < 0 || q.z < 0 || q.x >= g.res.x || q.y >= g.res.y || q.z >= g.res.z { continue }
                k := r3d_probegrid_index(g, q.x, q.y, q.z)
                if !ok[k] { continue }
                for ch in 0 ..< 3 { sum[ch] += sh[k][ch] }
                cnt += 1
            } } }
            if cnt == 0 { continue }
            for ch in 0 ..< 3 { sh[id][ch] = sum[ch] / f32(cnt) }
            next[id] = true
            changed = true
        }
        copy(ok, next)
        if !changed { break }
    }
    data := make([]f32, n * 3 * 4, allocator)
    for id in 0 ..< n {
        c := r3d_probegrid_cell(g, id)
        for ch in 0 ..< 3 {
            z := ch * g.res.z + c.z
            o := ((z * g.res.y + c.y) * g.res.x + c.x) * 4
            for k in 0 ..< 4 { data[o + k] = ok[id] ? sh[id][ch][k] : 0 }
        }
    }
    return data
}

// Bind a probe grid to the env lighting (or nil to turn it off). Re-uploads
// only when the grid's version or size changed; strength 1 replaces the sky
// ambient and the bounce volume inside the grid, edge_fade (m; 0: one
// spacing) fades it out toward the grid's faces. Returns false when the GL
// context lacks the texture units (the grid stays off).
gl3d_env_set_probe_grid :: proc(env: ^GL3D_Env, g: ^R3D_Probe_Grid, strength: f32 = 1, edge_fade: f32 = 0) -> bool {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // the packed texels, every update
    u := &env.uniforms
    if g == nil || r3d_probegrid_count(g) == 0 || !gl3d_env_units_ok() {
        if env.pg_tex != 0 { gl.DeleteTextures(1, &env.pg_tex); env.pg_tex = 0 }
        if env.pg_tex3 != 0 { gl.DeleteTextures(1, &env.pg_tex3); env.pg_tex3 = 0 }
        env.pg_w, env.pg_h, env.pg_version, env.pg_filtered = 0, 0, 0, false
        u.pg_res = {}
        return g == nil
    }
    if g.no_visibility {
        // the filtered mode: one 3D texture of SH slabs (the 2D one is freed)
        if env.pg_tex != 0 { gl.DeleteTextures(1, &env.pg_tex); env.pg_tex = 0 }
        w, h, d := i32(g.res.x), i32(g.res.y), i32(g.res.z * 3)
        if env.pg_tex3 == 0 || !env.pg_filtered || env.pg_w != w || env.pg_h != h * d || env.pg_version != g.version {
            data := r3d_probegrid_pack_filtered(g, context.temp_allocator)
            fresh := env.pg_tex3 == 0 || env.pg_w != w || env.pg_h != h * d
            if env.pg_tex3 == 0 { gl.GenTextures(1, &env.pg_tex3) }
            gl.BindTexture(gl.TEXTURE_3D, env.pg_tex3)
            if fresh {
                gl.TexImage3D(gl.TEXTURE_3D, 0, gl.RGBA16F, w, h, d, 0, gl.RGBA, gl.FLOAT, raw_data(data))
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_WRAP_R, gl.CLAMP_TO_EDGE)
                gl.TexParameteri(gl.TEXTURE_3D, gl.TEXTURE_MAX_LEVEL, 0)
            } else {
                gl.TexSubImage3D(gl.TEXTURE_3D, 0, 0, 0, 0, w, h, d, gl.RGBA, gl.FLOAT, raw_data(data))
            }
            gl.BindTexture(gl.TEXTURE_3D, 0)
            env.pg_w, env.pg_h, env.pg_version, env.pg_filtered = w, h * d, g.version, true
        }
    } else {
        if env.pg_tex3 != 0 { gl.DeleteTextures(1, &env.pg_tex3); env.pg_tex3 = 0 }
        if env.pg_filtered { env.pg_w, env.pg_h, env.pg_filtered = 0, 0, false }
    }
    w, h := i32(g.res.x * GL3D_PROBEGRID_TEXELS), i32(g.res.y * g.res.z)
    if !g.no_visibility && (env.pg_tex == 0 || env.pg_w != w || env.pg_h != h || env.pg_version != g.version) {
        data, _, _ := r3d_probegrid_pack(g, context.temp_allocator)
        fresh := env.pg_tex == 0
        if fresh { gl.GenTextures(1, &env.pg_tex) }
        gl.BindTexture(gl.TEXTURE_2D, env.pg_tex)
        if fresh || env.pg_w != w || env.pg_h != h {
            gl.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, w, h, 0, gl.RGBA, gl.FLOAT, raw_data(data))
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
            gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, 0)
        } else {
            gl.TexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, w, h, gl.RGBA, gl.FLOAT, raw_data(data))
        }
        gl.BindTexture(gl.TEXTURE_2D, 0)
        env.pg_w, env.pg_h, env.pg_version = w, h, g.version
    }
    u.pg_origin = {g.origin.x, g.origin.y, g.origin.z, g.spacing}
    u.pg_res = {f32(g.res.x), f32(g.res.y), f32(g.res.z), 1}
    u.pg_p = {r3d_probegrid_bias(g), strength, edge_fade > 0 ? edge_fade : g.spacing, g.no_visibility ? 0 : 1}
    return true
}
