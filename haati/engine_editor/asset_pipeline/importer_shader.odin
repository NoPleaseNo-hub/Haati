package asset_pipeline

// User shader importer (docs/Materials.md). A `.glsl` asset is a FRAGMENT
// shader only — the vertex stage is always the built-in world vertex shader.
// Import shells out to the same toolchain as `mh shaders` (glslc →
// SPIR-V, spirv-cross → MSL + reflection) and caches both blobs in the
// artifact; contributors WITHOUT the toolchain can still open the project —
// only authoring/editing shaders needs `brew install shaderc spirv-cross`.
// The artifact FORMAT and its parse live in the engine
// (asset_importer_shader.odin) — runtime shader loading reads them.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "haati:engine"
import "haati:engine/log"

@(private = "file")
_FALLBACK_FRAG_SPV := #load("../../engine/gfx/shaders/compiled/world.frag.spv")
@(private = "file")
_FALLBACK_FRAG_MSL := #load("../../engine/gfx/shaders/compiled/world.frag.msl")

@(private = "file")
_warned_missing_toolchain := false

_resolve_shader_tool :: proc(tool: string, alloc := context.temp_allocator) -> (string, bool) {
	return engine.resolve_host_tool(tool, "tools/shader_tools", "MH_SHADER_TOOLS_DIR", false, alloc)
}

_have_shader_toolchain :: proc() -> bool {
	_, ok_g := _resolve_shader_tool("glslc")
	_, ok_s := _resolve_shader_tool("spirv-cross")
	return ok_g && ok_s
}

// Resolves host shader compiler paths (`glslc` and `spirv-cross`) using the centralized Asset Pipeline toolchain lookup.
shader_resolve_toolchain_paths :: proc(alloc := context.temp_allocator) -> (glslc_bin: string, spvc_bin: string, ok: bool) {
	g, ok_g := _resolve_shader_tool("glslc", alloc)
	s, ok_s := _resolve_shader_tool("spirv-cross", alloc)
	return g, s, ok_g && ok_s
}

// Resolves the engine shader `#include` directory (`engine/gfx/shaders` or `haati/engine/gfx/shaders`).
shader_resolve_include_dir_path :: proc(alloc := context.temp_allocator) -> string {
	return _resolve_shader_include_dir(alloc)
}

_write_fallback_shader_artifact :: proc(source_path: string, artifact_path: string) -> bool {
	engine._ensure_artifact_dir(artifact_path)

	spv := _FALLBACK_FRAG_SPV
	msl := _FALLBACK_FRAG_MSL

	header := engine.Shader_Artifact_Header{
		spv_len             = u32(len(spv)),
		msl_len             = u32(len(msl)),
		num_samplers        = 1,
		num_uniform_buffers = 1,
		block_size          = 0,
		property_count      = 0,
		texture_count       = 0,
		flags               = engine.SHADER_ARTIFACT_FLAG_WRITES_ALBEDO,
	}
	copy(header.magic[:], engine.SHADER_ARTIFACT_MAGIC)

	blob := make([dynamic]u8, 0, size_of(engine.Shader_Artifact_Header) + len(spv) + len(msl), context.temp_allocator)
	header_bytes := (^[size_of(engine.Shader_Artifact_Header)]u8)(&header)
	append(&blob, ..header_bytes[:])
	append(&blob, ..spv)
	append(&blob, ..msl)

	if !engine.os_write_file_atomic(artifact_path, blob[:]) {
		log.errorf("[Pipeline] Failed to write fallback shader artifact: %s", artifact_path)
		return false
	}

	fmt.printf("[Pipeline] Imported fallback shader: %s -> %s\n", source_path, artifact_path)
	return true
}

