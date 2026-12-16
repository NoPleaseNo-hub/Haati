package code_studio

// Core Code Studio state, document/outline caches, piece-table undo dispatch, buffer/tab utilities, file open/reload & dirty-tab vault.

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cc "haati:editor/code_canvas"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import core "haati:engine/core"
import gfx "haati:engine/gfx"
import hot "haati:engine/hot_api"
import intel "haati:editor/odin_intel"
import im "haati:external/odin-imgui"

STUDIO_MIN_BUF_CAP :: 128 * 1024 // Initial backing buffer for full files; grows dynamically via `.CallbackResize`
SCOPED_MIN_BUF_CAP :: 64 * 1024  // Initial backing buffer for scoped procedure/node bodies; grows dynamically

CODE_ZOOM_MIN  :: f32(0.65)
CODE_ZOOM_MAX  :: f32(2.40)
CODE_ZOOM_STEP :: f32(0.10)

Scoped_Pin_Badge :: struct {
	name:      string,
	odin_type: string,
	pass_mode: hot.Hot_Pass_Mode,
	is_output: bool,
}

// Callback invoked when the user clicks `[Apply & Hot-Swap (F7)]` or `Ctrl+S` inside a scoped node popup.
Scoped_Node_Commit_Fn :: #type proc(node_uid: int, updated_body: string, trigger_hot_swap: bool, user_ptr: rawptr)

// Full-declaration commit hook (used when editing complete `fn :: proc(...) -> (...) { ... }` declarations in RAM).
Scoped_Full_Node_Commit_Fn :: #type proc(node_uid: int, full_decl: string, trigger_hot_swap: bool, user_ptr: rawptr) -> (ok: bool, err_msg: string)
Scoped_Clone_To_Bodin_Fn   :: #type proc(full_decl: string, user_ptr: rawptr)
Scoped_Dock_Split_Fn       :: #type proc(user_ptr: rawptr)

// Optional hooks allowing the Scoped Popup IDE to toggle Blueprint `Using` namespaces (`using self`, `using math`, etc.)
Scoped_Using_Toggle_Fn :: #type proc(space_id: string, user_ptr: rawptr) -> string
Scoped_Using_Query_Fn  :: #type proc(space_id: string, user_ptr: rawptr) -> bool

// Per-editor interactive IDE state (shared cleanly by Scoped Popup and Docked Studio)
@(private)
_Surface_IDE_State :: struct {
	cursor_pos:         int,
	sel_start:          int,
	sel_end:            int,
	caret_line:         int,
	caret_col:          int,

	// Autocomplete state
	ac_open:              bool,
	ac_dismissed_pos:     int, // Suppresses re-opening at exact same cursor offset after `Esc`
	ac_selected_idx:      int,
	ac_replace_start:     int,
	ac_replace_end:       int,
	ac_just_accepted:     bool,
	ac_force_open:        bool,
	ac_pending_accept:    bool,
	ac_refocus_input:     bool,
	ac_popup_interacting: bool,
	ac_popup_dragging:    bool,
	ac_popup_min:         [2]f32, // Screen-space popup rect for zero-lag click guard
	ac_popup_max:         [2]f32,
	ac_accept_text:       [2048]byte,
	ac_accept_len:        int,
	ac_accept_auto_import:[128]byte,
	ac_accept_append_decl:[512]byte,
	ac_cache_valid:       bool,
	ac_cache_hash:        u64,
	ac_cache_cpos:        int,
	ac_cache_force:       bool,
	ac_cache_scoped:      bool,
	ac_cache_pins_len:    int,
	ac_cache_pub_rev:     u64,
	ac_cache_cat_gen:     u64,
	ac_cache_rep_start:   int,
	ac_cache_items:       [dynamic]Autocomplete_Item,

	// Ctrl+Click / Ctrl+B / Context Menu navigation outputs (set for 1 frame)
	req_jump_ident:     string,
	req_jump_rec:       string,
	req_jump_offset:    int,
	req_refs_ident:     string,
	req_refs_rec:       string,
	ctx_ident:          string,
	ctx_rec:            string,

	// Pending IDE commands executed cleanly by `studio_canvas_bridge`
	cmd_toggle_comment: bool,
	cmd_dup_line:       bool,
	cmd_jump_offset:    int, // >= 0 jumps caret to byte offset (e.g. Find Next)
	cmd_jump_line:      int, // > 0 scrolls & moves caret to 1-based line on next draw
	cmd_paste_pending:  bool,
	cmd_paste_text:     string,
	input_active_frame: u64, // frame_index + 1 when code surface was actively focused/editing

	ac_nav_moved:       bool,
	ac_user_selected:   bool, // JetBrains soft-preselect: Enter only accepts after Up/Down or Ctrl+Space; Tab always accepts
	ac_hovered_idx:     int,

	// Restore sync into active canvas
	cmd_restore_active:  bool,
	cmd_restore_applied: bool,
	cmd_restore_text:    string,
	cmd_restore_cursor:  int,

	// Inline Find & Replace bar (`Ctrl+F`) + Go-to-Line (`Ctrl+G`)
	find_open:           bool,
	find_focus_next:     bool,
	find_case_sensitive: bool,
	find_current_offset: int,
	find_match_len:      int,
	find_buf:            [128]byte,
	replace_buf:         [128]byte,
	find_count_valid:    bool,
	find_count_hash:     u64,
	find_count_q_hash:   u64,
	find_count_q_len:    int,
	find_count_case:     bool,
	find_count_val:      int,
	goto_open:           bool,
	goto_focus_next:     bool,
	goto_buf:            [32]byte,
	cmd_jump_col:        int,
	flash_line:          int,
	flash_until_sec:     f64,
	qf_line:             int,
	qf_anchor:           im.Vec2,
	qf_just_opened:      bool,
	struct_popup_line:   int,
	struct_popup_anchor: im.Vec2,
	qf_cache_valid:      bool,
	qf_cache_hash:       u64,
	qf_cache_line:       int,
	qf_cache_scoped:     bool,
	qf_cache_items:      [dynamic]Quick_Fix_Action,
	req_open_imports_popup: bool,
	conflict_line:          int,
	conflict_col_start:     int,
	conflict_col_end:       int,

	// Document-revision syntax, line & unused-import cache (`0` tokenizer/layout/hash work on idle frames)
	cache_valid:                bool,
	cache_hash:                 u64,
	cache_len:                  int,
	cache_max_cols:             int,
	cache_pt_rev:               u64,
	canvas:                     cc.Canvas,
	canvas_init:                bool,
	canvas_sync_tab_id:         u64,
	canvas_sync_buf_ptr:        rawptr,
	canvas_sync_buf_cap:        int,
	canvas_sync_write_gen:      u64,
	active_buf:                 ^[]byte,
	cached_line_starts:         [dynamic]int,
	cached_spans:               [dynamic]Syntax_Span,
	cached_line_span_head:      [dynamic]int,
	cached_unused_import_lines: [dynamic]int,
	has_pending_scroll_y:       bool,
	pending_scroll_y:           f32,
	has_pending_scroll_x:       bool,
	pending_scroll_x:           f32,
	force_scroll_frames:        int,
	forced_scroll_y:            f32,
	last_scroll_y:              f32,
	last_scroll_x:              f32,

	// O(1) caret-bracket match cache (avoids full-buffer re-lexing every focused frame)
	bracket_cache_valid:        bool,
	bracket_cache_hash:         u64,
	bracket_cache_len:          int,
	bracket_cache_cpos:         int,
	bracket_cache_ok:           bool,
	bracket_cache_b1:           int,
	bracket_cache_b2:           int,

	// Call-tip overload switcher & cached call-tip / hover (zero per-frame symbol cloning!)
	is_full_decl_slice:         bool,
	call_tip_overload_idx:      int,
	call_tip_cache_valid:       bool,
	call_tip_cache_hash:        u64,
	call_tip_cache_cpos:        int,
	call_tip_cache_ov:          int,
	call_tip_cache_pub_rev:     u64,
	call_tip_cache_cat_gen:     u64,
	call_tip_cache_has:         bool,
	call_tip_cache_tip:         Call_Tip_Info,
	hover_cache_valid:          bool,
	hover_cache_hash:           u64,
	hover_cache_off:            int,
	hover_cache_pub_rev:        u64,
	hover_cache_cat_gen:        u64,
	hover_cache_pins_len:       int,
	hover_cache_file_hash:      u64,
	hover_cache_has:            bool,
	hover_cache_card:           Hover_Card_Info,
	hide_inlay_hints:           bool,
	intel_cache_hash:           u64,
	intel_inlay_hints:          map[int]string,
	intel_occ_cpos:             int,
	intel_occ_hash:             u64,
	intel_occs:                 [dynamic]Symbol_Occurrence,
	surface_id_seq:             int,
	doc_edit_rev:               u64,

	// Milestone D: Semantic Rename, Extract Proc, Dataflow, Multi-Cursor, Fold, Expand Sel, Smart Enter & CodeLens
	cmd_set_sel_active:         bool,
	cmd_set_sel_s:              int,
	cmd_set_sel_e:              int,
	hide_codelens:              bool,
	fold_regions:               [dynamic]Code_Fold_Region,
	inspections:                [dynamic]Dataflow_Inspection,
	codelens:                   map[int]CodeLens_Badge,
	struct_layouts:             []intel.Struct_Layout_Report,
	drum_focus_vr:              f32,
	drum_focus_init:            bool,
	expand_sel_stack:           [dynamic][2]int,
	rename_bar_open:            bool,
	rename_bar_focus:           bool,
	rename_old_sym:             string,
	rename_buf:                 [96]byte,
	rename_is_local:            bool,
	rename_confirm_open:        bool,
	rename_confirm_new_sym:     string,
	rename_confirm_active_file: string,
	rename_confirm_edits:       [dynamic]Semantic_Rename_Edit,
	rename_confirm_closed_cnt:  int,
	extract_popup_open:         bool,
	extract_popup_focus:        bool,
	extract_proc_buf:           [96]byte,
	req_refs_line:              int,
	refs_popup_open:            bool,
	refs_popup_anchor:          im.Vec2,
}

@(private = "package")
_Refactor_File_Buf :: struct {
	file_abs:    string,
	file_title:  string,
	pkg_dir:     string,
	buf:         []byte,
	ide:         _Surface_IDE_State,
	scroll_line: int,
	dirty:       bool,
	is_bodin:    bool,
	uses_tabs:   bool,
}

@(private = "package")
_Refactor_Site_Ref :: struct {
	file_idx:    int,
	line:        int,
	col:         int,
	end_col:     int,
	before_line: string,
	reviewed:    bool,
}

// Reusable embedded RAM Odin editor surface for the `::` Blueprint Omnibar Scratchpad.
Scratchpad_Surface :: struct {
	buf:              []byte,
	initialized:      bool,
	ide:              _Surface_IDE_State,
	last_src:         string,
	cached_valid:     bool,
	cached_hash:      u64,
	cached_len:       int,
	cached_buf_ptr:    rawptr,
	cached_write_gen:  u64,
	cached_line_count: int,
	cached_diags:     [dynamic]Studio_Diagnostic,
}

@(private = "package")
_Scoped_Popup_State :: struct {
	open:               bool,
	just_opened:        bool,
	enlarged:           bool, // Smart Enlarge / Zen Maximize state (`F11` or header button)
	apply_enlarge_pos:  bool,
	apply_wheel_resize: bool,
	saved_pos:          im.Vec2,
	saved_size:         im.Vec2,
	has_saved_rect:     bool,

	title:              string,
	signature_banner:   string,
	pins:               [dynamic]Scoped_Pin_Badge,

	// Read-only protection (snippets only) & Full-Declaration RAM Mode
	read_only:           bool,
	is_core_script:      bool,
	core_warn_dismissed: bool,
	is_snippet_preview:  bool,
	is_full_decl:       bool,
	full_commit_cb:     Scoped_Full_Node_Commit_Fn,
	clone_cb:           Scoped_Clone_To_Bodin_Fn,
	clone_user_ptr:     rawptr,
	dock_split_cb:      Scoped_Dock_Split_Fn,
	dock_user_ptr:      rawptr,

	// Mode 1: Backing an in-memory Niagara `Odin_Function_Node`
	is_graph_node:      bool,
	node_uid:           int,
	commit_cb:          Scoped_Node_Commit_Fn,
	commit_user_ptr:    rawptr,
	using_toggle_cb:    Scoped_Using_Toggle_Fn,
	using_query_cb:     Scoped_Using_Query_Fn,
	using_search_buf:   [64]byte,

	// Mode 2: Backing a real `.odin`/`.bodin` procedure sliced out of `backing_file_abs`
	backing_file_abs:   string,
	backing_pkg_dir:    string,
	backing_proc_name:  string,
	full_file_cache:    string,
	orig_proc_name:       string,
	orig_sig_key:         string,
	orig_decl_s_line:     int,

	// Native `code_canvas.Fold_Map` Scoped Full-File Viewport Mode (real `.odin` file in `_scoped.buf`,
	// lines outside `[scoped_min_line, scoped_max_line]` hidden natively with zero slicing!)
	scoped_viewport_mode: bool,
	scoped_min_line:      int,
	scoped_max_line:      int,
	scoped_total_lines:   int,
	scoped_pkg_name:      string,
	scoped_import_count:  int,

	// Rider-style Call-Site Impact Review Queue (RAM only until Commit)
	refactor_active:     bool,
	refactor_files:      [dynamic]_Refactor_File_Buf,
	refactor_sites:      [dynamic]_Refactor_Site_Ref,
	refactor_active_idx: int,
	pending_default_arg: string,

	buf:                  []byte,
	dirty:                bool,
	last_seen_input_hash: u64,
	just_emitted_edit:    bool,
	pending_close_confirm: bool,
	focused:            bool,
	focus_frame:        u64,
	status_note:        string,
	status_is_err:      bool,
	ide:                _Surface_IDE_State,
}

