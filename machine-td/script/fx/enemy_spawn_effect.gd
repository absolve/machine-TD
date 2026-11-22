extends Node2D

@export var effectColor: Color = Color(0.45, 0.82, 1.0, 1.0)
@export var duration: float = 0.42

var elapsed: float = 0.0


func _ready() -> void:
	z_index = 20
	await get_tree().create_timer(duration).timeout
	queue_free()


func _process(delta: float) -> void:
	elapsed = minf(duration, elapsed + delta)
	queue_redraw()


func _draw() -> void:
	var progress: float = clampf(elapsed / duration, 0.0, 1.0)
	var pulse: float = 1.0 - progress
	var radius: float = 18.0 + 42.0 * progress
	var edgeAlpha: float = 0.85 * pulse

	draw_circle(Vector2.ZERO, radius,
		Color(effectColor.r, effectColor.g, effectColor.b, 0.10 * pulse))
	draw_arc(Vector2.ZERO, radius, 0.0, TAU, 48,
		Color(effectColor.r, effectColor.g, effectColor.b, edgeAlpha), 2.5)
	draw_arc(Vector2.ZERO, radius * 0.58, 0.0, TAU, 32,
		Color(effectColor.r, effectColor.g, effectColor.b, edgeAlpha * 0.65), 1.5)

	for i in 8:
		var angle: float = TAU * float(i) / 8.0 + elapsed * 2.4
		var inner: Vector2 = Vector2.from_angle(angle) * (14.0 + 18.0 * progress)
		var outer: Vector2 = Vector2.from_angle(angle) * (26.0 + 38.0 * progress)
		draw_line(inner, outer,
			Color(effectColor.r, effectColor.g, effectColor.b, edgeAlpha), 2.0)
