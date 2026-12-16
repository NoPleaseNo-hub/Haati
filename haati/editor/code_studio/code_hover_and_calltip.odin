package code_studio

// Inline call-tip signature hints, fast top-decl scanner, arg type inference & smart hover cards.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "haati:engine"
import intel "haati:editor/odin_intel"

// =============================================================================
// V3: Zero-Cost Inline Signature Call-Tip Hints & Hover Symbol Type Peek
// =============================================================================

Call_Tip_Info :: struct {
	callee:          string,
	receiver:        string,
	signature:       string,
	params:          []string,
	active_param:    int,
	overloads:       []string,
	active_overload: int,
}

// Scans backward on the current expression from `cursor_pos` to detect an enclosing `callee(arg0, |)` call!
extract_call_tip_info :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator, overload_idx: int = 0, active_file: string = "") -> (tip: Call_Tip_Info, ok: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	if pos == 0 do return {}, false

	// Prefer AST-backed `odin_intel` signature help (handles proc groups, variadics, named args,
	// poly structs, chained calls `get().fn(|)`, and composite literals `MyStruct{ | }`).
	if odin_source_has_package_decl(src) {
		if intel_tip, iok := query_odin_intel_call_tip(src, pos, active_file, overload_idx, allocator); iok {
			return intel_tip, true
		}
	}

	depth_paren   := 0
	depth_bracket := 0
	depth_brace   := 0
	commas        := 0
	open_paren_at := -1

	// Determine whether `pos` itself begins inside an unclosed `"..."` string on the current line,
	// so call-tips remain active while typing string arguments like `hot.bind_action(self, "Jump", "on_|")`.
	ls_tip := pos
	for ls_tip > 0 && src[ls_tip - 1] != '\n' do ls_tip -= 1
	in_str := false
	for si := ls_tip; si < pos; si += 1 {
		if src[si] == '"' && (si == ls_tip || src[si - 1] != '\\') {
			in_str = !in_str
		}
	}

	// Bounded backward scan (`<= 320` chars keeps worst-case cost `< 0.002 ms`!)
	min_scan := max(pos - 320, 0)
	for i := pos - 1; i >= min_scan; i -= 1 {
		c := src[i]
		if c == '"' && (i == 0 || src[i - 1] != '\\') {
			in_str = !in_str
			continue
		}
		if in_str do continue

		switch c {
		case ')': depth_paren   += 1
		case ']': depth_bracket += 1
		case '}': depth_brace   += 1
		case '[':
			if depth_bracket > 0 do depth_bracket -= 1
		case '{':
			if depth_brace > 0 do depth_brace -= 1
			else do return {}, false // Hit enclosing statement block `{` before any call `(`
		case ';':
			if depth_paren == 0 && depth_bracket == 0 && depth_brace == 0 do return {}, false
		case ',':
			if depth_paren == 0 && depth_bracket == 0 && depth_brace == 0 {
				commas += 1
			}
		case '(':
			if depth_paren > 0 {
				depth_paren -= 1
			} else {
				open_paren_at = i
				break
			}
		}
		if open_paren_at >= 0 do break
	}

	if open_paren_at <= 0 do return {}, false

	// Extract `callee` and optional `receiver.` before `(`
	fn_end := open_paren_at
	for fn_end > 0 && (src[fn_end - 1] == ' ' || src[fn_end - 1] == '\t') {
		fn_end -= 1
	}
	fn_start := fn_end
	for fn_start > 0 && is_odin_ident_char(src[fn_start - 1]) {
		fn_start -= 1
	}
	if fn_end <= fn_start do return {}, false
	callee := src[fn_start:fn_end]
	if callee == "if" || callee == "for" || callee == "switch" || callee == "proc" do return {}, false

	rec := extract_dot_receiver_before(src, fn_start)

	buf_snap := scan_buffer_top_decls_fast(src, context.temp_allocator)
	overloads := collect_call_overloads(callee, rec, buf_snap, nil, allocator, src)
	if len(overloads) == 0 do return {}, false

	act_ov := ((overload_idx % len(overloads)) + len(overloads)) % len(overloads)
	sig := overloads[act_ov]
	params := split_top_level_odin_params(sig, allocator)

	return Call_Tip_Info{
		callee          = strings.clone(callee, allocator),
		receiver        = rec != "" ? strings.clone(rec, allocator) : "",
		signature       = sig,
		params          = params,
		active_param    = commas,
		overloads       = overloads,
		active_overload = act_ov,
	}, true
}

// Resolves a type / signature summary for an identifier hovered in the code surface (`0 ms`).
resolve_symbol_hover_info :: proc(ident: string, receiver: string, pins: []Scoped_Pin_Badge = nil, allocator := context.temp_allocator) -> string {
	if ident == "" do return ""
	for p in pins {
		if p.name == ident {
			mode_s := p.is_output ? "-> Output Pin" : (p.pass_mode == .By_Reference ? "[Ref Pin ^Ptr]" : "[Value Copy Pin]")
			return fmt.aprintf("%s `%s`: %s", mode_s, p.name, p.odin_type, allocator = allocator)
		}
	}
	for b in _BUILTIN_ENTRIES {
		if b.name == ident && (b.receiver == receiver || receiver == "") {
			if b.receiver != "" {
				return fmt.aprintf("%s.%s — %s", b.receiver, b.name, b.detail, allocator = allocator)
			}
			return fmt.aprintf("%s — %s", b.name, b.detail, allocator = allocator)
		}
	}
	if ce, ok_cat := engine.proc_catalog_find_entry(receiver, ident, context.temp_allocator); ok_cat {
		if ce.doc != "" {
			return fmt.aprintf("%s — %s", ce.sig, ce.doc, allocator = allocator)
		}
		return strings.clone(ce.sig, allocator)
	}
	sync.mutex_lock(&_ac.mu)
	defer sync.mutex_unlock(&_ac.mu)
	for bv in _ac.bp_vars {
		if bv.name == ident {
			return fmt.aprintf("[Blueprint `using self`] %s: %s", bv.name, bv.odin_type, allocator = allocator)
		}
	}
	return ""
}

// =============================================================================
// Phase 5: Syntax-Error-Resilient Top-Decl Scanner & Smart Hover Cards
// =============================================================================

