extends CharacterBody2D

enum Posture { STANDING, SITTING, SUPINE, CROUCHING }
enum PhysicalCue { EXHAUSTED, UNSTEADY, STEADIED, FELL }
enum NoiseCue { HEELS, CONTAINER, FALL, VENT, ALARM, CLIMAX }
signal noise_made(cue: NoiseCue, origin: Vector2)
signal hop_landed(sprinting: bool)
signal zipper_opened(forced: bool)
signal walked(distance: float, delta: float)
signal physical_reaction(cue: PhysicalCue)
signal posture_changed(value: Posture)
signal crouch_pickup_ready(request: Dictionary)
signal stamina_changed
signal stamina_depleted
signal voluntary_action
signal mana_changed(amount: float)
signal mana_storage_changed
signal gait_changed
signal reverse_mode_changed
signal motion_requested(motion: Vector2)
signal action_resolved(success: bool)
signal grip_invalidated
signal enemy_stamina_lost(amount: float)
signal impacted
signal vibration_started
var motor_channels: Dictionary[StringName, AudioStreamPlayer] = {}
var _active_motors: Dictionary[StringName, Body.Binding.Motor] = {}
signal actions_interrupted
signal action_reported(message: String, cue: StringName)
signal spell_cast(spell: Resource, result: int, method: int)

const Body := preload("res://player/body_parts.gd")
const MOTOR_SLOTS := [&"nipples"] + Body.Binding.EGG_SLOTS
const VIBRATION_PAUSE_SECONDS := 0.2
const OVERDRIVE_SECONDS := 60.0
var overdrive_left := 0.0
var vibration_pause_left := 0.0
var qte_interrupt_left := 0.0
var qte_input_left := 0.0
var external_qte_release: Callable
const Bed := preload("res://factory/bed.gd")
const Stool := preload("res://pixel_top/stool.gd")
const SEATED_RECOVERY := 1.5
const EscapeActions := preload("res://player/escape_actions.gd")
const Contact := Body.Contact
const SLEEVE_PROFILES := [&"upper_arm", &"forearm", &"hand"]
const Inventory := preload("res://player/inventory.gd")
const Item := preload("res://items/item.gd")
const Spell := preload("res://player/spell.gd")
const INVISIBLE_SECONDS := 15.0
const CONTROL_COOLDOWN := 1.0
const CONTROL_KEY := "telekinesis"
const MUSCLE_USES := 3
const BLADE_USES := 2
const MAX_MAGIC_KNIVES := 2
const PERCEPTION: Spell = preload("res://player/perception_spell.tres")
const UNLOCK: Spell = preload("res://player/unlock_spell.tres")
const BOLT: Spell = preload("res://player/magic_bolt_spell.tres")
# Charge lasts five quick casts at the same casting speed.
const BOLT_CHARGE_CASTS := 5.0
const BOLT_MIN_DAMAGE := 3
const BOLT_MAX_DAMAGE := 9
const BOLT_DEVIATION_PER_LEVEL := 0.15
signal bolt_fired(direction: Vector2, target: Node2D, charge: float, damage: int)
var bolt_charge := 0.0
var _bolt_source: StringName
var casting: Spell
var cast_progress := 0.0
var _cast_slot: StringName
var _cast_target: Object
var scene_lock_in_reach: Callable

const Talents := preload("res://player/talent_build.gd")
const MUSCLE := Talents.MUSCLE
@export var debug_all_spells := false:
	set(value): debug_all_spells = value and preload("res://factory/build_mode.gd").allows_tools()
var build := Talents.new()
var home_rank := 0
var _skill_position := Vector2.INF

func sync_skill_room() -> void:
	if not build.skill(&"home") or position == _skill_position: return
	_skill_position = position
	var floor_node := get_node_or_null("../Floor")
	if not floor_node or not floor_node.has_method("location_at"): return
	var next := build.skill(&"home") if floor_node.location_at(position) in ["旧工具间","员工休息室"] else 0
	if home_rank != next:
		home_rank = next
		_sync_stamina_limit()

func breathing_bonus() -> float:
	var level := build.skill(&"breath")
	if not level: return 0.0
	var gag := body.binding_at(&"mouth")
	if not gag: return 0.25
	if level == 2: return 0.125
	return 0.25 if level == 3 and not gag.dildo_gag else 0.0

func blade_limit() -> int:
	return BLADE_USES + mini(2, build.skill(&"blade"))

func direct_blade() -> bool:
	return build.skill(&"blade") >= 3 and has_magic_knife()

signal visibility_spell_changed(active: bool)
signal burst_at(point: Vector2)
signal decoy_cast
signal knife_conjured(item: Item)
var invisible_left := 0.0
var invisible_cooldown := 0.0
var spell_cooldowns: Dictionary = {}
var cooldown_revision := 0
var magic_knives: Array[Item] = []
var magic_knife: Item:
	get:
		for knife in magic_knives:
			if knife.usable(): return knife
		return null
var scene_lock_visible: Callable
var teleport_randomly: Callable
var _cast_location := Vector2.INF

func unlock_spell() -> Spell:
	return Talents.REMOTE if not debug_all_spells and Talents.REMOTE in build.loadout else UNLOCK

func casting_equipment_spell() -> bool:
	return casting != null and _cast_slot != &"" and casting.effect == Spell.Effect.UNLOCK

static func make_magic_knife(limit := BLADE_USES) -> Item:
	var knife: Item = preload("res://items/sharp_knife.tres").duplicate()
	knife.display_name = "魔力小刀"
	knife.icon = preload("res://items/magic_knife.svg")
	knife.inspect_model = preload("res://items/models/magic_knife.glb")
	knife.inspection_note = "由魔力凝成，可切割 %d 次。" % limit
	knife.maximum_uses = limit
	knife.tier = 2
	knife.rarity = Item.Rarity.UNCOMMON
	return knife

func has_magic_knife() -> bool:
	return magic_knife != null

func magic_knife_count() -> int:
	var count := 0
	for knife in magic_knives:
		if knife.usable(): count += 1
	return count

func blade_uses_left() -> int:
	var uses := 0
	for knife in magic_knives:
		if knife.usable(): uses += knife.remaining_uses
	return uses

func dispel_magic_knife(item: Item) -> bool:
	if item not in magic_knives: return false
	magic_knives.erase(item)
	item.uses_spent = item.maximum_uses
	return true

func blade_full() -> bool:
	return direct_blade() or magic_knife_count() >= MAX_MAGIC_KNIVES

func conjure_knife(uses := -1) -> void:
	if blade_full(): return
	# Tools can be spent in a hand or a crevice. Reclaim their slots on the next cast.
	magic_knives = magic_knives.filter(func(item): return item.usable())
	var limit := blade_limit()
	var knife := make_magic_knife(limit)
	if uses >= 0: knife.uses_spent = limit - clampi(uses, 0, limit)
	magic_knives.append(knife)
	if not direct_blade(): knife_conjured.emit(knife)

func busy_for_spell() -> bool:
	return locked or escape.target != null or posture_target >= 0 or (bed and bed.transferring)

var muscle_uses := 0
var muscle_active := false
var mana_clock := 0.0
var mana_limit: float:
	get: return Talents.mana_capacity(magic_proficiency)
const RESERVE_REFILL_RATE := 5.0
@export_range(0, 1000) var mana_storage_capacity := 100
var mana_stored := 0.0
var mana_refill_limit := 100.0
var mana_room: float:
	get: return (mana_limit - mana) + (mana_storage_capacity - mana_stored)
var mana := 100.0:
	set(next):
		var bounded := clampf(next, 0.0, mana_limit)
		var difference := bounded - mana
		mana = bounded
		if difference != 0.0:
			mana_changed.emit(difference)
const FallBalance := preload("res://player/fall_balance.gd")
var balance := FallBalance.new()
var _hop_supported := false
var _hop_sprinting := false
const BOUNCE_SECONDS := 0.56
var bounce_left := 0.0
signal fall_item_dropped(item: Item)
const Pleasure := preload("res://player/pleasure.gd")
var pleasure := Pleasure.new()
var stamina_limit: float:
	get:
		var extra := 2 * build.skill(&"endurance") * body.worn_restraints if body else 0
		return (Talents.stamina_capacity(strength) + 10 * home_rank + extra) * (0.5 if pleasure.after_left > 0.0 else 1.0)
var focus_active := false
var dodge_ready := false
var focus_strength: int:
	get: return 2 if focus_active else 0
var focus_dexterity: int:
	get: return 2 if focus_active and build.skill(&"focus") >= 2 else 0

func sync_focus(chasing: bool) -> void:
	var rank := build.skill(&"focus")
	var active := chasing and rank > 0
	if active == focus_active: return
	focus_active = active
	dodge_ready = active and rank >= 3

func dodge_attack() -> bool:
	if not dodge_ready: return false
	dodge_ready = false
	action_reported.emit("闪避", &"info")
	return true

var current_strength: int:
	get: return maxi(0, strength + focus_strength + (2 if muscle_active else 0) - pleasure.penalty())
var current_dexterity: int:
	get: return maxi(0, dexterity + focus_dexterity + (2 if muscle_active else 0) - pleasure.penalty())
var prayer_bound: bool:
	get: return body.upper_back_method == Body.Upper.Back.PRAYER
var movement_locked: bool:
	get: return being_escorted or pleasure.lock_left > 0.0 or balance.checking() or vibration_pause_left > 0.0
var cast_move_factor: float:
	get: return Spell.CHANT_MOVE_FACTOR if casting else 1.0
var being_escorted := false
var restraint_controls := false
var restraint_moving := false
var menu_paused := false
var locked: bool:
	get: return casting != null or movement_locked
var spell_rng := RandomNumberGenerator.new()
const Footprint := preload("res://player/footprint.gd")
const RIM_RADIUS := Footprint.RADIUS
const HAND_EXTENSION := [12.4, 9.6, 6.8, 4.0]
const HAND_HALF_ANGLE := [PI, 3.0 * PI / 4.0, PI / 2.0, PI / 4.0]
const EXTRA_HOP_COST := [0.0, 0.0, 1.0, 2.0]
const BODY_PROPORTIONS := Footprint.PROPORTIONS
const INVENTORY_PROFILES := [&"mouth", &"hand", &"foot"]
const PICKUP_ORDER := [Inventory.Slot.LEFT_HAND, Inventory.Slot.RIGHT_HAND, Inventory.Slot.MOUTH, Inventory.Slot.FEET]
signal foot_item_placed(item: Item)
signal item_to_ground(item: Item, at_side: bool)
const MovementStep := preload("res://player/movement_step.gd")
const HOP_WINDUP := 2.0
const HOP_DISTANCE := 12.0
const HOP_DURATION := 0.12
const HOP_COST := 3.0
const HOP_SPRINT_COST := 4.5
const SCOOT_DISTANCE := 6.0
const SCOOT_DURATION := 0.075
const SPEED_FACTORS := [1.0, 0.85, 0.35, 0.18, 0.09]
const FOOT_CARRY_WALK_PENALTY := 4
const BRACED_TIME_FACTOR := 0.70

const POSTURE_MOVEMENT := {
	Posture.STANDING: {"move": 1.0, "turn": 1.0, "drain": 0.0},
	Posture.CROUCHING: {"move": 0.50, "turn": 0.85, "drain": 4.0},
	Posture.SITTING: {"move": 0.50, "turn": 0.75, "drain": 4.0},
	Posture.SUPINE: {"move": 0.25, "turn": 0.60, "drain": 8.0},
}
const BASE_STAMINA := 100.0
const REFERENCE_STRENGTH := 5
const RESUME_FRACTION := 0.5
const BASE_REST_RECOVERY := 3.0
const RECOVERY_PER_STRENGTH := 0.1
const SPRINT_MULTIPLIER := 1.5
const SPRINT_EXTRA_DRAIN := 8.0

