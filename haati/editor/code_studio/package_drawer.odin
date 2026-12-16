package code_studio

// Package & Procedure Insertion Engine for Odin Code Studio (Phase 2).
//
// Pure, headless-testable Odin import/call insertion helpers shared by Main Code Studio's
// Packages & Imports Drawer, the Blueprint-embedded Clean `.odin` Packages popup,
// dot-member auto-import, and `insert_odin_import_at_top`:
//   - Lexically scans real Odin code lines (properly skipping `//` comments, nested
//     `/* ... */` block comments, `"..."` strings, `'...'` runes, and multiline `` `...` ``
//     raw strings!)
//   - Follows exact Odin import binding rules: unaliased `import "project:My_Utils"` binds
//     the path leaf `My_Utils`, while explicit `import custom_utils "project:My_Utils"` binds
//     `custom_utils`.
//   - Reuses existing user-chosen aliases (e.g. `import my_m "core:math"` -> `my_m.sin()`)
//   - Detects alias collisions across distinct import paths and disambiguates (`combat_2`)
//   - Supports same-package self-call emission without cyclic self-imports.

import "core:fmt"
import "core:strings"
import engine "haati:engine"

@(private)
_default_alias_for_import_path :: proc(imp_path: string) -> string {
	s := imp_path
	if idx := strings.last_index_byte(s, '/'); idx >= 0 && idx + 1 < len(s) {
		s = s[idx + 1:]
	} else if idx := strings.last_index_byte(s, ':'); idx >= 0 && idx + 1 < len(s) {
		s = s[idx + 1:]
	}
	return s
}

// Strips `//` comments, nested `/* ... */` block comments, and multiline raw backtick
// string interiors from a single source line while updating `in_block_comment` and
// `in_raw_string` across lines. Quoted `"..."` literals are preserved verbatim so `import "..."`
// paths remain intact while comments/backticks inside them never corrupt comment/raw state.
@(private)
_strip_odin_line_comments_and_raw_strings :: proc(
	raw:              string,
	in_block_comment: ^int,
	in_raw_string:    ^bool,
	out_buf:          []u8,
) -> string {
	clen := 0
	i := 0
	n := len(raw)
	for i < n {
		if in_raw_string^ {
			if raw[i] == '`' {
				in_raw_string^ = false
			}
			i += 1
			continue
		}
		if in_block_comment^ > 0 {
			if i + 1 < n && raw[i] == '/' && raw[i + 1] == '*' {
				in_block_comment^ += 1
				i += 2
			} else if i + 1 < n && raw[i] == '*' && raw[i + 1] == '/' {
				in_block_comment^ -= 1
				i += 2
			} else {
				i += 1
			}
			continue
		}
		if raw[i] == '`' {
			in_raw_string^ = true
			i += 1
			continue
		}
		if i + 1 < n && raw[i] == '/' && raw[i + 1] == '/' {
			break
		}
		if i + 1 < n && raw[i] == '/' && raw[i + 1] == '*' {
			in_block_comment^ += 1
			i += 2
			continue
		}
		if raw[i] == '"' || raw[i] == '\'' {
			q := raw[i]
			if clen < len(out_buf) {
				out_buf[clen] = q
				clen += 1
			}
			i += 1
			for i < n {
				c := raw[i]
				if clen < len(out_buf) {
					out_buf[clen] = c
					clen += 1
				}
				i += 1
				if c == '\\' && i < n {
					if clen < len(out_buf) {
						out_buf[clen] = raw[i]
						clen += 1
					}
					i += 1
					continue
				}
				if c == q do break
			}
			continue
		}
		if clen < len(out_buf) {
			out_buf[clen] = raw[i]
			clen += 1
		}
		i += 1
	}
	return string(out_buf[:clen])
}

