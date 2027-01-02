// What the left button does in the scene view while the Level tab is open:
// draw a piece, move or resize the selection, or a brush stroke. Everything
// shown during a drag is view state; the document changes through apply_batch,
// set_transforms and terrain_stroke, one undo step a drag.
import { useCallback, useRef, useState } from "react";
import { ed, newMergeKey } from "../api";
import { apply as xf, invert, type Mat4, type View } from "../math3d";
import type { DocNode, NodeId, Transform, Vec3, WireCmd } from "../protocol";
import type { Editor, Stroke } from "../useEditor";
import { Coalescer } from "../util";
import { alongAxis, drawCmds, handlesOf, pieceFromDrag, pieceLook, resized, snapTo, topmost, worldBox, type Handle, type Piece } from "./pieces";
import { hitTerrain, type Terrain } from "./terrain";
import { levelTool, type LevelState } from "./tools";

export interface TerrainItem {
  id: NodeId;
  t: Terrain;
}

/** View state of a drag, drawn over the document. */
export interface LevelOverlay {
  ghost: Piece | null;
  cursor: Vec3 | null; // draw tools: where a piece would start; brushes: the ground under the pointer
  target: NodeId; // brushes: the terrain under the pointer
  at: [number, number]; // pointer on the canvas
  tiles: { of: NodeId; map: ReadonlyMap<string, string> } | null; // heights of the stroke so far
}
const NOTHING: LevelOverlay = { ghost: null, cursor: null, target: 0, at: [0, 0], tiles: null };

type Moved = ReadonlyMap<NodeId, Transform>;

type LevelDrag =
  | { do: "draw"; from: Vec3; piece: Piece }
  | { do: "sculpt"; stroke: Stroke; ground: Terrain; sender: Coalescer<Stroke> }
  | {
      do: "move" | "resize";
      x: number;
      y: number;
      moved: boolean;
      hit: DocNode;
      roots: { n: DocNode; w: Vec3; inv: Mat4 | null }[];
      at: Vec3; // what snaps to the grid: the low corner of the piece's box, else the node
      handle: Handle | null;
      from: number; // resize: where on the axis the pointer took hold
      sender: Coalescer<Moved>;
      key: number;
    };

interface Scene {
  editor: Editor;
  level: LevelState | null;
  nodes: DocNode[];
  worlds: Map<NodeId, Mat4>;
  terrains: TerrainItem[]; // without the stroke's preview
  view: View;
  pick: (x: number, y: number) => DocNode | null;
  setMoved: (m: Moved | null) => void;
}

/** The node whose faces have handles: the only selected one, a piece, with the select tool. */
export function handleNode(level: LevelState | null, nodes: DocNode[], selection: NodeId[]): DocNode | null {
  if (!level || levelTool(level).drag.do !== "edit" || selection.length !== 1) return null;
  const n = nodes.find((q) => q.id === selection[0]);
  return n && pieceLook(n) ? n : null;
}

