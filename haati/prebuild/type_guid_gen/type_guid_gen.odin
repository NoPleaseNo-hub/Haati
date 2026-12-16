package type_guid_gen

// type_guid_gen: ECS prebuild generator.
//
//   provide  - query {DeclInfo}, recognise @typ_guid structs/unions (tag with
//              TypeGuid_GenComp) and @cleanup-annotated procs in package engine
//              (tag with Cleanup_GenComp).
//   generate - query the tags, sort, build the four generated files, emit them.
//
// String-building output is identical to the previous collect/generate version.

import "core:fmt"
import "core:slice"
import "core:strings"
import "../gen_core"
import db "../gen_db"
import "../gen_facts"

CreateAssetMenuData :: struct {
	file_name: string,
	menu_name: string,
	order:     int,
	origin:    string,
}

// TypeGuid_GenComp marks a DeclInfo entity as a @typ_guid struct/union. The type
// name lives on the entity's DeclInfo; pkg_name is derived from DeclInfo.pkg_path.
TypeGuid_GenComp :: struct {
	pkg_name:         string,
	pkg_path:         string, // scan path; "" for synthetic types
	guid:             string,
	has_reset:        bool,
	has_cleanup:      bool,
	has_on_validate:  bool,
	create_file_name: string,
	create_menu_name: string,
	create_order:     int,
	// Where the nested menu_assets_create was declared, rendered by
	// gen_facts.attr_origin. Emitted into the Assets/Create menu registration
	// and shown in the item's tooltip with debug tooltips on.
	create_origin:    string,
}

// Cleanup_GenComp marks a DeclInfo entity as an @cleanup-annotated proc (engine pkg).
Cleanup_GenComp :: struct {
	target_type: string,
	priority:    int,
}

// TypeGuid_GenComp and Cleanup_GenComp are provided into the central registry (see
// provide); any generator can query them by type via get_comps.

// Synthetic types provided by sibling modules (e.g. TweenUnion from tween_gen):
// types the generator emits that have no source declaration. Kept as a plain
// module-local list rather than entities, so they never appear in the {decls}
// views that providers iterate.
@(private) _synthetic: [dynamic]_TypeGuidRow

@(init)
_register :: proc "contextless" () {
	db.provider("type_guid/provide", provide)
	db.generator("type_guid/generate", generate)
}

// provide_synthetic lets a sibling module register a type it emits as a
// typ_guid type. Called from that module's provider (Provide stage).
provide_synthetic :: proc(w: ^db.World, name, pkg_name, guid: string) -> bool {
	append(&_synthetic, _TypeGuidRow{pkg_name = pkg_name, type_name = name, guid = guid})
	return true
}

// `decl` supplies the file and line the origin string names — the create-asset
// menu item is hoverable UI, so it carries where it was declared.
_has_typ_guid_attr :: proc(attr_set: ^gen_facts.Attrs_GenComp, decl: ^db.DeclInfo) -> (guid: string, makeProcName: string, create: CreateAssetMenuData, has_create_menu: bool, found: bool) {
	args, ok := gen_facts.attr_find(attr_set, "typ_guid")
	if !ok do return "", "", {}, false, false

	guid = args.fields["guid"]
	makeProcName = args.fields["makeProcName"]

	create = {}
	if menu, menu_ok := gen_facts.attr_nested(args, "menu_assets_create"); menu_ok {
		has_create_menu = true
		create.file_name = menu.fields["file_name"]
		create.menu_name = menu.fields["menu_name"]
		create.order = gen_facts.attr_int(menu, "order")
		create.origin = gen_facts.attr_origin(menu, gen_facts.decl_rel_path(decl), decl.decl.pos.line, decl.name)
	}
	return guid, makeProcName, create, has_create_menu, guid != ""
}

_parse_cleanup_attr :: proc(attr_set: ^gen_facts.Attrs_GenComp) -> (target_type: string, priority: int, found: bool) {
	args, ok := gen_facts.attr_find(attr_set, "cleanup")
	if !ok do return "", 0, false
	tt := gen_facts.attr_keyname(args, "type")
	if tt == "" do return "", 0, false
	return tt, gen_facts.attr_int(args, "priority"), true
}

