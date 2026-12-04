package material_studio

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import engine "haati:engine"
import inspector "haati:editor/inspector"
import asset_pipeline "haati:engine_editor/asset_pipeline"

// ─────────────────────────────────────────────────────────────────────────────
// FULL-GRAPH RECURSIVE GLSL CODEGEN & CENTRALIZED PIPELINE SHADER COMPILER
// ─────────────────────────────────────────────────────────────────────────────

@(private = "file")
_GLSL_Emit_Ctx :: struct {
	nodes:       []Mat_Graph_Node,
	param_names: map[i32]string,
	emitted:     map[i32]bool,
	body:        strings.Builder,
}

@(private = "file")
_ctx_find_node :: proc(ctx: ^_GLSL_Emit_Ctx, id: i32) -> ^Mat_Graph_Node {
	if id <= 0 do return nil
	for &n in ctx.nodes {
		if n.id == id do return &n
	}
	return nil
}

@(private = "file")
_sanitize_glsl_ident :: proc(raw: string, fallback_id: i32, used: ^map[string]bool, alloc := context.temp_allocator) -> string {
	sb := strings.builder_make(context.temp_allocator)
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
		"u_emission", "u_pbr", "u_fresnel_color", "u_fresnel_exp",
		"u_bump_strength", "u_bump_height_ratio", "u_bump_ref_plane",
		"uv", "base", "albedo", "emissive", "metallic", "rough", "ao",
		"V", "N", "lo", "out_color", "tex", "main",
	}
	for r in reserved {
		if base == r {
			base = fmt.tprintf("p_%s", base)
			break
		}
	}
	cand := base
	suffix := 1
	for used[cand] {
		cand = fmt.tprintf("%s_%d", base, suffix)
		suffix += 1
	}
	used[cand] = true
	res, _ := strings.clone(cand, alloc)
	return res
}

@(private = "file")
_glsl_vec4_lit :: #force_inline proc(c: [4]f32) -> string {
	return fmt.tprintf("vec4(%.4f, %.4f, %.4f, %.4f)", c.r, c.g, c.b, c.a)
}

@(private = "file")
_glsl_swizzle_expr :: proc(var_expr: string, out_pin: u8) -> string {
	switch out_pin {
	case 0: return var_expr
	case 1: return fmt.tprintf("vec4((%s).rgb, 1.0)", var_expr)
	case 2: return fmt.tprintf("vec4(vec3((%s).r), 1.0)", var_expr)
	case 3: return fmt.tprintf("vec4(vec3((%s).g), 1.0)", var_expr)
	case 4: return fmt.tprintf("vec4(vec3((%s).b), 1.0)", var_expr)
	case 5: return fmt.tprintf("vec4(vec3((%s).a), 1.0)", var_expr)
	}
	return var_expr
}

@(private = "file")
_emit_pin_or_fallback :: proc(ctx: ^_GLSL_Emit_Ctx, n: ^Mat_Graph_Node, pin_idx: int, fallback_expr: string, depth: int) -> string {
	if n == nil || pin_idx < 0 || pin_idx >= MAT_MAX_IN_PINS || n.in_node_id[pin_idx] <= 0 || depth > 24 {
		return fallback_expr
	}
	src_var := _emit_node_glsl(ctx, n.in_node_id[pin_idx], depth + 1)
	if len(src_var) == 0 do return fallback_expr
	return _glsl_swizzle_expr(src_var, n.in_src_out_pin[pin_idx])
}

