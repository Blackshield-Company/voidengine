// Blockout pieces in the scene view: what a drag draws, their faces, painting
// order, picking, resize handles and copies. No React and no document state;
// everything ends up as wire commands. A piece is a unit shape centred on its
// node, so the node's scale is its size in metres (src/core/editor_level.odin).
import { apply as xf, invert, type Mat4, type View } from "../math3d.ts";
import { propWire, type DocNode, type NodeId, type Transform, type Vec3, type WireCmd } from "../protocol.ts";
import type { LevelState, Shape } from "./tools.ts";

export interface Look {
  shape: string;
  steps: number;
}

export function pieceLook(n: DocNode): Look | null {
  if (!n.props.some((p) => p.key === "@blockout" && p.value === true)) return null;
  const shape = n.props.find((p) => p.key === "blockout.shape");
  const steps = n.props.find((p) => p.key === "blockout.steps");
  return { shape: shape?.type === "string" ? shape.value : "box", steps: steps?.type === "int" ? steps.value : 8 };
}

export const UNIT_BOX: [Vec3, Vec3] = [[-0.5, -0.5, -0.5], [0.5, 0.5, 0.5]];

// ---- faces ---------------------------------------------------------------

/** A face: corners counter-clockwise seen from outside. */
export type Face = Vec3[];

const a = -0.5;
const b = 0.5;
const BOX: Face[] = [
  [[a, b, b], [b, b, b], [b, b, a], [a, b, a]], // top
  [[a, a, a], [b, a, a], [b, a, b], [a, a, b]], // bottom
  [[a, a, b], [b, a, b], [b, b, b], [a, b, b]], // +z
  [[b, a, a], [a, a, a], [a, b, a], [b, b, a]], // -z
  [[b, a, b], [b, a, a], [b, b, a], [b, b, b]], // +x
  [[a, a, a], [a, a, b], [a, b, b], [a, b, a]], // -x
];
const RAMP: Face[] = [
  [[a, a, b], [b, a, b], [b, b, a], [a, b, a]], // slope, climbing towards -z
  BOX[1],
  BOX[3],
  [[b, a, b], [b, a, a], [b, b, a]],
  [[a, a, a], [a, a, b], [a, b, a]],
];
const stairCache = new Map<number, Face[]>();

function stairs(steps: number): Face[] {
  const n = Math.max(2, Math.min(64, Math.trunc(steps) || 8));
  const hit = stairCache.get(n);
  if (hit) return hit;
  const faces: Face[] = [BOX[1], BOX[3]];
  const right: Vec3[] = [[b, a, a]]; // the stepped side at +x, from the back bottom corner round the top
  for (let i = n - 1; i >= 0; i--) {
    const y0 = a + i / n;
    const y1 = a + (i + 1) / n;
    const z0 = b - i / n; // front of step i
    const z1 = b - (i + 1) / n;
    faces.push([[a, y0, z0], [b, y0, z0], [b, y1, z0], [a, y1, z0]], [[a, y1, z0], [b, y1, z0], [b, y1, z1], [a, y1, z1]]);
    right.push([b, y1, z1], [b, y1, z0]);
  }
  right.push([b, a, b]);
  faces.push(right, right.map(([, y, z]) => [a, y, z] as Vec3).reverse());
  stairCache.set(n, faces);
  return faces;
}

export function facesOf(l: Look): Face[] {
  return l.shape === "ramp" ? RAMP : l.shape === "stairs" ? stairs(l.steps) : BOX;
}

const sub = (p: Vec3, q: Vec3): Vec3 => [p[0] - q[0], p[1] - q[1], p[2] - q[2]];
const dot = (p: Vec3, q: Vec3) => p[0] * q[0] + p[1] * q[1] + p[2] * q[2];

/** Outward unit normal of a face (its first three corners). */
export function faceNormal(f: Vec3[]): Vec3 {
  const u = sub(f[1], f[0]);
  const v = sub(f[2], f[0]);
  const n: Vec3 = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]];
  const l = Math.hypot(n[0], n[1], n[2]) || 1;
  return [n[0] / l, n[1] / l, n[2] / l];
}

/** The faces of a piece that the view can see, in world space, far ones first. */
export function visibleFaces(l: Look, m: Mat4, view: View): { pts: Vec3[]; light: number }[] {
  const out: { pts: Vec3[]; light: number; d: number }[] = [];
  for (const f of facesOf(l)) {
    const pts = f.map((p) => xf(m, p));
    const n = faceNormal(pts);
    const to = sub(view.eye, pts[0]);
    if (dot(n, to) <= 0) continue;
    const c = pts.reduce((s, p) => [s[0] + p[0] / pts.length, s[1] + p[1] / pts.length, s[2] + p[2] / pts.length] as Vec3, [0, 0, 0] as Vec3);
    const e = sub(view.eye, c);
    out.push({ pts, light: 0.45 + 0.4 * Math.max(0, n[1]) + 0.15 * Math.abs(n[0]), d: dot(e, e) });
  }
  return out.sort((p, q) => q.d - p.d);
}

