extends RefCounted

# Drives the original interaction interfaces. Only opened containers reveal
# their contents to the planner.
const Actor := preload("res://player/player.gd")
const AccessDoor := preload("res://factory/access_door.gd")
const Hinge := preload("res://factory/hinged_door.gd")
const Slide := preload("res://factory/door.gd")
const Track := preload("res://cabinet_track.gd")
enum Mission { SEARCH_MONITOR_CARD, ENTER_MONITOR_ROOM, SEARCH_EXIT_CARD, ESCAPE }
var mission := Mission.SEARCH_MONITOR_CARD
var monitor_door
var monitor_safe
var entered_monitor := false
var stage
var target_box
var target_spring
var active_door
var searched := {}
var monitor_card: StringName
var exit_card: StringName
var goal := Vector2.ZERO
var axis := Vector2.ZERO
var holding := false
var ready_to_exit := false
var _search_item
var _search_time := 0.0
var _retry := 0.0
var _failed := {}
var _pull_progress := 0.0
var _pull_stall := 0.0
var _cleanup_left := 0.0
var _push_hinge := false

func setup(factory) -> void:
	stage = factory
	exit_card = stage.exit_gate.access_code
	goal = stage.player.global_position
	for door in stage.get_node("Doors").get_children():
		if door is AccessDoor and door.get_meta(&"room", "") == "监控室":
			monitor_card = door.access_code
			monitor_door = door
	for box in stage.containers:
		# The original loot generator places the exit card in the ordinary
		# monitoring-room safe. PIN vaults have a separate stock pool.
		if box.room == "监控室" and box.kind == "safe" and box.passcode.is_empty():
			monitor_safe = box

func _has(code: StringName) -> bool:
	if code == &"":
		return false
	for slot in Actor.Inventory.Slot.values():
		var item: Actor.Item = stage.player.inventory.item_at(slot)
		if item and item.key_for == code:
			return true
	return false

func _has_lock(door) -> bool:
	for slot in Actor.Inventory.Slot.values():
		var item: Actor.Item = stage.player.inventory.item_at(slot)
		if item and item.opens_lock(door.lock_kind):
			return true
	return false

func _advance_mission() -> void:
	if stage.get_node("Floor").location_at(stage.player.global_position) == "监控室":
		entered_monitor = true
	var next := mission
	match mission:
		Mission.SEARCH_MONITOR_CARD:
			if _has(monitor_card): next = Mission.ENTER_MONITOR_ROOM
		Mission.ENTER_MONITOR_ROOM:
			if entered_monitor: next = Mission.SEARCH_EXIT_CARD
		Mission.SEARCH_EXIT_CARD:
			if _has(exit_card): next = Mission.ESCAPE
	if next != mission:
		mission = next
		target_box = null
		target_spring = null
		_retry = 0.5
		_search_item = null
		_search_time = 0.0
	ready_to_exit = mission == Mission.ESCAPE
	if mission == Mission.ENTER_MONITOR_ROOM and is_instance_valid(monitor_door):
		# Aim beyond the reader so the original door interaction can run.
		goal = monitor_door.to_global(Vector2(0, monitor_door.room_side * 36.0))
	elif mission == Mission.ESCAPE:
		goal = stage._escape_goal

func _search_key() -> StringName:
	if mission == Mission.SEARCH_MONITOR_CARD:
		return monitor_card
	if mission == Mission.SEARCH_EXIT_CARD and is_instance_valid(monitor_safe):
		if monitor_safe.door.has_lock and not _has_lock(monitor_safe.door):
			return monitor_safe.door.lock_kind
		return exit_card
	return &""

func _discard_used_keys() -> void:
	for slot in Actor.Inventory.Slot.values():
		var item: Actor.Item = stage.player.inventory.item_at(slot)
		if not item or item.key_for == &"" or item.key_for in [monitor_card, exit_card]:
			continue
		var needed := false
		for door in stage.get_node("Doors").get_children():
			if door.has_lock and door.lock_kind == item.key_for:
				needed = true
				break
		if not needed:
			for box in stage.containers:
				if box.door.has_lock and box.door.lock_kind == item.key_for:
					needed = true
					break
		if not needed:
			stage.player.discard_slot(slot)
			_failed.clear()

