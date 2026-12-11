"""Build Templar Dusk Valley's chapel (roadmap Phase 9, proof scene) in Blender
and export it as assets/generated/church.glb. Self-made geometry; the
textures are the CC0 Poly Haven sets of `fetch_assets.py --church`.

  blender -b --factory-startup --python examples/templar_valley/tools/gen_church.py

Runs headless (no window). A small Romanesque chapel: an 8 x 18 m nave with
0.9 m stone walls, a semicircular apse, a gable roof on timber tie beams,
two diaphragm arches on pilasters, an open round-arched west doorway, slit
windows, pews, an altar on a step, candle stands and wall sconces.

Blender is Z-up with the nave along +Y from the doorway (y = 0) to the apse;
glTF export turns that into Y-up with the nave along -Z. Light positions for
the engine (candles, sconces) are written next to the .glb as
church_lights.txt (glTF space, metres: x y z kind).

Every object is merged per material (walls, floor, wood, roof, cloth, wax,
iron) so the engine gets one primitive per material; UVs are planar by the
dominant normal axis, scaled to each texture's real-world size.
"""
import math
import os
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
TEX = os.path.join(ROOT, "assets", "fetched", "church")
OUT = os.path.join(ROOT, "assets", "generated", "church.glb")

W = 8.0          # nave interior width
L = 18.0         # nave interior length (door wall inner face y = 0 .. apse chord y = L)
T = 0.9          # wall thickness
H = 7.0          # wall height
R = W / 2        # apse interior radius
FOUND = 2.5      # foundation depth below the floor (covers sloped ground)
PITCH = math.radians(42)

# texture sets: (Poly Haven id, real-world tile size in metres)
SETS = {
    "stone": ("castle_brick_07", 2.5),
    "floor": ("large_floor_tiles_02", 3.0),
    "wood": ("dark_wooden_planks", 2.0),
    "roof": ("grey_roof_tiles", 3.0),
}

parts = {k: [] for k in ["stone", "floor", "wood", "roof", "cloth", "wax", "iron"]}
lights = []


# --- geometry helpers ------------------------------------------------------

def new_obj(name, bm):
    me = bpy.data.meshes.new(name)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(name, me)
    bpy.context.scene.collection.objects.link(ob)
    return ob


def box(name, x0, y0, z0, x1, y1, z1, part=None):
    bm = bmesh.new()
    bmesh.ops.create_cube(bm, size=1.0)
    bmesh.ops.scale(bm, vec=Vector((x1 - x0, y1 - y0, z1 - z0)), verts=bm.verts)
    bmesh.ops.translate(bm, vec=Vector(((x0 + x1) / 2, (y0 + y1) / 2, (z0 + z1) / 2)), verts=bm.verts)
    ob = new_obj(name, bm)
    if part:
        parts[part].append(ob)
    return ob


def cylinder(name, r, depth, segs, matrix, part=None):
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, cap_tris=False, segments=segs, radius1=r, radius2=r, depth=depth)
    bmesh.ops.transform(bm, matrix=matrix, verts=bm.verts)
    ob = new_obj(name, bm)
    if part:
        parts[part].append(ob)
    return ob


def apply_boolean(ob, cutter, op="DIFFERENCE"):
    m = ob.modifiers.new("b", "BOOLEAN")
    m.object = cutter
    m.operation = op
    m.solver = "EXACT"
    dg = bpy.context.evaluated_depsgraph_get()
    me = bpy.data.meshes.new_from_object(ob.evaluated_get(dg))
    old = ob.data
    ob.modifiers.clear()
    ob.data = me
    bpy.data.meshes.remove(old)


def remove(ob):
    bpy.data.objects.remove(ob, do_unlink=True)


def place(ob, z, side):
    """Tilt a slab built along +x from the ridge line down by PITCH at height z;
    side -1 mirrors it to the other slope (normals flipped back outward)."""
    m = Matrix.Translation((0, 0, z)) @ Matrix.Rotation(PITCH, 4, "Y")
    if side < 0:
        m = Matrix.Scale(-1, 4, (1, 0, 0)) @ m
    ob.data.transform(m)
    if side < 0:
        ob.data.flip_normals()