@(private)
_Tab_Doc :: struct {
	uid:            int,
	title:          string,
	abs_path:       string,
	pkg_dir:        string,
	paired_bodin:   string,
	paired_checked: bool,
	buf:                 []byte,
	dirty:               bool,
	uses_tabs:           bool,
	core_warn_dismissed: bool,
	scroll_line:         int,
	cursor_pos:          int,
	scroll_y:            f32,
	saved_canvas:        cc.Canvas,
	has_saved_canvas:    bool,
}

@(private = "package")
_Code_Nav_Entry :: struct {
	abs_path: string,
	line:     int,
}

@(private = "package")
_Studio_State :: struct {
	initialized:            bool,
	next_tab_uid:           int,
	tabs:                   [dynamic]_Tab_Doc,
	active_tab:             int,
	request_tab_select:     int,
	search_buf:             [128]byte,
	sym_jump_buf:           [96]byte,
	using_search_buf:       [64]byte,
	pkg_drawer_search:      [128]byte,
	emb_pkg_search:         [128]byte,
	pkg_tree:               widgets.Package_Catalog_Tree_State,
	emb_pkg_tree:           widgets.Package_Catalog_Tree_State,
	discovered_files:       [dynamic]string,
	discovered_is_engine:   [dynamic]bool,
	files_scanned:          bool,
	explorer_zoom:          f32, // Independent `Ctrl + MouseWheel` zoom for Left Explorer & Structure
	code_zoom:              f32, // Independent `Ctrl + MouseWheel` zoom for Center Code Surface
	problems_zoom:          f32, // Independent `Ctrl + MouseWheel` zoom for Bottom Problems / Output
	left_width:             f32,
	problems_height:        f32,
	show_breadcrumbs:       bool,
	show_error_lens:        bool,
	drum_focus_enabled:     bool, // Text IDE Drum-Roll Focus Mode (ON by default)
	drum_focus_boost:       f32,  // Active-line magnification factor (`1.00..3.00`), decoupled from `code_zoom`
	drum_focus_range:       f32,  // Active drum wave radius in lines (`2.0..28.0`)
	drum_focus_changed_cb:  proc(enabled: bool, boost: f32, range_rows: f32),
	native_rebuild_needed:  bool, // true after a native `.odin` script was saved to disk since this editor launched
	defaults_seeded:        bool,
	window_hovered:         bool,
	window_focused:         bool,
	focus_frame:            u64,
	emb_full_focused:       bool,
	emb_full_focus_frame:   u64,
	active_scratch:         ^Scratchpad_Surface,
	scratch_focused:        bool,
	scratch_focus_frame:    u64,
	last_undo_redo_frame:   i32,
	last_save_frame:        i32,
	ide:                    _Surface_IDE_State,
	embedded_ide:           _Surface_IDE_State,
	pending_close_tab_uid:  int,
	pending_emb_tab_uid:    int,
	relaunch_cb:            proc(),
	open_ide_cb:            proc(abs_path: string, line: int) -> bool,
	switch_to_bp_cb:        proc(script_path: string),
	bodin_saved_cb:         proc(abs_path: string, trigger_hotswap: bool),
	bodin_sandbox_cb:       proc(abs_path: string, ram_src: string) -> bool,
	sandbox_mode:           bool,
	sandbox_toggle_cb:      proc(enabled: bool),
	nav_stack:              [32]_Code_Nav_Entry,
	nav_len:                int,
	nav_cursor:             int,

	// Document-revision outline symbol cache
	outline_valid:          bool,
	outline_hash:           u64,
	outline_len:            int,
	outline_buf_ptr:        rawptr,
	outline_write_gen:      u64,
	outline_arena_init:     bool,
	outline_arena:          mem.Dynamic_Arena,
	outline_syms:           []Outline_Symbol,

	// Wolf Guard dirty-tab revision, hover doc cache & embedded arg cache
	dirty_tabs_rev:         u64,
	diag_cycle_idx:         int,
	hot_doc_cache:          map[string]string,
	last_emb_arg:           string,
	last_emb_norm:          string,
	emb_user_closed:        bool,
	refactor_notice:        string,
	refactor_notice_is_err: bool,
	refactor_notice_until:  f64,
}

@(private)
_clamp_utf8_boundary :: #force_inline proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	for p > 0 && p < len(s) && (s[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

dirty_tabs_revision :: proc() -> u64 {
	return _studio.dirty_tabs_rev
}

@(private = "package")
_fnv1a_src :: #force_inline proc(s: string) -> u64 {
	return hash.fnv64a(transmute([]u8)s)
}
@(private = "package")
_clear_ide_ac_cache :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for item in ide.ac_cache_items {
		if item.label != ""           do delete(item.label)
		if item.insert_text != ""     do delete(item.insert_text)
		if item.detail != ""          do delete(item.detail)
		if item.auto_import_pkg != "" do delete(item.auto_import_pkg)
		if item.append_decl != ""     do delete(item.append_decl)
	}
	clear(&ide.ac_cache_items)
	ide.ac_cache_valid = false
}

@(private = "package")
_clear_ide_call_tip_cache :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	t := &ide.call_tip_cache_tip
	if t.callee != ""    do delete(t.callee)
	if t.receiver != ""  do delete(t.receiver)
	if t.signature != "" do delete(t.signature)
	for pr in t.params do if pr != "" do delete(pr)
	if t.params != nil do delete(t.params)
	for ov in t.overloads do if ov != "" do delete(ov)
	if t.overloads != nil do delete(t.overloads)
	t^ = {}
	ide.call_tip_cache_valid = false
	ide.call_tip_cache_has   = false
}

@(private = "package")
_clear_ide_hover_cache :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	c := &ide.hover_cache_card
	if c.title != ""         do delete(c.title)
	if c.param_name != ""    do delete(c.param_name)
	if c.expected_type != "" do delete(c.expected_type)
	if c.actual_expr != ""   do delete(c.actual_expr)
	if c.actual_type != ""   do delete(c.actual_type)
	if c.return_type != ""   do delete(c.return_type)
	if c.doc != ""           do delete(c.doc)
	if c.summary_text != ""  do delete(c.summary_text)
	c^ = {}
	ide.hover_cache_valid = false
	ide.hover_cache_has   = false
}

@(private = "package")
_clear_ide_qf_cache :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for qf in ide.qf_cache_items {
		if qf.label != ""       do delete(qf.label)
		if qf.old_ident != ""   do delete(qf.old_ident)
		if qf.replacement != "" do delete(qf.replacement)
		if qf.spec_id != ""     do delete(qf.spec_id)
	}
	clear(&ide.qf_cache_items)
	ide.qf_cache_valid = false
}

// Cached hot-proc doc comment loader (reads disk at most once per `source_file::proc_name` key, zero per-frame file I/O).
resolve_hot_proc_doc_cached :: proc(source_file, proc_name: string) -> string {
	if source_file == "" || proc_name == "" do return ""
	cache_key := fmt.tprintf("%s::%s", source_file, proc_name)
	if cached_doc, ok := _studio.hot_doc_cache[cache_key]; ok {
		return cached_doc
	}
	loaded_doc := extract_odin_proc_doc_from_file(source_file, proc_name, context.temp_allocator)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	stored := strings.clone(loaded_doc)
	_studio.hot_doc_cache[strings.clone(cache_key)] = stored
	context.allocator = prev_a
	return stored
}

@(private = "package")
_free_ide_doc_caches :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	if ide.surface_id_seq != 0 {
		_clear_surface_intel_async(ide.surface_id_seq)
	}
	_clear_ide_pending_paste(ide)
	_clear_pending_rename_confirm(ide)
	_clear_ide_ac_cache(ide)
	_clear_ide_call_tip_cache(ide)
	_clear_ide_hover_cache(ide)
	_clear_ide_qf_cache(ide)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	delete(ide.ac_cache_items)
	delete(ide.qf_cache_items)
	delete(ide.cached_line_starts)
	delete(ide.cached_spans)
	delete(ide.cached_line_span_head)
	delete(ide.cached_unused_import_lines)
	for k, v in ide.intel_inlay_hints { _ = k; delete(v) }
	delete(ide.intel_inlay_hints)
	delete(ide.intel_occs)
	for fr in ide.fold_regions {
		delete(fr.kind)
		delete(fr.header_text)
	}
	delete(ide.fold_regions)
	for insp in ide.inspections {
		delete(insp.var_name)
		delete(insp.message)
	}
	delete(ide.inspections)
	for ck, cl in ide.codelens {
		_ = ck
		delete(cl.proc_name)
		delete(cl.badge_txt)
	}
	delete(ide.codelens)
	intel.destroy_struct_layout_reports(ide.struct_layouts, runtime.default_allocator())
	ide.struct_layouts = nil
	delete(ide.expand_sel_stack)
	if ide.rename_old_sym != "" {
		delete(ide.rename_old_sym)
		ide.rename_old_sym = ""
	}
	ide.rename_bar_open    = false
	ide.extract_popup_open = false
	if ide.ctx_ident != "" {
		delete(ide.ctx_ident)
		ide.ctx_ident = ""
	}
	if ide.ctx_rec != "" {
		delete(ide.ctx_rec)
		ide.ctx_rec = ""
	}
	ide.ac_cache_items             = nil
	ide.qf_cache_items             = nil
	ide.find_count_valid           = false
	ide.cached_line_starts         = nil
	ide.cached_spans               = nil
	ide.cached_line_span_head      = nil
	ide.cached_unused_import_lines = nil
	ide.intel_inlay_hints          = nil
	ide.intel_occs                 = nil
	ide.fold_regions               = nil
	ide.inspections                = nil
	ide.codelens                   = nil
	ide.expand_sel_stack           = nil
	ide.intel_cache_hash           = 0
	ide.intel_occ_hash             = 0
	ide.bracket_cache_valid        = false
	ide.cache_valid                = false
	ide.cache_pt_rev               = 0
	ide.cache_hash                 = 0
	ide.cache_len                  = 0
	ide.cache_max_cols             = 0
}

@(private = "package")
_reset_ide_transient_state_on_tab_switch :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	_clear_ide_pending_restore(ide)
	_free_ide_doc_caches(ide)
	ide.doc_edit_rev += 1
	if ide.surface_id_seq != 0 {
		_studio.next_tab_uid += 1
		ide.surface_id_seq = _studio.next_tab_uid
	}
	ide.struct_popup_line      = 0
	ide.qf_line                = 0
	ide.qf_just_opened         = false
	ide.req_open_imports_popup = false
	ide.ac_open                = false
	ide.ac_force_open          = false
	ide.ac_pending_accept      = false
	ide.ac_dismissed_pos       = -1
	ide.goto_open              = false
	ide.flash_line             = 0
	ide.flash_until_sec        = 0
}

@(private = "package")
_free_ide_surface_cache :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	if ide.canvas_init {
		cc.canvas_destroy(&ide.canvas)
		ide.canvas_init           = false
		ide.canvas_sync_tab_id    = 0
		ide.canvas_sync_buf_ptr   = nil
		ide.canvas_sync_buf_cap   = 0
		ide.canvas_sync_write_gen = 0
	}
	context.allocator = prev_alloc
	_free_ide_doc_caches(ide)
}

@(private = "package")
_is_unused_import_line :: proc(ide: ^_Surface_IDE_State, line_num: int) -> bool {
	if ide == nil do return false
	for u_ln in ide.cached_unused_import_lines {
		if u_ln == line_num do return true
	}
	return false
}

@(private = "package")
_clear_ide_pending_paste :: proc(ide: ^_Surface_IDE_State) {
	if ide == nil do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if ide.cmd_paste_text != "" {
		delete(ide.cmd_paste_text)
		ide.cmd_paste_text = ""
	}
	ide.cmd_paste_pending = false
}

@(private = "package")
_trigger_line_flash :: #force_inline proc(ide: ^_Surface_IDE_State, line_1based: int) {
	if ide == nil || line_1based <= 0 do return
	ide.flash_line = line_1based
	if im.GetCurrentContext() != nil {
		ide.flash_until_sec = im.GetTime() + 1.25
	}
}

@(private = "package")
_jump_ide_to_line :: proc(ide: ^_Surface_IDE_State, target_ln: int, target_col: int = 1) {
	if ide == nil || target_ln <= 0 do return
	ide.cmd_jump_line = target_ln
	ide.cmd_jump_col  = max(target_col, 1)
	_trigger_line_flash(ide, target_ln)
}

