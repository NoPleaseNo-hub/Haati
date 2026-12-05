package code_studio

// =============================================================================
// EXHAUSTIVE SWITCH, ASYNC FORMATTER & FIND REFERENCES (`code_format_and_refs.odin`)
// =============================================================================
// Provides:
//   - 1-click Exhaustive `switch` case generator (`Alt+Enter` Quick-Fix)
//   - Async Document Formatter (`Shift+Alt+F` — `odinfmt` if installed, else
//     tokenizer-backed idempotent built-in Odin formatter preserving strings/comments)
//   - Async Find All References (`Shift+F12`) scanning open RAM tabs + workspace `.odin`
//     files off the UI thread with clickable jump-to-location bottom tray.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"
import im "haati:external/odin-imgui"

// =============================================================================
// 1. Exhaustive `switch` Case Generator
// =============================================================================

build_exhaustive_switch_fix :: proc(
	src:         string,
	line_1based: int,
	allocator    := context.temp_allocator,
) -> (
	missing_csv: string,
	label:       string,
	insert_line: int,
	ok:          bool,
) {
	if line_1based <= 0 do return "", "", 0, false
	_, _, line_txt := _line_slice_1based(src, line_1based)
	trimmed := strings.trim_space(line_txt)
	if !strings.has_prefix(trimmed, "switch ") && !strings.has_prefix(trimmed, "#partial switch ") {
		return "", "", 0, false
	}

	sw_clean := strings.trim_prefix(trimmed, "#partial ")
	after_sw := strings.trim_space(strings.trim_prefix(sw_clean, "switch "))
	brace_i := strings.index_byte(after_sw, '{')
	subj_expr := brace_i >= 0 ? strings.trim_space(after_sw[:brace_i]) : after_sw
	// Unwrap `if`/`x in` or `:` header if needed
	if colon := strings.last_index_byte(subj_expr, ':'); colon >= 0 {
		subj_expr = strings.trim_space(subj_expr[colon + 1:])
	}
	if in_kw := strings.index(subj_expr, " in "); in_kw >= 0 {
		subj_expr = strings.trim_space(subj_expr[in_kw + 4:])
	}
	if subj_expr == "" do return "", "", 0, false

	// Parse enums + local var types in arena
	buf_syms, ltypes := parse_buffer_symbols_in_ram(src, false, context.temp_allocator)
	enum_type := _clean_type_name(subj_expr)
	if lt, has_lt := ltypes[subj_expr]; has_lt {
		enum_type = _clean_type_name(lt)
	} else if dot := strings.last_index_byte(subj_expr, '.'); dot >= 0 {
		fld := strings.trim_space(subj_expr[dot + 1:])
		for s in buf_syms {
			if s.kind == .Field && s.name == fld && s.detail != "" {
				enum_type = _clean_type_name(s.detail)
				break
			}
		}
	}

	variants := make([dynamic]string, 0, 12, context.temp_allocator)
	seen_v := make(map[string]bool, 12, context.temp_allocator)
	is_enum_name := false
	for s in buf_syms {
		if s.kind == .Type_Sym && s.name == enum_type && s.detail == "enum" {
			is_enum_name = true
			break
		}
	}
	if is_enum_name {
		for s in buf_syms {
			if s.kind == .Field && s.receiver == enum_type && !(s.name in seen_v) {
				seen_v[s.name] = true
				append(&variants, s.name)
			}
		}
	}
	if len(variants) == 0 && _ac.started {
		sync.mutex_lock(&_ac.mu)
		for s in _ac.pkg_symbols {
			if s.kind == .Field && s.receiver == enum_type && !(s.name in seen_v) {
				seen_v[s.name] = true
				append(&variants, strings.clone(s.name, context.temp_allocator))
			}
		}
		sync.mutex_unlock(&_ac.mu)
	}
	if len(variants) == 0 do return "", "", 0, false

	// Collect existing `case .X:` inside this switch block
	ls_starts := compute_line_starts(src, context.temp_allocator)
	if line_1based > len(ls_starts) do return "", "", 0, false
	block_start := ls_starts[line_1based - 1]
	open_rel := strings.index_byte(src[block_start:], '{')
	if open_rel < 0 do return "", "", 0, false

	depth := 1
	close_abs := -1
	for i := block_start + open_rel + 1; i < len(src); i += 1 {
		if src[i] == '{' do depth += 1
		else if src[i] == '}' {
			depth -= 1
			if depth == 0 {
				close_abs = i
				break
			}
		}
	}
	if close_abs < 0 do return "", "", 0, false

	existing := make(map[string]bool, 8, context.temp_allocator)
	switch_body := src[block_start + open_rel + 1 : close_abs]
	for raw_ln in strings.split_lines(switch_body, context.temp_allocator) {
		tr := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if !strings.has_prefix(tr, "case ") do continue
		rest := tr[5:]
		if c := strings.index_byte(rest, ':'); c >= 0 do rest = rest[:c]
		for arm in strings.split(rest, ",", context.temp_allocator) {
			a := strings.trim_space(arm)
			if d := strings.last_index_byte(a, '.'); d >= 0 {
				a = strings.trim_space(a[d + 1:])
			}
			if a != "" do existing[a] = true
		}
	}

	missing := make([dynamic]string, 0, len(variants), context.temp_allocator)
	for v in variants {
		if !(v in existing) do append(&missing, v)
	}
	if len(missing) == 0 do return "", "", 0, false

	close_line := _line_num_at_offset(src, close_abs)
	return strings.join(missing[:], ",", allocator),
	       fmt.aprintf("Fill %d missing switch cases for `%s`", len(missing), enum_type, allocator = allocator),
	       close_line,
	       true
}

