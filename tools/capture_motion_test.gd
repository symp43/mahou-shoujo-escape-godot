extends Node2D

# Observe the production scene without repositioning the player.
const Scene := preload("res://pixel_top/capture_mode.tscn")
var stage
var previous := Vector2.ZERO
var samples := 0
var largest_step := 0.0
var large_steps := 0
var elapsed := 0.0
var ended := false

func _ready() -> void:
	process_physics_priority = 20
	seed(12345)
	stage = Scene.instantiate()
	add_child(stage)
	previous = stage.player.global_position

func _physics_process(delta: float) -> void:
	if ended or not is_instance_valid(stage):
		return
	elapsed += delta
	var at: Vector2 = stage.player.global_position
	var step := at.distance_to(previous)
	largest_step = maxf(largest_step, step)
	if step > 5.0:
		large_steps += 1
		if large_steps <= 10:
			print("MOTION large step ", step, " from ", previous, " to ", at, " at ", elapsed)
	previous = at
	samples += 1
	if stage._finished or elapsed >= 180.0:
		ended = true
		var finished: bool = stage._finished
		print("MOTION SUMMARY samples=", samples, " max_step=", largest_step,
			" large_steps=", large_steps, " finished=", stage._finished)
		stage.queue_free()
		await stage.tree_exited
		get_tree().quit(1 if large_steps or not finished else 0)
