package curve_editor

import "base:runtime"
import engine "haati:engine"

CURVE_KEY_FLAG_SELECTED :: u8(1 << 0)

Curve_Track_View :: struct {
	curve:    ^engine.F_Curve,
	label:    string,
	color:    [4]f32,
	visible:  bool,
	locked:   bool,
	muted:    bool,
	track_id: u32,
}

Curve_Event_Marker :: struct {
	time:  f32,
	label: string,
	color: [4]f32,
}

Curve_Handle_Side :: enum u8 {
	None = 0,
	In   = 1,
	Out  = 2,
}

Curve_Drag_Mode :: enum u8 {
	None           = 0,
	Pan            = 1,
	Scrub_Playhead = 2,
	Move_Keys      = 3,
	Drag_Handle    = 4,
	Box_Select     = 5,
}

Curve_Track_Drag_Base :: struct {
	track_idx: int,
	keys:      []engine.F_Curve_Key,
}

Curve_Clipboard_Key :: struct {
	track_idx: int,
	dt_offset: f32,
	key:       engine.F_Curve_Key,
}

Curve_Editor_Config :: struct {
	height:              f32,
	show_toolbar:        bool,
	show_ruler:          bool,
	show_playhead:       bool,
	snap_to_frames:      bool,
	sample_rate:         f32,
	clamp_min_t:         bool,
	min_t:               f32,
	show_time_as_frames: bool,
	allow_add_delete:    bool,
	read_only:           bool,
	// Invoked strictly BEFORE any key/handle/interpolation mutation so undo snapshots pre-edit state.
	on_before_edit:      proc(user_data: rawptr),
	on_before_edit_ud:   rawptr,
}

DEFAULT_CURVE_EDITOR_CONFIG :: Curve_Editor_Config{
	show_toolbar     = true,
	show_ruler       = true,
	show_playhead    = true,
	sample_rate      = 30.0,
	allow_add_delete = true,
}

Curve_Editor_Result :: struct {
	changed:           bool,
	edit_started:      bool,
	edit_finished:     bool,
	playhead_scrubbed: bool,
	playhead_time:     f32,
}

Curve_Editor_State :: struct {
	view_t_min:       f32,
	view_t_max:       f32,
	view_v_min:       f32,
	view_v_max:       f32,
	initialized:      bool,
	drag_mode:        Curve_Drag_Mode,
	drag_moved:       bool,
	active_track:     int,
	active_key:       int,
	active_handle:    Curve_Handle_Side,
	drag_start_mouse: [2]f32,
	drag_start_t:     f32,
	drag_start_v:     f32,
	drag_start_view:  [4]f32,
	box_min_px:       [2]f32,
	box_max_px:       [2]f32,
	drag_track_bases: [dynamic]Curve_Track_Drag_Base,
	clipboard:        [dynamic]Curve_Clipboard_Key,
	playhead_time:    f32,
	snap_to_frames:   bool,
	show_handles:     bool,
	show_frames:      bool,
	hovered_track:    int,
	hovered_key:      int,
	allocator:        runtime.Allocator,
}

curve_editor_state_init :: proc(s: ^Curve_Editor_State, alloc: runtime.Allocator = {}) {
	if s == nil do return
	eff_alloc := alloc if alloc.procedure != nil else runtime.default_allocator()
	curve_editor_clear_drag_snapshots(s)
	delete(s.drag_track_bases)
	delete(s.clipboard)
	s^ = Curve_Editor_State{
		view_t_min    = -0.1,
		view_t_max    = 1.2,
		view_v_min    = -1.2,
		view_v_max    = 1.2,
		active_track  = -1,
		active_key    = -1,
		hovered_track = -1,
		hovered_key   = -1,
		show_handles  = true,
		allocator     = eff_alloc,
	}
	s.drag_track_bases = make([dynamic]Curve_Track_Drag_Base, 0, 8, eff_alloc)
	s.clipboard = make([dynamic]Curve_Clipboard_Key, 0, 16, eff_alloc)
}

curve_editor_clear_drag_snapshots :: proc(s: ^Curve_Editor_State) {
	if s == nil do return
	alloc := s.allocator if s.allocator.procedure != nil else runtime.default_allocator()
	for base in s.drag_track_bases {
		if len(base.keys) > 0 {
			delete(base.keys, alloc)
		}
	}
	clear(&s.drag_track_bases)
}

curve_editor_state_destroy :: proc(s: ^Curve_Editor_State) {
	if s == nil do return
	curve_editor_clear_drag_snapshots(s)
	delete(s.drag_track_bases)
	delete(s.clipboard)
	s^ = {}
}
