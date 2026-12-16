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
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import crash_journal "haati:engine/crash_journal"
import intel "haati:editor/odin_intel"
import odin_fmt "haati:editor/odin_intel/format"
import im "haati:external/odin-imgui"

// =============================================================================
// 1. Exhaustive `switch` Case Generator
// =============================================================================

build_exhaustive_switch_fix :: proc(
	src:         string,
	line_1based: int,
	allocator    := context.temp_allocator,
	active_file: string = "",
) -> (
	missing_csv: string,
	label:       string,
	insert_line: int,
	ok:          bool,
) {
	if line_1based <= 0 do return "", "", 0, false

	// Route 100% through AST + Package_Index `odin_intel.get_code_actions`
	// (handles local & imported enums, bit_sets, and tagged unions!).
	FRAG_HDR :: "package _frag\n"
	has_pkg := odin_source_has_package_decl(src)
	ls0, le0, _ := _line_slice_1based(src, line_1based)
	if ls0 < 0 do return "", "", 0, false
	first_ns := ls0
	for first_ns < le0 && (src[first_ns] == ' ' || src[first_ns] == '\t') {
		first_ns += 1
	}
	work_src := has_pkg ? src : strings.concatenate({FRAG_HDR, src}, context.temp_allocator)
	delta := has_pkg ? 0 : len(FRAG_HDR)
	// Error-tolerant recovery: if earlier lines in a live-edited buffer end with a dangling `.`
	// (e.g. `_ = st.hero.\n\tswitch st.mode {`), replace trailing `.\n` with `._\n` on a temp copy
	// so `core:odin/parser` doesn't swallow `switch` as the field name of `st.hero.switch`!
	sanitized_src := work_src
	if strings.contains(work_src, ".\n") || strings.contains(work_src, ".\r\n") {
		sb := strings.builder_make(0, len(work_src) + 16, context.temp_allocator)
		for i := 0; i < len(work_src); i += 1 {
			strings.write_byte(&sb, work_src[i])
			if work_src[i] == '.' && i + 1 < len(work_src) && (work_src[i + 1] == '\n' || work_src[i + 1] == '\r') {
				strings.write_byte(&sb, '_')
			}
		}
		sanitized_src = strings.to_string(sb)
	}
	san_line := has_pkg ? line_1based : (line_1based + 1)
	sls, sle, _ := _line_slice_1based(sanitized_src, san_line)
	san_off := sls >= 0 ? sls : (first_ns + delta)
	for san_off < sle && (sanitized_src[san_off] == ' ' || sanitized_src[san_off] == '\t') {
		san_off += 1
	}
	if doc := _prepare_intel_doc(sanitized_src, active_file); doc != nil {
		acts := intel.get_code_actions(doc, get_studio_intel_index(), get_compiler_semantics_store(), san_off, -1, -1, context.temp_allocator)
		for act in acts {
			if act.kind == .Populate_Switch_Cases && len(act.edits) > 0 {
				ed := act.edits[0]
				missing_ast := make([dynamic]string, 0, 8, context.temp_allocator)
				for raw_ln in strings.split_lines(ed.new_text, context.temp_allocator) {
					tr := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
					if strings.has_prefix(tr, "case ") && strings.has_suffix(tr, ":") {
						nm := strings.trim_space(tr[len("case ") : len(tr) - 1])
						if nm != "" do append(&missing_ast, nm)
					}
				}
				if len(missing_ast) > 0 {
					close_ln := _line_num_at_offset(sanitized_src, ed.start_off) - (has_pkg ? 0 : 1)
					return strings.join(missing_ast[:], "\n", allocator),
					       strings.clone(act.title, allocator),
					       max(close_ln, 1),
					       true
				}
			}
		}
	}
	return "", "", 0, false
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
	if strings.index_byte(missing_csv, '\n') >= 0 {
		for m in strings.split_lines(missing_csv, context.temp_allocator) {
			v := strings.trim_space(strings.trim_suffix(m, "\r"))
			if v == "" do continue
			fmt.sbprintf(&sb, "%scase %s:\n", base_ws, v)
		}
	} else {
		// Split only on top-level commas (outside `[]`, `()`, `{}`) so `matrix[4, 4]f32` / `proc(a, b: int)` stay intact.
		depth := 0
		seg_start := 0
		for i := 0; i <= len(missing_csv); i += 1 {
			if i < len(missing_csv) {
				ch := missing_csv[i]
				if ch == '[' || ch == '(' || ch == '{' do depth += 1
				else if (ch == ']' || ch == ')' || ch == '}') && depth > 0 do depth -= 1
				else if ch == ',' && depth == 0 {
					v := strings.trim_space(missing_csv[seg_start:i])
					if v != "" do fmt.sbprintf(&sb, "%scase %s:\n", base_ws, v)
					seg_start = i + 1
				}
			} else {
				v := strings.trim_space(missing_csv[seg_start:i])
				if v != "" do fmt.sbprintf(&sb, "%scase %s:\n", base_ws, v)
			}
		}
	}
	ins := strings.to_string(sb)
	if ins == "" do return "", 0, false
	// Find the last real code `}` on `close_txt`, ignoring string literals and `//` or `/* */` comments (`} // }`).
	close_rel := -1
	{
		in_dq, in_sq, in_bt, esc := false, false, false, false
		blk_c := 0
		for ci := 0; ci < len(close_txt); ci += 1 {
			c := close_txt[ci]
			if blk_c > 0 {
				if c == '/' && ci + 1 < len(close_txt) && close_txt[ci + 1] == '*' { blk_c += 1; ci += 1 }
				else if c == '*' && ci + 1 < len(close_txt) && close_txt[ci + 1] == '/' { blk_c -= 1; ci += 1 }
				continue
			}
			if esc { esc = false; continue }
			if in_bt { if c == '`' { in_bt = false }; continue }
			if in_dq { if c == '\\' { esc = true } else if c == '"' { in_dq = false }; continue }
			if in_sq { if c == '\\' { esc = true } else if c == '\'' { in_sq = false }; continue }
			if c == '/' && ci + 1 < len(close_txt) && close_txt[ci + 1] == '/' do break
			if c == '/' && ci + 1 < len(close_txt) && close_txt[ci + 1] == '*' { blk_c = 1; ci += 1; continue }
			if c == '`' { in_bt = true; continue }
			if c == '"' { in_dq = true; continue }
			if c == '\'' { in_sq = true; continue }
			if c == '}' do close_rel = ci
		}
	}
	if close_rel >= 0 && strings.trim_space(close_txt[:close_rel]) != "" {
		trim_rel := close_rel
		for trim_rel > 0 && (close_txt[trim_rel - 1] == ' ' || close_txt[trim_rel - 1] == '\t') {
			trim_rel -= 1
		}
		s_off := ls + trim_rel
		e_off := ls + close_rel
		ins_sl := strings.concatenate({"\n", ins, base_ws}, context.temp_allocator)
		out := strings.concatenate({src[:s_off], ins_sl, src[e_off:]}, allocator)
		return out, s_off + len(ins_sl), true
	}
	out := strings.concatenate({src[:ls], ins, src[ls:]}, allocator)
	return out, ls + len(ins), true
}

// =============================================================================
// 2. Tokenizer-Backed Idempotent Built-in Odin Formatter + Async Worker (`Shift+Alt+F`)
// =============================================================================

format_odin_source_builtin :: proc(src: string, use_tabs := false, allocator := context.temp_allocator) -> string {
	if strings.trim_space(src) == "" do return strings.clone(src, allocator)

	// Native in-process MIT `odinfmt` Wadler-Lindig AST printer (preserves comments & raw strings).
	// For package-less scratchpad snippets, temporarily wrap with a dummy `package` header.
	cfg := odin_fmt.DEFAULT_FORMAT_CONFIG
	cfg.tabs = use_tabs
	if odin_source_has_package_decl(src) {
		if formatted, ok := odin_fmt.format_odin_source(src, cfg, "<buffer>.odin", allocator); ok {
			return formatted
		}
		return strings.clone(src, allocator)
	}
	wrapped := strings.concatenate({"package _haati_fmt_tmp\n", src}, context.temp_allocator)
	if formatted, ok := odin_fmt.format_odin_source(wrapped, cfg, "<snippet>.odin", context.temp_allocator); ok {
		stripped := strings.trim_prefix(formatted, "package _haati_fmt_tmp\n")
		stripped = strings.trim_left(stripped, "\n")
		return strings.clone(stripped, allocator)
	}
	return strings.clone(src, allocator)
}

@(private = "file")
_Async_Format_State :: struct {
	mu:                sync.Mutex,
	in_flight:         bool,
	ready:             bool,
	req_target_id:     int,
	req_revision:      u64,
	out_text:          string,
	// Latest-wins double-buffer pending slot so overlapping requests NEVER get silently dropped!
	pending_valid:     bool,
	pending_target_id: int,
	pending_revision:  u64,
	pending_src:       string,
	pending_use_tabs:  bool,
}

@(private = "file")
_fmt_async: _Async_Format_State

