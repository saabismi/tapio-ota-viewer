extends Node3D

@export var tiles_dir := "res://tiles/"
@export var focus: Node3D
@export var radius := {
	"terrain": 2000.0, "water": 2000.0, "paved": 1500.0, "unpaved": 1500.0,
	"buildings": 1000.0, "furniture": 600.0, "trees": 500.0,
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

var _manifest := {}
var _tile_size := 500.0
var _loaded := {}     # "key|class" -> Node3D
var _pending := {}    # "key|class" -> [path, pos]
var _failed := {}     # "key|class" -> true, never retried until the game restarts
var _overrides := {}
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
	_t = update_interval   # run the first update immediately

func _process(delta: float) -> void:
	_poll_pending()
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
	wanted.sort_custom(func(a, b): return a[0] < b[0])
	for w in wanted:
		if _pending.size() >= max_pending:
			break
		var err := ResourceLoader.load_threaded_request(w[2])
		if err == OK:
			_pending[w[1]] = [w[2], w[3]]
		else:
			_failed[w[1]] = true
			push_warning("Cannot load %s (not imported yet?)" % w[2])

func _poll_pending() -> void:
	var instanced := 0
	for id in _pending.keys():
		if instanced >= max_instances_per_frame:
			break
		var path: String = _pending[id][0]
		var pos: Array = _pending[id][1]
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
