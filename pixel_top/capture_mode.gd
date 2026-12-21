extends "res://pixel_top/stage.gd"

const PatrolPaths := preload("res://factory/patrol_paths.gd")

const CAPTURE_RANGE := 34.0
const THREAT_RANGE := 190.0
const FLEE_DISTANCE := 150.0
const REPATH_SECONDS := 0.55

@export_range(0, 10, 1) var default_escape_magic_points := 5

var _controls := preload("res://pixel_top/capture_control_manager.gd").new()
var _capture_camera: Camera2D
var _guard: Patrol
var _escape_grid
var _door_mask_left := 0.0
var _escape_grid_ready := false
var _escape_paths := preload("res://pixel_top/escape_navigation.gd").new()
var _gameplay := preload("res://pixel_top/escape_gameplay.gd").new()
var _restraint_ai := preload("res://pixel_top/escape_restraints.gd").new()
var _escape_goal := Vector2.ZERO
var _escape_target := Vector2.ZERO
var _exit_outward := Vector2.RIGHT
var _exit_door: AccessDoor
var _repath_left := 0.0
var _ability_retry := 0.0
const EscapeTalents := preload("res://player/talent_build.gd")
var _finished := false
var _crossing_exit := false
var _fleeing := false
var _status: Label
var _hint: Label
var _unit_list: VBoxContainer
var _list_panel: PanelContainer
var _list_signature := ""
var _list_refresh := 0.0
var _action_notice := ""
var _action_notice_left := 0.0

func _enter_tree() -> void:
	capture_mode = true
	# Player initializes its magic capacity and regeneration from the build
	# when it enters the tree. Give an unconfigured AI a capture-mode default.
	var actor = get_node_or_null("Player")
	if actor and actor.build.points.z == 0:
		var points: Vector3i = actor.build.points
		points.z = default_escape_magic_points
		actor.build.points = points
	super()

func _ready() -> void:
	super()
	_start_capture_mode()

func _start_capture_mode() -> void:
	player.ai_controlled = true
	player.set_process_input(false)
	player.pointer_steering = false
	player.jump_preparation = false
	player._prefer_hop = false
	player.set_touch_axis(Vector2.ZERO, false)

	_controls.setup($Patrols, $PatrolEncounter)
	_controls.next_unit()
	_guard = _controls.current
	$RoomSight.view_observer = _guard

	# Use a dedicated camera so the original player's camera hierarchy remains intact.
	_capture_camera = Camera2D.new()
	_capture_camera.name = "CaptureCamera"
	_capture_camera.zoom = Vector2.ONE * 4.0
	_capture_camera.position_smoothing_enabled = true
	_capture_camera.position_smoothing_speed = 18.0
	add_child(_capture_camera)
	# The factory keeps a player camera for the original mode.
	camera.enabled = false
	_capture_camera.global_position = _guard.global_position if is_instance_valid(_guard) else player.global_position
	_capture_camera.make_current()
	_capture_camera.reset_smoothing()
	_capture_camera.force_update_scroll()

	_exit_door = $Doors/Exit
	_exit_outward = Vector2.UP.rotated(_exit_door.global_rotation)
	# In capture mode the target must cross the doorway, not merely reach its inner side.
	_escape_goal = _exit_door.global_position - _exit_outward * 16.0
	_escape_target = _escape_goal

	_escape_grid = preload("res://pixel_top/escape_grid.gd").new(
		get_world_2d(),
		$Floor.view_bounds(),
		Actor.RIM_RADIUS,
		player.collision_mask
	)
	# Plan through doors that the actor can open on approach. Physics still
	# collides with their panels until the existing door interface opens them.
	var exclusions: Array[RID] = $PatrolEncounter._path_exclusions.duplicate()
	for door in $Doors.get_children():
		if door is CollisionObject2D:
			exclusions.append(door.get_rid())
		for body in door.find_children("*", "CollisionObject2D", true, false):
			exclusions.append(body.get_rid())
	_escape_grid.query.exclude = exclusions
	for door in openables:
		if door.has_signal("panel_moved"):
			door.panel_moved.connect(_escape_panel_moved.bind(door.map_pointer_bounds(), door.collision_layer))

	_make_capture_hud()
	_gameplay.setup(self)
	_restraint_ai.setup(player)

func _escape_panel_moved(sweep: Rect2, layers: int) -> void:
	if _escape_grid:
		_escape_grid.door_moved(sweep, layers)

