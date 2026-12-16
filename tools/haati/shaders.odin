package haati_tool

// Built-in GLSL shaders to the per-backend binaries SDL_GPU consumes: SPIR-V
// (Vulkan) via glslc, MSL (Metal) via spirv-cross. DXIL is added when Windows
// rendering support lands.
//
// Output under compiled/ is COMMITTED, so contributors do not need this
// toolchain unless they change a shader — builds skip the step when it is
// missing. Toolchain: brew install shaderc spirv-cross
//
// The .glsl ASSET importer runs the same two tools with different flags
// (moonhug/engine_editor/asset_pipeline/importer_shader.odin adds --reflect
// for binding indices). They stay separate: same tools, different output
// contracts.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

SHADER_DIR :: "haati/engine/gfx/shaders"

// Stage comes from the second extension: "world.vert" -> vert.
SHADERS := []string{
	"world.vert",
	"world_instanced.vert",
	"world.frag",
	"ui_quad.frag",
	"lit.frag",
	"water.frag",
	"depth.frag",
	"depth_cutout.frag",
	"skin.comp",
	"deform.comp",
	"water_wave.comp",
	"postfx.vert",
	"bloom_downsample.frag",
	"bloom_upsample.frag",
	"composite_tonemap.frag",
	"probe_prefilter.frag",
	"probe_accum.frag",
	"gtao.frag",
	"gtao_blur.frag",
	"lumen_temporal.frag",
	"lumen_denoise.frag",
	"sdf_bake.comp",
	"brickmap_shade.comp",
	"brickmap_bounce.comp",
	"sdfgi_update.comp",
	"sdfgi_apply.frag",
	"lumen_sp_trace.comp",
	"lumen_sp_filter_sh.comp",
	"lumen_sp_gather.frag",
	"vfx_init.comp",
	"vfx_spawn.comp",
	"vfx_hash_clear.comp",
	"vfx_hash_build.comp",
	"vfx_sim.comp",
	"vfx_finalize.comp",
	"vfx_particle.vert",
	"vfx_particle.frag",
	"vfx_ribbon.vert",
	"vfx_ribbon.frag",
	"vfx_fluid_depth.vert",
	"vfx_fluid_depth.frag",
	"vfx_fluid_thick.vert",
	"vfx_fluid_thick.frag",
	"vfx_fluid_blur.frag",
	"vfx_fluid_shade.frag",
}

cmd_shaders :: proc(args: []string) -> int {
	missing := false
	for tool in ([]string{"glslc", "spirv-cross"}) {
		if !have(tool) {
			fmt.eprintfln("haati: %s is not on PATH or MH_SHADER_TOOLS_DIR", tool)
			missing = true
		}
	}
	if missing {
		fmt.eprintln("haati: shader authoring needs glslc and spirv-cross on PATH or set MH_SHADER_TOOLS_DIR")
		return 1
	}
	return 0 if shaders_compile(force = true) else 1
}

