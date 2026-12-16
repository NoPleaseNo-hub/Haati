package file_explorer

// Godot & Unreal Engine 5 style File Explorer & Content Browser for Haati.
// Provides grid/thumbnail cards, details list, recursive directory tree,
// Quick Access bookmarks (Game project, Assets, Godot import, Plugins),
// instant search, Windows Explorer reveal, and one-click level/script creation.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import engine "haati:engine"

File_Type_Kind :: enum {
	Folder,
	Scene,       // .scene, .tscn, .level
	Model3D,     // .glb, .gltf, .fbx, .obj
	Texture,     // .png, .jpg, .jpeg, .tga, .bmp, .webp
	Audio,       // .wav, .ogg, .mp3, .flac
	Script,      // .odin, .gd, .cs, .c, .cpp
	DataConfig,  // .json, .toml, .yaml, .ini, .cfg
	Material,    // .mat, .material, .glsl, .shader
	Font,        // .ttf, .otf
	GenericFile, // other
}

File_Item :: struct {
	name:        string,
	path:        string,
	name_lower:  string,
	name_norm:   string,
	path_lower:  string,
	is_dir:      bool,
	is_link:     bool,
	size_bytes:  i64,
	mod_time:    time.Time,
	extension:   string,
	kind:        File_Type_Kind,
	type_name:   string,
	icon_code:   string,
	badge_color: [4]f32,
}

Explorer_Root_Kind :: enum u8 {
	Project = 0, // Active game project root (cwd / engine.active_project_root)
	Engine  = 1, // Haati Engine repository root (engine.engine_root)
}

Virtual_Crumb :: struct {
	label:     string,
	disk_path: string,
}

Search_Scope :: enum {
	Active_Folder_Recursive = 0, // Default: searches active folder and its subfolders
	Active_Folder_Flat      = 1, // Searches only immediate children of active folder
	All_Project             = 2, // Searches entire active root (Project or Engine)
	All_Both_Roots          = 3, // Searches BOTH Project and Engine roots
}

Sort_Mode :: enum {
	Name_Asc = 0,
	Name_Desc,
	Date_Newest,
	Date_Oldest,
	Size_Largest,
	Size_Smallest,
	Type_Asc,
}

Bookmark :: struct {
	label: string,
	path:  string,
	icon:  string,
	root:  Explorer_Root_Kind,
}

CARD_SIZE_MIN     :: f32(48.0)
CARD_SIZE_DEFAULT :: f32(104.0)
CARD_SIZE_MAX     :: f32(256.0)
CARD_SIZE_STEP    :: f32(12.0)

LIST_SCALE_MIN     :: f32(0.75)
LIST_SCALE_DEFAULT :: f32(1.00)
LIST_SCALE_MAX     :: f32(2.00)
LIST_SCALE_STEP    :: f32(0.10)

TREE_SCALE_MIN     :: f32(0.80)
TREE_SCALE_DEFAULT :: f32(1.00)
TREE_SCALE_MAX     :: f32(2.00)
TREE_SCALE_STEP    :: f32(0.10)

External_IDE_Preset :: enum {
	Auto_Detect = 0,
	VS_Code,
	Cursor,
	Antigravity,
	Rider,
	Custom,
}

Script_Jump_Target :: enum {
	Odin_Code = 0,
	Blueprint_Graph,
}

open_script_smart_fn: proc(path: string, line: int) -> bool

@(private = "file") _ide_prefer_external: bool
@(private = "file") _ide_preset: External_IDE_Preset = .Auto_Detect
@(private = "file") _ide_custom_exe: string

set_external_ide_config :: proc(prefer_external: bool, preset: External_IDE_Preset, custom_exe: string) {
	_ide_prefer_external = prefer_external
	_ide_preset          = preset
	if _ide_custom_exe != "" {
		delete(_ide_custom_exe, runtime.default_allocator())
		_ide_custom_exe = ""
	}
	if custom_exe != "" {
		_ide_custom_exe = strings.clone(custom_exe, runtime.default_allocator())
	}
}

prefer_external_ide_enabled :: proc() -> bool {
	return _ide_prefer_external
}

external_ide_preset_current :: proc() -> External_IDE_Preset {
	return _ide_preset
}

File_Explorer_Settings :: struct {
	show_hidden:       bool,
	grid_card_size:    f32,
	list_row_scale:    f32,
	tree_scale:        f32,
	is_grid_view:         bool,
	auto_refresh_sec:     f32,
	qa_project_collapsed: bool,
	qa_engine_collapsed:  bool,
	ide_executable:       string `inspect:"-"`,
}

@(project_settings={name="File Explorer"})
settings := File_Explorer_Settings{
	show_hidden          = false,
	grid_card_size       = CARD_SIZE_DEFAULT,
	list_row_scale       = LIST_SCALE_DEFAULT,
	tree_scale           = TREE_SCALE_DEFAULT,
	is_grid_view         = true,
	auto_refresh_sec     = 2.0,
	qa_project_collapsed = false,
	qa_engine_collapsed  = true,
	ide_executable       = "",
}

@(phase={key=SerializationInit, order=10, mode=Editor})
_register_file_explorer_settings_types :: proc() {
	engine.register_pointer_type(File_Explorer_Settings)
}

// Clamps grid thumbnail card size in logical pixels to `[48, 256]`, falling back
// to `CARD_SIZE_DEFAULT` only when zero-initialized (`0`) from an older settings file.
clamp_card_size :: proc(px: f32) -> f32 {
	if px == 0 do return CARD_SIZE_DEFAULT
	return clamp(math.round(px), CARD_SIZE_MIN, CARD_SIZE_MAX)
}

// Steps grid thumbnail card size by mouse-wheel or hotkey notches within `[48, 256]`.
step_card_size :: proc(curr_px: f32, wheel_notches: f32) -> f32 {
	raw := clamp_card_size(curr_px) + wheel_notches * CARD_SIZE_STEP
	return clamp(math.round(raw), CARD_SIZE_MIN, CARD_SIZE_MAX)
}

// Clamps details/list row density scale to `[0.75, 2.00]`, defaulting zero-initialized
// legacy settings values cleanly to `1.00`.
clamp_list_scale :: proc(scale: f32) -> f32 {
	if scale == 0 do return LIST_SCALE_DEFAULT
	return clamp(math.round(scale * 100.0) / 100.0, LIST_SCALE_MIN, LIST_SCALE_MAX)
}

// Steps details/list density scale by wheel/hotkey notches within `[0.75, 2.00]`.
step_list_scale :: proc(curr_scale: f32, wheel_notches: f32) -> f32 {
	raw := clamp_list_scale(curr_scale) + wheel_notches * LIST_SCALE_STEP
	return clamp(math.round(raw * 100.0) / 100.0, LIST_SCALE_MIN, LIST_SCALE_MAX)
}

// Clamps project folder tree zoom scale to `[0.80, 2.00]`, defaulting zero-initialized
// legacy settings values cleanly to `1.00`.
clamp_tree_scale :: proc(scale: f32) -> f32 {
	if scale == 0 do return TREE_SCALE_DEFAULT
	return clamp(math.round(scale * 100.0) / 100.0, TREE_SCALE_MIN, TREE_SCALE_MAX)
}

// Steps project folder tree zoom scale by wheel/hotkey notches within `[0.80, 2.00]`.
step_tree_scale :: proc(curr_scale: f32, wheel_notches: f32) -> f32 {
	raw := clamp_tree_scale(curr_scale) + wheel_notches * TREE_SCALE_STEP
	return clamp(math.round(raw * 100.0) / 100.0, TREE_SCALE_MIN, TREE_SCALE_MAX)
}

@(private = "file")
_utf8_prefix_bytes :: proc(s: string, n_runes: int) -> string {
	if n_runes <= 0 || len(s) == 0 do return ""
	count := 0
	for _, byte_idx in s {
		if count == n_runes {
			return s[:byte_idx]
		}
		count += 1
	}
	return s
}

// Truncates `name` using middle-ellipsis when it exceeds `max_runes`, preserving file
// extensions on files and slicing only on UTF-8 rune boundaries.
format_middle_ellipsis :: proc(name: string, ext: string, is_dir: bool, max_runes: int, allocator := context.temp_allocator) -> string {
	if max_runes <= 0 || len(name) == 0 do return ""
	total_runes := utf8.rune_count_in_string(name)
	if total_runes <= max_runes {
		return name
	}
	if max_runes <= 2 {
		return _utf8_prefix_bytes(name, max_runes)
	}
	ext_runes := utf8.rune_count_in_string(ext)
	if !is_dir && ext_runes > 0 && strings.has_suffix(name, ext) && ext_runes + 4 <= max_runes {
		keep_prefix := max(2, max_runes - ext_runes - 2)
		return fmt.aprintf("%s..%s", _utf8_prefix_bytes(name, keep_prefix), ext, allocator = allocator)
	}
	return fmt.aprintf("%s..", _utf8_prefix_bytes(name, max(1, max_runes - 2)), allocator = allocator)
}

// Fast pure in-memory lexical canonicalization for per-frame UI rendering
// (tree selection highlights, ancestor checks, bookmarks) with ZERO OS/NTFS syscalls!
// Disk mutations and navigation still use `fe_canonical_path` / `os_resolve_real_path`.
fe_lexical_canon_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	if path == "" do return ""
	lex := engine.os_resolve_lexical_path(path, context.temp_allocator)
	if lex == "" do return ""
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		return strings.to_lower(lex, alloc)
	} else {
		return strings.clone(lex, alloc)
	}
}

// Canonicalizes a filesystem path into a slash-normalized real absolute key for strict
// root containment checks (resolves symlinks/NTFS junctions and `..` traversal; case-insensitive on Windows/macOS).
fe_canonical_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	if path == "" do return ""
	real_p := engine.os_resolve_real_path(path, context.temp_allocator)
	if real_p == "" do return ""
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		return strings.to_lower(real_p, alloc)
	} else {
		return strings.clone(real_p, alloc)
	}
}

// Computes the display-cased relative path of `curr_path` inside `root_dir` using
// the same canonical real-path resolution as `fe_path_is_within_root`, preventing
// mid-path slicing when either path traverses a symlink or Windows NTFS junction.
@(private = "file")
_fe_relative_within_root :: proc(curr_path, root_dir: string, alloc := context.temp_allocator) -> (rel: string, ok: bool) {
	if curr_path == "" || root_dir == "" do return "", false
	real_curr := engine.os_resolve_real_path(curr_path, context.temp_allocator)
	real_root := engine.os_resolve_real_path(root_dir, context.temp_allocator)
	if real_curr == "" || real_root == "" do return "", false

	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		canon_curr := strings.to_lower(real_curr, context.temp_allocator)
		canon_root := strings.to_lower(real_root, context.temp_allocator)
	} else {
		canon_curr := real_curr
		canon_root := real_root
	}
	if canon_curr == canon_root do return "", true
	if strings.has_suffix(canon_root, "/") {
		if !strings.has_prefix(canon_curr, canon_root) do return "", false
	} else {
		if len(canon_curr) <= len(canon_root) || !strings.has_prefix(canon_curr, canon_root) || canon_curr[len(canon_root)] != '/' {
			return "", false
		}
	}

	raw_rel := ""
	if len(real_curr) >= len(real_root) {
		prefix_ok := false
		when ODIN_OS == .Windows || ODIN_OS == .Darwin {
			prefix_ok = strings.equal_fold(real_curr[:len(real_root)], real_root)
		} else {
			prefix_ok = strings.has_prefix(real_curr, real_root)
		}
		if prefix_ok && (len(real_curr) == len(real_root) || strings.has_suffix(real_root, "/") || real_curr[len(real_root)] == '/') {
			raw_rel = real_curr[len(real_root):]
		}
	}
	if raw_rel == "" && len(canon_curr) > len(canon_root) {
		raw_rel = canon_curr[len(canon_root):]
	}
	return strings.clone(strings.trim_prefix(raw_rel, "/"), alloc), true
}

