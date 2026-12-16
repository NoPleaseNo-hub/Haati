package engine

// Non-destructive `.odin` AST byte-span patcher & declaration inspector (preserves comments and untouched code).

import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:strings"
import "haati:engine/core"
import hot "haati:engine/hot_api"

// =============================================================================
// Non-Destructive AST Byte-Span Patcher (Preserves Comments & Untouched Code!)
// =============================================================================

@(private = "file")
_bodin_safe_parse_into :: proc(arena: ^mem.Dynamic_Arena, src, filename: string) -> (f: ast.File, safe_src: string, ok: bool) {
	a_alloc := mem.dynamic_arena_allocator(arena)
	s, depth_ok := odin_prepare_src_for_safe_parse(src, filename, a_alloc, _silent_b2_parse_err)
	if !depth_ok do return {}, "", false
	f = ast.File{src = s, fullpath = filename}
	p := parser.Parser{err = _silent_b2_parse_err, warn = _silent_b2_parse_err, flags = {.Optional_Semicolons}}
	prev_a := context.allocator
	context.allocator = a_alloc
	_ = parser.parse_file(&p, &f)
	context.allocator = prev_a
	return f, s, true
}

@(private = "file")
_bodin_find_decl_span :: proc(f: ^ast.File, safe_src, decl_name: string) -> (start_off, end_off: int, found: bool) {
	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name != decl_name do continue
		start_off = vd.pos.offset
		for a in vd.attributes {
			if a != nil && a.pos.offset < start_off {
				start_off = a.pos.offset
			}
		}
		end_off = vd.end.offset
		start_off = clamp(start_off, 0, len(safe_src))
		end_off   = clamp(end_off, start_off, len(safe_src))
		return start_off, end_off, true
	}
	return 0, 0, false
}

// Replaces ONLY the named top-level `struct` / `enum` / `proc` declaration (including any
// leading `@(...)` attributes) inside `existing_odin`, leaving all comments, imports, and
// untouched procs byte-for-byte intact. Appends cleanly at the bottom if not found.
vg_patch_odin_decl_non_destructive :: proc(
	existing_odin:    string,
	decl_name:        string,
	replacement_decl: string,
	allocator := context.temp_allocator,
) -> (patched: string, found_and_replaced: bool) {
	if strings.trim_space(existing_odin) == "" {
		return strings.clone(replacement_decl, allocator), false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, safe_src, parsed := _bodin_safe_parse_into(&arena, existing_odin, "patch.odin")
	if parsed {
		if start_off, end_off, found := _bodin_find_decl_span(&f, safe_src, decl_name); found {
			src_out := len(safe_src) == len(existing_odin) ? existing_odin : safe_src
			rep := strings.trim_space(replacement_decl)
			return strings.concatenate({src_out[:start_off], rep, src_out[end_off:]}, allocator), true
		}
	}

	// Not found -> append cleanly at the bottom without disturbing anything above
	base := strings.trim_right_space(existing_odin)
	rep  := strings.trim_space(replacement_decl)
	return strings.concatenate({base, "\n\n", rep, "\n"}, allocator), false
}

// Removes ONLY the named top-level `struct` / `enum` / `proc` declaration (including its leading
// `@(...)` attributes and trailing blank separator) from `existing_odin`, leaving `package`,
// `import`, `State`, comments, and every other declaration byte-for-byte intact!
vg_remove_odin_decl_non_destructive :: proc(
	existing_odin: string,
	decl_name:     string,
	allocator := context.temp_allocator,
) -> (patched: string, removed: bool) {
	if strings.trim_space(existing_odin) == "" || decl_name == "" {
		return strings.clone(existing_odin, allocator), false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, safe_src, parsed := _bodin_safe_parse_into(&arena, existing_odin, "remove.odin")
	if !parsed do return strings.clone(existing_odin, allocator), false

	if start_off, end_off, found := _bodin_find_decl_span(&f, safe_src, decl_name); found {
		// Expand backward to start of line if only whitespace precedes the declaration
		line_s := start_off
		for line_s > 0 && (safe_src[line_s - 1] == ' ' || safe_src[line_s - 1] == '\t') {
			line_s -= 1
		}
		if line_s == 0 || safe_src[line_s - 1] == '\n' {
			start_off = line_s
		}

		// Consume up to 2 trailing newlines so we don't leave giant blank gaps
		nls := 0
		for end_off < len(safe_src) && nls < 2 {
			if end_off + 1 < len(safe_src) && safe_src[end_off] == '\r' && safe_src[end_off + 1] == '\n' {
				end_off += 2
				nls += 1
			} else if safe_src[end_off] == '\n' {
				end_off += 1
				nls += 1
			} else {
				break
			}
		}

		src_out := len(safe_src) == len(existing_odin) ? existing_odin : safe_src
		before := src_out[:start_off]
		after  := src_out[end_off:]
		if strings.trim_space(after) == "" {
			before = strings.trim_right(before, " \t\r\n")
			return strings.concatenate({before, "\n"}, allocator), true
		}
		return strings.concatenate({before, after}, allocator), true
	}
	return strings.clone(existing_odin, allocator), false
}

// Lists all top-level event procedure names in `existing_odin` (`@(event = "...")` declarations
// plus conventional lifecycle hooks `on_init`, `on_tick`, `on_destroy`, `on_trigger`).
vg_list_odin_event_decl_names :: proc(
	existing_odin: string,
	allocator := context.temp_allocator,
) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	if strings.trim_space(existing_odin) == "" do return out[:]

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, safe_src, parsed := _bodin_safe_parse_into(&arena, existing_odin, "events.odin")
	if !parsed do return out[:]

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id do continue
		if _, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit); !is_pl do continue

		_, _, ev_k := _extract_decl_attr(vd.attributes[:], safe_src)
		if ev_k == "" {
			switch id.name {
			case "on_init", "on_tick", "on_destroy", "on_trigger", "on_hit", "on_overlap_enter", "on_overlap_exit":
				ev_k = id.name
			}
		}
		if ev_k != "" {
			append(&out, strings.clone(id.name, allocator))
		}
	}
	return out[:]
}

