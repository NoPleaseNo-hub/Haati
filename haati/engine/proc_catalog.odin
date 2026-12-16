package engine

// Core Odin Proc Catalog types, state banks, static hot_api seeding, lifecycle, project manifest/pinning & Blueprint node helpers.

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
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

Proc_Catalog_Bucket :: enum u8 {
	Haati   = 0, // Hot_API + Engine + Plugin
	Odin    = 1, // Stdlib (base / core / vendor)
	Project = 2, // Active user project scripts
}

PROC_CATALOG_BUCKET_COUNT :: 3

proc_catalog_source_bucket :: #force_inline proc(src: Proc_Catalog_Source) -> Proc_Catalog_Bucket {
	switch src {
	case .Hot_API, .Engine, .Plugin: return .Haati
	case .Stdlib:                    return .Odin
	case .Project:                   return .Project
	}
	return .Haati
}

Proc_Catalog_Entry_Kind :: enum u8 {
	Procedure  = 0,
	Proc_Group = 1,
	Struct     = 2,
	Enum       = 3,
	Const      = 4,
	Type_Alias = 5,
}

// Visual-graph node compatibility classification (NEVER hides procedures — even
// polymorphic/varargs procs stay indexed and searchable for Text IDE & Inline Odin Nodes!).
Proc_Catalog_Graph_Compat :: enum u8 {
	Full_Node           = 0, // Directly callable as typed `.Call_Proc` node
	Default_Args_Folded = 1, // Callable as `.Call_Proc` with allocator/loc defaults folded
	Text_Inline_Only    = 2, // Polymorphic `$T`, proc-pointer param, or `..any` varargs -> inline Odin node / Text IDE
}

Proc_Catalog_Package_Info :: struct {
	import_path:      string,
	package_name:     string, // True AST-parsed `package <name>` inside the directory
	alias:            string, // Canonical default import alias
	dir_path:         string,
	concept_tags:     string, // Plain-English discovery concepts (e.g. "memory zero copy alloc")
	source:           Proc_Catalog_Source,
	is_pinned:        bool,
	is_library:       bool,
	is_deprioritized: bool,
}

// Per-project import & library manifest persisted in `<Project>/ProjectSettings/imports.json`.
// Controls default priority ranking and reusable procedure library roots while NEVER hiding any package.
Project_Import_Manifest :: struct {
	library_roots:          [dynamic]string `json:"library_roots"`,
	pinned_packages:        [dynamic]string `json:"pinned_packages"`,
	deprioritized_packages: [dynamic]string `json:"deprioritized_packages"`,
}

Proc_Catalog_Package_Group :: struct {
	import_path:      string,
	package_name:     string,
	alias:            string,
	dir_path:         string,
	concept_tags:     string,
	source:           Proc_Catalog_Source,
	bucket:           Proc_Catalog_Bucket,
	is_pinned:        bool,
	is_library:       bool,
	is_deprioritized: bool,
	total_in_pkg:     int,
	hits:             []Proc_Catalog_View_Hit,
}

Proc_Catalog_Grouped_View :: struct {
	buckets:        [PROC_CATALOG_BUCKET_COUNT][]Proc_Catalog_Package_Group,
	total_matches:  int,
	total_packages: int,
	query:          string,
	indexing:       bool,
	searching:      bool,
	catalog_gen:    u64,
	grouped_seq:    u64,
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
	doc:           string,
	sig:           string,
	overload_sigs: []string,
	is_pure:       bool,
	graph_compat: Proc_Catalog_Graph_Compat,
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
	hits:                 []Proc_Catalog_View_Hit,
	bucket_hits:          [PROC_CATALOG_BUCKET_COUNT][]Proc_Catalog_View_Hit,
	bucket_total_matches: [PROC_CATALOG_BUCKET_COUNT]int,
	query:                string,
	search_seq:           u64,
	searching:            bool,
	indexing:             bool,
	total_entries:        int,
	catalog_gen:          u64,
}

@(private = "package")
_Catalog_Bank :: struct {
	arena:             mem.Dynamic_Arena,
	entries:           []Proc_Catalog_Entry,
	eng_entry_count:   int, // Prefix count of non-.Project entries (enables O(1) project-strip on switch)
	bucket_indices:    [PROC_CATALOG_BUCKET_COUNT][]int,
	pkg_entry_indices: map[string][]int, // O(1) `import_path -> entry indices` lookup (allocated in `arena`)
	packages:          []Proc_Catalog_Package_Info,
	odin_root_used:    string,
	project_root:      string,
	gen:               u64,
}

@(private = "package")
_Published_Search :: struct {
	query:                string,
	filter:               Proc_Catalog_Search_Filter,
	filter_ct:            string,
	catalog_gen:          u64,
	search_seq:           u64,
	max_results:          int,
	hits:                 []Proc_Catalog_View_Hit,
	bucket_hits:          [PROC_CATALOG_BUCKET_COUNT][]Proc_Catalog_View_Hit,
	bucket_total_matches: [PROC_CATALOG_BUCKET_COUNT]int,
	bucket_all_matches:   [PROC_CATALOG_BUCKET_COUNT][]int, // per-bucket sorted candidate indices for incremental narrowing
}

@(private = "package")
_Published_Grouped :: struct {
	query:          string,
	filter:         Proc_Catalog_Search_Filter,
	filter_ct:      string,
	max_per_pkg:    int,
	catalog_gen:    u64,
	grouped_seq:    u64,
	project_epoch:  u64,
	total_matches:  int,
	total_packages: int,
	buckets:        [PROC_CATALOG_BUCKET_COUNT][]Proc_Catalog_Package_Group,
}

// Per-widget independent async double-buffered grouped search channel.
// Eliminates cross-panel ping-pong thrashing when Blueprint Studio and Code Studio
// are open simultaneously with different search queries or filters.
// Zero-initialized value is ready to use; call `proc_catalog_grouped_channel_destroy` on teardown.
Proc_Catalog_Grouped_Channel :: struct {
	mu:        sync.Mutex,
	fence:     core.Job_Fence,
	seq:       u64,
	active:    i32,
	published: _Published_Grouped,
}

@(private = "package")
_Proc_Catalog_State :: struct {
	mu:              sync.RW_Mutex,
	initialized:     bool,
	shutting_down:   bool,
	bank:            ^_Catalog_Bank,
	gen_counter:     u64,
	project_epoch:   u64,

	// Per-project import manifest (`ProjectSettings/imports.json`), loaded with active project
	manifest_op_mu:    sync.Mutex, // Serializes read-modify-write pin toggles cleanly
	manifest:          Project_Import_Manifest,
	manifest_proj:     string,
	manifest_loaded:   bool,
	manifest_rev:      u64,

	// Indexing coordination
	index_fence:      core.Job_Fence,
	indexing:         bool,
	active_refreshes: i32,
	refresh_seq:      u64,
	project_override: string,

	// Async flat search coordination
	search_mu:       sync.Mutex,
	search_fence:    core.Job_Fence,
	search_seq:      u64,
	active_searches: i32,
	published:       _Published_Search,

	// Default global async grouped package-tree channel
	// (Per-widget grouped channels own their own Proc_Catalog_Grouped_Channel state.)

	// MRU recency boost (persisted asynchronously via async_io_write_file)
	mru_mu:          sync.Mutex,
	mru_loaded:      bool,
	mru_keys:        [dynamic]string,
}

@(private = "package")
_cat: _Proc_Catalog_State

@(private = "package")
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

@(private = "package")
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
	if len(e.overload_sigs) > 0 {
		out.overload_sigs = make([]string, len(e.overload_sigs), alloc)
		for osig, oi in e.overload_sigs do out.overload_sigs[oi] = _clone_cat_str(osig, alloc)
	} else {
		out.overload_sigs = nil
	}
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

