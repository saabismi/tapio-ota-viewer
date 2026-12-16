import bpy, bmesh

OLD_NAME = "ota_paallystetty_taydennetty_dissolved_sw_applied"        # existing object to keep
NEW_NAME = "ota_paallystetty_taydennetty_dissolved.001"    # freshly imported object

old = bpy.data.objects[OLD_NAME]
new = bpy.data.objects[NEW_NAME]
new_mesh = new.data

bm = bmesh.new()
bm.from_mesh(new_mesh)
# bring the new geometry into the old object's local space, in case the old object has a transform
bmesh.ops.transform(bm, matrix=old.matrix_world.inverted() @ new.matrix_world, verts=bm.verts)
bm.to_mesh(old.data)
bm.free()
old.data.update()

bpy.data.objects.remove(new, do_unlink=True)
bpy.data.meshes.remove(new_mesh)