_is_editor_pkg_path :: proc(pkg_path: string) -> bool {
	return pkg_path == "haati/editor" ||
		strings.has_prefix(pkg_path, "haati/editor/") ||
		pkg_path == "haati/engine_editor" ||
		strings.has_prefix(pkg_path, "haati/engine_editor/") ||
		strings.has_suffix(pkg_path, "/editor") ||
		strings.contains(pkg_path, "/editor/")
}

provide :: proc(w: ^db.World) -> bool {
	guids    := db.get_or_create_comps(w, TypeGuid_GenComp)
	cleanups := db.get_or_create_comps(w, Cleanup_GenComp)

	decls   := db.get_comps_DeclInfo()
	structs := db.get_comps(w, gen_facts.Struct_GenComp) // struct OR union
	procs   := db.get_comps(w, gen_facts.Proc_GenComp)
	attrs   := db.get_comps(w, gen_facts.Attrs_GenComp)

	m := db.all_of(db.r(decls), db.r(attrs)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		// The DECLARED package name: generated references are
		// <pkg_name>.<type>, and subpackages declare tween_editor-style names
		// that differ from their folder ("editor").
		pkg_name := decl.pkg.name
		attr_set := db.get(attrs, entity)

		// @typ_guid structs/unions. Editor subpackages are excluded: their
		// types can't be referenced from the app-side registration file.
		type_name := decl.name
		if type_name != "" && db.has(structs, entity) && !_is_editor_pkg_path(decl.pkg_path) {
			guid, make_proc, create, has_create_menu, found := _has_typ_guid_attr(attr_set, decl)
			if !found {
				_, is_comp := gen_facts.attr_find(attr_set, "component")
				_, is_pool := gen_facts.attr_find(attr_set, "poolable")
				if is_comp || is_pool {
					// Auto-derive a deterministic 128-bit UUID if @(typ_guid) was omitted on a @(component) struct.
					// Uses two domain-separated FNV-1a64 hashes with the true FNV-1a64 prime (1099511628211).
					FNV_PRIME :: u64(1099511628211)
					h1: u64 = 14695981039346656037
					h2: u64 = 14695981039346656037 ~ 0x9e3779b97f4a7c15
					seed := fmt.tprintf("%s.%s", pkg_name, type_name)
					for b_ch in transmute([]u8)seed {
						h1 = (h1 ~ u64(b_ch)) * FNV_PRIME
						h2 = (h2 ~ u64(b_ch)) * FNV_PRIME
					}
					h2 = (h2 ~ u64(0xFF)) * FNV_PRIME
					guid = fmt.aprintf(
						"%08x-%04x-4%03x-8%03x-%012x",
						u32(h1 & 0xffffffff),
						u16((h1 >> 32) & 0xffff),
						u16((h1 >> 48) & 0x0fff),
						u16(h2 & 0x0fff),
						u64((h2 >> 16) & 0xffffffffffff),
					)
					found = true
				}
			}
			if found {
				if make_proc != "" {
					fmt.eprintf("type_guid_gen: %s.%s: makeProcName is gone, write reset_%s next to the type for its defaults (docs/Components.md)\n", pkg_name, type_name, type_name)
					return false
				}
				// The lifecycle procs, by name in the type's own file
				// (docs/Components.md, "Lifecycle procs").
				reset_name       := strings.concatenate({"reset_",       type_name})
				cleanup_name     := strings.concatenate({"cleanup_",     type_name})
				on_validate_name := strings.concatenate({"on_validate_", type_name})
				tag := TypeGuid_GenComp{
					pkg_name        = pkg_name,
					pkg_path        = decl.pkg_path,
					guid            = guid,
					has_reset       = gen_core.PkgHasProc(decl.pkg, decl.file, reset_name),
					has_cleanup     = gen_core.PkgHasProc(decl.pkg, decl.file, cleanup_name),
					has_on_validate = gen_core.PkgHasProc(decl.pkg, decl.file, on_validate_name),
				}
				delete(reset_name)
				delete(cleanup_name)
				delete(on_validate_name)
				if has_create_menu {
					tag.create_file_name = create.file_name
					if tag.create_file_name == "" do tag.create_file_name = strings.concatenate({type_name, ".asset"})
					tag.create_menu_name = create.menu_name
					if tag.create_menu_name == "" do tag.create_menu_name = type_name
					tag.create_order = create.order
					tag.create_origin = create.origin
				}
				db.set(guids, entity, tag)
			}
		}

		// @cleanup procs, only in package engine.
		if pkg_name == "engine" && db.has(procs, entity) {
			if tt, pr, ok := _parse_cleanup_attr(attr_set); ok {
				db.set(cleanups, entity, Cleanup_GenComp{target_type = tt, priority = pr})
			}
		}
	}
	return true
}

