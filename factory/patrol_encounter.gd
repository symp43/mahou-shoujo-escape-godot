extends Node2D

const GroundPickup := preload("res://factory/ground_pickup.gd")
const Patrol := preload("res://factory/patrol.gd")
const Actor := preload("res://player/player.gd")
const FloorPlan := preload("res://factory/floor.gd")
const SoundZones := preload("res://factory/sound_zones.gd")
const SoundWave := preload("res://factory/sound_wave.gd")
const LOUD_INSPECTION_ADVANCE := 20.0
const SlideDoor := preload("res://factory/door.gd")
const HingedDoor := preload("res://factory/hinged_door.gd")
const ESCORT_SPEED := 72.0
const DOOR_STANDOFF := 35.0
const Turret := preload("res://factory/restraint_turret.gd")
const Routes := preload("res://factory/patrol_routes.gd")
var _posts := []
var _grids: Dictionary[Vector2, Patrol.Paths.Grid] = {}
var _path_exclusions: Array[RID] = []
var _building: Array[Patrol.Paths.Grid] = []
enum Transfer { COLLECT, RETURN_PLAYER, FITTING, LEAVE_CELL }
const FIT_INTERVAL := 0.55
var _fitting_slots: Array = []
const Alert := preload("res://factory/alert_rules.gd")
signal alert_changed
signal enemy_disabled(unit: Patrol)
var alert := Alert.new()
const Security := preload("res://factory/security.gd")
var security := Security.new(self)
var _factory_shift := false
var capture_mode := false
var _scheduled_patrols := false
var _return_point: Vector2
const Vaults := preload("res://factory/vaults.gd")
var _cards_issued := false
# An elite may have withdrawn before the custody alert increase brings it back.
var _returned_cards := {}
var _reserve: Array[Patrol] = []
var _dispatch: Patrol
var _summon_left := 0.0
var _inspection_left := 0.0
var _hunt_active := false
var _visitor: Patrol
# Zero means the visit is due but no box is available yet.
const INSPECTION_ACTIVE := -1
const HUNT_ACTIVE := -2
const FITTING_ACTIVE := -3
var inspection_seconds: int:
	get:
		if _hunt_active: return HUNT_ACTIVE
		if security.active(Security.Command.INSPECTION): return ceili(security.remaining)
		if _carrier and _stage == Transfer.FITTING: return FITTING_ACTIVE
		return INSPECTION_ACTIVE if _visitor else ceili(_inspection_left)
enum Visit { ARRIVING, SEARCHING, APPROACH, SCANNING, REPORT, LEAVING }
const VisitLabels := ["巡逻途中", "搜查房间", "靠近目标", "检查中", "检查结束", "正在离开"]
signal visit_changed
const SCAN_SECONDS := 2.2
const SEARCH_SECONDS := 2.8
const CHECK_DISTANCE := 27.0
var _visit := Visit.ARRIVING
var _visit_time := 0.0
var _scan_decoy := false
var _handover_left := 0.0
const Transmission := preload("res://factory/box_transmission.gd")
var _radio: Transmission
var _last_count := 0
var _last_locks: Dictionary[StringName, bool] = {}
var _last_loadout: Dictionary[StringName, Actor.Body.Binding] = {}
var _opened_safes := {}
var _branch_area := Rect2()
var _branch_entry: Node2D
var _branch_exit: Node2D
var _outer_door := {}
var _doors_by_room: Dictionary[String, Array] = {}


@onready var actor: Actor = $"../Player"
@onready var _floor_plan: FloorPlan = $"../Floor"
@onready var _sound_zones := SoundZones.new(_floor_plan.patches)
# Dispatch, repair and pathfinding only operate on mobile patrols.
var units: Array[Node] = []
var turrets: Array[Turret] = []
var enemies: Array = []
@onready var patrols := $"../Patrols"
@onready var cell: SlideDoor = $"../Doors/CellOne"
@onready var storage := $"../Doors/Storage"
@onready var exit_gate := $"../Doors/Exit"
@onready var bed: Actor.Bed = $"../Equipment/CellOneBed"
const DecoyProjection := preload("res://factory/decoy_projection.gd")
var decoy: DecoyProjection
var decoy_left := 0.0
var _decoy_count := 0
var _decoy_locks: Dictionary[StringName, bool] = {}
var rng := RandomNumberGenerator.new()
var _pending_defeat: Array[Patrol] = []
var _former_combatants: Array[Patrol] = []
var _carrier: Patrol
var _recovering := false
var _resumed_while_exhausted := false
var destination_door:Node2D
var _stage := Transfer.COLLECT
var _route: Array[Dictionary] = []
var _trail := PackedVector2Array()
# Each request holds a passage through the current physics step.
var _passages: Dictionary[Node2D, bool] = {}
var _escort_passages: Array[Node2D] = []

func _ready() -> void:
	destination_door = cell
	_return_point = bed.global_position
	process_physics_priority = 4
	z_index = 3
	# The factory installs cabinet doors after its children enter the scene.
	get_parent().ready.connect(_watch_panels, CONNECT_ONE_SHOT)
	patrols.child_order_changed.connect(_sync_patrols)
	_sync_patrols()
	for unit: Patrol in units:
		_register_unit(unit)
	actor.decoy_cast.connect(_place_decoy)
	actor.visibility_spell_changed.connect(_visibility_changed)
	actor.stamina_depleted.connect(_on_stamina_depleted)
	actor.voluntary_action.connect(_on_voluntary_action)
	actor.noise_made.connect(_on_noise_made)

