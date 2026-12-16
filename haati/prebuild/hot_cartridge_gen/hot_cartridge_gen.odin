package hot_cartridge_gen

// =============================================================================
// PREBUILD GENERATOR: `@(hot_proc)` & `@(bp_node)` STATIC REGISTRATION TABLE
// =============================================================================
// Scans `@(hot_proc)`, `@(bp_node)`, and `@(hot_script)` declarations in
// `haati/hot_scripts` and `haati/packages/*/hot_scripts`, computes a deterministic
// FNV-1a 64-bit schema hash over all `@(component)` structs, and emits:
//   1. `haati/engine/registration/hot_procs_generated.odin` (static registration for editor & tests)
//   2. `haati/packages/<runnable>/hot_procs_generated.odin` (static registration for standalone apps)
// Zero DLLs: all gameplay code compiles natively into the executable with full LLVM/Odin inlining.

import "core:fmt"
import "core:odin/ast"
import "core:slice"
import "core:strconv"
import "core:strings"
import "../components_gen"
import "../gen_core"
import db "../gen_db"
import "../gen_facts"

HotProcRow :: struct {
	proc_name:   string,
	pkg_alias:   string,
	import_path: string, // e.g. "haati:hot_scripts" or "haati:packages/app/hot_scripts"
	rel_file:    string,
	owner_root:  string, // "" for moonhug/hot_scripts, "<pkg>" for moonhug/packages/<pkg>/hot_scripts
}

HotProc_GenComp :: struct {
	row: HotProcRow,
}

BpParamRole :: enum {
	User_Pin,
	Ctx_API,
	Ctx_Self,
	Ctx_DT,
}

BpNodeParam :: struct {
	role:          BpParamRole,
	name:          string,
	hot_pin_name:  string,
	slot_field:    string,
	odin_type:     string,
	custom_type:   string,
	by_ref:        bool,
	default_raw:   string,
	default_f32:   f32,
	default_i64:   i64,
	default_bool:  bool,
}

BpNodeRow :: struct {
	proc_name:      string,
	wrapper_name:   string,
	pkg_alias:      string,
	pkg_path:       string,
	pkg_name:       string,
	import_path:    string,
	rel_file:       string,
	owner_root:     string,
	display_title:  string,
	namespace_name: string,
	doc_comment:    string,
	is_pure:        bool,
	params:         []BpNodeParam,
	results:        []BpNodeParam,
}

BpNode_GenComp :: struct {
	row: BpNodeRow,
}

HotScriptParamKind :: enum {
	State_Self_Dt,
	Api_State_Self_Dt,
	Api_State_Dt,
	Api_State_Self,
	Api_State_Only,
	State_Dt,
	State_Self,
	State_Only,
}

HotScriptRow :: struct {
	proc_name:                string,
	state_type:               string, // bare type name (used for state key & reload matching)
	state_pkg_alias:          string, // package alias to qualify state_type (defaults to pkg_alias)
	state_import_path:        string, // import path for state_pkg_alias (empty if same as pkg_alias)
	pkg_alias:                string,
	pkg_path:                 string,
	import_path:              string,
	rel_file:                 string,
	owner_root:               string,
	param_kind:               HotScriptParamKind,
	reload_proc:              string,
	reload_has_migrated_flag: bool,
}

HotScript_GenComp :: struct {
	row: HotScriptRow,
}

HotReloadRow :: struct {
	proc_name:         string,
	state_type:        string,
	pkg_path:          string,
	has_migrated_flag: bool,
}

HotReload_GenComp :: struct {
	row: HotReloadRow,
}

HotEventParamRole :: enum {
	Api,
	Self,
	Event,
	Dt,
}

HotEventRow :: struct {
	proc_name:    string,
	pkg_alias:    string,
	import_path:  string,
	rel_file:     string,
	owner_root:   string,
	tag_prefix:   string,
	auto_global:  bool,
	param_roles:  []HotEventParamRole,
}

HotEvent_GenComp :: struct {
	row: HotEventRow,
}

RigEvalParamRole :: enum {
	Entity_Transform,
	Entity_Hot,
	Dt,
	Time,
	Frame,
	Pose,
	UserData,
}

RigEvalRow :: struct {
	proc_name:   string,
	rig_name:    string,
	pkg_alias:   string,
	import_path: string,
	rel_file:    string,
	owner_root:  string,
	param_roles: []RigEvalParamRole,
}

RigEval_GenComp :: struct {
	row: RigEvalRow,
}

_extract_gen_state_ptr :: proc(type_str: string) -> (state_name: string, pkg_qual: string, is_api: bool, ok: bool) {
	t := strings.trim_space(type_str)
	if !strings.has_prefix(t, "^") do return "", "", false, false
	inner := strings.trim_space(t[1:])
	if inner == "" do return "", "", false, false
	if inner == "Engine_Hot_API" || strings.has_suffix(inner, ".Engine_Hot_API") {
		return "", "", true, true
	}
	if dot := strings.last_index_byte(inner, '.'); dot >= 0 {
		pkg_qual = strings.trim_space(inner[:dot])
		inner = strings.trim_space(inner[dot + 1:])
	}
	return inner, pkg_qual, false, inner != ""
}

_resolve_file_import_path :: proc(file: ^ast.File, pkg_qual: string) -> (imp_path: string, ok: bool) {
	if file == nil || pkg_qual == "" do return "", false
	for imp in file.imports {
		if imp == nil do continue
		raw := imp.fullpath
		unq := raw
		if len(raw) >= 2 && (raw[0] == '"' || raw[0] == '`') {
			if u, _, uerr := strconv.unquote_string(raw, context.temp_allocator); uerr == nil {
				unq = u
			} else {
				unq = raw[1 : len(raw) - 1]
			}
		}
		if imp.name.text != "" {
			if imp.name.text == pkg_qual do return unq, true
		} else {
			base := unq
			if colon := strings.last_index_byte(base, ':'); colon >= 0 do base = base[colon + 1:]
			if slash := strings.last_index_byte(base, '/'); slash >= 0 do base = base[slash + 1:]
			if base == pkg_qual do return unq, true
		}
	}
	return "", false
}

@(private = "file")
_stale_bp_wrappers: [dynamic]string

@(init)
_register :: proc "contextless" () {
	db.provider("hot_cartridge/provide", provide)
	db.generator("hot_cartridge/generate", generate)
	db.post_processor("hot_cartridge/post", post_process)
}

post_process :: proc(_: ^db.World) -> bool {
	for p in _stale_bp_wrappers {
		gen_core.RemoveStaleFile(p)
		delete(p)
	}
	clear(&_stale_bp_wrappers)
	return true
}

_is_hot_script_pkg :: proc(pkg_path: string) -> (import_path: string, owner_root: string, ok: bool) {
	if pkg_path == "haati/hot_scripts" || strings.has_prefix(pkg_path, "haati/hot_scripts/") {
		return fmt.tprintf("haati:%s", pkg_path[len("haati/"):]), "", true
	}
	if strings.has_prefix(pkg_path, "haati/packages/") {
		rest := pkg_path[len("haati/packages/"):]
		slash := strings.index(rest, "/")
		if slash >= 0 {
			root := rest[:slash]
			sub := rest[slash + 1:]
			if sub == "hot_scripts" || strings.has_prefix(sub, "hot_scripts/") ||
			   sub == "scripts" || strings.has_prefix(sub, "scripts/") ||
			   sub == "assets" || strings.has_prefix(sub, "assets/") {
				return fmt.tprintf("haati:%s", pkg_path[len("haati/"):]), root, true
			}
		}
	}
	return "", "", false
}

