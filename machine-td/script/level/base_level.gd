extends Node2D

@export var levelId: int
@export var wave: int
@export var health: int
@export var money: int

## 本关敌人生成间隔（秒），来自关卡配置的 spawnInterval，不写就用 DEFAULT_SPAWN_INTERVAL。
## 这是**兜底值**：每条 enemySpawner 记录还能用 "delay" 单独覆盖（见 _next_spawn_delay）。
## 教程关被当成"大量敌人"压力测试场（两百多个敌人），必须调快。
const DEFAULT_SPAWN_INTERVAL := 1.0

## 记录级间隔的下限。写 0 或负数会让整波瞬间叠在一起，所以卡一个最小值。
const MIN_SPAWN_DELAY := 0.05

## ── 提前召唤下一波（feature_design.md §二十二 H）──
##
## 原来的节奏是"上一波清空 → 约 1 秒后立刻开下一波"，玩家在波间没有决策。
## 现在在两波之间插一段固定间歇，并把这段等待变成可选收入：
## 等满开下一波，或提前召唤、按**剩余等待秒数**折算金币。
##
## ⚠️ 只截断**间歇计时器**，波内出怪间隔（nextSpawnDelay）一个字都不改 ——
##    否则后一个敌人会追上前一个，在路径上叠成一团（§17.7 的教训）。
const ENABLE_EARLY_CALL: bool = true
## 波间间歇长度（秒，游戏内时长）。关卡数据可用 'waveInterval' 覆盖。
## 全部用游戏内时长：2X 倍速下倒计时走得更快，但同样剩余秒数换到的金币与 1X 一致。
const WAVE_INTERMISSION: float = 20.0
## 提前召唤的折算比例：每提前 1 秒 = 2 金币……
const EARLY_CALL_GOLD_PER_SEC: float = 2.0
## ……但最多只给"该波总击杀金币"的 30%，避免全程秒召唤成为唯一最优解。
const EARLY_CALL_CAP_RATIO: float = 0.3

## 本关的兜底生成间隔（_ready 时从关卡配置读入）
var spawnInterval: float = DEFAULT_SPAWN_INTERVAL

## 波间间歇长度（秒）。无尽 / 教程关在各自脚本里设为 0，保留原来的连续节奏。
var intermissionDuration: float = WAVE_INTERMISSION
## 是否正处于波间间歇（倒计时 UI 与提前召唤按钮据此显示）
var intermissionActive: bool = false
## 间歇开始时缓存的下一波赏金信息：供 UI 每帧读取，不用每帧重算整波编制
var intermissionWaveGold: int = 0
var intermissionBossWave: bool = false

## 出怪间隔的整体缩放：无尽模式按波次把节奏调快（普通关卡恒为 1.0）。
var spawnDelayScale: float = 1.0

@onready var waveTimer = $WaveTimer
@onready var spawnerTimer = $SpawnerTimer
@onready var intermissionTimer: Timer = $IntermissionTimer
@onready var towerShadow = $TowerShadow

## 本关的行军路线。关卡场景里**按摆放顺序**摆几个 Path2D 就有几条路线：
## 第 1 个 Path2D = 路线1，第 2 个 = 路线2 ……
## 目前所有关卡都只摆了一个（单路线）；要加多路线不用改这里，场景里多摆一个 Path2D 就行。
## map.gd 的 _is_multi_route_level() 也是按「Path2D 数量 > 1」判断的。
var routes: Array[Path2D] = []

## 本关需要"航线提示"的路线号（1 开始），来自关卡数据的 'hintRoutes'。
## 敌人生成时如果走的是这几条之一，就先画一次航线提示。
var hintRoutes: Array[int] = []
## 本波是否已经画过航线提示。同一波可能连着刷好几架飞机，提醒一次就够。
var hintShownInWave: bool = false


var currWave = 0  #当前波次
var enemyList = []
var currentSpawner = [] # 当前生产列表

var allowArea: Array[Vector2i] = [] # 允许放置塔的区域
var occupiedArea: Array[Vector2i] = [] # 已占用的区域
## 当前在建造栏里选中的塔类型（由 selectTower 记录）。
## 放置预览与落点校验据此分派 —— 机甲放宽到"任何非路线格"，其余塔只认 allowArea。
var selectedTowerType: int = -1

## ── 行进偏移（v_offset）：让同一路线上的敌人不再叠在一起 ──
##
## 传送带表面只有 37px 宽（sprite/tile/belt_we.png 的 y=14..49，上下还有边轨），
## 而敌人有 25~34px 宽，所以**偏移量必须小**，超过 ±12 就会压到边轨上。
## 因此这里不是一个"随便挑个 ±32"，而是按敌人宽度分档：
##   · 轻型(≈25~28px)：能并排两条道 → ±9
##   · 中型(≈31~33px)：稍微错开   → ±6
##   · 重型(≈34~44px)：几乎占满   → ±3（只求别完全同心）
##
## 分道规则：
##   · 不同兵种的**主方向**不同（偶数号走一侧、奇数号走另一侧），
##     所以"同一时刻刷出来的不同兵种"天然落在两侧，不会叠在一起；
##   · 同一兵种连续刷出时，在它自己的 ±lane 之间**交替**（_spawn_lane 计数器）。
##
## 关卡记录里写了 'offset' 就用手写的值（多路线关卡常这么用来贴某条带子），
## 没写才走上面的自动分道。
const AUTO_OFFSET_LANES := [-1.0, 1.0]
## 敌人类型 -> 分道幅度（像素）。没列到的类型用 MEDIUM。
##
## ⚠️ 幅度取很小（±5）是有原因的：传送带表面只有 37px 宽，
##    而装甲坦克/攻击直升机有 44~48px —— 它们本来就略微探出带面。
##    幅度再放大就会明显压到上下边轨上，反而更难看。
##    ±5 的作用是"别完全同心"，让一列敌人看起来是错开走的，不是摞在一起。
const OFFSET_HALF_WIDTH := {
	Game.enemyType.miniTank: 5.0,
	Game.enemyType.assaultBuggy: 5.0,
	Game.enemyType.scoutDrone: 5.0,
	Game.enemyType.mediumTank: 4.0,
	Game.enemyType.medic: 4.0,
	Game.enemyType.suicideTruck: 4.0,
	Game.enemyType.heavyTank: 3.0,
	Game.enemyType.armoredTank: 3.0,
	Game.enemyType.missileTruck: 3.0,
	Game.enemyType.attackHelicopter: 3.0,
	Game.enemyType.experimentalTank: 3.0,
	Game.enemyType.battlePlane: 6.0,
}
const OFFSET_HALF_DEFAULT := 4.0

