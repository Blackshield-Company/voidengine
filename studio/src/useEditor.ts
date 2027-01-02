// Client view of the authoritative document. Holds the latest snapshot and
// re-reads it after every server event; every edit is a protocol request.
// Nothing here mutates document state locally.
import { useCallback, useEffect, useRef, useState } from "react";
import { ed, edAttach, EdError, edStart, onEdEvent, onEdExit } from "./api";
import type { ApplyResult, BatchResult, Brush, EdEvent, Issuer, LevelStageResult, NodeId, PluginRunResult, Proposal, Snapshot, StrokeResult, WireCmd } from "./protocol";

export interface Stroke {
  target: NodeId;
  brush: Brush;
  points: [number, number][];
  radius: number;
  strength: number;
}

export interface Editor {
  snap: Snapshot | null;
  connected: boolean;
  apply: (cmd: WireCmd, label?: string) => Promise<ApplyResult | null>;
  /** Several commands as one undo step, all or nothing; -1 names the first node it creates. */
  applyBatch: (cmds: WireCmd[], label: string) => Promise<BatchResult | null>;
  /** Whole transforms of several nodes as one undo step; same mergeKey and nodes: the same step (end with commitMerge). */
  setTransforms: (cmds: WireCmd[], label: string, mergeKey: number) => Promise<void>;
  /** Stage a layout from a typed request; the message says why when there is none. */
  stageLevel: (text: string) => Promise<LevelStageResult | string>;
  /** One brush stroke, one undo step; `preview` only answers the tiles. */
  terrainStroke: (stroke: Stroke, preview: boolean) => Promise<StrokeResult | null>;
  undo: () => Promise<void>;
  redo: () => Promise<void>;
  commitMerge: () => Promise<void>;
  beginGroup: (label: string) => Promise<void>;
  endGroup: () => Promise<void>;
  select: (ids: NodeId[]) => Promise<void>;
  newDoc: () => Promise<void>;
  save: (path?: string) => Promise<boolean>;
  load: (path: string) => Promise<void>;
  restart: () => Promise<void>;
  /** Ops the connected server answers (hello); a live game adds mirror_sync, stats, screenshot. */
  ops: string[];
  /** Attach to a running game's live link on 127.0.0.1:port (retries `tries` times, 0.5 s apart). */
  attach: (port: number, tries?: number) => Promise<boolean>;
  /** Stage a quarantined proposal (the document is untouched until applyProposal). */
  stageProposal: (cmds: WireCmd[], label: string, minClearanceM?: number, issuer?: Issuer) => Promise<Proposal | null>;
  /** Apply the active proposal as one undo step; the server refuses one that failed the oracle unless `force`. */
  applyProposal: (force?: boolean) => Promise<void>;
  discardProposal: () => Promise<void>;
  /** Prefab commands (one undo step each); null when the server refused. */
  prefabCreate: (root: NodeId, path: string) => Promise<ApplyResult | null>;
  prefabPlace: (path: string, parent?: NodeId, pos?: [number, number, number]) => Promise<ApplyResult | null>;
  prefabApply: (inst: NodeId) => Promise<ApplyResult | null>;
  prefabRevert: (inst: NodeId, key?: string) => Promise<ApplyResult | null>;
  prefabUnpack: (inst: NodeId) => Promise<ApplyResult | null>;
  /** Run a plugin command (its library runs in the document server; one undo step). */
  runPlugin: (plugin: string, command: string, dir: string, args?: Record<string, unknown>) => Promise<PluginRunResult | null>;
}

