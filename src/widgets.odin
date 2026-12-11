// Custom-drawn widgets on top of Dear ImGui's draw lists.
package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"

import im "third_party:odin-imgui"

Vec2 :: im.Vec2

dl :: proc() -> ^im.DrawList {return im.GetWindowDrawList()}

// A text field's frame, in two parts: field_fill before the InputText (whose
// own FrameBg should be transparent and FrameBorderSize 0), field_outline
// after it (once its colour, e.g. focus, is known). Both sit on whole device
// pixels at any output scale, fractional included, and share one radius: the
// outline is a crisp line about 1 px wide that hugs the fill exactly.
field_fill :: proc(a, b: Vec2, rounding: f32, col: u32) {
	d := dl()
	sa, sb, _, px := field_snap(a, b)
	saved := d._FringeScale
	d._FringeScale = px // anti-alias over one device pixel, not one logical one
	im.DrawList_AddRectFilled(d, sa, sb, col, rounding)
	d._FringeScale = saved
}

field_outline :: proc(a, b: Vec2, rounding: f32, col: u32) {
	d := dl()
	sa, sb, t, px := field_snap(a, b)
	saved := d._FringeScale
	d._FringeScale = px
	// AddRect strokes along p_min + 0.5 .. p_max - 0.5; put the stroke's
	// centre t/2 inside the snapped edge so it covers whole device pixels.
	h := t / 2 - 0.5
	im.DrawList_AddRect(d, sa + h, sb - h, col, max(rounding - t / 2, 0), t)
	d._FringeScale = saved
}

// Snaps a rect to device pixels; t: a ~1 px line as whole device pixels, px:
// one device pixel, both in logical units.
@(private = "file")
field_snap :: proc(a, b: Vec2) -> (sa, sb: Vec2, t, px: f32) {
	s := platform_scale()
	if s <= 0 {s = 1}
	snap :: proc(v: Vec2, s: f32) -> Vec2 {return {math.round(v.x * s) / s, math.round(v.y * s) / s}}
	return snap(a, s), snap(b, s), max(math.round(s), 1) / s, 1 / s
}

cstr :: proc(s: string) -> cstring {return strings.clone_to_cstring(s, context.temp_allocator)}

// Begin/end pointers of a string for ImGui's (text_begin, text_end) APIs.
str_range :: proc(s: string) -> (begin, end: cstring) {
	b := raw_data(s)
	return cstring(b), cstring(rawptr(uintptr(rawptr(b)) + uintptr(len(s))))
}

measure :: proc(font: ^im.Font, size: f32, s: string) -> Vec2 {
	if len(s) == 0 {return {0, size}}
	im.PushFontFloat(font, size)
	defer im.PopFont()
	b, e := str_range(s)
	return im.CalcTextSize(b, e)
}

draw_text :: proc(font: ^im.Font, size: f32, pos: Vec2, col: u32, s: string) {
	if len(s) == 0 {return}
	b, e := str_range(s)
	im.DrawList_AddTextImFontPtr(dl(), font, size, {math.round(pos.x), math.round(pos.y)}, col, b, e)
}

// Text placed with the cursor (participates in layout).
label :: proc(font: ^im.Font, size: f32, col: u32, s: string) {
	sz := measure(font, size, s)
	p := im.GetCursorScreenPos()
	draw_text(font, size, p, col, s)
	im.Dummy(sz)
}

lerp_col :: proc(a, b: u32, t: f32) -> u32 {
	t := clamp(t, 0, 1)
	res: u32
	for i in u32(0) ..< 4 {
		ca := f32((a >> (i * 8)) & 0xff)
		cb := f32((b >> (i * 8)) & 0xff)
		res |= u32(ca + (cb - ca) * t + 0.5) << (i * 8)
	}
	return res
}

// Color for a 0..100 load value: green -> yellow -> red.
load_color :: proc(pct: f32) -> u32 {
	if pct < 50 {return lerp_col(col32(C_GREEN), col32(C_YELLOW), pct / 50)}
	return lerp_col(col32(C_YELLOW), col32(C_RED), (pct - 50) / 50)
}

// ---- Cards ------------------------------------------------------------------

CARD_PAD :: 14

card_begin :: proc(id: string, width: f32) {
	im.PushStyleVarImVec2(.WindowPadding, {CARD_PAD, CARD_PAD - 2})
	im.PushStyleVarImVec2(.ItemSpacing, {8, 6})
	im.BeginChild(cstr(id), {width, 0}, {.Borders, .AutoResizeY, .AlwaysUseWindowPadding}, {.NoScrollWithMouse})
}

card_end :: proc() {
	im.EndChild()
	im.PopStyleVar(2)
}

