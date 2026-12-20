extends Control

const BuildMode := preload("res://factory/build_mode.gd")

const Build := preload("res://player/talent_build.gd")
const DebugScene := "res://pixel_top/debug_factory.tscn"
const Portrait := preload("res://factory/art/title_character.png")
const Matte := preload("res://factory/title_character.gdshader")
var character := Sprite2D.new()
var hardcore := CheckButton.new()
const AudioMenu := preload("res://factory/audio_menu.gd")
const DisplayOptions := preload("res://factory/display_options.gd")
const Device := preload("res://factory/input_device.gd")
const Finish := preload("res://factory/interface_finish.gd")
const NightSky := preload("res://factory/art/title_sky.svg")
const Dial := preload("res://factory/art/alert_dial.svg")
const Strip := preload("res://factory/shift_strip.gd")
const CoverSize := Vector2(1440, 900)

@onready var start_button: Button = $Menu/Actions/Start
@onready var debug_button: Button = $Menu/Actions/Debug
@onready var abilities: Button = $Menu/Actions/Abilities
@onready var exit_button: Button = $Menu/Exit

const Loot := preload("res://factory_loot.gd")
const Alert := preload("res://factory/alert_rules.gd")

func _ready() -> void:
	AudioMenu.Mix.route(&"Master")
	get_window().title = "魔法少女又白给了 · " + $Menu/Location.text
	character.texture = Portrait
	character.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	character.flip_h = true
	character.material = ShaderMaterial.new()
	character.material.shader = Matte
	add_child(character)
	move_child(character, 0)
	resized.connect(_layout_cover)
	_layout_cover()
	var resolution := DisplayOptions.new()
	resolution.position = Vector2(78, 796)
	resolution.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	resolution.add_theme_color_override("font_color",Finish.Quiet)
	resolution.add_theme_stylebox_override("normal",Finish.box(Color("#161d34"),Color("#444966"),12,4,5))
	resolution.add_theme_stylebox_override("hover",Finish.box(Finish.Plate,Finish.Highlight,12,4,5))
	$Menu.add_child(resolution)
	if OS.has_feature("android"):
		_add_compat_switch()
	var switch := preload("res://factory/marker_switch.gd").new()
	switch.position = Vector2(328,796)
	switch.size = Vector2(136,38)
	switch.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	$Menu.add_child(switch)
	var load_button := Button.new()
	load_button.name = "Load"
	load_button.text = "读取存档"
	load_button.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	load_button.pressed.connect(_open_saves)
	$Menu.add_child(load_button)
	var row := HBoxContainer.new()
	row.position = Vector2(78,563)
	row.add_theme_constant_override("separation",20)
	$Menu.add_child(row)
	var caption := Label.new()
	caption.text = "初始警戒"
	var slider := HSlider.new()
	slider.custom_minimum_size = Vector2(275,40)
	slider.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	slider.accessibility_name = caption.text
	for state in ["grabber","grabber_highlight"]:
		slider.add_theme_icon_override(state,Dial)
	slider.add_theme_stylebox_override("slider",Finish.box(Color("#434b73"),Color.TRANSPARENT,0,3,3))
	var track := Finish.box(Finish.Highlight,Color.TRANSPARENT,0,3,3)
	slider.add_theme_stylebox_override("grabber_area",track)
	slider.add_theme_stylebox_override("grabber_area_highlight",track)
	slider.draw.connect(func():
		for threshold in [20,40,70]:
			var x := roundf(12+(slider.size.x-24)*threshold/100.0)
			slider.draw_line(Vector2(x,slider.size.y/2+9),Vector2(x,slider.size.y/2+14),Finish.Quiet,1)
	)
	slider.step = 1
	slider.max_value = 100
	var number := SpinBox.new()
	number.custom_minimum_size.x = 86
	var field := number.get_line_edit()
	field.alignment = HORIZONTAL_ALIGNMENT_CENTER
	field.add_theme_stylebox_override("normal",Finish.box(Color("#12172e"),Color("#5b617f"),4,4,5))
	field.add_theme_font_size_override("font_size",19)
	field.add_theme_color_override("font_color",Finish.Paper)
	number.max_value = 100
	var level := Label.new()
	for control in [caption,slider,number,level]:
		control.add_theme_font_size_override("font_size",20)
		control.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
		row.add_child(control)
	var bonus := Label.new()
	bonus.name = "MediaBonus"
	bonus.position = Vector2(78,603)
	bonus.add_theme_font_size_override("font_size",16)
	bonus.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	$Menu.add_child(bonus)
	Alert.hardcore_requested = false
	hardcore.name = "Hardcore"
	hardcore.text = "硬核模式"
	hardcore.position = Vector2(78,631)
	hardcore.size = Vector2(154,40)
	hardcore.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	hardcore.add_theme_font_size_override("font_size",19)
	hardcore.add_theme_color_override("font_color",Finish.Print)
	hardcore.add_theme_color_override("font_pressed_color",Finish.Gold)
	hardcore.add_theme_color_override("font_disabled_color",Finish.Quiet)
	hardcore.mouse_default_cursor_shape = CURSOR_POINTING_HAND
	Device.bind_menu_accept(hardcore)
	$Menu.add_child(hardcore)
	var rule := Finish.label("",16,Finish.Quiet)
	rule.position = Vector2(250,631)
	rule.size = Vector2(400,40)
	rule.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	rule.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	$Menu.add_child(rule)
	hardcore.toggled.connect(func(enabled: bool):
		rule.add_theme_color_override("font_color",Finish.Gold if enabled else Finish.Quiet)
	)
	number.share(slider)
	slider.value_changed.connect(func(amount:float):
		Alert.initial = int(amount)
		var tier := Alert.tier_for(Alert.initial)
		hardcore.disabled = tier < 2
		if hardcore.disabled: hardcore.button_pressed = false
		rule.text = "初始警戒达到 40 可开启" if hardcore.disabled else "无法存档　·　罕见、稀有掉率 ×2"
		hardcore.accessibility_description = rule.text
		var rates := Loot.media_bonus(Alert.initial)
		bonus.text = "资料与录像带　罕见 +%s%%　稀有 +%s%%" % [String.num(rates.x / 100.0,2),String.num(rates.y / 100.0,2)]
		bonus.add_theme_color_override("font_color",Finish.Gold if amount > 0 else Finish.Quiet)
		level.text = Alert.NAMES[tier]
		level.add_theme_color_override("font_color",Strip.Tones[tier])
		track.bg_color = Strip.Tones[tier]
	)
	slider.value_changed.emit(0.0)

	start_button.get_node("Arrow").add_theme_color_override("font_color",Finish.Ink)
	_style_button(start_button, true)
	if BuildMode.allows_tools():
		_style_button(debug_button, false)
		debug_button.pressed.connect(_launch.bind(DebugScene))
	else:
		debug_button.free()
		debug_button = null
	exit_button.set_anchors_and_offsets_preset(Control.PRESET_TOP_LEFT)
	for action: Button in [load_button, exit_button]:
		action.position = Vector2(468 if action == load_button else 562,792)
		action.add_theme_font_size_override("font_size",18)
		_style_button(action, false)
		action.size = Vector2(91,46)
	_style_button(abilities, false)
	var capture_button := Button.new()
	capture_button.name = "CaptureMode"
	capture_button.text = "抓捕模式 · 试玩"
	capture_button.position = Vector2(78, 744)
	capture_button.size = Vector2(240, 44)
	capture_button.add_theme_font_override("font", $Menu/Location.get_theme_font("font"))
	capture_button.add_theme_font_size_override("font_size", 19)
	capture_button.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_style_button(capture_button, false)
	$Menu.add_child(capture_button)
	capture_button.pressed.connect(func(): get_tree().change_scene_to_file("res://pixel_top/capture_mode.tscn"))
	var audio := Button.new()
	audio.name = "Audio"
	audio.text = "音量"
	audio.position = Vector2(292,58)
	audio.size = Vector2(108,50)
	audio.alignment = HORIZONTAL_ALIGNMENT_RIGHT
	audio.add_theme_font_override("font", $Menu/Location.get_theme_font("font"))
	audio.add_theme_font_size_override("font_size", 22)
	audio.mouse_default_cursor_shape = CURSOR_POINTING_HAND
	_style_button(audio, false)
	$Menu.add_child(audio)
	audio.draw.connect(func(): AudioMenu.speaker(audio, Vector2(26,25), AudioServer.is_bus_mute(0), Finish.Highlight))
	audio.pressed.connect(_open_audio.bind(audio))
	_guide_link("图鉴", 403, false)
	_guide_link("帮助", 530, true)
	abilities.pressed.connect(_open_abilities)
	start_button.pressed.connect(_launch.bind(ProjectSettings.get_setting_with_override("application/run/play_scene")))
	exit_button.pressed.connect(func(): get_tree().quit())
	start_button.grab_focus()
	Finish.reveal($Menu)
	if get_tree().has_meta(&"load_error"):
		_open_saves()

