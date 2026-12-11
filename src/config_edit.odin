// Editing config.ini in place: single keys set or removed while comments,
// blank lines and order stay as they are. Plus the table of settings the
// setup window offers (setup_settings.odin), validated with the same limits
// config_load clamps to.
package main

import "core:encoding/ini"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

// ---- The ini writer ------------------------------------------------------------

// "[name]" -> name, as core:encoding/ini reads a section header.
@(private = "file")
ini_header :: proc(trimmed: string) -> (name: string, ok: bool) {
	if len(trimmed) == 0 || trimmed[0] != '[' {return "", false}
	end := strings.index_byte(trimmed, ']')
	if end < 0 {end = len(trimmed)}
	return strings.trim_space(trimmed[1:end]), true
}

// The key of a `key = value` line ("" for comments and anything else).
@(private = "file")
ini_key :: proc(trimmed: string) -> string {
	if len(trimmed) == 0 || trimmed[0] == ';' || trimmed[0] == '#' || trimmed[0] == '[' {return ""}
	eq := strings.index_byte(trimmed, '=')
	if eq < 0 {return ""}
	return strings.trim_space(trimmed[:eq])
}

// How a value is written: as is, or quoted when the reader would otherwise
// lose something (surrounding spaces, a leading quote). Line breaks become spaces.
ini_format_value :: proc(value: string, allocator := context.temp_allocator) -> string {
	v, _ := strings.replace_all(value, "\r", "", context.temp_allocator)
	v, _ = strings.replace_all(v, "\n", " ", context.temp_allocator)
	needs_quotes := len(v) > 0 && (v[0] == '"' || v[0] == '\'' || strings.trim_space(v) != v)
	if !needs_quotes {return strings.clone(v, allocator)}
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	for r in v {
		if r == '"' || r == '\\' {strings.write_byte(&b, '\\')}
		strings.write_rune(&b, r)
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// `key = value` in [section]: every existing line for that key in the section
// is replaced (keeping its indentation); otherwise the line goes after the
// section's last key, or a new [section] is appended at the end.
ini_set_value :: proc(text, section, key, value: string, allocator := context.temp_allocator) -> string {
	context.allocator = context.temp_allocator
	lines := strings.split_after(text, "\n")
	cur := ""
	matched := false
	insert_after := -1 // line index the new key follows
	has_keys := false
	in_head := false // the header and the comment lines right under it
	for line, i in lines {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {
			cur = name
			in_head = cur == section && insert_after < 0
			if in_head {insert_after = i}
			continue
		}
		if cur == section && ini_key(l) != "" {
			if ini_key(l) == key {matched = true}
			insert_after = i
			has_keys = true
			in_head = false
		} else if in_head && !has_keys && l != "" {
			insert_after = i // no key yet: after the section's leading comments
		} else {
			in_head = false
		}
	}
	entry := fmt.tprintf("%s = %s\n", key, ini_format_value(value))
	b := strings.builder_make(allocator)
	cur = ""
	for line, i in lines {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {cur = name}
		if matched && cur == section && ini_key(l) == key {
			indent := line[:strings.index(line, l)]
			strings.write_string(&b, indent)
			strings.write_string(&b, entry)
			continue
		}
		strings.write_string(&b, line)
		if !matched && i == insert_after {
			if !strings.has_suffix(line, "\n") {strings.write_byte(&b, '\n')}
			strings.write_string(&b, entry)
		}
	}
	if insert_after < 0 {
		out := strings.to_string(b)
		if len(out) > 0 {
			if !strings.has_suffix(out, "\n") {strings.write_byte(&b, '\n')}
			if !strings.has_suffix(strings.to_string(b), "\n\n") {strings.write_byte(&b, '\n')}
		}
		fmt.sbprintf(&b, "[%s]\n%s", section, entry)
	}
	return strings.to_string(b)
}

// Drops every `key = …` line of [section]; comments and the header stay.
ini_remove_key :: proc(text, section, key: string, allocator := context.temp_allocator) -> string {
	lines := strings.split_after(text, "\n", context.temp_allocator)
	b := strings.builder_make(allocator)
	cur := ""
	for line in lines {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {cur = name}
		if cur == section && ini_key(l) == key {continue}
		strings.write_string(&b, line)
	}
	return strings.to_string(b)
}

@(private = "file")
config_rewrite :: proc(edit: proc(text: string, data: [3]string) -> string, data: [3]string) -> bool {
	path := config_path()
	defer delete(path)
	text: string
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		text = string(data)
	} else {
		text = default_config_text()
	}
	out := edit(text, data)
	if out == text {return true}
	dir := path[:strings.last_index_byte(path, '/')]
	os.make_directory_all(dir)
	// Written next to it and renamed over: readers (and inotify watchers)
	// never see half a file. Keeps the file's permissions (sensor keys).
	mode := os.Permissions_Default_File
	if fi, err := os.stat(path, context.temp_allocator); err == nil {mode = fi.mode & os.Permissions_All}
	tmp := strings.concatenate({path, ".wlperch-tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, out, mode) != nil {return false}
	return os.rename(tmp, path) == nil
}

// Set `key = value` in [section] of the config file, keeping everything else
// (comments, order; creates the file with defaults first).
config_set_value :: proc(section, key, value: string) -> bool {
	return config_rewrite(proc(text: string, d: [3]string) -> string {return ini_set_value(text, d[0], d[1], d[2])}, {section, key, value})
}

// Remove `key` from [section]: the default applies again.
config_remove_value :: proc(section, key: string) -> bool {
	return config_rewrite(proc(text: string, d: [3]string) -> string {return ini_remove_key(text, d[0], d[1])}, {section, key, ""})
}

// "[old]" -> "[new]": the header line keeps its indentation and anything after "]".
ini_rename_section :: proc(text, old, new: string, allocator := context.temp_allocator) -> string {
	lines := strings.split_after(text, "\n", context.temp_allocator)
	b := strings.builder_make(allocator)
	for line in lines {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok && name == old {
			indent := line[:strings.index(line, l)]
			close := strings.index_byte(l, ']')
			rest := close >= 0 ? l[close + 1:] : ""
			fmt.sbprintf(&b, "%s[%s]%s%s", indent, new, rest, line[len(indent) + len(l):])
			continue
		}
		strings.write_string(&b, line)
	}
	return strings.to_string(b)
}

// Drops [section]: its header, keys and blank lines. Comments stay (they may
// describe the next section).
ini_remove_section :: proc(text, section: string, allocator := context.temp_allocator) -> string {
	lines := strings.split_after(text, "\n", context.temp_allocator)
	b := strings.builder_make(allocator)
	cur := ""
	for line in lines {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {
			cur = name
			if name == section {continue}
		}
		if cur == section && (l == "" || ini_key(l) != "") {continue}
		strings.write_string(&b, line)
	}
	return strings.to_string(b)
}

Config_Rename :: struct {
	found:       bool,   // a [project.*] named `old`
	section:     string, // its section ("project.wlwidgets")
	new_section: string, // after the rename ("" = unchanged)
	merged_into: string, // merge: the existing section of `new`; the old section is removed
	new_name:    string, // `new`, or the existing project's spelling of it
}

// Rename the time-tracking project `old` (its `name`, or its key when it has
// none) to `new` in config.ini's text. The section key follows when it was
// the old name (lowercased, spaces -> dashes, if it was lowercase). If a
// project called `new` (any case) exists, the old section is dropped instead:
// a merge, keeping the existing project's colour and client.
config_rename_project :: proc(text, old, new: string, allocator := context.temp_allocator) -> (out: string, info: Config_Rename) {
	m, _ := ini.load_map_from_string(text, context.temp_allocator)
	Sec :: struct {section, key, name: string}
	secs: [dynamic]Sec
	secs.allocator = context.temp_allocator
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		name, ok := ini_header(strings.trim_space(line))
		if !ok || !strings.has_prefix(name, "project.") {continue}
		pn := strings.trim_space(unquote(strings.trim_space(m[name]["name"])))
		key := name[len("project."):]
		append(&secs, Sec{name, key, pn != "" ? pn : key})
	}
	info.new_name = new
	src, dst := -1, -1
	for s, i in secs {
		if src < 0 && s.name == old {src = i}
	}
	for s, i in secs {
		if i != src && dst < 0 && strings.equal_fold(s.name, new) {dst = i}
	}
	if dst >= 0 {info.new_name = secs[dst].name}
	if src < 0 {return text, info}
	info.found = true
	info.section = secs[src].section
	if dst >= 0 {
		info.merged_into = secs[dst].section
		return ini_remove_section(text, info.section, allocator), info
	}
	out = ini_set_value(text, info.section, "name", new)
	key := secs[src].key
	if strings.equal_fold(key, old) {
		nk, _ := strings.replace_all(new, " ", "-", context.temp_allocator)
		if key == strings.to_lower(key, context.temp_allocator) {nk = strings.to_lower(nk, context.temp_allocator)}
		ns := strings.concatenate({"project.", nk}, context.temp_allocator)
		taken := false
		for s in secs {if s.section == ns {taken = true}}
		if nk != key && !taken {
			out = ini_rename_section(out, info.section, ns)
			info.new_section = ns
		}
	}
	return strings.clone(out, allocator), info
}

// ---- Time-tracking projects as config.ini text (setup's project editor) ---------

// A [project.KEY] section as written, for editing: unlike Project, it knows
// which keys are set (a colour or bridge_breaks left out uses the default).
Project_Conf :: struct {
	section:   string, // "project.acme"
	key:       string, // "acme"
	name:      string, // `name`, else the key
	client:    string,
	color:     u32,    // the colour in use: its own, else the palette's
	color_set: bool,
	bridge:    int,    // -1 = not set: the [timetracker] default
	paying:    bool,
	rate:      f64,    // 0 = none
	claude:    bool,
}

// The [project.*] sections of config.ini's text, in file order, read the way
// projects_load reads them (temp allocator).
config_projects :: proc(text: string) -> []Project_Conf {
	context.allocator = context.temp_allocator
	m, _ := ini.load_map_from_string(text, context.temp_allocator)
	out: [dynamic]Project_Conf
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		section, ok := ini_header(strings.trim_space(line))
		if !ok || !strings.has_prefix(section, "project.") {continue}
		dup := false
		for p in out {if p.section == section {dup = true}}
		if dup {continue}
		kv := m[section]
		val :: proc(kv: map[string]string, key: string) -> string {return strings.trim_space(unquote(strings.trim_space(kv[key])))}
		p := Project_Conf {
			section = section,
			key     = section[len("project."):],
			name    = val(kv, "name"),
			client  = val(kv, "client"),
			color   = PROJECT_COLORS[len(out) % len(PROJECT_COLORS)],
			bridge  = -1,
		}
		if p.name == "" {p.name = p.key}
		if c, cok := parse_hex_color(val(kv, "color")); cok {p.color, p.color_set = c, true}
		if v := val(kv, "bridge_breaks"); v != "" {p.bridge = parse_int_lim(v, LIM_BRIDGE_BREAKS)}
		p.paying, _ = parse_bool_value(val(kv, "paying"))
		p.claude, _ = parse_bool_value(val(kv, "claude_counts"))
		if r, rok := strconv.parse_f64(val(kv, "rate")); rok && r > 0 {p.rate = r}
		append(&out, p)
	}
	return out[:]
}

// A section key for a new project called `name`: lowercase, spaces as
// dashes, only letters, digits, '-' and '_'; "-2", "-3"… when it's taken.
config_project_key :: proc(name: string, projects: []Project_Conf) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in strings.to_lower(strings.trim_space(name), context.temp_allocator) {
		switch {
		case r == ' ' || r == '-':
			if s := strings.to_string(b); len(s) > 0 && s[len(s) - 1] != '-' {strings.write_byte(&b, '-')}
		case r == '_' || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r > 0x7f:
			strings.write_rune(&b, r)
		}
	}
	base := strings.trim(strings.to_string(b), "-")
	if base == "" {base = "project"}
	taken :: proc(key: string, projects: []Project_Conf) -> bool {
		for p in projects {if strings.equal_fold(p.key, key) {return true}}
		return false
	}
	key := base
	for i := 2; taken(key, projects); i += 1 {key = fmt.tprintf("%s-%d", base, i)}
	return key
}

