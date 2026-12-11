// The setup window's project editor (Time tracking page): the [project.KEY]
// sections of config.ini as a list, each opening an editor for its name,
// client, colour, billing (paying, hourly rate) and time tracking (short
// breaks counted as work, Claude's background work); plus adding and
// removing projects.
//
// The setup window is its own process: it writes config.ini (comments and
// layout kept) and has the daemon restart to pick the change up, like the
// settings rows. A rename goes through `track rename` instead (the daemon
// when it runs), which also renames the project in the time log and its sway
// workspaces, with backups.
package main

import "core:encoding/ini"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import im "third_party:odin-imgui"

@(private = "file") COLOR_DELAY :: 450 * time.Millisecond
@(private = "file") FORM_LABEL_W :: f32(150) // the label column, in a wide card
@(private = "file") BRIDGE_CHOICES := [?]int{-1, 0, 2, 5, 10, 15, 30}
@(private = "file") BRIDGE_CHOICE_LABELS := [?]string{"Default", "Off", "2 min", "5 min", "10 min", "15 min", "30 min"}

@(private = "file")
sp: struct {
	loaded:         bool,
	stamp:          [2]i64,
	text:           string, // config.ini (heap)
	currency:       string, // [timetracker] currency (heap)
	bridge_default: int,    // [timetracker] bridge_breaks
	// The project being edited ("" = none) and its fields.
	open:           string, // its section (heap)
	name:           [128]u8,
	client:         [128]u8,
	rate:           [24]u8,
	color:          [3]f32,
	color_pending:  bool,
	color_value:    u32,
	color_at:       time.Tick,
	workspaces:     bool, // a rename also renames the sway workspaces
	merge_armed:    bool, // a rename onto an existing name: the first click arms
	remove_armed:   bool,
	// Adding one.
	adding:         bool,
	add_name:       [128]u8,
	add_client:     [128]u8,
	add_focus:      bool,
	// Feedback.
	err:            string, // heap
	saved:          bool,   // something was written since the editor opened
	result:         string, // a rename's or removal's report (heap), until dismissed
	result_ok:      bool,
}

@(private = "file")
set_heap :: proc(dst: ^string, s: string) {
	if dst^ == s {return}
	delete(dst^)
	dst^ = strings.clone(s)
}

@(private = "file")
buf_put :: proc(buf: []u8, s: string) {
	for &b in buf {b = 0}
	copy(buf[:len(buf) - 1], s)
}

@(private = "file")
buf_text :: proc(buf: []u8) -> string {return strings.trim_space(string(cstring(raw_data(buf))))}

@(private = "file")
color_floats :: proc(c: u32) -> [3]f32 {
	return {f32((c >> 16) & 0xff) / 255, f32((c >> 8) & 0xff) / 255, f32(c & 0xff) / 255}
}

// Re-read config.ini when it changed (here, by the daemon's Time panel, by hand).
@(private = "file")
projects_reload :: proc(force := false) {
	stamp := config_stamp_now()
	if sp.loaded && !force && stamp == sp.stamp {return}
	sp.loaded, sp.stamp = true, stamp
	path := config_path()
	defer delete(path)
	data, err := os.read_entire_file(path, context.temp_allocator)
	set_heap(&sp.text, err == nil ? string(data) : "")
	m, _ := ini.load_map_from_string(sp.text, context.temp_allocator)
	cur := strings.trim_space(unquote(strings.trim_space(m["timetracker"]["currency"])))
	set_heap(&sp.currency, cur != "" ? cur : "€")
	sp.bridge_default = 0
	if v, has := m["timetracker"]["bridge_breaks"]; has {sp.bridge_default = parse_int_lim(unquote(v), LIM_BRIDGE_BREAKS)}
	if sp.open != "" && !project_open_exists() {editor_close()}
}

@(private = "file")
config_stamp_now :: proc() -> [2]i64 {
	path := config_path()
	defer delete(path)
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil {return {}}
	return {time.to_unix_nanoseconds(fi.modification_time), fi.size}
}

@(private = "file")
project_open_exists :: proc() -> bool {
	for p in config_projects(sp.text) {if p.section == sp.open {return true}}
	return false
}

