package material_studio

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import im "haati:external/odin-imgui"
import gfx "haati:engine/gfx"
import engine "haati:engine"
import cad_csg "haati:packages/cad_csg"
import nc "haati:editor/node_canvas"
import widgets "haati:editor/widgets"

// Cross-editor integration callbacks wired by `file_explorer_editor` at init
// so `material_studio` never introduces a circular import back to Explorer.
on_material_saved:      proc()
get_selected_file_path: proc(alloc := context.temp_allocator) -> (string, bool)

@(private)
_notify_material_saved :: proc() {
	if on_material_saved != nil {
		on_material_saved()
	}
}

@(private)
_record_overwatch :: proc(detail: string) {
	engine.overwatch_record_event(.User_Action, "MaterialStudio", detail)
}

// ─────────────────────────────────────────────────────────────────────────────
// MATERIAL STUDIO DATA MODEL & CENTRALIZED NODE_CANVAS STATE
// ─────────────────────────────────────────────────────────────────────────────

Mat_Graph_Node_Kind :: enum u8 {
	UV_Panner       = 0,  // Outputs transformed UV coordinates (u, v, 0, 1)
	Texture_Sample  = 1,  // Samples a real .png/.jpg image file from disk (drag & drop from Explorer!)
	Proc_Pattern    = 2,  // Generates a procedural pattern (Brick, Concrete, Glass, Ice, Voronoi, Metal, etc.)
	Color_Constant  = 3,  // Outputs a constant RGBA color
	Scalar_Constant = 4,  // Outputs a constant float (v, v, v, 1)
	Math_Blend      = 5,  // Combines In A, In B, and Factor/Alpha via Multiply/Add/Sub/Div/Lerp/Overlay/Screen/Power/OneMinus
	Channel_Adjust  = 6,  // Swizzles channels (RGBA/R/G/B/A/Invert) + Brightness & Contrast
	Material_Output = 7,  // Master PBR Material Output node (Base Color, Metallic, Roughness, Normal, Emissive, EmissivePower, AO, Opacity)
	Named_Param     = 8,  // Named Material Parameter (Float, Bool Switch, Vec2, Vec3, Vec4) synced with .mat `properties`!
	Bump_Offset     = 9,  // Unreal `BumpOffset` (Parallax Depth UV Offset from Height Map + View Angle!)
	Bump_Normal     = 10, // Bump / Normal Map Relief (computes surface normal dH/du, dH/dv & directional bump lighting)
	Fresnel_Halo    = 11, // Fresnel Rim / Halo Edge Glow (`pow(1 - dot(N, V), exp) * halo_color`)
	Comment_Box     = 12, // Resizable group comment box / frame (drags enclosed nodes together!)
}

Mat_Graph_Param_Type :: enum u8 {
	Float_Param = 0, // 1D scalar parameter (.x)
	Bool_Switch = 1, // Boolean parameter (.x >= 0.5); if pins connected, switches between Pin 0 (True) & Pin 1 (False)
	Vec2_Param  = 2, // 2D vector parameter (.xy, e.g. UV scale/offset)
	Vec3_Param  = 3, // 3D vector / RGB parameter (.xyz)
	Vec4_Param  = 4, // 4D vector / RGBA parameter (.xyzw)
}

Mat_Graph_Blend_Op :: enum u8 {
	Multiply  = 0,
	Add       = 1,
	Subtract  = 2,
	Divide    = 3,
	Lerp_Mix  = 4,
	Overlay   = 5,
	Screen    = 6,
	Power     = 7,
	One_Minus = 8,
	Min_Val   = 9,
	Max_Val   = 10,
}

Mat_Graph_Swizzle :: enum u8 {
	RGBA         = 0,
	RGB_No_Alpha = 1, // RGB with Alpha forced to 1.0 (strips packed Alpha mask!)
	RRRR_Mask    = 2,
	GGGG_Mask    = 3,
	BBBB_Mask    = 4,
	AAAA_Mask    = 5,
	Invert_RGB   = 6,
}

MAT_MAX_IN_PINS :: 8

Mat_Graph_Node :: struct {
	id:                     i32,
	kind:                   Mat_Graph_Node_Kind,
	pos:                    [2]f32, // Position in unzoomed canvas space
	// Input connections (`in_node_id[pin]` = connected source node ID, `in_src_out_pin[pin]` = source output pin index `0..5`)
	in_node_id:             [MAT_MAX_IN_PINS]i32,
	in_src_out_pin:         [MAT_MAX_IN_PINS]u8,
	// UV_Panner parameters
	uv_scale:               [2]f32,
	uv_offset:              [2]f32,
	uv_rot_deg:             f32,
	// Texture_Sample parameters + cached CPU RGBA8 buffer for real-time texture math!
	tex_path:               string,
	tex_guid:               engine.Asset_GUID,
	cpu_pixels:             []u8,
	cpu_w, cpu_h:           i32,
	// Proc_Pattern parameters
	proc_pat:               cad_csg.CSG_Proc_Texture_Pattern,
	proc_scale:             f32,
	col_a:                  [4]f32,
	col_b:                  [4]f32,
	proc_cache:             []u8,
	proc_cache_w:           i32,
	// Scalar / Math / Channel parameters
	scalar_val:             f32,
	clamp_enabled:          bool,
	clamp_min:              f32,
	clamp_max:              f32,
	blend_op:               Mat_Graph_Blend_Op,
	mix_factor:             f32,
	contrast_pow:           f32,
	brightness:             f32,
	swizzle:                Mat_Graph_Swizzle,
	// Named_Param parameters (synced with `Material.properties` by name!)
	param_type:             Mat_Graph_Param_Type,
	param_name_buf:         [48]u8,
	param_name_len:         int,
	param_bool:             bool,
	// BumpOffset (Unreal Parallax Depth) & Bump_Normal & Fresnel_Halo parameters
	bump_height_ratio:      f32,
	bump_ref_plane:         f32,
	bump_view_dir:          [2]f32,
	bump_strength:          f32,
	fresnel_exp:            f32,
	fresnel_base:           f32,
	// Material_Output PBR & HDR Emission parameters
	out_shader:             engine.Material_Shader,
	rough_frost:            f32,
	out_metallic:           f32,
	out_roughness:          f32,
	out_emission_intensity: f32,
	out_ao_strength:        f32,
	out_alpha_cutoff:       f32,
	// Comment_Box dimensions in unzoomed canvas units
	comment_size:           [2]f32,
	collapsed:              bool,
}

