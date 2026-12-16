package code_studio

// Dynamic Odin import package catalog, Using/Spaces selector & import-line completion helpers.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "haati:engine"
import intel "haati:editor/odin_intel"

// Catalog entry for the interactive `[ + Using / Spaces â–¾ ]` selector in Blueprint Studio & Code Studio!
Using_Space_Spec :: struct {
	id:          string,
	label:       string,
	import_line: string,
	pkg_alias:   string,
	repo_dir:    string, // Empty for `core:*` or `"self"`
	hot_safe:    bool,   // All native packages are available (zero DLL isolation boundary)
	description: string,
}

// Dynamic Using & Package catalog built live from `engine.proc_catalog_list_packages()` (zero hardcoded stdlib/engine proc tables).
get_using_space_catalog :: proc(allocator := context.temp_allocator) -> []Using_Space_Spec {
	out := make([dynamic]Using_Space_Spec, 0, 32, allocator)
	append(&out, Using_Space_Spec{
		id          = strings.clone("self", allocator),
		label       = strings.clone("using self (Blueprint)", allocator),
		import_line = "",
		pkg_alias   = strings.clone("bp", allocator),
		repo_dir    = "",
		hot_safe    = true,
		description = strings.clone("Injects Blueprint State fields directly into unqualified scope", allocator),
	})

	pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	for pk in pkgs {
		if pk.import_path == "" do continue
		if pk.import_path == "haati:engine/hot_api" {
			append(&out, Using_Space_Spec{
				id          = strings.clone("hot", allocator),
				label       = strings.clone("hot (Hot API)", allocator),
				import_line = strings.clone("import hot \"haati:engine/hot_api\"", allocator),
				pkg_alias   = strings.clone("hot", allocator),
				repo_dir    = strings.clone("haati/engine/hot_api", allocator),
				hot_safe    = true,
				description = strings.clone("Package haati:engine/hot_api", allocator),
			})
			continue
		}
		is_core := strings.has_prefix(pk.import_path, "core:")
		is_std  := pk.source == .Stdlib
		id_str  := pk.import_path
		if is_core && (pk.alias == "math" || pk.alias == "linalg" || pk.alias == "ease" || pk.alias == "rand") {
			id_str = pk.alias
		} else if pk.import_path == "haati:engine" {
			id_str = "engine"
		} else if strings.has_prefix(pk.import_path, "haati:engine/") || strings.has_prefix(pk.import_path, "haati:packages/") {
			id_str = pk.alias
		}
		append(&out, Using_Space_Spec{
			id          = strings.clone(id_str, allocator),
			label       = is_std ? strings.clone(pk.import_path, allocator) : strings.clone(pk.alias != "" ? pk.alias : pk.import_path, allocator),
			import_line = fmt.aprintf("@(require) import %q", pk.import_path, allocator = allocator),
			pkg_alias   = strings.clone(pk.alias, allocator),
			repo_dir    = strings.clone(pk.dir_path, allocator),
			hot_safe    = true,
			description = fmt.aprintf("Package %s", pk.import_path, allocator = allocator),
		})
		if is_core && (pk.alias == "math" || pk.alias == "linalg") {
			append(&out, Using_Space_Spec{
				id          = fmt.aprintf("using_%s", pk.alias, allocator = allocator),
				label       = fmt.aprintf("using %s", pk.alias, allocator = allocator),
				import_line = fmt.aprintf("@(require) import %q", pk.import_path, allocator = allocator),
				pkg_alias   = strings.clone(pk.alias, allocator),
				repo_dir    = strings.clone(pk.dir_path, allocator),
				hot_safe    = true,
				description = fmt.aprintf("Brings `%s` exports directly into unqualified scope", pk.import_path, allocator = allocator),
			})
		}
	}
	return out[:]
}
// Extracts `import [alias] "<spec>"` mappings from an Odin source buffer.
@(private)
_extract_buffer_import_alias_map :: proc(src: string, allocator := context.temp_allocator) -> map[string]string {
	out := make(map[string]string, 16, allocator)
	in_bc := 0
	in_rs := false
	cbuf: [512]u8
	for raw_ln in strings.split_lines(src, context.temp_allocator) {
		raw := strings.trim_suffix(raw_ln, "\r")
		tl := strings.trim_space(_strip_odin_line_comments_and_raw_strings(raw, &in_bc, &in_rs, cbuf[:]))
		if tl == "" do continue
		work := tl
		for strings.has_prefix(work, "@(") {
			rp := strings.index_byte(work, ')')
			if rp < 0 do break
			work = strings.trim_left_space(work[rp + 1:])
		}
		if strings.has_prefix(work, "using ") || strings.has_prefix(work, "using\t") {
			work = strings.trim_left_space(work[len("using"):])
		}
		if strings.has_prefix(work, "import ") {
			work = strings.trim_left_space(work[len("import "):])
		} else if strings.has_prefix(work, "import\t") {
			work = strings.trim_left_space(work[len("import\t"):])
		} else {
			continue
		}
		q1 := strings.index_byte(work, '"')
		if q1 < 0 do continue
		q2_rel := strings.index_byte(work[q1 + 1:], '"')
		if q2_rel <= 0 do continue
		explicit_alias := strings.trim_space(work[:q1])
		imp_spec := work[q1 + 1 : q1 + 1 + q2_rel]
		alias := explicit_alias
		if alias == "" {
			alias = _default_alias_for_import_path(imp_spec)
		}
		if alias != "" && alias != "_" {
			out[strings.clone(alias, allocator)] = strings.clone(imp_spec, allocator)
		}
	}
	return out
}

