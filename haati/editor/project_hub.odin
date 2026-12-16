package editor

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import sdl "vendor:sdl3"
import im "haati:external/odin-imgui"
import "haati:editor/icons"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import gfx "../engine/gfx"
import "../engine"
import "../engine/registration"

@(private = "file")
_Picker_Purpose :: enum {
	Open_Project,
	New_Project_Parent,
	Workspace_Scan_Root,
}

@(private = "file")
_Hub_Nav_Tab :: enum u8 {
	Projects_Split = 0, // Full resizable multi-pane Hub (Projects + Inspector/Open + Quick Create)
	New_Project    = 1, // Dedicated spacious Template Gallery + New Project Studio
	Open_Workspace = 2, // Open External Folder + Custom Workspace Root Scanner
}

@(private = "file")
_Hub_List_Filter :: enum u8 {
	Split_Sections = 0, // Resizable top (Recent) / bottom (Workspace) split panes
	All_Unified    = 1,
	Recent_Only    = 2,
	Workspace_Only = 3,
}

@(private = "file")
_Hub_Workspace_Entry :: struct {
	name:          string,
	path:          string,
	has_odin_code: bool,
	main_scene:    string,
}

@(private = "file")
_Hub_Proj_Meta :: struct {
	exists:        bool,
	has_odin:      bool,
	needs_rebuild: bool,
	main_scene:    string,
}

@(private = "package")
_Async_Folder_Picker :: struct {
	mu:    sync.Mutex,
	open:  bool,
	ready: bool,
	path:  string,
}

@(private = "file")
_picker: _Async_Folder_Picker
@(private = "file")
_picker_purpose: _Picker_Purpose

@(private = "file")
_hub: struct {
	initialized:        bool,
	modal_open:         bool,
	modal_open_pending: bool,

	nav_tab:            _Hub_Nav_Tab,
	list_filter:        _Hub_List_Filter,
	sort_alpha:         bool,
	selected_template:  engine.Project_Template_Kind,
	selected_proj_path: [512]u8,
	selected_proj_name: [128]u8,

	search_buf:         [128]u8,
	browse_path_buf:    [512]u8,
	new_name_buf:       [128]u8,
	new_parent_buf:     [512]u8,
	workspace_dir_buf:  [512]u8,
	status_msg:         [512]u8,
	status_is_error:    bool,

	launcher_loaded:    bool,
	launcher_cfg:       engine.Launcher_Config,
	workspace_scanned:  bool,
	workspace_projects: [dynamic]_Hub_Workspace_Entry,
	proj_meta:          map[string]_Hub_Proj_Meta,
	pending_refresh:    bool,

	// Persisted user-resizable layout proportions & scale (default 1.00 = 100%)
	zoom:               f32,
	nav_width:          f32,
	left_ratio:         f32,
	lists_ratio:        f32,
	right_top_ratio:    f32,
	prefs_dirty:        bool,
}

@(private = "file")
_buf_str :: proc(buf: []u8) -> string {
	return strings.trim_space(widgets.buf_str(buf))
}

@(private = "file")
_set_status :: proc(msg: string, is_error: bool) {
	widgets.buf_set(_hub.status_msg[:], msg)
	_hub.status_is_error = is_error
}

@(private = "file")
_save_hub_prefs :: proc(update_ws := false) {
	ws_custom := ""
	if update_ws {
		cand := _buf_str(_hub.workspace_dir_buf[:])
		def_umb := _default_umbrella_dir(context.temp_allocator)
		if cand != "" && !engine.paths_equal(cand, def_umb) {
			ws_custom = cand
		}
	}
	_ = engine.launcher_save_hub_preferences(
		_hub.zoom,
		_hub.nav_width,
		_hub.left_ratio,
		_hub.lists_ratio,
		_hub.right_top_ratio,
		ws_custom,
		update_ws,
	)
	_hub.prefs_dirty = false
}

@(private = "file")
_SDL_Folder_Picker_UD :: struct {
	picker: ^_Async_Folder_Picker,
	loc:    cstring,
}

@(private = "package")
_async_folder_picker_store :: proc(p: ^_Async_Folder_Picker, raw_s: string) {
	if p == nil do return
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	p.open = false
	if raw_s != "" {
		if p.path != "" {
			delete(p.path, runtime.default_allocator())
			p.path = ""
		}
		trimmed := strings.trim_right(raw_s, "/\\")
		norm, was_alloc := strings.replace_all(trimmed, "\\", "/", runtime.default_allocator())
		if !was_alloc {
			norm = strings.clone(trimmed, runtime.default_allocator())
		}
		p.path = norm
		p.ready = true
	}
}

@(private = "file")
_shared_folder_dialog_cb :: proc "c" (userdata: rawptr, filelist: [^]cstring, filter: c.int) {
	_ = filter
	context = runtime.default_context()
	ud := (^_SDL_Folder_Picker_UD)(userdata)
	p: ^_Async_Folder_Picker
	if ud != nil {
		p = ud.picker
		if ud.loc != nil do delete(ud.loc, runtime.default_allocator())
		free(ud, runtime.default_allocator())
	}
	raw_s := ""
	if filelist != nil && filelist[0] != nil {
		raw_s = string(filelist[0])
	}
	_async_folder_picker_store(p, raw_s)
}

@(private = "file")
_shared_native_folder_dialog_cb :: proc(userdata: rawptr, selected_dir: string) {
	_async_folder_picker_store((^_Async_Folder_Picker)(userdata), selected_dir)
}

@(private = "package")
_async_folder_picker_open :: proc(p: ^_Async_Folder_Picker, default_dir: string, title: string) -> bool {
	if p == nil do return false
	sync.mutex_lock(&p.mu)
	already_open := p.open
	if !already_open {
		p.open  = true
		p.ready = false
	}
	sync.mutex_unlock(&p.mu)
	if already_open do return false

	when ODIN_OS == .Windows {
		hwnd := sdl.GetPointerProperty(sdl.GetWindowProperties(gfx.window()), sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil)
		engine.os_pick_folder_async(hwnd, default_dir, title, _shared_native_folder_dialog_cb, p)
	} else {
		loc: cstring = nil
		if default_dir != "" && os.is_dir(default_dir) {
			loc = strings.clone_to_cstring(default_dir, runtime.default_allocator())
		}
		ud := new(_SDL_Folder_Picker_UD, runtime.default_allocator())
		ud^ = _SDL_Folder_Picker_UD{picker = p, loc = loc}
		sdl.ShowOpenFolderDialog(_shared_folder_dialog_cb, ud, gfx.window(), loc, false)
	}
	return true
}

@(private = "package")
_async_folder_picker_take :: proc(p: ^_Async_Folder_Picker, allocator := context.allocator) -> (string, bool) {
	if p == nil do return "", false
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	if !p.ready do return "", false
	picked := p.path
	p.path = ""
	p.ready = false
	if picked == "" do return "", false
	if allocator == runtime.default_allocator() do return picked, true
	out := strings.clone(picked, allocator)
	delete(picked, runtime.default_allocator())
	return out, true
}

@(private = "package")
_async_folder_picker_clear :: proc(p: ^_Async_Folder_Picker) {
	if p == nil do return
	sync.mutex_lock(&p.mu)
	if p.path != "" {
		delete(p.path, runtime.default_allocator())
		p.path = ""
	}
	p.open  = false
	p.ready = false
	sync.mutex_unlock(&p.mu)
}

@(private = "file")
_open_folder_picker :: proc(purpose: _Picker_Purpose, default_dir: string) {
	title := "Select Folder"
	switch purpose {
	case .Open_Project:        title = "Select Haati Project Folder"
	case .New_Project_Parent:  title = "Select Parent Folder for New Project"
	case .Workspace_Scan_Root: title = "Select Workspace Folder to Scan for Projects"
	}
	if _async_folder_picker_open(&_picker, default_dir, title) {
		_picker_purpose = purpose
	}
}

