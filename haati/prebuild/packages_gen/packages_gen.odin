package packages_gen

// packages_gen: wires installed packages (moonhug/packages/*) into both
// binaries — the ONLY centrally generated plugin glue (docs/Plugins.md).
//
//   generate - derive the installed package set from the scanned decls
//              (pkg_paths under moonhug/packages/), then emit:
//                moonhug/app/packages_generated.odin    — one import per
//                  runtime package (reaches app AND editor, since the editor
//                  imports app) + register_packages(), which calls each
//                  package's generated register_<name>_components().
//                moonhug/editor/packages_generated.odin — one blank import
//                  per editor/ subpackage, editor binary only.
//              Integration subpackages (a plugin subfolder importing another
//              plugin, scanned only while that plugin is installed) count
//              too: their components register, their editor/ and tests/
//              import like a root's.
//
// Presence in packages/ = compiled + registered, independent of whether user
// code imports the package (a component placed in a scene must load in the
// app build even when nothing scripts against it).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import db "../gen_db"
import "../components_gen"
import "../gen_facts"

PACKAGES_PREFIX :: "haati/packages/"

@(init)
_register :: proc "contextless" () {
	db.generator("packages/generate", generate)
}

// "haati/packages/foo" -> ("foo", ""). "haati/packages/foo/editor" ->
// ("foo", "editor"). Any other sub ("foo/nodes") is a library subpackage.
package_name_of :: proc(pkg_path: string) -> (name: string, sub: string, ok: bool) {
	if !strings.has_prefix(pkg_path, PACKAGES_PREFIX) do return "", "", false
	rest := pkg_path[len(PACKAGES_PREFIX):]
	if i := strings.index(rest, "/"); i >= 0 {
		return rest[:i], rest[i + 1:], true
	}
	return rest, "", true
}

// Subpackages declare "<name>_<sub>" (foo/util -> foo_util), non-alphanumeric
// runs underscored (matching `engine.expected_odin_package_for_dir` 1:1).
_expected_sub_pkg_name :: proc(name, sub: string) -> string {
	b := strings.builder_make(0, len(sub), context.temp_allocator)
	prev_us := false
	for r in sub {
		if (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			strings.write_byte(&b, byte(r))
			prev_us = false
		} else if strings.builder_len(b) > 0 && !prev_us {
			strings.write_byte(&b, '_')
			prev_us = true
		}
	}
	flat := strings.trim(strings.to_string(b), "_")
	if flat == "" do return name
	return fmt.tprintf("%s_%s", name, flat)
}

Sub_Pkg :: struct {
	root:            string, // the plugin: moonhug/packages/<root>/...
	alias:           string, // the declared package name
	path:            string, // pkg_path
	with_components: bool,
}