_import_shader :: proc(source_path: string, artifact_path: string, settings: rawptr) -> bool {
	engine._ensure_artifact_dir(artifact_path)

	if !_have_shader_toolchain() {
		if !_warned_missing_toolchain {
			_warned_missing_toolchain = true
			when ODIN_OS == .Windows {
				log.warningf("[Pipeline] glslc/spirv-cross not found on PATH — using fallback shader. (To author custom shaders, install Vulkan SDK or shaderc & spirv-cross)")
			} else {
				log.warningf("[Pipeline] glslc/spirv-cross not found on PATH — using fallback shader. (To author custom shaders, run `brew install shaderc spirv-cross`)")
			}
		}
		return _write_fallback_shader_artifact(source_path, artifact_path)
	}

	seq := sync.atomic_add(&_shader_tool_seq, 1)
	pid := os.get_pid()
	tmp_spv  := fmt.tprintf("%s.%d.%d.spv.tmp", artifact_path, pid, seq)
	tmp_msl  := fmt.tprintf("%s.%d.%d.msl.tmp", artifact_path, pid, seq)
	tmp_json := fmt.tprintf("%s.%d.%d.json.tmp", artifact_path, pid, seq)
	defer os.remove(tmp_spv)
	defer os.remove(tmp_msl)
	defer os.remove(tmp_json)

	// Input file FIRST for spirv-cross: --reflect greedily consumes a
    // following bare argument as its optional format, eating the input path.
    // --msl-decoration-binding: keep GLSL binding numbers as Metal buffer
    // indices — by default spirv-cross assigns them SEQUENTIALLY, so a lone
    // MaterialUBO at binding=1 would land at buffer(0) while the engine
    // pushes property data to slot 1 (silently reading the light UBO).
    glslc_bin, _ := _resolve_shader_tool("glslc")
    spirv_bin, _ := _resolve_shader_tool("spirv-cross")
    shaders_dir := _resolve_shader_include_dir()
    mat_lib_dir, _ := filepath.join({shaders_dir, "mat_lib"}, context.temp_allocator)
    glslc_args := make([dynamic]string, 0, 12, context.temp_allocator)
    append(&glslc_args, glslc_bin, "-fshader-stage=frag", "-I", shaders_dir, "-I", mat_lib_dir)
    if engine.asset_db.root_path != "" {
        if adb_lib, jerr := filepath.join({engine.asset_db.root_path, "shaders", "lib"}, context.temp_allocator); jerr == nil && os.is_dir(adb_lib) {
            append(&glslc_args, "-I", adb_lib)
        }
    }
    if os.is_dir("assets/shaders/lib") {
        append(&glslc_args, "-I", "assets/shaders/lib")
    }
    append(&glslc_args, source_path, "-o", tmp_spv)
    if !_run_tool(glslc_args[:], source_path) do return false
    if !_run_tool({spirv_bin, tmp_spv, "--msl", "--msl-decoration-binding", "--output", tmp_msl}, source_path) do return false
    if !_run_tool({spirv_bin, tmp_spv, "--reflect", "--output", tmp_json}, source_path) do return false

    spv, spv_err := os.read_entire_file(tmp_spv, context.temp_allocator)
    msl, msl_err := os.read_entire_file(tmp_msl, context.temp_allocator)
    reflect_data, json_err := os.read_entire_file(tmp_json, context.temp_allocator)
    if spv_err != nil || msl_err != nil || json_err != nil {
        log.errorf("[Pipeline] Shader tool output missing: %s", source_path)
        return false
    }

    reflect, reflect_ok := _shader_reflect(reflect_data)
    if !reflect_ok {
        log.errorf("[Pipeline] Failed to parse shader reflection: %s", source_path)
        return false
    }

    if reflect.num_samplers > engine.SHADER_MAX_SAMPLERS {
        log.errorf("[Pipeline] %s declares sampler binding %d — max is %d",
            source_path, reflect.num_samplers - 1, engine.SHADER_MAX_SAMPLERS - 1)
        return false
    }

    header := engine.Shader_Artifact_Header{
        spv_len             = u32(len(spv)),
        msl_len             = u32(len(msl)),
        num_samplers        = reflect.num_samplers,
        num_uniform_buffers = reflect.num_uniform_buffers,
        block_size          = reflect.block_size,
        property_count      = u32(len(reflect.properties)),
        texture_count       = u32(len(reflect.textures)),
        flags               = reflect.writes_albedo ? engine.SHADER_ARTIFACT_FLAG_WRITES_ALBEDO : 0,
    }
    copy(header.magic[:], engine.SHADER_ARTIFACT_MAGIC)

    blob := make([dynamic]u8, 0, size_of(header) + len(spv) + len(msl) + 256, context.temp_allocator)
    header_bytes := (^[size_of(engine.Shader_Artifact_Header)]u8)(&header)
    append(&blob, ..header_bytes[:])
    append(&blob, ..spv)
    append(&blob, ..msl)
    for prop in reflect.properties {
        _blob_append_u32(&blob, prop.offset)
        _blob_append_u32(&blob, prop.size)
        _blob_append_u32(&blob, u32(len(prop.name)))
        append(&blob, ..transmute([]u8)prop.name)
    }
    for tex in reflect.textures {
        _blob_append_u32(&blob, tex.binding)
        _blob_append_u32(&blob, u32(len(tex.name)))
        append(&blob, ..transmute([]u8)tex.name)
    }

    if !engine.os_write_file_atomic(artifact_path, blob[:]) {
        log.errorf("[Pipeline] Failed to write shader artifact: %s", artifact_path)
        return false
    }

    fmt.printf("[Pipeline] Imported shader: %s -> %s (%d samplers, %d ubos, %d properties)\n",
        source_path, artifact_path, header.num_samplers, header.num_uniform_buffers, header.property_count)
    return true
}