@(private = "file")
editor_open :: proc(p: Project_Conf) {
	editor_close()
	sp.open = strings.clone(p.section)
	buf_put(sp.name[:], p.name)
	buf_put(sp.client[:], p.client)
	buf_put(sp.rate[:], p.rate > 0 ? fmt_rate(p.rate) : "")
	sp.color = color_floats(p.color)
	sp.workspaces = true
	sp.adding = false
}

@(private = "file")
editor_close :: proc() {
	if sp.color_pending {color_flush()}
	delete(sp.open)
	sp.open = ""
	sp.merge_armed, sp.remove_armed, sp.saved = false, false, false
	set_heap(&sp.err, "")
}

// After writing config.ini: re-read it, and have the daemon load it.
@(private = "file")
written :: proc(what: string) {
	log.infof("setup projects: %s", what)
	projects_reload(true)
	settings_request_restart()
	sp.saved = true
	set_heap(&sp.err, "")
	request_redraw(2)
}

@(private = "file")
set_key :: proc(section, key, value: string) {
	if !config_set_value(section, key, value) {
		set_heap(&sp.err, "couldn't write the config file")
		return
	}
	written(fmt.tprintf("[%s] %s = %s", section, key, value))
}

@(private = "file")
unset_key :: proc(section, key: string) {
	if !config_remove_value(section, key) {
		set_heap(&sp.err, "couldn't write the config file")
		return
	}
	written(fmt.tprintf("[%s] %s removed", section, key))
}

@(private = "file")
color_flush :: proc() {
	sp.color_pending = false
	if sp.open == "" {return}
	set_key(sp.open, "color", fmt.tprintf("#%06x", sp.color_value))
}

// From the setup loop: writes a colour once the picker rests. Returns ms
// until that's due (-1: nothing).
projects_tick :: proc() -> int {
	if !sp.color_pending {return -1}
	left := COLOR_DELAY - time.tick_since(sp.color_at)
	if left > 0 {return int(time.duration_milliseconds(left)) + 1}
	color_flush()
	request_redraw(1)
	return -1
}

// ---- Drawing --------------------------------------------------------------------

// A labelled line of the editor: the label on the left in a wide card, above
// the control in a narrow one. Returns the control's width; end with form_end.
@(private = "file")
form_begin :: proc(label: string, inner: f32) -> f32 {
	p := im.GetCursorScreenPos()
	if inner >= 520 {
		draw_text(fonts.bold, SZ_SMALL + 1, {p.x, p.y + 6}, col32(C_MUTED), label)
		im.SetCursorScreenPos({p.x + FORM_LABEL_W, p.y})
		im.BeginGroup()
		return inner - FORM_LABEL_W
	}
	draw_text(fonts.bold, SZ_SMALL + 1, {p.x, p.y}, col32(C_MUTED), label)
	im.SetCursorScreenPos({p.x, p.y + 20})
	im.BeginGroup()
	return inner
}

@(private = "file")
form_end :: proc(_: f32) {
	im.EndGroup()
	im.Dummy({1, 10})
}

// A text field drawn like the Time panel's. done: Enter, or left after an edit.
@(private = "file")
field :: proc(id: string, buf: []u8, width: f32, hint: string, accent: u32, valid := true, flags: im.InputTextFlags = {}, mono := false) -> (done: bool) {
	fp := im.GetCursorScreenPos()
	fe := fp + Vec2{width, SZ_BODY + 12}
	field_fill(fp, fe, 7, col32(C_WELL))
	im.PushFontFloat(mono ? fonts.mono : fonts.ui, SZ_BODY)
	im.PushStyleVarImVec2(.FramePadding, {9, 6})
	im.PushStyleVar(.FrameBorderSize, 0)
	im.PushStyleColorImVec4(.FrameBg, {})
	im.PushStyleColorImVec4(.FrameBgHovered, {})
	im.PushStyleColorImVec4(.FrameBgActive, {})
	im.PushStyleColorImVec4(.TextDisabled, rgba(C_FAINT))
	im.SetNextItemWidth(width)
	entered := im.InputTextWithHint(cstr(id), cstr(hint), cstring(raw_data(buf)), uint(len(buf)), flags + {.EnterReturnsTrue})
	active := im.IsItemActive()
	done = entered || im.IsItemDeactivatedAfterEdit()
	im.PopStyleColor(4)
	im.PopStyleVar(2)
	im.PopFont()
	field_outline(fp, fe, 7, active ? col32(accent, 0.85) : valid ? col32(C_BORDER) : col32(C_RED, 0.7))
	return
}

