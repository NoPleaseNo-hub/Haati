package code_studio

// =============================================================================
// ZERO-STUTTER TWO-STAGE THROTTLED SINGLE-FLIGHT ASYNC CHECKER (`async_checker.odin`)
// =============================================================================
// Prevents main-thread stutters AND background CPU starvation while typing:
//   - 1 persistent sleeping worker thread (`sync.Cond`, `0.0%` CPU when idle).
//   - Stage A (`150 ms–5000 ms` debounce, `< 0.15 ms`, zero disk IO, zero OS process):
//     Lock-free TLS `core:odin/parser` on the in-RAM string inside a resettable
//     `mem.Dynamic_Arena` to catch syntax errors almost instantly without stalling UI.
//   - Stage B (single-flight coalesced `odin check -overlay -export-semantics:cbor -error-pos-style:unix`, BELOW_NORMAL priority):
//     Uses Odin's native `-overlay` for in-repo packages (zero stale-disk skips, zero copies)
//     and isolated `builds/_studio_check_env/` staging for `.bodin`/scoped/project mirrors,
//     exporting binary CBOR compiler semantics (`Semantics_Store`) with zero JSON!

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "haati:engine"
import core "haati:engine/core"
import crash_journal "haati:engine/crash_journal"
import intel "haati:editor/odin_intel"

DEFAULT_PROBLEM_CHECK_DELAY_MS :: i64(900)
SCOPED_NODE_DECL_VIRTUAL_FILE  :: "mh_scoped_node_decl.odin"

@(private = "file")
_problem_check_delay_ms: i64 = DEFAULT_PROBLEM_CHECK_DELAY_MS

// Configures the repeatable idle delay (in seconds) waited after the last sequential
// keypress before running syntax/typecheck diagnostics. Clamped to [0.15s, 5.00s].
set_problem_check_delay_sec :: proc(sec: f32) {
	ms := clamp(i64(sec * 1000.0 + 0.5), 150, 5000)
	sync.atomic_store(&_problem_check_delay_ms, ms)
}

get_problem_check_delay_sec :: proc() -> f32 {
	ms := clamp(sync.atomic_load(&_problem_check_delay_ms), 150, 5000)
	return f32(ms) / 1000.0
}

@(private = "file")
_get_problem_delay_ms :: proc() -> f64 {
	return f64(clamp(sync.atomic_load(&_problem_check_delay_ms), 150, 5000))
}

Check_Stage :: enum u8 {
	Idle             = 0,
	Pending_Syntax   = 1,
	Syntax_OK        = 2,
	Syntax_Error     = 3,
	Running_Compiler = 4,
	Compiler_OK      = 5,
	Compiler_Error   = 6,
}

Studio_Diagnostic :: struct {
	file:       string,
	line:       int, // 1-based line (already mapped back to scoped popup line when `is_scoped`)
	column:     int,
	end_column: int,
	is_warning: bool,
	is_stale:   bool,
	message:    string,
}

Checker_Snapshot :: struct {
	stage:         Check_Stage,
	revision:      u64,
	syntax_ms:     f32,
	compiler_ms:   f32,
	diagnostics:   []Studio_Diagnostic,
	summary_label: string,
	checked_file:  string,
}

Dirty_File_Overlay :: struct {
	abs_path: string,
	code:     string,
	is_bodin: bool,
}

@(private = "file")
_Checker_Worker_State :: struct {
	started:           bool,
	stop_requested:    bool,
	worker_thread:     ^thread.Thread,
	mu:                sync.Mutex,
	cv:                sync.Cond,

	// Latest submitted document & dirty-tab RAM overlays from UI thread
	req_revision:      u64,
	req_code:          string,
	req_pkg_dir:       string,
	req_file_abs:      string,
	req_file_filter:   string,
	req_is_scoped:     bool,
	req_force_stage_b: bool,
	req_edit_tick:     time.Tick,
	req_overlays:      [dynamic]Dirty_File_Overlay,

	// Mirror cleanup tracking
	linked_proj_slug:  string,

	// Compiler ground-truth binary CBOR semantics store (`-export-semantics:cbor`)
	semantics:         intel.Semantics_Store,

	// Published result read lock-protected by UI thread
	pub_stage:         Check_Stage,
	pub_revision:      u64,
	pub_syntax_ms:     f32,
	pub_compiler_ms:   f32,
	pub_diags:         [dynamic]Studio_Diagnostic,
	pub_stage_b_diags: [dynamic]Studio_Diagnostic,
	pub_stage_b_file:  string,
	pub_summary:       string,
}

// Returns the shared compiler-verified binary CBOR semantics store populated by Stage B.
get_compiler_semantics_store :: proc() -> ^intel.Semantics_Store {
	return &_chk.semantics
}

@(private = "file")
_chk: _Checker_Worker_State

// Lock-free per-thread scratch capture buffer used only inside `check_odin_syntax_in_ram`.
@(private = "file", thread_local)
_stage_a_diags: [dynamic]Studio_Diagnostic
@(private = "file", thread_local)
_stage_a_line_offset: int

@(private = "file")
_stage_a_err_cb :: proc(pos: tokenizer.Pos, msg_fmt: string, args: ..any) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if len(_stage_a_diags) >= 24 do return
	adj_line := max(pos.line - _stage_a_line_offset, 1)
	formatted := fmt.aprintf(msg_fmt, ..args)
	append(&_stage_a_diags, Studio_Diagnostic{
		file       = strings.clone(pos.file),
		line       = adj_line,
		column     = max(pos.column, 1),
		end_column = max(pos.column + 1, 2),
		is_warning = false,
		message    = formatted,
	})
}

@(private = "file")
_norm_path :: proc(p: string, allocator := context.temp_allocator) -> string {
	res, allocated := strings.replace_all(p, "\\", "/", allocator)
	if !allocated {
		return strings.clone(p, allocator)
	}
	return res
}

@(private = "file")
_norm_path_key :: proc(p: string, allocator := context.temp_allocator) -> string {
	norm := _norm_path(p, context.temp_allocator)
	norm = strings.trim_suffix(norm, "/")
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		return strings.to_lower(norm, allocator)
	} else {
		return strings.clone(norm, allocator)
	}
}

@(private = "file")
_resolve_active_slug_safe :: proc(active_slug: string, allocator := context.temp_allocator) -> string {
	if active_slug != "" {
		return strings.clone(active_slug, allocator)
	}
	if !engine.has_active_project() do return ""
	return engine.active_project_slug(allocator)
}

// Computes the modern `haati:` or `project:` import path for a legacy `moonhug:*` import string.
compute_haati_import_migration :: proc(
	old_imp: string,
	active_slug: string = "",
	allocator := context.temp_allocator,
) -> (new_imp: string, ok: bool) {
	if !strings.has_prefix(old_imp, "moonhug:") {
		return "", false
	}
	rest_raw, _ := strings.replace_all(old_imp[len("moonhug:"):], "\\", "/", context.temp_allocator)
	rest := strings.trim_prefix(strings.trim_space(rest_raw), "/")
	slug := _resolve_active_slug_safe(active_slug, context.temp_allocator)

	if strings.has_prefix(rest, "packages/") {
		pkg_sub := rest[len("packages/"):]
		if slug != "" {
			if pkg_sub == slug {
				return strings.clone("project:.", allocator), true
			}
			pref := fmt.tprintf("%s/", slug)
			if strings.has_prefix(pkg_sub, pref) {
				tail := pkg_sub[len(pref):]
				if tail == "" {
					return strings.clone("project:.", allocator), true
				}
				return fmt.aprintf("project:%s", tail, allocator = allocator), true
			}
		}
		return fmt.aprintf("haati:%s", rest, allocator = allocator), true
	}
	if strings.has_prefix(rest, "app") {
		return fmt.aprintf("haati:packages/%s", rest, allocator = allocator), true
	}
	if rest == "" || rest == "." {
		return strings.clone("haati:.", allocator), true
	}
	return fmt.aprintf("haati:%s", rest, allocator = allocator), true
}

@(private = "file")
_find_legacy_moonhug_on_line :: proc(raw_ln: string) -> (q1_quote, q2_quote: int, old_imp: string, found: bool) {
	ln := strings.trim_suffix(raw_ln, "\r")
	tr := strings.trim_left_space(ln)
	if tr == "" || strings.has_prefix(tr, "//") do return 0, 0, "", false

	// Strip optional `@(...)` prefix such as `@(require)`
	work := tr
	for strings.has_prefix(work, "@(") {
		rp := strings.index_byte(work, ')')
		if rp < 0 do break
		work = strings.trim_left_space(work[rp + 1:])
	}
	if !strings.has_prefix(work, "import ") && !strings.has_prefix(work, "import\t") {
		return 0, 0, "", false
	}

	work_off := len(ln) - len(work)
	if cm := strings.index(work, "//"); cm >= 0 {
		work = work[:cm]
	}
	q1 := strings.index_byte(work, '"')
	if q1 < 0 do return 0, 0, "", false
	q2_rel := strings.index_byte(work[q1 + 1:], '"')
	if q2_rel <= 0 do return 0, 0, "", false

	imp := work[q1 + 1 : q1 + 1 + q2_rel]
	if !strings.has_prefix(imp, "moonhug:") do return 0, 0, "", false
	return work_off + q1, work_off + q1 + 1 + q2_rel, imp, true
}

// Scans Odin source lines for legacy `moonhug:` imports and emits 1-click migrateable warnings.
lint_legacy_moonhug_imports :: proc(
	code: string,
	file_label: string = "buffer.odin",
	active_slug: string = "",
	allocator := context.temp_allocator,
) -> []Studio_Diagnostic {
	out := make([dynamic]Studio_Diagnostic, 0, 4, allocator)
	if !strings.contains(code, "moonhug:") do return out[:]

	slug := _resolve_active_slug_safe(active_slug, context.temp_allocator)
	lines := strings.split_lines(code, context.temp_allocator)
	for raw_ln, idx in lines {
		q1, q2, old_imp, ok_imp := _find_legacy_moonhug_on_line(raw_ln)
		if !ok_imp do continue
		new_imp, ok_mig := compute_haati_import_migration(old_imp, slug, context.temp_allocator)
		if !ok_mig do continue
		append(&out, Studio_Diagnostic{
			file       = strings.clone(file_label, allocator),
			line       = idx + 1,
			column     = q1 + 1,
			end_column = q2 + 2,
			is_warning = true,
			message    = fmt.aprintf("[Legacy Import] Legacy \"moonhug:\" import detected — migrate `%s` -> `%s`", old_imp, new_imp, allocator = allocator),
		})
	}
	return out[:]
}

// Rewrites all active legacy `"moonhug:..."` imports in `src` to `haati:` / `project:` preserving line endings.
migrate_all_legacy_moonhug_imports :: proc(
	src: string,
	active_slug: string = "",
	allocator := context.temp_allocator,
) -> (updated: string, replaced_count: int) {
	if !strings.contains(src, "moonhug:") {
		return strings.clone(src, allocator), 0
	}
	slug := _resolve_active_slug_safe(active_slug, context.temp_allocator)
	sb := strings.builder_make(0, len(src) + 32, allocator)
	i := 0
	for i < len(src) {
		nl_rel := strings.index_byte(src[i:], '\n')
		line_end := nl_rel >= 0 ? i + nl_rel : len(src)
		has_nl := nl_rel >= 0
		has_cr := line_end > i && src[line_end - 1] == '\r'
		content_end := has_cr ? line_end - 1 : line_end
		ln := src[i:content_end]

		if q1, q2, old_imp, ok_imp := _find_legacy_moonhug_on_line(ln); ok_imp {
			if new_imp, ok_mig := compute_haati_import_migration(old_imp, slug, context.temp_allocator); ok_mig {
				strings.write_string(&sb, ln[:q1 + 1])
				strings.write_string(&sb, new_imp)
				strings.write_string(&sb, ln[q2:])
				replaced_count += 1
			} else {
				strings.write_string(&sb, ln)
			}
		} else {
			strings.write_string(&sb, ln)
		}
		if has_cr do strings.write_byte(&sb, '\r')
		if has_nl do strings.write_byte(&sb, '\n')
		i = has_nl ? line_end + 1 : len(src)
	}
	return strings.to_string(sb), replaced_count
}

@(private = "file")
_merge_diagnostics_no_dup_line :: proc(dst: ^[dynamic]Studio_Diagnostic, extra: []Studio_Diagnostic, alloc: mem.Allocator) {
	for ex in extra {
		dup := false
		for d in dst^ {
			if d.line == ex.line && !d.is_warning {
				dup = true
				break
			}
			if d.line == ex.line && d.message == ex.message {
				dup = true
				break
			}
		}
		if !dup {
			append(dst, Studio_Diagnostic{
				file       = strings.clone(ex.file, alloc),
				line       = ex.line,
				column     = ex.column,
				end_column = ex.end_column,
				is_warning = ex.is_warning,
				message    = strings.clone(ex.message, alloc),
			})
		}
	}
}

// Pure in-RAM syntax validation (`< 0.15 ms`, lock-free TLS, zero disk IO, zero process spawn).
// Also callable synchronously in unit tests!
check_odin_syntax_in_ram :: proc(code: string, is_scoped_body: bool, allocator := context.temp_allocator) -> (diags: []Studio_Diagnostic, elapsed_ms: f32) {
	t0 := time.tick_now()

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	local_out := make([dynamic]Studio_Diagnostic, 0, 8, allocator)
	defer {
		for d in _stage_a_diags {
			delete(d.file, runtime.default_allocator())
			delete(d.message, runtime.default_allocator())
		}
		delete(_stage_a_diags)
		_stage_a_diags = {}
	}

	immut_diags: []Studio_Diagnostic = nil
	{
		prev_alloc := context.allocator
		context.allocator = mem.dynamic_arena_allocator(&arena)
		defer context.allocator = prev_alloc
		parse_src := code
		trimmed_l := strings.trim_left_space(code)
		needs_decl_pkg := !is_scoped_body && len(trimmed_l) > 0 && !odin_source_has_package_decl(code)
		if needs_decl_pkg {
			parse_src = strings.concatenate({"package _ram_decl\n", code}, context.allocator)
			_stage_a_line_offset = 1
		} else {
			_stage_a_line_offset = is_scoped_body ? 2 : 0
		}
		clear(&_stage_a_diags)
		parsed_file, _, parsed_used_src := parse_odin_in_arena(parse_src, "in_ram_buffer.odin", is_scoped_body, &arena, _stage_a_err_cb)
		context.allocator = prev_alloc
		immut_diags = _lint_immutable_param_assignments_from_ast(&parsed_file, parsed_used_src, _stage_a_line_offset, "in_ram_buffer.odin", context.temp_allocator)
	}

	typo_diags := lint_odin_keyword_typos(code, "in_ram_buffer.odin", context.temp_allocator)
	tag_diags  := lint_struct_field_quote_tags(code, "in_ram_buffer.odin", context.temp_allocator)
	typo_lines := make(map[int]bool, len(typo_diags) + len(tag_diags) + 1, context.temp_allocator)
	for td in typo_diags {
		typo_lines[td.line] = true
	}
	for gd in tag_diags {
		typo_lines[gd.line] = true
	}

	for d in _stage_a_diags {
		// Supersede cryptic parser fallback errors (e.g. "expected ';'" on `bob :: struck {a:f32}` or `speed: f32 'hide'`)
		// when our keyword typo or struct-tag linter has an exact actionable diagnostic for the same line.
		if typo_lines[d.line] {
			continue
		}
		append(&local_out, Studio_Diagnostic{
			file       = strings.clone(d.file, allocator),
			line       = d.line,
			column     = d.column,
			end_column = d.end_column,
			is_warning = d.is_warning,
			message    = strings.clone(d.message, allocator),
		})
	}
	for td in typo_diags {
		append(&local_out, Studio_Diagnostic{
			file       = strings.clone(td.file, allocator),
			line       = td.line,
			column     = td.column,
			end_column = td.end_column,
			is_warning = td.is_warning,
			message    = strings.clone(td.message, allocator),
		})
	}
	for gd in tag_diags {
		append(&local_out, Studio_Diagnostic{
			file       = strings.clone(gd.file, allocator),
			line       = gd.line,
			column     = gd.column,
			end_column = gd.end_column,
			is_warning = gd.is_warning,
			message    = strings.clone(gd.message, allocator),
		})
	}

	ms := f32(time.duration_milliseconds(time.tick_since(t0)))
	delim_errs := check_odin_delimiter_balance(code, context.temp_allocator)
	for de in delim_errs {
		has_dup := false
		for d in local_out {
			if d.line == de.line && abs(d.column - de.column) <= 1 {
				has_dup = true
				break
			}
		}
		if !has_dup {
			append(&local_out, Studio_Diagnostic{
				file       = strings.clone("in_ram_buffer.odin", allocator),
				line       = de.line,
				column     = de.column,
				end_column = de.end_column,
				is_warning = false,
				message    = strings.clone(de.message, allocator),
			})
		}
	}
	if len(immut_diags) > 0 {
		_merge_diagnostics_no_dup_line(&local_out, immut_diags, allocator)
	}
	_refine_diag_end_columns(local_out[:], "", code)
	if len(local_out) == 0 {
		hazards := predict_unsafe_odin_hazards(code, "in_ram_buffer.odin", allocator)
		defer delete(hazards, allocator)
		for h in hazards {
			append(&local_out, h)
		}
	}
	if !is_scoped_body && strings.contains(code, "moonhug:") {
		leg := lint_legacy_moonhug_imports(code, "in_ram_buffer.odin", "", context.temp_allocator)
		_merge_diagnostics_no_dup_line(&local_out, leg, allocator)
	}
	if !is_scoped_body && strings.contains(code, "@(component") {
		comp_diags := lint_missing_component_base(code, "in_ram_buffer.odin", context.temp_allocator)
		_merge_diagnostics_no_dup_line(&local_out, comp_diags, allocator)
	}
	if !is_scoped_body && (strings.contains(code, "begin_play") || strings.contains(code, "BeginPlay")) {
		bp_diags := lint_unwired_begin_play_proc(code, "in_ram_buffer.odin", context.temp_allocator)
		_merge_diagnostics_no_dup_line(&local_out, bp_diags, allocator)
	}
	return local_out[:], ms
}

