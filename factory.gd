extends "res://factory/factory.gd"

const SceneFurnishing:=preload("res://pixel_top/furnishing.gd")
const Stool := preload("res://pixel_top/stool.gd")
var stools: Array[Stool] = []
const FloorTraps := preload("res://factory/floor_traps.gd")
const FloorAccess := preload("res://factory/floor_access.gd")
var traps: FloorTraps
const ThinHook := preload("res://pixel_top/thin_hook.gd")
const MapFloor:=preload("res://search_floor.gd")
const Fixture:=preload("res://search_fixture.gd")
const CabinetTrack:=preload("res://cabinet_track.gd")
# Fixture artwork and catches were authored at 40 units per metre.
# The player silhouette spans 55 cm across the shoulders.
const FIXTURE_SCALE:=Actor.RIM_RADIUS*2.0/(.55*40.0)
const TableLayout:=preload("res://factory/table_layout.gd")
const Loot:=preload("res://factory_loot.gd")
const MapPanel:=preload("res://map_view.gd")
const Progress:=preload("res://player/escape_progress.gd")
const ROOM_DETAILS:={
	"旧工具间":"修理台靠着墙，台面上放着手工具。",
	"监控室":"刷卡进门。大门钥匙卡在普通保险柜里。",
	"档案室":"文件架和阅图桌占了房间的大半，进门要刷卡。",
	"退件库":"退回的货物在这里拆包，旧零件堆在网筐里。",
	"零件库":"小零件按规格分在格盘里，线材单独成卷。",
	"暂存间":"等待转运的货物放在托盘上。",
	"机体装配间":"装配台上固定着机身，转子和零件放在一旁。",
	"机体测试间":"电机试台旁接着测量仪器。",
	"束具加工间":"缝纫台旁放着卷料架和边料筐。",
	"试制间":"样机留在台上，测试线还连着。",
	"整机测试间":"测试平台留出了整机就位的空间。",
	"发货间":"货物经过称重，再沿滚筒送往出口。",
	"清洁杂物间":"水槽和清洁推车挨着墙。",
	"旧件间":"拆下的管材和零件堆在工作台旁。",
	"包装杂物间":"包装台上放着纸箱、胶带和单据。",
	"员工休息室":"房里有张单人床，旁边是床头柜。",
	"环廊":"走廊连接各个车间，转角处放着货架和推车。",
	"出口":"穿过大门就能离开基地。",
	"东侧出口":"穿过东侧大门就能离开基地。"
}
const RunState := preload("res://factory/run_state.gd")
var run_seed: int
var vault_seed: int
var initial_alert := 0
var hardcore := false
var drop_rng := RandomNumberGenerator.new()
const Vaults := preload("res://factory/vaults.gd")
var layout_revision := Vaults.REVISION
var _pickup_scan := 0.0
var prior_duct: Array
var resume_data := {}
var capture_mode := false
@export var debug_factory:=false:
	set(value): debug_factory = value and preload("res://factory/build_mode.gd").allows_tools()
var card_rooms:Dictionary={}
var new_doors:Dictionary={}
var _door_by_room:Dictionary[String,Openable]={}
var containers:Array[Fixture]=[]
const INSPECTION_REACH := 1.5 * Patrol.UNITS_PER_METRE
var _initial_stock:Dictionary[Fixture,Array]={}
var _pending_closures:Array[Openable]=[]
var _tool_duct: Array[WallVent] = []
var _duct_motion := Vector2.ZERO
var _duct_arrival: WallVent
var _blocked_duct: WallVent
var current:Dictionary={}
var scenery:Array[Node2D]=[]
const SEARCH_RANGE:=72.0
const CONTAINER_RANGE:=22.0

class Nearby:
	var openables:Array[Openable]=[]
	var containers:Array[Fixture]=[]
	var scenery:Array[Node2D]=[]
	var corners:Array[Node2D]=[]
	var screws:Array[SceneFurnishing]=[]
	var ducts:Array[WallVent]=[]
	var walls:Array[Rect2]=[]
	var readers:Array[AccessDoor.Reader]=[]

var _nearby_cells:Dictionary[Vector2i,Nearby]={}
var _empty_cell:=Nearby.new()
var _chosen_loot:Actor.Item
@onready var contents_panel:=preload("res://container_contents.gd").new()
var readers:Array[AccessDoor]=[]
var total:=0
var escaped:=false
@onready var mission:=preload("res://factory/mission_strip.gd").new()
@onready var report:=preload("res://factory/escape_report.gd").new()
var landmarks := MapPanel.Landmarks.new()
@onready var overview:=MapPanel.new()
@onready var minimap:=MapPanel.new()
@onready var counter:=preload("res://factory/shift_strip.gd").new()
var _shown_inspection:=0
@onready var ui:=CanvasLayer.new()

func _enter_tree()->void:
	RunState.prepare(self)
	# Populate the original Doors collection before sight and interaction register it.
	for path in ["GroundItems/StoragePass","GroundItems/CellDoorKey","GroundItems/StorageSaw","GroundItems/StorageOil","GroundItems/CellWire"]:
		get_node(path).free()
	var floor_plan:MapFloor=get_node("Floor")
	if layout_revision < MapFloor.MONITOR_REVISION:
		floor_plan.active_plan = MapFloor.original
	elif layout_revision >= MapFloor.RANDOM_REVISION:
		floor_plan.generate(run_seed)
	for furnishing in floor_plan.active_plan.furnishings:
		if furnishing[0]=="cot":
			var cot:Actor.Bed=$Equipment/CellOneBed
			cot.position=MapFloor.world(furnishing[1],furnishing[2])
			var dims:Array=floor_plan.active_plan.furniture_sizes.cot
			cot.footprint=Vector2(dims[0],dims[1])*MapFloor.PLAN_SCALE
			cot.custom_art=preload("res://pixel_top/furniture/cot.png")
			cot.texture_filter=CanvasItem.TEXTURE_FILTER_NEAREST
	for path in ["Equipment/CellOneLocker","Equipment/StorageRack","Equipment/StorageCrate","GroundItems/StorageKey"]:
		get_node(path).free()
	for spring in $ManaSprings.get_children():spring.free()
	$Equipment/WallCrevice.position=floor_plan.local_world("旧工具间",192.4,344)-Vector2(6.6,0)
	# The packing closet is reached through both doors of the returns store.
	var route := {}
	for spec in floor_plan.active_plan.doors:
		var door:Openable
		if spec[3]=="旧工具间":
			door=$Doors/CellOne
			door.handle_side=1
			door.body_push_enabled=true
		elif spec[3]=="员工休息室":
			door=$Doors/Storage
		elif spec[3] in ["东侧大门","基地大门"]:
			door=$Doors/Exit
			readers.append(door)
		elif spec[4]=="转门":
			door=HingedDoor.new()
			door.round_knob=true
		elif spec[4]=="刷卡门":
			door=AccessDoor.new()
			# The exit uses its own scene door and always requires its card.
			door.free_passage=debug_factory or capture_mode
			door.has_handle=false
			door.body_push_enabled=false
			readers.append(door)
			for side in [1,-1]:
				var reader:=AccessDoor.Reader.new()
				reader.name="HallReader" if side==1 else "LandingReader"
				reader.position=Vector2(-28,8*side)
				reader.rotation=0 if side==1 else PI
				door.add_child(reader)
		else:door=preload("res://factory/door.gd").new()
		if door is AccessDoor:
			door.access_code=StringName("access_"+str(spec[3]))
			card_rooms[spec[3]]=door.access_code
			door.set_meta(&"card_label",str(spec[3])+"钥匙卡")
		else:
			door.starts_locked=not (debug_factory or capture_mode)
			door.lock_kind=Loot.room_lock_id(spec[3])
		door.position=MapFloor.world(spec[0],spec[1])
		door.rotation=PI/2 if spec[2] else 0.0
		if spec[3]=="基地大门":
			door.rotation=Vector2.UP.angle_to(floor_plan.active_plan.exit_direction)
		# Swing into the store rather than the narrow return in the south passage.
		if door is HingedDoor and spec[3]=="暂存间" and not spec[2]:door.rotation+=PI
		door.double_sided_handle=true
		door.collision_layer=7
		door.set_meta(&"room",{"东侧大门":"东侧出口","基地大门":"出口"}.get(spec[3],spec[3]))
		if spec[3]=="退件库":
			route["side" if spec[2] else "main"]=door
		elif spec[3]=="包装杂物间":
			route["closet"]=door
		_door_by_room[spec[3]]=door
		new_doors[door]=spec[3]+" · "+spec[4]
		if not door.get_parent():get_node("Doors").add_child(door)
	if layout_revision >= MapFloor.RANDOM_REVISION:
		$PatrolEncounter.set_branch(Rect2(),null,null,null,new_doors)
		return
	var branch:=Rect2(MapFloor.world(568.6,851),Vector2(99.4,72)*MapFloor.PLAN_SCALE)
	$PatrolEncounter.set_branch(branch,route.main,route.side,route.closet,new_doors)

