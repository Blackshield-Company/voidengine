package templar_valley

// Mixamo clips on the King (rendering roadmap Phase 7, docs/MIXAMO.md): a
// glTF-converted Mixamo export is loaded, each of its clips is retargeted
// onto the King's skeleton (ve.r3d_retarget_clip with the Mixamo ->
// Quaternius bone table; rigs without "mixamorig" names pair by bone name),
// and replaces the King clip it stands in for (Walking -> Walk, ...) or is
// added under its own name.

import "core:fmt"
import "core:strings"
import ve "../../src/core"

// Mixamo clip names (as exported, per docs/MIXAMO.md) -> King clip names.
MIXAMO_CLIP_FOR := [?][2]string{
    {"Idle", "Idle"}, {"Walking", "Walk"}, {"Running", "Run"}, {"Sword And Shield Slash", "Sword_Slash"},
    {"Sword And Shield Idle", "Idle_Sword"}, {"Standing Death Forward 01", "Death"}, {"Hit Reaction", "HitRecieve"},
    {"Running Backward", "Run_Back"}, {"Left Strafe", "Run_Left"}, {"Right Strafe", "Run_Right"}, {"Waving", "Wave"},
}

mixamo_import :: proc(king: ^ve.R3D_Model, path: string) -> int {
    src, ok := ve.r3d_model_load(path)
    if !ok { fmt.eprintfln("templar_valley: --mixamo %s: cannot load (glTF/GLB only; convert FBX first)", path); return 0 }
    defer ve.r3d_model_destroy(&src)
    is_mixamo := false
    for n in src.skeleton.names { if strings.has_prefix(n, "mixamorig") { is_mixamo = true; break } }
    pairs: []ve.R3D_Retarget_Pair = is_mixamo ? ve.r3d_retarget_mixamo_pairs(&king.skeleton) : nil
    ref := ve.r3d_model_bind_pose(king) // the King's file rests in a frame of Idle
    defer delete(ref)
    n := 0
    for &c in src.clips {
        clip := ve.r3d_retarget_clip(&src.skeleton, &c, &king.skeleton, pairs, aim = is_mixamo ? ve.R3D_RETARGET_MIXAMO_AIM[:] : nil, dst_ref = is_mixamo ? ref : nil)
        if len(clip.tracks) == 0 { ve.r3d_anim_clip_destroy(&clip); continue }
        // Mixamo names its single take "mixamo.com": use the file name then
        name := strings.clone(clip.name, context.temp_allocator)
        if name == "mixamo.com" || name == "" {
            base := path
            if i := strings.last_index_any(base, "/\\"); i >= 0 { base = base[i + 1:] }
            if i := strings.last_index_byte(base, '.'); i >= 0 { base = base[:i] }
            name = base
        }
        target := name
        for m in MIXAMO_CLIP_FOR { if m[0] == name { target = m[1] } }
        replaced := false
        for &kc, ki in king.clips {
            if kc.name != target { continue }
            ve.r3d_anim_clip_destroy(&kc)
            delete(clip.name)
            clip.name = strings.clone(target)
            king.clips[ki] = clip
            replaced = true
            break
        }
        if !replaced {
            if clip.name != name { delete(clip.name); clip.name = strings.clone(name) }
            append(&king.clips, clip)
        }
        fmt.printfln("templar_valley: mixamo %s: clip %q -> King %q (%d tracks%s)", path, name, target, len(clip.tracks), replaced ? ", replaced" : ", added")
        n += 1
    }
    return n
}