// A toggle with its text on the right. Returns true when clicked.
@(private = "file")
toggle_row :: proc(id: string, on: bool, accent: u32, icon, text: string) -> bool {
	tp := im.GetCursorScreenPos()
	clicked := toggle_switch(id, on, accent)
	draw_text(fonts.ui, 14, {tp.x + 48, tp.y + 3}, col32(on ? accent : C_FAINT), icon)
	draw_text(fonts.ui, SZ_SMALL + 1, {tp.x + 70, tp.y + 3}, col32(on ? C_TEXT : C_MUTED), text)
	return clicked
}

// A small text link. Returns true when clicked.
@(private = "file")
link :: proc(id, text: string, accent: u32, tooltip := "") -> bool {
	p := im.GetCursorScreenPos()
	sz := measure(fonts.ui, SZ_SMALL, text)
	clicked := im.InvisibleButton(cstr(id), sz + {0, 4})
	hov := im.IsItemHovered()
	if hov {
		im.SetMouseCursor(.Hand)
		if tooltip != "" {tip(tooltip)}
	}
	draw_text(fonts.ui, SZ_SMALL, {p.x, p.y + 1}, col32(accent, hov ? 1 : 0.8), text)
	return clicked
}

@(private = "file")
fmt_rate_money :: proc(rate: f64) -> string {
	cur := sp.currency
	if len(cur) > 1 && cur[0] >= 'A' && cur[0] <= 'Z' {return fmt.tprintf("%s %s", fmt_rate(rate), cur)}
	return fmt.tprintf("%s%s", cur, fmt_rate(rate))
}

// The Projects card, from (x, y) over `width`.
draw_projects :: proc(x, y, width: f32) {
	projects_reload()
	projects := config_projects(sp.text)
	accent := C_GREEN
	im.SetCursorScreenPos({x, y})
	card_begin("projects-editor", width)
	inner := im.GetContentRegionAvail().x
	card_title(ICON_PROGRESS_CLOCK, "Projects", accent, len(projects) == 1 ? "1 project" : fmt.tprintf("%d projects", len(projects)))
	wrapped(fonts.ui, SZ_SMALL, C_FAINT, `"wlperch track <project>" (or the Time panel) opens a project's workspaces ("<name> 1", "<name> 2"… one per monitor); time counts while one of them is focused. Changes are saved to config.ini and the daemon restarts to apply them.`, inner)
	im.Dummy({1, 6})

	if sp.result != "" {
		rp := im.GetCursorScreenPos()
		col := sp.result_ok ? C_GREEN : C_RED
		im.SetCursorScreenPos({rp.x + 10, rp.y + 8})
		wrapped(fonts.ui, SZ_SMALL, sp.result_ok ? C_MUTED : C_RED, sp.result, inner - 54)
		bot := im.GetItemRectMax().y + 8
		field_outline({rp.x, rp.y}, {rp.x + inner, bot}, 8, col32(col, 0.45))
		im.SetCursorScreenPos({rp.x + inner - 30, rp.y + 2})
		if icon_button("##projects-result-close", ICON_CLOSE, C_MUTED, 26, tooltip = "Dismiss") {set_heap(&sp.result, "")}
		im.SetCursorScreenPos({rp.x, bot + 8})
		im.Dummy({inner, 1})
	}

	if len(projects) == 0 && !sp.adding {
		wrapped(fonts.ui, SZ_BODY, C_MUTED, "No projects yet.", inner)
		im.Dummy({1, 4})
	}
	toggle: string
	for p, i in projects {
		if i > 0 {
			lp := im.GetCursorScreenPos()
			im.DrawList_AddLine(dl(), {lp.x, lp.y + 1}, {lp.x + inner, lp.y + 1}, col32(C_BORDER), 1)
			im.Dummy({inner, 2})
		}
		if project_row(p, inner) {toggle = p.section}
		if sp.open == p.section {draw_editor(p, projects, inner)}
	}
	if toggle != "" {
		if sp.open == toggle {
			editor_close()
		} else {
			for p in projects {if p.section == toggle {editor_open(p)}}
		}
	}

	im.Dummy({1, 6})
	if sp.adding {
		draw_add(projects, inner, accent)
	} else if pill_button("##project-add", "+  Add project", accent) {
		editor_close()
		sp.adding = true
		sp.add_focus = true
		buf_put(sp.add_name[:], "")
		buf_put(sp.add_client[:], "")
	}
	im.Dummy({1, 2})
	card_end()
}