func _ready()->void:
	for gate in readers:
		if gate != exit_gate:
			gate.room_side = $Floor.room_side(gate)
	for patch:Dictionary in $Floor.patches:
		if patch.name=="旧工具间":
			cell_bounds=patch.area
			break
	if debug_factory:
		if resume_data.is_empty():
			# Only the mouth reaches the high reader from the floor while standing.
			var slot := Actor.Inventory.Slot.MOUTH
			var card := Loot.access_card("基地大门" if layout_revision>=MapFloor.RANDOM_REVISION else "东侧大门",exit_gate.access_code)
			player.inventory.receive(card,slot,player.held_height(slot),Actor.Item.Height.HIGH)
		# Wait for the patrols to attach their child visuals before freeing them.
		for unit in $Patrols.get_children():unit.free()
	perception.fixture_discovered.connect(landmarks.discover)
	super()
	player.crouch_pickup_ready.connect(_finish_crouch_pickup)
	door_names.merge(new_doors,true)
	# Replay world generation independently of title-screen and HUD randomness.
	seed(run_seed)
	drop_rng.seed = run_seed ^ 0x44524F50
	var plan:Dictionary=$Floor.active_plan
	var layouts:=TableLayout.roll(plan,run_seed,layout_revision,FIXTURE_SCALE)
	for room:String in layouts:
		var layout:Array=layouts[room]
		var safe_number:=0
		if layout_revision >= Vaults.REVISION and room in Vaults.ROOMS:
			var site: Vector3 = Vaults.SITES[Vaults.ROOMS.find(room)]
			var at: Vector2 = Vector2(site.x,site.y) + plan.shifts[room]
			layout = layout + [["safe",at.x,at.y,site.z,false,true]]
		for spot:Array in layout:
			var prop:=Fixture.new()
			prop.room=room
			if spot.size()>5 and spot[5]:
				prop.passcode=Vaults.code(vault_seed,room)
			elif spot[0]=="safe":
				safe_number+=1
				prop.safe_number=safe_number
			prop.tier=3 if prop.passcode or (card_rooms.has(room) and spot==layout.front()) else (2 if spot[0]=="safe" else 1)
			var table_size:=TableLayout.SIZE*MapFloor.PLAN_SCALE/FIXTURE_SCALE if spot.size()>4 and spot[4] else Vector2.ZERO
			prop.prepare(spot[0],true,Vector2.ONE,table_size)
			prop.scale=Vector2.ONE*FIXTURE_SCALE
			prop.position=MapFloor.world(spot[1],spot[2])
			if prop.table:prop.position-=prop.table.position*prop.scale
			prop.rotation=spot[3]*PI*.5
			add_child(prop)
			prop.install_door()
			openables.append(prop.door)
			containers.append(prop)
			prop.door.open_changed.connect(perception.contents_changed)
			prop.door.open_changed.connect(_container_changed.bind(prop.door))
			prop.door.open_changed.connect(_report_open.bind(prop.door))
			if prop.kind=="safe" and not debug_factory:
				prop.door.open_changed.connect($PatrolEncounter.safe_opened.bind(prop))
			prop.door.lock_changed.connect(perception.survey_changed.emit)
	var exit_safe:=Loot.populate(containers,card_rooms,layout_revision,debug_factory,player.build.skill(&"luck")>=3,initial_alert,hardcore)
	for box in containers:
		_initial_stock[box]=box.loot.duplicate()
	# Preserve the fixture order and seeded spring positions of older saves.
	var cover: Array = plan.cover if layout_revision < 2 else plan.cover + plan.aisle_cover
	var legacy_rack: Fixture
	for i in cover.size():
		var f:Array=cover[i]
		# Revision 2 seeded springs and traps against the old crosswise rack.
		var old_junction: bool = layout_revision == 2 and i == plan.cover.size() + 1
		if old_junction: f = [357.5,241.4,35,15.2]
		var kind:String=["cart","divider","rack"][i%3]
		var prop:=Fixture.new()
		var fit:Vector2=Vector2(minf(1,maxf(f[2],f[3])*MapFloor.PLAN_SCALE/(40*FIXTURE_SCALE*Fixture.SOLIDS[kind].x)),minf(1,minf(f[2],f[3])*MapFloor.PLAN_SCALE/(40*FIXTURE_SCALE*Fixture.SOLIDS[kind].y)))
		prop.prepare(kind,false,fit)
		if old_junction: legacy_rack = prop
		prop.scale=Vector2.ONE*FIXTURE_SCALE
		prop.position=MapFloor.world(f[0]+f[2]/2,f[1]+f[3]/2)
		if f[2]<f[3]:prop.rotation=PI/2
		add_child(prop)
		scenery.append(prop)
	if layout_revision < MapFloor.RANDOM_REVISION:
		for path in plan.ducts:
			_mount_duct(MapFloor.world(path.front()[0], path.front()[1]), MapFloor.world(path.back()[0], path.back()[1]))
		_tool_duct = _roll_tool_duct()
	player.motion_requested.connect(func(motion: Vector2): _duct_motion = motion)
	player.position=$Floor.local_world("旧工具间",122,372)
	var access := _scatter_environment(plan)
	# Keep the compact rack inside the previous footprint so saved actors stay clear.
	if legacy_rack:
		legacy_rack.position.x -= legacy_rack.survey_bounds().size.x * 0.3
		legacy_rack.scale *= 0.4
	# The derived stage adds its furniture after this method returns.
	ready.connect(_index_nearby, CONNECT_ONE_SHOT)
	player.sync_skill_room()
	player.stamina=player.stamina_limit
	camera.offset=Vector2.ZERO
	camera.reset_smoothing()
	camera.force_update_scroll()
	_camera_follow_started=true
	make_ui(plan)
	traps = FloorTraps.new()
	traps.rng.seed = run_seed ^ 0x54524150
	$Floor.add_child(traps)
	traps.configure(player,$PatrolEncounter,access)
	player.teleport_randomly = _teleport_randomly
	var hud:Control=$Overlay/Location
	$Overlay/Location/InventoryBar.remote_button.pressed.connect(_use_remote)
	contents_panel.drag_item = $Overlay/Location/InventoryBar.drag_container_item
	contents_panel.take_requested.connect(_take_listed_item)
	contents_panel.inspect_requested.connect(_inspect_listed_item)
	contents_panel.gui_input.connect(_contents_input)
	hud.add_child(contents_panel)
	hud.move_child(contents_panel,0)
	hud.event_log.attach(hud.console.map_header,contents_panel)
	hud.add_child(minimap)
	hud.move_child(minimap,0)
	minimap.configure(plan,$RoomSight.memory,debug_factory,true,$InputDevice,landmarks)
	hud.add_child(mission)
	hud.move_child(mission,0)
	mission.bind(player.inventory,exit_gate,minimap,exit_safe)
	exit_gate.card_accepted.connect(hud.gate_accepted)
	player.inventory.received.connect(hud.mission_pickup.bind(card_rooms.get("监控室",&"")))
	if not resume_data.is_empty():
		ready.connect(RunState.restore.bind(self),CONNECT_ONE_SHOT)
	minimap.expand_requested.connect(open_map)
	minimap.follow(player.position,player.marker.global_rotation)

