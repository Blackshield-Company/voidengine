package dusk_chapel

// From the engine's examples/templar_valley/knight_gear.odin (same authors, same licence).

// Templar kit on the Quaternius King (c. 1165): white surcoat with the red
// cross on chest and back, mail coif and a conical nasal helm. Everything is
// generated here and bound rigidly to the existing skeleton's joints
// (r3d_model_attach_rigid), so the leg IK, stride matching and the seat pose
// are untouched. The crown and hair are hidden under the helm.

import "core:math"
import "core:math/linalg"
import "core:strings"
import ve "voidengine:core"

// Surface of revolution around +Y through `center`: profile points are
// (radius, height). Arc from a0 to a1 (radians, 0 = +Z front, +X at +90 deg)
// with `seg` segments; smooth normals from the profile slope.
@(private="file")
lathe :: proc(m: ^ve.R3D_Mesh_Data, center: [3]f32, profile: [][2]f32, a0, a1: f32, seg: int, rz: f32 = 1) {
    base := u32(len(m.vertices))
    rows := len(profile)
    for i in 0 ..= seg {
        a := a0 + (a1 - a0) * f32(i) / f32(seg)
        dir := [3]f32{math.sin(a), 0, math.cos(a) * rz}
        for k in 0 ..< rows {
            pr := profile[k]
            // profile tangent -> outward normal
            prev := profile[max(k - 1, 0)]; next := profile[min(k + 1, rows - 1)]
            dr, dy := next.x - prev.x, next.y - prev.y
            n := linalg.normalize([3]f32{dir.x * dy, -dr, dir.z * dy})
            append(&m.vertices, ve.R3D_Vertex{pos = center + dir * pr.x + {0, pr.y, 0}, normal = n, uv = {f32(i) / f32(seg), f32(k) / f32(rows - 1)}})
        }
    }
    for i in 0 ..< seg {
        for k in 0 ..< rows - 1 {
            a := base + u32(i * rows + k); b := a + u32(rows)
            append(&m.indices, a, b, a + 1, a + 1, b, b + 1)
        }
    }
}

// Axis-aligned box (flat normals) from min to max.
@(private="file")
box :: proc(m: ^ve.R3D_Mesh_Data, lo, hi: [3]f32) {
    c := ve.r3d_mesh_cube()
    defer ve.r3d_mesh_data_destroy(&c)
    base := u32(len(m.vertices))
    for v in c.vertices {
        append(&m.vertices, ve.R3D_Vertex{pos = (lo + hi) * 0.5 + v.pos * (hi - lo), normal = v.normal, uv = v.uv})
    }
    for i in c.indices { append(&m.indices, base + i) }
}

@(private="file")
add_material :: proc(model: ^ve.R3D_Model, mt: ve.R3D_Material) -> int {
    append(&model.materials, mt)
    return len(model.materials) - 1
}

