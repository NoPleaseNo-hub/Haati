// GPU Compute Gerstner + Interactive Ripple Water Surface Pipeline (`water_compute.odin`).
// Mirrors `deform_compute.odin`: reads an immutable flat subdivided grid VBO (`rest_vbuf`)
// and evaluates 4 directional Gerstner waves + up to 4 circular expanding ripples directly into
// the rendered `Mesh.vbuf` on the GPU (`< 0.03 ms` per surface, zero CPU per-frame vertex loops).
package gfx

import "base:runtime"
import sdl "vendor:sdl3"

when ODIN_OS == .Darwin {
	@(private) _WATER_WAVE_COMP_SPV : []u8 = nil
	@(private) _WATER_WAVE_COMP_MSL := #load("shaders/compiled/water_wave.comp.msl")
} else {
	@(private) _WATER_WAVE_COMP_SPV := #load("shaders/compiled/water_wave.comp.spv")
	@(private) _WATER_WAVE_COMP_MSL : []u8 = nil
}

@(private) _WATER_WAVE_THREADS :: 64
WATER_MAX_RIPPLES :: 4

// 96 bytes matching `WaterWaveUBO` in `water_wave.comp.glsl`
Water_Wave_Params_GPU :: struct #packed {
	time_amp_freq_chop: [4]f32, // x = time_sec, y = amplitude, z = frequency, w = choppiness
	flow_dir_speed_cnt: [4]f32, // xy = flow_dir, z = flow_speed, w = float(vertex_count)
	ripples:            [WATER_MAX_RIPPLES][4]f32, // xy = local xz, z = age (<0 inactive), w = strength
}
#assert(size_of(Water_Wave_Params_GPU) == 96)

// 64 bytes matching `WaterMaterialUBO` in `water.frag.glsl`
Water_Material_UBO :: struct #packed {
	shallow_col: [4]f32, // rgb = linear shallow color, w = base alpha (clarity)
	deep_col:    [4]f32, // rgb = linear deep color, w = foam_strength
	wave_params: [4]f32, // x = ripple_scale, y = ripple_speed, z = foam_width, w = roughness
	flow_params: [4]f32, // xy = flow_dir, z = caustic_strength, w = depth_scale
}
#assert(size_of(Water_Material_UBO) == 64)

Water_Wave_Mesh_GPU :: struct {
	using mesh:   Mesh,
	rest_vbuf:    ^sdl.GPUBuffer,
	vertex_count: u32,
	subdiv_x:     i32,
	subdiv_z:     i32,
	size_x:       f32,
	size_z:       f32,
}

@(private)
_Pending_Water_Dispatch :: struct {
	wm:     ^Water_Wave_Mesh_GPU,
	params: Water_Wave_Params_GPU,
}

@(private)
_pending_water_dispatches: [dynamic]_Pending_Water_Dispatch

@(private)
_water_compute_ensure_init :: proc() -> bool {
	if _gfx.water_wave_pipeline != nil do return true
	if _gfx.device == nil do return false
	_gfx.water_wave_pipeline = _create_compute_pipeline(
		_WATER_WAVE_COMP_SPV, _WATER_WAVE_COMP_MSL,
		num_ro_buffers = 1, num_rw_buffers = 1, num_uniform_buffers = 1, threadcount_x = _WATER_WAVE_THREADS,
	)
	return _gfx.water_wave_pipeline != nil
}

@(private)
_water_compute_shutdown :: proc() {
	if _gfx.water_wave_pipeline != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _gfx.water_wave_pipeline)
	_gfx.water_wave_pipeline = nil
	delete(_pending_water_dispatches)
	_pending_water_dispatches = nil
}