// _TypeGuidRow mirrors the old TypeGuidEntry the generate body consumed.
_TypeGuidRow :: struct {
	pkg_name:         string,
	pkg_path:         string,
	type_name:        string,
	guid:             string,
	has_reset:        bool,
	has_cleanup:      bool,
	has_on_validate:  bool,
	create_file_name: string,
	create_menu_name: string,
	create_order:     int,
	create_origin:    string,
	tid_expr:         string,
}

_CleanupRow :: struct {
	target_type: string,
	proc_name:   string,
	priority:    int,
}

_ensure_string_type_key :: proc(entries: ^[dynamic]_TypeGuidRow) {
	for e in entries {
		if e.type_name == "string" do return
	}
	append(
		entries,
		_TypeGuidRow{
			pkg_name  = "engine",
			type_name = "string",
			guid      = "c4f0a1b2-3d5e-6f7a-8b9c-0d1e2f3a4b5c",
			tid_expr  = "string",
		},
	)
}

generate :: proc(w: ^db.World) -> bool {
	entries: [dynamic]_TypeGuidRow
	defer delete(entries)
	cleanup_bindings: [dynamic]_CleanupRow
	defer delete(cleanup_bindings)

	decls := db.get_comps_DeclInfo()

	// Real declarations: type name comes from the DeclInfo entity.
	{
		guids := db.get_comps(w, TypeGuid_GenComp)
		m := db.all_of(db.r(decls), db.r(guids)); defer db.matcher_destroy(&m)
		for entity in db.matched(w, &m) {
			decl := db.get(decls, entity)
			guid := db.get(guids, entity)
			append(&entries, _TypeGuidRow{
				pkg_name         = guid.pkg_name,
				pkg_path         = guid.pkg_path,
				type_name        = decl.name,
				guid             = guid.guid,
				has_reset        = guid.has_reset,
				has_cleanup      = guid.has_cleanup,
				has_on_validate  = guid.has_on_validate,
				create_file_name = guid.create_file_name,
				create_menu_name = guid.create_menu_name,
				create_order     = guid.create_order,
				create_origin    = guid.create_origin,
			})
		}
	}

	// Synthetic types provided by sibling modules (e.g. TweenUnion from tween_gen).
	for r in _synthetic {
		append(&entries, r)
	}
	defer clear(&_synthetic)

	{
		cleanups := db.get_comps(w, Cleanup_GenComp)
		m := db.all_of(db.r(decls), db.r(cleanups)); defer db.matcher_destroy(&m)
		for entity in db.matched(w, &m) {
			decl := db.get(decls, entity)
			cleanup := db.get(cleanups, entity)
			append(&cleanup_bindings, _CleanupRow{
				target_type = cleanup.target_type,
				proc_name   = decl.name,
				priority    = cleanup.priority,
			})
		}
	}

	// Old collect_finalize: ensure string key, then sort deterministically.
	// Real declarations (pkg_path != "") MUST sort before synthetic rows (pkg_path == "")
	// so dedup keeps the real declaration's pkg_path, import, and lifecycle hooks.
	_ensure_string_type_key(&entries)
	slice.sort_by(entries[:], proc(a, b: _TypeGuidRow) -> bool {
		if a.type_name != b.type_name do return a.type_name < b.type_name
		a_real := a.pkg_path != ""
		b_real := b.pkg_path != ""
		if a_real != b_real do return a_real
		if a.pkg_path != b.pkg_path do return a.pkg_path < b.pkg_path
		if a.pkg_name != b.pkg_name do return a.pkg_name < b.pkg_name
		return a.guid < b.guid
	})

	// A synthetic type (e.g. TweenUnion, emitted by tween_gen) can be present
	// BOTH as a TypeGuid_GenComp a sibling module attached AND as a real decl parsed
	// from the previously-generated file on disk in the SAME package.
	// Deduplicate only same-package duplicates (merging metadata); fail loudly on cross-package type name collisions!
	dedup: [dynamic]_TypeGuidRow
	defer delete(dedup)
	for e in entries {
		if len(dedup) > 0 && dedup[len(dedup) - 1].type_name == e.type_name {
			prev := &dedup[len(dedup) - 1]
			same_pkg_synthetic := (prev.pkg_path == "" || e.pkg_path == "") && (prev.pkg_name == "" || e.pkg_name == "" || prev.pkg_name == e.pkg_name)
			if prev.pkg_path == e.pkg_path || same_pkg_synthetic {
				if prev.pkg_path == "" && e.pkg_path != "" {
					prev.pkg_path = e.pkg_path
				}
				if prev.pkg_name == "" && e.pkg_name != "" {
					prev.pkg_name = e.pkg_name
				}
				if prev.guid == "" && e.guid != "" {
					prev.guid = e.guid
				}
				if prev.tid_expr == "" && e.tid_expr != "" {
					prev.tid_expr = e.tid_expr
				}
				prev.has_reset = prev.has_reset || e.has_reset
				prev.has_cleanup = prev.has_cleanup || e.has_cleanup
				prev.has_on_validate = prev.has_on_validate || e.has_on_validate
				if prev.create_menu_name == "" && e.create_menu_name != "" {
					prev.create_file_name = e.create_file_name
					prev.create_menu_name = e.create_menu_name
					prev.create_order = e.create_order
					prev.create_origin = e.create_origin
				}
				continue
			}
			fmt.eprintfln(
				"type_guid_gen: duplicate TypeKey name %q across packages %q and %q — rename one type to avoid silent collision",
				e.type_name, prev.pkg_path, e.pkg_path,
			)
			return false
		}
		append(&dedup, e)
	}
	clear(&entries)
	append(&entries, ..dedup[:])

	// Reject duplicate GUIDs across distinct types so the runtime GUID->type table never silently overwrites.
	seen_guids := make(map[string]string, len(entries), context.temp_allocator)
	for e in entries {
		gl := strings.to_lower(e.guid, context.temp_allocator)
		if prev_type, exists := seen_guids[gl]; exists {
			fmt.eprintfln(
				"type_guid_gen: duplicate GUID %q shared by %q and %q — each type must have a unique GUID",
				e.guid, prev_type, e.type_name,
			)
			return false
		}
		seen_guids[gl] = e.type_name
	}
	slice.sort_by(cleanup_bindings[:], proc(a, b: _CleanupRow) -> bool {
		if a.target_type != b.target_type do return a.target_type < b.target_type
		if a.priority != b.priority do return a.priority < b.priority
		return a.proc_name < b.proc_name
	})

	if !_generate_type_key(entries[:], w) do return false
	if !_generate_type_procs(entries[:], cleanup_bindings[:], w) do return false
	if !_generate_type_registration(entries[:], w) do return false
	if !_generate_create_asset_menus(entries[:], w) do return false
	return true
}

