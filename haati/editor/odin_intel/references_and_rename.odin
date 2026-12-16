package odin_intel

// =============================================================================
// WORKSPACE-WIDE SEMANTIC REFERENCES & RENAME (`references_and_rename.odin`)
// =============================================================================
// Finds references and plans safe renames across BOTH open RAM buffers AND
// closed `.odin` files on disk — strictly type- & scope-scoped:
//   - Local variable / param -> strictly inside enclosing proc/block (NEVER leaks!)
//   - Struct / Enum / Bit_Field member -> ONLY sites whose receiver resolves to
//     the exact owning type (NEVER touches unrelated `.hp` fields!)
//   - Package-level symbol -> same package files + any importing workspace files
//     matching `alias.Sym` (respecting custom import aliases & CBOR exact refs!).

import "base:runtime"
import "core:fmt"
import "core:odin/ast"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Reference_Site :: struct {
	file_path: string,
	start_off: int,
	end_off:   int,
	line:      int,
	col:       int,
	is_def:    bool,
	preview:   string,
}

Rename_Plan :: struct {
	old_name:         string,
	new_name:         string,
	is_local_scope:   bool,
	is_member_rename: bool,
	edits_by_file:    map[string][]Text_Edit, // Each file's edits sorted descending by `start_off`
	total_edits:      int,
	files_touched:    int,
}

@(private = "file")
_Ref_Target_Kind :: enum u8 {
	Unresolved,
	Local_Binding,
	Struct_Or_Enum_Member,
	Package_Symbol,
}

// Validates that `name` is a legal non-keyword Odin identifier suitable as a rename target.
is_valid_rename_ident :: proc(name: string) -> bool {
	if len(name) == 0 || name == "_" || !is_ident_start(name[0]) do return false
	for i in 1 ..< len(name) {
		if !is_ident_byte(name[i]) do return false
	}
	switch name {
	case "if", "else", "for", "switch", "case", "in", "not_in", "do", "defer",
	     "return", "break", "continue", "fallthrough", "proc", "struct", "enum",
	     "union", "bit_set", "bit_field", "map", "dynamic", "package", "import",
	     "foreign", "using", "when", "where", "distinct", "opaque", "context",
	     "cast", "transmute", "auto_cast", "or_else", "or_return", "or_break",
	     "or_continue", "asm", "matrix", "typeid", "nil", "true", "false":
		return false
	}
	return true
}

@(private = "file")
_Ref_Target :: struct {
	kind:            _Ref_Target_Kind,
	name:            string,
	owner_type:      string, // Struct/Enum name for `.Struct_Or_Enum_Member`
	owner_pkg_dir:   string, // Package dir for `.Package_Symbol` or `.Struct_Or_Enum_Member`
	def_file:        string,
	def_offset:      int,
	local_proc:      ^ast.Proc_Lit,
	is_file_private: bool,
}

// Finds all semantic references for the identifier at `offset` in `doc` across:
//   1. `doc` itself (unsaved RAM)
//   2. Any additional open RAM documents (`open_docs`)
//   3. Closed `.odin` files in the same package and `workspace_dirs` on disk!
find_workspace_references :: proc(
	doc:            ^Document,
	index:          ^Package_Index,
	semantics:      ^Semantics_Store,
	offset:         int,
	open_docs:      []^Document = nil,
	workspace_dirs: []string = nil,
	allocator      := context.temp_allocator,
) -> []Reference_Site {
	if doc == nil || len(doc.src) == 0 do return nil
	id_s, id_e, has_id := ident_bounds_at(doc.src, offset)
	if !has_id do return nil
	sym_name := doc.src[id_s:id_e]

	actx, aok := make_analysis_context(doc, index, semantics, offset, .References, context.temp_allocator)
	if !aok do return nil
	defer destroy_analysis_context(&actx)

	target := _classify_ref_target(&actx, sym_name, id_s)
	if target.kind == .Unresolved do return nil
	out := make([dynamic]Reference_Site, 0, 16, allocator)
	seen := make(map[string]bool, 32, context.temp_allocator)

	add_site :: proc(out: ^[dynamic]Reference_Site, seen: ^map[string]bool, fpath, src: string, s_off, e_off: int, is_def: bool, alloc: runtime.Allocator) {
		if e_off <= s_off || s_off < 0 || e_off > len(src) do return
		key := fmt.tprintf("%s:%d", canonical_path_key(fpath, context.temp_allocator), s_off)
		if seen^[key] do return
		seen^[key] = true
		pos := offset_to_pos(src, s_off)
		// Extract single trimmed preview line
		ls := s_off
		for ls > 0 && src[ls - 1] != '\n' do ls -= 1
		le := e_off
		for le < len(src) && src[le] != '\n' && src[le] != '\r' do le += 1
		append(out, Reference_Site{
			file_path = strings.clone(fpath, alloc),
			start_off = s_off,
			end_off   = e_off,
			line      = pos.line,
			col       = pos.col,
			is_def    = is_def,
			preview   = strings.clone(strings.trim_space(src[ls:le]), alloc),
		})
	}

	// 1. If CBOR Semantics_Store has compiler-exact references for this entity, include them first!
	// Reject stale CBOR offsets whenever an open buffer has been edited since Stage-B ran,
	// and always enforce exact identifier boundaries.
	if semantics != nil && target.def_file != "" && target.kind != .Local_Binding {
		cbor_refs := semantics_find_references(semantics, target.def_file, target.def_offset, context.temp_allocator)
		for cr in cbor_refs {
			cr_key := canonical_path_key(cr.file, context.temp_allocator)
			// Find matching open doc (if any) to verify live buffer version against CBOR export version
			open_ver := u64(0)
			if doc != nil && doc.path_key == cr_key {
				open_ver = doc.version
			} else {
				for od in open_docs {
					if od != nil && od.path_key == cr_key {
						open_ver = od.version
						break
					}
				}
			}
			if open_ver != 0 && cr.doc_version != open_ver do continue
			r_src, has_s := _load_file_src_prefer_open(cr.file, doc, open_docs, context.temp_allocator)
			if !has_s do continue
			end_off := cr.offset + len(sym_name)
			if cr.offset >= 0 && end_off <= len(r_src) && r_src[cr.offset:end_off] == sym_name {
				is_id_ch :: #force_inline proc(c: byte) -> bool {
					return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
				}
				left_ok  := cr.offset == 0 || !is_id_ch(r_src[cr.offset - 1])
				right_ok := end_off == len(r_src) || !is_id_ch(r_src[end_off])
				if left_ok && right_ok {
					add_site(&out, &seen, cr.file, r_src, cr.offset, end_off, cr.is_def, allocator)
				}
			}
		}
	}

	// 2. Local variable / parameter: strictly walk ONLY `target.local_proc` inside `doc`!
	if target.kind == .Local_Binding {
		root: ^ast.Node = target.local_proc != nil ? (^ast.Node)(target.local_proc) : nil
		if root != nil {
			_collect_local_refs_in_proc(doc, index, semantics, root, target.name, target.def_offset, &out, &seen, add_site, allocator)
		}
		return out[:]
	}

	// 3. Collect candidate files (strictly declaring file only for `@(private="file")` symbols!)
	file_list := make([dynamic]string, 0, 32, context.temp_allocator)
	file_seen := make(map[string]bool, 64, context.temp_allocator)
	push_file :: proc(list: ^[dynamic]string, fseen: ^map[string]bool, p: string) {
		if p == "" do return
		k := canonical_path_key(p, context.temp_allocator)
		if fseen^[k] do return
		fseen^[k] = true
		append(list, p)
	}

	if target.is_file_private {
		owner_file := target.def_file != "" ? target.def_file : doc.path
		push_file(&file_list, &file_seen, owner_file)
	} else {
		push_file(&file_list, &file_seen, doc.path)
		for od in open_docs {
			if od != nil do push_file(&file_list, &file_seen, od.path)
		}
		if target.owner_pkg_dir != "" && os.is_dir(target.owner_pkg_dir) {
			_scan_odin_files_in_dir(target.owner_pkg_dir, &file_list, &file_seen, false)
		}
		if actx.cur_pkg_dir != "" && os.is_dir(actx.cur_pkg_dir) {
			_scan_odin_files_in_dir(actx.cur_pkg_dir, &file_list, &file_seen, false)
		}
		for wdir in workspace_dirs {
			if wdir != "" && os.is_dir(wdir) {
				_scan_odin_files_in_dir(wdir, &file_list, &file_seen, true)
			}
		}
	}

	// 4. Scan each candidate file with AST precision (skipping files that don't even contain `target.name`!)
	for fpath in file_list {
		f_doc, owns_doc := _get_or_parse_doc(fpath, doc, open_docs, target.name)
		if f_doc == nil do continue
		defer if owns_doc {
			document_destroy(f_doc, context.temp_allocator)
			free(f_doc, context.temp_allocator)
		}
		_collect_ast_refs_in_doc(f_doc, index, semantics, &target, &out, &seen, add_site, allocator)
	}

	slice.sort_by(out[:], proc(a, b: Reference_Site) -> bool {
		if a.file_path != b.file_path do return a.file_path < b.file_path
		return a.start_off < b.start_off
	})
	return out[:]
}