format_document_async_request :: proc(target_id: int, rev: u64, src: string, use_tabs: bool) {
	def_alloc := runtime.default_allocator()
	src_clone := strings.clone(src, def_alloc)

	sync.mutex_lock(&_fmt_async.mu)
	if _fmt_async.in_flight {
		// Supersede any queued pending job with the latest revision; active worker drains it!
		if _fmt_async.pending_src != "" {
			delete(_fmt_async.pending_src, def_alloc)
		}
		_fmt_async.pending_valid     = true
		_fmt_async.pending_target_id = target_id
		_fmt_async.pending_revision  = rev
		_fmt_async.pending_src       = src_clone
		_fmt_async.pending_use_tabs  = use_tabs
		_fmt_async.ready             = false
		sync.mutex_unlock(&_fmt_async.mu)
		return
	}
	_fmt_async.in_flight     = true
	_fmt_async.ready         = false
	_fmt_async.req_target_id = target_id
	_fmt_async.req_revision  = rev
	sync.mutex_unlock(&_fmt_async.mu)

	_Job_Data :: struct {
		target_id: int,
		rev:       u64,
		src:       string,
		use_tabs:  bool,
	}
	jd := new(_Job_Data, def_alloc)
	jd.target_id = target_id
	jd.rev       = rev
	jd.src       = src_clone
	jd.use_tabs  = use_tabs

	t := thread.create_and_start_with_data(jd, proc(raw: rawptr) {
		context = runtime.default_context()
		context.assertion_failure_proc = crash_journal.assertion_failure
		def_alloc := runtime.default_allocator()
		jd := cast(^_Job_Data)raw
		cur_tid  := jd.target_id
		cur_rev  := jd.rev
		cur_src  := jd.src
		cur_tabs := jd.use_tabs
		free(jd, def_alloc)

		for {
			formatted := format_odin_source_builtin(cur_src, cur_tabs, def_alloc)
			delete(cur_src, def_alloc)
			free_all(context.temp_allocator)

			sync.mutex_lock(&_fmt_async.mu)
			if _fmt_async.pending_valid {
				// Discard superseded result and immediately drain the latest pending revision
				delete(formatted, def_alloc)
				cur_tid  = _fmt_async.pending_target_id
				cur_rev  = _fmt_async.pending_revision
				cur_src  = _fmt_async.pending_src
				cur_tabs = _fmt_async.pending_use_tabs
				_fmt_async.pending_src   = ""
				_fmt_async.pending_valid = false
				sync.mutex_unlock(&_fmt_async.mu)
				continue
			}
			if _fmt_async.out_text != "" do delete(_fmt_async.out_text, def_alloc)
			_fmt_async.req_target_id = cur_tid
			_fmt_async.req_revision  = cur_rev
			_fmt_async.out_text      = formatted
			_fmt_async.ready         = true
			_fmt_async.in_flight     = false
			sync.mutex_unlock(&_fmt_async.mu)
			break
		}
	}, self_cleanup = true)
	if t == nil {
		// Fallback cleanup if thread creation fails
		delete(jd.src, def_alloc)
		free(jd, def_alloc)
		sync.mutex_lock(&_fmt_async.mu)
		_fmt_async.in_flight = false
		sync.mutex_unlock(&_fmt_async.mu)
	}
}

format_document_async_poll :: proc(expected_target_id: int, expected_rev: u64, allocator := context.temp_allocator) -> (ready: bool, formatted: string) {
	sync.mutex_lock(&_fmt_async.mu)
	defer sync.mutex_unlock(&_fmt_async.mu)
	if !_fmt_async.ready do return false, ""
	// Leave results addressed to a different active surface untouched.
	if _fmt_async.req_target_id != expected_target_id do return false, ""
	if _fmt_async.req_revision != expected_rev {
		_fmt_async.ready = false
		delete(_fmt_async.out_text, runtime.default_allocator())
		_fmt_async.out_text = ""
		return false, ""
	}
	ready     = true
	formatted = strings.clone(_fmt_async.out_text, allocator)
	_fmt_async.ready = false
	delete(_fmt_async.out_text, runtime.default_allocator())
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
	mu:               sync.Mutex,
	searching:        bool,
	tray_open:        bool,
	query_sym:        string,
	req_rev:          u64,
	pub_rev:          u64,
	active_rev:       u64,
	cancel_requested: bool,
	workers:          [dynamic]^thread.Thread,
	hits:             [dynamic]Reference_Hit,
}

@(private = "file")
_refs_st: _Refs_Search_State

@(private = "package")
_tokenize_code_tokens :: proc(src: string, file_path: string, allocator := context.temp_allocator) -> []tokenizer.Token {
	if len(src) == 0 do return nil
	t: tokenizer.Tokenizer
	tokenizer.init(&t, src, file_path, proc(_p: tokenizer.Pos, _m: string, _a: ..any) {})
	tokens := make([dynamic]tokenizer.Token, 0, max(len(src) / 6, 32), allocator)
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF do break
		if tok.kind == .Comment do continue
		append(&tokens, tok)
	}
	return tokens[:]
}

@(private = "file")
_unquote_odin_string_token :: proc(raw: string) -> (val: string, ok: bool) {
	if len(raw) >= 2 && ((raw[0] == '"' && raw[len(raw) - 1] == '"') || (raw[0] == '`' && raw[len(raw) - 1] == '`')) {
		inner := raw[1 : len(raw) - 1]
		if len(inner) == 0 do return "", false
		// Callback procedure names must be valid Odin identifiers (never spaces/punctuation)
		if !is_odin_ident_char(inner[0]) || (inner[0] >= '0' && inner[0] <= '9') do return "", false
		for i in 1 ..< len(inner) {
			if !is_odin_ident_char(inner[i]) do return "", false
		}
		return inner, true
	}
	return "", false
}

@(private = "package")
_Callback_String_Ref :: struct {
	tok_idx:  int,
	proc_sym: string,
}

// Collects token indices of string-literal Blueprint/delegate callback targets such as:
//   - `hot.bind_action(self, "Jump", "On_Custom_Event", .Pressed, 10, false)`
//   - `hot.bind_action("Jump", "On_Custom_Event")`
//   - `hot.bind_vector(self, false, "On_Move", 10, false)`
//   - `hot.bind_debug_key(self, 32, "On_Debug", .Pressed)`
//   - `hot.bind_delegate(self, "On_Death", "Handle_Death")`
//   - `on_complete_proc = "On_EQS_Done"`
// Ignores comments, action/delegate name arguments, and arbitrary strings like `fmt.println(...)`.
@(private = "package")
_collect_callback_string_tokens :: proc(tokens: []tokenizer.Token, allocator := context.temp_allocator) -> []_Callback_String_Ref {
	if len(tokens) == 0 do return nil
	out := make([dynamic]_Callback_String_Ref, 0, 8, allocator)

	_Arg_Span :: struct {
		arg_name:    string,
		str_tok_idx: int,
		first_kind:  tokenizer.Token_Kind,
		first_text:  string,
	}

	_append_arg_span :: proc(args: ^[dynamic]_Arg_Span, tokens: []tokenizer.Token, arg_start, end_idx: int) {
		if end_idx <= arg_start do return
		val_start := arg_start
		aname := ""
		if arg_start + 1 < end_idx && tokens[arg_start].kind == .Ident && tokens[arg_start + 1].kind == .Eq {
			aname = tokens[arg_start].text
			val_start = arg_start + 2
		}
		st_idx := -1
		if val_start + 1 == end_idx && tokens[val_start].kind == .String {
			st_idx = val_start
		}
		fk := val_start < end_idx ? tokens[val_start].kind : tokenizer.Token_Kind.Invalid
		ft := val_start < end_idx ? tokens[val_start].text : ""
		append(args, _Arg_Span{arg_name = aname, str_tok_idx = st_idx, first_kind = fk, first_text = ft})
	}

	for i := 0; i < len(tokens); i += 1 {
		tok := tokens[i]
		// Pattern 1: struct field `on_complete_proc = "On_EQS_Done"`
		if tok.kind == .Ident && tok.text == "on_complete_proc" && i + 2 < len(tokens) &&
		   tokens[i + 1].kind == .Eq && tokens[i + 2].kind == .String {
			if unq, ok := _unquote_odin_string_token(tokens[i + 2].text); ok {
				append(&out, _Callback_String_Ref{tok_idx = i + 2, proc_sym = unq})
			}
			continue
		}

		// Pattern 2: `callee(...)` callback registration call
		if tok.kind != .Ident || i + 1 >= len(tokens) || tokens[i + 1].kind != .Open_Paren do continue
		callee := tok.text
		kind := 0 // 1 = action/delegate (2 strings), 2 = vector/debug_key (1 string)
		fixed_idx := -1
		switch callee {
		case "bind_action", "bind_delegate", "bind_input", "bind_input_u32", "bind_input_bitset", "bind_input_enum",
		     "bind_on_event", "bind_on_gameplay_event", "subscribe_delegate", "bind_delegate_listener":
			kind = 1
		case "bind_action_self", "bind_delegate_self", "bind_input_self_u32":
			kind = 1; fixed_idx = 1
		case "bind_action_ctx", "bind_delegate_ctx", "bind_input_id_u32", "bind_input_id_bitset", "bind_input_action_enum_u32", "bind_input_action_enum_bitset", "bind_input_action_enum_flag":
			kind = 1; fixed_idx = 2
		case "bind_action_api", "bind_delegate_api":
			kind = 1; fixed_idx = 3
		case "bind_vector", "bind_debug_key", "bind_move", "bind_look", "swap_input", "bind_on_hit", "bind_on_overlap":
			kind = 2
		case "bind_vector_self", "bind_debug_key_self":
			kind = 2; fixed_idx = 1
		case "bind_vector_ctx", "bind_debug_key_ctx":
			kind = 2; fixed_idx = 2
		case "bind_vector_api", "bind_debug_key_api":
			kind = 2; fixed_idx = 3
		}
		if kind == 0 do continue

		// Split top-level arguments inside `(` ... `)`
		args := make([dynamic]_Arg_Span, 0, 8, context.temp_allocator)
		j := i + 2
		depth := 1
		arg_start := j
		for j < len(tokens) && depth > 0 {
			tk := tokens[j].kind
			if tk == .Open_Paren || tk == .Open_Brace || tk == .Open_Bracket {
				depth += 1
			} else if tk == .Close_Paren || tk == .Close_Brace || tk == .Close_Bracket {
				depth -= 1
				if depth == 0 {
					_append_arg_span(&args, tokens, arg_start, j)
					break
				}
			} else if tk == .Comma && depth == 1 {
				_append_arg_span(&args, tokens, arg_start, j)
				arg_start = j + 1
			}
			j += 1
		}

		if len(args) == 0 do continue
		hit_tok_idx := -1
		for a in args {
			if a.arg_name == "target_proc" && a.str_tok_idx >= 0 {
				hit_tok_idx = a.str_tok_idx
				break
			}
		}
		if hit_tok_idx < 0 {
			tgt_idx := fixed_idx
			if tgt_idx < 0 {
				if kind == 1 {
					if args[0].str_tok_idx >= 0 {
						tgt_idx = 1
					} else if len(args) >= 4 && args[3].str_tok_idx >= 0 && (args[0].first_text == "api" || args[2].str_tok_idx >= 0) {
						tgt_idx = 3
					} else if len(args) >= 3 && args[2].str_tok_idx >= 0 {
						tgt_idx = 2
					} else if len(args) >= 2 && args[1].str_tok_idx >= 0 && args[0].first_text != "self" {
						// Self overload where `action_name` is a const/variable: `hot.bind_action(JUMP_ACT, "On_Jump", .Pressed)`
						is_self_var_act := len(args) == 2 ||
							args[2].first_kind == .Period ||
							args[2].first_kind == .Integer ||
							args[2].first_text == "true" ||
							args[2].first_text == "false" ||
							args[2].arg_name != ""
						if is_self_var_act {
							tgt_idx = 1
						}
					}
				} else {
					if len(args) >= 2 && args[1].str_tok_idx >= 0 {
						tgt_idx = 1
					} else if len(args) >= 3 && args[2].str_tok_idx >= 0 {
						tgt_idx = 2
					} else if len(args) >= 4 && args[3].str_tok_idx >= 0 {
						tgt_idx = 3
					}
				}
			}
			if tgt_idx >= 0 && tgt_idx < len(args) && args[tgt_idx].str_tok_idx >= 0 {
				hit_tok_idx = args[tgt_idx].str_tok_idx
			}
		}

		if hit_tok_idx >= 0 && hit_tok_idx < len(tokens) {
			if unq, ok := _unquote_odin_string_token(tokens[hit_tok_idx].text); ok {
				append(&out, _Callback_String_Ref{tok_idx = hit_tok_idx, proc_sym = unq})
			}
		}
	}
	return out[:]
}

