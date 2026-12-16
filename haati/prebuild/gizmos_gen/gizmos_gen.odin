package gizmos_gen

// gizmos_gen: the scene-view gizmo and handles hooks (docs/Gizmos.md,
// docs/Handles.md).
//
//   @(on_draw_gizmos={component=BoxCollider2D})   // drawing, every enabled instance
//   @(on_scene_handles={component=RectTransform}) // interaction, selected objects
//   box_collider_gizmos :: proc(c: ^physics2d.BoxCollider2D, ctx: handles.Gizmo_Context) {
//       if .In_Selection not_in ctx.state do return
//       ...
//   }
//
//   provide  - recognise procs carrying one of the attributes; the value names
//              a @(component) type by its unqualified name.
//   generate - emit moonhug/editor/draw_gizmos_generated.odin with two
//              dispatchers, __draw_gizmos() and __scene_handles(). Each iterates
//              the named component's alive instances (typed World pools for
//              engine components, ext pools via the runtime registry's
//              each_alive for app/package components) and calls the proc with
//              the instance's context (selection state, tool), built by the
//              editor's gizmo_context. __scene_handles skips instances that are
//              not selected themselves. Procs draw with engine/gizmos.
//
// The dispatcher lives in the editor root and calls INTO plugin editor
// packages — the legal layering direction (docs/Plugins.md).

import "core:fmt"
import "core:slice"
import "core:strings"
import db "../gen_db"
import "../gen_facts"
import "../components_gen"

Gizmo_Hook_Kind :: enum {
	Draw,    // on_draw_gizmos
	Handles, // on_scene_handles
}

Gizmo_Hook_Entry :: struct {
	component: string, // unqualified @(component) type name
	kind:      Gizmo_Hook_Kind,
}

Gizmos_GenComp :: struct {
	entries: [dynamic]Gizmo_Hook_Entry,
}

@(init)
_register :: proc "contextless" () {
	db.provider("gizmos/provide", provide)
	db.generator("gizmos/generate", generate)
}

provide :: proc(w: ^db.World) -> bool {
	_gizmos := db.get_or_create_comps(w, Gizmos_GenComp)
	decls := db.get_comps_DeclInfo()
	procs := db.get_comps(w, gen_facts.Proc_GenComp)
	attrs := db.get_comps(w, gen_facts.Attrs_GenComp)

	m := db.all_of(db.r(decls), db.r(procs), db.r(attrs)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		if decl.name == "" do continue
		attr_set := db.get(attrs, entity)
		if _, sfound := gen_facts.attr_find(attr_set, "on_draw_gizmos_selected"); sfound {
			// Not an attribute: the ignore-unknown-attributes build would drop
			// the hook without a word.
			fmt.eprintf("gizmos_gen: %s.%s: use @(on_draw_gizmos) and check ctx.state (.In_Selection) instead of on_draw_gizmos_selected\n", decl.pkg.name, decl.name)
			return false
		}
		hooks: [dynamic]Gizmo_Hook_Entry
		for args in attr_set.attrs {
			if args.key == "on_draw_gizmos" {
				append(&hooks, Gizmo_Hook_Entry{component = _component_arg(args), kind = .Draw})
			} else if args.key == "on_scene_handles" {
				append(&hooks, Gizmo_Hook_Entry{component = _component_arg(args), kind = .Handles})
			}
		}
		if len(hooks) > 0 {
			db.set(_gizmos, entity, Gizmos_GenComp{entries = hooks})
		} else {
			delete(hooks)
		}
	}
	return true
}

_component_arg :: proc(args: gen_facts.Attr_Args) -> string {
	return gen_facts.attr_keyname(args, "component")
}

_Row :: struct {
	proc_name: string,
	pkg:       string, // declared package name; "" when in the editor root
	pkg_path:  string,
	component: string,
	kind:      Gizmo_Hook_Kind,
	// resolved from components_gen data:
	comp_pkg:      string,
	comp_pkg_path: string,
	comp_plural:   string,
	comp_engine:   bool,
}

_PACKAGES_PREFIX :: "haati/packages/"

_import_path :: proc(pkg_path: string) -> string {
	if strings.has_prefix(pkg_path, _PACKAGES_PREFIX) {
		rest := pkg_path[len(_PACKAGES_PREFIX):]
		return fmt.tprintf("haati:packages/%s", rest)
	}
	// Relative from moonhug/editor: "haati/app_editor" -> "../app_editor",
	// "haati/editor/menu" -> "menu".
	if strings.has_prefix(pkg_path, "haati/editor/") {
		return pkg_path[len("haati/editor/"):]
	}
	if strings.has_prefix(pkg_path, "haati/") {
		return fmt.tprintf("../%s", pkg_path[len("haati/"):])
	}
	return pkg_path
}

