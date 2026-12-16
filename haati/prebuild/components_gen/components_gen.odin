package components_gen

import "core:fmt"
import "core:strings"
import "core:slice"
import "../gen_core"
import db "../gen_db"
import "../gen_facts"

ComponentEntry :: struct {
	type_name:       string,
	snake_name:      string,
	plural:          string,
	menu_path:       string,
	pkg:             string, // package name ("engine", "app", ...)
	pkg_path:        string, // scan path ("haati/app", "haati/packages/x")
	max:             int,
	has_on_destroy:  bool,
	field_types:     []string, // rendered type of every field, for pointer-type registration
	ref_tags:        []string, // `ref_tags="A,B"` on the attribute: capability tags for `ref:"@A"` fields
	// Where the @(component) was declared, rendered by gen_facts.attr_origin.
	// Emitted into the Component menu registration and shown in the item's
	// tooltip with debug tooltips on.
	origin:          string,
	file_path:       string,
	line:            int,
}

PoolableEntry :: struct {
	type_name:  string,
	snake_name: string,
	plural:     string,
	max:        int,
}

// Component_GenComp marks a DeclInfo entity as either a @get_or_create_comps struct or a
// @poolable struct/union. `kind` selects which entry list the generators put it
// in; the remaining fields carry exactly what the old ComponentEntry /
// PoolableEntry held. The type name lives on the entity's DeclInfo.
ComponentKind :: enum {
	Component,
	Poolable,
}

Component_GenComp :: struct {
	kind:            ComponentKind,
	snake_name:      string,
	plural:          string,
	menu_path:       string,
	pkg:             string,
	pkg_path:        string,
	max:             int,
	has_on_destroy:  bool,
	field_types:     []string,
	schema_fields:   []string, // "name:type" pairs for hot_cartridge schema hash
	ref_tags:        []string,
	origin:          string,
	file_path:       string,
	line:            int,
}


@(init)
_register :: proc "contextless" () {
	db.provider("components/provide", provide)
	db.generator("components/generate", generate)
	db.generator("components/menus", generate_component_menus)
	db.generator("components/ext", generate_ext_components)
}