@(private = "file")
_is_import_query_char :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
	       c == '_' || c == ':' || c == '/' || c == '.' || c == '-'
}

@(private = "package")
_line_import_context :: proc(src: string, cursor_pos: int) -> (is_import_line: bool, pkg_query: string, replace_start: int, inside_quotes: bool, has_close_quote: bool, has_alias: bool) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' {
		ls -= 1
	}
	le := pos
	for le < len(src) && src[le] != '\n' && src[le] != '\r' {
		le += 1
	}
	line_prefix := src[ls:pos]
	line_rest := src[pos:le]

	work := strings.trim_left_space(line_prefix)
	for strings.has_prefix(work, "@(") {
		rp := strings.index_byte(work, ')')
		if rp < 0 do break
		work = strings.trim_left_space(work[rp + 1:])
	}
	if strings.has_prefix(work, "using ") || strings.has_prefix(work, "using\t") {
		work = strings.trim_left_space(work[len("using"):])
	}
	if strings.has_prefix(work, "import ") || strings.has_prefix(work, "import\t") || work == "import" {
		if work == "import" {
			return false, "", pos, false, false, false
		}
		after_imp := strings.trim_left_space(work[len("import"):])
		after_imp_abs := ls + len(line_prefix) - len(after_imp)

		if q1 := strings.index_byte(line_prefix, '"'); q1 >= 0 {
			if strings.index_byte(line_prefix[q1 + 1:], '"') >= 0 {
				return false, "", pos, false, false, false
			}
			q_abs := ls + q1
			has_al := q_abs > after_imp_abs && strings.trim_space(src[after_imp_abs:q_abs]) != ""
			has_close := strings.index_byte(line_rest, '"') >= 0
			return true, line_prefix[q1 + 1:], q_abs, true, has_close, has_al
		}

		// User typed `import ` or `import foo` without quotes yet
		sp := pos
		for sp > after_imp_abs && _is_import_query_char(src[sp - 1]) {
			sp -= 1
		}
		has_al := sp > after_imp_abs && strings.trim_space(src[after_imp_abs:sp]) != ""
		return true, src[sp:pos], sp, false, false, has_al
	}
	return false, "", pos, false, false, false
}

@(private = "file")
_dir_has_odin_files :: proc(abs_dir: string) -> bool {
	if abs_dir == "" || !os.is_dir(abs_dir) do return false
	dh, derr := os.open(abs_dir)
	if derr != nil do return false
	defer os.close(dh)
	entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
	if rerr != nil do return false
	for fi in entries {
		if fi.type == .Regular && strings.has_suffix(fi.name, ".odin") && !strings.has_suffix(fi.name, "_test.odin") {
			return true
		}
	}
	return false
}

