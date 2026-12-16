package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import im "haati:external/odin-imgui"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import cs "haati:editor/code_studio"
import "../engine"

@(private = "file")
_tc_picker: _Async_Folder_Picker

@(private = "file")
_tc_ui: struct {
	initialized:          bool,
	custom_buf:           [512]u8,
	mode:                 engine.Odin_Toolchain_Mode,
	probe_mu:             sync.Mutex,
	probe_fence:          engine.Job_Fence,
	probe_in_flight:      bool,
	probed_exe:           string,
	probed_ver:           string,
	banner_dismissed:     bool,
	trigger_on_pick_save: bool,

	// Cached toolchain resolution (refreshed on init/apply/typing, zero per-frame PATH walks)
	cache_valid:          bool,
	cached_info:          engine.Odin_Toolchain_Info,
	cached_bundled_avail: bool,
	cached_has_sys:       bool,
	cached_sys_exe:       string,
	cached_setup_done:    bool,
	cached_cand_valid:    bool,
	cached_cand_key:      string,
	cached_cand_info:     engine.Odin_Toolchain_Info,
}

@(private = "file")
_tc_free_info :: proc(info: ^engine.Odin_Toolchain_Info, alloc: runtime.Allocator) {
	if info.exe_path != ""    do delete(info.exe_path, alloc)
	if info.root_dir != ""    do delete(info.root_dir, alloc)
	if info.version_str != "" do delete(info.version_str, alloc)
	info^ = {}
}

@(private = "file")
_tc_clone_info :: proc(src: engine.Odin_Toolchain_Info, alloc: runtime.Allocator) -> engine.Odin_Toolchain_Info {
	out := src
	out.exe_path    = src.exe_path != ""    ? strings.clone(src.exe_path, alloc)    : ""
	out.root_dir    = src.root_dir != ""    ? strings.clone(src.root_dir, alloc)    : ""
	out.version_str = src.version_str != "" ? strings.clone(src.version_str, alloc) : ""
	return out
}

@(private = "file")
_tc_refresh_cache :: proc() {
	def_alloc := runtime.default_allocator()
	_tc_free_info(&_tc_ui.cached_info, def_alloc)
	if _tc_ui.cached_sys_exe != "" {
		delete(_tc_ui.cached_sys_exe, def_alloc)
		_tc_ui.cached_sys_exe = ""
	}
	_, _, setup_done := engine.odin_toolchain_get_config(context.temp_allocator)
	_tc_ui.cached_setup_done    = setup_done
	_tc_ui.cached_info          = _tc_clone_info(engine.resolve_odin_toolchain(context.temp_allocator), def_alloc)
	_tc_ui.cached_bundled_avail = engine.resolve_odin_bundled_available()
	sys_exe, has_sys := engine.resolve_odin_system_path(context.temp_allocator)
	_tc_ui.cached_has_sys = has_sys
	if has_sys && sys_exe != "" {
		_tc_ui.cached_sys_exe = strings.clone(sys_exe, def_alloc)
	}
	_tc_ui.cache_valid = true
}

@(private = "file")
_tc_get_cached_cand :: proc(typed: string) -> engine.Odin_Toolchain_Info {
	if !_tc_ui.cached_cand_valid || _tc_ui.cached_cand_key != typed {
		def_alloc := runtime.default_allocator()
		if _tc_ui.cached_cand_key != "" {
			delete(_tc_ui.cached_cand_key, def_alloc)
			_tc_ui.cached_cand_key = ""
		}
		_tc_free_info(&_tc_ui.cached_cand_info, def_alloc)
		_tc_ui.cached_cand_key   = strings.clone(typed, def_alloc)
		_tc_ui.cached_cand_info  = _tc_clone_info(engine.validate_odin_toolchain(typed, false, context.temp_allocator), def_alloc)
		_tc_ui.cached_cand_valid = true
	}
	return _tc_ui.cached_cand_info
}

@(private = "file")
_tc_buf_str :: proc(buf: []u8) -> string {
	return strings.trim_space(widgets.buf_str(buf))
}

