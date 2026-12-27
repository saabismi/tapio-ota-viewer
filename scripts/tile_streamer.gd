extends Node3D

@export var tiles_dir := "res://tiles/"

## Folder with the building tiles made by wallroofer. They are shown instead of the buildings in tiles_dir.
## Clear this to leave wallroofer out.
@export var buildings_dir := "res://tiles_wallroofer/"
## Show wallroofer's buildings (true) or the old ones of tiles_dir (false). The toggle key changes this while running.
@export var use_new_buildings := true
@export var buildings_toggle_key := KEY_B

## Folder with the road and terrain tiles made by roader. In the tiles it has, they are shown instead of the roads
## and the terrain of tiles_dir. Clear this to leave roader out.
@export var roads_dir := "res://tiles_roader/"
## Show roader's roads and terrain (true) or the old ones of tiles_dir (false). The toggle key changes this while running.
@export var use_new_roads := true
@export var roads_toggle_key := KEY_N

## Folder with the plants, ground, water and sports fields made by landcoverer. In the tiles it has, they are shown
## instead of the trees, forest, water and ground colours of tiles_dir. Clear this to leave landcoverer out.
@export var landcover_dir := "res://tiles_landcoverer/"
## Show landcoverer's plants and ground (true) or the old ones of tiles_dir (false). The toggle key changes this while running.
@export var use_landcover := true
@export var landcover_toggle_key := KEY_V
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
	"undergrowth": 180.0, "landcover": 600.0,
}
## The same when the camera is high up. Distances between low_height and high_height change gradually.
@export var radius_high := {
	"terrain": 4000.0, "water": 4000.0, "paved": 1500.0, "unpaved": 1200.0, "structures": 1200.0,
	"buildings": 3000.0, "furniture": 150.0, "trees": 1000.0, "forest": 800.0,
	"undergrowth": 400.0, "landcover": 2500.0,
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
## The ground of the tiles made by landcoverer. Put your own textures in its slots tex_5 to tex_10; a slot that is
## empty gets landcoverer's texture.
@export var landcover_terrain_material: ShaderMaterial = preload("res://shaders/terrain_landcover_material.tres")
## The water of the tiles made by landcoverer. Empty = the material in its files.
@export var landcover_water_material: Material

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
var _layer_tiles := {}  # layer -> tile key -> {"old": files, "new": files, "old_bounds", "new_bounds"}
var _layer_swaps := {}  # layer -> scan id -> {"old": groups, "new": groups}
var _species_meshes := {}   # species name -> Mesh
var _ground := {}       # "key|class" -> {"node", "meshes": [[TriangleMesh, world -> mesh transform], ...]}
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
	_overrides = {
		"terrain": terrain_material, "paved": paved_material,
		"unpaved": unpaved_material, "water": water_material,
	}
	_load_species()
	_read_new_tiles()
	_t = update_interval   # run the first update immediately

## What can be changed between the old tiles and the new ones. The classes of a layer always change together: roader
## cuts the terrain along its own roads, so the terrain and the roads must come from the same program.
const LAYERS := {
	"buildings": ["buildings"],
	"roads": ["terrain", "paved", "unpaved", "structures"],
	"landcover": ["trees", "forest", "undergrowth", "landcover", "water"],
}

## Reads the tiles of wallroofer, roader and landcoverer beside the old ones, so that show_new can change between them.
func _read_new_tiles() -> void:
	var old_keys: Array = _manifest["tiles"].keys()
	var buildings := _read_other_manifest(buildings_dir)
	var roads := _read_other_manifest(roads_dir)
	var landcover := _read_other_manifest(landcover_dir)
	# wallroofer's buildings replace all the old ones, also in tiles where it has none
	_read_layer("buildings", buildings_dir, buildings, old_keys, old_keys)
	_read_layer("roads", roads_dir, roads, old_keys)
	_read_layer("landcover", landcover_dir, landcover, old_keys)
	if not landcover.is_empty():
		var names: Dictionary = landcover.get("species", {})
		for sp in names:
			names[sp] = _in_folder(landcover_dir, names[sp])
		_load_meshes(names)
		_prepare_landcover_ground(landcover.get("ground", {}))
	show_new("buildings", use_new_buildings)
	show_new("roads", use_new_roads)
	show_new("landcover", use_landcover)

## Stores the old and the new files of one layer. Changes the tiles that the new manifest has, and those in `also`.
func _read_layer(layer: String, dir: String, other: Dictionary, old_keys: Array, also: Array = []) -> void:
	_layer_tiles[layer] = {}
	_layer_swaps[layer] = {}
	if other.is_empty():
		return
	var tiles: Dictionary = _manifest["tiles"]
	for key in other["tiles"].keys() + also:
		if _layer_tiles[layer].has(key):
			continue
		var from: Dictionary = other["tiles"].get(key, {"files": {}})
		var tile: Dictionary = tiles[key] if tiles.has(key) else {"pos": from["pos"], "files": {}}
		tiles[key] = tile
		var both := {"old": {}, "new": {}, "old_bounds": {}, "new_bounds": {}}
		for cls in LAYERS[layer]:
			if tile["files"].has(cls):
				both["old"][cls] = tile["files"][cls]
				if tile.get("bounds", {}).has(cls):
					both["old_bounds"][cls] = tile["bounds"][cls]
			if from["files"].has(cls):
				both["new"][cls] = _in_folder(dir, from["files"][cls])
				if from.get("bounds", {}).has(cls):
					both["new_bounds"][cls] = from["bounds"][cls]
		if not key in old_keys:
			# outside the area of the old tiles there is nothing to go back to, so the new ones stay
			both["old"] = both["new"]
			both["old_bounds"] = both["new_bounds"]
			both["only_new"] = true
		_layer_tiles[layer][key] = both
	var swaps: Dictionary = _manifest.get_or_add("swaps", {})
	var new_swaps: Dictionary = other.get("swaps", {})
	for scan in new_swaps.keys() + (swaps.keys() if not also.is_empty() else []):
		var both := {"old": {}, "new": {}}
		for cls in LAYERS[layer]:
			if swaps.get(scan, {}).has(cls):
				both["old"][cls] = swaps[scan][cls]
			if new_swaps.get(scan, {}).has(cls):
				var group: Dictionary = new_swaps[scan][cls].duplicate()
				group["file"] = _in_folder(dir, group["file"])
				both["new"][cls] = group
		_layer_swaps[layer][scan] = both

## Changes a layer (a key of LAYERS) between the new tiles and the old ones.
func show_new(layer: String, on: bool) -> void:
	match layer:
		"buildings": use_new_buildings = on
		"roads": use_new_roads = on
		"landcover": use_landcover = on
	var side := "new" if on else "old"
	var tiles: Dictionary = _manifest["tiles"]
	for key in _layer_tiles[layer]:
		var both: Dictionary = _layer_tiles[layer][key]
		var files: Dictionary = tiles[key]["files"]
		var bounds: Dictionary = tiles[key].get_or_add("bounds", {})
		for cls in LAYERS[layer]:
			if files.get(cls) != both[side].get(cls):
				_forget(key + "|" + cls)
			files.erase(cls)
			bounds.erase(cls)
		files.merge(both[side])
		bounds.merge(both[side + "_bounds"])
		if layer == "landcover":   # the ground has another material then
			var ground: Node = _loaded.get(key + "|terrain")
			if ground != null:
				_apply_material(ground, key + "|terrain")
	for scan in _layer_swaps[layer]:
		var groups: Dictionary = _manifest["swaps"].get_or_add(scan, {})
		for cls in LAYERS[layer]:
			groups.erase(cls)
			_forget("swap_" + String(scan) + "|" + cls)
		groups.merge(_layer_swaps[layer][scan][side])
	_t = update_interval

## One line for each layer that has new tiles, for the HUD.
func layer_lines() -> PackedStringArray:
	var lines := PackedStringArray()
	for row in [
		["buildings", buildings_toggle_key, "buildings", use_new_buildings, "wallroofer"],
		["roads", roads_toggle_key, "roads and terrain", use_new_roads, "roader"],
		["landcover", landcover_toggle_key, "plants, ground and water", use_landcover, "landcoverer"],
	]:
		if not _layer_tiles.get(row[0], {}).is_empty():
			lines.append("%s  %s: %s" % [OS.get_keycode_string(row[1]), row[2], ("new (%s)" % row[4]) if row[3] else "old"])
	return lines

func _in_folder(dir: String, file: String) -> String:
	return file if file.begins_with("res://") else dir.path_join(file)

## Gives the ground material its map and fills the slots that have no texture.
func _prepare_landcover_ground(ground: Dictionary) -> void:
	if landcover_terrain_material == null or not ground.has("map"):
		return
	# read as it is, because Godot's import would compress the class numbers
	var image := Image.new()
	if image.load_png_from_buffer(FileAccess.get_file_as_bytes(_in_folder(landcover_dir, ground["map"]))) != OK:
		push_warning("Cannot read the ground map in " + landcover_dir)
		landcover_terrain_material = null
		return
	landcover_terrain_material.set_shader_parameter("class_map", ImageTexture.create_from_image(image))
	landcover_terrain_material.set_shader_parameter("map_origin", Vector2(ground["origin"][0], ground["origin"][1]))
	landcover_terrain_material.set_shader_parameter("map_size", Vector2(ground["size"][0], ground["size"][1]))
	for slot in ground.get("textures", {}):
		if landcover_terrain_material.get_shader_parameter("tex_" + slot) == null:
			landcover_terrain_material.set_shader_parameter("tex_" + slot, load(_in_folder(landcover_dir, ground["textures"][slot])))

func _forget(id: String) -> void:
	if _loaded.has(id):
		_loaded[id].queue_free()
	for d: Dictionary in [_loaded, _pending, _failed, _cull_since, _swap_scan, _ground]:
		d.erase(id)

func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.pressed or event.echo:
		return
	match (event as InputEventKey).keycode:
		buildings_toggle_key: show_new("buildings", not use_new_buildings)
		roads_toggle_key: show_new("roads", not use_new_roads)
		landcover_toggle_key: show_new("landcover", not use_landcover)

func _apply_material(node: Node, id: String) -> void:
	var cls := id.get_slice("|", 1)
	var mat: Material = _overrides.get(cls)
	var landcover: Dictionary = _layer_tiles["landcover"].get(id.get_slice("|", 0), {})
	if not landcover.is_empty() and (use_landcover or landcover.has("only_new")):
		if cls == "terrain" and landcover_terrain_material != null:
			mat = landcover_terrain_material
		elif cls == "water":
			mat = landcover_water_material
	# Surfaces lie a few centimetres above the ground, so neither may be simplified for far away.
	var exact: bool = landcover.get("new", {}).has("landcover") \
			and cls in ["landcover", "terrain", "paved", "unpaved"]
	for m in node.find_children("*", "MeshInstance3D", true, false):
		(m as MeshInstance3D).material_override = mat
		if exact:
			(m as MeshInstance3D).lod_bias = 128.0

## The manifest of another tile folder, or an empty dictionary if it can't be used with tiles_dir.
func _read_other_manifest(dir: String) -> Dictionary:
	if dir == "":
		return {}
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
		species[sp] = _path(species[sp])
	_load_meshes(species)

## Loads the plant and furniture meshes that are not there yet. `species`: name -> path.
func _load_meshes(species: Dictionary) -> void:
	for sp in species:
		if _species_meshes.has(sp):
			continue
		var mesh: Mesh = mesh_overrides.get(sp)
		if mesh == null:
			var path: String = species[sp]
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
		if landcover_dir != "" and String(species[sp]).begins_with(landcover_dir):
			mesh = _without_lods(mesh)
		_species_meshes[sp] = mesh
	print("Instanced species (%d): %s" % [_species_meshes.size(), ", ".join(PackedStringArray(_species_meshes.keys()))])

## Godot's import makes simpler versions of a mesh for far away. For plants made of a few leaf cards they lose most of the leaves.
func _without_lods(mesh: Mesh) -> Mesh:
	var triangles := 0
	for i in mesh.get_surface_count():
		triangles += int((mesh as ArrayMesh).surface_get_array_index_len(i) / 3.0) if mesh is ArrayMesh else 100000
	if triangles > 2500:
		return mesh
	var out := ArrayMesh.new()
	for i in mesh.get_surface_count():
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mesh.surface_get_arrays(i))
		out.surface_set_material(i, mesh.surface_get_material(i))
	return out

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
			_ground.erase(id)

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
			_apply_material(node, id)
			add_child(node)
			_loaded[id] = node
			_pending.erase(id)
			instanced += 1
		elif st == ResourceLoader.THREAD_LOAD_FAILED or st == ResourceLoader.THREAD_LOAD_INVALID_RESOURCE:
			_failed[id] = true
			push_warning("Failed to load " + path)
			_pending.erase(id)