@(private = "package")
_ensure_ide_surface_cache :: proc(ide: ^_Surface_IDE_State, src: string) {
	if ide == nil do return
	// O(1) idle-frame fast path when backed by Piece Table (zero per-frame FNV1a hash!)
	if ide.canvas_init && ide.cache_valid && ide.cache_pt_rev == ide.canvas.pt.revision && ide.cache_len == len(src) {
		return
	}
	h := _fnv1a_src(src)
	if ide.cache_valid && ide.cache_hash == h && ide.cache_len == len(src) {
		if ide.canvas_init do ide.cache_pt_rev = ide.canvas.pt.revision
		return
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	clear(&ide.cached_line_starts)
	clear(&ide.cached_spans)
	clear(&ide.cached_line_span_head)
	clear(&ide.cached_unused_import_lines)

	// Single-pass line start + max column computation
	append(&ide.cached_line_starts, 0)
	line_start := 0
	max_cols := 0
	for i in 0 ..< len(src) {
		if src[i] == '\n' {
			cols := i - line_start
			if cols > 0 && src[i - 1] == '\r' do cols -= 1
			if cols > max_cols do max_cols = cols
			append(&ide.cached_line_starts, i + 1)
			line_start = i + 1
		}
	}
	tail_cols := len(src) - line_start
	if tail_cols > 0 && src[len(src) - 1] == '\r' do tail_cols -= 1
	if tail_cols > max_cols do max_cols = tail_cols

	spans := tokenize_odin_lines(src, ide.cached_line_starts[:], context.temp_allocator)
	for sp in spans {
		append(&ide.cached_spans, sp)
	}

	if strings.contains(src, "import") {
		unused := detect_unused_odin_imports(src, context.temp_allocator)
		for u in unused {
			append(&ide.cached_unused_import_lines, u.line)
		}
	}

	// Build O(1) first-span index per line so visible-line clipping jumps straight to first_ln_i
	n_lines := len(ide.cached_line_starts)
	resize(&ide.cached_line_span_head, n_lines)
	s_idx := 0
	for ln_i in 0 ..< n_lines {
		target_ln := ln_i + 1
		for s_idx < len(ide.cached_spans) && ide.cached_spans[s_idx].line < target_ln {
			s_idx += 1
		}
		ide.cached_line_span_head[ln_i] = s_idx
	}

	ide.cache_valid    = true
	ide.cache_hash     = h
	ide.cache_len      = len(src)
	ide.cache_max_cols = max_cols
	ide.cache_pt_rev   = ide.canvas_init ? ide.canvas.pt.revision : 0
}

@(private)
_get_cached_outline_symbols_for_buf :: proc(buf: []byte, ide: ^_Surface_IDE_State = nil) -> []Outline_Symbol {
	buf_ptr := raw_data(buf)
	if _studio.outline_valid && buf_ptr == _studio.outline_buf_ptr && _g_studio_buf_write_gen == _studio.outline_write_gen {
		return _studio.outline_syms
	}
	syms := _get_cached_outline_symbols(_ide_synced_src(ide, buf))
	_studio.outline_buf_ptr   = buf_ptr
	_studio.outline_write_gen = _g_studio_buf_write_gen
	return syms
}

@(private)
_get_cached_outline_symbols :: proc(src: string) -> []Outline_Symbol {
	h := _fnv1a_src(src)
	if _studio.outline_valid && _studio.outline_hash == h && _studio.outline_len == len(src) {
		return _studio.outline_syms
	}
	if !_studio.outline_arena_init {
		mem.dynamic_arena_init(&_studio.outline_arena)
		_studio.outline_arena_init = true
	} else {
		mem.dynamic_arena_reset(&_studio.outline_arena)
	}
	_studio.outline_syms  = extract_odin_outline_symbols(src, mem.dynamic_arena_allocator(&_studio.outline_arena))
	_studio.outline_valid = true
	_studio.outline_hash  = h
	_studio.outline_len   = len(src)
	return _studio.outline_syms
}

@(private = "package")
_scoped: _Scoped_Popup_State

@(private = "package")
_emb_scoped: _Scoped_Popup_State

@(private)
_studio: _Studio_State

@(private = "package")
_ensure_zoom_init :: #force_inline proc() {
	if _studio.code_zoom < CODE_ZOOM_MIN || _studio.code_zoom > CODE_ZOOM_MAX {
		_studio.code_zoom = 1.0
	}
	if _studio.explorer_zoom < CODE_ZOOM_MIN || _studio.explorer_zoom > CODE_ZOOM_MAX {
		_studio.explorer_zoom = 1.0
	}
	if _studio.problems_zoom < CODE_ZOOM_MIN || _studio.problems_zoom > CODE_ZOOM_MAX {
		_studio.problems_zoom = 1.0
	}
	if _studio.left_width < 180.0 || _studio.left_width > 560.0 {
		_studio.left_width = 264.0
	}
	if _studio.problems_height < 44.0 || _studio.problems_height > 360.0 {
		_studio.problems_height = 108.0
	}
	if _studio.drum_focus_boost < 1.00 || _studio.drum_focus_boost > 3.00 {
		_studio.drum_focus_boost = 1.25
	}
	if _studio.drum_focus_range < 2.0 || _studio.drum_focus_range > 28.0 {
		_studio.drum_focus_range = f32(CODE_DRUM_RADIUS_ROWS)
	}
	if !_studio.defaults_seeded {
		_studio.defaults_seeded      = true
		_studio.request_tab_select   = -1
		_studio.show_breadcrumbs     = true
		_studio.show_error_lens      = true
		_studio.drum_focus_enabled   = true
		_studio.drum_focus_boost     = 1.25
		_studio.drum_focus_range     = f32(CODE_DRUM_RADIUS_ROWS)
		_studio.sandbox_mode         = true
		_studio.last_undo_redo_frame = -1
		_studio.last_save_frame      = -1
	}
}

@(private = "package")
_cs_frame_live :: #force_inline proc(f: u64) -> bool {
	return f > 0 && f >= gfx.frame_index
}

owns_keyboard_shortcuts :: proc() -> bool {
	studio_live := _cs_frame_live(_studio.focus_frame) && _studio.window_focused
	emb_full_live := _cs_frame_live(_studio.emb_full_focus_frame) && _studio.emb_full_focused
	scoped_live := _scoped.open && _cs_frame_live(_scoped.focus_frame) && _scoped.focused
	emb_scoped_live := _emb_scoped.open && _cs_frame_live(_emb_scoped.focus_frame) && _emb_scoped.focused
	scratch_live := _studio.active_scratch != nil && _cs_frame_live(_studio.scratch_focus_frame) && _studio.scratch_focused
	return studio_live || emb_full_live || scoped_live || emb_scoped_live || scratch_live
}

is_embedded_scoped_focused :: proc() -> bool {
	return _emb_scoped.open && _cs_frame_live(_emb_scoped.focus_frame) && _emb_scoped.focused
}

is_embedded_scoped_dirty :: proc() -> bool {
	return _emb_scoped.open && _emb_scoped.dirty
}

is_embedded_blueprint_script_focused :: proc() -> bool {
	if is_embedded_scoped_focused() do return true
	if _cs_frame_live(_studio.emb_full_focus_frame) && _studio.emb_full_focused do return true
	if _studio.active_scratch != nil && _cs_frame_live(_studio.scratch_focus_frame) && _studio.scratch_focused do return true
	return false
}

mark_save_handled_this_frame :: proc() {
	if im.GetCurrentContext() != nil {
		_studio.last_save_frame = im.GetFrameCount()
	}
}

save_handled_this_frame :: proc() -> bool {
	return im.GetCurrentContext() != nil && _studio.last_save_frame == im.GetFrameCount()
}

clear_embedded_scoped_dirty :: proc() {
	_emb_scoped.dirty = false
}

@(private = "file")
_find_embedded_tab_idx :: proc() -> int {
	if _studio.pending_emb_tab_uid != 0 {
		for &tb, bi in _studio.tabs {
			if tb.uid == _studio.pending_emb_tab_uid do return bi
		}
	}
	if _studio.last_emb_norm != "" {
		for &tb, bi in _studio.tabs {
			if engine.paths_equal(tb.abs_path, _studio.last_emb_norm) do return bi
		}
	}
	return -1
}

has_unsaved_tabs :: proc() -> bool {
	for &tb in _studio.tabs {
		if tb.dirty do return true
	}
	scoped_saveable := _scoped.open && _scoped.dirty && _scoped_is_saveable()
	return scoped_saveable || (_emb_scoped.open && _emb_scoped.dirty && !_emb_scoped.read_only)
}

// Returns the filenames of all currently unsaved script tabs for explicit confirmation prompts.
unsaved_tab_titles :: proc(allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(_studio.tabs), allocator)
	for &tb in _studio.tabs {
		if tb.dirty {
			append(&out, strings.clone(tb.title != "" ? tb.title : filepath.base(tb.abs_path), allocator))
		}
	}
	return out[:]
}

// Discards all unsaved edits in Code Studio tabs by reloading each dirty tab cleanly from disk
// (and purging stale dirty overlays from the async checker & Document_Store).
discard_all_dirty_tabs :: proc() {
	for i := len(_studio.tabs) - 1; i >= 0; i -= 1 {
		if !_studio.tabs[i].dirty do continue
		abs_p := _studio.tabs[i].abs_path
		if abs_p != "" && os.exists(abs_p) {
			if raw, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil {
				raw_str := string(raw)
				_studio.tabs[i].uses_tabs = detect_odin_hard_tabs(raw_str)
				_copy_to_c_buf_grow(&_studio.tabs[i].buf, raw_str, STUDIO_MIN_BUF_CAP)
				_mark_tab_clean(&_studio.tabs[i])
				if _studio.tabs[i].has_saved_canvas {
					cc.canvas_reset_text(&_studio.tabs[i].saved_canvas, raw_str, true)
				}
				if i == _studio.active_tab && _studio.ide.canvas_init {
					cc.canvas_reset_text(&_studio.ide.canvas, raw_str, true)
				}
				invalidate_intel_package_for_file(abs_p)
				continue
			}
		}
		_close_studio_tab_immediate(i)
	}
	_studio.dirty_tabs_rev += 1
	set_checker_dirty_overlays(nil)
}

Studio_Tab_Session :: struct {
	path:       string,
	line:       int,
	cursor_pos: int,
	scroll_y:   f32,
}

// Captures all currently open Code Studio script tabs (including core scripts) and active tab path
// so restarts and SHM Relaunches restore the exact open files, caret lines, and scroll positions.
snapshot_open_tabs :: proc(allocator := context.temp_allocator) -> (tabs: []Studio_Tab_Session, active_path: string) {
	if len(_studio.tabs) == 0 do return nil, ""
	out := make([dynamic]Studio_Tab_Session, 0, len(_studio.tabs), allocator)
	for &tb, ti in _studio.tabs {
		if tb.abs_path == "" do continue
		cpos := tb.cursor_pos
		sy   := tb.scroll_y
		ln   := 1
		if ti == _studio.active_tab {
			cpos = _studio.ide.cursor_pos
			sy   = _studio.ide.last_scroll_y
			ln   = max(_studio.ide.caret_line, 1)
			active_path = strings.clone(tb.abs_path, allocator)
		} else if cpos > 0 {
			src := _c_buf_string(tb.buf)
			if cpos <= len(src) {
				ln = strings.count(src[:cpos], "\n") + 1
			}
		}
		append(&out, Studio_Tab_Session{
			path       = strings.clone(tb.abs_path, allocator),
			line       = ln,
			cursor_pos = cpos,
			scroll_y   = sy,
		})
	}
	return out[:], active_path
}

// Loads a file into `_studio.tabs` without disturbing `_studio.active_tab`, prior tabs'
// cursor/scroll state, or `_studio.ide` jump queues. Used by `restore_open_tabs()` and
// Blueprint Studio's embedded script panel so neither clobbers user tab order or active focus!
@(private = "package")
_ensure_tab_loaded_background :: proc(abs_or_rel_path: string, initial_cursor_pos: int = 0, initial_scroll_y: f32 = 0) -> int {
	if abs_or_rel_path == "" do return -1
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	if norm_abs == "" || !os.exists(norm_abs) do return -1
	raw, rerr := os.read_entire_file(norm_abs, context.temp_allocator)
	if rerr != nil do return -1
	if engine.vg_is_bodin_v3_bytes(raw) {
		sib := engine.vg_bodin_sibling_odin_path(norm_abs, context.temp_allocator)
		if sib != "" && os.exists(sib) {
			return _ensure_tab_loaded_background(sib, initial_cursor_pos, initial_scroll_y)
		}
		return -1
	}
	for &tb, ti in _studio.tabs {
		if engine.paths_equal(tb.abs_path, norm_abs) {
			return ti
		}
	}

	pkg_dir := _infer_pkg_dir(norm_abs, context.temp_allocator)
	base_name := filepath.base(norm_abs)
	paired_bodin_path := ""
	lo_abs := strings.to_lower(norm_abs, context.temp_allocator)
	if strings.has_suffix(lo_abs, ".odin") && !strings.has_suffix(lo_abs, "_mhgraph_generated.odin") {
		cand := fmt.tprintf("%s.bodin", norm_abs[:len(norm_abs) - 5])
		if os.exists(cand) {
			paired_bodin_path = cand
		}
	}

	raw_str := string(raw)
	uses_tabs := detect_odin_hard_tabs(raw_str)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	buf: []byte
	_copy_to_c_buf_grow(&buf, raw_str, STUDIO_MIN_BUF_CAP)
	s := _c_buf_string(buf)
	clamped_cpos := 0
	if initial_cursor_pos > 0 && initial_cursor_pos <= len(s) {
		clamped_cpos = _clamp_utf8_boundary(s, initial_cursor_pos)
	}
	tab_uid := max(_studio.next_tab_uid, 1)
	_studio.next_tab_uid = tab_uid + 1
	append(&_studio.tabs, _Tab_Doc{
		uid            = tab_uid,
		title          = strings.clone(base_name),
		abs_path       = strings.clone(norm_abs),
		pkg_dir        = strings.clone(pkg_dir),
		paired_bodin   = paired_bodin_path != "" ? strings.clone(paired_bodin_path) : "",
		paired_checked = true,
		buf            = buf,
		dirty          = false,
		uses_tabs      = uses_tabs,
		cursor_pos     = clamped_cpos,
		scroll_y       = max(initial_scroll_y, 0.0),
		scroll_line    = 0,
	})
	_studio.dirty_tabs_rev += 1
	return len(_studio.tabs) - 1
}