// Fast zero-AST line scanner extracting top-level `proc`, `struct` (+ fields), `enum`, and `union`
// declarations even when an earlier line has a half-typed syntax error (e.g. incomplete `hot.print`).
scan_buffer_top_decls_fast :: proc(src: string, allocator := context.temp_allocator) -> []Indexed_Symbol {
	if len(src) == 0 do return nil
	out := make([dynamic]Indexed_Symbol, 0, 16, allocator)
	in_struct := ""
	in_enum   := ""

	lines := strings.split_lines(src, context.temp_allocator)
	for raw_ln in lines {
		ln := strings.trim_suffix(raw_ln, "\r")
		trimmed := strings.trim_space(ln)
		if trimmed == "" || strings.has_prefix(trimmed, "//") do continue

		if in_struct != "" {
			if strings.has_prefix(trimmed, "}") {
				in_struct = ""
				continue
			}
			// Simple struct field `Field: Type` or `a, b: Type`
			if col := strings.index_byte(trimmed, ':'); col > 0 && (col + 1 >= len(trimmed) || (trimmed[col + 1] != ':' && trimmed[col + 1] != '=')) {
				lhs := strings.trim_space(trimmed[:col])
				rhs := strings.trim_space(trimmed[col + 1:])
				if ci := strings.index(rhs, "//"); ci >= 0 do rhs = strings.trim_space(rhs[:ci])
				if ti := strings.index_byte(rhs, '`'); ti >= 0 do rhs = strings.trim_space(rhs[:ti])
				if qi := strings.index_byte(rhs, '"'); qi >= 0 do rhs = strings.trim_space(rhs[:qi])
				rhs = strings.trim_right(rhs, ", ")
				if rhs != "" {
					for fn_raw in strings.split(lhs, ",", context.temp_allocator) {
						fn := strings.trim_space(fn_raw)
						if len(fn) == 0 || !is_odin_ident_char(fn[0]) || (fn[0] >= '0' && fn[0] <= '9') do continue
						valid_fn := true
						for i in 1 ..< len(fn) {
							if !is_odin_ident_char(fn[i]) { valid_fn = false; break }
						}
						if !valid_fn do continue
						append(&out, Indexed_Symbol{
							name        = strings.clone(fn, allocator),
							insert_text = strings.clone(fn, allocator),
							detail      = strings.clone(rhs, allocator),
							kind        = .Field,
							receiver    = strings.clone(in_struct, allocator),
						})
					}
				}
			}
			continue
		}
		if in_enum != "" {
			if strings.has_prefix(trimmed, "}") {
				in_enum = ""
				continue
			}
			ev_txt := trimmed
			if ci := strings.index(ev_txt, "//"); ci >= 0 do ev_txt = strings.trim_space(ev_txt[:ci])
			for part in strings.split(ev_txt, ",", context.temp_allocator) {
				ep := strings.trim_space(part)
				if eq := strings.index_byte(ep, '='); eq >= 0 do ep = strings.trim_space(ep[:eq])
				if len(ep) == 0 || !is_odin_ident_char(ep[0]) || (ep[0] >= '0' && ep[0] <= '9') do continue
				ok_ep := true
				for i in 1 ..< len(ep) {
					if !is_odin_ident_char(ep[i]) { ok_ep = false; break }
				}
				if ok_ep {
					append(&out, Indexed_Symbol{
						name        = strings.clone(ep, allocator),
						insert_text = strings.clone(ep, allocator),
						detail      = strings.clone(in_enum, allocator),
						kind        = .Field,
						receiver    = strings.clone(in_enum, allocator),
					})
				}
			}
			continue
		}

		// Top-level declarations begin at column 0 (with optional single-line `@(...)` / `@attr` prefixes!)
		decl_ln := ln
		if len(decl_ln) > 0 && decl_ln[0] == '@' {
			p_at := 0
			for p_at < len(decl_ln) && decl_ln[p_at] == '@' {
				p_at += 1
				if p_at < len(decl_ln) && decl_ln[p_at] == '(' {
					depth_a := 0
					in_q := false
					for p_at < len(decl_ln) {
						ch := decl_ln[p_at]
						if ch == '"' && (p_at == 0 || decl_ln[p_at - 1] != '\\') {
							in_q = !in_q
						} else if !in_q {
							if ch == '(' do depth_a += 1
							else if ch == ')' {
								depth_a -= 1
								if depth_a == 0 {
									p_at += 1
									break
								}
							}
						}
						p_at += 1
					}
				} else {
					for p_at < len(decl_ln) && is_odin_ident_char(decl_ln[p_at]) do p_at += 1
				}
				for p_at < len(decl_ln) && (decl_ln[p_at] == ' ' || decl_ln[p_at] == '\t') do p_at += 1
			}
			decl_ln = p_at < len(decl_ln) ? decl_ln[p_at:] : ""
		}
		if len(decl_ln) == 0 || !is_odin_ident_char(decl_ln[0]) || (decl_ln[0] >= '0' && decl_ln[0] <= '9') do continue
		i := 0
		for i < len(decl_ln) && is_odin_ident_char(decl_ln[i]) do i += 1
		name := decl_ln[:i]
		if name == "package" || name == "import" || name == "foreign" || name == "when" do continue
		for i < len(decl_ln) && (decl_ln[i] == ' ' || decl_ln[i] == '\t') do i += 1
		if i + 1 >= len(decl_ln) || decl_ln[i] != ':' || decl_ln[i + 1] != ':' do continue
		i += 2
		for i < len(decl_ln) && (decl_ln[i] == ' ' || decl_ln[i] == '\t') do i += 1
		if i >= len(decl_ln) do continue
		rhs := decl_ln[i:]
		if ci := strings.index(rhs, "//"); ci >= 0 do rhs = strings.trim_space(rhs[:ci])

		if strings.has_prefix(rhs, "proc") && (len(rhs) == 4 || rhs[4] == '(' || rhs[4] == ' ' || rhs[4] == '\t' || rhs[4] == '"') {
			sig := rhs
			if ob := strings.index_byte(sig, '{'); ob >= 0 {
				sig = strings.trim_space(sig[:ob])
			}
			append(&out, Indexed_Symbol{
				name        = strings.clone(name, allocator),
				insert_text = fmt.aprintf("%s(", name, allocator = allocator),
				detail      = strings.clone(sig, allocator),
				kind        = .Procedure,
			})
		} else if strings.has_prefix(rhs, "struct") && (len(rhs) == 6 || rhs[6] == '{' || rhs[6] == ' ' || rhs[6] == '\t' || rhs[6] == '(') {
			append(&out, Indexed_Symbol{
				name        = strings.clone(name, allocator),
				insert_text = strings.clone(name, allocator),
				detail      = strings.clone("struct", allocator),
				kind        = .Type_Sym,
			})
			if strings.index_byte(rhs, '{') >= 0 && strings.index_byte(rhs, '}') < 0 {
				in_struct = name
			}
		} else if strings.has_prefix(rhs, "enum") && (len(rhs) == 4 || rhs[4] == '{' || rhs[4] == ' ' || rhs[4] == '\t') {
			append(&out, Indexed_Symbol{
				name        = strings.clone(name, allocator),
				insert_text = strings.clone(name, allocator),
				detail      = strings.clone("enum", allocator),
				kind        = .Type_Sym,
			})
			if strings.index_byte(rhs, '{') >= 0 && strings.index_byte(rhs, '}') < 0 {
				in_enum = name
			}
		} else if strings.has_prefix(rhs, "union") && (len(rhs) == 5 || rhs[5] == '{' || rhs[5] == ' ' || rhs[5] == '\t') {
			append(&out, Indexed_Symbol{
				name        = strings.clone(name, allocator),
				insert_text = strings.clone(name, allocator),
				detail      = strings.clone("union", allocator),
				kind        = .Type_Sym,
			})
		}
	}
	return out[:]
}

