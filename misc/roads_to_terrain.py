"""
Drape road meshes onto a terrain and cut a lowered pit for them in the terrain.
The original objects are never modified: the result is written to NEW copies
(road names + ROAD_SUFFIX, terrain name + TERRAIN_SUFFIX).

1. Each road is copied. The copy keeps its original mesh density (no
   subdivision). Every vertex is projected straight down onto the terrain
   (same result as a Shrinkwrap modifier in Project mode along Z with an
   offset) and lifted by ROAD_OFFSET.
2. The terrain is copied. The copy is cut exactly along the outline of the
   roads with a constrained 2D triangulation (no knife or boolean operators).
   The terrain faces inside the outline are replaced by a copy lowered to
   TERRAIN_DEPTH below the road surface, joined to the surrounding terrain by
   vertical walls. Nothing next to the road is touched.
3. A check reports any road sample point that still has terrain closer than
   CHECK_MIN_GAP below it.

Everything is computed in memory in world space, and the new objects are
created only at the end, so an error during the run leaves the scene as it was.
Run from the Scripting tab. Open Window > Toggle System Console (Windows) to
follow the progress.
"""
import time

import bpy
import bmesh
import numpy as np
from mathutils import Vector
from mathutils.bvhtree import BVHTree
from mathutils.geometry import delaunay_2d_cdt

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
TERRAIN_NAME = "tapio-ota_parempi_korkeusmalli_1m"
ROAD_NAMES = [
    "ota_paallystetty_edited_01",
    "ota_paallystamaton_edited_01",
]

TERRAIN_SUFFIX = "_cut"    # name of the new terrain = TERRAIN_NAME + this
ROAD_SUFFIX = "_draped"    # name of each new road = road name + this
OVERWRITE_OUTPUT = False   # True: replace earlier results with the same names
HIDE_ORIGINALS = True      # hide the originals (viewport and render); nothing else is changed on them

DRAPE_ROADS = True       # False: keep the road heights as they are (roads already shrinkwrapped)
ROAD_OFFSET = 0.02       # road height above the terrain surface (m)
TERRAIN_DEPTH = 0.10     # terrain under the road is this far below the road (m)
PATCH_CELL = 3.0         # grid size used to pick terrain faces near the roads (m); keep above the terrain cell size
EPSILON = 1e-4           # merge distance for the triangulation (m)
CHECK_MIN_GAP = 0.02     # report terrain closer than this under the road (m)
CHECK_SPACING = 1.0      # spacing of the check points on the roads (m)
ABORT_IF_MODIFIERS = True  # stop if the objects have modifiers (they would not be reflected in the copies)
DRY_RUN = False          # True: do all the work and report, but create no objects

DOWN = Vector((0.0, 0.0, -1.0))
JITTER = ((0.0, 0.0), (1e-4, 0.0), (-1e-4, 0.0), (0.0, 1e-4), (0.0, -1e-4),
          (1e-3, 1e-3), (-1e-3, -1e-3))


def log(msg):
    print("[roads_to_terrain] " + str(msg))


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def height_at(bvhs, x, y, ztop):
    """Highest surface hit by a vertical ray at (x, y), or None."""
    for dx, dy in JITTER:
        best = None
        origin = Vector((x + dx, y + dy, ztop))
        for bvh in bvhs:
            loc = bvh.ray_cast(origin, DOWN)[0]
            if loc is not None and (best is None or loc.z > best):
                best = loc.z
        if best is not None:
            return best
    return None


def load_world_bmesh(obj):
    """Read-only use of the object's mesh: the data is copied into a bmesh."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bm.transform(obj.matrix_world)
    return bm


def store_world_bmesh(bm, mesh, matrix_world):
    bm.transform(matrix_world.inverted())
    bm.to_mesh(mesh)
    mesh.update()


def make_output_object(src, name):
    """New object with its own copy of src's mesh, in the same collections."""
    old = bpy.data.objects.get(name)
    if old is not None:
        old_mesh = old.data
        bpy.data.objects.remove(old, do_unlink=True)
        if old_mesh is not None and old_mesh.users == 0:
            bpy.data.meshes.remove(old_mesh)
    new_obj = src.copy()
    new_obj.data = src.data.copy()
    new_obj.name = name
    new_obj.data.name = name
    collections = src.users_collection or [bpy.context.scene.collection]
    for coll in collections:
        coll.objects.link(new_obj)
    return new_obj


def bary_uv(px, py, xyz, uv):
    """UV at (px, py) inside the triangle xyz, from the corner UVs."""
    (ax, ay, _az), (bx, by, _bz), (cx, cy, _cz) = xyz
    d = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
    if abs(d) < 1e-18:
        return uv[0]
    l1 = ((by - cy) * (px - cx) + (cx - bx) * (py - cy)) / d
    l2 = ((cy - ay) * (px - cx) + (ax - cx) * (py - cy)) / d
    l3 = 1.0 - l1 - l2
    return (l1 * uv[0][0] + l2 * uv[1][0] + l3 * uv[2][0],
            l1 * uv[0][1] + l2 * uv[1][1] + l3 * uv[2][1])