@(private)
_Mat_Sandbox_Stage :: enum u8 {
	Idle        = 0,
	Glslc       = 1,
	Spirv_Cross = 2,
}

@(private)
_mat_sandbox: struct {
	stage:            _Mat_Sandbox_Stage,
	bg_proc:          engine.BG_Process,
	sandbox_glsl:     string,
	sandbox_spv:      string,
	sandbox_msl:      string,
	log_path:         string,
	target_glsl_path: string,
	target_mat_path:  string,
	mat_guid:         engine.Asset_GUID,
}

@(private) _active_mat_path_buf:    [512]u8
@(private) _active_mat_path_len:    int = 0
@(private) _mat_ed_window_hovered:  bool = false
@(private) _mat_ed_window_focused:  bool = false
@(private) _mat_ed_focus_frame:     u64  = 0
@(private) _pending_mat_disk_flush: bool = false
@(private) _pending_mat_flush_guid: engine.Asset_GUID = {}
@(private) _mat_left_pane_w:        f32 = 315.0
@(private) _mat_left_shelf:          widgets.Shelf_State

@(private)
_mat_graph: struct {
	initialized:          bool,
	cv:                   nc.Node_Canvas, // Single source of truth for pan/zoom/marquee/selection/collapse/node sizes
	nodes:                [dynamic]Mat_Graph_Node,
	next_node_id:         i32,
	// Interactive Bidirectional Wire Dragging + Pin-Drop Spawner state
	wire_dragging:        bool,
	wire_drag_from_input: bool,
	wire_from_node_id:    i32,
	wire_from_out_pin:    int,
	wire_to_node_id:      i32,
	wire_to_pin_idx:      int,
	wire_drag_start_pos:  [2]f32,
	pin_drop_active:      bool,
	pin_drop_from_input:  bool,
	pin_drop_node_id:     i32,
	pin_drop_pin_idx:     int,
	rmb_target_node_id:   i32,
	// Context menu spawn position in canvas coords
	ctx_spawn_pos:        [2]f32,
	// Export & Live Preview state
	export_name:          [64]u8,
	export_len:           int,
	preview_guid:         engine.Asset_GUID,
	preview_dirty:        bool,
	preview_uploaded:     bool,
	status_buf:           [192]u8,
	status_len:           int,
	// Undo / Redo graph snapshots (JSON strings owned by default_allocator)
	undo_stack:           [dynamic]string,
	redo_stack:           [dynamic]string,
}

@(private = "file")
Mat_Graph_Node_JSON :: struct {
	id:                     i32,
	kind:                   u8,
	pos:                    [2]f32,
	in_node_id:             []i32,
	in_src_out_pin:         []u8,
	uv_scale:               [2]f32,
	uv_offset:              [2]f32,
	uv_rot_deg:             f32,
	tex_path:               string,
	proc_pat:               u8,
	proc_scale:             f32,
	col_a:                  [4]f32,
	col_b:                  [4]f32,
	scalar_val:             f32,
	clamp_enabled:          bool,
	clamp_min:              f32,
	clamp_max:              f32,
	blend_op:               u8,
	mix_factor:             f32,
	contrast_pow:           f32,
	brightness:             f32,
	swizzle:                u8,
	param_type:             u8,
	param_name:             string,
	param_bool:             bool,
	bump_height_ratio:      f32,
	bump_ref_plane:         f32,
	bump_view_dir:          [2]f32,
	bump_strength:          f32,
	fresnel_exp:            f32,
	fresnel_base:           f32,
	out_shader:             u8,
	rough_frost:            f32,
	out_metallic:           f32,
	out_roughness:          f32,
	out_emission_intensity: f32,
	out_ao_strength:        f32,
	out_alpha_cutoff:       f32,
	comment_size:           [2]f32,
	collapsed:              bool,
}

@(private = "file")
Mat_Graph_Doc_JSON :: struct {
	schema_version: int,
	next_node_id:   i32,
	pan:            [2]f32,
	zoom:           f32,
	wire_style:     u8,
	nodes:          [dynamic]Mat_Graph_Node_JSON,
}

@(private)
_set_mat_graph_status :: proc(msg: string) {
	n := min(len(msg), len(_mat_graph.status_buf) - 1)
	if n > 0 {
		copy(_mat_graph.status_buf[:n], msg[:n])
	}
	_mat_graph.status_buf[n] = 0
	_mat_graph.status_len = n
}

@(private)
_find_mat_node :: proc(id: i32) -> ^Mat_Graph_Node {
	if id <= 0 do return nil
	for &n in _mat_graph.nodes {
		if n.id == id do return &n
	}
	return nil
}

// ─── Unified `nc.Node_Canvas` Selection / Collapse / Sizing Helpers ─────────

@(private)
_is_mat_node_selected :: proc(id: i32) -> bool {
	if id <= 0 do return false
	return nc.canvas_is_selected(&_mat_graph.cv, int(id))
}

@(private)
_set_mat_node_selected :: proc(id: i32, selected: bool) {
	if id <= 0 do return
	nc.canvas_set_selected(&_mat_graph.cv, int(id), selected)
}

@(private)
_clear_mat_selection :: proc() {
	nc.canvas_clear_selection(&_mat_graph.cv)
}

@(private)
_collect_selected_mat_ids :: proc(alloc := context.temp_allocator) -> []i32 {
	out := make([dynamic]i32, 0, 8, alloc)
	if _mat_graph.cv.selected_ids != nil {
		for id, sel in _mat_graph.cv.selected_ids {
			if sel && id > 0 && _find_mat_node(i32(id)) != nil {
				append(&out, i32(id))
			}
		}
	} else if _mat_graph.cv.sel > 0 && _find_mat_node(i32(_mat_graph.cv.sel)) != nil {
		append(&out, i32(_mat_graph.cv.sel))
	}
	if len(out) > 1 {
		slice.sort(out[:])
	}
	return out[:]
}

@(private)
_is_mat_node_collapsed :: proc(n: Mat_Graph_Node) -> bool {
	return nc.canvas_is_collapsed(&_mat_graph.cv, int(n.id))
}

