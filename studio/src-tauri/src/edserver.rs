//! Owns the `edserver` child process (the authoritative editor document, see
//! docs/EDITOR-PROTOCOL.md) and forwards JSON line requests to it.
//!
//! Requests get a fresh id here and wait for the matching response line. Event
//! lines are re-emitted to the front end as the `ed-event` Tauri event; server
//! stderr goes out as `console` lines. When the process exits, pending requests
//! fail and `ed-exit` is emitted so the UI can offer a restart.

use crate::proc_util::{console, ensure_project, make_target};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex as StdMutex};
use tauri::{AppHandle, Emitter, State};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{oneshot, Mutex};

type Pending = Arc<StdMutex<HashMap<i64, oneshot::Sender<Value>>>>;

struct Conn {
    child: Child,
    stdin: ChildStdin,
    root: String,
    pending: Pending, // per process, so a dying old server cannot fail new requests
}

#[derive(Default)]
pub struct EdServer {
    conn: Mutex<Option<Conn>>,
    next_id: StdMutex<i64>,
    generation: StdMutex<u64>,
}

fn binary_path(root: &PathBuf) -> PathBuf {
    root.join("edserver")
}

/// Why edserver must be (re)built: missing, or older than the protocol sources.
fn needs_build(root: &Path, bin: &Path) -> Option<String> {
    let Ok(built) = bin.metadata().and_then(|m| m.modified()) else {
        return Some("edserver binary missing".into());
    };
    let core = root.join("src/core");
    let mut sources: Vec<PathBuf> = std::fs::read_dir(&core)
        .map(|rd| {
            rd.flatten()
                .map(|e| e.path())
                .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("editor_") && n.ends_with(".odin")))
                .collect()
        })
        .unwrap_or_default();
    sources.push(root.join("tools/edserver/main.odin"));
    sources
        .iter()
        .find(|p| p.metadata().and_then(|m| m.modified()).is_ok_and(|t| t > built))
        .map(|p| format!("edserver is older than {}", p.strip_prefix(root).unwrap_or(p).display()))
}

/// Starts (or restarts) edserver for a project, building it with `make edserver`
/// when the binary is missing. Returns `{generation, hello}`; `ed-exit` events
/// carry the generation of the process that exited.
#[tauri::command]
pub async fn ed_start(app: AppHandle, state: State<'_, EdServer>, project_path: String) -> Result<Value, String> {
    let root = ensure_project(&project_path)?;
    ed_stop_inner(&state).await;

    let bin = binary_path(&root);
    if let Some(why) = needs_build(&root, &bin) {
        console(&app, "edserver", "info", &format!("{why}; running make edserver"));
        let code = make_target(&app, &root, "edserver", "build").await?;
        if code != Some(0) || !bin.exists() {
            return Err("make edserver failed (see console)".into());
        }
    }

    let mut child = Command::new(&bin)
        .arg("--root")
        .arg(&root)
        .current_dir(&root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("cannot start {}: {e}", bin.display()))?;
    let stdin = child.stdin.take().ok_or("edserver stdin unavailable")?;
    let stdout = child.stdout.take().ok_or("edserver stdout unavailable")?;
    let stderr = child.stderr.take().ok_or("edserver stderr unavailable")?;

    let generation = {
        let mut g = state.generation.lock().map_err(|_| "generation lock poisoned")?;
        *g += 1;
        *g
    };
    let pending: Pending = Arc::default();
    let reader_pending = pending.clone();
    let app_out = app.clone();
    tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                console(&app_out, "edserver", "stderr", &format!("unparseable line: {line}"));
                continue;
            };
            if msg.get("event").is_some() {
                let _ = app_out.emit("ed-event", msg);
            } else if let Some(id) = msg.get("id").and_then(Value::as_i64) {
                let tx = reader_pending.lock().ok().and_then(|mut p| p.remove(&id));
                if let Some(tx) = tx {
                    let _ = tx.send(msg);
                }
            } else {
                console(&app_out, "edserver", "stderr", &format!("response without id: {line}"));
            }
        }
        // EOF: fail everything still waiting, tell the UI
        if let Ok(mut p) = reader_pending.lock() {
            p.clear();
        }
        let _ = app_out.emit("ed-exit", json!({ "generation": generation }));
    });
    let app_err = app.clone();
    tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            console(&app_err, "edserver", "stderr", &line);
        }
    });

    *state.conn.lock().await = Some(Conn { child, stdin, root: root.to_string_lossy().into(), pending });
    let hello = request(&state, json!({"op": "hello", "protocol": 1})).await?;
    Ok(json!({ "generation": generation, "hello": hello }))
}

/// Sends one request (its `id` is assigned here) and returns the full response
/// object `{id, ok, result | error}`. Transport failures are `Err`; protocol
/// errors come back as `ok: false` for the caller to handle.
#[tauri::command]
pub async fn ed_request(state: State<'_, EdServer>, request_body: Value) -> Result<Value, String> {
    request(&state, request_body).await
}

async fn request(state: &EdServer, mut body: Value) -> Result<Value, String> {
    let obj = body.as_object_mut().ok_or("request must be a JSON object")?;
    let id = {
        let mut n = state.next_id.lock().map_err(|_| "id lock poisoned")?;
        *n += 1;
        *n
    };
    obj.insert("id".into(), json!(id));
    let (tx, rx) = oneshot::channel();
    {
        let mut guard = state.conn.lock().await;
        let conn = guard.as_mut().ok_or("edserver is not running")?;
        conn.pending.lock().map_err(|_| "pending lock poisoned")?.insert(id, tx);
        let mut line = serde_json::to_string(&body).map_err(|e| e.to_string())?;
        line.push('\n');
        if let Err(e) = conn.stdin.write_all(line.as_bytes()).await {
            conn.pending.lock().ok().map(|mut p| p.remove(&id));
            return Err(format!("edserver write failed: {e}"));
        }
        let _ = conn.stdin.flush().await;
    }
    rx.await.map_err(|_| "edserver exited before answering".to_string())
}

async fn ed_stop_inner(state: &EdServer) {
    if let Some(mut conn) = state.conn.lock().await.take() {
        let _ = conn.stdin.write_all(b"{\"id\":0,\"op\":\"shutdown\"}\n").await;
        let _ = conn.stdin.flush().await;
        drop(conn.stdin);
        if conn.child.try_wait().ok().flatten().is_none() {
            let _ = conn.child.start_kill();
        }
        let _ = conn.child.wait().await;
    }
}

#[tauri::command]
pub async fn ed_stop(state: State<'_, EdServer>) -> Result<(), String> {
    ed_stop_inner(&state).await;
    Ok(())
}

/// The project edserver is serving, if any.
#[tauri::command]
pub async fn ed_status(state: State<'_, EdServer>) -> Result<Option<String>, String> {
    Ok(state.conn.lock().await.as_ref().map(|c| c.root.clone()))
}
