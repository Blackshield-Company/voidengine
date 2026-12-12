// Scene view: draws the document nodes from their transforms on a canvas
// (grid, top / perspective camera). Click selects; dragging the selected node
// moves it on its ground plane as ONE undo step (one merge key, commit_merge on
// release). Right drag orbits (perspective) or pans (top), Shift+right drag
// pans, wheel zooms. The drag preview is view state only; the document changes
// only through set_transform commands. An active proposal (proposal_stage) is
// drawn as dashed ghost boxes at the proposed transforms (children of a moved
// node included), green when the oracle passed and red when it did not, with
// Apply / Discard in a bar; Apply is disabled on red ("Apply anyway" forces it).
//
// Large mirrored scenes (a running game on the live link: terrain, 30k+
// instanced props as per-cell aggregate nodes, characters, lights, camera):
// nodes with bounds_min / bounds_max props draw as their node-local box;
// editor LOD draws boxes under a few pixels as dots and labels only the
// selection and large on-screen nodes, so thousands of nodes stay cheap.
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { newMergeKey } from "../api";
import { apply as xf, invert, makeView, worldMatrices, type Camera, type Mat4 } from "../math3d";
import type { DocNode, NodeId, Transform, Vec3, WireCmd } from "../protocol";
import type { Editor } from "../useEditor";
import { Coalescer } from "../util";

interface Props {
  editor: Editor;
}

const MAX_LABELS = 60;

function vec3Prop(n: DocNode, key: string): Vec3 | null {
  const p = n.props.find((q) => q.key === key);
  return p && p.type === "vec3" ? p.value : null;
}

/** Node-local box, as the oracle sees it: a `bounds` prop (half-extents), else
 *  bounds_min / bounds_max (null: draw the marker cube). */
function nodeBounds(n: DocNode): [Vec3, Vec3] | null {
  const h = vec3Prop(n, "bounds");
  if (h) {
    const e = h.map(Math.abs) as Vec3;
    return [[-e[0], -e[1], -e[2]], e];
  }
  const a = vec3Prop(n, "bounds_min");
  const b = vec3Prop(n, "bounds_max");
  return a && b ? [a, b] : null;
}

function boxRadius(b: [Vec3, Vec3]): number {
  return Math.hypot(b[1][0] - b[0][0], b[1][1] - b[0][1], b[1][2] - b[0][2]) / 2;
}

/** Screen radius in pixels of a sphere of world radius `rad` at view depth `depth`. */
function projRadius(cam: Camera, h: number, depth: number, rad: number): number {
  if (cam.mode === "top") return rad * cam.zoom;
  return (rad / Math.max(depth, 0.05)) * (h / 2 / Math.tan((55 * Math.PI) / 360));
}

function boxCorners(b: [Vec3, Vec3]): Vec3[] {
  const [lo, hi] = b;
  return [0, 1, 2, 3, 4, 5, 6, 7].map((i) => [i & 4 ? hi[0] : lo[0], i & 2 ? hi[1] : lo[1], i & 1 ? hi[2] : lo[2]] as Vec3);
}

