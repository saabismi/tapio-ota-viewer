extends Camera3D

@export var speed := 40.0
@export var fast_multiplier := 5.0
@export var mouse_sensitivity := 0.002
@export var fov_min := 10.0
@export var fov_max := 120.0
@export var fov_step := 2.0

func _ready() -> void:
	near = 0.3
	far = 6000.0
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		rotation.y -= event.relative.x * mouse_sensitivity
		rotation.x = clamp(rotation.x - event.relative.y * mouse_sensitivity, -1.5, 1.5)
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			speed *= 1.2
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			speed /= 1.2
		elif Input.mouse_mode != Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	elif event is InputEventKey and event.pressed:
		match (event as InputEventKey).keycode:
			KEY_ESCAPE:
				Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
			KEY_PAGEUP:
				fov = minf(fov + fov_step, fov_max)
			KEY_PAGEDOWN:
				fov = maxf(fov - fov_step, fov_min)

func _process(delta: float) -> void:
	var dir := Vector3.ZERO
	# W and S move level whichever way the camera looks up or down; only E and Q change the height
	var forward := Vector3.UP.cross(transform.basis.x)
	if Input.is_key_pressed(KEY_W): dir += forward
	if Input.is_key_pressed(KEY_S): dir -= forward
	if Input.is_key_pressed(KEY_A): dir -= transform.basis.x
	if Input.is_key_pressed(KEY_D): dir += transform.basis.x
	if Input.is_key_pressed(KEY_E): dir.y += 1.0
	if Input.is_key_pressed(KEY_Q): dir.y -= 1.0
	if dir != Vector3.ZERO:
		var s := speed * (fast_multiplier if Input.is_key_pressed(KEY_SHIFT) else 1.0)
		global_position += dir.normalized() * s * delta
