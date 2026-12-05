package engine

// Asynchronous multi-core Procedure Catalog & Search (`Proc_Catalog`).
//
// Exposes EVERY callable Odin & Haati procedure in Blueprint Studio via the
// single universal `.Call_Proc` node without per-procedure wrapper boilerplate:
//   - Instant startup seed from prebuilt `BP_STATIC_HOT_API_CATALOG` (`haati:engine/hot_api`)
//   - Async multi-core background indexer (`core.job_parallel_for`) over:
//       * `haati:engine/*` (engine packages)
//       * `haati:packages/*` & `plugins/*` (plugins & modules)
//       * Bundled Odin stdlib (`core:math`, `core:math/linalg`, `core:math/ease`,
//         `core:math/rand`, `core:math/noise`, `core:math/bits`, `core:strings`,
//         `core:strconv`, `core:slice`, `core:sort`, `core:fmt`, `core:time`, `core:mem`)
//       * Active project `.odin` scripts (`active_project_root()`)
//   - Non-blocking async fuzzy search (`proc_catalog_search_request`) with atomic
//     sequence cancellation and `can_narrow_search_query` incremental narrowing.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "haati:engine/core"
import hot "haati:engine/hot_api"

Proc_Catalog_Source :: enum u8 {
	Hot_API = 0,
	Engine  = 1,
	Plugin  = 2,
	Stdlib  = 3,
	Project = 4,
}

Proc_Catalog_Entry_Kind :: enum u8 {
	Procedure  = 0,
	Proc_Group = 1,
	Struct     = 2,
	Enum       = 3,
	Const      = 4,
	Type_Alias = 5,
}

Proc_Catalog_Package_Info :: struct {
	import_path: string,
	alias:       string,
	dir_path:    string,
	source:      Proc_Catalog_Source,
}

Proc_Catalog_Param :: struct {
	name:          string,
	pin_type:      hot.Hot_Pin_Type,
	odin_type:     string,
	custom_type:   string,
	enum_variants: string,
	pass_mode:     hot.Hot_Pass_Mode,
	container:     VG_Container_Kind,
	default_bool:  bool,
	default_int:   i32,
	default_u64:   u64,
	default_f32:   f32,
	default_vec3:  [3]f32,
	default_vec4:  [4]f32,
	default_str:   string,
}

Proc_Catalog_Entry :: struct {
	name:         string,
	import_alias: string,
	import_path:  string,
	package_name: string,
	category:     string,
	kind:         Proc_Catalog_Entry_Kind,
	source:       Proc_Catalog_Source,
	rel_file:     string,
	line:         int,
	doc:          string,
	sig:          string,
	search_hay:   string,
	is_pure:      bool,
	params:       []Proc_Catalog_Param,
	results:      []Proc_Catalog_Param,
}

Proc_Catalog_Search_Filter :: struct {
	source_mask:            bit_set[Proc_Catalog_Source; u8], // {} = all sources
	has_pin_filter:         bool,
	drag_from_out:          bool,
	pin_type:               hot.Hot_Pin_Type,
	is_array:               bool,
	custom_type:            string,
	include_types_and_consts: bool,
}

Proc_Catalog_View_Hit :: struct {
	entry:      Proc_Catalog_Entry,
	score:      int,
	compat_pin: int,
}

Proc_Catalog_Snapshot_View :: struct {
	hits:          []Proc_Catalog_View_Hit,
	query:         string,
	search_seq:    u64,
	searching:     bool,
	indexing:      bool,
	total_entries: int,
	catalog_gen:   u64,
}

@(private = "file")
_Catalog_Bank :: struct {
	arena:          mem.Dynamic_Arena,
	entries:        []Proc_Catalog_Entry,
	packages:       []Proc_Catalog_Package_Info,
	odin_root_used: string,
	gen:            u64,
}

@(private = "file")
_Published_Search :: struct {
	query:       string,
	filter:      Proc_Catalog_Search_Filter,
	filter_ct:   string,
	catalog_gen: u64,
	search_seq:  u64,
	max_results: int,
	hits:        []Proc_Catalog_View_Hit,
	all_matches: []int, // sorted candidate indices when `can_narrow_search_query` applies
}

@(private = "file")
_Proc_Catalog_State :: struct {
	mu:              sync.RW_Mutex,
	initialized:     bool,
	shutting_down:   bool,
	bank:            ^_Catalog_Bank,
	gen_counter:     u64,

	// Indexing coordination
	index_fence:     core.Job_Fence,
	indexing:        bool,
	project_override: string,

	// Async search coordination
	search_mu:       sync.Mutex,
	search_fence:    core.Job_Fence,
	search_seq:      u64,
	active_searches: i32,
	published:       _Published_Search,
}

@(private = "file")
_cat: _Proc_Catalog_State

@(private = "file")
_clone_cat_str :: proc(s: string, alloc: runtime.Allocator) -> string {
	if s == "" do return ""
	return strings.clone(s, alloc)
}

@(private = "file")
_clone_cat_param :: proc(p: Proc_Catalog_Param, alloc: runtime.Allocator) -> Proc_Catalog_Param {
	out := p
	out.name          = _clone_cat_str(p.name, alloc)
	out.odin_type     = _clone_cat_str(p.odin_type, alloc)
	out.custom_type   = _clone_cat_str(p.custom_type, alloc)
	out.enum_variants = _clone_cat_str(p.enum_variants, alloc)
	out.default_str   = _clone_cat_str(p.default_str, alloc)
	return out
}

@(private = "file")
_clone_cat_entry :: proc(e: Proc_Catalog_Entry, alloc: runtime.Allocator) -> Proc_Catalog_Entry {
	out := e
	out.name         = _clone_cat_str(e.name, alloc)
	out.import_alias = _clone_cat_str(e.import_alias, alloc)
	out.import_path  = _clone_cat_str(e.import_path, alloc)
	out.package_name = _clone_cat_str(e.package_name, alloc)
	out.category     = _clone_cat_str(e.category, alloc)
	out.rel_file     = _clone_cat_str(e.rel_file, alloc)
	out.doc          = _clone_cat_str(e.doc, alloc)
	out.sig          = _clone_cat_str(e.sig, alloc)
	out.search_hay   = _clone_cat_str(e.search_hay, alloc)
	if len(e.params) > 0 {
		out.params = make([]Proc_Catalog_Param, len(e.params), alloc)
		for p, i in e.params do out.params[i] = _clone_cat_param(p, alloc)
	} else {
		out.params = nil
	}
	if len(e.results) > 0 {
		out.results = make([]Proc_Catalog_Param, len(e.results), alloc)
		for r, i in e.results do out.results[i] = _clone_cat_param(r, alloc)
	} else {
		out.results = nil
	}
	return out
}

@(private = "file")
_destroy_cat_param :: proc(p: ^Proc_Catalog_Param, alloc: runtime.Allocator) {
	if p.name != ""          do delete(p.name, alloc)
	if p.odin_type != ""     do delete(p.odin_type, alloc)
	if p.custom_type != ""   do delete(p.custom_type, alloc)
	if p.enum_variants != "" do delete(p.enum_variants, alloc)
	if p.default_str != ""   do delete(p.default_str, alloc)
}

proc_catalog_destroy_entry :: proc(e: ^Proc_Catalog_Entry, allocator := context.allocator) {
	if e == nil do return
	if e.name != ""         do delete(e.name, allocator)
	if e.import_alias != "" do delete(e.import_alias, allocator)
	if e.import_path != ""  do delete(e.import_path, allocator)
	if e.package_name != "" do delete(e.package_name, allocator)
	if e.category != ""     do delete(e.category, allocator)
	if e.rel_file != ""     do delete(e.rel_file, allocator)
	if e.doc != ""          do delete(e.doc, allocator)
	if e.sig != ""          do delete(e.sig, allocator)
	if e.search_hay != ""   do delete(e.search_hay, allocator)
	for &p in e.params  do _destroy_cat_param(&p, allocator)
	for &r in e.results do _destroy_cat_param(&r, allocator)
	if e.params != nil  do delete(e.params, allocator)
	if e.results != nil do delete(e.results, allocator)
	e^ = {}
}

proc_catalog_destroy_snapshot_view :: proc(view: ^Proc_Catalog_Snapshot_View, allocator := context.allocator) {
	if view == nil do return
	for &h in view.hits do proc_catalog_destroy_entry(&h.entry, allocator)
	if view.hits != nil  do delete(view.hits, allocator)
	if view.query != ""  do delete(view.query, allocator)
	view^ = {}
}

@(private = "file")
_destroy_bank :: proc(bank: ^_Catalog_Bank) {
	if bank == nil do return
	mem.dynamic_arena_destroy(&bank.arena)
	free(bank, runtime.default_allocator())
}

@(private = "file")
_destroy_published_search :: proc(ps: ^_Published_Search) {
	def_alloc := runtime.default_allocator()
	if ps.query != ""     do delete(ps.query, def_alloc)
	if ps.filter_ct != "" do delete(ps.filter_ct, def_alloc)
	for &h in ps.hits do proc_catalog_destroy_entry(&h.entry, def_alloc)
	if ps.hits != nil        do delete(ps.hits, def_alloc)
	if ps.all_matches != nil do delete(ps.all_matches, def_alloc)
	ps^ = {}
}