// Creates a GPU compute-animated water grid (`size_x x size_z` centered at local origin, `subdiv_x x subdiv_z` quads).
water_wave_mesh_create :: proc(size_x, size_z: f32, subdiv_x, subdiv_z: i32) -> Water_Wave_Mesh_GPU {
	if _gfx.device == nil do return {}
	sx := max(size_x, 0.2)
	sz := max(size_z, 0.2)
	nx := clamp(subdiv_x, 2, 128)
	nz := clamp(subdiv_z, 2, 128)
	vx := int(nx) + 1
	vz := int(nz) + 1
	vert_cnt := vx * vz
	idx_cnt  := int(nx) * int(nz) * 6

	verts := make([]Vertex, vert_cnt, context.temp_allocator)
	indices := make([]u32, idx_cnt, context.temp_allocator)
	hx := sx * 0.5
	hz := sz * 0.5
	vi := 0
	for iz in 0 ..< vz {
		fz := f32(iz) / f32(nz)
		pz := -hz + fz * sz
		for ix in 0 ..< vx {
			fx := f32(ix) / f32(nx)
			px := -hx + fx * sx
			verts[vi] = Vertex{
				position = {px, 0, pz},
				normal   = {0, 1, 0},
				uv       = {fx, fz},
				color    = {255, 255, 255, 0}, // A=0 initial crest foam
			}
			vi += 1
		}
	}
	ii := 0
	for iz in 0 ..< int(nz) {
		for ix in 0 ..< int(nx) {
			i00 := u32(iz * vx + ix)
			i10 := i00 + 1
			i01 := u32((iz + 1) * vx + ix)
			i11 := i01 + 1
			indices[ii + 0] = i00
			indices[ii + 1] = i01
			indices[ii + 2] = i10
			indices[ii + 3] = i10
			indices[ii + 4] = i01
			indices[ii + 5] = i11
			ii += 6
		}
	}

	vsize := u32(vert_cnt * size_of(Vertex))
	isize := u32(idx_cnt * size_of(u32))

	rest_vbuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = vsize})
	vbuf      := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX, .COMPUTE_STORAGE_WRITE}, size = vsize})
	ibuf      := sdl.CreateGPUBuffer(_gfx.device, {usage = {.INDEX}, size = isize})
	if rest_vbuf == nil || vbuf == nil || ibuf == nil {
		if rest_vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, rest_vbuf)
		if vbuf != nil      do sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		if ibuf != nil      do sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		return {}
	}

	queued := false
	if _gfx.cmd != nil && (int(len(_gfx.upload_staging_cpu)) + int(vsize) * 2 + int(isize) + 64) <= _UPLOAD_RING_BYTES {
		saved_cpu_len  := len(_gfx.upload_staging_cpu)
		saved_pend_len := len(_gfx.pending_mesh_uploads)
		if _queue_buffer_upload(rest_vbuf, raw_data(verts), vsize) &&
		   _queue_buffer_upload(vbuf, raw_data(verts), vsize) &&
		   _queue_buffer_upload(ibuf, raw_data(indices), isize) {
			queued = true
		} else {
			resize(&_gfx.upload_staging_cpu, saved_cpu_len)
			resize(&_gfx.pending_mesh_uploads, saved_pend_len)
		}
	}

	if !queued {
		init_tb := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = vsize + isize})
		if init_tb == nil {
			sdl.ReleaseGPUBuffer(_gfx.device, rest_vbuf)
			sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			return {}
		}
		defer sdl.ReleaseGPUTransferBuffer(_gfx.device, init_tb)
		mapped := sdl.MapGPUTransferBuffer(_gfx.device, init_tb, false)
		upload_ok := false
		if mapped != nil {
			runtime.mem_copy_non_overlapping(mapped, raw_data(verts), int(vsize))
			runtime.mem_copy_non_overlapping(rawptr(uintptr(mapped) + uintptr(vsize)), raw_data(indices), int(isize))
			sdl.UnmapGPUTransferBuffer(_gfx.device, init_tb)
			cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
			if cmd != nil {
				cp := sdl.BeginGPUCopyPass(cmd)
				if cp != nil {
					sdl.UploadToGPUBuffer(cp, {transfer_buffer = init_tb}, {buffer = rest_vbuf, size = vsize}, false)
					sdl.UploadToGPUBuffer(cp, {transfer_buffer = init_tb}, {buffer = vbuf, size = vsize}, false)
					sdl.UploadToGPUBuffer(cp, {transfer_buffer = init_tb, offset = vsize}, {buffer = ibuf, size = isize}, false)
					sdl.EndGPUCopyPass(cp)
					upload_ok = sdl.SubmitGPUCommandBuffer(cmd)
				} else {
					_ = sdl.CancelGPUCommandBuffer(cmd)
				}
			}
		}
		if !upload_ok {
			sdl.ReleaseGPUBuffer(_gfx.device, rest_vbuf)
			sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
			sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
			return {}
		}
	}

	return Water_Wave_Mesh_GPU{
		mesh         = Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(idx_cnt)},
		rest_vbuf    = rest_vbuf,
		vertex_count = u32(vert_cnt),
		subdiv_x     = nx,
		subdiv_z     = nz,
		size_x       = sx,
		size_z       = sz,
	}
}