@export_range(0, 10, 1) var magic_proficiency := 5
@export var speed := 64.0
@export_range(0, 10, 1) var strength := 5:
	get: return strength + build.skill(&"power") + home_rank
	set(value):
		strength = clampi(value, 0, 10)
		if is_node_ready():
			_sync_stamina_limit()
@export_range(0, 10, 1) var dexterity := 5:
	get: return dexterity + home_rank
	set(value): dexterity = clampi(value, 0, 10)
@export_range(30.0, 720.0, 5.0, "suffix:°/s") var turn_speed_degrees := 300.0
@onready var marker: Footprint = $Marker
@onready var body: Body = $BodyParts
@onready var escape := EscapeActions.new(self, body)
const Techniques := preload("res://player/techniques.gd")
@onready var techniques := Techniques.new(self)
const CORNER_STRENGTH := 2
const SCREW_STRENGTH := 3
var screw_sources: Array[Node2D] = []
var hook_sources: Array[Node2D] = []
var zipper_hook: Node2D
var corner_sources: Array[Node2D] = []
var bed: Bed
# Keep the collision exception until the player has cleared the stool on departure.
var seat: Stool
var on_stool := false
var step := MovementStep.new()
const POCKET_COST := 5
var inventory := Inventory.new()
var transfer_destination := -1
var transfer_progress := 0.0
var _transfer_source := -1
var _transfer_outgoing: Item
var _transfer_returning: Item
var windup_elapsed := 0.0
var _hop_chain_started := false
var _travel_reported := false
const HOP_TAP_WINDOW_MS := 300
const MOVE_KEYS := [&"move_west", &"move_east", &"move_north", &"move_south"]
var jump_preparation := false:
	set(value):
		jump_preparation = value
		_clear_hop_keys()
		_cancel_windup()
var _first_tap: StringName
var _first_tap_ms := 0
var _held_hop_key: StringName
var _stick_grace_left := 0.0
var _touch_axis := Vector2.ZERO
var _touch_sprint := false
var _touch_tap: StringName
var _prefer_hop := true
var _prefer_scoot := false
var reverse_mode := false
var ai_controlled := false
var _pending_posture := -1
var posture: Posture = Posture.STANDING
var crouch_pickup := {}
var posture_target := -1:
	set(value):
		posture_target = value
		if value != Posture.CROUCHING:
			crouch_pickup = {}
var posture_progress := 0.0
var exhausted := false
var _last_stamina_limit := 0.0
var stamina := BASE_STAMINA:
	set(value):
		# Movement discards subpixel energy. A timed posture can still use it on its final tick.
		var next := clampf(value, 0.0, stamina_limit)
		if posture_target < 0 and next < 0.001:
			next = 0.0
		if stamina != next:
			stamina = next
			if stamina == 0.0:
				var newly_exhausted := not exhausted
				exhausted = true
				_cancel_windup()
				if newly_exhausted:
					physical_reaction.emit(PhysicalCue.EXHAUSTED)
				stamina_depleted.emit()
			elif stamina > stamina_limit * RESUME_FRACTION:
				exhausted = false
			stamina_changed.emit()
var door_resistance: Callable
var _gripped_move: Callable
var _grip_reverse_axis := Vector2.ZERO
var _contact_offset := Vector2.ZERO
var _holding_round_knob := false
var _grip_aim_rotation := 0.0
var _drag_goal: Callable
var _mouse_swivel: Callable
var _pending_swivel := 0.0
var _drag_displacement := Vector2.ZERO
var _drag_needs_origin := false
var pointer_steering := false
var posture_just_changed := false

func _enter_tree() -> void:
	if debug_all_spells:
		build.loadout.assign(Talents.OPTIONS)
	strength = build.points.x
	dexterity = build.points.y
	magic_proficiency = build.points.z
	$BodyParts.toe_rank = build.skill(&"toes")
	if build.skill(&"contortion"): $BodyParts.slip_head_start = _initial_slip
	pleasure.maximum = Pleasure.MAXIMUM + 20 * build.skill(&"patience")
	mana_storage_capacity = Talents.mana_capacity(magic_proficiency) + 20 * build.skill(&"reserve")
	mana_refill_limit = mana_limit
	mana = mana_limit

func _ready() -> void:
	for slot in MOTOR_SLOTS:
		var channel := AudioStreamPlayer.new()
		channel.bus = preload("res://factory/audio_mix.gd").route(&"Motor")
		channel.volume_db = -9.0 if slot == &"nipples" else -14.0
		add_child(channel)
		motor_channels[slot] = channel
	if body.toe_rank:
		body.set_sensitivity(&"toes", Talents.Skills.TOE_BONUS[body.toe_rank])
	for site: StringName in Talents.SENSITIVE_SITES:
		body.set_sensitivity(site, build.sensitivity.get(site, 0))
	_last_stamina_limit = stamina_limit
	stamina = stamina_limit
	pleasure.changed.connect(_sync_stamina_limit)
	pleasure.climax.connect(_on_climax)
	inventory.can_access_pocket = can_access_pocket
	inventory.pocket_used.connect(func(): mana -= POCKET_COST)
	inventory.changed.connect(_validate_transfer)
	inventory.feet_occupancy_changed.connect(gait_changed.emit)
	inventory.thigh_load_changed.connect(body.set_thigh_load)
	body.equipment_changed.connect(_equipment_changed)
	_equipment_changed()

func _has_restraint_expression() -> bool:
	return body.restraint_count > 0 or not body.active_gear.is_empty() or body.wearing_heels

# -1 uses the unbound illustration, 0 uses the bound base, and 1–5 use its face plates.
func portrait_expression_tier() -> int:
	# Rings and eggs use the same face plates without raising the restraint floor.
	if not _has_restraint_expression() and not MOTOR_SLOTS.any(body.is_worn):
		return -1
	return _worn_expression_tier()

func _worn_expression_tier() -> int:
	if pleasure.lock_left > 0.0:
		return 5
	var by_pleasure := floori(5.0 * pleasure.value / pleasure.maximum)
	var by_count := floori(body.restraint_count / 3.0)
	return clampi(maxi(by_pleasure, by_count), 0, 4)

func voice_tier() -> int:
	if not _has_restraint_expression():
		return pleasure.voice_tier()
	return clampi(_worn_expression_tier() - 1, Pleasure.ExpressionStage.COOL, Pleasure.ExpressionStage.BREATHLESS)

func stamina_label() -> String:
	var shown := stamina_limit if is_equal_approx(stamina, stamina_limit) else floorf(stamina)
	return "%s / %s" % [String.num(shown, 1).trim_suffix(".0"), String.num(stamina_limit, 1).trim_suffix(".0")]

func _sync_stamina_limit() -> void:
	var limit := stamina_limit
	if is_equal_approx(limit, _last_stamina_limit):
		return
	_last_stamina_limit = limit
	if stamina > limit:
		stamina = limit
	else:
		if exhausted and stamina > limit * RESUME_FRACTION:
			exhausted = false
		stamina_changed.emit()

func tool_time_factor(tool: Item) -> float:
	return tool.use_time_factor

func action_time_factor(force := -1) -> float:
	return attribute_time_factor(current_strength if force < 0 else clampi(force, 0, 10))

func attribute_time_factor(attribute: int) -> float:
	var speed_factor := 1.0 + 0.04 * (attribute - REFERENCE_STRENGTH)
	return body.action_time_factor / speed_factor

func hop_distance() -> float:
	return HOP_DISTANCE * (1.0 + 0.06 * (current_strength - REFERENCE_STRENGTH)) * (0.5 if body.wearing_heels else 1.0)

func _initial_slip() -> float:
	return current_dexterity * Talents.Skills.SLIP_PER_DEX[build.skill(&"contortion")]

func _equipment_changed() -> void:
	# Equipment changes are announced after replacement, so a displaced garter
	# can release its contents even if the new binding provides the same slots.
	var lost_garter := inventory.garter != null and not body.wears_garter()
	if lost_garter:
		var removed := inventory.garter
		inventory.garter = null
		item_to_ground.emit(removed, true)
	if inventory.thigh_count():
		if lost_garter or not Body.THIGH_SITES.any(body.is_worn):
			for item in inventory.empty_thighs(): item_to_ground.emit(item, true)
		else:
			body.set_thigh_load(inventory.thigh_count())
	_sync_stamina_limit()
	for slot in MOTOR_SLOTS:
		var item := body.binding_at(slot)
		var motor := item.motor if item else null
		if motor == _active_motors.get(slot): continue
		motor_channels[slot].stop()
		if motor:
			_active_motors[slot] = motor
			motor.special_only = build.skill(&"luck") >= 1
			motor.set_overdrive(overdrive_left > 0.0)
		else: _active_motors.erase(slot)
	if casting == BOLT and body.blindfold_level > 0:
		_cast_target = null
	pleasure.gain_factor = body.pleasure_factor
	var hands := body.hand_capacity
	var feet := body.can_hold_with_toes
	var mouth := not body.is_worn(&"mouth")
	var slot := inventory.handle_slot
	if (_holding_round_knob and not _can_hold_knob(slot)) or (slot == Inventory.Slot.MOUTH and not mouth) or (slot == Inventory.Slot.FEET and not feet) or (Inventory.is_hand(slot) and (hands == 0 or not in_operation_area(slot, grip_contact(), false))):
		grip_invalidated.emit()
	for dropped in inventory.set_limits(hands, feet, mouth):
		item_to_ground.emit(dropped, false)
	inventory.apply_posture(_held_heights())
	marker.queue_redraw()
	gait_changed.emit()

func cast_chance(spell: Spell, method: Spell.Method) -> float:
	if method == Spell.Method.NONE:
		return 0.0
	var chance := spell.success_chance(method, body, pleasure.value / pleasure.maximum)
	chance = minf(1.0, chance + (0.05 * magic_proficiency if magic_proficiency >= 10 else 0.0))
	return 1.0 if chance > 0.75 and build.skill(&"luck") >= 2 else chance

func cast_seconds(spell: Spell) -> float:
	if spell == MUSCLE:
		return 0.0
	var proficiency_rate := 1.0 + 0.1 * (clampi(magic_proficiency, 0, 10) - 5)
	return maxf(0.1, spell.mana_cost * 0.1) * action_time_factor() / proficiency_rate * (0.8 if magic_proficiency >= 10 else 1.0)

func cast_windup_seconds(spell: Spell) -> float:
	return 0.0 if spell == BOLT and magic_proficiency >= 5 else cast_seconds(spell)

func casting_scene_unlock() -> bool:
	return casting != null and casting.effect == Spell.Effect.UNLOCK and _cast_slot == &""

func casting_location() -> Vector2:
	return _cast_location if casting else Vector2.INF

func casting_fixture() -> Node2D:
	return _cast_target as Node2D if casting_scene_unlock() and is_instance_valid(_cast_target) else null

# A scene lock can be freed between cast ticks; accept that value for validation here.
func _valid_cast_lock(spell: Spell, point: StringName, target: Variant) -> bool:
	if not is_instance_valid(target):
		return false
	if point != &"":
		return target == body.binding_at(point) and not body.covered_by_suit(point) and not body.covered_by_tape(point) and target.locked_at(point)
	if spell == Talents.REMOTE and target is Node2D and scene_lock_visible.is_valid() and scene_lock_visible.call(target):
		return true
	return target is Node2D and scene_lock_in_reach.is_valid() and scene_lock_in_reach.call(target)

func skill_cooldown(seconds: float) -> float:
	return seconds * (1.0 - 0.1 * build.skill(&"lucid"))

func cooldown_left(spell: Spell) -> float:
	if spell == Talents.INVISIBLE: return invisible_cooldown
	return spell_cooldowns.get(spell.resource_path, 0.0)

