package fbxcheck

// fbxcheck — proves a converted FBX clip (tools/blender/fbx_to_gltf.py) drives
// the King like the clip it came from. Used by `make fbx-check`:
//
//   fbxcheck KING.glb REF.glb CONVERTED.glb [--in-place]
//
// REF is the same Mixamo-named clip written straight to glTF by Blender
// (tools/blender/mixamo_like_fbx.py --ref), CONVERTED went through FBX and
// back. Both are retargeted onto the King through the Mixamo -> Quaternius
// table (r3d_retarget_clip, as templar_valley --mixamo does), sampled at 16
// times and compared:
//
//   FBXCHECK clip=Walking mixamo_bones=57 tracks=51 worst_rot=0.0012 deg root_travel=0.000 m OK
//
// worst_rot is the largest rotation difference over the table's bones; with
// --in-place the converted file's hips must not travel horizontally (in the converted file the
// source clip was given forward travel, which the converter removed). Exit 1
// on a mismatch.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import ve "../../src/core"

main :: proc() {
    args := os.args
    if len(args) < 4 {
        fmt.eprintln("usage: fbxcheck KING.glb REF.glb CONVERTED.glb [--in-place]")
        os.exit(2)
    }
    in_place := len(args) > 4 && args[4] == "--in-place"
    king, kok := ve.r3d_model_load(args[1])
    refm, rok := ve.r3d_model_load(args[2])
    src, sok := ve.r3d_model_load(args[3])
    if !kok || !rok || !sok {
        fmt.eprintln("fbxcheck: cannot load", !kok ? args[1] : (!rok ? args[2] : args[3]))
        os.exit(1)
    }
    defer ve.r3d_model_destroy(&king)
    defer ve.r3d_model_destroy(&refm)
    defer ve.r3d_model_destroy(&src)
    if len(refm.clips) == 0 || len(src.clips) == 0 {
        fmt.eprintln("fbxcheck: no clip in", len(refm.clips) == 0 ? args[2] : args[3])
        os.exit(1)
    }
    ref := ve.r3d_model_bind_pose(&king)
    defer delete(ref)
    want := ve.r3d_retarget_clip(&refm.skeleton, &refm.clips[0], &king.skeleton, ve.R3D_RETARGET_MIXAMO_QUATERNIUS[:], aim = ve.R3D_RETARGET_MIXAMO_AIM[:], dst_ref = ref)
    defer ve.r3d_anim_clip_destroy(&want)
    mixamo := 0
    for n in src.skeleton.names { if strings.has_prefix(n, "mixamorig") { mixamo += 1 } }
    clip := ve.r3d_retarget_clip(&src.skeleton, &src.clips[0], &king.skeleton, ve.R3D_RETARGET_MIXAMO_QUATERNIUS[:], aim = ve.R3D_RETARGET_MIXAMO_AIM[:], dst_ref = ref)
    defer ve.r3d_anim_clip_destroy(&clip)

    n := len(king.skeleton.names)
    a := make([]ve.R3D_Trs, n)
    b := make([]ve.R3D_Trs, n)
    defer delete(a)
    defer delete(b)
    // root travel: the converted file's own hips, world space, horizontal
    hips := ve.r3d_skeleton_find(&src.skeleton, "mixamorig:Hips")
    sl := make([]ve.R3D_Trs, len(src.skeleton.names))
    sg := make([]linalg.Matrix4f32, len(src.skeleton.names))
    defer delete(sl)
    defer delete(sg)
    worst: f32 = 0
    lo, hi := [2]f32{max(f32), max(f32)}, [2]f32{-max(f32), -max(f32)}
    dur := min(want.duration, clip.duration)
    if os.get_env("FBXCHECK_DEBUG", context.temp_allocator) != "" { fmt.println("durations", want.duration, clip.duration, src.clips[0].duration) }
    for k in 0 ..< 16 {
        t := f32(k) / 16 * dur
        ve.r3d_anim_clip_sample(&king.skeleton, &want, t, true, a)
        ve.r3d_anim_clip_sample(&king.skeleton, &clip, t, true, b)
        for p in ve.R3D_RETARGET_MIXAMO_QUATERNIUS {
            i := ve.r3d_skeleton_find(&king.skeleton, p.dst)
            if i < 0 { continue }
            d := min(abs(ve.r3d_quat_dot(a[i].r, b[i].r)), 1)
            e := 2 * math.acos(d) * 180 / math.PI
            if os.get_env("FBXCHECK_DEBUG", context.temp_allocator) != "" && e > 1 { fmt.println("  t", t, p.dst, e) }
            worst = max(worst, e)
        }
        if hips >= 0 {
            ve.r3d_anim_clip_sample(&src.skeleton, &src.clips[0], t, true, sl)
            ve.r3d_pose_global(&src.skeleton, sl, sg)
            h := sg[hips][3].xyz
            lo = {min(lo.x, h.x), min(lo.y, h.z)}
            hi = {max(hi.x, h.x), max(hi.y, h.z)}
        }
    }
    travel := math.sqrt((hi.x - lo.x) * (hi.x - lo.x) + (hi.y - lo.y) * (hi.y - lo.y))
    ok := mixamo > 0 && worst < 1.0 && (!in_place || travel < 0.01)
    name := src.clips[0].name
    fmt.printfln("FBXCHECK clip=%s mixamo_bones=%d tracks=%d worst_rot=%.4f deg root_travel=%.3f m%s %s",
        name, mixamo, len(clip.tracks), worst, travel, in_place ? " (in place)" : "", ok ? "OK" : "FAIL")
    if !ok { os.exit(1) }
}