func _approach(door) -> Vector2:
	var side: int = door.handle_side_toward(stage.player.global_position)
	var at: Vector2 = door.interaction_point(side) + door.face_normal() * side * 7.0
	if door is Track:
		at += door.face_normal() * side * 5.0
	if door is Slide and not door is AccessDoor and not door.has_lock:
		at += door.face_normal() * side * 3.0
	return at

func _box_approach(box) -> Vector2:
	return box.to_global(Vector2(0, box.footprint.end.y)) + box.global_transform.y.normalized() * 8.0

func _route_cost(at: Vector2) -> float:
	var grid = stage._escape_grid
	var start: Vector2i = grid.nearest(stage.player.global_position)
	var end: Vector2i = grid.nearest(at)
	if start == grid.region.end or end == grid.region.end:
		return INF
	var path: PackedVector2Array = grid.get_point_path(start, end)
	if path.is_empty():
		return INF
	var cost := 0.0
	for i in range(1, path.size()):
		cost += path[i - 1].distance_to(path[i])
	for door in stage.get_node("Doors").get_children():
		if door is AccessDoor:
			if door == stage.exit_gate or door.free_passage or _has(door.access_code):
				continue
		elif not door.has_lock:
			continue
		for i in range(1, path.size()):
			var a: Vector2 = door.to_local(path[i - 1])
			var b: Vector2 = door.to_local(path[i])
			if a.y * b.y < 0.0:
				var cross := a.lerp(b, -a.y / (b.y - a.y))
				if absf(cross.x) < 20.0:
					if door is AccessDoor:
						if not door.free_passage and int(signf(a.y)) != door.room_side:
							return INF
					else:
						if stage.player.mana < Actor.UNLOCK.mana_cost and not _has_lock(door):
							return INF
						cost += 160.0
					break
	return cost

func _choose_box() -> void:
	var candidates: Array = []
	var need_safe_key: bool = (mission == Mission.SEARCH_EXIT_CARD
		and is_instance_valid(monitor_safe) and monitor_safe.door.has_lock
		and not _has_lock(monitor_safe.door))
	for box in stage.containers:
		if searched.has(box) or _failed.has(box) or not box.passcode.is_empty():
			continue
		if mission == Mission.SEARCH_MONITOR_CARD:
			if box.room == "监控室" or box.door.has_lock:
				continue
		elif mission == Mission.SEARCH_EXIT_CARD:
			if need_safe_key:
				if box.room == "监控室" or box.door.has_lock:
					continue
			elif box != monitor_safe:
				continue
		else:
			continue
		var door = box.door
		if door.has_lock and not _has_lock(door):
			continue
		var at := _approach(door)
		var priority: float = stage.player.global_position.distance_squared_to(at)
		candidates.append({"box": box, "at": at, "score": priority})
	candidates.sort_custom(func(a, b): return a.score < b.score)
	var best := INF
	var tested := 0
	for candidate in candidates:
		var cost := _route_cost(candidate.at)
		if cost < best:
			best = cost
			target_box = candidate.box
			goal = candidate.at
		tested += 1
		if tested >= 30 and best < INF:
			break
	if is_instance_valid(target_box):
		_retry = 0.0
		return
	target_box = null
	goal = stage.player.global_position
	_retry = -4.5

func _choose_spring() -> void:
	var best := INF
	for spring in stage.mana_springs:
		if spring.remaining <= 0.0:
			continue
		var cost := _route_cost(spring.global_position)
		if cost < best:
			best = cost
			target_spring = spring
	if is_instance_valid(target_spring):
		goal = target_spring.global_position

func _release() -> void:
	if is_instance_valid(active_door) and active_door.is_gripped():
		active_door.release_grip()
	active_door = null
	_push_hinge = false
	axis = Vector2.ZERO
	holding = false

func _open_grip(door, delta: float) -> bool:
	var player = stage.player
	if door.opened:
		_release()
		return true
	if not door.is_gripped():
		holding = true
		if stage._hold_slot < 0 and not player.crouch_pickup:
			if door is Track and door.height == Actor.Item.Height.LOW and player.posture == Actor.Posture.STANDING:
				if player.posture_target < 0:
					player.set_posture(Actor.Posture.CROUCHING, true)
			elif stage.interaction_slot(door) >= 0:
				stage.try_interact(door, &"")
			elif player.global_position.distance_to(door.handle_toward(player.global_position)) < 19.0:
				axis = door.handle_toward(player.global_position).direction_to(player.global_position) * 0.04
		return false
	holding = false
	if door is Track:
		axis = door.axis()
	elif door is Hinge:
		var radius: Vector2 = door.to_local(player.global_position) - door.hinge
		axis = door.global_transform.basis_xform(radius.rotated(-PI / 2.0)).normalized()
	else:
		axis = Vector2.RIGHT.rotated(door.global_rotation)
	return false