_generate_type_key :: proc(entries: []_TypeGuidRow, w: ^db.World) -> bool {
	// TypeKey is core vocabulary (moonhug:engine/core): packages index by it
	// without importing the engine. The __Guid globals stay in package engine —
	// Odin aliases types and procs but not variables, and both packages and
	// generated registrations reference them as engine.<T>__Guid.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "package core\n\n")
		strings.write_string(&b, "// Code generated by type_guid_gen. Do not edit.\n\n")
		strings.write_string(&b, "TypeKey :: enum u16 {\n")
		for e in entries {
			fmt.sbprintf(&b, "\t%s,\n", e.type_name)
		}
		strings.write_string(&b, "}\n\n")
		strings.write_string(&b, "INVALID_TYPE_KEY :: TypeKey(max(u16))\n")
		db.emit(w, "haati/engine/core/type_key_generated.odin", strings.to_string(b))
	}
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "package engine\n\n")
		strings.write_string(&b, "import \"core:encoding/uuid\"\n\n")
		strings.write_string(&b, "// Code generated by type_guid_gen. Do not edit.\n\n")
		strings.write_string(&b, "UUID_NIL :: uuid.Identifier{};\n")
		for e in entries {
			fmt.sbprintf(&b, "%s__Guid := uuid.read(%q) or_else UUID_NIL\n", e.type_name, e.guid)
		}
		db.emit(w, "haati/engine/type_key_generated.odin", strings.to_string(b))
	}
	return true
}