Hover_Card_Kind :: enum u8 {
	None           = 0,
	Symbol_Or_Proc = 1,
	Call_Argument  = 2,
}

Hover_Card_Info :: struct {
	kind:          Hover_Card_Kind,
	title:         string, // Signature (sans `-> ret`) for Symbol_Or_Proc, or callee (`hot.bind_action`) for Call_Argument
	param_name:    string, // Call_Argument: parameter name (e.g. `color`, `self`)
	expected_type: string, // Call_Argument: expected Odin type (e.g. `[4]f32`, `Hot_Entity`)
	actual_expr:   string, // Call_Argument: expression passed by caller (e.g. `st.Color`, `self`, `"Jump"`)
	actual_type:   string, // Call_Argument: inferred Odin type of passed expression (`[4]f32`, `string`, `int`, `nil`)
	type_matches:  bool,   // Call_Argument: whether actual_type is compatible with expected_type
	return_type:   string, // Non-empty ONLY for non-void procedures (empty for void!)
	doc:           string, // Concise doc comment (Symbol_Or_Proc)
	summary_text:  string, // Clean plain-text fallback
}

@(private = "file")
_split_sig_return :: proc(sig: string) -> (base_sig: string, ret_type: string) {
	s := strings.trim_space(sig)
	if s == "" do return "", ""
	depth_p := 0
	depth_b := 0
	depth_c := 0
	for i := 0; i + 1 < len(s); i += 1 {
		switch s[i] {
		case '(': depth_p += 1
		case ')': if depth_p > 0 do depth_p -= 1
		case '[': depth_b += 1
		case ']': if depth_b > 0 do depth_b -= 1
		case '{': depth_c += 1
		case '}': if depth_c > 0 do depth_c -= 1
		case '-':
			if depth_p == 0 && depth_b == 0 && depth_c == 0 && s[i + 1] == '>' {
				base := strings.trim_space(s[:i])
				ret  := strings.trim_space(s[i + 2:])
				if ret == "void" do ret = ""
				return base, ret
			}
		}
	}
	return s, ""
}

@(private = "file")
_extract_enclosing_proc_params :: proc(src: string, offset: int, allocator := context.temp_allocator) -> map[string]string {
	res := make(map[string]string, 8, allocator)
	lim := clamp(offset, 0, len(src))
	if lim == 0 do return res
	prefix_src := src[:lim]
	proc_pos := strings.last_index(prefix_src, ":: proc")
	if proc_pos < 0 do return res
	// Search `src[proc_pos:]` (not `prefix_src`) so hovering directly inside the parameter list
	// (`proc(st: ^State, self: hot.Hot_Entity)`) still finds the closing `)` after `offset`!
	rem := src[proc_pos:]
	op := strings.index_byte(rem, '(')
	if op < 0 do return res
	// Find matching ')'
	depth := 0
	cp := -1
	for i := op; i < len(rem); i += 1 {
		if rem[i] == '(' do depth += 1
		else if rem[i] == ')' {
			depth -= 1
			if depth == 0 {
				cp = i
				break
			}
		}
	}
	if cp <= op do return res
	inner := strings.trim_space(rem[op + 1 : cp])
	if inner == "" do return res
	// Split top-level comma params and handle Odin grouped `a, b: T`
	parts := make([dynamic]string, 0, 8, context.temp_allocator)
	p_s := 0
	dp, db, dc := 0, 0, 0
	for i := 0; i < len(inner); i += 1 {
		switch inner[i] {
		case '(': dp += 1
		case ')': if dp > 0 do dp -= 1
		case '[': db += 1
		case ']': if db > 0 do db -= 1
		case '{': dc += 1
		case '}': if dc > 0 do dc -= 1
		case ',':
			if dp == 0 && db == 0 && dc == 0 {
				append(&parts, strings.trim_space(inner[p_s:i]))
				p_s = i + 1
			}
		}
	}
	append(&parts, strings.trim_space(inner[p_s:]))

	for part, pi in parts {
		if part == "" do continue
		if col := strings.index_byte(part, ':'); col > 0 {
			nm := strings.trim_space(part[:col])
			ty := strings.trim_space(part[col + 1:])
			if eq := strings.index_byte(ty, '='); eq >= 0 do ty = strings.trim_space(ty[:eq])
			if nm != "" && ty != "" {
				res[strings.clone(nm, allocator)] = strings.clone(ty, allocator)
			}
		} else {
			// Grouped param `a, b: f32` -> borrow type from next entry with `:`
			nm := strings.trim_space(part)
			for j := pi + 1; j < len(parts); j += 1 {
				if col2 := strings.index_byte(parts[j], ':'); col2 > 0 {
					ty := strings.trim_space(parts[j][col2 + 1:])
					if eq := strings.index_byte(ty, '='); eq >= 0 do ty = strings.trim_space(ty[:eq])
					if nm != "" && ty != "" {
						res[strings.clone(nm, allocator)] = strings.clone(ty, allocator)
					}
					break
				}
			}
		}
	}
	return res
}