// Plans a safe workspace-wide rename across open AND closed `.odin` files!
plan_workspace_rename :: proc(
	doc:            ^Document,
	index:          ^Package_Index,
	semantics:      ^Semantics_Store,
	offset:         int,
	new_name:       string,
	open_docs:      []^Document = nil,
	workspace_dirs: []string = nil,
	allocator      := context.temp_allocator,
) -> (plan: Rename_Plan, ok: bool) {
	if doc == nil || !is_valid_rename_ident(new_name) do return {}, false
	id_s, id_e, has_id := ident_bounds_at(doc.src, offset)
	if !has_id do return {}, false
	old_name := doc.src[id_s:id_e]
	if old_name == new_name do return {}, false

	actx, aok := make_analysis_context(doc, index, semantics, offset, .References, context.temp_allocator)
	if !aok do return {}, false
	defer destroy_analysis_context(&actx)
	target := _classify_ref_target(&actx, old_name, id_s)
	if target.kind == .Unresolved do return {}, false

	refs := find_workspace_references(doc, index, semantics, offset, open_docs, workspace_dirs, context.temp_allocator)
	if len(refs) == 0 do return {}, false

	_File_Group :: struct {
		display_path: string,
		edits:        [dynamic]Text_Edit,
	}
	by_key := make(map[string]_File_Group, 8, context.temp_allocator)
	for r in refs {
		ck := canonical_path_key(r.file_path, context.temp_allocator)
		if ck == "" do ck = r.file_path
		if ck not_in by_key {
			by_key[ck] = _File_Group{
				display_path = r.file_path,
				edits        = make([dynamic]Text_Edit, 0, 8, allocator),
			}
		}
		grp := &by_key[ck]
		dup := false
		for ex in grp.edits {
			if ex.start_off == r.start_off && ex.end_off == r.end_off {
				dup = true
				break
			}
		}
		if dup do continue
		append(&grp.edits, Text_Edit{
			start_off = r.start_off,
			end_off   = r.end_off,
			new_text  = strings.clone(new_name, allocator),
		})
	}

	out_map := make(map[string][]Text_Edit, len(by_key), allocator)
	total := 0
	for _, grp in by_key {
		// Sort descending by `start_off` so applying edits in order never shifts earlier byte offsets!
		slice.sort_by(grp.edits[:], proc(a, b: Text_Edit) -> bool {
			return a.start_off > b.start_off
		})
		out_map[strings.clone(grp.display_path, allocator)] = grp.edits[:]
		total += len(grp.edits)
	}

	return Rename_Plan{
		old_name         = strings.clone(old_name, allocator),
		new_name         = strings.clone(new_name, allocator),
		is_local_scope   = target.kind == .Local_Binding,
		is_member_rename = target.kind == .Struct_Or_Enum_Member,
		edits_by_file    = out_map,
		total_edits    = total,
		files_touched  = len(out_map),
	}, true
}

// Applies a list of `Text_Edit`s (in any order — sorted descending internally) to `src`.
apply_text_edits :: proc(src: string, edits: []Text_Edit, allocator := context.temp_allocator) -> string {
	if len(edits) == 0 do return strings.clone(src, allocator)
	sorted := make([]Text_Edit, len(edits), context.temp_allocator)
	copy(sorted, edits)
	slice.sort_by(sorted, proc(a, b: Text_Edit) -> bool {
		return a.start_off > b.start_off
	})
	cur := strings.clone(src, context.temp_allocator)
	for ed in sorted {
		s := clamp(ed.start_off, 0, len(cur))
		e := clamp(ed.end_off, s, len(cur))
		cur = strings.concatenate({cur[:s], ed.new_text, cur[e:]}, context.temp_allocator)
	}
	return strings.clone(cur, allocator)
}

