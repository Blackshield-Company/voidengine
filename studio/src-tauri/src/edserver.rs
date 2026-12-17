//! Owns the `edserver` child process (the authoritative editor document, see
//! docs/EDITOR-PROTOCOL.md) and forwards JSON line requests to it.
//!
//! Requests get a fresh id here and wait for the matching response line. Event
//! lines are re-emitted to the front end as the `ed-event` Tauri event; server
//! stderr goes out as `console` lines. When the process exits, pending requests
//! fail and `ed-exit` is emitted so the UI can offer a restart.
//!
//! `ed_attach` points the same request/response plumbing at a running game's
//! live link instead (E-2: `--editor-link PORT`, 127.0.0.1 only, see
//! src/core/editor_link.odin): the document is then the game's, and edits
//! show up in the running frame.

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

/// Where requests are written: edserver's stdin, or a game's live-link socket.
enum Writer {
    Pipe(ChildStdin),
    Tcp(std::net::TcpStream),
}

impl Writer {
    async fn write_line(&mut self, line: &[u8]) -> std::io::Result<()> {
        match self {
            Writer::Pipe(w) => {
                w.write_all(line).await?;
                w.flush().await
            }
            Writer::Tcp(t) => {
                use std::io::Write;
                t.write_all(line)?;
                t.flush()
            }
        }
    }
}

struct Conn {
    child: Option<Child>, // None when attached to a game's live link
    writer: Writer,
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

/// The engine checkouts `make edserver` may build from: the project itself (the
/// engine repo), `$VOIDENGINE` when set (it overrides the Makefile's `?=`), else
/// the project Makefile's `VOIDENGINE ?= DIR` default, resolved from the project.
pub(crate) fn engine_dirs(root: &Path, env_engine: Option<PathBuf>) -> Vec<PathBuf> {
    let mut dirs = vec![root.to_path_buf()];
    let from_makefile = || {
        let text = std::fs::read_to_string(root.join("Makefile")).ok()?;
        let line = text.lines().find_map(|l| l.trim().strip_prefix("VOIDENGINE"))?;
        let dir = line.trim_start().strip_prefix("?=")?.trim();
        (!dir.is_empty() && !dir.contains('$')).then(|| root.join(dir))
    };
    if let Some(dir) = env_engine.filter(|d| !d.as_os_str().is_empty()).map(|d| root.join(d)).or_else(from_makefile) {
        if let Ok(dir) = dir.canonicalize() {
            if !dirs.contains(&dir) {
                dirs.push(dir);
            }
        }
    }
    dirs
}

/// Why edserver must be (re)built: missing, or older than any source that can
/// affect it (all core Odin files, the plugin SDK and tools/edserver/main.odin).
fn needs_build(root: &Path, bin: &Path, env_engine: Option<PathBuf>) -> Option<String> {
    let Ok(built) = bin.metadata().and_then(|m| m.modified()) else {
        return Some("edserver binary missing".into());
    };
    let mut sources: Vec<PathBuf> = Vec::new();
    for engine in engine_dirs(root, env_engine) {
        if let Ok(rd) = std::fs::read_dir(engine.join("src/core")) {
            sources.extend(
                rd.flatten()
                    .map(|e| e.path())
                    .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.ends_with(".odin"))),
            );
        }
        if let Ok(rd) = std::fs::read_dir(engine.join("src/plugin_sdk")) {
            sources.extend(
                rd.flatten()
                    .map(|e| e.path())
                    .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.ends_with(".odin"))),
            );
        }
        sources.push(engine.join("tools/edserver/main.odin"));
    }
    sources
        .iter()
        .find(|p| p.metadata().and_then(|m| m.modified()).is_ok_and(|t| t > built))
        .map(|p| format!("edserver is older than {}", p.display()))
}

