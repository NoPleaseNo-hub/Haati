package code_studio

// Import Hygiene, Unused-Import Detection (`-vet-unused` Guardian), Organize Imports,
// and "Promote Procedure to Project Library" Refactoring (Phase 3).
//
// All routines are 100% pure, lexical/AST-accurate, comment/raw-string-safe,
// newline-preserving (LF/CRLF), and headless-testable without ImGui.

import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:slice"
import "core:strings"
import engine "haati:engine"

Promote_Proc_Result :: struct {
	updated_source:  string,
	updated_lib:     string,
	lib_alias:       string,
	rewritten_calls: int,
	moved_imports:   int,
	err_msg:         string,
	ok:              bool,
}

@(private = "file")
_Parsed_Import_Line :: struct {
	line_1based:    int,
	line_start:     int,
	line_end:       int, // includes trailing `\r\n` or `\n` if present
	raw_line:       string,
	explicit_alias: string,
	bound_alias:    string,
	import_path:    string,
	has_require:    bool,
	is_blank:       bool,
	is_using:       bool,
}

@(private = "file")
_ih_is_ident_char :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

@(private = "file")
_ih_detect_eol :: proc(src: string) -> string {
	if strings.contains(src, "\r\n") do return "\r\n"
	return "\n"
}

@(private = "file")
_ih_attr_elem_key :: proc(raw_elem: string) -> string {
	s := strings.trim_space(raw_elem)
	if s == "" do return ""
	end := 0
	for end < len(s) && _ih_is_ident_char(s[end]) do end += 1
	return s[:end]
}

// Splits top-level comma-separated elements inside `@( ... )` (respecting quotes/nested parens/comments)
// and returns true if any attribute key matches `want_key`.
@(private = "file")
_ih_attr_body_has_key :: proc(body, want_key: string) -> bool {
	n := len(body)
	i := 0
	depth := 0
	in_str: u8 = 0
	elem_start := 0
	for i <= n {
		at_end := i == n
		ch: u8 = at_end ? ',' : body[i]
		if !at_end {
			if in_str != 0 {
				if ch == '\\' && i + 1 < n {
					i += 2
					continue
				}
				if ch == in_str do in_str = 0
				i += 1
				continue
			}
			if ch == '"' || ch == '\'' || ch == '`' {
				in_str = ch
				i += 1
				continue
			}
			if ch == '(' || ch == '[' || ch == '{' {
				depth += 1
				i += 1
				continue
			}
			if ch == ')' || ch == ']' || ch == '}' {
				if depth > 0 do depth -= 1
				i += 1
				continue
			}
		}
		if at_end || (ch == ',' && depth == 0) {
			if _ih_attr_elem_key(body[elem_start:i]) == want_key {
				return true
			}
			elem_start = i + 1
		}
		i += 1
	}
	return false
}

@(private = "file")
_ih_parse_import_line_detailed :: proc(clean_ln: string) -> (
	explicit_alias: string,
	imp_path:       string,
	has_require:    bool,
	is_using:       bool,
	ok:             bool,
) {
	work := strings.trim_space(clean_ln)
	for strings.has_prefix(work, "@(") {
		depth := 0
		end_i := -1
		in_str: u8 = 0
		for i := 1; i < len(work); i += 1 {
			c := work[i]
			if in_str != 0 {
				if c == '\\' && i + 1 < len(work) {
					i += 1
					continue
				}
				if c == in_str do in_str = 0
				continue
			}
			if c == '"' || c == '\'' {
				in_str = c
			} else if c == '(' {
				depth += 1
			} else if c == ')' {
				depth -= 1
				if depth == 0 {
					end_i = i
					break
				}
			}
		}
		if end_i < 0 do break
		attr_body := work[2:end_i]
		if _ih_attr_body_has_key(attr_body, "require") {
			has_require = true
		}
		work = strings.trim_left_space(work[end_i + 1:])
	}
	if strings.has_prefix(work, "using ") || strings.has_prefix(work, "using\t") {
		is_using = true
		work = strings.trim_left_space(work[len("using"):])
	}
	if !(strings.has_prefix(work, "import ") || strings.has_prefix(work, "import\t")) {
		return "", "", false, false, false
	}
	rest := strings.trim_left_space(work[len("import"):])
	q1 := strings.index_byte(rest, '"')
	if q1 < 0 do return "", "", false, false, false
	q2_rel := strings.index_byte(rest[q1 + 1:], '"')
	if q2_rel < 0 do return "", "", false, false, false
	q2 := q1 + 1 + q2_rel
	imp := rest[q1 + 1 : q2]
	if imp == "" do return "", "", false, false, false
	// Reject trailing code on same line (e.g. `import "a"; foo()`) so we never eat extra statements!
	after_q := strings.trim_space(rest[q2 + 1:])
	if after_q != "" do return "", "", false, false, false
	al := strings.trim_space(rest[:q1])
	for i in 0 ..< len(al) {
		if !_ih_is_ident_char(al[i]) do return "", "", false, false, false
	}
	return al, imp, has_require, is_using, true
}

@(private = "file")
_ih_count_braces_in_clean_line :: proc(clean_ln: string) -> int {
	delta := 0
	in_str: u8 = 0
	i := 0
	for i < len(clean_ln) {
		c := clean_ln[i]
		if in_str != 0 {
			if c == '\\' && i + 1 < len(clean_ln) {
				i += 2
				continue
			}
			if c == in_str do in_str = 0
			i += 1
			continue
		}
		if c == '"' || c == '\'' {
			in_str = c
		} else if c == '{' {
			delta += 1
		} else if c == '}' {
			delta -= 1
		}
		i += 1
	}
	return delta
}

// Consumes one or more `@(...)` prefix groups on `clean_ln` (supporting single-line and
// opening of multi-line `@(\n\trequire,\n)` blocks).
@(private = "file")
_ih_scan_attr_line_fragment :: proc(
	clean_ln:    string,
	in_depth:    int,
) -> (
	out_depth:   int,
	saw_attr:    bool,
	has_require: bool,
	remainder:   string,
) {
	work := strings.trim_space(clean_ln)
	depth := in_depth
	if depth > 0 {
		saw_attr = true
		in_str: u8 = 0
		body_start := 0
		for i := 0; i < len(work); i += 1 {
			c := work[i]
			if in_str != 0 {
				if c == '\\' && i + 1 < len(work) {
					i += 1
					continue
				}
				if c == in_str do in_str = 0
				continue
			}
			if c == '"' || c == '\'' {
				in_str = c
			} else if c == '(' {
				depth += 1
			} else if c == ')' {
				depth -= 1
				if depth == 0 {
					if _ih_attr_body_has_key(work[body_start:i], "require") {
						has_require = true
					}
					work = strings.trim_left_space(work[i + 1:])
					break
				}
			}
		}
		if depth > 0 {
			if _ih_attr_body_has_key(work[body_start:], "require") {
				has_require = true
			}
			return depth, true, has_require, ""
		}
	}

	for strings.has_prefix(work, "@(") {
		saw_attr = true
		d := 0
		end_i := -1
		in_str: u8 = 0
		for i := 1; i < len(work); i += 1 {
			c := work[i]
			if in_str != 0 {
				if c == '\\' && i + 1 < len(work) {
					i += 1
					continue
				}
				if c == in_str do in_str = 0
				continue
			}
			if c == '"' || c == '\'' {
				in_str = c
			} else if c == '(' {
				d += 1
			} else if c == ')' {
				d -= 1
				if d == 0 {
					end_i = i
					break
				}
			}
		}
		if end_i < 0 {
			if _ih_attr_body_has_key(work[2:], "require") {
				has_require = true
			}
			return d, true, has_require, ""
		}
		if _ih_attr_body_has_key(work[2:end_i], "require") {
			has_require = true
		}
		work = strings.trim_left_space(work[end_i + 1:])
	}
	return 0, saw_attr, has_require, work
}

