extends CharacterBody2D

const Item := preload("res://items/item.gd")
const Style := preload("res://factory/interface_finish.gd")
const Geometry := preload("res://factory/sight_geometry.gd")
const Sight := preload("res://factory/sight.gd")
const Stool := preload("res://pixel_top/stool.gd")
const Paths := preload("res://factory/patrol_paths.gd")
const Actor := preload("res://player/player.gd")
const DroneArt := preload("res://factory/art/patrol_drone.png")
const BoxArt := preload("res://factory/art/patrol_box.png")
enum Kind { DRONE, BOX, TURRET }
# Mode indices are persisted in saves.
enum Mode { PATROL, CHASE, RETURN, ESCORT, INVESTIGATE, LEGACY_COLLECT, SEARCH }
signal status_changed
const AIRBORNE_LAYER := 1 << 3
const DOWN_SECONDS := 2.5
const HIT_FLASH := 0.16
const SHUTDOWN_FLASH := 0.36
const SPOT_SECONDS := 0.8
const LOST_SECONDS := 2.0
const INVESTIGATION_DISTANCE := 20.0
const LOOK_SECONDS := 1.2
const BLOCKED_SECONDS := 3.0
const DRONE_INTERVAL := 2.5
const DRONE_HIT_DAMAGE := 14.0
const DRONE_BIND_BELOW := 0.5
const BOX_DAMAGE_PER_SECOND := 9.0
const BOX_INTERVAL := 0.45

@export var kind := Kind.DRONE
@export_enum("中:2", "高:4") var flight_height: int = Item.Height.HIGH:
	set(value):
		flight_height = Item.Height.MEDIUM if value == Item.Height.MEDIUM else Item.Height.HIGH
		if is_node_ready():
			_sync_collision()
			status_changed.emit()
@export_range(1, 999) var max_health := 24
@export_range(1, 300) var speed := 48.0
@export_range(1, 179) var view_degrees := 120.0
@export_range(1, 500) var view_distance := 104.0
@export var straight_length := 254.0
@export var turn_radius := 17.0

var base_health: int
var elite := false
var attack_interval: float:
	get: return (DRONE_INTERVAL if kind == Kind.DRONE else BOX_INTERVAL) * (0.75 if elite else 1.0)
var repair_count := 0
var repair_left := 0.0
var boot_left := 0.0
var bonus_claimed := false
var reinforcement := false
var retire_left := 120.0
var stock := 4
var stock_limit := 4
var reload_left := 0.0
var sight_cooldown := 0.0
var reported_sighting := false
var health: int
var mode := Mode.PATROL
var manual_control := false
var manual_axis := Vector2.ZERO
var cargo: Array[Item] = []
# Cargo is append-only until defeat. A scan reveals only the current prefix.
var sensed_cargo := 0
var spotted_for := 0.0
var memory_left := 0.0
var last_seen := Vector2.ZERO
var sound_origin := Vector2.ZERO
var _look_time := 0.0
var _blocked_time := 0.0
var attack_wait := 0.0
var _box_remote := false
const UNITS_PER_METRE := 40.0
var attack_radius: float:
	get: return 32.0 if kind == Kind.DRONE else 20.0
var paths := Paths.new()
var encounter: Node
@onready var actor: Actor = $"../../Player"
var recoil := Vector2.ZERO
var provoked_chase := false
var down_left := 0.0
var down_duration := DOWN_SECONDS
var _tilt := 0.0
var _flash_left := 0.0
var hull_radius: float:
	get: return 9.0 if kind == Kind.DRONE else 7.8
var heights: int:
	get: return flight_height if kind == Kind.DRONE else Item.Height.MEDIUM | Item.Height.LOW
var eye_height: int:
	get: return flight_height if kind == Kind.DRONE else Item.Height.MEDIUM
var title: String:
	get:
		if kind == Kind.TURRET: return "拘束具炮台"
		if elite: return "精英无人机" if kind == Kind.DRONE else "精英拘束盒"
		return "巡逻无人机" if kind == Kind.DRONE else "拘束盒"