@(private = "file")
_emit_node_glsl :: proc(ctx: ^_GLSL_Emit_Ctx, node_id: i32, depth: int = 0) -> string {
	if node_id <= 0 || depth > 24 do return ""
	n := _ctx_find_node(ctx, node_id)
	if n == nil do return ""

	var_name := fmt.tprintf("n_%d", n.id)
	if ctx.emitted[n.id] {
		return var_name
	}
	ctx.emitted[n.id] = true

	expr := "vec4(1.0)"
	switch n.kind {
	case .UV_Panner:
		base_uv := "uv"
		if n.in_node_id[0] > 0 {
			in_uv := _emit_pin_or_fallback(ctx, n, 0, "vec4(uv, 0.0, 1.0)", depth)
			base_uv = fmt.tprintf("(%s).xy", in_uv)
		}
		rad := n.uv_rot_deg * 0.0174532925
		fmt.sbprintf(&ctx.body, "    vec2 uv_p0_%d = ((%s) - vec2(0.5)) * vec2(%.4f, %.4f);\n", n.id, base_uv, n.uv_scale.x, n.uv_scale.y)
		if abs(n.uv_rot_deg) > 0.001 {
			fmt.sbprintf(&ctx.body, "    float ca_%d = cos(%.6f); float sa_%d = sin(%.6f);\n", n.id, rad, n.id, rad)
			fmt.sbprintf(&ctx.body, "    vec2 uv_rot_%d = vec2(uv_p0_%d.x * ca_%d - uv_p0_%d.y * sa_%d, uv_p0_%d.x * sa_%d + uv_p0_%d.y * ca_%d) + vec2(0.5) + vec2(%.4f, %.4f);\n",
				n.id, n.id, n.id, n.id, n.id, n.id, n.id, n.id, n.id, n.uv_offset.x, n.uv_offset.y)
			expr = fmt.tprintf("vec4(fract(uv_rot_%d), 0.0, 1.0)", n.id)
		} else {
			fmt.sbprintf(&ctx.body, "    vec2 uv_off_%d = uv_p0_%d + vec2(0.5) + vec2(%.4f, %.4f);\n", n.id, n.id, n.uv_offset.x, n.uv_offset.y)
			expr = fmt.tprintf("vec4(fract(uv_off_%d), 0.0, 1.0)", n.id)
		}

	case .Texture_Sample:
		samp_uv := "uv"
		if n.in_node_id[0] > 0 {
			in_uv := _emit_pin_or_fallback(ctx, n, 0, "vec4(uv, 0.0, 1.0)", depth)
			samp_uv = fmt.tprintf("(%s).xy", in_uv)
		}
		if n.uv_scale != {1, 1} || n.uv_offset != {0, 0} {
			samp_uv = fmt.tprintf("((%s) * vec2(%.4f, %.4f) + vec2(%.4f, %.4f))", samp_uv, n.uv_scale.x, n.uv_scale.y, n.uv_offset.x, n.uv_offset.y)
		}
		expr = fmt.tprintf("(texture(tex, %s) * %s)", samp_uv, _glsl_vec4_lit(n.col_a))

	case .Proc_Pattern:
		samp_uv := "uv"
		if n.in_node_id[0] > 0 {
			in_uv := _emit_pin_or_fallback(ctx, n, 0, "vec4(uv, 0.0, 1.0)", depth)
			samp_uv = fmt.tprintf("(%s).xy", in_uv)
		}
		sc := max(n.proc_scale, 0.5)
		fmt.sbprintf(&ctx.body, "    vec2 cell_%d = floor((%s) * %.4f);\n", n.id, samp_uv, sc)
		fmt.sbprintf(&ctx.body, "    float pat_m_%d = mod(cell_%d.x + cell_%d.y, 2.0);\n", n.id, n.id, n.id)
		expr = fmt.tprintf("mix(%s, %s, pat_m_%d)", _glsl_vec4_lit(n.col_a), _glsl_vec4_lit(n.col_b), n.id)

	case .Color_Constant:
		expr = _glsl_vec4_lit(n.col_a)

	case .Scalar_Constant:
		sv := mat_graph_eval_scalar_node(n.scalar_val, n.clamp_enabled, n.clamp_min, n.clamp_max)
		expr = fmt.tprintf("vec4(%.4f, %.4f, %.4f, 1.0)", sv, sv, sv)

	case .Named_Param:
		pname := ctx.param_names[n.id] or_else fmt.tprintf("p_param_%d", n.id)
		switch n.param_type {
		case .Float_Param:
			if n.clamp_enabled {
				lo := min(n.clamp_min, n.clamp_max)
				hi := max(n.clamp_min, n.clamp_max)
				expr = fmt.tprintf("vec4(vec3(clamp(%s, %.4f, %.4f)), 1.0)", pname, lo, hi)
			} else {
				expr = fmt.tprintf("vec4(vec3(%s), 1.0)", pname)
			}
		case .Bool_Switch:
			if n.in_node_id[0] > 0 || n.in_node_id[1] > 0 {
				t_expr := _emit_pin_or_fallback(ctx, n, 0, _glsl_vec4_lit(n.col_a), depth)
				f_expr := _emit_pin_or_fallback(ctx, n, 1, _glsl_vec4_lit(n.col_b), depth)
				expr = fmt.tprintf("((%s >= 0.5) ? (%s) : (%s))", pname, t_expr, f_expr)
			} else {
				expr = fmt.tprintf("vec4(vec3((%s >= 0.5) ? 1.0 : 0.0), 1.0)", pname)
			}
		case .Vec2_Param:
			expr = fmt.tprintf("vec4(%s, 0.0, 1.0)", pname)
		case .Vec3_Param:
			expr = fmt.tprintf("vec4(%s, 1.0)", pname)
		case .Vec4_Param:
			expr = pname
		}

	case .Math_Blend:
		a_expr := _emit_pin_or_fallback(ctx, n, 0, _glsl_vec4_lit(n.col_a), depth)
		b_expr := _emit_pin_or_fallback(ctx, n, 1, _glsl_vec4_lit(n.col_b), depth)
		t_expr := fmt.tprintf("%.4f", clamp(n.mix_factor, 0.0, 1.0))
		if n.in_node_id[2] > 0 {
			f_in := _emit_pin_or_fallback(ctx, n, 2, "vec4(0.5)", depth)
			t_expr = fmt.tprintf("clamp((%s).r, 0.0, 1.0)", f_in)
		}
		fmt.sbprintf(&ctx.body, "    vec4 a_%d = %s; vec4 b_%d = %s; float t_%d = %s;\n", n.id, a_expr, n.id, b_expr, n.id, t_expr)
		an := fmt.tprintf("a_%d", n.id)
		bn := fmt.tprintf("b_%d", n.id)
		tn := fmt.tprintf("t_%d", n.id)
		switch n.blend_op {
		case .Multiply:
			expr = fmt.tprintf("vec4(mix(%s.rgb, %s.rgb * %s.rgb, %s), %s.a)", an, an, bn, tn, an)
		case .Add:
			expr = fmt.tprintf("vec4(%s.rgb + %s.rgb * %s, %s.a)", an, bn, tn, an)
		case .Subtract:
			expr = fmt.tprintf("vec4(max(%s.rgb - %s.rgb * %s, vec3(0.0)), %s.a)", an, bn, tn, an)
		case .Divide:
			expr = fmt.tprintf("vec4(%s.rgb / max(abs(%s.rgb), vec3(0.001)), %s.a)", an, bn, an)
		case .Lerp_Mix:
			expr = fmt.tprintf("mix(%s, %s, %s)", an, bn, tn)
		case .Overlay:
			fmt.sbprintf(&ctx.body, "    vec3 ov_%d = mix(2.0 * %s.rgb * %s.rgb, vec3(1.0) - 2.0 * (vec3(1.0) - %s.rgb) * (vec3(1.0) - %s.rgb), step(vec3(0.5), %s.rgb));\n",
				n.id, an, bn, an, bn, an)
			expr = fmt.tprintf("vec4(mix(%s.rgb, ov_%d, %s), %s.a)", an, n.id, tn, an)
		case .Screen:
			expr = fmt.tprintf("vec4(mix(%s.rgb, vec3(1.0) - (vec3(1.0) - %s.rgb) * (vec3(1.0) - %s.rgb), %s), %s.a)", an, an, bn, tn, an)
		case .Power:
			pw := max(n.contrast_pow, 0.05)
			expr = fmt.tprintf("vec4(pow(max(%s.rgb, vec3(0.0001)), vec3(%.4f)), %s.a)", an, pw, an)
		case .One_Minus:
			expr = fmt.tprintf("vec4(vec3(1.0) - %s.rgb, %s.a)", an, an)
		case .Min_Val:
			expr = fmt.tprintf("vec4(min(%s.rgb, %s.rgb), %s.a)", an, bn, an)
		case .Max_Val:
			expr = fmt.tprintf("vec4(max(%s.rgb, %s.rgb), %s.a)", an, bn, an)
		}

	case .Channel_Adjust:
		in_expr := _emit_pin_or_fallback(ctx, n, 0, "vec4(1.0)", depth)
		fmt.sbprintf(&ctx.body, "    vec4 ch_%d = %s;\n", n.id, in_expr)
		cn := fmt.tprintf("ch_%d", n.id)
		switch n.swizzle {
		case .RGBA:
		case .RGB_No_Alpha: fmt.sbprintf(&ctx.body, "    %s = vec4(%s.rgb, 1.0);\n", cn, cn)
		case .RRRR_Mask:    fmt.sbprintf(&ctx.body, "    %s = vec4(vec3(%s.r), 1.0);\n", cn, cn)
		case .GGGG_Mask:    fmt.sbprintf(&ctx.body, "    %s = vec4(vec3(%s.g), 1.0);\n", cn, cn)
		case .BBBB_Mask:    fmt.sbprintf(&ctx.body, "    %s = vec4(vec3(%s.b), 1.0);\n", cn, cn)
		case .AAAA_Mask:    fmt.sbprintf(&ctx.body, "    %s = vec4(vec3(%s.a), 1.0);\n", cn, cn)
		case .Invert_RGB:   fmt.sbprintf(&ctx.body, "    %s = vec4(vec3(1.0) - %s.rgb, %s.a);\n", cn, cn, cn)
		}
		pw := clamp(n.contrast_pow, 0.05, 16.0)
		expr = fmt.tprintf("vec4(pow(max(%s.rgb + vec3(%.4f), vec3(0.0001)), vec3(%.4f)), %s.a)", cn, n.brightness, pw, cn)

	case .Bump_Offset:
		uv_in := _emit_pin_or_fallback(ctx, n, 0, "vec4(uv, 0.0, 1.0)", depth)
		h_in  := _emit_pin_or_fallback(ctx, n, 1, "vec4(vec3(dot(texture(tex, uv).rgb, vec3(0.299, 0.587, 0.114))), 1.0)", depth)
		fmt.sbprintf(&ctx.body, "    float h_s_%d = dot((%s).rgb, vec3(0.299, 0.587, 0.114));\n", n.id, h_in)
		fmt.sbprintf(&ctx.body, "    float h_rat_%d = (abs(u_bump_height_ratio) > 1e-4) ? u_bump_height_ratio : %.4f;\n", n.id, n.bump_height_ratio)
		fmt.sbprintf(&ctx.body, "    float h_ref_%d = (u_bump_ref_plane > 1e-4) ? u_bump_ref_plane : %.4f;\n", n.id, n.bump_ref_plane)
		expr = fmt.tprintf("vec4(fract((%s).xy + (h_s_%d - h_ref_%d) * h_rat_%d * V.xy), h_s_%d, 1.0)", uv_in, n.id, n.id, n.id, n.id)

	case .Bump_Normal:
		h_in := _emit_pin_or_fallback(ctx, n, 0, "vec4(texture(tex, uv).rgb, 1.0)", depth)
		fmt.sbprintf(&ctx.body, "    float b_str_%d = (u_bump_strength > 1e-4) ? u_bump_strength : %.4f;\n", n.id, n.bump_strength)
		fmt.sbprintf(&ctx.body, "    float b_lum_%d = dot((%s).rgb, vec3(0.299, 0.587, 0.114));\n", n.id, h_in)
		fmt.sbprintf(&ctx.body, "    vec3 b_n_%d = normalize(frag_n - (dFdx(frag_world_pos) * dFdx(b_lum_%d) + dFdy(frag_world_pos) * dFdy(b_lum_%d)) * (b_str_%d * 8.0));\n",
			n.id, n.id, n.id, n.id)
		expr = fmt.tprintf("vec4(b_n_%d * 0.5 + vec3(0.5), 1.0)", n.id)

	case .Fresnel_Halo:
		n_use := "frag_n"
		if n.in_node_id[0] > 0 {
			n_in := _emit_pin_or_fallback(ctx, n, 0, "vec4(0.5, 0.5, 1.0, 1.0)", depth)
			fmt.sbprintf(&ctx.body, "    vec3 fn_%d = normalize((%s).xyz * 2.0 - vec3(1.0));\n", n.id, n_in)
			n_use = fmt.tprintf("fn_%d", n.id)
		}
		fmt.sbprintf(&ctx.body, "    float f_exp_%d = (u_fresnel_exp > 1e-3) ? u_fresnel_exp : %.4f;\n", n.id, max(n.fresnel_exp, 0.05))
		fmt.sbprintf(&ctx.body, "    vec3  f_col_%d = (dot(u_fresnel_color.rgb, u_fresnel_color.rgb) > 1e-4) ? u_fresnel_color.rgb : vec3(%.4f, %.4f, %.4f);\n",
			n.id, n.col_a.r, n.col_a.g, n.col_a.b)
		fmt.sbprintf(&ctx.body, "    float rim_%d = %.4f + (1.0 - %.4f) * pow(max(1.0 - clamp(dot(%s, V), 0.0, 1.0), 0.0001), f_exp_%d);\n",
			n.id, n.fresnel_base, n.fresnel_base, n_use, n.id)
		if n.in_node_id[1] > 0 {
			base_in := _emit_pin_or_fallback(ctx, n, 1, "vec4(0.0, 0.0, 0.0, 1.0)", depth)
			expr = fmt.tprintf("vec4((%s).rgb + f_col_%d * rim_%d * %.4f, (%s).a)", base_in, n.id, n.id, n.col_a.a, base_in)
		} else {
			expr = fmt.tprintf("vec4(f_col_%d * rim_%d, clamp(rim_%d * %.4f, 0.0, 1.0))", n.id, n.id, n.id, n.col_a.a)
		}

	case .Material_Output, .Comment_Box:
		expr = _glsl_vec4_lit(n.col_a)
	}

	fmt.sbprintf(&ctx.body, "    vec4 %s = %s;\n", var_name, expr)
	return var_name
}