## ── 空中航线提示（见 script/level/air_route_hint.gd）──
##
## 哪几条路线需要提示由**关卡数据直接声明**（allStage 里的 'hintRoutes'，见
## StageData.getHintRoutes）：地面路线都铺了传送带，玩家一眼看得出敌人往哪走；
## 战斗飞机走的那条空中航线在场景里什么都没铺，所以敌机第一次生成时补画一次提示。
const AIR_ROUTE_HINT := preload("res://scene/level/air_route_hint.tscn")

## 同一兵种内的交替计数器：类型 -> 已经刷了几个
var spawnLane: Dictionary = {}

func _ready() -> void:
	Game.selectTower.connect(selectTower)
	# ⚠️ 两个 Timer 的 timeout **是在关卡场景里连的**（base_level.tscn 里没有连接）。
	#    场景漏连的表现是：`waveTimer.start()` 之后没有任何回调 —— 进关后**一个敌人都不出**，
	#    也不报错、不卡顿，非常难查（无尽模式的 endless.tscn 就漏了这两行）。
	#    这里补一道代码兜底：没连就自己连上；15 个关卡场景已经连过，is_connected 会跳过。
	if not waveTimer.timeout.is_connected(onWaveTimerTimeout):
		waveTimer.timeout.connect(onWaveTimerTimeout)
	if not spawnerTimer.timeout.is_connected(onSpawnerTimerTimeout):
		spawnerTimer.timeout.connect(onSpawnerTimerTimeout)
	# 间歇计时器同样走代码兜底连接（它只存在于 base_level.tscn，不需要各关重连）
	if not intermissionTimer.timeout.is_connected(onIntermissionTimerTimeout):
		intermissionTimer.timeout.connect(onIntermissionTimerTimeout)
	collectRoutes()
	for i in StageData.allStage:
		if levelId == i.get("id"):
			wave = i.get("wave")
			health = i.get("health")
			money = i.get("money")
			enemyList = i.get("enemySpawner")
			# 生成间隔：关卡配置可覆盖（教程关要放大量敌人，必须调快）
			var interval: float = float(i.get("spawnInterval", DEFAULT_SPAWN_INTERVAL))
			if interval > 0.0:
				spawnInterval = interval
				spawnerTimer.wait_time = interval
			# 波间间歇：关卡数据可选覆盖（不写就用 20 秒）。0 表示"清空即开下一波"。
			intermissionDuration = maxf(0.0, float(i.get("waveInterval", WAVE_INTERMISSION)))
			# 配置里声明的路线数和场景里实际摆的 Path2D 数量应当一致，不一致给个提示
			var declared: int = int(i.get("routes", 1))
			if declared != routes.size():
				push_warning("关卡 %d 声明 %d 条路线，场景里实际摆了 %d 个 Path2D" % [levelId, declared, routes.size()])
			break
	# 可建造区：关卡里摆的 placeableArea 实例（子节点 _ready 已先跑完，位置对齐过了）
	collectAllowArea()
	# 需要提示的航线由关卡数据声明（地面路线有传送带，玩家看得出走向，不用提示）
	for routeNo in StageData.getHintRoutes(levelId):
		hintRoutes.append(int(routeNo))
	# 路线格集合：移动机甲靠它判断"不能开上地面敌人路线"（§10.2）
	collectRouteArea()

# 收集本关所有路线：场景里的 Path2D 子节点，按摆放顺序。
# 约定第 1 个就是「路线1」—— 所以关卡配置里不写 route 的敌人默认走它。
func collectRoutes() -> void:
	routes.clear()
	for child in get_children():
		if child is Path2D and child.visible:
			routes.append(child)
	for route in routes:
		smoothRouteCorners(route.curve)


