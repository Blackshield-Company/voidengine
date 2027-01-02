// Editor protocol v1 wire types. Mirrors docs/EDITOR-PROTOCOL.md exactly; the
// Odin side is src/core/editor_proto.odin (authoritative document) and
// src/core/editor_cmd.odin (Ed_Cmd_Wire).

export const PROTOCOL_VERSION = 1;

export type Vec3 = [number, number, number];
export type NodeId = number; // 0 = root / none

export type Issuer = "ui" | "script" | "plugin" | "partner";

export type CmdOp =
  | "create_node"
  | "delete_node"
  | "reparent"
  | "rename"
  | "set_transform"
  | "set_prop"
  | "asset_add"
  | "asset_remove"
  | "asset_rename"
  | "prefab_set"
  | "asset_prop";

export type PropType = "bool" | "int" | "float" | "string" | "vec3";

/** Ed_Cmd_Wire: missing fields are zero on the server. */
export interface WireCmd {
  op: CmdOp;
  target?: NodeId;
  parent?: NodeId;
  name?: string;
  key?: string;
  vtype?: PropType | "";
  b?: boolean;
  i?: number;
  f?: number;
  s?: string;
  v?: Vec3;
  pos?: Vec3;
  rot_deg?: Vec3;
  scale?: Vec3;
  merge_key?: number;
}

export interface Transform {
  pos: Vec3;
  rot_deg: Vec3;
  scale: Vec3;
}

export type Prop =
  | { key: string; type: "bool"; value: boolean }
  | { key: string; type: "int"; value: number }
  | { key: string; type: "float"; value: number }
  | { key: string; type: "string"; value: string }
  | { key: string; type: "vec3"; value: Vec3 };

export interface DocNode {
  id: NodeId;
  parent: NodeId;
  name: string;
  transform: Transform;
  props: Prop[];
}

export interface DocAsset {
  id: number;
  path: string;
  kind: string;
  /** Import settings (absent when there are none); keys starting with "@" are the editor's own. */
  settings?: Prop[];
}

export interface History {
  can_undo: boolean;
  can_redo: boolean;
  undo_label: string;
  redo_label: string;
  undo_issuer: Issuer | "";
  redo_issuer: Issuer | "";
  cursor: number;
  depth: number;
  group_open: boolean;
}

/** Spatial oracle (src/core/editor_oracle.odin). */
export interface OracleOverlap {
  a: NodeId;
  b: NodeId;
  penetration_m: number;
}

export interface OracleReport {
  ok: boolean;
  /** Smallest surface-to-surface gap; -1 when no pair was checked. */
  min_clearance_m: number;
  overlaps: OracleOverlap[];
  summary: string;
}

/** One touched node of a proposal; transforms are local (parent-relative). */
export interface ProposalPreview {
  id: NodeId;
  name: string;
  kind: CmdOp | string;
  /** Parent after the change (before it, for a deleted node); 0 = root. Absent from older servers. */
  parent?: NodeId;
  /** Node-local box the oracle used (absent from older servers). */
  box_min?: Vec3;
  box_max?: Vec3;
  before: Transform;
  after: Transform;
  /** A blockout piece: how it is drawn. */
  shape?: string;
  steps?: number;
}

/** A staged, not yet applied change (src/core/editor_proposal.odin). */
export interface Proposal {
  label: string;
  issuer: Issuer;
  previews: ProposalPreview[];
  oracle: OracleReport;
}

/** Several commands as one undo step. In a batch (and in a proposal) a target or
 *  parent of -1 is the first node the batch creates, -2 the second. */
export interface BatchResult extends EditResult {
  created: NodeId[];
}

/** A layout staged from a typed request (src/core/editor_layout.odin). */
export interface LevelStageResult {
  proposal: Proposal;
  pieces: number;
  /** What was not understood or had no room, one sentence each. */
  notes: string[];
}

export type Brush = "raise" | "lower" | "smooth" | "flatten";

/** The height tiles a stroke changes (src/core/editor_terrain.odin). */
export interface StrokeResult extends EditResult {
  tiles: { key: string; value: string }[];
}

