// Agent panel: opt-in assistant for the open document (offline scene or a
// running game on the live link). Provider-agnostic: Anthropic-compatible,
// OpenAI-compatible (Kimi and others) or a local endpoint. Keys come from the
// environment variable the user names; nothing is stored or sent anywhere
// except the chosen endpoint (no telemetry). Every proposal is a diff with
// Accept / Reject; Accept applies it through the command layer as ONE undo
// step issued by "partner".
import { useEffect, useMemo, useRef, useState } from "react";
import { ed } from "../api";
import {
  agentRequest,
  diffEdits,
  loadSettings,
  PROVIDER_DEFAULTS,
  resolveEdit,
  saveSettings,
  systemPrompt,
  type AgentReply,
  type AgentSettings,
  type ChatMessage,
  type Provider,
} from "../agent";
import type { NodeId } from "../protocol";
import type { Editor } from "../useEditor";

interface Props {
  editor: Editor;
  log: (text: string, stream?: "info" | "stderr") => void;
  /** scripted startup: settings for this session and a prompt to send once */
  initial?: { settings: Partial<AgentSettings>; prompt: string | null } | null;
  /** scripted startup: hold the initial prompt until the requested selection has landed */
  waitSelection?: boolean;
}

interface Turn {
  user: string;
  reply: AgentReply | null;
  error: string | null;
  state: "waiting" | "proposed" | "accepted" | "rejected" | "answered";
}

