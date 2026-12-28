extends CanvasLayer
## Debug overlay. F3 shows / hides it.

@export var camera: Node3D
@export var tile_streamer: Node
@export var model_placer: Node
@export var car: Node
@export var tiles_dir := "res://tiles/"
@export var update_interval := 0.1
@export var visible_at_start := true
## Font size in pixels (Godot uses pixels, not points; 14 px is a little smaller than 14 pt on a 96 dpi screen).
@export var font_size := 14
## Keep the HUD the same size in pixels whatever the window size.
@export var constant_ui_size := true

var _label: Label
var _t := 0.0
var _wx := 0.0
var _wy := 0.0
var _has_origin := false
var _has_crs := false
var _crs_e := 0.0
var _crs_n := 0.0
var _z_off := 0.0

func _ready() -> void:
	layer = 100
	if constant_ui_size:
		var win := get_window()
		if win != null:
			win.content_scale_mode = Window.CONTENT_SCALE_MODE_DISABLED
			win.content_scale_factor = 1.0
	_label = Label.new()
	_label.position = Vector2(10.0, 10.0)
	_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_label.add_theme_font_size_override("font_size", font_size)
	_label.add_theme_color_override("font_color", Color.WHITE)
	_label.add_theme_color_override("font_outline_color", Color.BLACK)
	_label.add_theme_constant_override("outline_size", 6)
	add_child(_label)
	visible = visible_at_start
	_load_origin()

func _load_origin() -> void:
	var mf := FileAccess.open(tiles_dir.path_join("manifest.json"), FileAccess.READ)
	if mf != null:
		var man: Variant = JSON.parse_string(mf.get_as_text())
		if typeof(man) == TYPE_DICTIONARY and (man as Dictionary).has("world_origin"):
			_wx = float(man["world_origin"][0])
			_wy = float(man["world_origin"][1])
			_has_origin = true
	var f := FileAccess.open(tiles_dir.path_join("models.json"), FileAccess.READ)
	if f != null:
		var data: Variant = JSON.parse_string(f.get_as_text())
		if typeof(data) == TYPE_DICTIONARY and (data as Dictionary).has("crs"):
			var crs: Dictionary = data["crs"]
			_crs_e = float(crs["origin_e"])
			_crs_n = float(crs["origin_n"])
			_z_off = float(crs.get("z_offset", 0.0))
			_has_crs = true

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and (event as InputEventKey).keycode == KEY_F3:
		visible = not visible

func _process(delta: float) -> void:
	_t += delta
	if _t < update_interval or not visible:
		return
	_t = 0.0
	_label.text = _build_text()

func _build_text() -> String:
	var lines := PackedStringArray()
	var fps := Engine.get_frames_per_second()
	lines.append("FPS %d   frame %.1f ms" % [fps, 1000.0 / maxf(float(fps), 1.0)])
	if camera == null:
		lines.append("Camera: NOT assigned in the HUD node")
	else:
		var p := camera.global_position
		lines.append("Godot  x %.1f   y %.1f   z %.1f" % [p.x, p.y, p.z])
		if _has_origin and _has_crs:
			lines.append("EPSG:3067  E %.1f   N %.1f   N2000 H %.1f" % [
				p.x + _wx + _crs_e, -p.z + _wy + _crs_n, p.y + _z_off])
		elif _has_origin:
			lines.append("EPSG:3067: unknown (models.json has no 'crs' section)")
		var f := -camera.global_transform.basis.z
		lines.append("heading %.0f deg (0 = north, 90 = east)" % fposmod(rad_to_deg(atan2(f.x, -f.z)), 360.0))
		var cam := camera as Camera3D
		if cam != null:
			var fov_line := "FOV %.0f deg   (PageUp wider, PageDown narrower)" % cam.fov
			if tile_streamer != null:
				var zs: Variant = tile_streamer.get("_zoom_scale")
				if zs != null:
					fov_line += "   load distance x%.2f" % float(zs)
			lines.append(fov_line)
		if model_placer != null and model_placer.has_method("status_lines"):
			for l in model_placer.call("status_lines", p):
				lines.append(l)
	if tile_streamer != null:
		if tile_streamer.has_method("layer_lines"):
			lines.append_array(tile_streamer.call("layer_lines"))
		var tl: Variant = tile_streamer.get("_loaded")
		var tp: Variant = tile_streamer.get("_pending")
		var tf: Variant = tile_streamer.get("_failed")
		var iv: Variant = tile_streamer.get("_stat_in_view")
		var tt: Variant = tile_streamer.get("_stat_total")
		if tl != null and tp != null and tf != null:
			var s := "tiles loaded %d   pending %d   failed %d" % [(tl as Dictionary).size(), (tp as Dictionary).size(), (tf as Dictionary).size()]
			if iv != null and tt != null:
				s += "   in view %d / %d" % [int(iv), int(tt)]
			lines.append(s)
	var draws := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
	var prims := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	var vram := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)
	lines.append("draw calls %d   triangles %.2f M   video memory %.0f MB" % [draws, float(prims) / 1.0e6, float(vram) / 1048576.0])
	if car != null and car.has_method("status_line"):
		lines.append(car.call("status_line"))
	lines.append("WASD move   E up   Q down   Shift faster   mouse wheel speed")
	lines.append("F3 hud   PgUp/PgDn FOV   G next scan   T true/fitted   M markers   R reload models.json")
	return "\n".join(lines)
