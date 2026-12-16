package odin_intel

// =============================================================================
// TRUE BLOCK-SCOPED LOCAL SYMBOL COLLECTOR (`locals.odin`)
// =============================================================================
// Replaces Code Studio's legacy file-wide flat `local_types` map!
// Walks ONLY the lexical scopes enclosing `pctx.offset` (outermost proc ->
// nested closures -> blocks -> `if`/`for`/`switch`/`type_switch`/`when`) so
// variables declared in `proc_a` NEVER leak into `proc_b`, and shadowed inner
// bindings override outer bindings strictly after their declaration offset.

import "core:odin/ast"

Using_Expr_Entry :: struct {
	expr:   ^ast.Expr,
	offset: int,
}

Local_Binding :: struct {
	name:           string,
	type_expr:      ^ast.Expr,
	value_expr:     ^ast.Expr, // RHS expression (or range container expression for `for v in arr`)
	rhs_index:      int,       // 0-based index for multi-return unpacking `v, ok := fn()`
	offset:         int,       // Byte offset where binding becomes visible
	using_offset:   int,       // Byte offset where `using` took effect (for local-vs-using shadowing order)
	decl_line:      int,
	is_param:       bool,
	is_result:      bool,
	is_mutable:     bool,
	is_using:       bool,
	is_range_val:   bool,      // `for v in expr` -> element type of `value_expr`
	is_range_key:   bool,      // `for v, k in expr` -> index/key type of `value_expr`
	is_by_ptr:       bool,      // `for &v in slice` / `switch &v in u` -> yields `^T`
	is_param_by_ptr: bool,      // `#by_ptr p: T` procedure parameter
	is_local_proc:   bool,      // Local helper `fn :: proc()` visible throughout enclosing block
	owner_proc:     ^ast.Proc_Lit, // Declaring procedure (outer proc for captured compile-time constants!)
}

// Collects all local variables, parameters, named returns, loop variables, and local
// declarations visible at `pctx.offset`, mapped by identifier name (innermost wins!).
collect_locals_at :: proc(
	doc:         ^Document,
	pctx:        ^Position_Context,
	allocator   := context.temp_allocator,
	using_exprs: ^[dynamic]Using_Expr_Entry = nil,
) -> map[string]Local_Binding {
	out := make(map[string]Local_Binding, 32, allocator)
	if doc == nil || pctx == nil || len(pctx.proc_stack) == 0 {
		return out
	}

	// Walk enclosing procedures from outermost to innermost.
	// In Odin, nested `proc` literals CANNOT capture outer runtime locals/params — ONLY compile-time constants (`::`)!
	for pl, pi in pctx.proc_stack {
		if pl == nil do continue
		if pi > 0 {
			drop_keys := make([dynamic]string, 0, len(out), context.temp_allocator)
			for k, b in out {
				if b.is_mutable || b.is_param || b.is_result {
					append(&drop_keys, k)
				}
			}
			for dk in drop_keys {
				delete_key(&out, dk)
			}
			if using_exprs != nil do clear(using_exprs)
		}
		_collect_proc_sig_locals(pl, &out)
		if pl.body != nil && node_contains_offset(pl.body, pctx.offset) {
			_collect_stmt_locals(pl.body, pctx.offset, pl, &out, using_exprs)
		}
	}
	return out
}