@(private = "file")
_classify_ref_target :: proc(actx: ^Analysis_Context, sym_name: string, id_off: int) -> _Ref_Target {
	// 1. Struct / Enum member access (`recv.sym_name` or field declaration inside `Struct_Type`)
	if actx.pctx.selector != nil && actx.pctx.field != nil && node_contains_offset(actx.pctx.field, id_off) {
		if recv, rok := resolve_expr_type(actx, actx.pctx.selector); rok && recv != nil {
			base := unwrap_type_alias(actx, recv)
			if base != nil {
				if sp, is_pkg := base.value.(Sym_Package); is_pkg {
					return _Ref_Target{
						kind          = .Package_Symbol,
						name          = sym_name,
						owner_pkg_dir = sp.dir_path,
					}
				}
				if base.kind == .Struct || base.kind == .Enum || base.kind == .Bit_Field {
					if _, own_name, own_pkg, mem_ok := resolve_member_with_owner(actx, base, sym_name); mem_ok {
						is_priv := (.Private_File in base.flags) && (own_name == "" || own_name == base.name)
						priv_file := base.file_path if is_priv else ""
						return _Ref_Target{
							kind            = .Struct_Or_Enum_Member,
							name            = sym_name,
							owner_type      = own_name != "" ? own_name : base.name,
							owner_pkg_dir   = own_pkg != "" ? own_pkg : base.pkg_dir,
							def_file        = priv_file,
							is_file_private = is_priv,
						}
					}
					return _Ref_Target{kind = .Unresolved}
				}
			}
		}
		// Never fall through from an unresolved `recv.field` selector to a local or package symbol!
		return _Ref_Target{kind = .Unresolved}
	}
	// 1b. Cursor directly on a struct/bit_field/enum member NAME (NEVER on its field type or enum value!)
	if actx.pctx.value_decl != nil && len(actx.pctx.value_decl.names) > 0 {
		on_member_name := false
		owner_matches_decl := false
		decl_val: ^ast.Expr = len(actx.pctx.value_decl.values) > 0 ? actx.pctx.value_decl.values[0] : nil
		if actx.pctx.bit_field_type != nil {
			for fld in actx.pctx.bit_field_type.fields {
				if fld != nil && fld.name != nil && node_contains_offset(fld.name, id_off) {
					on_member_name = true
					owner_matches_decl = (decl_val != nil && decl_val.derived_expr == actx.pctx.bit_field_type)
					break
				}
			}
		}
		if !on_member_name && actx.pctx.enum_type != nil {
			for ef in actx.pctx.enum_type.fields {
				if ef == nil do continue
				if fid, is_fid := ef.derived_expr.(^ast.Ident); is_fid && node_contains_offset(fid, id_off) {
					on_member_name = true
					owner_matches_decl = (decl_val != nil && decl_val.derived_expr == actx.pctx.enum_type)
					break
				} else if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv && fv.field != nil && node_contains_offset(fv.field, id_off) {
					on_member_name = true
					owner_matches_decl = (decl_val != nil && decl_val.derived_expr == actx.pctx.enum_type)
					break
				}
			}
		}
		if !on_member_name && actx.pctx.struct_type != nil && actx.pctx.struct_field != nil {
			for nm in actx.pctx.struct_field.names {
				if nm != nil && node_contains_offset(nm, id_off) {
					on_member_name = true
					owner_matches_decl = (decl_val != nil && decl_val.derived_expr == actx.pctx.struct_type)
					break
				}
			}
		}
		if on_member_name {
			if !owner_matches_decl do return _Ref_Target{kind = .Unresolved}
			if tid, is_id := actx.pctx.value_decl.names[0].derived_expr.(^ast.Ident); is_id {
				is_priv := false
				if tsym, tsok := resolve_ident_symbol(actx, tid.name); tsok && tsym != nil && (.Private_File in tsym.flags) {
					is_priv = true
				}
				return _Ref_Target{
					kind            = .Struct_Or_Enum_Member,
					name            = sym_name,
					owner_type      = tid.name,
					owner_pkg_dir   = actx.cur_pkg_dir,
					def_file        = actx.doc.path if is_priv else "",
					is_file_private = is_priv,
				}
			}
		}
	}
	// 1c. Cursor on composite literal field key (`MyStruct{ field = 1 }`)
	// Verify `field_value` is a DIRECT element of `comp_lit.elems` (never a named call arg inside `MyStruct{ x = fn(bar = 1) }`)!
	if actx.pctx.comp_lit != nil && actx.pctx.field_value != nil && node_contains_offset(actx.pctx.field_value.field, id_off) {
		is_direct_elem := false
		for el in actx.pctx.comp_lit.elems {
			if el != nil && el.derived_expr == actx.pctx.field_value {
				is_direct_elem = true
				break
			}
		}
		if is_direct_elem {
			st: ^Symbol = nil
			if actx.pctx.comp_lit.type != nil {
				if resolved_st, sok := resolve_type_expr(actx, actx.pctx.comp_lit.type); sok {
					st = resolved_st
				}
			} else if actx.doc != nil {
				if exp_actx, eok := make_analysis_context(actx.doc, actx.index, actx.semantics, actx.pctx.comp_lit.pos.offset, .References, context.temp_allocator); eok {
					defer destroy_analysis_context(&exp_actx)
					if exp_st, ok_exp := resolve_expected_type(&exp_actx); ok_exp {
						st = exp_st
					}
				}
			}
			if st != nil {
				if base := unwrap_type_alias(actx, st); base != nil && (base.kind == .Struct || base.kind == .Bit_Field) {
					if _, own_name, own_pkg, mem_ok := resolve_member_with_owner(actx, base, sym_name); mem_ok {
						is_priv := (.Private_File in base.flags) && (own_name == "" || own_name == base.name)
						return _Ref_Target{
							kind            = .Struct_Or_Enum_Member,
							name            = sym_name,
							owner_type      = own_name != "" ? own_name : base.name,
							owner_pkg_dir   = own_pkg != "" ? own_pkg : base.pkg_dir,
							def_file        = base.file_path if is_priv else "",
							is_file_private = is_priv,
						}
					}
				}
			}
			// Never fall through from an untyped/unresolved composite literal field key to local/package symbols!
			return _Ref_Target{kind = .Unresolved}
		}
	}
	// 1d. Cursor on implicit enum selector (`.Variant`)
	if actx.pctx.implicit_dot {
		if exp_sym, eok := resolve_expected_type(actx); eok && exp_sym != nil {
			base := unwrap_type_alias(actx, exp_sym)
			if base != nil && base.kind == .Bit_Set {
				if bs, is_bs := base.value.(Sym_Bit_Set); is_bs && bs.elem_expr != nil {
					if es, ok_e := resolve_type_expr(actx, bs.elem_expr, base.pkg_dir); ok_e && es != nil {
						base = unwrap_type_alias(actx, es)
					}
				}
			}
			if base != nil && base.kind == .Enum {
				if _, mem_ok := resolve_member_on_symbol(actx, base, sym_name); mem_ok {
					is_priv := .Private_File in base.flags
					return _Ref_Target{
						kind            = .Struct_Or_Enum_Member,
						name            = sym_name,
						owner_type      = base.name,
						owner_pkg_dir   = base.pkg_dir,
						def_file        = base.file_path if is_priv else "",
						is_file_private = is_priv,
					}
				}
			}
		}
		// Never fall through from an unresolved `.Variant` implicit selector to local/package symbols!
		return _Ref_Target{kind = .Unresolved}
	}

	// 2. Local variable / parameter vs bare `using`-exposed member (innermost offset wins!)
	loc, is_loc := actx.locals[sym_name]
	if _, own_name, own_pkg, own_sym, u_off, uok := resolve_using_member(actx, sym_name); uok && own_name != "" {
		if !is_loc || u_off > loc.offset {
			is_priv := own_sym != nil && (.Private_File in own_sym.flags)
			return _Ref_Target{
				kind            = .Struct_Or_Enum_Member,
				name            = sym_name,
				owner_type      = own_name,
				owner_pkg_dir   = own_pkg,
				def_file        = (own_sym != nil ? own_sym.file_path : "") if is_priv else "",
				is_file_private = is_priv,
			}
		}
	}
	if is_loc && actx.pctx.enclosing_proc != nil {
		return _Ref_Target{
			kind       = .Local_Binding,
			name       = sym_name,
			def_file   = actx.doc.path,
			def_offset = loc.offset,
			local_proc = loc.owner_proc != nil ? loc.owner_proc : actx.pctx.enclosing_proc,
		}
	}

	// 3. Package-level symbol (current doc, sibling file, or imported package) — reject primitives, builtins, import aliases, and unresolved idents!
	if sym, sok := resolve_ident_symbol(actx, sym_name); sok && sym != nil {
		if sym.kind == .Basic || sym.kind == .Untyped || sym.kind == .Unknown || sym.kind == .Package || (.Builtin in sym.flags) {
			return _Ref_Target{kind = .Unresolved}
		}
		if _, is_pkg := sym.value.(Sym_Package); is_pkg {
			return _Ref_Target{kind = .Unresolved}
		}
		is_priv := .Private_File in sym.flags
		def_f := sym.file_path
		if is_priv && def_f == "" && actx.doc != nil {
			def_f = actx.doc.path
		}
		return _Ref_Target{
			kind            = .Package_Symbol,
			name            = sym_name,
			owner_pkg_dir   = sym.pkg_dir != "" ? sym.pkg_dir : actx.cur_pkg_dir,
			def_file        = def_f,
			def_offset      = sym.offset,
			is_file_private = is_priv,
		}
	}
	return _Ref_Target{kind = .Unresolved}
}

