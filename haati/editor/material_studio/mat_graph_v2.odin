package material_studio

// =============================================================================
// CATALOG-DRIVEN MATERIAL & SHADER GRAPH V2 (`mat_graph_v2.odin`)
// =============================================================================
// Bidirectional `.shader.glsl` <-> `Mat_Graph_V2` engine:
//   - Zero hardcoded 13-enum node uber-struct! Every library node is driven directly
//     by `GLSL_Node_Catalog` (built-in `mat_lib/*.glsl` + user `assets/shaders/lib/*.glsl`).
//   - Hand-written GLSL inside `surface_eval(...)` is preserved 100% verbatim in
//     `.Custom_GLSL_Block` nodes on round-trip.
//   - Strictly enforces the 10-user-sampler budget (`engine.SHADER_USER_MAX_SAMPLERS = 10`,
//     bindings `0..9`; `10..15` reserved for engine GI/shadows/SDF) and GLSL keyword sanitization.
//   - Zero `context.allocator =` mutations (explicit allocators throughout).

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import engine "haati:engine"

Mat_Node_Kind :: enum u8 {
	Surface_Input     = 0, // Exposes uv, vertex_color, world_pos, world_normal, view_dir, time
	Surface_Output    = 1, // Master PBR Surface_Output pins (albedo, alpha, metallic, roughness, ao, normal_ts, normal_strength, emissive, alpha_cutoff)
	Func_Call         = 2, // Dynamic call to ANY function in `GLSL_Node_Catalog`
	Uniform_Param     = 3, // Member of `MaterialUBO` (`set=3, binding=1`), live-tweakable in `.mat` at 0ms
	Sampler_Decl      = 4, // User `sampler2D` binding `0..9` (`set=2`), synced to `Material.texture`/`textures`
	Constant          = 5, // Inline literal (`float`, `vec2`, `vec3`, `vec4`, `int`, `bool`)
	Custom_GLSL_Block = 6, // Arbitrary hand-written GLSL statement(s) preserved verbatim!
	Comment_Box       = 7, // Visual layout frame (stored only in `.mgraph` binary sidecar)
}

Mat_Pin_Ref :: struct {
	node_id: i32,
	pin_idx: i32,
	swizzle: string, // optional channel extract: "", "x", "y", "z", "w", "xy", "rgb", "a"
}

Mat_Pin_Input :: struct {
	name:        string,
	type:        GLSL_Type,
	connected:   bool,
	src:         Mat_Pin_Ref,
	default_val: [4]f32,
	range_min:   f32,
	range_max:   f32,
	has_range:   bool,
}

Mat_Pin_Output :: struct {
	name: string,
	type: GLSL_Type,
}

Mat_Node_V2 :: struct {
	id:              i32,
	kind:            Mat_Node_Kind,
	pos:             [2]f32,
	size:            [2]f32,
	collapsed:       bool,
	title:           string,
	var_name:        string, // GLSL local/uniform/sampler identifier
	func_name:       string, // for `.Func_Call`
	include_file:    string, // for `.Func_Call` (e.g. "mat_lib/math_ops.glsl")
	custom_code:     string, // for `.Custom_GLSL_Block`
	sampler_binding: u32,    // for `.Sampler_Decl` (0..9)
	tex_guid:        engine.Asset_GUID,
	tex_path:        string,
	is_srgb:         bool,
	value_type:      GLSL_Type,
	const_val:       [4]f32,
	param_range_min: f32,
	param_range_max: f32,
	has_range:       bool,
	post_surface:    bool,
	inputs:          [dynamic]Mat_Pin_Input,
	outputs:         [dynamic]Mat_Pin_Output,
}

Mat_Graph_V2 :: struct {
	allocator:          runtime.Allocator,
	shader_name:        string,
	preamble_glsl:      string,
	raw_ubo_glsl:       string,
	post_ubo_glsl:      string,
	next_node_id:       i32,
	pan:                [2]f32,
	zoom:               f32,
	wire_style:         u8,
	preview_mesh:       u8,
	preview_debug_mode: i32,
	unlit:              bool,
	alpha_cutoff:       f32,
	nodes:              [dynamic]Mat_Node_V2,
}

Mat_Sampler_Slot :: struct {
	binding:  u32,
	name:     string,
	tex_guid: engine.Asset_GUID,
	tex_path: string,
}

// Surface_Input output pin indices (matches `Surface_Input` struct fields in `haati_surface.glsl`)
SURF_IN_PIN_UV           :: 0
SURF_IN_PIN_VERTEX_COLOR :: 1
SURF_IN_PIN_WORLD_POS    :: 2
SURF_IN_PIN_WORLD_NORMAL :: 3
SURF_IN_PIN_VIEW_DIR     :: 4
SURF_IN_PIN_TIME         :: 5

// Surface_Output input pin indices (matches `Surface_Output` struct fields in `haati_surface.glsl`)
SURF_OUT_PIN_ALBEDO          :: 0
SURF_OUT_PIN_ALPHA           :: 1
SURF_OUT_PIN_METALLIC        :: 2
SURF_OUT_PIN_ROUGHNESS       :: 3
SURF_OUT_PIN_AO              :: 4
SURF_OUT_PIN_NORMAL_TS       :: 5
SURF_OUT_PIN_NORMAL_STRENGTH :: 6
SURF_OUT_PIN_EMISSIVE        :: 7
SURF_OUT_PIN_ALPHA_CUTOFF    :: 8

@(private = "file")
_SURF_IN_FIELDS := [?]struct{ name: string, type: GLSL_Type }{
	{"uv",           .Vec2},
	{"vertex_color", .Vec4},
	{"world_pos",    .Vec3},
	{"world_normal", .Vec3},
	{"view_dir",     .Vec3},
	{"time",         .Float},
}

@(private = "file")
_SURF_OUT_FIELDS := [?]struct{ name: string, type: GLSL_Type, def: [4]f32, lo, hi: f32, has_r: bool }{
	{"albedo",          .Vec3,  {0.8, 0.8, 0.8, 1.0}, 0,    1,   false},
	{"alpha",           .Float, {1.0, 0,   0,   0  }, 0,    1,   true},
	{"metallic",        .Float, {0.0, 0,   0,   0  }, 0,    1,   true},
	{"roughness",       .Float, {0.55, 0,  0,   0  }, 0.04, 1,   true},
	{"ao",              .Float, {1.0, 0,   0,   0  }, 0,    1,   true},
	{"normal_ts",       .Vec3,  {0.5, 0.5, 1.0, 0  }, 0,    1,   false},
	{"normal_strength", .Float, {1.0, 0,   0,   0  }, 0,    4,   true},
	{"emissive",        .Vec3,  {0.0, 0,   0,   0  }, 0,    64,  false},
	{"alpha_cutoff",    .Float, {0.0, 0,   0,   0  }, 0,    1,   true},
}

// -----------------------------------------------------------------------------
// Lifecycle, Cloning & Construction
// -----------------------------------------------------------------------------

mat_node_v2_destroy :: proc(n: ^Mat_Node_V2, alloc: runtime.Allocator) {
	if n == nil do return
	a := alloc if alloc.procedure != nil else runtime.default_allocator()
	if n.title        != "" do delete(n.title, a)
	if n.var_name     != "" do delete(n.var_name, a)
	if n.func_name    != "" do delete(n.func_name, a)
	if n.include_file != "" do delete(n.include_file, a)
	if n.custom_code  != "" do delete(n.custom_code, a)
	if n.tex_path     != "" do delete(n.tex_path, a)
	for &inp in n.inputs {
		if inp.name        != "" do delete(inp.name, a)
		if inp.src.swizzle != "" do delete(inp.src.swizzle, a)
	}
	delete(n.inputs)
	for &outp in n.outputs {
		if outp.name != "" do delete(outp.name, a)
	}
	delete(n.outputs)
	n^ = {}
}

mat_graph_v2_init :: proc(g: ^Mat_Graph_V2, shader_name := "CustomSurface", alloc := context.allocator) {
	if g == nil do return
	a := alloc if alloc.procedure != nil else runtime.default_allocator()
	g^ = Mat_Graph_V2{
		allocator    = a,
		shader_name  = strings.clone(shader_name != "" ? shader_name : "CustomSurface", a),
		next_node_id = 1,
		zoom         = 1.0,
		nodes        = make([dynamic]Mat_Node_V2, 0, 16, a),
	}
}

mat_graph_v2_destroy :: proc(g: ^Mat_Graph_V2) {
	if g == nil do return
	a := g.allocator if g.allocator.procedure != nil else runtime.default_allocator()
	if g.shader_name   != "" do delete(g.shader_name, a)
	if g.preamble_glsl != "" do delete(g.preamble_glsl, a)
	if g.raw_ubo_glsl  != "" do delete(g.raw_ubo_glsl, a)
	if g.post_ubo_glsl != "" do delete(g.post_ubo_glsl, a)
	for &n in g.nodes {
		mat_node_v2_destroy(&n, a)
	}
	delete(g.nodes)
	g^ = {}
}

mat_graph_v2_clone :: proc(src: ^Mat_Graph_V2, alloc := context.allocator) -> Mat_Graph_V2 {
	if src == nil do return {}
	a := alloc if alloc.procedure != nil else runtime.default_allocator()
	dst := Mat_Graph_V2{
		allocator          = a,
		shader_name        = src.shader_name != "" ? strings.clone(src.shader_name, a) : "",
		preamble_glsl      = src.preamble_glsl != "" ? strings.clone(src.preamble_glsl, a) : "",
		raw_ubo_glsl       = src.raw_ubo_glsl  != "" ? strings.clone(src.raw_ubo_glsl, a)  : "",
		post_ubo_glsl      = src.post_ubo_glsl != "" ? strings.clone(src.post_ubo_glsl, a) : "",
		next_node_id       = src.next_node_id,
		pan                = src.pan,
		zoom               = src.zoom > 0.05 ? src.zoom : 1.0,
		wire_style         = src.wire_style,
		preview_mesh       = src.preview_mesh,
		preview_debug_mode = src.preview_debug_mode,
		unlit              = src.unlit,
		alpha_cutoff       = src.alpha_cutoff,
		nodes              = make([dynamic]Mat_Node_V2, 0, len(src.nodes), a),
	}
	for &sn in src.nodes {
		cn := Mat_Node_V2{
			id              = sn.id,
			kind            = sn.kind,
			pos             = sn.pos,
			size            = sn.size,
			collapsed       = sn.collapsed,
			title           = sn.title        != "" ? strings.clone(sn.title, a)        : "",
			var_name        = sn.var_name     != "" ? strings.clone(sn.var_name, a)     : "",
			func_name       = sn.func_name    != "" ? strings.clone(sn.func_name, a)    : "",
			include_file    = sn.include_file != "" ? strings.clone(sn.include_file, a) : "",
			custom_code     = sn.custom_code  != "" ? strings.clone(sn.custom_code, a)  : "",
			sampler_binding = sn.sampler_binding,
			tex_guid        = sn.tex_guid,
			tex_path        = sn.tex_path     != "" ? strings.clone(sn.tex_path, a)     : "",
			is_srgb         = sn.is_srgb,
			value_type      = sn.value_type,
			const_val       = sn.const_val,
			param_range_min = sn.param_range_min,
			param_range_max = sn.param_range_max,
			has_range       = sn.has_range,
			post_surface    = sn.post_surface,
			inputs          = make([dynamic]Mat_Pin_Input, 0, len(sn.inputs), a),
			outputs         = make([dynamic]Mat_Pin_Output, 0, len(sn.outputs), a),
		}
		for &inp in sn.inputs {
			ci := inp
			ci.name        = inp.name        != "" ? strings.clone(inp.name, a)        : ""
			ci.src.swizzle = inp.src.swizzle != "" ? strings.clone(inp.src.swizzle, a) : ""
			append(&cn.inputs, ci)
		}
		for &outp in sn.outputs {
			co := outp
			co.name = outp.name != "" ? strings.clone(outp.name, a) : ""
			append(&cn.outputs, co)
		}
		append(&dst.nodes, cn)
	}
	return dst
}

mat_graph_v2_find_node :: proc(g: ^Mat_Graph_V2, id: i32) -> ^Mat_Node_V2 {
	if g == nil || id <= 0 do return nil
	for &n in g.nodes {
		if n.id == id do return &n
	}
	return nil
}

mat_graph_v2_find_by_kind :: proc(g: ^Mat_Graph_V2, kind: Mat_Node_Kind) -> ^Mat_Node_V2 {
	if g == nil do return nil
	for &n in g.nodes {
		if n.kind == kind do return &n
	}
	return nil
}

@(private = "file")
_alloc_node_id :: proc(g: ^Mat_Graph_V2) -> i32 {
	if g.next_node_id <= 0 do g.next_node_id = 1
	id := g.next_node_id
	g.next_node_id += 1
	return id
}

mat_graph_v2_add_surface_input :: proc(g: ^Mat_Graph_V2, pos := [2]f32{40, 120}) -> i32 {
	if g == nil do return 0
	a := g.allocator
	id := _alloc_node_id(g)
	n := Mat_Node_V2{
		id       = id,
		kind     = .Surface_Input,
		pos      = pos,
		title    = strings.clone("Surface Input", a),
		var_name = strings.clone("in_surf", a),
		inputs   = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs  = make([dynamic]Mat_Pin_Output, 0, len(_SURF_IN_FIELDS), a),
	}
	for f in _SURF_IN_FIELDS {
		append(&n.outputs, Mat_Pin_Output{name = strings.clone(f.name, a), type = f.type})
	}
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_surface_output :: proc(g: ^Mat_Graph_V2, pos := [2]f32{640, 120}) -> i32 {
	if g == nil do return 0
	a := g.allocator
	id := _alloc_node_id(g)
	n := Mat_Node_V2{
		id       = id,
		kind     = .Surface_Output,
		pos      = pos,
		title    = strings.clone("Surface Output", a),
		var_name = strings.clone("out_surf", a),
		inputs   = make([dynamic]Mat_Pin_Input, 0, len(_SURF_OUT_FIELDS), a),
		outputs  = make([dynamic]Mat_Pin_Output, 0, 0, a),
	}
	for f in _SURF_OUT_FIELDS {
		append(&n.inputs, Mat_Pin_Input{
			name        = strings.clone(f.name, a),
			type        = f.type,
			default_val = f.def,
			range_min   = f.lo,
			range_max   = f.hi,
			has_range   = f.has_r,
		})
	}
	append(&g.nodes, n)
	return id
}

@(private = "file")
_mg_alloc :: #force_inline proc(g: ^Mat_Graph_V2) -> runtime.Allocator {
	if g.allocator.procedure == nil {
		g.allocator = runtime.default_allocator()
	}
	if g.nodes.allocator.procedure == nil {
		g.nodes.allocator = g.allocator
	}
	return g.allocator
}