export interface Box {
  lo: Vec3;
  hi: Vec3;
}

export function worldBox(m: Mat4): Box {
  const lo: Vec3 = [Infinity, Infinity, Infinity];
  const hi: Vec3 = [-Infinity, -Infinity, -Infinity];
  for (let i = 0; i < 8; i++) {
    const p = xf(m, [i & 1 ? b : a, i & 2 ? b : a, i & 4 ? b : a]);
    for (let k = 0; k < 3; k++) {
      lo[k] = Math.min(lo[k], p[k]);
      hi[k] = Math.max(hi[k], p[k]);
    }
  }
  return { lo, hi };
}

/** -1: p is painted before q (it cannot hide it), 1: after, 0: either way. */
function paintOrder(p: Box, q: Box, eye: Vec3): number {
  const E = 1e-3;
  for (let k = 0; k < 3; k++) {
    const pBelow = p.hi[k] <= q.lo[k] + E;
    const qBelow = q.hi[k] <= p.lo[k] + E;
    if (!pBelow && !qBelow) continue;
    // a plane lies between them: the one on the eye's side can hide the other
    const plane = pBelow ? (p.hi[k] + q.lo[k]) / 2 : (q.hi[k] + p.lo[k]) / 2;
    if (Math.abs(eye[k] - plane) < E) return 0;
    return eye[k] > plane === pBelow ? -1 : 1;
  }
  return 0;
}

/** Indices of the boxes in painting order (sorting by distance alone paints a wide floor over what stands on it). */
export function paintSort(boxes: Box[], eye: Vec3): number[] {
  const n = boxes.length;
  const dist = boxes.map((q) => Math.hypot(...[0, 1, 2].map((k) => (q.lo[k] + q.hi[k]) / 2 - eye[k])));
  const far = Array.from(boxes.keys()).sort((i, j) => dist[j] - dist[i]);
  if (n > 500) return far;
  const after: number[][] = boxes.map(() => []);
  const waits = new Array<number>(n).fill(0);
  for (let i = 0; i < n; i++)
    for (let j = i + 1; j < n; j++) {
      const o = paintOrder(boxes[i], boxes[j], eye);
      if (o < 0) {
        after[i].push(j);
        waits[j]++;
      } else if (o > 0) {
        after[j].push(i);
        waits[i]++;
      }
    }
  const out: number[] = [];
  const done = new Array<boolean>(n).fill(false);
  while (out.length < n) {
    // the farthest that waits for nothing; in a ring of pieces simply the farthest
    const i = far.find((q) => !done[q] && waits[q] <= 0) ?? far.find((q) => !done[q])!;
    done[i] = true;
    out.push(i);
    for (const j of after[i]) waits[j]--;
  }
  return out;
}

/** Distance along the ray to a piece's box, null when it misses. */
export function hitPiece(m: Mat4, from: Vec3, dir: Vec3): number | null {
  const inv = invert(m);
  if (!inv) return null;
  const o = xf(inv, from);
  const e = xf(inv, [from[0] + dir[0], from[1] + dir[1], from[2] + dir[2]]);
  let t0 = 0;
  let t1 = Infinity;
  for (let k = 0; k < 3; k++) {
    const d = e[k] - o[k];
    if (Math.abs(d) < 1e-12) {
      if (o[k] < a || o[k] > b) return null;
      continue;
    }
    const u = (a - o[k]) / d;
    const v = (b - o[k]) / d;
    t0 = Math.max(t0, Math.min(u, v));
    t1 = Math.min(t1, Math.max(u, v));
  }
  return t0 <= t1 ? t0 : null;
}

// ---- drawing ---------------------------------------------------------------

export const snapTo = (v: number, step: number) => (step > 0 ? Math.round(v / step) * step : v);

const NAMES: Record<Shape, string> = { box: "Box", wall: "Wall", floor: "Floor", ramp: "Ramp", stairs: "Stairs" };

export interface Piece extends Look {
  shape: Shape;
  t: Transform;
}