func _physics_process(delta: float) -> void:
	super(delta)
	if not _controls.validate():
		_controls.next_unit()
	_guard = _controls.current
	$RoomSight.view_observer = _guard
	_list_refresh -= delta
	if _list_refresh <= 0.0:
		_refresh_unit_list()
		_list_refresh = 0.4
	if is_instance_valid(_guard):
		_capture_camera.global_position = _guard.global_position
	var axis := Input.get_vector("move_west", "move_east", "move_north", "move_south")
	if is_instance_valid(_guard):
		_guard.attack_wait = maxf(0.0, _guard.attack_wait - delta)
		_guard.speed = 110.0 if Input.is_action_pressed("sprint") else 78.0
		var movement := Vector2.ZERO if _list_panel.visible else axis
		_open_manual_door(_guard, movement)
		_guard.set_manual_axis(movement)
	# Keep drone controls available on the result screen.
	if _finished:
		return

	if is_instance_valid(_guard) and Input.is_action_just_pressed("interact") and not _list_panel.visible:
		_try_attack()
	if _restraint_ai.advance(delta):
		player.set_touch_axis(Vector2.ZERO, false)
	elif not _escape_grid_ready:
		# A 48-row batch covered ~20,000 cells in one physics tick and could
		# make the window appear frozen. Build only two rows per tick instead.
		_escape_grid_ready = _escape_grid.build_rows(2)
		player.set_touch_axis(Vector2.ZERO, false)
		_hint.text = "正在扫描工厂通道……"
	else:
		_update_escape_ai(delta)
	var distance := _guard.global_position.distance_to(player.global_position) if is_instance_valid(_guard) else INF
	var exit_offset: Vector2 = player.global_position - _exit_door.global_position
	if _gameplay.ready_to_exit and exit_offset.dot(_exit_outward) >= 30.0 and absf(exit_offset.cross(_exit_outward)) < 24.0:
		_finish_round(false)
	elif is_instance_valid(_guard) and distance <= _guard.attack_radius and _guard.has_line_to(player.global_position):
		_hint.text = "目标就在附近：按 E 攻击"
	else:
		_hint.text = "Tab 列表　1–9 切换　WASD 移动　Shift 加速　E 攻击　Esc 返回"
	_action_notice_left = maxf(0.0, _action_notice_left - delta)
	if _action_notice_left > 0.0:
		_hint.text = _action_notice

	_status.text = "逃脱者 · %s    目标距离 %.1f m    出口距离 %.1f m" % [
		"隐身" if player.invisible_left > 0.0 else "移动中",
		distance / Patrol.UNITS_PER_METRE,
		player.global_position.distance_to($Doors/Exit.global_position) / Patrol.UNITS_PER_METRE
	]

func _open_manual_door(unit: Patrol, movement: Vector2) -> void:
	if movement.is_zero_approx():
		return
	for door in $Doors.get_children():
		if not door.has_method("open_for_enemy"):
			continue
		var local: Vector2 = door.to_local(unit.global_position)
		var direction: Vector2 = movement.rotated(-door.global_rotation)
		# Request the same passage opening used by patrol navigation as the
		# controlled drone approaches the threshold from either side.
		if (absf(local.x) <= 14.0 + unit.hull_radius and absf(local.y) <= 65.0
				and local.y * direction.y < 0.0 and absf(direction.y) > 0.1):
			$PatrolEncounter._open_passage(door, unit)