// Section title with a colored icon; returns the right edge x for extras.
card_title :: proc(icon: string, title: string, accent: u32, right_text := "") {
	p := im.GetCursorScreenPos()
	w := im.GetContentRegionAvail().x
	// Icon glyphs sit at arbitrary heights in the symbol font, so center each
	// one's actual ink box on the title's cap height.
	ty := p.y + 1
	cap0, cap1 := glyph_ink_y(fonts.bold, SZ_TITLE, 'H')
	ic0, ic1 := glyph_ink_y(fonts.ui, 19, first_rune(icon))
	iy := ty + (cap0 + cap1) / 2 - (ic0 + ic1) / 2
	draw_text(fonts.ui, 19, {p.x - 1, iy}, col32(accent), icon)
	draw_text(fonts.bold, SZ_TITLE, {p.x + 25, ty}, col32(accent), title)
	if right_text != "" {
		sz := measure(fonts.ui, SZ_SMALL, right_text)
		draw_text(fonts.ui, SZ_SMALL, {p.x + w - sz.x, p.y + 4}, col32(C_MUTED), right_text)
	}
	im.Dummy({w, 21})
	im.Dummy({w, 2})
}

first_rune :: proc(s: string) -> rune {
	for r in s {return r}
	return 0
}

// Vertical extent of a glyph's ink, relative to the text draw position.
glyph_ink_y :: proc(font: ^im.Font, size: f32, r: rune) -> (y0, y1: f32) {
	baked := im.Font_GetFontBaked(font, size)
	if baked == nil {return 0, size}
	g := im.FontBaked_FindGlyph(baked, im.Wchar(r))
	if g == nil {return 0, size}
	return g.Y0, g.Y1
}

// Draw a single-glyph icon with its ink centred on c (icon fonts' advance
// boxes don't match the drawn shape, so measure() centring is off).
draw_icon_centered :: proc(font: ^im.Font, size: f32, c: [2]f32, col: u32, icon: string) {
	baked := im.Font_GetFontBaked(font, size)
	g := baked != nil ? im.FontBaked_FindGlyph(baked, im.Wchar(first_rune(icon))) : nil
	if g == nil {
		sz := measure(font, size, icon)
		draw_text(font, size, {c.x - sz.x / 2, c.y - sz.y / 2}, col, icon)
		return
	}
	draw_text(font, size, {math.round(c.x - (g.X0 + g.X1) / 2), math.round(c.y - (g.Y0 + g.Y1) / 2)}, col, icon)
}

sub_heading :: proc(s: string) {
	im.Dummy({1, 2})
	label(fonts.bold, SZ_SMALL, col32(C_FAINT), strings.to_upper(s, context.temp_allocator))
}

// ---- Rows -------------------------------------------------------------------

// A clickable list row with icon, label, sublabel and a selected state.
// Returns true when clicked.
device_row :: proc(id: string, icon, title, sub: string, selected: bool, accent: u32, dim := false, right := "") -> bool {
	w := im.GetContentRegionAvail().x
	h: f32 = sub != "" ? 40 : 32
	p := im.GetCursorScreenPos()
	clicked := im.InvisibleButton(cstr(id), {w, h})
	hovered := im.IsItemHovered()
	if hovered {im.SetMouseCursor(.Hand)}
	d := dl()
	if selected {
		im.DrawList_AddRectFilled(d, p, {p.x + w, p.y + h}, col32(accent, 0.13), 8)
		im.DrawList_AddRectFilled(d, {p.x, p.y + 8}, {p.x + 3, p.y + h - 8}, col32(accent), 2)
	} else if hovered {
		im.DrawList_AddRectFilled(d, p, {p.x + w, p.y + h}, col32(C_OVERLAY, 0.05), 8)
	}
	alpha: f32 = dim ? 0.45 : 1
	icon_col := selected ? col32(accent) : col32(C_MUTED, alpha)
	draw_text(fonts.ui, 18, {p.x + 12, p.y + h / 2 - 10}, icon_col, icon)
	tx := p.x + 40
	title_col := col32(C_TEXT, alpha)
	right_w: f32 = 0
	if right != "" {
		right_w = measure(fonts.ui, SZ_SMALL, right).x + 12
	}
	if selected {right_w = max(right_w, 28)}
	im.DrawList_PushClipRect(d, p, {p.x + w - right_w, p.y + h}, true)
	if sub != "" {
		draw_text(selected ? fonts.bold : fonts.ui, SZ_BODY, {tx, p.y + 4}, title_col, title)
		draw_text(fonts.ui, SZ_SMALL, {tx, p.y + 22}, col32(C_MUTED, alpha), sub)
	} else {
		draw_text(selected ? fonts.bold : fonts.ui, SZ_BODY, {tx, p.y + h / 2 - 9}, title_col, title)
	}
	im.DrawList_PopClipRect(d)
	if right != "" {
		sz := measure(fonts.ui, SZ_SMALL, right)
		off: f32 = selected ? 30 : 10
		draw_text(fonts.ui, SZ_SMALL, {p.x + w - sz.x - off, p.y + h / 2 - 8}, col32(C_MUTED, alpha), right)
	}
	if selected {
		draw_text(fonts.ui, 16, {p.x + w - 24, p.y + h / 2 - 9}, col32(accent), ICON_CHECK)
	}
	return clicked
}

