#!/usr/bin/env python3
"""Studio in a browser: serves the built front end (studio/dist) and answers
the Tauri commands it calls over HTTP on 127.0.0.1, so Studio runs without the
desktop build (headless captures with chromium --headless, a quick look on a
machine without Tauri). Same document server (edserver), same commands, same
new-game.sh; desktop-only commands (folder picker, the live link, opening an
editor, the agent) answer with an error.

  python3 tools/studio-web.py [--port 47900] [--project DIR] [--scene PATH]
                              [--select NAME] [--tab scene|level|engine] [--panel inspector|render|new_project]

then open http://127.0.0.1:47900/. Games started from it (Play, Engine frame)
run with SDL_VIDEODRIVER=offscreen: no window. Build the front end first
(cd studio && npm run build). Standard library only.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

ENGINE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIST = os.path.join(ENGINE, "studio", "dist")
QUIET_ENV = {"SDL_VIDEODRIVER": "offscreen", "PULSE_SINK": "ve_null", "PIPEWIRE_NODE": "ve_null", "SDL_AUDIODRIVER": "pulseaudio"}

events = []  # (seq, name, payload)
events_cond = threading.Condition()
seq = 0


def emit(name, payload):
    global seq
    with events_cond:
        seq += 1
        events.append((seq, name, payload))
        del events[:-2000]
        events_cond.notify_all()


def console(source, stream, text):
    emit("console", {"source": source, "stream": stream, "text": text})


def has_signature(p):
    return os.path.isdir(os.path.join(p, "src/core")) and os.path.isdir(os.path.join(p, "examples")) and os.path.isfile(os.path.join(p, "Makefile"))


def game_name(root):
    if has_signature(root):
        return None
    try:
        text = open(os.path.join(root, "Makefile")).read()
    except OSError:
        return None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("NAME"):
            rest = line[4:].strip()
            for op in (":=", "?=", "="):
                if rest.startswith(op):
                    name = rest[len(op):].strip()
                    if name and all(c.islower() or c.isdigit() or c == "_" for c in name):
                        return name
            return None
    return None


def scan_project(path):
    path = os.path.abspath(path)
    if not os.path.isdir(path) or not os.path.isfile(os.path.join(path, "Makefile")):
        return None
    game = game_name(path)
    if game:
        examples = [game]
    elif os.path.isdir(os.path.join(path, "examples")):
        examples = sorted(e for e in os.listdir(os.path.join(path, "examples")) if os.path.isdir(os.path.join(path, "examples", e)))
    else:
        examples = []
    scene = "scenes/main.vscene.json" if os.path.isfile(os.path.join(path, "scenes/main.vscene.json")) else None
    return {"name": os.path.basename(path), "path": path, "examples": examples, "has_makefile": True,
            "has_tests": os.path.isdir(os.path.join(path, "tests")), "game": game, "scene": scene}


def ensure_project(p):
    if not p or not os.path.isfile(os.path.join(p, "Makefile")):
        raise ValueError(f"{p} is not a project directory (no Makefile)")
    return os.path.realpath(p)


def run_streamed(cwd, argv, source, env=None):
    console(source, "info", "$ " + " ".join(argv))
    e = dict(os.environ)
    e.update(env or {})
    proc = subprocess.Popen(argv, cwd=cwd, env=e, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")

    def pump(stream, name):
        for line in stream:
            console(source, name, line.rstrip("\n"))

    ts = [threading.Thread(target=pump, args=(proc.stdout, "stdout"), daemon=True), threading.Thread(target=pump, args=(proc.stderr, "stderr"), daemon=True)]
    for t in ts:
        t.start()
    code = proc.wait()
    for t in ts:
        t.join()
    console(source, "info", f"exit {code}")
    return code


class EdServer:
    def __init__(self):
        self.lock = threading.Lock()
        self.proc = None
        self.next_id = 0
        self.generation = 0

    def stop(self):
        if self.proc:
            try:
                self.proc.stdin.close()
                self.proc.wait(timeout=3)
            except Exception:
                self.proc.kill()
            self.proc = None

    def start(self, project):
        root = ensure_project(project)
        binary = os.path.join(ENGINE, "edserver")
        if not os.path.isfile(binary):
            if run_streamed(ENGINE, ["make", "edserver"], "build") != 0:
                raise ValueError("make edserver failed (see console)")
        with self.lock:
            self.stop()
            self.proc = subprocess.Popen([binary, "--root", root], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.generation += 1
            gen = self.generation

            def errs(p):
                for line in p.stderr:
                    console("edserver", "stderr", line.rstrip("\n"))

            threading.Thread(target=errs, args=(self.proc,), daemon=True).start()
        hello = self.request({"op": "hello", "protocol": 1})
        return {"generation": gen, "hello": hello}

    def request(self, body):
        with self.lock:
            if not self.proc:
                raise ValueError("document server not running")
            self.next_id += 1
            rid = self.next_id
            body = dict(body)
            body["id"] = rid
            self.proc.stdin.write(json.dumps(body) + "\n")
            self.proc.stdin.flush()
            while True:
                line = self.proc.stdout.readline()
                if not line:
                    emit("ed-exit", {"generation": self.generation})
                    raise ValueError("document server exited")
                obj = json.loads(line)
                if "event" in obj:
                    emit("ed-event", obj)
                    continue
                if obj.get("id") == rid:
                    return obj


ed = EdServer()


class Play:
    def __init__(self):
        self.proc = None
        self.generation = 0
        self.shots = tempfile.mkdtemp(prefix="voidengine-studio-web-shots-")


play = Play()


def build_target(root, example):
    return "build" if game_name(root) == example else example


def ensure_example(root, name):
    ok = name and all(c.isalnum() or c in "_-" for c in name) and (os.path.isdir(os.path.join(root, "examples", name)) or game_name(root) == name)
    if not ok:
        raise ValueError(f"unknown example {name!r}")


def cmd_play_start(a):
    root = ensure_project(a["projectPath"])
    example = a["example"]
    ensure_example(root, example)
    cmd_play_stop(a)
    if run_streamed(root, ["make", build_target(root, example)], "build") != 0:
        raise ValueError(f"make {example} failed (see console)")
    e = dict(os.environ)
    e.update(QUIET_ENV)
    argv = [os.path.join(root, example)] + list(a.get("args") or [])
    console("play", "info", "$ " + " ".join(argv) + "  (offscreen)")
    play.proc = subprocess.Popen(argv, cwd=root, env=e, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    play.generation += 1
    gen, proc = play.generation, play.proc

    def pump():
        for line in proc.stdout:
            console("play", "stdout", line.rstrip("\n"))
        code = proc.wait()
        console("play", "info", f"game exited ({code})")
        emit("play-exit", {"generation": gen, "code": code})

    threading.Thread(target=pump, daemon=True).start()
    return gen


def cmd_play_stop(_a):
    if play.proc and play.proc.poll() is None:
        play.proc.kill()
        play.proc.wait()
    play.proc = None
    return None


def cmd_supports_shots(a):
    root = ensure_project(a["projectPath"])
    ensure_example(root, a["example"])
    if game_name(root):
        return "--shot shot.ppm" in open(os.path.join(root, "Makefile")).read()
    try:
        return '"--shots"' in open(os.path.join(root, "examples", a["example"], "main.odin")).read()
    except OSError:
        return False


def game_takes_seed(root):
    """True when the game folder's own sources read --seed (the plain 3d template does not)."""
    for f in os.listdir(root):
        if f.endswith(".odin"):
            with open(os.path.join(root, f), encoding="utf-8", errors="replace") as src:
                if '"--seed"' in src.read():
                    return True
    return False