@(private = "file")
_make_bank_from_static :: proc(gen: u64) -> ^_Catalog_Bank {
	def_alloc := runtime.default_allocator()
	bank := new(_Catalog_Bank, def_alloc)
	mem.dynamic_arena_init(&bank.arena, def_alloc, def_alloc)
	a := mem.dynamic_arena_allocator(&bank.arena)
	bank.gen = gen

	n := len(BP_STATIC_HOT_API_CATALOG)
	entries := make([]Proc_Catalog_Entry, n, a)
	for st, i in BP_STATIC_HOT_API_CATALOG {
		params: []Proc_Catalog_Param
		if st.param_count > 0 {
			st_params := BP_STATIC_HOT_API_PARAMS[int(st.param_start) : int(st.param_start) + int(st.param_count)]
			params = make([]Proc_Catalog_Param, len(st_params), a)
			for sp, pi in st_params {
				params[pi] = Proc_Catalog_Param{
					name          = _clone_cat_str(sp.name, a),
					pin_type      = sp.pin_type,
					odin_type     = _clone_cat_str(sp.odin_type, a),
					custom_type   = _clone_cat_str(sp.custom_type, a),
					enum_variants = _clone_cat_str(sp.enum_variants, a),
					pass_mode     = sp.pass_mode,
					container     = sp.container,
					default_bool  = sp.default_bool,
					default_int   = sp.default_int,
					default_u64   = sp.default_u64,
					default_f32   = sp.default_f32,
					default_vec3  = sp.default_vec3,
					default_vec4  = sp.default_vec4,
					default_str   = _clone_cat_str(sp.default_str, a),
				}
			}
		}
		results: []Proc_Catalog_Param
		if st.result_count > 0 {
			st_results := BP_STATIC_HOT_API_PARAMS[int(st.result_start) : int(st.result_start) + int(st.result_count)]
			results = make([]Proc_Catalog_Param, len(st_results), a)
			for sr, ri in st_results {
				results[ri] = Proc_Catalog_Param{
					name          = _clone_cat_str(sr.name, a),
					pin_type      = sr.pin_type,
					odin_type     = _clone_cat_str(sr.odin_type, a),
					custom_type   = _clone_cat_str(sr.custom_type, a),
					enum_variants = _clone_cat_str(sr.enum_variants, a),
					pass_mode     = sr.pass_mode,
					container     = sr.container,
				}
			}
		}
		entries[i] = Proc_Catalog_Entry{
			name         = _clone_cat_str(st.name, a),
			import_alias = _clone_cat_str("hot", a),
			import_path  = _clone_cat_str("haati:engine/hot_api", a),
			package_name = _clone_cat_str("hot_api", a),
			category     = _clone_cat_str("Hot API", a),
			source       = .Hot_API,
			rel_file     = _clone_cat_str(st.rel_file, a),
			line         = st.line,
			doc          = _clone_cat_str(st.doc, a),
			sig          = _clone_cat_str(st.sig, a),
			search_hay   = fmt.aprintf("hot %s Hot API %s %s", st.name, st.sig, st.doc, allocator = a),
			is_pure      = st.is_pure,
			params       = params,
			results      = results,
		}
	}
	bank.entries = entries
	pkgs := make([]Proc_Catalog_Package_Info, 1, a)
	pkgs[0] = Proc_Catalog_Package_Info{
		import_path = _clone_cat_str("haati:engine/hot_api", a),
		alias       = _clone_cat_str("hot", a),
		source      = .Hot_API,
	}
	bank.packages = pkgs
	return bank
}

// Initializes only the instant static `hot_api` bank (0 ms) without launching
// the background stdlib/engine AST scan yet. Call `proc_catalog_refresh_async()`
// after startup warmup frames settle.
proc_catalog_init_deferred :: proc(project_root_override: string = "") {
	sync.rw_mutex_lock(&_cat.mu)
	if !_cat.initialized {
		_cat.initialized = true
		_cat.shutting_down = false
		_cat.gen_counter += 1
		_cat.bank = _make_bank_from_static(_cat.gen_counter)
	}
	if project_root_override != "" {
		if _cat.project_override != "" do delete(_cat.project_override, runtime.default_allocator())
		_cat.project_override = strings.clone(project_root_override, runtime.default_allocator())
	}
	sync.rw_mutex_unlock(&_cat.mu)
}

// Initializes the global Procedure Catalog with the prebuilt static `hot_api`
// table (0 ms ready) and kicks off async multi-core indexing of stdlib, engine,
// plugins, and project scripts.
proc_catalog_init :: proc(project_root_override: string = "") {
	proc_catalog_init_deferred(project_root_override)
	proc_catalog_refresh_async(project_root_override)
}

proc_catalog_wait_idle :: proc() {
	core.job_wait(&_cat.index_fence, assist_bg = true)
	core.job_wait(&_cat.search_fence, assist_bg = false)
}

proc_catalog_shutdown :: proc() {
	intrinsics.atomic_store_explicit(&_cat.shutting_down, true, .Release)
	intrinsics.atomic_add_explicit(&_cat.search_seq, 1, .Acq_Rel)
	proc_catalog_wait_idle()

	sync.rw_mutex_lock(&_cat.mu)
	if _cat.bank != nil {
		_destroy_bank(_cat.bank)
		_cat.bank = nil
	}
	if _cat.project_override != "" {
		delete(_cat.project_override, runtime.default_allocator())
		_cat.project_override = ""
	}
	_cat.indexing = false
	_cat.initialized = false
	sync.rw_mutex_unlock(&_cat.mu)

	sync.mutex_lock(&_cat.search_mu)
	_destroy_published_search(&_cat.published)
	sync.mutex_unlock(&_cat.search_mu)
}

@(private = "file")
_Scan_Package_Task :: struct {
	dir_path:     string,
	import_alias: string,
	import_path:  string,
	category:     string,
	source:       Proc_Catalog_Source,
	file_rel_base: string,
}

@(private = "file")
_is_catalog_skipped_odin_file :: proc(name: string) -> bool {
	if !strings.has_suffix(name, ".odin") do return true
	lo := strings.to_lower(name, context.temp_allocator)
	if strings.has_suffix(lo, "_generated.odin") ||
	   strings.has_suffix(lo, "_abi_gen.odin") ||
	   strings.has_suffix(lo, "_test.odin") ||
	   strings.has_suffix(lo, "_tests.odin") {
		return true
	}
	non_win := [?]string{
		"_linux.odin", "_darwin.odin", "_freebsd.odin", "_openbsd.odin",
		"_netbsd.odin", "_unix.odin", "_posix.odin", "_js.odin",
		"_wasm.odin", "_haiku.odin", "_orca.odin", "_essence.odin",
		"_wasi.odin", "_sysv.odin", "_nolibc.odin", "_freestanding.odin",
		"_android.odin",
	}
	for suf in non_win {
		if strings.has_suffix(lo, suf) do return true
	}
	return false
}

@(private = "file")
_should_skip_dir_name :: proc(base: string, source: Proc_Catalog_Source = .Engine) -> bool {
	if base == "" do return true
	if base[0] == '.' do return true
	lo := strings.to_lower(base, context.temp_allocator)
	switch lo {
	case "builds", "library", "tests", "test", "examples", "example",
	     "benchmarks", "benchmark", "docs", "doc", "demos", "_internal", "obj", "tmp":
		return true
	}
	if source != .Stdlib {
		switch lo {
		case "registration", "hot_api", "tools", "external", "vendor":
			return true
		}
	}
	return false
}

@(private = "file")
_collect_odin_packages_recursive :: proc(
	root_dir: string,
	imp_prefix: string,
	cat_prefix: string,
	rel_prefix: string,
	source: Proc_Catalog_Source,
	max_depth: int,
	out: ^[dynamic]_Scan_Package_Task,
	seen_dirs: ^map[string]bool,
	alloc: runtime.Allocator,
) {
	if root_dir == "" || !os.exists(root_dir) do return

	_Walk_Item :: struct {
		dir:      string,
		rel_sub:  string,
		depth:    int,
	}
	stack := make([dynamic]_Walk_Item, 0, 32, context.temp_allocator)
	append(&stack, _Walk_Item{dir = root_dir, rel_sub = "", depth = 0})

	for len(stack) > 0 {
		cur := pop(&stack)
		dh, oerr := os.open(cur.dir)
		if oerr != nil do continue
		infos, rerr := os.read_dir(dh, -1, context.temp_allocator)
		os.close(dh)
		if rerr != nil {
			continue
		}
		defer os.file_info_slice_delete(infos, context.temp_allocator)

		has_odin := false
		for fi in infos {
			is_d := fi.type == .Directory || (fi.type == .Symlink && os.is_dir(fi.fullpath))
			if is_d {
				if cur.depth < max_depth && !_should_skip_dir_name(fi.name, source) {
					sub_rel := cur.rel_sub != "" ? fmt.tprintf("%s/%s", cur.rel_sub, fi.name) : fi.name
					append(&stack, _Walk_Item{dir = fi.fullpath, rel_sub = sub_rel, depth = cur.depth + 1})
				}
			} else if !_is_catalog_skipped_odin_file(fi.name) {
				has_odin = true
			}
		}

		if has_odin {
			norm_dir, _ := strings.replace_all(cur.dir, "\\", "/", context.temp_allocator)
			low_dir := strings.to_lower(norm_dir, context.temp_allocator)
			if seen_dirs[low_dir] do continue
			seen_dirs[strings.clone(low_dir, context.temp_allocator)] = true

			base := filepath.base(cur.dir)
			imp := ""
			alias := ""
			if imp_prefix != "" {
				if cur.rel_sub != "" {
					if strings.has_suffix(imp_prefix, ":") {
						imp = fmt.tprintf("%s%s", imp_prefix, cur.rel_sub)
					} else {
						imp = fmt.tprintf("%s/%s", imp_prefix, cur.rel_sub)
					}
				} else {
					imp = imp_prefix
				}
				alias = sanitize_odin_package_ident(base, context.temp_allocator, preserve_case = true)
			}
			cat := cur.rel_sub != "" ? fmt.tprintf("%s / %s", cat_prefix, cur.rel_sub) : cat_prefix
			rel_b := cur.rel_sub != "" ? fmt.tprintf("%s/%s", rel_prefix, cur.rel_sub) : rel_prefix
			append(out, _Scan_Package_Task{
				dir_path      = strings.clone(cur.dir, alloc),
				import_alias  = strings.clone(alias, alloc),
				import_path   = strings.clone(imp, alloc),
				category      = strings.clone(cat, alloc),
				source        = source,
				file_rel_base = strings.clone(rel_b, alloc),
			})
		}
	}
}

@(private = "file")
_cat_ast_slice :: proc(src: string, n: ^ast.Node) -> string {
	if n == nil || src == "" do return ""
	s := n.pos.offset
	e := n.end.offset
	if s < 0 || e < s || e > len(src) do return ""
	return strings.trim_space(src[s:e])
}

@(private = "file")
_cat_extract_doc :: proc(d: ^ast.Value_Decl) -> string {
	if d == nil || d.docs == nil do return ""
	sb := strings.builder_make(0, 128, context.temp_allocator)
	for c in d.docs.list {
		t := strings.trim_space(c.text)
		t = strings.trim_prefix(t, "//")
		t = strings.trim_space(t)
		if t == "" do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, t)
	}
	return strings.to_string(sb)
}

