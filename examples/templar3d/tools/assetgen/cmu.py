# CMU Graphics Lab mocap (ASF skeleton + AMC motion) -> per-frame world
# rotations and joint positions. Pure numpy, usable inside and outside Blender.
# Output frame: Blender Z-up, character facing -Y, character left = +X, metres.
import numpy as np, re

INCH = 0.0254


def _rx(a):
    c, s = np.cos(a), np.sin(a); return np.array([[1, 0, 0], [0, c, -s], [0, s, c]])
def _ry(a):
    c, s = np.cos(a), np.sin(a); return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]])
def _rz(a):
    c, s = np.cos(a), np.sin(a); return np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])
_R = {"x": _rx, "y": _ry, "z": _rz}


def euler(order, deg):
    """ASF 'axis XYZ': R = Rz @ Ry @ Rx for order XYZ (applied X first)"""
    m = np.eye(3)
    for ax, d in zip(order.lower(), deg):
        m = _R[ax](np.radians(d)) @ m
    return m


class ASF:
    def __init__(self, path):
        txt = open(path, errors="replace").read().replace("\r", "")
        self.length = 1.0
        m = re.search(r"length\s+([\d.]+)", txt.split(":root")[0])
        if m: self.length = float(m.group(1))
        root = txt.split(":root")[1].split(":bonedata")[0]
        self.root_order = re.search(r"order\s+(.+)", root).group(1).split()
        self.root_axis = re.search(r"axis\s+(\w+)", root).group(1)
        self.bones = {}
        self.order = []
        for blk in re.findall(r"begin(.*?)end", txt.split(":bonedata")[1].split(":hierarchy")[0], re.S):
            b = {}
            b["name"] = re.search(r"name\s+(\S+)", blk).group(1)
            b["dir"] = np.array([float(x) for x in re.search(r"direction\s+(\S+)\s+(\S+)\s+(\S+)", blk).groups()])
            b["len"] = float(re.search(r"length\s+(\S+)", blk).group(1))
            ax = re.search(r"axis\s+(\S+)\s+(\S+)\s+(\S+)\s+(\w+)", blk)
            b["C"] = euler(ax.group(4), [float(ax.group(i)) for i in (1, 2, 3)])
            d = re.search(r"dof\s+([^\n]+)", blk)
            b["dof"] = d.group(1).split() if d else []
            self.bones[b["name"]] = b
            self.order.append(b["name"])
        hier = txt.split(":hierarchy")[1]
        self.parent = {}
        self.children = {"root": []}
        for line in hier.split("\n"):
            p = line.split()
            if len(p) >= 2 and p[0] not in ("begin", "end"):
                for c in p[1:]:
                    self.parent[c] = p[0]
                    self.children.setdefault(p[0], []).append(c)
        # parents-first order
        self.topo = []
        def walk(n):
            for c in self.children.get(n, []):
                self.topo.append(c); walk(c)
        walk("root")
        self.scale = INCH / self.length  # ASF units -> metres


def read_amc(path):
    frames = []
    cur = None
    for line in open(path, errors="replace"):
        line = line.strip()
        if not line or line[0] in "#:":
            continue
        if line.isdigit():
            cur = {}; frames.append(cur); continue
        p = line.split()
        cur[p[0]] = [float(x) for x in p[1:]]
    return frames


# CMU Y-up, +Z forward, +X subject-left  ->  Blender Z-up, -Y forward, +X left
P = np.array([[1, 0, 0], [0, 0, -1], [0, 1, 0]], float)


def evaluate(asf, frames):
    """returns rot[name] (F,3,3) world rotation relative to the ASF rest (T-pose),
    pos[name] (F,3) segment start, end[name] (F,3) segment end, all Blender frame, metres"""
    F = len(frames)
    rot = {n: np.zeros((F, 3, 3)) for n in ["root"] + asf.topo}
    pos = {n: np.zeros((F, 3)) for n in ["root"] + asf.topo}
    end = {n: np.zeros((F, 3)) for n in ["root"] + asf.topo}
    for fi, fr in enumerate(frames):
        rv = fr["root"]
        ch = dict(zip([c.lower() for c in asf.root_order], rv))
        Rr = euler(asf.root_axis, [0, 0, 0])
        Rroot = euler("XYZ", [ch.get("rx", 0), ch.get("ry", 0), ch.get("rz", 0)])
        G = {"root": Rroot}
        X = {"root": np.array([ch.get("tx", 0), ch.get("ty", 0), ch.get("tz", 0)]) * asf.scale}
        Xe = {"root": X["root"]}
        for n in asf.topo:
            b = asf.bones[n]
            par = asf.parent[n]
            vals = fr.get(n, [])
            ang = {"rx": 0.0, "ry": 0.0, "rz": 0.0}
            for d, v in zip(b["dof"], vals):
                if d in ang: ang[d] = v
            Mdof = euler("XYZ", [ang["rx"], ang["ry"], ang["rz"]])
            L = b["C"] @ Mdof @ b["C"].T
            G[n] = G[par] @ L
            start = Xe[par]
            X[n] = start
            Xe[n] = start + G[n] @ (b["dir"] * b["len"] * asf.scale)
        for n in G:
            rot[n][fi] = P @ G[n] @ P.T
            pos[n][fi] = P @ X[n]
            end[n][fi] = P @ Xe[n]
    return rot, pos, end


def rest_dirs(asf):
    return {n: P @ asf.bones[n]["dir"] for n in asf.topo}


def load(asf_path, amc_path):
    asf = ASF(asf_path)
    fr = read_amc(amc_path)
    rot, pos, end = evaluate(asf, fr)
    return asf, rot, pos, end, len(fr)