_blob_append_u32 :: proc(blob: ^[dynamic]u8, v: u32) {
    v := v
    bytes := (^[4]u8)(&v)
    append(blob, ..bytes[:])
}

_resolve_shader_include_dir :: proc(alloc := context.temp_allocator) -> string {
    if hd := engine.engine_haati_dir(context.temp_allocator); hd != "" {
        inc, jerr := filepath.join({hd, "engine", "gfx", "shaders"}, alloc)
        if jerr == nil && os.is_dir(inc) do return inc
    }
    cwd, err := os.get_working_directory(context.temp_allocator)
    if err == nil {
        if root, ok := engine.project_root_find(cwd, context.temp_allocator); ok {
            inc, jerr := filepath.join({root, "engine", "gfx", "shaders"}, alloc)
            if jerr == nil && os.is_dir(inc) do return inc
        }
    }
    if os.is_dir("engine/gfx/shaders") do return strings.clone("engine/gfx/shaders", alloc)
    return strings.clone("haati/engine/gfx/shaders", alloc)
}

@(private = "file")
_shader_tool_seq: u64 = 0

// Runs a toolchain command silently via bg_process_start_to_file (isolated
// handle whitelist & CREATE_NO_WINDOW on Windows); compile errors land in the
// editor console with the tool's output.
_run_tool :: proc(command: []string, source_path: string) -> bool {
    if len(command) == 0 do return false
    tmp_dir, derr := os.temp_dir(context.temp_allocator)
    if derr != nil do tmp_dir = "."
    seq := sync.atomic_add(&_shader_tool_seq, 1)
    fname := fmt.tprintf("mh_shader_%d_%d.log", os.get_pid(), seq)
    tmp_log, jerr := filepath.join({tmp_dir, fname}, context.temp_allocator)
    if jerr != nil do tmp_log = fname
    defer os.remove(tmp_log)

    bp, started := engine.bg_process_start_to_file("", command, nil, tmp_log)
    if !started {
        when ODIN_OS == .Windows {
            log.errorf("[Pipeline] Could not run %s — install Vulkan SDK or shaderc & spirv-cross", command[0])
        } else {
            log.errorf("[Pipeline] Could not run %s — shader authoring needs `brew install shaderc spirv-cross`", command[0])
        }
        return false
    }
    exited, exit_code := engine.bg_process_wait(&bp, 30000)
    if !exited {
        engine.bg_process_kill(&bp)
    }
    out_bytes, rerr := os.read_entire_file(tmp_log, context.temp_allocator)
    err_text := rerr == nil ? string(out_bytes) : ""
    if !exited || exit_code != 0 {
        log.errorf("[Pipeline] %s failed for %s (exited=%v code=%d):\n%s", command[0], source_path, exited, exit_code, err_text)
        return false
    }
    return true
}