func _start_cooldown(key: String, seconds: float) -> void:
	spell_cooldowns[key] = skill_cooldown(seconds)
	cooldown_revision += 1

func control_left() -> float:
	return spell_cooldowns.get(CONTROL_KEY, 0.0)

func start_control_cooldown() -> void:
	_start_cooldown(CONTROL_KEY, CONTROL_COOLDOWN)

func _advance_cooldowns(delta: float) -> void:
	if spell_cooldowns.is_empty(): return
	for key: String in spell_cooldowns.keys():
		var left: float = spell_cooldowns[key] - delta
		if left <= 0.000001:
			spell_cooldowns.erase(key)
			cooldown_revision += 1
		else:
			spell_cooldowns[key] = left

func recast_block(spell: Spell) -> String:
	if spell == Talents.INVISIBLE and invisible_left > 0.0: return "正在隐身"
	if cooldown_left(spell) > 0.0: return spell.resource_name + "冷却中"
	if spell == Talents.BLADE and blade_full():
		return "魔力刃还可切割 %d 次" % magic_knife.remaining_uses if direct_blade() else "已有两把魔力小刀"
	return ""

func cast_spell(spell: Spell, point: StringName = &"", fixture: Node2D = null, held_by: StringName = &"", location := Vector2.INF) -> Spell.Result:
	if spell == UNLOCK:
		spell = unlock_spell()
	if spell == Talents.BURST and not location.is_finite():
		action_reported.emit("%s · 先选择目标位置" % spell.resource_name, &"blocked")
		return Spell.Result.NO_TARGET
	if (spell.slot_cost > 0 and spell not in build.loadout) or busy_for_spell():
		var reason := "未装备该法术" if spell.slot_cost > 0 and spell not in build.loadout else "当前动作尚未结束"
		action_reported.emit("%s · %s" % [spell.resource_name, reason], &"blocked")
		return Spell.Result.INTERRUPTED
	var blocked := recast_block(spell)
	if not blocked.is_empty():
		action_reported.emit(blocked, &"blocked")
		return Spell.Result.INTERRUPTED
	var method := spell.best_method(body)
	var target: Object = fixture if fixture else body.binding_at(point)
	var result := Spell.Result.STARTED
	if spell.effect == Spell.Effect.UNLOCK and not _valid_cast_lock(spell, point, target):
		result = Spell.Result.NO_TARGET
	elif method == Spell.Method.NONE:
		result = Spell.Result.NO_METHOD
	elif mana < spell.mana_cost:
		result = Spell.Result.NO_MANA
	else:
		voluntary_action.emit()
		mana -= spell.mana_cost
		cancel_transfer()
		casting = spell
		_cast_location = location
		_cast_slot = point
		_cast_target = null if spell == BOLT and body.blindfold_level > 0 else target
		if spell == BOLT:
			_bolt_source = held_by
			bolt_charge = 0.0
			marker.queue_redraw()
		cast_progress = 0.0
	spell_cast.emit(spell, result, method)
	if result == Spell.Result.STARTED and spell == MUSCLE:
		_advance_cast(0.0)
	if result == Spell.Result.STARTED and spell == BOLT and magic_proficiency >= 5 and held_by == &"" and casting == BOLT:
		_advance_cast(0.0)
	return result

func _finish_cast(result: Spell.Result, method: Spell.Method) -> void:
	var spell := casting
	var point := _cast_slot
	var target := _cast_target
	casting = null
	_cast_target = null
	_cast_slot = &""
	cast_progress = 0.0
	if spell == BOLT:
		if result == Spell.Result.SUCCESS:
			var direction := Vector2.UP.rotated(marker.global_rotation)
			var level := body.blindfold_level
			if level > 0:
				target = null
				if spell_rng.randf() < level * BOLT_DEVIATION_PER_LEVEL:
					direction = direction.rotated(deg_to_rad(spell_rng.randf_range(-30.0, 30.0)))
			var damage := roundi(lerpf(BOLT_MIN_DAMAGE, BOLT_MAX_DAMAGE, bolt_charge))
			bolt_fired.emit(direction, target if is_instance_valid(target) else null, bolt_charge, damage)
		_bolt_source = &""
		bolt_charge = 0.0
		marker.queue_redraw()
	if result == Spell.Result.SUCCESS:
		match spell.effect:
			Spell.Effect.MUSCLE: muscle_uses = MUSCLE_USES
			Spell.Effect.CALM: pleasure.calm()
			Spell.Effect.DECOY: decoy_cast.emit()
			Spell.Effect.INVISIBLE:
				invisible_left = INVISIBLE_SECONDS
				visibility_spell_changed.emit(true)
			Spell.Effect.BURST: burst_at.emit(_cast_location)
			Spell.Effect.BLADE: conjure_knife()
			Spell.Effect.TELEPORT:
				if not teleport_randomly.is_valid() or not teleport_randomly.call():
					mana = minf(mana_limit, mana + spell.mana_cost)
					result = Spell.Result.NO_TARGET
	if result == Spell.Result.SUCCESS and spell.effect == Spell.Effect.UNLOCK:
		var unlocked: bool = target.unlock() if point == &"" else body.unlock(point)
		if not unlocked:
			result = Spell.Result.NO_TARGET
	if result == Spell.Result.SUCCESS and spell != Talents.INVISIBLE:
		_start_cooldown(spell.resource_path, spell.cooldown)
	spell_cast.emit(spell, result, method)

func release_bolt(source: StringName) -> void:
	if casting == BOLT and _bolt_source == source:
		_bolt_source = &""
		if magic_proficiency >= 5:
			_advance_cast(0.0)

func cancel_cast() -> void:
	if casting:
		_finish_cast(Spell.Result.INTERRUPTED, Spell.Method.NONE)

func _advance_cast(delta: float) -> void:
	var method := casting.best_method(body)
	if method == Spell.Method.NONE or (casting.effect == Spell.Effect.UNLOCK and not _valid_cast_lock(casting, _cast_slot, _cast_target)):
		cancel_cast()
		return
	var seconds := cast_windup_seconds(casting)
	var quick_left := (1.0 - cast_progress) * seconds
	if seconds == 0.0:
		cast_progress = 1.0
		quick_left = 0.0
	else:
		cast_progress = minf(1.0, cast_progress + delta / seconds)
	if casting == BOLT:
		marker.queue_redraw()
	if not is_equal_approx(cast_progress, 1.0):
		return
	if casting == BOLT and _bolt_source != &"":
		bolt_charge = minf(1.0, bolt_charge + maxf(0.0, delta - quick_left) / (cast_seconds(BOLT) * BOLT_CHARGE_CASTS))
		return
	var chance := cast_chance(casting, method)
	var success := chance >= 1.0 or (chance > 0.0 and spell_rng.randf() < chance)
	_finish_cast(Spell.Result.SUCCESS if success else Spell.Result.FAILED, method)

func _can_transfer_from(source: int) -> bool:
	return (inventory.slot_enabled(source) and source != inventory.handle_slot and inventory.item_at(source) != null
			and not locked and posture_target < 0 and not (bed and bed.transferring))

func can_start_transfer(source: int) -> bool:
	return transfer_destination < 0 and _can_transfer_from(source)

# Negative excludes a destination, zero moves immediately, positive uses the impairment timer.
func _destination_grade(source: int, destination: int) -> int:
	if source == destination or destination == inventory.handle_slot or not inventory.slot_enabled(destination):
		return -1
	var involves_feet := source == Inventory.Slot.FEET or destination == Inventory.Slot.FEET
	if involves_feet:
		if Inventory.is_hand(source) or Inventory.is_hand(destination):
			if not escape.foot_in_reach(&"toes"): return -1
		elif posture != Posture.SITTING:
			return -1
	if body.arm_impairment < 2 and not body.hands_bound:
		return 0
	if involves_feet and (Inventory.is_hand(source) or Inventory.is_hand(destination)) and inventory.has_empty_slot():
		return maxi(body.arm_grade, body.leg_grade())
	return -1

func _can_handle_thigh(hand: int) -> bool:
	return (Inventory.is_hand(hand) and inventory.slot_enabled(hand) and hand != inventory.handle_slot
		and body.arm_grade <= 1 and not locked and not restraint_controls and posture_target < 0
		and transfer_destination < 0 and not (bed and bed.transferring))

func can_equip_garter() -> bool:
	var hand := inventory.selected
	var item := inventory.item_at(hand)
	return (item != null and item.is_garter and _can_handle_thigh(hand)
		and not body.is_worn(&"thigh_root") and not body.covered_for_tools(&"thigh_root"))

func equip_garter() -> bool:
	if not can_equip_garter(): return false
	inventory.garter = inventory.remove_at(inventory.selected)
	body.wear_garter()
	voluntary_action.emit()
	action_resolved.emit(true)
	return true

func can_move_thigh(source: int, destination: int) -> bool:
	var storing := Inventory.is_thigh(destination)
	if not storing and not Inventory.is_thigh(source): return false
	if not _can_handle_thigh(source if storing else destination): return false
	var site := body.thigh_storage_site()
	if not site or not escape.hand_reaches(site): return false
	var item := inventory.drag_item(source)
	var other := inventory.drag_item(destination)
	return item != null and (not other or Inventory.can_stack(other, item))

func move_thigh(source: int, destination: int) -> bool:
	if not can_move_thigh(source, destination): return false
	var storing := Inventory.is_thigh(destination)
	var hand := source if storing else destination
	inventory.move_thigh_item(hand, destination if storing else source, storing, held_height(hand))
	return true

func take_from_thigh(slot: int) -> bool:
	if not Inventory.is_thigh(slot): return false
	if Inventory.is_hand(inventory.selected) and move_thigh(slot,inventory.selected): return true
	return move_thigh(slot,Inventory.Slot.LEFT_HAND) or move_thigh(slot,Inventory.Slot.RIGHT_HAND)

func can_access_pocket(reserved_mana := 0) -> bool:
	return magic_proficiency >= 5 and mana >= POCKET_COST + reserved_mana and not locked and posture_target < 0 and transfer_destination < 0

func can_move_pocket(source: int, destination: int) -> bool:
	var count := Inventory.Slot.size()
	if not can_access_pocket():
		return false
	if mini(source, destination) < 0 or maxi(source, destination) >= count + 2 or (source >= count) == (destination >= count):
		return false
	var held := mini(source, destination)
	var from := inventory.drag_item(source)
	var target := inventory.drag_item(destination)
	return inventory.slot_enabled(held) and held != inventory.handle_slot and from != null and (not target or Inventory.can_stack(target, from))

func move_pocket(source: int, destination: int) -> bool:
	if not can_move_pocket(source, destination):
		return false
	var height := held_height(destination) if destination < Inventory.Slot.size() else 0
	var label := inventory.drag_item(source).inventory_label()
	inventory.move_pocket_item(source, destination, height)
	action_reported.emit(("收起了%s" if destination >= Inventory.Slot.size() else "取出了%s") % label, &"info")
	return true

func transfer_targets(source: int) -> int:
	if not can_start_transfer(source):
		return 0
	var targets := 0
	for slot: int in PICKUP_ORDER:
		if _destination_grade(source, slot) >= 0:
			targets |= 1 << slot
	return targets

func transfer_item(source: int, destination: int) -> bool:
	if not can_start_transfer(source):
		return false
	var grade := _destination_grade(source, destination)
	if grade < 0:
		return false
	voluntary_action.emit()
	if grade == 0:
		_commit_transfer(source, destination)
	else:
		_transfer_source = source
		transfer_destination = destination
		_transfer_outgoing = inventory.item_at(source)
		_transfer_returning = inventory.item_at(destination)
		transfer_progress = 0.0
	return true