// Warns loudly if a script defines `begin_play` / `on_begin_play` / `BeginPlay` without `@(event = "init")` —
// preventing the silent trap where it compiles cleanly as valid Odin yet never executes on Play!
lint_unwired_begin_play_proc :: proc(code, file_path: string, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	if code == "" do return nil
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	f, ok, used_src := parse_odin_in_arena(code, file_path != "" ? file_path : "buffer.odin", false, &arena)
	if !ok do return nil
	out := make([dynamic]Studio_Diagnostic, 0, 2, allocator)
	for decl in f.decls {
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		if _, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit); !is_pl do continue
		lo := strings.to_lower(id.name, context.temp_allocator)
		if lo != "begin_play" && lo != "on_begin_play" && lo != "beginplay" do continue
		has_event_attr := false
		for a in vd.attributes {
			if a == nil do continue
			s0 := clamp(a.pos.offset, 0, len(used_src))
			s1 := clamp(a.end.offset, s0, len(used_src))
			if strings.contains(used_src[s0:s1], "event") {
				has_event_attr = true
				break
			}
		}
		if has_event_attr do continue
		append(&out, Studio_Diagnostic{
			file       = strings.clone(file_path, allocator),
			line       = max(id.pos.line, 1),
			column     = max(id.pos.column, 1),
			end_column = max(id.pos.column + len(id.name), 2),
			is_warning = true,
			message    = fmt.aprintf("'%s' is NOT a Haati lifecycle event and will never run! Add `@(event = \"init\")` above it or rename to `on_init`.", id.name, allocator = allocator),
		})
	}
	return out[:]
}

// Detects single-quoted tags on Odin struct fields (e.g. `speed: f32 'hide',`)
// and replaces cryptic parser errors with an actionable backtick-tag hint + Alt+Enter Quick-Fix.
lint_struct_field_quote_tags :: proc(code, file_path: string, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	if code == "" || strings.index_byte(code, '\'') < 0 || !strings.contains(code, "struct") do return nil
	out := make([dynamic]Studio_Diagnostic, 0, 4, allocator)
	line_no := 1
	ls := 0
	for i := 0; i <= len(code); i += 1 {
		if i < len(code) && code[i] != '\n' do continue
		le := i
		if le > ls && code[le - 1] == '\r' do le -= 1
		line := code[ls:le]
		if sq_off, sq_end, tag_body, ok := detect_single_quoted_struct_field_tag(code, ls, line); ok {
			append(&out, Studio_Diagnostic{
				file       = strings.clone(file_path, allocator),
				line       = line_no,
				column     = sq_off + 1,
				end_column = sq_end + 1,
				is_warning = false,
				message    = fmt.aprintf("Odin struct field tags use backticks (`%s`), not single quotes ('%s'). Type ` after a field type for tag autocomplete (Alt+Enter to convert).", tag_body, tag_body, allocator = allocator),
			})
		}
		line_no += 1
		ls = i + 1
	}
	return out[:]
}

@(private = "file")
_silent_lint_tok_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

@(private = "file")
_match_decl_kw_typo :: proc(txt: string) -> (correct_kw: string, extra_hint: string, ok: bool) {
	lo := strings.to_lower(txt, context.temp_allocator)
	switch lo {
	case "struck", "struc", "sturct", "strcut", "strct", "stuct", "structt", "srtruct",
	     "strcutu", "strctu", "sruct", "srtuct", "strutc", "strcu":
		return "struct", "Example: `My_Data :: struct { a: f32 }`", true
	case "class":
		return "struct", "Odin has no `class` keyword — use `struct` for data and standalone `proc`s for behavior.", true
	case "func", "fn", "function", "def", "void", "porc", "prco", "procc",
	     "pro", "proced", "fucn", "functin", "funtion", "meth", "method", "sub":
		return "proc", "Odin uses `proc` for procedures (e.g. `my_proc :: proc(x: f32) -> f32 { return x }`).", true
	case "enm", "enmu", "emun", "eunm", "enu", "enumm", "eumn":
		return "enum", "Example: `Kind :: enum u8 { A, B }`", true
	case "unoin", "unio", "unino", "unnion", "unon":
		return "union", "Example: `Value :: union { f32, string }`", true
	case "bit_ste", "bitset", "bit_sett", "bt_set", "bitste":
		return "bit_set", "Example: `Flags :: bit_set[Flag; u32]`", true
	}
	return "", "", false
}

// Fast token-based Stage-A linter that catches common Odin keyword typos (`struck` -> `struct`,
// `func` -> `proc`, `retrun` -> `return`, `bob : struct` -> `bob :: struct`) with clear guidance.
lint_odin_keyword_typos :: proc(code, file_label: string, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	if strings.trim_space(code) == "" do return nil
	toks := make([dynamic]tokenizer.Token, 0, 128, context.temp_allocator)
	t: tokenizer.Tokenizer
	tokenizer.init(&t, code, file_label, _silent_lint_tok_err)
	for {
		tk := tokenizer.scan(&t)
		if tk.kind == .EOF do break
		if tk.kind == .Comment do continue
		append(&toks, tk)
	}
	if len(toks) == 0 do return nil

	out := make([dynamic]Studio_Diagnostic, 0, 4, allocator)
	emitted_lines := make(map[int]bool, 8, context.temp_allocator)

	_emit :: proc(out: ^[dynamic]Studio_Diagnostic, emitted: ^map[int]bool, file_label: string, tk: tokenizer.Token, msg: string, alloc: mem.Allocator, is_warn: bool = false) {
		if emitted^[tk.pos.line] do return
		emitted^[tk.pos.line] = true
		col := max(tk.pos.column, 1)
		append(out, Studio_Diagnostic{
			file       = strings.clone(file_label, alloc),
			line       = max(tk.pos.line, 1),
			column     = col,
			end_column = col + max(len(tk.text), 1),
			is_warning = is_warn,
			message    = strings.clone(msg, alloc),
		})
	}

	is_odin_decl_kw :: proc(txt: string) -> bool {
		return txt == "struct" || txt == "proc" || txt == "enum" || txt == "union" || txt == "distinct"
	}

	brace_depth   := 0
	paren_depth   := 0
	bracket_depth := 0

	for i := 0; i < len(toks); i += 1 {
		tk := toks[i]
		#partial switch tk.kind {
		case .Open_Brace:
			brace_depth += 1
			continue
		case .Close_Brace:
			brace_depth = max(brace_depth - 1, 0)
			continue
		case .Open_Paren:
			paren_depth += 1
			continue
		case .Close_Paren:
			paren_depth = max(paren_depth - 1, 0)
			continue
		case .Open_Bracket:
			bracket_depth += 1
			continue
		case .Close_Bracket:
			bracket_depth = max(bracket_depth - 1, 0)
			continue
		}

		prev1 := i >= 1 ? toks[i - 1] : tokenizer.Token{}
		prev2 := i >= 2 ? toks[i - 2] : tokenizer.Token{}
		prev3 := i >= 3 ? toks[i - 3] : tokenizer.Token{}
		next1 := i + 1 < len(toks) ? toks[i + 1] : tokenizer.Token{}

		next2 := i + 2 < len(toks) ? toks[i + 2] : tokenizer.Token{}

		// 1. Top-level `foo : proc(...) { ... }` (single `:` instead of `::` on a proc literal with a body).
		//    NOTE: `name: struct { ... }`, `name: enum { ... }`, `name: union { ... }`, `name: bit_field u8 { ... }`,
		//    and `cb: proc(...)` (without a body `{`) are all 100% valid Odin variable declarations of anonymous
		//    or proc-pointer types (e.g. `_splash: struct { tex: ^gfx.Texture }`), so never flag them!
		if brace_depth == 0 && paren_depth == 0 && bracket_depth == 0 && prev3.kind != .Using &&
		   prev2.kind == .Ident && prev1.kind == .Colon && prev2.pos.line == prev1.pos.line && prev1.pos.line == tk.pos.line {
			if tk.kind != .String && tk.kind != .Rune {
				if tk.text == "proc" {
					should_emit := false
					p_d := 0
					b_d := 0
					lim_j := min(i + 33, len(toks))
					for j := i + 1; j < lim_j; j += 1 {
						nt := toks[j]
						if nt.kind == .Open_Paren {
							p_d += 1
						} else if nt.kind == .Close_Paren {
							if p_d > 0 do p_d -= 1
						} else if nt.kind == .Open_Bracket {
							b_d += 1
						} else if nt.kind == .Close_Bracket {
							if b_d > 0 do b_d -= 1
						} else if p_d == 0 && b_d == 0 {
							if nt.kind == .Open_Brace {
								should_emit = true
								break
							}
							if nt.kind == .Semicolon || nt.kind == .Comma || nt.kind == .Close_Brace || nt.kind == .At {
								break
							}
							if nt.pos.line > toks[j - 1].pos.line && j + 1 < len(toks) && toks[j + 1].kind == .Colon {
								break
							}
						}
					}
					if should_emit {
						msg := fmt.tprintf("Use `::` (constant declaration) instead of `:` to define `%s`: `%s :: %s {{ ... }}`", tk.text, prev2.text, tk.text)
						_emit(&out, &emitted_lines, file_label, prev1, msg, allocator)
						continue
					}
				}
				if tk.kind == .Ident {
					if correct_kw, hint, ok := _match_decl_kw_typo(tk.text); ok {
						msg := fmt.tprintf("Typo & syntax: use `:: %s` instead of `: %s`. %s", correct_kw, tk.text, hint)
						_emit(&out, &emitted_lines, file_label, tk, msg, allocator)
						continue
					}
				}
			}
		}

		// 2. `name :: struck` / `name :: func` / `name :: class`
		if prev1.kind == .Colon && prev2.kind == .Colon && prev1.pos.line == tk.pos.line && tk.kind == .Ident {
			if correct_kw, hint, ok := _match_decl_kw_typo(tk.text); ok {
				msg := fmt.tprintf("Typo: did you mean `%s` instead of `%s`? %s", correct_kw, tk.text, hint)
				_emit(&out, &emitted_lines, file_label, tk, msg, allocator)
				continue
			}
		}

		// 2b. Missing quotes on `import foo` (`import "foo"` / `import "core:foo"`)
		if tk.kind == .Import && next1.kind == .Ident && next1.pos.line == tk.pos.line {
			has_string_path := next2.kind == .String && next2.pos.line == tk.pos.line
			if !has_string_path {
				_emit(&out, &emitted_lines, file_label, next1, fmt.tprintf("Odin imports require quotes: e.g. `import \"%s\"` or `import \"core:%s\"`", next1.text, next1.text), allocator)
				continue
			}
		}

		// 2c. C/C#/GLSL type typos in `: Type` / `^Type` / `[]Type` / `-> Type` positions
		in_type_pos := prev1.pos.line == tk.pos.line && (prev1.kind == .Colon || prev1.kind == .Pointer || prev1.kind == .Close_Bracket || prev1.text == "->")
		if in_type_pos && tk.kind == .Ident && next1.kind != .Colon && prev1.kind != .Period {
			odin_ty := ""
			switch tk.text {
			case "float", "float32": odin_ty = "f32"
			case "double", "float64": odin_ty = "f64"
			case "boolean": odin_ty = "bool"
			case "String": odin_ty = "string"
			case "vec2", "float2": odin_ty = "[2]f32"
			case "vec3", "float3": odin_ty = "[3]f32"
			case "vec4", "float4": odin_ty = "[4]f32"
			}
			if odin_ty != "" && !strings.contains(code, fmt.tprintf("%s ::", tk.text)) && !strings.contains(code, fmt.tprintf("%s::", tk.text)) {
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `%s` instead of `%s`? (Odin primitive/vector type)", odin_ty, tk.text), allocator)
				continue
			}
		}

		// 2d. Inline expression typos (`ture`, `flase`, `null`/`nullptr`)
		if tk.kind == .Ident && prev1.kind != .Period && next1.kind != .Colon && next1.kind != .Eq {
			lo_expr := strings.to_lower(tk.text, context.temp_allocator)
			switch lo_expr {
			case "ture", "trur":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `true` instead of `%s`?", tk.text), allocator)
				continue
			case "flase", "fasle", "fales", "flse":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `false` instead of `%s`?", tk.text), allocator)
				continue
			case "null", "nullptr":
				if !strings.contains(code, fmt.tprintf("%s ::", tk.text)) {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `nil` instead of `%s`? (Odin uses `nil`)", tk.text), allocator)
					continue
				}
			}
		}

		// 3. Statement-start typos & foreign-language keywords (`retrun`, `swtich`, `improt`, `while`, `elif`, `func foo`, `var x`)
		at_stmt_start := i == 0 || prev1.kind == .Semicolon || prev1.kind == .Open_Brace || prev1.kind == .Close_Brace || prev1.kind == .Do || prev1.pos.line != tk.pos.line
		if at_stmt_start && tk.kind == .Ident {
			lo := strings.to_lower(tk.text, context.temp_allocator)
			not_decl := next1.kind != .Colon && next1.kind != .Eq && next1.kind != .Period
			switch lo {
			case "retrun", "reutrn", "retun", "retrn":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `return` instead of `%s`?", tk.text), allocator)
			case "breka", "braek", "brek", "breeak":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `break` instead of `%s`?", tk.text), allocator)
			case "cotinue", "conitnue", "contnue", "contiune", "conitinue":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `continue` instead of `%s`?", tk.text), allocator)
			case "improt", "imoprt", "imprt", "impotr", "importt":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `import` instead of `%s`?", tk.text), allocator)
			case "pakcage", "pacakge", "packge", "pacage", "pakcgae", "pckg", "packae", "packgae":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `package` instead of `%s`?", tk.text), allocator)
			case "swtich", "siwtch", "swicth":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `switch` instead of `%s`?", tk.text), allocator)
			case "deferr", "dfeer", "defre", "defr":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `defer` instead of `%s`?", tk.text), allocator)
			case "esle":
				_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `else` instead of `%s`?", tk.text), allocator)
			case "els":
				if next1.kind == .Open_Brace || next1.kind == .If || next1.kind == .Do {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `else` instead of `%s`?", tk.text), allocator)
				}
			case "whlie", "whiel", "while":
				if not_decl {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `for` instead of `%s`? (Odin uses `for` for all loops)", tk.text), allocator)
				}
			case "fro":
				if not_decl && (next1.kind == .Ident || next1.kind == .Open_Brace || next1.kind == .Semicolon || next1.kind == .Do) {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `for` instead of `%s`?", tk.text), allocator)
				}
			case "elif", "elsif", "elseif":
				if not_decl {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `else if` instead of `%s`? (Odin uses `else if`)", tk.text), allocator)
				}
			case "foreach":
				if not_decl {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Typo: did you mean `for` instead of `%s`? (Odin uses `for elem in items`)", tk.text), allocator)
				}
			case "class":
				if next1.kind == .Ident && next1.pos.line == tk.pos.line {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Odin has no `class` keyword — declare a struct instead: `%s :: struct {{ ... }}`", next1.text), allocator)
				}
			case "func", "fn", "function", "def":
				if next1.kind == .Ident && next1.pos.line == tk.pos.line {
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Odin declares procedures as `%s :: proc(...) {{ ... }}` (not `%s %s`).", next1.text, tk.text, next1.text), allocator)
				}
			case "var", "let", "const":
				if next1.kind == .Ident && next1.pos.line == tk.pos.line {
					ex := lo == "const" ? fmt.tprintf("`%s :: value` (constant)", next1.text) : fmt.tprintf("`%s := value` (or `%s: Type`)", next1.text, next1.text)
					_emit(&out, &emitted_lines, file_label, tk, fmt.tprintf("Odin does not use `%s` — declare variables with %s.", tk.text, ex), allocator)
				}
			}
		}
	}
	return out[:]
}

@(private = "file")
_ast_type_slice :: proc(src: string, n: ^ast.Node) -> string {
	if n == nil do return ""
	s := clamp(n.pos.offset, 0, len(src))
	e := clamp(n.end.offset, s, len(src))
	return strings.trim_space(src[s:e])
}

@(private = "file")
_str_in_slice :: proc(arr: []string, target: string) -> bool {
	for s in arr do if s == target do return true
	return false
}

