extends Node3D
## Places georeferenced scan models (GLB) described in tiles/models.json, and own models that wallroofer has
## georeferenced, described in tiles_wallroofer/models.json.
## Keys while running: T = toggle true / fitted placement, R = reload models.json, G = go to the next scan.

@export var focus: Node3D
@export var tiles_dir := "res://tiles/"
@export var models_dir := "res://models/"
## Folder with the output of wallroofer. Its models.json and models/ are used in addition to the ones above.
@export var wallroofer_dir := "res://tiles_wallroofer/"
@export var unload_margin := 100.0
@export var update_interval := 0.5
@export var load_radius_multiplier := 1.0
@export var cast_shadows := true
## false = fitted placement (true position + seam fit + lift + nudge from models.json), true = surveyed position only

## True while the scan's model is in the scene; the tile streamer hides its placeholders then.
func is_scan_loaded(id: String) -> bool:
	return _loaded.has(id)

@export var show_true_positions := false:
	set(value):
		show_true_positions = value
		_refresh_transforms()
## Replaces the scale stored in models.json for a model (absolute value). Key = model id from models.json.
@export var scale_overrides: Dictionary[String, float] = {}

var _wx := 0.0
var _wy := 0.0
var _crs_e := 0.0
var _crs_n := 0.0
var _z_off := 0.0
var _models := {}     # model id -> entry from models.json
var _rects := {}      # model id -> Rect2 of the footprint in Godot x/z (size zero when unknown)
var _loaded := {}     # model id -> Node3D
var _pending := {}    # model id -> resource path
var _failed := {}
var _t := 0.0
var _tp := 0

func _ready() -> void:
	var mf := FileAccess.open(tiles_dir.path_join("manifest.json"), FileAccess.READ)
	if mf == null:
		push_error("manifest.json not found in " + tiles_dir)
		set_process(false)
		return
	var man: Variant = JSON.parse_string(mf.get_as_text())
	if typeof(man) != TYPE_DICTIONARY or not (man as Dictionary).has("world_origin"):
		push_error("manifest.json has no world_origin")
		set_process(false)
		return
	_wx = float(man["world_origin"][0])
	_wy = float(man["world_origin"][1])
	if focus == null:
		push_warning("Model placer: 'Focus' is not assigned, no models will load")
	if not _load_models_json():
		set_process(false)
		return
	_t = update_interval

func _load_models_json() -> bool:
	var models := {}
	var crs := {}
	for source in [[tiles_dir, models_dir], [wallroofer_dir, wallroofer_dir.path_join("models")]]:
		var d := _read_models_json(source[0])
		if d.is_empty():
			continue
		if crs.is_empty():
			crs = d["crs"]
		elif not _same_crs(crs, d["crs"]):
			push_error("models.json in %s has another map origin than the one in %s, its models are not placed" % [source[0], tiles_dir])
			continue
		for id in d.get("models", {}):
			if models.has(id):
				push_warning("Model '%s' is in both models.json files, the one in %s is used" % [id, tiles_dir])
				continue
			models[id] = d["models"][id]
			models[id]["path"] = String(source[1]).path_join(String(models[id]["file"]))
	if crs.is_empty():
		push_warning("No models.json found, no scans will be placed")
		return false
	_crs_e = float(crs["origin_e"])
	_crs_n = float(crs["origin_n"])
	_z_off = float(crs.get("z_offset", 0.0))
	_models = models
	for id in _loaded.keys():
		if not _models.has(id):
			_loaded[id].queue_free()
			_loaded.erase(id)
	for id in _pending.keys():
		if not _models.has(id):
			_pending.erase(id)
	_rects.clear()
	for id in _models:
		_rects[id] = _footprint_rect(id)
		var pos := _placement(id).origin
		var info: Dictionary = _models[id]
		print("Scan '%s': Godot position %s, yaw %.3f deg, scale %.4f, load radius %.0f m, file %s" % [
			id, pos, float(info["true"]["yaw_deg"]), float(info["true"]["scale"]),
			float(info.get("load_radius", 300.0)), String(info["file"])])
	return true

func _read_models_json(dir: String) -> Dictionary:
	var f := FileAccess.open(dir.path_join("models.json"), FileAccess.READ) if dir != "" else null
	if f == null:
		return {}
	var data: Variant = JSON.parse_string(f.get_as_text())
	if typeof(data) != TYPE_DICTIONARY or not (data as Dictionary).has("crs"):
		push_error("models.json in %s is invalid or has no 'crs' section" % dir)
		return {}
	return data

func _same_crs(a: Dictionary, b: Dictionary) -> bool:
	return absf(float(a["origin_e"]) - float(b["origin_e"])) < 0.001 \
			and absf(float(a["origin_n"]) - float(b["origin_n"])) < 0.001 \
			and absf(float(a.get("z_offset", 0.0)) - float(b.get("z_offset", 0.0))) < 0.001

## Position and orientation of a model in Godot coordinates.
func _placement(id: String) -> Transform3D:
	var entry: Dictionary = _models[id]
	var t: Dictionary = entry["true"]
	var o: Array = t["origin"]                 # E, N (EPSG:3067) and H (N2000) of the model's origin
	var e := float(o[0])
	var n := float(o[1])
	var h := float(o[2])
	if not show_true_positions:
		var nudge: Array = entry.get("nudge", [0.0, 0.0, 0.0])
		var fit: Dictionary = entry.get("fit", {})
		e += float(nudge[0])
		n += float(nudge[1])
		h += float(nudge[2]) + float(fit.get("dh_seam", 0.0)) + float(fit.get("lift", 0.0))
	# East = Godot +x, north = Godot -z, height = Godot +y
	var pos := Vector3((e - _crs_e) - _wx, h - _z_off, -((n - _crs_n) - _wy))
	var s := float(scale_overrides.get(id, float(t.get("scale", 1.0))))
	var basis := Basis(Vector3.UP, deg_to_rad(float(t["yaw_deg"]))) * Basis.from_scale(Vector3(s, s, s))
	return Transform3D(basis, pos)