// Public deep-clone helper for `Proc_Catalog_Entry` (O(1) without acquiring catalog locks).
proc_catalog_clone_entry :: proc(e: Proc_Catalog_Entry, allocator := context.temp_allocator) -> Proc_Catalog_Entry {
	return _clone_cat_entry(e, allocator)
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
	if e.overload_sigs != nil {
		for osig in e.overload_sigs do if osig != "" do delete(osig, allocator)
		delete(e.overload_sigs, allocator)
	}
	for &p in e.params  do _destroy_cat_param(&p, allocator)
	for &r in e.results do _destroy_cat_param(&r, allocator)
	if e.params != nil  do delete(e.params, allocator)
	if e.results != nil do delete(e.results, allocator)
	e^ = {}
}

proc_catalog_destroy_snapshot_view :: proc(view: ^Proc_Catalog_Snapshot_View, allocator := context.allocator) {
	if view == nil do return
	for &h in view.hits do proc_catalog_destroy_entry(&h.entry, allocator)
	if view.hits != nil do delete(view.hits, allocator)
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		for &h in view.bucket_hits[b] do proc_catalog_destroy_entry(&h.entry, allocator)
		if view.bucket_hits[b] != nil do delete(view.bucket_hits[b], allocator)
	}
	if view.query != "" do delete(view.query, allocator)
	view^ = {}
}

proc_catalog_destroy_manifest :: proc(m: ^Project_Import_Manifest, allocator := context.allocator) {
	if m == nil do return
	for s in m.library_roots          do if s != "" do delete(s, allocator)
	for s in m.pinned_packages        do if s != "" do delete(s, allocator)
	for s in m.deprioritized_packages do if s != "" do delete(s, allocator)
	if m.library_roots != nil          do delete(m.library_roots)
	if m.pinned_packages != nil        do delete(m.pinned_packages)
	if m.deprioritized_packages != nil do delete(m.deprioritized_packages)
	m^ = {}
}

proc_catalog_destroy_grouped_view :: proc(view: ^Proc_Catalog_Grouped_View, allocator := context.allocator) {
	if view == nil do return
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		for &g in view.buckets[b] {
			if g.import_path != ""  do delete(g.import_path, allocator)
			if g.package_name != "" do delete(g.package_name, allocator)
			if g.alias != ""        do delete(g.alias, allocator)
			if g.dir_path != ""     do delete(g.dir_path, allocator)
			if g.concept_tags != "" do delete(g.concept_tags, allocator)
			for &h in g.hits do proc_catalog_destroy_entry(&h.entry, allocator)
			if g.hits != nil do delete(g.hits, allocator)
		}
		if view.buckets[b] != nil do delete(view.buckets[b], allocator)
	}
	if view.query != "" do delete(view.query, allocator)
	view^ = {}
}

// Plain-English concept tags per well-known package so beginners searching by intent
// ("int to string", "memory zero", "random", "vector distance") find the right package immediately.
proc_catalog_package_concept_tags :: proc(import_path: string) -> string {
	switch import_path {
	case "haati:engine/hot_api":
		return "print log debug text screen input key bind action poll rebind delegate event tag spawn destroy component field rtti time spring damp timer delay async file"
	case "haati:engine/move":
		return "move movement character controller walk run jump coyote buffer friction accel slide slope stair step hover wheel kinematics"
	case "haati:engine/phys":
		return "physics raycast line trace sphere cast capsule cast overlap sdf gravity impulse force torque velocity rigidbody freeze lock axis restraint hit collision trigger"
	case "haati:engine/csg":
		return "csg destruct destruction carve slice stamp mesh impact crater bend dent metal wall fracture damage"
	case "haati:engine/vfx":
		return "vfx particle particles emitter burst fire spark smoke flame fluid water ripple wind attractor surface"
	case "haati:engine/audio":
		return "audio sound sfx cue 2d 3d spatial voice handle play pause stop music bus reverb lowpass"
	case "haati:engine/scene":
		return "scene level map load unload reload additive find entity parent active quit exit fullscreen window resolution"
	case "haati:engine/save":
		return "save load slot checkpoint persist progress binary hsvg profile"
	case "haati:engine/cam":
		return "camera cam fov zoom shake trauma screen world ray unproject project cursor mouse lock unlock"
	case "haati:engine/ui":
		return "ui hud text label color fill bar health progress visible show hide button click pointer focus select"
	case "haati:engine/anim":
		return "animation anim clip state crossfade blend speed ik target foot hand sequencer timeline cutscene"
	case "haati:engine/ai":
		return "ai navmesh path pathfind agent arrival velocity eqs environment query tactical cover"
	case "haati:engine/dbg":
		return "debug draw gizmo wireframe line ray sphere box capsule visualize"
	case "haati:engine":
		return "engine scene transform entity world component asset prefab camera render raycast navmesh savegame"
	case "haati:engine/core":
		return "pool handle job parallel thread bimap guid type lifecycle math srgb"
	case "core:math":
		return "math sin cos tan sqrt abs min max clamp lerp floor ceil round pow exp log pi tau trig angle degree radian"
	case "core:math/linalg":
		return "vector vec2 vec3 vec4 dot cross normalize length distance reflect matrix mat4 quat quaternion slerp transform rotate"
	case "core:math/rand":
		return "random rand rng chance dice shuffle roll seed probability"
	case "core:math/ease":
		return "ease easing tween smoothstep elastic bounce cubic quad sine interpolate"
	case "core:math/noise":
		return "noise perlin simplex fbm procedural terrain"
	case "core:mem":
		return "memory alloc allocate free zero copy set ptr pointer byte buffer arena pool align allocator"
	case "core:strings":
		return "string text split join trim contains replace prefix suffix lower upper builder clone concat"
	case "core:strconv":
		return "convert parse int float bool to_string itoa atoi ftoa parse_int parse_f32 string_to_int int_to_string"
	case "core:fmt":
		return "format print printf sprintf tprintf aprintf println string convert log"
	case "core:slice":
		return "slice array sort reverse find contains filter map copy swap clone binary_search"
	case "core:time":
		return "time timer clock duration tick stopwatch sleep date now elapsed milliseconds seconds"
	case "core:os":
		return "file disk path read write dir directory exists env process"
	case "core:path/filepath":
		return "path filepath join dir base ext extension clean split"
	case "core:encoding/json":
		return "json marshal unmarshal serialize deserialize parse save load config"
	case "core:sync":
		return "mutex lock rwlock atomic semaphore thread sync concurrency"
	}
	if strings.has_prefix(import_path, "project:") {
		return "project library user custom script helper"
	}
	return ""
}

@(private = "file")
_default_project_import_manifest :: proc(alloc: runtime.Allocator) -> Project_Import_Manifest {
	m: Project_Import_Manifest
	m.library_roots = make([dynamic]string, 0, 4, alloc)
	append(&m.library_roots, strings.clone("lib", alloc))

	m.pinned_packages = make([dynamic]string, 0, 12, alloc)
	default_pins := [?]string{
		"haati:engine/hot_api",
		"haati:engine/move",
		"haati:engine/phys",
		"haati:engine/csg",
		"haati:engine/vfx",
		"haati:engine/audio",
		"core:math",
		"core:math/linalg",
		"core:fmt",
		"core:strings",
		"core:slice",
	}
	for dp in default_pins {
		append(&m.pinned_packages, strings.clone(dp, alloc))
	}
	m.deprioritized_packages = make([dynamic]string, 0, 2, alloc)
	return m
}

@(private = "file")
_clone_manifest :: proc(src: Project_Import_Manifest, alloc: runtime.Allocator) -> Project_Import_Manifest {
	out: Project_Import_Manifest
	out.library_roots          = make([dynamic]string, len(src.library_roots), alloc)
	out.pinned_packages        = make([dynamic]string, len(src.pinned_packages), alloc)
	out.deprioritized_packages = make([dynamic]string, len(src.deprioritized_packages), alloc)
	for s, i in src.library_roots          do out.library_roots[i]          = _clone_cat_str(s, alloc)
	for s, i in src.pinned_packages        do out.pinned_packages[i]        = _clone_cat_str(s, alloc)
	for s, i in src.deprioritized_packages do out.deprioritized_packages[i] = _clone_cat_str(s, alloc)
	return out
}

