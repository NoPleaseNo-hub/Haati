package editor

// Packages section of the project view (docs/Plugins.md). Each installed
// package's assets/ folder is an ADDITIONAL ROOT, the same concept as the
// Assets root: label = package name, path = packages/<name>/assets. The
// Packages node and the package rows are special the way the Assets root is —
// non-renameable, non-deletable, no file ops on the rows themselves.
// Everything BELOW a package root is regular real paths.

import "core:fmt"
import "core:strings"
import "../engine"
import file_exp "haati:editor/file_explorer"
import "haati:editor/inspector"

project_packages_path :: proc(allocator := context.temp_allocator) -> string {
	dir := engine.engine_packages_dir(context.temp_allocator)
	if dir == "" do return strings.clone("packages", allocator)
	norm, _ := strings.replace_all(dir, "\\", "/", context.temp_allocator)
	return strings.clone(norm, allocator)
}

Project_Package :: struct {
	name:        string, // temp
	assets_path: string, // temp; "<packages>/<name>/assets"
	is_link:     bool,   // packages/<name> is a symlink (a plugin link or a linked sample)
}

// "<packages>/<name>/assets" with exactly one segment for <name>.
project_path_is_package_root :: proc(path: string) -> bool {
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	for prefix in ([?]string{fmt.tprintf("%s/", strings.trim_right(project_packages_path(), "/")), "packages/", "haati/packages/"}) {
		matched := false
		when ODIN_OS == .Windows {
			matched = len(norm) > len(prefix) && strings.equal_fold(norm[:len(prefix)], prefix)
		} else {
			matched = strings.has_prefix(norm, prefix)
		}
		if !matched do continue
		rest := norm[len(prefix):]
		i := strings.index(rest, "/")
		if i > 0 {
			tail := rest[i + 1:]
			when ODIN_OS == .Windows {
				if strings.equal_fold(tail, "assets") do return true
			} else {
				if tail == "assets" do return true
			}
		}
	}
	return false
}

// "<packages>/<name>/assets" -> "<name>".
project_package_root_name :: proc(path: string) -> string {
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	for prefix in ([?]string{fmt.tprintf("%s/", strings.trim_right(project_packages_path(), "/")), "packages/", "haati/packages/"}) {
		matched := false
		when ODIN_OS == .Windows {
			matched = len(norm) > len(prefix) && strings.equal_fold(norm[:len(prefix)], prefix)
		} else {
			matched = strings.has_prefix(norm, prefix)
		}
		if matched {
			rest := norm[len(prefix):]
			idx := strings.index(rest, "/")
			return idx < 0 ? rest : rest[:idx]
		}
	}
	return path
}

// Roots (Assets, Packages, ProjectSettings, haati.project, each package) are
// structural: no rename, duplicate, move, or delete on the row itself.
project_path_is_protected :: proc(path: string) -> bool {
	if file_exp.fe_is_protected_project_path(path) do return true
	if projectViewData.rootPath != "" && engine.paths_equal(path, projectViewData.rootPath) do return true
	if engine.paths_equal(path, project_packages_path()) do return true
	return project_path_is_package_root(path)
}

_project_package_asset_count :: proc(assets_path: string) -> int {
	norm_ap, _ := strings.replace_all(assets_path, "\\", "/", context.temp_allocator)
	norm_ap = strings.trim_right(norm_ap, "/")
	prefix := fmt.tprintf("%s/", norm_ap)
	count := 0
	for path in engine.asset_db.path_to_guid {
		np, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
		when ODIN_OS == .Windows {
			if len(np) >= len(prefix) && strings.equal_fold(np[:len(prefix)], prefix) do count += 1
		} else {
			if strings.has_prefix(np, prefix) do count += 1
		}
	}
	return count
}

// The package inspector's dependency rows: a click pings the package's row
// under the Packages node, a double click selects it (which inspects it).
package_reveal :: proc(pkg: string, select: bool) {
	_project_reveal_path(strings.join({project_packages_path(), pkg, "assets"}, "/", context.temp_allocator), select)
}

// The inspector package can't import the editor root (cycle), so the editor
// injects it, the way the samples section is.
@(init)
_package_reveal_hook :: proc "contextless" () {
	inspector.package_reveal = package_reveal
}