@(private)
_set_mat_node_collapsed :: proc(n: ^Mat_Graph_Node, collapsed: bool) {
	if n == nil do return
	n.collapsed = collapsed
	nc.canvas_set_collapsed(&_mat_graph.cv, int(n.id), collapsed)
}

@(private)
_mat_node_in_pin_count :: proc(n: Mat_Graph_Node) -> int {
	switch n.kind {
	case .UV_Panner:       return 1
	case .Texture_Sample:  return 1
	case .Proc_Pattern:    return 1
	case .Color_Constant:  return 0
	case .Scalar_Constant: return 0
	case .Math_Blend:      return 3
	case .Channel_Adjust:  return 1
	case .Material_Output: return 8
	case .Named_Param:     return 2 if n.param_type == .Bool_Switch else 0
	case .Bump_Offset:     return 2
	case .Bump_Normal:     return 2
	case .Fresnel_Halo:    return 2
	case .Comment_Box:     return 0
	}
	return 1
}

@(private)
_mat_node_default_size :: proc(n: Mat_Graph_Node) -> [2]f32 {
	switch n.kind {
	case .UV_Panner:       return {185, 130}
	case .Texture_Sample:  return {235, 206}
	case .Proc_Pattern:    return {205, 156}
	case .Color_Constant:  return {175, 96}
	case .Scalar_Constant: return {195, n.clamp_enabled ? f32(146) : f32(110)}
	case .Math_Blend:      return {215, 166}
	case .Channel_Adjust:  return {195, 146}
	case .Material_Output: return {336, 266}
	case .Named_Param:     return {215, (n.param_type == .Float_Param && n.clamp_enabled) ? f32(182) : f32(148)}
	case .Bump_Offset:     return {220, 154}
	case .Bump_Normal:     return {215, 132}
	case .Fresnel_Halo:    return {215, 154}
	case .Comment_Box:     return {max(n.comment_size.x, 200.0), max(n.comment_size.y, 120.0)}
	}
	return {190, 135}
}

@(private)
_mat_node_card_size :: proc(n: Mat_Graph_Node) -> [2]f32 {
	if n.kind == .Comment_Box {
		return _mat_node_default_size(n)
	}
	def := _mat_node_default_size(n)
	measured := nc.canvas_get_node_size(&_mat_graph.cv, int(n.id), im.Vec2{def.x, def.y})
	sz := [2]f32{max(def.x, measured.x), max(def.y, measured.y)}
	if _is_mat_node_collapsed(n) {
		out_c := 6 if n.kind == .Texture_Sample else (0 if n.kind == .Material_Output else 1)
		in_c  := _mat_node_in_pin_count(n)
		max_p := max(in_c, out_c)
		step_h := f32(22.0) if n.kind == .Material_Output else f32(30.0)
		coll_h := max(46.0, 48.0 + f32(max_p) * step_h)
		return {sz.x, min(sz.y, coll_h)}
	}
	return sz
}

// ─── JSON Serialization / Deserialization ───────────────────────────────────

mat_graph_serialize_json :: proc(alloc := context.allocator) -> string {
	_ensure_mat_graph_init()
	doc := Mat_Graph_Doc_JSON{
		schema_version = 2,
		next_node_id   = _mat_graph.next_node_id,
		pan            = {_mat_graph.cv.pan.x, _mat_graph.cv.pan.y},
		zoom           = _mat_graph.cv.zoom if _mat_graph.cv.zoom > 0 else 1.0,
		wire_style     = u8(_mat_graph.cv.wire_style),
		nodes          = make([dynamic]Mat_Graph_Node_JSON, 0, len(_mat_graph.nodes), context.temp_allocator),
	}
	for &n in _mat_graph.nodes {
		pname := string(n.param_name_buf[:clamp(n.param_name_len, 0, len(n.param_name_buf))])
		rel_tex := n.tex_path
		if len(rel_tex) > 0 {
			rel_tex = engine.asset_db_normalize_key(rel_tex, context.temp_allocator)
		}
		in_ids_copy := make([]i32, MAT_MAX_IN_PINS, context.temp_allocator)
		copy(in_ids_copy, n.in_node_id[:])
		in_pins_copy := make([]u8, MAT_MAX_IN_PINS, context.temp_allocator)
		copy(in_pins_copy, n.in_src_out_pin[:])
		is_coll := _is_mat_node_collapsed(n)
		append(&doc.nodes, Mat_Graph_Node_JSON{
			id                     = n.id,
			kind                   = u8(n.kind),
			pos                    = n.pos,
			in_node_id             = in_ids_copy,
			in_src_out_pin         = in_pins_copy,
			uv_scale               = n.uv_scale,
			uv_offset              = n.uv_offset,
			uv_rot_deg             = n.uv_rot_deg,
			tex_path               = rel_tex,
			proc_pat               = u8(n.proc_pat),
			proc_scale             = n.proc_scale,
			col_a                  = n.col_a,
			col_b                  = n.col_b,
			scalar_val             = n.scalar_val,
			clamp_enabled          = n.clamp_enabled,
			clamp_min              = n.clamp_min,
			clamp_max              = n.clamp_max,
			blend_op               = u8(n.blend_op),
			mix_factor             = n.mix_factor,
			contrast_pow           = n.contrast_pow,
			brightness             = n.brightness,
			swizzle                = u8(n.swizzle),
			param_type             = u8(n.param_type),
			param_name             = pname,
			param_bool             = n.param_bool,
			bump_height_ratio      = n.bump_height_ratio,
			bump_ref_plane         = n.bump_ref_plane,
			bump_view_dir          = n.bump_view_dir,
			bump_strength          = n.bump_strength,
			fresnel_exp            = n.fresnel_exp,
			fresnel_base           = n.fresnel_base,
			out_shader             = u8(n.out_shader),
			rough_frost            = n.rough_frost,
			out_metallic           = n.out_metallic,
			out_roughness          = n.out_roughness,
			out_emission_intensity = n.out_emission_intensity,
			out_ao_strength        = n.out_ao_strength,
			out_alpha_cutoff       = n.out_alpha_cutoff,
			comment_size           = n.comment_size,
			collapsed              = is_coll,
		})
	}
	bytes, err := json.marshal(doc, {spec = .JSON}, alloc)
	if err != nil || len(bytes) == 0 do return ""
	return string(bytes)
}

