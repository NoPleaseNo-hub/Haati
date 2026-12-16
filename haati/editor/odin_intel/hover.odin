package odin_intel

// =============================================================================
// UNIFIED RICH HOVER ENGINE (`hover.odin`)
// =============================================================================
// Combines compiler ground-truth binary CBOR semantics (`Semantics_Store`: exact
// resolved types, constant values, struct `size`/`align`/field byte offsets) with
// instant in-RAM AST resolution (`Analysis_Context`: signatures, doc comments,
// proc group overload summaries, local bindings, struct fields) so hover ALWAYS
// works instantaneously while typing AND upgrades with memory layout once Stage B
// CBOR arrives!

import "core:fmt"
import "core:odin/ast"
import "core:strings"

Hover_Result :: struct {
	title:        string,
	return_type:  string,
	package_name: string,
	layout_info:  string, // e.g. `size = 16 bytes, align = 8 bytes (id@+0, hp@+4, flags@+8)`
	doc:          string,
	summary:      string,
	def_file:     string,
	def_offset:   int,
	from_cbor:    bool,
}

get_hover_info :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	offset:    int,
	allocator := context.temp_allocator,
) -> (res: Hover_Result, ok: bool) {
	if doc == nil do return {}, false
	p := clamp(offset, 0, len(doc.src))

	// 1. Check compiler-exact CBOR Semantics_Store first for exact type + struct memory layout
	cbor_ent: Resolved_Entity
	has_cbor := false
	if semantics != nil && doc.path != "" {
		cbor_ent, _, has_cbor = semantics_entity_at(semantics, doc.path, doc.src, p, context.temp_allocator, doc.version)
	}

	// 2. Also run fast AST analysis for doc comments, overload lists, and live unsaved edits
	actx, aok := make_analysis_context(doc, index, semantics, p, .Hover, context.temp_allocator)
	defer if aok do destroy_analysis_context(&actx)
	ast_sym: ^Symbol = nil
	if aok && !actx.pctx.in_comment {
		if actx.pctx.selector_expr != nil {
			if se, is_se := actx.pctx.selector_expr.derived.(^ast.Selector_Expr); is_se {
				ast_sym, _ = resolve_expr_type(&actx, se)
			}
		}
		if ast_sym == nil && actx.pctx.identifier != nil {
			ast_sym, _ = resolve_ident_symbol(&actx, actx.pctx.identifier.name)
		}
	}

	if !has_cbor && ast_sym == nil do return {}, false

	title := ""
	ret_t := ""
	pkg_n := ""
	layout_s := ""
	doc_s := ast_sym != nil ? ast_sym.doc : ""
	def_f := ""
	def_off := 0

	if has_cbor {
		pkg_n   = cbor_ent.pkg
		def_f   = cbor_ent.def_file
		def_off = cbor_ent.def_offset
		#partial switch cbor_ent.kind {
		case .Procedure, .Group:
			title = cbor_ent.type_str != "" ? fmt.tprintf("%s :: %s", cbor_ent.name, cbor_ent.type_str) : cbor_ent.name
		case .Type:
			title = cbor_ent.type_str != "" ? fmt.tprintf("%s :: %s", cbor_ent.name, cbor_ent.type_str) : cbor_ent.name
		case .Constant:
			if cbor_ent.const_value != "" {
				title = fmt.tprintf("%s :: %s", cbor_ent.name, cbor_ent.const_value)
			} else {
				title = fmt.tprintf("%s: %s", cbor_ent.name, cbor_ent.type_str)
			}
		case .Parameter:
			title = fmt.tprintf("param %s: %s", cbor_ent.name, cbor_ent.type_str)
		case .Field:
			title = fmt.tprintf("field %s: %s", cbor_ent.name, cbor_ent.type_str)
		case:
			title = cbor_ent.type_str != "" ? fmt.tprintf("%s: %s", cbor_ent.name, cbor_ent.type_str) : cbor_ent.name
		}
		if cbor_ent.align > 0 && cbor_ent.size > 0 {
			lsb := strings.builder_make(0, 96, context.temp_allocator)
			fmt.sbprintf(&lsb, "size = %d bytes, align = %d bytes", cbor_ent.size, cbor_ent.align)
			if len(cbor_ent.fields) > 0 {
				strings.write_string(&lsb, " (")
				n_show := min(len(cbor_ent.fields), 10)
				for fi in 0 ..< n_show {
					if fi > 0 do strings.write_string(&lsb, ", ")
					fmt.sbprintf(&lsb, "%s@+%d", cbor_ent.fields[fi].name, cbor_ent.fields[fi].offset)
				}
				if len(cbor_ent.fields) > n_show {
					fmt.sbprintf(&lsb, ", +%d more", len(cbor_ent.fields) - n_show)
				}
				strings.write_byte(&lsb, ')')
			}
			layout_s = strings.to_string(lsb)
		}
	} else if ast_sym != nil {
		pkg_n   = ast_sym.pkg_name
		def_f   = ast_sym.file_path
		def_off = ast_sym.offset
		hover_local_name := ""
		hover_local: Local_Binding
		has_hover_local := false
		if aok && actx.pctx.selector_expr == nil && actx.pctx.identifier != nil {
			if loc, is_loc := actx.locals[actx.pctx.identifier.name]; is_loc {
				hover_local_name = actx.pctx.identifier.name
				hover_local      = loc
				has_hover_local  = true
			}
		}
		if has_hover_local || ast_sym.pointer_depth > 0 {
			ts := format_symbol_type(ast_sym^, context.temp_allocator)
			if has_hover_local && hover_local.type_expr != nil && !hover_local.is_by_ptr {
				if raw_t := compact_ast_expr_text(doc.src, hover_local.type_expr, context.temp_allocator); raw_t != "" {
					ts = raw_t
				}
			}
			disp_n := hover_local_name != "" ? hover_local_name : ast_sym.name
			if has_hover_local && hover_local.is_param {
				title = fmt.tprintf("param %s: %s", disp_n, ts)
			} else {
				title = disp_n != "" ? fmt.tprintf("%s: %s", disp_n, ts) : ts
			}
		} else {
			#partial switch v in ast_sym.value {
			case Sym_Procedure:
				title = fmt.tprintf("%s :: %s", ast_sym.name, format_proc_sig(v, context.temp_allocator))
				if len(v.results) == 1 do ret_t = v.results[0].type_str
			case Sym_Procedure_Group:
				ovs := expand_proc_group_overloads(&actx, ast_sym)
				gsb := strings.builder_make(0, 128, context.temp_allocator)
				fmt.sbprintf(&gsb, "%s :: proc {{ %d overloads }}", ast_sym.name, len(ovs))
				for ov, i in ovs {
					if i >= 6 {
						fmt.sbprintf(&gsb, "\n  ... (+%d more)", len(ovs) - i)
						break
					}
					fmt.sbprintf(&gsb, "\n  %s", ov.sig_str)
				}
				title = strings.to_string(gsb)
			case Sym_Struct:
				title = fmt.tprintf("%s :: struct {{ %d fields }}", ast_sym.name, len(v.fields))
			case Sym_Enum:
				title = fmt.tprintf("%s :: enum {{ %d values }}", ast_sym.name, len(v.members))
			case:
				ts := format_symbol_type(ast_sym^, context.temp_allocator)
				title = ast_sym.name != "" ? fmt.tprintf("%s: %s", ast_sym.name, ts) : ts
			}
		}
	}

	sb := strings.builder_make(0, 256, allocator)
	strings.write_string(&sb, title)
	if pkg_n != "" {
		fmt.sbprintf(&sb, "\npackage %s", pkg_n)
	}
	if layout_s != "" {
		fmt.sbprintf(&sb, "\nlayout: %s", layout_s)
	}
	if doc_s != "" {
		fmt.sbprintf(&sb, "\n%s", doc_s)
	}

	return Hover_Result{
		title        = strings.clone(title, allocator),
		return_type  = strings.clone(ret_t, allocator),
		package_name = strings.clone(pkg_n, allocator),
		layout_info  = strings.clone(layout_s, allocator),
		doc          = strings.clone(doc_s, allocator),
		summary      = strings.to_string(sb),
		def_file     = strings.clone(def_f, allocator),
		def_offset   = def_off,
		from_cbor    = has_cbor,
	}, true
}
