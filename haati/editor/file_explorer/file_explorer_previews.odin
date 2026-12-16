package file_explorer

// File Explorer: async GPU/text asset preview cache & right-side metadata inspector pane.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import im "haati:external/odin-imgui"
import gfx "haati:engine/gfx"
import wnd "haati:editor/window"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import engine "haati:engine"
import editor_visuals "haati:editor/editor_visuals"
import hooks "haati:editor/plugin_hooks"
import mat_studio "haati:editor/material_studio"
import widgets "haati:editor/widgets"

MAX_PREVIEW_LOADS_PER_FRAME :: 2
@(private = "package") _previews_loaded_this_frame: int = 0
Asset_Preview_Kind :: enum {
	None = 0,
	Folder,
	Texture,
	Mesh_3D,
	Material,
	Audio,
	Scene,
	Code,
	Blueprint,
}

Asset_Preview_Entry :: struct {
	loaded:             bool,
	kind:               Asset_Preview_Kind,
	// Folder preview
	folder_child_count: int,
	// Texture preview
	tex_valid:          bool,
	tex_guid:           engine.Asset_GUID,
	img_w:              int,
	img_h:              int,
	// Material (.mat) preview
	mat_color:          [4]f32,
	mat_shader:         string,
	mat_tex_name:       string,
	mat_has_tex:        bool,
	mat_guid:           engine.Asset_GUID,
	mat_tex_guid:       engine.Asset_GUID,
	// Audio (.wav / .ogg / .mp3 / .flac) real async-probed waveform & duration
	audio_waveform:     [32]f32,
	audio_duration_sec: f32,
	audio_sample_rate:  int,
	audio_channels:     int,
	audio_probing:      bool,
	audio_probed:       bool,
	// Scene (.scene) preview
	scene_obj_count:    int,
	// Code / Script (.odin / .json / .glsl) preview
	code_lines:         [dynamic]string,
	// Blueprint (.bodin / .mhgraph) preview
	bp_node_count:      int,
	bp_var_count:       int,
	// Faker CSG (.fmesh) cached binary header preview
	fmesh_arch_valid:   bool,
	fmesh_arch:         hooks.Fmesh_Header_Info,
}

@(private = "package") _preview_cache: map[string]Asset_Preview_Entry

@(private = "file")
_Preview_Probe_Result :: struct {
	path:               string,
	kind:               Asset_Preview_Kind,
	audio_info:         hooks.Audio_Probe_Info,
	folder_child_count: int,
	scene_obj_count:    int,
	bp_node_count:      int,
	bp_var_count:       int,
	code_lines:         [dynamic]string,
	fmesh_arch_valid:   bool,
	fmesh_arch:         hooks.Fmesh_Header_Info,
}

@(private = "file") _preview_probe_mu: sync.Mutex
@(private = "file") _preview_probe_done: [dynamic]_Preview_Probe_Result
@(private = "file") _preview_probes_inflight: i32

@(private = "file")
_Preview_Probe_Job :: struct {
	path: string,
	kind: Asset_Preview_Kind,
}

@(private = "file")
_preview_probe_worker :: proc(data: rawptr) {
	job := cast(^_Preview_Probe_Job)data
	if job == nil do return
	defer {
		delete(job.path, runtime.default_allocator())
		free(job, runtime.default_allocator())
		sync.atomic_sub(&_preview_probes_inflight, 1)
		free_all(context.temp_allocator)
	}
	res := _Preview_Probe_Result{
		path = strings.clone(job.path, runtime.default_allocator()),
		kind = job.kind,
	}
	#partial switch job.kind {
	case .Audio:
		if hooks.audio.probe_audio_file != nil {
			res.audio_info = hooks.audio.probe_audio_file(job.path)
		}
	case .Folder:
		if h, err := os.open(job.path); err == nil {
			defer os.close(h)
			if subs, rerr := os.read_dir(h, -1, context.temp_allocator); rerr == nil {
				defer os.file_info_slice_delete(subs, context.temp_allocator)
				count := 0
				for s in subs {
					if !strings.has_prefix(s.name, ".") && !engine.path_has_meta_suffix(s.name) {
						count += 1
					}
				}
				res.folder_child_count = count
			}
		}
	case .Mesh_3D:
		if hooks.cad.read_faker_binary_header != nil {
			if arch, aok := hooks.cad.read_faker_binary_header(job.path); aok {
				res.fmesh_arch_valid = true
				res.fmesh_arch       = arch
			}
		}
	case .Scene:
		if data, rok := _read_file_head(job.path, 4096, context.temp_allocator); rok {
			count := 0
			if summary, sok := engine.scene_extract_summary(data, context.temp_allocator); sok {
				if idx := strings.index(summary, "transforms="); idx >= 0 {
					rest := summary[idx + len("transforms="):]
					end := 0
					for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
						end += 1
					}
					if end > 0 {
						if parsed, pok := strconv.parse_int(rest[:end]); pok {
							count = parsed
						}
					}
				}
			}
			res.scene_obj_count = max(1, count)
		}
	case .Blueprint:
		if data, rok := _read_file_head(job.path, 512 * 1024, context.temp_allocator); rok {
			if engine.vg_is_bodin_sidecar_bytes(data) {
				tmp_g: engine.Visual_Graph
				defer engine.vg_destroy_graph(&tmp_g)
				if _, _, _, pok := engine.vg_parse_bodin_v3(&tmp_g, data); pok {
					res.bp_node_count = len(tmp_g.nodes)
					res.bp_var_count  = len(tmp_g.variables)
				}
			}
		}
	case .Code:
		if data, rok := _read_file_head(job.path, 64 * 1024, context.temp_allocator); rok {
			def := runtime.default_allocator()
			lines := strings.split_lines(string(data), context.temp_allocator)
			res.code_lines = make([dynamic]string, 0, 14, def)
			for line in lines {
				trimmed := strings.trim_space(line)
				if len(trimmed) == 0 do continue
				if len(trimmed) > 46 {
					trimmed = widgets.utf8_safe_prefix(trimmed, 46)
				}
				append(&res.code_lines, strings.clone(trimmed, def))
				if len(res.code_lines) >= 14 do break
			}
		}
	}

	sync.mutex_lock(&_preview_probe_mu)
	defer sync.mutex_unlock(&_preview_probe_mu)
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	append(&_preview_probe_done, res)
}