export function useLevelInput({ editor, level, nodes, worlds, terrains, view, pick, setMoved }: Scene) {
  const drag = useRef<LevelDrag | null>(null);
  const [overlay, setOverlay] = useState<LevelOverlay>(NOTHING);
  const selection = editor.snap?.selection ?? [];

  const onBase = (x: number, y: number, s: LevelState): Vec3 | null => {
    const g = view.ground(x, y, s.base);
    if (!g || Math.hypot(g[0], g[2]) > 1e5) return null; // near the horizon
    const step = s.snap ? s.grid : 0;
    return [snapTo(g[0], step), s.base, snapTo(g[2], step)];
  };
  const underBrush = (x: number, y: number): { id: NodeId; t: Terrain; p: Vec3 } | null => {
    const { from, dir } = view.ray(x, y);
    let best: { id: NodeId; t: Terrain; p: Vec3 } | null = null;
    let near = Infinity;
    for (const { id, t } of terrains) {
      const p = hitTerrain(t, from, dir);
      const d = p ? Math.hypot(p[0] - from[0], p[1] - from[1], p[2] - from[2]) : Infinity;
      if (p && d < near) {
        near = d;
        best = { id, t, p };
      }
    }
    return best;
  };

  const sendMoves = (label: string, key: number) =>
    new Coalescer((m: Moved) =>
      editor.setTransforms([...m].map(([target, t]): WireCmd => ({ op: "set_transform", target, ...t })), label, key),
    );

  const down = (x: number, y: number) => {
    if (!level) return;
    const tool = levelTool(level).drag;
    if (tool.do === "draw") {
      const from = onBase(x, y, level);
      if (!from) return;
      const piece = pieceFromDrag(tool.shape, from, from, level, false);
      drag.current = { do: "draw", from, piece };
      setOverlay({ ...NOTHING, ghost: piece, at: [x, y] });
      return;
    }
    if (tool.do === "sculpt") {
      const g = underBrush(x, y);
      if (!g) return;
      const stroke: Stroke = {
        target: g.id,
        brush: tool.brush,
        points: [[g.p[0], g.p[2]]],
        radius: level.radius,
        strength: tool.brush === "raise" || tool.brush === "lower" ? level.rise : level.blend,
      };
      const d: LevelDrag = {
        do: "sculpt",
        stroke,
        ground: g.t,
        sender: new Coalescer(async (s: Stroke) => {
          const r = await ed({ op: "terrain_stroke", ...s, preview: true }).catch(() => null);
          if (r && drag.current === d) setOverlay((o) => ({ ...o, tiles: { of: s.target, map: new Map(r.tiles.map((t) => [t.key, t.value])) } }));
        }),
      };
      drag.current = d;
      d.sender.push(stroke);
      setOverlay({ ...NOTHING, cursor: g.p, target: g.id, at: [x, y] });
      return;
    }
    const inverse = (n: DocNode) => {
      const m = n.parent ? worlds.get(n.parent) : undefined;
      return m ? invert(m) : null;
    };
    const held = handleNode(level, nodes, selection);
    if (held) {
      const m = worlds.get(held.id)!;
      let best: Handle | null = null;
      let near = 9; // pixels
      for (const h of handlesOf(m)) {
        const p = view.project(h.at);
        const d = p ? Math.hypot(p[0] - x, p[1] - y) : Infinity;
        if (d < near && alongAxis(view, h.at, h.dir, x, y) !== null) {
          near = d;
          best = h;
        }
      }
      if (best) {
        const key = newMergeKey();
        drag.current = {
          do: "resize", x, y, moved: false, hit: held, roots: [{ n: held, w: best.at, inv: inverse(held) }], at: best.at, handle: best,
          from: alongAxis(view, best.at, best.dir, x, y) ?? 0, sender: sendMoves("Resize", key), key,
        };
        return;
      }
    }
    const hit = pick(x, y);
    if (!hit) return;
    const roots = topmost(nodes, selection.includes(hit.id) ? selection : [hit.id]).map((n) => ({ n, w: xf(worlds.get(n.id)!, [0, 0, 0]), inv: inverse(n) }));
    const key = newMergeKey();
    drag.current = {
      do: "move", x, y, moved: false, hit, roots, handle: null, from: 0, key,
      at: pieceLook(hit) ? worldBox(worlds.get(hit.id)!).lo : xf(worlds.get(hit.id)!, [0, 0, 0]),
      sender: sendMoves(roots.length > 1 ? `Move ${roots.length} nodes` : "Move", key),
    };
  };

  const move = (x: number, y: number, shift: boolean) => {
    if (!level) return;
    const d = drag.current;
    const tool = levelTool(level).drag;
    if (!d) {
      if (tool.do === "draw") setOverlay({ ...NOTHING, cursor: onBase(x, y, level), at: [x, y] });
      else if (tool.do === "sculpt") {
        const g = underBrush(x, y);
        setOverlay((o) => ({ ...NOTHING, tiles: o.tiles, cursor: g?.p ?? null, target: g?.id ?? 0, at: [x, y] }));
      } else if (overlay !== NOTHING) setOverlay(NOTHING);
      return;
    }
    if (d.do === "draw") {
      const to = onBase(x, y, level);
      if (!to) return;
      d.piece = pieceFromDrag(d.piece.shape, d.from, to, level, shift);
      setOverlay({ ...NOTHING, ghost: d.piece, at: [x, y] });
      return;
    }
    if (d.do === "sculpt") {
      const { from, dir } = view.ray(x, y);
      const p = hitTerrain(d.ground, from, dir); // the ground as it was: the brush does not climb its own hill
      if (!p) return;
      const last = d.stroke.points[d.stroke.points.length - 1];
      if (Math.hypot(p[0] - last[0], p[2] - last[1]) > d.stroke.radius / 8) {
        d.stroke = { ...d.stroke, points: [...d.stroke.points, [p[0], p[2]]] };
        d.sender.push(d.stroke);
      }
      setOverlay((o) => ({ ...o, cursor: p, at: [x, y] }));
      return;
    }
    if (Math.abs(x - d.x) + Math.abs(y - d.y) > 3) d.moved = true;
    if (!d.moved) return;
    const out = new Map<NodeId, Transform>();
    if (d.handle) {
      const to = alongAxis(view, d.handle.at, d.handle.dir, x, y);
      if (to === null) return;
      const { n, inv } = d.roots[0];
      out.set(n.id, resized(n.transform, worlds0(d), inv, d.handle, to - d.from, level));
    } else {
      let by: Vec3;
      if (shift) {
        const a = alongAxis(view, d.at, [0, 1, 0], d.x, d.y);
        const b = alongAxis(view, d.at, [0, 1, 0], x, y);
        if (a === null || b === null) return; // seen from above
        by = [0, b - a, 0];
      } else {
        const a = view.ground(d.x, d.y, d.at[1]);
        const b = view.ground(x, y, d.at[1]);
        if (!a || !b || Math.hypot(b[0] - a[0], b[2] - a[2]) > 1e5) return;
        by = [b[0] - a[0], 0, b[2] - a[2]];
      }
      if (level.snap) by = by.map((v, k) => (v === 0 ? 0 : snapTo(d.at[k] + v, level.grid) - d.at[k])) as Vec3;
      for (const { n, w, inv } of d.roots) {
        const to: Vec3 = [w[0] + by[0], w[1] + by[1], w[2] + by[2]];
        out.set(n.id, { ...n.transform, pos: inv ? xf(inv, to) : to });
      }
    }
    setMoved(out);
    d.sender.push(out);
  };

  const start = useRef(new Map<NodeId, Mat4>());
  // the piece's matrix when the drag began (worlds already shows the drag)
  const worlds0 = (d: LevelDrag & { do: "move" | "resize" }) => start.current.get(d.hit.id) ?? worlds.get(d.hit.id)!;

  const up = async (shift: boolean) => {
    const d = drag.current;
    drag.current = null;
    if (!level) return;
    if (!d) {
      if (levelTool(level).drag.do === "edit" && !shift && selection.length) await editor.select([]);
      return;
    }
    if (d.do === "draw") {
      const r = await editor.applyBatch(drawCmds(editor.snap?.nodes ?? [], d.piece), `Draw ${d.piece.shape}`);
      setOverlay(NOTHING);
      if (r) await editor.select(r.created);
      return;
    }
    if (d.do === "sculpt") {
      await d.sender.flush();
      const r = await editor.terrainStroke(d.stroke, false);
      // the stroke's own tiles until the next snapshot brings them (settled)
      setOverlay((o) => ({ ...o, tiles: r ? { of: d.stroke.target, map: new Map(r.tiles.map((t) => [t.key, t.value])) } : null }));
      return;
    }
    if (!d.moved) {
      if (d.do === "resize") return;
      await editor.select(shift ? (selection.includes(d.hit.id) ? selection.filter((s) => s !== d.hit.id) : [...selection, d.hit.id]) : [d.hit.id]);
      return;
    }
    await d.sender.flush();
    await editor.commitMerge();
    setMoved(null);
    if (!selection.includes(d.hit.id)) await editor.select([d.hit.id]);
  };

  const begin = (x: number, y: number) => {
    start.current = new Map(worlds);
    down(x, y);
  };
  const cancel = useCallback(() => {
    const d = drag.current;
    if (d && d.do !== "draw" && d.do !== "sculpt") return; // already in the document: finish it, then undo
    drag.current = null;
    setOverlay(NOTHING);
  }, []);
  /** A new snapshot has the stroke's heights. */
  const settled = useCallback(() => {
    if (!drag.current) setOverlay((o) => (o.tiles ? { ...o, tiles: null } : o));
  }, []);
  const leave = useCallback(() => {
    if (!drag.current) setOverlay((o) => (o.cursor ? { ...o, cursor: null } : o));
  }, []);

  return { overlay, down: begin, move, up, cancel, settled, leave };
}