/** One prefab instance of the document (docs/EDITOR-PROTOCOL.md "Prefabs"). */
export interface PrefabInstance {
  /** The instance node. */
  id: NodeId;
  /** Project-relative *.vprefab.json. */
  prefab: string;
  /** Non-empty when the prefab cannot be read or expanded. */
  problem: string;
  /** Override keys on the instance ("hp", "Flame/color"). */
  overrides: string[];
  /** The instance node with its merged props (absent from older servers). */
  root?: DocNode;
  /** Expanded prefab nodes: read-only views, ids above 1000000, top-level ones parented to the instance. */
  nodes: DocNode[];
  /** Name path of each node below the instance (prefix for override keys). */
  paths: string[];
}

/** Prop key that makes a node a prefab instance. */
export const PREFAB_KEY = "prefab";
export const PREFAB_EXT = ".vprefab.json";

export interface Snapshot {
  path: string;
  nodes: DocNode[];
  assets: DocAsset[];
  selection: NodeId[];
  /** The active proposal, or null. */
  proposal: Proposal | null;
  /** Prefab instances with their expanded views (absent when there are none). */
  instances?: PrefabInstance[];
  history: History;
  revision: number;
  dirty: boolean;
}

export interface EditResult {
  history: History;
  revision: number;
  dirty: boolean;
}

export interface ApplyResult extends EditResult {
  target: NodeId;
}

export interface HelloResult {
  server: string;
  protocol: number;
  scene_format: string;
  root: string;
  ops: string[];
}

export interface PluginCommand {
  id: string;
  label: string;
  shortcut: string;
  undoable: boolean;
}
export interface PluginTool {
  id: string;
  label: string;
  command: string;
  icon: string;
}
export interface PluginAssetType {
  kind: string;
  extensions: string[] | null;
  importer: string;
  settings?: PluginSetting[] | null;
}
export interface PluginSetting {
  name: string;
  type: FieldType;
  default: FieldValue;
  min: number | null;
  max: number | null;
  choices: string[] | null;
  help: string;
}
/** One import setting of an asset ("asset_settings"). */
export interface AssetField extends FieldSchema {
  /** The value that counts: the stored one, else the default. */
  value: FieldValue;
  set: boolean;
  /** Why the stored value does not fit the field ("" = it does). */
  problem: string;
}
export interface AssetSettingsResult {
  target: number;
  path: string;
  kind: string;
  /** "" when no plugin takes the file. */
  plugin: string;
  importer: string;
  fields: AssetField[];
  /** Stored settings the plugin does not have. */
  unknown: string[];
}
/** An asset's file against its last import (docs/EDITOR-PROTOCOL.md "Import and reimport"). */
export type AssetSourceState = "same" | "changed" | "untracked" | "busy" | "missing" | "broken";
export interface AssetSource {
  id: number;
  path: string;
  kind: string;
  state: AssetSourceState;
  /** The stored import settings against the last import. */
  settings: "same" | "changed" | "unknown";
  problem: string;
}
export interface AssetImportResult extends ApplyResult {
  plugin: string;
  changed: boolean;
  log: string[];
}
export interface PluginPanel {
  id: string;
  title: string;
  dock: string;
}
export interface PluginManifest {
  format: number;
  name: string;
  version: string;
  description: string;
  engine: string;
  entry: string;
  commands: PluginCommand[] | null;
  tools: PluginTool[] | null;
  asset_types: PluginAssetType[] | null;
  panels: PluginPanel[] | null;
}
export interface PluginEntry {
  path: string;
  manifest: PluginManifest | null;
  problems: string[];
}
export interface PluginsResult {
  plugins: PluginEntry[];
  problems: string[];
}

