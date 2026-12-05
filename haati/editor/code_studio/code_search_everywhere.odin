package code_studio

// =============================================================================
// SEARCH EVERYWHERE (`Ctrl+T`), LIVE PLAY HOVER & CODELENS (`code_search_everywhere.odin`)
// =============================================================================

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import im "haati:external/odin-imgui"

// =============================================================================
// 1. Live Play-Mode `State` Hover & Blueprint Provider Hooks (Zero Package Cycle)
// =============================================================================

Live_State_Hover_Provider_Fn :: #type proc(ident, receiver: string, allocator: mem.Allocator) -> (val_str: string, ok: bool)
Blueprint_List_Provider_Fn    :: #type proc(allocator: mem.Allocator) -> []string
Open_Blueprint_Hook_Fn        :: #type proc(rel_path: string) -> bool

@(private = "file")
_live_hover_cb: Live_State_Hover_Provider_Fn
@(private = "file")
_bp_list_cb: Blueprint_List_Provider_Fn
@(private = "file")
_open_bp_cb: Open_Blueprint_Hook_Fn

set_live_state_hover_provider :: proc(cb: Live_State_Hover_Provider_Fn) {
	_live_hover_cb = cb
}

set_blueprint_search_hooks :: proc(list_cb: Blueprint_List_Provider_Fn, open_cb: Open_Blueprint_Hook_Fn) {
	_bp_list_cb = list_cb
	_open_bp_cb = open_cb
}

query_live_state_hover_value :: proc(ident, receiver: string, allocator := context.temp_allocator) -> (val_str: string, ok: bool) {
	if _live_hover_cb == nil || ident == "" do return "", false
	return _live_hover_cb(ident, receiver, allocator)
}

// =============================================================================
// 2. Search Everywhere Modal (`Ctrl+T` or Double-Shift within 320 ms)
// =============================================================================

Search_Everywhere_Tab :: enum u8 {
	All        = 0,
	Files      = 1,
	Symbols    = 2,
	Blueprints = 3,
	Commands   = 4,
}

Search_Everywhere_Hit :: struct {
	kind:     Search_Everywhere_Tab,
	title:    string,
	subtitle: string,
	action:   string, // filepath, symbol/cmd id, etc.
	line:     int,
	score:    int,
}

@(private = "file")
_Search_Everywhere_State :: struct {
	open:            bool,
	just_opened:     bool,
	active_tab:      Search_Everywhere_Tab,
	query_buf:       [128]byte,
	selected_idx:    int,
	last_shift_sec:  f64,
	prev_shift_down: bool,
	pending_command: string,
}

@(private = "file")
_se_st: _Search_Everywhere_State

open_search_everywhere :: proc(initial_tab: Search_Everywhere_Tab = .All) {
	_se_st.open         = true
	_se_st.just_opened  = true
	_se_st.active_tab   = initial_tab
	_se_st.selected_idx = 0
}

// Detects Double-Shift (`<= 320 ms`) or `Ctrl+T` inside Code Studio.
poll_search_everywhere_shortcut :: proc(has_focus: bool) {
	if !has_focus do return
	io := im.GetIO()
	if io.KeyCtrl && !io.KeyAlt && !io.KeyShift && im.IsKeyPressed(.T, false) {
		open_search_everywhere(.All)
		return
	}
	shift_only := io.KeyShift && !io.KeyCtrl && !io.KeyAlt
	if shift_only && !_se_st.prev_shift_down {
		now := im.GetTime()
		if _se_st.last_shift_sec > 0 && (now - _se_st.last_shift_sec) <= 0.32 {
			_se_st.last_shift_sec = 0
			open_search_everywhere(.All)
		} else {
			_se_st.last_shift_sec = now
		}
	}
	if !io.KeyShift {
		_se_st.prev_shift_down = false
	} else {
		_se_st.prev_shift_down = true
	}
}

_SE_COMMAND_SPECS := [?][3]string{
	{"Format Document",              "Shift+Alt+F",     "cmd:format"},
	{"Semantic Rename Symbol",       "Shift+F6",        "cmd:rename"},
	{"Find All References",          "Shift+F12",       "cmd:find_refs"},
	{"Extract Procedure",            "Ctrl+Alt+M",      "cmd:extract_proc"},
	{"Toggle Inlay Type Hints",      "IDE View",        "cmd:toggle_inlay"},
	{"Toggle Diagnostic Error Lens", "IDE View",        "cmd:toggle_lens"},
	{"Compile & Hot-Swap Cartridge", "F7",              "cmd:hotswap"},
}