// force compiles every shader. Otherwise a shader whose outputs are both newer
// than its source is skipped — builds call this on every run, and recompiling
// unchanged shaders each time is pure latency.
shaders_compile :: proc(force := false) -> bool {
	glslc_bin, ok_g := resolve_shader_tool("glslc")
	spirv_bin, ok_s := resolve_shader_tool("spirv-cross")
	if !ok_g || !ok_s do return false

	out_dir, _ := filepath.join({SHADER_DIR, "compiled"}, context.temp_allocator)
	os.make_directory_all(out_dir)

	common_headers := [?]string{
		"lighting_common.glsl",
		"pbr_surface.glsl",
		"mat_procedural.glsl",
		"vfx_common.glsl",
		"gi_common.glsl",
		"screen_common.glsl",
		"brickmap_common.glsl",
	}
	header_paths: [len(common_headers)]string
	for h, i in common_headers {
		header_paths[i], _ = filepath.join({SHADER_DIR, h}, context.temp_allocator)
	}
	for name in SHADERS {
		stage := name[strings.last_index(name, ".") + 1:]
		src, _ := filepath.join({SHADER_DIR, fmt.tprintf("%s.glsl", name)}, context.temp_allocator)
		spv, _ := filepath.join({out_dir, fmt.tprintf("%s.spv", name)}, context.temp_allocator)
		msl, _ := filepath.join({out_dir, fmt.tprintf("%s.msl", name)}, context.temp_allocator)

		up_to_date := !force && newer_than(spv, src) && newer_than(msl, src)
		if up_to_date {
			for hp in header_paths {
				if !newer_than(spv, hp) || !newer_than(msl, hp) {
					up_to_date = false
					break
				}
			}
		}
		if up_to_date {
			continue
		}

		if !step(fmt.tprintf("glslc %s", name), glslc_bin, fmt.tprintf("-fshader-stage=%s", stage), "-I", SHADER_DIR, src, "-o", spv) {
			return false
		}
		// Compile MSL into a staging file and only promote after binding remap + validation succeed
		// so a failed remap never leaves an unremapped `.msl` poisoning incremental builds.
		msl_tmp := fmt.tprintf("%s.tmp", msl)
		_ = os.remove(msl_tmp)
		if !step(fmt.tprintf("spirv-cross %s", name), spirv_bin, spv, "--msl", "--msl-decoration-binding", "--output", msl_tmp) {
			_ = os.remove(msl_tmp)
			return false
		}
		if !_remap_and_validate_msl_file(src, msl_tmp, name) {
			_ = os.remove(msl_tmp)
			return false
		}
		if rerr := os.rename(msl_tmp, msl); rerr != nil {
			_ = os.remove(msl_tmp)
			fmt.eprintfln("haati: failed to commit remapped MSL %s", msl)
			return false
		}
		fmt.printfln("compiled %s", name)
	}
	return true
}

_Glsl_Binding_Counts :: struct {
	num_ubos:      int,
	num_samplers:  int,
	ro_tex_max:    int,
	ro_buf_max:    int,
	num_rw_tex:    int,
	num_ro_tex:    int,
	num_ro_bufs:   int,
}

_parse_layout_int :: proc(layout_inner, key: string) -> (int, bool) {
	idx := strings.index(layout_inner, key)
	if idx < 0 do return 0, false
	rest := strings.trim_space(layout_inner[idx + len(key):])
	if !strings.has_prefix(rest, "=") do return 0, false
	rest = strings.trim_space(rest[1:])
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end += 1
	}
	if end == 0 do return 0, false
	v, ok := strconv.parse_int(rest[:end])
	return v, ok
}

_glsl_collect_counts_rec :: proc(path: string, visited: ^map[string]bool, c: ^_Glsl_Binding_Counts) -> bool {
	if visited[path] do return true
	visited[path] = true
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("haati: failed to read shader source %s: %v", path, err)
		return false
	}
	text := string(raw)
	dir := filepath.dir(path)
	for raw_line in strings.split_lines_iterator(&text) {
		line := raw_line
		if cmt := strings.index(line, "//"); cmt >= 0 {
			line = line[:cmt]
		}
		line = strings.trim_space(line)
		if len(line) == 0 do continue

		if strings.has_prefix(line, "#include") {
			q0 := strings.index_byte(line, '"')
			if q0 >= 0 {
				rest := line[q0 + 1:]
				q1 := strings.index_byte(rest, '"')
				if q1 > 0 {
					inc_path, _ := filepath.join({dir, rest[:q1]}, context.temp_allocator)
					if !_glsl_collect_counts_rec(inc_path, visited, c) do return false
				}
			}
			continue
		}

		if !strings.has_prefix(line, "layout") do continue
		lp := strings.index_byte(line, '(')
		rp := strings.index_byte(line, ')')
		if lp < 0 || rp <= lp do continue
		inner := line[lp + 1 : rp]
		binding, has_b := _parse_layout_int(inner, "binding")
		if !has_b do continue
		after := strings.trim_space(line[rp + 1:])
		is_readonly := strings.contains(after, "readonly ")

		is_sampler := strings.contains(after, "sampler1D") || strings.contains(after, "sampler2D") ||
			strings.contains(after, "sampler3D") || strings.contains(after, "samplerCube") ||
			strings.contains(after, "samplerBuffer")
		is_image := strings.contains(after, "image1D") || strings.contains(after, "image2D") ||
			strings.contains(after, "image3D") || strings.contains(after, "imageCube") ||
			strings.contains(after, "imageBuffer")
		is_buffer := strings.contains(after, " buffer ") || strings.has_prefix(after, "buffer ")
		is_uniform := strings.contains(after, "uniform ")

		if is_sampler {
			if binding + 1 > c.num_samplers do c.num_samplers = binding + 1
		} else if is_image {
			if is_readonly {
				if binding > c.ro_tex_max do c.ro_tex_max = binding
			} else {
				if binding + 1 > c.num_rw_tex do c.num_rw_tex = binding + 1
			}
		} else if is_buffer {
			if is_readonly {
				if binding > c.ro_buf_max do c.ro_buf_max = binding
			}
		} else if is_uniform {
			if binding + 1 > c.num_ubos do c.num_ubos = binding + 1
		}
	}
	return true
}

