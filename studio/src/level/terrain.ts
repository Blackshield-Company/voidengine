// Sculpted terrain in the scene view: reads the height tiles of a terrain node
// and finds the ground under the pointer. The brushes themselves run in the
// document server (src/core/editor_terrain.odin); this only shows the result.
import type { DocNode, Vec3 } from "../protocol.ts";

export const TERRAIN_TILE = 32;

export interface Terrain {
  size: number; // vertices a side
  spacing: number;
  x0: number; // world position of vertex (0, 0)
  y: number;
  z0: number;
  h: Float32Array; // relative to y
  lo: number; // lowest and highest of h
  hi: number;
}

const cache = new Map<string, Float32Array | null>();

/** 32 x 32 little-endian floats; null when damaged (drawn flat, as the engine reads it). */
function decodeTile(text: string): Float32Array | null {
  const hit = cache.get(text);
  if (hit !== undefined) return hit;
  let out: Float32Array | null = null;
  try {
    const raw = atob(text);
    if (raw.length === TERRAIN_TILE * TERRAIN_TILE * 4) {
      const v = new DataView(new ArrayBuffer(raw.length));
      for (let i = 0; i < raw.length; i++) v.setUint8(i, raw.charCodeAt(i));
      out = new Float32Array(raw.length / 4);
      for (let i = 0; i < out.length; i++) out[i] = v.getFloat32(i * 4, true);
      if (out.some((x) => !(Math.abs(x) <= 4096))) out = null;
    }
  } catch {
    /* not base64: damaged */
  }
  if (cache.size > 400) cache.clear();
  cache.set(text, out);
  return out;
}

export const isTerrain = (n: DocNode) => n.props.some((p) => p.key === "@terrain" && p.value === true);

/** The terrain of a node standing at `pos`, with a stroke's preview tiles over the saved ones. */
export function readTerrain(n: DocNode, pos: Vec3, preview?: ReadonlyMap<string, string>): Terrain {
  const num = (key: string, d: number, lo: number, hi: number) => {
    const p = n.props.find((q) => q.key === key);
    return p && (p.type === "int" || p.type === "float") ? Math.max(lo, Math.min(hi, p.value)) : d;
  };
  const quads = Math.trunc(num("terrain.quads", 64, 8, 256));
  const spacing = num("terrain.spacing", 1, 0.25, 16);
  const half = Math.trunc(quads / 2);
  const size = quads + 1;
  const h = new Float32Array(size * size);
  const tiles = new Map<string, string>();
  for (const p of n.props) if (p.type === "string" && p.key.startsWith("terrain.h_")) tiles.set(p.key, p.value);
  preview?.forEach((v, k) => tiles.set(k, v));
  for (const [key, text] of tiles) {
    const at = /^terrain\.h_(-?\d+)_(-?\d+)$/.exec(key);
    const v = at && decodeTile(text);
    if (!at || !v) continue;
    const i0 = Number(at[1]) * TERRAIN_TILE + half;
    const j0 = Number(at[2]) * TERRAIN_TILE + half;
    for (let z = 0; z < TERRAIN_TILE; z++) {
      const j = j0 + z;
      if (j < 0 || j >= size) continue;
      for (let x = 0; x < TERRAIN_TILE; x++) {
        const i = i0 + x;
        if (i >= 0 && i < size) h[j * size + i] = v[z * TERRAIN_TILE + x];
      }
    }
  }
  let lo = Infinity;
  let hi = -Infinity;
  for (const v of h) {
    if (v < lo) lo = v;
    if (v > hi) hi = v;
  }
  return { size, spacing, lo, hi, x0: pos[0] - half * spacing, y: pos[1], z0: pos[2] - half * spacing, h };
}

/** Ground height at world (x, z), null beyond the edge. */
export function groundAt(t: Terrain, x: number, z: number): number | null {
  const u = (x - t.x0) / t.spacing;
  const v = (z - t.z0) / t.spacing;
  if (u < 0 || v < 0 || u > t.size - 1 || v > t.size - 1) return null;
  const i = Math.min(Math.floor(u), t.size - 2);
  const j = Math.min(Math.floor(v), t.size - 2);
  const fx = u - i;
  const fz = v - j;
  const k = j * t.size + i;
  const near = t.h[k] * (1 - fx) + t.h[k + 1] * fx;
  const far = t.h[k + t.size] * (1 - fx) + t.h[k + t.size + 1] * fx;
  return t.y + near * (1 - fz) + far * fz;
}

/** Where a line of sight meets the ground. */
export function hitTerrain(t: Terrain, from: Vec3, dir: Vec3): Vec3 | null {
  // the stretch of the ray inside the terrain's box
  const w = (t.size - 1) * t.spacing;
  const min = [t.x0, t.y + t.lo - 0.01, t.z0];
  const max = [t.x0 + w, t.y + t.hi + 0.01, t.z0 + w];
  let a = 0;
  let b = Infinity;
  for (let k = 0; k < 3; k++) {
    if (Math.abs(dir[k]) < 1e-12) {
      if (from[k] < min[k] || from[k] > max[k]) return null;
      continue;
    }
    const p = (min[k] - from[k]) / dir[k];
    const q = (max[k] - from[k]) / dir[k];
    a = Math.max(a, Math.min(p, q));
    b = Math.min(b, Math.max(p, q));
  }
  if (a > b) return null;
  const at = (d: number): Vec3 => [from[0] + dir[0] * d, from[1] + dir[1] * d, from[2] + dir[2] * d];
  const above = (d: number) => {
    const p = at(d);
    const x = Math.max(min[0], Math.min(max[0], p[0]));
    const z = Math.max(min[2], Math.min(max[2], p[2]));
    return p[1] - (groundAt(t, x, z) ?? t.y);
  };
  const flat = Math.hypot(dir[0], dir[2]);
  const steps = Math.min(2000, Math.max(1, Math.ceil(((b - a) * flat) / (t.spacing / 2))));
  let prev = a;
  if (above(a) < 0) return null; // from below
  for (let i = 1; i <= steps; i++) {
    const d = a + ((b - a) * i) / steps;
    if (above(d) <= 0) {
      let near = prev;
      let far = d;
      for (let k = 0; k < 20; k++) {
        const mid = (near + far) / 2;
        if (above(mid) > 0) near = mid;
        else far = mid;
      }
      return at(far);
    }
    prev = d;
  }
  return null;
}