// The project's line: colour, name, client, what's set. True when clicked.
@(private = "file")
project_row :: proc(p: Project_Conf, inner: f32) -> bool {
	H :: f32(40)
	pos := im.GetCursorScreenPos()
	open := sp.open == p.section
	clicked := im.InvisibleButton(cstr(fmt.tprintf("##project:%s", p.section)), {inner, H})
	hov := im.IsItemHovered()
	if hov {
		im.SetMouseCursor(.Hand)
		tip(open ? "Close the editor" : fmt.tprintf("Edit %s: name, client, colour, billing and time tracking", p.name))
	}
	if hov || open {im.DrawList_AddRectFilled(dl(), pos, pos + Vec2{inner, H}, col32(open ? p.color : C_OVERLAY, open ? 0.10 : 0.05), 8)}
	cy := pos.y + H / 2
	im.DrawList_AddCircleFilled(dl(), {pos.x + 16, cy}, 6, col32(p.color))
	nx := pos.x + 32
	draw_text(fonts.bold, SZ_BODY, {nx, cy - 9}, col32(C_TEXT), p.name)
	nx += measure(fonts.bold, SZ_BODY, p.name).x + 10
	if p.client != "" {
		draw_text(fonts.ui, SZ_SMALL + 1, {nx, cy - 8}, col32(C_MUTED), p.client)
	} else {
		draw_text(fonts.ui, SZ_SMALL + 1, {nx, cy - 8}, col32(C_FAINT), "personal")
	}

	// From the right: the chevron, then what's set.
	rx := pos.x + inner - 12
	chev := open ? ICON_CHEVRON_DOWN : ICON_PENCIL
	csz := measure(fonts.ui, 15, chev)
	draw_text(fonts.ui, 15, {rx - csz.x, cy - 9}, col32(open || hov ? p.color : C_FAINT), chev)
	rx -= csz.x + 16
	chip :: proc(rx: ^f32, cy: f32, icon, text: string, col: u32) {
		if text != "" {
			tw := measure(fonts.ui, SZ_SMALL, text).x
			draw_text(fonts.ui, SZ_SMALL, {rx^ - tw, cy - 7}, col32(col), text)
			rx^ -= tw + 4
		}
		if icon != "" {
			iw := measure(fonts.ui, 14, icon).x
			draw_text(fonts.ui, 14, {rx^ - iw, cy - 9}, col32(col), icon)
			rx^ -= iw
		}
		rx^ -= 14
	}
	if p.claude {chip(&rx, cy, ICON_CLAUDE, "", C_PURPLE)}
	if p.bridge > 0 {chip(&rx, cy, "", fmt.tprintf("breaks < %d min count", p.bridge), C_MUTED)}
	if p.bridge == 0 && sp.bridge_default > 0 {chip(&rx, cy, "", "no break bridging", C_MUTED)}
	if p.paying {chip(&rx, cy, ICON_PAYING, p.rate > 0 ? fmt.tprintf("%s/h", fmt_rate_money(p.rate)) : "", C_GREEN)}
	im.SetCursorScreenPos({pos.x, pos.y + H})
	im.Dummy({inner, 1})
	return clicked
}

