extends RefCounted

const Method := preload("res://player/restraint.gd").Method
var actor
var _retry := 0.0
var _owned := false
var _elapsed := 0.0

func setup(player) -> void:
	actor = player

func advance(delta: float) -> bool:
	if not is_instance_valid(actor) or actor.being_escorted or actor.locked:
		stop()
		return false
	var action = actor.escape
	if _owned and not action.target:
		_owned = false
		_retry = 1.0
	if action.target:
		if not _owned:
			return false
		if action.method != Method.UNTIE:
			for point in actor.body._worn.keys():
				if action.can_untie(point):
					action.cancel()
					_owned = false
					_retry = 0.0
					return _start_first([Method.UNTIE])
		_elapsed += delta
		if _elapsed > 45.0:
			stop()
			_retry = 2.0
			return false
		if action.balance:
			var game = action.balance
			for side in 2:
				game.press(side, game.is_final_pair() or side == game.active_side)
		elif action.slip_round:
			var game = action.slip_round
			if game.phase == game.Phase.READY and not game.reset_required:
				game.press(game.lead, false)
				game.press(game.lead, true)
				game.press(1 - game.lead, false)
			elif game.phase == game.Phase.PUSH and game.travel() >= game.green.x + (game.green.y - game.green.x) * 0.7:
				game.press(game.lead, false)
			elif game.phase == game.Phase.RECOIL and game.travel() <= game.green.x + (game.green.y - game.green.x) * 0.3:
				game.press(game.lead, true)
			elif game.phase == game.Phase.RESET:
				game.press(0, false)
				game.press(1, false)
			action.advance(delta)
			return true
		action.advance(delta)
		return true
	_retry = maxf(0.0, _retry - delta)
	if _retry > 0.0 or not actor.body.has_bindings():
		return false
	return _start_first([Method.UNTIE, Method.STRUGGLE, Method.SLIP])

func _start_first(methods: Array) -> bool:
	var action = actor.escape
	# Ask the original action API about availability. It owns all checks,
	# resource costs, progress and release effects.
	for method in methods:
		for point in actor.body._worn.keys():
			if action.can_start(point, method) and action.start(point, method):
				_owned = true
				_elapsed = 0.0
				return true
	_retry = 1.0
	return false

func stop() -> void:
	if _owned and is_instance_valid(actor) and actor.escape.target:
		actor.escape.cancel()
	_owned = false