@(private = "file")
_strip_line_attributes :: proc(line: string) -> string {
	work := strings.trim_space(line)
	for strings.has_prefix(work, "@(") {
		depth := 0
		end_i := -1
		for i in 1 ..< len(work) {
			if work[i] == '(' {
				depth += 1
			} else if work[i] == ')' {
				depth -= 1
				if depth == 0 {
					end_i = i
					break
				}
			}
		}
		if end_i < 0 do break
		work = strings.trim_left_space(work[end_i + 1:])
	}
	return work
}

@(private = "file")
_parse_import_decl_line :: proc(line: string) -> (explicit_alias: string, imp_path: string, ok: bool) {
	work := _strip_line_attributes(line)
	if !(strings.has_prefix(work, "import ") || strings.has_prefix(work, "import\t")) {
		return "", "", false
	}
	rest := strings.trim_left_space(work[len("import"):])
	q1 := strings.index_byte(rest, '"')
	if q1 < 0 do return "", "", false
	q2_rel := strings.index_byte(rest[q1 + 1:], '"')
	if q2_rel < 0 do return "", "", false
	q2 := q1 + 1 + q2_rel
	imp := rest[q1 + 1 : q2]
	if imp == "" do return "", "", false
	al := strings.trim_space(rest[:q1])
	for i in 0 ..< len(al) {
		ch := al[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') {
			return "", "", false
		}
	}
	return al, imp, true
}

