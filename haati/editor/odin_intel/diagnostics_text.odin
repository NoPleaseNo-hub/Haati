package odin_intel

// =============================================================================
// ZERO-JSON COMPILER DIAGNOSTICS PARSER & OVERLAY SERIALIZER (`diagnostics_text.odin`)
// =============================================================================
// Parses `odin check -error-pos-style:unix` plain-text stderr output directly —
// zero `core:encoding/json` required! Also builds the minimal compiler-mandated
// `-overlay:<file>` payload for unsaved RAM buffers without importing `encoding/json`.

import "core:strconv"
import "core:strings"
import core "haati:engine/core"

Overlay_Entry :: struct {
	original_path:    string,
	replacement_path: string,
}

// Writes the minimal Go-style `-overlay` map mandated by `odin check -overlay:<file>`
// without pulling in `core:encoding/json`.
format_odin_overlay_bytes :: proc(entries: []Overlay_Entry, allocator := context.temp_allocator) -> []u8 {
	sb := strings.builder_make(0, max(64, len(entries) * 128), allocator)
	_write_escaped :: proc(sb: ^strings.Builder, s: string) {
		strings.write_byte(sb, '"')
		for i in 0 ..< len(s) {
			c := s[i]
			switch c {
			case '\\': strings.write_string(sb, "\\\\")
			case '"':  strings.write_string(sb, "\\\"")
			case '\n': strings.write_string(sb, "\\n")
			case '\r': strings.write_string(sb, "\\r")
			case '\t': strings.write_string(sb, "\\t")
			case:      strings.write_byte(sb, c)
			}
		}
		strings.write_byte(sb, '"')
	}
	strings.write_string(&sb, "{\"Replace\":{")
	for e, i in entries {
		if i > 0 do strings.write_byte(&sb, ',')
		_write_escaped(&sb, e.original_path)
		strings.write_byte(&sb, ':')
		_write_escaped(&sb, e.replacement_path)
	}
	strings.write_string(&sb, "}}\n")
	return transmute([]u8)strings.to_string(sb)
}

// Parses `odin check -error-pos-style:unix` stderr into structured `Diagnostic` entries.
// Supports both Unix style (`C:/dir/foo.odin:42:13: Error: ...`) and Odin style
// (`C:/dir/foo.odin(42:13) Error: ...`), multi-line continuation suggestions, and caret spans (`^~~~^`).
parse_odin_text_diagnostics :: proc(stderr_text: string, allocator := context.temp_allocator) -> []Diagnostic {
	if len(stderr_text) == 0 do return nil
	out := make([dynamic]Diagnostic, 0, 16, allocator)
	lines := strings.split_lines(stderr_text, context.temp_allocator)

	cur_idx := -1
	for raw_ln in lines {
		ln := strings.trim_right(raw_ln, "\r")
		if len(ln) == 0 do continue

		// Try to match a new diagnostic header line
		if file, line_n, col_n, sev, msg, matched := _parse_diag_header_line(ln); matched {
			append(&out, Diagnostic{
				file     = strings.clone(file, allocator),
				line     = max(line_n, 1),
				col      = max(col_n, 1),
				end_col  = max(col_n + 1, 2),
				severity = sev,
				message  = strings.clone(msg, allocator),
			})
			cur_idx = len(out) - 1
			continue
		}

		// Continuation line belonging to the current diagnostic
		if cur_idx >= 0 {
			trimmed := strings.trim_space(ln)
			if trimmed == "" do continue
			// Caret underline line (`^~~~^` or `^`): compute exact `end_col` span!
			if _is_caret_underline(trimmed) {
				span_len := len(trimmed)
				if span_len > 1 {
					out[cur_idx].end_col = out[cur_idx].col + span_len
				}
				continue
			}
			// Append helpful Suggestion / Note lines (skip raw echoed source line immediately above carets)
			if strings.has_prefix(trimmed, "Suggestion:") ||
			   strings.has_prefix(trimmed, "Note:") ||
			   strings.has_prefix(trimmed, "Did you mean") ||
			   strings.has_prefix(ln, "\t\t") {
				joined := strings.concatenate({out[cur_idx].message, "\n", trimmed}, allocator)
				delete(out[cur_idx].message, allocator)
				out[cur_idx].message = joined
			}
		}
	}
	return out[:]
}

