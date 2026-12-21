extends "res://factory/patrol_paths.gd".Grid

const AccessDoor := preload("res://factory/access_door.gd")

var _blocked := {}
var _signature := ""

func update_doors(doors: Array, has_key: Callable, mana: float) -> void:
	var blocked_doors: Array = []
	var signature := ""
	for door in doors:
		if door is AccessDoor:
			if door.free_passage or has_key.call(door.access_code):
				continue
		elif not door.has_lock or mana >= 20.0 or has_key.call(door.lock_kind):
			continue
		blocked_doors.append(door)
		signature += str(door.get_instance_id()) + ","
	if signature == _signature:
		return
	_signature = signature
	for id in _blocked:
		set_point_solid(id, false)
	_blocked.clear()
	for door in blocked_doors:
		var center := Vector2i((door.global_position / 5.0).round())
		for y in range(-6, 7):
			for x in range(-6, 7):
				var id := center + Vector2i(x, y)
				if not is_in_boundsv(id) or is_point_solid(id):
					continue
				var local: Vector2 = door.to_local(get_point_position(id))
				if absf(local.x) <= 20.0 and absf(local.y) <= 4.0:
					set_point_solid(id, true)
					_blocked[id] = true
	revision += 1
	changed_areas = [Rect2(Vector2(region.position) * 5.0, Vector2(region.size) * 5.0)]

func clear_between(origin: Vector2, target: Vector2) -> bool:
	if not _blocked.is_empty():
		var steps := maxi(1, ceili(origin.distance_to(target) / 2.0))
		for i in range(1, steps + 1):
			var id := Vector2i((origin.lerp(target, float(i) / steps) / 5.0).round())
			if _blocked.has(id):
				return false
	return super(origin, target)

func sync() -> void:
	var changed := not dirty.is_empty()
	super()
	if changed:
		for id in _blocked:
			set_point_solid(id, true)