def arch_cutter(name, cx, cy, sill, width, rect_h, axis, depth):
    """A round-arched opening: box from the sill up rect_h, half-cylinder on top.
    axis 'x' cuts through a wall facing +-X, 'y' through one facing +-Y."""
    hw = width / 2
    top = sill + rect_h
    if axis == "y":
        b = box(name + "_b", cx - hw, cy - depth / 2, sill, cx + hw, cy + depth / 2, top)
        rot = Matrix.Rotation(math.radians(90), 4, "X")
    else:
        b = box(name + "_b", cx - depth / 2, cy - hw, sill, cx + depth / 2, cy + hw, top)
        rot = Matrix.Rotation(math.radians(90), 4, "Y")
    c = cylinder(name + "_c", hw, depth, 32, Matrix.Translation((cx, cy, top)) @ rot)
    apply_boolean(b, c, "UNION")
    remove(c)
    return b


# --- the chapel ------------------------------------------------------------

def build():
    xo = W / 2 + T
    # side walls and the west wall (with the doorway), foundations included
    walls = [
        box("wall_n", -xo, -T, -FOUND, -W / 2, L, H),
        box("wall_s", W / 2, -T, -FOUND, xo, L, H),
        box("wall_w", -W / 2, -T, -FOUND, W / 2, 0, H),
    ]
    door = arch_cutter("door", 0, -T / 2, 0, 2.2, 2.4, "y", T + 0.4)
    apply_boolean(walls[2], door)
    remove(door)
    for i, y in enumerate([3.0, 7.0, 11.0, 15.2]):
        for side, w in ((-1, walls[0]), (1, walls[1])):
            c = arch_cutter(f"win{i}{side}", side * (W / 2 + T / 2), y, 3.4, 0.7, 1.7, "x", T + 0.4)
            apply_boolean(w, c)
            remove(c)
    for w in walls:
        parts["stone"].append(w)
    # apse: half ring of wall around (0, L), lower than the nave
    ha = H * 0.82
    ring = cylinder("apse", R + T, ha + FOUND, 48, Matrix.Translation((0, L, (ha - FOUND) / 2)))
    inner = cylinder("apse_in", R, ha + FOUND + 1, 48, Matrix.Translation((0, L, (ha - FOUND) / 2)))
    apply_boolean(ring, inner)
    remove(inner)
    half = box("apse_half", -R - T - 1, L - R - T - 1, -FOUND - 1, R + T + 1, L, ha + 1)
    apply_boolean(ring, half)
    remove(half)
    for i, a in enumerate([-50, 0, 50]):
        ang = math.radians(90 + a)
        cx, cy = (R + T / 2) * math.cos(ang), L + (R + T / 2) * math.sin(ang)
        bm_c = arch_cutter(f"awin{i}", 0, 0, 3.0, 0.6, 1.5, "y", T + 0.6)
        bm_c.data.transform(Matrix.Translation((cx, cy, 0)) @ Matrix.Rotation(ang - math.pi / 2, 4, "Z"))
        apply_boolean(ring, bm_c)
        remove(bm_c)
    parts["stone"].append(ring)
    # east gable wall above the apse arch, with the triumphal arch opening
    east = box("wall_e", -xo, L, -FOUND, xo, L + 0.6, H)
    tri = arch_cutter("triumph", 0, L + 0.3, 0, W - 1.6, ha - 0.4 - (W - 1.6) / 2, "y", 1.4)
    apply_boolean(east, tri)
    remove(tri)
    parts["stone"].append(east)
    # gables above the walls (west and east): triangular prisms
    ridge = H + (W / 2 + T) * math.tan(PITCH)
    for name, y0, y1 in (("gable_w", -T, 0), ("gable_e", L, L + 0.6)):
        bm = bmesh.new()
        v = [bm.verts.new(p) for p in [(-xo, y0, H), (xo, y0, H), (0, y0, ridge), (-xo, y1, H), (xo, y1, H), (0, y1, ridge)]]
        bm.faces.new((v[0], v[2], v[1]))
        bm.faces.new((v[3], v[4], v[5]))
        bm.faces.new((v[0], v[3], v[5], v[2]))
        bm.faces.new((v[1], v[2], v[5], v[4]))
        bm.faces.new((v[0], v[1], v[4], v[3]))
        bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
        parts["stone"].append(new_obj(name, bm))
    # diaphragm arches on pilasters (inside, across the nave)
    for i, y in enumerate([6.0, 12.0]):
        a = box(f"diaphragm{i}", -W / 2, y - 0.3, 0, W / 2, y + 0.3, H)
        cut = arch_cutter(f"dcut{i}", 0, y, 0, W - 1.2, H - (W - 1.2) / 2 - 0.35, "y", 1.0)
        apply_boolean(a, cut)
        remove(cut)
        parts["stone"].append(a)
    # roof: two slabs over the nave, a half cone over the apse
    over = 0.6
    slab_w = (W / 2 + T + over) / math.cos(PITCH)
    for side in (-1, 1):
        # top face through the ridge line, sloping down outward (R_y(+pitch) lowers +x)
        r = box(f"roof{side}", 0, -T - over, -0.22, slab_w, L + 0.8, 0.0, "roof")
        place(r, ridge + 0.05, side)
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, cap_tris=False, segments=48, radius1=R + T + over, radius2=0.05, depth=(R + T) * 0.9)
    bmesh.ops.translate(bm, vec=Vector((0, L, ha + (R + T) * 0.45)), verts=bm.verts)
    cone = new_obj("apse_roof", bm)
    half = box("apse_roof_half", -R - T - 2, L - R - T - 2, ha - 2, R + T + 2, L, ha + R + T + 2)
    apply_boolean(cone, half)
    remove(half)
    parts["roof"].append(cone)
    # floor: nave, the apse step, a threshold under the door
    box("floor_nave", -W / 2, 0, -0.1, W / 2, L, 0.0, "floor")
    step = cylinder("apse_step", R, 0.25, 48, Matrix.Translation((0, L, 0.125)))
    half = box("step_half", -R - 1, L - R - 1, -1, R + 1, L - 0.6, 1)
    apply_boolean(step, half)
    remove(half)
    parts["floor"].append(step)
    box("threshold", -1.1, -T, -0.1, 1.1, 0, 0.02, "floor")
    # timber: tie beams and rafters
    for i in range(7):
        y = 1.0 + i * 2.7
        box(f"tie{i}", -W / 2 - 0.3, y - 0.15, H - 0.45, W / 2 + 0.3, y + 0.15, H - 0.1, "wood")
        for side in (-1, 1):
            rf = box(f"rafter{i}{side}", 0, y - 0.1, -0.12, (W / 2 + T) / math.cos(PITCH), y + 0.1, 0.12, "wood")
            place(rf, ridge - 0.35, side)
    # pews: two blocks of seven, an aisle in the middle
    for row in range(7):
        y = 3.2 + row * 1.15
        for side in (-1, 1):
            x0, x1 = (0.75, 3.4) if side > 0 else (-3.4, -0.75)
            box(f"seat{row}{side}", x0, y, 0.42, x1, y + 0.42, 0.48, "wood")
            box(f"back{row}{side}", x0, y + 0.38, 0.48, x1, y + 0.44, 0.95, "wood")
            for x in (x0, x1 - 0.06):
                box(f"end{row}{side}{x}", x, y - 0.02, 0.0, x + 0.06, y + 0.48, 0.98, "wood")
    # altar, cloth, candle stands
    ay = L + 1.4
    box("altar", -1.1, ay - 0.5, 0.25, 1.1, ay + 0.5, 1.25, "stone")
    box("altar_cloth", -1.0, ay - 0.52, 0.95, 1.0, ay + 0.52, 1.27, "cloth")
    for x in (-0.75, 0.75):
        box(f"candle{x}", x - 0.04, ay - 0.04, 1.27, x + 0.04, ay + 0.04, 1.55, "wax")
        lights.append((x, 1.62, -ay, "candle"))
    for x in (-1.9, 1.9):
        cylinder(f"stand{x}", 0.04, 1.4, 12, Matrix.Translation((x, ay - 0.9, 0.95)), "iron")
        box(f"stand_cup{x}", x - 0.1, ay - 1.0, 1.62, x + 0.1, ay - 0.8, 1.66, "iron")
        box(f"stand_candle{x}", x - 0.035, ay - 0.935, 1.66, x + 0.035, ay - 0.865, 1.95, "wax")
        lights.append((x, 2.02, -(ay - 0.9), "candle"))
    # wall sconces between the windows
    for y in (5.0, 9.0, 13.2):
        for side in (-1, 1):
            x = side * (W / 2 - 0.12)
            box(f"sconce{y}{side}", x - 0.12, y - 0.06, 2.45, x + 0.12, y + 0.06, 2.55, "iron")
            box(f"sconce_c{y}{side}", x - 0.03, y - 0.03, 2.55, x + 0.03, y + 0.03, 2.75, "wax")
            lights.append((x, 2.82, -y, "sconce"))