@(private = "package")
_callback_sym_matches :: proc(cb_sym, sym_name: string) -> bool {
	if cb_sym == "" || sym_name == "" do return false
	if cb_sym == sym_name do return true
	if sep := strings.index(cb_sym, "__proc_"); sep >= 0 {
		return cb_sym[sep + len("__proc_"):] == sym_name
	}
	return false
}

// Counts Blueprint/delegate string-literal callback references to `sym_name` in `src`
// (excluding comments, non-callback strings, and input action names).
count_callback_string_refs_in_text :: proc(src: string, sym_name: string) -> int {
	if sym_name == "" || len(src) == 0 || !strings.contains(src, sym_name) do return 0
	tokens := _tokenize_code_tokens(src, "buffer.odin", context.temp_allocator)
	cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
	cnt := 0
	for cb in cbs {
		if _callback_sym_matches(cb.proc_sym, sym_name) {
			cnt += 1
		}
	}
	return cnt
}

// If `byte_offset` falls inside a callback string literal (e.g. `"On_Custom_Event"` in
// `hot.bind_action(self, "Jump", "On_Custom_Event", ...)`), returns the target procedure name.
extract_callback_string_at :: proc(src: string, byte_offset: int, allocator := context.temp_allocator) -> (sym: string, ok: bool) {
	if len(src) == 0 || byte_offset < 0 || byte_offset > len(src) do return "", false
	tokens := _tokenize_code_tokens(src, "buffer.odin", context.temp_allocator)
	cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
	for cb in cbs {
		tok := tokens[cb.tok_idx]
		t0 := tok.pos.offset
		t1 := t0 + len(tok.text)
		if byte_offset >= t0 && byte_offset <= t1 {
			clean := cb.proc_sym
			if sep := strings.index(clean, "__proc_"); sep >= 0 {
				clean = clean[sep + len("__proc_"):]
			}
			return strings.clone(clean, allocator), true
		}
	}
	return "", false
}

// Extracts `(ident, receiver, is_callback_str, ok)` at `byte_offset` in `src`, supporting:
//   - Callback string literals (`"On_Custom_Event"` inside `hot.bind_action(...)`)
//   - Qualified identifiers (`hot.bind_action` -> ident="bind_action", receiver="hot")
//   - Bare identifiers (`On_Custom_Event`, `hot`, `State`)
extract_symbol_at_offset :: proc(
	src:         string,
	byte_offset: int,
	allocator := context.temp_allocator,
) -> (ident: string, receiver: string, is_callback_str: bool, ok: bool) {
	if len(src) == 0 do return "", "", false, false
	off := clamp(byte_offset, 0, len(src))
	if cb, cb_ok := extract_callback_string_at(src, off, allocator); cb_ok {
		return cb, "", true, true
	}
	if off > 0 {
		if cb, cb_ok := extract_callback_string_at(src, off - 1, allocator); cb_ok {
			return cb, "", true, true
		}
	}
	ls := off
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	le := off
	for le < len(src) && src[le] != '\n' && src[le] != '\r' do le += 1
	line := le > ls ? src[ls:le] : ""
	col := clamp(off - ls, 0, len(line))
	if id, rec, iok := odin_ident_at(line, col); iok {
		return strings.clone(id, allocator), rec != "" ? strings.clone(rec, allocator) : "", false, true
	}
	if col > 0 {
		if id, rec, iok := odin_ident_at(line, col - 1); iok {
			return strings.clone(id, allocator), rec != "" ? strings.clone(rec, allocator) : "", false, true
		}
	}
	return "", "", false, false
}

find_references_in_text :: proc(
	file_path: string,
	src:       string,
	sym_name:  string,
	out:       ^[dynamic]Reference_Hit,
	allocator  : mem.Allocator,
) {
	if sym_name == "" || len(src) == 0 || !strings.contains(src, sym_name) do return
	tokens := _tokenize_code_tokens(src, file_path, context.temp_allocator)
	ls_starts := compute_line_starts(src, context.temp_allocator)

	_make_preview :: proc(src: string, ls_starts: []int, line: int) -> string {
		ln_idx := clamp(line - 1, 0, max(len(ls_starts) - 1, 0))
		ls := ls_starts[ln_idx]
		le := ln_idx + 1 < len(ls_starts) ? (ls_starts[ln_idx + 1] - 1) : len(src)
		if le > ls && src[le - 1] == '\r' do le -= 1
		preview := le > ls ? strings.trim_space(src[ls:le]) : ""
		if len(preview) > 96 do preview = widgets.utf8_safe_prefix(preview, 96)
		return preview
	}

	for tok, ti in tokens {
		if tok.kind != .Ident || tok.text != sym_name do continue
		is_write := false
		if ti + 1 < len(tokens) {
			nk := tokens[ti + 1].kind
			if nk == .Colon || nk == .Eq || nk == .Add_Eq || nk == .Sub_Eq || nk == .Mul_Eq || nk == .Quo_Eq {
				is_write = true
			}
		}
		preview := _make_preview(src, ls_starts, tok.pos.line)
		append(out, Reference_Hit{
			file_path = strings.clone(file_path, allocator),
			line      = tok.pos.line,
			col       = tok.pos.column,
			end_col   = tok.pos.column + len(tok.text),
			preview   = strings.clone(preview, allocator),
			is_write  = is_write,
		})
	}

	// Also match Blueprint/delegate string-literal callback references (`"On_Custom_Event"`)
	cbs := _collect_callback_string_tokens(tokens, context.temp_allocator)
	for cb in cbs {
		if !_callback_sym_matches(cb.proc_sym, sym_name) do continue
		tok := tokens[cb.tok_idx]
		preview := _make_preview(src, ls_starts, tok.pos.line)
		append(out, Reference_Hit{
			file_path = strings.clone(file_path, allocator),
			line      = tok.pos.line,
			col       = tok.pos.column + 1,
			end_col   = tok.pos.column + 1 + len(cb.proc_sym),
			preview   = strings.clone(preview, allocator),
			is_write  = false,
		})
	}
}

