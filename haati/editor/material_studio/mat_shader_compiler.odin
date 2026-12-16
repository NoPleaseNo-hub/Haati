package material_studio

// =============================================================================
// SHADER STUDIO V2 — ASYNC SANDBOX `glslc` + `spirv-cross` COMPILER
// (`mat_shader_compiler.odin`)
// =============================================================================
// Compiles `.shader.glsl` off the UI thread via `engine.BG_Process`, parses
// `glslc` errors into `code_canvas.Canvas_Diagnostic` squiggles, hot-registers
// live in-memory preview shaders via `gfx.shader_register_or_replace_fragment`,
// and atomically writes `.shader.glsl` + `.mgraph` (`HTMGR001`) + `.mat` (`HTMAT001`)
// ONLY after 100% compiler validation succeeds!
// Zero `context.allocator =` mutations.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import cc "haati:editor/code_canvas"
import inspector "haati:editor/inspector"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import asset_pipeline "haati:engine_editor/asset_pipeline"

MAT_PREVIEW_SHADER_NAME :: "__haati_shader_studio_v2_preview"

Mat_Compile_Stage :: enum u8 {
	Idle          = 0,
	Glslc         = 1,
	Spirv_Cross   = 2,
	Spirv_Reflect = 3,
}

Mat_Sync_Compile_Result :: struct {
	ok:           bool,
	spv_bytes:    int,
	msl_bytes:    int,
	reflect_json: string,
	log_text:     string,
	diagnostics:  []cc.Canvas_Diagnostic,
}

@(private = "package")
_Mat_Sandbox_V2 :: struct {
	stage:            Mat_Compile_Stage,
	bg_proc:          engine.BG_Process,
	launch_gen:           u64,
	launch_edit_rev:      u64,
	commit_to_disk:       bool,
	raw_unliftable:       bool,
	has_ubo:              bool,
	sandbox_glsl:         string,
	sandbox_spv:          string,
	sandbox_msl:          string,
	sandbox_reflect:      string,
	log_path:             string,
	target_glsl_path:     string,
	target_mat_path:      string,
	mat_guid:             engine.Asset_GUID,
	snap_mgraph_bytes:    []u8,
	snap_has_primary_tex: bool,
	snap_primary_tex:     engine.Asset_GUID,
	snap_textures:    [dynamic]engine.Material_Texture,
	snap_properties:  [dynamic]engine.Material_Property,
}

@(private = "package")
_mat_sandbox: _Mat_Sandbox_V2

// Parses `glslc` error/warning output lines into exact-sized `code_canvas.Canvas_Diagnostic` slice.
parse_glslc_diagnostics :: proc(raw_log: string, alloc := context.temp_allocator, source_hint: string = "") -> []cc.Canvas_Diagnostic {
	if len(raw_log) == 0 do return nil
	tmp := make([dynamic]cc.Canvas_Diagnostic, 0, 8, context.temp_allocator)
	src_base := source_hint != "" ? filepath.base(source_hint) : ""
	for raw_ln in strings.split_lines(raw_log, context.temp_allocator) {
		ln := strings.trim_space(raw_ln)
		if ln == "" do continue
		sev: cc.Canvas_Diag_Severity
		is_err  := strings.contains(ln, ": error:")
		is_warn := strings.contains(ln, ": warning:")
		if !is_err && !is_warn do continue
		sev = is_err ? .Error : .Warning

		tag := is_err ? ": error:" : ": warning:"
		tag_idx := strings.index(ln, tag)
		if tag_idx < 0 do continue
		msg := strings.trim_space(ln[tag_idx + len(tag):])
		prefix := ln[:tag_idx]

		// Parse `file:line` OR `file:line:col` cleanly (handling Windows drive `C:\...` colons!)
		line_num := 1
		col_num  := 1
		file_part := prefix
		if c1 := strings.last_index_byte(prefix, ':'); c1 >= 0 && c1 + 1 < len(prefix) {
			if n1, ok1 := strconv.parse_int(prefix[c1 + 1:]); ok1 && n1 > 0 {
				before_c1 := prefix[:c1]
				if c2 := strings.last_index_byte(before_c1, ':'); c2 >= 0 && c2 + 1 < len(before_c1) {
					if n2, ok2 := strconv.parse_int(before_c1[c2 + 1:]); ok2 && n2 > 0 {
						line_num  = n2
						col_num   = n1
						file_part = before_c1[:c2]
					} else {
						line_num  = n1
						file_part = before_c1
					}
				} else {
					line_num  = n1
					file_part = before_c1
				}
			}
		}

		final_msg := msg != "" ? msg : ln
		if src_base != "" && file_part != "" {
			err_base := filepath.base(file_part)
			if err_base != "" && !strings.equal_fold(err_base, src_base) {
				final_msg = fmt.tprintf("[%s:%d] %s", err_base, line_num, final_msg)
				line_num = 1
				col_num  = 1
			}
		}

		append(&tmp, cc.Canvas_Diagnostic{
			line     = line_num,
			col      = col_num,
			length   = 0,
			severity = sev,
			message  = strings.clone(final_msg, alloc),
		})
	}
	if len(tmp) == 0 do return nil
	return slice.clone(tmp[:], alloc)
}

