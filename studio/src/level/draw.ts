// Draws blockout pieces and sculpted terrain on the scene view's canvas:
// filled, shaded faces painted from far to near (there is no depth buffer).
import { apply as xf, type Mat4, type View } from "../math3d.ts";
import type { Vec3 } from "../protocol.ts";
import { paintSort, visibleFaces, worldBox, type Handle, type Look } from "./pieces.ts";
import { groundAt, hitTerrain, type Terrain } from "./terrain.ts";

type RGB = [number, number, number];

const COLORS: Record<string, RGB> = {
  box: [124, 143, 214],
  wall: [148, 163, 184],
  floor: [100, 116, 139],
  ramp: [94, 176, 160],
  stairs: [201, 161, 92],
};

export interface PieceItem {
  look: Look;
  m: Mat4;
  selected?: boolean;
  /** Not in the document: this colour, see-through. */
  ghost?: RGB;
  /** Behind a hill: outline only. */
  hidden?: boolean;
}

const css = (c: RGB, light: number, alpha: number) => `rgba(${c.map((v) => Math.round(v * light)).join(",")},${alpha})`;

export function drawPieces(ctx: CanvasRenderingContext2D, view: View, items: PieceItem[]) {
  const order = paintSort(items.map((it) => worldBox(it.m)), view.eye);
  ctx.lineJoin = "round";
  for (const i of order) {
    const it = items[i];
    const color = it.ghost ?? COLORS[it.look.shape] ?? COLORS.box;
    ctx.strokeStyle = it.selected ? "#f472b6" : it.ghost ? css(it.ghost, 1, 0.9) : css(color, 0.35, it.hidden ? 0.5 : 1);
    ctx.lineWidth = it.selected ? 2 : 1;
    for (const f of visibleFaces(it.look, it.m, view)) {
      const pts = f.pts.map(view.project);
      if (pts.some((p) => !p)) continue; // reaches behind the camera
      ctx.beginPath();
      pts.forEach((p, k) => (k ? ctx.lineTo(p![0], p![1]) : ctx.moveTo(p![0], p![1])));
      ctx.closePath();
      if (!it.hidden) {
        ctx.fillStyle = css(color, f.light, it.ghost ? 0.35 : 1);
        ctx.fill();
      }
      ctx.stroke();
    }
  }
  ctx.lineWidth = 1;
}