var circuit := PackedVector2Array()
var _route := Curve2D.new()
var _hall_circuit := false
var _start: Vector2
var _distance := 0.0
var _anim := 0.0
var _sector := PackedVector2Array()
var _visible_sector: Array[PackedVector2Array] = []
var _beam := Node2D.new()
var _beam_pose: Transform2D
var _beam_height := 0
var _beam_revision := -1
var _beam_chasing := false
@onready var sight: Sight = $"../../Sight"

func _ready() -> void:
	add_to_group(&"melee_targets")
	base_health = max_health
	health = max_health
	_sync_collision()
	motion_mode = MOTION_MODE_FLOATING
	var hull := CircleShape2D.new()
	hull.radius = hull_radius
	var hitbox := CollisionShape2D.new()
	hitbox.shape = hull
	add_child(hitbox)
	_start = position
	if kind != Kind.TURRET:
		_build_route()
		_sector.append(Vector2.ZERO)
		for i in 49:
			var angle := deg_to_rad(view_degrees) * (i / 48.0 - 0.5)
			_sector.append(Vector2.from_angle(angle) * view_distance)
	_beam.z_as_relative = false
	_beam.z_index = 0
	_beam.show_behind_parent = true
	add_child(_beam)
	_beam.draw.connect(_draw_beam)
	visible = false
	process_physics_priority = 3

func _sync_collision() -> void:
	var overhead := kind == Kind.DRONE and flight_height == Item.Height.HIGH
	collision_layer = AIRBORNE_LAYER if overhead else 1
	if health <= 0:
		collision_layer = 0
	collision_mask = Item.Height.HIGH if overhead else 1
	z_index = 2 if overhead else 0

func take_hit(damage: int, knock_down: bool, duration := DOWN_SECONDS) -> void:
	if health <= 0 or damage < 0 or (damage == 0 and not knock_down):
		return
	if damage > 0:
		var loss := mini(health, damage)
		health = maxi(0, health - damage)
		if actor:
			var outcome := "已停机" if health == 0 else "生命 −%d" % loss
			actor.action_reported.emit("%s · %s" % [title, outcome], &"info")
		_flash_left = SHUTDOWN_FLASH if health == 0 else HIT_FLASH
	if health == 0:
		down_left = 0.0
		_sync_collision()
		if encounter: encounter.disabled_enemy(self)
	elif knock_down and duration >= down_left:
		down_duration = duration
		down_left = duration
	var provoked := health > 0 and encounter != null and kind != Kind.TURRET
	if provoked:
		encounter.interrupt_custody(self)
	if provoked and encounter.can_engage(true):
		pursuing_decoy = false
		provoked_chase = actor.invisible_left <= 0.0
		begin_chase()
	elif knock_down or health == 0:
		disengage()
	if down_left > 0.0 or health == 0:
		_sync_beam()
	queue_redraw()
	status_changed.emit()

func _build_route() -> void:
	# Each half-turn uses two tangent quarter-circles, continuous across the loop seam.
	var r := turn_radius
	var h := r * 0.55228475
	var end := straight_length
	_route.bake_interval = 1.0
	_route.add_point(Vector2.ZERO)
	_route.add_point(Vector2(end, 0), Vector2.ZERO, Vector2(h, 0))
	_route.add_point(Vector2(end+r, r), Vector2(0,-h), Vector2(0,h))
	_route.add_point(Vector2(end, 2*r), Vector2(h,0))
	_route.add_point(Vector2(0, 2*r), Vector2.ZERO, Vector2(-h,0))
	_route.add_point(Vector2(-r,r), Vector2(0,h), Vector2(0,-h))
	_route.add_point(Vector2.ZERO, Vector2(-h,0))

