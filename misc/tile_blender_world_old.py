import bpy, bmesh, collections, gc, json, math, os, shutil, subprocess, tempfile, time
from mathutils import Vector

# ======================= CONFIG =======================
OUT_DIR = bpy.path.abspath("//tapio-ota_tiles_03")   # next to the .blend (save the file first)
TILE_SIZE = 150.0                       # metres
EXPORT_FORMAT = 'GLTF_SEPARATE'         # or 'GLB' (textures embedded per tile)
ONLY = None                             # e.g. {"trees"} to export only some classes; None = all
MAX_PER_BATCH = 500                    # 'object' mode classes: max placements held in memory per batch
                                        # (lower it if Blender runs out of memory, e.g. 800)

# Each class points to an object ("object") or a collection ("collection").
# A value can be one name or a list of names, e.g. "object": ["katuvalot_helper", "kadunkalusteet_helper"].
# mode:
#   split   = cut the mesh along tile borders (terrain, surfaces, water)
#   object  = each object / geometry-nodes instance goes whole into one tile
#   islands = split by loose parts, each part goes whole into one tile
CLASSES = {
    "paved":     {"object":     "ota_paallystetty_edited_01_draped", "mode": "split"},
    "unpaved":   {"object":     "ota_paallystamaton_edited_01_draped",                    "mode": "split"},
    "terrain":   {"object":     "tapio-ota_parempi_korkeusmalli_1m_cut",                "mode": "split"},
    "water":     {"object":     "tapio-ota_vesi_mtk_2007",                          "mode": "split"},
    "buildings": {"collection": "3D-rakennukset uusi",                               "mode": "object"},
    "furniture": {"object":     ["katuvalot_helper", "kadunkalusteet_helper"],      "mode": "object"},
    "trees":     {"object":     "puut_helper",                                      "mode": "object"},
}
COLLISION = {"terrain", "buildings"}    # Godot creates trimesh collision for nodes named '*-col'
# ======================================================

T = TILE_SIZE
DEFAULT_MAT = "__tile_default__"
_default_mat = None
_t_start = time.time()
_last_progress = 0.0

