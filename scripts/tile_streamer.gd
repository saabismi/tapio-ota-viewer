extends Node3D

@export var tiles_dir := "res://tiles/"
## Folder with the building tiles made by wallroofer. They replace the buildings in tiles_dir.
## Clear this to see the buildings of tiles_dir.
@export var buildings_dir := "res://tiles_wallroofer/"
## Folder with the road and terrain tiles made by roader. In the tiles it has, they replace the roads and
## the terrain of tiles_dir. Clear this to see the roads and terrain of tiles_dir everywhere.
@export var roads_dir := "res://tiles_roader/"
@export var focus: Node3D
@export var unload_margin := 150.0
@export var update_interval := 0.25
@export var max_pending := 8
@export var max_instances_per_frame := 2


@export_group("Load distance")

## How far each class is loaded (metres) when the camera is near the ground, where trees and buildings block the view.
@export var radius_low := {
	"terrain": 600.0, "water": 1500.0, "paved": 500.0, "unpaved": 400.0, "structures": 400.0,
	"buildings": 600.0, "furniture": 150.0, "trees": 350.0, "forest": 300.0,
}
## The same when the camera is high up. Distances between low_height and high_height change gradually.
@export var radius_high := {
	"terrain": 4000.0, "water": 4000.0, "paved": 1500.0, "unpaved": 1200.0, "structures": 1200.0,
	"buildings": 3000.0, "furniture": 150.0, "trees": 1000.0, "forest": 800.0,
}
## Camera height above ground_level (metres) up to which radius_low is used.
@export var low_height := 15.0
## Camera height above ground_level (metres) from which radius_high is used.
@export var high_height := 250.0
## Typical ground height of the area (N2000 metres).
@export var ground_level := 10.0

@export_group("View culling")

## Load only the tiles inside the camera view (frustum) plus the safety radius. Focus must be the Camera3D.
@export var use_frustum_culling := true
## Tiles closer than this (metres, to the tile edge) are kept whichever way the camera looks.
@export var safety_radius := 100.0
## The view is widened by this many degrees on every side, so small turns do not show missing tiles.
@export var view_margin_degrees := 10.0
## A tile that left the view or range is freed only after this many seconds.
@export var unload_delay := 5.0
## Approximate height range of a tile's contents (N2000 metres): centre and half range.
## Used when the manifest has no bounds for the tile.
@export var tile_height_center := 15.0
@export var tile_height_half := 40.0
@export_subgroup("FOV adaptation")
## Scale the load distances with the field of view: a smaller FOV reaches further, a wider FOV less far.
@export var fov_adapts_radius := true
@export var reference_fov := 75.0
@export var min_radius_scale := 0.5
@export var max_radius_scale := 3.0

@export_group("Material overrides (optional)")
@export var terrain_material: Material
@export var paved_material: Material
@export var unpaved_material: Material
@export var water_material: Material

@export_group("Instanced classes (trees, furniture)")
@export var cast_shadows := false
@export var foliage_alpha_scissor := true
## Replace the mesh of a species. Key = species name printed in the Output panel at start, e.g. "trees_8".
@export var mesh_overrides: Dictionary[String, Mesh] = {}
## Optional extra transform applied to every instance of a species (scale / offset fix for a replacement mesh).
@export var mesh_corrections: Dictionary[String, Transform3D] = {}

@export_group("Scan swap")
## The node with model_placer.gd. While a scan is loaded, the placeholder buildings and vegetation
## that it replaces are hidden.
@export var model_placer: Node

var _manifest := {}
var _tile_size := 500.0
var _loaded := {}       # "key|class" -> Node3D
var _pending := {}      # "key|class" -> {"path", "pos", "json"}
var _failed := {}       # "key|class" -> true, never retried until the game restarts
var _cull_since := {}   # "key|class" -> time (ms) when it stopped being wanted
var _swap_scan := {}    # swap group id -> scan id
var _overrides := {}
var _species_meshes := {}   # species name -> Mesh
var _zoom_scale := 1.0
var _stat_in_view := 0
var _stat_total := 0
var _t := 0.0

func _ready() -> void:
	var f := FileAccess.open(tiles_dir + "manifest.json", FileAccess.READ)
	if f == null:
		push_error("manifest.json not found in " + tiles_dir)
		set_process(false)
		return
	if focus == null:
		push_warning("Tile streamer: 'Focus' is not assigned, no tiles will load")
	_manifest = JSON.parse_string(f.get_as_text())
	_tile_size = _manifest["tile_size"]
	_use_wallroofer_buildings()
	_use_roader_roads()
	_overrides = {
		"terrain": terrain_material, "paved": paved_material,
		"unpaved": unpaved_material, "water": water_material,
	}
	_load_species()
	_t = update_interval   # run the first update immediately