func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_GO_BACK_REQUEST:
		if $Menu.visible:
			get_tree().quit()
		else:
			Device.navigate_back(get_viewport())

func _add_compat_switch() -> void:
	var button := CheckButton.new()
	button.name = "PortraitCompat"
	button.position = Vector2(78,792)
	button.size = Vector2(240,46)
	button.text = "立绘兼容模式"
	button.add_theme_font_override("font",$Menu/Location.get_theme_font("font"))
	button.add_theme_font_size_override("font_size",19)
	button.add_theme_stylebox_override("normal",Finish.box(Color("#161d34"),Color("#444966"),12,4,5))
	button.button_pressed = DisplayOptions.portrait_compat
	button.toggled.connect(func(enabled: bool):
		DisplayOptions.portrait_compat = enabled
		if not DisplayOptions.store_option("portrait","compatibility",enabled):
			push_warning("Could not save portrait compatibility mode.")
	)
	$Menu.add_child(button)

func _open_audio(origin: Button) -> void:
	$Menu.hide()
	var menu := AudioMenu.new()
	menu.closed.connect(func(): $Menu.show(); origin.queue_redraw(); origin.grab_focus())
	add_child(menu)

func _open_saves() -> void:
	$Menu.hide()
	var menu := preload("res://factory/save_menu.gd").new()
	menu.closed.connect(func(): $Menu.show(); $Menu/Load.grab_focus())
	add_child(menu)
	if get_tree().has_meta(&"load_error"):
		menu.message.text = get_tree().get_meta(&"load_error")
		get_tree().remove_meta(&"load_error")