@(private = "file")
_default_umbrella_dir :: proc(allocator := context.temp_allocator) -> string {
	eng := engine.engine_root(context.temp_allocator)
	if eng == "" do return ""
	parent := filepath.dir(eng)
	norm, _ := strings.replace_all(parent, "\\", "/", context.temp_allocator)
	return strings.clone(strings.trim_right(norm, "/"), allocator)
}

@(private = "file")
_effective_workspace_dir :: proc(allocator := context.temp_allocator) -> string {
	custom := _buf_str(_hub.workspace_dir_buf[:])
	if custom != "" && os.is_dir(custom) {
		return strings.clone(custom, allocator)
	}
	if _hub.launcher_cfg.custom_workspace_dir != "" && os.is_dir(_hub.launcher_cfg.custom_workspace_dir) {
		return strings.clone(_hub.launcher_cfg.custom_workspace_dir, allocator)
	}
	return _default_umbrella_dir(allocator)
}

@(private = "file")
_clear_proj_meta :: proc() {
	alloc := runtime.default_allocator()
	for k, v in _hub.proj_meta {
		delete(k, alloc)
		if v.main_scene != "" do delete(v.main_scene, alloc)
	}
	clear(&_hub.proj_meta)
}

@(private = "file")
_hub_get_proj_meta :: proc(path: string) -> _Hub_Proj_Meta {
	if path == "" do return {}
	if meta, ok := _hub.proj_meta[path]; ok {
		return meta
	}
	alloc := runtime.default_allocator()
	if _hub.proj_meta == nil {
		_hub.proj_meta = make(map[string]_Hub_Proj_Meta, 16, alloc)
	}
	exists := os.is_dir(path)
	meta := _Hub_Proj_Meta{
		exists        = exists,
		has_odin      = exists && engine.project_dir_has_odin_code(path),
		needs_rebuild = exists && relaunch_needs_project_rebuild(path),
	}
	if exists {
		ms := engine.project_read_main_scene(path, context.temp_allocator)
		if ms != "" do meta.main_scene = strings.clone(ms, alloc)
	}
	_hub.proj_meta[strings.clone(path, alloc)] = meta
	return meta
}

@(private = "file")
_clear_workspace_projects :: proc() {
	alloc := runtime.default_allocator()
	for e in _hub.workspace_projects {
		delete(e.name, alloc)
		delete(e.path, alloc)
		delete(e.main_scene, alloc)
	}
	clear(&_hub.workspace_projects)
}

@(private = "file")
_select_project :: proc(name, path: string) {
	widgets.buf_set(_hub.selected_proj_name[:], name)
	widgets.buf_set(_hub.selected_proj_path[:], path)
}

@(private = "file")
_refresh_launcher_and_workspace :: proc() {
	alloc := runtime.default_allocator()
	engine.launcher_free_config(&_hub.launcher_cfg, alloc)
	_hub.launcher_cfg    = engine.launcher_load_config("", alloc)
	_hub.launcher_loaded = true

	if _hub.launcher_cfg.custom_workspace_dir != "" && _buf_str(_hub.workspace_dir_buf[:]) == "" {
		widgets.buf_set(_hub.workspace_dir_buf[:], _hub.launcher_cfg.custom_workspace_dir)
	} else if _buf_str(_hub.workspace_dir_buf[:]) == "" {
		widgets.buf_set(_hub.workspace_dir_buf[:], _default_umbrella_dir(context.temp_allocator))
	}

	_clear_workspace_projects()
	_clear_proj_meta()
	_hub.workspace_scanned = true

	umbrella := _effective_workspace_dir(context.temp_allocator)
	if umbrella != "" && os.is_dir(umbrella) {
		eng_root := engine.engine_root(context.temp_allocator)
		if h, err := os.open(umbrella); err == nil {
			defer os.close(h)
			if entries, rerr := os.read_dir(h, -1, context.temp_allocator); rerr == nil {
				defer os.file_info_slice_delete(entries, context.temp_allocator)
				for e in entries {
					if e.type != .Directory || strings.has_prefix(e.name, ".") do continue
					switch e.name {
					case "Agent_Docs", "Engine_Backups", "Haati_Engine":
						continue
					}
					full, _ := filepath.join({umbrella, e.name}, context.temp_allocator)
					norm, _ := strings.replace_all(full, "\\", "/", context.temp_allocator)
					norm = strings.trim_right(norm, "/")
					if engine.paths_equal(norm, eng_root) do continue
					if !engine.project_is_valid_dir(norm) do continue

					in_recents := false
					for r in _hub.launcher_cfg.recent_projects {
						if engine.paths_equal(r.path, norm) {
							in_recents = true
							break
						}
					}
					if in_recents do continue

					disp  := engine.project_read_display_name(norm, context.temp_allocator)
					m_scn := engine.project_read_main_scene(norm, context.temp_allocator)
					append(&_hub.workspace_projects, _Hub_Workspace_Entry{
						name          = strings.clone(disp, alloc),
						path          = strings.clone(norm, alloc),
						has_odin_code = engine.project_dir_has_odin_code(norm),
						main_scene    = strings.clone(m_scn, alloc),
					})
				}
			}
		}
	}

	// Default selection to active project or top recent/workspace project if none selected
	if _buf_str(_hub.selected_proj_path[:]) == "" {
		if cur := engine.active_project_root(); cur != "" {
			_select_project(engine.active_project_name(), cur)
		} else if len(_hub.launcher_cfg.recent_projects) > 0 {
			r0 := _hub.launcher_cfg.recent_projects[0]
			_select_project(r0.name, r0.path)
		} else if len(_hub.workspace_projects) > 0 {
			w0 := _hub.workspace_projects[0]
			_select_project(w0.name, w0.path)
		}
	}
}

@(private = "file")
_ensure_hub_init :: proc() {
	if !_hub.initialized {
		_hub.initialized        = true
		_hub.zoom               = 1.00 // Crisp 100% default scale so nothing overflows by default!
		_hub.nav_width          = 182.0
		_hub.left_ratio         = 0.56
		_hub.lists_ratio        = 0.54
		_hub.right_top_ratio    = 0.44
		_hub.workspace_projects = make([dynamic]_Hub_Workspace_Entry, runtime.default_allocator())
		widgets.buf_set(_hub.new_name_buf[:], "MyHaatiGame")
		if umb := _default_umbrella_dir(context.temp_allocator); umb != "" {
			widgets.buf_set(_hub.new_parent_buf[:], umb)
			widgets.buf_set(_hub.workspace_dir_buf[:], umb)
		}
	}
	if !_hub.launcher_loaded || !_hub.workspace_scanned {
		_refresh_launcher_and_workspace()
		cfg := &_hub.launcher_cfg
		if cfg.hub_zoom >= 0.75 && cfg.hub_zoom <= 1.65 {
			_hub.zoom = cfg.hub_zoom
		}
		if cfg.hub_nav_width >= 136.0 && cfg.hub_nav_width <= 320.0 {
			_hub.nav_width = cfg.hub_nav_width
		}
		if cfg.hub_left_ratio >= 0.30 && cfg.hub_left_ratio <= 0.75 {
			_hub.left_ratio = cfg.hub_left_ratio
		}
		if cfg.hub_lists_ratio >= 0.22 && cfg.hub_lists_ratio <= 0.78 {
			_hub.lists_ratio = cfg.hub_lists_ratio
		}
		if cfg.hub_right_top_ratio >= 0.22 && cfg.hub_right_top_ratio <= 0.78 {
			_hub.right_top_ratio = cfg.hub_right_top_ratio
		}
	}
}

@(private = "file")
_try_open_project :: proc(dir: string) {
	ok, err := open_or_switch_project(dir)
	if !ok {
		_set_status(err, true)
	} else if relaunch_pending() {
		_set_status("Building project gameplay code... Haati Editor will restart into the project.", false)
	}
}

project_hub_notify_relaunch_failed :: proc(headline: string) {
	if !_hub.initialized do return
	if headline != "" {
		_set_status(fmt.tprintf("Build failed: %s", headline), true)
	} else {
		_set_status("Project build failed. Fix compile errors and try opening again.", true)
	}
}

