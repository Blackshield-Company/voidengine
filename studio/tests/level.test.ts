// Level tab geometry: node --test tests/ (no browser, no server, no packages).
import assert from "node:assert/strict";
import { test } from "node:test";
import { apply, compose, invert, makeView, worldMatrices } from "../src/math3d.ts";
import type { DocNode, PropValue, Transform, Vec3 } from "../src/protocol.ts";
import { alongAxis, drawCmds, duplicateBeside, facesOf, faceNormal, handlesOf, hitPiece, paintSort, pieceFromDrag, resized, topmost, worldBox } from "../src/level/pieces.ts";
import { groundAt, hitTerrain, readTerrain } from "../src/level/terrain.ts";
import { LEVEL_START, LEVEL_TOOLS } from "../src/level/tools.ts";

const near = (a: number, b: number, eps = 1e-6) => assert.ok(Math.abs(a - b) <= eps, `${a} is not ${b}`);
const nearV = (a: Vec3, b: Vec3, eps = 1e-6) => a.forEach((v, k) => near(v, b[k], eps));
const T = (pos: Vec3, scale: Vec3 = [1, 1, 1], yaw = 0): Transform => ({ pos, rot_deg: [0, yaw, 0], scale });
const node = (id: number, parent: number, t: Transform, props: { key: string; type: string; value: unknown }[] = []): DocNode =>
  ({ id, parent, name: `N${id}`, transform: t, props: props as unknown as DocNode["props"] }) as DocNode;
const PIECE = [{ key: "@blockout", type: "bool", value: true } as unknown as PropValue & { key: string; type: string; value: unknown }];

test("every tool has its own id and shortcut", () => {
  assert.equal(new Set(LEVEL_TOOLS.map((t) => t.id)).size, LEVEL_TOOLS.length);
  assert.equal(new Set(LEVEL_TOOLS.map((t) => t.key)).size, LEVEL_TOOLS.length);
});

test("shapes are closed and their faces point outward", () => {
  for (const shape of ["box", "ramp", "stairs"]) {
    const faces = facesOf({ shape, steps: 6 });
    const sum = [0, 0, 0];
    const edges = new Map<string, number>();
    let volume = 0;
    for (const f of faces) {
      for (let i = 1; i + 1 < f.length; i++) {
        const [a, b, c] = [f[0], f[i], f[i + 1]];
        const n = [0, 1, 2].map((k) => (b[(k + 1) % 3] - a[(k + 1) % 3]) * (c[(k + 2) % 3] - a[(k + 2) % 3]) - (b[(k + 2) % 3] - a[(k + 2) % 3]) * (c[(k + 1) % 3] - a[(k + 1) % 3]));
        n.forEach((v, k) => (sum[k] += v));
        volume += (a[0] * n[0] + a[1] * n[1] + a[2] * n[2]) / 6;
      }
      f.forEach((p, i) => edges.set([p, f[(i + 1) % f.length]].join("|"), 1));
      assert.ok(Number.isFinite(faceNormal(f)[0]));
    }
    sum.forEach((v) => near(v, 0)); // a closed surface
    near(volume, shape === "box" ? 1 : shape === "ramp" ? 0.5 : 7 / 12); // positive: faces look outward
  }
});

test("a drag draws on the grid, whichever way it goes", () => {
  const s = LEVEL_START;
  const p = pieceFromDrag("box", [4, 0, 2], [0, 0, 5], s, false);
  nearV(p.t.pos, [2, 1, 3.5]);
  nearV(p.t.scale, [4, 2, 3]);
  const floor = pieceFromDrag("floor", [0, 0, 0], [6, 0, 6], { ...s, base: 3 }, false);
  near(worldBox(compose(floor.t)).hi[1], 3); // walk on the base height
  const wall = pieceFromDrag("wall", [0, 0, 0], [1, 0, 6], s, false); // straightened
  const box = worldBox(compose(wall.t));
  nearV(box.lo, [-0.25, 0, 0]);
  nearV(box.hi, [0.25, 3, 6]);
  const slanted = pieceFromDrag("wall", [0, 0, 0], [3, 0, 4], s, true);
  near(slanted.t.scale[0], 5);
  const m = compose(slanted.t);
  nearV(apply(m, [-0.5, -0.5, 0]), [0, 0, 0]);
  nearV(apply(m, [0.5, -0.5, 0]), [3, 0, 4]);
  for (const shape of ["box", "wall", "floor", "ramp", "stairs"] as const) assert.ok(pieceFromDrag(shape, [1, 0, 1], [1, 0, 1], s, false).t.scale.every((v) => v > 0));
});

test("ramps and stairs climb the way they were dragged", () => {
  for (const to of [[6, 0, 2], [-6, 0, 2], [2, 0, 6], [2, 0, -6]] as Vec3[])
    for (const shape of ["ramp", "stairs"] as const) {
      const p = pieceFromDrag(shape, [0, 0, 0], to, LEVEL_START, false);
      const m = compose(p.t);
      const high = apply(m, [0, 0.5, -0.5]); // the top edge
      const low = apply(m, [0, -0.5, 0.5]);
      const k = Math.abs(to[0]) > Math.abs(to[2]) ? 0 : 2;
      near(high[k], to[k]);
      near(low[k], 0);
      near(high[1], 2);
    }
});