query_search_everywhere_hits :: proc(
	query:     string,
	tab:       Search_Everywhere_Tab,
	allocator := context.temp_allocator,
) -> []Search_Everywhere_Hit {
	out := make([dynamic]Search_Everywhere_Hit, 0, 24, allocator)
	q := strings.trim_space(query)
	pq := engine.prepare_search_query(q, context.temp_allocator)

	rank :: proc(pq: ^engine.Prepared_Search_Query, a, b: string) -> (bool, int) {
		if pq == nil || len(pq.raw_lower) == 0 do return true, 100
		r := engine.search_rank_fields(pq, false, a, b)
		if r <= 0 do return false, 0
		return true, r * 40
	}

	if tab == .All || tab == .Commands {
		for cmd in _SE_COMMAND_SPECS {
			if ok_m, sc := rank(&pq, cmd[0], cmd[1]); ok_m {
				append(&out, Search_Everywhere_Hit{
					kind     = .Commands,
					title    = strings.clone(cmd[0], allocator),
					subtitle = strings.clone(cmd[1], allocator),
					action   = strings.clone(cmd[2], allocator),
					score    = sc + 40,
				})
			}
		}
	}

	if tab == .All || tab == .Files {
		for f in _studio.discovered_files {
			base := filepath.base(f)
			if ok_m, sc := rank(&pq, base, f); ok_m {
				append(&out, Search_Everywhere_Hit{
					kind     = .Files,
					title    = strings.clone(base, allocator),
					subtitle = strings.clone(f, allocator),
					action   = strings.clone(f, allocator),
					line     = 1,
					score    = sc + 20,
				})
			}
		}
	}

	if tab == .All || tab == .Blueprints {
		if _bp_list_cb != nil {
			for bp in _bp_list_cb(context.temp_allocator) {
				base := filepath.base(bp)
				if ok_m, sc := rank(&pq, base, bp); ok_m {
					append(&out, Search_Everywhere_Hit{
						kind     = .Blueprints,
						title    = strings.clone(base, allocator),
						subtitle = strings.clone(bp, allocator),
						action   = strings.clone(bp, allocator),
						score    = sc + 30,
					})
				}
			}
		}
	}

	if tab == .All || tab == .Symbols {
		if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			act := &_studio.tabs[_studio.active_tab]
			for sym in _get_cached_outline_symbols(_c_buf_string(act.buf)) {
				kind_str := fmt.tprintf("%v", sym.kind)
				if ok_m, sc := rank(&pq, sym.name, kind_str); ok_m {
					append(&out, Search_Everywhere_Hit{
						kind     = .Symbols,
						title    = strings.clone(sym.name, allocator),
						subtitle = fmt.aprintf("%s  (Ln %d)", kind_str, sym.line, allocator = allocator),
						action   = strings.clone(act.abs_path, allocator),
						line     = sym.line,
						score    = sc + 50,
					})
				}
			}
		}
		if len(q) >= 2 {
			_ = engine.proc_catalog_search_request(q, {}, 12)
			snap := engine.proc_catalog_search_snapshot(context.temp_allocator)
			for h in snap.hits {
				e := h.entry
				append(&out, Search_Everywhere_Hit{
					kind     = .Symbols,
					title    = e.import_alias != "" ? fmt.aprintf("%s.%s", e.import_alias, e.name, allocator = allocator) : strings.clone(e.name, allocator),
					subtitle = fmt.aprintf("%s (%s:%d)", e.sig, e.rel_file, e.line, allocator = allocator),
					action   = strings.clone(e.rel_file, allocator),
					line     = e.line,
					score    = 120,
				})
			}
		}
	}

	slice.sort_by(out[:], proc(a, b: Search_Everywhere_Hit) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.title < b.title
	})
	if len(out) > 24 do resize(&out, 24)
	return out[:]
}

consume_search_everywhere_command :: proc(allocator := context.temp_allocator) -> string {
	if _se_st.pending_command == "" do return ""
	out := strings.clone(_se_st.pending_command, allocator)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	delete(_se_st.pending_command)
	_se_st.pending_command = ""
	context.allocator = prev_a
	return out
}