func cancel_transfer() -> void:
	_transfer_source = -1
	transfer_destination = -1
	_transfer_outgoing = null
	_transfer_returning = null
	transfer_progress = 0.0

func _pending_transfer_grade() -> int:
	if not _can_transfer_from(_transfer_source) or inventory.item_at(_transfer_source) != _transfer_outgoing or inventory.item_at(transfer_destination) != _transfer_returning:
		return -1
	return _destination_grade(_transfer_source, transfer_destination)

func _validate_transfer() -> void:
	if transfer_destination >= 0 and _pending_transfer_grade() < 0:
		cancel_transfer()

func _advance_transfer(delta: float) -> void:
	var grade := _pending_transfer_grade()
	if grade < 0:
		cancel_transfer()
		return
	if grade > 0:
		var seconds: float = EscapeActions.TOOL_SECONDS[grade] * action_time_factor()
		transfer_progress = minf(1.0, transfer_progress + delta / seconds)
		if not is_equal_approx(transfer_progress, 1.0):
			return
	_commit_transfer(_transfer_source, transfer_destination)

func _commit_transfer(source: int, destination: int) -> void:
	cancel_transfer()
	inventory.swap_held(source, destination, held_height(source), held_height(destination))
	action_resolved.emit(true)
	action_reported.emit("你把%s换到了%s" % [inventory.item_at(destination).inventory_label(), inventory.slot_label(destination)], &"transfer")

func discard_selected() -> void:
	discard_slot(inventory.selected)

func discard_slot(slot: int) -> void:
	if locked:
		return
	var item := inventory.remove_at(slot)
	if item:
		voluntary_action.emit()
		item_to_ground.emit(item, false)
		if slot == Inventory.Slot.FEET: foot_item_placed.emit(item)
		action_resolved.emit(true)
		action_reported.emit("你放下了%s" % item.inventory_label(), &"discard")

func uses_standing_hop() -> bool:
	if posture != Posture.STANDING:
		return false
	if step.active or body.forefoot_binding_count > 0:
		return true
	return _prefer_hop and can_switch_gait()

func uses_scoot() -> bool:
	if posture == Posture.CROUCHING:
		return _prefer_scoot or body.forefoot_binding_count > 0
	return posture in [Posture.SITTING, Posture.SUPINE]

func can_switch_gait() -> bool:
	if posture == Posture.CROUCHING:
		return body.forefoot_binding_count == 0
	return posture == Posture.STANDING and (body.ankles_only or inventory.feet_occupied())

func gait_label() -> String:
	if uses_standing_hop():
		return "跳跃"
	return "挪动" if uses_scoot() else "步行"

func toggle_reverse_mode() -> void:
	if not movement_locked and not uses_standing_hop():
		reverse_mode = not reverse_mode
		reverse_mode_changed.emit()
		action_reported.emit("开始后退" if reverse_mode else "停止后退", &"info")

func toggle_gait() -> void:
	if not movement_locked and can_switch_gait():
		_cancel_windup()
		_clear_hop_keys()
		if posture == Posture.CROUCHING:
			_prefer_scoot = not _prefer_scoot
		else:
			_prefer_hop = not _prefer_hop
		gait_changed.emit()
		action_reported.emit("切换为" + gait_label(), &"info")

func has_back_support() -> bool:
	var center := marker.global_position
	var height := supported_heights([Item.Height.HIGH, Item.Height.MEDIUM, Item.Height.LOW, Item.Height.MEDIUM][posture])
	if posture in [Posture.STANDING, Posture.CROUCHING]:
		return marker.solid_in_reach(height)
	var ray := PhysicsRayQueryParameters2D.create(center, center, height, [get_rid()])
	for angle: float in [0.0, -PI/6.0, PI/6.0]:
		var direction := Vector2.DOWN.rotated(marker.global_rotation + angle)
		ray.to = center + direction * (marker.radius_toward(posture, direction) + Footprint.BACK_CONTACT_GAP)
		if not get_world_2d().direct_space_state.intersect_ray(ray).is_empty():
			return true
		# The walkable bed has no blocking layer. Its actual footprint can brace from the floor.
		if bed and not bed.on_surface and bed.surface_height_at(ray.to) == Item.Height.MEDIUM:
			return true
	return false

func direct_rise(value: Posture) -> bool:
	return strength >= 5 and posture == Posture.SUPINE and value == Posture.STANDING and not body.wearing_heels

func _requires_back_support(value: Posture) -> bool:
	return not direct_rise(value) and value == Posture.STANDING and body.fully_bound and body.arm_grade > 0

# A taut zipper can support the rise without granting the wall bonus.
func _has_rise_support(target: Posture, braced: bool) -> bool:
	return braced or (zipper_hook != null and zipper_hook.supports_rise(target))

func _heels_block_rising(target: Posture) -> bool:
	return target == Posture.STANDING and posture == Posture.SITTING and body.wearing_heels and body.fully_bound and body.arm_grade >= 2

func _posture_path(value: Posture) -> bool:
	match posture:
		Posture.STANDING: return value in [Posture.CROUCHING, Posture.SITTING]
		Posture.CROUCHING: return value in [Posture.STANDING, Posture.SITTING]
		Posture.SITTING: return value in [Posture.STANDING, Posture.SUPINE]
		Posture.SUPINE: return value == Posture.SITTING or direct_rise(value)
	return false

func can_request_posture(value: Posture) -> bool:
	if locked or not _posture_path(value) or posture_target >= 0 or (bed and bed.transferring):
		return false
	return not _heels_block_rising(value) and (not _requires_back_support(value) or _has_rise_support(value, has_back_support()))

func can_sit_on(target: Stool) -> bool:
	if posture != Posture.STANDING or step.active or zipper_hook or inventory.handle_slot >= 0:
		return false
	if not can_request_posture(Posture.SITTING) or (bed and bed.on_surface):
		return false
	var at := target.global_position
	if global_position.distance_squared_to(at) > Footprint.CONTACT_REACH ** 2 or marker.to_local(at).y < -0.0001:
		return false
	if seat and seat != target:
		return false
	return (support_allows_pose(at, marker.global_rotation, Posture.SITTING)
		and marker.fit_center(Posture.SITTING, at, marker.global_rotation, false, target.get_rid()) != Vector2.INF
		and marker.clear_path_to_seat(target))

func sit_on(target: Stool) -> void:
	pointer_steering = false
	velocity = Vector2.ZERO
	attach_seat(target, true)
	apply_fitted_posture(Posture.SITTING, target.global_position)

func attach_seat(target: Stool, sitting: bool) -> void:
	if seat != target:
		seat = target
		add_collision_exception_with(seat)
	on_stool = sitting

func sync_seat() -> void:
	if on_stool and (posture != Posture.SITTING or not global_position.is_equal_approx(seat.global_position)):
		on_stool = false
		marker.queue_redraw()
		inventory.apply_posture(_held_heights())
	if not on_stool and not seat.overlaps_body(marker):
		remove_collision_exception_with(seat)
		seat = null

func _posture_center(value: Posture, heading: float) -> Vector2:
	var at := marker.fit_center(value, global_position, heading, not zipper_hook)
	return at if at != Vector2.INF and support_allows_pose(at, heading, value) else Vector2.INF

func set_posture(value: Posture, automatic := false) -> void:
	if not can_request_posture(value):
		if value == posture or value == posture_target:
			return
		var reason := "当前动作尚未结束"
		if not locked and posture_target < 0 and not (bed and bed.transferring):
			if not _posture_path(value):
				reason = "先站起来" if value == Posture.CROUCHING else ("先坐起来" if posture == Posture.SUPINE else "先坐下")
			elif _heels_block_rising(value):
				reason = "穿着高跟鞋，站不起来"
			else:
				reason = "靠墙才能站起来"
		action_reported.emit(reason, &"blocked")
		return
	if step.active:
		_pending_posture = value
		return
	var at := _posture_center(value, marker.global_rotation)
	if at == Vector2.INF:
		action_reported.emit("空间不足，无法换姿势", &"blocked")
		return
	if not automatic and (value == Posture.SUPINE or stamina > 0.0):
		voluntary_action.emit()
	_cancel_windup()
	if value == Posture.SUPINE:
		apply_fitted_posture(value, at)
		return
	cancel_transfer()
	posture_target = value
	posture_progress = 0.0
	if stamina <= 0.0:
		_fail_posture_change()

func _advance_posture(delta: float) -> void:
	var target := posture_target as Posture
	var braced := has_back_support()
	var needs_support := _requires_back_support(target)
	if _heels_block_rising(target) or (needs_support and not _has_rise_support(target, braced)):
		_fail_posture_change()
		return
	var grade := body.leg_grade()
	var seconds := 1.0
	var rate := 1.0 + 0.5 * body.arm_grade
	if posture == Posture.SUPINE:
		grade = maxi(grade, body.arm_grade)
		seconds = 1.6
		rate = 1.5
	elif target == Posture.STANDING:
		seconds = 2.0
		rate = 2.5 + body.arm_grade
	if posture == Posture.CROUCHING or target == Posture.CROUCHING:
		seconds *= 0.5
	if direct_rise(target):
		rate = 1.5 + body.leg_grade()
		grade = body.leg_grade()
	seconds *= action_time_factor() * (1.0 + 0.4 * grade) * (1.0 - 0.006 * (REFERENCE_STRENGTH + current_dexterity))
	if body.wearing_heels:
		seconds *= 2.0
	if prayer_bound:
		seconds *= Body.Upper.PRAYER_POSTURE_FACTOR
	if braced and not needs_support:
		seconds *= BRACED_TIME_FACTOR
	var remaining := (1.0 - posture_progress) * seconds
	var used := minf(delta, remaining)
	var cost := used * rate
	var budget := stamina_budget()
	var funded := budget + 0.000001 >= cost
	var completes := remaining <= used + 0.000001
	var left := budget - cost
	spend_stamina(budget if completes and left <= 0.000001 else cost)
	if locked:
		return
	if not funded or (stamina == 0.0 and not completes):
		_fail_posture_change()
	elif completes:
		var at := _posture_center(target, marker.global_rotation)
		if at == Vector2.INF:
			_fail_posture_change()
		else:
			var request := crouch_pickup
			var rising := posture == Posture.CROUCHING and target == Posture.STANDING
			apply_fitted_posture(target, at)
			if rising and posture == Posture.STANDING:
				if braced or has_back_support():
					balance.clear()
				elif _add_fall_gain():
					_interrupt_movement()
			elif target == Posture.CROUCHING and not request.is_empty():
				crouch_pickup_ready.emit(request)
				if request.item and not locked and posture == Posture.CROUCHING:
					set_posture(Posture.STANDING, true)
	else:
		posture_progress += used / seconds

func _fail_posture_change() -> void:
	var message := "没能站起来" if posture_target == Posture.STANDING else "没能坐起来"
	action_reported.emit("没能蹲下" if posture_target == Posture.CROUCHING else message, &"blocked")
	var fall := posture in [Posture.SITTING, Posture.CROUCHING] and posture_target == Posture.STANDING
	posture_target = -1
	posture_progress = 0.0
	if not fall:
		return
	_land_fall(Posture.SUPINE, true)

func landing_pose(pose: Posture) -> Transform2D:
	# In a narrow passage the fallen body can settle along the obstacle.
	for offset: float in [0.0, PI/8, -PI/8, PI/4, -PI/4, 3*PI/8, -3*PI/8, PI/2]:
		var heading := marker.global_rotation + offset
		var at := _posture_center(pose, heading)
		if at != Vector2.INF:
			return Transform2D(heading, at)
	return Transform2D(0.0, Vector2.INF)

func _fit_landing(pose: Posture) -> void:
	var landing := landing_pose(pose)
	if landing.origin != Vector2.INF:
		marker.global_rotation = landing.get_rotation()
		apply_fitted_posture(pose, landing.origin)