func _on_noise_made(cue: Actor.NoiseCue, origin: Vector2) -> void:
	# Sample the player's side of the wall even when a handle lies on its edge.
	var room := _floor_plan.location_at(actor.global_position)
	var loud := cue in [Actor.NoiseCue.FALL, Actor.NoiseCue.VENT, Actor.NoiseCue.ALARM]
	if cue == Actor.NoiseCue.CLIMAX:
		var gag := actor.body.binding_at(&"mouth")
		loud = gag == null or not gag.dildo_gag
	var areas := _sound_zones.reach(room, loud, $"../Sight".view())
	if loud and room == "旧工具间" and _factory_shift and not _visitor and not _hunt_active and not security.active(Security.Command.INSPECTION):
		_inspection_left = maxf(0.0, _inspection_left - LOUD_INSPECTION_ADVANCE)
	for unit: Patrol in units:
		if unit == _dispatch or (unit == _visitor and _visit != Visit.SEARCHING):
			continue
		for area in areas:
			if area.has_point(unit.global_position):
				unit.investigate(origin)
				break
	var wave := SoundWave.new()
	add_child(wave)
	wave.play(cue, origin, areas, loud)

func _exit_tree() -> void:
	if patrols and patrols.child_order_changed.is_connected(_sync_patrols):
		patrols.child_order_changed.disconnect(_sync_patrols)

func _sync_patrols() -> void:
	# Replace the snapshot so active loops keep their original traversal order.
	units = patrols.get_children()
	enemies = units + turrets
	var exclude: Array[RID] = [actor.get_rid()]
	for unit: Patrol in units:
		exclude.append(unit.get_rid())
	_path_exclusions = exclude
	for key in _grids:
		_grids[key].query.exclude = exclude

# Keep spell targets and survey indices in the same order as the saved roster.
func saved_enemies() -> Array:
	return enemies.filter(func(unit): return not unit.is_queued_for_deletion())

func _register_unit(unit: Patrol) -> void:
	unit.encounter = self
	grid_for(unit)

func grid_for(unit: Patrol) -> Patrol.Paths.Grid:
	var radius := unit.hull_radius + unit.safe_margin
	var key := Vector2(radius, unit.collision_mask)
	if not _grids.has(key):
		var grid := Patrol.Paths.Grid.new(get_world_2d(), _floor_plan.view_bounds(), radius, unit.collision_mask)
		grid.query.exclude = _path_exclusions
		_grids[key] = grid
		_building.append(grid)
	return _grids[key]

func _watch_panels() -> void:
	for door in get_parent().openables:
		if door is SlideDoor or door is HingedDoor:
			door.panel_moved.connect(_panel_moved.bind(door.map_pointer_bounds(), door.collision_layer))

func _panel_moved(sweep: Rect2, layers: int) -> void:
	for key in _grids:
		_grids[key].door_moved(sweep, layers)

func start_shift(point: Vector2, initial_alert: int, debug_factory := false, restoring := false) -> void:
	_factory_shift = true
	_scheduled_patrols = not debug_factory
	_radio = Transmission.new()
	$"../Overlay/Location".event_log.add_child(_radio)
	_posts = Routes.posts($"../Floor")
	_return_point = point
	_deploy_turrets()
	# Alarm reinforcements still need factory routes and a return point in debug.
	if restoring:
		return
	var material := "绳索" if actor.body.primary_family == Actor.Body.Binding.Family.ROPE else "皮革"
	actor.action_reported.emit("本局主要拘束具 · " + material, &"info")
	if debug_factory:
		alert.change(initial_alert)
		_update_roster()
		return
	$"../Patrols/HallDrone".assign_circuit(_posts[0].points, 0)
	$"../Patrols/StorageBox".assign_circuit(_posts[1].points, 0)
	for i in range(2, Routes.BASE.size()):
		_spawn(_posts[i].kind, i)
	alert.change(initial_alert)
	_update_roster()
	if capture_mode:
		return
	# Starting gear is one snapshot, not a sequence of hits and floating labels.
	actor.body.set_block_signals(true)
	apply_custody()
	actor.body.set_block_signals(false)
	actor.body.equipment_changed.emit()

func _deploy_turrets() -> void:
	var floor_map := $"../Floor"
	var sites := PackedVector2Array()
	for room in Vaults.ROOMS:
		if _doors_by_room.has(room):
			var door: Node2D = _doors_by_room[room][0]
			sites.append(door.to_global(Vector2(19, -42 * _inside_side(door))))
	# Branches use the generated layout's centre lines. Offset toward the outer corner.
	for path: Array in floor_map.active_plan.get("branches", {}).values():
		if sites.size() >= 4: break
		var bend: Vector2 = path[1]
		var incoming: Vector2 = path[0].direction_to(bend)
		var outgoing: Vector2 = bend.direction_to(path[2])
		if absf(incoming.dot(outgoing)) > 0.01: continue
		var at: Vector2 = floor_map.world(bend.x, bend.y) + (incoming - outgoing) * 9.0
		if at.distance_to(_return_point) > Turret.RANGE.back(): sites.append(at)
	for at in sites:
		var mount := Turret.new()
		mount.encounter = self
		mount.position = to_local(at)
		add_child(mount)
		mount.status_changed.connect(get_parent()._patrol_changed.bind(mount))
		turrets.append(mount)
	enemies = units + turrets

func _remember_loadout() -> void:
	_last_count = actor.body.restraint_total()
	_last_locks = actor.body.inspection_locks()
	_last_loadout = actor.body.inspection_snapshot()

func apply_custody() -> void:
	alert.apply_uniform(actor.body,rng)
	_record_custody()

func _record_custody() -> void:
	_remember_loadout()
	_inspection_left = Alert.INSPECTION_SECONDS[alert.tier]

func trigger_alarm(at: Vector2, points := 10) -> void:
	var before := alert.value
	change_alert(points)
	var response := security.alarm(at)
	actor.noise_made.emit(Actor.NoiseCue.ALARM,at)
	var notice := "警戒 +%d" % (alert.value-before) if alert.value>before else "警戒已满"
	actor.action_reported.emit(notice+" · "+response, &"enemy")

func safe_opened(box: Node) -> void:
	if box.door.opened and not _opened_safes.has(box):
		_opened_safes[box] = true
		change_alert(10)

func disabled_enemy(unit: Patrol) -> void:
	# Resolve existing cargo before the alert increase can issue elite cards.
	enemy_disabled.emit(unit)
	change_alert(4 if unit.kind == Patrol.Kind.DRONE else 6)
	if unit.kind != Patrol.Kind.TURRET: security.disabled(unit)

