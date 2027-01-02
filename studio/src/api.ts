// Typed wrappers over the Tauri commands in studio/src-tauri/src.
//
// Web mode: opened in a plain browser (no Tauri), the same commands go over
// HTTP to tools/studio-web.py, which runs edserver and the project commands on
// this machine (POST /api/invoke/<command>, events by GET /api/events). Used
// for headless captures (chromium --headless) and for a quick look without
// the desktop build.
import { invoke as tauriInvoke } from "@tauri-apps/api/core";
import { listen as tauriListen, type UnlistenFn } from "@tauri-apps/api/event";
import type { EdEvent, HelloResult, ProtoError, Request, Response, ResultMap } from "./protocol";

/** True when Studio runs in a browser against tools/studio-web.py. */
export const WEB = typeof window !== "undefined" && !("__TAURI_INTERNALS__" in window);

async function invoke<T>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  if (!WEB) return tauriInvoke<T>(cmd, args);
  const r = await fetch(`/api/invoke/${cmd}`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(args ?? {}) });
  const body = (await r.json().catch(() => ({ error: `HTTP ${r.status}` }))) as { result?: T; error?: string };
  if (!r.ok || body.error !== undefined) throw body.error ?? `HTTP ${r.status}`;
  return body.result as T;
}

const webListeners = new Map<string, Set<(e: { payload: unknown }) => void>>();
let webPolling = false;
async function webPoll() {
  if (webPolling) return;
  webPolling = true;
  let since = 0;
  for (;;) {
    try {
      const r = await fetch(`/api/events?since=${since}`);
      const body = (await r.json()) as { next: number; events: { event: string; payload: unknown }[] };
      since = body.next;
      for (const e of body.events) webListeners.get(e.event)?.forEach((f) => f({ payload: e.payload }));
    } catch {
      await new Promise((res) => setTimeout(res, 1000));
    }
  }
}

function listen<T>(event: string, handler: (e: { payload: T }) => void): Promise<UnlistenFn> {
  if (!WEB) return tauriListen<T>(event, handler);
  const set = webListeners.get(event) ?? new Set();
  webListeners.set(event, set);
  const f = handler as (e: { payload: unknown }) => void;
  set.add(f);
  void webPoll();
  return Promise.resolve(() => void set.delete(f));
}

export interface ProjectInfo {
  name: string;
  path: string;
  examples: string[];
  has_makefile: boolean;
  has_tests: boolean;
  /** A game folder made by make new: the game it builds and plays. */
  game: string | null;
  /** Its editor scene (scenes/main.vscene.json), when present. */
  scene: string | null;
}

export interface ConsoleLine {
  source: "build" | "play" | "edserver" | "studio";
  stream: "stdout" | "stderr" | "info";
  text: string;
}

export interface FileEntry {
  path: string;
  size: number;
}

/** A protocol-level failure (`ok: false`), carrying the server's code. */
export class EdError extends Error {
  code: string;
  constructor(e: ProtoError) {
    super(e.message);
    this.code = e.code;
  }
}

/** Sends one protocol request through the Tauri-owned edserver. */
export async function ed<Op extends Request["op"]>(req: Request & { op: Op }): Promise<ResultMap[Op]> {
  const resp = await invoke<Response<ResultMap[Op]>>("ed_request", { requestBody: req });
  if (!resp.ok) throw new EdError(resp.error);
  return resp.result;
}

export const edStart = (projectPath: string) =>
  invoke<{ generation: number; hello: Response<HelloResult> }>("ed_start", { projectPath });
export const edStop = () => invoke<void>("ed_stop");
/** Attach the document to a running game's live link (game started with `--editor-link PORT`). */
export const edAttach = (projectPath: string, port: number) =>
  invoke<{ generation: number; hello: Response<HelloResult> }>("ed_attach", { projectPath, port });

/** Scripted startup flags (`--project DIR --attach PORT | --scene PATH --select NAME --tab T`). */
export interface LaunchOptions {
  project: string | null;
  attach: number | null;
  /** Project-relative *.vscene.json to load into the offline document. */
  scene: string | null;
  select: string | null;
  tab: string | null;
  /** Panel to open at start: inspector | render | new_project. */
  panel: string | null;
  agent_provider: string | null;
  agent_url: string | null;
  agent_model: string | null;
  agent_prompt: string | null;
}
export const launchOptions = () => invoke<LaunchOptions>("launch_options");
export const loadProject = (path: string) => invoke<ProjectInfo>("load_project", { path });

export const getDefaultProjects = () => invoke<ProjectInfo[]>("get_default_projects");
export const pickProjectFolder = () => invoke<ProjectInfo | null>("pick_project_folder");

export const runMake = (projectPath: string, target: string) =>
  invoke<number | null>("run_make", { projectPath, target });
export const playStart = (projectPath: string, example: string, args: string[] = []) =>
  invoke<number>("play_start", { projectPath, example, args });
export const playStop = () => invoke<void>("play_stop");
export const watchStart = (projectPath: string, example: string) =>
  invoke<void>("watch_start", { projectPath, example });
export const watchStop = () => invoke<void>("watch_stop");

export const exampleSupportsShots = (projectPath: string, example: string) =>
  invoke<boolean>("example_supports_shots", { projectPath, example });
export const engineFrame = (projectPath: string, example: string, size: string) =>
  invoke<string[]>("engine_frame", { projectPath, example, size });
export const readShot = async (name: string): Promise<ArrayBuffer> =>
  WEB ? (await fetch(`/api/shot/${encodeURIComponent(name)}`)).arrayBuffer() : invoke<ArrayBuffer>("read_shot", { name });

/** New Project: tools/new-game.sh from the engine of `fromProject` (same code path as make new). */
export const newProject = (fromProject: string, name: string, kind: string, dir: string, title: string) =>
  invoke<ProjectInfo>("new_project", { fromProject, name, kind, dir, title });

export const listFiles = (projectPath: string, suffixes: string[]) =>
  invoke<FileEntry[]>("list_files", { projectPath, suffixes });
export const listPluginDirs = (projectPath: string) => invoke<string[]>("list_plugin_dirs", { projectPath });
export const openSource = (projectPath: string, file: string, line: number, col: number) =>
  invoke<void>("open_source", { projectPath, file, line, col });

export const onEdEvent = (f: (e: EdEvent) => void): Promise<UnlistenFn> => listen<EdEvent>("ed-event", (e) => f(e.payload));
export const onEdExit = (f: (generation: number) => void): Promise<UnlistenFn> =>
  listen<{ generation: number }>("ed-exit", (e) => f(e.payload.generation));
export const onConsole = (f: (l: ConsoleLine) => void): Promise<UnlistenFn> => listen<ConsoleLine>("console", (e) => f(e.payload));
export const onPlayExit = (f: (p: { generation: number; code: number | null }) => void): Promise<UnlistenFn> =>
  listen<{ generation: number; code: number | null }>("play-exit", (e) => f(e.payload));
export const onWatchChange = (f: (paths: string[]) => void): Promise<UnlistenFn> =>
  listen<{ paths: string[] }>("watch-change", (e) => f(e.payload.paths));

/** Fresh merge key for one drag/scrub gesture (non-zero, fits in 2^53). */
let mergeCounter = 0;
export function newMergeKey(): number {
  mergeCounter += 1;
  return (Date.now() % 1_000_000_000) * 1000 + (mergeCounter % 1000) + 1;
}
