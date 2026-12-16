package code_studio

// Code Studio diagnostic matching, line quick-fix builder/applicator & using-space source injection.

import "core:fmt"
import "core:odin/ast"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "haati:engine"
import core "haati:engine/core"
import intel "haati:editor/odin_intel"

// =============================================================================
// Shared Syntax-Highlighted + Autocomplete + Zoomable Code Surface Renderer
// =============================================================================

Quick_Fix_Kind :: enum {
	Comment_Line,
	Remove_Line,
	Suppress_Unused_Var,
	Replace_Ident,
	Inject_Import,
	Open_Imports_Popup,
	Migrate_Legacy_Import,
	Migrate_All_Legacy_Imports,
	Insert_Component_Base,
	Rewrite_Immutable_Param_Local,
	Rewrite_Immutable_Param_Pointer,
	Fix_Package_Decl,
	Insert_Package_Decl,
	Fill_Exhaustive_Switch,
	Replace_Line,
	Organize_Imports,
	Qualify_And_Import,
	Pack_Struct_Fields,
}

Quick_Fix_Action :: struct {
	kind:        Quick_Fix_Kind,
	label:       string,
	old_ident:   string,
	replacement: string,
	spec_id:     string,
	target_line: int,
}

// Returns true when diagnostic `diag_file` applies to `active_file` (filtering out
// diagnostics emitted for sibling files in the same Odin package).
diagnostic_matches_active_file :: proc(diag_file, active_file: string) -> bool {
	df, _ := strings.replace_all(strings.trim_space(diag_file), "\\", "/", context.temp_allocator)
	af, _ := strings.replace_all(strings.trim_space(active_file), "\\", "/", context.temp_allocator)
	if df == "" || af == "" do return true
	if df == "in_ram_buffer.odin" || df == "<ram>" || strings.has_suffix(df, "/in_ram_buffer.odin") {
		return true
	}
	// Canonicalize NTFS plugin junctions (`.../haati/packages/<pkg>/...` <-> `.../plugins/<pkg>/...`)
	// so diagnostics from `odin check haati/packages/<pkg>` always match `plugins/<pkg>/...`!
	canon_pkg :: proc(p: string) -> string {
		lo := core.ascii_to_lower(p, context.temp_allocator)
		if idx := strings.index(lo, "/haati/packages/"); idx >= 0 {
			return fmt.tprintf("%s/plugins/%s", p[:idx], p[idx + len("/haati/packages/"):])
		}
		if strings.has_prefix(lo, "haati/packages/") {
			return fmt.tprintf("plugins/%s", p[len("haati/packages/"):])
		}
		return p
	}
	df = canon_pkg(df)
	af = canon_pkg(af)
	if strings.equal_fold(df, af) do return true

	has_slash_df := strings.index_byte(df, '/') >= 0
	has_slash_af := strings.index_byte(af, '/') >= 0
	if !has_slash_df || !has_slash_af {
		return strings.equal_fold(filepath.base(df), filepath.base(af))
	}
	if len(af) > len(df) + 1 && af[len(af) - len(df) - 1] == '/' && strings.equal_fold(af[len(af) - len(df):], df) {
		return true
	}
	if len(df) > len(af) + 1 && df[len(df) - len(af) - 1] == '/' && strings.equal_fold(df[len(df) - len(af):], af) {
		return true
	}
	return false
}

@(private)
_line_slice_1based :: proc(src: string, line_1based: int) -> (line_start, line_end: int, line_text: string) {
	if line_1based <= 0 do return 0, 0, ""
	cur_line := 1
	ls := 0
	for i := 0; i <= len(src); i += 1 {
		if i == len(src) || src[i] == '\n' {
			if cur_line == line_1based {
				le := i
				if le > ls && src[le - 1] == '\r' do le -= 1
				return ls, le, src[ls:le]
			}
			cur_line += 1
			ls = i + 1
		}
	}
	return 0, 0, ""
}

@(private = "file")
_extract_first_quoted :: proc(s: string) -> string {
	for i := 0; i < len(s); i += 1 {
		q := s[i]
		if q != '\'' && q != '`' && q != '"' do continue
		for j := i + 1; j < len(s); j += 1 {
			if s[j] == q {
				return strings.trim_space(s[i + 1:j])
			}
		}
	}
	return ""
}

@(private = "file")
_extract_undeclared_ident :: proc(msg: string) -> string {
	msg_lo := core.ascii_to_lower(msg, context.temp_allocator)
	start := -1
	for pat in ([2]string{"undeclared name:", "undeclared identifier:"}) {
		if idx := strings.index(msg_lo, pat); idx >= 0 {
			start = idx + len(pat)
			break
		}
	}
	if start < 0 do return _extract_first_quoted(msg)
	rest := strings.trim_left_space(msg[start:])
	if len(rest) > 0 && (rest[0] == '\'' || rest[0] == '`' || rest[0] == '"') {
		return _extract_first_quoted(rest)
	}
	end := 0
	for end < len(rest) {
		b := rest[end]
		is_id := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
		if !is_id do break
		end += 1
	}
	return rest[:end]
}

@(private = "file")
_is_word_char :: #force_inline proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