func apply_fitted_posture(value: Posture, at: Vector2) -> void:
	_travel_reported = false
	if value != posture:
		if value in [Posture.SITTING, Posture.SUPINE]:
			balance.clear_accumulation()
		_clear_hop_keys()
		cancel_transfer()
	posture_target = -1
	posture_progress = 0.0
	_cancel_windup()
	global_position = at
	posture = value
	marker.use_pose(posture)
	if seat: sync_seat()
	posture_just_changed = true
	inventory.apply_posture(_held_heights())
	posture_changed.emit(value)
	gait_changed.emit()
	if zipper_hook: zipper_hook.posture_settled()

func in_operation_area(slot: Inventory.Slot, point: Vector2, on_support_surface: bool, hand_contact := Vector2.INF) -> bool:
	var profile: StringName = INVENTORY_PROFILES[Inventory.PART_BY_SLOT[slot]]
	if profile == &"hand" and hand_contact != Vector2.INF:
		point = hand_contact
	return _profile_contacts(profile, point, Contact.HIGH | Contact.MID | Contact.LOW, on_support_surface)

func environment_contact(part: StringName, point: Vector2, target_height: int, on_support := false) -> bool:
	if global_position.distance_squared_to(point) > Footprint.CONTACT_REACH * Footprint.CONTACT_REACH:
		return false
	if part == &"":
		for profile: StringName in Contact.PROFILES:
			if _profile_contacts(profile, point, target_height, on_support):
				return true
		return false
	if body.covered_for_tools(part):
		return false
	if part == &"armbinder":
		for profile: StringName in SLEEVE_PROFILES:
			if _profile_contacts(profile, point, target_height, on_support):
				return true
		return false
	var item := body.binding_at(part)
	if item and item.gear:
		for covered in item.gear.covered:
			if _part_contacts(covered, point, target_height, on_support):
				return true
		return false
	return _part_contacts(part, point, target_height, on_support)

func _part_contacts(part: StringName, point: Vector2, target_height: int, on_support: bool) -> bool:
	return _profile_contacts(body.contact_profile(part), point, target_height, on_support)

func _profile_contacts(profile: StringName, point: Vector2, target_height: int, on_support: bool) -> bool:
	if profile == &"":
		return false
	# Match height and direction on the same limb, especially for seated low targets.
	if profile == &"hand":
		var sources := Contact.hand_sources(posture, body.upper_back_method)
		if not sources.is_empty():
			if global_position.distance_squared_to(point) > Footprint.CONTACT_REACH ** 2: return false
			for source: StringName in sources:
				if _profile_contacts(source, point, target_height, on_support): return true
			return false
	var common_height := _contact_heights(profile) & target_height
	if on_support:
		common_height &= support_height()
	if common_height == 0:
		return false
	return _in_contact_area(profile, point, on_support)

func has_sharp_corner(part: StringName = &"") -> bool:
	if body.covered_for_tools(part):
		return false
	for source in corner_sources:
		if source.supports_part(self, part):
			return true
	return false

func has_protruding_screw(part: StringName = &"") -> bool:
	if body.covered_for_tools(part):
		return false
	for source in screw_sources:
		if source.screw_contacts(self, part):
			return true
	return false

func environment_strength(corner: bool, screw: bool) -> int:
	return (CORNER_STRENGTH if corner else 0) + (SCREW_STRENGTH if screw else 0)

func dexterity_at(part: StringName) -> int:
	if not escape.hand_assists(part): return current_dexterity
	return maxi(0, dexterity * 2 + focus_dexterity + (2 if muscle_active else 0) - pleasure.penalty())

func personal_strength_at(part: StringName, pending := false) -> int:
	var base := strength * (2 if escape.hand_assists(part) else 1)
	var muscle := muscle_active or (pending and muscle_uses > 0)
	return maxi(0, base + focus_strength + (2 if muscle else 0) - pleasure.penalty())

func strength_at(part: StringName) -> int:
	return personal_strength_at(part) + environment_strength(has_sharp_corner(part), has_protruding_screw(part))

func struggle_strength_at(part: StringName) -> int:
	return personal_strength_at(part, true) + environment_strength(has_sharp_corner(part), has_protruding_screw(part))

func support_height() -> int:
	return Item.Height.MEDIUM if bed and bed.on_surface else Item.Height.LOW

func support_height_at(point: Vector2) -> int:
	return bed.surface_height_at(point) if bed else Item.Height.LOW

func support_allows_pose(at: Vector2, heading: float, pose: Posture) -> bool:
	return not bed or bed.stays_on_side(at, heading, pose, bed.on_surface)

func _in_contact_area(profile: StringName, point: Vector2, on_ground: bool) -> bool:
	var offset := marker.to_local(point)
	if profile == &"hand" and not offset.is_zero_approx():
		var rim := marker.radius_toward(posture, point - global_position)
		var reach: float = rim + HAND_EXTENSION[body.arm_grade]
		var distance := offset.length()
		if distance > reach and not is_equal_approx(distance, reach):
			return false
		if absf(Vector2.DOWN.angle_to(offset)) > HAND_HALF_ANGLE[body.arm_grade] + 0.00001:
			return false
	return Contact.in_area(profile, posture, offset, on_ground, body.upper_back_method)

# Preview only. Height checks for actual transfers still use the current posture.
func can_crouch_pickup(slot: int, height: int) -> bool:
	return (posture == Posture.STANDING and height == Item.Height.LOW and body.arm_grade == 0
		and Inventory.is_hand(slot) and Inventory.is_hand(inventory.selected) and inventory.handle_slot < 0
		and not step.active and support_height() == Item.Height.LOW)

func crouch_receiving_slot(item: Item, height: int, point: Vector2) -> int:
	var selected := inventory.selected
	if not can_crouch_pickup(selected, height) or not in_operation_area(selected, point, false):
		return -1
	if inventory.can_receive(selected, item):
		return selected
	var other := Inventory.Slot.RIGHT_HAND if selected == Inventory.Slot.LEFT_HAND else Inventory.Slot.LEFT_HAND
	return other if inventory.can_receive(other,item) else -1

func begin_crouch_interaction(target: Node2D, item: Item, slot: int, source := &"") -> bool:
	if posture_target >= 0 or (item and not inventory.can_receive(slot,item)):
		return false
	set_posture(Posture.CROUCHING, true)
	if posture_target != Posture.CROUCHING:
		return false
	crouch_pickup = {"target":target, "item":item, "slot":slot, "selected":inventory.selected, "source":source}
	return true

func pickup_slot(item: Item, point: Vector2, on_support_surface := false, hand_contact := Vector2.INF) -> int:
	var crouched_slot := crouch_receiving_slot(item, item.height, hand_contact if hand_contact != Vector2.INF else point)
	if crouched_slot >= 0:
		return crouched_slot
	var existing := inventory.stack_slot(item)
	if existing >= 0 and existing < Inventory.Slot.size() and _can_pickup(existing,item,point,on_support_surface,hand_contact):
		return existing
	if _can_pickup(inventory.selected, item, point, on_support_surface, hand_contact):
		return inventory.selected
	var relocation := -1
	for slot: Inventory.Slot in PICKUP_ORDER:
		if slot == inventory.selected or not _can_pickup(slot, item, point, on_support_surface, hand_contact):
			continue
		if inventory.has_room(slot):
			return slot
		if relocation < 0:
			relocation = slot
	return relocation

func _held_heights() -> Array:
	var heights: Array[int] = []
	for profile: StringName in INVENTORY_PROFILES:
		heights.append(_contact_heights(profile))
	return heights

func part_heights(part: StringName) -> int:
	if part == &"armbinder":
		var heights := 0
		for profile: StringName in SLEEVE_PROFILES:
			heights |= _contact_heights(profile)
		return heights
	var profile := body.contact_profile(part)
	return _contact_heights(profile) if profile != &"" else 0

func _contact_heights(profile: StringName, pose: Posture = posture) -> int:
	if on_stool and pose == Posture.SITTING:
		var standing := Contact.heights(profile, Posture.STANDING, body.arm_grade, body.upper_back_method)
		return Contact.MID if standing == Contact.HIGH else standing & ~Contact.HIGH
	return supported_heights(Contact.heights(profile, pose, body.arm_grade, body.upper_back_method))

func supported_heights(heights: int) -> int:
	if support_height() == Item.Height.MEDIUM:
		return ((heights & (Item.Height.LOW | Item.Height.MEDIUM)) << 1) | (heights & Item.Height.HIGH)
	return heights

func held_height(slot: Inventory.Slot) -> int:
	return _contact_heights(INVENTORY_PROFILES[Inventory.PART_BY_SLOT[slot]])

func _can_pickup(slot: Inventory.Slot, item: Item, point: Vector2, on_support_surface: bool, hand_contact: Vector2) -> bool:
	if not inventory.can_receive(slot,item) and not inventory.moves_to_side(slot):
		return false
	return reaches_item(slot, item, point, on_support_surface, hand_contact)

func reaches_item(slot: Inventory.Slot, item: Item, point: Vector2, resting: bool, hand_contact := Vector2.INF) -> bool:
	return reaches_height(slot, item.height, point, resting, hand_contact)

func reaches_height(slot: Inventory.Slot, height: int, point: Vector2, resting := false, hand_contact := Vector2.INF) -> bool:
	var same_support := resting and support_height_at(point) == support_height()
	var profile: StringName = INVENTORY_PROFILES[Inventory.PART_BY_SLOT[slot]]
	if profile == &"hand" and hand_contact != Vector2.INF:
		point = hand_contact
	return _profile_contacts(profile, point, height, same_support)

func _can_hold_knob(slot: int) -> bool:
	if Inventory.is_hand(slot):
		return body.palm_finger_count == 0
	return slot == Inventory.Slot.FEET and body.can_hold_with_toes

func grip_slot(handle := Vector2.INF, round_knob := false, height := Item.Height.MEDIUM) -> int:
	if zipper_hook: return -1
	if inventory.handle_slot >= 0:
		return inventory.handle_slot
	if handle == Vector2.INF:
		return -1
	var mouth := Inventory.Slot.MOUTH
	var can_bite := not round_knob and inventory.can_hold_handle(mouth) and (held_height(mouth) & height) != 0 and in_operation_area(mouth, handle, false)
	if inventory.selected == mouth and can_bite:
		return mouth
	if posture == Posture.SUPINE and (held_height(Inventory.Slot.FEET) & height) != 0 and inventory.can_hold_handle(Inventory.Slot.FEET) and in_operation_area(Inventory.Slot.FEET, handle, false):
		return Inventory.Slot.FEET
	if (on_stool or posture in [Posture.STANDING, Posture.CROUCHING] or height == Item.Height.LOW or not Contact.hand_sources(posture, body.upper_back_method).is_empty()) and (not round_knob or _can_hold_knob(Inventory.Slot.LEFT_HAND)):
		if Inventory.is_hand(inventory.selected) and inventory.can_hold_handle(inventory.selected) and reaches_height(inventory.selected, height, handle):
			return inventory.selected
		for slot in [Inventory.Slot.LEFT_HAND, Inventory.Slot.RIGHT_HAND]:
			if inventory.can_hold_handle(slot) and reaches_height(slot, height, handle):
				return slot
	return mouth if can_bite else -1

func difficult_interaction(slot: Inventory.Slot) -> bool:
	return slot == Inventory.Slot.FEET and (body.leg_impairment >= 2 or body.is_worn(&"ankle"))

func begin_grip(handle: Vector2, pull: Callable, round_knob := false, reverse_axis := Vector2.ZERO) -> void:
	_grip_reverse_axis = reverse_axis
	_holding_round_knob = round_knob
	var offset := handle - global_position
	if posture == Posture.SUPINE:
		marker.global_rotation = offset.angle() - PI * 0.5
		marker.force_update_transform()
	_contact_offset = offset.rotated(-marker.global_rotation)
	_grip_aim_rotation = marker.rotation
	_gripped_move = pull
	pointer_steering = false
	queue_redraw()