@(private = "file")
_poll_folder_picker :: proc() {
	picked, ok := _async_folder_picker_take(&_picker, context.temp_allocator)
	if !ok do return
	purpose := _picker_purpose

	switch purpose {
	case .Open_Project:
		widgets.buf_set(_hub.browse_path_buf[:], picked)
		if engine.path_overlaps_engine_root(picked) {
			_set_status("Cannot open the Haati Engine directory (or a subfolder of it) as a user project.", true)
		} else if engine.project_is_valid_dir(picked) {
			_try_open_project(picked)
		} else {
			_set_status("Selected folder has no haati.project or assets/ yet — click 'Open Folder' anyway if intentional.", false)
		}
	case .New_Project_Parent:
		widgets.buf_set(_hub.new_parent_buf[:], picked)
		widgets.buf_set(_hub.status_msg[:], "")
	case .Workspace_Scan_Root:
		widgets.buf_set(_hub.workspace_dir_buf[:], picked)
		_save_hub_prefs(update_ws = true)
		_refresh_launcher_and_workspace()
	}
}

project_hub_open_modal :: proc() {
	_ensure_hub_init()
	_refresh_launcher_and_workspace()
	widgets.buf_set(_hub.status_msg[:], "")
	_hub.modal_open         = true
	_hub.modal_open_pending = true
}

@(menu_item={path="File/Project Hub (New & Open)...", order=-100, shortcut="Ctrl+Alt+P"})
file_project_hub_menu :: proc() {
	project_hub_open_modal()
}

// =============================================================================
// Visual Helpers: Visible Resizable Splitters, Relative Timestamps & Responsive Inputs
// =============================================================================

@(private = "file")
_format_relative_time :: proc(unix_sec: i64) -> string {
	if unix_sec <= 0 do return ""
	now_sec := time.now()._nsec / 1_000_000_000
	diff    := now_sec - unix_sec
	if diff < 60        do return "Just now"
	if diff < 3600      do return fmt.tprintf("%dm ago", diff / 60)
	if diff < 86400     do return fmt.tprintf("%dh ago", diff / 3600)
	if diff < 86400 * 30 do return fmt.tprintf("%dd ago", diff / 86400)
	return fmt.tprintf("%dmo ago", max(diff / (86400 * 30), 1))
}

@(private = "file")
_monogram_color :: proc(name: string) -> im.Vec4 {
	h: u32 = 2166136261
	for i := 0; i < len(name); i += 1 {
		h = (h ~ u32(name[i])) * 16777619
	}
	pal := [6]im.Vec4{
		{0.22, 0.56, 0.92, 1.0},
		{0.18, 0.72, 0.54, 1.0},
		{0.58, 0.42, 0.90, 1.0},
		{0.88, 0.54, 0.22, 1.0},
		{0.18, 0.68, 0.78, 1.0},
		{0.82, 0.36, 0.52, 1.0},
	}
	return pal[h % len(pal)]
}

// Wraps `widgets.splitter` and paints a subtle visible pill grip centered in the splitter gap
// so users can immediately see and drag every resizable pane divider!
@(private = "file")
_hub_splitter :: proc(id: cstring, vertical: bool, size1, size2: ^f32, min1, min2: f32) -> bool {
	p   := thm.palette()
	pos := im.GetCursorScreenPos()
	av  := im.GetContentRegionAvail()
	st  := im.GetStyle()
	if !vertical {
		pos.y -= st.ItemSpacing.y
	}
	span_len := vertical ? max(av.y, 0) : max(av.x, 0)
	changed  := widgets.splitter(id, vertical, size1, size2, min1, min2)
	if changed {
		_hub.prefs_dirty = true
	}
	if im.IsItemDeactivatedAfterEdit() && _hub.prefs_dirty {
		_save_hub_prefs()
	}

	// Subtle resting grip pill in the center of the splitter track
	dl   := im.GetWindowDrawList()
	hov  := im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem) || im.IsItemActive()
	gcol := im.GetColorU32ImVec4(hov ? p.accent : thm.with_alpha(p.border_strong, 0.85))
	if vertical && span_len > 36 {
		cx   := pos.x + widgets.SPLITTER_SIZE * 0.5
		cy   := pos.y + span_len * 0.5
		half := min(span_len * 0.18, 22.0)
		im.DrawList_AddRectFilled(dl, {cx - 1.0, cy - half}, {cx + 1.0, cy + half}, gcol, 2.0)
	} else if !vertical && span_len > 36 {
		cx   := pos.x + span_len * 0.5
		cy   := pos.y + widgets.SPLITTER_SIZE * 0.5
		half := min(span_len * 0.14, 24.0)
		im.DrawList_AddRectFilled(dl, {cx - half, cy - 1.0}, {cx + half, cy + 1.0}, gcol, 2.0)
	}
	return changed
}

// Responsive path input + Browse button: measures actual font width of `btn_label` and stacks
// cleanly on a second line if the container is narrow, preventing clipped input boxes!
@(private = "file")
_draw_responsive_path_field :: proc(
	input_id:  cstring,
	hint:      cstring,
	buf:       []u8,
	btn_label: cstring,
) -> (submitted: bool, browse_clicked: bool) {
	st      := im.GetStyle()
	avail_w := im.GetContentRegionAvail().x
	btn_w   := max(im.CalcTextSize(btn_label).x + st.FramePadding.x * 2.4, 84.0)
	stack   := avail_w < btn_w + 150.0

	im.SetNextItemWidth(stack ? -1.0 : max(avail_w - btn_w - 6.0, 90.0))
	submitted = im.InputTextWithHint(input_id, hint, cstring(raw_data(buf)), len(buf), {.EnterReturnsTrue})
	if !stack {
		im.SameLine(0, 6.0)
		browse_clicked = im.Button(btn_label, {btn_w, 0})
	} else {
		browse_clicked = im.Button(btn_label, {-1.0, 0})
	}
	return
}

// =============================================================================
// Auto-Height, Fully Wrapped Project Card
// =============================================================================

