// Inspector: name, transform and typed properties of the selected node.
// Scrubs send one merge_key per gesture and commit_merge on release; typed
// entries are single edits. Every change is a command.
import { useEffect, useMemo, useRef, useState } from "react";
import { newMergeKey } from "../api";
import { defaultProp, propWire, type DocNode, type Prop, type PropType, type Transform, type Vec3, type WireCmd } from "../protocol";
import type { Editor } from "../useEditor";
import { Coalescer } from "../util";
import { NumberField } from "./NumberField";

interface Props {
  editor: Editor;
  node: DocNode | null;
}

const AXES = ["X", "Y", "Z"];
const ROWS: { key: keyof Transform; label: string; step: number }[] = [
  { key: "pos", label: "Position", step: 0.05 },
  { key: "rot_deg", label: "Rotation", step: 0.5 },
  { key: "scale", label: "Scale", step: 0.01 },
];

/** One continuous gesture: a merge key plus a coalescing sender. */
function useGesture(editor: Editor) {
  const g = useRef<{ key: number; sender: Coalescer<WireCmd> } | null>(null);
  return {
    begin() {
      const key = newMergeKey();
      g.current = { key, sender: new Coalescer((c: WireCmd) => editor.apply({ ...c, merge_key: key })) };
    },
    push(cmd: WireCmd) {
      if (!g.current) this.begin();
      g.current!.sender.push(cmd);
    },
    async end() {
      const cur = g.current;
      g.current = null;
      if (!cur) return;
      await cur.sender.flush();
      await editor.commitMerge();
    },
  };
}

export function Inspector({ editor, node }: Props) {
  const gesture = useGesture(editor);
  const base = useRef<Transform | null>(null);
  const [name, setName] = useState(node?.name ?? "");
  const [newKey, setNewKey] = useState("");
  const [newType, setNewType] = useState<PropType>("float");

  useEffect(() => setName(node?.name ?? ""), [node?.id, node?.name]);

  const propKeys = useMemo(() => new Set(node?.props.map((p) => p.key)), [node]);

  if (!node) return <div className="panel-empty">Select a node to inspect it.</div>;

  const withAxis = (t: Transform, row: keyof Transform, axis: number, v: number): Transform => {
    const vec = [...t[row]] as Vec3;
    vec[axis] = v;
    return { ...t, [row]: vec };
  };
  const tfCmd = (t: Transform): WireCmd => ({ op: "set_transform", target: node.id, pos: t.pos, rot_deg: t.rot_deg, scale: t.scale });
  const setProp = (p: Prop) => editor.apply({ op: "set_prop", target: node.id, key: p.key, ...propWire(p) }, `Set ${p.key}`);

  const rename = () => {
    const n = name.trim();
    if (n && n !== node.name) void editor.apply({ op: "rename", target: node.id, name: n });
    else setName(node.name);
  };

  return (
    <div className="inspector">
      <div className="field-row">
        <span className="field-label">Name</span>
        <input
          value={name}
          onChange={(e) => setName(e.target.value)}
          onBlur={rename}
          onKeyDown={(e) => e.key === "Enter" && (e.target as HTMLInputElement).blur()}
        />
      </div>
      <div className="field-row muted">id {node.id} · parent {node.parent || "root"}</div>

      <h3>Transform</h3>
      {ROWS.map((row) => (
        <div className="vec-row" key={row.key}>
          <span className="field-label">{row.label}</span>
          {AXES.map((ax, i) => (
            <NumberField
              key={ax}
              label={ax}
              value={node.transform[row.key][i]}
              step={row.step}
              onScrubStart={() => {
                base.current = node.transform;
                gesture.begin();
              }}
              onScrub={(v) => gesture.push(tfCmd(withAxis(base.current ?? node.transform, row.key, i, v)))}
              onScrubEnd={() => void gesture.end()}
              onSet={(v) => void editor.apply(tfCmd(withAxis(node.transform, row.key, i, v)), `${row.label} ${ax}`)}
            />
          ))}
        </div>
      ))}

      <h3>Properties</h3>
      {node.props.length === 0 && <div className="muted">No properties.</div>}
      {node.props.map((p) => (
        <div className="prop-row" key={p.key}>
          <span className="field-label" title={p.type}>
            {p.key}
          </span>
          <PropEditor
            prop={p}
            onSet={(np) => void setProp(np)}
            onScrubStart={() => gesture.begin()}
            onScrub={(np) => gesture.push({ op: "set_prop", target: node.id, key: np.key, ...propWire(np) })}
            onScrubEnd={() => void gesture.end()}
          />
          <button
            className="icon"
            title="Remove property"
            onClick={() => void editor.apply({ op: "set_prop", target: node.id, key: p.key, vtype: "" }, `Remove ${p.key}`)}
          >
            ✕
          </button>
        </div>
      ))}
      <form
        className="prop-add"
        onSubmit={(e) => {
          e.preventDefault();
          const k = newKey.trim();
          if (!k || propKeys.has(k)) return;
          void setProp(defaultProp(k, newType)).then(() => setNewKey(""));
        }}
      >
        <input placeholder="new property" value={newKey} onChange={(e) => setNewKey(e.target.value)} />
        <select value={newType} onChange={(e) => setNewType(e.target.value as PropType)}>
          {(["bool", "int", "float", "string", "vec3"] as PropType[]).map((t) => (
            <option key={t}>{t}</option>
          ))}
        </select>
        <button type="submit" disabled={!newKey.trim() || propKeys.has(newKey.trim())}>
          Add
        </button>
      </form>
    </div>
  );
}

interface PropEditorProps {
  prop: Prop;
  onSet: (p: Prop) => void;
  onScrubStart: () => void;
  onScrub: (p: Prop) => void;
  onScrubEnd: () => void;
}

function PropEditor({ prop, onSet, onScrubStart, onScrub, onScrubEnd }: PropEditorProps) {
  const [text, setText] = useState(prop.type === "string" ? prop.value : "");
  useEffect(() => {
    if (prop.type === "string") setText(prop.value);
  }, [prop]);
  switch (prop.type) {
    case "bool":
      return <input type="checkbox" checked={prop.value} onChange={(e) => onSet({ ...prop, value: e.target.checked })} />;
    case "int":
    case "float": {
      const integer = prop.type === "int";
      return (
        <NumberField
          label="↔"
          value={prop.value}
          integer={integer}
          step={integer ? 0.2 : 0.05}
          onScrubStart={onScrubStart}
          onScrub={(v) => onScrub({ ...prop, value: v })}
          onScrubEnd={onScrubEnd}
          onSet={(v) => onSet({ ...prop, value: v })}
        />
      );
    }
    case "string":
      return (
        <input
          value={text}
          onChange={(e) => setText(e.target.value)}
          onBlur={() => text !== prop.value && onSet({ ...prop, value: text })}
          onKeyDown={(e) => e.key === "Enter" && (e.target as HTMLInputElement).blur()}
        />
      );
    case "vec3":
      return (
        <span className="vec-inline">
          {AXES.map((ax, i) => {
            const at = (v: number): Prop => {
              const value = [...prop.value] as Vec3;
              value[i] = v;
              return { ...prop, value };
            };
            return (
              <NumberField
                key={ax}
                label={ax}
                value={prop.value[i]}
                onScrubStart={onScrubStart}
                onScrub={(v) => onScrub(at(v))}
                onScrubEnd={onScrubEnd}
                onSet={(v) => onSet(at(v))}
              />
            );
          })}
        </span>
      );
  }
}