func assign_circuit(points: PackedVector2Array, start_index: int) -> void:
	paths.invalidate()
	_hall_circuit = true
	circuit = points.slice(start_index) + points.slice(0,start_index)
	_route.clear_points()
	_start = points[start_index]
	_distance = 0.0
	# Turn inside each corner, keeping both tangents on the authored segments.
	for i in points.size():
		var index := (start_index + i) % points.size()
		var corner := points[index]
		if _hall_circuit and encounter._room_door(corner):
			_hall_circuit = false
		var before := corner - points[index - 1]
		var after := points[(index + 1) % points.size()] - corner
		var radius := minf(11.0, minf(before.length(), after.length()) * 0.4)
		var entry := before.normalized() * radius
		var exit := after.normalized() * radius
		_route.add_point(corner - _start - entry, Vector2.ZERO, entry * 0.55)
		_route.add_point(corner - _start + exit, -exit * 0.55)
	_route.add_point(_route.get_point_position(0))
	position = _start + _route.sample_baked(0.0)
	rotation = _route.sample_baked_with_rotation(0.0).get_rotation()

func make_elite(tier: int) -> void:
	if elite: return
	elite = true
	speed *= 1.25
	base_health = roundi(base_health * 1.5)
	apply_alert(tier)
	queue_redraw()

func apply_alert(tier: int) -> void:
	var next_health := roundi(base_health * (1.0 + 0.25 * tier))
	if health > 0:
		health = clampi(health + maxi(0,next_health-max_health),1,next_health)
	max_health = next_health
	var limit := 4 + tier
	if reload_left <= 0.0:
		stock = clampi(stock + maxi(0,limit-stock_limit),0,limit)
	stock_limit = limit
	status_changed.emit()

func push_back(motion: Vector2) -> void:
	if health <= 0 or kind == Kind.TURRET: return
	recoil = motion
	paths.invalidate()
	if mode == Mode.PATROL:
		mode = Mode.RETURN
		status_changed.emit()

func restore_service() -> void:
	disengage()
	health = max_health
	stock = stock_limit
	repair_left = 0.0
	boot_left = 0.0
	reload_left = 0.0
	down_left = 0.0
	_tilt = 0.0
	_flash_left = 0.0
	attack_wait = 0.0
	_box_remote = false
	sight_cooldown = 0.0
	_look_time = 0.0
	_blocked_time = 0.0
	mode = Mode.RETURN
	_distance = _route.get_closest_offset(position - _start)
	_sync_collision()
	status_changed.emit()
	queue_redraw()

func _physics_process(delta: float) -> void:
	sight_cooldown = maxf(0.0,sight_cooldown-delta)
	if reload_left > 0.0 and health > 0:
		reload_left = maxf(0.0,reload_left-delta)
		if reload_left == 0.0:
			stock = stock_limit
			status_changed.emit()
	_flash_left = maxf(0.0, _flash_left - delta)
	if down_left > 0.0:
		down_left = maxf(0.0, down_left - delta)
		_tilt = minf(move_toward(_tilt, 1.0, delta / 0.12), minf(1.0, down_left / 0.18))
		if down_left == 0.0:
			status_changed.emit()
	elif health > 0:
		if recoil.length_squared() > 0.01:
			var motion := recoil * minf(1.0,delta*22.0)
			recoil = Vector2.ZERO if move_and_collide(motion) else recoil-motion
		elif manual_control:
			_manual_steer(delta)
		else:
			_update_behavior(delta)
	visible = manual_control or sight.can_see(global_position, false, true)
	if visible:
		_sync_beam()
		queue_redraw()

func set_manual_axis(axis: Vector2) -> void:
	manual_axis = axis.limit_length(1.0)

func _manual_steer(delta: float) -> void:
	var before := global_position
	var motion := manual_axis * speed * delta
	if not motion.is_zero_approx():
		rotation = motion.angle()
		move_and_collide(motion)
	_animate_travel(delta, before.distance_to(global_position))

var pursuing_decoy := false

func sees_actor() -> bool:
	return actor.invisible_left <= 0.0 and _sees(actor.global_position)

func investigate(origin: Vector2) -> void:
	if health <= 0 or down_left > 0.0 or is_queued_for_deletion():
		return
	if mode in [Mode.CHASE, Mode.ESCORT]:
		return
	sound_origin = origin
	_look_time = 0.0
	_blocked_time = 0.0
	mode = Mode.INVESTIGATE
	status_changed.emit()