// Reopens saved Code Studio script tabs in exact order after startup/relaunch, preserving
// every tab's saved cursor_pos & scroll_y without clobbering prior tabs or active selection.
restore_open_tabs :: proc(tabs: []Studio_Tab_Session, active_path: string) {
	if len(tabs) == 0 do return
	for ts in tabs {
		if ts.path == "" || !os.exists(ts.path) do continue
		ti := _ensure_tab_loaded_background(ts.path, ts.cursor_pos, ts.scroll_y)
		if ti >= 0 && ti < len(_studio.tabs) {
			t := &_studio.tabs[ti]
			src := _c_buf_string(t.buf)
			if ts.cursor_pos > 0 && ts.cursor_pos <= len(src) {
				t.cursor_pos = _clamp_utf8_boundary(src, ts.cursor_pos)
			} else if ts.line > 1 {
				// Convert 1-based line fallback into byte offset without setting scroll_line (so saved scroll_y wins)
				cur_ln := 1
				off := 0
				for bi := 0; bi < len(src) && cur_ln < ts.line; bi += 1 {
					if src[bi] == '\n' {
						cur_ln += 1
						off = bi + 1
					}
				}
				t.cursor_pos = _clamp_utf8_boundary(src, off)
			}
			t.scroll_y = max(ts.scroll_y, 0.0)
			t.scroll_line = 0
		}
	}
	if len(_studio.tabs) == 0 do return

	resolved_act := active_path
	if resolved_act != "" {
		norm_a := resolve_workspace_path(resolved_act, context.temp_allocator)
		if norm_a != "" && strings.has_suffix(strings.to_lower(norm_a, context.temp_allocator), ".bodin") {
			sib := engine.vg_bodin_sibling_odin_path(norm_a, context.temp_allocator)
			if sib != "" do norm_a = sib
		}
		if norm_a != "" do resolved_act = norm_a
	}

	act_idx := len(_studio.tabs) - 1
	if resolved_act != "" {
		for &tb, ti in _studio.tabs {
			if engine.paths_equal(tb.abs_path, resolved_act) {
				act_idx = ti
				break
			}
		}
	}

	act_tb := &_studio.tabs[act_idx]
	_studio.active_tab         = act_idx
	_studio.request_tab_select = act_idx
	if im.GetCurrentContext() != nil do im.ClearActiveID()
	_clear_ide_pending_restore(&_studio.ide)
	_free_ide_surface_cache(&_studio.ide)
	_studio.ide = {ac_dismissed_pos = -1, ac_hovered_idx = -1, cmd_jump_offset = -1}
	act_src := _c_buf_string(act_tb.buf)
	_studio.ide.cmd_jump_offset      = _clamp_utf8_boundary(act_src, act_tb.cursor_pos)
	_studio.ide.cursor_pos           = _studio.ide.cmd_jump_offset
	_studio.ide.cmd_jump_line        = 0
	_studio.ide.pending_scroll_y     = max(act_tb.scroll_y, 0.0)
	_studio.ide.has_pending_scroll_y = true
	_studio.ide.last_scroll_y        = _studio.ide.pending_scroll_y
	_notify_buffer_edited(act_src, false, act_tb.pkg_dir, false, act_tb.abs_path)
}

save_active_tab :: proc() -> bool {
	if _scoped.open && _scoped.focused && _cs_frame_live(_scoped.focus_frame) {
		_commit_scoped_popup(false)
		return !_scoped.dirty
	}
	if _emb_scoped.open && _emb_scoped.focused && _cs_frame_live(_emb_scoped.focus_frame) {
		// Embedded scoped node edits belong to Blueprint Studio (`compile_and_save_v2`); never clear dirty without saving.
		return false
	}
	if _cs_frame_live(_studio.emb_full_focus_frame) && _studio.emb_full_focused {
		if emb_idx := _find_embedded_tab_idx(); emb_idx >= 0 && emb_idx < len(_studio.tabs) {
			return _save_studio_tab_to_disk(&_studio.tabs[emb_idx], true)
		}
		return false
	}
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		return _save_studio_tab_to_disk(&_studio.tabs[_studio.active_tab], true)
	}
	return false
}

save_all_dirty_tabs :: proc() -> int {
	saved := 0
	if _scoped.open && _scoped.dirty && _scoped_is_saveable() {
		_commit_scoped_popup(false)
		if !_scoped.dirty do saved += 1
	}
	// Do NOT silently clear `_emb_scoped.dirty` here; caller flushes Blueprint Studio via `compile_and_save_v2` first.
	for &tb in _studio.tabs {
		if !tb.dirty do continue
		if _save_studio_tab_to_disk(&tb, false) {
			saved += 1
		}
	}
	return saved
}

// =============================================================================
// Piece-Table Undo/Redo Surface Dispatch (`cc.Canvas`)
// =============================================================================

@(private = "package")
_clear_ide_pending_restore :: proc(ide: ^_Surface_IDE_State) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if ide.cmd_restore_text != "" {
		delete(ide.cmd_restore_text)
		ide.cmd_restore_text = ""
	}
	ide.cmd_restore_active = false
}

@(private = "package")
_arm_ide_restore :: proc(ide: ^_Surface_IDE_State, text: string, cursor: int) {
	_clear_ide_pending_restore(ide)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	ide.cmd_restore_text   = strings.clone(text)
	ide.cmd_restore_cursor = cursor
	ide.cmd_restore_active = true
	ide.cmd_jump_offset    = cursor
	ide.doc_edit_rev      += 1
}

@(private = "package")
_active_undo_context :: proc() -> (
	buf:       ^[]byte,
	ide:       ^_Surface_IDE_State,
	dirty:     ^bool,
	pkg_dir:   string,
	is_scoped: bool,
	ok:        bool,
) {
	if _scoped.open && _scoped.focused && _cs_frame_live(_scoped.focus_frame) {
		if _scoped.refactor_active && _scoped.refactor_active_idx >= 0 && _scoped.refactor_active_idx < len(_scoped.refactor_sites) {
			site := _scoped.refactor_sites[_scoped.refactor_active_idx]
			if site.file_idx >= 0 && site.file_idx < len(_scoped.refactor_files) {
				rf := &_scoped.refactor_files[site.file_idx]
				if rf.ide.canvas.focused || _cs_frame_live(rf.ide.input_active_frame) {
					return &rf.buf, &rf.ide, &rf.dirty, rf.pkg_dir, false, true
				}
			}
		}
		is_sc := !_scoped.scoped_viewport_mode && !_scoped.is_full_decl
		return &_scoped.buf, &_scoped.ide, &_scoped.dirty, _scoped.backing_pkg_dir, is_sc, true
	}
	if _emb_scoped.open && _emb_scoped.focused && _cs_frame_live(_emb_scoped.focus_frame) {
		emb_pkg := _emb_scoped.backing_pkg_dir != "" ? _emb_scoped.backing_pkg_dir : "haati/hot_scripts"
		return &_emb_scoped.buf, &_emb_scoped.ide, &_emb_scoped.dirty, emb_pkg, !_emb_scoped.is_full_decl, true
	}
	if _studio.active_scratch != nil && _studio.scratch_focused && _cs_frame_live(_studio.scratch_focus_frame) {
		return &_studio.active_scratch.buf, &_studio.active_scratch.ide, nil, "haati/hot_scripts", false, true
	}
	emb_live := _cs_frame_live(_studio.emb_full_focus_frame) && _studio.emb_full_focused
	if emb_live {
		if emb_idx := _find_embedded_tab_idx(); emb_idx >= 0 && emb_idx < len(_studio.tabs) {
			t := &_studio.tabs[emb_idx]
			return &t.buf, &_studio.embedded_ide, &t.dirty, t.pkg_dir, false, true
		}
		return nil, nil, nil, "", false, false
	}
	studio_focus := _cs_frame_live(_studio.focus_frame) && _studio.window_focused
	if studio_focus && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		t := &_studio.tabs[_studio.active_tab]
		return &t.buf, &_studio.ide, &t.dirty, t.pkg_dir, false, true
	}
	return nil, nil, nil, "", false, false
}

code_studio_has_focus :: proc() -> bool {
	if _scoped.open && _scoped.focused && _cs_frame_live(_scoped.focus_frame) do return true
	if _emb_scoped.open && _emb_scoped.focused && _cs_frame_live(_emb_scoped.focus_frame) do return true
	if _studio.active_scratch != nil && _studio.scratch_focused && _cs_frame_live(_studio.scratch_focus_frame) do return true
	return (_cs_frame_live(_studio.focus_frame) && _studio.window_focused) ||
	       (_cs_frame_live(_studio.emb_full_focus_frame) && _studio.emb_full_focused)
}

// Returns true when any Code Studio text editor currently holds active
// typing focus so live Graph->Code reverse sync never overwrites mid-keystroke user edits.
code_studio_is_actively_editing :: proc() -> bool {
	if _cs_frame_live(_studio.ide.input_active_frame) do return true
	if _cs_frame_live(_studio.embedded_ide.input_active_frame) do return true
	if _scoped.open && _cs_frame_live(_scoped.ide.input_active_frame) do return true
	if _emb_scoped.open && _cs_frame_live(_emb_scoped.ide.input_active_frame) do return true
	if _studio.active_scratch != nil && _cs_frame_live(_studio.active_scratch.ide.input_active_frame) do return true
	return false
}

code_studio_can_undo :: proc() -> bool {
	if _, ide, _, _, _, ok := _active_undo_context(); ok {
		return ide != nil && ide.canvas_init && cc.canvas_can_undo(&ide.canvas)
	}
	return false
}

code_studio_can_redo :: proc() -> bool {
	if _, ide, _, _, _, ok := _active_undo_context(); ok {
		return ide != nil && ide.canvas_init && cc.canvas_can_redo(&ide.canvas)
	}
	return false
}

@(private = "file")
_apply_undo_or_redo_step :: proc(
	is_undo:   bool,
	buf:       ^[]byte,
	ide:       ^_Surface_IDE_State,
	dirty:     ^bool,
	pkg_dir:   string,
	is_scoped: bool,
) -> bool {
	if ide == nil || !ide.canvas_init do return false
	prev_tot := cc.pt_line_count(&ide.canvas.pt)
	stepped := is_undo ? cc.canvas_undo(&ide.canvas) : cc.canvas_redo(&ide.canvas)
	if !stepped do return false
	if ide.canvas.folds.scoped_active {
		_resync_scoped_viewport_bounds(ide, prev_tot)
	}
	_sync_canvas_back_to_ide_and_buf(ide, buf, (ide == &_scoped.ide && !_scoped.scoped_viewport_mode) || is_scoped ? SCOPED_MIN_BUF_CAP : STUDIO_MIN_BUF_CAP, true)
	ide.doc_edit_rev += 1
	if dirty != nil do dirty^ = true
	ide.ac_open          = false
	ide.ac_dismissed_pos = -1
	if ide == &_scoped.ide {
		_notify_scoped_popup_edited(false)
	} else if ide == &_emb_scoped.ide {
		emb_pkg := _emb_scoped.backing_pkg_dir != "" ? _emb_scoped.backing_pkg_dir : pkg_dir
		emb_f   := _emb_scoped.backing_file_abs != "" ? _emb_scoped.backing_file_abs : (_emb_scoped.is_full_decl ? SCOPED_NODE_DECL_VIRTUAL_FILE : "")
		_notify_buffer_edited(cc.canvas_text(&ide.canvas), !_emb_scoped.is_full_decl, emb_pkg, false, emb_f)
	} else {
		_notify_buffer_edited(cc.canvas_text(&ide.canvas), is_scoped, pkg_dir)
	}
	if im.GetCurrentContext() != nil {
		cur_f := im.GetFrameCount()
		_studio.last_undo_redo_frame = cur_f
		ide.canvas.last_undo_redo_frame = cur_f
	}
	return true
}

code_studio_undo :: proc() -> bool {
	if buf, ide, dirty, pkg_dir, is_sc, ok := _active_undo_context(); ok {
		return _apply_undo_or_redo_step(true, buf, ide, dirty, pkg_dir, is_sc)
	}
	return false
}

code_studio_redo :: proc() -> bool {
	if buf, ide, dirty, pkg_dir, is_sc, ok := _active_undo_context(); ok {
		return _apply_undo_or_redo_step(false, buf, ide, dirty, pkg_dir, is_sc)
	}
	return false
}

@(private = "package")
_draw_undo_redo_buttons :: proc(
	buf:       ^[]byte,
	ide:       ^_Surface_IDE_State,
	dirty:     ^bool,
	pkg_dir:   string,
	is_scoped: bool,
	id_suffix: cstring,
) {
	can_u := ide != nil && ide.canvas_init && cc.canvas_can_undo(&ide.canvas)
	if !can_u do im.BeginDisabled()
	if im.Button(fmt.ctprintf("%s##cs_undo_%s", icons.ICON_MD_UNDO, id_suffix)) {
		_apply_undo_or_redo_step(true, buf, ide, dirty, pkg_dir, is_scoped)
	}
	if !can_u do im.EndDisabled()
	widgets.tooltip("Undo (Ctrl+Z)")

	im.SameLine(0, 2)
	can_r := ide != nil && ide.canvas_init && cc.canvas_can_redo(&ide.canvas)
	if !can_r do im.BeginDisabled()
	if im.Button(fmt.ctprintf("%s##cs_redo_%s", icons.ICON_MD_REDO, id_suffix)) {
		_apply_undo_or_redo_step(false, buf, ide, dirty, pkg_dir, is_scoped)
	}
	if !can_r do im.EndDisabled()
	widgets.tooltip("Redo (Ctrl+Y / Ctrl+Shift+Z)")
}

