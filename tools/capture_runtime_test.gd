extends Node2D

# Run with the normal renderer to exercise the real factory physics and visuals.
const CaptureScene := preload("res://pixel_top/capture_mode.tscn")
const OriginalScene := preload("res://pixel_top/factory_top.tscn")
const Navigation := preload("res://pixel_top/escape_navigation.gd")
var stage
var failures := 0
var checks := 0
var routes: Array[Dictionary] = []
var active := -1
var elapsed := 0.0
var navigator = Navigation.new()
var origin := Vector2.ZERO
var destination := Vector2.ZERO
var running := false

func _ready() -> void:
	process_physics_priority = 10
	seed(12345)
	stage = CaptureScene.instantiate()
	add_child(stage)
	_run_setup.call_deferred()

func check(condition: bool, title: String) -> void:
	checks += 1
	if not condition:
		failures += 1
	print("TEST ", "PASS " if condition else "FAIL ", title)

func _run_setup() -> void:
	while not stage._escape_grid_ready:
		await get_tree().physics_frame
	var units: Array = stage._controls.available()
	check(units.size() >= 2, "at least two eligible drones")
	if units.size() >= 2:
		var first = units[0]
		var second = units[1]
		stage._select_unit(first)
		stage._select_unit(second)
		check(not first.manual_control and second.manual_control, "exclusive control and release")
		check(stage._capture_camera.is_current(), "capture camera current")
		stage._select_unit(first)
		var before: Vector2 = first.global_position
		for axis in [Vector2.RIGHT, Vector2.DOWN, Vector2.LEFT, Vector2.UP]:
			first.set_manual_axis(axis)
			first._manual_steer(1.0 / 60.0)
			if first.global_position.distance_to(before) > 0.1:
				break
		first.set_manual_axis(Vector2.ZERO)
		check(first.global_position.distance_to(before) > 0.1, "controlled drone moves with original physics")
	check(stage.player.ai_controlled, "original player is AI controlled")
	var grid = stage._escape_grid
	if "--escape-run" in OS.get_cmdline_user_args():
		await _run_escape_session()
		return
	var natural_start: Vector2 = stage.player.global_position
	for i in range(180):
		await get_tree().physics_frame
	check(stage.player.global_position.distance_to(natural_start) > 5.0, "live escape AI moves on factory map")
	var door_tested := false
	for door in stage.get_node("Doors").get_children():
		if not door.has_method("is_closed") or not door.is_closed():
			continue
		if door.global_position.distance_to(stage.player.global_position) < 80:
			continue
		if door.open_for_enemy(stage.player):
			var closed: bool = door.close_for_enemy(stage.player)
			door_tested = closed and door.is_closed()
			break
	check(door_tested, "factory door opens and closes through existing interface")
	grid.sync()
	var start: Vector2 = stage.player.global_position
	var unreachable_checked := false
	for axis in [Vector2.RIGHT, Vector2.DOWN, Vector2.LEFT, Vector2.UP]:
		var far: Vector2 = start + axis * 100000.0
		if grid.nearest(far) == grid.region.end and not grid.clear_between(start, far):
			var isolated = Navigation.new()
			unreachable_checked = isolated.waypoint(start, far, grid, 0.1).is_equal_approx(start)
			break
	check(unreachable_checked, "unreachable destination stops safely")
	# Sample actual map cells near the starting room. Select reachable straight
	# and obstructed routes using the same collision grid as the live AI.
	var start_id: Vector2i = grid.nearest(start)
	if start_id != grid.region.end:
		for radius in [12, 24, 48, 80, 140, 220]:
			for j in range(24):
				var p: Vector2 = start + Vector2.from_angle(TAU * j / 24.0) * radius
				var id: Vector2i = grid.nearest(p)
				if id == grid.region.end:
					continue
				var path: PackedVector2Array = grid.get_point_path(start_id, id)
				if path.size() < 3:
					continue
				var end: Vector2 = grid.get_point_position(id)
				var direct: bool = grid.clear_between(start, end)
				var kind := "straight" if direct else "obstacle"
				if not routes.any(func(r): return r.kind == kind):
					routes.append({"kind": kind, "start": start, "end": end})
				var turn := false
				var narrow := false
				var crossed_door := false
				for k in range(1, path.size() - 1):
					var a: Vector2 = path[k - 1].direction_to(path[k])
					var b: Vector2 = path[k].direction_to(path[k + 1])
					turn = turn or absf(a.angle_to(b)) >= PI / 4.0
					var cell := Vector2i((path[k] / 5.0).round())
					var horizontal := _solid(grid, cell + Vector2i.LEFT * 2) and _solid(grid, cell + Vector2i.RIGHT * 2)
					var vertical := _solid(grid, cell + Vector2i.UP * 2) and _solid(grid, cell + Vector2i.DOWN * 2)
					narrow = narrow or horizontal or vertical
					for door in stage.get_node("Doors").get_children():
						if path[k].distance_to(door.global_position) < 5:
							crossed_door = true
				for tag in ["turn", "narrow", "multi_room"]:
					var found: bool = turn if tag == "turn" else narrow if tag == "narrow" else crossed_door and radius >= 80
					if found and not routes.any(func(r): return r.kind == tag):
						routes.append({"kind": tag, "start": start, "end": end})
	_add_door_routes(grid)
	check(routes.any(func(r): return r.kind == "straight"), "straight route on factory map")
	check(routes.any(func(r): return r.kind == "obstacle"), "obstructed route on factory map")
	for tag in ["turn", "narrow", "multi_room"]:
		check(routes.any(func(r): return r.kind == tag), tag + " route on factory map")
	# Keep the normal factory simulation running while this test drives the
	# original player's movement interface along the selected routes.
	stage._finished = true
	running = true
	_next_route()