## ── 弯道平滑（2026-11-02 首版，2026-11-13 把半径对齐传送带弯头）──
## 关卡折线里大量直角转角 + PathFollow2D.rotates=true，敌人到拐角会**瞬间甩 90°**。
##
## 为什么不用 Curve2D 的贝塞尔手柄：本项目是 Godot 4.7，实测确认 4.7 的 Curve2D
## 已没有 point mode API —— set_point_in/out 写进去能读回来，但烘焙结果**仍然严格
## 等于折线**（baked length == 逐段长度和）。所以直接把转角替换成圆弧采样点。
##
## 半径为什么必须等于半格（32px）：传送带弯头（sprite/tile/belt_*.png）画的就是
## r=32 的四分之一圆 —— 直带中线在距边 32px 处（通道 y=14..49），弯头内轨到角
## 13.5px。首版按"内切 ≤4px"反推，r 只有 9.66：90° 只花 15px 行程，突击车
## （130px/s）0.12s 就甩过去，而且比贴图中线偏外 9px，叠上 ±9 分道正好顶到
## 37px 带面的边轨。现在 90° 用 r=32、内切 13.25px：敌人压在贴图中线上，
## 转弯行程 50px，分道 32±9=23..41 仍在弯头 13.5..50.5 的通道内。
## 折返角（>160°）不许圆化 —— 几何上会把路线绕成结；<15° 的缓转角本来就不硬。
const SMOOTH_MIN_TURN_DEG := 15.0
const SMOOTH_MAX_TURN_DEG := 160.0
## 半格 = 弯头贴图的圆角半径，路径必须与它同半径才压得住带面中线。
const SMOOTH_CORNER_RADIUS := 32.0
const SMOOTH_ARC_SAMPLE_STEP := 2.0
const SMOOTH_BAKE_INTERVAL := 2.5
## 输出点去重阈值。"一格错位"的两个 90° 弯各让 32px，两段弧在边中点相接 ——
## 接点重合，不去重就会触发密度兜底、整条路线退回直角折线。
const SMOOTH_MIN_POINT_GAP := 0.5

static func smoothRouteCorners(curve: Curve2D) -> void:
	if curve == null:
		return
	var src: PackedVector2Array = PackedVector2Array()
	for i in curve.point_count:
		src.append(curve.get_point_position(i))
	if src.size() < 3:
		return
	var out: PackedVector2Array = PackedVector2Array()
	_pushUnique(out, src[0])
	for i in range(1, src.size() - 1):
		var a: Vector2 = src[i - 1]
		var b: Vector2 = src[i]
		var c: Vector2 = src[i + 1]
		var u1: Vector2 = (b - a).normalized()
		var u2: Vector2 = (c - b).normalized()
		var turn: float = absf(rad_to_deg(u1.angle_to(u2)))
		if turn < SMOOTH_MIN_TURN_DEG or turn > SMOOTH_MAX_TURN_DEG:
			_pushUnique(out, b)
			continue
		var segMin: float = minf(a.distance_to(b), b.distance_to(c))
		for p in _cornerArc(b, u1, u2, segMin):
			_pushUnique(out, p)
	_pushUnique(out, src[src.size() - 1])
	# 与原折线逐点比对，完全一致才回写（没有转角被圆化的关，一条曲线都不该被动过）
	if out == src:
		return
	var minLen: float = INF
	for i in range(1, out.size()):
		minLen = minf(minLen, out[i].distance_to(out[i - 1]))
	if minLen < SMOOTH_MIN_POINT_GAP:
		push_warning("smoothRouteCorners: 采样点过密（%.2fpx），放弃这条路线的平滑" % minLen)
		return
	curve.clear_points()
	for p in out:
		curve.add_point(p)
	curve.bake_interval = minf(curve.bake_interval, SMOOTH_BAKE_INTERVAL)


static func _pushUnique(out: PackedVector2Array, p: Vector2) -> void:
	if out.is_empty() or out[out.size() - 1].distance_to(p) >= SMOOTH_MIN_POINT_GAP:
		out.append(p)


## 转角 b 的圆弧采样：返回 [T1 … T2] 上的等分点（含切点）。
## 半径固定 SMOOTH_CORNER_RADIUS（=弯头贴图），再用切点距 t = r·tan(α/2)
## 夹到半段长 —— 相邻两个弯共享一段时各让一半，正好在边中点相接。
static func _cornerArc(b: Vector2, u1: Vector2, u2: Vector2, segMin: float) -> PackedVector2Array:
	var result: PackedVector2Array = PackedVector2Array()
	var turnRad: float = absf(u1.angle_to(u2))
	var halfTurn: float = turnRad * 0.5
	if halfTurn <= 0.0001 or halfTurn >= PI * 0.499:
		return result
	var tMax: float = segMin * 0.5
	var r: float = minf(SMOOTH_CORNER_RADIUS, tMax / tan(halfTurn))
	var t: float = r * tan(halfTurn)
	var bis: Vector2 = (-u1 + u2).normalized()
	var center: Vector2 = b + bis * (r / cos(halfTurn))
	var t1: Vector2 = b - u1 * t
	var t2: Vector2 = b + u2 * t
	var arcLen: float = r * turnRad
	var steps: int = maxi(3, ceili(arcLen / SMOOTH_ARC_SAMPLE_STEP))
	var v: Vector2 = t1 - center
	var ang1: float = v.angle()
	var ang2: float = (t2 - center).angle()
	var dAng: float = wrapf(ang2 - ang1 + PI, 0.0, TAU) - PI
	for k in range(steps + 1):
		result.append(center + v.rotated(dAng * float(k) / float(steps)))
	return result


## 把这条航线的走向画一遍给玩家看（画完自己消失）。每波最多提醒一次。
func showRouteHint(route: Path2D) -> void:
	if route.curve == null:
		return
	hintShownInWave = true
	# 局部变量不写类型：AirRouteHint 是刚加的 class_name，工程要重新扫描一次才认，
	# 这里走动态调用就不依赖扫描时机了
	var hint = AIR_ROUTE_HINT.instantiate()
	add_child(hint)
	var points: PackedVector2Array = PackedVector2Array()
	for p in route.curve.get_baked_points():
		points.append(hint.to_local(route.to_global(p)))
	hint.play(points)

