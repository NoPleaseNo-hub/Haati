package editor

// Project Settings > Plugins. Lists every folder in plugins/ (repository root,
// one level above the working directory) with a toggle: on means a symlink to
// it exists in packages/, which is what enables a plugin (docs/Plugins.md,
// Folder structure). The filesystem IS the state, so nothing persists here.
//
// Code changes apply on the next build: the tab offers Relaunch once a toggle
// changed. Assets mount right away through the refresh.

import "core:fmt"
import "core:os"
import "core:strings"
import im "haati:external/odin-imgui"
import "haati:engine_editor/asset_pipeline"
import "haati:editor/icons"
import "haati:editor/widgets"
import "../engine"

Plugin_Link_State :: enum {
	Off,       // nothing in packages/ for this plugin
	Linked,    // packages/<name> is a symlink: enabled
	Directory, // packages/<name> is a real directory: a copy, not toggled here
}

Plugin_Entry :: struct {
	name:  string, // temp
	state: Plugin_Link_State,
}

// Built-in core modules live under `core_components/` (always mounted, never
// listed as toggleable plugins). `plugins/` holds optional/pluggable modules.
is_core_engine_module :: proc(name: string) -> bool {
	switch name {
	case "app",
		"audio",
		"essentials",
		"haati_ui",
		"input_manager",
		"motion",
		"physics3d",
		"physics_sdf",
		"sprites",
		"text":
		return true
	}
	return false
}

// Lists built-in core modules from `core_components/` (read-only status display).
core_modules_list :: proc() -> []Plugin_Entry {
	core_dir := engine.engine_core_components_dir(context.temp_allocator)
	pkgs_dir := project_packages_path()
	entries, ok := project_dir_listing(core_dir)
	if !ok do return nil
	pkg_entries, _ := project_dir_listing(pkgs_dir)
	out := make([dynamic]Plugin_Entry, context.temp_allocator)
	for entry in entries {
		if !entry.is_dir || strings.has_prefix(entry.name, ".") || entry.name == "plugin_example" do continue
		state := Plugin_Link_State.Off
		for pe in pkg_entries {
			when ODIN_OS == .Windows {
				match := strings.equal_fold(pe.name, entry.name)
			} else {
				match := pe.name == entry.name
			}
			if match {
				state = pe.is_link ? .Linked : .Directory
				break
			}
		}
		append(&out, Plugin_Entry{name = strings.clone(entry.name, context.temp_allocator), state = state})
	}
	return out[:]
}

project_plugins_register :: proc() {
	settings_add_custom_tab("Plugins", project_plugins_draw)
}

// Temp-allocated, sorted by the dir cache (zero per-frame os.lstat syscalls).
plugins_list :: proc() -> []Plugin_Entry {
	plugins_dir := engine.engine_plugins_dir(context.temp_allocator)
	pkgs_dir := project_packages_path()
	entries, ok := project_dir_listing(plugins_dir)
	if !ok do return nil
	pkg_entries, _ := project_dir_listing(pkgs_dir)
	out := make([dynamic]Plugin_Entry, context.temp_allocator)
	for entry in entries {
		if !entry.is_dir || strings.has_prefix(entry.name, ".") || entry.name == "plugin_example" do continue
		state := Plugin_Link_State.Off
		for pe in pkg_entries {
			when ODIN_OS == .Windows {
				match := strings.equal_fold(pe.name, entry.name)
			} else {
				match := pe.name == entry.name
			}
			if match {
				state = pe.is_link ? .Linked : .Directory
				break
			}
		}
		append(&out, Plugin_Entry{name = strings.clone(entry.name, context.temp_allocator), state = state})
	}
	return out[:]
}

@(private = "file")
_plugin_name_match :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	} else {
		return a == b
	}
}

@(private = "file")
_plugin_set_list_membership :: proc(list_path, name: string, present: bool) {
	kept := make([dynamic]string, context.temp_allocator)
	already := false
	if data, err := os.read_entire_file(list_path, context.temp_allocator); err == nil {
		text := string(data)
		for raw_line in strings.split_lines_iterator(&text) {
			line := strings.trim_space(raw_line)
			if line == "" || strings.has_prefix(line, "#") do continue
			if _plugin_name_match(line, name) {
				if present && !already {
					append(&kept, name)
					already = true
				}
				continue
			}
			append(&kept, line)
		}
	} else if !present {
		return
	}
	if present && !already {
		append(&kept, name)
	}
	if len(kept) == 0 {
		_ = os.remove(list_path)
		return
	}
	body := fmt.tprintf("%s\n", strings.join(kept[:], "\n", context.temp_allocator))
	_ = os.write_entire_file(list_path, transmute([]byte)body)
}