@(private = "file")
_draw_project_card :: proc(
	id_prefix:      string,
	name:           string,
	path:           string,
	last_opened:    i64,
	exists_on_disk: bool,
	is_active:      bool,
	can_remove:     bool,
) {
	p             := thm.palette()
	st            := im.GetStyle()
	meta          := _hub_get_proj_meta(path)
	needs_rebuild := exists_on_disk && meta.needs_rebuild
	sel_path      := _buf_str(_hub.selected_proj_path[:])
	is_selected   := sel_path != "" && engine.paths_equal(sel_path, path)

	im.PushID(widgets.temp_cstr(fmt.tprintf("%s_%s", id_prefix, path)))
	defer im.PopID()

	avail_w := max(im.GetContentRegionAvail().x, 160.0)
	open_lbl: cstring = needs_rebuild ? "Build & Open" : (is_active ? "Active" : "Open")
	open_w  := max(im.CalcTextSize(open_lbl).x + st.FramePadding.x * 2.4, 68.0)
	exp_lbl := widgets.temp_cstr(icons.ICON_MD_FOLDER_OPEN)
	exp_w   := max(im.CalcTextSize(exp_lbl).x + st.FramePadding.x * 2.0, im.GetFrameHeight())
	rem_lbl := widgets.temp_cstr(icons.ICON_MD_DELETE)
	rem_w   := can_remove ? max(im.CalcTextSize(rem_lbl).x + st.FramePadding.x * 2.0, im.GetFrameHeight()) : f32(0)

	btns_total_w  := open_w + exp_w + 6.0 + (can_remove ? rem_w + 6.0 : 0.0)
	stack_actions := avail_w < btns_total_w + 175.0

	avatar_sz := max(im.GetFrameHeight() * 1.45, 34.0)
	pad_x     := max(st.WindowPadding.x, 8.0)
	pad_y     := max(st.FramePadding.y * 1.35, 7.0)
	text_w    := stack_actions \
		? max(avail_w - avatar_sz - pad_x * 3.0 - 8.0, 72.0) \
		: max(avail_w - avatar_sz - btns_total_w - pad_x * 3.0 - 14.0, 72.0)

	// Build wrapped title + metadata + path strings and measure exact wrapped height!
	status_tag := is_active ? "  •  [Active]" : (!exists_on_disk ? "  •  [Missing on Disk]" : (needs_rebuild ? "  •  C/Odin Build" : "  •  Instant Open"))
	rel_t      := _format_relative_time(last_opened)
	meta_line  := rel_t != "" ? fmt.tprintf("%s%s  •  %s", name, status_tag, rel_t) : fmt.tprintf("%s%s", name, status_tag)

	title_sz := im.CalcTextSize(widgets.temp_cstr(meta_line), nil, false, text_w)
	path_sz  := im.CalcTextSize(widgets.temp_cstr(path), nil, false, text_w)
	content_h := title_sz.y + path_sz.y + st.ItemSpacing.y + 4.0
	if stack_actions {
		content_h += im.GetFrameHeight() + st.ItemSpacing.y + 2.0
	}
	card_h := max(max(content_h, avatar_sz) + pad_y * 2.0 + 4.0, 56.0)

	card_bg  := is_selected ? thm.with_alpha(p.accent, 0.13) : p.bg_elevated
	card_bdr := is_active ? p.status_success : (is_selected ? p.accent : p.border_subtle)
	im.PushStyleColorImVec4(.ChildBg, card_bg)
	im.PushStyleColorImVec4(.Border, card_bdr)
	im.PushStyleVar(.ChildRounding, 6.0)
	if im.BeginChild("##proj_card", {0, card_h}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse}) {
		dl   := im.GetWindowDrawList()
		cpos := im.GetCursorScreenPos()

		// Monogram Avatar Tile
		mono_col := exists_on_disk ? _monogram_color(name) : p.status_error
		av_min   := im.Vec2{cpos.x, cpos.y + 2.0}
		av_max   := im.Vec2{cpos.x + avatar_sz, cpos.y + 2.0 + avatar_sz}
		im.DrawList_AddRectFilled(dl, av_min, av_max, im.GetColorU32ImVec4(thm.with_alpha(mono_col, 0.24)), 6.0)
		im.DrawList_AddRect(dl, av_min, av_max, im.GetColorU32ImVec4(thm.with_alpha(mono_col, 0.78)), 6.0, 1.0)
		initial := len(name) > 0 ? name[:1] : "P"
		isz     := im.CalcTextSize(widgets.temp_cstr(initial))
		im.DrawList_AddText(
			dl,
			{av_min.x + (avatar_sz - isz.x) * 0.5, av_min.y + (avatar_sz - isz.y) * 0.5},
			im.GetColorU32ImVec4(mono_col),
			widgets.temp_cstr(initial),
		)

		// Wrapped Title + Wrapped Path Column
		tx0 := cpos.x + avatar_sz + 10.0
		im.SetCursorScreenPos({tx0, cpos.y})
		im.BeginGroup()
		im.PushTextWrapPos(im.GetCursorPosX() + text_w)
		name_col := is_active ? p.status_success : (!exists_on_disk ? p.status_error : p.text_primary)
		widgets.text_colored(name_col, meta_line)
		widgets.text_disabled(path)
		im.PopTextWrapPos()
		im.EndGroup()

		// Action Buttons (Right-aligned when wide, stacked cleanly below text when narrow!)
		if !stack_actions {
			bx := cpos.x + im.GetWindowWidth() - pad_x * 2.0 - btns_total_w + 4.0
			by := cpos.y + max((card_h - pad_y * 2.0 - im.GetFrameHeight()) * 0.5, 0.0)
			im.SetCursorScreenPos({max(bx, tx0 + text_w + 4.0), by})
		} else {
			im.SetCursorScreenPos({tx0, im.GetCursorScreenPos().y + 2.0})
		}

		im.BeginGroup()
		im.BeginDisabled(!exists_on_disk || is_active || relaunch_pending())
		open_col := needs_rebuild ? p.status_warning : p.status_success
		im.PushStyleColorImVec4(.Button, thm.with_alpha(open_col, 0.26))
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(open_col, 0.42))
		im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(open_col, 0.58))
		if im.Button(open_lbl, {open_w, 0}) {
			_select_project(name, path)
			_try_open_project(path)
		}
		im.PopStyleColor(3)
		im.EndDisabled()
		widgets.tooltip(needs_rebuild ? "Compile project Odin gameplay code and open in Haati Editor" : "Open this project in Haati Editor")

		im.SameLine(0, 6.0)
		im.BeginDisabled(!exists_on_disk)
		if im.Button(exp_lbl, {exp_w, 0}) {
			_ = engine.os_open_in_os(path)
		}
		im.EndDisabled()
		widgets.tooltip("Open project folder in OS File Explorer")

		if can_remove {
			im.SameLine(0, 6.0)
			if im.Button(rem_lbl, {rem_w, 0}) {
				_ = engine.launcher_remove_recent_project(path)
				if engine.paths_equal(_buf_str(_hub.selected_proj_path[:]), path) {
					_select_project("", "")
				}
				_hub.pending_refresh = true
			}
			widgets.tooltip("Remove from Recent Projects list (does not delete files on disk)")
		}
		im.EndGroup()

		// Click anywhere on card background to select for inspection; double-click to launch!
		if im.IsWindowHovered() && !im.IsAnyItemHovered() {
			if im.IsMouseClicked(.Left) {
				_select_project(name, path)
			}
			if im.IsMouseDoubleClicked(.Left) && exists_on_disk && !is_active && !relaunch_pending() {
				_select_project(name, path)
				_try_open_project(path)
			}
		}
	}
	im.EndChild()
	im.PopStyleVar(1)
	im.PopStyleColor(2)
}

// =============================================================================
// Reusable Sub-Panels: Selected Project Inspector, Open Folder & New Project Studio
// =============================================================================

@(private = "file")
_draw_selected_or_open_panel :: proc() {
	p := thm.palette()
	im.BeginDisabled(relaunch_pending())
	defer im.EndDisabled()

	sel_path := _buf_str(_hub.selected_proj_path[:])
	sel_name := _buf_str(_hub.selected_proj_name[:])
	cur_proj := engine.active_project_root()

	if sel_path != "" {
		meta       := _hub_get_proj_meta(sel_path)
		exists     := meta.exists
		is_active  := cur_proj != "" && engine.paths_equal(cur_proj, sel_path)
		main_scn   := meta.main_scene
		has_odin   := meta.has_odin
		slug       := engine.project_slug_from_name(filepath.base(sel_path), context.temp_allocator)

		widgets.text_coloredf(p.accent, "%s  Selected Project: %s", icons.ICON_MD_LAYERS, sel_name != "" ? sel_name : filepath.base(sel_path))
		widgets.text_wrappedf("Path: %s", sel_path)
		widgets.text_wrappedf(
			"Main Scene: %s  •  Package: %s  •  Scripts: %s",
			main_scn != "" ? main_scn : "assets/scenes/main.scene",
			slug,
			has_odin ? "Custom Odin Gameplay" : "Data-Only (Instant Open)",
		)

		im.Spacing()
		im.BeginDisabled(!exists || is_active)
		needs_rb := exists && meta.needs_rebuild
		act_lbl: cstring = is_active ? "Currently Active" : (needs_rb ? "Build & Launch Selected" : "Open Selected Project")
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.28))
		im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.44))
		if im.Button(act_lbl, {0, 0}) {
			_try_open_project(sel_path)
		}
		im.PopStyleColor(2)
		im.EndDisabled()

		im.SameLine(0, 6.0)
		if im.Button("Copy Path") {
			im.SetClipboardText(widgets.temp_cstr(sel_path))
		}
		if exists {
			im.SameLine(0, 6.0)
			if im.Button("Explorer") {
				_ = engine.os_open_in_os(sel_path)
			}
		}
		im.Spacing()
		im.Separator()
		im.Spacing()
	}

	// Open Arbitrary Folder on Disk
	widgets.text_coloredf(p.text_primary, "%s  Open Existing Project Folder", icons.ICON_MD_FOLDER_OPEN)
	im.PushStyleColorImVec4(.Text, p.text_muted)
	widgets.text_wrapped("Open any standalone Haati project folder on disk (100% isolated from Haati_Engine).")
	im.PopStyleColor(1)

	enter_open, browse_open := _draw_responsive_path_field(
		"##hub_open_path",
		"C:/Path/To/MyGame",
		_hub.browse_path_buf[:],
		"Browse...",
	)
	if browse_open {
		start_dir := _buf_str(_hub.browse_path_buf[:])
		if start_dir == "" do start_dir = _effective_workspace_dir(context.temp_allocator)
		_open_folder_picker(.Open_Project, start_dir)
	}

	open_cand := _buf_str(_hub.browse_path_buf[:])
	im.BeginDisabled(open_cand == "")
	if im.Button("Open Folder Path", {-1.0, 0}) || (enter_open && open_cand != "") {
		_try_open_project(open_cand)
	}
	im.EndDisabled()
}

