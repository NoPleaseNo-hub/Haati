package odin_intel

// =============================================================================
// AST SIGNATURE HELP ENGINE (`signature.odin`)
// =============================================================================
// Handles:
//   - All `proc` calls + ALL `proc_group` overloads (never collapsed!)
//   - Best-overload selection based on already-typed argument count/types
//   - Variadic `..T` parameter clamping
//   - Named call arguments (`param = value`)
//   - Polymorphic struct / union instantiation (`Pool(T)`)
//   - Composite literal field help (`MyStruct{ hp = 100, | }`)

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:strings"

Signature_Param_Info :: struct {
	label:       string, // e.g. `action_name: string`
	name:        string,
	type_str:    string,
	default_str: string,
	is_variadic: bool,
}

Signature_Overload_Info :: struct {
	label:       string, // e.g. `bind_input(self: Hot_Entity, action: string, callback: string) -> bool`
	doc:         string,
	return_type: string,
	params:      []Signature_Param_Info,
	active_param: int,
}

Signature_Help_Result :: struct {
	callee_name:     string,
	overloads:       []Signature_Overload_Info,
	active_overload: int,
	active_param:    int,
	is_comp_lit:     bool,
}

get_signature_help :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	offset:    int,
	allocator := context.temp_allocator,
) -> (res: Signature_Help_Result, ok: bool) {
	actx, aok := make_analysis_context(doc, index, semantics, offset, .Signature_Help, allocator)
	if !aok do return {}, false
	defer destroy_analysis_context(&actx)

	// 1. Active call expression `callee(arg0, arg1, |)`
	if actx.pctx.active_call != nil {
		call := actx.pctx.active_call
		callee_sym, cok := resolve_expr_type(&actx, call.expr)
		if !cok || callee_sym == nil do return {}, false

		arg_idx := max(actx.pctx.active_call_arg_idx, 0)
		named_arg := actx.pctx.active_call_named_arg

		// 1a. Procedure or Procedure_Group
		if callee_sym.kind == .Procedure || callee_sym.kind == .Procedure_Group {
			ovs := expand_proc_group_overloads(&actx, callee_sym)
			if len(ovs) == 0 do return {}, false

			out_ovs := make([dynamic]Signature_Overload_Info, 0, len(ovs), allocator)
			best_idx := 0
			best_score := -100000
			n_typed := len(call.args)

			for ov in ovs {
				sp, is_p := ov.value.(Sym_Procedure)
				if !is_p do continue

				p_infos := make([]Signature_Param_Info, len(sp.params), allocator)
				active_p := arg_idx
				req_cnt := 0
				has_var := false
				for pm, pi in sp.params {
					if pm.is_variadic {
						has_var = true
					} else if pm.default_str == "" {
						req_cnt += 1
					}
					if named_arg != "" && pm.name == named_arg {
						active_p = pi
					}
					p_tstr := pm.type_str
					if pm.is_variadic && p_tstr != "" && !strings.has_prefix(p_tstr, "..") {
						p_tstr = fmt.tprintf("..%s", p_tstr)
					}
					lbl := pm.name != "" && p_tstr != "" \
						? fmt.aprintf("%s: %s", pm.name, p_tstr, allocator = allocator) \
						: (p_tstr != "" ? strings.clone(p_tstr, allocator) : strings.clone(pm.name, allocator))
					if pm.default_str != "" {
						lbl = fmt.aprintf("%s = %s", lbl, pm.default_str, allocator = allocator)
					}
					p_infos[pi] = Signature_Param_Info{
						label       = lbl,
						name        = strings.clone(pm.name, allocator),
						type_str    = strings.clone(p_tstr, allocator),
						default_str = strings.clone(pm.default_str, allocator),
						is_variadic = pm.is_variadic,
					}
				}
				if active_p >= len(p_infos) && len(p_infos) > 0 && p_infos[len(p_infos) - 1].is_variadic {
					active_p = len(p_infos) - 1
				}

				ret_str := _format_proc_results_str(sp.results, sp.is_diverging, allocator)
				disp_callee := callee_sym.name != "" ? callee_sym.name : ov.name
				full_sig := fmt.aprintf("%s%s", disp_callee, strings.trim_prefix(format_proc_sig(sp, context.temp_allocator), "proc"), allocator = allocator)
				append(&out_ovs, Signature_Overload_Info{
					label        = full_sig,
					doc          = strings.clone(ov.doc != "" ? ov.doc : callee_sym.doc, allocator),
					return_type  = ret_str,
					params       = p_infos,
					active_param = active_p,
				})

				// Score overload fit for `active_overload` using arg count, named args, and already-typed literal/ident shapes.
				sc := 0
				if arg_idx < len(sp.params) || has_var do sc += 50
				if has_var || n_typed <= len(sp.params) do sc += 20
				if n_typed >= req_cnt && (has_var || n_typed <= len(sp.params)) do sc += 10
				if len(sp.params) > 0 && strings.contains(sp.params[0].type_str, "Engine_Hot_API") {
					sc -= 50 // Deprioritize internal C-ABI `*_api` overloads unless explicitly matched
				}
				for ai := 0; ai < n_typed && ai < len(sp.params); ai += 1 {
					arg_e := call.args[ai]
					if arg_e == nil do continue
					if fv, is_fv := arg_e.derived.(^ast.Field_Value); is_fv {
						if fv.field != nil {
							if fv_id, is_id := fv.field.derived.(^ast.Ident); is_id {
								for pm in sp.params {
									if pm.name == fv_id.name do sc += 40
								}
							}
						}
						continue
					}
					pm := sp.params[ai]
					p_is_str := pm.type_str == "string" || pm.type_str == "cstring"
					p_is_ptr := strings.has_prefix(pm.type_str, "^") || strings.contains(pm.type_str, "Engine_Hot_API")
					if bl, is_bl := arg_e.derived.(^ast.Basic_Lit); is_bl {
						if bl.tok.kind == .String {
							sc += p_is_str ? 45 : -45
						} else if bl.tok.kind == .Integer || bl.tok.kind == .Float {
							sc += p_is_str ? -40 : (p_is_ptr ? -45 : 15)
						}
					} else {
						arg_txt := strings.trim_space(ast_slice(doc.src, arg_e))
						if (arg_txt == "self" || arg_txt == "hot.self()") && (pm.name == "self" || strings.contains(pm.type_str, "Hot_Entity")) {
							sc += 55
						} else if arg_txt == "api" && strings.contains(pm.type_str, "Engine_Hot_API") {
							sc += 90
						} else if p_is_str && (arg_txt == "self" || arg_txt == "hot.self()" || strings.has_prefix(arg_txt, ".")) {
							sc -= 35
						}
					}
				}
				if named_arg != "" {
					for pm in sp.params {
						if pm.name == named_arg do sc += 120
					}
				}
				if sc > best_score {
					best_score = sc
					best_idx = len(out_ovs) - 1
				}
			}
			if len(out_ovs) == 0 do return {}, false
			return Signature_Help_Result{
				callee_name     = strings.clone(callee_sym.name, allocator),
				overloads       = out_ovs[:],
				active_overload = best_idx,
				active_param    = out_ovs[best_idx].active_param,
				is_comp_lit     = false,
			}, true
		}

		// 1b. Polymorphic struct / union instantiation (`Pool(T)`)
		if ss, is_st := callee_sym.value.(Sym_Struct); is_st && len(ss.poly_names) > 0 {
			p_infos := make([]Signature_Param_Info, len(ss.poly_names), allocator)
			sb := strings.builder_make(0, 64, allocator)
			fmt.sbprintf(&sb, "%s(", callee_sym.name)
			for pn, pi in ss.poly_names {
				if pi > 0 do strings.write_string(&sb, ", ")
				lbl := fmt.aprintf("$%s: typeid", pn, allocator = allocator)
				strings.write_string(&sb, lbl)
				p_infos[pi] = Signature_Param_Info{label = lbl, name = pn, type_str = "typeid"}
			}
			strings.write_byte(&sb, ')')
			ovs := make([]Signature_Overload_Info, 1, allocator)
			ovs[0] = Signature_Overload_Info{
				label        = strings.to_string(sb),
				doc          = strings.clone(callee_sym.doc, allocator),
				params       = p_infos,
				active_param = clamp(arg_idx, 0, max(len(p_infos) - 1, 0)),
			}
			return Signature_Help_Result{
				callee_name     = strings.clone(callee_sym.name, allocator),
				overloads       = ovs,
				active_overload = 0,
				active_param    = ovs[0].active_param,
			}, true
		}
	}

	// 2. Composite literal field help: `MyStruct{ hp = 100, | }`
	if actx.pctx.comp_lit != nil && actx.pctx.comp_lit.type != nil {
		if st_sym, sok := resolve_type_expr(&actx, actx.pctx.comp_lit.type); sok && st_sym != nil {
			flds := collect_struct_fields_flattened(&actx, st_sym)
			if len(flds) > 0 {
				p_infos := make([]Signature_Param_Info, len(flds), allocator)
				sb := strings.builder_make(0, 96, allocator)
				fmt.sbprintf(&sb, "%s{{", st_sym.name)
				active_p := 0
				if actx.pctx.field_value != nil && actx.pctx.field_value.field != nil {
					if fid, is_id := actx.pctx.field_value.field.derived_expr.(^ast.Ident); is_id {
						for fl, fi in flds {
							if fl.field.name == fid.name { active_p = fi; break }
						}
					}
				} else {
					active_p = clamp(len(actx.pctx.comp_lit.elems) - 1, 0, len(flds) - 1)
				}
				for fl, fi in flds {
					if fi > 0 do strings.write_string(&sb, ", ")
					lbl := fmt.aprintf("%s: %s", fl.field.name, fl.field.type_str, allocator = allocator)
					strings.write_string(&sb, lbl)
					p_infos[fi] = Signature_Param_Info{
						label    = lbl,
						name     = strings.clone(fl.field.name, allocator),
						type_str = strings.clone(fl.field.type_str, allocator),
					}
				}
				strings.write_byte(&sb, '}')
				ovs := make([]Signature_Overload_Info, 1, allocator)
				ovs[0] = Signature_Overload_Info{
					label        = strings.to_string(sb),
					doc          = strings.clone(st_sym.doc, allocator),
					params       = p_infos,
					active_param = active_p,
				}
				return Signature_Help_Result{
					callee_name     = strings.clone(st_sym.name, allocator),
					overloads       = ovs,
					active_overload = 0,
					active_param    = active_p,
					is_comp_lit     = true,
				}, true
			}
		}
	}

	return {}, false
}

@(private = "file")
_format_proc_results_str :: proc(results: []Proc_Param_Sym, diverging: bool, alloc: runtime.Allocator) -> string {
	if diverging do return strings.clone("!", alloc)
	if len(results) == 0 do return ""
	if len(results) == 1 do return strings.clone(results[0].type_str, alloc)
	sb := strings.builder_make(0, 32, alloc)
	strings.write_byte(&sb, '(')
	for r, i in results {
		if i > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, r.type_str)
	}
	strings.write_byte(&sb, ')')
	return strings.to_string(sb)
}