@(private = "file")
_tc_ensure_init :: proc() {
	if _tc_ui.initialized do return
	_tc_ui.initialized = true
	m, cp, _ := engine.odin_toolchain_get_config(context.temp_allocator)
	_tc_ui.mode = m
	widgets.buf_set(_tc_ui.custom_buf[:], cp)
	_tc_refresh_cache()
}

@(private = "file")
_tc_open_folder_picker :: proc(default_dir: string, auto_save_on_pick: bool) {
	_tc_ensure_init()
	if _async_folder_picker_open(&_tc_picker, default_dir, "Select Odin Toolchain Folder (containing base/, core/, vendor/)") {
		_tc_ui.trigger_on_pick_save = auto_save_on_pick
	}
}

@(private = "file")
_Probe_Args :: struct {
	exe_path: string,
}

@(private = "file")
_tc_probe_job :: proc(user_data: rawptr) {
	args := (^_Probe_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			if args.exe_path != "" do delete(args.exe_path, def_alloc)
			free(args, def_alloc)
		}
	}
	if args == nil || args.exe_path == "" do return

	info := engine.validate_odin_toolchain(args.exe_path, run_version_check = true, allocator = context.temp_allocator)

	sync.mutex_lock(&_tc_ui.probe_mu)
	defer sync.mutex_unlock(&_tc_ui.probe_mu)
	if _tc_ui.probed_ver != "" {
		delete(_tc_ui.probed_ver, def_alloc)
		_tc_ui.probed_ver = ""
	}
	if info.version_str != "" {
		_tc_ui.probed_ver = strings.clone(info.version_str, def_alloc)
	}
	_tc_ui.probe_in_flight = false
}

@(private = "file")
_tc_get_cached_version :: proc(exe_path: string, allocator := context.temp_allocator) -> (ver: string, probing: bool) {
	if exe_path == "" do return "", false
	sync.mutex_lock(&_tc_ui.probe_mu)
	defer sync.mutex_unlock(&_tc_ui.probe_mu)

	if _tc_ui.probed_exe != exe_path && !_tc_ui.probe_in_flight {
		def_alloc := runtime.default_allocator()
		if _tc_ui.probed_exe != "" do delete(_tc_ui.probed_exe, def_alloc)
		if _tc_ui.probed_ver != "" do delete(_tc_ui.probed_ver, def_alloc)
		_tc_ui.probed_exe      = strings.clone(exe_path, def_alloc)
		_tc_ui.probed_ver      = ""
		_tc_ui.probe_in_flight = true

		pa := new(_Probe_Args, def_alloc)
		pa.exe_path = strings.clone(exe_path, def_alloc)
		engine.job_dispatch(_tc_probe_job, pa, &_tc_ui.probe_fence, .Background)
	}
	if _tc_ui.probed_ver != "" {
		return strings.clone(_tc_ui.probed_ver, allocator), _tc_ui.probe_in_flight
	}
	return "", _tc_ui.probe_in_flight
}

@(private = "file")
_tc_apply_and_refresh :: proc(mode: engine.Odin_Toolchain_Mode, custom_path: string) {
	_tc_ui.mode = mode
	widgets.buf_set(_tc_ui.custom_buf[:], custom_path)
	_ = engine.odin_toolchain_save_to_launcher(mode, custom_path, mark_setup_done = true)
	sync.mutex_lock(&_tc_ui.probe_mu)
	if _tc_ui.probed_exe != "" {
		delete(_tc_ui.probed_exe, runtime.default_allocator())
		_tc_ui.probed_exe = ""
	}
	sync.mutex_unlock(&_tc_ui.probe_mu)
	_tc_refresh_cache()
	_tc_on_toolchain_changed()
}

@(private = "file")
_tc_on_toolchain_changed :: proc() {
	cs.invalidate_dynamic_package_cache()
	engine.proc_catalog_refresh_async()
}

@(private = "file")
_tc_poll_folder_picker :: proc() {
	picked, ok := _async_folder_picker_take(&_tc_picker, runtime.default_allocator())
	if !ok do return
	defer delete(picked, runtime.default_allocator())
	do_save := _tc_ui.trigger_on_pick_save
	_tc_ui.trigger_on_pick_save = false
	widgets.buf_set(_tc_ui.custom_buf[:], picked)
	if do_save {
		_tc_apply_and_refresh(.Custom_Path, picked)
	}
}

