//! Play-in-editor, source watching, the engine frame and project file listing.
//!
//! The game runs as a plain child process (std::process, one reader thread per
//! stream, one monitor thread) so stop can kill it at any time. Output goes to
//! the console as `play` lines; `play-exit` reports the exit code. The watcher
//! polls source mtimes once a second and emits `watch-change`; the front end
//! decides whether to rebuild and restart.

use crate::proc_util::{build_target, console, ensure_example, ensure_project, game_name, game_takes_seed, make_target, run_streamed_env};
use serde::Serialize;
use serde_json::json;
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};
use tauri::{AppHandle, Emitter, State};

struct Running {
    generation: u64,
    child: Arc<Mutex<Child>>,
}

#[derive(Default)]
pub struct Play {
    running: Mutex<Option<Running>>,
    generation: Mutex<u64>,
    watch_stop: Mutex<Option<Arc<AtomicBool>>>,
    shots_dir: Mutex<Option<PathBuf>>,
}

fn stop_running(state: &Play) {
    let taken = state.running.lock().ok().and_then(|mut r| r.take());
    if let Some(run) = taken {
        if let Ok(mut child) = run.child.lock() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// Builds the example with make, then runs `./<example> <args>` in the project.
/// Returns the play generation (carried by `play-exit`).
#[tauri::command]
pub async fn play_start(
    app: AppHandle,
    state: State<'_, Play>,
    project_path: String,
    example: String,
    args: Vec<String>,
) -> Result<u64, String> {
    let root = ensure_project(&project_path)?;
    ensure_example(&root, &example)?;
    stop_running(&state);
    let code = make_target(&app, &root, &build_target(&root, &example), "build").await?;
    if code != Some(0) {
        return Err(format!("make {example} failed (see console)"));
    }
    let bin = root.join(&example);
    console(&app, "play", "info", &format!("$ ./{example} {}", args.join(" ")));
    let mut child = Command::new(&bin)
        .args(&args)
        .current_dir(&root)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot start {}: {e}", bin.display()))?;
    for (stream, reader) in [
        ("stdout", child.stdout.take().map(|s| Box::new(s) as Box<dyn std::io::Read + Send>)),
        ("stderr", child.stderr.take().map(|s| Box::new(s) as Box<dyn std::io::Read + Send>)),
    ] {
        if let Some(r) = reader {
            let a = app.clone();
            std::thread::spawn(move || {
                for line in BufReader::new(r).lines().map_while(Result::ok) {
                    console(&a, "play", stream, &line);
                }
            });
        }
    }
    let generation = {
        let mut g = state.generation.lock().map_err(|_| "lock poisoned")?;
        *g += 1;
        *g
    };
    let child = Arc::new(Mutex::new(child));
    let watched = child.clone();
    let a = app.clone();
    std::thread::spawn(move || loop {
        let status = match watched.lock() {
            Ok(mut c) => c.try_wait(),
            Err(_) => return,
        };
        match status {
            Ok(Some(s)) => {
                console(&a, "play", "info", &format!("game exited ({s})"));
                let _ = a.emit("play-exit", json!({ "generation": generation, "code": s.code() }));
                return;
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(150)),
            Err(_) => return,
        }
    });
    *state.running.lock().map_err(|_| "lock poisoned")? = Some(Running { generation, child });
    Ok(generation)
}

#[tauri::command]
pub fn play_stop(state: State<'_, Play>) -> Result<(), String> {
    stop_running(&state);
    Ok(())
}

/// Generation of the running game, if any.
#[tauri::command]
pub fn play_status(state: State<'_, Play>) -> Result<Option<u64>, String> {
    let r = state.running.lock().map_err(|_| "lock poisoned")?;
    Ok(r.as_ref().filter(|run| run.child.lock().map(|mut c| matches!(c.try_wait(), Ok(None))).unwrap_or(false)).map(|run| run.generation))
}

// ---------------------------------------------------------------------------
// Source watcher
// ---------------------------------------------------------------------------

const SOURCE_EXTS: [&str; 5] = ["odin", "vert", "frag", "glsl", "comp"];

fn scan_sources(dir: &Path, depth: usize, out: &mut HashMap<PathBuf, SystemTime>) {
    if depth == 0 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for e in entries.flatten() {
        let p = e.path();
        let name = e.file_name();
        let name = name.to_string_lossy();
        if name.starts_with('.') {
            continue;
        }
        let Ok(ft) = e.file_type() else { continue };
        if ft.is_dir() {
            if name != "assets" {
                scan_sources(&p, depth - 1, out);
            }
        } else if ft.is_file() {
            let is_src = p.extension().and_then(|x| x.to_str()).is_some_and(|x| SOURCE_EXTS.contains(&x));
            if is_src {
                if let Ok(m) = e.metadata().and_then(|m| m.modified()) {
                    out.insert(p, m);
                }
            }
        }
    }
}

/// Watches `src/` and `examples/<example>/` (source files, assets skipped) and
/// emits `watch-change` with the changed paths. Replaces any previous watch.
#[tauri::command]
pub fn watch_start(app: AppHandle, state: State<'_, Play>, project_path: String, example: String) -> Result<(), String> {
    let root = ensure_project(&project_path)?;
    ensure_example(&root, &example)?;
    watch_stop_inner(&state);
    let stop = Arc::new(AtomicBool::new(false));
    *state.watch_stop.lock().map_err(|_| "lock poisoned")? = Some(stop.clone());
    // a game folder: its own sources (the engine is a separate checkout)
    let dirs = if game_name(&root).is_some() { vec![root.clone()] } else { vec![root.join("src"), root.join("examples").join(&example)] };
    std::thread::spawn(move || {
        let snapshot = || {
            let mut m = HashMap::new();
            for d in &dirs {
                scan_sources(d, 8, &mut m);
            }
            m
        };
        let mut last = snapshot();
        while !stop.load(Ordering::Relaxed) {
            std::thread::sleep(Duration::from_millis(1000));
            let now = snapshot();
            if now != last {
                let mut changed: Vec<String> = now
                    .iter()
                    .filter(|(p, t)| last.get(*p) != Some(*t))
                    .map(|(p, _)| p.strip_prefix(&root).unwrap_or(p).to_string_lossy().into_owned())
                    .collect();
                changed.extend(last.keys().filter(|p| !now.contains_key(*p)).map(|p| p.strip_prefix(&root).unwrap_or(p).to_string_lossy().into_owned()));
                changed.sort();
                changed.truncate(20);
                if !stop.load(Ordering::Relaxed) {
                    let _ = app.emit("watch-change", json!({ "paths": changed }));
                }
                last = now;
            }
        }
    });
    Ok(())
}

fn watch_stop_inner(state: &Play) {
    if let Some(flag) = state.watch_stop.lock().ok().and_then(|mut w| w.take()) {
        flag.store(true, Ordering::Relaxed);
    }
}

#[tauri::command]
pub fn watch_stop(state: State<'_, Play>) -> Result<(), String> {
    watch_stop_inner(&state);
    Ok(())
}

// ---------------------------------------------------------------------------
// Engine frame: the example's own renderer writes its look-test shots
// ---------------------------------------------------------------------------

/// True when the example accepts `--shots DIR` (templar_valley does).
#[tauri::command]
pub fn example_supports_shots(project_path: String, example: String) -> Result<bool, String> {
    let root = ensure_project(&project_path)?;
    ensure_example(&root, &example)?;
    if game_name(&root).is_some() {
        // 3D game folders: `make shot` renders one frame offscreen to shot.ppm
        let mk = std::fs::read_to_string(root.join("Makefile")).unwrap_or_default();
        return Ok(mk.contains("--shot shot.ppm"));
    }
    let main = std::fs::read_to_string(root.join("examples").join(&example).join("main.odin")).unwrap_or_default();
    Ok(main.contains("\"--shots\""))
}

/// Builds the example and runs `./<example> --shots <tmp> --size WxH`. The game
/// opens its own window for the few frames it renders, so this only runs when
/// the user asks. Returns the shot file names (PPM), sorted.
#[tauri::command]
pub async fn engine_frame(
    app: AppHandle,
    state: State<'_, Play>,
    project_path: String,
    example: String,
    size: String,
) -> Result<Vec<String>, String> {
    let root = ensure_project(&project_path)?;
    ensure_example(&root, &example)?;
    let dims: Vec<&str> = size.split('x').collect();
    if dims.len() != 2 || dims.iter().any(|d| d.is_empty() || d.len() > 5 || !d.chars().all(|c| c.is_ascii_digit())) {
        return Err(format!("bad size {size:?} (want WxH)"));
    }
    if make_target(&app, &root, &build_target(&root, &example), "build").await? != Some(0) {
        return Err(format!("make {example} failed (see console)"));
    }
    let dir = std::env::temp_dir().join(format!("voidengine-studio-shots-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let bin = root.join(&example).to_string_lossy().into_owned();
    // a game folder renders one frame offscreen (no window) from its scene's
    // render settings; the engine examples write their look-test set
    let (args, env): (Vec<String>, Vec<(&str, &str)>) = if game_name(&root).is_some() {
        let shot = dir.join("frame.ppm").to_string_lossy().into_owned();
        let mut args: Vec<String> = vec!["--shot".into(), shot, "--size".into(), size];
        if game_takes_seed(&root) {
            args.splice(0..0, ["--seed".into(), "1".into()]);
        }
        (args, vec![("SDL_VIDEODRIVER", "offscreen")])
    } else {
        (vec!["--shots".to_string(), dir.to_string_lossy().into_owned(), "--size".to_string(), size], vec![])
    };
    let code = run_streamed_env(&app, &root, &bin, &args, "play", &env).await?;
    if code != Some(0) {
        return Err(format!("{example} --shots exited with {code:?} (see console)"));
    }
    let mut names: Vec<String> = std::fs::read_dir(&dir)
        .map_err(|e| e.to_string())?
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.ends_with(".ppm"))
        .collect();
    names.sort();
    *state.shots_dir.lock().map_err(|_| "lock poisoned")? = Some(dir);
    Ok(names)
}

/// Raw bytes of one shot from the last `engine_frame` (binary IPC, parsed as
/// PPM by the front end).
#[tauri::command]
pub fn read_shot(state: State<'_, Play>, name: String) -> Result<tauri::ipc::Response, String> {
    if name.contains('/') || name.contains("..") || !name.ends_with(".ppm") {
        return Err("bad shot name".into());
    }
    let dir = state.shots_dir.lock().map_err(|_| "lock poisoned")?.clone().ok_or("no shots yet")?;
    let bytes = std::fs::read(dir.join(name)).map_err(|e| e.to_string())?;
    Ok(tauri::ipc::Response::new(bytes))
}

// ---------------------------------------------------------------------------
// Project files
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize)]
pub struct FileEntry {
    pub path: String, // project-relative, '/' separated
    pub size: u64,
}

const SKIP_DIRS: [&str; 5] = ["node_modules", "target", "studio", "dist", "progress"];
const MAX_FILES: usize = 5000;

fn walk(root: &Path, dir: &Path, depth: usize, suffixes: &[String], out: &mut Vec<FileEntry>) {
    if depth == 0 || out.len() >= MAX_FILES {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = entries.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let name = e.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let p = e.path();
        let Ok(meta) = std::fs::metadata(&p) else { continue }; // follows symlinks (fetched assets)
        if meta.is_dir() {
            if !SKIP_DIRS.contains(&name.as_str()) {
                walk(root, &p, depth - 1, suffixes, out);
            }
        } else if meta.is_file() {
            let lower = name.to_ascii_lowercase();
            if suffixes.iter().any(|s| lower.ends_with(s.as_str())) {
                let rel = p.strip_prefix(root).unwrap_or(&p).to_string_lossy().replace('\\', "/");
                out.push(FileEntry { path: rel, size: meta.len() });
                if out.len() >= MAX_FILES {
                    return;
                }
            }
        }
    }
}

/// Project files whose names end in one of `suffixes` (e.g. ".glb",
/// ".vscene.json"), skipping dot dirs, build output and the studio itself.
#[tauri::command]
pub fn list_files(project_path: String, suffixes: Vec<String>) -> Result<Vec<FileEntry>, String> {
    let root = ensure_project(&project_path)?;
    let suffixes: Vec<String> = suffixes.into_iter().map(|s| s.to_ascii_lowercase()).filter(|s| !s.is_empty()).collect();
    let mut out = Vec::new();
    walk(&root, &root, 8, &suffixes, &mut out);
    Ok(out)
}

/// Plugin directories that exist in the project.
#[tauri::command]
pub fn list_plugin_dirs(project_path: String) -> Result<Vec<String>, String> {
    let root = ensure_project(&project_path)?;
    Ok(["examples/plugins", "plugins", "editor/plugins"]
        .iter()
        .filter(|d| root.join(d).is_dir())
        .map(|d| d.to_string())
        .collect())
}

fn on_path(program: &str) -> bool {
    std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).any(|d| d.join(program).is_file()))
        .unwrap_or(false)
}

