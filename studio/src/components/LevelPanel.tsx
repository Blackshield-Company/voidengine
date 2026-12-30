// Level tab, right side: the tools (level/tools.ts), their settings, copies of
// the selection, a layout from a typed request, and the project's plugin
// commands. It changes nothing by itself: every button is a command or a
// staged proposal.
import { useState } from "react";
import { worldMatrices } from "../math3d";
import { terrainCmds, worldBox, pieceLook } from "../level/pieces";
import { isTerrain } from "../level/terrain";
import { LEVEL_TOOLS, levelTool, type LevelState } from "../level/tools";
import type { Editor } from "../useEditor";

interface Props {
  editor: Editor;
  state: LevelState;
  set: (p: Partial<LevelState>) => void;
  onDuplicate: () => void;
  onDelete: () => void;
  more: { id: string; label: string; disabled?: boolean; run: () => void }[];
}

function Metres({ label, value, min, max, onSet, title }: { label: string; value: number; min: number; max: number; onSet: (v: number) => void; title?: string }) {
  const [text, setText] = useState<string | null>(null); // while typing
  const commit = () => {
    const v = Number(text);
    if (text !== null && text.trim() !== "" && Number.isFinite(v)) onSet(Math.max(min, Math.min(max, v)));
    setText(null);
  };
  return (
    <label className="field-row" title={title}>
      <span className="field-label">{label}</span>
      <input inputMode="decimal" value={text ?? String(Math.round(value * 1000) / 1000)} onChange={(e) => setText(e.target.value)} onBlur={commit} onKeyDown={(e) => e.key === "Enter" && commit()} />
      <span className="muted">m</span>
    </label>
  );
}

function Slider({ label, value, min, max, step, unit, onSet }: { label: string; value: number; min: number; max: number; step: number; unit: string; onSet: (v: number) => void }) {
  return (
    <label className="field-row">
      <span className="field-label">{label}</span>
      <input type="range" min={min} max={max} step={step} value={value} onChange={(e) => onSet(Number(e.target.value))} />
      <span className="level-value">
        {Math.round(value * 100) / 100} {unit}
      </span>
    </label>
  );
}

