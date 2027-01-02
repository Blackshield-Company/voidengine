// Void Engine Studio shell: wires the document (useEditor, all edits through
// edserver), the panels, play-in-editor, menus and shortcuts.
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import "./App.css";
import {
  ed,
  getDefaultProjects,
  launchOptions,
  loadProject,
  listFiles,
  listPluginDirs,
  onConsole,
  onPlayExit,
  onWatchChange,
  openSource,
  pickProjectFolder,
  playStart,
  playStop,
  runMake,
  watchStart,
  watchStop,
  type ConsoleLine,
  type ProjectInfo,
} from "./api";
import { AgentPanel } from "./components/AgentPanel";
import { AssetBrowser } from "./components/AssetBrowser";
import { ConsolePanel, type ConsoleEntry } from "./components/ConsolePanel";
import { EngineFrame } from "./components/EngineFrame";
import { Hierarchy } from "./components/Hierarchy";
import { Inspector } from "./components/Inspector";
import { LevelBuilder } from "./components/LevelBuilder";
import { LevelPanel } from "./components/LevelPanel";
import { MenuBar, type Menu } from "./components/MenuBar";
import { NewProjectDialog } from "./components/NewProjectDialog";
import { RenderPanel } from "./components/RenderPanel";
import { CommandPalette, Prompt, type PaletteItem, type PromptSpec } from "./components/Overlays";
import { PluginsPanel } from "./components/PluginsPanel";
import { SceneView } from "./components/SceneView";
import { Toolbar } from "./components/Toolbar";
import { SCENE_EXT, propWire, type NodeId, type PluginsResult } from "./protocol";
import { BAKE_NODE_PRESETS, type BakeNodePreset } from "./bakeNodes";
import { duplicateBeside } from "./level/pieces";
import { LEVEL_START, LEVEL_TOOLS, type LevelState } from "./level/tools";
import { worldMatrices } from "./math3d";
import { useEditor } from "./useEditor";
import { useComponents } from "./useComponents";
import { PROVIDER_DEFAULTS, type AgentSettings, type Provider } from "./agent";
import { isTextTarget, matchChord } from "./util";

const MAX_CONSOLE = 5000;
const LIVE_LINK_PORT = 47800; // templar_valley --editor-link (src/core/editor_link.odin)
let consoleSeq = 0;