func change_alert(delta: int) -> void:
	var previous := alert.tier
	var previous_stage := alert.security_stage
	alert.change(delta)
	if previous != alert.tier:
		if not _hunt_active:
			_inspection_left = maxf(0.0,_inspection_left + Alert.INSPECTION_SECONDS[alert.tier] - Alert.INSPECTION_SECONDS[previous])
	if previous_stage != alert.security_stage:
		_update_roster()
	if delta > 0 and previous_stage != alert.security_stage:
		actor.action_reported.emit("警戒 %d · 敌人可追加%s" % [alert.value,alert.loadout.notice], &"enemy")
	alert_changed.emit()

func _update_roster() -> void:
	for unit: Patrol in enemies:
		unit.apply_alert(alert.tier)
	if not _factory_shift: return
	var elites: bool = alert.tier >= 2 and get_parent().layout_revision >= Vaults.REVISION
	var count := alert.security_stage if _scheduled_patrols else (2 if elites else 0)
	while _reserve.size() < count:
		var index := Routes.BASE.size() + _reserve.size()
		_reserve.append(_spawn(_posts[index].kind, index))
	if elites:
		# The first two reinforcement posts are a box and a drone.
		for unit: Patrol in [_reserve[0], _reserve[1]]:
			unit.make_elite(alert.tier)
		if not _cards_issued: _issue_vault_cards()

func _issue_vault_cards() -> void:
	for unit: Patrol in [_reserve[0], _reserve[1]]:
		unit.cargo.append(Vaults.card(Vaults.ROOMS[unit.kind], get_parent().vault_seed, _returned_cards))
	_returned_cards.clear()
	_cards_issued = true

func renew_vault_cards(cards: Dictionary) -> void:
	for unit: Patrol in units:
		for i in range(unit.cargo.size()-1,-1,-1):
			var item := unit.cargo[i]
			if not item.is_vault_card(): continue
			cards[item.key_for] = item
			unit.remove_cargo_at(i)
	_returned_cards.merge(cards, true)
	_cards_issued = false
	if _reserve.size() >= 2 and _reserve[0].elite and _reserve[1].elite:
		_issue_vault_cards()

func _withdraw_reserves() -> void:
	while _reserve.size() > alert.security_stage:
		var unit: Patrol = _reserve.back()
		if unit == _carrier or unit == _visitor or unit == _dispatch or unit.mode == Patrol.Mode.CHASE: break
		# A carrier stays on its circuit until the player can recover its cargo.
		if not unit.cargo.is_empty(): break
		_reserve.pop_back()
		security.retire(unit)

func _spawn(kind: Patrol.Kind, post := -1) -> Patrol:
	var unit := _create_unit(kind)
	if not _factory_shift: return unit
	var view: Rect2 = $"../Sight".view().grow(21)
	var entry := _entry_point(kind, post, view)
	if entry.x == -1:
		# A short new circuit may fit entirely on screen. Arrive from the next aisle.
		var approach := _entry_point(kind, -1, view)
		unit.assign_circuit(_posts[post].points, 0)
		unit.position = _posts[approach.x].points[approach.y]
		unit.mode = Patrol.Mode.RETURN
	else:
		unit.assign_circuit(_posts[entry.x].points, entry.y)
	return unit

func _create_unit(kind: Patrol.Kind) -> Patrol:
	var unit := Patrol.new()
	unit.kind = kind
	unit.max_health = 36 if kind == Patrol.Kind.BOX else 24
	unit.speed = 32.0 if kind == Patrol.Kind.BOX else 48.0
	unit.view_degrees = 150.0 if kind == Patrol.Kind.BOX else 120.0
	unit.view_distance = 80.0 if kind == Patrol.Kind.BOX else 104.0
	if not _factory_shift:
		var view: Rect2 = $"../Sight".view().grow(21)
		unit.position = Vector2(485,338) if view.has_point(Vector2(205,338)) else Vector2(205,338)
		unit.straight_length = 40
		unit.turn_radius = 8
	patrols.add_child(unit)
	_register_unit(unit)
	unit.status_changed.connect(get_parent()._patrol_changed.bind(unit))
	unit.apply_alert(alert.tier)
	if actor.invisible_left > 0:
		unit.add_collision_exception_with(actor)
		actor.add_collision_exception_with(unit)
	return unit

# A summoned box takes a box circuit after completing its assignment.
func _entry_point(kind: Patrol.Kind, post: int, view: Rect2) -> Vector2i:
	var best := Vector2i(-1, -1)
	var distance := INF
	for i in _posts.size():
		if _posts[i].kind != kind or (post >= 0 and post != i): continue
		var points: PackedVector2Array = _posts[i].points
		for j in points.size():
			var at := points[j]
			if view.has_point(at) or _room_door(at): continue
			var score := actor.global_position.distance_squared_to(at)
			for unit: Patrol in units:
				if unit.health > 0 and unit.global_position.distance_to(at) < 42.0:
					score += 10000000.0
					break
			if score < distance:
				best = Vector2i(i, j)
				distance = score
	return best

func on_assignment(unit: Patrol) -> bool:
	return unit == _dispatch or unit == _visitor

func assignment_label(unit: Patrol = null) -> String:
	if unit and unit == _dispatch: return "前往收押"
	return VisitLabels[_visit]

func collect_in_passage(ground: GroundPickup) -> void:
	var nearest: Patrol
	var distance := INF
	var at := ground.global_position
	for unit: Patrol in units:
		if unit.health <= 0 or unit.down_left > 0 or unit.is_queued_for_deletion():
			continue
		var d := unit.global_position.distance_squared_to(at)
		if d >= distance: continue
		var nearby := d <= unit.attack_radius * unit.attack_radius
		var reachable := unit.has_line_to(at) if nearby else unit._sees(at)
		if reachable:
			distance = d
			nearest = unit
	if nearest:
		nearest.collect_drop(ground)

