class_name CaptureControlManager
extends RefCounted

const Patrol := preload("res://factory/patrol.gd")
var _root: Node
var _encounter: Node
var current: Patrol
var _saved_speed := 0.0

func setup(root: Node, encounter: Node) -> void:
	_root = root
	_encounter = encounter

func available() -> Array[Patrol]:
	var result: Array[Patrol] = []
	if not is_instance_valid(_root) or not is_instance_valid(_encounter):
		return result
	for node in _root.get_children():
		if node is Patrol and node.kind == Patrol.Kind.DRONE and node.health > 0 and node.down_left <= 0 and not node.is_queued_for_deletion() and not _encounter.on_assignment(node):
			result.append(node)
	return result

func validate() -> bool:
	if is_instance_valid(current) and available().has(current):
		return true
	release()
	return false

func release() -> void:
	if is_instance_valid(current):
		current.set_manual_axis(Vector2.ZERO)
		current.manual_control = false
		current.speed = _saved_speed
	current = null

func select(unit: Patrol) -> bool:
	if not is_instance_valid(unit) or not available().has(unit):
		return false
	if current == unit:
		return true
	release()
	current = unit
	_saved_speed = unit.speed
	unit.manual_control = true
	return true

func next_unit() -> bool:
	var choices := available()
	if choices.is_empty():
		release()
		return false
	return select(choices[(choices.find(current) + 1) % choices.size()])