export function LevelPanel({ editor, state, set, onDuplicate, onDelete, more }: Props) {
  const [size, setSize] = useState(64);
  const [spacing, setSpacing] = useState(1);
  const [request, setRequest] = useState("");
  const [said, setSaid] = useState<{ text: string; bad: boolean; notes: string[] } | null>(null);
  const [asking, setAsking] = useState(false);
  const snap = editor.snap;
  const selection = snap?.selection ?? [];
  const tool = levelTool(state);
  const hasTerrain = snap?.nodes.some(isTerrain) ?? false;
  const proposal = snap?.proposal ?? null;
  const shape = tool.drag.do === "draw" ? tool.drag.shape : null;
  const slab = shape === "floor";

  const standOn = () => {
    const worlds = worldMatrices(snap?.nodes ?? []);
    const tops = (snap?.nodes ?? []).filter((n) => selection.includes(n.id) && pieceLook(n)).map((n) => worldBox(worlds.get(n.id)!).hi[1]);
    if (tops.length) set({ base: Math.round(Math.max(...tops) * 1000) / 1000 });
  };
  const addTerrain = async () => {
    const r = await editor.applyBatch(terrainCmds(snap?.nodes ?? [], size, spacing, state.base), "Add terrain");
    if (!r) return;
    await editor.select(r.created);
    setTimeout(() => window.dispatchEvent(new Event("studio:frame-selection")), 300); // once the snapshot has it
    if (tool.drag.do !== "sculpt") set({ tool: "raise" });
  };
  const stage = async () => {
    if (!request.trim() || asking) return;
    setAsking(true);
    const r = await editor.stageLevel(request.trim());
    setAsking(false);
    if (typeof r === "string") setSaid({ text: r, bad: true, notes: [] });
    else setSaid({ text: `Staged ${r.pieces} pieces. Nothing has changed yet: look at the preview, then apply or discard it.`, bad: false, notes: r.notes });
  };

  const buttons = (group: string) => (
    <div className="level-tools" role="group" aria-label={group}>
      {LEVEL_TOOLS.filter((t) => t.group === group).map((t) => (
        <button key={t.id} className={state.tool === t.id ? "active" : ""} aria-pressed={state.tool === t.id} title={`${t.hint} (${t.key})`} onClick={() => set({ tool: t.id })}>
          {t.label} <kbd>{t.key}</kbd>
        </button>
      ))}
    </div>
  );

  return (
    <div className="inspector level-panel">
      <h3>Start blocking</h3>
      <textarea
        rows={3}
        value={request}
        placeholder="two rooms 10x12 joined by a corridor, with stairs up to a platform and 4 crates"
        aria-label="Describe a layout"
        onChange={(e) => setRequest(e.target.value)}
        onKeyDown={(e) => {
          if (e.key !== "Enter" || e.shiftKey) return;
          e.preventDefault();
          void stage();
        }}
      />
      <div className="field-row">
        <button onClick={() => void stage()} disabled={!editor.connected || !request.trim() || asking} title="Stage the layout as a preview (Enter)">
          Preview layout
        </button>
        {proposal && (
          <>
            <button onClick={() => void editor.applyProposal().then(() => setSaid(null))} disabled={!proposal.oracle.ok} title={proposal.oracle.ok ? "Apply as one undo step" : "The oracle check failed"}>
              Apply
            </button>
            <button onClick={() => void editor.discardProposal().then(() => setSaid(null))}>Discard</button>
          </>
        )}
      </div>
      {said && (said.bad || proposal) && <p className={said.bad ? "bad" : "muted"}>{said.text}</p>}
      {said && proposal && said.notes.length > 0 && (
        <ul className="level-notes">
          {said.notes.map((n, i) => (
            <li key={i}>{n}</li>
          ))}
        </ul>
      )}

      <h3>Blocking</h3>
      {buttons("Blocking")}
      <div className="field-row">
        <label className="check">
          <input type="checkbox" checked={state.snap} onChange={(e) => set({ snap: e.target.checked })} /> Snap to grid
        </label>
        <select value={state.grid} disabled={!state.snap} aria-label="Grid size" onChange={(e) => set({ grid: Number(e.target.value) })}>
          {[0.25, 0.5, 1, 2, 4].map((g) => (
            <option key={g} value={g}>
              {g} m
            </option>
          ))}
        </select>
      </div>
      <Metres label="Base" value={state.base} min={-1000} max={1000} onSet={(base) => set({ base })} title="Height new pieces stand on" />
      {shape && (
        <Metres label={slab ? "Thickness" : "Height"} value={state.height[shape]} min={0.05} max={500} onSet={(v) => set({ height: { ...state.height, [shape]: v } })} />
      )}
      {shape === "wall" && <Metres label="Thickness" value={state.thickness} min={0.05} max={50} onSet={(thickness) => set({ thickness })} />}
      <div className="field-row level-wrap">
        <button onClick={onDuplicate} disabled={!selection.length} title="Copy the selection beside itself (Ctrl+D)">
          Duplicate
        </button>
        <button onClick={onDelete} disabled={!selection.length} title="Delete (Del)">
          Delete
        </button>
        <button onClick={standOn} disabled={!selection.length} title="Set the base height to the top of the selected pieces">
          Build on top
        </button>
      </div>

      <h3>Sculpting</h3>
      {hasTerrain ? null : <p className="muted">Add a terrain first, then paint on it.</p>}
      {buttons("Sculpting")}
      <Slider label="Size" value={state.radius} min={0.5} max={64} step={0.5} unit="m" onSet={(radius) => set({ radius })} />
      {tool.id === "smooth" || tool.id === "flatten" ? (
        <Slider label="Strength" value={state.blend} min={0.05} max={1} step={0.05} unit="" onSet={(blend) => set({ blend })} />
      ) : (
        <Slider label="Strength" value={state.rise} min={0.1} max={20} step={0.1} unit="m" onSet={(rise) => set({ rise })} />
      )}
      <div className="field-row">
        <select value={size} aria-label="Terrain size" onChange={(e) => setSize(Number(e.target.value))}>
          {[32, 64, 128, 256].map((s) => (
            <option key={s} value={s}>
              {s} × {s} m
            </option>
          ))}
        </select>
        <select value={spacing} aria-label="Terrain detail" onChange={(e) => setSpacing(Number(e.target.value))}>
          {[0.5, 1, 2].map((s) => (
            <option key={s} value={s} disabled={size / s > 256}>
              every {s} m
            </option>
          ))}
        </select>
      </div>
      <div className="field-row">
        <button onClick={() => void addTerrain()} disabled={!editor.connected || size / spacing > 256}>
          Add terrain
        </button>
      </div>

      <h3>More tools</h3>
      {more.length ? (
        <div className="level-tools">
          {more.map((t) => (
            <button key={t.id} disabled={t.disabled} onClick={t.run}>
              {t.label}
            </button>
          ))}
        </div>
      ) : (
        <p className="muted">Commands of the project's plugins appear here.</p>
      )}
    </div>
  );
}
