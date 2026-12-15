// New Project: every kind `make new` makes (the kinds op, the Makefile's
// KINDS), grouped 2D / 3D with online starters marked. Creates the game with
// tools/new-game.sh through the studio backend (the same code path as
// make new), then Studio opens it with its scenes/main.vscene.json.
import { useMemo, useState } from "react";
import { newProject, type ProjectInfo } from "../api";
import type { KindInfo } from "../protocol";

interface Props {
  kinds: KindInfo[];
  fromProject: string | null;
  onCreated: (p: ProjectInfo) => void;
  onClose: () => void;
  log: (text: string, stream?: "info" | "stderr") => void;
  initialKind?: string;
}

export function NewProjectDialog({ kinds, fromProject, onCreated, onClose, log, initialKind }: Props) {
  const [kind, setKind] = useState(initialKind ?? kinds[0]?.kind ?? "3d");
  const [name, setName] = useState("my_game");
  const [title, setTitle] = useState("");
  const [dir, setDir] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const groups = useMemo(
    () => [
      { label: "Templates", list: kinds.filter((k) => !k.sample) },
      { label: "2D starters", list: kinds.filter((k) => k.sample && k.dims === 2) },
      { label: "3D starters", list: kinds.filter((k) => k.sample && k.dims === 3) },
    ],
    [kinds],
  );
  const nameOk = /^[a-z][a-z0-9_]*$/.test(name);
  const create = async () => {
    if (!fromProject || !nameOk) return;
    setBusy(true);
    setError("");
    try {
      const p = await newProject(fromProject, name, kind, dir, title);
      log(`new project: ${kind} game ${name} in ${p.path}`);
      onCreated(p);
      onClose();
    } catch (e) {
      setError(String(e));
      log(`new project: ${e}`, "stderr");
    } finally {
      setBusy(false);
    }
  };
  return (
    <div className="overlay" onMouseDown={onClose}>
      <div className="palette new-project" onMouseDown={(e) => e.stopPropagation()}>
        <div className="prompt-title">New project · {kinds.length} kinds</div>
        <div className="kind-grid">
          {groups.map((g) => (
            <div key={g.label} className="kind-group">
              <div className="muted">{g.label}</div>
              {g.list.map((k) => (
                <button key={k.kind} className={`kind ${k.kind === kind ? "cur" : ""}`} onClick={() => setKind(k.kind)} title={`components: ${k.components.join(", ") || "none"}`}>
                  <b>{k.kind}</b> <span className="muted">{k.genre}</span>
                  {k.online && <span className="badge">online</span>}
                </button>
              ))}
            </div>
          ))}
        </div>
        <div className="field-row">
          <span className="field-label">Name</span>
          <input value={name} onChange={(e) => setName(e.target.value)} />
        </div>
        <div className="field-row">
          <span className="field-label">Title</span>
          <input value={title} placeholder={name} onChange={(e) => setTitle(e.target.value)} />
        </div>
        <div className="field-row">
          <span className="field-label">Folder</span>
          <input value={dir} placeholder={`next to the engine: ../${name}`} onChange={(e) => setDir(e.target.value)} />
        </div>
        {!nameOk && <div className="agent-error">Lowercase letters, digits and _, starting with a letter.</div>}
        {error && <div className="agent-error">{error}</div>}
        <div className="panel-tools">
          <button onClick={onClose}>Cancel</button>
          <button disabled={busy || !nameOk || !fromProject} onClick={() => void create()}>
            {busy ? "Creating…" : `Create ${kind} game`}
          </button>
        </div>
      </div>
    </div>
  );
}
