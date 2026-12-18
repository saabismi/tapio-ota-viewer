import bpy, bmesh, collections, gc, json, math, os, re, shutil, subprocess, tempfile, time
from mathutils import Vector, Matrix

# Commandline usage: .\blender -b city.blend -P tile_city.py (run
# e.g. .\blender -b "C:\Users\vsyvahuoko\Projektit\blender_projektit\tapio-ota.blend" -P "C:\Users\vsyvahuoko\Projektit\Godot_projects\tapio-ota-viewer\misc\tile_blender_world.py"

# ======================= CONFIG =======================
OUT_DIR = bpy.path.abspath("//tiles")   # next to the .blend (save the file first)
SPECIES_DIR = os.path.join(OUT_DIR, "species")   # one mesh per tree / furniture type
TILE_SIZE = 150.0                       # metres
EXPORT_FORMAT = 'GLTF_SEPARATE'         # or 'GLB' (textures embedded per file)
ONLY = None                             # e.g. {"trees", "furniture"} to export only some classes; None = all
MAX_PER_BATCH = 1500                    # 'object' mode classes: max placements held in memory per batch
REUSE_GRID = True                       # reuse tile grid + world origin from an existing manifest.json
REMOVE_OLD_MESH_TILES = False           # delete old t??_??_<class>.gltf/.bin of classes exported as 'instances'

# Each class points to an object ("object") or a collection ("collection").
# A value can be one name or a list of names, e.g. "object": ["katuvalot_helper", "kadunkalusteet_helper"].
# mode:
#   split     = cut the mesh along tile borders (terrain, surfaces, water)
#   object    = each object / geometry-nodes instance goes whole into one tile (buildings)
#   islands   = split by loose parts, each part goes whole into one tile
#   instances = each distinct source mesh is exported ONCE (tiles/species/) and every placement is stored
#               as a transform in a small per-tile .json file (trees, furniture); Godot draws them with MultiMesh
CLASSES = {
    "paved":     {"object":     "ota_paallystetty_edited_01_draped", "mode": "split"},
    "unpaved":   {"object":     "ota_paallystamaton_edited_01_draped",                    "mode": "split"},
    "terrain":   {"object":     "tapio-ota_parempi_korkeusmalli_1m_cut",                "mode": "split"},
    "water":     {"object":     "tapio-ota_vesi_mtk_2007",                          "mode": "split"},
    "buildings": {"collection": "3D-rakennukset uusi",                               "mode": "object"},
    "furniture": {"object":     ["katuvalot_helper", "kadunkalusteet_helper"],      "mode": "instances"},
    "trees":     {"object": "puut_pisteet_helper", "mode": "instances"},
    "forest":    {"object": "puut_alueet_helper",  "mode": "instances"},
}
COLLISION = {"terrain", "buildings"}    # Godot creates trimesh collision for nodes named '*-col'
# ======================================================

T = TILE_SIZE
EXT = ".glb" if EXPORT_FORMAT == 'GLB' else ".gltf"
DEFAULT_MAT = "__tile_default__"
_default_mat = None
_t_start = time.time()
_last_progress = 0.0

# Blender (Z up) -> Godot / glTF (Y up): (x, y, z) -> (x, z, -y)
AXIS = Matrix(((1, 0, 0), (0, 0, 1), (0, -1, 0)))
AXIS_T = AXIS.transposed()