destroy_canvas_diagnostics :: proc(diags: []cc.Canvas_Diagnostic, alloc := context.allocator) {
	a := alloc if alloc.procedure != nil else runtime.default_allocator()
	for d in diags {
		if d.message != "" do delete(d.message, a)
	}
	delete(diags, a)
}

@(private = "package")
_mat_sandbox_clear :: proc() {
	a := runtime.default_allocator()
	engine.bg_process_kill(&_mat_sandbox.bg_proc)
	if _mat_sandbox.sandbox_glsl     != "" do delete(_mat_sandbox.sandbox_glsl, a)
	if _mat_sandbox.sandbox_spv      != "" do delete(_mat_sandbox.sandbox_spv, a)
	if _mat_sandbox.sandbox_msl      != "" do delete(_mat_sandbox.sandbox_msl, a)
	if _mat_sandbox.sandbox_reflect  != "" do delete(_mat_sandbox.sandbox_reflect, a)
	if _mat_sandbox.log_path         != "" do delete(_mat_sandbox.log_path, a)
	if _mat_sandbox.target_glsl_path != "" do delete(_mat_sandbox.target_glsl_path, a)
	if _mat_sandbox.target_mat_path  != "" do delete(_mat_sandbox.target_mat_path, a)
	for &mt in _mat_sandbox.snap_textures {
		if mt.name != "" do delete(mt.name, a)
	}
	delete(_mat_sandbox.snap_textures)
	for &mp in _mat_sandbox.snap_properties {
		if mp.name != "" do delete(mp.name, a)
	}
	delete(_mat_sandbox.snap_properties)
	if len(_mat_sandbox.snap_mgraph_bytes) > 0 do delete(_mat_sandbox.snap_mgraph_bytes, a)
	_mat_sandbox = {}
}

@(private = "file")
_build_glslc_args :: proc(glslc_bin, src_glsl, out_spv: string, alloc := context.temp_allocator, target_glsl := "") -> []string {
	shaders_inc := asset_pipeline.shader_resolve_include_dir_path(context.temp_allocator)
	mat_lib_inc, _ := filepath.join({shaders_inc, "mat_lib"}, context.temp_allocator)
	args := make([dynamic]string, 0, 16, alloc)
	append(&args, glslc_bin, "-fshader-stage=frag")
	if target_glsl != "" {
		if tdir := filepath.dir(target_glsl); tdir != "" && tdir != "." && os.is_dir(tdir) {
			append(&args, "-I", tdir)
		}
	}
	append(&args, "-I", shaders_inc, "-I", mat_lib_inc)
	if engine.asset_db.root_path != "" {
		if adb_lib, jerr := filepath.join({engine.asset_db.root_path, "shaders", "lib"}, context.temp_allocator); jerr == nil && os.is_dir(adb_lib) {
			append(&args, "-I", adb_lib)
		}
	}
	if os.is_dir("assets/shaders/lib") {
		append(&args, "-I", "assets/shaders/lib")
	}
	append(&args, src_glsl, "-o", out_spv)
	return args[:]
}