@(private = "file")
_enqueue_preview_probe :: proc(path: string, kind: Asset_Preview_Kind) {
	if len(path) == 0 do return
	if kind == .Audio && hooks.audio.probe_audio_file == nil do return
	if kind == .Mesh_3D && hooks.cad.read_faker_binary_header == nil do return
	job := new(_Preview_Probe_Job, runtime.default_allocator())
	job.path = strings.clone(path, runtime.default_allocator())
	job.kind = kind
	sync.atomic_add(&_preview_probes_inflight, 1)
	engine.job_dispatch(_preview_probe_worker, job)
}

@(private = "package")
_preview_probes_have_work :: proc() -> bool {
	if sync.atomic_load(&_preview_probes_inflight) > 0 do return true
	sync.mutex_lock(&_preview_probe_mu)
	n := len(_preview_probe_done)
	sync.mutex_unlock(&_preview_probe_mu)
	return n > 0
}

@(private = "package")
_drain_preview_probe_results :: proc() {
	sync.mutex_lock(&_preview_probe_mu)
	defer sync.mutex_unlock(&_preview_probe_mu)
	if len(_preview_probe_done) == 0 do return
	def := runtime.default_allocator()
	for &res in _preview_probe_done {
		if entry, ok := &_preview_cache[res.path]; ok && entry.kind == res.kind {
			#partial switch res.kind {
			case .Audio:
				entry.audio_probing = false
				entry.audio_probed  = true
				if res.audio_info.ok {
					entry.audio_duration_sec = res.audio_info.duration_sec
					entry.audio_sample_rate  = res.audio_info.sample_rate
					entry.audio_channels     = res.audio_info.channels
					entry.audio_waveform     = res.audio_info.waveform
				}
			case .Folder:
				entry.folder_child_count = res.folder_child_count
			case .Mesh_3D:
				entry.fmesh_arch_valid = res.fmesh_arch_valid
				entry.fmesh_arch       = res.fmesh_arch
			case .Scene:
				entry.scene_obj_count = res.scene_obj_count
			case .Blueprint:
				entry.bp_node_count = res.bp_node_count
				entry.bp_var_count  = res.bp_var_count
			case .Code:
				for line in entry.code_lines do delete(line, def)
				if entry.code_lines != nil do delete(entry.code_lines)
				entry.code_lines = res.code_lines
				res.code_lines = nil
			}
		}
		for line in res.code_lines do delete(line, def)
		if res.code_lines != nil do delete(res.code_lines)
		delete(res.path, def)
	}
	clear(&_preview_probe_done)
}

@(private = "file")
_format_audio_duration :: proc(sec: f32) -> string {
	if sec <= 0 do return "0.0s"
	if sec < 60.0 do return fmt.tprintf("%.1fs", sec)
	total := int(sec + 0.5)
	mins := total / 60
	rem  := total % 60
	return fmt.tprintf("%d:%02d", mins, rem)
}

@(private)
_clear_preview_cache :: proc() {
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	for k, &entry in _preview_cache {
		if len(entry.mat_shader) > 0 {
			delete(entry.mat_shader)
		}
		if len(entry.mat_tex_name) > 0 {
			delete(entry.mat_tex_name)
		}
		for line in entry.code_lines {
			delete(line)
		}
		if entry.code_lines != nil {
			delete(entry.code_lines)
		}
		delete(k)
	}
	clear(&_preview_cache)
	sync.mutex_lock(&_preview_probe_mu)
	def := runtime.default_allocator()
	for &res in _preview_probe_done {
		for line in res.code_lines do delete(line, def)
		if res.code_lines != nil do delete(res.code_lines)
		delete(res.path, def)
	}
	clear(&_preview_probe_done)
	sync.mutex_unlock(&_preview_probe_mu)
}
@(private = "file")
_read_file_head :: proc(path: string, max_bytes: int, alloc := context.temp_allocator) -> ([]u8, bool) {
	if max_bytes <= 0 do return nil, false
	f, err := os.open(path)
	if err != nil do return nil, false
	defer os.close(f)
	buf := make([]u8, max_bytes, alloc)
	n, rerr := os.read(f, buf)
	if rerr != nil && n <= 0 do return nil, false
	return buf[:n], true
}

@(private = "file")
_get_or_build_asset_preview :: proc(item: File_Item, force_load: bool = false) -> ^Asset_Preview_Entry {
	if existing, ok := &_preview_cache[item.path]; ok {
		return existing
	}
	if !force_load && _previews_loaded_this_frame >= MAX_PREVIEW_LOADS_PER_FRAME {
		return nil
	}
	_previews_loaded_this_frame += 1

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	entry: Asset_Preview_Entry
	entry.loaded = true
	ext := item.extension

	if item.is_dir {
		entry.kind = .Folder
		_enqueue_preview_probe(item.path, .Folder)
	} else if ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".bmp" || ext == ".tga" {
		entry.kind = .Texture
		// Use engine GPU texture cache via AssetDB (never blocking stbi.load on UI thread).
		if guid, ok := engine.asset_db_get_guid(item.path); ok {
			if tex, tok := engine.texture_load(engine.Asset_GUID(guid)); tok && tex != nil && tex.gfx != nil && tex.gfx.gpu != nil {
				entry.tex_guid  = engine.Asset_GUID(guid)
				entry.tex_valid = true
				entry.img_w = int(tex.gfx.width)
				entry.img_h = int(tex.gfx.height)
			}
		}
	} else if ext == ".glb" || ext == ".gltf" || ext == ".obj" || ext == ".fmesh" || ext == ".fbx" || ext == ".dae" {
		entry.kind = .Mesh_3D
		if ext == ".fmesh" {
			_enqueue_preview_probe(item.path, .Mesh_3D)
		}
	} else if ext == ".mat" {
		entry.kind = .Material
		entry.mat_color = {0.78, 0.48, 0.22, 1.0}
		if m_id, m_ok := _lookup_asset_guid_any_path(item.path); m_ok {
			entry.mat_guid = engine.Asset_GUID(m_id)
			if mat_obj, l_ok := engine.material_load(entry.mat_guid); l_ok && mat_obj != nil {
				entry.mat_color    = mat_obj.color
				entry.mat_shader   = strings.clone("Lit" if mat_obj.shader == .Lit else "Unlit")
				entry.mat_tex_guid = mat_obj.texture
				if !engine.asset_guid_is_empty(mat_obj.texture) {
					if tp, pok := engine.asset_db_get_path(uuid.Identifier(mat_obj.texture)); pok && len(tp) > 0 {
						entry.mat_tex_name = strings.clone(filepath.base(tp))
					} else {
						entry.mat_tex_name = strings.clone("Texture")
					}
					if tex, tok := engine.texture_load(mat_obj.texture); tok && tex != nil && tex.gfx != nil && tex.gfx.gpu != nil {
						entry.mat_has_tex = true
					}
				}
			}
		}
	} else if ext == ".wav" || ext == ".ogg" || ext == ".mp3" || ext == ".flac" {
		entry.kind = .Audio
		// Probe REAL audio duration, sample rate, channels, and 32-bar peak envelope on a
		// background worker thread (never guess duration from compressed file size!).
		entry.audio_probing = true
		entry.audio_probed  = false
		for i in 0 ..< 32 do entry.audio_waveform[i] = 0.10
		_enqueue_preview_probe(item.path, .Audio)
	} else if ext == ".scene" {
		entry.kind = .Scene
		_enqueue_preview_probe(item.path, .Scene)
	} else if ext == ".bodin" {
		entry.kind = .Blueprint
		_enqueue_preview_probe(item.path, .Blueprint)
	} else if ext == ".odin" || ext == ".json" || ext == ".glsl" || ext == ".vert" || ext == ".frag" || ext == ".md" || ext == ".txt" {
		entry.kind = .Code
		_enqueue_preview_probe(item.path, .Code)
	}

	key := strings.clone(item.path)
	_preview_cache[key] = entry
	return &_preview_cache[key]
}