// Returns true strictly when `path` is equal to `root` or a subdirectory/file inside `root`.
// Blocks `..` traversal and parent OS folders (e.g. Desktop / C:/).
fe_path_is_within_root :: proc(path, root: string) -> bool {
	if path == "" || root == "" do return false
	cp := fe_canonical_path(path, context.temp_allocator)
	cr := fe_canonical_path(root, context.temp_allocator)
	if cp == "" || cr == "" do return false
	if cp == cr do return true
	if strings.has_suffix(cr, "/") {
		return strings.has_prefix(cp, cr)
	}
	return len(cp) > len(cr) && strings.has_prefix(cp, cr) && cp[len(cr)] == '/'
}

// Returns the active project root directory when an external project is open.
fe_project_root_dir :: proc(alloc := context.temp_allocator) -> (string, bool) {
	if !engine.has_active_project() do return "", false
	return strings.clone(".", alloc), true
}

// Returns the Haati Engine root directory (slash-normalized).
fe_engine_root_dir :: proc(alloc := context.temp_allocator) -> (string, bool) {
	if eng_root := engine.engine_root(context.temp_allocator); eng_root != "" {
		clean_e, _ := filepath.clean(eng_root, context.temp_allocator)
		norm_e, _ := strings.replace_all(clean_e, "\\", "/", context.temp_allocator)
		return strings.clone(norm_e, alloc), true
	}
	if os.exists("../plugins") do return strings.clone("..", alloc), true
	if os.exists("plugins") do return strings.clone(".", alloc), true
	return "", false
}

// Classifies `path` as belonging to `.Project` or `.Engine`; returns `ok = false`
// for any path outside both allowed roots (preventing OS Desktop / C:/ breakout).
fe_detect_root_for_path :: proc(path: string) -> (root: Explorer_Root_Kind, ok: bool) {
	if path == "" do return .Project, false
	if proj_root, has_proj := fe_project_root_dir(context.temp_allocator); has_proj {
		if fe_path_is_within_root(path, proj_root) {
			return .Project, true
		}
	}
	if eng_root, has_eng := fe_engine_root_dir(context.temp_allocator); has_eng {
		if fe_path_is_within_root(path, eng_root) {
			return .Engine, true
		}
	}
	return .Project, false
}

// Clamps `path` to the allowed Project/Engine roots. If `path` escaped outside both roots,
// returns the preferred root's directory with `was_clamped = true`.
fe_clamp_path_to_allowed_roots :: proc(
	path:           string,
	preferred_root: Explorer_Root_Kind,
	alloc := context.temp_allocator,
) -> (clamped: string, resolved_root: Explorer_Root_Kind, was_clamped: bool) {
	if detected, ok := fe_detect_root_for_path(path); ok {
		clean_p, _ := filepath.clean(path, context.temp_allocator)
		norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
		return strings.clone(norm_p, alloc), detected, false
	}
	if preferred_root == .Project {
		if proj_root, has_proj := fe_project_root_dir(alloc); has_proj {
			return proj_root, .Project, true
		}
	}
	if eng_root, has_eng := fe_engine_root_dir(alloc); has_eng {
		return eng_root, .Engine, true
	}
	if proj_root, has_proj := fe_project_root_dir(alloc); has_proj {
		return proj_root, .Project, true
	}
	return strings.clone(get_workspace_root(), alloc), preferred_root, true
}

// Builds clean virtual breadcrumbs strictly rooted at `root_dir`, stripping any host OS
// prefix (`C:/Users/.../Desktop/...`) so clicking a breadcrumb can NEVER escape the root.
fe_virtual_breadcrumbs :: proc(
	curr_path:  string,
	root_dir:   string,
	root_label: string,
	alloc := context.temp_allocator,
) -> [dynamic]Virtual_Crumb {
	crumbs := make([dynamic]Virtual_Crumb, 0, 8, alloc)
	clean_root, _ := filepath.clean(root_dir, context.temp_allocator)
	norm_root, _ := strings.replace_all(clean_root, "\\", "/", context.temp_allocator)
	append(&crumbs, Virtual_Crumb{
		label     = strings.clone(root_label, alloc),
		disk_path = strings.clone(norm_root, alloc),
	})

	rel, within := _fe_relative_within_root(curr_path, root_dir, context.temp_allocator)
	if !within || rel == "" do return crumbs

	accum := norm_root
	parts := strings.split(rel, "/", context.temp_allocator)
	for seg in parts {
		if seg == "" || seg == "." || seg == ".." do continue
		if accum == "." {
			accum = seg
		} else if strings.has_suffix(accum, "/") {
			accum = strings.concatenate({accum, seg}, context.temp_allocator)
		} else {
			accum = strings.concatenate({accum, "/", seg}, context.temp_allocator)
		}
		append(&crumbs, Virtual_Crumb{
			label     = strings.clone(seg, alloc),
			disk_path = strings.clone(accum, alloc),
		})
	}
	return crumbs
}

// Formats a clean virtual display path (`Project://assets/materials` or `Engine://haati/shaders`).
fe_virtual_display_path :: proc(curr_path: string, root: Explorer_Root_Kind, root_dir: string, alloc := context.temp_allocator) -> string {
	scheme := root == .Project ? "Project://" : "Engine://"
	rel, within := _fe_relative_within_root(curr_path, root_dir, context.temp_allocator)
	if !within || rel == "" {
		return strings.clone(scheme, alloc)
	}
	return fmt.aprintf("%s%s", scheme, rel, allocator = alloc)
}

get_workspace_root :: proc() -> string {
	if engine.has_active_project() do return "."
	if eng_root := engine.engine_root(context.temp_allocator); eng_root != "" {
		return eng_root
	}
	if os.exists("../plugins") do return ".."
	if os.exists("plugins") do return "."
	return ".."
}

resolve_workspace_path :: proc(rel: string, allocator := context.allocator) -> string {
	clean_rel, _ := filepath.clean(rel, context.temp_allocator)
	norm_rel, _ := strings.replace_all(clean_rel, "\\", "/", context.temp_allocator)
	if norm_rel == "." || norm_rel == "" {
		return strings.clone(get_workspace_root(), allocator)
	}
	if strings.has_prefix(norm_rel, "..") || filepath.is_abs(norm_rel) {
		return strings.clone(norm_rel, allocator)
	}
	ws := get_workspace_root()
	if ws == "." {
		return strings.clone(norm_rel, allocator)
	}
	joined, _ := filepath.join({ws, norm_rel}, context.temp_allocator)
	clean_joined, _ := filepath.clean(joined, context.temp_allocator)
	norm_joined, _ := strings.replace_all(clean_joined, "\\", "/", context.temp_allocator)
	return strings.clone(norm_joined, allocator)
}

@(private = "file")
_bookmarks: [dynamic]Bookmark
@(private = "file")
_bookmarks_init := false

_init_bookmarks :: proc() {
	if _bookmarks_init do return
	_bookmarks_init = true
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	_bookmarks = make([dynamic]Bookmark)
	if engine.has_active_project() {
		append(&_bookmarks, Bookmark{
			label = fmt.aprintf("Project (%s)", engine.active_project_name()),
			path  = strings.clone("."),
			icon  = "\uf720",
			root  = .Project,
		})
		append(&_bookmarks, Bookmark{
			label = strings.clone("Project Assets"),
			path  = strings.clone("assets"),
			icon  = "\ue2c7",
			root  = .Project,
		})
		for sub in ([?]struct{ lbl, rel, ic: string }{
			{"Scenes",    "assets/scenes",    "\uf720"},
			{"Materials", "assets/materials", "\ue40a"},
			{"Scripts",   "assets/scripts",   "\ue86f"},
		}) {
			if os.is_dir(sub.rel) {
				append(&_bookmarks, Bookmark{
					label = strings.clone(sub.lbl),
					path  = strings.clone(sub.rel),
					icon  = sub.ic,
					root  = .Project,
				})
			}
		}
	}
	if eng_root, has_eng := fe_engine_root_dir(context.temp_allocator); has_eng {
		append(&_bookmarks, Bookmark{
			label = strings.clone("Engine Root"),
			path  = strings.clone(eng_root),
			icon  = "\ue869",
			root  = .Engine,
		})
	}
	if eng_haati := engine.engine_haati_dir(context.temp_allocator); eng_haati != "" {
		append(&_bookmarks, Bookmark{
			label = strings.clone("Engine Core (haati)"),
			path  = strings.clone(eng_haati),
			icon  = "\ue869",
			root  = .Engine,
		})
		eng_shaders, _ := filepath.join({eng_haati, "shaders"}, context.temp_allocator)
		if os.is_dir(eng_shaders) {
			append(&_bookmarks, Bookmark{
				label = strings.clone("Engine Shaders"),
				path  = strings.clone(eng_shaders),
				icon  = "\ue40a",
				root  = .Engine,
			})
		}
	}
	if eng_core := engine.engine_core_components_dir(context.temp_allocator); eng_core != "" && os.is_dir(eng_core) {
		append(&_bookmarks, Bookmark{
			label = strings.clone("Core Modules"),
			path  = strings.clone(eng_core),
			icon  = "\ue30a",
			root  = .Engine,
		})
	}
	if eng_plugins := engine.engine_plugins_dir(context.temp_allocator); eng_plugins != "" {
		append(&_bookmarks, Bookmark{
			label = strings.clone("Engine Plugins"),
			path  = strings.clone(eng_plugins),
			icon  = "\ue87b",
			root  = .Engine,
		})
		ctrl_rig, _ := filepath.join({eng_plugins, "control_rig", "assets"}, context.temp_allocator)
		if os.exists(ctrl_rig) {
			append(&_bookmarks, Bookmark{
				label = strings.clone("Control Rig"),
				path  = strings.clone(ctrl_rig),
				icon  = "\ue71c",
				root  = .Engine,
			})
		}
	}
}

get_bookmarks :: proc() -> []Bookmark {
	_init_bookmarks()
	return _bookmarks[:]
}

file_explorer_shutdown :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for bm in _bookmarks {
		delete(bm.label)
		delete(bm.path)
	}
	delete(_bookmarks)
	_bookmarks = nil
	_bookmarks_init = false
	if _ide_custom_exe != "" {
		delete(_ide_custom_exe)
		_ide_custom_exe = ""
	}
}