@(private = "file")
_manifest_file_path :: proc(proj_root: string, alloc: runtime.Allocator) -> string {
	if proj_root == "" do return ""
	p, _ := filepath.join({proj_root, PROJECT_SETTINGS_DIR, "imports.json"}, alloc)
	return p
}

// Loads `<proj_root>/ProjectSettings/imports.json` (or clean defaults if absent).
proc_catalog_load_project_manifest :: proc(proj_root: string, allocator := context.temp_allocator) -> Project_Import_Manifest {
	path := _manifest_file_path(proj_root, context.temp_allocator)
	if path != "" && os.exists(path) {
		if raw, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil && len(raw) > 0 {
			parsed: Project_Import_Manifest
			if json.unmarshal(raw, &parsed, allocator = context.temp_allocator) == nil {
				out := _clone_manifest(parsed, allocator)
				if len(out.library_roots) == 0 {
					append(&out.library_roots, strings.clone("lib", allocator))
				}
				return out
			}
		}
	}
	return _default_project_import_manifest(allocator)
}

@(private = "package")
_manifest_is_project_library :: proc(m: ^Project_Import_Manifest, import_path: string) -> bool {
	if !strings.has_prefix(import_path, "project:") do return false
	sub := import_path[len("project:"):]
	if sub == "" || sub == "." do return false
	if m == nil || len(m.library_roots) == 0 {
		return sub == "lib" || strings.has_prefix(sub, "lib/")
	}
	for lr in m.library_roots {
		norm_lr, _ := strings.replace_all(lr, "\\", "/", context.temp_allocator)
		clean_lr := strings.trim(norm_lr, "/ ")
		if clean_lr == "" do continue
		if sub == clean_lr || strings.has_prefix(sub, fmt.tprintf("%s/", clean_lr)) {
			return true
		}
	}
	return false
}

@(private = "package")
_manifest_is_pinned :: proc(m: ^Project_Import_Manifest, import_path: string) -> bool {
	if import_path == "" do return false
	if _manifest_is_project_library(m, import_path) do return true
	if m == nil do return import_path == "haati:engine/hot_api"
	for pp in m.pinned_packages {
		if pp == import_path do return true
	}
	return false
}

@(private = "package")
_manifest_is_deprioritized :: proc(m: ^Project_Import_Manifest, import_path: string) -> bool {
	if import_path == "" || m == nil do return false
	for dp in m.deprioritized_packages {
		if dp == import_path do return true
	}
	return false
}

@(private = "package")
_destroy_bank :: proc(bank: ^_Catalog_Bank) {
	if bank == nil do return
	mem.dynamic_arena_destroy(&bank.arena)
	free(bank, runtime.default_allocator())
}

@(private = "package")
_destroy_published_search :: proc(ps: ^_Published_Search) {
	def_alloc := runtime.default_allocator()
	if ps.query != ""     do delete(ps.query, def_alloc)
	if ps.filter_ct != "" do delete(ps.filter_ct, def_alloc)
	for &h in ps.hits do proc_catalog_destroy_entry(&h.entry, def_alloc)
	if ps.hits != nil do delete(ps.hits, def_alloc)
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		for &h in ps.bucket_hits[b] do proc_catalog_destroy_entry(&h.entry, def_alloc)
		if ps.bucket_hits[b] != nil        do delete(ps.bucket_hits[b], def_alloc)
		if ps.bucket_all_matches[b] != nil do delete(ps.bucket_all_matches[b], def_alloc)
	}
	ps^ = {}
}

@(private = "package")
_build_bank_bucket_indices :: proc(bank: ^_Catalog_Bank) {
	if bank == nil do return
	a := mem.dynamic_arena_allocator(&bank.arena)
	counts: [PROC_CATALOG_BUCKET_COUNT]int
	pkg_counts := make(map[string]int, max(len(bank.packages), 16), context.temp_allocator)
	for e in bank.entries {
		counts[int(proc_catalog_source_bucket(e.source))] += 1
		if e.import_path != "" {
			pkg_counts[e.import_path] = pkg_counts[e.import_path] + 1
		}
	}
	cursors: [PROC_CATALOG_BUCKET_COUNT]int
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		if counts[b] > 0 {
			bank.bucket_indices[b] = make([]int, counts[b], a)
		} else {
			bank.bucket_indices[b] = nil
		}
	}
	bank.pkg_entry_indices = make(map[string][]int, max(len(pkg_counts), 16), a)
	pkg_cursors := make(map[string]int, max(len(pkg_counts), 16), context.temp_allocator)
	for imp_p, cnt in pkg_counts {
		bank.pkg_entry_indices[imp_p] = make([]int, cnt, a)
		pkg_cursors[imp_p] = 0
	}
	for e, idx in bank.entries {
		bi := int(proc_catalog_source_bucket(e.source))
		bank.bucket_indices[bi][cursors[bi]] = idx
		cursors[bi] += 1
		if e.import_path != "" {
			if sl, ok := bank.pkg_entry_indices[e.import_path]; ok {
				c := pkg_cursors[e.import_path]
				if c < len(sl) {
					sl[c] = idx
					pkg_cursors[e.import_path] = c + 1
				}
			}
		}
	}
}