func end_grip() -> void:
	_holding_round_knob = false
	_gripped_move = Callable()
	_grip_reverse_axis = Vector2.ZERO
	inventory.release_handle()
	_end_handle_drag()
	queue_redraw()

func _end_handle_drag() -> void:
	_drag_goal = Callable()
	_mouse_swivel = Callable()
	_pending_swivel = 0.0
	pointer_steering = false

# Both live and restored grips bind the panel's pull method directly.
func grip_owner() -> Object:
	return _gripped_move.get_object() if _gripped_move.is_valid() else null

func grip_contact() -> Vector2:
	return global_position + _contact_offset.rotated(marker.global_rotation)

func _pivot_grip(turn: float) -> void:
	# Sweep the body around the same local contact point on the handle.
	var anchor := grip_contact()
	while absf(turn) > 0.00001:
		var arc := clampf(turn, -Footprint.TURN_STEP, Footprint.TURN_STEP)
		var heading := marker.global_rotation + arc
		var center := anchor - _contact_offset.rotated(heading)
		if not support_allows_pose(center, heading, posture) or test_move(global_transform, center - global_position, null, 0.001) or marker.fit_center(posture, center, heading, false) == Vector2.INF:
			break
		global_position = center
		marker.global_rotation = heading
		force_update_transform()
		marker.force_update_transform()
		turn -= arc
	queue_redraw()

func _draw() -> void:
	if zipper_hook:
		var pin := to_local(zipper_hook.global_position)
		var tension: float = zipper_hook.tension()
		var tint := Color("#88ddcf").lerp(Color("#ffbb62"), tension)
		draw_line(Vector2.ZERO, pin, Color("#182330"), 1.8, true)
		draw_line(Vector2.ZERO, pin, tint, 0.8, true)
		draw_circle(pin, 2.2, Color("#182330"), true, -1, true)
		draw_arc(pin, 2.2, -PI/2, -PI/2 + TAU * maxf(0.08, tension), 24, tint, 0.9, true)
	if not _gripped_move.is_valid():
		return
	var tip := to_local(grip_contact())
	var rim := 9.0 if posture == Posture.SUPINE else 6.4
	var base := tip.limit_length(rim)
	draw_line(base, tip, Color("#263a32"), 1.5, true)
	draw_circle(tip, 1.7, Color("#263a32"), true, -1, true)
	draw_circle(tip, 0.9, Color("#f3d193"), true, -1, true)

func perform_motion(motion: Vector2, allow_slide := false) -> bool:
	if bed and bed.transferring:
		return true
	if _gripped_move.is_valid():
		var start := global_position
		_gripped_move.call(motion)
		if start.is_equal_approx(global_position) and not _pointer_moves_player():
			# Pulling against a stop must not swivel a side-on grip around the handle.
			if not _grip_reverse_axis.is_zero_approx() and motion.normalized().is_equal_approx(_grip_reverse_axis):
				return true
			var radial := global_position - grip_contact()
			if radial.length_squared() > 0.00001:
				_pivot_grip(radial.cross(motion) / radial.length_squared())
		return start.distance_squared_to(global_position) < 0.00000001
	motion_requested.emit(motion)
	var origin := global_position
	var blocked := move_and_slide() if allow_slide else move_and_collide(motion) != null
	if seat: sync_seat()
	if bed and origin != global_position:
		var allowed := bed.constrain_travel(self, origin, global_position)
		if allowed != global_position or bed.transferring:
			global_position = allowed
			_pending_posture = -1
			_cancel_windup()
			return true
	return blocked

func begin_handle_drag(destination: Callable, initial_displacement := Vector2.ZERO, swivel := Callable()) -> void:
	_drag_goal = destination
	_mouse_swivel = swivel
	_pending_swivel = float(swivel.call(initial_displacement)) if swivel.is_valid() else 0.0
	_drag_needs_origin = false
	_drag_displacement = initial_displacement
	pointer_steering = initial_displacement.length_squared() >= 1.0

func _pointer_moves_player() -> bool:
	return pointer_steering and (Input.is_action_pressed("move_to_pointer") or (_gripped_move.is_valid() and _drag_goal.is_valid()))

func _pointer_destination() -> Vector2:
	if _drag_goal.is_valid():
		return _drag_goal.call(_drag_displacement)
	return get_global_mouse_position()

func door_motion_factor(motion: Vector2) -> float:
	return door_resistance.call(motion) if door_resistance.is_valid() else 1.0

func _input(event: InputEvent) -> void:
	# Release held movement inputs even during a fall.
	if event is InputEventMouseMotion and not preload("res://factory/playfield.gd").rect(get_viewport_rect().size).has_point(event.position):
		pointer_steering = false
		return
	if event is InputEventKey:
		for action: StringName in MOVE_KEYS:
			if event.is_action(action):
				if not event.echo:
					_update_hop_key(action, event.pressed)
				if uses_standing_hop() and not movement_locked:
					get_viewport().set_input_as_handled()
				return
	elif event is InputEventMouseButton and event.device == InputEvent.DEVICE_ID_EMULATION and event.button_index == MOUSE_BUTTON_LEFT and not event.pressed and _drag_goal.is_valid():
		# Lift ends the direct drag, not the grip. Later touches belong to the virtual stick.
		_end_handle_drag()
	elif event.is_action("move_to_pointer") and not _drag_goal.is_valid():
		pointer_steering = false
		if event.is_action_released("move_to_pointer"):
			_end_hops_if_input_released()
	elif event is InputEventMouseMotion and _drag_goal.is_valid() and not movement_locked:
		if _drag_needs_origin:
			_drag_goal.call(Vector2.ZERO, true)
			_drag_displacement = Vector2.ZERO
			_pending_swivel = 0.0
			_drag_needs_origin = false
		var inverse := get_canvas_transform().affine_inverse()
		var motion: Vector2 = inverse * event.relative - inverse.origin
		_drag_displacement += motion
		if _mouse_swivel.is_valid():
			_pending_swivel += float(_mouse_swivel.call(motion))
		if _drag_displacement.length_squared() >= 1.0:
			pointer_steering = true

func _update_hop_key(action: StringName, pressed: bool) -> void:
	if not pressed:
		if action == _held_hop_key:
			_held_hop_key = &""
		_end_hops_if_input_released()
		return
	if not jump_preparation or not uses_standing_hop() or movement_locked or posture_target >= 0:
		return
	var now := Time.get_ticks_msec()
	if _first_tap == action and now - _first_tap_ms <= HOP_TAP_WINDOW_MS:
		_held_hop_key = action
		_first_tap = &""
	else:
		_first_tap = action
		_first_tap_ms = now

func _clear_hop_keys() -> void:
	_first_tap = &""
	_held_hop_key = &""

func set_touch_axis(axis: Vector2, sprinting: bool) -> void:
	_touch_sprint = sprinting
	if axis.is_zero_approx():
		if _held_hop_key == _touch_tap: _held_hop_key = &""
		_touch_tap = &""
		_touch_axis = Vector2.ZERO
		return
	if _touch_axis.is_zero_approx() and jump_preparation and uses_standing_hop():
		if absf(axis.x) > absf(axis.y):
			_touch_tap = &"move_west" if axis.x < 0 else &"move_east"
		else:
			_touch_tap = &"move_north" if axis.y < 0 else &"move_south"
		_update_hop_key(_touch_tap, true)
	_touch_axis = axis

func movement_stick() -> Vector2:
	if ai_controlled:
		return _touch_axis
	if not _touch_axis.is_zero_approx():
		if jump_preparation and uses_standing_hop() and (_touch_tap == &"" or _held_hop_key != _touch_tap):
			return Vector2.ZERO
		return _touch_axis
	return Input.get_vector("stick_west", "stick_east", "stick_north", "stick_south")

func _keyboard_hop_requested(keys: Vector2) -> bool:
	return not keys.is_zero_approx() and (not jump_preparation or (_held_hop_key != &"" and Input.is_action_pressed(_held_hop_key)))

func _end_hops_if_input_released() -> void:
	var keys := Vector2.ZERO if ai_controlled else Input.get_vector("move_west", "move_east", "move_north", "move_south")
	if _keyboard_hop_requested(keys) or _pointer_moves_player():
		return
	if movement_stick().is_zero_approx():
		_cancel_windup()

func _notification(what: int) -> void:
	if menu_paused:
		if what == NOTIFICATION_PAUSED:
			_release_controls()
		elif what == NOTIFICATION_UNPAUSED:
			menu_paused = false
			# Releases may have gone to the menu. Resolve the shot on the next game tick.
			if _bolt_source != &"cast_bolt" or not Input.is_action_pressed("cast_bolt"):
				_bolt_source = &""
	elif what == NOTIFICATION_PAUSED or what == NOTIFICATION_APPLICATION_FOCUS_OUT:
		_clear_field_input()

func set_restraint_controls(active: bool) -> void:
	restraint_controls = active
	restraint_moving = false
	set_process_input(not active)
	if active:
		velocity = Vector2.ZERO
		_clear_field_input()

func _clear_field_input() -> void:
	if casting == BOLT:
		cancel_cast()
	_release_controls()
	_cancel_windup()
	cancel_transfer()
	posture_target = -1
	posture_progress = 0.0
	_pending_posture = -1
	if bed:
		bed.cancel_transfer(self)

func _release_controls() -> void:
	if techniques:
		techniques.cancel_input()
	pointer_steering = false
	_drag_needs_origin = true
	_clear_hop_keys()

func _cancel_windup() -> void:
	_hop_chain_started = false
	_stick_grace_left = 0.0
	if windup_elapsed > 0.0:
		windup_elapsed = 0.0
		marker.queue_redraw()

func _requested_velocity(move_speed: float, delta: float, keys: Vector2, stick: Vector2) -> Vector2:
	if _pointer_moves_player():
		var to_pointer := _pointer_destination() - global_position
		return (to_pointer / delta).limit_length(move_speed) if to_pointer.length_squared() > 4.0 else Vector2.ZERO
	return (keys if not keys.is_zero_approx() else stick) * move_speed

func base_move_speed() -> float:
	return speed * (1.2 if dexterity >= 10 else 1.0) * (1.0 + 0.05 * build.skill(&"swift"))

func movement_speed(walking: bool, posture_speed: float) -> float:
	var penalty := body.movement_penalty(walking)
	if walking and inventory.feet_occupied():
		penalty = maxi(penalty, FOOT_CARRY_WALK_PENALTY)
	return posture_speed * SPEED_FACTORS[penalty] * (0.5 if pleasure.after_left > 0.0 else 1.0)

func tethered_motion(delta: float) -> Vector2:
	if restraint_controls or pleasure.lock_left > 0.0 or vibration_pause_left > 0.0:
		return Vector2.ZERO
	var keys := Vector2.ZERO if ai_controlled else Input.get_vector("move_west", "move_east", "move_north", "move_south")
	var stick := movement_stick()
	var pace: float = base_move_speed() * POSTURE_MOVEMENT[posture].move * SPEED_FACTORS[body.movement_penalty(false)]
	return _requested_velocity(pace, delta, keys, stick) * delta

func fall_baseline() -> float:
	return 0.0 if dexterity >= 10 else pleasure.value

func fall_limit() -> float:
	return FallBalance.limit(pleasure.maximum, current_dexterity, dexterity >= 10)

func in_jump() -> bool:
	return posture == Posture.STANDING and (step.active or (_hop_chain_started and step.cooldown > 0.0) or windup_elapsed > 0.0)