// Generates a complete, valid `#version 450` PBR + DDGI + Shadows + HDR Emissive fragment shader
// by recursively emitting SSA GLSL expressions for all wired nodes reaching `Material_Output`.
mat_graph_generate_glsl :: proc(nodes: []Mat_Graph_Node, mat_label := "CustomMaterial", alloc := context.temp_allocator) -> (glsl: string, ok: bool, err: string) {
	val_ok, val_err := mat_graph_validate_nodes(nodes)
	if !val_ok {
		return "", false, strings.clone(val_err, alloc)
	}

	out_node: ^Mat_Graph_Node = nil
	for &n in nodes {
		if n.kind == .Material_Output {
			out_node = &n
			break
		}
	}
	if out_node == nil {
		return "", false, strings.clone("Missing Material_Output node", alloc)
	}

	used_names := make(map[string]bool, 32, context.temp_allocator)
	ctx := _GLSL_Emit_Ctx{
		nodes       = nodes,
		param_names = make(map[i32]string, 16, context.temp_allocator),
		emitted     = make(map[i32]bool, len(nodes) * 2, context.temp_allocator),
		body        = strings.builder_make(context.temp_allocator),
	}

	// Sanitize and deduplicate every Named_Param GLSL UBO identifier first.
	for &n in nodes {
		if n.kind != .Named_Param do continue
		raw_name := string(n.param_name_buf[:clamp(n.param_name_len, 0, len(n.param_name_buf))])
		ctx.param_names[n.id] = _sanitize_glsl_ident(raw_name, n.id, &used_names, context.temp_allocator)
	}

	// Emit SSA expressions for every wired pin on Material_Output BEFORE assembling final assignments.
	base_expr     := _emit_pin_or_fallback(&ctx, out_node, 0, "texture(tex, uv)", 0)
	metallic_expr := _emit_pin_or_fallback(&ctx, out_node, 1, fmt.tprintf("vec4(%.4f)", clamp(out_node.out_metallic, 0, 1)), 0)
	rough_expr    := _emit_pin_or_fallback(&ctx, out_node, 2, fmt.tprintf("vec4(%.4f)", clamp(out_node.out_roughness, 0.04, 1)), 0)
	normal_wired  := out_node.in_node_id[3] > 0
	normal_expr   := _emit_pin_or_fallback(&ctx, out_node, 3, "vec4(0.5, 0.5, 1.0, 1.0)", 0)
	emis_wired    := out_node.in_node_id[4] > 0
	emis_expr     := _emit_pin_or_fallback(&ctx, out_node, 4, "vec4(0.0)", 0)
	epow_wired    := out_node.in_node_id[5] > 0
	epow_expr     := _emit_pin_or_fallback(&ctx, out_node, 5, fmt.tprintf("vec4(%.4f)", max(out_node.out_emission_intensity, 0)), 0)
	ao_wired      := out_node.in_node_id[6] > 0
	ao_expr       := _emit_pin_or_fallback(&ctx, out_node, 6, fmt.tprintf("vec4(%.4f)", clamp(out_node.out_ao_strength, 0, 1)), 0)
	opacity_wired := out_node.in_node_id[7] > 0
	opacity_expr  := _emit_pin_or_fallback(&ctx, out_node, 7, "base", 0)

	// Also evaluate any unconnected Fresnel_Halo nodes as additive rim accents only if explicitly standalone.
	out_metallic  := clamp(out_node.out_metallic, 0, 1)
	out_roughness := clamp(out_node.out_roughness, 0.04, 1)
	out_em_pow    := max(out_node.out_emission_intensity, 0)
	if emis_wired && out_em_pow <= 0.001 && !epow_wired {
		out_em_pow = 4.0
	}

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "// Auto-Generated Full-Graph PBR Shader by Haati Material Studio for '%s'\n", mat_label)
	fmt.sbprintln(&sb, "#version 450\n")
	fmt.sbprintln(&sb, "layout(location = 0) in vec2 frag_uv;")
	fmt.sbprintln(&sb, "layout(location = 1) in vec4 frag_color;")
	fmt.sbprintln(&sb, "layout(location = 2) in vec3 frag_normal;")
	fmt.sbprintln(&sb, "layout(location = 3) in vec3 frag_world_pos;\n")
	fmt.sbprintln(&sb, "layout(set = 2, binding = 0) uniform sampler2D tex;\n")
	fmt.sbprintln(&sb, "#include \"lighting_common.glsl\"\n")

	fmt.sbprintln(&sb, "layout(set = 3, binding = 1) uniform MaterialUBO {")
	fmt.sbprintln(&sb, "    vec4  u_emission;")
	fmt.sbprintln(&sb, "    vec4  u_pbr;")
	fmt.sbprintln(&sb, "    vec4  u_fresnel_color;")
	fmt.sbprintln(&sb, "    float u_fresnel_exp;")
	fmt.sbprintln(&sb, "    float u_bump_strength;")
	fmt.sbprintln(&sb, "    float u_bump_height_ratio;")
	fmt.sbprintln(&sb, "    float u_bump_ref_plane;")
	for &n in nodes {
		if n.kind != .Named_Param do continue
		pname := ctx.param_names[n.id]
		switch n.param_type {
		case .Float_Param, .Bool_Switch:
			fmt.sbprintf(&sb, "    float %s;\n", pname)
		case .Vec2_Param:
			fmt.sbprintf(&sb, "    vec2  %s;\n", pname)
		case .Vec3_Param:
			fmt.sbprintf(&sb, "    vec3  %s;\n", pname)
		case .Vec4_Param:
			fmt.sbprintf(&sb, "    vec4  %s;\n", pname)
		}
	}
	fmt.sbprintln(&sb, "};\n")

	fmt.sbprintln(&sb, "layout(location = 0) out vec4 out_color;\n")
	fmt.sbprintln(&sb, "void main() {")
	fmt.sbprintln(&sb, "    if (ddgi_scroll_count[0].w > 0.5 && !gl_FrontFacing) {")
	fmt.sbprintln(&sb, "        out_color = vec4(-10.0, 0.0, 0.0, 1.0);")
	fmt.sbprintln(&sb, "        return;")
	fmt.sbprintln(&sb, "    }")
	fmt.sbprintln(&sb, "    vec3 V = normalize(cam_pos.xyz - frag_world_pos);")
	fmt.sbprintln(&sb, "    vec3 frag_n = normalize(frag_normal);")
	fmt.sbprintln(&sb, "    vec2 uv = frag_uv;")
	fmt.sbprintln(&sb, "")
	strings.write_string(&sb, strings.to_string(ctx.body))
	fmt.sbprintln(&sb, "")
	fmt.sbprintf(&sb, "    vec4 base = (%s) * %s * frag_color;\n", base_expr, _glsl_vec4_lit(out_node.col_a))
	if opacity_wired {
		fmt.sbprintf(&sb, "    float out_alpha = clamp((%s).a, 0.0, 1.0);\n", opacity_expr)
	} else {
		fmt.sbprintln(&sb, "    float out_alpha = base.a;")
	}
	if out_node.out_alpha_cutoff > 0.001 {
		fmt.sbprintf(&sb, "    if (out_alpha < %.4f) discard;\n", clamp(out_node.out_alpha_cutoff, 0, 1))
	}
	fmt.sbprintln(&sb, "    vec3 albedo = srgb_to_linear(clamp(base.rgb, vec3(0.0), vec3(1.0)));")
	if normal_wired {
		fmt.sbprintf(&sb, "    vec3 N = normalize((%s).xyz * 2.0 - vec3(1.0));\n", normal_expr)
	} else {
		fmt.sbprintln(&sb, "    vec3 N = frag_n;")
	}
	if out_node.in_node_id[1] > 0 {
		fmt.sbprintf(&sb, "    float metallic = clamp((u_pbr.y > 0.001) ? u_pbr.x : (%s).r, 0.0, 1.0);\n", metallic_expr)
	} else {
		fmt.sbprintf(&sb, "    float metallic = clamp((u_pbr.y > 0.001) ? u_pbr.x : %.4f, 0.0, 1.0);\n", out_metallic)
	}
	if out_node.in_node_id[2] > 0 {
		fmt.sbprintf(&sb, "    float rough    = clamp((u_pbr.y > 0.001) ? u_pbr.y : (%s).r, 0.04, 1.0);\n", rough_expr)
	} else {
		fmt.sbprintf(&sb, "    float rough    = clamp((u_pbr.y > 0.001) ? u_pbr.y : %.4f, 0.04, 1.0);\n", out_roughness)
	}
	if ao_wired {
		fmt.sbprintf(&sb, "    float ao       = clamp((%s).r, 0.0, 1.0);\n", ao_expr)
	} else {
		fmt.sbprintln(&sb, "    float ao       = 1.0;")
	}

	fmt.sbprintln(&sb, "    const float EMISSIVE_HDR_SCALE = 2.0;")
	if epow_wired {
		fmt.sbprintf(&sb, "    float em_pow = max((%s).r, 0.0);\n", epow_expr)
	} else {
		fmt.sbprintf(&sb, "    float em_pow = %.4f;\n", out_em_pow)
	}
	if emis_wired {
		fmt.sbprintf(&sb, "    vec3 emissive = ((u_emission.w > 0.0001) ? max(u_emission.rgb, vec3(0.0)) : srgb_to_linear(max((%s).rgb, vec3(0.0))) * em_pow) * EMISSIVE_HDR_SCALE;\n", emis_expr)
	} else {
		fmt.sbprintln(&sb, "    vec3 emissive = max(u_emission.rgb, vec3(0.0)) * EMISSIVE_HDR_SCALE;")
	}

	fmt.sbprintln(&sb, "    const float PI = 3.14159265359;")
	fmt.sbprintln(&sb, "    float nov = max(dot(N, V), 1e-4);")
	fmt.sbprintln(&sb, "    vec3 f0 = mix(vec3(0.04), albedo, metallic);")
	fmt.sbprintln(&sb, "    vec3 diffuse_albedo = albedo * (1.0 - metallic);")
	fmt.sbprintln(&sb, "    float a = rough * rough; float a2 = a * a; float k = ((rough + 1.0) * (rough + 1.0)) / 8.0;")
	fmt.sbprintln(&sb, "    float dfao = (ddgi_scroll_count[0].w <= 0.5) ? eval_world_dfao(frag_world_pos, N) : 1.0;")
	fmt.sbprintln(&sb, "    float amb_enclosure = eval_ambient_enclosure(frag_world_pos, N);")
	fmt.sbprintln(&sb, "    vec3 lo = diffuse_albedo * (ambient_count.x * amb_enclosure) * ao * dfao + emissive;")
	fmt.sbprintln(&sb, "    bool probes_on = (probe_info.w > 0.5 && probe_info.x > 0.5) || (ddgi_info.x > 0.5);")
	fmt.sbprintln(&sb, "    if (probes_on) {")
	fmt.sbprintln(&sb, "        vec3 probe_spec = vec3(0.0); vec3 probe_diff = vec3(0.0);")
	fmt.sbprintln(&sb, "        float cov = eval_reflection_probes(frag_world_pos, N, reflect(-V, N), rough, probe_spec, probe_diff);")
	fmt.sbprintln(&sb, "        if (cov > 1e-4) {")
	fmt.sbprintln(&sb, "            vec3 f_amb = f0 + (max(vec3(1.0 - rough), f0) - f0) * pow(1.0 - nov, 5.0);")
	fmt.sbprintln(&sb, "            lo += probe_diff * diffuse_albedo * (1.0 - f_amb) * ao * dfao;")
	fmt.sbprintln(&sb, "            lo += probe_spec * f_amb * ((1.0 - rough) * (1.0 - rough)) * probe_info.y * ao;")
	fmt.sbprintln(&sb, "        }")
	fmt.sbprintln(&sb, "    }")
	fmt.sbprintln(&sb, "    int count = int(ambient_count.y);")
	fmt.sbprintln(&sb, "    bool dir_shadow_used = false;")
	fmt.sbprintln(&sb, "    for (int i = 0; i < count; ++i) {")
	fmt.sbprintln(&sb, "        GpuLight gl = lights[i];")
	fmt.sbprintln(&sb, "        vec3 l; vec3 L_to_frag; float dist = 0.0;")
	fmt.sbprintln(&sb, "        if (gl.pos_type.w < 0.5) { L_to_frag = gl.dir_range.xyz; l = -L_to_frag; } else { vec3 d = gl.pos_type.xyz - frag_world_pos; dist = length(d); l = d / max(dist, 1e-6); L_to_frag = -l; }")
	fmt.sbprintln(&sb, "        float nol = max(dot(N, l), 0.0);")
	fmt.sbprintln(&sb, "        float atten = light_attenuation(gl, L_to_frag, dist);")
	fmt.sbprintln(&sb, "        if (nol <= 0.0 || atten <= 1e-4) continue;")
	fmt.sbprintln(&sb, "        float shadow = 1.0;")
	fmt.sbprintln(&sb, "        if (gl.pos_type.w >= 0.5 || !dir_shadow_used) { shadow = eval_light_shadow(i, gl, frag_world_pos, N, L_to_frag, nol); if (gl.pos_type.w < 0.5 && gl.params.y < -1.5) dir_shadow_used = true; }")
	fmt.sbprintln(&sb, "        vec3 h = normalize(V + l); float noh = max(dot(N, h), 0.0); float denom = noh * noh * (a2 - 1.0) + 1.0;")
	fmt.sbprintln(&sb, "        float D = a2 / (PI * denom * denom); float G = (nol / (nol * (1.0 - k) + k)) * (nov / (nov * (1.0 - k) + k));")
	fmt.sbprintln(&sb, "        vec3 F = f0 + (1.0 - f0) * pow(1.0 - max(dot(h, V), 0.0), 5.0);")
	fmt.sbprintln(&sb, "        lo += (((vec3(1.0) - F) * diffuse_albedo) + (D * G * F) / max(4.0 * nol * nov, 1e-4)) * gl.color_outer.rgb * (nol * atten * shadow);")
	fmt.sbprintln(&sb, "    }")
	fmt.sbprintln(&sb, "    out_color = vec4(max(lo, vec3(0.0)), out_alpha);")
	fmt.sbprintln(&sb, "}")

	res, _ := strings.clone(strings.to_string(sb), alloc)
	return res, true, ""
}