## Bounding rectangle (Godot x/z) of the scan's footprint, used for the load distance.
func _footprint_rect(id: String) -> Rect2:
	var entry: Dictionary = _models[id]
	var fp: Dictionary = entry.get("footprint", {})
	var rows: Array = fp.get("rows", [])
	if rows.is_empty():
		return Rect2()
	var cell := float(fp["cell"])
	var jmin := INF
	var jmax := -INF
	var amin := INF
	var bmax := -INF
	for row in rows:
		var j := float(row[0])
		jmin = minf(jmin, j)
		jmax = maxf(jmax, j)
		for run in row[1]:
			amin = minf(amin, float(run[0]))
			bmax = maxf(bmax, float(run[1]))
	var nudge: Array = entry.get("nudge", [0.0, 0.0, 0.0])
	var e0 := float(fp["origin_e"]) + amin * cell + float(nudge[0])
	var e1 := float(fp["origin_e"]) + bmax * cell + float(nudge[0])
	var n0 := float(fp["origin_n"]) + jmin * cell + float(nudge[1])
	var n1 := float(fp["origin_n"]) + (jmax + 1.0) * cell + float(nudge[1])
	var x0 := (e0 - _crs_e) - _wx
	var x1 := (e1 - _crs_e) - _wx
	var z0 := -((n1 - _crs_n) - _wy)
	var z1 := -((n0 - _crs_n) - _wy)
	return Rect2(Vector2(x0, z0), Vector2(x1 - x0, z1 - z0))

func _distance_to(id: String, p: Vector3) -> float:
	var r: Rect2 = _rects[id]
	if r.size == Vector2.ZERO:
		var pos := _placement(id).origin
		return Vector2(p.x - pos.x, p.z - pos.z).length()
	var cx := clampf(p.x, r.position.x, r.end.x)
	var cz := clampf(p.z, r.position.y, r.end.y)
	return Vector2(p.x - cx, p.z - cz).length()

func _process(delta: float) -> void:
	_poll_pending()
	_t += delta
	if _t >= update_interval and focus != null:
		_t = 0.0
		_update_models()

func _update_models() -> void:
	var p := focus.global_position
	for id in _models:
		var entry: Dictionary = _models[id]
		var d := _distance_to(id, p)
		var r := float(entry.get("load_radius", 300.0)) * load_radius_multiplier
		if d < r:
			if not _loaded.has(id) and not _pending.has(id) and not _failed.has(id):
				var path := String(entry["path"])
				if not ResourceLoader.exists(path):
					_failed[id] = true
					push_warning("Model file not found or not imported yet: " + path)
				elif ResourceLoader.load_threaded_request(path, "", true) == OK:
					_pending[id] = path
				else:
					_failed[id] = true
					push_warning("Cannot load " + path)
		elif d > r + unload_margin and _loaded.has(id):
			_loaded[id].queue_free()
			_loaded.erase(id)

func _poll_pending() -> void:
	for id in _pending.keys():
		var path: String = _pending[id]
		var st := ResourceLoader.load_threaded_get_status(path)
		if st == ResourceLoader.THREAD_LOAD_LOADED:
			_pending.erase(id)
			var scene := ResourceLoader.load_threaded_get(path) as PackedScene
			if scene == null:
				_failed[id] = true
				push_warning("Not a scene: " + path)
				continue
			var node := Node3D.new()
			node.name = "model_" + String(id).validate_node_name()
			node.transform = _placement(id)
			var inst := scene.instantiate()
			node.add_child(inst)
			if not cast_shadows:
				for m in inst.find_children("*", "MeshInstance3D", true, false):
					(m as GeometryInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(node)
			_loaded[id] = node
			return   # one model per frame, to limit hitches
		elif st == ResourceLoader.THREAD_LOAD_FAILED or st == ResourceLoader.THREAD_LOAD_INVALID_RESOURCE:
			_pending.erase(id)
			_failed[id] = true
			push_warning("Failed to load " + path)

func _refresh_transforms() -> void:
	for id in _loaded:
		(_loaded[id] as Node3D).transform = _placement(id)

func _unhandled_input(event: InputEvent) -> void:
	if not (event is InputEventKey) or not event.pressed or event.echo:
		return
	match (event as InputEventKey).keycode:
		KEY_T:
			show_true_positions = not show_true_positions
			print("Scans: showing the %s placement" % ("TRUE" if show_true_positions else "FITTED"))
		KEY_R:
			if _load_models_json():
				_refresh_transforms()
				print("models.json reloaded")
		KEY_G:
			_teleport_next()

func _teleport_next() -> void:
	if focus == null or _models.is_empty():
		return
	var ids := _models.keys()
	var id: String = ids[_tp % ids.size()]
	_tp += 1
	var pos := _placement(id).origin
	var r: Rect2 = _rects[id]
	var c := r.get_center() if r.size != Vector2.ZERO else Vector2(pos.x, pos.z)
	focus.global_position = Vector3(c.x, pos.y + 60.0, c.y + 60.0)
	print("Moved to scan '%s'" % id)
