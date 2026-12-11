// Scene view: draws the document nodes from their transforms on a canvas
// (grid, top / perspective camera). Click selects; dragging the selected node
// moves it on its ground plane as ONE undo step (one merge key, commit_merge on
// release). Right drag orbits (perspective) or pans (top), Shift+right drag
// pans, wheel zooms. The drag preview is view state only; the document changes
// only through set_transform commands. An active proposal (proposal_stage) is
// drawn as dashed ghost boxes at the proposed transforms, green when the
// oracle passed and red when it did not, with Apply / Discard in a bar.
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { newMergeKey } from "../api";
import { apply as xf, invert, makeView, worldMatrices, type Camera, type Mat4 } from "../math3d";
import type { DocNode, NodeId, Transform, Vec3, WireCmd } from "../protocol";
import type { Editor } from "../useEditor";
import { Coalescer } from "../util";

interface Props {
  editor: Editor;
}

const CUBE: Vec3[] = [-1, 1].flatMap((x) => [-1, 1].flatMap((y) => [-1, 1].map((z) => [x * 0.4, y * 0.4, z * 0.4] as Vec3)));
const EDGES = [
  [0, 1], [2, 3], [4, 5], [6, 7],
  [0, 2], [1, 3], [4, 6], [5, 7],
  [0, 4], [1, 5], [2, 6], [3, 7],
];

interface Drag {
  kind: "move" | "orbit" | "pan";
  x: number;
  y: number;
  moved: boolean;
  // move
  id?: NodeId;
  t0?: Transform;
  w0?: Vec3; // world position at start
  g0?: Vec3; // ground hit at start
  parentInv?: Mat4 | null;
  key?: number;
  sender?: Coalescer<WireCmd>;
  // camera
  cam0?: Camera;
}