@(private = "package")
_make_bank_from_static :: proc(gen: u64) -> ^_Catalog_Bank {
	def_alloc := runtime.default_allocator()
	bank := new(_Catalog_Bank, def_alloc)
	mem.dynamic_arena_init(&bank.arena, def_alloc, def_alloc)
	a := mem.dynamic_arena_allocator(&bank.arena)
	bank.gen = gen

	_seed_static_overloads :: proc(name: string, a: runtime.Allocator) -> (sig_override: string, overloads: []string) {
		_mk :: proc(items: []string, a: runtime.Allocator) -> []string {
			out := make([]string, len(items), a)
			for s, i in items do out[i] = _clone_cat_str(s, a)
			return out
		}
		switch name {
		case "bind_input":
			ovs := [?]string{
				"hot.bind_input(self: Hot_Entity, action_name: string, target_proc: string, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(action_name: string, target_proc: string, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action_name: string, target_proc: string, mask: bit_set[$E; u32], edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action_name: string, target_proc: string, flag: $E, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action_id: u8, target_proc: string, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action_id: u8, target_proc: string, mask: bit_set[$E; u32], edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action: $A, target_proc: string, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action: $A, target_proc: string, mask: bit_set[$E; u32], edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_input(self: Hot_Entity, action: $A, target_proc: string, flag: $E, edge: Hot_Trigger_Edge = .Pressed, priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "bind_inputs":
			ovs := [?]string{
				"hot.bind_inputs(self: Hot_Entity, descs: []Hot_Input_Desc) -> i32",
				"hot.bind_inputs(descs: []Hot_Input_Desc) -> i32",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "bind_move":
			ovs := [?]string{
				"hot.bind_move(self: Hot_Entity, target_proc: string, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_move(self: Hot_Entity, target_proc: string, mask: bit_set[$E; u32], priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_move(target_proc: string, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "bind_look":
			ovs := [?]string{
				"hot.bind_look(self: Hot_Entity, target_proc: string, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_look(self: Hot_Entity, target_proc: string, mask: bit_set[$E; u32], priority: u8 = 1, passthrough: bool = false) -> Hot_Input_Handle",
				"hot.bind_look(target_proc: string, priority: u8 = 1, mask: u32 = 0, passthrough: bool = false) -> Hot_Input_Handle",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "print":
			ovs := [?]string{
				"hot.print(msg: string, to_screen: bool = true, to_log: bool = true, duration: f32 = 3.0, color: [3]u8 = {51, 219, 255}, key_id: u64 = 0)",
				"hot.print(api: ^Engine_Hot_API, msg: cstring, to_screen: bool = true, to_log: bool = true, duration: f32 = 3.0, color: [3]u8 = {51, 219, 255}, key_id: u64 = 0)",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "printf":
			ovs := [?]string{
				"hot.printf(fmt_str: string, args: ..any)",
				"hot.printf(api: ^Engine_Hot_API, fmt_str: string, args: ..any)",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "print_3d":
			ovs := [?]string{
				"hot.print_3d(msg: string, world_pos: [3]f32, to_screen: bool = true, to_log: bool = true, duration: f32 = 3.0, color: [3]u8 = {255, 235, 89}, font_scale: f32 = 1.0, key_id: u64 = 0)",
				"hot.print_3d(api: ^Engine_Hot_API, msg: cstring, world_pos: [3]f32, to_screen: bool = true, to_log: bool = true, duration: f32 = 3.0, color: [3]u8 = {255, 235, 89}, font_scale: f32 = 1.0, key_id: u64 = 0)",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "bind_action":
			ovs := [?]string{
				"hot.bind_action(self: Hot_Entity, action_name: string, target_proc: string, trigger: Hot_Trigger_Edge = .Pressed, priority: i32 = 10, consume: bool = false) -> u32",
				"hot.bind_action(action_name: string, target_proc: string, trigger: Hot_Trigger_Edge = .Pressed, priority: i32 = 10, consume: bool = false) -> u32",
				"hot.bind_action(api: ^Engine_Hot_API, self: Hot_Entity, action_name: cstring, target_proc: cstring, trigger: Hot_Trigger_Edge = .Pressed, priority: i32 = 10, consume: bool = false) -> u32",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		case "bind_delegate":
			ovs := [?]string{
				"hot.bind_delegate(self: Hot_Entity, delegate_name: string, target_proc: string)",
				"hot.bind_delegate(delegate_name: string, target_proc: string)",
				"hot.bind_delegate(api: ^Engine_Hot_API, self: Hot_Entity, delegate_name: cstring, target_proc: cstring)",
			}
			return _clone_cat_str(ovs[0], a), _mk(ovs[:], a)
		}
		return "", nil
	}

	_FMT_SEED :: struct { name, sig, doc: string }
	fmt_seeds := [?]_FMT_SEED{
		{"print",    "fmt.print(args: ..any, sep: string = \" \", flush: bool = true) -> int", "Formats arguments and writes to stdout (core:fmt)"},
		{"println",  "fmt.println(args: ..any, sep: string = \" \", flush: bool = true) -> int", "Formats arguments with trailing newline and writes to stdout (core:fmt)"},
		{"printf",   "fmt.printf(format: string, args: ..any, flush: bool = true) -> int", "Formats according to format string and writes to stdout (core:fmt)"},
		{"printfln", "fmt.printfln(format: string, args: ..any, flush: bool = true) -> int", "Formats according to format string with trailing newline (core:fmt)"},
		{"tprintf",  "fmt.tprintf(format: string, args: ..any) -> string", "Formats string into context.temp_allocator (core:fmt)"},
		{"aprintf",  "fmt.aprintf(format: string, args: ..any, allocator := context.allocator) -> string", "Formats string into allocator (core:fmt)"},
	}

	n := len(BP_STATIC_HOT_API_CATALOG)
	entries := make([]Proc_Catalog_Entry, n + len(fmt_seeds), a)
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
		sig_ov: string
		ov_sigs: []string
		if st.import_path == "haati:engine/hot_api" {
			sig_ov, ov_sigs = _seed_static_overloads(st.name, a)
		}
		eff_sig := sig_ov != "" ? sig_ov : _clone_cat_str(st.sig, a)
		eff_imp := st.import_path  != "" ? st.import_path  : "haati:engine/hot_api"
		eff_al  := st.import_alias != "" ? st.import_alias : "hot"
		eff_pkg := st.package_name != "" ? st.package_name : "hot_api"
		eff_cat := st.category     != "" ? st.category     : "Hot API"
		entries[i] = Proc_Catalog_Entry{
			name          = _clone_cat_str(st.name, a),
			import_alias  = _clone_cat_str(eff_al, a),
			import_path   = _clone_cat_str(eff_imp, a),
			package_name  = _clone_cat_str(eff_pkg, a),
			category      = _clone_cat_str(eff_cat, a),
			kind          = len(ov_sigs) > 1 ? .Proc_Group : .Procedure,
			source        = .Hot_API,
			rel_file      = _clone_cat_str(st.rel_file, a),
			line          = st.line,
			doc           = _clone_cat_str(st.doc, a),
			sig           = eff_sig,
			overload_sigs = ov_sigs,
			is_pure       = st.is_pure,
			params        = params,
			results       = results,
		}
	}
	for fs, fi in fmt_seeds {
		entries[n + fi] = Proc_Catalog_Entry{
			name         = _clone_cat_str(fs.name, a),
			import_alias = _clone_cat_str("fmt", a),
			import_path  = _clone_cat_str("core:fmt", a),
			package_name = _clone_cat_str("fmt", a),
			category     = _clone_cat_str("Odin Core", a),
			kind         = .Procedure,
			source       = .Stdlib,
			doc          = _clone_cat_str(fs.doc, a),
			sig          = _clone_cat_str(fs.sig, a),
			graph_compat = .Text_Inline_Only,
		}
	}
	bank.entries = entries
	bank.eng_entry_count = len(entries)
	_build_bank_bucket_indices(bank)
	_Static_Seed_Pkg :: struct { imp, pkg, alias: string, pin: bool }
	static_pkgs := [?]_Static_Seed_Pkg{
		{"haati:engine/hot_api", "hot_api", "hot",   true},
		{"haati:engine/move",    "move",    "move",  true},
		{"haati:engine/phys",    "phys",    "phys",  true},
		{"haati:engine/csg",     "csg",     "csg",   true},
		{"haati:engine/vfx",     "vfx",     "vfx",   true},
		{"haati:engine/audio",   "audio",   "audio", true},
		{"haati:engine/scene",   "scene",   "scene", false},
		{"haati:engine/save",    "save",    "save",  false},
		{"haati:engine/cam",     "cam",     "cam",   false},
		{"haati:engine/ui",      "ui",      "ui",    false},
		{"haati:engine/anim",    "anim",    "anim",  false},
		{"haati:engine/ai",      "ai",      "ai",    false},
		{"haati:engine/dbg",     "dbg",     "dbg",   false},
	}
	pkgs := make([]Proc_Catalog_Package_Info, len(static_pkgs) + 1, a)
	for sp, pi in static_pkgs {
		pkgs[pi] = Proc_Catalog_Package_Info{
			import_path  = _clone_cat_str(sp.imp, a),
			package_name = _clone_cat_str(sp.pkg, a),
			alias        = _clone_cat_str(sp.alias, a),
			concept_tags = _clone_cat_str(proc_catalog_package_concept_tags(sp.imp), a),
			source       = .Hot_API,
			is_pinned    = sp.pin,
		}
	}
	pkgs[len(static_pkgs)] = Proc_Catalog_Package_Info{
		import_path  = _clone_cat_str("core:fmt", a),
		package_name = _clone_cat_str("fmt", a),
		alias        = _clone_cat_str("fmt", a),
		concept_tags = _clone_cat_str(proc_catalog_package_concept_tags("core:fmt"), a),
		source       = .Stdlib,
		is_pinned    = false,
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

@(private = "package")
_destroy_published_grouped :: proc(pg: ^_Published_Grouped) {
	def_alloc := runtime.default_allocator()
	if pg.query != ""     do delete(pg.query, def_alloc)
	if pg.filter_ct != "" do delete(pg.filter_ct, def_alloc)
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		for &g in pg.buckets[b] {
			if g.import_path != ""  do delete(g.import_path, def_alloc)
			if g.package_name != "" do delete(g.package_name, def_alloc)
			if g.alias != ""        do delete(g.alias, def_alloc)
			if g.dir_path != ""     do delete(g.dir_path, def_alloc)
			if g.concept_tags != "" do delete(g.concept_tags, def_alloc)
			for &h in g.hits do proc_catalog_destroy_entry(&h.entry, def_alloc)
			if g.hits != nil do delete(g.hits, def_alloc)
		}
		if pg.buckets[b] != nil do delete(pg.buckets[b], def_alloc)
	}
	pg^ = {}
}

proc_catalog_wait_idle :: proc() {
	core.job_wait(&_cat.index_fence, assist_bg = true)
	core.job_wait(&_cat.search_fence, assist_bg = false)
}

proc_catalog_shutdown :: proc() {
	intrinsics.atomic_store_explicit(&_cat.shutting_down, true, .Release)
	intrinsics.atomic_add_explicit(&_cat.refresh_seq, 1, .Acq_Rel)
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
	proc_catalog_destroy_manifest(&_cat.manifest, runtime.default_allocator())
	if _cat.manifest_proj != "" {
		delete(_cat.manifest_proj, runtime.default_allocator())
		_cat.manifest_proj = ""
	}
	_cat.manifest_loaded = false
	_cat.indexing = false
	_cat.initialized = false
	sync.rw_mutex_unlock(&_cat.mu)

	sync.mutex_lock(&_cat.search_mu)
	_destroy_published_search(&_cat.published)
	sync.mutex_unlock(&_cat.search_mu)

	sync.mutex_lock(&_cat.mru_mu)
	for s in _cat.mru_keys {
		if s != "" do delete(s, runtime.default_allocator())
	}
	if _cat.mru_keys != nil {
		delete(_cat.mru_keys)
		_cat.mru_keys = nil
	}
	_cat.mru_loaded = false
	sync.mutex_unlock(&_cat.mru_mu)

	// Allow clean re-initialization / refresh after shutdown (important for tests & lifecycle restarts)
	intrinsics.atomic_store_explicit(&_cat.shutting_down, false, .Release)
}
@(private = "package")
_apply_manifest_to_packages :: proc(pkgs: []Proc_Catalog_Package_Info, m: ^Project_Import_Manifest) {
	for &pk in pkgs {
		pk.is_library       = _manifest_is_project_library(m, pk.import_path)
		pk.is_pinned        = _manifest_is_pinned(m, pk.import_path)
		pk.is_deprioritized = _manifest_is_deprioritized(m, pk.import_path)
	}
}

@(private = "package")
_find_pkg_info_sorted :: proc(pkgs: []Proc_Catalog_Package_Info, import_path: string) -> ^Proc_Catalog_Package_Info {
	if import_path == "" || len(pkgs) == 0 do return nil
	lo, hi := 0, len(pkgs) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		p := pkgs[mid].import_path
		if p == import_path do return &pkgs[mid]
		if p < import_path {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return nil
}
// Returns snapshot of all dynamically discovered Odin/Engine/Plugin/Project packages.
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
			import_path      = _clone_cat_str(pk.import_path, allocator),
			package_name     = _clone_cat_str(pk.package_name, allocator),
			alias            = _clone_cat_str(pk.alias, allocator),
			dir_path         = _clone_cat_str(pk.dir_path, allocator),
			concept_tags     = _clone_cat_str(pk.concept_tags, allocator),
			source           = pk.source,
			is_pinned        = pk.is_pinned,
			is_library       = pk.is_library,
			is_deprioritized = pk.is_deprioritized,
		}
	}
	return out
}

// Returns a copy of the active project's import & library manifest (`ProjectSettings/imports.json`).
proc_catalog_get_project_manifest :: proc(allocator := context.temp_allocator) -> Project_Import_Manifest {
	sync.rw_mutex_shared_lock(&_cat.mu)
	if _cat.manifest_loaded {
		out := _clone_manifest(_cat.manifest, allocator)
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return out
	}
	proj_r := _cat.project_override != "" ? _cat.project_override : active_project_root()
	proj_copy := strings.clone(proj_r, context.temp_allocator)
	sync.rw_mutex_shared_unlock(&_cat.mu)
	return proc_catalog_load_project_manifest(proj_copy, allocator)
}

// Persists `m` to `<Project>/ProjectSettings/imports.json` (non-blocking via `async_io_write_file`
// by default, or atomic synchronous write when `persist_sync = true`) and updates live catalog flags immediately.
proc_catalog_save_project_manifest :: proc(m: Project_Import_Manifest, proj_root_override := "", persist_sync := false) -> bool {
	def_alloc := runtime.default_allocator()
	sync.rw_mutex_shared_lock(&_cat.mu)
	active_eff := _cat.project_override != "" ? _cat.project_override : active_project_root()
	eff_proj := proj_root_override != "" ? proj_root_override : active_eff
	proj_copy := strings.clone(eff_proj, context.temp_allocator)
	active_copy := strings.clone(active_eff, context.temp_allocator)
	sync.rw_mutex_shared_unlock(&_cat.mu)

	ok := true
	if proj_copy != "" {
		path := _manifest_file_path(proj_copy, context.temp_allocator)
		if payload, merr := json.marshal(m, {pretty = true}, context.temp_allocator); merr == nil {
			if persist_sync {
				if dir := filepath.dir(path); dir != "" && dir != "." {
					_ = os.make_directory_all(dir)
				}
				ok = os.write_entire_file(path, payload) == nil
			} else {
				ok = async_io_write_file(path, payload, ensure_dir = true, atomic = true)
			}
		} else {
			ok = false
		}
	}

	is_active_target := proj_root_override == "" || paths_equal(proj_copy, active_copy)
	if is_active_target {
		cloned := _clone_manifest(m, def_alloc)
		sync.rw_mutex_lock(&_cat.mu)
		proc_catalog_destroy_manifest(&_cat.manifest, def_alloc)
		if _cat.manifest_proj != "" do delete(_cat.manifest_proj, def_alloc)
		_cat.manifest        = cloned
		_cat.manifest_proj   = _clone_cat_str(proj_copy, def_alloc)
		_cat.manifest_loaded = true
		intrinsics.atomic_add_explicit(&_cat.manifest_rev, 1, .Acq_Rel)
		if _cat.bank != nil {
			_apply_manifest_to_packages(_cat.bank.packages, &_cat.manifest)
			_cat.gen_counter += 1
			_cat.bank.gen = _cat.gen_counter
		}
		sync.rw_mutex_unlock(&_cat.mu)
	}
	return ok
}

// Pins or unpins an import path in the active project's manifest (`ProjectSettings/imports.json`).
// Never hides packages — pinning only elevates rank & group order for this project.
proc_catalog_toggle_pin_package :: proc(import_path: string, pinned: bool, proj_root_override := "", persist_sync := false) -> bool {
	if import_path == "" do return false
	sync.mutex_lock(&_cat.manifest_op_mu)
	defer sync.mutex_unlock(&_cat.manifest_op_mu)

	m: Project_Import_Manifest
	read_from_mem := false
	sync.rw_mutex_shared_lock(&_cat.mu)
	if _cat.manifest_loaded {
		if proj_root_override == "" || paths_equal(proj_root_override, _cat.manifest_proj) {
			m = _clone_manifest(_cat.manifest, context.temp_allocator)
			read_from_mem = true
		}
	}
	sync.rw_mutex_shared_unlock(&_cat.mu)

	if !read_from_mem {
		if proj_root_override != "" {
			async_io_flush()
			m = proc_catalog_load_project_manifest(proj_root_override, context.temp_allocator)
		} else {
			m = proc_catalog_get_project_manifest(context.temp_allocator)
		}
	}
	if pinned {
		found := false
		for pp in m.pinned_packages {
			if pp == import_path {
				found = true
				break
			}
		}
		if !found {
			append(&m.pinned_packages, strings.clone(import_path, context.temp_allocator))
		}
		for dp, idx in m.deprioritized_packages {
			if dp == import_path {
				ordered_remove(&m.deprioritized_packages, idx)
				break
			}
		}
	} else {
		for pp, idx in m.pinned_packages {
			if pp == import_path {
				ordered_remove(&m.pinned_packages, idx)
				break
			}
		}
	}
	return proc_catalog_save_project_manifest(m, proj_root_override, persist_sync)
}

proc_catalog_is_package_pinned :: proc(import_path: string) -> bool {
	if import_path == "" do return false
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank != nil {
		if pk := _find_pkg_info_sorted(_cat.bank.packages, import_path); pk != nil {
			return pk.is_pinned
		}
	}
	if _cat.manifest_loaded {
		return _manifest_is_pinned(&_cat.manifest, import_path)
	}
	return import_path == "haati:engine/hot_api"
}

proc_catalog_is_project_library :: proc(import_path: string) -> bool {
	if import_path == "" do return false
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank != nil {
		if pk := _find_pkg_info_sorted(_cat.bank.packages, import_path); pk != nil {
			return pk.is_library
		}
	}
	if _cat.manifest_loaded {
		return _manifest_is_project_library(&_cat.manifest, import_path)
	}
	return _manifest_is_project_library(nil, import_path)
}

// Atomically switches the catalog's active project root, flushes stale per-project search
// snapshots (both flat and grouped) and manifest state so zero symbols leak across projects, and refreshes.
proc_catalog_set_active_project_and_refresh :: proc(proj_root: string, wait_idle := false) {
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	// Cancel any in-flight searches across ALL channels immediately via project_epoch + seq bump
	intrinsics.atomic_add_explicit(&_cat.project_epoch, 1, .Acq_Rel)
	intrinsics.atomic_add_explicit(&_cat.search_seq, 1, .Acq_Rel)
	core.job_wait(&_cat.index_fence, assist_bg = true)
	core.job_wait(&_cat.search_fence, assist_bg = false)

	def_alloc := runtime.default_allocator()
	sync.rw_mutex_lock(&_cat.mu)
	if !_cat.initialized {
		_cat.initialized = true
		_cat.gen_counter += 1
		_cat.bank = _make_bank_from_static(_cat.gen_counter)
	}
	if _cat.project_override != "" {
		delete(_cat.project_override, def_alloc)
		_cat.project_override = ""
	}
	if proj_root != "" {
		_cat.project_override = strings.clone(proj_root, def_alloc)
	}
	proc_catalog_destroy_manifest(&_cat.manifest, def_alloc)
	if _cat.manifest_proj != "" {
		delete(_cat.manifest_proj, def_alloc)
		_cat.manifest_proj = ""
	}
	_cat.manifest_loaded = false
	// Immediately strip outgoing project's entries, packages, and pins from live `_cat.bank`
	// in O(1) so fast `.Frame` grouped jobs or `list_packages()` during an async switch NEVER
	// observe or stamp outgoing Project A symbols under incoming Project B's epoch!
	if _cat.bank != nil {
		keep_e := min(_cat.bank.eng_entry_count, len(_cat.bank.entries))
		_cat.bank.entries = _cat.bank.entries[:keep_e]
		_cat.bank.bucket_indices[int(Proc_Catalog_Bucket.Project)] = nil
		w_pk := 0
		for pk in _cat.bank.packages {
			if pk.source != .Project {
				_cat.bank.packages[w_pk] = pk
				w_pk += 1
			} else if pk.import_path != "" {
				delete_key(&_cat.bank.pkg_entry_indices, pk.import_path)
			}
		}
		_cat.bank.packages = _cat.bank.packages[:w_pk]
		_cat.bank.project_root = ""
		def_m := _default_project_import_manifest(context.temp_allocator)
		_apply_manifest_to_packages(_cat.bank.packages, &def_m)
		_cat.gen_counter += 1
		_cat.bank.gen = _cat.gen_counter
	}
	eff_proj := _cat.project_override
	_cat.indexing = true
	sync.rw_mutex_unlock(&_cat.mu)

	// Flush stale published flat hits so previous project's procs never flash in UI
	sync.mutex_lock(&_cat.search_mu)
	_destroy_published_search(&_cat.published)
	sync.mutex_unlock(&_cat.search_mu)

	seq := intrinsics.atomic_add_explicit(&_cat.refresh_seq, 1, .Acq_Rel) + 1
	intrinsics.atomic_add_explicit(&_cat.active_refreshes, 1, .Acq_Rel)
	args := new(_Refresh_Job_Args, def_alloc)
	args.seq          = seq
	args.project_root = eff_proj != "" ? strings.clone(eff_proj, def_alloc) : ""
	core.job_dispatch(_run_refresh_job, args, &_cat.index_fence, lane = .Background)
	if wait_idle {
		proc_catalog_wait_idle()
	}
}
@(private = "file")
_is_reserved_odin_package_keyword :: proc(ident: string) -> bool {
	switch ident {
	case "package", "import", "foreign", "when", "if", "else", "for", "switch", "in", "not_in",
	     "do", "case", "break", "continue", "fallthrough", "defer", "return", "proc", "struct",
	     "union", "enum", "bit_set", "bit_field", "map", "dynamic", "auto_cast", "cast",
	     "transmute", "distinct", "opaque", "using", "inline", "no_inline", "size_of", "align_of",
	     "offset_of", "type_of", "typeid", "context", "nil", "true", "false", "any", "rawptr",
	     "string", "cstring", "rune", "bool", "b8", "b16", "b32", "b64", "int", "uint", "uintptr",
	     "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f16", "f32", "f64", "main":
		return true
	}
	return false
}

@(private = "file")
_dir_contains_any_odin_file :: proc(dir: string) -> bool {
	if dir == "" || !os.is_dir(dir) do return false
	dh, oerr := os.open(dir)
	if oerr != nil do return false
	defer os.close(dh)
	infos, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return false
	defer os.file_info_slice_delete(infos, context.temp_allocator)
	for fi in infos {
		if fi.type != .Directory && strings.has_suffix(strings.to_lower(fi.name, context.temp_allocator), ".odin") {
			return true
		}
	}
	return false
}

// Scaffolds a clean reusable project library package under `<Project>/<lib_root>/<pkg>/<pkg>.odin`,
// validates against path traversal & Odin keywords, refuses to overwrite or mix with existing packages,
// and kicks off an async Proc_Catalog refresh so both Blueprint Studio and Code Studio see it immediately.
proc_catalog_scaffold_library_package :: proc(
	raw_name:           string,
	proj_root_override: string = "",
	allocator := context.temp_allocator,
) -> (abs_file_path: string, import_path: string, pkg_name: string, err_msg: string, ok: bool) {
	trimmed := strings.trim_space(raw_name)
	if trimmed == "" {
		return "", "", "", strings.clone("Library name cannot be empty.", allocator), false
	}
	if strings.contains_any(trimmed, "/\\:") || strings.contains(trimmed, "..") {
		return "", "", "", strings.clone("Library name cannot contain path separators or '..'.", allocator), false
	}
	// Reject Odin keywords BEFORE `sanitize_odin_package_ident` could silently prefix them (`pkg_import`)!
	trimmed_lo := strings.to_lower(trimmed, context.temp_allocator)
	if _is_reserved_odin_package_keyword(trimmed_lo) {
		return "", "", "", fmt.aprintf("'%s' is a reserved Odin keyword and cannot be used as a library name.", trimmed, allocator = allocator), false
	}

	sanitized := sanitize_odin_package_ident(trimmed, context.temp_allocator, preserve_case = false)
	if sanitized == "" || _is_reserved_odin_package_keyword(sanitized) {
		return "", "", "", fmt.aprintf("'%s' is not a valid Odin library package name.", trimmed, allocator = allocator), false
	}

	sync.rw_mutex_shared_lock(&_cat.mu)
	eff_proj := proj_root_override != "" ? proj_root_override : (_cat.project_override != "" ? _cat.project_override : active_project_root())
	proj_copy := strings.clone(eff_proj, context.temp_allocator)
	sync.rw_mutex_shared_unlock(&_cat.mu)

	if proj_copy == "" || !os.is_dir(proj_copy) {
		return "", "", "", strings.clone("No active Haati project open.", allocator), false
	}

	manifest := proj_root_override != "" \
		? proc_catalog_load_project_manifest(proj_copy, context.temp_allocator) \
		: proc_catalog_get_project_manifest(context.temp_allocator)
	lib_root := "lib"
	if len(manifest.library_roots) > 0 {
		norm_root, _ := strings.replace_all(manifest.library_roots[0], "\\", "/", context.temp_allocator)
		cand := strings.trim(norm_root, "/ ")
		if cand != "" && !strings.contains(cand, "..") {
			lib_root = cand
		}
	}

	pkg_dir, _  := filepath.join({proj_copy, lib_root, sanitized}, context.temp_allocator)
	file_abs, _ := filepath.join({pkg_dir, fmt.tprintf("%s.odin", sanitized)}, context.temp_allocator)
	real_proj := os_resolve_real_path(proj_copy, context.temp_allocator)
	real_pkg  := os_resolve_real_path(pkg_dir, context.temp_allocator)
	real_file := os_resolve_real_path(file_abs, context.temp_allocator)
	if real_proj == "" || real_pkg == "" || real_file == "" ||
	   !os_path_within_dir(real_pkg, real_proj) || !os_path_within_dir(real_file, real_proj) ||
	   path_is_readonly_engine_asset(pkg_dir) || path_is_readonly_engine_asset(file_abs) ||
	   (proj_root_override == "" && (!path_is_writable_in_active_project(pkg_dir) || !path_is_writable_in_active_project(file_abs))) {
		return "", "", "", fmt.aprintf("Refusing to create library outside writable project folder: '%s'.", pkg_dir, allocator = allocator), false
	}
	if os.exists(file_abs) || _dir_contains_any_odin_file(pkg_dir) {
		return "", "", "", fmt.aprintf("Library folder '%s/%s' already contains an Odin package.", lib_root, sanitized, allocator = allocator), false
	}

	if err := os.make_directory_all(pkg_dir); err != nil {
		return "", "", "", fmt.aprintf("Could not create library folder '%s'.", pkg_dir, allocator = allocator), false
	}

	imp_str := fmt.tprintf("project:%s/%s", lib_root, sanitized)
	src := fmt.tprintf(
`package %s

// Reusable project procedure library (%q).
// Public procedures declared here automatically appear in Blueprint Studio
// and Odin Code Studio autocomplete across your entire project.

// Example pure helper — replace or expand with your own game helpers.
scale_value :: proc(value, factor: f32) -> f32 {{
	return value * factor
}}
`, sanitized, imp_str)

	if os.write_entire_file(file_abs, transmute([]u8)src) != nil {
		return "", "", "", fmt.aprintf("Failed to write '%s'.", file_abs, allocator = allocator), false
	}

	// Trigger immediate async refresh so both studios discover the new library package
	proc_catalog_refresh_async(proj_root_override)

	norm_abs, was_alloc := strings.replace_all(file_abs, "\\", "/", allocator)
	if !was_alloc {
		norm_abs = strings.clone(norm_abs, allocator)
	}
	return norm_abs, strings.clone(imp_str, allocator), strings.clone(sanitized, allocator), "", true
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
	if is_imp_spec {
		if idxs, found := _cat.bank.pkg_entry_indices[import_path_or_alias]; found {
			for ci in idxs {
				if ci >= 0 && ci < len(_cat.bank.entries) {
					append(&out, _clone_cat_entry(_cat.bank.entries[ci], allocator))
				}
			}
		}
		return out[:]
	}
	for e in _cat.bank.entries {
		if e.import_alias == import_path_or_alias || e.package_name == import_path_or_alias {
			append(&out, _clone_cat_entry(e, allocator))
		}
	}
	return out[:]
}

// Looks up the full catalog entry (`.Struct` or `.Enum`, including `import_path`, `import_alias`,
// and `params` fields/variants) for a qualified (`"input_manager.Action_Binding"`) or bare (`"Hot_Raycast_Hit"`) type name.
proc_catalog_find_type_info :: proc(
	type_name:           string,
	pkg_import_or_alias: string = "",
	allocator := context.temp_allocator,
) -> (entry: Proc_Catalog_Entry, ok: bool) {
	if type_name == "" do return {}, false
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}

	// Normalize Odin pointer / slice / dynamic-array wrappers and optional `pkg.Type` qualifier.
	clean := strings.trim_space(type_name)
	for {
		if strings.has_prefix(clean, "^") {
			clean = clean[1:]
		} else if strings.has_prefix(clean, "[dynamic]") {
			clean = clean[len("[dynamic]"):]
		} else if strings.has_prefix(clean, "[]") {
			clean = clean[2:]
		} else if strings.has_prefix(clean, "[^]") {
			clean = clean[3:]
		} else {
			break
		}
	}
	pkg_hint := pkg_import_or_alias
	bare := clean
	if dot := strings.last_index_byte(clean, '.'); dot > 0 && dot + 1 < len(clean) {
		if pkg_hint == "" {
			pkg_hint = clean[:dot]
		}
		bare = clean[dot + 1:]
	}
	if bare == "" do return {}, false

	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil do return {}, false

	best_idx := -1
	best_pri := -1
	for e, idx in _cat.bank.entries {
		if e.name != bare do continue
		if e.kind != .Struct && e.kind != .Enum && e.kind != .Type_Alias do continue
		if pkg_hint != "" && e.import_path != pkg_hint && e.import_alias != pkg_hint && e.package_name != pkg_hint {
			continue
		}
		pri := e.kind == .Type_Alias ? 1 : 11
		switch e.source {
		case .Project: pri += 5
		case .Hot_API: pri += 4
		case .Plugin:  pri += 3
		case .Engine:  pri += 2
		case .Stdlib:  pri += 1
		}
		if pri > best_pri {
			best_pri = pri
			best_idx = idx
		}
	}
	if best_idx >= 0 {
		return _clone_cat_entry(_cat.bank.entries[best_idx], allocator), true
	}
	return {}, false
}

// Looks up fields/variants of an indexed Struct or Enum type across stdlib/engine/plugin/project symbols.
proc_catalog_find_type_fields :: proc(
	type_name:          string,
	pkg_import_or_alias: string = "",
	allocator := context.temp_allocator,
) -> []Proc_Catalog_Param {
	ent, ok := proc_catalog_find_type_info(type_name, pkg_import_or_alias, context.temp_allocator)
	if !ok || len(ent.params) == 0 do return nil
	out := make([]Proc_Catalog_Param, len(ent.params), allocator)
	for p, i in ent.params {
		out[i] = _clone_cat_param(p, allocator)
	}
	return out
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

// Formats a rich zero-hardcoding hover tooltip for ANY indexed Odin type (`@(component)` struct,
// POD struct, enum, or type alias) straight from `Proc_Catalog` — returning its real source doc
// comment, `file:line`, and up to 6 key fields (empty string if type is not yet indexed).
proc_catalog_format_type_doc :: proc(type_name: string, allocator := context.temp_allocator) -> string {
	tr := strings.trim_space(type_name)
	if tr == "" do return ""
	ent, ok := proc_catalog_find_type_info(tr, "", context.temp_allocator)
	if !ok do return ""

	sb := strings.builder_make(0, 192, allocator)
	if ent.sig != "" {
		strings.write_string(&sb, ent.sig)
	} else {
		strings.write_string(&sb, ent.name)
	}
	if ent.rel_file != "" {
		fmt.sbprintf(&sb, "\n[%s:%d]", ent.rel_file, ent.line)
	}
	if ent.doc != "" {
		fmt.sbprintf(&sb, "\n\n%s", ent.doc)
	}
	if len(ent.params) > 0 {
		max_f := min(len(ent.params), 6)
		strings.write_string(&sb, "\n\nFields:")
		for fi in 0 ..< max_f {
			fp := ent.params[fi]
			if fp.odin_type != "" {
				fmt.sbprintf(&sb, "\n  %s: %s", fp.name, fp.odin_type)
			} else {
				fmt.sbprintf(&sb, "\n  %s", fp.name)
			}
		}
		if len(ent.params) > max_f {
			fmt.sbprintf(&sb, "\n  ... (+%d more)", len(ent.params) - max_f)
		}
	}
	return strings.to_string(sb)
}

// Hides superseded legacy `hot_api` input wrappers (`bind_action`, `bind_vector`,
// `unbind_action`, `unbind_vector`, `unbind_all`) from Blueprint Studio's Add Node picker
// so users see ONLY the unified V15 hot-input API (`hot.bind_input`, `hot.bind_inputs`,
// `hot.bind_move`, `hot.bind_look`, `hot.swap_input`, `hot.set_input_active`, `hot.unbind_input`,
// `hot.set_input_enabled`, `hot.set_mask`, `hot.set_flag`, `hot.clear_flag`, `hot.get_mask`)
// — while still surfacing a legacy name if the user explicitly types it.
proc_catalog_is_legacy_bp_hidden :: proc(import_path, proc_name, query: string) -> bool {
	if import_path != "haati:engine/hot_api" do return false
	switch proc_name {
	case "bind_action", "bind_vector", "unbind_action", "unbind_vector", "unbind_all":
		lq := strings.to_lower(strings.trim_space(query), context.temp_allocator)
		lq = strings.trim_prefix(lq, "hot.")
		if lq != "" && strings.contains(proc_name, lq) && (strings.contains(lq, "action") || strings.contains(lq, "vector") || strings.contains(lq, "unbind_all")) {
			return false
		}
		return true
	}
	return false
}

// Returns true for low-level native engine/plugin procedures (such as `input_manager.claim_action`,
// `release_*`, or internal `haati:engine` functions taking `rawptr` / compiled callback pointers)
// that are hidden from the Blueprint Node Picker unless "Show Engine Internals" is enabled.
proc_catalog_is_engine_internal_bp :: proc(entry: Proc_Catalog_Entry) -> bool {
	if entry.import_path == "haati:engine/hot_api" || entry.source == .Hot_API || entry.source == .Project {
		return false
	}
	if entry.import_path == "haati:packages/input_manager" || entry.import_alias == "input_manager" {
		if strings.has_prefix(entry.name, "claim_") ||
		   strings.has_prefix(entry.name, "release_") ||
		   strings.has_prefix(entry.name, "rebind_") ||
		   strings.has_prefix(entry.name, "set_ui_overlay_") ||
		   strings.has_prefix(entry.name, "clear_binding_") {
			return true
		}
		for pr in entry.params {
			if pr.pin_type == .Raw_Ptr || strings.contains(pr.custom_type, "Callback") || strings.contains(pr.custom_type, "rawptr") {
				return true
			}
		}
		return false
	}
	if entry.source == .Engine {
		for pr in entry.params {
			if pr.pin_type == .Raw_Ptr || strings.contains(pr.custom_type, "rawptr") {
				return true
			}
		}
		if strings.has_prefix(entry.name, "hot_input_") ||
		   strings.has_prefix(entry.name, "input_actions_") ||
		   strings.has_prefix(entry.name, "visual_script_") ||
		   strings.has_prefix(entry.name, "vg_") ||
		   strings.has_prefix(entry.name, "proc_catalog_") ||
		   strings.has_prefix(entry.name, "wolf_guard_") ||
		   strings.has_prefix(entry.name, "world_sdf_") ||
		   strings.has_prefix(entry.name, "world_brickmap_") {
			return true
		}
	}
	return false
}

// Returns a clear contextual tooltip note explaining the relationship between `hot.*`
// hot-reloadable gameplay input APIs and `input_manager.*` native compiled engine APIs.
proc_catalog_input_api_tooltip_note :: proc(entry: Proc_Catalog_Entry) -> string {
	if entry.import_path == "haati:engine/hot_api" || entry.import_alias == "hot" {
		switch entry.name {
		case "bind_input", "bind_inputs", "bind_move", "bind_look", "swap_input", "set_input_active", "unbind_input", "set_input_enabled", "set_mask", "set_flag", "clear_flag", "get_mask", "action_id":
			return "\n[Hot Input API — Recommended for gameplay & Blueprints: hot-reloadable, backed by core 16-byte Hot_Input_Table & shared 0..63 priority ladder]"
		}
	}
	if entry.import_path == "haati:packages/input_manager" || entry.import_alias == "input_manager" {
		return "\n[Engine Native Input Facade — Compiled Odin plugin API (no hot-reload; uses raw proc callbacks & rawptr owner). Shares the exact same core 16-byte Hot_Input_Table as hot.bind_input — prefer hot.bind_input for hot-reloadable gameplay scripts]"
	}
	return ""
}

// Spawns a configured universal `.Call_Proc` node from a catalog entry — or for
// `.Text_Inline_Only` procedures (polymorphic `$T`, proc pointers, `..any` varargs),
// spawns a pre-wired `.Odin_Function_Node` with the package import & signature starter
// so NOTHING in Odin is ever hidden or broken in Blueprint Studio!
vg_add_call_proc_node :: proc(g: ^Visual_Graph, entry: Proc_Catalog_Entry, pos: [2]f32) -> int {
	if g == nil do return 0
	// Route `hot.bind_inputs` to the first-class Tier-1-executable `.Bind_Input_Batch` node
	// so Blueprint Studio has ONE unified entry in `hot_api` with Make_Array pin-drop & Tier-1 VM support!
	if entry.import_path == "haati:engine/hot_api" && entry.name == "bind_inputs" {
		return vg_add_node(g, .Bind_Input_Batch, pos)
	}
	g.next_uid += 1
	uid := g.next_uid

	if entry.graph_compat == .Text_Inline_Only {
		base_fn := sanitize_odin_package_ident(fmt.tprintf("inline_%s", entry.name), context.temp_allocator, preserve_case = false)
		if base_fn == "" do base_fn = fmt.tprintf("inline_call_%d", uid)
		safe_fn := base_fn
		for suffix := 2; suffix < 1000; suffix += 1 {
			clash := false
			for existing in g.nodes {
				if existing.title == safe_fn {
					clash = true
					break
				}
			}
			if !clash do break
			safe_fn = fmt.tprintf("%s_%d", base_fn, suffix)
		}
		call_lhs := entry.import_alias != "" ? fmt.tprintf("%s.%s", entry.import_alias, entry.name) : entry.name
		starter_body := fmt.tprintf("// %s\n// Polymorphic / varargs Odin call — uncomment and fill in concrete args:\n// %s()\n", entry.sig, call_lhs)

		n := VG_Node{
			uid               = uid,
			kind              = .Odin_Function_Node,
			pos               = pos,
			enabled           = true,
			is_pure           = false,
			title             = strings.clone(safe_fn),
			hot_proc_target   = strings.clone(entry.name),
			call_import_alias = entry.import_alias != "" ? strings.clone(entry.import_alias) : "",
			call_import_path  = entry.import_path != "" ? strings.clone(entry.import_path) : "",
			odin_body         = strings.clone(starter_body),
			doc_comment       = entry.doc != "" ? strings.clone(entry.doc) : strings.clone(entry.sig),
			input_priority    = 10,
			debug_key_code    = i32(10),
		}
		append(&n.inputs,  VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&n.outputs, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
		append(&g.nodes, n)
		return uid
	}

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
		doc_comment       = entry.doc != "" ? strings.clone(entry.doc) : (entry.sig != "" ? strings.clone(entry.sig) : ""),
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