// ─── Sandbox Pipeline Execution via Centralized `asset_pipeline` Toolchain ────

@(private)
_mat_sandbox_clear :: proc() {
	alloc := runtime.default_allocator()
	if _mat_sandbox.stage != .Idle {
		engine.bg_process_kill(&_mat_sandbox.bg_proc)
	}
	if len(_mat_sandbox.sandbox_glsl) > 0     do delete(_mat_sandbox.sandbox_glsl, alloc)
	if len(_mat_sandbox.sandbox_spv) > 0      do delete(_mat_sandbox.sandbox_spv, alloc)
	if len(_mat_sandbox.sandbox_msl) > 0      do delete(_mat_sandbox.sandbox_msl, alloc)
	if len(_mat_sandbox.log_path) > 0         do delete(_mat_sandbox.log_path, alloc)
	if len(_mat_sandbox.target_glsl_path) > 0 do delete(_mat_sandbox.target_glsl_path, alloc)
	if len(_mat_sandbox.target_mat_path) > 0  do delete(_mat_sandbox.target_mat_path, alloc)
	_mat_sandbox = {}
}

@(private)
_mat_sandbox_commit_validated_glsl :: proc() -> bool {
	src_bytes, rerr := os.read_entire_file(_mat_sandbox.sandbox_glsl, context.temp_allocator)
	if rerr != nil || len(src_bytes) == 0 {
		_set_mat_graph_status("Shader Sandbox error: validated GLSL missing")
		return false
	}
	_ = os.make_directory("assets")
	_ = os.make_directory("assets/shaders")
	if os.write_entire_file(_mat_sandbox.target_glsl_path, src_bytes) != nil {
		_set_mat_graph_status("Shader Sandbox error: failed writing target .glsl")
		return false
	}
	engine.asset_db_request_refresh()
	if !engine.asset_guid_is_empty(_mat_sandbox.mat_guid) {
		if gid, gok := engine.asset_db_lookup_guid_any(_mat_sandbox.target_glsl_path); gok {
			if existing_mat, lok := engine.material_load(_mat_sandbox.mat_guid); lok && existing_mat != nil {
				updated := engine.material_clone(existing_mat^, runtime.default_allocator())
				defer {
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					engine.cleanup_Material(&updated)
					context.allocator = prev_a
				}
				updated.custom_shader = gid
				engine.material_queue_commit(_mat_sandbox.mat_guid, updated)
				inspector.asset_doc_sync_material(_mat_sandbox.mat_guid, updated, clear_dirty = false)
			}
		}
	}
	_set_mat_graph_status(fmt.tprintf("Sandbox validated & swapped GPU Shader '%s'!", _mat_sandbox.target_glsl_path))
	_record_overwatch(fmt.tprintf("Compiled & hot-swapped shader '%s'", filepath.base(_mat_sandbox.target_glsl_path)))
	_notify_material_saved()
	return true
}