@(private = "file")
_is_caret_underline :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	has_caret := false
	for i in 0 ..< len(s) {
		switch s[i] {
		case '^': has_caret = true
		case '~', ' ', '\t':
		case: return false
		}
	}
	return has_caret
}

@(private = "file")
_parse_diag_header_line :: proc(ln: string) -> (file: string, line_n, col_n: int, sev: Diagnostic_Severity, msg: string, ok: bool) {
	// Skip indented continuation lines
	if ln[0] == ' ' || ln[0] == '\t' do return "", 0, 0, .Error, "", false

	// Pattern A: Unix style `C:/path/file.odin:42:13: Error: message` (case-insensitive `.odin:` / `.bodin:`)
	ext_end := -1
	ln_lo := core.ascii_to_lower(ln, context.temp_allocator)
	if idx := strings.index(ln_lo, ".odin:"); idx >= 0 {
		ext_end = idx + len(".odin")
	} else if idx := strings.index(ln_lo, ".bodin:"); idx >= 0 {
		ext_end = idx + len(".bodin")
	}
	if ext_end > 0 && ext_end + 1 < len(ln) {
		file = ln[:ext_end]
		rest := ln[ext_end + 1:]
		if c1 := strings.index_byte(rest, ':'); c1 > 0 {
			if ln_v, ok1 := strconv.parse_int(rest[:c1]); ok1 {
				rest2 := rest[c1 + 1:]
				if c2 := strings.index_byte(rest2, ':'); c2 > 0 {
					if col_v, ok2 := strconv.parse_int(rest2[:c2]); ok2 {
						body := strings.trim_space(rest2[c2 + 1:])
						sev, msg = _classify_diag_body(body)
						return file, ln_v, col_v, sev, msg, true
					}
				}
			}
		}
	}

	// Pattern B: Default Odin style `C:/path/file.odin(42:13) Error: message`
	ext_p := -1
	if idx := strings.index(ln, ".odin("); idx >= 0 {
		ext_p = idx + len(".odin")
	} else if idx := strings.index(ln, ".bodin("); idx >= 0 {
		ext_p = idx + len(".bodin")
	}
	if ext_p > 0 && ext_p + 1 < len(ln) {
		file = ln[:ext_p]
		rest := ln[ext_p + 1:]
		if close_p := strings.index_byte(rest, ')'); close_p > 0 {
			coords := rest[:close_p]
			if col_sep := strings.index_byte(coords, ':'); col_sep > 0 {
				ln_v, ok1 := strconv.parse_int(coords[:col_sep])
				col_v, ok2 := strconv.parse_int(coords[col_sep + 1:])
				if ok1 && ok2 {
					body := strings.trim_space(rest[close_p + 1:])
					sev, msg = _classify_diag_body(body)
					return file, ln_v, col_v, sev, msg, true
				}
			}
		}
	}
	return "", 0, 0, .Error, "", false
}

@(private = "file")
_classify_diag_body :: proc(body: string) -> (sev: Diagnostic_Severity, msg: string) {
	b := strings.trim_space(body)
	if strings.has_prefix(b, "Warning:") {
		return .Warning, strings.trim_space(b[len("Warning:"):])
	}
	if strings.has_prefix(b, "Error:") {
		return .Error, strings.trim_space(b[len("Error:"):])
	}
	if strings.has_prefix(b, "Syntax Error:") {
		return .Error, strings.trim_space(b[len("Syntax Error:"):])
	}
	if strings.has_prefix(b, "Hint:") {
		return .Hint, strings.trim_space(b[len("Hint:"):])
	}
	return .Error, b
}