// ---- Slider -----------------------------------------------------------------

// Slim slider with a filled track. `v` in [0, max_v]. Returns true while changing.
slider :: proc(id: string, v: ^f32, max_v: f32, accent: u32, width: f32) -> bool {
	h: f32 = 22
	p := im.GetCursorScreenPos()
	im.InvisibleButton(cstr(id), {width, h})
	hovered := im.IsItemHovered()
	active := im.IsItemActive()
	im.SetItemKeyOwner(.MouseWheelY) // wheel adjusts the value instead of scrolling
	changed := false
	if active {
		t := clamp((im.GetMousePos().x - p.x) / width, 0, 1)
		nv := t * max_v
		if math.abs(nv - v^) > 0.004 {
			v^ = nv
			changed = true
		}
	} else if hovered {
		wheel := im.GetIO().MouseWheel
		if wheel != 0 {
			v^ = clamp(v^ + wheel * 0.05, 0, max_v)
			changed = true
		}
	}
	if hovered || active {im.SetMouseCursor(.Hand)}
	d := dl()
	cy := p.y + h / 2
	t := clamp(v^ / max_v, 0, 1)
	im.DrawList_AddRectFilled(d, {p.x, cy - 3}, {p.x + width, cy + 3}, col32(C_TRACK), 3)
	// Over-amplification region (>100%) tinted.
	if max_v > 1 {
		x100 := p.x + width / max_v
		im.DrawList_AddRectFilled(d, {x100, cy - 3}, {p.x + width, cy + 3}, col32(C_ORANGE, 0.12), 3)
	}
	fill := accent
	if v^ > 1 {fill = C_ORANGE}
	im.DrawList_AddRectFilled(d, {p.x, cy - 3}, {p.x + width * t, cy + 3}, col32(fill), 3)
	r: f32 = (hovered || active) ? 8 : 7
	im.DrawList_AddCircleFilled(d, {p.x + width * t, cy}, r + 1.5, col32(0x000000, 0.35))
	im.DrawList_AddCircleFilled(d, {p.x + width * t, cy}, r, col32(0xf2f4f8))
	return changed
}

// Small round icon button. Returns true when clicked.
icon_button :: proc(id: string, icon: string, col: u32, size: f32 = 28, active := false, tooltip := "") -> bool {
	p := im.GetCursorScreenPos()
	clicked := im.InvisibleButton(cstr(id), {size, size})
	hovered := im.IsItemHovered()
	d := dl()
	if active {
		im.DrawList_AddRectFilled(d, p, {p.x + size, p.y + size}, col32(col, 0.16), 8)
	} else if hovered {
		im.DrawList_AddRectFilled(d, p, {p.x + size, p.y + size}, col32(C_OVERLAY, 0.07), 8)
	}
	if hovered {
		im.SetMouseCursor(.Hand)
		if tooltip != "" {tip(tooltip)}
	}
	sz := measure(fonts.ui, 17, icon)
	draw_text(fonts.ui, 17, {p.x + (size - sz.x) / 2, p.y + (size - 18) / 2}, col32(col), icon)
	return clicked
}

// Call inside a tooltip window: lets the popup surface grow to show it fully.
note_overlay :: proc() {
	wp := im.GetWindowPos()
	ws := im.GetWindowSize()
	ui.overlay_bottom = max(ui.overlay_bottom, wp.y + ws.y)
}

tip :: proc(s: string) {
	im.PushStyleVarImVec2(.WindowPadding, {10, 6})
	if im.BeginTooltip() {
		label(fonts.ui, SZ_SMALL, col32(C_TEXT), s)
		note_overlay()
		im.EndTooltip()
	}
	im.PopStyleVar()
}

// ---- Toggle switch ----------------------------------------------------------

toggle_switch :: proc(id: string, on: bool, accent: u32, pending := false) -> bool {
	w, h: f32 = 38, 22
	p := im.GetCursorScreenPos()
	clicked := im.InvisibleButton(cstr(id), {w, h})
	hovered := im.IsItemHovered()
	if hovered {im.SetMouseCursor(.Hand)}
	d := dl()
	bg := on ? col32(accent) : col32(C_TRACK)
	if hovered && !on {bg = col32(C_TRACK_HI)}
	im.DrawList_AddRectFilled(d, p, {p.x + w, p.y + h}, bg, h / 2)
	r := h / 2 - 3
	cx := on ? p.x + w - h / 2 : p.x + h / 2
	knob := col32(0xf5f6fa, pending ? 0.6 : 1)
	im.DrawList_AddCircleFilled(d, {cx, p.y + h / 2}, r, knob)
	return clicked
}

