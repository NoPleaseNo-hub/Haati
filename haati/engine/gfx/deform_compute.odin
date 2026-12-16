// GPU Soft Deformer & Nonlinear Beam Bender Compute Pipeline.
// Reads an immutable rest vertex buffer + up to 16 `Deform_Stamp_GPU` structs
// and writes deformed positions, finite-difference tangent normals, and strain
// vertex colors directly into a cycling vertex buffer on the GPU (`< 0.05 ms`).
package gfx

import "base:runtime"
import sdl "vendor:sdl3"

when ODIN_OS == .Darwin {
	@(private) _DEFORM_COMP_SPV : []u8 = nil
	@(private) _DEFORM_COMP_MSL := #load("shaders/compiled/deform.comp.msl")
} else {
	@(private) _DEFORM_COMP_SPV := #load("shaders/compiled/deform.comp.spv")
	@(private) _DEFORM_COMP_MSL : []u8 = nil
}

@(private) _DEFORM_THREADS :: 64
DEFORM_MAX_STAMPS :: 32

Deform_Stamp_GPU :: struct #packed {
	pos_radius:     [4]f32, // xyz = local_pos, w = radius
	normal_depth:   [4]f32, // xyz = local_normal, w = total_depth
	bend_axis_mode: [4]f32, // xyz = bend_axis, w = f32(mode)
	age_pad:        [4]f32, // x = age
}

#assert(size_of(Deform_Stamp_GPU) == 64)

@(private)
_Deform_Params :: struct {
	vertex_count: u32,
	stamp_count:  u32,
	flags:        u32,
	_pad:         u32,
}

Deform_Mesh_GPU :: struct {
	using mesh:   Mesh,
	rest_vbuf:    ^sdl.GPUBuffer,
	stamps_buf:   ^sdl.GPUBuffer,
	transfer:     ^sdl.GPUTransferBuffer,
	vertex_count: u32,
}

@(private)
_Pending_Deform_Dispatch :: struct {
	dm:          ^Deform_Mesh_GPU,
	stamp_count: u32,
	flags:       u32,
}

@(private)
_pending_deform_dispatches: [dynamic]_Pending_Deform_Dispatch

@(private)
_deform_ensure_init :: proc() -> bool {
	if _gfx.deform_pipeline != nil do return true
	if _gfx.device == nil do return false
	return _deform_init()
}

@(private)
_deform_init :: proc() -> bool {
	_gfx.deform_pipeline = _create_compute_pipeline(
		_DEFORM_COMP_SPV, _DEFORM_COMP_MSL,
		num_ro_buffers = 2, num_rw_buffers = 1, num_uniform_buffers = 1, threadcount_x = _DEFORM_THREADS,
	)
	return _gfx.deform_pipeline != nil
}

@(private)
_deform_shutdown :: proc() {
	if _gfx.deform_pipeline != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _gfx.deform_pipeline)
	_gfx.deform_pipeline = nil
	delete(_pending_deform_dispatches)
	_pending_deform_dispatches = nil
}

