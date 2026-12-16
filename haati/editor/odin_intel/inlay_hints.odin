package odin_intel

// =============================================================================
// AST INLAY HINTS ENGINE (`inlay_hints.odin`)
// =============================================================================
// Computes inline & end-of-line Odin inlay hints matching & exceeding OLS:
//   - Call parameter-name hints (`action:`, `callback:`, `dt:`) skipping args
//     whose identifier already matches the parameter name or named `p = v` args
//   - Inferred local variable type hints (`x: ^Enemy`, multi-return `v: ^Enemy, ok: bool`)
//   - Default parameter ghost hints when trailing optional params exist

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Inlay_Hint_Kind :: enum u8 {
	Parameter_Name = 0, // Inline before call argument: `action:`
	Inferred_Type,      // Inline after variable name: `: ^Enemy`
	Default_Param,      // Ghost trailing default param hint: `, edge = .Pressed`
}

Inlay_Hint :: struct {
	line:   int, // 1-based line
	col:    int, // 0-based byte offset within line
	offset: int, // Byte offset in file
	label:  string,
	kind:   Inlay_Hint_Kind,
}

Inlay_Hint_Config :: struct {
	show_param_names:    bool,
	show_inferred_types: bool,
	show_default_params: bool,
}

DEFAULT_INLAY_HINT_CONFIG :: Inlay_Hint_Config{
	show_param_names    = true,
	show_inferred_types = true,
	show_default_params = true,
}

@(private = "file")
_Hint_Walk :: struct {
	doc:         ^Document,
	index:       ^Package_Index,
	semantics:   ^Semantics_Store,
	actx:        Analysis_Context,
	proc_stack:  [dynamic]^ast.Proc_Lit,
	line_starts: []int,
	cfg:         Inlay_Hint_Config,
	min_line:    int,
	max_line:    int,
	out:         ^[dynamic]Inlay_Hint,
	alloc:       runtime.Allocator,
}

compute_inlay_hints :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	min_line:  int = 1,
	max_line:  int = 0,
	cfg       := DEFAULT_INLAY_HINT_CONFIG,
	allocator := context.temp_allocator,
) -> []Inlay_Hint {
	if doc == nil || len(doc.src) == 0 do return nil
	out := make([dynamic]Inlay_Hint, 0, 64, allocator)

	line_starts := make([dynamic]int, 0, 128, context.temp_allocator)
	append(&line_starts, 0)
	for i in 0 ..< len(doc.src) {
		if doc.src[i] == '\n' do append(&line_starts, i + 1)
	}

	// Build ONE shared document-level Analysis_Context (doc_top_syms + doc_pkg acquired once instead of O(N) per statement!)
	cur_dir := ""
	if doc.path != "" {
		cur_dir = _norm_slash_clone(filepath.dir(doc.path), context.temp_allocator)
	}
	env := index != nil ? &index.when_env : nil
	doc_top := collect_document_top_symbols(doc, env, context.temp_allocator)
	retained := make([dynamic]^Indexed_Package, 0, 8, context.temp_allocator)
	var_doc_pkg: ^Indexed_Package = nil
	if index != nil && cur_dir != "" {
		if p := index_acquire_package(index, cur_dir); p != nil {
			var_doc_pkg = p
			append(&retained, p)
		}
	}

	hw := _Hint_Walk{
		doc         = doc,
		index       = index,
		semantics   = semantics,
		actx        = Analysis_Context{
			doc           = doc,
			index         = index,
			semantics     = semantics,
			doc_top_syms  = doc_top,
			doc_pkg       = var_doc_pkg,
			cur_pkg_dir   = cur_dir,
			poly_map      = make(map[string]^Symbol, 8, context.temp_allocator),
			retained_pkgs = retained,
			depth         = 0,
			allocator     = context.temp_allocator,
		},
		proc_stack  = make([dynamic]^ast.Proc_Lit, 0, 8, context.temp_allocator),
		line_starts = line_starts[:],
		cfg         = cfg,
		min_line    = min_line,
		max_line    = max_line,
		out         = &out,
		alloc       = allocator,
	}
	defer destroy_analysis_context(&hw.actx)

	visitor := ast.Visitor{
		data = &hw,
		visit = proc(v: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			w := (^_Hint_Walk)(v.data)
			if w.max_line > 0 && n.pos.line > w.max_line do return nil
			if w.min_line > 0 && n.end.line > 0 && n.end.line < w.min_line do return nil

			// Pop any enclosing procs whose span no longer contains this preorder AST node
			for len(w.proc_stack) > 0 {
				top := w.proc_stack[len(w.proc_stack) - 1]
				if node_contains_offset(top, n.pos.offset) do break
				pop(&w.proc_stack)
			}

			#partial switch d in n.derived {
			case ^ast.Proc_Lit:
				append(&w.proc_stack, d)
			case ^ast.Value_Decl:
				if w.cfg.show_inferred_types && d.is_mutable && d.type == nil && len(d.values) > 0 {
					_emit_inferred_var_hints(w, d)
				}
			case ^ast.Call_Expr:
				if (w.cfg.show_param_names || w.cfg.show_default_params) && len(d.args) > 0 {
					_emit_call_param_hints(w, d)
				}
			}
			return v
		},
	}

	for decl in doc.ast_file.decls {
		if decl != nil do ast.walk(&visitor, decl)
	}

	slice.sort_by(out[:], proc(a, b: Inlay_Hint) -> bool {
		return a.offset < b.offset
	})
	return out[:]
}