@(private = "file")
_collect_local_refs_in_proc :: proc(
	doc:       ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	proc_node: ^ast.Node,
	name:      string,
	def_off:   int,
	out:       ^[dynamic]Reference_Site,
	seen:      ^map[string]bool,
	add_site:  proc(out: ^[dynamic]Reference_Site, seen: ^map[string]bool, fpath, src: string, s_off, e_off: int, is_def: bool, alloc: type_of(context.temp_allocator)),
	alloc:     type_of(context.temp_allocator),
) {
	// Pass 0: Locate the exact declaring scope node for `def_off` so renaming an inner
	// shadowed local NEVER leaks into an enclosing parameter or outer block variable!
	_Decl_Find_Ctx :: struct {
		name:         string,
		def_off:      int,
		scope_node:   ^ast.Node,
		decl_vd:      ^ast.Value_Decl,
		decl_range:   ^ast.Range_Stmt,
		decl_unroll:  ^ast.Unroll_Range_Stmt,
		decl_tswitch: ^ast.Type_Switch_Stmt,
		min_off:      int,
	}
	dfctx := _Decl_Find_Ctx{
		name       = name,
		def_off    = def_off,
		scope_node = proc_node,
		min_off    = proc_node.pos.offset,
	}
	dfv := ast.Visitor{
		data = &dfctx,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			c := (^_Decl_Find_Ctx)(vis.data)
			_vd_has_def :: proc(st: ^ast.Stmt, name: string, def_off: int) -> ^ast.Value_Decl {
				if st == nil do return nil
				if vd, is_vd := st.derived_stmt.(^ast.Value_Decl); is_vd {
					for nm in vd.names {
						if nm != nil {
							if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name == name && id.pos.offset == def_off {
								return vd
							}
						}
					}
				}
				return nil
			}
			#partial switch d in n.derived {
			case ^ast.Block_Stmt:
				for st in d.stmts {
					if vd := _vd_has_def(st, c.name, c.def_off); vd != nil {
						c.scope_node = d
						c.decl_vd    = vd
						c.min_off    = !vd.is_mutable ? d.pos.offset : c.def_off
						return nil
					}
				}
			case ^ast.Case_Clause:
				for st in d.body {
					if vd := _vd_has_def(st, c.name, c.def_off); vd != nil {
						c.scope_node = d
						c.decl_vd    = vd
						c.min_off    = !vd.is_mutable ? d.pos.offset : c.def_off
						return nil
					}
				}
			case ^ast.If_Stmt:
				if vd := _vd_has_def(d.init, c.name, c.def_off); vd != nil {
					c.scope_node = d; c.decl_vd = vd; c.min_off = c.def_off; return nil
				}
			case ^ast.For_Stmt:
				if vd := _vd_has_def(d.init, c.name, c.def_off); vd != nil {
					c.scope_node = d; c.decl_vd = vd; c.min_off = c.def_off; return nil
				}
			case ^ast.Switch_Stmt:
				if vd := _vd_has_def(d.init, c.name, c.def_off); vd != nil {
					c.scope_node = d; c.decl_vd = vd; c.min_off = c.def_off; return nil
				}
			case ^ast.Type_Switch_Stmt:
				if d.tag != nil {
					if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a && len(asg.lhs) > 0 && asg.lhs[0] != nil {
						lhs0 := asg.lhs[0]
						if ue, is_u := lhs0.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do lhs0 = ue.expr
						if id, is_id := lhs0.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset == c.def_off {
							c.scope_node = d; c.decl_tswitch = d; c.min_off = c.def_off; return nil
						}
					}
				}
			case ^ast.Range_Stmt:
				for v_expr in d.vals {
					if v_expr == nil do continue
					id_n := v_expr
					if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do id_n = ue.expr
					if id, is_id := id_n.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset == c.def_off {
						c.scope_node = d; c.decl_range = d; c.min_off = c.def_off; return nil
					}
				}
			case ^ast.Unroll_Range_Stmt:
				for v_expr in ([2]^ast.Expr{d.val0, d.val1}) {
					if v_expr == nil do continue
					id_n := v_expr
					if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do id_n = ue.expr
					if id, is_id := id_n.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset == c.def_off {
						c.scope_node = d; c.decl_unroll = d; c.min_off = c.def_off; return nil
					}
				}
			case ^ast.Proc_Lit:
				if d.type != nil {
					for fl in ([2]^ast.Field_List{d.type.params, d.type.results}) {
						if fl == nil do continue
						for fld in fl.list {
							if fld == nil do continue
							for nm in fld.names {
								if nm != nil {
									if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset == c.def_off {
										c.scope_node = d; c.min_off = d.pos.offset; return nil
									}
								}
							}
						}
					}
				}
			}
			return vis
		},
	}
	ast.walk(&dfv, proc_node)

	_Loc_Ctx :: struct {
		doc:             ^Document,
		index:           ^Package_Index,
		semantics:       ^Semantics_Store,
		name:            string,
		def_off:         int,
		min_off:         int,
		scope_node:      ^ast.Node,
		decl_vd:         ^ast.Value_Decl,
		decl_range:      ^ast.Range_Stmt,
		decl_unroll:     ^ast.Unroll_Range_Stmt,
		decl_tswitch:    ^ast.Type_Switch_Stmt,
		out:             ^[dynamic]Reference_Site,
		seen:            ^map[string]bool,
		add_site:        type_of(add_site),
		alloc:           type_of(alloc),
		shadowed_blocks: [dynamic][2]int, // [start, end] byte spans of inner blocks shadowing `name`
		using_scopes:    [dynamic][2]int, // [start, end] spans where a `using` stmt/decl/param may shadow `name`
		skip_label_offs: map[int]bool,
	}
	lctx := _Loc_Ctx{
		doc             = doc,
		index           = index,
		semantics       = semantics,
		name            = name,
		def_off         = def_off,
		min_off         = dfctx.min_off,
		scope_node      = dfctx.scope_node,
		decl_vd         = dfctx.decl_vd,
		decl_range      = dfctx.decl_range,
		decl_unroll     = dfctx.decl_unroll,
		decl_tswitch    = dfctx.decl_tswitch,
		out             = out,
		seen            = seen,
		add_site        = add_site,
		alloc           = alloc,
		shadowed_blocks = make([dynamic][2]int, 0, 4, context.temp_allocator),
		using_scopes    = make([dynamic][2]int, 0, 4, context.temp_allocator),
		skip_label_offs = make(map[int]bool, 4, context.temp_allocator),
	}

	// Pass 1: locate any inner block/case/if/for/range/unroll/switch/type-switch/nested-proc scope inside `scope_node`
	// that re-declares `name` at an offset != `def_off` (keeping RHS initializer expressions unshadowed!)
	sv := ast.Visitor{
		data = &lctx,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			c := (^_Loc_Ctx)(vis.data)
			_shadow_vd_in_scope :: proc(c: ^_Loc_Ctx, vd: ^ast.Value_Decl, scope_pos, scope_end: int) {
				for nm in vd.names {
					if nm == nil do continue
					if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset != c.def_off {
						if !vd.is_mutable {
							// Odin block-local constant declarations (`x :: 5`, `x :: proc() {}`, `x :: struct{}`)
							// are order-independent across their entire enclosing block!
							append(&c.shadowed_blocks, [2]int{scope_pos, scope_end})
							return
						}
						append(&c.shadowed_blocks, [2]int{id.pos.offset, id.end.offset})
						if vd.end.offset < scope_end {
							append(&c.shadowed_blocks, [2]int{vd.end.offset, scope_end})
						}
					}
				}
			}
			_check_init_decl :: proc(c: ^_Loc_Ctx, init_st: ^ast.Stmt, scope_pos, scope_end: int) {
				if init_st == nil do return
				if vd, is_vd := init_st.derived_stmt.(^ast.Value_Decl); is_vd {
					if !(c.def_off >= scope_pos && c.def_off <= scope_end) {
						_shadow_vd_in_scope(c, vd, scope_pos, scope_end)
					}
				}
			}
			#partial switch d in n.derived {
			case ^ast.Block_Stmt:
				for st in d.stmts {
					if st == nil do continue
					if us, is_us := st.derived_stmt.(^ast.Using_Stmt); is_us {
						if us.pos.offset > c.def_off || !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							append(&c.using_scopes, [2]int{us.end.offset, d.end.offset})
						}
					} else if vd, is_vd := st.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.is_using && (vd.pos.offset > c.def_off || !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset)) {
							append(&c.using_scopes, [2]int{vd.end.offset, d.end.offset})
						}
						if d == c.scope_node {
							if vd.pos.offset > c.def_off {
								_shadow_vd_in_scope(c, vd, d.pos.offset, d.end.offset)
							}
						} else if !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							_shadow_vd_in_scope(c, vd, d.pos.offset, d.end.offset)
						}
					}
				}
			case ^ast.Case_Clause:
				for st in d.body {
					if st == nil do continue
					if us, is_us := st.derived_stmt.(^ast.Using_Stmt); is_us {
						if us.pos.offset > c.def_off || !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							append(&c.using_scopes, [2]int{us.end.offset, d.end.offset})
						}
					} else if vd, is_vd := st.derived_stmt.(^ast.Value_Decl); is_vd {
						if vd.is_using && (vd.pos.offset > c.def_off || !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset)) {
							append(&c.using_scopes, [2]int{vd.end.offset, d.end.offset})
						}
						if d == c.scope_node {
							if vd.pos.offset > c.def_off {
								_shadow_vd_in_scope(c, vd, d.pos.offset, d.end.offset)
							}
						} else if !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							_shadow_vd_in_scope(c, vd, d.pos.offset, d.end.offset)
						}
					}
				}
			case ^ast.If_Stmt:
				_check_init_decl(c, d.init, d.pos.offset, d.end.offset)
			case ^ast.For_Stmt:
				_check_init_decl(c, d.init, d.pos.offset, d.end.offset)
			case ^ast.Switch_Stmt:
				_check_init_decl(c, d.init, d.pos.offset, d.end.offset)
			case ^ast.Type_Switch_Stmt:
				if d.tag != nil {
					if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a && len(asg.lhs) > 0 && asg.lhs[0] != nil {
						lhs0 := asg.lhs[0]
						if ue, is_u := lhs0.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do lhs0 = ue.expr
						if id, is_id := lhs0.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset != c.def_off {
							if !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
								append(&c.shadowed_blocks, [2]int{id.pos.offset, id.end.offset})
								if d.body != nil {
									append(&c.shadowed_blocks, [2]int{d.body.pos.offset, d.end.offset})
								}
							}
						}
					}
				}
			case ^ast.Range_Stmt:
				for v_expr in d.vals {
					if v_expr == nil do continue
					id_n := v_expr
					if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do id_n = ue.expr
					if id, is_id := id_n.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset != c.def_off {
						if !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							append(&c.shadowed_blocks, [2]int{id.pos.offset, id.end.offset})
							if d.body != nil {
								append(&c.shadowed_blocks, [2]int{d.body.pos.offset, d.end.offset})
							}
						}
					}
				}
			case ^ast.Unroll_Range_Stmt:
				for v_expr in ([2]^ast.Expr{d.val0, d.val1}) {
					if v_expr == nil do continue
					id_n := v_expr
					if ue, is_u := v_expr.derived_expr.(^ast.Unary_Expr); is_u && ue.expr != nil do id_n = ue.expr
					if id, is_id := id_n.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset != c.def_off {
						if !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
							append(&c.shadowed_blocks, [2]int{id.pos.offset, id.end.offset})
							if d.body != nil {
								append(&c.shadowed_blocks, [2]int{d.body.pos.offset, d.end.offset})
							}
						}
					}
				}
			case ^ast.Proc_Lit:
				// In Odin, nested proc literals cannot capture outer runtime locals (only constants).
				if d != c.scope_node && !(c.def_off >= d.pos.offset && c.def_off <= d.end.offset) {
					is_const_decl := c.decl_vd != nil && !c.decl_vd.is_mutable
					if !is_const_decl {
						append(&c.shadowed_blocks, [2]int{d.pos.offset, d.end.offset})
					} else if d.type != nil {
						for fl in ([2]^ast.Field_List{d.type.params, d.type.results}) {
							if fl == nil do continue
							for fld in fl.list {
								if fld == nil do continue
								if .Using in fld.flags {
									append(&c.using_scopes, [2]int{d.pos.offset, d.end.offset})
								}
								for nm in fld.names {
									if nm == nil do continue
									if id, is_id := nm.derived_expr.(^ast.Ident); is_id && id.name == c.name && id.pos.offset != c.def_off {
										append(&c.shadowed_blocks, [2]int{d.pos.offset, d.end.offset})
									}
								}
							}
						}
					}
				}
			}
			return vis
		},
	}
	ast.walk(&sv, lctx.scope_node)

	v := ast.Visitor{
		data = &lctx,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			c := (^_Loc_Ctx)(vis.data)
			// Skip non-value identifier positions (`.field`, `Foo{ field = ... }`, local struct/bit_field/enum decls, labels, proc type param names)
			#partial switch d in n.derived {
			case ^ast.Selector_Expr:
				ast.walk(vis, d.expr)
				return nil
			case ^ast.Selector_Call_Expr:
				ast.walk(vis, d.expr)
				if d.call != nil {
					if ce, is_ce := d.call.derived_expr.(^ast.Call_Expr); is_ce {
						for arg in ce.args do ast.walk(vis, arg)
					}
				}
				return nil
			case ^ast.Attribute:
				return nil
			case ^ast.Implicit_Selector_Expr:
				return nil
			case ^ast.Field_Value:
				ast.walk(vis, d.value)
				return nil
			case ^ast.Branch_Stmt:
				return nil
			case ^ast.Block_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.If_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.For_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Unroll_Range_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				if d == c.decl_unroll {
					ast.walk(vis, d.val0)
					ast.walk(vis, d.val1)
					ast.walk(vis, d.body)
					return nil
				}
			case ^ast.Switch_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Or_Branch_Expr:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Struct_Type:
				if d.fields != nil {
					for fld in d.fields.list {
						if fld == nil do continue
						ast.walk(vis, fld.type)
						ast.walk(vis, fld.default_value)
					}
				}
				return nil
			case ^ast.Bit_Field_Type:
				ast.walk(vis, d.backing_type)
				for fld in d.fields {
					if fld == nil do continue
					ast.walk(vis, fld.type)
					ast.walk(vis, fld.bit_size)
				}
				return nil
			case ^ast.Enum_Type:
				ast.walk(vis, d.base_type)
				for ef in d.fields {
					if ef == nil do continue
					if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv {
						ast.walk(vis, fv.value)
					}
				}
				return nil
			case ^ast.Proc_Type:
				is_own_proc_type := false
				if pl, ok_pl := c.scope_node.derived.(^ast.Proc_Lit); ok_pl && pl.type == d {
					is_own_proc_type = true
				}
				if !is_own_proc_type {
					for fl in ([2]^ast.Field_List{d.params, d.results}) {
						if fl == nil do continue
						for fld in fl.list {
							if fld == nil do continue
							ast.walk(vis, fld.type)
							ast.walk(vis, fld.default_value)
						}
					}
					return nil
				}
			case ^ast.Value_Decl:
				if d == c.decl_vd {
					for nm in d.names do ast.walk(vis, nm)
					ast.walk(vis, d.type)
					if !d.is_mutable {
						for val in d.values do ast.walk(vis, val)
					}
					return nil
				}
			case ^ast.Range_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				if d == c.decl_range {
					for val in d.vals do ast.walk(vis, val)
					ast.walk(vis, d.body)
					return nil
				}
			case ^ast.Type_Switch_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				if d == c.decl_tswitch {
					if d.tag != nil {
						if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a {
							for l in asg.lhs do ast.walk(vis, l)
						}
					}
					ast.walk(vis, d.body)
					return nil
				}
			case ^ast.Ident:
				if d.name == c.name && d.pos.offset >= c.min_off && !(d.pos.offset in c.skip_label_offs) {
					for sb in c.shadowed_blocks {
						if d.pos.offset >= sb[0] && d.pos.offset <= sb[1] {
							return vis
						}
					}
					if d.pos.offset != c.def_off && len(c.using_scopes) > 0 {
						in_using := false
						for us in c.using_scopes {
							if d.pos.offset >= us[0] && d.pos.offset <= us[1] {
								in_using = true
								break
							}
						}
						if in_using {
							if actx, aok := make_analysis_context(c.doc, c.index, c.semantics, d.pos.offset, .References, context.temp_allocator); aok {
								defer destroy_analysis_context(&actx)
								if _, _, _, _, u_off, u_shadow := resolve_using_member(&actx, c.name); u_shadow && u_off > c.def_off {
									return vis
								}
							}
						}
					}
					c.add_site(c.out, c.seen, c.doc.path, c.doc.src, d.pos.offset, d.end.offset, d.pos.offset == c.def_off, c.alloc)
				}
			}
			return vis
		},
	}
	ast.walk(&v, lctx.scope_node)
}