@(private = "file")
_collect_immut_param_assigns_in_stmt :: proc(
	stmt: ^ast.Stmt,
	used_src: string,
	line_offset: int,
	file_label: string,
	params: ^map[string]string,
	shadowed: ^[dynamic]string,
	out: ^[dynamic]Studio_Diagnostic,
	alloc: mem.Allocator,
) {
	if stmt == nil do return
	#partial switch s in stmt.derived_stmt {
	case ^ast.Block_Stmt:
		saved := len(shadowed^)
		for sub in s.stmts {
			_collect_immut_param_assigns_in_stmt(sub, used_src, line_offset, file_label, params, shadowed, out, alloc)
		}
		resize(shadowed, saved)
	case ^ast.If_Stmt:
		saved := len(shadowed^)
		_collect_immut_param_assigns_in_stmt(s.init, used_src, line_offset, file_label, params, shadowed, out, alloc)
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		_collect_immut_param_assigns_in_stmt(s.else_stmt, used_src, line_offset, file_label, params, shadowed, out, alloc)
		resize(shadowed, saved)
	case ^ast.For_Stmt:
		saved := len(shadowed^)
		_collect_immut_param_assigns_in_stmt(s.init, used_src, line_offset, file_label, params, shadowed, out, alloc)
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		resize(shadowed, saved)
	case ^ast.Range_Stmt:
		saved := len(shadowed^)
		for v in s.vals {
			if v != nil {
				if id, ok := v.derived_expr.(^ast.Ident); ok && id.name != "_" {
					append(shadowed, id.name)
				}
			}
		}
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		resize(shadowed, saved)
	case ^ast.Switch_Stmt:
		saved := len(shadowed^)
		_collect_immut_param_assigns_in_stmt(s.init, used_src, line_offset, file_label, params, shadowed, out, alloc)
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		resize(shadowed, saved)
	case ^ast.Type_Switch_Stmt:
		saved := len(shadowed^)
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		resize(shadowed, saved)
	case ^ast.Case_Clause:
		saved := len(shadowed^)
		for sub in s.body {
			_collect_immut_param_assigns_in_stmt(sub, used_src, line_offset, file_label, params, shadowed, out, alloc)
		}
		resize(shadowed, saved)
	case ^ast.Defer_Stmt:
		_collect_immut_param_assigns_in_stmt(s.stmt, used_src, line_offset, file_label, params, shadowed, out, alloc)
	case ^ast.When_Stmt:
		_collect_immut_param_assigns_in_stmt(s.body, used_src, line_offset, file_label, params, shadowed, out, alloc)
		_collect_immut_param_assigns_in_stmt(s.else_stmt, used_src, line_offset, file_label, params, shadowed, out, alloc)
	case ^ast.Value_Decl:
		for ne in s.names {
			if ne != nil {
				if id, ok := ne.derived_expr.(^ast.Ident); ok && id.name != "_" {
					append(shadowed, id.name)
				}
			}
		}
		for val in s.values {
			if val != nil {
				if pl, ok := val.derived_expr.(^ast.Proc_Lit); ok {
					_check_proc_lit_immut_params(pl, used_src, line_offset, file_label, out, alloc)
				}
			}
		}
	case ^ast.Assign_Stmt:
		for lhs in s.lhs {
			if lhs == nil do continue
			id, is_id := lhs.derived_expr.(^ast.Ident)
			if !is_id || id.name == "_" do continue
			pt, is_param := params^[id.name]
			if !is_param || _str_in_slice(shadowed^[:], id.name) do continue

			ln := max(id.pos.line - line_offset, 1)
			col := max(id.pos.column, 1)
			msg: string
			if strings.has_prefix(pt, "^") {
				msg = fmt.tprintf("Cannot assign to procedure parameter `%s` (Odin parameters are immutable). Dereference the pointer to mutate it: `%s^ = ...`.", id.name, id.name)
			} else if pt != "" {
				msg = fmt.tprintf("Cannot assign to procedure parameter `%s: %s` (Odin parameters are immutable copies). Use a local variable (e.g. `res := ...`), or pass a pointer `%s: ^%s` and write `%s^ = ...`.", id.name, pt, id.name, pt, id.name)
			} else {
				msg = fmt.tprintf("Cannot assign to procedure parameter `%s` (Odin parameters are immutable copies). Use a local variable or pass a pointer (`^T`) and dereference `%s^ = ...`.", id.name, id.name)
			}
			append(out, Studio_Diagnostic{
				file       = strings.clone(file_label, alloc),
				line       = ln,
				column     = col,
				end_column = col + max(len(id.name), 1),
				is_warning = false,
				message    = strings.clone(msg, alloc),
			})
		}
	}
}

@(private = "file")
_check_proc_lit_immut_params :: proc(
	pl: ^ast.Proc_Lit,
	used_src: string,
	line_offset: int,
	file_label: string,
	out: ^[dynamic]Studio_Diagnostic,
	alloc: mem.Allocator,
) {
	if pl == nil || pl.body == nil || pl.type == nil || pl.type.params == nil do return
	params := make(map[string]string, 8, context.temp_allocator)
	for field in pl.type.params.list {
		if field == nil do continue
		pt := field.type != nil ? _ast_type_slice(used_src, field.type) : ""
		for pn in field.names {
			if pn == nil do continue
			if id, ok := pn.derived_expr.(^ast.Ident); ok && id.name != "_" {
				params[id.name] = pt
			}
		}
	}
	if len(params) == 0 do return
	shadowed := make([dynamic]string, 0, 8, context.temp_allocator)
	_collect_immut_param_assigns_in_stmt(pl.body, used_src, line_offset, file_label, &params, &shadowed, out, alloc)
}

@(private = "file")
_lint_immutable_param_assignments_from_ast :: proc(
	f: ^ast.File,
	used_src: string,
	line_offset: int,
	file_label: string,
	allocator := context.temp_allocator,
) -> []Studio_Diagnostic {
	if f == nil || len(f.decls) == 0 do return nil
	out := make([dynamic]Studio_Diagnostic, 0, 4, allocator)
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd do continue
		for val in vd.values {
			if val == nil do continue
			if pl, ok := val.derived_expr.(^ast.Proc_Lit); ok {
				_check_proc_lit_immut_params(pl, used_src, line_offset, file_label, &out, allocator)
			}
		}
	}
	return out[:]
}

// AST linter catching direct assignments to immutable Odin procedure parameters (`x = ...`)
// with immediate guidance to use a local variable or pointer dereference (`x: ^T`, `x^ = ...`).
lint_immutable_param_assignments :: proc(
	code: string,
	is_scoped_body: bool = false,
	file_label: string = "in_ram_buffer.odin",
	allocator := context.temp_allocator,
) -> []Studio_Diagnostic {
	if strings.trim_space(code) == "" do return nil
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	parse_src := code
	line_offset := is_scoped_body ? 2 : 0
	if !is_scoped_body && !odin_source_has_package_decl(code) {
		parse_src = strings.concatenate({"package _ram_immut\n", code}, mem.dynamic_arena_allocator(&arena))
		line_offset = 1
	}
	f, _, used_src := parse_odin_in_arena(parse_src, file_label, is_scoped_body, &arena)
	return _lint_immutable_param_assignments_from_ast(&f, used_src, line_offset, file_label, allocator)
}

// Lints an `.odin` file's `package <name>` declaration against its containing folder and sibling `.odin` files:
// - Missing `package` declaration -> Error on line 1.
// - Conflicts with sibling `.odin` file(s) in the same directory -> Error on the `package` line.
// - Standalone file whose package name doesn't match the folder name -> Warning on the `package` line.
lint_odin_package_for_file :: proc(code: string, file_abs: string, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	if file_abs == "" || len(strings.trim_space(code)) == 0 do return nil
	low_f := strings.to_lower(file_abs, context.temp_allocator)
	if !strings.has_suffix(low_f, ".odin") do return nil
	if is_engine_script_path(file_abs) do return nil

	dir := filepath.dir(file_abs)
	if dir == "" || dir == "." do return nil
	expected_pkg, from_sibling := engine.expected_odin_package_for_dir(dir, file_abs, context.temp_allocator)
	if expected_pkg == "" do return nil
	dir_base := filepath.base(dir)
	if dir_base == "" || dir_base == "." do dir_base = expected_pkg

	actual_pkg, pkg_line, found_pkg := engine.extract_odin_package_name(code, context.temp_allocator)
	out := make([dynamic]Studio_Diagnostic, 0, 1, allocator)
	if !found_pkg {
		append(&out, Studio_Diagnostic{
			file       = strings.clone(file_abs, allocator),
			line       = 1,
			column     = 1,
			end_column = 16,
			is_warning = false,
			message    = fmt.aprintf("Missing package declaration: add 'package %s' for folder '%s' (Alt+Enter to fix).", expected_pkg, dir_base, allocator = allocator),
		})
	} else if actual_pkg == "" {
		append(&out, Studio_Diagnostic{
			file       = strings.clone(file_abs, allocator),
			line       = max(pkg_line, 1),
			column     = 1,
			end_column = 16,
			is_warning = false,
			message    = fmt.aprintf("Incomplete package declaration: expected 'package %s' for folder '%s' (Alt+Enter to fix).", expected_pkg, dir_base, allocator = allocator),
		})
	} else if actual_pkg != expected_pkg {
		ln_str, _ := _line_slice_1based(code, pkg_line)
		col := 1
		if pi := strings.index(ln_str, actual_pkg); pi >= 0 do col = pi + 1
		if from_sibling {
			append(&out, Studio_Diagnostic{
				file       = strings.clone(file_abs, allocator),
				line       = max(pkg_line, 1),
				column     = col,
				end_column = col + len(actual_pkg),
				is_warning = false,
				message    = fmt.aprintf("Package mismatch: 'package %s' must be 'package %s' for folder '%s' (Alt+Enter to fix).", actual_pkg, expected_pkg, dir_base, allocator = allocator),
			})
		} else {
			append(&out, Studio_Diagnostic{
				file       = strings.clone(file_abs, allocator),
				line       = max(pkg_line, 1),
				column     = col,
				end_column = col + len(actual_pkg),
				is_warning = true,
				message    = fmt.aprintf("Package name '%s' does not match folder '%s' — expected 'package %s' (Alt+Enter to fix).", actual_pkg, dir_base, expected_pkg, allocator = allocator),
			})
		}
	}
	return out[:]
}