def triangle_lattice(p0, p1, p2, step, interior_only):
    """Points on a barycentric lattice over a triangle (numpy arrays)."""
    longest = max(np.linalg.norm(p1 - p0), np.linalg.norm(p2 - p1), np.linalg.norm(p0 - p2))
    n = max(1, int(np.ceil(longest / step)))
    if interior_only and n < 3:
        return ((p0 + p1 + p2) / 3.0)[None, :]
    i, j = np.meshgrid(np.arange(n + 1), np.arange(n + 1))
    if interior_only:
        m = (i > 0) & (j > 0) & (i + j < n)
    else:
        m = (i + j) <= n
    u = (i[m] / n)[:, None]
    v = (j[m] / n)[:, None]
    return p0 + u * (p1 - p0) + v * (p2 - p0)


def tri_points(tri):
    return np.array([tuple(l.vert.co) for l in tri], dtype=np.float64)


# ---------------------------------------------------------------------------
# Roads
# ---------------------------------------------------------------------------
def drape(bm, terrain_bvh, ztop, offset):
    misses = 0
    for v in bm.verts:
        z = height_at([terrain_bvh], v.co.x, v.co.y, ztop)
        if z is None:
            misses += 1
        else:
            v.co.z = z + offset
    return misses


# ---------------------------------------------------------------------------
# Terrain
# ---------------------------------------------------------------------------
def pick_patch_faces(terrain_obj, road_bms):
    """Indices of terrain faces in the grid cells around the roads."""
    me = terrain_obj.data
    n = len(me.polygons)
    c = np.empty(n * 3, dtype=np.float32)
    me.polygons.foreach_get("center", c)
    c = c.reshape(-1, 3).astype(np.float64)
    m = np.array(terrain_obj.matrix_world, dtype=np.float64)
    c = c @ m[:3, :3].T + m[:3, 3]

    # sample points over the whole road surface (roads are not subdivided, so
    # the vertices alone could be far apart)
    chunks = []
    for bm in road_bms:
        for tri in bm.calc_loop_triangles():
            p = tri_points(tri)[:, :2]
            chunks.append(triangle_lattice(p[0], p[1], p[2], PATCH_CELL * 0.5, False))
    pts = np.concatenate(chunks)

    key = np.floor(pts / PATCH_CELL).astype(np.int64)
    off = np.array([(dx, dy) for dx in (-1, 0, 1) for dy in (-1, 0, 1)], dtype=np.int64)
    dil = (key[:, None, :] + off[None, :, :]).reshape(-1, 2)

    def code(a):
        return (a[:, 0] + (1 << 20)) * (1 << 22) + (a[:, 1] + (1 << 20))

    road_codes = np.unique(code(dil))
    fkey = np.floor(c[:, :2] / PATCH_CELL).astype(np.int64)
    return np.nonzero(np.isin(code(fkey), road_codes))[0]