@(private = "package")
_mat_sandbox_start_compile :: proc(
	glsl_src:        string,
	target_glsl:     string,
	target_mat:      string,
	mat_guid:        engine.Asset_GUID,
	g:               ^Mat_Graph_V2,
	commit_to_disk:  bool,
	raw_unliftable:  bool = false,
) -> bool {
	if len(strings.trim_space(glsl_src)) == 0 do return false
	if commit_to_disk && target_glsl == "" {
		_studio_v2_set_status("Shader save blocked: no target .shader.glsl path set (connect or create a .mat first)", is_err = true)
		return false
	}
	if commit_to_disk && (_mat_path_is_readonly_engine_pkg(target_glsl) || _mat_path_is_readonly_engine_pkg(target_mat)) {
		_studio_v2_set_status("Engine material/shader is read-only — clone into project assets/ first", is_err = true)
		return false
	}

	glslc_bin, spirv_bin, have_both := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
	if len(glslc_bin) == 0 {
		glslc_bin, _ = engine.resolve_host_tool("glslc", "tools/shader_tools", "MH_SHADER_TOOLS_DIR", false, context.temp_allocator)
	}
	if len(glslc_bin) == 0 || !have_both || len(spirv_bin) == 0 {
		_studio_v2_set_status("Shader compile blocked: glslc/spirv-cross not found in tools/shader_tools or PATH", is_err = true)
		return false
	}

	stem := "CustomSurface"
	if target_glsl != "" {
		b := filepath.base(target_glsl)
		stem = strings.trim_suffix(strings.trim_suffix(b, ".glsl"), ".shader")
	} else if target_mat != "" {
		stem = strings.trim_suffix(filepath.base(target_mat), filepath.ext(target_mat))
	}
	if stem == "" do stem = "CustomSurface"

	path_hash: u32 = 2166136261
	key_src := target_glsl != "" ? target_glsl : target_mat
	for i in 0 ..< len(key_src) {
		path_hash = (path_hash ~ u32(key_src[i])) * 16777619
	}
	s_stem := fmt.tprintf("%s_%08x_v2", stem, path_hash)

	_ = os.make_directory("builds")
	_ = os.make_directory("builds/sandbox_materials")
	sandbox_glsl    := fmt.tprintf("builds/sandbox_materials/%s.shader.glsl", s_stem)
	sandbox_spv     := fmt.tprintf("builds/sandbox_materials/%s.spv", s_stem)
	sandbox_msl     := fmt.tprintf("builds/sandbox_materials/%s.msl", s_stem)
	sandbox_reflect := fmt.tprintf("builds/sandbox_materials/%s.reflect.json", s_stem)
	sandbox_log     := fmt.tprintf("builds/sandbox_materials/%s.log", s_stem)

	// Terminate any previous sandbox glslc/spirv-cross BEFORE overwriting `sandbox_glsl` (Windows file-lock safety!).
	_mat_sandbox_clear()
	if !engine.os_write_file_atomic(sandbox_glsl, transmute([]u8)glsl_src) {
		_studio_v2_set_status("Shader Sandbox error: could not write builds/sandbox_materials/", is_err = true)
		return false
	}

	args := _build_glslc_args(glslc_bin, sandbox_glsl, sandbox_spv, context.temp_allocator, target_glsl)
	bp, started := engine.bg_process_start_to_file("", args, nil, sandbox_log)
	if !started {
		_studio_v2_set_status("Shader Sandbox error: could not launch glslc", is_err = true)
		return false
	}

	a := runtime.default_allocator()
	_mat_sandbox.stage            = .Glslc
	_mat_sandbox.bg_proc          = bp
	_mat_sandbox.launch_gen       = _studio_v2.session_gen
	_mat_sandbox.launch_edit_rev  = _studio_v2.edit_rev
	_mat_sandbox.commit_to_disk   = commit_to_disk
	_mat_sandbox.raw_unliftable   = raw_unliftable
	_mat_sandbox.has_ubo          = false
	_mat_sandbox.snap_has_primary_tex = false
	_mat_sandbox.snap_primary_tex     = {}
	_mat_sandbox.sandbox_glsl     = strings.clone(sandbox_glsl, a)
	_mat_sandbox.sandbox_spv      = strings.clone(sandbox_spv, a)
	_mat_sandbox.sandbox_msl      = strings.clone(sandbox_msl, a)
	_mat_sandbox.sandbox_reflect  = strings.clone(sandbox_reflect, a)
	_mat_sandbox.log_path         = strings.clone(sandbox_log, a)
	_mat_sandbox.target_glsl_path = target_glsl != "" ? strings.clone(target_glsl, a) : ""
	_mat_sandbox.target_mat_path  = target_mat != "" ? strings.clone(target_mat, a) : ""
	_mat_sandbox.mat_guid         = mat_guid
	_mat_sandbox.snap_mgraph_bytes = nil
	if commit_to_disk && g != nil && !raw_unliftable {
		if mblob, mok := mgraph_encode_binary(g, a); mok && len(mblob) > 0 {
			_mat_sandbox.snap_mgraph_bytes = mblob
		}
	}
	_mat_sandbox.snap_textures    = make([dynamic]engine.Material_Texture, 0, 8, a)
	_mat_sandbox.snap_properties  = make([dynamic]engine.Material_Property, 0, 8, a)

	if g != nil && !raw_unliftable {
		if has_pri, pri_guid, texs, props, bok := mat_v2_collect_mat_bindings(g, context.temp_allocator); bok {
			_mat_sandbox.snap_has_primary_tex = has_pri
			_mat_sandbox.snap_primary_tex     = pri_guid
			for st in texs {
				append(&_mat_sandbox.snap_textures, engine.Material_Texture{
					name    = strings.clone(st.name, a),
					texture = st.texture,
				})
			}
			for sp in props {
				append(&_mat_sandbox.snap_properties, engine.Material_Property{
					name  = strings.clone(sp.name, a),
					value = sp.value,
				})
			}
		}
	}

	_studio_v2_set_status(commit_to_disk ? "Compiling & validating .shader.glsl..." : "Compiling live preview shader...")
	return true
}