## The classes one can drive on.
const GROUND_CLASSES := ["terrain", "paved", "unpaved", "structures"]

## Height of the loaded ground or road at p: the first surface below p, looking from a little above it, so that a car
## can be both on a bridge and under it. If there is nothing below, the nearest surface above. NAN if none is loaded.
func ground_height(p: Vector3, step := 1.5) -> float:
	var top := p + Vector3(0.0, step, 0.0)
	var below := NAN
	var above := NAN
	var key := _ground_tile(p)
	for cls in GROUND_CLASSES:
		for part in _ground_meshes(key + "|" + cls):
			var y := _first_hit(part, top, top + Vector3(0.0, -3000.0, 0.0))
			if not is_nan(y):
				below = y if is_nan(below) else maxf(below, y)
				continue
			y = _first_hit(part, top, top + Vector3(0.0, 300.0, 0.0))
			if not is_nan(y):
				above = y if is_nan(above) else minf(above, y)
	return above if is_nan(below) else below

## The key of the tile at p.
func _ground_tile(p: Vector3) -> String:
	var world: Array = _manifest.get("world_origin", [0.0, 0.0])
	var grid: Array = _manifest.get("grid_origin", [0.0, 0.0])
	return "%d_%d" % [floori((p.x + world[0] - grid[0]) / _tile_size), floori((-p.z + world[1] - grid[1]) / _tile_size)]

func _first_hit(part: Array, from: Vector3, to: Vector3) -> float:
	var to_mesh: Transform3D = part[1]
	var hit: Dictionary = (part[0] as TriangleMesh).intersect_segment(to_mesh * from, to_mesh * to)
	return NAN if hit.is_empty() else (to_mesh.affine_inverse() * (hit["position"] as Vector3)).y

## The triangles of one loaded tile, made when they are first needed.
func _ground_meshes(id: String) -> Array:
	var node: Node3D = _loaded.get(id)
	if node == null or not node.is_inside_tree():
		_ground.erase(id)
		return []
	var known: Dictionary = _ground.get(id, {})
	if known.get("node", 0) == node.get_instance_id():
		return known["meshes"]
	var meshes := []
	for m: MeshInstance3D in node.find_children("*", "MeshInstance3D", true, false):
		var triangles := m.mesh.generate_triangle_mesh() if m.mesh != null else null
		if triangles != null:
			meshes.append([triangles, m.global_transform.affine_inverse()])
	_ground[id] = {"node": node.get_instance_id(), "meshes": meshes}
	return meshes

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