# --- materials and UVs -----------------------------------------------------

def image(name):
    path = os.path.join(TEX, name)
    if not os.path.exists(path):
        sys.exit(f"gen_church: missing {path} (run tools/fetch_assets.py --church)")
    return bpy.data.images.load(path)


def material(key):
    mat = bpy.data.materials.new(key)
    mat.use_nodes = True
    nt = mat.node_tree
    bsdf = nt.nodes["Principled BSDF"]
    if key in SETS:
        ph = SETS[key][0]
        diff = nt.nodes.new("ShaderNodeTexImage")
        diff.image = image(f"{ph}_diff_1k.jpg")
        nt.links.new(diff.outputs["Color"], bsdf.inputs["Base Color"])
        rough = nt.nodes.new("ShaderNodeTexImage")
        rough.image = image(f"{ph}_rough_1k.jpg")
        rough.image.colorspace_settings.name = "Non-Color"
        nt.links.new(rough.outputs["Color"], bsdf.inputs["Roughness"])
        nor = nt.nodes.new("ShaderNodeTexImage")
        nor.image = image(f"{ph}_nor_gl_1k.jpg")
        nor.image.colorspace_settings.name = "Non-Color"
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(nor.outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs["Normal"], bsdf.inputs["Normal"])
    else:
        col, rgh, met = {
            "cloth": ((0.30, 0.025, 0.03, 1), 0.85, 0.0),
            "wax": ((0.86, 0.80, 0.66, 1), 0.55, 0.0),
            "iron": ((0.10, 0.09, 0.085, 1), 0.6, 1.0),
        }[key]
        bsdf.inputs["Base Color"].default_value = col
        bsdf.inputs["Roughness"].default_value = rgh
        bsdf.inputs["Metallic"].default_value = met
    return mat