mat_graph_deserialize_json :: proc(json_str: string) -> bool {
	if len(json_str) == 0 do return false
	_ensure_mat_graph_init()

	doc: Mat_Graph_Doc_JSON
	if json.unmarshal(transmute([]u8)json_str, &doc, .JSON, context.temp_allocator) != nil {
		return false
	}
	if len(doc.nodes) == 0 do return false

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	for &n in _mat_graph.nodes {
		if n.cpu_pixels != nil do delete(n.cpu_pixels)
		if n.proc_cache != nil do delete(n.proc_cache)
		if len(n.tex_path) > 0 do delete(n.tex_path)
	}
	clear(&_mat_graph.nodes)
	_clear_mat_selection()
	_mat_graph.cv.marquee_active = false
	clear(&_mat_graph.cv.collapsed_ids)
	clear(&_mat_graph.cv.node_sizes)

	max_id: i32 = 0
	for nj in doc.nodes {
		if nj.id > max_id do max_id = nj.id
		node := Mat_Graph_Node{
			id                     = nj.id,
			kind                   = Mat_Graph_Node_Kind(nj.kind),
			pos                    = nj.pos,
			uv_scale               = nj.uv_scale if nj.uv_scale != {} else [2]f32{1, 1},
			uv_offset              = nj.uv_offset,
			uv_rot_deg             = nj.uv_rot_deg,
			proc_pat               = cad_csg.CSG_Proc_Texture_Pattern(nj.proc_pat),
			proc_scale             = nj.proc_scale if nj.proc_scale > 0 else 4.0,
			col_a                  = nj.col_a,
			col_b                  = nj.col_b,
			scalar_val             = nj.scalar_val,
			clamp_enabled          = nj.clamp_enabled,
			clamp_min              = nj.clamp_min,
			clamp_max              = nj.clamp_max if (nj.clamp_enabled || nj.clamp_max != 0 || nj.clamp_min != 0) else f32(1.0),
			blend_op               = Mat_Graph_Blend_Op(nj.blend_op),
			mix_factor             = nj.mix_factor,
			contrast_pow           = nj.contrast_pow if nj.contrast_pow > 0 else 1.0,
			brightness             = nj.brightness,
			swizzle                = Mat_Graph_Swizzle(nj.swizzle),
			param_type             = Mat_Graph_Param_Type(nj.param_type),
			param_bool             = nj.param_bool,
			bump_height_ratio      = nj.bump_height_ratio,
			bump_ref_plane         = nj.bump_ref_plane,
			bump_view_dir          = nj.bump_view_dir,
			bump_strength          = nj.bump_strength,
			fresnel_exp            = nj.fresnel_exp if nj.fresnel_exp > 0 else 3.0,
			fresnel_base           = nj.fresnel_base,
			out_shader             = engine.Material_Shader(nj.out_shader),
			rough_frost            = nj.rough_frost,
			out_metallic           = clamp(nj.out_metallic, 0, 1),
			out_roughness          = nj.out_roughness if doc.schema_version >= 2 else 0.65,
			out_emission_intensity = nj.out_emission_intensity,
			out_ao_strength        = nj.out_ao_strength if doc.schema_version >= 2 else 1.0,
			out_alpha_cutoff       = clamp(nj.out_alpha_cutoff, 0, 1),
			comment_size           = nj.comment_size if nj.comment_size.x >= 100 else [2]f32{360.0, 230.0},
			collapsed              = nj.collapsed,
		}
		cnt_id := min(len(nj.in_node_id), MAT_MAX_IN_PINS)
		for k in 0 ..< cnt_id do node.in_node_id[k] = nj.in_node_id[k]
		cnt_pin := min(len(nj.in_src_out_pin), MAT_MAX_IN_PINS)
		for k in 0 ..< cnt_pin do node.in_src_out_pin[k] = nj.in_src_out_pin[k]

		// Legacy schema v1 migration: Pin 1=Tint, Pin 2=Normal, Pin 3=Emissive ->
		// Schema v2 8-pin PBR Material_Output: 0=BaseColor, 1=Metallic, 2=Roughness, 3=Normal, 4=Emissive, 5=EmissivePower, 6=AO, 7=OpacityCutoff
		if doc.schema_version < 2 && node.kind == .Material_Output {
			if node.in_node_id[3] > 0 {
				node.in_node_id[4]     = node.in_node_id[3]
				node.in_src_out_pin[4] = node.in_src_out_pin[3]
				node.in_node_id[3]     = 0
				node.in_src_out_pin[3] = 0
				if node.out_emission_intensity <= 0.001 {
					node.out_emission_intensity = 4.0
				}
			}
			if node.in_node_id[2] > 0 {
				node.in_node_id[3]     = node.in_node_id[2]
				node.in_src_out_pin[3] = node.in_src_out_pin[2]
				node.in_node_id[2]     = 0
				node.in_src_out_pin[2] = 0
			}
			if node.in_node_id[1] > 0 {
				node.in_node_id[1]     = 0
				node.in_src_out_pin[1] = 0
			}
		}

		if len(nj.param_name) > 0 {
			node.param_name_len = copy(node.param_name_buf[:], nj.param_name)
		}
		if node.kind == .Texture_Sample && len(nj.tex_path) > 0 {
			_ = _load_node_cpu_texture(&node, nj.tex_path)
		}
		nc.canvas_set_collapsed(&_mat_graph.cv, int(node.id), node.collapsed)
		append(&_mat_graph.nodes, node)
	}
	_mat_graph.next_node_id  = max(doc.next_node_id, max_id + 1)
	_mat_graph.cv.pan        = {doc.pan.x, doc.pan.y}
	_mat_graph.cv.zoom       = clamp(doc.zoom if doc.zoom > 0 else 1.0, 0.25, 2.5)
	_mat_graph.preview_dirty = true
	return true
}

// ─── Undo / Redo ────────────────────────────────────────────────────────────

@(private)
_mat_graph_clear_undo :: proc() {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for s in _mat_graph.undo_stack do delete(s)
	clear(&_mat_graph.undo_stack)
	for s in _mat_graph.redo_stack do delete(s)
	clear(&_mat_graph.redo_stack)
}