@(private = "file")
_attr_has_component :: proc(attrs: [dynamic]^ast.Attribute) -> bool {
	for a in attrs {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			#partial switch ex in el.derived_expr {
			case ^ast.Ident:
				if ex.name == "component" do return true
			case ^ast.Field_Value:
				if ex.field != nil {
					if fid, ok_f := ex.field.derived_expr.(^ast.Ident); ok_f && fid.name == "component" {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file")
_field_type_is_comp_data :: proc(expr: ^ast.Expr) -> bool {
	if expr == nil do return false
	#partial switch ex in expr.derived_expr {
	case ^ast.Ident:
		return ex.name == "CompData"
	case ^ast.Selector_Expr:
		return ex.field != nil && ex.field.name == "CompData"
	}
	return false
}

@(private = "file")
_has_leading_package_token :: proc(code: string) -> bool {
	t: tokenizer.Tokenizer
	tokenizer.init(&t, code, "pkg_probe.odin", _silent_lint_tok_err)
	for {
		tk := tokenizer.scan(&t)
		if tk.kind == .EOF do return false
		if tk.kind == .Comment do continue
		return tk.kind == .Package
	}
}

// Emits a diagnostic on `@(component)` structs that omit `using base: [engine.]CompData` as their first field.
// Uses real `core:odin/parser` AST inspection instead of line/substring scanning so words like
// `"Destruction"` or `{` inside `@(component={...})` attribute strings never cause false positives.
lint_missing_component_base :: proc(code, file_label: string, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	if code == "" || !strings.contains(code, "@(component") do return nil
	out := make([dynamic]Studio_Diagnostic, 0, 2, allocator)

	line_offset := 0
	parse_src := code
	if !_has_leading_package_token(code) {
		line_offset = 1
		parse_src = strings.concatenate({"package _lint_tmp\n", code}, context.temp_allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	pf, _, _ := parse_odin_in_arena(parse_src, file_label != "" ? file_label : "component_lint.odin", false, &arena)
	for decl in pf.decls {
		if decl == nil do continue
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.values) == 0 do continue
		if !_attr_has_component(vd.attributes) do continue

		st, is_st := vd.values[0].derived_expr.(^ast.Struct_Type)
		if !is_st || st == nil do continue

		has_comp_data := false
		if st.fields != nil && len(st.fields.list) > 0 {
			f := st.fields.list[0]
			if f != nil && (.Using in f.flags) {
				if _field_type_is_comp_data(f.type) || (f.type == nil && len(f.names) > 0 && _field_type_is_comp_data(f.names[0])) {
					has_comp_data = true
				}
			}
		}

		if !has_comp_data {
			raw_ln := st.tok_pos.line > 0 ? st.tok_pos.line : vd.pos.line
			diag_line := max(raw_ln - line_offset, 1)
			raw_line, _ := _line_slice_1based(code, diag_line)
			col := 1
			for col <= len(raw_line) && (raw_line[col - 1] == ' ' || raw_line[col - 1] == '\t') {
				col += 1
			}
			append(&out, Studio_Diagnostic{
				file       = strings.clone(file_label, allocator),
				line       = diag_line,
				column     = col,
				end_column = max(col + 6, len(strings.trim_right_space(raw_line)) + 1),
				is_warning = false,
				message    = strings.clone("Missing component base: `@(component)` struct must declare `using base: engine.CompData` as its first field.", allocator),
			})
		}
	}
	return out[:]
}

@(private = "file")
_line_slice_1based :: proc(src: string, line_1based: int) -> (ln: string, ok: bool) {
	if line_1based < 1 || len(src) == 0 do return "", false
	cur_line := 1
	i := 0
	for i <= len(src) {
		nl := strings.index_byte(src[i:], '\n')
		line_end := nl >= 0 ? i + nl : len(src)
		if cur_line == line_1based {
			s := src[i:line_end]
			if len(s) > 0 && s[len(s) - 1] == '\r' {
				s = s[:len(s) - 1]
			}
			return s, true
		}
		if nl < 0 do break
		cur_line += 1
		i = line_end + 1
	}
	return "", false
}

@(private = "file")
_exact_token_end_col :: proc(src: string, line_1based: int, col_1based: int) -> int {
	ln, ok := _line_slice_1based(src, line_1based)
	if !ok do return max(col_1based + 1, 2)
	c0 := clamp(col_1based - 1, 0, len(ln))
	if c0 >= len(ln) do return c0 + 1

	is_word :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
	}
	ch := ln[c0]
	if is_word(ch) {
		e := c0 + 1
		for e < len(ln) && is_word(ln[e]) do e += 1
		return e + 1
	}
	if ch == '"' || ch == '\'' || ch == '`' {
		e := c0 + 1
		for e < len(ln) {
			if ch != '`' && ln[e] == '\\' && e + 1 < len(ln) {
				e += 2
				continue
			}
			if ln[e] == ch {
				e += 1
				break
			}
			e += 1
		}
		return e + 1
	}
	if c0 + 3 <= len(ln) {
		tri := ln[c0 : c0 + 3]
		if tri == "..=" || tri == "..<" || tri == "---" {
			return c0 + 4
		}
	}
	if c0 + 2 <= len(ln) {
		two := ln[c0 : c0 + 2]
		if two == ":=" || two == "::" || two == "==" || two == "!=" || two == "<=" || two == ">=" ||
		   two == "+=" || two == "-=" || two == "*=" || two == "/=" || two == "%=" ||
		   two == "&=" || two == "|=" || two == "^=" || two == "&&" || two == "||" ||
		   two == "<<" || two == ">>" || two == "->" || two == ".." {
			return c0 + 3
		}
	}
	return c0 + 2
}

@(private = "file")
_refine_diag_end_columns :: proc(diags: []Studio_Diagnostic, target_file: string, src: string) {
	if len(diags) == 0 || len(src) == 0 do return
	target_key := target_file != "" ? _norm_path_key(target_file, context.temp_allocator) : ""
	for &d in diags {
		if d.line < 1 || d.end_column > d.column + 1 do continue
		matches := target_key == "" || d.file == "in_ram_buffer.odin" || d.file == "buffer.odin" ||
			_norm_path_key(d.file, context.temp_allocator) == target_key
		if matches {
			d.end_column = max(d.end_column, _exact_token_end_col(src, d.line, d.column))
		}
	}
}

// Proactive lightweight static failure predictor scanning Odin code for common crash & dangling-memory hazards
// (stack slice/pointer returns, unchecked integer-to-rawptr casts, and append()-invalidated slice/elem pointers).
predict_unsafe_odin_hazards :: proc(code: string, file_label: string = "buffer.odin", allocator := context.temp_allocator) -> []Studio_Diagnostic {
	out := make([dynamic]Studio_Diagnostic, allocator)
	if len(code) == 0 do return out[:]

	_is_ident_ch :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
	}
	_first_ident :: proc(s: string) -> string {
		t := strings.trim_space(s)
		i := 0
		for i < len(t) && _is_ident_ch(t[i]) do i += 1
		return i > 0 ? t[:i] : ""
	}
	_slice_alias_source :: proc(rhs: string) -> string {
		t := strings.trim_space(rhs)
		if strings.has_prefix(t, "&") {
			rest := strings.trim_space(t[1:])
			nm := _first_ident(rest)
			if nm != "" && len(rest) > len(nm) && rest[len(nm)] == '[' do return nm
		} else {
			nm := _first_ident(t)
			if nm != "" && len(t) > len(nm) + 1 && t[len(nm)] == '[' && strings.contains(t[len(nm):], ":") {
				return nm
			}
		}
		return ""
	}

	stack_locals := make(map[string]int, 8, context.temp_allocator)
	stack_arrays := make(map[string]int, 8, context.temp_allocator)
	slice_views  := make(map[string]int, 8, context.temp_allocator)
	brace_depth      := 0
	type_brace_depth := 0
	pending_type_blk := false

	lines := strings.split_lines(code, context.temp_allocator)
	for raw_ln, idx in lines {
		ln_no := idx + 1
		ln := raw_ln
		if cm := strings.index(ln, "//"); cm >= 0 do ln = ln[:cm]
		trimmed := strings.trim_space(ln)

		prev_brace_depth := brace_depth
		for bi := 0; bi < len(ln); bi += 1 {
			if ln[bi] == '{' {
				brace_depth += 1
				if pending_type_blk && type_brace_depth == 0 {
					type_brace_depth = brace_depth
					pending_type_blk = false
				}
			} else if ln[bi] == '}' {
				if type_brace_depth > 0 && brace_depth <= type_brace_depth {
					type_brace_depth = 0
				}
				if brace_depth > 0 {
					brace_depth -= 1
				}
			}
		}

		if trimmed == "" do continue

		if (strings.contains(trimmed, ":: struct") || strings.contains(trimmed, ":: enum") || strings.contains(trimmed, ":: union")) && !strings.contains(trimmed, "}") {
			if type_brace_depth == 0 {
				if strings.contains(trimmed, "{") {
					type_brace_depth = max(brace_depth, 1)
				} else {
					pending_type_blk = true
				}
			}
			continue
		}

		if strings.contains(trimmed, ":: proc") && prev_brace_depth == 0 {
			clear(&stack_locals)
			clear(&stack_arrays)
			clear(&slice_views)
			pending_type_blk = false
			continue
		}

		if prev_brace_depth == 0 || type_brace_depth > 0 {
			continue
		}

		if col_eq := strings.index(trimmed, ":="); col_eq > 0 {
			lhs := _first_ident(trimmed[:col_eq])
			rhs := strings.trim_space(trimmed[col_eq + 2:])
			if lhs != "" {
				if strings.has_prefix(rhs, "[") && !strings.has_prefix(rhs, "[dynamic]") && !strings.has_prefix(rhs, "[]") {
					stack_locals[lhs] = ln_no
					stack_arrays[lhs] = ln_no
				} else if !strings.has_prefix(rhs, "[") &&
				          !strings.has_prefix(rhs, "^") &&
				          !strings.has_prefix(rhs, "&") &&
				          !strings.has_prefix(rhs, "rawptr") &&
				          !strings.contains(rhs, "make(") &&
				          !strings.contains(rhs, "new(") &&
				          !strings.contains(rhs, "cast(^") &&
				          !strings.contains(rhs, "_ref(") &&
				          !strings.contains(rhs, "_ptr(") {
					stack_locals[lhs] = ln_no
				}
				if src_arr := _slice_alias_source(rhs); src_arr != "" {
					slice_views[src_arr] = ln_no
				}
			}
		} else if colon := strings.index_byte(trimmed, ':'); colon > 0 && colon + 1 < len(trimmed) && trimmed[colon + 1] != ':' && trimmed[colon + 1] != '=' {
			lhs := _first_ident(trimmed[:colon])
			rhs := strings.trim_space(trimmed[colon + 1:])
			// Only record fixed-size array or value variable declarations inside proc bodies (skip struct fields, pointers, slices, procs)
			is_fixed_arr := strings.has_prefix(rhs, "[") && !strings.has_prefix(rhs, "[dynamic]") && !strings.has_prefix(rhs, "[]")
			is_ptr_or_slice := strings.has_prefix(rhs, "^") || strings.has_prefix(rhs, "[dynamic]") || strings.has_prefix(rhs, "[]") || strings.has_prefix(rhs, "rawptr") || rhs == "string" || rhs == "cstring"
			is_proc_sig := strings.contains(trimmed, "proc(") || strings.contains(trimmed, "proc \"")
			if lhs != "" && rhs != "" && !is_proc_sig && !is_ptr_or_slice {
				stack_locals[lhs] = ln_no
				if is_fixed_arr {
					stack_arrays[lhs] = ln_no
				}
			}
		}

		if strings.has_prefix(trimmed, "return ") {
			ret_e := strings.trim_space(trimmed[len("return "):])
			if strings.has_prefix(ret_e, "&") {
				nm := _first_ident(ret_e[1:])
				if _, is_local := stack_locals[nm]; is_local {
					append(&out, Studio_Diagnostic{
						file       = strings.clone(file_label, allocator),
						line       = ln_no,
						column     = 1,
						end_column = len(raw_ln) + 1,
						is_warning = true,
						message    = strings.clone(fmt.tprintf("[UNSAFE] Returning `&%s` escapes stack memory and produces a dangling pointer on return.", nm), allocator),
					})
				}
			} else if br := strings.index_byte(ret_e, '['); br > 0 && strings.contains(ret_e[br:], ":") {
				nm := _first_ident(ret_e[:br])
				if _, is_arr := stack_arrays[nm]; is_arr {
					append(&out, Studio_Diagnostic{
						file       = strings.clone(file_label, allocator),
						line       = ln_no,
						column     = 1,
						end_column = len(raw_ln) + 1,
						is_warning = true,
						message    = strings.clone(fmt.tprintf("[UNSAFE] Returning slice `%s[:]` of a stack-local array returns a dangling pointer.", nm), allocator),
					})
				}
			}
		}

		if strings.contains(trimmed, "rawptr(uintptr(") || strings.contains(trimmed, "cast(rawptr)uintptr(") {
			append(&out, Studio_Diagnostic{
				file       = strings.clone(file_label, allocator),
				line       = ln_no,
				column     = 1,
				end_column = len(raw_ln) + 1,
				is_warning = true,
				message    = strings.clone("[UNSAFE] Casting raw integer to `rawptr` bypasses allocator bounds; call `hot.validate_raw_ptr()` before dereferencing.", allocator),
			})
		}

		if app_idx := strings.index(trimmed, "append(&"); app_idx >= 0 {
			rest := trimmed[app_idx + len("append(&"):]
			arr_nm := _first_ident(rest)
			if view_ln, has_view := slice_views[arr_nm]; has_view {
				append(&out, Studio_Diagnostic{
					file       = strings.clone(file_label, allocator),
					line       = ln_no,
					column     = app_idx + 1,
					end_column = len(raw_ln) + 1,
					is_warning = true,
					message    = strings.clone(fmt.tprintf("[UNSAFE] `append(&%s)` may reallocate heap memory and invalidate the earlier slice/element pointer on line %d.", arr_nm, view_ln), allocator),
				})
			}
		}
	}
	return out[:]
}

// Parses `odin check -error-pos-style:unix` plain-text output into `Studio_Diagnostic`
// entries via zero-JSON `odin_intel.parse_odin_text_diagnostics`.
parse_odin_compiler_diagnostics :: proc(raw_out, fallback_file: string, exit_code: int, allocator := context.temp_allocator) -> []Studio_Diagnostic {
	parsed := intel.parse_odin_text_diagnostics(raw_out, context.temp_allocator)
	out := make([dynamic]Studio_Diagnostic, 0, max(len(parsed), 1), allocator)
	for d in parsed {
		norm_file := _norm_path(d.file, context.temp_allocator)
		msg_lo := strings.to_lower(d.message, context.temp_allocator)
		is_warn := d.severity == .Warning || d.severity == .Hint
		if strings.contains(msg_lo, "syntax error") ||
		   strings.contains(msg_lo, "invalid path") ||
		   strings.contains(msg_lo, "cannot find package") ||
		   strings.contains(msg_lo, "does not exist") ||
		   strings.contains(msg_lo, "undeclared name") {
			is_warn = false
		}
		append(&out, Studio_Diagnostic{
			file       = strings.clone(norm_file, allocator),
			line       = max(d.line, 1),
			column     = max(d.col, 1),
			end_column = max(d.end_col, d.col + 1),
			is_warning = is_warn,
			message    = strings.clone(d.message, allocator),
		})
	}
	if len(out) == 0 && exit_code != 0 {
		first_meaningful := ""
		for raw_ln in strings.split_lines(raw_out, context.temp_allocator) {
			ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
			if ln != "" {
				first_meaningful = ln
				break
			}
		}
		msg := first_meaningful != "" ? first_meaningful : fmt.tprintf("odin check failed (exit %d)", exit_code)
		fb := fallback_file != "" ? _norm_path(fallback_file, allocator) : strings.clone("buffer.odin", allocator)
		append(&out, Studio_Diagnostic{
			file       = fb,
			line       = 1,
			column     = 1,
			end_column = 2,
			is_warning = false,
			message    = strings.clone(msg, allocator),
		})
	}
	return out[:]
}

// Stages temp overlay files and writes an ephemeral `-overlay:<file>` manifest for unsaved
// in-repo `haati/*` / `plugins/*` buffers so `odin check` sees live unsaved RAM edits
// without copying directories or breaking `#load(...)` relative paths.
@(private = "file")
_build_stage_b_overlay_manifest :: proc(
	repo_root:     string,
	eff_haati_abs: string,
	file_abs:      string,
	ram_code:      string,
	overlays:      []Dirty_File_Overlay,
	pid:           int,
	run_seq:       u64,
	allocator := context.temp_allocator,
) -> (manifest_path: string, temp_files: []string, has_overlay: bool) {
	env_ov_dir, _ := filepath.join({repo_root, "builds", "_studio_check_env", "ov_tmp"}, context.temp_allocator)
	_ = os.make_directory_all(env_ov_dir)

	entries := make([dynamic]intel.Overlay_Entry, 0, len(overlays) + 2, context.temp_allocator)
	temps   := make([dynamic]string, 0, len(overlays) + 2, allocator)
	seen    := make(map[string]bool, len(overlays) * 2 + 4, context.temp_allocator)

	haati_real_norm := _norm_path(_join_path({repo_root, "haati"}, context.temp_allocator), context.temp_allocator)
	haati_real_key  := _norm_path_key(haati_real_norm, context.temp_allocator)
	core_mod_norm   := _norm_path(_join_path({repo_root, "core_components"}, context.temp_allocator), context.temp_allocator)
	core_mod_key    := _norm_path_key(core_mod_norm, context.temp_allocator)
	plugins_norm    := _norm_path(_join_path({repo_root, "plugins"}, context.temp_allocator), context.temp_allocator)
	plugins_key     := _norm_path_key(plugins_norm, context.temp_allocator)
	pkgs_norm       := fmt.tprintf("%s/packages", strings.trim_suffix(haati_real_norm, "/"))
	pkgs_key        := _norm_path_key(pkgs_norm, context.temp_allocator)
	eff_haati_norm  := _norm_path(eff_haati_abs, context.temp_allocator)
	eff_haati_key   := _norm_path_key(eff_haati_abs, context.temp_allocator)
	remap_haati     := eff_haati_key != "" && eff_haati_key != haati_real_key

	add_buf :: proc(
		orig_abs:       string,
		code:           string,
		idx:            int,
		env_ov_dir:     string,
		pid:            int,
		run_seq:        u64,
		haati_real_key: string,
		core_mod_norm:  string,
		core_mod_key:   string,
		plugins_norm:   string,
		plugins_key:    string,
		pkgs_norm:      string,
		pkgs_key:       string,
		eff_haati_norm: string,
		remap_haati:    bool,
		entries:        ^[dynamic]intel.Overlay_Entry,
		temps:          ^[dynamic]string,
		seen:           ^map[string]bool,
		alloc:          runtime.Allocator,
	) {
		if orig_abs == "" do return
		if !strings.has_suffix(strings.to_lower(orig_abs, context.temp_allocator), ".odin") do return
		orig_norm := _norm_path(orig_abs, context.temp_allocator)
		orig_key  := _norm_path_key(orig_norm, context.temp_allocator)
		if seen[orig_key] do return

		tmp_f, _ := filepath.join({env_ov_dir, fmt.tprintf("_studio_ov_%d_%d_%d.odin", pid, run_seq, idx)}, alloc)
		if os.write_entire_file(tmp_f, transmute([]u8)code) != nil do return
		append(temps, tmp_f)
		tmp_norm := _norm_path(tmp_f, context.temp_allocator)

		add_alias :: proc(alias_norm, tmp_norm: string, entries: ^[dynamic]intel.Overlay_Entry, seen: ^map[string]bool) {
			if alias_norm == "" do return
			alias_key := _norm_path_key(alias_norm, context.temp_allocator)
			if !seen[alias_key] {
				seen[alias_key] = true
				append(entries, intel.Overlay_Entry{original_path = alias_norm, replacement_path = tmp_norm})
			}
		}

		add_alias(orig_norm, tmp_norm, entries, seen)

		// Alias core_components/ and plugins/ NTFS junctions bidirectionally with `haati/packages/<pkg>/...`
		// so `odin check haati/packages/<pkg>` ALWAYS reads the live RAM overlay instead of stale disk!
		if core_mod_key != "" && strings.has_prefix(orig_key, core_mod_key) && len(orig_norm) > len(core_mod_key) {
			tail := strings.trim_prefix(orig_norm[len(core_mod_key):], "/")
			pkg_alias := fmt.tprintf("%s/%s", strings.trim_suffix(pkgs_norm, "/"), tail)
			add_alias(pkg_alias, tmp_norm, entries, seen)
			if remap_haati {
				eff_pkg_alias := fmt.tprintf("%s/packages/%s", strings.trim_suffix(eff_haati_norm, "/"), tail)
				add_alias(eff_pkg_alias, tmp_norm, entries, seen)
			}
		} else if plugins_key != "" && strings.has_prefix(orig_key, plugins_key) && len(orig_norm) > len(plugins_key) {
			tail := strings.trim_prefix(orig_norm[len(plugins_key):], "/")
			pkg_alias := fmt.tprintf("%s/%s", strings.trim_suffix(pkgs_norm, "/"), tail)
			add_alias(pkg_alias, tmp_norm, entries, seen)
			if remap_haati {
				eff_pkg_alias := fmt.tprintf("%s/packages/%s", strings.trim_suffix(eff_haati_norm, "/"), tail)
				add_alias(eff_pkg_alias, tmp_norm, entries, seen)
			}
		} else if pkgs_key != "" && strings.has_prefix(orig_key, pkgs_key) && len(orig_norm) > len(pkgs_key) {
			tail := strings.trim_prefix(orig_norm[len(pkgs_key):], "/")
			core_alias := fmt.tprintf("%s/%s", strings.trim_suffix(core_mod_norm, "/"), tail)
			add_alias(core_alias, tmp_norm, entries, seen)
			plug_alias := fmt.tprintf("%s/%s", strings.trim_suffix(plugins_norm, "/"), tail)
			add_alias(plug_alias, tmp_norm, entries, seen)
		}

		// If `haati:` collection resolves through `builds/_studio_check_env/haati_col`,
		// also overlay the junction alias path so imported packages see the same RAM buffer.
		if remap_haati && strings.has_prefix(orig_key, haati_real_key) && len(orig_norm) > len(haati_real_key) {
			tail := strings.trim_prefix(orig_norm[len(haati_real_key):], "/")
			alias_norm := fmt.tprintf("%s/%s", strings.trim_suffix(eff_haati_norm, "/"), tail)
			add_alias(alias_norm, tmp_norm, entries, seen)
		}
	}

	idx := 0
	if file_abs != "" {
		add_buf(file_abs, ram_code, idx, env_ov_dir, pid, run_seq, haati_real_key, core_mod_norm, core_mod_key, plugins_norm, plugins_key, pkgs_norm, pkgs_key, eff_haati_norm, remap_haati, &entries, &temps, &seen, allocator)
		idx += 1
	}
	for ov in overlays {
		if ov.is_bodin || ov.abs_path == "" do continue
		add_buf(ov.abs_path, ov.code, idx, env_ov_dir, pid, run_seq, haati_real_key, core_mod_norm, core_mod_key, plugins_norm, plugins_key, pkgs_norm, pkgs_key, eff_haati_norm, remap_haati, &entries, &temps, &seen, allocator)
		idx += 1
	}

	if len(entries) == 0 {
		return "", temps[:], false
	}

	manifest_path, _ = filepath.join({env_ov_dir, fmt.tprintf("_studio_ov_%d_%d.manifest", pid, run_seq)}, allocator)
	ov_bytes := intel.format_odin_overlay_bytes(entries[:], context.temp_allocator)
	if os.write_entire_file(manifest_path, ov_bytes) != nil {
		for tf in temps do _ = os.remove(tf)
		return "", nil, false
	}
	append(&temps, manifest_path)
	return manifest_path, temps[:], true
}

@(private = "file")
_clear_pub_diags_locked :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for d in _chk.pub_diags {
		delete(d.file)
		delete(d.message)
	}
	clear(&_chk.pub_diags)
}

@(private = "file")
_clear_stage_b_diags_locked :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for d in _chk.pub_stage_b_diags {
		delete(d.file)
		delete(d.message)
	}
	clear(&_chk.pub_stage_b_diags)
	if _chk.pub_stage_b_file != "" {
		delete(_chk.pub_stage_b_file)
		_chk.pub_stage_b_file = ""
	}
}