configure_ide_defaults :: proc(
	explorer_zm, code_zm, problems_zm: f32,
	breadcrumbs, error_lens, sync_panes: bool,
	problem_delay_sec: f32 = 0.90,
	drum_focus_enabled: bool = true,
	drum_focus_boost: f32 = 1.25,
	drum_focus_range: f32 = f32(CODE_DRUM_RADIUS_ROWS),
) {
	_ensure_zoom_init()
	_studio.show_breadcrumbs   = breadcrumbs
	_studio.show_error_lens    = error_lens
	_studio.drum_focus_enabled = drum_focus_enabled
	_studio.drum_focus_boost   = clamp(drum_focus_boost, 1.00, 3.00)
	_studio.drum_focus_range   = clamp(drum_focus_range, 2.0, 28.0)
	set_problem_check_delay_sec(problem_delay_sec)
	if sync_panes {
		set_studio_explorer_zoom(explorer_zm)
		set_studio_code_zoom(code_zm)
		set_studio_problems_zoom(problems_zm)
	}
}

studio_drum_focus_enabled :: proc() -> bool {
	_ensure_zoom_init()
	return _studio.drum_focus_enabled
}

set_studio_drum_focus :: proc(enabled: bool) {
	_ensure_zoom_init()
	_studio.drum_focus_enabled = enabled
}

studio_drum_focus_boost :: proc() -> f32 {
	_ensure_zoom_init()
	return _studio.drum_focus_boost
}

set_studio_drum_focus_boost :: proc(boost: f32) {
	_ensure_zoom_init()
	_studio.drum_focus_boost = clamp(boost, 1.00, 3.00)
}

studio_drum_focus_range :: proc() -> f32 {
	_ensure_zoom_init()
	return _studio.drum_focus_range
}

set_studio_drum_focus_range :: proc(range_rows: f32) {
	_ensure_zoom_init()
	_studio.drum_focus_range = clamp(range_rows, 2.0, 28.0)
}

needs_native_rebuild :: proc() -> bool {
	return _studio.native_rebuild_needed
}

is_studio_window_focused :: proc() -> bool {
	return _studio.window_focused
}

set_drum_focus_changed_cb :: proc(cb: proc(enabled: bool, boost: f32, range_rows: f32)) {
	_studio.drum_focus_changed_cb = cb
}

// Public getter/setter for unit tests & independent segment zoom controls.
studio_code_zoom :: proc() -> f32 {
	_ensure_zoom_init()
	return _studio.code_zoom
}

set_studio_code_zoom :: proc(zoom: f32) {
	_ensure_zoom_init()
	_studio.code_zoom = clamp(zoom, CODE_ZOOM_MIN, CODE_ZOOM_MAX)
}

set_studio_explorer_zoom :: proc(zoom: f32) {
	_ensure_zoom_init()
	_studio.explorer_zoom = clamp(zoom, CODE_ZOOM_MIN, 2.00)
}

set_studio_problems_zoom :: proc(zoom: f32) {
	_ensure_zoom_init()
	_studio.problems_zoom = clamp(zoom, CODE_ZOOM_MIN, 2.00)
}

// Registers Blueprint `Using` namespace toggle/query hooks for the Scoped Node Popup & Embedded Scoped IDEs.
set_scoped_using_hooks :: proc(toggle_cb: Scoped_Using_Toggle_Fn, query_cb: Scoped_Using_Query_Fn) {
	_scoped.using_toggle_cb     = toggle_cb
	_scoped.using_query_cb      = query_cb
	_emb_scoped.using_toggle_cb = toggle_cb
	_emb_scoped.using_query_cb  = query_cb
}

// Registers host editor hooks (`Relaunch (RAM Handoff)` and external IDE jump).
install_editor_hooks :: proc(relaunch_fn: proc(), open_ide_fn: proc(abs_path: string, line: int) -> bool) {
	_studio.relaunch_cb = relaunch_fn
	_studio.open_ide_cb = open_ide_fn
}

// Registers the callback that switches back to Unified Graph Studio for `.bodin` / `_mhgraph_generated.odin`.
install_blueprint_switch_hook :: proc(switch_fn: proc(script_path: string)) {
	_studio.switch_to_bp_cb = switch_fn
}

// Registers the callback invoked when standalone Odin Micro-Studio saves or hot-swaps a `.bodin` file.
register_bodin_save_hook :: proc(cb: proc(abs_path: string, trigger_hotswap: bool)) {
	_studio.bodin_saved_cb = cb
}

// Registers the RAM-sandbox hook invoked on `F7` when Sandbox Mode is active on an unsaved `.bodin` buffer.
register_bodin_sandbox_hook :: proc(cb: proc(abs_path: string, ram_src: string) -> bool) {
	_studio.bodin_sandbox_cb = cb
}

set_sandbox_mode :: proc(enabled: bool) {
	_ensure_zoom_init()
	_studio.sandbox_mode = enabled
}

register_sandbox_toggle_hook :: proc(cb: proc(enabled: bool)) {
	_studio.sandbox_toggle_cb = cb
}

// Draws the live runtime Sandbox Fault Banner whenever a script triggered a caught panic/VEH fault.
draw_sandbox_fault_banner :: proc() {
	fault := engine.hot_cartridge_last_sandbox_fault()
	if !fault.has_fault do return
	p := thm.palette()
	im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_error, 0.20))
	if im.BeginChild("##sandbox_fault_banner", {0, 0}, {.Borders, .AutoResizeY}, {.NoScrollbar, .NoScrollWithMouse}) {
		im.AlignTextToFramePadding()
		widgets.text_coloredf(p.status_error, "%s [SANDBOX CAUGHT CRASH] %s() (%s:%d): %s",
			icons.ICON_MD_WARNING, fault.proc_name, filepath.base(fault.file), max(fault.line, 1), fault.reason)
		im.SameLine(0, 10)
		if fault.file != "" && im.SmallButton("Jump to Line##sbf_jmp") {
			open_file_in_studio(fault.file, max(int(fault.line), 1))
			wnd.open("odin_micro_studio")
		}
		im.SameLine(0, 6)
		if im.SmallButton("Re-Arm / Dismiss##sbf_rst") {
			engine.hot_cartridge_clear_faults()
		}
	}
	im.EndChild()
	im.PopStyleColor()
}

// Returns the live in-memory buffer text for an open tab matching `abs_or_rel_path` (if any).
get_open_tab_text :: proc(abs_or_rel_path: string, allocator := context.temp_allocator) -> (text: string, is_open: bool) {
	if abs_or_rel_path == "" do return "", false
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	for &t in _studio.tabs {
		if strings.equal_fold(t.abs_path, norm_abs) {
			disk_like := format_studio_buffer_for_disk(_c_buf_string(t.buf), t.uses_tabs, context.temp_allocator)
			return strings.clone(disk_like, allocator), true
		}
	}
	return "", false
}

// Scrolls an already-open tab to `target_ln` and triggers a soft visual line flash WITHOUT
// moving the text caret or stealing keyboard focus from the Graph Canvas!
scroll_open_tab_to_line_no_focus :: proc(abs_or_rel_path: string, target_ln: int) {
	if abs_or_rel_path == "" || target_ln <= 0 do return
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	for &t in _studio.tabs {
		if engine.paths_equal(t.abs_path, norm_abs) {
			src := _c_buf_string(t.buf)
			ls  := compute_line_starts(src, context.temp_allocator)
			clamped := len(ls) > 0 ? clamp(target_ln, 1, len(ls)) : 1
			t.scroll_line = clamped
			_trigger_line_flash(&_studio.ide, clamped)
			_trigger_line_flash(&_studio.embedded_ide, clamped)
			return
		}
	}
}

@(private = "package")
_mark_tab_dirty :: proc(t: ^_Tab_Doc) {
	if t == nil do return
	t.dirty = true
	_studio.dirty_tabs_rev += 1
}

@(private = "package")
_mark_tab_clean :: proc(t: ^_Tab_Doc) {
	if t == nil || !t.dirty do return
	t.dirty = false
	_studio.dirty_tabs_rev += 1
	_sync_dirty_checker_overlays()
}

// Clears the dirty flag on an open tab matching `abs_or_rel_path` (e.g. after reverting synced RAM text to disk).
clear_tab_dirty :: proc(abs_or_rel_path: string) {
	if abs_or_rel_path == "" do return
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	for &t in _studio.tabs {
		if engine.paths_equal(t.abs_path, norm_abs) {
			_mark_tab_clean(&t)
			return
		}
	}
}

// Updates an already-open Code Studio tab in RAM without writing to disk.
upsert_open_tab_ram_text :: proc(abs_or_rel_path: string, new_src: string, mark_dirty: bool = true) {
	if abs_or_rel_path == "" do return
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	for &t, ti in _studio.tabs {
		if engine.paths_equal(t.abs_path, norm_abs) {
			t.uses_tabs = detect_odin_hard_tabs(new_src)
			_copy_to_c_buf_grow(&t.buf, new_src, STUDIO_MIN_BUF_CAP)
			if mark_dirty do _mark_tab_dirty(&t)
			s := _c_buf_string(t.buf)
			cpos := _clamp_utf8_boundary(s, t.cursor_pos)
			t.cursor_pos = cpos
			// Sync active Piece-Table canvas RAM buffer immediately when this tab is live in either surface!
			if ti == _studio.active_tab {
				_arm_ide_restore(&_studio.ide, s, cpos)
			}
			if _studio.pending_emb_tab_uid == t.uid || (_studio.last_emb_norm != "" && engine.paths_equal(_studio.last_emb_norm, norm_abs)) {
				_arm_ide_restore(&_studio.embedded_ide, s, cpos)
			}
			_ = s
			_ = cpos
			_notify_buffer_edited(s, false, t.pkg_dir, false, t.abs_path)
			return
		}
	}
}

shutdown_studio :: proc() {
	widgets.package_catalog_tree_destroy(&_studio.pkg_tree)
	widgets.package_catalog_tree_destroy(&_studio.emb_pkg_tree)
	_shutdown_intel_async()
	_shutdown_workspace_scan_async()
	// Join background refs search BEFORE tearing down checker semantics and odin_intel index!
	shutdown_format_and_refs()
	shutdown_checker()
	shutdown_autocomplete()
	shutdown_intel_index()
	user_snippets_shutdown()
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for &tab in _studio.tabs {
		delete(tab.title)
		delete(tab.abs_path)
		delete(tab.pkg_dir)
		if tab.paired_bodin != "" do delete(tab.paired_bodin)
		delete(tab.buf)
		if tab.has_saved_canvas {
			cc.canvas_destroy(&tab.saved_canvas)
			tab.has_saved_canvas = false
		}
	}
	if _studio.ide.rename_confirm_new_sym != "" { delete(_studio.ide.rename_confirm_new_sym); _studio.ide.rename_confirm_new_sym = "" }
	if _studio.ide.rename_confirm_active_file != "" { delete(_studio.ide.rename_confirm_active_file); _studio.ide.rename_confirm_active_file = "" }
	for ed in _studio.ide.rename_confirm_edits {
		if ed.file_path != "" do delete(ed.file_path)
		if ed.new_text != "" do delete(ed.new_text)
	}
	delete(_studio.ide.rename_confirm_edits)
	_studio.ide.rename_confirm_edits = nil
	delete(_studio.tabs)
	for k, v in _studio.hot_doc_cache {
		delete(k)
		delete(v)
	}
	delete(_studio.hot_doc_cache)
	if _studio.last_emb_arg    != "" do delete(_studio.last_emb_arg)
	if _studio.last_emb_norm   != "" do delete(_studio.last_emb_norm)
	if _studio.refactor_notice != "" do delete(_studio.refactor_notice)
	_studio.refactor_notice = ""
	_clear_ide_pending_restore(&_studio.ide)
	_free_ide_surface_cache(&_studio.ide)
	_clear_ide_pending_restore(&_studio.embedded_ide)
	_free_ide_surface_cache(&_studio.embedded_ide)
	if _studio.outline_arena_init {
		mem.dynamic_arena_destroy(&_studio.outline_arena)
	}
	for f in _studio.discovered_files do delete(f)
	delete(_studio.discovered_files)
	delete(_studio.discovered_is_engine)
	for i in 0 ..< _studio.nav_len {
		if _studio.nav_stack[i].abs_path != "" do delete(_studio.nav_stack[i].abs_path)
	}
	_studio = {}

	_clear_scoped_state(&_scoped)
	if len(_scoped.buf) > 0 do delete(_scoped.buf)
	delete(_scoped.pins)
	_scoped = {}

	_clear_scoped_state(&_emb_scoped)
	if len(_emb_scoped.buf) > 0 do delete(_emb_scoped.buf)
	delete(_emb_scoped.pins)
	_emb_scoped = {}
}
MAX_IDE_BUF_CAP :: 256 * 1024 * 1024