@(private)
_mat_graph_push_undo :: proc() {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	snap := mat_graph_serialize_json(runtime.default_allocator())
	if len(snap) == 0 do return
	if len(_mat_graph.undo_stack) > 0 && _mat_graph.undo_stack[len(_mat_graph.undo_stack) - 1] == snap {
		delete(snap)
		return
	}
	append(&_mat_graph.undo_stack, snap)
	if len(_mat_graph.undo_stack) > 48 {
		delete(_mat_graph.undo_stack[0])
		ordered_remove(&_mat_graph.undo_stack, 0)
	}
	for s in _mat_graph.redo_stack do delete(s)
	clear(&_mat_graph.redo_stack)
}

// ─── Focus & Window Activity Queries ────────────────────────────────────────

@(private)
_mat_ed_is_live_this_frame :: proc() -> bool {
	return _mat_ed_focus_frame > 0 && _mat_ed_focus_frame >= gfx.frame_index
}

// Returns true when the Material Studio window is hovered or focused in the active frame.
mat_editor_is_active_this_frame :: proc() -> bool {
	return _mat_ed_is_live_this_frame() && (_mat_ed_window_hovered || _mat_ed_window_focused)
}

mat_editor_has_focus :: proc() -> bool {
	return _mat_ed_is_live_this_frame() && _mat_ed_window_focused
}

mat_editor_is_hovered_now :: proc() -> bool {
	return _mat_ed_is_live_this_frame() && _mat_ed_window_hovered
}

mat_editor_has_duplicable_selection :: proc() -> bool {
	if !_mat_graph.initialized do return false
	sel_ids := _collect_selected_mat_ids(context.temp_allocator)
	for sid in sel_ids {
		if sn := _find_mat_node(sid); sn != nil && sn.kind != .Material_Output {
			return true
		}
	}
	return false
}

mat_editor_can_duplicate :: proc() -> bool {
	if !_mat_graph.initialized do return false
	if im.GetCurrentContext() != nil && im.GetIO().WantTextInput do return false
	if !mat_editor_is_active_this_frame() do return false
	return mat_editor_has_duplicable_selection()
}

mat_editor_can_undo :: proc() -> bool {
	return mat_editor_has_focus() && len(_mat_graph.undo_stack) > 0
}

mat_editor_can_redo :: proc() -> bool {
	return mat_editor_has_focus() && len(_mat_graph.redo_stack) > 0
}

mat_editor_undo :: proc() {
	if len(_mat_graph.undo_stack) == 0 do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	cur := mat_graph_serialize_json(runtime.default_allocator())
	if len(cur) > 0 do append(&_mat_graph.redo_stack, cur)
	target := pop(&_mat_graph.undo_stack)
	_ = mat_graph_deserialize_json(target)
	delete(target)
	_ = _save_mat_graph_to_connected_mat(force_bake = false)
	_record_overwatch("Undo graph edit")
}

mat_editor_redo :: proc() {
	if len(_mat_graph.redo_stack) == 0 do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	cur := mat_graph_serialize_json(runtime.default_allocator())
	if len(cur) > 0 do append(&_mat_graph.undo_stack, cur)
	target := pop(&_mat_graph.redo_stack)
	_ = mat_graph_deserialize_json(target)
	delete(target)
	_ = _save_mat_graph_to_connected_mat(force_bake = false)
	_record_overwatch("Redo graph edit")
}

// ─── Graph Init / Reset / Spawn / Delete / Duplicate ────────────────────────

@(private)
_ensure_mat_graph_init :: proc() {
	if _mat_graph.initialized do return
	_mat_graph.initialized = true
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	nc.canvas_init(&_mat_graph.cv)
	_mat_graph.nodes = make([dynamic]Mat_Graph_Node, 0, 16)
	context.allocator = prev_a

	def_name := "Graph_Custom_Mat"
	_mat_graph.export_len = copy(_mat_graph.export_name[:], def_name)
	_mat_graph.preview_guid = engine.Asset_GUID([16]u8{
		0x4D, 0x41, 0x54, 0x5F, 0x47, 0x52, 0x41, 0x50,
		0x48, 0x5F, 0x50, 0x52, 0x56, 0x00, 0x00, 0x01,
	})
	_reset_default_mat_graph()
}

@(private)
_node_param_name :: proc(n: ^Mat_Graph_Node) -> string {
	if n == nil || n.param_name_len <= 0 do return "CustomParam"
	return string(n.param_name_buf[:n.param_name_len])
}

@(private)
_node_param_vec4_value :: proc(n: Mat_Graph_Node) -> [4]f32 {
	switch n.param_type {
	case .Float_Param:
		return {n.scalar_val, 0, 0, 0}
	case .Bool_Switch:
		return {1.0 if n.param_bool else 0.0, 0, 0, 0}
	case .Vec2_Param:
		return {n.col_a.x, n.col_a.y, 0, 0}
	case .Vec3_Param:
		return {n.col_a.x, n.col_a.y, n.col_a.z, 0}
	case .Vec4_Param:
		return n.col_a
	}
	return n.col_a
}

@(private)
_apply_vec4_to_node_param :: proc(n: ^Mat_Graph_Node, v: [4]f32) {
	if n == nil do return
	switch n.param_type {
	case .Float_Param:
		n.scalar_val = v.x
	case .Bool_Switch:
		n.param_bool = v.x >= 0.5
		n.scalar_val = 1.0 if n.param_bool else 0.0
	case .Vec2_Param:
		n.col_a.x = v.x
		n.col_a.y = v.y
	case .Vec3_Param:
		n.col_a.x = v.x
		n.col_a.y = v.y
		n.col_a.z = v.z
	case .Vec4_Param:
		n.col_a = v
	}
}