func _launch(scene: String) -> void:
	if scene == DebugScene and not BuildMode.allows_tools(): return
	if scene != DebugScene or Build.new().sensitivity_remaining() != 0:
		_open_abilities(scene)
	else:
		get_tree().change_scene_to_file(scene)

func _open_abilities(scene := "") -> void:
	$Menu.hide()
	var window := preload("res://factory/talent_menu.gd").new()
	window.launch_after_save = not scene.is_empty()
	var origin := abilities if scene.is_empty() else (debug_button if scene == DebugScene else start_button)
	var restore := func():
		$Menu.show()
		origin.grab_focus()
	window.closed.connect(restore)
	if not scene.is_empty():
		window.saved.connect(func():
			Alert.hardcore_requested = scene != DebugScene and hardcore.button_pressed
			window.closed.disconnect(restore)
			get_tree().change_scene_to_file.call_deferred(scene)
		)
	add_child(window)

func _guide_link(caption: String, x: int, help: bool) -> void:
	var button := Button.new()
	button.name = "Help" if help else "Catalog"
	button.text = caption
	button.position = Vector2(x,58)
	button.size = Vector2(115,50)
	button.alignment = HORIZONTAL_ALIGNMENT_RIGHT
	button.add_theme_font_override("font", $Menu/Location.get_theme_font("font"))
	button.add_theme_font_size_override("font_size", 22)
	button.mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
	_style_button(button, false)
	$Menu.add_child(button)
	button.draw.connect(func():
		var tint := Finish.Highlight
		if help:
			button.draw_arc(Vector2(29,25),11,0,TAU,40,tint,1.8,true)
			button.draw_string(button.get_theme_font("font"), Vector2(24,32), "?", HORIZONTAL_ALIGNMENT_CENTER,10,18,tint)
		else:
			for side in [-1,1]:
				var path := PackedVector2Array()
				for point in [Vector2(0,18),Vector2(5,16),Vector2(12,16),Vector2(12,33),Vector2(5,33),Vector2(0,35),Vector2(0,18)]:
					path.append(Vector2(29 + point.x * side,point.y))
				button.draw_polyline(path,tint,1.7,true)
	)
	button.pressed.connect(_open_guide.bind(button,help))

func _open_guide(origin: Button, help: bool) -> void:
	if not $Menu.visible: return
	$Menu.hide()
	var guide := preload("res://factory/field_guide.gd").new()
	guide.start_in_help = help
	guide.closed.connect(func(): $Menu.show(); origin.grab_focus())
	add_child(guide)