// Why `name` can't be a new project ("" = it can): the rename rules, and no
// other project may answer to it (track <name> matches names and keys, any case).
config_project_add_problem :: proc(name: string, projects: []Project_Conf) -> string {
	if why := project_name_problem(name); why != "" {return why}
	for p in projects {
		if strings.equal_fold(p.name, name) || strings.equal_fold(p.key, name) {
			return fmt.tprintf("%q exists already", p.name)
		}
	}
	return ""
}

// A new [project.KEY] with its name (and client): after the last project
// section, else at the end of the file. section = "" with why when refused.
config_add_project :: proc(text, name, client: string, allocator := context.temp_allocator) -> (out, section, why: string) {
	name := strings.trim_space(name)
	client := strings.trim_space(client)
	projects := config_projects(text)
	if why = config_project_add_problem(name, projects); why != "" {return text, "", why}
	section = fmt.aprintf("project.%s", config_project_key(name, projects), allocator = allocator)

	block := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&block, "[%s]\nname = %s\n", section, ini_format_value(name))
	if client != "" {fmt.sbprintf(&block, "client = %s\n", ini_format_value(client))}

	lines := strings.split_after(text, "\n", context.temp_allocator)
	// The last key line of the last project section.
	after := -1
	cur := ""
	for line, i in lines {
		l := strings.trim_space(line)
		if h, ok := ini_header(l); ok {
			cur = h
			if strings.has_prefix(h, "project.") {after = i}
			continue
		}
		if strings.has_prefix(cur, "project.") && ini_key(l) != "" {after = i}
	}
	b := strings.builder_make(allocator)
	if after < 0 {
		strings.write_string(&b, text)
		if len(text) > 0 {
			if !strings.has_suffix(text, "\n") {strings.write_byte(&b, '\n')}
			if !strings.has_suffix(strings.to_string(b), "\n\n") {strings.write_byte(&b, '\n')}
		}
		strings.write_string(&b, strings.to_string(block))
		return strings.to_string(b), section, ""
	}
	for line, i in lines {
		strings.write_string(&b, line)
		if i == after {
			if !strings.has_suffix(line, "\n") {strings.write_byte(&b, '\n')}
			strings.write_byte(&b, '\n')
			strings.write_string(&b, strings.to_string(block))
		}
	}
	return strings.to_string(b), section, ""
}