// Generates deterministic, JetBrains-style Quick-Fix actions for a source line & diagnostic.
build_line_quick_fixes :: proc(src: string, line_1based: int, diag_msg: string, is_unused_import: bool, allocator := context.temp_allocator, active_file: string = "", cursor_pos: int = 0) -> []Quick_Fix_Action {
	if line_1based <= 0 do return nil
	_, _, line_text := _line_slice_1based(src, line_1based)
	trimmed := strings.trim_space(line_text)
	msg_lo  := core.ascii_to_lower(diag_msg, context.temp_allocator)

	out := make([dynamic]Quick_Fix_Action, 0, 4, allocator)

	// -1. Odin `package <name>` mismatch / missing package declaration
	is_pkg_line := strings.has_prefix(trimmed, "package") && (len(trimmed) == 7 || trimmed[7] == ' ' || trimmed[7] == '\t')
	is_pkg_diag := strings.contains(msg_lo, "package mismatch") ||
	               strings.contains(msg_lo, "different package names") ||
	               strings.contains(msg_lo, "missing package declaration") ||
	               strings.contains(msg_lo, "incomplete package declaration") ||
	               strings.contains(msg_lo, "expected a package declaration") ||
	               (strings.contains(msg_lo, "package name") && strings.contains(msg_lo, "does not match folder"))
	if is_pkg_diag || (is_pkg_line && active_file != "") {
		expected_pkg := ""
		if active_file != "" {
			if d := filepath.dir(active_file); d != "" && d != "." {
				expected_pkg, _ = engine.expected_odin_package_for_dir(d, active_file, context.temp_allocator)
			}
		}
		// Fallback: parse `'package <name>'` directly from diagnostic message when `active_file` isn't supplied
		if expected_pkg == "" {
			if pi := strings.last_index(diag_msg, "package "); pi >= 0 {
				rest := strings.trim_space(diag_msg[pi + len("package "):])
				end := 0
				for end < len(rest) && _is_word_char(rest[end]) do end += 1
				if end > 0 do expected_pkg = rest[:end]
			}
		}
		if expected_pkg == "" {
			if vs_i := strings.index(msg_lo, " vs "); vs_i >= 0 {
				expected_pkg = _extract_first_quoted(diag_msg[vs_i + 4:])
			}
		}
		if expected_pkg != "" {
			cur_pkg, cur_pkg_ln, has_pkg := engine.extract_odin_package_name(src, context.temp_allocator)
			if !has_pkg || strings.contains(msg_lo, "missing package declaration") || strings.contains(msg_lo, "expected a package declaration") {
				append(&out, Quick_Fix_Action{
					kind        = .Insert_Package_Decl,
					label       = fmt.aprintf("Insert 'package %s' at top of file", expected_pkg, allocator = allocator),
					replacement = strings.clone(expected_pkg, allocator),
					target_line = 1,
				})
			} else if cur_pkg != expected_pkg {
				append(&out, Quick_Fix_Action{
					kind        = .Fix_Package_Decl,
					label       = fmt.aprintf("Change package to 'package %s'", expected_pkg, allocator = allocator),
					old_ident   = strings.clone(cur_pkg, allocator),
					replacement = strings.clone(expected_pkg, allocator),
					target_line = cur_pkg_ln > 0 ? cur_pkg_ln : line_1based,
				})
			}
		}
	}

	// -0.5. Single-quoted Odin struct field tag (`speed: f32 'hide',` -> `speed: f32 `hide`,`)
	if line_ls, _, _ := _line_slice_1based(src, line_1based); line_text != "" {
		if sq_s, sq_e, tag_body, ok_sq := detect_single_quoted_struct_field_tag(src, line_ls, line_text); ok_sq {
			fixed_line := strings.concatenate({line_text[:sq_s], "`", tag_body, "`", line_text[sq_e:]}, allocator)
			append(&out, Quick_Fix_Action{
				kind        = .Replace_Line,
				label       = fmt.aprintf("Convert '%s' -> `%s` (Odin backtick struct tag)", tag_body, tag_body, allocator = allocator),
				replacement = fixed_line,
				target_line = line_1based,
			})
		}
	}

	// 0. Legacy `"moonhug:..."` import migration
	if strings.contains(msg_lo, "not a haati lifecycle event") || (strings.contains(trimmed, "begin_play") && strings.contains(trimmed, ":: proc")) {
		append(&out, Quick_Fix_Action{
			kind        = .Replace_Line,
			label       = strings.clone("Add `@(event = \"init\")` above proc so it runs on Play", allocator),
			replacement = fmt.aprintf("@(event = \"init\")\n%s", trimmed, allocator = allocator),
			target_line = line_1based,
		})
		if strings.contains(trimmed, "begin_play") {
			append(&out, Quick_Fix_Action{
				kind        = .Replace_Ident,
				label       = strings.clone("Rename `begin_play` -> `on_init` (Haati init lifecycle event)", allocator),
				old_ident   = strings.clone("begin_play", allocator),
				replacement = strings.clone("on_init", allocator),
				target_line = line_1based,
			})
		}
	}
	if strings.contains(line_text, "\"moonhug:") {
		if q1 := strings.index(line_text, "\"moonhug:"); q1 >= 0 {
			if q2_rel := strings.index_byte(line_text[q1 + 1:], '"'); q2_rel > 0 {
				old_imp := line_text[q1 + 1 : q1 + 1 + q2_rel]
				if new_imp, mok := compute_haati_import_migration(old_imp, "", context.temp_allocator); mok {
					append(&out, Quick_Fix_Action{
						kind        = .Migrate_Legacy_Import,
						label       = fmt.aprintf("Migrate \"%s\" -> \"%s\"", old_imp, new_imp, allocator = allocator),
						old_ident   = strings.clone(old_imp, allocator),
						replacement = strings.clone(new_imp, allocator),
						target_line = line_1based,
					})
					if strings.contains(src, "moonhug:") {
						append(&out, Quick_Fix_Action{
							kind        = .Migrate_All_Legacy_Imports,
							label       = strings.clone("Migrate ALL legacy \"moonhug:\" imports -> \"haati:\" / \"project:\"", allocator),
							target_line = line_1based,
						})
					}
				}
			}
		}
	}

	// 1. Unused import line (handles real Odin `-vet-unused` `'pkg' declared but not used` on import lines!)
	is_imp_line_qf := strings.has_prefix(trimmed, "import ") || strings.has_prefix(trimmed, "import\t") ||
	                  (strings.has_prefix(trimmed, "@(") && strings.contains(trimmed, "import ")) ||
	                  strings.has_prefix(trimmed, "using import ")
	is_unused_imp_diag := is_unused_import ||
	                      strings.contains(msg_lo, "imported and not used") ||
	                      strings.contains(msg_lo, "unused import") ||
	                      (is_imp_line_qf && (strings.contains(msg_lo, "declared but not used") || strings.contains(msg_lo, "declared and not used")))
	if is_unused_imp_diag {
		if line_text != "" {
			append(&out, Quick_Fix_Action{
				kind        = .Remove_Line,
				label       = strings.clone("Remove unused import line", allocator),
				target_line = line_1based,
			})
		}
		append(&out, Quick_Fix_Action{
			kind        = .Organize_Imports,
			label       = strings.clone("Organize & remove ALL unused imports (Ctrl+Alt+O)", allocator),
			target_line = line_1based,
		})
		if trimmed != "" && !strings.has_prefix(trimmed, "//") {
			append(&out, Quick_Fix_Action{
				kind        = .Comment_Line,
				label       = strings.clone("Comment out unused import", allocator),
				target_line = line_1based,
			})
		}
	} else if (trimmed == "import" || strings.has_prefix(trimmed, "import ") || strings.contains(trimmed, "import \"")) &&
	          (strings.contains(msg_lo, "invalid path") || strings.contains(msg_lo, "cannot find package") || strings.contains(msg_lo, "import") || strings.contains(msg_lo, "expected 'string'")) {
		// 2. Incomplete / broken import line — offer 1-click beginner starter imports first!
		is_incomplete_imp := trimmed == "import" || !strings.contains_rune(trimmed, '"')
		if is_incomplete_imp {
			Starter_QF :: struct { lbl, line: string }
			starters := [?]Starter_QF{
				{"Complete: import hot \"haati:engine/hot_api\"", "import hot \"haati:engine/hot_api\""},
				{"Complete: import \"core:math\"",                "import \"core:math\""},
				{"Complete: import \"core:math/linalg\"",         "import \"core:math/linalg\""},
				{"Complete: import \"core:fmt\"",                 "import \"core:fmt\""},
				{"Complete: import \"core:strings\"",             "import \"core:strings\""},
			}
			for st_qf in starters {
				if !strings.contains(src, st_qf.line) {
					append(&out, Quick_Fix_Action{
						kind        = .Replace_Line,
						label       = strings.clone(st_qf.lbl, allocator),
						replacement = strings.clone(st_qf.line, allocator),
						target_line = line_1based,
					})
				}
			}
		}
		if !strings.has_prefix(trimmed, "//") {
			append(&out, Quick_Fix_Action{
				kind        = .Comment_Line,
				label       = strings.clone("Comment out broken import", allocator),
				target_line = line_1based,
			})
		}
		append(&out, Quick_Fix_Action{
			kind        = .Open_Imports_Popup,
			label       = strings.clone("Open + Import / Using Selector...", allocator),
			target_line = line_1based,
		})
	}

	// 3. Compiler `'did you mean ...'` & Stage-A `'did you mean X instead of Y'` typo fix
	if dym_i := strings.index(msg_lo, "did you mean"); dym_i >= 0 {
		sug := _extract_first_quoted(diag_msg[dym_i:])
		if sug != "" {
			old_tok := ""
			if inst_i := strings.index(msg_lo, "instead of"); inst_i >= 0 {
				old_tok = _extract_first_quoted(diag_msg[inst_i:])
			}
			if old_tok == "" {
				before := diag_msg[:dym_i]
				old_tok = _extract_first_quoted(before)
				if old_tok == "" {
					old_tok = _extract_undeclared_ident(before)
				}
			}
			if old_tok != "" && old_tok != sug {
				append(&out, Quick_Fix_Action{
					kind        = .Replace_Ident,
					label       = strings.clone(fmt.tprintf("Replace `%s` with `%s`", old_tok, sug), allocator),
					old_ident   = strings.clone(old_tok, allocator),
					replacement = strings.clone(sug, allocator),
					target_line = line_1based,
				})
			}
		}
	}

	// 4. Undeclared package alias (`mem`, `combat`, `custom_utils`, `math`, `hot`, etc.)
	//    OR undeclared unqualified procedure from a Project Library / Pinned package!
	if strings.contains(msg_lo, "undeclared name:") || strings.contains(msg_lo, "undeclared identifier") {
		undec := _extract_undeclared_ident(diag_msg)
		matched_imp_cat := false
		if undec != "" {
			// 4A. Prioritize live `Proc_Catalog` packages (Project Library -> Project -> Hot_API -> Pinned -> Haati -> Core -> Base -> Vendor)
			_Pkg_QF_Cand :: struct {
				pk:   engine.Proc_Catalog_Package_Info,
				prio: int,
			}
			pkg_cands := make([dynamic]_Pkg_QF_Cand, 0, 4, context.temp_allocator)
			cur_pkg_qf, _, _ := engine.extract_odin_package_name(src, context.temp_allocator)
			cur_dir_qf := active_file != "" ? filepath.dir(active_file) : ""
			for pk in engine.proc_catalog_list_packages(context.temp_allocator) {
				if pk.import_path == "" do continue
				if pk.source == .Project {
					if cur_dir_qf != "" && pk.dir_path != "" {
						if engine.paths_equal(cur_dir_qf, pk.dir_path) do continue
					} else if cur_pkg_qf != "" && cur_pkg_qf == pk.package_name {
						continue
					}
				}
				path_leaf := _default_alias_for_import_path(pk.import_path)
				alias_hit := pk.alias == undec || pk.package_name == undec || path_leaf == undec || (undec == "input_mgr" && pk.alias == "input_manager")
				if !alias_hit do continue
				if _, already := resolve_existing_import_alias(src, pk.import_path, "", context.temp_allocator); already do continue
				prio := 10
				if pk.is_library               do prio = 100
				else if pk.source == .Project  do prio = 85
				else if pk.source == .Hot_API  do prio = 95
				else if pk.is_pinned           do prio = 80
				else if pk.source == .Engine   do prio = 65
				else if pk.source == .Plugin   do prio = 60
				else if strings.has_prefix(pk.import_path, "core:") do prio = 50
				else if strings.has_prefix(pk.import_path, "base:") do prio = 40
				append(&pkg_cands, _Pkg_QF_Cand{pk = pk, prio = prio})
			}
			slice.sort_by(pkg_cands[:], proc(a, b: _Pkg_QF_Cand) -> bool {
				if a.prio != b.prio do return a.prio > b.prio
				return a.pk.import_path < b.pk.import_path
			})
			for ci in 0 ..< min(len(pkg_cands), 3) {
				pk := pkg_cands[ci].pk
				path_leaf := _default_alias_for_import_path(pk.import_path)
				want_al := undec
				need_ex := (pk.import_path == "haati:engine/hot_api") || (want_al != "" && want_al != path_leaf)
				imp_ln := need_ex \
					? fmt.tprintf("import %s %q", want_al, pk.import_path) \
					: fmt.tprintf("import %q", pk.import_path)
				append(&out, Quick_Fix_Action{
					kind        = .Inject_Import,
					label       = fmt.aprintf("Add `%s`", imp_ln, allocator = allocator),
					replacement = strings.clone(imp_ln, allocator),
					target_line = line_1based,
				})
				matched_imp_cat = true
			}

			// 4B. If not a package alias, check if `undec` is a procedure in a Project Library or Pinned package
			//     and offer 1-click `Import + qualify as <alias>.<undec>`!
			if !matched_imp_cat {
				_Sym_QF_Cand :: struct {
					imp_path: string,
					alias:    string,
					prio:     int,
				}
				sym_cands := make([dynamic]_Sym_QF_Cand, 0, 4, context.temp_allocator)
				for pk in engine.proc_catalog_list_packages(context.temp_allocator) {
					if pk.import_path == "" || (!pk.is_library && !pk.is_pinned && pk.source != .Hot_API) do continue
					if pk.source == .Project {
						if cur_dir_qf != "" && pk.dir_path != "" {
							if engine.paths_equal(cur_dir_qf, pk.dir_path) do continue
						} else if cur_pkg_qf != "" && cur_pkg_qf == pk.package_name {
							continue
						}
					}
					if ce, ok_ce := engine.proc_catalog_find_entry(pk.import_path, undec, context.temp_allocator); ok_ce && (ce.kind == .Procedure || ce.kind == .Proc_Group) {
						al := pk.alias != "" ? pk.alias : _default_alias_for_import_path(pk.import_path)
						prio := pk.is_library ? 100 : (pk.source == .Hot_API ? 95 : 70)
						append(&sym_cands, _Sym_QF_Cand{imp_path = pk.import_path, alias = al, prio = prio})
					}
				}
				slice.sort_by(sym_cands[:], proc(a, b: _Sym_QF_Cand) -> bool {
					if a.prio != b.prio do return a.prio > b.prio
					return a.imp_path < b.imp_path
				})
				for ci in 0 ..< min(len(sym_cands), 3) {
					sc := sym_cands[ci]
					append(&out, Quick_Fix_Action{
						kind        = .Qualify_And_Import,
						label       = fmt.aprintf("Import %q & qualify as `%s.%s`", sc.imp_path, sc.alias, undec, allocator = allocator),
						old_ident   = strings.clone(undec, allocator),
						replacement = strings.clone(sc.alias, allocator),
						spec_id     = strings.clone(sc.imp_path, allocator),
						target_line = line_1based,
					})
					matched_imp_cat = true
				}
			}

			if !matched_imp_cat {
				if pkg_s, imp_ln, ok_imp := lookup_import_for_symbol(undec, context.temp_allocator); ok_imp {
					if _, already := resolve_existing_import_alias(src, pkg_s, "", context.temp_allocator); !already {
						append(&out, Quick_Fix_Action{
							kind        = .Inject_Import,
							label       = strings.clone(fmt.tprintf("Add `%s`", imp_ln), allocator),
							replacement = strings.clone(imp_ln, allocator),
							target_line = line_1based,
						})
					}
				}
			}
		}
	}

	// 5. Unused local variable (`declared and not used` / `declared but not used` on non-import lines)
	if !is_unused_imp_diag && (strings.contains(msg_lo, "declared and not used") || strings.contains(msg_lo, "declared but not used") || strings.contains(msg_lo, "is not used")) && !strings.contains(msg_lo, "imported and not used") {
		var_name := _extract_first_quoted(diag_msg)
		if var_name == "" {
			if decl_i := strings.index(trimmed, ":="); decl_i > 0 {
				cand := strings.trim_space(trimmed[:decl_i])
				if len(cand) > 0 && _is_word_char(cand[0]) {
					end_c := 0
					for end_c < len(cand) && _is_word_char(cand[end_c]) do end_c += 1
					var_name = cand[:end_c]
				}
			}
		}
		if var_name != "" && var_name != "_" {
			append(&out, Quick_Fix_Action{
				kind        = .Suppress_Unused_Var,
				label       = strings.clone(fmt.tprintf("Suppress with '_ = %s'", var_name), allocator),
				replacement = strings.clone(var_name, allocator),
				target_line = line_1based,
			})
		}
	}

	// 6. Missing `using base: engine.CompData` on `@(component)` struct
	if strings.contains(msg_lo, "missing component base") || (strings.contains(line_text, "struct") && strings.contains(msg_lo, "compdata")) {
		append(&out, Quick_Fix_Action{
			kind        = .Insert_Component_Base,
			label       = strings.clone("Insert 'using base: engine.CompData,'", allocator),
			target_line = line_1based,
		})
	}

	// 7. Immutable procedure parameter assignment (`x = x + u` -> local copy OR `^T` pointer parameter!)
	if strings.contains(msg_lo, "immutable") || strings.contains(msg_lo, "cannot assign to procedure parameter") {
		param_nm := _extract_first_quoted(diag_msg)
		if param_nm != "" {
			append(&out, Quick_Fix_Action{
				kind        = .Rewrite_Immutable_Param_Local,
				label       = fmt.aprintf("Create local copy: '%s_val := ...'", param_nm, allocator = allocator),
				old_ident   = strings.clone(param_nm, allocator),
				replacement = fmt.aprintf("%s_val", param_nm, allocator = allocator),
				target_line = line_1based,
			})
			append(&out, Quick_Fix_Action{
				kind        = .Rewrite_Immutable_Param_Pointer,
				label       = fmt.aprintf("Convert param '%s' to pointer '^T' and write '%s^ = ...'", param_nm, param_nm, allocator = allocator),
				old_ident   = strings.clone(param_nm, allocator),
				target_line = line_1based,
			})
		}
	}

	if sw_csv, sw_lbl, sw_close_ln, sw_ok := build_exhaustive_switch_fix(src, line_1based, allocator, active_file); sw_ok {
		append(&out, Quick_Fix_Action{
			kind        = .Fill_Exhaustive_Switch,
			label       = sw_lbl,
			replacement = sw_csv,
			target_line = sw_close_ln,
		})
	}
	// Struct padding Quick-Action: pack fields by alignment when reordering saves bytes!
	for sr in intel.compute_struct_layouts_from_source(src, get_studio_intel_index(), context.temp_allocator, active_file) {
		if sr.line == line_1based && !sr.is_bit_field && !sr.is_packed && !sr.is_raw_union && !sr.has_unknown_movable_fields &&
		   sr.optimal_reordered_size > 0 && sr.optimal_reordered_size < sr.total_size {
			saved := sr.total_size - sr.optimal_reordered_size
			append(&out, Quick_Fix_Action{
				kind        = .Pack_Struct_Fields,
				label       = fmt.aprintf("Pack '%s' fields by alignment (saves %d bytes: %d bytes -> %d bytes)", sr.name, saved, sr.total_size, sr.optimal_reordered_size, allocator = allocator),
				old_ident   = strings.clone(sr.name, allocator),
				target_line = line_1based,
			})
			break
		}
	}
	for act in build_context_quick_actions(src, line_1based, cursor_pos, allocator) {
		append(&out, act)
	}

	return out[:]
}