func _nearest_box(point: Vector2, for_inspection := false) -> Patrol:
	var nearest: Patrol
	for unit: Patrol in units:
		if unit.kind != Patrol.Kind.BOX or unit.health <= 0 or unit.down_left > 0 or unit.is_queued_for_deletion(): continue
		if for_inspection and unit.mode == Patrol.Mode.CHASE: continue
		if not nearest or unit.global_position.distance_squared_to(point) < nearest.global_position.distance_squared_to(point):
			nearest = unit
	return nearest

func call_box() -> void:
	if _carrier or _dispatch or _summon_left > 0.0: return
	_dispatch = _nearest_box(actor.global_position)
	if not _dispatch:
		_summon_left = 5.0
	else:
		if _visitor == _dispatch:
			_visitor = null
			queue_redraw()
		_dispatch.disengage()
		_dispatch.mode = Patrol.Mode.RETURN
	actor.action_reported.emit("拘束盒正在赶来", &"enemy")

func _advance_dispatch(delta: float) -> void:
	if _summon_left > 0.0:
		_summon_left = maxf(0.0,_summon_left-delta)
		if _summon_left > 0.0: return
		if _nearest_box(actor.global_position):
			call_box()
			return
		if not security.make_space_for_box():
			_summon_left = 1.0
			return
		_dispatch = _spawn(Patrol.Kind.BOX)
		_dispatch.reinforcement = true
		_dispatch.mode = Patrol.Mode.RETURN
	if not _dispatch: return
	if _dispatch.health <= 0:
		_dispatch = null
		if _recovering: call_box()
		return
	if _dispatch.down_left > 0: return
	var at := actor.global_position
	_dispatch.move_toward_point(door_waypoint(_dispatch,at),delta,ESCORT_SPEED)
	if _dispatch.global_position.distance_to(at) <= _dispatch.attack_radius and _dispatch.has_line_to(at):
		_recovering = true
		actor.interrupt_for_defeat()
		_start_escort(_dispatch)

func _say(unit: Patrol, words: String, seconds := 2.0, warning := false) -> void:
	if unit and _radio:
		_radio.say(unit, words, seconds, warning)
	actor.action_reported.emit("拘束盒 · " + words, &"enemy" if warning else &"machine")

func _inspection_result(check_decoy := false) -> void:
	var count := _decoy_count if check_decoy else actor.body.restraint_total()
	var locks := _decoy_locks if check_decoy else actor.body.inspection_locks()
	var reasons := PackedStringArray()
	if count < _last_count:
		reasons.append("拘束具减少")
	for point in _last_locks:
		if not _last_locks[point] or locks.get(point, false):
			continue
		if locks.has(point):
			reasons.append("锁被打开")
			break
		if count >= _last_count:
			reasons.append("锁具缺失")
			break
	if check_decoy:
		var failed := not reasons.is_empty()
		change_alert(3 if failed else -5)
		# The copy retains the equipment visible at cast time. Never modify the caster.
		actor.action_reported.emit("巡逻检查了替身，" + ("、".join(reasons) if failed else "一切正常"), &"enemy")
		if _visitor: _radio.say(_visitor, "检查异常，已上报。" if failed else "核对完毕。", 1.8, failed)
		return
	var seized: int = get_parent().confiscate_items(_visitor) if _factory_shift else 0
	if seized:
		reasons.append("发现道具")
	if not reasons.is_empty():
		if seized:
			actor.action_reported.emit("没收了 %d 件道具" % seized, &"enemy")
		actor.body.restore_missing(_last_loadout)
		change_alert(3)
		actor.body.reinforce_all()
		alert.add_random(actor.body, rng, false, true)
		_remember_loadout()
		var added_lock := false
		for point in _last_locks:
			if _last_locks[point] and not locks.get(point, false):
				added_lock = true
				break
		actor.action_reported.emit("、".join(reasons) + ("，已加固上锁" if added_lock else "，已加固拘束具"), &"enemy")
		if _visitor:
			_visitor.show_contact(true)
			var notice := "物品已没收。" if seized else "检查异常。"
			_radio.say(_visitor, notice + ("重新上锁。" if added_lock else "加固完成。"), 2.2, true)
	else:
		change_alert(-5)
		_say(_visitor, "检查完毕，一切正常。")
		_remember_loadout()

func _finish_inspection() -> void:
	_visitor.mode = Patrol.Mode.RETURN
	var unit := _visitor
	_visitor = null
	unit.status_changed.emit()
	if not _hunt_active:
		_inspection_left = Alert.INSPECTION_SECONDS[alert.tier]

func _visit_phase(phase: Visit) -> void:
	_visit = phase
	_visit_time = 0.0
	if _visitor:
		_visitor.status_changed.emit()
		visit_changed.emit()
	queue_redraw()

