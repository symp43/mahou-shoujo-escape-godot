extends Node2D

const Scene := preload("res://pixel_top/capture_mode.tscn")
var stage
var elapsed := 0.0
var next_report := 0.0
var seen := {}
var scans := 0
var opened := {}
var unlocked := {}

func _enter_tree() -> void:
	if "--visible" not in OS.get_cmdline_user_args() and DisplayServer.get_name() != "headless":
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_MINIMIZED)

func _ready() -> void:
	process_physics_priority = 20
	seed(12345)
	stage = Scene.instantiate()
	add_child(stage)
	# Diagnostic fixture only. The normal run keeps every patrol active.
	if "--isolated" in OS.get_cmdline_user_args():
		stage.get_node("PatrolEncounter").set_physics_process(false)
		stage.get_node("Patrols").process_mode = Node.PROCESS_MODE_DISABLED
		stage.get_node("Patrols").position += Vector2(100000, 0)
	for door in stage.get_node("Doors").get_children():
		if door.has_signal("card_accepted"):
			door.card_accepted.connect(_on_scan.bind(door))
		if door.has_signal("lock_changed"):
			door.lock_changed.connect(func(): print("FLOW unlocked ", door.name, " t=", int(elapsed)))
	stage.player.spell_cast.connect(func(spell, result, _method):
		if spell.effect == 1:
			print("FLOW cast ", spell.resource_name, " result=", result, " t=", int(elapsed)))

func _on_scan(door) -> void:
	scans += 1
	print("FLOW scan ", door.access_code, " t=", int(elapsed))

func _physics_process(delta: float) -> void:
	elapsed += delta
	for slot in stage.player.inventory.Slot.values():
		var item = stage.player.inventory.item_at(slot)
		if item and item.key_for != &"" and not seen.has(item.key_for):
			seen[item.key_for] = true
			print("FLOW acquired ", item.key_for, " t=", int(elapsed))
	for box in stage.containers:
		if box.door.opened:
			opened[box] = true
		if not box.door.has_lock:
			unlocked[box] = true
	if elapsed >= next_report:
		var game = stage._gameplay
		var target = game.target_box
		print("FLOW t=", int(elapsed), " pos=", stage.player.global_position,
			" target=", str(target.name) + " " + str(target.room) + " " + str(target.global_position) if is_instance_valid(target) else "none",
			" door=", game.active_door.name if is_instance_valid(game.active_door) else "none",
			" searched=", game.searched.size(), " opened=", opened.size(),
			" keys=", seen.keys(), " scans=", scans, " ready=", game.ready_to_exit,
			" mana=", int(stage.player.mana), " goal=", game.goal,
			" spring=", game.target_spring.global_position if is_instance_valid(game.target_spring) else Vector2.INF)
		if is_instance_valid(game.active_door):
			var d = game.active_door
			print("FLOW door pos=", d.global_position, " handle=", d.handle_toward(stage.player.global_position),
				" lock=", d.get("has_lock"), " open=", d.get("opened"), " slot=", stage.interaction_slot(d),
				" spell=", stage.spell_lock_in_reach(d), " cast=", stage.player.casting,
				" mana=", stage.player.mana, " hold=", stage._hold_slot, " axis=", game.axis,
				" local=", d.to_local(stage.player.global_position), " type=", d.get_script().resource_path,
				" grip=", d.grip_slot(stage.player), " reach=", d.reachable_grip_slot(stage.player),
				" posture=", stage.player.posture, " marker=", stage.player.marker.global_rotation,
				" to_handle=", (d.handle_toward(stage.player.global_position) - stage.player.global_position).angle(),
				" round=", d.round_knob)
		next_report += 30.0
	var limit := 150.0 if "--short" in OS.get_cmdline_user_args() else 900.0 if "--isolated" in OS.get_cmdline_user_args() else 300.0
	if stage._finished or elapsed >= limit:
		var success: bool = stage._finished and stage._gameplay.ready_to_exit and scans > 0
		print("FLOW RESULT ", "PASS" if success else "INCOMPLETE", " t=", int(elapsed),
			" keys=", seen.keys(), " scans=", scans, " opened=", opened.size())
		get_tree().quit(0 if success else 1)
