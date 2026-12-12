// Level Builder: stages quarantined proposals (proposal_stage) instead of
// editing the document directly. The scene view previews the active proposal
// with the oracle's verdict; Apply commits it as one undo step, Discard drops
// it. The prompt field reserves the slot for the language-model provider hook.
import { useState } from "react";
import type { DocNode, Vec3 } from "../protocol";
import type { Editor } from "../useEditor";

interface Props {
  editor: Editor;
  node: DocNode | null;
}

function num(text: string): number {
  const v = Number(text);
  return Number.isFinite(v) ? v : 0;
}

export function LevelBuilder({ editor, node }: Props) {
  const [dx, setDx] = useState("0");
  const [dy, setDy] = useState("0");
  const [dz, setDz] = useState("0");
  const [clearance, setClearance] = useState("0");
  const proposal = editor.snap?.proposal ?? null;
  const nameOf = (id: number) => editor.snap?.nodes.find((n) => n.id === id)?.name ?? `#${id}`;
  const minClearanceM = Math.max(0, num(clearance));

  const stageMove = () => {
    if (!node) return;
    const t = node.transform;
    const pos: Vec3 = [t.pos[0] + num(dx), t.pos[1] + num(dy), t.pos[2] + num(dz)];
    void editor.stageProposal(
      [{ op: "set_transform", target: node.id, pos, rot_deg: t.rot_deg, scale: t.scale }],
      `Move ${node.name}`,
      minClearanceM,
      "partner",
    );
  };

  const stageBlockout = () =>
    void editor.stageProposal(
      [{ op: "create_node", parent: 0, name: "Blockout Box", pos: [0, 0, 0], rot_deg: [0, 0, 0], scale: [2, 2, 2] }],
      "Blockout box",
      minClearanceM,
      "partner",
    );

  const axis = (label: string, value: string, set: (v: string) => void) => (
    <label className="builder-axis">
      <span className="muted">{label}</span>
      <input type="number" step="0.5" value={value} onChange={(e) => set(e.target.value)} disabled={!node} />
    </label>
  );

  return (
    <div className="inspector level-builder">
      <div className="builder-chip" title="What the builder acts on">
        {node ? `Selection: ${node.name}` : "Whole level"}
      </div>

      <h3>Move with clearance check</h3>
      {node ? null : <p className="muted">Select a node to stage a move.</p>}
      <div className="vec-row">
        {axis("dx", dx, setDx)}
        {axis("dy", dy, setDy)}
        {axis("dz", dz, setDz)}
      </div>
      <div className="field-row">
        <span className="field-label">Clearance</span>
        <input type="number" min="0" step="0.5" value={clearance} onChange={(e) => setClearance(e.target.value)} title="Required gap to other nodes in metres (0 = none)" />
        <span className="muted">m</span>
      </div>
      <div className="field-row">
        <button onClick={stageMove} disabled={!node || !editor.connected}>
          Stage preview
        </button>
        <button onClick={stageBlockout} disabled={!editor.connected} title="Stage a 2 m box at the origin">
          Blockout box
        </button>
      </div>

      <h3>Oracle</h3>
      {proposal ? (
        <div className={`builder-oracle ${proposal.oracle.ok ? "is-ok" : "is-bad"}`}>
          <div className="builder-oracle-head">
            <strong>{proposal.label || "Proposal"}</strong>
            <span className="muted"> by {proposal.issuer}</span>
          </div>
          <div className={proposal.oracle.ok ? "good" : "bad"}>{proposal.oracle.summary}</div>
          <div className="muted">
            Min clearance: {proposal.oracle.min_clearance_m < 0 ? "no neighbours" : `${proposal.oracle.min_clearance_m.toFixed(2)} m`}
          </div>
          {proposal.oracle.overlaps.length > 0 && (
            <ul className="builder-overlaps">
              {proposal.oracle.overlaps.map((o, i) => (
                <li key={i}>
                  {nameOf(o.a)} ↔ {nameOf(o.b)}: {o.penetration_m.toFixed(2)} m
                </li>
              ))}
            </ul>
          )}
          <div className="field-row">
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
        </div>
      ) : (
        <p className="muted">No proposal staged.</p>
      )}

      <h3>Describe a change</h3>
      <input className="builder-prompt" disabled placeholder="Describe a level change... (E-8 provider hook)" />
    </div>
  );
}