func _advance_inspection(delta: float) -> void:
	if not _scheduled_patrols or security.active(Security.Command.INSPECTION): return
	if not _visitor:
		if _hunt_active: return
		_inspection_left = maxf(0.0,_inspection_left-delta)
		if _inspection_left > 0.0: return
		_visitor = _nearest_box(decoy.global_position if decoy else cell.global_position, true)
		if not _visitor: return
		_visitor.disengage()
		_visitor.mode = Patrol.Mode.RETURN
		_visit_phase(Visit.ARRIVING)
		_say(_visitor, "前往旧工具间。")
	if _visitor.health <= 0 or _visitor.down_left > 0:
		if not _hunt_active and _visit >= Visit.REPORT: _inspection_left = Alert.INSPECTION_SECONDS[alert.tier]
		_visitor = null
		queue_redraw()
		return
	# The visitor owns its movement during a room search. Resume the search
	# clock after checking the sound, or approach a visible target immediately.
	if _visitor.mode == Patrol.Mode.INVESTIGATE:
		if not decoy and (actor.invisible_left > 0.0 or _room_door(actor.global_position) != cell or not _visitor.has_line_to(actor.global_position)):
			_visitor.advance_investigation(delta)
			return
		_visitor.disengage()
	_visit_time += delta
	var side := _inside_side(cell)
	var inside := cell.to_global(Vector2(_passage_x(cell), side * 27.0))
	# A second pull during a threshold scan must not restart the visit.
	var local := cell.to_local(_visitor.global_position)
	var near_door := absf(local.x) <= SlideDoor.HALF and absf(local.y) <= DOOR_STANDOFF
	if near_door and cell.is_gripped():
		_open_passage(cell, _visitor)
	var copy := is_instance_valid(decoy)
	var present := copy or (_room_door(actor.global_position) == cell and actor.invisible_left <= 0.0)
	var target := decoy.global_position if copy else actor.global_position
	var distance := _visitor.global_position.distance_to(target)
	var can_break_off := _visit == Visit.LEAVING or (_visit == Visit.ARRIVING and not present)
	# Outside the room a blocked visitor returns to normal spotting, without
	# granting an attack or inspecting through the door.
	if near_door and not copy and can_break_off \
			and distance <= _visitor.attack_radius and actor.invisible_left <= 0.0 and _visitor.has_line_to(target):
		_visitor.rotation = _visitor.global_position.angle_to_point(target)
		_finish_inspection()
		return
	if _visit == Visit.REPORT:
		if _visit_time < 2.3: return
		if not near_door and _room_door(_visitor.global_position) != cell:
			_finish_inspection()
			return
		_visit_phase(Visit.LEAVING)
	if _visit == Visit.LEAVING:
		var outside := cell.to_global(Vector2(_passage_x(cell), -side * 40.0))
		_visitor.move_toward_point(door_waypoint(_visitor,outside),delta,ESCORT_SPEED)
		if _visitor.global_position.distance_to(outside) <= 10.0:
			# The passage manager retries closing after everyone clears the threshold.
			_passages[cell] = true
			_finish_inspection()
		return

	var in_room := _room_door(_visitor.global_position) == cell
	# A player just inside the door can physically block the inspection point.
	var reachable := present and distance <= CHECK_DISTANCE and _visitor.has_line_to(target)
	if not copy and not reachable and (not in_room or (_visit == Visit.ARRIVING and _visitor.global_position.distance_to(inside) > 10.0)):
		if _visit != Visit.ARRIVING: _visit_phase(Visit.ARRIVING)
		_visitor.move_toward_point(door_waypoint(_visitor,inside),delta,ESCORT_SPEED)
		return
	# A projected decoy in another room keeps its scripted approach through doors.
	if not present or (in_room and (not copy or _room_door(target) == cell) and not _visitor.has_line_to(target)):
		if _visit != Visit.SEARCHING:
			_visit_phase(Visit.SEARCHING)
			_say(_visitor, "有人吗？请回应。", SEARCH_SECONDS)
		_visitor.rotation = _visitor.global_position.angle_to_point(_return_point) + sin(_visit_time * TAU / SEARCH_SECONDS) * 1.2
		if _visit_time >= SEARCH_SECONDS:
			var previous := alert.value
			_hunt_active = true
			_inspection_left = 0.0
			change_alert(10)
			_radio.say(_visitor, "未发现目标，已上报。", 2.2, true)
			var delta_text := "警戒 +%d" % (alert.value - previous) if alert.value > previous else "警戒已满"
			actor.action_reported.emit("未发现目标 · " + delta_text, &"enemy")
			_visit_phase(Visit.REPORT)
		return
	if _visit in [Visit.ARRIVING, Visit.SEARCHING] or _scan_decoy != copy:
		_scan_decoy = copy
		_visit_phase(Visit.APPROACH)
		_say(_visitor, "例行检查，请勿移动。")
	if not reachable:
		if _visit == Visit.SCANNING: _visit_phase(Visit.APPROACH)
		_visitor.move_toward_point(door_waypoint(_visitor,target),delta,ESCORT_SPEED)
		return
	_visitor.rotation = _visitor.global_position.angle_to_point(target)
	if _visit == Visit.APPROACH:
		if _visit_time < 0.8: return
		_visit_phase(Visit.SCANNING)
		_say(_visitor, "核对拘束具、锁和随身物品。", SCAN_SECONDS)
	queue_redraw()
	if _visit_time >= SCAN_SECONDS:
		_inspection_result(copy)
		_visit_phase(Visit.REPORT)

func _place_decoy() -> void:
	if not decoy:
		decoy = DecoyProjection.new()
		add_child(decoy)
	decoy.global_position = actor.global_position
	_decoy_count = actor.body.restraint_total()
	_decoy_locks = actor.body.inspection_locks()
	decoy_left = DecoyProjection.DURATION
	decoy.update_projection(decoy_left, actor.global_position)

func _visibility_changed(active: bool) -> void:
	actor.modulate.a = 0.35 if active else 1.0
	for unit: Patrol in units:
		if active:
			unit.add_collision_exception_with(actor)
			actor.add_collision_exception_with(unit)
			unit.lose_actor()
		elif unit != _carrier:
			unit.remove_collision_exception_with(actor)
			actor.remove_collision_exception_with(unit)

func can_engage(provoked := false) -> bool:
	return not _recovering and _pending_defeat.is_empty() and (provoked or not actor.exhausted or _resumed_while_exhausted)

func interrupt_custody(unit: Patrol) -> void:
	# Release the assignment before switching modes, or it still owns the box's movement.
	if unit == _dispatch:
		_dispatch = null
	elif unit == _carrier:
		_finish_escort()
	else:
		return
	_on_voluntary_action()

func is_towing() -> bool:
	return is_instance_valid(_carrier) and _stage == Transfer.RETURN_PLAYER

func damage_player(damage: float) -> float:
	if not can_engage(true) or damage <= 0.0:
		return 0.0
	var before := actor.stamina
	actor.stamina -= damage
	var loss := before - actor.stamina
	if loss > 0.0:
		actor.impacted.emit()
		actor.enemy_stamina_lost.emit(loss)
	return loss

func _chasing_actor(unit: Patrol) -> bool:
	return unit.mode == Patrol.Mode.CHASE and not unit.pursuing_decoy and unit.health > 0 and actor.invisible_left <= 0.0

func _on_stamina_depleted() -> void:
	if _recovering or not _pending_defeat.is_empty():
		return
	_resumed_while_exhausted = false
	# Capture the combatants before recovery makes the patrols disengage.
	for unit: Patrol in units:
		if _chasing_actor(unit) and unit.down_left <= 0.0:
			_pending_defeat.append(unit)
	_former_combatants.assign(_pending_defeat)

