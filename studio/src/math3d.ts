// Small 3D helpers for the scene view (column-major 4x4, Y up).
// Rotation convention for the editor view: R = Ry(yaw) * Rx(pitch) * Rz(roll)
// with rot_deg = [pitch, yaw, roll] in degrees.
import type { DocNode, NodeId, Transform, Vec3 } from "./protocol";

export type Mat4 = Float64Array;

export function identity(): Mat4 {
  const m = new Float64Array(16);
  m[0] = m[5] = m[10] = m[15] = 1;
  return m;
}

export function mul(a: Mat4, b: Mat4): Mat4 {
  const o = new Float64Array(16);
  for (let c = 0; c < 4; c++)
    for (let r = 0; r < 4; r++) {
      let s = 0;
      for (let k = 0; k < 4; k++) s += a[k * 4 + r] * b[c * 4 + k];
      o[c * 4 + r] = s;
    }
  return o;
}

export function compose(t: Transform): Mat4 {
  const [px, py, pz] = t.pos;
  const [rx, ry, rz] = t.rot_deg.map((d) => (d * Math.PI) / 180);
  const [sx, sy, sz] = t.scale;
  const cx = Math.cos(rx), snx = Math.sin(rx);
  const cy = Math.cos(ry), sny = Math.sin(ry);
  const cz = Math.cos(rz), snz = Math.sin(rz);
  // R = Ry * Rx * Rz
  const r00 = cy * cz + sny * snx * snz, r01 = -cy * snz + sny * snx * cz, r02 = sny * cx;
  const r10 = cx * snz, r11 = cx * cz, r12 = -snx;
  const r20 = -sny * cz + cy * snx * snz, r21 = sny * snz + cy * snx * cz, r22 = cy * cx;
  const m = new Float64Array(16);
  m[0] = r00 * sx; m[1] = r10 * sx; m[2] = r20 * sx;
  m[4] = r01 * sy; m[5] = r11 * sy; m[6] = r21 * sy;
  m[8] = r02 * sz; m[9] = r12 * sz; m[10] = r22 * sz;
  m[12] = px; m[13] = py; m[14] = pz; m[15] = 1;
  return m;
}

export function invert(m: Mat4): Mat4 | null {
  const inv = new Float64Array(16);
  inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
  inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
  inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
  inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
  inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
  inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
  inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
  inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
  inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
  inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
  inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
  inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
  inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
  inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
  inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
  inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
  const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
  if (Math.abs(det) < 1e-12) return null;
  for (let i = 0; i < 16; i++) inv[i] /= det;
  return inv;
}

export function apply(m: Mat4, p: Vec3): Vec3 {
  const w = m[3] * p[0] + m[7] * p[1] + m[11] * p[2] + m[15] || 1;
  return [
    (m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12]) / w,
    (m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13]) / w,
    (m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14]) / w,
  ];
}

/** World matrix of every node (parent chain composed; cycles cannot occur, the server refuses them). */
export function worldMatrices(nodes: DocNode[], override?: ReadonlyMap<NodeId, Transform>): Map<NodeId, Mat4> {
  const byId = new Map(nodes.map((n) => [n.id, n]));
  const out = new Map<NodeId, Mat4>();
  const get = (id: NodeId, depth: number): Mat4 => {
    const cached = out.get(id);
    if (cached) return cached;
    const n = byId.get(id);
    if (!n || depth > nodes.length) return identity();
    const local = compose(override?.get(id) ?? n.transform);
    const m = n.parent ? mul(get(n.parent, depth + 1), local) : local;
    out.set(id, m);
    return m;
  };
  for (const n of nodes) get(n.id, 0);
  return out;
}

export interface Camera {
  mode: "top" | "persp";
  target: Vec3; // look-at / pan centre
  yaw: number; // degrees, persp
  pitch: number; // degrees, persp
  distance: number; // persp
  zoom: number; // pixels per metre, top
}

