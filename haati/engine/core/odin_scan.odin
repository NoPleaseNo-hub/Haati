package core

// =============================================================================
// SHARED ODIN SOURCE SAFETY SCANNERS (`odin_scan.odin`)
// =============================================================================
// Layer 0 helpers shared by `haati:engine`, `haati:editor/odin_intel`,
// `haati:editor/odin_intel/format`, and `haati:editor/code_studio`.

// Byte-length-preserving ASCII lowercase fold (touches ONLY 'A'..'Z', leaving multi-byte UTF-8
// codepoints untouched so byte indices in the returned string ALWAYS equal byte indices in `s`,
// avoiding Unicode expansion OOB panics on characters like `Ⱥ`/`Ⱦ`/`K`).
ascii_to_lower :: proc(s: string, allocator := context.temp_allocator) -> string {
	buf := make([]byte, len(s), allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		buf[i] = (c >= 'A' && c <= 'Z') ? (c + 32) : c
	}
	return string(buf)
}

MAX_ODIN_PARSE_NESTING_DEPTH :: 96

// Guards recursive-descent `core:odin/parser` against stack exhaustion on maliciously nested:
//   1) brackets/parens/braces (`(`, `[`, `{`),
//   2) unary/pointer/prefix runs (`^`, `+`, `-`, `!`, `~`, `&`, `distinct`, `auto_cast`),
//   3) chained slice/array/multi-pointer/map type prefixes (`[][]...`, `[1][1]...`, `map[K]map[K]...`),
//   4) chained `else if` / `else when` branches at the same brace depth,
//   5) chained `do` / `defer` statement recursion (`if a do if b do ...`, `defer defer ...`),
//   6) right-recursive ternary/return chains (`?`, `or_else`, inline `if`/`when`, `->`).
odin_exceeds_parse_nesting_depth :: proc(src: string, max_depth := MAX_ODIN_PARSE_NESTING_DEPTH) -> (exceeded: bool, line: int, col: int) {
	depth := 0
	prefix_run := 0
	array_chain := 0
	do_chain := 0
	expr_chain := 0
	else_chain: [MAX_ODIN_PARSE_NESTING_DEPTH + 4]int
	pending_else_reset := false
	prev_cont_kw := false // true right after `do`, `defer`, `else`, `or_else`, `?`, `->`
	prev_was_dot := false
	prev_was_rbracket := false
	cur_line := 1
	line_start := 0
	i := 0
	n := len(src)
	in_line_comment := false
	block_comment_depth := 0
	in_str: u8 = 0

	_is_ident_start :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
	}
	_is_ident_char :: #force_inline proc(c: byte) -> bool {
		return _is_ident_start(c) || (c >= '0' && c <= '9')
	}

	for i < n {
		b := src[i]
		if b == '\n' {
			cur_line += 1
			line_start = i + 1
			in_line_comment = false
			// Non-raw strings/char literals cannot span newlines in Odin: reset so an unclosed
			// quote never disables the nesting-depth guard for the remainder of the file.
			if in_str != '`' {
				in_str = 0
			}
			if !prev_cont_kw {
				do_chain = 0
				expr_chain = 0
				pending_else_reset = true
			}
			i += 1
			continue
		}
		if in_line_comment {
			i += 1
			continue
		}
		if block_comment_depth > 0 {
			if b == '/' && i + 1 < n && src[i + 1] == '*' {
				block_comment_depth += 1
				i += 2
				continue
			}
			if b == '*' && i + 1 < n && src[i + 1] == '/' {
				block_comment_depth -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if in_str != 0 {
			if in_str == '`' {
				if b == '`' do in_str = 0
			} else {
				if b == '\\' {
					if i + 1 < n && src[i + 1] != '\n' {
						i += 2
					} else {
						i += 1
					}
					continue
				}
				if b == in_str do in_str = 0
			}
			i += 1
			continue
		}

		if b == ' ' || b == '\t' || b == '\r' {
			i += 1
			continue
		}

		if b == '/' && i + 1 < n {
			if src[i + 1] == '/' {
				in_line_comment = true
				i += 2
				continue
			}
			if src[i + 1] == '*' {
				block_comment_depth = 1
				i += 2
				continue
			}
		}
		if b == '"' || b == '\'' || b == '`' {
			if pending_else_reset {
				if depth < len(else_chain) do else_chain[depth] = 0
				pending_else_reset = false
			}
			prefix_run = 0
			array_chain = 0
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
			in_str = b
			i += 1
			continue
		}

		if _is_ident_start(b) {
			w_start := i
			for i < n && _is_ident_char(src[i]) {
				i += 1
			}
			word := src[w_start:i]
			was_dot := prev_was_dot
			prev_was_dot = false
			prev_was_rbracket = false

			if !was_dot && word == "else" {
				pending_else_reset = false
				if depth < len(else_chain) {
					else_chain[depth] += 1
					if else_chain[depth] > max_depth {
						return true, cur_line, w_start - line_start + 1
					}
				}
				prev_cont_kw = true
				prefix_run = 0
				array_chain = 0
				continue
			}

			if pending_else_reset {
				if depth < len(else_chain) do else_chain[depth] = 0
				pending_else_reset = false
			}

			if !was_dot && (word == "distinct" || word == "auto_cast") {
				prefix_run += 1
				if prefix_run > max_depth {
					return true, cur_line, w_start - line_start + 1
				}
				prev_cont_kw = false
				continue
			}

			if !was_dot && (word == "do" || word == "defer") {
				do_chain += 1
				if do_chain > max_depth {
					return true, cur_line, w_start - line_start + 1
				}
				prev_cont_kw = true
				prefix_run = 0
				array_chain = 0
				continue
			}

			if !was_dot && (word == "or_else" || word == "if" || word == "when") {
				expr_chain += 1
				if expr_chain > max_depth {
					return true, cur_line, w_start - line_start + 1
				}
				prev_cont_kw = true
				prefix_run = 0
				array_chain = 0
				continue
			}

			if !was_dot && word == "map" {
				array_chain += 1
				if array_chain > max_depth {
					return true, cur_line, w_start - line_start + 1
				}
				prefix_run = 0
				prev_cont_kw = false
				continue
			}

			// Inside `[dynamic]` or `[N]` keep `array_chain` alive across the element spec until `]`.
			if !was_dot && word == "dynamic" && depth > 0 {
				prefix_run = 0
				prev_cont_kw = false
				continue
			}

			prefix_run = 0
			if depth == 0 do array_chain = 0
			prev_cont_kw = false
			continue
		}

		if pending_else_reset && b != '}' {
			if depth < len(else_chain) do else_chain[depth] = 0
			pending_else_reset = false
		}

		switch b {
		case '(', '{':
			depth += 1
			if depth > max_depth {
				return true, cur_line, i - line_start + 1
			}
			if depth < len(else_chain) do else_chain[depth] = 0
			prefix_run = 0
			if b == '{' {
				array_chain = 0
				do_chain = 0
				expr_chain = 0
			}
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case '[':
			depth += 1
			if depth > max_depth {
				return true, cur_line, i - line_start + 1
			}
			if prev_was_rbracket || array_chain > 0 {
				array_chain += 1
			} else {
				array_chain = 1
			}
			if array_chain > max_depth {
				return true, cur_line, i - line_start + 1
			}
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case ')', '}':
			if depth > 0 do depth -= 1
			prefix_run = 0
			if b == '}' {
				array_chain = 0
				do_chain = 0
				expr_chain = 0
				pending_else_reset = true
			}
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case ']':
			if depth > 0 do depth -= 1
			prefix_run = 0
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = true
		case '?':
			expr_chain += 1
			if expr_chain > max_depth {
				return true, cur_line, i - line_start + 1
			}
			prefix_run = 0
			prev_cont_kw = true
			prev_was_dot = false
			prev_was_rbracket = false
		case '^', '+', '-', '!', '~', '&':
			if b == '-' && i + 1 < n && src[i + 1] == '>' {
				expr_chain += 1
				if expr_chain > max_depth {
					return true, cur_line, i - line_start + 1
				}
				prefix_run = 0
				prev_cont_kw = true
				prev_was_dot = false
				prev_was_rbracket = false
				i += 2
				continue
			}
			prefix_run += 1
			if prefix_run > max_depth {
				return true, cur_line, i - line_start + 1
			}
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case ';':
			prefix_run = 0
			array_chain = 0
			do_chain = 0
			expr_chain = 0
			if depth < len(else_chain) do else_chain[depth] = 0
			pending_else_reset = false
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case ',':
			prefix_run = 0
			array_chain = 0
			prev_cont_kw = false
			prev_was_dot = false
			prev_was_rbracket = false
		case '.':
			prev_was_dot = true
			prev_cont_kw = false
			prev_was_rbracket = false
		case:
			if b >= '0' && b <= '9' {
				prefix_run = 0
			} else if b == '=' || b == ':' {
				prefix_run = 0
				array_chain = 0
			}
			prev_cont_kw = (b == ':' && expr_chain > 0)
			prev_was_dot = false
			prev_was_rbracket = false
		}
		i += 1
	}
	return false, 0, 0
}

// Advances multiline raw-string (`...`) state across a single Odin source line
// (ignoring `//` comments & `"..."`/`'...'`).
odin_advance_backtick_state :: proc(ln: string, start_in_bt: bool) -> bool {
	in_bt := start_in_bt
	in_dq := false
	in_sq := false
	esc   := false
	for i := 0; i < len(ln); i += 1 {
		ch := ln[i]
		if in_bt {
			if ch == '`' do in_bt = false
			continue
		}
		if esc { esc = false; continue }
		if in_dq {
			if ch == '\\' do esc = true
			else if ch == '"' do in_dq = false
			continue
		}
		if in_sq {
			if ch == '\\' do esc = true
			else if ch == '\'' do in_sq = false
			continue
		}
		if ch == '/' && i + 1 < len(ln) && ln[i + 1] == '/' do break
		if ch == '`' { in_bt = true; continue }
		if ch == '"' { in_dq = true; continue }
		if ch == '\'' { in_sq = true; continue }
	}
	return in_bt
}