@(private)
_spawn_mat_graph_node :: proc(kind: Mat_Graph_Node_Kind, pos: [2]f32, tex_path := "", init_param_type := Mat_Graph_Param_Type.Float_Param, init_param_name := "") -> i32 {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	id := _mat_graph.next_node_id
	_mat_graph.next_node_id += 1

	node := Mat_Graph_Node{
		id                = id,
		kind              = kind,
		pos               = pos,
		uv_scale          = {1.0, 1.0},
		uv_offset         = {0.0, 0.0},
		uv_rot_deg        = 0.0,
		proc_pat          = .Brick_Masonry,
		proc_scale        = 4.0,
		col_a             = {1.0, 1.0, 1.0, 1.0},
		col_b             = {0.90, 0.88, 0.84, 1.0},
		scalar_val        = 1.0,
		clamp_enabled     = false,
		clamp_min         = 0.0,
		clamp_max         = 1.0,
		blend_op          = .Multiply,
		mix_factor        = 0.50,
		contrast_pow      = 1.0,
		brightness        = 0.0,
		swizzle           = .RGBA,
		param_type        = init_param_type,
		param_bool        = true,
		bump_height_ratio = 0.08,
		bump_ref_plane    = 0.50,
		bump_view_dir     = {0.45, 0.35},
		bump_strength     = 2.50,
		fresnel_exp       = 3.00,
		fresnel_base      = 0.04,
		out_shader             = .Lit,
		rough_frost            = 0.25,
		out_metallic           = 0.0,
		out_roughness          = 0.65,
		out_emission_intensity = 0.0,
		out_ao_strength        = 1.0,
		out_alpha_cutoff       = 0.0,
		comment_size           = {360.0, 230.0},
	}
	def_pname := init_param_name
	if len(def_pname) == 0 {
		if kind == .Comment_Box {
			def_pname = "Comment Group"
		} else {
			switch init_param_type {
			case .Float_Param: def_pname = fmt.tprintf("FloatParam_%d", id)
			case .Bool_Switch: def_pname = fmt.tprintf("UseEffect_%d", id)
			case .Vec2_Param:  def_pname = fmt.tprintf("UVParam_%d", id)
			case .Vec3_Param:  def_pname = fmt.tprintf("Vec3Param_%d", id)
			case .Vec4_Param:  def_pname = fmt.tprintf("ColorParam_%d", id)
			}
		}
	}
	node.param_name_len = copy(node.param_name_buf[:], def_pname)

	if kind == .Comment_Box {
		node.col_a = {0.20, 0.36, 0.52, 0.28}
	} else if kind == .Proc_Pattern {
		node.col_a = {0.78, 0.36, 0.28, 1.0}
	} else if kind == .Color_Constant {
		node.col_a = {1.0, 0.82, 0.35, 1.0}
	} else if kind == .Fresnel_Halo {
		node.col_a = {0.22, 0.82, 1.00, 1.0}
	} else if kind == .Named_Param {
		if init_param_type == .Vec2_Param {
			node.col_a = {1.0, 1.0, 0.0, 1.0}
		} else if init_param_type == .Vec3_Param || init_param_type == .Vec4_Param {
			node.col_a = {0.30, 0.85, 1.0, 1.0}
		}
	}
	if kind == .Texture_Sample && len(tex_path) > 0 {
		_ = _load_node_cpu_texture(&node, tex_path)
	}
	append(&_mat_graph.nodes, node)
	_mat_graph.preview_dirty = true
	return id
}

@(private)
_reset_default_mat_graph :: proc() {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	for &n in _mat_graph.nodes {
		if n.cpu_pixels != nil do delete(n.cpu_pixels)
		if n.proc_cache != nil do delete(n.proc_cache)
		if len(n.tex_path) > 0 do delete(n.tex_path)
	}
	clear(&_mat_graph.nodes)
	_clear_mat_selection()
	clear(&_mat_graph.cv.collapsed_ids)
	clear(&_mat_graph.cv.node_sizes)
	_mat_graph.cv.marquee_active = false
	_mat_graph.next_node_id      = 1
	_mat_graph.cv.pan            = {0, 0}
	_mat_graph.cv.zoom           = 1.0

	id_uv  := _spawn_mat_graph_node(.UV_Panner,       {16,  50})
	id_tex := _spawn_mat_graph_node(.Texture_Sample,  {225, 25})
	id_out := _spawn_mat_graph_node(.Material_Output, {470, 25})

	if n_tex := _find_mat_node(id_tex); n_tex != nil {
		n_tex.in_node_id[0] = id_uv
		n_tex.col_a         = {1, 1, 1, 1}
	}
	if n_out := _find_mat_node(id_out); n_out != nil {
		n_out.in_node_id[0] = id_tex
		n_out.col_a         = {1, 1, 1, 1}
	}
	_mat_graph.preview_dirty = true
}

@(private)
_spawn_comment_box_for_selection :: proc(fallback_pos: [2]f32) -> i32 {
	pos := fallback_pos
	sz  := [2]f32{360.0, 230.0}
	sel_ids := _collect_selected_mat_ids(context.temp_allocator)
	if len(sel_ids) > 0 {
		bmin := [2]f32{ 1e9,  1e9}
		bmax := [2]f32{-1e9, -1e9}
		found := false
		for sid in sel_ids {
			if sn := _find_mat_node(sid); sn != nil && sn.kind != .Comment_Box {
				found = true
				csz := _mat_node_card_size(sn^)
				bmin.x = min(bmin.x, sn.pos.x)
				bmin.y = min(bmin.y, sn.pos.y)
				bmax.x = max(bmax.x, sn.pos.x + csz.x)
				bmax.y = max(bmax.y, sn.pos.y + csz.y)
			}
		}
		if found {
			pos = {bmin.x - 24.0, bmin.y - 42.0}
			sz  = {max((bmax.x - bmin.x) + 48.0, 260.0), max((bmax.y - bmin.y) + 64.0, 170.0)}
		}
	}
	cid := _spawn_mat_graph_node(.Comment_Box, pos, "", .Float_Param, "Comment Group")
	if cn := _find_mat_node(cid); cn != nil {
		cn.comment_size = sz
	}
	return cid
}

@(private)
_mat_graph_would_create_cycle :: proc(candidate_src_id, target_dst_id: i32, depth: int = 0) -> bool {
	if candidate_src_id <= 0 || target_dst_id <= 0 || depth > 16 do return false
	if candidate_src_id == target_dst_id do return true
	src_n := _find_mat_node(candidate_src_id)
	if src_n == nil do return false
	for p in 0 ..< MAT_MAX_IN_PINS {
		up_id := src_n.in_node_id[p]
		if up_id > 0 && _mat_graph_would_create_cycle(up_id, target_dst_id, depth + 1) {
			return true
		}
	}
	return false
}

