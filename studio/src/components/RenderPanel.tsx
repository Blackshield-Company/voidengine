// Render settings: the scene's Render node (render component: quality preset,
// GI and reflections, shadows, post, instancing and culling) and its
// Environment node (sky and look, time of day, weather). Edits are component
// ops, so they are undoable and saved with the scene; the 3D starters read
// them at start (src/core/render_settings.odin, docs/HANDOFF.md). Attached to
// a running game that answers `stats`, the live frame, quality and culling
// numbers are shown.
import { useEffect, useState } from "react";
import { ed } from "../api";
import { nodeComponents, type DocNode } from "../protocol";
import type { Schemas } from "../useComponents";
import type { Editor } from "../useEditor";
import { ComponentsBox } from "./ComponentsBox";

const RENDER = ["render"];
const ENV = ["sky", "env_clock", "env_weather"];

interface Props {
  editor: Editor;
  schemas: Schemas;
  log: (text: string, stream?: "info" | "stderr") => void;
}

export function RenderPanel({ editor, schemas, log }: Props) {
  const nodes = editor.snap?.nodes ?? [];
  const find = (ids: string[]): DocNode | null => nodes.find((n) => nodeComponents(n).some((c) => ids.includes(c))) ?? null;
  const render = find(RENDER);
  const env = find(ENV);
  const [stats, setStats] = useState<Record<string, number | string> | null>(null);
  const live = editor.connected && editor.ops.includes("stats");
  useEffect(() => {
    if (!live) {
      setStats(null);
      return;
    }
    const t = setInterval(() => {
      ed({ op: "stats" })
        .then((s) => setStats(s))
        .catch(() => undefined);
    }, 1000);
    return () => clearInterval(t);
  }, [live]);

  if (!editor.connected) return <div className="panel-empty">No document server.</div>;
  if (!schemas.components.length) return <div className="panel-empty">This document server has no component schemas (rebuild edserver).</div>;
  const create = (comp: string, name: string) =>
    void ed({ op: "component_add", component: comp, name, issuer: "ui" })
      .then((r) => editor.select([r.target]))
      .catch((e) => log(`render settings: ${e}`, "stderr"));

  return (
    <div className="inspector render-panel">
      <h3>Render settings</h3>
      <div className="muted">Saved with the scene (Ctrl+S). The 3D starters read them at start; quality auto falls back through the tiers when the GPU cannot hold the frame budget.</div>
      {render ? (
        <ComponentsBox editor={editor} node={render} schemas={schemas} only={RENDER} fixed log={log} />
      ) : (
        <div className="panel-tools">
          <span className="muted">The scene has no render settings.</span>
          <button onClick={() => create("render", "Render")}>Create</button>
        </div>
      )}
      <h3>Sky, time of day and weather</h3>
      {env ? (
        <ComponentsBox editor={editor} node={env} schemas={schemas} only={ENV} fixed log={log} />
      ) : (
        <div className="panel-tools">
          <span className="muted">The scene has no environment.</span>
          <button onClick={() => create("sky", "Environment")}>Create</button>
        </div>
      )}
      <h3>Instancing and culling</h3>
      {stats ? (
        <table className="stats">
          <tbody>
            {Object.entries(stats).map(([k, v]) => (
              <tr key={k}>
                <td className="muted">{k}</td>
                <td>{typeof v === "number" ? (Number.isInteger(v) ? v : v.toFixed(2)) : v}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <div className="muted">Live numbers (frame time, quality tier, instances drawn and culled) show here while Studio is attached to a running game (Play &gt; Play with live link).</div>
      )}
    </div>
  );
}