@(private = "file")
_draw_new_project_studio :: proc(spacious: bool) {
	p := thm.palette()
	im.BeginDisabled(relaunch_pending())
	defer im.EndDisabled()

	widgets.text_coloredf(p.status_success, "%s  Create New Project", icons.ICON_MD_ADD_CIRCLE_OUTLINE)
	im.PushStyleColorImVec4(.Text, p.text_muted)
	widgets.text_wrapped("Scaffolds a clean standalone folder with haati.project, main.scene, and editor layout settings.")
	im.PopStyleColor(1)
	im.Spacing()

	// Starter Template Selector: 2 honest, built-out options (side-by-side when wide, stacked when narrow)
	Template_Info :: struct {
		kind:  engine.Project_Template_Kind,
		icon:  string,
		title: string,
		desc:  string,
	}
	templates := [2]Template_Info{
		{.Blank_Project,       icons.ICON_MD_VIEW_IN_AR, "Blank Project",       "Clean empty 3D scene (camera, sun light) and standard assets/ folders."},
		{.Engine_Test_Sandbox, icons.ICON_MD_LAYERS,     "Engine Test Sandbox", "Lightweight test scene: CSG floor, test block, 2 PBR materials & starter script."},
	}

	widgets.text_disabled("Starter Template:")
	avail_w := im.GetContentRegionAvail().x
	two_col := avail_w >= (spacious ? 360.0 : 310.0)
	col_w   := two_col ? (avail_w - 8.0) * 0.5 : avail_w

	for tmpl, ti in templates {
		is_sel := _hub.selected_template == tmpl.kind
		im.PushIDInt(i32(ti))
		hdr_txt  := fmt.tprintf("%s  %s", tmpl.icon, tmpl.title)
		desc_sz  := im.CalcTextSize(widgets.temp_cstr(tmpl.desc), nil, false, max(col_w - 18.0, 60.0))
		tcard_h  := max(im.GetTextLineHeight() + desc_sz.y + 16.0, 46.0)

		im.PushStyleColorImVec4(.ChildBg, is_sel ? thm.with_alpha(p.status_success, 0.16) : p.bg_elevated)
		im.PushStyleColorImVec4(.Border, is_sel ? p.status_success : p.border_subtle)
		im.PushStyleVar(.ChildRounding, 5.0)
		if im.BeginChild("##tmpl_card", {col_w, tcard_h}, {.Borders}, {.NoScrollbar, .NoScrollWithMouse}) {
			im.PushTextWrapPos(0.0)
			widgets.text_colored(is_sel ? p.status_success : p.text_primary, hdr_txt)
			widgets.text_disabled(tmpl.desc)
			im.PopTextWrapPos()
			if im.IsWindowHovered() && im.IsMouseClicked(.Left) {
				_hub.selected_template = tmpl.kind
			}
		}
		im.EndChild()
		im.PopStyleVar(1)
		im.PopStyleColor(2)
		im.PopID()

		if two_col && (ti % 2 == 0) {
			im.SameLine(0, 8.0)
		}
	}

	im.Spacing()
	widgets.text("Project Name:")
	im.SetNextItemWidth(-1.0)
	enter_create := im.InputTextWithHint(
		"##hub_new_name",
		"MyHaatiGame",
		cstring(raw_data(_hub.new_name_buf[:])),
		len(_hub.new_name_buf),
		{.EnterReturnsTrue},
	)

	im.Spacing()
	widgets.text("Location (Parent Folder):")
	parent_hint :: "C:/Users/.../Projects" when ODIN_OS == .Windows else "~/Projects"
	_, browse_parent := _draw_responsive_path_field(
		"##hub_new_parent",
		parent_hint,
		_hub.new_parent_buf[:],
		"Browse...",
	)
	if browse_parent {
		cur_parent := _buf_str(_hub.new_parent_buf[:])
		if cur_parent == "" do cur_parent = _effective_workspace_dir(context.temp_allocator)
		_open_folder_picker(.New_Project_Parent, cur_parent)
	}

	raw_name   := _buf_str(_hub.new_name_buf[:])
	raw_parent := _buf_str(_hub.new_parent_buf[:])
	clean_name, name_err, name_ok := engine.project_validate_new_name(raw_name)
	if !name_ok {
		im.PushStyleColorImVec4(.Text, p.status_error)
		widgets.text_wrapped(name_err)
		im.PopStyleColor(1)
	} else {
		slug := engine.project_slug_from_name(clean_name, context.temp_allocator)
		preview_dir, _  := filepath.join({raw_parent, clean_name}, context.temp_allocator)
		preview_norm, _ := strings.replace_all(preview_dir, "\\", "/", context.temp_allocator)
		im.PushStyleColorImVec4(.Text, p.text_muted)
		widgets.text_wrappedf("Target Folder: %s\nOdin Package Slug: %s", preview_norm, slug)
		im.PopStyleColor(1)
	}

	im.Spacing()
	can_create := name_ok && raw_parent != ""
	im.BeginDisabled(!can_create)
	im.PushStyleColorImVec4(.Button, thm.with_alpha(p.status_success, 0.30))
	im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.status_success, 0.46))
	im.PushStyleColorImVec4(.ButtonActive, thm.with_alpha(p.status_success, 0.62))
	create_lbl := widgets.temp_cstr(fmt.tprintf("%s  Create & Open Project", icons.ICON_MD_ROCKET_LAUNCH))
	create_h   := max(im.GetFrameHeight() * 1.25, 32.0)
	if im.Button(create_lbl, {-1.0, create_h}) || (enter_create && can_create) {
		created_dir, sc_err, sc_ok := engine.project_scaffold_new(raw_parent, raw_name, context.temp_allocator, _hub.selected_template)
		if !sc_ok {
			_set_status(sc_err, true)
		} else {
			_try_open_project(created_dir)
		}
	}
	im.PopStyleColor(3)
	im.EndDisabled()
}

// =============================================================================
// Project Lists Browser (Filterable, Sortable, Resizable Recent / Workspace Split)
// =============================================================================

