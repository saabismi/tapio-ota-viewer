import os, json, struct, re
from array import array
from qgis.core import QgsProject
import processing

# ---------- Settings ----------
LAYER_NAMES = ["ota_paallystamaton_edited_01"]
OUTPUT_DIR = ""      # empty = same folder as each layer's source file; or e.g. r"C:\data\gis"
ORIGIN = 379373, 6673956       # None = centre of the first layer's extent; or (x, y) to match your Blender scene
HEIGHT = 0.0         # Z of the bottom of the mesh (offset)
THICKNESS = 0.1      # extrusion in meters, upwards from HEIGHT; 0 = flat mesh
# ------------------------------

def get_layer(name):
    found = QgsProject.instance().mapLayersByName(name)
    if not found:
        raise Exception(f"Layer '{name}' not found")
    return found[0]

def write_glb(path, verts, name):
    n = len(verts) // 3
    xs, ys, zs = verts[0::3], verts[1::3], verts[2::3]
    binary = verts.tobytes()
    gltf = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": name}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "mode": 4}]}],
        "buffers": [{"byteLength": len(binary)}],
        "bufferViews": [{"buffer": 0, "byteLength": len(binary), "target": 34962}],
        "accessors": [{"bufferView": 0, "componentType": 5126, "count": n, "type": "VEC3",
                       "min": [min(xs), min(ys), min(zs)], "max": [max(xs), max(ys), max(zs)]}],
    }
    j = json.dumps(gltf, separators=(",", ":")).encode()
    j += b" " * (-len(j) % 4)
    binary += b"\0" * (-len(binary) % 4)
    total = 12 + 8 + len(j) + 8 + len(binary)
    with open(path, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, total))
        f.write(struct.pack("<II", len(j), 0x4E4F534A) + j)
        f.write(struct.pack("<II", len(binary), 0x004E4942) + binary)

origin = ORIGIN

for name in LAYER_NAMES:
    layer = get_layer(name)
    if origin is None:
        c = layer.extent().center()
        origin = (c.x(), c.y())
    ox, oy = origin

    tess = processing.run("3d:tessellate", {
        "INPUT": layer, "OUTPUT": "TEMPORARY_OUTPUT"})["OUTPUT"]

    # collect triangles (counter-clockwise seen from above)
    tris = []
    for feat in tess.getFeatures():
        geom = feat.geometry()
        if geom.isNull() or geom.isEmpty():
            continue
        # every innermost (...) group in the WKT is one triangle ring (4 points, first = last)
        for ring in re.findall(r"\(([^()]+)\)", geom.asWkt()):
            pts = [tuple(map(float, p.split()[:2])) for p in ring.split(",")]
            if len(pts) != 4:
                continue
            pts = [(x - ox, y - oy) for x, y in pts[:3]]
            (ax, ay), (bx, by), (cx, cy) = pts
            # make sure triangles face up
            if (bx - ax) * (cy - ay) - (by - ay) * (cx - ax) < 0:
                pts = [pts[0], pts[2], pts[1]]
            tris.append(pts)

    verts = array("f")

    def emit(p, z):
        # GIS (x, y, z-up) -> glTF (x, z, -y); Blender's importer converts back to Z-up
        verts.extend((p[0], z, -p[1]))

    z_bot = HEIGHT
    z_top = HEIGHT + THICKNESS

    # top faces
    for a, b, c in tris:
        emit(a, z_top); emit(b, z_top); emit(c, z_top)

    if THICKNESS > 0:
        # bottom faces (reversed winding so they face down)
        for a, b, c in tris:
            emit(a, z_bot); emit(c, z_bot); emit(b, z_bot)

        # side walls: boundary edges are directed edges whose reverse does not exist
        def key(p):
            return (round(p[0], 4), round(p[1], 4))
        edges = {}
        for a, b, c in tris:
            for p, q in ((a, b), (b, c), (c, a)):
                edges[(key(p), key(q))] = (p, q)
        for (kp, kq), (p, q) in edges.items():
            if (kq, kp) in edges:
                continue
            emit(p, z_bot); emit(q, z_bot); emit(q, z_top)
            emit(p, z_bot); emit(q, z_top); emit(p, z_top)

    src = layer.source().split("|")[0]          # strips the "|layername=..." part of a gpkg source
    out_dir = OUTPUT_DIR or os.path.dirname(src)
    os.makedirs(out_dir, exist_ok=True)
    out = os.path.join(out_dir, f"{name}.glb")

    write_glb(out, verts, name)
    print(f"{name}: {len(verts)//9} triangles -> {out}")

print("Origin used (subtract this from other data):", origin)
print("DONE!")