@(private = "file")
_cat_has_private_attr :: proc(d: ^ast.Value_Decl) -> bool {
	if d == nil || d.attributes == nil do return false
	for a in d.attributes {
		if a == nil do continue
		for el in a.elems {
			if el == nil do continue
			if id, ok := el.derived.(^ast.Ident); ok && id.name == "private" do return true
			if fv, ok2 := el.derived.(^ast.Field_Value); ok2 {
				if fid, ok3 := fv.field.derived.(^ast.Ident); ok3 && fid.name == "private" do return true
			}
		}
	}
	return false
}

@(private = "file")
_cat_map_ast_type :: proc(
	src: string,
	texpr: ^ast.Expr,
	enum_map: ^map[string]string,
) -> (pin_type: hot.Hot_Pin_Type, odin_type, custom_type, enum_vars: string, container: VG_Container_Kind, pass_mode: hot.Hot_Pass_Mode, has_unbounded_poly: bool) {
	container = .Single
	pass_mode = .Copy_Value
	if texpr == nil do return .Raw_Ptr, "rawptr", "", "", .Single, .Copy_Value, false

	cur := texpr
	if ptr, ok := cur.derived.(^ast.Pointer_Type); ok {
		pass_mode = .By_Reference
		cur = ptr.elem
	}
	if cur != nil {
		#partial switch at in cur.derived {
		case ^ast.Dynamic_Array_Type:
			container = .Dynamic_Array
			cur = at.elem
		case ^ast.Array_Type:
			if at.len == nil {
				container = .Slice
				cur = at.elem
			} else {
				len_s := _cat_ast_slice(src, at.len)
				elem_s := _cat_ast_slice(src, at.elem)
				if elem_s == "f32" || elem_s == "f64" || strings.has_prefix(elem_s, "$") {
					switch len_s {
					case "2": return .Vec2, _cat_ast_slice(src, texpr), "", "", .Single, pass_mode, false
					case "3": return .Vec3, _cat_ast_slice(src, texpr), "", "", .Single, pass_mode, false
					case "4": return .Vec4, _cat_ast_slice(src, texpr), "", "", .Single, pass_mode, false
					}
				}
				container = .Fixed_Array
				cur = at.elem
			}
		}
	}

	raw_full := _cat_ast_slice(src, texpr)
	if cur != nil {
		if _, is_poly := cur.derived.(^ast.Poly_Type); is_poly {
			poly_raw := _cat_ast_slice(src, cur)
			if strings.contains(poly_raw, "[3]") do return .Vec3, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "[2]") do return .Vec2, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "[4]") do return .Vec4, raw_full, "", "", container, pass_mode, false
			if strings.contains(poly_raw, "Quaternion") do return .Quat, raw_full, "", "", container, pass_mode, false
			return .Float, raw_full, "", "", container, pass_mode, false
		}
	}

	leaf := cur != nil ? _cat_ast_slice(src, cur) : raw_full
	if strings.contains(leaf, "[3]") do return .Vec3, raw_full, "", "", container, pass_mode, false
	if strings.contains(leaf, "[2]") do return .Vec2, raw_full, "", "", container, pass_mode, false
	if strings.contains(leaf, "[4]") do return .Vec4, raw_full, "", "", container, pass_mode, false
	base := leaf
	if dot := strings.last_index_byte(leaf, '.'); dot >= 0 && dot + 1 < len(leaf) {
		base = leaf[dot + 1:]
	}
	// Instantiated matrix/vector aliases like `[3]$T` or `linalg.Vector3f32`
	if strings.has_prefix(base, "$") {
		return .Float, raw_full, "", "", container, pass_mode, false
	}
	if strings.contains(base, "Vector3") do return .Vec3, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Vector2") do return .Vec2, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Vector4") do return .Vec4, raw_full, "", "", container, pass_mode, false
	if strings.contains(base, "Quaternion") do return .Quat, raw_full, base, "", container, pass_mode, false

	if ev, has_ev := enum_map[base]; has_ev {
		return .Enum_U8, raw_full, base, ev, container, pass_mode, false
	}

	switch base {
	case "bool", "b8", "b16", "b32", "b64":
		return .Bool, raw_full, "", "", container, pass_mode, false
	case "u8", "byte":
		return .U8, raw_full, "", "", container, pass_mode, false
	case "i8":
		return .I8, raw_full, "", "", container, pass_mode, false
	case "u16":
		return .U16, raw_full, "", "", container, pass_mode, false
	case "i16":
		return .I16, raw_full, "", "", container, pass_mode, false
	case "u32":
		return .U32, raw_full, "", "", container, pass_mode, false
	case "u64", "uint", "uintptr":
		return .U64, raw_full, "", "", container, pass_mode, false
	case "i64":
		return .Int64, raw_full, "", "", container, pass_mode, false
	case "int", "i32", "rune":
		return .Int, raw_full, "", "", container, pass_mode, false
	case "f32", "f16":
		return .Float, raw_full, "", "", container, pass_mode, false
	case "f64":
		return .F64, raw_full, "", "", container, pass_mode, false
	case "string", "cstring":
		return .String, raw_full, "", "", container, pass_mode, false
	case "rawptr":
		return .Raw_Ptr, raw_full, "", "", container, .Copy_Value, false
	case "Hot_Entity", "Entity", "Transform_Handle", "Handle":
		return .Entity, raw_full, base, "", container, pass_mode, false
	case "Hot_Delegate":
		return .Delegate, raw_full, base, "", container, pass_mode, false
	case "Hot_Gameplay_Tag", "Gameplay_Tag":
		return .Gameplay_Tag, raw_full, base, "", container, pass_mode, false
	case "quaternion128", "Quat":
		return .Quat, raw_full, base, "", container, pass_mode, false
	case "Vec2":
		return .Vec2, raw_full, "", "", container, pass_mode, false
	case "Vec3":
		return .Vec3, raw_full, "", "", container, pass_mode, false
	case "Vec4", "Color":
		return .Vec4, raw_full, "", "", container, pass_mode, false
	}

	return .Struct_Val, raw_full, base, "", container, pass_mode, false
}

@(private = "file")
_cat_populate_default :: proc(pr: ^Proc_Catalog_Param, def_txt: string, alloc: runtime.Allocator) {
	if def_txt == "" do return
	t := strings.trim_space(def_txt)
	#partial switch pr.pin_type {
	case .Bool:
		pr.default_bool = (t == "true")
	case .Int, .I8, .I16:
		if iv, ok := strconv.parse_int(t); ok do pr.default_int = i32(iv)
	case .U8, .U16, .U32, .U64:
		if uv, ok := strconv.parse_u64(t); ok {
			pr.default_u64 = uv
			pr.default_int = i32(min(uv, u64(max(i32))))
		}
	case .Enum_U8:
		if pr.enum_variants != "" {
			clean := strings.trim_prefix(t, ".")
			if dot := strings.last_index_byte(clean, '.'); dot >= 0 && dot + 1 < len(clean) {
				clean = clean[dot + 1:]
			}
			idx := 0
			rem := pr.enum_variants
			for len(rem) > 0 {
				sep := strings.index_byte(rem, ',')
				it := sep >= 0 ? rem[:sep] : rem
				if it == clean {
					pr.default_u64 = u64(idx)
					pr.default_int = i32(idx)
					break
				}
				idx += 1
				if sep < 0 do break
				rem = rem[sep + 1:]
			}
		}
	case .Float, .F64:
		if fv, ok := strconv.parse_f32(t); ok do pr.default_f32 = fv
	case .String, .Asset:
		if len(t) >= 2 && ((t[0] == '"' && t[len(t)-1] == '"') || (t[0] == '`' && t[len(t)-1] == '`')) {
			pr.default_str = strings.clone(t[1 : len(t)-1], alloc)
		}
	}
}

@(private = "file")
_cat_infer_is_pure :: proc(source: Proc_Catalog_Source, name: string, params: []Proc_Catalog_Param, results: []Proc_Catalog_Param) -> bool {
	if len(results) == 0 do return false
	for p in params {
		if p.pass_mode == .By_Reference do return false
	}
	if source == .Stdlib {
		// Most pure stdlib functions in math/strings/slice have no pointer inputs, except writers/printers/rand-seed.
		ln := strings.to_lower(name, context.temp_allocator)
		if strings.has_prefix(ln, "print") || strings.has_prefix(ln, "write_") || strings.has_prefix(ln, "reset") ||
		   strings.has_prefix(ln, "free") || strings.has_prefix(ln, "delete") || strings.has_prefix(ln, "init") ||
		   strings.has_prefix(ln, "destroy") || strings.has_prefix(ln, "set_") || strings.has_prefix(ln, "sleep") {
			return false
		}
		return true
	}
	ln := strings.to_lower(name, context.temp_allocator)
	impure := [?]string{
		"bind_", "unbind_", "set_", "print", "log_", "spawn_", "destroy_",
		"play_", "apply_", "add_", "remove_", "clear_", "write_", "stamp_",
		"bend_", "slice_", "paint_", "character_move", "character_jump", "eqs_",
		"register_", "emit_", "broadcast_", "ai_find_path", "init", "shutdown",
		"update", "draw", "render", "save", "load", "delete",
	}
	for pref in impure {
		if strings.has_prefix(ln, pref) do return false
	}
	return true
}

@(private = "file")
_cat_silent_err :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {}