@(private)
_disconnect_mat_node_wires :: proc(node_id: i32) {
	if node_id <= 0 do return
	if n := _find_mat_node(node_id); n != nil {
		for k in 0 ..< MAT_MAX_IN_PINS {
			n.in_node_id[k]     = 0
			n.in_src_out_pin[k] = 0
		}
	}
	for &other in _mat_graph.nodes {
		for k in 0 ..< MAT_MAX_IN_PINS {
			if other.in_node_id[k] == node_id {
				other.in_node_id[k]     = 0
				other.in_src_out_pin[k] = 0
			}
		}
	}
}

@(private)
_delete_mat_node_by_id :: proc(node_id: i32) -> bool {
	if node_id <= 0 do return false
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	for i := 0; i < len(_mat_graph.nodes); i += 1 {
		if _mat_graph.nodes[i].id == node_id && _mat_graph.nodes[i].kind != .Material_Output {
			if _mat_graph.nodes[i].cpu_pixels != nil do delete(_mat_graph.nodes[i].cpu_pixels)
			if _mat_graph.nodes[i].proc_cache != nil do delete(_mat_graph.nodes[i].proc_cache)
			if len(_mat_graph.nodes[i].tex_path) > 0 do delete(_mat_graph.nodes[i].tex_path)
			ordered_remove(&_mat_graph.nodes, i)
			for &other in _mat_graph.nodes {
				for k in 0 ..< MAT_MAX_IN_PINS {
					if other.in_node_id[k] == node_id {
						other.in_node_id[k]     = 0
						other.in_src_out_pin[k] = 0
					}
				}
			}
			_set_mat_node_selected(node_id, false)
			if _mat_graph.cv.collapsed_ids != nil {
				delete_key(&_mat_graph.cv.collapsed_ids, int(node_id))
			}
			if _mat_graph.cv.node_sizes != nil {
				delete_key(&_mat_graph.cv.node_sizes, int(node_id))
			}
			_mat_graph.preview_dirty = true
			return true
		}
	}
	return false
}

@(private)
_duplicate_mat_node :: proc(src_id: i32, offset := [2]f32{36, 36}) -> i32 {
	src := _find_mat_node(src_id)
	if src == nil || src.kind == .Material_Output do return 0
	copy_src := src^
	pname := string(copy_src.param_name_buf[:clamp(copy_src.param_name_len, 0, len(copy_src.param_name_buf))])
	nid := _spawn_mat_graph_node(copy_src.kind, copy_src.pos + offset, "", copy_src.param_type, pname)
	dst := _find_mat_node(nid)
	if dst == nil do return nid
	dst.uv_scale          = copy_src.uv_scale
	dst.uv_offset         = copy_src.uv_offset
	dst.uv_rot_deg        = copy_src.uv_rot_deg
	dst.proc_pat          = copy_src.proc_pat
	dst.proc_scale        = copy_src.proc_scale
	dst.col_a             = copy_src.col_a
	dst.col_b             = copy_src.col_b
	dst.scalar_val        = copy_src.scalar_val
	dst.clamp_enabled     = copy_src.clamp_enabled
	dst.clamp_min         = copy_src.clamp_min
	dst.clamp_max         = copy_src.clamp_max
	dst.blend_op          = copy_src.blend_op
	dst.mix_factor        = copy_src.mix_factor
	dst.contrast_pow      = copy_src.contrast_pow
	dst.brightness        = copy_src.brightness
	dst.swizzle           = copy_src.swizzle
	dst.param_bool        = copy_src.param_bool
	dst.bump_height_ratio = copy_src.bump_height_ratio
	dst.bump_ref_plane    = copy_src.bump_ref_plane
	dst.bump_view_dir     = copy_src.bump_view_dir
	dst.bump_strength     = copy_src.bump_strength
	dst.fresnel_exp       = copy_src.fresnel_exp
	dst.fresnel_base      = copy_src.fresnel_base
	dst.comment_size      = copy_src.comment_size
	dst.collapsed         = _is_mat_node_collapsed(copy_src)
	nc.canvas_set_collapsed(&_mat_graph.cv, int(nid), dst.collapsed)
	if copy_src.kind == .Texture_Sample && len(copy_src.tex_path) > 0 {
		_ = _load_node_cpu_texture(dst, copy_src.tex_path)
	}
	return nid
}

mat_editor_duplicate_selected :: proc(offset := [2]f32{36, 36}) -> int {
	_ensure_mat_graph_init()
	raw_sel := _collect_selected_mat_ids(context.temp_allocator)
	src_ids := make([dynamic]i32, 0, len(raw_sel), context.temp_allocator)
	for sid in raw_sel {
		sn := _find_mat_node(sid)
		if sn == nil || sn.kind == .Material_Output do continue
		append(&src_ids, sid)
	}
	if len(src_ids) == 0 do return 0

	_mat_graph_push_undo()

	id_map := make(map[i32]i32, len(src_ids) * 2, context.temp_allocator)
	new_ids := make([dynamic]i32, 0, len(src_ids), context.temp_allocator)
	for old_id in src_ids {
		new_id := _duplicate_mat_node(old_id, offset)
		if new_id > 0 {
			id_map[old_id] = new_id
			append(&new_ids, new_id)
		}
	}

	// Preserve internal wires connecting nodes within the duplicated selection.
	for old_id in src_ids {
		old_n := _find_mat_node(old_id)
		new_id, ok_new := id_map[old_id]
		if old_n == nil || !ok_new do continue
		new_n := _find_mat_node(new_id)
		if new_n == nil do continue
		for k in 0 ..< MAT_MAX_IN_PINS {
			src_in := old_n.in_node_id[k]
			if src_in > 0 {
				if mapped_src, ok_src := id_map[src_in]; ok_src {
					new_n.in_node_id[k]     = mapped_src
					new_n.in_src_out_pin[k] = old_n.in_src_out_pin[k]
				}
			}
		}
	}

	_clear_mat_selection()
	for nid in new_ids {
		_set_mat_node_selected(nid, true)
	}
	_mat_graph.preview_dirty = true
	_ = _save_mat_graph_to_connected_mat(force_bake = false)
	_record_overwatch(fmt.tprintf("Duplicated %d material graph node(s)", len(new_ids)))
	return len(new_ids)
}

mat_editor_reset_default_graph :: proc() {
	_ensure_mat_graph_init()
	_reset_default_mat_graph()
	_mat_graph_clear_undo()
}

mat_editor_node_count :: proc() -> int {
	_ensure_mat_graph_init()
	return len(_mat_graph.nodes)
}