Shader_Reflect_Info :: _Shader_Reflect

shader_parse_reflect_json :: proc(data: []u8) -> (Shader_Reflect_Info, bool) {
    return _shader_reflect(data)
}

_Shader_Reflect :: struct {
    num_samplers:        u32,
    num_uniform_buffers: u32,
    block_size:          u32,
    writes_albedo:       bool,
    properties:          [dynamic]engine.Shader_Property, // temp-allocated names
    textures:            [dynamic]engine.Shader_Texture,  // temp-allocated names
}

// From spirv-cross --reflect JSON: sampled images under "textures", uniform
// blocks under "ubos" (num = max binding + 1 — a shader may declare the
// material block without the light block), material property members from
// the "types" entry of the binding-1 block.
_shader_reflect :: proc(data: []u8) -> (result: _Shader_Reflect, ok: bool) {
    value, err := json.parse(data, allocator = context.temp_allocator)
    if err != nil do return
    root, is_obj := value.(json.Object)
    if !is_obj do return

    if outputs, has := root["outputs"].(json.Array); has {
        for entry in outputs {
            out_obj, o_ok := entry.(json.Object)
            if !o_ok do continue
            if loc, l_ok := out_obj["location"].(json.Float); l_ok && u32(loc) == 1 {
                result.writes_albedo = true
                break
            }
        }
    }

    result.textures = make([dynamic]engine.Shader_Texture, context.temp_allocator)
    if textures, has := root["textures"].(json.Array); has {
        for entry in textures {
            tex, entry_ok := entry.(json.Object)
            if !entry_ok do continue
            name, n_ok := tex["name"].(json.String)
            if !n_ok do continue
            binding := u32(0)
            if b, b_ok := tex["binding"].(json.Float); b_ok do binding = u32(b)
            result.num_samplers = max(result.num_samplers, binding + 1)
            if binding == engine.SHADER_SHADOW_SAMPLER_BINDING ||
               binding == engine.SHADER_PROBE_SAMPLER_BINDING ||
               binding == engine.SHADER_DDGI_IRRADIANCE_BINDING ||
               binding == engine.SHADER_DDGI_DEPTH_BINDING ||
               binding == engine.SHADER_WORLD_SDF_NEAR_BINDING ||
               binding == engine.SHADER_WORLD_SDF_FAR_BINDING {
                continue
            }
            append(&result.textures, engine.Shader_Texture{name = name, binding = binding})
        }
    }

    result.properties = make([dynamic]engine.Shader_Property, context.temp_allocator)
    if ubos, has := root["ubos"].(json.Array); has {
        for entry in ubos {
            ubo, entry_ok := entry.(json.Object)
            if !entry_ok do continue
            binding := u32(0)
            if b, b_ok := ubo["binding"].(json.Float); b_ok do binding = u32(b)
            result.num_uniform_buffers = max(result.num_uniform_buffers, binding + 1)

            if binding != engine.SHADER_MATERIAL_UBO_BINDING do continue
            if size, s_ok := ubo["block_size"].(json.Float); s_ok do result.block_size = u32(size)

            type_id, t_ok := ubo["type"].(json.String)
            if !t_ok do continue
            types, types_ok := root["types"].(json.Object)
            if !types_ok do continue
            type_obj, to_ok := types[type_id].(json.Object)
            if !to_ok do continue
            members, m_ok := type_obj["members"].(json.Array)
            if !m_ok do continue
            for member in members {
                mo, mo_ok := member.(json.Object)
                if !mo_ok do continue
                name, n_ok := mo["name"].(json.String)
                mtype, mt_ok := mo["type"].(json.String)
                if !n_ok || !mt_ok do continue
                offset := u32(0)
                if o, o_ok := mo["offset"].(json.Float); o_ok do offset = u32(o)
                size: u32
                switch mtype {
                case "float": size = 4
                case "vec2":  size = 8
                case "vec3":  size = 12
                case "vec4":  size = 16
                case:
                    continue // matrices/ints/arrays: unsupported property types, skipped
                }
                append(&result.properties, engine.Shader_Property{name = name, offset = offset, size = size})
            }
        }
    }
    return result, true
}
