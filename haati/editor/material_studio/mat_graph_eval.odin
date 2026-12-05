package material_studio

import "base:runtime"
import "core:c"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import stbi "vendor:stb/image"
import im "haati:external/odin-imgui"
import inspector "haati:editor/inspector"
import engine "haati:engine"
import file_exp "haati:editor/file_explorer"
import cad_csg "haati:packages/cad_csg"
import gfx "haati:engine/gfx"

// ─────────────────────────────────────────────────────────────────────────────
// MATERIAL GRAPH ASSET RESOLUTION (CENTRALIZED ASSETDB), CPU EVALUATION & BAKING
// ─────────────────────────────────────────────────────────────────────────────

// One-shot per-material folder cache so we never scan disk inside the UI frame loop.
@(private) _last_refreshed_mat_buf:  [512]u8
@(private) _last_refreshed_mat_len:  int
@(private) _cached_best_tex_mat_buf: [512]u8
@(private) _cached_best_tex_mat_len: int
@(private) _cached_best_tex_res_buf: [512]u8
@(private) _cached_best_tex_res_len: int

invalidate_folder_tex_cache :: proc() {
	_cached_best_tex_mat_len = 0
}

resolve_disk_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	return _resolve_disk_path_from_db_path(path, alloc)
}

collect_all_project_textures :: proc(priority_dir := "", alloc := context.temp_allocator) -> [dynamic]string {
	return _collect_all_project_textures(priority_dir, alloc)
}

save_and_preview_connected_material :: proc(mat_path: string, mat_guid: engine.Asset_GUID, mat_val: engine.Material, sync_graph := true, allow_defer := true) {
	_save_and_preview_connected_material(mat_path, mat_guid, mat_val, sync_graph, allow_defer)
}

@(private)
_resolve_disk_path_from_db_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	if len(path) == 0 do return ""
	clean_p, _ := filepath.clean(path, alloc)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", alloc)
	if os.exists(norm_p) do return norm_p
	ws_p := file_exp.resolve_workspace_path(norm_p, alloc)
	if os.exists(ws_p) do return ws_p
	if strings.has_prefix(norm_p, "packages/") {
		after_pkg := strings.trim_prefix(norm_p, "packages/")
		cand_ws := file_exp.resolve_workspace_path(fmt.tprintf("plugins/%s", after_pkg), alloc)
		if os.exists(cand_ws) do return cand_ws
		cand0 := fmt.tprintf("../plugins/%s", after_pkg)
		if os.exists(cand0) do return cand0
		cand1 := fmt.tprintf("plugins/%s", after_pkg)
		if os.exists(cand1) do return cand1
		cand2 := fmt.tprintf("haati/%s", norm_p)
		if os.exists(cand2) do return cand2
		for parent_pkg in ([?]string{"animation"}) {
			cand_sample_ws := file_exp.resolve_workspace_path(fmt.tprintf("plugins/%s/samples/%s", parent_pkg, after_pkg), alloc)
			if os.exists(cand_sample_ws) do return cand_sample_ws
			cand_sample := fmt.tprintf("plugins/%s/samples/%s", parent_pkg, after_pkg)
			if os.exists(cand_sample) do return cand_sample
		}
	}
	return norm_p
}

// Single-directory fallback only for headless / unindexed asset trees where AssetDB has not been populated.
@(private = "file")
_collect_single_dir_fallback :: proc(dir_path: string, exts: []string, out: ^[dynamic]string, alloc := context.temp_allocator) {
	if len(dir_path) == 0 || !os.is_dir(dir_path) do return
	fd, err := os.open(dir_path)
	if err != nil do return
	defer os.close(fd)
	fis, rerr := os.read_dir(fd, -1, context.temp_allocator)
	if rerr != nil do return
	for fi in fis {
		if fi.type == .Directory || strings.has_prefix(fi.name, ".") do continue
		lo_n := strings.to_lower(fi.name, context.temp_allocator)
		matched := false
		for ext in exts {
			if strings.has_suffix(lo_n, ext) {
				matched = true
				break
			}
		}
		if matched {
			rel_p := fmt.tprintf("%s/%s", strings.trim_right(dir_path, "/\\"), fi.name)
			norm_p, _ := strings.replace_all(rel_p, "\\", "/", alloc)
			append(out, norm_p)
		}
	}
}

@(private = "file")
_collect_project_assets_by_ext :: proc(exts: []string, priority_dir := "", fallback_roots: []string, alloc := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 32, alloc)

	db_paths := engine.asset_db_collect_paths_by_ext(exts, context.temp_allocator)
	if len(db_paths) > 0 {
		prio_disk := ""
		prio_db   := ""
		if len(priority_dir) > 0 && priority_dir != "." {
			p_clean, _ := filepath.clean(priority_dir, context.temp_allocator)
			p_norm, _ := strings.replace_all(p_clean, "\\", "/", context.temp_allocator)
			prio_disk = strings.to_lower(strings.trim_right(p_norm, "/"), context.temp_allocator)
			prio_db   = strings.to_lower(strings.trim_right(engine.asset_db_normalize_key(p_norm, context.temp_allocator), "/"), context.temp_allocator)
		}

		prio_list := make([dynamic]string, 0, 8, context.temp_allocator)
		rest_list := make([dynamic]string, 0, len(db_paths), context.temp_allocator)
		for path_key in db_paths {
			item_dir_lo := strings.to_lower(strings.trim_right(filepath.dir(path_key), "/\\"), context.temp_allocator)
			in_prio := (len(prio_db) > 0 && item_dir_lo == prio_db) || (len(prio_disk) > 0 && item_dir_lo == prio_disk)
			cloned, _ := strings.clone(path_key, alloc)
			if in_prio {
				append(&prio_list, cloned)
			} else {
				append(&rest_list, cloned)
			}
		}
		if len(prio_list) > 1 do slice.sort(prio_list[:])
		if len(rest_list) > 1 do slice.sort(rest_list[:])
		for s in prio_list do append(&out, s)
		for s in rest_list do append(&out, s)
		return out
	}

	if len(priority_dir) > 0 && priority_dir != "." {
		disk_d := _resolve_disk_path_from_db_path(priority_dir, context.temp_allocator)
		_collect_single_dir_fallback(disk_d, exts, &out, alloc)
	}
	for r in fallback_roots {
		_collect_single_dir_fallback(r, exts, &out, alloc)
	}
	return out
}

@(private)
_collect_all_project_textures :: proc(priority_dir := "", alloc := context.temp_allocator) -> [dynamic]string {
	exts := [4]string{".png", ".jpg", ".jpeg", ".bmp"}
	roots := [?]string{"assets", engine.engine_file_path("plugins/app/assets", context.temp_allocator)}
	return _collect_project_assets_by_ext(exts[:], priority_dir, roots[:], alloc)
}

@(private)
_collect_all_project_materials :: proc(alloc := context.temp_allocator) -> [dynamic]string {
	exts := [1]string{".mat"}
	roots := [?]string{"assets", engine.engine_file_path("plugins/app/assets", context.temp_allocator)}
	return _collect_project_assets_by_ext(exts[:], "", roots[:], alloc)
}