func advance_investigation(delta: float) -> void:
	if encounter.clear_passage(self, sound_origin, delta):
		_blocked_time = 0.0
		return
	var offset := sound_origin - global_position
	# Leave clearance for the player, the vent wall or an open cabinet door.
	if offset.length() <= INVESTIGATION_DISTANCE and sight.room.clear_between(global_position, sound_origin):
		if not offset.is_zero_approx():
			rotation = offset.angle()
		_look_time += delta
		if _look_time >= LOOK_SECONDS:
			disengage()
		return
	var start := global_position
	move_toward_point(encounter.door_waypoint(self, sound_origin), delta)
	_blocked_time = _blocked_time + delta if start.distance_squared_to(global_position) < 0.0001 else 0.0
	if _blocked_time >= BLOCKED_SECONDS:
		disengage()

func has_line_to(point: Vector2) -> bool:
	return sight.room.clear_between(global_position, point, eye_height)

func _sees(point: Vector2) -> bool:
	var offset := point - global_position
	return (offset.length_squared() <= view_distance * view_distance
			and absf(angle_difference(global_rotation, offset.angle())) <= deg_to_rad(view_degrees * 0.5)
			and has_line_to(point))

func remove_cargo_at(index: int) -> void:
	cargo.remove_at(index)
	if index < sensed_cargo: sensed_cargo -= 1

func collect_drop(ground: Node2D) -> void:
	if not actor.dispel_magic_knife(ground.item):
		cargo.append(ground.item)
	ground.finish_remote_pickup()

func begin_chase() -> void:
	if not pursuing_decoy and actor.invisible_left > 0.0:
		return
	last_seen = encounter.decoy.global_position if pursuing_decoy and encounter.decoy else actor.global_position
	memory_left = LOST_SECONDS
	if not pursuing_decoy: actor.sync_focus(true)
	if mode == Mode.CHASE:
		return
	mode = Mode.CHASE
	attack_wait = 0.0
	if kind == Kind.DRONE:
		flight_height = Item.Height.MEDIUM
	actor.action_reported.emit(("%s发现了替身" if pursuing_decoy else "%s发现了你") % title, &"enemy")
	status_changed.emit()

func lose_actor() -> void:
	if pursuing_decoy: return
	spotted_for = 0.0
	reported_sighting = false
	if mode != Mode.CHASE: return
	# Keep only the last observation and its remaining lifetime.
	provoked_chase = false
	_look_time = 0.0
	mode = Mode.SEARCH
	status_changed.emit()

func _search_last_seen(delta: float) -> void:
	memory_left -= delta
	if memory_left <= 0.00001:
		disengage()
		return
	if encounter.clear_passage(self, last_seen, delta):
		_look_time = 0.0
		return
	var offset := last_seen - global_position
	if offset.length() > INVESTIGATION_DISTANCE or not has_line_to(last_seen):
		var start := global_position
		move_toward_point(encounter.door_waypoint(self, last_seen), delta)
		if start.distance_squared_to(global_position) > 0.0001:
			_look_time = 0.0
			return
	# Sweep the cone at the search point, or from behind a blocked approach.
	var sweep := deg_to_rad(48.0)
	var facing := offset.angle() if not offset.is_zero_approx() else rotation - sin(_look_time * PI) * sweep
	_look_time += delta
	rotation = facing + sin(_look_time * PI) * sweep
	_animate_travel(delta, 0.0)