@(private = "file")
_cat_extract_fields :: proc(
	src: string,
	fl: ^ast.Field_List,
	enum_map: ^map[string]string,
	is_results: bool,
	out: ^[dynamic]Proc_Catalog_Param,
	alloc: runtime.Allocator,
) -> (valid: bool) {
	if fl == nil do return true
	for f, fi in fl.list {
		if f == nil do continue
		if f.type != nil {
			if _, is_ell := f.type.derived.(^ast.Ellipsis); is_ell do continue
		}
		type_str := f.type != nil ? _cat_ast_slice(src, f.type) : ""
		def_str  := f.default_value != nil ? _cat_ast_slice(src, f.default_value) : ""
		if strings.contains(def_str, "#caller_location") || strings.contains(type_str, "Source_Code_Location") do continue

		skip := false
		if !is_results {
			for nm in f.names {
				ns := _cat_ast_slice(src, nm)
				if strings.has_prefix(ns, "$") do return false // compile-time type/value specialization
				if f.default_value != nil && (ns == "allocator" || ns == "loc") {
					skip = true
					break
				}
			}
		}
		if skip do continue

		pt, ot, ct, ev, ck, pm, _ := _cat_map_ast_type(src, f.type, enum_map)
		if f.type == nil && f.default_value != nil {
			if def_str == "true" || def_str == "false" {
				pt = .Bool; ot = "bool"
			} else if strings.has_prefix(def_str, "\"") {
				pt = .String; ot = "string"
			} else if strings.contains_rune(def_str, '.') {
				pt = .Float; ot = "f32"
			} else {
				pt = .Int; ot = "int"
			}
		}

		if len(f.names) == 0 {
			pname := is_results ? (fi == 0 ? "Result" : fmt.tprintf("Result_%d", fi)) : fmt.tprintf("arg_%d", fi)
			pr := Proc_Catalog_Param{
				name          = strings.clone(pname, alloc),
				pin_type      = pt,
				odin_type     = strings.clone(ot, alloc),
				custom_type   = _clone_cat_str(ct, alloc),
				enum_variants = _clone_cat_str(ev, alloc),
				pass_mode     = pm,
				container     = ck,
			}
			_cat_populate_default(&pr, def_str, alloc)
			append(out, pr)
			continue
		}

		for nm in f.names {
			pname := _cat_ast_slice(src, nm)
			if strings.has_prefix(pname, "$") do return false
			if pname == "" || pname == "_" {
				pname = is_results ? fmt.tprintf("Result_%d", len(out)) : fmt.tprintf("arg_%d", len(out))
			}
			pr := Proc_Catalog_Param{
				name          = strings.clone(pname, alloc),
				pin_type      = pt,
				odin_type     = strings.clone(ot, alloc),
				custom_type   = _clone_cat_str(ct, alloc),
				enum_variants = _clone_cat_str(ev, alloc),
				pass_mode     = pm,
				container     = ck,
			}
			_cat_populate_default(&pr, def_str, alloc)
			append(out, pr)
		}
	}
	return true
}

@(private = "file")
_cat_scan_package_task :: proc(task: _Scan_Package_Task, out_entries: ^[dynamic]Proc_Catalog_Entry, alloc: runtime.Allocator) {
	dh, oerr := os.open(task.dir_path)
	if oerr != nil do return
	infos, rerr := os.read_dir(dh, -1, context.temp_allocator)
	os.close(dh)
	if rerr != nil do return
	defer os.file_info_slice_delete(infos, context.temp_allocator)

	_Raw_Decl :: struct {
		name:     string,
		src:      string,
		rel_file: string,
		line:     int,
		doc:      string,
		expr:     ^ast.Expr,
	}

	pkg_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&pkg_arena, runtime.default_allocator(), runtime.default_allocator())
	defer mem.dynamic_arena_destroy(&pkg_arena)
	palloc := mem.dynamic_arena_allocator(&pkg_arena)

	raw_decls   := make([dynamic]_Raw_Decl, 0, 64, palloc)
	enum_map    := make(map[string]string, 16, palloc)
	proc_lits   := make(map[string]_Raw_Decl, 64, palloc)
	ident_alias := make(map[string]_Raw_Decl, 32, palloc)
	pkg_name    := ""

	for fi in infos {
		if fi.type == .Directory || _is_catalog_skipped_odin_file(fi.name) do continue
		if task.source == .Stdlib && fi.size > 1024 * 1024 do continue
		raw_bytes, rd_err := os.read_entire_file(fi.fullpath, palloc)
		if rd_err != nil do continue

		raw_src := string(raw_bytes)
		safe_src := raw_src
		if task.source == .Project {
			s2, depth_ok := odin_prepare_src_for_safe_parse(raw_src, fi.fullpath, palloc, _cat_silent_err)
			if !depth_ok do continue
			safe_src = s2
		}

		f := ast.File{src = safe_src, fullpath = fi.fullpath}
		p := parser.Parser{err = _cat_silent_err, warn = _cat_silent_err, flags = {.Optional_Semicolons}}
		prev_a := context.allocator
		context.allocator = palloc
		_ = parser.parse_file(&p, &f)
		context.allocator = prev_a

		if pkg_name == "" && f.pkg_name != "" {
			pkg_name = strings.clone(f.pkg_name, alloc)
		}
		if f.pkg_name == "main" && task.source != .Project do continue

		rel_file := fmt.aprintf("%s/%s", task.file_rel_base, fi.name, allocator = palloc)

		for decl_s in f.decls {
			vd, is_vd := decl_s.derived_stmt.(^ast.Value_Decl)
			if !is_vd || vd.is_mutable || len(vd.names) == 0 || len(vd.values) == 0 do continue
			if _cat_has_private_attr(vd) do continue

			dname := _cat_ast_slice(safe_src, vd.names[0])
			if dname == "" || strings.has_prefix(dname, "_") do continue
			if len(vd.attributes) > 0 {
				// Quick check for @(test) / @(fini) / @(init) lifecycle hooks
				skip_hook := false
				for a in vd.attributes {
					if a == nil do continue
					for el in a.elems {
						anm := _cat_ast_slice(safe_src, el)
						if anm == "test" || anm == "init" || anm == "fini" {
							skip_hook = true
							break
						}
					}
				}
				if skip_hook do continue
			}

			val := vd.values[0]
			rec := _Raw_Decl{
				name     = strings.clone(dname, palloc),
				src      = safe_src,
				rel_file = rel_file,
				line     = vd.pos.line,
				doc      = strings.clone(_cat_extract_doc(vd), palloc),
				expr     = val,
			}
			append(&raw_decls, rec)

			#partial switch v in val.derived {
			case ^ast.Enum_Type:
				vb := strings.builder_make(0, 64, palloc)
				for ef in v.fields {
					f_id := _cat_ast_slice(safe_src, ef)
					if eq := strings.index_byte(f_id, '='); eq >= 0 {
						f_id = strings.trim_space(f_id[:eq])
					}
					if f_id == "" do continue
					if strings.builder_len(vb) > 0 do strings.write_byte(&vb, ',')
					strings.write_string(&vb, f_id)
				}
				enum_map[rec.name] = strings.to_string(vb)
			case ^ast.Proc_Lit:
				proc_lits[rec.name] = rec
			case ^ast.Ident:
				ident_alias[rec.name] = rec
			}
		}
	}

	seen_names := make(map[string]bool, 64, context.temp_allocator)
	for rec in raw_decls {
		if seen_names[rec.name] do continue

		target := _Raw_Decl{}
		lit: ^ast.Proc_Lit = nil
		entry_kind := Proc_Catalog_Entry_Kind.Procedure
		doc := rec.doc

		#partial switch v in rec.expr.derived {
		case ^ast.Struct_Type:
			st_fields := make([dynamic]Proc_Catalog_Param, 0, 8, alloc)
			if v.fields != nil {
				for fl in v.fields.list {
					if fl == nil do continue
					f_pt, f_ot, f_ct, f_ev, f_ck, f_pm, _ := _cat_map_ast_type(rec.src, fl.type, &enum_map)
					if len(fl.names) == 0 && fl.type != nil {
						append(&st_fields, Proc_Catalog_Param{
							name          = strings.clone("using", alloc),
							pin_type      = f_pt,
							odin_type     = strings.clone(f_ot, alloc),
							custom_type   = _clone_cat_str(f_ct, alloc),
							enum_variants = _clone_cat_str(f_ev, alloc),
							pass_mode     = f_pm,
							container     = f_ck,
						})
					} else {
						for nm in fl.names {
							fnm := _cat_ast_slice(rec.src, nm)
							if fnm == "" || strings.has_prefix(fnm, "_") do continue
							append(&st_fields, Proc_Catalog_Param{
								name          = strings.clone(fnm, alloc),
								pin_type      = f_pt,
								odin_type     = strings.clone(f_ot, alloc),
								custom_type   = _clone_cat_str(f_ct, alloc),
								enum_variants = _clone_cat_str(f_ev, alloc),
								pass_mode     = f_pm,
								container     = f_ck,
							})
						}
					}
				}
			}
			sig_s := fmt.aprintf("struct (%d field(s))", len(st_fields), allocator = alloc)
			hay_s := fmt.aprintf("%s %s struct %s %s", task.import_alias, rec.name, task.category, doc, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(task.import_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Struct,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				search_hay   = hay_s,
				params       = st_fields[:],
			})
			continue

		case ^ast.Enum_Type:
			ev_fields := make([dynamic]Proc_Catalog_Param, 0, len(v.fields), alloc)
			for ef in v.fields {
				f_id := _cat_ast_slice(rec.src, ef)
				if eq := strings.index_byte(f_id, '='); eq >= 0 {
					f_id = strings.trim_space(f_id[:eq])
				}
				if f_id == "" do continue
				append(&ev_fields, Proc_Catalog_Param{
					name      = strings.clone(f_id, alloc),
					pin_type  = .Enum_U8,
					odin_type = strings.clone(rec.name, alloc),
				})
			}
			sig_s := fmt.aprintf("enum (%d variants)", len(ev_fields), allocator = alloc)
			hay_s := fmt.aprintf("%s %s enum %s %s", task.import_alias, rec.name, task.category, doc, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(task.import_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Enum,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				search_hay   = hay_s,
				params       = ev_fields[:],
			})
			continue

		case ^ast.Basic_Lit:
			val_s := _cat_ast_slice(rec.src, rec.expr)
			if len(val_s) > 48 do val_s = fmt.tprintf("%s...", val_s[:48])
			sig_s := fmt.aprintf("const = %s", val_s, allocator = alloc)
			hay_s := fmt.aprintf("%s %s const %s", task.import_alias, rec.name, sig_s, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(task.import_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Const,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				search_hay   = hay_s,
			})
			continue

		case ^ast.Distinct_Type:
			rhs_s := _cat_ast_slice(rec.src, v.type)
			if len(rhs_s) > 64 do rhs_s = fmt.tprintf("%s...", rhs_s[:64])
			sig_s := fmt.aprintf("distinct %s", rhs_s, allocator = alloc)
			hay_s := fmt.aprintf("%s %s distinct %s %s", task.import_alias, rec.name, sig_s, doc, allocator = alloc)
			seen_names[rec.name] = true
			append(out_entries, Proc_Catalog_Entry{
				name         = strings.clone(rec.name, alloc),
				import_alias = _clone_cat_str(task.import_alias, alloc),
				import_path  = _clone_cat_str(task.import_path, alloc),
				package_name = pkg_name,
				category     = _clone_cat_str(task.category, alloc),
				kind         = .Type_Alias,
				source       = task.source,
				rel_file     = strings.clone(rec.rel_file, alloc),
				line         = rec.line,
				doc          = _clone_cat_str(doc, alloc),
				sig          = sig_s,
				search_hay   = hay_s,
			})
			continue

		case ^ast.Proc_Lit:
			target = rec
			lit = v
			entry_kind = .Procedure
		case ^ast.Proc_Group:
			entry_kind = .Proc_Group
			// Pick the best f32 / Vec3 / non-64-bit overload cleanly.
			best_score := -1
			for arg in v.args {
				aname := _cat_ast_slice(rec.src, arg)
				if m, ok := proc_lits[aname]; ok {
					sc := 10
					la := strings.to_lower(aname, context.temp_allocator)
					if strings.has_suffix(la, "_ctx") do sc = 100
					else if strings.has_suffix(la, "_f32") || strings.contains(la, "vector3f32") || strings.contains(la, "cross3") do sc = 90
					else if mlit, ok_ml := m.expr.derived.(^ast.Proc_Lit); ok_ml && mlit.type != nil {
						pt_raw := _cat_ast_slice(m.src, mlit.type)
						if strings.contains(pt_raw, "[3]") do sc = 80
						else if strings.contains(pt_raw, "f32") do sc = 70
					}
					if sc == 10 {
						if strings.contains(la, "string") do sc = 50
						else if strings.contains(la, "scalar_") || strings.has_suffix(la, "_f16") || strings.has_suffix(la, "_f64") do sc = 2
					}
					if sc > best_score {
						best_score = sc
						target = m
						lit, _ = m.expr.derived.(^ast.Proc_Lit)
					}
				}
			}
			if lit == nil do continue
			if doc == "" do doc = target.doc
		case ^ast.Ident:
			cur := v.name
			for _ in 0 ..< 4 {
				if m, ok := proc_lits[cur]; ok {
					target = m
					lit, _ = m.expr.derived.(^ast.Proc_Lit)
					break
				}
				if nxt, ok2 := ident_alias[cur]; ok2 {
					if ni, ok3 := nxt.expr.derived.(^ast.Ident); ok3 {
						cur = ni.name
						continue
					}
				}
				break
			}
			if lit == nil do continue
			if doc == "" do doc = target.doc
		case:
			continue
		}

		if lit == nil || lit.type == nil do continue
		pt, ok_pt := lit.type.derived.(^ast.Proc_Type)
		if !ok_pt do continue

		// Skip host runtime / compiler intrinsics unless project/hot_api
		if task.source != .Project && strings.contains(target.src[max(lit.type.pos.offset, 0):min(lit.type.end.offset, len(target.src))], "#type") {
			continue
		}

		params_buf  := make([dynamic]Proc_Catalog_Param, 0, 6, alloc)
		results_buf := make([dynamic]Proc_Catalog_Param, 0, 2, alloc)
		if !_cat_extract_fields(target.src, pt.params, &enum_map, false, &params_buf, alloc) do continue
		if !_cat_extract_fields(target.src, pt.results, &enum_map, true, &results_buf, alloc) do continue
		// Inherit resolved type for polymorphic back-reference results like `-> (c: T)` when first param is `$T/...`
		if len(params_buf) > 0 {
			for &rr in results_buf {
				if rr.pin_type == .Struct_Val && (rr.custom_type == "T" || rr.custom_type == "V" || rr.custom_type == "E" || rr.custom_type == "Q") {
					rr.pin_type = params_buf[0].pin_type
					rr.custom_type = _clone_cat_str(params_buf[0].custom_type, alloc)
				}
			}
		}

		sb_sig := strings.builder_make(0, 96, context.temp_allocator)
		if task.import_alias != "" {
			fmt.sbprintf(&sb_sig, "%s.%s(", task.import_alias, rec.name)
		} else {
			fmt.sbprintf(&sb_sig, "%s(", rec.name)
		}
		for pr, pi in params_buf {
			if pi > 0 do strings.write_string(&sb_sig, ", ")
			fmt.sbprintf(&sb_sig, "%s: %s", pr.name, pr.odin_type)
		}
		strings.write_byte(&sb_sig, ')')
		if len(results_buf) == 1 {
			fmt.sbprintf(&sb_sig, " -> %s", results_buf[0].odin_type)
		} else if len(results_buf) > 1 {
			strings.write_string(&sb_sig, " -> (")
			for rr, ri in results_buf {
				if ri > 0 do strings.write_string(&sb_sig, ", ")
				fmt.sbprintf(&sb_sig, "%s: %s", rr.name, rr.odin_type)
			}
			strings.write_byte(&sb_sig, ')')
		}

		sig_str := strings.clone(strings.to_string(sb_sig), alloc)
		hay := fmt.aprintf("%s %s %s %s %s", task.import_alias, rec.name, task.category, sig_str, doc, allocator = alloc)

		seen_names[rec.name] = true
		append(out_entries, Proc_Catalog_Entry{
			name         = strings.clone(rec.name, alloc),
			import_alias = _clone_cat_str(task.import_alias, alloc),
			import_path  = _clone_cat_str(task.import_path, alloc),
			package_name = pkg_name,
			category     = _clone_cat_str(task.category, alloc),
			kind         = entry_kind,
			source       = task.source,
			rel_file     = strings.clone(rec.rel_file, alloc),
			line         = rec.line,
			doc          = _clone_cat_str(doc, alloc),
			sig          = sig_str,
			search_hay   = hay,
			is_pure      = _cat_infer_is_pure(task.source, rec.name, params_buf[:], results_buf[:]),
			params       = params_buf[:],
			results      = results_buf[:],
		})
	}
}