func answer_balance(key: int) -> void:
	if qte_input_left > 0.0: return
	match balance.press(key):
		FallBalance.Result.SAVED:
			action_resolved.emit(true)
			physical_reaction.emit(PhysicalCue.STEADIED)
		FallBalance.Result.FALLEN:
			action_resolved.emit(false)
			_lose_balance()

func _lose_balance() -> void:
	_land_fall(Posture.SUPINE if posture != Posture.STANDING or body.leg_grade() >= 2 else Posture.SITTING, true)

func _physics_process(delta: float) -> void:
	if seat: sync_seat()
	sync_skill_room()
	advance_condition(delta, true)
	posture_just_changed = false

# Paused panels tick conditions and casts without polling world controls.
func advance_condition(delta: float, with_controls := false) -> bool:
	_advance_cooldowns(delta)
	if invisible_left > 0.0:
		invisible_left -= delta
		if invisible_left <= 0.000001:
			# Carry only the portion of this tick after visibility returns.
			invisible_cooldown = maxf(0.0, skill_cooldown(Talents.INVISIBLE.cooldown) + minf(invisible_left, 0.0))
			invisible_left = 0.0
			visibility_spell_changed.emit(false)
	elif invisible_cooldown > 0.0:
		invisible_cooldown = maxf(0.0, invisible_cooldown - delta)
		if is_zero_approx(invisible_cooldown):
			invisible_cooldown = 0.0
	_refill_mana(delta)
	# Count down before motor events so the triggering tick cannot poll held movement.
	vibration_pause_left = maxf(0.0, vibration_pause_left - delta)
	if is_zero_approx(vibration_pause_left): vibration_pause_left = 0.0
	var was_locked := locked
	var could_move := not movement_locked
	if being_escorted and with_controls:
		recover_stamina(delta)
	pleasure.advance(delta, body.restraint_count, body.decay_factor())
	_advance_vibration(delta)
	if bounce_left > 0.0:
		bounce_left = maxf(0.0, bounce_left - delta)
		marker.queue_redraw()
	if (balance.added > 0.0 or balance.extra_letters > 0 or balance.checking()) and has_back_support():
		balance.clear()
	elif balance.remaining > 0.0:
		balance.remaining = maxf(0.0, balance.remaining - delta)
		if balance.remaining <= 0.000001:
			action_resolved.emit(false)
			_lose_balance()
	elif not balance.checking():
		balance.rest(delta, in_jump() and windup_elapsed <= 0.0, fall_limit())
	body.stimulate(delta, 0.0, pleasure.gain)
	if with_controls:
		techniques.advance(delta, not was_locked and not restraint_controls)
		if not restraint_controls and transfer_destination >= 0:
			_advance_transfer(delta)
		if could_move and not movement_locked:
			if not restraint_controls:
				_update_motion(delta)
			elif not escape.target and not restraint_moving:
				_rest(delta)
	# Resolve the shot after steering and any interruption caused by movement.
	if casting:
		_advance_cast(delta)
	return not was_locked and not locked

func set_mana_refill_limit(value: float) -> void:
	var next := clampf(roundf(value), 0.0, mana_limit)
	if next != mana_refill_limit:
		mana_refill_limit = next
		mana_storage_changed.emit()

func mana_gain_factor() -> float:
	return 1.2 if build.skill(&"affinity") >= 3 else 1.0

func recover_mana(amount: float) -> float:
	var accepted := clampf(amount * mana_gain_factor(), 0.0, mana_room)
	var direct := minf(accepted, mana_limit - mana)
	var overflow := accepted - direct
	mana += direct
	if overflow > 0.0:
		mana_stored += overflow
		mana_storage_changed.emit()
	return accepted

func _refill_mana(delta: float) -> void:
	mana_clock += delta
	if mana_clock >= 5.0:
		recover_mana(floorf(mana_clock / 5.0) * 0.5 * magic_proficiency)
		mana_clock = fmod(mana_clock, 5.0)
	var transfer := minf(minf(mana_stored, mana_refill_limit - mana), RESERVE_REFILL_RATE * delta)
	if transfer > 0.0:
		mana_stored -= transfer
		mana += transfer
		mana_storage_changed.emit()

func stamina_budget(available: float = stamina) -> float:
	return available / body.stamina_cost_factor

func spend_stamina(cost: float) -> float:
	var paid := minf(stamina, maxf(0.0, cost) * body.stamina_cost_factor)
	if paid > 0.0:
		stamina -= paid
		body.stimulate(0.0, paid, pleasure.gain)
	return paid

func has_motors() -> bool:
	return not _active_motors.is_empty()

func in_combat_drive() -> bool:
	for slot: StringName in _active_motors:
		if _active_motors[slot].combat_tier >= 0: return true
	return false

func end_combat_drive() -> void:
	for slot: StringName in _active_motors:
		var motor := _active_motors[slot]
		if motor.combat_tier >= 0:
			motor.end_combat()
			if not motor.overdrive: motor_channels[slot].stop()

func try_raise_motors(rng: RandomNumberGenerator) -> bool:
	var raised := false
	for slot: StringName in _active_motors:
		var motor := _active_motors[slot]
		if not motor.can_raise: continue
		# One roll per attack, regardless of the number of devices.
		if not raised and rng.randf() >= 0.25: return false
		motor.raise_in_combat()
		raised = true
	return raised

func recharge_motors() -> void:
	for motor: Body.Binding.Motor in _active_motors.values():
		motor.charge = motor.capacity

func start_overdrive(seconds := OVERDRIVE_SECONDS) -> void:
	overdrive_left = maxf(overdrive_left, seconds)
	recharge_motors()
	for motor: Body.Binding.Motor in _active_motors.values():
		motor.set_overdrive(true)

func _advance_vibration(delta: float) -> void:
	# Lockpicking borrows this clock while the world is paused.
	qte_interrupt_left = maxf(0.0, qte_interrupt_left - delta)
	qte_input_left = maxf(0.0, qte_input_left - delta)
	if overdrive_left > 0.0:
		var boosted := minf(overdrive_left, delta)
		_advance_motors(boosted)
		overdrive_left -= boosted
		delta -= boosted
		if overdrive_left <= 0.000001:
			overdrive_left = 0.0
			for slot: StringName in _active_motors:
				_active_motors[slot].set_overdrive(false)
				motor_channels[slot].stop()
	if delta > 0: _advance_motors(delta)

func _advance_motors(delta: float) -> void:
	for slot: StringName in _active_motors:
		var motor := _active_motors[slot]
		var channel := motor_channels[slot]
		var previous := motor.clip
		var charge_before := motor.charge
		motor.advance(delta, _vibration_pulse.bind(slot), _motor_started.bind(motor))
		if charge_before > motor.charge and build.skill(&"current"):
			recover_mana((charge_before - motor.charge) * Talents.Skills.CONVERSION[build.skill(&"current")])
		if motor.clip < 0:
			if channel.playing: channel.stop()
		elif previous != motor.clip or motor.clip_time < delta * 1000.0 or not channel.playing:
			channel.stream = motor.Library.CLIPS[motor.clip][0]
			channel.play(motor.clip_time / 1000.0)

func apply_remote(rare: bool, rng: RandomNumberGenerator) -> bool:
	if overdrive_left > 0.0 and has_motors():
		action_reported.emit("无限火力期间无法遥控", &"blocked")
		return false
	var targets := _active_motors.keys().filter(func(slot): return _active_motors[slot].charge > 0.0)
	if targets.is_empty():
		action_reported.emit("震动装备电量耗尽" if has_motors() else "没有可控制的装备", &"blocked")
		return false
	# A single press sends one command. Standby still counts as powered on.
	var restart := targets.all(func(slot): return _active_motors[slot].switched_off)
	var shutdown := not restart and (rare or rng.randi_range(0, 99) < 10)
	var raised := false
	for slot: StringName in targets:
		var motor := _active_motors[slot]
		if motor.switched_off and not restart: continue
		var before := motor.drive_tier
		motor.respond_to_remote(shutdown)
		if motor.clip < 0: motor_channels[slot].stop()
		raised = raised or motor.drive_tier > before
	var message := "震动频率已提高" if raised else "已是最高档"
	if restart: message = "震动已开启"
	elif shutdown: message = "震动已关闭"
	action_reported.emit(message, &"info")
	return true

func _motor_started(motor: Body.Binding.Motor) -> void:
	vibration_started.emit()
	if pleasure.lock_left > 0: return
	if _in_qte():
		interrupt_qte()
		return
	if motor.start_interrupt_cd > 0: return
	motor.start_interrupt_cd = motor.START_CD
	_pause_for_vibration()

func _vibration_pulse(band: int, slot: StringName) -> void:
	var item := body.binding_at(slot)
	if not item or not item.motor: return
	var motor := item.motor
	var base := motor.RING_BASE if slot == &"nipples" else motor.EGG_BASE
	pleasure.gain(body.vibration_gain(band * base, slot))
	if band != 3 or pleasure.lock_left > 0: return
	var in_qte := _in_qte()
	if (qte_interrupt_left if in_qte else motor.pulse_interrupt_cd) > 0.0: return
	var chance := motor.interruption_chance(pleasure.value)
	if chance > 0 and motor.rng.randf() < chance:
		if in_qte:
			interrupt_qte()
			return
		motor.pulse_interrupt_cd = motor.HIGH_CD
		_pause_for_vibration()

func _in_qte() -> bool:
	return escape.balance != null or escape.slip_round != null or balance.checking() or external_qte_release.is_valid()

func interrupt_qte() -> void:
	if qte_interrupt_left > 0.0 or pleasure.lock_left > 0.0: return
	if escape.balance or escape.slip_round:
		if not escape.release_qte_input(): return
	elif balance.checking():
		if balance.remaining <= 0.0: return
		qte_input_left = VIBRATION_PAUSE_SECONDS
	elif external_qte_release.is_valid():
		if not external_qte_release.call(): return
	else:
		return
	qte_interrupt_left = pleasure.qte_interrupt_cooldown()

func _pause_for_vibration() -> void:
	var already_paused := vibration_pause_left > 0.0
	vibration_pause_left = VIBRATION_PAUSE_SECONDS
	if not already_paused:
		_interrupt_movement(true)

func _interrupt_movement(pause_motion := false) -> void:
	# Pause an in-flight step without discarding its remaining travel or stamina cost.
	if not pause_motion:
		_travel_reported = false
		techniques.cancel_input()
		step.active = false
		step.cooldown = 0.0
		pointer_steering = false
		_clear_hop_keys()
	cancel_transfer()
	cancel_cast()
	escape.cancel()
	grip_invalidated.emit()
	if bed:
		bed.cancel_transfer(self)
	_pending_posture = -1
	posture_target = -1
	posture_progress = 0.0
	velocity = Vector2.ZERO
	_cancel_windup()
	actions_interrupted.emit()

func interrupt_for_defeat() -> void:
	end_combat_drive()
	recharge_motors()
	if zipper_hook: zipper_hook.release()
	balance.clear()
	_interrupt_movement()

var _resolving_impact := false

func _land_fall(landing: Posture, trigger_equipment: bool) -> void:
	balance.clear()
	# A fall that triggers a climax has already emitted its one loud impact.
	if not _resolving_impact:
		noise_made.emit(NoiseCue.FALL if trigger_equipment else NoiseCue.CLIMAX, global_position)
	if trigger_equipment:
		physical_reaction.emit(PhysicalCue.FELL)
		_resolving_impact = true
		pleasure.gain(body.fall_stimulus())
		_resolving_impact = false
		if pleasure.lock_left > 0.0:
			return # The synchronous climax already resolved this landing.
	_interrupt_movement()
	for slot: Inventory.Slot in Inventory.Slot.values():
		var dropped := inventory.remove_at(slot)
		if dropped:
			fall_item_dropped.emit(dropped)
	if posture != landing:
		_fit_landing(landing)
	bounce_left = BOUNCE_SECONDS
	marker.queue_redraw()

