extends Area2D
## 可放置区域（一格 = 64×64）。原来铺在 TileMapLayer 里当 floor_slot 瓦片，
## 现改成独立场景：子节点 slot 是塔位基座，靠**帧动画**做白点脉冲。
##
## 玩法上：关卡里摆几个实例就代表哪几格能建塔 —— base_level.gd 会把
## "placeableArea" 组里的每个实例换算成网格坐标填进 allowArea。
##
## ── 白点 → 黄点的呼吸 ──
## 贴图里白点（#FFFFFF）按 4 帧混到金黄（#FFC61A）再混回来：
##   `sprite/tile/floor_slot_pulse_1..4.png`（强度 0 / 0.5 / 1 / 0.5）
## 由 `sprite/tile/floor_slot_frames.tres` 串成 "default" 动画循环播放。
## 速度由 dotCycleSec 控制 —— 想让变化更慢就把它调大。
##
## ⚠️ 2026-11 改动：**原来的 palette_swap 着色器方案已停用**。
##    之前是靠 `palette_swap.gdshader` 的色槽 1 在运行时混色（blend_1），
##    现在改成烘焙好的 4 帧贴图 —— 少一个 ShaderMaterial、少了每格一个 `_process`，
##    同一片区域也不会再因为时钟相位不同而参差不齐。
##    旧代码保留在下面（已注释），需要回退时照原样解开即可。

@onready var slot: AnimatedSprite2D = get_node_or_null("Slot")

@export var snapToGrid: bool = true ## 进场景时把节点对齐到所在格子的中心
@export var color: Color = Color("d299b36b")
@export var isShow: bool = false: ## 调试：把本格高亮出来（map.gd 取消选中时会关掉）
	set(value):
		isShow = value
		queue_redraw()

## 白点变黄再变回来的一个完整来回要多久（秒）。★ 调大 = 变化更慢。
## 现在直接换算成帧动画的播放速度（4 帧 / dotCycleSec）。
@export var dotCycleSec: float = 4.0
## 是否参与呼吸（关掉 = 停在第一帧的纯白）
@export var dotPulse: bool = true


func _ready() -> void:
	if snapToGrid:
		snapToCell()
	playSlot()
	# set_process(dotPulse)   # ← 旧方案：靠 _process 每帧推 shader 的 blend_1
	applyPulseState(dotPulse)


func setDotPulse(on: bool) -> void:
	dotPulse = on
	applyPulseState(on)
	# ── 旧方案（shader）──
	# set_process(on)
	# if not on and slot != null:
	# 	var mat: ShaderMaterial = slot.material as ShaderMaterial
	# 	if mat != null:
	# 		mat.set_shader_parameter("blend_1", 0.0)


## 帧动画方案下，"是否脉冲"= 播放 / 停在第 1 帧（纯白）。
func applyPulseState(on: bool) -> void:
	if slot == null:
		return
	if on:
		playSlot()
		return
	slot.stop()
	slot.frame = 0


## 帧动画不会自己跑（AnimatedSprite2D 的 autoplay 留空），这里替它起跑；
## 动画名对不上时静默跳过，避免 play() 报错刷屏
func playSlot() -> void:
	if slot == null or slot.sprite_frames == null:
		return
	if slot.sprite_frames.has_animation(slot.animation):
		applyCycleSpeed()
		slot.play()


## 把 dotCycleSec 换算成帧动画速度（帧数 / 周期）。
## SpriteFrames 是所有实例共享的资源，但这里写的值是**同一个**，
## 所以不会出现"某个格子快、某个格子慢"。
func applyCycleSpeed() -> void:
	if slot == null or slot.sprite_frames == null:
		return
	var anim: StringName = slot.animation
	if not slot.sprite_frames.has_animation(anim):
		return
	var frames: int = slot.sprite_frames.get_frame_count(anim)
	if frames <= 0:
		return
	var wanted: float = float(frames) / maxf(dotCycleSec, 0.1)
	if not is_equal_approx(slot.sprite_frames.get_animation_speed(anim), wanted):
		slot.sprite_frames.set_animation_speed(anim, wanted)


## 本实例覆盖的格子（中心坐标 → 格子索引）
func getGrid() -> Vector2i:
	var t: int = StageData.TileSize
	return Vector2i(floori(position.x / t), floori(position.y / t))


func snapToCell() -> void:
	var t: int = StageData.TileSize
	position = Vector2(getGrid() * t) + Vector2(t, t) * 0.5


# ── 旧方案：着色器逐帧混色（已停用，改由 4 帧动画实现）──
# 每格各跑一个 _process，靠全局时钟对齐相位；现在整块动画由 AnimatedSprite2D 自己驱动。
#
# func _process(_delta: float) -> void:
# 	if slot == null:
# 		return
# 	var mat: ShaderMaterial = slot.material as ShaderMaterial
# 	if mat == null:
# 		return
# 	# 相位取自全局时钟 —— 每个格子各跑 _process，但用的是同一个时钟，
# 	# 所以整片区域**同步**呼吸。如果各自计时会出现相位不一致，看着很乱。
# 	var t = float(Time.get_ticks_msec()) * 0.001
# 	# cos 从 1 摆到 -1，映射到 0..1：0 = 纯白，1 = 纯黄
# 	var k: float = 0.5 - 0.5 * cos(TAU * t / maxf(dotCycleSec, 0.1))
# 	mat.set_shader_parameter("blend_1", k)


func _draw() -> void:
	if not isShow:
		return
	var t: float = float(StageData.TileSize)
	var rect: Rect2 = Rect2(-Vector2(t, t) * 0.5, Vector2(t, t))
	draw_rect(rect, color, true)
	draw_rect(rect, Color.SALMON, false, 2.0)