_PACKAGES_PREFIX :: "haati/packages/"

// register_type_guids copies (docs/Plugins.md): one in the shared
// `registration` package (ALL types — imported by the editor and the tests
// bootstrap, which must work with zero runnable packages), plus one INSIDE
// each runnable package (its own types + engine + library packages; other
// runnable packages are separate programs and excluded). Hosts get their own
// copy because a shared package importing the host would cycle.
_generate_type_registration :: proc(entries: []_TypeGuidRow, w: ^db.World) -> bool {
	runnables := gen_facts.runnable_packages(w)
	defer delete(runnables)

	_write_registration(entries, w, "registration", "haati/engine/registration", "..", "", runnables[:])
	for host in runnables {
		_write_registration(entries, w, host.name, host.path, "haati:engine", host.name, runnables[:])
	}
	return true
}

// host_name == "" writes the shared all-types package.
_write_registration :: proc(entries: []_TypeGuidRow, w: ^db.World, pkg_name, out_dir, engine_rel, host_name: string, runnables: []gen_facts.Runnable_Pkg) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	fmt.sbprintf(&b, "package %s\n\n", pkg_name)
	fmt.sbprintf(&b, "import \"%s\"\n", engine_rel)
	strings.write_string(&b, "import \"core:sync\"\n")
	// Types declared by installed packages or engine subpackages are reached
	// through the haati: collection. Import path comes from the pkg_path —
	// subpackages (foo/util) live below their folder name — with the
	// declared package name as the alias. The runnable host itself never
	// self-imports; its own types and lifecycle procs are emitted unqualified.
	_Pkg_Import :: struct {
		name: string,
		path: string,
	}
	pkg_imports: [dynamic]_Pkg_Import
	defer delete(pkg_imports)
	for e in entries {
		owner_root := gen_facts.package_root(e.pkg_path, e.pkg_name)
		if !gen_facts.is_included_for_host(runnables, host_name, owner_root) do continue
		if e.pkg_path == "" || e.pkg_path == "haati/engine" || !strings.has_prefix(e.pkg_path, "haati/") do continue
		if e.pkg_name == host_name || e.pkg_name == "engine" do continue
		found := false
		for p in pkg_imports do if p.name == e.pkg_name { found = true; break }
		if !found do append(&pkg_imports, _Pkg_Import{name = e.pkg_name, path = e.pkg_path})
	}
	slice.sort_by(pkg_imports[:], proc(a, b: _Pkg_Import) -> bool {
		return a.name < b.name
	})
	for p in pkg_imports {
		fmt.sbprintf(&b, "import %s \"haati:%s\"\n", p.name, p.path[len("haati/"):])
	}
	strings.write_string(&b, "\n")
	strings.write_string(&b, "// Code generated by type_guid_gen. Do not edit.\n\n")
	strings.write_string(&b, "@(private)\n")
	strings.write_string(&b, "_register_type_guids_once: sync.Once\n\n")
	strings.write_string(&b, "register_type_guids :: proc() {\n")
	strings.write_string(&b, "\tsync.once_do(&_register_type_guids_once, proc() {\n")
	for e in entries {
		owner_root := gen_facts.package_root(e.pkg_path, e.pkg_name)
		if !gen_facts.is_included_for_host(runnables, host_name, owner_root) do continue
		is_self := host_name != "" && e.pkg_name == host_name
		type_arg := is_self ? e.type_name : fmt.tprintf("%s.%s", e.pkg_name, e.type_name)
		if e.tid_expr != "" {
			type_arg = e.tid_expr
		}
		fmt.sbprintf(&b, "\t\tengine.register_type_with_key(%s, engine.%s__Guid, engine.TypeKey.%s)\n", type_arg, e.type_name, e.type_name)
	}
	// The lifecycle tables, engine types first (type_procs_generated.odin),
	// then the package types'. Here, not in w_init: a type's procs exist as
	// soon as its key does.
	strings.write_string(&b, "\t\tengine.__type_resets_init()\n")
	strings.write_string(&b, "\t\tengine.__type_cleanups_init()\n")
	strings.write_string(&b, "\t\tengine.__type_on_validates_init()\n")
	for e in entries {
		owner_root := gen_facts.package_root(e.pkg_path, e.pkg_name)
		if !gen_facts.is_included_for_host(runnables, host_name, owner_root) || e.pkg_name == "engine" do continue
		is_self := host_name != "" && e.pkg_name == host_name
		t := is_self ? e.type_name : fmt.tprintf("%s.%s", e.pkg_name, e.type_name)
		qual_prefix := is_self ? "" : fmt.tprintf("%s.", e.pkg_name)
		if e.has_reset {
			fmt.sbprintf(&b, "\t\tengine.type_register_reset(engine.TypeKey.%s, proc(ptr: rawptr) {{ %sreset_%s(cast(^%s)ptr) }})\n", e.type_name, qual_prefix, e.type_name, t)
		}
		if e.has_cleanup {
			fmt.sbprintf(&b, "\t\tengine.type_register_cleanup(engine.TypeKey.%s, proc(ptr: rawptr) {{ %scleanup_%s(cast(^%s)ptr) }})\n", e.type_name, qual_prefix, e.type_name, t)
		}
		if e.has_on_validate {
			fmt.sbprintf(&b, "\t\tengine.type_register_on_validate(engine.TypeKey.%s, proc(ptr: rawptr) {{ %son_validate_%s(cast(^%s)ptr) }})\n", e.type_name, qual_prefix, e.type_name, t)
		}
	}
	strings.write_string(&b, "\t})\n")
	strings.write_string(&b, "}\n")

	db.emit(w, fmt.tprintf("%s/type_registration_generated.odin", out_dir), strings.to_string(b))
}