## Swaps the buildings in the manifest for the ones in buildings_dir. Its files get their full path.
func _use_wallroofer_buildings() -> void:
	if buildings_dir == "":
		return
	var other := _read_other_manifest(buildings_dir)
	if other.is_empty():
		return
	var tiles: Dictionary = _manifest["tiles"]
	for key in tiles:
		tiles[key]["files"].erase("buildings")
	for key in other["tiles"]:
		var from: Dictionary = other["tiles"][key]
		if not from["files"].has("buildings"):
			continue
		var tile: Dictionary = tiles.get_or_add(key, {"pos": from["pos"], "files": {}})
		tile["files"]["buildings"] = buildings_dir.path_join(from["files"]["buildings"])
		if from.has("bounds"):
			tile.get_or_add("bounds", {})["buildings"] = from["bounds"]["buildings"]
	var swaps: Dictionary = _manifest.get_or_add("swaps", {})
	for scan in swaps:
		swaps[scan].erase("buildings")
	for scan in other.get("swaps", {}):
		var group: Dictionary = other["swaps"][scan]["buildings"].duplicate()
		group["file"] = buildings_dir.path_join(group["file"])
		swaps.get_or_add(scan, {})["buildings"] = group

## Swaps the roads and the terrain for the ones in roads_dir. They belong together, because roader cuts the
## terrain along its own roads, so a tile gets all of them or none.
func _use_roader_roads() -> void:
	if roads_dir == "":
		return
	var other := _read_other_manifest(roads_dir)
	if other.is_empty():
		return
	var tiles: Dictionary = _manifest["tiles"]
	for key in other["tiles"]:
		var from: Dictionary = other["tiles"][key]
		var tile: Dictionary = tiles.get_or_add(key, {"pos": from["pos"], "files": {}})
		var bounds: Dictionary = tile.get_or_add("bounds", {})
		for cls in ["terrain", "paved", "unpaved", "structures"]:
			tile["files"].erase(cls)
			bounds.erase(cls)
			if from["files"].has(cls):
				tile["files"][cls] = roads_dir.path_join(from["files"][cls])
				if from.get("bounds", {}).has(cls):
					bounds[cls] = from["bounds"][cls]

## The manifest of another tile folder, or an empty dictionary if it can't be used with tiles_dir.
func _read_other_manifest(dir: String) -> Dictionary:
	var f := FileAccess.open(dir.path_join("manifest.json"), FileAccess.READ)
	if f == null:
		push_warning("No manifest.json in %s, showing the tiles of %s" % [dir, tiles_dir])
		return {}
	var other: Variant = JSON.parse_string(f.get_as_text())
	if typeof(other) != TYPE_DICTIONARY or not (other as Dictionary).has("tiles"):
		push_error("Invalid manifest.json in " + dir)
		return {}
	if not _same_grid(other):
		push_error("The tiles in %s were made for another tile grid than %s, they are not used" % [dir, tiles_dir])
		return {}
	return other

func _same_grid(other: Dictionary) -> bool:
	if not is_equal_approx(float(other.get("tile_size", 0.0)), _tile_size):
		return false
	for key in ["world_origin", "grid_origin"]:
		var a: Array = _manifest.get(key, [0.0, 0.0])
		var b: Array = other.get(key, [0.0, 0.0])
		if absf(a[0] - b[0]) > 0.001 or absf(a[1] - b[1]) > 0.001:
			return false
	return true

func _path(file: String) -> String:
	return file if file.begins_with("res://") else tiles_dir + file

func _load_species() -> void:
	var species: Dictionary = _manifest.get("species", {})
	for sp in species:
		var mesh: Mesh = mesh_overrides.get(sp)
		if mesh == null:
			var path: String = tiles_dir + String(species[sp])
			var scene := load(path) as PackedScene
			if scene == null:
				push_warning("Species file could not be loaded: " + path)
				continue
			var root := scene.instantiate()
			var found := root.find_children("*", "MeshInstance3D", true, false)
			if found.size() > 0:
				mesh = (found[0] as MeshInstance3D).mesh
			root.free()
		if mesh == null:
			push_warning("No mesh found for species " + String(sp))
			continue
		if foliage_alpha_scissor:
			_apply_cutout(mesh)
		_species_meshes[sp] = mesh
	print("Instanced species (%d): %s" % [_species_meshes.size(), ", ".join(PackedStringArray(_species_meshes.keys()))])

func _apply_cutout(mesh: Mesh) -> void:
	var am := mesh as ArrayMesh
	if am == null:
		return
	for i in am.get_surface_count():
		var m := am.surface_get_material(i) as BaseMaterial3D
		if m != null and m.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA and m.albedo_texture != null:
			var c := m.duplicate() as BaseMaterial3D
			c.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
			c.alpha_scissor_threshold = 0.5
			am.surface_set_material(i, c)

