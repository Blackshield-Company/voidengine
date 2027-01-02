#!/usr/bin/env python3
"""Scripted MCP client session against voidmcp (stdio), no model involved.

Builds a small scene in the running templar_valley: plays the game with the live
link, reads the generated scene summary, adds props next to the rider, sets the
look, takes screenshots and checks them, runs tests and the deterministic replay
check, undoes the look and stops. Writes a Markdown transcript of every request
and response (images shortened to their size).

    python3 tools/voidmcp/demo_session.py [--out docs/ai/demo-transcript.md] [--shots DIR]

Run from the repo root after `make voidmcp templar_valley` (on Windows
`bash tools/windows/build-voidmcp.sh --game`). GPU windows go
through $VOIDMCP_LAUNCHER when set (see docs/ai/MCP.md).
"""
import argparse
import base64
import io
import json
import os
import shutil
import subprocess
import sys
import time

ap = argparse.ArgumentParser()
ap.add_argument("--out", default="docs/ai/demo-transcript.md")
ap.add_argument("--shots", default="")
ap.add_argument("--quick", action="store_true", help="skip replay_check")
opt = ap.parse_args()

server = os.path.join(os.getcwd(), "voidmcp.exe" if os.name == "nt" else "voidmcp")
# the protocol is UTF-8 with LF, whatever the console's code page and line ends
proc = subprocess.Popen([server, "--root", "."], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
stdin = io.TextIOWrapper(proc.stdin, encoding="utf-8", newline="\n", line_buffering=True)
stdout = io.TextIOWrapper(proc.stdout, encoding="utf-8", newline="\n")
log = []
next_id = 0
failures = []


def rpc(method, params=None, note=""):
    global next_id
    next_id += 1
    msg = {"jsonrpc": "2.0", "id": next_id, "method": method}
    if params is not None:
        msg["params"] = params
    t0 = time.time()
    stdin.write(json.dumps(msg) + "\n")
    stdin.flush()
    line = stdout.readline()
    if not line:
        sys.exit("voidmcp closed the pipe")
    resp = json.loads(line)
    log.append((note, msg, resp, time.time() - t0))
    return resp


def notify(method):
    msg = {"jsonrpc": "2.0", "method": method}
    stdin.write(json.dumps(msg) + "\n")
    stdin.flush()
    log.append(("notification (no response)", msg, None, 0))


def call(name, args=None, note="", expect_ok=True):
    r = rpc("tools/call", {"name": name, "arguments": args or {}}, note)
    res = r.get("result", {})
    if expect_ok and (res.get("isError") or "error" in r):
        failures.append(name)
    text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
    imgs = [c for c in res.get("content", []) if c.get("type") == "image"]
    return text, imgs


def save_image(imgs, name):
    if opt.shots and imgs:
        os.makedirs(opt.shots, exist_ok=True)
        with open(os.path.join(opt.shots, name), "wb") as f:
            f.write(base64.b64decode(imgs[0]["data"]))


rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "demo-session", "version": "1"}}, "handshake")
notify("notifications/initialized")
rpc("tools/list", {}, "what the server offers")
call("play", {"example": "templar_valley", "port": 47860, "args": ["--size", "1280x720", "--quality", "high"]}, "start the game with the live link; the document is now the running scene")
call("scene_summary", {"max_nodes": 0}, "generated summary of the live scene")
call("stats", {}, "frame rate and draw counts")
text, imgs = call("screenshot", {"path": "/tmp/voidmcp-demo-before.png"}, "baseline frame")
save_image(imgs, "demo-before.png")
text, _ = call("scene_query", {"name": "King", "limit": 1}, "where is the rider? (reads refresh the live nodes)")
king_id = json.loads(text)["nodes"][0]["id"]
call("scene_set_props", {"id": king_id, "props": {"gait": 0}}, "halt the rider so the props land next to him")
text, _ = call("scene_query", {"name": "King", "limit": 1}, "his resting place")
king = json.loads(text)["nodes"][0]["transform"]["pos"]
text, _ = call("scene_query", {"name": "Camera", "parent": 0, "limit": 1}, "and the camera (to put the props in view)")
cam = json.loads(text)["nodes"][0]["transform"]["pos"]
x, y, z = king
dx, dz = x - cam[0], z - cam[2]
dl = max((dx * dx + dz * dz) ** 0.5, 1e-3)
fx, fz = dx / dl, dz / dl          # camera -> rider, on the ground
sx, sz = -fz, fx                    # to the side


def near(ahead, side, up=0.0):
    return [round(x + fx * ahead + sx * side, 2), round(y + up, 2), round(z + fz * ahead + sz * side, 2)]