@(private = "file")
_draw_gpu_thumb_fit :: proc(dl: ^im.DrawList, tex_id: rawptr, p_min, p_max: im.Vec2) {
	pad: f32 = (p_max.x - p_min.x) < 68.0 ? 2.5 : 5.0
	im.DrawList_AddImageRounded(
		dl,
		im.TextureRef{_TexID = im.TextureID(uintptr(tex_id))},
		{p_min.x + pad, p_min.y + pad},
		{p_max.x - pad, p_max.y - pad},
		{0, 0}, {1, 1},
		im.ColorConvertFloat4ToU32({1, 1, 1, 1}),
		3.0,
	)
}

@(private = "file")
_draw_preview_badge :: proc(dl: ^im.DrawList, p_max: im.Vec2, label: string, col: im.Vec4) {
	if len(label) == 0 do return
	cstr := strings.clone_to_cstring(label, context.temp_allocator)
	ts := im.CalcTextSize(cstr)
	pad_x: f32 = 4.5
	pad_y: f32 = 2.0
	b_max := im.Vec2{p_max.x - 4.0, p_max.y - 4.0}
	b_min := im.Vec2{b_max.x - ts.x - pad_x * 2.0, b_max.y - ts.y - pad_y * 2.0}
	im.DrawList_AddRectFilled(dl, b_min, b_max, im.ColorConvertFloat4ToU32({0.05, 0.06, 0.09, 0.88}), 3.5)
	im.DrawList_AddRect(dl, b_min, b_max, im.ColorConvertFloat4ToU32({col.x, col.y, col.z, 0.55}), 3.5, 1.0)
	im.DrawList_AddText(dl, {b_min.x + pad_x, b_min.y + pad_y}, im.ColorConvertFloat4ToU32({0.92, 0.95, 1.0, 0.95}), cstr)
}