/** Request body without `id` (the Tauri side assigns ids). */
export type Request =
  | { op: "hello"; protocol: number }
  | { op: "apply"; cmd: WireCmd; label?: string; issuer?: Issuer }
  | { op: "undo" | "redo" | "end_group" | "commit_merge" | "snapshot" | "new" | "shutdown"; issuer?: Issuer }
  | { op: "begin_group"; label: string; issuer?: Issuer }
  | { op: "set_transforms"; cmds: WireCmd[]; merge_key?: number; label?: string; issuer?: Issuer }
  | { op: "transform_about"; ids: NodeId[]; rot_deg?: Vec3; scale?: number; pivot?: Vec3; merge_key?: number; label?: string; issuer?: Issuer }
  | { op: "select"; ids: NodeId[] }
  | { op: "save"; path?: string }
  | { op: "load"; path: string }
  | { op: "plugins"; dirs: string[] }
  | { op: "mirror_sync" }
  | { op: "query"; name?: string; parent?: NodeId; limit?: number }
  | { op: "stats" }
  | { op: "screenshot"; path: string }
  | { op: "proposal_stage"; cmds: WireCmd[]; label?: string; min_clearance_m?: number; issuer?: Issuer }
  | { op: "apply_batch"; cmds: WireCmd[]; label?: string; issuer?: Issuer }
  | { op: "level_stage"; text: string; issuer?: Issuer }
  | { op: "terrain_stroke"; target: NodeId; brush: Brush; points: [number, number][]; radius: number; strength: number; preview?: boolean; issuer?: Issuer }
  | { op: "proposal_apply"; force?: boolean; issuer?: Issuer }
  | { op: "proposal_discard"; issuer?: Issuer }
  | { op: "prefab_create"; ids: NodeId[]; path: string; issuer?: Issuer }
  | { op: "prefab_place"; path: string; parent?: NodeId; pos?: Vec3; rot_deg?: Vec3; issuer?: Issuer }
  | { op: "prefab_apply" | "prefab_unpack"; ids: NodeId[]; issuer?: Issuer }
  | { op: "prefab_revert"; ids: NodeId[]; key?: string; issuer?: Issuer }
  | { op: "plugin_run"; plugin: string; command: string; args?: Record<string, unknown>; dirs?: string[] }
  | { op: "components" | "kinds" }
  | { op: "kind_scene"; kind: string }
  | { op: "component_add"; component: string; target?: NodeId; name?: string; parent?: NodeId; pos?: Vec3; label?: string; issuer?: Issuer }
  | { op: "component_set"; target: NodeId; component: string; field: string; value: FieldValue; merge_key?: number; label?: string; issuer?: Issuer }
  | { op: "component_remove"; target: NodeId; component: string; label?: string; issuer?: Issuer }
  | { op: "asset_settings"; target: number; dirs?: string[] }
  | { op: "asset_sources" }
  | { op: "asset_import"; path: string; kind?: string; dirs?: string[]; label?: string; issuer?: Issuer }
  | { op: "asset_reimport"; target: number; dirs?: string[]; label?: string; issuer?: Issuer }
  | { op: "asset_set"; target: number; field: string; value: FieldValue | null; dirs?: string[]; merge_key?: number; label?: string; issuer?: Issuer };

/** Result type per op. */
export interface ResultMap {
  hello: HelloResult;
  apply: ApplyResult;
  undo: EditResult;
  redo: EditResult;
  set_transforms: EditResult;
  transform_about: EditResult;
  begin_group: EditResult;
  end_group: EditResult;
  commit_merge: EditResult;
  snapshot: Snapshot;
  new: EditResult;
  select: { selection: NodeId[] };
  save: { path: string };
  load: Snapshot;
  plugins: PluginsResult;
  shutdown: Record<string, never>;
  mirror_sync: MirrorSyncResult;
  query: { nodes: DocNode[]; total: number };
  stats: LiveStats;
  screenshot: { path: string; width: number; height: number; frame: number };
  proposal_stage: Proposal;
  proposal_apply: EditResult;
  apply_batch: BatchResult;
  level_stage: LevelStageResult;
  terrain_stroke: StrokeResult;
  proposal_discard: Record<string, never>;
  prefab_create: ApplyResult;
  prefab_place: ApplyResult;
  prefab_apply: ApplyResult;
  prefab_unpack: ApplyResult;
  prefab_revert: ApplyResult;
  plugin_run: PluginRunResult;
  components: ComponentsResult;
  kinds: { kinds: KindInfo[] };
  kind_scene: Snapshot;
  component_add: ApplyResult;
  component_set: ApplyResult;
  component_remove: ApplyResult;
  asset_settings: AssetSettingsResult;
  asset_set: ApplyResult;
  asset_sources: { assets: AssetSource[] };
  asset_import: AssetImportResult;
  asset_reimport: AssetImportResult;
}