func _on_voluntary_action() -> void:
	if not _recovering or _carrier or not _pending_defeat.is_empty():
		return
	_recovering = false
	_resumed_while_exhausted = actor.exhausted
	for unit in _former_combatants:
		if is_instance_valid(unit) and not unit.is_queued_for_deletion() and unit.health > 0 and unit.down_left <= 0.0 and unit.sees_actor():
			unit.begin_chase()
	_former_combatants.clear()

func _physics_process(delta: float) -> void:
	if _reserve.size() > alert.security_stage: _withdraw_reserves()
	if _factory_shift: security.advance(delta)
	# Spread the initial collision scan over frames. An early detour finishes it on demand.
	if not _building.is_empty() and not units.is_empty():
		if _building[0].build_rows(24):
			_building.pop_front()
	if decoy:
		decoy_left = maxf(0.0, decoy_left - delta)
		if decoy_left <= 0.0:
			decoy.queue_free()
			decoy = null
		else:
			decoy.update_projection(decoy_left, actor.global_position)
	if not _pending_defeat.is_empty():
		_recovering = true
		for enemy: Patrol in units:
			enemy.disengage()
		actor.interrupt_for_defeat()
		_pending_defeat.clear()
		call_box()
	if actor.build.skill(&"focus") or actor.in_combat_drive():
		var chasing := units.any(_chasing_actor)
		actor.sync_focus(chasing)
		if not chasing and actor.in_combat_drive(): actor.end_combat_drive()
	if _carrier:
		_advance_escort(delta)
	elif _dispatch or _summon_left > 0.0:
		_advance_dispatch(delta)
	else:
		_advance_inspection(delta)
	for door in _passages.keys():
		if door in _escort_passages:
			continue
		if _passages[door]:
			_passages[door] = false
		elif not _occupied_doorway(door) and door.close_for_enemy(actor):
			_passages.erase(door)

func set_branch(area: Rect2, main: Node2D, side: Node2D, closet: Node2D, doors: Dictionary) -> void:
	_branch_area = area
	_branch_entry = main
	_branch_exit = side
	_outer_door = {closet: side, side: main} if main else {}
	_doors_by_room.clear()
	for door: Node2D in doors:
		var room: String = door.get_meta(&"room")
		if not _doors_by_room.has(room):
			_doors_by_room[room] = []
		_doors_by_room[room].append(door)

func _room_door(point: Vector2, approach_from := Vector2.INF) -> Node2D:
	if not _doors_by_room.is_empty():
		if _branch_area.has_point(point): return _branch_exit
		var room := _floor_plan.location_at(point)
		if _branch_entry and room == _branch_entry.get_meta(&"room"): return _branch_entry
		var nearest:Node2D
		var distance:=INF
		if not _doors_by_room.has(room): return null
		# Commit to the entrance already in reach, even if the target is nearer another one.
		var reach := DOOR_STANDOFF + FloorPlan.WALL
		for door:Node2D in _doors_by_room[room]:
			if approach_from != Vector2.INF and door.global_position.distance_squared_to(approach_from) <= reach * reach:
				return door
			var d:=door.global_position.distance_squared_to(point)
			if d<distance:
				distance=d
				nearest=door
		return nearest
	var tile := Vector2i((point / FloorPlan.CELL).floor())
	if FloorPlan.START_CELL.has_point(tile): return cell
	if FloorPlan.STORAGE.has_point(tile): return storage
	if FloorPlan.EXIT_LANDING.has_point(tile): return exit_gate
	return null

func _occupied_doorway(door: Node2D) -> bool:
	for unit: Patrol in units:
		if unit.health <= 0:
			continue
		var pos := door.to_local(unit.global_position)
		if door is HingedDoor and pos.y > 0.0 and pos.distance_to(door.hinge) <= _swing_radius(door, unit):
			return true
		if absf(pos.x) <= SlideDoor.HALF + unit.hull_radius and absf(pos.y) <= unit.hull_radius + FloorPlan.WALL * 0.5:
			return true
	return false

# The room changes at the centre line, while the hull is still between the jambs.
func clear_passage(unit: Patrol, target: Vector2, delta: float) -> bool:
	for door: Node2D in _passages:
		if not door.opened or door.is_gripped(): continue
		var local := door.to_local(unit.global_position)
		var depth := unit.hull_radius + FloorPlan.WALL * 0.5 + unit.safe_margin
		if absf(local.y) >= depth or absf(local.x) > SlideDoor.HALF: continue
		var goal := door.to_local(target)
		if absf(goal.y) < depth: continue
		var exit := door.to_global(Vector2(local.x, signf(goal.y) * (depth + 0.5)))
		var start := unit.global_position
		if not grid_for(unit).clear_between(start, exit): return false
		unit.move_toward_point(exit, delta)
		return start.distance_squared_to(unit.global_position) > 0.0001
	return false

# Keep the entire hull outside the arc until the leaf has opened.
func _swing_radius(door: HingedDoor, unit: Patrol) -> float:
	return door.leaf_size.length() + unit.hull_radius + unit.safe_margin

func _door_approach(door: Node2D, unit: Patrol, side: float) -> Vector2:
	var y := DOOR_STANDOFF * side
	if door is HingedDoor and side > 0.0:
		y = door.hinge.y + _swing_radius(door, unit)
	return Vector2(_passage_x(door), y)