@(private = "package")
_ensure_buf_capacity :: proc(buf: ^[]byte, min_bytes: int, min_cap: int = STUDIO_MIN_BUF_CAP) {
	if buf == nil do return
	needed := min(max(min_bytes + 4096, min_cap, 1024), MAX_IDE_BUF_CAP)
	if len(buf^) >= needed do return
	new_cap := min(max(len(buf^) * 2, needed, min_cap), MAX_IDE_BUF_CAP)
	if new_cap <= len(buf^) do return
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	new_buf := make([]byte, new_cap)
	if len(buf^) > 0 {
		old_str := widgets.buf_str(buf^)
		n := min(len(old_str), new_cap - 1)
		copy(new_buf[:n], old_str[:n])
		new_buf[n] = 0
		delete(buf^)
	}
	buf^ = new_buf
	context.allocator = prev_alloc
}

// Handles ImGui `.CallbackResize` safely: grows `buf` only when the requested
// size (or NUL-terminated text length) actually exceeds `len(buf^)`, preventing
// exponential per-keystroke reallocation and `i32` `BufSize` overflow.
handle_ide_buf_resize :: proc(
	buf:                ^[]byte,
	buf_text_len:       int,
	requested_buf_size: int,
	min_cap:            int = STUDIO_MIN_BUF_CAP,
) -> (new_ptr: cstring, new_size: i32) {
	if buf == nil do return nil, 0
	required := max(buf_text_len + 1, requested_buf_size, 1)
	if len(buf^) == 0 || required > len(buf^) {
		_ensure_buf_capacity(buf, required, min_cap)
	}
	if len(buf^) == 0 do return nil, 0
	if buf_text_len >= 0 && buf_text_len < len(buf^) {
		buf^[buf_text_len] = 0
	} else {
		buf^[len(buf^) - 1] = 0
	}
	_g_studio_buf_write_gen += 1
	safe_cap := min(len(buf^), int(max(i32)))
	return cstring(raw_data(buf^)), i32(safe_cap)
}

// Normalizes `\t` -> 4 spaces and `\r\n` -> `\n` while adjusting `cursor_pos` ONLY for bytes
// strictly BEFORE `cursor_pos` (never adding offsets for tabs/CRs that appear after the caret!).
normalize_tabs_preserving_cursor :: proc(
	src:        string,
	cursor_pos: int,
	allocator   := context.temp_allocator,
) -> (
	norm:       string,
	new_cursor: int,
) {
	c := clamp(cursor_pos, 0, len(src))
	sb := strings.builder_make(0, len(src) + 32, allocator)
	out_c := 0
	for i := 0; i < len(src); i += 1 {
		b := src[i]
		if b == '\r' {
			continue
		}
		if b == '\t' {
			strings.write_string(&sb, "    ")
			if i < c do out_c += 4
		} else {
			strings.write_byte(&sb, b)
			if i < c do out_c += 1
		}
	}
	res := strings.to_string(sb)
	return res, _clamp_utf8_boundary(res, out_c)
}

// Counts non-string, non-comment occurrences of a paired delimiter (`open_ch`, `close_ch`) in Odin source.
@(private = "file")
_count_code_delim_pair :: proc(src: string, open_ch, close_ch: byte) -> (open_cnt, close_cnt: int) {
	in_dq, in_sq, in_raw, in_line_cmt := false, false, false, false
	blk_depth := 0
	for i := 0; i < len(src); i += 1 {
		ch := src[i]
		if in_line_cmt {
			if ch == '\n' do in_line_cmt = false
			continue
		}
		if blk_depth > 0 {
			if ch == '/' && i + 1 < len(src) && src[i + 1] == '*' {
				blk_depth += 1
				i += 1
			} else if ch == '*' && i + 1 < len(src) && src[i + 1] == '/' {
				blk_depth -= 1
				i += 1
			}
			continue
		}
		if in_raw {
			if ch == '`' do in_raw = false
			continue
		}
		if in_dq {
			if ch == '\\' && i + 1 < len(src) {
				i += 1
			} else if ch == '"' || ch == '\n' {
				in_dq = false
			}
			continue
		}
		if in_sq {
			if ch == '\\' && i + 1 < len(src) {
				i += 1
			} else if ch == '\'' || ch == '\n' {
				in_sq = false
			}
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '/' {
			in_line_cmt = true
			i += 1
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '*' {
			blk_depth = 1
			i += 1
			continue
		}
		if ch == '"'  { in_dq = true; continue }
		if ch == '\'' { in_sq = true; continue }
		if ch == '`'  { in_raw = true; continue }
		if ch == open_ch  do open_cnt += 1
		if ch == close_ch do close_cnt += 1
	}
	return open_cnt, close_cnt
}

// Scans Odin lexical state strictly BEFORE `target_idx` so auto-close knows whether the character
// just typed at `target_idx` lies inside a comment, raw string, rune literal, or double-quoted string.
@(private = "file")
_lexical_state_before_index :: proc(src: string, target_idx: int) -> (in_comment: bool, in_dquote: bool, in_squote: bool, in_raw: bool) {
	lim := clamp(target_idx, 0, len(src))
	in_line_cmt := false
	blk_depth   := 0
	for i := 0; i < lim; i += 1 {
		ch := src[i]
		if in_line_cmt {
			if ch == '\n' do in_line_cmt = false
			continue
		}
		if blk_depth > 0 {
			if ch == '/' && i + 1 < lim && src[i + 1] == '*' {
				blk_depth += 1
				i += 1
			} else if ch == '*' && i + 1 < lim && src[i + 1] == '/' {
				blk_depth -= 1
				i += 1
			}
			continue
		}
		if in_raw {
			if ch == '`' do in_raw = false
			continue
		}
		if in_dquote {
			if ch == '\\' && i + 1 < lim {
				i += 1
			} else if ch == '"' || ch == '\n' {
				in_dquote = false
			}
			continue
		}
		if in_squote {
			if ch == '\\' && i + 1 < lim {
				i += 1
			} else if ch == '\'' || ch == '\n' {
				in_squote = false
			}
			continue
		}
		if ch == '/' && i + 1 < lim && src[i + 1] == '/' {
			in_line_cmt = true
			i += 1
			continue
		}
		if ch == '/' && i + 1 < lim && src[i + 1] == '*' {
			blk_depth = 1
			i += 1
			continue
		}
		if ch == '"'  { in_dquote = true; continue }
		if ch == '\'' { in_squote = true; continue }
		if ch == '`'  { in_raw    = true; continue }
	}
	return in_line_cmt || blk_depth > 0, in_dquote, in_squote, in_raw
}

// Balance-aware auto-close guard: prevents inserting a stray duplicate `}`/`)`/`]` when the user
// is repairing a broken header whose matching closing delimiter already exists later in the file,
// AND never triggers inside comments, rune literals, or string literals!
should_auto_close_delim :: proc(src_after_open: string, cursor_pos: int, open_ch, close_ch: byte) -> bool {
	cpos := clamp(cursor_pos, 0, len(src_after_open))
	if cpos <= 0 do return false
	at_boundary := cpos >= len(src_after_open) ||
		src_after_open[cpos] == ' '  || src_after_open[cpos] == '\t' ||
		src_after_open[cpos] == '\n' || src_after_open[cpos] == '\r' ||
		src_after_open[cpos] == ')'  || src_after_open[cpos] == ']'  ||
		src_after_open[cpos] == '}'  || src_after_open[cpos] == ','  ||
		src_after_open[cpos] == ';'
	if !at_boundary do return false

	in_cmt, in_dq, in_sq, in_raw := _lexical_state_before_index(src_after_open, cpos - 1)
	if in_cmt || in_sq || in_raw do return false

	if open_ch == '"' && close_ch == '"' {
		// If we were already inside a double-quoted string before `cpos - 1`, this `"` closed it -> don't auto-close.
		// Otherwise this `"` just opened a brand-new string literal in normal code -> auto-close!
		return !in_dq
	}
	if in_dq do return false

	open_cnt, close_cnt := _count_code_delim_pair(src_after_open, open_ch, close_ch)
	// Only insert a matching closer if the just-typed opener created a surplus of openers!
	return open_cnt > close_cnt
}

// Balance-aware smart over-type check when the user types `)` / `]` / `}` right before an
// already-present identical closing delimiter (returns true only when closing count exceeds openers).
should_overtype_closing_delim :: proc(src_after_close: string, cursor_pos: int, close_ch: byte) -> bool {
	cpos := clamp(cursor_pos, 0, len(src_after_close))
	if cpos >= len(src_after_close) || src_after_close[cpos] != close_ch do return false
	open_ch: byte = 0
	switch close_ch {
	case ')': open_ch = '('
	case '}': open_ch = '{'
	case ']': open_ch = '['
	case: return false
	}
	open_cnt, close_cnt := _count_code_delim_pair(src_after_close, open_ch, close_ch)
	return close_cnt > open_cnt
}

// Detects whether an Odin source file uses leading hard `\t` characters for indentation.
detect_odin_hard_tabs :: proc(src: string) -> bool {
	line_start := true
	for i := 0; i < len(src); i += 1 {
		b := src[i]
		if line_start {
			if b == '\t' do return true
			if b != ' ' && b != '\r' && b != '\n' {
				line_start = false
			}
		}
		if b == '\n' {
			line_start = true
		}
	}
	return false
}

// Restores leading `\t` hard tabs on save when `uses_tabs` is true, without corrupting
// lines inside raw backtick multiline string literals.
format_studio_buffer_for_disk :: proc(buf_str: string, uses_tabs: bool, allocator := context.temp_allocator) -> string {
	if !uses_tabs || len(buf_str) == 0 do return buf_str
	sb := strings.builder_make(0, len(buf_str), allocator)
	i := 0
	in_raw_str := false
	block_comment_depth := 0
	for i < len(buf_str) {
		line_end := i
		for line_end < len(buf_str) && buf_str[line_end] != '\n' {
			line_end += 1
		}
		line := buf_str[i:line_end]
		if in_raw_str || block_comment_depth > 0 {
			strings.write_string(&sb, line)
		} else {
			k := 0
			for k + 4 <= len(line) && line[k:k + 4] == "    " {
				strings.write_byte(&sb, '\t')
				k += 4
			}
			strings.write_string(&sb, line[k:])
		}
		if line_end < len(buf_str) && buf_str[line_end] == '\n' {
			strings.write_byte(&sb, '\n')
		}
		// Advance lexical state to know whether the next line begins inside a raw backtick literal.
		j := 0
		in_dquote := false
		in_squote := false
		for j < len(line) {
			ch := line[j]
			if in_raw_str {
				if ch == '`' do in_raw_str = false
				j += 1
				continue
			}
			if block_comment_depth > 0 {
				if ch == '/' && j + 1 < len(line) && line[j + 1] == '*' {
					block_comment_depth += 1
					j += 2
					continue
				}
				if ch == '*' && j + 1 < len(line) && line[j + 1] == '/' {
					block_comment_depth -= 1
					j += 2
					continue
				}
				j += 1
				continue
			}
			if in_dquote {
				if ch == '\\' && j + 1 < len(line) {
					j += 2
					continue
				}
				if ch == '"' do in_dquote = false
				j += 1
				continue
			}
			if in_squote {
				if ch == '\\' && j + 1 < len(line) {
					j += 2
					continue
				}
				if ch == '\'' do in_squote = false
				j += 1
				continue
			}
			if ch == '/' && j + 1 < len(line) {
				if line[j + 1] == '/' do break
				if line[j + 1] == '*' {
					block_comment_depth += 1
					j += 2
					continue
				}
			}
			if ch == '`' {
				in_raw_str = true
			} else if ch == '"' {
				in_dquote = true
			} else if ch == '\'' {
				in_squote = true
			}
			j += 1
		}
		i = line_end + 1
	}
	return strings.to_string(sb)
}

@(private = "package")
_copy_to_c_buf_grow :: proc(dst: ^[]byte, text: string, min_cap: int = STUDIO_MIN_BUF_CAP) {
	// Native `code_canvas` renders literal `\t` directly at visual tab stops, so preserve
	// every `\t` byte verbatim (only normalize Windows CRLF -> LF for clean offsets).
	clean, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	_ensure_buf_capacity(dst, len(clean) + 1, min_cap)
	widgets.buf_set(dst^, clean)
	_g_studio_buf_write_gen += 1
}

@(private)
_c_buf_string :: #force_inline proc(buf: []byte) -> string {
	return widgets.buf_str(buf)
}

@(private)
_norm_slashes_alloc :: proc(s: string, allocator: mem.Allocator) -> string {
	res, was_alloc := strings.replace_all(s, "\\", "/", allocator)
	if !was_alloc {
		return strings.clone(s, allocator)
	}
	return res
}

@(private = "package")
_sync_dirty_checker_overlays :: proc() {
	list := make([dynamic]Dirty_File_Overlay, 0, len(_studio.tabs), context.temp_allocator)
	for &t in _studio.tabs {
		if !t.dirty || t.abs_path == "" do continue
		append(&list, Dirty_File_Overlay{
			abs_path = t.abs_path,
			code     = _c_buf_string(t.buf),
			is_bodin = strings.has_suffix(strings.to_lower(t.abs_path, context.temp_allocator), ".bodin"),
		})
	}
	set_checker_dirty_overlays(list[:])
}
@(private = "package")
_notify_buffer_edited :: proc(src: string, is_scoped: bool, pkg_dir: string, force_compiler_now: bool = false, file_abs: string = "") {
	resolved_file := file_abs
	if !is_scoped {
		_studio.dirty_tabs_rev += 1
		if resolved_file == "" && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			if strings.trim_space(src) == "" || odin_source_has_package_decl(src) {
				resolved_file = _studio.tabs[_studio.active_tab].abs_path
			}
		}
		if force_compiler_now && resolved_file != "" {
			invalidate_intel_package_for_file(resolved_file)
		}
		_sync_dirty_checker_overlays()
	}
	submit_async_check(src, is_scoped, pkg_dir, force_compiler_now, resolved_file)
	ac_pkg := is_scoped && pkg_dir == "" ? "haati/hot_scripts" : pkg_dir
	submit_async_autocomplete_index(src, is_scoped, ac_pkg)
}