@(private)
_find_best_matching_texture_in_folder :: proc(mat_path: string, alloc := context.temp_allocator) -> string {
	disk_mat := _resolve_disk_path_from_db_path(mat_path, alloc)
	mat_dir  := filepath.dir(disk_mat)
	if len(mat_dir) == 0 || mat_dir == "." do return ""

	exts := [4]string{".png", ".jpg", ".jpeg", ".bmp"}
	candidates := make([dynamic]string, 0, 8, alloc)

	dir_db_lo   := strings.to_lower(strings.trim_right(engine.asset_db_normalize_key(mat_dir, context.temp_allocator), "/"), context.temp_allocator)
	dir_disk_lo := strings.to_lower(strings.trim_right(mat_dir, "/\\"), context.temp_allocator)
	db_texs := engine.asset_db_collect_paths_by_ext(exts[:], context.temp_allocator)
	for tp in db_texs {
		t_dir := strings.to_lower(strings.trim_right(filepath.dir(tp), "/\\"), context.temp_allocator)
		if t_dir == dir_db_lo || t_dir == dir_disk_lo {
			cloned, _ := strings.clone(tp, alloc)
			append(&candidates, cloned)
		}
	}
	if len(candidates) == 0 {
		_collect_single_dir_fallback(mat_dir, exts[:], &candidates, alloc)
	}
	if len(candidates) == 0 do return ""

	mat_stem := strings.to_lower(strings.trim_suffix(filepath.base(disk_mat), filepath.ext(disk_mat)), alloc)
	for c in candidates {
		lo_b := strings.to_lower(filepath.base(c), alloc)
		if strings.has_suffix(lo_b, "_graph.png") do continue
		if strings.contains(lo_b, "albedo") || strings.contains(lo_b, "basecolor") || strings.contains(lo_b, "diffuse") || strings.has_prefix(lo_b, mat_stem) {
			return c
		}
	}
	for c in candidates {
		lo_b := strings.to_lower(filepath.base(c), alloc)
		if strings.has_suffix(lo_b, "_graph.png") do continue
		if !strings.contains(lo_b, "normal") && !strings.contains(lo_b, "rough") && !strings.contains(lo_b, "metal") && !strings.contains(lo_b, "ao") && !strings.contains(lo_b, "emissive") {
			return c
		}
	}
	return ""
}

@(private)
_load_node_cpu_texture :: proc(n: ^Mat_Graph_Node, path: string) -> bool {
	if n == nil || len(path) == 0 do return false
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	disk_p := _resolve_disk_path_from_db_path(path, context.temp_allocator)
	clean_p, _ := filepath.clean(disk_p, context.temp_allocator)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)

	c_path := strings.clone_to_cstring(norm_p, context.temp_allocator)
	w, h, ch: i32
	raw_px := stbi.load(c_path, &w, &h, &ch, 4)
	if raw_px == nil || w <= 0 || h <= 0 {
		return false
	}
	defer stbi.image_free(raw_px)

	if n.cpu_pixels != nil do delete(n.cpu_pixels)
	if len(n.tex_path) > 0 do delete(n.tex_path)
	n.tex_path   = strings.clone(norm_p)
	n.cpu_w      = w
	n.cpu_h      = h
	byte_cnt    := int(w * h * 4)
	n.cpu_pixels = make([]u8, byte_cnt)
	mem.copy(raw_data(n.cpu_pixels), raw_px, byte_cnt)

	engine.asset_db_request_refresh()
	if tid, tok := engine.asset_db_lookup_guid_any(norm_p); tok {
		n.tex_guid = tid
	}
	_mat_graph.preview_dirty = true
	return true
}

mat_graph_eval_scalar_node :: proc(val: f32, clamp_enabled: bool, clamp_min, clamp_max: f32) -> f32 {
	if !clamp_enabled do return val
	lo := min(clamp_min, clamp_max)
	hi := max(clamp_min, clamp_max)
	return clamp(val, lo, hi)
}

@(private = "file")
_apply_out_pin_channel :: proc(c: [4]f32, out_pin: u8) -> [4]f32 {
	switch out_pin {
	case 0: return c
	case 1: return {c.r, c.g, c.b, 1.0}
	case 2: return {c.r, c.r, c.r, 1.0}
	case 3: return {c.g, c.g, c.g, 1.0}
	case 4: return {c.b, c.b, c.b, 1.0}
	case 5: return {c.a, c.a, c.a, 1.0}
	}
	return c
}

@(private = "file")
_wrap_uv_safe :: #force_inline proc "contextless" (v: f32) -> f32 {
	if !(v == v) || v > 1e6 || v < -1e6 do return 0.0
	w := v - math.floor(v)
	return clamp(w, 0.0, 0.999999)
}