func _process(delta: float) -> void:
	_poll_pending()
	_update_swap_visibility()
	_t += delta
	if _t >= update_interval and focus != null:
		_t = 0.0
		_update_tiles()

func _get_camera() -> Camera3D:
	var c := focus as Camera3D
	if c != null:
		return c
	return get_viewport().get_camera_3d()

## The camera's view as outward normals: a box is outside when it is completely on the outer side of one of them.
func _view_normals(cam: Camera3D) -> Array[Vector3]:
	var vsize := cam.get_viewport().get_visible_rect().size
	var aspect := vsize.x / maxf(vsize.y, 1.0)
	var half := deg_to_rad(cam.fov) * 0.5
	var half_h := half
	var half_v := half
	if cam.keep_aspect == Camera3D.KEEP_HEIGHT:
		half_h = atan(tan(half) * aspect)
	else:
		half_v = atan(tan(half) / aspect)
	var margin := deg_to_rad(view_margin_degrees)
	var tan_h := tan(minf(half_h + margin, 1.5))
	var tan_v := tan(minf(half_v + margin, 1.5))
	var b := cam.global_transform.basis.orthonormalized()
	return [b.x + b.z * tan_h, -b.x + b.z * tan_h, b.y + b.z * tan_v, -b.y + b.z * tan_v, b.z]

func _in_view(normals: Array[Vector3], eye: Vector3, box: AABB) -> bool:
	var half := box.size * 0.5
	var to := box.position + half - eye
	for n in normals:
		if n.dot(to) > n.abs().dot(half):
			return false
	return true

## Distance from a point to the nearest part of a box. Height counts, so small things are left out when seen from high up.
func _distance(p: Vector3, box: AABB) -> float:
	return p.distance_to(p.clamp(box.position, box.end))

## How far a class is loaded from this height.
func _load_radius(cls: String, height: float) -> float:
	var t := smoothstep(low_height, high_height, height)
	return lerpf(float(radius_low.get(cls, 500.0)), float(radius_high.get(cls, 1000.0)), t) * _zoom_scale

## The space that one class of a tile takes up. Buildings go whole into a tile, so they can reach outside it.
func _tile_box(tile: Dictionary, cls: String) -> AABB:
	var pos: Array = tile["pos"]
	var at := Vector3(pos[0], pos[1], pos[2])
	var b: Array = tile.get("bounds", {}).get(cls, [])
	if b.size() == 6:
		return AABB(at + Vector3(b[0], b[1], b[2]), Vector3(b[3] - b[0], b[4] - b[1], b[5] - b[2]))
	return _flat_box(at, _tile_size * (1.0 if cls == "buildings" else 0.5))

func _flat_box(at: Vector3, reach: float) -> AABB:
	var half := Vector3(reach, tile_height_half, reach)
	return AABB(Vector3(at.x, tile_height_center, at.z) - half, half * 2.0)

## Decides what to do with one tile / group of one class: load it, keep it, or free it after the delay.
func _consider(id: String, d: float, r: float, vis: bool, path: String, pos: Array, wanted: Array, now: int) -> void:
	var margin := unload_margin if _loaded.has(id) else 0.0
	if vis and d < r + margin:
		_cull_since.erase(id)
		if d < r and not _loaded.has(id) and not _pending.has(id) and not _failed.has(id):
			wanted.append([d, id, path, pos])
	elif _loaded.has(id):
		if not _cull_since.has(id):
			_cull_since[id] = now
		elif now - int(_cull_since[id]) > int(unload_delay * 1000.0):
			_loaded[id].queue_free()
			_loaded.erase(id)
			_cull_since.erase(id)