@(private = "package")
_draw_card_live_preview :: proc(
	dl: ^im.DrawList,
	item: File_Item,
	p_min, p_max: im.Vec2,
	icon_col: im.Vec4,
	is_hovered: bool,
	is_selected: bool,
) {
	w := p_max.x - p_min.x
	h := p_max.y - p_min.y
	if w < 16.0 || h < 16.0 do return

	_drain_preview_probe_results()
	entry := _get_or_build_asset_preview(item, false)
	im.PushClipRect(p_min, p_max, true)
	defer im.PopClipRect()

	// Clean Antigravity thumbnail well backdrop (adapts seamlessly to dark & light studio themes)
	p := thm.palette()
	well_top := p.is_light ? p.bg_canvas : p.bg_recessed
	well_bot := p.is_light ? thm.lerp_col(p.bg_canvas, p.border_subtle, 0.35) : p.bg_canvas
	if is_selected {
		well_top = thm.lerp_col(well_top, p.accent, 0.10)
		well_bot = thm.lerp_col(well_bot, p.accent, 0.06)
	} else if is_hovered {
		well_top = thm.lerp_col(well_top, p.bg_hover, 0.45)
	}
	top_bg := im.GetColorU32ImVec4(well_top)
	bot_bg := im.GetColorU32ImVec4(well_bot)
	im.DrawList_AddRectFilledMultiColor(dl, p_min, p_max, top_bg, top_bg, bot_bg, bot_bg)

	cx := (p_min.x + p_max.x) * 0.5
	cy := (p_min.y + p_max.y) * 0.5
	rad := min(w, h) * 0.40

	kind := Asset_Preview_Kind.None
	if entry != nil {
		kind = entry.kind
	}

	#partial switch kind {
	case .Folder:
		// Unreal Engine 5 style layered 3D folder graphic with custom color & document sheet peek
		fw := min(w * 0.64, h * 0.78)
		fh := fw * 0.72
		rnd := clamp(fw * 0.08, 2.5, 8.0)
		tab_rnd := clamp(rnd * 0.8, 2.0, 6.0)
		fx0 := cx - fw * 0.5
		fy0 := cy - fh * 0.44
		fx1 := cx + fw * 0.5
		fy1 := cy + fh * 0.52

		dark_col := im.ColorConvertFloat4ToU32({icon_col.x * 0.58, icon_col.y * 0.58, icon_col.z * 0.58, 1.0})
		main_col := im.ColorConvertFloat4ToU32({icon_col.x, icon_col.y, icon_col.z, 1.0})
		rim_col  := im.ColorConvertFloat4ToU32({min(1.0, icon_col.x * 1.25), min(1.0, icon_col.y * 1.25), min(1.0, icon_col.z * 1.25), 0.95})

		// Soft drop shadow
		im.DrawList_AddRectFilled(dl, {fx0 + 2, fy0 + 5}, {fx1 + 3, fy1 + 3}, im.ColorConvertFloat4ToU32({0, 0, 0, 0.42}), rnd)
		// Folder back tab + back plate
		im.DrawList_AddRectFilled(dl, {fx0, fy0 - fh * 0.14}, {fx0 + fw * 0.44, fy0 + 6}, dark_col, tab_rnd)
		im.DrawList_AddRectFilled(dl, {fx0, fy0}, {fx1, fy1}, dark_col, rnd)
		// White inner asset paper sheet peeking out if folder has items
		if entry.folder_child_count > 0 {
			im.DrawList_AddRectFilled(dl, {fx0 + fw * 0.12, fy0 + fh * 0.06}, {fx1 - fw * 0.10, fy0 + fh * 0.45}, im.ColorConvertFloat4ToU32({0.92, 0.95, 1.0, 0.88}), clamp(rnd * 0.5, 1.5, 4.0))
		}
		// Front beveled folder flap
		flap_top := fy0 + fh * 0.22
		im.DrawList_AddRectFilled(dl, {fx0, flap_top}, {fx1, fy1}, main_col, rnd)
		im.DrawList_AddLine(dl, {fx0 + 3, flap_top + 1}, {fx1 - 3, flap_top + 1}, rim_col, 1.5)
		if w >= 120.0 {
			item_lbl := "item" if entry.folder_child_count == 1 else "items"
			_draw_preview_badge(dl, p_max, fmt.tprintf("%d %s", entry.folder_child_count, item_lbl), icon_col)
		} else if w >= 82.0 {
			_draw_preview_badge(dl, p_max, fmt.tprintf("%d", entry.folder_child_count), icon_col)
		}

	case .Texture:
		if entry.tex_valid {
			// Alpha checkerboard backdrop
			chk_size: f32 = 8.0
			c_light := im.ColorConvertFloat4ToU32({0.20, 0.22, 0.26, 1.0})
			c_dark  := im.ColorConvertFloat4ToU32({0.13, 0.14, 0.18, 1.0})
			pad: f32 = w < 68.0 ? 2.5 : 5.0
			avail_tw := max(8.0, w - pad * 2.0)
			avail_th := max(8.0, h - pad * 2.0)
			aspect := f32(entry.img_w) / f32(max(1, entry.img_h))
			draw_w := avail_tw
			draw_h := avail_tw / max(0.05, aspect)
			if draw_h > avail_th {
				draw_h = avail_th
				draw_w = avail_th * aspect
			}
			ix0 := cx - draw_w * 0.5
			iy0 := cy - draw_h * 0.5
			ix1 := cx + draw_w * 0.5
			iy1 := cy + draw_h * 0.5
			cols_chk := int(draw_w / chk_size) + 1
			rows_chk := int(draw_h / chk_size) + 1
			for ry in 0 ..< rows_chk {
				for rx in 0 ..< cols_chk {
					x0 := ix0 + f32(rx) * chk_size
					y0 := iy0 + f32(ry) * chk_size
					x1 := min(ix1, x0 + chk_size)
					y1 := min(iy1, y0 + chk_size)
					if x1 > x0 && y1 > y0 {
						col_c := c_light if (rx + ry) % 2 == 0 else c_dark
						im.DrawList_AddRectFilled(dl, {x0, y0}, {x1, y1}, col_c)
					}
				}
			}
			if !engine.asset_guid_is_empty(entry.tex_guid) {
				if tex, tok := engine.texture_load(entry.tex_guid); tok && tex != nil && tex.gfx != nil && tex.gfx.gpu != nil {
					live_tid := im.TextureID(uintptr(gfx.texture_imgui_id(tex.gfx)))
					im.DrawList_AddImageRounded(dl, im.TextureRef{_TexID = live_tid}, {ix0, iy0}, {ix1, iy1}, {0, 0}, {1, 1}, im.ColorConvertFloat4ToU32({1, 1, 1, 1}), 3.0)
				}
			}
			im.DrawList_AddRect(dl, {ix0, iy0}, {ix1, iy1}, im.ColorConvertFloat4ToU32({1, 1, 1, 0.18}), 3.0, 1.0)
			if w >= 84.0 && entry.img_w > 0 {
				_draw_preview_badge(dl, p_max, fmt.tprintf("%dx%d", entry.img_w, entry.img_h), icon_col)
			}
		}

	case .Mesh_3D:
		// Real GPU thumbnail from thumbnails.odin when available; clean stylized mesh card otherwise.
		if fe_thumbnail_get != nil {
			if tid, ok := fe_thumbnail_get(item.path); ok && tid != nil {
				_draw_gpu_thumb_fit(dl, tid, p_min, p_max)
				if w >= 84.0 && entry.fmesh_arch_valid {
					_draw_preview_badge(dl, p_max, fmt.tprintf("%d hulls", entry.fmesh_arch.hull_count), icon_col)
				}
				break
			}
		}
		im.DrawList_AddCircleFilled(dl, {cx, cy}, rad * 0.78, im.ColorConvertFloat4ToU32({icon_col.x, icon_col.y, icon_col.z, 0.14}), 24)
		icon_u32 := im.ColorConvertFloat4ToU32(icon_col)
		font := im.GetFont()
		icon_font_size := max(18.0, min(w, h) * 0.46)
		icon_str := strings.clone_to_cstring(item.icon_code, context.temp_allocator)
		icon_size := im.Font_CalcTextSizeA(font, icon_font_size, 999999.0, 0.0, icon_str)
		im.DrawList_AddTextImFontPtr(dl, font, icon_font_size, {cx - icon_size.x * 0.5, cy - icon_size.y * 0.5}, icon_u32, icon_str)
		if w >= 84.0 && entry.fmesh_arch_valid {
			_draw_preview_badge(dl, p_max, fmt.tprintf("%d hulls", entry.fmesh_arch.hull_count), icon_col)
		}

	case .Material:
		if fe_thumbnail_get != nil {
			if tid, ok := fe_thumbnail_get(item.path); ok && tid != nil {
				_draw_gpu_thumb_fit(dl, tid, p_min, p_max)
				if w >= 84.0 {
					badge_txt := entry.mat_shader if len(entry.mat_shader) > 0 else "MAT"
					_draw_preview_badge(dl, p_max, badge_txt, icon_col)
				}
				break
			}
		}
		// Material swatch fallback while GPU thumbnail renders asynchronously
		mc := entry.mat_color
		live_shader := entry.mat_shader
		if !engine.asset_guid_is_empty(entry.mat_guid) {
			if mat_obj, l_ok := engine.material_load(entry.mat_guid); l_ok && mat_obj != nil {
				mc = mat_obj.color
				live_shader = "Lit" if mat_obj.shader == .Lit else "Unlit"
			}
		}
		s_rad := min(w, h) * 0.34
		im.DrawList_AddCircleFilled(dl, {cx + 2, cy + 4}, s_rad, im.ColorConvertFloat4ToU32({0, 0, 0, 0.50}), 28)
		im.DrawList_AddCircleFilled(dl, {cx, cy}, s_rad, im.ColorConvertFloat4ToU32({clamp(mc.x, 0, 1), clamp(mc.y, 0, 1), clamp(mc.z, 0, 1), 1.0}), 28)
		im.DrawList_AddCircleFilled(dl, {cx - s_rad * 0.32, cy - s_rad * 0.32}, max(2.5, s_rad * 0.18), im.ColorConvertFloat4ToU32({1, 1, 1, 0.65}), 16)
		im.DrawList_AddCircle(dl, {cx, cy}, s_rad, im.ColorConvertFloat4ToU32({1, 1, 1, 0.22}), 28, 1.2)
		if w >= 84.0 {
			badge_txt := live_shader if len(live_shader) > 0 else "MAT"
			_draw_preview_badge(dl, p_max, badge_txt, icon_col)
		}

	case .Audio:
		// Studio 32-Bar Audio Waveform Visualizer
		pad_x: f32 = w < 68.0 ? 4.0 : 7.0
		avail_aw := max(16.0, w - pad_x * 2.0)
		max_amp_h := h * 0.38
		// Center zero-crossing reference line
		im.DrawList_AddLine(dl, {p_min.x + pad_x, cy}, {p_max.x - pad_x, cy}, im.ColorConvertFloat4ToU32({icon_col.x, icon_col.y, icon_col.z, 0.28}), 1.0)
		bar_step := avail_aw / 32.0
		bar_w := clamp(bar_step * 0.66, 1.2, 5.5)
		for bi in 0 ..< 32 {
			amp := clamp(entry.audio_waveform[bi], 0.06, 1.0)
			bh := max(2.0, amp * max_amp_h)
			bx := p_min.x + pad_x + f32(bi) * bar_step + (bar_step - bar_w) * 0.5
			bcol := im.ColorConvertFloat4ToU32({
				clamp(icon_col.x * (0.65 + amp * 0.45), 0.1, 1.0),
				clamp(icon_col.y * (0.65 + amp * 0.45), 0.1, 1.0),
				clamp(icon_col.z * (0.65 + amp * 0.45), 0.1, 1.0),
				0.92,
			})
			im.DrawList_AddRectFilled(dl, {bx, cy - bh}, {bx + bar_w, cy + bh}, bcol, 1.2)
		}
		if w >= 84.0 {
			if entry.audio_probed && entry.audio_duration_sec > 0 {
				_draw_preview_badge(dl, p_max, _format_audio_duration(entry.audio_duration_sec), icon_col)
			} else if entry.audio_probing {
				_draw_preview_badge(dl, p_max, "...", icon_col)
			}
		}

	case .Scene:
		if fe_thumbnail_get != nil {
			if tid, ok := fe_thumbnail_get(item.path); ok && tid != nil {
				_draw_gpu_thumb_fit(dl, tid, p_min, p_max)
				if w >= 84.0 {
					_draw_preview_badge(dl, p_max, fmt.tprintf("%d objs", entry.scene_obj_count), icon_col)
				}
				break
			}
		}
		// 3D Isometric Level Viewport Diorama Preview
		horizon_y := p_min.y + h * 0.44
		im.DrawList_AddRectFilledMultiColor(
			dl,
			p_min,
			{p_max.x, horizon_y},
			im.ColorConvertFloat4ToU32({0.14, 0.10, 0.24, 1.0}),
			im.ColorConvertFloat4ToU32({0.18, 0.12, 0.30, 1.0}),
			im.ColorConvertFloat4ToU32({0.28, 0.18, 0.42, 1.0}),
			im.ColorConvertFloat4ToU32({0.28, 0.18, 0.42, 1.0}),
		)
		// Sun disc
		im.DrawList_AddCircleFilled(dl, {p_max.x - w * 0.24, p_min.y + h * 0.22}, min(w, h) * 0.09, im.ColorConvertFloat4ToU32({1.0, 0.82, 0.45, 0.85}), 16)
		// Perspective floor grid lines
		grid_c := im.ColorConvertFloat4ToU32({0.65, 0.40, 0.95, 0.32})
		for gi in -3 ..= 3 {
			gx_top := cx + f32(gi) * (w * 0.06)
			gx_bot := cx + f32(gi) * (w * 0.22)
			im.DrawList_AddLine(dl, {gx_top, horizon_y}, {gx_bot, p_max.y}, grid_c, 1.0)
		}
		im.DrawList_AddLine(dl, {p_min.x, horizon_y}, {p_max.x, horizon_y}, im.ColorConvertFloat4ToU32({0.80, 0.50, 1.0, 0.55}), 1.2)
		// 3D level block silhouettes
		im.DrawList_AddRectFilled(dl, {cx - w * 0.26, horizon_y - h * 0.12}, {cx - w * 0.06, horizon_y + h * 0.16}, im.ColorConvertFloat4ToU32({0.55, 0.35, 0.80, 0.90}), 2.0)
		im.DrawList_AddRectFilled(dl, {cx + w * 0.02, horizon_y - h * 0.22}, {cx + w * 0.24, horizon_y + h * 0.12}, im.ColorConvertFloat4ToU32({0.75, 0.48, 0.98, 0.95}), 2.0)
		if w >= 84.0 {
			_draw_preview_badge(dl, p_max, fmt.tprintf("%d objs", entry.scene_obj_count), icon_col)
		}

	case .Code:
		// Mini Code Editor Preview with Gutter & Syntax Colored Bars/Text
		gutter_w: f32 = clamp(w * 0.08, 10.0, 18.0)
		im.DrawList_AddRectFilled(dl, p_min, {p_min.x + gutter_w, p_max.y}, im.ColorConvertFloat4ToU32({0.05, 0.06, 0.08, 0.95}))
		show_real_text := w >= 152.0
		mini_px := clamp(w * 0.055, 9.5, 11.5)
		row_step := (mini_px + 2.5) if show_real_text else clamp(h * 0.095, 7.5, 11.0)
		max_lines := min(len(entry.code_lines), max(3, int((h - 8.0) / row_step)))
		font := im.GetFont()
		for li in 0 ..< max_lines {
			ly := p_min.y + 5.0 + f32(li) * row_step
			if ly + 4.0 > p_max.y do break
			line_str := entry.code_lines[li]
			// Gutter line dot
			dot_y0 := ly + (row_step * 0.32 if show_real_text else 2.5)
			im.DrawList_AddRectFilled(dl, {p_min.x + gutter_w * 0.30, dot_y0}, {p_min.x + gutter_w * 0.70, dot_y0 + 2.5}, im.ColorConvertFloat4ToU32({0.35, 0.42, 0.52, 0.6}))
			// Syntax color heuristic
			line_col := im.Vec4{0.78, 0.84, 0.92, 0.90}
			if strings.has_prefix(line_str, "//") || strings.has_prefix(line_str, "#") {
				line_col = {0.42, 0.72, 0.45, 0.85}
			} else if strings.has_prefix(line_str, "package ") || strings.has_prefix(line_str, "import ") {
				line_col = {0.95, 0.62, 0.32, 0.95}
			} else if strings.contains(line_str, ":: proc") || strings.contains(line_str, ":: struct") {
				line_col = {0.38, 0.78, 1.0, 0.95}
			}
			if show_real_text {
				line_cstr := strings.clone_to_cstring(line_str, context.temp_allocator)
				im.DrawList_AddTextImFontPtr(dl, font, mini_px, {p_min.x + gutter_w + 5.0, ly}, im.ColorConvertFloat4ToU32(line_col), line_cstr)
			} else {
				bar_h := clamp(row_step * 0.46, 3.0, 5.0)
				bar_w := clamp(f32(len(line_str)) * 2.2, 10.0, w - gutter_w - 10.0)
				im.DrawList_AddRectFilled(dl, {p_min.x + gutter_w + 5.0, ly + 1.5}, {p_min.x + gutter_w + 5.0 + bar_w, ly + 1.5 + bar_h}, im.ColorConvertFloat4ToU32(line_col), 2.0)
			}
		}

	case .Blueprint:
		// Stylized Blueprint Node-Graph Thumbnail (navy blueprint plate + cyan grid + connected nodes)
		bp_top := im.ColorConvertFloat4ToU32({0.06, 0.12, 0.20, 0.96})
		bp_bot := im.ColorConvertFloat4ToU32({0.04, 0.08, 0.14, 0.98})
		im.DrawList_AddRectFilledMultiColor(dl, p_min, p_max, bp_top, bp_top, bp_bot, bp_bot)

		grid_col := im.ColorConvertFloat4ToU32({0.18, 0.72, 0.92, 0.12})
		step := clamp(min(w, h) * 0.18, 10.0, 18.0)
		for gx := p_min.x + step; gx < p_max.x; gx += step {
			im.DrawList_AddLine(dl, {gx, p_min.y}, {gx, p_max.y}, grid_col, 1.0)
		}
		for gy := p_min.y + step; gy < p_max.y; gy += step {
			im.DrawList_AddLine(dl, {p_min.x, gy}, {p_max.x, gy}, grid_col, 1.0)
		}

		nw := max(16.0, w * 0.34)
		nh := max(12.0, h * 0.24)
		hdr_h := max(4.0, nh * 0.35)
		nrnd := clamp(w * 0.03, 2.0, 4.0)
		node_bg := im.ColorConvertFloat4ToU32({0.11, 0.15, 0.22, 0.96})
		node_bd := im.ColorConvertFloat4ToU32({0.28, 0.55, 0.72, 0.55})

		n1_min := im.Vec2{p_min.x + w * 0.08, p_min.y + h * 0.15}
		n1_max := im.Vec2{n1_min.x + nw, n1_min.y + nh}
		n2_min := im.Vec2{p_min.x + w * 0.35, p_min.y + h * 0.46}
		n2_max := im.Vec2{n2_min.x + nw, n2_min.y + nh}
		n3_min := im.Vec2{p_min.x + w * 0.58, p_min.y + h * 0.18}
		n3_max := im.Vec2{n3_min.x + nw, n3_min.y + nh}

		// Exec wires (white) + data wire (cyan) behind nodes
		wire_w := clamp(w * 0.015, 1.2, 2.2)
		exec_col := im.ColorConvertFloat4ToU32({0.92, 0.95, 1.0, 0.88})
		data_col := im.ColorConvertFloat4ToU32({0.18, 0.88, 0.96, 0.88})

		w1a := im.Vec2{n1_max.x, n1_min.y + nh * 0.64}
		w1b := im.Vec2{n2_min.x, n2_min.y + nh * 0.56}
		w1m := (w1a.x + w1b.x) * 0.5
		im.DrawList_AddLine(dl, w1a, {w1m, w1a.y}, exec_col, wire_w)
		im.DrawList_AddLine(dl, {w1m, w1a.y}, {w1m, w1b.y}, exec_col, wire_w)
		im.DrawList_AddLine(dl, {w1m, w1b.y}, w1b, exec_col, wire_w)

		w2a := im.Vec2{n2_max.x, n2_min.y + nh * 0.52}
		w2b := im.Vec2{n3_min.x, n3_min.y + nh * 0.62}
		w2m := (w2a.x + w2b.x) * 0.5
		im.DrawList_AddLine(dl, w2a, {w2m, w2a.y}, exec_col, wire_w)
		im.DrawList_AddLine(dl, {w2m, w2a.y}, {w2m, w2b.y}, exec_col, wire_w)
		im.DrawList_AddLine(dl, {w2m, w2b.y}, w2b, exec_col, wire_w)

		w3a := im.Vec2{n2_max.x, n2_max.y - nh * 0.18}
		w3b := im.Vec2{n3_min.x, n3_max.y - nh * 0.16}
		w3m := (w3a.x + w3b.x) * 0.5 + w * 0.04
		im.DrawList_AddLine(dl, w3a, {w3m, w3a.y}, data_col, wire_w)
		im.DrawList_AddLine(dl, {w3m, w3a.y}, {w3m, w3b.y}, data_col, wire_w)
		im.DrawList_AddLine(dl, {w3m, w3b.y}, w3b, data_col, wire_w)

		node_rects := [3][2]im.Vec2{{n1_min, n1_max}, {n2_min, n2_max}, {n3_min, n3_max}}
		hdr_cols := [3]u32{
			im.ColorConvertFloat4ToU32({0.85, 0.26, 0.30, 0.95}),
			im.ColorConvertFloat4ToU32({0.18, 0.76, 0.92, 0.95}),
			im.ColorConvertFloat4ToU32({0.26, 0.82, 0.56, 0.95}),
		}
		for ni in 0 ..< 3 {
			rmin := node_rects[ni][0]
			rmax := node_rects[ni][1]
			im.DrawList_AddRectFilled(dl, rmin, rmax, node_bg, nrnd)
			im.DrawList_AddRectFilled(dl, rmin, {rmax.x, rmin.y + hdr_h}, hdr_cols[ni], nrnd)
			im.DrawList_AddRect(dl, rmin, rmax, node_bd, nrnd, 1.0)
		}

		pin_r := clamp(w * 0.022, 1.8, 3.2)
		im.DrawList_AddCircleFilled(dl, w1a, pin_r, exec_col, 10)
		im.DrawList_AddCircleFilled(dl, w1b, pin_r, exec_col, 10)
		im.DrawList_AddCircleFilled(dl, w2a, pin_r, exec_col, 10)
		im.DrawList_AddCircleFilled(dl, w2b, pin_r, exec_col, 10)
		im.DrawList_AddCircleFilled(dl, w3a, pin_r, data_col, 10)
		im.DrawList_AddCircleFilled(dl, w3b, pin_r, data_col, 10)

		if w >= 84.0 && entry.bp_node_count > 0 {
			_draw_preview_badge(dl, p_max, fmt.tprintf("%d nodes", entry.bp_node_count), icon_col)
		} else if w >= 64.0 {
			_draw_preview_badge(dl, p_max, "BP", icon_col)
		}

	case:
		// Crisp centered icon with subtle glow ring
		im.DrawList_AddCircleFilled(dl, {cx, cy}, rad * 0.78, im.ColorConvertFloat4ToU32({icon_col.x, icon_col.y, icon_col.z, 0.12}), 24)
		icon_u32 := im.ColorConvertFloat4ToU32(icon_col)
		font := im.GetFont()
		icon_font_size := max(18.0, min(w, h) * 0.46)
		icon_str := strings.clone_to_cstring(item.icon_code, context.temp_allocator)
		icon_size := im.Font_CalcTextSizeA(font, icon_font_size, 999999.0, 0.0, icon_str)
		im.DrawList_AddTextImFontPtr(dl, font, icon_font_size, {cx - icon_size.x * 0.5, cy - icon_size.y * 0.5}, icon_u32, icon_str)
	}
}