func _teleport_randomly() -> bool:
	# The floor grid excludes fixed furniture, thresholds and the exit landing.
	# Draw without replacement, leaving the map and its trap RNG untouched.
	var candidates := traps.sites.duplicate()
	var heading := player.marker.global_rotation
	while not candidates.is_empty():
		var i := player.spell_rng.randi_range(0, candidates.size() - 1)
		var at: Vector2 = candidates[i]
		candidates[i] = candidates.back()
		candidates.pop_back()
		if at.distance_to(player.global_position) < FloorTraps.GRID: continue
		var cell := Vector2i((at / FloorTraps.GRID).round())
		if traps.plates.has(cell) and not traps.spent.has(cell): continue
		if not bed.stays_on_side(at, heading, player.posture, false): continue
		if player.marker.fit_center(player.posture, at, heading, false) == Vector2.INF: continue
		player._interrupt_movement()
		if player.zipper_hook: player.zipper_hook.release()
		bed.on_surface = false
		player.apply_fitted_posture(player.posture, at)
		player.sync_skill_room()
		_duct_motion = Vector2.ZERO
		_duct_arrival = null
		_blocked_duct = null
		current.clear()
		perception.close_detail()
		camera.reset_smoothing()
		camera.force_update_scroll()
		return true
	return false

func _mount_duct(start: Vector2, end: Vector2) -> Array[WallVent]:
	var pair: Array[WallVent] = []
	for point: Vector2 in [start, end]:
		var vent := WallVent.new()
		vent.mount(point, $Floor.walls)
		add_child(vent)
		ducts.append(vent)
		pair.append(vent)
	pair[0].other = pair[1]
	pair[1].other = pair[0]
	return pair

func _roll_tool_duct() -> Array[WallVent]:
	# West and south gaps are clear in every layout. North depends on the cabinets.
	var inside := [MapFloor.world(103, 378), MapFloor.world(103, 389), MapFloor.world(155, 408)]
	for x in [113, 135, 157]:
		var point := MapFloor.world(x, 342)
		var access := Rect2(point - Vector2(WallVent.HALF_WIDTH, 8), Vector2(WallVent.HALF_WIDTH * 2, 30))
		if not containers.any(func(box: Fixture): return access.intersects(box.survey_bounds())):
			inside.append(point)
	# The west wall is uninterrupted north and south of the tool-room junction.
	var outside := [MapFloor.world(262, 317), MapFloor.world(262, 354), MapFloor.world(262, 437)]
	if layout_revision < 2:
		outside = [MapFloor.world(217, 402), MapFloor.world(238, 402), MapFloor.world(232, 382)]
	# Keep only the previous coordinates across scene reloads, never live vents.
	var tree := get_tree()
	var last := prior_duct
	if not last.is_empty():
		inside.erase(last[0])
		outside.erase(last[1])
	var entry: Vector2 = inside.pick_random()
	var exit: Vector2 = outside.pick_random()
	tree.set_meta(&"last_tool_duct", [entry, exit])
	return _mount_duct(entry, exit)

func _drop_enemy_loot(unit:Patrol)->void:
	if not unit.bonus_claimed:
		unit.cargo.append(Loot.enemy_key(drop_rng))
		unit.bonus_claimed=true
	if unit.cargo.is_empty():return
	var names:=PackedStringArray()
	var landings:=PackedVector2Array()
	for item in unit.cargo:
		var ground:=GroundPickup.new()
		$GroundItems.add_child(ground)
		landings.append(ground.drop_from_enemy(player,item,unit.global_position,landings))
		_register_ground(ground)
		names.append(item.inventory_label())
	unit.cargo.clear()
	unit.sensed_cargo=0
	player.action_reported.emit(unit.title+"掉落了"+"、".join(names),&"machine")

func _scan_drops(delta:float)->void:
	if $GroundItems.get_child_count()==0:return
	_pickup_scan-=delta
	if _pickup_scan>0:return
	_pickup_scan=0.2
	for ground:GroundPickup in $GroundItems.get_children():
		if not ground.settled or not ground.item or ground.is_queued_for_deletion():continue
		if ground.patrol_delay>0:
			ground.patrol_delay=maxf(0,ground.patrol_delay-_pickup_scan)
			continue
		$PatrolEncounter.collect_in_passage(ground)

func _seize(entire_map:bool,keep:Array[int]=[])->Array[Actor.Item]:
	# Map scope affects ground pickups only. Neither search can access magic pockets.
	var seized:=player.inventory.confiscate(false,keep)
	for pickup in pickups:
		if not pickup.item or pickup.is_queued_for_deletion():continue
		if pickup is WallCrevice and pickup!=$Equipment/WallCrevice:continue
		if entire_map and pickup is GroundPickup and pickup.item.is_room_key():continue
		if not entire_map:
			var at:=pickup.global_position
			if at.distance_to(player.global_position)>INSPECTION_REACH:continue
			if pickup is WallCrevice:at+=WallCrevice.INWARD
			if not $RoomSight.clear_between(player.global_position,at):continue
		seized.append(pickup.item)
		if pickup is GroundPickup:pickup.set_physics_process(false)
		pickup.finish_remote_pickup()
	if not seized.is_empty():
		player.cancel_transfer()
		_cancel_hold()
		perception.contents_changed()
	return seized

func confiscate_items(inspector:Patrol)->int:
	var count:=0
	for item in _seize(false):
		count+=item.quantity
		if player.dispel_magic_knife(item):continue
		if inspector:inspector.cargo.append(item)
		else:_drop_item(item,true)
	return count

func _renew_vaults()->void:
	vault_seed = Vaults.next_seed(vault_seed)
	var cards := player.inventory.recall_vault_cards()
	for pickup in pickups:
		if not pickup.item or not pickup.item.is_vault_card():continue
		cards[pickup.item.key_for] = pickup.item
		pickup.set_physics_process(false)
		pickup.finish_remote_pickup()
	for box in containers:
		if box.passcode:
			box.passcode = Vaults.code(vault_seed,box.room)
			box.door.passcode = box.passcode
		for i in range(box.loot.size()-1,-1,-1):
			var item = box.loot[i]
			if item.is_vault_card():
				cards[item.key_for] = item
				box.loot.remove_at(i)
	$PatrolEncounter.renew_vault_cards(cards)

func reset_after_custody()->void:
	for stool in stools:
		stool.relocate(stool.home)
	if layout_revision >= Vaults.REVISION: _renew_vaults()
	$PatrolEncounter.security.redeploy()
	_duct_arrival = null
	_blocked_duct = null
	_duct_motion = Vector2.ZERO
	for vent in ducts:
		vent.restore_grille()
	if traps:traps.reset_layout()
	_cancel_hold()
	var keep:=player.inventory.custody_protection(player.build.skill(&"pyramid"),drop_rng)
	var loose:Array[Actor.Item]=[]
	for item in _seize(true,keep):
		if player.dispel_magic_knife(item):continue
		if item.is_room_key():_drop_item(item,true)
		else:loose.append(item)
	var retained:=player.inventory.pockets.duplicate()
	if player.inventory.garter:retained.append(player.inventory.garter)
	for slot in keep:retained.append(player.inventory.item_at(slot))
	for site in crevices:
		if site.item:retained.append(site.item)
	for unit:Patrol in $PatrolEncounter.units:
		retained.append_array(unit.cargo)
	Loot.redistribute(_initial_stock,loose,retained,drop_rng)
	total=0
	for box in containers:
		box.searched=box.loot.is_empty()
		if box.searched:total+=1
		box.queue_redraw()
		box.restocked.emit()
		perception.restocked(box)
	_pending_closures.clear()
	for door in openables:
		door.release_grip()
		_pending_closures.append(door)
	_close_after_custody()
	perception.contents_changed()
	_refresh_counter()
	player.action_reported.emit("箱柜已重新配货",&"open")

func _close_after_custody()->void:
	# A moving unit can momentarily obstruct a leaf. Retry after it clears.
	for index in range(_pending_closures.size()-1,-1,-1):
		var door:=_pending_closures[index]
		# Keep the cell pending even if the escort is interrupted before leaving.
		if door==cell_gate and $PatrolEncounter._carrier:continue
		if new_doors.has(door) and $PatrolEncounter._occupied_doorway(door):continue
		var closed:=door.secure_after_escort(player) if door.starts_locked else door.close_for_enemy(player)
		if closed:_pending_closures.remove_at(index)