# 取第 route_no 条路线。route_no 从 1 开始（和关卡配置里的写法一致）。
# 越界时回落到最后一条，路线一条都没有时返回 null ——
# 不让一个手滑写错的数字直接把敌人变成"不出现"。
func getRoute(route_no: int) -> Path2D:
	if routes.is_empty():
		return null
	return routes[clampi(route_no - 1, 0, routes.size() - 1)]

func getRouteCount() -> int:
	return routes.size()

# 把关卡里所有 placeableArea 实例换算成格子坐标填进 allowArea。
# 老关卡仍可在自己脚本里手写 allowArea，两者会合并。
func collectAllowArea() -> void:
	for node in get_tree().get_nodes_in_group("placeableArea"):
		if not node.has_method("getGrid"):
			continue
		var slotVisual: CanvasItem = node as CanvasItem
		if slotVisual == null or not slotVisual.is_visible_in_tree():
			continue
		var grid: Vector2i = node.getGrid()
		if grid not in allowArea:
			allowArea.append(grid)

# 选择塔
func selectTower(type):
	print(type)
	var temp = Game.towerInfo.get(type)
	towerShadow.cost = temp.cost
	towerShadow.towerType = type
	towerShadow.gridSize = temp.gridSize
	towerShadow.scope=temp.scope
	print(temp.gridSize)
	# 记下本次选的塔类型：放置预览与落点校验都要据此分派
	# （机甲走"非路线格"那条放宽的判定，见 canPlaceForType）
	selectedTowerType = type
	towerShadow.setActive()

# 将世界坐标对齐到网格
func world2Grid(world_pos: Vector2) -> Vector2i:
	var gridX = floori(world_pos.x / StageData.TileSize)
	var gridY = floori(world_pos.y / StageData.TileSize)
	return Vector2i(gridX, gridY)

# 判断是否可以放置塔
func canPlace(coverGrids: Array[Vector2i]) -> bool:
	for i in coverGrids:
		if i not in allowArea:
			return false
		if i in occupiedArea:
			return false
	return true


## 移动机甲专用的放置判定（feature_design.md §10.2）：
## **地图上任何空地都行，只要不压在敌人路线上** —— 不受 placeableArea 限制。
##
## 为什么机甲要另开一条：placeableArea 是"塔位"，是关卡精心摆的一小块区域；
## 机甲是**机动**后勤单位，只能在塔位上就完全体现不出"移动"这件事。
## 代价是它不能占路（那会挡住敌人），这也是它和"再放一座塔"的区别。
##
## 已在建的塔/机甲仍然算占用 —— 机甲之间不能叠。
func canPlaceMech(coverGrids: Array[Vector2i]) -> bool:
	for i in coverGrids:
		if i in routeArea:
			return false
		if i in occupiedArea:
			return false
	return true


## 按塔类型选放置判定：机甲放宽到"非路线格"，其余塔仍然只认塔位。
## selectTower() 会把类型记进 selectedTowerType，这里据此分派。
func canPlaceForType(tower_type, coverGrids: Array[Vector2i]) -> bool:
	if tower_type == Game.towerType.mech:
		return canPlaceMech(coverGrids)
	return canPlace(coverGrids)

# 开始生成敌人
func start():
	# 暂停发生在波间间歇时，恢复游戏不能把波次轮询也拉起来 ——
	# 否则它会空转到间歇结束，还可能和 IntermissionTimer 抢着开下一波。
	if intermissionActive:
		return
	waveTimer.start()

## 取第 waveNo 波的生成记录。默认＝从关卡数据里筛 time == waveNo；
## 无尽模式覆写这里，按波次**现场生成**编制（见 script/level/endless_level.gd）。
func buildWaveSpawner(waveNo: int) -> Array:
	var rows: Array = []
	for spawnInfo in enemyList:
		if int(spawnInfo.get("time", 0)) != waveNo:
			continue
		var row: Dictionary = spawnInfo.duplicate()
		# 战斗模式的敌人数倍数（feature_design.md §十七）。
		# ⚠️ **只在这里乘一次**。onSpawnerTimerTimeout() 只会对 number 做减一，
		#    不能再乘 —— 否则会变成 4 倍。
		# duplicate() 保证了改的是副本，不会污染 StageData 里的原始编排。
		# ⚠️ Boss 不吃数量倍率（enemyInfo 里 isBoss 的约定）：多 Boss 编排里
		#    每一行代表几只 Boss 就是几只，蜂群不能把 Boss 也翻成两只。
		var enemy_type: int = int(row.get("type", -1))
		var enemy_info: Dictionary = Game.enemyInfo.get(enemy_type, {})
		if not is_equal_approx(Game.modeCountScale, 1.0) \
				and not bool(enemy_info.get("isBoss", false)):
			row["number"] = maxi(1, int(ceil(float(row.get("number", 0)) * Game.modeCountScale)))
		rows.append(row)
	return rows


func onWaveTimerTimeout():
	# 间歇期间由 IntermissionTimer 负责推进，WaveTimer 不该再触发
	if intermissionActive:
		return
	if currentSpawner.size() > 0:
		waveTimer.start()
		return
	if get_tree().get_nodes_in_group("enemy").size() > 0:
		waveTimer.start()
		return

	# 最后一波已排上：即便有残留的 timeout，也不能再开一波
	if currWave >= wave:
		waveTimer.stop()
		return
	# 第 1 波之前不开间歇（保留开局布防时间）；最后一波之后也没有间歇（结算接管）
	# 总开关关闭时连间歇一起关掉 —— 调度时序必须与改动前逐帧一致。
	if ENABLE_EARLY_CALL and currWave > 0 and intermissionDuration > 0.0:
		beginIntermission()
		return
	startNextWave()