export default function App() {
  const [projects, setProjects] = useState<ProjectInfo[]>([]);
  const [project, setProject] = useState<ProjectInfo | null>(null);
  const [example, setExample] = useState("");
  const [lines, setLines] = useState<ConsoleEntry[]>([]);
  const [plugins, setPlugins] = useState<PluginsResult | null>(null);
  const [renaming, setRenaming] = useState<NodeId | null>(null);
  const [palette, setPalette] = useState(false);
  const [prompt, setPrompt] = useState<PromptSpec | null>(null);
  const [center, setCenter] = useState<"scene" | "level" | "engine">("scene");
  const [level, setLevelState] = useState<LevelState>(LEVEL_START);
  const setLevel = useCallback((p: Partial<LevelState>) => setLevelState((s) => ({ ...s, ...p })), []);
  const [bottom, setBottom] = useState<"console" | "assets" | "plugins" | "agent">("console");
  const [right, setRight] = useState<"inspector" | "render" | "builder" | "level">("inspector");
  // the Level tab brings its panel; leaving it brings the inspector back
  const showCenter = useCallback((c: "scene" | "level" | "engine") => {
    setCenter(c);
    setRight((r) => (c === "level" ? "level" : r === "level" ? "inspector" : r));
  }, []);
  const [newProj, setNewProj] = useState(false);
  const [playGen, setPlayGen] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const [watching, setWatching] = useState(false);
  const [agentLaunch, setAgentLaunch] = useState<{ settings: Partial<AgentSettings>; prompt: string | null } | null>(null);
  const [launch, setLaunch] = useState<{ attach: number | null; scene: string | null; select: string | null; stage: number }>({
    attach: null,
    scene: null,
    select: null,
    stage: 0,
  });

  const push = useCallback((l: ConsoleLine) => {
    setLines((prev) => {
      const next = [...prev, { ...l, n: ++consoleSeq }];
      return next.length > MAX_CONSOLE ? next.slice(next.length - MAX_CONSOLE) : next;
    });
  }, []);
  const log = useCallback((text: string, stream: "info" | "stderr" = "info") => push({ source: "studio", stream, text }), [push]);

  const editor = useEditor(project?.path ?? null, log);
  const schemas = useComponents(editor);
  const snap = editor.snap;
  const primary = snap?.selection[0] ?? 0;
  const node = snap?.nodes.find((n) => n.id === primary) ?? null;

  useEffect(() => {
    if (launch.stage === 1 && editor.connected && launch.attach) {
      setLaunch((l) => ({ ...l, stage: 2 }));
      void editor.attach(launch.attach).then((ok) => log(ok ? `attached to the live link on port ${launch.attach}` : "live link attach failed"));
    } else if (launch.stage === 1 && editor.connected && launch.scene) {
      setLaunch((l) => ({ ...l, stage: 2 }));
      void editor.load(launch.scene);
    }
    if (launch.stage === 2 && launch.select && (editor.ops.includes("mirror_sync") || launch.scene || project?.scene) && snap?.nodes.length) {
      const hit = snap.nodes.find((n) => n.name === launch.select);
      if (hit) {
        setLaunch((l) => ({ ...l, stage: 3 }));
        void editor.select([hit.id]).then(() => setTimeout(() => window.dispatchEvent(new Event("studio:frame-selection")), 300));
      }
    }
  }, [launch, editor, snap, log, project]);

  // ---- projects -----------------------------------------------------------
  const chooseProject = useCallback((p: ProjectInfo) => {
    setProject(p);
    setExample(p.game ?? (p.examples.includes("templar_valley") ? "templar_valley" : (p.examples[0] ?? "")));
  }, []);

  // a game folder opens with its editor scene (scenes/main.vscene.json), once per project
  const sceneLoaded = useRef<string | null>(null);
  useEffect(() => {
    if (!project?.scene || !editor.connected || launch.scene || launch.attach) return;
    if (sceneLoaded.current === project.path) return;
    sceneLoaded.current = project.path;
    // --select NAME with --project on a game folder: select once its scene is in
    void editor.load(project.scene).then(() => setLaunch((l) => (l.stage === 1 ? { ...l, stage: 2 } : l)));
  }, [project, editor, launch.scene, launch.attach]);

  // scripted startup (--project / --attach or --scene / --select / --tab), else the default scan
  useEffect(() => {
    void (async () => {
      const o = await launchOptions().catch(() => null);
      if (o?.agent_provider) {
        const p = o.agent_provider as Provider;
        setAgentLaunch({
          settings: { enabled: true, provider: p, ...PROVIDER_DEFAULTS[p], ...(o.agent_url ? { baseUrl: o.agent_url } : {}), ...(o.agent_model ? { model: o.agent_model } : {}) },
          prompt: o.agent_prompt,
        });
        setBottom("agent");
      }
      if (o?.tab === "engine" || o?.tab === "scene" || o?.tab === "level") showCenter(o.tab);
      if (o?.panel === "render" || o?.panel === "inspector") setRight(o.panel);
      if (o?.panel === "new_project") setNewProj(true);
      if (o?.project) {
        try {
          const p = await loadProject(o.project);
          setProjects([p]);
          chooseProject(p);
          setLaunch({ attach: o.attach, scene: o.scene, select: o.select, stage: 1 });
          return;
        } catch (e) {
          log(`--project ${o.project}: ${e}`, "stderr");
        }
      }
      getDefaultProjects().then(
        (found) => {
          setProjects(found);
          if (found.length) chooseProject(found[0]);
          else log("No engine folder found ($VOIDENGINE, this folder and its parents, ~/Projects); use Open… to pick it, or start Studio with --project DIR.");
        },
        (e) => log(`project scan failed: ${e}`, "stderr"),
      );
    })();
  }, [chooseProject, log, showCenter]);

  const addProject = async () => {
    try {
      const p = await pickProjectFolder();
      if (!p) return;
      setProjects((prev) => [...prev.filter((x) => x.path !== p.path), p]);
      chooseProject(p);
    } catch (e) {
      log(`open project: ${e}`, "stderr");
    }
  };

  // ---- plugins ------------------------------------------------------------
  const reloadPlugins = useCallback(async () => {
    if (!project || !editor.connected) return;
    try {
      const dirs = await listPluginDirs(project.path);
      setPlugins(dirs.length ? await ed({ op: "plugins", dirs }) : { plugins: [], problems: [] });
    } catch (e) {
      log(`plugins: ${e}`, "stderr");
    }
  }, [project, editor.connected, log]);
  useEffect(() => {
    void reloadPlugins();
  }, [reloadPlugins]);

  // ---- play / build / watch -------------------------------------------------
  const make = async (target: string) => {
    if (!project) return null;
    setBusy(true);
    try {
      return await runMake(project.path, target);
    } catch (e) {
      log(`make ${target}: ${e}`, "stderr");
      return null;
    } finally {
      setBusy(false);
    }
  };
  const play = async () => {
    if (!project || !example) return;
    setBusy(true);
    try {
      setPlayGen(await playStart(project.path, example));
    } catch (e) {
      log(`play: ${e}`, "stderr");
    } finally {
      setBusy(false);
    }
  };
  // Play with the editor live link: the game serves the document on
  // LIVE_LINK_PORT and the inspector edits it (look: sun, fog, exposure...)
  // in the running frame, with undo.
  const playLive = async () => {
    if (!project || !example) return;
    setBusy(true);
    try {
      setPlayGen(await playStart(project.path, example, ["--editor-link", String(LIVE_LINK_PORT)]));
    } catch (e) {
      log(`play: ${e}`, "stderr");
      return;
    } finally {
      setBusy(false);
    }
    if (await editor.attach(LIVE_LINK_PORT)) log(`live link: editing the running ${example}`, "info");
  };
  const stop = async () => {
    await playStop().catch((e) => log(`stop: ${e}`, "stderr"));
    setPlayGen(null);
  };
  const restart = async () => {
    await stop();
    await play();
  };
  const setWatch = async (on: boolean) => {
    if (!project || !example) return;
    try {
      if (on) await watchStart(project.path, example);
      else await watchStop();
      setWatching(on);
      log(on ? `hot reload: watching src/ and examples/${example}/` : "hot reload: off");
    } catch (e) {
      log(`watch: ${e}`, "stderr");
    }
  };
  // a different project or example ends the old watch
  useEffect(() => {
    setWatching(false);
    void watchStop();
  }, [project, example]);

  // latest values for event handlers registered once
  const live = useRef({ playGen, busy, restart, make, example, log });
  live.current = { playGen, busy, restart, make, example, log };

  useEffect(() => {
    const subs = [
      onConsole(push),
      onPlayExit(({ generation }) => setPlayGen((g) => (g === generation ? null : g))),
      onWatchChange((paths) => {
        const l = live.current;
        l.log(`changed: ${paths.join(", ")}`);
        if (l.busy) return;
        if (l.playGen !== null) void l.restart();
        else void l.make(l.example);
      }),
    ];
    return () => subs.forEach((s) => void s.then((u) => u()));
  }, [push]);

  // ---- document actions ---------------------------------------------------
  const deleteSelection = async () => {
    if (!snap?.selection.length) return;
    const sel = new Set(snap.selection);
    const parentOf = new Map(snap.nodes.map((n) => [n.id, n.parent]));
    const underSelected = (id: NodeId) => {
      for (let p = parentOf.get(id) ?? 0, guard = 0; p && guard < 10000; p = parentOf.get(p) ?? 0, guard++) if (sel.has(p)) return true;
      return false;
    };
    const roots = snap.selection.filter((id) => !underSelected(id));
    if (roots.length === 1) {
      await editor.apply({ op: "delete_node", target: roots[0] }, "Delete");
      return;
    }
    await editor.beginGroup(`Delete ${roots.length} nodes`);
    for (const id of roots) await editor.apply({ op: "delete_node", target: id });
    await editor.endGroup();
  };

  const duplicateSelection = async () => {
    if (!snap?.selection.length) return;
    const d = duplicateBeside(snap.nodes, worldMatrices(snap.nodes), snap.selection, level.snap ? level.grid : 0);
    if (!d.count) return;
    const r = await editor.applyBatch(d.cmds, d.count > 1 ? `Duplicate ${d.count} nodes` : "Duplicate");
    if (r) await editor.select(d.made.map((i) => r.created[i]));
  };

  const saveAs = () =>
    setPrompt({
      title: `Save scene as (project-relative, ends in ${SCENE_EXT})`,
      value: snap?.path || `scenes/main${SCENE_EXT}`,
      onOk: (p) => void editor.save(p.endsWith(SCENE_EXT) ? p : p + SCENE_EXT),
    });
  const save = () => (snap?.path ? void editor.save() : saveAs());
  const open = async () => {
    if (!project) return;
    const files = await listFiles(project.path, [SCENE_EXT]).catch(() => []);
    setPrompt({ title: "Open scene", value: files[0]?.path ?? "", choices: files.map((f) => f.path), onOk: (p) => void editor.load(p) });
  };
  const openFileRef = (file: string, line: number, col: number) => {
    if (project) openSource(project.path, file, line, col).catch((e) => log(`open ${file}: ${e}`, "stderr"));
  };

  const h = snap?.history;
  const by = (issuer: string | undefined) => (issuer && issuer !== "ui" ? ` (${issuer})` : "");
  const undoLabel = h?.can_undo ? `Undo "${h.undo_label}"${by(h.undo_issuer)}` : "Undo";
  const redoLabel = h?.can_redo ? `Redo "${h.redo_label}"${by(h.redo_issuer)}` : "Redo";

  // ---- command table: menus, palette and shortcuts share it ---------------
  interface Action {
    id: string;
    label: string;
    shortcut?: string;
    alt?: string[];
    disabled?: boolean;
    text?: boolean; // also fires inside text fields
    run: () => void;
  }
  const pluginCommands: Action[] = useMemo(
    () =>
      (plugins?.plugins ?? []).flatMap((p) =>
        (p.manifest?.commands ?? []).map((c) => ({
          id: c.id,
          label: `${p.manifest?.name}: ${c.label}`,
          shortcut: c.shortcut || undefined,
          disabled: p.problems.length > 0,
          run: () => {
            const name = p.manifest?.name ?? "";
            const dir = p.path.includes("/") ? p.path.slice(0, p.path.lastIndexOf("/")) : ".";
            // an asset importer asks for the file; other commands work on the selection
            if ((p.manifest?.asset_types ?? []).some((a) => a.importer === c.id)) {
              setPrompt({ title: `${c.label}: file (relative to the project)`, value: "", onOk: (path) => void editor.runPlugin(name, c.id, dir, { path }) });
            } else {
              void editor.runPlugin(name, c.id, dir);
            }
          },
        })),
      ),
    [plugins, editor],
  );
  // a bake placement node (bakeNodes.ts): the node, then its props, then select it
  const createPreset = async (b: BakeNodePreset) => {
    const r = await editor.apply({ op: "create_node", parent: 0, name: b.name }, b.label);
    if (!r) return;
    for (const p of b.props) await editor.apply({ op: "set_prop", target: r.target, key: p.key, ...propWire(p) }, `Set ${p.key}`);
    editor.select([r.target]);
  };
  // a node with one component, placed at the root as one undo step
  const placeComponent = () =>
    setPrompt({
      title: "Place a node with a component",
      value: "",
      choices: schemas.components.map((c) => `${c.label} · ${c.category}`),
      onOk: (choice) => {
        const c = schemas.components.find((x) => choice.startsWith(`${x.label} ·`) || choice === x.id);
        if (!c) return;
        void ed({ op: "component_add", component: c.id, issuer: "ui" })
          .then((r) => editor.select([r.target]))
          .catch((e) => log(`place ${c.label}: ${e}`, "stderr"));
      },
    });
  const actions: Action[] = [
    { id: "file.new_project", label: "New project…", disabled: !project || !schemas.kinds.length, run: () => setNewProj(true) },
    { id: "file.new", label: "New scene", disabled: !editor.connected, run: () => void editor.newDoc() },
    { id: "file.open", label: "Open scene…", disabled: !editor.connected, run: () => void open() },
    { id: "file.save", label: "Save scene", shortcut: "Ctrl+S", text: true, disabled: !editor.connected, run: save },
    { id: "file.save_as", label: "Save scene as…", disabled: !editor.connected, run: saveAs },
    { id: "file.restart_server", label: "Restart document server", run: () => void editor.restart() },
    { id: "edit.undo", label: undoLabel, shortcut: "Ctrl+Z", disabled: !h?.can_undo, run: () => void editor.undo() },
    { id: "edit.redo", label: redoLabel, shortcut: "Ctrl+Shift+Z", alt: ["Ctrl+Y"], disabled: !h?.can_redo, run: () => void editor.redo() },
    { id: "edit.delete", label: "Delete", shortcut: "Delete", disabled: !primary, run: () => void deleteSelection() },
    { id: "edit.duplicate", label: "Duplicate", shortcut: "Ctrl+D", disabled: !primary, run: () => void duplicateSelection() },
    { id: "edit.rename", label: "Rename", shortcut: "F2", disabled: !primary, run: () => primary && setRenaming(primary) },
    { id: "edit.select_none", label: "Select none", shortcut: "Escape", disabled: !primary, run: () => void editor.select([]) },
    {
      id: "node.create",
      label: "Create node",
      disabled: !editor.connected,
      run: () => void editor.apply({ op: "create_node", parent: 0, name: "Node" }, "Create node").then((r) => r && editor.select([r.target])),
    },
    { id: "node.place_component", label: "Place component node…", disabled: !editor.connected || !schemas.components.length, run: placeComponent },
    ...BAKE_NODE_PRESETS.map((b) => ({
      id: b.id,
      label: b.label,
      disabled: !editor.connected,
      run: () => void createPreset(b),
    })),
    { id: "play.play", label: "Play", shortcut: "F5", text: true, disabled: !example || busy || playGen !== null, run: () => void play() },
    { id: "play.live", label: "Play with live link", disabled: !example || busy || playGen !== null, run: () => void playLive() },
    { id: "play.attach", label: `Attach to running game (:${LIVE_LINK_PORT})`, run: () => void editor.attach(LIVE_LINK_PORT, 1) },
    { id: "play.stop", label: "Stop", shortcut: "Shift+F5", text: true, disabled: playGen === null, run: () => void stop() },
    { id: "play.restart", label: "Rebuild + restart", disabled: !example || busy, run: () => void restart() },
    { id: "play.watch", label: watching ? "Hot reload: off" : "Hot reload: on", disabled: !example, run: () => void setWatch(!watching) },
    { id: "view.scene", label: "Scene view", run: () => showCenter("scene") },
    { id: "view.level", label: "Level: block out and sculpt", run: () => showCenter("level") },
    { id: "view.engine", label: "Engine frame", run: () => showCenter("engine") },
    // plain letters: only while the Level tab is open
    ...LEVEL_TOOLS.map((t) => ({
      id: `level.${t.id}`,
      label: `Level tool: ${t.label}`,
      shortcut: center === "level" ? t.key : undefined,
      run: () => {
        showCenter("level");
        setLevel({ tool: t.id });
      },
    })),
    { id: "view.console", label: "Console", run: () => setBottom("console") },
    { id: "view.assets", label: "Assets", run: () => setBottom("assets") },
    { id: "view.plugins", label: "Plugins", run: () => setBottom("plugins") },
    { id: "view.agent", label: "Agent", run: () => setBottom("agent") },
    { id: "view.inspector", label: "Inspector", run: () => setRight("inspector") },
    { id: "view.render", label: "Render settings", run: () => setRight("render") },
    { id: "view.builder", label: "Level Builder", run: () => setRight("builder") },
    { id: "proposal.apply", label: "Apply proposal", disabled: !snap?.proposal?.oracle.ok, run: () => void editor.applyProposal() },
    { id: "proposal.discard", label: "Discard proposal", disabled: !snap?.proposal, run: () => void editor.discardProposal() },
    { id: "tools.palette", label: "Command palette", shortcut: "Ctrl+P", text: true, run: () => setPalette(true) },
    { id: "tools.reload_plugins", label: "Reload plugins", run: () => void reloadPlugins() },
    ...["check", "test", "all", "shared", "clean"].map((t) => ({ id: `build.${t}`, label: `make ${t}`, disabled: !project || busy, run: () => void make(t) })),
    ...pluginCommands,
  ];
  const byId = new Map(actions.map((a) => [a.id, a]));
  const item = (id: string) => {
    const a = byId.get(id)!;
    return { label: a.label, shortcut: a.shortcut, disabled: a.disabled, run: a.run };
  };

  const actionsRef = useRef(actions);
  actionsRef.current = actions;
  const modal = palette || prompt !== null || newProj;
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (modal) return;
      const inText = isTextTarget(e.target);
      for (const a of actionsRef.current) {
        const chords = [a.shortcut, ...(a.alt ?? [])].filter(Boolean) as string[];
        if (!chords.some((c) => matchChord(c, e))) continue;
        if (inText && !a.text) return; // let the field handle Ctrl+Z, Delete, ...
        e.preventDefault();
        if (!a.disabled) a.run();
        return;
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [modal]);

  const menus: Menu[] = [
    { label: "File", items: [item("file.new_project"), "-", item("file.new"), item("file.open"), item("file.save"), item("file.save_as"), "-", item("file.restart_server")] },
    {
      label: "Edit",
      items: [
        item("edit.undo"),
        item("edit.redo"),
        "-",
        item("edit.duplicate"),
        item("edit.rename"),
        item("edit.delete"),
        item("edit.select_none"),
        "-",
        item("node.create"),
        item("node.place_component"),
        ...BAKE_NODE_PRESETS.map((b) => item(b.id)),
        "-",
        item("proposal.apply"),
        item("proposal.discard"),
      ],
    },
    { label: "View", items: [item("view.scene"), item("view.level"), item("view.engine"), "-", item("view.console"), item("view.assets"), item("view.plugins"), "-", item("view.inspector"), item("view.render"), item("view.builder")] },
    { label: "Play", items: [item("play.play"), item("play.live"), item("play.attach"), item("play.stop"), item("play.restart"), item("play.watch")] },
    { label: "Build", items: ["check", "test", "all", "shared", "clean"].map((t) => item(`build.${t}`)) },
    { label: "Tools", items: [item("tools.palette"), item("tools.reload_plugins")] },
  ];

  const paletteItems: PaletteItem[] = actions.map((a) => ({ id: a.id, label: a.label, hint: a.shortcut, disabled: a.disabled, run: a.run }));

  return (
    <div className="studio">
      <MenuBar
        menus={menus}
        right={
          <span className={`status ${editor.connected ? "good" : "bad"}`}>
            {snap?.path || "untitled"}
            {snap?.dirty ? " *" : ""} · {editor.connected ? "document server ok" : "document server offline"}
          </span>
        }
      />
      <Toolbar
        projects={projects}
        project={project}
        onProject={chooseProject}
        onAddProject={() => void addProject()}
        example={example}
        onExample={setExample}
        playing={playGen !== null}
        busy={busy}
        watching={watching}
        onPlay={() => void play()}
        onStop={() => void stop()}
        onRestart={() => void restart()}
        onWatch={(on) => void setWatch(on)}
        onMake={(t) => void make(t)}
      />
      <div className={`workspace ${bottom === "agent" ? "tall-bottom" : ""}`}>
        <aside className="left panel">
          <h2>Hierarchy</h2>
          <Hierarchy editor={editor} renaming={renaming} setRenaming={setRenaming} onDelete={() => void deleteSelection()} />
        </aside>
        <main className="center panel">
          <div className="tabs">
            <button className={center === "scene" ? "active" : ""} onClick={() => showCenter("scene")}>
              Scene
            </button>
            <button className={center === "level" ? "active" : ""} onClick={() => showCenter("level")} title="Block out and sculpt the level">
              Level
            </button>
            <button className={center === "engine" ? "active" : ""} onClick={() => showCenter("engine")}>
              Engine frame
            </button>
          </div>
          {center !== "engine" ? <SceneView editor={editor} level={center === "level" ? level : null} /> : <EngineFrame projectPath={project?.path ?? null} example={example} log={log} />}
        </main>
        <aside className="right panel">
          <div className="tabs">
            {center === "level" && (
              <button className={right === "level" ? "active" : ""} onClick={() => setRight("level")}>
                Tools
              </button>
            )}
            <button className={right === "inspector" ? "active" : ""} onClick={() => setRight("inspector")}>
              Inspector
            </button>
            <button className={right === "render" ? "active" : ""} onClick={() => setRight("render")}>
              Render
            </button>
            <button className={right === "builder" ? "active" : ""} onClick={() => setRight("builder")}>
              Level Builder
            </button>
          </div>
          {right === "level" && (
            <LevelPanel editor={editor} state={level} set={setLevel} onDuplicate={() => void duplicateSelection()} onDelete={() => void deleteSelection()} more={pluginCommands} />
          )}
          {right === "inspector" && <Inspector editor={editor} node={node} schemas={schemas} log={log} />}
          {right === "render" && <RenderPanel editor={editor} schemas={schemas} log={log} />}
          {right === "builder" && <LevelBuilder editor={editor} node={node} />}
        </aside>
        <section className="bottom panel">
          <div className="tabs">
            {(["console", "assets", "plugins", "agent"] as const).map((t) => (
              <button key={t} className={bottom === t ? "active" : ""} onClick={() => setBottom(t)}>
                {t[0].toUpperCase() + t.slice(1)}
              </button>
            ))}
          </div>
          {bottom === "console" && <ConsolePanel lines={lines} onClear={() => setLines([])} onOpen={openFileRef} />}
          {bottom === "assets" && <AssetBrowser editor={editor} projectPath={project?.path ?? null} plugins={plugins?.plugins ?? []} />}
          {bottom === "plugins" && <PluginsPanel result={plugins} onReload={() => void reloadPlugins()} />}
          {bottom === "agent" && <AgentPanel editor={editor} log={log} initial={agentLaunch} waitSelection={launch.select !== null ? launch.stage < 3 || !snap?.selection.length : launch.stage === 0 || (launch.attach !== null && launch.stage < 2)} />}
        </section>
      </div>
      {palette && <CommandPalette items={paletteItems} onClose={() => setPalette(false)} />}
      {prompt && <Prompt spec={prompt} onClose={() => setPrompt(null)} />}
      {newProj && schemas.kinds.length > 0 && (
        <NewProjectDialog
          kinds={schemas.kinds}
          fromProject={project?.path ?? null}
          log={log}
          onClose={() => setNewProj(false)}
          onCreated={(p) => {
            setProjects((prev) => [...prev.filter((x) => x.path !== p.path), p]);
            chooseProject(p);
          }}
        />
      )}
    </div>
  );
}