func _open_passage(door: Node2D, unit: Patrol, escorting := false) -> bool:
	if door.is_gripped():
		if door.is_closed(): return false
		door.release_grip()
	if door is HingedDoor and not door.opened:
		var local := door.to_local(unit.global_position)
		if local.y > 0.0 and local.distance_to(door.hinge) <= _swing_radius(door, unit):
			return false
	_passages[door] = true
	if escorting and door not in _escort_passages:
		_escort_passages.append(door)
		if door == destination_door and not _factory_shift:
			door.unlock()
	var opened: bool = door.open_for_enemy(actor, escorting)
	if not opened and door is HingedDoor and door.blocked_by:
		# The opening leaf can knock a stool aside. Closing never clears a wedge.
		door.blocked_by.kick(Vector2.DOWN.rotated(door.global_rotation - door.angle))
	if opened and _factory_shift:
		var side := signf(door.to_local(unit.global_position).y)
		for stool in get_parent().stools:
			var at: Vector2 = door.to_local(stool.global_position)
			if absf(at.x) < SlideDoor.HALF and absf(at.y) < FloorPlan.WALL:
				var outward := Vector2.LEFT if at.x <= 0.0 else Vector2.RIGHT
				stool.kick(Vector2(0, -side).rotated(door.global_rotation), outward.rotated(door.global_rotation))
	return opened

func _door_path(origin: Vector2, target: Vector2) -> Array:
	var from := _room_door(origin)
	var to := _room_door(target, origin)
	if from == to: return []
	if from and to and from != _branch_exit and to != _branch_exit and from.has_meta(&"room") and from.get_meta(&"room") == to.get_meta(&"room"):
		return []
	var outgoing := []
	var incoming := []
	while from:
		outgoing.append([from, -_inside_side(from)])
		from = _outer_door.get(from)
	while to:
		incoming.append([to, _inside_side(to)])
		to = _outer_door.get(to)
	while not outgoing.is_empty() and not incoming.is_empty() and outgoing.back()[0] == incoming.back()[0]:
		outgoing.pop_back()
		incoming.pop_back()
	incoming.reverse()
	return outgoing + incoming

func door_waypoint(unit: Patrol, target: Vector2) -> Vector2:
	var route := _door_path(unit.global_position, target)
	if route.is_empty(): return target
	var door: Node2D = route[0][0]
	var side: float = -route[0][1]
	var local := door.to_local(unit.global_position)
	var approach := _door_approach(door, unit, side)
	if absf(local.x - approach.x) > 12.0 or side * (local.y - approach.y) > 4.0:
		return door.to_global(approach)
	if not _open_passage(door, unit):
		return Vector2.INF if door.is_gripped() else door.to_global(approach)
	# The tool room approach is offset for the corner, outside the clear lane.
	var lane := -3.0 if door == cell and _factory_shift else approach.x
	return door.to_global(Vector2(lane, -side * DOOR_STANDOFF))

func _route_to(target: Vector2) -> void:
	_route.clear()
	for crossing in _door_path(_carrier.global_position, target):
		_crossing(crossing[0], crossing[1])
	_route.append({"at": target})

# The corridor outside the tool room turns immediately past the door.
func _passage_x(door: Node2D) -> float:
	if _factory_shift and door == cell: return 6.0
	if _outer_door.has(door): return 0.0
	return -3.0

func _inside_side(door:Node2D)->float:
	if door == _branch_exit: return -1.0
	if not door.has_meta(&"room"):return -1.0
	return _floor_plan.room_side(door)

func _crossing(door: Node2D, direction: float) -> void:
	# Store the crossing direction. Resolve swing clearance when approaching, including saved routes.
	var x := _passage_x(door)
	_route.append({"at": door.to_global(Vector2(x, -DOOR_STANDOFF * direction)), "door": door})
	_route.append({"at": door.to_global(Vector2(x, DOOR_STANDOFF * direction))})

func _start_escort(unit: Patrol) -> void:
	_dispatch = null
	_visitor = null
	_visit_phase(Visit.ARRIVING)
	_handover_left = 0.0
	for enemy: Patrol in units:
		enemy.disengage()
	attach_carrier(unit)
	unit.mode = Patrol.Mode.ESCORT
	unit.status_changed.emit()
	_stage = Transfer.COLLECT
	_route_to(actor.global_position)
	_say(unit, "目标已确认，准备押送。", 1.8, true)

func attach_carrier(unit: Patrol) -> void:
	actor.being_escorted = true
	_carrier = unit
	unit.add_collision_exception_with(actor)
	actor.add_collision_exception_with(unit)
	for other: Patrol in units:
		if other != unit:
			unit.add_collision_exception_with(other)

func _advance_escort(delta: float) -> void:
	if _carrier.mode != Patrol.Mode.ESCORT:
		_finish_escort()
		return
	if _handover_left > 0.0:
		_handover_left = maxf(0.0, _handover_left - delta)
		if _handover_left > 0.00001:
			return
	if _stage == Transfer.FITTING:
		_advance_fitting()
		return
	var waypoint: Dictionary = _route[0]
	var at: Vector2 = waypoint.at
	var end := _route.size() == 1
	if end and _stage == Transfer.COLLECT:
		at = actor.global_position
	var door: Node2D = waypoint.get("door")
	if door is HingedDoor:
		at = door.to_global(_door_approach(door, _carrier, signf(door.to_local(at).y)))
	_carrier.move_toward_point(at, delta, ESCORT_SPEED)
	if _stage == Transfer.RETURN_PLAYER:
		_tow_actor(delta)
	var pickup := end and _stage == Transfer.COLLECT
	var reach := 3.0 if end else 8.0
	if pickup:
		reach = _carrier.attack_radius
	if _carrier.global_position.distance_to(at) > reach:
		return
	if pickup and not _carrier.has_line_to(at):
		return
	if door:
		var before := actor.global_position
		var opened := _open_passage(door, _carrier, true)
		# The swinging leaf can move its passenger as it opens.
		if is_towing() and not actor.global_position.is_equal_approx(before):
			_tow_actor(0.0)
		if not opened:
			return
	if not end:
		_route.pop_front()
		return
	match _stage:
		Transfer.COLLECT:
			_stage = Transfer.RETURN_PLAYER
			_carrier.show_contact(true)
			var pose := actor.landing_pose(Actor.Posture.SUPINE)
			if pose.origin != Vector2.INF:
				actor.marker.global_rotation = pose.get_rotation()
				actor.apply_fitted_posture(Actor.Posture.SUPINE, pose.origin)
			_trail = PackedVector2Array([actor.global_position, _carrier.global_position])
			_tow_actor(0.0)
			actor.action_reported.emit("拘束盒正将你带回工具间" if _factory_shift else "拘束盒正将你带回牢房", &"enemy")
			# Stay beside the player so each fitting pulse is visible.
			var handover := _return_point.move_toward(destination_door.global_position, 17.0) if _factory_shift else _return_point
			_route_to(handover)
		Transfer.RETURN_PLAYER:
			_trail.clear()
			queue_redraw()
			actor.velocity = Vector2.ZERO
			bed.on_surface = not _factory_shift
			actor.apply_fitted_posture(Actor.Posture.SUPINE, _return_point)
			_carrier.rotation = _carrier.global_position.angle_to_point(_return_point)
			if _factory_shift:
				_opened_safes.clear()
				get_parent().reset_after_custody()
				if decoy:
					decoy.queue_free()
					decoy = null
					decoy_left = 0.0
			# Arrival commits the capture exactly once, before choosing the new tier's gear.
			_stage = Transfer.FITTING
			_hunt_active = false
			var previous := alert.value
			change_alert(10)
			var notice := "警戒 +%d" % (alert.value - previous) if alert.value > previous else "警戒已满"
			actor.action_reported.emit("已被捕获 · " + notice, &"enemy")
			actor.recharge_motors()
			_fitting_slots = alert.uniform_slots(actor.body,rng)
			_handover_left = FIT_INTERVAL

		Transfer.LEAVE_CELL:
			if destination_door.secure_after_escort(actor):
				if _factory_shift: _radio.say(_carrier, "房门已锁，返回巡逻。", 2.0)
				actor.action_reported.emit("拘束盒已锁上工具间的门" if _factory_shift else "拘束盒已锁上牢门", &"enemy")
				_finish_escort()