// config_add_project on config.ini itself (created with the defaults first).
config_add_project_file :: proc(name, client: string) -> (section, why: string, ok: bool) {
	path := config_path()
	defer delete(path)
	text: string
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		text = string(data)
	} else {
		text = default_config_text()
	}
	out, sec, w := config_add_project(text, name, client)
	if w != "" {return "", w, false}
	os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	if !write_file_atomic(path, out) {return "", "couldn't write the config file", false}
	return sec, "", true
}

// Drop [project.KEY] from the file (its keys and the blank lines in it;
// comments stay). The time log keeps its entries.
config_remove_project :: proc(text, section: string, allocator := context.temp_allocator) -> string {
	return ini_remove_section(text, section, allocator)
}

// Read config.ini, `edit` its text, write it back atomically with a backup
// of the old text next to it ("<path>.before-<what>-<stamp>"). Returns the backup's path.
config_edit_with_backup :: proc(what: string, edit: proc(text: string, data: [3]string) -> string, data: [3]string) -> (backup: string, ok: bool) {
	path := config_path()
	defer delete(path)
	src, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return "", false}
	text := string(src)
	out := edit(text, data)
	if out == text {return "", true}
	stamp := backup_stamp()
	backup = fmt.tprintf("%s.before-%s-%s", path, what, stamp)
	for i := 2; os.exists(backup); i += 1 {backup = fmt.tprintf("%s.before-%s-%s-%d", path, what, stamp, i)}
	// The backup keeps the file's permissions (sensor keys).
	mode := os.Permissions_Default_File
	if fi, serr := os.stat(path, context.temp_allocator); serr == nil {mode = fi.mode & os.Permissions_All}
	if os.write_entire_file(backup, text, mode) != nil {return backup, false}
	return backup, write_file_atomic(path, out)
}

