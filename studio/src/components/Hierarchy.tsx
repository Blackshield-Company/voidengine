// Scene tree: select, create, delete, rename (F2 / double click) and reparent
// by dragging a row onto another row (or onto the root strip).
import { useEffect, useMemo, useState } from "react";
import type { DocNode, NodeId } from "../protocol";
import type { Editor } from "../useEditor";

const BIG_GROUP = 24; // children above which a row starts collapsed

interface Props {
  editor: Editor;
  renaming: NodeId | null;
  setRenaming: (id: NodeId | null) => void;
  onDelete: () => void;
}

export function Hierarchy({ editor, renaming, setRenaming, onDelete }: Props) {
  const snap = editor.snap;
  // toggled rows: open/closed flipped from the default (large groups, such as a
  // live game's per-cell prop aggregates, start closed)
  const [collapsed, setCollapsed] = useState<Set<NodeId>>(new Set());
  const [dropTarget, setDropTarget] = useState<NodeId | null>(null);

  const children = useMemo(() => {
    const m = new Map<NodeId, DocNode[]>();
    for (const n of snap?.nodes ?? []) {
      const list = m.get(n.parent) ?? [];
      list.push(n);
      m.set(n.parent, list);
    }
    return m;
  }, [snap]);

  // reveal the selection: open its collapsed ancestors and scroll to its row
  const firstSel = snap?.selection[0] ?? 0;
  useEffect(() => {
    if (!snap || !firstSel) return;
    const byId = new Map(snap.nodes.map((n) => [n.id, n]));
    const opens: NodeId[] = [];
    for (let p = byId.get(firstSel)?.parent ?? 0; p; p = byId.get(p)?.parent ?? 0) opens.push(p);
    setCollapsed((c) => {
      const s = new Set(c);
      for (const id of opens) {
        const big = (children.get(id)?.length ?? 0) > BIG_GROUP;
        if (big) s.add(id);
        else s.delete(id);
      }
      return s;
    });
    setTimeout(() => document.querySelector(`[data-node="${firstSel}"]`)?.scrollIntoView({ block: "center" }), 50);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [firstSel]);

  if (!snap) return <div className="panel-empty">{editor.connected ? "Loading…" : "Document server not running."}</div>;
  const selected = new Set(snap.selection);
  const primary = snap.selection[0] ?? 0;

  const create = (parent: NodeId) =>
    void editor.apply({ op: "create_node", parent, name: parent ? "Child" : "Node" }, "Create node").then((r) => {
      if (r) void editor.select([r.target]).then(() => setRenaming(r.target));
    });

  const reparent = (id: NodeId, parent: NodeId) => {
    setDropTarget(null);
    if (id === parent) return;
    const node = snap.nodes.find((n) => n.id === id);
    if (node && node.parent !== parent) void editor.apply({ op: "reparent", target: id, parent }, "Reparent");
  };

  const row = (n: DocNode, depth: number) => {
    const kids = children.get(n.id) ?? [];
    const open = kids.length > BIG_GROUP ? collapsed.has(n.id) : !collapsed.has(n.id);
    const inst = n.props.find((p) => p.key === "instances");
    return (
      <li key={n.id}>
        <div
          className={`tree-row ${selected.has(n.id) ? "selected" : ""} ${dropTarget === n.id ? "drop" : ""}`}
          data-node={n.id}
          style={{ paddingLeft: 6 + depth * 14 }}
          draggable={renaming !== n.id}
          onDragStart={(e) => e.dataTransfer.setData("text/x-node", String(n.id))}
          onDragOver={(e) => {
            e.preventDefault();
            setDropTarget(n.id);
          }}
          onDragLeave={() => setDropTarget(null)}
          onDrop={(e) => {
            e.preventDefault();
            e.stopPropagation();
            reparent(Number(e.dataTransfer.getData("text/x-node")), n.id);
          }}
          onClick={(e) => {
            if (e.shiftKey || e.ctrlKey) {
              const next = selected.has(n.id) ? snap.selection.filter((s) => s !== n.id) : [...snap.selection, n.id];
              void editor.select(next);
            } else void editor.select([n.id]);
          }}
          onDoubleClick={() => setRenaming(n.id)}
        >
          <span
            className="twisty"
            onClick={(e) => {
              e.stopPropagation();
              setCollapsed((c) => {
                const s = new Set(c);
                if (s.has(n.id)) s.delete(n.id);
                else s.add(n.id);
                return s;
              });
            }}
          >
            {kids.length ? (open ? "▾" : "▸") : "·"}
          </span>
          {renaming === n.id ? (
            <input
              autoFocus
              defaultValue={n.name}
              onClick={(e) => e.stopPropagation()}
              onFocus={(e) => e.target.select()}
              onBlur={(e) => {
                const v = e.target.value.trim();
                setRenaming(null);
                if (v && v !== n.name) void editor.apply({ op: "rename", target: n.id, name: v });
              }}
              onKeyDown={(e) => {
                if (e.key === "Enter") (e.target as HTMLInputElement).blur();
                if (e.key === "Escape") {
                  (e.target as HTMLInputElement).value = n.name;
                  (e.target as HTMLInputElement).blur();
                }
              }}
            />
          ) : (
            <span className="tree-name">{n.name || "(unnamed)"}</span>
          )}
          {inst && inst.type === "int" ? (
            <span className="badge" title="instances">
              ×{inst.value}
            </span>
          ) : (
            n.props.length > 0 && <span className="badge">{n.props.length}</span>
          )}
        </div>
        {open && kids.length > 0 && <ul>{kids.map((k) => row(k, depth + 1))}</ul>}
      </li>
    );
  };

  return (
    <div className="hierarchy">
      <div className="panel-tools">
        <button onClick={() => create(0)} title="New root node">
          + Node
        </button>
        <button onClick={() => create(primary)} disabled={!primary} title="New child of the selection">
          + Child
        </button>
        <button onClick={() => primary && setRenaming(primary)} disabled={!primary} title="Rename (F2)">
          Rename
        </button>
        <button onClick={onDelete} disabled={!primary} title="Delete (Del)">
          Delete
        </button>
        <button onClick={() => primary && reparent(primary, 0)} disabled={!primary} title="Move to the root">
          Unparent
        </button>
      </div>
      <ul className="tree">{(children.get(0) ?? []).map((n) => row(n, 0))}</ul>
      <div
        className={`root-drop ${dropTarget === 0 ? "drop" : ""}`}
        onDragOver={(e) => {
          e.preventDefault();
          setDropTarget(0);
        }}
        onDragLeave={() => setDropTarget(null)}
        onDrop={(e) => {
          e.preventDefault();
          reparent(Number(e.dataTransfer.getData("text/x-node")), 0);
        }}
        onClick={() => void editor.select([])}
      >
        {snap.nodes.length === 0 ? "Empty scene. + Node to start." : "Drop here to move to the root"}
      </div>
    </div>
  );
}