def planar_uvs(ob, tile):
    me = ob.data
    uv = me.uv_layers.new(name="UVMap")
    for poly in me.polygons:
        n = poly.normal
        ax = max(range(3), key=lambda i: abs(n[i]))
        u_ax, v_ax = {0: (1, 2), 1: (0, 2), 2: (0, 1)}[ax]
        for li in poly.loop_indices:
            co = me.vertices[me.loops[li].vertex_index].co
            uv.data[li].uv = (co[u_ax] / tile, co[v_ax] / tile)


def merge(key):
    obs = parts[key]
    if not obs:
        return None
    bpy.ops.object.select_all(action="DESELECT")
    for o in obs:
        o.select_set(True)
    bpy.context.view_layer.objects.active = obs[0]
    if len(obs) > 1:
        with bpy.context.temp_override(active_object=obs[0], selected_editable_objects=obs, selected_objects=obs):
            bpy.ops.object.join()
    ob = obs[0]
    ob.name = key
    tile = SETS[key][1] if key in SETS else 1.0
    planar_uvs(ob, tile)
    ob.data.materials.clear()
    ob.data.materials.append(material(key))
    return ob


def main():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    build()
    for key in list(parts):
        merge(key)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    bpy.ops.export_scene.gltf(filepath=OUT, export_format="GLB", export_yup=True, export_apply=True,
                              export_image_format="AUTO", export_lights=False, export_cameras=False)
    with open(os.path.join(os.path.dirname(OUT), "church_lights.txt"), "w") as f:
        f.write("# gen_church.py: light positions in glTF space (metres): x y z kind\n")
        for x, y, z, kind in lights:
            f.write(f"{x:.3f} {y:.3f} {z:.3f} {kind}\n")
    tris = sum(len(p.vertices) - 2 for o in bpy.data.objects if o.type == "MESH" for p in o.data.polygons)
    print(f"gen_church: wrote {OUT} ({tris} triangles, {len(lights)} lights)")


main()