_glsl_collect_binding_counts :: proc(src_path: string) -> (_Glsl_Binding_Counts, bool) {
	c := _Glsl_Binding_Counts{ro_tex_max = -1, ro_buf_max = -1}
	visited := make(map[string]bool, 8, context.temp_allocator)
	if !_glsl_collect_counts_rec(src_path, &visited, &c) do return c, false
	if c.ro_tex_max >= c.num_samplers {
		c.num_ro_tex = c.ro_tex_max - c.num_samplers + 1
	}
	ro_buf_base := c.num_samplers + c.num_ro_tex
	if c.ro_buf_max >= ro_buf_base {
		c.num_ro_bufs = c.ro_buf_max - ro_buf_base + 1
	}
	return c, true
}

_split_msl_params :: proc(param_str: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 16, allocator)
	depth := 0
	start := 0
	for i := 0; i < len(param_str); i += 1 {
		ch := param_str[i]
		switch ch {
		case '<', '(', '[': depth += 1
		case '>', ')', ']': depth -= 1
		case ',':
			if depth == 0 {
				append(&out, strings.trim_space(param_str[start:i]))
				start = i + 1
			}
		}
	}
	tail := strings.trim_space(param_str[start:])
	if len(tail) > 0 {
		append(&out, tail)
	}
	return out[:]
}

_extract_msl_attr_slot :: proc(param, kind: string) -> (slot: int, start_idx: int, end_idx: int, ok: bool) {
	needle := fmt.tprintf("[[%s(", kind)
	idx := strings.index(param, needle)
	if idx < 0 do return 0, 0, 0, false
	num_start := idx + len(needle)
	num_end := num_start
	for num_end < len(param) && param[num_end] >= '0' && param[num_end] <= '9' {
		num_end += 1
	}
	if num_end == num_start do return 0, 0, 0, false
	if !strings.has_prefix(param[num_end:], ")]]") do return 0, 0, 0, false
	v, parsed := strconv.parse_int(param[num_start:num_end])
	if !parsed do return 0, 0, 0, false
	return v, idx, num_end + 3, true
}