@(private = "file")
_eval_graph_node_rgba :: proc(node_id: i32, u, v: f32, depth: int = 0, out_pin: u8 = 0) -> [4]f32 {
	if node_id <= 0 || depth > 10 do return {1, 1, 1, 1}
	n := _find_mat_node(node_id)
	if n == nil do return {1, 1, 1, 1}

	raw_out := [4]f32{1, 1, 1, 1}
	switch n.kind {
	case .UV_Panner:
		base_u, base_v := u, v
		if n.in_node_id[0] > 0 {
			uv_in := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0])
			base_u, base_v = uv_in.r, uv_in.g
		}
		u0 := (base_u - 0.5) * n.uv_scale.x
		v0 := (base_v - 0.5) * n.uv_scale.y
		rad := n.uv_rot_deg * (math.PI / 180.0)
		ca, sa := math.cos(rad), math.sin(rad)
		ru := (u0 * ca - v0 * sa) + 0.5 + n.uv_offset.x
		rv := (u0 * sa + v0 * ca) + 0.5 + n.uv_offset.y
		raw_out = {_wrap_uv_safe(ru), _wrap_uv_safe(rv), 0.0, 1.0}

	case .Texture_Sample:
		su, sv := u, v
		if n.in_node_id[0] > 0 {
			uv_in := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0])
			su, sv = uv_in.r, uv_in.g
		}
		su = _wrap_uv_safe(su * n.uv_scale.x + n.uv_offset.x)
		sv = _wrap_uv_safe(sv * n.uv_scale.y + n.uv_offset.y)
		if n.cpu_pixels != nil && n.cpu_w > 0 && n.cpu_h > 0 {
			px := clamp(int(su * f32(n.cpu_w)), 0, int(n.cpu_w) - 1)
			py := clamp(int(sv * f32(n.cpu_h)), 0, int(n.cpu_h) - 1)
			idx := (py * int(n.cpu_w) + px) * 4
			if idx >= 0 && idx + 3 < len(n.cpu_pixels) {
				raw_out = {
					(f32(n.cpu_pixels[idx + 0]) / 255.0) * n.col_a.r,
					(f32(n.cpu_pixels[idx + 1]) / 255.0) * n.col_a.g,
					(f32(n.cpu_pixels[idx + 2]) / 255.0) * n.col_a.b,
					(f32(n.cpu_pixels[idx + 3]) / 255.0) * n.col_a.a,
				}
			}
		} else {
			raw_out = n.col_a
		}

	case .Proc_Pattern:
		su, sv := u, v
		if n.in_node_id[0] > 0 {
			uv_in := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0])
			su, sv = uv_in.r, uv_in.g
		}
		if n.proc_cache == nil || n.proc_cache_w != 128 {
			prev_a := context.allocator
			context.allocator = runtime.default_allocator()
			if n.proc_cache != nil do delete(n.proc_cache)
			params := cad_csg.csg_default_proc_texture_params(n.proc_pat)
			params.width           = 128
			params.height          = 128
			params.primary_color   = n.col_a
			params.secondary_color = n.col_b
			params.scale           = max(n.proc_scale, 0.5)
			n.proc_cache           = cad_csg.csg_generate_procedural_texture_rgba(params, runtime.default_allocator())
			n.proc_cache_w         = 128
			context.allocator = prev_a
		}
		su = _wrap_uv_safe(su)
		sv = _wrap_uv_safe(sv)
		px := clamp(int(su * 128.0), 0, 127)
		py := clamp(int(sv * 128.0), 0, 127)
		idx := (py * 128 + px) * 4
		if idx >= 0 && idx + 3 < len(n.proc_cache) {
			raw_out = {
				f32(n.proc_cache[idx + 0]) / 255.0,
				f32(n.proc_cache[idx + 1]) / 255.0,
				f32(n.proc_cache[idx + 2]) / 255.0,
				f32(n.proc_cache[idx + 3]) / 255.0,
			}
		}

	case .Color_Constant:
		raw_out = n.col_a

	case .Scalar_Constant:
		sv := mat_graph_eval_scalar_node(n.scalar_val, n.clamp_enabled, n.clamp_min, n.clamp_max)
		raw_out = {sv, sv, sv, 1.0}

	case .Named_Param:
		switch n.param_type {
		case .Float_Param:
			sv := mat_graph_eval_scalar_node(n.scalar_val, n.clamp_enabled, n.clamp_min, n.clamp_max)
			raw_out = {sv, sv, sv, 1.0}
		case .Bool_Switch:
			if n.in_node_id[0] > 0 || n.in_node_id[1] > 0 {
				if n.param_bool {
					raw_out = _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0]) if n.in_node_id[0] > 0 else n.col_a
				} else {
					raw_out = _eval_graph_node_rgba(n.in_node_id[1], u, v, depth + 1, n.in_src_out_pin[1]) if n.in_node_id[1] > 0 else n.col_b
				}
			} else {
				bval: f32 = 1.0 if n.param_bool else 0.0
				raw_out = {bval, bval, bval, 1.0}
			}
		case .Vec2_Param:
			raw_out = {n.col_a.x, n.col_a.y, 0.0, 1.0}
		case .Vec3_Param:
			raw_out = {n.col_a.x, n.col_a.y, n.col_a.z, 1.0}
		case .Vec4_Param:
			raw_out = n.col_a
		}

	case .Bump_Offset:
		base_u, base_v := u, v
		if n.in_node_id[0] > 0 {
			uv_in := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0])
			base_u, base_v = uv_in.r, uv_in.g
		}
		sample_height :: proc(hm_id: i32, hm_pin: u8, su, sv: f32, d: int) -> f32 {
			if hm_id > 0 {
				c := _eval_graph_node_rgba(hm_id, su - math.floor(su), sv - math.floor(sv), d, hm_pin)
				return c.r * 0.299 + c.g * 0.587 + c.b * 0.114
			}
			tu := abs(math.mod(su * 4.0, 1.0) - 0.5) * 2.0
			tv := abs(math.mod(sv * 4.0, 1.0) - 0.5) * 2.0
			return clamp(1.0 - max(tu, tv), 0.0, 1.0)
		}
		h0 := sample_height(n.in_node_id[1], n.in_src_out_pin[1], base_u, base_v, depth + 1)
		du0 := (h0 - n.bump_ref_plane) * n.bump_height_ratio * n.bump_view_dir.x
		dv0 := (h0 - n.bump_ref_plane) * n.bump_height_ratio * n.bump_view_dir.y
		h1 := sample_height(n.in_node_id[1], n.in_src_out_pin[1], base_u + du0, base_v + dv0, depth + 1)
		h_avg := 0.5 * (h0 + h1)
		pu := base_u + (h_avg - n.bump_ref_plane) * n.bump_height_ratio * n.bump_view_dir.x
		pv := base_v + (h_avg - n.bump_ref_plane) * n.bump_height_ratio * n.bump_view_dir.y
		raw_out = {pu - math.floor(pu), pv - math.floor(pv), h_avg, 1.0}

	case .Bump_Normal:
		eps: f32 = 1.0 / 128.0
		eval_lum :: proc(src_id: i32, src_pin: u8, su, sv: f32, d: int) -> f32 {
			if src_id > 0 {
				c := _eval_graph_node_rgba(src_id, su - math.floor(su), sv - math.floor(sv), d, src_pin)
				return c.r * 0.299 + c.g * 0.587 + c.b * 0.114
			}
			return 0.5 + 0.5 * math.sin(su * math.PI * 8.0) * math.cos(sv * math.PI * 8.0)
		}
		hc := eval_lum(n.in_node_id[0], n.in_src_out_pin[0], u, v, depth + 1)
		hr := eval_lum(n.in_node_id[0], n.in_src_out_pin[0], u + eps, v, depth + 1)
		hu := eval_lum(n.in_node_id[0], n.in_src_out_pin[0], u, v + eps, depth + 1)
		dx := (hr - hc) * n.bump_strength * 20.0
		dy := (hu - hc) * n.bump_strength * 20.0
		inv_l := 1.0 / math.sqrt(dx * dx + dy * dy + 1.0)
		nx := -dx * inv_l
		ny := -dy * inv_l
		nz := 1.0 * inv_l
		if n.in_node_id[1] > 0 {
			base_c := _eval_graph_node_rgba(n.in_node_id[1], u, v, depth + 1, n.in_src_out_pin[1])
			ndotl := clamp(nx * (-0.45) + ny * (-0.45) + nz * 0.77, 0.15, 1.35)
			nz_p := clamp(nz, f32(0.0), f32(1.0))
			nz2 := nz_p * nz_p
			nz4 := nz2 * nz2
			nz8 := nz4 * nz4
			spec  := (nz8 * nz8) * 0.18 * clamp(n.bump_strength * 0.3, 0.0, 1.0)
			raw_out = {
				clamp(base_c.r * ndotl + spec, 0.0, 1.0),
				clamp(base_c.g * ndotl + spec, 0.0, 1.0),
				clamp(base_c.b * ndotl + spec, 0.0, 1.0),
				base_c.a,
			}
		} else {
			raw_out = {nx * 0.5 + 0.5, ny * 0.5 + 0.5, nz * 0.5 + 0.5, 1.0}
		}

	case .Fresnel_Halo:
		sx := (u - 0.5) * 2.0
		sy := (v - 0.5) * 2.0
		if n.in_node_id[0] > 0 {
			n_in := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0])
			sx += (n_in.r * 2.0 - 1.0) * 0.35
			sy += (n_in.g * 2.0 - 1.0) * 0.35
		}
		r2 := clamp(sx * sx + sy * sy, 0.0, 1.0)
		ndotv := math.sqrt(max(1.0 - r2, 0.0))
		rim := clamp(n.fresnel_base + (1.0 - n.fresnel_base) * math.pow(clamp(1.0 - ndotv, 0.0, 1.0), max(n.fresnel_exp, 0.1)), 0.0, 1.0)
		halo_rgb := [3]f32{n.col_a.r * rim, n.col_a.g * rim, n.col_a.b * rim}
		if n.in_node_id[1] > 0 {
			base_c := _eval_graph_node_rgba(n.in_node_id[1], u, v, depth + 1, n.in_src_out_pin[1])
			raw_out = {
				clamp(base_c.r + halo_rgb.r * n.col_a.a, 0.0, 1.0),
				clamp(base_c.g + halo_rgb.g * n.col_a.a, 0.0, 1.0),
				clamp(base_c.b + halo_rgb.b * n.col_a.a, 0.0, 1.0),
				base_c.a,
			}
		} else {
			raw_out = {halo_rgb.r, halo_rgb.g, halo_rgb.b, clamp(rim * n.col_a.a, 0.0, 1.0)}
		}

	case .Math_Blend:
		a := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0]) if n.in_node_id[0] > 0 else n.col_a
		b := _eval_graph_node_rgba(n.in_node_id[1], u, v, depth + 1, n.in_src_out_pin[1]) if n.in_node_id[1] > 0 else n.col_b
		t := clamp(n.mix_factor, 0.0, 1.0)
		if n.in_node_id[2] > 0 {
			fac_in := _eval_graph_node_rgba(n.in_node_id[2], u, v, depth + 1, n.in_src_out_pin[2])
			t = clamp(fac_in.r, 0.0, 1.0)
		}
		res: [4]f32
		switch n.blend_op {
		case .Multiply:
			res = {math.lerp(a.r, a.r * b.r, t), math.lerp(a.g, a.g * b.g, t), math.lerp(a.b, a.b * b.b, t), a.a}
		case .Add:
			res = {clamp(a.r + b.r * t, 0, 1), clamp(a.g + b.g * t, 0, 1), clamp(a.b + b.b * t, 0, 1), a.a}
		case .Subtract:
			res = {clamp(a.r - b.r * t, 0, 1), clamp(a.g - b.g * t, 0, 1), clamp(a.b - b.b * t, 0, 1), a.a}
		case .Divide:
			res = {clamp(a.r / max(b.r, 0.01), 0, 1), clamp(a.g / max(b.g, 0.01), 0, 1), clamp(a.b / max(b.b, 0.01), 0, 1), a.a}
		case .Lerp_Mix:
			res = {math.lerp(a.r, b.r, t), math.lerp(a.g, b.g, t), math.lerp(a.b, b.b, t), math.lerp(a.a, b.a, t)}
		case .Overlay:
			ovr := (2.0 * a.r * b.r) if a.r < 0.5 else (1.0 - 2.0 * (1.0 - a.r) * (1.0 - b.r))
			ovg := (2.0 * a.g * b.g) if a.g < 0.5 else (1.0 - 2.0 * (1.0 - a.g) * (1.0 - b.g))
			ovb := (2.0 * a.b * b.b) if a.b < 0.5 else (1.0 - 2.0 * (1.0 - a.b) * (1.0 - b.b))
			res = {math.lerp(a.r, ovr, t), math.lerp(a.g, ovg, t), math.lerp(a.b, ovb, t), a.a}
		case .Screen:
			scr := 1.0 - (1.0 - a.r) * (1.0 - b.r)
			scg := 1.0 - (1.0 - a.g) * (1.0 - b.g)
			scb := 1.0 - (1.0 - a.b) * (1.0 - b.b)
			res = {math.lerp(a.r, scr, t), math.lerp(a.g, scg, t), math.lerp(a.b, scb, t), a.a}
		case .Power:
			pw := max(n.contrast_pow, 0.1)
			res = {math.pow(clamp(a.r, 0, 1), pw), math.pow(clamp(a.g, 0, 1), pw), math.pow(clamp(a.b, 0, 1), pw), a.a}
		case .One_Minus:
			res = {1.0 - a.r, 1.0 - a.g, 1.0 - a.b, a.a}
		case .Min_Val:
			res = {min(a.r, b.r), min(a.g, b.g), min(a.b, b.b), a.a}
		case .Max_Val:
			res = {max(a.r, b.r), max(a.g, b.g), max(a.b, b.b), a.a}
		}
		raw_out = res

	case .Channel_Adjust:
		a := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0]) if n.in_node_id[0] > 0 else [4]f32{1, 1, 1, 1}
		switch n.swizzle {
		case .RGBA:
		case .RGB_No_Alpha: a = {a.r, a.g, a.b, 1.0}
		case .RRRR_Mask:    a = {a.r, a.r, a.r, 1.0}
		case .GGGG_Mask:    a = {a.g, a.g, a.g, 1.0}
		case .BBBB_Mask:    a = {a.b, a.b, a.b, 1.0}
		case .AAAA_Mask:    a = {a.a, a.a, a.a, 1.0}
		case .Invert_RGB:   a = {1.0 - a.r, 1.0 - a.g, 1.0 - a.b, a.a}
		}
		pw := clamp(n.contrast_pow, 0.2, 4.0)
		a.r = clamp(math.pow(clamp(a.r + n.brightness, 0, 1), pw), 0, 1)
		a.g = clamp(math.pow(clamp(a.g + n.brightness, 0, 1), pw), 0, 1)
		a.b = clamp(math.pow(clamp(a.b + n.brightness, 0, 1), pw), 0, 1)
		raw_out = a

	case .Material_Output:
		base_c := _eval_graph_node_rgba(n.in_node_id[0], u, v, depth + 1, n.in_src_out_pin[0]) if n.in_node_id[0] > 0 else [4]f32{1.0, 1.0, 1.0, 1.0}
		out_r := clamp(base_c.r * n.col_a.r, 0, 1)
		out_g := clamp(base_c.g * n.col_a.g, 0, 1)
		out_b := clamp(base_c.b * n.col_a.b, 0, 1)
		out_a := clamp(base_c.a * n.col_a.a, 0, 1)
		if n.in_node_id[3] > 0 {
			n_map := _eval_graph_node_rgba(n.in_node_id[3], u, v, depth + 1, n.in_src_out_pin[3])
			nx := n_map.r * 2.0 - 1.0
			ny := n_map.g * 2.0 - 1.0
			nz := max(n_map.b * 2.0 - 1.0, 0.1)
			inv_l := 1.0 / math.sqrt(nx * nx + ny * ny + nz * nz)
			nx *= inv_l; ny *= inv_l; nz *= inv_l
			ndotl := clamp(nx * (-0.45) + ny * (-0.45) + nz * 0.77, 0.25, 1.25)
			out_r = clamp(out_r * ndotl, 0, 1)
			out_g = clamp(out_g * ndotl, 0, 1)
			out_b = clamp(out_b * ndotl, 0, 1)
		}
		if n.in_node_id[4] > 0 {
			emis_c := _eval_graph_node_rgba(n.in_node_id[4], u, v, depth + 1, n.in_src_out_pin[4])
			out_r = clamp(out_r + emis_c.r * emis_c.a, 0, 1)
			out_g = clamp(out_g + emis_c.g * emis_c.a, 0, 1)
			out_b = clamp(out_b + emis_c.b * emis_c.a, 0, 1)
		}
		raw_out = {out_r, out_g, out_b, out_a}

	case .Comment_Box:
		raw_out = n.col_a
	}
	return _apply_out_pin_channel(raw_out, out_pin)
}

