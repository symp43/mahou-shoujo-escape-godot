extends Node2D

const Stool := preload("res://pixel_top/stool.gd")
const Playfield := preload("res://factory/playfield.gd")
const Shapes := preload("res://factory/sight_geometry.gd")
const ExploredMap := preload("res://factory/explored_map.gd")
const FogShader := preload("res://factory/exploration_fog.gdshader")
const FOG := Color("#171d26")
const REGION_SIZE := 192.0
var memory := ExploredMap.new()
var exposed: Array[PackedVector2Array] = []
var exposed_bounds: Array[Rect2] = []
var _shadows: Array[PackedVector2Array] = []
var _solids: Array[PackedVector2Array] = []
var _cover_layers := PackedByteArray()
var _bed_index := -1
var _solid_bounds: Array[Rect2] = []
var _region_bounds: Array[Rect2] = []
var _all_indices: Array
var _solid_regions: Dictionary[Vector3i, Array] = {}
var show_known_walls := false
var _known_walls: Dictionary = {}
var _visible_known_walls: Array[int] = []
var _wall_view := Rect2()
var _view_walls: Array[int] = []
var _wall_count := 0
var _view_dirty := true
var _view := Rect2()
var _eye := Vector2.INF
## Optional rendering observer. Gameplay actor remains the original Player.
var view_observer: Node2D
var revision := 0
var cover_revision := 0
@onready var actor: Node2D = $"../Player"
@onready var floor_plan = $"../Floor"
@onready var doors = $"../Doors"

func _ready() -> void:
	memory.setup(floor_plan.view_bounds())
	var fog := ShaderMaterial.new()
	fog.shader = FogShader
	fog.set_shader_parameter("explored", memory.texture)
	var bounds := memory.bounds
	fog.set_shader_parameter("map_bounds", Vector4(bounds.position.x, bounds.position.y, bounds.size.x, bounds.size.y))
	material = fog
	for wall: Rect2 in floor_plan.walls:
		_add_solid(floor_plan.global_transform * Shapes.rectangle(wall))
	_wall_count = _solids.size()
	for door in doors.get_children():
		# The first polygon is the moving leaf. Any remaining polygons are fixed jambs.
		var leaf_index := _solids.size()
		for solid: PackedVector2Array in door.sight_solids():
			_add_solid(solid)
		_watch_leaf(leaf_index, door)
	_all_indices = range(_solids.size())

func _watch_leaf(index: int, door: Node2D) -> void:
	_region_bounds[index] = door.map_pointer_bounds()
	door.panel_moved.connect(_door_moved.bind(index, door))

# Called once after the stage has placed the furniture and installed the cabinet doors.
func index_cover(containers: Array, scenery: Array, bed: Node2D) -> void:
	for prop in containers + scenery:
		if not prop is StaticBody2D or not prop.collision_layer:
			continue
		if prop is Stool:
			prop.shifted.connect(_stool_shifted.bind(_solids.size(), prop))
		_add_solid(Shapes.rectangle(prop.survey_bounds()), prop.collision_layer)
	for box in containers:
		if box.door and box.door.has_method("sight_leaf"):
			var index := _solids.size()
			_add_solid(box.door.sight_leaf(), box.collision_layer)
			_watch_leaf(index, box.door)
	# The bed casts a shadow behind it, but a character on its surface is visible.
	_bed_index = _solids.size()
	_add_solid(bed.global_transform * bed.surface, bed.CORNER_HEIGHT)
	_all_indices = range(_solids.size())
	_solid_regions.clear()
	cover_revision += 1