refs_search_request :: proc(
	sym_name:       string,
	open_tabs_only: []Dirty_File_Overlay = nil,
	open_tray       := true,
	extra_files:    []string = nil,
	anchor_line:    int = 0,
) {
	sym := strings.trim_space(sym_name)
	if sym == "" do return

	_Ref_Job :: struct {
		sym:          string,
		rev:          u64,
		active_path:  string,
		active_code:  string,
		active_off:   int,
		active_ver:   u64,
		overlays:     [dynamic]Dirty_File_Overlay,
		overlay_vers: [dynamic]u64,
		extra_files:  [dynamic]string,
		roots:        [dynamic]string,
	}

	doc_vers := intel.document_store_snapshot_versions(get_studio_doc_store(), context.temp_allocator)
	lookup_ver :: proc(vers: map[string]u64, p: string) -> u64 {
		if p == "" || len(vers) == 0 do return 0
		return vers[intel.canonical_path_key(p, context.temp_allocator)]
	}

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	job := new(_Ref_Job)
	job.sym = strings.clone(sym)
	active_pkg_dir := ""
	if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		at := &_studio.tabs[_studio.active_tab]
		if at.abs_path != "" {
			job.active_path = strings.clone(at.abs_path)
			job.active_code = strings.clone(_c_buf_string(at.buf))
			job.active_off  = clamp(_studio.ide.cursor_pos, 0, len(job.active_code))
			// When triggered from a CodeLens pill on `anchor_line`, snap `active_off` directly onto
			// `sym` on that line (instead of `{` at EOL) so AST workspace references resolve cleanly!
			if anchor_line > 0 && len(job.active_code) > 0 {
				ls_a, _, ltxt_a := _line_slice_1based(job.active_code, anchor_line)
				if idx_s := strings.index(ltxt_a, sym); idx_s >= 0 {
					job.active_off = clamp(ls_a + idx_s, 0, len(job.active_code))
				}
			}
			job.active_ver  = lookup_ver(doc_vers, at.abs_path)
			active_pkg_dir  = at.pkg_dir != "" ? at.pkg_dir : filepath.dir(at.abs_path)
		}
	}
	job.overlays = make([dynamic]Dirty_File_Overlay, 0, len(_studio.tabs) + len(open_tabs_only))
	job.overlay_vers = make([dynamic]u64, 0, len(_studio.tabs) + len(open_tabs_only))
	job.extra_files = make([dynamic]string, 0, len(extra_files))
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
			append(&job.overlay_vers, lookup_ver(doc_vers, ov.abs_path))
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
			append(&job.overlay_vers, lookup_ver(doc_vers, tb.abs_path))
		}
	}
	for ef in extra_files {
		if ef == "" || !os.exists(ef) || os.is_dir(ef) do continue
		norm := _norm_slashes_alloc(ef, context.temp_allocator)
		lo := strings.to_lower(norm, context.temp_allocator)
		if !(lo in seen_files) {
			seen_files[lo] = true
			append(&job.extra_files, strings.clone(ef))
		}
	}

	job.roots = make([dynamic]string, 0, 6)
	seen_roots := make(map[string]bool, 8, context.temp_allocator)
	_push_ref_root :: proc(roots: ^[dynamic]string, seen: ^map[string]bool, dir: string) {
		if dir == "" || !os.is_dir(dir) do return
		norm := _norm_slashes_alloc(dir, context.temp_allocator)
		key  := strings.to_lower(strings.trim_right(norm, "/"), context.temp_allocator)
		if key == "" || key in seen^ do return
		seen^[key] = true
		append(roots, strings.clone(dir))
	}
	// ALWAYS include the active script's own package directory first so callers inside engine/core/plugin
	// packages (e.g. `haati/editor/code_studio/`, `core_components/physics3d/`) are NEVER missed!
	if active_pkg_dir != "" {
		_push_ref_root(&job.roots, &seen_roots, active_pkg_dir)
		// If the active file lives inside an engine/editor/core_components tree, also scan its parent module dir
		// so cross-package callers (e.g. `haati/editor/` calling `code_studio` procs) are discovered too.
		if is_engine_script_path(job.active_path) {
			if par := filepath.dir(active_pkg_dir); par != "" && par != active_pkg_dir {
				_push_ref_root(&job.roots, &seen_roots, par)
			}
		}
	}
	if engine.has_active_project() {
		_push_ref_root(&job.roots, &seen_roots, engine.active_project_root())
	}
	if eng := engine.engine_root(context.temp_allocator); eng != "" {
		if hs, err := filepath.join({eng, "haati", "hot_scripts"}, context.temp_allocator); err == nil {
			_push_ref_root(&job.roots, &seen_roots, hs)
		}
		if as, err := filepath.join({eng, "haati", "assets", "scripts"}, context.temp_allocator); err == nil {
			_push_ref_root(&job.roots, &seen_roots, as)
		}
	}
	context.allocator = prev_a

	sync.mutex_lock(&_refs_st.mu)
	// Reap already-finished worker threads so handles never accumulate.
	for wi := len(_refs_st.workers) - 1; wi >= 0; wi -= 1 {
		if thread.is_done(_refs_st.workers[wi]) {
			done_th := _refs_st.workers[wi]
			ordered_remove(&_refs_st.workers, wi)
			thread.join(done_th)
			thread.destroy(done_th)
		}
	}
	sync.atomic_store(&_refs_st.cancel_requested, false)
	_refs_st.req_rev  += 1
	job.rev            = _refs_st.req_rev
	sync.atomic_store(&_refs_st.active_rev, job.rev)
	_refs_st.searching = true
	if open_tray do _refs_st.tray_open = true
	if _refs_st.query_sym != "" do delete(_refs_st.query_sym, runtime.default_allocator())
	_refs_st.query_sym = strings.clone(sym, runtime.default_allocator())
	sync.mutex_unlock(&_refs_st.mu)

	th := thread.create_and_start_with_data(job, proc(raw: rawptr) {
		context = runtime.default_context()
		context.assertion_failure_proc = crash_journal.assertion_failure
		job := cast(^_Ref_Job)raw
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		a_alloc := mem.dynamic_arena_allocator(&arena)

		_refs_cancelled :: #force_inline proc(job_rev: u64) -> bool {
			return sync.atomic_load(&_refs_st.cancel_requested) || sync.atomic_load(&_refs_st.active_rev) != job_rev
		}

		results := make([dynamic]Reference_Hit, 0, 32, runtime.default_allocator())
		scanned := make(map[string]bool, 128, a_alloc)

		// Primary AST + type-scoped workspace reference engine (`odin_intel.find_workspace_references`)
		used_ast_refs := false
		if !_refs_cancelled(job.rev) && job.active_path != "" && len(job.active_code) > 0 && odin_source_has_package_decl(job.active_code) {
			id_s, id_e, has_id := intel.ident_bounds_at(job.active_code, job.active_off)
			if has_id && job.active_code[id_s:id_e] == job.sym {
				ast_doc: intel.Document
				if intel.document_init(&ast_doc, job.active_path, a_alloc) {
					defer intel.document_destroy(&ast_doc, a_alloc)
					intel.document_update(&ast_doc, job.active_code, job.active_ver)
					open_docs := make([dynamic]^intel.Document, 0, len(job.overlays), a_alloc)
					defer {
						for od in open_docs {
							intel.document_destroy(od, a_alloc)
							free(od, a_alloc)
						}
					}
					for ov, ovi in job.overlays {
						if _refs_cancelled(job.rev) do break
						if strings.equal_fold(ov.abs_path, job.active_path) do continue
						od := new(intel.Document, a_alloc)
						if intel.document_init(od, ov.abs_path, a_alloc) {
							ov_ver := ovi < len(job.overlay_vers) ? job.overlay_vers[ovi] : u64(0)
							intel.document_update(od, ov.code, ov_ver)
							append(&open_docs, od)
						} else {
							free(od, a_alloc)
						}
					}
					if !_refs_cancelled(job.rev) {
						ast_refs := intel.find_workspace_references(
							&ast_doc,
							get_studio_intel_index(),
							get_compiler_semantics_store(),
							job.active_off,
							open_docs[:],
							job.roots[:],
							a_alloc,
						)
						if len(ast_refs) > 0 {
							used_ast_refs = true
							for ar in ast_refs {
								span_len := max(ar.end_off - ar.start_off, len(job.sym))
								append(&results, Reference_Hit{
									file_path = strings.clone(ar.file_path, runtime.default_allocator()),
									line      = ar.line,
									col       = ar.col,
									end_col   = ar.col + span_len,
									preview   = strings.clone(ar.preview, runtime.default_allocator()),
									is_write  = ar.is_def,
								})
							}
						}
					}
				}
			}
		}

		if !used_ast_refs && !_refs_cancelled(job.rev) {
			for ov in job.overlays {
				if _refs_cancelled(job.rev) do break
				norm, _ := strings.replace_all(strings.to_lower(ov.abs_path, a_alloc), "\\", "/", a_alloc)
				scanned[norm] = true
				find_references_in_text(ov.abs_path, ov.code, job.sym, &results, runtime.default_allocator())
			}
			for ef in job.extra_files {
				if _refs_cancelled(job.rev) do break
				norm, _ := strings.replace_all(strings.to_lower(ef, a_alloc), "\\", "/", a_alloc)
				if norm in scanned do continue
				scanned[norm] = true
				if raw_f, ferr := os.read_entire_file(ef, a_alloc); ferr == nil {
					find_references_in_text(ef, string(raw_f), job.sym, &results, runtime.default_allocator())
				}
			}

			// Scan `.odin` files under active workspace roots (bounded depth 5)
			_walk_refs :: proc(dir, sym: string, depth: int, job_rev: u64, scanned: ^map[string]bool, out: ^[dynamic]Reference_Hit, a_alloc: mem.Allocator) {
				if depth > 5 || dir == "" || !os.is_dir(dir) do return
				if sync.atomic_load(&_refs_st.cancel_requested) || sync.atomic_load(&_refs_st.active_rev) != job_rev do return
				dh, derr := os.open(dir)
				if derr != nil do return
				defer os.close(dh)
				entries, rerr := os.read_dir(dh, -1, a_alloc)
				if rerr != nil do return
				for fi in entries {
					if sync.atomic_load(&_refs_st.cancel_requested) || sync.atomic_load(&_refs_st.active_rev) != job_rev do return
					if strings.has_prefix(fi.name, ".") do continue
					full, _ := filepath.join({dir, fi.name}, a_alloc)
					if fi.type == .Directory {
						if fi.name != "builds" && fi.name != "cache" {
							_walk_refs(full, sym, depth + 1, job_rev, scanned, out, a_alloc)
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
				if _refs_cancelled(job.rev) do break
				_walk_refs(r, job.sym, 0, job.rev, &scanned, &results, a_alloc)
			}
		}

		sync.mutex_lock(&_refs_st.mu)
		if !sync.atomic_load(&_refs_st.cancel_requested) && job.rev == _refs_st.req_rev {
			prev_a2 := context.allocator
			context.allocator = runtime.default_allocator()
			for h in _refs_st.hits {
				delete(h.file_path)
				delete(h.preview)
			}
			clear(&_refs_st.hits)
			for h in results do append(&_refs_st.hits, h)
			delete(results)
			_refs_st.pub_rev   = job.rev
			_refs_st.searching = false
			context.allocator = prev_a2
		} else {
			for h in results {
				delete(h.file_path)
				delete(h.preview)
			}
			delete(results)
			if job.rev == _refs_st.req_rev {
				_refs_st.searching = false
			}
		}
		sync.mutex_unlock(&_refs_st.mu)

		for ov in job.overlays { delete(ov.abs_path); delete(ov.code) }
		delete(job.overlays)
		delete(job.overlay_vers)
		for ef in job.extra_files do delete(ef)
		delete(job.extra_files)
		for r in job.roots do delete(r)
		delete(job.roots)
		if job.active_path != "" do delete(job.active_path)
		if job.active_code != "" do delete(job.active_code)
		delete(job.sym)
		free(job)
		mem.dynamic_arena_destroy(&arena)
		free_all(context.temp_allocator)
	}, self_cleanup = false)

	if th != nil {
		prev_w := context.allocator
		context.allocator = runtime.default_allocator()
		sync.mutex_lock(&_refs_st.mu)
		append(&_refs_st.workers, th)
		sync.mutex_unlock(&_refs_st.mu)
		context.allocator = prev_w
	} else {
		prev_fb := context.allocator
		context.allocator = runtime.default_allocator()
		for ov in job.overlays { delete(ov.abs_path); delete(ov.code) }
		delete(job.overlays)
		delete(job.overlay_vers)
		for ef in job.extra_files do delete(ef)
		delete(job.extra_files)
		for r in job.roots do delete(r)
		delete(job.roots)
		if job.active_path != "" do delete(job.active_path)
		if job.active_code != "" do delete(job.active_code)
		delete(job.sym)
		free(job)
		context.allocator = prev_fb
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

// Jumps Code Studio cleanly to a `Reference_Hit` (opening the target file tab if needed).
refs_jump_to_hit :: proc(h: Reference_Hit, from_embedded: bool = false, embedded_file: string = "") {
	same_emb := from_embedded && embedded_file != "" && engine.paths_equal(h.file_path, embedded_file)
	if same_emb {
		for &tb in _studio.tabs {
			if engine.paths_equal(tb.abs_path, embedded_file) {
				_jump_to_tab_line(&tb, h.line, h.col)
				break
			}
		}
	} else if os.exists(h.file_path) {
		if open_file_in_studio(h.file_path, h.line) && _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
			_jump_to_tab_line(&_studio.tabs[_studio.active_tab], h.line, h.col)
		}
		if from_embedded {
			wnd.open("odin_micro_studio")
		}
	} else if _studio.active_tab >= 0 && _studio.active_tab < len(_studio.tabs) {
		_jump_to_tab_line(&_studio.tabs[_studio.active_tab], h.line, h.col)
	}
}

draw_references_tray :: proc(height: f32 = 128.0, from_embedded: bool = false, embedded_file: string = "") {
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
				im.TextDisabledUnformatted("No references found in open buffers or workspace packages.")
			}
			for h, hi in hits {
				tag := h.is_write ? "[Def] " : "[Call]"
				tcol := h.is_write ? p.status_warning : p.status_info
				widgets.text_coloredf(tcol, "%s", tag)
				im.SameLine(0, 6)
				row_lbl := fmt.ctprintf("%s:%d:%d  %s##ref_hit_%d", filepath.base(h.file_path), h.line, h.col, h.preview, hi)
				if im.Selectable(row_lbl) {
					refs_jump_to_hit(h, from_embedded, embedded_file)
				}
			}
		}
		im.EndChild()
	}
	im.EndChild()
	im.PopStyleColor()
}