def cut_terrain(tbm, tobj, road_bms, terrain_bvh, road_bvhs, ztop):
    tbm.verts.index_update()
    tbm.faces.index_update()
    tbm.faces.ensure_lookup_table()
    for rb in road_bms:
        rb.verts.index_update()

    idx = pick_patch_faces(tobj, road_bms)
    if len(idx) == 0:
        log("no terrain faces near the roads, nothing to cut")
        return None
    patch_faces = [tbm.faces[int(i)] for i in idx]
    patch_set = set(int(i) for i in idx)
    uv_layers = list(tbm.loops.layers.uv.values())
    log("%d terrain faces selected around the roads" % len(patch_faces))

    # --- input for the triangulation: terrain triangles + road outline edges
    coords, vlist, vmap = [], [], {}
    in_tris, polys = [], []
    for tri in tbm.calc_loop_triangles():
        face = tri[0].face
        if face.index not in patch_set:
            continue
        ids, xyz = [], []
        for loop in tri:
            v = loop.vert
            k = vmap.get(v.index)
            if k is None:
                k = len(coords)
                vmap[v.index] = k
                coords.append(Vector((v.co.x, v.co.y)))
                vlist.append(v)
            ids.append(k)
            xyz.append((v.co.x, v.co.y, v.co.z))
        uvs = [[tuple(l[layer].uv) for l in tri] for layer in uv_layers]
        in_tris.append((xyz, uvs, face.material_index, face.smooth))
        polys.append(ids)
    n_pv = len(coords)

    pos = neg = 0
    for xyz, _uvs, _m, _s in in_tris:
        (ax, ay, _az), (bx, by, _bz), (cx, cy, _cz) = xyz
        a2 = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)
        if a2 > 0:
            pos += 1
        elif a2 < 0:
            neg += 1
    if neg > pos:
        raise RuntimeError("The terrain normals point down. Flip them on the original "
                           "terrain first (Edit Mode > Mesh > Normals > Flip) and run again.")

    cedges = []
    for rb in road_bms:
        rmap = {}
        for e in rb.edges:
            if not e.is_boundary:
                continue
            ids = []
            for v in e.verts:
                k = rmap.get(v.index)
                if k is None:
                    k = len(coords)
                    rmap[v.index] = k
                    coords.append(Vector((v.co.x, v.co.y)))
                ids.append(k)
            if ids[0] != ids[1]:
                cedges.append((ids[0], ids[1]))
    log("%d terrain triangles, %d road outline edges" % (len(polys), len(cedges)))

    vo, _eo, fo, ov, _oe, orig_f = delaunay_2d_cdt(coords, cedges, polys, 1, EPSILON)
    log("triangulation done: %d triangles" % len(fo))

    # --- oriented triangles, each with its source terrain triangle
    tris = []
    for t, face in enumerate(fo):
        if len(face) != 3 or not orig_f[t]:
            continue
        a, b, c = face
        a2 = ((vo[b].x - vo[a].x) * (vo[c].y - vo[a].y)
              - (vo[b].y - vo[a].y) * (vo[c].x - vo[a].x))
        if abs(a2) < 1e-12:
            continue
        if a2 < 0:
            b, c = c, b
        tris.append((a, b, c, orig_f[t][0]))

    inside = []
    for a, b, c, _src in tris:
        cx = (vo[a].x + vo[b].x + vo[c].x) / 3.0
        cy = (vo[a].y + vo[b].y + vo[c].y) / 3.0
        inside.append(height_at(road_bvhs, cx, cy, ztop) is not None)

    edge_map = {}
    for t, (a, b, c, _src) in enumerate(tris):
        for u, v in ((a, b), (b, c), (c, a)):
            edge_map.setdefault((u, v) if u < v else (v, u), []).append(t)
    walls = []
    for t, (a, b, c, _src) in enumerate(tris):
        if not inside[t]:
            continue
        for u, v in ((a, b), (b, c), (c, a)):
            nbrs = edge_map[(u, v) if u < v else (v, u)]
            if any(not inside[n] for n in nbrs if n != t):
                walls.append((t, u, v))
    log("%d triangles under the roads, %d wall quads" % (sum(inside), len(walls)))

    # --- replace the old patch with the new geometry (in the in-memory copy)
    old_verts = {v for f in patch_faces for v in f.verts}
    old_edges = {e for f in patch_faces for e in f.edges}
    bmesh.ops.delete(tbm, geom=patch_faces, context='FACES_ONLY')

    top, low, zt_cache = {}, {}, {}

    def base_vert(k):
        for j in ov[k]:
            if j < n_pv:
                return vlist[j]
        return None

    def terrain_z(k, src):
        z = zt_cache.get(k)
        if z is None:
            base = base_vert(k)
            if base is not None:
                z = base.co.z
            else:
                z = height_at([terrain_bvh], vo[k].x, vo[k].y, ztop)
                if z is None:
                    xyz = in_tris[src][0]
                    z = sum(p[2] for p in xyz) / 3.0
            zt_cache[k] = z
        return z

    def top_vert(k, src):
        v = top.get(k)
        if v is None:
            v = base_vert(k)
            if v is None:
                v = tbm.verts.new((vo[k].x, vo[k].y, terrain_z(k, src)))
            top[k] = v
        return v

    def low_vert(k, src):
        v = low.get(k)
        if v is None:
            zt = terrain_z(k, src)
            zr = height_at(road_bvhs, vo[k].x, vo[k].y, ztop)
            if zr is None:
                zr = zt + ROAD_OFFSET
            v = tbm.verts.new((vo[k].x, vo[k].y, min(zt, zr - TERRAIN_DEPTH)))
            low[k] = v
        return v

    def corner_uvs(src, ks):
        xyz, uvs, _m, _s = in_tris[src]
        return [[bary_uv(vo[k].x, vo[k].y, xyz, layer_uv) for k in ks] for layer_uv in uvs]

    def add_face(verts, uvs, mat, smooth):
        try:
            f = tbm.faces.new(verts)
        except ValueError:
            return
        f.material_index = mat
        f.smooth = smooth
        for layer, layer_uvs in zip(uv_layers, uvs):
            for loop, uv in zip(f.loops, layer_uvs):
                loop[layer].uv = uv

    for t, (a, b, c, src) in enumerate(tris):
        ks = (a, b, c)
        if inside[t]:
            verts = [low_vert(k, src) for k in ks]
        else:
            verts = [top_vert(k, src) for k in ks]
        add_face(verts, corner_uvs(src, ks), in_tris[src][2], in_tris[src][3])

    for t, u, v in walls:
        src = tris[t][3]
        add_face([top_vert(u, src), top_vert(v, src), low_vert(v, src), low_vert(u, src)],
                 corner_uvs(src, (u, v, v, u)), in_tris[src][2], False)

    dead_e = [e for e in old_edges if e.is_valid and not e.link_faces]
    if dead_e:
        bmesh.ops.delete(tbm, geom=dead_e, context='EDGES')
    dead_v = [v for v in old_verts if v.is_valid and not v.link_edges]
    if dead_v:
        bmesh.ops.delete(tbm, geom=dead_v, context='VERTS')

    return {"triangles": len(tris), "inside": sum(inside), "walls": len(walls)}