func _stool_shifted(_previous: Rect2, index: int, stool: Stool) -> void:
	var bounds: Rect2 = stool.survey_bounds()
	_solids[index] = Shapes.rectangle(bounds)
	_solid_bounds[index] = bounds
	cover_revision += 1
	# Keep a conservative envelope for short pushes. Rays still use the exact bounds.
	if _region_bounds[index].encloses(bounds): return
	var previous := _region_bounds[index]
	var region := bounds.grow(REGION_SIZE * 0.25)
	_region_bounds[index] = region
	for key: Vector3i in _solid_regions.keys():
		var area := Rect2(Vector2(key.x, key.y) * key.z, Vector2.ONE * key.z).grow(key.z)
		if area.intersects(previous, true) != area.intersects(region, true):
			_solid_regions.erase(key)

func _door_moved(index: int, door: Node2D) -> void:
	cover_revision += 1
	var leaf: PackedVector2Array = door.sight_leaf()
	_solids[index] = leaf
	_solid_bounds[index] = Shapes.bounds(leaf)
	# A distant door still affects patrols and rays, but not the player's last view.
	if not _cover_layers[index] and not _view_dirty and _region_bounds[index].intersects(_view.expand(_eye), true):
		_view_dirty = true

func view() -> Rect2:
	return get_canvas_transform().affine_inverse() * Playfield.rect(get_viewport_rect().size)

func sync(viewport := view()) -> void:
	var eye := view_observer.global_position if is_instance_valid(view_observer) else actor.global_position
	if not _view_dirty and viewport == _view and eye == _eye:
		return
	_view_dirty = false
	_view = viewport
	_eye = eye
	_shadows.clear()
	exposed = _visible_parts(eye, Shapes.rectangle(viewport), true)
	revision += 1
	queue_redraw()

func view_from(eye: Vector2, outline: PackedVector2Array, eye_height := 0) -> Array[PackedVector2Array]:
	return _visible_parts(eye, outline, false, eye_height)

func _add_solid(polygon: PackedVector2Array, layers := 0) -> void:
	_solids.append(polygon)
	_cover_layers.append(layers)
	var bounds := Shapes.bounds(polygon)
	_solid_bounds.append(bounds)
	_region_bounds.append(bounds)

# A cell and its eight neighbors cover local queries. Keep wall order for clipping.
# Index the full door sweep once. Queries still test the exact current leaf.
func _indices_for(bounds: Rect2) -> Array:
	# Short interaction rays need far fewer candidates than a full viewport.
	var span := maxf(bounds.size.x, bounds.size.y)
	var step := REGION_SIZE * 0.25 if span <= REGION_SIZE * 0.5 else REGION_SIZE
	var cell := (bounds.get_center() / step).floor()
	var key := Vector3i(int(cell.x), int(cell.y), int(step))
	var area := Rect2(cell * step, Vector2.ONE * step).grow(step)
	if not area.encloses(bounds):
		return _all_indices
	if _solid_regions.has(key):
		return _solid_regions[key]
	var indices: Array[int] = []
	for i in _region_bounds.size():
		if area.intersects(_region_bounds[i], true):
			indices.append(i)
	_solid_regions[key] = indices
	return indices

# Zero layers are walls and doors. Unheighted queries keep the player's original sight.
func _blocks_view(index: int, eye_height: int) -> bool:
	return _cover_layers[index] == 0 or (_cover_layers[index] & eye_height) != 0