@(private = "package")
_apply_quick_fix :: proc(src: string, act: Quick_Fix_Action, active_file: string = "") -> (updated: string, new_cursor: int, opened_imports: bool, ok: bool) {
	switch act.kind {
	case .Open_Imports_Popup:
		return "", 0, true, false
	case .Inject_Import:
		for spec in get_using_space_catalog(context.temp_allocator) {
			if spec.id == act.spec_id {
				if new_src, changed := inject_using_space_into_source(src, spec, context.temp_allocator); changed {
					return new_src, min(len(new_src), 0), false, true
				}
			}
		}
		if act.replacement != "" {
			if new_src, delta, ok_ins := insert_odin_import_at_top(src, act.replacement, context.temp_allocator); ok_ins {
				return new_src, max(delta, 0), false, true
			}
		}
		return "", 0, false, false
	case .Comment_Line:
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		indent_n := 0
		for indent_n < len(line_txt) && (line_txt[indent_n] == ' ' || line_txt[indent_n] == '\t') {
			indent_n += 1
		}
		rest := line_txt[indent_n:]
		if rest == "" || strings.has_prefix(rest, "//") do return "", 0, false, false
		rep := fmt.tprintf("%s// %s", line_txt[:indent_n], rest)
		out := strings.concatenate({src[:ls], rep, src[le:]}, context.temp_allocator)
		return out, ls + len(rep), false, true
	case .Replace_Line:
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if act.replacement == "" do return "", 0, false, false
		indent_n := 0
		for indent_n < len(line_txt) && (line_txt[indent_n] == ' ' || line_txt[indent_n] == '\t') {
			indent_n += 1
		}
		rep := fmt.tprintf("%s%s", line_txt[:indent_n], act.replacement)
		out := strings.concatenate({src[:ls], rep, src[le:]}, context.temp_allocator)
		return out, ls + len(rep), false, true
	case .Remove_Line:
		ls, le, _ := _line_slice_1based(src, act.target_line)
		if le == 0 && ls == 0 && act.target_line > 1 do return "", 0, false, false
		del_s := ls
		del_e := le
		if del_e < len(src) && src[del_e] == '\r' do del_e += 1
		if del_e < len(src) && src[del_e] == '\n' {
			del_e += 1
		} else if del_s > 0 && src[del_s - 1] == '\n' {
			del_s -= 1
			if del_s > 0 && src[del_s - 1] == '\r' do del_s -= 1
		}
		out := strings.concatenate({src[:del_s], src[del_e:]}, context.temp_allocator)
		return out, min(del_s, len(out)), false, true
	case .Suppress_Unused_Var:
		_, le, line_txt := _line_slice_1based(src, act.target_line)
		if act.replacement == "" do return "", 0, false, false
		indent_n := 0
		for indent_n < len(line_txt) && (line_txt[indent_n] == ' ' || line_txt[indent_n] == '\t') {
			indent_n += 1
		}
		eol := le
		has_nl := false
		if eol < len(src) && src[eol] == '\r' {
			eol += 1
			has_nl = true
		}
		if eol < len(src) && src[eol] == '\n' {
			eol += 1
			has_nl = true
		}
		stmt_txt := act.old_ident == "__INSERT_DEFER_DELETE__" \
			? fmt.tprintf("defer delete(%s)", act.replacement) \
			: fmt.tprintf("_ = %s", act.replacement)
		ins := has_nl \
			? fmt.tprintf("%s%s\n", line_txt[:indent_n], stmt_txt) \
			: fmt.tprintf("\n%s%s\n", line_txt[:indent_n], stmt_txt)
		out := strings.concatenate({src[:eol], ins, src[eol:]}, context.temp_allocator)
		return out, eol + len(ins) - 1, false, true
	case .Replace_Ident:
		if act.old_ident == "__INVERT_IF__" {
			u_if, c_if, ok_if := apply_invert_if_condition(src, act.target_line, context.temp_allocator)
			return u_if, c_if, false, ok_if
		}
		if act.old_ident == "__STRUCT_LIT__" && act.replacement != "" {
			ls, le, line_txt := _line_slice_1based(src, act.target_line)
			if le <= ls do return "", 0, false, false
			if br := strings.last_index(line_txt, "{}"); br >= 0 {
				ins_at := ls + br + 1
				out := strings.concatenate({src[:ins_at], act.replacement, src[ins_at:]}, context.temp_allocator)
				return out, ins_at + len(act.replacement), false, true
			}
			return "", 0, false, false
		}
		if act.replacement == "" || act.old_ident == "" do return "", 0, false, false
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		search_from := 0
		for search_from < len(line_txt) {
			idx := strings.index(line_txt[search_from:], act.old_ident)
			if idx < 0 do break
			abs_i := search_from + idx
			end_i := abs_i + len(act.old_ident)
			left_ok  := abs_i == 0 || !_is_word_char(line_txt[abs_i - 1])
			right_ok := end_i >= len(line_txt) || !_is_word_char(line_txt[end_i])
			if left_ok && right_ok {
				out := strings.concatenate({src[:ls + abs_i], act.replacement, src[ls + end_i:]}, context.temp_allocator)
				return out, ls + abs_i + len(act.replacement), false, true
			}
			search_from = abs_i + 1
		}
		return "", 0, false, false
	case .Migrate_Legacy_Import:
		if act.old_ident == "" || act.replacement == "" do return "", 0, false, false
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		if idx := strings.index(line_txt, act.old_ident); idx >= 0 {
			out := strings.concatenate({src[:ls + idx], act.replacement, src[ls + idx + len(act.old_ident):]}, context.temp_allocator)
			return out, ls + idx + len(act.replacement), false, true
		}
		return "", 0, false, false
	case .Migrate_All_Legacy_Imports:
		updated_all, cnt := migrate_all_legacy_moonhug_imports(src, "", context.temp_allocator)
		if cnt > 0 {
			ls, _, _ := _line_slice_1based(updated_all, act.target_line)
			return updated_all, clamp(ls, 0, len(updated_all)), false, true
		}
		return "", 0, false, false
	case .Insert_Component_Base:
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		if brace := strings.index_byte(line_txt, '{'); brace >= 0 {
			ins_pos := ls + brace + 1
			ins := "\n\tusing base: engine.CompData,"
			out := strings.concatenate({src[:ins_pos], ins, src[ins_pos:]}, context.temp_allocator)
			return out, ins_pos + len(ins), false, true
		}
		return "", 0, false, false

	case .Rewrite_Immutable_Param_Local:
		if act.old_ident == "" || act.replacement == "" do return "", 0, false, false
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		// Replace leading `<param> =` (or `<param> +=`) on the line with `<param>_val :=`!
		tr_l := strings.trim_left_space(line_txt)
		lead_ws := line_txt[:len(line_txt) - len(tr_l)]
		if strings.has_prefix(tr_l, act.old_ident) {
			after_id := strings.trim_left_space(tr_l[len(act.old_ident):])
			if strings.has_prefix(after_id, "=") && !strings.has_prefix(after_id, "==") {
				rhs := strings.trim_left_space(after_id[1:])
				rep_line := fmt.tprintf("%s%s := %s", lead_ws, act.replacement, rhs)
				out := strings.concatenate({src[:ls], rep_line, src[le:]}, context.temp_allocator)
				return out, ls + len(rep_line), false, true
			}
		}
		return "", 0, false, false

	case .Rewrite_Immutable_Param_Pointer:
		if act.old_ident == "" do return "", 0, false, false
		ls, le, _ := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		doc: intel.Document
		if !intel.document_init(&doc, "<quickfix>.odin", context.temp_allocator) do return "", 0, false, false
		defer intel.document_destroy(&doc, context.temp_allocator)
		_ = intel.document_update(&doc, src, 1)
		if len(doc.ast_file.decls) == 0 do return "", 0, false, false
		// Find innermost enclosing Proc_Lit containing the diagnostic line
		_Proc_Find :: struct { off: int, best: ^ast.Proc_Lit, best_span: int }
		pf := _Proc_Find{off = ls, best_span = max(int)}
		pfv := ast.Visitor{
			data = &pf,
			visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
				if n == nil do return nil
				s := (^_Proc_Find)(vis.data)
				if pl, ok := n.derived.(^ast.Proc_Lit); ok && pl.body != nil {
					if pl.pos.offset <= s.off && s.off <= pl.end.offset {
						sp := pl.end.offset - pl.pos.offset
						if sp < s.best_span {
							s.best = pl
							s.best_span = sp
						}
					}
				}
				return vis
			},
		}
		for decl in doc.ast_file.decls do ast.walk(&pfv, decl)
		if pf.best == nil || pf.best.type == nil || pf.best.type.params == nil do return "", 0, false, false
		// Locate the parameter field declaring `act.old_ident`
		param_edit: intel.Text_Edit
		found_param := false
		for fld in pf.best.type.params.list {
			if fld == nil || fld.type == nil do continue
			match_i := -1
			for nm, ni in fld.names {
				if id, ok := nm.derived_expr.(^ast.Ident); ok && id.name == act.old_ident {
					match_i = ni
					break
				}
			}
			if match_i < 0 do continue
			// Never rewrite default-valued, `using`, or variadic (`..T`) parameters into `^T`.
			if fld.default_value != nil || (.Using in fld.flags) do return "", 0, false, false
			if _, is_var := fld.type.derived_expr.(^ast.Ellipsis); is_var do return "", 0, false, false
			type_s := fld.type.pos.offset
			type_e := fld.type.end.offset
			if type_s < 0 || type_e > len(src) || type_e <= type_s do break
			t_txt := strings.trim_space(src[type_s:type_e])
			if strings.has_prefix(t_txt, "^") do return "", 0, false, false
			if len(fld.names) == 1 {
				param_edit = intel.Text_Edit{start_off = type_s, end_off = type_e, new_text = fmt.tprintf("^%s", t_txt)}
			} else {
				// Split shared-type group `a, x, b: T` -> `a: T, x: ^T, b: T` without mutating siblings!
				sb := strings.builder_make(0, 64, context.temp_allocator)
				for nm, ni in fld.names {
					if ni > 0 do strings.write_string(&sb, ", ")
					id_txt := src[nm.pos.offset:nm.end.offset]
					if ni == match_i {
						fmt.sbprintf(&sb, "%s: ^%s", id_txt, t_txt)
					} else {
						fmt.sbprintf(&sb, "%s: %s", id_txt, t_txt)
					}
				}
				param_edit = intel.Text_Edit{start_off = fld.pos.offset, end_off = type_e, new_text = strings.to_string(sb)}
			}
			found_param = true
			break
		}
		if !found_param do return "", 0, false, false
		// Collect every non-shadowed body reference to `act.old_ident` and rewrite to `ident^`
		_Ref_Scan :: struct {
			name:   string,
			scopes: [dynamic]map[string]bool,
			seen:   map[int]bool,
			edits:  [dynamic]intel.Text_Edit,
		}
		rs := _Ref_Scan{
			name   = act.old_ident,
			scopes = make([dynamic]map[string]bool, 0, 8, context.temp_allocator),
			seen   = make(map[int]bool, 16, context.temp_allocator),
			edits  = make([dynamic]intel.Text_Edit, 0, 16, context.temp_allocator),
		}
		append(&rs.scopes, make(map[string]bool, 4, context.temp_allocator))
		append(&rs.edits, param_edit)
		rsv := ast.Visitor{
			data = &rs,
			visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
				if n == nil do return nil
				s := (^_Ref_Scan)(vis.data)
				_shadow_ident :: proc(s: ^_Ref_Scan, e: ^ast.Expr) {
					if e == nil do return
					cur := e
					if u, is_u := cur.derived_expr.(^ast.Unary_Expr); is_u && u.expr != nil do cur = u.expr
					if id, ok := cur.derived_expr.(^ast.Ident); ok && id.name == s.name {
						s.scopes[len(s.scopes) - 1][s.name] = true
					}
				}
				shadowed := false
				for si := len(s.scopes) - 1; si >= 0; si -= 1 {
					if s.scopes[si][s.name] { shadowed = true; break }
				}
				#partial switch d in n.derived {
				case ^ast.Selector_Call_Expr:
					// Walk `d.call` only so `x->foo()` doesn't double-visit `d.expr` (`x^^->foo()`).
					ast.walk(vis, d.call)
					return nil
				case ^ast.Selector_Expr:
					ast.walk(vis, d.expr)
					return nil
				case ^ast.Implicit_Selector_Expr, ^ast.Branch_Stmt:
					return nil
				case ^ast.Field_Value:
					ast.walk(vis, d.value)
					return nil
				case ^ast.Field:
					// Skip parameter / struct field declaration names (`Local :: struct { x: int }`, `cb: proc(x: int)`).
					if d.type != nil do ast.walk(vis, d.type)
					if d.default_value != nil do ast.walk(vis, d.default_value)
					return nil
				case ^ast.Enum_Type:
					if d.base_type != nil do ast.walk(vis, d.base_type)
					for ef in d.fields {
						if fv, is_fv := ef.derived_expr.(^ast.Field_Value); is_fv && fv.value != nil {
							ast.walk(vis, fv.value)
						}
					}
					return nil
				case ^ast.Bit_Field_Field:
					if d.type != nil do ast.walk(vis, d.type)
					if d.bit_size != nil do ast.walk(vis, d.bit_size)
					return nil
				case ^ast.Proc_Lit:
					// Do not rewrite parameter inside nested closures
					return nil
				case ^ast.Block_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					for st in d.stmts do ast.walk(vis, st)
					return nil
				case ^ast.If_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if d.body != nil do ast.walk(vis, d.body)
					if d.else_stmt != nil do ast.walk(vis, d.else_stmt)
					return nil
				case ^ast.For_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if d.post != nil do ast.walk(vis, d.post)
					if d.body != nil do ast.walk(vis, d.body)
					return nil
				case ^ast.Range_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.init != nil do ast.walk(vis, d.init)
					if d.expr != nil do ast.walk(vis, d.expr)
					for val in d.vals do _shadow_ident(s, val)
					if d.body != nil do ast.walk(vis, d.body)
					return nil
				case ^ast.Unroll_Range_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.expr != nil do ast.walk(vis, d.expr)
					_shadow_ident(s, d.val0)
					_shadow_ident(s, d.val1)
					if d.body != nil do ast.walk(vis, d.body)
					return nil
				case ^ast.Switch_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.init != nil do ast.walk(vis, d.init)
					if d.cond != nil do ast.walk(vis, d.cond)
					if d.body != nil do ast.walk(vis, d.body)
					return nil
				case ^ast.Type_Switch_Stmt:
					append(&s.scopes, make(map[string]bool, 4, context.temp_allocator))
					defer pop(&s.scopes)
					if d.tag != nil {
						if asg, is_a := d.tag.derived_stmt.(^ast.Assign_Stmt); is_a {
							for r in asg.rhs do ast.walk(vis, r)
							for l in asg.lhs do _shadow_ident(s, l)
						} else {
							ast.walk(vis, d.tag)
						}
					}
					if d.body != nil do ast.walk(vis, d.body)
					return nil
				case ^ast.Value_Decl:
					if d.type != nil do ast.walk(vis, d.type)
					for val in d.values do ast.walk(vis, val)
					for nm in d.names do _shadow_ident(s, nm)
					return nil
				case ^ast.Ident:
					if !shadowed && d.name == s.name && !s.seen[d.pos.offset] {
						s.seen[d.pos.offset] = true
						append(&s.edits, intel.Text_Edit{
							start_off = d.pos.offset,
							end_off   = d.end.offset,
							new_text  = fmt.tprintf("%s^", s.name),
						})
					}
				}
				return vis
			},
		}
		ast.walk(&rsv, pf.best.body)
		if len(rs.edits) < 2 do return "", 0, false, false
		out := intel.apply_text_edits(src, rs.edits[:], context.temp_allocator)
		return out, clamp(ls + len(act.old_ident) + 2, 0, len(out)), false, true

	case .Fix_Package_Decl:
		if act.replacement == "" do return "", 0, false, false
		ls, le, line_txt := _line_slice_1based(src, act.target_line)
		if le <= ls do return "", 0, false, false
		tr_l := strings.trim_left_space(line_txt)
		lead_ws := line_txt[:len(line_txt) - len(tr_l)]
		comment_tail := ""
		if cm := strings.index(tr_l, "//"); cm >= 0 {
			comment_tail = fmt.tprintf(" %s", strings.trim_space(tr_l[cm:]))
		}
		rep_line := fmt.tprintf("%spackage %s%s", lead_ws, act.replacement, comment_tail)
		out := strings.concatenate({src[:ls], rep_line, src[le:]}, context.temp_allocator)
		return out, ls + len(rep_line), false, true

	case .Insert_Package_Decl:
		if act.replacement == "" do return "", 0, false, false
		// Insert right after leading `#+...` build tags / top comment block if any, else line 1.
		ins_at := 0
		pos := 0
		for pos < len(src) {
			nl := strings.index_byte(src[pos:], '\n')
			end := nl >= 0 ? pos + nl + 1 : len(src)
			ln := strings.trim_space(strings.trim_suffix(src[pos:end], "\n"))
			ln = strings.trim_suffix(ln, "\r")
			if strings.has_prefix(ln, "#+") {
				ins_at = end
				pos = end
				continue
			}
			break
		}
		ins := fmt.tprintf("package %s\n\n", act.replacement)
		out := strings.concatenate({src[:ins_at], ins, src[ins_at:]}, context.temp_allocator)
		return out, ins_at + len(ins), false, true
	case .Fill_Exhaustive_Switch:
		u, c, ok_s := apply_exhaustive_switch_fix(src, act.target_line, act.replacement, context.temp_allocator)
		return u, c, false, ok_s
	case .Organize_Imports:
		// Always route through comment-preserving `organize_odin_imports` (never drops inter-import comments).
		u, _, ch := organize_odin_imports(src, remove_unused = true, allocator = context.temp_allocator)
		if !ch do return "", 0, false, false
		return u, 0, false, true
	case .Qualify_And_Import:
		if act.old_ident == "" || act.spec_id == "" do return "", 0, false, false
		upd_imp, eff_al, _, _ := apply_catalog_import_insertion(src, 0, act.spec_id, act.replacement, "", context.temp_allocator)
		added_lines := strings.count(upd_imp, "\n") - strings.count(src, "\n")
		new_ln := max(act.target_line + added_lines, 1)
		ls, le, line_txt := _line_slice_1based(upd_imp, new_ln)
		if le <= ls do return "", 0, false, false
		qual := eff_al != "" ? fmt.tprintf("%s.%s", eff_al, act.old_ident) : act.old_ident
		new_line, rw_cnt := _ih_rewrite_unqualified_ident(line_txt, act.old_ident, qual, 0, context.temp_allocator)
		if rw_cnt > 0 {
			out := strings.concatenate({upd_imp[:ls], new_line, upd_imp[le:]}, context.temp_allocator)
			return out, ls + len(new_line), false, true
		}
		return upd_imp, clamp(ls, 0, len(upd_imp)), false, upd_imp != src
	case .Pack_Struct_Fields:
		for sr in intel.compute_struct_layouts_from_source(src, get_studio_intel_index(), context.temp_allocator, active_file) {
			if (act.old_ident != "" && sr.name == act.old_ident) || sr.line == act.target_line {
				if patched, pok := intel.build_pack_struct_fields_edit(src, sr, context.temp_allocator); pok {
					return patched, clamp(sr.decl_start_off, 0, len(patched)), false, true
				}
				break
			}
		}
		return "", 0, false, false
	}
	return "", 0, false, false
}