func _update_behavior(delta: float) -> void:
	if mode == Mode.ESCORT or (encounter and encounter.on_assignment(self)):
		return
	var lure: Node2D = encounter.decoy if encounter and not provoked_chase else null
	var lure_seen := lure != null and _sees(lure.global_position)
	pursuing_decoy = lure_seen or (pursuing_decoy and lure != null and not sees_actor())
	var target: Vector2 = lure.global_position if pursuing_decoy else actor.global_position
	var offset := target - global_position
	var available: bool = encounter != null and encounter.can_engage(mode == Mode.CHASE)
	var seen := available and (lure_seen if pursuing_decoy else sees_actor())
	if mode != Mode.CHASE:
		spotted_for = minf(SPOT_SECONDS, spotted_for + delta) if seen else 0.0
		if spotted_for >= SPOT_SECONDS - 0.00001:
			begin_chase()
		elif seen:
			# Watch the sighting before route steering can turn the cone away.
			rotation = offset.angle()
			_animate_travel(delta, 0.0)
			return
	if not seen or pursuing_decoy:
		reported_sighting = false
	elif mode == Mode.CHASE and not reported_sighting:
		reported_sighting = true
		if sight_cooldown <= 0.0:
			sight_cooldown = 30.0
			encounter.change_alert(2)
	if mode == Mode.CHASE:
		if seen:
			last_seen = target
			memory_left = LOST_SECONDS
		else:
			memory_left -= delta
		if memory_left <= 0.00001 or not available:
			disengage()
		else:
			attack_wait = maxf(0.0, attack_wait - delta)
			var destination: Vector2 = encounter.door_waypoint(self, last_seen)
			if destination == Vector2.INF or encounter.clear_passage(self, last_seen, delta):
				return
			# A drone can descend between spotting a target and its first hit.
			if (pursuing_decoy or actor.invisible_left <= 0.0) and offset.length_squared() <= attack_radius * attack_radius and has_line_to(target):
				rotation = offset.angle()
				if pursuing_decoy:
					_animate_travel(delta, 0.0)
					return
				actor.sync_focus(true)
				if kind == Kind.BOX:
					_box_action(delta)
				else:
					_animate_travel(delta, 0.0)
					if attack_wait <= 0.00001:
						attack_wait = attack_interval
						_drone_action()
			else:
				move_toward_point(destination, delta)
			return
	if mode == Mode.SEARCH:
		_search_last_seen(delta)
	elif mode == Mode.INVESTIGATE:
		advance_investigation(delta)
	elif mode == Mode.RETURN:
		var home := _start + _route.sample_baked(_distance)
		move_toward_point(encounter.door_waypoint(self, home), delta)
		if position.distance_to(home) <= 0.1:
			mode = Mode.PATROL
			status_changed.emit()
	else:
		_patrol(delta)

func _remote_attack() -> bool:
	if not actor.try_raise_motors(encounter.rng): return false
	show_contact(true)
	actor.action_reported.emit(title + "调高了震动档位", &"enemy")
	return true

func _box_action(delta: float) -> void:
	# A remote command replaces the entire contact interval, not just its first frame.
	var strike := attack_wait <= 0.00001
	if strike:
		attack_wait = attack_interval
		_box_remote = actor.dodge_attack() or _remote_attack()
	if _box_remote: return
	if encounter.damage_player(BOX_DAMAGE_PER_SECOND * delta) > 0.0 and strike:
		show_contact(false)

func _drone_action() -> void:
	if stock == 0 or actor.dodge_attack() or _remote_attack():
		return
	# Decide once per action. A hit that crosses the threshold cannot also bind.
	if actor.stamina < actor.stamina_limit * DRONE_BIND_BELOW:
		if encounter.alert.add_random(actor.body, encounter.rng, true) != &"":
			show_contact(true)
			stock -= 1
			if stock == 0:
				reload_left = 30.0
				encounter.call_box()
			status_changed.emit()
			return
	if encounter.damage_player(DRONE_HIT_DAMAGE) > 0.0:
		show_contact(false)
		actor.action_reported.emit("无人机撞击命中", &"enemy")

func show_contact(binding: bool) -> void:
	var effect := preload("res://factory/patrol_contact.gd").new()
	effect.binding = binding
	encounter.add_child(effect)
	effect.global_position = actor.global_position
	if kind != Kind.TURRET and sight.can_see(global_position, false, true):
		effect.source = effect.to_local(global_position)