@(private = "file")
_parse_param_spec :: proc(params: []string, idx: int) -> (pname: string, ptype: string) {
	if idx < 0 || idx >= len(params) do return "", ""
	raw := strings.trim_space(params[idx])
	if raw == "" do return "", ""
	if col := strings.index_byte(raw, ':'); col > 0 {
		pname = strings.trim_space(raw[:col])
		ptype = strings.trim_space(raw[col + 1:])
		if eq := strings.index_byte(ptype, '='); eq >= 0 {
			ptype = strings.trim_space(ptype[:eq])
		}
		return pname, ptype
	}
	// Grouped parameter (`a, b: f32`) -> scan forward for shared type
	for j := idx + 1; j < len(params); j += 1 {
		if col := strings.index_byte(params[j], ':'); col > 0 {
			ptype = strings.trim_space(params[j][col + 1:])
			if eq := strings.index_byte(ptype, '='); eq >= 0 {
				ptype = strings.trim_space(ptype[:eq])
			}
			return raw, ptype
		}
	}
	// Unnamed type-only parameter (e.g. `proc(f32, bool)`)
	return fmt.tprintf("arg%d", idx), raw
}

@(private = "file")
_strip_pkg_qualifier :: proc(t: string) -> string {
	s := strings.trim_space(t)
	if strings.has_prefix(s, "..") do s = strings.trim_space(s[2:])
	prefix_end := 0
	for prefix_end < len(s) && (s[prefix_end] == '^' || s[prefix_end] == '[' || s[prefix_end] == ']') {
		prefix_end += 1
	}
	if dot := strings.last_index_byte(s[prefix_end:], '.'); dot >= 0 {
		return strings.concatenate({s[:prefix_end], s[prefix_end + dot + 1:]}, context.temp_allocator)
	}
	return s
}

@(private = "file")
_odin_arg_type_compatible :: proc(expected: string, actual: string, expr: string) -> bool {
	exp := strings.trim_space(expected)
	act := strings.trim_space(actual)
	if exp == "" do return true
	if act == "" || act == "unknown" do return true // Don't cry wolf on unresolved complex expressions
	if exp == "any" || exp == "..any" do return true

	if strings.has_prefix(exp, "..") {
		exp = strings.trim_space(exp[2:])
	}
	exp_norm := _strip_pkg_qualifier(exp)
	act_norm := _strip_pkg_qualifier(act)
	if exp_norm == act_norm do return true

	// `nil` / empty argument check
	if act_norm == "nil" {
		if strings.trim_space(expr) == "" do return false
		if strings.has_prefix(exp_norm, "^") || strings.has_prefix(exp_norm, "[]") ||
		   strings.has_prefix(exp_norm, "[dynamic]") || strings.has_prefix(exp_norm, "map[") ||
		   strings.has_prefix(exp_norm, "proc") || exp_norm == "rawptr" || exp_norm == "cstring" || exp_norm == "any" {
			return true
		}
		return false
	}

	// Odin untyped string literal compatibility (`string` <-> `cstring`)
	if act_norm == "string" && (exp_norm == "cstring" || exp_norm == "string") {
		return true
	}
	// Odin untyped integer literal converts cleanly to any integer or float scalar!
	if act_norm == "int" || act_norm == "untyped int" {
		switch exp_norm {
		case "int", "uint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "uintptr", "f32", "f64":
			return true
		}
	}
	// Odin untyped float literal converts cleanly to `f32` or `f64`
	if act_norm == "untyped float" {
		return exp_norm == "f32" || exp_norm == "f64"
	}
	// Color / Vec4 aliases
	if (exp_norm == "[4]f32" && act_norm == "Color") || (exp_norm == "Color" && act_norm == "[4]f32") {
		return true
	}
	return false
}