@(private = "file")
_draw_project_browser_pane :: proc() {
	p  := thm.palette()
	st := im.GetStyle()

	// Top Search + Refresh Row
	ref_lbl   := widgets.temp_cstr(fmt.tprintf("%s Refresh", icons.ICON_MD_REFRESH))
	ref_w     := max(im.CalcTextSize(ref_lbl).x + st.FramePadding.x * 2.2, 74.0)
	srch_av_w := max(im.GetContentRegionAvail().x - ref_w - 8.0, 90.0)
	im.SetNextItemWidth(srch_av_w)
	sres := widgets.search_bar(_hub.search_buf[:], widgets.Search_Bar_Opts{
		id    = "##hub_search",
		hint  = "Search projects by name or path...",
		width = srch_av_w,
	})
	terms := widgets.search_terms(sres.query)

	im.SameLine(0, 8.0)
	if im.Button(ref_lbl, {ref_w, 0}) {
		_refresh_launcher_and_workspace()
	}

	// Filter Pills + Sort Row (wraps gracefully if narrow)
	Filter_Opt :: struct { f: _Hub_List_Filter, lbl: cstring }
	f_opts := [4]Filter_Opt{
		{.Split_Sections, "Split View"},
		{.All_Unified,    "All"},
		{.Recent_Only,    "Recent"},
		{.Workspace_Only, "Workspace"},
	}
	for fo, fi in f_opts {
		if fi > 0 do im.SameLine(0, 4.0)
		act := _hub.list_filter == fo.f
		if widgets.small_toggle_button(fo.lbl, act, p.accent) {
			_hub.list_filter = fo.f
		}
	}
	sort_lbl: cstring = _hub.sort_alpha ? "Sort: A-Z" : "Sort: Recent"
	sort_w := im.CalcTextSize(sort_lbl).x + 14.0
	if im.GetContentRegionAvail().x > sort_w + 10.0 {
		im.SameLine(im.GetCursorPosX() + im.GetContentRegionAvail().x - sort_w)
	} else {
		im.SameLine(0, 6.0)
	}
	if im.SmallButton(sort_lbl) {
		_hub.sort_alpha = !_hub.sort_alpha
	}
	im.Spacing()

	cur_proj := engine.active_project_root()

	// Gather filtered Recent & Workspace lists
	Rec_Item :: struct { name: string, path: string, ts: i64 }
	rec_filtered := make([dynamic]Rec_Item, 0, len(_hub.launcher_cfg.recent_projects), context.temp_allocator)
	for r in _hub.launcher_cfg.recent_projects {
		if widgets.search_match(fmt.tprintf("%s %s", r.name, r.path), terms) {
			append(&rec_filtered, Rec_Item{r.name, r.path, r.last_opened_unix})
		}
	}
	if _hub.sort_alpha {
		slice.sort_by(rec_filtered[:], proc(a, b: Rec_Item) -> bool {
			return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
		})
	}

	ws_filtered := make([dynamic]_Hub_Workspace_Entry, 0, len(_hub.workspace_projects), context.temp_allocator)
	for w in _hub.workspace_projects {
		if widgets.search_match(fmt.tprintf("%s %s", w.name, w.path), terms) {
			append(&ws_filtered, w)
		}
	}
	if _hub.sort_alpha || len(ws_filtered) > 1 {
		slice.sort_by(ws_filtered[:], proc(a, b: _Hub_Workspace_Entry) -> bool {
			return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
		})
	}

	rem_h := max(im.GetContentRegionAvail().y, 120.0)
	ws_dir_str := _effective_workspace_dir(context.temp_allocator)

	if _hub.list_filter == .Split_Sections && rem_h >= 210.0 {
		avail_split_h := max(rem_h - widgets.SPLITTER_SIZE, 140.0)
		min_sec_h     := min(f32(84.0), avail_split_h * 0.35)
		top_h         := clamp(avail_split_h * _hub.lists_ratio, min_sec_h, max(avail_split_h - min_sec_h, min_sec_h))
		bot_h         := max(avail_split_h - top_h, min_sec_h)

		// Top Resizable List: Recent Projects
		if im.BeginChild("##hub_recent_scroll", {0, top_h}, {.Borders}) {
			widgets.apply_pending_scroll_zoom_if_hovered()
			widgets.text_coloredf(p.text_primary, "%s  Recent Projects (%d)", icons.ICON_MD_HISTORY, len(rec_filtered))
			im.Separator()
			if len(rec_filtered) == 0 {
				im.PushStyleColorImVec4(.Text, p.text_muted)
				widgets.text_wrapped("No matching recent projects yet. Open or create a project to pin it here.")
				im.PopStyleColor(1)
			} else {
				for r in rec_filtered {
					meta   := _hub_get_proj_meta(r.path)
					is_act := cur_proj != "" && engine.paths_equal(cur_proj, r.path)
					_draw_project_card("rec", r.name, r.path, r.ts, meta.exists, is_act, can_remove = true)
				}
			}
		}
		im.EndChild()

		if _hub_splitter("##hub_split_lists", false, &top_h, &bot_h, min_sec_h, min_sec_h) {
			_hub.lists_ratio = clamp(top_h / max(top_h + bot_h, 1.0), 0.20, 0.80)
		}

		// Bottom Resizable List: Workspace Folder Sibling Projects
		if im.BeginChild("##hub_ws_scroll", {0, 0}, {.Borders}) {
			widgets.apply_pending_scroll_zoom_if_hovered()
			im.PushTextWrapPos(0.0)
			widgets.text_coloredf(p.text_primary, "%s  Workspace Projects (%d) — %s", icons.ICON_MD_FOLDER, len(ws_filtered), ws_dir_str)
			im.PopTextWrapPos()
			im.Separator()
			if len(ws_filtered) == 0 {
				im.PushStyleColorImVec4(.Text, p.text_muted)
				widgets.text_wrapped("No additional project folders detected in this workspace directory.")
				im.PopStyleColor(1)
			} else {
				for w in ws_filtered {
					is_act := cur_proj != "" && engine.paths_equal(cur_proj, w.path)
					_draw_project_card("ws", w.name, w.path, 0, true, is_act, can_remove = false)
				}
			}
		}
		im.EndChild()
	} else {
		if im.BeginChild("##hub_unified_scroll", {0, 0}, {.Borders}) {
			widgets.apply_pending_scroll_zoom_if_hovered()
			if _hub.list_filter != .Workspace_Only {
				widgets.text_coloredf(p.text_primary, "%s  Recent Projects (%d)", icons.ICON_MD_HISTORY, len(rec_filtered))
				im.Separator()
				for r in rec_filtered {
					meta   := _hub_get_proj_meta(r.path)
					is_act := cur_proj != "" && engine.paths_equal(cur_proj, r.path)
					_draw_project_card("rec", r.name, r.path, r.ts, meta.exists, is_act, can_remove = true)
				}
				if len(rec_filtered) == 0 {
					widgets.text_wrapped("No matching recent projects.")
				}
				if _hub.list_filter == .All_Unified {
					im.Spacing()
					im.Spacing()
				}
			}
			if _hub.list_filter != .Recent_Only {
				im.PushTextWrapPos(0.0)
				widgets.text_coloredf(p.text_primary, "%s  Workspace Projects (%d) — %s", icons.ICON_MD_FOLDER, len(ws_filtered), ws_dir_str)
				im.PopTextWrapPos()
				im.Separator()
				for w in ws_filtered {
					is_act := cur_proj != "" && engine.paths_equal(cur_proj, w.path)
					_draw_project_card("ws", w.name, w.path, 0, true, is_act, can_remove = false)
				}
				if len(ws_filtered) == 0 {
					widgets.text_wrapped("No additional workspace projects detected.")
				}
			}
		}
		im.EndChild()
	}
	if _hub.pending_refresh {
		_hub.pending_refresh = false
		_refresh_launcher_and_workspace()
	}
}

// =============================================================================
// Main Project Hub Content Layout (Header + Resizable Nav + Resizable Split Panes)
// =============================================================================