// Collects all top-level (`brace_depth == 0`) Odin `import` declarations in `src`,
// properly skipping `//`, nested `/* ... */`, `"..."`, `'...'`, `` `...` ``, and
// conditional `when ... { import ... }` nested blocks, AND keeping preceding single-line
// or multi-line `@(require)` / `@(...)` attributes attached to their `import` statement!
@(private = "file")
_ih_collect_top_level_imports :: proc(src: string, alloc: mem.Allocator) -> []_Parsed_Import_Line {
	out := make([dynamic]_Parsed_Import_Line, 0, 8, alloc)
	in_block_comment := 0
	in_raw_string    := false
	brace_depth      := 0
	clean_buf: [1024]u8
	line_no := 0
	pos := 0

	pending_attr_start := -1
	pending_attr_req   := false
	pending_attr_depth := 0

	for pos < len(src) {
		line_no += 1
		nl := strings.index_byte(src[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(src)
		raw := strings.trim_suffix(strings.trim_suffix(src[pos:end], "\n"), "\r")

		ln := _strip_odin_line_comments_and_raw_strings(raw, &in_block_comment, &in_raw_string, clean_buf[:])
		tr_ln := strings.trim_space(ln)
		if brace_depth == 0 {
			if tr_ln != "" {
				next_depth, saw_attr, frag_req, rem := _ih_scan_attr_line_fragment(tr_ln, pending_attr_depth)
				if saw_attr && pending_attr_start < 0 {
					pending_attr_start = pos
				}
				if frag_req {
					pending_attr_req = true
				}
				pending_attr_depth = next_depth

				if pending_attr_depth > 0 {
					// Still inside a multi-line `@(\n...\n)` block
				} else if saw_attr && rem == "" {
					// Standalone attribute line(s) right above the next top-level declaration
				} else {
					check_ln := saw_attr ? rem : tr_ln
					if ex_al, imp, has_req, is_u, ok := _ih_parse_import_line_detailed(check_ln); ok {
						start_off := pending_attr_start >= 0 ? pending_attr_start : pos
						raw_block := strings.trim_suffix(strings.trim_suffix(src[start_off:end], "\n"), "\r")
						bound := ex_al != "" ? ex_al : _default_alias_for_import_path(imp)
						append(&out, _Parsed_Import_Line{
							line_1based    = line_no,
							line_start     = start_off,
							line_end       = end,
							raw_line       = raw_block,
							explicit_alias = ex_al != "" ? strings.clone(ex_al, alloc) : "",
							bound_alias    = strings.clone(bound, alloc),
							import_path    = strings.clone(imp, alloc),
							has_require    = has_req || pending_attr_req,
							is_blank       = ex_al == "_",
							is_using       = is_u,
						})
					}
					pending_attr_start = -1
					pending_attr_req   = false
					pending_attr_depth = 0
				}
			}
		} else {
			pending_attr_start = -1
			pending_attr_req   = false
			pending_attr_depth = 0
		}
		brace_depth = max(brace_depth + _ih_count_braces_in_clean_line(ln), 0)
		pos = end
	}
	return out[:]
}

// Verifies that `alias` at `[i:end_i]` in `src` is a genuine `using <alias>` (or
// `using a, <alias>`) statement rather than a struct field/local/param declaration like
// `using time: Base_Timer` or `using time := Base_Timer{}` or `using time, other: T`.
@(private = "file")
_ih_is_genuine_using_pkg_stmt :: proc(src: string, i, end_i: int) -> bool {
	n := len(src)
	ls := i
	for ls > 0 && src[ls - 1] != '\n' && src[ls - 1] != ';' && src[ls - 1] != '{' do ls -= 1
	stmt_pre := strings.trim_space(src[ls:i])
	if stmt_pre != "using" {
		if !(strings.has_prefix(stmt_pre, "using ") || strings.has_prefix(stmt_pre, "using\t")) {
			return false
		}
		// Everything between `using` and `alias` must be only prior comma-separated targets
		// (never `:`, `=`, `(`, `[` — e.g. `proc(using time: ^T)` or `x := ...`)
		mid := strings.trim_space(stmt_pre[len("using"):])
		if mid != "" && !strings.has_suffix(mid, ",") do return false
		for j in 0 ..< len(mid) {
			c := mid[j]
			if !(_ih_is_ident_char(c) || c == '.' || c == ',' || c == ' ' || c == '\t') {
				return false
			}
		}
	}

	// Inspect what immediately follows `alias`
	k := end_i
	for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
	if k >= n || src[k] == '\n' || src[k] == '\r' || src[k] == ';' || src[k] == '}' {
		return true
	}
	if src[k] == '/' && k + 1 < n && (src[k + 1] == '/' || src[k + 1] == '*') {
		return true
	}
	// Reject `using time: Base_Timer` / `using time := Base_Timer{}` immediately!
	if src[k] == ':' || src[k] == '=' {
		return false
	}
	// Allow `using time, other` ONLY if the rest of the statement has NO `:` (which would make it
	// a multi-name field/var declaration like `using time, other: Base_Timer`!)
	if src[k] == ',' {
		p := k + 1
		in_str: u8 = 0
		pdepth := 0
		for p < n {
			c := src[p]
			if in_str != 0 {
				if c == '\\' && p + 1 < n { p += 2; continue }
				if c == in_str do in_str = 0
				p += 1
				continue
			}
			if c == '"' || c == '\'' || c == '`' {
				in_str = c
				p += 1
				continue
			}
			if c == '\n' || c == '\r' || c == ';' || c == '}' {
				break
			}
			if c == '/' && p + 1 < n && (src[p + 1] == '/' || src[p + 1] == '*') {
				break
			}
			if c == '(' || c == '[' || c == '{' {
				pdepth += 1
			} else if c == ')' || c == ']' {
				if pdepth > 0 do pdepth -= 1
			} else if (c == ':' || c == '=') && pdepth == 0 {
				return false
			}
			p += 1
		}
		return true
	}
	return false
}

// Scans non-import Odin code for genuine package-alias references:
//   - `<alias>.` (not preceded by `.`, so `obj.<alias>` field accesses are ignored)
//   - `using <alias>` / `using a, <alias>` (strictly excluding `using <alias>: T` / `:=`)
// Properly skips `//`, nested `/* ... */`, `"..."`, `'...'`, `` `...` ``, and top-level import lines.
@(private = "file")
_ih_is_import_alias_used_in_code :: proc(
	src:         string,
	alias:       string,
	skip_ranges: []_Parsed_Import_Line,
) -> bool {
	if alias == "" || src == "" do return false
	n := len(src)
	in_block_comment := 0
	in_raw_string    := false
	i := 0
	skip_idx := 0

	for i < n {
		// Jump past any top-level import line range
		for skip_idx < len(skip_ranges) && i >= skip_ranges[skip_idx].line_end {
			skip_idx += 1
		}
		if skip_idx < len(skip_ranges) && i >= skip_ranges[skip_idx].line_start && i < skip_ranges[skip_idx].line_end {
			i = skip_ranges[skip_idx].line_end
			continue
		}

		ch := src[i]
		if in_raw_string {
			if ch == '`' do in_raw_string = false
			i += 1
			continue
		}
		if in_block_comment > 0 {
			if ch == '/' && i + 1 < n && src[i + 1] == '*' {
				in_block_comment += 1
				i += 2
			} else if ch == '*' && i + 1 < n && src[i + 1] == '/' {
				in_block_comment -= 1
				i += 2
			} else {
				i += 1
			}
			continue
		}
		if ch == '`' {
			in_raw_string = true
			i += 1
			continue
		}
		if ch == '/' && i + 1 < n && src[i + 1] == '/' {
			i += 2
			for i < n && src[i] != '\n' do i += 1
			continue
		}
		if ch == '/' && i + 1 < n && src[i + 1] == '*' {
			in_block_comment += 1
			i += 2
			continue
		}
		if ch == '"' || ch == '\'' {
			q := ch
			i += 1
			for i < n {
				c := src[i]
				if c == '\n' do break // unclosed string/rune literal must never swallow the rest of the file
				i += 1
				if c == '\\' && i < n && src[i] != '\n' {
					i += 1
					continue
				}
				if c == q do break
			}
			continue
		}

		if i + len(alias) <= n && src[i : i + len(alias)] == alias {
			prev_ok := i == 0 || (!_ih_is_ident_char(src[i - 1]) && src[i - 1] != '.')
			end_i := i + len(alias)
			next_ok := end_i == n || !_ih_is_ident_char(src[end_i])
			if prev_ok && next_ok {
				// 1. Qualified usage: `<alias>.<member>`
				k := end_i
				for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
				if k < n && src[k] == '.' {
					return true
				}
				// 2. Genuine `using <alias>` or `using foo, <alias>` (NOT `using alias: T` or `:=`)
				if _ih_is_genuine_using_pkg_stmt(src, i, end_i) {
					return true
				}
			}
		}
		i += 1
	}
	return false
}

// Single-pass O(N) scan collecting all package aliases genuinely referenced in non-import code
// via `<alias>.` (excluding `obj.<alias>`) or `using <alias>` (excluding `using alias: T` / `:=`).
@(private = "file")
_ih_collect_used_import_aliases :: proc(
	src:         string,
	imps:        []_Parsed_Import_Line,
	allocator := context.temp_allocator,
) -> map[string]bool {
	used := make(map[string]bool, len(imps), allocator)
	if src == "" || len(imps) == 0 do return used

	candidates := make(map[string]bool, len(imps), context.temp_allocator)
	for imp in imps {
		if !imp.has_require && !imp.is_blank && !imp.is_using && imp.bound_alias != "" {
			candidates[imp.bound_alias] = true
		}
	}
	if len(candidates) == 0 do return used

	n := len(src)
	in_block_comment := 0
	in_raw_string    := false
	i := 0
	skip_idx := 0

	for i < n {
		for skip_idx < len(imps) && i >= imps[skip_idx].line_end {
			skip_idx += 1
		}
		if skip_idx < len(imps) && i >= imps[skip_idx].line_start && i < imps[skip_idx].line_end {
			i = imps[skip_idx].line_end
			continue
		}
		if in_raw_string {
			if src[i] == '`' do in_raw_string = false
			i += 1
			continue
		}
		if in_block_comment > 0 {
			if src[i] == '/' && i + 1 < n && src[i + 1] == '*' {
				in_block_comment += 1
				i += 2
				continue
			}
			if src[i] == '*' && i + 1 < n && src[i + 1] == '/' {
				in_block_comment -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if src[i] == '/' && i + 1 < n {
			if src[i + 1] == '/' {
				for i < n && src[i] != '\n' do i += 1
				continue
			}
			if src[i + 1] == '*' {
				in_block_comment = 1
				i += 2
				continue
			}
		}
		if src[i] == '`' {
			in_raw_string = true
			i += 1
			continue
		}
		if src[i] == '"' || src[i] == '\'' {
			q := src[i]
			i += 1
			for i < n && src[i] != '\n' {
				c := src[i]
				i += 1
				if c == '\\' && i < n && src[i] != '\n' {
					i += 1
					continue
				}
				if c == q do break
			}
			continue
		}

		ch := src[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			start_i := i
			i += 1
			for i < n && _ih_is_ident_char(src[i]) do i += 1
			tok := src[start_i:i]
			if tok in candidates && !(tok in used) {
				prev_ok := start_i == 0 || src[start_i - 1] != '.'
				if prev_ok {
					k := i
					for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
					if (k < n && src[k] == '.') || _ih_is_genuine_using_pkg_stmt(src, start_i, i) {
						used[tok] = true
						if len(used) == len(candidates) do return used
					}
				}
			}
			continue
		}
		i += 1
	}
	return used
}

// Lexically finds all unused top-level imports in `src` (respecting single/multi-line `@(require)`,
// `import _`, `using import`, Odin's path-leaf default alias rule, and ignoring comments/strings/raw-strings).
find_unused_imports_in_odin_source :: proc(
	src:       string,
	allocator := context.temp_allocator,
) -> []Unused_Import_Info {
	imps := _ih_collect_top_level_imports(src, context.temp_allocator)
	if len(imps) == 0 do return nil

	used := _ih_collect_used_import_aliases(src, imps, context.temp_allocator)
	out := make([dynamic]Unused_Import_Info, 0, len(imps), allocator)
	for imp in imps {
		if imp.has_require || imp.is_blank || imp.is_using do continue
		if !(imp.bound_alias in used) {
			append(&out, Unused_Import_Info{
				line        = imp.line_1based,
				alias       = strings.clone(imp.bound_alias, allocator),
				import_path = strings.clone(imp.import_path, allocator),
			})
		}
	}
	return out[:]
}

@(private = "file")
_ih_import_group_rank :: proc(imp_path: string) -> int {
	if strings.has_prefix(imp_path, "base:") ||
	   strings.has_prefix(imp_path, "core:") ||
	   strings.has_prefix(imp_path, "vendor:") {
		return 0 // Odin stdlib / base / vendor
	}
	if strings.has_prefix(imp_path, "haati:") {
		return 1 // Haati Engine & Plugins
	}
	if strings.has_prefix(imp_path, "project:") {
		return 2 // Active Project & Libraries
	}
	return 3 // Relative / other
}

@(private = "file")
_ih_import_sort_key_less :: proc(a, b: _Parsed_Import_Line) -> bool {
	ga := _ih_import_group_rank(a.import_path)
	gb := _ih_import_group_rank(b.import_path)
	if ga != gb do return ga < gb
	// Inside Haati group, put `haati:engine/hot_api` first
	if ga == 1 {
		a_hot := a.import_path == "haati:engine/hot_api"
		b_hot := b.import_path == "haati:engine/hot_api"
		if a_hot != b_hot do return a_hot
	}
	// Inside Project group, put project libraries first
	if ga == 2 {
		a_lib := engine.proc_catalog_is_project_library(a.import_path)
		b_lib := engine.proc_catalog_is_project_library(b.import_path)
		if a_lib != b_lib do return a_lib
	}
	if a.import_path != b.import_path do return a.import_path < b.import_path
	return a.bound_alias < b.bound_alias
}

// Removes unused & duplicate top-level imports (when `remove_unused == true`) and sorts kept
// imports into canonical Odin groups (Odin Stdlib -> Haati Engine -> Project), preserving
// single-line and multi-line `@(require)`, `import _`, `using import`, trailing inline comments,
// and LF/CRLF line endings. Strictly idempotent: calling twice yields `changed == false`.
organize_odin_imports :: proc(
	src:           string,
	remove_unused: bool = true,
	allocator := context.temp_allocator,
) -> (updated: string, removed_count: int, changed: bool) {
	imps := _ih_collect_top_level_imports(src, context.temp_allocator)
	if len(imps) == 0 {
		return strings.clone(src, allocator), 0, false
	}

	eol := _ih_detect_eol(src)

	// 1. Filter unused & deduplicate identical `(import_path, bound_alias)` pairs (single O(N) pass!)
	used_aliases := remove_unused ? _ih_collect_used_import_aliases(src, imps, context.temp_allocator) : nil
	kept := make([dynamic]_Parsed_Import_Line, 0, len(imps), context.temp_allocator)
	seen := make(map[string]bool, len(imps), context.temp_allocator)
	for imp in imps {
		if remove_unused && !imp.has_require && !imp.is_blank && !imp.is_using {
			if !(imp.bound_alias in used_aliases) {
				removed_count += 1
				continue
			}
		}
		dedup_key := fmt.tprintf("%s|%s|%v", imp.import_path, imp.bound_alias, imp.is_using)
		if seen[dedup_key] {
			removed_count += 1
			continue
		}
		seen[dedup_key] = true
		append(&kept, imp)
	}

	slice.sort_by(kept[:], _ih_import_sort_key_less)

	// 2. Strip all old top-level import lines (including attached `@(require)` blocks!) from `src`
	stripped := strings.builder_make(0, len(src), context.temp_allocator)
	cursor := 0
	for imp in imps {
		if imp.line_start > cursor {
			strings.write_string(&stripped, src[cursor:imp.line_start])
		}
		cursor = imp.line_end
	}
	if cursor < len(src) {
		strings.write_string(&stripped, src[cursor:])
	}
	body_no_imps := strings.to_string(stripped)

	// 3. Find insertion anchor right after `package <name>` line (skipping leading comments/raw strings)
	after_pkg := -1
	in_bc := 0
	in_rs := false
	cbuf: [512]u8
	pos := 0
	for pos < len(body_no_imps) {
		nl := strings.index_byte(body_no_imps[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(body_no_imps)
		raw := strings.trim_suffix(strings.trim_suffix(body_no_imps[pos:end], "\n"), "\r")
		ln := strings.trim_space(_strip_odin_line_comments_and_raw_strings(raw, &in_bc, &in_rs, cbuf[:]))
		if strings.has_prefix(ln, "package ") || strings.has_prefix(ln, "package\t") {
			after_pkg = end
			break
		}
		pos = end
	}

	anchor := after_pkg >= 0 ? after_pkg : 0
	head := body_no_imps[:anchor]
	tail := body_no_imps[anchor:]

	// Trim leading blank lines in `tail` so re-inserting the organized block never accumulates extra blanks
	for {
		if strings.has_prefix(tail, "\r\n") {
			tail = tail[2:]
		} else if strings.has_prefix(tail, "\n") {
			tail = tail[1:]
		} else {
			break
		}
	}

	out_b := strings.builder_make(0, len(src) + 32, context.temp_allocator)
	strings.write_string(&out_b, head)
	if len(head) > 0 && !strings.has_suffix(head, "\n") && (len(kept) > 0 || len(tail) > 0) {
		strings.write_string(&out_b, eol)
	}

	if len(kept) > 0 {
		if len(head) > 0 {
			strings.write_string(&out_b, eol)
		}
		prev_grp := -1
		for imp, idx in kept {
			grp := _ih_import_group_rank(imp.import_path)
			if idx > 0 && grp != prev_grp {
				strings.write_string(&out_b, eol)
			}
			strings.write_string(&out_b, strings.trim_left_space(imp.raw_line))
			strings.write_string(&out_b, eol)
			prev_grp = grp
		}
	}

	if len(tail) > 0 {
		if len(head) > 0 || len(kept) > 0 {
			strings.write_string(&out_b, eol)
		}
		strings.write_string(&out_b, tail)
	}

	final_s := strings.to_string(out_b)
	return strings.clone(final_s, allocator), removed_count, final_s != src
}

// Rewrites unqualified occurrences of `old_ident` -> `replacement` in `src`, strictly
// skipping `//`, nested `/* ... */`, `"..."`, `'...'`, `` `...` ``, `.old_ident` member
// accesses, and `old_ident:` declaration LHS sites. Shared across Quick-Fixes and refactors.
@(private)
_ih_rewrite_unqualified_ident :: proc(
	src:            string,
	old_ident:      string,
	replacement:    string,
	only_before_ch: u8 = 0, // e.g. '.' for package alias rewrite, or 0 for any unqualified ref
	allocator := context.temp_allocator,
) -> (updated: string, count: int) {
	if src == "" || old_ident == "" || old_ident == replacement {
		return strings.clone(src, allocator), 0
	}
	sb := strings.builder_make(0, len(src) + 32, context.temp_allocator)
	n := len(src)
	in_bc := 0
	in_rs := false
	i := 0
	for i < n {
		ch := src[i]
		if in_rs {
			strings.write_byte(&sb, ch)
			if ch == '`' do in_rs = false
			i += 1
			continue
		}
		if in_bc > 0 {
			if ch == '/' && i + 1 < n && src[i + 1] == '*' {
				in_bc += 1
				strings.write_string(&sb, "/*")
				i += 2
			} else if ch == '*' && i + 1 < n && src[i + 1] == '/' {
				in_bc -= 1
				strings.write_string(&sb, "*/")
				i += 2
			} else {
				strings.write_byte(&sb, ch)
				i += 1
			}
			continue
		}
		if ch == '`' {
			in_rs = true
			strings.write_byte(&sb, ch)
			i += 1
			continue
		}
		if ch == '/' && i + 1 < n && src[i + 1] == '/' {
			start := i
			i += 2
			for i < n && src[i] != '\n' do i += 1
			strings.write_string(&sb, src[start:i])
			continue
		}
		if ch == '/' && i + 1 < n && src[i + 1] == '*' {
			in_bc += 1
			strings.write_string(&sb, "/*")
			i += 2
			continue
		}
		if ch == '"' || ch == '\'' {
			q := ch
			start := i
			i += 1
			for i < n {
				c := src[i]
				i += 1
				if c == '\\' && i < n {
					i += 1
					continue
				}
				if c == q do break
			}
			strings.write_string(&sb, src[start:i])
			continue
		}

		if i + len(old_ident) <= n && src[i : i + len(old_ident)] == old_ident {
			prev_ok := i == 0 || (!_ih_is_ident_char(src[i - 1]) && src[i - 1] != '.')
			end_i := i + len(old_ident)
			next_ok := end_i == n || !_ih_is_ident_char(src[end_i])
			if prev_ok && next_ok {
				// Skip `old_ident:` struct field / parameter declarations (e.g. `foo: f32` or `foo := 1`)
				k := end_i
				for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
				is_decl_lhs := k < n && src[k] == ':'
				before_ok := only_before_ch == 0 || (k < n && src[k] == only_before_ch)
				if !is_decl_lhs && before_ok {
					strings.write_string(&sb, replacement)
					count += 1
					i = end_i
					continue
				}
			}
		}
		strings.write_byte(&sb, ch)
		i += 1
	}
	return strings.clone(strings.to_string(sb), allocator), count
}

// Scope-aware AST package-qualifier collector for promoted procedures:
// finds ONLY genuine unshadowed `<alias>.<member>` selector receivers (ignoring
// comments, strings, parameters, named results, and local variables that shadow `alias`).
@(private = "file")
_ih_collect_unshadowed_pkg_alias_spans :: proc(
	decl_src: string,
	alias:    string,
	allocator := context.temp_allocator,
) -> (spans: [dynamic]_IH_Ident_Span, parsed_ok: bool) {
	spans = make([dynamic]_IH_Ident_Span, 0, 8, allocator)
	if decl_src == "" || alias == "" do return spans, true

	// Wrap standalone declaration snippet with a dummy `package` header so Odin's real parser parses it.
	HDR :: "package _haati_promote_tmp\n"
	wrapped := strings.concatenate({HDR, decl_src}, context.temp_allocator)
	hdr_len := len(HDR)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, pok, _ := parse_odin_in_arena(wrapped, "promote_alias.odin", false, &arena)
	if !pok && len(f.decls) == 0 {
		return spans, false
	}

	targets := make(map[string]bool, 4, context.temp_allocator)
	targets[alias] = true
	ctx := _IH_Scope_Walk_Ctx{
		targets                = targets,
		shadow_names           = make([dynamic]string, 0, 16, context.temp_allocator),
		hits                   = make([dynamic]_IH_Ident_Span, 0, 8, context.temp_allocator),
		selector_receiver_only = true,
	}
	vis := ast.Visitor{visit = _ih_scope_visit, data = &ctx}
	for decl in f.decls {
		ast.walk(&vis, decl)
	}
	for h in ctx.hits {
		s := h.start - hdr_len
		e := h.end - hdr_len
		fs := h.field_start - hdr_len
		if s >= 0 && e <= len(decl_src) && fs >= e && fs <= len(decl_src) {
			append(&spans, _IH_Ident_Span{start = s, end = e, field_start = fs, name = h.name})
		}
	}
	return spans, true
}

@(private = "file")
_ih_apply_pkg_alias_spans :: proc(
	src:         string,
	spans:       []_IH_Ident_Span,
	strip_dot:   bool,
	replacement: string,
	allocator := context.temp_allocator,
) -> string {
	if len(spans) == 0 do return strings.clone(src, allocator)
	sorted := make([dynamic]_IH_Ident_Span, len(spans), context.temp_allocator)
	copy(sorted[:], spans)
	slice.sort_by(sorted[:], proc(a, b: _IH_Ident_Span) -> bool { return a.start < b.start })
	sb := strings.builder_make(0, len(src) + 32, context.temp_allocator)
	cur := 0
	for sp in sorted {
		end_off := sp.field_start if strip_dot else sp.end
		if sp.start < cur || end_off > len(src) do continue
		strings.write_string(&sb, src[cur:sp.start])
		if !strip_dot {
			strings.write_string(&sb, replacement)
		}
		cur = end_off
	}
	strings.write_string(&sb, src[cur:])
	return strings.clone(strings.to_string(sb), allocator)
}

// Finds the matching `)` for an `@(` starting at `at_off` in `s`, respecting comments & strings.
@(private = "file")
_ih_find_attr_block_end :: proc(s: string, at_off: int) -> int {
	n := len(s)
	if at_off + 1 >= n || s[at_off] != '@' || s[at_off + 1] != '(' do return -1
	depth := 0
	in_bc := 0
	in_rs := false
	i := at_off + 1
	for i < n {
		c := s[i]
		if in_rs {
			if c == '`' do in_rs = false
			i += 1
			continue
		}
		if in_bc > 0 {
			if c == '/' && i + 1 < n && s[i + 1] == '*' {
				in_bc += 1; i += 2
			} else if c == '*' && i + 1 < n && s[i + 1] == '/' {
				in_bc -= 1; i += 2
			} else {
				i += 1
			}
			continue
		}
		if c == '`' { in_rs = true; i += 1; continue }
		if c == '/' && i + 1 < n && s[i + 1] == '/' {
			i += 2; for i < n && s[i] != '\n' do i += 1; continue
		}
		if c == '/' && i + 1 < n && s[i + 1] == '*' {
			in_bc += 1; i += 2; continue
		}
		if c == '"' || c == '\'' {
			q := c; i += 1
			for i < n {
				ch := s[i]; i += 1
				if ch == '\\' && i < n { i += 1; continue }
				if ch == q do break
			}
			continue
		}
		if c == '(' {
			depth += 1
		} else if c == ')' {
			depth -= 1
			if depth == 0 do return i
		}
		i += 1
	}
	return -1
}

// Checks ONLY leading `@(...)` attribute blocks on `decl_text` for lifecycle/test attributes
// (`event`, `test`, `init`, `fini`) so procedure names like `init_stats` are NEVER falsely refused!
@(private = "file")
_ih_leading_attrs_lifecycle_hook :: proc(decl_text: string) -> (bad_attr: string, is_hook: bool) {
	n := len(decl_text)
	i := 0
	for i < n {
		for i < n && (decl_text[i] == ' ' || decl_text[i] == '\t' || decl_text[i] == '\r' || decl_text[i] == '\n') {
			i += 1
		}
		if i >= n do break
		if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '/' {
			for i < n && decl_text[i] != '\n' do i += 1
			continue
		}
		if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '*' {
			bc := 1
			i += 2
			for i < n && bc > 0 {
				if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '*' { bc += 1; i += 2 }
				else if decl_text[i] == '*' && i + 1 < n && decl_text[i + 1] == '/' { bc -= 1; i += 2 }
				else { i += 1 }
			}
			continue
		}
		if decl_text[i] == '@' && i + 1 < n && decl_text[i + 1] == '(' {
			close_i := _ih_find_attr_block_end(decl_text, i)
			if close_i < 0 do break
			body := decl_text[i + 2 : close_i]
			for hook_k in ([4]string{"event", "test", "init", "fini"}) {
				if _ih_attr_body_has_key(body, hook_k) {
					return decl_text[i : close_i + 1], true
				}
			}
			i = close_i + 1
			continue
		}
		// Reached the actual declaration identifier (e.g. `calc_bonus :: proc...`) — stop!
		break
	}
	return "", false
}

// Strips `private` entries from leading `@(...)` attribute blocks (single-line above,
// inline `@(private = "file") calc_bonus :: proc(...)`, multi-attribute `@(private, require_results)`,
// AND multiline `@(\n\tprivate = "file",\n)`) without ever touching the procedure signature or body!
@(private = "file")
_ih_strip_private_attrs_from_decl :: proc(decl_text: string, alloc: mem.Allocator) -> string {
	sb := strings.builder_make(0, len(decl_text), alloc)
	n := len(decl_text)
	i := 0
	for i < n {
		ws_start := i
		for i < n && (decl_text[i] == ' ' || decl_text[i] == '\t' || decl_text[i] == '\r' || decl_text[i] == '\n') {
			i += 1
		}
		if i >= n {
			strings.write_string(&sb, decl_text[ws_start:n])
			break
		}
		if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '/' {
			for i < n && decl_text[i] != '\n' do i += 1
			if i < n && decl_text[i] == '\n' do i += 1
			strings.write_string(&sb, decl_text[ws_start:i])
			continue
		}
		if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '*' {
			bc := 1
			i += 2
			for i < n && bc > 0 {
				if decl_text[i] == '/' && i + 1 < n && decl_text[i + 1] == '*' { bc += 1; i += 2 }
				else if decl_text[i] == '*' && i + 1 < n && decl_text[i + 1] == '/' { bc -= 1; i += 2 }
				else { i += 1 }
			}
			strings.write_string(&sb, decl_text[ws_start:i])
			continue
		}
		if decl_text[i] == '@' && i + 1 < n && decl_text[i + 1] == '(' {
			close_i := _ih_find_attr_block_end(decl_text, i)
			if close_i < 0 {
				strings.write_string(&sb, decl_text[ws_start:])
				break
			}
			body := decl_text[i + 2 : close_i]
			if !_ih_attr_body_has_key(body, "private") {
				strings.write_string(&sb, decl_text[ws_start : close_i + 1])
				i = close_i + 1
				continue
			}

			// Rebuild `@(...)` keeping only non-`private` elements!
			kept_elems := make([dynamic]string, 0, 4, context.temp_allocator)
			bn := len(body)
			bi := 0
			bdepth := 0
			bin_str: u8 = 0
			es := 0
			for bi <= bn {
				at_e := bi == bn
				c: u8 = at_e ? ',' : body[bi]
				if !at_e {
					if bin_str != 0 {
						if c == '\\' && bi + 1 < bn { bi += 2; continue }
						if c == bin_str do bin_str = 0
						bi += 1
						continue
					}
					if c == '"' || c == '\'' || c == '`' { bin_str = c; bi += 1; continue }
					if c == '(' || c == '[' || c == '{' { bdepth += 1; bi += 1; continue }
					if c == ')' || c == ']' || c == '}' { if bdepth > 0 do bdepth -= 1; bi += 1; continue }
				}
				if at_e || (c == ',' && bdepth == 0) {
					el := strings.trim_space(body[es:bi])
					if el != "" && _ih_attr_elem_key(el) != "private" {
						append(&kept_elems, el)
					}
					es = bi + 1
				}
				bi += 1
			}

			if len(kept_elems) > 0 {
				strings.write_string(&sb, decl_text[ws_start:i])
				strings.write_string(&sb, "@(")
				for ke, ki in kept_elems {
					if ki > 0 do strings.write_string(&sb, ", ")
					strings.write_string(&sb, ke)
				}
				strings.write_byte(&sb, ')')
				i = close_i + 1
			} else {
				// Entire `@(private...)` block dropped:
				// Preserve newlines before this line (in `ws_start..i`) EXCEPT leading horizontal indent on this line!
				last_nl := strings.last_index_byte(decl_text[ws_start:i], '\n')
				if last_nl >= 0 {
					strings.write_string(&sb, decl_text[ws_start : ws_start + last_nl + 1])
				}
				after := close_i + 1
				for after < n && (decl_text[after] == ' ' || decl_text[after] == '\t') {
					after += 1
				}
				// If standalone attribute line (only EOL after `)`), consume the single EOL cleanly;
				// if inline (`@(private = "file") calc_bonus :: proc(...)`), keep the signature intact!
				if after < n && decl_text[after] == '\r' && after + 1 < n && decl_text[after + 1] == '\n' {
					after += 2
				} else if after < n && decl_text[after] == '\n' {
					after += 1
				}
				i = after
			}
			continue
		}

		// Reached the procedure declaration itself — copy the entire remainder verbatim!
		strings.write_string(&sb, decl_text[ws_start:])
		break
	}
	return strings.to_string(sb)
}

// =============================================================================
// SCOPE-AWARE AST REFERENCE FINDER (Powers safe dependency checks & call rewrites)
// =============================================================================

@(private = "file")
_IH_Ident_Span :: struct {
	start:       int,
	end:         int,
	field_start: int,
	name:        string,
}

@(private = "file")
_IH_Scope_Walk_Ctx :: struct {
	targets:                map[string]bool,
	shadow_names:           [dynamic]string,
	hits:                   [dynamic]_IH_Ident_Span,
	in_proc_body:           bool,
	selector_receiver_only: bool,
}

@(private = "file")
_ih_scope_is_shadowed :: #force_inline proc(ctx: ^_IH_Scope_Walk_Ctx, name: string) -> bool {
	for s in ctx.shadow_names {
		if s == name do return true
	}
	return false
}

@(private = "file")
_ih_scope_bind_expr_ident :: proc(ctx: ^_IH_Scope_Walk_Ctx, e: ^ast.Expr) {
	if e == nil do return
	if id, ok := e.derived.(^ast.Ident); ok && id.name != "" && id.name != "_" {
		append(&ctx.shadow_names, id.name)
	}
}

@(private = "file")
_ih_scope_bind_field_list :: proc(ctx: ^_IH_Scope_Walk_Ctx, fl: ^ast.Field_List) {
	if fl == nil do return
	for fld in fl.list {
		if fld == nil do continue
		if fld.type != nil || fld.default_value != nil {
			for nm in fld.names {
				_ih_scope_bind_expr_ident(ctx, nm)
			}
		}
	}
}

@(private = "file")
_ih_scope_visit :: proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil do return nil
	ctx := (^_IH_Scope_Walk_Ctx)(v.data)

	#partial switch n in node.derived {
	case ^ast.Ident:
		if ctx.selector_receiver_only do return nil
		if (n.name in ctx.targets) && !_ih_scope_is_shadowed(ctx, n.name) {
			append(&ctx.hits, _IH_Ident_Span{
				start = n.pos.offset,
				end   = n.end.offset,
				name  = n.name,
			})
		}
		return nil

	case ^ast.Selector_Expr:
		if ctx.selector_receiver_only {
			if n.expr != nil && n.field != nil {
				if id, is_id := n.expr.derived.(^ast.Ident); is_id {
					if (id.name in ctx.targets) && !_ih_scope_is_shadowed(ctx, id.name) {
						append(&ctx.hits, _IH_Ident_Span{
							start       = id.pos.offset,
							end         = id.end.offset,
							field_start = n.field.pos.offset,
							name        = id.name,
						})
					}
					return nil
				}
			}
			ast.walk(v, n.expr)
			return nil
		}
		// Walk receiver expression ONLY; never treat `.field` as an unqualified identifier!
		ast.walk(v, n.expr)
		return nil

	case ^ast.Implicit_Selector_Expr:
		return nil

	case ^ast.Selector_Call_Expr:
		ast.walk(v, n.expr)
		if n.call != nil {
			for a in n.call.args {
				ast.walk(v, a)
			}
		}
		return nil

	case ^ast.Field_Value:
		// Designated struct literal field (`Config{clamp_val = 2.0}`) or named call argument:
		// walk value ONLY, never the field label!
		ast.walk(v, n.value)
		return nil

	case ^ast.Field:
		if n.type == nil && n.default_value == nil {
			for nm in n.names do ast.walk(v, nm)
		}
		if n.type != nil          do ast.walk(v, n.type)
		if n.default_value != nil do ast.walk(v, n.default_value)
		return nil

	case ^ast.Bit_Field_Field:
		if n.type != nil     do ast.walk(v, n.type)
		if n.bit_size != nil do ast.walk(v, n.bit_size)
		return nil

	case ^ast.Enum_Type:
		if n.base_type != nil do ast.walk(v, n.base_type)
		for ef in n.fields {
			if ef == nil do continue
			if fv, ok := ef.derived.(^ast.Field_Value); ok {
				ast.walk(v, fv.value)
			}
		}
		return nil

	case ^ast.Attribute, ^ast.Import_Decl, ^ast.Package_Decl, ^ast.Branch_Stmt:
		return nil

	case ^ast.Or_Branch_Expr:
		ast.walk(v, n.expr)
		return nil

	case ^ast.Block_Stmt:
		mark := len(ctx.shadow_names)
		for st in n.stmts {
			ast.walk(v, st)
		}
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Case_Clause:
		for e in n.list do ast.walk(v, e)
		mark := len(ctx.shadow_names)
		for st in n.body do ast.walk(v, st)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Proc_Lit:
		mark := len(ctx.shadow_names)
		if n.type != nil {
			ast.walk(v, n.type)
			_ih_scope_bind_field_list(ctx, n.type.params)
			_ih_scope_bind_field_list(ctx, n.type.results)
		}
		for wc in n.where_clauses do ast.walk(v, wc)
		prev_in_body := ctx.in_proc_body
		ctx.in_proc_body = true
		ast.walk(v, n.body)
		ctx.in_proc_body = prev_in_body
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Value_Decl:
		// Walk type & RHS values BEFORE binding LHS names (so `scale := scale + 1` sees outer `scale`,
		// while `scale := f32(1.5)` shadows outer `scale` for all subsequent statements in the block!)
		if n.type != nil do ast.walk(v, n.type)
		for val in n.values do ast.walk(v, val)
		if ctx.in_proc_body {
			for nm in n.names {
				_ih_scope_bind_expr_ident(ctx, nm)
			}
		}
		return nil

	case ^ast.For_Stmt:
		mark := len(ctx.shadow_names)
		if n.init != nil do ast.walk(v, n.init)
		if n.cond != nil do ast.walk(v, n.cond)
		if n.post != nil do ast.walk(v, n.post)
		ast.walk(v, n.body)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.If_Stmt:
		mark := len(ctx.shadow_names)
		if n.init != nil      do ast.walk(v, n.init)
		if n.cond != nil      do ast.walk(v, n.cond)
		if n.body != nil      do ast.walk(v, n.body)
		if n.else_stmt != nil do ast.walk(v, n.else_stmt)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Switch_Stmt:
		mark := len(ctx.shadow_names)
		if n.init != nil do ast.walk(v, n.init)
		if n.cond != nil do ast.walk(v, n.cond)
		ast.walk(v, n.body)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Type_Switch_Stmt:
		mark := len(ctx.shadow_names)
		if n.tag != nil {
			if as, ok := n.tag.derived.(^ast.Assign_Stmt); ok {
				for r in as.rhs do ast.walk(v, r)
				for l in as.lhs do _ih_scope_bind_expr_ident(ctx, l)
			} else {
				ast.walk(v, n.tag)
			}
		}
		if n.expr != nil do ast.walk(v, n.expr)
		ast.walk(v, n.body)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Range_Stmt:
		mark := len(ctx.shadow_names)
		if n.init != nil do ast.walk(v, n.init)
		if n.expr != nil do ast.walk(v, n.expr)
		for lv in n.vals do _ih_scope_bind_expr_ident(ctx, lv)
		ast.walk(v, n.body)
		resize(&ctx.shadow_names, mark)
		return nil

	case ^ast.Inline_Range_Stmt:
		mark := len(ctx.shadow_names)
		if n.expr != nil do ast.walk(v, n.expr)
		_ih_scope_bind_expr_ident(ctx, n.val0)
		_ih_scope_bind_expr_ident(ctx, n.val1)
		ast.walk(v, n.body)
		resize(&ctx.shadow_names, mark)
		return nil
	}

	return v
}

// Finds any unshadowed reference inside top-level procedure `proc_name` to another top-level
// declaration in `src` (file-local `State`, structs, globals, or unmoved helper procs),
// accurately respecting parameter/result/local variable shadowing and struct field names.
@(private = "file")
_ih_find_first_file_local_dependency :: proc(
	src:       string,
	proc_name: string,
	alloc:     mem.Allocator,
) -> (dep_name: string, has_dep: bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, parsed_ok, _ := parse_odin_in_arena(src, "promote_dep.odin", false, &arena)
	if !parsed_ok && len(f.decls) == 0 do return "", false

	targets := make(map[string]bool, 16, context.temp_allocator)
	target_plit: ^ast.Proc_Lit = nil
	for decl in f.decls {
		vd, is_vd := decl.derived.(^ast.Value_Decl)
		if !is_vd do continue
		for nm, ni in vd.names {
			id, ok := nm.derived.(^ast.Ident)
			if !ok || id.name == "" || id.name == "_" do continue
			if id.name == proc_name {
				if ni < len(vd.values) {
					if pl, is_pl := vd.values[ni].derived.(^ast.Proc_Lit); is_pl {
						target_plit = pl
					}
				}
			} else {
				targets[id.name] = true
			}
		}
	}
	if target_plit == nil || len(targets) == 0 do return "", false

	ctx := _IH_Scope_Walk_Ctx{
		targets      = targets,
		shadow_names = make([dynamic]string, 0, 16, context.temp_allocator),
		hits         = make([dynamic]_IH_Ident_Span, 0, 4, context.temp_allocator),
	}
	vis := ast.Visitor{visit = _ih_scope_visit, data = &ctx}
	ast.walk(&vis, target_plit)
	if len(ctx.hits) > 0 {
		return strings.clone(ctx.hits[0].name, alloc), true
	}
	return "", false
}

// Rewrites ONLY genuine unshadowed, unqualified references to `proc_name` in `src` ->
// `replacement` using Odin's real AST + lexical scope stack (never corrupting designated
// struct literal fields `Config{foo = 1}`, member accesses `c.foo`, or shadowed locals!).
@(private = "file")
_ih_rewrite_unshadowed_proc_refs_ast :: proc(
	src:         string,
	proc_name:   string,
	replacement: string,
	allocator := context.temp_allocator,
) -> (updated: string, count: int) {
	if src == "" || proc_name == "" || proc_name == replacement {
		return strings.clone(src, allocator), 0
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, parsed_ok, used_src := parse_odin_in_arena(src, "promote_rw.odin", false, &arena)
	if !parsed_ok && len(f.decls) == 0 {
		return _ih_rewrite_unqualified_ident(src, proc_name, replacement, 0, allocator)
	}

	targets := make(map[string]bool, 4, context.temp_allocator)
	targets[proc_name] = true
	ctx := _IH_Scope_Walk_Ctx{
		targets      = targets,
		shadow_names = make([dynamic]string, 0, 16, context.temp_allocator),
		hits         = make([dynamic]_IH_Ident_Span, 0, 8, context.temp_allocator),
	}
	vis := ast.Visitor{visit = _ih_scope_visit, data = &ctx}
	for decl in f.decls {
		ast.walk(&vis, decl)
	}
	if len(ctx.hits) == 0 {
		return strings.clone(src, allocator), 0
	}

	slice.sort_by(ctx.hits[:], proc(a, b: _IH_Ident_Span) -> bool {
		return a.start < b.start
	})
	sb := strings.builder_make(0, len(used_src) + len(ctx.hits) * len(replacement), context.temp_allocator)
	cursor := 0
	for h in ctx.hits {
		if h.start < cursor || h.end > len(used_src) || h.end <= h.start do continue
		strings.write_string(&sb, used_src[cursor:h.start])
		strings.write_string(&sb, replacement)
		cursor = h.end
		count += 1
	}
	if cursor < len(used_src) {
		strings.write_string(&sb, used_src[cursor:])
	}
	return strings.clone(strings.to_string(sb), allocator), count
}

// Pure refactor: promotes top-level procedure `proc_name` from `src` into `target_lib_src`
// (`target_lib_imp_path`), moving only the imports that `proc_name` actually uses, stripping
// `@(private)` (single-line, inline, or multiline), rewriting unshadowed references in `src`
// to `<lib_alias>.<proc_name>`, and organizing imports in BOTH files so both pass
// `odin check -vet-unused`.
compute_promote_proc_to_library :: proc(
	src:                 string,
	proc_name:           string,
	target_lib_imp_path: string,
	target_lib_src:      string,
	target_lib_pkg_name: string = "",
	allocator := context.temp_allocator,
) -> Promote_Proc_Result {
	if proc_name == "" || target_lib_imp_path == "" {
		return Promote_Proc_Result{err_msg = strings.clone("Procedure name and target library are required.", allocator)}
	}
	if proc_name == "main" {
		return Promote_Proc_Result{err_msg = strings.clone("Cannot promote entry point 'main' to a library.", allocator)}
	}

	decl, found := extract_full_odin_procedure_decl(src, proc_name, context.temp_allocator)
	if !found {
		return Promote_Proc_Result{err_msg = fmt.aprintf("Could not find top-level procedure '%s' in source.", proc_name, allocator = allocator)}
	}

	// Refuse lifecycle/test hooks ONLY on leading `@(...)` attributes (never on proc names like `init_stats`)!
	if bad_attr, is_hook := _ih_leading_attrs_lifecycle_hook(decl.full_decl_text); is_hook {
		return Promote_Proc_Result{
			err_msg = fmt.aprintf("Cannot promote lifecycle/test procedure '%s' (%s) to a library.", proc_name, bad_attr, allocator = allocator),
		}
	}

	// Refuse overwriting an existing proc of the same name in target library
	if _, clash := extract_full_odin_procedure_decl(target_lib_src, proc_name, context.temp_allocator); clash {
		return Promote_Proc_Result{err_msg = fmt.aprintf("Target library already defines procedure '%s'.", proc_name, allocator = allocator)}
	}

	// Guard against moving a procedure that genuinely depends on file-local structs/globals/helpers in `src`
	// (accurately ignoring parameters, named results, local variables shadowing globals, and struct field names!)
	if dep_sym, has_dep := _ih_find_first_file_local_dependency(src, proc_name, context.temp_allocator); has_dep {
		return Promote_Proc_Result{
			err_msg = fmt.aprintf("Cannot promote '%s': depends on file-local symbol '%s'. Pass it as a parameter or move '%s' first.", proc_name, dep_sym, dep_sym, allocator = allocator),
		}
	}

	// 1. Strip `@(private...)` attributes (single-line, inline, or multiline) so proc is exported in library
	moved_text := _ih_strip_private_attrs_from_decl(decl.full_decl_text, context.temp_allocator)

	// 2. Carry over ONLY the imports from `src` actually used by `moved_text` into `target_lib_src`
	src_imps := _ih_collect_top_level_imports(src, context.temp_allocator)
	lib_work := target_lib_src
	moved_imps := 0
	for simp in src_imps {
		if simp.is_blank do continue
		alias_spans, parsed_al := _ih_collect_unshadowed_pkg_alias_spans(moved_text, simp.bound_alias, context.temp_allocator)
		if parsed_al {
			if len(alias_spans) == 0 do continue
		} else {
			if !_ih_is_import_alias_used_in_code(moved_text, simp.bound_alias, nil) do continue
		}
		// Avoid self-import if `src` already imported `target_lib_imp_path`!
		if simp.import_path == target_lib_imp_path {
			// Inside the target library itself, ONLY unshadowed `target_lib_alias.foo` become unqualified `foo`
			if parsed_al {
				moved_text = _ih_apply_pkg_alias_spans(moved_text, alias_spans[:], true, "", context.temp_allocator)
			}
			continue
		}
		upd_lib, lib_eff_al, _, did_ins := apply_catalog_import_insertion(
			lib_work, 0, simp.import_path, simp.bound_alias, "", context.temp_allocator,
		)
		lib_work = upd_lib
		if did_ins do moved_imps += 1
		if lib_eff_al != "" && lib_eff_al != simp.bound_alias {
			if parsed_al {
				moved_text = _ih_apply_pkg_alias_spans(moved_text, alias_spans[:], false, lib_eff_al, context.temp_allocator)
			} else {
				moved_text, _ = _ih_rewrite_unqualified_ident(moved_text, simp.bound_alias, lib_eff_al, '.', context.temp_allocator)
			}
		}
	}

	// 3. Append moved declaration cleanly to `lib_work`
	lib_eol := _ih_detect_eol(lib_work)
	lib_trimmed := strings.trim_right(lib_work, " \t\r\n")
	lib_joined := lib_trimmed != "" \
		? fmt.tprintf("%s%s%s%s%s", lib_trimmed, lib_eol, lib_eol, moved_text, lib_eol) \
		: fmt.tprintf("%s%s", moved_text, lib_eol)
	lib_final, _, _ := organize_odin_imports(lib_joined, remove_unused = false, allocator = allocator)

	// 4. Remove declaration from `src` (CRLF-safe: never tear `\r\n`!), insert library import,
	//    rewrite only unshadowed references via AST, and clean unused imports!
	cut_start := decl.decl_start_off
	cut_end   := decl.decl_end_off
	nls_eaten := 0
	for cut_end < len(src) && nls_eaten < 2 {
		if cut_end + 1 < len(src) && src[cut_end] == '\r' && src[cut_end + 1] == '\n' {
			cut_end += 2
			nls_eaten += 1
		} else if src[cut_end] == '\n' {
			cut_end += 1
			nls_eaten += 1
		} else {
			break
		}
	}
	src_removed := strings.concatenate({src[:cut_start], src[cut_end:]}, context.temp_allocator)

	lib_default_alias := target_lib_pkg_name != "" ? target_lib_pkg_name : _default_alias_for_import_path(target_lib_imp_path)
	src_with_imp, lib_alias, _, _ := apply_catalog_import_insertion(
		src_removed, 0, target_lib_imp_path, lib_default_alias, target_lib_pkg_name, context.temp_allocator,
	)

	qualified_call := fmt.tprintf("%s.%s", lib_alias, proc_name)
	src_rewritten, rw_cnt := _ih_rewrite_unshadowed_proc_refs_ast(src_with_imp, proc_name, qualified_call, context.temp_allocator)
	src_final, _, _ := organize_odin_imports(src_rewritten, remove_unused = true, allocator = allocator)

	return Promote_Proc_Result{
		updated_source  = src_final,
		updated_lib     = lib_final,
		lib_alias       = strings.clone(lib_alias, allocator),
		rewritten_calls = rw_cnt,
		moved_imports   = moved_imps,
		ok              = true,
	}
}
