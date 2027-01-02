// Engine frame: renders the real engine view by running the example's own
// look-test shots (`./<example> --shots <tmp> --size WxH`) and shows the PPM
// results. The game opens a window for the frames it renders, so this only
// runs when the button is pressed.
import { useEffect, useRef, useState } from "react";
import { engineFrame, exampleSupportsShots, readShot } from "../api";
import { decodePpm } from "../util";

interface Props {
  projectPath: string | null;
  example: string;
  log: (text: string, stream?: "info" | "stderr") => void;
}

export function EngineFrame({ projectPath, example, log }: Props) {
  const [supported, setSupported] = useState(false);
  const [busy, setBusy] = useState(false);
  const [size, setSize] = useState("960x540");
  const [shots, setShots] = useState<string[]>([]);
  const [shot, setShot] = useState("");
  const canvas = useRef<HTMLCanvasElement>(null);

  useEffect(() => {
    setShots([]);
    setShot("");
    if (!projectPath || !example) return setSupported(false);
    exampleSupportsShots(projectPath, example).then(setSupported, () => setSupported(false));
  }, [projectPath, example]);

  useEffect(() => {
    if (!shot) return;
    let live = true;
    readShot(shot).then(
      (buf) => {
        const img = decodePpm(buf);
        const c = canvas.current;
        if (!live || !c) return;
        if (!img) return log(`${shot}: not a P6 PPM`, "stderr");
        c.width = img.width;
        c.height = img.height;
        c.getContext("2d")?.putImageData(img, 0, 0);
      },
      (e) => log(`read ${shot}: ${e}`, "stderr"),
    );
    return () => {
      live = false;
    };
  }, [shot, log]);

  const render = async () => {
    if (!projectPath) return;
    setBusy(true);
    try {
      const names = await engineFrame(projectPath, example, size);
      setShots(names);
      setShot(names[0] ?? "");
      log(`engine frame: ${names.length} shot(s) from ${example}`);
    } catch (e) {
      log(`engine frame: ${e}`, "stderr");
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="engine-frame">
      <div className="panel-tools">
        <button onClick={() => void render()} disabled={busy || !supported} title="Build and render with the engine (opens the game window briefly)">
          {busy ? "Rendering…" : "Render engine frame"}
        </button>
        <select value={size} onChange={(e) => setSize(e.target.value)}>
          {["640x360", "960x540", "1280x720"].map((s) => (
            <option key={s}>{s}</option>
          ))}
        </select>
        {shots.length > 0 && (
          <select value={shot} onChange={(e) => setShot(e.target.value)}>
            {shots.map((s) => (
              <option key={s}>{s}</option>
            ))}
          </select>
        )}
        {!supported && <span className="muted">{example || "No example"} has no --shots mode.</span>}
      </div>
      <div className="frame-box">{shot ? <canvas ref={canvas} /> : <div className="panel-empty">No frame yet.</div>}</div>
    </div>
  );
}
