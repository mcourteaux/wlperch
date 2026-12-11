// When the panel can't open because EGL fails: say so in the notification
// center (its popups are drawn in software, so they still work), naming the
// usual cause where we can see it: the NVIDIA driver updated without a
// reboot, so the libraries we loaded don't match the kernel module.
package main

import "core:fmt"
import "core:os"
import "core:strings"

// The user-space NVIDIA version loaded in this process (from /proc/self/maps:
// libEGL_nvidia.so.<version>) and the kernel module's (from
// /proc/driver/nvidia/version: "NVRM version: NVIDIA UNIX ... Kernel Module
// for x86_64  610.57.04  Release Build ..."). "" where not found.
nvidia_versions :: proc(maps, nvrm: string) -> (user, kernel: string) {
	LIB :: "libEGL_nvidia.so."
	rest_maps := maps
	for line in strings.split_lines_iterator(&rest_maps) {
		if i := strings.index(line, LIB); i >= 0 {
			v := strings.trim_space(line[i + len(LIB):])
			if is_version(v) {user = v; break}
		}
	}
	first := nvrm
	if i := strings.index_byte(first, '\n'); i >= 0 {first = first[:i]}
	if strings.has_prefix(first, "NVRM version:") {
		rest := first
		for f in strings.fields_iterator(&rest) {
			if is_version(f) {kernel = f; break}
		}
	}
	return

	is_version :: proc(s: string) -> bool {
		dots := 0
		if s == "" || s[0] == '.' || s[len(s) - 1] == '.' {return false}
		for c in s {
			switch c {
			case '0' ..= '9':
			case '.': dots += 1
			case: return false
			}
		}
		return dots > 0
	}
}

// The notification's body for a failed EGL call (`what`, e.g.
// "eglGetPlatformDisplay"), given the NVIDIA versions ("" = unknown).
gl_failure_body :: proc(what, user, kernel: string, allocator := context.temp_allocator) -> string {
	if user != "" && kernel != "" && user != kernel {
		return fmt.aprintf("%s failed: the NVIDIA driver %s is installed, but the kernel still runs %s (updated without a reboot). Reboot to load the new driver.", what, user, kernel, allocator = allocator)
	}
	return fmt.aprintf("%s failed: OpenGL is not available. A graphics driver update without a reboot is the usual cause.", what, allocator = allocator)
}

// show_popup couldn't put the panel on screen.
popup_show_failed :: proc() {
	what := plat.gl_error
	if what == "" {return} // the compositor closed it, or another non-GL reason: nothing to report
	maps, _ := os.read_entire_file("/proc/self/maps", context.temp_allocator)
	nvrm, _ := os.read_entire_file("/proc/driver/nvidia/version", context.temp_allocator)
	user, kernel := nvidia_versions(string(maps), string(nvrm))
	notif_alert_local("wlperch", "Can't open the panel", gl_failure_body(what, user, kernel))
}
