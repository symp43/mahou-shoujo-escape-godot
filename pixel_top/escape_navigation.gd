extends RefCounted

const Paths := preload("res://factory/patrol_paths.gd")
var _paths := Paths.new()
var _sample := Vector2.INF
var _elapsed := 0.0
var _recovery_left := 0.0
var _recovery_goal := Vector2.ZERO
var _side := 1.0

func waypoint(origin: Vector2, target: Vector2, grid: Paths.Grid, delta: float) -> Vector2:
	if not _sample.is_finite():
		_sample = origin
	_elapsed += delta
	_recovery_left = maxf(0.0, _recovery_left - delta)
	if _elapsed >= 1.0:
		if origin.distance_to(_sample) < 3.0 and origin.distance_to(target) > 12.0:
			_paths.invalidate()
			_side = -_side
			var forward := origin.direction_to(target)
			var best := -INF
			for angle in [0.8 * _side, 1.57 * _side, -0.8 * _side, -1.57 * _side]:
				var candidate := origin + forward.rotated(angle) * 20.0
				if not grid.clear_between(origin, candidate):
					continue
				var score := -candidate.distance_to(target)
				if score > best:
					best = score
					_recovery_goal = candidate
					_recovery_left = 0.8
		_sample = origin
		_elapsed = 0.0
	var destination := _recovery_goal if _recovery_left > 0.0 else target
	return _paths.waypoint(origin, destination, grid, delta)