generate :: proc(w: ^db.World) -> bool {
	decls := db.get_comps_DeclInfo()
	comps := db.get_comps(w, components_gen.Component_GenComp)

	runtime_pkgs: [dynamic]string // package names, deduped
	editor_pkgs: [dynamic]string // editor/ subpackage paths below moonhug/packages/
	with_components: [dynamic]string
	sub_pkgs: [dynamic]Sub_Pkg // non-editor subpackages
	defer { delete(runtime_pkgs); delete(editor_pkgs); delete(with_components); delete(sub_pkgs) }

	_append_unique :: proc(list: ^[dynamic]string, name: string) {
		for n in list^ do if n == name do return
		append(list, name)
	}

	for i in 0 ..< db.comps_len(decls) {
		entity := db.get_entity(decls, i)
		decl := db.get(decls, entity)
		name, sub, ok := package_name_of(decl.pkg_path)
		if !ok do continue
		// Lint: generated imports address packages by folder name, so the
		// declared package name must match — <name> for the root,
		// <name>_<sub> for subpackages (tween_editor, foo_util).
		if sub != "" {
			expect := _expected_sub_pkg_name(name, sub)
			if decl.pkg.name != expect {
				fmt.eprintf("packages_gen: %s declares 'package %s' — must be 'package %s'\n", decl.pkg_path, decl.pkg.name, expect)
				return false
			}
			if sub == "editor" || strings.has_suffix(sub, "/editor") || strings.has_prefix(sub, "editor/") || strings.contains(sub, "/editor/") {
				_append_unique(&editor_pkgs, decl.pkg_path[len(PACKAGES_PREFIX):])
				continue
			}
			// A library subpackage needs no import line of its own (its root
			// imports it) unless it declares components, which register here.
			// An integration subpackage is one of these too.
			found := false
			for &sp in sub_pkgs do if sp.path == decl.pkg_path {
				found = true
				if comps != nil && db.has(comps, entity) && db.get(comps, entity).kind == .Component do sp.with_components = true
			}
			if !found {
				has_comp := comps != nil && db.has(comps, entity) && db.get(comps, entity).kind == .Component
				append(&sub_pkgs, Sub_Pkg{root = name, alias = decl.pkg.name, path = decl.pkg_path, with_components = has_comp})
			}
			continue
		}
		if decl.pkg.name != name {
			fmt.eprintf("packages_gen: %s declares 'package %s' — must match the folder name ('package %s')\n", decl.pkg_path, decl.pkg.name, name)
			return false
		}
		_append_unique(&runtime_pkgs, name)
		if comps != nil && db.has(comps, entity) {
			comp := db.get(comps, entity)
			if comp.kind == .Component {
				_append_unique(&with_components, name)
			}
		}
	}
	slice.sort(runtime_pkgs[:])
	slice.sort(editor_pkgs[:])
	slice.sort_by(sub_pkgs[:], proc(a, b: Sub_Pkg) -> bool { return a.path < b.path })

	runnables := gen_facts.runnable_packages(w)
	defer delete(runnables)

	// register_packages copies: one in the shared `registration` package
	// (every runtime package — the editor and the tests bootstrap use it and
	// must work with zero runnable packages), and one INSIDE each runnable
	// package (its own registration unqualified, library packages imported,
	// other runnable packages excluded — they're separate programs).
	_write_register :: proc(w: ^db.World, pkg_name, out_dir, host_name: string, runtime_pkgs, with_components: [dynamic]string, sub_pkgs: []Sub_Pkg, runnables: []gen_facts.Runnable_Pkg) {
		_has :: proc(list: [dynamic]string, name: string) -> bool {
			for n in list do if n == name do return true
			return false
		}
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		fmt.sbprintf(&b, "package %s\n\n", pkg_name)
		strings.write_string(&b, "// Code generated by packages_gen. Do not edit.\n")
		strings.write_string(&b, "// Installed packages (moonhug/packages/*) — see docs/Plugins.md.\n\n")
		for name in runtime_pkgs {
			if name == host_name || !gen_facts.is_included_for_host(runnables, host_name, name) do continue
			if _has(with_components, name) {
				fmt.sbprintf(&b, "import %s \"haati:packages/%s\"\n", name, name)
			} else {
				fmt.sbprintf(&b, "import _ \"haati:packages/%s\"\n", name)
			}
		}
		for sp in sub_pkgs {
			if !sp.with_components || !gen_facts.is_included_for_host(runnables, host_name, sp.root) do continue
			fmt.sbprintf(&b, "import %s \"haati:%s\"\n", sp.alias, sp.path[len("haati/"):])
		}
		if len(runtime_pkgs) > 0 do strings.write_string(&b, "\n")
		strings.write_string(&b, "register_packages :: proc() {\n")
		for name in runtime_pkgs {
			if !gen_facts.is_included_for_host(runnables, host_name, name) do continue
			if _has(with_components, name) {
				if name == host_name {
					fmt.sbprintf(&b, "\tregister_%s_components()\n", name)
				} else {
					fmt.sbprintf(&b, "\t%s.register_%s_components()\n", name, name)
				}
			}
		}
		for sp in sub_pkgs {
			if !sp.with_components || !gen_facts.is_included_for_host(runnables, host_name, sp.root) do continue
			fmt.sbprintf(&b, "\t%s.register_%s_components()\n", sp.alias, sp.alias)
		}
		strings.write_string(&b, "}\n")
		if pkg_name == "registration" {
			proj_env, _ := os.lookup_env("MH_COMPILED_PROJECT_DIR", context.temp_allocator)
			proj_norm, _ := strings.replace_all(proj_env, "\\", "/", context.temp_allocator)
			fmt.sbprintf(&b, "\nCOMPILED_PROJECT_DIR :: %q\n", proj_norm)
		}
		db.emit(w, fmt.tprintf("%s/packages_generated.odin", out_dir), strings.to_string(b))
	}

	_write_register(w, "registration", "haati/engine/registration", "", runtime_pkgs, with_components, sub_pkgs[:], runnables[:])
	for host in runnables {
		_write_register(w, host.name, host.path, host.name, runtime_pkgs, with_components, sub_pkgs[:], runnables[:])
	}

	// Tests side: each package's tests/ suite imports into the central suite,
	// so ONE `odin test moonhug/tests -all-packages` run covers everything
	// (blank imports; -all-packages collects their @(test)s). tests/ isn't
	// scanned by prebuild — detect it on the filesystem.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "package tests\n\n")
		strings.write_string(&b, "// Code generated by packages_gen. Do not edit.\n")
		strings.write_string(&b, "// Installed packages' test suites — run via `odin test moonhug/tests\n")
		strings.write_string(&b, "// -all-packages` (`mh test`); see docs/Plugins.md.\n\n")
		for name in runtime_pkgs {
			tests_dir := fmt.tprintf("%s%s/tests", PACKAGES_PREFIX, name)
			if gen_facts.dir_has_odin_files(tests_dir) {
				fmt.sbprintf(&b, "import _ \"haati:packages/%s/tests\"\n", name)
			}
		}
		// An integration's tests may need more plugins than the integration
		// itself: they are left out while one is missing, like the folder.
		for sp in sub_pkgs {
			tests_dir := fmt.tprintf("%s/tests", sp.path)
			if !gen_facts.dir_has_odin_files(tests_dir) do continue
			if dep, missing := gen_facts.plugin_dir_missing_dep(tests_dir); missing {
				fmt.printf("prebuild: %s skipped, needs the %s plugin\n", tests_dir, dep)
				continue
			}
			fmt.sbprintf(&b, "import _ \"haati:%s\"\n", tests_dir[len("haati/"):])
		}
		db.emit(w, "haati/tests/packages_tests_generated.odin", strings.to_string(b))
	}

	// Editor side: editor/ subpackages, editor binary only.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "package editor\n\n")
		strings.write_string(&b, "// Code generated by packages_gen. Do not edit.\n")
		strings.write_string(&b, "// Editor halves of installed packages — see docs/Plugins.md.\n\n")
		for path in editor_pkgs {
			fmt.sbprintf(&b, "import _ \"haati:packages/%s\"\n", path)
		}
		db.emit(w, "haati/editor/packages_generated.odin", strings.to_string(b))
	}
	return true
}
