// Asset browser: project files by plugin asset_types and common extensions.
// "Add" registers a file in the document through the asset_add command;
// prefabs (*.vprefab.json) get "Place", an instance at the scene root.
import { useCallback, useEffect, useMemo, useState } from "react";
import { listFiles, type FileEntry } from "../api";
import type { PluginEntry } from "../protocol";
import type { Editor } from "../useEditor";

interface Props {
  editor: Editor;
  projectPath: string | null;
  plugins: PluginEntry[];
}

const COMMON: Record<string, string> = {
  ".glb": "model",
  ".gltf": "model",
  ".obj": "model",
  ".png": "texture",
  ".jpg": "texture",
  ".jpeg": "texture",
  ".ktx2": "texture",
  ".hdr": "texture",
  ".wav": "audio",
  ".ogg": "audio",
  ".mp3": "audio",
  ".ttf": "font",
  ".csv": "data",
  ".vscene.json": "scene",
  ".vprefab.json": "prefab",
};

export function AssetBrowser({ editor, projectPath, plugins }: Props) {
  const [files, setFiles] = useState<FileEntry[]>([]);
  const [filter, setFilter] = useState("");
  const [loading, setLoading] = useState(false);

  // extension -> kind; plugin asset_types win over the defaults
  const kinds = useMemo(() => {
    const m = new Map(Object.entries(COMMON));
    for (const p of plugins)
      for (const t of p.manifest?.asset_types ?? []) for (const x of t.extensions ?? []) m.set(x.toLowerCase(), t.kind);
    return m;
  }, [plugins]);

  const kindOf = useCallback(
    (path: string) => {
      const lower = path.toLowerCase();
      let best = "";
      for (const ext of kinds.keys()) if (lower.endsWith(ext) && ext.length > best.length) best = ext;
      return best ? kinds.get(best)! : "file";
    },
    [kinds],
  );

  const rescan = useCallback(async () => {
    if (!projectPath) return;
    setLoading(true);
    try {
      setFiles(await listFiles(projectPath, [...kinds.keys()]));
    } finally {
      setLoading(false);
    }
  }, [projectPath, kinds]);

  useEffect(() => {
    void rescan();
  }, [rescan]);

  const inDoc = new Map((editor.snap?.assets ?? []).map((a) => [a.path, a]));
  const shown = files.filter((f) => !filter || f.path.toLowerCase().includes(filter.toLowerCase())).slice(0, 500);

  return (
    <div className="assets">
      <div className="panel-tools">
        <input placeholder="filter files" value={filter} onChange={(e) => setFilter(e.target.value)} />
        <button onClick={() => void rescan()} disabled={loading}>
          {loading ? "Scanning…" : "Rescan"}
        </button>
        <span className="muted">
          {files.length} files · {editor.snap?.assets.length ?? 0} in document
        </span>
      </div>
      <div className="asset-columns">
        <table className="asset-table">
          <tbody>
            {shown.map((f) => {
              const doc = inDoc.get(f.path);
              const kind = kindOf(f.path);
              return (
                <tr key={f.path}>
                  <td className="kind">{kind}</td>
                  <td className="path">{f.path}</td>
                  <td className="size">{(f.size / 1024).toFixed(0)} KB</td>
                  <td>
                    {kind === "prefab" ? (
                      <button
                        onClick={() => void editor.prefabPlace(f.path, 0).then((r) => r && void editor.select([r.target]))}
                        disabled={!editor.connected}
                        title="Place an instance at the scene root (one undo step)"
                      >
                        Place
                      </button>
                    ) : doc ? (
                      <button onClick={() => void editor.apply({ op: "asset_remove", target: doc.id }, `Remove ${f.path}`)}>Remove</button>
                    ) : (
                      <button
                        onClick={() => void editor.apply({ op: "asset_add", name: f.path, key: kind }, `Add ${f.path}`)}
                        disabled={!editor.connected}
                      >
                        Add to project
                      </button>
                    )}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </div>
  );
}