// Replaces ONLY the `{ ... }` block interior of the named top-level `proc` declaration
// inside `existing_odin`, preserving leading doc comments (`/* ... */` / `//`),
// `@(...)` attributes, calling conventions (`proc "c"`), `$T` generic parameters, and signature byte-for-byte.
vg_patch_odin_proc_body_only :: proc(
	existing_odin: string,
	decl_name:     string,
	new_body:      string,
	allocator := context.temp_allocator,
) -> (patched: string, ok: bool) {
	if strings.trim_space(existing_odin) == "" || decl_name == "" {
		return strings.clone(existing_odin, allocator), false
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, safe_src, parsed := _bodin_safe_parse_into(&arena, existing_odin, "patch_body.odin")
	if !parsed do return strings.clone(existing_odin, allocator), false

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, is_id := vd.names[0].derived_expr.(^ast.Ident)
		if !is_id || id.name != decl_name do continue
		pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit)
		if !is_pl || pl.body == nil do continue
		blk, ok_b := pl.body.derived_stmt.(^ast.Block_Stmt)
		if !ok_b do continue

		b_start := clamp(blk.open.offset + 1, 0, len(safe_src))
		b_end   := clamp(blk.close.offset, b_start, len(safe_src))

		body_b := strings.builder_make(0, len(new_body) + 32, context.temp_allocator)
		trimmed := strings.trim(new_body, "\r\n")
		if strings.trim_space(trimmed) == "" {
			strings.write_byte(&body_b, '\n')
		} else {
			strings.write_byte(&body_b, '\n')
			in_raw_bt := false
			for raw_ln in strings.split_lines(trimmed, context.temp_allocator) {
				ln := strings.trim_suffix(raw_ln, "\r")
				if in_raw_bt {
					// Inside a multiline raw backtick string: NEVER inject `\t` or strip trailing spaces!
					strings.write_string(&body_b, ln)
					strings.write_byte(&body_b, '\n')
				} else if strings.trim_space(ln) == "" {
					strings.write_byte(&body_b, '\n')
				} else {
					strings.write_byte(&body_b, '\t')
					strings.write_string(&body_b, strings.trim_right(ln, " \t"))
					strings.write_byte(&body_b, '\n')
				}
				in_raw_bt = core.odin_advance_backtick_state(ln, in_raw_bt)
			}
		}
		src_out := len(safe_src) == len(existing_odin) ? existing_odin : safe_src
		return strings.concatenate({src_out[:b_start], strings.to_string(body_b), src_out[b_end:]}, allocator), true
	}
	return strings.clone(existing_odin, allocator), false
}