// =============================================================================
// 4. Proc_Catalog-Backed Go-to-Definition Resolver (Current File, Sibling Package,
//    `haati:*`, `core:*`, `base:*`, `vendor:*`, `project:*`, Relative, & Package Alias)
// =============================================================================

Def_Location_Kind :: enum u8 {
	None = 0,
	Current_Buffer,
	Same_Package_File,
	Proc_Catalog_Entry,
	Package_Import,
	Hot_Proc_Registry,
	Workspace_File,
}

Def_Location :: struct {
	abs_path:    string,
	line:        int,
	col:         int,
	symbol_name: string,
	import_path: string,
	kind:        Def_Location_Kind,
}

destroy_def_location :: proc(loc: ^Def_Location, allocator := context.allocator) {
	if loc == nil do return
	if loc.abs_path != ""    do delete(loc.abs_path, allocator)
	if loc.symbol_name != "" do delete(loc.symbol_name, allocator)
	if loc.import_path != "" do delete(loc.import_path, allocator)
	loc^ = {}
}

// Checks whether `tokens[idx]` is a declared identifier on the LHS of an Odin declaration,
// including grouped multi-name declarations (`a, b: f32`, `Tint, Accent: [4]f32`, `x, y := 1, 2`),
// while rejecting `case A, B:`, selector fields (`.foo`), and RHS expressions.
@(private = "file")
_is_ident_in_decl_lhs :: proc(tokens: []tokenizer.Token, idx: int) -> (is_decl: bool, is_const_decl: bool, colon_idx: int) {
	if idx < 0 || idx >= len(tokens) || tokens[idx].kind != .Ident do return false, false, -1
	if idx > 0 {
		pk := tokens[idx - 1].kind
		if pk == .Period || pk == .Eq || pk == .Colon || pk == .Arrow_Right || pk == .Case {
			return false, false, -1
		}
	}
	// Walk backward across preceding `Ident ,` pairs to make sure this group isn't a `case` or RHS list
	head := idx
	for head >= 2 && tokens[head - 1].kind == .Comma && tokens[head - 2].kind == .Ident {
		head -= 2
	}
	if head > 0 {
		pk := tokens[head - 1].kind
		if pk == .Case || pk == .Period || pk == .Eq || pk == .Return || pk == .Add || pk == .Sub || pk == .Mul || pk == .Quo {
			return false, false, -1
		}
	}
	// Walk forward across `, Ident` pairs (grouped declarations like `a, b, c: f32` or `x, y := 1, 2`)
	k := idx + 1
	for k + 1 < len(tokens) && tokens[k].kind == .Comma && tokens[k + 1].kind == .Ident {
		k += 2
	}
	if k < len(tokens) && tokens[k].kind == .Colon {
		is_const := (k + 1 < len(tokens) && tokens[k + 1].kind == .Colon)
		return true, is_const, k
	}
	return false, false, -1
}

// Extracts the base struct/type name after a declaration's `:` (`st: ^State`, `st := State{}`, `st := &State{}`).
@(private = "file")
_extract_decl_struct_type :: proc(tokens: []tokenizer.Token, colon_idx: int) -> string {
	if colon_idx < 0 || colon_idx + 1 >= len(tokens) do return ""
	k := colon_idx + 1
	// Case 1: inferred short declaration `st := State{}` / `st := &State{}` / `st := new(State)`
	if tokens[k].kind == .Eq {
		k += 1
		if k < len(tokens) && tokens[k].kind == .And {
			k += 1
		}
		if k + 2 < len(tokens) && tokens[k].kind == .Ident && tokens[k].text == "new" && tokens[k + 1].kind == .Open_Paren {
			k += 2
			if k + 2 < len(tokens) && tokens[k].kind == .Ident && tokens[k + 1].kind == .Period {
				k += 2
			}
			if k < len(tokens) && tokens[k].kind == .Ident do return tokens[k].text
			return ""
		}
		if k + 2 < len(tokens) && tokens[k].kind == .Ident && tokens[k + 1].kind == .Period {
			k += 2
		}
		if k + 1 < len(tokens) && tokens[k].kind == .Ident && tokens[k + 1].kind == .Open_Brace {
			return tokens[k].text
		}
		return ""
	}
	if tokens[k].kind == .Colon do return "" // `::` constant decl, not a typed var

	// Case 2: explicit type annotation `st: ^State`, `st: []State`, `st: [dynamic]State`, `st: pkg.State`
	for k < len(tokens) {
		tk := tokens[k].kind
		if tk == .Pointer || tk == .Ellipsis || tk == .Distinct {
			k += 1
			continue
		}
		if tk == .Open_Bracket {
			br := 1
			k += 1
			for k < len(tokens) && br > 0 {
				if tokens[k].kind == .Open_Bracket do br += 1
				else if tokens[k].kind == .Close_Bracket do br -= 1
				k += 1
			}
			continue
		}
		if tk == .Ident {
			if k + 2 < len(tokens) && tokens[k + 1].kind == .Period && tokens[k + 2].kind == .Ident {
				return tokens[k + 2].text
			}
			return tokens[k].text
		}
		break
	}
	return ""
}

// Locates a package-scope Odin declaration `<ident> :: ...` (or global var `<ident> : ...`, including
// grouped decls AND declarations inside top-level `when ... { ... }` and `foreign ... { ... }` blocks!)
// using the real Odin tokenizer so comments and string literals never false-match.
@(private = "file")
_find_odin_decl_in_text :: proc(src: string, ident: string) -> (line: int, col: int, found: bool) {
	if ident == "" || len(src) == 0 || !strings.contains(src, ident) do return 0, 0, false
	tokens := _tokenize_code_tokens(src, "decl_scan.odin", context.temp_allocator)
	brace_stack := make([dynamic]bool, 0, 16, context.temp_allocator) // true = package-scope `when`/`foreign` block
	non_pkg_depth := 0
	pending_pkg_block := false
	paren_d, brack_d := 0, 0
	fb_line, fb_col := 0, 0
	for i := 0; i < len(tokens); i += 1 {
		tk := tokens[i]
		if non_pkg_depth == 0 && paren_d == 0 && brack_d == 0 {
			if tk.kind == .When {
				pending_pkg_block = true
			} else if tk.kind == .Foreign {
				// `foreign import ...` has no `{}` block; `foreign lib { ... }` / `foreign { ... }` does!
				if i + 1 >= len(tokens) || tokens[i + 1].kind != .Import {
					pending_pkg_block = true
				}
			} else if tk.kind == .Proc || tk.kind == .Struct || tk.kind == .Enum || tk.kind == .Union || tk.kind == .Bit_Field || tk.kind == .Semicolon {
				pending_pkg_block = false
			} else if tk.kind == .Ident && tk.text == ident {
				if is_d, is_const, _ := _is_ident_in_decl_lhs(tokens, i); is_d {
					if is_const {
						return tk.pos.line, tk.pos.column, true
					}
					if fb_line == 0 {
						fb_line = tk.pos.line
						fb_col  = tk.pos.column
					}
				}
			}
		}
		#partial switch tk.kind {
		case .Open_Brace:
			is_pkg_blk := (non_pkg_depth == 0 && paren_d == 0 && brack_d == 0 && pending_pkg_block)
			append(&brace_stack, is_pkg_blk)
			if !is_pkg_blk {
				non_pkg_depth += 1
			}
			pending_pkg_block = false
		case .Close_Brace:
			was_pkg_blk := false
			if len(brace_stack) > 0 {
				was_pkg_blk = pop(&brace_stack)
			}
			if !was_pkg_blk {
				non_pkg_depth = max(non_pkg_depth - 1, 0)
			} else if non_pkg_depth == 0 && i + 1 < len(tokens) && tokens[i + 1].kind == .Else {
				// Keep `when ... { ... } else { ... }` / `else when ... { ... }` at package scope!
				pending_pkg_block = true
			}
		case .Open_Paren:    paren_d += 1
		case .Close_Paren:   paren_d = max(paren_d - 1, 0)
		case .Open_Bracket:  brack_d += 1
		case .Close_Bracket: brack_d = max(brack_d - 1, 0)
		}
	}
	if fb_line > 0 {
		return fb_line, fb_col, true
	}
	return 0, 0, false
}