# Runs in a separate, clean Blender process, once per scratch file. The scratch file contains the tile
# objects together with their (original) materials and images. Colour nodes the glTF exporter cannot
# follow are bypassed on the loaded copies only; your project is never opened or modified.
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
    bm.transform(matrix)                # world space, on the copy only
    return bm, mats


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

    # pass 1: one scan over the scene for counts, bounds and (object-mode) placement centres.
    # Covers ALL classes so the grid is the same even when ONLY is used.
    log("scanning scene...")
    counts = {c: 0 for c in CLASSES}
    centres = {c: [] for c, cfg in CLASSES.items() if cfg["mode"] == "object"}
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
            if cls in centres:
                centres[cls].append(((x0 + x1) / 2, (y0 + y1) / 2))
    inst = owner = None                 # drop references to temporary instance data
    for cls in CLASSES:
        log(f"{cls}: {counts[cls]} meshes found")
        missing = names_of[cls] - seen
        if missing:
            ex = ", ".join(sorted(missing)[:5])
            log(f"  WARNING {cls}: {len(missing)} object(s) produced no mesh "
                f"(hidden in viewport, disabled, or not a mesh?) e.g. {ex}")
    if mn.x > mx.x:
        raise RuntimeError("No geometry found in any class")
    ox, oy = math.floor(mn.x / T) * T, math.floor(mn.y / T) * T
    wx, wy = (mn.x + mx.x) / 2, (mn.y + mx.y) / 2     # Godot world origin
    log(f"grid origin ({ox}, {oy}), world origin ({wx:.3f}, {wy:.3f})")

    def centre(key):
        return Vector((ox + (key[0] + 0.5) * T, oy + (key[1] + 0.5) * T, 0.0))

    ext = ".glb" if EXPORT_FORMAT == 'GLB' else ".gltf"
    mpath = os.path.join(OUT_DIR, "manifest.json")
    manifest = {"tile_size": T, "world_origin": [wx, wy], "tiles": {}}
    if os.path.exists(mpath):                          # merge into an existing manifest of the same grid
        with open(mpath) as fh:
            old = json.load(fh)
        if old.get("tile_size") == T and all(abs(a - b) < 1e-6 for a, b in zip(old["world_origin"], [wx, wy])):
            manifest = old
        else:
            log("WARNING: existing manifest uses a different grid, it will be overwritten")

    def write_manifest():
        with open(mpath, "w") as fh:
            json.dump(manifest, fh, indent=1)

    failures = []
    reported = set()

    def export_scratch(cls, scratch, info):
        """Export one scratch file in a separate Blender process and register the written tiles."""
        t0 = time.time()
        cmd = [bpy.app.binary_path, "--background", "--factory-startup", "--python", helper_path,
               "--", scratch, OUT_DIR, EXPORT_FORMAT, ext]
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
        exported = 0
        for key, stem in info:
            p = os.path.join(OUT_DIR, stem + ext)
            if os.path.exists(p) and os.path.getmtime(p) >= t0 - 1.0:
                c = centre(key)
                entry = manifest["tiles"].setdefault(
                    f"{key[0]}_{key[1]}", {"pos": [c.x - wx, 0.0, -(c.y - wy)], "files": {}})
                entry["files"][cls] = stem + ext
                exported += 1
        if proc.returncode != 0 or not finished or exported < len(info):
            failures.append(os.path.basename(scratch))
            log(f"  WARNING {cls}: export process exit code {proc.returncode}, {exported}/{len(info)} tiles written; "
                f"scratch file kept: {scratch}")
            for line in tail:
                log("    | " + line)
        else:
            os.remove(scratch)
        return exported

    def stage_and_export(cls, tiles, tag):
        """Turn the tile bmeshes into meshes with their ORIGINAL materials, write them to a scratch .blend
        and export that in a separate Blender process."""
        objs, info = [], []
        for key, tile in tiles.items():
            if not tile["bm"].faces:
                tile["bm"].free()
                continue
            stem = f"t{key[0]:02d}_{key[1]:02d}_{cls}"
            name = stem + ("-col" if cls in COLLISION else "")
            me = bpy.data.meshes.new(name)
            tile["bm"].to_mesh(me)
            tile["bm"].free()
            for mname in tile["mats"]:
                mat = None if mname == DEFAULT_MAT else bpy.data.materials.get(mname)
                me.materials.append(mat or default_material())
            objs.append(bpy.data.objects.new(name, me))
            info.append((key, stem))
        tiles.clear()
        if not objs:
            return 0
        scratch = os.path.join(scratch_dir, f"{cls}_{tag}.blend")
        log(f"{cls}: writing {len(objs)} tile(s) to scratch file {tag}")
        bpy.data.libraries.write(scratch, set(objs), path_remap='ABSOLUTE', fake_user=True)
        meshes = [o.data for o in objs]
        for o in objs:
            bpy.data.objects.remove(o)
        for me in meshes:
            bpy.data.meshes.remove(me)
        objs = meshes = None
        log(f"{cls}: exporting {len(info)} tile(s) in a separate Blender process")
        exported = export_scratch(cls, scratch, info)
        write_manifest()                 # saved after every batch so a crash doesn't lose finished work
        gc.collect()
        return exported

    # pass 2: build tiles per class and export them
    active = [c for c in CLASSES if not ONLY or c in ONLY]
    for ci, cls in enumerate(active, 1):
        cfg = CLASSES[cls]
        mode = cfg["mode"]
        names = names_of[cls]
        n_src = counts[cls]
        t_cls = time.time()
        total_tiles = 0
        log(f"=== class {ci}/{len(active)}: {cls} ({n_src} mesh(es), mode={mode}) ===")

        if mode == "object":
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
        else:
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