func _on_climax(scale: float) -> void:
	var landing := posture if has_back_support() else Posture.SUPINE
	mana = maxf(0.0, mana - mana_limit * 0.2 * scale)
	stamina = maxf(0.0, stamina - _last_stamina_limit * 0.2 * scale)
	_land_fall(landing, false)

func _advance_step(delta: float) -> void:
	var airborne := posture == Posture.STANDING
	_settle_step(airborne, step.advance(self, delta))

func _hop_cost(sprinting: bool) -> float:
	var surcharge := (HOP_SPRINT_COST - HOP_COST) * sprint_cost_factor() if sprinting else 0.0
	return HOP_COST + surcharge + EXTRA_HOP_COST[body.arm_grade]

func sprint_cost_factor() -> float:
	return Talents.Skills.SPRINT_COST[build.skill(&"stride")]

# In-place jumps keep the map contact fixed but use the same landing rules.
func land_in_place() -> void:
	_hop_supported = has_back_support()
	_hop_sprinting = false
	_settle_step(true, _hop_cost(false))

func _settle_step(airborne: bool, landed_cost: float) -> void:
	if airborne and landed_cost > 0.0:
		hop_landed.emit(_hop_sprinting)
		if body.wearing_heels:
			noise_made.emit(NoiseCue.HEELS, global_position)
	if not airborne and not _travel_reported and not velocity.is_zero_approx():
		_travel_reported = true
		voluntary_action.emit()
		action_reported.emit("你挪动了身体", &"scoot")
	spend_stamina(landed_cost)
	if movement_locked:
		return
	if airborne:
		var supported := has_back_support()
		_hop_supported = _hop_supported or supported
		if supported:
			balance.clear()
		marker.queue_redraw()
		var steady := _hop_sprinting and build.skill(&"stride") >= 3
		if exhausted and not supported and not steady and landed_cost > 0.0:
			_lose_balance()
			return
		if not steady and not step.active and landed_cost > 0.0 and not _hop_supported and not (bed and bed.transferring):
			if _add_fall_gain():
				_interrupt_movement()
				return
	if not step.active:
		if _pending_posture >= 0:
			set_posture(_pending_posture as Posture)
			_pending_posture = -1
		if airborne:
			gait_changed.emit()

func _add_fall_gain() -> bool:
	var fall_dex := dexterity if dexterity >= 10 else current_dexterity
	var factor := FallBalance.multiplier(body.arm_grade, body.leg_grade(), body.impairment_sources, body.forefoot_binding_count, body.fall_factor, fall_dex)
	var gain := FallBalance.BASE_GAIN * (2.0 if body.wearing_heels else 1.0)
	# Keep the load factor used for balance sequence length unchanged.
	if prayer_bound:
		gain *= Body.Upper.PRAYER_FALL_FACTOR
	return balance.accumulate(fall_baseline(), fall_limit(), factor, gain * (1.0 - 0.2 * build.skill(&"balance")))

func _can_rest() -> bool:
	return not casting and not posture_just_changed and not techniques.spent_this_tick

func recover_stamina(delta: float) -> void:
	if on_stool: delta *= SEATED_RECOVERY
	stamina += (BASE_REST_RECOVERY + strength * RECOVERY_PER_STRENGTH) * delta * (1.0 + breathing_bonus())

func _rest(delta: float) -> void:
	_travel_reported = false
	if _can_rest():
		recover_stamina(delta)

func hop_windup_duration() -> float:
	return HOP_WINDUP * action_time_factor()

func _prepare_hop(distance: float, move_speed: float, sprinting: bool, alignment: float, delta: float) -> void:
	var cost := _hop_cost(sprinting)
	if exhausted or stamina <= 0.0:
		_cancel_windup()
		return
	if not _hop_chain_started:
		var duration := hop_windup_duration()
		if windup_elapsed == 0.0:
			voluntary_action.emit()
		windup_elapsed = minf(windup_elapsed + delta, duration)
		marker.queue_redraw()
		if not is_equal_approx(windup_elapsed, duration):
			return
	if alignment < 0.985:
		return
	_hop_supported = has_back_support()
	_hop_sprinting = sprinting
	_hop_chain_started = true
	action_reported.emit("你跳了起来", &"hop")
	windup_elapsed = 0.0
	step.begin(Vector2.UP.rotated(_travel_rotation()), distance, HOP_DURATION, hop_distance() / move_speed, cost, false)
	_advance_step(delta)

func _start_scoot(direction: Vector2, distance: float, move_speed: float, cost_per_unit: float, delta: float) -> void:
	distance = minf(distance, stamina_budget() / cost_per_unit)
	step.begin(direction, distance, SCOOT_DURATION, SCOOT_DISTANCE / move_speed, distance * cost_per_unit, true)
	_advance_step(delta)

func _travel_rotation() -> float:
	return _grip_aim_rotation if _gripped_move.is_valid() else marker.rotation

func _update_motion(delta: float) -> void:
	velocity = Vector2.ZERO
	if posture_target >= 0:
		_advance_posture(delta)
		return
	if bed and bed.transferring:
		var intent := Vector2.ZERO if ai_controlled else Input.get_vector("move_west", "move_east", "move_north", "move_south")
		if not ai_controlled and reverse_mode and not uses_standing_hop() and Input.is_action_pressed("move_south"):
			intent = Vector2.DOWN.rotated(marker.rotation)
		elif intent.is_zero_approx():
			intent = movement_stick()
		if not ai_controlled and _pointer_moves_player():
			intent = global_position.direction_to(_pointer_destination())
		bed.advance(self, delta, intent)
		return
	if step.active:
		_advance_step(delta)
		return
	var between_steps := step.cooldown > 0.00001
	if between_steps:
		step.advance(self, delta)
	var movement: Dictionary = POSTURE_MOVEMENT[posture]
	var sprinting := (not ai_controlled and Input.is_action_pressed("sprint")) or _touch_sprint
	var hopping := uses_standing_hop()
	var walking := not hopping and not uses_scoot()
	var posture_speed: float = base_move_speed() * movement.move * (SPRINT_MULTIPLIER if sprinting else 1.0)
	var move_speed := movement_speed(walking, posture_speed)
	var stick := movement_stick()
	var keys := Vector2.ZERO if ai_controlled else Input.get_vector("move_west", "move_east", "move_north", "move_south")
	if _drag_goal.is_valid() and (not stick.is_zero_approx() or not keys.is_zero_approx()):
		pointer_steering = false
		_drag_needs_origin = true
		_pending_swivel = 0.0
	elif not ai_controlled and _pointer_moves_player() and _mouse_swivel.is_valid() and not exhausted and not is_zero_approx(_pending_swivel):
		var limit := deg_to_rad(turn_speed_degrees) * float(movement.turn) * delta
		var arc := clampf(_pending_swivel, -limit, limit)
		_pivot_grip(arc)
		_pending_swivel -= arc
	var backing := not ai_controlled and reverse_mode and not hopping and (Input.is_action_pressed("move_south") or stick.y > 0.5)
	var backward := Vector2.DOWN.rotated(marker.rotation) if _grip_reverse_axis.is_zero_approx() else _grip_reverse_axis
	var input_speed := move_speed * cast_move_factor if walking else move_speed
	var requested := backward * input_speed if backing else _requested_velocity(input_speed, delta, keys, stick)
	var aiming := not requested.is_zero_approx()
	var alignment := 1.0
	if aiming and not exhausted and not backing:
		var target_angle := requested.angle() + PI / 2.0
		var turn_rate: float = turn_speed_degrees * movement.turn
		var heading := rotate_toward(_travel_rotation(), target_angle, deg_to_rad(turn_rate) * delta)
		if _gripped_move.is_valid():
			_grip_aim_rotation = heading
			if not (_pointer_moves_player() and _drag_goal.is_valid()):
				var turn := rotate_toward(marker.rotation, target_angle, deg_to_rad(turn_rate) * delta)
				_pivot_grip(angle_difference(marker.rotation, turn))
		else:
			var at := marker.turn_center(posture, global_rotation + heading, not zipper_hook)
			if at != Vector2.INF and support_allows_pose(at, global_rotation + heading, posture):
				if not is_zero_approx(angle_difference(marker.rotation, heading)):
					voluntary_action.emit()
				global_position = at
				marker.rotation = heading
				marker.force_update_transform()
			heading = marker.rotation
		alignment = cos(angle_difference(heading, target_angle))

	# A caught zipper keeps steering and posture live, but owns all travel.
	if zipper_hook:
		_cancel_windup()
		if not aiming or exhausted:
			_rest(delta)
		else:
			zipper_hook.pull(requested / move_speed, delta)
		return
	var pointer_active := not ai_controlled and not backing and _pointer_moves_player()
	var input_amount := requested.length() / move_speed
	if hopping:
		var keyboard_hop := _keyboard_hop_requested(keys)
		if not stick.is_zero_approx() and not keyboard_hop and not pointer_active:
			_stick_grace_left = 0.15
		elif not keyboard_hop and not pointer_active and _stick_grace_left > 0.0 and (windup_elapsed > 0.0 or _hop_chain_started) and not exhausted:
			# Preserve aim while the stick passes through neutral.
			_stick_grace_left = maxf(0.0, _stick_grace_left - delta)
			return
		else:
			_stick_grace_left = 0.0
		var wants_jump := aiming and (keyboard_hop or pointer_active or not stick.is_zero_approx())
		if not wants_jump or exhausted:
			_cancel_windup()
			if not between_steps:
				_rest(delta)
		elif not between_steps:
			var distance := hop_distance() * input_amount
			if pointer_active:
				distance = minf(distance, global_position.distance_to(_pointer_destination()))
			_prepare_hop(distance, move_speed, sprinting, alignment, delta)
		return

	_cancel_windup()
	if not aiming or exhausted:
		_rest(delta)
		return
	if between_steps:
		return
	var drain: float = movement.drain + (SPRINT_EXTRA_DRAIN * sprint_cost_factor() if sprinting else 0.0)
	if not walking:
		if alignment >= 0.985:
			# Normalize full input after the Vector2 round trip so two full steps
			# reach an exact stamina threshold even with a fractional move speed.
			var distance := SCOOT_DISTANCE if is_equal_approx(input_amount, 1.0) else SCOOT_DISTANCE * input_amount
			if pointer_active:
				distance = minf(distance, global_position.distance_to(_pointer_destination()))
			var direction := backward if backing else Vector2.UP.rotated(_travel_rotation())
			# Slowing the next scoot must not bill its cooldown as movement.
			_start_scoot(direction, distance, move_speed, drain / posture_speed, delta)
		return

	velocity = requested * clampf(alignment, 0.0, 1.0)
	var cost_per_unit := drain / move_speed
	if cost_per_unit > 0.0:
		velocity = velocity.limit_length(stamina_budget() / (cost_per_unit * delta))
	velocity *= door_motion_factor(velocity * delta)
	var start := global_position
	var planned_distance := velocity.length() * delta
	perform_motion(velocity * delta, true)
	var actual := global_position - start
	if not _travel_reported and not actual.is_zero_approx():
		_travel_reported = true
		voluntary_action.emit()
		action_reported.emit("你迈开了步子", &"walk")
	# Collision recovery at a stationary wall can move the body by a few thousandths.
	var walked_distance := actual.length()
	if walked_distance > 0.01:
		walked.emit(walked_distance, delta)
	if _gripped_move.is_valid():
		velocity = actual / delta
	if cost_per_unit > 0.0:
		spend_stamina(minf(planned_distance, walked_distance) * cost_per_unit)
	elif posture == Posture.STANDING and not sprinting and _can_rest():
		recover_stamina(delta * maxf(0.0, 1.0 - 0.1 * body.worn_restraints))
