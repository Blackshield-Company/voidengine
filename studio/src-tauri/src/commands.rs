use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::Mutex;
use tauri::{AppHandle, Manager};
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_shell::ShellExt;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectInfo {
    pub name: String,
    pub path: String,
    pub examples: Vec<String>,
    pub has_makefile: bool,
    pub has_tests: bool,
    /// A game folder made by `make new`: the game it builds (played with make build + ./game).
    pub game: Option<String>,
    /// The editor scene a game folder opens with (scenes/main.vscene.json), when present.
    pub scene: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommandOutput {
    pub stdout: String,
    pub stderr: String,
    pub success: bool,
    pub exit_code: Option<i32>,
}

pub struct StudioState {
    pub current_project: Mutex<Option<ProjectInfo>>,
}

impl Default for StudioState {
    fn default() -> Self {
        StudioState {
            current_project: Mutex::new(None),
        }
    }
}

impl StudioState {
    pub fn set_project(&self, project: ProjectInfo) {
        if let Ok(mut guard) = self.current_project.lock() {
            *guard = Some(project);
        }
    }
}

#[tauri::command]
pub async fn pick_project_folder(app: AppHandle) -> Result<Option<ProjectInfo>, String> {
    let folder = app
        .dialog()
        .file()
        .blocking_pick_folder()
        .ok_or("No folder selected")?;

    let path = folder.as_path().map(|p| p.to_path_buf()).unwrap_or_default();
    if path.as_os_str().is_empty() {
        return Ok(None);
    }
    if let Some(state) = app.try_state::<StudioState>() {
        if let Ok(project) = scan_project(path.clone()) {
            if let Some(ref p) = project {
                state.set_project(p.clone());
            }
            return Ok(project);
        }
    }
    scan_project(path)
}

#[tauri::command]
pub async fn load_project(path: String) -> Result<ProjectInfo, String> {
    scan_project(PathBuf::from(path))?.ok_or_else(|| "Not a valid VoidEngine project".to_string())
}

fn scan_project(path: PathBuf) -> Result<Option<ProjectInfo>, String> {
    if !path.is_dir() {
        return Ok(None);
    }

    let makefile = path.join("Makefile").exists();
    let tests_dir = path.join("tests").is_dir();
    let src_core = path.join("src/core").is_dir();
    let examples_dir = path.join("examples").is_dir();

    if !src_core || !examples_dir {
        if !makefile {
            return Ok(None);
        }
    }

    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("unknown")
        .to_string();

    let game = crate::proc_util::game_name(&path);
    let examples = if let Some(g) = &game {
        vec![g.clone()]
    } else if examples_dir {
        let mut v = std::fs::read_dir(path.join("examples"))
            .map_err(|e| e.to_string())?
            .filter_map(|entry| entry.ok())
            .filter(|entry| entry.path().is_dir())
            .filter_map(|entry| entry.file_name().into_string().ok())
            .collect::<Vec<_>>();
        v.sort();
        v
    } else {
        Vec::new()
    };
    let scene = path.join("scenes/main.vscene.json").is_file().then(|| "scenes/main.vscene.json".to_string());

    Ok(Some(ProjectInfo {
        name,
        path: path.to_string_lossy().to_string(),
        examples,
        has_makefile: makefile,
        has_tests: tests_dir,
        game,
        scene,
    }))
}

/// New Project: `tools/new-game.sh NAME --kind KIND --dir DIR [--title T]`
/// from the engine of `from_project` (the engine itself, or the engine a game
/// folder builds against), output streamed to the console; returns the new
/// project. Same code path as `make new`.
#[tauri::command]
pub async fn new_project(
    app: AppHandle,
    from_project: String,
    name: String,
    kind: String,
    dir: String,
    title: String,
) -> Result<ProjectInfo, String> {
    let root = crate::proc_util::ensure_project(&from_project)?;
    let engine = crate::edserver::engine_dirs(&root, std::env::var_os("VOIDENGINE").map(PathBuf::from))
        .into_iter()
        .find(|d| has_voidengine_signature(d) && d.join("tools/new-game.sh").is_file())
        .ok_or("no engine checkout found for this project (set VOIDENGINE)")?;
    let name_ok = name.chars().next().is_some_and(|c| c.is_ascii_lowercase())
        && name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_');
    if !name_ok {
        return Err("the name must be lowercase letters, digits and _, starting with a letter".into());
    }
    if kind.is_empty() || !kind.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit()) {
        return Err(format!("bad kind {kind:?}"));
    }
    let target = if dir.trim().is_empty() { engine.parent().unwrap_or(&engine).join(&name) } else { PathBuf::from(dir.trim()) };
    let mut args = vec![
        engine.join("tools/new-game.sh").to_string_lossy().into_owned(),
        name.clone(),
        "--kind".into(),
        kind,
        "--dir".into(),
        target.to_string_lossy().into_owned(),
    ];
    if !title.trim().is_empty() {
        args.push("--title".into());
        args.push(title.trim().to_string());
    }
    let code = crate::proc_util::run_streamed(&app, &engine, "sh", &args, "build").await?;
    if code != Some(0) {
        return Err("new-game.sh failed (see console)".into());
    }
    let project = scan_project(target)?.ok_or("the new project folder is not a project")?;
    if let Some(state) = app.try_state::<StudioState>() {
        state.set_project(project.clone());
    }
    Ok(project)
}