@(private = "file")
_set_pub_summary_locked :: proc(s: string) {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _chk.pub_summary != "" do delete(_chk.pub_summary)
	_chk.pub_summary = strings.clone(s)
}

@(private = "file")
_clear_req_overlays_locked :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for ov in _chk.req_overlays {
		if ov.abs_path != "" do delete(ov.abs_path)
		if ov.code     != "" do delete(ov.code)
	}
	clear(&_chk.req_overlays)
}

// Publishes all open dirty Code Studio tabs so background `odin check` includes unsaved sibling files.
set_checker_dirty_overlays :: proc(overlays: []Dirty_File_Overlay) {
	ensure_checker_started()
	sync.mutex_lock(&_chk.mu)
	defer sync.mutex_unlock(&_chk.mu)

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	_clear_req_overlays_locked()
	for ov in overlays {
		if ov.abs_path == "" do continue
		append(&_chk.req_overlays, Dirty_File_Overlay{
			abs_path = _norm_path(ov.abs_path, context.allocator),
			code     = strings.clone(ov.code),
			is_bodin = ov.is_bodin,
		})
	}
}

@(private = "file")
_is_bodin_ram_source :: proc(file_abs, code: string) -> bool {
	if file_abs != "" && strings.has_suffix(strings.to_lower(file_abs, context.temp_allocator), ".bodin") {
		return true
	}
	return strings.contains(code, "// @BODIN_GRAPH_V1") || strings.contains(code, "// @BODIN_GENERATED_BEGIN")
}

@(private = "file")
_extract_bodin_odin_for_check :: proc(raw_bodin: string, allocator := context.temp_allocator) -> string {
	code := raw_bodin
	if b_idx := strings.index(code, engine.BODIN_GRAPH_BEGIN); b_idx >= 0 {
		code = code[:b_idx]
	} else if c_idx := strings.index(code, "/* @BODIN_GRAPH_V1"); c_idx >= 0 {
		code = code[:c_idx]
	}
	sb := strings.builder_make(0, len(code), allocator)
	for raw_ln in strings.split_lines(code, context.temp_allocator) {
		ln := strings.trim_suffix(raw_ln, "\r")
		tr := strings.trim_space(ln)
		// Preserve line count 1:1 with the `.bodin` file when eliding sentinel markers!
		if tr == engine.BODIN_GENERATED_BEGIN || tr == engine.BODIN_GENERATED_END {
			strings.write_byte(&sb, '\n')
			continue
		}
		strings.write_string(&sb, ln)
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}

@(private = "file")
_clean_dir_regular_files :: proc(abs_dir: string) {
	if abs_dir == "" || !os.is_dir(abs_dir) do return
	if dh, derr := os.open(abs_dir); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.type == .Directory do continue
				if fp, jerr := filepath.join({abs_dir, e.name}, context.temp_allocator); jerr == nil {
					_ = os.remove(fp)
				}
			}
		}
		os.close(dh)
	}
}

@(private = "file")
_unlink_junctions_in_dir :: proc(dir_abs: string) {
	if dir_abs == "" || !os.is_dir(dir_abs) do return
	if dh, derr := os.open(dir_abs); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.name == "." || e.name == ".." do continue
				full, _ := filepath.join({dir_abs, e.name}, context.temp_allocator)
				if e.type == .Directory || e.type == .Symlink {
					_ = engine.os_remove_dir_link(full)
				}
			}
		}
		os.close(dh)
	}
}

@(private = "file")
_unlink_checker_env_junctions :: proc(repo_root: string) {
	if repo_root == "" do return
	env_root, _ := filepath.join({repo_root, "builds", "_studio_check_env"}, context.temp_allocator)
	sandbox_dir, _ := filepath.join({env_root, "pkg_sandbox"}, context.temp_allocator)
	_unlink_junctions_in_dir(sandbox_dir)
	haati_col, _ := filepath.join({env_root, "haati_col"}, context.temp_allocator)
	if !os.is_dir(haati_col) do return

	pkgs_dir, _ := filepath.join({haati_col, "packages"}, context.temp_allocator)
	_unlink_junctions_in_dir(pkgs_dir)
	// Unlink top-level junctions inside `haati_col/` (everything except real `packages/` dir)
	if dh, derr := os.open(haati_col); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.name == "." || e.name == ".." || e.name == "packages" do continue
				if e.type == .Directory || e.type == .Symlink {
					full, _ := filepath.join({haati_col, e.name}, context.temp_allocator)
					_ = engine.os_remove_dir_link(full)
				}
			}
		}
		os.close(dh)
	}
}

@(private = "file")
_sync_dir_link :: proc(link_path, target_dir: string) {
	if target_dir == "" || !os.is_dir(target_dir) do return
	want_target := target_dir
	if abs_t, aerr := filepath.abs(target_dir, context.temp_allocator); aerr == nil && abs_t != "" {
		want_target = abs_t
	}
	if clean_t, cerr := filepath.clean(want_target, context.temp_allocator); cerr == nil && clean_t != "" {
		want_target = clean_t
	}
	if linfo, lerr := os.lstat(link_path, context.temp_allocator); lerr == nil {
		if linfo.type == .Symlink || engine.os_is_symlink_or_junction(link_path) {
			if cur, rerr := os.read_link(link_path, context.temp_allocator); rerr == nil && cur != "" {
				resolved := cur
				if !filepath.is_abs(cur) {
					if par := _dir_of_temp(link_path); par != "" && par != "." {
						resolved = _join_path({par, cur})
					}
				}
				if abs_c, caerr := filepath.abs(resolved, context.temp_allocator); caerr == nil && abs_c != "" {
					resolved = abs_c
				}
				if clean_c, ccerr := filepath.clean(resolved, context.temp_allocator); ccerr == nil && clean_c != "" {
					resolved = clean_c
				}
				if engine.paths_equal(resolved, want_target) && os.is_dir(link_path) {
					return
				}
			}
			_ = engine.os_remove_dir_link(link_path)
		} else if os.is_dir(link_path) {
			return
		}
	}
	_ = engine.os_create_dir_link(link_path, target_dir)
}

@(private = "file")
_ensure_haati_col_links :: proc(repo_root, env_root: string, proj_slug: string) -> (haati_col_dir: string) {
	haati_col_dir, _ = filepath.join({env_root, "haati_col"}, context.temp_allocator)
	pkgs_col_dir, _ := filepath.join({haati_col_dir, "packages"}, context.temp_allocator)
	_ = os.make_directory_all(pkgs_col_dir)

	src_haati, _ := filepath.join({repo_root, "haati"}, context.temp_allocator)
	if dh, derr := os.open(src_haati); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.type != .Directory || e.name == "packages" do continue
				src_d, _ := filepath.join({src_haati, e.name}, context.temp_allocator)
				dst_d, _ := filepath.join({haati_col_dir, e.name}, context.temp_allocator)
				_sync_dir_link(dst_d, src_d)
			}
		}
		os.close(dh)
	}

	valid_pkgs := make(map[string]bool, 32, context.temp_allocator)
	src_pkgs, _ := filepath.join({src_haati, "packages"}, context.temp_allocator)
	if os.is_dir(src_pkgs) {
		if dh, derr := os.open(src_pkgs); derr == nil {
			if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
				for e in entries {
					if e.type != .Directory && e.type != .Symlink do continue
					// Keep active project pointed at `proj_mirror/<slug>` rather than `haati/packages/`
					if proj_slug != "" && engine.paths_equal(e.name, proj_slug) do continue
					src_d, _ := filepath.join({src_pkgs, e.name}, context.temp_allocator)
					if !os.is_dir(src_d) do continue
					dst_d, _ := filepath.join({pkgs_col_dir, e.name}, context.temp_allocator)
					_sync_dir_link(dst_d, src_d)
					valid_pkgs[strings.to_lower(e.name, context.temp_allocator)] = true
				}
			}
			os.close(dh)
		}
	}

	// Fallback: also link built-in `core_components/<name>` if not yet present in `haati_col/packages/`.
	// Never blindly link disabled optional `plugins/<name>` — only enabled packages in `haati/packages/` compile.
	src_mods, _ := filepath.join({repo_root, "core_components"}, context.temp_allocator)
	if os.is_dir(src_mods) {
		if dh, derr := os.open(src_mods); derr == nil {
			if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
				for e in entries {
					if e.type != .Directory && e.type != .Symlink do continue
					if proj_slug != "" && engine.paths_equal(e.name, proj_slug) do continue
					src_d, _ := filepath.join({src_mods, e.name}, context.temp_allocator)
					if !os.is_dir(src_d) do continue
					dst_d, _ := filepath.join({pkgs_col_dir, e.name}, context.temp_allocator)
					_sync_dir_link(dst_d, src_d)
					valid_pkgs[strings.to_lower(e.name, context.temp_allocator)] = true
				}
			}
			os.close(dh)
		}
	}

	// Prune any stale or newly disabled plugin links in `haati_col/packages/`.
	if dh, derr := os.open(pkgs_col_dir); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.name == "." || e.name == ".." do continue
				if proj_slug != "" && engine.paths_equal(e.name, proj_slug) do continue
				if valid_pkgs[strings.to_lower(e.name, context.temp_allocator)] do continue
				stale_d, _ := filepath.join({pkgs_col_dir, e.name}, context.temp_allocator)
				_ = engine.os_remove_dir_link(stale_d)
			}
		}
		os.close(dh)
	}

	// Unlink stale project mirror junction when switching active projects
	if _chk.linked_proj_slug != "" && _chk.linked_proj_slug != proj_slug {
		old_link, _ := filepath.join({pkgs_col_dir, _chk.linked_proj_slug}, context.temp_allocator)
		_ = engine.os_remove_dir_link(old_link)
		delete(_chk.linked_proj_slug, runtime.default_allocator())
		_chk.linked_proj_slug = ""
	}
	return haati_col_dir
}

@(private = "file")
_sync_proj_mirror_tree :: proc(
	src_dir, dst_dir: string,
	prev_overlaid: ^map[string]bool,
	staged_map: ^map[string]string,
) {
	_ = os.make_directory_all(dst_dir)
	dh, derr := os.open(src_dir)
	if derr != nil do return
	defer os.close(dh)

	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return

	live_names := make(map[string]bool, len(entries) + 4, context.temp_allocator)
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		if e.type == .Directory {
			if strings.equal_fold(e.name, "builds") ||
			   strings.equal_fold(e.name, "cache") ||
			   strings.equal_fold(e.name, "library") ||
			   strings.equal_fold(e.name, "temp") ||
			   strings.equal_fold(e.name, "logs") ||
			   strings.equal_fold(e.name, "usersettings") ||
			   strings.equal_fold(e.name, "projectsettings") {
				continue
			}
			sub_src, _ := filepath.join({src_dir, e.name}, context.temp_allocator)
			sub_dst, _ := filepath.join({dst_dir, e.name}, context.temp_allocator)
			live_names[_norm_path_key(e.name, context.temp_allocator)] = true
			_sync_proj_mirror_tree(sub_src, sub_dst, prev_overlaid, staged_map)
			continue
		}
		if e.type != .Regular || !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".odin") do continue
		if e.name == "components_ext_generated.odin" ||
		   e.name == "unions_generated.odin" ||
		   e.name == "bp_nodes_wrappers_generated.odin" ||
		   e.name == "hot_procs_generated.odin" ||
		   e.name == "type_registration_generated.odin" {
			continue
		}

		src_f, _ := filepath.join({src_dir, e.name}, context.temp_allocator)
		dst_f, _ := filepath.join({dst_dir, e.name}, context.temp_allocator)
		dst_key := _norm_path_key(dst_f, context.temp_allocator)
		live_names[_norm_path_key(e.name, context.temp_allocator)] = true
		staged_map^[dst_key] = _norm_path(src_f, context.temp_allocator)

		need_copy := dst_key in prev_overlaid^
		if !need_copy {
			if dinfo, sterr := os.stat(dst_f, context.temp_allocator); sterr == nil && dinfo.type == .Regular {
				if dinfo.size != e.size || time.diff(dinfo.modification_time, e.modification_time) > 0 {
					need_copy = true
				}
			} else {
				need_copy = true
			}
		}
		if need_copy {
			if raw, rerr2 := os.read_entire_file(src_f, context.temp_allocator); rerr2 == nil {
				_ = os.write_entire_file(dst_f, raw)
			}
		}
	}

	// Remove orphaned mirrored files/dirs deleted from the source tree
	_remove_mirror_entry :: proc(path: string) {
		if engine.os_is_symlink_or_junction(path) {
			_ = engine.os_remove_dir_link(path)
			return
		}
		if os.is_dir(path) {
			if h, oerr := os.open(path); oerr == nil {
				if kids, kerr := os.read_dir(h, -1, context.temp_allocator); kerr == nil {
					for k in kids {
						if k.name == "." || k.name == ".." do continue
						kp, _ := filepath.join({path, k.name}, context.temp_allocator)
						_remove_mirror_entry(kp)
					}
				}
				os.close(h)
			}
			_ = os.remove(path)
			return
		}
		_ = os.remove(path)
	}
	if ddh, dderr := os.open(dst_dir); dderr == nil {
		if dentries, drerr := os.read_dir(ddh, -1, context.temp_allocator); drerr == nil {
			for de in dentries {
				if de.name == "." || de.name == ".." do continue
				if !(_norm_path_key(de.name, context.temp_allocator) in live_names) {
					rm_p, _ := filepath.join({dst_dir, de.name}, context.temp_allocator)
					_remove_mirror_entry(rm_p)
				}
			}
		}
		os.close(ddh)
	}
}

@(private = "file")
_staged_bodin_odin_filename :: proc(file_abs: string, allocator := context.temp_allocator) -> string {
	stem := strings.trim_suffix(filepath.base(file_abs), ".bodin")
	if stem == "" do stem = "custom_graph"
	return fmt.aprintf("%s_mhgraph_generated.odin", engine.vg_sanitize_bp_token(stem, context.temp_allocator), allocator = allocator)
}

@(private = "file")
_dir_of_temp :: proc(p: string) -> string {
	prev := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = prev
	return filepath.dir(p)
}

@(private = "file")
_join_path :: proc(elems: []string, allocator := context.temp_allocator) -> string {
	res, _ := filepath.join(elems, allocator)
	return res
}

@(private = "file")
_write_overlay_file :: proc(
	dst_file, orig_abs, raw_code: string,
	is_bodin: bool,
	staged_map: ^map[string]string,
	new_overlaid: ^map[string]bool,
) -> bool {
	content := is_bodin ? _extract_bodin_odin_for_check(raw_code, context.temp_allocator) : raw_code
	_ = os.make_directory_all(_dir_of_temp(dst_file))
	if os.write_entire_file(dst_file, transmute([]u8)content) != nil {
		return false
	}
	dst_key := _norm_path_key(dst_file, context.temp_allocator)
	staged_map^[dst_key] = _norm_path(orig_abs, context.temp_allocator)
	new_overlaid^[dst_key] = true
	return true
}

@(private = "file")
_pkg_dir_uses_parent_rel_import :: proc(abs_pkg_dir: string) -> bool {
	if abs_pkg_dir == "" || !os.is_dir(abs_pkg_dir) do return false
	dh, derr := os.open(abs_pkg_dir)
	if derr != nil do return false
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return false
	for e in entries {
		if e.type != .Regular || !strings.has_suffix(e.name, ".odin") do continue
		fp, _ := filepath.join({abs_pkg_dir, e.name}, context.temp_allocator)
		if raw, rerr2 := os.read_entire_file(fp, context.temp_allocator); rerr2 == nil {
			if strings.contains(string(raw), "\"../") do return true
		}
	}
	return false
}

// Stages built-in `@(bp_node)` / `@(hot_proc)` helper sources from `haati/hot_scripts/` into
// `target_dir` so `.bodin` scripts (`package hot_scripts`) resolve `__bpwrap_*` and runtime helpers.
stage_bodin_check_helpers :: proc(repo_root, target_dir: string, staged_map: ^map[string]string = nil) {
	if repo_root == "" || target_dir == "" do return
	hot_dir, _ := filepath.join({repo_root, "haati", "hot_scripts"}, context.temp_allocator)
	if !os.is_dir(hot_dir) do return
	_ = os.make_directory_all(target_dir)
	for fname in ([3]string{"builtin_bp_nodes.odin", "bp_nodes_wrappers_generated.odin", "builtin_hot_scripts.odin"}) {
		src_f, _ := filepath.join({hot_dir, fname}, context.temp_allocator)
		dst_f, _ := filepath.join({target_dir, fname}, context.temp_allocator)
		if os.exists(dst_f) || !os.exists(src_f) do continue
		if raw, err := os.read_entire_file(src_f, context.temp_allocator); err == nil {
			if os.write_entire_file(dst_f, raw) == nil && staged_map != nil {
				staged_map^[_norm_path_key(dst_f, context.temp_allocator)] = _norm_path(src_f, context.temp_allocator)
			}
		}
	}
}