# ---------------------------------------------------------------------------
# Check
# ---------------------------------------------------------------------------
def verify(tbm, road_bms, ztop):
    bvh = BVHTree.FromBMesh(tbm)
    samples = bad = 0
    worst = None
    for rb in road_bms:
        for tri in rb.calc_loop_triangles():
            p = tri_points(tri)
            for pt in triangle_lattice(p[0], p[1], p[2], CHECK_SPACING, True):
                loc = bvh.ray_cast(Vector((pt[0], pt[1], ztop)), DOWN)[0]
                if loc is None:
                    continue
                gap = pt[2] - loc.z
                samples += 1
                if worst is None or gap < worst:
                    worst = gap
                if gap < CHECK_MIN_GAP:
                    bad += 1
    return samples, bad, worst


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    t_start = time.time()
    terrain = bpy.data.objects.get(TERRAIN_NAME)
    roads = [bpy.data.objects.get(n) for n in ROAD_NAMES]
    missing = [n for n, o in zip([TERRAIN_NAME] + ROAD_NAMES, [terrain] + roads) if o is None]
    if missing:
        raise RuntimeError("Objects not found: " + ", ".join(missing))

    sources = [terrain] + roads
    out_names = [terrain.name + TERRAIN_SUFFIX] + [r.name + ROAD_SUFFIX for r in roads]
    for o in sources:
        if o.type != 'MESH':
            raise RuntimeError(o.name + " is not a mesh")
        if ABORT_IF_MODIFIERS and o.modifiers:
            raise RuntimeError("%s has modifiers (%s). The copies would not include their "
                               "effect. Remove or apply them first, or set "
                               "ABORT_IF_MODIFIERS = False." %
                               (o.name, ", ".join(m.name for m in o.modifiers)))
    if not DRY_RUN and not OVERWRITE_OUTPUT:
        existing = [n for n in out_names if bpy.data.objects.get(n) is not None]
        if existing:
            raise RuntimeError("These objects already exist: %s. Delete or rename them, or "
                               "set OVERWRITE_OUTPUT = True." % ", ".join(existing))
    if bpy.context.object and bpy.context.object.mode != 'OBJECT':
        bpy.ops.object.mode_set(mode='OBJECT')

    tbm = load_world_bmesh(terrain)
    ztop = max((terrain.matrix_world @ Vector(c)).z for c in terrain.bound_box) + 100.0
    terrain_bvh = BVHTree.FromBMesh(tbm)
    log("terrain loaded (%d faces)" % len(tbm.faces))

    road_bms = []
    for o in roads:
        rb = load_world_bmesh(o)
        if DRAPE_ROADS:
            misses = drape(rb, terrain_bvh, ztop, ROAD_OFFSET)
            log("%s: %d faces draped, %d vertices outside the terrain" %
                (o.name, len(rb.faces), misses))
        road_bms.append(rb)
    road_bvhs = [BVHTree.FromBMesh(rb) for rb in road_bms]

    stats = cut_terrain(tbm, terrain, road_bms, terrain_bvh, road_bvhs, ztop)
    if stats:
        samples, bad, worst = verify(tbm, road_bms, ztop)
        log("check: %d samples, %d with terrain closer than %.3f m below the road, "
            "smallest gap %.4f m" % (samples, bad, CHECK_MIN_GAP, worst if worst is not None else 0.0))

    if DRY_RUN:
        log("DRY_RUN is on, no objects were created")
    else:
        for src, name, bm in zip(sources, out_names, [tbm] + road_bms):
            new_obj = make_output_object(src, name)
            store_world_bmesh(bm, new_obj.data, src.matrix_world)
            log("created " + new_obj.name)
        if HIDE_ORIGINALS:
            for o in sources:
                o.hide_render = True
                try:
                    o.hide_set(True)
                except RuntimeError:
                    pass
    tbm.free()
    for rb in road_bms:
        rb.free()
    log("done in %.1f s" % (time.time() - t_start))


main()