func _update_escape_ai(delta: float) -> void:
	_door_mask_left -= delta
	if _door_mask_left <= 0.0:
		var previous_revision: int = _escape_grid.revision
		_escape_grid.update_doors($Doors.get_children(), _gameplay._has, player.mana)
		if (_escape_grid.revision != previous_revision and is_instance_valid(_gameplay.target_box)
				and not _gameplay.active_door and _gameplay._route_cost(_gameplay.goal) == INF):
			_gameplay.target_box = null
			_gameplay._retry = 0.5
		_door_mask_left = 0.5
	# Resolve the original balance prompt through the actor's response API.
	if player.balance.checking() and player.balance.remaining > 0.0 and player.qte_input_left <= 0.0:
		player.answer_balance(player.balance.sequence[player.balance.cursor])
	if player.exhausted or player.stamina < player.stamina_limit * 0.12:
		player.set_touch_axis(Vector2.ZERO, false)
		return
	if player.posture == Actor.Posture.SUPINE and player.posture_target < 0 and not player.locked:
		player.set_posture(Actor.Posture.SITTING, true)
		player.set_touch_axis(Vector2.ZERO, false)
		return
	# Low drawers and pickups can leave the player crouched. Stand through the
	# normal posture action once that interaction has finished.
	var low_drawer: bool = (is_instance_valid(_gameplay.active_door)
		and _gameplay.active_door.has_method("needs_crouch") and _gameplay.active_door.height == Actor.Item.Height.LOW)
	if (player.posture in [Actor.Posture.CROUCHING, Actor.Posture.SITTING] and player.posture_target < 0
			and not player.crouch_pickup and _hold_slot < 0 and not low_drawer):
		player.set_posture(Actor.Posture.STANDING, true)
	_ability_retry = maxf(0.0, _ability_retry - delta)
	_repath_left = maxf(0.0, _repath_left - delta)
	if _repath_left <= 0.0:
		var exit_distance := player.global_position.distance_to(_exit_door.global_position)
		if _gameplay.ready_to_exit and exit_distance < 55.0:
			_crossing_exit = true
		elif exit_distance > 90.0:
			_crossing_exit = false
		var from_guard := Vector2.ZERO
		var closest := INF
		if player.invisible_left <= 0.0:
			for unit in $Patrols.get_children():
				if not unit is Patrol or unit.kind != Patrol.Kind.DRONE or unit.health <= 0 or unit.down_left > 0:
					continue
				var offset: Vector2 = player.global_position - unit.global_position
				if offset.length_squared() < closest and offset.length() <= THREAT_RANGE and unit.has_line_to(player.global_position):
					closest = offset.length_squared()
					from_guard = offset
		var threatened := closest < INF
		_fleeing = threatened
		if threatened and _ability_retry <= 0.0 and not player.busy_for_spell() and not _gameplay.active_door and _hold_slot < 0:
			for spell in [EscapeTalents.INVISIBLE, EscapeTalents.DECOY]:
				if spell.slot_cost > 0 and spell not in player.build.loadout:
					continue
				if player.recast_block(spell).is_empty() and player.mana >= spell.mana_cost:
					if player.cast_spell(spell) == Actor.Spell.Result.STARTED:
						break
			_ability_retry = 2.0
		if threatened:
			var flee := from_guard.normalized()
			var toward_exit := player.global_position.direction_to(_gameplay.goal)
			_escape_target = player.global_position + flee * FLEE_DISTANCE + toward_exit * 55.0
		else:
			_escape_target = _exit_door.global_position + _exit_outward * 48.0 if _crossing_exit else _gameplay.goal
		_repath_left = REPATH_SECONDS

	var route_point: Vector2 = _escape_paths.waypoint(
		player.global_position,
		_gameplay.goal,
		_escape_grid,
		delta
	)
	var action_goal: Vector2 = _gameplay.update(delta, route_point)
	if not _gameplay.axis.is_zero_approx() or _gameplay.holding:
		player.set_touch_axis(_gameplay.axis, false)
		return
	var destination: Vector2 = _escape_target if _fleeing else action_goal
	if _gameplay.active_door:
		destination = action_goal
	if _crossing_exit and _gameplay.ready_to_exit:
		destination = _exit_door.global_position + _exit_outward * 48.0
	var waypoint: Vector2 = _escape_paths.waypoint(player.global_position, destination, _escape_grid, 0.0)
	var direction := player.global_position.direction_to(waypoint)
	var sprinting := false
	for unit in $Patrols.get_children():
		if unit is Patrol and unit.kind == Patrol.Kind.DRONE and unit.health > 0 and unit.global_position.distance_to(player.global_position) < THREAT_RANGE:
			sprinting = true
			break
	player.set_touch_axis(direction, sprinting and player.stamina > player.stamina_limit * 0.35)

func _try_attack() -> void:
	if not is_instance_valid(_guard) or _guard.attack_wait > 0.0:
		return
	_action_notice_left = 1.2
	if _guard.global_position.distance_to(player.global_position) > _guard.attack_radius:
		_action_notice = "距离太远"
		return
	if player.invisible_left > 0.0 or not _guard.has_line_to(player.global_position):
		_action_notice = "目标不可见"
		return
	if not $PatrolEncounter.can_engage(true):
		_action_notice = "当前无法行动"
		return
	# Reuse the patrol's existing action and encounter state transitions.
	# A successful action does not end the round by itself.
	_guard.pursuing_decoy = false
	_guard.begin_chase()
	_guard.attack_wait = _guard.attack_interval
	_guard._drone_action()
	_action_notice = "已执行攻击"