// ---- Segmented control ------------------------------------------------------

// Returns the clicked index or -1.
segmented :: proc(id: string, items: []string, active: int, accent: u32) -> int {
	pad: f32 = 12
	h: f32 = 26
	total: f32 = 0
	widths := make([]f32, len(items), context.temp_allocator)
	for it, i in items {
		widths[i] = measure(fonts.ui, SZ_SMALL + 1, it).x + pad * 2
		total += widths[i]
	}
	p := im.GetCursorScreenPos()
	d := dl()
	im.DrawList_AddRectFilled(d, p, {p.x + total + 4, p.y + h + 4}, col32(C_CARD_HI), 9)
	clicked := -1
	x := p.x + 2
	for it, i in items {
		im.SetCursorScreenPos({x, p.y + 2})
		if im.InvisibleButton(cstr(fmt.tprintf("%s#%d", id, i)), {widths[i], h}) {clicked = i}
		hovered := im.IsItemHovered()
		if hovered {im.SetMouseCursor(.Hand)}
		if i == active {
			im.DrawList_AddRectFilled(d, {x, p.y + 2}, {x + widths[i], p.y + 2 + h}, col32(accent, 0.9), 7)
		} else if hovered {
			im.DrawList_AddRectFilled(d, {x, p.y + 2}, {x + widths[i], p.y + 2 + h}, col32(C_OVERLAY, 0.06), 7)
		}
		tc := i == active ? col32(0x11131a) : col32(C_TEXT, 0.85)
		draw_text(i == active ? fonts.bold : fonts.ui, SZ_SMALL + 1, {x + pad, p.y + 2 + (h - 15) / 2}, tc, it)
		x += widths[i]
	}
	im.SetCursorScreenPos(p)
	im.Dummy({total + 4, h + 4})
	return clicked
}

// ---- History graphs ---------------------------------------------------------

// Which stretch of the histories a set of graphs shows, in seconds before
// now. Live (the default) follows the newest sample; zooming or dragging into
// the past freezes the view there until it's double-clicked.
Graph_View :: struct {
	span:     f64,       // seconds shown (0 = def_span)
	back:     f64,       // age of the right edge when frozen (seconds)
	frozen:   time.Tick, // when back was set; {} = live
	def_span: f64,       // span when not zoomed (0 = config.history_seconds)
	max_span: f64,       // how far it zooms out (0 = the perf histories' reach)
}
perf_view: Graph_View // shared by the system panel's graphs so they stay aligned

GRAPH_MIN_SPAN :: 10

view_span :: proc(v: ^Graph_View) -> f64 {
	if v.span > 0 {return v.span}
	return v.def_span > 0 ? v.def_span : f64(config.history_seconds)
}

@(private = "file")
view_limit :: proc(v: ^Graph_View) -> f64 {return v.max_span > 0 ? v.max_span : graph_span_limit()}

// Age (in seconds) of the view's right edge; grows while frozen so the view stays put.
view_back :: proc(v: ^Graph_View) -> f64 {
	if v.frozen == {} {return 0}
	return v.back + time.duration_seconds(time.tick_since(v.frozen))
}

@(private = "file")
view_set :: proc(v: ^Graph_View, span, back: f64) {
	limit := view_limit(v)
	v.span = clamp(span, GRAPH_MIN_SPAN, limit)
	b := clamp(back, 0, limit - v.span)
	if b < 0.5 {
		v.back, v.frozen = 0, {}
	} else {
		v.back, v.frozen = b, time.tick_now()
	}
}

// Re-apply the view's limits (after max_span changed).
graph_view_clamp :: proc(v: ^Graph_View) {
	if v.span == 0 && v.frozen == {} {return}
	view_set(v, view_span(v), view_back(v))
}