// Returns the number of gear prims added (0 when the rig lacks the joints).
knight_gear_apply :: proc(model: ^ve.R3D_Model) -> int {
    head := ve.r3d_skeleton_find(&model.skeleton, "Head")
    chest := ve.r3d_skeleton_find(&model.skeleton, "Chest")
    if head < 0 || chest < 0 { return 0 }
    head_pos, ok1 := ve.r3d_model_joint_bind_pos(model, head)
    chest_pos, ok2 := ve.r3d_model_joint_bind_pos(model, chest)
    if !ok1 || !ok2 { return 0 }

    // skull extent from the hair (and crown) prims; torso front/back from
    // the tunic, all in bind space
    mat_of :: proc(model: ^ve.R3D_Model, name: string) -> int {
        for mt, i in model.materials { if mt.name == name { return i } }
        return -2
    }
    hair, plate := mat_of(model, "Hair_White"), mat_of(model, "Metal")
    // the King's body plate becomes the surcoat (its own material, so the
    // leg and foot armour keep the steel); the blue sleeves become mail
    surcoat := ve.r3d_default_material(); surcoat.name = strings.clone("Templar_Surcoat")
    surcoat.base_color = {0.62, 0.59, 0.52, 1}; surcoat.roughness = 0.85; surcoat.sheen = 0.6; surcoat.wrap = 0.35
    tunic := add_material(model, surcoat)
    for &p in model.prims {
        if p.material == plate && p.name == "King_Body" { p.material = tunic }
    }
    hlo := [3]f32{max(f32), max(f32), max(f32)}; hhi := -hlo
    for &p in model.prims {
        if p.material == hair { hlo = linalg.min(hlo, p.bounds_min); hhi = linalg.max(hhi, p.bounds_max) }
    }
    if hlo.x > hhi.x { return 0 }
    tlo := [3]f32{max(f32), max(f32), max(f32)}; thi := -tlo
    for &p in model.prims {
        if p.material == tunic { tlo = linalg.min(tlo, p.bounds_min); thi = linalg.max(thi, p.bounds_max) }
    }
    front, back: f32 = -max(f32), max(f32)
    cross_y := tlo.y + (thi.y - tlo.y) * 0.62
    cross_x := (tlo.x + thi.x) * 0.5
    for &p in model.prims {
        if p.material != tunic { continue }
        for v in p.vertices {
            if abs(v.pos.x - cross_x) < 0.15 && abs(v.pos.y - cross_y) < 0.12 {
                front = max(front, v.pos.z); back = min(back, v.pos.z)
            }
        }
    }

    // materials (linear colours): blackened steel, riveted mail, surcoat red
    steel := ve.r3d_default_material(); steel.name = strings.clone("Templar_Helm")
    steel.base_color = {0.42, 0.43, 0.45, 1}; steel.metallic = 1; steel.roughness = 0.38
    steel.anisotropy = 0.6 // brushed (polished in bands around the helm)
    mail := ve.r3d_default_material(); mail.name = strings.clone("Templar_Mail")
    mail.base_color = {0.30, 0.31, 0.32, 1}; mail.metallic = 0.85; mail.roughness = 0.62; mail.sheen = 0.3
    red := ve.r3d_default_material(); red.name = strings.clone("Templar_Cross")
    red.base_color = {0.53, 0.007, 0.014, 1}; red.roughness = 0.8; red.sheen = 0.6; red.wrap = 0.35
    m_steel := add_material(model, steel)
    m_mail := add_material(model, mail)
    m_red := add_material(model, red)
    added := 0

    hc := (hlo + hhi) * 0.5
    rx := (hhi.x - hlo.x) * 0.5 + 0.012
    rz := (hhi.z - hlo.z) * 0.5 + 0.012
    brow := hlo.y + (hhi.y - hlo.y) * 0.52
    top := hhi.y + 0.07
    // conical nasal helm (Norman / spangenhelm style), relative to the Head joint
    {
        m: ve.R3D_Mesh_Data
        h := top - brow
        prof := [][2]f32{{rx * 1.04, 0}, {rx * 1.06, 0.025}, {rx * 1.0, h * 0.35}, {rx * 0.78, h * 0.62}, {rx * 0.42, h * 0.86}, {0.01, h}}
        c := [3]f32{hc.x, brow, hc.z} - head_pos
        lathe(&m, c, prof, 0, 2 * math.PI, 28, rz / rx)
        // brow band and nasal bar
        zf := c.z + rz * 1.05
        box(&m, {c.x - 0.014, c.y - 0.075, zf - 0.004}, {c.x + 0.014, c.y + 0.02, zf + 0.012})
        if ve.r3d_model_attach_rigid(model, "templar_helm", &m, m_steel, head) >= 0 { added += 1 }
        ve.r3d_mesh_data_destroy(&m)
    }
    // mail coif: hood from the shoulders up under the helm, open at the face
    {
        m: ve.R3D_Mesh_Data
        neck := chest_pos.y + 0.13
        prof := [][2]f32{{rx * 1.55, neck - brow}, {rx * 1.15, (neck - brow) * 0.6}, {rx * 0.98, (neck - brow) * 0.25}, {rx * 1.0, 0.0}, {rx * 0.98, 0.03}}
        c := [3]f32{hc.x, brow, hc.z} - head_pos
        lathe(&m, c, prof, math.to_radians(f32(38)), math.to_radians(f32(322)), 24, rz / rx)
        if ve.r3d_model_attach_rigid(model, "templar_coif", &m, m_mail, head) >= 0 { added += 1 }
        ve.r3d_mesh_data_destroy(&m)
    }
    // red cross pattee-ish (plain cross) on the surcoat, chest and back
    if front > -max(f32) {
        m: ve.R3D_Mesh_Data
        c := [3]f32{cross_x, cross_y, 0} - chest_pos
        for z in ([]f32{front + 0.006, back - 0.006}) {
            zz := z - chest_pos.z
            box(&m, {c.x - 0.028, c.y - 0.15, zz - 0.002}, {c.x + 0.028, c.y + 0.11, zz + 0.002})
            box(&m, {c.x - 0.11, c.y + 0.0, zz - 0.002}, {c.x + 0.11, c.y + 0.055, zz + 0.002})
        }
        if ve.r3d_model_attach_rigid(model, "templar_cross", &m, m_red, chest) >= 0 { added += 1 }
        ve.r3d_mesh_data_destroy(&m)
    }

    // hauberk sleeves and chausses: grey mail
    for &mt in model.materials {
        switch mt.name {
        case "Blue", "Metal": mt.base_color = {0.30, 0.31, 0.32, 1}; mt.metallic = 0.85; mt.roughness = 0.62; mt.sheen = 0.3; mt.wrap = 0
        }
    }
    return added
}

// Hide the crown and the hair (under the helm) on the uploaded model.
knight_gear_hide :: proc(model: ^ve.R3D_Model, gm: ^ve.GL3D_Model) {
    for &p, i in model.prims {
        if p.material < 0 || p.material >= len(model.materials) || i >= len(gm.hidden) { continue }
        switch model.materials[p.material].name {
        case "Gold", "Hair_White": gm.hidden[i] = true
        }
    }
}