_to_snake_case :: proc(name: string) -> string {
	b := strings.builder_make()
	for r, i in name {
		if r >= 'A' && r <= 'Z' {
			if i > 0 do strings.write_byte(&b, '_')
			strings.write_rune(&b, rune(int(r) + 32))
		} else {
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

_is_vowel :: proc(b: byte) -> bool {
	switch b {
	case 'a', 'e', 'i', 'o', 'u': return true
	}
	return false
}

_pluralize :: proc(s: string) -> string {
	if strings.has_suffix(s, "s") || strings.has_suffix(s, "x") || strings.has_suffix(s, "sh") || strings.has_suffix(s, "ch") {
		return strings.concatenate({s, "es"})
	}
	// consonant + y -> ies (rigidbody -> rigidbodies).
	if len(s) >= 2 && s[len(s)-1] == 'y' && !_is_vowel(s[len(s)-2]) {
		return strings.concatenate({s[:len(s)-1], "ies"})
	}
	return strings.concatenate({s, "s"})
}

// EVERY component goes through the runtime
// component registry (registry pools + guid-tagged records in scene files) —
// engine components included; only @(poolable) types (Transform, TweenUnion)
// keep typed World fields. The engine flag now only decides WHERE the
// generated registration lands and whether emitted types carry the "engine."
// qualifier.
_is_engine :: proc(e: ComponentEntry) -> bool {
	return e.pkg == "engine" || e.pkg == ""
}


provide :: proc(w: ^db.World) -> bool {
	_components := db.get_or_create_comps(w, Component_GenComp)
	decls   := db.get_comps_DeclInfo()
	structs := db.get_comps(w, gen_facts.Struct_GenComp) // struct OR union
	attrs   := db.get_comps(w, gen_facts.Attrs_GenComp)
	fields  := db.get_comps(w, gen_facts.Fields_GenComp)

	// Same-package struct decls by name, so a component's nested struct
	// fields can be followed for pointer-type registration.
	struct_by_name := make(map[string]db.Entity)
	defer delete(struct_by_name)
	{
		sm := db.all_of(db.r(decls), db.r(structs), db.r(fields)); defer db.matcher_destroy(&sm)
		for entity in db.matched(w, &sm) {
			if db.get(structs, entity).is_union do continue
			decl := db.get(decls, entity)
			if decl.name == "" do continue
			struct_by_name[fmt.aprintf("%s/%s", decl.pkg_path, decl.name)] = entity
		}
	}
	defer for k in struct_by_name do delete(k)

	m := db.all_of(db.r(decls), db.r(structs), db.r(attrs)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		type_name := decl.name
		if type_name == "" do continue
		is_union := db.get(structs, entity).is_union

		snake := _to_snake_case(type_name)
		plural := _pluralize(snake)

		attr_set := db.get(attrs, entity)

		// @(component) — structs only. Never in an editor/ subpackage: those
		// compile only into the editor binary, so their components could not
		// load in the app build.
		if args, has_comp := gen_facts.attr_find(attr_set, "component"); has_comp && !is_union {
			if decl.pkg_path == "haati/editor" || strings.has_prefix(decl.pkg_path, "haati/editor/") ||
			   decl.pkg_path == "haati/engine_editor" || strings.has_prefix(decl.pkg_path, "haati/engine_editor/") ||
			   strings.has_suffix(decl.pkg_path, "/editor") || strings.contains(decl.pkg_path, "/editor/") {
				fmt.eprintf("components_gen: @(component) %s in editor package %s — components belong in the package root\n", type_name, decl.pkg_path)
				return false
			}
			has_comp_base := false
			if db.has(fields, entity) {
				f_list := db.get(fields, entity).fields
				if len(f_list) > 0 {
					ft0 := strings.trim_space(f_list[0].type)
					if ft0 == "CompData" || strings.has_suffix(ft0, ".CompData") {
						has_comp_base = true
					}
				}
			}
			if !has_comp_base {
				fmt.eprintf(
					"components_gen: @(component) `%s` (%s:%d) must declare `using base: engine.CompData` as its first field!\n",
					type_name,
					gen_facts.decl_rel_path(decl),
					decl.decl.pos.line,
				)
				return false
			}
			menu_path := args.fields["menu"]
			if menu_path == "" do menu_path = type_name
			// reset_T, cleanup_T and on_validate_T are type_guid_gen's: one
			// source for every @(typ_guid) type, component or not.
			on_destroy_name := strings.concatenate({"on_destroy_", type_name})
			defer delete(on_destroy_name)
			field_types, schema_fields := _collect_field_types(entity, decl.pkg_path, fields, struct_by_name)
			rel_file := gen_facts.decl_rel_path(decl)
			db.set(_components, entity, Component_GenComp{
				kind            = .Component,
				snake_name      = snake,
				plural          = plural,
				menu_path       = menu_path,
				pkg             = decl.pkg.name,
				pkg_path        = decl.pkg_path,
				max             = gen_facts.attr_int(args, "max"),
				has_on_destroy  = gen_core.PkgHasProc(decl.pkg, decl.file, on_destroy_name),
				field_types     = field_types[:],
				schema_fields   = schema_fields[:],
				ref_tags        = _split_tags(args.fields["ref_tags"]),
				origin          = gen_facts.attr_origin(args, rel_file, decl.decl.pos.line, type_name),
				file_path       = rel_file,
				line            = decl.decl.pos.line,
			})
			continue
		}

		// @(poolable) — struct or union.
		if args, has_poolable := gen_facts.attr_find(attr_set, "poolable"); has_poolable {
			db.set(_components, entity, Component_GenComp{
				kind       = .Poolable,
				snake_name = snake,
				plural     = plural,
				max        = gen_facts.attr_int(args, "max"),
			})
		}
	}
	return true
}

// Every field type of the struct, then of every same-package struct those
// fields name, and so on: the types undo may have to write back (see
// _write_pointer_types). Visited structs are followed once.
_collect_field_types :: proc(root: db.Entity, pkg_path: string, fields: ^db.Comps(gen_facts.Fields_GenComp), struct_by_name: map[string]db.Entity) -> (types: []string, schema: []string) {
	out: [dynamic]string
	sch: [dynamic]string
	visited := make(map[db.Entity]bool, context.temp_allocator)
	work := make([dynamic]db.Entity, context.temp_allocator)
	append(&work, root)
	for len(work) > 0 {
		e := pop(&work)
		if e in visited || !db.has(fields, e) do continue
		visited[e] = true
		for f in db.get(fields, e).fields {
			append(&out, f.type)
			append(&sch, fmt.aprintf("%s:%s", f.name, f.type))
			if named, pkg, _, ok := gen_facts.unwrap_named_type(f.type); ok && pkg == "" {
				key := fmt.tprintf("%s/%s", pkg_path, named)
				if nested, found := struct_by_name[key]; found do append(&work, nested)
			}
		}
	}
	return out[:], sch[:]
}

// _ComponentData rebuilds the two sorted entry lists the old collect/generate
// produced, from the tagged entities. Callers must call _collect_data /
// _free_data around it.
_ComponentData :: struct {
	entries:          [dynamic]ComponentEntry,
	poolable_entries: [dynamic]PoolableEntry,
}

_collect_data :: proc(w: ^db.World) -> _ComponentData {
	data: _ComponentData

	decls := db.get_comps_DeclInfo()
	_components := db.get_comps(w, Component_GenComp)
	m := db.all_of(db.r(decls), db.r(_components)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		component := db.get(_components, entity)
		switch component.kind {
		case .Component:
			append(&data.entries, ComponentEntry{
				type_name       = decl.name,
				snake_name      = component.snake_name,
				plural          = component.plural,
				menu_path       = component.menu_path,
				pkg             = component.pkg,
				pkg_path        = component.pkg_path,
				max             = component.max,
				has_on_destroy  = component.has_on_destroy,
				field_types     = component.field_types,
				ref_tags        = component.ref_tags,
				origin          = component.origin,
				file_path       = component.file_path,
				line            = component.line,
			})
		case .Poolable:
			append(&data.poolable_entries, PoolableEntry{
				type_name  = decl.name,
				snake_name = component.snake_name,
				plural     = component.plural,
				max        = component.max,
			})
		}
	}

	// Preserve previous collect_finalize ordering.
	slice.sort_by(data.entries[:], proc(a, b: ComponentEntry) -> bool {
		return a.type_name < b.type_name
	})
	slice.sort_by(data.poolable_entries[:], proc(a, b: PoolableEntry) -> bool {
		return a.type_name < b.type_name
	})
	return data
}

_free_data :: proc(data: ^_ComponentData) {
	delete(data.entries)
	delete(data.poolable_entries)
}

generate_component_menus :: proc(w: ^db.World) -> bool {
	data := _collect_data(w)
	defer _free_data(&data)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "package editor\n\n")
	strings.write_string(&b, "import engine \"../engine\"\n")
	strings.write_string(&b, "import \"menu\"\n\n")

	// Sorted by menu path (not type name) so the emitted registration mirrors
	// the menu. Slashes in @(component={menu="Sub/Name"}) nest submenus like
	// any other menu path; items use the DEFAULT order, so the menu sorter's
	// name tiebreak yields an alphabetical Component menu with submenus
	// interleaved by name.
	menu_entries := make([]ComponentEntry, len(data.entries))
	defer delete(menu_entries)
	copy(menu_entries, data.entries[:])
	slice.sort_by(menu_entries, proc(a, b: ComponentEntry) -> bool {
		if a.menu_path != b.menu_path do return a.menu_path < b.menu_path
		return a.type_name < b.type_name
	})

	strings.write_string(&b, "register_component_menus :: proc() {\n")
	for e in menu_entries {
		menu_full := strings.concatenate({"Component/", e.menu_path})
		defer delete(menu_full)
		fmt.sbprintf(&b, "\tmenu.add_menu_item(%q, \"\", proc() {{ _component_menu_add(.%s) }}, origin = %q)\n",
			menu_full, e.type_name, e.origin)
	}
	strings.write_string(&b, "}\n\n")

	// The add itself lives in hand-written editor code (component_add.odin) —
	// it has to handle prefab-instance additions, which is real logic rather
	// than boilerplate worth generating.
	strings.write_string(&b, "_component_menu_add :: proc(key: engine.TypeKey) {\n")
	strings.write_string(&b, "\tcomponent_add_to_selected(key)\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "component_source_location :: proc(key: engine.TypeKey) -> (path: string, line: int, ok: bool) {\n")
	strings.write_string(&b, "\t#partial switch key {\n")
	for e in data.entries {
		if e.file_path != "" {
			fmt.sbprintf(&b, "\tcase .%s:\n\t\treturn %q, %d, true\n", e.type_name, e.file_path, e.line)
		}
	}
	strings.write_string(&b, "\tcase:\n\t\treturn \"\", 0, false\n")
	strings.write_string(&b, "\t}\n")
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/editor/menu_component_generated.odin", strings.to_string(b))
	return true
}

_pool_type :: proc(b: ^strings.Builder, type_name: string, max: int) {
	if max > 0 {
		fmt.sbprintf(b, "Pool(%s, %d)", type_name, max)
	} else {
		fmt.sbprintf(b, "Pool(%s)", type_name)
	}
}

// Component_Desc registrations + typed pool accessors for one package's
// entries. `qual` is "engine." for files outside the engine, "" inside it.
_write_desc_registrations :: proc(b: ^strings.Builder, entries: []ComponentEntry, pkg_path: string, qual: string) {
	for e in entries {
		if e.pkg_path != pkg_path do continue
		fmt.sbprintf(b, "\t\t%scomponent_register_typed(%s, .%s, %s%s__Guid, ", qual, e.type_name, e.type_name, qual, e.type_name)
		if e.max > 0 {
			fmt.sbprintf(b, "%d", e.max)
		} else {
			fmt.sbprintf(b, "%sMAX", qual)
		}
		if e.has_on_destroy {
			fmt.sbprintf(b, ", on_destroy = proc(ptr: rawptr) {{ on_destroy_%s(cast(^%s)ptr) }}", e.type_name, e.type_name)
		}
		if len(e.ref_tags) > 0 {
			strings.write_string(b, ", ref_tags = {")
			for tag, i in e.ref_tags {
				if i > 0 do strings.write_string(b, ", ")
				fmt.sbprintf(b, "%q", tag)
			}
			strings.write_string(b, "}")
		}
		strings.write_string(b, ")\n")
	}
	_write_pointer_types(b, entries, pkg_path, qual)
}

// "A, B" -> {"A", "B"}. The same comma list a `ref:` field tag takes, so a
// type's tags and a field's spec are written the same way.
_split_tags :: proc(spec: string) -> []string {
	if strings.trim_space(spec) == "" do return nil
	parts := strings.split(spec, ",")
	out := make([dynamic]string, 0, len(parts))
	for p in parts {
		t := strings.trim_space(p)
		if t != "" do append(&out, t)
	}
	return out[:]
}

// Undo, clipboard and nested-scene overrides write a field back from JSON
// through json.unmarshal_any, which needs the field type's pointer typeid
// (engine.get_pointer_typeid_by_typeid). Every component field type is
// registered here so that works for any package's components without a
// hand-written list. Skipped: primitives (the serializer setup registers
// them), unnamed types (bit_set[...], map[...], proc, struct literals,
// parametric types) and types from packages the generated file does not
// import.
_write_pointer_types :: proc(b: ^strings.Builder, entries: []ComponentEntry, pkg_path: string, qual: string) {
	seen: map[string]bool
	defer delete(seen)
	for e in entries {
		if e.pkg_path != pkg_path do continue
		for ft in e.field_types {
			t, ok := _pointer_type_arg(ft, qual)
			if !ok || t in seen do continue
			seen[t] = true
			fmt.sbprintf(b, "\t\t%sregister_pointer_type(%s)\n", qual, t)
		}
	}
}

@(private = "file")
_PRIMITIVE_TYPES := []string{
	"bool", "b8", "b16", "b32", "b64",
	"int", "i8", "i16", "i32", "i64", "i128", "uint", "u8", "u16", "u32", "u64", "u128", "uintptr",
	"f16", "f32", "f64", "string", "cstring", "rune", "byte", "rawptr", "any", "typeid",
}

// The type a field's rendered type expression names, with array and pointer
// layers stripped ("[dynamic][4]Foo" -> "Foo"). false when it is not a plain
// named type the generated file can refer to.
@(private = "file")
_pointer_type_arg :: proc(rendered: string, qual: string) -> (string, bool) {
	t, pkg, _, ok := gen_facts.unwrap_named_type(rendered)
	if !ok do return "", false
	if slice.contains(_PRIMITIVE_TYPES, t) do return "", false
	if pkg != "" {
		// Only the engine is imported by every generated file. In the engine's
		// own file the qualifier is empty and its types are unqualified.
		if qual == "" || pkg != "engine" do return "", false
	}
	return t, true
}

_write_pool_accessors :: proc(b: ^strings.Builder, entries: []ComponentEntry, pkg_path: string, qual: string) {
	for e in entries {
		if e.pkg_path != pkg_path do continue
		pool_t := fmt.tprintf("%sPool(%s, %d)", qual, e.type_name, e.max) if e.max > 0 else fmt.tprintf("%sPool(%s)", qual, e.type_name)
		fmt.sbprintf(b, "%s :: proc(w: ^%sWorld) -> ^%s {{\n", e.plural, qual, pool_t)
		fmt.sbprintf(b, "\treturn cast(^%s) w.ext_pools[%sTypeKey.%s]\n", pool_t, qual, e.type_name)
		strings.write_string(b, "}\n\n")
	}
}

generate :: proc(w: ^db.World) -> bool {
	data := _collect_data(w)
	defer _free_data(&data)

	// engine components register Component_Desc
	// like package components and live in registry pools; only @(poolable)
	// types keep typed World fields.
	eng: [dynamic]ComponentEntry
	defer delete(eng)
	for e in data.entries do if _is_engine(e) do append(&eng, e)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "package engine\n\n")
	strings.write_string(&b, "import \"core:sync\"\n\n")
	strings.write_string(&b, "// Code generated by components_gen. Do not edit.\n\n")

	strings.write_string(&b, "World :: struct {\n")
	strings.write_string(&b, "\tid: u64,\n")
	for e in data.poolable_entries {
		fmt.sbprintf(&b, "\t%s: ", e.plural)
		_pool_type(&b, e.type_name, e.max)
		strings.write_string(&b, ",\n")
	}
	strings.write_string(&b, "\text_pools: [TypeKey]rawptr,\n")
	strings.write_string(&b, "\tpool_table: [TypeKey]Pool_Entry,\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "@(private)\n_world_next_id: u64 = 1\n\n")
	strings.write_string(&b, "w_init :: proc(w:^World)\n")
	strings.write_string(&b, "{\n")
	strings.write_string(&b, "\t_world_next_id += 1\n")
	strings.write_string(&b, "\tw.id = _world_next_id\n")
	for e in data.poolable_entries {
		fmt.sbprintf(&b, "\tpool_init(&w.%s)\n", e.plural)
	}
	for e in data.poolable_entries {
		fmt.sbprintf(&b, "\tw.pool_table[TypeKey.%s] = pool_make_entry(&w.%s)\n", e.type_name, e.plural)
	}
	strings.write_string(&b, "\tregister_engine_components()\n")
	strings.write_string(&b, "\t_w_init_ext_pools(w)\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "@(private)\n_register_engine_components_once: sync.Once\n\n")
	strings.write_string(&b, "register_engine_components :: proc() {\n")
	strings.write_string(&b, "\tsync.once_do(&_register_engine_components_once, proc() {\n")
	_write_desc_registrations(&b, eng[:], "haati/engine", "")
	strings.write_string(&b, "\t})\n")
	strings.write_string(&b, "}\n\n")

	_write_pool_accessors(&b, eng[:], "haati/engine", "")

	strings.write_string(&b, "transform_find_comp :: proc(t: ^Transform, key: TypeKey) -> (Owned, int) {\n")
	strings.write_string(&b, "\tfor c, i in t.components {\n")
	strings.write_string(&b, "\t\tif c.handle.type_key == key do return c, i\n")
	strings.write_string(&b, "\t}\n")
	strings.write_string(&b, "\treturn {}, -1\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "transform_get_comp :: proc(tH: Transform_Handle, $T: typeid) -> (Owned, ^T) {\n")
	strings.write_string(&b, "\tw := ctx_world()\n")
	strings.write_string(&b, "\tt := pool_get(&w.transforms, Handle(tH))\n")
	strings.write_string(&b, "\tif t == nil do return {}, nil\n")
	for e, i in eng {
		if i == 0 {
			fmt.sbprintf(&b, "\twhen T == %s ", e.type_name)
		} else {
			fmt.sbprintf(&b, "\telse when T == %s ", e.type_name)
		}
		fmt.sbprintf(&b, "{{\n\t\towned, _ := transform_find_comp(t, .%s)\n\t\tif owned.handle.type_key == INVALID_TYPE_KEY do return owned, nil\n\t\tpool := %s(w)\n\t\tif pool == nil do return owned, nil\n\t\treturn owned, pool_get(pool, owned.handle)\n\t}}\n", e.type_name, e.plural)
	}
	strings.write_string(&b, "\t// Types without a fast path above (package components) resolve through\n")
	strings.write_string(&b, "\t// the runtime type-key registry — any registered component works.\n")
	strings.write_string(&b, "\treturn _transform_get_comp_registered(tH, T)\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "transform_destroy_components :: proc(tH: Transform_Handle) {\n")
	strings.write_string(&b, "\tw := ctx_world()\n")
	strings.write_string(&b, "\tt := pool_get(&w.transforms, Handle(tH))\n")
	strings.write_string(&b, "\tif t == nil do return\n")
	strings.write_string(&b, "\tfor &c in t.components {\n")
	strings.write_string(&b, "\t\tif c.handle.type_key == INVALID_TYPE_KEY do continue\n")
	strings.write_string(&b, "\t\tif world_pool_valid(w, c.handle) {\n")
	strings.write_string(&b, "\t\t\tptr := world_pool_get(w, c.handle)\n")
	strings.write_string(&b, "\t\t\tif ptr != nil do component_on_destroy(c.handle.type_key, ptr)\n")
	strings.write_string(&b, "\t\t\tworld_pool_destroy(w, c.handle)\n")
	strings.write_string(&b, "\t\t}\n")
	strings.write_string(&b, "\t\tc.handle.type_key = INVALID_TYPE_KEY\n")
	strings.write_string(&b, "\t}\n")
	strings.write_string(&b, "\tdelete(t.components)\n")
	strings.write_string(&b, "\tt.components = {}\n")
	strings.write_string(&b, "}\n\n")

	strings.write_string(&b, "transform_destroy_comp :: proc(tH: Transform_Handle, $T: typeid) {\n")
	strings.write_string(&b, "\tw := ctx_world()\n")
	strings.write_string(&b, "\tt := pool_get(&w.transforms, Handle(tH))\n")
	strings.write_string(&b, "\tif t == nil do return\n")
	for e, i in eng {
		if i == 0 {
			fmt.sbprintf(&b, "\twhen T == %s ", e.type_name)
		} else {
			fmt.sbprintf(&b, "\telse when T == %s ", e.type_name)
		}
		fmt.sbprintf(&b, "{{\n\t\towned, idx := transform_find_comp(t, .%s)\n\t\tif idx < 0 do return\n\t\tif ptr := world_pool_get(w, owned.handle); ptr != nil do component_on_destroy(owned.handle.type_key, ptr)\n\t\tworld_pool_destroy(w, owned.handle)\n\t\tordered_remove(&t.components, idx)\n\t\treturn\n\t}}\n", e.type_name)
	}
	strings.write_string(&b, "\t// Registry fallback, same contract as transform_get_comp's.\n")
	strings.write_string(&b, "\t_transform_destroy_comp_registered(tH, T)\n")
	strings.write_string(&b, "}\n\n")

	if len(data.poolable_entries) > 0 {
		strings.write_string(&b, "world_pool_get_typed :: proc(w: ^World, handle: Handle, $T: typeid) -> ^T {\n")
		for e, i in data.poolable_entries {
			if i == 0 {
				fmt.sbprintf(&b, "\twhen T == %s ", e.type_name)
			} else {
				fmt.sbprintf(&b, "\telse when T == %s ", e.type_name)
			}
			fmt.sbprintf(&b, "{{\n\t\treturn pool_get(&w.%s, handle)\n\t}}\n", e.plural)
		}
		strings.write_string(&b, "\treturn nil\n")
		strings.write_string(&b, "}\n\n")
	}

	strings.write_string(&b, "// Every component still alive leaves the world (on_destroy_T, then\n")
	strings.write_string(&b, "// cleanup_T) with its pool, then the transforms' own heap goes.\n")
	strings.write_string(&b, "world_destroy_all :: proc(w: ^World) {\n")
	strings.write_string(&b, "\tw.id = 0\n")
	strings.write_string(&b, "\t_world_destroy_ext(w)\n")
	strings.write_string(&b, "\tit := pool_iterator(&w.transforms)\n")
	strings.write_string(&b, "\tfor t, _ in pool_next(&it) {\n")
	strings.write_string(&b, "\t\tdelete(t.name)\n")
	strings.write_string(&b, "\t\tdelete(t.children)\n")
	strings.write_string(&b, "\t\tdelete(t.components)\n")
	strings.write_string(&b, "\t}\n")
	strings.write_string(&b, "\tpool_free(&w.transforms)\n")
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/engine/components_generated.odin", strings.to_string(b))
	return true
}

// generate_ext_components: for every NON-engine package that declares
// @(component) structs, emit a <pkg>/components_ext_generated.odin with
// runtime Component_Desc registrations (pool/lifecycle thunks need the
// concrete type, so they must be compiled in the component's own package)
// plus typed pool accessors and a typed get_comp that falls back to engine's.
// "haati/app" -> "../engine"; "haati/packages/x" -> "../../engine".
// External packages import engine via the `moonhug` collection, so the path
// is depth-independent (no ../ counting).
_engine_import_path :: proc(pkg_path: string) -> string {
	return "haati:engine"
}

generate_ext_components :: proc(w: ^db.World) -> bool {
	data := _collect_data(w)
	defer _free_data(&data)

	// Collect distinct non-engine packages, keeping entry order. Keyed by
	// pkg_path: the generated file lands INSIDE the owning package (thunks
	// need the concrete type), wherever that package lives.
	// The declared package name, not the folder: a subpackage declares
	// <name>_<sub> (docs/Plugins.md).
	pkgs: [dynamic]string
	pkg_names: [dynamic]string
	defer delete(pkgs)
	defer delete(pkg_names)
	for e in data.entries {
		if _is_engine(e) do continue
		found := false
		for p in pkgs do if p == e.pkg_path { found = true; break }
		if !found {
			append(&pkgs, e.pkg_path)
			append(&pkg_names, e.pkg)
		}
	}

	for pkg_path, pi in pkgs {
		pkg := pkg_names[pi]
		b := strings.builder_make()
		defer strings.builder_destroy(&b)

		fmt.sbprintf(&b, "package %s\n\n", pkg)
		strings.write_string(&b, "import \"core:sync\"\n")
		fmt.sbprintf(&b, "import \"%s\"\n\n", _engine_import_path(pkg_path))
		strings.write_string(&b, "// Code generated by components_gen. Do not edit.\n\n")

		fmt.sbprintf(&b, "@(private)\n_register_%s_components_once: sync.Once\n\n", pkg)
		fmt.sbprintf(&b, "register_%s_components :: proc() {{\n", pkg)
		fmt.sbprintf(&b, "\tsync.once_do(&_register_%s_components_once, proc() {{\n", pkg)
		_write_desc_registrations(&b, data.entries[:], pkg_path, "engine.")
		strings.write_string(&b, "\t})\n")
		strings.write_string(&b, "}\n\n")

		// Typed pool accessors: same names game code used against World fields.
		_write_pool_accessors(&b, data.entries[:], pkg_path, "engine.")

		// Typed get_comp over this package's components, engine fallback.
		strings.write_string(&b, "get_comp :: proc(tH: engine.Transform_Handle, $T: typeid) -> (engine.Owned, ^T) {\n")
		first := true
		for e in data.entries {
			if _is_engine(e) || e.pkg_path != pkg_path do continue
			kw := "when" if first else "else when"
			fmt.sbprintf(&b, "\t%s T == %s {{\n", kw, e.type_name)
			strings.write_string(&b, "\t\tw := engine.ctx_world()\n")
			strings.write_string(&b, "\t\tt := engine.pool_get(&w.transforms, engine.Handle(tH))\n")
			strings.write_string(&b, "\t\tif t == nil do return {}, nil\n")
			fmt.sbprintf(&b, "\t\towned, _ := engine.transform_find_comp(t, .%s)\n", e.type_name)
			strings.write_string(&b, "\t\tif owned.handle.type_key == engine.INVALID_TYPE_KEY do return owned, nil\n")
			fmt.sbprintf(&b, "\t\tpool := %s(w)\n", e.plural)
			strings.write_string(&b, "\t\tif pool == nil do return owned, nil\n")
			strings.write_string(&b, "\t\treturn owned, engine.pool_get(pool, owned.handle)\n")
			strings.write_string(&b, "\t}\n")
			first = false
		}
		strings.write_string(&b, "\telse {\n")
		strings.write_string(&b, "\t\treturn engine.transform_get_comp(tH, T)\n")
		strings.write_string(&b, "\t}\n")
		strings.write_string(&b, "}\n")

		path := fmt.tprintf("%s/components_ext_generated.odin", pkg_path)
		db.emit(w, path, strings.to_string(b))
	}

	// Sweep any scanned package that lost its last @(component) so stale
	// components_ext_generated.odin files don't break compilation with deleted TypeKeys.
	for scanned in db.scanned_packages() {
		emitted := false
		for p in pkgs {
			if p == scanned { emitted = true; break }
		}
		if !emitted {
			db.remove_stale(w, fmt.tprintf("%s/components_ext_generated.odin", scanned))
		}
	}
	return true
}