## 进入波间间歇：停掉波次轮询，开始倒计时（到点后由 onIntermissionTimerTimeout 开下一波）。
## 只有"上一波已清空、且还有下一波"时才会走到这里。
func beginIntermission() -> void:
	waveTimer.stop()
	intermissionActive = true
	# 下一波的编制只在这里读一次：UI 每帧只做剩余秒数 × 2 的折算。
	intermissionWaveGold = getWaveKillGold(currWave + 1)
	intermissionBossWave = isBossWave(currWave + 1)
	intermissionTimer.wait_time = intermissionDuration
	intermissionTimer.start()

func onIntermissionTimerTimeout() -> void:
	if not intermissionActive:
		return
	intermissionActive = false
	startNextWave()

## 真正把下一波排上（原来的 onWaveTimerTimeout 主体）。
## 提前召唤与自然到点都走这一条路径，保证两者除了"何时开始"之外完全一致。
func startNextWave() -> void:
	currWave += 1
	Game.dataRefreshed.emit({'wave': currWave})
	# 新的一波：航线提示可以再提醒一次（同一波内只提示一次，避免连着刷）
	hintShownInWave = false
	currentSpawner.append_array(buildWaveSpawner(currWave))

	if currentSpawner.size() > 0:
		# 本波第一拍也要按队首记录的 delay 走，不能沿用上一波残留的 wait_time
		spawnerTimer.wait_time = nextSpawnDelay()
		spawnerTimer.start()
	if currWave >= wave:
		# ★ 最后一波已排上：**必须停掉波次计时器**。
		#   WaveTimer 是重复型（one_shot = false），不停的话它会每隔 wait_time 再触发，
		#   每次 currWave 都 > wave、buildWaveSpawner 又返回空 → 反复发 lastWaveStarted，
		#   结算面板被反复弹出、宝石/分数被重复结算（症状：通关先显示 +N 宝石，
		#   一秒后又变成"本次无宝石"）。
		waveTimer.stop()
		Game.lastWaveStarted.emit()
		return
	waveTimer.start()


## ── 提前召唤的查询与执行（UI 每帧读 getEarlyCallInfo）──
##
## 返回 { available, remaining, reward, isBoss, wave }：
##   · available = 现在能不能点按钮（开关 / 间歇中 / 不是无尽 / 还有下一波）
##   · remaining = 剩余等待秒数（游戏内时长，Timer.time_left 已按 time_scale 计）
##   · reward    = 当前剩余秒数折算的金币（Boss 波恒为 0）
func getEarlyCallInfo() -> Dictionary:
	var info: Dictionary = {
		"available": false,
		"remaining": 0.0,
		"reward": 0,
		"isBoss": false,
		"wave": currWave + 1,
	}
	if not canCallWaveEarly():
		return info
	var remaining: float = getIntermissionRemaining()
	info["available"] = true
	info["remaining"] = remaining
	info["isBoss"] = intermissionBossWave
	# Boss 波可以提前拉，但不给金币 —— 提前拉 Boss 是战术选择，不该再白送钱
	info["reward"] = 0 if intermissionBossWave else calculateEarlyCallReward(remaining)
	return info

func canCallWaveEarly() -> bool:
	if not ENABLE_EARLY_CALL or not intermissionActive:
		return false
	# v1 不在无尽模式开放：无尽的成绩含"用时"维度，提前召唤等于双重获利
	if Game.endlessMode or currWave < 1 or currWave >= wave:
		return false
	return getIntermissionRemaining() > 0.0

func getIntermissionRemaining() -> float:
	if not intermissionActive:
		return 0.0
	return maxf(intermissionTimer.time_left, 0.0)

## bonus = min(floor(剩余秒数 × 2), floor(该波击杀总金币 × 30%))
##
## 剩余秒数先按 UI 的显示口径向上取整：面板写"12s"时奖励就必须是 12×2=24，
## 不能因为内部还剩 11.98 秒而少给 1 金币。
func calculateEarlyCallReward(remaining: float) -> int:
	var seconds: int = maxi(0, int(ceil(remaining)))
	var by_time: int = int(floor(float(seconds) * EARLY_CALL_GOLD_PER_SEC))
	var cap: int = int(floor(float(intermissionWaveGold) * EARLY_CALL_CAP_RATIO))
	return mini(by_time, cap)

func isBossWave(wave_no: int) -> bool:
	for row in buildWaveSpawner(wave_no):
		var enemy_type: int = int(row.get("type", -1))
		var info: Dictionary = Game.enemyInfo.get(enemy_type, {})
		if bool(info.get("isBoss", false)):
			return true
	return false

## 该波"全部击杀"能拿到的金币，作为提前召唤奖励的封顶基准。
## 挑战模式的击杀收益本来就会乘 modeRewardScale，这里同步乘上，封顶值才公平。
func getWaveKillGold(wave_no: int) -> int:
	var total: float = 0.0
	for row in buildWaveSpawner(wave_no):
		var enemy_type: int = int(row.get("type", -1))
		var info: Dictionary = Game.enemyInfo.get(enemy_type, {})
		total += float(info.get("reward", 0)) * float(row.get("number", 0))
	return int(round(total * Game.modeRewardScale))