func disengage() -> void:
	provoked_chase = false
	recoil = Vector2.ZERO
	reported_sighting = false
	pursuing_decoy = false
	spotted_for = 0.0
	memory_left = 0.0
	if mode in [Mode.CHASE, Mode.ESCORT, Mode.INVESTIGATE, Mode.LEGACY_COLLECT, Mode.SEARCH]:
		mode = Mode.RETURN
		_distance = _route.get_closest_offset(position - _start)
		status_changed.emit()

func _rejoin_ahead() -> void:
	_distance = fposmod(_distance + hull_radius * 3.0, _route.get_baked_length())
	if mode != Mode.RETURN:
		mode = Mode.RETURN
		status_changed.emit()

func _pass_unit(hit: KinematicCollision2D, motion: Vector2, waypoint: Vector2, grid: Paths.Grid) -> Vector2:
	var other = hit.get_collider()
	var center: Vector2 = other.global_position
	var step := motion.length()
	var tangent := hit.get_normal().orthogonal()
	# Keep right on head-on contact, otherwise follow the natural slide.
	if motion.dot(tangent) < -0.05 * step:
		tangent = -tangent
	# Check clearance beside the other hull, not just this frame's short step.
	var ahead := center.direction_to(waypoint)
	if hit.get_normal().dot(ahead) < 0.0:
		var side := ahead.orthogonal()
		if side.dot(tangent) < 0.0:
			side = -side
		side *= hull_radius + other.hull_radius + safe_margin
		if not grid.clear_between(global_position, center + side) and grid.clear_between(global_position, center - side):
			tangent = -tangent
	return tangent * step

func move_toward_point(target: Vector2, delta: float, travel_speed := -1.0) -> void:
	if target == Vector2.INF:
		return
	var approach := mode == Mode.INVESTIGATE and target == sound_origin
	var grid: Paths.Grid = encounter.grid_for(self)
	var waypoint := paths.waypoint(global_position, target, grid, delta, approach)
	var motion := (waypoint - global_position).limit_length((speed if travel_speed < 0.0 else travel_speed) * delta)
	if motion.length_squared() < 0.000001:
		# A blocked threshold may have no reachable path to the far side.
		var toward := target - global_position
		if collision_mask & Item.Height.LOW and toward.length_squared() > 0.25:
			var probe := move_and_collide(toward.limit_length(10.0), true)
			if probe and probe.get_collider() is Stool:
				if probe.get_travel().length() > 0.1:
					move_and_collide(probe.get_travel().limit_length(speed * delta))
				else:
					probe.get_collider().kick(toward)
		return
	rotation = motion.angle()
	# Both units can advance during the same tick. Reserve just one step each.
	var ahead := move_and_collide(motion * 2.0, true)
	if not ahead:
		global_position += motion
	elif ahead.get_collider() in encounter.units:
		# Sweep from behind a partner already watching the same sighting.
		var other = ahead.get_collider()
		if mode == Mode.SEARCH and other.mode == Mode.SEARCH and other._look_time > 0.0 \
				and other.last_seen.is_equal_approx(last_seen) and has_line_to(last_seen):
			return
		move_and_collide(_pass_unit(ahead, motion, waypoint, grid))
		if mode == Mode.RETURN and not encounter.on_assignment(self) \
				and position.distance_to(_start + _route.sample_baked(_distance)) < hull_radius * 2.5:
			_rejoin_ahead()
	else:
		var hit := move_and_collide(motion)
		if hit:
			if hit.get_collider() is Stool:
				hit.get_collider().kick(motion)
			move_and_collide(hit.get_remainder().slide(hit.get_normal()))
	_animate_travel(delta, motion.length())

func _patrol(delta: float) -> void:
	var next := fposmod(_distance + speed * delta, _route.get_baked_length())
	if not _hall_circuit:
		var ahead := fposmod(next + 36.0, _route.get_baked_length())
		encounter.door_waypoint(self, _start + _route.sample_baked(ahead))
	var pose := _route.sample_baked_with_rotation(next)
	var motion := _start + pose.origin - position
	var hit := move_and_collide(motion, true)
	if hit and (hit.get_collider() in encounter.units or hit.get_collider() is Stool):
		# Rejoin a little farther along the circuit via the normal return steering.
		_rejoin_ahead()
	elif not hit:
		position += motion
		rotation = pose.get_rotation()
		_distance = next
		_animate_travel(delta, motion.length())