@(private = "file")
_collect_dynamic_import_packages :: proc(allocator := context.temp_allocator) -> [][2]string {
	out := make([dynamic][2]string, 0, 24, allocator)
	eng_root := engine.engine_root(context.temp_allocator)
	if eng_root == "" {
		eng_root = engine.resolve_repo_root(context.temp_allocator)
	}

	_scan_subdirs :: proc(base_abs, imp_prefix, desc: string, skip_names: []string, out: ^[dynamic][2]string, alloc: mem.Allocator) {
		if base_abs == "" || !os.is_dir(base_abs) do return
		dh, derr := os.open(base_abs)
		if derr != nil do return
		defer os.close(dh)
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		if rerr != nil do return
		for fi in entries {
			if fi.type != .Directory do continue
			if strings.has_prefix(fi.name, ".") do continue
			skip := false
			for s in skip_names do if fi.name == s { skip = true; break }
			if skip do continue
			sub_abs, _ := filepath.join({base_abs, fi.name}, context.temp_allocator)
			if _dir_has_odin_files(sub_abs) {
				append(out, [2]string{
					fmt.aprintf("%s%s", imp_prefix, fi.name, allocator = alloc),
					strings.clone(desc, alloc),
				})
			}
		}
	}

	_scan_collection_tree :: proc(base_abs, prefix, desc: string, depth, max_depth: int, out: ^[dynamic][2]string, alloc: mem.Allocator) {
		if depth > max_depth || base_abs == "" || !os.is_dir(base_abs) do return
		dh, derr := os.open(base_abs)
		if derr != nil do return
		defer os.close(dh)
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		if rerr != nil do return
		for fi in entries {
			if fi.type != .Directory do continue
			if strings.has_prefix(fi.name, ".") || strings.has_prefix(fi.name, "_") do continue
			sub_abs, _ := filepath.join({base_abs, fi.name}, context.temp_allocator)
			sub_pkg := fmt.tprintf("%s%s", prefix, fi.name)
			if _dir_has_odin_files(sub_abs) {
				append(out, [2]string{
					strings.clone(sub_pkg, alloc),
					strings.clone(desc, alloc),
				})
			}
			if depth < max_depth {
				_scan_collection_tree(sub_abs, fmt.tprintf("%s/", sub_pkg), desc, depth + 1, max_depth, out, alloc)
			}
		}
	}

	// Prefer the already-indexed live Proc_Catalog package table when available
	cat_pkgs := engine.proc_catalog_list_packages(context.temp_allocator)
	if len(cat_pkgs) > 1 {
		for pk in cat_pkgs {
			if pk.import_path == "" do continue
			desc := "Package"
			switch pk.source {
			case .Hot_API: desc = "Haati Hot API"
			case .Stdlib:  desc = strings.has_prefix(pk.import_path, "base:") ? "Odin base runtime" : (strings.has_prefix(pk.import_path, "vendor:") ? "Odin vendor binding" : "Odin core stdlib")
			case .Engine:  desc = "Haati engine package"
			case .Plugin:  desc = "Haati plugin package"
			case .Project: desc = pk.is_library ? "Project library package" : "Active project package"
			}
			append(&out, [2]string{strings.clone(pk.import_path, allocator), strings.clone(desc, allocator)})
		}
		return out[:]
	}

	if eng_root != "" {
		h_dir, _ := filepath.join({eng_root, "haati"}, context.temp_allocator)
		_scan_subdirs(h_dir, "haati:", "Haati engine package", []string{"packages", "external", "builds"}, &out, allocator)

		e_dir, _ := filepath.join({h_dir, "engine"}, context.temp_allocator)
		_scan_subdirs(e_dir, "haati:engine/", "Haati engine subpackage", nil, &out, allocator)

		p_dir, _ := filepath.join({h_dir, "packages"}, context.temp_allocator)
		_scan_subdirs(p_dir, "haati:packages/", "Haati package", nil, &out, allocator)
	}

	if odin_root, has_odin := engine.resolve_odin_root(context.temp_allocator); has_odin && odin_root != "" {
		for col in ([3]string{"core", "base", "vendor"}) {
			col_dir, _ := filepath.join({odin_root, col}, context.temp_allocator)
			col_desc := col == "core" ? "Odin core stdlib" : (col == "base" ? "Odin base runtime" : "Odin vendor binding")
			_scan_collection_tree(col_dir, fmt.tprintf("%s:", col), col_desc, 0, 4, &out, allocator)
		}
	}

	if engine.has_active_project() {
		proj_root := engine.active_project_root()
		slug := engine.active_project_slug(context.temp_allocator)
		if proj_root != "" && slug != "" && os.is_dir(proj_root) {
			if _dir_has_odin_files(proj_root) {
				append(&out, [2]string{strings.clone("project:.", allocator), strings.clone("Active project root package", allocator)})
			}
			proj_skip := []string{"builds", "cache"}
			if dh1, d1err := os.open(proj_root); d1err == nil {
				if e1, r1err := os.read_dir(dh1, -1, context.temp_allocator); r1err == nil {
					for fi1 in e1 {
						if fi1.type != .Directory || strings.has_prefix(fi1.name, ".") do continue
						skip1 := false
						for s in proj_skip do if fi1.name == s { skip1 = true; break }
						if skip1 do continue
						abs1, _ := filepath.join({proj_root, fi1.name}, context.temp_allocator)
						if _dir_has_odin_files(abs1) {
							append(&out, [2]string{fmt.aprintf("project:%s", fi1.name, allocator = allocator), strings.clone("Active project package", allocator)})
						}
						if dh2, d2err := os.open(abs1); d2err == nil {
							if e2, r2err := os.read_dir(dh2, -1, context.temp_allocator); r2err == nil {
								for fi2 in e2 {
									if fi2.type != .Directory || strings.has_prefix(fi2.name, ".") do continue
									skip2 := false
									for s in proj_skip do if fi2.name == s { skip2 = true; break }
									if skip2 do continue
									abs2, _ := filepath.join({abs1, fi2.name}, context.temp_allocator)
									if _dir_has_odin_files(abs2) {
										append(&out, [2]string{fmt.aprintf("project:%s/%s", fi1.name, fi2.name, allocator = allocator), strings.clone("Active project subpackage", allocator)})
									}
								}
							}
							os.close(dh2)
						}
					}
				}
				os.close(dh1)
			}
		}
	}
	return out[:]
}