@(private = "file")
_Refresh_Job_Args :: struct {
	project_root: string,
}

@(private = "file")
_Index_Chunk_Ctx :: struct {
	tasks:   []_Scan_Package_Task,
	buckets: [][dynamic]Proc_Catalog_Entry,
	arenas:  []mem.Dynamic_Arena,
}

@(private = "file")
_index_worker_range :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := (^_Index_Chunk_Ctx)(user_data)
	if ctx == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	for i in start_idx ..< end_idx {
		if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do break
		a := mem.dynamic_arena_allocator(&ctx.arenas[i])
		_cat_scan_package_task(ctx.tasks[i], &ctx.buckets[i], a)
	}
}

@(private = "file")
_PROC_CATALOG_BIN_MAGIC :: "HTPCAT01"
_PROC_CATALOG_BIN_VER   :: u32(2)

@(private = "file")
_fnv1a_mix_u64 :: #force_inline proc(h, v: u64) -> u64 {
	return (h ~ v) * 1099511628211
}

@(private = "file")
_fnv1a_mix_str :: proc(h: u64, s: string) -> u64 {
	cur := h
	for i in 0 ..< len(s) {
		cur = (cur ~ u64(s[i])) * 1099511628211
	}
	return (cur ~ u64(len(s))) * 1099511628211
}

proc_catalog_compute_tasks_fingerprint :: proc(tasks: []_Scan_Package_Task, eng_r, proj_r: string, odin_root := "") -> u64 {
	per_task := make([]u64, len(tasks), context.temp_allocator)
	if len(tasks) > 0 {
		_FP_Ctx :: struct {
			tasks:  []_Scan_Package_Task,
			hashes: []u64,
		}
		ctx := _FP_Ctx{tasks = tasks, hashes = per_task}
		core.job_parallel_for(len(tasks), 2, proc(start_idx, end_idx: int, ud: rawptr) {
			c := (^_FP_Ctx)(ud)
			def_alloc := runtime.default_allocator()
			for i in start_idx ..< end_idx {
				t := c.tasks[i]
				h: u64 = 14695981039346656037
				h = _fnv1a_mix_str(h, t.dir_path)
				h = _fnv1a_mix_str(h, t.import_path)
				if hd, herr := os.open(t.dir_path); herr == nil {
					if infos, rerr := os.read_dir(hd, -1, def_alloc); rerr == nil {
						for fi in infos {
							if fi.type == .Directory || _is_catalog_skipped_odin_file(fi.name) do continue
							h = _fnv1a_mix_str(h, fi.name)
							h = _fnv1a_mix_u64(h, u64(fi.modification_time._nsec))
							h = _fnv1a_mix_u64(h, u64(fi.size))
						}
						os.file_info_slice_delete(infos, def_alloc)
					}
					os.close(hd)
				}
				c.hashes[i] = h
			}
		}, &ctx, lane = .Background)
	}
	total: u64 = 14695981039346656037
	total = _fnv1a_mix_str(total, eng_r)
	total = _fnv1a_mix_str(total, proj_r)
	total = _fnv1a_mix_str(total, odin_root)
	total = _fnv1a_mix_u64(total, u64(len(BP_STATIC_HOT_API_CATALOG)))
	for hv in per_task {
		total = _fnv1a_mix_u64(total, hv)
	}
	return total
}

@(private = "file")
_cat_bw_param :: proc(w: ^_Bin_Writer, p: Proc_Catalog_Param) {
	_bw_str(w, p.name)
	_bw_u8(w, u8(p.pin_type))
	_bw_str(w, p.odin_type)
	_bw_str(w, p.custom_type)
	_bw_str(w, p.enum_variants)
	_bw_u8(w, u8(p.pass_mode))
	_bw_u8(w, u8(p.container))
	_bw_u8(w, p.default_bool ? 1 : 0)
	_bw_u32(w, transmute(u32)p.default_int)
	_bw_u64(w, p.default_u64)
	_bw_u32(w, transmute(u32)p.default_f32)
	for c in 0 ..< 3 do _bw_u32(w, transmute(u32)p.default_vec3[c])
	for c in 0 ..< 4 do _bw_u32(w, transmute(u32)p.default_vec4[c])
	_bw_str(w, p.default_str)
}