export function AgentPanel({ editor, log, initial, waitSelection }: Props) {
  const [settings, setSettings] = useState<AgentSettings>(() => ({ ...loadSettings(), ...(initial?.settings ?? {}) }));
  const [turns, setTurns] = useState<Turn[]>([]);
  const [input, setInput] = useState("");
  const [busy, setBusy] = useState(false);
  const sentInitial = useRef(false);
  const live = editor.ops.includes("mirror_sync");

  const update = (patch: Partial<AgentSettings>) =>
    setSettings((s) => {
      const n = { ...s, ...patch };
      if (!initial) saveSettings(n); // scripted sessions do not overwrite the user's settings
      return n;
    });

  const send = async (text: string) => {
    if (!text.trim() || busy) return;
    setBusy(true);
    setInput("");
    const history: ChatMessage[] = [];
    for (const t of turns) {
      history.push({ role: "user", content: t.user });
      if (t.reply) history.push({ role: "assistant", content: (t.reply.text || t.reply.summary || "(edits proposed)") + (t.state === "accepted" ? " [accepted]" : t.state === "rejected" ? " [rejected]" : "") });
    }
    history.push({ role: "user", content: text });
    const idx = turns.length;
    setTurns((ts) => [...ts, { user: text, reply: null, error: null, state: "waiting" }]);
    try {
      const reply = await agentRequest(settings, systemPrompt(editor.snap, live), history);
      setTurns((ts) => ts.map((t, i) => (i === idx ? { ...t, reply, state: reply.edits.length ? "proposed" : "answered" } : t)));
    } catch (e) {
      setTurns((ts) => ts.map((t, i) => (i === idx ? { ...t, error: String(e), state: "answered" } : t)));
      log(`agent: ${String(e)}`, "stderr");
    } finally {
      setBusy(false);
    }
  };

  useEffect(() => {
    if (initial?.prompt && settings.enabled && !sentInitial.current && editor.snap && !waitSelection) {
      sentInitial.current = true;
      void send(initial.prompt);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [initial, settings.enabled, editor.snap, waitSelection]);

  const accept = async (i: number) => {
    const t = turns[i];
    if (!t.reply) return;
    const label = `Agent: ${t.reply.summary || "edit"}`.slice(0, 80);
    const created: NodeId[] = [];
    let applied = 0;
    try {
      await ed({ op: "begin_group", label, issuer: "partner" });
      for (const e of t.reply.edits) {
        const c = resolveEdit(e, created);
        if (c.op === "set_transform") {
          const n = editor.snap?.nodes.find((x) => x.id === c.target);
          c.pos = c.pos ?? n?.transform.pos;
          c.rot_deg = c.rot_deg ?? n?.transform.rot_deg;
        }
        const r = await ed({ op: "apply", cmd: c, issuer: "partner" });
        applied += 1;
        if (c.op === "create_node") created.push(r.target);
      }
      await ed({ op: "end_group", issuer: "partner" });
      setTurns((ts) => ts.map((x, k) => (k === i ? { ...x, state: "accepted" } : x)));
      log(`agent: applied "${label}" (${t.reply.edits.length} edits, one undo step)`);
    } catch (e) {
      // close the group and roll back what did apply, so a failed batch leaves no trace
      await ed({ op: "end_group", issuer: "partner" }).catch(() => undefined);
      if (applied > 0) await ed({ op: "undo", issuer: "partner" }).catch(() => undefined);
      log(`agent: batch refused and rolled back: ${String(e)}`, "stderr");
    }
  };
  const reject = (i: number) => setTurns((ts) => ts.map((x, k) => (k === i ? { ...x, state: "rejected" } : x)));

  const pending = useMemo(() => turns.map((t) => (t.reply ? diffEdits(editor.snap, t.reply.edits) : [])), [turns, editor.snap]);

  if (!settings.enabled) {
    return (
      <div className="agent-panel">
        <div className="agent-off">
          <p>
            The agent is <b>off</b>. It is opt-in: when on, your prompt and a summary of the open document go to the
            endpoint you choose, and nowhere else (no telemetry). Every change it proposes is shown as a diff you
            accept or reject; accepted changes are one undo step.
          </p>
          <button onClick={() => update({ enabled: true })}>Turn the agent on</button>
        </div>
      </div>
    );
  }

  return (
    <div className="agent-panel">
      <div className="agent-settings">
        <select
          value={settings.provider}
          onChange={(e) => {
            const p = e.target.value as Provider;
            update({ provider: p, ...PROVIDER_DEFAULTS[p] });
          }}
        >
          <option value="anthropic">Anthropic-compatible</option>
          <option value="openai">OpenAI-compatible (Kimi, ...)</option>
          <option value="local">Local endpoint</option>
        </select>
        <input className="agent-url" value={settings.baseUrl} onChange={(e) => update({ baseUrl: e.target.value })} title="Base URL" />
        <input className="agent-model" value={settings.model} placeholder="model" onChange={(e) => update({ model: e.target.value })} title="Model" />
        <input
          className="agent-key"
          value={settings.keyEnv}
          placeholder={settings.provider === "local" ? "no key" : "KEY_ENV_VAR"}
          onChange={(e) => update({ keyEnv: e.target.value.toUpperCase() })}
          title="Name of the environment variable that holds the API key (the key is never stored)"
        />
        <span className="muted">{live ? "live game" : "offline document"} · key from env · no telemetry</span>
        <button onClick={() => update({ enabled: false })}>Off</button>
      </div>
      <div className="agent-log">
        {turns.length === 0 && <div className="muted">Ask for a change, e.g. “put three crates next to the rider and lower the sun”.</div>}
        {turns.map((t, i) => (
          <div key={i} className="agent-turn">
            <div className="agent-user">› {t.user}</div>
            {t.state === "waiting" && <div className="muted">thinking…</div>}
            {t.error && <div className="agent-error">{t.error}</div>}
            {t.reply?.text && <div className="agent-text">{t.reply.text}</div>}
            {t.reply && t.reply.edits.length > 0 && (
              <div className={`agent-diff ${t.state}`}>
                <div className="agent-diff-head">
                  <b>{t.reply.summary || "Proposed edits"}</b> · {t.reply.edits.length} edits
                  {t.state === "proposed" && (
                    <>
                      <button className="accept" disabled={pending[i].some((r) => r.kind === "error")} onClick={() => void accept(i)}>
                        Accept
                      </button>
                      <button className="reject" onClick={() => reject(i)}>
                        Reject
                      </button>
                    </>
                  )}
                  {t.state === "accepted" && <span className="ok"> accepted (Ctrl+Z undoes it)</span>}
                  {t.state === "rejected" && <span className="muted"> rejected</span>}
                </div>
                <table>
                  <tbody>
                    {pending[i].map((r, k) => (
                      <tr key={k} className={`diff-${r.kind}`}>
                        <td className="sign">{r.kind === "add" ? "+" : r.kind === "remove" ? "−" : r.kind === "error" ? "!" : "~"}</td>
                        <td>{r.what}</td>
                        <td className="field">{r.field}</td>
                        <td className="before">{r.before}</td>
                        <td className="arrow">{r.before || r.after ? "→" : ""}</td>
                        <td className="after">{r.after}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        ))}
      </div>
      <form
        className="agent-input"
        onSubmit={(e) => {
          e.preventDefault();
          void send(input);
        }}
      >
        <input value={input} onChange={(e) => setInput(e.target.value)} placeholder="Ask the agent…" disabled={busy} />
        <button type="submit" disabled={busy || !input.trim()}>
          Send
        </button>
      </form>
    </div>
  );
}