/// Starts (or restarts) edserver for a project, building it with `make edserver`
/// when the binary is missing. Returns `{generation, hello}`; `ed-exit` events
/// carry the generation of the process that exited.
#[tauri::command]
pub async fn ed_start(app: AppHandle, state: State<'_, EdServer>, project_path: String) -> Result<Value, String> {
    let root = ensure_project(&project_path)?;
    ed_stop_inner(&state).await;

    let bin = binary_path(&root);
    if let Some(why) = needs_build(&root, &bin, std::env::var_os("VOIDENGINE").map(PathBuf::from)) {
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
            route_line(&line, &reader_pending, &out_sink);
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
    Ok(Conn { child: Some(child), writer: Writer::Pipe(stdin), root: root.to_string_lossy().into(), pending })
}

/// One line from the server: an event goes to `sink`, a response resolves the
/// request waiting for its id.
fn route_line(line: &str, pending: &Pending, sink: &Sink) {
    let Ok(msg) = serde_json::from_str::<Value>(line) else {
        sink(Out::Log(format!("unparseable line: {line}")));
        return;
    };
    if msg.get("event").is_some() {
        sink(Out::Event(msg));
    } else if let Some(id) = msg.get("id").and_then(Value::as_i64) {
        let tx = pending.lock().ok().and_then(|mut p| p.remove(&id));
        if let Some(tx) = tx {
            let _ = tx.send(msg);
        }
    } else {
        sink(Out::Log(format!("response without id: {line}")));
    }
}

/// Connects to a game's live link on 127.0.0.1:port (a std socket read by a
/// plain thread: no extra tokio features or crates).
fn connect_tcp(port: u16, root: &Path, sink: Sink) -> Result<Conn, String> {
    use std::io::BufRead;
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    let stream = std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_secs(2))
        .map_err(|e| format!("no live link on 127.0.0.1:{port}: {e}"))?;
    let _ = stream.set_nodelay(true);
    let read_half = stream.try_clone().map_err(|e| e.to_string())?;
    let pending: Pending = Arc::default();
    let reader_pending = pending.clone();
    std::thread::spawn(move || {
        let reader = std::io::BufReader::new(read_half);
        for line in reader.lines() {
            let Ok(line) = line else { break };
            route_line(&line, &reader_pending, &sink);
        }
        if let Ok(mut p) = reader_pending.lock() {
            p.clear();
        }
        sink(Out::Exit);
    });
    Ok(Conn { child: None, writer: Writer::Tcp(stream), root: root.to_string_lossy().into(), pending })
}

/// Attaches the editor to a running game's live link (the game was started
/// with `--editor-link PORT`). Returns `{generation, hello}` like `ed_start`.
#[tauri::command]
pub async fn ed_attach(app: AppHandle, state: State<'_, EdServer>, project_path: String, port: u16) -> Result<Value, String> {
    let root = ensure_project(&project_path)?;
    ed_stop_inner(&state).await;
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
        Out::Log(line) => console(&sink_app, "live link", "stderr", &line),
        Out::Exit => {
            let _ = sink_app.emit("ed-exit", json!({ "generation": generation }));
        }
    });
    let conn = connect_tcp(port, &root, sink)?;
    *state.conn.lock().await = Some(conn);
    let hello = request(&state, json!({"op": "hello", "protocol": 1})).await?;
    console(&app, "live link", "info", &format!("attached to the running game on 127.0.0.1:{port}"));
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
        if let Err(e) = conn.writer.write_line(line.as_bytes()).await {
            conn.pending.lock().ok().map(|mut p| p.remove(&id));
            return Err(format!("editor document write failed: {e}"));
        }
    }
    rx.await.map_err(|_| "edserver exited before answering".to_string())
}