def cmd_engine_frame(a):
    root = ensure_project(a["projectPath"])
    example, size = a["example"], a["size"]
    ensure_example(root, example)
    w, _, h = size.partition("x")
    if not (w.isdigit() and h.isdigit()):
        raise ValueError(f"bad size {size!r}")
    if run_streamed(root, ["make", build_target(root, example)], "build") != 0:
        raise ValueError(f"make {example} failed (see console)")
    for f in os.listdir(play.shots):
        os.remove(os.path.join(play.shots, f))
    binary = os.path.join(root, example)
    if game_name(root):
        seed = ["--seed", "1"] if game_takes_seed(root) else []
        argv = [binary, *seed, "--shot", os.path.join(play.shots, "frame.ppm"), "--size", size]
    else:
        argv = [binary, "--shots", play.shots, "--size", size]
    if run_streamed(root, argv, "play", QUIET_ENV) != 0:
        raise ValueError(f"{example} frame failed (see console)")
    return sorted(f for f in os.listdir(play.shots) if f.endswith(".ppm"))


def walk(root, suffixes, depth=6):
    out = []
    for d, dirs, files in os.walk(root):
        rel = os.path.relpath(d, root)
        if rel != "." and rel.count(os.sep) >= depth:
            dirs[:] = []
        dirs[:] = [x for x in dirs if not x.startswith(".") and x not in ("node_modules", "target", "dist")]
        for f in files:
            if any(f.endswith(s) for s in suffixes):
                p = os.path.join(d, f)
                out.append({"path": os.path.relpath(p, root), "size": os.path.getsize(p)})
    return sorted(out, key=lambda x: x["path"])[:5000]