// ─────────────────────────────────────────────────────────────
// GRID / CARD VIEW (UE5 CONTENT BROWSER STYLE — ZERO OVERLAP)
// ─────────────────────────────────────────────────────────────

@(private = "package")
_fit_card_name_to_px :: proc(name: string, ext: string, is_dir: bool, max_px: f32) -> cstring {
	full_cstr := strings.clone_to_cstring(name, context.temp_allocator)
	if im.CalcTextSize(full_cstr).x <= max_px {
		return full_cstr
	}
	total_runes := utf8.rune_count_in_string(name)
	avg_w := max(im.CalcTextSize("n").x * 0.88, 4.5)
	est_max := min(total_runes - 1, max(2, int(max_px / avg_w) + 5))
	for r := est_max; r >= 2; r -= 1 {
		cand := format_middle_ellipsis(name, ext, is_dir, r, context.temp_allocator)
		cstr := strings.clone_to_cstring(cand, context.temp_allocator)
		if im.CalcTextSize(cstr).x <= max_px {
			return cstr
		}
	}
	short := format_middle_ellipsis(name, ext, is_dir, 2, context.temp_allocator)
	return strings.clone_to_cstring(short, context.temp_allocator)
}
@(private)
_find_selected_file_item :: proc() -> (File_Item, bool) {
	if !_has_selection do return {}, false
	sel_path := _get_selected_path()
	for it in _items {
		if it.path == sel_path do return it, true
	}
	for it in _search_results {
		if it.path == sel_path do return it, true
	}
	return {}, false
}