is_bookmark :: proc(path: string) -> bool {
	_init_bookmarks()
	clean, _ := filepath.clean(path, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	for bm in _bookmarks {
		if bm.path == norm || bm.path == path do return true
	}
	return false
}

add_bookmark :: proc(label: string, path: string) -> bool {
	_init_bookmarks()
	clean, _ := filepath.clean(path, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	for bm in _bookmarks {
		if bm.path == norm do return false
	}
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	detected_root, root_ok := fe_detect_root_for_path(norm)
	if !root_ok do return false
	append(&_bookmarks, Bookmark{
		label = strings.clone(label),
		path  = strings.clone(norm),
		icon  = "\ue2c7",
		root  = detected_root,
	})
	return true
}

remove_bookmark :: proc(path: string) -> bool {
	_init_bookmarks()
	clean, _ := filepath.clean(path, context.temp_allocator)
	norm, _ := strings.replace_all(clean, "\\", "/", context.temp_allocator)
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for i in 0 ..< len(_bookmarks) {
		if _bookmarks[i].path == norm || _bookmarks[i].path == path {
			delete(_bookmarks[i].label)
			delete(_bookmarks[i].path)
			ordered_remove(&_bookmarks, i)
			return true
		}
	}
	return false
}

format_file_size :: proc(size_bytes: i64) -> string {
	if size_bytes < 1024 {
		return fmt.tprintf("%d B", size_bytes)
	} else if size_bytes < 1024 * 1024 {
		return fmt.tprintf("%.1f KB", f32(size_bytes) / 1024.0)
	} else if size_bytes < 1024 * 1024 * 1024 {
		return fmt.tprintf("%.2f MB", f32(size_bytes) / (1024.0 * 1024.0))
	} else {
		return fmt.tprintf("%.2f GB", f32(size_bytes) / (1024.0 * 1024.0 * 1024.0))
	}
}

classify_file :: proc(name: string, is_dir: bool) -> (kind: File_Type_Kind, type_name: string, icon_code: string, color: [4]f32) {
	if is_dir {
		return .Folder, "Folder", "\ue2c7", {1.0, 0.82, 0.28, 1.0} // Folder icon
	}

	ext := strings.to_lower(filepath.ext(name), context.temp_allocator)
	switch ext {
	case ".scene":
		return .Scene, "Haati Scene", "\uf720", {0.82, 0.45, 1.0, 1.0}
	case ".tscn", ".scn":
		return .Scene, "Godot Scene", "\uf720", {0.72, 0.40, 0.95, 1.0}
	case ".level":
		return .Scene, "Level Map", "\uf720", {0.88, 0.50, 1.0, 1.0}
	case ".glb", ".gltf":
		return .Model3D, "3D Model (glTF)", "\ue1bd", {0.25, 0.90, 0.55, 1.0}
	case ".fmesh":
		return .Model3D, "Faker CSG Prefab (.fmesh)", "\ue1bd", {0.35, 0.95, 0.72, 1.0}
	case ".fbx", ".obj", ".dae":
		return .Model3D, "3D Mesh", "\ue1bd", {0.20, 0.82, 0.65, 1.0}
	case ".png", ".jpg", ".jpeg", ".tga", ".bmp", ".webp":
		return .Texture, "Texture / Image", "\ue3f4", {0.30, 0.85, 1.0, 1.0}
	case ".wav", ".ogg", ".mp3", ".flac":
		return .Audio, "Audio Sound", "\ue405", {1.0, 0.45, 0.65, 1.0}
	case ".odin":
		return .Script, "Odin Script", "\ue86f", {0.35, 0.70, 1.0, 1.0}
	case ".bodin":
		return .Script, "Blueprint Script (.bodin)", "\ue97a", {0.18, 0.86, 0.94, 1.0}
	case ".gd":
		return .Script, "GDScript", "\ue86f", {0.45, 0.75, 1.0, 1.0}
	case ".cs":
		return .Script, "C# Script", "\ue86f", {0.55, 0.65, 0.95, 1.0}
	case ".json":
		return .DataConfig, "JSON Data", "\ue873", {1.0, 0.65, 0.25, 1.0}
	case ".toml", ".yaml", ".yml", ".ini", ".cfg", ".tres", ".res":
		return .DataConfig, "Config / Resource", "\ue873", {1.0, 0.60, 0.30, 1.0}
	case ".mat", ".material":
		return .Material, "Material Asset", "\ue40a", {1.0, 0.80, 0.20, 1.0}
	case ".glsl", ".shader":
		return .Material, "GLSL Shader", "\ue40a", {1.0, 0.75, 0.30, 1.0}
	case ".motion":
		return .GenericFile, "Motion Clip (.motion)", "\ue71c", {0.95, 0.58, 0.24, 1.0}
	case ".ttf", ".otf":
		return .Font, "TrueType Font", "\ue873", {0.90, 0.90, 0.50, 1.0}
	case:
		return .GenericFile, "File", "\ue873", {0.70, 0.75, 0.80, 1.0}
	}
}

// Pre-computes lowercase and delimiter-stripped ("node_3.odin" -> "node3odin") keys once
// so multi-core search matching performs zero allocations and zero string building per item.
normalize_search_key :: proc(s: string, allocator := context.allocator) -> (lower: string, norm: string) {
	return engine.normalize_search_key(s, allocator)
}

should_skip_search_dir :: proc(dir_name: string, show_hidden: bool = false) -> bool {
	if !show_hidden && strings.has_prefix(dir_name, ".") do return true
	switch dir_name {
	case "builds", "bin", "library", ".git", ".gemini", ".system_generated", ".vscode", ".idea", ".junie", "node_modules":
		return true
	}
	return false
}

make_file_item :: proc(name: string, norm_path: string, is_dir: bool, size_bytes: i64, mod_time: time.Time, allocator := context.allocator, is_link: bool = false) -> File_Item {
	ext := strings.to_lower(filepath.ext(name), context.temp_allocator)
	kind, type_name, icon, col := classify_file(name, is_dir)
	name_lower, name_norm := normalize_search_key(name, allocator)
	path_lower := strings.to_lower(norm_path, allocator)
	return File_Item{
		name        = strings.clone(name, allocator),
		path        = strings.clone(norm_path, allocator),
		name_lower  = name_lower,
		name_norm   = name_norm,
		path_lower  = path_lower,
		is_dir      = is_dir,
		is_link     = is_link,
		size_bytes  = size_bytes,
		mod_time    = mod_time,
		extension   = strings.clone(ext, allocator),
		kind        = kind,
		type_name   = type_name,
		icon_code   = icon,
		badge_color = col,
	}
}

sort_file_items :: proc(items: []File_Item, mode: Sort_Mode = .Name_Asc) {
	if len(items) <= 1 do return
	switch mode {
	case .Name_Asc:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			return a.name_lower < b.name_lower
		})
	case .Name_Desc:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			return a.name_lower > b.name_lower
		})
	case .Date_Newest:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			if a.mod_time._nsec != b.mod_time._nsec do return a.mod_time._nsec > b.mod_time._nsec
			return a.name_lower < b.name_lower
		})
	case .Date_Oldest:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			if a.mod_time._nsec != b.mod_time._nsec do return a.mod_time._nsec < b.mod_time._nsec
			return a.name_lower < b.name_lower
		})
	case .Size_Largest:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			if a.size_bytes != b.size_bytes do return a.size_bytes > b.size_bytes
			return a.name_lower < b.name_lower
		})
	case .Size_Smallest:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			if a.size_bytes != b.size_bytes do return a.size_bytes < b.size_bytes
			return a.name_lower < b.name_lower
		})
	case .Type_Asc:
		slice.sort_by(items, proc(a, b: File_Item) -> bool {
			if a.is_dir != b.is_dir do return a.is_dir
			if a.extension != b.extension do return a.extension < b.extension
			return a.name_lower < b.name_lower
		})
	}
}

read_dir_items :: proc(dir_path: string, show_hidden: bool = false, allocator := context.allocator, sort_mode: Sort_Mode = .Name_Asc) -> [dynamic]File_Item {
	items := make([dynamic]File_Item, allocator)
	clean_dir, _ := filepath.clean(dir_path, context.temp_allocator)

	handle, err := os.open(clean_dir)
	if err != nil do return items
	defer os.close(handle)

	fi_slice, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil do return items
	defer os.file_info_slice_delete(fi_slice, context.temp_allocator)

	for fi in fi_slice {
		if !show_hidden && strings.has_prefix(fi.name, ".") do continue
		if engine.path_has_meta_suffix(fi.name) do continue
		if !show_hidden && (fi.name == "components_ext_generated.odin" ||
		                    fi.name == "unions_generated.odin" ||
		                    fi.name == "bp_nodes_wrappers_generated.odin" ||
		                    strings.has_suffix(fi.name, "_mhgraph_generated.odin")) {
			continue
		}

		full, _ := filepath.join({clean_dir, fi.name}, context.temp_allocator)
		normalized_path, _ := strings.replace_all(full, "\\", "/", context.temp_allocator)
		is_dir := engine.os_entry_is_dir(fi.type, full)
		is_link := fi.type == .Symlink

		append(&items, make_file_item(fi.name, normalized_path, is_dir, fi.size, fi.modification_time, allocator, is_link))
	}

	sort_file_items(items[:], sort_mode)
	return items
}

// ─────────────────────────────────────────────────────────────
// MULTI-CORE SLICED SEARCH & INCREMENTAL NARROWING ENGINE
// ─────────────────────────────────────────────────────────────

Prepared_Query :: engine.Prepared_Search_Query

prepare_search_query :: proc(query: string, allocator := context.temp_allocator) -> Prepared_Query {
	return engine.prepare_search_query(query, allocator)
}

// Pure, lock-free, zero-allocation predicate safe to execute across worker threads.
item_matches_prepared_query :: proc(item: File_Item, pq: ^Prepared_Query) -> bool {
	return engine.search_match_cached(item.name_lower, item.name_norm, pq, item.path_lower, require_primary_hit = true)
}

// Returns true when `new_query` is a strict narrowing refinement of `old_query`
// (e.g. user typed additional characters at the end or beginning of `old_query`),
// allowing the search engine to slice and filter ONLY the previous match list
// instead of rescanning the full scope index.
can_narrow_search_query :: proc(old_query: string, new_query: string) -> bool {
	return engine.can_narrow_search_query(old_query, new_query)
}

@(private = "package")
_scope_canon_dir_key :: proc(dir_path: string, alloc := context.temp_allocator) -> string {
	return fe_canonical_path(dir_path, alloc)
}

@(private = "file")
_collect_scope_recursive :: proc(
	dir_path:     string,
	show_hidden:  bool,
	out_items:    ^[dynamic]File_Item,
	depth:        int,
	alloc:        runtime.Allocator,
	max_depth:    int,
	max_items:    int,
	visited:      ^map[string]bool,
	cancel_gen:   ^u64,
	expected_gen: u64,
) {
	if depth > max_depth || len(out_items^) >= max_items do return
	if cancel_gen != nil && intrinsics.atomic_load_explicit(cancel_gen, .Acquire) != expected_gen do return

	clean_dir, _ := filepath.clean(dir_path, context.temp_allocator)
	norm_dir, _ := strings.replace_all(clean_dir, "\\", "/", context.temp_allocator)
	if _, ok := fe_detect_root_for_path(norm_dir); !ok do return

	if visited != nil {
		ckey := _scope_canon_dir_key(clean_dir, context.temp_allocator)
		if ckey in visited^ do return
		visited^[ckey] = true
	}

	handle, err := os.open(clean_dir)
	if err != nil do return
	defer os.close(handle)

	entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil do return
	defer os.file_info_slice_delete(entries, context.temp_allocator)

	for entry in entries {
		if len(out_items^) >= max_items do break
		if cancel_gen != nil && intrinsics.atomic_load_explicit(cancel_gen, .Acquire) != expected_gen do break
		if engine.path_has_meta_suffix(entry.name) do continue

		full_path, _ := filepath.join({norm_dir, entry.name}, context.temp_allocator)
		norm_path, _ := strings.replace_all(full_path, "\\", "/", context.temp_allocator)
		if _, ok := fe_detect_root_for_path(norm_path); !ok do continue
		is_dir := engine.os_entry_is_dir(entry.type, full_path)
		is_link := entry.type == .Symlink
		if is_dir {
			if should_skip_search_dir(entry.name, show_hidden) do continue
		} else {
			if !show_hidden && strings.has_prefix(entry.name, ".") do continue
		}

		append(out_items, make_file_item(entry.name, norm_path, is_dir, entry.size, entry.modification_time, alloc, is_link))

		if is_dir {
			_collect_scope_recursive(norm_path, show_hidden, out_items, depth + 1, alloc, max_depth, max_items, visited, cancel_gen, expected_gen)
		}
	}
}