// Finds a struct field declaration (`field_name:` or grouped `Tint, Accent: [4]f32`) inside top-level
// `struct { ... }` declarations in `src`. When `preferred_struct` is non-empty, prioritizes that struct!
@(private = "file")
_find_struct_field_in_text :: proc(src: string, field_name: string, preferred_struct: string = "") -> (line: int, col: int, found: bool) {
	if field_name == "" || len(src) == 0 || !strings.contains(src, field_name) do return 0, 0, false
	tokens := _tokenize_code_tokens(src, "field_scan.odin", context.temp_allocator)
	in_struct_depth := 0
	cur_struct_name := ""
	brace_d := 0
	fb_line, fb_col := 0, 0

	for i := 0; i < len(tokens); i += 1 {
		tk := tokens[i]
		if tk.kind == .Struct && brace_d == 0 {
			// Detect enclosing `StructName :: struct { ... }`
			cur_struct_name = ""
			if i >= 3 && tokens[i - 1].kind == .Colon && tokens[i - 2].kind == .Colon && tokens[i - 3].kind == .Ident {
				cur_struct_name = tokens[i - 3].text
			}
			for j := i + 1; j < len(tokens); j += 1 {
				if tokens[j].kind == .Open_Brace {
					in_struct_depth = 1
					brace_d = 1
					i = j
					break
				}
				if tokens[j].kind == .Semicolon do break
			}
			continue
		}
		if in_struct_depth > 0 {
			if brace_d == 1 && tk.kind == .Ident && tk.text == field_name {
				if is_d, _, _ := _is_ident_in_decl_lhs(tokens, i); is_d {
					if preferred_struct == "" || cur_struct_name == preferred_struct {
						return tk.pos.line, tk.pos.column, true
					}
					if fb_line == 0 {
						fb_line = tk.pos.line
						fb_col  = tk.pos.column
					}
				}
			}
			if tk.kind == .Open_Brace {
				brace_d += 1
			} else if tk.kind == .Close_Brace {
				brace_d -= 1
				if brace_d <= 0 {
					in_struct_depth = 0
					cur_struct_name = ""
					brace_d = 0
				}
			}
		} else {
			if tk.kind == .Open_Brace do brace_d += 1
			else if tk.kind == .Close_Brace do brace_d = max(brace_d - 1, 0)
		}
	}
	if fb_line > 0 {
		return fb_line, fb_col, true
	}
	return 0, 0, false
}

// Scope-aware struct type resolver for `var_name` (`st: ^State` -> `"State"`, `enemies: []Enemy` -> `"Enemy"`):
//   1. When `cursor_line > 0`, checks ONLY the procedure enclosing `cursor_line` first (never leaks closed earlier procs!)
//   2. Falls back to package-scope global declarations (including top-level `when` blocks)
//   3. Only when `cursor_line <= 0` falls back to any proc's local declaration.
@(private = "file")
_resolve_var_struct_type_in_text :: proc(src: string, var_name: string, cursor_line: int = 0) -> string {
	if var_name == "" || len(src) == 0 || !strings.contains(src, var_name) do return ""
	tokens := _tokenize_code_tokens(src, "var_type_scan.odin", context.temp_allocator)

	pkg_global_type := ""
	any_local_type  := ""
	brace_stack := make([dynamic]bool, 0, 16, context.temp_allocator)
	non_pkg_depth := 0
	pending_pkg_block := false
	i := 0
	for i < len(tokens) {
		tk := tokens[i]
		if non_pkg_depth == 0 {
			if tk.kind == .When || (tk.kind == .Foreign && (i + 1 >= len(tokens) || tokens[i + 1].kind != .Import)) {
				pending_pkg_block = true
				i += 1
				continue
			}
			if tk.kind == .Proc {
				pending_pkg_block = false
				proc_start_line := tk.pos.line
				j := i + 1
				for j < len(tokens) && tokens[j].kind != .Open_Paren && tokens[j].kind != .Open_Brace && tokens[j].kind != .Semicolon {
					j += 1
				}
				proc_hit_type := ""
				proc_hit_line := 0
				if j < len(tokens) && tokens[j].kind == .Open_Paren {
					pd := 1
					j += 1
					for j < len(tokens) && pd > 0 {
						ptk := tokens[j]
						if ptk.kind == .Open_Paren do pd += 1
						else if ptk.kind == .Close_Paren {
							pd -= 1
							if pd == 0 { j += 1; break }
						} else if pd == 1 && ptk.kind == .Ident && ptk.text == var_name {
							if is_d, is_const, col_i := _is_ident_in_decl_lhs(tokens, j); is_d && !is_const {
								if tn := _extract_decl_struct_type(tokens, col_i); tn != "" {
									proc_hit_type = tn
									proc_hit_line = ptk.pos.line
								}
							}
						}
						j += 1
					}
				}
				for j < len(tokens) && tokens[j].kind != .Open_Brace && tokens[j].kind != .Semicolon {
					if tokens[j].kind == .Open_Paren {
						pd := 1
						j += 1
						for j < len(tokens) && pd > 0 {
							if tokens[j].kind == .Open_Paren do pd += 1
							else if tokens[j].kind == .Close_Paren do pd -= 1
							j += 1
						}
						continue
					}
					j += 1
				}
				proc_end_line := j < len(tokens) ? tokens[j].pos.line : proc_start_line
				if j < len(tokens) && tokens[j].kind == .Open_Brace {
					bd := 1
					j += 1
					for j < len(tokens) && bd > 0 {
						btk := tokens[j]
						if btk.kind == .Struct || btk.kind == .Enum || btk.kind == .Union || btk.kind == .Bit_Field {
							k := j + 1
							for k < len(tokens) && tokens[k].kind != .Open_Brace && tokens[k].kind != .Semicolon do k += 1
							if k < len(tokens) && tokens[k].kind == .Open_Brace {
								sbd := 1
								k += 1
								for k < len(tokens) && sbd > 0 {
									if tokens[k].kind == .Open_Brace do sbd += 1
									else if tokens[k].kind == .Close_Brace do sbd -= 1
									k += 1
								}
								j = k
								continue
							}
						}
						if btk.kind == .Open_Brace {
							bd += 1
						} else if btk.kind == .Close_Brace {
							bd -= 1
							if bd == 0 {
								proc_end_line = btk.pos.line
								j += 1
								break
							}
						} else if btk.kind == .Ident && btk.text == var_name {
							if is_d, is_const, col_i := _is_ident_in_decl_lhs(tokens, j); is_d && !is_const {
								if tn := _extract_decl_struct_type(tokens, col_i); tn != "" {
									if cursor_line <= 0 || btk.pos.line <= cursor_line {
										if btk.pos.line >= proc_hit_line {
											proc_hit_type = tn
											proc_hit_line = btk.pos.line
										}
									}
								}
							}
						}
						j += 1
					}
				}
				if proc_hit_type != "" {
					if cursor_line > 0 && cursor_line >= proc_start_line && cursor_line <= proc_end_line {
						return proc_hit_type
					}
					if any_local_type == "" do any_local_type = proc_hit_type
				}
				i = j
				continue
			}
			if tk.kind == .Struct || tk.kind == .Enum || tk.kind == .Union || tk.kind == .Bit_Field || tk.kind == .Semicolon {
				pending_pkg_block = false
			} else if tk.kind == .Ident && tk.text == var_name {
				if is_d, is_const, col_i := _is_ident_in_decl_lhs(tokens, i); is_d && !is_const {
					if tn := _extract_decl_struct_type(tokens, col_i); tn != "" && pkg_global_type == "" {
						pkg_global_type = tn
					}
				}
			}
		}
		if tk.kind == .Open_Brace {
			is_pkg_blk := (non_pkg_depth == 0 && pending_pkg_block)
			append(&brace_stack, is_pkg_blk)
			if !is_pkg_blk do non_pkg_depth += 1
			pending_pkg_block = false
		} else if tk.kind == .Close_Brace {
			was_pkg_blk := false
			if len(brace_stack) > 0 do was_pkg_blk = pop(&brace_stack)
			if !was_pkg_blk {
				non_pkg_depth = max(non_pkg_depth - 1, 0)
			} else if non_pkg_depth == 0 && i + 1 < len(tokens) && tokens[i + 1].kind == .Else {
				pending_pkg_block = true
			}
		}
		i += 1
	}

	if pkg_global_type != "" do return pkg_global_type
	if cursor_line <= 0 && any_local_type != "" do return any_local_type

	// Fallback for chained member receivers (e.g. `ctx.state.Color` where `state: ^State` is a struct field!)
	in_st := 0
	s_bd := 0
	for si := 0; si < len(tokens); si += 1 {
		stk := tokens[si]
		if stk.kind == .Struct && s_bd == 0 {
			for sj := si + 1; sj < len(tokens); sj += 1 {
				if tokens[sj].kind == .Open_Brace {
					in_st = 1
					s_bd = 1
					si = sj
					break
				}
				if tokens[sj].kind == .Semicolon do break
			}
			continue
		}
		if in_st > 0 {
			if s_bd == 1 && stk.kind == .Ident && stk.text == var_name {
				if is_d, is_const, col_i := _is_ident_in_decl_lhs(tokens, si); is_d && !is_const {
					if tn := _extract_decl_struct_type(tokens, col_i); tn != "" {
						return tn
					}
				}
			}
			if stk.kind == .Open_Brace do s_bd += 1
			else if stk.kind == .Close_Brace {
				s_bd -= 1
				if s_bd <= 0 { in_st = 0; s_bd = 0 }
			}
		} else {
			if stk.kind == .Open_Brace do s_bd += 1
			else if stk.kind == .Close_Brace do s_bd = max(s_bd - 1, 0)
		}
	}
	return ""
}