_map_bp_pin_type :: proc(
	raw_type:         string,
	same_pkg_structs: map[string]bool = nil,
) -> (hot_pin_name, slot_field, odin_type, custom_type: string, by_ref: bool, ok: bool) {
	is_ptr := strings.has_prefix(raw_type, "^")
	base := is_ptr ? raw_type[1:] : raw_type
	switch base {
	case "bool":                           return "Bool",         "val_bool", "bool",                 "",         is_ptr, true
	case "i32":                            return "Int",          "val_int",  "i32",                  "",         is_ptr, true
	case "int":                            return "Int64",        "val_i64",  "int",                  "",         is_ptr, true
	case "i64":                            return "Int64",        "val_i64",  "i64",                  "",         is_ptr, true
	case "u8":                             return "U8",           "val_u8",   "u8",                   "",         is_ptr, true
	case "i8":                             return "I8",           "val_i8",   "i8",                   "",         is_ptr, true
	case "u16":                            return "U16",          "val_u16",  "u16",                  "",         is_ptr, true
	case "i16":                            return "I16",          "val_i16",  "i16",                  "",         is_ptr, true
	case "u32":                            return "U32",          "val_u32",  "u32",                  "",         is_ptr, true
	case "u64":                            return "U64",          "val_u64",  "u64",                  "",         is_ptr, true
	case "f32":                            return "Float",        "val_f32",  "f32",                  "",         is_ptr, true
	case "f64":                            return "F64",          "val_f64",  "f64",                  "",         is_ptr, true
	case "[2]f32":                         return "Vec2",         "val_vec2", "[2]f32",               "",         is_ptr, true
	case "[3]f32":                         return "Vec3",         "val_vec3", "[3]f32",               "",         is_ptr, true
	case "[4]f32":                         return "Vec4",         "val_vec4", "[4]f32",               "",         is_ptr, true
	case "quaternion128":                  return "Quat",         "val_quat", "quaternion128",        "",         is_ptr, true
	case "cstring":                        return "String",       "val_cstr", "cstring",              "",         is_ptr, true
	case "string":                         return "String",       "val_cstr", "string",               "string",   is_ptr, true
	case "rawptr":                         return "Raw_Ptr",      "val_ptr",  "rawptr",               "",         is_ptr, true
	case "hot.Hot_Entity", "Hot_Entity":   return "Entity",       "val_ent",  "hot.Hot_Entity",       "",         is_ptr, true
	case "Gameplay_Tag", "Hot_Gameplay_Tag", "hot.Hot_Gameplay_Tag":
		return "Gameplay_Tag", "val_u32", "hot.Hot_Gameplay_Tag", "", is_ptr, true
	}
	if same_pkg_structs != nil && base in same_pkg_structs {
		return "Struct_Val", "val_bytes", base, base, is_ptr, true
	}
	return "", "", "", "", false, false
}

_parse_bp_defaults :: proc(raw_def: string, pin_name: string) -> (df32: f32, di64: i64, dbool: bool) {
	if raw_def == "" do return 0, 0, false
	if raw_def == "true" {
		dbool = true
		return
	}
	if i_v, ok_i := strconv.parse_i64(raw_def); ok_i {
		di64 = i_v
		df32 = f32(i_v)
		return
	}
	if f_v, ok_f := strconv.parse_f32(raw_def); ok_f {
		df32 = f_v
		return
	}
	_ = pin_name
	return
}