func _door_near(waypoint: Vector2) -> void:
	var player = stage.player
	for door in stage.get_node("Doors").get_children():
		if not door is AccessDoor and not door is Hinge and not door.has_method("is_closed"):
			continue
		if player.global_position.distance_to(door.global_position) > 30:
			continue
		var here: Vector2 = door.to_local(player.global_position)
		var ahead: Vector2 = door.to_local(waypoint)
		if here.y * ahead.y > 0 or absf(here.y) < 1:
			continue
		if absf(here.x) > 25:
			continue
		if door is AccessDoor:
			if door.phase != AccessDoor.Phase.SECURED or door.automatic_at(player.global_position):
				continue
			if not _has(door.access_code):
				continue
		elif door.opened:
			continue
		active_door = door
		_push_hinge = door is Hinge and here.y < 0.0
		return

func _drive_map_door(delta: float) -> Vector2:
	var door = active_door
	var player = stage.player
	if not is_instance_valid(door):
		_release()
		return player.global_position
	if player.casting:
		holding = true
		return player.global_position
	if stage._hold_slot >= 0:
		holding = true
		return player.global_position
	if door is Track and door.height == Actor.Item.Height.LOW and player.posture == Actor.Posture.STANDING:
		if player.posture_target < 0:
			player.set_posture(Actor.Posture.CROUCHING, true)
		holding = true
		return player.global_position
	if door is AccessDoor:
		if door.phase != AccessDoor.Phase.SECURED:
			_release()
			return goal
		var reader = door.front if door.to_local(player.global_position).y > 0 else door.back
		var at: Vector2 = reader.to_global(Vector2(0, 5))
		holding = player.global_position.distance_to(at) < 4
		return at
	if door is Hinge and _push_hinge and not door.has_lock:
		var local: Vector2 = door.to_local(player.global_position)
		if local.y >= 22.0 or door.opened:
			_release()
			return goal
		# The original actor pushes an unlocked hinged leaf on contact.
		# Aim through the opening from the side the leaf swings away from.
		return door.to_global(Vector2(clampf(local.x, -6.0, 6.0), 26.0))
	if door.opened:
		_release()
		return goal
	if door.is_gripped():
		if door is Slide or door is Track:
			var progress: float = door.slide if door is Slide else door.progress
			if progress > _pull_progress + 0.01:
				_pull_progress = progress
				_pull_stall = 0.0
			else:
				_pull_stall += delta
			if _pull_stall > 0.8:
				door.release_grip()
				_pull_stall = 0.0
				if is_instance_valid(target_box) and target_box.door == door:
					_failed[target_box] = true
					target_box = null
					_release()
					_retry = 0.5
					return player.global_position
				return _approach(door)
		_open_grip(door, delta)
		return player.global_position
	if door.has_lock:
		if _has_lock(door):
			var key_at := _approach(door)
			if stage.interaction_slot(door) >= 0:
				holding = true
				stage.try_interact(door, &"")
			elif player.global_position.distance_to(door.handle_toward(player.global_position)) < 19.0:
				axis = door.handle_toward(player.global_position).direction_to(player.global_position) * 0.04
			return key_at
		if player.mana < Actor.UNLOCK.mana_cost and not _has_lock(door):
			_release()
			target_box = null
			_retry = 0.5
			return player.global_position
		var at := _approach(door)
		if stage.spell_lock_in_reach(door) and not player.busy_for_spell() and not player.casting and player.mana >= Actor.UNLOCK.mana_cost:
			if player.recast_block(Actor.UNLOCK).is_empty():
				player.cast_spell(Actor.UNLOCK, &"", door)
			holding = true
		return at
	if door.is_gripped():
		_open_grip(door, delta)
		return player.global_position
	var at := _approach(door)
	# Grip near the handle so there is room to travel along the whole rail.
	if player.global_position.distance_to(at) < 3.0 or player.global_position.distance_to(door.handle_toward(player.global_position)) < 11.0:
		if stage.interaction_slot(door) >= 0:
			_pull_progress = door.slide if door is Slide else 0.0
			_pull_stall = 0.0
			stage.try_interact(door, &"")
		else:
			# The actor's contact direction is opposite its travel direction.
			axis = door.handle_toward(player.global_position).direction_to(player.global_position) * 0.04
		return player.global_position
	if player.global_position.distance_to(at) < 7.0 and stage.interaction_slot(door) >= 0:
		holding = true
		if stage._hold_slot < 0:
			stage.try_interact(door, &"")
	return at

