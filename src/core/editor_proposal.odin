package voidengine

// Editor proposal layer: a quarantined, previewable batch of commands.
// ed_proposal_stage runs the commands against a shadow copy of the document
// (the real document, its history and its revision are untouched), records a
// before/after preview of every touched node and runs the spatial oracle
// (editor_oracle.odin) on the result. ed_proposal_apply then commits the batch
// as one undo step under the issuer that staged it; ed_proposal_discard drops
// it. Protocol ops: proposal_stage / proposal_apply / proposal_discard
// (docs/EDITOR-PROTOCOL.md).
//
// A proposal is tied to the document revision it was staged against: any edit,
// undo, redo, load or new in between makes it stale and apply refuses it.
//
// Memory: everything a proposal holds lives in its own arena, released by
// ed_proposal_discard.

import "core:mem"
import "core:mem/virtual"
import "core:strings"

Ed_Proposal_Preview :: struct {
    id:     Ed_Id,
    name:   string,
    kind:   Ed_Cmd_Kind,
    before: Ed_Transform,
    parent: Ed_Id, // parent after the change (before it, for a deleted node); 0 = root
    box_min, box_max: [3]f32, // node-local box the oracle used (after the change; before it, if deleted)
    after:  Ed_Transform,
}

Ed_Proposal :: struct {
    active:   bool,
    label:    string,
    issuer:   string,
    cmds:     [dynamic]Ed_Cmd,
    previews: [dynamic]Ed_Proposal_Preview,
    oracle:   Ed_Oracle_Report,
    revision: i64, // document revision the proposal was staged against
    arena:    virtual.Arena,
    has_arena: bool,
}

// Issuer names stored in history must be static strings.
@(private="file")
ed_proposal_static_issuer :: proc(s: string) -> string {
    switch s {
    case "script": return "script"
    case "plugin": return "plugin"
    case "partner": return "partner"
    }
    return "ui"
}

@(private="file")
ed_proposal_clone_cmd :: proc(c: Ed_Cmd, a: mem.Allocator) -> Ed_Cmd {
    out := Ed_Cmd{
        kind = c.kind, target = c.target, parent = c.parent, transform = c.transform, merge_key = c.merge_key,
        name = strings.clone(c.name, a), key = strings.clone(c.key, a), value = c.value,
    }
    if s, ok := c.value.(string); ok { out.value = strings.clone(s, a) }
    return out
}