@(private = "package")
_draw_asset_inspector_pane :: proc() {
	p := thm.palette()
	im.TextColoredUnformatted(p.text_muted, fmt.ctprintf("%s  Asset Preview", icons.ICON_MD_VISIBILITY))
	im.Separator()

	item, found := _find_selected_file_item()
	if !found {
		im.Spacing()
		im.TextDisabled("Select any file or folder to inspect its live 3D / Texture / Audio / Code preview and metadata.")
		return
	}

	icon_color := item.badge_color
	if item.is_dir {
		folder_key := filepath.base(item.path)
		if fcol, has_fcol := editor_visuals.get_folder_color(folder_key); has_fcol {
			icon_color = fcol
		}
	}

	avail_w := im.GetContentRegionAvail().x
	preview_sz := clamp(avail_w, 120.0, 220.0)
	pad_x := max(0.0, (avail_w - preview_sz) * 0.5)
	if pad_x > 0 do im.SetCursorPosX(im.GetCursorPosX() + pad_x)

	p_min := im.GetCursorScreenPos()
	p_max := im.Vec2{p_min.x + preview_sz, p_min.y + preview_sz}
	im.InvisibleButton("##InspectorPreviewCanvas", {preview_sz, preview_sz})
	is_canvas_hovered := im.IsItemHovered()

	entry := _get_or_build_asset_preview(item, force_load = false)
	if entry == nil do return

	dl := im.GetWindowDrawList()
	_draw_card_live_preview(dl, item, p_min, p_max, icon_color, is_canvas_hovered, true)
	im.DrawList_AddRect(dl, p_min, p_max, im.ColorConvertFloat4ToU32({icon_color.x, icon_color.y, icon_color.z, 0.75}), 5.0, 1.5)

	im.Spacing()
	im.TextColoredUnformatted(icon_color, fmt.ctprintf("%s  %s", item.icon_code, item.name))
	im.TextDisabledUnformatted(fmt.ctprintf("%s", item.type_name))
	im.Separator()

	// Asset-Specific Metadata Details
	if item.is_dir {
		im.TextUnformatted(fmt.ctprintf("Items: %d", entry.folder_child_count))
	} else {
		im.TextUnformatted(fmt.ctprintf("Size: %s", format_file_size(item.size_bytes)))
	}
	if entry.kind == .Texture && entry.img_w > 0 {
		im.TextColoredUnformatted({0.95, 0.55, 0.75, 1.0}, fmt.ctprintf("Dimensions: %d x %d px", entry.img_w, entry.img_h))
	} else if entry.kind == .Blueprint {
		im.TextColoredUnformatted({0.18, 0.86, 0.94, 1.0}, fmt.ctprintf("Nodes: %d  |  Variables: %d", entry.bp_node_count, entry.bp_var_count))
	} else if entry.kind == .Audio {
		if entry.audio_probing && !entry.audio_probed {
			im.TextDisabled("Scanning audio metadata...")
		} else if entry.audio_duration_sec > 0 {
			ch_str := "Stereo" if entry.audio_channels >= 2 else "Mono"
			im.TextColoredUnformatted({0.25, 0.92, 0.75, 1.0}, fmt.ctprintf("Duration: %s (%.2f s)  |  %s", _format_audio_duration(entry.audio_duration_sec), entry.audio_duration_sec, ch_str))
			if entry.audio_sample_rate > 0 {
				im.TextDisabledUnformatted(fmt.ctprintf("Sample Rate: %d Hz", entry.audio_sample_rate))
			}
		} else {
			im.TextDisabled("Audio metadata unavailable")
		}
		im.Spacing()
		if guid, gok := _lookup_asset_guid_with_once_refresh(item.path); gok {
			ag := engine.Asset_GUID(guid)
			is_playing := hooks.audio.preview_playing != nil && hooks.audio.preview_playing(ag)
			if is_playing {
				im.PushStyleColorImVec4(.Button, {0.75, 0.22, 0.25, 0.95})
				if im.Button(fmt.ctprintf("%s  Stop Audio Preview", icons.ICON_MD_CLOSE), {-1, 26}) {
					if hooks.audio.preview_stop != nil do hooks.audio.preview_stop()
				}
				im.PopStyleColor()
			} else {
				im.PushStyleColorImVec4(.Button, {0.16, 0.58, 0.42, 0.95})
				if im.Button(fmt.ctprintf("%s  Play Audio Preview", icons.ICON_MD_PLAY_ARROW), {-1, 26}) {
					if hooks.audio.preview_play != nil do _ = hooks.audio.preview_play(ag)
				}
				im.PopStyleColor()
			}
		}
	} else if entry.kind == .Mesh_3D {
		if item.extension == ".fmesh" {
			if !entry.fmesh_arch_valid && hooks.cad.read_faker_binary_header != nil {
				if loaded_arch, aok := hooks.cad.read_faker_binary_header(item.path); aok {
					entry.fmesh_arch_valid = true
					entry.fmesh_arch       = loaded_arch
				}
			}
			if entry.fmesh_arch_valid {
				arch := entry.fmesh_arch
				fmesh_ro := engine.has_active_project() && engine.path_is_readonly_engine_asset(item.path)
				im.SeparatorText("Faker CSG Prefab (.fmesh)")
				im.TextColoredUnformatted({0.45, 0.90, 1.0, 1.0}, fmt.ctprintf("CSG Hulls: %d  |  Margin: +%.3fm", arch.hull_count, arch.margin))
				if fmesh_ro {
					im.TextDisabled("(Read-only engine asset)")
					im.BeginDisabled(true)
				}
				fmesh_dirty := false
				preset_names := [10]cstring{
					"Concrete (Standard)",
					"Reinforced Concrete (High Resistance)",
					"Brick Masonry",
					"Tempered Glass",
					"Reinforced Glass",
					"Sheet Ice",
					"Wood Plank",
					"Steel Plate (Armored)",
					"Soft Metal Panel (Dentable)",
					"Soft Rubber / Gel",
				}
				mp_idx := clamp(i32(arch.material_preset), 0, 9)
				im.TextDisabled("Material Preset:")
				im.SetNextItemWidth(-1)
				if im.ComboChar("##FmeshMatPreset", &mp_idx, raw_data(preset_names[:]), 10) {
					arch.material_preset = u8(mp_idx)
					fmesh_dirty = true
				}
				res_val := arch.blast_resistance if arch.blast_resistance > 0.05 else 1.0
				im.TextDisabled("Blast Resistance Multiplier:")
				im.SetNextItemWidth(-1)
				if im.SliderFloat("##FmeshBlastRes", &res_val, 0.10, 15.0, "%.2fx") {
					arch.blast_resistance = res_val
					fmesh_dirty = true
				}
				widgets.tooltip("1.0x = Default preset resistance; >1.0x = Harder to fracture / smaller craters; <1.0x = Brittle / larger craters")
				split_slice := arch.split_on_slice
				if im.Checkbox("Split into 2 Pieces on Slice", &split_slice) {
					arch.split_on_slice = split_slice
					fmesh_dirty = true
				}
				dyn_rb := arch.is_dynamic_rb
				if im.Checkbox("Dynamic Physics Rigidbody", &dyn_rb) {
					arch.is_dynamic_rb = dyn_rb
					fmesh_dirty = true
				}
				if fmesh_ro {
					im.EndDisabled()
				}
				if !fmesh_ro && fmesh_dirty && hooks.cad.update_faker_binary_settings != nil {
					if hooks.cad.update_faker_binary_settings(
						item.path,
						arch.material_preset,
						arch.blast_resistance,
						arch.split_on_slice,
						arch.is_dynamic_rb,
					) {
						entry.fmesh_arch = arch
					}
				}
				im.Spacing()
				im.PushStyleColorImVec4(.Button, {0.18, 0.58, 0.38, 0.96})
				if im.Button("Spawn .fmesh in Scene3D", {-1, 0}) {
					if hooks.cad.spawn_faker_mesh_from_binary != nil {
						if new_h := hooks.cad.spawn_faker_mesh_from_binary({0, 1.5, 0}, item.path); new_h != {} {
							engine.inspector_request_select(new_h)
						}
					}
				}
				im.PopStyleColor(1)
			}
		}
	} else if entry.kind == .Material {
		if len(entry.mat_shader) > 0 do im.TextUnformatted(fmt.ctprintf("Shader: %s", entry.mat_shader))
		if len(entry.mat_tex_name) > 0 do im.TextUnformatted(fmt.ctprintf("Texture: %s", entry.mat_tex_name))
		im.Spacing()
		if im.Button(fmt.ctprintf("%s  Open in Material Shader Graph", icons.ICON_MD_PALETTE), {-1, 24}) {
			mat_studio.connect_material_editor_to_path(item.path)
			wnd.open("material_editor")
		}
	} else if entry.kind == .Scene {
		im.TextColoredUnformatted({0.80, 0.55, 1.0, 1.0}, fmt.ctprintf("Scene Entities: ~%d", entry.scene_obj_count))
	}

	im.Spacing()
	im.TextDisabled("Path:")
	im.TextWrappedUnformatted(fmt.ctprintf("%s", item.path))

	if entry.kind == .Code && len(entry.code_lines) > 0 {
		im.Spacing()
		im.Separator()
		im.TextDisabled("Code Preview:")
		im.BeginChild("##CodeSnippetBox", {0, 115}, {.Borders})
		for line in entry.code_lines {
			im.TextUnformatted(strings.clone_to_cstring(line, context.temp_allocator))
		}
		im.EndChild()
	}

	im.Spacing()
	im.Separator()
	if im.Button(fmt.ctprintf("%s  Open Asset", icons.ICON_MD_PLAY_ARROW), {-1, 26}) {
		if item.is_dir {
			_navigate_to(item.path)
		} else {
			_open_file_item(item.path)
		}
	}
	if im.Button(fmt.ctprintf("%s  Show in %s", icons.ICON_MD_FOLDER_OPEN, get_os_explorer_name()), {-1, 26}) {
		reveal_in_os(item.path)
	}
	if im.Button(fmt.ctprintf("%s  Copy Relative Path", icons.ICON_MD_LINK), {-1, 24}) {
		im.SetClipboardText(strings.clone_to_cstring(item.path, context.temp_allocator))
	}
}

// ─────────────────────────────────────────────────────────────
// DETAILS / LIST VIEW
// ─────────────────────────────────────────────────────────────