func update(delta: float, waypoint: Vector2) -> Vector2:
	axis = Vector2.ZERO
	holding = false
	_retry += delta
	_cleanup_left -= delta
	if _cleanup_left <= 0.0 and not active_door and stage._hold_slot < 0 and not stage.player.busy_for_spell():
		_discard_used_keys()
		_cleanup_left = 1.0
	_advance_mission()
	if not active_door:
		_door_near(waypoint)
	if active_door:
		return _drive_map_door(delta)
	if ready_to_exit:
		return goal
	if mission == Mission.ENTER_MONITOR_ROOM:
		return goal
	if is_instance_valid(target_spring):
		if stage.player.mana >= 60.0 or target_spring.remaining <= 0.0:
			stage._stop_absorption()
			target_spring = null
		else:
			goal = target_spring.global_position
			if stage._spring_in_reach(target_spring):
				if stage.channel != target_spring:
					stage.try_interact(target_spring, &"")
				holding = true
			return goal
	if not is_instance_valid(target_box):
		if _retry >= 0.5:
			if stage.player.mana < 20.0:
				_choose_spring()
			if not is_instance_valid(target_spring):
				_choose_box()
		return goal
	var box = target_box
	var door = box.door
	if player_busy():
		holding = true
		return goal
	if not door.opened:
		goal = _approach(door)
		if door.is_gripped():
			_open_grip(door, delta)
			return goal
		if stage.player.global_position.distance_to(_approach(door)) > 12:
			return _approach(door)
		if door.has_lock:
			if _has_lock(door) and stage.interaction_slot(door) >= 0:
				holding = true
				if stage._hold_slot < 0:
					stage.try_interact(door, &"")
			elif _has_lock(door) and stage.player.global_position.distance_to(door.handle_toward(stage.player.global_position)) < 19.0:
				axis = door.handle_toward(stage.player.global_position).direction_to(stage.player.global_position) * 0.04
			elif door.allows_magic and stage.spell_lock_in_reach(door):
				holding = true
				if not stage.player.casting and stage.player.recast_block(Actor.UNLOCK).is_empty():
					stage.player.cast_spell(Actor.UNLOCK, &"", door)
			return _approach(door)
		# Sliding cabinet fronts need room for the actor to move along the rail.
		var approach_distance: float = stage.player.global_position.distance_to(_approach(door))
		var clear_track: bool = not door is Track or (stage.player.global_position - door.handle_toward(stage.player.global_position)).dot(door.face_normal()) >= 9.0
		if approach_distance > 5.5 or not clear_track:
			return _approach(door)
		active_door = door
		if _open_grip(door, delta):
			active_door = null
		return _approach(door)
	_release()
	# Select only from contents exposed by the opened cabinet.
	var at := _box_approach(box)
	goal = at
	if not box.contents_in_front(stage.player):
		return at
	var found = null
	for item in box.loot:
		if item.key_for == _search_key() and item.key_for != &"" and not _has(item.key_for):
			found = item
			break
	if not found:
		searched[box] = true
		target_box = null
		return stage.player.global_position
	var slot: int = stage._listed_slot(box, found, true)
	if slot < 0:
		_failed[box] = true
		target_box = null
		return stage.player.global_position
	holding = true
	if _search_item != found:
		_search_item = found
		_search_time = 0.0
	_search_time += delta
	if _search_time >= stage._hold_duration(box, slot):
		stage._receive_from_box(box, found, slot)
		_search_time = 0.0
		_search_item = null
	return at

func player_busy() -> bool:
	return stage.player.busy_for_spell() or stage._hold_slot >= 0 or stage.player.transfer_destination >= 0