/** True when hills hide the middle and every corner of a piece. */
export function hiddenByHills(terrains: Terrain[], view: View, m: Mat4): boolean {
  const { lo, hi } = worldBox(m);
  const points: Vec3[] = [[(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, (lo[2] + hi[2]) / 2]];
  for (let i = 0; i < 8; i++) points.push([i & 1 ? hi[0] : lo[0], i & 2 ? hi[1] : lo[1], i & 4 ? hi[2] : lo[2]]);
  const hilly = terrains.filter((t) => t.hi - t.lo > 0.01);
  if (!hilly.length) return false;
  return points.every((p) => {
    const s = view.project(p);
    if (!s) return true;
    const { from, dir } = view.ray(s[0], s[1]);
    const far = Math.hypot(p[0] - from[0], p[1] - from[1], p[2] - from[2]);
    return hilly.some((t) => {
      const g = hitTerrain(t, from, dir);
      return g !== null && Math.hypot(g[0] - from[0], g[1] - from[1], g[2] - from[2]) < far - 0.05;
    });
  });
}

const MAX_CELLS = 64; // a side: larger terrains draw every 2nd, 4th ... vertex

export function drawTerrain(ctx: CanvasRenderingContext2D, view: View, t: Terrain, selected: boolean) {
  const step = Math.max(1, Math.ceil((t.size - 1) / MAX_CELLS));
  const n = Math.ceil((t.size - 1) / step);
  const idx = (i: number) => Math.min(i * step, t.size - 1);
  const wx = (i: number) => t.x0 + idx(i) * t.spacing;
  const wz = (j: number) => t.z0 + idx(j) * t.spacing;
  const at = (i: number, j: number) => t.h[idx(j) * t.size + idx(i)];
  const pts: ([number, number, number] | null)[] = [];
  for (let j = 0; j <= n; j++) for (let i = 0; i <= n; i++) pts.push(view.project([wx(i), t.y + at(i, j), wz(j)]));
  const cells: { i: number; j: number; d: number }[] = [];
  for (let j = 0; j < n; j++) for (let i = 0; i < n; i++) cells.push({ i, j, d: (wx(i) - view.eye[0]) ** 2 + (wz(j) - view.eye[2]) ** 2 });
  cells.sort((a, b) => b.d - a.d);
  const span = Math.max(4, t.hi - t.lo);
  ctx.lineWidth = 1;
  ctx.lineJoin = "round";
  for (const { i, j } of cells) {
    const q = [pts[j * (n + 1) + i], pts[j * (n + 1) + i + 1], pts[(j + 1) * (n + 1) + i + 1], pts[(j + 1) * (n + 1) + i]];
    if (q.some((p) => !p)) continue;
    const h00 = at(i, j), h10 = at(i + 1, j), h11 = at(i + 1, j + 1), h01 = at(i, j + 1);
    const w = wx(i + 1) - wx(i) || t.spacing;
    const d = wz(j + 1) - wz(j) || t.spacing;
    // light from above, the west and the north
    const nx = -(h10 + h11 - h00 - h01) / 2 / w;
    const nz = -(h01 + h11 - h00 - h10) / 2 / d;
    const light = 0.45 + 0.65 * Math.max(0, (0.8 - 0.5 * nx - 0.33 * nz) / Math.hypot(nx, 1, nz));
    const up = ((h00 + h10 + h11 + h01) / 4) / span; // -1..1: colour follows the height
    const c: RGB = up >= 0 ? [72 + 88 * up, 112 + 26 * up, 78 + 40 * up] : [72 + 20 * up, 112 + 40 * up, 78 - 50 * up];
    ctx.fillStyle = ctx.strokeStyle = css(c, light, 1);
    ctx.beginPath();
    q.forEach((p, k) => (k ? ctx.lineTo(p![0], p![1]) : ctx.moveTo(p![0], p![1])));
    ctx.closePath();
    ctx.fill();
    ctx.stroke(); // closes the hairlines between neighbours
  }
  // the edge
  ctx.strokeStyle = selected ? "#f472b6" : "#4a6b52";
  ctx.beginPath();
  const edge: [number, number][] = [];
  for (let i = 0; i <= n; i++) edge.push([i, 0]);
  for (let j = 1; j <= n; j++) edge.push([n, j]);
  for (let i = n - 1; i >= 0; i--) edge.push([i, n]);
  for (let j = n - 1; j >= 0; j--) edge.push([0, j]);
  let pen = false;
  for (const [i, j] of edge) {
    const p = pts[j * (n + 1) + i];
    if (p && pen) ctx.lineTo(p[0], p[1]);
    else if (p) ctx.moveTo(p[0], p[1]);
    pen = !!p;
  }
  ctx.stroke();
}

/** The brush: its reach and, inside, where it works at half strength, lying on the ground. */
export function drawBrush(ctx: CanvasRenderingContext2D, view: View, t: Terrain, at: Vec3, radius: number) {
  for (const [r, alpha] of [[radius, 1], [radius / 2, 0.45]] as const) {
    ctx.strokeStyle = `rgba(250,204,21,${alpha})`;
    ctx.lineWidth = 2;
    ctx.beginPath();
    let pen = false;
    for (let k = 0; k <= 64; k++) {
      const a = (k / 64) * Math.PI * 2;
      const x = at[0] + Math.cos(a) * r;
      const z = at[2] + Math.sin(a) * r;
      const p = view.project([x, groundAt(t, x, z) ?? at[1], z]);
      if (p && pen) ctx.lineTo(p[0], p[1]);
      else if (p) ctx.moveTo(p[0], p[1]);
      pen = !!p;
    }
    ctx.stroke();
  }
  ctx.lineWidth = 1;
}

export function drawHandles(ctx: CanvasRenderingContext2D, view: View, handles: Handle[]) {
  ctx.lineWidth = 1;
  ctx.strokeStyle = "#0d0d18";
  for (const h of handles) {
    const p = view.project(h.at);
    if (!p) continue;
    ctx.fillStyle = ["#f87171", "#4ade80", "#60a5fa"][h.axis];
    ctx.beginPath();
    ctx.rect(p[0] - 5, p[1] - 5, 10, 10);
    ctx.fill();
    ctx.stroke();
  }
}

/** Text on a dark plate, right of (x, y). */
export function drawTag(ctx: CanvasRenderingContext2D, x: number, y: number, text: string) {
  const w = ctx.measureText(text).width;
  ctx.fillStyle = "rgba(13,13,24,0.85)";
  ctx.fillRect(x + 12, y - 24, w + 10, 18);
  ctx.fillStyle = "#fde68a";
  ctx.fillText(text, x + 17, y - 11);
}

/** Where a piece would start. */
export function drawPoint(ctx: CanvasRenderingContext2D, view: View, p: Vec3) {
  const s = view.project(p);
  if (!s) return;
  ctx.strokeStyle = "#fde68a";
  ctx.beginPath();
  ctx.arc(s[0], s[1], 5, 0, Math.PI * 2);
  ctx.stroke();
}

export const sizeOf = (m: Mat4): Vec3 => {
  const o = xf(m, [0, 0, 0]);
  return [0, 1, 2].map((k) => {
    const p: Vec3 = [0, 0, 0];
    p[k] = 1;
    const q = xf(m, p);
    return Math.hypot(q[0] - o[0], q[1] - o[1], q[2] - o[2]);
  }) as Vec3;
};