# Runs in a separate, clean Blender process, once per scratch file. The scratch file contains the objects
# together with their (original) materials and images. Colour nodes the glTF exporter cannot follow are
# bypassed on the loaded copies only; your project is never opened or modified.
HELPER = r'''
import bpy, os, sys

scratch, out_dir, fmt, ext = sys.argv[sys.argv.index("--") + 1:][:4]
PASS = {"ShaderNodeGamma", "ShaderNodeBrightContrast", "ShaderNodeHueSaturation", "ShaderNodeRGBCurve"}


def short(node):
    s = node.bl_idname.replace("ShaderNode", "")
    if s in ("Mix", "MixRGB"):
        s += "(" + str(getattr(node, "blend_type", "")) + ")"
    return s


def coords(img_node):
    links = img_node.inputs["Vector"].links
    if not links:
        return "UV (default)"
    node, sock = links[0].from_node, links[0].from_socket.name
    via = ""
    if node.bl_idname == "ShaderNodeMapping":
        via = "via Mapping from "
        up = node.inputs["Vector"].links
        if up:
            node, sock = up[0].from_node, up[0].from_socket.name
        else:
            sock = "?"
    return via + node.bl_idname.replace("ShaderNode", "") + "." + sock


def simplify_and_report(mat):
    if not (mat.use_nodes and mat.node_tree):
        return mat.name + ": no node tree (flat colour)"
    nt = mat.node_tree
    parts = []
    for bsdf in [n for n in nt.nodes if n.bl_idname == "ShaderNodeBsdfPrincipled"]:
        sock = bsdf.inputs["Base Color"]
        if not sock.is_linked:
            parts.append("base colour not linked")
            continue
        node, src = sock.links[0].from_node, sock.links[0].from_socket
        bypassed = []
        while node.bl_idname in PASS and node.inputs["Color"].is_linked:
            bypassed.append(short(node))
            l = node.inputs["Color"].links[0]
            node, src = l.from_node, l.from_socket
        if bypassed:
            nt.links.new(src, sock)
            parts.append("bypassed " + "+".join(bypassed))
        parts.append("base colour <- " + short(node))
    for n in nt.nodes:
        if n.bl_idname == "ShaderNodeTexImage":
            parts.append("image '%s' coords=%s" % (n.image.name if n.image else None, coords(n)))
    return mat.name + ": " + "; ".join(parts)


for o in list(bpy.data.objects):
    bpy.data.objects.remove(o)

before = {m.name for m in bpy.data.materials}
with bpy.data.libraries.load(scratch, link=False) as (src, dst):
    dst.objects = list(src.objects)

for mat in list(bpy.data.materials):
    if mat.name not in before:
        print("MATREPORT " + simplify_and_report(mat), flush=True)

scene = bpy.context.scene
vl = bpy.context.view_layer
n = 0
for ob in list(bpy.data.objects):
    ca = ob.data.color_attributes
    if len(ca) and ca.active_color is None:
        ca.active_color = ca[0]
    stem = ob.name[:-4] if ob.name.endswith("-col") else ob.name
    scene.collection.objects.link(ob)
    vl.update()
    for o in list(bpy.context.selected_objects):
        o.select_set(False)
    ob.select_set(True)
    vl.objects.active = ob
    bpy.ops.export_scene.gltf(
        filepath=os.path.join(out_dir, stem + ext), export_format=fmt,
        use_selection=True, export_yup=True, export_apply=False, export_texture_dir="textures")
    scene.collection.objects.unlink(ob)
    bpy.data.objects.remove(ob)
    n += 1
print("TILE_EXPORT_DONE", n, flush=True)
'''


def log(msg):
    print(f"[{time.time() - _t_start:7.1f}s] {msg}", flush=True)


def progress(msg, every=2.0):
    """Throttled log: prints at most once per `every` seconds."""
    global _last_progress
    now = time.time()
    if now - _last_progress >= every:
        _last_progress = now
        log(msg)


def as_list(v):
    return [v] if isinstance(v, str) else list(v)


def sanitize(name):
    return re.sub(r"[^A-Za-z0-9_-]+", "_", name).strip("_") or "unnamed"


def resolve_names(cfg):
    """Names of all original objects a class points to."""
    names = set()
    for n in as_list(cfg.get("object", [])):
        ob = bpy.data.objects.get(n)
        if ob is None:
            raise RuntimeError(f"Object not found: {n!r}")
        names.add(ob.name)
    for n in as_list(cfg.get("collection", [])):
        c = bpy.data.collections.get(n)
        if c is None:
            raise RuntimeError(f"Collection not found: {n!r}")
        names.update(o.name for o in c.all_objects)
    return names