@(private = "file")
_prepare_mat_graph_proc_caches :: proc() {
	for &n in _mat_graph.nodes {
		if n.kind != .Proc_Pattern do continue
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if n.proc_cache != nil {
			delete(n.proc_cache)
			n.proc_cache = nil
			n.proc_cache_w = 0
		}
		params := cad_csg.csg_default_proc_texture_params(n.proc_pat)
		params.width           = 128
		params.height          = 128
		params.primary_color   = n.col_a
		params.secondary_color = n.col_b
		params.scale           = max(n.proc_scale, 0.5)
		n.proc_cache           = cad_csg.csg_generate_procedural_texture_rgba(params, runtime.default_allocator())
		n.proc_cache_w         = 128
		context.allocator = prev_a
	}
}

@(private = "file")
_Mat_Graph_Preview_Job :: struct {
	out:         []u8,
	w, h:        int,
	out_node_id: i32,
}

@(private = "file")
_eval_mat_graph_pixels_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := cast(^_Mat_Graph_Preview_Job)user_data
	w := ctx.w
	h := ctx.h
	for py in start_idx ..< end_idx {
		v := f32(py) / f32(h)
		for px in 0 ..< w {
			u := f32(px) / f32(w)
			rgba := _eval_graph_node_rgba(ctx.out_node_id, u, v, 0)
			d_idx := (py * w + px) * 4
			ctx.out[d_idx + 0] = u8(clamp(rgba.r * 255.0, 0, 255))
			ctx.out[d_idx + 1] = u8(clamp(rgba.g * 255.0, 0, 255))
			ctx.out[d_idx + 2] = u8(clamp(rgba.b * 255.0, 0, 255))
			ctx.out[d_idx + 3] = u8(clamp(rgba.a * 255.0, 0, 255))
		}
	}
}

@(private)
_eval_mat_graph_pixels :: proc(width, height: i32, alloc := context.temp_allocator) -> []u8 {
	_ensure_mat_graph_init()
	w := max(width, 16)
	h := max(height, 16)
	out := make([]u8, int(w * h * 4), alloc)

	_prepare_mat_graph_proc_caches()

	out_node_id: i32 = 0
	for n in _mat_graph.nodes {
		if n.kind == .Material_Output {
			out_node_id = n.id
			break
		}
	}

	job := _Mat_Graph_Preview_Job{
		out         = out,
		w           = int(w),
		h           = int(h),
		out_node_id = out_node_id,
	}
	engine.job_parallel_for(int(h), 8, _eval_mat_graph_pixels_worker, &job)
	return out
}

@(private = "file")
_eval_mat_graph_pin_rgba :: proc(out_node_id: i32, pin_idx: int, u, v: f32, fallback: [4]f32) -> [4]f32 {
	out_n := _find_mat_node(out_node_id)
	if out_n == nil || pin_idx < 0 || pin_idx >= MAT_MAX_IN_PINS || out_n.in_node_id[pin_idx] <= 0 {
		return fallback
	}
	return _eval_graph_node_rgba(out_n.in_node_id[pin_idx], u, v, 0, out_n.in_src_out_pin[pin_idx])
}