#[tauri::command]
pub async fn run_command(
    app: AppHandle,
    project_path: String,
    command: String,
) -> Result<CommandOutput, String> {
    let path = PathBuf::from(project_path);
    if !path.is_dir() {
        return Err("Project path does not exist".to_string());
    }

    let cmd = app
        .shell()
        .command("sh")
        .arg("-c")
        .arg(&command)
        .current_dir(&path);

    let output = cmd.output().await.map_err(|e| e.to_string())?;

    Ok(CommandOutput {
        stdout: String::from_utf8_lossy(&output.stdout).to_string(),
        stderr: String::from_utf8_lossy(&output.stderr).to_string(),
        success: output.status.success(),
        exit_code: output.status.code(),
    })
}

#[tauri::command]
pub fn discover_projects_in_parent(path: String) -> Result<Vec<ProjectInfo>, String> {
    let parent = PathBuf::from(path)
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| PathBuf::from("."));

    let mut projects = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&parent) {
        for entry in entries.flatten() {
            if let Ok(Some(project)) = scan_project(entry.path()) {
                projects.push(project);
            }
        }
    }

    Ok(projects)
}

/// Strict VoidEngine signature: src/core + examples + Makefile all present.
fn has_voidengine_signature(path: &std::path::Path) -> bool {
    path.join("src/core").is_dir()
        && path.join("examples").is_dir()
        && path.join("Makefile").exists()
}

#[tauri::command]
pub fn get_default_projects() -> Result<Vec<ProjectInfo>, String> {
    let mut projects: Vec<ProjectInfo> = Vec::new();
    let mut seen: Vec<String> = Vec::new();

    // The engine this Studio belongs to comes first: $VOIDENGINE, then the
    // working folder and its parents (`npm run tauri:dev` runs in studio/), then
    // the folders above the executable (studio/src-tauri/target/release/).
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Some(v) = std::env::var_os("VOIDENGINE").map(PathBuf::from) {
        candidates.push(v);
    }
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd);
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            roots.push(dir.to_path_buf());
        }
    }
    for root in roots {
        for dir in root.ancestors().take(6) {
            if has_voidengine_signature(dir) {
                candidates.push(dir.to_path_buf());
                break;
            }
        }
    }

    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Ok(projects);
    };

    // Direct candidates — Linux is case-sensitive, so check both casings.
    candidates.push(home.join("Projects/active/voidengine"));
    candidates.push(home.join("projects/active/voidengine"));

    // Search ~/Projects/*/* and ~/projects/*/* for the VoidEngine signature
    // (src/core + examples + Makefile).
    for base in [home.join("Projects"), home.join("projects")] {
        if let Ok(level1) = std::fs::read_dir(&base) {
            for e1 in level1.flatten() {
                let p1 = e1.path();
                if !p1.is_dir() {
                    continue;
                }
                if let Ok(level2) = std::fs::read_dir(&p1) {
                    for e2 in level2.flatten() {
                        let p2 = e2.path();
                        if p2.is_dir() && has_voidengine_signature(&p2) {
                            candidates.push(p2);
                        }
                    }
                }
            }
        }
    }

    for path in candidates {
        let key = path.to_string_lossy().to_string();
        if seen.contains(&key) {
            continue;
        }
        seen.push(key);
        if let Ok(Some(project)) = scan_project(path) {
            projects.push(project);
        }
    }
    Ok(projects)
}

/// Scripted startup (docs/EDITOR-ROADMAP.md): `voidengine-studio --project DIR
/// --attach PORT --select NAME [--tab scene|level|engine|agent]` opens DIR, attaches
/// to the game's live link on 127.0.0.1:PORT and selects the first node whose
/// name is NAME; `--scene PATH` instead loads a project-relative scene into the
/// offline document. Used for unattended captures; every field is optional.
#[derive(Debug, Default, Clone, serde::Serialize, PartialEq)]
pub struct LaunchOptions {
    pub project: Option<String>,
    pub attach: Option<u16>,
    pub scene: Option<String>,
    pub select: Option<String>,
    pub tab: Option<String>,
    /// Right or modal panel to open: inspector | render | new_project.
    pub panel: Option<String>,
    /// Agent panel for this session: provider (anthropic | openai | local), base URL, model, prompt to send.
    pub agent_provider: Option<String>,
    pub agent_url: Option<String>,
    pub agent_model: Option<String>,
    pub agent_prompt: Option<String>,
}

pub fn parse_launch_options<I: IntoIterator<Item = String>>(args: I) -> LaunchOptions {
    let mut o = LaunchOptions::default();
    let mut it = args.into_iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--project" => o.project = it.next(),
            "--attach" => o.attach = it.next().and_then(|v| v.parse().ok()),
            "--scene" => o.scene = it.next(),
            "--select" => o.select = it.next(),
            "--tab" => o.tab = it.next(),
            "--panel" => o.panel = it.next(),
            "--agent-provider" => o.agent_provider = it.next(),
            "--agent-url" => o.agent_url = it.next(),
            "--agent-model" => o.agent_model = it.next(),
            "--agent-prompt" => o.agent_prompt = it.next(),
            _ => {}
        }
    }
    o
}

#[tauri::command]
pub fn launch_options() -> LaunchOptions {
    parse_launch_options(std::env::args().skip(1))
}

#[cfg(test)]
mod launch_tests {
    use super::*;
    #[test]
    fn parses_flags() {
        let o = parse_launch_options(["--project", "/p", "--attach", "47800", "--select", "Building 3", "--x"].map(String::from));
        assert_eq!(o.project.as_deref(), Some("/p"));
        assert_eq!(o.attach, Some(47800));
        assert_eq!(o.select.as_deref(), Some("Building 3"));
        assert_eq!(parse_launch_options(["--attach", "nope"].map(String::from)).attach, None);
        assert_eq!(parse_launch_options(["--scene", "scenes/level.vscene.json"].map(String::from)).scene.as_deref(), Some("scenes/level.vscene.json"));
    }
}