@(private = "file")
_infer_arg_expr_type :: proc(
	src:         string,
	offset:      int,
	val_expr:    string,
	expected:    string,
	buf_syms:    []Indexed_Symbol,
	pkg_syms:    []Indexed_Symbol,
	pins:        []Scoped_Pin_Badge,
	proc_params: map[string]string,
	allocator := context.temp_allocator,
	depth:       int = 0,
) -> string {
	if depth > 12 do return "unknown"
	e := strings.trim_space(val_expr)
	if e == "" || e == "nil" do return "nil"
	if e == "true" || e == "false" do return "bool"
	if e[0] == '"' || e[0] == '`' do return "string"
	if e[0] == '\'' do return "rune"

	// Implicit enum shorthand `.Variant` (e.g. `.Pressed`)
	if e[0] == '.' && len(e) > 1 {
		vname := e[1:]
		exp_clean := _strip_pkg_qualifier(expected)
		if exp_clean != "" {
			for cf in engine.proc_catalog_find_type_fields(exp_clean, "", context.temp_allocator) {
				if cf.name == vname do return strings.clone(exp_clean, allocator)
			}
			for s in buf_syms {
				if s.kind == .Field && s.receiver == exp_clean && s.name == vname do return strings.clone(exp_clean, allocator)
			}
		}
		// Check if it belongs to a different enum
		for s in buf_syms {
			if s.kind == .Field && s.name == vname && s.receiver != "" do return strings.clone(s.receiver, allocator)
		}
		return "enum"
	}

	// Numeric literal (`10`, `-42`, `3.14`, `0xFF`)
	{
		ns := e
		if len(ns) > 1 && (ns[0] == '-' || ns[0] == '+') do ns = ns[1:]
		if len(ns) > 0 && ns[0] >= '0' && ns[0] <= '9' {
			is_num := true
			has_dot := false
			for ci in 0 ..< len(ns) {
				ch := ns[ci]
				if ch == '.' || ch == 'e' || ch == 'E' {
					has_dot = true
				} else if !((ch >= '0' && ch <= '9') || ch == '_' || ch == 'x' || ch == 'X' || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')) {
					is_num = false
					break
				}
			}
			if is_num do return has_dot ? "untyped float" : "int"
		}
	}

	// Composite literal (`[4]f32{...}`, `hot.Hot_Entity{}`, `MyStruct{...}`)
	if ob := strings.index_byte(e, '{'); ob > 0 && strings.has_suffix(e, "}") {
		ty_head := strings.trim_space(e[:ob])
		if ty_head != "" do return strings.clone(ty_head, allocator)
	}

	// Cast or call expression (`f32(3)`, `hot.self()`, `hot.get_pos(self)`)
	if op := strings.index_byte(e, '('); op > 0 && strings.has_suffix(e, ")") {
		head := strings.trim_space(e[:op])
		switch head {
		case "f32", "f64", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "int", "uint", "bool", "string", "cstring", "rawptr", "uintptr":
			return strings.clone(head, allocator)
		}
		cal_rec := ""
		cal_fn  := head
		if dot := strings.last_index_byte(head, '.'); dot > 0 {
			cal_rec = strings.trim_space(head[:dot])
			cal_fn  = strings.trim_space(head[dot + 1:])
		}
		ovs := collect_call_overloads(cal_fn, cal_rec, buf_syms, pkg_syms, context.temp_allocator)
		if len(ovs) > 0 {
			_, ret := _split_sig_return(ovs[0])
			if ret != "" do return strings.clone(ret, allocator)
			return "void"
		}
	}

	// Address-of `&x`
	if e[0] == '&' && len(e) > 1 {
		inner := _infer_arg_expr_type(src, offset, e[1:], "", buf_syms, pkg_syms, pins, proc_params, context.temp_allocator, depth + 1)
		if inner != "" && inner != "unknown" && inner != "nil" {
			return fmt.aprintf("^%s", inner, allocator = allocator)
		}
	}

	// Selector expression (`st.Color`, `pos.x`)
	if dot := strings.last_index_byte(e, '.'); dot > 0 && dot + 1 < len(e) {
		base_e := strings.trim_space(e[:dot])
		fld    := strings.trim_space(e[dot + 1:])
		base_t := _infer_arg_expr_type(src, offset, base_e, "", buf_syms, pkg_syms, pins, proc_params, context.temp_allocator, depth + 1)
		base_clean := _clean_type_name(base_t)
		if vdim := _is_vec_like_type(base_clean); vdim >= 2 {
			switch fld {
			case "x", "y", "z", "w", "r", "g", "b", "a": return "f32"
			case "xy", "rg": return "[2]f32"
			case "xyz", "rgb": return "[3]f32"
			}
		}
		if base_clean != "" {
			for s in buf_syms {
				if s.kind == .Field && s.receiver == base_clean && s.name == fld && s.detail != "" {
					return strings.clone(s.detail, allocator)
				}
			}
			for s in pkg_syms {
				if s.kind == .Field && s.receiver == base_clean && s.name == fld && s.detail != "" {
					return strings.clone(s.detail, allocator)
				}
			}
			for cf in engine.proc_catalog_find_type_fields(base_clean, "", context.temp_allocator) {
				if cf.name == fld && cf.odin_type != "" {
					return strings.clone(cf.odin_type, allocator)
				}
			}
		}
		// Blueprint `st.<Var>` / `bp.<Var>` fallback via `_ac.bp_vars`
		if base_e == "st" || base_e == "bp" || base_e == "self" || base_clean == "State" {
			sync.mutex_lock(&_ac.mu)
			defer sync.mutex_unlock(&_ac.mu)
			for bv in _ac.bp_vars {
				if bv.name == fld && bv.odin_type != "" {
					return strings.clone(bv.odin_type, allocator)
				}
			}
		}
	}

	// Simple identifier: enclosing proc params -> pins -> local_types -> bp_vars -> buf_syms
	if is_ident_only := true; len(e) > 0 {
		for ci in 0 ..< len(e) {
			if !is_odin_ident_char(e[ci]) { is_ident_only = false; break }
		}
		if is_ident_only {
			if pt, ok_p := proc_params[e]; ok_p && pt != "" {
				return strings.clone(pt, allocator)
			}
			for pin in pins {
				if pin.name == e && pin.odin_type != "" {
					return strings.clone(pin.odin_type, allocator)
				}
			}
			// Quick local declaration scan inside enclosing proc (`x := <expr>` or `x: <Type>`)
			lim := clamp(offset, 0, len(src))
			if proc_pos := strings.last_index(src[:lim], ":: proc"); proc_pos >= 0 {
				body_seg := src[proc_pos:lim]
				for raw_ln in strings.split_lines(body_seg, context.temp_allocator) {
					tl := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
					if !strings.has_prefix(tl, e) || len(tl) <= len(e) do continue
					rest := strings.trim_space(tl[len(e):])
					if strings.has_prefix(rest, ":=") {
						rhs := strings.trim_space(rest[2:])
						if rhs != "" && rhs != e {
							return _infer_arg_expr_type(src, proc_pos, rhs, "", buf_syms, pkg_syms, pins, proc_params, allocator, depth + 1)
						}
					} else if strings.has_prefix(rest, ":") && !strings.has_prefix(rest, "::") {
						ty := strings.trim_space(rest[1:])
						if eq := strings.index_byte(ty, '='); eq >= 0 do ty = strings.trim_space(ty[:eq])
						if ty != "" do return strings.clone(ty, allocator)
					}
				}
			}
			sync.mutex_lock(&_ac.mu)
			defer sync.mutex_unlock(&_ac.mu)
			for bv in _ac.bp_vars {
				if bv.name == e && bv.odin_type != "" {
					return strings.clone(bv.odin_type, allocator)
				}
			}
		}
	}
	return "unknown"
}