def default_material():
    global _default_mat
    if _default_mat is None:
        _default_mat = bpy.data.materials.new("tile_default")
    return _default_mat


def tidx(v, o):
    return math.floor((v - o) / T)


def iter_class(names):
    """Yield (evaluated object, world matrix) for the given original object names.
    The yielded object is only valid until the loop moves on: use it immediately, never store it."""
    for inst in bpy.context.evaluated_depsgraph_get().object_instances:
        owner = inst.parent.original if inst.is_instance else inst.object.original
        if owner.name in names and inst.object.type == 'MESH':
            yield inst.object, inst.matrix_world.copy()


def bbox_world(obj, matrix):
    xs, ys = [], []
    for c in obj.bound_box:
        w = matrix @ Vector(c)
        xs.append(w.x)
        ys.append(w.y)
    return min(xs), max(xs), min(ys), max(ys)


def object_bm(obj, matrix):
    me = obj.to_mesh()                  # temporary evaluated copy
    bm = bmesh.new()
    bm.from_mesh(me)
    # material NAMES of the original materials (the evaluated mesh only holds temporary copies)
    mats = [(m.original.name if m else None) for m in me.materials]
    obj.to_mesh_clear()
    bm.transform(matrix)                # transform applied to the copy only
    return bm, mats


def basis9(m):
    """The 3x3 part of a Blender matrix converted to Godot axes, as 9 numbers: the images of the
    x, y and z axis one after another (the columns of the basis)."""
    b = AXIS @ m.to_3x3() @ AXIS_T
    return [b[0][0], b[1][0], b[2][0], b[0][1], b[1][1], b[2][1], b[0][2], b[1][2], b[2][2]]


def bm_bounds(verts):
    xs = [v.co.x for v in verts]
    ys = [v.co.y for v in verts]
    return min(xs), max(xs), min(ys), max(ys)


def cut(bm, co, no):
    geom = bm.verts[:] + bm.edges[:] + bm.faces[:]
    bmesh.ops.bisect_plane(bm, geom=geom, dist=1e-5, plane_co=co, plane_no=no)


def split_bm(bm, ox, oy, label=""):
    x0, x1, y0, y1 = bm_bounds(bm.verts)
    xs = range(tidx(x0, ox) + 1, tidx(x1, ox) + 1)
    ys = range(tidx(y0, oy) + 1, tidx(y1, oy) + 1)
    total = len(xs) + len(ys)
    done = 0
    for k in xs:
        cut(bm, (ox + k * T, 0, 0), (1, 0, 0))
        done += 1
        progress(f"{label}: cut {done}/{total}", every=3.0)
    for k in ys:
        cut(bm, (0, oy + k * T, 0), (0, 1, 0))
        done += 1
        progress(f"{label}: cut {done}/{total}", every=3.0)


def face_islands(bm):
    seen, out = set(), []
    for f in bm.faces:
        if f in seen:
            continue
        stack, grp = [f], []
        seen.add(f)
        while stack:
            cur = stack.pop()
            grp.append(cur)
            for e in cur.edges:
                for nf in e.link_faces:
                    if nf not in seen:
                        seen.add(nf)
                        stack.append(nf)
        out.append(grp)
    return out


def get_tile(tiles, key):
    return tiles.setdefault(key, {"bm": bmesh.new(), "mats": []})


