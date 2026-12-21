import bpy, cmath, csv, json, math, os, time
import numpy as np
from mathutils import Matrix, Vector
from mathutils.bvhtree import BVHTree

# ======================= CONFIG (one scan per run) =======================
SCAN_NAME = "gtk_lito"                  # id of this scan: used for object names and as the key in models.json
SCAN_COLLECTION = "gtk_lito"            # collection holding the imported GLB objects and the GCP empties
GLB_FILE = "gtk_lito.glb"               # file name of the GLB in the Godot project (stored in models.json)
POINTS_CSV = bpy.path.abspath("//models//gtk_lito_gcp.csv")   # id,E,N,H[,sigma_xy,sigma_h]; id = name of the empty
SCALE_MODE = "fixed"                  # "fixed": use SCALE below, "fit": fit the scale from the points
SCALE = 1.0
TERRAIN_OBJECT = "tapio-ota_parempi_korkeusmalli_1m_cut"   # DEM mesh: heights for points without H, seam fit
Z_OFFSET = 0.0                        # N2000 height = Blender z + Z_OFFSET (0 if the DEM was loaded unshifted)
SIGMA_XY = 0.10                       # default horizontal accuracy of a point, metres
SIGMA_H = 0.10                        # default accuracy of a given height, metres
SIGMA_H_DEM = 0.30                    # accuracy of a height taken from the DEM, metres
SEAM_FIT = True                       # adjust the height so the scan's ground edge meets the terrain
SEAM_MAX_SHIFT = 0.5                  # larger seam corrections are reported but not applied, metres
LIFT = 0.05                           # raise the scan above the terrain to avoid z-fighting, metres
CELL = 0.5                            # footprint raster cell size, metres
CLOSE_RADIUS = 2.0                    # holes in the footprint smaller than this are filled, metres
MODELS_JSON = bpy.path.abspath("//tiles/models.json")
# =========================================================================


def log(*a):
    print(*a, flush=True)


def read_points(path):
    with open(path, newline="", encoding="utf-8-sig") as fh:
        lines = [ln for ln in fh.read().splitlines() if ln.strip()]
    delim = ";" if ";" in lines[0] else ("\t" if "\t" in lines[0] else ",")
    rows = list(csv.reader(lines, delimiter=delim))
    head = [h.strip().lower() for h in rows[0]]
    for need in ("id", "e", "n"):
        if need not in head:
            raise RuntimeError(f"CSV needs the columns id, E, N (and optionally H, sigma_xy, sigma_h); found {head}")

    def num(r, name):
        if name not in head or head.index(name) >= len(r):
            return None
        s = r[head.index(name)].strip()
        if not s:
            return None
        if delim != ",":
            s = s.replace(",", ".")
        return float(s)

    pts = []
    for r in rows[1:]:
        if not r or not r[head.index("id")].strip():
            continue
        pts.append({"id": r[head.index("id")].strip(), "E": num(r, "e"), "N": num(r, "n"), "H": num(r, "h"),
                    "sigma_xy": num(r, "sigma_xy"), "sigma_h": num(r, "sigma_h")})
    return pts


def make_terrain_sampler(name):
    tobj = bpy.data.objects.get(name)
    if tobj is None:
        raise RuntimeError(f"Terrain object not found: {name!r}")
    log("building terrain BVH (a few seconds)...")
    bvh = BVHTree.FromObject(tobj, bpy.context.evaluated_depsgraph_get())
    mw = tobj.matrix_world.copy()
    inv = mw.inverted()
    direction = (inv.to_3x3() @ Vector((0.0, 0.0, -1.0))).normalized()

    def z_at(x, y):
        hit = bvh.ray_cast(inv @ Vector((x, y, 5000.0)), direction)
        if hit[0] is None:
            return None
        return (mw @ hit[0]).z
    return z_at