@(private = "file")
_mat_sandbox_on_validated :: proc() {
	if _mat_sandbox.launch_gen != _studio_v2.session_gen do return

	spv, spv_err := os.read_entire_file(_mat_sandbox.sandbox_spv, context.temp_allocator)
	msl, msl_err := os.read_entire_file(_mat_sandbox.sandbox_msl, context.temp_allocator)
	if spv_err != nil || msl_err != nil || (len(spv) == 0 && len(msl) == 0) {
		_studio_v2_set_status("Shader Sandbox error: compiled bytecode missing", is_err = true)
		return
	}

	// Clear stale compiler squiggles!
	_studio_v2_set_diagnostics(nil)

	// Parse real `spirv-cross --reflect` metadata so SDL_GPU sampler/UBO/MRT counts and UBO member
	// offsets match the compiled SPIR-V 100% identically to the asset pipeline!
	ref_bytes, ref_err := os.read_entire_file(_mat_sandbox.sandbox_reflect, context.temp_allocator)
	ref_info: asset_pipeline.Shader_Reflect_Info
	ref_ok := false
	if ref_err == nil && len(ref_bytes) > 0 {
		ref_info, ref_ok = asset_pipeline.shader_parse_reflect_json(ref_bytes)
	}
	num_samplers  := ref_info.num_samplers        if ref_ok else engine.SHADER_MAX_SAMPLERS
	num_ubos      := ref_info.num_uniform_buffers if ref_ok else u32(1)
	writes_albedo := ref_info.writes_albedo       if ref_ok else true
	has_ubo       := ref_info.block_size > 0      if ref_ok else false

	// Hot-register live preview shader in GPU memory immediately (0 disk writes required for live preview!).
	if gfx.device() != nil {
		if gfx.shader_register_or_replace_fragment(MAT_PREVIEW_SHADER_NAME, spv, msl, num_samplers, num_ubos, writes_albedo) {
			_studio_v2.preview_shader_ready = true
			_studio_v2.preview_shader_rev  += 1
			_studio_v2.preview_has_ubo      = has_ubo
			_studio_v2_set_preview_reflect(ref_info.block_size, ref_info.properties[:])
		}
	}

	if !_mat_sandbox.commit_to_disk {
		_studio_v2_set_status("Live preview shader compiled cleanly (0 errors)")
		return
	}

	// Atomic commit of `.shader.glsl` + Zero-JSON `.mgraph` (`HTMGR001`) + Zero-JSON `.mat` (`HTMAT001`)
	raw_glsl, gerr := os.read_entire_file(_mat_sandbox.sandbox_glsl, context.temp_allocator)
	if gerr != nil || len(raw_glsl) == 0 {
		_studio_v2_set_status("Shader commit failed: missing validated .shader.glsl", is_err = true)
		return
	}

	target_glsl := _mat_sandbox.target_glsl_path
	if target_glsl != "" {
		if _mat_path_is_readonly_engine_pkg(target_glsl) {
			_studio_v2_set_status("Engine shader is read-only — clone into project assets/ to save", is_err = true)
			return
		}
		_ = os.make_directory_all(filepath.dir(target_glsl))
		if !engine.os_write_file_atomic(target_glsl, raw_glsl) {
			_studio_v2_set_status(fmt.tprintf("Failed writing '%s'", target_glsl), is_err = true)
			return
		}
		if !_mat_sandbox.raw_unliftable {
			if len(_mat_sandbox.snap_mgraph_bytes) > 0 {
				sp := mgraph_sidecar_path_for_shader(target_glsl, context.temp_allocator)
				if !engine.has_active_project() || (engine.path_is_writable_in_active_project(target_glsl) && engine.path_is_writable_in_active_project(sp)) {
					_ = engine.os_write_file_atomic(sp, _mat_sandbox.snap_mgraph_bytes)
				}
			} else {
				_ = mgraph_save_sidecar(target_glsl, &_studio_v2.graph)
			}
		}
		_, _ = asset_pipeline.asset_db_register_file(target_glsl)
		_ = asset_pipeline.asset_pipeline_reimport(target_glsl)
		engine.shader_path_changed(target_glsl)
		engine.asset_db_request_refresh()
	}

	// Link `.shader.glsl` into connected `.mat` and sync reflected textures + UBO params.
	if !engine.asset_guid_is_empty(_mat_sandbox.mat_guid) && target_glsl != "" {
		if sh_guid, sh_ok := engine.asset_db_lookup_guid_any(target_glsl); sh_ok {
			if mat_ptr, lok := engine.material_load(_mat_sandbox.mat_guid); lok && mat_ptr != nil {
				a := runtime.default_allocator()
				updated := engine.material_clone(mat_ptr^, a)
				defer engine.material_destroy_with(&updated, a)
				updated.custom_shader = sh_guid
				if !_mat_sandbox.raw_unliftable {
					_mat_apply_bindings_to_material(
						&updated,
						_mat_sandbox.snap_has_primary_tex,
						_mat_sandbox.snap_primary_tex,
						_mat_sandbox.snap_textures[:],
						_mat_sandbox.snap_properties[:],
						a,
					)
				}
				// Reconcile against compiled shader reflection so removed uniform/texture rows are pruned!
				_ = engine.material_sync_properties(&updated)
				mat_save_ok := true
				if _mat_sandbox.target_mat_path != "" {
					mat_save_ok = engine.material_save_to_file(_mat_sandbox.target_mat_path, updated)
				}
				engine.material_queue_commit(_mat_sandbox.mat_guid, updated)
				inspector.asset_doc_sync_material(_mat_sandbox.mat_guid, updated, clear_dirty = mat_save_ok)
				if !mat_save_ok {
					_studio_v2_set_status(fmt.tprintf("Compiled shader, but failed writing '%s'", filepath.base(_mat_sandbox.target_mat_path)), is_err = true)
					return
				}
			}
		}
	}

	if _studio_v2.edit_rev == _mat_sandbox.launch_edit_rev {
		_studio_v2.code_dirty = false
	}
	_studio_v2_set_status(fmt.tprintf("Compiled & saved '%s' + .mgraph (Zero-JSON)", filepath.base(target_glsl)))
	_record_overwatch(fmt.tprintf("Compiled Shader Studio V2 '%s'", filepath.base(target_glsl)))
	_notify_material_saved()
}