@(private = "file")
_is_safe_stage_b_bp_var_type :: proc(t: string) -> bool {
	tr := strings.trim_space(t)
	if tr == "" || strings.contains_any(tr, " ()\t\r\n") do return false
	switch tr {
	case "f32", "f64", "int", "uint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "bool", "string", "cstring", "rawptr",
	     "[2]f32", "[3]f32", "[4]f32", "quaternion128", "hot.Hot_Entity":
		return true
	}
	return false
}

// Builds the synthetic package/import/scope header prepended during Stage-B `odin check`
// for both scoped node bodies (`is_scoped = true`) and standalone Blueprint `Odin_Function_Node`
// declarations (`is_scoped = false`, no `package` line). Returns the exact newline count so
// compiler diagnostics map 1:1 back to the user's buffer lines.
build_scoped_stage_b_header :: proc(
	sandbox_pkg: string,
	ram_code: string,
	is_scoped: bool,
	allocator := context.temp_allocator,
) -> (header: string, line_count: int) {
	pkg := sandbox_pkg != "" ? sandbox_pkg : "hot_scripts"
	sb := strings.builder_make(0, 384, allocator)
	fmt.sbprintf(&sb, "package %s\n", pkg)

	has_user_imports := strings.contains(ram_code, "import ")
	if !has_user_imports || !strings.contains(ram_code, "\"core:math\"") {
		strings.write_string(&sb, "@(require) import \"core:math\"\n")
	}
	if !has_user_imports || !strings.contains(ram_code, "\"core:math/linalg\"") {
		strings.write_string(&sb, "@(require) import \"core:math/linalg\"\n")
	}
	if !has_user_imports || !strings.contains(ram_code, "\"haati:engine/hot_api\"") {
		strings.write_string(&sb, "@(require) import hot \"haati:engine/hot_api\"\n")
	}

	bp_vars := _snapshot_bp_vars_for_checker(context.temp_allocator)
	bp_fields_sb := strings.builder_make(0, 128, context.temp_allocator)
	bp_field_cnt := 0
	for v in bp_vars {
		nm := strings.trim_space(v.name)
		if nm == "" || nm == "api" || nm == "self" || nm == "dt" || nm == "bp" || strings.contains_any(nm, " ()\t\r\n") {
			continue
		}
		ft := _is_safe_stage_b_bp_var_type(v.odin_type) ? strings.trim_space(v.odin_type) : "rawptr"
		if bp_field_cnt > 0 do strings.write_string(&bp_fields_sb, ", ")
		fmt.sbprintf(&bp_fields_sb, "%s: %s", nm, ft)
		bp_field_cnt += 1
	}
	bp_fields := strings.to_string(bp_fields_sb)

	if is_scoped {
		if bp_field_cnt > 0 {
			strings.write_string(&sb, "_MH_StageB_BP :: struct { ")
			strings.write_string(&sb, bp_fields)
			strings.write_string(&sb, " }\n")
			strings.write_string(&sb, "_mh_stage_b_scoped :: proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, using bp: ^_MH_StageB_BP, dt: f32) {\n")
		} else {
			strings.write_string(&sb, "_mh_stage_b_scoped :: proc(api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32) {\n")
		}
	} else {
		strings.write_string(&sb, "@(private = \"file\") api: ^hot.Engine_Hot_API\n")
		strings.write_string(&sb, "@(private = \"file\") self: hot.Hot_Entity\n")
		strings.write_string(&sb, "@(private = \"file\") dt: f32\n")
		if bp_field_cnt > 0 {
			strings.write_string(&sb, "@(private = \"file\") _MH_StageB_BP :: struct { ")
			strings.write_string(&sb, bp_fields)
			strings.write_string(&sb, " }; @(private = \"file\") bp: ^_MH_StageB_BP\n")
		}
	}

	header = strings.to_string(sb)
	for i := 0; i < len(header); i += 1 {
		if header[i] == '\n' do line_count += 1
	}
	return header, line_count
}

// Returns the `-collection:haati` directory to pass to `odin check`. When checking an
// in-repo `haati/...` package directly against the repo root, pointing `-collection:haati`
// at `<repo_root>/haati` ensures relative imports (like `"core"`) and `"haati:..."`
// imports canonicalize to the exact same directory instead of duplicating `package core`
// across Windows junctions in `builds/_studio_check_env/haati_col/`.
@(private = "file")
_dir_has_any_odin_file :: proc(abs_dir: string) -> bool {
	if abs_dir == "" || !os.is_dir(abs_dir) do return false
	dh, derr := os.open(abs_dir)
	if derr != nil do return false
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return false
	for e in entries {
		if e.type == .Regular && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".odin") {
			return true
		}
	}
	return false
}

@(private = "file")
_repo_relative_if_inside :: proc(repo_root, target_path: string, allocator := context.temp_allocator) -> string {
	norm_t := _norm_path(target_path, context.temp_allocator)
	if repo_root == "" || !filepath.is_abs(norm_t) {
		return strings.clone(norm_t, allocator)
	}
	rk := _norm_path_key(repo_root, context.temp_allocator)
	tk := _norm_path_key(norm_t, context.temp_allocator)
	pref := fmt.tprintf("%s/", rk)
	if strings.has_prefix(tk, pref) && len(norm_t) > len(pref) {
		return strings.clone(norm_t[len(pref):], allocator)
	}
	return strings.clone(norm_t, allocator)
}

stage_effective_haati_collection :: proc(repo_root, haati_col_dir, check_target, pkg_dir: string, allocator := context.temp_allocator) -> string {
	norm_ct  := _repo_relative_if_inside(repo_root, check_target, context.temp_allocator)
	norm_pkg := _repo_relative_if_inside(repo_root, pkg_dir, context.temp_allocator)
	use_repo_haati := haati_col_dir == "" ||
		strings.has_prefix(norm_ct, "haati/") ||
		strings.has_prefix(norm_ct, "plugins/") ||
		strings.has_prefix(norm_pkg, "haati/engine") ||
		strings.has_prefix(norm_pkg, "haati/editor") ||
		strings.has_prefix(norm_pkg, "plugins/")
	if use_repo_haati && repo_root != "" {
		joined, _ := filepath.join({repo_root, "haati"}, allocator)
		return joined
	}
	return strings.clone(haati_col_dir, allocator)
}

@(private = "file")
_stage_check_environment :: proc(
	repo_root, abs_pkg_dir, pkg_dir, file_abs, ram_code: string,
	is_bodin: bool,
	is_scoped: bool,
	overlays: []Dirty_File_Overlay,
	prev_overlaid: ^map[string]bool,
	allocator := context.temp_allocator,
) -> (
	check_target: string,
	haati_col_dir: string,
	proj_mirror_slug: string,
	proj_root: string,
	proj_slug: string,
	staged_map: map[string]string,
	new_overlaid: map[string]bool,
	staged_target_file: string,
	synthetic_header_lines: int,
	ok: bool,
) {
	staged_map = make(map[string]string, 32, allocator)
	new_overlaid = make(map[string]bool, 16, context.temp_allocator)
	env_root, _ := filepath.join({repo_root, "builds", "_studio_check_env"}, context.temp_allocator)
	_ = os.make_directory_all(env_root)

	has_proj := engine.has_active_project()
	proj_root = has_proj ? engine.active_project_root() : ""
	proj_slug = (has_proj && proj_root != "") ? engine.active_project_slug(allocator) : ""

	haati_col_dir = _ensure_haati_col_links(repo_root, env_root, proj_slug)

	// Sync active project mirror if present (never mutating `haati/packages/<slug>`)
	if proj_root != "" && proj_slug != "" && os.is_dir(proj_root) {
		proj_mirror_slug, _ = filepath.join({env_root, "proj_mirror", proj_slug}, allocator)
		_sync_proj_mirror_tree(proj_root, proj_mirror_slug, prev_overlaid, &staged_map)
		pkg_link, _ := filepath.join({haati_col_dir, "packages", proj_slug}, context.temp_allocator)
		_sync_dir_link(pkg_link, proj_mirror_slug)
		sync.mutex_lock(&_chk.mu)
		if _chk.linked_proj_slug == "" {
			_chk.linked_proj_slug = strings.clone(proj_slug, runtime.default_allocator())
		}
		sync.mutex_unlock(&_chk.mu)

		// Overlay dirty project files into `proj_mirror/<slug>` (enforce '/' path boundary so `Proj2` never matches `Proj`)
		norm_proj_key := strings.trim_right(_norm_path_key(proj_root, context.temp_allocator), "/")
		norm_proj_prefix := strings.concatenate({norm_proj_key, "/"}, context.temp_allocator)
		for ov in overlays {
			ov_key := _norm_path_key(ov.abs_path, context.temp_allocator)
			if strings.has_prefix(ov_key, norm_proj_prefix) {
				rel_sub := _norm_path(ov.abs_path, context.temp_allocator)[len(norm_proj_prefix):]
				if ov.is_bodin {
					gen_nm := _staged_bodin_odin_filename(ov.abs_path, context.temp_allocator)
					rel_dir := _dir_of_temp(rel_sub)
					dst_ov := (rel_dir == "." || rel_dir == "") ? _join_path({proj_mirror_slug, gen_nm}) : _join_path({proj_mirror_slug, rel_dir, gen_nm})
					_write_overlay_file(dst_ov, ov.abs_path, ov.code, true, &staged_map, &new_overlaid)
				} else {
					dst_ov, _ := filepath.join({proj_mirror_slug, rel_sub}, context.temp_allocator)
					_write_overlay_file(dst_ov, ov.abs_path, ov.code, false, &staged_map, &new_overlaid)
				}
			}
		}

		// If the currently focused buffer is inside the active project, check its mirrored dir
		// (except `.bodin`, which lives in `package hot_scripts` and needs built-in wrapper isolation).
		file_key := _norm_path_key(file_abs, context.temp_allocator)
		if !is_scoped && !is_bodin && file_abs != "" && strings.has_prefix(file_key, norm_proj_prefix) {
			rel_sub := _norm_path(file_abs, context.temp_allocator)[len(norm_proj_prefix):]
			rel_dir := _dir_of_temp(rel_sub)
			dst_active: string
			if is_bodin {
				gen_nm := _staged_bodin_odin_filename(file_abs, context.temp_allocator)
				dst_active = (rel_dir == "." || rel_dir == "") ? _join_path({proj_mirror_slug, gen_nm}) : _join_path({proj_mirror_slug, rel_dir, gen_nm})
			} else {
				dst_active, _ = filepath.join({proj_mirror_slug, rel_sub}, context.temp_allocator)
			}
			if _write_overlay_file(dst_active, file_abs, ram_code, is_bodin, &staged_map, &new_overlaid) {
				check_target = (rel_dir == "." || rel_dir == "") ? strings.clone(proj_mirror_slug, allocator) : _join_path({proj_mirror_slug, rel_dir}, allocator)
				return check_target, haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, strings.clone(file_abs, allocator), 0, true
			}
		}
	}

	// Packages using relative `"../..."` imports (like `haati/editor`, or sibling `.odin` files with `"../"`)
	// or built-in engine/editor/plugin packages check their real `pkg_dir` against `haati_col`
	// so both sibling (`"../..."`) and child (`"core"`, `"hot_api"`) relative imports resolve naturally.
	// Resolve missing/unlinked `haati/packages/<plugin>` to `plugins/<plugin>` or the real file directory
	// so copied engine folders with spaces (e.g. `Haati_Engine - Copy`) never check an empty directory!
	eff_abs_pkg_dir := abs_pkg_dir
	eff_pkg_dir     := pkg_dir
	if !_dir_has_any_odin_file(eff_abs_pkg_dir) {
		if strings.has_prefix(eff_pkg_dir, "haati/packages/") {
			alt_rel := fmt.tprintf("plugins/%s", eff_pkg_dir[len("haati/packages/"):])
			alt_abs, _ := filepath.join({repo_root, alt_rel}, context.temp_allocator)
			if _dir_has_any_odin_file(alt_abs) {
				eff_pkg_dir     = alt_rel
				eff_abs_pkg_dir = alt_abs
			}
		}
		if !_dir_has_any_odin_file(eff_abs_pkg_dir) && file_abs != "" {
			fdir := _dir_of_temp(file_abs)
			if _dir_has_any_odin_file(fdir) {
				eff_abs_pkg_dir = fdir
				eff_pkg_dir     = _repo_relative_if_inside(repo_root, fdir, context.temp_allocator)
			}
		}
	}

	is_in_repo_haati := strings.has_prefix(eff_pkg_dir, "haati/") || strings.has_prefix(eff_pkg_dir, "plugins/")
	is_standalone_decl := !is_scoped && !is_bodin && strings.trim_space(ram_code) != "" &&
		(!odin_source_has_package_decl(ram_code) || filepath.base(file_abs) == SCOPED_NODE_DECL_VIRTUAL_FILE)
	uses_rel_parent := eff_pkg_dir == "haati/editor" || strings.contains(ram_code, "\"../") || is_in_repo_haati || _pkg_dir_uses_parent_rel_import(eff_abs_pkg_dir)
	if !is_standalone_decl && (!is_scoped || is_in_repo_haati) && uses_rel_parent && eff_abs_pkg_dir != "" && _dir_has_any_odin_file(eff_abs_pkg_dir) && !is_bodin {
		check_rel := _repo_relative_if_inside(repo_root, eff_pkg_dir != "" ? eff_pkg_dir : eff_abs_pkg_dir, context.temp_allocator)
		if is_scoped && strings.has_prefix(check_rel, "haati/engine") {
			// Scoped popups on `haati/engine*` check the real package without duplicating `package core` in `pkg_sandbox/`.
			return strings.clone(check_rel, allocator), haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, "", 0, true
		}
		if !is_scoped {
			return strings.clone(check_rel, allocator), haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, "", 0, true
		}
	}

	// Never stage bundled Odin stdlib files (`tools/odin/{base,core,vendor}/`) into `pkg_sandbox/`.
	if is_odin_stdlib_path(file_abs) || is_odin_stdlib_path(eff_abs_pkg_dir) {
		return "", haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, "", 0, false
	}

	// Stage any other workspace/plugin/sandbox `.odin`/`.bodin` package in `pkg_sandbox/`
	sandbox_dir, _ := filepath.join({env_root, "pkg_sandbox"}, context.temp_allocator)
	_ = os.make_directory_all(sandbox_dir)
	_unlink_junctions_in_dir(sandbox_dir)
	_clean_dir_regular_files(sandbox_dir)

	sandbox_pkg := "hot_scripts"
	active_bodin_gen_name := is_bodin ? _staged_bodin_odin_filename(file_abs, context.temp_allocator) : ""
	active_is_test := file_abs != "" && strings.has_suffix(file_abs, "_test.odin")
	if eff_abs_pkg_dir != "" && os.is_dir(eff_abs_pkg_dir) {
		if dh, derr := os.open(eff_abs_pkg_dir); derr == nil {
			if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
				for e in entries {
					if strings.has_prefix(e.name, ".") do continue
					src_f, _ := filepath.join({eff_abs_pkg_dir, e.name}, context.temp_allocator)
					dst_f, _ := filepath.join({sandbox_dir, e.name}, context.temp_allocator)
					if engine.os_entry_is_dir(e.type, src_f) {
						if e.name != "tests" && e.name != "builds" && e.name != "library" {
							_sync_dir_link(dst_f, src_f)
						}
						continue
					}
					if e.type != .Regular || !strings.has_suffix(e.name, ".odin") do continue
					if is_bodin && active_bodin_gen_name != "" && strings.equal_fold(e.name, active_bodin_gen_name) do continue
					// Skip previously baked Blueprint graph files when checking a standalone node declaration
					// or scoped body so editing `MyNode :: proc(...)` never collides with its baked copy!
					if (is_scoped || is_standalone_decl) && strings.has_suffix(e.name, "_mhgraph_generated.odin") do continue
					if strings.has_suffix(e.name, "_test.odin") && !active_is_test do continue
					if raw, rerr2 := os.read_entire_file(src_f, context.temp_allocator); rerr2 == nil {
						raw_txt := string(raw)
						file_pkg := odin_source_has_package_decl(raw_txt) ? extract_odin_package_name(raw_txt) : ""
						if is_bodin && file_pkg != "" && file_pkg != "hot_scripts" do continue
						if !is_bodin && file_pkg != "" {
							sandbox_pkg = file_pkg
						}
						if os.write_entire_file(dst_f, raw) == nil {
							staged_map[_norm_path_key(dst_f, context.temp_allocator)] = _norm_path(src_f, context.temp_allocator)
						}
					}
				}
			}
			os.close(dh)
		}
	}

	norm_pkg_key := abs_pkg_dir != "" ? _norm_path_key(abs_pkg_dir, context.temp_allocator) : ""
	for ov in overlays {
		ov_dir_key := _norm_path_key(_dir_of_temp(ov.abs_path), context.temp_allocator)
		if norm_pkg_key != "" && ov_dir_key == norm_pkg_key {
			if is_bodin && !ov.is_bodin && odin_source_has_package_decl(ov.code) && extract_odin_package_name(ov.code) != "hot_scripts" {
				continue
			}
			ov_name := ov.is_bodin ? _staged_bodin_odin_filename(ov.abs_path, context.temp_allocator) : filepath.base(ov.abs_path)
			dst_ov, _ := filepath.join({sandbox_dir, ov_name}, context.temp_allocator)
			tmp_overlaid := make(map[string]bool, 4, context.temp_allocator)
			_write_overlay_file(dst_ov, ov.abs_path, ov.code, ov.is_bodin, &staged_map, &tmp_overlaid)
		}
	}

	if strings.trim_space(ram_code) != "" {
		write_code := ram_code
		ov_name := is_bodin ? _staged_bodin_odin_filename(file_abs, context.temp_allocator) : (file_abs != "" ? filepath.base(file_abs) : "in_ram_script.odin")
		orig_label := file_abs != "" ? file_abs : "in_ram_buffer.odin"
		if is_scoped {
			ov_name = "mh_scoped_body_sandbox.odin"
			header, hdr_lines := build_scoped_stage_b_header(sandbox_pkg, ram_code, true, context.temp_allocator)
			write_code = strings.concatenate({header, ram_code, "\n}\n"}, context.temp_allocator)
			synthetic_header_lines = hdr_lines
		} else if !is_bodin && !odin_source_has_package_decl(ram_code) {
			ov_name = "mh_scoped_node_decl_sandbox.odin"
			header, hdr_lines := build_scoped_stage_b_header(sandbox_pkg, ram_code, false, context.temp_allocator)
			write_code = strings.concatenate({header, ram_code}, context.temp_allocator)
			synthetic_header_lines = hdr_lines
		}
		staged_target_file = strings.clone(orig_label, allocator)
		dst_ov, _ := filepath.join({sandbox_dir, ov_name}, context.temp_allocator)
		tmp_overlaid := make(map[string]bool, 4, context.temp_allocator)
		if !_write_overlay_file(dst_ov, orig_label, write_code, is_bodin, &staged_map, &tmp_overlaid) {
			return "", "", "", "", "", staged_map, new_overlaid, "", 0, false
		}
	}

	if is_bodin || sandbox_pkg == "hot_scripts" {
		stage_bodin_check_helpers(repo_root, sandbox_dir, &staged_map)
	}

	return strings.clone("builds/_studio_check_env/pkg_sandbox", allocator), haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, staged_target_file, synthetic_header_lines, true
}

