extends Node3D
## A car to drive around in. The hotkey puts it on the ground where the camera is and gets you in; the same key
## gets you out and removes the car. W / S accelerate and brake (S also reverses), A / D steer, the mouse turns the
## camera around the car and the wheel zooms.
## This node is the middle of the rear axle on the ground; the car faces -Z. There is no suspension and there are no
## collisions: the four wheels just follow the ground.

@export var toggle_key := KEY_C
@export_file("*.glb", "*.gltf") var model_path := "res://models/VasaPB3_SF.glb"
## Size of the model's units in metres. 0.54 makes the Vasa 4.56 m long with 0.62 m wheels.
@export var model_scale := 0.54
## Wheels are the meshes with this text in their name.
@export var wheel_name := "Stål"
@export var camera: Camera3D
## The node with tile_streamer.gd, asked for the height of the ground.
@export var tile_streamer: Node

@export_group("Driving")
@export var max_speed_kmh := 120.0
@export var max_reverse_kmh := 20.0
## Acceleration from standstill (m/s²). It fades towards the top speed: 3.0 gives 0-100 km/h in about 13 s.
@export var acceleration := 3.0
@export var braking := 8.0
## Slowing down when no key is pressed (m/s²).
@export var coasting := 0.8
@export var max_steer_degrees := 35.0
## Steering gets smaller with speed so that the sideways acceleration stays below this (m/s²).
@export var max_cornering := 6.0
## How fast the front wheels turn (degrees per second).
@export var steer_rate := 90.0

@export_group("Camera")
@export var mouse_sensitivity := 0.003
@export var camera_distance := 7.0
@export var min_distance := 3.0
@export var max_distance := 60.0

var _model: Node3D
var _wheels := []           # {"steer": Node3D, "spin": Node3D, "radius": float, "at": Vector3}
var _wheelbase := 2.4
var _track := 1.4
var _driving := false
var _grounded := false      # false until the tile under the car has loaded
var _speed := 0.0           # m/s, negative = reversing
var _steer := 0.0           # radians, positive = left
var _heading := 0.0
var _heights: Array[float] = [0.0, 0.0, 0.0, 0.0]   # ground under front left, front right, rear left, rear right
var _orbit_yaw := 0.0
var _orbit_pitch := 0.0

func _ready() -> void:
	set_process(false)

func is_driving() -> bool:
	return _driving

## Text for the HUD.
func status_line() -> String:
	var key := OS.get_keycode_string(toggle_key)
	if not _driving:
		return "%s  drive a car from here" % key
	return "%s  leave the car   WASD drive, mouse and wheel move the camera   %d km/h" % [key, roundi(absf(_speed) * 3.6)]

func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		if event.pressed and not event.echo and (event as InputEventKey).keycode == toggle_key:
			if _driving:
				_leave()
			else:
				_enter()
			get_viewport().set_input_as_handled()
		return
	if not _driving:
		return
	# taken here, before the fly camera sees them
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		_orbit_yaw = wrapf(_orbit_yaw - event.relative.x * mouse_sensitivity, -PI, PI)
		_orbit_pitch = clampf(_orbit_pitch - event.relative.y * mouse_sensitivity, -1.4, 0.3)
		get_viewport().set_input_as_handled()
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			camera_distance = maxf(camera_distance / 1.12, min_distance)
			get_viewport().set_input_as_handled()
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			camera_distance = minf(camera_distance * 1.12, max_distance)
			get_viewport().set_input_as_handled()

func _enter() -> void:
	if camera == null or tile_streamer == null:
		push_warning("Car: 'Camera' or 'Tile Streamer' is not assigned")
		return
	if not _load_model():
		return
	_heading = camera.global_rotation.y
	_speed = 0.0
	_steer = 0.0
	_orbit_yaw = 0.0
	_orbit_pitch = -0.25
	# the middle of the car goes to the camera's place
	var back := Vector3(0.0, 0.0, _wheelbase * 0.5).rotated(Vector3.UP, _heading)
	global_position = camera.global_position + back
	_driving = true
	camera.set_process(false)   # the fly camera's WASD
	_grounded = _follow_ground(0.0)
	if not _grounded:
		# high up, the tile below may not be loaded; it loads when the camera is there
		global_position.y = float(tile_streamer.get("ground_level"))
	_place(0.0)
	set_process(true)

func _leave() -> void:
	_driving = false
	set_process(false)
	if _model != null:
		_model.queue_free()
		_model = null
	_wheels.clear()
	camera.set_process(true)

func _process(delta: float) -> void:
	if not _grounded:
		_grounded = _follow_ground(0.0)
	else:
		_drive(delta)
		_follow_ground(delta)
	_place(delta)