func _advance_fitting() -> void:
	if not _fitting_slots.is_empty():
		alert.fit_uniform_piece(actor.body, _fitting_slots.pop_front(), rng)
		_carrier.show_contact(true)
		_handover_left = FIT_INTERVAL
		return
	_record_custody()
	_stage = Transfer.LEAVE_CELL
	_route_to(destination_door.to_global(Vector2(_passage_x(destination_door), -_inside_side(destination_door)*36)))
	if _factory_shift:
		_handover_left = 1.0
		_say(_carrier, "收押完毕，准备封门。")

func _tow_actor(delta: float) -> void:
	var here := _carrier.global_position
	var start := actor.global_position
	var length_limit := _carrier.attack_radius
	if delta > 0.0:
		var motion := actor.tethered_motion(delta)
		if not motion.is_zero_approx():
			var destination := here + (start + motion - here).limit_length(length_limit)
			actor.move_and_collide(destination - start)
	_trail[0] = actor.global_position
	if not here.is_equal_approx(_trail[-1]):
		_trail.append(here)
	# In a clear passage slack runs straight. At a turn, pull along the box's path.
	if _trail.size() > 2 and not actor.test_move(actor.global_transform, here - actor.global_position):
		_trail = PackedVector2Array([actor.global_position, here])
	var left := length_limit
	for i in range(_trail.size() - 1, 0, -1):
		var length := _trail[i].distance_to(_trail[i - 1])
		if length >= left:
			actor.global_position = _trail[i].move_toward(_trail[i - 1], left)
			_trail = _trail.slice(i - 1)
			_trail[0] = actor.global_position
			break
		left -= length
	if delta > 0.0:
		actor.velocity = (actor.global_position - start) / delta
	bed.on_surface = bed.coverage(actor.global_position, actor.marker.global_rotation, actor.posture) >= 0.5
	queue_redraw()

func _draw() -> void:
	if _visitor and _visitor.visible and _visit == Visit.SCANNING:
		var subject: Node2D = decoy if _scan_decoy else actor
		if is_instance_valid(subject):
			var at := to_local(subject.global_position)
			var progress := clampf(_visit_time / SCAN_SECONDS, 0.0, 1.0)
			var radius := 13.0
			var dy := (progress * 2.0 - 1.0) * radius
			var dx := sqrt(maxf(0.0, radius * radius - dy * dy))
			draw_circle(at, radius, Color("#43efdd24"))
			draw_arc(at, radius, -PI/2, -PI/2 + TAU * progress, 48, Color("#9afff0"), 0.7, true)
			draw_line(at+Vector2(-dx,dy),at+Vector2(dx,dy),Color("#c3fff5"),0.65,true)
	if not is_towing() or _trail.size() < 2:
		return
	var rope := PackedVector2Array()
	var collar := actor.global_position + Vector2.UP.rotated(actor.marker.global_rotation) * 3.0
	rope.append(to_local(collar))
	for i in range(1, _trail.size() - 1):
		rope.append(to_local(_trail[i]))
	var reel := _carrier.global_position.move_toward(_trail[-2], _carrier.hull_radius * 0.8)
	if rope.size() == 1:
		var span := reel - collar
		var slack := clampf(1.0 - actor.global_position.distance_to(_carrier.global_position) / _carrier.attack_radius, 0.0, 1.0)
		rope.append(to_local(collar.lerp(reel, 0.5) + span.orthogonal().normalized() * 2.8 * slack))
	rope.append(to_local(reel))
	draw_polyline(rope, Color("#302822"), 1.9, true)
	draw_polyline(rope, Color("#e5bc80"), 0.85, true)
	draw_circle(rope[0], 1.4, Color("#efe2ba"), false, 0.65, true)

func _finish_escort() -> void:
	if _stage == Transfer.FITTING:
		_fitting_slots.clear()
		_record_custody()
	if actor.invisible_left <= 0.0:
		_carrier.remove_collision_exception_with(actor)
		actor.remove_collision_exception_with(_carrier)
	for other: Patrol in units:
		if other != _carrier:
			_carrier.remove_collision_exception_with(other)
	_carrier.disengage()
	if _carrier.reinforcement and _stage in [Transfer.FITTING,Transfer.LEAVE_CELL]:
		security.retire(_carrier)
	_carrier = null
	_escort_passages.clear()
	_handover_left = 0.0
	actor.being_escorted = false
	actor.velocity = Vector2.ZERO
	_route.clear()
	_trail.clear()
	queue_redraw()