@(private = "file")
_remap_checker_diag_path :: proc(
	raw_path: string,
	repo_root: string,
	proj_root: string,
	proj_slug: string,
	staged_map: ^map[string]string,
	allocator := context.temp_allocator,
) -> string {
	norm := _norm_path(raw_path, context.temp_allocator)
	key  := _norm_path_key(norm, context.temp_allocator)
	if orig, ok := staged_map^[key]; ok && orig != "" {
		return strings.clone(orig, allocator)
	}
	if !filepath.is_abs(norm) && repo_root != "" {
		abs_joined, _ := filepath.join({repo_root, norm}, context.temp_allocator)
		abs_key := _norm_path_key(abs_joined, context.temp_allocator)
		if orig, ok := staged_map^[abs_key]; ok && orig != "" {
			return strings.clone(orig, allocator)
		}
	}

	norm_lo := core.ascii_to_lower(norm, context.temp_allocator)
	if proj_slug != "" && proj_root != "" {
		marker := fmt.tprintf("builds/_studio_check_env/proj_mirror/%s/", proj_slug)
		marker_lo := core.ascii_to_lower(marker, context.temp_allocator)
		if idx := strings.index(norm_lo, marker_lo); idx >= 0 && idx + len(marker_lo) <= len(norm) {
			rel := norm[idx + len(marker_lo):]
			mapped, _ := filepath.join({proj_root, rel}, allocator)
			return _norm_path(mapped, allocator)
		}
	}

	col_marker := "builds/_studio_check_env/haati_col/"
	if idx := strings.index(norm_lo, col_marker); idx >= 0 && idx + len(col_marker) <= len(norm) {
		rel := norm[idx + len(col_marker):]
		if !filepath.is_abs(repo_root) {
			return fmt.aprintf("haati/%s", rel, allocator = allocator)
		}
		mapped, _ := filepath.join({repo_root, "haati", rel}, allocator)
		return _norm_path(mapped, allocator)
	}

	if !filepath.is_abs(norm) && repo_root != "" {
		mapped, _ := filepath.join({repo_root, norm}, context.temp_allocator)
		return _norm_path(mapped, allocator)
	}
	return strings.clone(norm, allocator)
}

@(private = "file")
_worker_proc :: proc(_t: ^thread.Thread) {
	context = runtime.default_context()
	context.assertion_failure_proc = crash_journal.assertion_failure

	last_syntax_rev:   u64 = 0
	last_compiler_rev: u64 = 0
	last_syntax_ok:    bool = true
	run_seq:           u64 = 0

	prev_overlaid_mirrors := make(map[string]bool, 8, runtime.default_allocator())
	defer {
		for k in prev_overlaid_mirrors do delete(k, runtime.default_allocator())
		delete(prev_overlaid_mirrors)
	}

	for {
		sync.mutex_lock(&_chk.mu)
		for !_chk.stop_requested {
			need_syntax := _chk.req_revision > last_syntax_rev
			has_stage_b_target := strings.trim_space(_chk.req_code) != "" && (_chk.req_is_scoped || _chk.req_pkg_dir != "" || _req_file_valid_for_stage_b(_chk.req_file_abs, _chk.req_code))
			need_comp := last_syntax_ok && has_stage_b_target && (_chk.req_force_stage_b || _chk.req_revision > last_compiler_rev)
			if need_syntax || need_comp do break
			sync.cond_wait(&_chk.cv, &_chk.mu)
		}
		if _chk.stop_requested {
			sync.mutex_unlock(&_chk.mu)
			break
		}

		cur_rev      := _chk.req_revision
		edit_tick    := _chk.req_edit_tick
		force_now    := _chk.req_force_stage_b
		cur_is_bodin := !_chk.req_is_scoped && _is_bodin_ram_source(_chk.req_file_abs, _chk.req_code)
		has_pkg      := strings.trim_space(_chk.req_code) != "" && (_chk.req_is_scoped || _chk.req_pkg_dir != "" || _req_file_valid_for_stage_b(_chk.req_file_abs, _chk.req_code))
		elapsed_ms   := time.duration_milliseconds(time.tick_since(edit_tick))
		delay_ms     := _get_problem_delay_ms()

		if cur_rev > last_syntax_rev && !force_now && elapsed_ms < delay_ms {
			wait_dur := time.Duration(delay_ms - elapsed_ms + 10) * time.Millisecond
			_ = sync.cond_wait_with_timeout(&_chk.cv, &_chk.mu, wait_dur)
			sync.mutex_unlock(&_chk.mu)
			continue
		}

		// --- STAGE A: Lock-Free Fast In-RAM `core:odin/parser` Syntax Check (< 0.15 ms) ---
		if cur_rev > last_syntax_rev {
			code_copy   := strings.clone(_chk.req_code, context.temp_allocator)
			file_copy   := strings.clone(_chk.req_file_abs, context.temp_allocator)
			is_scoped   := _chk.req_is_scoped
			sync.mutex_unlock(&_chk.mu)

			// Skip Stage A & Stage B for read-only bundled Odin Stdlib files and `#+build ignore`
			// compiler-builtin doc stubs (e.g. `tools/odin/base/intrinsics/intrinsics.odin`).
			if !is_scoped && (is_odin_stdlib_path(file_copy) || odin_source_has_build_ignore(code_copy)) {
				last_syntax_rev   = cur_rev
				last_compiler_rev = cur_rev
				last_syntax_ok    = false
				sync.mutex_lock(&_chk.mu)
				if _chk.req_revision == cur_rev {
					_clear_pub_diags_locked()
					_clear_stage_b_diags_locked()
					_chk.pub_revision      = cur_rev
					_chk.pub_syntax_ms     = 0
					_chk.req_force_stage_b = false
					_chk.pub_stage         = .Idle
					lbl := is_odin_stdlib_path(file_copy) ? "Odin Stdlib (Read-Only)" : "Build-Ignored Stub"
					_set_pub_summary_locked(lbl)
				}
				sync.mutex_unlock(&_chk.mu)
				free_all(context.temp_allocator)
				continue
			}

			diags_raw, syn_ms := check_odin_syntax_in_ram(code_copy, is_scoped, context.temp_allocator)
			diags_buf := make([dynamic]Studio_Diagnostic, 0, len(diags_raw) + 2, context.temp_allocator)
			for d in diags_raw do append(&diags_buf, d)
			if !is_scoped && file_copy != "" {
				pkg_diags := lint_odin_package_for_file(code_copy, file_copy, context.temp_allocator)
				_merge_diagnostics_no_dup_line(&diags_buf, pkg_diags, context.temp_allocator)
			}
			diags := diags_buf[:]
			last_syntax_rev = cur_rev
			skip_hazards_a := is_engine_script_path(file_copy)
			has_syn_errors := false
			first_err_line := 1
			for d in diags {
				if skip_hazards_a && strings.has_prefix(d.message, "[UNSAFE]") do continue
				if !d.is_warning {
					if !has_syn_errors do first_err_line = d.line
					has_syn_errors = true
				}
			}
			last_syntax_ok = !has_syn_errors

			sync.mutex_lock(&_chk.mu)
			if _chk.req_revision == cur_rev {
				_clear_pub_diags_locked()
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				for d in diags {
					if skip_hazards_a && strings.has_prefix(d.message, "[UNSAFE]") do continue
					df := (d.file == "in_ram_buffer.odin" && file_copy != "") ? file_copy : d.file
					append(&_chk.pub_diags, Studio_Diagnostic{
						file       = strings.clone(df),
						line       = d.line,
						column     = d.column,
						end_column = d.end_column,
						is_warning = d.is_warning,
						is_stale   = d.is_stale,
						message    = strings.clone(d.message),
					})
				}
				if has_pkg && _chk.pub_stage_b_file != "" && _norm_path_key(file_copy, context.temp_allocator) == _norm_path_key(_chk.pub_stage_b_file, context.temp_allocator) {
					for sd in _chk.pub_stage_b_diags {
						dup := false
						for pd in _chk.pub_diags {
							if pd.line == sd.line && (pd.message == sd.message || (!pd.is_warning && !sd.is_warning)) {
								dup = true
								break
							}
						}
						if !dup {
							append(&_chk.pub_diags, Studio_Diagnostic{
								file       = strings.clone(sd.file),
								line       = sd.line,
								column     = sd.column,
								end_column = sd.end_column,
								is_warning = sd.is_warning,
								is_stale   = true,
								message    = strings.clone(sd.message),
							})
						}
					}
				}
				_chk.pub_revision  = cur_rev
				_chk.pub_syntax_ms = syn_ms
				if has_syn_errors || !has_pkg {
					_chk.req_force_stage_b = false
				}
				if has_syn_errors {
					_chk.pub_stage = .Syntax_Error
					_set_pub_summary_locked(fmt.tprintf("Syntax Error (Line %d) — %.2f ms", first_err_line, syn_ms))
				} else {
					_chk.pub_stage = .Syntax_OK
					_set_pub_summary_locked(fmt.tprintf("Syntax OK (%.2f ms)", syn_ms))
				}
				context.allocator = prev_a
			}
			sync.mutex_unlock(&_chk.mu)
			free_all(context.temp_allocator)
			continue
		}

		// --- STAGE B: Isolated Single-Flight `odin check -overlay -export-semantics:cbor -error-pos-style:unix` ---
		if last_syntax_ok && has_pkg && (force_now || cur_rev > last_compiler_rev) {
			if !force_now && elapsed_ms < delay_ms {
				wait_dur := time.Duration(delay_ms - elapsed_ms + 10) * time.Millisecond
				_ = sync.cond_wait_with_timeout(&_chk.cv, &_chk.mu, wait_dur)
				sync.mutex_unlock(&_chk.mu)
				continue
			}

			comp_is_scoped := _chk.req_is_scoped
			pkg_dir  := strings.clone(_chk.req_pkg_dir, context.temp_allocator)
			file_abs := strings.clone(_chk.req_file_abs, context.temp_allocator)
			ram_code := strings.clone(_chk.req_code, context.temp_allocator)
			overlays_copy := make([]Dirty_File_Overlay, len(_chk.req_overlays), context.temp_allocator)
			for ov, i in _chk.req_overlays {
				overlays_copy[i] = Dirty_File_Overlay{
					abs_path = strings.clone(ov.abs_path, context.temp_allocator),
					code     = strings.clone(ov.code, context.temp_allocator),
					is_bodin = ov.is_bodin,
				}
			}

			eng_root := engine.engine_root(context.temp_allocator)
			if eng_root == "" {
				eng_root = engine.resolve_repo_root(context.temp_allocator)
			}
			abs_pkg_dir := pkg_dir
			if pkg_dir != "" && !filepath.is_abs(pkg_dir) {
				abs_pkg_dir, _ = filepath.join({eng_root, pkg_dir}, context.temp_allocator)
			}

			_chk.req_force_stage_b = false
			_chk.pub_stage         = .Running_Compiler
			_set_pub_summary_locked("Typechecking RAM Sandbox...")
			sync.mutex_unlock(&_chk.mu)

			run_seq += 1
			t_comp := time.tick_now()
			repo_root := eng_root
			odin_exe  := engine.resolve_odin_binary(context.temp_allocator)
			builds_d, _ := filepath.join({repo_root, "builds"}, context.temp_allocator)
			_ = os.make_directory_all(builds_d)
			pid_now := os.get_pid()
			diag_out_path, _ := filepath.join({repo_root, fmt.tprintf("builds/_studio_check_%d_%d.tmp", pid_now, run_seq)}, context.temp_allocator)
			sem_cbor_path, _ := filepath.join({repo_root, fmt.tprintf("builds/_studio_check_%d_%d.cbor", pid_now, run_seq)}, context.temp_allocator)

			check_target, haati_col_dir, proj_mirror_slug, proj_root, proj_slug, staged_map, new_overlaid, staged_target_file, synthetic_header_lines, stage_ok :=
				_stage_check_environment(repo_root, abs_pkg_dir, pkg_dir, file_abs, ram_code, cur_is_bodin, comp_is_scoped, overlays_copy, &prev_overlaid_mirrors, context.temp_allocator)

			for k in prev_overlaid_mirrors do delete(k, runtime.default_allocator())
			clear(&prev_overlaid_mirrors)
			for k, v in new_overlaid {
				if v {
					prev_overlaid_mirrors[strings.clone(k, runtime.default_allocator())] = true
				}
			}

			comp_diags: []Studio_Diagnostic = nil
			comp_exit := 0
			was_cancelled := false
			if stage_ok && check_target != "" {
				check_arg := _repo_relative_if_inside(repo_root, check_target, context.temp_allocator)
				check_abs := filepath.is_abs(check_arg) ? check_arg : _join_path({repo_root, check_arg}, context.temp_allocator)
				if !_dir_has_any_odin_file(check_abs) {
					stage_ok = false
				}
			}
			if stage_ok && check_target != "" {
				check_arg := _repo_relative_if_inside(repo_root, check_target, context.temp_allocator)
				cmd := make([dynamic]string, context.temp_allocator)
				if check_arg == "haati/editor" {
					append(&cmd, odin_exe, "check", "haati/editor", "-vet-unused")
				} else {
					// Isolated `-no-entry-point` packages must not use `-vet-unused` so uninstantiated
					// polymorphic procs / helper imports do not emit false unused-import errors.
					append(&cmd, odin_exe, "check", check_arg, "-no-entry-point")
				}
				eff_haati_abs := stage_effective_haati_collection(repo_root, haati_col_dir, check_arg, pkg_dir, context.temp_allocator)
				if !os.is_dir(eff_haati_abs) {
					eff_haati_abs = _join_path({repo_root, "haati"}, context.temp_allocator)
				}
				eff_haati_col := _repo_relative_if_inside(repo_root, eff_haati_abs, context.temp_allocator)
				append(&cmd,
					"-thread-count:2",
					fmt.tprintf("-collection:haati=%s", eff_haati_col),
				)
				if proj_mirror_slug != "" && proj_slug != "" {
					rel_pm := _repo_relative_if_inside(repo_root, proj_mirror_slug, context.temp_allocator)
					append(&cmd,
						fmt.tprintf("-collection:project=%s", rel_pm),
						fmt.tprintf("-collection:%s=%s", proj_slug, rel_pm),
					)
				} else if proj_root != "" && proj_slug != "" && _dir_has_any_odin_file(proj_root) {
					rel_pr := _repo_relative_if_inside(repo_root, proj_root, context.temp_allocator)
					append(&cmd,
						fmt.tprintf("-collection:project=%s", rel_pr),
						fmt.tprintf("-collection:%s=%s", proj_slug, rel_pr),
					)
				}

				// Native Odin `-overlay` for unsaved in-repo `haati/*` / `plugins/*` buffers (fixes stale disk skip!)
				ov_temp_files: []string = nil
				if staged_target_file == "" && !comp_is_scoped && !cur_is_bodin {
					if ov_manifest, ov_files, has_ov := _build_stage_b_overlay_manifest(
						repo_root, eff_haati_abs, file_abs, ram_code, overlays_copy, pid_now, run_seq, context.temp_allocator,
					); has_ov {
						ov_temp_files = ov_files
						ov_rel := _repo_relative_if_inside(repo_root, ov_manifest, context.temp_allocator)
						append(&cmd, fmt.tprintf("-overlay:%s", ov_rel))
					}
				}

				sem_cbor_rel := _repo_relative_if_inside(repo_root, sem_cbor_path, context.temp_allocator)
				append(&cmd,
					"-ignore-unknown-attributes",
					"-error-pos-style:unix",
					"-max-error-count:1000",
					"-export-semantics:cbor",
					fmt.tprintf("-export-semantics-file:%s", sem_cbor_rel),
				)

				odin_env := engine.env_with_bundled_odin_root(nil, context.temp_allocator)
				if p_h, started := engine.bg_process_start_to_file(repo_root, cmd[:], odin_env, diag_out_path, true); started {
					exited := false
					exit_code := -1
					deadline := time.tick_add(time.tick_now(), 25 * time.Second)
					for {
						ex, ec := engine.bg_process_poll(&p_h)
						if ex {
							exited = true
							exit_code = ec
							break
						}
						// Instant 15ms cancellation when a newer keystroke arrives or checker stops!
						sync.mutex_lock(&_chk.mu)
						stale_now := _chk.req_revision != cur_rev || _chk.stop_requested
						sync.mutex_unlock(&_chk.mu)
						if stale_now {
							engine.bg_process_kill(&p_h)
							was_cancelled = true
							break
						}
						if time.tick_diff(time.tick_now(), deadline) <= 0 {
							engine.bg_process_kill(&p_h)
							exited = false
							exit_code = -1
							break
						}
						time.sleep(15 * time.Millisecond)
					}

					if !was_cancelled {
						comp_exit = exited ? exit_code : -1
						fb_file := file_abs != "" ? file_abs : "buffer.odin"
						if raw_diag, rerr := os.read_entire_file(diag_out_path, context.temp_allocator); rerr == nil {
							comp_diags = parse_odin_compiler_diagnostics(string(raw_diag), fb_file, comp_exit, context.temp_allocator)
						} else if comp_exit != 0 {
							comp_diags = parse_odin_compiler_diagnostics("", fb_file, comp_exit, context.temp_allocator)
						}
						// Ingest compiler-exact binary CBOR semantics into `_chk.semantics` (remapping mirror paths -> real workspace paths)
						if cbor_bytes, cerr := os.read_entire_file(sem_cbor_path, context.temp_allocator); cerr == nil && len(cbor_bytes) > 0 {
							doc_vers := intel.document_store_snapshot_versions(get_studio_doc_store(), context.temp_allocator)
							_, _ = intel.semantics_store_load_cbor(&_chk.semantics, cbor_bytes, doc_vers, staged_map)
						}
					}
					_ = os.remove(diag_out_path)
					_ = os.remove(sem_cbor_path)
				} else {
					comp_exit = -1
					comp_diags = parse_odin_compiler_diagnostics("", file_abs, comp_exit, context.temp_allocator)
				}
				for tf in ov_temp_files {
					_ = os.remove(tf)
				}
			}

			if was_cancelled {
				free_all(context.temp_allocator)
				continue
			}

			comp_ms := f32(time.duration_milliseconds(time.tick_since(t_comp)))
			last_compiler_rev = cur_rev

			display_file := file_abs != "" ? file_abs : "in_ram_buffer.odin"
			is_bodin_b := strings.has_suffix(strings.to_lower(display_file, context.temp_allocator), ".bodin")
			hazards_b := !is_engine_script_path(display_file) ? predict_unsafe_odin_hazards(ram_code, display_file, context.temp_allocator) : nil
			legacy_b  := strings.contains(ram_code, "moonhug:") ? lint_legacy_moonhug_imports(ram_code, display_file, proj_slug, context.temp_allocator) : nil
			immut_b   := !is_bodin_b ? lint_immutable_param_assignments(ram_code, comp_is_scoped, display_file, context.temp_allocator) : nil

			// Map staged compiler diagnostics back to exact workspace/project file paths and count real errors.
			final_diags := make([dynamic]Studio_Diagnostic, 0, len(comp_diags) + len(hazards_b) + len(legacy_b), context.temp_allocator)
			staged_target_key := staged_target_file != "" ? _norm_path_key(staged_target_file, context.temp_allocator) : ""
			ram_lines := 1
			for bi := 0; bi < len(ram_code); bi += 1 {
				if ram_code[bi] == '\n' do ram_lines += 1
			}
			hard_err_count := 0
			warn_count := 0
			for d in comp_diags {
				df := _remap_checker_diag_path(d.file, repo_root, proj_root, proj_slug, &staged_map, context.temp_allocator)
				adj_line := d.line
				is_target_file := staged_target_key != "" && _norm_path_key(df, context.temp_allocator) == staged_target_key
				if synthetic_header_lines > 0 && is_target_file {
					if d.line <= synthetic_header_lines && (strings.contains(d.message, "imported") || strings.contains(d.message, "not used")) {
						continue
					}
					adj_line = max(d.line - synthetic_header_lines, 1)
					if comp_is_scoped && adj_line > ram_lines {
						adj_line = ram_lines
					}
				}
				if !d.is_warning {
					hard_err_count += 1
				} else {
					warn_count += 1
				}
				msg_out := d.message
				if len(immut_b) > 0 && (is_target_file || _norm_path_key(df, context.temp_allocator) == _norm_path_key(display_file, context.temp_allocator)) && strings.contains(d.message, "Cannot assign") {
					for ib in immut_b {
						if ib.line == adj_line {
							msg_out = ib.message
							break
						}
					}
				}
				append(&final_diags, Studio_Diagnostic{
					file       = df,
					line       = adj_line,
					column     = d.column,
					end_column = d.end_column,
					is_warning = d.is_warning,
					message    = msg_out,
				})
			}
			_merge_diagnostics_no_dup_line(&final_diags, hazards_b, context.temp_allocator)
			if len(legacy_b) > 0 {
				_merge_diagnostics_no_dup_line(&final_diags, legacy_b, context.temp_allocator)
			}
			if !comp_is_scoped && file_abs != "" {
				if pkg_b := lint_odin_package_for_file(ram_code, file_abs, context.temp_allocator); len(pkg_b) > 0 {
					_merge_diagnostics_no_dup_line(&final_diags, pkg_b, context.temp_allocator)
				}
			}
			_refine_diag_end_columns(final_diags[:], display_file, ram_code)

			sync.mutex_lock(&_chk.mu)
			if _chk.req_revision == cur_rev {
				_clear_pub_diags_locked()
				_clear_stage_b_diags_locked()
				prev_a := context.allocator
				context.allocator = runtime.default_allocator()
				_chk.pub_stage_b_file = strings.clone(display_file)
				for d in final_diags {
					append(&_chk.pub_diags, Studio_Diagnostic{
						file       = strings.clone(d.file),
						line       = d.line,
						column     = d.column,
						end_column = d.end_column,
						is_warning = d.is_warning,
						is_stale   = false,
						message    = strings.clone(d.message),
					})
					append(&_chk.pub_stage_b_diags, Studio_Diagnostic{
						file       = strings.clone(d.file),
						line       = d.line,
						column     = d.column,
						end_column = d.end_column,
						is_warning = d.is_warning,
						is_stale   = false,
						message    = strings.clone(d.message),
					})
				}
				_chk.pub_compiler_ms = comp_ms
				if hard_err_count > 0 || (comp_exit != 0 && !(synthetic_header_lines > 0 && warn_count == 0 && len(final_diags) == 0)) {
					_chk.pub_stage = .Compiler_Error
					_set_pub_summary_locked(fmt.tprintf("%d Typecheck Error(s) (%.0f ms)", max(hard_err_count, 1), comp_ms))
				} else if warn_count > 0 || len(final_diags) > 0 {
					_chk.pub_stage = .Compiler_OK
					_set_pub_summary_locked(fmt.tprintf("%d Warning(s) — Idle (%.0f ms)", len(final_diags), comp_ms))
				} else {
					_chk.pub_stage = .Compiler_OK
					_set_pub_summary_locked(fmt.tprintf("Typecheck OK — Idle (%.0f ms)", comp_ms))
				}
				context.allocator = prev_a
			}
			sync.mutex_unlock(&_chk.mu)
			free_all(context.temp_allocator)
			continue
		}

		sync.mutex_unlock(&_chk.mu)
	}
}