func _finish_round(captured: bool) -> void:
	_finished = true
	if is_instance_valid(_guard):
		_guard.set_manual_axis(Vector2.ZERO)
	player.set_touch_axis(Vector2.ZERO, false)
	var result_text := "抓捕成功" if captured else "目标逃脱"
	_hint.text = result_text + "　·　可继续移动无人机，按 Esc 返回标题"
	_status.text = "本次行动结束"

func _finish_escape() -> void:
	# The factory's exit check also calls this hook. Keep the capture HUD
	# active for its result screen instead of pausing for the original report.
	if _gameplay.ready_to_exit:
		_finish_round(false)

# The capture camera follows a drone. Interaction visibility still originates
# at the original player and must include the player's immediate surroundings.
func lock_in_reach(target: Node2D) -> bool:
	if not target is Openable or not target.has_lock or target.is_queued_for_deletion() or target not in openables:
		return false
	var point: Vector2 = target.handle_toward(player.global_position)
	if player.global_position.distance_to(point) > Openable.HAND_REACH:
		return false
	return $RoomSight.sees(point)

func _spring_in_reach(spring: ManaSpring) -> bool:
	if not spring.reachable(player):
		return false
	return $RoomSight.sees(spring.global_position)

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

	_hint.text = "Tab 切换无人机　WASD 移动　Shift 加速　E 抓捕　Esc 返回"
	_status.text = "目标正在尝试逃离工厂"
	_list_panel = PanelContainer.new()
	_list_panel.position = Vector2(20, 155)
	_list_panel.custom_minimum_size.x = 300
	_list_panel.add_theme_stylebox_override("panel", skin)
	layer.add_child(_list_panel)
	var list_column := VBoxContainer.new()
	_list_panel.add_child(list_column)
	var list_title := Label.new()
	list_title.text = "巡逻无人机 · 点击接管"
	list_column.add_child(list_title)
	_unit_list = VBoxContainer.new()
	list_column.add_child(_unit_list)
	_list_panel.hide()
	_refresh_unit_list()

func _refresh_unit_list() -> void:
	if not is_instance_valid(_unit_list):
		return
	var choices := _controls.available()
	var signature := str(_controls.current.get_instance_id() if is_instance_valid(_controls.current) else 0)
	for unit in choices:
		signature += ":" + str(unit.get_instance_id())
	if signature == _list_signature:
		return
	_list_signature = signature
	for child in _unit_list.get_children():
		_unit_list.remove_child(child)
		child.queue_free()
	if choices.is_empty():
		var empty := Label.new()
		empty.text = "暂无可接管无人机"
		_unit_list.add_child(empty)
	for i in choices.size():
		var unit := choices[i]
		var button := Button.new()
		button.text = "%s  %02d · %s" % ["●" if unit == _controls.current else "○", i + 1, "已接管" if unit == _controls.current else "巡逻中"]
		button.toggle_mode = true
		button.button_pressed = unit == _controls.current
		button.pressed.connect(_select_unit.bind(unit))
		_unit_list.add_child(button)

func _select_unit(unit: Patrol) -> void:
	if _controls.select(unit):
		_guard = _controls.current
		$RoomSight.view_observer = _guard
		_list_panel.hide()
		_capture_camera.global_position = _guard.global_position
		_capture_camera.reset_smoothing()
		_refresh_unit_list()

func _input(event: InputEvent) -> void:
	if not is_instance_valid(_list_panel):
		return
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_ESCAPE:
			_controls.release()
			get_tree().change_scene_to_file("res://factory/title_screen.tscn")
		elif event.keycode == KEY_TAB:
			_list_panel.visible = not _list_panel.visible
			_refresh_unit_list()
		elif event.keycode >= KEY_1 and event.keycode <= KEY_9:
			var choices := _controls.available()
			var index: int = event.keycode - KEY_1
			if index < choices.size():
				_select_unit(choices[index])
		else:
			return
		get_viewport().set_input_as_handled()

func _unhandled_input(event: InputEvent) -> void:
	if not is_instance_valid(_list_panel):
		return
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		var world_point: Vector2 = get_canvas_transform().affine_inverse() * event.position
		for unit in _controls.available():
			if unit.global_position.distance_to(world_point) <= unit.hull_radius * 2.0:
				_select_unit(unit)
				get_viewport().set_input_as_handled()
				return

func _exit_tree() -> void:
	_restraint_ai.stop()
	_controls.release()
