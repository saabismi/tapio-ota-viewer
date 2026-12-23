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

func _get_camera() -> Camera3D:
	var c := focus as Camera3D
	if c != null:
		return c
	return get_viewport().get_camera_3d()

## Is a sphere (world space) at least partly inside the view? Works in camera space, camera looks along -z.
func _in_view(inv: Transform3D, center: Vector3, r: float, tan_h: float, tan_v: float) -> bool:
	var c := inv * center
	var d := -c.z
	var nh := sqrt(1.0 + tan_h * tan_h)
	var nv := sqrt(1.0 + tan_v * tan_v)
	if (c.x - tan_h * d) / nh > r:
		return false
	if (-c.x - tan_h * d) / nh > r:
		return false
	if (c.y - tan_v * d) / nv > r:
		return false
	if (-c.y - tan_v * d) / nv > r:
		return false
	return d + r > 0.0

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
	var cam := _get_camera()
	var persp := cam != null and cam.projection == Camera3D.PROJECTION_PERSPECTIVE
	_zoom_scale = 1.0
	if persp and fov_adapts_radius:
		_zoom_scale = clampf(tan(deg_to_rad(reference_fov) * 0.5) / tan(deg_to_rad(cam.fov) * 0.5),
				min_radius_scale, max_radius_scale)
	var cull := use_frustum_culling and persp
	var inv := Transform3D.IDENTITY
	var tan_h := 0.0
	var tan_v := 0.0
	if cull:
		inv = cam.global_transform.affine_inverse()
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
		tan_h = tan(minf(half_h + margin, 1.5))
		tan_v = tan(minf(half_v + margin, 1.5))

	var now := Time.get_ticks_msec()
	var wanted := []
	var tiles: Dictionary = _manifest["tiles"]
	var tile_r := sqrt(pow(_tile_size * 0.7071, 2.0) + tile_height_half * tile_height_half)
	_stat_total = tiles.size()
	_stat_in_view = 0
	for key in tiles:
		var tile: Dictionary = tiles[key]
		var pos: Array = tile["pos"]
		var d := Vector2(p.x - pos[0], p.z - pos[2]).length() - _tile_size * 0.7071
		var vis := true
		if cull:
			vis = d < safety_radius or _in_view(inv, Vector3(pos[0], tile_height_center, pos[2]), tile_r, tan_h, tan_v)
		if vis:
			_stat_in_view += 1
		for cls in tile["files"]:
			var r: float = float(radius.get(cls, 1000.0)) * _zoom_scale
			_consider(key + "|" + cls, d, r, vis, tiles_dir + String(tile["files"][cls]), pos, wanted, now)

	# swap groups: the placeholders that a georeferenced scan replaces
	var swaps: Dictionary = _manifest.get("swaps", {})
	for scan in swaps:
		var groups: Dictionary = swaps[scan]
		for cls in groups:
			var g: Dictionary = groups[cls]
			var gpos: Array = g["pos"]
			var grad := float(g.get("radius", 0.0))
			var gid := "swap_" + String(scan) + "|" + String(cls)
			_swap_scan[gid] = String(scan)
			var gd := Vector2(p.x - gpos[0], p.z - gpos[2]).length() - grad
			var gvis := true
			if cull:
				var sr := sqrt(grad * grad + tile_height_half * tile_height_half)
				gvis = gd < safety_radius or _in_view(inv, Vector3(gpos[0], tile_height_center, gpos[2]), sr, tan_h, tan_v)
			var gr: float = float(radius.get(cls, 1000.0)) * _zoom_scale
			_consider(gid, gd, gr, gvis, tiles_dir + String(g["file"]), gpos, wanted, now)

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