@(private = "file")
_Mat_Graph_PBR_Job :: struct {
	out_node:      ^Mat_Graph_Node,
	albedo_px:     []u8,
	orm_px:        []u8,
	normal_px:     []u8,
	emissive_px:   []u8,
	w, h:          int,
	want_albedo:   bool,
	want_orm:      bool,
	want_normal:   bool,
	want_emissive: bool,
	def_metal:     f32,
	def_rough:     f32,
	def_ao:        f32,
}

@(private = "file")
_eval_mat_graph_pbr_worker :: proc(start_idx, end_idx: int, user_data: rawptr) {
	ctx := cast(^_Mat_Graph_PBR_Job)user_data
	out_node := ctx.out_node
	w := ctx.w
	h := ctx.h
	def_metal := ctx.def_metal
	def_rough := ctx.def_rough
	def_ao    := ctx.def_ao

	for py in start_idx ..< end_idx {
		v := f32(py) / f32(h)
		for px in 0 ..< w {
			u := f32(px) / f32(w)
			d_idx := (py * w + px) * 4
			if ctx.want_albedo {
				base_c := _eval_mat_graph_pin_rgba(out_node.id, 0, u, v, {1, 1, 1, 1})
				ctx.albedo_px[d_idx + 0] = u8(clamp(base_c.r * out_node.col_a.r * 255.0, 0, 255))
				ctx.albedo_px[d_idx + 1] = u8(clamp(base_c.g * out_node.col_a.g * 255.0, 0, 255))
				ctx.albedo_px[d_idx + 2] = u8(clamp(base_c.b * out_node.col_a.b * 255.0, 0, 255))
				ctx.albedo_px[d_idx + 3] = u8(clamp(base_c.a * out_node.col_a.a * 255.0, 0, 255))
			}
			if ctx.want_orm {
				ao_c := _eval_mat_graph_pin_rgba(out_node.id, 6, u, v, {def_ao, def_ao, def_ao, 1})
				ro_c := _eval_mat_graph_pin_rgba(out_node.id, 2, u, v, {def_rough, def_rough, def_rough, 1})
				me_c := _eval_mat_graph_pin_rgba(out_node.id, 1, u, v, {def_metal, def_metal, def_metal, 1})
				ctx.orm_px[d_idx + 0] = u8(clamp(ao_c.r * 255.0, 0, 255))
				ctx.orm_px[d_idx + 1] = u8(clamp(ro_c.r * 255.0, 0, 255))
				ctx.orm_px[d_idx + 2] = u8(clamp(me_c.r * 255.0, 0, 255))
				ctx.orm_px[d_idx + 3] = 255
			}
			if ctx.want_normal {
				n_c := _eval_mat_graph_pin_rgba(out_node.id, 3, u, v, {0.5, 0.5, 1.0, 1.0})
				ctx.normal_px[d_idx + 0] = u8(clamp(n_c.r * 255.0, 0, 255))
				ctx.normal_px[d_idx + 1] = u8(clamp(n_c.g * 255.0, 0, 255))
				ctx.normal_px[d_idx + 2] = u8(clamp(max(n_c.b, 0.5) * 255.0, 0, 255))
				ctx.normal_px[d_idx + 3] = 255
			}
			if ctx.want_emissive {
				em_c := _eval_mat_graph_pin_rgba(out_node.id, 4, u, v, {0, 0, 0, 1})
				ctx.emissive_px[d_idx + 0] = u8(clamp(em_c.r * 255.0, 0, 255))
				ctx.emissive_px[d_idx + 1] = u8(clamp(em_c.g * 255.0, 0, 255))
				ctx.emissive_px[d_idx + 2] = u8(clamp(em_c.b * 255.0, 0, 255))
				ctx.emissive_px[d_idx + 3] = 255
			}
		}
	}
}

@(private = "file")
_eval_mat_graph_pbr_maps :: proc(
	out_node: ^Mat_Graph_Node,
	width, height: i32,
	want_albedo, want_orm, want_normal, want_emissive: bool,
	alloc := context.temp_allocator,
) -> (albedo_px, orm_px, normal_px, emissive_px: []u8) {
	w := max(width, 16)
	h := max(height, 16)
	sz := int(w * h * 4)

	_prepare_mat_graph_proc_caches()

	if want_albedo   do albedo_px   = make([]u8, sz, alloc)
	if want_orm      do orm_px      = make([]u8, sz, alloc)
	if want_normal   do normal_px   = make([]u8, sz, alloc)
	if want_emissive do emissive_px = make([]u8, sz, alloc)

	job := _Mat_Graph_PBR_Job{
		out_node      = out_node,
		albedo_px     = albedo_px,
		orm_px        = orm_px,
		normal_px     = normal_px,
		emissive_px   = emissive_px,
		w             = int(w),
		h             = int(h),
		want_albedo   = want_albedo,
		want_orm      = want_orm,
		want_normal   = want_normal,
		want_emissive = want_emissive,
		def_metal     = clamp(out_node.out_metallic, 0, 1),
		def_rough     = clamp(out_node.out_roughness, 0.04, 1),
		def_ao        = clamp(out_node.out_ao_strength, 0, 1),
	}
	engine.job_parallel_for(int(h), 8, _eval_mat_graph_pbr_worker, &job)
	return
}

@(private = "file")
_mat_preview_norm_guid := engine.Asset_GUID([16]u8{0x4D, 0x41, 0x54, 0x5F, 0x47, 0x52, 0x41, 0x50, 0x48, 0x5F, 0x4E, 0x52, 0x4D, 0x00, 0x00, 0x02})
@(private = "file")
_mat_preview_orm_guid  := engine.Asset_GUID([16]u8{0x4D, 0x41, 0x54, 0x5F, 0x47, 0x52, 0x41, 0x50, 0x48, 0x5F, 0x4F, 0x52, 0x4D, 0x00, 0x00, 0x03})
@(private = "file")
_mat_preview_emis_guid := engine.Asset_GUID([16]u8{0x4D, 0x41, 0x54, 0x5F, 0x47, 0x52, 0x41, 0x50, 0x48, 0x5F, 0x45, 0x4D, 0x53, 0x00, 0x00, 0x04})

@(private = "file")
_mat_pin_is_spatially_uniform :: proc(out_node: ^Mat_Graph_Node, pin_idx: int) -> (uniform: bool, sample_val: [4]f32) {
	if out_node == nil || pin_idx < 0 || pin_idx >= MAT_MAX_IN_PINS || out_node.in_node_id[pin_idx] <= 0 {
		return true, {}
	}
	src := _find_mat_node(out_node.in_node_id[pin_idx])
	if src == nil do return true, {}
	pts := [5][2]f32{{0.11, 0.13}, {0.87, 0.19}, {0.5, 0.5}, {0.17, 0.83}, {0.89, 0.91}}
	first := _eval_mat_graph_pin_rgba(out_node.id, pin_idx, pts[0].x, pts[0].y, {})
	for i in 1 ..< 5 {
		c := _eval_mat_graph_pin_rgba(out_node.id, pin_idx, pts[i].x, pts[i].y, {})
		if abs(c.r - first.r) > 0.005 || abs(c.g - first.g) > 0.005 || abs(c.b - first.b) > 0.005 || abs(c.a - first.a) > 0.005 {
			return false, first
		}
	}
	return true, first
}

@(private = "file")
_sync_graph_named_params_into_material :: proc(mat: ^engine.Material) {
	if mat == nil do return
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	for &n in _mat_graph.nodes {
		if n.kind != .Named_Param do continue
		pname := _node_param_name(&n)
		pval  := _node_param_vec4_value(n)
		found := false
		for &prop in mat.properties {
			if prop.name == pname {
				prop.value = pval
				found = true
				break
			}
		}
		if !found {
			append(&mat.properties, engine.Material_Property{
				name  = strings.clone(pname),
				value = pval,
			})
		}
	}
}

