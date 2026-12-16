package code_studio

// =============================================================================
// HAATI ENGINE DOMAIN INTELLIGENCE BRIDGE (`haati_domain_intel.odin`)
// =============================================================================
// Connects the L0 pure-Odin semantic engine (`haati:editor/odin_intel`) to
// Haati's live engine collections (`core:`, `base:`, `vendor:`, `haati:`,
// `moonhug:`, `project:`), compiler CBOR `Semantics_Store`, and Code Studio's
// autocomplete, signature-help, and hover surfaces.

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "haati:engine"
import intel "haati:editor/odin_intel"

@(private = "file")
_Domain_Intel_State :: struct {
	mu:          sync.Mutex,
	initialized: bool,
	pkg_index:   intel.Package_Index,
	doc_store:   intel.Document_Store,
	ephem_doc:   intel.Document,
	ephem_init:  bool,
	ephem_ver:   u64,
	last_proj:   string,
}

@(private = "file")
_dom_intel: _Domain_Intel_State

ensure_intel_index_initialized :: proc() {
	sync.mutex_lock(&_dom_intel.mu)
	defer sync.mutex_unlock(&_dom_intel.mu)

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	if !_dom_intel.initialized {
		intel.index_init(&_dom_intel.pkg_index, runtime.default_allocator())
		intel.document_store_init(&_dom_intel.doc_store, runtime.default_allocator())
		_dom_intel.initialized = true

		eng_root := engine.engine_root(context.temp_allocator)
		if eng_root == "" {
			eng_root = engine.resolve_repo_root(context.temp_allocator)
		}
		if eng_root != "" {
			haati_dir, _ := filepath.join({eng_root, "haati"}, context.temp_allocator)
			if os.is_dir(haati_dir) {
				intel.index_set_collection(&_dom_intel.pkg_index, "haati", haati_dir)
				intel.index_set_collection(&_dom_intel.pkg_index, "moonhug", haati_dir)
			}
			odin_root, _ := filepath.join({eng_root, "tools", "odin"}, context.temp_allocator)
			for col_name in ([?]string{"core", "base", "vendor"}) {
				cdir, _ := filepath.join({odin_root, col_name}, context.temp_allocator)
				if os.is_dir(cdir) {
					intel.index_set_collection(&_dom_intel.pkg_index, col_name, cdir)
				}
			}
		}
	}

	// Keep `project:` and `<slug>:` synchronized with active project switches
	if engine.has_active_project() {
		proj_root := engine.active_project_root()
		if proj_root != "" && proj_root != _dom_intel.last_proj && os.is_dir(proj_root) {
			if _dom_intel.last_proj != "" do delete(_dom_intel.last_proj)
			_dom_intel.last_proj = strings.clone(proj_root)
			intel.index_set_collection(&_dom_intel.pkg_index, "project", proj_root)
			if slug := engine.active_project_slug(context.temp_allocator); slug != "" {
				intel.index_set_collection(&_dom_intel.pkg_index, slug, proj_root)
			}
		}
	}
}