@(private = "file")
_cat_br_param :: proc(r: ^_Bin_Reader, a: runtime.Allocator) -> (Proc_Catalog_Param, bool) {
	p: Proc_Catalog_Param
	ok: bool
	if p.name, ok = _br_str(r, a); !ok do return {}, false
	pt_u8, ok_pt := _br_u8(r)
	if !ok_pt do return {}, false
	p.pin_type = hot.Hot_Pin_Type(pt_u8)
	if p.odin_type, ok = _br_str(r, a); !ok do return {}, false
	if p.custom_type, ok = _br_str(r, a); !ok do return {}, false
	if p.enum_variants, ok = _br_str(r, a); !ok do return {}, false
	pm_u8, ok_pm := _br_u8(r)
	ck_u8, ok_ck := _br_u8(r)
	db_u8, ok_db := _br_u8(r)
	di_u32, ok_di := _br_u32(r)
	du_u64, ok_du := _br_u64(r)
	df_u32, ok_df := _br_u32(r)
	if !ok_pm || !ok_ck || !ok_db || !ok_di || !ok_du || !ok_df do return {}, false
	p.pass_mode = hot.Hot_Pass_Mode(pm_u8)
	p.container = VG_Container_Kind(ck_u8)
	p.default_bool = db_u8 != 0
	p.default_int = transmute(i32)di_u32
	p.default_u64 = du_u64
	p.default_f32 = transmute(f32)df_u32
	for c in 0 ..< 3 {
		v, ok_v := _br_u32(r)
		if !ok_v do return {}, false
		p.default_vec3[c] = transmute(f32)v
	}
	for c in 0 ..< 4 {
		v, ok_v := _br_u32(r)
		if !ok_v do return {}, false
		p.default_vec4[c] = transmute(f32)v
	}
	if p.default_str, ok = _br_str(r, a); !ok do return {}, false
	return p, true
}

proc_catalog_save_binary_cache :: proc(
	cache_path:  string,
	fingerprint: u64,
	entries:     []Proc_Catalog_Entry,
	packages:    []Proc_Catalog_Package_Info = nil,
) -> bool {
	if cache_path == "" do return false
	if dir := filepath.dir(cache_path); dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	w := _Bin_Writer{buf = make([dynamic]u8, 0, max(4096, len(entries) * 160), context.temp_allocator)}
	append(&w.buf, ..transmute([]u8)string(_PROC_CATALOG_BIN_MAGIC))
	_bw_u32(&w, _PROC_CATALOG_BIN_VER)
	_bw_u64(&w, fingerprint)
	_bw_u32(&w, u32(len(packages)))
	for pk in packages {
		_bw_str(&w, pk.import_path)
		_bw_str(&w, pk.alias)
		_bw_str(&w, pk.dir_path)
		_bw_u8(&w, u8(pk.source))
	}
	_bw_u32(&w, u32(len(entries)))
	for e in entries {
		_bw_str(&w, e.name)
		_bw_str(&w, e.import_alias)
		_bw_str(&w, e.import_path)
		_bw_str(&w, e.package_name)
		_bw_str(&w, e.category)
		_bw_u8(&w, u8(e.kind))
		_bw_u8(&w, u8(e.source))
		_bw_str(&w, e.rel_file)
		_bw_u32(&w, transmute(u32)i32(e.line))
		_bw_str(&w, e.doc)
		_bw_str(&w, e.sig)
		_bw_str(&w, e.search_hay)
		_bw_u8(&w, e.is_pure ? 1 : 0)
		_bw_u32(&w, u32(len(e.params)))
		for p in e.params do _cat_bw_param(&w, p)
		_bw_u32(&w, u32(len(e.results)))
		for rs in e.results do _cat_bw_param(&w, rs)
	}
	return os.write_entire_file(cache_path, w.buf[:]) == nil
}

proc_catalog_load_binary_cache :: proc(
	cache_path:           string,
	expected_fingerprint: u64,
	ba:                   runtime.Allocator,
) -> (entries: []Proc_Catalog_Entry, packages: []Proc_Catalog_Package_Info, ok: bool) {
	if cache_path == "" do return nil, nil, false
	data, rerr := os.read_entire_file(cache_path, context.temp_allocator)
	if rerr != nil || len(data) < 28 || string(data[:8]) != _PROC_CATALOG_BIN_MAGIC do return nil, nil, false

	r := _Bin_Reader{buf = data, pos = 8}
	ver, ok_v := _br_u32(&r)
	fp, ok_fp := _br_u64(&r)
	pk_cnt, ok_pk := _br_u32(&r)
	if !ok_v || !ok_fp || !ok_pk || ver != _PROC_CATALOG_BIN_VER || fp != expected_fingerprint {
		return nil, nil, false
	}

	pkgs := make([]Proc_Catalog_Package_Info, int(pk_cnt), ba)
	for pi in 0 ..< int(pk_cnt) {
		ok_s: bool
		if pkgs[pi].import_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].alias, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if pkgs[pi].dir_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		ps_u8, ok_ps := _br_u8(&r)
		if !ok_ps do return nil, nil, false
		pkgs[pi].source = Proc_Catalog_Source(ps_u8)
	}

	cnt, ok_c := _br_u32(&r)
	if !ok_c do return nil, nil, false

	out := make([dynamic]Proc_Catalog_Entry, 0, int(cnt), ba)
	for _ in 0 ..< cnt {
		e: Proc_Catalog_Entry
		ok_s: bool
		if e.name, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.import_alias, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.import_path, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.package_name, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.category, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		k_u8, ok_k := _br_u8(&r)
		if !ok_k do return nil, nil, false
		e.kind = Proc_Catalog_Entry_Kind(k_u8)
		src_u8, ok_src := _br_u8(&r)
		if !ok_src do return nil, nil, false
		e.source = Proc_Catalog_Source(src_u8)
		if e.rel_file, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		line_u32, ok_ln := _br_u32(&r)
		if !ok_ln do return nil, nil, false
		e.line = int(transmute(i32)line_u32)
		if e.doc, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.sig, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		if e.search_hay, ok_s = _br_str(&r, ba); !ok_s do return nil, nil, false
		pure_u8, ok_p := _br_u8(&r)
		if !ok_p do return nil, nil, false
		e.is_pure = pure_u8 != 0

		np, ok_np := _br_u32(&r)
		if !ok_np do return nil, nil, false
		e.params = make([]Proc_Catalog_Param, int(np), ba)
		for pi in 0 ..< int(np) {
			pv, ok_pv := _cat_br_param(&r, ba)
			if !ok_pv do return nil, nil, false
			e.params[pi] = pv
		}

		nr, ok_nr := _br_u32(&r)
		if !ok_nr do return nil, nil, false
		e.results = make([]Proc_Catalog_Param, int(nr), ba)
		for ri in 0 ..< int(nr) {
			rv, ok_rv := _cat_br_param(&r, ba)
			if !ok_rv do return nil, nil, false
			e.results[ri] = rv
		}
		append(&out, e)
	}
	return out[:], pkgs, true
}

