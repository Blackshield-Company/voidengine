// Agent panel logic (no React): provider settings, the system prompt built
// from the live document, and the reviewable diff of proposed edits. The model
// never edits directly: it proposes wire commands through one tool
// (propose_edits, studio/src-tauri/src/agent.rs); the user sees a diff and
// accepts (one undo step, issuer "partner") or rejects.
import { invoke } from "@tauri-apps/api/core";
import type { DocNode, NodeId, Prop, Snapshot, Vec3, WireCmd } from "./protocol";

export type Provider = "anthropic" | "openai" | "local";

export interface AgentSettings {
  enabled: boolean; // opt-in, off by default
  provider: Provider;
  baseUrl: string;
  model: string;
  keyEnv: string; // NAME of the environment variable holding the key; the key itself is never stored
}

export const PROVIDER_DEFAULTS: Record<Provider, Omit<AgentSettings, "enabled" | "provider">> = {
  anthropic: { baseUrl: "https://api.anthropic.com", model: "", keyEnv: "ANTHROPIC_API_KEY" },
  openai: { baseUrl: "https://api.openai.com/v1", model: "", keyEnv: "OPENAI_API_KEY" },
  local: { baseUrl: "http://127.0.0.1:8080/v1", model: "local", keyEnv: "" },
};

const STORE = "voidengine.agent.v1";

export function loadSettings(): AgentSettings {
  try {
    const s = JSON.parse(localStorage.getItem(STORE) ?? "null");
    if (s && typeof s === "object") return { ...defaultSettings(), ...s };
  } catch {
    /* fall through */
  }
  return defaultSettings();
}

export function saveSettings(s: AgentSettings) {
  // only names and URLs: there is no key field to store
  localStorage.setItem(STORE, JSON.stringify({ enabled: s.enabled, provider: s.provider, baseUrl: s.baseUrl, model: s.model, keyEnv: s.keyEnv }));
}

function defaultSettings(): AgentSettings {
  return { enabled: false, provider: "anthropic", ...PROVIDER_DEFAULTS.anthropic };
}

/** A proposed edit: a wire command; targets < 0 refer to the nodes created earlier in the batch (-1 = first). */
export type ProposedEdit = WireCmd & { target?: number; parent?: number };

export interface AgentReply {
  text: string;
  edits: ProposedEdit[];
  summary: string;
}

export interface ChatMessage {
  role: "user" | "assistant";
  content: string;
}

export const agentRequest = (s: AgentSettings, system: string, messages: ChatMessage[]) =>
  invoke<AgentReply>("agent_request", {
    request: { provider: s.provider, base_url: s.baseUrl, model: s.model, key_env: s.keyEnv, system, messages },
  });

const fmtV = (v: Vec3) => `[${v.map((x) => +x.toFixed(3)).join(", ")}]`;
const fmtProp = (p: Prop | undefined) =>
  p === undefined ? "(none)" : p.type === "vec3" ? fmtV(p.value) : p.type === "float" ? String(+p.value.toFixed(3)) : JSON.stringify(p.value);

/** System prompt: what the model may do and a compact view of the document. */
export function systemPrompt(snap: Snapshot | null, live: boolean): string {
  const nodes = snap?.nodes ?? [];
  const kids = new Map<NodeId, number>();
  for (const n of nodes) kids.set(n.parent, (kids.get(n.parent) ?? 0) + 1);
  const lines: string[] = [];
  const top = nodes.filter((n) => n.parent === 0);
  for (const n of top) {
    const props = n.props.length <= 12 ? " " + n.props.map((p) => `${p.key}=${fmtProp(p)}`).join(", ") : ` (${n.props.length} props)`;
    lines.push(`#${n.id} ${n.name} pos=${fmtV(n.transform.pos)} children=${kids.get(n.id) ?? 0}${props}`);
  }
  const sel = (snap?.selection ?? []).map((id) => nodes.find((n) => n.id === id)).filter(Boolean) as DocNode[];
  for (const n of sel) {
    lines.push(`selected #${n.id} ${n.name} parent=${n.parent} pos=${fmtV(n.transform.pos)} rot_deg=${fmtV(n.transform.rot_deg)} scale=${fmtV(n.transform.scale)} ` +
      n.props.map((p) => `${p.key}=${fmtProp(p)}`).join(", "));
  }
  return [
    "You are the Void Engine Studio assistant. You change the scene ONLY by calling the propose_edits tool; the user",
    "reviews your edits as a diff and accepts or rejects them, and an accepted batch is one undo step.",
    "Edits are editor wire commands: create_node {name, parent, pos, rot_deg, scale}, set_transform {target, pos, rot_deg, scale}",
    "(send all three), set_prop {target, key, vtype: bool|int|float|string|vec3 (\"\" removes), b|i|f|s|v}, rename {target, name},",
    "reparent {target, parent}, delete_node {target}. A target or parent of -1 means the first node created in the same batch, -2 the second.",
    live
      ? "The document is a RUNNING game (live link): Look props change the frame; a new node with a string prop `asset` (crate, hay, house_1) spawns that model at its position; King prop gait 0/1/2 halts/walks/trots."
      : "The document is an offline scene file.",
    "Units: metres, degrees, y up. Keep edits minimal and explain them in one or two sentences.",
    `Document: ${nodes.length} nodes, revision ${snap?.revision ?? 0}. Top level:`,
    ...lines,
  ].join("\n");
}