deform_mesh_create :: proc(rest_vertices: []Vertex, indices: []u32) -> Deform_Mesh_GPU {
	if _gfx.device == nil || len(rest_vertices) == 0 || len(indices) == 0 do return {}
	vsize := u32(len(rest_vertices) * size_of(Vertex))
	isize := u32(len(indices) * size_of(u32))
	ssize := u32(DEFORM_MAX_STAMPS * size_of(Deform_Stamp_GPU))

	rest_vbuf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = vsize})
	vbuf      := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX, .COMPUTE_STORAGE_WRITE}, size = vsize})
	ibuf      := sdl.CreateGPUBuffer(_gfx.device, {usage = {.INDEX}, size = isize})
	stamps_b  := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = ssize})
	transfer  := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = ssize})

	if rest_vbuf == nil || vbuf == nil || ibuf == nil || stamps_b == nil || transfer == nil {
		if rest_vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, rest_vbuf)
		if vbuf != nil      do sdl.ReleaseGPUBuffer(_gfx.device, vbuf)
		if ibuf != nil      do sdl.ReleaseGPUBuffer(_gfx.device, ibuf)
		if stamps_b != nil  do sdl.ReleaseGPUBuffer(_gfx.device, stamps_b)
		if transfer != nil  do sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}

	queued := false
	if _gfx.cmd != nil && (int(len(_gfx.upload_staging_cpu)) + int(vsize) * 2 + int(isize) + 64) <= _UPLOAD_RING_BYTES {
		saved_cpu_len  := len(_gfx.upload_staging_cpu)
		saved_pend_len := len(_gfx.pending_mesh_uploads)
		if _queue_buffer_upload(rest_vbuf, raw_data(rest_vertices), vsize) &&
		   _queue_buffer_upload(vbuf, raw_data(rest_vertices), vsize) &&
		   _queue_buffer_upload(ibuf, raw_data(indices), isize) {
			queued = true
		} else {
			// Roll back partial staging entries so fallback release never leaves dangling GPUBuffers in queue.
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
			sdl.ReleaseGPUBuffer(_gfx.device, stamps_b)
			sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return {}
		}
		defer sdl.ReleaseGPUTransferBuffer(_gfx.device, init_tb)

		mapped := sdl.MapGPUTransferBuffer(_gfx.device, init_tb, false)
		upload_ok := false
		if mapped != nil {
			runtime.mem_copy_non_overlapping(mapped, raw_data(rest_vertices), int(vsize))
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
			sdl.ReleaseGPUBuffer(_gfx.device, stamps_b)
			sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
			return {}
		}
	}

	return Deform_Mesh_GPU{
		mesh         = Mesh{vbuf = vbuf, ibuf = ibuf, index_count = u32(len(indices))},
		rest_vbuf    = rest_vbuf,
		stamps_buf   = stamps_b,
		transfer     = transfer,
		vertex_count = u32(len(rest_vertices)),
	}
}

deform_mesh_dispatch :: proc(dm: ^Deform_Mesh_GPU, stamps: []Deform_Stamp_GPU, heatmap: bool) {
	if _gfx.device == nil || dm == nil || dm.vbuf == nil || dm.rest_vbuf == nil || dm.transfer == nil || !_deform_ensure_init() {
		return
	}
	cnt := min(u32(len(stamps)), u32(DEFORM_MAX_STAMPS))
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, dm.transfer, true)
	if mapped == nil do return
	if cnt > 0 {
		runtime.mem_copy_non_overlapping(mapped, raw_data(stamps), int(cnt) * size_of(Deform_Stamp_GPU))
	}
	sdl.UnmapGPUTransferBuffer(_gfx.device, dm.transfer)

	flags := u32(1) if heatmap else u32(0)
	if _gfx.cmd != nil {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		for i := len(_pending_deform_dispatches) - 1; i >= 0; i -= 1 {
			if _pending_deform_dispatches[i].dm == dm {
				ordered_remove(&_pending_deform_dispatches, i)
			}
		}
		append(&_pending_deform_dispatches, _Pending_Deform_Dispatch{
			dm          = dm,
			stamp_count = cnt,
			flags       = flags,
		})
		context.allocator = prev_alloc
		return
	}

	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return
	if cnt > 0 {
		if cp := sdl.BeginGPUCopyPass(cmd); cp != nil {
			sdl.UploadToGPUBuffer(cp, {transfer_buffer = dm.transfer}, {buffer = dm.stamps_buf, size = cnt * size_of(Deform_Stamp_GPU)}, true)
			sdl.EndGPUCopyPass(cp)
		}
	}
	out := sdl.GPUStorageBufferReadWriteBinding{buffer = dm.vbuf, cycle = true}
	if pass := sdl.BeginGPUComputePass(cmd, nil, 0, &out, 1); pass != nil {
		sdl.BindGPUComputePipeline(pass, _gfx.deform_pipeline)
		inputs := [2]^sdl.GPUBuffer{dm.rest_vbuf, dm.stamps_buf}
		sdl.BindGPUComputeStorageBuffers(pass, 0, raw_data(inputs[:]), 2)
		params := _Deform_Params{vertex_count = dm.vertex_count, stamp_count = cnt, flags = flags}
		sdl.PushGPUComputeUniformData(cmd, 0, &params, size_of(params))
		sdl.DispatchGPUCompute(pass, (dm.vertex_count + _DEFORM_THREADS - 1) / _DEFORM_THREADS, 1, 1)
		sdl.EndGPUComputePass(pass)
	}
	_ = sdl.SubmitGPUCommandBuffer(cmd)
}