// Finds a local variable or procedure parameter declaration in `src` (including grouped declarations like `a, b: f32`),
// skipping struct/enum/union/bit_field bodies and `case ...:` labels. When `require_enclosing_proc == true`, ONLY matches
// locals/params declared inside the procedure spanning `cursor_line` (true Odin lexical shadowing over file globals!).
@(private = "file")
_find_local_decl_in_text :: proc(
	src:                    string,
	ident:                  string,
	cursor_line:            int  = 0,
	require_enclosing_proc: bool = false,
) -> (line: int, col: int, found: bool) {
	if ident == "" || len(src) == 0 || !strings.contains(src, ident) do return 0, 0, false
	if require_enclosing_proc && cursor_line <= 0 do return 0, 0, false
	tokens := _tokenize_code_tokens(src, "local_scan.odin", context.temp_allocator)

	fb_line, fb_col := 0, 0
	brace_stack := make([dynamic]bool, 0, 16, context.temp_allocator)
	non_pkg_depth := 0
	pending_pkg_block := false
	i := 0
	for i < len(tokens) {
		tk := tokens[i]
		if non_pkg_depth == 0 {
			if tk.kind == .When || (tk.kind == .Foreign && (i + 1 >= len(tokens) || tokens[i + 1].kind != .Import)) {
				pending_pkg_block = true
				i += 1
				continue
			}
			if tk.kind == .Proc {
				pending_pkg_block = false
				proc_start_line := tk.pos.line
				// Advance to parameter list `(`
				j := i + 1
				for j < len(tokens) && tokens[j].kind != .Open_Paren && tokens[j].kind != .Open_Brace && tokens[j].kind != .Semicolon {
					j += 1
				}
				// Scan parameter list `(...)`
				hit_ln, hit_cl := 0, 0
				if j < len(tokens) && tokens[j].kind == .Open_Paren {
					pd := 1
					j += 1
					for j < len(tokens) && pd > 0 {
						ptk := tokens[j]
						if ptk.kind == .Open_Paren do pd += 1
						else if ptk.kind == .Close_Paren {
							pd -= 1
							if pd == 0 { j += 1; break }
						} else if pd == 1 && ptk.kind == .Ident && ptk.text == ident {
							if is_d, _, _ := _is_ident_in_decl_lhs(tokens, j); is_d && hit_ln == 0 {
								hit_ln = ptk.pos.line
								hit_cl = ptk.pos.column
							}
						}
						j += 1
					}
				}
				// Advance past return type / `where` to proc body `{`
				for j < len(tokens) && tokens[j].kind != .Open_Brace && tokens[j].kind != .Semicolon {
					if tokens[j].kind == .Open_Paren {
						pd := 1
						j += 1
						for j < len(tokens) && pd > 0 {
							if tokens[j].kind == .Open_Paren do pd += 1
							else if tokens[j].kind == .Close_Paren do pd -= 1
							j += 1
						}
						continue
					}
					j += 1
				}
				proc_end_line := j < len(tokens) ? tokens[j].pos.line : proc_start_line
				if j < len(tokens) && tokens[j].kind == .Open_Brace {
					bd := 1
					j += 1
					for j < len(tokens) && bd > 0 {
						btk := tokens[j]
						// Skip nested `struct`/`enum`/`union`/`bit_field` blocks so their fields aren't treated as locals
						if btk.kind == .Struct || btk.kind == .Enum || btk.kind == .Union || btk.kind == .Bit_Field {
							k := j + 1
							for k < len(tokens) && tokens[k].kind != .Open_Brace && tokens[k].kind != .Semicolon {
								k += 1
							}
							if k < len(tokens) && tokens[k].kind == .Open_Brace {
								sbd := 1
								k += 1
								for k < len(tokens) && sbd > 0 {
									if tokens[k].kind == .Open_Brace do sbd += 1
									else if tokens[k].kind == .Close_Brace do sbd -= 1
									k += 1
								}
								j = k
								continue
							}
						}
						if btk.kind == .Open_Brace {
							bd += 1
						} else if btk.kind == .Close_Brace {
							bd -= 1
							if bd == 0 {
								proc_end_line = btk.pos.line
								j += 1
								break
							}
						} else if btk.kind == .Ident && btk.text == ident && hit_ln == 0 {
							if is_d, _, _ := _is_ident_in_decl_lhs(tokens, j); is_d {
								hit_ln = btk.pos.line
								hit_cl = btk.pos.column
							}
						}
						j += 1
					}
				}
				if hit_ln > 0 {
					if cursor_line > 0 && cursor_line >= proc_start_line && cursor_line <= proc_end_line {
						return hit_ln, hit_cl, true
					}
					if fb_line == 0 {
						fb_line = hit_ln
						fb_col  = hit_cl
					}
				}
				i = j
				continue
			}
			if tk.kind == .Struct || tk.kind == .Enum || tk.kind == .Union || tk.kind == .Bit_Field || tk.kind == .Semicolon {
				pending_pkg_block = false
			}
		}
		if tk.kind == .Open_Brace {
			is_pkg_blk := (non_pkg_depth == 0 && pending_pkg_block)
			append(&brace_stack, is_pkg_blk)
			if !is_pkg_blk do non_pkg_depth += 1
			pending_pkg_block = false
		} else if tk.kind == .Close_Brace {
			was_pkg_blk := false
			if len(brace_stack) > 0 do was_pkg_blk = pop(&brace_stack)
			if !was_pkg_blk {
				non_pkg_depth = max(non_pkg_depth - 1, 0)
			} else if non_pkg_depth == 0 && i + 1 < len(tokens) && tokens[i + 1].kind == .Else {
				pending_pkg_block = true
			}
		}
		i += 1
	}

	if !require_enclosing_proc && fb_line > 0 {
		return fb_line, fb_col, true
	}
	return 0, 0, false
}

@(private = "file")
_list_sorted_pkg_odin_files :: proc(dir: string, skip_file: string, allocator := context.temp_allocator) -> []string {
	if dir == "" || !os.is_dir(dir) do return nil
	dh, derr := os.open(dir)
	if derr != nil do return nil
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return nil

	out := make([dynamic]string, 0, len(entries), allocator)
	dir_base := strings.to_lower(filepath.base(dir), context.temp_allocator)
	primary_name := fmt.tprintf("%s.odin", dir_base)

	for fi in entries {
		if fi.type != .Regular do continue
		lo := strings.to_lower(fi.name, context.temp_allocator)
		if !strings.has_suffix(lo, ".odin") || strings.has_suffix(lo, "_test.odin") do continue
		full, jerr := filepath.join({dir, fi.name}, context.temp_allocator)
		if jerr != nil do continue
		if skip_file != "" && engine.paths_equal(full, skip_file) do continue
		append(&out, strings.clone(full, allocator))
	}
	if len(out) > 1 {
		slice.sort_by(out[:], proc(a, b: string) -> bool {
			return filepath.base(a) < filepath.base(b)
		})
		// Move `<dir_basename>.odin` to index 0 for deterministic priority
		for fp, idx in out {
			if strings.equal_fold(filepath.base(fp), primary_name) && idx > 0 {
				tmp := out[idx]
				for k := idx; k > 0; k -= 1 do out[k] = out[k - 1]
				out[0] = tmp
				break
			}
		}
	}
	return out[:]
}

@(private = "file")
_find_odin_decl_in_dir :: proc(
	dir:       string,
	ident:     string,
	skip_file: string = "",
	allocator := context.temp_allocator,
) -> (abs_file: string, line: int, col: int, found: bool) {
	files := _list_sorted_pkg_odin_files(dir, skip_file, context.temp_allocator)
	for fp in files {
		raw, err := os.read_entire_file(fp, context.temp_allocator)
		if err != nil do continue
		if ln, cl, ok := _find_odin_decl_in_text(string(raw), ident); ok {
			if cleaned, cerr := filepath.clean(fp, allocator); cerr == nil {
				return cleaned, ln, cl, true
			}
			return strings.clone(fp, allocator), ln, cl, true
		}
	}
	return "", 0, 0, false
}