props = [
    ("Crate A", "crate", near(2.5, 2.4), 15, 1.0),
    ("Crate B", "crate", near(3.3, 3.2), 40, 0.8),
    ("Crate C", "crate", near(2.8, 2.7, 0.9), 70, 0.7),
    ("Hay bale", "hay", near(2.8, -2.6), 0, 1.0),
    ("Crate D", "crate", near(4.2, -1.6), 0, 1.2),
]
for name, asset, pos, yaw, sc in props:
    call("scene_create_node", {"name": name, "pos": pos, "rot_deg": [0, yaw, 0], "scale": [sc, sc, sc], "props": {"asset": asset}},
         f"add a {asset} next to the rider (spawned in the running game)")
call("set_look", {"values": {"sun_elevation_deg": 14.0, "exposure": 0.9, "fog_density": 0.0045}}, "lower, warmer sun and a little more haze (one undo step)")
text, imgs = call("screenshot", {"path": "/tmp/voidmcp-demo-after.png"}, "the result")
save_image(imgs, "demo-after.png")
call("image_check", {"path": "/tmp/voidmcp-demo-after.png", "reference": "/tmp/voidmcp-demo-before.png"}, "self-check: the frame changed (expected DIFFERENT, so isError is true)", expect_ok=False)
call("image_check", {"path": "/tmp/voidmcp-demo-after.png"}, "self-check: not a blank frame")
call("run_tests", {"names": ["test_mirror_sync_and_host_ops", "test_mirror_groups_by_cell", "test_voidmcp_e2e_live_link", "test_voidmcp_rpc_basics"]}, "run the relevant engine tests")
if not opt.quick:
    call("replay_check", {}, "self-check: deterministic replay (recorder clips bit for bit, fixture twice identical)")
call("scene_undo", {}, "undo the look change (the props stay)")
text, imgs = call("screenshot", {"path": "/tmp/voidmcp-demo-undo.png"}, "after undo")
save_image(imgs, "demo-undo.png")
call("scene_summary", {"max_nodes": 0}, "summary again: the five new nodes are listed at the top level")
call("stop", {}, "close the game")
stdin.close()
proc.wait(timeout=30)


def short(o):
    """JSON text with image data shortened."""
    def walk(v):
        if isinstance(v, dict):
            if v.get("type") == "image" and "data" in v:
                return {**v, "data": f"<{len(v['data'])} chars of base64 PNG>"}
            return {k: walk(x) for k, x in v.items()}
        if isinstance(v, list):
            return [walk(x) for x in v]
        return v
    return json.dumps(walk(o), indent=1)


os.makedirs(os.path.dirname(opt.out) or ".", exist_ok=True)
with open(opt.out, "w", encoding="utf-8", newline="\n") as f:
    f.write("# Demo: a scripted MCP session builds a small scene\n\n")
    f.write("Generated by `tools/voidmcp/demo_session.py` (a local scripted client, no model): it drives `voidmcp` over stdio\n")
    f.write("against a running `templar_valley` (`play` starts it with the editor live link). Every scene edit goes through the\n")
    f.write("editor command layer as issuer `script`, one undo step each. Image payloads are shortened.\n\n")
    f.write(f"Result: {len(log)} messages, tool failures: {failures or 'none'}.\n\n")
    for i, (note, msg, resp, dt) in enumerate(log, 1):
        f.write(f"## {i}. {msg['method']}" + (f" `{msg['params']['name']}`" if msg['method'] == 'tools/call' else "") + f": {note}\n\n")
        f.write("```json\n" + json.dumps(msg) + "\n```\n\n")
        if resp is None:
            continue
        res = resp.get("result", {})
        if msg["method"] == "tools/call":
            text = "".join(c.get("text", "") for c in res.get("content", []) if c.get("type") == "text")
            imgs = [c for c in res.get("content", []) if c.get("type") == "image"]
            f.write(f"isError: {res.get('isError')} ({dt:.1f} s)" + (f", plus a PNG ({len(imgs[0]['data'])} base64 chars)" if imgs else "") + "\n\n")
            f.write("```\n" + text.strip() + "\n```\n\n")
        elif msg["method"] == "tools/list":
            names = [t["name"] for t in res.get("tools", [])]
            f.write(f"{len(names)} tools: " + ", ".join(f"`{n}`" for n in names) + "\n\n")
        else:
            f.write("```json\n" + short(resp) + "\n```\n\n")
print(f"transcript -> {opt.out}; failures: {failures or 'none'}")
sys.exit(1 if failures else 0)