// Returns the cached dynamic import package list keyed by `Proc_Catalog` generation
// (populates from `Proc_Catalog` when warmed, falling back once to filesystem scan if unindexed).
@(private = "package")
_get_cached_dynamic_import_packages :: proc(allocator := context.temp_allocator) -> [][2]string {
	_, _, _, cat_gen := engine.proc_catalog_stats()
	sync.mutex_lock(&_ac.mu)
	if _ac.cached_import_pkgs_ok && _ac.cached_import_pkgs_gen == cat_gen && len(_ac.cached_import_pkgs) > 0 {
		out := make([][2]string, len(_ac.cached_import_pkgs), allocator)
		for entry, i in _ac.cached_import_pkgs {
			out[i] = {strings.clone(entry[0], allocator), strings.clone(entry[1], allocator)}
		}
		sync.mutex_unlock(&_ac.mu)
		return out
	}
	sync.mutex_unlock(&_ac.mu)

	fresh := _collect_dynamic_import_packages(context.temp_allocator)
	if len(fresh) == 0 do return nil

	sync.mutex_lock(&_ac.mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	for entry in _ac.cached_import_pkgs {
		delete(entry[0])
		delete(entry[1])
	}
	clear(&_ac.cached_import_pkgs)
	for entry in fresh {
		append(&_ac.cached_import_pkgs, [2]string{strings.clone(entry[0]), strings.clone(entry[1])})
	}
	_ac.cached_import_pkgs_gen = cat_gen
	_ac.cached_import_pkgs_ok  = true
	context.allocator = prev_a
	sync.mutex_unlock(&_ac.mu)

	out := make([][2]string, len(fresh), allocator)
	for entry, i in fresh {
		out[i] = {strings.clone(entry[0], allocator), strings.clone(entry[1], allocator)}
	}
	return out
}

autocomplete_pub_revision :: proc() -> u64 {
	sync.mutex_lock(&_ac.mu)
	bp_rev := _ac.bp_ctx_rev
	sync.mutex_unlock(&_ac.mu)
	return (intel.semantics_store_generation(get_compiler_semantics_store()) << 20) ~ bp_rev
}

invalidate_dynamic_package_cache :: proc() {
	sync.mutex_lock(&_ac.mu)
	_ac.cached_import_pkgs_ok  = false
	_ac.cached_import_pkgs_gen = 0
	sync.mutex_unlock(&_ac.mu)
}

// Resolves a missing package alias or catalog procedure name to its canonical import specification.
lookup_import_for_symbol :: proc(sym_or_alias: string, allocator := context.temp_allocator) -> (pkg_spec: string, import_line: string, ok: bool) {
	id := strings.trim_space(sym_or_alias)
	if id == "" do return "", "", false

	for dyn in _get_cached_dynamic_import_packages(context.temp_allocator) {
		p := dyn[0]
		leaf := p
		if sl := strings.last_index_byte(p, '/'); sl >= 0 do leaf = p[sl + 1:]
		else if co := strings.index_byte(p, ':'); co >= 0 do leaf = p[co + 1:]
		if leaf == id || (id == "hot" && p == "haati:engine/hot_api") || (id == "input_mgr" && p == "haati:packages/input_manager") {
			imp_ln := p == "haati:engine/hot_api" \
				? strings.clone("import hot \"haati:engine/hot_api\"", allocator) \
				: fmt.aprintf("import \"%s\"", p, allocator = allocator)
			return strings.clone(p, allocator), imp_ln, true
		}
	}
	if entry, found := engine.proc_catalog_find_entry(id, "", context.temp_allocator); !found {
		if entry2, found2 := engine.proc_catalog_find_entry("", id, context.temp_allocator); found2 && entry2.import_path != "" {
			imp_ln := entry2.import_alias != "" && !strings.has_suffix(entry2.import_path, entry2.import_alias) \
				? fmt.aprintf("import %s \"%s\"", entry2.import_alias, entry2.import_path, allocator = allocator) \
				: fmt.aprintf("import \"%s\"", entry2.import_path, allocator = allocator)
			return strings.clone(entry2.import_path, allocator), imp_ln, true
		}
	} else if entry.import_path != "" {
		imp_ln := entry.import_alias != "" && !strings.has_suffix(entry.import_path, entry.import_alias) \
			? fmt.aprintf("import %s \"%s\"", entry.import_alias, entry.import_path, allocator = allocator) \
			: fmt.aprintf("import \"%s\"", entry.import_path, allocator = allocator)
		return strings.clone(entry.import_path, allocator), imp_ln, true
	}
	return "", "", false
}

@(private = "package")
_format_import_insert_text :: proc(pkg: string, inside_quotes, has_close_quote, has_alias: bool, allocator: mem.Allocator) -> string {
	if !has_alias && pkg == "haati:engine/hot_api" {
		if inside_quotes && has_close_quote {
			return strings.clone("hot \"haati:engine/hot_api", allocator)
		}
		return strings.clone("hot \"haati:engine/hot_api\"", allocator)
	}
	if inside_quotes {
		return has_close_quote ? fmt.aprintf("\"%s", pkg, allocator = allocator) : fmt.aprintf("\"%s\"", pkg, allocator = allocator)
	}
	return fmt.aprintf("\"%s\"", pkg, allocator = allocator)
}

@(private = "package")
_CURATED_IMPORT_PRIORITY :: [?][3]string{
	{"haati:engine/hot_api",         "Haati Hot API (print, input, events, components, timers, async)", "1100"},
	{"haati:engine/move",            "Haati Movement Primitives (slide, probe, accel, jump, hover)",    "1095"},
	{"haati:engine/phys",            "Haati Physics API (raycast, casts, locks, impulse, torque)",      "1094"},
	{"haati:engine/csg",             "Haati CSG & Destruction (mesh_stamp, slice, bend, dent)",         "1093"},
	{"haati:engine/vfx",             "Haati GPU VFX & Water (emit_burst, rate, color, ripples)",        "1092"},
	{"haati:engine/audio",           "Haati Audio (play_2d, play_3d_handle, stop_voice, bus_send)",     "1091"},
	{"core:math",                    "Odin math (sin, cos, lerp, clamp)",                               "1040"},
	{"core:math/linalg",             "Odin vectors, matrices & quaternions",                            "1030"},
	{"core:fmt",                     "Odin string formatting & printing",                               "1020"},
	{"core:strings",                 "Odin string utilities & builders",                                "1010"},
	{"core:slice",                   "Odin slice sorting & helpers",                                    "1000"},
	{"haati:engine/scene",           "Haati Scene & App (load, unload, find_by_name, set_parent, quit)","1049"},
	{"haati:engine/cam",             "Haati Camera & Cursor (active, fov, add_shake, ray, cursor_lock)","1048"},
	{"haati:engine/ui",              "Haati Runtime UI / HUD (set_text, set_color, set_fill, on_click)","1047"},
	{"haati:engine/save",            "Haati Binary Save Slots (begin_slot, commit_slot, get/set)",      "1046"},
	{"haati:engine/anim",            "Haati Animation & Sequencer (play, stop, blend, ik, sequence)",   "1045"},
	{"haati:engine/ai",              "Haati AI & Navigation (find_path_move, arrival, eqs_run_query)",  "1044"},
	{"haati:engine/dbg",             "Haati Debug Wireframe Draw (line, ray, sphere, box, capsule)",    "1043"},
	{"haati:engine",                 "Haati core engine & ECS API",                                     "990"},
	{"haati:engine/core",            "Haati IronLane async jobs, Event_Bus & thread pools",             "985"},
	{"haati:packages/input_manager", "Haati Input Manager bindings & actions",                          "980"},
	{"core:time",                    "Odin timers & durations",                                         "960"},
	{"core:os",                      "Odin filesystem & OS helpers",                                    "950"},
	{"core:mem",                     "Odin allocators & memory helpers",                                "940"},
	{"base:runtime",                 "Odin base runtime & default_allocator",                           "930"},
}

@(private = "package")
_import_starter_priority :: proc(pkg: string) -> (prio: int, cur_desc: string) {
	if engine.proc_catalog_is_project_library(pkg) {
		return 1090, "Project Library (reusable helpers)"
	}
	is_pinned := engine.proc_catalog_is_package_pinned(pkg)
	switch pkg {
	case "haati:engine/hot_api":         return 1100, "Haati Hot API (print, input, events, components, timers, async)"
	case "haati:engine/move":            return 1095, "Haati Movement Primitives (slide, probe, accel, jump, hover)"
	case "haati:engine/phys":            return 1094, "Haati Physics API (raycast, casts, locks, impulse, torque)"
	case "haati:engine/csg":             return 1093, "Haati CSG & Destruction (mesh_stamp, slice, bend, dent)"
	case "haati:engine/vfx":             return 1092, "Haati GPU VFX & Water (emit_burst, rate, color, ripples)"
	case "haati:engine/audio":           return 1091, "Haati Audio (play_2d, play_3d_handle, stop_voice, bus_send)"
	case "core:math":                    return is_pinned ? 1055 : 1040, "Odin math (sin, cos, lerp, clamp)"
	case "core:math/linalg":             return is_pinned ? 1054 : 1030, "Odin vectors, matrices & quaternions"
	case "core:fmt":                     return is_pinned ? 1053 : 1020, "Odin string formatting & printing"
	case "core:strings":                 return is_pinned ? 1052 : 1010, "Odin string utilities & builders"
	case "core:slice":                   return is_pinned ? 1051 : 1000, "Odin slice sorting & helpers"
	case "haati:engine/scene":           return is_pinned ? 1085 : 1049, "Haati Scene & App (load, unload, find_by_name, set_parent, quit)"
	case "haati:engine/cam":             return is_pinned ? 1085 : 1048, "Haati Camera & Cursor (active, fov, add_shake, ray, cursor_lock)"
	case "haati:engine/ui":              return is_pinned ? 1085 : 1047, "Haati Runtime UI / HUD (set_text, set_color, set_fill, on_click)"
	case "haati:engine/save":            return is_pinned ? 1085 : 1046, "Haati Binary Save Slots (begin_slot, commit_slot, get/set)"
	case "haati:engine/anim":            return is_pinned ? 1085 : 1045, "Haati Animation & Sequencer (play, stop, blend, ik, sequence)"
	case "haati:engine/ai":              return is_pinned ? 1085 : 1044, "Haati AI & Navigation (find_path_move, arrival, eqs_run_query)"
	case "haati:engine/dbg":             return is_pinned ? 1085 : 1043, "Haati Debug Wireframe Draw (line, ray, sphere, box, capsule)"
	case "haati:engine":                 return is_pinned ? 1050 : 990,  "Haati core engine & ECS API"
	case "haati:engine/core":            return is_pinned ? 1050 : 985,  "Haati IronLane async jobs, Event_Bus & thread pools"
	case "haati:packages/input_manager": return is_pinned ? 1050 : 980,  "Haati Input Manager bindings & actions"
	case "core:time":                    return is_pinned ? 1050 : 960,  "Odin timers & durations"
	case "core:os":                      return is_pinned ? 1050 : 950,  "Odin filesystem & OS helpers"
	case "core:mem":                     return is_pinned ? 1050 : 940,  "Odin allocators & memory helpers"
	case "base:runtime":                 return is_pinned ? 1050 : 930,  "Odin base runtime & default_allocator"
	}
	if is_pinned                           do return 1085, ""
	if strings.has_prefix(pkg, "project:") do return 910, ""
	if strings.has_prefix(pkg, "haati:")   do return 870, ""
	if strings.has_prefix(pkg, "core:")    do return 840, ""
	return 800, ""
}