// Scans real top-level `import` declarations in `src` (ignoring `//` line comments,
// nested `/* ... */` block comments, and multiline raw `` `...` `` strings) to see if
// `target_import_path` is already imported and under which Odin-bound alias.
// Note: in Odin, an unaliased `import "col:a/b"` ALWAYS binds the path leaf `b`!
resolve_existing_import_alias :: proc(
	src:                string,
	target_import_path: string,
	known_pkg_name:     string = "",
	allocator := context.temp_allocator,
) -> (alias: string, found: bool) {
	_ = known_pkg_name
	if target_import_path == "" || src == "" do return "", false
	in_block_comment := 0
	in_raw_string    := false
	clean_buf: [512]u8
	pos := 0
	for pos < len(src) {
		nl := strings.index_byte(src[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(src)
		raw := strings.trim_suffix(strings.trim_suffix(src[pos:end], "\n"), "\r")
		pos = end

		ln := _strip_odin_line_comments_and_raw_strings(raw, &in_block_comment, &in_raw_string, clean_buf[:])
		if ln == "" do continue
		if ex_al, imp, ok := _parse_import_decl_line(ln); ok {
			if imp == target_import_path {
				eff := ex_al != "" ? ex_al : _default_alias_for_import_path(imp)
				return strings.clone(eff, allocator), true
			}
		}
	}
	return "", false
}

// Returns true if `candidate_alias` is already bound in `src` by an `import` pointing to a
// DIFFERENT package than `target_import_path`.
is_import_alias_taken_by_other :: proc(src, candidate_alias, target_import_path: string) -> bool {
	if candidate_alias == "" || src == "" do return false
	in_block_comment := 0
	in_raw_string    := false
	clean_buf: [512]u8
	pos := 0
	for pos < len(src) {
		nl := strings.index_byte(src[pos:], '\n')
		end := nl >= 0 ? pos + nl + 1 : len(src)
		raw := strings.trim_suffix(strings.trim_suffix(src[pos:end], "\n"), "\r")
		pos = end

		ln := _strip_odin_line_comments_and_raw_strings(raw, &in_block_comment, &in_raw_string, clean_buf[:])
		if ln == "" do continue
		if ex_al, imp, ok := _parse_import_decl_line(ln); ok {
			if imp == target_import_path do continue
			bound := ex_al != "" ? ex_al : _default_alias_for_import_path(imp)
			if bound == candidate_alias do return true
		}
	}
	return false
}

// Inserts an import for `import_path` into `src` if not already present:
//   - Reuses an existing alias if `import_path` is already imported (honoring Odin's path-leaf rule!)
//   - Emits an explicit alias whenever `chosen != path_leaf` (e.g. `import custom_utils "project:My_Utils"`)
//   - Disambiguates (`<alias>_2`, `<alias>_3`, ...) if another package already owns `<alias>`
//   - Preserves idempotency and adjusts `cursor` cleanly
apply_catalog_import_insertion :: proc(
	src:           string,
	cursor:        int,
	import_path:   string,
	default_alias: string = "",
	pkg_name:      string = "",
	allocator := context.temp_allocator,
) -> (updated: string, eff_alias: string, new_cursor: int, inserted: bool) {
	cpos := clamp(cursor, 0, len(src))
	if import_path == "" {
		return strings.clone(src, allocator), strings.clone(default_alias, allocator), cpos, false
	}

	path_leaf := _default_alias_for_import_path(import_path)
	if existing_al, already := resolve_existing_import_alias(src, import_path, "", allocator); already {
		return strings.clone(src, allocator), existing_al, cpos, false
	}

	want_alias := default_alias
	if want_alias == "" {
		want_alias = pkg_name != "" ? pkg_name : path_leaf
	}
	if import_path == "haati:engine/hot_api" && default_alias == "" {
		want_alias = "hot"
	}

	chosen := want_alias
	// In Odin, unaliased `import "col:dir"` binds `path_leaf`, NOT the inner `package` declaration!
	// Therefore an explicit alias is mandatory whenever `chosen != path_leaf`.
	need_explicit := (import_path == "haati:engine/hot_api") || (chosen != "" && chosen != path_leaf)
	if is_import_alias_taken_by_other(src, chosen, import_path) {
		need_explicit = true
		for suffix in 2 ..< 32 {
			cand := fmt.tprintf("%s_%d", want_alias, suffix)
			if !is_import_alias_taken_by_other(src, cand, import_path) {
				chosen = cand
				break
			}
		}
	}

	imp_spec := need_explicit && chosen != "" \
		? fmt.tprintf("%s %q", chosen, import_path) \
		: fmt.tprintf("%q", import_path)

	upd, delta, did_ins := insert_odin_import_at_top(src, imp_spec, allocator)
	return upd, strings.clone(chosen, allocator), clamp(cpos + delta, 0, len(upd)), did_ins
}

// Inserts a procedure call from `Proc_Catalog` into `src` at `cursor`, automatically adding
// the required import at the top (unless `same_pkg_dir == true` or already imported) and
// placing `new_cursor` inside `()` ready for immediate call-tip / argument autocomplete.
apply_catalog_proc_insertion :: proc(
	src:          string,
	cursor:       int,
	entry:        engine.Proc_Catalog_Entry,
	same_pkg_dir: bool = false,
	allocator := context.temp_allocator,
) -> (updated: string, new_cursor: int) {
	cpos := clamp(cursor, 0, len(src))
	if entry.name == "" {
		return strings.clone(src, allocator), cpos
	}

	work_src := src
	work_cur := cpos
	eff_alias := entry.import_alias

	if !same_pkg_dir && entry.import_path != "" {
		upd_imp, resolved_al, next_cur, _ := apply_catalog_import_insertion(
			src,
			cpos,
			entry.import_path,
			entry.import_alias,
			entry.package_name,
			context.temp_allocator,
		)
		work_src  = upd_imp
		work_cur  = next_cur
		eff_alias = resolved_al
	}

	call_txt := (!same_pkg_dir && eff_alias != "") \
		? fmt.tprintf("%s.%s()", eff_alias, entry.name) \
		: fmt.tprintf("%s()", entry.name)

	ins_at := clamp(work_cur, 0, len(work_src))
	out := strings.concatenate({work_src[:ins_at], call_txt, work_src[ins_at:]}, allocator)
	caret_inside := ins_at + len(call_txt) - 1
	return out, clamp(caret_inside, 0, len(out))
}
