#!/usr/bin/env python3
"""A scripted OpenAI-compatible endpoint for the studio agent panel (no model).

Answers POST /v1/chat/completions with a fixed `propose_edits` tool call worked
out from the system prompt (the Look node id and the selected node's position),
so the panel's diff / accept / reject flow can be shown and tested offline:

    python3 tools/agent_mock_endpoint.py --port 8089
    voidengine-studio ... --agent-provider local --agent-url http://127.0.0.1:8089/v1 --agent-prompt "..."

Binds 127.0.0.1 only. Logs requests (without bodies) to stderr.
"""
import argparse
import json
import re
from http.server import BaseHTTPRequestHandler, HTTPServer

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int, default=8089)
opt = ap.parse_args()


def propose(system):
    look = re.search(r"^#(\d+) Look ", system, re.M)
    sel = re.search(r"^selected #(\d+) (\S+) parent=\d+ pos=\[([-\d.e]+), ([-\d.e]+), ([-\d.e]+)\]", system, re.M)
    x, y, z = (float(sel.group(3)), float(sel.group(4)), float(sel.group(5))) if sel else (0.0, 0.0, 0.0)
    edits = []
    for k, (dx, dz, yaw) in enumerate([(2.5, -2.5, 15), (3.3, -3.2, 40), (-2.6, -2.8, 0)]):
        asset = "hay" if k == 2 else "crate"
        edits.append({"op": "create_node", "name": f"{asset.title()} {k + 1}", "parent": 0, "pos": [round(x + dx, 2), round(y, 2), round(z + dz, 2)], "rot_deg": [0, yaw, 0], "scale": [1, 1, 1]})
        edits.append({"op": "set_prop", "target": -(k + 1), "key": "asset", "vtype": "string", "s": asset})
    if sel and sel.group(2) == "King":
        edits.append({"op": "set_prop", "target": int(sel.group(1)), "key": "gait", "vtype": "int", "i": 0})
    if look:
        lid = int(look.group(1))
        edits.append({"op": "set_prop", "target": lid, "key": "sun_elevation_deg", "vtype": "float", "f": 12.0})
        edits.append({"op": "set_prop", "target": lid, "key": "exposure", "vtype": "float", "f": 0.92})
    return {"summary": "Supplies by the rider, lower evening sun", "edits": edits}


class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n) or b"{}")
        system = next((m["content"] for m in body.get("messages", []) if m.get("role") == "system"), "")
        args = propose(system)
        import sys
        out = {"id": "mock-1", "object": "chat.completion", "model": body.get("model", "mock"), "choices": [{"index": 0, "finish_reason": "tool_calls", "message": {
            "role": "assistant", "content": "Two crates and a hay bale beside the rider, who halts; the sun drops to 12 degrees with a touch less exposure.",
            "tool_calls": [{"id": "call_1", "type": "function", "function": {"name": "propose_edits", "arguments": json.dumps(args)}}]}}]}
        data = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


HTTPServer(("127.0.0.1", opt.port), H).serve_forever()