@(private = "file")
_draw_project_hub_contents :: proc(is_modal: bool) {
	_ensure_hub_init()
	_poll_folder_picker()
	p := thm.palette()

	if _hub.zoom < 0.75 || _hub.zoom > 1.65 {
		_hub.zoom = 1.00
	}

	// Global-consistent `Ctrl + MouseWheel` (`75%..160%`) + `Ctrl + 0` reset to `100%`!
	hov_any := im.IsWindowHovered(im.HoveredFlags_RootAndChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)
	foc_any := im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows)
	hub_z_old := _hub.zoom
	hub_z_new := hub_z_old
	if z_delta, z_reset := wnd.consume_ctrl_wheel(hov_any, foc_any, 0.08); z_reset || z_delta != 0 {
		next_z := z_reset ? f32(1.00) : clamp(_hub.zoom + z_delta, 0.75, 1.65)
		if abs(next_z - _hub.zoom) > 0.004 {
			_hub.zoom = next_z
			hub_z_new = next_z
			_save_hub_prefs()
			widgets.apply_mouse_anchored_scroll_zoom(hub_z_old, hub_z_new)
		}
	}
	hub_zoom_scope := widgets.scroll_zoom_push_step(hub_z_old, hub_z_new)
	defer widgets.scroll_zoom_pop_step(hub_zoom_scope)

	st := im.GetStyle()
	im.PushFontFloat(nil, st.FontSizeBase * _hub.zoom)
	defer im.PopFont()
	zoom_style := clamp(_hub.zoom, 0.85, 1.35)
	im.PushStyleVarImVec2(.FramePadding, {st.FramePadding.x * zoom_style, st.FramePadding.y * zoom_style})
	im.PushStyleVarImVec2(.ItemSpacing, {st.ItemSpacing.x * zoom_style, st.ItemSpacing.y * zoom_style})
	defer im.PopStyleVar(2)

	// ── 1. Top Header Bar (Wraps gracefully + Zoom Stepper Controls) ────────────
	compiled_label := "Standalone Engine"
	if registration.COMPILED_PROJECT_DIR != "" {
		compiled_label = filepath.base(registration.COMPILED_PROJECT_DIR)
	}
	zoom_pct  := int(_hub.zoom * 100.0 + 0.5)
	zoom_lbl  := widgets.temp_cstr(fmt.tprintf("%d%%##hub_z_rst", zoom_pct))
	z_ctrl_w  := im.CalcTextSize(zoom_lbl).x + 76.0
	hdr_av_w  := im.GetContentRegionAvail().x

	im.BeginGroup()
	im.PushTextWrapPos(max(hdr_av_w - z_ctrl_w - 12.0, 180.0))
	widgets.text_coloredf(p.accent, "%s  Haati Engine — Project Hub", icons.ICON_MD_HUB)
	if hdr_av_w > 540.0 {
		im.SameLine(0, 12.0)
	}
	widgets.text_disabledf("Compiled Target: %s  •  Hold Shift on launch for Hub", compiled_label)
	im.PopTextWrapPos()
	im.EndGroup()

	if hdr_av_w > z_ctrl_w + 200.0 {
		im.SameLine(im.GetCursorPosX() + im.GetContentRegionAvail().x - z_ctrl_w)
	}
	if im.SmallButton("-##hub_z_dec") {
		_hub.zoom = clamp(_hub.zoom - 0.08, 0.75, 1.65)
		_save_hub_prefs()
	}
	widgets.tooltip("Zoom Out (Ctrl + MouseWheel Down)")
	im.SameLine(0, 3.0)
	if im.SmallButton(zoom_lbl) {
		_hub.zoom = 1.00
		_save_hub_prefs()
	}
	widgets.tooltip("Reset Hub Scale to 100% (Ctrl + 0)")
	im.SameLine(0, 3.0)
	if im.SmallButton("+##hub_z_inc") {
		_hub.zoom = clamp(_hub.zoom + 0.08, 0.75, 1.65)
		_save_hub_prefs()
	}
	widgets.tooltip("Zoom In (Ctrl + MouseWheel Up)")

	im.Separator()

	draw_odin_toolchain_first_run_banner(is_in_hub = true)

	// Active compile / swap progress banner
	if relaunch_pending() {
		im.PushStyleColorImVec4(.ChildBg, thm.with_alpha(p.status_warning, 0.14))
		if im.BeginChild("##hub_relaunch_banner", {0, max(im.GetFrameHeight() * 2.2, 56.0)}, {.Borders}) {
			im.PushTextWrapPos(0.0)
			widgets.text_coloredf(p.status_warning, "%s  Compiling project gameplay package... Editor restarts automatically when ready.", icons.ICON_MD_ROCKET_LAUNCH)
			im.PopTextWrapPos()
			im.ProgressBar(-1 * f32(im.GetTime()), {-1, 0}, "")
		}
		im.EndChild()
		im.PopStyleColor(1)
	}

	// Wrapped Status / Validation Banner
	status_txt := _buf_str(_hub.status_msg[:])
	if status_txt != "" {
		col := _hub.status_is_error ? p.status_error : p.status_warning
		im.PushStyleColorImVec4(.Text, col)
		widgets.text_wrapped(status_txt)
		im.PopStyleColor(1)
	}

	// Reserve bottom footer height when modal has a Close bar
	footer_reserve := is_modal ? max(im.GetFrameHeight() + st.ItemSpacing.y * 2.0 + 4.0, 38.0) : f32(2.0)
	body_avail     := im.GetContentRegionAvail()
	body_h         := max(body_avail.y - footer_reserve, 220.0)
	total_w        := max(body_avail.x, 320.0)

	// ── 2. Resizable Left Navigation Rail (auto-collapses to top tabs if < 700px) ──
	show_side_rail := total_w >= 700.0
	if !show_side_rail {
		if widgets.small_toggle_button("Projects & Split Hub", _hub.nav_tab == .Projects_Split, p.accent) {
			_hub.nav_tab = .Projects_Split
		}
		im.SameLine(0, 6.0)
		if widgets.small_toggle_button("New Project", _hub.nav_tab == .New_Project, p.status_success) {
			_hub.nav_tab = .New_Project
		}
		im.SameLine(0, 6.0)
		if widgets.small_toggle_button("Open / Workspace", _hub.nav_tab == .Open_Workspace, p.accent) {
			_hub.nav_tab = .Open_Workspace
		}
		body_h = max(im.GetContentRegionAvail().y - footer_reserve, 180.0)
	}

	content_w := total_w
	if show_side_rail {
		min_nav := f32(142.0)
		max_nav := min(f32(290.0), total_w * 0.34)
		nav_w   := clamp(_hub.nav_width, min_nav, max(max_nav, min_nav))
		rest_w  := max(total_w - nav_w - widgets.SPLITTER_SIZE, 260.0)

		im.PushStyleColorImVec4(.ChildBg, p.bg_elevated)
		if im.BeginChild("##hub_nav_rail", {nav_w, body_h}, {.Borders}) {
			// Subtle animated Haati medallion logo
			rail_w := im.GetContentRegionAvail().x
			if rail_w >= 64.0 && body_h >= 300.0 {
				logo_sz := clamp(rail_w * 0.36, 42.0, 64.0)
				cpos    := im.GetCursorScreenPos()
				center  := im.Vec2{cpos.x + rail_w * 0.5, cpos.y + logo_sz * 0.5 + 4.0}
				if widgets.splash_logo_draw(im.GetWindowDrawList(), center, logo_sz, f32(im.GetTime()), ripple = 0.28, glow = true, rings = false) {
					im.Dummy({rail_w, logo_sz + 8.0})
				}
			}

			Nav_Item :: struct { tab: _Hub_Nav_Tab, icon: string, label: string }
			nav_items := [3]Nav_Item{
				{.Projects_Split, icons.ICON_MD_GRID_VIEW,          "Projects Hub"},
				{.New_Project,    icons.ICON_MD_ADD_CIRCLE_OUTLINE, "New Project"},
				{.Open_Workspace, icons.ICON_MD_FOLDER_OPEN,        "Open & Scan"},
			}
			nav_btn_h := max(im.GetFrameHeight() * 1.22, 30.0)
			for ni in nav_items {
				act := _hub.nav_tab == ni.tab
				if act {
					im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.26))
					im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(p.accent, 0.38))
				} else {
					im.PushStyleColorImVec4(.Button, im.Vec4{0, 0, 0, 0})
				}
				lbl := widgets.temp_cstr(fmt.tprintf(" %s  %s", ni.icon, ni.label))
				if im.Button(lbl, {-1.0, nav_btn_h}) {
					_hub.nav_tab = ni.tab
				}
				im.PopStyleColor(act ? 2 : 1)
			}

			im.Spacing()
			im.Separator()
			draw_odin_toolchain_settings_card()
			im.Spacing()
			im.Separator()
			im.Spacing()
			im.PushStyleColorImVec4(.Text, p.text_muted)
			widgets.text_wrappedf(
				"Recent: %d\nWorkspace: %d\n\nTip: Drag any divider to resize panes. Double-click a project card to open.",
				len(_hub.launcher_cfg.recent_projects),
				len(_hub.workspace_projects),
			)
			im.PopStyleColor(1)
		}
		im.EndChild()
		im.PopStyleColor(1)

		im.SameLine(0, 0)
		if _hub_splitter("##hub_split_nav", true, &nav_w, &rest_w, min_nav, 280.0) {
			_hub.nav_width = nav_w
		}
		im.SameLine(0, 0)
		content_w = max(im.GetContentRegionAvail().x, 240.0)
	}

	// ── 3. Main Hub Workspace Area ──────────────────────────────────────────────
	switch _hub.nav_tab {
	case .Projects_Split:
		// Stack vertically if the window is very narrow (< 560px); otherwise side-by-side with live vertical + horizontal splitters!
		if content_w < 560.0 {
			if im.BeginChild("##hub_narrow_stack", {0, body_h}, {}) {
				top_stack_h := max(body_h * 0.54, 180.0)
				if im.BeginChild("##hub_narrow_projs", {0, top_stack_h}, {.Borders}) {
					_draw_project_browser_pane()
				}
				im.EndChild()
				im.Spacing()
				if im.BeginChild("##hub_narrow_actions", {0, 0}, {.Borders}) {
					_draw_selected_or_open_panel()
					im.Spacing()
					im.Separator()
					im.Spacing()
					_draw_new_project_studio(spacious = false)
				}
				im.EndChild()
			}
			im.EndChild()
		} else {
			usable_w := max(content_w - widgets.SPLITTER_SIZE, 320.0)
			min_pane := min(f32(230.0), usable_w * 0.34)
			left_w   := clamp(usable_w * _hub.left_ratio, min_pane, max(usable_w - min_pane, min_pane))
			right_w  := max(usable_w - left_w, min_pane)

			// Center Pane: Project Browser
			if im.BeginChild("##hub_center_projects", {left_w, body_h}, {.Borders}) {
				_draw_project_browser_pane()
			}
			im.EndChild()

			im.SameLine(0, 0)
			if _hub_splitter("##hub_split_main", true, &left_w, &right_w, min_pane, min_pane) {
				_hub.left_ratio = clamp(left_w / max(left_w + right_w, 1.0), 0.28, 0.74)
			}
			im.SameLine(0, 0)

			// Right Column: Resizable Top (Selected Project Inspector + Open Folder) & Bottom (New Project Studio)
			if im.BeginChild("##hub_right_column", {0, body_h}, {}, {.NoScrollbar, .NoScrollWithMouse}) {
				avail_rh := max(body_h - widgets.SPLITTER_SIZE, 180.0)
				min_rh   := min(f32(105.0), avail_rh * 0.30)
				r_top_h  := clamp(avail_rh * _hub.right_top_ratio, min_rh, max(avail_rh - min_rh, min_rh))
				r_bot_h  := max(avail_rh - r_top_h, min_rh)

				if im.BeginChild("##hub_right_top", {0, r_top_h}, {.Borders}) {
					_draw_selected_or_open_panel()
				}
				im.EndChild()

				if _hub_splitter("##hub_split_right", false, &r_top_h, &r_bot_h, min_rh, min_rh) {
					_hub.right_top_ratio = clamp(r_top_h / max(r_top_h + r_bot_h, 1.0), 0.20, 0.80)
				}

				if im.BeginChild("##hub_right_bot", {0, 0}, {.Borders}) {
					_draw_new_project_studio(spacious = false)
				}
				im.EndChild()
			}
			im.EndChild()
		}

	case .New_Project:
		if im.BeginChild("##hub_dedicated_new", {0, body_h}, {.Borders}) {
			_draw_new_project_studio(spacious = true)
		}
		im.EndChild()

	case .Open_Workspace:
		if im.BeginChild("##hub_dedicated_open", {0, body_h}, {.Borders}) {
			_draw_selected_or_open_panel()
			im.Spacing()
			im.Separator()
			im.Spacing()

			widgets.text_coloredf(p.accent, "%s  Workspace Auto-Discovery Folder", icons.ICON_MD_FOLDER)
			im.PushStyleColorImVec4(.Text, p.text_muted)
			widgets.text_wrapped("Haati Hub automatically scans this parent workspace folder for sibling game projects.")
			im.PopStyleColor(1)

			ws_enter, ws_browse := _draw_responsive_path_field(
				"##hub_ws_root_input",
				"C:/Users/.../Workspace",
				_hub.workspace_dir_buf[:],
				"Browse...",
			)
			if ws_browse {
				_open_folder_picker(.Workspace_Scan_Root, _effective_workspace_dir(context.temp_allocator))
			}
			if ws_enter || im.Button("Apply & Rescan Workspace Folder") {
				_save_hub_prefs(update_ws = true)
				_refresh_launcher_and_workspace()
			}
			im.SameLine(0, 8.0)
			if im.Button("Reset to Default Parent Folder") {
				widgets.buf_set(_hub.workspace_dir_buf[:], _default_umbrella_dir(context.temp_allocator))
				_save_hub_prefs(update_ws = true)
				_refresh_launcher_and_workspace()
			}

			im.Spacing()
			im.Separator()
			draw_odin_toolchain_settings_card()
			im.Spacing()
			im.Separator()
			im.Spacing()
			im.PushStyleColorImVec4(.Text, p.text_muted)
			widgets.text_wrappedf("Engine Root: %s", engine.engine_root(context.temp_allocator))
			if cur := engine.active_project_root(); cur != "" {
				widgets.text_wrappedf("Active Project Root: %s", cur)
			}
			im.PopStyleColor(1)
		}
		im.EndChild()
	}
	if _hub.pending_refresh {
		_hub.pending_refresh = false
		_refresh_launcher_and_workspace()
	}
}