test("pointer: rays, faces and handles in both views", () => {
  for (const mode of ["persp", "top"] as const) {
    const view = makeView({ mode, target: [1, 0, 2], yaw: 35, pitch: 35, distance: 18, zoom: 24 }, 800, 600);
    const g = view.ground(420, 250, 1)!;
    const s = view.project(g)!;
    near(s[0], 420, 1e-6);
    near(s[1], 250, 1e-6);
    const { from, dir } = view.ray(420, 250);
    const d = (g[1] - from[1]) / dir[1];
    nearV([from[0] + dir[0] * d, 1, from[2] + dir[2] * d], g, 1e-6);
    const m = compose(T([g[0], 0.5, g[2]], [2, 1, 2], 30)); // its top is at y = 1
    near(hitPiece(m, from, dir)!, d, 1e-6);
    assert.equal(hitPiece(compose(T([g[0] + 50, 0.5, g[2]])), from, dir), null);
    const h = handlesOf(m).find((q) => q.axis === 0 && q.sign === 1)!;
    const to = view.project([h.at[0] + h.dir[0] * 1.5, h.at[1], h.at[2] + h.dir[2] * 1.5])!;
    near(alongAxis(view, h.at, h.dir, to[0], to[1])!, 1.5, 1e-3);
  }
});

test("resizing keeps the opposite face in place, below a turned parent too", () => {
  const s = { ...LEVEL_START, grid: 0.5 };
  const parent = node(1, 0, T([3, 0, 1], [2, 2, 2], 90));
  const child = node(2, 1, T([1, 1, 0], [2, 1, 1]), PIECE);
  const worlds = worldMatrices([parent, child]);
  const m = worlds.get(2)!;
  for (const h of handlesOf(m)) {
    const t = resized(child.transform, m, invert(worlds.get(1)!), h, 1.1, s);
    const after = worldMatrices([parent, { ...child, transform: t }]).get(2)!;
    const face: Vec3 = [0, 0, 0];
    face[h.axis] = -h.sign * 0.5;
    nearV(apply(after, face), apply(m, face));
    const size = Math.hypot(...[0, 1, 2].map((k) => after[h.axis * 4 + k]));
    near(size, Math.hypot(...[0, 1, 2].map((k) => m[h.axis * 4 + k])) + 1);
  }
  const h = handlesOf(m)[0];
  assert.ok(resized(child.transform, m, invert(worlds.get(1)!), h, -100, s).scale[0] > 0);
});

test("copies bring their children and land beside the selection", () => {
  const nodes = [node(1, 0, T([0, 1, 0], [4, 2, 2]), PIECE), node(2, 1, T([0, 1, 0])), node(3, 0, T([9, 0, 0]))];
  assert.deepEqual(topmost(nodes, [2, 1]).map((n) => n.id), [1]);
  const d = duplicateBeside(nodes, worldMatrices(nodes), [1, 2, 3], 0.5);
  const made = d.cmds.filter((c) => c.op === "create_node");
  assert.deepEqual(made.map((c) => c.parent), [0, -1, 0]);
  assert.deepEqual(d.made, [0, 2]);
  assert.deepEqual(made[0].pos, [4, 1, 0]);
  assert.equal(d.count, 2);
  const twins = duplicateBeside([{ ...nodes[0], name: "Box 2" }, { ...nodes[2], name: "Box 3" }], worldMatrices(nodes), [1, 3], 0.5);
  assert.deepEqual(twins.cmds.filter((c) => c.op === "create_node").map((c) => c.name), ["Box 4", "Box 5"]);
  assert.equal(drawCmds([{ ...nodes[0], name: "Box 7" }], pieceFromDrag("box", [0, 0, 0], [2, 0, 2], LEVEL_START, false))[0].name, "Box 8");
});

test("what stands on a wide floor is painted after it", () => {
  const boxes = [T([0, 1, 9], [1, 2, 1]), T([0, -0.25, 0], [40, 0.5, 40]), T([0, 1, -9], [1, 2, 1])].map((t) => worldBox(compose(t)));
  assert.deepEqual(paintSort(boxes, [0, 12, 30]), [1, 2, 0]);
  assert.deepEqual(paintSort(boxes, [0, 12, -30]), [1, 0, 2]);
  assert.equal(new Set(paintSort([...boxes, ...boxes], [5, 5, 5])).size, 6); // overlapping ones are not lost
});

test("terrain: tiles are read where the engine puts them, damaged ones are flat", () => {
  const tile = new DataView(new ArrayBuffer(4096));
  tile.setFloat32((2 * 32 + 3) * 4, 5, true); // vertex x 3, z 2 of tile (0, 0)
  const text = Buffer.from(tile.buffer).toString("base64");
  const n = node(1, 0, T([10, 1, 0]), [
    { key: "@terrain", type: "bool", value: true },
    { key: "terrain.quads", type: "int", value: 16 },
    { key: "terrain.spacing", type: "float", value: 2 },
    { key: "terrain.h_0_0", type: "string", value: text },
    { key: "terrain.h_-1_0", type: "string", value: "not a tile" },
  ]);
  const t = readTerrain(n, [10, 1, 0]);
  assert.equal(t.size, 17);
  near(groundAt(t, 10 + 6, 4)!, 6);
  near(groundAt(t, 10 + 5, 4)!, 3.5);
  near(groundAt(t, 10 - 6, 4)!, 1);
  assert.equal(groundAt(t, 10 + 17, 0), null);
  const p = hitTerrain(t, [16, 50, 4], [0, -1, 0])!;
  near(p[1], 6, 1e-3);
  assert.equal(hitTerrain(t, [100, 50, 4], [0, -1, 0]), null);
  const flat = hitTerrain(t, [0, 21, -10], [0.5, -Math.SQRT1_2, 0.5])!;
  near(flat[1], groundAt(t, flat[0], flat[2])!, 1e-3);
});