def add_faces(tile, src, faces, src_mats, offset):
    dst = tile["bm"]
    uv_src = src.loops.layers.uv.active
    uv_dst = (dst.loops.layers.uv.get(uv_src.name) or dst.loops.layers.uv.new(uv_src.name)) if uv_src else None
    # colour attributes (point and corner domain, byte and float)
    vcols, lcols = [], []
    for kind in ("color", "float_color"):
        sv, dv = getattr(src.verts.layers, kind, None), getattr(dst.verts.layers, kind, None)
        if sv is not None and dv is not None:
            for s in sv:
                vcols.append((s, dv.get(s.name) or dv.new(s.name)))
        sl, dl = getattr(src.loops.layers, kind, None), getattr(dst.loops.layers, kind, None)
        if sl is not None and dl is not None:
            for s in sl:
                lcols.append((s, dl.get(s.name) or dl.new(s.name)))
    vmap = {}
    for f in faces:
        vs = []
        for v in f.verts:
            nv = vmap.get(v)
            if nv is None:
                nv = dst.verts.new(v.co - offset)
                for s, d in vcols:
                    nv[d] = v[s]
                vmap[v] = nv
            vs.append(nv)
        try:
            nf = dst.faces.new(vs)
        except ValueError:
            continue
        name = (src_mats[f.material_index] if f.material_index < len(src_mats) else None) or DEFAULT_MAT
        if name not in tile["mats"]:
            tile["mats"].append(name)
        nf.material_index = tile["mats"].index(name)
        nf.smooth = f.smooth
        for ls, ld in zip(f.loops, nf.loops):
            if uv_src:
                ld[uv_dst].uv = ls[uv_src].uv
            for s, d in lcols:
                ld[d] = ls[s]


def make_batches(tile_counts):
    """Group whole tiles (row by row) into batches of at most MAX_PER_BATCH placements.
    A tile is never split across batches; a tile above the limit becomes a batch of its own."""
    batches, cur, n = [], set(), 0
    for key in sorted(tile_counts, key=lambda k: (k[1], k[0])):
        c = tile_counts[key]
        if cur and n + c > MAX_PER_BATCH:
            batches.append(cur)
            cur, n = set(), 0
        cur.add(key)
        n += c
    if cur:
        batches.append(cur)
    return batches


def grid_from_manifest(old):
    """(grid origin x, y, world origin x, y) of an existing manifest, or None."""
    wx0, wy0 = old["world_origin"]
    if "grid_origin" in old:
        return old["grid_origin"][0], old["grid_origin"][1], wx0, wy0
    for key, entry in old.get("tiles", {}).items():      # older manifests: deduce it from a tile entry
        i, j = (int(v) for v in key.split("_"))
        cx = entry["pos"][0] + wx0
        cy = wy0 - entry["pos"][2]
        return round((cx - (i + 0.5) * T) / T) * T, round((cy - (j + 0.5) * T) / T) * T, wx0, wy0
    return None


