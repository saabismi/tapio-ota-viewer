import bpy, os
from collections import Counter

BUILDINGS_COLLECTION = "3D-rakennukset uusi"
TREES_OBJECT = "puut_helper"
SAMPLES = 3


def describe_material(mat, indent="    "):
    print(f"{indent}material '{mat.name}' use_nodes={mat.use_nodes} users={mat.users}")
    if not mat.use_nodes or not mat.node_tree:
        return
    for n in mat.node_tree.nodes:
        extra = ""
        if n.bl_idname == 'ShaderNodeTexImage':
            im = n.image
            if im is None:
                extra = " image=None"
            else:
                path = bpy.path.abspath(im.filepath) if im.filepath else ""
                extra = (f" image='{im.name}' source={im.source} packed={im.packed_file is not None} "
                         f"has_data={im.has_data} size={tuple(im.size)} "
                         f"file_exists={os.path.exists(path) if path else False} path='{path}'")
            extra += f" vector_linked={n.inputs['Vector'].is_linked}"
        elif n.bl_idname == 'ShaderNodeUVMap':
            extra = f" uv_map='{n.uv_map}'"
        elif n.bl_idname == 'ShaderNodeGroup':
            extra = f" group='{n.node_tree.name if n.node_tree else None}'"
        print(f"{indent}  node {n.bl_idname} '{n.name}'{extra}")


def describe_mesh(obj, label):
    me = obj.to_mesh()
    print(f"\n=== {label}: '{obj.name}' ===")
    print("  uv layers:", [(l.name, "active" if l.active else "", "render" if l.active_render else "")
                           for l in me.uv_layers])
    print("  mesh.materials:", [m.name if m else None for m in me.materials])
    print("  face material_index used:", sorted({p.material_index for p in me.polygons}))
    obj.to_mesh_clear()
    print("  slots:", [(s.link, s.material.name if s.material else None) for s in obj.material_slots])
    seen = set()
    for s in obj.material_slots:
        if s.material and s.material.name not in seen:
            seen.add(s.material.name)
            describe_material(s.material)


dg = bpy.context.evaluated_depsgraph_get()

done = 0
for ob in bpy.data.collections[BUILDINGS_COLLECTION].all_objects:
    if ob.type != 'MESH':
        continue
    describe_mesh(ob.evaluated_get(dg), "building")
    done += 1
    if done >= SAMPLES:
        break

# tree instances are only valid during iteration, so everything is read inside the loop
tally, shown = Counter(), 0
for inst in dg.object_instances:
    owner = inst.parent.original if inst.is_instance else inst.object.original
    if owner.name != TREES_OBJECT or inst.object.type != 'MESH':
        continue
    mats = tuple(s.material.name if s.material else None for s in inst.object.material_slots)
    tally[mats] += 1
    if shown < SAMPLES:
        describe_mesh(inst.object, "tree instance")
        shown += 1

print("\n=== tree material sets across all instances ===")
for mats, n in tally.most_common(15):
    print(f"  {n:6d} x {mats}")