/** The piece a drag from p to q draws; a click gives a 2 m one. */
export function pieceFromDrag(shape: Shape, p: Vec3, q: Vec3, s: LevelState, freeAngle: boolean): Piece {
  const h = Math.max(0.05, s.height[shape]);
  const least = s.snap ? s.grid : 0.1;
  let dx = q[0] - p[0];
  let dz = q[2] - p[2];
  if (Math.hypot(dx, dz) < 1e-6) {
    dx = shape === "ramp" || shape === "stairs" ? 0 : 2;
    dz = shape === "wall" ? 0 : -2;
    if (shape === "ramp" || shape === "stairs") dz = -3;
  }
  const steps = Math.max(2, Math.min(64, Math.round(h / 0.25)));
  const y = shape === "floor" ? s.base - h / 2 : s.base + h / 2;
  if (shape === "wall") {
    if (!freeAngle) {
      if (Math.abs(dx) >= Math.abs(dz)) dz = 0;
      else dx = 0;
    }
    const yaw = (Math.atan2(-dz, dx) * 180) / Math.PI;
    return { shape, steps, t: { pos: [p[0] + dx / 2, y, p[2] + dz / 2], rot_deg: [0, yaw === 180 ? 0 : yaw, 0], scale: [Math.max(least, Math.hypot(dx, dz)), h, s.thickness] } };
  }
  if (shape === "ramp" || shape === "stairs") {
    // climbs along the longer side of the drag, away from where it began (local -z)
    const alongX = Math.abs(dx) > Math.abs(dz);
    const yaw = alongX ? (dx > 0 ? -90 : 90) : dz > 0 ? 180 : 0;
    const run = Math.max(least, Math.abs(alongX ? dx : dz));
    const side = alongX ? dz : dx;
    const width = Math.abs(side) < 1e-6 ? 2 : Math.max(least, Math.abs(side)); // a straight drag: 2 m wide, on its line
    return { shape, steps, t: { pos: [p[0] + dx / 2, y, p[2] + dz / 2], rot_deg: [0, yaw, 0], scale: [width, h, run] } };
  }
  const grow = (d: number) => (Math.abs(d) < least ? (d < 0 ? -least : least) : d);
  dx = grow(dx);
  dz = grow(dz);
  return { shape, steps, t: { pos: [p[0] + dx / 2, y, p[2] + dz / 2], rot_deg: [0, 0, 0], scale: [Math.abs(dx), h, Math.abs(dz)] } };
}

/** "Box 4": one more than the highest there is. */
export function nextName(nodes: DocNode[], base: string): string {
  let top = 0;
  for (const n of nodes) if (n.name.startsWith(`${base} `)) top = Math.max(top, Number(n.name.slice(base.length + 1)) || 0);
  return `${base} ${Math.trunc(top) + 1}`;
}

export function drawCmds(nodes: DocNode[], p: Piece): WireCmd[] {
  return [
    { op: "create_node", parent: 0, name: nextName(nodes, NAMES[p.shape]), ...p.t },
    { op: "set_prop", target: -1, key: "@blockout", vtype: "bool", b: true },
    { op: "set_prop", target: -1, key: "blockout.shape", vtype: "string", s: p.shape },
    { op: "set_prop", target: -1, key: "blockout.steps", vtype: "int", i: p.steps },
  ];
}

// ---- selections --------------------------------------------------------------

/** The selected nodes that have no selected ancestor (children follow their parent anyway). */
export function topmost(nodes: DocNode[], ids: Iterable<NodeId>): DocNode[] {
  const sel = new Set(ids);
  const byId = new Map(nodes.map((n) => [n.id, n]));
  return nodes.filter((n) => {
    if (!sel.has(n.id)) return false;
    for (let p = n.parent, guard = 0; p && guard <= nodes.length; p = byId.get(p)?.parent ?? 0, guard++) if (sel.has(p)) return false;
    return true;
  });
}

/** Copies of `roots` with everything below them, moved by `offset` (in their parents' space). `made`: which created nodes are the copies of the roots. */
export function duplicateCmds(nodes: DocNode[], roots: DocNode[], offset: Vec3): { cmds: WireCmd[]; made: number[] } {
  const kids = new Map<NodeId, DocNode[]>();
  for (const n of nodes) kids.set(n.parent, [...(kids.get(n.parent) ?? []), n]);
  const cmds: WireCmd[] = [];
  const made: number[] = [];
  const named = [...nodes];
  let count = 0;
  const copy = (n: DocNode, parent: number, root: boolean) => {
    const ref = -++count;
    const [x, y, z] = n.transform.pos;
    let name = n.name;
    if (root) {
      made.push(count - 1);
      const numbered = /^(.*) \d+$/.exec(n.name); // "Box 2" makes "Box 3", or the next free one
      if (numbered) named.push({ ...n, name: (name = nextName(named, numbered[1])) });
    }
    cmds.push({ op: "create_node", parent, name, ...n.transform, ...(root ? { pos: [x + offset[0], y + offset[1], z + offset[2]] as Vec3 } : {}) });
    for (const p of n.props) cmds.push({ op: "set_prop", target: ref, key: p.key, ...propWire(p) });
    for (const k of kids.get(n.id) ?? []) copy(k, ref, false);
  };
  for (const r of roots) copy(r, r.parent, true);
  return { cmds, made };
}