// The editor under an open project's row.
@(private = "file")
draw_editor :: proc(p: Project_Conf, projects: []Project_Conf, inner: f32) {
	PAD :: f32(14)
	top := im.GetCursorScreenPos()
	w := inner - 2 * PAD
	im.SetCursorScreenPos({top.x + PAD, top.y + 12})
	im.BeginGroup()
	acc := p.color

	// ---- Name (a rename: the time log, config.ini and the workspaces) ----
	{
		cw := form_begin("Name", w)
		new := buf_text(sp.name[:])
		problem := new == p.name ? "" : project_name_problem(new)
		merge_with := ""
		for o in projects {
			if o.section != p.section && strings.equal_fold(o.name, new) {merge_with = o.name}
		}
		fw := min(cw, 300)
		bp := im.GetCursorScreenPos()
		entered := field(fmt.tprintf("##pname:%s", p.section), sp.name[:], fw, "Name", acc, problem == "", {.AutoSelectAll})
		changed := new != p.name && problem == ""
		if changed {
			lbl := merge_with != "" ? (sp.merge_armed ? "Click again to merge" : fmt.tprintf("Merge into %s", merge_with)) : "Rename"
			im.SetCursorScreenPos({bp.x + fw + 8, bp.y})
			go := pill_button(fmt.tprintf("##prename:%s", p.section), lbl, merge_with != "" ? C_ORANGE : acc, true)
			if entered && merge_with == "" {go = true}
			if go {
				if merge_with != "" && !sp.merge_armed {
					sp.merge_armed = true
				} else {
					rename(p, new, merge_with != "" || sp.merge_armed)
					form_end(w)
					im.EndGroup()
					return // the list changed under us
				}
			}
			im.SetCursorScreenPos({bp.x + fw + 8 + measure(fonts.bold, SZ_SMALL + 1, lbl).x + 24 + 8, bp.y})
			if pill_button(fmt.tprintf("##prename-undo:%s", p.section), "Undo", C_MUTED) {
				buf_put(sp.name[:], p.name)
				sp.merge_armed = false
			}
			im.SetCursorScreenPos({bp.x, bp.y + SZ_BODY + 16})
		}
		if !changed {sp.merge_armed = false}
		switch {
		case problem != "":
			wrapped(fonts.ui, SZ_SMALL, C_RED, fmt.tprintf("Can't rename: %s", problem), cw)
		case changed && merge_with != "":
			wrapped(fonts.ui, SZ_SMALL, C_ORANGE, fmt.tprintf("%s exists: renaming merges both projects into %s, their time included (overlaps counted once). Backups of the log and config.ini are kept.", merge_with, merge_with), cw)
		case changed:
			wrapped(fonts.ui, SZ_SMALL, C_FAINT, fmt.tprintf("Renames %s in the time log and config.ini (backups kept).", p.name), cw)
		case:
			wrapped(fonts.ui, SZ_SMALL, C_FAINT, fmt.tprintf("Its workspaces are \"%s 1\", \"%s 2\"…  Section [%s] in config.ini.", p.name, p.name, p.section), cw)
		}
		if changed {
			im.Dummy({1, 2})
			if toggle_row(fmt.tprintf("##pws:%s", p.section), sp.workspaces, acc, ICON_MONITORS, "Also rename its sway workspaces") {sp.workspaces = !sp.workspaces}
			if !sp.workspaces {
				wrapped(fonts.ui, SZ_SMALL, C_ORANGE, fmt.tprintf("Off: workspaces named \"%s N\" stop counting until the project is reopened under its new name.", p.name), cw)
			}
		}
		form_end(w)
	}

	// ---- Client ----
	{
		cw := form_begin("Client", w)
		if field(fmt.tprintf("##pclient:%s", p.section), sp.client[:], min(cw, 300), "none (a personal project)", acc) {
			c := buf_text(sp.client[:])
			if c != p.client {
				if c == "" {unset_key(p.section, "client")} else {set_key(p.section, "client", c)}
			}
		}
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, "Who the work is for: logged with each stretch of time and in the export. Empty for personal projects.", cw)
		form_end(w)
	}

	// ---- Colour ----
	{
		cw := form_begin("Colour", w)
		bp := im.GetCursorScreenPos()
		im.PushStyleVar(.FrameRounding, 7)
		im.PushStyleVarImVec2(.FramePadding, {6, 6})
		if im.ColorEdit3(cstr(fmt.tprintf("##pcolor:%s", p.section)), &sp.color, {.NoInputs, .NoLabel, .NoAlpha, .NoOptions, .NoDragDrop}) {
			sp.color_value = u32(clamp(sp.color[0], 0, 1) * 255 + 0.5) << 16 | u32(clamp(sp.color[1], 0, 1) * 255 + 0.5) << 8 | u32(clamp(sp.color[2], 0, 1) * 255 + 0.5)
			sp.color_pending = true
			sp.color_at = time.tick_now()
		}
		im.PopStyleVar(2)
		shown := sp.color_pending ? sp.color_value : p.color
		draw_text(fonts.mono, SZ_BODY, {bp.x + 36, bp.y + 5}, col32(C_TEXT), fmt.tprintf("#%06x", shown))
		im.SetCursorScreenPos({bp.x + 36 + measure(fonts.mono, SZ_BODY, "#000000").x + 14, bp.y + 6})
		if p.color_set && !sp.color_pending {
			if link(fmt.tprintf("##pcolor-auto:%s", p.section), "↺ automatic", acc, "Remove its colour from config.ini: one from the palette, by its place in the list") {
				unset_key(p.section, "color")
				projects_reload(true)
				for q in config_projects(sp.text) {if q.section == p.section {sp.color = color_floats(q.color)}}
			}
		} else if !p.color_set {
			draw_text(fonts.ui, SZ_SMALL, {im.GetCursorScreenPos().x, bp.y + 7}, col32(C_FAINT), "automatic")
		}
		im.SetCursorScreenPos({bp.x, bp.y + 30})
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, "Its colour in the Time panel, the bar and the timeline.", cw)
		form_end(w)
	}

	// ---- Billing ----
	{
		cw := form_begin("Billing", w)
		if toggle_row(fmt.tprintf("##ppaying:%s", p.section), p.paying, acc, ICON_PAYING, "Paying job") {
			if p.paying {unset_key(p.section, "paying")} else {set_key(p.section, "paying", "true")}
		}
		im.Dummy({1, 2})
		if p.paying {
			rp := im.GetCursorScreenPos()
			lbl := "Hourly rate"
			draw_text(fonts.ui, SZ_SMALL + 1, {rp.x, rp.y + 6}, col32(C_MUTED), lbl)
			fx := rp.x + measure(fonts.ui, SZ_SMALL + 1, lbl).x + 12
			draw_text(fonts.ui, SZ_SMALL + 1, {fx, rp.y + 6}, col32(C_MUTED), sp.currency)
			fx += measure(fonts.ui, SZ_SMALL + 1, sp.currency).x + 6
			im.SetCursorScreenPos({fx, rp.y})
			text, _ := strings.replace_all(buf_text(sp.rate[:]), ",", ".", context.temp_allocator)
			r, ok := strconv.parse_f64(text)
			valid := text == "" || (ok && r >= 0)
			if field(fmt.tprintf("##prate:%s", p.section), sp.rate[:], 100, "none", acc, valid, {.CharsDecimal}, mono = true) && valid {
				if text == "" || r == 0 {
					if p.rate > 0 {unset_key(p.section, "rate")}
				} else if r != p.rate {
					set_key(p.section, "rate", fmt_rate(r))
				}
			}
			draw_text(fonts.ui, SZ_SMALL, {fx + 110, rp.y + 7}, col32(valid ? C_FAINT : C_RED), valid ? "per hour" : "a number, like 85 or 92.50")
			im.SetCursorScreenPos({rp.x, rp.y + SZ_BODY + 16})
			wrapped(fonts.ui, SZ_SMALL, C_FAINT, fmt.tprintf("Marked with a cash icon; the export adds the rate and the amount. The currency (%s) is the Currency setting above.", sp.currency), cw)
		} else {
			wrapped(fonts.ui, SZ_SMALL, C_FAINT, "A paid job gets a cash icon and an hourly rate; the export adds the rate and the amount.", cw)
		}
		form_end(w)
	}

	// ---- Time tracking ----
	{
		cw := form_begin("Time tracking", w)
		draw_text(fonts.ui, SZ_SMALL + 1, im.GetCursorScreenPos() + {0, 2}, col32(C_TEXT), "Count breaks shorter than this as work")
		im.Dummy({1, 20})
		active := -1
		for v, k in BRIDGE_CHOICES {if v == p.bridge {active = k}}
		labels := BRIDGE_CHOICE_LABELS
		labels[0] = sp.bridge_default > 0 ? fmt.tprintf("Default (%d min)", sp.bridge_default) : "Default (off)"
		if segmented_width_fits(labels[:], cw) {
			sy := im.GetCursorScreenPos()
			if k := segmented(fmt.tprintf("##pbridge:%s", p.section), labels[:], active, acc); k >= 0 && k != active {
				if BRIDGE_CHOICES[k] < 0 {unset_key(p.section, "bridge_breaks")} else {set_key(p.section, "bridge_breaks", fmt.tprintf("%d", BRIDGE_CHOICES[k]))}
			}
			im.SetCursorScreenPos({sy.x, sy.y + 34})
		} else {
			im.SetNextItemWidth(min(cw, 220))
			preview := active >= 0 ? labels[active] : fmt.tprintf("%d min", p.bridge)
			im.PushStyleVarImVec2(.FramePadding, {10, 5})
			im.PushStyleVar(.FrameRounding, 7)
			if im.BeginCombo(cstr(fmt.tprintf("##pbridge-c:%s", p.section)), cstr(preview), {}) {
				for l, k in labels {
					if im.Selectable(cstr(fmt.tprintf("%s##%d", l, k)), k == active) && k != active {
						if BRIDGE_CHOICES[k] < 0 {unset_key(p.section, "bridge_breaks")} else {set_key(p.section, "bridge_breaks", fmt.tprintf("%d", BRIDGE_CHOICES[k]))}
					}
				}
				im.EndCombo()
			}
			im.PopStyleVar(2)
		}
		eff := p.bridge >= 0 ? p.bridge : sp.bridge_default
		why: string
		switch {
		case active < 0:
			why = fmt.tprintf("%d min (set in config.ini). ", p.bridge)
		}
		if eff > 0 {
			why = fmt.tprintf("%sA break under %d min between two stretches of %s counts as work for it (e.g. waiting for a build). The log keeps every break, so this applies to past days too.", why, eff, p.name)
		} else {
			why = fmt.tprintf("%sEvery break pauses %s.", why, p.name)
		}
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, why, cw)
		im.Dummy({1, 6})
		if toggle_row(fmt.tprintf("##pclaude:%s", p.section), p.claude, acc, ICON_CLAUDE, "Count Claude's background work") {
			if p.claude {unset_key(p.section, "claude_counts")} else {set_key(p.section, "claude_counts", "true")}
		}
		im.Dummy({1, 2})
		cwhy := p.claude ? fmt.tprintf("While Claude Code works in a terminal on one of %s's workspaces, the time counts for %s, also when you're elsewhere. Time you work on it yourself counts once.", p.name, p.name) : fmt.tprintf("Off: Claude working on %s's workspaces is logged but doesn't count. Turning it on counts past days too.", p.name)
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, cwhy, cw)
		form_end(w)
	}

	// ---- Remove, and how the edits went ----
	{
		lbl := sp.remove_armed ? "Click again to remove" : "Remove project"
		if pill_button(fmt.tprintf("##premove:%s", p.section), lbl, C_RED, sp.remove_armed) {
			if sp.remove_armed {
				remove(p)
				im.EndGroup()
				return
			}
			sp.remove_armed = true
		}
		if im.IsItemHovered() {tip(fmt.tprintf("Removes [%s] from config.ini (a backup is kept). The time log keeps its hours;\nits workspaces stop counting.", p.section))}
		im.SameLine(0, 8)
		if pill_button(fmt.tprintf("##pclose:%s", p.section), "Done", C_MUTED) {
			editor_close()
			im.EndGroup()
			return
		}
		im.SameLine(0, 14)
		np := im.GetCursorScreenPos()
		note, col := "", C_FAINT
		pending, ok := settings_restart_state()
		switch {
		case sp.err != "":
			note, col = fmt.tprintf("%s %s", ICON_ALERT, sp.err), C_RED
		case sp.remove_armed:
			note, col = "The time log keeps its hours", C_ORANGE
		case sp.color_pending:
			note = "…"
		case sp.saved && pending:
			note = "saved; applying…"
		case sp.saved && ok:
			note, col = fmt.tprintf("%s applied", ICON_CHECK), C_GREEN
		case sp.saved:
			note = "saved; applies when the daemon starts"
		}
		draw_text(fonts.ui, SZ_SMALL, {np.x, np.y + 7}, col32(col), note)
		im.NewLine()
	}

	im.EndGroup()
	bot := im.GetItemRectMax().y + 12
	field_outline({top.x, top.y + 4}, {top.x + inner, bot}, 10, col32(acc, 0.45))
	im.SetCursorScreenPos({top.x, bot + 8})
	im.Dummy({inner, 1})
}

