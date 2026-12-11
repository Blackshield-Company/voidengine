// Toolbar: project and example choice, play-in-editor controls, hot reload
// watch, and the launcher's make targets (output streams to the console).
import type { ProjectInfo } from "../api";

interface Props {
  projects: ProjectInfo[];
  project: ProjectInfo | null;
  onProject: (p: ProjectInfo) => void;
  onAddProject: () => void;
  example: string;
  onExample: (e: string) => void;
  playing: boolean;
  busy: boolean;
  watching: boolean;
  onPlay: () => void;
  onStop: () => void;
  onRestart: () => void;
  onWatch: (on: boolean) => void;
  onMake: (target: string) => void;
}

export function Toolbar(p: Props) {
  return (
    <div className="toolbar">
      <select
        value={p.project?.path ?? ""}
        onChange={(e) => {
          const next = p.projects.find((x) => x.path === e.target.value);
          if (next) p.onProject(next);
        }}
        title={p.project?.path}
      >
        {p.projects.length === 0 && <option value="">No project</option>}
        {p.projects.map((x) => (
          <option key={x.path} value={x.path}>
            {x.name}
          </option>
        ))}
      </select>
      <button onClick={p.onAddProject} title="Open a project folder">
        Open…
      </button>
      <div className="divider" />
      <select value={p.example} onChange={(e) => p.onExample(e.target.value)} disabled={!p.project}>
        {(p.project?.examples ?? []).map((x) => (
          <option key={x}>{x}</option>
        ))}
      </select>
      {p.playing ? (
        <button className="stop" onClick={p.onStop} title="Stop (Shift+F5)">
          ■ Stop
        </button>
      ) : (
        <button className="play" onClick={p.onPlay} disabled={!p.example || p.busy} title="Build and play (F5)">
          ▶ Play
        </button>
      )}
      <button onClick={p.onRestart} disabled={!p.example || p.busy} title="Rebuild and restart the game">
        ⟳ Rebuild + restart
      </button>
      <label className="check" title="Watch src/ and examples/<name>/; rebuild (and restart a running game) on save">
        <input type="checkbox" checked={p.watching} onChange={(e) => p.onWatch(e.target.checked)} disabled={!p.example} /> Hot reload
      </label>
      <div className="divider" />
      {["check", "test", "all", "shared", "clean"].map((t) => (
        <button key={t} onClick={() => p.onMake(t)} disabled={!p.project || p.busy || (t === "test" && !p.project.has_tests)}>
          make {t}
        </button>
      ))}
      {p.busy && <span className="muted">building…</span>}
    </div>
  );
}