async fn ed_stop_inner(state: &EdServer) {
    if let Some(conn) = state.conn.lock().await.take() {
        match (conn.writer, conn.child) {
            (Writer::Pipe(mut stdin), Some(mut child)) => {
                let _ = stdin.write_all(b"{\"id\":0,\"op\":\"shutdown\"}\n").await;
                let _ = stdin.flush().await;
                drop(stdin);
                if child.try_wait().ok().flatten().is_none() {
                    let _ = child.start_kill();
                }
                let _ = child.wait().await;
            }
            // live link: just hang up; the game keeps running
            (Writer::Tcp(t), _) => {
                let _ = t.shutdown(std::net::Shutdown::Both);
            }
            (Writer::Pipe(_), None) => {}
        }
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

    /// A game project outside the engine rebuilds its edserver when the engine's
    /// editor sources change: found through $VOIDENGINE or the Makefile default.
    #[test]
    fn needs_build_follows_the_engine() {
        let base = std::env::temp_dir().join(format!("ve-needs-build-{}", std::process::id()));
        let engine = base.join("engine");
        let game = base.join("games/knight");
        std::fs::create_dir_all(engine.join("src/core")).unwrap();
        std::fs::create_dir_all(engine.join("tools/edserver")).unwrap();
        std::fs::create_dir_all(&game).unwrap();
        std::fs::write(game.join("Makefile"), "VOIDENGINE ?= ../../engine\nODIN ?= odin\n").unwrap();
        let src = engine.join("src/core/editor_proto.odin");
        std::fs::write(&src, "package engine\n").unwrap();
        std::fs::write(engine.join("tools/edserver/main.odin"), "package main\n").unwrap();
        let bin = game.join("edserver");
        assert_eq!(needs_build(&game, &bin, None).as_deref(), Some("edserver binary missing"));
        std::fs::write(&bin, "").unwrap();
        let old = std::time::SystemTime::now() - std::time::Duration::from_secs(60);
        let set = |p: &Path, t| std::fs::File::options().write(true).open(p).unwrap().set_modified(t).unwrap();
        set(&src, old);
        set(&engine.join("tools/edserver/main.odin"), old);
        assert_eq!(needs_build(&game, &bin, None), None);
        set(&src, std::time::SystemTime::now() + std::time::Duration::from_secs(60));
        let why = needs_build(&game, &bin, None).expect("stale binary not noticed (Makefile default)");
        assert!(why.ends_with("src/core/editor_proto.odin"), "{why}");
        // $VOIDENGINE wins over the Makefile default, like make's ?=
        std::fs::write(game.join("Makefile"), "VOIDENGINE ?= ../nowhere\n").unwrap();
        assert_eq!(needs_build(&game, &bin, None), None);
        assert!(needs_build(&game, &bin, Some(engine.clone())).is_some(), "stale binary not noticed ($VOIDENGINE)");
        assert_eq!(engine_dirs(&game, Some(engine.clone())).len(), 2);
        // Any core source or SDK change can alter the server, not just editor_*.odin.
        set(&src, old);
        set(&engine.join("tools/edserver/main.odin"), old);
        let other = engine.join("src/core/net_udp.odin");
        std::fs::write(&other, "package engine\n").unwrap();
        set(&other, std::time::SystemTime::now() + std::time::Duration::from_secs(60));
        assert!(needs_build(&game, &bin, Some(engine.clone())).is_some(), "non-editor core change not noticed");
        set(&other, old);
        std::fs::create_dir_all(engine.join("src/plugin_sdk")).unwrap();
        let sdk = engine.join("src/plugin_sdk/host.odin");
        std::fs::write(&sdk, "package plugin_sdk\n").unwrap();
        set(&sdk, std::time::SystemTime::now() + std::time::Duration::from_secs(60));
        assert!(needs_build(&game, &bin, Some(engine.clone())).is_some(), "plugin SDK change not noticed");
        std::fs::remove_dir_all(&base).unwrap();
    }

    /// The live-link path: a fake game socket answers each request line with
    /// an event and the matching response; responses resolve by id, events go
    /// to the sink, and hanging up reports exit.
    #[test]
    fn live_link_round_trip() {
        use std::io::{BufRead, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let (sock, _) = listener.accept().unwrap();
            let mut w = sock.try_clone().unwrap();
            for line in std::io::BufReader::new(sock).lines() {
                let Ok(line) = line else { break };
                let req: Value = serde_json::from_str(&line).unwrap();
                let id = req["id"].as_i64().unwrap();
                let op = req["op"].as_str().unwrap_or("").to_string();
                writeln!(w, "{}", json!({"event": "apply", "issuer": "ui", "revision": id, "cmd": {"op": "set_prop"}})).unwrap();
                writeln!(w, "{}", json!({"id": id, "ok": true, "result": {"op": op}})).unwrap();
            }
        });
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
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        tauri::async_runtime::block_on(async {
            let state = EdServer::default();
            *state.conn.lock().await = Some(connect_tcp(port, &root, sink).unwrap());
            let hello = request(&state, json!({"op": "hello", "protocol": 1})).await.unwrap();
            assert_eq!(hello["result"]["op"], "hello");
            let r = request(&state, json!({"op": "undo"})).await.unwrap();
            assert_eq!(r["ok"], true);
            ed_stop_inner(&state).await;
        });
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while !seen.lock().unwrap().contains(&"exit".to_string()) && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let seen = seen.lock().unwrap();
        assert_eq!(seen.iter().filter(|t| *t == "apply").count(), 2, "{seen:?}");
        assert!(seen.contains(&"exit".to_string()), "{seen:?}");
        assert!(connect_tcp(1, &root, Arc::new(|_| {})).is_err()); // nothing listening: a clean error
    }
}