func _run_escape_session() -> void:
	var last: Vector2 = stage.player.global_position
	for frame in range(10800):
		await get_tree().physics_frame
		if stage._finished:
			print("ESCAPE SESSION finished after ", frame / 60.0, " seconds")
			get_tree().quit()
			return
		if frame % 600 == 599:
			var at: Vector2 = stage.player.global_position
			print("ESCAPE SESSION ", (frame + 1) / 60.0, "s position ", at,
				" displacement ", at.distance_to(last), " exit distance ",
				at.distance_to(stage._exit_door.global_position))
			last = at
	print("ESCAPE SESSION timed out")
	get_tree().quit(1)

func _solid(grid, cell: Vector2i) -> bool:
	return not grid.is_in_boundsv(cell) or grid.is_point_solid(cell)

func _add_door_routes(grid) -> void:
	for door in stage.get_node("Doors").get_children():
		var normal: Vector2 = Vector2.UP.rotated(door.global_rotation)
		var a: Vector2 = door.global_position - normal * 38.0
		var b: Vector2 = door.global_position + normal * 38.0
		var ia: Vector2i = grid.nearest(a)
		var ib: Vector2i = grid.nearest(b)
		if ia == grid.region.end or ib == grid.region.end:
			continue
		if grid.get_point_position(ia).distance_to(a) > 6 or grid.get_point_position(ib).distance_to(b) > 6:
			continue
		var path: PackedVector2Array = grid.get_point_path(ia, ib)
		if path.is_empty():
			continue
		var passes_door := false
		for point in path:
			if point.distance_to(door.global_position) < 8:
				passes_door = true
				break
		if not passes_door:
			continue
		if not routes.any(func(r): return r.kind == "multi_room"):
			routes.append({"kind": "multi_room", "start": grid.get_point_position(ia), "end": grid.get_point_position(ib)})
		var center: Vector2i = Vector2i((door.global_position / 5.0).round())
		var tangent: Vector2i = Vector2i(normal.rotated(PI / 2.0).round())
		var left := false
		var right := false
		for step in range(1, 7):
			left = left or _solid(grid, center + tangent * step)
			right = right or _solid(grid, center - tangent * step)
		if left and right and not routes.any(func(r): return r.kind == "narrow"):
			routes.append({"kind": "narrow", "start": grid.get_point_position(ia), "end": grid.get_point_position(ib)})

func _next_route() -> void:
	active += 1
	if active >= routes.size():
		_finish_tests()
		return
	var route := routes[active]
	stage.player.global_position = route.start
	origin = route.start
	destination = route.end
	navigator = Navigation.new()
	elapsed = 0.0

func _physics_process(delta: float) -> void:
	if not running:
		return
	elapsed += delta
	stage._update_doors()
	var at: Vector2 = stage.player.global_position
	if at.distance_to(destination) < 4.0:
		check(true, "physical traversal " + routes[active].kind)
		stage.player.set_touch_axis(Vector2.ZERO, false)
		_next_route()
		return
	if elapsed > 20.0:
		check(false, "physical traversal timeout " + routes[active].kind)
		stage.player.set_touch_axis(Vector2.ZERO, false)
		_next_route()
		return
	var point: Vector2 = navigator.waypoint(at, destination, stage._escape_grid, delta)
	stage.player.set_touch_axis(at.direction_to(point), false)

func _finish_tests() -> void:
	running = false
	stage.player.set_touch_axis(Vector2.ZERO, false)
	stage._controls.release()
	stage.queue_free()
	await stage.tree_exited
	var original = OriginalScene.instantiate()
	add_child(original)
	await get_tree().physics_frame
	await get_tree().physics_frame
	check(is_instance_valid(original.player) and not original.player.ai_controlled, "original player control restored")
	check(original.camera.is_current(), "original camera current")
	original.queue_free()
	await original.tree_exited
	var second = CaptureScene.instantiate()
	add_child(second)
	await get_tree().physics_frame
	check(second.player.ai_controlled and is_instance_valid(second._controls.current), "capture mode re-entry")
	second.queue_free()
	await second.tree_exited
	print("TEST SUMMARY ", checks, " checks, ", failures, " failures")
	get_tree().quit(1 if failures else 0)