func _style_button(button: Button, primary: bool) -> void:
	Device.bind_menu_accept(button)
	var secondary := button == debug_button or button == abilities
	var normal := Finish.Gold if primary else (Color("#212a46") if secondary else Color.TRANSPARENT)
	var hover := Color("#ffe9bf") if primary else Color("#bcaaff25")
	var down := Color("#dca969") if primary else Color("#ada3ee45")
	var ink := Finish.Ink if primary else Finish.Print
	var edge := Color("#6a7498") if secondary else Color.TRANSPARENT
	for state: StringName in [&"normal", &"hover", &"pressed"]:
		var fill := normal
		if state == &"hover": fill = hover
		elif state == &"pressed": fill = down
		var skin := Finish.box(fill, edge, 5 if button == exit_button or button.name == &"Load" else 18, 4, 5)
		if not primary and not secondary:
			skin.set_border_width_all(0)
		button.add_theme_stylebox_override(state, skin)
	var focus_skin := Finish.box(Color.TRANSPARENT, Finish.Gold, 3, 3, 4)
	focus_skin.draw_center = false
	focus_skin.set_border_width_all(1)
	focus_skin.set_expand_margin_all(4)
	button.add_theme_stylebox_override("focus", focus_skin)
	for color_name in ["font_color", "font_focus_color", "font_hover_color", "font_pressed_color"]:
		button.add_theme_color_override(color_name, ink)

func _layout_cover() -> void:
	# Keep the controls and their drawn details in the same coordinate space.
	var extra := size - CoverSize
	$Menu.position = (extra * Vector2(.30, .50)).round()
	var art_scale := minf(size.y / CoverSize.y, size.x / 1200.0) * .52
	character.scale = Vector2.ONE * art_scale
	var art_height := character.texture.get_height() * art_scale
	character.position = Vector2(size.x * .78, maxf(art_height * .5 + 7.0, size.y - art_height * .5))
	queue_redraw()

func _draw() -> void:
	# Crop only the sky. The dial ticks follow the circles in the sky texture.
	var cover := maxf(size.x / CoverSize.x, size.y / CoverSize.y)
	draw_set_transform((size - CoverSize * cover) * .5, 0, Vector2.ONE * cover)
	draw_texture(NightSky,Vector2.ZERO)
	var dust := RandomNumberGenerator.new()
	dust.seed = 23958
	for i in 245:
		var at := Vector2(dust.randf_range(0,1440),dust.randf_range(0,900))
		var opacity := dust.randf_range(.15,.8)
		if at.x < 670 and at.y > 219: opacity *= .24
		draw_circle(at,dust.randf_range(.45,1.45),Color("#eff1ff",opacity),true,-1,true)
	var origin := Vector2(1120,354)
	for i in 120:
		var d := Vector2.from_angle(i*TAU/120)
		draw_line(origin+d*369,origin+d*(389 if i%5==0 else 376),Color("#ebe5ff80"),1.4 if i%5==0 else 1.0,true)
	for i in 12:
		var d := Vector2.from_angle(i*TAU/12)
		Finish.spark(self,origin+d*416,12,Color("#fff2d9"))
	for at in [Vector2(687,168),Vector2(127,186),Vector2(768,585),Vector2(1355,683),Vector2(1321,57)]:
		Finish.spark(self,at,7,Color("#fff6db"))
	draw_set_transform($Menu.position, 0, Vector2.ONE)
	Finish.draw_key(self, Vector2(84,85), 14, -0.51, Finish.Gold)
	draw_line(Vector2(77, 119), Vector2(645, 119), Color("#56617e"), 1, true)
	draw_line(Vector2(77, 768), Vector2(645, 768), Finish.Edge, 1, true)
	draw_line(Vector2(80,551),Vector2(334,551),Color("#938dba"),1,true)
	draw_line(Vector2(390,551),Vector2(644,551),Color("#938dba"),1,true)
	Finish.spark(self,Vector2(362,551),16,Color("#ffe4a7"))
	for x in [344,380]:
		Finish.spark(self,Vector2(x,551),5,Finish.Highlight)
	Finish.spark(self,Vector2(588,281),25,Color("#ffdf99"))
	Finish.spark(self,Vector2(615,256),9,Finish.Paper)
	Finish.spark(self,Vector2(567,309),6,Finish.Paper)