func _scatter_environment(plan:Dictionary)->FloorAccess:
	var solids:Array[Rect2]=[]
	for entry:Array in plan.furnishings:
		var dims:Array=plan.furniture_sizes[entry[0]]
		var size:=Vector2(dims[0],dims[1])*MapFloor.PLAN_SCALE
		solids.append(Rect2(MapFloor.world(entry[1],entry[2])-size*0.5,size))
	for group in [containers,scenery]:
		for prop in group:solids.append(prop.survey_bounds().abs())
	solids.append_array($Floor.walls)
	var access := FloorAccess.new($Floor, solids, player.position, Actor.RIM_RADIUS)
	var blocked := access.blocked
	for vent in ducts:
		blocked.append(vent.survey_bounds().grow(Actor.Footprint.CONTACT_REACH))
	for site in crevices:
		var approach := site.global_position + WallCrevice.INWARD * Actor.Footprint.CONTACT_REACH
		blocked.append(Rect2(approach,Vector2.ZERO).grow(Actor.Footprint.CONTACT_REACH))
	for door:Openable in $Doors.get_children():
		blocked.append(Rect2(door.position-Vector2(23,23),Vector2(46,46)))
	for site:Array in $Floor.service_sites():
		blocked.append(Rect2(MapFloor.world(site[0],site[1])-Vector2(14,8),Vector2(28,16)))
	_scatter_hooks(blocked)
	if layout_revision >= MapFloor.RANDOM_REVISION:
		_scatter_ducts(plan,blocked)
	# Expand each obstacle once. Keep candidate order stable for seeded placement.
	for i in blocked.size():
		blocked[i]=blocked[i].grow(9)
	var by_room:Dictionary={}
	for patch:Dictionary in $Floor.patches:
		var room:String=patch.name
		if room in ["东侧出口","出口"]:continue
		var area:Rect2=patch.area
		var interior:=area.grow(-9)
		if not interior.has_area():continue
		var nearby:Array[Rect2]=[]
		for obstacle in blocked:
			if obstacle.intersects(interior,true):nearby.append(obstacle)
		for x in [-1,1]:
			for y in [-1,1]:
				var inward:=Vector2(x,y)
				var corner:=area.get_center()-inward*area.size*0.5
				for inset in [Vector2(17,17),Vector2(27,17),Vector2(17,27),Vector2(27,27)]:
					var point:Vector2=corner+inward*inset
					if not interior.has_point(point):continue
					if nearby.any(func(obstacle:Rect2):return obstacle.has_point(point)):continue
					if not by_room.has(room):by_room[room]=[]
					by_room[room].append(point)
	var rooms:=by_room.keys()
	rooms.shuffle()
	var count:=randi_range(5,10)
	if player.build.skill(&"affinity") >= 2: count+=5
	# Fill distinct rooms first, then use unoccupied corners in compact layouts.
	var placed:=0
	for room:String in rooms + rooms:
		if placed>=count: break
		var choices:Array=by_room[room]
		if placed>=rooms.size():
			choices=choices.filter(_spring_spacing)
			if choices.is_empty(): continue
		var spring:=ManaSpring.new()
		spring.grade=randi_range(ManaSpring.Size.SMALL,ManaSpring.Size.LARGE)
		spring.position=choices.pick_random()
		spring.rolled_position=spring.position
		placed+=1
		$ManaSprings.add_child(spring)
		mana_springs.append(spring)
	# Repair after all rolls so one obstructed corner never rerolls later springs.
	for spring: ManaSpring in mana_springs:
		if not access.contains(spring.position):
			spring.position = _spring_landing(spring, access)
		blocked.append(Rect2(spring.position,Vector2.ZERO).grow(20))
	return access

func _spring_spacing(point: Vector2, moving: ManaSpring = null) -> bool:
	for other: ManaSpring in mana_springs:
		if other != moving and point.distance_squared_to(other.position) < 40.0 * 40.0: return false
	return true

func _spring_landing(spring: ManaSpring, access: FloorAccess) -> Vector2:
	var origin := spring.position
	var preferred: String = $Floor.location_at(origin)
	var best := Vector2.INF
	var nearest := INF
	for room in [preferred, MapFloor.RandomLayout.HALL]:
		for patch in $Floor.patches:
			if patch.name != room: continue
			var area: Rect2 = patch.area.grow(-9)
			if not area.has_area() or origin.distance_to(origin.clamp(area.position, area.end)) >= nearest: continue
			for point in access.free_points(area, FloorTraps.GRID * 0.25):
				var distance := point.distance_to(origin)
				if distance >= nearest or not _spring_spacing(point, spring): continue
				# Stay between plate rows or columns, even for traps stored in old saves.
				var delta := (point - point.snapped(Vector2.ONE * FloorTraps.GRID)).abs()
				if maxf(delta.x,delta.y) <= FloorTraps.HALF: continue
				best = point
				nearest = distance
		if best.is_finite(): break
	return best

func _scatter_ducts(plan: Dictionary, blocked: Array[Rect2]) -> void:
	var rooms: Array = plan.wall_layouts.keys()
	rooms.erase("监控室")
	var sites := ThinHook.wall_sites($Floor,blocked,rooms,WallVent.HALF_WIDTH+2.0)
	rooms = rooms.filter(func(room): return room != "旧工具间" and not sites[room].is_empty())
	var rng := RandomNumberGenerator.new()
	rng.seed = run_seed ^ 0x56454e54
	var endpoints := []
	for i in 8:
		var room: String = "旧工具间" if i==6 else rooms.pop_at(rng.randi_range(0,rooms.size()-1))
		var options: Array = sites[room]
		var point: Vector2 = options[rng.randi_range(0,options.size()-1)][0]
		endpoints.append(point)
		if i%2==0: continue
		var pair := _mount_duct(endpoints[0],endpoints[1])
		if i==7: _tool_duct = pair
		var path := []
		for pt: Vector2 in endpoints:
			var p := (pt-MapFloor.OFFSET)/MapFloor.PLAN_SCALE
			path.append([p.x,p.y])
		plan.ducts.append(path)
		for vent in pair:
			blocked.append(vent.survey_bounds().grow(Actor.Footprint.CONTACT_REACH))
		endpoints.clear()

func _scatter_hooks(blocked: Array[Rect2]) -> void:
	var sites := ThinHook.wall_sites($Floor, blocked)
	for room: String in ThinHook.ROOMS:
		if sites[room].is_empty():
			push_error("No accessible wall for thin hook in " + room)
			continue
		var spot: Array = sites[room].pick_random()
		# Keep height rolls independent of the procedural layout RNG and old saves.
		var height := ThinHook.Height.MEDIUM if hash([run_seed, room, "hook"]) & 1 else ThinHook.Height.HIGH
		var hook := _mount_hook(spot[0], spot[1], height)
		blocked.append(hook.survey_bounds().expand(hook.position + hook.inward * Actor.Footprint.CONTACT_REACH))
	# Append cart hooks after wall hooks so saved wall indices remain stable.
	for prop in scenery.duplicate():
		if not prop is Fixture or prop.kind != "cart": continue
		var bounds: Rect2 = prop.survey_bounds().abs()
		var center := bounds.get_center()
		var normal := Vector2.DOWN if bounds.size.x >= bounds.size.y else Vector2.RIGHT
		for side: Vector2 in [normal, -normal, normal.orthogonal(), -normal.orthogonal()]:
			var mount := center + side * (absf(bounds.size.dot(side)) * 0.5 + 0.5)
			var access := Rect2(mount + side * 12.0, Vector2.ZERO).grow(10.5)
			if blocked.any(func(rect: Rect2): return rect.intersects(access, true)): continue
			_mount_hook(mount, side, ThinHook.Height.LOW)
			break

func _mount_hook(at: Vector2, normal: Vector2, height: int) -> ThinHook:
	var hook := ThinHook.new()
	hook.position = at
	hook.mount_height = height
	hook.inward = normal
	hook.rotation = Vector2.DOWN.angle_to(normal)
	add_child(hook)
	scenery.append(hook)
	player.hook_sources.append(hook)
	return hook

