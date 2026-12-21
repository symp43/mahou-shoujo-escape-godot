extends Node2D

# Test-only fixtures equip spells through the normal build interface. All
# effects, mana costs, casting time and cooldowns come from the real player.
const Scene := preload("res://pixel_top/capture_mode.tscn")
const Talents := preload("res://player/talent_build.gd")
const Spell := preload("res://player/spell.gd")
var failures := 0
var checks := 0
var stage

func _ready() -> void:
	_run.call_deferred()

func check(ok: bool, title: String) -> void:
	checks += 1
	if not ok:
		failures += 1
	print("TEST ", "PASS " if ok else "FAIL ", title)

func _new_stage() -> void:
	stage = Scene.instantiate()
	add_child(stage)
	while not stage._escape_grid_ready:
		await get_tree().physics_frame

func _key(code: Key) -> void:
	var event := InputEventKey.new()
	event.keycode = code
	event.pressed = true
	get_viewport().push_input(event)
	event = InputEventKey.new()
	event.keycode = code
	event.pressed = false
	get_viewport().push_input(event)

func _run() -> void:
	seed(12345)
	if "--cleanup-probe" in OS.get_cmdline_user_args():
		await _cleanup_probe()
		return
	if "--spells-only" in OS.get_cmdline_user_args():
		await _test_spell(Talents.INVISIBLE)
		await _test_spell(Talents.DECOY)
		await _finish_probe()
		return
	await _new_stage()
	_key(KEY_TAB)
	check(stage._list_panel.visible, "Tab opens unit list")
	var choices: Array = stage._controls.available()
	check(choices.size() >= 2, "multiple selectable drones")
	if choices.size() >= 2:
		var old = stage._controls.current
		_key(KEY_2)
		check(stage._controls.current == choices[1] and not old.manual_control, "number key switches and releases")
		_key(KEY_TAB)
		await get_tree().process_frame
		var button: Button = stage._unit_list.get_child(0)
		var pos := button.get_global_rect().get_center()
		for pressed in [true, false]:
			var click := InputEventMouseButton.new()
			click.button_index = MOUSE_BUTTON_LEFT
			click.position = pos
			click.pressed = pressed
			get_viewport().push_input(click, true)
		await get_tree().process_frame
		check(stage._controls.current == choices[0] and not stage._list_panel.visible, "mouse selects list entry")
		var other = choices[1]
		other.global_position = stage._controls.current.global_position + Vector2(25, 0)
		await get_tree().process_frame
		var screen: Vector2 = stage.get_canvas_transform() * other.global_position
		for pressed in [true, false]:
			var click := InputEventMouseButton.new()
			click.button_index = MOUSE_BUTTON_LEFT
			click.position = screen
			click.pressed = pressed
			get_viewport().push_input(click, true)
		await get_tree().process_frame
		check(stage._controls.current == other, "world click selects drone")
		check(stage._capture_camera.global_position.distance_to(other.global_position) < 10, "camera follows selected drone")
	var positions := {}
	for unit in stage._controls.available():
		if unit != stage._controls.current:
			positions[unit.get_instance_id()] = unit.global_position
	for i in range(240):
		await get_tree().physics_frame
	var moved := false
	for unit in stage._controls.available():
		if positions.has(unit.get_instance_id()) and unit.global_position.distance_to(positions[unit.get_instance_id()]) > 1.0:
			moved = true
	check(moved, "unselected drones continue original AI movement")
	stage.queue_free()
	await stage.tree_exited
	if "--input-only" in OS.get_cmdline_user_args():
		await _finish_probe()
		return
	await _test_spell(Talents.INVISIBLE)
	await _test_spell(Talents.DECOY)
	await _test_reentry()
	for i in range(8):
		await get_tree().process_frame
	print("TEST SUMMARY ", checks, " checks, ", failures, " failures")
	get_tree().quit(1 if failures else 0)

func _finish_probe() -> void:
	for i in range(8):
		await get_tree().process_frame
	print("PROBE SUMMARY ", checks, " checks, ", failures, " failures")
	get_tree().quit(1 if failures else 0)

func _test_spell(spell: Resource) -> void:
	await _new_stage()
	var actor = stage.player
	# Allocate a legal test build without writing the player's profile.
	actor.build.loadout.clear()
	actor.build.points = Vector3i(0, 0, spell.slot_cost)
	actor.build.equip(spell, true)
	check(spell in actor.build.loadout, spell.resource_name + " equipped")
	var unit = stage._controls.current
	var placed := false
	for axis in [Vector2.RIGHT, Vector2.DOWN, Vector2.LEFT, Vector2.UP]:
		var at: Vector2 = actor.global_position + axis * 75.0
		if stage._escape_grid.clear_between(actor.global_position, at):
			unit.global_position = at
			if unit.has_line_to(actor.global_position):
				placed = true
				break
	check(placed, "threat placed in sight")
	var mana_before: float = actor.mana
	var success := [false]
	actor.spell_cast.connect(func(cast_spell, result, _method):
		if cast_spell == spell and result == Spell.Result.SUCCESS:
			success[0] = true
	)
	for i in range(1200):
		await get_tree().physics_frame
		if success[0]:
			break
	check(success[0], spell.resource_name + " completed by AI")
	check(actor.mana < mana_before, spell.resource_name + " consumed mana")
	if spell == Talents.INVISIBLE:
		check(actor.invisible_left > 0.0, "invisibility effect active")
	else:
		check(is_instance_valid(stage.get_node("PatrolEncounter").decoy), "decoy projection spawned")
	stage.queue_free()
	await stage.tree_exited

func _test_reentry() -> void:
	var baseline := get_tree().get_node_count()
	for i in range(4):
		stage = Scene.instantiate()
		add_child(stage)
		var controlled = stage._controls.current
		check(is_instance_valid(controlled) and controlled.manual_control, "re-entry control " + str(i))
		for frame in range(4):
			await get_tree().process_frame
		stage.queue_free()
		await stage.tree_exited
		for frame in range(4):
			await get_tree().process_frame
		check(not is_instance_valid(controlled), "previous drone released " + str(i))
	var original = preload("res://pixel_top/factory_top.tscn").instantiate()
	add_child(original)
	await get_tree().physics_frame
	await get_tree().physics_frame
	var hud = original.get_node("Overlay/Location")
	var magic = original.get_node("Overlay/Location/MagicHUD")
	check(not original.player.ai_controlled and original.player.is_processing_input(), "original input enabled")
	check(hud.player == original.player and magic.actor == original.player, "original HUD references player")
	check(original.camera.is_current(), "original camera restored")
	original.queue_free()
	await original.tree_exited
	await get_tree().process_frame
	check(get_tree().get_node_count() == baseline, "scene nodes return to baseline")

func _cleanup_probe() -> void:
	var original_only := "--original-only" in OS.get_cmdline_user_args()
	for i in range(6):
		var scene = preload("res://pixel_top/factory_top.tscn").instantiate() if original_only else Scene.instantiate()
		add_child(scene)
		for j in range(4):
			await get_tree().process_frame
		scene.queue_free()
		await scene.tree_exited
		for j in range(4):
			await get_tree().process_frame
	for i in range(20):
		await get_tree().process_frame
	print("CLEANUP PROBE complete original_only=", original_only)
	get_tree().quit()