// Exported background poll + activity probe so editor main loop drives async
// `glslc -> spirv-cross -> disk commit` even when the Material Studio tab is unfocused or closed.
tick_background :: proc() {
	_mat_sandbox_tick()
}

has_pending_async_work :: proc() -> bool {
	return _mat_sandbox.stage != .Idle
}

@(private = "package")
_mat_sandbox_tick :: proc() {
	if _mat_sandbox.stage == .Idle do return
	exited, exit_code := engine.bg_process_poll(&_mat_sandbox.bg_proc)
	if !exited do return

	if exit_code != 0 {
		err_bytes, _ := os.read_entire_file(_mat_sandbox.log_path, context.temp_allocator)
		log_s := string(err_bytes)
		diags := parse_glslc_diagnostics(log_s, runtime.default_allocator(), _mat_sandbox.sandbox_glsl)
		_studio_v2_set_diagnostics(diags)

		first_line := strings.trim_space(log_s)
		if nl := strings.index_byte(first_line, '\n'); nl >= 0 do first_line = first_line[:nl]
		if len(first_line) > 130 do first_line = first_line[:130]
		_studio_v2_set_status(fmt.tprintf("GLSL error (live material preserved): %s", first_line), is_err = true)
		_record_overwatch(fmt.tprintf("Shader compile error: %s", first_line))
		_mat_sandbox_clear()
		return
	}

	if _mat_sandbox.stage == .Glslc {
		_, spirv_bin, have_both := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
		if !have_both || len(spirv_bin) == 0 {
			_studio_v2_set_status("Shader Sandbox error: spirv-cross missing", is_err = true)
			_mat_sandbox_clear()
			return
		}
		bp, started := engine.bg_process_start_to_file("", {
			spirv_bin, _mat_sandbox.sandbox_spv, "--msl", "--msl-decoration-binding", "--output", _mat_sandbox.sandbox_msl,
		}, nil, _mat_sandbox.log_path)
		if !started {
			_studio_v2_set_status("Shader Sandbox error: failed launching spirv-cross", is_err = true)
			_mat_sandbox_clear()
			return
		}
		_mat_sandbox.bg_proc = bp
		_mat_sandbox.stage   = .Spirv_Cross
		return
	}

	if _mat_sandbox.stage == .Spirv_Cross {
		_, spirv_bin, have_both := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
		if !have_both || len(spirv_bin) == 0 {
			_studio_v2_set_status("Shader Sandbox error: spirv-cross missing for --reflect", is_err = true)
			_mat_sandbox_clear()
			return
		}
		bp, started := engine.bg_process_start_to_file("", {
			spirv_bin, _mat_sandbox.sandbox_spv, "--reflect", "--output", _mat_sandbox.sandbox_reflect,
		}, nil, _mat_sandbox.log_path)
		if !started {
			_studio_v2_set_status("Shader Sandbox error: failed launching spirv-cross --reflect", is_err = true)
			_mat_sandbox_clear()
			return
		}
		_mat_sandbox.bg_proc = bp
		_mat_sandbox.stage   = .Spirv_Reflect
		return
	}

	if _mat_sandbox.stage == .Spirv_Reflect {
		_mat_sandbox_on_validated()
		_mat_sandbox_clear()
	}
}

