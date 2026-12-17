import test from "node:test";
import assert from "node:assert/strict";
import { diffEdits, resolveEdit } from "../src/agent.ts";

const snap = {
  revision: 3,
  selection: [],
  nodes: [
    { id: 7, parent: 0, name: "Scaled", props: [], transform: { pos: [1, 2, 3], rot_deg: [4, 5, 6], scale: [2, 2, 2] } },
  ],
};

test("unresolved parent references are review errors", () => {
  for (const edit of [
    { op: "create_node", name: "Child", parent: -1 },
    { op: "create_node", name: "Child", parent: 99 },
    { op: "reparent", target: 7, parent: -1 },
  ]) {
    const rows = diffEdits(snap, [edit]);
    assert.equal(rows.length, 1);
    assert.equal(rows[0].kind, "error");
    assert.equal(rows[0].after, "parent does not exist");
  }
});

test("position-only transform preserves the target's other components", () => {
  const cmd = resolveEdit({ op: "set_transform", target: 7, pos: [9, 8, 7] }, [], snap);
  assert.deepEqual(cmd.pos, [9, 8, 7]);
  assert.deepEqual(cmd.rot_deg, [4, 5, 6]);
  assert.deepEqual(cmd.scale, [2, 2, 2]);
  const rows = diffEdits(snap, [{ op: "set_transform", target: 7, pos: [9, 8, 7] }]);
  assert.equal(rows.length, 1);
  assert.equal(rows[0].field, "pos");
});