// Builds an in-memory index of `File_Item`s for the given `root_dir` and `scope`.
// Rebuilt only when the folder/scope changes or on explicit refresh — never on keystrokes!
build_scope_index :: proc(
	root_dir:       string,
	scope:          Search_Scope,
	show_hidden:    bool = false,
	allocator :=    context.allocator,
	max_depth:      int = 12,
	max_items:      int = 8192,
	cancel_gen:     ^u64 = nil,
	expected_gen:   u64 = 0,
	scope_root_dir: string = "",
) -> [dynamic]File_Item {
	if scope == .Active_Folder_Flat {
		return read_dir_items(root_dir, show_hidden, allocator)
	}
	items := make([dynamic]File_Item, allocator)
	visited := make(map[string]bool, 64, context.temp_allocator)
	if scope == .All_Both_Roots {
		if proj_r, has_p := fe_project_root_dir(context.temp_allocator); has_p {
			_collect_scope_recursive(proj_r, show_hidden, &items, 0, allocator, max_depth, max_items, &visited, cancel_gen, expected_gen)
		}
		if eng_r, has_e := fe_engine_root_dir(context.temp_allocator); has_e {
			_collect_scope_recursive(eng_r, show_hidden, &items, 0, allocator, max_depth, max_items, &visited, cancel_gen, expected_gen)
		}
		return items
	}
	target_root := root_dir
	if scope == .All_Project {
		target_root = scope_root_dir != "" ? scope_root_dir : get_workspace_root()
	}
	_collect_scope_recursive(target_root, show_hidden, &items, 0, allocator, max_depth, max_items, &visited, cancel_gen, expected_gen)
	return items
}

@(private = "file")
_Parallel_Search_Batch_Ctx :: struct {
	candidates:  []File_Item,
	pq:          Prepared_Query,
	match_flags: []u8,
}

@(private = "file")
_parallel_search_worker :: proc(start, end: int, userdata: rawptr) {
	ctx := cast(^_Parallel_Search_Batch_Ctx)userdata
	// Odin array slicing: each worker operates strictly on its disjoint slice `candidates[start:end]`
	// and writes to its disjoint slice `match_flags[start:end]`.
	sub_candidates := ctx.candidates[start:end]
	sub_flags      := ctx.match_flags[start:end]
	for i in 0 ..< len(sub_candidates) {
		sub_flags[i] = 1 if item_matches_prepared_query(sub_candidates[i], &ctx.pq) else 0
	}
}

// Filters `candidates` against `query` by slicing the array across worker threads via `engine.job_parallel_for`,
// then compacts the surviving items into `out_results` on the main thread and sorts them by `sort_mode`.
filter_items_parallel :: proc(
	candidates: []File_Item,
	query: string,
	out_results: ^[dynamic]File_Item,
	sort_mode: Sort_Mode = .Name_Asc,
	max_results: int = 2000,
) {
	clear(out_results)
	if len(candidates) == 0 do return

	pq := prepare_search_query(query, context.temp_allocator)
	if len(pq.raw_lower) == 0 {
		count := min(len(candidates), max_results)
		for i in 0 ..< count {
			append(out_results, candidates[i])
		}
		sort_file_items(out_results[:], sort_mode)
		return
	}

	// For small candidate slices (< 256 items, e.g. Active Folder search or narrowed results),
	// filter directly on the calling core to avoid worker thread wake/sync micro-stutters!
	if len(candidates) < 256 {
		for i in 0 ..< len(candidates) {
			if item_matches_prepared_query(candidates[i], &pq) {
				append(out_results, candidates[i])
				if len(out_results^) >= max_results do break
			}
		}
		sort_file_items(out_results[:], sort_mode)
		return
	}

	flags := make([]u8, len(candidates), context.temp_allocator)
	batch_ctx := _Parallel_Search_Batch_Ctx{
		candidates  = candidates,
		pq          = pq,
		match_flags = flags,
	}

	// Slice array into cache-line friendly chunks across the engine worker pool
	batch_size := max(64, len(candidates) / 8)
	engine.job_parallel_for(len(candidates), batch_size, _parallel_search_worker, &batch_ctx)

	for i in 0 ..< len(candidates) {
		if flags[i] != 0 {
			append(out_results, candidates[i])
			if len(out_results^) >= max_results do break
		}
	}

	sort_file_items(out_results[:], sort_mode)
}

free_items :: proc(items: ^[dynamic]File_Item) {
	if items == nil do return
	clear(items)
}

// Returns the human-readable name of the current operating system's file explorer.
get_os_explorer_name :: proc() -> string {
	when ODIN_OS == .Windows {
		return "Windows Explorer"
	} else when ODIN_OS == .Darwin {
		return "Finder (macOS)"
	} else when ODIN_OS == .Linux {
		return "Dolphin / File Manager"
	} else {
		return "OS File Explorer"
	}
}

// Reveal a file or folder in the OS File Explorer (Windows Explorer with `/select,`)
reveal_in_os :: proc(path: string) -> bool {
	return engine.os_reveal_in_os(path)
}

// Open file or directory using system default program
open_in_os :: proc(path: string) -> bool {
	return engine.os_open_in_os(path)
}

