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

/// Example names are directory names under examples/ (no paths, no shell).
pub fn ensure_example(root: &Path, name: &str) -> Result<(), String> {
    let ok = !name.is_empty()
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        && root.join("examples").join(name).is_dir();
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
    console(app, source, "info", &format!("$ {} {}", program, args.join(" ")));
    let mut child = Command::new(program)
        .args(args)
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