export interface DiffRow {
  kind: "add" | "remove" | "change" | "error";
  what: string; // node label
  field: string;
  before: string;
  after: string;
}

/** Before -> after rows for a batch, against the current document. */
export function diffEdits(snap: Snapshot | null, edits: ProposedEdit[]): DiffRow[] {
  const byId = new Map((snap?.nodes ?? []).map((n) => [n.id, n]));
  const created: string[] = [];
  const label = (id: number | undefined): string => {
    if (id === undefined) return "?";
    if (id < 0) return created[-id - 1] ? `new "${created[-id - 1]}"` : `new #${-id} (not created yet)`;
    if (id === 0) return "root";
    const n = byId.get(id);
    return n ? `#${id} ${n.name}` : `#${id}`;
  };
  const rows: DiffRow[] = [];
  for (const e of edits) {
    const t = e.target ?? 0;
    const n = t > 0 ? byId.get(t) : undefined;
    const missing = t > 0 && !n;
    const badNew = t < 0 && !created[-t - 1];
    if (e.op !== "create_node" && (missing || badNew)) {
      rows.push({ kind: "error", what: label(t), field: e.op, before: "", after: "target does not exist" });
      continue;
    }
    const parent = e.parent ?? 0;
    const badParent = (e.op === "create_node" || e.op === "reparent") &&
      ((parent > 0 && !byId.has(parent)) || (parent < 0 && !created[-parent - 1]));
    if (badParent) {
      rows.push({ kind: "error", what: label(t), field: "parent", before: "", after: "parent does not exist" });
      continue;
    }
    switch (e.op) {
      case "create_node":
        created.push(e.name ?? "Node");
        rows.push({ kind: "add", what: `new "${e.name ?? "Node"}"`, field: `node under ${label(e.parent)}`, before: "", after: `pos ${fmtV(e.pos ?? [0, 0, 0])}` });
        break;
      case "delete_node":
        rows.push({ kind: "remove", what: label(t), field: "node", before: n ? `${n.name} and its children` : "", after: "" });
        break;
      case "rename":
        rows.push({ kind: "change", what: label(t), field: "name", before: n?.name ?? "", after: e.name ?? "" });
        break;
      case "reparent":
        rows.push({ kind: "change", what: label(t), field: "parent", before: label(n?.parent), after: label(e.parent) });
        break;
      case "set_transform":
        for (const f of ["pos", "rot_deg", "scale"] as const) {
          const after = e[f];
          const before = n?.transform[f];
          if (after && (!before || fmtV(after) !== fmtV(before))) rows.push({ kind: "change", what: label(t), field: f, before: before ? fmtV(before) : "", after: fmtV(after) });
        }
        break;
      case "set_prop": {
        const key = e.key ?? "";
        const old = n?.props.find((p) => p.key === key);
        const v = e.vtype === "" ? undefined : e.vtype === "vec3" ? fmtV(e.v ?? [0, 0, 0]) : JSON.stringify(e.vtype === "bool" ? e.b : e.vtype === "int" ? e.i : e.vtype === "float" ? e.f : e.s);
        rows.push({ kind: v === undefined ? "remove" : old ? "change" : "add", what: label(t), field: key, before: fmtProp(old), after: v ?? "(removed)" });
        break;
      }
      default:
        rows.push({ kind: "error", what: label(t), field: String(e.op), before: "", after: "not allowed" });
    }
  }
  return rows;
}

/** Wire commands with batch-relative ids resolved, given the ids the server returned so far. */
export function resolveEdit(e: ProposedEdit, created: NodeId[], snap: Snapshot | null): WireCmd {
  const fix = (id: number | undefined) => (id !== undefined && id < 0 ? created[-id - 1] : id);
  const c: WireCmd = { ...e, target: fix(e.target), parent: fix(e.parent) };
  if (c.op === "set_transform") {
    const n = c.target !== undefined && c.target > 0 ? snap?.nodes.find((x) => x.id === c.target) : undefined;
    c.pos = c.pos ?? n?.transform.pos;
    c.rot_deg = c.rot_deg ?? n?.transform.rot_deg;
    c.scale = c.scale ?? n?.transform.scale ?? [1, 1, 1];
  }
  return c;
}