@(private = "file")
_find_enclosing_call_for_hover :: proc(
	src:    string,
	offset: int,
	allocator := context.temp_allocator,
) -> (tip: Call_Tip_Info, open_paren_at: int, ok: bool) {
	pos := clamp(offset, 0, len(src))
	if pos <= 0 do return {}, -1, false

	// Walk outward up to 3 enclosing `(` so hovering `3` inside `hot.print(..., f32(3))`
	// skips the type cast `f32(` and resolves the real enclosing call `hot.print(...)`!
	scan_from := pos
	for attempt := 0; attempt < 3 && scan_from > 0; attempt += 1 {
		depth_p, depth_b, depth_c := 0, 0, 0
		ls := scan_from
		for ls > 0 && src[ls - 1] != '\n' do ls -= 1
		in_str := false
		for si := ls; si < scan_from; si += 1 {
			if src[si] == '"' && (si == ls || src[si - 1] != '\\') do in_str = !in_str
		}
		found_op := -1
		min_scan := max(scan_from - 320, 0)
		for i := scan_from - 1; i >= min_scan; i -= 1 {
			c := src[i]
			if c == '"' && (i == 0 || src[i - 1] != '\\') {
				in_str = !in_str
				continue
			}
			if in_str do continue
			switch c {
			case ')': depth_p += 1
			case ']': depth_b += 1
			case '}': depth_c += 1
			case '[': if depth_b > 0 do depth_b -= 1
			case '{':
				if depth_c > 0 do depth_c -= 1
				else do return {}, -1, false
			case ';':
				if depth_p == 0 && depth_b == 0 && depth_c == 0 do return {}, -1, false
			case '(':
				if depth_p > 0 do depth_p -= 1
				else {
					found_op = i
					break
				}
			}
			if found_op >= 0 do break
		}
		if found_op <= 0 do return {}, -1, false
		if ct, has_ct := extract_call_tip_info(src, found_op + 1, allocator); has_ct {
			return ct, found_op, true
		}
		scan_from = found_op
	}
	return {}, -1, false
}

@(private = "file")
_format_cbor_entity_hover :: proc(
	ent:       intel.Resolved_Entity,
	src:       string,
	ident:     string,
	allocator: runtime.Allocator,
) -> (card: Hover_Card_Info, ok: bool) {
	if ent.name == "" && ent.type_str == "" do return {}, false
	sb := strings.builder_make(0, 256, context.temp_allocator)
	title := ent.name
	#partial switch ent.kind {
	case .Procedure, .Group:
		if ent.type_str != "" {
			title = fmt.tprintf("%s :: %s", ent.name, ent.type_str)
		}
	case .Type:
		if ent.type_str != "" {
			title = fmt.tprintf("%s :: %s", ent.name, ent.type_str)
		}
	case .Constant:
		if ent.const_value != "" && ent.type_str != "" {
			title = fmt.tprintf("%s: %s : %s", ent.name, ent.type_str, ent.const_value)
		} else if ent.const_value != "" {
			title = fmt.tprintf("%s :: %s", ent.name, ent.const_value)
		} else if ent.type_str != "" {
			title = fmt.tprintf("%s: %s", ent.name, ent.type_str)
		}
	case .Parameter:
		title = ent.type_str != "" ? fmt.tprintf("param %s: %s", ent.name, ent.type_str) : fmt.tprintf("param %s", ent.name)
	case .Field:
		title = ent.type_str != "" ? fmt.tprintf("field %s: %s", ent.name, ent.type_str) : fmt.tprintf("field %s", ent.name)
	case .Import:
		title = ent.pkg != "" ? fmt.tprintf("import %s \"%s\"", ent.name, ent.pkg) : fmt.tprintf("import %s", ent.name)
	case:
		if ent.type_str != "" {
			title = fmt.tprintf("%s: %s", ent.name, ent.type_str)
		}
	}
	base_s, ret_t := _split_sig_return(title)
	strings.write_string(&sb, base_s)
	if ret_t != "" {
		fmt.sbprintf(&sb, "\nreturns %s", ret_t)
	}
	if ent.pkg != "" && ent.kind != .Import {
		fmt.sbprintf(&sb, "\npackage %s", ent.pkg)
	}
	if ent.align > 0 && ent.size > 0 {
		fmt.sbprintf(&sb, "\nlayout: size = %d bytes, align = %d bytes", ent.size, ent.align)
		max_f := min(len(ent.fields), 12)
		if max_f > 0 {
			strings.write_string(&sb, "\nfields:")
			for fi in 0 ..< max_f {
				fld := ent.fields[fi]
				fmt.sbprintf(&sb, " %s@+%d", fld.name, fld.offset)
				if fi + 1 < max_f do strings.write_byte(&sb, ',')
			}
			if len(ent.fields) > max_f {
				fmt.sbprintf(&sb, " (+%d more)", len(ent.fields) - max_f)
			}
		}
	}
	doc := extract_odin_proc_doc_comment(src, ident, context.temp_allocator)
	if doc != "" {
		fmt.sbprintf(&sb, "\n%s", doc)
	}
	return Hover_Card_Info{
		kind         = .Symbol_Or_Proc,
		title        = strings.clone(base_s, allocator),
		return_type  = ret_t != "" ? strings.clone(ret_t, allocator) : "",
		doc          = doc != "" ? strings.clone(doc, allocator) : "",
		summary_text = strings.clone(strings.to_string(sb), allocator),
	}, true
}