mat_editor_add_node :: proc(kind: Mat_Graph_Node_Kind, pos: [2]f32) -> i32 {
	_ensure_mat_graph_init()
	id := _spawn_mat_graph_node(kind, pos)
	_record_overwatch(fmt.tprintf("Added %v node (%d)", kind, id))
	return id
}

mat_editor_connect_nodes :: proc(src_id: i32, src_pin: int, dst_id: i32, dst_pin: int) -> bool {
	_ensure_mat_graph_init()
	if _find_mat_node(src_id) == nil do return false
	dst := _find_mat_node(dst_id)
	if dst == nil || dst_pin < 0 || dst_pin >= MAT_MAX_IN_PINS || src_pin < 0 || src_pin >= 6 do return false
	dst.in_node_id[dst_pin]     = src_id
	dst.in_src_out_pin[dst_pin] = u8(src_pin)
	_mat_graph.preview_dirty    = true
	return true
}

mat_editor_select_nodes :: proc(ids: []i32) {
	_ensure_mat_graph_init()
	_clear_mat_selection()
	for id in ids {
		if _find_mat_node(id) != nil {
			_set_mat_node_selected(id, true)
		}
	}
}

mat_editor_selected_node_ids :: proc(alloc := context.temp_allocator) -> []i32 {
	_ensure_mat_graph_init()
	return _collect_selected_mat_ids(alloc)
}

mat_editor_node_input_source :: proc(node_id: i32, pin_idx: int) -> (i32, u8) {
	n := _find_mat_node(node_id)
	if n == nil || pin_idx < 0 || pin_idx >= MAT_MAX_IN_PINS do return 0, 0
	return n.in_node_id[pin_idx], n.in_src_out_pin[pin_idx]
}

connect_material_editor_to_path :: proc(mat_path: string) {
	_ensure_mat_graph_init()
	if mat_path != "" {
		_ = _connect_material_editor_to_mat(mat_path)
	}
}

mat_editor_shutdown :: proc() {
	_mat_sandbox_clear()
	if !_mat_graph.initialized do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	_mat_graph_clear_undo()
	for &n in _mat_graph.nodes {
		if n.cpu_pixels != nil do delete(n.cpu_pixels)
		if n.proc_cache != nil do delete(n.proc_cache)
		if len(n.tex_path) > 0 do delete(n.tex_path)
	}
	delete(_mat_graph.nodes)
	delete(_mat_graph.undo_stack)
	delete(_mat_graph.redo_stack)
	nc.canvas_destroy(&_mat_graph.cv)
	_mat_graph = {}
	_active_mat_path_len = 0
	_pending_mat_disk_flush = false
	_pending_mat_flush_guid = {}
}

// Pure-CPU Material Graph Validator (usable headlessly by unit tests and before GPU shader compile).
mat_graph_validate_nodes :: proc(nodes: []Mat_Graph_Node) -> (ok: bool, err_msg: string) {
	if len(nodes) == 0 do return false, "Material graph is empty"

	out_count := 0
	for i in 0 ..< len(nodes) {
		n := &nodes[i]
		if n.id <= 0 do return false, fmt.tprintf("Invalid node id %d", n.id)
		for j in i + 1 ..< len(nodes) {
			if nodes[j].id == n.id do return false, fmt.tprintf("Duplicate node id %d", n.id)
		}
		if n.kind == .Material_Output do out_count += 1

		finite_check :: #force_inline proc(v: f32) -> bool {
			return !math.is_nan(v) && !math.is_inf(v)
		}
		if !finite_check(n.uv_scale.x) || !finite_check(n.uv_scale.y) || !finite_check(n.scalar_val) ||
		   !finite_check(n.out_metallic) || !finite_check(n.out_roughness) || !finite_check(n.out_emission_intensity) ||
		   !finite_check(n.col_a.r) || !finite_check(n.col_a.g) || !finite_check(n.col_a.b) || !finite_check(n.col_a.a) {
			return false, fmt.tprintf("Node %d has NaN or Inf numeric parameters", n.id)
		}

		if n.kind == .Named_Param {
			pname := string(n.param_name_buf[:clamp(n.param_name_len, 0, len(n.param_name_buf))])
			if len(pname) == 0 do return false, fmt.tprintf("Named_Param node %d has empty name", n.id)
		}

		for k in 0 ..< MAT_MAX_IN_PINS {
			src_id := n.in_node_id[k]
			if src_id == 0 do continue
			if src_id == n.id do return false, fmt.tprintf("Node %d connects to itself on pin %d", n.id, k)
			src_idx := -1
			for j in 0 ..< len(nodes) {
				if nodes[j].id == src_id {
					src_idx = j
					break
				}
			}
			if src_idx < 0 do return false, fmt.tprintf("Node %d references missing source node %d", n.id, src_id)
			max_out := 6 if nodes[src_idx].kind == .Texture_Sample else 1
			if int(n.in_src_out_pin[k]) >= max_out {
				return false, fmt.tprintf("Node %d pin %d references invalid output pin %d on node %d", n.id, k, n.in_src_out_pin[k], src_id)
			}
		}
	}
	if out_count != 1 do return false, fmt.tprintf("Expected exactly 1 Material_Output node, found %d", out_count)

	// 3-color DFS cycle detection (0=unvisited, 1=visiting, 2=done)
	state := make([]u8, len(nodes), context.temp_allocator)
	_dfs_cycle :: proc(idx: int, nodes: []Mat_Graph_Node, state: []u8) -> bool {
		if state[idx] == 1 do return true
		if state[idx] == 2 do return false
		state[idx] = 1
		for k in 0 ..< MAT_MAX_IN_PINS {
			sid := nodes[idx].in_node_id[k]
			if sid <= 0 do continue
			for j in 0 ..< len(nodes) {
				if nodes[j].id == sid {
					if _dfs_cycle(j, nodes, state) do return true
					break
				}
			}
		}
		state[idx] = 2
		return false
	}
	for i in 0 ..< len(nodes) {
		if state[i] == 0 && _dfs_cycle(i, nodes, state) {
			return false, "Cycle detected in Material Graph wires"
		}
	}
	return true, ""
}

mat_editor_validate_current_graph :: proc() -> (ok: bool, err_msg: string) {
	_ensure_mat_graph_init()
	return mat_graph_validate_nodes(_mat_graph.nodes[:])
}