// Pure, headless-testable Go-to-Definition resolver supporting:
//   - Qualified `alias.symbol` (`hot.bind_action`, `hapi.bind_action`, `math.sin`, `combat.calc_crit_damage`)
//   - Package alias jump (`hot` -> `hot_api.odin`, `math` -> `math.odin`, `combat` -> `combat.odin`)
//   - Current buffer top-level decls, struct fields (`st.Color`), & local vars/params
//   - Same-directory sibling `.odin` package files
//   - `@(hot_proc)` registry, bare `Proc_Catalog` lookup, & discovered workspace files
resolve_symbol_definition :: proc(
	src:           string,
	ident:         string,
	receiver:      string,
	active_file:   string,
	pkg_dir:       string,
	allocator    := context.temp_allocator,
	cursor_line:   int = 0,
	cursor_offset: int = -1,
) -> (loc: Def_Location, ok: bool) {
	sym := strings.trim_space(ident)
	rec := strings.trim_space(receiver)
	if sym == "" do return {}, false

	// 0. Compiler-exact O(log N) binary CBOR Go-to-Definition (`-export-semantics:cbor`)
	if active_file != "" && cursor_offset >= 0 {
		if ent, _, eok := intel.semantics_entity_at(get_compiler_semantics_store(), active_file, src, cursor_offset, context.temp_allocator); eok && ent.def_file != "" {
			same_f := engine.paths_equal(ent.def_file, active_file)
			target_src := src
			have_src := same_f
			if !same_f && os.exists(ent.def_file) {
				if raw, rerr := os.read_entire_file(ent.def_file, context.temp_allocator); rerr == nil {
					target_src = string(raw)
					have_src = true
				}
			}
			if have_src {
				pos := intel.offset_to_pos(target_src, ent.def_offset)
				return Def_Location{
					abs_path    = strings.clone(ent.def_file, allocator),
					line        = max(pos.line, 1),
					col         = max(pos.col, 1),
					symbol_name = strings.clone(ent.name != "" ? ent.name : sym, allocator),
					import_path = strings.clone(ent.pkg, allocator),
					kind        = same_f ? .Current_Buffer : .Proc_Catalog_Entry,
				}, true
			}
		}
	}

	// 0b. Primary AST + Package_Index Go-to-Definition via `odin_intel` (live unsaved edits, imports, chained types, locals)
	if cursor_offset >= 0 && odin_source_has_package_decl(src) {
		if df, _, dln, dcl, _, dok := query_odin_intel_definition(src, cursor_offset, active_file, context.temp_allocator); dok && df != "" {
			same_f := active_file != "" && engine.paths_equal(df, active_file)
			return Def_Location{
				abs_path    = strings.clone(df, allocator),
				line        = max(dln, 1),
				col         = max(dcl, 1),
				symbol_name = strings.clone(sym, allocator),
				import_path = "",
				kind        = same_f ? .Current_Buffer : .Proc_Catalog_Entry,
			}, true
		}
	}

	eff_pkg_dir := pkg_dir
	if eff_pkg_dir == "" && active_file != "" {
		eff_pkg_dir = filepath.dir(active_file)
	}

	imp_map := _extract_buffer_import_alias_map(src, context.temp_allocator)

	_resolve_catalog_entry_loc :: proc(
		ce:          engine.Proc_Catalog_Entry,
		sym:         string,
		imp_path:    string,
		eff_pkg_dir: string,
		allocator:   mem.Allocator,
	) -> (Def_Location, bool) {
		abs_f, ok_f := engine.proc_catalog_resolve_entry_file(ce.import_path, ce.rel_file, ce.source, eff_pkg_dir, context.temp_allocator)
		if !ok_f do return {}, false
		ln := max(ce.line, 1)
		cl := 1
		if raw, rerr := os.read_entire_file(abs_f, context.temp_allocator); rerr == nil {
			if dln, dcl, dok := _find_odin_decl_in_text(string(raw), sym); dok {
				ln = dln
				cl = dcl
			} else if ce.line <= 0 {
				if sf, sln, scl, sok := _find_odin_decl_in_dir(filepath.dir(abs_f), sym, abs_f, context.temp_allocator); sok {
					abs_f = sf
					ln    = sln
					cl    = scl
				}
			}
		}
		return Def_Location{
			abs_path    = strings.clone(abs_f, allocator),
			line        = ln,
			col         = cl,
			symbol_name = strings.clone(sym, allocator),
			import_path = strings.clone(imp_path != "" ? imp_path : ce.import_path, allocator),
			kind        = .Proc_Catalog_Entry,
		}, true
	}

	// 1. Qualified symbol (`rec.sym`, e.g. `hot.bind_action`, `math.sin`, `combat.calc_crit_damage`, `st.Color`)
	if rec != "" {
		if imp_path, has_imp := imp_map[rec]; has_imp {
			if ce, found := engine.proc_catalog_find_entry(imp_path, sym, context.temp_allocator); found {
				if rloc, rok := _resolve_catalog_entry_loc(ce, sym, imp_path, eff_pkg_dir, allocator); rok {
					return rloc, true
				}
			}
			// Fallback: scan live package directory (works for structs/enums/consts & freshly added project files!)
			if pdir, dir_ok := engine.proc_catalog_resolve_import_dir(imp_path, eff_pkg_dir, context.temp_allocator); dir_ok {
				if hit_f, hit_ln, hit_col, hit_ok := _find_odin_decl_in_dir(pdir, sym, "", context.temp_allocator); hit_ok {
					return Def_Location{
						abs_path    = strings.clone(hit_f, allocator),
						line        = hit_ln,
						col         = hit_col,
						symbol_name = strings.clone(sym, allocator),
						import_path = strings.clone(imp_path, allocator),
						kind        = .Proc_Catalog_Entry,
					}, true
				}
			}
			return {}, false
		}

		// Receiver is not an imported alias: resolve receiver's declared struct type first (e.g. `st: ^State` -> `State.Color`)
		pref_struct := _resolve_var_struct_type_in_text(src, rec, cursor_line)
		if fln, fcol, fok := _find_struct_field_in_text(src, sym, pref_struct); fok {
			return Def_Location{
				abs_path    = strings.clone(active_file, allocator),
				line        = fln,
				col         = fcol,
				symbol_name = strings.clone(sym, allocator),
				kind        = .Current_Buffer,
			}, true
		}

		// Also try matching an unimported known package alias in Proc_Catalog (e.g. user wrote `math.sin` before importing)
		if ce, found := engine.proc_catalog_find_entry(rec, sym, context.temp_allocator); found {
			if rloc, rok := _resolve_catalog_entry_loc(ce, sym, ce.import_path, eff_pkg_dir, allocator); rok {
				return rloc, true
			}
		}
		return {}, false
	}

	// 2a. Enclosing-procedure parameter / local variable shadows file-level globals when `cursor_line > 0`!
	if cursor_line > 0 {
		if lln, lcol, lok := _find_local_decl_in_text(src, sym, cursor_line, true); lok {
			return Def_Location{
				abs_path    = strings.clone(active_file, allocator),
				line        = lln,
				col         = lcol,
				symbol_name = strings.clone(sym, allocator),
				kind        = .Current_Buffer,
			}, true
		}
	}

	// 2b. Unqualified symbol in current buffer (package-scope proc/struct/enum/const/var, incl. `when`/`foreign` blocks)
	if dln, dcol, dok := _find_odin_decl_in_text(src, sym); dok {
		return Def_Location{
			abs_path    = strings.clone(active_file, allocator),
			line        = dln,
			col         = dcol,
			symbol_name = strings.clone(sym, allocator),
			kind        = .Current_Buffer,
		}, true
	}

	// 3. Imported package alias itself (`hot` -> `hot_api.odin`, `combat` -> `combat.odin`)
	if imp_path, is_alias := imp_map[sym]; is_alias {
		if pdir, dir_ok := engine.proc_catalog_resolve_import_dir(imp_path, eff_pkg_dir, context.temp_allocator); dir_ok {
			files := _list_sorted_pkg_odin_files(pdir, "", context.temp_allocator)
			if len(files) > 0 {
				pfile := files[0]
				if cleaned, cerr := filepath.clean(pfile, allocator); cerr == nil {
					pfile = cleaned
				} else {
					pfile = strings.clone(pfile, allocator)
				}
				return Def_Location{
					abs_path    = pfile,
					line        = 1,
					col         = 1,
					symbol_name = strings.clone(sym, allocator),
					import_path = strings.clone(imp_path, allocator),
					kind        = .Package_Import,
				}, true
			}
		}
	}

	// 4. Local parameter / variable in current buffer (shadows sibling-package globals & prevents bare `self`/`x` hijacking!)
	if lln, lcol, lok := _find_local_decl_in_text(src, sym, cursor_line); lok {
		return Def_Location{
			abs_path    = strings.clone(active_file, allocator),
			line        = lln,
			col         = lcol,
			symbol_name = strings.clone(sym, allocator),
			kind        = .Current_Buffer,
		}, true
	}

	// 5. Same-directory sibling `.odin` files in the active package
	if eff_pkg_dir != "" && os.is_dir(eff_pkg_dir) {
		if hit_f, hit_ln, hit_col, hit_ok := _find_odin_decl_in_dir(eff_pkg_dir, sym, active_file, context.temp_allocator); hit_ok {
			return Def_Location{
				abs_path    = strings.clone(hit_f, allocator),
				line        = hit_ln,
				col         = hit_col,
				symbol_name = strings.clone(sym, allocator),
				kind        = .Same_Package_File,
			}, true
		}
	}

	// 6. `@(hot_proc)` registry
	if he, hok := resolve_hot_proc_info(sym); hok && he.source_file != "" && os.exists(he.source_file) {
		ln, cl := 1, 1
		if raw, rerr := os.read_entire_file(he.source_file, context.temp_allocator); rerr == nil {
			if dln, dcl, dok := _find_odin_decl_in_text(string(raw), sym); dok {
				ln, cl = dln, dcl
			}
		}
		return Def_Location{
			abs_path    = strings.clone(he.source_file, allocator),
			line        = ln,
			col         = cl,
			symbol_name = strings.clone(sym, allocator),
			kind        = .Hot_Proc_Registry,
		}, true
	}

	// 7. Discovered workspace files
	for fp in _studio.discovered_files {
		if fp == "" || (active_file != "" && engine.paths_equal(fp, active_file)) do continue
		if raw, rerr := os.read_entire_file(fp, context.temp_allocator); rerr == nil {
			if dln, dcl, dok := _find_odin_decl_in_text(string(raw), sym); dok {
				return Def_Location{
					abs_path    = strings.clone(fp, allocator),
					line        = dln,
					col         = dcl,
					symbol_name = strings.clone(sym, allocator),
					kind        = .Workspace_File,
				}, true
			}
		}
	}

	// 8. Bare `Proc_Catalog` fallback (useful for unique unqualified procedure names before import)
	if ce, found := engine.proc_catalog_find_entry("", sym, context.temp_allocator); found {
		if rloc, rok := _resolve_catalog_entry_loc(ce, sym, ce.import_path, eff_pkg_dir, allocator); rok {
			return rloc, true
		}
	}
	return {}, false
}

shutdown_format_and_refs :: proc() {
	// Signal cancellation and join EVERY live refs worker BEFORE `shutdown_studio` destroys
	// `_chk.semantics` / `_studio_intel_index` (eliminates shutdown UAF!).
	sync.atomic_store(&_refs_st.cancel_requested, true)
	sync.mutex_lock(&_refs_st.mu)
	to_join := _refs_st.workers
	_refs_st.workers = nil
	sync.mutex_unlock(&_refs_st.mu)
	for th in to_join {
		if th != nil {
			thread.join(th)
			thread.destroy(th)
		}
	}
	delete(to_join)

	fmt_deadline := time.tick_add(time.tick_now(), 2000 * time.Millisecond)
	for {
		sync.mutex_lock(&_fmt_async.mu)
		busy := _fmt_async.in_flight
		sync.mutex_unlock(&_fmt_async.mu)
		if !busy || time.tick_diff(time.tick_now(), fmt_deadline) <= 0 do break
		time.sleep(2 * time.Millisecond)
	}

	sync.mutex_lock(&_fmt_async.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	if _fmt_async.out_text != "" do delete(_fmt_async.out_text)
	if _fmt_async.pending_src != "" do delete(_fmt_async.pending_src)
	_fmt_async.out_text      = ""
	_fmt_async.pending_src   = ""
	_fmt_async.pending_valid = false
	_fmt_async.ready         = false
	_fmt_async.in_flight     = false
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