provide :: proc(w: ^db.World) -> bool {
	store := db.get_or_create_comps(w, HotProc_GenComp)
	bp_store := db.get_or_create_comps(w, BpNode_GenComp)
	script_store := db.get_or_create_comps(w, HotScript_GenComp)
	reload_store := db.get_or_create_comps(w, HotReload_GenComp)
	event_store  := db.get_or_create_comps(w, HotEvent_GenComp)
	rig_store    := db.get_or_create_comps(w, RigEval_GenComp)
	decls := db.get_comps_DeclInfo()
	procs := db.get_comps(w, gen_facts.Proc_GenComp)
	attrs := db.get_comps(w, gen_facts.Attrs_GenComp)
	structs := db.get_comps(w, gen_facts.Struct_GenComp)

	pkg_structs := make(map[string]map[string]bool, context.temp_allocator)
	if structs != nil {
		sm := db.all_of(db.r(decls), db.r(structs))
		defer db.matcher_destroy(&sm)
		for se in db.matched(w, &sm) {
			if db.get(structs, se).is_union do continue
			sdecl := db.get(decls, se)
			if sdecl.name == "" || sdecl.pkg_path == "" do continue
			set := pkg_structs[sdecl.pkg_path]
			if set == nil {
				set = make(map[string]bool, context.temp_allocator)
				pkg_structs[sdecl.pkg_path] = set
			}
			set[sdecl.name] = true
			pkg_structs[sdecl.pkg_path] = set
		}
	}

	m := db.all_of(db.r(decls), db.r(procs), db.r(attrs))
	defer db.matcher_destroy(&m)

	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		if decl.name == "" do continue
		// Skip our own generated `@(bp_node)` wrapper file for idempotent prebuilds!
		if strings.has_prefix(decl.name, "__bpwrap_") || strings.has_suffix(decl.file_path, "bp_nodes_wrappers_generated.odin") {
			continue
		}

		attr_set := db.get(attrs, entity)
		_, has_hot    := gen_facts.attr_find(attr_set, "hot_proc")
		bp_attr, has_bp := gen_facts.attr_find(attr_set, "bp_node")
		_, has_script := gen_facts.attr_find(attr_set, "hot_script")
		_, has_reload := gen_facts.attr_find(attr_set, "hot_reload")
		ev_attr, has_event := gen_facts.attr_find(attr_set, "hot_event")
		raw_ev_attr, has_raw_ev := gen_facts.attr_find(attr_set, "event")
		re_attr, has_rig_attr := gen_facts.attr_find(attr_set, "rig_eval")
		raw_ev_val := ""
		if has_raw_ev {
			raw_ev_val = raw_ev_attr.fields["tag"]
			if raw_ev_val == "" do raw_ev_val = raw_ev_attr.fields[""]
		}
		is_rig_ev_candidate := has_rig_attr || (has_raw_ev && (raw_ev_val == "rig_eval" || strings.has_prefix(raw_ev_val, "rig_eval:")))
		if !has_hot && !has_bp && !has_script && !has_reload && !has_event && !is_rig_ev_candidate do continue

		imp_path, owner_root, valid_pkg := _is_hot_script_pkg(decl.pkg_path)
		if !valid_pkg {
			if has_hot || has_bp || has_script || has_reload || has_event {
				attr_lbl := has_hot ? "@(hot_proc)" : (has_bp ? "@(bp_node)" : (has_script ? "@(hot_script)" : (has_event ? "@(hot_event)" : "@(hot_reload)")))
				fmt.eprintf(
					"hot_cartridge_gen: %s `%s` in `%s` must live in `haati/hot_scripts` or `haati/packages/<pkg>/hot_scripts` to stay typeid-isolated!\n",
					attr_lbl,
					decl.name,
					decl.pkg_path,
				)
				return false
			}
			if !strings.contains(decl.pkg_path, "/tests") {
				fmt.eprintf(
					"hot_cartridge_gen: warning — @(event = %q) on `%s` in `%s` ignored (place Body Harmonics scripts under hot_scripts/, scripts/, or assets/scripts/)\n",
					raw_ev_val,
					decl.name,
					decl.pkg_path,
				)
			}
			continue
		}
		has_rig_eval := is_rig_ev_candidate

		alias_raw := decl.pkg_path[len("haati/"):]
		alias_sb := strings.builder_make(0, len(alias_raw), context.temp_allocator)
		for i in 0 ..< len(alias_raw) {
			ch := alias_raw[i]
			if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
				strings.write_byte(&alias_sb, ch)
			} else {
				strings.write_byte(&alias_sb, '_')
			}
		}
		alias := strings.to_string(alias_sb)
		if has_hot {
			db.set(store, entity, HotProc_GenComp{
				row = HotProcRow{
					proc_name   = decl.name,
					pkg_alias   = alias,
					import_path = imp_path,
					rel_file    = gen_facts.decl_rel_path(decl),
					owner_root  = owner_root,
				},
			})
		}

		if has_reload {
			sig_r := db.get(procs, entity).sig
			if len(sig_r.params) >= 1 {
				if st_name, _, is_api, ok_st := _extract_gen_state_ptr(sig_r.params[0].type_str); ok_st && !is_api {
					has_mig := len(sig_r.params) >= 2 && strings.contains(sig_r.params[1].type_str, "bool")
					db.set(reload_store, entity, HotReload_GenComp{
						row = HotReloadRow{
							proc_name         = decl.name,
							state_type        = st_name,
							pkg_path          = decl.pkg_path,
							has_migrated_flag = has_mig,
						},
					})
				}
			}
		}

		if has_script {
			sig_s := db.get(procs, entity).sig
			if len(sig_s.params) >= 1 {
				st_name, st_qual, is_api, ok_st := _extract_gen_state_ptr(sig_s.params[0].type_str)
				if ok_st && is_api && len(sig_s.params) >= 2 {
					if st2, st2_qual, is_api2, ok2 := _extract_gen_state_ptr(sig_s.params[1].type_str); ok2 && !is_api2 {
						pkind := HotScriptParamKind.Api_State_Self_Dt
						if len(sig_s.params) == 2 {
							pkind = .Api_State_Only
						} else if len(sig_s.params) == 3 {
							pkind = strings.contains(sig_s.params[2].type_str, "Hot_Entity") ? .Api_State_Self : .Api_State_Dt
						}
						st_alias := alias
						st_imp := ""
						if st2_qual != "" {
							if resolved, rok := _resolve_file_import_path(decl.file, st2_qual); rok {
								st_alias = fmt.tprintf("__st_%s_%s", alias, st2_qual)
								st_imp = resolved
							}
						}
						db.set(script_store, entity, HotScript_GenComp{
							row = HotScriptRow{
								proc_name         = decl.name,
								state_type        = st2,
								state_pkg_alias   = st_alias,
								state_import_path = st_imp,
								pkg_alias         = alias,
								pkg_path          = decl.pkg_path,
								import_path       = imp_path,
								rel_file          = gen_facts.decl_rel_path(decl),
								owner_root        = owner_root,
								param_kind        = pkind,
							},
						})
					}
				} else if ok_st && !is_api {
					pkind := HotScriptParamKind.State_Self_Dt
					if len(sig_s.params) == 1 {
						pkind = .State_Only
					} else if len(sig_s.params) == 2 {
						pkind = strings.contains(sig_s.params[1].type_str, "Hot_Entity") ? .State_Self : .State_Dt
					}
					st_alias := alias
					st_imp := ""
					if st_qual != "" {
						if resolved, rok := _resolve_file_import_path(decl.file, st_qual); rok {
							st_alias = fmt.tprintf("__st_%s_%s", alias, st_qual)
							st_imp = resolved
						}
					}
					db.set(script_store, entity, HotScript_GenComp{
						row = HotScriptRow{
							proc_name         = decl.name,
							state_type        = st_name,
							state_pkg_alias   = st_alias,
							state_import_path = st_imp,
							pkg_alias         = alias,
							pkg_path          = decl.pkg_path,
							import_path       = imp_path,
							rel_file          = gen_facts.decl_rel_path(decl),
							owner_root        = owner_root,
							param_kind        = pkind,
						},
					})
				}
			}
		}

		if has_event {
			sig_e := db.get(procs, entity).sig
			roles := make([dynamic]HotEventParamRole, 0, len(sig_e.params))
			has_self := false
			for sp in sig_e.params {
				t := strings.trim_space(sp.type_str)
				if strings.has_prefix(t, "^") && (t == "^Engine_Hot_API" || strings.has_suffix(t, ".Engine_Hot_API")) {
					append(&roles, HotEventParamRole.Api)
				} else if t == "Hot_Entity" || strings.has_suffix(t, ".Hot_Entity") {
					append(&roles, HotEventParamRole.Self)
					has_self = true
				} else if t == "Hot_Gameplay_Event" || strings.has_suffix(t, ".Hot_Gameplay_Event") {
					append(&roles, HotEventParamRole.Event)
				} else if t == "f32" {
					append(&roles, HotEventParamRole.Dt)
				} else {
					fmt.eprintf(
						"hot_cartridge_gen: @(hot_event) `%s` parameter `%s: %s` must be ^Engine_Hot_API, Hot_Entity, Hot_Gameplay_Event, or f32!\n",
						decl.name, sp.name, sp.type_str,
					)
					delete(roles)
					return false
				}
			}
			tag_p := ev_attr.fields["tag"]
			if tag_p == "" do tag_p = ev_attr.fields[""]
			auto_glob := ev_attr.fields["global"] == "true" || (tag_p != "" && !has_self)
			db.set(event_store, entity, HotEvent_GenComp{
				row = HotEventRow{
					proc_name   = decl.name,
					pkg_alias   = alias,
					import_path = imp_path,
					rel_file    = gen_facts.decl_rel_path(decl),
					owner_root  = owner_root,
					tag_prefix  = tag_p,
					auto_global = auto_glob,
					param_roles = roles[:],
				},
			})
		}

		if has_rig_eval {
			sig_re := db.get(procs, entity).sig
			roles := make([dynamic]RigEvalParamRole, 0, len(sig_re.params))
			saw_dt := false
			for sp in sig_re.params {
				t := strings.trim_space(sp.type_str)
				if t == "Transform_Handle" || strings.has_suffix(t, ".Transform_Handle") {
					append(&roles, RigEvalParamRole.Entity_Transform)
				} else if t == "Hot_Entity" || strings.has_suffix(t, ".Hot_Entity") {
					append(&roles, RigEvalParamRole.Entity_Hot)
				} else if t == "^Control_Frame" || strings.has_suffix(t, ".Control_Frame") {
					append(&roles, RigEvalParamRole.Frame)
				} else if t == "^Pose_SOA" || strings.has_suffix(t, ".Pose_SOA") {
					append(&roles, RigEvalParamRole.Pose)
				} else if t == "rawptr" {
					append(&roles, RigEvalParamRole.UserData)
				} else if t == "f32" {
					nm := strings.to_lower(sp.name, context.temp_allocator)
					if nm == "time" || nm == "t" || nm == "elapsed" || saw_dt {
						append(&roles, RigEvalParamRole.Time)
					} else {
						append(&roles, RigEvalParamRole.Dt)
						saw_dt = true
					}
				} else {
					fmt.eprintf(
						"hot_cartridge_gen: @(rig_eval) `%s` parameter `%s: %s` must be Transform_Handle, Hot_Entity, f32, ^Control_Frame, ^Pose_SOA, or rawptr!\n",
						decl.name, sp.name, sp.type_str,
					)
					delete(roles)
					return false
				}
			}
			rig_name := decl.name
			if has_rig_attr {
				rn := re_attr.fields["name"]
				if rn == "" do rn = re_attr.fields[""]
				if rn != "" do rig_name = rn
			} else if strings.has_prefix(raw_ev_val, "rig_eval:") {
				rn := strings.trim_space(raw_ev_val[len("rig_eval:"):])
				if rn != "" do rig_name = rn
			}
			db.set(rig_store, entity, RigEval_GenComp{
				row = RigEvalRow{
					proc_name   = decl.name,
					rig_name    = rig_name,
					pkg_alias   = alias,
					import_path = imp_path,
					rel_file    = gen_facts.decl_rel_path(decl),
					owner_root  = owner_root,
					param_roles = roles[:],
				},
			})
		}

		if has_bp {
			proc_comp := db.get(procs, entity)
			sig := proc_comp.sig
			params_dyn := make([dynamic]BpNodeParam, 0, len(sig.params))
			results_dyn := make([dynamic]BpNodeParam, 0, len(sig.results))
			user_pins_started := false
			for sp in sig.params {
				if !user_pins_started {
					if sp.type_str == "^hot.Engine_Hot_API" || sp.type_str == "^Engine_Hot_API" {
						append(&params_dyn, BpNodeParam{role = .Ctx_API, name = sp.name, odin_type = sp.type_str})
						continue
					}
					if sp.name == "self" && (sp.type_str == "hot.Hot_Entity" || sp.type_str == "Hot_Entity") {
						append(&params_dyn, BpNodeParam{role = .Ctx_Self, name = sp.name, odin_type = sp.type_str})
						continue
					}
					if sp.name == "dt" && sp.type_str == "f32" {
						append(&params_dyn, BpNodeParam{role = .Ctx_DT, name = sp.name, odin_type = sp.type_str})
						continue
					}
					user_pins_started = true
				}
				same_structs := pkg_structs[decl.pkg_path]
				pin_kind, s_field, o_type, c_type, by_ref, map_ok := _map_bp_pin_type(sp.type_str, same_structs)
				if !map_ok {
					fmt.eprintf(
						"hot_cartridge_gen: @(bp_node) `%s` parameter `%s: %s` is unsupported across C-ABI Hot_Slot!\n",
						decl.name,
						sp.name,
						sp.type_str,
					)
					return false
				}
				df32, di64, dbool := _parse_bp_defaults(sp.default_val, pin_kind)
				append(&params_dyn, BpNodeParam{
					role         = .User_Pin,
					name         = sp.name,
					hot_pin_name = pin_kind,
					slot_field   = s_field,
					odin_type    = o_type,
					custom_type  = c_type,
					by_ref       = by_ref,
					default_raw  = sp.default_val,
					default_f32  = df32,
					default_i64  = di64,
					default_bool = dbool,
				})
			}
			for sr in sig.results {
				same_structs := pkg_structs[decl.pkg_path]
				pin_kind, s_field, o_type, c_type, by_ref, map_ok := _map_bp_pin_type(sr.type_str, same_structs)
				if !map_ok || by_ref {
					fmt.eprintf(
						"hot_cartridge_gen: @(bp_node) `%s` result `%s: %s` is unsupported across C-ABI Hot_Slot!\n",
						decl.name,
						sr.name,
						sr.type_str,
					)
					return false
				}
				append(&results_dyn, BpNodeParam{
					role         = .User_Pin,
					name         = sr.name,
					hot_pin_name = pin_kind,
					slot_field   = s_field,
					odin_type    = o_type,
					custom_type  = c_type,
				})
			}

			title := bp_attr.fields["title"]
			if title == "" do title = decl.name
			ns := bp_attr.fields["namespace"]
			if ns == "" do ns = "Odin_Hot"
			is_pure := bp_attr.fields["pure"] == "true"
			pkg_name := (decl.file != nil && decl.file.pkg_name != "") ? decl.file.pkg_name : "hot_scripts"

			db.set(bp_store, entity, BpNode_GenComp{
				row = BpNodeRow{
					proc_name      = decl.name,
					wrapper_name   = fmt.tprintf("__bpwrap_%s", decl.name),
					pkg_alias      = alias,
					pkg_path       = decl.pkg_path,
					pkg_name       = pkg_name,
					import_path    = imp_path,
					rel_file       = gen_facts.decl_rel_path(decl),
					owner_root     = owner_root,
					display_title  = title,
					namespace_name = ns,
					doc_comment    = sig.doc_comment,
					is_pure        = is_pure,
					params         = params_dyn[:],
					results        = results_dyn[:],
				},
			})
		}
	}
	return true
}