@(private = "file")
segmented_width_fits :: proc(items: []string, width: f32) -> bool {
	w: f32 = 4
	for it in items {w += measure(fonts.ui, SZ_SMALL + 1, it).x + 24}
	return w <= width
}

@(private = "file")
rename :: proc(p: Project_Conf, new: string, merge: bool) {
	old := strings.clone(p.name, context.temp_allocator)
	report, ok := track_rename_request(old, new, {merge = merge, workspaces = sp.workspaces})
	if !ok && !merge && strings.contains(report, "--merge") {
		// Only the time log knew the name: confirm the merge first.
		sp.merge_armed = true
		set_heap(&sp.err, fmt.tprintf("%q is in the time log already: click again to merge into it", new))
		return
	}
	r, _ := strings.replace_all(strings.trim_space(report), "\n  ", "\n·  ", context.temp_allocator)
	set_heap(&sp.result, r)
	sp.result_ok = ok
	editor_close()
	projects_reload(true)
	if ok {
		// Keep editing it under its new name.
		for q in config_projects(sp.text) {
			if strings.equal_fold(q.name, new) {
				editor_open(q)
				break
			}
		}
	}
	request_redraw(2)
}

@(private = "file")
remove :: proc(p: Project_Conf) {
	name := strings.clone(p.name, context.temp_allocator)
	section := strings.clone(p.section, context.temp_allocator)
	backup, ok := config_edit_with_backup("remove", proc(text: string, d: [3]string) -> string {
		return config_remove_project(text, d[0])
	}, {section, "", ""})
	editor_close()
	if !ok {
		set_heap(&sp.result, fmt.tprintf("Couldn't remove %s: config.ini couldn't be written.", name))
		sp.result_ok = false
		return
	}
	written(fmt.tprintf("removed [%s]", section))
	sp.saved = false
	set_heap(&sp.result, fmt.tprintf("Removed %s from config.ini (backup: %s). Its hours stay in the time log; workspaces named \"%s N\" no longer count. Adding a project with the same name picks them up again.", name, backup, name))
	sp.result_ok = true
}

