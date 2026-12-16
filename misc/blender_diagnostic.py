import bpy, math, time
from mathutils import Vector

# ======================= CONFIG =======================
# Same names as in the tiler. Each class can use "object" and/or "collection" (one name or a list).
CLASSES = {
    "trees":     {"object": "puut_helper"},
    "furniture": {"object": ["katuvalot_helper", "kadunkalusteet_helper"]},
}
REPORT_PATH = bpy.path.abspath("//instance_diagnostic.txt")   # next to the .blend (save the file first)
# ======================================================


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


def mat_text(mat):
    if mat is None:
        return "(empty slot)"
    alpha = "no node tree"
    if mat.use_nodes and mat.node_tree:
        alpha = "no Principled BSDF"
        for n in mat.node_tree.nodes:
            if n.bl_idname == "ShaderNodeBsdfPrincipled":
                s = n.inputs["Alpha"]
                alpha = "alpha linked" if s.is_linked else f"alpha {s.default_value:.2f}"
                break
    return f"{mat.name} [{alpha}, render method {getattr(mat, 'surface_render_method', '?')}]"


def is_identity(mw):
    return all(abs(mw[i][j] - (1.0 if i == j else 0.0)) < 1e-4 for i in range(4) for j in range(4))


def describe_geometry(obj):
    """Read everything needed from an evaluated object. Call only while the object is valid."""
    me = obj.to_mesh()
    info = {
        "faces": len(me.polygons),
        "verts": len(me.vertices),
        "mats": [mat_text(m.original if m else None) for m in me.materials],
        "uv": [l.name for l in me.uv_layers],
        "colors": [f"{a.name} ({a.domain}/{a.data_type})" for a in me.color_attributes],
    }
    obj.to_mesh_clear()
    corners = [Vector(c) for c in obj.bound_box]
    mn = Vector((min(c.x for c in corners), min(c.y for c in corners), min(c.z for c in corners)))
    mx = Vector((max(c.x for c in corners), max(c.y for c in corners), max(c.z for c in corners)))
    info["size"] = (mx.x - mn.x, mx.y - mn.y, mx.z - mn.z)
    info["z"] = (mn.z, mx.z)
    info["mods"] = [md.name for md in obj.original.modifiers]
    info["src_identity"] = is_identity(obj.original.matrix_world)
    return info