export function useEditor(projectPath: string | null, log: (text: string, stream?: "info" | "stderr") => void): Editor {
  const [snap, setSnap] = useState<Snapshot | null>(null);
  const [connected, setConnected] = useState(false);
  const [ops, setOps] = useState<string[]>([]);
  const generation = useRef(0);
  const starting = useRef(false); // a restart's old process exit is expected
  const refreshing = useRef(false);
  const again = useRef(false);
  const logRef = useRef(log);
  logRef.current = log;

  const report = useCallback((what: string, err: unknown) => {
    const msg = err instanceof EdError ? `${what}: ${err.message} [${err.code}]` : `${what}: ${String(err)}`;
    logRef.current(msg, "stderr");
  }, []);

  // coalesced snapshot refresh: one in flight, at most one queued
  const refresh = useCallback(async () => {
    if (refreshing.current) {
      again.current = true;
      return;
    }
    refreshing.current = true;
    try {
      do {
        again.current = false;
        setSnap(await ed({ op: "snapshot" }));
      } while (again.current);
    } catch (e) {
      report("snapshot", e);
    } finally {
      refreshing.current = false;
    }
  }, [report]);

  const start = useCallback(async () => {
    if (!projectPath) return;
    setConnected(false);
    starting.current = true;
    try {
      const r = await edStart(projectPath);
      generation.current = r.generation;
      setOps(r.hello.ok ? r.hello.result.ops : []);
      setConnected(true);
      await refresh();
    } catch (e) {
      report("edserver", e);
    } finally {
      starting.current = false;
    }
  }, [projectPath, refresh, report]);

  // Live link (E-2): swap the document for a running game's. Retries while
  // the game is still loading; on failure the caller can restart edserver.
  const attach = useCallback(
    async (port: number, tries = 40): Promise<boolean> => {
      if (!projectPath) return false;
      setConnected(false);
      starting.current = true;
      try {
        for (let i = 0; i < tries; i++) {
          try {
            const r = await edAttach(projectPath, port);
            generation.current = r.generation;
            setOps(r.hello.ok ? r.hello.result.ops : []);
            setConnected(true);
            await refresh();
            return true;
          } catch (e) {
            if (i === tries - 1) report("live link", e);
            await new Promise((res) => setTimeout(res, 500));
          }
        }
        return false;
      } finally {
        starting.current = false;
      }
    },
    [projectPath, refresh, report],
  );

  useEffect(() => {
    setSnap(null);
    void start();
  }, [start]);

  useEffect(() => {
    const subs = [
      onEdEvent((e: EdEvent) => {
        if (e.event === "history" && e.problem) logRef.current(`undo history: ${e.problem}`);
        if (e.event !== "selection") void refresh();
      }),
      onEdExit((g) => {
        if (starting.current || g !== generation.current) return;
        setConnected(false);
        logRef.current("edserver exited; use File > Restart document server", "stderr");
      }),
    ];
    return () => subs.forEach((p) => void p.then((u) => u()));
  }, [refresh]);

  // Scene mirror: a live game moves its camera and characters every frame
  // without history; poll mirror_sync and patch the changed nodes in place.
  const live = connected && ops.includes("mirror_sync");
  useEffect(() => {
    if (!live) return;
    let busy = false;
    const timer = setInterval(() => {
      if (busy) return;
      busy = true;
      ed({ op: "mirror_sync" })
        .then((r) => {
          if (!r.nodes.length) return;
          const changed = new Map(r.nodes.map((n) => [n.id, n]));
          setSnap((s) => (s ? { ...s, nodes: s.nodes.map((n) => changed.get(n.id) ?? n) } : s));
        })
        .catch(() => undefined)
        .finally(() => {
          busy = false;
        });
    }, 500);
    return () => clearInterval(timer);
  }, [live]);

  const run = useCallback(
    async <T,>(what: string, f: () => Promise<T>): Promise<T | null> => {
      try {
        return await f();
      } catch (e) {
        report(what, e);
        return null;
      }
    },
    [report],
  );

  const apply = useCallback(
    (cmd: WireCmd, label?: string) => run(label ?? cmd.op, () => ed({ op: "apply", cmd, label, issuer: "ui" })),
    [run],
  );
  const applyBatch = useCallback(
    (cmds: WireCmd[], label: string) => run(label, () => ed({ op: "apply_batch", cmds, label, issuer: "ui" })),
    [run],
  );
  const setTransforms = useCallback(
    async (cmds: WireCmd[], label: string, mergeKey: number) =>
      void (await run(label, () => ed({ op: "set_transforms", cmds, label, merge_key: mergeKey, issuer: "ui" }))),
    [run],
  );
  const stageLevel = useCallback(async (text: string) => {
    try {
      return await ed({ op: "level_stage", text, issuer: "ui" });
    } catch (e) {
      return e instanceof Error ? e.message : String(e);
    }
  }, []);
  const terrainStroke = useCallback(
    (stroke: Stroke, preview: boolean) => run(`${stroke.brush} terrain`, () => ed({ op: "terrain_stroke", ...stroke, preview, issuer: "ui" })),
    [run],
  );
  const undo = useCallback(async () => void (await run("undo", () => ed({ op: "undo" }))), [run]);
  const redo = useCallback(async () => void (await run("redo", () => ed({ op: "redo" }))), [run]);
  const commitMerge = useCallback(async () => void (await run("commit_merge", () => ed({ op: "commit_merge" }))), [run]);
  const beginGroup = useCallback(async (label: string) => void (await run("begin_group", () => ed({ op: "begin_group", label }))), [run]);
  const endGroup = useCallback(async () => void (await run("end_group", () => ed({ op: "end_group" }))), [run]);
  const select = useCallback(
    async (ids: NodeId[]) => {
      const r = await run("select", () => ed({ op: "select", ids }));
      if (r) setSnap((s) => (s ? { ...s, selection: r.selection } : s));
    },
    [run],
  );
  const newDoc = useCallback(async () => void (await run("new", () => ed({ op: "new" }))), [run]);
  const save = useCallback(
    async (path?: string) => {
      const r = await run("save", () => ed({ op: "save", path }));
      if (r) {
        logRef.current(`saved ${r.path}`);
        await refresh();
      }
      return r !== null;
    },
    [run, refresh],
  );
  const load = useCallback(
    async (path: string) => {
      const r = await run("load", () => ed({ op: "load", path }));
      if (r) {
        setSnap(r);
        logRef.current(`loaded ${path}`);
      }
    },
    [run],
  );

  const stageProposal = useCallback(
    (cmds: WireCmd[], label: string, minClearanceM?: number, issuer?: Issuer) =>
      run(`stage ${label}`, () =>
        ed({ op: "proposal_stage", cmds, label, min_clearance_m: minClearanceM, issuer: issuer ?? "ui" }),
      ),
    [run],
  );
  const applyProposal = useCallback(
    async (force?: boolean) =>
      void (await run(force ? "apply proposal (forced)" : "apply proposal", () => ed({ op: "proposal_apply", force: force || undefined }))),
    [run],
  );
  const discardProposal = useCallback(
    async () => void (await run("discard proposal", () => ed({ op: "proposal_discard" }))),
    [run],
  );

  const prefabCreate = useCallback(
    (root: NodeId, path: string) => run(`make prefab ${path}`, () => ed({ op: "prefab_create", ids: [root], path, issuer: "ui" })),
    [run],
  );
  const prefabPlace = useCallback(
    (path: string, parent?: NodeId, pos?: [number, number, number]) =>
      run(`place ${path}`, () => ed({ op: "prefab_place", path, parent, pos, issuer: "ui" })),
    [run],
  );
  const prefabApply = useCallback((inst: NodeId) => run("apply overrides", () => ed({ op: "prefab_apply", ids: [inst], issuer: "ui" })), [run]);
  const prefabRevert = useCallback(
    (inst: NodeId, key?: string) => run("revert overrides", () => ed({ op: "prefab_revert", ids: [inst], key, issuer: "ui" })),
    [run],
  );
  const prefabUnpack = useCallback((inst: NodeId) => run("unpack prefab", () => ed({ op: "prefab_unpack", ids: [inst], issuer: "ui" })), [run]);
  const runPlugin = useCallback(
    async (plugin: string, command: string, dir: string, args?: Record<string, unknown>) => {
      const r = await run(`plugin ${command}`, () => ed({ op: "plugin_run", plugin, command, args, dirs: [dir] }));
      if (r) for (const line of r.log) logRef.current(line);
      return r;
    },
    [run],
  );

  return {
    snap,
    connected,
    ops,
    apply,
    applyBatch,
    setTransforms,
    stageLevel,
    terrainStroke,
    undo,
    redo,
    commitMerge,
    beginGroup,
    endGroup,
    select,
    newDoc,
    save,
    load,
    restart: start,
    attach,
    stageProposal,
    applyProposal,
    discardProposal,
    prefabCreate,
    prefabPlace,
    prefabApply,
    prefabRevert,
    prefabUnpack,
    runPlugin,
  };
}