@(private = "file")
_collect_ast_refs_in_doc :: proc(
	f_doc:     ^Document,
	index:     ^Package_Index,
	semantics: ^Semantics_Store,
	target:    ^_Ref_Target,
	out:       ^[dynamic]Reference_Site,
	seen:      ^map[string]bool,
	add_site:  proc(out: ^[dynamic]Reference_Site, seen: ^map[string]bool, fpath, src: string, s_off, e_off: int, is_def: bool, alloc: type_of(context.temp_allocator)),
	alloc:     type_of(context.temp_allocator),
) {
	f_dir, _ := strings.replace_all(filepath.dir(f_doc.path), "\\", "/", context.temp_allocator)
	same_pkg := canonical_path_key(f_dir, context.temp_allocator) == canonical_path_key(target.owner_pkg_dir, context.temp_allocator)
	if target.is_file_private && target.def_file != "" {
		if canonical_path_key(f_doc.path, context.temp_allocator) != canonical_path_key(target.def_file, context.temp_allocator) {
			return
		}
	}
	if !target.is_file_private && same_pkg && target.def_file != "" &&
	   canonical_path_key(f_doc.path, context.temp_allocator) != canonical_path_key(target.def_file, context.temp_allocator) {
		doc_syms := collect_document_top_symbols(f_doc, nil, context.temp_allocator)
		check_nm := target.name if target.kind == .Package_Symbol else target.owner_type
		if check_nm != "" {
			if ds, has_ds := doc_syms[check_nm]; has_ds && ds != nil && (.Private_File in ds.flags) {
				return
			}
		}
	}

	// Find import alias in `f_doc` pointing to `target.owner_pkg_dir` (if external package!)
	imported_alias := ""
	imported_using := false
	if !same_pkg && index != nil && target.owner_pkg_dir != "" {
		owner_key := canonical_path_key(target.owner_pkg_dir, context.temp_allocator)
		for imp in f_doc.imports {
			if dir, dok := index_resolve_import_dir(index, imp.full_path, f_dir, context.temp_allocator); dok {
				if canonical_path_key(dir, context.temp_allocator) == owner_key {
					imported_alias = imp.alias
					if imp.is_using do imported_using = true
					break
				}
			}
		}
		if target.kind == .Package_Symbol && imported_alias == "" && !imported_using do return
	}

	_Doc_Ref_Ctx :: struct {
		f_doc:          ^Document,
		index:          ^Package_Index,
		semantics:      ^Semantics_Store,
		target:         ^_Ref_Target,
		same_pkg:       bool,
		imported_alias: string,
		imported_using: bool,
		out:             ^[dynamic]Reference_Site,
		seen:            ^map[string]bool,
		add_site:        type_of(add_site),
		alloc:           type_of(alloc),
		skip_label_offs: map[int]bool,
	}
	rctx := _Doc_Ref_Ctx{f_doc, index, semantics, target, same_pkg, imported_alias, imported_using, out, seen, add_site, alloc, make(map[int]bool, 4, context.temp_allocator)}

	_pkg_dir_matches :: proc(a, b: string) -> bool {
		if a == "" || b == "" do return true
		return canonical_path_key(a, context.temp_allocator) == canonical_path_key(b, context.temp_allocator)
	}

	v := ast.Visitor{
		data = &rctx,
		visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			c := (^_Doc_Ref_Ctx)(vis.data)

			if c.target.kind == .Struct_Or_Enum_Member {
				#partial switch d in n.derived {
				case ^ast.Value_Decl:
					// Check struct/bit_field/enum declaration itself (`Target_Struct :: struct { field: T }`)
					if c.same_pkg && len(d.names) == 1 && len(d.values) == 1 && d.names[0] != nil && d.values[0] != nil {
						if tid, is_id := d.names[0].derived_expr.(^ast.Ident); is_id && tid.name == c.target.owner_type {
							if st, is_st := d.values[0].derived_expr.(^ast.Struct_Type); is_st && st.fields != nil {
								for fld in st.fields.list {
									if fld == nil do continue
									for nm in fld.names {
										if nm == nil do continue
										if fid, is_fid := nm.derived_expr.(^ast.Ident); is_fid && fid.name == c.target.name {
											c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid.pos.offset, fid.end.offset, true, c.alloc)
										}
									}
								}
							} else if bf, is_bf := d.values[0].derived_expr.(^ast.Bit_Field_Type); is_bf {
								for fld in bf.fields {
									if fld != nil && fld.name != nil {
										if fid, is_fid := fld.name.derived_expr.(^ast.Ident); is_fid && fid.name == c.target.name {
											c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid.pos.offset, fid.end.offset, true, c.alloc)
										}
									}
								}
							} else if en, is_en := d.values[0].derived_expr.(^ast.Enum_Type); is_en {
								for ef in en.fields {
									if ef == nil do continue
									if fid, is_fid := ef.derived_expr.(^ast.Ident); is_fid && fid.name == c.target.name {
										c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid.pos.offset, fid.end.offset, true, c.alloc)
									} else if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv && fv.field != nil {
										if fid2, is_fid2 := fv.field.derived_expr.(^ast.Ident); is_fid2 && fid2.name == c.target.name {
											c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid2.pos.offset, fid2.end.offset, true, c.alloc)
										}
									}
								}
							}
						}
					}
					// Walk value/type expressions (skipping `d.names` so local decls don't falsely match bare `using` refs).
					ast.walk(vis, d.type)
					for val in d.values do ast.walk(vis, val)
					return nil
				case ^ast.Selector_Expr:
					if d.field != nil && d.field.name == c.target.name {
						if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, d.field.pos.offset, .References, context.temp_allocator); ok {
							defer destroy_analysis_context(&actx)
							if recv, rok := resolve_expr_type(&actx, d.expr); rok && recv != nil {
								if _, own_name, own_pkg, mok := resolve_member_with_owner(&actx, recv, c.target.name); mok {
									if own_name == c.target.owner_type && _pkg_dir_matches(own_pkg, c.target.owner_pkg_dir) {
										c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, d.field.pos.offset, d.field.end.offset, false, c.alloc)
									}
								}
							}
						}
					}
					ast.walk(vis, d.expr)
					return nil
				case ^ast.Selector_Call_Expr:
					if d.call != nil {
						if ce, is_ce := d.call.derived_expr.(^ast.Call_Expr); is_ce && ce.expr != nil {
							if fid, is_fid := ce.expr.derived_expr.(^ast.Ident); is_fid && fid.name == c.target.name {
								if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, fid.pos.offset, .References, context.temp_allocator); ok {
									defer destroy_analysis_context(&actx)
									if recv, rok := resolve_expr_type(&actx, d.expr); rok && recv != nil {
										if _, own_name, own_pkg, mok := resolve_member_with_owner(&actx, recv, c.target.name); mok {
											if own_name == c.target.owner_type && _pkg_dir_matches(own_pkg, c.target.owner_pkg_dir) {
												c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid.pos.offset, fid.end.offset, false, c.alloc)
											}
										}
									}
								}
							}
							ast.walk(vis, d.expr)
							for arg in ce.args do ast.walk(vis, arg)
							return nil
						}
					}
					ast.walk(vis, d.expr)
					return nil
				case ^ast.Attribute:
					for el in d.elems {
						if el == nil do continue
						if fv, is_fv := el.derived_expr.(^ast.Field_Value); is_fv {
							ast.walk(vis, fv.value)
						}
					}
					return nil
				case ^ast.Implicit_Selector_Expr:
					if d.field != nil && d.field.name == c.target.name {
						if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, d.field.pos.offset, .References, context.temp_allocator); ok {
							defer destroy_analysis_context(&actx)
							if exp_sym, eok := resolve_expected_type(&actx); eok && exp_sym != nil {
								base := unwrap_type_alias(&actx, exp_sym)
								if base != nil && base.kind == .Bit_Set {
									if bs, is_bs := base.value.(Sym_Bit_Set); is_bs && bs.elem_expr != nil {
										if es, ok_e := resolve_type_expr(&actx, bs.elem_expr, base.pkg_dir); ok_e && es != nil {
											base = unwrap_type_alias(&actx, es)
										}
									}
								}
								if base != nil && base.name == c.target.owner_type && _pkg_dir_matches(base.pkg_dir, c.target.owner_pkg_dir) {
									c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, d.field.pos.offset, d.field.end.offset, false, c.alloc)
								}
							}
						}
					}
					return nil
				case ^ast.Comp_Lit:
					if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, d.pos.offset, .References, context.temp_allocator); ok {
						defer destroy_analysis_context(&actx)
						st: ^Symbol = nil
						if d.type != nil {
							if resolved_st, sok := resolve_type_expr(&actx, d.type); sok do st = resolved_st
						} else {
							if exp_st, eok := resolve_expected_type(&actx); eok do st = exp_st
						}
						if st != nil {
							if _, own_name, own_pkg, mok := resolve_member_with_owner(&actx, st, c.target.name); mok &&
							   own_name == c.target.owner_type && _pkg_dir_matches(own_pkg, c.target.owner_pkg_dir) {
								for el in d.elems {
									if el == nil do continue
									if fv, is_fv := el.derived_expr.(^ast.Field_Value); is_fv && fv.field != nil {
										if fid, is_id := fv.field.derived_expr.(^ast.Ident); is_id && fid.name == c.target.name {
											c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, fid.pos.offset, fid.end.offset, false, c.alloc)
										}
									}
								}
							}
						}
					}
				case ^ast.Field_Value:
					ast.walk(vis, d.value)
					return nil
				case ^ast.Struct_Type:
					if d.fields != nil {
						for fld in d.fields.list {
							if fld == nil do continue
							ast.walk(vis, fld.type)
							ast.walk(vis, fld.default_value)
						}
					}
					return nil
				case ^ast.Bit_Field_Type:
					ast.walk(vis, d.backing_type)
					for fld in d.fields {
						if fld == nil do continue
						ast.walk(vis, fld.type)
						ast.walk(vis, fld.bit_size)
					}
					return nil
				case ^ast.Enum_Type:
					ast.walk(vis, d.base_type)
					for ef in d.fields {
						if ef == nil do continue
						if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv {
							ast.walk(vis, fv.value)
						}
					}
					return nil
				case ^ast.Proc_Type:
					for fl in ([2]^ast.Field_List{d.params, d.results}) {
						if fl == nil do continue
						for fld in fl.list {
							if fld == nil do continue
							ast.walk(vis, fld.type)
							ast.walk(vis, fld.default_value)
						}
					}
					return nil
				case ^ast.Branch_Stmt:
					return nil
				case ^ast.Block_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				case ^ast.If_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				case ^ast.For_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				case ^ast.Switch_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				case ^ast.Or_Branch_Expr:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				case ^ast.Range_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
					ast.walk(vis, d.expr)
					ast.walk(vis, d.body)
					return nil
				case ^ast.Unroll_Range_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
					ast.walk(vis, d.expr)
					ast.walk(vis, d.body)
					return nil
				case ^ast.Type_Switch_Stmt:
					if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
					if d.tag != nil {
						if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a {
							for r in asg.rhs do ast.walk(vis, r)
						} else {
							ast.walk(vis, d.tag)
						}
					}
					ast.walk(vis, d.body)
					return nil
				case ^ast.Ident:
					// Match bare member references accessed through `using` params, `using` locals, or `using` statements!
					if d.name == c.target.name && !(d.pos.offset in c.skip_label_offs) {
						if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, d.pos.offset, .References, context.temp_allocator); ok {
							defer destroy_analysis_context(&actx)
							loc, is_loc := actx.locals[d.name]
							if _, own_name, own_pkg, _, u_off, uok := resolve_using_member(&actx, d.name); uok && (!is_loc || u_off > loc.offset) {
								if own_name == c.target.owner_type && _pkg_dir_matches(own_pkg, c.target.owner_pkg_dir) {
									c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, d.pos.offset, d.end.offset, false, c.alloc)
								}
							}
						}
					}
				}
				return vis
			}

			// `.Package_Symbol`:
			#partial switch d in n.derived {
			case ^ast.Selector_Expr:
				if !c.same_pkg && c.imported_alias != "" && d.expr != nil && d.field != nil && d.field.name == c.target.name {
					if xid, is_x := d.expr.derived_expr.(^ast.Ident); is_x && xid.name == c.imported_alias {
						shadowed := false
						if actx, aok := make_analysis_context(c.f_doc, c.index, c.semantics, xid.pos.offset, .References, context.temp_allocator); aok {
							defer destroy_analysis_context(&actx)
							if _, is_loc := actx.locals[xid.name]; is_loc {
								shadowed = true
							} else if _, _, _, _, _, u_sh := resolve_using_member(&actx, xid.name); u_sh {
								shadowed = true
							}
						}
						if !shadowed {
							c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, d.field.pos.offset, d.field.end.offset, false, c.alloc)
						}
					}
				}
				// Walk `d.expr` only so we don't treat unrelated `foo.target_name` as a package ref!
				ast.walk(vis, d.expr)
				return nil
			case ^ast.Selector_Call_Expr:
				ast.walk(vis, d.expr)
				if d.call != nil {
					if ce, is_ce := d.call.derived_expr.(^ast.Call_Expr); is_ce {
						for arg in ce.args do ast.walk(vis, arg)
					}
				}
				return nil
			case ^ast.Attribute:
				for el in d.elems {
					if el == nil do continue
					if fv, is_fv := el.derived_expr.(^ast.Field_Value); is_fv {
						ast.walk(vis, fv.value)
					}
				}
				return nil
			case ^ast.Field_Value:
				ast.walk(vis, d.value)
				return nil
			case ^ast.Implicit_Selector_Expr:
				return nil
			case ^ast.Struct_Type:
				// NEVER rename struct field names during a package-symbol rename; only walk field types & defaults!
				if d.fields != nil {
					for fld in d.fields.list {
						if fld == nil do continue
						ast.walk(vis, fld.type)
						ast.walk(vis, fld.default_value)
					}
				}
				return nil
			case ^ast.Bit_Field_Type:
				ast.walk(vis, d.backing_type)
				for fld in d.fields {
					if fld == nil do continue
					ast.walk(vis, fld.type)
					ast.walk(vis, fld.bit_size)
				}
				return nil
			case ^ast.Enum_Type:
				ast.walk(vis, d.base_type)
				for ef in d.fields {
					if ef == nil do continue
					if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv {
						ast.walk(vis, fv.value)
					}
				}
				return nil
			case ^ast.Proc_Type:
				// NEVER rename proc param/result names (including function-pointer struct fields & type aliases)!
				for fl in ([2]^ast.Field_List{d.params, d.results}) {
					if fl == nil do continue
					for fld in fl.list {
						if fld == nil do continue
						ast.walk(vis, fld.type)
						ast.walk(vis, fld.default_value)
					}
				}
				return nil
			case ^ast.Branch_Stmt:
				return nil
			case ^ast.Block_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.If_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.For_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Unroll_Range_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				ast.walk(vis, d.expr)
				ast.walk(vis, d.body)
				return nil
			case ^ast.Switch_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Or_Branch_Expr:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
			case ^ast.Type_Switch_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				if d.tag != nil {
					if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a {
						for r in asg.rhs do ast.walk(vis, r)
					} else {
						ast.walk(vis, d.tag)
					}
				}
				ast.walk(vis, d.body)
				return nil
			case ^ast.Range_Stmt:
				if d.label != nil do c.skip_label_offs[d.label.pos.offset] = true
				ast.walk(vis, d.expr)
				ast.walk(vis, d.body)
				return nil
			case ^ast.Ident:
				if (c.same_pkg || c.imported_using) && d.name == c.target.name && !(d.pos.offset in c.skip_label_offs) {
					// Make sure it is NOT shadowed by a file-local import alias in this file!
					if c.f_doc != nil {
						for imp in c.f_doc.imports {
							if imp.alias == c.target.name {
								return vis
							}
						}
					}
					// For cross-package `using import`, package-scope declarations in the importing
					// package shadow the `using`-imported symbol in Odin.
					if c.imported_using && !c.same_pkg && c.f_doc != nil {
						shadowed_pkg := false
						f_dir := filepath.dir(c.f_doc.path)
						if c.index != nil && f_dir != "" {
							if fp := index_acquire_package(c.index, f_dir); fp != nil {
								defer index_release_package(fp)
								if _, has := fp.symbols[c.target.name]; has do shadowed_pkg = true
							}
						}
						if !shadowed_pkg {
							for top_d in c.f_doc.ast_file.decls {
								if vd, is_vd := top_d.derived_stmt.(^ast.Value_Decl); is_vd {
									for nm in vd.names {
										if nid, is_id := nm.derived_expr.(^ast.Ident); is_id && nid.name == c.target.name {
											shadowed_pkg = true
											break
										}
									}
									if shadowed_pkg do break
								}
							}
						}
						if shadowed_pkg do return vis
					}
					// Make sure it is NOT shadowed by a local variable OR a `using` param/local/statement member!
					if actx, ok := make_analysis_context(c.f_doc, c.index, c.semantics, d.pos.offset, .References, context.temp_allocator); ok {
						defer destroy_analysis_context(&actx)
						if _, shadowed := actx.locals[c.target.name]; shadowed {
							return vis
						}
						if _, _, _, _, _, u_shadow := resolve_using_member(&actx, c.target.name); u_shadow {
							return vis
						}
					}
					c.add_site(c.out, c.seen, c.f_doc.path, c.f_doc.src, d.pos.offset, d.end.offset, c.same_pkg && d.pos.offset == c.target.def_offset, c.alloc)
				}
			}
			return vis
		},
	}

	for decl in f_doc.ast_file.decls {
		if decl != nil do ast.walk(&v, decl)
	}
}