project_hub_draw_startup_screen :: proc() {
	vp := im.GetMainViewport()
	im.SetNextWindowPos(vp.Pos, .Always)
	im.SetNextWindowSize(vp.Size, .Always)
	im.SetNextWindowViewport(vp.ID_)

	flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoScrollbar, .NoScrollWithMouse, .NoCollapse, .NoMove, .NoSavedSettings, .NoDocking, .NoBringToFrontOnFocus}
	if im.Begin("##haati_startup_project_hub", nil, flags) {
		_draw_project_hub_contents(is_modal = false)
	}
	im.End()
}

project_hub_draw_modal :: proc() {
	if !_hub.modal_open || widgets.dialog_is_open() || wnd.is_rename_dialog_open() do return
	_ensure_hub_init()
	if _hub.modal_open_pending || !im.IsPopupOpen("Project Hub##modal", {}) {
		im.OpenPopup("Project Hub##modal", {})
		_hub.modal_open_pending = false
	}
	widgets.center_next_window_on_active_monitor(.Appearing)
	vp    := im.GetMainViewport()
	max_w := vp != nil ? max(vp.WorkSize.x * 0.94, 680.0) : f32(1400.0)
	max_h := vp != nil ? max(vp.WorkSize.y * 0.92, 460.0) : f32(900.0)
	def_w := vp != nil ? clamp(vp.WorkSize.x * 0.80, 740.0, min(1120.0, max_w)) : f32(1040.0)
	def_h := vp != nil ? clamp(vp.WorkSize.y * 0.80, 500.0, min(720.0, max_h)) : f32(680.0)

	// Freely user-resizable modal window with comfortable initial dimensions and safe min/max bounds!
	im.SetNextWindowSizeConstraints({640.0, 420.0}, {max_w, max_h})
	im.SetNextWindowSize({def_w, def_h}, .Appearing)
	if im.BeginPopupModal("Project Hub##modal", &_hub.modal_open, {.NoSavedSettings, .NoScrollbar, .NoScrollWithMouse}) {
		_draw_project_hub_contents(is_modal = true)
		im.BeginDisabled(relaunch_pending())
		if im.Button("Close", {96, 0}) {
			_hub.modal_open = false
			im.CloseCurrentPopup()
		}
		im.EndDisabled()
		im.EndPopup()
	}
}

project_hub_shutdown :: proc() {
	if _hub.initialized {
		engine.launcher_free_config(&_hub.launcher_cfg, runtime.default_allocator())
		_clear_workspace_projects()
		delete(_hub.workspace_projects)
		_clear_proj_meta()
		delete(_hub.proj_meta)
	}
	_hub = {}

	_async_folder_picker_clear(&_picker)
}