/// Opens `file` (project-relative, from a `file(line:col)` console line) in the
/// user's editor: $VOIDENGINE_EDITOR (gets `file:line:col`), else VS Code's
/// `code -g`, else xdg-open.
#[tauri::command]
pub fn open_source(project_path: String, file: String, line: u32, col: u32) -> Result<(), String> {
    let root = ensure_project(&project_path)?;
    let path = root.join(&file).canonicalize().map_err(|e| format!("{file}: {e}"))?;
    if !path.starts_with(&root) {
        return Err("file is outside the project".into());
    }
    let target = format!("{}:{line}:{col}", path.display());
    let mut cmd = if let Some(editor) = std::env::var("VOIDENGINE_EDITOR").ok().filter(|s| !s.trim().is_empty()) {
        let mut parts = editor.split_whitespace();
        let mut c = Command::new(parts.next().unwrap_or("xdg-open"));
        c.args(parts).arg(&target);
        c
    } else if on_path("code") {
        let mut c = Command::new("code");
        c.arg("-g").arg(&target);
        c
    } else {
        let mut c = Command::new("xdg-open");
        c.arg(&path);
        c
    };
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    cmd.spawn().map(|_| ()).map_err(|e| e.to_string())
}

/// `make <target>` with output streamed to the console; returns the exit code.
#[tauri::command]
pub async fn run_make(app: AppHandle, project_path: String, target: String) -> Result<Option<i32>, String> {
    let root = ensure_project(&project_path)?;
    make_target(&app, &root, &target, "build").await
}