_generate_create_asset_menus :: proc(entries: []_TypeGuidRow, w: ^db.World) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "package editor\n\n")
	strings.write_string(&b, "import \"../engine\"\n")
	strings.write_string(&b, "import \"../engine/serialization\"\n")
	strings.write_string(&b, "import \"haati:engine_editor/asset_pipeline\"\n")
	strings.write_string(&b, "import file_exp \"haati:editor/file_explorer\"\n")
	strings.write_string(&b, "import \"menu\"\n\n")
	strings.write_string(&b, "// Code generated by type_guid_gen. Do not edit.\n\n")

	for e in entries {
		if e.create_menu_name == "" do continue
		fmt.sbprintf(&b, "__create_asset__%s :: proc() ", e.type_name)
		strings.write_string(&b, "{\n")
		strings.write_string(&b, "\tdir := projectViewData.currentPath\n")
		strings.write_string(&b, "\tif dir == \"\" || file_exp.fe_canonical_path(dir) == file_exp.fe_canonical_path(project_packages_path()) || !engine.path_is_writable_in_active_project(dir) do return\n")
		strings.write_string(&b, "\tfull_path, ok_u := _project_unique_dest(dir, ")
		fmt.sbprintf(&b, "%q", e.create_file_name)
		strings.write_string(&b, ")\n")
		strings.write_string(&b, "\tif !ok_u || !engine.path_is_writable_in_active_project(full_path) do return\n")
		fmt.sbprintf(&b, "\tinstance := engine.create_instance_by_type_key(engine.TypeKey.%s)\n", e.type_name)
		fmt.sbprintf(&b, "\tif serialization.write_asset_to_path(full_path, engine.get_guid_by_type_key(engine.TypeKey.%s), instance) {{\n", e.type_name)
		strings.write_string(&b, "\t\tasset_pipeline.asset_db_refresh_async()\n")
		strings.write_string(&b, "\t\tproject_dir_cache_invalidate()\n")
		strings.write_string(&b, "\t}\n")
		strings.write_string(&b, "}\n\n")
	}

	strings.write_string(&b, "register_create_asset_menus :: proc() {\n")
	for e in entries {
		if e.create_menu_name == "" do continue
		menu_path := strings.concatenate({"Assets/Create/", e.create_menu_name})
		fmt.sbprintf(&b, "\tmenu.add_menu_item(%q, \"\", __create_asset__%s, %d, origin = %q)\n",
			menu_path, e.type_name, e.create_order, e.create_origin)
		delete(menu_path)
	}
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/editor/create_asset_menus_generated.odin", strings.to_string(b))
	return true
}