_remap_and_validate_msl_file :: proc(glsl_src_path, msl_path, shader_name: string) -> bool {
	counts, ok_c := _glsl_collect_binding_counts(glsl_src_path)
	if !ok_c do return false

	raw, err := os.read_entire_file(msl_path, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("haati: failed to read compiled MSL %s: %v", msl_path, err)
		return false
	}
	msl_text := string(raw)

	// Locate the main0(...) entry-point declaration.
	entry_idx := -1
	for prefix in ([]string{"kernel void main0(", "vertex main0_out main0(", "vertex void main0(", "fragment main0_out main0(", "fragment void main0("}) {
		if idx := strings.index(msl_text, prefix); idx >= 0 {
			entry_idx = idx + len(prefix)
			break
		}
	}
	if entry_idx < 0 {
		fmt.eprintfln("haati: MSL entry point main0(...) not found in %s", msl_path)
		return false
	}

	// Find matching ')' of main0(...).
	depth := 1
	close_idx := -1
	for i := entry_idx; i < len(msl_text); i += 1 {
		if msl_text[i] == '(' do depth += 1
		else if msl_text[i] == ')' {
			depth -= 1
			if depth == 0 {
				close_idx = i
				break
			}
		}
	}
	if close_idx < 0 {
		fmt.eprintfln("haati: malformed main0(...) signature in %s", msl_path)
		return false
	}

	param_slice := msl_text[entry_idx:close_idx]
	params := _split_msl_params(param_slice, context.temp_allocator)

	used_buffers  := make(map[int]string, 16, context.temp_allocator)
	used_textures := make(map[int]string, 16, context.temp_allocator)
	used_samplers := make(map[int]string, 16, context.temp_allocator)

	rebuilt := strings.builder_make(0, len(param_slice) + 64, context.temp_allocator)
	for p, pi in params {
		if pi > 0 do strings.write_string(&rebuilt, ", ")
		out_p := p

		if b, s_idx, e_idx, is_buf := _extract_msl_attr_slot(p, "buffer"); is_buf {
			new_slot := b
			if strings.has_prefix(p, "constant ") {
				new_slot = b
			} else if strings.has_prefix(p, "const device ") {
				ro_base := counts.num_samplers + counts.num_ro_tex
				new_slot = counts.num_ubos + (b - ro_base)
			} else if strings.has_prefix(p, "device ") {
				new_slot = counts.num_ubos + counts.num_ro_bufs + (b - counts.num_rw_tex)
			}
			if new_slot < 0 {
				fmt.eprintfln("haati: MSL remap error in %s: negative buffer slot %d for '%s' (counts=%v)", shader_name, new_slot, p, counts)
				return false
			}
			if prev, dup := used_buffers[new_slot]; dup {
				fmt.eprintfln("haati: MSL duplicate [[buffer(%d)]] in %s: '%s' collides with '%s'", new_slot, shader_name, p, prev)
				return false
			}
			used_buffers[new_slot] = p
			out_p = fmt.tprintf("%s[[buffer(%d)]]%s", p[:s_idx], new_slot, p[e_idx:])
		} else if t, s_idx, e_idx, is_tex := _extract_msl_attr_slot(p, "texture"); is_tex {
			new_slot := t
			if strings.contains(p, "access::write") || strings.contains(p, "access::read_write") {
				new_slot = counts.num_samplers + counts.num_ro_tex + t
			}
			if new_slot < 0 {
				fmt.eprintfln("haati: MSL remap error in %s: negative texture slot %d for '%s'", shader_name, new_slot, p)
				return false
			}
			if prev, dup := used_textures[new_slot]; dup {
				fmt.eprintfln("haati: MSL duplicate [[texture(%d)]] in %s: '%s' collides with '%s'", new_slot, shader_name, p, prev)
				return false
			}
			used_textures[new_slot] = p
			out_p = fmt.tprintf("%s[[texture(%d)]]%s", p[:s_idx], new_slot, p[e_idx:])
		} else if sm, _, _, is_smp := _extract_msl_attr_slot(p, "sampler"); is_smp {
			if prev, dup := used_samplers[sm]; dup {
				fmt.eprintfln("haati: MSL duplicate [[sampler(%d)]] in %s: '%s' collides with '%s'", sm, shader_name, p, prev)
				return false
			}
			used_samplers[sm] = p
		}

		strings.write_string(&rebuilt, out_p)
	}

	final_msl := strings.builder_make(0, len(msl_text) + 64, context.temp_allocator)
	strings.write_string(&final_msl, msl_text[:entry_idx])
	strings.write_string(&final_msl, strings.to_string(rebuilt))
	strings.write_string(&final_msl, msl_text[close_idx:])

	if werr := os.write_entire_file(msl_path, transmute([]u8)strings.to_string(final_msl)); werr != nil {
		fmt.eprintfln("haati: failed to write remapped MSL %s: %v", msl_path, werr)
		return false
	}
	return true
}