func _animate_travel(delta: float, distance: float) -> void:
	_anim = fposmod(_anim + (delta * 20.0 if kind == Kind.DRONE else distance * 0.44), 4.0)

# The cone is world-space geometry. Player movement alone cannot change it.
func _sync_beam() -> void:
	if down_left > 0.0 or health <= 0:
		if _beam_revision != -1:
			_beam_revision = -1
			_visible_sector.clear()
			_beam.queue_redraw()
		return
	var chasing := mode == Mode.CHASE
	var revision: int = sight.room.cover_revision
	if _beam_pose != global_transform or _beam_height != eye_height or _beam_revision != revision:
		_beam_pose = global_transform
		_beam_height = eye_height
		_beam_revision = revision
		_visible_sector = field_of_view()
	elif chasing == _beam_chasing:
		return
	_beam_chasing = chasing
	_beam.queue_redraw()

func field_of_view() -> Array[PackedVector2Array]:
	if down_left > 0.0 or health <= 0:
		return []
	return sight.room.view_from(global_position, global_transform * _sector, eye_height)

func survey_bounds() -> Rect2:
	return Rect2(global_position - Vector2(10,10), Vector2(20,20))

func is_stunned() -> bool:
	return down_left > 0.0 and down_duration > DOWN_SECONDS

func description() -> String:
	var state: String = ["巡逻", "追踪", "返回巡逻路线", "押送", "调查声源", "返回巡逻路线", "搜寻目标"][mode]
	if encounter and encounter.on_assignment(self):
		state = encounter.assignment_label(self)
	if health <= 0 or down_left > 0.0:
		state = "停机" if health <= 0 else ("眩晕" if is_stunned() else "倒地")
		if boot_left > 0.0: state = "重启中"
		elif repair_left > 0.0: state = "维修中"
	if kind == Kind.DRONE:
		state += " · 装填中" if reload_left > 0.0 else " · 余量 %d/%d" % [stock,stock_limit]
	return "%s\n生命 %d / %d\n视野　%d° · %s 米\n攻击半径　%s 米" % [state, health, max_health, roundi(view_degrees), String.num(view_distance / UNITS_PER_METRE, 1), String.num(attack_radius / UNITS_PER_METRE, 1)]

func _draw_beam() -> void:
	var tint := Color("#73deec32") if kind == Kind.DRONE else Color("#f8bc6935")
	_beam.draw_set_transform_matrix(_beam.global_transform.affine_inverse())
	Geometry.paint_regions(_beam, _visible_sector, tint)
	if mode == Mode.CHASE and health > 0 and down_left <= 0.0:
		_beam.draw_arc(global_position, attack_radius, 0, TAU, 60, Color("#f6a2859c"), 0.7, true)

func _draw_stun() -> void:
	# Use the saved remaining time so the orbit also stops during pause.
	var elapsed := down_duration - down_left
	var fade := minf(1.0, down_left / 0.5)
	for i in 3:
		var dir := Vector2.from_angle(elapsed * 3.6 + i * TAU / 3)
		var point := Vector2(0, -7) + dir * Vector2(10, 2.6)
		var size := (2.25 + dir.y * 0.65) * fade
		Style.spark(self, point, size * 1.5, Color("#172435"))
		Style.spark(self, point, size, Color("#98fff2"))
		draw_circle(point, size * 0.24, Color.WHITE, true, -1, true)