def cmd_new_project(a):
    root = ensure_project(a["fromProject"])
    engine = root if has_signature(root) else None
    if not engine:
        mk = open(os.path.join(root, "Makefile")).read()
        for line in mk.splitlines():
            if line.strip().startswith("VOIDENGINE") and "?=" in line:
                cand = os.path.realpath(os.path.join(root, line.split("?=", 1)[1].strip()))
                if has_signature(cand):
                    engine = cand
    if not engine:
        raise ValueError("no engine checkout found for this project")
    name, kind = a["name"], a["kind"]
    if not (name[:1].islower() and all(c.islower() or c.isdigit() or c == "_" for c in name)):
        raise ValueError("the name must be lowercase letters, digits and _, starting with a letter")
    target = a.get("dir", "").strip() or os.path.join(os.path.dirname(engine), name)
    argv = ["sh", os.path.join(engine, "tools/new-game.sh"), name, "--kind", kind, "--dir", target]
    if a.get("title", "").strip():
        argv += ["--title", a["title"].strip()]
    if run_streamed(engine, argv, "build") != 0:
        raise ValueError("new-game.sh failed (see console)")
    return scan_project(target)


def not_here(name):
    def f(_a):
        raise ValueError(f"{name} is not available in the browser build of Studio")
    return f


OPTS = {}

COMMANDS = {
    "launch_options": lambda a: OPTS,
    "get_default_projects": lambda a: [p for p in (scan_project(OPTS["project"]) if OPTS.get("project") else None, scan_project(ENGINE)) if p],
    "load_project": lambda a: scan_project(a["path"]) or (_ for _ in ()).throw(ValueError("Not a valid VoidEngine project")),
    "ed_start": lambda a: ed.start(a["projectPath"]),
    "ed_request": lambda a: ed.request(a["requestBody"]),
    "ed_stop": lambda a: ed.stop(),
    "ed_status": lambda a: ed.proc is not None,
    "list_files": lambda a: walk(ensure_project(a["projectPath"]), a.get("suffixes") or []),
    "list_plugin_dirs": lambda a: [d for d in ("examples/plugins", "plugins") if os.path.isdir(os.path.join(ensure_project(a["projectPath"]), d))],
    "run_make": lambda a: run_streamed(ensure_project(a["projectPath"]), ["make", a["target"]], "build"),
    "play_start": cmd_play_start,
    "play_stop": cmd_play_stop,
    "play_status": lambda a: play.generation if play.proc and play.proc.poll() is None else None,
    "watch_start": lambda a: None,
    "watch_stop": lambda a: None,
    "example_supports_shots": cmd_supports_shots,
    "engine_frame": cmd_engine_frame,
    "new_project": cmd_new_project,
    "pick_project_folder": not_here("the folder picker"),
    "ed_attach": not_here("the live link"),
    "open_source": not_here("opening a source file"),
    "agent_request": not_here("the agent"),
}

MIME = {".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon", ".json": "application/json"}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        url = urlparse(self.path)
        if not url.path.startswith("/api/invoke/"):
            return self.send(404, '{"error":"not found"}')
        name = url.path[len("/api/invoke/"):]
        n = int(self.headers.get("Content-Length") or 0)
        try:
            args = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return self.send(400, '{"error":"bad json"}')
        f = COMMANDS.get(name)
        if not f:
            return self.send(404, json.dumps({"error": f"unknown command {name}"}))
        try:
            result = f(args)
        except Exception as e:  # reported to the front end like a Tauri command error
            return self.send(200, json.dumps({"error": str(e)}))
        self.send(200, json.dumps({"result": result}))

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/api/events":
            since = int(parse_qs(url.query).get("since", ["0"])[0])
            with events_cond:
                events_cond.wait_for(lambda: seq > since, timeout=15)
                out = [{"event": n, "payload": p} for (s, n, p) in events if s > since]
                nxt = seq
            return self.send(200, json.dumps({"next": nxt, "events": out}))
        if url.path.startswith("/api/shot/"):
            name = unquote(url.path[len("/api/shot/"):])
            if "/" in name or ".." in name or not name.endswith(".ppm"):
                return self.send(400, "bad shot name", "text/plain")
            try:
                return self.send(200, open(os.path.join(play.shots, name), "rb").read(), "application/octet-stream")
            except OSError:
                return self.send(404, "no shot", "text/plain")
        rel = url.path.lstrip("/") or "index.html"
        path = os.path.realpath(os.path.join(DIST, rel))
        if not path.startswith(os.path.realpath(DIST)) or not os.path.isfile(path):
            path = os.path.join(DIST, "index.html")
        self.send(200, open(path, "rb").read(), MIME.get(os.path.splitext(path)[1], "application/octet-stream"))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--port", type=int, default=47900)
    for k in ("project", "scene", "select", "tab", "panel"):
        ap.add_argument("--" + k)
    a = ap.parse_args()
    OPTS.update({"project": os.path.abspath(a.project) if a.project else None, "attach": None, "scene": a.scene, "select": a.select,
                 "tab": a.tab, "panel": a.panel, "agent_provider": None, "agent_url": None, "agent_model": None, "agent_prompt": None})
    if not os.path.isfile(os.path.join(DIST, "index.html")):
        sys.exit("studio-web: no studio/dist; build the front end first (cd studio && npm run build)")
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    print(f"studio-web: http://127.0.0.1:{a.port}/ (engine {ENGINE})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        ed.stop()
        cmd_play_stop({})


if __name__ == "__main__":
    main()