def main():
    t0 = time.time()
    names_of = {c: resolve_names(cfg) for c, cfg in CLASSES.items()}
    owner_classes = {}
    for cls, names in names_of.items():
        for n in names:
            owner_classes.setdefault(n, []).append(cls)

    stats = {c: {} for c in CLASSES}       # class -> key -> placement statistics
    geo = {}                               # key -> geometry info (read once per unique source)
    other_types = {c: {} for c in CLASSES}
    n_iter = 0

    for inst in bpy.context.evaluated_depsgraph_get().object_instances:
        n_iter += 1
        if n_iter % 20000 == 0:
            print(f"  {n_iter} instances checked...", flush=True)
        owner = inst.parent.original if inst.is_instance else inst.object.original
        classes = owner_classes.get(owner.name)
        if not classes:
            continue
        obj = inst.object
        if obj.type != 'MESH':
            for cls in classes:
                other_types[cls][obj.type] = other_types[cls].get(obj.type, 0) + 1
            continue

        src = obj.original
        if not inst.is_instance:
            kind = "own geometry of the helper"
        elif src.name == owner.name:
            kind = "instance of the helper's INTERNAL geometry"
        else:
            kind = "instance of a source object"
        key = (owner.name, src.name, src.data.name if src.data else "?", kind)
        if key not in geo:
            geo[key] = describe_geometry(obj)

        m = inst.matrix_world
        sc = [abs(v) for v in m.to_scale()]
        zc = Vector((m[0][2], m[1][2], m[2][2]))
        tilt = math.degrees(math.acos(max(-1.0, min(1.0, zc.normalized().z)))) if zc.length > 1e-9 else 0.0
        for cls in classes:
            st = stats[cls].setdefault(key, {"count": 0, "smin": [1e18] * 3, "smax": [-1e18] * 3,
                                             "nonuni": 0, "mirror": 0, "tilt": 0.0})
            st["count"] += 1
            for i in range(3):
                st["smin"][i] = min(st["smin"][i], sc[i])
                st["smax"][i] = max(st["smax"][i], sc[i])
            if max(sc) > 1e-9 and max(sc) / max(min(sc), 1e-12) > 1.001:
                st["nonuni"] += 1
            if m.determinant() < 0:
                st["mirror"] += 1
            st["tilt"] = max(st["tilt"], tilt)

    lines = []
    add = lines.append
    add(f"Instance diagnostic, {time.strftime('%Y-%m-%d %H:%M:%S')}, file {bpy.data.filepath}")
    add(f"Scene unit scale: {bpy.context.scene.unit_settings.scale_length}   (sizes below are in Blender units)")
    add(f"Scanned {n_iter} instances in {time.time() - t0:.1f}s")

    for cls in CLASSES:
        total = sum(s["count"] for s in stats[cls].values())
        add("")
        add("=" * 78)
        add(f"{cls}: {total} placements, {len(stats[cls])} unique source mesh(es)")
        add("=" * 78)
        for t, n in other_types[cls].items():
            add(f"  note: {n} non-mesh instance(s) of type {t} ignored")
        order = sorted(stats[cls].items(), key=lambda kv: -kv[1]["count"])
        for i, (key, st) in enumerate(order, 1):
            g = geo[key]
            owner_name, src_name, data_name, kind = key
            add("")
            add(f"[{i}] {kind}")
            add(f"    owner helper: '{owner_name}', source object: '{src_name}', mesh: '{data_name}'")
            add(f"    placements: {st['count']}")
            add(f"    geometry: {g['faces']} faces, {g['verts']} vertices")
            add(f"    local size: {g['size'][0]:.2f} x {g['size'][1]:.2f} x {g['size'][2]:.2f}, "
                f"z from {g['z'][0]:.2f} to {g['z'][1]:.2f}")
            add(f"    materials: " + ("; ".join(g["mats"]) if g["mats"] else "(none)"))
            add(f"    uv maps: {', '.join(g['uv']) or '(none)'}   colour attributes: {', '.join(g['colors']) or '(none)'}")
            add(f"    source modifiers: {', '.join(g['mods']) or '(none)'}   "
                f"source object transform is identity: {'yes' if g['src_identity'] else 'NO'}")
            lo = [f"{v:.2f}" for v in st["smin"]]
            hi = [f"{v:.2f}" for v in st["smax"]]
            add(f"    placement scale per axis, min: ({', '.join(lo)})  max: ({', '.join(hi)})")
            add(f"    non-uniform scale: {st['nonuni']} placements, mirrored: {st['mirror']} placements, "
                f"max tilt from vertical: {st['tilt']:.1f} deg")

        groups = {}
        for key, st in stats[cls].items():
            g = geo[key]
            sig = (g["faces"], g["verts"], tuple(round(v, 2) for v in g["size"]))
            groups.setdefault(sig, []).append(key)
        dupes = [ks for ks in groups.values() if len(ks) > 1]
        add("")
        add(f"{cls}: {len(groups)} distinct geometries by faces/vertices/size "
            f"({len(stats[cls])} source meshes)")
        for ks in dupes:
            add("  looks like the same geometry under different names: " +
                ", ".join(f"'{k[1]}' ({stats[cls][k]['count']})" for k in ks))

    text = "\n".join(lines)
    print(text)
    with open(REPORT_PATH, "w", encoding="utf-8") as fh:
        fh.write(text + "\n")
    print(f"\nReport written to {REPORT_PATH}")


main()