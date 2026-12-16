package gen_facts

// Plugin dependencies (docs/Plugins.md), read from import lines:
//
// - Integration subpackage: a plugin's subfolder that imports another plugin
//   compiles only while that plugin is installed. The prebuild scan skips the
//   folder, and packages_gen skips its tests, when plugin_dir_missing_dep
//   reports a missing plugin.
// - Hard dependency: an import of another plugin from a plugin's root, its
//   editor/, its tests/ or a subpackage those import (plugin_walk). Prebuild
//   checks them, and the dependencies each haati.plugin declares, before
//   anything compiles, so a missing plugin is named instead of failing the
//   Odin build on a path.

import "core:os"
import "core:slice"
import "core:strings"
import catalog "haati:engine/catalog"

PLUGINS_ROOT :: "haati/packages"

// Every plugin/module manifest at its root: identity and dependencies.
// `haati deps` gathers the dependencies; a developer may edit them.
PLUGIN_MANIFEST :: "haati.plugin"

Plugin_Manifest :: struct {
	name:                string,
	guid:                string, // the plugin's identity, minted when the manifest is made
	description:         string,
	dependencies:        []string,
	editor_only:         bool,   // when true, linked into the editor/tests registration bundle, omitted from standalone shipping hosts (e.g. packages/app)
	disabled_by_default: bool,   // when true, ensure_package_links leaves the plugin unlinked unless explicitly enabled
}

// One `import "haati:packages/..."` line.
Plugin_Import :: struct {
	file: string, // the importing file, "<dir>/<name>.odin"
	line: int, // 1-based
	path: string, // after "haati:packages/": "sequencer" or "sequencer/core"
}

// A reason `plugin` needs `needs`: an import at file:line, or content (`why`
// says what it uses).
Plugin_Dep_Use :: struct {
	plugin: string,
	needs:  string,
	file:   string,
	line:   int, // 0 for content and for a declaration in the manifest
	why:    string,
}

// The plugin an import path names: its first segment.
plugin_import_name :: proc(path: string) -> string {
	if i := strings.index_byte(path, '/'); i >= 0 do return path[:i]
	return path
}

plugin_installed :: proc(name: string, root := PLUGINS_ROOT) -> bool {
	return os.is_dir(strings.join({root, name}, "/", context.temp_allocator))
}

// `dir`'s own hand-written .odin files, sorted (temp). Generated files are
// prebuild's own output from the last run, rewritten after the checks that
// read these: they are left out.
plugin_dir_odin_files :: proc(dir: string) -> [dynamic]string {
	files := make([dynamic]string, context.temp_allocator)
	handle, err := os.open(dir)
	if err != nil do return files
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return files
	defer os.file_info_slice_delete(entries, context.temp_allocator)
	for entry in entries {
		if entry.type == .Directory || !strings.has_suffix(entry.name, ".odin") do continue
		if strings.has_suffix(entry.name, "_generated.odin") do continue
		append(&files, strings.join({dir, entry.name}, "/", context.temp_allocator))
	}
	slice.sort(files[:])
	return files
}

// Strips leading `@(...)` attributes (e.g. `@(require) import ...`) and returns
// the remainder of the statement.
@(private = "file")
_strip_leading_attrs :: proc(s: string) -> string {
	cur := strings.trim_left_space(s)
	for strings.has_prefix(cur, "@") {
		if len(cur) >= 2 && cur[1] == '(' {
			depth := 0
			in_str := false
			esc := false
			end := -1
			for i := 1; i < len(cur); i += 1 {
				c := cur[i]
				if in_str {
					if esc {
						esc = false
					} else if c == '\\' {
						esc = true
					} else if c == '"' {
						in_str = false
					}
					continue
				}
				switch c {
				case '"': in_str = true
				case '(': depth += 1
				case ')':
					depth -= 1
					if depth == 0 {
						end = i + 1
						break
					}
				}
				if end >= 0 do break
			}
			if end < 0 do break
			cur = strings.trim_left_space(cur[end:])
		} else {
			i := 1
			for i < len(cur) && cur[i] != ' ' && cur[i] != '\t' do i += 1
			cur = strings.trim_left_space(cur[i:])
		}
	}
	return cur
}