func _update_tiles() -> void:
	var p := focus.global_position
	var height := p.y - ground_level
	var cam := _get_camera()
	var persp := cam != null and cam.projection == Camera3D.PROJECTION_PERSPECTIVE
	_zoom_scale = 1.0
	if persp and fov_adapts_radius:
		_zoom_scale = clampf(tan(deg_to_rad(reference_fov) * 0.5) / tan(deg_to_rad(cam.fov) * 0.5),
				min_radius_scale, max_radius_scale)
	var normals: Array[Vector3] = []
	if use_frustum_culling and persp:
		normals = _view_normals(cam)

	var now := Time.get_ticks_msec()
	var wanted := []
	var tiles: Dictionary = _manifest["tiles"]
	_stat_total = tiles.size()
	_stat_in_view = 0
	for key in tiles:
		var tile: Dictionary = tiles[key]
		var any_visible := false
		for cls in tile["files"]:
			var box := _tile_box(tile, cls)
			var d := _distance(p, box)
			var vis := normals.is_empty() or d < safety_radius or _in_view(normals, cam.global_position, box)
			any_visible = any_visible or vis
			var r := _load_radius(cls, height)
			_consider(key + "|" + cls, d, r, vis, _path(tile["files"][cls]), tile["pos"], wanted, now)
		if any_visible:
			_stat_in_view += 1

	# swap groups: the placeholders that a georeferenced scan replaces
	var swaps: Dictionary = _manifest.get("swaps", {})
	for scan in swaps:
		var groups: Dictionary = swaps[scan]
		for cls in groups:
			var g: Dictionary = groups[cls]
			var gpos: Array = g["pos"]
			var gid := "swap_" + String(scan) + "|" + String(cls)
			_swap_scan[gid] = String(scan)
			var box := _flat_box(Vector3(gpos[0], 0.0, gpos[2]), float(g.get("radius", 0.0)))
			var gd := _distance(p, box)
			var gvis := normals.is_empty() or gd < safety_radius or _in_view(normals, cam.global_position, box)
			var gr := _load_radius(cls, height)
			_consider(gid, gd, gr, gvis, _path(g["file"]), gpos, wanted, now)

	wanted.sort_custom(func(a, b): return a[0] < b[0])
	for w in wanted:
		if _pending.size() >= max_pending:
			break
		var path: String = w[2]
		if path.ends_with(".json"):
			_pending[w[1]] = {"path": path, "pos": w[3], "json": true}
			continue
		var err := ResourceLoader.load_threaded_request(path)
		if err == OK:
			_pending[w[1]] = {"path": path, "pos": w[3], "json": false}
		else:
			_failed[w[1]] = true
			push_warning("Cannot load %s (not imported yet?)" % path)

func _update_swap_visibility() -> void:
	for id in _swap_scan:
		if not _loaded.has(id):
			continue
		var shown := false
		if model_placer != null and model_placer.has_method("is_scan_loaded"):
			shown = bool(model_placer.call("is_scan_loaded", _swap_scan[id]))
		(_loaded[id] as Node3D).visible = not shown

func _poll_pending() -> void:
	var instanced := 0
	for id in _pending.keys():
		if instanced >= max_instances_per_frame:
			break
		var p: Dictionary = _pending[id]
		var path: String = p["path"]
		var pos: Array = p["pos"]
		if p["json"]:
			var inode := _build_instanced_tile(id, path, pos)
			_pending.erase(id)
			if inode != null:
				add_child(inode)
				_loaded[id] = inode
			else:
				_failed[id] = true
			instanced += 1
			continue
		var st := ResourceLoader.load_threaded_get_status(path)
		if st == ResourceLoader.THREAD_LOAD_LOADED:
			var scene := ResourceLoader.load_threaded_get(path) as PackedScene
			var node := scene.instantiate() as Node3D
			node.position = Vector3(pos[0], pos[1], pos[2])
			var mat: Material = _overrides.get(id.get_slice("|", 1))
			if mat:
				for m in node.find_children("*", "MeshInstance3D", true, false):
					(m as MeshInstance3D).material_override = mat
			add_child(node)
			_loaded[id] = node
			_pending.erase(id)
			instanced += 1
		elif st == ResourceLoader.THREAD_LOAD_FAILED or st == ResourceLoader.THREAD_LOAD_INVALID_RESOURCE:
			_failed[id] = true
			push_warning("Failed to load " + path)
			_pending.erase(id)

func _build_instanced_tile(id: String, path: String, pos: Array) -> Node3D:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		push_warning("Cannot open " + path)
		return null
	var data: Variant = JSON.parse_string(f.get_as_text())
	if typeof(data) != TYPE_DICTIONARY:
		push_warning("Invalid instance file " + path)
		return null
	var root := Node3D.new()
	root.name = "inst_" + id.replace("|", "_")
	root.position = Vector3(pos[0], pos[1], pos[2])
	var species: Dictionary = (data as Dictionary).get("species", {})
	for sp in species:
		var mesh: Mesh = _species_meshes.get(sp)
		if mesh == null:
			continue
		var arr: Array = species[sp]
		var n := int(arr.size() / 12.0)
		if n == 0:
			continue
		var has_corr := mesh_corrections.has(sp)
		var corr := Transform3D.IDENTITY
		if has_corr:
			corr = mesh_corrections[sp]
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = mesh
		mm.instance_count = n
		for i in n:
			var o := i * 12
			var basis := Basis(
				Vector3(arr[o], arr[o + 1], arr[o + 2]),
				Vector3(arr[o + 3], arr[o + 4], arr[o + 5]),
				Vector3(arr[o + 6], arr[o + 7], arr[o + 8]))
			var t := Transform3D(basis, Vector3(arr[o + 9], arr[o + 10], arr[o + 11]))
			mm.set_instance_transform(i, t * corr if has_corr else t)
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		if cast_shadows:
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		else:
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		root.add_child(mmi)
	return root