@(private = "file")
_hint_prepare_locals :: proc(w: ^_Hint_Walk, offset: int) {
	clear(&w.actx.poly_map)
	w.actx.depth = 0
	w.actx.pctx.offset = offset
	w.actx.pctx.proc_stack = w.proc_stack
	w.actx.pctx.enclosing_proc = len(w.proc_stack) > 0 ? w.proc_stack[len(w.proc_stack) - 1] : nil
	w.actx.locals = collect_locals_at(w.doc, &w.actx.pctx, context.temp_allocator)
}

@(private = "file")
_emit_inferred_var_hints :: proc(w: ^_Hint_Walk, vd: ^ast.Value_Decl) {
	if len(vd.names) == 0 || len(vd.values) == 0 do return
	locals_ready := false

	for nm, i in vd.names {
		if nm == nil do continue
		id, is_id := nm.derived_expr.(^ast.Ident)
		if !is_id || id.name == "_" do continue

		val_expr := len(vd.values) == 1 ? vd.values[0] : (i < len(vd.values) ? vd.values[i] : nil)
		rhs_idx := len(vd.values) == 1 ? i : 0
		if val_expr == nil do continue

		// Skip obvious literals / explicit type casts / composite literals where type is already written right next to `:=`
		#partial switch _ in val_expr.derived_expr {
		case ^ast.Basic_Lit, ^ast.Comp_Lit, ^ast.Type_Cast, ^ast.Proc_Lit:
			continue
		}

		// Try CBOR ground-truth first, then AST resolver
		t_str := ""
		if w.semantics != nil && w.doc.path != "" {
			if ent, _, cok := semantics_entity_at(w.semantics, w.doc.path, w.doc.src, id.pos.offset, context.temp_allocator, w.doc.version); cok && ent.type_str != "" {
				t_str = ent.type_str
			}
		}
		if t_str == "" {
			if !locals_ready {
				_hint_prepare_locals(w, vd.pos.offset)
				locals_ready = true
			}
			if sym, sok := resolve_expr_type(&w.actx, val_expr, rhs_idx); sok && sym != nil {
				t_str = format_symbol_type(sym^, context.temp_allocator)
			}
		}
		if t_str == "" || len(t_str) > 48 do continue

		ln, col := _hint_offset_to_lc(w.line_starts, id.end.offset)
		append(w.out, Inlay_Hint{
			line   = ln,
			col    = col,
			offset = id.end.offset,
			label  = fmt.aprintf(": %s", t_str, allocator = w.alloc),
			kind   = .Inferred_Type,
		})
	}
}