// Scroll zooms around the pointer, drag looks back, double-click returns to live.
graph_view_input :: proc(v: ^Graph_View, id: string, size: Vec2, right_inset: f32) {
	p := im.GetCursorScreenPos()
	im.InvisibleButton(cstr(id), size)
	im.SetItemKeyOwner(.MouseWheelY) // the wheel zooms instead of scrolling the panel
	im.SetItemKeyOwner(.MouseWheelX) // the horizontal wheel pans
	w := size.x - right_inset
	span, back := view_span(v), view_back(v)
	if im.IsItemHovered() {
		if wheel := im.GetIO().MouseWheel; wheel != 0 {
			frac := f64(clamp((p.x + w - im.GetMousePos().x) / w, 0, 1))
			anchor := back + frac * span
			ns := clamp(span * (wheel > 0 ? 0.8 : 1.25), GRAPH_MIN_SPAN, view_limit(v))
			view_set(v, ns, anchor - frac * ns)
		} else if wh := im.GetIO().MouseWheelH; wh != 0 {
			// A notch pans a tenth of the view (>0 = left, into the past).
			view_set(v, span, back + f64(wh) * 0.1 * span)
		}
		if im.IsMouseDoubleClicked(.Left) {v.span, v.back, v.frozen = 0, 0, {}}
		im.SetMouseCursor(.ResizeEW)
		if !im.IsItemActive() && im.IsItemHovered(im.HoveredFlags_DelayNormal) {
			tip("Scroll to zoom · drag or scroll sideways to look back · double-click: live")
		}
	}
	if im.IsItemActive() && im.IsMouseDragging(.Left, 1) {
		view_set(v, span, back + f64(im.GetIO().MouseDelta.x / w) * span)
	}
}

// How far the graphs zoom out: an hour, or back to the oldest stored sample
// (at most 7 days). Reads the CPU history's counters without its lock.
@(private = "file")
graph_span_limit :: proc() -> f64 {
	now := time.to_unix_seconds(time.now())
	return clamp(f64(history_oldest_age(&sysmon.cpu, now)), HISTORY_MAX, HISTORY_SPAN_MAX)
}

// One point per second when zoomed in; when there are more seconds than
// pixels, one averaged point per pixel column. Points with a NaN y are gaps
// (no samples: suspended, daemon not running, rebooting).
@(private = "file")
graph_points :: proc(h: ^History, v: ^Graph_View, x1, w, y1, hgt, max_v: f32) -> []Vec2 {
	if h.count < 2 {return nil}
	span, back := view_span(v), view_back(v)
	now := time.to_unix_seconds(time.now())
	pad: f32 = 2
	x_of := proc(age, back, span: f64, x1, w: f32) -> f32 {return x1 - w * f32((age - back) / span)}
	y_of := proc(val, max_v, y1, hgt, pad: f32) -> f32 {return y1 - pad - (hgt - pad * 2) * clamp(val, 0, max_v) / max_v}
	oldest := history_oldest_age(h, now)
	pts: [dynamic]Vec2
	pts.allocator = context.temp_allocator
	if span <= f64(w) {
		// Include one sample beyond each edge so the line reaches the frame.
		a0 := max(i64(math.floor(back)) - 1, 0)
		a1 := min(i64(math.ceil(back + span)) + 1, oldest)
		for a := a1; a >= a0; a -= 1 {
			val, _, ok := history_stats(h, a, a, now)
			append(&pts, Vec2{x_of(f64(a), back, span, x1, w), ok ? y_of(val, max_v, y1, hgt, pad) : math.nan_f32()})
		}
	} else {
		cols := int(w)
		per := span / f64(cols)
		for c in 0 ..< cols {
			hi := back + f64(cols - c) * per // older edge of this column
			lo := hi - per
			a0, a1 := max(i64(math.ceil(lo)), 0), min(i64(math.ceil(hi)) - 1, oldest)
			if a0 > a1 {continue}
			val, _, ok := history_stats(h, a0, a1, now)
			append(&pts, Vec2{x1 - w + f32(c) + 0.5, ok ? y_of(val, max_v, y1, hgt, pad) : math.nan_f32()})
		}
	}
	return pts[:]
}

// Largest value inside the view (for auto-scaled graphs).
history_view_max :: proc(h: ^History, v: ^Graph_View) -> f32 {
	back := view_back(v)
	_, m, ok := history_stats(h, i64(back), i64(back + view_span(v)), time.to_unix_seconds(time.now()))
	return ok ? m : 0
}

fmt_age :: proc(s: f64) -> string {
	if s < 90 {return fmt.tprintf("%ds", int(s + 0.5))}
	if s < 5400 {return fmt.tprintf("%d min", int(s / 60 + 0.5))}
	if s < 2 * 86400 {return fmt.tprintf("%.1f h", s / 3600)}
	return fmt.tprintf("%.1f days", s / 86400)
}

Graph_Series :: struct {
	h:     ^History,
	color: u32,
	fill:  bool,
}