_entry_cast_type :: proc(e: _TypeGuidRow) -> string {
	if e.tid_expr != "" {
		return e.tid_expr
	}
	return e.type_name
}

_cleanup_binding_matches_entry :: proc(b: _CleanupRow, e: _TypeGuidRow) -> bool {
	return b.target_type == e.type_name
}

_bindings_for_type_entry :: proc(cleanup_bindings: []_CleanupRow, e: _TypeGuidRow, out: ^[dynamic]_CleanupRow) {
	clear(out)
	for b in cleanup_bindings {
		if _cleanup_binding_matches_entry(b, e) do append(out, b)
	}
}

_cleanup_binding_target_valid :: proc(entries: []_TypeGuidRow, target: string) -> bool {
	for e in entries {
		if _cleanup_binding_matches_entry(_CleanupRow{target_type = target}, e) do return true
	}
	return false
}

_generate_type_procs :: proc(entries: []_TypeGuidRow, cleanup_bindings: []_CleanupRow, w: ^db.World) -> bool {
	for b in cleanup_bindings {
		if !_cleanup_binding_target_valid(entries, b.target_type) {
			fmt.eprintf(
				"type_guid_gen: @(cleanup) references unknown type %q (proc %q)\n",
				b.target_type,
				b.proc_name,
			)
			return false
		}
	}

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "package engine\n\n")
	strings.write_string(&b, "import core \"haati:engine/core\"\n\n")
	strings.write_string(&b, "// Code generated by type_guid_gen. Do not edit.\n")
	strings.write_string(&b, "// The engine types' lifecycle procs (core/type_lifecycle.odin). Package\n")
	strings.write_string(&b, "// types register theirs in type_registration_generated.odin.\n\n")

	strings.write_string(&b, "__type_resets_init :: proc() {\n")
	for e in entries {
		if e.pkg_name != "engine" do continue
		if e.has_reset {
			ct := _entry_cast_type(e)
			fmt.sbprintf(&b, "\tcore.type_reset_procs[.%s] = proc(ptr: rawptr) {{ reset_%s(cast(^%s)ptr) }}\n", e.type_name, e.type_name, ct)
		}
	}
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "__type_cleanups_init :: proc() {\n")
	scratch: [dynamic]_CleanupRow
	defer delete(scratch)
	for e in entries {
		if e.pkg_name != "engine" do continue
		_bindings_for_type_entry(cleanup_bindings, e, &scratch)
		ct := _entry_cast_type(e)
		if len(scratch) == 1 {
			b0 := scratch[0]
			fmt.sbprintf(
				&b,
				"\tcore.type_cleanup_procs[.%s] = proc(ptr: rawptr) {{ %s(cast(^%s)ptr) }}\n",
				e.type_name,
				b0.proc_name,
				ct,
			)
		} else if len(scratch) > 1 {
			fmt.sbprintf(&b, "\tcore.type_cleanup_procs[.%s] = proc(ptr: rawptr) {{\n", e.type_name)
			for b0 in scratch {
				fmt.sbprintf(&b, "\t\t%s(cast(^%s)ptr)\n", b0.proc_name, ct)
			}
			strings.write_string(&b, "\t}\n")
		} else if e.has_cleanup {
			fmt.sbprintf(&b, "\tcore.type_cleanup_procs[.%s] = proc(ptr: rawptr) {{ cleanup_%s(cast(^%s)ptr) }}\n", e.type_name, e.type_name, ct)
		}
	}
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "__type_on_validates_init :: proc() {\n")
	for e in entries {
		if e.pkg_name != "engine" || !e.has_on_validate do continue
		fmt.sbprintf(&b, "\tcore.type_on_validate_procs[.%s] = proc(ptr: rawptr) {{ on_validate_%s(cast(^%s)ptr) }}\n", e.type_name, e.type_name, _entry_cast_type(e))
	}
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/engine/type_procs_generated.odin", strings.to_string(b))
	return true
}