water_wave_mesh_dispatch :: proc(wm: ^Water_Wave_Mesh_GPU, params: Water_Wave_Params_GPU) {
	if _gfx.device == nil || wm == nil || wm.vbuf == nil || wm.rest_vbuf == nil || wm.vertex_count == 0 || !_water_compute_ensure_init() {
		return
	}
	p := params
	p.flow_dir_speed_cnt.w = f32(wm.vertex_count)

	if _gfx.cmd != nil {
		prev_a := context.allocator
		context.allocator = runtime.default_allocator()
		for i := len(_pending_water_dispatches) - 1; i >= 0; i -= 1 {
			if _pending_water_dispatches[i].wm == wm {
				ordered_remove(&_pending_water_dispatches, i)
			}
		}
		append(&_pending_water_dispatches, _Pending_Water_Dispatch{wm = wm, params = p})
		context.allocator = prev_a
		return
	}

	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return
	out_b := sdl.GPUStorageBufferReadWriteBinding{buffer = wm.vbuf, cycle = false}
	if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &out_b, 1); cp != nil {
		sdl.BindGPUComputePipeline(cp, _gfx.water_wave_pipeline)
		ro := [1]^sdl.GPUBuffer{wm.rest_vbuf}
		sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 1)
		sdl.PushGPUComputeUniformData(cmd, 0, &p, size_of(Water_Wave_Params_GPU))
		groups := (wm.vertex_count + _WATER_WAVE_THREADS - 1) / _WATER_WAVE_THREADS
		sdl.DispatchGPUCompute(cp, groups, 1, 1)
		sdl.EndGPUComputePass(cp)
	}
	_ = sdl.SubmitGPUCommandBuffer(cmd)
}

@(private)
_clear_pending_water_waves :: proc() {
	clear(&_pending_water_dispatches)
}

@(private)
_flush_pending_water_waves :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if cmd == nil || _gfx.device == nil || len(_pending_water_dispatches) == 0 do return
	defer clear(&_pending_water_dispatches)
	if !_water_compute_ensure_init() do return
	for &item in _pending_water_dispatches {
		wm := item.wm
		if wm == nil || wm.vbuf == nil || wm.rest_vbuf == nil || wm.vertex_count == 0 do continue
		out_b := sdl.GPUStorageBufferReadWriteBinding{buffer = wm.vbuf, cycle = false}
		if cp := sdl.BeginGPUComputePass(cmd, nil, 0, &out_b, 1); cp != nil {
			sdl.BindGPUComputePipeline(cp, _gfx.water_wave_pipeline)
			ro := [1]^sdl.GPUBuffer{wm.rest_vbuf}
			sdl.BindGPUComputeStorageBuffers(cp, 0, &ro[0], 1)
			sdl.PushGPUComputeUniformData(cmd, 0, &item.params, size_of(Water_Wave_Params_GPU))
			groups := (wm.vertex_count + _WATER_WAVE_THREADS - 1) / _WATER_WAVE_THREADS
			sdl.DispatchGPUCompute(cp, groups, 1, 1)
			sdl.EndGPUComputePass(cp)
		}
	}
}

water_wave_mesh_destroy :: proc(wm: ^Water_Wave_Mesh_GPU) {
	if wm == nil do return
	for i := len(_pending_water_dispatches) - 1; i >= 0; i -= 1 {
		if _pending_water_dispatches[i].wm == wm {
			ordered_remove(&_pending_water_dispatches, i)
		}
	}
	if _gfx.device != nil {
		if wm.rest_vbuf != nil do _defer_release_gpu_buffer(wm.rest_vbuf)
		if wm.vbuf != nil      do _defer_release_gpu_buffer(wm.vbuf)
		if wm.ibuf != nil      do _defer_release_gpu_buffer(wm.ibuf)
	}
	wm^ = {}
}
