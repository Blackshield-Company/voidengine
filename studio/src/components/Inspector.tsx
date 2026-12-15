// Inspector: name, transform and typed properties of the selected node.
// Scrubs send one merge_key per gesture and commit_merge on release; typed
// entries are single edits. Every change is a command. For a prefab instance a
// Prefab box shows the prefab's props (root and nodes, merged); editing one sets
// an override on the instance ("key" or "Node/Path/key"), highlighted, with
// revert per key, apply to the prefab, revert all and unpack.
import { useEffect, useMemo, useRef, useState } from "react";
import { newMergeKey } from "../api";
import {
  COMPONENT_MARK,
  defaultProp,
  nodeComponents,
  PREFAB_KEY,
  propWire,
  type DocNode,
  type PrefabInstance,
  type Prop,
  type PropType,
  type Transform,
  type Vec3,
  type WireCmd,
} from "../protocol";
import type { Editor } from "../useEditor";
import { Coalescer } from "../util";
import type { Schemas } from "../useComponents";
import { ComponentsBox } from "./ComponentsBox";
import { NumberField } from "./NumberField";

interface Props {
  editor: Editor;
  node: DocNode | null;
  schemas: Schemas;
  log?: (text: string, stream?: "info" | "stderr") => void;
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

export function Inspector({ editor, node, schemas, log }: Props) {
  const gesture = useGesture(editor);
  const base = useRef<Transform | null>(null);
  const [name, setName] = useState(node?.name ?? "");
  const [newKey, setNewKey] = useState("");
  const [newType, setNewType] = useState<PropType>("float");

  useEffect(() => setName(node?.name ?? ""), [node?.id, node?.name]);
  const prefab = editor.snap?.instances?.find((i) => i.id === node?.id) ?? null;

  const propKeys = useMemo(() => new Set(node?.props.map((p) => p.key)), [node]);

  if (!node) return <div className="panel-empty">Select a node to inspect it.</div>;
  // component fields show in their boxes, not as loose properties
  const comps = nodeComponents(node).filter((c) => schemas.byId.has(c));
  const loose = node.props.filter((p) => !p.key.startsWith(COMPONENT_MARK) && !comps.some((c) => p.key.startsWith(`${c}.`)));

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

      {prefab && <PrefabBox editor={editor} inst={prefab} gesture={gesture} />}

      {schemas.components.length > 0 && <h3>Components</h3>}
      <ComponentsBox editor={editor} node={node} schemas={schemas} log={log} />

      <h3>Properties</h3>
      {loose.length === 0 && <div className="muted">No properties.</div>}
      {loose.map((p) => (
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

type Gesture = ReturnType<typeof useGesture>;

/** Prefab instance panel: overrides through the instance, apply / revert / unpack. */
function PrefabBox({ editor, inst, gesture }: { editor: Editor; inst: PrefabInstance; gesture: Gesture }) {
  const overridden = new Set(inst.overrides);
  const rows: { path: string; label: string; props: Prop[] }[] = [
    { path: "", label: "(root)", props: (inst.root?.props ?? []).filter((p) => p.key !== PREFAB_KEY) },
    ...inst.nodes.map((n, i) => ({ path: inst.paths[i] ?? n.name, label: inst.paths[i] ?? n.name, props: n.props.filter((p) => p.key !== PREFAB_KEY) })),
  ];
  const keyOf = (path: string, key: string) => (path ? `${path}/${key}` : key);
  const setOverride = (path: string, p: Prop, mergeKey?: boolean) => {
    const cmd: WireCmd = { op: "set_prop", target: inst.id, ...propWire(p), key: keyOf(path, p.key) };
    if (mergeKey) gesture.push(cmd);
    else void editor.apply(cmd, `Override ${keyOf(path, p.key)}`);
  };
  return (
    <div className="prefab-box">
      <div className="field-row">
        <span className="field-label">Prefab</span>
        <span title={inst.prefab}>⧉ {inst.prefab}</span>
      </div>
      {inst.problem && <div className="agent-error">{inst.problem}</div>}
      <div className="panel-tools">
        <button disabled={!inst.overrides.length} onClick={() => void editor.prefabApply(inst.id)} title="Write the overrides into the prefab (every instance follows)">
          Apply to prefab
        </button>
        <button disabled={!inst.overrides.length} onClick={() => void editor.prefabRevert(inst.id)} title="Remove every override">
          Revert all
        </button>
        <button onClick={() => void editor.prefabUnpack(inst.id)} title="Replace the instance by plain nodes">
          Unpack
        </button>
      </div>
      {rows.map((r) =>
        r.props.length === 0 ? null : (
          <div key={r.path || "(root)"}>
            <div className="muted">{r.label}</div>
            {r.props.map((p) => {
              const k = keyOf(r.path, p.key);
              const over = overridden.has(k);
              return (
                <div className="prop-row" key={k}>
                  <span className={`field-label ${over ? "override" : ""}`} title={over ? `override ${k}` : p.type}>
                    {p.key}
                  </span>
                  <PropEditor
                    prop={p}
                    onSet={(np) => setOverride(r.path, np)}
                    onScrubStart={() => gesture.begin()}
                    onScrub={(np) => setOverride(r.path, np, true)}
                    onScrubEnd={() => void gesture.end()}
                  />
                  {over && (
                    <button className="icon" title="Revert to the prefab's value" onClick={() => void editor.prefabRevert(inst.id, k)}>
                      ↺
                    </button>
                  )}
                </div>
              );
            })}
          </div>
        ),
      )}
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