// Uniformly strips 1 leading indentation level (`\t` or 4 spaces) outside multiline raw backtick strings.
@(private = "package")
_vg_dedent_proc_body_safe :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim(raw, "\r\n")
	if strings.trim_space(trimmed) == "" do return ""
	sb := strings.builder_make(0, len(trimmed), allocator)
	lines := strings.split_lines(trimmed, context.temp_allocator)
	in_raw_bt := false
	for raw_ln, li in lines {
		ln := strings.trim_suffix(raw_ln, "\r")
		if in_raw_bt {
			strings.write_string(&sb, ln)
		} else {
			if strings.has_prefix(ln, "\t") {
				strings.write_string(&sb, ln[1:])
			} else if strings.has_prefix(ln, "    ") {
				strings.write_string(&sb, ln[4:])
			} else {
				strings.write_string(&sb, ln)
			}
		}
		if li + 1 < len(lines) do strings.write_byte(&sb, '\n')
		in_raw_bt = core.odin_advance_backtick_state(ln, in_raw_bt)
	}
	return strings.to_string(sb)
}

@(private = "file")
_is_liftable_scalar_pin :: #force_inline proc(pt: hot.Hot_Pin_Type) -> bool {
	#partial switch pt {
	case .Float, .Int, .Bool, .I8, .I16, .U8, .U16, .U32:
		return true
	}
	return false
}

@(private = "file")
_is_liftable_vec_pin :: #force_inline proc(pt: hot.Hot_Pin_Type) -> bool {
	#partial switch pt {
	case .Vec2, .Vec3, .Vec4, .Quat:
		return true
	}
	return false
}

@(private = "file")
_is_int_pin_kind :: #force_inline proc(pt: hot.Hot_Pin_Type) -> bool {
	#partial switch pt {
	case .Int, .Int64, .I8, .I16, .U8, .U16, .U32, .U64:
		return true
	}
	return false
}

@(private = "file")
_expr_has_only_int_terms :: proc(expr: ^ast.Expr, g: ^Visual_Graph, state_param, owner_proc: string) -> bool {
	if expr == nil do return false
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _expr_has_only_int_terms(e.expr, g, state_param, owner_proc)
	case ^ast.Unary_Expr:
		return _expr_has_only_int_terms(e.expr, g, state_param, owner_proc)
	case ^ast.Basic_Lit:
		return e.tok.kind == .Integer
	case ^ast.Ident:
		if g != nil {
			if vi := vg_find_var_index(g, e.name); vi >= 0 do return _is_int_pin_kind(g.variables[vi].pin_type)
			if owner_proc != "" {
				if entry := _vg_find_proc_entry_any(g, owner_proc); entry != nil {
					for oi in 2 ..< len(entry.outputs) {
						if entry.outputs[oi].name == e.name do return _is_int_pin_kind(entry.outputs[oi].pin_type)
					}
				}
			}
		}
		return false
	case ^ast.Selector_Expr:
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id && e.field != nil && g != nil {
			is_state := (state_param != "" && id.name == state_param) || id.name == "st" || id.name == "bp" || id.name == "_bp"
			if is_state {
				if vi := vg_find_var_index(g, e.field.name); vi >= 0 do return _is_int_pin_kind(g.variables[vi].pin_type)
			}
		}
		return false
	case ^ast.Binary_Expr:
		return _expr_has_only_int_terms(e.left, g, state_param, owner_proc) &&
		       _expr_has_only_int_terms(e.right, g, state_param, owner_proc)
	}
	return false
}