func make_ui(plan:Dictionary)->void:
	ui.layer=4
	add_child(ui)
	$Overlay/Location.console.shift_home.add_child(counter)
	$PatrolEncounter.alert_changed.connect(_refresh_counter)
	$PatrolEncounter.visit_changed.connect(_refresh_counter)
	$PatrolEncounter.enemy_disabled.connect(_drop_enemy_loot)
	$PatrolEncounter.capture_mode = capture_mode
	$PatrolEncounter.start_shift(player.position,initial_alert,debug_factory,not resume_data.is_empty())
	_refresh_counter()
	minimap.security=$PatrolEncounter.security
	overview.security=$PatrolEncounter.security
	ui.add_child(overview)
	overview.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	overview.configure(plan,$RoomSight.memory,debug_factory,false,$InputDevice,landmarks)
	overview.hide()
	overview.process_mode=Node.PROCESS_MODE_ALWAYS
	ui.add_child(report)
	report.map_requested.connect(func():
		report.hide()
		_show_overview())
	overview.dismissed.connect(func():
		overview.hide()
		if escaped:
			report.show()
			report.map.grab_focus()
		else:get_tree().paused=false)

func room_summary(room:String)->String:
	var gate := _door_by_room.get(room) as AccessDoor
	if gate and gate.free_passage:return "靠近门口，门会自动打开。"
	return ROOM_DETAILS.get(room,"")

func _container_status(box:Fixture)->Array:
	if box.searched:return [&"empty","已搜空"]
	if box.door.has_lock:
		if box.passcode:return [&"locked","四位密码 · 手指或脚趾自由时可输入"]
		return [&"locked","已上锁\n钥匙或撬具"]
	if box.door.opened:return [&"open","已打开" if contents_panel.source==box else "从正面搜索"]
	# Survey entries must stay valid when the player moves away.
	if current.get("prop")==box and perception.selected<0:
		if box.door.is_gripped():return [&"held","已握住"]
		if box.to_local(player.position).y<box.footprint.end.y:return [&"around","绕到正面"]
		if player.global_position.distance_squared_to(box.door.interaction_point())>Openable.HAND_REACH**2:
			return [&"closer","再靠近些"]
		if box.door.reachable_grip_slot(player)<0:return [&"turn","调整姿势或朝向"]
	return [&"closed","未上锁"]

func describe_fixture(subject:Variant,inspect_contents:=true)->Array:
	if subject is ThinHook:return subject.detail()
	if subject is StringName:
		return [String(subject),room_summary(subject),-1]
	if subject is Node and subject.get_parent() is Fixture:subject=subject.get_parent()
	if subject is SceneFurnishing:
		var detail:Array=subject.detail()
		if subject.kind=="monitor-console" and $PatrolEncounter.security.command>=0:
			detail[1]="终端已锁定。下次收押后可再次使用。"
		return detail
	if subject is Fixture:
		var model:String="res://models/"+subject.kind+".glb"
		if subject.searchable:
			var status:=_container_status(subject)
			var listed:bool=contents_panel.source==subject
			var detected:Dictionary=perception.NO_CONTENTS if listed else perception.sensed_contents(subject)
			var title:String=subject.title()
			var marks:={"title":title,"tier":subject.tier,"kind":"keypad" if subject.passcode else subject.kind,
				"height":subject.contact_height(),"height_label":"把手高度","state":status[0],"hint":status[1],"items":detected.items}
			if subject.table:
				marks.corner=subject.table.tabletop_height()
				marks.height_label="桌上箱"
			return [title+" · %d级" % subject.tier,status[1]+detected.summary,subject.picture,"密码键盘" if subject.passcode else Fixture.DOORS[subject.kind],model,Fixture.HEIGHT[subject.kind],marks]
		var description:String={"cart":"推车上码着货箱，车沿有一枚低位挂钩。","divider":"金属隔板横在通道里。","rack":"货架上放着成箱的零件。"}[subject.kind]
		return [subject.title(),description,subject.picture,"",model,Fixture.HEIGHT[subject.kind],{"height":SceneFurnishing.height_range(subject.kind)}]
	var info:=super(subject,inspect_contents)
	if subject in door_names and not info.is_empty():
		var reader:=subject is AccessDoor
		var automatic:bool=reader and subject.automatic_at(player.global_position)
		var state:=&"open" if subject.opened else (&"card" if reader and not automatic else (&"locked" if subject.has_lock else &"closed"))
		info.append({"title":info[0],"tier":0,"kind":"reader" if reader else ("hinge" if subject is HingedDoor else "slide"),
			"height":0 if automatic else (Actor.Item.Height.HIGH if reader else Actor.Item.Height.MEDIUM),"height_label":"感应高度" if reader else "把手高度","state":state,"hint":info[1],"items":[]})
	if subject is Rect2 and info[2]==Detail.WALL and subject in cell_walls:
		return ["工具间墙壁",info[1],Detail.WALL]
	return info

# The large map supplies nearby contacts through the same interface as individual props.
func _register_contact_sources()->void:
	player.corner_sources.append(self)
	player.screw_sources.append(self)

func supports_part(actor:Actor,part:StringName)->bool:
	for source in _nearby().corners:
		if source.supports_part(actor,part):return true
	return false

func screw_contacts(actor:Actor,part:StringName)->bool:
	for source in _nearby().screws:
		if source.screw_contacts(actor,part):return true
	return false

func _local_openables()->Array[Openable]:
	return _nearby().openables

func _nearby()->Nearby:
	return _nearby_cells.get(MapFloor.cell_at(player.position),_empty_cell)

func _cells_in(bounds:Rect2)->Array[Nearby]:
	var result:Array[Nearby]=[]
	for cell in MapFloor.cells_in(bounds):
		if not _nearby_cells.has(cell):
			_nearby_cells[cell]=Nearby.new()
		result.append(_nearby_cells[cell])
	return result

# Store candidates in map order for ties. Exact reach, sight and door state stay live.
func _index_nearby()->void:
	$RoomSight.index_cover(containers, scenery, $Equipment/CellOneBed)
	for stool in stools:
		stool.shifted.connect(_stool_shifted.bind(stool))
	# Cover the full swing and one contact radius each for the body and its motion.
	var contact:=maxf(INFO_RANGE,2.0*Openable.HAND_REACH)
	for fixture in openables:
		for cell in _cells_in(fixture.map_pointer_bounds().grow(contact)):
			cell.openables.append(fixture)
			if door_names.has(fixture):cell.corners.append(fixture)
	for prop in containers:
		var search:=Rect2(prop.position,Vector2.ZERO).grow(SEARCH_RANGE)
		var reach:=prop.survey_bounds().grow(CONTAINER_RANGE)
		for cell in _cells_in(search.merge(reach)):
			cell.containers.append(prop)
			if prop.table:cell.corners.append(prop.table)
	for prop in scenery:
		var bounds:Rect2=prop.survey_bounds()
		for cell in _cells_in(bounds.grow(INFO_RANGE)):
			cell.scenery.append(prop)
		if not prop is SceneFurnishing:continue
		for cell in _cells_in(bounds.grow(Actor.Footprint.CONTACT_REACH)):
			if prop.kind in SceneFurnishing.TABLES:cell.corners.append(prop)
			elif prop.kind=="service":cell.screws.append(prop)
	for vent in ducts:
		for cell in _cells_in(Rect2(vent.position,Vector2.ZERO).grow(INFO_RANGE)):
			cell.ducts.append(vent)
	for wall:Rect2 in $Floor.walls:
		for cell in _cells_in(wall.grow(INFO_RANGE)):
			cell.walls.append(wall)
	for gate in readers:
		for reader:AccessDoor.Reader in [gate.front,gate.back]:
			var reach:=reader.global_transform*Rect2(Vector2.ZERO,Vector2.ZERO).grow(Actor.Footprint.CONTACT_REACH)
			for cell in _cells_in(reach):
				cell.readers.append(reader)