draw_search_everywhere_modal :: proc() {
	if !_se_st.open do return
	p := thm.palette()
	vp := im.GetMainViewport()
	im.SetNextWindowPos({vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y * 0.22}, .Always, {0.5, 0.0})
	im.SetNextWindowSize({min(640.0, vp.WorkSize.x * 0.8), 380.0}, .Always)

	flags: im.WindowFlags = {.NoTitleBar, .NoResize, .NoCollapse, .NoDocking, .NoSavedSettings}
	if im.Begin("##mh_search_everywhere", &_se_st.open, flags) {
		if im.IsKeyPressed(.Escape, false) {
			_se_st.open = false
		}
		tabs := [5]cstring{"All", "Files", "Symbols", "Blueprints", "Commands"}
		for t_lbl, ti in tabs {
			if ti > 0 do im.SameLine(0, 4)
			act := _se_st.active_tab == Search_Everywhere_Tab(ti)
			im.PushStyleColorImVec4(.Button, act ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
			if im.SmallButton(fmt.ctprintf("%s##se_tab_%d", t_lbl, ti)) {
				_se_st.active_tab = Search_Everywhere_Tab(ti)
				_se_st.selected_idx = 0
			}
			im.PopStyleColor()
		}
		im.SameLine(0, 12)
		im.TextDisabledUnformatted("(Ctrl+T / Double-Shift)")

		if _se_st.just_opened {
			im.SetKeyboardFocusHere()
			_se_st.just_opened = false
		}
		im.SetNextItemWidth(-1)
		enter_hit := im.InputTextWithHint("##se_q", "Search files, procs, blueprints, commands...", cstring(raw_data(_se_st.query_buf[:])), len(_se_st.query_buf), {.EnterReturnsTrue})
		q := _c_buf_string(_se_st.query_buf[:])
		hits := query_search_everywhere_hits(q, _se_st.active_tab, context.temp_allocator)
		if len(hits) > 0 {
			if im.IsKeyPressed(.DownArrow, true) do _se_st.selected_idx = (_se_st.selected_idx + 1) % len(hits)
			if im.IsKeyPressed(.UpArrow, true)   do _se_st.selected_idx = (_se_st.selected_idx + len(hits) - 1) % len(hits)
			_se_st.selected_idx = clamp(_se_st.selected_idx, 0, len(hits) - 1)
		}

		chosen := -1
		if enter_hit && len(hits) > 0 do chosen = _se_st.selected_idx

		im.Separator()
		if im.BeginChild("##se_results", {0, 0}) {
			if len(hits) == 0 {
				im.TextDisabledUnformatted("No matching items.")
			}
			for h, hi in hits {
				tag := "SYM"
				col := p.accent
				switch h.kind {
				case .Files:      tag = "FILE"; col = p.status_info
				case .Symbols:    tag = "SYM";  col = p.accent
				case .Blueprints: tag = "BP";   col = thm.studio_pin_color(.Delegate)
				case .Commands:   tag = "CMD";  col = p.status_warning
				case .All:
				}
				widgets.text_coloredf(col, "[%s]", tag)
				im.SameLine(0, 6)
				if im.Selectable(fmt.ctprintf("%s   — %s##se_hit_%d", h.title, h.subtitle, hi), hi == _se_st.selected_idx) {
					chosen = hi
				}
			}
		}
		im.EndChild()

		if chosen >= 0 && chosen < len(hits) {
			hit := hits[chosen]
			_se_st.open = false
			switch hit.kind {
			case .Commands:
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				if _se_st.pending_command != "" do delete(_se_st.pending_command)
				_se_st.pending_command = strings.clone(hit.action)
				context.allocator = prev_a
			case .Files, .Symbols:
				if os.exists(hit.action) {
					_ = open_file_in_studio(hit.action, max(hit.line, 1))
				} else if rep := resolve_workspace_path(hit.action, context.temp_allocator); os.exists(rep) {
					_ = open_file_in_studio(rep, max(hit.line, 1))
				}
			case .Blueprints:
				if _open_bp_cb != nil {
					_ = _open_bp_cb(hit.action)
				}
			case .All:
			}
		}
	}
	im.End()
}

// =============================================================================
// 3. Inline EOL CodeLens Badges on Top-Level `proc` Headers
// =============================================================================

CodeLens_Badge :: struct {
	line:      int,
	proc_name: string,
	badge_txt: string,
	icon:      cstring,
	is_bp:     bool,
}

compute_eol_codelens_badges :: proc(src: string, allocator := context.temp_allocator) -> map[int]CodeLens_Badge {
	out := make(map[int]CodeLens_Badge, 8, allocator)
	syms := extract_odin_outline_symbols(src, context.temp_allocator)
	for sy in syms {
		if sy.kind != .Proc && sy.kind != .Hot_Proc do continue
		// Fast reference count across current buffer
		_, cnt := replace_ident_tokens_in_range(src, sy.name, "__X__", 0, len(src), false, context.temp_allocator)
		refs := max(cnt - 1, 0)
		is_bp := strings.contains(src, "@(event") || strings.contains(src, "@(bp_node")
		txt := is_bp \
			? fmt.aprintf("%d ref(s)  [Blueprint]", refs, allocator = allocator) \
			: fmt.aprintf("%d ref(s)", refs, allocator = allocator)
		out[sy.line] = CodeLens_Badge{
			line      = sy.line,
			proc_name = strings.clone(sy.name, allocator),
			badge_txt = txt,
			icon      = is_bp ? icons.ICON_MD_ACCOUNT_TREE : nil,
			is_bp     = is_bp,
		}
	}
	return out
}