def rasterize(vxy, tris, cell, origin, shape):
    """Mark every grid cell touched by a triangle (triangles are sampled densely enough to leave no gaps)."""
    mask = np.zeros(shape, dtype=bool)
    A, B, C = vxy[tris[:, 0]], vxy[tris[:, 1]], vxy[tris[:, 2]]
    e = np.maximum(np.maximum(np.linalg.norm(B - A, axis=1), np.linalg.norm(C - B, axis=1)),
                   np.linalg.norm(A - C, axis=1))
    n = np.clip(np.ceil(e / (cell * 0.7)).astype(np.int32), 1, 256)
    for nv in np.unique(n):
        nv = int(nv)
        idx = np.nonzero(n == nv)[0]
        uv = [(i / nv, j / nv) for i in range(nv + 1) for j in range(nv + 1 - i)]
        u = np.array([p[0] for p in uv])
        v = np.array([p[1] for p in uv])
        w = 1.0 - u - v
        chunk = max(1, 400000 // len(uv))
        for s0 in range(0, len(idx), chunk):
            sel = idx[s0:s0 + chunk]
            pts = (A[sel][:, None, :] * w[None, :, None] + B[sel][:, None, :] * u[None, :, None]
                   + C[sel][:, None, :] * v[None, :, None])
            ij = np.floor((pts.reshape(-1, 2) - origin) / cell).astype(np.int64)
            ok = (ij[:, 0] >= 0) & (ij[:, 0] < shape[1]) & (ij[:, 1] >= 0) & (ij[:, 1] < shape[0])
            mask[ij[ok, 1], ij[ok, 0]] = True
    return mask


def dilate(m, r):
    for _ in range(r):
        d = m.copy()
        d[1:] |= m[:-1]
        d[:-1] |= m[1:]
        d[:, 1:] |= m[:, :-1]
        d[:, :-1] |= m[:, 1:]
        m = d
    return m


def erode(m, r):
    pad = r + 2
    p = np.pad(m, pad)
    p = ~dilate(~p, r)
    return p[pad:-pad, pad:-pad]


def close_mask(m, r):
    pad = r + 2
    p = np.pad(m, pad)
    p = dilate(p, r)
    p = ~dilate(~p, r)
    return p[pad:-pad, pad:-pad]


def mask_runs(m):
    rows = []
    for j in range(m.shape[0]):
        row = m[j]
        if not row.any():
            continue
        d = np.diff(np.concatenate(([0], row.astype(np.int8), [0])))
        starts, ends = np.nonzero(d == 1)[0], np.nonzero(d == -1)[0]
        rows.append([j, [[int(a), int(b)] for a, b in zip(starts, ends)]])
    return rows


def main():
    t0 = time.time()
    scn = bpy.context.scene
    if "crs x" not in scn or "crs y" not in scn:
        raise RuntimeError("The scene has no 'crs x' / 'crs y' custom properties (BlenderGIS origin)")
    crs_x, crs_y = float(scn["crs x"]), float(scn["crs y"])
    sc = scn.get("scale")
    if sc is not None and abs(float(sc) - 1.0) > 1e-9:
        raise RuntimeError(f"Scene property 'scale' is {sc}; this script assumes 1 Blender unit = 1 m")
    log(f"scene origin: E {crs_x}, N {crs_y} (EPSG:3067), height = Blender z + {Z_OFFSET}")

    coll = bpy.data.collections.get(SCAN_COLLECTION)
    if coll is None:
        raise RuntimeError(f"Collection not found: {SCAN_COLLECTION!r}")
    pts = read_points(POINTS_CSV)
    if len(pts) < 2:
        raise RuntimeError("At least 2 points are needed (3 or more recommended)")
    empties = {}
    for p in pts:
        ob = bpy.data.objects.get(p["id"])
        if ob is None:
            raise RuntimeError(f"No empty named {p['id']!r} (the CSV ids must match the object names)")
        empties[p["id"]] = ob

    # the GEO empty carries the placement; the scan objects hang under it (model frame = its local frame)
    geo_name = f"GEO_{SCAN_NAME}"
    geo = bpy.data.objects.get(geo_name)
    if geo is None:
        geo = bpy.data.objects.new(geo_name, None)
        geo.empty_display_type = 'ARROWS'
        geo.empty_display_size = 2.0
        coll.objects.link(geo)
    fp_name = f"FOOTPRINT_{SCAN_NAME}"
    skip = set(empties) | {geo_name, fp_name}
    roots = [o for o in coll.all_objects if o.name not in skip and o.parent is None]
    for o in roots:
        o.parent = geo
        o.matrix_parent_inverse = geo.matrix_world.inverted()
    meshes = [o for o in coll.all_objects if o.type == 'MESH' and o.name not in skip]
    if not meshes:
        raise RuntimeError("No mesh objects found in the scan collection")
    inv_geo = geo.matrix_world.inverted()
    log(f"scan: {len(meshes)} mesh object(s)")

    # --- model-frame points and world targets ---
    terrain_z = make_terrain_sampler(TERRAIN_OBJECT)
    for p in pts:
        pm = inv_geo @ empties[p["id"]].matrix_world.translation
        p["model"] = (pm.x, pm.y, pm.z)
        qx, qy = p["E"] - crs_x, p["N"] - crs_y
        if p["H"] is not None:
            qz, p["h_source"] = p["H"] - Z_OFFSET, "given"
        else:
            qz = terrain_z(qx, qy)
            if qz is None:
                raise RuntimeError(f"Point {p['id']} is outside the terrain mesh; cannot take its height from the DEM")
            p["h_source"] = "dem"
        p["world_bl"] = (qx, qy, qz)
        p["sxy"] = p["sigma_xy"] or SIGMA_XY
        p["sh"] = p["sigma_h"] or (SIGMA_H if p["h_source"] == "given" else SIGMA_H_DEM)

    # --- horizontal solve: yaw, translation (and scale) from the x,y of all points ---
    P = [complex(p["model"][0], p["model"][1]) for p in pts]
    Q = [complex(p["world_bl"][0], p["world_bl"][1]) for p in pts]
    W = [1.0 / p["sxy"] ** 2 for p in pts]
    sw = sum(W)
    pc = sum(w * x for w, x in zip(W, P)) / sw
    qc = sum(w * x for w, x in zip(W, Q)) / sw
    num = sum(w * (x - pc).conjugate() * (y - qc) for w, x, y in zip(W, P, Q))
    den = sum(w * abs(x - pc) ** 2 for w, x in zip(W, P))
    if den < 1e-9:
        raise RuntimeError("The model points are all at the same place")
    theta = cmath.phase(num)
    s_implied = abs(num) / den
    s = s_implied if SCALE_MODE == "fit" else SCALE
    t = qc - s * cmath.exp(1j * theta) * pc
    yaw_sigma = 1.0 / (s * math.sqrt(den))
    scale_sigma = 1.0 / math.sqrt(den)

    # --- vertical solve: one height offset from the weighted point heights ---
    WZ = [1.0 / p["sh"] ** 2 for p in pts]
    dz = [p["world_bl"][2] - s * p["model"][2] for p in pts]
    tz = sum(w * d for w, d in zip(WZ, dz)) / sum(WZ)

    # --- report ---
    log("")
    log("=" * 70)
    log(f"Georeference of '{SCAN_NAME}'  ({len(pts)} points, scale mode: {SCALE_MODE})")
    log("=" * 70)
    rms_xy = rms_h = 0.0
    for p, x, y, d in zip(pts, P, Q, dz):
        r_xy = abs(s * cmath.exp(1j * theta) * x + t - y)
        r_h = d - tz
        rms_xy += r_xy ** 2
        rms_h += r_h ** 2
        flag = ""
        if r_xy > 3 * p["sxy"]:
            flag += "  <-- horizontal residual above 3 sigma"
        if abs(r_h) > 3 * p["sh"]:
            flag += "  <-- height residual above 3 sigma"
        log(f"  {p['id']:>8}: horizontal {r_xy:6.3f} m, height {r_h:+7.3f} m  (height from {p['h_source']}){flag}")
    rms_xy = math.sqrt(rms_xy / len(pts))
    rms_h = math.sqrt(rms_h / len(pts))
    log(f"  RMS horizontal {rms_xy:.3f} m, RMS height {rms_h:.3f} m")
    log(f"  yaw {math.degrees(theta):.4f} deg  (uncertainty about {math.degrees(yaw_sigma):.3f} deg, "
        f"{yaw_sigma * 50:.2f} m at 50 m)")
    log(f"  scale used {s:.5f};  implied by the points {s_implied:.5f}  "
        f"(+/- {scale_sigma:.5f}, i.e. +/- {scale_sigma * 100:.2f} m over 100 m)")
    if len(pts) < 3:
        log("  WARNING: with 2 points there is no consistency check; use 3 or more")
    if yaw_sigma * 50 > 0.2:
        log("  WARNING: the points are close together or poorly spread; the rotation is uncertain")
    if SCALE_MODE == "fit" and abs(s - 1.0) > 0.02:
        log("  WARNING: the fitted scale differs from 1 by more than 2%; check the points (scans are expected metric)")
    if SCALE_MODE == "fixed" and abs(s_implied - s) > 3 * scale_sigma:
        log("  WARNING: the points imply a clearly different scale than the fixed value")

    # --- apply, to get the scan into the scene geometry ---
    G = Matrix.Translation((t.real, t.imag, tz)) @ Matrix.Rotation(theta, 4, 'Z') @ Matrix.Scale(s, 4)
    Gn = np.array(G)

    # --- footprint from the scan's actual horizontal coverage ---
    log("")
    log("computing footprint...")
    Vs, Ts, off = [], [], 0
    for o in meshes:
        me = o.data
        nv = len(me.vertices)
        co = np.empty(nv * 3, dtype=np.float32)
        me.vertices.foreach_get("co", co)
        M = np.array(inv_geo @ o.matrix_world)
        Vs.append(co.reshape(-1, 3).astype(np.float64) @ M[:3, :3].T + M[:3, 3])
        me.calc_loop_triangles()
        nt = len(me.loop_triangles)
        tri = np.empty(nt * 3, dtype=np.int32)
        me.loop_triangles.foreach_get("vertices", tri)
        Ts.append(tri.reshape(-1, 3).astype(np.int64) + off)
        off += nv
    Vm = np.concatenate(Vs)
    Tr = np.concatenate(Ts)
    Vw = Vm @ Gn[:3, :3].T + Gn[:3, 3]
    log(f"  {len(Vw)} vertices, {len(Tr)} triangles")
    pad = CLOSE_RADIUS + 2 * CELL
    gx0 = math.floor((Vw[:, 0].min() - pad) / CELL) * CELL
    gy0 = math.floor((Vw[:, 1].min() - pad) / CELL) * CELL
    nx = int(math.ceil((Vw[:, 0].max() + pad - gx0) / CELL)) + 1
    ny = int(math.ceil((Vw[:, 1].max() + pad - gy0) / CELL)) + 1
    origin = np.array([gx0, gy0])
    mask = rasterize(Vw[:, :2], Tr, CELL, origin, (ny, nx))
    mask = close_mask(mask, max(1, int(round(CLOSE_RADIUS / CELL))))
    area = mask.sum() * CELL * CELL
    log(f"  footprint {area:.0f} m2 on a {nx} x {ny} grid of {CELL} m cells")

    # --- seam fit: compare the scan's lowest points at its edge with the terrain ---
    dz_seam, dz_applied = 0.0, 0.0
    if SEAM_FIT:
        ci = np.floor((Vw[:, 0] - gx0) / CELL).astype(np.int64)
        cj = np.floor((Vw[:, 1] - gy0) / CELL).astype(np.int64)
        zmin = np.full(mask.shape, np.inf)
        np.minimum.at(zmin, (cj, ci), Vw[:, 2])
        ring = mask & ~erode(mask, 1)
        diffs = []
        for j, i in zip(*np.nonzero(ring)):
            if not np.isfinite(zmin[j, i]):
                continue
            tz_ = terrain_z(gx0 + (i + 0.5) * CELL, gy0 + (j + 0.5) * CELL)
            if tz_ is not None:
                diffs.append(tz_ - zmin[j, i])
        if len(diffs) >= 10:
            dz_seam = float(np.median(diffs))
            if abs(dz_seam) <= SEAM_MAX_SHIFT:
                dz_applied = dz_seam
            log(f"  seam fit: terrain minus scan edge, median {dz_seam:+.3f} m over {len(diffs)} edge cells"
                + ("" if dz_applied == dz_seam else f"  -> NOT applied (limit {SEAM_MAX_SHIFT} m)"))
        else:
            log("  seam fit skipped: too few edge cells with terrain below them")
    final_dz = dz_applied + LIFT
    G_final = Matrix.Translation((0.0, 0.0, final_dz)) @ G
    geo.matrix_world = G_final
    log(f"  vertical placement: true height + seam {dz_applied:+.3f} m + lift {LIFT:.3f} m = {final_dz:+.3f} m")

    # --- footprint helper object (wireframe, for checking; not exported by the tiler) ---
    old = bpy.data.objects.get(fp_name)
    if old is not None:
        om = old.data
        bpy.data.objects.remove(old)
        bpy.data.meshes.remove(om)
    z0 = float(np.percentile(Vw[:, 2], 5)) + final_dz
    verts, faces = [], []
    for j, runs in mask_runs(mask):
        y_a, y_b = gy0 + j * CELL, gy0 + (j + 1) * CELL
        for a, b in runs:
            x_a, x_b = gx0 + a * CELL, gx0 + b * CELL
            k = len(verts)
            verts += [(x_a, y_a, z0), (x_b, y_a, z0), (x_b, y_b, z0), (x_a, y_b, z0)]
            faces.append((k, k + 1, k + 2, k + 3))
    fme = bpy.data.meshes.new(fp_name)
    fme.from_pydata(verts, [], faces)
    fme.update()
    fob = bpy.data.objects.new(fp_name, fme)
    fob.display_type = 'WIRE'
    fob.hide_render = True
    coll.objects.link(fob)

    # --- models.json ---
    data = {"version": 1, "models": {}}
    if os.path.exists(MODELS_JSON):
        with open(MODELS_JSON) as fh:
            data = json.load(fh)
    crs = {"epsg": 3067, "origin_e": crs_x, "origin_n": crs_y, "height_datum": "N2000", "z_offset": Z_OFFSET}
    if "crs" in data and data["crs"] != crs:
        raise RuntimeError("models.json was written for a different scene origin / height offset; "
                           "delete it or fix the config so that the files cannot be mixed")
    data["crs"] = crs
    prev = data.setdefault("models", {}).get(SCAN_NAME, {})
    data["models"][SCAN_NAME] = {
        "file": GLB_FILE,
        "load_radius": prev.get("load_radius", 300.0),
        "nudge": prev.get("nudge", [0.0, 0.0, 0.0]),          # [dE, dN, dH] in metres, edit by hand
        "points": [{"id": p["id"], "model": [round(v, 4) for v in p["model"]],
                    "E": p["E"], "N": p["N"], "H": p["H"], "h_source": p["h_source"],
                    "sigma_xy": p["sxy"], "sigma_h": p["sh"]} for p in pts],
        "true": {"origin": [round(crs_x + t.real, 4), round(crs_y + t.imag, 4), round(tz + Z_OFFSET, 4)],
                 "yaw_deg": round(math.degrees(theta), 6), "scale": round(s, 6)},
        "fit": {"dh_seam": round(dz_applied, 4), "lift": LIFT},
        "quality": {"rms_xy": round(rms_xy, 4), "rms_h": round(rms_h, 4),
                    "yaw_sigma_deg": round(math.degrees(yaw_sigma), 4), "scale_implied": round(s_implied, 6),
                    "scale_sigma": round(scale_sigma, 6)},
        "footprint": {"cell": CELL, "origin_e": round(crs_x + gx0, 4), "origin_n": round(crs_y + gy0, 4),
                      "rows": mask_runs(mask)},
    }
    os.makedirs(os.path.dirname(MODELS_JSON), exist_ok=True)
    with open(MODELS_JSON, "w") as fh:
        json.dump(data, fh, indent=1)
    log("")
    log(f"models.json written: {MODELS_JSON}")
    log(f"scan placed under '{geo_name}', footprint object '{fp_name}'. Done in {time.time() - t0:.1f}s")


main()