// Stages `cmds` as the active proposal (replacing any previous one). On a
// refused command nothing changes and the refusal reason is returned.
ed_proposal_stage :: proc(p: ^Ed_Proto, cmds: []Ed_Cmd, label, issuer: string, query: Ed_Oracle_Query) -> (ok: bool, err: string) {
    if len(cmds) == 0 { return false, "a proposal needs at least one command" }

    // shadow copy of the document, no listener: p.ed is never touched
    shadow: Ed_Editor
    if !ed_init(&shadow) { return false, "cannot allocate the shadow document" }
    defer ed_destroy(&shadow)
    sa := shadow.alloc
    for &n in p.ed.nodes {
        props := make(map[string]Ed_Value, sa)
        for k, v in n.props {
            val := v
            if s, is_s := v.(string); is_s { val = strings.clone(s, sa) }
            props[strings.clone(k, sa)] = val
        }
        append(&shadow.nodes, Ed_Node{id = n.id, name = strings.clone(n.name, sa), parent = n.parent, transform = n.transform, props = props, alive = n.alive})
    }
    for &s in p.ed.assets {
        append(&shadow.assets, Ed_Asset{id = s.id, path = strings.clone(s.path, sa), kind = strings.clone(s.kind, sa), alive = s.alive})
    }

    Touch :: struct { id: Ed_Id, kind: Ed_Cmd_Kind }
    touches := make([dynamic]Touch, context.temp_allocator)
    note :: proc(list: ^[dynamic]Touch, id: Ed_Id, kind: Ed_Cmd_Kind) {
        for &t in list {
            if t.id == id {
                if kind == .Create_Node || kind == .Delete_Node { t.kind = kind }
                return
            }
        }
        append(list, Touch{id, kind})
    }
    for c in cmds {
        target, applied := ed_apply(&shadow, c)
        if !applied { return false, shadow.error }
        #partial switch c.kind {
        case .Create_Node, .Delete_Node, .Reparent, .Rename, .Set_Transform, .Set_Prop:
            note(&touches, target, c.kind)
        }
    }

    // previews (+ the live nodes the oracle should check)
    touched := make([dynamic]Ed_Id, context.temp_allocator)
    previews := make([dynamic]Ed_Proposal_Preview, context.temp_allocator)
    for t in touches {
        before_node := ed_node(&p.ed, t.id)
        after_node := ed_node(&shadow, t.id)
        if before_node == nil && after_node == nil { continue } // created then deleted
        pv := Ed_Proposal_Preview{id = t.id, kind = t.kind, before = ED_TRANSFORM_IDENTITY, after = ED_TRANSFORM_IDENTITY}
        if before_node != nil {
            pv.before = before_node.transform; pv.name = before_node.name; pv.parent = before_node.parent
            pv.box_min, pv.box_max = ed_node_local_box(&p.ed, t.id)
        }
        if after_node != nil {
            pv.after = after_node.transform
            pv.name = after_node.name
            pv.parent = after_node.parent
            pv.box_min, pv.box_max = ed_node_local_box(&shadow, t.id)
            append(&touched, t.id)
        } else {
            pv.after = pv.before // deleted: shown where it was
        }
        if before_node == nil { pv.kind = .Create_Node }
        append(&previews, pv)
    }
    report := ed_oracle_check(&shadow, touched[:], query, context.temp_allocator, &p.ed)

    // commit into the proposal's own arena
    ed_proposal_discard(p)
    prop := &p.proposal
    if virtual.arena_init_growing(&prop.arena) != nil { return false, "cannot allocate the proposal" }
    prop.has_arena = true
    a := virtual.arena_allocator(&prop.arena)
    prop.label = strings.clone(label, a)
    prop.issuer = ed_proposal_static_issuer(issuer)
    prop.cmds = make([dynamic]Ed_Cmd, 0, len(cmds), a)
    for c in cmds { append(&prop.cmds, ed_proposal_clone_cmd(c, a)) }
    prop.previews = make([dynamic]Ed_Proposal_Preview, 0, len(previews), a)
    for pv in previews {
        q := pv
        q.name = strings.clone(pv.name, a)
        append(&prop.previews, q)
    }
    prop.oracle = Ed_Oracle_Report{ok = report.ok, min_clearance_m = report.min_clearance_m, summary = strings.clone(report.summary, a)}
    prop.oracle.overlaps = make([dynamic]Ed_Oracle_Overlap, 0, len(report.overlaps), a)
    for o in report.overlaps { append(&prop.oracle.overlaps, o) }
    prop.revision = p.revision
    prop.active = true
    return true, ""
}

ED_PROPOSAL_ORACLE_FAILED :: "the oracle check failed; apply it with force to override"

// Applies the active proposal as one undo step recorded under the proposal's
// issuer, then discards it. Emits the normal apply events. A proposal whose
// oracle check failed is refused (ED_PROPOSAL_ORACLE_FAILED) unless `force`.
ed_proposal_apply :: proc(p: ^Ed_Proto, force := false) -> (ok: bool, err: string) {
    if !p.proposal.active { return false, "no active proposal" }
    if p.ed.group_depth > 0 { return false, "end the open group first" }
    if p.proposal.revision != p.revision { return false, "the document changed since the proposal was staged; stage it again" }
    if !force && !p.proposal.oracle.ok { return false, ED_PROPOSAL_ORACLE_FAILED }

    prev_issuer := p.issuer
    p.issuer = p.proposal.issuer
    defer p.issuer = prev_issuer

    cursor_before := p.ed.cursor
    ed_begin_group(&p.ed, len(p.proposal.label) > 0 ? p.proposal.label : "Proposal", p.issuer)
    for c in p.proposal.cmds {
        if _, applied := ed_apply(&p.ed, c); !applied {
            // cannot happen on an unchanged document; roll the partial step back
            reason := p.ed.error
            ed_end_group(&p.ed)
            if p.ed.cursor > cursor_before {
                ed_proto_note_issuer(p, true, p.ed.group_issuer)
                ed_undo(&p.ed)
                resize(&p.issuers, len(p.ed.history))
            }
            return false, reason
        }
    }
    ed_end_group(&p.ed)
    if p.ed.cursor > cursor_before { ed_proto_note_issuer(p, true, p.ed.group_issuer) }
    ed_proposal_discard(p)
    return true, ""
}

ed_proposal_discard :: proc(p: ^Ed_Proto) {
    if p.proposal.has_arena { virtual.arena_destroy(&p.proposal.arena) }
    p.proposal = {}
}