@(private = "file")
_run_refresh_job :: proc(user_data: rawptr) {
	args := (^_Refresh_Job_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			if args.project_root != "" do delete(args.project_root, def_alloc)
			free(args, def_alloc)
		}
		sync.rw_mutex_lock(&_cat.mu)
		_cat.indexing = false
		sync.rw_mutex_unlock(&_cat.mu)
	}
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return

	eng_r := engine_root(context.temp_allocator)
	proj_r := args != nil && args.project_root != "" ? args.project_root : active_project_root()
	odin_r, has_odin_r := resolve_odin_root(context.temp_allocator)

	tasks := make([dynamic]_Scan_Package_Task, 0, 256, context.temp_allocator)
	seen_dirs := make(map[string]bool, 256, context.temp_allocator)

	// 1. Dynamic Full Odin Stdlib & Vendor scan ({odin_root}/{base,core,vendor}) — ZERO hardcoded whitelist!
	if has_odin_r && odin_r != "" {
		base_dir, _ := filepath.join({odin_r, "base"}, context.temp_allocator)
		_collect_odin_packages_recursive(base_dir, "base:", "Base Runtime", "base", .Stdlib, 4, &tasks, &seen_dirs, context.temp_allocator)

		core_dir, _ := filepath.join({odin_r, "core"}, context.temp_allocator)
		_collect_odin_packages_recursive(core_dir, "core:", "Core Stdlib", "core", .Stdlib, 5, &tasks, &seen_dirs, context.temp_allocator)

		vendor_dir, _ := filepath.join({odin_r, "vendor"}, context.temp_allocator)
		_collect_odin_packages_recursive(vendor_dir, "vendor:", "Vendor", "vendor", .Stdlib, 4, &tasks, &seen_dirs, context.temp_allocator)
	}

	// 2. Engine (`haati/engine/*`, skipping `hot_api`, `tests`, `registration`)
	eng_dir, _ := filepath.join({eng_r, "haati", "engine"}, context.temp_allocator)
	_collect_odin_packages_recursive(eng_dir, "haati:engine", "Engine", "haati/engine", .Engine, 3, &tasks, &seen_dirs, context.temp_allocator)

	// 3. Plugins (`haati/packages/*` + `plugins/*`)
	pkgs_dir, _ := filepath.join({eng_r, "haati", "packages"}, context.temp_allocator)
	_collect_odin_packages_recursive(pkgs_dir, "haati:packages", "Plugins", "haati/packages", .Plugin, 3, &tasks, &seen_dirs, context.temp_allocator)
	plug_dir, _ := filepath.join({eng_r, "plugins"}, context.temp_allocator)
	_collect_odin_packages_recursive(plug_dir, "plugins", "Plugins", "plugins", .Plugin, 3, &tasks, &seen_dirs, context.temp_allocator)

	// 4. Active user project `.odin` scripts
	if proj_r != "" {
		scripts_dir, _ := filepath.join({proj_r, "assets"}, context.temp_allocator)
		_collect_odin_packages_recursive(scripts_dir, "", "Project", "assets", .Project, 4, &tasks, &seen_dirs, context.temp_allocator)
	}

	fp := proc_catalog_compute_tasks_fingerprint(tasks[:], eng_r, proj_r, odin_r)
	cache_path, _ := filepath.join({eng_r, "builds", "proc_catalog.bin"}, context.temp_allocator)

	new_bank := new(_Catalog_Bank, def_alloc)
	mem.dynamic_arena_init(&new_bank.arena, def_alloc, def_alloc)
	ba := mem.dynamic_arena_allocator(&new_bank.arena)
	new_bank.odin_root_used = _clone_cat_str(odin_r, ba)

	if cached_entries, cached_pkgs, hit := proc_catalog_load_binary_cache(cache_path, fp, ba); hit {
		new_bank.entries = cached_entries
		new_bank.packages = cached_pkgs
	} else {
		arenas  := make([]mem.Dynamic_Arena, len(tasks), def_alloc)
		buckets := make([][dynamic]Proc_Catalog_Entry, len(tasks), def_alloc)
		for i in 0 ..< len(tasks) {
			mem.dynamic_arena_init(&arenas[i], def_alloc, def_alloc)
			buckets[i] = make([dynamic]Proc_Catalog_Entry, 0, 16, mem.dynamic_arena_allocator(&arenas[i]))
		}
		defer {
			for i in 0 ..< len(tasks) {
				mem.dynamic_arena_destroy(&arenas[i])
			}
			delete(arenas, def_alloc)
			delete(buckets, def_alloc)
		}

		if len(tasks) > 0 && !intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
			ctx := _Index_Chunk_Ctx{
				tasks   = tasks[:],
				buckets = buckets,
				arenas  = arenas,
			}
			core.job_parallel_for(len(tasks), 1, _index_worker_range, &ctx, lane = .Background)
		}
		if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
			_destroy_bank(new_bank)
			return
		}

		total_cap := len(BP_STATIC_HOT_API_CATALOG)
		for b in buckets do total_cap += len(b)

		merged := make([dynamic]Proc_Catalog_Entry, 0, total_cap, ba)
		seen_keys := make(map[string]bool, total_cap, context.temp_allocator)

		// Static `hot_api` first (authoritative signatures + enum defaults)
		static_tmp := _make_bank_from_static(0)
		defer _destroy_bank(static_tmp)
		for st_e in static_tmp.entries {
			key := fmt.tprintf("%s.%s", st_e.import_path, st_e.name)
			seen_keys[key] = true
			append(&merged, _clone_cat_entry(st_e, ba))
		}

		for b in buckets {
			for e in b {
				key := fmt.tprintf("%s.%s", e.import_path, e.name)
				if seen_keys[key] do continue
				seen_keys[key] = true
				append(&merged, _clone_cat_entry(e, ba))
			}
		}

		// Build deduplicated package registry
		pkgs := make([dynamic]Proc_Catalog_Package_Info, 0, len(tasks) + 2, ba)
		seen_pkgs := make(map[string]bool, len(tasks) + 2, context.temp_allocator)
		append(&pkgs, Proc_Catalog_Package_Info{
			import_path = _clone_cat_str("haati:engine/hot_api", ba),
			alias       = _clone_cat_str("hot", ba),
			source      = .Hot_API,
		})
		seen_pkgs["haati:engine/hot_api"] = true
		for t in tasks {
			if t.import_path == "" || seen_pkgs[t.import_path] do continue
			seen_pkgs[t.import_path] = true
			append(&pkgs, Proc_Catalog_Package_Info{
				import_path = _clone_cat_str(t.import_path, ba),
				alias       = _clone_cat_str(t.import_alias, ba),
				dir_path    = _clone_cat_str(t.dir_path, ba),
				source      = t.source,
			})
		}
		slice.sort_by(pkgs[:], proc(a, b: Proc_Catalog_Package_Info) -> bool {
			return a.import_path < b.import_path
		})

		slice.sort_by(merged[:], proc(a, b: Proc_Catalog_Entry) -> bool {
			if a.source != b.source do return u8(a.source) < u8(b.source)
			if a.import_alias != b.import_alias do return a.import_alias < b.import_alias
			return a.name < b.name
		})
		new_bank.entries = merged[:]
		new_bank.packages = pkgs[:]
		_ = proc_catalog_save_binary_cache(cache_path, fp, new_bank.entries, new_bank.packages)
	}

	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		_destroy_bank(new_bank)
		return
	}

	sync.rw_mutex_lock(&_cat.mu)
	old_bank := _cat.bank
	_cat.gen_counter += 1
	new_bank.gen = _cat.gen_counter
	_cat.bank = new_bank
	sync.rw_mutex_unlock(&_cat.mu)

	if old_bank != nil do _destroy_bank(old_bank)

	// Trigger re-evaluation if a query is already open in Blueprint Studio
	sync.mutex_lock(&_cat.search_mu)
	last_q := strings.clone(_cat.published.query, context.temp_allocator)
	last_f := _cat.published.filter
	last_f.custom_type = strings.clone(_cat.published.filter_ct, context.temp_allocator)
	last_max := _cat.published.max_results
	sync.mutex_unlock(&_cat.search_mu)
	if last_q != "" || last_f.has_pin_filter || last_f.source_mask != {} {
		_ = proc_catalog_search_request(last_q, last_f, last_max > 0 ? last_max : 64)
	}
}

proc_catalog_refresh_async :: proc(project_root_override: string = "") {
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	sync.rw_mutex_lock(&_cat.mu)
	if !_cat.initialized {
		_cat.initialized = true
		_cat.gen_counter += 1
		_cat.bank = _make_bank_from_static(_cat.gen_counter)
	}
	if project_root_override != "" {
		if _cat.project_override != "" do delete(_cat.project_override, runtime.default_allocator())
		_cat.project_override = strings.clone(project_root_override, runtime.default_allocator())
	}
	eff_proj := _cat.project_override
	_cat.indexing = true
	sync.rw_mutex_unlock(&_cat.mu)

	args := new(_Refresh_Job_Args, runtime.default_allocator())
	args.project_root = eff_proj != "" ? strings.clone(eff_proj, runtime.default_allocator()) : ""
	core.job_dispatch(_run_refresh_job, args, &_cat.index_fence, lane = .Background)
}

@(private = "file")
_cat_entry_compat_pin :: proc(e: ^Proc_Catalog_Entry, f: Proc_Catalog_Search_Filter) -> int {
	if !f.has_pin_filter do return -1
	if f.pin_type == .Exec {
		if e.is_pure do return -1
		return 0
	}
	drag_pin := VG_Pin_Def{
		pin_type         = f.pin_type,
		is_array         = f.is_array,
		custom_type_name = f.custom_type,
	}
	if f.drag_from_out {
		base_in := e.is_pure ? 0 : 1
		for p, pi in e.params {
			cand_p := VG_Pin_Def{
				pin_type         = p.pin_type,
				is_array         = p.container != .Single,
				container_kind   = p.container,
				pass_mode        = p.pass_mode,
				custom_type_name = p.custom_type,
			}
			if ok, _ := vg_can_connect_pins(drag_pin, cand_p); ok || vg_are_types_autocastable(drag_pin, cand_p) {
				return base_in + pi
			}
		}
	} else {
		base_out := e.is_pure ? 0 : 1
		for r, ri in e.results {
			cand_p := VG_Pin_Def{
				pin_type         = r.pin_type,
				is_array         = r.container != .Single,
				container_kind   = r.container,
				pass_mode        = r.pass_mode,
				custom_type_name = r.custom_type,
			}
			if ok, _ := vg_can_connect_pins(cand_p, drag_pin); ok || vg_are_types_autocastable(cand_p, drag_pin) {
				return base_out + ri
			}
		}
	}
	return -1
}

@(private = "file")
_filters_match :: proc(a: Proc_Catalog_Search_Filter, act: string, b: Proc_Catalog_Search_Filter) -> bool {
	return a.source_mask == b.source_mask &&
	       a.has_pin_filter == b.has_pin_filter &&
	       a.drag_from_out == b.drag_from_out &&
	       a.pin_type == b.pin_type &&
	       a.is_array == b.is_array &&
	       a.include_types_and_consts == b.include_types_and_consts &&
	       act == b.custom_type
}

@(private = "file")
_Search_Job_Args :: struct {
	seq:         u64,
	query:       string,
	filter:      Proc_Catalog_Search_Filter,
	filter_ct:   string,
	max_results: int,
}

@(private = "file")
_run_search_job :: proc(user_data: rawptr) {
	args := (^_Search_Job_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			if args.query != ""     do delete(args.query, def_alloc)
			if args.filter_ct != "" do delete(args.filter_ct, def_alloc)
			free(args, def_alloc)
		}
		intrinsics.atomic_add_explicit(&_cat.active_searches, -1, .Acq_Rel)
	}
	if args == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return

	// Bail immediately if user already typed a newer query
	if intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq do return

	f := args.filter
	f.custom_type = args.filter_ct
	pq := prepare_search_query(args.query, context.temp_allocator)
	max_out := clamp(args.max_results > 0 ? args.max_results : 64, 1, 512)

	// Read active bank under shared lock and score entries
	sync.rw_mutex_shared_lock(&_cat.mu)
	bank := _cat.bank
	if bank == nil {
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return
	}

	// Check if we can incrementally narrow the previously published candidate list
	narrow_idx: []int = nil
	sync.mutex_lock(&_cat.search_mu)
	can_narrow := _cat.published.catalog_gen == bank.gen &&
	              len(_cat.published.all_matches) > 0 &&
	              _filters_match(_cat.published.filter, _cat.published.filter_ct, f) &&
	              can_narrow_search_query(_cat.published.query, args.query)
	if can_narrow {
		narrow_idx = make([]int, len(_cat.published.all_matches), context.temp_allocator)
		copy(narrow_idx, _cat.published.all_matches)
	}
	sync.mutex_unlock(&_cat.search_mu)

	_Cand :: struct {
		idx:    int,
		score:  int,
		compat: int,
	}
	cands := make([dynamic]_Cand, 0, min(len(bank.entries), 256), context.temp_allocator)
	aborted := false

	eval_entry :: proc(bank: ^_Catalog_Bank, i: int, f: Proc_Catalog_Search_Filter, pq: ^Prepared_Search_Query, cands: ^[dynamic]_Cand) {
		e := &bank.entries[i]
		if !f.include_types_and_consts && e.kind != .Procedure && e.kind != .Proc_Group do return
		if f.source_mask != {} && !(e.source in f.source_mask) do return
		compat := -1
		if f.has_pin_filter {
			compat = _cat_entry_compat_pin(e, f)
			if compat < 0 do return
		}
		sc := 100
		if pq.term_count > 0 {
			sc = search_rank_fields(pq, false, e.name, e.import_alias, e.category, e.sig, e.doc)
			if sc == 0 do return
		}
		// Boost Hot API slightly on equal score so `hot.*` surfaces first
		if e.source == .Hot_API do sc += 5
		else if e.source == .Project do sc += 8
		append(cands, _Cand{idx = i, score = sc, compat = compat})
	}

	if narrow_idx != nil {
		for ci, step in narrow_idx {
			if (step & 63) == 63 && intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq {
				aborted = true
				break
			}
			if ci >= 0 && ci < len(bank.entries) {
				eval_entry(bank, ci, f, &pq, &cands)
			}
		}
	} else {
		for i in 0 ..< len(bank.entries) {
			if (i & 63) == 63 && intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq {
				aborted = true
				break
			}
			eval_entry(bank, i, f, &pq, &cands)
		}
	}

	if aborted || intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq {
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return
	}

	slice.sort_by(cands[:], proc(a, b: _Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.idx < b.idx
	})

	keep_n := min(len(cands), max_out)
	hits_buf := make([]Proc_Catalog_View_Hit, keep_n, def_alloc)
	for hi in 0 ..< keep_n {
		c := cands[hi]
		hits_buf[hi] = Proc_Catalog_View_Hit{
			entry      = _clone_cat_entry(bank.entries[c.idx], def_alloc),
			score      = c.score,
			compat_pin = c.compat,
		}
	}
	all_idx_buf: []int = nil
	if len(cands) <= 1024 {
		all_idx_buf = make([]int, len(cands), def_alloc)
		for c, ci in cands do all_idx_buf[ci] = c.idx
	}
	bank_gen := bank.gen
	sync.rw_mutex_shared_unlock(&_cat.mu)

	// Publish only if this job is still the latest requested sequence
	sync.mutex_lock(&_cat.search_mu)
	if intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) == args.seq && !intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		_destroy_published_search(&_cat.published)
		_cat.published = _Published_Search{
			query       = _clone_cat_str(args.query, def_alloc),
			filter      = args.filter,
			filter_ct   = _clone_cat_str(args.filter_ct, def_alloc),
			catalog_gen = bank_gen,
			search_seq  = args.seq,
			max_results = max_out,
			hits        = hits_buf,
			all_matches = all_idx_buf,
		}
		sync.mutex_unlock(&_cat.search_mu)
		return
	}
	sync.mutex_unlock(&_cat.search_mu)

	for &h in hits_buf do proc_catalog_destroy_entry(&h.entry, def_alloc)
	if hits_buf != nil    do delete(hits_buf, def_alloc)
	if all_idx_buf != nil do delete(all_idx_buf, def_alloc)
}