// Public wrapper for applying a Quick-Fix action (used by tests and editor toolbars).
apply_line_quick_fix :: proc(src: string, act: Quick_Fix_Action, allocator := context.temp_allocator, active_file: string = "") -> (updated: string, ok: bool) {
	u, _, _, good := _apply_quick_fix(src, act, active_file)
	if !good do return "", false
	return strings.clone(u, allocator), true
}

// Shared `Snippets v` toolbar button & popup reused across Main Studio, Embedded Drawer, & Scoped Micro-IDE!
diagnostic_is_engine_internal :: proc(diag_file, active_abs: string) -> bool {
	if diag_file == "" do return false
	d_norm, _ := strings.replace_all(strings.to_lower(diag_file, context.temp_allocator), "\\", "/", context.temp_allocator)
	a_norm, _ := strings.replace_all(strings.to_lower(active_abs, context.temp_allocator), "\\", "/", context.temp_allocator)
	is_eng_path :: proc(p: string) -> bool {
		return strings.contains(p, "/haati/engine/") || strings.contains(p, "/haati/editor/") ||
		       strings.has_prefix(p, "haati/engine/") || strings.has_prefix(p, "haati/editor/")
	}
	return is_eng_path(d_norm) && !is_eng_path(a_norm)
}
// Cleanly inserts a selected `Using_Space_Spec` (`import` and/or `using` + `#+feature using-stmt`) right around `package <name>`.
inject_using_space_into_source :: proc(src: string, spec: Using_Space_Spec, allocator := context.temp_allocator) -> (updated: string, changed: bool) {
	using_line := strings.has_prefix(spec.id, "using_") ? fmt.tprintf("using %s", spec.pkg_alias) : ""
	need_feat  := using_line       != "" && !strings.contains(src, "#+feature using-stmt")
	need_imp   := spec.import_line != "" && !strings.contains(src, spec.import_line)
	need_using := using_line       != "" && !strings.contains(src, using_line)
	if !need_feat && !need_imp && !need_using do return src, false

	sb := strings.builder_make(0, len(src) + 160, allocator)
	inserted := false
	for line in strings.split_lines(src, context.temp_allocator) {
		trimmed := strings.trim_space(line)
		if !inserted && strings.has_prefix(trimmed, "package ") {
			if need_feat {
				strings.write_string(&sb, "#+feature using-stmt\n")
			}
			strings.write_string(&sb, line)
			strings.write_byte(&sb, '\n')
			if need_imp {
				strings.write_string(&sb, spec.import_line)
				strings.write_byte(&sb, '\n')
			}
			if need_using {
				strings.write_string(&sb, using_line)
				strings.write_byte(&sb, '\n')
			}
			inserted = true
			continue
		}
		strings.write_string(&sb, line)
		strings.write_byte(&sb, '\n')
	}
	if !inserted {
		if need_feat {
			strings.write_string(&sb, "#+feature using-stmt\n")
		}
		if need_imp {
			strings.write_string(&sb, spec.import_line)
			strings.write_byte(&sb, '\n')
		}
		if need_using {
			strings.write_string(&sb, using_line)
			strings.write_byte(&sb, '\n')
		}
	}
	return strings.to_string(sb), true
}