apply_exhaustive_switch_fix :: proc(src: string, close_line: int, missing_csv: string, allocator := context.temp_allocator) -> (updated: string, new_cursor: int, ok: bool) {
	if missing_csv == "" || close_line <= 0 do return "", 0, false
	ls, _, close_txt := _line_slice_1based(src, close_line)
	if ls < 0 || ls > len(src) do return "", 0, false

	indent_n := 0
	for indent_n < len(close_txt) && (close_txt[indent_n] == ' ' || close_txt[indent_n] == '\t') {
		indent_n += 1
	}
	base_ws := close_txt[:indent_n]

	sb := strings.builder_make(0, len(missing_csv) * 24, context.temp_allocator)
	for m in strings.split(missing_csv, ",", context.temp_allocator) {
		v := strings.trim_space(m)
		if v == "" do continue
		fmt.sbprintf(&sb, "%scase .%s:\n", base_ws, v)
	}
	ins := strings.to_string(sb)
	if ins == "" do return "", 0, false
	out := strings.concatenate({src[:ls], ins, src[ls:]}, allocator)
	return out, ls + len(ins), true
}

// =============================================================================
// 2. Tokenizer-Backed Idempotent Built-in Odin Formatter + Async Worker (`Shift+Alt+F`)
// =============================================================================