## 立刻结束间歇并开下一波。返回 { wave, reward, isBoss }；不可用（按钮已过期等）时返回空字典。
## 金币由调用方（map.gd）入账 —— 那里才有顶栏与提示组件。
func callWaveEarly() -> Dictionary:
	if not canCallWaveEarly():
		return {}
	var remaining: float = getIntermissionRemaining()
	var reward: int = 0 if intermissionBossWave else calculateEarlyCallReward(remaining)
	var next_wave: int = currWave + 1
	var boss_wave: bool = intermissionBossWave
	intermissionActive = false
	intermissionTimer.stop()
	startNextWave()
	return {"wave": next_wave, "reward": reward, "isBoss": boss_wave}

## 一次 tick **只生成一个敌人**，生成完再按"下一个敌人的兵种"设置下次间隔。
##
## ⚠️ 旧实现是 `for spawn_info in currentSpawner.duplicate()` —— 一次 tick 把
##    **所有**记录都刷出来。两条记录写同一个 time，敌人就同一帧出现在同一个点上，
##    叠成一坨往前走。而且 spawnerTimer.wait_time 是固定值，
##    没办法让"不同兵种用不同间隔"。
##
## 现在的规则：每次只取队首记录生成 1 个；该记录 number 减到 0 就出队。
## 下一拍的间隔**按下一个敌人的兵种查表**（StageData.ENEMY_SPAWN_DELAY）。
##
## 间隔统一从那张表拿，所以关卡配置里**不用再逐条写 delay** ——
## 全工程 16 个关卡、五百多条记录自动一致。
## 关卡想整体放慢/加快，用 'spawnInterval'（表里没配的兵种才会用到它）。
func onSpawnerTimerTimeout():
	# 清掉已经生成完的记录
	while currentSpawner.size() > 0 and int(currentSpawner[0].get("number", 0)) <= 0:
		currentSpawner.pop_front()

	if currentSpawner.is_empty():
		return

	var spawnInfo: Dictionary = currentSpawner[0]
	spawnEnemy(spawnInfo)
	spawnInfo["number"] = int(spawnInfo.get("number", 0)) - 1
	if int(spawnInfo["number"]) <= 0:
		currentSpawner.pop_front()

	# 还有下一个就排下一拍；间隔按"下一个敌人所属记录"的 delay 走
	if currentSpawner.is_empty():
		return
	spawnerTimer.wait_time = nextSpawnDelay()
	spawnerTimer.start()


## 下一个敌人的生成间隔：按**队首记录的敌人类型**查 StageData.ENEMY_SPAWN_DELAY。
##
## 查表拿不到的类型，回落到本关兜底间隔 _spawn_interval（教程关 1.0，
## 其它关卡走 DEFAULT_SPAWN_INTERVAL）—— 保证永远不会出现"漏配 → 瞬间刷一堆"。
##
## ⚠️ **战斗模式不允许改出怪间隔。** 早先有过 `Game.modeDelayScale`（蜂群把间隔减半），
##    实测会让后一个敌人追上前一个、在路径上**叠成一团**。
##    调节奏一律走 `Game.modeSpeedScale`（改敌人在射程里待多久），不动这里。
##    唯一保留的缩放是 `spawnDelayScale`，它只属于**无尽模式**（随波次压缩，与模式无关）。
func nextSpawnDelay() -> float:
	if currentSpawner.is_empty():
		return spawnInterval
	var enemyType = currentSpawner[0].get("type", null)
	if enemyType == null:
		return maxf(spawnInterval * spawnDelayScale, MIN_SPAWN_DELAY)
	return maxf(StageData.getSpawnDelay(enemyType) * spawnDelayScale, MIN_SPAWN_DELAY)




## 算这次生成该给多大偏移。
## 返回 0 表示贴中线（理论上不会 —— 只要配了分道幅度就一定有侧向位移）。
func resolveOffset(spawnInfo: Dictionary) -> float:
	# 手写 offset 优先
	if spawnInfo.has("offset"):
		return float(spawnInfo.get("offset", 0.0))
	var t = spawnInfo.get("type", null)
	if t == null:
		return 0.0
	var half: float = float(OFFSET_HALF_WIDTH.get(t, OFFSET_HALF_DEFAULT))
	# 同一兵种内交替左右；不同兵种的主方向由类型序号决定，避免同刻叠一起
	var n: int = int(spawnLane.get(t, 0))
	spawnLane[t] = n + 1
	var side: float = AUTO_OFFSET_LANES[n % AUTO_OFFSET_LANES.size()]
	# 再叠一个"兵种序号"的奇偶，让不同兵种主方向错开
	var typeParity: float = 1.0 if (int(t) % 2) == 0 else -1.0
	return half * side * typeParity