shutdown_intel_index :: proc() {
	sync.mutex_lock(&_dom_intel.mu)
	defer sync.mutex_unlock(&_dom_intel.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if _dom_intel.ephem_init {
		intel.document_destroy(&_dom_intel.ephem_doc)
		_dom_intel.ephem_init = false
	}
	if _dom_intel.initialized {
		intel.document_store_destroy(&_dom_intel.doc_store)
		intel.index_destroy(&_dom_intel.pkg_index)
		_dom_intel.initialized = false
	}
	if _dom_intel.last_proj != "" {
		delete(_dom_intel.last_proj)
		_dom_intel.last_proj = ""
	}
}

get_studio_intel_index :: proc() -> ^intel.Package_Index {
	ensure_intel_index_initialized()
	return &_dom_intel.pkg_index
}

get_studio_doc_store :: proc() -> ^intel.Document_Store {
	ensure_intel_index_initialized()
	return &_dom_intel.doc_store
}

invalidate_intel_package_for_file :: proc(file_path: string) {
	if file_path == "" do return
	ensure_intel_index_initialized()
	dir := filepath.dir(file_path)
	if dir != "" {
		intel.index_invalidate_package(&_dom_intel.pkg_index, dir)
	}
}

@(private = "package")
_prepare_intel_doc :: proc(src: string, file_path: string) -> ^intel.Document {
	ensure_intel_index_initialized()
	if file_path != "" {
		_, _ = intel.document_store_upsert(&_dom_intel.doc_store, file_path, src, 0)
		doc, _ := intel.document_store_get(&_dom_intel.doc_store, file_path)
		return doc
	}
	// Never clobber an open tab's Document_Store entry when called with an anonymous/scoped buffer.
	sync.mutex_lock(&_dom_intel.mu)
	defer sync.mutex_unlock(&_dom_intel.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if !_dom_intel.ephem_init {
		intel.document_init(&_dom_intel.ephem_doc, "<memory>/scratch.odin", runtime.default_allocator())
		_dom_intel.ephem_init = true
	}
	if _dom_intel.ephem_doc.src != src {
		_dom_intel.ephem_ver += 1
		intel.document_update(&_dom_intel.ephem_doc, src, _dom_intel.ephem_ver)
	}
	return &_dom_intel.ephem_doc
}

@(private = "file")
_map_intel_completion_kind :: proc(k: intel.Completion_Item_Kind) -> Completion_Kind {
	switch k {
	case .Local_Var, .Parameter: return .Local_Var
	case .Field:                 return .Field
	case .Procedure, .Proc_Group:return .Procedure
	case .Type, .Enum_Member, .Constant, .Package: return .Type_Sym
	case .Delegate_Stub:         return .Hot_API
	case .Snippet, .Keyword:     return .Keyword
	}
	return .Local_Var
}

// Queries `odin_intel` AST completion engine for chained selectors (`a.b[i].c().|`),
// implicit `.Enum`/`.BitSet`, composite literal fields, `&x`/`x^`/`x[:]` adaptations,
// first-class inline `proc(...)` delegates, and package members!
query_odin_intel_completions :: proc(
	src:        string,
	cursor_pos: int,
	file_path:  string = "",
	allocator  := context.temp_allocator,
) -> (items: []Autocomplete_Item, replace_start: int, is_member: bool, is_implicit: bool) {
	if len(src) == 0 do return nil, cursor_pos, false, false
	doc := _prepare_intel_doc(src, file_path)
	if doc == nil do return nil, cursor_pos, false, false

	res := intel.get_completions(doc, &_dom_intel.pkg_index, get_compiler_semantics_store(), cursor_pos, 32, context.temp_allocator)
	if len(res.items) == 0 {
		return nil, res.replace_start, res.is_member, res.is_implicit
	}

	out := make([dynamic]Autocomplete_Item, 0, len(res.items), allocator)
	for it in res.items {
		ins := it.insert_text
		// Clean snippet `$0` / `($0)` into Code Studio insertion text (`fn(` or snippet body)
		if strings.has_suffix(ins, "($0)") {
			ins = strings.concatenate({ins[:len(ins) - len("($0)")], "("}, context.temp_allocator)
		}
		append(&out, Autocomplete_Item{
			label           = strings.clone(it.label, allocator),
			insert_text     = strings.clone(ins, allocator),
			detail          = strings.clone(it.detail, allocator),
			kind            = _map_intel_completion_kind(it.kind),
			score           = it.score,
			auto_import_pkg = it.auto_import_path != "" ? strings.clone(it.auto_import_path, allocator) : "",
		})
	}
	return out[:], res.replace_start, res.is_member, res.is_implicit
}

// Queries `odin_intel` AST signature help (supporting ALL `proc_group` overloads,
// variadic `..T` clamping, named args, poly structs, and composite literal `MyStruct{ ... }`!).
query_odin_intel_call_tip :: proc(
	src:          string,
	cursor_pos:   int,
	file_path:    string = "",
	overload_idx: int    = 0,
	allocator    := context.temp_allocator,
) -> (tip: Call_Tip_Info, ok: bool) {
	if len(src) == 0 do return {}, false
	doc := _prepare_intel_doc(src, file_path)
	if doc == nil do return {}, false

	sh, sh_ok := intel.get_signature_help(doc, &_dom_intel.pkg_index, get_compiler_semantics_store(), cursor_pos, context.temp_allocator)
	if !sh_ok || len(sh.overloads) == 0 do return {}, false

	eff_ov := overload_idx
	if eff_ov <= 0 && sh.active_overload > 0 && sh.active_overload < len(sh.overloads) {
		eff_ov = sh.active_overload
	}
	eff_ov = clamp(eff_ov, 0, len(sh.overloads) - 1)
	chosen := sh.overloads[eff_ov]

	ov_strs := make([]string, len(sh.overloads), allocator)
	for ov, i in sh.overloads {
		ov_strs[i] = strings.clone(ov.label, allocator)
	}
	params := make([]string, len(chosen.params), allocator)
	for pm, i in chosen.params {
		params[i] = strings.clone(pm.label, allocator)
	}
	return Call_Tip_Info{
		callee          = strings.clone(sh.callee_name, allocator),
		receiver        = "",
		signature       = strings.clone(chosen.label, allocator),
		params          = params,
		active_param    = chosen.active_param,
		overloads       = ov_strs,
		active_overload = eff_ov,
	}, true
}

// Queries `odin_intel` unified hover (fusing CBOR memory layout + AST type + docs).
query_odin_intel_hover_card :: proc(
	src:       string,
	offset:    int,
	file_path: string = "",
	allocator := context.temp_allocator,
) -> (card: Hover_Card_Info, ok: bool) {
	if len(src) == 0 do return {}, false
	doc := _prepare_intel_doc(src, file_path)
	if doc == nil do return {}, false

	hr, hok := intel.get_hover_info(doc, &_dom_intel.pkg_index, get_compiler_semantics_store(), offset, context.temp_allocator)
	if !hok || hr.title == "" do return {}, false

	return Hover_Card_Info{
		kind         = .Symbol_Or_Proc,
		title        = strings.clone(hr.title, allocator),
		return_type  = strings.clone(hr.return_type, allocator),
		doc          = strings.clone(hr.doc, allocator),
		summary_text = strings.clone(hr.summary, allocator),
	}, true
}

// Queries `odin_intel` AST + package index for exact Go-to-Definition (chaining, imports, structs, fields, locals).
query_odin_intel_definition :: proc(
	src:       string,
	offset:    int,
	file_path: string = "",
	allocator := context.temp_allocator,
) -> (def_file: string, def_offset: int, def_line: int, def_col: int, sym_name: string, ok: bool) {
	if len(src) == 0 || offset < 0 do return "", 0, 0, 0, "", false
	doc := _prepare_intel_doc(src, file_path)
	if doc == nil do return "", 0, 0, 0, "", false

	hr, hok := intel.get_hover_info(doc, &_dom_intel.pkg_index, get_compiler_semantics_store(), offset, context.temp_allocator)
	if hok && hr.def_file != "" && !strings.has_prefix(hr.def_file, "<") {
		ln := 1
		cl := 1
		if engine.paths_equal(hr.def_file, doc.path) {
			pos := intel.offset_to_pos(doc.src, hr.def_offset)
			ln = max(pos.line, 1)
			cl = max(pos.col, 1)
		} else if raw, rerr := os.read_entire_file(hr.def_file, context.temp_allocator); rerr == nil {
			pos := intel.offset_to_pos(string(raw), hr.def_offset)
			ln = max(pos.line, 1)
			cl = max(pos.col, 1)
		}
		return strings.clone(hr.def_file, allocator), hr.def_offset, ln, cl, strings.clone(hr.title, allocator), true
	}
	return "", 0, 0, 0, "", false
}