// Area graphs of histories in a zoomable view; gaps stay empty.
history_graph_multi :: proc(series: []Graph_Series, v: ^Graph_View, max_v: f32, size: Vec2) {
	right_inset: f32 = 7 // keep the "now" marker fully inside the frame
	p := im.GetCursorScreenPos()
	graph_view_input(v, fmt.tprintf("##hg%p", series[0].h), size, right_inset)
	d := dl()
	x0, y0, x1, y1 := p.x, p.y, p.x + size.x, p.y + size.y
	im.DrawList_AddRectFilled(d, {x0, y0}, {x1, y1}, col32(C_WELL), 8)
	for i in 1 ..< 4 {
		gy := y0 + size.y * f32(i) / 4
		im.DrawList_AddLine(d, {x0 + 1, gy}, {x1 - 1, gy}, col32(C_OVERLAY, 0.035), 1)
	}
	live := view_back(v) == 0
	im.DrawList_PushClipRect(d, {x0, y0}, {x1, y1}, true)
	uv := im.GetFontTexUvWhitePixel()
	for s in series {
		pts := graph_points(s.h, v, x1 - right_inset, size.x - right_inset, y1, size.y, max_v)
		if len(pts) < 2 {continue}
		if s.fill {
			top := col32(s.color, 0.32)
			bot := col32(s.color, 0.02)
			for i in 0 ..< len(pts) - 1 {
				a, b := pts[i], pts[i + 1]
				if math.is_nan(a.y) || math.is_nan(b.y) {continue}
				im.DrawList_PrimReserve(d, 6, 6)
				im.DrawList_PrimVtx(d, a, uv, top)
				im.DrawList_PrimVtx(d, b, uv, top)
				im.DrawList_PrimVtx(d, {b.x, y1}, uv, bot)
				im.DrawList_PrimVtx(d, a, uv, top)
				im.DrawList_PrimVtx(d, {b.x, y1}, uv, bot)
				im.DrawList_PrimVtx(d, {a.x, y1}, uv, bot)
			}
		}
		// One polyline per run of samples; a lone sample between gaps is a dot.
		for i := 0; i < len(pts); {
			if math.is_nan(pts[i].y) {i += 1; continue}
			j := i
			for j + 1 < len(pts) && !math.is_nan(pts[j + 1].y) {j += 1}
			if j > i {
				im.DrawList_AddPolyline(d, &pts[i], i32(j - i + 1), col32(s.color), 1.6)
			} else {
				im.DrawList_AddCircleFilled(d, pts[i], 1, col32(s.color))
			}
			i = j + 1
		}
		if last := pts[len(pts) - 1]; live && !math.is_nan(last.y) {
			im.DrawList_AddCircleFilled(d, last, 3.5, col32(s.color))
			if s.fill {im.DrawList_AddCircle(d, last, 6, col32(s.color, 0.35), 0, 1.5)}
		}
	}
	im.DrawList_PopClipRect(d)
	// Zoomed or looking back: say what's shown.
	if v^ != {} {
		txt := live ? fmt.tprintf("last %s", fmt_age(view_span(v))) : fmt.tprintf("%s · until %s ago · double-click: live", fmt_age(view_span(v)), fmt_age(view_back(v)))
		tsz := measure(fonts.ui, 10.5, txt)
		im.DrawList_AddRectFilled(d, {x0 + 4, y0 + 4}, {x0 + 12 + tsz.x, y0 + 6 + tsz.y}, col32(C_WELL, 0.85), 4)
		draw_text(fonts.ui, 10.5, {x0 + 8, y0 + 5}, col32(live ? C_MUTED : C_ORANGE), txt)
	}
}

// Area graph of one 0..100 history.
history_graph :: proc(h: ^History, v: ^Graph_View, accent: u32, size: Vec2) {
	history_graph_multi({{h, accent, true}}, v, 100, size)
}

// Thin horizontal usage bar.
usage_bar :: proc(frac: f32, col: u32, size: Vec2) {
	p := im.GetCursorScreenPos()
	im.Dummy(size)
	d := dl()
	r := size.y / 2
	im.DrawList_AddRectFilled(d, p, {p.x + size.x, p.y + size.y}, col32(C_TRACK), r)
	f := clamp(frac, 0, 1)
	if f > 0 {
		im.DrawList_AddRectFilled(d, p, {p.x + max(size.x * f, size.y), p.y + size.y}, col, r)
	}
}

// ---- Battery ----------------------------------------------------------------

battery_glyph :: proc(pct: int, charging: bool) -> (icon: string, col: u32) {
	switch {
	case charging:  return ICON_BATTERY_CHARGING, C_GREEN
	case pct < 0:   return ICON_BATTERY_UNKNOWN, C_MUTED
	case pct <= 15: return ICON_BATTERY_20, C_RED
	case pct <= 35: return ICON_BATTERY_20, C_ORANGE
	case pct <= 65: return ICON_BATTERY_50, C_YELLOW
	case pct <= 90: return ICON_BATTERY_80, C_GREEN
	}
	return ICON_BATTERY, C_GREEN
}

// ---- Screen layout ----------------------------------------------------------

Layout_Rect :: struct {
	name:      string,
	x, y, w, h: f32,
	focused:   bool,
	detail:    string,
}