@(private)
_flush_pending_deform :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if _gfx.device == nil || cmd == nil || len(_pending_deform_dispatches) == 0 || !_deform_ensure_init() {
		clear(&_pending_deform_dispatches)
		return
	}
	copy_open := false
	copy_pass: ^sdl.GPUCopyPass
	for &d in _pending_deform_dispatches {
		if d.dm == nil || d.dm.stamps_buf == nil || d.dm.transfer == nil || d.stamp_count == 0 do continue
		if !copy_open {
			copy_pass = sdl.BeginGPUCopyPass(cmd)
			copy_open = copy_pass != nil
		}
		if copy_pass != nil {
			sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = d.dm.transfer}, {buffer = d.dm.stamps_buf, size = d.stamp_count * size_of(Deform_Stamp_GPU)}, true)
		}
	}
	if copy_pass != nil {
		sdl.EndGPUCopyPass(copy_pass)
	}

	for &d in _pending_deform_dispatches {
		if d.dm == nil || d.dm.vbuf == nil || d.dm.rest_vbuf == nil || d.dm.stamps_buf == nil do continue
		out := sdl.GPUStorageBufferReadWriteBinding{buffer = d.dm.vbuf, cycle = true}
		pass := sdl.BeginGPUComputePass(cmd, nil, 0, &out, 1)
		if pass == nil do continue
		sdl.BindGPUComputePipeline(pass, _gfx.deform_pipeline)
		inputs := [2]^sdl.GPUBuffer{d.dm.rest_vbuf, d.dm.stamps_buf}
		sdl.BindGPUComputeStorageBuffers(pass, 0, raw_data(inputs[:]), 2)
		params := _Deform_Params{vertex_count = d.dm.vertex_count, stamp_count = d.stamp_count, flags = d.flags}
		sdl.PushGPUComputeUniformData(cmd, 0, &params, size_of(params))
		sdl.DispatchGPUCompute(pass, (d.dm.vertex_count + _DEFORM_THREADS - 1) / _DEFORM_THREADS, 1, 1)
		sdl.EndGPUComputePass(pass)
	}
	clear(&_pending_deform_dispatches)
}

deform_mesh_destroy :: proc(dm: ^Deform_Mesh_GPU) {
	if dm == nil do return
	for i := len(_pending_deform_dispatches) - 1; i >= 0; i -= 1 {
		if _pending_deform_dispatches[i].dm == dm {
			ordered_remove(&_pending_deform_dispatches, i)
		}
	}
	if _gfx.device != nil {
		if dm.vbuf != nil       do _defer_release_gpu_buffer(dm.vbuf)
		if dm.ibuf != nil       do _defer_release_gpu_buffer(dm.ibuf)
		if dm.rest_vbuf != nil  do _defer_release_gpu_buffer(dm.rest_vbuf)
		if dm.stamps_buf != nil do _defer_release_gpu_buffer(dm.stamps_buf)
		if dm.transfer != nil   do sdl.ReleaseGPUTransferBuffer(_gfx.device, dm.transfer)
	}
	dm^ = {}
}