// Draws the interactive Odin Compiler & Stdlib Root settings card (used in both Project Settings and Project Hub).
draw_odin_toolchain_settings_card :: proc() {
	_tc_ensure_init()
	_tc_poll_folder_picker()
	p := thm.palette()

	im.Spacing()
	im.TextColoredUnformatted(p.accent, "Odin Compiler & Stdlib Toolchain (Zero-Hardcoding Index)")
	im.Separator()

	if !_tc_ui.cache_valid do _tc_refresh_cache()
	info := _tc_ui.cached_info
	ver_str, probing := _tc_get_cached_version(info.exe_path, context.temp_allocator)

	// Live status pill
	if info.ok && info.has_base && info.has_core && info.has_vendor {
		src_lbl := "Bundled tools/odin"
		switch info.source {
		case .Custom:        src_lbl = "Custom Path"
		case .System_PATH:   src_lbl = "System PATH"
		case .Env_Odin_Root: src_lbl = "ODIN_ROOT Env"
		case .Bundled:       src_lbl = "Bundled tools/odin"
		case .None:          src_lbl = "Resolved"
		}
		if ver_str != "" {
			widgets.text_coloredf(p.status_success, "%s Ready (%s) — %s  [base, core, vendor]", icons.ICON_MD_CHECK, src_lbl, ver_str)
		} else if probing {
			widgets.text_coloredf(p.status_success, "%s Ready (%s) — probing version...  [base, core, vendor]", icons.ICON_MD_CHECK, src_lbl)
		} else {
			widgets.text_coloredf(p.status_success, "%s Ready (%s)  [base, core, vendor]", icons.ICON_MD_CHECK, src_lbl)
		}
		im.TextDisabled("Binary: %s", fmt.ctprintf("%s", info.exe_path))
	} else if info.ok {
		widgets.text_coloredf(p.status_warning, "%s Stdlib Incomplete: binary found (%s) but missing base/core/vendor folders", icons.ICON_MD_WARNING, info.exe_path)
	} else {
		widgets.text_coloredf(p.status_error, "%s Odin Compiler Not Found — hot reload & live stdlib IntelliSense require an Odin installation", icons.ICON_MD_WARNING)
	}

	// Mode selector
	mode_labels := [3]cstring{
		"Auto (Bundled tools/odin -> Custom -> System PATH)",
		"Custom Odin Folder or Executable",
		"System PATH / ODIN_ROOT (Ignore Bundled)",
	}
	cur_m := clamp(int(_tc_ui.mode), 0, 2)
	im.SetNextItemWidth(min(im.GetContentRegionAvail().x * 0.65, 380.0))
	if im.BeginCombo("Toolchain Source##odin_tc_mode", mode_labels[cur_m]) {
		for lbl, mi in mode_labels {
			sel := mi == cur_m
			if im.Selectable(lbl, sel) {
				_tc_ui.mode = engine.Odin_Toolchain_Mode(mi)
				if _tc_ui.mode != .Custom_Path {
					_tc_apply_and_refresh(_tc_ui.mode, _tc_buf_str(_tc_ui.custom_buf[:]))
				}
			}
		}
		im.EndCombo()
	}

	// Custom path input + browse
	avail_w := im.GetContentRegionAvail().x
	browse_w := f32(124.0)
	im.SetNextItemWidth(max(avail_w - browse_w - 8.0, 140.0))
	entered := im.InputTextWithHint(
		"##odin_tc_custom_path",
		"C:/Odin  or  C:/Odin/odin.exe",
		cstring(raw_data(_tc_ui.custom_buf[:])),
		len(_tc_ui.custom_buf),
		{.EnterReturnsTrue},
	)
	im.SameLine(0, 6)
	if im.Button(fmt.ctprintf("%s Browse...##odin_tc_browse", icons.ICON_MD_FOLDER_OPEN), {browse_w, 0}) {
		seed := _tc_buf_str(_tc_ui.custom_buf[:])
		if seed == "" || !os.is_dir(seed) {
			seed = info.root_dir
		}
		_tc_open_folder_picker(seed, auto_save_on_pick = true)
	}
	if entered {
		_tc_apply_and_refresh(.Custom_Path, _tc_buf_str(_tc_ui.custom_buf[:]))
	}

	// Inline candidate validation preview when user typed a custom path
	typed := _tc_buf_str(_tc_ui.custom_buf[:])
	if typed != "" {
		cand := _tc_get_cached_cand(typed)
		if !cand.ok {
			widgets.text_coloredf(p.status_error, "Custom path does not contain odin binary: %s", typed)
		} else {
			widgets.text_disabledf("Validated root: %s  (base:%v core:%v vendor:%v)",
				cand.root_dir, cand.has_base, cand.has_core, cand.has_vendor)
		}
	}

	// Quick action row
	if im.SmallButton(fmt.ctprintf("%s Apply & Re-Index##odin_tc_apply", icons.ICON_MD_CHECK)) {
		_tc_apply_and_refresh(_tc_ui.mode, _tc_buf_str(_tc_ui.custom_buf[:]))
	}
	if _tc_ui.cached_bundled_avail {
		im.SameLine(0, 6)
		if im.SmallButton(fmt.ctprintf("%s Use Bundled##odin_tc_bundled", icons.ICON_MD_FOLDER)) {
			_tc_apply_and_refresh(.Auto_Bundled_First, _tc_buf_str(_tc_ui.custom_buf[:]))
		}
	}
	if _tc_ui.cached_has_sys {
		im.SameLine(0, 6)
		if im.SmallButton(fmt.ctprintf("%s Use System (%s)##odin_tc_sys", icons.ICON_MD_TERMINAL, filepath.base(filepath.dir(_tc_ui.cached_sys_exe)))) {
			_tc_apply_and_refresh(.System_PATH, _tc_buf_str(_tc_ui.custom_buf[:]))
		}
	}

	total_syms, total_pkgs, indexing, _ := engine.proc_catalog_stats()
	im.SameLine(0, 10)
	if indexing {
		widgets.text_coloredf(p.accent, "%s Indexing Odin + Engine packages on workers...", icons.ICON_MD_SYNC)
	} else {
		widgets.text_disabledf("Indexed: %d symbols across %d packages", total_syms, total_pkgs)
	}
}