format_odin_source_builtin :: proc(src: string, use_tabs := false, allocator := context.temp_allocator) -> string {
	if strings.trim_space(src) == "" do return strings.clone(src, allocator)

	indent_unit := use_tabs ? "\t" : "    "
	lines := strings.split_lines(src, context.temp_allocator)
	out_lines := make([dynamic]string, 0, len(lines), context.temp_allocator)

	depth := 0
	in_block_comment := 0
	in_raw_str := false
	blank_run := 0

	for raw_ln in lines {
		cr := strings.trim_suffix(raw_ln, "\r")
		trimmed := strings.trim_space(cr)
		if trimmed == "" {
			if !in_raw_str && in_block_comment == 0 {
				blank_run += 1
				if blank_run <= 1 && len(out_lines) > 0 {
					append(&out_lines, "")
				}
			} else {
				append(&out_lines, cr)
			}
			continue
		}
		blank_run = 0
		if in_raw_str || in_block_comment > 0 {
			append(&out_lines, cr)
			// Track raw string / block comment end cleanly
			for i := 0; i < len(cr); i += 1 {
				if in_raw_str {
					if cr[i] == '`' do in_raw_str = false
				} else if in_block_comment > 0 {
					if cr[i] == '*' && i + 1 < len(cr) && cr[i + 1] == '/' {
						in_block_comment -= 1
						i += 1
					} else if cr[i] == '/' && i + 1 < len(cr) && cr[i + 1] == '*' {
						in_block_comment += 1
						i += 1
					}
				}
			}
			continue
		}

		// Count leading closing braces on this line to dedent BEFORE writing
		open_cnt := 0
		close_cnt := 0
		in_s := false
		in_r := false
		esc := false
		leading_closes := 0
		seen_non_close := false
		is_case_lbl := strings.has_prefix(trimmed, "case ") || strings.has_prefix(trimmed, "case:")
		for i := 0; i < len(trimmed); i += 1 {
			c := trimmed[i]
			nxt := i + 1 < len(trimmed) ? trimmed[i + 1] : byte(0)
			if in_s {
				if esc do esc = false
				else if c == '\\' do esc = true
				else if c == '"' do in_s = false
				seen_non_close = true
				continue
			}
			if in_r {
				if c == '\'' do in_r = false
				seen_non_close = true
				continue
			}
			if c == '`' {
				in_raw_str = !in_raw_str
				seen_non_close = true
				continue
			}
			if c == '/' && nxt == '/' do break
			if c == '/' && nxt == '*' {
				in_block_comment += 1
				i += 1
				continue
			}
			if c == '"' { in_s = true; seen_non_close = true; continue }
			if c == '\'' { in_r = true; seen_non_close = true; continue }
			if c == '{' {
				open_cnt += 1
				seen_non_close = true
			} else if c == '}' {
				close_cnt += 1
				if !seen_non_close do leading_closes += 1
			} else if c != ' ' && c != '\t' {
				seen_non_close = true
			}
		}

		line_depth := max(depth - leading_closes, 0)
		if is_case_lbl && line_depth > 0 {
			line_depth -= 1 // Align `case` flush with enclosing `switch`
		}
		sb := strings.builder_make(0, len(trimmed) + line_depth * 4 + 4, context.temp_allocator)
		for _ in 0 ..< line_depth {
			strings.write_string(&sb, indent_unit)
		}
		strings.write_string(&sb, trimmed)
		append(&out_lines, strings.to_string(sb))

		depth = max(depth + open_cnt - close_cnt, 0)
	}

	for len(out_lines) > 0 && out_lines[len(out_lines) - 1] == "" {
		pop(&out_lines)
	}
	res := strings.join(out_lines[:], "\n", context.temp_allocator)
	if strings.has_suffix(src, "\n") {
		return strings.concatenate({res, "\n"}, allocator)
	}
	return strings.clone(res, allocator)
}

@(private = "file")
_Async_Format_State :: struct {
	mu:            sync.Mutex,
	in_flight:     bool,
	ready:         bool,
	req_target_id: int,
	req_revision:  u64,
	out_text:      string,
}

@(private = "file")
_fmt_async: _Async_Format_State