def run(scratch_dir):
    if not bpy.data.filepath:
        raise RuntimeError("Save the .blend first: the output folder is relative to it")
    os.makedirs(OUT_DIR, exist_ok=True)
    log(f"output folder: {OUT_DIR}")
    log(f"scratch folder: {scratch_dir}")
    helper_path = os.path.join(scratch_dir, "export_helper.py")
    with open(helper_path, "w") as fh:
        fh.write(HELPER)

    names_of = {cls: resolve_names(cfg) for cls, cfg in CLASSES.items()}
    owner_classes = {}
    for cls, names in names_of.items():
        for n in names:
            owner_classes.setdefault(n, []).append(cls)

    mpath = os.path.join(OUT_DIR, "manifest.json")
    old = None
    if os.path.exists(mpath):
        try:
            with open(mpath) as fh:
                old = json.load(fh)
        except Exception as e:
            log(f"WARNING: could not read the existing manifest ({e}); it will be replaced")

    # pass 1: one scan over the scene for counts, bounds, object-mode centres and instance placements.
    log("scanning scene...")
    counts = {c: 0 for c in CLASSES}
    centres = {c: [] for c, cfg in CLASSES.items() if cfg["mode"] == "object"}
    placements = {c: [] for c, cfg in CLASSES.items() if cfg["mode"] == "instances"}
    species = {}            # species key -> {"cls", "src", "mesh", "bm", "mats", "faces", "count"}
    species_of = {}         # (class, source object name) -> species key, or None when it has no geometry
    seen = set()
    mn = Vector((1e18, 1e18))
    mx = Vector((-1e18, -1e18))
    n_iter = 0
    for inst in bpy.context.evaluated_depsgraph_get().object_instances:
        n_iter += 1
        progress(f"scanning: {n_iter} instances checked")
        owner = inst.parent.original if inst.is_instance else inst.object.original
        classes = owner_classes.get(owner.name)
        if not classes or inst.object.type != 'MESH':
            continue
        x0, x1, y0, y1 = bbox_world(inst.object, inst.matrix_world)
        seen.add(owner.name)
        mn.x, mn.y = min(mn.x, x0), min(mn.y, y0)
        mx.x, mx.y = max(mx.x, x1), max(mx.y, y1)
        for cls in classes:
            counts[cls] += 1
            cmode = CLASSES[cls]["mode"]
            if cmode == "object":
                centres[cls].append(((x0 + x1) / 2, (y0 + y1) / 2))
            elif cmode == "instances":
                src = inst.object.original
                sk = species_of.get((cls, src.name), False)
                if sk is False:                          # first time this source mesh is seen
                    bm, mats = object_bm(inst.object, Matrix.Identity(4))
                    if bm.faces:
                        base = f"{cls}_{sanitize(src.name)}"
                        key, k = base, 2
                        while key in species:
                            key = f"{base}_{k}"
                            k += 1
                        species[key] = {"cls": cls, "src": src.name, "mesh": src.data.name if src.data else "?",
                                        "bm": bm, "mats": mats, "faces": len(bm.faces), "count": 0}
                        sk = key
                    else:
                        bm.free()
                        sk = None
                    species_of[(cls, src.name)] = sk
                if sk is not None:
                    species[sk]["count"] += 1
                    m = inst.matrix_world
                    placements[cls].append((sk, basis9(m), m.translation.x, m.translation.y, m.translation.z))
    inst = owner = None                 # drop references to temporary instance data
    for cls in CLASSES:
        extra = ""
        if cls in placements:
            extra = f", {len(placements[cls])} placements of " \
                    f"{sum(1 for s in species.values() if s['cls'] == cls)} species"
        log(f"{cls}: {counts[cls]} meshes found{extra}")
        missing = names_of[cls] - seen
        if missing:
            ex = ", ".join(sorted(missing)[:5])
            log(f"  WARNING {cls}: {len(missing)} object(s) produced no mesh "
                f"(hidden in viewport, disabled, or not a mesh?) e.g. {ex}")
    if mn.x > mx.x:
        raise RuntimeError("No geometry found in any class")

    # grid: computed from the scene, or reused from the existing manifest so that partial runs line up
    ox, oy = math.floor(mn.x / T) * T, math.floor(mn.y / T) * T
    wx, wy = (mn.x + mx.x) / 2, (mn.y + mx.y) / 2     # Godot world origin
    log(f"grid computed from the scene: origin ({ox}, {oy}), world origin ({wx:.3f}, {wy:.3f})")
    same_size = bool(old) and abs(old.get("tile_size", -1) - T) < 1e-9 and "world_origin" in old
    if REUSE_GRID and same_size:
        g = grid_from_manifest(old)
        if g:
            ox, oy, wx, wy = g
            log(f"reusing the grid of the existing manifest: origin ({ox}, {oy}), world origin ({wx:.3f}, {wy:.3f})")

    manifest = None
    if same_size:
        g = grid_from_manifest(old)
        if g and abs(g[0] - ox) < 1e-6 and abs(g[1] - oy) < 1e-6 and abs(g[2] - wx) < 1e-6 and abs(g[3] - wy) < 1e-6:
            manifest = old
    if manifest is None:
        if old:
            log("WARNING: existing manifest uses a different grid or tile size and will be replaced")
        manifest = {}
    manifest["tile_size"] = T
    manifest["world_origin"] = [wx, wy]
    manifest["grid_origin"] = [ox, oy]
    manifest.setdefault("tiles", {})
    manifest.setdefault("species", {})

    def centre(key):
        return Vector((ox + (key[0] + 0.5) * T, oy + (key[1] + 0.5) * T, 0.0))

    def write_manifest():
        with open(mpath, "w") as fh:
            json.dump(manifest, fh, indent=1)

    def clear_class(cls):
        """Remove the class's entries from the manifest before it is exported again."""
        for k in list(manifest["tiles"].keys()):
            files = manifest["tiles"][k]["files"]
            files.pop(cls, None)
            if not files:
                del manifest["tiles"][k]

    def remove_old_mesh_tiles(cls):
        pat = re.compile(rf"^t-?\d+_-?\d+_{re.escape(cls)}\.(gltf|glb|bin)$")
        n = 0
        for fn in os.listdir(OUT_DIR):
            if pat.match(fn):
                os.remove(os.path.join(OUT_DIR, fn))
                n += 1
        log(f"{cls}: removed {n} old per-tile mesh file(s)")

    failures = []
    reported = set()

    def run_export_process(scratch, out_dir):
        cmd = [bpy.app.binary_path, "--background", "--factory-startup", "--python", helper_path,
               "--", scratch, out_dir, EXPORT_FORMAT, EXT]
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, encoding="utf-8", errors="replace", bufsize=1)
        tail = collections.deque(maxlen=15)
        finished = False
        for line in proc.stdout:
            line = line.rstrip()
            tail.append(line)
            if line.startswith("MATREPORT "):
                rep = line[len("MATREPORT "):]
                if rep not in reported:
                    reported.add(rep)
                    log("  material: " + rep)
            elif line.startswith("TILE_EXPORT_DONE"):
                finished = True
        proc.wait()
        return proc.returncode, finished, list(tail)

    def export_items(label, items, out_dir, tag):
        """items: [(object name, bmesh, material names)]. The bmeshes are consumed (freed).
        Writes them to a scratch .blend, exports that in a separate Blender process, and returns the set
        of object names whose file was written."""
        objs = []
        for name, bm, mnames in items:
            if not bm.faces:
                bm.free()
                continue
            me = bpy.data.meshes.new(name)
            bm.to_mesh(me)
            bm.free()
            for mname in mnames:
                # an empty material slot (None) or the placeholder name gets the default material,
                # so the slot positions and the face material indices stay valid
                mat = None if (mname is None or mname == DEFAULT_MAT) else bpy.data.materials.get(mname)
                me.materials.append(mat or default_material())
            objs.append(bpy.data.objects.new(name, me))
        if not objs:
            return set()
        names = [o.name for o in objs]
        scratch = os.path.join(scratch_dir, f"{label}_{tag}.blend")
        log(f"{label}: writing {len(objs)} object(s) to scratch file {tag}")
        bpy.data.libraries.write(scratch, set(objs), path_remap='ABSOLUTE', fake_user=True)
        meshes = [o.data for o in objs]
        for o in objs:
            bpy.data.objects.remove(o)
        for me in meshes:
            bpy.data.meshes.remove(me)
        objs = meshes = None
        os.makedirs(out_dir, exist_ok=True)
        log(f"{label}: exporting {len(names)} object(s) in a separate Blender process")
        t0 = time.time()
        rc, finished, tail = run_export_process(scratch, out_dir)
        written = set()
        for n in names:
            stem = n[:-4] if n.endswith("-col") else n
            p = os.path.join(out_dir, stem + EXT)
            if os.path.exists(p) and os.path.getmtime(p) >= t0 - 1.0:
                written.add(n)
        if rc != 0 or not finished or len(written) < len(names):
            failures.append(os.path.basename(scratch))
            log(f"  WARNING {label}: export process exit code {rc}, {len(written)}/{len(names)} written; "
                f"scratch file kept: {scratch}")
            for line in tail:
                log("    | " + line)
        else:
            os.remove(scratch)
        gc.collect()
        return written

    def stage_and_export(cls, tiles, tag):
        """Export the tile bmeshes of a mesh class and register the written tiles in the manifest."""
        items, info = [], {}
        for key, tile in tiles.items():
            if not tile["bm"].faces:
                tile["bm"].free()
                continue
            stem = f"t{key[0]:02d}_{key[1]:02d}_{cls}"
            name = stem + ("-col" if cls in COLLISION else "")
            items.append((name, tile["bm"], tile["mats"]))
            info[name] = (key, stem)
        tiles.clear()
        written = export_items(cls, items, OUT_DIR, tag)
        for name in written:
            key, stem = info[name]
            c = centre(key)
            entry = manifest["tiles"].setdefault(
                f"{key[0]}_{key[1]}", {"pos": [c.x - wx, 0.0, -(c.y - wy)], "files": {}})
            entry["files"][cls] = stem + EXT
        write_manifest()                 # saved after every batch so a crash doesn't lose finished work
        return len(written)

    # pass 2: build and export per class
    active = [c for c in CLASSES if not ONLY or c in ONLY]
    for ci, cls in enumerate(active, 1):
        cfg = CLASSES[cls]
        mode = cfg["mode"]
        names = names_of[cls]
        n_src = counts[cls]
        t_cls = time.time()
        total_tiles = 0
        log(f"=== class {ci}/{len(active)}: {cls} ({n_src} mesh(es), mode={mode}) ===")
        clear_class(cls)

        if mode == "instances":
            recs = placements[cls]
            sp_keys = sorted((k for k, s in species.items() if s["cls"] == cls and s["count"] > 0),
                             key=lambda k: -species[k]["count"])
            log(f"{cls}: {len(recs)} placements of {len(sp_keys)} species")
            for k in sp_keys:
                s = species[k]
                log(f"  {k}: {s['count']} placements, {s['faces']} faces "
                    f"(object '{s['src']}', mesh '{s['mesh']}')")
            for k in [k for k in manifest["species"] if k.startswith(cls + "_")]:
                del manifest["species"][k]
            if REMOVE_OLD_MESH_TILES:
                remove_old_mesh_tiles(cls)

            # 1. each species mesh once, in its own local space
            items = [(k, species[k]["bm"], species[k]["mats"]) for k in sp_keys]
            written = export_items(cls, items, SPECIES_DIR, "species")
            for k in sp_keys:
                if k in written:
                    manifest["species"][k] = f"species/{k}{EXT}"
                else:
                    log(f"  WARNING {cls}: species mesh '{k}' was not written")

            # 2. the transforms, grouped per tile (positions relative to the tile centre, Godot axes)
            per_tile = {}
            for sk, b9, tx, ty, tz in recs:
                tk = (tidx(tx, ox), tidx(ty, oy))
                o = AXIS @ (Vector((tx, ty, tz)) - centre(tk))
                arr = per_tile.setdefault(tk, {}).setdefault(sk, [])
                arr.extend(round(v, 5) for v in b9)
                arr.extend((round(o.x, 4), round(o.y, 4), round(o.z, 4)))
            n_written = 0
            for tk, by_species in per_tile.items():
                fname = f"t{tk[0]:02d}_{tk[1]:02d}_{cls}.json"
                with open(os.path.join(OUT_DIR, fname), "w") as fh:
                    json.dump({"version": 1, "class": cls, "species": by_species}, fh, separators=(",", ":"))
                c = centre(tk)
                entry = manifest["tiles"].setdefault(
                    f"{tk[0]}_{tk[1]}", {"pos": [c.x - wx, 0.0, -(c.y - wy)], "files": {}})
                entry["files"][cls] = fname
                n_written += sum(len(v) // 12 for v in by_species.values())
            write_manifest()
            total_tiles = len(per_tile)
            log(f"{cls}: {n_written} placements written to {total_tiles} tile file(s) (scan found {len(recs)})")

        elif mode == "object":
            # batched by number of placements, so memory use stays bounded
            tile_counts = collections.Counter((tidx(cx, ox), tidx(cy, oy)) for cx, cy in centres[cls])
            batches = make_batches(tile_counts)
            nb = len(batches)
            log(f"{cls}: {len(tile_counts)} tiles in {nb} batch(es), at most {MAX_PER_BATCH} placements each")
            warned = False
            for bi, batch in enumerate(batches, 1):
                tiles = {}
                placed = 0
                for obj, m in iter_class(names):
                    x0, x1, y0, y1 = bbox_world(obj, m)
                    key = (tidx((x0 + x1) / 2, ox), tidx((y0 + y1) / 2, oy))
                    if key not in batch:
                        continue
                    if not warned and (x1 - x0 > T or y1 - y0 > T):
                        warned = True
                        log(f"  WARNING {cls}: '{obj.name}' is larger than a tile and goes whole into one tile; "
                            f"use mode 'split' or 'islands' if it is a bulk mesh")
                    bm, mats = object_bm(obj, m)
                    if bm.faces:
                        add_faces(get_tile(tiles, key), bm, bm.faces[:], mats, centre(key))
                    bm.free()
                    placed += 1
                    progress(f"{cls}: batch {bi}/{nb}: {placed} placed")
                obj = None
                log(f"{cls}: batch {bi}/{nb}: {placed} placed, {len(tiles)} tile(s)")
                total_tiles += stage_and_export(cls, tiles, f"b{bi}")

        else:   # split / islands
            tiles = {}
            for idx, (obj, m) in enumerate(iter_class(names), 1):
                progress(f"{cls}: reading {idx}/{n_src} ({obj.name})")
                bm, mats = object_bm(obj, m)
                if not bm.faces:
                    bm.free()
                    continue
                if mode == "split":
                    log(f"{cls}: '{obj.name}' has {len(bm.faces)} faces, cutting along tile borders")
                    split_bm(bm, ox, oy, label=cls)
                    log(f"{cls}: {len(bm.faces)} faces after cutting, sorting into tiles")
                    buckets = {}
                    for f in bm.faces:
                        c = f.calc_center_median()
                        buckets.setdefault((tidx(c.x, ox), tidx(c.y, oy)), []).append(f)
                    groups = list(buckets.items())
                    log(f"{cls}: {len(groups)} tiles touched, copying faces")
                else:   # islands
                    groups = []
                    for faces in face_islands(bm):
                        verts = {v for f in faces for v in f.verts}
                        x0, x1, y0, y1 = bm_bounds(verts)
                        groups.append(((tidx((x0 + x1) / 2, ox), tidx((y0 + y1) / 2, oy)), faces))
                for gi, (key, faces) in enumerate(groups, 1):
                    add_faces(get_tile(tiles, key), bm, faces, mats, centre(key))
                    if mode == "split":
                        progress(f"{cls}: copied tile {gi}/{len(groups)}", every=3.0)
                bm.free()
                groups = buckets = faces = None
            obj = None                   # evaluated object is no longer valid after iteration
            total_tiles = stage_and_export(cls, tiles, "all")

        log(f"=== {cls}: {total_tiles} tiles exported in {time.time() - t_cls:.1f}s ===")

    for s in species.values():           # species of classes that were not exported in this run
        try:
            if s["bm"].is_valid:
                s["bm"].free()
        except Exception:
            pass
    if failures:
        log(f"WARNING: export problems in: {', '.join(failures)}")
    log("manifest written")
    return bool(failures)


def main():
    global _default_mat, _t_start, _last_progress
    _t_start = time.time()
    _last_progress = 0.0
    scratch_dir = tempfile.mkdtemp(prefix="tile_scratch_")
    keep = True                          # keep scratch files if anything goes wrong
    try:
        keep = run(scratch_dir)
        log("finished")
    finally:
        if _default_mat is not None:
            bpy.data.materials.remove(_default_mat)
            _default_mat = None
        if keep:
            log(f"scratch files kept for debugging: {scratch_dir}")
        else:
            shutil.rmtree(scratch_dir, ignore_errors=True)


main()