@(private = "file")
_emit_call_param_hints :: proc(w: ^_Hint_Walk, call: ^ast.Call_Expr) {
	if call == nil || call.expr == nil do return
	// Skip primitive casts like `f32(x)`, `int(x)`
	if id, is_id := call.expr.derived_expr.(^ast.Ident); is_id && is_odin_primitive_type(id.name) {
		return
	}
	_hint_prepare_locals(w, call.open.offset + 1)

	callee, cok := resolve_expr_type(&w.actx, call.expr)
	if !cok || callee == nil do return

	chosen := callee
	if callee.kind == .Procedure_Group {
		ovs := expand_proc_group_overloads(&w.actx, callee)
		if len(ovs) == 0 do return
		chosen = _pick_best_overload_for_hints(&w.actx, ovs, call.args[:])
	}
	if chosen == nil do return
	sp, is_p := chosen.value.(Sym_Procedure)
	if !is_p || len(sp.params) == 0 do return

	if w.cfg.show_param_names {
		for arg, ai in call.args {
			if arg == nil || ai >= len(sp.params) do break
			if _, is_fv := arg.derived_expr.(^ast.Field_Value); is_fv do continue
			pm := sp.params[ai]
			if pm.name == "" || pm.is_variadic || strings.has_prefix(pm.name, "$") do continue

			// Skip redundant hints when arg ident already matches param name (`self` -> `self`)
			if aid, is_aid := arg.derived_expr.(^ast.Ident); is_aid && strings.equal_fold(aid.name, pm.name) {
				continue
			}
			ln, col := _hint_offset_to_lc(w.line_starts, arg.pos.offset)
			append(w.out, Inlay_Hint{
				line   = ln,
				col    = col,
				offset = arg.pos.offset,
				label  = fmt.aprintf("%s:", pm.name, allocator = w.alloc),
				kind   = .Parameter_Name,
			})
		}
	}

	if w.cfg.show_default_params && len(call.args) < len(sp.params) && call.close.offset > call.open.offset {
		sb := strings.builder_make(0, 64, context.temp_allocator)
		shown := 0
		for pi := len(call.args); pi < len(sp.params) && shown < 2; pi += 1 {
			pm := sp.params[pi]
			if pm.default_str == "" do break
			fmt.sbprintf(&sb, ", %s=%s", pm.name, pm.default_str)
			shown += 1
		}
		if shown > 0 {
			ln, col := _hint_offset_to_lc(w.line_starts, call.close.offset)
			append(w.out, Inlay_Hint{
				line   = ln,
				col    = col,
				offset = call.close.offset,
				label  = strings.clone(strings.to_string(sb), w.alloc),
				kind   = .Default_Param,
			})
		}
	}
}

@(private = "file")
_pick_best_overload_for_hints :: proc(actx: ^Analysis_Context, ovs: []^Symbol, args: []^ast.Expr) -> ^Symbol {
	best := ovs[0]
	best_sc := -100000
	n := len(args)
	for ov in ovs {
		sp, is_p := ov.value.(Sym_Procedure)
		if !is_p do continue
		req := 0
		has_var := false
		for p in sp.params {
			if p.is_variadic do has_var = true
			else if p.default_str == "" do req += 1
		}
		sc := (n >= req && (has_var || n <= len(sp.params))) ? 100 : -abs(n - len(sp.params)) * 15
		if n == len(sp.params) do sc += 30
		if sc > best_sc {
			best_sc = sc
			best = ov
		}
	}
	_ = actx
	return best
}

@(private = "file")
_hint_offset_to_lc :: proc(line_starts: []int, off: int) -> (line_1b, col_0b: int) {
	lo := 0
	hi := len(line_starts) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if line_starts[mid] <= off { lo = mid } else { hi = mid - 1 }
	}
	return lo + 1, max(off - line_starts[lo], 0)
}