// Scans Odin source text for `import` statements targeting `haati:packages/...` or
// `moonhug:packages/...`, skipping nested `/* ... */` block comments, `//` line
// comments, and raw multiline `` `...` `` strings, and supporting `@(require) import`.
plugin_scan_imports_src :: proc(src, path: string, out: ^[dynamic]Plugin_Import) {
	PREFIXES := [?]string{"\"haati:packages/", "\"moonhug:packages/", "`haati:packages/", "`moonhug:packages/"}
	block_depth := 0
	in_raw_str := false
	raw_str_same_line := false
	line_num := 1
	line_buf := strings.builder_make(0, 128, context.temp_allocator)

	flush_line :: proc(line_str, path: string, line_num: int, prefixes: []string, out: ^[dynamic]Plugin_Import) {
		l := _strip_leading_attrs(line_str)
		if !strings.has_prefix(l, "import") do return
		if len(l) == len("import") do return
		next_ch := l[len("import")]
		if next_ch != ' ' && next_ch != '\t' do return
		for prefix in prefixes {
			at := strings.index(l, prefix)
			if at < 0 do continue
			quote := prefix[0]
			rest := l[at + len(prefix):]
			end := strings.index_byte(rest, quote)
			if end <= 0 do continue
			append(out, Plugin_Import{file = path, line = line_num, path = strings.clone(rest[:end], context.temp_allocator)})
			break
		}
	}

	i := 0
	in_line_comment := false
	in_dq_str := false
	dq_esc := false
	for i < len(src) {
		c := src[i]
		if c == '\n' {
			flush_line(strings.to_string(line_buf), path, line_num, PREFIXES[:], out)
			strings.builder_reset(&line_buf)
			line_num += 1
			in_line_comment = false
			in_dq_str = false
			dq_esc = false
			raw_str_same_line = false
			i += 1
			continue
		}
		if in_line_comment {
			i += 1
			continue
		}
		if in_raw_str {
			if raw_str_same_line && c != '\r' do strings.write_byte(&line_buf, c)
			if c == '`' {
				in_raw_str = false
				raw_str_same_line = false
			}
			i += 1
			continue
		}
		if block_depth > 0 {
			if c == '/' && i + 1 < len(src) && src[i + 1] == '*' {
				block_depth += 1
				i += 2
				continue
			}
			if c == '*' && i + 1 < len(src) && src[i + 1] == '/' {
				block_depth -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if in_dq_str {
			strings.write_byte(&line_buf, c)
			if dq_esc {
				dq_esc = false
			} else if c == '\\' {
				dq_esc = true
			} else if c == '"' {
				in_dq_str = false
			}
			i += 1
			continue
		}
		if c == '/' && i + 1 < len(src) && src[i + 1] == '/' {
			in_line_comment = true
			i += 2
			continue
		}
		if c == '/' && i + 1 < len(src) && src[i + 1] == '*' {
			block_depth += 1
			i += 2
			continue
		}
		if c == '`' {
			in_raw_str = true
			raw_str_same_line = true
			strings.write_byte(&line_buf, c)
			i += 1
			continue
		}
		if c == '"' {
			in_dq_str = true
		}
		if c != '\r' do strings.write_byte(&line_buf, c)
		i += 1
	}
	if strings.builder_len(line_buf) > 0 {
		flush_line(strings.to_string(line_buf), path, line_num, PREFIXES[:], out)
	}
}

// Every plugin import in `dir`'s own .odin files, in file order (temp).
// Accepts both `haati:packages/...` and legacy `moonhug:packages/...` (so
// external plugins importing legacy paths resolve dependencies cleanly).
plugin_dir_imports :: proc(dir: string) -> [dynamic]Plugin_Import {
	out := make([dynamic]Plugin_Import, context.temp_allocator)
	for path in plugin_dir_odin_files(dir) {
		data, ferr := os.read_entire_file(path, context.temp_allocator)
		if ferr != nil do continue
		plugin_scan_imports_src(string(data), path, &out)
	}
	return out
}

// The first plugin an import in `dir`'s own .odin files names that is not
// installed.
plugin_dir_missing_dep :: proc(dir: string) -> (missing: string, is_missing: bool) {
	for imp in plugin_dir_imports(dir) {
		name := plugin_import_name(imp.path)
		if !plugin_installed(name) do return name, true
	}
	return "", false
}

// The folder a package import path lives in, from `dirs` (package name -> its
// folder). ok=false when the package is not in `dirs`.
plugin_path_dir :: proc(dirs: map[string]string, path: string) -> (dir: string, ok: bool) {
	name := plugin_import_name(path)
	base, has := dirs[name]
	if !has do return "", false
	if path == name do return base, true
	return strings.join({base, path[len(name) + 1:]}, "/", context.temp_allocator), true
}

// Plugin `name`'s hard dependencies from code, one use per import (temp), and
// the folders the walk read. Walked: the plugin's root, editor/ and tests/,
// then every subpackage those import, transitively. That includes another
// plugin's subpackage (a sample importing animation/sequencer needs the
// sequencer). The plugin's own integration subpackages are not reached:
// nothing of the plugin imports them. Another plugin's root is not walked
// either: that plugin's own dependencies cover it. `dirs` maps package names
// to folders, and a package missing from it is not walked.
plugin_walk :: proc(name: string, dirs: map[string]string) -> (uses: [dynamic]Plugin_Dep_Use, reached: map[string]bool) {
	uses = make([dynamic]Plugin_Dep_Use, context.temp_allocator)
	reached = make(map[string]bool, context.temp_allocator)
	base, has := dirs[name]
	if !has do return
	queue := make([dynamic]string, context.temp_allocator)
	append(&queue, base, strings.join({base, "editor"}, "/", context.temp_allocator), strings.join({base, "tests"}, "/", context.temp_allocator))
	for len(queue) > 0 {
		dir := pop_front(&queue)
		if reached[dir] do continue
		reached[dir] = true
		for imp in plugin_dir_imports(dir) {
			dep := plugin_import_name(imp.path)
			if dep != name do append(&uses, Plugin_Dep_Use{plugin = name, needs = dep, file = imp.file, line = imp.line})
			if imp.path == dep do continue
			if sub, ok := plugin_path_dir(dirs, imp.path); ok do append(&queue, sub)
		}
	}
	return
}

// The manifest in `dir` (strings on `allocator`). Reads `haati.plugin` (Zero-JSON Haati-KV).
plugin_manifest_read :: proc(dir: string, allocator := context.temp_allocator) -> (m: Plugin_Manifest, found: bool, ok: bool) {
	path := strings.join({dir, PLUGIN_MANIFEST}, "/", context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return {}, false, false
	kv, pok := catalog.kv_parse_flat(string(data), context.temp_allocator)
	if !pok do return {}, true, false
	m = Plugin_Manifest{
		name                = strings.clone(kv["name"] or_else "", allocator),
		guid                = strings.clone(kv["guid"] or_else "", allocator),
		description         = strings.clone(kv["description"] or_else "", allocator),
		dependencies        = catalog.kv_split_list(kv["dependencies"] or_else "", allocator),
		editor_only         = catalog.kv_parse_bool(kv["editor_only"] or_else ""),
		disabled_by_default = catalog.kv_parse_bool(kv["disabled_by_default"] or_else ""),
	}
	return m, true, true
}