mat_graph_v2_add_func_node :: proc(g: ^Mat_Graph_V2, tmpl: ^GLSL_Func_Template, pos := [2]f32{320, 160}, var_name := "") -> i32 {
	if g == nil || tmpl == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	vn := var_name != "" ? strings.clone(var_name, a) : fmt.aprintf("v_%s_%d", strings.trim_prefix(tmpl.name, "mat_"), id, allocator = a)
	n := Mat_Node_V2{
		id           = id,
		kind         = .Func_Call,
		pos          = pos,
		title        = strings.clone(tmpl.display_name, a),
		var_name     = vn,
		func_name    = strings.clone(tmpl.name, a),
		include_file = tmpl.include_file != "" ? strings.clone(tmpl.include_file, a) : "",
		value_type   = tmpl.ret_type,
		inputs       = make([dynamic]Mat_Pin_Input, 0, len(tmpl.params), a),
		outputs      = make([dynamic]Mat_Pin_Output, 0, 1, a),
	}
	for p in tmpl.params {
		append(&n.inputs, Mat_Pin_Input{
			name        = strings.clone(p.name, a),
			type        = p.type,
			default_val = p.default_val,
			range_min   = p.range_min,
			range_max   = p.range_max,
			has_range   = p.has_range,
		})
	}
	append(&n.outputs, Mat_Pin_Output{name = strings.clone("out", a), type = tmpl.ret_type})
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_uniform_node :: proc(
	g:        ^Mat_Graph_V2,
	name:     string,
	val_type: GLSL_Type,
	def_val:  [4]f32,
	pos       := [2]f32{120, 320},
	has_range := false,
	r_min:    f32 = 0,
	r_max:    f32 = 1,
) -> i32 {
	if g == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	clean_name := name != "" ? name : fmt.tprintf("param_%d", id)
	n := Mat_Node_V2{
		id              = id,
		kind            = .Uniform_Param,
		pos             = pos,
		title           = strings.clone(clean_name, a),
		var_name        = strings.clone(clean_name, a),
		value_type      = val_type != .Unknown ? val_type : .Float,
		const_val       = def_val,
		param_range_min = r_min,
		param_range_max = r_max,
		has_range       = has_range,
		inputs          = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs         = make([dynamic]Mat_Pin_Output, 0, 1, a),
	}
	append(&n.outputs, Mat_Pin_Output{name = strings.clone("value", a), type = n.value_type})
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_sampler_node :: proc(
	g:        ^Mat_Graph_V2,
	name:     string,
	binding:  u32,
	tex_guid: engine.Asset_GUID = {},
	tex_path: string = "",
	is_srgb:  bool = true,
	pos       := [2]f32{120, 40},
) -> i32 {
	if g == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	sname := name != "" ? name : (binding == 0 ? "tex" : fmt.tprintf("u_tex_%d", binding))
	n := Mat_Node_V2{
		id              = id,
		kind            = .Sampler_Decl,
		pos             = pos,
		title           = strings.clone(sname, a),
		var_name        = strings.clone(sname, a),
		sampler_binding = binding,
		tex_guid        = tex_guid,
		tex_path        = tex_path != "" ? strings.clone(tex_path, a) : "",
		is_srgb         = is_srgb,
		value_type      = .Sampler2D,
		inputs          = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs         = make([dynamic]Mat_Pin_Output, 0, 1, a),
	}
	append(&n.outputs, Mat_Pin_Output{name = strings.clone("sampler", a), type = .Sampler2D})
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_const_node :: proc(g: ^Mat_Graph_V2, val_type: GLSL_Type, val: [4]f32, pos := [2]f32{160, 260}, var_name := "") -> i32 {
	if g == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	vt := val_type != .Unknown ? val_type : .Float
	vn := var_name != "" ? strings.clone(var_name, a) : fmt.aprintf("c_%d", id, allocator = a)
	n := Mat_Node_V2{
		id         = id,
		kind       = .Constant,
		pos        = pos,
		title      = fmt.aprintf("Const %s", glsl_type_name(vt), allocator = a),
		var_name   = vn,
		value_type = vt,
		const_val  = val,
		inputs     = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs    = make([dynamic]Mat_Pin_Output, 0, 1, a),
	}
	append(&n.outputs, Mat_Pin_Output{name = strings.clone("value", a), type = vt})
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_custom_block :: proc(g: ^Mat_Graph_V2, title, glsl_code, out_var: string, out_type: GLSL_Type, pos := [2]f32{360, 260}) -> i32 {
	if g == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	vn := out_var != "" ? strings.clone(out_var, a) : fmt.aprintf("custom_%d", id, allocator = a)
	n := Mat_Node_V2{
		id          = id,
		kind        = .Custom_GLSL_Block,
		pos         = pos,
		title       = strings.clone(title != "" ? title : "Custom GLSL", a),
		var_name    = vn,
		custom_code = strings.clone(glsl_code, a),
		value_type  = out_type != .Unknown ? out_type : .Vec3,
		inputs      = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs     = make([dynamic]Mat_Pin_Output, 0, 1, a),
	}
	if out_var != "" {
		append(&n.outputs, Mat_Pin_Output{name = strings.clone(out_var, a), type = n.value_type})
	}
	append(&g.nodes, n)
	return id
}

mat_graph_v2_add_comment_box :: proc(g: ^Mat_Graph_V2, title: string, pos := [2]f32{80, 80}, size := [2]f32{340, 220}, color := [4]f32{0.22, 0.42, 0.72, 0.25}) -> i32 {
	if g == nil do return 0
	a := _mg_alloc(g)
	id := _alloc_node_id(g)
	n := Mat_Node_V2{
		id        = id,
		kind      = .Comment_Box,
		pos       = pos,
		size      = {max(size.x, 120), max(size.y, 80)},
		title     = strings.clone(title != "" ? title : "Comment", a),
		const_val = color,
		inputs    = make([dynamic]Mat_Pin_Input, 0, 0, a),
		outputs   = make([dynamic]Mat_Pin_Output, 0, 0, a),
	}
	append(&g.nodes, n)
	return id
}

mat_graph_v2_can_connect :: proc(g: ^Mat_Graph_V2, src_id, src_pin, dst_id, dst_pin: i32) -> bool {
	if g == nil || src_id == dst_id do return false
	sn := mat_graph_v2_find_node(g, src_id)
	dn := mat_graph_v2_find_node(g, dst_id)
	if sn == nil || dn == nil do return false
	if int(src_pin) < 0 || int(src_pin) >= len(sn.outputs) do return false
	if int(dst_pin) < 0 || int(dst_pin) >= len(dn.inputs) do return false
	if !glsl_types_compatible(sn.outputs[src_pin].type, dn.inputs[dst_pin].type) do return false
	if _mat_v2_is_ancestor(g, dst_id, src_id) do return false
	return true
}

mat_graph_v2_connect :: proc(g: ^Mat_Graph_V2, src_id, src_pin, dst_id, dst_pin: i32, swizzle := "") -> bool {
	if !mat_graph_v2_can_connect(g, src_id, src_pin, dst_id, dst_pin) do return false
	dn := mat_graph_v2_find_node(g, dst_id)
	if dn == nil do return false

	inp := &dn.inputs[dst_pin]
	if inp.src.swizzle != "" {
		delete(inp.src.swizzle, g.allocator)
	}
	inp.connected = true
	inp.src = Mat_Pin_Ref{
		node_id = src_id,
		pin_idx = src_pin,
		swizzle = swizzle != "" ? strings.clone(swizzle, g.allocator) : "",
	}
	return true
}

mat_graph_v2_disconnect :: proc(g: ^Mat_Graph_V2, dst_id, dst_pin: i32) {
	dn := mat_graph_v2_find_node(g, dst_id)
	if dn == nil || int(dst_pin) < 0 || int(dst_pin) >= len(dn.inputs) do return
	inp := &dn.inputs[dst_pin]
	if inp.src.swizzle != "" {
		delete(inp.src.swizzle, g.allocator)
	}
	inp.connected = false
	inp.src = {}
}

mat_graph_v2_remove_node :: proc(g: ^Mat_Graph_V2, id: i32) -> bool {
	if g == nil || id <= 0 do return false
	idx := -1
	for &n, i in g.nodes {
		if n.id == id {
			if n.kind == .Surface_Input || n.kind == .Surface_Output do return false
			idx = i
			break
		}
	}
	if idx < 0 do return false
	for &n in g.nodes {
		for &inp in n.inputs {
			if inp.connected && inp.src.node_id == id {
				if inp.src.swizzle != "" do delete(inp.src.swizzle, g.allocator)
				inp.connected = false
				inp.src = {}
			}
		}
	}
	mat_node_v2_destroy(&g.nodes[idx], g.allocator)
	ordered_remove(&g.nodes, idx)
	return true
}

@(private = "file")
_mat_v2_is_ancestor :: proc(g: ^Mat_Graph_V2, candidate_anc, start_id: i32) -> bool {
	visited := make(map[i32]bool, len(g.nodes), context.temp_allocator)
	stack   := make([dynamic]i32, 0, len(g.nodes), context.temp_allocator)
	append(&stack, start_id)
	for len(stack) > 0 {
		cid := pop(&stack)
		if cid == candidate_anc do return true
		if visited[cid] do continue
		visited[cid] = true
		if n := mat_graph_v2_find_node(g, cid); n != nil {
			for &inp in n.inputs {
				if inp.connected && inp.src.node_id > 0 && !visited[inp.src.node_id] {
					append(&stack, inp.src.node_id)
				}
			}
		}
	}
	return false
}

// Seeds a clean default PBR Shader Graph (`Surface_Input` + `tex` + `mat_sample_color` + `Tint` param -> `Surface_Output`).
mat_graph_v2_make_default :: proc(g: ^Mat_Graph_V2, cat: ^GLSL_Node_Catalog, shader_name := "StandardPBR", alloc := context.allocator) {
	mat_graph_v2_destroy(g)
	mat_graph_v2_init(g, shader_name, alloc)

	in_id  := mat_graph_v2_add_surface_input(g, {40, 120})
	tex_id := mat_graph_v2_add_sampler_node(g, "tex", 0, {}, "", true, {40, 20})
	tnt_id := mat_graph_v2_add_uniform_node(g, "base_tint", .Vec4, {1, 1, 1, 1}, {40, 340})
	out_id := mat_graph_v2_add_surface_output(g, {680, 120})

	smp_tmpl, has_smp := glsl_catalog_find(cat, "mat_sample_color")
	mul_tmpl, has_mul := glsl_catalog_find(cat, "mat_mul3")
	if has_smp && has_mul {
		smp_id := mat_graph_v2_add_func_node(g, smp_tmpl, {260, 60}, "base_sample")
		mul_id := mat_graph_v2_add_func_node(g, mul_tmpl, {470, 100}, "tinted_albedo")
		_ = mat_graph_v2_connect(g, tex_id, 0, smp_id, 0)
		_ = mat_graph_v2_connect(g, in_id, SURF_IN_PIN_UV, smp_id, 1)
		_ = mat_graph_v2_connect(g, smp_id, 0, mul_id, 0, "rgb")
		_ = mat_graph_v2_connect(g, tnt_id, 0, mul_id, 1, "rgb")
		_ = mat_graph_v2_connect(g, mul_id, 0, out_id, SURF_OUT_PIN_ALBEDO)
		_ = mat_graph_v2_connect(g, smp_id, 0, out_id, SURF_OUT_PIN_ALPHA, "a")
	} else {
		_ = mat_graph_v2_connect(g, tnt_id, 0, out_id, SURF_OUT_PIN_ALBEDO, "rgb")
	}
}

// -----------------------------------------------------------------------------
// Stable Layout Keys & Layout Transfer (preserves `(x, y)` across GLSL edits)
// -----------------------------------------------------------------------------

mat_node_v2_stable_key :: proc(n: ^Mat_Node_V2, alloc := context.temp_allocator) -> string {
	if n == nil do return ""
	switch n.kind {
	case .Surface_Input:     return strings.clone("surf_in", alloc)
	case .Surface_Output:    return strings.clone("surf_out", alloc)
	case .Uniform_Param:     return fmt.aprintf("ubo:%s", n.var_name, allocator = alloc)
	case .Sampler_Decl:      return fmt.aprintf("smp:%s", n.var_name, allocator = alloc)
	case .Func_Call:         return fmt.aprintf("fn:%s:%s", n.var_name, n.func_name, allocator = alloc)
	case .Constant:          return fmt.aprintf("const:%s", n.var_name, allocator = alloc)
	case .Custom_GLSL_Block: return fmt.aprintf("glsl:%s", n.var_name, allocator = alloc)
	case .Comment_Box:       return fmt.aprintf("comment:%s", n.title, allocator = alloc)
	}
	return fmt.aprintf("node:%d", n.id, allocator = alloc)
}

// Transfers node `(x, y)`, collapsed flags, canvas pan/zoom, and comment boxes from `prev` into `dst`.
mat_v2_transfer_layout :: proc(dst, prev: ^Mat_Graph_V2) -> int {
	if dst == nil || prev == nil do return 0
	dst.pan                = prev.pan
	dst.zoom               = prev.zoom > 0.05 ? prev.zoom : 1.0
	dst.wire_style         = prev.wire_style
	dst.preview_mesh       = prev.preview_mesh
	dst.preview_debug_mode = prev.preview_debug_mode

	Layout_Snap :: struct {
		pos:              [2]f32,
		collapsed:        bool,
		has_sampler_meta: bool,
		tex_guid:         engine.Asset_GUID,
		tex_path:         string,
		is_srgb:          bool,
	}
	by_key     := make(map[string]Layout_Snap, len(prev.nodes), context.temp_allocator)
	by_var     := make(map[string]Layout_Snap, len(prev.nodes), context.temp_allocator)
	by_binding := make(map[u32]Layout_Snap, 8, context.temp_allocator)
	for &pn in prev.nodes {
		if pn.kind == .Comment_Box do continue
		ls := Layout_Snap{
			pos              = pn.pos,
			collapsed        = pn.collapsed,
			has_sampler_meta = pn.kind == .Sampler_Decl,
			tex_guid         = pn.tex_guid,
			tex_path         = pn.tex_path,
			is_srgb          = pn.is_srgb,
		}
		by_key[mat_node_v2_stable_key(&pn, context.temp_allocator)] = ls
		if pn.var_name != "" do by_var[pn.var_name] = ls
		if pn.kind == .Sampler_Decl do by_binding[pn.sampler_binding] = ls
	}

	dst_a := _mg_alloc(dst)
	transferred := 0
	for &dn in dst.nodes {
		if dn.kind == .Comment_Box do continue
		k := mat_node_v2_stable_key(&dn, context.temp_allocator)
		ls: Layout_Snap
		matched := false
		if s, hit := by_key[k]; hit {
			ls = s
			matched = true
		} else if dn.var_name != "" {
			if s2, hit2 := by_var[dn.var_name]; hit2 {
				ls = s2
				matched = true
			}
		}
		if matched {
			dn.pos       = ls.pos
			dn.collapsed = ls.collapsed
			transferred += 1
		}
		if dn.kind == .Sampler_Decl && engine.asset_guid_is_empty(dn.tex_guid) {
			sm := ls
			have_sm := matched && ls.has_sampler_meta
			if !have_sm {
				if sb, bhit := by_binding[dn.sampler_binding]; bhit && sb.has_sampler_meta {
					sm = sb
					have_sm = true
				}
			}
			if have_sm {
				dn.tex_guid = sm.tex_guid
				dn.is_srgb  = sm.is_srgb
				if dn.tex_path != "" do delete(dn.tex_path, dst_a)
				dn.tex_path = sm.tex_path != "" ? strings.clone(sm.tex_path, dst_a) : ""
			}
		}
	}

	// Preserve existing comment boxes if `dst` doesn't already have them
	has_comments := false
	for &dn in dst.nodes {
		if dn.kind == .Comment_Box { has_comments = true; break }
	}
	if !has_comments {
		for &pn in prev.nodes {
			if pn.kind == .Comment_Box {
				_ = mat_graph_v2_add_comment_box(dst, pn.title, pn.pos, pn.size, pn.const_val)
			}
		}
	}
	return transferred
}

// -----------------------------------------------------------------------------
// GLSL Identifier Sanitizer & Sampler Budget Validator (`0..9`)
// -----------------------------------------------------------------------------

mat_v2_sanitize_glsl_ident :: proc(raw: string, fallback_id: i32, used: ^map[string]bool, alloc := context.temp_allocator, extra_reserved: ^map[string]bool = nil) -> string {
	sb := strings.builder_make(0, max(len(raw) + 8, 16), context.temp_allocator)
	if len(raw) == 0 {
		fmt.sbprintf(&sb, "p_param_%d", fallback_id)
	} else {
		first := raw[0]
		if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || first == '_') {
			strings.write_string(&sb, "p_")
		}
		for i in 0 ..< len(raw) {
			c := raw[i]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
				strings.write_byte(&sb, c)
			} else {
				strings.write_byte(&sb, '_')
			}
		}
	}
	base := strings.to_string(sb)
	reserved := [?]string{
		"sample", "layout", "uniform", "in", "out", "inout", "const", "void", "bool", "int", "uint",
		"float", "double", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4",
		"bvec2", "bvec3", "bvec4", "mat2", "mat3", "mat4", "sampler2D", "struct", "return", "discard",
		"if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue",
		"main", "surface_eval", "in_surf", "out_surf", "out_color", "out_albedo", "frag_uv", "frag_color",
		"frag_normal", "frag_world_pos", "texture", "mix", "clamp", "pow", "dot", "cross", "normalize",
	}
	is_res := false
	for r in reserved {
		if base == r {
			is_res = true
			break
		}
	}
	cand := is_res ? fmt.tprintf("p_%s", base) : base
	if used != nil {
		final := cand
		suffix := 2
		for (final in used^) || (extra_reserved != nil && (final in extra_reserved^)) {
			final = fmt.tprintf("%s_%d", cand, suffix)
			suffix += 1
		}
		used^[strings.clone(final, context.temp_allocator)] = true
		return strings.clone(final, alloc)
	}
	return strings.clone(cand, alloc)
}

mat_v2_collect_sampler_slots :: proc(g: ^Mat_Graph_V2, alloc := context.temp_allocator) -> (slots: []Mat_Sampler_Slot, ok: bool, err: string) {
	if g == nil do return nil, false, strings.clone("Nil graph", alloc)
	list := make([dynamic]Mat_Sampler_Slot, 0, 8, alloc)
	used_bindings := make(map[u32]bool, 16, context.temp_allocator)
	used_names    := make(map[string]bool, 16, context.temp_allocator)

	// Reassign/validate unique user sampler bindings in `0..engine.SHADER_USER_MAX_SAMPLERS - 1` (0..9).
	for &n in g.nodes {
		if n.kind != .Sampler_Decl do continue
		if u32(len(list)) >= engine.SHADER_USER_MAX_SAMPLERS {
			for s in list {
				delete(s.name, alloc)
				if s.tex_path != "" do delete(s.tex_path, alloc)
			}
			delete(list)
			return nil, false, fmt.aprintf(
				"Shader exceeds maximum %d user sampler2D bindings (slots 0..%d; 10..15 reserved for engine GI/shadows)",
				engine.SHADER_USER_MAX_SAMPLERS, engine.SHADER_USER_MAX_SAMPLERS - 1,
				allocator = alloc,
			)
		}
		b := n.sampler_binding
		if b >= engine.SHADER_USER_MAX_SAMPLERS || (b in used_bindings) {
			for cand in u32(0) ..< engine.SHADER_USER_MAX_SAMPLERS {
				if !(cand in used_bindings) {
					b = cand
					break
				}
			}
		}
		used_bindings[b] = true
		sname := mat_v2_sanitize_glsl_ident(n.var_name != "" ? n.var_name : (b == 0 ? "tex" : fmt.tprintf("u_tex_%d", b)), n.id, &used_names, alloc)
		append(&list, Mat_Sampler_Slot{
			binding  = b,
			name     = sname,
			tex_guid = n.tex_guid,
			tex_path = n.tex_path != "" ? strings.clone(n.tex_path, alloc) : "",
		})
	}
	return list[:], true, ""
}

// -----------------------------------------------------------------------------
// GLSL Emitter (`Mat_Graph_V2` -> Clean `.shader.glsl`)
// -----------------------------------------------------------------------------

@(private = "file")
_fmt_f32_glsl :: proc(v: f32) -> string {
	c := (math.is_nan(v) || math.is_inf(v)) ? f32(0) : v
	if c == 0 do return "0.0"
	s := fmt.tprintf("%.7g", c)
	if strings.index_byte(s, '.') < 0 && strings.index_byte(s, 'e') < 0 && strings.index_byte(s, 'E') < 0 {
		return fmt.tprintf("%s.0", s)
	}
	return s
}

@(private = "file")
_fmt_glsl_literal :: proc(t: GLSL_Type, v: [4]f32) -> string {
	switch t {
	case .Float: return _fmt_f32_glsl(v[0])
	case .Vec2:  return fmt.tprintf("vec2(%s, %s)", _fmt_f32_glsl(v[0]), _fmt_f32_glsl(v[1]))
	case .Vec3:  return fmt.tprintf("vec3(%s, %s, %s)", _fmt_f32_glsl(v[0]), _fmt_f32_glsl(v[1]), _fmt_f32_glsl(v[2]))
	case .Vec4:  return fmt.tprintf("vec4(%s, %s, %s, %s)", _fmt_f32_glsl(v[0]), _fmt_f32_glsl(v[1]), _fmt_f32_glsl(v[2]), _fmt_f32_glsl(v[3]))
	case .Int:   return fmt.tprintf("%d", i32(math.round(v[0])))
	case .UInt:  return fmt.tprintf("%du", u32(max(math.round(v[0]), 0)))
	case .Bool:  return v[0] >= 0.5 ? "true" : "false"
	case .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		return "0.0"
	}
	return "0.0"
}

@(private = "file")
_swizzle_result_type :: proc(base_t: GLSL_Type, swz: string) -> GLSL_Type {
	if swz == "" do return base_t
	switch len(swz) {
	case 1: return .Float
	case 2: return .Vec2
	case 3: return .Vec3
	case 4: return .Vec4
	}
	return base_t
}

@(private = "file")
_coerce_glsl_expr :: proc(expr: string, src_t, dst_t: GLSL_Type) -> string {
	if src_t == dst_t do return expr
	switch dst_t {
	case .Float:
		switch src_t {
		case .Vec2, .Vec3, .Vec4: return fmt.tprintf("(%s).x", expr)
		case .Int, .UInt:         return fmt.tprintf("float(%s)", expr)
		case .Bool:               return fmt.tprintf("((%s) ? 1.0 : 0.0)", expr)
		case .Float, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Vec2:
		switch src_t {
		case .Float:      return fmt.tprintf("vec2(%s)", expr)
		case .Vec3, .Vec4: return fmt.tprintf("(%s).xy", expr)
		case .Int, .UInt: return fmt.tprintf("vec2(float(%s))", expr)
		case .Bool:       return fmt.tprintf("vec2((%s) ? 1.0 : 0.0)", expr)
		case .Vec2, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Vec3:
		switch src_t {
		case .Float:      return fmt.tprintf("vec3(%s)", expr)
		case .Vec2:       return fmt.tprintf("vec3(%s, 0.0)", expr)
		case .Vec4:       return fmt.tprintf("(%s).rgb", expr)
		case .Int, .UInt: return fmt.tprintf("vec3(float(%s))", expr)
		case .Bool:       return fmt.tprintf("vec3((%s) ? 1.0 : 0.0)", expr)
		case .Vec3, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Vec4:
		switch src_t {
		case .Float:      return fmt.tprintf("vec4(vec3(%s), 1.0)", expr)
		case .Vec2:       return fmt.tprintf("vec4(%s, 0.0, 1.0)", expr)
		case .Vec3:       return fmt.tprintf("vec4(%s, 1.0)", expr)
		case .Int, .UInt: return fmt.tprintf("vec4(vec3(float(%s)), 1.0)", expr)
		case .Bool:       return fmt.tprintf("vec4(vec3((%s) ? 1.0 : 0.0), 1.0)", expr)
		case .Vec4, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Int:
		switch src_t {
		case .Float:              return fmt.tprintf("int(%s)", expr)
		case .Vec2, .Vec3, .Vec4: return fmt.tprintf("int((%s).x)", expr)
		case .UInt:               return fmt.tprintf("int(%s)", expr)
		case .Bool:               return fmt.tprintf("((%s) ? 1 : 0)", expr)
		case .Int, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .UInt:
		switch src_t {
		case .Float:              return fmt.tprintf("uint(max(%s, 0.0))", expr)
		case .Int:                return fmt.tprintf("uint(max(%s, 0))", expr)
		case .Vec2, .Vec3, .Vec4: return fmt.tprintf("uint(max((%s).x, 0.0))", expr)
		case .Bool:               return fmt.tprintf("((%s) ? 1u : 0u)", expr)
		case .UInt, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Bool:
		switch src_t {
		case .Float:              return fmt.tprintf("((%s) >= 0.5)", expr)
		case .Int, .UInt:         return fmt.tprintf("((%s) != 0)", expr)
		case .Vec2, .Vec3, .Vec4: return fmt.tprintf("((%s).x >= 0.5)", expr)
		case .Bool, .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
		}
	case .Sampler2D, .Surface_Input, .Surface_Output, .Unknown:
	}
	return expr
}

// Single canonical identifier + sampler-slot assignment pass shared by `mat_v2_emit_glsl`,
// sync/async Material Studio saves, and live 3D preview UBO packing so sampler bindings and
// collision-suffixed UBO field names NEVER drift between GLSL and `.mat` metadata.
mat_v2_build_node_idents :: proc(
	g:     ^Mat_Graph_V2,
	alloc := context.temp_allocator,
) -> (
	slots:                []Mat_Sampler_Slot,
	node_ident:           map[i32]string,
	sampler_slot_by_node: map[i32]u32,
	ok:                   bool,
	err:                  string,
) {
	if g == nil do return nil, nil, nil, false, strings.clone("Nil graph", alloc)
	slots, ok, err = mat_v2_collect_sampler_slots(g, alloc)
	if !ok do return nil, nil, nil, false, err

	used_idents := make(map[string]bool, len(g.nodes) * 2 + len(slots) + 6, context.temp_allocator)
	used_idents["haati_ubo"] = true
	// Pre-seed every sampler slot's canonical GLSL identifier (plus default `tex` when 0 samplers
	// are declared) BEFORE iterating `g.nodes` so uniforms/constants/calls/blocks never collide with samplers!
	if len(slots) == 0 {
		used_idents["tex"] = true
	} else {
		for sl in slots {
			if sl.name != "" do used_idents[sl.name] = true
		}
	}
	block_locals := make(map[string]bool, len(g.nodes) + 4, context.temp_allocator)
	for &n in g.nodes {
		if n.kind != .Custom_GLSL_Block || len(n.custom_code) == 0 do continue
		for id_w in _glsl_collect_block_defs_and_writes(n.custom_code, context.temp_allocator, include_mutations = false) {
			if id_w != "" && id_w != n.var_name && id_w != "out_surf" && id_w != "in_surf" {
				block_locals[id_w] = true
			}
		}
	}
	raw_ubo_names: map[string]bool
	if g.raw_ubo_glsl != "" {
		raw_ubo_names = make(map[string]bool, 16, context.temp_allocator)
		for decl_nm in _glsl_collect_block_defs_and_writes(g.raw_ubo_glsl, context.temp_allocator, include_mutations = false) {
			raw_ubo_names[decl_nm] = true
		}
	}
	node_ident = make(map[i32]string, len(g.nodes), alloc)
	sampler_slot_by_node = make(map[i32]u32, len(slots), alloc)
	slot_cursor := 0
	for &n in g.nodes {
		#partial switch n.kind {
		case .Sampler_Decl:
			if slot_cursor < len(slots) {
				node_ident[n.id] = slots[slot_cursor].name
				sampler_slot_by_node[n.id] = slots[slot_cursor].binding
				slot_cursor += 1
			}
		case .Uniform_Param:
			if n.var_name != "" && raw_ubo_names[n.var_name] {
				// Preserved `#ifdef` UBO members live inside `haati_ubo.<var_name>` namespace
				// and must keep their verbatim member name even if a global sampler shares the name.
				node_ident[n.id] = strings.clone(n.var_name, alloc)
			} else {
				node_ident[n.id] = mat_v2_sanitize_glsl_ident(n.var_name, n.id, &used_idents, alloc)
			}
		case .Func_Call, .Constant, .Custom_GLSL_Block:
			node_ident[n.id] = mat_v2_sanitize_glsl_ident(n.var_name, n.id, &used_idents, alloc, &block_locals)
		}
	}
	return slots, node_ident, sampler_slot_by_node, true, ""
}

// Collects primary texture, extra sampler bindings, and UBO properties using the EXACT
// canonical GLSL identifiers emitted by `mat_v2_emit_glsl`.
mat_v2_collect_mat_bindings :: proc(
	g:     ^Mat_Graph_V2,
	alloc := context.temp_allocator,
) -> (
	has_primary_tex: bool,
	primary_tex:     engine.Asset_GUID,
	textures:        []engine.Material_Texture,
	properties:      []engine.Material_Property,
	ok:              bool,
) {
	slots, node_ident, _, id_ok, _ := mat_v2_build_node_idents(g, context.temp_allocator)
	if !id_ok do return false, {}, nil, nil, false
	tex_list := make([dynamic]engine.Material_Texture, 0, len(slots), alloc)
	for sl in slots {
		if sl.binding == 0 {
			has_primary_tex = true
			primary_tex = sl.tex_guid
		} else {
			append(&tex_list, engine.Material_Texture{
				name    = strings.clone(sl.name, alloc),
				texture = sl.tex_guid,
			})
		}
	}
	prop_list := make([dynamic]engine.Material_Property, 0, 8, alloc)
	for &n in g.nodes {
		if n.kind != .Uniform_Param do continue
		if uname, has := node_ident[n.id]; has && uname != "" {
			append(&prop_list, engine.Material_Property{
				name  = strings.clone(uname, alloc),
				value = n.const_val,
			})
		}
	}
	return has_primary_tex, primary_tex, tex_list[:], prop_list[:], true
}

// Normalizes raw `bool`/`int`/`uint` field declarations inside preserved `#ifdef` MaterialUBO blocks
// to float-packed `float <name>; // @type(...)` so emitted `haati_ubo` casts & CPU `[4]f32` packing match 1:1.
@(private = "file")
_glsl_normalize_raw_ubo_line :: proc(raw_ln: string, alloc := context.temp_allocator) -> string {
	tr_all := strings.trim_space(raw_ln)
	if tr_all == "" || strings.has_prefix(tr_all, "#") || strings.has_prefix(tr_all, "//") {
		return raw_ln
	}
	indent_n := 0
	for indent_n < len(raw_ln) && (raw_ln[indent_n] == ' ' || raw_ln[indent_n] == '\t') {
		indent_n += 1
	}
	ws := raw_ln[:indent_n]
	code_part := raw_ln[indent_n:]
	cmt_part := ""
	if sl := strings.index(code_part, "//"); sl >= 0 {
		cmt_part = strings.trim_space(code_part[sl:])
		code_part = strings.trim_right_space(code_part[:sl])
	}
	decls := strings.split(code_part, ";", context.temp_allocator)
	any_rew := false
	for raw_d in decls {
		d := strings.trim_space(raw_d)
		if strings.has_prefix(d, "bool ") || strings.has_prefix(d, "bool\t") ||
		   strings.has_prefix(d, "int ")  || strings.has_prefix(d, "int\t")  ||
		   strings.has_prefix(d, "uint ") || strings.has_prefix(d, "uint\t") {
			any_rew = true
			break
		}
	}
	if !any_rew do return raw_ln
	sb := strings.builder_make(0, len(raw_ln) + 32, alloc)
	emitted := 0
	for raw_d in decls {
		d := strings.trim_space(raw_d)
		if d == "" do continue
		if emitted > 0 do strings.write_byte(&sb, '\n')
		tag := ""
		rest := d
		if strings.has_prefix(d, "bool ") || strings.has_prefix(d, "bool\t") {
			tag = "bool"
			rest = strings.trim_space(d[4:])
		} else if strings.has_prefix(d, "int ") || strings.has_prefix(d, "int\t") {
			tag = "int"
			rest = strings.trim_space(d[3:])
		} else if strings.has_prefix(d, "uint ") || strings.has_prefix(d, "uint\t") {
			tag = "uint"
			rest = strings.trim_space(d[4:])
		}
		if tag != "" {
			fmt.sbprintf(&sb, "%sfloat %s;", ws, rest)
			if cmt_part != "" && emitted == 0 {
				if strings.contains(cmt_part, "@type(") {
					fmt.sbprintf(&sb, " %s", cmt_part)
				} else {
					fmt.sbprintf(&sb, " %s @type(%s)", cmt_part, tag)
				}
			} else {
				fmt.sbprintf(&sb, " // @type(%s)", tag)
			}
		} else {
			fmt.sbprintf(&sb, "%s%s;", ws, d)
			if cmt_part != "" && emitted == 0 {
				fmt.sbprintf(&sb, " %s", cmt_part)
			}
		}
		emitted += 1
	}
	return strings.to_string(sb)
}

// Extracts local variable names declared (`vec3 col;`, `float a, b = 1.0;`) or mutated
// (`col = ...;`, `col *= 0.5;`, `col.rgb += ...;`, `++i;`, `i++;`) inside a `Custom_GLSL_Block`
// so topological ordering preserves imperative declaration & mutation semantics verbatim.
@(private = "file")
_glsl_collect_block_defs_and_writes :: proc(code: string, alloc := context.temp_allocator, include_mutations := true) -> []string {
	if len(code) == 0 do return nil
	is_id0 :: #force_inline proc(c: byte) -> bool {
		return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
	}
	is_id :: #force_inline proc(c: byte) -> bool {
		return is_id0(c) || (c >= '0' && c <= '9')
	}
	is_decl_type :: proc(tok: string) -> bool {
		switch tok {
		case "float", "double", "int", "uint", "bool",
		     "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4",
		     "uvec2", "uvec3", "uvec4", "bvec2", "bvec3", "bvec4",
		     "mat2", "mat3", "mat4":
			return true
		}
		return false
	}
	is_kw :: proc(tok: string) -> bool {
		switch tok {
		case "if", "else", "for", "while", "do", "switch", "case", "default",
		     "break", "continue", "return", "discard", "const", "in", "out", "inout",
		     "true", "false", "out_surf", "in_surf":
			return true
		}
		return false
	}

	out := make([dynamic]string, 0, 8, alloc)
	seen := make(map[string]bool, 8, context.temp_allocator)
	add_id :: proc(out: ^[dynamic]string, seen: ^map[string]bool, tok: string) {
		if tok == "" || (tok in seen^) do return
		seen^[tok] = true
		append(out, tok)
	}

	n := len(code)
	i := 0
	prev_tok := ""
	decl_active := false
	decl_paren_depth := 0
	for i < n {
		c := code[i]
		// Skip comments
		if c == '/' && i + 1 < n && code[i + 1] == '/' {
			for i < n && code[i] != '\n' do i += 1
			continue
		}
		if c == '/' && i + 1 < n && code[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(code[i] == '*' && code[i + 1] == '/') do i += 1
			if i + 1 < n do i += 2
			continue
		}
		// Handle preprocessor directives (`#define MACRO ...`) and skip macro body (including `\` continuations)
		if c == '#' {
			j := i + 1
			for j < n && (code[j] == ' ' || code[j] == '\t') do j += 1
			ds := j
			for j < n && is_id(code[j]) do j += 1
			if code[ds:j] == "define" {
				for j < n && (code[j] == ' ' || code[j] == '\t') do j += 1
				if j < n && is_id0(code[j]) {
					ms := j
					for j < n && is_id(code[j]) do j += 1
					add_id(&out, &seen, code[ms:j])
				}
			}
			// Advance to end of logical preprocessor line (spanning trailing `\` continuations)
			for j < n {
				for j < n && code[j] != '\n' do j += 1
				k := j - 1
				for k >= i && (code[k] == '\r' || code[k] == ' ' || code[k] == '\t') do k -= 1
				cont := (k >= i && code[k] == '\\')
				if j < n do j += 1
				if !cont do break
			}
			i = j
			decl_active = false
			decl_paren_depth = 0
			prev_tok = ""
			continue
		}
		// Skip whitespace
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			i += 1
			continue
		}
		if c == ';' {
			decl_active = false
			decl_paren_depth = 0
			prev_tok = ""
			i += 1
			continue
		}
		if c == '(' || c == '[' {
			decl_paren_depth += 1
			prev_tok = ""
			i += 1
			continue
		}
		if c == ')' || c == ']' {
			if decl_paren_depth > 0 do decl_paren_depth -= 1
			prev_tok = ""
			i += 1
			continue
		}
		if c == '{' || c == '}' {
			decl_active = false
			decl_paren_depth = 0
			prev_tok = ""
			i += 1
			continue
		}
		// Prefix `++ident` / `--ident`
		if (c == '+' || c == '-') && i + 1 < n && code[i + 1] == c {
			if include_mutations {
				j := i + 2
				for j < n && (code[j] == ' ' || code[j] == '\t') do j += 1
				if j < n && is_id0(code[j]) {
					k := j
					for k < n && is_id(code[k]) do k += 1
					tok := code[j:k]
					if !is_kw(tok) && !is_decl_type(tok) do add_id(&out, &seen, tok)
				}
			}
			i += 2
			prev_tok = ""
			continue
		}
		if is_id0(c) {
			j := i
			for j < n && is_id(code[j]) do j += 1
			tok := code[i:j]

			// Peek past whitespace and optional member/subscript chains (`col.rgb`, `arr[i]`)
			p := j
			for {
				for p < n && (code[p] == ' ' || code[p] == '\t') do p += 1
				if p < n && code[p] == '.' {
					p += 1
					for p < n && is_id(code[p]) do p += 1
					continue
				}
				if p < n && code[p] == '[' {
					d := 1
					p += 1
					for p < n && d > 0 {
						if code[p] == '[' do d += 1
						else if code[p] == ']' do d -= 1
						p += 1
					}
					continue
				}
				break
			}

			if is_decl_type(tok) {
				decl_active = true
				decl_paren_depth = 0
			} else if !is_kw(tok) {
				// Declaration target: `<type> <ident>` or comma-separated `<type> a, <ident>` at depth 0
				if decl_active && decl_paren_depth == 0 && (prev_tok == "" || is_decl_type(prev_tok) || prev_tok == ",") {
					// Make sure it's not a function signature `vec3 foo(...)`
					q := j
					for q < n && (code[q] == ' ' || code[q] == '\t') do q += 1
					if q >= n || code[q] != '(' {
						add_id(&out, &seen, tok)
					}
				}
				// Mutation target: `<ident>[.swz][idx] (=|+=|-=|*=|/=|%=|&=||=|^=|<<=|>>=|++|--)`
				if include_mutations && p < n {
					mc := code[p]
					is_assign := false
					if mc == '=' && (p + 1 >= n || code[p + 1] != '=') {
						is_assign = true
					} else if (mc == '+' || mc == '-' || mc == '*' || mc == '/' || mc == '%' || mc == '&' || mc == '|' || mc == '^') && p + 1 < n && code[p + 1] == '=' {
						is_assign = true
					} else if (mc == '<' || mc == '>') && p + 2 < n && code[p + 1] == mc && code[p + 2] == '=' {
						is_assign = true
					} else if (mc == '+' || mc == '-') && p + 1 < n && code[p + 1] == mc {
						is_assign = true
					}
					if is_assign do add_id(&out, &seen, tok)
				}
			}
			prev_tok = tok
			i = j
			continue
		}
		if c == ',' && decl_active && decl_paren_depth == 0 {
			prev_tok = ","
		} else {
			prev_tok = ""
		}
		i += 1
	}
	return out[:]
}

// Emits clean, human-editable `.shader.glsl` from `g`.
mat_v2_emit_glsl :: proc(
	g:     ^Mat_Graph_V2,
	cat:   ^GLSL_Node_Catalog,
	alloc := context.temp_allocator,
) -> (glsl: string, ok: bool, err: string) {
	if g == nil do return "", false, strings.clone("Nil graph", alloc)
	out_node := mat_graph_v2_find_by_kind(g, .Surface_Output)
	if out_node == nil {
		return "", false, strings.clone("Missing Surface_Output node", alloc)
	}

	slots, node_ident, sampler_slot_by_node, slots_ok, slots_err := mat_v2_build_node_idents(g, context.temp_allocator)
	if !slots_ok {
		return "", false, strings.clone(slots_err, alloc)
	}
	_ = sampler_slot_by_node

	// Helper: check if `code` contains identifier `ident` as a standalone word (excluding `.ident` member access)
	// so Custom_GLSL_Block dependencies on upstream nodes are ordered before the block and never dead-stripped!
	code_refs_ident :: proc(code, ident: string) -> bool {
		if len(ident) == 0 || len(code) < len(ident) do return false
		is_id :: #force_inline proc(c: byte) -> bool {
			return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
		}
		scan := code
		for {
			idx := strings.index(scan, ident)
			if idx < 0 do return false
			pre_ok  := idx == 0 || (!is_id(scan[idx - 1]) && scan[idx - 1] != '.')
			post_i  := idx + len(ident)
			post_ok := post_i >= len(scan) || !is_id(scan[post_i])
			if pre_ok && post_ok do return true
			if idx + 1 >= len(scan) do return false
			scan = scan[idx + 1:]
		}
	}

	_GLSL_Ident_Rule :: struct {
		new_id:      string,
		raw_ubo_ref: string, // `haati_ubo.<field>` used when `already_ubo_wrapped` skips wrapping cast
		is_ubo_cast: bool,
		ubo_kind:    GLSL_Type, // .Bool, .Int, .UInt when `is_ubo_cast` is true
	}

	// Single simultaneous token-pass GLSL identifier rewriter:
	// - Rewrites all active rules in ONE scan (so `a -> b` and `b -> c` never chain!).
	// - Tracks GLSL lexical scopes: `{ ... }` blocks, `for (T x = ...; ...; ...)` init & single-statement/block body,
	//   comma-separated decls (`int a = 0, steps = 1;`), function parameter lists, and cross-block `surface_eval` locals (`fn_shadows` + `local_renames`).
	// - Checks token-site idempotency for UBO casts (`round(u)` / `u >= 0.5`) while STILL qualifying `haati_ubo.<u>`!
	rewrite_glsl_idents :: proc(
		code:              string,
		rules:             map[string]_GLSL_Ident_Rule,
		fn_shadows:        ^map[string]bool,
		update_fn_shadows: bool,
		self_decl_old:     string = "",
		self_decl_new:     string = "",
		user_types:        ^map[string]bool = nil,
		local_renames:     ^map[string]string = nil,
		alloc              := context.temp_allocator,
	) -> string {
		if len(code) == 0 do return code
		has_loc_ren := local_renames != nil && len(local_renames^) > 0
		if len(rules) == 0 && !has_loc_ren && (self_decl_old == "" || self_decl_new == "" || self_decl_old == self_decl_new) && !update_fn_shadows && user_types == nil {
			return code
		}
		is_id0 :: #force_inline proc(c: byte) -> bool {
			return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
		}
		is_id :: #force_inline proc(c: byte) -> bool {
			return is_id0(c) || (c >= '0' && c <= '9')
		}
		is_ws :: #force_inline proc(c: byte) -> bool {
			return c == ' ' || c == '\t' || c == '\r' || c == '\n'
		}
		is_gtype :: proc(tok: string, user_types: ^map[string]bool) -> bool {
			switch tok {
			case "float", "double", "int", "uint", "bool",
			     "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4",
			     "uvec2", "uvec3", "uvec4", "bvec2", "bvec3", "bvec4",
			     "mat2", "mat3", "mat4", "sampler2D":
				return true
			}
			return user_types != nil && user_types^[tok]
		}
		next_non_ws_is_else :: proc(code: string, pos: int) -> bool {
			n := len(code)
			j := pos
			for j < n {
				c := code[j]
				if c == ' ' || c == '\t' || c == '\r' || c == '\n' { j += 1; continue }
				if c == '/' && j + 1 < n && code[j + 1] == '/' {
					for j < n && code[j] != '\n' do j += 1
					continue
				}
				if c == '/' && j + 1 < n && code[j + 1] == '*' {
					j += 2
					for j + 1 < n && !(code[j] == '*' && code[j + 1] == '/') do j += 1
					if j + 1 < n do j += 2
					continue
				}
				break
			}
			if j + 4 > n || code[j : j + 4] != "else" do return false
			if j + 4 == n do return true
			nx := code[j + 4]
			return !((nx >= 'a' && nx <= 'z') || (nx >= 'A' && nx <= 'Z') || (nx >= '0' && nx <= '9') || nx == '_')
		}
		already_ubo_wrapped :: proc(code: string, tok_start, tok_end: int, kind: GLSL_Type) -> bool {
			n := len(code)
			#partial switch kind {
			case .Int, .UInt:
				// Check for `round( <tok> )` immediately surrounding this token
				l := tok_start - 1
				for l >= 0 && (code[l] == ' ' || code[l] == '\t') do l -= 1
				if l < 0 || code[l] != '(' do return false
				l -= 1
				for l >= 0 && (code[l] == ' ' || code[l] == '\t') do l -= 1
				if l < 4 || code[l - 4 : l + 1] != "round" do return false
				if l - 5 >= 0 && is_id(code[l - 5]) do return false
				r := tok_end
				for r < n && (code[r] == ' ' || code[r] == '\t') do r += 1
				return r < n && code[r] == ')'
			case .Bool:
				// Check for `<tok> >= 0.5` immediately following this token
				r := tok_end
				for r < n && (code[r] == ' ' || code[r] == '\t') do r += 1
				if r + 1 >= n || code[r] != '>' || code[r + 1] != '=' do return false
				r += 2
				for r < n && (code[r] == ' ' || code[r] == '\t') do r += 1
				return r + 3 <= n && code[r : r + 3] == "0.5"
			}
			return false
		}
		_Shadow_Entry :: struct {
			name:  string,
			depth: int,
		}
		scope_shadows         := make([dynamic]_Shadow_Entry, 0, 8, context.temp_allocator)
		for_hdr_shadows       := make([dynamic]string, 0, 4, context.temp_allocator)
		pending_decl_names    := make([dynamic]string, 0, 4, context.temp_allocator)
		pending_param_shadows := make([dynamic]string, 0, 4, context.temp_allocator)

		_For_Single_Frame :: struct {
			depth:         int,
			start_idx:     int,
			awaiting_body: bool,
		}
		for_single_stack := make([dynamic]_For_Single_Frame, 0, 4, context.temp_allocator)
		cur_for_hdr_start := 0

		flush_pending_decls :: proc(
			pending:           ^[dynamic]string,
			in_for_hdr:        bool,
			depth:             int,
			update_fn_shadows: bool,
			scope_shadows:     ^[dynamic]_Shadow_Entry,
			for_hdr_shadows:   ^[dynamic]string,
			fn_shadows:        ^map[string]bool,
			has_self_rename:   bool,
			self_decl_old:     string,
			self_decl_seen:    ^bool,
		) {
			for nm in pending^ {
				if !in_for_hdr && depth == 0 && has_self_rename && nm == self_decl_old {
					self_decl_seen^ = true
				}
				if in_for_hdr {
					append(for_hdr_shadows, nm)
				} else {
					append(scope_shadows, _Shadow_Entry{name = nm, depth = depth})
					if depth == 0 && update_fn_shadows && fn_shadows != nil {
						fn_shadows^[nm] = true
					}
				}
			}
			clear(pending)
		}

		rb := strings.builder_make(0, len(code) + 24, alloc)
		n := len(code)
		i := 0
		depth := 0
		paren_depth := 0
		decl_active := false
		decl_pdepth := 0
		expect_decl_name := false
		saw_for_kw := false
		saw_struct_kw := false
		in_for_hdr := false
		for_pdepth := 0
		has_self_rename := self_decl_old != "" && self_decl_new != "" && self_decl_old != self_decl_new
		self_decl_seen  := false
		at_line_start   := true

		for i < n {
			c := code[i]
			// Preserve preprocessor directives (including `\`-continued `#define` macros) verbatim
			// so macro parameters / `#ifdef` symbols matching UBO field names are never rewritten!
			if at_line_start && c == '#' {
				start := i
				for i < n {
					line_end := i
					for line_end < n && code[line_end] != '\n' do line_end += 1
					tr_end := line_end
					for tr_end > i && (code[tr_end - 1] == ' ' || code[tr_end - 1] == '\t' || code[tr_end - 1] == '\r') {
						tr_end -= 1
					}
					continued := tr_end > i && code[tr_end - 1] == '\\'
					i = line_end < n ? line_end + 1 : n
					if !continued do break
				}
				strings.write_string(&rb, code[start:i])
				at_line_start = true
				continue
			}
			if c == '\n' {
				at_line_start = true
			} else if c != ' ' && c != '\t' && c != '\r' {
				at_line_start = false
			}
			// Preserve comments verbatim
			if c == '/' && i + 1 < n && code[i + 1] == '/' {
				start := i
				for i < n && code[i] != '\n' do i += 1
				strings.write_string(&rb, code[start:i])
				continue
			}
			if c == '/' && i + 1 < n && code[i + 1] == '*' {
				start := i
				i += 2
				for i + 1 < n && !(code[i] == '*' && code[i + 1] == '/') do i += 1
				if i + 1 < n do i += 2
				strings.write_string(&rb, code[start:i])
				continue
			}
			if c == '{' {
				flush_pending_decls(&pending_decl_names, in_for_hdr, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
				depth += 1
				if len(for_single_stack) > 0 && for_single_stack[len(for_single_stack) - 1].awaiting_body {
					frame := pop(&for_single_stack)
					for fs in for_hdr_shadows[frame.start_idx:] {
						append(&scope_shadows, _Shadow_Entry{name = fs, depth = depth})
					}
					resize(&for_hdr_shadows, frame.start_idx)
				} else if depth == 1 && len(pending_param_shadows) > 0 {
					for ps in pending_param_shadows {
						append(&scope_shadows, _Shadow_Entry{name = ps, depth = depth})
					}
					clear(&pending_param_shadows)
				}
				decl_active = false
				expect_decl_name = false
				saw_for_kw = false
				saw_struct_kw = false
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if c == '}' {
				flush_pending_decls(&pending_decl_names, in_for_hdr, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
				for len(scope_shadows) > 0 && scope_shadows[len(scope_shadows) - 1].depth >= depth {
					pop(&scope_shadows)
				}
				if depth > 0 do depth -= 1
				for len(for_single_stack) > 0 {
					top := for_single_stack[len(for_single_stack) - 1]
					if depth < top.depth || (depth == top.depth && !top.awaiting_body && !next_non_ws_is_else(code, i + 1)) {
						pop(&for_single_stack)
						resize(&for_hdr_shadows, top.start_idx)
					} else {
						break
					}
				}
				decl_active = false
				expect_decl_name = false
				saw_for_kw = false
				saw_struct_kw = false
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if c == '(' {
				if saw_for_kw {
					in_for_hdr = true
					for_pdepth = paren_depth
					cur_for_hdr_start = len(for_hdr_shadows)
					saw_for_kw = false
				} else if len(for_single_stack) > 0 && for_single_stack[len(for_single_stack) - 1].awaiting_body {
					for_single_stack[len(for_single_stack) - 1].awaiting_body = false
				}
				paren_depth += 1
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if c == ')' {
				if paren_depth > 0 do paren_depth -= 1
				if in_for_hdr && paren_depth == for_pdepth {
					flush_pending_decls(&pending_decl_names, true, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
					in_for_hdr = false
					decl_active = false
					expect_decl_name = false
					if len(for_hdr_shadows) > cur_for_hdr_start {
						append(&for_single_stack, _For_Single_Frame{
							depth         = depth,
							start_idx     = cur_for_hdr_start,
							awaiting_body = true,
						})
					}
				} else if decl_active && paren_depth < decl_pdepth {
					decl_active = false
					expect_decl_name = false
				}
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if c == ';' {
				flush_pending_decls(&pending_decl_names, in_for_hdr, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
				if paren_depth == 0 && depth == 0 {
					clear(&pending_param_shadows)
				}
				if !in_for_hdr && paren_depth == 0 && !next_non_ws_is_else(code, i + 1) {
					for len(for_single_stack) > 0 && for_single_stack[len(for_single_stack) - 1].depth == depth {
						top := pop(&for_single_stack)
						resize(&for_hdr_shadows, top.start_idx)
					}
				}
				decl_active = false
				expect_decl_name = false
				saw_for_kw = false
				saw_struct_kw = false
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if c == ',' && decl_active && paren_depth == decl_pdepth {
				if in_for_hdr || paren_depth == 0 {
					flush_pending_decls(&pending_decl_names, in_for_hdr, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
					expect_decl_name = true
				} else {
					// Parameter list comma: next parameter requires its own type token
					decl_active = false
					expect_decl_name = false
				}
				strings.write_byte(&rb, c)
				i += 1
				continue
			}
			if is_id0(c) {
				start := i
				for i < n && is_id(code[i]) do i += 1
				tok := code[start:i]
				if len(for_single_stack) > 0 && for_single_stack[len(for_single_stack) - 1].awaiting_body {
					for_single_stack[len(for_single_stack) - 1].awaiting_body = false
				}
				pre_dot := start > 0 && code[start - 1] == '.'
				q := i
				for q < n && (code[q] == ' ' || code[q] == '\t') do q += 1
				is_call := q < n && code[q] == '('

				if saw_struct_kw && !pre_dot {
					saw_struct_kw = false
					if user_types != nil && tok != "" {
						user_types^[strings.clone(tok, context.temp_allocator)] = true
					}
					strings.write_string(&rb, tok)
					continue
				}
				if tok == "struct" && !pre_dot {
					saw_struct_kw = true
					saw_for_kw = false
					strings.write_string(&rb, tok)
					continue
				}
				if tok == "for" && !pre_dot {
					saw_for_kw = true
					strings.write_string(&rb, tok)
					continue
				}
				saw_for_kw = false

				if !pre_dot && !is_call && is_gtype(tok, user_types) {
					decl_active = true
					decl_pdepth = paren_depth
					expect_decl_name = true
					strings.write_string(&rb, tok)
					continue
				}

				if !pre_dot && !is_call && decl_active && expect_decl_name && paren_depth == decl_pdepth {
					// Newly declared variable or function parameter:
					// Defer `self_decl_seen = true` until `flush_pending_decls` (at `;`/`,`) so RHS
					// initializers like `float a = a + 1.0;` still resolve `a` to the outer/prior binding!
					expect_decl_name = false
					if !in_for_hdr && paren_depth > 0 {
						append(&pending_param_shadows, tok)
						strings.write_string(&rb, tok)
					} else {
						append(&pending_decl_names, tok)
						if !in_for_hdr && depth == 0 && has_self_rename && tok == self_decl_old {
							strings.write_string(&rb, self_decl_new)
						} else {
							strings.write_string(&rb, tok)
						}
					}
					continue
				}

				inner_shadowed := false
				in_inner_block_shadow := false
				for se in scope_shadows {
					if se.name == tok {
						inner_shadowed = true
						if se.depth > 0 {
							in_inner_block_shadow = true
						}
					}
				}
				if !in_inner_block_shadow {
					for fs in for_hdr_shadows {
						if fs == tok {
							inner_shadowed = true
							in_inner_block_shadow = true
							break
						}
					}
				}
				shadowed := inner_shadowed || (fn_shadows != nil && fn_shadows^[tok])
				if !pre_dot && !is_call {
					// Rewrite qualified `haati_ubo.<field>` accesses too (for float-packed bool/int/uint UBO
					// members AND sampler-colliding renamed UBO fields like `haati_ubo.tex` -> `haati_ubo.tex_2`).
					if tok == "haati_ubo" && i < n && code[i] == '.' && i + 1 < n && is_id0(code[i + 1]) {
						f_start := i + 1
						f_end := f_start
						for f_end < n && is_id(code[f_end]) do f_end += 1
						fq := f_end
						for fq < n && (code[fq] == ' ' || code[fq] == '\t') do fq += 1
						if !(fq < n && code[fq] == '(') {
							ubo_key := code[start:f_end]
							if rule, has_ur := rules[ubo_key]; has_ur {
								if rule.is_ubo_cast {
									if already_ubo_wrapped(code, start, f_end, rule.ubo_kind) {
										strings.write_string(&rb, rule.raw_ubo_ref != "" ? rule.raw_ubo_ref : ubo_key)
									} else {
										strings.write_string(&rb, rule.new_id)
									}
								} else {
									strings.write_string(&rb, rule.new_id)
								}
								i = f_end
								continue
							}
						}
					}
					if has_self_rename && tok == self_decl_old && self_decl_seen && !in_inner_block_shadow {
						strings.write_string(&rb, self_decl_new)
						continue
					}
					if local_renames != nil && !inner_shadowed {
						if r_loc, has_rl := local_renames^[tok]; has_rl {
							strings.write_string(&rb, r_loc)
							continue
						}
					}
					if rule, has_rule := rules[tok]; has_rule {
						if rule.is_ubo_cast {
							if !shadowed {
								if already_ubo_wrapped(code, start, i, rule.ubo_kind) {
									strings.write_string(&rb, rule.raw_ubo_ref != "" ? rule.raw_ubo_ref : tok)
								} else {
									strings.write_string(&rb, rule.new_id)
								}
								continue
							}
						} else {
							if !shadowed {
								strings.write_string(&rb, rule.new_id)
								continue
							}
						}
					}
				}
				strings.write_string(&rb, tok)
				continue
			}
			if !is_ws(c) {
				saw_for_kw = false
				saw_struct_kw = false
				if len(for_single_stack) > 0 && for_single_stack[len(for_single_stack) - 1].awaiting_body {
					for_single_stack[len(for_single_stack) - 1].awaiting_body = false
				}
			}
			strings.write_byte(&rb, c)
			i += 1
		}
		flush_pending_decls(&pending_decl_names, in_for_hdr, depth, update_fn_shadows, &scope_shadows, &for_hdr_shadows, fn_shadows, has_self_rename, self_decl_old, &self_decl_seen)
		return strings.to_string(rb)
	}

	// Record source order (`g.nodes` index) and all declared/mutated identifiers for each Custom_GLSL_Block
	// so imperative statements (`vec3 col; if (...) { col = ...; }`, `col *= 0.5;`) stay ordered before reads.
	node_order_idx := make(map[i32]int, len(g.nodes), context.temp_allocator)
	block_writes   := make(map[i32][]string, 8, context.temp_allocator)
	for &n, ni in g.nodes {
		node_order_idx[n.id] = ni
		if n.kind == .Custom_GLSL_Block && len(n.custom_code) > 0 {
			block_writes[n.id] = _glsl_collect_block_defs_and_writes(n.custom_code, context.temp_allocator)
		}
	}

	// Topological post-order walk: emit standalone Custom_GLSL_Blocks BEFORE `Surface_Output`
	// so `out_surf.*` edits inside custom blocks run in proper dependency order!
	visited := make(map[i32]bool, len(g.nodes), context.temp_allocator)
	order   := make([dynamic]i32, 0, len(g.nodes), context.temp_allocator)
	visit_dfs :: proc(
		g:              ^Mat_Graph_V2,
		nid:            i32,
		node_ident:     ^map[i32]string,
		node_order_idx: ^map[i32]int,
		block_writes:   ^map[i32][]string,
		visited:        ^map[i32]bool,
		order:          ^[dynamic]i32,
	) {
		if nid <= 0 || visited^[nid] do return
		visited^[nid] = true
		n := mat_graph_v2_find_node(g, nid)
		if n == nil do return
		for &inp in n.inputs {
			if inp.connected && inp.src.node_id > 0 {
				visit_dfs(g, inp.src.node_id, node_ident, node_order_idx, block_writes, visited, order)
			}
		}
		cur_ord := node_order_idx^[n.id]
		cur_is_post := n.kind == .Custom_GLSL_Block && (n.post_surface || strings.contains(n.custom_code, "out_surf."))
		if n.kind == .Custom_GLSL_Block && len(n.custom_code) > 0 {
			for &other in g.nodes {
				if other.id == n.id || visited^[other.id] do continue
				if other.kind == .Func_Call || other.kind == .Constant {
					oid := node_ident^[other.id]
					if (oid != "" && code_refs_ident(n.custom_code, oid)) || (other.var_name != "" && code_refs_ident(n.custom_code, other.var_name)) {
						visit_dfs(g, other.id, node_ident, node_order_idx, block_writes, visited, order)
					}
				} else if other.kind == .Custom_GLSL_Block && node_order_idx^[other.id] < cur_ord {
					other_is_post := other.post_surface || strings.contains(other.custom_code, "out_surf.")
					if other_is_post && !cur_is_post do continue
					// Preserve exact sequential order among post-surface Custom_GLSL_Blocks!
					matched := cur_is_post && other_is_post
					if !matched && other.var_name != "" {
						oid := node_ident^[other.id]
						if (oid != "" && code_refs_ident(n.custom_code, oid)) || code_refs_ident(n.custom_code, other.var_name) {
							matched = true
						}
					}
					if !matched {
						for wid in block_writes^[other.id] {
							if code_refs_ident(n.custom_code, wid) {
								matched = true
								break
							}
						}
					}
					if matched {
						visit_dfs(g, other.id, node_ident, node_order_idx, block_writes, visited, order)
					}
				}
			}
		}
		// WAR (write-after-read) anti-dependency: if `n` is a Custom_GLSL_Block writing variables,
		// ensure any earlier same-phase node that READS one of those variables runs BEFORE `n` overwrites it!
		if n.kind == .Custom_GLSL_Block {
			my_writes := block_writes^[n.id]
			if len(my_writes) > 0 {
				for &other in g.nodes {
					if other.id == n.id || visited^[other.id] do continue
					if node_order_idx^[other.id] >= cur_ord do continue
					other_is_post := other.kind == .Custom_GLSL_Block && (other.post_surface || strings.contains(other.custom_code, "out_surf."))
					if other_is_post != cur_is_post do continue
					reads_my_write := false
					if other.kind == .Custom_GLSL_Block && len(other.custom_code) > 0 {
						for wid in my_writes {
							if code_refs_ident(other.custom_code, wid) {
								reads_my_write = true
								break
							}
						}
					} else if len(other.inputs) > 0 {
						for &inp in other.inputs {
							if !inp.connected || inp.src.node_id <= 0 do continue
							sid := node_ident^[inp.src.node_id]
							src_n := mat_graph_v2_find_node(g, inp.src.node_id)
							src_var := src_n.var_name if src_n != nil else ""
							if sid == "" && src_var == "" do continue
							for wid in my_writes {
								if (sid != "" && wid == sid) || (src_var != "" && wid == src_var) {
									reads_my_write = true
									break
								}
							}
							if reads_my_write do break
						}
					}
					if reads_my_write {
						visit_dfs(g, other.id, node_ident, node_order_idx, block_writes, visited, order)
					}
				}
			}
		}
		// Ensure any earlier pre-surface Custom_GLSL_Block mutating an upstream variable read by `n`'s inputs runs BEFORE `n`.
		if len(n.inputs) > 0 {
			for &other in g.nodes {
				if other.kind != .Custom_GLSL_Block || other.id == n.id || visited^[other.id] do continue
				if node_order_idx^[other.id] >= cur_ord do continue
				if other.post_surface || strings.contains(other.custom_code, "out_surf.") do continue
				writes := block_writes^[other.id]
				if len(writes) == 0 do continue
				mutates_input := false
				for &inp in n.inputs {
					if !inp.connected || inp.src.node_id <= 0 do continue
					sid := node_ident^[inp.src.node_id]
					src_n := mat_graph_v2_find_node(g, inp.src.node_id)
					src_var := src_n.var_name if src_n != nil else ""
					if sid == "" && src_var == "" do continue
					for wid in writes {
						if (sid != "" && wid == sid) || (src_var != "" && wid == src_var) {
							mutates_input = true
							break
						}
					}
					if mutates_input do break
				}
				if mutates_input {
					visit_dfs(g, other.id, node_ident, node_order_idx, block_writes, visited, order)
				}
			}
		}
		append(order, nid)
	}
	// Visit all inputs of `Surface_Output`, then pre-surface `Custom_GLSL_Block`s,
	// then `Surface_Output`, then post-surface `Custom_GLSL_Block`s referencing `out_surf.` / post-barrier edits.
	visited[out_node.id] = true
	for &inp in out_node.inputs {
		if inp.connected && inp.src.node_id > 0 {
			visit_dfs(g, inp.src.node_id, &node_ident, &node_order_idx, &block_writes, &visited, &order)
		}
	}
	for &n in g.nodes {
		if n.kind == .Custom_GLSL_Block && !visited[n.id] && !n.post_surface && !strings.contains(n.custom_code, "out_surf.") {
			visit_dfs(g, n.id, &node_ident, &node_order_idx, &block_writes, &visited, &order)
		}
	}
	append(&order, out_node.id)
	for &n in g.nodes {
		if n.kind == .Custom_GLSL_Block && !visited[n.id] {
			visit_dfs(g, n.id, &node_ident, &node_order_idx, &block_writes, &visited, &order)
		}
	}

	// Collect unique `#include` files referenced by reachable `.Func_Call` nodes.
	inc_seen := make(map[string]bool, 8, context.temp_allocator)
	inc_list := make([dynamic]string, 0, 8, context.temp_allocator)
	for nid in order {
		n := mat_graph_v2_find_node(g, nid)
		if n == nil || n.kind != .Func_Call do continue
		inc := n.include_file
		if inc == "" && cat != nil {
			if tmpl, found := glsl_catalog_find(cat, n.func_name); found {
				inc = tmpl.include_file
			}
		}
		if inc != "" && !(inc in inc_seen) {
			inc_seen[inc] = true
			append(&inc_list, inc)
		}
	}

	sb := strings.builder_make(0, 2048, alloc)
	fmt.sbprintf(&sb, "// Haati Shader Studio V2 — %s\n", g.shader_name != "" ? g.shader_name : "CustomSurface")
	strings.write_string(&sb, "#version 450\n\n")
	strings.write_string(&sb, "layout(location = 0) in vec2 frag_uv;\n")
	strings.write_string(&sb, "layout(location = 1) in vec4 frag_color;\n")
	strings.write_string(&sb, "layout(location = 2) in vec3 frag_normal;\n")
	strings.write_string(&sb, "layout(location = 3) in vec3 frag_world_pos;\n\n")

	// Emit user samplers (set=2, bindings 0..9). Always declare binding 0 `tex` if no sampler exists so pipeline layout stays standard.
	if len(slots) == 0 {
		strings.write_string(&sb, "layout(set = 2, binding = 0) uniform sampler2D tex;\n")
	} else {
		for s in slots {
			fmt.sbprintf(&sb, "layout(set = 2, binding = %d) uniform sampler2D %s;\n", s.binding, s.name)
		}
	}
	strings.write_byte(&sb, '\n')

	strings.write_string(&sb, "#include \"mat_lib/haati_surface.glsl\"\n")
	for inc in inc_list {
		if g.preamble_glsl != "" && strings.contains(g.preamble_glsl, inc) do continue
		fmt.sbprintf(&sb, "#include \"%s\"\n", inc)
	}
	strings.write_byte(&sb, '\n')
	if g.preamble_glsl != "" {
		strings.write_string(&sb, g.preamble_glsl)
		if !strings.has_suffix(g.preamble_glsl, "\n") do strings.write_byte(&sb, '\n')
		strings.write_byte(&sb, '\n')
	}

	// Emit `MaterialUBO` (`set=3, binding=1`) ONLY when `.Uniform_Param` nodes exist.
	has_ubo := false
	for &n in g.nodes {
		if n.kind == .Uniform_Param { has_ubo = true; break }
	}
	if has_ubo || g.raw_ubo_glsl != "" {
		strings.write_string(&sb, "layout(set = 3, binding = 1) uniform MaterialUBO {\n")
		if g.raw_ubo_glsl != "" {
			// Normalize scalar `bool`/`int`/`uint` declarations inside raw `#ifdef` UBOs to float-packed
			// `float <name>; // @type(...)` so emitted `haati_ubo` casts & CPU `[4]f32` packing match 1:1.
			for raw_uln in strings.split_lines(g.raw_ubo_glsl, context.temp_allocator) {
				strings.write_string(&sb, _glsl_normalize_raw_ubo_line(raw_uln, context.temp_allocator))
				strings.write_byte(&sb, '\n')
			}
			raw_ubo_names := make(map[string]bool, 16, context.temp_allocator)
			for decl_nm in _glsl_collect_block_defs_and_writes(g.raw_ubo_glsl, context.temp_allocator, include_mutations = false) {
				raw_ubo_names[decl_nm] = true
			}
			// Also emit any newly added `.Uniform_Param` nodes not present in the preserved raw UBO block.
			for &n in g.nodes {
				if n.kind != .Uniform_Param do continue
				uname := node_ident[n.id]
				if raw_ubo_names[uname] || (n.var_name != "" && raw_ubo_names[n.var_name]) {
					continue
				}
				gtype := glsl_type_name(n.value_type)
				type_tag := ""
				if n.value_type == .Bool { gtype = "float"; type_tag = " @type(bool)" }
				else if n.value_type == .Int { gtype = "float"; type_tag = " @type(int)" }
				else if n.value_type == .UInt { gtype = "float"; type_tag = " @type(uint)" }
				fmt.sbprintf(&sb, "    %s %s; // @default(%s,%s,%s,%s)%s",
					gtype, uname,
					_fmt_f32_glsl(n.const_val[0]), _fmt_f32_glsl(n.const_val[1]),
					_fmt_f32_glsl(n.const_val[2]), _fmt_f32_glsl(n.const_val[3]),
					type_tag)
				if n.has_range {
					fmt.sbprintf(&sb, " @range(%s..%s)", _fmt_f32_glsl(n.param_range_min), _fmt_f32_glsl(n.param_range_max))
				}
				strings.write_byte(&sb, '\n')
			}
		} else {
			for &n in g.nodes {
				if n.kind != .Uniform_Param do continue
				uname := node_ident[n.id]
				// Always emit scalar Bool/Int/UInt UBO fields as `float` so `Material_Property` `[4]f32`
				// packing in `engine/material.odin` and `importer_shader.odin` matches 1:1 with zero UB!
				gtype := glsl_type_name(n.value_type)
				type_tag := ""
				if n.value_type == .Bool {
					gtype = "float"
					type_tag = " @type(bool)"
				} else if n.value_type == .Int {
					gtype = "float"
					type_tag = " @type(int)"
				} else if n.value_type == .UInt {
					gtype = "float"
					type_tag = " @type(uint)"
				}
				fmt.sbprintf(&sb, "    %s %s; // @default(%s,%s,%s,%s)%s",
					gtype, uname,
					_fmt_f32_glsl(n.const_val[0]), _fmt_f32_glsl(n.const_val[1]),
					_fmt_f32_glsl(n.const_val[2]), _fmt_f32_glsl(n.const_val[3]),
					type_tag)
				if n.has_range {
					fmt.sbprintf(&sb, " @range(%s..%s)", _fmt_f32_glsl(n.param_range_min), _fmt_f32_glsl(n.param_range_max))
				}
				strings.write_byte(&sb, '\n')
			}
		}
		strings.write_string(&sb, "} haati_ubo;\n\n")
	}

	// Build simultaneous rename/cast rule table for `post_ubo_glsl` and `surface_eval` Custom_GLSL_Blocks.
	// Naming the MaterialUBO interface block `haati_ubo` ensures local variables like
	// `int steps = int(round(haati_ubo.steps)) + 1;` NEVER self-shadow the UBO field in GLSL 450!
	unrenamed_owners := make(map[string]bool, len(g.nodes) + 4, context.temp_allocator)
	for &un in g.nodes {
		uname := node_ident[un.id]
		if un.var_name != "" && uname == un.var_name {
			unrenamed_owners[un.var_name] = true
		}
	}
	prior_rules := make(map[string]_GLSL_Ident_Rule, 16, context.temp_allocator)
	for &un in g.nodes {
		uname := node_ident[un.id]
		if un.var_name == "" || uname == "" do continue
		if un.kind == .Sampler_Decl {
			if uname != un.var_name && !unrenamed_owners[un.var_name] {
				prior_rules[un.var_name] = _GLSL_Ident_Rule{new_id = uname}
			}
		} else if un.kind == .Uniform_Param {
			ubo_ref := fmt.tprintf("haati_ubo.%s", uname)
			orig_ubo_key := fmt.tprintf("haati_ubo.%s", un.var_name)
			#partial switch un.value_type {
			case .Bool:
				cast_expr := fmt.tprintf("(%s >= 0.5)", ubo_ref)
				r := _GLSL_Ident_Rule{new_id = cast_expr, raw_ubo_ref = ubo_ref, is_ubo_cast = true, ubo_kind = .Bool}
				prior_rules[uname] = r
				prior_rules[ubo_ref] = r
				prior_rules[orig_ubo_key] = r
				if uname != un.var_name && !unrenamed_owners[un.var_name] {
					prior_rules[un.var_name] = r
				}
			case .Int:
				cast_expr := fmt.tprintf("int(round(%s))", ubo_ref)
				r := _GLSL_Ident_Rule{new_id = cast_expr, raw_ubo_ref = ubo_ref, is_ubo_cast = true, ubo_kind = .Int}
				prior_rules[uname] = r
				prior_rules[ubo_ref] = r
				prior_rules[orig_ubo_key] = r
				if uname != un.var_name && !unrenamed_owners[un.var_name] {
					prior_rules[un.var_name] = r
				}
			case .UInt:
				cast_expr := fmt.tprintf("uint(max(round(%s), 0.0))", ubo_ref)
				r := _GLSL_Ident_Rule{new_id = cast_expr, raw_ubo_ref = ubo_ref, is_ubo_cast = true, ubo_kind = .UInt}
				prior_rules[uname] = r
				prior_rules[ubo_ref] = r
				prior_rules[orig_ubo_key] = r
				if uname != un.var_name && !unrenamed_owners[un.var_name] {
					prior_rules[un.var_name] = r
				}
			case:
				r := _GLSL_Ident_Rule{new_id = ubo_ref, raw_ubo_ref = ubo_ref}
				prior_rules[uname] = r
				prior_rules[ubo_ref] = r
				prior_rules[orig_ubo_key] = r
				if uname != un.var_name && !unrenamed_owners[un.var_name] {
					prior_rules[un.var_name] = r
				}
			}
		}
	}

	user_glsl_types := make(map[string]bool, 8, context.temp_allocator)
	user_glsl_types["Surface_Input"] = true
	user_glsl_types["Surface_Output"] = true
	if g.preamble_glsl != "" {
		_ = rewrite_glsl_idents(g.preamble_glsl, nil, nil, false, "", "", &user_glsl_types, nil, context.temp_allocator)
	}
	if g.post_ubo_glsl != "" {
		post_code := rewrite_glsl_idents(g.post_ubo_glsl, prior_rules, nil, false, "", "", &user_glsl_types, nil, context.temp_allocator)
		strings.write_string(&sb, post_code)
		if !strings.has_suffix(post_code, "\n") do strings.write_byte(&sb, '\n')
		strings.write_byte(&sb, '\n')
	}

	strings.write_string(&sb, "layout(location = 0) out vec4 out_color;\n")
	strings.write_string(&sb, "layout(location = 1) out vec4 out_albedo;\n\n")

	// Helper to resolve an input pin expression
	resolve_input_expr :: proc(
		g:          ^Mat_Graph_V2,
		inp:        ^Mat_Pin_Input,
		node_ident: ^map[i32]string,
	) -> string {
		if !inp.connected {
			if inp.type == .Sampler2D {
				// Fallback to binding-0 sampler if unconnected
				for &sn in g.nodes {
					if sn.kind == .Sampler_Decl {
						return node_ident^[sn.id]
					}
				}
				return "tex"
			}
			return _fmt_glsl_literal(inp.type, inp.default_val)
		}
		sn := mat_graph_v2_find_node(g, inp.src.node_id)
		if sn == nil || int(inp.src.pin_idx) < 0 || int(inp.src.pin_idx) >= len(sn.outputs) {
			return _fmt_glsl_literal(inp.type, inp.default_val)
		}
		src_t := sn.outputs[inp.src.pin_idx].type
		raw_expr := ""
		#partial switch sn.kind {
		case .Surface_Input:
			raw_expr = fmt.tprintf("in_surf.%s", sn.outputs[inp.src.pin_idx].name)
		case .Sampler_Decl, .Func_Call, .Constant, .Custom_GLSL_Block:
			raw_expr = node_ident^[sn.id]
		case .Uniform_Param:
			uname := fmt.tprintf("haati_ubo.%s", node_ident^[sn.id])
			if sn.value_type == .Bool {
				raw_expr = fmt.tprintf("(%s >= 0.5)", uname)
			} else if sn.value_type == .Int {
				raw_expr = fmt.tprintf("int(round(%s))", uname)
			} else if sn.value_type == .UInt {
				raw_expr = fmt.tprintf("uint(max(round(%s), 0.0))", uname)
			} else {
				raw_expr = uname
			}
		}
		if inp.src.swizzle != "" {
			raw_expr = fmt.tprintf("%s.%s", raw_expr, inp.src.swizzle)
			src_t = _swizzle_result_type(src_t, inp.src.swizzle)
		}
		return _coerce_glsl_expr(raw_expr, src_t, inp.type)
	}

	strings.write_string(&sb, "void surface_eval(Surface_Input in_surf, inout Surface_Output out_surf) {\n")
	// Function-scope shadows & renamed local mappings persisted across sequential nodes inside `surface_eval`
	// so `int steps = steps + 1;` (or a sampler-colliding `vec3 albedo_2 = ...;`) stays bound in subsequent blocks!
	fn_shadows    := make(map[string]bool, 8, context.temp_allocator)
	local_renames := make(map[string]string, 8, context.temp_allocator)
	for nid in order {
		n := mat_graph_v2_find_node(g, nid)
		if n == nil do continue
		#partial switch n.kind {
		case .Constant:
			vname := node_ident[n.id]
			fmt.sbprintf(&sb, "    %s %s = %s;\n", glsl_type_name(n.value_type), vname, _fmt_glsl_literal(n.value_type, n.const_val))
			if vname != "" do fn_shadows[vname] = true
			if n.var_name != "" && vname != "" && vname != n.var_name {
				local_renames[n.var_name] = vname
				fn_shadows[n.var_name]    = true
			}
		case .Func_Call:
			vname := node_ident[n.id]
			args_sb := strings.builder_make(0, 128, context.temp_allocator)
			for &inp, pi in n.inputs {
				if pi > 0 do strings.write_string(&args_sb, ", ")
				strings.write_string(&args_sb, resolve_input_expr(g, &inp, &node_ident))
			}
			fmt.sbprintf(&sb, "    %s %s = %s(%s);\n", glsl_type_name(n.value_type), vname, n.func_name, strings.to_string(args_sb))
			if vname != "" do fn_shadows[vname] = true
			if n.var_name != "" && vname != "" && vname != n.var_name {
				local_renames[n.var_name] = vname
				fn_shadows[n.var_name]    = true
			}
		case .Custom_GLSL_Block:
			self_old := ""
			self_new := ""
			if n.var_name != "" && node_ident[n.id] != "" && node_ident[n.id] != n.var_name {
				self_old = n.var_name
				self_new = node_ident[n.id]
			}
			emit_code := rewrite_glsl_idents(n.custom_code, prior_rules, &fn_shadows, true, self_old, self_new, &user_glsl_types, &local_renames, context.temp_allocator)
			if self_old != "" {
				local_renames[self_old] = self_new
				fn_shadows[self_old]    = true
				fn_shadows[self_new]    = true
			}
			for raw_line in strings.split_lines(emit_code, context.temp_allocator) {
				tr := strings.trim_space(raw_line)
				if tr == "" do continue
				fmt.sbprintf(&sb, "    %s\n", tr)
			}
		case .Surface_Output:
			for &inp, pi in n.inputs {
				if inp.connected {
					expr := resolve_input_expr(g, &inp, &node_ident)
					fmt.sbprintf(&sb, "    out_surf.%s = %s;\n", inp.name, expr)
				} else if pi < len(_SURF_OUT_FIELDS) {
					def := _SURF_OUT_FIELDS[pi].def
					if inp.default_val != def {
						fmt.sbprintf(&sb, "    out_surf.%s = %s;\n", inp.name, _fmt_glsl_literal(inp.type, inp.default_val))
					}
				}
			}
			if g.unlit {
				strings.write_string(&sb, "    out_surf.unlit = true;\n")
			}
		}
	}
	strings.write_string(&sb, "}\n\n")

	strings.write_string(&sb, "void main() {\n")
	strings.write_string(&sb, "    Surface_Input sinp = surface_input_from_frag(frag_uv, frag_color, frag_world_pos, frag_normal);\n")
	strings.write_string(&sb, "    Surface_Output sout = surface_output_default();\n")
	strings.write_string(&sb, "    surface_eval(sinp, sout);\n")
	strings.write_string(&sb, "    haati_shade_surface(sinp, sout, out_color, out_albedo);\n")
	strings.write_string(&sb, "}\n")

	return strings.to_string(sb), true, ""
}

// -----------------------------------------------------------------------------
// GLSL Lifter (Clean `.shader.glsl` -> `Mat_Graph_V2` with Verbatim Custom Blocks)
// -----------------------------------------------------------------------------

@(private = "file")
_check_glsl_braces :: proc(src: string) -> (ok: bool, err_line: int, err_msg: string) {
	depth_brace := 0
	depth_paren := 0
	in_block_comment := false
	line := 1
	i := 0
	for i < len(src) {
		ch := src[i]
		if ch == '\n' {
			line += 1
			i += 1
			continue
		}
		if in_block_comment {
			if ch == '*' && i + 1 < len(src) && src[i + 1] == '/' {
				in_block_comment = false
				i += 2
				continue
			}
			i += 1
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '/' {
			for i < len(src) && src[i] != '\n' do i += 1
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '*' {
			in_block_comment = true
			i += 2
			continue
		}
		if ch == '"' {
			i += 1
			for i < len(src) && src[i] != '"' && src[i] != '\n' {
				if src[i] == '\\' && i + 1 < len(src) do i += 2
				else do i += 1
			}
			if i < len(src) && src[i] == '"' do i += 1
			continue
		}
		switch ch {
		case '{': depth_brace += 1
		case '}':
			depth_brace -= 1
			if depth_brace < 0 do return false, line, "Unmatched '}'"
		case '(': depth_paren += 1
		case ')':
			depth_paren -= 1
			if depth_paren < 0 do return false, line, "Unmatched ')'"
		}
		i += 1
	}
	if in_block_comment do return false, line, "Unterminated /* block comment */"
	if depth_brace != 0 do return false, line, "Unclosed '{' block"
	if depth_paren != 0 do return false, line, "Unclosed '(' expression"
	return true, 0, ""
}

@(private = "file")
_split_glsl_args :: proc(s: string, alloc := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, alloc)
	depth := 0
	start := 0
	for i in 0 ..< len(s) {
		switch s[i] {
		case '(', '[', '{': depth += 1
		case ')', ']', '}': if depth > 0 do depth -= 1
		case ',':
			if depth == 0 {
				append(&out, strings.trim_space(s[start:i]))
				start = i + 1
			}
		}
	}
	tail := strings.trim_space(s[start:])
	if len(tail) > 0 || len(out) > 0 {
		append(&out, tail)
	}
	return out[:]
}

@(private = "file")
_try_parse_glsl_literal :: proc(expr: string) -> (val: [4]f32, ok: bool) {
	s := strings.trim_space(expr)
	if s == "true"  do return {1, 0, 0, 0}, true
	if s == "false" do return {0, 0, 0, 0}, true
	if fv, fok := strconv.parse_f32(strings.trim_suffix(s, "f")); fok {
		return {fv, fv, fv, fv}, true
	}
	if strings.has_suffix(s, "u") {
		if iv, iok := strconv.parse_int(s[:len(s) - 1]); iok {
			return {f32(iv), 0, 0, 0}, true
		}
	}
	for prefix in ([?]string{"vec2(", "vec3(", "vec4("}) {
		if strings.has_prefix(s, prefix) && strings.has_suffix(s, ")") {
			inner := s[len(prefix) : len(s) - 1]
			parts := _split_glsl_args(inner, context.temp_allocator)
			if len(parts) == 1 {
				if fv, fok := strconv.parse_f32(strings.trim_suffix(parts[0], "f")); fok {
					return {fv, fv, fv, fv}, true
				}
			} else if len(parts) >= 2 && len(parts) <= 4 {
				out_v: [4]f32
				for p, pi in parts {
					fv, fok := strconv.parse_f32(strings.trim_suffix(strings.trim_space(p), "f"))
					if !fok do return {}, false
					out_v[pi] = fv
				}
				return out_v, true
			}
		}
	}
	return {}, false
}

@(private = "file")
_matching_close_paren :: proc(s: string, open_idx: int) -> int {
	if open_idx < 0 || open_idx >= len(s) || s[open_idx] != '(' do return -1
	depth := 0
	for i := open_idx; i < len(s); i += 1 {
		if s[i] == '(' do depth += 1
		else if s[i] == ')' {
			depth -= 1
			if depth == 0 do return i
		}
	}
	return -1
}

@(private = "file")
_glsl_norm_expr :: proc(s: string, alloc := context.temp_allocator) -> string {
	// Strip whitespace and redundant outer parentheses for exact coercion matching.
	t := strings.trim_space(s)
	for len(t) >= 2 && t[0] == '(' && _matching_close_paren(t, 0) == len(t) - 1 {
		t = strings.trim_space(t[1 : len(t) - 1])
	}
	b := strings.builder_make(0, len(t), alloc)
	for i in 0 ..< len(t) {
		c := t[i]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' do continue
		strings.write_byte(&b, c)
	}
	return strings.to_string(b)
}

// Extracts candidate `(base_ident, swizzle)` from an emitted coercion expression.
// Caller MUST verify the candidate against `_verify_emitted_coercion` for the resolved `(src_node, src_type, dst_type)`
// so genuine user expressions like `float(in_surf.uv.x >= 0.5)` or `float(int(in_surf.time))` are NEVER silently stripped!
@(private = "file")
_strip_coercion_wrapper :: proc(expr: string) -> (inner: string, swizzle: string) {
	s := strings.trim_space(expr)
	for _ in 0 ..< 8 {
		changed := false
		for len(s) >= 2 && s[0] == '(' && _matching_close_paren(s, 0) == len(s) - 1 {
			s = strings.trim_space(s[1 : len(s) - 1])
			changed = true
		}
		// Unwrap emitter ternary Bool->Numeric coercions: `((x) ? 1.0 : 0.0)`, `((x) ? 1 : 0)`, `((x) ? 1u : 0u)`
		for suf in ([?]string{"? 1.0 : 0.0", "? 1 : 0", "? 1u : 0u", "?1.0:0.0", "?1:0", "?1u:0u"}) {
			if strings.has_suffix(s, suf) {
				lhs := strings.trim_space(s[:len(s) - len(suf)])
				if lhs != "" {
					s = lhs
					changed = true
					break
				}
			}
		}
		if changed do continue
		// Unwrap emitter Numeric->Bool coercions: `(x >= 0.5)` and `(x != 0)`
		if strings.has_suffix(s, ">= 0.5") || strings.has_suffix(s, ">=0.5") {
			cut := strings.has_suffix(s, ">= 0.5") ? len(">= 0.5") : len(">=0.5")
			lhs := strings.trim_space(s[:len(s) - cut])
			if lhs != "" {
				s = lhs
				changed = true
				continue
			}
		}
		if strings.has_suffix(s, "!= 0") || strings.has_suffix(s, "!=0") {
			cut := strings.has_suffix(s, "!= 0") ? len("!= 0") : len("!=0")
			lhs := strings.trim_space(s[:len(s) - cut])
			if lhs != "" {
				s = lhs
				changed = true
				continue
			}
		}
		if op := strings.index_byte(s, '('); op > 0 && _matching_close_paren(s, op) == len(s) - 1 {
			fn := strings.trim_space(s[:op])
			inside := strings.trim_space(s[op + 1 : len(s) - 1])
			args := _split_glsl_args(inside, context.temp_allocator)
			switch fn {
			case "uint":
				if len(args) == 1 {
					inner_a := strings.trim_space(args[0])
					if strings.has_prefix(inner_a, "max(") && strings.has_suffix(inner_a, ")") {
						m_args := _split_glsl_args(inner_a[4 : len(inner_a) - 1], context.temp_allocator)
						if len(m_args) == 2 && (m_args[1] == "0.0" || m_args[1] == "0") {
							m0 := strings.trim_space(m_args[0])
							if strings.has_prefix(m0, "round(") && strings.has_suffix(m0, ")") {
								r_args := _split_glsl_args(m0[6 : len(m0) - 1], context.temp_allocator)
								if len(r_args) == 1 {
									s = r_args[0]
									changed = true
									continue
								}
							}
							s = m0
							changed = true
							continue
						}
					}
					if strings.has_prefix(inner_a, "round(") && strings.has_suffix(inner_a, ")") {
						r_args := _split_glsl_args(inner_a[6 : len(inner_a) - 1], context.temp_allocator)
						if len(r_args) == 1 {
							s = r_args[0]
							changed = true
							continue
						}
					}
					s = inner_a
					changed = true
				}
			case "int":
				if len(args) == 1 {
					inner_a := strings.trim_space(args[0])
					if strings.has_prefix(inner_a, "round(") && strings.has_suffix(inner_a, ")") {
						r_args := _split_glsl_args(inner_a[6 : len(inner_a) - 1], context.temp_allocator)
						if len(r_args) == 1 {
							s = r_args[0]
							changed = true
							continue
						}
					}
					s = inner_a
					changed = true
				}
			case "float", "vec2", "vec3", "vec4":
				if len(args) == 1 {
					s = args[0]
					changed = true
				} else if fn == "vec3" && len(args) == 2 && (args[1] == "0.0" || args[1] == "0") {
					s = args[0]
					changed = true
				} else if fn == "vec4" && len(args) == 2 && (args[1] == "1.0" || args[1] == "1") {
					s = args[0]
					changed = true
				} else if fn == "vec4" && len(args) == 3 && (args[1] == "0.0" || args[1] == "0") && (args[2] == "1.0" || args[2] == "1") {
					s = args[0]
					changed = true
				}
			}
		}
		if !changed do break
	}
	// Detect trailing `.x`/`.rgb`/`.a`/`.xy` swizzle on a variable or `in_surf.<field>`
	if dot := strings.last_index_byte(s, '.'); dot > 0 && dot < len(s) - 1 {
		base := strings.trim_space(s[:dot])
		swz  := strings.trim_space(s[dot + 1:])
		is_swz := len(swz) >= 1 && len(swz) <= 4
		for bi in 0 ..< len(swz) {
			c := swz[bi]
			if c != 'x' && c != 'y' && c != 'z' && c != 'w' && c != 'r' && c != 'g' && c != 'b' && c != 'a' {
				is_swz = false
				break
			}
		}
		if is_swz && base != "in_surf" && base != "haati_ubo" {
			if len(base) >= 2 && base[0] == '(' && _matching_close_paren(base, 0) == len(base) - 1 {
				base = strings.trim_space(base[1 : len(base) - 1])
			}
			return base, swz
		}
	}
	return s, ""
}

// Verifies that `expr_raw` is genuinely a direct wire or exact emitter coercion from `(sn, src_pin, swz)`
// to `dst_t` — rejecting real user math/comparison/truncation expressions like `float(in_surf.uv.x >= 0.5)`
// or `float(int(in_surf.time))` so they stay intact in a `Custom_GLSL_Block`!
@(private = "file")
_verify_emitted_coercion :: proc(
	sn:       ^Mat_Node_V2,
	src_pin:  i32,
	base_id:  string,
	swz:      string,
	dst_t:    GLSL_Type,
	expr_raw: string,
) -> (ok: bool, out_swz: string) {
	if sn == nil || int(src_pin) < 0 || int(src_pin) >= len(sn.outputs) do return false, ""
	norm_raw := _glsl_norm_expr(expr_raw, context.temp_allocator)
	if norm_raw == "" do return false, ""

	src_t := sn.outputs[src_pin].type
	is_float_backed_ubo := sn.kind == .Uniform_Param && (sn.value_type == .Bool || sn.value_type == .Int || sn.value_type == .UInt)
	ubo_expr := base_id
	if sn.kind == .Uniform_Param {
		if sn.value_type == .Bool      do ubo_expr = fmt.tprintf("(%s >= 0.5)", base_id)
		else if sn.value_type == .Int  do ubo_expr = fmt.tprintf("int(round(%s))", base_id)
		else if sn.value_type == .UInt do ubo_expr = fmt.tprintf("uint(max(round(%s), 0.0))", base_id)
	}

	// Candidate 1: exact emitted coercion using `swz` (and bare `base_id` ONLY when not silently dropping
	// float-backed UBO conversion semantics into a mismatched destination type like `float(flag)`!)
	for use_swz in ([?]string{swz, ""}) {
		if use_swz == "" && swz == "" && base_id == "" do continue
		for base_form, bf_i in ([?]string{ubo_expr, base_id}) {
			if bf_i == 1 && is_float_backed_ubo && dst_t != src_t do continue
			eff_t := src_t
			e := base_form
			if use_swz != "" {
				e = fmt.tprintf("%s.%s", base_form, use_swz)
				eff_t = _swizzle_result_type(src_t, use_swz)
			}
			if _glsl_norm_expr(e, context.temp_allocator) == norm_raw {
				return true, use_swz
			}
			emitted := _coerce_glsl_expr(e, eff_t, dst_t)
			if _glsl_norm_expr(emitted, context.temp_allocator) == norm_raw {
				return true, use_swz
			}
			// Also accept single-paren variant of ternary/compare emitted around `((u >= 0.5))`
			if strings.contains(emitted, "((") {
				collapsed, _ := strings.replace_all(emitted, "((", "(", context.temp_allocator)
				collapsed, _ = strings.replace_all(collapsed, "))", ")", context.temp_allocator)
				if _glsl_norm_expr(collapsed, context.temp_allocator) == norm_raw {
					return true, use_swz
				}
			}
		}
		if swz == "" do break
	}
	return false, ""
}

// Lifts a `.shader.glsl` source file into a live `Mat_Graph_V2` using `cat`.
// Automatically parses samplers, MaterialUBO uniforms, catalog function calls,
// constants, Surface_Output assignments, and preserves any unrecognized GLSL
// statements verbatim in `.Custom_GLSL_Block` nodes!
mat_v2_lift_glsl_to_graph :: proc(
	src:         string,
	cat:         ^GLSL_Node_Catalog,
	shader_name: string = "CustomSurface",
	alloc        := context.allocator,
) -> (g: Mat_Graph_V2, ok: bool, err_line: int, err_msg: string) {
	if strings.trim_space(src) == "" {
		return {}, false, 1, "Empty GLSL source"
	}
	if bok, bline, bmsg := _check_glsl_braces(src); !bok {
		return {}, false, bline, bmsg
	}

	mat_graph_v2_init(&g, shader_name, alloc)
	in_id  := mat_graph_v2_add_surface_input(&g, {40, 120})
	out_id := mat_graph_v2_add_surface_output(&g, {760, 120})

	// Map GLSL identifier -> (node_id, out_pin_idx)
	Env_Binding :: struct { node_id: i32, pin_idx: i32 }
	env := make(map[string]Env_Binding, 64, context.temp_allocator)
	for f, fi in _SURF_IN_FIELDS {
		env[fmt.tprintf("in_surf.%s", f.name)] = {in_id, i32(fi)}
	}

	lines := strings.split_lines(src, context.temp_allocator)
	in_ubo := false
	in_surface_eval := false
	pending_surface_eval_brace := false
	surface_eval_found := false
	seen_ubo := false
	in_main_fn := false
	main_brace_depth := 0
	top_brace_depth := 0
	eval_brace_depth := 0
	in_block_comment := false
	sampler_y: f32 = 20
	ubo_y: f32 = 340

	// Strip `/* ... */` block comments across lines while preserving `// ...` metadata on non-comment code.
	strip_block_comments :: proc(line: string, in_blk: ^bool, alloc := context.temp_allocator) -> string {
		sb := strings.builder_make(0, len(line), alloc)
		i := 0
		n := len(line)
		for i < n {
			if in_blk^ {
				if i + 1 < n && line[i] == '*' && line[i + 1] == '/' {
					in_blk^ = false
					i += 2
				} else {
					i += 1
				}
				continue
			}
			if i + 1 < n && line[i] == '/' && line[i + 1] == '/' {
				strings.write_string(&sb, line[i:])
				break
			}
			if i + 1 < n && line[i] == '/' && line[i + 1] == '*' {
				in_blk^ = true
				i += 2
				continue
			}
			strings.write_byte(&sb, line[i])
			i += 1
		}
		return strings.to_string(sb)
	}

	append_glsl_section :: proc(dst: ^string, line: string, a: runtime.Allocator) {
		if dst^ == "" {
			dst^ = strings.clone(line, a)
		} else {
			prev := dst^
			dst^ = strings.concatenate({prev, "\n", line}, a)
			delete(prev, a)
		}
	}

	eval_lines := make([dynamic]string, 0, 32, context.temp_allocator)
	ubo_inst_name := ""
	ubo_fields := make([dynamic]string, 0, 8, context.temp_allocator)
	ubo_raw_lines := make([dynamic]string, 0, 16, context.temp_allocator)
	ubo_has_pp := false
	ubo_seen_open_brace := false
	in_preamble_pp_cont := false
	top_pp_depth := 0
	top_pp_has_decl := false
	in_top_pp_macro_cont := false
	top_pp_buf := make([dynamic]string, 0, 8, context.temp_allocator)
	_flush_top_pp_buf :: proc(
		g:               ^Mat_Graph_V2,
		buf:             ^[dynamic]string,
		has_decl:        ^bool,
		alloc:           runtime.Allocator,
		append_fn:       proc(dst: ^string, line: string, a: runtime.Allocator),
	) {
		if len(buf^) == 0 do return
		dst := has_decl^ ? &g.post_ubo_glsl : &g.preamble_glsl
		for pl in buf^ do append_fn(dst, pl, alloc)
		clear(buf)
		has_decl^ = false
	}

	for raw_ln, li in lines {
		_ = li
		cleaned_ln := strip_block_comments(raw_ln, &in_block_comment, context.temp_allocator)
		ln := strings.trim_space(cleaned_ln)
		if ln == "" do continue

		// Extract optional trailing `// @default(...) @range(...)` metadata
		comment_part := ""
		code := ln
		if ci := strings.index(code, "//"); ci >= 0 {
			comment_part = strings.trim_space(code[ci + 2:])
			code = strings.trim_space(code[:ci])
		}
		if code == "" do continue

		// Skip `void main() { ... }` boilerplate block after `surface_eval` while preserving helper funcs.
		if in_main_fn {
			for bi in 0 ..< len(code) {
				if code[bi] == '{' do main_brace_depth += 1
				else if code[bi] == '}' && main_brace_depth > 0 do main_brace_depth -= 1
			}
			if main_brace_depth == 0 do in_main_fn = false
			continue
		}

		// 1. User `sampler2D` bindings (`layout(set = 2, binding = N) uniform sampler2D <name>;`)
		if !in_ubo && !in_surface_eval && strings.contains(code, "uniform sampler2D") {
			b_idx: u32 = 0
			if bi := strings.index(code, "binding"); bi >= 0 {
				after := code[bi + len("binding"):]
				if eq := strings.index_byte(after, '='); eq >= 0 {
					num_s := strings.trim_space(after[eq + 1:])
					end_n := 0
					for end_n < len(num_s) && num_s[end_n] >= '0' && num_s[end_n] <= '9' do end_n += 1
					if parsed, pok := strconv.parse_uint(num_s[:end_n]); pok {
						b_idx = u32(parsed)
					}
				}
			}
			if b_idx < engine.SHADER_USER_MAX_SAMPLERS {
				after_s := strings.trim_space(code[strings.index(code, "sampler2D") + len("sampler2D"):])
				sname := strings.trim_space(strings.trim_suffix(after_s, ";"))
				if sname != "" {
					sid := mat_graph_v2_add_sampler_node(&g, sname, b_idx, {}, "", true, {40, sampler_y})
					sampler_y += 90
					env[sname] = {sid, 0}
				}
			}
			continue
		}

		// 2. `MaterialUBO` block (`set = 3, binding = 1`), supporting both multi-line and single-line
		//    declarations as well as arbitrary UBO instance names (`} ubo;` -> normalized to `haati_ubo`).
		_parse_ubo_fields_chunk :: proc(
			g:            ^Mat_Graph_V2,
			chunk:        string,
			comment_part: string,
			ubo_y:        ^f32,
			env:          ^map[string]Env_Binding,
			ubo_fields:   ^[dynamic]string,
		) {
			decls := strings.split(chunk, ";", context.temp_allocator)
			for raw_d in decls {
				stmt := strings.trim_space(raw_d)
				if stmt == "" do continue
				toks := strings.fields(stmt, context.temp_allocator)
				if len(toks) < 2 do continue
				ut := glsl_type_from_name(toks[0])
				if ti := strings.index(comment_part, "@type("); ti >= 0 {
					after_t := comment_part[ti + len("@type("):]
					if cp_t := strings.index_byte(after_t, ')'); cp_t > 0 {
						if tagged_t := glsl_type_from_name(strings.trim_space(after_t[:cp_t])); tagged_t != .Unknown {
							ut = tagged_t
						}
					}
				}
				uname := toks[1]
				if ut == .Unknown || uname == "" do continue
				def_v := [4]f32{1, 1, 1, 1}
				if ut == .Float do def_v = {0, 0, 0, 0}
				has_r := false
				r_min: f32 = 0
				r_max: f32 = 1
				if di := strings.index(comment_part, "@default("); di >= 0 {
					after := comment_part[di + len("@default("):]
					if cp := strings.index_byte(after, ')'); cp > 0 {
						parts := strings.split(after[:cp], ",", context.temp_allocator)
						for p, pi in parts {
							if pi >= 4 do break
							if fv, fok := strconv.parse_f32(strings.trim_space(p)); fok {
								def_v[pi] = fv
							}
						}
					}
				}
				if ri := strings.index(comment_part, "@range("); ri >= 0 {
					after := comment_part[ri + len("@range("):]
					if cp := strings.index_byte(after, ')'); cp > 0 {
						rstr := after[:cp]
						if dots := strings.index(rstr, ".."); dots > 0 {
							lo, ok_lo := strconv.parse_f32(strings.trim_space(rstr[:dots]))
							hi, ok_hi := strconv.parse_f32(strings.trim_space(rstr[dots + 2:]))
							if ok_lo && ok_hi {
								has_r = true; r_min = lo; r_max = hi
							}
						}
					}
				}
				ubo_key := fmt.tprintf("haati_ubo.%s", uname)
				if ubo_key not_in env^ {
					uid := mat_graph_v2_add_uniform_node(g, uname, ut, def_v, {40, ubo_y^}, has_r, r_min, r_max)
					ubo_y^ += 105
					if uname not_in env^ {
						env^[uname] = {uid, 0}
					}
					env^[ubo_key] = {uid, 0}
					append(ubo_fields, uname)
				}
			}
		}
		_extract_ubo_inst :: proc(after_brace: string) -> string {
			t := strings.trim_space(strings.trim_suffix(strings.trim_space(after_brace), ";"))
			is_id0 :: #force_inline proc(c: byte) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' }
			is_id  :: #force_inline proc(c: byte) -> bool { return is_id0(c) || (c >= '0' && c <= '9') }
			if len(t) == 0 || !is_id0(t[0]) do return ""
			i := 1
			for i < len(t) && is_id(t[i]) do i += 1
			return t[:i]
		}
		if !in_ubo && !in_surface_eval && strings.contains(code, "uniform MaterialUBO") {
			in_ubo = true
			seen_ubo = true
			in_preamble_pp_cont = false
			clear(&ubo_raw_lines)
			ubo_has_pp = false
			ob := strings.index_byte(code, '{')
			cb := strings.index_byte(code, '}')
			ubo_seen_open_brace = (ob >= 0)
			if ob >= 0 {
				inner := code[ob + 1:]
				if cb > ob {
					inner = code[ob + 1 : cb]
					in_ubo = false
					if inst := _extract_ubo_inst(code[cb + 1:]); inst != "" {
						ubo_inst_name = inst
					}
				}
				if strings.trim_space(inner) != "" {
					append(&ubo_raw_lines, inner)
				}
				_parse_ubo_fields_chunk(&g, inner, comment_part, &ubo_y, &env, &ubo_fields)
			} else if cb >= 0 {
				in_ubo = false
				if inst := _extract_ubo_inst(code[cb + 1:]); inst != "" {
					ubo_inst_name = inst
				}
			}
			continue
		}
		if in_ubo {
			eff_code := code
			eff_raw  := cleaned_ln
			if !ubo_seen_open_brace {
				if ob := strings.index_byte(eff_code, '{'); ob >= 0 {
					ubo_seen_open_brace = true
					eff_code = strings.trim_space(eff_code[ob + 1:])
					if raw_ob := strings.index_byte(eff_raw, '{'); raw_ob >= 0 {
						eff_raw = eff_raw[raw_ob + 1:]
					}
					if eff_code == "" do continue
				} else if !strings.has_prefix(eff_code, "#") {
					continue
				}
			}
			if cb := strings.index_byte(eff_code, '}'); cb >= 0 {
				if cb > 0 {
					if strings.has_prefix(strings.trim_space(eff_code[:cb]), "#") {
						ubo_has_pp = true
					} else {
						_parse_ubo_fields_chunk(&g, eff_code[:cb], comment_part, &ubo_y, &env, &ubo_fields)
					}
					if raw_cb := strings.index_byte(eff_raw, '}'); raw_cb > 0 {
						append(&ubo_raw_lines, strings.trim_right_space(eff_raw[:raw_cb]))
					}
				}
				if inst := _extract_ubo_inst(eff_code[cb + 1:]); inst != "" {
					ubo_inst_name = inst
				}
				if ubo_has_pp && len(ubo_raw_lines) > 0 {
					for rl in ubo_raw_lines {
						append_glsl_section(&g.raw_ubo_glsl, rl, alloc)
					}
				}
				in_ubo = false
				continue
			}
			append(&ubo_raw_lines, eff_raw)
			if strings.has_prefix(eff_code, "#") {
				ubo_has_pp = true
			} else {
				_parse_ubo_fields_chunk(&g, eff_code, comment_part, &ubo_y, &env, &ubo_fields)
			}
			continue
		}

		// 3. `void surface_eval(...) { ... }` (supports both K&R and Allman brace-on-next-line!)
		if pending_surface_eval_brace {
			if strings.has_prefix(code, "{") {
				pending_surface_eval_brace = false
				in_surface_eval = true
				surface_eval_found = true
				eval_brace_depth = 1
				rest := strings.trim_space(code[1:])
				if rest != "" do append(&eval_lines, rest)
				continue
			}
			pending_surface_eval_brace = false
		}
		if !in_surface_eval && !surface_eval_found && strings.contains(code, "surface_eval") && strings.index_byte(code, '(') >= 0 {
			if ob := strings.index_byte(code, '{'); ob >= 0 {
				in_surface_eval = true
				surface_eval_found = true
				eval_brace_depth = 1
				rest := strings.trim_space(code[ob + 1:])
				if rest != "" do append(&eval_lines, rest)
				continue
			} else if !strings.has_suffix(code, ";") {
				pending_surface_eval_brace = true
				continue
			}
		}
		if !in_surface_eval {
			// Skip generated `void main() { ... }` entry point (exact `void main(` match so helpers like `void main_helper(` stay intact!)
			is_void_main := false
			if surface_eval_found {
				if mi := strings.index(code, "void"); mi >= 0 {
					after_void := strings.trim_left_space(code[mi + 4:])
					if strings.has_prefix(after_void, "main") {
						after_main := strings.trim_left_space(after_void[4:])
						if strings.has_prefix(after_main, "(") {
							is_void_main = true
						}
					}
				}
			}
			if is_void_main {
				for bi in 0 ..< len(code) {
					if code[bi] == '{' do main_brace_depth += 1
					else if code[bi] == '}' && main_brace_depth > 0 do main_brace_depth -= 1
				}
				if main_brace_depth > 0 || !strings.contains(code, "}") {
					in_main_fn = true
				}
				continue
			}
			// Preserve custom top-level `#include`/`#define` directives before MaterialUBO in `preamble_glsl`,
			// and all helper functions/consts/structs in `post_ubo_glsl` (emitted after `MaterialUBO` so helpers
			// can read UBO uniforms and function bodies can never split across preamble/post-UBO!).
			is_boilerplate := strings.has_prefix(code, "#version") ||
			                  strings.has_prefix(code, "layout(") ||
			                  strings.contains(code, "mat_lib/haati_surface.glsl") ||
			                  strings.has_prefix(code, "//")
			if !is_boilerplate {
				is_pp_if := strings.has_prefix(code, "#if")
				is_pp_endif := strings.has_prefix(code, "#endif")
				if top_pp_depth > 0 {
					append(&top_pp_buf, cleaned_ln)
					for bi in 0 ..< len(code) {
						if code[bi] == '{' do top_brace_depth += 1
						else if code[bi] == '}' && top_brace_depth > 0 do top_brace_depth -= 1
					}
					if in_top_pp_macro_cont {
						in_top_pp_macro_cont = strings.has_suffix(strings.trim_right_space(code), "\\")
					} else if is_pp_if {
						top_pp_depth += 1
						in_top_pp_macro_cont = strings.has_suffix(strings.trim_right_space(code), "\\")
					} else if is_pp_endif {
						top_pp_depth -= 1
						in_top_pp_macro_cont = false
						if top_pp_depth == 0 {
							_flush_top_pp_buf(&g, &top_pp_buf, &top_pp_has_decl, alloc, append_glsl_section)
						}
					} else if strings.has_prefix(code, "#") {
						in_top_pp_macro_cont = strings.has_suffix(strings.trim_right_space(code), "\\")
					} else {
						top_pp_has_decl = true
					}
				} else if !seen_ubo && !surface_eval_found && top_brace_depth == 0 && is_pp_if {
					top_pp_depth = 1
					top_pp_has_decl = false
					in_top_pp_macro_cont = strings.has_suffix(strings.trim_right_space(code), "\\")
					append(&top_pp_buf, cleaned_ln)
				} else if !seen_ubo && !surface_eval_found && top_brace_depth == 0 && (in_preamble_pp_cont || strings.has_prefix(code, "#")) {
					append_glsl_section(&g.preamble_glsl, cleaned_ln, alloc)
					in_preamble_pp_cont = strings.has_suffix(strings.trim_right_space(code), "\\")
				} else {
					in_preamble_pp_cont = false
					append_glsl_section(&g.post_ubo_glsl, cleaned_ln, alloc)
					for bi in 0 ..< len(code) {
						if code[bi] == '{' do top_brace_depth += 1
						else if code[bi] == '}' && top_brace_depth > 0 do top_brace_depth -= 1
					}
				}
			}
			continue
		}

		// Collect lines inside `surface_eval(...) { ... }` until its matching closing `}`
		if code == "}" && eval_brace_depth == 1 {
			in_surface_eval = false
			eval_brace_depth = 0
			continue
		}
		for bi in 0 ..< len(code) {
			if code[bi] == '{' do eval_brace_depth += 1
			else if code[bi] == '}' && eval_brace_depth > 0 do eval_brace_depth -= 1
		}
		if eval_brace_depth == 0 {
			// Line ended `surface_eval` with a trailing `}` — preserve any code before that final `}`
			if trimmed_end := strings.trim_space(strings.trim_suffix(code, "}")); trimmed_end != "" {
				append(&eval_lines, trimmed_end)
			}
			in_surface_eval = false
			continue
		}
		append(&eval_lines, code)
	}
	_flush_top_pp_buf(&g, &top_pp_buf, &top_pp_has_decl, alloc, append_glsl_section)

	// If the lifted shader used a custom MaterialUBO instance name (e.g. `} ubo;`), register
	// `<inst>.<field>` in `env` and normalize `<inst>.<field>` -> `haati_ubo.<field>` across
	// helper code and `surface_eval` so emitted GLSL (`} haati_ubo;`) stays 100% valid!
	if ubo_inst_name != "" && ubo_inst_name != "haati_ubo" && len(ubo_fields) > 0 {
		ubo_field_set := make(map[string]bool, len(ubo_fields), context.temp_allocator)
		for uf in ubo_fields {
			ubo_field_set[uf] = true
			if ref, ok_r := env[fmt.tprintf("haati_ubo.%s", uf)]; ok_r {
				env[fmt.tprintf("%s.%s", ubo_inst_name, uf)] = ref
			} else if ref2, ok_r2 := env[uf]; ok_r2 {
				env[fmt.tprintf("%s.%s", ubo_inst_name, uf)] = ref2
			}
		}
		_rewrite_ubo_inst_refs :: proc(src: string, inst: string, fields: map[string]bool, alloc: runtime.Allocator) -> string {
			if src == "" || !strings.contains(src, inst) do return src
			is_id0 :: #force_inline proc(c: byte) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' }
			is_id  :: #force_inline proc(c: byte) -> bool { return is_id0(c) || (c >= '0' && c <= '9') }
			sb := strings.builder_make(0, len(src) + 16, alloc)
			n := len(src)
			i := 0
			in_line_c := false
			in_blk_c := false
			in_str := false
			for i < n {
				c := src[i]
				if in_line_c {
					strings.write_byte(&sb, c)
					if c == '\n' do in_line_c = false
					i += 1
					continue
				}
				if in_blk_c {
					strings.write_byte(&sb, c)
					if c == '*' && i + 1 < n && src[i + 1] == '/' {
						strings.write_byte(&sb, '/')
						in_blk_c = false
						i += 2
						continue
					}
					i += 1
					continue
				}
				if in_str {
					strings.write_byte(&sb, c)
					if c == '\\' && i + 1 < n {
						strings.write_byte(&sb, src[i + 1])
						i += 2
						continue
					}
					if c == '"' do in_str = false
					i += 1
					continue
				}
				if c == '/' && i + 1 < n && src[i + 1] == '/' {
					in_line_c = true
					strings.write_string(&sb, "//")
					i += 2
					continue
				}
				if c == '/' && i + 1 < n && src[i + 1] == '*' {
					in_blk_c = true
					strings.write_string(&sb, "/*")
					i += 2
					continue
				}
				if c == '"' {
					in_str = true
					strings.write_byte(&sb, c)
					i += 1
					continue
				}
				if is_id0(c) {
					j := i + 1
					for j < n && is_id(src[j]) do j += 1
					tok := src[i:j]
					prev_dot := false
					pb := i - 1
					for pb >= 0 && (src[pb] == ' ' || src[pb] == '\t') do pb -= 1
					if pb >= 0 && src[pb] == '.' do prev_dot = true
					if !prev_dot && tok == inst {
						k := j
						for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
						if k < n && src[k] == '.' {
							f0 := k + 1
							for f0 < n && (src[f0] == ' ' || src[f0] == '\t') do f0 += 1
							if f0 < n && is_id0(src[f0]) {
								f1 := f0 + 1
								for f1 < n && is_id(src[f1]) do f1 += 1
								if fields[src[f0:f1]] {
									strings.write_string(&sb, "haati_ubo.")
									strings.write_string(&sb, src[f0:f1])
									i = f1
									continue
								}
							}
						}
					}
					strings.write_string(&sb, tok)
					i = j
					continue
				}
				strings.write_byte(&sb, c)
				i += 1
			}
			return strings.to_string(sb)
		}
		if g.post_ubo_glsl != "" {
			rew := _rewrite_ubo_inst_refs(g.post_ubo_glsl, ubo_inst_name, ubo_field_set, context.temp_allocator)
			if rew != g.post_ubo_glsl {
				delete(g.post_ubo_glsl, alloc)
				g.post_ubo_glsl = strings.clone(rew, alloc)
			}
		}
		for ei in 0 ..< len(eval_lines) {
			eval_lines[ei] = _rewrite_ubo_inst_refs(eval_lines[ei], ubo_inst_name, ubo_field_set, context.temp_allocator)
		}
	}

	// Group collected `surface_eval` lines into complete top-level statements (balancing `{...}` and `(...)`,
	// joining multi-line declarations/expressions, preserving `#...` directives, and keeping `else`/`else if`
	// attached to its preceding `if` block so `Surface_Output` assignments can NEVER wedge between them!).
	top_stmts := make([dynamic]string, 0, len(eval_lines), context.temp_allocator)
	cur_sb := strings.builder_make(0, 128, context.temp_allocator)
	b_depth := 0
	p_depth := 0
	starts_with_else :: proc(s: string) -> bool {
		if !strings.has_prefix(s, "else") do return false
		if len(s) == 4 do return true
		c := s[4]
		return c == ' ' || c == '\t' || c == '{'
	}
	flush_stmt :: proc(stmts: ^[dynamic]string, sb: ^strings.Builder, attach_else: bool) {
		txt := strings.trim_space(strings.to_string(sb^))
		strings.builder_reset(sb)
		if txt == "" do return
		if attach_else && len(stmts^) > 0 {
			stmts^[len(stmts^) - 1] = strings.concatenate({stmts^[len(stmts^) - 1], "\n", txt}, context.temp_allocator)
		} else {
			append(stmts, strings.clone(txt, context.temp_allocator))
		}
	}
	cur_is_else := false
	pp_depth := 0
	in_pp_cont := false
	for ln in eval_lines {
		if in_pp_cont {
			if strings.builder_len(cur_sb) > 0 do strings.write_byte(&cur_sb, '\n')
			strings.write_string(&cur_sb, ln)
			if !strings.has_suffix(strings.trim_right_space(ln), "\\") {
				in_pp_cont = false
				if pp_depth == 0 && b_depth == 0 && p_depth == 0 {
					flush_stmt(&top_stmts, &cur_sb, false)
					cur_is_else = false
				}
			}
			continue
		}
		is_pp_if := strings.has_prefix(ln, "#if")
		is_pp_endif := strings.has_prefix(ln, "#endif")
		if pp_depth > 0 {
			if strings.builder_len(cur_sb) > 0 do strings.write_byte(&cur_sb, '\n')
			strings.write_string(&cur_sb, ln)
			if is_pp_if {
				pp_depth += 1
			} else if is_pp_endif {
				pp_depth -= 1
				if pp_depth == 0 && b_depth == 0 && p_depth == 0 {
					flush_stmt(&top_stmts, &cur_sb, false)
					cur_is_else = false
				}
			}
			continue
		}
		if b_depth == 0 && p_depth == 0 && strings.builder_len(cur_sb) == 0 {
			if is_pp_if {
				pp_depth = 1
				strings.write_string(&cur_sb, ln)
				continue
			}
			if strings.has_prefix(ln, "#") {
				if strings.has_suffix(strings.trim_right_space(ln), "\\") {
					in_pp_cont = true
					strings.write_string(&cur_sb, ln)
				} else {
					append(&top_stmts, ln)
				}
				continue
			}
			cur_is_else = starts_with_else(ln)
		}
		if strings.builder_len(cur_sb) > 0 do strings.write_byte(&cur_sb, '\n')
		strings.write_string(&cur_sb, ln)
		if is_pp_if {
			pp_depth += 1
		}
		for bi in 0 ..< len(ln) {
			switch ln[bi] {
			case '{': b_depth += 1
			case '}': if b_depth > 0 do b_depth -= 1
			case '(': p_depth += 1
			case ')': if p_depth > 0 do p_depth -= 1
			}
		}
		if pp_depth == 0 && b_depth == 0 && p_depth == 0 && (strings.has_suffix(ln, ";") || strings.has_suffix(ln, "}")) {
			flush_stmt(&top_stmts, &cur_sb, cur_is_else)
			cur_is_else = false
		}
	}
	if strings.builder_len(cur_sb) > 0 {
		flush_stmt(&top_stmts, &cur_sb, cur_is_else)
	}

	// Helper to wire an expression into `dst_id, dst_pin` (or store as default literal)
	wire_expr :: proc(
		g:          ^Mat_Graph_V2,
		env:        ^map[string]Env_Binding,
		dst_id:     i32,
		dst_pin:    i32,
		expr_raw:   string,
	) -> bool {
		expr, swz := _strip_coercion_wrapper(expr_raw)
		if eb, hit := env^[expr]; hit {
			dn := mat_graph_v2_find_node(g, dst_id)
			sn := mat_graph_v2_find_node(g, eb.node_id)
			if dn != nil && sn != nil && int(dst_pin) >= 0 && int(dst_pin) < len(dn.inputs) {
				if v_ok, v_swz := _verify_emitted_coercion(sn, eb.pin_idx, expr, swz, dn.inputs[dst_pin].type, expr_raw); v_ok {
					return mat_graph_v2_connect(g, eb.node_id, eb.pin_idx, dst_id, dst_pin, v_swz)
				}
			}
		}
		if lit, lok := _try_parse_glsl_literal(expr_raw); lok {
			if dn := mat_graph_v2_find_node(g, dst_id); dn != nil && int(dst_pin) >= 0 && int(dst_pin) < len(dn.inputs) {
				dn.inputs[dst_pin].default_val = lit
				return true
			}
		}
		return false
	}

	out_assigned := make(map[int]bool, len(_SURF_OUT_FIELDS), context.temp_allocator)
	any_out_assigned := false
	seen_out_surf_barrier := false
	for code in top_stmts {
		is_single_stmt := strings.index_byte(code, '{') < 0 && strings.index_byte(code, '}') < 0 && !strings.has_prefix(code, "#")

		// Case A: top-level `out_surf.<field> = <expr>;` (only BEFORE any `out_surf.`-touching / post-barrier
		// Custom_GLSL_Block, only for the FIRST assignment to each field, and only when RHS does not read `out_surf.*`
		// so interleaved imperative statements & overrides NEVER reorder across Surface_Output!)
		if !seen_out_surf_barrier && is_single_stmt && strings.has_prefix(code, "out_surf.") && strings.has_suffix(code, ";") {
			stmt := strings.trim_space(code[:len(code) - 1])
			if eq := strings.index_byte(stmt, '='); eq > len("out_surf.") && (eq + 1 >= len(stmt) || stmt[eq + 1] != '=') {
				field := strings.trim_space(stmt[len("out_surf.") : eq])
				rhs   := strings.trim_space(stmt[eq + 1:])
				if field == "unlit" && (rhs == "true" || rhs == "false") {
					g.unlit = (rhs == "true")
					any_out_assigned = true
					continue
				}
				matched_pin := -1
				for f, fi in _SURF_OUT_FIELDS {
					if f.name == field {
						matched_pin = fi
						break
					}
				}
				if matched_pin >= 0 && !out_assigned[matched_pin] && !strings.contains(rhs, "out_surf.") {
					out_assigned[matched_pin] = true
					any_out_assigned = true
					if field == "alpha_cutoff" {
						if lit, lok := _try_parse_glsl_literal(rhs); lok {
							g.alpha_cutoff = lit[0]
						}
					}
					if !wire_expr(&g, &env, out_id, i32(matched_pin), rhs) {
						// Complex RHS expression -> wrap verbatim in Custom_GLSL_Block and wire to output pin!
						ft := _SURF_OUT_FIELDS[matched_pin].type
						vname := fmt.tprintf("expr_%s", field)
						custom_stmt := fmt.tprintf("%s %s = %s;", glsl_type_name(ft), vname, rhs)
						cid := mat_graph_v2_add_custom_block(&g, fmt.tprintf("GLSL: %s", field), custom_stmt, vname, ft)
						env[vname] = {cid, 0}
						_ = mat_graph_v2_connect(&g, cid, 0, out_id, i32(matched_pin))
					}
					continue
				}
			}
		}

		// Case B: `<type> <var> = <rhs>;` (handles both single-line and multi-line declarations; skipped once post-barrier so ordering stays 1:1!)
		if !seen_out_surf_barrier && is_single_stmt && strings.has_suffix(code, ";") {
			stmt := strings.trim_space(code[:len(code) - 1])
			if eq := strings.index_byte(stmt, '='); eq > 0 && (eq + 1 >= len(stmt) || stmt[eq + 1] != '=') {
				lhs := strings.trim_space(stmt[:eq])
				rhs := strings.trim_space(stmt[eq + 1:])
				ltoks := strings.fields(lhs, context.temp_allocator)
				if len(ltoks) == 2 {
					vt := glsl_type_from_name(ltoks[0])
					vname := ltoks[1]
					if vt != .Unknown && vname != "" {
						// Subcase B1: Catalog function call `<fn>(<args...>)` where matching `)` ends `rhs`!
						if op := strings.index_byte(rhs, '('); op > 0 && _matching_close_paren(rhs, op) == len(rhs) - 1 {
							fname := strings.trim_space(rhs[:op])
							if tmpl, found := glsl_catalog_find(cat, fname); found {
								args := _split_glsl_args(rhs[op + 1 : len(rhs) - 1], context.temp_allocator)
								if len(args) == len(tmpl.params) {
									fid := mat_graph_v2_add_func_node(&g, tmpl, {340, 160}, vname)
									all_args_wired := true
									for arg, ai in args {
										if !wire_expr(&g, &env, fid, i32(ai), arg) {
											all_args_wired = false
											break
										}
									}
									if all_args_wired {
										env[vname] = {fid, 0}
										continue
									}
									// Unliftable inline arg expression -> keep statement verbatim in Custom_GLSL_Block!
									_ = mat_graph_v2_remove_node(&g, fid)
								}
							}
						}
						// Subcase B2: Pure constant literal
						if lit, lok := _try_parse_glsl_literal(rhs); lok {
							cid := mat_graph_v2_add_const_node(&g, vt, lit, {220, 220}, vname)
							env[vname] = {cid, 0}
							continue
						}
						// Subcase B3: Arbitrary hand-written GLSL assignment -> verbatim Custom_GLSL_Block!
						cb_id := mat_graph_v2_add_custom_block(&g, fmt.tprintf("GLSL: %s", vname), code, vname, vt)
						env[vname] = {cb_id, 0}
						continue
					}
				}
			}
		}

		// Case C: Any other GLSL control-flow / preprocessor / post-surface statement -> verbatim Custom_GLSL_Block!
		touches_out := strings.contains(code, "out_surf")
		mutates_after_out := false
		if any_out_assigned && !touches_out {
			for wid in _glsl_collect_block_defs_and_writes(code, context.temp_allocator) {
				if wid in env {
					mutates_after_out = true
					break
				}
			}
		}
		if touches_out || mutates_after_out {
			seen_out_surf_barrier = true
		}
		cb_id := mat_graph_v2_add_custom_block(&g, "Custom GLSL", code, "", .Float)
		if seen_out_surf_barrier {
			if cbn := mat_graph_v2_find_node(&g, cb_id); cbn != nil {
				cbn.post_surface = true
			}
		}
	}

	if !surface_eval_found {
		mat_graph_v2_destroy(&g)
		return {}, false, 1, "Missing `void surface_eval(Surface_Input, inout Surface_Output)`"
	}

	// Clean deterministic left-to-right topological auto-layout (overridden by `.mgraph` sidecar when present).
	_mat_v2_auto_layout(&g)
	return g, true, 0, ""
}

@(private = "file")
_mat_v2_auto_layout :: proc(g: ^Mat_Graph_V2) {
	if g == nil || len(g.nodes) == 0 do return
	depth := make(map[i32]int, len(g.nodes), context.temp_allocator)

	calc_depth :: proc(g: ^Mat_Graph_V2, nid: i32, depth: ^map[i32]int, guard := 0) -> int {
		if guard > 32 do return 0
		if d, hit := depth^[nid]; hit do return d
		n := mat_graph_v2_find_node(g, nid)
		if n == nil do return 0
		if n.kind == .Surface_Input || n.kind == .Sampler_Decl || n.kind == .Uniform_Param || n.kind == .Constant {
			depth^[nid] = 0
			return 0
		}
		best := 0
		for &inp in n.inputs {
			if inp.connected && inp.src.node_id > 0 {
				d := calc_depth(g, inp.src.node_id, depth, guard + 1) + 1
				if d > best do best = d
			}
		}
		if best == 0 && n.kind == .Surface_Output do best = 2
		depth^[nid] = best
		return best
	}

	max_d := 0
	for &n in g.nodes {
		if n.kind == .Comment_Box do continue
		d := calc_depth(g, n.id, &depth)
		if d > max_d do max_d = d
	}

	col_y := make([]f32, max_d + 2, context.temp_allocator)
	for i in 0 ..< len(col_y) do col_y[i] = 40.0

	for &n in g.nodes {
		if n.kind == .Comment_Box do continue
		d := depth[n.id]
		if n.kind == .Surface_Output do d = max(max_d, 2)
		n.pos = {40.0 + f32(d) * 260.0, col_y[d]}
		row_h := f32(max(len(n.inputs), len(n.outputs)) * 24 + 78)
		col_y[d] += row_h + 26.0
	}
}