// Resolves a workspace script/file path against active project, repo_root, and haati/ using forward slashes.
resolve_workspace_path :: proc(abs_or_rel_path: string, allocator := context.temp_allocator) -> string {
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	resolved := abs_or_rel_path
	if !filepath.is_abs(resolved) || !os.exists(resolved) {
		proj_root := engine.active_project_root()
		proj_cand := ""
		if proj_root != "" {
			proj_cand, _ = filepath.join({proj_root, abs_or_rel_path}, context.temp_allocator)
		}
		cand1, _ := filepath.join({repo_root, abs_or_rel_path}, context.temp_allocator)
		cand2, _ := filepath.join({repo_root, "haati", abs_or_rel_path}, context.temp_allocator)
		if proj_cand != "" && os.exists(proj_cand) {
			resolved = proj_cand
		} else if os.exists(cand1) {
			resolved = cand1
		} else if os.exists(cand2) {
			resolved = cand2
		} else if !filepath.is_abs(resolved) && !os.exists(resolved) {
			resolved = proj_cand != "" ? proj_cand : cand1
		}
	}
	return _norm_slashes_alloc(resolved, allocator)
}

// Finds a registered @(hot_proc) entry by exact name.
resolve_hot_proc_info :: proc(proc_name: string) -> (entry: engine.Hot_Proc_Entry, ok: bool) {
	if proc_name == "" do return {}, false
	for he in engine.hot_proc_entries() {
		if he.name == proc_name do return he, true
	}
	return {}, false
}

@(private = "package")
_infer_pkg_dir :: proc(abs_path: string, allocator := context.temp_allocator) -> string {
	norm := _norm_slashes_alloc(abs_path, context.temp_allocator)
	norm_low := core.ascii_to_lower(norm, context.temp_allocator)
	if strings.has_suffix(norm_low, ".bodin") {
		return ""
	}
	if engine.has_active_project() {
		proj_root := _norm_slashes_alloc(engine.active_project_root(), context.temp_allocator)
		proj_root = strings.trim_right(proj_root, "/")
		proj_prefix := strings.concatenate({proj_root, "/"}, context.temp_allocator)
		if len(norm) >= len(proj_prefix) && strings.equal_fold(norm[:len(proj_prefix)], proj_prefix) {
			prev_alloc := context.allocator
			context.allocator = context.temp_allocator
			dir := filepath.dir(norm)
			context.allocator = prev_alloc
			return _norm_slashes_alloc(dir, allocator)
		}
	}
	if idx := strings.index(norm_low, "haati/"); idx >= 0 {
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		dir := filepath.dir(norm[idx:])
		context.allocator = prev_alloc
		return _norm_slashes_alloc(dir, allocator)
	}
	if idx := strings.index(norm_low, "plugins/"); idx >= 0 {
		rel := norm[idx + len("plugins/"):]
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		dir := filepath.dir(rel)
		context.allocator = prev_alloc
		dnorm := _norm_slashes_alloc(dir, context.temp_allocator)
		repo_root := engine.resolve_repo_root(context.temp_allocator)
		pkg_link, _ := filepath.join({repo_root, "haati", "packages", dnorm}, context.temp_allocator)
		if os.is_dir(pkg_link) {
			return fmt.aprintf("haati/packages/%s", dnorm, allocator = allocator)
		}
		return fmt.aprintf("plugins/%s", dnorm, allocator = allocator)
	}
	if filepath.is_abs(norm) {
		prev_alloc := context.allocator
		context.allocator = context.temp_allocator
		dir := filepath.dir(norm)
		context.allocator = prev_alloc
		return _norm_slashes_alloc(dir, allocator)
	}
	return ""
}
@(private = "package")
_studio_stash_active_tab_canvas :: proc(prev_idx: int) {
	if prev_idx >= 0 && prev_idx < len(_studio.tabs) && _studio.ide.canvas_init {
		prev_t := &_studio.tabs[prev_idx]
		if prev_t.has_saved_canvas {
			cc.canvas_destroy(&prev_t.saved_canvas)
		}
		prev_t.saved_canvas              = _studio.ide.canvas
		prev_t.has_saved_canvas          = true
		_studio.ide.canvas               = {}
		_studio.ide.canvas_init          = false
		_studio.ide.canvas_sync_tab_id   = 0
		_studio.ide.canvas_sync_buf_ptr  = nil
		_studio.ide.canvas_sync_buf_cap  = 0
		_studio.ide.canvas_sync_write_gen = 0
	}
	_free_ide_doc_caches(&_studio.ide)
}

@(private = "package")
_studio_restore_tab_canvas :: proc(next_idx: int) -> (had_saved: bool) {
	if next_idx < 0 || next_idx >= len(_studio.tabs) do return false
	next_t := &_studio.tabs[next_idx]
	if _studio.ide.canvas_init {
		cc.canvas_destroy(&_studio.ide.canvas)
		_studio.ide.canvas      = {}
		_studio.ide.canvas_init = false
	}
	_free_ide_doc_caches(&_studio.ide)
	if next_t.has_saved_canvas {
		_studio.ide.canvas                = next_t.saved_canvas
		next_t.saved_canvas               = {}
		next_t.has_saved_canvas           = false
		_studio.ide.canvas_init           = true
		_studio.ide.canvas_sync_tab_id    = u64(next_t.uid)
		_studio.ide.canvas_sync_buf_ptr   = raw_data(next_t.buf)
		_studio.ide.canvas_sync_buf_cap   = len(next_t.buf)
		// Force one text equality check on next frame in case `next_t.buf` was modified externally while inactive.
		_studio.ide.canvas_sync_write_gen = 0
		return true
	}
	return false
}

open_file_in_studio :: proc(abs_or_rel_path: string, jump_line: int = 0) -> bool {
	_ensure_zoom_init()
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)

	for &t, idx in _studio.tabs {
		if engine.paths_equal(t.abs_path, norm_abs) {
			was_active := (_studio.active_tab == idx)
			if !was_active && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
				prev_t := &_studio.tabs[_studio.active_tab]
				prev_t.cursor_pos = _studio.ide.cursor_pos
				prev_t.scroll_y   = _studio.ide.last_scroll_y
				_studio_stash_active_tab_canvas(_studio.active_tab)
			}
			_studio.active_tab = idx
			_studio.request_tab_select = idx
			had_saved := false
			if !was_active {
				_reset_ide_transient_state_on_tab_switch(&_studio.ide)
				had_saved = _studio_restore_tab_canvas(idx)
			}
			if jump_line > 0 {
				_jump_to_tab_line(&t, jump_line)
			} else if !was_active {
				if !had_saved {
					_studio.ide.cmd_jump_offset = _clamp_utf8_boundary(_c_buf_string(t.buf), t.cursor_pos)
				}
				_studio.ide.pending_scroll_y     = t.scroll_y
				_studio.ide.has_pending_scroll_y = true
			}
			if !was_active {
				if im.GetCurrentContext() != nil do im.ClearActiveID()
				_notify_buffer_edited(_c_buf_string(t.buf), false, t.pkg_dir, false, t.abs_path)
			}
			return true
		}
	}

	raw, rerr := os.read_entire_file(norm_abs, context.temp_allocator)
	if rerr != nil do return false
	if engine.vg_is_bodin_v3_bytes(raw) {
		sib := engine.vg_bodin_sibling_odin_path(norm_abs, context.temp_allocator)
		if sib != "" && os.exists(sib) {
			return open_file_in_studio(sib, jump_line)
		}
		return false
	}

	pkg_dir := _infer_pkg_dir(norm_abs, context.temp_allocator)
	base_name := filepath.base(norm_abs)
	paired_bodin_path := ""
	lo_abs := strings.to_lower(norm_abs, context.temp_allocator)
	if strings.has_suffix(lo_abs, ".odin") && !strings.has_suffix(lo_abs, "_mhgraph_generated.odin") {
		cand := fmt.tprintf("%s.bodin", norm_abs[:len(norm_abs) - 5])
		if os.exists(cand) {
			paired_bodin_path = cand
		}
	}

	raw_str := string(raw)
	uses_tabs := detect_odin_hard_tabs(raw_str)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	buf: []byte
	_copy_to_c_buf_grow(&buf, raw_str, STUDIO_MIN_BUF_CAP)
	s := _c_buf_string(buf)
	tab_uid := max(_studio.next_tab_uid, 1)
	_studio.next_tab_uid = tab_uid + 1
	new_tab := _Tab_Doc{
		uid            = tab_uid,
		title          = strings.clone(base_name),
		abs_path       = strings.clone(norm_abs),
		pkg_dir        = strings.clone(pkg_dir),
		paired_bodin   = paired_bodin_path != "" ? strings.clone(paired_bodin_path) : "",
		paired_checked = true,
		buf            = buf,
		dirty          = false,
		uses_tabs      = uses_tabs,
		scroll_line    = jump_line,
	}
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		prev_t := &_studio.tabs[_studio.active_tab]
		prev_t.cursor_pos = _studio.ide.cursor_pos
		prev_t.scroll_y   = _studio.ide.last_scroll_y
		_studio_stash_active_tab_canvas(_studio.active_tab)
	}
	append(&_studio.tabs, new_tab)
	_studio.dirty_tabs_rev += 1
	_studio.active_tab = len(_studio.tabs) - 1
	_studio.request_tab_select = _studio.active_tab
	if im.GetCurrentContext() != nil do im.ClearActiveID()
	_clear_ide_pending_restore(&_studio.ide)
	_free_ide_surface_cache(&_studio.ide)
	_studio.ide = {ac_dismissed_pos = -1, ac_hovered_idx = -1, cmd_jump_offset = -1}
	if jump_line > 0 {
		_jump_to_tab_line(&_studio.tabs[_studio.active_tab], jump_line)
	} else {
		_studio.ide.has_pending_scroll_y = true
		_studio.ide.pending_scroll_y     = 0.0
	}
	_notify_buffer_edited(s, false, pkg_dir, false, _studio.tabs[_studio.active_tab].abs_path)
	return true
}

@(private = "file")
_HTDTB_MAGIC :: "HTDTB001"
@(private = "file")
_HTDTB_VER   :: u32(1)

// Serializes raw unsaved Code Studio buffers into zero-JSON binary `HTDTB001` for the Wolf Guard RAM Vault.
export_dirty_tabs_bin :: proc(allocator := context.temp_allocator) -> []byte {
	count: u32 = 0
	est_sz := 16
	for &t in _studio.tabs {
		if !t.dirty || t.abs_path == "" do continue
		count += 1
		est_sz += 12 + len(t.abs_path) + len(_c_buf_string(t.buf))
	}
	if count == 0 do return nil

	buf := make([dynamic]u8, 0, est_sz, allocator)
	put_u32 :: proc(b: ^[dynamic]u8, v: u32) {
		tmp: [4]u8
		endian.put_u32(tmp[:], .Little, v)
		append(b, ..tmp[:])
	}
	append(&buf, ..transmute([]u8)string(_HTDTB_MAGIC))
	put_u32(&buf, _HTDTB_VER)
	put_u32(&buf, count)
	for &t in _studio.tabs {
		if !t.dirty || t.abs_path == "" do continue
		content := _c_buf_string(t.buf)
		put_u32(&buf, u32(len(t.abs_path)))
		append(&buf, ..transmute([]u8)t.abs_path)
		put_u32(&buf, u32(len(content)))
		if len(content) > 0 do append(&buf, ..transmute([]u8)content)
		append(&buf, t.uses_tabs ? u8(1) : u8(0))
	}
	return buf[:]
}

// Restores unsaved Code Studio buffers recovered from the Wolf Guard Kernel RAM Vault (`HTDTB001` binary).
restore_dirty_tabs_bin :: proc(raw_bin: []byte) -> int {
	if len(raw_bin) < len(_HTDTB_MAGIC) + 8 do return 0
	if string(raw_bin[:len(_HTDTB_MAGIC)]) != _HTDTB_MAGIC do return 0
	get_u32 :: proc(d: []u8, off: ^int) -> (u32, bool) {
		if off^ + 4 > len(d) do return 0, false
		v, ok := endian.get_u32(d[off^ : off^ + 4], .Little)
		if !ok do return 0, false
		off^ += 4
		return v, true
	}
	off := len(_HTDTB_MAGIC)
	ver, ok_v := get_u32(raw_bin, &off)
	cnt, ok_c := get_u32(raw_bin, &off)
	if !ok_v || !ok_c || ver != _HTDTB_VER || cnt == 0 || cnt > 256 do return 0

	restored := 0
	for _ in 0 ..< cnt {
		plen, ok_p := get_u32(raw_bin, &off)
		if !ok_p || off + int(plen) > len(raw_bin) do break
		abs_path := string(raw_bin[off : off + int(plen)])
		off += int(plen)

		clen, ok_cl := get_u32(raw_bin, &off)
		if !ok_cl || off + int(clen) + 1 > len(raw_bin) do break
		content := string(raw_bin[off : off + int(clen)])
		off += int(clen)

		uses_tabs := raw_bin[off] != 0
		off += 1

		if abs_path == "" do continue
		if open_file_in_studio(abs_path, 1) {
			norm_abs := resolve_workspace_path(abs_path, context.temp_allocator)
			for &t in _studio.tabs {
				if strings.equal_fold(t.abs_path, norm_abs) {
					t.uses_tabs = uses_tabs
					_copy_to_c_buf_grow(&t.buf, content, STUDIO_MIN_BUF_CAP)
					t.dirty = true
					restored += 1
					break
				}
			}
		}
	}
	if restored > 0 {
		_studio.dirty_tabs_rev += 1
		_sync_dirty_checker_overlays()
	}
	return restored
}