export interface View {
  /** World point to screen [x, y, depth]; null when behind the camera. */
  project: (p: Vec3) => [number, number, number] | null;
  /** Point on the horizontal plane y = planeY under screen (sx, sy). */
  ground: (sx: number, sy: number, planeY: number) => Vec3 | null;
  /** The line of sight under screen (sx, sy); dir is a unit vector. */
  ray: (sx: number, sy: number) => { from: Vec3; dir: Vec3 };
  /** Where the view looks from (top view: far above). */
  eye: Vec3;
}

const TOP_Y = 10000; // the top view's rays start here

export function makeView(cam: Camera, w: number, h: number): View {
  if (cam.mode === "top") {
    // looking down -Y; screen x = +X, screen y = +Z
    return {
      project: (p) => [(p[0] - cam.target[0]) * cam.zoom + w / 2, (p[2] - cam.target[2]) * cam.zoom + h / 2, -p[1]],
      ground: (sx, sy, planeY) => [(sx - w / 2) / cam.zoom + cam.target[0], planeY, (sy - h / 2) / cam.zoom + cam.target[2]],
      ray: (sx, sy) => ({ from: [(sx - w / 2) / cam.zoom + cam.target[0], TOP_Y, (sy - h / 2) / cam.zoom + cam.target[2]], dir: [0, -1, 0] }),
      eye: [cam.target[0], TOP_Y * 1000, cam.target[2]],
    };
  }
  const yaw = (cam.yaw * Math.PI) / 180;
  const pitch = (cam.pitch * Math.PI) / 180;
  const dir: Vec3 = [Math.cos(pitch) * Math.sin(yaw), Math.sin(pitch), Math.cos(pitch) * Math.cos(yaw)];
  const eye: Vec3 = [cam.target[0] + dir[0] * cam.distance, cam.target[1] + dir[1] * cam.distance, cam.target[2] + dir[2] * cam.distance];
  // camera basis: forward f (eye -> target), right r, up u
  const f: Vec3 = [-dir[0], -dir[1], -dir[2]];
  let r: Vec3 = [f[2], 0, -f[0]]; // f x up(0,1,0) = (-f.z, 0, f.x) negated for right-handed screen
  const rl = Math.hypot(r[0], r[2]) || 1;
  r = [-r[0] / rl, 0, -r[2] / rl];
  const u: Vec3 = [r[1] * f[2] - r[2] * f[1], r[2] * f[0] - r[0] * f[2], r[0] * f[1] - r[1] * f[0]];
  const focal = h / 2 / Math.tan((55 * Math.PI) / 360);
  const dot = (a: Vec3, b: Vec3) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
  return {
    project: (p) => {
      const d: Vec3 = [p[0] - eye[0], p[1] - eye[1], p[2] - eye[2]];
      const z = dot(d, f);
      if (z < 0.05) return null;
      return [w / 2 + (dot(d, r) / z) * focal, h / 2 - (dot(d, u) / z) * focal, z];
    },
    ground: (sx, sy, planeY) => {
      const x = (sx - w / 2) / focal;
      const y = -(sy - h / 2) / focal;
      const ray: Vec3 = [f[0] + r[0] * x + u[0] * y, f[1] + r[1] * x + u[1] * y, f[2] + r[2] * x + u[2] * y];
      if (Math.abs(ray[1]) < 1e-6) return null;
      const t = (planeY - eye[1]) / ray[1];
      if (t <= 0) return null;
      return [eye[0] + ray[0] * t, planeY, eye[2] + ray[2] * t];
    },
    ray: (sx, sy) => {
      const x = (sx - w / 2) / focal;
      const y = -(sy - h / 2) / focal;
      const d: Vec3 = [f[0] + r[0] * x + u[0] * y, f[1] + r[1] * x + u[1] * y, f[2] + r[2] * x + u[2] * y];
      const l = Math.hypot(d[0], d[1], d[2]);
      return { from: eye, dir: [d[0] / l, d[1] / l, d[2] / l] };
    },
    eye,
  };
}