// Draws output rectangles scaled to fit `size`, centered.
draw_layout :: proc(rects: []Layout_Rect, p: Vec2, size: Vec2, compact := false, accent: u32 = C_BLUE) {
	if len(rects) == 0 {return}
	d := dl()
	minx, miny := max(f32), max(f32)
	maxx, maxy := -max(f32), -max(f32)
	for r in rects {
		minx = min(minx, r.x); miny = min(miny, r.y)
		maxx = max(maxx, r.x + r.w); maxy = max(maxy, r.y + r.h)
	}
	bw, bh := maxx - minx, maxy - miny
	if bw <= 0 || bh <= 0 {return}
	s := min(size.x / bw, size.y / bh)
	ox := p.x + (size.x - bw * s) / 2
	oy := p.y + (size.y - bh * s) / 2
	gap: f32 = compact ? 1.5 : 3
	for r in rects {
		a := Vec2{ox + (r.x - minx) * s + gap, oy + (r.y - miny) * s + gap}
		b := Vec2{ox + (r.x - minx + r.w) * s - gap, oy + (r.y - miny + r.h) * s - gap}
		rounding: f32 = compact ? 2.5 : 6
		fill := r.focused ? col32(accent, 0.22) : col32(C_TRACK)
		border := r.focused ? col32(accent, 0.9) : col32(C_TRACK_HI)
		im.DrawList_AddRectFilled(d, a, b, fill, rounding)
		im.DrawList_AddRect(d, a, b, border, rounding, compact ? 1 : 1.5)
		if !compact {
			// Stand on the bottom edge, like a monitor.
			nsz := measure(fonts.bold, SZ_BODY, r.name)
			dsz := measure(fonts.ui, SZ_SMALL, r.detail)
			cx := (a.x + b.x) / 2
			cy := (a.y + b.y) / 2
			bh2 := b.y - a.y
			if bh2 > 38 && b.x - a.x > max(nsz.x, dsz.x) + 8 {
				draw_text(fonts.bold, SZ_BODY, {cx - nsz.x / 2, cy - 17}, col32(C_TEXT), r.name)
				draw_text(fonts.ui, SZ_SMALL, {cx - dsz.x / 2, cy + 2}, col32(C_MUTED), r.detail)
			} else if b.x - a.x > nsz.x + 4 {
				draw_text(fonts.bold, SZ_BODY, {cx - nsz.x / 2, cy - 9}, col32(C_TEXT), r.name)
			}
		}
	}
}