@(private = "file")
draw_add :: proc(projects: []Project_Conf, inner: f32, accent: u32) {
	PAD :: f32(14)
	top := im.GetCursorScreenPos()
	w := inner - 2 * PAD
	im.SetCursorScreenPos({top.x + PAD, top.y + 12})
	im.BeginGroup()
	draw_text(fonts.bold, SZ_BODY, im.GetCursorScreenPos(), col32(C_TEXT), "New project")
	im.Dummy({1, 22})

	name := buf_text(sp.add_name[:])
	problem := name == "" ? "" : config_project_add_problem(name, projects)
	cw := form_begin("Name", w)
	if sp.add_focus {
		im.SetKeyboardFocusHere()
		sp.add_focus = false
	}
	entered := field("##padd-name", sp.add_name[:], min(cw, 300), "e.g. ACME website", accent, problem == "")
	if problem != "" {
		wrapped(fonts.ui, SZ_SMALL, C_RED, problem, cw)
	} else if name != "" {
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, fmt.tprintf("Saved as [project.%s]; its workspaces will be \"%s 1\", \"%s 2\"…", config_project_key(name, projects), name, name), cw)
	} else {
		wrapped(fonts.ui, SZ_SMALL, C_FAINT, "Also the name of its sway workspaces.", cw)
	}
	form_end(w)
	cw = form_begin("Client", w)
	entered2 := field("##padd-client", sp.add_client[:], min(cw, 300), "none (a personal project)", accent)
	form_end(w)

	can := name != "" && problem == ""
	if (pill_button("##padd-go", "Add project", accent, true) || ((entered || entered2) && im.IsKeyPressed(.Enter))) && can {
		section, why, ok := config_add_project_file(name, buf_text(sp.add_client[:]))
		if ok {
			sp.adding = false
			written(fmt.tprintf("added [%s]", section))
			for q in config_projects(sp.text) {
				if q.section == section {
					editor_open(q)
					sp.saved = true
				}
			}
		} else {
			set_heap(&sp.err, why)
		}
	}
	im.SameLine(0, 8)
	if pill_button("##padd-cancel", "Cancel", C_MUTED) {
		sp.adding = false
		set_heap(&sp.err, "")
	}
	if sp.err != "" && sp.open == "" {
		im.SameLine(0, 14)
		np := im.GetCursorScreenPos()
		draw_text(fonts.ui, SZ_SMALL, {np.x, np.y + 7}, col32(C_RED), fmt.tprintf("%s %s", ICON_ALERT, sp.err))
		im.NewLine()
	}
	im.EndGroup()
	bot := im.GetItemRectMax().y + 12
	field_outline({top.x, top.y + 4}, {top.x + inner, bot}, 10, col32(accent, 0.45))
	im.SetCursorScreenPos({top.x, bot + 8})
	im.Dummy({inner, 1})
}