func _push_doors(motion: Vector2) -> void:
	super(motion)
	if motion.is_zero_approx(): return
	var hit: KinematicCollision2D
	for prop in _nearby().scenery:
		if not prop is Stool or prop == player.seat: continue
		if not hit:
			hit = player.move_and_collide(motion, true)
			if not hit: return
			if hit.get_collider() is Stool:
				if motion.dot(hit.get_normal()) < 0.0:
					hit.get_collider().push(hit.get_remainder())
				return
			if hit.get_collider() != $Floor and not door_names.has(hit.get_collider()): return
		# A wedged seat is narrower than the player. Allow the last nudge past the jamb.
		var offset: Vector2 = prop.global_position - player.global_position
		if offset.length() <= player.RIM_RADIUS + prop.radius + 3.0 and offset.normalized().dot(motion.normalized()) > 0.95:
			prop.push(motion)
			return

func _stool_shifted(previous: Rect2, stool: Stool) -> void:
	if stool == player.seat: player.sync_seat()
	var bounds := stool.survey_bounds()
	var before := MapFloor.cells_in(previous.grow(INFO_RANGE))
	var after := MapFloor.cells_in(bounds.grow(INFO_RANGE))
	for cell in before:
		if cell not in after:
			_nearby_cells[cell].scenery.erase(stool)
	if before != after:
		for cell in _cells_in(bounds.grow(INFO_RANGE)):
			if stool not in cell.scenery: cell.scenery.append(stool)
	perception.fixture_moved(stool, bounds)
	if previous.intersects(bounds):
		$PatrolEncounter._panel_moved(previous.merge(bounds), stool.collision_layer)
	else:
		$PatrolEncounter._panel_moved(previous, stool.collision_layer)
		$PatrolEncounter._panel_moved(bounds, stool.collision_layer)

func _nearby_fixture(action_target:Node2D)->Variant:
	if action_target is ThinHook or action_target is SceneFurnishing:return action_target
	if action_target and action_target.get_parent() is Fixture:return action_target.get_parent()
	if action_target is Fixture:return action_target
	var nearby:=_nearby()
	for reader in nearby.readers:
		if reader.in_front(player):return reader
	if not action_target and current.has("duct"):return current.duct
	if not action_target and current.has("prop"):
		var site := nearby_crevice()
		return site if site else current.prop
	var native:Variant=super(action_target)
	if native!=null and not native is Rect2:return native
	var closest:Node2D=null
	var best:=INFO_RANGE
	for prop in nearby.scenery:
		var bounds:Rect2=prop.survey_bounds()
		var at:=player.position.clamp(bounds.position,bounds.end)
		var distance:=player.position.distance_to(at)
		if distance<best and perception.target_anchor(prop,bounds)!=Vector2.INF:
			closest=prop
			best=distance
	if closest:return closest
	if native!=null:return native
	for wall in nearby.walls:
		var distance:=player.position.distance_to(player.position.clamp(wall.position,wall.end))
		if distance<=best and perception.target_anchor(wall,wall)!=Vector2.INF:
			best=distance
			native=wall
	return native

func candidates()->Dictionary:
	var best:Dictionary={}
	var dist:=CONTAINER_RANGE
	var p:=player.global_position
	var nearby:=_nearby()
	for prop in nearby.containers:
		var contact:=prop.nearest(p)
		var d:=contact.distance_to(p)
		if d<dist and $RoomSight.clear_between(p,contact):
			dist=d
			best={"prop":prop}
	for vent in nearby.ducts:
		var d:=p.distance_to(vent.global_position)
		if d<dist and d<=INFO_RANGE and vent.in_front(p) and vent.aligned(p) and $RoomSight.clear_between(p,vent.global_position):
			dist=d
			best={"duct":vent}
	return best

func _report_open(fixture:Openable)->void:
	var box:=fixture.get_parent() as Fixture
	if not box:
		super(fixture)
	elif (fixture.is_gripped() or (box.passcode and fixture.opened)) and not player.being_escorted:
		player.action_reported.emit(("打开了%s" if fixture.opened else "关上了%s") % box.title(),&"open")

func _handle_name(fixture:Openable)->String:
	if fixture.get_parent() is Fixture:return "柜门把手"
	return super(fixture)

func _nearest_interaction(pointer_world:Vector2,precise:bool)->Node2D:
	# Release the player's latch before considering a pickup at the same spot.
	for prop in _nearby().scenery:
		if not prop is ThinHook or not prop.attached_to(player):continue
		if pointer_world!=Vector2.INF and not prop.survey_bounds().grow(2).has_point(pointer_world):continue
		if interaction_slot(prop)==ThinHook.RELEASE_SLOT:return prop
	var native:=super(pointer_world,precise)
	if player.restraint_controls:return native
	var preferred:=native.get_parent() if native else null
	if native and not preferred is Fixture:
		# Only a deliberate list selection can take priority over a nearby drop.
		if pointer_world!=Vector2.INF or not _chosen_loot or native not in pickup_choices:return native
		preferred=contents_panel.source
		if not preferred or _chosen_loot not in preferred.loot:return native
	if not native:
		for prop in _nearby().scenery:
			if not prop is ThinHook and not prop is Stool and not (prop is SceneFurnishing and prop.kind=="monitor-console"):continue
			if pointer_world!=Vector2.INF and not prop.survey_bounds().grow(2).has_point(pointer_world):continue
			if interaction_slot(prop)>=0:return prop
	var best:Fixture
	var best_item:Actor.Item
	var origin:=player.global_position
	# A deliberate handle click still closes an open box. The action key searches it first.
	if native and pointer_world!=Vector2.INF and native.points_at_handle(pointer_world):return native
	var distance:=INF
	for prop in _nearby().containers:
		if native and pointer_world==Vector2.INF and preferred!=prop:continue
		if not prop.door.opened or prop.global_position.distance_squared_to(origin)>SEARCH_RANGE**2:continue
		var item:=_search_candidate(prop)
		if not item:continue
		for i in Fixture.CONTACTS[prop.kind].size():
			var at:=prop.to_global(Fixture.CONTACTS[prop.kind][i])
			var d:=origin.distance_squared_to(at)
			if d>=distance or (pointer_world!=Vector2.INF and prop.display_contact(at).distance_squared_to(pointer_world)>7.0**2):continue
			if accessible_slot(prop,at,item)<0:continue
			best=prop
			best_item=item
			best.selected_contact=i
			distance=d
	if best and best_item!=_box_item(best):_chosen_loot=best_item
	return best if best else native

func _box_item(box:Fixture)->Actor.Item:
	if box.loot.is_empty():return null
	return _chosen_loot if _chosen_loot and _chosen_loot in box.loot else box.loot.front()

func _search_candidate(box:Fixture)->Actor.Item:
	var preferred:=_box_item(box)
	# Only a matching stack can be taken when an ordinary item won't fit.
	var checked:=false
	for item in box.loot:
		if item==preferred or not item.stackable() or player.inventory.stack_slot(item)<0:continue
		if not checked and _listed_slot(box,preferred)>=0:return preferred
		checked=true
		if _listed_slot(box,item)>=0:return item
	return preferred

func _interaction_item(target:Node2D,slot:int)->Actor.Item:
	if target is Fixture:return _box_item(target)
	return super(target,slot)

func _contents_input(event:InputEvent)->void:
	if event is InputEventMouseButton and cycle_pickup_wheel(event,contents_panel.source):
		contents_panel.accept_event()

func _cycle_target(target:Node2D,step:int,scope:Node2D)->bool:
	var box:=contents_panel.source
	if not box or (scope and scope!=box) or (target!=box and target not in pickup_choices):
		return super(target,step,scope)
	# Wheel stays in its list. The keyboard walks the ground pile, then the open box.
	var ground:=0 if scope else pickup_choices.size()
	var count:=ground+box.loot.size()
	var start:=ground+box.loot.find(_box_item(box)) if target==box else pickup_choices.find(target)
	if scope and target!=box:start=-1 if step>0 else count
	for offset in range(1,count+1):
		var index:=posmod(start+step*offset,count)
		if index==start:return false
		if index<ground:
			_chosen_loot=null
			_chosen_pickup=pickup_choices[index]
			return true
		var item:=box.loot[index-ground]
		if _listed_slot(box,item)>=0:
			_chosen_pickup=null
			_chosen_loot=item
			return true
	return false

