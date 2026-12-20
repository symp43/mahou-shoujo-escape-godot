extends "res://pixel_top/stage.gd"

const Actor := preload("res://player/player.gd")
const Patrol := preload("res://factory/patrol.gd")
const PatrolPaths := preload("res://factory/patrol_paths.gd")
const AccessDoor := preload("res://factory/access_door.gd")

const CAPTURE_RANGE := 34.0
const THREAT_RANGE := 190.0
const FLEE_DISTANCE := 150.0
const REPATH_SECONDS := 0.55

var _guard: Patrol
var _escape_grid
var _escape_grid_ready := false
var _escape_paths := PatrolPaths.new()
var _escape_goal := Vector2.ZERO
var _escape_target := Vector2.ZERO
var _exit_outward := Vector2.RIGHT
var _exit_door: AccessDoor
var _repath_left := 0.0
var _finished := false
var _status: Label
var _hint: Label

func _enter_tree() -> void:
	capture_mode = true
	super()

func _ready() -> void:
	super()
	_start_capture_mode()

func _start_capture_mode() -> void:
	# This mode has its own compact HUD. Stop the original survivor UI and
	# perception scans as well as hiding them; hiding alone does not stop _process().
	for path in ["Overlay/Location", "Overlay/FallHUD", "Perception"]:
		var inactive := get_node_or_null(path)
		if inactive:
			inactive.hide()
			inactive.process_mode = Node.PROCESS_MODE_DISABLED

	# Ground pickups and the normal encounter manager are not used in this mode.
	# They otherwise keep running normal-game callbacks behind the capture scene.
	for pickup in $GroundItems.get_children():
		pickup.set_process(false)
		pickup.set_physics_process(false)

	player.ai_controlled = true
	player.set_process_input(false)
	player.pointer_steering = false
	player.jump_preparation = false
	player._prefer_hop = false
	player.set_touch_axis(Vector2.ZERO, false)

	_guard = get_node_or_null("Patrols/HallDrone") as Patrol
	if not is_instance_valid(_guard):
		for candidate in $Patrols.get_children():
			if candidate is Patrol:
				_guard = candidate
				break
	if not is_instance_valid(_guard):
		push_error("Capture mode could not find a patrol unit.")
		return

	for unit in $Patrols.get_children():
		if unit is Patrol and unit != _guard:
			unit.set_physics_process(false)
			unit.set_process(false)
			unit.collision_layer = 0
			unit.collision_mask = 0
			unit.visible = false
	_guard.manual_control = true
	_guard.manual_axis = Vector2.ZERO
	_guard.speed = 78.0
	_guard.mode = Patrol.Mode.PATROL
	_guard.flight_height = Actor.Item.Height.MEDIUM
	_guard.set_physics_process(true)
	_guard.set_process(true)

	# Stop the encounter manager from dispatching patrols or closing doors behind the target.
	$PatrolEncounter.set_process(false)
	$PatrolEncounter.set_physics_process(false)

	# The normal mode deploys automated turrets; disable them for a fair player-vs-AI round.
	for turret in $PatrolEncounter.turrets:
		turret.set_physics_process(false)
		turret.set_process(false)
		if turret is CollisionObject2D:
			turret.collision_layer = 0
			turret.collision_mask = 0
		turret.visible = false

	# Use a dedicated camera so the original player's camera hierarchy remains intact.
	var camera := Camera2D.new()
	camera.name = "CaptureCamera"
	camera.zoom = Vector2.ONE * 4.0
	camera.position_smoothing_enabled = true
	camera.position_smoothing_speed = 18.0
	_guard.add_child(camera)
	camera.make_current()

	_exit_door = $Doors/Exit
	_exit_outward = Vector2.UP.rotated(_exit_door.global_rotation)
	# In capture mode the target must cross the doorway, not merely reach its inner side.
	_escape_goal = _exit_door.global_position + _exit_outward * 72.0
	_exit_door.free_passage = true
	_exit_door.open_for_enemy(player)

	# The target is autonomous, so open traversable doors up front instead of requiring manual clicks.
	for door in openables:
		if door is AccessDoor:
			door.free_passage = true
		if door.has_method("open_for_enemy"):
			door.open_for_enemy(player)
	_escape_target = _escape_goal

	_escape_grid = PatrolPaths.Grid.new(
		get_world_2d(),
		$Floor.view_bounds(),
		Actor.RIM_RADIUS,
		player.collision_mask
	)
	_escape_grid.query.exclude = $PatrolEncounter._path_exclusions.duplicate()
	for door in openables:
		if door.has_signal("panel_moved"):
			door.panel_moved.connect(_escape_panel_moved.bind(door.map_pointer_bounds(), door.collision_layer))

	_make_capture_hud()

func _escape_panel_moved(sweep: Rect2, layers: int) -> void:
	if _escape_grid:
		_escape_grid.door_moved(sweep, layers)

