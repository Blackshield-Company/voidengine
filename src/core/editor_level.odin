package voidengine

// Level editing on the command layer: what Studio's Level tab is built on
// (docs/LEVEL-TOOLS.md).
//
//   - Batches. ed_apply_batch applies several commands as ONE undo step, all or
//     nothing. A command may name a node an earlier command of the same batch
//     created: target or parent -1 is the first one, -2 the second. Proposals
//     take the same references (editor_proposal.odin).
//   - Blockout pieces. An ordinary node with the `blockout` component: a unit
//     shape centred on the node, so the node's scale is its size in metres.
//     Drawing, moving, resizing and copying are plain node edits.
//
// Sculpted terrain is in editor_terrain.odin, layouts from a typed request in
// editor_layout.odin.

import "core:fmt"
import "core:math"
import "core:strings"

ED_BLOCKOUT :: "blockout"

// A blockout piece ramps and climbs towards its own -Z: the low edge is at +Z.
ed_is_blockout :: proc(n: ^Ed_Node) -> bool {
    return n != nil && ed_node_has_component(n, ED_BLOCKOUT)
}

// Shape and steps of a piece as it is drawn; "" for any other node.
ed_blockout_look :: proc(n: ^Ed_Node) -> (shape: string, steps: int) {
    if !ed_is_blockout(n) { return }
    s, _ := n.props["blockout.shape"].(string)
    k, _ := n.props["blockout.steps"].(i64)
    return len(s) > 0 ? s : "box", int(math.clamp(k, 0, 64))
}

// The commands that make one piece: the node (reference `ref`, the how-manieth
// node of its batch it is, from 1) and its component. `size` is in metres.
ed_blockout_cmds :: proc(out: ^[dynamic]Ed_Cmd, ref: int, parent: Ed_Id, name, shape: string, pos, size: [3]f32, yaw_deg: f32 = 0, steps := 0) {
    id := Ed_Id(-ref)
    append(out, Ed_Cmd{kind = .Create_Node, parent = parent, name = name, transform = {pos = pos, rot_deg = {0, yaw_deg, 0}, scale = size}})
    append(out, Ed_Cmd{kind = .Set_Prop, target = id, key = "@blockout", value = true})
    append(out, Ed_Cmd{kind = .Set_Prop, target = id, key = "blockout.shape", value = shape})
    append(out, Ed_Cmd{kind = .Set_Prop, target = id, key = "blockout.steps", value = i64(steps > 0 ? steps : ed_blockout_steps(size.y))})
}

// Steps of a staircase `height` metres high, about 0.25 m each.
ed_blockout_steps :: proc(height: f32) -> int { return math.clamp(int(height / 0.25 + 0.5), 2, 64) }

// ---------------------------------------------------------------------------
// Batches
// ---------------------------------------------------------------------------

// A copy of the document (nodes, assets, prefab bodies) without history or listener. Free it with ed_destroy.
@(private)
ed_shadow_copy :: proc(e: ^Ed_Editor, shadow: ^Ed_Editor) -> bool {
    if !ed_init(shadow) { return false }
    sa := shadow.alloc
    for &n in e.nodes {
        props := make(map[string]Ed_Value, sa)
        for k, v in n.props {
            val := v
            if s, is_s := v.(string); is_s { val = strings.clone(s, sa) }
            props[strings.clone(k, sa)] = val
        }
        append(&shadow.nodes, Ed_Node{id = n.id, name = strings.clone(n.name, sa), parent = n.parent, transform = n.transform, props = props, alive = n.alive})
    }
    for &s in e.assets {
        append(&shadow.assets, Ed_Asset{id = s.id, path = strings.clone(s.path, sa), kind = strings.clone(s.kind, sa), alive = s.alive})
    }
    for k, v in e.prefabs { shadow.prefabs[strings.clone(k, sa)] = strings.clone(v, sa) }
    return true
}

// Runs `cmds` on the shadow document. `resolved` are the same commands with
// every batch reference replaced and every new node's id filled in: applied to
// the unchanged real document they do exactly the same. `created` are the new
// nodes in order. Both are temp-allocated.
@(private)
ed_shadow_run :: proc(shadow: ^Ed_Editor, cmds: []Ed_Cmd) -> (resolved: []Ed_Cmd, created: []Ed_Id, err: string) {
    out := make([dynamic]Ed_Cmd, 0, len(cmds), context.temp_allocator)
    made := make([dynamic]Ed_Id, context.temp_allocator)
    for cmd, i in cmds {
        c := cmd
        #partial switch c.kind {
        case .Create_Node, .Delete_Node, .Reparent, .Rename, .Set_Transform, .Set_Prop:
            for ref in ([]^Ed_Id{&c.target, &c.parent}) {
                if ref^ >= 0 { continue }
                k := int(-ref^)
                if k > len(made) || k <= 0 {
                    return nil, nil, fmt.tprintf("cmds[%d]: %d names a node of this batch, which has created %d so far", i, ref^, len(made))
                }
                ref^ = made[k - 1]
            }
        }
        id, ok := ed_apply(shadow, c)
        if !ok { return nil, nil, shadow.error }
        if c.kind == .Create_Node { c.target = id; append(&made, id) }
        append(&out, c)
    }
    return out[:], made[:], ""
}

// Applies `cmds` as one undo step named `label`, all or nothing (the document
// is untouched when a command is refused). Inside an open group they join it.
// Returns the created nodes in order (temp-allocated).
ed_apply_batch :: proc(e: ^Ed_Editor, cmds: []Ed_Cmd, label := "") -> (created: []Ed_Id, err: string) {
    if len(cmds) == 0 { return nil, "a batch needs at least one command" }
    shadow: Ed_Editor
    if !ed_shadow_copy(e, &shadow) { return nil, "cannot allocate the shadow document" }
    defer ed_destroy(&shadow)
    resolved: []Ed_Cmd
    resolved, created, err = ed_shadow_run(&shadow, cmds)
    if err != "" { return nil, err }
    ed_begin_group(e, len(label) > 0 ? label : "Edit")
    for c in resolved { ed_apply(e, c) } // the shadow has just accepted every one
    ed_end_group(e)
    return created, ""
}