@(private)
_sync_mat_graph_to_material :: proc(mat_path: string, mat_val: engine.Material) {
	_ensure_mat_graph_init()

	restored_from_json := false
	if len(mat_val.graph_json) > 0 {
		restored_from_json = mat_graph_deserialize_json(mat_val.graph_json)
	}

	has_custom_nodes := restored_from_json || len(_mat_graph.nodes) > 3
	if !has_custom_nodes {
		for n in _mat_graph.nodes {
			if n.kind != .UV_Panner && n.kind != .Texture_Sample && n.kind != .Material_Output {
				has_custom_nodes = true
				break
			}
		}
	}
	if !has_custom_nodes {
		_reset_default_mat_graph()
	}

	stem := strings.trim_suffix(filepath.base(mat_path), filepath.ext(mat_path))
	if len(stem) > 0 {
		_mat_graph.export_len = copy(_mat_graph.export_name[:], stem)
	}

	source_tex_guid := mat_val.texture
	tex_disk_path   := ""
	if !engine.asset_guid_is_empty(source_tex_guid) {
		if tp, pok := engine.asset_db_get_path(uuid.Identifier(source_tex_guid)); pok && len(tp) > 0 {
			tex_disk_path = _resolve_disk_path_from_db_path(tp, context.temp_allocator)
		}
	}
	if strings.has_suffix(strings.to_lower(tex_disk_path, context.temp_allocator), "_graph.png") {
		found_src := false
		for tx in mat_val.textures {
			if tx.name == "_SourceAlbedo" && !engine.asset_guid_is_empty(tx.texture) {
				if tp2, pok2 := engine.asset_db_get_path(uuid.Identifier(tx.texture)); pok2 && len(tp2) > 0 {
					cand_p := _resolve_disk_path_from_db_path(tp2, context.temp_allocator)
					if !strings.has_suffix(strings.to_lower(cand_p, context.temp_allocator), "_graph.png") {
						source_tex_guid = tx.texture
						tex_disk_path   = cand_p
						found_src       = true
						break
					}
				}
			}
		}
		if !found_src {
			best_src := _find_best_matching_texture_in_folder(mat_path, context.temp_allocator)
			if len(best_src) > 0 {
				tex_disk_path = best_src
				if tid, tok := engine.asset_db_lookup_guid_any(best_src); tok {
					source_tex_guid = tid
				}
			}
		}
	}

	out_id: i32 = 0
	for &n in _mat_graph.nodes {
		if n.kind == .Material_Output {
			out_id                   = n.id
			n.out_shader             = mat_val.shader
			n.col_a                  = mat_val.color
			n.out_metallic           = mat_val.metallic
			n.out_roughness          = mat_val.roughness
			n.out_emission_intensity = mat_val.emission_intensity
			n.out_ao_strength        = mat_val.ao_strength
			n.out_alpha_cutoff       = mat_val.alpha_cutoff
		}
	}
	for &n in _mat_graph.nodes {
		if n.kind == .Texture_Sample {
			if !has_custom_nodes || (out_id > 0 && _find_mat_node(out_id).in_node_id[0] == n.id) {
				if !restored_from_json {
					n.col_a = {1, 1, 1, 1}
				}
				if len(tex_disk_path) > 0 && !strings.has_suffix(strings.to_lower(tex_disk_path, context.temp_allocator), "_graph.png") && n.tex_path != tex_disk_path {
					_ = _load_node_cpu_texture(&n, tex_disk_path)
				}
				if !engine.asset_guid_is_empty(source_tex_guid) && !strings.has_suffix(strings.to_lower(tex_disk_path, context.temp_allocator), "_graph.png") {
					n.tex_guid = source_tex_guid
				}
			}
		} else if n.kind == .Named_Param {
			pname := _node_param_name(&n)
			for prop in mat_val.properties {
				if prop.name == pname {
					_apply_vec4_to_node_param(&n, prop.value)
					break
				}
			}
		}
	}
	_mat_graph.preview_dirty = true
}

@(private)
_save_and_preview_connected_material :: proc(mat_path: string, mat_guid: engine.Asset_GUID, mat_val: engine.Material, sync_graph := true, allow_defer := true) {
	mv := mat_val
	if !engine.asset_guid_is_empty(mv.custom_shader) {
		if sp, sok := engine.asset_db_get_path(uuid.Identifier(mv.custom_shader)); sok && len(sp) > 0 {
			if strings.has_suffix(strings.to_lower(sp, context.temp_allocator), "_graph.glsl") {
				if sr, sr_ok := engine.shader_load(mv.custom_shader); !sr_ok || sr.num_samplers <= gfx.DDGI_IRRADIANCE_SLOT {
					mv.custom_shader = {}
				}
			}
		}
	}
	disk_p := _resolve_disk_path_from_db_path(mat_path, context.temp_allocator)
	if !engine.asset_guid_is_empty(mat_guid) {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		engine.material_queue_commit(mat_guid, mv)
		inspector.asset_doc_sync_material(mat_guid, mv, clear_dirty = false)
		context.allocator = prev_a
	}
	if sync_graph {
		_sync_mat_graph_to_material(disk_p, mv)
	}
	drag_active := allow_defer && im.GetCurrentContext() != nil && (im.IsAnyItemActive() || im.IsMouseDown(.Left))
	if drag_active {
		_pending_mat_disk_flush = true
		_pending_mat_flush_guid = mat_guid
		return
	}
	_pending_mat_disk_flush = false
	if len(disk_p) > 0 {
		_ = engine.material_save_to_file(disk_p, mv)
		_record_overwatch(fmt.tprintf("Saved material '%s'", filepath.base(disk_p)))
	}
	if !engine.asset_guid_is_empty(mat_guid) {
		inspector.asset_doc_sync_material(mat_guid, mv, clear_dirty = true)
	}
	engine.asset_db_request_refresh()
	if !engine.asset_guid_is_empty(mat_guid) {
		prev_a2 := context.allocator
		context.allocator = runtime.default_allocator()
		engine.material_queue_commit(mat_guid, mv)
		context.allocator = prev_a2
	}
	_notify_material_saved()
}

@(private)
_flush_pending_material_disk_write :: proc() {
	if !_pending_mat_disk_flush do return
	if _active_mat_path_len <= 0 {
		_pending_mat_disk_flush = false
		return
	}
	if im.GetCurrentContext() != nil && (im.IsAnyItemActive() || im.IsMouseDown(.Left)) {
		return
	}
	_pending_mat_disk_flush = false
	if !engine.asset_guid_is_empty(_pending_mat_flush_guid) {
		if latest, ok := engine.material_load(_pending_mat_flush_guid); ok && latest != nil {
			if latest.texture == _mat_graph.preview_guid {
				_ = _save_mat_graph_to_connected_mat(force_bake = true)
			} else {
				active_mat_path := string(_active_mat_path_buf[:_active_mat_path_len])
				_save_and_preview_connected_material(active_mat_path, _pending_mat_flush_guid, latest^, sync_graph = false, allow_defer = false)
			}
		}
	}
}

@(private)
_connect_material_editor_to_mat :: proc(mat_path: string) -> bool {
	if len(mat_path) == 0 do return false
	_ensure_mat_graph_init()

	disk_p := _resolve_disk_path_from_db_path(mat_path, context.temp_allocator)
	clean_p, _ := filepath.clean(disk_p, context.temp_allocator)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)

	switching_files := string(_active_mat_path_buf[:_active_mat_path_len]) != norm_p
	if switching_files && _pending_mat_disk_flush && !engine.asset_guid_is_empty(_pending_mat_flush_guid) {
		_pending_mat_disk_flush = false
		if latest, ok := engine.material_load(_pending_mat_flush_guid); ok && latest != nil {
			prev_path := string(_active_mat_path_buf[:_active_mat_path_len])
			_save_and_preview_connected_material(prev_path, _pending_mat_flush_guid, latest^, sync_graph = false, allow_defer = false)
		}
	}
	_active_mat_path_len = copy(_active_mat_path_buf[:], norm_p)
	engine.asset_db_request_refresh()

	if m_id, m_ok := engine.asset_db_lookup_guid_any(norm_p); m_ok {
		if mat_ptr, l_ok := engine.material_load(m_id); l_ok && mat_ptr != nil {
			mat_val := mat_ptr^
			if switching_files {
				_mat_graph_clear_undo()
				_reset_default_mat_graph()
			}
			_sync_mat_graph_to_material(norm_p, mat_val)
			_set_mat_graph_status(fmt.tprintf("Connected to '%s'", norm_p))
			if switching_files {
				_record_overwatch(fmt.tprintf("Connected material '%s'", filepath.base(norm_p)))
			}
			return true
		}
	}
	return false
}