// ---- components (src/core/editor_components.odin) --------------------------

export type FieldType = "bool" | "int" | "float" | "string" | "vec3" | "choice";
export type FieldValue = boolean | number | string | Vec3;

export interface FieldSchema {
  name: string;
  type: FieldType;
  default: FieldValue;
  min?: number;
  max?: number;
  choices?: string[];
  help?: string;
}

export interface ComponentSchema {
  id: string;
  label: string;
  category: string;
  /** 2: 2D games, 3: 3D games, 0: both. */
  dims: number;
  system: string;
  doc: string;
  fields: FieldSchema[];
}

export interface ComponentsResult {
  components: ComponentSchema[];
  categories: string[];
}

/** A project kind (make new KIND=...). */
export interface KindInfo {
  kind: string;
  sample: string;
  dims: number;
  online: boolean;
  genre: string;
  scene: string;
  components: string[];
}

/** "@<id>": true marks a component; its fields are "<id>.<field>". */
export const COMPONENT_MARK = "@";
export const componentKey = (id: string, field: string) => `${id}.${field}`;

/** Components on a node, from its marker props. */
export function nodeComponents(n: DocNode): string[] {
  return n.props.filter((p) => p.key.startsWith(COMPONENT_MARK) && p.type === "bool" && p.value).map((p) => p.key.slice(1));
}

/** A plugin command's run (E6): one undo step issued by "plugin"; log lines from the plugin. */
export interface PluginRunResult extends EditResult {
  plugin: string;
  command: string;
  changed: boolean;
  log: string[];
}

/** Live link scene mirror: nodes the running game changed since the last sync (history-free). */
export interface MirrorSyncResult {
  live_revision: number;
  revision: number;
  nodes: DocNode[];
}

/** templar_valley `stats` host op. */
export interface LiveStats {
  frame: number;
  fps: number;
  width: number;
  height: number;
  quality: string;
  look: string;
  props: number;
  aggregates: number;
  nodes: number;
  [k: string]: number | string;
}

export type ErrorCode =
  | "bad_json"
  | "bad_request"
  | "unknown_op"
  | "version"
  | "refused"
  | "empty_history"
  | "group_open"
  | "no_group"
  | "bad_path"
  | "io"
  | "bad_file";

export interface ProtoError {
  code: ErrorCode | string;
  message: string;
}

export type Response<R = unknown> =
  | { id: number | null; ok: true; result: R }
  | { id: number | null; ok: false; error: ProtoError };

export type EdEvent =
  | { event: "apply" | "undo" | "redo"; issuer: Issuer; revision: number; cmd: WireCmd }
  | { event: "selection"; ids: NodeId[] }
  | { event: "reset" }
  | { event: "saved"; path: string }
  | { event: "proposal"; active: boolean }
  /** The undo history kept on disk: taken by `load` (problem ""), or why there is none. */
  | { event: "history"; steps: number; cursor: number; problem: string };

export const SCENE_EXT = ".vscene.json";

/** Wire fields for a typed property value (set_prop). */
export function propWire(p: Prop): Pick<WireCmd, "vtype" | "b" | "i" | "f" | "s" | "v"> {
  switch (p.type) {
    case "bool":
      return { vtype: "bool", b: p.value };
    case "int":
      return { vtype: "int", i: Math.trunc(p.value) };
    case "float":
      return { vtype: "float", f: p.value };
    case "string":
      return { vtype: "string", s: p.value };
    case "vec3":
      return { vtype: "vec3", v: p.value };
  }
}

export function defaultProp(key: string, type: PropType): Prop {
  switch (type) {
    case "bool":
      return { key, type, value: false };
    case "int":
      return { key, type, value: 0 };
    case "float":
      return { key, type, value: 0 };
    case "string":
      return { key, type, value: "" };
    case "vec3":
      return { key, type, value: [0, 0, 0] };
  }
}