@(private = "file")
_plugin_after_change :: proc(verb, name: string) {
	asset_pipeline.asset_db_refresh_async()
	project_dir_cache_invalidate()
	fmt.printfln("[Editor] %s plugin %s - code changes apply after Relaunch", verb, name)
}

@(private = "file")
_plugin_enable :: proc(name: string) {
	if engine.has_active_project() do return
	pkgs := project_packages_path()
	link := fmt.tprintf("%s/%s", pkgs, name)
	target := fmt.tprintf("%s/%s", engine.engine_plugins_dir(context.temp_allocator), name)
	if !engine.os_create_dir_link(link, target) {
		fmt.printfln("[Editor] Enable plugin: link %s -> %s failed", link, target)
		return
	}
	_plugin_set_list_membership(fmt.tprintf("%s/.disabled_plugins", pkgs), name, false)
	_plugin_set_list_membership(fmt.tprintf("%s/.enabled_plugins", pkgs), name, true)
	_plugin_after_change("Enabled", name)
}

// Only ever removes a symlink/junction. A real directory in packages/ is
// someone's copy and stays.
@(private = "file")
_plugin_disable :: proc(name: string) {
	if engine.has_active_project() do return
	if is_core_engine_module(name) do return
	pkgs := project_packages_path()
	link := fmt.tprintf("%s/%s", pkgs, name)
	info, lerr := os.lstat(link, context.temp_allocator)
	if lerr != nil || info.type != .Symlink do return
	if !engine.os_remove_dir_link(link) {
		fmt.printfln("[Editor] Disable plugin: unlink %s failed", link)
		return
	}
	_plugin_set_list_membership(fmt.tprintf("%s/.enabled_plugins", pkgs), name, false)
	_plugin_set_list_membership(fmt.tprintf("%s/.disabled_plugins", pkgs), name, true)
	_plugin_after_change("Disabled", name)
}

project_plugins_draw :: proc() {
	plugins := plugins_list()
	core_mods := core_modules_list()
	readonly_proj := engine.has_active_project()

	// Fixed top part: what the toggles do, and the way to apply them.
	im.TextDisabled("Optional plugins in `plugins/` can be plugged or unplugged via symlinks in `haati/packages/`.")
	if readonly_proj {
		im.TextColored({0.95, 0.72, 0.28, 1.0}, "Read-only while an external project is open (engine plugins live in Haati_Engine/haati/packages/).")
	}
	im.AlignTextToFramePadding()
	im.BeginDisabled(relaunch_pending())
	if im.Button(icons.ICON_MD_REFRESH + " Relaunch") do relaunch_request()
	im.EndDisabled()
	im.SameLine()
	im.TextDisabled("to rebuild and apply changes")
	im.Spacing()

	if len(core_mods) > 0 && im.CollapsingHeader("Built-in Core Modules (core_components/)") {
		im.TextDisabled("Always active engine modules (not optional plugins):")
		for cm in core_mods {
			im.BulletText("%s", strings.clone_to_cstring(cm.name, context.temp_allocator))
		}
		im.Spacing()
	}

	im.SeparatorText("Optional Plugins (plugins/)")
	if len(plugins) == 0 {
		im.TextDisabled("No folders in plugins/")
		return
	}

	flags := im.TableFlags_RowBg | im.TableFlags_ScrollY
	if im.BeginTable("##plugins", 1, flags, {0, 0}) {
		for p in plugins {
			im.PushID(strings.clone_to_cstring(p.name, context.temp_allocator))
			defer im.PopID()
			im.TableNextRow()
			im.TableNextColumn()

			on := p.state != .Off
			im.BeginDisabled(p.state == .Directory || readonly_proj)
			if im.Checkbox(strings.clone_to_cstring(p.name, context.temp_allocator), &on) {
				if on do _plugin_enable(p.name)
				else do _plugin_disable(p.name)
			}
			im.EndDisabled()
			tip: cstring
			if readonly_proj {
				tip = "Engine plugin toggles are read-only while an external project is open. Launch without a project (--no-project) to modify Haati_Engine plugins."
			} else {
				switch p.state {
				case .Linked:    tip = fmt.ctprintf("Enabled: packages/%s -> ../../plugins/%s", p.name, p.name)
				case .Off:       tip = fmt.ctprintf("Disabled: enable to link plugins/%s", p.name)
				case .Directory: tip = fmt.ctprintf("packages/%s is a real directory (a copy), not a link", p.name)
				}
			}
			widgets.tooltip(tip, im.HoveredFlags_AllowWhenDisabled)
		}
		im.EndTable()
	}
}