@(private)
_mat_sandbox_tick :: proc() {
	if _mat_sandbox.stage == .Idle do return
	exited, exit_code := engine.bg_process_poll(&_mat_sandbox.bg_proc)
	if !exited do return

	if exit_code != 0 {
		err_bytes, _ := os.read_entire_file(_mat_sandbox.log_path, context.temp_allocator)
		first_line := strings.trim_space(string(err_bytes))
		if nl := strings.index_byte(first_line, '\n'); nl >= 0 do first_line = first_line[:nl]
		if len(first_line) > 120 do first_line = first_line[:120]
		_set_mat_graph_status(fmt.tprintf("Shader Sandbox REJECTED (kept live material): %s", first_line))
		_record_overwatch(fmt.tprintf("Shader compile REJECTED: %s", first_line))
		_mat_sandbox_clear()
		return
	}

	if _mat_sandbox.stage == .Glslc {
		_, spirv_bin, have_both := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
		if !have_both || len(spirv_bin) == 0 {
			_mat_sandbox_commit_validated_glsl()
			_mat_sandbox_clear()
			return
		}
		bp, started := engine.bg_process_start_to_file("", {
			spirv_bin, _mat_sandbox.sandbox_spv, "--msl", "--msl-decoration-binding", "--output", _mat_sandbox.sandbox_msl,
		}, nil, _mat_sandbox.log_path)
		if !started {
			_set_mat_graph_status("Shader Sandbox error: could not launch spirv-cross")
			_mat_sandbox_clear()
			return
		}
		_mat_sandbox.bg_proc = bp
		_mat_sandbox.stage = .Spirv_Cross
		return
	}

	if _mat_sandbox.stage == .Spirv_Cross {
		_mat_sandbox_commit_validated_glsl()
		_mat_sandbox_clear()
	}
}

