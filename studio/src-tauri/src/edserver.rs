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

    let generation = {
        let mut g = state.generation.lock().map_err(|_| "generation lock poisoned")?;
        *g += 1;
        *g
    };
    let sink_app = app.clone();
    let sink: Sink = Arc::new(move |out| match out {
        Out::Event(msg) => {
            let _ = sink_app.emit("ed-event", msg);
        }
        Out::Log(line) => console(&sink_app, "edserver", "stderr", &line),
        Out::Exit => {
            let _ = sink_app.emit("ed-exit", json!({ "generation": generation }));
        }
    });
    let conn = connect(&bin, &root, sink)?;
    *state.conn.lock().await = Some(conn);
    let hello = request(&state, json!({"op": "hello", "protocol": 1})).await?;
    Ok(json!({ "generation": generation, "hello": hello }))
}

/// What the reader tasks report: server events, diagnostics, and process exit.
pub enum Out {
    Event(Value),
    Log(String),
    Exit,
}
pub type Sink = Arc<dyn Fn(Out) + Send + Sync>;

/// Spawns edserver and the stdout/stderr reader tasks. Responses resolve the
/// matching pending request; everything else goes to `sink`.
fn connect(bin: &Path, root: &Path, sink: Sink) -> Result<Conn, String> {
    let mut child = Command::new(bin)
        .arg("--root")
        .arg(root)
        .current_dir(root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("cannot start {}: {e}", bin.display()))?;
    let stdin = child.stdin.take().ok_or("edserver stdin unavailable")?;
    let stdout = child.stdout.take().ok_or("edserver stdout unavailable")?;
    let stderr = child.stderr.take().ok_or("edserver stderr unavailable")?;

    let pending: Pending = Arc::default();
    let reader_pending = pending.clone();
    let out_sink = sink.clone();
    tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                out_sink(Out::Log(format!("unparseable line: {line}")));
                continue;
            };
            if msg.get("event").is_some() {
                out_sink(Out::Event(msg));
            } else if let Some(id) = msg.get("id").and_then(Value::as_i64) {
                let tx = reader_pending.lock().ok().and_then(|mut p| p.remove(&id));
                if let Some(tx) = tx {
                    let _ = tx.send(msg);
                }
            } else {
                out_sink(Out::Log(format!("response without id: {line}")));
            }
        }
        // EOF: fail everything still waiting, tell the UI
        if let Ok(mut p) = reader_pending.lock() {
            p.clear();
        }
        out_sink(Out::Exit);
    });
    tauri::async_runtime::spawn(async move {
        let mut lines = BufReader::new(stderr).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            sink(Out::Log(line));
        }
    });
    Ok(Conn { child, stdin, root: root.to_string_lossy().into(), pending })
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

#[cfg(test)]
mod tests {
    use super::*;

    /// Round trip through the real pipe code against a built edserver
    /// (`make edserver` in the repo root; skipped when the binary is absent).
    #[test]
    fn edserver_round_trip() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
        let bin = root.join("edserver");
        if !bin.exists() {
            eprintln!("skipped: run make edserver first");
            return;
        }
        let seen: Arc<StdMutex<Vec<String>>> = Arc::default();
        let log = seen.clone();
        let sink: Sink = Arc::new(move |out| {
            let tag = match out {
                Out::Event(v) => v["event"].as_str().unwrap_or("?").to_string(),
                Out::Log(l) => format!("log:{l}"),
                Out::Exit => "exit".into(),
            };
            log.lock().unwrap().push(tag);
        });
        tauri::async_runtime::block_on(async {
            let state = EdServer::default();
            *state.conn.lock().await = Some(connect(&bin, &root, sink).unwrap());
            let hello = request(&state, json!({"op": "hello", "protocol": 1})).await.unwrap();
            assert_eq!(hello["result"]["protocol"], 1);
            let r = request(&state, json!({"op": "apply", "label": "Create Keep", "cmd": {"op": "create_node", "name": "Keep"}})).await.unwrap();
            assert_eq!(r["ok"], true, "{r}");
            assert_eq!(r["result"]["target"], 1);
            assert_eq!(r["result"]["history"]["undo_label"], "Create Keep");
            let refused = request(&state, json!({"op": "apply", "cmd": {"op": "delete_node", "target": 9}})).await.unwrap();
            assert_eq!(refused["error"]["code"], "refused");
            let u = request(&state, json!({"op": "undo"})).await.unwrap();
            assert_eq!(u["result"]["history"]["can_redo"], true);
            let snap = request(&state, json!({"op": "snapshot"})).await.unwrap();
            assert_eq!(snap["result"]["nodes"].as_array().unwrap().len(), 0);
            ed_stop_inner(&state).await;
            assert!(request(&state, json!({"op": "snapshot"})).await.is_err());
        });
        // events arrive before their response on the same pipe, so both are in
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while !seen.lock().unwrap().contains(&"exit".to_string()) && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let seen = seen.lock().unwrap();
        assert_eq!(seen.iter().filter(|t| *t == "apply").count(), 1, "{seen:?}");
        assert_eq!(seen.iter().filter(|t| *t == "undo").count(), 1, "{seen:?}");
        assert!(seen.contains(&"exit".to_string()), "{seen:?}");
    }
}