func _visible_parts(eye: Vector2, outline: PackedVector2Array, record_shadows: bool, eye_height := 0) -> Array[PackedVector2Array]:
	var parts := Shapes.new([outline])
	var bounds := parts.boxes[0].expand(eye)
	for index: int in _indices_for(bounds):
		if parts.pieces.is_empty() and not record_shadows:
			break
		if not _solid_bounds[index].intersects(bounds, true) or not _blocks_view(index, eye_height):
			continue
		var solid := _solids[index]
		if index == _bed_index and Geometry2D.is_point_in_polygon(eye, solid):
			continue
		if not record_shadows and index != _bed_index:
			parts.subtract(solid, _solid_bounds[index])
		for i in solid.size():
			var a := solid[i-1]
			var b := solid[i]
			if (b-a).cross(eye-a) <= 0.00001:
				continue
			# Beyond the exit face and between its two sight rays. The near wall cap
			# and the leaf itself remain inspectable from either side.
			var shadow := Shapes.clip_edge(outline, b, a)
			shadow = Shapes.clip_edge(shadow, eye, a)
			shadow = Shapes.clip_edge(shadow, b, eye)
			if not shadow.is_empty():
				if record_shadows:
					_shadows.append(shadow)
				parts.subtract(shadow, Shapes.bounds(shadow))
	if record_shadows:
		exposed_bounds = parts.boxes
		# Rect2.has_point excludes the right and bottom edges.
		for i in exposed_bounds.size():
			exposed_bounds[i] = exposed_bounds[i].grow(0.001)
	return parts.pieces

func sees(point: Vector2) -> bool:
	if is_instance_valid(view_observer):
		# Original interactions still use the player's own line of sight.
		var origin := actor.global_position
		var bounds := Rect2(origin - Vector2.ONE * 32.0, Vector2.ONE * 64.0)
		if not bounds.has_point(point):
			return false
		for part in _visible_parts(origin, Shapes.rectangle(bounds), false):
			if Geometry2D.is_point_in_polygon(point, part):
				return true
		return false
	sync()
	return _view.has_point(point) and contains_exposed_point(point)

# Call after sync when sampling several points in the same view.
func contains_exposed_point(point: Vector2) -> bool:
	for i in exposed.size():
		if exposed_bounds[i].has_point(point) and Geometry2D.is_point_in_polygon(point, exposed[i]):
			return true
	return false

func clear_between(origin: Vector2, target: Vector2, eye_height := 0) -> bool:
	var bounds := Rect2(origin, Vector2.ZERO).expand(target)
	for i: int in _indices_for(bounds):
		if not bounds.intersects(_solid_bounds[i], true) or not _blocks_view(i, eye_height):
			continue
		var polygon := _solids[i]
		if Geometry2D.is_point_in_polygon(origin, polygon) or Geometry2D.is_point_in_polygon(target, polygon):
			if i == _bed_index:
				continue
			return false
		for j in polygon.size():
			if Geometry2D.segment_intersects_segment(origin, target, polygon[j - 1], polygon[j]) != null:
				return false
	return true

func _process(_delta: float) -> void:
	sync()

# The survey and fog share this list. Only the viewport can change which fixed walls intersect.
func wall_indices_in(view := _view) -> Array[int]:
	if view == _wall_view:
		return _view_walls
	_wall_view = view
	_view_walls.clear()
	for i: int in _indices_for(view):
		if i >= _wall_count:
			break
		if _solid_bounds[i].intersects(view):
			_view_walls.append(i)
	return _view_walls

# Once any explored texel touches a wall, let the entire wall surface show
# through architectural fog. This does not reveal floor or change line of sight.
func refresh_known_walls() -> void:
	if not show_known_walls:
		return
	_visible_known_walls.clear()
	for i in wall_indices_in(_view):
		if not _known_walls.has(i):
			if memory.anchor(_solids[i]) == Vector2.INF:
				continue
			_known_walls[i] = true
		_visible_known_walls.append(i)
	queue_redraw()

func _draw() -> void:
	draw_set_transform_matrix(global_transform.affine_inverse())
	if _visible_known_walls.is_empty():
		Shapes.paint_regions(self, _shadows, FOG)
		return
	var polygons: Array[PackedVector2Array] = []
	for shadow in _shadows:
		var parts := Shapes.new([shadow])
		var bounds := parts.boxes[0]
		for i in _visible_known_walls:
			if bounds.intersects(_solid_bounds[i]):
				parts.subtract(_solids[i], _solid_bounds[i])
				if parts.pieces.is_empty():
					break
		polygons.append_array(parts.pieces)
	Shapes.paint_regions(self, polygons, FOG)