func spawnEnemy(spawnInfo: Dictionary):
	# 'route' 不写就是路线1；写 2、3 …… 就从别的路线出发
	var route: Path2D = getRoute(int(spawnInfo.get("route", 1)))
	if route == null or route.curve == null:
		push_error("关卡缺少 Path2D 或路径曲线")
		return
	var scene = StageData.enemyScenes.get(spawnInfo.get("type"))
	if scene == null:
		push_error("未配置敌人场景: type=" + str(spawnInfo.get("type")))
		return

	# ── 两层结构：外层 PathFollow2D 走路线，内层敌人场景管自身表现 ──
	#
	# ★ 为什么包裹层放在这里建、而不是写进每个敌人场景：
	#   以前每个敌人场景的根是一个 PathFollow2D，里面再嵌一个 enemy.tscn 实例，
	#   敌人的贴图/炮塔位置靠**覆写嵌套实例的子节点**来配。这种"嵌套场景覆写"
	#   在导出成 .pck 后会被 Godot 丢掉 —— 导出版里 AnimatedSprite2D.sprite_frames
	#   全变成 null，敌人就整个看不见了。
	#   现在敌人场景直接以 enemy.tscn 为根（覆写自己的一级子节点，导出正常），
	#   包裹用的 PathFollow2D 改由这里在运行时创建。
	#   顺带好处：敌人场景之间结构完全一致，不用再各自写一遍包裹层。
	#
	# 各敌人脚本里 `parent = get_parent()` 拿到的仍然是这个 PathFollow2D
	# （敌人实例就是它的直接子节点），推进 progress 的逻辑一行都不用改。
	var follower: PathFollow2D = PathFollow2D.new()
	follower.loop = false
	# 路线按各 PathFollow2D 当前的 Y 坐标排序，让敌人在转弯和交错路段正确前后遮挡。
	route.y_sort_enabled = true
	# 偏移：让同一路线上的敌人散开、不叠在一起（详见 _resolve_offset）。
	# 用 PathFollow2D 的 v_offset 实现，所以它是**固定侧向位移**、跟着曲线拐弯，
	# 不是随机抖动。必须在 add_child 之后设 —— PathFollow2D 要拿到父级 Path2D
	# 才会重算位置。
	# 方向约定：正 = 行进方向的右侧，靠 PathFollow2D.rotates = true（默认）得来；
	# 以后若把这里改成 rotates = false，h/v_offset 会退化成世界坐标偏移，
	# 那时得改用别的做法。
	follower.v_offset = resolveOffset(spawnInfo)
	route.add_child(follower)

	var enemyNode = scene.instantiate()
	if enemyNode == null:
		push_error("敌人场景实例化失败: " + str(scene.resource_path))
		follower.queue_free()
		return
	# 可选：给实例设置任意属性（Boss 用 `props = {"canSplit": false}` 阻止小号再分裂，
	# `silentBoss = true` 让它不发 bossSpawned —— 每分裂一次就播一次横幅会很烦）。
	# ⚠️ 必须在 add_child **之前** 设置：`_ready()` 里就会读这些字段。
	# 用 set() 而不是给每种 Boss 加专用字段 —— 否则每来一种新 boss 就要改这里。
	var props: Dictionary = spawnInfo.get("props", {})
	for key in props:
		enemyNode.set(key, props[key])

	follower.add_child(enemyNode)

	# 可选：让敌人从路线上的**指定进度**开始。
	# 这个赋值必须放在 enemyNode.add_child() 之后：先进路线再挂敌人，
	# 可以避免首帧残留在路线起点，再下一帧才"飞"到召唤位置。
	var startProgress: float = float(spawnInfo.get("progress", -1.0))
	if startProgress >= 0.0:
		var maxProgress: float = maxf(0.0, route.curve.get_baked_length() - 1.0)
		follower.progress = clampf(startProgress, 0.0, maxProgress)
	else:
		follower.progress = 0.0

	# 新的出生特效由敌人本体统一管理：特效播放期间不移动、不受攻击、
	# 特效结束后再恢复正常物理过程。
	if bool(spawnInfo.get("spawnEffect", true)) and enemyNode.has_method("beginSpawnEffect"):
		enemyNode.call("beginSpawnEffect", follower.global_position)

	# 可选：血量系数（Boss 的分裂体小号需要"40% 血"）。
	# 放在 add_child 之后：此时 `_ready` 已经跑过、hp/maxHp 都是满的。
	var hpScale: float = float(spawnInfo.get("hpScale", 1.0))
	if not is_equal_approx(hpScale, 1.0) and "maxHp" in enemyNode:
		var scaledHp: int = maxi(1, int(ceil(float(enemyNode.maxHp) * hpScale)))
		enemyNode.set("maxHp", scaledHp)
		enemyNode.set("hp", scaledHp)
		var bar = enemyNode.get("lifeBar")
		if bar != null:
			bar.setMax(scaledHp)

	# 路径点交给敌人自身（用于瞄准/朝向；移动仍由上面的 follower 驱动）
	enemyNode.points = route.curve.get_baked_points()
	# 走的是数据里标了"需要提示"的航线（空中航线，场景里看不见）→ 先画一遍提醒玩家
	var routeNo: int = routes.find(route) + 1
	if routeNo > 0 and routeNo in hintRoutes and not hintShownInWave:
		showRouteHint(route)

# 获取塔占用的网格
func getTowerCoverGrid(center_grid: Vector2i, tower_size: Vector2i) -> Array[Vector2i]:
	var covers: Array[Vector2i] = []
	# 偏移：从中心向左上角偏移一半网格
	@warning_ignore("integer_division")
	var halfX: int = tower_size.x / 2
	@warning_ignore("integer_division")
	var halfY: int = tower_size.y / 2

	var startGrid: Vector2i = center_grid - Vector2i(halfX, halfY)

	for dx in range(tower_size.x):
		for dy in range(tower_size.y):
			covers.append(startGrid + Vector2i(dx, dy))
	return covers


# 隐藏塔阴影
func setShadowHide():
	towerShadow.setInactive()
	queue_redraw()