// Irregularly sampled values (e.g. sensors that report on change) over
// [from, to]: a step line (each value holds until the next report), auto
// scaled with a little headroom, with min/max labels. Hovering shows the
// value at the pointer's time; cursor_t (>= 0) draws that readout at a time
// hovered elsewhere (graphs sharing a time axis). Returns the hovered time.
sample_graph :: proc(samples: []Sensor_Sample, from, to: f64, color: u32, unit: string, decimals: int, size: Vec2, cursor_t := -1.0) -> (hover_t: f64, hovered: bool) {
	p := im.GetCursorScreenPos()
	im.Dummy(size)
	d := dl()
	x0, y0, x1, y1 := p.x, p.y, p.x + size.x, p.y + size.y
	im.DrawList_AddRectFilled(d, {x0, y0}, {x1, y1}, col32(C_WELL), 6)
	if im.IsWindowHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem) && im.IsMouseHoveringRect({x0, y0}, {x1, y1}) {
		mx := im.GetMousePos().x
		hover_t, hovered = from + (to - from) * f64(clamp((mx - x0) / size.x, 0, 1)), true
	}
	// One sample is a value held through the whole range (reported before it).
	if len(samples) == 0 {
		msg := "collecting history…"
		msz := measure(fonts.ui, SZ_SMALL, msg)
		draw_text(fonts.ui, SZ_SMALL, {x0 + (size.x - msz.x) / 2, y0 + (size.y - msz.y) / 2}, col32(C_FAINT), msg)
		return
	}
	lo, hi := max(f32), -max(f32)
	for s in samples {
		lo = min(lo, s.v)
		hi = max(hi, s.v)
	}
	pad := max((hi - lo) * 0.15, 0.5)
	vlo, vhi := lo - pad, hi + pad
	xt :: proc(t, from, to: f64, x0, w: f32) -> f32 {return x0 + w * f32(clamp((t - from) / (to - from), 0, 1))}
	yv :: proc(v, vlo, vhi, y0, h: f32) -> f32 {return y0 + h - 4 - (h - 8) * (v - vlo) / (vhi - vlo)}
	pts: [dynamic]Vec2
	pts.allocator = context.temp_allocator
	for s, i in samples {
		x := xt(s.t, from, to, x0, size.x)
		y := yv(s.v, vlo, vhi, y0, size.y)
		if i > 0 {append(&pts, Vec2{x, pts[len(pts) - 1].y})} // hold the previous value
		append(&pts, Vec2{x, y})
	}
	// Extend the last value up to "now".
	append(&pts, Vec2{x1 - 2, pts[len(pts) - 1].y})
	im.DrawList_PushClipRect(d, {x0, y0}, {x1, y1}, true)
	uv := im.GetFontTexUvWhitePixel()
	top := col32(color, 0.25)
	bot := col32(color, 0.02)
	for i in 0 ..< len(pts) - 1 {
		a, b := pts[i], pts[i + 1]
		if b.x <= a.x {continue}
		im.DrawList_PrimReserve(d, 6, 6)
		im.DrawList_PrimVtx(d, a, uv, top)
		im.DrawList_PrimVtx(d, b, uv, top)
		im.DrawList_PrimVtx(d, {b.x, y1}, uv, bot)
		im.DrawList_PrimVtx(d, a, uv, top)
		im.DrawList_PrimVtx(d, {b.x, y1}, uv, bot)
		im.DrawList_PrimVtx(d, {a.x, y1}, uv, bot)
	}
	im.DrawList_AddPolyline(d, &pts[0], i32(len(pts)), col32(color), 1.6)
	for s in samples {
		if s.t >= from {im.DrawList_AddCircleFilled(d, {xt(s.t, from, to, x0, size.x), yv(s.v, vlo, vhi, y0, size.y)}, 2, col32(color))}
	}
	im.DrawList_PopClipRect(d)
	f := fmt.tprintf("%%.%df%%s", decimals)
	hi_s := fmt.tprintf(f, hi, unit)
	lo_s := fmt.tprintf(f, lo, unit)
	// Labels on a backing so the line never runs through them.
	corner_label :: proc(d: ^im.DrawList, pos: Vec2, text: string) {
		sz := measure(fonts.ui, 10.5, text)
		im.DrawList_AddRectFilled(d, {pos.x - 3, pos.y}, {pos.x + sz.x + 3, pos.y + sz.y}, col32(C_WELL, 0.85), 3)
		draw_text(fonts.ui, 10.5, pos, col32(C_MUTED), text)
	}
	corner_label(d, {x0 + 5, y0 + 3}, fmt.tprintf("max %s", hi_s))
	corner_label(d, {x0 + 5, y1 - 15}, fmt.tprintf("min %s", lo_s))

	// Readout: the value held at the cursor's time (the last report before it).
	ct := hovered ? hover_t : cursor_t
	if ct < 0 || ct < samples[0].t {return}
	k := 0
	for k + 1 < len(samples) && samples[k + 1].t <= ct {k += 1}
	v := samples[k].v
	c := color
	cx := xt(ct, from, to, x0, size.x)
	cy := yv(v, vlo, vhi, y0, size.y)
	im.DrawList_AddLine(d, {cx, y0 + 2}, {cx, y1 - 2}, col32(C_OVERLAY, 0.25), 1)
	im.DrawList_AddCircleFilled(d, {cx, cy}, 3.5, col32(c))
	im.DrawList_AddCircle(d, {cx, cy}, 6, col32(c, 0.35), 0, 1.5)
	val := fmt.tprintf(f, v, unit)
	when_s := sample_time_label(ct)
	vw := measure(fonts.bold, SZ_SMALL, val).x
	ww := measure(fonts.ui, 10.5, when_s).x
	bw := vw + ww + 20
	// Beside the cursor line, flipped to its left near the right edge.
	bx := cx + 8
	if bx + bw > x1 - 4 {bx = cx - 8 - bw}
	bx = max(bx, x0 + 4)
	by := y0 + 3
	im.DrawList_AddRectFilled(d, {bx, by}, {bx + bw, by + 18}, col32(C_WELL, 0.92), 4)
	im.DrawList_AddRect(d, {bx, by}, {bx + bw, by + 18}, col32(c, 0.35), 4)
	draw_text(fonts.bold, SZ_SMALL, {bx + 6, by + 1}, col32(c), val)
	draw_text(fonts.ui, 10.5, {bx + 14 + vw, by + 3}, col32(C_MUTED), when_s)
	return
}

// Local wall-clock time of a unix timestamp: "14:32", with the weekday when
// it is not today ("Tue 14:32").
sample_time_label :: proc(t: f64) -> string {
	at := time.unix(i64(t), 0)
	r, ok := clock_read(local_region, at)
	if !ok {return fmt_age(f64(time.to_unix_seconds(time.now())) - t)}
	today, tok := clock_read(local_region, time.now())
	hm := fmt.tprintf("%02d:%02d", r.dt.hour, r.dt.minute)
	if tok && today.dt.date == r.dt.date {return hm}
	return fmt.tprintf("%s %s", WEEKDAYS[weekday_of(r.dt)][:3], hm)
}