@(private)
_compile_mat_graph_to_glsl_shader :: proc() -> bool {
	if _active_mat_path_len <= 0 do return false
	active_mat_path := _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
	if len(active_mat_path) == 0 do return false

	glsl_src, gen_ok, gen_err := mat_graph_generate_glsl(_mat_graph.nodes[:], filepath.base(active_mat_path), context.temp_allocator)
	if !gen_ok {
		_set_mat_graph_status(fmt.tprintf("Graph validation blocked compile: %s", gen_err))
		return false
	}

	mat_stem := strings.trim_suffix(filepath.base(active_mat_path), filepath.ext(active_mat_path))
	if len(mat_stem) == 0 do mat_stem = "CustomMaterial"

	_ = os.make_directory("builds")
	_ = os.make_directory("builds/sandbox_materials")
	sandbox_glsl := fmt.tprintf("builds/sandbox_materials/%s_graph.glsl", mat_stem)
	sandbox_spv  := fmt.tprintf("builds/sandbox_materials/%s_graph.spv", mat_stem)
	sandbox_msl  := fmt.tprintf("builds/sandbox_materials/%s_graph.msl", mat_stem)
	sandbox_log  := fmt.tprintf("builds/sandbox_materials/%s_graph.log", mat_stem)
	target_glsl  := fmt.tprintf("assets/shaders/%s_graph.glsl", mat_stem)

	if os.write_entire_file(sandbox_glsl, transmute([]u8)glsl_src) != nil {
		_set_mat_graph_status("Shader Sandbox error: could not write builds/sandbox_materials/")
		return false
	}

	_ = _save_mat_graph_to_connected_mat(force_bake = true)
	mat_guid: engine.Asset_GUID = {}
	if mid, mok := engine.asset_db_lookup_guid_any(active_mat_path); mok {
		mat_guid = mid
	}

	glslc_bin, _, _ := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
	if len(glslc_bin) == 0 {
		glslc_bin, _ = engine.resolve_host_tool("glslc", "tools/shader_tools", "MH_SHADER_TOOLS_DIR", false, context.temp_allocator)
	}
	if len(glslc_bin) == 0 {
		_mat_sandbox_clear()
		alloc := runtime.default_allocator()
		_mat_sandbox.sandbox_glsl     = strings.clone(sandbox_glsl, alloc)
		_mat_sandbox.target_glsl_path = strings.clone(target_glsl, alloc)
		_mat_sandbox.target_mat_path  = strings.clone(active_mat_path, alloc)
		_mat_sandbox.mat_guid         = mat_guid
		ok_c := _mat_sandbox_commit_validated_glsl()
		_mat_sandbox_clear()
		return ok_c
	}

	shaders_inc := asset_pipeline.shader_resolve_include_dir_path(context.temp_allocator)

	_mat_sandbox_clear()
	bp, started := engine.bg_process_start_to_file("", {
		glslc_bin, "-fshader-stage=frag", "-I", shaders_inc, sandbox_glsl, "-o", sandbox_spv,
	}, nil, sandbox_log)
	if !started {
		_set_mat_graph_status("Shader Sandbox error: could not launch glslc")
		return false
	}
	alloc := runtime.default_allocator()
	_mat_sandbox.stage            = .Glslc
	_mat_sandbox.bg_proc          = bp
	_mat_sandbox.sandbox_glsl     = strings.clone(sandbox_glsl, alloc)
	_mat_sandbox.sandbox_spv      = strings.clone(sandbox_spv, alloc)
	_mat_sandbox.sandbox_msl      = strings.clone(sandbox_msl, alloc)
	_mat_sandbox.log_path         = strings.clone(sandbox_log, alloc)
	_mat_sandbox.target_glsl_path = strings.clone(target_glsl, alloc)
	_mat_sandbox.target_mat_path  = strings.clone(active_mat_path, alloc)
	_mat_sandbox.mat_guid         = mat_guid
	_set_mat_graph_status("Compiling shader in builds/sandbox_materials/...")
	_record_overwatch(fmt.tprintf("Started shader sandbox compile for '%s'", filepath.base(active_mat_path)))
	return true
}
