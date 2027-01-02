// Components of the selected node (src/core/editor_components.odin): one box
// per component with its schema's fields (checked by the document server:
// type, range, choices), add by category, remove. Every change is a protocol
// op and one undo step; scrubs send one merge_key per gesture and
// commit_merge on release.
import { useRef, useState } from "react";
import { ed, newMergeKey } from "../api";
import { componentKey, nodeComponents, type ComponentSchema, type DocNode, type FieldSchema, type FieldValue, type Vec3 } from "../protocol";
import type { Schemas } from "../useComponents";
import type { Editor } from "../useEditor";
import { Coalescer } from "../util";
import { NumberField } from "./NumberField";

const AXES = ["X", "Y", "Z"];

/** One scrub gesture over component_set: a merge key and a coalescing sender. */
function useFieldGesture(editor: Editor) {
  const g = useRef<{ key: number; sender: Coalescer<() => Promise<unknown>> } | null>(null);
  return {
    begin() {
      const key = newMergeKey();
      g.current = { key, sender: new Coalescer((f: () => Promise<unknown>) => f().catch(() => undefined)) };
      return key;
    },
    push(send: (key: number) => Promise<unknown>) {
      if (!g.current) this.begin();
      const key = g.current!.key;
      g.current!.sender.push(() => send(key));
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

function fieldValue(node: DocNode, comp: string, f: FieldSchema): FieldValue {
  const p = node.props.find((x) => x.key === componentKey(comp, f.name));
  return p ? (p.value as FieldValue) : f.default;
}

interface Props {
  editor: Editor;
  node: DocNode;
  schemas: Schemas;
  /** Only these components (the render panel); default: every component on the node. */
  only?: string[];
  /** Hide the add / remove controls. */
  fixed?: boolean;
  log?: (text: string, stream?: "info" | "stderr") => void;
}

export function ComponentsBox({ editor, node, schemas, only, fixed, log }: Props) {
  const [adding, setAdding] = useState("");
  const gesture = useFieldGesture(editor);
  const on = nodeComponents(node).filter((c) => !only || only.includes(c));
  const report = (e: unknown) => log?.(`component: ${e instanceof Error ? e.message : String(e)}`, "stderr");

  const set = (comp: ComponentSchema, f: FieldSchema, value: FieldValue) =>
    ed({ op: "component_set", target: node.id, component: comp.id, field: f.name, value, issuer: "ui" }).catch(report);
  const scrub = (comp: ComponentSchema, f: FieldSchema, value: FieldValue) =>
    gesture.push((key) => ed({ op: "component_set", target: node.id, component: comp.id, field: f.name, value, merge_key: key, issuer: "ui" }));

  if (!schemas.components.length) return null;
  const available = schemas.components.filter((c) => !on.includes(c.id));
  return (
    <div className="components">
      {on.map((id) => {
        const comp = schemas.byId.get(id);
        if (!comp) return null;
        return (
          <div className="component-box" key={id}>
            <div className="component-head">
              <span className="component-title" title={`${comp.system}\n${comp.doc}`}>
                {comp.label}
              </span>
              <span className="muted">{comp.category}</span>
              {!fixed && (
                <button
                  className="icon"
                  title={`Remove ${comp.label}`}
                  onClick={() => void ed({ op: "component_remove", target: node.id, component: id, issuer: "ui" }).catch(report)}
                >
                  ✕
                </button>
              )}
            </div>
            {comp.fields.map((f) => (
              <div className="prop-row" key={f.name}>
                <span className="field-label" title={f.help ?? f.type}>
                  {f.name}
                </span>
                <FieldEditor
                  field={f}
                  value={fieldValue(node, id, f)}
                  onSet={(v) => void set(comp, f, v)}
                  onScrubStart={() => gesture.begin()}
                  onScrub={(v) => scrub(comp, f, v)}
                  onScrubEnd={() => void gesture.end()}
                />
              </div>
            ))}
          </div>
        );
      })}
      {!fixed && (
        <form
          className="prop-add"
          onSubmit={(e) => {
            e.preventDefault();
            if (!adding) return;
            void ed({ op: "component_add", target: node.id, component: adding, issuer: "ui" })
              .then(() => setAdding(""))
              .catch(report);
          }}
        >
          <select value={adding} onChange={(e) => setAdding(e.target.value)} aria-label="Add component">
            <option value="">Add component…</option>
            {schemas.categories.map((cat) => {
              const list = available.filter((c) => c.category === cat);
              return list.length ? (
                <optgroup label={cat} key={cat}>
                  {list.map((c) => (
                    <option key={c.id} value={c.id}>
                      {c.label}
                      {c.dims ? ` (${c.dims}D)` : ""}
                    </option>
                  ))}
                </optgroup>
              ) : null;
            })}
          </select>
          <button type="submit" disabled={!adding}>
            Add
          </button>
        </form>
      )}
    </div>
  );
}

interface FieldEditorProps {
  field: FieldSchema;
  value: FieldValue;
  onSet: (v: FieldValue) => void;
  onScrubStart: () => void;
  onScrub: (v: FieldValue) => void;
  onScrubEnd: () => void;
}

const clampTo = (f: FieldSchema, v: number) => (f.min !== undefined && f.max !== undefined ? Math.min(f.max, Math.max(f.min, v)) : v);

export function FieldEditor({ field: f, value, onSet, onScrubStart, onScrub, onScrubEnd }: FieldEditorProps) {
  const [text, setText] = useState<string | null>(null);
  switch (f.type) {
    case "bool":
      return <input type="checkbox" checked={Boolean(value)} onChange={(e) => onSet(e.target.checked)} />;
    case "choice":
      return (
        <select value={String(value)} onChange={(e) => onSet(e.target.value)}>
          {(f.choices ?? []).map((c) => (
            <option key={c}>{c}</option>
          ))}
        </select>
      );
    case "int":
    case "float": {
      const integer = f.type === "int";
      const span = f.min !== undefined && f.max !== undefined ? f.max - f.min : 100;
      const step = integer ? Math.max(0.2, Math.min(50, span / 400)) : Math.max(0.001, Math.min(5, span / 500));
      const fix = (v: number) => clampTo(f, integer ? Math.round(v) : v);
      return (
        <NumberField
          label="↔"
          value={Number(value)}
          integer={integer}
          step={step}
          onScrubStart={onScrubStart}
          onScrub={(v) => onScrub(fix(v))}
          onScrubEnd={onScrubEnd}
          onSet={(v) => onSet(fix(v))}
        />
      );
    }
    case "string":
      return (
        <input
          value={text ?? String(value)}
          onFocus={() => setText(String(value))}
          onChange={(e) => setText(e.target.value)}
          onBlur={() => {
            if (text !== null && text !== value) onSet(text);
            setText(null);
          }}
          onKeyDown={(e) => e.key === "Enter" && (e.target as HTMLInputElement).blur()}
        />
      );
    case "vec3": {
      const vec = value as Vec3;
      return (
        <span className="vec-inline">
          {AXES.map((ax, i) => {
            const at = (v: number): Vec3 => {
              const out = [...vec] as Vec3;
              out[i] = v;
              return out;
            };
            return <NumberField key={ax} label={ax} value={vec[i]} onScrubStart={onScrubStart} onScrub={(v) => onScrub(at(v))} onScrubEnd={onScrubEnd} onSet={(v) => onSet(at(v))} />;
          })}
        </span>
      );
    }
  }
}