// Resolves any source file path (relative, plugin-relative, two-root engine/project, or
// moonhug/packages-relative) to a canonical, guaranteed-existing absolute path on disk.
resolve_source_file_path :: proc(raw_path: string, allocator := context.temp_allocator) -> (abs_path: string, ok: bool) {
	if len(raw_path) == 0 do return "", false

	norm_raw, _ := strings.replace_all(raw_path, "\\", "/", context.temp_allocator)
	for strings.has_prefix(norm_raw, "./") {
		norm_raw = norm_raw[2:]
	}

	// If already absolute and exists
	if filepath.is_abs(norm_raw) && os.exists(norm_raw) {
		clean_abs, _ := filepath.clean(norm_raw, context.temp_allocator)
		abs, err := filepath.abs(clean_abs, allocator)
		if err == nil do return abs, true
		return strings.clone(clean_abs, allocator), true
	}

	proj_root := engine.has_active_project() ? engine.active_project_root() : ""
	eng_root  := engine.engine_root(context.temp_allocator)
	eng_haati := engine.engine_haati_dir(context.temp_allocator)
	eng_core  := engine.engine_core_components_dir(context.temp_allocator)
	eng_plugs := engine.engine_plugins_dir(context.temp_allocator)
	eng_pkgs  := engine.engine_packages_dir(context.temp_allocator)
	repo_root := engine.resolve_repo_root(context.temp_allocator)
	ws_root   := get_workspace_root()
	ws_abs, _ := filepath.abs(ws_root, context.temp_allocator)

	search_roots := make([dynamic]string, context.temp_allocator)
	_append_unique_root :: proc(roots: ^[dynamic]string, dir: string) {
		if dir == "" do return
		clean_d, _ := filepath.clean(dir, context.temp_allocator)
		abs_d, err := filepath.abs(clean_d, context.temp_allocator)
		val := err == nil ? abs_d : clean_d
		for r in roots^ {
			if engine.paths_equal(r, val) do return
		}
		append(roots, val)
	}
	_append_unique_root(&search_roots, proj_root)
	_append_unique_root(&search_roots, ws_abs)
	_append_unique_root(&search_roots, eng_root)
	_append_unique_root(&search_roots, eng_haati)
	_append_unique_root(&search_roots, repo_root)

	candidates := make([dynamic]string, context.temp_allocator)

	// 1. Package prefixes: "haati/packages/<pkg>/...", "moonhug/packages/<pkg>/...", "packages/<pkg>/..."
	pkg_sub := ""
	if strings.has_prefix(norm_raw, "haati/packages/") {
		pkg_sub = norm_raw[len("haati/packages/"):]
	} else if strings.has_prefix(norm_raw, "moonhug/packages/") {
		pkg_sub = norm_raw[len("moonhug/packages/"):]
	} else if strings.has_prefix(norm_raw, "packages/") {
		pkg_sub = norm_raw[len("packages/"):]
	}
	if pkg_sub != "" {
		if eng_core != "" {
			if c, err := filepath.join({eng_core, pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if eng_plugs != "" {
			if c, err := filepath.join({eng_plugs, pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if eng_pkgs != "" {
			if c, err := filepath.join({eng_pkgs, pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if eng_root != "" {
			if c, err := filepath.join({eng_root, "core_components", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
			if c, err := filepath.join({eng_root, "plugins", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
			if c, err := filepath.join({eng_root, "haati", "packages", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if proj_root != "" {
			if slug := engine.active_project_slug(context.temp_allocator); slug != "" {
				slug_prefix := strings.concatenate({slug, "/"}, context.temp_allocator)
				if len(pkg_sub) >= len(slug_prefix) && engine.paths_equal(pkg_sub[:len(slug_prefix)], slug_prefix) {
					if c, err := filepath.join({proj_root, pkg_sub[len(slug_prefix):]}, context.temp_allocator); err == nil {
						append(&candidates, c)
					}
				}
			}
		}
		for r in search_roots {
			if c, err := filepath.join({r, "core_components", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
			if c, err := filepath.join({r, "plugins", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
			if c, err := filepath.join({r, "haati", "packages", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
			if c, err := filepath.join({r, "packages", pkg_sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
	}

	// 2. "moonhug/<rest>" -> legacy alias of "haati/<rest>"
	if strings.has_prefix(norm_raw, "moonhug/") {
		sub := norm_raw[len("moonhug/"):]
		if eng_haati != "" {
			if c, err := filepath.join({eng_haati, sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if eng_root != "" {
			if c, err := filepath.join({eng_root, "haati", sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		for r in search_roots {
			if c, err := filepath.join({r, sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
	}

	// 3. "haati/<rest>" -> check engine_root/haati/<rest>, engine_haati/<rest>, or stripped <rest>
	if strings.has_prefix(norm_raw, "haati/") {
		sub := norm_raw[len("haati/"):]
		if eng_haati != "" {
			if c, err := filepath.join({eng_haati, sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		if eng_root != "" {
			if c, err := filepath.join({eng_root, norm_raw}, context.temp_allocator); err == nil do append(&candidates, c)
		}
		for r in search_roots {
			if c, err := filepath.join({r, sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
	}

	// 4. "plugins/<rest>"
	if strings.has_prefix(norm_raw, "plugins/") {
		sub := norm_raw[len("plugins/"):]
		if eng_plugs != "" {
			if c, err := filepath.join({eng_plugs, sub}, context.temp_allocator); err == nil do append(&candidates, c)
		}
	}

	// 5. Direct relative across search roots + cwd
	for r in search_roots {
		if c, err := filepath.join({r, norm_raw}, context.temp_allocator); err == nil do append(&candidates, c)
	}
	append(&candidates, norm_raw)

	for cand in candidates {
		clean_c, _ := filepath.clean(cand, context.temp_allocator)
		if os.exists(clean_c) {
			abs, err := filepath.abs(clean_c, allocator)
			if err == nil do return abs, true
			return strings.clone(clean_c, allocator), true
		}
	}

	fallback_root := eng_root != "" ? eng_root : ws_abs
	fallback, _ := filepath.join({fallback_root, norm_raw}, context.temp_allocator)
	return strings.clone(fallback, allocator), false
}

@(private = "file")
_find_blueprint_companion :: proc(stem: string, near_dir: string, allocator := context.temp_allocator) -> (string, bool) {
	if stem == "" do return "", false
	exts := [1]string{".bodin"}
	search_dirs := make([dynamic]string, context.temp_allocator)
	if near_dir != "" do append(&search_dirs, near_dir)
	if pr := engine.active_project_root(); pr != "" {
		if d, err := filepath.join({pr, "assets", "scripts"}, context.temp_allocator); err == nil do append(&search_dirs, d)
	}
	if er := engine.engine_root(context.temp_allocator); er != "" {
		if d, err := filepath.join({er, "assets", "scripts"}, context.temp_allocator); err == nil do append(&search_dirs, d)
	}
	if eh := engine.engine_haati_dir(context.temp_allocator); eh != "" {
		if d, err := filepath.join({eh, "assets", "scripts"}, context.temp_allocator); err == nil do append(&search_dirs, d)
	}
	for dir in search_dirs {
		for ext in exts {
			cand, err := filepath.join({dir, fmt.tprintf("%s%s", stem, ext)}, context.temp_allocator)
			if err == nil && os.exists(cand) {
				abs, aerr := filepath.abs(cand, allocator)
				if aerr == nil do return abs, true
				return strings.clone(cand, allocator), true
			}
		}
	}
	return "", false
}

// Classifies a script path so jump-to-code routes `.bodin` / `.mhgraph` (and generated
// companion Odin files) to Blueprint Studio while genuine `.odin` sources open in an IDE.
classify_script_jump_target :: proc(path: string, allocator := context.temp_allocator) -> (kind: Script_Jump_Target, target_path: string) {
	if len(path) == 0 do return .Odin_Code, ""
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	lo := strings.to_lower(norm, context.temp_allocator)
	if strings.has_suffix(lo, ".bodin") {
		return .Blueprint_Graph, strings.clone(path, allocator)
	}
	base := filepath.base(norm)
	dir := filepath.dir(norm)
	if strings.has_suffix(lo, "_mhgraph_generated.odin") && len(base) > len("_mhgraph_generated.odin") {
		stem := base[:len(base) - len("_mhgraph_generated.odin")]
		if comp, ok := _find_blueprint_companion(stem, dir, allocator); ok {
			return .Blueprint_Graph, comp
		}
		return .Blueprint_Graph, strings.clone(path, allocator)
	}
	if strings.has_suffix(lo, ".odin") && len(base) > len(".odin") {
		if strings.contains(lo, "/hot_scripts/") || strings.contains(lo, "/assets/scripts/") {
			stem := base[:len(base) - len(".odin")]
			if comp, ok := _find_blueprint_companion(stem, dir, allocator); ok {
				return .Blueprint_Graph, comp
			}
		}
	}
	return .Odin_Code, strings.clone(path, allocator)
}

@(private = "file")
_win_shell_launch :: proc(exe_path: string, params: string, win_dir: string) -> bool {
	when ODIN_OS == .Windows {
		return _os_shell_launch(exe_path, params, win_dir)
	} else {
		return false
	}
}

@(private = "file")
_launch_external_ide_preset :: proc(preset: External_IDE_Preset, custom_exe: string, win_r: string, win_f: string, line: int) -> bool {
	when ODIN_OS == .Windows {
		local_app := os.get_env("LOCALAPPDATA", context.temp_allocator)
		prog_files := os.get_env("ProgramFiles", context.temp_allocator)

		_try_vscode_like :: proc(candidates: []string, win_r, win_f: string, line: int) -> bool {
			params := line > 1 \
				? fmt.tprintf("\"%s\" -g \"%s:%d\"", win_r, win_f, line) \
				: fmt.tprintf("\"%s\" -g \"%s\"", win_r, win_f)
			for cand in candidates {
				if cand == "" do continue
				if strings.contains(cand, "\\") || strings.contains(cand, "/") {
					if !os.exists(cand) do continue
				}
				if _win_shell_launch(cand, params, win_r) do return true
			}
			return false
		}

		_try_rider :: proc(prog_files, local_app, win_r, win_f: string, line: int) -> bool {
			params := line > 1 \
				? fmt.tprintf("\"%s\" --line %d \"%s\"", win_r, line, win_f) \
				: fmt.tprintf("\"%s\" \"%s\"", win_r, win_f)
			cands := make([dynamic]string, context.temp_allocator)
			if prog_files != "" {
				append(&cands, fmt.tprintf("%s\\JetBrains\\JetBrains Rider\\bin\\rider64.exe", prog_files))
				append(&cands, fmt.tprintf("%s\\JetBrains\\Rider\\bin\\rider64.exe", prog_files))
			}
			if local_app != "" {
				append(&cands, fmt.tprintf("%s\\Programs\\Rider\\bin\\rider64.exe", local_app))
			}
			for cand in cands {
				if os.exists(cand) && _win_shell_launch(cand, params, win_r) do return true
			}
			if _win_shell_launch("rider64.exe", params, win_r) do return true
			if _win_shell_launch("rider.exe", params, win_r) do return true
			return false
		}

		_try_custom :: proc(exe: string, win_r, win_f: string, line: int) -> bool {
			if len(exe) == 0 do return false
			clean_exe, _ := filepath.clean(exe, context.temp_allocator)
			abs_exe, err := filepath.abs(clean_exe, context.temp_allocator)
			win_exe, _ := strings.replace_all(err == nil ? abs_exe : clean_exe, "/", "\\", context.temp_allocator)
			exe_lower := strings.to_lower(clean_exe, context.temp_allocator)
			params: string
			if strings.contains(exe_lower, "code") || strings.contains(exe_lower, "cursor") || strings.contains(exe_lower, "antigravity") || strings.contains(exe_lower, "agy") {
				params = line > 1 ? fmt.tprintf("\"%s\" -g \"%s:%d\"", win_r, win_f, line) : fmt.tprintf("\"%s\" -g \"%s\"", win_r, win_f)
			} else {
				params = line > 1 ? fmt.tprintf("\"%s\" --line %d \"%s\"", win_r, line, win_f) : fmt.tprintf("\"%s\" \"%s\"", win_r, win_f)
			}
			return _win_shell_launch(win_exe, params, win_r)
		}

		vscode_cands := [5]string{
			local_app != "" ? fmt.tprintf("%s\\Programs\\Microsoft VS Code\\Code.exe", local_app) : "",
			local_app != "" ? fmt.tprintf("%s\\Programs\\Microsoft VS Code\\bin\\code.cmd", local_app) : "",
			prog_files != "" ? fmt.tprintf("%s\\Microsoft VS Code\\Code.exe", prog_files) : "",
			"code.cmd",
			"code.exe",
		}
		cursor_cands := [4]string{
			local_app != "" ? fmt.tprintf("%s\\Programs\\cursor\\Cursor.exe", local_app) : "",
			local_app != "" ? fmt.tprintf("%s\\Programs\\cursor\\resources\\app\\bin\\cursor.cmd", local_app) : "",
			"cursor.cmd",
			"cursor.exe",
		}
		agy_cands := [5]string{
			local_app != "" ? fmt.tprintf("%s\\Programs\\Antigravity\\Antigravity.exe", local_app) : "",
			local_app != "" ? fmt.tprintf("%s\\Programs\\Antigravity\\bin\\antigravity.cmd", local_app) : "",
			"antigravity.cmd",
			"agy.cmd",
			"antigravity.exe",
		}

		switch preset {
		case .Custom:
			if _try_custom(custom_exe, win_r, win_f, line) do return true
		case .VS_Code:
			if _try_vscode_like(vscode_cands[:], win_r, win_f, line) do return true
		case .Cursor:
			if _try_vscode_like(cursor_cands[:], win_r, win_f, line) do return true
		case .Antigravity:
			if _try_vscode_like(agy_cands[:], win_r, win_f, line) do return true
		case .Rider:
			if _try_rider(prog_files, local_app, win_r, win_f, line) do return true
		case .Auto_Detect:
			if _try_custom(custom_exe, win_r, win_f, line) do return true
			if _try_rider(prog_files, local_app, win_r, win_f, line) do return true
			if _try_vscode_like(vscode_cands[:], win_r, win_f, line) do return true
			if _try_vscode_like(cursor_cands[:], win_r, win_f, line) do return true
			if _try_vscode_like(agy_cands[:], win_r, win_f, line) do return true
		}
		return false
	} else {
		return _os_launch_external_ide(preset, custom_exe, win_r, win_f, line)
	}
}

// Opens a source script (.odin) directly in the configured external IDE (Rider, VS Code,
// Cursor, Antigravity, or Custom executable) with project/engine workspace context.
open_script_in_external_ide :: proc(file_path: string, line: int = 1) -> bool {
	resolved, ok := resolve_source_file_path(file_path)
	target_file := resolved if ok else file_path

	clean_f, _ := filepath.clean(target_file, context.temp_allocator)
	abs_f, _ := filepath.abs(clean_f, context.temp_allocator)
	norm_f, _ := strings.replace_all(abs_f, "\\", "/", context.temp_allocator)

	root := ""
	if engine.has_active_project() {
		proj_norm, _ := strings.replace_all(engine.active_project_root(), "\\", "/", context.temp_allocator)
		proj_norm = strings.trim_right(proj_norm, "/")
		if proj_norm != "" && len(norm_f) >= len(proj_norm) && engine.paths_equal(norm_f[:len(proj_norm)], proj_norm) {
			root = proj_norm
		}
	}
	if root == "" {
		if eng_root := engine.engine_root(context.temp_allocator); eng_root != "" {
			root = eng_root
		} else {
			root = get_workspace_root()
		}
	}
	clean_r, _ := filepath.clean(root, context.temp_allocator)
	abs_r, _ := filepath.abs(clean_r, context.temp_allocator)

	launch_r := abs_r
	launch_f := norm_f
	when ODIN_OS == .Windows {
		launch_r, _ = strings.replace_all(abs_r, "/", "\\", context.temp_allocator)
		launch_f, _ = strings.replace_all(abs_f, "/", "\\", context.temp_allocator)
	}

	custom_exe := _ide_custom_exe != "" ? _ide_custom_exe : settings.ide_executable
	if _launch_external_ide_preset(_ide_preset, custom_exe, launch_r, launch_f, line) {
		return true
	}
	return open_in_os(target_file)
}

// Unified jump-to-script entry point used by File Explorer, Inspector, and Hierarchy:
// delegates to `open_script_smart_fn` (routes `.bodin` -> Blueprint Studio and `.odin` ->
// Odin Micro-Studio or External IDE per settings), falling back to external IDE.
open_script_in_ide :: proc(file_path: string, line: int = 1) -> bool {
	if open_script_smart_fn != nil {
		return open_script_smart_fn(file_path, line)
	}
	return open_script_in_external_ide(file_path, line)
}

@(private = "file")
_fe_path_is_writable :: proc(path: string, allow_leaf_symlink := false) -> bool {
	if !engine.path_is_writable_in_active_project(path, allow_leaf_symlink = allow_leaf_symlink) {
		return false
	}
	if !engine.has_active_project() {
		eng_root, ok := fe_engine_root_dir(context.temp_allocator)
		if !ok || !engine.path_is_writable_within_root(path, eng_root, deny_engine_root = false, allow_leaf_symlink = allow_leaf_symlink) {
			return false
		}
	}
	return true
}

@(private = "file")
_fe_chimera_sibling_path :: proc(path: string, allocator := context.temp_allocator) -> (sib: string, ok: bool) {
	if len(path) == 0 || os.is_dir(path) || engine.os_is_symlink_or_junction(path) do return "", false
	low := strings.to_lower(path, context.temp_allocator)
	cand := ""
	if strings.has_suffix(low, ".bodin") {
		cand = engine.vg_bodin_sibling_odin_path(path, allocator)
	} else if strings.has_suffix(low, ".odin") {
		cand = engine.vg_odin_sibling_bodin_path(path, allocator)
	} else {
		return "", false
	}
	if cand != "" && os.exists(cand) && !os.is_dir(cand) && !engine.os_is_symlink_or_junction(cand) {
		return cand, true
	}
	return "", false
}

@(private = "file")
_fe_chimera_target_sibling :: proc(target_path: string, allocator := context.temp_allocator) -> string {
	low := strings.to_lower(target_path, context.temp_allocator)
	if strings.has_suffix(low, ".bodin") {
		return engine.vg_bodin_sibling_odin_path(target_path, allocator)
	}
	if strings.has_suffix(low, ".odin") {
		return engine.vg_odin_sibling_bodin_path(target_path, allocator)
	}
	return ""
}

@(private = "file")
_fe_lookup_asset_guid :: proc(clean_p: string) -> engine.Asset_GUID {
	if g, gok := engine.asset_db_get_guid(clean_p); gok {
		return engine.Asset_GUID(g)
	}
	norm_p, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	ws, _ := filepath.clean(get_workspace_root(), context.temp_allocator)
	norm_ws, _ := strings.replace_all(ws, "\\", "/", context.temp_allocator)
	rel_p := strings.trim_prefix(norm_p, fmt.tprintf("%s/", norm_ws))
	rel_p = strings.trim_prefix(rel_p, "haati/")
	if g2, gok2 := engine.asset_db_get_guid(rel_p); gok2 {
		return engine.Asset_GUID(g2)
	}
	return {}
}

@(private = "file")
_fe_copy_single_file :: proc(src_path, target_path: string) -> bool {
	if _os_copy_file_fast(src_path, target_path) {
		_ = sync_odin_script_package_for_dir(target_path)
		return true
	}
	bytes, err := os.read_entire_file(src_path, context.temp_allocator)
	if err != nil do return false
	if !engine.os_write_file_atomic(target_path, bytes) do return false
	_ = sync_odin_script_package_for_dir(target_path)
	return true
}

create_folder :: proc(parent_dir: string, name: string) -> (string, bool) {
	if !_fe_path_is_writable(parent_dir) do return "", false
	trimmed := strings.trim_space(name)
	if !engine.is_safe_filename_segment(trimmed) do return "", false
	full, _ := filepath.join({parent_dir, trimmed}, context.temp_allocator)
	if !_fe_path_is_writable(full) do return "", false
	if os.exists(full) do return "", false
	err := os.make_directory(full)
	if err != nil do return "", false
	return strings.clone(full), true
}

create_file :: proc(parent_dir: string, filename: string, content: string) -> (string, bool) {
	if !_fe_path_is_writable(parent_dir) do return "", false
	trimmed := strings.trim_space(filename)
	if !engine.is_safe_filename_segment(trimmed) || engine.path_has_meta_suffix(trimmed) do return "", false
	full, _ := filepath.join({parent_dir, trimmed}, context.temp_allocator)
	if !_fe_path_is_writable(full) do return "", false
	if os.exists(full) do return "", false
	if !engine.os_write_file_atomic(full, transmute([]u8)content) do return "", false
	return strings.clone(full), true
}

fe_is_structural_root_path :: proc(clean_p: string) -> bool {
	norm, _ := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	norm = strings.trim_right(norm, "/")
	if norm == "" || norm == "." || norm == ".." || norm == "/" do return true

	// Canonicalize to an absolute path so bookmarked absolute paths (`C:/.../Haati_Engine/plugins/foo`)
	// cannot bypass relative-prefix protection checks.
	abs_norm := norm
	if abs_p, aerr := filepath.abs(clean_p, context.temp_allocator); aerr == nil && abs_p != "" {
		abs_norm, _ = strings.replace_all(abs_p, "\\", "/", context.temp_allocator)
		abs_norm = strings.trim_right(abs_norm, "/")
	}

	_matches_rel_protected :: proc(rel_low: string) -> bool {
		if rel_low == "" || rel_low == "assets" || rel_low == "projectsettings" || rel_low == "haati.project" ||
		   rel_low == "packages" || rel_low == "haati/packages" ||
		   rel_low == "core_components" || rel_low == "plugins" || rel_low == "haati" || rel_low == "haati/engine" || rel_low == "haati/editor" {
			return true
		}
		if strings.has_prefix(rel_low, "packages/") || strings.has_prefix(rel_low, "haati/packages/") || strings.has_prefix(rel_low, "plugins/") || strings.has_prefix(rel_low, "core_components/") {
			sub := rel_low
			if strings.has_prefix(rel_low, "haati/packages/") {
				sub = rel_low[len("haati/packages/"):]
			} else if strings.has_prefix(rel_low, "packages/") {
				sub = rel_low[len("packages/"):]
			} else if strings.has_prefix(rel_low, "core_components/") {
				sub = rel_low[len("core_components/"):]
			} else {
				sub = rel_low[len("plugins/"):]
			}
			if !strings.contains(sub, "/") || (strings.has_suffix(sub, "/assets") && strings.count(sub, "/") == 1) {
				return true
			}
		}
		return false
	}

	low := strings.to_lower(norm, context.temp_allocator)
	if _matches_rel_protected(low) do return true

	_check_against_root :: proc(abs_norm, root: string) -> bool {
		if root == "" do return false
		abs_r := root
		if ar, err := filepath.abs(root, context.temp_allocator); err == nil && ar != "" {
			abs_r = ar
		}
		rn, _ := strings.replace_all(abs_r, "\\", "/", context.temp_allocator)
		rn = strings.trim_right(rn, "/")
		if rn == "" do return false
		if engine.paths_equal(abs_norm, rn) do return true
		abs_low := strings.to_lower(abs_norm, context.temp_allocator)
		rn_low := strings.to_lower(rn, context.temp_allocator)
		if strings.has_prefix(abs_low, rn_low) && len(abs_low) > len(rn_low) && abs_low[len(rn_low)] == '/' {
			rel := abs_low[len(rn_low) + 1:]
			if _matches_rel_protected(rel) do return true
		}
		return false
	}

	if _check_against_root(abs_norm, get_workspace_root()) do return true
	if _check_against_root(abs_norm, engine.active_project_root()) do return true
	if _check_against_root(abs_norm, engine.engine_root(context.temp_allocator)) do return true
	return false
}

fe_is_protected_project_path :: proc(clean_p: string) -> bool {
	if !_fe_path_is_writable(clean_p, allow_leaf_symlink = true) do return true
	if fe_is_structural_root_path(clean_p) do return true
	if !engine.os_is_symlink_or_junction(clean_p) {
		if real_p := engine.os_resolve_real_path(clean_p, context.temp_allocator); real_p != "" && fe_is_structural_root_path(real_p) {
			return true
		}
	}
	return false
}

// Optional editor hook notified when an asset is deleted from disk (purges undo stack + closes inspector).
on_asset_deleted: proc(guid: engine.Asset_GUID, path: string)

// Remaps all loaded scenes (active + additive) when a scene file OR an ancestor folder
// containing open scenes is renamed or moved. `old_abs` MUST be captured BEFORE `os.rename`.
@(private = "file")
_fe_remap_open_scene_paths :: proc(old_abs: string, new_path: string) {
	if old_abs == "" || new_path == "" do return
	sm := engine.ctx_scene_manager()
	if sm == nil do return
	old_trim := strings.trim_right(old_abs, "/")
	new_fwd, _ := strings.replace_all(new_path, "\\", "/", context.temp_allocator)
	new_trim := strings.trim_right(new_fwd, "/")
	limit := min(sm.count, engine.MAX_SCENES)
	for i in 0 ..< limit {
		sc := sm.loaded[i]
		if sc == nil || len(sc.path) == 0 do continue
		sc_abs := engine.os_resolve_lexical_path(strings.trim_space(sc.path), context.temp_allocator)
		if sc_abs == "" do continue
		sc_trim := strings.trim_right(sc_abs, "/")
		if engine.paths_equal(sc_trim, old_trim) {
			delete(sc.path)
			sc.path = strings.clone(new_trim)
		} else if len(sc_trim) > len(old_trim) && sc_trim[len(old_trim)] == '/' {
			prefix_match := false
			when ODIN_OS == .Windows {
				prefix_match = strings.equal_fold(sc_trim[:len(old_trim)], old_trim)
			} else {
				prefix_match = sc_trim[:len(old_trim)] == old_trim
			}
			if prefix_match {
				remapped := strings.concatenate({new_trim, sc_trim[len(old_trim):]}, context.temp_allocator)
				delete(sc.path)
				sc.path = strings.clone(remapped)
			}
		}
	}
}

delete_entry :: proc(path: string) -> bool {
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	_, lerr := os.lstat(clean_p, context.temp_allocator)
	if lerr != nil && !os.exists(clean_p) do return false
	if !_fe_path_is_writable(path, allow_leaf_symlink = true) || !_fe_path_is_writable(clean_p, allow_leaf_symlink = true) || fe_is_protected_project_path(clean_p) do return false

	deleted_guid := _fe_lookup_asset_guid(clean_p)
	sib_path, has_sib := _fe_chimera_sibling_path(clean_p, context.temp_allocator)
	sib_guid: engine.Asset_GUID
	if has_sib {
		if fe_is_protected_project_path(sib_path) {
			has_sib = false
		} else {
			sib_guid = _fe_lookup_asset_guid(sib_path)
		}
	}

	ok: bool
	if engine.os_is_symlink_or_junction(clean_p) {
		// Unlink NTFS junctions / directory symlinks without descending into targets.
		ok = engine.os_remove_dir_link(clean_p)
	} else {
		ok = engine.os_move_to_trash(clean_p)
	}
	if ok {
		if on_asset_deleted != nil {
			on_asset_deleted(deleted_guid, clean_p)
		}
		meta_p := fmt.tprintf("%s.meta", clean_p)
		if os.exists(meta_p) {
			_ = engine.os_move_to_trash(meta_p)
		}
		if has_sib && os.exists(sib_path) {
			if engine.os_move_to_trash(sib_path) {
				if on_asset_deleted != nil {
					on_asset_deleted(sib_guid, sib_path)
				}
				sib_meta := fmt.tprintf("%s.meta", sib_path)
				if os.exists(sib_meta) {
					_ = engine.os_move_to_trash(sib_meta)
				}
			}
		}
		engine.asset_db_request_refresh()
	}
	return ok
}

rename_entry :: proc(old_path: string, new_name: string) -> (string, bool) {
	clean_old, _ := filepath.clean(old_path, context.temp_allocator)
	if !_fe_path_is_writable(old_path, allow_leaf_symlink = true) || !_fe_path_is_writable(clean_old, allow_leaf_symlink = true) {
		return "", false
	}
	if engine.path_has_meta_suffix(clean_old) || fe_is_protected_project_path(clean_old) {
		return "", false
	}
	trimmed := strings.trim_space(new_name)
	if !engine.is_safe_filename_segment(trimmed) || engine.path_has_meta_suffix(trimmed) do return "", false
	if !os.is_dir(clean_old) {
		old_ext := filepath.ext(clean_old)
		new_ext := filepath.ext(trimmed)
		if len(old_ext) > 0 && len(new_ext) == 0 {
			trimmed = fmt.tprintf("%s%s", trimmed, old_ext)
		}
	}
	if !engine.is_safe_filename_segment(trimmed) || engine.path_has_meta_suffix(trimmed) do return "", false
	dir := filepath.dir(clean_old)
	new_full, _ := filepath.join({dir, trimmed}, context.temp_allocator)
	norm_new, _ := strings.replace_all(new_full, "\\", "/", context.temp_allocator)
	if !_fe_path_is_writable(norm_new, allow_leaf_symlink = true) || fe_is_protected_project_path(norm_new) {
		return "", false
	}
	if os.exists(norm_new) && !engine.paths_equal(clean_old, norm_new) {
		return "", false
	}

	// Mirror Chimera V2 `.bodin` <-> `.odin` paired files when preserving extension.
	old_sib, has_sib := _fe_chimera_sibling_path(clean_old, context.temp_allocator)
	new_sib := ""
	if has_sib && strings.equal_fold(filepath.ext(clean_old), filepath.ext(norm_new)) {
		new_sib = _fe_chimera_target_sibling(norm_new, context.temp_allocator)
		if new_sib == "" || fe_is_protected_project_path(old_sib) || fe_is_protected_project_path(new_sib) {
			return "", false
		}
		if os.exists(new_sib) && !engine.paths_equal(old_sib, new_sib) {
			return "", false
		}
	} else {
		has_sib = false
	}

	old_abs := engine.os_resolve_lexical_path(clean_old, context.temp_allocator)
	err := os.rename(clean_old, norm_new)
	if err != nil do return "", false

	old_meta := fmt.tprintf("%s.meta", clean_old)
	new_meta := fmt.tprintf("%s.meta", norm_new)
	moved_meta := false
	if os.exists(old_meta) {
		if os.rename(old_meta, new_meta) != nil {
			_ = os.rename(norm_new, clean_old)
			return "", false
		}
		moved_meta = true
	}
	if has_sib {
		if os.rename(old_sib, new_sib) != nil {
			if moved_meta do _ = os.rename(new_meta, old_meta)
			_ = os.rename(norm_new, clean_old)
			return "", false
		}
		old_sib_meta := fmt.tprintf("%s.meta", old_sib)
		new_sib_meta := fmt.tprintf("%s.meta", new_sib)
		if os.exists(old_sib_meta) {
			if os.rename(old_sib_meta, new_sib_meta) != nil {
				_ = os.rename(new_sib, old_sib)
				if moved_meta do _ = os.rename(new_meta, old_meta)
				_ = os.rename(norm_new, clean_old)
				return "", false
			}
		}
	}
	_fe_remap_open_scene_paths(old_abs, norm_new)
	if !engine.os_is_symlink_or_junction(norm_new) && os.is_dir(norm_new) {
		sync_odin_scripts_in_dir_recursive(norm_new)
	}
	engine.asset_db_request_refresh()
	return strings.clone(norm_new), true
}

sync_odin_scripts_in_dir_recursive :: proc(dir_path: string) {
	if engine.os_is_symlink_or_junction(dir_path) do return
	handle, err := os.open(dir_path)
	if err != nil do return
	defer os.close(handle)
	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return
	defer os.file_info_slice_delete(entries, context.temp_allocator)
	for e in entries {
		if e.type == .Symlink do continue
		child, _ := filepath.join({dir_path, e.name}, context.temp_allocator)
		norm_child, _ := strings.replace_all(child, "\\", "/", context.temp_allocator)
		if engine.os_is_symlink_or_junction(norm_child) do continue
		if e.type == .Directory {
			sync_odin_scripts_in_dir_recursive(norm_child)
		} else if strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".odin") {
			_ = sync_odin_script_package_for_dir(norm_child)
		}
	}
}

// Moves a file or folder to an exact `target_path`, preserving `.meta` and Chimera `.bodin`/`.odin` pairs
// with atomic rollback on sidecar failure, remapping open scenes, and syncing `.odin` package headers.
move_entry_to_path :: proc(src_path: string, target_path: string) -> (string, bool) {
	clean_src, _ := filepath.clean(src_path, context.temp_allocator)
	clean_tgt, _ := filepath.clean(target_path, context.temp_allocator)
	dest_dir := filepath.dir(clean_tgt)
	if !_fe_path_is_writable(src_path, allow_leaf_symlink = true) ||
	   !_fe_path_is_writable(clean_src, allow_leaf_symlink = true) ||
	   !_fe_path_is_writable(dest_dir) ||
	   !_fe_path_is_writable(target_path) ||
	   !_fe_path_is_writable(clean_tgt) {
		return "", false
	}
	if fe_is_protected_project_path(clean_src) || fe_is_protected_project_path(clean_tgt) {
		return "", false
	}
	norm_src, _ := strings.replace_all(clean_src, "\\", "/", context.temp_allocator)
	norm_target, _ := strings.replace_all(clean_tgt, "\\", "/", context.temp_allocator)
	norm_dest, _ := strings.replace_all(dest_dir, "\\", "/", context.temp_allocator)

	if !os.exists(norm_src) || !os.exists(norm_dest) || !os.is_dir(norm_dest) {
		return "", false
	}
	if engine.os_is_symlink_or_junction(norm_dest) {
		return "", false
	}
	if engine.paths_equal(norm_src, norm_dest) || engine.paths_equal(norm_src, norm_target) do return "", false

	is_link := engine.os_is_symlink_or_junction(norm_src)
	is_dir := os.is_dir(norm_src)
	if is_dir && !is_link {
		src_prefix := fmt.tprintf("%s/", strings.trim_right(norm_src, "/"))
		when ODIN_OS == .Windows {
			if strings.has_prefix(strings.to_lower(norm_dest, context.temp_allocator), strings.to_lower(src_prefix, context.temp_allocator)) {
				return "", false // Cannot move a directory into its own subdirectory
			}
		} else {
			if strings.has_prefix(norm_dest, src_prefix) {
				return "", false // Cannot move a directory into its own subdirectory
			}
		}
	}

	if os.exists(norm_target) {
		return "", false // Do not silently overwrite an existing file or folder
	}

	// Mirror Chimera V2 `.bodin` <-> `.odin` paired files across folder moves.
	src_sib, has_sib := _fe_chimera_sibling_path(norm_src, context.temp_allocator)
	dst_sib := ""
	if has_sib {
		dst_sib = _fe_chimera_target_sibling(norm_target, context.temp_allocator)
		if dst_sib == "" || !_fe_path_is_writable(dst_sib) || fe_is_protected_project_path(src_sib) || fe_is_protected_project_path(dst_sib) || os.exists(dst_sib) {
			return "", false
		}
	}

	old_abs := engine.os_resolve_lexical_path(norm_src, context.temp_allocator)
	if os.rename(norm_src, norm_target) != nil {
		return "", false
	}

	old_meta := fmt.tprintf("%s.meta", norm_src)
	new_meta := fmt.tprintf("%s.meta", norm_target)
	moved_meta := false
	if os.exists(old_meta) {
		if os.rename(old_meta, new_meta) != nil {
			_ = os.rename(norm_target, norm_src)
			return "", false
		}
		moved_meta = true
	}

	if !is_link && !is_dir && has_sib {
		if os.rename(src_sib, dst_sib) != nil {
			if moved_meta do _ = os.rename(new_meta, old_meta)
			_ = os.rename(norm_target, norm_src)
			return "", false
		}
		old_sib_meta := fmt.tprintf("%s.meta", src_sib)
		new_sib_meta := fmt.tprintf("%s.meta", dst_sib)
		if os.exists(old_sib_meta) {
			if os.rename(old_sib_meta, new_sib_meta) != nil {
				_ = os.rename(dst_sib, src_sib)
				if moved_meta do _ = os.rename(new_meta, old_meta)
				_ = os.rename(norm_target, norm_src)
				return "", false
			}
		}
	}

	_fe_remap_open_scene_paths(old_abs, norm_target)

	// Never descend through moved symlinks/junctions to rewrite `.odin` package headers outside the project!
	if !is_link {
		if is_dir {
			sync_odin_scripts_in_dir_recursive(norm_target)
		} else {
			_ = sync_odin_script_package_for_dir(norm_target)
			if has_sib do _ = sync_odin_script_package_for_dir(dst_sib)
		}
	}

	engine.asset_db_request_refresh()
	return strings.clone(norm_target), true
}

// Moves a file or folder into `dest_dir`, preserving any `.meta` sidecar file,
// preventing moving a folder into itself/descendant, and syncing `.odin` package headers.
move_entry :: proc(src_path: string, dest_dir: string) -> (string, bool) {
	clean_src, _ := filepath.clean(src_path, context.temp_allocator)
	norm_src, _ := strings.replace_all(clean_src, "\\", "/", context.temp_allocator)
	clean_dest, _ := filepath.clean(dest_dir, context.temp_allocator)
	norm_dest, _ := strings.replace_all(clean_dest, "\\", "/", context.temp_allocator)
	src_parent, _ := filepath.clean(filepath.dir(norm_src), context.temp_allocator)
	norm_parent, _ := strings.replace_all(src_parent, "\\", "/", context.temp_allocator)
	if engine.paths_equal(norm_parent, norm_dest) do return "", false
	base := filepath.base(norm_src)
	if base == "" || base == "." || base == ".." do return "", false
	target_joined, _ := filepath.join({norm_dest, base}, context.temp_allocator)
	norm_target, _ := strings.replace_all(target_joined, "\\", "/", context.temp_allocator)
	return move_entry_to_path(src_path, norm_target)
}

get_unique_copy_path :: proc(src_path: string, dest_dir: string) -> string {
	clean_src, _ := filepath.clean(src_path, context.temp_allocator)
	norm_src, _ := strings.replace_all(clean_src, "\\", "/", context.temp_allocator)
	clean_dest, _ := filepath.clean(dest_dir, context.temp_allocator)
	norm_dest, _ := strings.replace_all(clean_dest, "\\", "/", context.temp_allocator)

	is_dir := os.is_dir(norm_src)
	base := filepath.base(norm_src)
	src_parent := filepath.dir(norm_src)

	same_dir := fe_canonical_path(src_parent, context.temp_allocator) == fe_canonical_path(norm_dest, context.temp_allocator)

	if is_dir {
		target_name := base
		if same_dir {
			target_name = fmt.tprintf("%s_copy", base)
		}
		candidate, _ := filepath.join({norm_dest, target_name}, context.temp_allocator)
		norm_cand, _ := strings.replace_all(candidate, "\\", "/", context.temp_allocator)
		if !os.exists(norm_cand) do return norm_cand

		for i := 2; i < 1000; i += 1 {
			target_name = fmt.tprintf("%s_copy_%d", base, i)
			candidate, _ = filepath.join({norm_dest, target_name}, context.temp_allocator)
			norm_cand, _ = strings.replace_all(candidate, "\\", "/", context.temp_allocator)
			if !os.exists(norm_cand) do return norm_cand
		}
		return ""
	} else {
		stem := filepath.stem(base)
		ext := filepath.ext(base)

		target_name := base
		if same_dir {
			target_name = fmt.tprintf("%s_copy%s", stem, ext)
		}
		candidate, _ := filepath.join({norm_dest, target_name}, context.temp_allocator)
		norm_cand, _ := strings.replace_all(candidate, "\\", "/", context.temp_allocator)
		if !os.exists(norm_cand) do return norm_cand

		for i := 2; i < 1000; i += 1 {
			target_name = fmt.tprintf("%s_copy_%d%s", stem, i, ext)
			candidate, _ = filepath.join({norm_dest, target_name}, context.temp_allocator)
			norm_cand, _ = strings.replace_all(candidate, "\\", "/", context.temp_allocator)
			if !os.exists(norm_cand) do return norm_cand
		}
		return ""
	}
}

copy_dir_recursive :: proc(src_dir: string, dest_dir: string) -> bool {
	return engine.asset_fs_copy_recursive(src_dir, dest_dir, keep_meta_files = false)
}

// Copies a file or directory to an exact `target_path`, mirroring Chimera `.bodin`/`.odin` pairs
// with rollback on sibling copy failure and syncing `.odin` package headers.
copy_entry_to_path :: proc(src_path: string, target_path: string) -> (string, bool) {
	if !os.exists(src_path) || target_path == "" || os.exists(target_path) do return "", false
	dest_dir := filepath.dir(target_path)
	if !os.exists(dest_dir) || !os.is_dir(dest_dir) do return "", false
	if engine.os_is_symlink_or_junction(src_path) || engine.os_is_symlink_or_junction(dest_dir) do return "", false
	if engine.path_has_meta_suffix(src_path) do return "", false
	clean_src, _ := filepath.clean(src_path, context.temp_allocator)
	if _, ok := fe_detect_root_for_path(clean_src); !ok do return "", false
	if fe_is_structural_root_path(clean_src) do return "", false
	if !_fe_path_is_writable(dest_dir) || !_fe_path_is_writable(target_path) do return "", false
	if os.is_dir(src_path) {
		if !copy_dir_recursive(src_path, target_path) {
			if os.exists(target_path) && !engine.os_is_symlink_or_junction(target_path) {
				_ = os.remove_all(target_path)
			}
			return "", false
		}
		sync_odin_scripts_in_dir_recursive(target_path)
		engine.asset_db_request_refresh()
		return strings.clone(target_path), true
	}
	src_sib, has_sib := _fe_chimera_sibling_path(src_path, context.temp_allocator)
	dst_sib := ""
	if has_sib {
		dst_sib = _fe_chimera_target_sibling(target_path, context.temp_allocator)
		if dst_sib == "" || !_fe_path_is_writable(dst_sib) || os.exists(dst_sib) {
			return "", false
		}
	}
	if !_fe_copy_single_file(src_path, target_path) do return "", false
	if has_sib {
		if !_fe_copy_single_file(src_sib, dst_sib) {
			_ = os.remove(target_path)
			return "", false
		}
	}
	engine.asset_db_request_refresh()
	return strings.clone(target_path), true
}

copy_entry :: proc(src_path: string, dest_dir: string) -> (string, bool) {
	if !os.exists(src_path) || !os.exists(dest_dir) || !os.is_dir(dest_dir) do return "", false
	if engine.os_is_symlink_or_junction(src_path) || engine.os_is_symlink_or_junction(dest_dir) do return "", false
	if engine.path_has_meta_suffix(src_path) do return "", false
	clean_src, _ := filepath.clean(src_path, context.temp_allocator)
	if _, ok := fe_detect_root_for_path(clean_src); !ok do return "", false
	if fe_is_structural_root_path(clean_src) do return "", false
	if !_fe_path_is_writable(dest_dir) do return "", false
	target_path := get_unique_copy_path(src_path, dest_dir)
	if target_path == "" || os.exists(target_path) do return "", false
	if !os.is_dir(src_path) {
		if _, has_sib := _fe_chimera_sibling_path(src_path, context.temp_allocator); has_sib {
			dst_sib := _fe_chimera_target_sibling(target_path, context.temp_allocator)
			if dst_sib == "" || !_fe_path_is_writable(dst_sib) || os.exists(dst_sib) {
				base := filepath.base(src_path)
				stem := filepath.stem(base)
				ext := filepath.ext(base)
				clean_dest, _ := filepath.clean(dest_dir, context.temp_allocator)
				norm_dest, _ := strings.replace_all(clean_dest, "\\", "/", context.temp_allocator)
				found_pair := false
				for i := 2; i < 1000; i += 1 {
					cand_j, _ := filepath.join({norm_dest, fmt.tprintf("%s_copy_%d%s", stem, i, ext)}, context.temp_allocator)
					cand_p, _ := strings.replace_all(cand_j, "\\", "/", context.temp_allocator)
					cand_sib := _fe_chimera_target_sibling(cand_p, context.temp_allocator)
					if !os.exists(cand_p) && cand_sib != "" && !os.exists(cand_sib) && _fe_path_is_writable(cand_p) && _fe_path_is_writable(cand_sib) {
						target_path = cand_p
						found_pair = true
						break
					}
				}
				if !found_pair do return "", false
			}
		}
	}
	return copy_entry_to_path(src_path, target_path)
}

// ─────────────────────────────────────────────────────────────
// ─────────────────────────────────────────────────────────────
// LEVEL / SCENE CREATION
// ─────────────────────────────────────────────────────────────

create_level_scene :: proc(dir: string, name: string, template_idx: int = 0) -> (string, bool) {
	_ = template_idx
	if !_fe_path_is_writable(dir) do return "", false
	trimmed := strings.trim_space(name)
	if !engine.is_safe_filename_segment(trimmed) do return "", false
	stem := trimmed
	if strings.has_suffix(strings.to_lower(trimmed, context.temp_allocator), ".scene") {
		stem = trimmed[:len(trimmed) - 6]
	} else {
		trimmed = fmt.tprintf("%s.scene", trimmed)
	}
	if !engine.is_safe_filename_segment(trimmed) do return "", false
	full, _ := filepath.join({dir, trimmed}, context.temp_allocator)
	if !_fe_path_is_writable(full) do return "", false
	if os.exists(full) do return "", false
	if !engine.scene_save_empty_to_file(stem, full) do return "", false
	return strings.clone(full), true
}

// ─────────────────────────────────────────────────────────────
// ODIN SCRIPT CREATION & PACKAGE HEADER SYNC
// ─────────────────────────────────────────────────────────────

// Computes the required Odin `package <name>` declaration for any directory via the shared
// engine resolver (matches existing sibling `.odin` files first, else sanitized folder name).
expected_odin_package_for_dir :: proc(dir: string, exclude_file: string = "") -> string {
	pkg, _ := engine.expected_odin_package_for_dir(dir, exclude_file, context.temp_allocator)
	return pkg
}

// Updates the top-of-file `package <old>` declaration of a `.odin` script when copied or moved to a new folder.
// Uses `engine.extract_odin_package_name` so leading block/line comments, build tags, tabs, and trailing comments are preserved.
sync_odin_script_package_for_dir :: proc(file_path: string) -> bool {
	if !_fe_path_is_writable(file_path) do return false
	if !strings.has_suffix(strings.to_lower(file_path, context.temp_allocator), ".odin") {
		return false
	}
	raw_bytes, err := os.read_entire_file(file_path, context.temp_allocator)
	if err != nil do return false
	content := string(raw_bytes)
	expected_pkg := expected_odin_package_for_dir(filepath.dir(file_path), file_path)
	if len(expected_pkg) == 0 do return false

	old_pkg, _, id_start, id_end, found := engine.extract_odin_package_span(content, context.temp_allocator)
	if !found || old_pkg == expected_pkg || id_start < 0 || id_end > len(content) || id_start > id_end do return false

	updated := ""
	if id_end > id_start {
		updated = strings.concatenate({content[:id_start], expected_pkg, content[id_end:]}, context.temp_allocator)
	} else {
		updated = strings.concatenate({content[:id_start], " ", expected_pkg, content[id_end:]}, context.temp_allocator)
	}
	return engine.os_write_file_atomic(file_path, transmute([]u8)updated)
}

create_odin_script :: proc(dir: string, name: string, template_idx: int = 0) -> (string, bool) {
	_ = template_idx
	trimmed := strings.trim_space(name)
	if !engine.is_safe_filename_segment(trimmed) do return "", false
	stem := trimmed
	if strings.has_suffix(strings.to_lower(stem, context.temp_allocator), ".odin") {
		stem = stem[:len(stem) - 5]
	} else {
		trimmed = fmt.tprintf("%s.odin", trimmed)
	}

	b := strings.builder_make(context.temp_allocator)
	for r, idx in stem {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == '_' || (idx > 0 && r >= '0' && r <= '9') {
			strings.write_rune(&b, r)
		}
	}
	struct_name := strings.to_string(b)
	if len(struct_name) == 0 do struct_name = "NewComponent"

	pkg_name := expected_odin_package_for_dir(dir)
	content := format_new_component_scaffold(pkg_name, struct_name)
	return create_file(dir, trimmed, content)
}

format_new_component_scaffold :: proc(pkg_name, struct_name: string, allocator := context.temp_allocator) -> string {
	seed := fmt.tprintf("%s.%s", pkg_name, struct_name)
	h1 := hash.fnv64a(transmute([]u8)seed)
	h2: u64 = 1099511628211
	for b_ch in transmute([]u8)seed {
		h2 = (h2 ~ u64(b_ch)) * 14695981039346656037
	}
	guid_str := fmt.tprintf(
		"%08x-%04x-4%03x-8%03x-%012x",
		u32(h1 & 0xffffffff),
		u16((h1 >> 32) & 0xffff),
		u16((h1 >> 48) & 0x0fff),
		u16(h2 & 0x0fff),
		u64((h2 >> 16) & 0xffffffffffff),
	)
	return fmt.aprintf(
		"package %s\n\nimport \"haati:engine\"\n\n@" + "(component={{menu=\"Custom/%s\"}})\n@" + "(typ_guid={{guid = \"%s\"}})\n%s :: struct {{\n\tusing base: engine.CompData,\n\t// Tip: Use engine.Ref_Local to reference a Scene Node,\n\t// or f32, int, bool, [3]f32 for tunable Inspector variables.\n}}\n\nreset_%s :: proc(c: ^%s) {{\n\t_ = c\n}}\n",
		pkg_name,
		struct_name,
		guid_str,
		struct_name,
		struct_name,
		struct_name,
		allocator = allocator,
	)
}