_compute_component_schema_hash :: proc(w: ^db.World) -> u64 {
	decls := db.get_comps_DeclInfo()
	comps := db.get_comps(w, components_gen.Component_GenComp)
	if comps == nil do return 0xcbf29ce484222325

	sigs: [dynamic]string
	defer {
		for s in sigs do delete(s)
		delete(sigs)
	}

	m := db.all_of(db.r(decls), db.r(comps))
	defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		comp := db.get(comps, entity)
		sb := strings.builder_make()
		fmt.sbprintf(&sb, "%s.%s:", comp.pkg, decl.name)
		fields_to_hash := len(comp.schema_fields) > 0 ? comp.schema_fields : comp.field_types
		for ft in fields_to_hash {
			strings.write_string(&sb, ft)
			strings.write_byte(&sb, ';')
		}
		append(&sigs, strings.to_string(sb))
	}
	slice.sort(sigs[:])

	// Deterministic 64-bit FNV-1a hash
	h: u64 = 0xcbf29ce484222325
	for sig in sigs {
		for i in 0 ..< len(sig) {
			h ~= u64(sig[i])
			h *= 0x100000001b3
		}
	}
	if h == 0 do h = 1
	return h
}

_emit_hotscript_shim_decl :: proc(b: ^strings.Builder, hot_api_ident: string, fn_prefix: string, sc: HotScriptRow, gen_val: int) {
	fmt.sbprintf(b, "%s_%s_%s :: proc \"c\" (api: ^%s.Engine_Hot_API, self: %s.Hot_Entity, dt: f32, _frame: ^%s.Hot_Call_Frame) {{\n", fn_prefix, sc.pkg_alias, sc.proc_name, hot_api_ident, hot_api_ident, hot_api_ident)
	strings.write_string(b, "\t_ = _frame\n")
	fmt.sbprintf(b, "\tcontext = %s.make_script_context(api)\n", hot_api_ident)
	st_alias := sc.state_pkg_alias != "" ? sc.state_pkg_alias : sc.pkg_alias
	fmt.sbprintf(b, "\tst, sres := %s.state_v2_api(api, self, %s.%s, %q, %d)\n", hot_api_ident, st_alias, sc.state_type, sc.state_type, gen_val)
	strings.write_string(b, "\tif st == nil do return\n")
	if sc.reload_proc != "" {
		strings.write_string(b, "\tif sres.gen_advanced {\n")
		if sc.reload_has_migrated_flag {
			fmt.sbprintf(b, "\t\t%s.%s(st, sres.was_migrated)\n", sc.pkg_alias, sc.reload_proc)
		} else {
			fmt.sbprintf(b, "\t\t%s.%s(st)\n", sc.pkg_alias, sc.reload_proc)
		}
		strings.write_string(b, "\t}\n")
	} else {
		strings.write_string(b, "\t_ = sres\n")
	}
	switch sc.param_kind {
	case .State_Self_Dt:
		fmt.sbprintf(b, "\t%s.%s(st, self, dt)\n", sc.pkg_alias, sc.proc_name)
	case .Api_State_Self_Dt:
		fmt.sbprintf(b, "\t%s.%s(api, st, self, dt)\n", sc.pkg_alias, sc.proc_name)
	case .Api_State_Dt:
		strings.write_string(b, "\t_ = self\n")
		fmt.sbprintf(b, "\t%s.%s(api, st, dt)\n", sc.pkg_alias, sc.proc_name)
	case .Api_State_Self:
		strings.write_string(b, "\t_ = dt\n")
		fmt.sbprintf(b, "\t%s.%s(api, st, self)\n", sc.pkg_alias, sc.proc_name)
	case .Api_State_Only:
		strings.write_string(b, "\t_ = self\n\t_ = dt\n")
		fmt.sbprintf(b, "\t%s.%s(api, st)\n", sc.pkg_alias, sc.proc_name)
	case .State_Dt:
		strings.write_string(b, "\t_ = self\n")
		fmt.sbprintf(b, "\t%s.%s(st, dt)\n", sc.pkg_alias, sc.proc_name)
	case .State_Self:
		strings.write_string(b, "\t_ = dt\n")
		fmt.sbprintf(b, "\t%s.%s(st, self)\n", sc.pkg_alias, sc.proc_name)
	case .State_Only:
		strings.write_string(b, "\t_ = self\n\t_ = dt\n")
		fmt.sbprintf(b, "\t%s.%s(st)\n", sc.pkg_alias, sc.proc_name)
	}
	strings.write_string(b, "}\n\n")
}

_emit_hotevent_shim_decl :: proc(b: ^strings.Builder, hot_api_ident: string, fn_prefix: string, ev: HotEventRow) {
	fmt.sbprintf(b, "%s_%s_%s :: proc \"c\" (api: ^%s.Engine_Hot_API, self: %s.Hot_Entity, dt: f32, frame: ^%s.Hot_Call_Frame) {{\n", fn_prefix, ev.pkg_alias, ev.proc_name, hot_api_ident, hot_api_ident, hot_api_ident)
	fmt.sbprintf(b, "\tcontext = %s.make_script_context(api)\n", hot_api_ident)
	uses_self := false
	uses_ev := false
	uses_dt := false
	for r in ev.param_roles {
		#partial switch r {
		case .Self:  uses_self = true
		case .Event: uses_ev = true
		case .Dt:    uses_dt = true
		}
	}
	if !uses_self do strings.write_string(b, "\t_ = self\n")
	if !uses_dt   do strings.write_string(b, "\t_ = dt\n")
	if uses_ev {
		fmt.sbprintf(b, "\tev_val: %s.Hot_Gameplay_Event\n", hot_api_ident)
		strings.write_string(b, "\tif frame != nil {\n")
		strings.write_string(b, "\t\tif frame.input_count > 0 do ev_val.sender = frame.inputs[0].val_ent\n")
		strings.write_string(b, "\t\tif frame.input_count > 1 do ev_val.target = frame.inputs[1].val_ent\n")
		fmt.sbprintf(b, "\t\tif frame.input_count > 2 do ev_val.tag    = %s.Hot_Gameplay_Tag(frame.inputs[2].val_u32)\n", hot_api_ident)
		strings.write_string(b, "\t\tif frame.input_count > 3 do ev_val.vec    = frame.inputs[3].val_vec4\n")
		strings.write_string(b, "\t\tif frame.input_count > 4 do ev_val.flags  = frame.inputs[4].val_u32\n")
		strings.write_string(b, "\t}\n")
	} else {
		strings.write_string(b, "\t_ = frame\n")
	}
	fmt.sbprintf(b, "\t%s.%s(", ev.pkg_alias, ev.proc_name)
	for r, ri in ev.param_roles {
		if ri > 0 do strings.write_string(b, ", ")
		switch r {
		case .Api:   strings.write_string(b, "api")
		case .Self:  strings.write_string(b, "self")
		case .Event: strings.write_string(b, "ev_val")
		case .Dt:    strings.write_string(b, "dt")
		}
	}
	strings.write_string(b, ")\n}\n\n")
}