func _physics_process(delta: float) -> void:
	if not is_instance_valid(_guard):
		return
	if Input.is_action_just_pressed("ui_cancel"):
		get_tree().change_scene_to_file("res://factory/title_screen.tscn")
		return
	if _finished:
		return

	var axis := Input.get_vector("move_west", "move_east", "move_north", "move_south")
	_guard.speed = 110.0 if Input.is_action_pressed("sprint") else 78.0
	_guard.set_manual_axis(axis)

	if Input.is_action_just_pressed("interact"):
		_try_capture()
	if not _escape_grid_ready:
		# A 48-row batch covered ~20,000 cells in one physics tick and could
		# make the window appear frozen. Build only two rows per tick instead.
		_escape_grid_ready = _escape_grid.build_rows(2)
		player.set_touch_axis(Vector2.ZERO, false)
		_hint.text = "正在扫描工厂通道……"
	else:
		_update_escape_ai(delta)
	var distance := _guard.global_position.distance_to(player.global_position)
	var exit_offset: Vector2 = player.global_position - _exit_door.global_position
	if exit_offset.dot(_exit_outward) >= 30.0:
		_finish_round(false)
	elif distance <= CAPTURE_RANGE and _guard.has_line_to(player.global_position):
		_hint.text = "目标就在附近：按 E 抓捕"
	else:
		_hint.text = "WASD 移动　Shift 加速　E 抓捕　Esc 返回"

	_status.text = "目标距离  %.1f m     出口距离  %.1f m" % [
		distance / Patrol.UNITS_PER_METRE,
		player.global_position.distance_to($Doors/Exit.global_position) / Patrol.UNITS_PER_METRE
	]

func _update_escape_ai(delta: float) -> void:
	_repath_left = maxf(0.0, _repath_left - delta)
	if _repath_left <= 0.0:
		var from_guard := player.global_position - _guard.global_position
		var threatened := from_guard.length() <= THREAT_RANGE and _guard.has_line_to(player.global_position)
		if threatened:
			var flee := from_guard.normalized()
			var toward_exit := player.global_position.direction_to(_escape_goal)
			_escape_target = player.global_position + flee * FLEE_DISTANCE + toward_exit * 55.0
		else:
			_escape_target = _escape_goal
		_repath_left = REPATH_SECONDS

	var waypoint: Vector2 = _escape_paths.waypoint(
		player.global_position,
		_escape_target,
		_escape_grid,
		delta
	)
	var direction := player.global_position.direction_to(waypoint)
	var sprinting := _guard.global_position.distance_to(player.global_position) < THREAT_RANGE
	player.set_touch_axis(direction, sprinting)

func _try_capture() -> void:
	var distance := _guard.global_position.distance_to(player.global_position)
	if distance > CAPTURE_RANGE:
		_hint.text = "距离太远，靠近目标后再抓捕"
		return
	if not _guard.has_line_to(player.global_position):
		_hint.text = "视线被障碍物挡住，先绕过去"
		return
	_finish_round(true)

func _finish_round(captured: bool) -> void:
	_finished = true
	_guard.set_manual_axis(Vector2.ZERO)
	player.set_touch_axis(Vector2.ZERO, false)
	var result_text := "抓捕成功" if captured else "目标逃脱"
	_hint.text = result_text + "　·　按 Esc 返回标题"
	_status.text = "本次行动结束"

func _make_capture_hud() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 20
	add_child(layer)

	var panel := PanelContainer.new()
	panel.position = Vector2(20, 18)
	panel.custom_minimum_size = Vector2(440, 112)
	var skin := StyleBoxFlat.new()
	skin.bg_color = Color("#151d2bea")
	skin.border_color = Color("#8195b8")
	skin.set_border_width_all(1)
	skin.set_corner_radius_all(8)
	skin.content_margin_left = 14
	skin.content_margin_right = 14
	skin.content_margin_top = 10
	skin.content_margin_bottom = 10
	panel.add_theme_stylebox_override("panel", skin)
	layer.add_child(panel)

	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 6)
	panel.add_child(column)

	var heading := Label.new()
	heading.text = "安保行动 · 地下工厂"
	heading.add_theme_font_size_override("font_size", 22)
	heading.add_theme_color_override("font_color", Color("#f0d7a4"))
	column.add_child(heading)

	_status = Label.new()
	_status.add_theme_font_size_override("font_size", 16)
	_status.add_theme_color_override("font_color", Color("#e5eaf4"))
	column.add_child(_status)

	_hint = Label.new()
	_hint.add_theme_font_size_override("font_size", 15)
	_hint.add_theme_color_override("font_color", Color("#a9c9e5"))
	column.add_child(_hint)

	_hint.text = "WASD 移动　Shift 加速　E 抓捕　Esc 返回"
	_status.text = "目标正在尝试逃离工厂"