export function SceneView({ editor }: Props) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const [size, setSize] = useState({ w: 640, h: 400 });
  const [cam, setCam] = useState<Camera>({ mode: "persp", target: [0, 0, 0], yaw: 35, pitch: 35, distance: 18, zoom: 24 });
  const [snap, setSnapGrid] = useState(false);
  const [preview, setPreview] = useState<{ id: NodeId; t: Transform } | null>(null);
  const drag = useRef<Drag | null>(null);
  const doc = editor.snap;
  const nodes = useMemo(() => doc?.nodes ?? [], [doc]);
  const selection = useMemo(() => new Set(doc?.selection ?? []), [doc]);
  const proposal = doc?.proposal ?? null;
  // world matrices of the document with every proposed transform applied;
  // nodes the proposal creates are not in the snapshot yet and are placed at
  // the root (previews carry no parent)
  const proposedWorlds = useMemo(() => {
    if (!proposal) return null;
    const after = new Map(proposal.previews.map((p) => [p.id, p]));
    const list: DocNode[] = nodes.map((n) => {
      const pv = after.get(n.id);
      return pv ? { ...n, transform: pv.after } : n;
    });
    for (const pv of proposal.previews) {
      if (!nodes.some((n) => n.id === pv.id)) list.push({ id: pv.id, parent: 0, name: pv.name, transform: pv.after, props: [] });
    }
    return worldMatrices(list);
  }, [nodes, proposal]);

  const worlds = useMemo(() => worldMatrices(nodes, preview ?? undefined), [nodes, preview]);
  const view = useMemo(() => makeView(cam, size.w, size.h), [cam, size]);

  // keep the canvas pixel size in step with its box
  useEffect(() => {
    const c = canvas.current;
    if (!c) return;
    const ro = new ResizeObserver(() => {
      const r = c.getBoundingClientRect();
      setSize({ w: Math.max(50, Math.floor(r.width)), h: Math.max(50, Math.floor(r.height)) });
    });
    ro.observe(c);
    return () => ro.disconnect();
  }, []);

  // draw
  useEffect(() => {
    const c = canvas.current;
    const ctx = c?.getContext("2d");
    if (!c || !ctx) return;
    const dpr = window.devicePixelRatio || 1;
    c.width = size.w * dpr;
    c.height = size.h * dpr;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.fillStyle = "#0d0d18";
    ctx.fillRect(0, 0, size.w, size.h);

    const line = (a: Vec3, b: Vec3) => {
      const pa = view.project(a);
      const pb = view.project(b);
      if (!pa || !pb) return;
      ctx.beginPath();
      ctx.moveTo(pa[0], pa[1]);
      ctx.lineTo(pb[0], pb[1]);
      ctx.stroke();
    };

    // grid on y = 0
    const extent = cam.mode === "top" ? Math.ceil(Math.max(size.w, size.h) / cam.zoom / 2) + 2 : 40;
    const cx = Math.round(cam.target[0]);
    const cz = Math.round(cam.target[2]);
    ctx.lineWidth = 1;
    for (let i = -extent; i <= extent; i++) {
      const major = (i + cx) % 10 === 0;
      ctx.strokeStyle = (i + cx) === 0 ? "#7f1d1d" : major ? "#2a2a44" : "#181828";
      line([cx + i, 0, cz - extent], [cx + i, 0, cz + extent]);
      const majorZ = (i + cz) % 10 === 0;
      ctx.strokeStyle = (i + cz) === 0 ? "#1e3a8a" : majorZ ? "#2a2a44" : "#181828";
      line([cx - extent, 0, cz + i], [cx + extent, 0, cz + i]);
    }

    // nodes, far to near
    const items = nodes
      .map((n) => ({ n, m: worlds.get(n.id)! }))
      .filter((it) => it.m)
      .map((it) => ({ ...it, p: view.project(xf(it.m, [0, 0, 0])) }))
      .sort((a, b) => (b.p?.[2] ?? 0) - (a.p?.[2] ?? 0));
    ctx.font = "12px system-ui, sans-serif";
    for (const { n, m, p } of items) {
      const sel = selection.has(n.id);
      // parent link
      if (n.parent && worlds.get(n.parent)) {
        ctx.strokeStyle = "#3b3b5c";
        ctx.setLineDash([3, 3]);
        line(xf(worlds.get(n.parent)!, [0, 0, 0]), xf(m, [0, 0, 0]));
        ctx.setLineDash([]);
      }
      ctx.strokeStyle = sel ? "#f472b6" : "#60a5fa";
      ctx.lineWidth = sel ? 2 : 1;
      const corners = CUBE.map((v) => xf(m, v));
      for (const [a, b] of EDGES) line(corners[a], corners[b]);
      ctx.lineWidth = 1;
      if (!p) continue;
      ctx.fillStyle = sel ? "#f472b6" : "#93c5fd";
      ctx.beginPath();
      ctx.arc(p[0], p[1], sel ? 4 : 3, 0, Math.PI * 2);
      ctx.fill();
      ctx.fillStyle = sel ? "#fce7f3" : "#cbd5e1";
      ctx.fillText(n.name, p[0] + 7, p[1] - 6);
    }
    // proposal ghosts
    if (proposal && proposedWorlds) {
      const color = proposal.oracle.ok ? "#34d399" : "#f87171";
      for (const item of proposal.previews) {
        const m = proposedWorlds.get(item.id);
        if (!m) continue;
        ctx.strokeStyle = color;
        ctx.setLineDash([6, 4]);
        ctx.lineWidth = 2;
        const corners = CUBE.map((v) => xf(m, v));
        for (const [a, b] of EDGES) line(corners[a], corners[b]);
        const to = xf(m, [0, 0, 0]);
        const cur = worlds.get(item.id);
        if (cur) {
          // connector from where the node is now to where it would be
          const from = xf(cur, [0, 0, 0]);
          const dist = Math.hypot(to[0] - from[0], to[1] - from[1], to[2] - from[2]);
          if (dist > 1e-4) {
            ctx.lineWidth = 1;
            line(from, to);
            const mid = view.project([(from[0] + to[0]) / 2, (from[1] + to[1]) / 2, (from[2] + to[2]) / 2]);
            if (mid) {
              ctx.fillStyle = color;
              ctx.fillText(`Δ ${dist.toFixed(1)} m`, mid[0] + 6, mid[1] - 4);
            }
          }
        }
        ctx.setLineDash([]);
        ctx.lineWidth = 1;
        const p = view.project(to);
        if (p && !cur) {
          ctx.fillStyle = color;
          ctx.fillText(`+ ${item.name}`, p[0] + 7, p[1] - 6);
        }
      }
    }

    ctx.fillStyle = "#64748b";
    ctx.fillText(cam.mode === "top" ? "Top (X right, Z down)" : "Perspective", 8, size.h - 8);
  }, [nodes, worlds, view, cam, size, selection, proposal, proposedWorlds]);

  const pick = useCallback(
    (x: number, y: number): DocNode | null => {
      let best: DocNode | null = null;
      let bestD = 12 * 12;
      for (const n of nodes) {
        const m = worlds.get(n.id);
        const p = m && view.project(xf(m, [0, 0, 0]));
        if (!p) continue;
        const d = (p[0] - x) ** 2 + (p[1] - y) ** 2;
        if (d < bestD) {
          bestD = d;
          best = n;
        }
      }
      return best;
    },
    [nodes, worlds, view],
  );

  const local = (e: React.PointerEvent | React.WheelEvent) => {
    const r = canvas.current!.getBoundingClientRect();
    return [e.clientX - r.left, e.clientY - r.top] as const;
  };

  const onPointerDown = (e: React.PointerEvent<HTMLCanvasElement>) => {
    const [x, y] = local(e);
    e.currentTarget.setPointerCapture(e.pointerId);
    if (e.button === 2 || e.button === 1) {
      drag.current = { kind: e.shiftKey || cam.mode === "top" || e.button === 1 ? "pan" : "orbit", x, y, moved: false, cam0: cam };
      return;
    }
    if (e.button !== 0) return;
    const hit = pick(x, y);
    if (hit && selection.has(hit.id)) {
      const m = worlds.get(hit.id)!;
      const w0 = xf(m, [0, 0, 0]);
      const g0 = view.ground(x, y, w0[1]);
      const pm = hit.parent ? worlds.get(hit.parent) : undefined;
      const key = newMergeKey();
      drag.current = {
        kind: "move", x, y, moved: false, id: hit.id, t0: hit.transform, w0, g0: g0 ?? undefined,
        parentInv: pm ? invert(pm) : null, key,
        sender: new Coalescer((c: WireCmd) => editor.apply({ ...c, merge_key: key }, "Move")),
      };
      return;
    }
    drag.current = { kind: "move", x, y, moved: false }; // click: select on release
  };

  const onPointerMove = (e: React.PointerEvent<HTMLCanvasElement>) => {
    const d = drag.current;
    if (!d) return;
    const [x, y] = local(e);
    if (Math.abs(x - d.x) + Math.abs(y - d.y) > 3) d.moved = true;
    if (!d.moved) return;
    if (d.kind === "orbit" && d.cam0) {
      setCam({ ...d.cam0, yaw: d.cam0.yaw - (x - d.x) * 0.4, pitch: Math.max(-85, Math.min(89, d.cam0.pitch + (y - d.y) * 0.4)) });
    } else if (d.kind === "pan" && d.cam0) {
      const c0 = d.cam0;
      const v0 = makeView(c0, size.w, size.h);
      const a = v0.ground(d.x, d.y, c0.target[1]);
      const b = v0.ground(x, y, c0.target[1]);
      if (a && b) setCam({ ...c0, target: [c0.target[0] - (b[0] - a[0]), c0.target[1], c0.target[2] - (b[2] - a[2])] });
    } else if (d.kind === "move" && d.id && d.t0 && d.w0 && d.g0 && d.sender) {
      const g = view.ground(x, y, d.w0[1]);
      if (!g) return;
      let wx = d.w0[0] + g[0] - d.g0[0];
      let wz = d.w0[2] + g[2] - d.g0[2];
      if (snap) {
        wx = Math.round(wx * 2) / 2;
        wz = Math.round(wz * 2) / 2;
      }
      const world: Vec3 = [wx, d.w0[1], wz];
      const pos = d.parentInv ? xf(d.parentInv, world) : world;
      const t: Transform = { ...d.t0, pos };
      setPreview({ id: d.id, t });
      d.sender.push({ op: "set_transform", target: d.id, pos: t.pos, rot_deg: t.rot_deg, scale: t.scale });
    }
  };

  const onPointerUp = async (e: React.PointerEvent<HTMLCanvasElement>) => {
    const d = drag.current;
    drag.current = null;
    if (!d) return;
    const [x, y] = local(e);
    if (d.kind === "move" && !d.moved) {
      const hit = pick(x, y);
      if (e.shiftKey && hit) {
        const sel = doc?.selection ?? [];
        await editor.select(sel.includes(hit.id) ? sel.filter((s) => s !== hit.id) : [...sel, hit.id]);
      } else await editor.select(hit ? [hit.id] : []);
    }
    if (d.sender) {
      await d.sender.flush();
      if (d.moved) await editor.commitMerge();
    }
    setPreview(null);
  };

  const onWheel = (e: React.WheelEvent<HTMLCanvasElement>) => {
    const f = Math.exp(e.deltaY * 0.001);
    setCam((c) => (c.mode === "top" ? { ...c, zoom: Math.max(2, Math.min(400, c.zoom / f)) } : { ...c, distance: Math.max(1, Math.min(500, c.distance * f)) }));
  };

  const frameSelection = () => {
    const id = doc?.selection[0];
    const m = id ? worlds.get(id) : undefined;
    if (m) setCam((c) => ({ ...c, target: xf(m, [0, 0, 0]) }));
  };

  return (
    <div className="scene-view">
      <div className="panel-tools">
        <button className={cam.mode === "persp" ? "active" : ""} onClick={() => setCam((c) => ({ ...c, mode: "persp" }))}>
          Perspective
        </button>
        <button className={cam.mode === "top" ? "active" : ""} onClick={() => setCam((c) => ({ ...c, mode: "top" }))}>
          Top
        </button>
        <button onClick={frameSelection} disabled={!doc?.selection.length} title="Centre the view on the selection">
          Frame
        </button>
        <label className="check">
          <input type="checkbox" checked={snap} onChange={(e) => setSnapGrid(e.target.checked)} /> Snap 0.5 m
        </label>
        <span className="muted">LMB select / drag selected · RMB orbit · Shift+RMB pan · wheel zoom</span>
      </div>
      <div className="scene-box">
        <canvas
          ref={canvas}
          className="scene-canvas"
          onPointerDown={onPointerDown}
          onPointerMove={onPointerMove}
          onPointerUp={(e) => void onPointerUp(e)}
          onWheel={onWheel}
          onContextMenu={(e) => e.preventDefault()}
        />
        {proposal && (
          <div className={`proposal-bar ${proposal.oracle.ok ? "is-ok" : "is-bad"}`} role="status">
            <span className="proposal-label">{proposal.label || "Proposal"}</span>
            <span className="proposal-summary">{proposal.oracle.summary}</span>
            <button onClick={() => void editor.applyProposal()}>Apply</button>
            <button onClick={() => void editor.discardProposal()}>Discard</button>
          </div>
        )}
      </div>
    </div>
  );
}