@(private = "file")
_load_file_src_prefer_open :: proc(fpath: string, active: ^Document, open_docs: []^Document, alloc: type_of(context.temp_allocator)) -> (string, bool) {
	k := canonical_path_key(fpath, context.temp_allocator)
	if active != nil && active.path_key == k do return active.src, true
	for od in open_docs {
		if od != nil && od.path_key == k do return od.src, true
	}
	if raw, err := os.read_entire_file(fpath, alloc); err == nil {
		return string(raw), true
	}
	return "", false
}

@(private = "file")
_get_or_parse_doc :: proc(fpath: string, active: ^Document, open_docs: []^Document, must_contain: string) -> (d: ^Document, owns: bool) {
	k := canonical_path_key(fpath, context.temp_allocator)
	if active != nil && active.path_key == k do return active, false
	for od in open_docs {
		if od != nil && od.path_key == k do return od, false
	}
	raw, err := os.read_entire_file(fpath, context.temp_allocator)
	if err != nil do return nil, false
	src := string(raw)
	if must_contain != "" && !strings.contains(src, must_contain) {
		return nil, false
	}
	doc := new(Document, context.temp_allocator)
	if !document_init(doc, fpath, context.temp_allocator) {
		free(doc, context.temp_allocator)
		return nil, false
	}
	document_update(doc, src, 1)
	return doc, true
}

@(private = "file")
_scan_odin_files_in_dir :: proc(dir: string, out: ^[dynamic]string, seen: ^map[string]bool, recursive: bool, depth: int = 0) {
	if depth > 6 do return
	dh, err := os.open(dir)
	if err != nil do return
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return
	for e in entries {
		if strings.has_prefix(e.name, ".") do continue
		full, _ := filepath.join({dir, e.name}, context.temp_allocator)
		norm, _ := strings.replace_all(full, "\\", "/", context.temp_allocator)
		if e.type == .Directory {
			if recursive && e.name != "builds" && e.name != "library" && e.name != "tools" && e.name != "external" {
				_scan_odin_files_in_dir(norm, out, seen, true, depth + 1)
			}
			continue
		}
		if e.type != .Regular || !strings.has_suffix(e.name, ".odin") do continue
		k := canonical_path_key(norm, context.temp_allocator)
		if seen^[k] do continue
		seen^[k] = true
		append(out, norm)
	}
}