## 记录塔占用的格子，供后续建造校验避免重叠。
func addOccupiedArea(grid: Array[Vector2i]):
	occupiedArea.append_array(grid)
	
	
# 移除已占用的区域
func removeOccupiedArea(grid: Array[Vector2i]):
	for i in grid:
		occupiedArea.erase(i)


## ── 敌人路线覆盖的格子 ──
##
## 供**移动机甲**判断"这一格能不能开过去"（见 feature_design.md §10.2）。
## 机甲可以进可建造区、也可以进空地，唯独不能压到地面敌人路线上 —— 空中航线不占地面格子。
##
## 为什么不像 allowArea 那样直接读 placeableArea 节点：
## 路线是 Path2D 的自由曲线，没有"格节点"可读，只能**沿曲线采样**再换算成格子。
## 采样步长取半个格子：既不会漏掉窄通道，格子数也在几百的量级（每关只在 _ready 算一次）。
const ROUTE_SAMPLE_STEP := StageData.TileSize * 0.5
## 路线格向外膨胀的格子数。**取 0**。
##
## ⚠️ 一开始给了 1（想让机甲停得离路线远一点），结果很糟：
##    采样步长只有半格，每个采样点膨胀成 3×3=9 格，路线被撑成一条很宽的带 ——
##    实测每关吃掉 **22~53 格可建造区**（占 allowArea 的三四成）。
##    而采样步长 32px < 格子 64px，本身就保证路径连贯无孔，不需要额外膨胀。
##    真要留余量，也应该在**机甲停靠**时留，而不是把路线判定放宽。
const ROUTE_CELL_PADDING := 0

var routeArea: Array[Vector2i] = []


## 采样所有路线的曲线，算出被路线覆盖（含膨胀）的格子集合。
## 在 _ready 里 collectAllowArea() 之后调用一次即可。
func collectRouteArea() -> void:
	routeArea.clear()
	var seen: Dictionary = {}
	for routeIndex in range(routes.size()):
		# hintRoutes 是关卡中不可见的空中航线标记，不应阻止机甲在其地面投影下通行。
		if routeIndex + 1 in hintRoutes:
			continue
		var route: Path2D = routes[routeIndex]
		if route == null or route.curve == null:
			continue
		var length: float = route.curve.get_baked_length()
		if length <= 0.0:
			# 退化曲线（只有一个点）：至少把那个点所在格算进去
			length = 0.0
		var travelled: float = 0.0
		while travelled <= length:
			var world: Vector2 = route.to_global(route.curve.sample_baked(travelled))
			var base: Vector2i = world2Grid(world)
			for dx in range(-ROUTE_CELL_PADDING, ROUTE_CELL_PADDING + 1):
				for dy in range(-ROUTE_CELL_PADDING, ROUTE_CELL_PADDING + 1):
					var g: Vector2i = base + Vector2i(dx, dy)
					if not seen.has(g):
						seen[g] = true
						routeArea.append(g)
			if length <= 0.0:
				break
			travelled += ROUTE_SAMPLE_STEP


## 某个格子是否压在敌人路线上（机甲不能开上去）
func isRouteCell(grid: Vector2i) -> bool:
	return grid in routeArea

func _physics_process(_delta: float) -> void:
	if towerShadow.active:
		towerShadow.position = get_global_mouse_position()
		var grid = world2Grid(towerShadow.position)
		var towerCoverGrid = getTowerCoverGrid(grid, towerShadow.gridSize)
		# print(towerCoverGrid)
		towerShadow.placeable = canPlaceForType(selectedTowerType, towerCoverGrid)
		# print(towerShadow.placeable)
		queue_redraw()
		if Input.is_action_just_pressed("selectCancel"):
			if towerShadow.active:
				towerShadow.setInactive()
				queue_redraw()


func _unhandled_input(event: InputEvent) -> void:
	if not towerShadow.active or AbilityManager.isSelecting():
		return
	if not event.is_action_pressed("click"):
		return

	var mousePosition: Vector2 = get_global_mouse_position()
	var grid: Vector2i = world2Grid(mousePosition)
	var towerCoverGrid: Array[Vector2i] = getTowerCoverGrid(grid, towerShadow.gridSize)
	if not canPlaceForType(selectedTowerType, towerCoverGrid):
		return

	Game.towerPlaced.emit(towerShadow.towerType, towerShadow.cost, grid,
			towerCoverGrid, towerShadow.gridSize)
	get_viewport().set_input_as_handled()
	
#func _input(_event: InputEvent) -> void:
	#if towerShadow.active:
		#if Input.is_action_just_pressed("click"):
			#if towerShadow.placeable:
				#var grid = world2Grid(towerShadow.position)
				#var towerCoverGrid = getTowerCoverGrid(grid, towerShadow.gridSize)
				#Game.towerPlaced.emit(towerShadow.towerType, towerShadow.cost, grid, towerCoverGrid, towerShadow.gridSize)
		#if Input.is_action_just_pressed("selectCancel"):
			#if towerShadow.active:
				#towerShadow.setInactive()
				#queue_redraw()

func _draw() -> void:
	if towerShadow.active:
		var fillColor = Color(Color.SALMON, 0.3)
		var t = StageData.TileSize
		for i in allowArea:
			var cellPos = Vector2(i.x * t, i.y * t)
			var cellSize = Vector2(t, t)
			# 半透明填充
			draw_rect(Rect2(cellPos, cellSize), fillColor, true)
			# 网格边框
			draw_rect(Rect2(cellPos, cellSize), Color.SALMON, false, 2.0)