func _draw() -> void:
	var flying := kind == Kind.DRONE
	var lift := Vector2(0.4, 0.6)
	if flying and health > 0 and down_left == 0.0:
		lift = Vector2(2.2, 3.8) if flight_height == Item.Height.HIGH else Vector2(1.2, 2.0)
	draw_set_transform(lift.rotated(-global_rotation), 0, Vector2(1.0, 0.76))
	draw_circle(Vector2.ZERO, 8.5, Color("#17252946"), true, -1, true)
	var tilt := 1.0 if health <= 0 else _tilt
	draw_set_transform(Vector2(1.8 * tilt, 0), tilt * 0.74, Vector2(1.0, 1.0 - 0.52 * tilt))
	var art := DroneArt if flying else BoxArt
	var size := Vector2.ONE * (28.0 if flying else 24.5)
	var frame := Rect2(int(_anim) * art.get_height(), 0, art.get_height(), art.get_height())
	var tint := Color("#687077") if health <= 0 else Color.WHITE.lerp(Color("#ffbca1"), _flash_left / HIT_FLASH)
	draw_texture_rect_region(art, Rect2(-size*0.5, size), frame, tint)
	draw_set_transform(Vector2.ZERO, -global_rotation)
	if boot_left > 0.0:
		var elapsed := 3.0 - boot_left
		var pulse := fmod(elapsed * 2.0,1.0)
		draw_arc(Vector2.ZERO,13.0+5.0*pulse,0.0,TAU,36,Color(1.0,0.67,0.2,1.0-pulse),1.2,true)
		draw_arc(Vector2.ZERO,12.0,-PI*0.5,TAU*elapsed/3.0-PI*0.5,36,Color("#ffce76"),1.5,true)
		draw_circle(Vector2(0,-7),1.8,Color("#fff2b2"))
	if spotted_for > 0.0 and mode != Mode.CHASE and health > 0 and down_left <= 0.0:
		draw_rect(Rect2(-8, -16, 16, 2), Color("#192430"))
		draw_rect(Rect2(-8, -16, 16 * spotted_for / SPOT_SECONDS, 2), Color("#ffca74"))
	_draw_status(size.y * 0.5 + 0.8)

func _draw_status(y: float) -> void:
	var hp_track := Rect2(-9, y, 18, 2.4)
	if elite:
		var badge := hp_track.position + Vector2(-3.6, 1.2)
		draw_circle(badge, 3.7, Color("#192430"))
		draw_colored_polygon(PackedVector2Array([badge+Vector2.UP*3, badge+Vector2.RIGHT*2.4,
			badge+Vector2.DOWN*3, badge+Vector2.LEFT*2.4]), Color("#ffcf65"))
	draw_rect(hp_track, Color("#192430"))
	if health > 0:
		var hp_fill := hp_track.grow(-0.45)
		hp_fill.size.x *= float(health) / max_health
		draw_rect(hp_fill, Color("#ffcf65") if elite else Color("#e88c78"))
	if down_left > 0.0:
		draw_rect(Rect2(-8, -14, 16, 2), Color("#152334"))
		if is_stunned(): _draw_stun()
		var fill := Color("#ffca74") if down_left < 0.5 else Color("#9fe1d4")
		draw_rect(Rect2(-7.6, -13.6, 15.2 * (1.0 - down_left / down_duration), 1.2), fill)
		if down_left < 0.5:
			var rise := 1.0 - down_left / 0.5
			for side in [-1, 1]:
				var p := Vector2(side * 11.0, -5.0 - 4.0 * rise)
				draw_polyline(PackedVector2Array([p + Vector2(-2.3,2), p, p + Vector2(2.3,2)]), Color(0.8,1.0,0.93,sin(rise * PI)), 1.0, true)
	if _flash_left > 0.0 and health == 0:
		var fade := _flash_left / SHUTDOWN_FLASH
		var spread := 1.0 - fade * fade
		for i in 8:
			var ray := Vector2.from_angle(i * PI / 4.0 + 0.21)
			var tip := ray * (4.0 + spread * (8 + i % 3 * 3)) + Vector2.DOWN * 5.0 * spread * spread
			draw_line(tip - ray * fade * 4.0, tip, Color(1.0,0.72,0.31,fade), 1.0, true)
			draw_circle(tip, 0.9 * fade, Color(1.0,0.96,0.83,fade), true,-1,true)
	elif _flash_left > 0.0:
		draw_arc(Vector2.ZERO, hull_radius + 1.8, 0, TAU, 32, Color(1.0, 0.77, 0.53, _flash_left / HIT_FLASH), 0.7, true)
