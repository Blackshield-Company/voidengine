// Typed wrappers over the Tauri commands in studio/src-tauri/src.
import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type { EdEvent, HelloResult, ProtoError, Request, Response, ResultMap } from "./protocol";

export interface ProjectInfo {
  name: string;
  path: string;
  examples: string[];
  has_makefile: boolean;
  has_tests: boolean;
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
export const readShot = (name: string) => invoke<ArrayBuffer>("read_shot", { name });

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