// Write `data` to `path` via a temporary file renamed over it (readers never
// see half a file), keeping the file's permissions.
write_file_atomic :: proc(path, data: string) -> bool {
	mode := os.Permissions_Default_File
	if fi, err := os.stat(path, context.temp_allocator); err == nil {mode = fi.mode & os.Permissions_All}
	tmp := strings.concatenate({path, ".wlperch-tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, data, mode) != nil {return false}
	if os.rename(tmp, path) != nil {
		os.remove(tmp)
		return false
	}
	return true
}

// ---- Settings offered in the setup window --------------------------------------

Setting_Kind :: enum {
	Bool,
	Int,    // stepper (wide ranges) or slider (`slider` set)
	Float,  // slider
	Choice, // segmented control or combo
	Text,
	Color,  // #rrggbb
	Path,   // a file; "~/" allowed
}

// What makes a change take effect (setup does it right after writing).
Setting_Apply :: enum {
	Daemon,     // the daemon restarts (re-executes, state kept)
	Bar,        // the bar re-reads config.ini by itself
	Daemon_Bar, // both
	Lock,       // read when the screen locks
	Theme,      // the daemon restarts; used at the next dark / light switch
	Setup,      // the setup window itself, right away
	Wallpaper,  // the wallpaper process re-reads config.ini by itself
}

Setting_Choice :: struct {value, label: string}

Setting :: struct {
	group:      string,
	section:    string,
	key:        string,
	label:      string,
	kind:       Setting_Kind,
	apply:      Setting_Apply,
	ilim:       Int_Limits,
	flim:       Float_Limits,
	step:       int,    // stepper increment
	slider:     bool,   // Int: a slider instead of a stepper
	unit:       string, // shown after numbers
	choices:    []Setting_Choice,
	help:       string, // "" = the comment above the key in DEFAULT_CONFIG
	hint:       string, // placeholder for an empty text field
	old_section, old_key: string, // a renamed key that still counts
	old_scale:  int,              // old value * old_scale = new value (0 = 1)
}

SETTINGS_GROUPS := [?]string{"Panel", "Clock and weather", "Bar", "Memory", "Notifications", "Lock screen", "Lock screen info", "Idle lock", "Time tracking", "SSH keys", "GitHub", "Launcher", "Setup window", "Updates", "Wallpapers", "Theme switcher", "Dark theme", "Light theme"}

@(private = "file") CH_UNITS :: []Setting_Choice{{"metric", "Metric"}, {"imperial", "Imperial"}}
@(private = "file") CH_BAR_POS :: []Setting_Choice{{"top", "Top"}, {"bottom", "Bottom"}}
@(private = "file") CH_ANCHOR :: []Setting_Choice{{"top right", "Top right"}, {"top left", "Top left"}, {"top", "Top centre"}, {"bottom right", "Bottom right"}, {"bottom left", "Bottom left"}, {"bottom", "Bottom centre"}}
@(private = "file") CH_SWAY_COLORS :: []Setting_Choice{{"auto", "wlperch palette"}, {"off", "Leave alone"}}
@(private = "file") CH_NOTIF_FS :: []Setting_Choice{{"games", "Hold over games"}, {"all", "Hold over any fullscreen app"}, {"off", "Show over everything"}}
@(private = "file") CH_LOCK_BG :: []Setting_Choice{{"", "Auto"}, {"color", "Colour"}, {"image", "Picture"}, {"blur", "Blurred screen"}}

THEME_HELP_SWAY :: `sway's titlebars and borders (client.* colours) in wlperch's palette for this mode, set over IPC and again after "swaymsg reload". One class can be changed with sway_client_<class> = border background text [indicator child_border] in config.ini.`
NVIM_HELP_SCHEME :: `nvim colorscheme for this mode, with 'background' set to match. Running nvims follow through Setup's "Neovim theme" plugin.`
THEME_HELP_GTK :: `GTK theme for this mode. "auto" switches Adwaita <-> Adwaita-dark while one of those is in use; empty = leave alone.`

@(rodata)
SETTINGS := [?]Setting {
	// Panel
	{group = "Panel", section = "popup", key = "close_on_click_outside", label = "Close on click outside", kind = .Bool, apply = .Daemon, help = "Clicking anywhere outside an open panel closes it."},
	{group = "Panel", section = "popup", key = "anchor", label = "Position", kind = .Choice, apply = .Daemon, choices = CH_ANCHOR, help = "Where panels open when they aren't opened from the bar (the bar opens them under the clicked module)."},
	{group = "Panel", section = "popup", key = "width", label = "Width", kind = .Int, apply = .Daemon, ilim = LIM_POPUP_WIDTH, step = 20, unit = "px", help = "Width of the main panel (logical pixels); other panels set their own."},
	{group = "Panel", section = "popup", key = "max_height", label = "Maximum height", kind = .Int, apply = .Daemon, ilim = LIM_POPUP_MAX_HEIGHT, step = 50, unit = "px"},
	{group = "Panel", section = "popup", key = "output", label = "Output", kind = .Text, apply = .Daemon, hint = "focused output", help = "Connector to show panels on (e.g. DP-1). Empty = the focused output."},
	{group = "Panel", section = "popup", key = "release_gpu_after", label = "Release GPU memory after", kind = .Int, apply = .Daemon, ilim = LIM_RELEASE_GPU, step = 10, unit = "s"},
	{group = "Panel", section = "system", key = "history_seconds", label = "Graph history", kind = .Int, apply = .Daemon, ilim = LIM_HISTORY, step = 30, unit = "s"},
	// Clock and weather
	{group = "Clock and weather", section = "clocks", key = "use_24h", label = "24-hour clock", kind = .Bool, apply = .Daemon, help = "13:00 instead of 1:00 PM in the panels (the bar has its own format below)."},
	{group = "Clock and weather", section = "clocks", key = "zones", label = "World clocks", kind = .Text, apply = .Daemon},
	{group = "Clock and weather", section = "weather", key = "location", label = "Weather location", kind = .Text, apply = .Daemon, hint = "auto"},
	{group = "Clock and weather", section = "weather", key = "units", label = "Units", kind = .Choice, apply = .Daemon, choices = CH_UNITS, help = "Temperatures, wind and rain in metric or imperial units."},
	{group = "Clock and weather", section = "nightlight", key = "command", label = "Night light command", kind = .Text, apply = .Daemon, help = "Run by the night light tile, e.g. wlsunset -l {lat} -L {lon} -t 4000 -T 6500 for its temperatures. {lat} and {lon} are the weather location's coordinates."},
	// Bar
	{group = "Bar", section = "bar", key = "position", label = "Position", kind = .Choice, apply = .Bar, choices = CH_BAR_POS, help = "Screen edge of wlperch's own bar."},
	{group = "Bar", section = "bar", key = "height", label = "Height", kind = .Int, apply = .Bar, ilim = LIM_BAR_HEIGHT, slider = true, unit = "px", help = "Bar height in logical pixels."},
	{group = "Bar", section = "bar", key = "clock_format", label = "Clock format", kind = .Text, apply = .Bar, help = "strftime-like: %a %A %b %B %d %e %m %Y %H %I %M %S %p; <b>…</b> is bold. %S shows seconds."},
	{group = "Bar", section = "bar", key = "tray_icon_size", label = "Tray icon size", kind = .Int, apply = .Bar, ilim = LIM_BAR_TRAY, slider = true, unit = "px"},
	{group = "Bar", section = "bar", key = "volume_step", label = "Volume scroll step", kind = .Int, apply = .Bar, ilim = LIM_BAR_VOLSTEP, slider = true, unit = "%", help = "Volume change per scroll step on the bar's audio module (it never goes above 100 %)."},
	{group = "Bar", section = "bar", key = "cpu_graph", label = "CPU graph", kind = .Bool, apply = .Bar, help = "A small graph of the last 2 minutes of CPU usage in the memory module."},
	{group = "Bar", section = "bar", key = "cpu_graph_interval", label = "CPU graph interval", kind = .Int, apply = .Bar, ilim = LIM_BAR_CPU_INTERVAL, slider = true, unit = "s", help = "Seconds between CPU graph samples; the bar redraws once per sample. A new interval starts the graph afresh."},
	{group = "Bar", section = "bar", key = "cpu_graph_width", label = "CPU graph width", kind = .Int, apply = .Bar, ilim = LIM_BAR_CPU_WIDTH, slider = true, unit = "px"},
	{group = "Bar", section = "bar", key = "timer_claude_all", label = "All of Claude's projects in the timer", kind = .Bool, apply = .Bar, help = "Next to the timer, a small pill in the project's colour for every other project Claude is working on right now: a sparkle, plus the paid mark for a paid job."},
	{group = "Bar", section = "bar", key = "outputs", label = "Outputs", kind = .Text, apply = .Bar, hint = "all outputs"},
	{group = "Bar", section = "sensors", key = "bar_room", label = "Sensor room", kind = .Text, apply = .Bar, hint = "first room", help = "Room whose temperature the bar's sensors module shows (empty = the first)."},
	// Memory
	{group = "Memory", section = "memory", key = "warn_free_percent", label = "Low-memory warning below", kind = .Int, apply = .Daemon, ilim = LIM_MEM_FREE_WARN, slider = true, unit = "% free", help = "A card with the biggest memory users (SIGTERM / SIGKILL buttons) once available memory drops below this share of RAM. Shows under do not disturb. 0 = off."},
	{group = "Memory", section = "memory", key = "bar_warn_percent", label = "Bar turns orange at", kind = .Int, apply = .Bar, ilim = LIM_MEM_BAR_WARN, slider = true, unit = "% used"},
	{group = "Memory", section = "memory", key = "critical_percent", label = "Critical at", kind = .Int, apply = .Daemon_Bar, ilim = LIM_MEM_CRITICAL, slider = true, unit = "% used", old_section = "system", old_key = "memory_warn_percent"},
	// Lock screen
	{group = "Lock screen", section = "lock", key = "background_mode", label = "Background", kind = .Choice, apply = .Lock, choices = CH_LOCK_BG, help = "What's behind the clock: the colour, the picture, or a frosted-glass copy of the screen (kept in memory only). Auto = the picture when one is set, else the colour."},
	{group = "Lock screen", section = "lock", key = "background", label = "Colour", kind = .Color, apply = .Lock, help = "Background colour (dark theme, or with a picture: behind it)."},
	{group = "Lock screen", section = "lock", key = "background_light", label = "Colour (light theme)", kind = .Color, apply = .Lock},
	{group = "Lock screen", section = "lock", key = "image", label = "Picture", kind = .Path, apply = .Lock, hint = "~/Pictures/lock.jpg", help = "A PNG or JPEG drawn over the colour, cover-fitted."},
	{group = "Lock screen", section = "lock", key = "blur", label = "Picture blur", kind = .Int, apply = .Lock, ilim = LIM_LOCK_BLUR, slider = true, help = "Blurs the picture this much; 0 = sharp."},
	{group = "Lock screen", section = "lock", key = "dim", label = "Picture dim", kind = .Float, apply = .Lock, flim = LIM_LOCK_DIM, help = "Darkens the picture (0 = not at all, 1 = black)."},
	{group = "Lock screen", section = "lock", key = "screenshot_blur", label = "Screen blur strength", kind = .Int, apply = .Lock, ilim = LIM_LOCK_SCREENSHOT_BLUR, slider = true},
	{group = "Lock screen", section = "lock", key = "blur_animate_ms", label = "Grow the screen blur over", kind = .Int, apply = .Lock, ilim = LIM_LOCK_BLUR_ANIMATE_MS, step = 100, unit = "ms", help = "Frosted-glass background only: the blur grows from the start strength below to the full strength in this time after locking; 0 = off. While it grows the screen stays partly readable, so it's off by default. Never animates when locked with -f (swayidle's timeout and before-sleep)."},
	{group = "Lock screen", section = "lock", key = "blur_animate_from", label = "Start the blur at", kind = .Int, apply = .Lock, ilim = LIM_LOCK_BLUR_ANIMATE_FROM, slider = true, unit = "%", help = "Share of the full blur the animation starts at; 0 = sharp."},
	{group = "Lock screen info", section = "lock", key = "show_notifications", label = "Notification count", kind = .Bool, apply = .Lock},
	{group = "Lock screen info", section = "lock", key = "show_media", label = "Playing track", kind = .Bool, apply = .Lock, help = "Show what's playing, with play / pause."},
	{group = "Lock screen info", section = "lock", key = "show_bluetooth", label = "Bluetooth devices", kind = .Bool, apply = .Lock, help = "Connected devices with their battery, when the daemon runs."},
	{group = "Lock screen info", section = "lock", key = "all_monitors", label = "Password on every monitor", kind = .Bool, apply = .Lock, help = "Password field and status rows on every monitor; off: only the focused one, the others show the clock."},
	{group = "Idle lock", section = "lock", key = "countdown_seconds", label = "Countdown before the idle lock", kind = .Int, apply = .Daemon, ilim = LIM_LOCK_COUNTDOWN, step = 5, unit = "s", help = "The screen dims and a ring counts down before it locks for inactivity; any key or mouse move cancels it. Follows swayidle's lock timeout and its idle inhibitors. 0 = off."},
	{group = "Idle lock", section = "lock", key = "idle_lock_seconds", label = "wlperch locks after", kind = .Int, apply = .Daemon, ilim = LIM_LOCK_IDLE, step = 30, unit = "s", help = "0 = swayidle locks on idle. A number: wlperch is the idle manager: it locks after this much idle time, before sleep and on loginctl lock-session (setup's Idle card switches swayidle off). While a swayidle still runs, its earlier lock wins."},
	{group = "Idle lock", section = "lock", key = "screen_off_seconds", label = "Monitors off after", kind = .Int, apply = .Daemon, ilim = LIM_LOCK_SCREEN_OFF, step = 60, unit = "s", help = "Without input for this long, wlperch powers the monitors off, locked or not; the next key or mouse move turns them back on. Only while an idle lock is in effect (swayidle's, or Lock after): whatever keeps the screen from locking (swayidle stopped for a game stream, a fullscreen game, a playing video or another idle inhibitor) keeps them on too. 0 = off."},
	{group = "Idle lock", section = "lock", key = "locked_screen_off_seconds", label = "Monitors off after locking", kind = .Int, apply = .Daemon, ilim = LIM_LOCK_LOCKED_OFF, step = 15, unit = "s", help = "While the screen is locked, the monitors go off this long after the lock came up or after the last key on the lock screen, whichever is later. Idle inhibitors and fullscreen games hold it too. 0 = off."},
	{group = "Idle lock", section = "lock", key = "lock_before_sleep", label = "Lock before sleep", kind = .Bool, apply = .Daemon, help = "When wlperch locks on idle (Lock after > 0, no swayidle running): lock the screen before the machine suspends, through logind (or elogind). Without logind this isn't available."},
	{group = "Idle lock", section = "lock", key = "games_keep_awake", label = "Fullscreen games keep the screen awake", kind = .Bool, apply = .Daemon, help = "While a game runs fullscreen (wine / Proton or another .exe, Steam, gamescope, Lutris), nothing locks or turns the monitors off for inactivity: not swayidle, not wlperch. Playing with a controller only is fine. Going to sleep still locks."},
	// Notifications
	{group = "Notifications", section = "notifications", key = "hold_when_idle", label = "Hold popups when away after", kind = .Int, apply = .Daemon, ilim = LIM_NOTIF_HOLD_IDLE, step = 5, unit = "s", help = "After this long without input, popups stop timing out and wait for you; once you're back each gets its full time again. A playing video counts as activity. 0 = off."},
	{group = "Notifications", section = "notifications", key = "fullscreen", label = "Fullscreen", kind = .Choice, apply = .Daemon, choices = CH_NOTIF_FS, help = "Popups keep off a monitor covered by a fullscreen game (wine/Proton, Steam, gamescope, Lutris) or any fullscreen app: they show on another monitor, or wait with their timers paused until it leaves fullscreen. Critical ones still get a short glimpse when there's no other monitor. The low-memory card and the idle-lock countdown follow this too."},
	// Time tracking
	{group = "Time tracking", section = "timetracker", key = "idle_seconds", label = "Break after", kind = .Int, apply = .Daemon, ilim = LIM_IDLE_SECONDS, step = 30, unit = "s", old_section = "timetracker", old_key = "idle_minutes", old_scale = 60},
	{group = "Time tracking", section = "timetracker", key = "bridge_breaks", label = "Count breaks shorter than this as work", kind = .Int, apply = .Daemon_Bar, ilim = LIM_BRIDGE_BREAKS, step = 1, unit = "min", help = "A break between two stretches of work on the same project, shorter than this, counts as work for it (e.g. waiting for a build). 0 = off. Projects can set their own (Projects, below). The log keeps every break, so this applies to past days too."},
	{group = "Time tracking", section = "timetracker", key = "currency", label = "Currency", kind = .Text, apply = .Daemon, hint = "€", help = "For the hourly rates of paying projects: a symbol (€, $) or a code (EUR). Set a project's rate under Projects, below."},
	{group = "Time tracking", section = "bar", key = "timer_claude_all", label = "Bar: all of Claude's projects in the timer", kind = .Bool, apply = .Bar, help = "wlperch's bar: next to the timer, a small pill in the project's colour for every other project Claude is working on right now: a sparkle, plus the paid mark for a paid job. The same setting as under Bar & panels."},
	// SSH keys
	{group = "SSH keys", section = "ssh", key = "lifetime", label = "Keep keys unlocked for", kind = .Int, apply = .Daemon, ilim = LIM_SSH_LIFETIME, step = 15, unit = "min", help = "Unlocking a key (SSH keys panel) adds it to the agent for this long (ssh-add -t); then the agent forgets it. 0 = until forgotten, not recommended."},
	{group = "SSH keys", section = "ssh", key = "forget_on_lock", label = "Forget keys when the screen locks", kind = .Bool, apply = .Lock, help = "wlperch lock empties the agent (ssh-add -D) as soon as the screen is locked."},
	{group = "SSH keys", section = "ssh", key = "forget_on_idle", label = "Forget keys after idle", kind = .Int, apply = .Daemon, ilim = LIM_SSH_IDLE, step = 5, unit = "min", help = "Empties the agent after this long without input (a playing video counts as activity). 0 = off."},
	{group = "SSH keys", section = "ssh", key = "keys", label = "Keys", kind = .Text, apply = .Daemon, hint = "every key in ~/.ssh", help = "The keys the panel lists, by file name or path, comma separated (e.g. id_ed25519, ~/.ssh/work). Empty = every private key in ~/.ssh."},
	// GitHub
	{group = "GitHub", section = "github", key = "enabled", label = "GitHub panel", kind = .Bool, apply = .Daemon, help = "Review requests, your pull requests with their checks, assigned issues and notifications, through the gh tool (log in once with \"gh auth login\"). Read-only."},
	{group = "GitHub", section = "github", key = "repo", label = "Repository", kind = .Text, apply = .Daemon, hint = "owner/name"},
	{group = "GitHub", section = "github", key = "refresh_minutes", label = "Refresh every", kind = .Int, apply = .Daemon, ilim = LIM_GITHUB_REFRESH, step = 1, unit = "min"},
	// Launcher
	{group = "Launcher", section = "launcher", key = "terminal", label = "Terminal", kind = .Text, apply = .Daemon, hint = "detect", help = "For apps that need a terminal, with the option that runs a command (e.g. \"alacritty -e\"). Empty = $TERMINAL, sway's $term or the first one installed."},
	// Setup window
	{group = "Updates", section = "update", key = "check_daily", label = "Check for updates daily", kind = .Bool, apply = .Daemon, help = "Once a day, ask GitHub whether a newer wlperch release exists. The update button in the main panel's header shows it and installs it on a click."},
	{group = "Setup window", section = "setup", key = "dim_background", label = "Dim the rest of the screen", kind = .Bool, apply = .Setup, help = "While this window is open and focused, everything around it is dimmed (not while it is tiled). A click on the dim closes the window, like Escape."},
	{group = "Setup window", section = "setup", key = "dim_strength", label = "Dim strength", kind = .Int, apply = .Setup, ilim = LIM_SETUP_DIM, slider = true, unit = "%", help = "How dark the dim is; the light theme uses a bit less."},
	// Dark / light
	{group = "Wallpapers", section = "wallpapers", key = "rotate_minutes", label = "Next wallpaper every", kind = .Int, apply = .Wallpaper, ilim = LIM_WALLPAPER_ROTATE, step = 5, unit = "min", help = "wlperch's wallpaper (setup's Wallpaper card) crossfades to another picture of the current mode's set (the wallpapers below) this often. 0 = only when the theme switches or you pick one."},
	{group = "Theme switcher", section = "theme", key = "links", label = "Dark / light file twins", kind = .Text, apply = .Theme, hint = "none", help = "Comma-separated symlinks to point at a -dark or -light twin on each switch: colors.css -> waybar-dark.css becomes waybar-light.css when that file exists. Waybar reloads when one of its files changed."},
	{group = "Theme switcher", section = "theme", key = "nvim_background", label = "nvim: flip background", kind = .Bool, apply = .Theme, help = "With no nvim colorscheme for a mode, still switch nvim's 'background', for colorschemes with a dark and a light variant."},
	{group = "Dark theme", section = "theme.dark", key = "gtk_theme", label = "GTK theme", kind = .Text, apply = .Theme, hint = "leave alone", help = THEME_HELP_GTK},
	{group = "Dark theme", section = "theme.dark", key = "icon_theme", label = "Icon theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "Icon theme name (gsettings icon-theme)."},
	{group = "Dark theme", section = "theme.dark", key = "kitty_theme", label = "kitty theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "A theme name from \"kitty +kitten themes\" (all kitty windows)."},
	{group = "Dark theme", section = "theme.dark", key = "nvim_colorscheme", label = "nvim colorscheme", kind = .Text, apply = .Theme, hint = "leave alone", help = NVIM_HELP_SCHEME},
	{group = "Dark theme", section = "theme.dark", key = "vscode_theme", label = "VS Code theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "VS Code's workbench.colorTheme, e.g. \"Default Dark Modern\"."},
	{group = "Dark theme", section = "theme.dark", key = "kvantum_theme", label = "Kvantum theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "Kvantum theme for Qt apps."},
	{group = "Dark theme", section = "theme.dark", key = "sway_colors", label = "sway window colours", kind = .Choice, apply = .Theme, choices = CH_SWAY_COLORS, help = THEME_HELP_SWAY},
	{group = "Light theme", section = "theme.light", key = "gtk_theme", label = "GTK theme", kind = .Text, apply = .Theme, hint = "leave alone", help = THEME_HELP_GTK},
	{group = "Light theme", section = "theme.light", key = "icon_theme", label = "Icon theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "Icon theme name (gsettings icon-theme)."},
	{group = "Light theme", section = "theme.light", key = "kitty_theme", label = "kitty theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "A theme name from \"kitty +kitten themes\" (all kitty windows)."},
	{group = "Light theme", section = "theme.light", key = "nvim_colorscheme", label = "nvim colorscheme", kind = .Text, apply = .Theme, hint = "leave alone", help = NVIM_HELP_SCHEME},
	{group = "Light theme", section = "theme.light", key = "vscode_theme", label = "VS Code theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "VS Code's workbench.colorTheme, e.g. \"Default Dark Modern\"."},
	{group = "Light theme", section = "theme.light", key = "kvantum_theme", label = "Kvantum theme", kind = .Text, apply = .Theme, hint = "leave alone", help = "Kvantum theme for Qt apps."},
	{group = "Light theme", section = "theme.light", key = "sway_colors", label = "sway window colours", kind = .Choice, apply = .Theme, choices = CH_SWAY_COLORS, help = THEME_HELP_SWAY},
}

// The comment block right above `key` in [section] of DEFAULT_CONFIG, as one line.
setting_template_help :: proc(section, key: string, allocator := context.temp_allocator) -> string {
	text := DEFAULT_CONFIG
	cur := ""
	comment := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if name, ok := ini_header(l); ok {
			cur = name
			clear(&comment)
			continue
		}
		if strings.has_prefix(l, "#") {
			append(&comment, strings.trim_space(l[1:]))
			continue
		}
		if cur == section && ini_key(l) == key {
			return strings.join(comment[:], " ", allocator)
		}
		clear(&comment)
	}
	return ""
}

setting_help :: proc(s: Setting) -> string {
	return s.help != "" ? s.help : setting_template_help(s.section, s.key)
}

// The value config_load would use, as text: the user's (`set`), a renamed
// old key's (`legacy`), else the template's default.
setting_raw :: proc(s: Setting, m, defaults: ini.Map) -> (raw: string, set, legacy: bool) {
	if sec, ok := m[s.section]; ok {
		if _, has := sec[s.key]; has {return config_value(m, defaults, s.section, s.key), true, false}
	}
	if s.old_key != "" {
		v, old := config_value_legacy(m, defaults, s.section, s.key, s.old_section, s.old_key)
		if old {
			if s.old_scale > 1 {
				if n, nok := strconv.parse_int(strings.trim_space(v)); nok {v = fmt.tprintf("%d", n * s.old_scale)}
			}
			return v, true, true
		}
	}
	return config_value(m, defaults, s.section, s.key), false, false
}

setting_default :: proc(s: Setting, defaults: ini.Map) -> string {
	return config_value(defaults, defaults, s.section, s.key)
}

// Normalises user input the way config_load reads it, ready to write.
// ok = false (with why) for input config_load would ignore.
setting_normalize :: proc(s: Setting, input: string) -> (value: string, ok: bool, why: string) {
	in_ := strings.trim_space(input)
	switch s.kind {
	case .Bool:
		v, bok := parse_bool_value(in_)
		if !bok {return "", false, "true or false"}
		return v ? "true" : "false", true, ""
	case .Int:
		n, nok := strconv.parse_int(in_)
		if !nok {return "", false, "a whole number"}
		return fmt.tprintf("%d", clamp(n, s.ilim.lo, s.ilim.hi)), true, ""
	case .Float:
		f, fok := strconv.parse_f64(in_)
		if !fok {return "", false, "a number"}
		return format_float(clamp(f, s.flim.lo, s.flim.hi)), true, ""
	case .Choice:
		for c in s.choices {
			if strings.equal_fold(c.value, in_) {return c.value, true, ""}
		}
		return "", false, "not one of the choices"
	case .Color:
		c, cok := parse_hex_color(in_)
		if !cok {return "", false, "a colour like #14161b"}
		return fmt.tprintf("#%06x", c), true, ""
	case .Text, .Path:
		v, _ := strings.replace_all(input, "\n", " ", context.temp_allocator)
		return strings.trim_space(v), true, ""
	}
	return "", false, ""
}

// 0.35 -> "0.35", 1 -> "1".
format_float :: proc(f: f64) -> string {
	s := fmt.tprintf("%.2f", f)
	s = strings.trim_right(s, "0")
	return strings.trim_suffix(s, ".")
}

// ---- Watching config.ini ---------------------------------------------------------
// For the bar: an inotify fd on config.ini's directory (the file is replaced
// by rename, so the file itself can't be watched). -1 on failure.

config_watch_open :: proc() -> linux.Fd {
	path := config_path()
	defer delete(path)
	dir := path[:strings.last_index_byte(path, '/')]
	fd, err := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if err != .NONE {return -1}
	if _, werr := linux.inotify_add_watch(fd, strings.clone_to_cstring(dir, context.temp_allocator), {.CLOSE_WRITE, .MOVED_TO}); werr != .NONE {
		linux.close(fd)
		return -1
	}
	return fd
}

// Drains the watch: true when config.ini was written or replaced.
config_watch_changed :: proc(fd: linux.Fd) -> bool {
	buf: [4096]u8
	hit := false
	for {
		n, err := linux.read(fd, buf[:])
		if err != .NONE || n <= 0 {break}
		for off := 0; off + size_of(linux.Inotify_Event) <= n; {
			ev := (^linux.Inotify_Event)(&buf[off])
			name := string(cstring(&buf[off + size_of(linux.Inotify_Event)])) if ev.len > 0 else ""
			if name == "config.ini" {hit = true}
			off += size_of(linux.Inotify_Event) + int(ev.len)
		}
	}
	return hit
}