_emit_rigeval_shim_decl :: proc(b: ^strings.Builder, hot_eng_prefix: string, motion_ident: string, fn_prefix: string, re: RigEvalRow) {
	fmt.sbprintf(b, "%s_%s_%s :: proc(\n", fn_prefix, re.pkg_alias, re.proc_name)
	fmt.sbprintf(b, "\tentity:    %sTransform_Handle,\n", hot_eng_prefix)
	strings.write_string(b, "\tdt:        f32,\n")
	strings.write_string(b, "\ttime:      f32,\n")
	fmt.sbprintf(b, "\tframe:     ^%s.Control_Frame,\n", motion_ident)
	fmt.sbprintf(b, "\tpose:      ^%s.Pose_SOA,\n", motion_ident)
	strings.write_string(b, "\tuser_data: rawptr,\n")
	strings.write_string(b, ") {\n")
	uses_entity := false
	uses_dt := false
	uses_time := false
	uses_frame := false
	uses_pose := false
	uses_ud := false
	for r in re.param_roles {
		switch r {
		case .Entity_Transform, .Entity_Hot:
			uses_entity = true
		case .Dt:
			uses_dt = true
		case .Time:
			uses_time = true
		case .Frame:
			uses_frame = true
		case .Pose:
			uses_pose = true
		case .UserData:
			uses_ud = true
		}
	}
	if !uses_entity do strings.write_string(b, "\t_ = entity\n")
	if !uses_dt     do strings.write_string(b, "\t_ = dt\n")
	if !uses_time   do strings.write_string(b, "\t_ = time\n")
	if !uses_frame  do strings.write_string(b, "\t_ = frame\n")
	if !uses_pose   do strings.write_string(b, "\t_ = pose\n")
	if !uses_ud     do strings.write_string(b, "\t_ = user_data\n")
	fmt.sbprintf(b, "\t%s.%s(", re.pkg_alias, re.proc_name)
	for r, ri in re.param_roles {
		if ri > 0 do strings.write_string(b, ", ")
		switch r {
		case .Entity_Transform:
			strings.write_string(b, "entity")
		case .Entity_Hot:
			fmt.sbprintf(b, "%stransform_to_hot_entity(entity)", hot_eng_prefix)
		case .Dt:
			strings.write_string(b, "dt")
		case .Time:
			strings.write_string(b, "time")
		case .Frame:
			strings.write_string(b, "frame")
		case .Pose:
			strings.write_string(b, "pose")
		case .UserData:
			strings.write_string(b, "user_data")
		}
	}
	strings.write_string(b, ")\n}\n\n")
}

_emit_static_registration :: proc(
	w: ^db.World,
	out_path: string,
	pkg_name: string,
	engine_import: string,
	host_name: string,
	rows: []HotProcRow,
	bp_rows: []BpNodeRow,
	script_rows: []HotScriptRow,
	event_rows: []HotEventRow,
	rig_rows: []RigEvalRow,
	runnables: []gen_facts.Runnable_Pkg,
	schema_hash: u64,
) {
	seen_imports := make(map[string]string, context.temp_allocator)
	active_rows := make([dynamic]HotProcRow, context.temp_allocator)
	for r in rows {
		if !gen_facts.is_included_for_host(runnables, host_name, r.owner_root) do continue
		if host_name != "" && strings.has_suffix(r.rel_file, "vfx_sdf_showcase_scripts.odin") do continue
		seen_imports[r.pkg_alias] = r.import_path
		append(&active_rows, r)
	}

	active_bps := make([dynamic]BpNodeRow, context.temp_allocator)
	for bp in bp_rows {
		if !gen_facts.is_included_for_host(runnables, host_name, bp.owner_root) do continue
		if host_name != "" && strings.has_suffix(bp.rel_file, "vfx_sdf_showcase_scripts.odin") do continue
		append(&active_bps, bp)
	}

	active_scripts := make([dynamic]HotScriptRow, context.temp_allocator)
	for sc in script_rows {
		if !gen_facts.is_included_for_host(runnables, host_name, sc.owner_root) do continue
		if host_name != "" && strings.has_suffix(sc.rel_file, "vfx_sdf_showcase_scripts.odin") do continue
		seen_imports[sc.pkg_alias] = sc.import_path
		if sc.state_import_path != "" && sc.state_pkg_alias != "" {
			seen_imports[sc.state_pkg_alias] = sc.state_import_path
		}
		append(&active_scripts, sc)
	}

	active_events := make([dynamic]HotEventRow, context.temp_allocator)
	for ev in event_rows {
		if !gen_facts.is_included_for_host(runnables, host_name, ev.owner_root) do continue
		if host_name != "" && strings.has_suffix(ev.rel_file, "vfx_sdf_showcase_scripts.odin") do continue
		seen_imports[ev.pkg_alias] = ev.import_path
		append(&active_events, ev)
	}

	active_rig_evals := make([dynamic]RigEvalRow, context.temp_allocator)
	for re in rig_rows {
		if !gen_facts.is_included_for_host(runnables, host_name, re.owner_root) do continue
		if host_name != "" && strings.has_suffix(re.rel_file, "vfx_sdf_showcase_scripts.odin") do continue
		seen_imports[re.pkg_alias] = re.import_path
		append(&active_rig_evals, re)
	}

	aliases := make([dynamic]string, context.temp_allocator)
	for k in seen_imports do append(&aliases, k)
	slice.sort(aliases[:])

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	fmt.sbprintf(&b, "package %s\n\n", pkg_name)
	strings.write_string(&b, "// Code generated by hot_cartridge_gen. Do not edit.\n\n")
	strings.write_string(&b, "import \"base:runtime\"\n")
	if engine_import != "" {
		fmt.sbprintf(&b, "import __hot_eng \"%s\"\n", engine_import)
	}
	if len(active_bps) > 0 || len(active_scripts) > 0 || len(active_events) > 0 {
		strings.write_string(&b, "import __hot_api \"haati:engine/hot_api\"\n")
	}
	if len(active_rig_evals) > 0 {
		strings.write_string(&b, "import __motion \"haati:packages/motion\"\n")
	}
	for a in aliases {
		fmt.sbprintf(&b, "import %s \"%s\"\n", a, seen_imports[a])
	}
	strings.write_string(&b, "\n")

	for sc in active_scripts {
		_emit_hotscript_shim_decl(&b, "__hot_api", "_hotscript_static_shim", sc, 0)
	}
	for ev in active_events {
		_emit_hotevent_shim_decl(&b, "__hot_api", "_hotevent_static_shim", ev)
	}
	eng_prefix := engine_import != "" ? "__hot_eng." : ""
	for re in active_rig_evals {
		_emit_rigeval_shim_decl(&b, eng_prefix, "__motion", "_rigeval_static_shim", re)
	}

	strings.write_string(&b, "@(init)\n")
	strings.write_string(&b, "_register_static_hot_procs :: proc \"contextless\" () {\n")
	strings.write_string(&b, "\tcontext = runtime.default_context()\n")
	fmt.sbprintf(&b, "\t%shot_cartridge_set_boot_schema_hash(0x%016x)\n", eng_prefix, schema_hash)
	for r in active_rows {
		fmt.sbprintf(
			&b,
			"\t%shot_proc_register_static(%q, %s.%s, %q)\n",
			eng_prefix,
			r.proc_name,
			r.pkg_alias,
			r.proc_name,
			r.rel_file,
		)
	}
	for sc in active_scripts {
		fmt.sbprintf(
			&b,
			"\t%shot_proc_register_static(%q, _hotscript_static_shim_%s_%s, %q)\n",
			eng_prefix,
			sc.proc_name,
			sc.pkg_alias,
			sc.proc_name,
			sc.rel_file,
		)
	}
	for ev in active_events {
		fmt.sbprintf(
			&b,
			"\t%shot_proc_register_static(%q, _hotevent_static_shim_%s_%s, %q)\n",
			eng_prefix,
			ev.proc_name,
			ev.pkg_alias,
			ev.proc_name,
			ev.rel_file,
		)
		if ev.auto_global {
			fmt.sbprintf(
				&b,
				"\t%sgameplay_event_register_global_handler(%q, %q)\n",
				eng_prefix,
				ev.tag_prefix,
				ev.proc_name,
			)
		}
	}
	for re in active_rig_evals {
		fmt.sbprintf(
			&b,
			"\t__motion.motion_register_rig_eval_proc(%q, _rigeval_static_shim_%s_%s)\n",
			re.rig_name,
			re.pkg_alias,
			re.proc_name,
		)
	}
	for bp in active_bps {
		fmt.sbprintf(&b, "\t%shot_proc_register_sig_meta(__hot_api.Hot_Proc_Sig_Meta{{\n", eng_prefix)
		fmt.sbprintf(&b, "\t\tproc_name        = %q,\n", bp.wrapper_name)
		fmt.sbprintf(&b, "\t\tdisplay_title    = %q,\n", bp.display_title)
		fmt.sbprintf(&b, "\t\tnamespace_name   = %q,\n", bp.namespace_name)
		fmt.sbprintf(&b, "\t\tdoc_comment      = %q,\n", host_name != "" ? "" : bp.doc_comment)
		fmt.sbprintf(&b, "\t\tsource_proc_name = %q,\n", bp.proc_name)
		fmt.sbprintf(&b, "\t\tis_pure          = %s,\n", bp.is_pure ? "true" : "false")
		strings.write_string(&b, "\t\tpins             = []__hot_api.Hot_Proc_Pin_Meta{\n")
		for p in bp.params {
			if p.role != .User_Pin do continue
			fmt.sbprintf(
				&b,
				"\t\t\t{{name = %q, pin_type = .%s, is_output = false, by_ref = %s, default_f32 = %f, default_i64 = %d, default_bool = %s, custom_type = %q}},\n",
				p.name,
				p.hot_pin_name,
				p.by_ref ? "true" : "false",
				p.default_f32,
				p.default_i64,
				p.default_bool ? "true" : "false",
				p.custom_type,
			)
		}
		for r in bp.results {
			fmt.sbprintf(
				&b,
				"\t\t\t{{name = %q, pin_type = .%s, is_output = true, custom_type = %q}},\n",
				r.name,
				r.hot_pin_name,
				r.custom_type,
			)
		}
		strings.write_string(&b, "\t\t},\n")
		strings.write_string(&b, "\t})\n")
	}
	strings.write_string(&b, "}\n")

	db.emit(w, out_path, strings.to_string(b))
}

