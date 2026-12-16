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
	hovered_idx:     int,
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
	_se_st.hovered_idx  = -1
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
	{"Go to Definition",             "Ctrl+B",          "cmd:goto_def"},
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
			for sym in _get_cached_outline_symbols_for_buf(act.buf, &_studio.ide) {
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

@(private = "file")
_se_hit_tooltip_doc :: proc(h: Search_Everywhere_Hit) -> string {
	switch h.kind {
	case .Symbols:
		pkg_a := ""
		sym_n := strings.trim_space(h.title)
		if dot := strings.last_index_byte(sym_n, '.'); dot > 0 && dot + 1 < len(sym_n) {
			pkg_a = sym_n[:dot]
			sym_n = sym_n[dot + 1:]
		}
		sym_n = strings.trim_suffix(sym_n, "()")
		sym_n = strings.trim_suffix(sym_n, "(")
		if ent, ok := engine.proc_catalog_find_entry(pkg_a, sym_n, context.temp_allocator); ok {
			if ent.doc != "" {
				return fmt.tprintf("%s\n[%s:%d]\n\n%s", ent.sig, ent.rel_file, ent.line, ent.doc)
			}
			return fmt.tprintf("%s\n[%s:%d]", ent.sig, ent.rel_file, ent.line)
		}
		if tdoc := engine.proc_catalog_format_type_doc(h.title, context.temp_allocator); tdoc != "" {
			return tdoc
		}
		return fmt.tprintf("%s — %s", h.title, h.subtitle)
	case .Files, .Blueprints:
		return h.line > 0 ? fmt.tprintf("%s:%d", h.action, h.line) : h.action
	case .Commands, .All:
		return fmt.tprintf("%s — %s", h.title, h.subtitle)
	}
	return ""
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
		nav_moved := false
		if len(hits) > 0 {
			if im.IsKeyPressed(.DownArrow, true) { _se_st.selected_idx = (_se_st.selected_idx + 1) % len(hits); nav_moved = true }
			if im.IsKeyPressed(.UpArrow, true)   { _se_st.selected_idx = (_se_st.selected_idx + len(hits) - 1) % len(hits); nav_moved = true }
			_se_st.selected_idx = clamp(_se_st.selected_idx, 0, len(hits) - 1)
		}

		chosen := -1
		if enter_hit && len(hits) > 0 do chosen = _se_st.selected_idx

		im.Separator()
		if im.BeginChild("##se_results", {0, 0}) {
			if len(hits) == 0 {
				im.TextDisabledUnformatted("No matching items.")
			}
			widgets.focus_list_begin()
			next_se_hov := -1
			for h, hi in hits {
				tag := "SYM"
				col := p.accent
				ic: cstring = icons.ICON_MD_FUNCTIONS
				switch h.kind {
				case .Files:      tag = "FILE"; col = p.status_info;               ic = icons.ICON_MD_DESCRIPTION
				case .Symbols:    tag = "SYM";  col = p.accent;                    ic = icons.ICON_MD_FUNCTIONS
				case .Blueprints: tag = "BP";   col = thm.studio_pin_color(.Delegate); ic = icons.ICON_MD_ACCOUNT_TREE
				case .Commands:   tag = "CMD";  col = p.status_warning;            ic = icons.ICON_MD_BOLT
				case .All:
				}
				row_res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
					id           = fmt.ctprintf("##se_hit_%d", hi),
					label        = h.title,
					icon         = ic,
					badge_text   = tag,
					badge_color  = col,
					subtitle     = h.subtitle,
					accent_color = col,
					selected     = hi == _se_st.selected_idx,
					row_height   = 26.0,
					scroll_into  = nav_moved,
					tooltip_doc  = (hi == _se_st.hovered_idx) ? _se_hit_tooltip_doc(h) : "",
				})
				if row_res.hovered {
					next_se_hov = hi
					if !nav_moved {
						_se_st.selected_idx = hi
					}
				}
				if row_res.clicked {
					chosen = hi
				}
			}
			_se_st.hovered_idx = next_se_hov
			widgets.focus_list_end()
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

compute_eol_codelens_badges :: proc(src: string, allocator := context.temp_allocator, active_file: string = "") -> map[int]CodeLens_Badge {
	out := make(map[int]CodeLens_Badge, 8, allocator)
	syms := extract_odin_outline_symbols(src, context.temp_allocator)
	if len(syms) == 0 do return out

	// Single O(N) tokenization pass for all bare identifier occurrences + Blueprint/delegate callback strings
	// (replaces O(P * N) per-proc re-tokenization!)
	tokens := _tokenize_code_tokens(src, "codelens.odin", context.temp_allocator)
	ident_counts := make(map[string]int, len(syms) * 2 + 16, context.temp_allocator)
	for tok, ti in tokens {
		if tok.kind != .Ident do continue
		if ti > 0 && tokens[ti - 1].kind == .Period do continue
		ident_counts[tok.text] = ident_counts[tok.text] + 1
	}

	// Count package-sibling call sites in the same directory (runs on IronLane background thread, 0 ms UI cost!)
	if active_file != "" {
		pkg_dir := filepath.dir(active_file)
		if pkg_dir != "" && os.is_dir(pkg_dir) {
			proc_names := make(map[string]bool, len(syms) + 4, context.temp_allocator)
			for sy in syms {
				if sy.kind == .Proc || sy.kind == .Hot_Proc {
					proc_names[sy.name] = true
				}
			}
			if len(proc_names) > 0 {
				if dh, derr := os.open(pkg_dir); derr == nil {
					defer os.close(dh)
					if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
						for fi in entries {
							if fi.type != .Regular || !strings.has_suffix(fi.name, ".odin") do continue
							if strings.has_suffix(fi.name, "_mhgraph_generated.odin") do continue
							full, _ := filepath.join({pkg_dir, fi.name}, context.temp_allocator)
							if engine.paths_equal(full, active_file) do continue
							if raw_sib, ferr := os.read_entire_file(full, context.temp_allocator); ferr == nil {
								sib_toks := _tokenize_code_tokens(string(raw_sib), fi.name, context.temp_allocator)
								for st, si in sib_toks {
									if st.kind != .Ident do continue
									if !(st.text in proc_names) do continue
									if si > 0 && sib_toks[si - 1].kind == .Period do continue
									ident_counts[st.text] = ident_counts[st.text] + 1
								}
							}
						}
					}
				}
			}
		}
	}
	cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
	cb_counts := make(map[string]int, len(cbs) + 4, context.temp_allocator)
	for cb in cbs {
		cb_counts[cb.proc_sym] = cb_counts[cb.proc_sym] + 1
		if sep := strings.index(cb.proc_sym, "__proc_"); sep >= 0 {
			short_nm := cb.proc_sym[sep + len("__proc_"):]
			if short_nm != "" && short_nm != cb.proc_sym {
				cb_counts[short_nm] = cb_counts[short_nm] + 1
			}
		}
	}

	src_lines := strings.split_lines(src, context.temp_allocator)
	for sy in syms {
		if sy.kind != .Proc && sy.kind != .Hot_Proc do continue
		cnt     := ident_counts[sy.name]
		cb_refs := cb_counts[sy.name]
		refs    := max(cnt - 1, 0) + cb_refs
		// Only inspect the proc's own leading attribute lines (up to 3 lines above `sy.line`), never whole `src`!
		is_bp := false
		start_l := max(sy.line - 4, 0)
		end_l   := min(sy.line, len(src_lines))
		for li := end_l - 1; li >= start_l; li -= 1 {
			tln := strings.trim_space(src_lines[li])
			if li < sy.line - 1 && tln != "" && !strings.has_prefix(tln, "@") && !strings.has_prefix(tln, "//") do break
			if strings.contains(tln, "@(event") || strings.contains(tln, "@(bp_node") || strings.contains(tln, "@(hot_proc") || strings.contains(tln, "@(hot_event") {
				is_bp = true
				break
			}
		}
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