// Non-blocking async search trigger. Safe to call every keystroke from UI.
proc_catalog_search_request :: proc(
	query:       string,
	filter:      Proc_Catalog_Search_Filter = {},
	max_results: int = 64,
) -> u64 {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init()
	}
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return 0

	def_alloc := runtime.default_allocator()
	seq := intrinsics.atomic_add_explicit(&_cat.search_seq, 1, .Acq_Rel) + 1
	intrinsics.atomic_add_explicit(&_cat.active_searches, 1, .Acq_Rel)

	args := new(_Search_Job_Args, def_alloc)
	args.seq         = seq
	args.query       = _clone_cat_str(query, def_alloc)
	args.filter      = filter
	args.filter.custom_type = ""
	args.filter_ct   = _clone_cat_str(filter.custom_type, def_alloc)
	args.max_results = max_results > 0 ? max_results : 64
	core.job_dispatch(_run_search_job, args, &_cat.search_fence, lane = .Frame)
	return seq
}

// Non-blocking snapshot of the latest published async search results.
proc_catalog_search_snapshot :: proc(allocator := context.temp_allocator) -> Proc_Catalog_Snapshot_View {
	view: Proc_Catalog_Snapshot_View
	sync.rw_mutex_shared_lock(&_cat.mu)
	view.indexing      = _cat.indexing
	view.total_entries = _cat.bank != nil ? len(_cat.bank.entries) : 0
	view.catalog_gen   = _cat.bank != nil ? _cat.bank.gen : 0
	sync.rw_mutex_shared_unlock(&_cat.mu)

	sync.mutex_lock(&_cat.search_mu)
	view.query      = _clone_cat_str(_cat.published.query, allocator)
	view.search_seq = _cat.published.search_seq
	view.searching  = intrinsics.atomic_load_explicit(&_cat.active_searches, .Acquire) > 0
	if len(_cat.published.hits) > 0 {
		view.hits = make([]Proc_Catalog_View_Hit, len(_cat.published.hits), allocator)
		for h, i in _cat.published.hits {
			view.hits[i] = Proc_Catalog_View_Hit{
				entry      = _clone_cat_entry(h.entry, allocator),
				score      = h.score,
				compat_pin = h.compat_pin,
			}
		}
	}
	sync.mutex_unlock(&_cat.search_mu)
	return view
}

// Deterministic synchronous search helper (used by unit/adversarial tests or direct lookups).
proc_catalog_search_sync :: proc(
	query:       string,
	filter:      Proc_Catalog_Search_Filter = {},
	max_results: int = 64,
	allocator := context.temp_allocator,
) -> Proc_Catalog_Snapshot_View {
	_ = proc_catalog_search_request(query, filter, max_results)
	core.job_wait(&_cat.search_fence, assist_bg = false)
	return proc_catalog_search_snapshot(allocator)
}

proc_catalog_find_entry :: proc(
	import_path: string,
	proc_name:   string,
	allocator := context.temp_allocator,
) -> (entry: Proc_Catalog_Entry, ok: bool) {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil do return {}, false
	// Pass 1: exact import_path or import_alias match (prefer callable entries)
	for e in _cat.bank.entries {
		if e.name == proc_name && (import_path == "" || e.import_path == import_path || e.import_alias == import_path) {
			return _clone_cat_entry(e, allocator), true
		}
	}
	return {}, false
}

// Returns snapshot of all dynamically discovered Odin/Engine/Plugin packages.
proc_catalog_list_packages :: proc(allocator := context.temp_allocator) -> []Proc_Catalog_Package_Info {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil || len(_cat.bank.packages) == 0 do return nil
	out := make([]Proc_Catalog_Package_Info, len(_cat.bank.packages), allocator)
	for pk, i in _cat.bank.packages {
		out[i] = Proc_Catalog_Package_Info{
			import_path = _clone_cat_str(pk.import_path, allocator),
			alias       = _clone_cat_str(pk.alias, allocator),
			dir_path    = _clone_cat_str(pk.dir_path, allocator),
			source      = pk.source,
		}
	}
	return out
}

// Returns all indexed symbols belonging to `import_path_or_alias` (`"core:os"`, `"os"`, `"haati:engine/hot_api"`, `"hot"`, etc.).
proc_catalog_entries_for_package :: proc(
	import_path_or_alias: string,
	allocator := context.temp_allocator,
) -> []Proc_Catalog_Entry {
	if import_path_or_alias == "" do return nil
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil do return nil

	out := make([dynamic]Proc_Catalog_Entry, 0, 32, allocator)
	is_imp_spec := strings.contains_rune(import_path_or_alias, ':')
	for e in _cat.bank.entries {
		match := is_imp_spec ? (e.import_path == import_path_or_alias) : (e.import_alias == import_path_or_alias || e.package_name == import_path_or_alias)
		if match {
			append(&out, _clone_cat_entry(e, allocator))
		}
	}
	return out[:]
}

// Looks up fields/variants of an indexed Struct or Enum type across stdlib/engine/plugin/project symbols.
proc_catalog_find_type_fields :: proc(
	type_name:          string,
	pkg_import_or_alias: string = "",
	allocator := context.temp_allocator,
) -> []Proc_Catalog_Param {
	if type_name == "" do return nil
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil do return nil

	for e in _cat.bank.entries {
		if e.name != type_name do continue
		if e.kind != .Struct && e.kind != .Enum do continue
		if pkg_import_or_alias != "" && e.import_path != pkg_import_or_alias && e.import_alias != pkg_import_or_alias {
			continue
		}
		out := make([]Proc_Catalog_Param, len(e.params), allocator)
		for p, i in e.params {
			out[i] = _clone_cat_param(p, allocator)
		}
		return out
	}
	return nil
}

proc_catalog_stats :: proc() -> (total_entries: int, total_packages: int, indexing: bool, gen: u64) {
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank != nil {
		total_entries  = len(_cat.bank.entries)
		total_packages = len(_cat.bank.packages)
		gen            = _cat.bank.gen
	}
	indexing = _cat.indexing
	return
}

// Spawns a configured universal `.Call_Proc` node from a catalog entry.
vg_add_call_proc_node :: proc(g: ^Visual_Graph, entry: Proc_Catalog_Entry, pos: [2]f32) -> int {
	if g == nil do return 0
	g.next_uid += 1
	uid := g.next_uid
	display_title := entry.import_alias != "" \
		? fmt.tprintf("%s.%s", entry.import_alias, entry.name) \
		: entry.name

	n := VG_Node{
		uid               = uid,
		kind              = .Call_Proc,
		pos               = pos,
		enabled           = true,
		is_pure           = entry.is_pure,
		title             = strings.clone(display_title),
		hot_proc_target   = strings.clone(entry.name),
		call_import_alias = entry.import_alias != "" ? strings.clone(entry.import_alias) : "",
		call_import_path  = entry.import_path != "" ? strings.clone(entry.import_path) : "",
		input_priority    = 10,
		debug_key_code    = i32(10),
	}

	if !entry.is_pure {
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
	}

	for pr in entry.params {
		append(&n.inputs, VG_Pin_Def{
			name             = strings.clone(pr.name),
			pin_type         = pr.pin_type,
			pass_mode        = pr.pass_mode,
			container_kind   = pr.container,
			is_array         = pr.container != .Single,
			custom_type_name = pr.custom_type != "" ? strings.clone(pr.custom_type) : "",
			enum_variants    = pr.enum_variants != "" ? strings.clone(pr.enum_variants) : "",
			default_bool     = pr.default_bool,
			default_int      = pr.default_int,
			default_i64      = i64(pr.default_int),
			default_u64      = pr.default_u64,
			default_f32      = pr.default_f32,
			default_f64      = f64(pr.default_f32),
			default_vec3     = pr.default_vec3,
			default_vec4     = pr.default_vec4,
			default_str      = pr.default_str != "" ? strings.clone(pr.default_str) : "",
		})
	}
	for rr in entry.results {
		append(&n.outputs, VG_Pin_Def{
			name             = strings.clone(rr.name),
			pin_type         = rr.pin_type,
			pass_mode        = rr.pass_mode,
			container_kind   = rr.container,
			is_array         = rr.container != .Single,
			custom_type_name = rr.custom_type != "" ? strings.clone(rr.custom_type) : "",
			enum_variants    = rr.enum_variants != "" ? strings.clone(rr.enum_variants) : "",
		})
	}

	append(&g.nodes, n)
	return uid
}
