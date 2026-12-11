// `track move` without a name: from a project, the previously focused one.
package main

import "core:testing"

@(test)
test_move_target_previous_project :: proc(t: ^testing.T) {
	saved_tr := tracker
	saved_ws := sway.focused_ws
	tracker = Tracker{running = -1, last = -1, pinned = -1, focus_cur = -1, focus_prev = -1}
	defer {
		delete(tracker.projects)
		delete(tracker.entries)
		tracker = saved_tr
		sway.focused_ws = saved_ws
	}
	append(&tracker.projects, Project{key = "a", name = "Alpha"}, Project{key = "b", name = "Beta"}, Project{key = "c", name = "Gamma"})

	// A non-project workspace: the last used project, as before.
	tracker.last = 2
	sway.focused_ws = "3"
	focus_note(-1)
	testing.expect_value(t, tracker_move_target(), 2)

	// First project, nothing before it: its own project.
	sway.focused_ws = "Alpha 1"
	focus_note(0)
	testing.expect_value(t, tracker_move_target(), 0)

	// Alpha -> (a numbered workspace) -> Beta: from Beta, Alpha.
	sway.focused_ws = "4"
	focus_note(-1)
	sway.focused_ws = "Beta 1b"
	focus_note(1)
	testing.expect_value(t, tracker_move_target(), 0)
	// Again (the window went, focus stayed): still Alpha.
	focus_note(1)
	testing.expect_value(t, tracker_move_target(), 0)
	// Back on Alpha: Beta.
	sway.focused_ws = "Alpha 2"
	focus_note(0)
	testing.expect_value(t, tracker_move_target(), 1)
	// Off to a numbered workspace: the last used one, not the previous.
	tracker.last = 0
	sway.focused_ws = "7"
	focus_note(-1)
	testing.expect_value(t, tracker_move_target(), 0)
}

@(test)
test_move_target_previous_from_log :: proc(t: ^testing.T) {
	saved_tr := tracker
	saved_ws := sway.focused_ws
	tracker = Tracker{running = -1, last = -1, pinned = -1, focus_cur = -1, focus_prev = -1}
	defer {
		delete(tracker.projects)
		delete(tracker.entries)
		tracker = saved_tr
		sway.focused_ws = saved_ws
	}
	append(&tracker.projects, Project{key = "a", name = "Alpha"}, Project{key = "b", name = "Beta"})
	// After a restart: the log says Alpha, then Beta; breaks and Claude's work don't count.
	append(&tracker.entries,
		Time_Entry{start = 0, end = 10, project = "Alpha"},
		Time_Entry{start = 10, end = 20, project = "Beta"},
		Time_Entry{start = 20, end = 30, project = "Alpha", idle = true},
		Time_Entry{start = 20, end = 30, project = "Alpha", claude = true},
	)
	sway.focused_ws = "Beta 1"
	focus_note(1)
	testing.expect_value(t, tracker_move_target(), 0)
}