_bp_default_literal :: proc(p: BpNodeParam) -> string {
	switch p.odin_type {
	case "bool":
		return p.default_bool ? "true" : "false"
	case "i8", "i16", "i32", "int", "i64":
		if p.default_raw != "" {
			if _, ok := strconv.parse_i64(p.default_raw); ok do return p.default_raw
		}
		return fmt.tprintf("%d", p.default_i64)
	case "u8", "u16", "u32", "u64":
		if p.default_raw != "" {
			if _, ok := strconv.parse_u64(p.default_raw); ok do return p.default_raw
		}
		return fmt.tprintf("%d", max(p.default_i64, 0))
	case "f32", "f64":
		if p.default_raw != "" {
			if _, ok := strconv.parse_f64(p.default_raw); ok do return p.default_raw
		}
		return "0.0"
	case "[2]f32", "[3]f32", "[4]f32":
		tr := strings.trim_space(p.default_raw)
		if len(tr) >= 2 && tr[0] == '{' && tr[len(tr) - 1] == '}' {
			return tr
		}
		return "{}"
	case "quaternion128":
		return "quaternion(x = f32(0), y = f32(0), z = f32(0), w = f32(1))"
	case "cstring", "string":
		if p.default_raw != "" {
			return fmt.tprintf("%q", p.default_raw)
		}
		return `""`
	case "rawptr":
		return "nil"
	case "hot.Hot_Gameplay_Tag":
		return "hot.Hot_Gameplay_Tag(0)"
	}
	return "{}"
}