@(private = "file")
_req_file_valid_for_stage_b :: proc(file_abs, code: string) -> bool {
	if is_odin_stdlib_path(file_abs) || odin_source_has_build_ignore(code) do return false
	if _is_bodin_ram_source(file_abs, code) do return true
	if file_abs != "" && strings.has_suffix(strings.to_lower(file_abs, context.temp_allocator), ".odin") {
		return true
	}
	return false
}

ensure_checker_started :: proc() {
	sync.mutex_lock(&_chk.mu)
	defer sync.mutex_unlock(&_chk.mu)
	if _chk.started do return
	// Sweep stale temp diagnostics from previous crashed sessions for this repo.
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	builds_d, _ := filepath.join({repo_root, "builds"}, context.temp_allocator)
	if dh, derr := os.open(builds_d); derr == nil {
		if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.type == .Regular && strings.has_prefix(e.name, "_studio_check_") &&
				   (strings.has_suffix(e.name, ".tmp") || strings.has_suffix(e.name, ".cbor")) {
					full, _ := filepath.join({builds_d, e.name}, context.temp_allocator)
					_ = os.remove(full)
				}
			}
		}
		os.close(dh)
	}
	ov_d, _ := filepath.join({builds_d, "_studio_check_env", "ov_tmp"}, context.temp_allocator)
	if dh2, derr2 := os.open(ov_d); derr2 == nil {
		if entries, rerr := os.read_dir(dh2, -1, context.temp_allocator); rerr == nil {
			for e in entries {
				if e.type == .Regular && strings.has_prefix(e.name, "_studio_ov_") {
					full, _ := filepath.join({ov_d, e.name}, context.temp_allocator)
					_ = os.remove(full)
				}
			}
		}
		os.close(dh2)
	}
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	intel.semantics_store_init(&_chk.semantics, runtime.default_allocator())
	_chk.started        = true
	_chk.stop_requested = false
	t := thread.create(_worker_proc)
	if t != nil {
		thread.start(t)
		_chk.worker_thread = t
	}
}

shutdown_checker :: proc() {
	sync.mutex_lock(&_chk.mu)
	if !_chk.started {
		sync.mutex_unlock(&_chk.mu)
		return
	}
	_chk.stop_requested = true
	th := _chk.worker_thread
	sync.cond_broadcast(&_chk.cv)
	sync.mutex_unlock(&_chk.mu)

	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}

	repo_root := engine.engine_root(context.temp_allocator)
	if repo_root == "" {
		repo_root = engine.resolve_repo_root(context.temp_allocator)
	}
	_unlink_checker_env_junctions(repo_root)

	sync.mutex_lock(&_chk.mu)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	intel.semantics_store_destroy(&_chk.semantics)
	_clear_pub_diags_locked()
	delete(_chk.pub_diags)
	_clear_stage_b_diags_locked()
	delete(_chk.pub_stage_b_diags)
	_clear_req_overlays_locked()
	delete(_chk.req_overlays)
	if _chk.linked_proj_slug != "" do delete(_chk.linked_proj_slug)
	if _chk.req_code         != "" do delete(_chk.req_code)
	if _chk.req_pkg_dir      != "" do delete(_chk.req_pkg_dir)
	if _chk.req_file_abs     != "" do delete(_chk.req_file_abs)
	if _chk.req_file_filter  != "" do delete(_chk.req_file_filter)
	if _chk.pub_stage_b_file != "" do delete(_chk.pub_stage_b_file)
	if _chk.pub_summary      != "" do delete(_chk.pub_summary)
	_chk.started           = false
	_chk.stop_requested    = false
	_chk.worker_thread     = nil
	_chk.req_revision      = 0
	_chk.req_code          = ""
	_chk.req_pkg_dir       = ""
	_chk.req_file_abs      = ""
	_chk.req_file_filter   = ""
	_chk.req_is_scoped     = false
	_chk.req_force_stage_b = false
	_chk.req_edit_tick     = {}
	_chk.req_overlays      = nil
	_chk.linked_proj_slug  = ""
	_chk.pub_stage         = .Idle
	_chk.pub_revision      = 0
	_chk.pub_syntax_ms     = 0
	_chk.pub_compiler_ms   = 0
	_chk.pub_diags         = nil
	_chk.pub_stage_b_diags = nil
	_chk.pub_stage_b_file  = ""
	_chk.pub_summary       = ""
	context.allocator = prev_alloc
	sync.mutex_unlock(&_chk.mu)
}

// Submits updated source code from the UI thread without blocking (`< 0.01 ms`).
submit_async_check :: proc(code: string, is_scoped_body: bool, pkg_dir: string = "", force_compiler_now: bool = false, file_abs: string = "") {
	ensure_checker_started()
	norm_in := file_abs != "" ? _norm_path(file_abs, context.temp_allocator) : ""
	sync.mutex_lock(&_chk.mu)
	defer sync.mutex_unlock(&_chk.mu)

	// Skip identical re-submissions from 60-FPS UI polls so the background checker
	// stays Idle unless code, package dir, file path, or scope actually changed (or F7/Play forced a check).
	if !force_compiler_now && _chk.req_revision > 0 && _chk.req_code == code && _chk.req_pkg_dir == pkg_dir && _norm_path_key(_chk.req_file_abs, context.temp_allocator) == _norm_path_key(norm_in, context.temp_allocator) && _chk.req_is_scoped == is_scoped_body {
		return
	}

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	file_changed := is_scoped_body != _chk.req_is_scoped || _norm_path_key(norm_in, context.temp_allocator) != _norm_path_key(_chk.req_file_abs, context.temp_allocator)
	if file_changed {
		_clear_pub_diags_locked()
		_clear_stage_b_diags_locked()
	} else {
		for &d in _chk.pub_diags {
			d.is_stale = true
		}
	}
	if _chk.req_code     != "" do delete(_chk.req_code)
	if _chk.req_pkg_dir  != "" do delete(_chk.req_pkg_dir)
	if _chk.req_file_abs != "" do delete(_chk.req_file_abs)
	_chk.req_code          = strings.clone(code)
	_chk.req_pkg_dir       = pkg_dir != "" ? strings.clone(pkg_dir) : ""
	_chk.req_file_abs      = norm_in != "" ? strings.clone(norm_in) : ""
	_chk.req_is_scoped     = is_scoped_body
	_chk.req_force_stage_b = _chk.req_force_stage_b || force_compiler_now
	_chk.req_revision     += 1
	_chk.req_edit_tick     = time.tick_now()
	_chk.pub_stage         = .Pending_Syntax
	_set_pub_summary_locked("Typing... (checking after idle)")
	sync.cond_signal(&_chk.cv)
}

// Reads a temp-allocated snapshot of the latest async check diagnostics for rendering.
read_checker_snapshot :: proc(allocator := context.temp_allocator) -> Checker_Snapshot {
	if !_chk.started {
		return Checker_Snapshot{stage = .Idle, summary_label = "Ready"}
	}
	sync.mutex_lock(&_chk.mu)
	defer sync.mutex_unlock(&_chk.mu)

	if _chk.pub_stage == .Pending_Syntax {
		stale_out := make([]Studio_Diagnostic, len(_chk.pub_diags), allocator)
		for d, i in _chk.pub_diags {
			stale_out[i] = Studio_Diagnostic{
				file       = strings.clone(d.file, allocator),
				line       = d.line,
				column     = d.column,
				end_column = d.end_column,
				is_warning = d.is_warning,
				is_stale   = true,
				message    = strings.clone(d.message, allocator),
			}
		}
		return Checker_Snapshot{
			stage         = .Pending_Syntax,
			revision      = _chk.pub_revision,
			syntax_ms     = _chk.pub_syntax_ms,
			compiler_ms   = _chk.pub_compiler_ms,
			diagnostics   = stale_out,
			summary_label = strings.clone("Typing... (waiting to check)", allocator),
			checked_file  = _chk.req_file_abs != "" ? strings.clone(_chk.req_file_abs, allocator) : "",
		}
	}

	diags_out := make([]Studio_Diagnostic, len(_chk.pub_diags), allocator)
	for d, i in _chk.pub_diags {
		diags_out[i] = Studio_Diagnostic{
			file       = strings.clone(d.file, allocator),
			line       = d.line,
			column     = d.column,
			end_column = d.end_column,
			is_warning = d.is_warning,
			is_stale   = d.is_stale,
			message    = strings.clone(d.message, allocator),
		}
	}
	return Checker_Snapshot{
		stage         = _chk.pub_stage,
		revision      = _chk.pub_revision,
		syntax_ms     = _chk.pub_syntax_ms,
		compiler_ms   = _chk.pub_compiler_ms,
		diagnostics   = diags_out,
		summary_label = strings.clone(_chk.pub_summary != "" ? _chk.pub_summary : "Ready", allocator),
		checked_file  = _chk.req_file_abs != "" ? strings.clone(_chk.req_file_abs, allocator) : "",
	}
}
