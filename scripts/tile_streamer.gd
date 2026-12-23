extends Node3D

@export var tiles_dir := "res://tiles/"
@export var focus: Node3D
@export var radius := {
	"terrain": 2000.0, "water": 2000.0, "paved": 1500.0, "unpaved": 1500.0,
	"buildings": 1000.0, "furniture": 800.0, "trees": 1000.0, "forest": 1000.0,
}
@export var unload_margin := 150.0
@export var update_interval := 0.25
@export var max_pending := 8
@export var max_instances_per_frame := 2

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
var _loaded := {}      # "key|class" -> Node3D
var _pending := {}     # "key|class" -> {"path", "pos", "json"}
var _failed := {}      # "key|class" -> true, never retried until the game restarts
var _swap_scan := {}   # swap group id -> scan id
var _overrides := {}
var _species_meshes := {}   # species name -> Mesh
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
	_t = update_interval   # run the first update immediately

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

func _update_tiles() -> void:
	var p := focus.global_position
	var wanted := []
	for key in _manifest["tiles"]:
		var tile: Dictionary = _manifest["tiles"][key]
		var pos: Array = tile["pos"]
		var d := Vector2(p.x - pos[0], p.z - pos[2]).length() - _tile_size * 0.7071
		for cls in tile["files"]:
			var id: String = key + "|" + cls
			var r: float = radius.get(cls, 1000.0)
			if d < r:
				if not _loaded.has(id) and not _pending.has(id) and not _failed.has(id):
					wanted.append([d, id, tiles_dir + tile["files"][cls], pos])
			elif d > r + unload_margin and _loaded.has(id):
				_loaded[id].queue_free()
				_loaded.erase(id)
	# swap groups: the placeholders that a georeferenced scan replaces
	var swaps: Dictionary = _manifest.get("swaps", {})
	for scan in swaps:
		var groups: Dictionary = swaps[scan]
		for cls in groups:
			var g: Dictionary = groups[cls]
			var gpos: Array = g["pos"]
			var gid := "swap_" + String(scan) + "|" + String(cls)
			_swap_scan[gid] = String(scan)
			var gd := Vector2(p.x - gpos[0], p.z - gpos[2]).length() - float(g.get("radius", 0.0))
			var gr: float = radius.get(cls, 1000.0)
			if gd < gr:
				if not _loaded.has(gid) and not _pending.has(gid) and not _failed.has(gid):
					wanted.append([gd, gid, tiles_dir + String(g["file"]), gpos])
			elif gd > gr + unload_margin and _loaded.has(gid):
				_loaded[gid].queue_free()
				_loaded.erase(gid)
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