// Draws a non-blocking First-Run / Missing-Odin-Toolchain banner (inline child in Project Hub, floating top banner in Editor).
draw_odin_toolchain_first_run_banner :: proc(is_in_hub: bool) {
	_tc_ensure_init()
	_tc_poll_folder_picker()
	if _tc_ui.banner_dismissed do return

	if !_tc_ui.cache_valid do _tc_refresh_cache()
	setup_done := _tc_ui.cached_setup_done
	info := _tc_ui.cached_info
	if setup_done && info.ok do return

	p := thm.palette()
	is_missing := !info.ok

	_draw_inner := proc(is_in_hub: bool, is_missing: bool, info: engine.Odin_Toolchain_Info, p: thm.Theme_Palette) {
		if is_missing {
			widgets.text_coloredf(p.status_error, "%s  Odin Compiler Not Found (bundled tools/odin is missing and no valid external Odin is configured).", icons.ICON_MD_WARNING)
			if im.SmallButton(fmt.ctprintf("%s Locate Odin Folder...##fr_loc", icons.ICON_MD_FOLDER_OPEN)) {
				_tc_open_folder_picker(_tc_buf_str(_tc_ui.custom_buf[:]), auto_save_on_pick = true)
			}
			if _tc_ui.cached_has_sys {
				im.SameLine(0, 6)
				if im.SmallButton(fmt.ctprintf("%s Use System PATH Odin##fr_sys", icons.ICON_MD_TERMINAL)) {
					_tc_apply_and_refresh(.System_PATH, _tc_buf_str(_tc_ui.custom_buf[:]))
				}
			}
			if !is_in_hub {
				im.SameLine(0, 6)
				if im.SmallButton(fmt.ctprintf("%s Toolchain Settings##fr_cfg", icons.ICON_MD_SETTINGS)) {
					wnd.open_settings_tab("Code & Script IDE")
				}
			}
		} else {
			src_txt := info.source == .Bundled ? "Bundled tools/odin" : (info.source == .System_PATH ? "System PATH Odin" : "External Odin")
			widgets.text_coloredf(p.accent, "%s  First-Run Odin Toolchain: %s detected (%s)", icons.ICON_MD_CODE, src_txt, info.root_dir)
			if im.SmallButton(fmt.ctprintf("%s Keep Default##fr_keep", icons.ICON_MD_CHECK)) {
				m, cp, _ := engine.odin_toolchain_get_config(context.temp_allocator)
				_ = engine.odin_toolchain_save_to_launcher(m, cp, mark_setup_done = true)
				_tc_ui.cached_setup_done = true
				_tc_ui.banner_dismissed = true
			}
			im.SameLine(0, 6)
			if im.SmallButton(fmt.ctprintf("%s Point to Custom Odin...##fr_cust", icons.ICON_MD_FOLDER_OPEN)) {
				_tc_open_folder_picker(info.root_dir, auto_save_on_pick = true)
			}
			if !is_in_hub {
				im.SameLine(0, 6)
				if im.SmallButton(fmt.ctprintf("%s Settings##fr_set", icons.ICON_MD_SETTINGS)) {
					wnd.open_settings_tab("Code & Script IDE")
				}
			}
		}
	}

	if is_in_hub {
		bg_col := is_missing ? thm.with_alpha(p.status_error, 0.14) : thm.with_alpha(p.accent, 0.12)
		im.PushStyleColorImVec4(.ChildBg, bg_col)
		defer im.PopStyleColor(1)
		child_h := is_missing ? max(im.GetFrameHeight() * 2.4, 62.0) : max(im.GetFrameHeight() * 1.9, 44.0)
		if im.BeginChild("##odin_tc_first_run_banner", {0, child_h}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse}) {
			_draw_inner(true, is_missing, info, p)
		}
		im.EndChild()
	} else {
		if vp := im.GetMainViewport(); vp != nil {
			im.SetNextWindowViewport(vp.ID_)
			im.SetNextWindowPos({vp.WorkPos.x + vp.WorkSize.x * 0.5, vp.WorkPos.y + 42.0}, .Appearing, {0.5, 0.0})
		}
		im.PushStyleColorImVec4(.WindowBg, p.bg_elevated)
		im.PushStyleColorImVec4(.Border, is_missing ? thm.with_alpha(p.status_error, 0.90) : thm.with_alpha(p.accent, 0.85))
		im.PushStyleVar(.WindowRounding, 8.0)
		im.PushStyleVar(.WindowBorderSize, 1.5)
		im.PushStyleVarImVec2(.WindowPadding, im.Vec2{12, 8})
		defer {
			im.PopStyleVar(3)
			im.PopStyleColor(2)
		}
		flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoScrollbar, .NoCollapse, .AlwaysAutoResize, .NoSavedSettings, .NoFocusOnAppearing, .NoNavInputs, .NoNavFocus, .NoDocking}
		if im.Begin("##odin_tc_editor_banner", nil, flags) {
			_draw_inner(false, is_missing, info, p)
		}
		im.End()
	}
}

odin_toolchain_ui_shutdown :: proc() {
	// Wait for any in-flight background probe job BEFORE destroying _tc_ui.probe_mu or zeroing _tc_ui!
	engine.job_wait(&_tc_ui.probe_fence)

	def_alloc := runtime.default_allocator()
	_async_folder_picker_clear(&_tc_picker)

	sync.mutex_lock(&_tc_ui.probe_mu)
	if _tc_ui.probed_exe != "" {
		delete(_tc_ui.probed_exe, def_alloc)
		_tc_ui.probed_exe = ""
	}
	if _tc_ui.probed_ver != "" {
		delete(_tc_ui.probed_ver, def_alloc)
		_tc_ui.probed_ver = ""
	}
	_tc_ui.probe_in_flight = false
	sync.mutex_unlock(&_tc_ui.probe_mu)

	_tc_free_info(&_tc_ui.cached_info, def_alloc)
	if _tc_ui.cached_sys_exe != "" do delete(_tc_ui.cached_sys_exe, def_alloc)
	if _tc_ui.cached_cand_key != "" do delete(_tc_ui.cached_cand_key, def_alloc)
	_tc_free_info(&_tc_ui.cached_cand_info, def_alloc)
	_tc_ui = {}
}