@(private)
_try_connect_material_from_selected_3d_object :: proc() -> bool {
	w := engine.ctx_world()
	sel := engine.inspector_active_selection()
	if w == nil || sel == {} || !engine.pool_valid(&w.transforms, engine.Handle(sel)) do return false

	target_guid: engine.Asset_GUID = {}
	if _, vol := engine.transform_get_comp(sel, cad_csg.CSGVolume); vol != nil {
		if !engine.asset_guid_is_empty(vol.faker_material_guid) {
			target_guid = vol.faker_material_guid
		} else if !engine.asset_guid_is_empty(vol.custom_material_guid) {
			target_guid = vol.custom_material_guid
		}
	}
	if engine.asset_guid_is_empty(target_guid) {
		if _, mr := engine.transform_get_comp(sel, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
			target_guid = mr.materials[0]
		}
	}
	if !engine.asset_guid_is_empty(target_guid) {
		if mp, pok := engine.asset_db_get_path(uuid.Identifier(target_guid)); pok && len(mp) > 0 {
			return _connect_material_editor_to_mat(mp)
		}
	}
	return false
}

@(private)
_apply_material_guid_to_selected_scene_object :: proc(mat_guid: engine.Asset_GUID) -> bool {
	if engine.asset_guid_is_empty(mat_guid) do return false
	w := engine.ctx_world()
	sel := engine.inspector_active_selection()
	if w == nil || sel == {} || !engine.pool_valid(&w.transforms, engine.Handle(sel)) do return false

	applied := false
	if _, vol := engine.transform_get_comp(sel, cad_csg.CSGVolume); vol != nil {
		vol.custom_material_guid = mat_guid
		if vol.is_faker_mesh {
			vol.faker_material_guid = mat_guid
		}
		for &b in vol.brushes {
			b.color = {255, 255, 255, 255}
		}
		for &rh in vol.runtime_hulls {
			for &pl in rh.planes {
				pl.color = {255, 255, 255, 255}
			}
		}
		cad_csg.csg_volume_rebuild(vol)
		cad_csg.csg_volume_upload_gpu_now(vol)
		applied = true
	}
	if _, mr := engine.transform_get_comp(sel, engine.MeshRenderer); mr != nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		if len(mr.materials) == 0 {
			append(&mr.materials, mat_guid)
		} else {
			mr.materials[0] = mat_guid
		}
		context.allocator = prev_a
		applied = true
	}
	if applied {
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
	}
	return applied
}