/** World-space box around all nodes (centre, radius) for Frame All. */
function sceneExtent(nodes: DocNode[], worlds: Map<NodeId, Mat4>): { c: Vec3; r: number } | null {
  const lo: Vec3 = [Infinity, Infinity, Infinity];
  const hi: Vec3 = [-Infinity, -Infinity, -Infinity];
  for (const n of nodes) {
    const m = worlds.get(n.id);
    if (!m) continue;
    const b = nodeBounds(n);
    for (const c of b ? boxCorners(b) : [[0, 0, 0] as Vec3]) {
      const w = xf(m, c);
      for (let k = 0; k < 3; k++) {
        lo[k] = Math.min(lo[k], w[k]);
        hi[k] = Math.max(hi[k], w[k]);
      }
    }
  }
  if (!isFinite(lo[0])) return null;
  const c: Vec3 = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, (lo[2] + hi[2]) / 2];
  return { c, r: Math.max(1, Math.hypot(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]) / 2) };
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
  // prefab instances draw with their merged props, their prefab's nodes as
  // read-only views (owner = the instance a view belongs to)
  const { nodes, owner } = useMemo(() => {
    const own = new Map<NodeId, NodeId>();
    const docNodes = doc?.nodes ?? [];
    if (!doc?.instances?.length) return { nodes: docNodes, owner: own };
    const roots = new Map<NodeId, DocNode>();
    const views: DocNode[] = [];
    for (const inst of doc.instances) {
      if (inst.root) roots.set(inst.id, inst.root);
      own.set(inst.id, inst.id);
      for (const v of inst.nodes) {
        own.set(v.id, inst.id);
        views.push(v);
      }
    }
    return { nodes: [...docNodes.map((n) => roots.get(n.id) ?? n), ...views], owner: own };
  }, [doc]);
  const selection = useMemo(() => new Set(doc?.selection ?? []), [doc]);
  const proposal = doc?.proposal ?? null;
  // world matrices of the document with every proposed transform and parent
  // applied (nodes the proposal creates are not in the snapshot yet)
  const proposedWorlds = useMemo(() => {
    if (!proposal) return null;
    const after = new Map(proposal.previews.map((p) => [p.id, p]));
    const ids = new Set(nodes.map((n) => n.id));
    const list: DocNode[] = nodes.map((n) => {
      const pv = after.get(n.id);
      return pv ? { ...n, transform: pv.after, parent: pv.parent ?? n.parent } : n;
    });
    for (const pv of proposal.previews) {
      if (!ids.has(pv.id)) list.push({ id: pv.id, parent: pv.parent ?? 0, name: pv.name, transform: pv.after, props: [] });
    }
    return worldMatrices(list);
  }, [nodes, proposal]);

  // nodes that move only because an ancestor does: drawn as lighter ghosts
  const movedChildren = useMemo(() => {
    if (!proposal) return [];
    const roots = new Set(proposal.previews.filter((p) => p.kind !== "delete_node").map((p) => p.id));
    const parentOf = new Map(nodes.map((n) => [n.id, n.parent]));
    for (const pv of proposal.previews) if (pv.parent !== undefined) parentOf.set(pv.id, pv.parent);
    const out: DocNode[] = [];
    for (const n of nodes) {
      if (roots.has(n.id)) continue;
      let cur = parentOf.get(n.id) ?? 0;
      for (let guard = 0; cur && guard <= nodes.length; guard++) {
        if (roots.has(cur)) {
          out.push(n);
          break;
        }
        cur = parentOf.get(cur) ?? 0;
      }
    }
    return out;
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

    // grid on y = 0; the step grows with the view distance (1, 10, 100 m ...)
    const span = cam.mode === "top" ? Math.max(size.w, size.h) / cam.zoom : cam.distance * 2;
    const step = Math.pow(10, Math.max(0, Math.floor(Math.log10(Math.max(span, 1) / 4))));
    const extent = 40;
    const cx = Math.round(cam.target[0] / step);
    const cz = Math.round(cam.target[2] / step);
    ctx.lineWidth = 1;
    for (let i = -extent; i <= extent; i++) {
      const major = (i + cx) % 10 === 0;
      ctx.strokeStyle = (i + cx) === 0 ? "#7f1d1d" : major ? "#2a2a44" : "#181828";
      line([(cx + i) * step, 0, (cz - extent) * step], [(cx + i) * step, 0, (cz + extent) * step]);
      const majorZ = (i + cz) % 10 === 0;
      ctx.strokeStyle = (i + cz) === 0 ? "#1e3a8a" : majorZ ? "#2a2a44" : "#181828";
      line([(cx - extent) * step, 0, (cz + i) * step], [(cx + extent) * step, 0, (cz + i) * step]);
    }

    // nodes, far to near; editor LOD by projected size
    const items = nodes
      .map((n) => ({ n, m: worlds.get(n.id)! }))
      .filter((it) => it.m)
      .map((it) => {
        const b = nodeBounds(it.n);
        const centre = b ? xf(it.m, [(b[0][0] + b[1][0]) / 2, (b[0][1] + b[1][1]) / 2, (b[0][2] + b[1][2]) / 2]) : xf(it.m, [0, 0, 0]);
        const p = view.project(centre);
        const px = p && b ? projRadius(cam, size.h, p[2], boxRadius(b)) : 0; // projected radius in pixels
        return { ...it, b, p, px };
      })
      .sort((a, b) => (b.p?.[2] ?? 0) - (a.p?.[2] ?? 0));
    ctx.font = "12px system-ui, sans-serif";
    const labels = items
      .filter((it) => it.p && (selection.has(it.n.id) || !it.b || (it.px > 40 && !it.n.props.some((q) => q.key === "aggregate"))))
      .sort((a, b) => Number(selection.has(b.n.id)) - Number(selection.has(a.n.id)) || b.px - a.px)
      .slice(0, MAX_LABELS);
    const labelled = new Set(labels.map((it) => it.n.id));
    for (const { n, m, p, b, px } of items) {
      const own = owner.get(n.id);
      const sel = selection.has(n.id) || (own !== undefined && selection.has(own));
      const agg = n.props.some((q) => q.key === "aggregate");
      if (b && px < 2.5 && !sel) {
        // LOD: a dot
        if (!p || p[0] < -4 || p[1] < -4 || p[0] > size.w + 4 || p[1] > size.h + 4) continue;
        ctx.fillStyle = agg ? "#2f6b4a" : "#4b6aa8";
        ctx.fillRect(p[0] - 1, p[1] - 1, 2, 2);
        continue;
      }
      // parent link (small scenes only)
      if (!b && n.parent && worlds.get(n.parent) && nodes.length < 400) {
        ctx.strokeStyle = "#3b3b5c";
        ctx.setLineDash([3, 3]);
        line(xf(worlds.get(n.parent)!, [0, 0, 0]), xf(m, [0, 0, 0]));
        ctx.setLineDash([]);
      }
      ctx.strokeStyle = sel ? "#f472b6" : agg ? "rgba(63,159,111,0.32)" : own !== undefined ? "#a78bfa" : b ? "#7c8fd6" : "#60a5fa";
      ctx.lineWidth = sel ? 2 : 1;
      const corners = (b ? boxCorners(b) : CUBE).map((v) => xf(m, v));
      for (const [a, c] of EDGES) line(corners[a], corners[c]);
      ctx.lineWidth = 1;
      if (!p) continue;
      if (!b || sel) {
        ctx.fillStyle = sel ? "#f472b6" : "#93c5fd";
        ctx.beginPath();
        ctx.arc(p[0], p[1], sel ? 4 : 3, 0, Math.PI * 2);
        ctx.fill();
      }
      if (labelled.has(n.id)) {
        ctx.fillStyle = sel ? "#fce7f3" : "#cbd5e1";
        ctx.fillText(n.name, p[0] + 7, p[1] - 6);
      }
    }
    // proposal ghosts
    if (proposal && proposedWorlds) {
      const color = proposal.oracle.ok ? "#34d399" : "#f87171";
      ctx.strokeStyle = color;
      ctx.globalAlpha = 0.55;
      ctx.setLineDash([3, 4]);
      for (const n of movedChildren) {
        const m = proposedWorlds.get(n.id);
        if (!m) continue;
        const b = nodeBounds(n);
        const corners = (b ? boxCorners(b) : CUBE).map((v) => xf(m, v));
        for (const [a, c] of EDGES) line(corners[a], corners[c]);
      }
      ctx.setLineDash([]);
      ctx.globalAlpha = 1;
      const byId = new Map(nodes.map((n) => [n.id, n]));
      for (const item of proposal.previews) {
        const m = proposedWorlds.get(item.id);
        if (!m) continue;
        ctx.strokeStyle = color;
        ctx.setLineDash([6, 4]);
        ctx.lineWidth = 2;
        const known = byId.get(item.id);
        const bb: [Vec3, Vec3] | null = item.box_min && item.box_max ? [item.box_min, item.box_max] : known ? nodeBounds(known) : null;
        const corners = (bb ? boxCorners(bb) : CUBE).map((v) => xf(m, v));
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
    ctx.fillText(`${cam.mode === "top" ? "Top (X right, Z down)" : "Perspective"} · ${nodes.length} nodes · grid ${step} m`, 8, size.h - 8);
  }, [nodes, owner, worlds, view, cam, size, selection, proposal, proposedWorlds, movedChildren]);

  const pick = useCallback(
    (x: number, y: number): DocNode | null => {
      let best: DocNode | null = null;
      let bestScore = Infinity;
      for (const n of nodes) {
        const m = worlds.get(n.id);
        if (!m) continue;
        const b = nodeBounds(n);
        const p = view.project(b ? xf(m, [(b[0][0] + b[1][0]) / 2, (b[0][1] + b[1][1]) / 2, (b[0][2] + b[1][2]) / 2]) : xf(m, [0, 0, 0]));
        if (!p) continue;
        const d = Math.hypot(p[0] - x, p[1] - y);
        // boxes are hit within their projected radius (capped), markers within 12 px; nearer wins
        let reach = 12;
        if (b) {
          const rad = boxRadius(b);
          reach = rad > 500 ? 0 : Math.min(80, Math.max(8, projRadius(cam, size.h, p[2], rad))); // terrain-sized: pick from the hierarchy
        }
        if (d > reach) continue;
        const score = d / reach + p[2] * 1e-6;
        if (score < bestScore) {
          bestScore = score;
          best = n;
        }
      }
      // a prefab's node picks its instance
      const own = best ? owner.get(best.id) : undefined;
      if (best && own !== undefined && own !== best.id) best = nodes.find((n) => n.id === own) ?? best;
      return best;
    },
    [nodes, owner, worlds, view, cam, size],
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
    setCam((c) => (c.mode === "top" ? { ...c, zoom: Math.max(0.05, Math.min(400, c.zoom / f)) } : { ...c, distance: Math.max(1, Math.min(8000, c.distance * f)) }));
  };

  const frameNodes = useCallback(
    (list: DocNode[]) => {
      const e = sceneExtent(list, worlds);
      if (!e) return;
      setCam((c) => ({ ...c, target: e.c, distance: Math.max(4, list.length === 1 ? Math.max(e.r * 2.2, 160) : e.r * 2.2), zoom: Math.max(0.05, Math.min(400, Math.min(size.w, size.h) / (e.r * 2.4))) }));
    },
    [worlds, size],
  );
  const frameSelection = useCallback(() => frameNodes(nodes.filter((n) => selection.has(n.id))), [frameNodes, nodes, selection]);
  // App asks for it (scripted --select): frame the selection once it is known
  useEffect(() => {
    const f = () => frameSelection();
    window.addEventListener("studio:frame-selection", f);
    return () => window.removeEventListener("studio:frame-selection", f);
  }, [frameSelection]);
  const frameAll = () => frameNodes(nodes);

  // a freshly loaded / attached scene: frame it once
  const framedFor = useRef(0);
  useEffect(() => {
    if (nodes.length === 0) {
      framedFor.current = 0;
      return;
    }
    if (framedFor.current === 0) {
      framedFor.current = nodes.length;
      frameNodes(nodes);
    }
  }, [nodes, frameNodes]);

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
        <button onClick={frameAll} disabled={!nodes.length} title="Fit the whole scene">
          Frame all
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
            <button
              onClick={() => void editor.applyProposal()}
              disabled={!proposal.oracle.ok}
              title={proposal.oracle.ok ? "Apply as one undo step" : "The oracle check failed"}
            >
              Apply
            </button>
            {!proposal.oracle.ok && (
              <button onClick={() => void editor.applyProposal(true)} title="Apply despite the failed oracle check">
                Apply anyway
              </button>
            )}
            <button onClick={() => void editor.discardProposal()}>Discard</button>
          </div>
        )}
      </div>
    </div>
  );
}