// Context-aware hover card resolver:
//   - Hovering a procedure name (`hot.bind_action` before `(`) -> `.Symbol_Or_Proc` (signature + subtle non-void return + doc)
//   - Hovering inside call arguments (`self`, `"Jump"`, `f32(3)`, `st.Color`, `nil`) -> `.Call_Argument` (Expected vs Actual!)
//   - Hovering any other identifier -> `.Symbol_Or_Proc` (compiler CBOR entity with exact type/const/layout -> enclosing proc param -> pin -> local -> catalog/buffer symbol)
resolve_hover_card_at_offset :: proc(
	src:         string,
	offset:      int,
	pins:        []Scoped_Pin_Badge = nil,
	allocator   := context.temp_allocator,
	active_file: string = "",
) -> (card: Hover_Card_Info, ok: bool) {
	if len(src) == 0 || offset < 0 || offset >= len(src) do return {}, false

	// Inspect identifier under `offset` (if any) and whether it is immediately followed by `(`
	ident := ""
	rec   := ""
	is_call_callee := false
	is_ident_hit   := false
	if is_odin_ident_char(src[offset]) {
		s0 := offset
		for s0 > 0 && is_odin_ident_char(src[s0 - 1]) do s0 -= 1
		e0 := offset + 1
		for e0 < len(src) && is_odin_ident_char(src[e0]) do e0 += 1
		if e0 > s0 && !(src[s0] >= '0' && src[s0] <= '9') {
			ident = src[s0:e0]
			rec   = extract_dot_receiver_before(src, s0)
			is_ident_hit = true
			aft := e0
			for aft < len(src) && (src[aft] == ' ' || src[aft] == '\t') do aft += 1
			if aft < len(src) && src[aft] == '(' {
				is_call_callee = true
			}
		}
	}

	// Snapshot fast top-decl symbols once for both branches
	buf_syms := scan_buffer_top_decls_fast(src, context.temp_allocator)
	pkg_syms: []Indexed_Symbol = nil

	// 1. Hovering a procedure name directly before `(` (e.g. `bind_action` in `hot.bind_action(...)` or `self` in `hot.self()`)
	if is_ident_hit && is_call_callee {
		// Type cast builtins like `f32(3)` inside an outer call should fall through to Call_Argument!
		is_primitive_cast := ident == "f32" || ident == "f64" || ident == "i8" || ident == "i16" || ident == "i32" || ident == "i64" ||
		                     ident == "u8" || ident == "u16" || ident == "u32" || ident == "u64" || ident == "int" || ident == "uint" ||
		                     ident == "bool" || ident == "string" || ident == "cstring" || ident == "rawptr"
		if !is_primitive_cast {
			ovs := collect_call_overloads(ident, rec, buf_syms, pkg_syms, context.temp_allocator)
			sig := len(ovs) > 0 ? ovs[0] : ""
			doc := extract_odin_proc_doc_comment(src, ident, context.temp_allocator)
			if ce, ok_ce := engine.proc_catalog_find_entry(rec, ident, context.temp_allocator); ok_ce {
				if sig == "" do sig = ce.sig
				if doc == "" do doc = ce.doc
			}
			if sig == "" {
				sig = resolve_symbol_hover_info(ident, rec, pins, context.temp_allocator)
			}
			if sig != "" {
				base_sig, ret_t := _split_sig_return(sig)
				sum := base_sig
				if ret_t != "" {
					sum = fmt.tprintf("%s\nreturns %s", sum, ret_t)
				}
				if doc != "" && !strings.contains(sum, doc) {
					sum = fmt.tprintf("%s\n%s", sum, doc)
				}
				return Hover_Card_Info{
					kind         = .Symbol_Or_Proc,
					title        = strings.clone(base_sig, allocator),
					return_type  = ret_t != "" ? strings.clone(ret_t, allocator) : "",
					doc          = doc != "" ? strings.clone(doc, allocator) : "",
					summary_text = strings.clone(sum, allocator),
				}, true
			}
		}
	}

	// 2. Hovering inside a call's `( ... )` argument list -> JetBrains Expected-vs-Actual Call_Argument card!
	if src[offset] != '(' && src[offset] != ')' {
		if tip, op_at, has_call := _find_enclosing_call_for_hover(src, offset, context.temp_allocator); has_call && op_at >= 0 && offset > op_at {
			// Scan forward from `op_at + 1` to locate every top-level argument span `[s, e]` and closing `)`
			Arg_Span :: struct { s, e: int }
			spans := make([dynamic]Arg_Span, 0, 8, context.temp_allocator)
			cur_s := op_at + 1
			dp, db, dc := 0, 0, 0
			in_str := false
			close_at := -1
			max_fwd := min(len(src), op_at + 512)
			for i := op_at + 1; i < max_fwd; i += 1 {
				c := src[i]
				if c == '"' && (i == 0 || src[i - 1] != '\\') {
					in_str = !in_str
					continue
				}
				if in_str do continue
				if c == '\n' && dp == 0 && db == 0 && dc == 0 {
					// Keep scanning across multi-line call args unless we hit a statement terminator
					continue
				}
				switch c {
				case '(': dp += 1
				case '[': db += 1
				case '{': dc += 1
				case ']': if db > 0 do db -= 1
				case '}': if dc > 0 do dc -= 1
				case ')':
					if dp > 0 {
						dp -= 1
					} else {
						append(&spans, Arg_Span{cur_s, i})
						close_at = i
					}
				case ',':
					if dp == 0 && db == 0 && dc == 0 {
						append(&spans, Arg_Span{cur_s, i})
						cur_s = i + 1
					}
				}
				if close_at >= 0 do break
			}
			if close_at < 0 {
				// Unclosed call (user still typing): clamp end to line end
				le := offset
				for le < len(src) && src[le] != '\n' do le += 1
				append(&spans, Arg_Span{cur_s, le})
				close_at = le
			}

			if offset < close_at && len(spans) > 0 {
				hit_idx := -1
				for sp, si in spans {
					if offset >= sp.s && offset <= sp.e {
						hit_idx = si
						break
					}
				}
				if hit_idx >= 0 {
					raw_arg := strings.trim_space(src[spans[hit_idx].s : spans[hit_idx].e])
					named_p := ""
					val_expr := raw_arg
					// Detect Odin named call arg `param = expr` (ignoring `==`, `!=`, `<=`, `>=`, `:=`)
					{
						dp2, db2, dc2 := 0, 0, 0
						in_s2 := false
						for i := 0; i < len(raw_arg); i += 1 {
							c := raw_arg[i]
							if c == '"' && (i == 0 || raw_arg[i - 1] != '\\') { in_s2 = !in_s2; continue }
							if in_s2 do continue
							switch c {
							case '(': dp2 += 1
							case ')': if dp2 > 0 do dp2 -= 1
							case '[': db2 += 1
							case ']': if db2 > 0 do db2 -= 1
							case '{': dc2 += 1
							case '}': if dc2 > 0 do dc2 -= 1
							case '=':
								if dp2 == 0 && db2 == 0 && dc2 == 0 {
									prev_c := i > 0 ? raw_arg[i - 1] : byte(0)
									next_c := i + 1 < len(raw_arg) ? raw_arg[i + 1] : byte(0)
									if prev_c != '!' && prev_c != '<' && prev_c != '>' && prev_c != ':' && prev_c != '=' && next_c != '=' {
										cand_n := strings.trim_space(raw_arg[:i])
										if len(cand_n) > 0 && is_odin_ident_char(cand_n[0]) {
											named_p  = cand_n
											val_expr = strings.trim_space(raw_arg[i + 1:])
										}
										break
									}
								}
							}
						}
					}

					// Match expected param (by name if named arg, else positional index)
					param_idx := hit_idx
					if named_p != "" {
						for _, pi in tip.params {
							pn, _ := _parse_param_spec(tip.params, pi)
							if pn == named_p {
								param_idx = pi
								break
							}
						}
					}
					exp_name, exp_type := _parse_param_spec(tip.params, param_idx)
					if exp_name == "" && len(tip.params) > 0 {
						// Check variadic tail `..T`
						last_n, last_t := _parse_param_spec(tip.params, len(tip.params) - 1)
						if strings.has_prefix(last_t, "..") {
							exp_name = last_n
							exp_type = last_t
						}
					}
					if exp_name != "" || exp_type != "" {
						proc_params := _extract_enclosing_proc_params(src, offset, context.temp_allocator)
						act_type := _infer_arg_expr_type(src, offset, val_expr, exp_type, buf_syms, pkg_syms, pins, proc_params, context.temp_allocator)
						matches  := _odin_arg_type_compatible(exp_type, act_type, val_expr)
						_, ret_t := _split_sig_return(tip.signature)
						callee_disp := tip.receiver != "" ? fmt.tprintf("%s.%s", tip.receiver, tip.callee) : tip.callee
						shown_expr  := val_expr != "" ? val_expr : "nil"
						line1 := exp_type != "" \
							? fmt.tprintf("%s: %s  <-  %s (%s)%s", exp_name, exp_type, shown_expr, act_type, matches ? "" : "  [type mismatch]") \
							: fmt.tprintf("%s  <-  %s (%s)", exp_name, shown_expr, act_type)
						line2 := ret_t != "" \
							? fmt.tprintf("in %s(...)  -> returns %s", callee_disp, ret_t) \
							: fmt.tprintf("in %s(...)", callee_disp)
						return Hover_Card_Info{
							kind          = .Call_Argument,
							title         = strings.clone(callee_disp, allocator),
							param_name    = strings.clone(exp_name, allocator),
							expected_type = strings.clone(exp_type, allocator),
							actual_expr   = strings.clone(shown_expr, allocator),
							actual_type   = strings.clone(act_type, allocator),
							type_matches  = matches,
							return_type   = ret_t != "" ? strings.clone(ret_t, allocator) : "",
							summary_text  = fmt.aprintf("%s\n%s", line1, line2, allocator = allocator),
						}, true
					}
				}
			}
		}
	}

	// 3. Regular symbol / variable / declaration hover outside call arguments
	if is_ident_hit {
		// 3a. Compiler ground-truth binary CBOR semantics (`-export-semantics:cbor`):
		//     exact resolved type, constant value, and struct `size`/`align`/field byte offsets!
		if active_file != "" {
			if cbor_ent, _, cbor_ok := intel.semantics_entity_at(get_compiler_semantics_store(), active_file, src, offset, context.temp_allocator); cbor_ok {
				if cbor_card, cok := _format_cbor_entity_hover(cbor_ent, src, ident, allocator); cok {
					return cbor_card, true
				}
			}
		}
		// 3b. Primary AST hover via `odin_intel` for BOTH qualified (`a.b[i].c().field`) AND unqualified symbols!
		if odin_source_has_package_decl(src) {
			if ast_card, aok := query_odin_intel_hover_card(src, offset, active_file, allocator); aok {
				return ast_card, true
			}
		}
		// Check enclosing proc parameter FIRST so `self: hot.Hot_Entity` never collides with `hot.self()`!
		if rec == "" {
			proc_params := _extract_enclosing_proc_params(src, offset, context.temp_allocator)
			if pt, ok_p := proc_params[ident]; ok_p && pt != "" {
				sum := fmt.tprintf("param %s: %s", ident, pt)
				return Hover_Card_Info{
					kind         = .Symbol_Or_Proc,
					title        = strings.clone(sum, allocator),
					summary_text = strings.clone(sum, allocator),
				}, true
			}
		}
		// Check local buffer symbols (`On_jumpPressed`, `State`, struct fields) before global catalog
		for s in buf_syms {
			if s.name == ident && (s.receiver == rec || (rec == "" && s.receiver == "")) {
				base_s, ret_t := _split_sig_return(s.detail)
				title := s.kind == .Procedure ? fmt.tprintf("%s :: %s", s.name, base_s) : fmt.tprintf("%s: %s", s.name, base_s)
				doc := extract_odin_proc_doc_comment(src, ident, context.temp_allocator)
				sum := title
				if ret_t != "" do sum = fmt.tprintf("%s\nreturns %s", sum, ret_t)
				if doc != "" do sum = fmt.tprintf("%s\n%s", sum, doc)
				return Hover_Card_Info{
					kind         = .Symbol_Or_Proc,
					title        = strings.clone(title, allocator),
					return_type  = ret_t != "" ? strings.clone(ret_t, allocator) : "",
					doc          = doc != "" ? strings.clone(doc, allocator) : "",
					summary_text = strings.clone(sum, allocator),
				}, true
			}
		}
		base_info := resolve_symbol_hover_info(ident, rec, pins, context.temp_allocator)
		doc_str   := extract_odin_proc_doc_comment(src, ident, context.temp_allocator)
		if base_info != "" || doc_str != "" {
			// Split optional ` — <doc>` embedded by `resolve_symbol_hover_info`
			sig_part := base_info
			if dash := strings.index(base_info, " — "); dash >= 0 {
				sig_part = strings.trim_space(base_info[:dash])
				if doc_str == "" do doc_str = strings.trim_space(base_info[dash + len(" — "):])
			}
			base_s, ret_t := _split_sig_return(sig_part)
			sum := base_s != "" ? base_s : ident
			if ret_t != "" do sum = fmt.tprintf("%s\nreturns %s", sum, ret_t)
			if doc_str != "" && !strings.contains(sum, doc_str) do sum = fmt.tprintf("%s\n%s", sum, doc_str)
			return Hover_Card_Info{
				kind         = .Symbol_Or_Proc,
				title        = strings.clone(base_s != "" ? base_s : ident, allocator),
				return_type  = ret_t != "" ? strings.clone(ret_t, allocator) : "",
				doc          = doc_str != "" ? strings.clone(doc_str, allocator) : "",
				summary_text = strings.clone(sum, allocator),
			}, true
		}
	}

	return {}, false
}