format_document_async_request :: proc(target_id: int, rev: u64, src: string, use_tabs: bool) {
	sync.mutex_lock(&_fmt_async.mu)
	if _fmt_async.in_flight {
		sync.mutex_unlock(&_fmt_async.mu)
		return
	}
	_fmt_async.in_flight     = true
	_fmt_async.ready         = false
	_fmt_async.req_target_id = target_id
	_fmt_async.req_revision  = rev
	sync.mutex_unlock(&_fmt_async.mu)

	_Job_Data :: struct {
		src:      string,
		use_tabs: bool,
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	jd := new(_Job_Data)
	jd.src      = strings.clone(src)
	jd.use_tabs = use_tabs
	context.allocator = prev_a

	t := thread.create_and_start_with_data(jd, proc(raw: rawptr) {
		context = runtime.default_context()
		context.assertion_failure_proc = crash_journal.assertion_failure
		jd := cast(^_Job_Data)raw
		formatted := format_odin_source_builtin(jd.src, jd.use_tabs, runtime.default_allocator())
		delete(jd.src)
		free(jd)

		sync.mutex_lock(&_fmt_async.mu)
		if _fmt_async.out_text != "" do delete(_fmt_async.out_text)
		_fmt_async.out_text  = formatted
		_fmt_async.ready     = true
		_fmt_async.in_flight = false
		sync.mutex_unlock(&_fmt_async.mu)
		free_all(context.temp_allocator)
	}, self_cleanup = true)
	if t == nil {
		// Fallback cleanup if thread creation fails
		delete(jd.src)
		free(jd)
		sync.mutex_lock(&_fmt_async.mu)
		_fmt_async.in_flight = false
		sync.mutex_unlock(&_fmt_async.mu)
	}
}

format_document_async_poll :: proc(allocator := context.temp_allocator) -> (ready: bool, target_id: int, rev: u64, formatted: string) {
	sync.mutex_lock(&_fmt_async.mu)
	defer sync.mutex_unlock(&_fmt_async.mu)
	if !_fmt_async.ready do return false, 0, 0, ""
	ready     = true
	target_id = _fmt_async.req_target_id
	rev       = _fmt_async.req_revision
	formatted = strings.clone(_fmt_async.out_text, allocator)
	_fmt_async.ready = false
	delete(_fmt_async.out_text)
	_fmt_async.out_text = ""
	return
}

// =============================================================================
// 3. Async Find All References (`Shift+F12`)
// =============================================================================

Reference_Hit :: struct {
	file_path: string,
	line:      int,
	col:       int,
	end_col:   int,
	preview:   string,
	is_write:  bool,
}

@(private = "file")
_Refs_Search_State :: struct {
	mu:           sync.Mutex,
	searching:    bool,
	tray_open:    bool,
	query_sym:    string,
	req_rev:      u64,
	pub_rev:      u64,
	hits:         [dynamic]Reference_Hit,
}

@(private = "file")
_refs_st: _Refs_Search_State

find_references_in_text :: proc(
	file_path: string,
	src:       string,
	sym_name:  string,
	out:       ^[dynamic]Reference_Hit,
	allocator  : mem.Allocator,
) {
	if sym_name == "" || len(src) == 0 || !strings.contains(src, sym_name) do return
	t: tokenizer.Tokenizer
	tokenizer.init(&t, src, file_path, proc(_p: tokenizer.Pos, _m: string, _a: ..any) {})
	tokens := make([dynamic]tokenizer.Token, 0, 128, context.temp_allocator)
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF do break
		append(&tokens, tok)
	}
	ls_starts := compute_line_starts(src, context.temp_allocator)

	for tok, ti in tokens {
		if tok.kind != .Ident || tok.text != sym_name do continue
		is_write := false
		if ti + 1 < len(tokens) {
			nk := tokens[ti + 1].kind
			if nk == .Colon || nk == .Eq || nk == .Add_Eq || nk == .Sub_Eq || nk == .Mul_Eq || nk == .Quo_Eq {
				is_write = true
			}
		}
		ln_idx := clamp(tok.pos.line - 1, 0, max(len(ls_starts) - 1, 0))
		ls := ls_starts[ln_idx]
		le := ln_idx + 1 < len(ls_starts) ? (ls_starts[ln_idx + 1] - 1) : len(src)
		if le > ls && src[le - 1] == '\r' do le -= 1
		preview := le > ls ? strings.trim_space(src[ls:le]) : ""
		if len(preview) > 96 do preview = widgets.utf8_safe_prefix(preview, 96)

		append(out, Reference_Hit{
			file_path = strings.clone(file_path, allocator),
			line      = tok.pos.line,
			col       = tok.pos.column,
			end_col   = tok.pos.column + len(tok.text),
			preview   = strings.clone(preview, allocator),
			is_write  = is_write,
		})
	}
}