func accessible_slot(prop:Fixture,at:Vector2,item:Actor.Item=null)->int:
	var slot:=prop.search_slot(player,at,item if item else _box_item(prop))
	if slot<0 or not $RoomSight.clear_between(player.global_position,at):return -1
	return slot if prop.clear_to(player,at) else -1

func interaction_slot(target:Node2D,nudge:=false)->int:
	if target is SceneFurnishing:
		if nudge or player.locked or player.restraint_controls:return -1
		if target is Stool:
			if get_tree().paused or not player.can_sit_on(target):return -1
			for door in _local_openables():
				if door in door_names and door.blocks_seat(target.global_position, target.radius):return -1
			return 0
		if target.kind!="monitor-console":return -1
		if $PatrolEncounter.security.command>=0 or get_tree().paused:return -1
		var bounds:Rect2=target.survey_bounds()
		var at:=player.global_position.clamp(bounds.position,bounds.end)
		return 0 if player.global_position.distance_to(at)<=INFO_RANGE and $RoomSight.clear_between(player.global_position,at) else -1
	if target is ThinHook:
		if nudge or player.locked or player.restraint_controls or target.is_queued_for_deletion():return -1
		if player.posture_target>=0 or get_tree().paused:return -1
		if target.can_release(player):return ThinHook.RELEASE_SLOT
		return 0 if target.can_use(player) else -1
	if target is Fixture:
		var at:Vector2=target.interaction_point()
		if nudge or player.locked or player.restraint_controls:return -1
		return accessible_slot(target,at)
	return super(target,nudge)

func _hold_duration(target:Node2D,slot:int,nudge:=false)->float:
	if target is ThinHook or target is SceneFurnishing:return 0.0
	if target is Fixture:return 1.05*player.action_time_factor()
	return super(target,slot,nudge)

func _interaction_line(target:Node2D,slot:int,cue:StringName,done:bool)->String:
	if target is Fixture:return ("已搜空%s" if done else "正在搜索%s") % target.title()
	if cue==&"unlock" and target.get_parent() is Fixture:
		return ("你解开了%s的锁" if done else "你正在尝试解开%s的锁") % target.get_parent().title()
	return super(target,slot,cue,done)

func _finish_interaction(target:Node2D,slot:int,source:StringName,displacement:=Vector2.ZERO,nudge:=false)->bool:
	if target is Openable and not target.passcode.is_empty():
		if get_tree().paused or nudge or slot<0 or interaction_slot(target)!=slot:return false
		var keypad:=preload("res://factory/vault_keypad.gd").new()
		keypad.stage=self
		keypad.door=target
		keypad.wrong_code.connect($PatrolEncounter.trigger_alarm.bind(target.interaction_point()))
		ui.add_child(keypad)
		return true
	if target is SceneFurnishing:
		if slot!=0 or interaction_slot(target,nudge)!=slot:return false
		if target is Stool:
			player.sit_on(target)
			return true
		var terminal:=preload("res://factory/security_terminal.gd").new()
		terminal.security=$PatrolEncounter.security
		ui.add_child(terminal)
		return true
	if target is ThinHook:
		if slot<0 or interaction_slot(target,nudge)!=slot:return false
		if slot==ThinHook.RELEASE_SLOT:
			target.release()
			player.action_reported.emit("已脱钩",&"release")
			player.action_resolved.emit(true)
			return true
		var trial:=preload("res://factory/hook_trial.gd").new()
		if trial.begin(player,target):return true
		trial.free()
		return false
	if target is CabinetTrack and target.needs_crouch(player):
		return player.begin_crouch_interaction(target,null,slot,source)
	if target is Pickup and not nudge and target.item and player.can_crouch_pickup(slot,target.item.height):
		return player.begin_crouch_interaction(target,target.item,slot)
	if not target is Fixture:return super(target,slot,source,displacement,nudge)
	if slot<0 or interaction_slot(target,nudge)!=slot:return false
	if target.loot.is_empty():return false
	var item:=_box_item(target)
	# A row tap is a one-off choice. Keyboard searches advance along the list.
	if source==&"":_chosen_loot=null
	return _receive_from_box(target,item,slot)

func _listed_slot(box:Fixture,item:Actor.Item,select_contact:=false)->int:
	var slot:=-1
	var contacts:Array=Fixture.CONTACTS[box.kind]
	for i in contacts.size():
		var candidate:=accessible_slot(box,box.to_global(contacts[i]),item)
		if candidate<0 or (slot>=0 and candidate!=player.inventory.selected):continue
		slot=candidate
		if select_contact:box.selected_contact=i
		if slot==player.inventory.selected:break
	return slot

func _present_box_items(box:Fixture)->int:
	var bag:=player.inventory
	var full:=not bag.has_empty_slot()
	# Items in the same box share contact height and reach for each stack destination.
	var reachable:Dictionary[int,bool]={}
	var count:=0
	for item in box.loot:
		var stack:=bag.stack_slot(item)
		if not reachable.has(stack):reachable[stack]=_listed_slot(box,item)>=0
		if reachable[stack]:count+=1
		contents_panel.show_slot(item,reachable[stack],bag,stack)
	contents_panel.full_hint.visible=full and count==0
	return count

func _can_select_listed_item(box:Fixture,item:Actor.Item)->bool:
	if get_tree().paused or not is_processing_unhandled_input() or player.locked or player.restraint_controls or player.escape.target or aimed_spell:return false
	if bed.transferring or player.transfer_destination>=0 or player.posture_target>=0 or hold_target:return false
	if not is_instance_valid(box) or contents_panel.source!=box or not box.loot.has(item):return false
	return candidates().get("prop")==box and _can_view_contents(box)

func _inspect_listed_item(box:Fixture,item:Actor.Item)->void:
	if _can_select_listed_item(box,item):
		var locations:Dictionary[Actor.Item,String]={}
		for entry in box.loot:locations[entry]=box.title()
		$Overlay/Location.detail_window.show_items(item,locations,contents_panel,box.contact_height())

func _take_listed_item(box:Fixture,item:Actor.Item)->void:
	if not _can_select_listed_item(box,item):return
	var bag:=player.inventory
	var reason:=""
	if bag.handle_slot>=0:reason="先松开把手"
	elif not bag.has_empty_slot() and bag.stack_slot(item)<0:reason="道具栏已满"
	else:
		if _listed_slot(box,item,true)>=0:
			_chosen_loot=item
			try_interact(box,&"")
			return
		reason="先蹲下或坐下" if box.contact_height()==Actor.Item.Height.LOW and player.posture==Actor.Posture.STANDING else "够不到，调整位置或姿势"
	_blocked(reason)
	player.action_resolved.emit(false)

func _finish_crouch_pickup(request:Dictionary)->void:
	var target:Node2D=request.target if is_instance_valid(request.target) else null
	var item:Actor.Item=request.item
	var slot:int=request.slot
	var bag:=player.inventory
	var valid:=target!=null and not target.is_queued_for_deletion() and target.is_visible_in_tree()
	if valid and not player.locked and not player.restraint_controls and player.body.arm_grade==0 and bag.selected==request.selected and (not item or bag.can_receive(slot,item)):
		if target is CabinetTrack:
			if not target.has_lock and interaction_slot(target)==slot and $RoomSight.sees(target.interaction_point()) and super._finish_interaction(target,slot,request.source):
				return
		elif target is Fixture and target.loot.has(item):
			for point:Vector2 in Fixture.CONTACTS[target.kind]:
				if accessible_slot(target,target.to_global(point),item)==slot and _receive_from_box(target,item,slot):
					return
		elif target is Pickup and target.item==item and $RoomSight.sees(target.interaction_point()) and interaction_slot(target)==slot:
			if _finish_interaction(target,slot,&""):
				return
	_blocked("没能拿到物品" if item else "没能抓住把手")
	player.action_resolved.emit(false)

func _receive_from_box(target:Fixture,item:Actor.Item,slot:int)->bool:
	if player.can_crouch_pickup(slot,target.contact_height()):
		return player.begin_crouch_interaction(target,item,slot)
	if not player.inventory.receive(item,slot,player.held_height(slot),target.contact_height()):
		return false
	finish_box_pickup(target,item)
	return true