@(private)
_save_mat_graph_to_connected_mat :: proc(force_bake := false) -> bool {
	if _active_mat_path_len <= 0 do return false
	active_mat_path := _resolve_disk_path_from_db_path(string(_active_mat_path_buf[:_active_mat_path_len]), context.temp_allocator)
	if len(active_mat_path) == 0 do return false

	out_node: ^Mat_Graph_Node = nil
	for &n in _mat_graph.nodes {
		if n.kind == .Material_Output {
			out_node = &n
			break
		}
	}
	if out_node == nil do return false

	out_shader := out_node.out_shader
	out_tint   := out_node.col_a

	is_albedo_passthrough := false
	direct_tex_guid: engine.Asset_GUID = {}
	if out_node.in_src_out_pin[0] == 0 && out_node.in_node_id[3] == 0 {
		if out_node.in_node_id[0] == 0 {
			is_albedo_passthrough = true
		} else if src_n := _find_mat_node(out_node.in_node_id[0]); src_n != nil {
			if src_n.kind == .Color_Constant {
				is_albedo_passthrough = true
				out_tint = {
					clamp(out_tint.r * src_n.col_a.r, 0, 1),
					clamp(out_tint.g * src_n.col_a.g, 0, 1),
					clamp(out_tint.b * src_n.col_a.b, 0, 1),
					clamp(out_tint.a * src_n.col_a.a, 0, 1),
				}
			} else if src_n.kind == .Texture_Sample {
				uv_default := src_n.uv_scale == {1, 1} && src_n.uv_offset == {0, 0}
				if uv_default && src_n.in_node_id[0] > 0 {
					if uv_n := _find_mat_node(src_n.in_node_id[0]); uv_n != nil && uv_n.kind == .UV_Panner {
						uv_default = uv_n.uv_scale == {1, 1} && uv_n.uv_offset == {0, 0} && abs(uv_n.uv_rot_deg) < 0.01 && uv_n.in_node_id[0] == 0
					} else {
						uv_default = false
					}
				}
				if uv_default {
					if engine.asset_guid_is_empty(src_n.tex_guid) && len(src_n.tex_path) == 0 {
						is_albedo_passthrough = true
						out_tint = {
							clamp(out_tint.r * src_n.col_a.r, 0, 1),
							clamp(out_tint.g * src_n.col_a.g, 0, 1),
							clamp(out_tint.b * src_n.col_a.b, 0, 1),
							clamp(out_tint.a * src_n.col_a.a, 0, 1),
						}
					} else if !force_bake && !engine.asset_guid_is_empty(src_n.tex_guid) {
						is_albedo_passthrough = true
						direct_tex_guid = src_n.tex_guid
						out_tint = {
							clamp(out_tint.r * src_n.col_a.r, 0, 1),
							clamp(out_tint.g * src_n.col_a.g, 0, 1),
							clamp(out_tint.b * src_n.col_a.b, 0, 1),
							clamp(out_tint.a * src_n.col_a.a, 0, 1),
						}
					}
				}
			}
		}
	}

	unif_metal, v_metal := _mat_pin_is_spatially_uniform(out_node, 1)
	unif_rough, v_rough := _mat_pin_is_spatially_uniform(out_node, 2)
	unif_ao, v_ao       := _mat_pin_is_spatially_uniform(out_node, 6)
	need_orm_map := (out_node.in_node_id[1] > 0 && !unif_metal) ||
	                (out_node.in_node_id[2] > 0 && !unif_rough) ||
	                (out_node.in_node_id[6] > 0 && !unif_ao)
	need_normal_map := out_node.in_node_id[3] > 0

	emissive_wired := out_node.in_node_id[4] > 0
	unif_emis, v_emis := _mat_pin_is_spatially_uniform(out_node, 4)
	need_emissive_map := emissive_wired && !unif_emis

	eff_metallic := clamp(v_metal.r, 0, 1) if (out_node.in_node_id[1] > 0 && unif_metal) else clamp(out_node.out_metallic, 0, 1)
	eff_roughness := clamp(v_rough.r, 0.04, 1) if (out_node.in_node_id[2] > 0 && unif_rough) else clamp(out_node.out_roughness, 0.04, 1)
	eff_ao := clamp(v_ao.r, 0, 1) if (out_node.in_node_id[6] > 0 && unif_ao) else clamp(out_node.out_ao_strength, 0, 1)
	eff_cutoff := out_node.out_alpha_cutoff
	if out_node.in_node_id[7] > 0 {
		v_cut := _eval_mat_graph_pin_rgba(out_node.id, 7, 0.5, 0.5, {eff_cutoff, 0, 0, 1})
		eff_cutoff = clamp(v_cut.r, 0, 1)
	}

	eff_em_power := out_node.out_emission_intensity
	if out_node.in_node_id[5] > 0 {
		v_pwr := _eval_mat_graph_pin_rgba(out_node.id, 5, 0.5, 0.5, {4.0, 0, 0, 1})
		eff_em_power = max(v_pwr.r, 0)
	} else if emissive_wired && eff_em_power <= 0.001 {
		out_node.out_emission_intensity = 4.0
		eff_em_power = 4.0
	}

	drag_active := im.GetCurrentContext() != nil && (im.IsAnyItemActive() || im.IsMouseDown(.Left))
	bake_res: i32 = 256 if (force_bake && !drag_active) else 128
	need_albedo_bake := !is_albedo_passthrough
	albedo_px, orm_px, normal_px, emissive_px := _eval_mat_graph_pbr_maps(
		out_node, bake_res, bake_res,
		need_albedo_bake, need_orm_map, need_normal_map, need_emissive_map,
		context.temp_allocator,
	)

	mat_dir  := filepath.dir(active_mat_path)
	mat_stem := strings.trim_suffix(filepath.base(active_mat_path), filepath.ext(active_mat_path))
	if len(mat_dir) == 0 || mat_dir == "." {
		_ = os.make_directory("assets/textures")
		mat_dir = "assets/textures"
	}

	_commit_baked_channel :: proc(mat_dir, mat_stem, suffix: string, preview_guid: engine.Asset_GUID, px: []u8, res: i32, force_disk, drag_active: bool) -> engine.Asset_GUID {
		if len(px) == 0 do return {}
		rel := fmt.tprintf("%s/%s%s.png", mat_dir, mat_stem, suffix)
		if force_disk {
			_ = stbi.write_png(strings.clone_to_cstring(rel, context.temp_allocator), res, res, 4, raw_data(px), c.ptrdiff_t(res * 4))
			engine.asset_db_request_refresh()
			if tid, tok := engine.asset_db_lookup_guid_any(rel); tok {
				engine.texture_queue_procedural_upsert(tid, px, res, res)
				return tid
			}
		} else if tid, tok := engine.asset_db_lookup_guid_any(rel); tok {
			engine.texture_queue_procedural_upsert(tid, px, res, res)
			return tid
		} else if !drag_active {
			_ = stbi.write_png(strings.clone_to_cstring(rel, context.temp_allocator), res, res, 4, raw_data(px), c.ptrdiff_t(res * 4))
			engine.asset_db_request_refresh()
			if tid2, tok2 := engine.asset_db_lookup_guid_any(rel); tok2 {
				engine.texture_queue_procedural_upsert(tid2, px, res, res)
				return tid2
			}
		}
		engine.texture_queue_procedural_upsert(preview_guid, px, res, res)
		return preview_guid
	}

	tex_guid_to_save := direct_tex_guid
	if need_albedo_bake {
		tex_guid_to_save = _commit_baked_channel(mat_dir, mat_stem, "_graph", _mat_graph.preview_guid, albedo_px, bake_res, force_bake, drag_active)
	}
	orm_guid_to_save: engine.Asset_GUID = {}
	if need_orm_map {
		orm_guid_to_save = _commit_baked_channel(mat_dir, mat_stem, "_orm", _mat_preview_orm_guid, orm_px, bake_res, force_bake, drag_active)
	}
	normal_guid_to_save: engine.Asset_GUID = {}
	if need_normal_map {
		normal_guid_to_save = _commit_baked_channel(mat_dir, mat_stem, "_normal", _mat_preview_norm_guid, normal_px, bake_res, force_bake, drag_active)
	}
	emissive_guid_to_save: engine.Asset_GUID = {}
	if need_emissive_map {
		emissive_guid_to_save = _commit_baked_channel(mat_dir, mat_stem, "_emissive", _mat_preview_emis_guid, emissive_px, bake_res, force_bake, drag_active)
	}

	source_albedo_guid: engine.Asset_GUID = {}
	for n in _mat_graph.nodes {
		if n.kind == .Texture_Sample && !engine.asset_guid_is_empty(n.tex_guid) {
			if !strings.has_suffix(strings.to_lower(n.tex_path, context.temp_allocator), "_graph.png") {
				source_albedo_guid = n.tex_guid
				break
			}
		}
	}

	if mat_guid, mok := engine.asset_db_lookup_guid_any(active_mat_path); mok {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		compiled_mat := engine.Material{
			shader             = out_shader,
			texture            = tex_guid_to_save,
			color              = out_tint,
			metallic           = eff_metallic,
			roughness          = eff_roughness,
			normal_map         = normal_guid_to_save,
			normal_scale       = 1.0,
			orm_map            = orm_guid_to_save,
			ao_strength        = eff_ao,
			emissive_map       = emissive_guid_to_save,
			emission_color     = {1, 1, 1},
			emission_intensity = eff_em_power,
			alpha_cutoff       = eff_cutoff,
			graph_json         = mat_graph_serialize_json(runtime.default_allocator()),
		}
		if emissive_wired {
			if !need_emissive_map {
				compiled_mat.emission_color = {clamp(v_emis.r, 0, 1), clamp(v_emis.g, 0, 1), clamp(v_emis.b, 0, 1)}
			}
			compiled_mat.emission_intensity = max(eff_em_power, 0.0)
		}
		defer {
			p2 := context.allocator
			context.allocator = runtime.default_allocator()
			engine.cleanup_Material(&compiled_mat)
			context.allocator = p2
		}
		// Keep built-in PBR `"lit"` (`custom_shader = {}`) when graph edits save standard PBR parameters
		// unless the user explicitly compiles a GPU shader or has an external hand-authored shader.
		if existing_ptr, eok := engine.material_load(mat_guid); eok && existing_ptr != nil {
			if !engine.asset_guid_is_empty(existing_ptr.custom_shader) {
				is_gen_graph := false
				if sp, sok := engine.asset_db_get_path(uuid.Identifier(existing_ptr.custom_shader)); sok && len(sp) > 0 {
					is_gen_graph = strings.has_suffix(strings.to_lower(sp, context.temp_allocator), "_graph.glsl")
				}
				if !is_gen_graph {
					compiled_mat.custom_shader = existing_ptr.custom_shader
				}
			}
			compiled_mat.double_sided  = existing_ptr.double_sided
			compiled_mat.normal_scale  = existing_ptr.normal_scale > 0 ? existing_ptr.normal_scale : 1.0
			if !emissive_wired {
				compiled_mat.emission_color     = existing_ptr.emission_color
				compiled_mat.emission_intensity = eff_em_power
				compiled_mat.emissive_map       = existing_ptr.emissive_map
			}
			if compiled_mat.emission_intensity > 0.001 && compiled_mat.emission_color == {0, 0, 0} {
				max_t := max(out_tint.r, max(out_tint.g, out_tint.b))
				compiled_mat.emission_color = {out_tint.r, out_tint.g, out_tint.b} if max_t > 0.02 else {1, 1, 1}
			}
			if !need_normal_map && !engine.asset_guid_is_empty(existing_ptr.normal_map) {
				if !strings.has_suffix(strings.to_lower(filepath.base(active_mat_path), context.temp_allocator), "_normal.png") {
					compiled_mat.normal_map = existing_ptr.normal_map
				}
			}
			for prop in existing_ptr.properties {
				append(&compiled_mat.properties, engine.Material_Property{
					name  = strings.clone(prop.name),
					value = prop.value,
				})
			}
			for tx in existing_ptr.textures {
				if tx.name == "_SourceAlbedo" && !engine.asset_guid_is_empty(source_albedo_guid) do continue
				append(&compiled_mat.textures, engine.Material_Texture{
					name    = strings.clone(tx.name),
					texture = tx.texture,
				})
			}
			if !engine.asset_guid_is_empty(source_albedo_guid) {
				append(&compiled_mat.textures, engine.Material_Texture{
					name    = strings.clone("_SourceAlbedo"),
					texture = source_albedo_guid,
				})
			}
		}
		context.allocator = prev_a
		_sync_graph_named_params_into_material(&compiled_mat)
		_save_and_preview_connected_material(active_mat_path, mat_guid, compiled_mat, sync_graph = false, allow_defer = !force_bake)
		_set_mat_graph_status(fmt.tprintf("Saved & queued PBR Material '%s'!", filepath.base(active_mat_path)))
		return true
	}
	return false
}