// Synchronous real `glslc` + `spirv-cross` validation helper (used by automated tests & CLI).
mat_v2_compile_glsl_sync :: proc(
	glsl_src:    string,
	stem:        string = "probe_v2",
	alloc        := context.temp_allocator,
	target_glsl: string = "",
) -> (res: Mat_Sync_Compile_Result) {
	glslc_bin, spirv_bin, have_both := asset_pipeline.shader_resolve_toolchain_paths(context.temp_allocator)
	if !have_both || glslc_bin == "" || spirv_bin == "" {
		res.log_text = strings.clone("glslc/spirv-cross toolchain not found", alloc)
		return
	}

	tmp_dir := "builds/sandbox_materials"
	_ = os.make_directory_all(tmp_dir)
	pid := os.get_pid()
	src_p := fmt.tprintf("%s/%s_%d.shader.glsl", tmp_dir, stem, pid)
	spv_p := fmt.tprintf("%s/%s_%d.spv", tmp_dir, stem, pid)
	msl_p := fmt.tprintf("%s/%s_%d.msl", tmp_dir, stem, pid)
	ref_p := fmt.tprintf("%s/%s_%d.reflect.json", tmp_dir, stem, pid)
	log_p := fmt.tprintf("%s/%s_%d.log", tmp_dir, stem, pid)
	defer {
		os.remove(src_p)
		os.remove(spv_p)
		os.remove(msl_p)
		os.remove(ref_p)
		os.remove(log_p)
	}

	if !engine.os_write_file_atomic(src_p, transmute([]u8)glsl_src) {
		res.log_text = strings.clone("failed writing temp shader file", alloc)
		return
	}

	run_wait :: proc(argv: []string, log_file: string) -> (exit_code: int, log_out: string) {
		bp, started := engine.bg_process_start_to_file("", argv, nil, log_file)
		if !started do return -1, "failed to launch subprocess"
		defer engine.bg_process_kill(&bp)
		exited, code := engine.bg_process_wait(&bp, 30000)
		raw, _ := os.read_entire_file(log_file, context.temp_allocator)
		if !exited do return -1, "subprocess timed out"
		return code, string(raw)
	}

	g_args := _build_glslc_args(glslc_bin, src_p, spv_p, context.temp_allocator, target_glsl)
	g_code, g_log := run_wait(g_args, log_p)
	if g_code != 0 {
		res.log_text    = strings.clone(g_log, alloc)
		res.diagnostics = parse_glslc_diagnostics(g_log, alloc, src_p)
		return
	}

	m_code, m_log := run_wait({spirv_bin, spv_p, "--msl", "--msl-decoration-binding", "--output", msl_p}, log_p)
	if m_code != 0 {
		res.log_text = strings.clone(m_log, alloc)
		return
	}

	r_code, r_log := run_wait({spirv_bin, spv_p, "--reflect", "--output", ref_p}, log_p)
	if r_code != 0 {
		res.log_text = strings.clone(r_log, alloc)
		return
	}

	spv_raw, _ := os.read_entire_file(spv_p, context.temp_allocator)
	msl_raw, _ := os.read_entire_file(msl_p, context.temp_allocator)
	ref_raw, _ := os.read_entire_file(ref_p, context.temp_allocator)
	res.ok           = len(spv_raw) > 0 && len(msl_raw) > 0
	res.spv_bytes    = len(spv_raw)
	res.msl_bytes    = len(msl_raw)
	res.reflect_json = strings.clone(string(ref_raw), alloc)
	return
}