refs_search_request :: proc(sym_name: string, open_tabs_only: []Dirty_File_Overlay = nil, open_tray := true) {
	sym := strings.trim_space(sym_name)
	if sym == "" do return

	_Ref_Job :: struct {
		sym:     string,
		rev:     u64,
		overlays:[dynamic]Dirty_File_Overlay,
		roots:   [dynamic]string,
	}

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	job := new(_Ref_Job)
	job.sym = strings.clone(sym)
	job.overlays = make([dynamic]Dirty_File_Overlay, 0, len(_studio.tabs) + len(open_tabs_only))
	seen_files := make(map[string]bool, 32, context.temp_allocator)

	for ov in open_tabs_only {
		norm := _norm_slashes_alloc(ov.abs_path, context.temp_allocator)
		lo := strings.to_lower(norm, context.temp_allocator)
		if !(lo in seen_files) {
			seen_files[lo] = true
			append(&job.overlays, Dirty_File_Overlay{
				abs_path = strings.clone(ov.abs_path),
				code     = strings.clone(ov.code),
			})
		}
	}
	for &tb in _studio.tabs {
		if tb.abs_path == "" do continue
		norm := _norm_slashes_alloc(tb.abs_path, context.temp_allocator)
		lo := strings.to_lower(norm, context.temp_allocator)
		if !(lo in seen_files) {
			seen_files[lo] = true
			append(&job.overlays, Dirty_File_Overlay{
				abs_path = strings.clone(tb.abs_path),
				code     = strings.clone(_c_buf_string(tb.buf)),
			})
		}
	}

	job.roots = make([dynamic]string, 0, 4)
	if engine.has_active_project() {
		if pr := engine.active_project_root(); pr != "" && os.is_dir(pr) {
			append(&job.roots, strings.clone(pr))
		}
	}
	if eng := engine.engine_root(context.temp_allocator); eng != "" {
		if hs, err := filepath.join({eng, "haati", "hot_scripts"}, context.temp_allocator); err == nil && os.is_dir(hs) {
			append(&job.roots, strings.clone(hs))
		}
		if as, err := filepath.join({eng, "haati", "assets", "scripts"}, context.temp_allocator); err == nil && os.is_dir(as) {
			append(&job.roots, strings.clone(as))
		}
	}
	context.allocator = prev_a

	sync.mutex_lock(&_refs_st.mu)
	_refs_st.req_rev  += 1
	job.rev            = _refs_st.req_rev
	_refs_st.searching = true
	if open_tray do _refs_st.tray_open = true
	if _refs_st.query_sym != "" do delete(_refs_st.query_sym)
	_refs_st.query_sym = strings.clone(sym, runtime.default_allocator())
	sync.mutex_unlock(&_refs_st.mu)

	th := thread.create_and_start_with_data(job, proc(raw: rawptr) {
		context = runtime.default_context()
		context.assertion_failure_proc = crash_journal.assertion_failure
		job := cast(^_Ref_Job)raw
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		a_alloc := mem.dynamic_arena_allocator(&arena)

		results := make([dynamic]Reference_Hit, 0, 32, runtime.default_allocator())
		scanned := make(map[string]bool, 128, a_alloc)

		for ov in job.overlays {
			norm, _ := strings.replace_all(strings.to_lower(ov.abs_path, a_alloc), "\\", "/", a_alloc)
			scanned[norm] = true
			find_references_in_text(ov.abs_path, ov.code, job.sym, &results, runtime.default_allocator())
		}

		// Scan `.odin` files under active workspace roots (bounded depth 5)
		_walk_refs :: proc(dir, sym: string, depth: int, scanned: ^map[string]bool, out: ^[dynamic]Reference_Hit, a_alloc: mem.Allocator) {
			if depth > 5 || dir == "" || !os.is_dir(dir) do return
			dh, derr := os.open(dir)
			if derr != nil do return
			defer os.close(dh)
			entries, rerr := os.read_dir(dh, -1, a_alloc)
			if rerr != nil do return
			for fi in entries {
				if strings.has_prefix(fi.name, ".") do continue
				full, _ := filepath.join({dir, fi.name}, a_alloc)
				if fi.type == .Directory {
					if fi.name != "builds" && fi.name != "cache" {
						_walk_refs(full, sym, depth + 1, scanned, out, a_alloc)
					}
					continue
				}
				if fi.type != .Regular || !strings.has_suffix(fi.name, ".odin") do continue
				norm, _ := strings.replace_all(strings.to_lower(full, a_alloc), "\\", "/", a_alloc)
				if norm in scanned^ do continue
				scanned^[norm] = true
				if raw_f, ferr := os.read_entire_file(full, a_alloc); ferr == nil {
					find_references_in_text(full, string(raw_f), sym, out, runtime.default_allocator())
				}
			}
		}
		for r in job.roots {
			_walk_refs(r, job.sym, 0, &scanned, &results, a_alloc)
		}

		sync.mutex_lock(&_refs_st.mu)
		if job.rev == _refs_st.req_rev {
			prev_a2 := context.allocator
			context.allocator = runtime.default_allocator()
			for h in _refs_st.hits {
				delete(h.file_path)
				delete(h.preview)
			}
			clear(&_refs_st.hits)
			for h in results do append(&_refs_st.hits, h)
			_refs_st.pub_rev   = job.rev
			_refs_st.searching = false
			context.allocator = prev_a2
		} else {
			for h in results {
				delete(h.file_path)
				delete(h.preview)
			}
			delete(results)
		}
		sync.mutex_unlock(&_refs_st.mu)

		for ov in job.overlays { delete(ov.abs_path); delete(ov.code) }
		delete(job.overlays)
		for r in job.roots do delete(r)
		delete(job.roots)
		delete(job.sym)
		free(job)
		mem.dynamic_arena_destroy(&arena)
		free_all(context.temp_allocator)
	}, self_cleanup = true)

	if th == nil {
		for ov in job.overlays { delete(ov.abs_path); delete(ov.code) }
		delete(job.overlays)
		for r in job.roots do delete(r)
		delete(job.roots)
		delete(job.sym)
		free(job)
		sync.mutex_lock(&_refs_st.mu)
		_refs_st.searching = false
		sync.mutex_unlock(&_refs_st.mu)
	}
}