// ---- handles ---------------------------------------------------------------

export interface Handle {
  axis: 0 | 1 | 2;
  sign: 1 | -1;
  at: Vec3; // world
  dir: Vec3; // world, outward, unit
}

export function handlesOf(m: Mat4): Handle[] {
  const out: Handle[] = [];
  for (const axis of [0, 1, 2] as const)
    for (const sign of [1, -1] as const) {
      const p: Vec3 = [0, 0, 0];
      p[axis] = sign * 0.5;
      const d: Vec3 = [m[axis * 4] * sign, m[axis * 4 + 1] * sign, m[axis * 4 + 2] * sign];
      const l = Math.hypot(d[0], d[1], d[2]) || 1;
      out.push({ axis, sign, at: xf(m, p), dir: [d[0] / l, d[1] / l, d[2] / l] });
    }
  return out;
}

/** Metres from `at` along `dir` to the point of that line nearest to the pointer on screen; null when the line points at the viewer. */
export function alongAxis(view: View, at: Vec3, dir: Vec3, sx: number, sy: number): number | null {
  const point = (t: number): Vec3 => [at[0] + dir[0] * t, at[1] + dir[1] * t, at[2] + dir[2] * t];
  let t = 0;
  for (let i = 0; i < 12; i++) {
    const p = view.project(point(t));
    const q = view.project(point(t + 0.01));
    if (!p || !q) return null;
    const ux = (q[0] - p[0]) / 0.01;
    const uy = (q[1] - p[1]) / 0.01;
    const l2 = ux * ux + uy * uy;
    if (l2 < 4) return null; // under 2 pixels a metre along this axis
    const step = ((sx - p[0]) * ux + (sy - p[1]) * uy) / l2;
    t += Math.max(-50, Math.min(50, step));
    if (Math.abs(step) < 1e-4) break;
  }
  return Number.isFinite(t) ? t : null;
}

/** The transform after a handle was pulled `by` metres outward: the opposite face stays where it is. */
export function resized(t: Transform, m: Mat4, parentInv: Mat4 | null, hd: Handle, by: number, s: LevelState): Transform {
  const k = hd.axis;
  const world = Math.hypot(m[k * 4], m[k * 4 + 1], m[k * 4 + 2]) || 1; // size in the world now
  const least = s.snap ? s.grid : 0.1;
  let size = world + by;
  if (s.snap) size = snapTo(size, s.grid);
  size = Math.max(least, size);
  const shift = (hd.sign * (size - world)) / 2;
  const c: Vec3 = [m[12] + hd.dir[0] * hd.sign * shift, m[13] + hd.dir[1] * hd.sign * shift, m[14] + hd.dir[2] * hd.sign * shift];
  const scale: Vec3 = [...t.scale];
  scale[k] = t.scale[k] * (size / world);
  return { ...t, pos: parentInv ? xf(parentInv, c) : c, scale };
}

/** Copies of the selection beside it (along +X, as far as it is wide). */
export function duplicateBeside(nodes: DocNode[], worlds: Map<NodeId, Mat4>, ids: Iterable<NodeId>, grid: number): { cmds: WireCmd[]; made: number[]; count: number } {
  const roots = topmost(nodes, ids);
  let lo = Infinity;
  let hi = -Infinity;
  for (const r of roots) {
    const m = worlds.get(r.id);
    if (!m || !pieceLook(r)) continue;
    const box = worldBox(m);
    lo = Math.min(lo, box.lo[0]);
    hi = Math.max(hi, box.hi[0]);
  }
  const by = hi > lo ? (grid > 0 ? Math.max(grid, Math.ceil((hi - lo) / grid - 1e-6) * grid) : hi - lo) : 1;
  return { ...duplicateCmds(nodes, roots, [by, 0, 0]), count: roots.length };
}

/** A flat terrain of size x size metres, its middle at the origin. */
export function terrainCmds(nodes: DocNode[], size: number, spacing: number, base: number): WireCmd[] {
  return [
    { op: "create_node", parent: 0, name: nodes.some((n) => n.name === "Terrain") ? nextName(nodes, "Terrain") : "Terrain", pos: [0, base, 0], rot_deg: [0, 0, 0], scale: [1, 1, 1] },
    { op: "set_prop", target: -1, key: "@terrain", vtype: "bool", b: true },
    { op: "set_prop", target: -1, key: "terrain.quads", vtype: "int", i: Math.max(8, Math.min(256, Math.round(size / spacing))) },
    { op: "set_prop", target: -1, key: "terrain.spacing", vtype: "float", f: spacing },
  ];
}
