//! Shared helpers: console events, project path checks, streamed child processes.

use serde::Serialize;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;

/// One console line for the front end (`console` event).
#[derive(Debug, Clone, Serialize)]
pub struct ConsoleLine<'a> {
    pub source: &'a str, // build | play | edserver | studio
    pub stream: &'a str, // stdout | stderr | info
    pub text: &'a str,
}

pub fn console(app: &AppHandle, source: &str, stream: &str, text: &str) {
    let _ = app.emit("console", ConsoleLine { source, stream, text });
}

/// The project directory, refused unless it looks like a Void Engine project.
pub fn ensure_project(path: &str) -> Result<PathBuf, String> {
    let root = PathBuf::from(path);
    if !root.is_dir() || !root.join("Makefile").exists() {
        return Err(format!("{path} is not a project directory (no Makefile)"));
    }
    root.canonicalize().map_err(|e| e.to_string())
}

/// The game a project builds when it is a game folder made by `make new` /
/// tools/new-game.sh (a Makefile with `NAME := name`, no engine signature):
/// Studio plays it with `make build` and `./name`. None for the engine itself.
pub fn game_name(root: &Path) -> Option<String> {
    if root.join("src/core").is_dir() && root.join("examples").is_dir() {
        return None;
    }
    let text = std::fs::read_to_string(root.join("Makefile")).ok()?;
    let name = text.lines().find_map(|l| l.trim().strip_prefix("NAME"))?.trim_start();
    let name = name.strip_prefix(":=").or_else(|| name.strip_prefix("?=")).or_else(|| name.strip_prefix('='))?.trim();
    let ok = !name.is_empty() && name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_');
    ok.then(|| name.to_string())
}

/// True when the game folder's own sources read `--seed`. The genre starters do;
/// the plain 3d template does not, and it refuses options it does not know.
pub fn game_takes_seed(root: &Path) -> bool {
    let Ok(dir) = std::fs::read_dir(root) else { return false };
    dir.flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "odin"))
        .any(|p| std::fs::read_to_string(p).is_ok_and(|s| s.contains("\"--seed\"")))
}

/// The make target that builds `example`: `build` for a game folder, else the example's own.
pub fn build_target(root: &Path, example: &str) -> String {
    if game_name(root).as_deref() == Some(example) {
        "build".to_string()
    } else {
        example.to_string()
    }
}

/// Example names are directory names under examples/ (no paths, no shell), or
/// the game of a game folder (game_name).
pub fn ensure_example(root: &Path, name: &str) -> Result<(), String> {
    let ok = !name.is_empty()
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        && (root.join("examples").join(name).is_dir() || game_name(root).as_deref() == Some(name));
    if ok {
        Ok(())
    } else {
        Err(format!("unknown example {name:?}"))
    }
}

/// Runs a program in `dir`, streaming each output line to the console, and
/// returns its exit code (None = killed by a signal).
pub async fn run_streamed(
    app: &AppHandle,
    dir: &Path,
    program: &str,
    args: &[String],
    source: &str,
) -> Result<Option<i32>, String> {
    run_streamed_env(app, dir, program, args, source, &[]).await
}

/// run_streamed with extra environment variables (SDL_VIDEODRIVER=offscreen for engine frames).
pub async fn run_streamed_env(
    app: &AppHandle,
    dir: &Path,
    program: &str,
    args: &[String],
    source: &str,
    env: &[(&str, &str)],
) -> Result<Option<i32>, String> {
    console(app, source, "info", &format!("$ {} {}", program, args.join(" ")));
    let mut child = Command::new(program)
        .args(args)
        .envs(env.iter().copied())
        .current_dir(dir)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("cannot run {program}: {e}"))?;
    let out = child.stdout.take().ok_or("no stdout")?;
    let err = child.stderr.take().ok_or("no stderr")?;
    let (a1, a2) = (app.clone(), app.clone());
    let (s1, s2) = (source.to_string(), source.to_string());
    let t1 = tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(out).lines();
        while let Ok(Some(l)) = lines.next_line().await {
            console(&a1, &s1, "stdout", &l);
        }
    });
    let t2 = tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(err).lines();
        while let Ok(Some(l)) = lines.next_line().await {
            console(&a2, &s2, "stderr", &l);
        }
    });
    let status = child.wait().await.map_err(|e| e.to_string())?;
    let _ = t1.await;
    let _ = t2.await;
    console(app, source, "info", &format!("exit {}", status.code().map_or("signal".to_string(), |c| c.to_string())));
    Ok(status.code())
}

/// `make <target>` with streamed output. Targets are Makefile names only.
pub async fn make_target(app: &AppHandle, root: &Path, target: &str, source: &str) -> Result<Option<i32>, String> {
    if target.is_empty() || !target.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-') {
        return Err(format!("bad make target {target:?}"));
    }
    run_streamed(app, root, "make", &[target.to_string()], source).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seed_only_for_games_that_read_it() {
        let root = std::env::temp_dir().join(format!("voidengine-studio-seed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        assert!(!game_takes_seed(&root));
        std::fs::write(root.join("README.md"), "\"--seed\"").unwrap();
        std::fs::write(root.join("main.odin"), "case \"--shot\":").unwrap();
        assert!(!game_takes_seed(&root));
        std::fs::write(root.join("check.odin"), "case \"--seed\":").unwrap();
        assert!(game_takes_seed(&root));
        let _ = std::fs::remove_dir_all(&root);

        // the real sources: the plain 3d template has no --seed, a genre starter has
        let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        assert!(!game_takes_seed(&repo.join("templates/game")));
        assert!(game_takes_seed(&repo.join("examples/fps_arena")));
    }
}