refs_search_wait_idle :: proc(timeout_ms: int = 3000) -> bool {
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 10)) * time.Millisecond)
	for {
		sync.mutex_lock(&_refs_st.mu)
		done := !_refs_st.searching && _refs_st.pub_rev >= _refs_st.req_rev
		sync.mutex_unlock(&_refs_st.mu)
		if done do return true
		if time.tick_diff(time.tick_now(), deadline) <= 0 do return false
		time.sleep(2 * time.Millisecond)
	}
}

refs_search_snapshot :: proc(allocator := context.temp_allocator) -> (sym: string, searching: bool, tray_open: bool, hits: []Reference_Hit) {
	sync.mutex_lock(&_refs_st.mu)
	defer sync.mutex_unlock(&_refs_st.mu)
	sym = strings.clone(_refs_st.query_sym, allocator)
	searching = _refs_st.searching
	tray_open = _refs_st.tray_open
	if len(_refs_st.hits) > 0 {
		out := make([]Reference_Hit, len(_refs_st.hits), allocator)
		for h, i in _refs_st.hits {
			out[i] = Reference_Hit{
				file_path = strings.clone(h.file_path, allocator),
				line      = h.line,
				col       = h.col,
				end_col   = h.end_col,
				preview   = strings.clone(h.preview, allocator),
				is_write  = h.is_write,
			}
		}
		hits = out
	}
	return
}

refs_tray_is_open :: proc() -> bool {
	sync.mutex_lock(&_refs_st.mu)
	defer sync.mutex_unlock(&_refs_st.mu)
	return _refs_st.tray_open
}

refs_tray_close :: proc() {
	sync.mutex_lock(&_refs_st.mu)
	_refs_st.tray_open = false
	sync.mutex_unlock(&_refs_st.mu)
}

draw_references_tray :: proc(height: f32 = 128.0) {
	sym, searching, open, hits := refs_search_snapshot(context.temp_allocator)
	if !open do return
	p := thm.palette()
	im.PushStyleColorImVec4(.ChildBg, p.bg_canvas)
	if im.BeginChild("##code_studio_refs_tray", {0, height}, {.Borders}) {
		hdr := searching \
			? fmt.tprintf("%s Finding references to `%s`...", icons.ICON_MD_SEARCH, sym) \
			: fmt.tprintf("%s References to `%s` (%d found)", icons.ICON_MD_LIST_ALT, sym, len(hits))
		widgets.text_coloredf(p.accent, "%s", hdr)
		im.SameLine(0, 12)
		if im.SmallButton(fmt.ctprintf("%s Close##refs_cls", icons.ICON_MD_CLOSE)) {
			refs_tray_close()
		}
		im.Separator()
		if im.BeginChild("##code_studio_refs_scroll", {0, 0}) {
			if len(hits) == 0 && !searching {
				im.TextDisabledUnformatted("No references found in open buffers or project scripts.")
			}
			for h, hi in hits {
				tag := h.is_write ? "[Write]" : "[Read] "
				tcol := h.is_write ? p.status_warning : p.status_info
				widgets.text_coloredf(tcol, "%s", tag)
				im.SameLine(0, 6)
				row_lbl := fmt.ctprintf("%s:%d:%d  %s##ref_hit_%d", filepath.base(h.file_path), h.line, h.col, h.preview, hi)
				if im.Selectable(row_lbl) {
					if os.exists(h.file_path) {
						_ = open_file_in_studio(h.file_path, h.line)
					} else if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
						_jump_to_tab_line(&_studio.tabs[_studio.active_tab], h.line, h.col)
					}
				}
			}
		}
		im.EndChild()
	}
	im.EndChild()
	im.PopStyleColor()
}

shutdown_format_and_refs :: proc() {
	sync.mutex_lock(&_fmt_async.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	if _fmt_async.out_text != "" do delete(_fmt_async.out_text)
	_fmt_async.out_text = ""
	_fmt_async.ready = false
	_fmt_async.in_flight = false
	sync.mutex_unlock(&_fmt_async.mu)

	sync.mutex_lock(&_refs_st.mu)
	if _refs_st.query_sym != "" do delete(_refs_st.query_sym)
	for h in _refs_st.hits {
		delete(h.file_path)
		delete(h.preview)
	}
	delete(_refs_st.hits)
	_refs_st.hits = nil
	_refs_st.query_sym = ""
	_refs_st.searching = false
	_refs_st.tray_open = false
	context.allocator = prev_a
	sync.mutex_unlock(&_refs_st.mu)
}