func _drive(delta: float) -> void:
	var gas := Input.is_key_pressed(KEY_W)
	var brake := Input.is_key_pressed(KEY_S)
	var top := max_speed_kmh / 3.6
	var top_back := max_reverse_kmh / 3.6
	if gas and not brake:
		if _speed < 0.0:
			_speed = minf(_speed + braking * delta, 0.0)
		else:
			_speed = minf(_speed + acceleration * (1.0 - pow(_speed / top, 2.0)) * delta, top)
	elif brake and not gas:
		if _speed > 0.0:
			_speed = maxf(_speed - braking * delta, 0.0)
		else:
			_speed = maxf(_speed - acceleration * 0.7 * delta, -top_back)
	else:
		_speed = move_toward(_speed, 0.0, (braking if gas else coasting) * delta)

	var want := 0.0
	if Input.is_key_pressed(KEY_A): want += 1.0
	if Input.is_key_pressed(KEY_D): want -= 1.0
	var limit := deg_to_rad(max_steer_degrees)
	if absf(_speed) > 0.1:
		limit = minf(limit, atan(_wheelbase * max_cornering / (_speed * _speed)))
	_steer = move_toward(_steer, want * limit, deg_to_rad(steer_rate) * delta)

	# the rear axle goes where the car points, the front wheels turn the car around it
	_heading = wrapf(_heading + _speed * tan(_steer) / _wheelbase * delta, -PI, PI)
	global_position += Vector3.FORWARD.rotated(Vector3.UP, _heading) * _speed * delta
	for w in _wheels:
		var spin: Node3D = w["spin"]
		spin.rotation.x = wrapf(spin.rotation.x - _speed * delta / float(w["radius"]), -PI, PI)
		if float(w["at"].z) < -_wheelbase * 0.5:
			(w["steer"] as Node3D).rotation.y = _steer

## Reads the ground under the four wheels. False if no ground was found under any of them.
func _follow_ground(delta: float) -> bool:
	var found := false
	# kerbs become short ramps; faster at speed, so that the car doesn't sink into slopes
	var ease_in := 1.0 if not _grounded else 1.0 - exp(-(15.0 + 3.0 * absf(_speed)) * delta)
	var flat := Basis(Vector3.UP, _heading)
	for i in 4:
		var at := Vector3(-_track * 0.5 if i % 2 == 0 else _track * 0.5, 0.0, -_wheelbase if i < 2 else 0.0)
		var h: float = tile_streamer.call("ground_height", global_position + flat * at)
		if not is_nan(h):
			_heights[i] = lerpf(_heights[i], h, ease_in)
			found = true
		elif not _grounded:
			return false
	return found

## Puts the car on the ground heights and the camera behind it.
func _place(delta: float) -> void:
	var at := Vector3(global_position.x, 0.0, global_position.z)
	var ahead := Vector3.FORWARD.rotated(Vector3.UP, _heading)
	if _grounded:
		var front := (_heights[0] + _heights[1]) * 0.5
		var rear := (_heights[2] + _heights[3]) * 0.5
		var tilt := (_heights[1] + _heights[3] - _heights[0] - _heights[2]) * 0.5
		var back := (Vector3(0.0, rear - front, 0.0) - ahead * _wheelbase).normalized()
		var right := ahead.cross(Vector3.UP) * _track + Vector3(0.0, tilt, 0.0)
		var up := back.cross(right).normalized()
		global_transform = Transform3D(Basis(up.cross(back), up, back), at + Vector3(0.0, rear, 0.0))
	else:
		global_transform = Transform3D(Basis(Vector3.UP, _heading), at + Vector3(0.0, global_position.y, 0.0))

	var target := global_position + ahead * _wheelbase * 0.5 + Vector3(0.0, 1.1, 0.0)
	var view := Basis.from_euler(Vector3(_orbit_pitch, _heading + _orbit_yaw, 0.0))
	var eye := target + view.z * camera_distance
	var ground: float = tile_streamer.call("ground_height", eye)
	if _grounded and not is_nan(ground):
		eye.y = maxf(eye.y, ground + 0.5)
	camera.look_at_from_position(eye, target)

## Loads the model and hangs each wheel on a node that steers and a node that spins.
func _load_model() -> bool:
	var scene := (load(model_path) if ResourceLoader.exists(model_path) else null) as PackedScene
	if scene == null:
		push_warning("Car: the model %s is missing or not imported yet" % model_path)
		return false
	_model = Node3D.new()
	add_child(_model)
	var body := scene.instantiate() as Node3D
	_model.add_child(body)
	body.transform = Transform3D(Basis(Vector3.UP, PI).scaled(Vector3.ONE * model_scale), Vector3.ZERO)

	var to_car := global_transform.affine_inverse()
	for m: MeshInstance3D in body.find_children("*", "MeshInstance3D", true, false):
		if not String(m.name).contains(wheel_name):
			continue
		var box := to_car * m.global_transform * m.get_aabb()
		_wheels.append({"mesh": m, "at": box.get_center(), "radius": box.size.y * 0.5})
	if _wheels.size() != 4:
		push_warning("Car: found %d wheels in %s, expected 4" % [_wheels.size(), model_path])
		_model.queue_free()
		_model = null
		_wheels.clear()
		return false

	var front := INF
	var rear := -INF
	var left := INF
	var right := -INF
	var bottom := INF
	for w in _wheels:
		front = minf(front, w["at"].z)
		rear = maxf(rear, w["at"].z)
		left = minf(left, w["at"].x)
		right = maxf(right, w["at"].x)
		bottom = minf(bottom, w["at"].y - w["radius"])
	_wheelbase = rear - front
	_track = right - left
	# the origin goes to the ground in the middle of the rear axle
	var shift := Vector3((left + right) * -0.5, -bottom, -rear)
	body.position += shift
	for w in _wheels:
		w["at"] += shift
		var steer := Node3D.new()
		var spin := Node3D.new()
		_model.add_child(steer)
		steer.position = w["at"]
		steer.add_child(spin)
		(w["mesh"] as Node3D).reparent(spin)
		w["steer"] = steer
		w["spin"] = spin
	return true