// Back-compat aliases (zero JSON — backed directly by binary `HTDTB001`).
export_dirty_tabs_json  :: export_dirty_tabs_bin
restore_dirty_tabs_json :: restore_dirty_tabs_bin

// Returns an explicit red `UNSAFE:` hover explanation for low-level Odin pointer/memory primitives.
odin_ident_unsafe_warning :: proc(ident: string) -> cstring {
	switch ident {
	case "rawptr", "uintptr":
		return "Untyped memory address bypassing Odin type & bounds checks. Dereferencing nil (< 0x10000), freed memory, or casting to a mismatched struct size causes access violations or silent heap corruption (0xC0000374) across the host editor."
	case "transmute":
		return "Reinterprets raw bit patterns with zero runtime validation. Transmuting mismatched sizes, slice headers, or integers to pointers can corrupt memory or fault on dereference."
	case "raw_data":
		return "Extracts an unguarded base multi-pointer without length bounds. Writing past len() corrupts adjacent heap allocations."
	case "ptr_offset", "ptr_add", "ptr_sub":
		return "Unchecked pointer arithmetic. Offsetting outside an allocation's bounds reads/writes arbitrary heap memory with no bounds panic."
	case "free", "free_all":
		return "Manual deallocation. Freeing memory while another variable, slice, or component holds a pointer to it creates a use-after-free crash."
	case "mem_copy", "mem_zero", "copy", "volatile_store":
		return "Raw memory mutation. Mismatched byte sizes or unmapped destination pointers bypass bounds checks and can overwrite engine/Vulkan state."
	}
	return nil
}
@(private = "package")
_studio_zoom_val :: #force_inline proc() -> f32 {
	_ensure_zoom_init()
	return _studio.code_zoom
}
has_dirty_hot_buffers :: proc() -> bool {
	if _scoped.open && _scoped_is_saveable() && _scoped.dirty do return true
	if _emb_scoped.open && !_emb_scoped.read_only && _emb_scoped.dirty do return true
	for &tb in _studio.tabs {
		if tb.dirty do return true
	}
	return false
}

// Finds the currently prioritized tab for F7 Sandbox Mode (prefers live Embedded Blueprint tab when focused/dirty).
@(private = "package")
_sandbox_target_tab :: proc() -> ^_Tab_Doc {
	emb_tab: ^_Tab_Doc = nil
	if _studio.pending_emb_tab_uid != 0 {
		for &tb in _studio.tabs {
			if tb.uid == _studio.pending_emb_tab_uid { emb_tab = &tb; break }
		}
	}
	if emb_tab == nil && _studio.last_emb_norm != "" {
		for &tb in _studio.tabs {
			if engine.paths_equal(tb.abs_path, _studio.last_emb_norm) { emb_tab = &tb; break }
		}
	}
	act_tab: ^_Tab_Doc = nil
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		act_tab = &_studio.tabs[_studio.active_tab]
	}
	if emb_tab != nil && (_studio.emb_full_focused || emb_tab.dirty) && (act_tab == nil || !act_tab.dirty || _studio.emb_full_focused) {
		return emb_tab
	}
	if act_tab != nil do return act_tab
	return emb_tab
}

// Flushes unsaved Scoped Micro-IDE or open Code Studio `.odin`/`.bodin` tabs and triggers
// instant VM sync (for `.bodin`) or native SHM Rebuild & Relaunch (zero DLLs).
flush_and_trigger_hot_swap :: proc() -> bool {
	if _scoped.open && !_scoped.read_only && _scoped.dirty && _scoped_is_saveable() {
		_commit_scoped_popup(true)
		return true
	}
	if _studio.sandbox_mode {
		// Prioritize the active/embedded Blueprint tab in RAM without writing to disk.
		if t := _sandbox_target_tab(); t != nil && _studio.bodin_sandbox_cb != nil {
			lo_p := strings.to_lower(t.abs_path, context.temp_allocator)
			is_script_tab := strings.has_suffix(lo_p, ".bodin") || strings.has_suffix(lo_p, ".odin")
			if is_script_tab {
				ram_src := format_studio_buffer_for_disk(_c_buf_string(t.buf), t.uses_tabs, context.temp_allocator)
				if _studio.bodin_sandbox_cb(t.abs_path, ram_src) do return true
			}
		}
		// Fallback: check any other dirty Blueprint tab before flushing disk files.
		if _studio.bodin_sandbox_cb != nil {
			for &tb in _studio.tabs {
				if !tb.dirty do continue
				lo_p := strings.to_lower(tb.abs_path, context.temp_allocator)
				if strings.has_suffix(lo_p, ".bodin") || strings.has_suffix(lo_p, ".odin") {
					ram_src := format_studio_buffer_for_disk(_c_buf_string(tb.buf), tb.uses_tabs, context.temp_allocator)
					if _studio.bodin_sandbox_cb(tb.abs_path, ram_src) do return true
				}
			}
		}
		// Active tab is NOT the live RAM Blueprint sandbox (e.g. a native `.odin` game/engine script):
		// NEVER leave dirty `.odin` buffers unsaved on F7 or `relaunch_request()` will rebuild stale disk code!
	}

	// Safety guard: if multiple dirty `.odin` tabs exist (or any dirty `.odin` tab is NOT the
	// currently visible active tab), NEVER silently overwrite background/hidden tabs on F7 —
	// let `relaunch_request()` prompt with the exact unsaved filenames so nothing gets baked by surprise!
	dirty_odin_cnt := 0
	has_inactive_dirty_odin := false
	studio_visible := wnd.is_open("odin_micro_studio")
	for &tb, ti in _studio.tabs {
		if !tb.dirty || is_protected_readonly_script_path(tb.abs_path) do continue
		low_p := strings.to_lower(tb.abs_path, context.temp_allocator)
		if !strings.has_suffix(low_p, ".bodin") {
			dirty_odin_cnt += 1
			if !studio_visible || ti != _studio.active_tab {
				has_inactive_dirty_odin = true
			}
		}
	}
	if has_inactive_dirty_odin || dirty_odin_cnt > 1 {
		return false
	}

	saved_bodin_paths := make([dynamic]string, 0, 4, context.temp_allocator)
	saved_any_odin := false
	write_failed := false
	failed_title := ""
	for &tb in _studio.tabs {
		if !tb.dirty do continue
		if is_protected_readonly_script_path(tb.abs_path) do continue
		low_p := strings.to_lower(tb.abs_path, context.temp_allocator)
		is_bodin_tab := strings.has_suffix(low_p, ".bodin")
		has_paired_bodin := tb.paired_bodin != ""
		if !has_paired_bodin && !is_bodin_tab && strings.has_suffix(low_p, ".odin") {
			cand_b := fmt.tprintf("%s.bodin", tb.abs_path[:len(tb.abs_path) - 5])
			if os.exists(cand_b) do has_paired_bodin = true
		}
		disk_src := format_studio_buffer_for_disk(_c_buf_string(tb.buf), tb.uses_tabs, context.temp_allocator)
		if engine.os_write_file_atomic(tb.abs_path, transmute([]u8)disk_src) {
			_mark_tab_clean(&tb)
			if is_bodin_tab || has_paired_bodin {
				append(&saved_bodin_paths, tb.abs_path)
			}
			if !is_bodin_tab {
				saved_any_odin = true
			}
		} else {
			write_failed = true
			if failed_title == "" do failed_title = tb.title
		}
	}
	if write_failed {
		if _studio.refactor_notice != "" do delete(_studio.refactor_notice, runtime.default_allocator())
		_studio.refactor_notice        = fmt.aprintf("Failed to save '%s' — aborting hot-swap/rebuild.", failed_title, allocator = runtime.default_allocator())
		_studio.refactor_notice_is_err = true
		_studio.refactor_notice_until  = im.GetTime() + 6.0
		return true
	}
	if saved_any_odin {
		engine.proc_catalog_refresh_async()
	}
	handled := false
	if len(saved_bodin_paths) > 0 && _studio.bodin_saved_cb != nil {
		for bp in saved_bodin_paths {
			_studio.bodin_saved_cb(bp, !saved_any_odin)
		}
		handled = true
	}
	if saved_any_odin && _studio.relaunch_cb != nil {
		_studio.native_rebuild_needed = true
		_studio.relaunch_cb()
		return true
	}
	return handled
}
// Forces an already-open tab for `abs_or_rel_path` to reload cleanly from disk (used after Blueprint bake!).
reload_file_tab_from_disk :: proc(abs_or_rel_path: string) {
	norm_abs := resolve_workspace_path(abs_or_rel_path, context.temp_allocator)
	for &t in _studio.tabs {
		if engine.paths_equal(t.abs_path, norm_abs) {
			if raw, err := os.read_entire_file(norm_abs, context.temp_allocator); err == nil {
				raw_str := string(raw)
				t.uses_tabs = detect_odin_hard_tabs(raw_str)
				_copy_to_c_buf_grow(&t.buf, raw_str, STUDIO_MIN_BUF_CAP)
				_mark_tab_clean(&t)
				s := _c_buf_string(t.buf)
				_ = s
				_notify_buffer_edited(s, false, t.pkg_dir, false, t.abs_path)
			}
			return
		}
	}
}
// Captures the live embedded Odin IDE buffer, caret, autocomplete popup & diagnostic state for `F9` flight captures.
capture_active_ide_snapshot :: proc(allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 2048, allocator)
	fmt.sbprintf(&b, "[CodeStudio] initialized=%v open_tabs=%d active_tab=%d scoped_open=%v\n",
		_studio.initialized, len(_studio.tabs), _studio.active_tab, _scoped.open)

	src := ""
	ide := &_studio.ide
	if _scoped.open && _scoped.focused {
		fmt.sbprintf(&b, "Active Surface: Scoped Popup (%q, dirty=%v, file=%q)\n",
			_scoped.title, _scoped.dirty, _scoped.backing_file_abs)
		src = _c_buf_string(_scoped.buf)
		ide = &_scoped.ide
	} else if _studio.emb_full_focused && _studio.last_emb_norm != "" {
		ide = &_studio.embedded_ide
		found_emb := false
		for &tab in _studio.tabs {
			if engine.paths_equal(tab.abs_path, _studio.last_emb_norm) {
				fmt.sbprintf(&b, "Active Surface: Embedded Blueprint Odin Code (%q, path=%q, dirty=%v)\n",
					tab.title, tab.abs_path, tab.dirty)
				src = _c_buf_string(tab.buf)
				found_emb = true
				break
			}
		}
		if !found_emb {
			strings.write_string(&b, "Active Surface: Embedded Blueprint Odin Code (<no matching tab>)\n")
		}
	} else if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		tab := &_studio.tabs[_studio.active_tab]
		fmt.sbprintf(&b, "Active Tab: %q path=%q dirty=%v bodin=%q\n",
			tab.title, tab.abs_path, tab.dirty, tab.paired_bodin)
		src = _c_buf_string(tab.buf)
	} else {
		strings.write_string(&b, "Active Tab: <none>\n")
	}

	fmt.sbprintf(&b, "Caret: offset=%d line=%d col=%d | AC: open=%v sel=%d cached=%d\n",
		ide.cursor_pos, ide.caret_line, ide.caret_col, ide.ac_open, ide.ac_selected_idx, len(ide.ac_cache_items))
	if len(ide.ac_cache_items) > 0 {
		lim := min(len(ide.ac_cache_items), 8)
		strings.write_string(&b, "AC Top Items:")
		for i in 0 ..< lim {
			fmt.sbprintf(&b, " [%d]=%q", i, ide.ac_cache_items[i].label)
		}
		strings.write_byte(&b, '\n')
	}

	chk_st := read_checker_snapshot(context.temp_allocator)
	fmt.sbprintf(&b, "Diagnostics: total=%d stage=%v\n", len(chk_st.diagnostics), chk_st.stage)
	dlim := min(len(chk_st.diagnostics), 20)
	for i in 0 ..< dlim {
		d := chk_st.diagnostics[i]
		fmt.sbprintf(&b, "  [%s] %s:%d:%d: %s\n", d.is_warning ? "WARN" : "ERR", d.file, d.line, d.column, d.message)
	}

	if len(src) > 0 {
		// Dump up to 2,048 bytes centered around the active caret for exact reproduction (UTF-8 boundary safe)
		cpos := _clamp_utf8_boundary(src, ide.cursor_pos)
		s0 := _clamp_utf8_boundary(src, max(cpos - 1024, 0))
		s1 := _clamp_utf8_boundary(src, min(cpos + 1024, len(src)))
		if s1 < s0 do s1 = s0
		fmt.sbprintf(&b, "\n--- Active Buffer Excerpt [%d..%d / %d bytes] ---\n%s\n", s0, s1, len(src), src[s0:s1])
	}
	return strings.to_string(b)
}