// Returns true iff `expr` is a simple scalar arithmetic/boolean expression safe for a `.Math_Expr` node
// (rejecting composite literals `{1,2,3}`, string literals, implicit `.Enum`, non-scalar state fields,
// unknown local variables, and arbitrary calls `fn(self)`).
@(private = "package")
_vg_find_proc_entry_any :: proc(g: ^Visual_Graph, owner_proc: string) -> ^VG_Node {
	if g == nil || owner_proc == "" do return nil
	if entry := vg_find_custom_proc_node(g, owner_proc); entry != nil {
		return entry
	}
	for ni := len(g.nodes) - 1; ni >= 0; ni -= 1 {
		en := &g.nodes[ni]
		if en.kind == .Custom_Proc_Entry && en.inline_parent_uid != 0 && (en.owner_proc == owner_proc || en.hot_proc_target == owner_proc) {
			return en
		}
	}
	return nil
}

@(private = "package")
_is_liftable_scalar_expr :: proc(
	expr:           ^ast.Expr,
	g:              ^Visual_Graph    = nil,
	state_param:    string           = "st",
	owner_proc:     string           = "",
	allow_bool_lit: bool             = false,
	local_vars:     ^map[string]bool = nil,
) -> bool {
	if expr == nil do return false
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _is_liftable_scalar_expr(e.expr, g, state_param, owner_proc, allow_bool_lit, local_vars)
	case ^ast.Ident:
		// Check shadowed local variables FIRST (even if named `PI`, `TAU`, `dt`, `E`).
		if local_vars != nil && local_vars^[e.name] {
			return false
		}
		// Reject `nil`, pointers/context/self, or unknown locals that cannot safely fold into Math_Expr!
		switch e.name {
		case "nil", "context", "self":
			return false
		case "true", "false":
			return allow_bool_lit
		case "PI", "TAU", "dt", "E":
			return true
		}
		if g != nil {
			if vi := vg_find_var_index(g, e.name); vi >= 0 {
				v := g.variables[vi]
				return !v.is_array && v.container_kind == .Single && _is_liftable_scalar_pin(v.pin_type)
			}
			if owner_proc != "" {
				if entry := _vg_find_proc_entry_any(g, owner_proc); entry != nil {
					for oi in 2 ..< len(entry.outputs) {
						op := entry.outputs[oi]
						if op.name == e.name {
							return !op.is_array && op.container_kind == .Single && _is_liftable_scalar_pin(op.pin_type)
						}
					}
				}
			}
			// Unknown local variable (e.g. `w`, `hit`, `tmp`) would become an unwired 0.0 pin in Math_Expr!
			return false
		}
		return true
	case ^ast.Basic_Lit:
		if e.tok.kind == .Float {
			// Reject underscore-separated floats that `_lex_math_expr` cannot tokenize.
			return strings.index_byte(e.tok.text, '_') < 0
		}
		if e.tok.kind == .Integer {
			// Reject hex/binary/octal/underscore literals inside compound Math_Expr (handled standalone or kept verbatim).
			t := e.tok.text
			if strings.index_byte(t, '_') >= 0 do return false
			if len(t) >= 2 && t[0] == '0' && (t[1] == 'x' || t[1] == 'X' || t[1] == 'b' || t[1] == 'B' || t[1] == 'o' || t[1] == 'O') {
				return false
			}
			return true
		}
		return false
	case ^ast.Unary_Expr:
		#partial switch e.op.kind {
		case .Add, .Sub:
			return _is_liftable_scalar_expr(e.expr, g, state_param, owner_proc, false, local_vars)
		}
		return false
	case ^ast.Binary_Expr:
		#partial switch e.op.kind {
		case .Quo, .Mod:
			// Math_Expr executes in f32; refuse integer division/modulo so `(5 / 2)` keeps exact integer semantics in VM!
			if _expr_has_only_int_terms(e.left, g, state_param, owner_proc) && _expr_has_only_int_terms(e.right, g, state_param, owner_proc) {
				return false
			}
			return _is_liftable_scalar_expr(e.left, g, state_param, owner_proc, false, local_vars) &&
				_is_liftable_scalar_expr(e.right, g, state_param, owner_proc, false, local_vars)
		case .Add, .Sub, .Mul, .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Cmp_Eq, .Not_Eq:
			return _is_liftable_scalar_expr(e.left, g, state_param, owner_proc, false, local_vars) &&
				_is_liftable_scalar_expr(e.right, g, state_param, owner_proc, false, local_vars)
		}
		return false
	case ^ast.Selector_Expr:
		// Allow scalar `st.field`, VM-supported `math.{PI,TAU,E}`, or vector components `.x/.y/.z/.w/.r/.g/.b/.a` on known vector vars/params.
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id && e.field != nil {
			if id.name == "math" {
				switch e.field.name {
				case "PI", "TAU", "E":
					return true
				}
				return false
			}
			is_state_ref := (state_param != "" && id.name == state_param) || id.name == "st" || id.name == "bp" || id.name == "_bp"
			if is_state_ref {
				if g == nil do return true
				if vi := vg_find_var_index(g, e.field.name); vi >= 0 {
					v := g.variables[vi]
					return !v.is_array && v.container_kind == .Single && _is_liftable_scalar_pin(v.pin_type)
				}
				return false
			}
			switch e.field.name {
			case "x", "y", "z", "w", "r", "g", "b", "a":
				if id.name == "nil" || id.name == "context" || id.name == "self" do return false
				if local_vars != nil && local_vars^[id.name] do return false
				if g != nil {
					if vi := vg_find_var_index(g, id.name); vi >= 0 {
						v := g.variables[vi]
						return !v.is_array && v.container_kind == .Single && _is_liftable_vec_pin(v.pin_type)
					}
					if owner_proc != "" {
						if entry := _vg_find_proc_entry_any(g, owner_proc); entry != nil {
							for oi in 2 ..< len(entry.outputs) {
								op := entry.outputs[oi]
								if op.name == id.name {
									return !op.is_array && op.container_kind == .Single && _is_liftable_vec_pin(op.pin_type)
								}
							}
						}
					}
					// Unknown local vector variable would become an unwired 0.0 pin in Math_Expr!
					return false
				}
				return true
			}
		}
		return false
	case ^ast.Call_Expr:
		// Only allow known pure scalar math builtins
		fn_nm := ""
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id {
			fn_nm = id.name
		} else if sel, is_sel := e.expr.derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
			if pid, is_pid := sel.expr.derived_expr.(^ast.Ident); is_pid && pid.name == "math" {
				fn_nm = sel.field.name
			}
		}
		switch fn_nm {
		case "f32", "f64":
			return len(e.args) == 1 && _is_liftable_scalar_expr(e.args[0], g, state_param, owner_proc, false, local_vars)
		case "sin", "cos", "tan", "abs", "sqrt", "floor", "ceil", "round", "min", "max", "clamp", "lerp", "pow", "atan2", "exp", "ln":
			for a in e.args {
				if !_is_liftable_scalar_expr(a, g, state_param, owner_proc, false, local_vars) do return false
			}
			return true
		}
		return false
	}
	return false
}

// Returns true iff `existing_odin` declares an exact top-level `decl_name :: struct { ... }`
// (avoiding false substring matches like `"State :: struct"` matching `"Player_State :: struct"`).
vg_has_odin_struct_decl :: proc(existing_odin: string, decl_name: string) -> bool {
	if strings.trim_space(existing_odin) == "" || decl_name == "" do return false
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)

	f, _, parsed := _bodin_safe_parse_into(&arena, existing_odin, "check_struct.odin")
	if !parsed do return false

	for decl in f.decls {
		if decl == nil do continue
		vd, is_vd := decl.derived_stmt.(^ast.Value_Decl)
		if !is_vd || len(vd.names) == 0 || len(vd.values) == 0 do continue
		if id, is_id := vd.names[0].derived_expr.(^ast.Ident); is_id && id.name == decl_name {
			if _, is_st := vd.values[0].derived_expr.(^ast.Struct_Type); is_st {
				return true
			}
		}
	}
	return false
}