_emit_bp_node_wrappers :: proc(w: ^db.World, bp_rows: []BpNodeRow) {
	pkgs := make(map[string][dynamic]BpNodeRow, context.temp_allocator)
	pkg_order := make([dynamic]string, context.temp_allocator)
	for bp in bp_rows {
		list, exists := &pkgs[bp.pkg_path]
		if !exists {
			pkgs[bp.pkg_path] = make([dynamic]BpNodeRow, 0, 8, context.temp_allocator)
			list = &pkgs[bp.pkg_path]
			append(&pkg_order, bp.pkg_path)
		}
		append(list, bp)
	}
	slice.sort(pkg_order[:])

	// Remove stale `bp_nodes_wrappers_generated.odin` in any scanned hot_scripts dir
	// whose last `@(bp_node)` was removed.
	decls := db.get_comps_DeclInfo()
	seen_hs_dirs := make(map[string]bool, 8, context.temp_allocator)
	seen_hs_dirs["haati/hot_scripts"] = true
	if decls != nil {
		for &d in decls.rows[:db.comps_len(decls)] {
			if _, _, is_hs := _is_hot_script_pkg(d.pkg_path); is_hs {
				seen_hs_dirs[d.pkg_path] = true
			}
		}
	}
	for hs_dir in seen_hs_dirs {
		if hs_dir not_in pkgs {
			append(&_stale_bp_wrappers, fmt.aprintf("%s/bp_nodes_wrappers_generated.odin", hs_dir))
		}
	}
	if len(bp_rows) == 0 do return

	for pp in pkg_order {
		list := pkgs[pp]
		if len(list) == 0 do continue
		b := strings.builder_make()
		defer strings.builder_destroy(&b)

		fmt.sbprintf(&b, "package %s\n\n", list[0].pkg_name)
		strings.write_string(&b, "// Code generated by hot_cartridge_gen from @(bp_node) procs. Do not edit.\n\n")
		strings.write_string(&b, "import hot \"haati:engine/hot_api\"\n\n")

		for bp in list {
			strings.write_string(&b, "@(hot_proc)\n")
			fmt.sbprintf(
				&b,
				"%s :: proc \"c\" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, dt: f32, frame: ^hot.Hot_Call_Frame) {{\n",
				bp.wrapper_name,
			)
			strings.write_string(&b, "\tcontext = hot.make_script_context(api)\n")
			uses_self, uses_dt := false, false
			for p in bp.params {
				switch p.role {
				case .Ctx_API:
				case .Ctx_Self: uses_self = true
				case .Ctx_DT:   uses_dt = true
				case .User_Pin:
				}
			}
			if !uses_self do strings.write_string(&b, "\t_ = self\n")
			if !uses_dt   do strings.write_string(&b, "\t_ = dt\n")
			strings.write_string(&b, "\tif frame == nil do return\n")

			in_idx := 0
			call_args := make([dynamic]string, 0, len(bp.params), context.temp_allocator)
			_bp_slot_read_expr :: proc(p: BpNodeParam, idx: int) -> string {
				switch p.odin_type {
				case "f32":            return fmt.tprintf("hot.slot_read_f32(&frame.inputs[%d])", idx)
				case "f64":            return fmt.tprintf("hot.slot_read_f64(&frame.inputs[%d])", idx)
				case "i32":            return fmt.tprintf("hot.slot_read_int(&frame.inputs[%d])", idx)
				case "i64":            return fmt.tprintf("hot.slot_read_i64(&frame.inputs[%d])", idx)
				case "u8":             return fmt.tprintf("hot.slot_read_u8(&frame.inputs[%d])", idx)
				case "i8":             return fmt.tprintf("hot.slot_read_i8(&frame.inputs[%d])", idx)
				case "u16":            return fmt.tprintf("hot.slot_read_u16(&frame.inputs[%d])", idx)
				case "i16":            return fmt.tprintf("hot.slot_read_i16(&frame.inputs[%d])", idx)
				case "u32":            return fmt.tprintf("hot.slot_read_u32(&frame.inputs[%d])", idx)
				case "u64":            return fmt.tprintf("hot.slot_read_u64(&frame.inputs[%d])", idx)
				case "bool":           return fmt.tprintf("hot.slot_read_bool(&frame.inputs[%d])", idx)
				case "[2]f32":         return fmt.tprintf("hot.slot_read_vec2(&frame.inputs[%d])", idx)
				case "[3]f32":         return fmt.tprintf("hot.slot_read_vec3(&frame.inputs[%d])", idx)
				case "[4]f32":         return fmt.tprintf("hot.slot_read_vec4(&frame.inputs[%d])", idx)
				case "hot.Hot_Entity": return fmt.tprintf("hot.slot_read_entity(&frame.inputs[%d])", idx)
				case "rawptr":         return fmt.tprintf("hot.slot_read_rawptr(&frame.inputs[%d])", idx)
				case "cstring":        return fmt.tprintf("hot.slot_read_cstr_temp(api, &frame.inputs[%d])", idx)
				case "string":         return fmt.tprintf("hot.slot_read_string(&frame.inputs[%d])", idx)
				}
				return fmt.tprintf("frame.inputs[%d].%s", idx, p.slot_field)
			}
			Ref_WB :: struct {
				in_i:       int,
				fb:         string,
				slot_field: string,
				is_int:     bool,
				is_quat:    bool,
				is_struct:  bool,
				is_tag:     bool,
				is_str:     bool,
				is_cstr:    bool,
				odin_type:  string,
			}
			ref_writebacks := make([dynamic]Ref_WB, 0, 4, context.temp_allocator)
			for p in bp.params {
				switch p.role {
				case .Ctx_API:
					append(&call_args, "api")
				case .Ctx_Self:
					append(&call_args, "self")
				case .Ctx_DT:
					append(&call_args, "dt")
				case .User_Pin:
					def_lit := _bp_default_literal(p)
					if p.by_ref {
						fb_name := fmt.tprintf("_fb_%d", in_idx)
						ptr_name := fmt.tprintf("_ptr_%d", in_idx)
						if p.odin_type == "int" {
							fmt.sbprintf(&b, "\t_is_iref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && (frame.inputs[%d].pin_type == .Int || frame.inputs[%d].pin_type == .Int64))\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s: int = (%d < len(frame.inputs) && frame.input_count > %d) ? int(hot.slot_read_i64(&frame.inputs[%d])) : (%s)\n", fb_name, in_idx, in_idx, in_idx, def_lit)
							fmt.sbprintf(&b, "\t%s := &%s\n", ptr_name, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, slot_field = "val_i64", is_int = true})
						} else if p.odin_type == "quaternion128" {
							fmt.sbprintf(&b, "\t_is_qref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && (frame.inputs[%d].pin_type == .Quat || frame.inputs[%d].pin_type == .Vec4))\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t_qraw_%d := (!_is_qref_%d && %d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_quat(&frame.inputs[%d]) : [4]f32{{0, 0, 0, 1}}\n", in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s := quaternion(x = _qraw_%d.x, y = _qraw_%d.y, z = _qraw_%d.z, w = _qraw_%d.w)\n", fb_name, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s := _is_qref_%d ? cast(^quaternion128)frame.inputs[%d].ref_ptr : &%s\n", ptr_name, in_idx, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, slot_field = "val_quat", is_quat = true})
						} else if p.hot_pin_name == "Struct_Val" {
							fmt.sbprintf(&b, "\t%s: %s\n", fb_name, p.odin_type)
							fmt.sbprintf(&b, "\t_stref_%d := (%d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_ref_struct_typed(&frame.inputs[%d], %s, %q) : nil\n", in_idx, in_idx, in_idx, in_idx, p.odin_type, p.odin_type)
							fmt.sbprintf(&b, "\tif _stref_%d == nil && %d < len(frame.inputs) && frame.input_count > %d {{ if v, ok := hot.slot_read_struct(&frame.inputs[%d], %s, %q); ok {{ %s = v }} }}\n", in_idx, in_idx, in_idx, in_idx, p.odin_type, p.odin_type, fb_name)
							fmt.sbprintf(&b, "\t%s := _stref_%d != nil ? _stref_%d : &%s\n", ptr_name, in_idx, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, is_struct = true, odin_type = p.odin_type})
						} else if p.hot_pin_name == "Gameplay_Tag" {
							fmt.sbprintf(&b, "\t_is_tref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && (frame.inputs[%d].pin_type == .Gameplay_Tag || frame.inputs[%d].pin_type == .U32))\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s: hot.Hot_Gameplay_Tag = (!_is_tref_%d && %d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_tag(&frame.inputs[%d]) : hot.Hot_Gameplay_Tag(0)\n", fb_name, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s := _is_tref_%d ? hot.slot_ref_tag(&frame.inputs[%d]) : &%s\n", ptr_name, in_idx, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, is_tag = true})
						} else if p.odin_type == "string" {
							fmt.sbprintf(&b, "\t_is_sref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && (frame.inputs[%d].pin_type == .String || frame.inputs[%d].pin_type == .Asset) && frame.inputs[%d].byte_size == u32(size_of(string)))\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s: string = (!_is_sref_%d && %d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_string(&frame.inputs[%d]) : (%s)\n", fb_name, in_idx, in_idx, in_idx, in_idx, def_lit)
							fmt.sbprintf(&b, "\t%s := _is_sref_%d ? cast(^string)frame.inputs[%d].ref_ptr : &%s\n", ptr_name, in_idx, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, is_str = true})
						} else if p.odin_type == "cstring" {
							fmt.sbprintf(&b, "\t_is_csref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && (frame.inputs[%d].pin_type == .String || frame.inputs[%d].pin_type == .Asset) && frame.inputs[%d].byte_size != u32(size_of(string)))\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s: cstring = (!_is_csref_%d && %d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_cstr_temp(api, &frame.inputs[%d]) : (%s)\n", fb_name, in_idx, in_idx, in_idx, in_idx, def_lit)
							fmt.sbprintf(&b, "\t%s := _is_csref_%d ? cast(^cstring)frame.inputs[%d].ref_ptr : &%s\n", ptr_name, in_idx, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, is_cstr = true})
						} else {
							fmt.sbprintf(&b, "\t_is_ref_%d := (%d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].pass_mode == .By_Reference && frame.inputs[%d].ref_ptr != nil && frame.inputs[%d].pin_type == .%s)\n", in_idx, in_idx, in_idx, in_idx, in_idx, in_idx, p.hot_pin_name)
							fmt.sbprintf(&b, "\t%s: %s = (!_is_ref_%d && %d < len(frame.inputs) && frame.input_count > %d) ? %s : (%s)\n", fb_name, p.odin_type, in_idx, in_idx, in_idx, _bp_slot_read_expr(p, in_idx), def_lit)
							fmt.sbprintf(&b, "\t%s := _is_ref_%d ? cast(^%s)frame.inputs[%d].ref_ptr : &%s\n", ptr_name, in_idx, p.odin_type, in_idx, fb_name)
							append(&ref_writebacks, Ref_WB{in_i = in_idx, fb = fb_name, slot_field = p.slot_field})
						}
						append(&call_args, ptr_name)
					} else {
						arg_name := fmt.tprintf("_arg_%d", in_idx)
						if p.odin_type == "quaternion128" {
							fmt.sbprintf(&b, "\t_qraw_%d := (%d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_quat(&frame.inputs[%d]) : [4]f32{{0, 0, 0, 1}}\n", in_idx, in_idx, in_idx, in_idx)
							fmt.sbprintf(&b, "\t%s := quaternion(x = _qraw_%d.x, y = _qraw_%d.y, z = _qraw_%d.z, w = _qraw_%d.w)\n", arg_name, in_idx, in_idx, in_idx, in_idx)
						} else if p.odin_type == "int" {
							fmt.sbprintf(&b, "\t%s: int = (%d < len(frame.inputs) && frame.input_count > %d) ? int(hot.slot_read_i64(&frame.inputs[%d])) : (%s)\n", arg_name, in_idx, in_idx, in_idx, def_lit)
						} else if p.odin_type == "string" {
							fmt.sbprintf(&b, "\t%s: string = (%d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_string(&frame.inputs[%d]) : (%s)\n", arg_name, in_idx, in_idx, in_idx, def_lit)
						} else if p.odin_type == "cstring" {
							fmt.sbprintf(&b, "\t%s: cstring = (%d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_cstr_temp(api, &frame.inputs[%d]) : (%s)\n", arg_name, in_idx, in_idx, in_idx, def_lit)
						} else if p.hot_pin_name == "Gameplay_Tag" {
							fmt.sbprintf(&b, "\t%s: hot.Hot_Gameplay_Tag = (%d < len(frame.inputs) && frame.input_count > %d) ? hot.slot_read_tag(&frame.inputs[%d]) : hot.Hot_Gameplay_Tag(0)\n", arg_name, in_idx, in_idx, in_idx)
						} else if p.hot_pin_name == "Struct_Val" {
							fmt.sbprintf(&b, "\t%s: %s\n", arg_name, p.odin_type)
							fmt.sbprintf(&b, "\tif %d < len(frame.inputs) && frame.input_count > %d {{ if v, ok := hot.slot_read_struct(&frame.inputs[%d], %s, %q); ok {{ %s = v }} }}\n", in_idx, in_idx, in_idx, p.odin_type, p.odin_type, arg_name)
						} else {
							fmt.sbprintf(&b, "\t%s: %s = (%d < len(frame.inputs) && frame.input_count > %d) ? %s : (%s)\n", arg_name, p.odin_type, in_idx, in_idx, _bp_slot_read_expr(p, in_idx), def_lit)
						}
						append(&call_args, arg_name)
					}
					in_idx += 1
				}
			}

			arg_str := strings.join(call_args[:], ", ", context.temp_allocator)
			if len(bp.results) > 0 {
				res_names := make([dynamic]string, 0, len(bp.results), context.temp_allocator)
				for _, ri in bp.results {
					append(&res_names, fmt.tprintf("_res_%d", ri))
				}
				fmt.sbprintf(&b, "\t%s := %s(%s)\n", strings.join(res_names[:], ", ", context.temp_allocator), bp.proc_name, arg_str)
			} else {
				fmt.sbprintf(&b, "\t%s(%s)\n", bp.proc_name, arg_str)
			}

			for wb in ref_writebacks {
				if wb.is_int {
					fmt.sbprintf(&b, "\tif _is_iref_%d {{ if frame.inputs[%d].pin_type == .Int {{ (cast(^i32)frame.inputs[%d].ref_ptr)^ = i32(%s) }} else {{ (cast(^i64)frame.inputs[%d].ref_ptr)^ = i64(%s) }} }}\n", wb.in_i, wb.in_i, wb.in_i, wb.fb, wb.in_i, wb.fb)
					fmt.sbprintf(&b, "\tif !_is_iref_%d && %d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].ref_ptr == nil {{ if frame.inputs[%d].pin_type == .Int {{ frame.inputs[%d].val_int = i32(%s) }} else {{ frame.inputs[%d].val_i64 = i64(%s) }} }}\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb, wb.in_i, wb.fb)
				} else if wb.is_quat {
					fmt.sbprintf(&b, "\tif !_is_qref_%d && %d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].ref_ptr == nil do frame.inputs[%d].val_quat = [4]f32{{%s.x, %s.y, %s.z, %s.w}}\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb, wb.fb, wb.fb, wb.fb)
				} else if wb.is_struct {
					fmt.sbprintf(&b, "\tif _stref_%d == nil && %d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].ref_ptr == nil do hot.slot_write_struct(api, &frame.inputs[%d], &%s, %q)\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb, wb.odin_type)
				} else if wb.is_tag {
					fmt.sbprintf(&b, "\tif !_is_tref_%d && %d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].ref_ptr == nil do frame.inputs[%d].val_u32 = u32(%s)\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb)
				} else if wb.is_str {
					fmt.sbprintf(&b, "\tif %d < len(frame.inputs) && frame.input_count > %d && !_is_sref_%d do hot.slot_write_string_ref(api, &frame.inputs[%d], %s)\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb)
				} else if wb.is_cstr {
					fmt.sbprintf(&b, "\tif %d < len(frame.inputs) && frame.input_count > %d && !_is_csref_%d do hot.slot_write_string_ref(api, &frame.inputs[%d], string(%s))\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.fb)
				} else {
					fmt.sbprintf(&b, "\tif !_is_ref_%d && %d < len(frame.inputs) && frame.input_count > %d && frame.inputs[%d].ref_ptr == nil do frame.inputs[%d].%s = %s\n", wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.in_i, wb.slot_field, wb.fb)
				}
			}

			fmt.sbprintf(&b, "\tframe.output_count = %d\n", len(bp.results))
			for r, ri in bp.results {
				fmt.sbprintf(&b, "\tif %d < len(frame.outputs) {{\n", ri)
				fmt.sbprintf(&b, "\t\tframe.outputs[%d].pin_type = .%s\n", ri, r.hot_pin_name)
				fmt.sbprintf(&b, "\t\tframe.outputs[%d].pass_mode = .Copy_Value\n", ri)
				if r.odin_type == "quaternion128" {
					fmt.sbprintf(&b, "\t\tframe.outputs[%d].val_quat = [4]f32{{_res_%d.x, _res_%d.y, _res_%d.z, _res_%d.w}}\n", ri, ri, ri, ri, ri)
				} else if r.odin_type == "int" {
					fmt.sbprintf(&b, "\t\tframe.outputs[%d].val_i64 = i64(_res_%d)\n", ri, ri)
				} else if r.odin_type == "string" {
					fmt.sbprintf(&b, "\t\thot.slot_write_string_alloc(api, &frame.outputs[%d], _res_%d)\n", ri, ri)
				} else if r.odin_type == "cstring" {
					fmt.sbprintf(&b, "\t\thot.slot_write_cstring(&frame.outputs[%d], _res_%d)\n", ri, ri)
				} else if r.hot_pin_name == "Gameplay_Tag" {
					fmt.sbprintf(&b, "\t\tframe.outputs[%d].val_u32 = u32(_res_%d)\n", ri, ri)
				} else if r.hot_pin_name == "Struct_Val" {
					fmt.sbprintf(&b, "\t\thot.slot_write_struct(api, &frame.outputs[%d], &_res_%d, %q)\n", ri, ri, r.odin_type)
				} else {
					fmt.sbprintf(&b, "\t\tframe.outputs[%d].%s = _res_%d\n", ri, r.slot_field, ri)
				}
				strings.write_string(&b, "\t}\n")
			}
			strings.write_string(&b, "}\n\n")
		}

		out_file := fmt.tprintf("%s/bp_nodes_wrappers_generated.odin", pp)
		db.emit(w, out_file, strings.to_string(b))
	}
}

generate :: proc(w: ^db.World) -> bool {
	store        := db.get_comps(w, HotProc_GenComp)
	bp_store     := db.get_comps(w, BpNode_GenComp)
	script_store := db.get_comps(w, HotScript_GenComp)
	reload_store := db.get_comps(w, HotReload_GenComp)
	event_store  := db.get_comps(w, HotEvent_GenComp)
	rig_store    := db.get_comps(w, RigEval_GenComp)

	rows: [dynamic]HotProcRow
	defer delete(rows)
	bp_rows: [dynamic]BpNodeRow
	defer delete(bp_rows)
	script_rows: [dynamic]HotScriptRow
	defer delete(script_rows)
	reload_rows: [dynamic]HotReloadRow
	defer delete(reload_rows)
	event_rows: [dynamic]HotEventRow
	defer delete(event_rows)
	rig_rows: [dynamic]RigEvalRow
	defer delete(rig_rows)

	if store != nil {
		for i in 0 ..< db.comps_len(store) {
			e := db.get_entity(store, i)
			append(&rows, db.get(store, e).row)
		}
	}
	if bp_store != nil {
		for i in 0 ..< db.comps_len(bp_store) {
			e := db.get_entity(bp_store, i)
			bp := db.get(bp_store, e).row
			append(&bp_rows, bp)
			append(&rows, HotProcRow{
				proc_name   = bp.wrapper_name,
				pkg_alias   = bp.pkg_alias,
				import_path = bp.import_path,
				rel_file    = bp.rel_file,
				owner_root  = bp.owner_root,
			})
		}
	}
	if reload_store != nil {
		for i in 0 ..< db.comps_len(reload_store) {
			e := db.get_entity(reload_store, i)
			append(&reload_rows, db.get(reload_store, e).row)
		}
	}
	if script_store != nil {
		for i in 0 ..< db.comps_len(script_store) {
			e := db.get_entity(script_store, i)
			sc := db.get(script_store, e).row
			for rl in reload_rows {
				if rl.pkg_path == sc.pkg_path && rl.state_type == sc.state_type {
					sc.reload_proc              = rl.proc_name
					sc.reload_has_migrated_flag = rl.has_migrated_flag
					break
				}
			}
			append(&script_rows, sc)
		}
	}

	if event_store != nil {
		for i in 0 ..< db.comps_len(event_store) {
			e := db.get_entity(event_store, i)
			append(&event_rows, db.get(event_store, e).row)
		}
	}
	if rig_store != nil {
		for i in 0 ..< db.comps_len(rig_store) {
			e := db.get_entity(rig_store, i)
			append(&rig_rows, db.get(rig_store, e).row)
		}
	}

	slice.sort_by(rows[:], proc(a, b: HotProcRow) -> bool {
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_alias < b.pkg_alias
	})
	slice.sort_by(bp_rows[:], proc(a, b: BpNodeRow) -> bool {
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_path < b.pkg_path
	})
	slice.sort_by(script_rows[:], proc(a, b: HotScriptRow) -> bool {
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_alias < b.pkg_alias
	})
	slice.sort_by(event_rows[:], proc(a, b: HotEventRow) -> bool {
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_alias < b.pkg_alias
	})
	slice.sort_by(rig_rows[:], proc(a, b: RigEvalRow) -> bool {
		if a.rig_name != b.rig_name do return a.rig_name < b.rig_name
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_alias < b.pkg_alias
	})

	_emit_bp_node_wrappers(w, bp_rows[:])

	schema_hash := _compute_component_schema_hash(w)
	runnables := gen_facts.runnable_packages(w)
	defer delete(runnables)

	// 1. Central registration (imported by editor & core tests)
	_emit_static_registration(
		w,
		"haati/engine/registration/hot_procs_generated.odin",
		"registration",
		"haati:engine",
		"",
		rows[:],
		bp_rows[:],
		script_rows[:],
		event_rows[:],
		rig_rows[:],
		runnables[:],
		schema_hash,
	)

	// 2. Per-runnable-package registration (`packages/app`, etc.)
	for rpkg in runnables {
		_emit_static_registration(
			w,
			fmt.tprintf("%s/hot_procs_generated.odin", rpkg.path),
			rpkg.name,
			"haati:engine",
			rpkg.name,
			rows[:],
			bp_rows[:],
			script_rows[:],
			event_rows[:],
			rig_rows[:],
			runnables[:],
			schema_hash,
		)
	}

	return true
}
