// Plugins: manifests found by edserver (examples/plugins and the project's
// plugin dirs) with their commands, tools, panels, asset types and problems.
import type { PluginsResult } from "../protocol";

interface Props {
  result: PluginsResult | null;
  onReload: () => void;
}

export function PluginsPanel({ result, onReload }: Props) {
  return (
    <div className="plugins">
      <div className="panel-tools">
        <button onClick={onReload}>Reload plugins</button>
        <span className="muted">Commands appear in the command palette (Ctrl+P) and run the plugin's library (entry) in the document server: each run is one undo step. Rebuild the library to reload it.</span>
      </div>
      {result?.problems.map((p) => (
        <div key={p} className="problem">
          {p}
        </div>
      ))}
      {!result?.plugins.length && <div className="panel-empty">No *.plugin.json found.</div>}
      {result?.plugins.map((p) => {
        const m = p.manifest;
        return (
          <section key={p.path} className="plugin-card">
            <header>
              <strong>{m?.name || p.path}</strong> <span className="muted">{m?.version}</span>{" "}
              <span className={p.problems.length ? "bad" : "good"}>{p.problems.length ? `${p.problems.length} problem(s)` : "valid"}</span>
              <div className="muted">{p.path}</div>
              {m?.description && <div>{m.description}</div>}
            </header>
            {p.problems.map((x) => (
              <div key={x} className="problem">
                {x}
              </div>
            ))}
            {m && (
              <div className="plugin-grid">
                <div>
                  <h4>Commands</h4>
                  {(m.commands ?? []).map((c) => (
                    <div key={c.id}>
                      {c.label} <span className="muted">{c.id}</span> {c.shortcut && <kbd>{c.shortcut}</kbd>}
                    </div>
                  ))}
                </div>
                <div>
                  <h4>Tools</h4>
                  {(m.tools ?? []).map((t) => (
                    <div key={t.id}>
                      {t.label} <span className="muted">→ {t.command}</span>
                    </div>
                  ))}
                </div>
                <div>
                  <h4>Panels</h4>
                  {(m.panels ?? []).map((x) => (
                    <div key={x.id}>
                      {x.title} <span className="muted">({x.dock})</span>
                    </div>
                  ))}
                </div>
                <div>
                  <h4>Asset types</h4>
                  {(m.asset_types ?? []).map((a) => (
                    <div key={a.kind}>
                      {a.kind} <span className="muted">{(a.extensions ?? []).join(" ")}</span>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </section>
        );
      })}
    </div>
  );
}