func finish_box_pickup(target:Fixture,item:Actor.Item,consumed:=false)->void:
	var index:=target.loot.find(item)
	if index<0:return
	target.loot.remove_at(index)
	if _chosen_loot==item:
		_chosen_loot=null
		if not consumed and not target.loot.is_empty():
			var next:=target.loot[mini(index,target.loot.size()-1)]
			if _listed_slot(target,next)>=0:_chosen_loot=next
	target.searched=target.loot.is_empty()
	target.item_taken.emit(item)
	if target.searched:total+=1
	target.queue_redraw()
	_refresh_counter()
	perception.observe(item)
	perception.contents_changed(target)
	if consumed:return
	player.action_reported.emit("找到%s · %s" % [item.display_name,"已搜空" if target.searched else "箱内还有物品"],&"take")
	player.action_resolved.emit(true)

func _refresh_counter()->void:
	_shown_inspection=$PatrolEncounter.inspection_seconds
	counter.display($PatrolEncounter,debug_factory,total,containers.size())

func open_map()->void:
	if escaped or get_tree().paused or player.restraint_controls or not is_processing_unhandled_input():return
	_cancel_hold()
	_show_overview()

func _show_overview()->void:
	$Sight.sync_exploration()
	$RoomSight.memory.upload()
	overview.follow(player.position,player.marker.global_rotation,player.posture)
	overview.show()
	overview.queue_redraw()
	get_tree().paused=true

func _input(event:InputEvent)->void:
	if capture_mode: return
	if get_tree().paused:return
	if event is InputEventKey and event.pressed and not event.echo and event.keycode==KEY_M:
		if player.restraint_controls:return
		open_map()
		get_viewport().set_input_as_handled()
		return
	super(event)

# Consume the intended scoot after collision has resolved. Actual velocity is zero
# when the player is already against the grille. A teleport must not count as travel.
func _advance_duct() -> void:
	var motion := _duct_motion
	_duct_motion = Vector2.ZERO
	if _duct_arrival or _blocked_duct:
		var keys := Input.get_vector("move_west","move_east","move_north","move_south")
		var stick := player.movement_stick()
		if keys.is_zero_approx() and stick.is_zero_approx() and not player.pointer_steering:
			_duct_arrival = null
			_blocked_duct = null
	if motion.is_zero_approx() or player.posture != Actor.Posture.SUPINE: return
	if player.locked or player.restraint_controls or player.posture_target >= 0 or player.escape.target: return
	if player.inventory.handle_slot >= 0 or player.transfer_destination >= 0 or hold_target: return
	var direction := motion.normalized()
	if _duct_arrival and (direction.dot(_duct_arrival.normal) > -0.5 or not _duct_arrival.touching(player)):
		_duct_arrival = null
	for vent: WallVent in _nearby().ducts:
		if not vent.opened or vent == _duct_arrival or direction.dot(vent.normal) > -0.5: continue
		if not vent.touching(player) or not $RoomSight.clear_between(player.global_position,vent.global_position): continue
		var landing: Vector2 = vent.other.landing(player)
		if landing == Vector2.INF:
			if _blocked_duct != vent: _blocked("管道出口被挡住了")
			_blocked_duct = vent
			return
		_blocked_duct = null
		_duct_arrival = vent.other
		player._interrupt_movement()
		player.global_position = landing
		# Only a successful traversal opens the far side. No extra kick or noise.
		if not _duct_arrival.opened:
			_duct_arrival.open_from_inside()
			perception.survey_changed.emit()
		player.action_reported.emit("穿过了通风管道", &"info")
		current.clear()
		camera.reset_smoothing()
		camera.force_update_scroll()
		return

func _can_view_contents(box:Fixture)->bool:
	return box and box.contents_in_front(player) and perception.target_anchor(box,box.survey_bounds())!=Vector2.INF

func _remote_target()->Loot.Remote:
	if escaped or get_tree().paused or not is_processing_unhandled_input() or player.restraint_controls or player.busy_for_spell() or aimed_spell or hold_target or player.transfer_destination>=0:
		return null
	var bag:=player.inventory
	var selected:=bag.item_at(bag.selected)
	if selected is Loot.Remote: return selected
	_sync_nearby_items()
	var nearest:GroundPickup
	for pickup in _near_pickups:
		if not pickup is GroundPickup or not pickup.item is Loot.Remote or not pickup.can_press(player): continue
		if pickup==_chosen_pickup: return pickup.item
		if not nearest or player.global_position.distance_squared_to(pickup.global_position)<player.global_position.distance_squared_to(nearest.global_position):
			nearest=pickup
	if nearest: return nearest.item
	for slot in Actor.Inventory.Slot.values():
		var held:=bag.item_at(slot)
		if held is Loot.Remote: return held
	return null

func _sync_remote()->void:
	$Overlay/Location/InventoryBar.show_remote(_remote_target(),run_seconds)

func _use_remote()->void:
	var remote:=_remote_target()
	if not remote or remote.cooldown_left(run_seconds): return
	var used:=player.apply_remote(remote.rarity==Loot.Item.Rarity.RARE,drop_rng)
	if used:
		remote.ready_at=run_seconds+remote.COOLDOWN
		_stop_absorption()
		player.voluntary_action.emit()
		_sync_remote()
	player.action_resolved.emit(used)

func _unhandled_input(event:InputEvent)->void:
	if capture_mode: return
	if event.is_action_pressed("use_remote"):
		_use_remote()
		get_viewport().set_input_as_handled()
		return
	super(event)

func _physics_process(delta:float)->void:
	_advance_duct()
	super(delta)
	_sync_remote()
	if not _pending_closures.is_empty():_close_after_custody()
	_scan_drops(delta)
	for gate in readers:
		if gate!=exit_gate:gate.advance(delta,player)
	current=candidates() if not player.locked and not player.restraint_controls else {}
	var hud:Control=$Overlay/Location
	var box:Fixture=current.get("prop")
	var previous:Fixture=contents_panel.source
	contents_panel.display(box if _can_view_contents(box) else null,hud.console.map_header.get_rect())
	if previous!=contents_panel.source and (not contents_panel.source or _chosen_loot not in box.loot):_chosen_loot=null
	if contents_panel.source:
		var searching:=hold_target==box
		var active:bool=searching or hud.prompt_target==box
		var keyboard:bool=not hud.input_device.using_touch and not hud.input_device.using_gamepad
		var options:=_present_box_items(box)
		var can_cycle:bool=options>0 and (not pickup_choices.is_empty() or (active and options>1))
		contents_panel.mark(_box_item(box) if active else null,hold_progress() if searching else -1.0,keyboard and can_cycle and not searching)
	if previous!=contents_panel.source and perception.selected>=0:
		var inspected:Variant=perception.findings[perception.selected].key
		if inspected is Fixture and (inspected==previous or inspected==contents_panel.source):
			perception.survey_changed.emit()
	if not debug_factory and _shown_inspection!=$PatrolEncounter.inspection_seconds:_refresh_counter()
	minimap.visible=not player.restraint_controls and is_processing_unhandled_input() and not hud.event_log.expanded
	minimap.position=Vector2(12,hud.console.dock.position.y-minimap.size.y-10)
	minimap.follow(player.position,player.marker.global_rotation)
	mission.visible=minimap.visible
	mission.position=minimap.position-Vector2(0,mission.size.y+4)
	if not escaped and exit_gate.to_local(player.global_position).y < -21.8*MapFloor.PLAN_SCALE and $Floor.location_at(player.position)==exit_gate.get_meta(&"room"):
		_finish_escape()

func _finish_escape()->void:
	if escaped:return
	escaped=true
	_cancel_hold()
	get_tree().paused=true
	var carried:=Progress.Cargo.new(player.inventory,exit_gate.access_code)
	if $Overlay/Location.hero_voice.moment(&"escaped"):
		report.exit_line = preload("res://factory/action_barks.gd").MOMENTS[&"escaped"]
		if player.body.is_worn(&"mouth"): report.exit_line = "唔……（出来了。）"
	report.present(player.build.progress,carried,$PatrolEncounter.alert.value,total,debug_factory)
