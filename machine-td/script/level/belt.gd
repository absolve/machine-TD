extends AnimatedSprite2D
## 传送带（一格 = 64×64）。
##
## 贴图动画见 sprite/tile/belt_frames.tres：**动画名就是方向**，两个字母表示
## 「入口边 → 出口边」（we = 西进东出），共 4 个直段 + 8 个拐角。
## 每个方向 6 帧（正弦亮度曲线），做的是**箭头明暗呼吸**：暗 → 亮 → 暗。
##
## 用法：把 scene/belt.tscn 拖进关卡，位置对齐到格子中心，再在检查器里选 animation。
## · 想换呼吸快慢：改 dotCycleSec（会换算成帧动画速度），或直接改 belt_frames.tres 的 speed。
## · 想换皮带外观：把 sprite_frames 换成另一份 SpriteFrames（动画名沿用同一套方向名）即可。
##
## ⚠️ 2026-11 改动：**原来的 belt_flow 着色器方案已停用**，改成烘焙好的 4 帧贴图。
##    旧方案是 `shader/belt_flow.gdshader` 在运行时把黄色箭头按 `route_phase` 调制明暗，
##    相邻格相位不同 → 一道沿路线行进的明暗波。
##    帧动画本身做不到"每格不同相位"（同一份 SpriteFrames 里所有实例同步），
##    所以这里在 _ready() 里按 `routePhase` **给每格手动错开起始帧**（`applyPhaseOffset()`）：
##    相邻格相差约 1/4 个周期，合起来又是一道**沿路线流动的呼吸波**。
##    · 想要"整片一起呼吸"：把 breatheWaveCells 设成 0 即可。
##    · 旧着色器代码保留在文件末尾（已注释），需要回退时解开即可。

## 动画名写错 / 检查器里没选动画时的兜底方向
const DEFAULT_KEY := "we"

@export var snapToGrid: bool = true ## 进场景时把节点对齐到所在格子的中心
## 一次呼吸（暗→亮→暗）要多久（秒）。★ 调大 = 变化更慢。
@export var dotCycleSec: float = 2.86
## 本格在整条路线上的位置（单位：格）。关卡生成脚本已经写好了这个值 ——
## 帧动画方案用它来决定**从第几帧开始播**，从而让呼吸沿路线错开。
@export var routePhase: float = 0.0
## 一个完整呼吸跨多少格。0 = 关闭错相（整片区域同步呼吸）。默认 4 格。
@export var breatheWaveCells: float = 4.0


func _ready() -> void:
	if snapToGrid:
		snapToCell()
	ensureAnimation()
	play() ## 帧动画得手动起跑（autoplay 留空，方向由 animation 决定）
	applyCycleSpeed()
	applyPhaseOffset()
	# applyShader()   # ← 旧方案：把 routePhase 写进 ShaderMaterial


## 把 dotCycleSec 换算成帧动画速度（帧数 / 周期）。
## SpriteFrames 是所有实例共享的资源，但这里写的是同一个值，不会出现某格快某格慢。
func applyCycleSpeed() -> void:
	if sprite_frames == null or not sprite_frames.has_animation(animation):
		return
	var frames: int = sprite_frames.get_frame_count(animation)
	if frames <= 0:
		return
	var wanted: float = float(frames) / maxf(dotCycleSec, 0.1)
	if not is_equal_approx(sprite_frames.get_animation_speed(animation), wanted):
		sprite_frames.set_animation_speed(animation, wanted)


## 按 routePhase 错开起始帧 —— 这是"沿路线流动的呼吸波"的全部实现。
##
## 为什么在 _ready 里手动设 frame，而不是让动画自己播：
##   同一份 SpriteFrames 的所有实例是**各自计时**的，但都在同一帧进树，
##   所以默认会完全同步（看起来就是"整片一起闪"）。
##   把起始帧按路线位置错开，相邻格相差约 1/4 周期，视觉上就是一道波在往前走。
func applyPhaseOffset() -> void:
	if breatheWaveCells <= 0.0 or sprite_frames == null:
		return
	if not sprite_frames.has_animation(animation):
		return
	var frames: int = sprite_frames.get_frame_count(animation)
	if frames <= 1:
		return
	var ratio: float = fmod(routePhase / breatheWaveCells, 1.0)
	if ratio < 0.0:
		ratio += 1.0
	frame = int(round(ratio * float(frames))) % frames
	frame_progress = 0.0


## 本实例覆盖的格子（中心坐标 → 格子索引）
func getGrid() -> Vector2i:
	var t: int = StageData.TileSize
	return Vector2i(floori(position.x / t), floori(position.y / t))


## 检查器里没选对动画时，回落到一个确实存在的动画，避免 play() 报错。
## 注意 has_animation() 是 SpriteFrames 上的方法，AnimatedSprite2D 没有。
func ensureAnimation() -> void:
	if sprite_frames == null or sprite_frames.has_animation(animation):
		return
	var names: Array = sprite_frames.get_animation_names()
	if names.is_empty():
		return
	animation = DEFAULT_KEY if sprite_frames.has_animation(DEFAULT_KEY) else names[0]


func snapToCell() -> void:
	var t: int = StageData.TileSize
	position = Vector2(getGrid() * t) + Vector2(t, t) * 0.5


# ── 旧方案：着色器按 route_phase 调制箭头明暗（已停用，改由 4 帧动画实现）──
#
# func applyShader() -> void:
# 	var mat: ShaderMaterial = material as ShaderMaterial
# 	if mat == null:
# 		return
# 	# 同一个 .tscn 实例化出来的材质默认是共享的，各带各的相位就得先复制一份
# 	if not mat.resource_local_to_scene:
# 		mat = mat.duplicate() as ShaderMaterial
# 		material = mat
# 	mat.set_shader_parameter("route_phase", routePhase)
