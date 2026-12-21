extends Node2D

const Scene := preload("res://pixel_top/capture_mode.tscn")
const Loot := preload("res://factory_loot.gd")

func _ready() -> void:
	var stage = Scene.instantiate()
	add_child(stage)
	_run.call_deferred(stage)

func _run(stage) -> void:
	# This fixture tests transitions, with cards and position supplied directly.
	var game = stage._gameplay
	var bag = stage.player.inventory
	var ok: bool = game.mission == game.Mission.SEARCH_MONITOR_CARD
	var card = Loot.access_card("监控室", game.monitor_card)
	ok = bag.receive(card, bag.Slot.LEFT_HAND, card.height) and ok
	game._advance_mission()
	ok = ok and game.mission == game.Mission.ENTER_MONITOR_ROOM
	stage.player.global_position = game.monitor_door.to_global(Vector2(0, game.monitor_door.room_side * 36.0))
	game._advance_mission()
	ok = ok and game.mission == game.Mission.SEARCH_EXIT_CARD
	var exit_card = Loot.access_card("基地大门", game.exit_card)
	ok = bag.receive(exit_card, bag.Slot.RIGHT_HAND, exit_card.height) and ok
	game._advance_mission()
	ok = ok and game.mission == game.Mission.ESCAPE and game.ready_to_exit
	print("MISSION TRANSITIONS ", "PASS" if ok else "FAIL")
	get_tree().quit(0 if ok else 1)