generate :: proc(w: ^db.World) -> bool {
	decls := db.get_comps_DeclInfo()
	_gizmos := db.get_comps(w, Gizmos_GenComp)
	comps := db.get_comps(w, components_gen.Component_GenComp)

	// Component name -> facts (pkg, plural, engine-typed or ext).
	rows: [dynamic]_Row
	defer delete(rows)
	m := db.all_of(db.r(decls), db.r(_gizmos)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		g_comp := db.get(_gizmos, entity)
		for g in g_comp.entries {
			if g.component == "" {
				fmt.eprintf("gizmos_gen: %s.%s: draw_gizmos needs component=<Type>\n", decl.pkg.name, decl.name)
				return false
			}
			row := _Row{
				proc_name = decl.name,
				pkg       = decl.pkg.name == "editor" ? "" : decl.pkg.name,
				pkg_path  = decl.pkg_path,
				component = g.component,
				kind      = g.kind,
			}
			// Resolve the component's owning package from components_gen facts.
			found := false
			if comps != nil {
				cm := db.all_of(db.r(decls), db.r(comps)); defer db.matcher_destroy(&cm)
				for ce in db.matched(w, &cm) {
					cdecl := db.get(decls, ce)
					cc := db.get(comps, ce)
					if cc.kind != .Component || cdecl.name != g.component do continue
					row.comp_pkg = cc.pkg
					row.comp_pkg_path = cc.pkg_path
					row.comp_plural = cc.plural
					row.comp_engine = cc.pkg == "engine" || cc.pkg == ""
					found = true
					break
				}
			}
			if !found {
				fmt.eprintf("gizmos_gen: %s.%s: unknown @(component) type %q\n", decl.pkg.name, decl.name, g.component)
				return false
			}
			append(&rows, row)
		}
	}
	slice.sort_by(rows[:], proc(a, b: _Row) -> bool {
		if a.component != b.component do return a.component < b.component
		if a.kind != b.kind do return a.kind < b.kind
		if a.proc_name != b.proc_name do return a.proc_name < b.proc_name
		return a.pkg_path < b.pkg_path
	})

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "package editor\n\n")
	strings.write_string(&b, "// Code generated by gizmos_gen. Do not edit.\n\n")
	strings.write_string(&b, "import engine \"../engine\"\n")

	// Aliased imports: gizmo-proc packages + component packages (for casts).
	imports: map[string]string // pkg name -> import path
	defer delete(imports)
	for r in rows {
		if r.pkg != "" && r.pkg not_in imports {
			imports[r.pkg] = _import_path(r.pkg_path)
		}
		if !r.comp_engine && r.comp_pkg not_in imports {
			imports[r.comp_pkg] = _import_path(r.comp_pkg_path)
		}
	}
	import_names: [dynamic]string
	defer delete(import_names)
	for name in imports do append(&import_names, name)
	slice.sort(import_names[:])
	for name in import_names {
		fmt.sbprintf(&b, "import %s %q\n", name, imports[name])
	}
	strings.write_string(&b, "\n")

	strings.write_string(&b, "// Called by the gizmo pass every frame (gizmo_pass.odin): every enabled instance.\n")
	_write_dispatcher(&b, "__draw_gizmos", rows[:], .Draw)
	strings.write_string(&b, "\n// Called by the gizmo pass every frame while the scene view is on screen, in every tool: selected instances only.\n")
	_write_dispatcher(&b, "__scene_handles", rows[:], .Handles)

	// The component types with a gizmo hook, for the gizmo settings rows.
	strings.write_string(&b, "\n// The component types with an @(on_draw_gizmos) hook, for the gizmo settings (gizmo_settings.odin).\n")
	strings.write_string(&b, "__gizmo_types := [?]string{\n")
	last := ""
	for r in rows {
		if r.kind != .Draw || r.component == last do continue
		fmt.sbprintf(&b, "\t%q,\n", r.component)
		last = r.component
	}
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/editor/draw_gizmos_generated.odin", strings.to_string(b))
	return true
}

_write_dispatcher :: proc(b: ^strings.Builder, name: string, rows: []_Row, kind: Gizmo_Hook_Kind) {
	fmt.sbprintf(b, "%s :: proc() {{\n", name)
	strings.write_string(b, "\tw := engine.ctx_world()\n")
	strings.write_string(b, "\t_ = w\n")
	is_draw := kind == .Draw
	selected_only := kind == .Handles
	for r in rows {
		if r.kind != kind do continue
		call := r.pkg == "" ? r.proc_name : fmt.tprintf("%s.%s", r.pkg, r.proc_name)
		if r.comp_engine {
			fmt.sbprintf(b, "\t_gizmo_dispatch_engine(engine.%s(w), %q, %v, %v, %s)\n", r.comp_plural, r.component, is_draw, selected_only, call)
		} else {
			comp_ref := r.comp_pkg == "app" ? fmt.tprintf("app.%s", r.component) : fmt.tprintf("%s.%s", r.comp_pkg, r.component)
			fmt.sbprintf(b, "\t_gizmo_dispatch_ext(w, %s, .%s, %q, %v, %v, %s)\n", comp_ref, r.component, r.component, is_draw, selected_only, call)
		}
	}
	strings.write_string(b, "}\n")
}