@(private = "file")
_collect_proc_sig_locals :: proc(pl: ^ast.Proc_Lit, out: ^map[string]Local_Binding) {
	if pl == nil || pl.type == nil do return
	if pl.type.params != nil {
		for fld in pl.type.params.list {
			if fld == nil do continue
			is_u := .Using in fld.flags
			is_bp := .By_Ptr in fld.flags
			for nm in fld.names {
				if nm == nil do continue
				if id, ok := nm.derived_expr.(^ast.Ident); ok && id.name != "_" {
					out^[id.name] = Local_Binding{
						name            = id.name,
						type_expr       = fld.type,
						value_expr      = fld.default_value,
						offset          = id.pos.offset,
						using_offset    = is_u ? id.pos.offset : 0,
						decl_line       = max(id.pos.line, 1),
						is_param        = true,
						is_mutable      = false,
						is_using        = is_u,
						is_param_by_ptr = is_bp,
						owner_proc      = pl,
					}
				}
			}
		}
	}
	if pl.type.results != nil {
		for fld in pl.type.results.list {
			if fld == nil do continue
			for nm in fld.names {
				if nm == nil do continue
				if id, ok := nm.derived_expr.(^ast.Ident); ok && id.name != "_" {
					out^[id.name] = Local_Binding{
						name       = id.name,
						type_expr  = fld.type,
						offset     = id.pos.offset,
						decl_line  = max(id.pos.line, 1),
						is_result  = true,
						is_mutable = true,
						owner_proc = pl,
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_value_decl :: proc(vd: ^ast.Value_Decl, cursor_off: int, owner_pl: ^ast.Proc_Lit, out: ^map[string]Local_Binding) {
	if vd == nil do return
	is_const_proc := !vd.is_mutable && len(vd.values) == 1 && vd.values[0] != nil
	if is_const_proc {
		if _, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit); !is_pl {
			is_const_proc = false
		}
	}
	// In Odin, block-local constants (`::`) are order-independent throughout their enclosing block,
	// whereas mutable variables (`:=` / `:`) are only visible after their declaration.
	if vd.is_mutable && vd.pos.offset > cursor_off do return
	// For self-shadowing initializers (`x := x + 1`, `x: T = x`), when the cursor lies inside
	// `vd.values` or `vd.type`, preserve the outer `x` binding rather than overwriting with LHS!
	if !is_const_proc {
		if vd.type != nil && node_contains_offset(vd.type, cursor_off) do return
		for val in vd.values {
			if val != nil && node_contains_offset(val, cursor_off) do return
		}
	}

	is_u := vd.is_using
	for nm, i in vd.names {
		if nm == nil do continue
		id, ok := nm.derived_expr.(^ast.Ident)
		if !ok || id.name == "_" do continue
		rhs: ^ast.Expr = nil
		rhs_idx := 0
		if len(vd.values) == len(vd.names) {
			rhs = vd.values[i]
			rhs_idx = 0
		} else if len(vd.values) == 1 {
			// Multi-return unpacking: `val, ok := get_thing()`
			rhs = vd.values[0]
			rhs_idx = i
		}
		out^[id.name] = Local_Binding{
			name          = id.name,
			type_expr     = vd.type,
			value_expr    = rhs,
			rhs_index     = rhs_idx,
			offset        = id.pos.offset,
			using_offset  = is_u ? vd.pos.offset : 0,
			decl_line     = max(id.pos.line, 1),
			is_mutable    = vd.is_mutable,
			is_using      = is_u,
			is_local_proc = is_const_proc,
			owner_proc    = owner_pl,
		}
	}
}

@(private = "file")
_collect_stmt_list :: proc(stmts: []^ast.Stmt, cursor_off: int, owner_pl: ^ast.Proc_Lit, out: ^map[string]Local_Binding, using_exprs: ^[dynamic]Using_Expr_Entry) {
	// Pass 1: Local constant procs / types declared anywhere in the same block are visible throughout the block in Odin
	for st in stmts {
		if st == nil do continue
		if vd, is_vd := st.derived_stmt.(^ast.Value_Decl); is_vd && !vd.is_mutable {
			_collect_value_decl(vd, cursor_off, owner_pl, out)
		}
	}
	// Pass 2: Sequential statements up to `cursor_off`, descending ONLY into blocks that contain `cursor_off`!
	for st in stmts {
		if st == nil do continue
		if st.pos.offset > cursor_off do break
		_collect_stmt_locals(st, cursor_off, owner_pl, out, using_exprs)
	}
}

@(private = "file")
_collect_stmt_locals :: proc(st: ^ast.Stmt, cursor_off: int, owner_pl: ^ast.Proc_Lit, out: ^map[string]Local_Binding, using_exprs: ^[dynamic]Using_Expr_Entry) {
	if st == nil do return

	#partial switch s in st.derived_stmt {
	case ^ast.Block_Stmt:
		if node_contains_offset(s, cursor_off) {
			_collect_stmt_list(s.stmts[:], cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Value_Decl:
		_collect_value_decl(s, cursor_off, owner_pl, out)

	case ^ast.Using_Stmt:
		// Do not expand `using x` while the cursor is inside `using x` itself.
		if node_contains_offset(s, cursor_off) do return
		for el in s.list {
			if el == nil do continue
			if id, ok := el.derived_expr.(^ast.Ident); ok {
				if existing, has := out^[id.name]; has {
					existing.is_using = true
					if s.pos.offset > existing.using_offset {
						existing.using_offset = s.pos.offset
					}
					out^[id.name] = existing
					continue
				}
			}
			// Non-local `using` targets (e.g. `using My_Enum`, `using pkg.Enum`, `using a.sub`)
			if using_exprs != nil {
				append(using_exprs, Using_Expr_Entry{expr = el, offset = s.pos.offset})
			}
		}

	case ^ast.If_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		if s.init != nil && s.init.pos.offset <= cursor_off {
			_collect_stmt_locals(s.init, cursor_off, owner_pl, out, using_exprs)
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		} else if s.else_stmt != nil && node_contains_offset(s.else_stmt, cursor_off) {
			_collect_stmt_locals(s.else_stmt, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.When_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		} else if s.else_stmt != nil && node_contains_offset(s.else_stmt, cursor_off) {
			_collect_stmt_locals(s.else_stmt, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.For_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		if s.init != nil && s.init.pos.offset <= cursor_off {
			_collect_stmt_locals(s.init, cursor_off, owner_pl, out, using_exprs)
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Range_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		// For `for x in x`, when cursor lies inside iterable `s.expr`, preserve outer `x`!
		if s.expr != nil && node_contains_offset(s.expr, cursor_off) do return
		for v_expr, vi in s.vals {
			if v_expr == nil do continue
			// Handle `&v` by-reference iteration cleanly (`pointer_depth += 1` in type resolver)
			id_node := v_expr
			by_ptr := false
			if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil {
				by_ptr = (ue.op.kind == .And)
				id_node = ue.expr
			}
			if id, ok := id_node.derived_expr.(^ast.Ident); ok && id.name != "_" {
				out^[id.name] = Local_Binding{
					name         = id.name,
					value_expr   = s.expr,
					offset       = id.pos.offset,
					decl_line    = max(id.pos.line, 1),
					is_mutable   = true,
					is_range_val = (vi == 0),
					is_range_key = (vi == 1),
					is_by_ptr    = by_ptr,
					owner_proc   = owner_pl,
				}
			}
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Unroll_Range_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		// For `#unroll for x in x`, when cursor lies inside iterable `s.expr`, preserve outer `x`!
		if s.expr != nil && node_contains_offset(s.expr, cursor_off) do return
		for v_expr, vi in ([2]^ast.Expr{s.val0, s.val1}) {
			if v_expr == nil do continue
			id_node := v_expr
			by_ptr := false
			if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil {
				by_ptr = (ue.op.kind == .And)
				id_node = ue.expr
			}
			if id, ok := id_node.derived_expr.(^ast.Ident); ok && id.name != "_" {
				out^[id.name] = Local_Binding{
					name         = id.name,
					value_expr   = s.expr,
					offset       = id.pos.offset,
					decl_line    = max(id.pos.line, 1),
					is_mutable   = true,
					is_range_val = (vi == 0),
					is_range_key = (vi == 1),
					is_by_ptr    = by_ptr,
					owner_proc   = owner_pl,
				}
			}
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Switch_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		if s.init != nil && s.init.pos.offset <= cursor_off {
			_collect_stmt_locals(s.init, cursor_off, owner_pl, out, using_exprs)
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			_collect_stmt_locals(s.body, cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Type_Switch_Stmt:
		if !node_contains_offset(s, cursor_off) do return
		tag_rhs: ^ast.Expr = nil
		tag_name := ""
		tag_off := 0
		tag_line := 1
		tag_by_ptr := false
		if s.tag != nil {
			if asg, is_a := s.tag.derived_stmt.(^ast.Assign_Stmt); is_a && len(asg.lhs) > 0 && len(asg.rhs) > 0 {
				tag_rhs = asg.rhs[0]
				lhs0 := asg.lhs[0]
				if lhs0 != nil {
					if ue, is_u := lhs0.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil {
						tag_by_ptr = (ue.op.kind == .And)
						lhs0 = ue.expr
					}
					if id, ok := lhs0.derived_expr.(^ast.Ident); ok {
						tag_name = id.name
						tag_off  = id.pos.offset
						tag_line = max(id.pos.line, 1)
					}
				}
			}
		}
		if tag_name != "" && tag_name != "_" && s.tag != nil && node_contains_offset(s.tag, cursor_off) &&
		   cursor_off >= tag_off && cursor_off <= tag_off + len(tag_name) {
			out^[tag_name] = Local_Binding{
				name       = tag_name,
				value_expr = tag_rhs,
				offset     = tag_off,
				decl_line  = tag_line,
				is_mutable = true,
				is_by_ptr  = tag_by_ptr,
				owner_proc = owner_pl,
			}
			return
		}
		if s.body != nil && node_contains_offset(s.body, cursor_off) {
			if blk, is_b := s.body.derived_stmt.(^ast.Block_Stmt); is_b {
				for cs in blk.stmts {
					if cs == nil || !node_contains_offset(cs, cursor_off) do continue
					if cc, is_cc := cs.derived_stmt.(^ast.Case_Clause); is_cc {
						// Bind `tag_name` to the concrete narrowed `case T:` type!
						if tag_name != "" && tag_name != "_" {
							narrow_type: ^ast.Expr = len(cc.list) == 1 ? cc.list[0] : nil
							out^[tag_name] = Local_Binding{
								name       = tag_name,
								type_expr  = narrow_type,
								value_expr = narrow_type == nil ? tag_rhs : nil,
								offset     = tag_off,
								decl_line  = tag_line,
								is_mutable = true,
								is_by_ptr  = tag_by_ptr,
								owner_proc = owner_pl,
							}
						}
						_collect_stmt_list(cc.body[:], cursor_off, owner_pl, out, using_exprs)
						break
					}
				}
			}
		}

	case ^ast.Case_Clause:
		if node_contains_offset(s, cursor_off) {
			_collect_stmt_list(s.body[:], cursor_off, owner_pl, out, using_exprs)
		}

	case ^ast.Defer_Stmt:
		if s.stmt != nil && node_contains_offset(s.stmt, cursor_off) {
			_collect_stmt_locals(s.stmt, cursor_off, owner_pl, out, using_exprs)
		}
	}
}
