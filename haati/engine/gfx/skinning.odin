// GPU skinning. A compute pass reads a mesh's bind-pose vertices and skin data
// through a joint matrix palette and writes posed vertices into an ordinary
// vertex buffer, which the mesh pipeline then draws like any other mesh: no
// vertex format change and no shader variant in the graphics pipelines.
//
// Two objects, split by what is shared:
// - Skin_Source is the bind pose and the per-vertex joints and weights. It is
//   uploaded once per mesh and read by every renderer of that mesh.
// - Skinned_Mesh is one renderer's posed vertex buffer. Its index buffer is
//   BORROWED from the static mesh, since the indices never change, and joint
//   palettes are batched into one global GPU staging + SSBO upload per flush.
//
// Both storage buffers are raw words (see shaders/skin.comp.glsl): a vertex is
// 9 words, a skin vertex 6, the palette is a mat4 array.
package gfx

import "base:runtime"
import sdl "vendor:sdl3"

// Per-vertex skin data, parallel to the vertices. u16 joints: Blender writes
// joint indices as UNSIGNED_BYTE and other exporters as UNSIGNED_SHORT, the
// importer widens both. The layout is what the compute shader decodes.
Skin_Vertex :: struct #packed {
	joints:  [4]u16,
	weights: [4]f32,
}

#assert(size_of(Vertex) == 36)
#assert(size_of(Skin_Vertex) == 24)

when ODIN_OS == .Darwin {
	@(private) _SKIN_COMP_SPV : []u8 = nil
	@(private) _SKIN_COMP_MSL := #load("shaders/compiled/skin.comp.msl")
} else {
	@(private) _SKIN_COMP_SPV := #load("shaders/compiled/skin.comp.spv")
	@(private) _SKIN_COMP_MSL : []u8 = nil
}

@(private) _SKIN_THREADS :: 64 // local_size_x in the shader

// The shader's uniform block. 16 bytes so the push is aligned on every backend.
@(private)
_Skin_Params :: struct {
	vertex_count:      u32,
	joint_count:       u32,
	palette_offset:    u32,
	out_vertex_offset: u32,
}

#assert(size_of(_Skin_Params) == 16)

// The bind pose on the GPU, shared by every renderer of one mesh.
Skin_Source :: struct {
	bind, skin:   ^sdl.GPUBuffer,
	vertex_count: u32,
}

// One renderer's slice inside the shared per-frame posed vertex SSBO pool.
// `mesh.ibuf` is borrowed from the static mesh; `mesh.vbuf` points into `_skin_batch.posed_vbuf`.
Skinned_Mesh :: struct {
	using mesh:          Mesh,
	vertex_count:        u32,
	joint_count:         u32,
	queued_frame:        u64,
	queued_dispatch_idx: i32,
}

@(private)
_Pending_Skin_Dispatch :: struct {
	m:                 ^Skinned_Mesh,
	src:               Skin_Source,
	joint_count:       u32,
	palette_offset:    u32,
	out_vertex_offset: u32,
}

@(private)
_Skin_Batch_State :: struct {
	palette_ssbo:       ^sdl.GPUBuffer,
	palette_transfer:   ^sdl.GPUTransferBuffer,
	palette_cap:        u32, // in matrix[4,4]f32 entries
	posed_vbuf:         ^sdl.GPUBuffer,
	posed_vbuf_cap:     u32, // in Vertex entries
	next_vertex_offset: u32,
	frame_id:           u64,
	cycled_this_frame:  bool,
	cpu_palettes:       [dynamic]matrix[4, 4]f32,
	dispatches:         [dynamic]_Pending_Skin_Dispatch,
}

@(private)
_skin_batch: _Skin_Batch_State

@(private)
_skinning_ensure_init :: proc() -> bool {
	if _gfx.skin_pipeline != nil do return true
	if _gfx.device == nil do return false
	return _skinning_init()
}

@(private)
_skinning_init :: proc() -> bool {
	_gfx.skin_pipeline = _create_compute_pipeline(
		_SKIN_COMP_SPV, _SKIN_COMP_MSL,
		num_ro_buffers = 3, num_rw_buffers = 1, num_uniform_buffers = 1, threadcount_x = _SKIN_THREADS,
	)
	return _gfx.skin_pipeline != nil
}

@(private)
_clear_pending_skinning_dispatches :: proc() {
	for &d in _skin_batch.dispatches {
		if d.m != nil do d.m.queued_dispatch_idx = -1
	}
	clear(&_skin_batch.dispatches)
	clear(&_skin_batch.cpu_palettes)
}

@(private)
_clear_pending_skinning :: proc() {
	_clear_pending_skinning_dispatches()
	_skin_batch.next_vertex_offset = 0
	_skin_batch.cycled_this_frame = false
}

@(private)
_skin_ensure_posed_vbuf :: proc(needed_verts: u32) -> bool {
	if _gfx.device == nil || needed_verts == 0 do return false
	if needed_verts <= _skin_batch.posed_vbuf_cap && _skin_batch.posed_vbuf != nil {
		return true
	}
	new_cap := max(_skin_batch.posed_vbuf_cap, 262144)
	for new_cap < needed_verts do new_cap *= 2
	byte_size := new_cap * size_of(Vertex)
	if byte_size == 0 do return false

	new_buf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.VERTEX, .COMPUTE_STORAGE_WRITE}, size = byte_size})
	if new_buf == nil do return false

	old_buf := _skin_batch.posed_vbuf
	_skin_batch.posed_vbuf = new_buf
	_skin_batch.posed_vbuf_cap = new_cap

	// Preserve vertices already skinned in earlier passes of this frame, and repoint queued draws.
	if old_buf != nil {
		if _gfx.cmd != nil && _skin_batch.cycled_this_frame && _skin_batch.next_vertex_offset > 0 {
			copy_bytes := _skin_batch.next_vertex_offset * size_of(Vertex)
			if copy_pass := sdl.BeginGPUCopyPass(_gfx.cmd); copy_pass != nil {
				sdl.CopyGPUBufferToBuffer(
					copy_pass,
					{buffer = old_buf, offset = 0},
					{buffer = new_buf, offset = 0},
					copy_bytes,
					false,
				)
				sdl.EndGPUCopyPass(copy_pass)
			}
		} else {
			_skin_batch.cycled_this_frame = false
		}
		for &d in _skin_batch.dispatches {
			if d.m != nil && d.m.vbuf == old_buf do d.m.vbuf = new_buf
		}
		for &dr in _pass.draws {
			if dr.flags.is_mesh && dr.mesh.vbuf == old_buf do dr.mesh.vbuf = new_buf
		}
		for &sc in _pass.shadow_casters {
			if sc.vbuf == old_buf do sc.vbuf = new_buf
		}
		_defer_release_gpu_buffer(old_buf)
	}
	return true
}

@(private)
_skin_ensure_palette_buffers :: proc(needed_mats: u32) -> bool {
	if _gfx.device == nil || needed_mats == 0 do return false
	if needed_mats <= _skin_batch.palette_cap && _skin_batch.palette_ssbo != nil && _skin_batch.palette_transfer != nil {
		return true
	}
	new_cap := max(_skin_batch.palette_cap, 256)
	for new_cap < needed_mats do new_cap *= 2
	byte_size := new_cap * size_of(matrix[4, 4]f32)
	if byte_size == 0 do return false

	if _skin_batch.palette_ssbo != nil do _defer_release_gpu_buffer(_skin_batch.palette_ssbo)
	if _skin_batch.palette_transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer)
	_skin_batch.palette_ssbo = nil
	_skin_batch.palette_transfer = nil
	_skin_batch.palette_cap = 0

	ssbo := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = byte_size})
	xfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = byte_size})
	if ssbo == nil || xfer == nil {
		if ssbo != nil do sdl.ReleaseGPUBuffer(_gfx.device, ssbo)
		if xfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, xfer)
		return false
	}
	_skin_batch.palette_ssbo = ssbo
	_skin_batch.palette_transfer = xfer
	_skin_batch.palette_cap = new_cap
	return true
}

@(private)
_skinning_shutdown :: proc() {
	if _gfx.skin_pipeline != nil do sdl.ReleaseGPUComputePipeline(_gfx.device, _gfx.skin_pipeline)
	_gfx.skin_pipeline = nil
	if _gfx.device != nil {
		if _skin_batch.palette_ssbo != nil do sdl.ReleaseGPUBuffer(_gfx.device, _skin_batch.palette_ssbo)
		if _skin_batch.palette_transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer)
		if _skin_batch.posed_vbuf != nil do sdl.ReleaseGPUBuffer(_gfx.device, _skin_batch.posed_vbuf)
	}
	delete(_skin_batch.cpu_palettes)
	delete(_skin_batch.dispatches)
	_skin_batch = {}
}

// Upload the bind pose and skin data. `skin` is parallel to `vertices`.
skin_source_create :: proc(vertices: []Vertex, skin: []Skin_Vertex) -> Skin_Source {
	if len(vertices) != len(skin) || len(vertices) == 0 do return {}
	vsize := u32(len(vertices) * size_of(Vertex))
	ssize := u32(len(skin) * size_of(Skin_Vertex))
	if _gfx.device == nil || vsize == 0 || ssize == 0 do return {}

	bind := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = vsize})
	skin_buf := sdl.CreateGPUBuffer(_gfx.device, {usage = {.COMPUTE_STORAGE_READ}, size = ssize})
	transfer := sdl.CreateGPUTransferBuffer(_gfx.device, {usage = .UPLOAD, size = vsize + ssize})
	if bind == nil || skin_buf == nil || transfer == nil {
		if bind != nil do sdl.ReleaseGPUBuffer(_gfx.device, bind)
		if skin_buf != nil do sdl.ReleaseGPUBuffer(_gfx.device, skin_buf)
		if transfer != nil do sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)
		return {}
	}
	defer sdl.ReleaseGPUTransferBuffer(_gfx.device, transfer)

	mapped := sdl.MapGPUTransferBuffer(_gfx.device, transfer, false)
	if mapped == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, bind)
		sdl.ReleaseGPUBuffer(_gfx.device, skin_buf)
		return {}
	}
	runtime.mem_copy_non_overlapping(mapped, raw_data(vertices), int(vsize))
	runtime.mem_copy_non_overlapping(rawptr(uintptr(mapped) + uintptr(vsize)), raw_data(skin), int(ssize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, transfer)

	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil {
		sdl.ReleaseGPUBuffer(_gfx.device, bind)
		sdl.ReleaseGPUBuffer(_gfx.device, skin_buf)
		return {}
	}
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		sdl.ReleaseGPUBuffer(_gfx.device, bind)
		sdl.ReleaseGPUBuffer(_gfx.device, skin_buf)
		return {}
	}
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer}, {buffer = bind, size = vsize}, false)
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = transfer, offset = vsize}, {buffer = skin_buf, size = ssize}, false)
	sdl.EndGPUCopyPass(copy_pass)
	_ = sdl.SubmitGPUCommandBuffer(cmd)

	return Skin_Source{bind = bind, skin = skin_buf, vertex_count = u32(len(vertices))}
}

skin_source_destroy :: proc(s: ^Skin_Source) {
	if s == nil do return
	if _gfx.device != nil {
		if s.bind != nil do _defer_release_gpu_buffer(s.bind)
		if s.skin != nil do _defer_release_gpu_buffer(s.skin)
	}
	s^ = {}
}

// A posed vertex buffer for `vertex_count` vertices and capacity for
// `joint_count` palette matrices, drawn with the static mesh's `ibuf`.
skinned_mesh_create :: proc(vertex_count, joint_count: int, ibuf: ^sdl.GPUBuffer, index_count: u32) -> Skinned_Mesh {
	if _gfx.device == nil || vertex_count <= 0 || joint_count <= 0 || ibuf == nil do return {}
	vsize := u32(vertex_count * size_of(Vertex))
	if vsize == 0 do return {}

	if !_skin_ensure_posed_vbuf(u32(vertex_count)) do return {}
	return Skinned_Mesh{
		mesh                = Mesh{vbuf = _skin_batch.posed_vbuf, ibuf = ibuf, index_count = index_count, base_vertex = 0},
		vertex_count        = u32(vertex_count),
		joint_count         = u32(joint_count),
		queued_frame        = max(u64),
		queued_dispatch_idx = -1,
	}
}

// Queue (or immediately dispatch outside a frame) GPU skinning for `m`.
// `palette` is one matrix per joint (`joint world * inverse bind`), so output
// vertices are in world space. All characters coalesce into one contiguous
// palette upload and ONE single GPU compute pass into `_skin_batch.posed_vbuf`.
skinned_mesh_pose :: proc(m: ^Skinned_Mesh, src: Skin_Source, palette: []matrix[4, 4]f32) {
	if _gfx.device == nil || m == nil || src.bind == nil || !_skinning_ensure_init() do return
	n := min(u32(len(palette)), m.joint_count)
	if n == 0 || src.vertex_count != m.vertex_count do return

	if _gfx.cmd != nil {
		prev_alloc := context.allocator
		context.allocator = runtime.default_allocator()
		defer context.allocator = prev_alloc
		if _skin_batch.frame_id != frame_index {
			_clear_pending_skinning()
			_skin_batch.frame_id = frame_index
		}
		// O(1) deduplication for repeat pose calls within the same flush window.
		if m.queued_frame == frame_index && m.queued_dispatch_idx >= 0 && int(m.queued_dispatch_idx) < len(_skin_batch.dispatches) {
			d := &_skin_batch.dispatches[m.queued_dispatch_idx]
			if d.m == m {
				d.src = src
				if n <= d.joint_count {
					copy(_skin_batch.cpu_palettes[d.palette_offset:d.palette_offset + n], palette[:n])
				} else {
					d.palette_offset = u32(len(_skin_batch.cpu_palettes))
					resize(&_skin_batch.cpu_palettes, int(d.palette_offset + n))
					copy(_skin_batch.cpu_palettes[d.palette_offset:], palette[:n])
				}
				d.joint_count = n
				return
			}
		}

		v_off := _skin_batch.next_vertex_offset
		if !_skin_ensure_posed_vbuf(v_off + m.vertex_count) do return
		_skin_batch.next_vertex_offset = v_off + m.vertex_count

		m.vbuf = _skin_batch.posed_vbuf
		m.base_vertex = i32(v_off)
		m.queued_frame = frame_index
		m.queued_dispatch_idx = i32(len(_skin_batch.dispatches))

		offset := u32(len(_skin_batch.cpu_palettes))
		resize(&_skin_batch.cpu_palettes, int(offset + n))
		copy(_skin_batch.cpu_palettes[offset:], palette[:n])
		append(&_skin_batch.dispatches, _Pending_Skin_Dispatch{
			m                 = m,
			src               = src,
			joint_count       = n,
			palette_offset    = offset,
			out_vertex_offset = v_off,
		})
		return
	}

	// Outside-frame immediate fallback (reuses the global batch staging/SSBO at offset 0).
	_skin_batch.cycled_this_frame = false
	_skin_batch.next_vertex_offset = 0
	if !_skin_ensure_palette_buffers(n) || !_skin_ensure_posed_vbuf(m.vertex_count) do return
	m.vbuf = _skin_batch.posed_vbuf
	m.base_vertex = 0
	psize := n * size_of(matrix[4, 4]f32)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer, true)
	if mapped == nil do return
	runtime.mem_copy_non_overlapping(mapped, raw_data(palette), int(psize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer)

	cmd := sdl.AcquireGPUCommandBuffer(_gfx.device)
	if cmd == nil do return
	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		return
	}
	sdl.UploadToGPUBuffer(copy_pass, {transfer_buffer = _skin_batch.palette_transfer}, {buffer = _skin_batch.palette_ssbo, size = psize}, true)
	sdl.EndGPUCopyPass(copy_pass)

	out := sdl.GPUStorageBufferReadWriteBinding{buffer = _skin_batch.posed_vbuf, cycle = true}
	pass := sdl.BeginGPUComputePass(cmd, nil, 0, &out, 1)
	if pass != nil {
		sdl.BindGPUComputePipeline(pass, _gfx.skin_pipeline)
		inputs := [3]^sdl.GPUBuffer{src.bind, src.skin, _skin_batch.palette_ssbo}
		sdl.BindGPUComputeStorageBuffers(pass, 0, raw_data(inputs[:]), 3)
		params := _Skin_Params{vertex_count = m.vertex_count, joint_count = n, palette_offset = 0, out_vertex_offset = 0}
		sdl.PushGPUComputeUniformData(cmd, 0, &params, size_of(params))
		sdl.DispatchGPUCompute(pass, (m.vertex_count + _SKIN_THREADS - 1) / _SKIN_THREADS, 1, 1)
		sdl.EndGPUComputePass(pass)
	}
	_ = sdl.SubmitGPUCommandBuffer(cmd)
}

// Flushes all queued character palette uploads in a single contiguous GPU copy
// pass and skins queued characters into non-overlapping regions of `_skin_batch.posed_vbuf`.
// Preserves `next_vertex_offset` across passes within the same frame so shadow/probe/main
// passes never alias or cycle-wipe vertices skinned earlier in the frame.
@(private)
_flush_pending_skinning :: proc(cmd: ^sdl.GPUCommandBuffer) {
	if len(_skin_batch.dispatches) == 0 || len(_skin_batch.cpu_palettes) == 0 {
		_clear_pending_skinning_dispatches()
		return
	}
	if _gfx.device == nil || cmd == nil || _skin_batch.posed_vbuf == nil || !_skinning_ensure_init() {
		_clear_pending_skinning_dispatches()
		return
	}

	total_mats := u32(len(_skin_batch.cpu_palettes))
	if !_skin_ensure_palette_buffers(total_mats) {
		_clear_pending_skinning_dispatches()
		return
	}
	psize := total_mats * size_of(matrix[4, 4]f32)
	mapped := sdl.MapGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer, true)
	if mapped == nil {
		_clear_pending_skinning_dispatches()
		return
	}
	runtime.mem_copy_non_overlapping(mapped, raw_data(_skin_batch.cpu_palettes), int(psize))
	sdl.UnmapGPUTransferBuffer(_gfx.device, _skin_batch.palette_transfer)

	copy_pass := sdl.BeginGPUCopyPass(cmd)
	if copy_pass == nil {
		_clear_pending_skinning_dispatches()
		return
	}
	sdl.UploadToGPUBuffer(
		copy_pass,
		{transfer_buffer = _skin_batch.palette_transfer},
		{buffer = _skin_batch.palette_ssbo, size = psize},
		true,
	)
	sdl.EndGPUCopyPass(copy_pass)

	out := sdl.GPUStorageBufferReadWriteBinding{buffer = _skin_batch.posed_vbuf, cycle = !_skin_batch.cycled_this_frame}
	pass := sdl.BeginGPUComputePass(cmd, nil, 0, &out, 1)
	if pass != nil {
		_skin_batch.cycled_this_frame = true
		sdl.BindGPUComputePipeline(pass, _gfx.skin_pipeline)
		for &d in _skin_batch.dispatches {
			if d.m == nil || d.src.bind == nil do continue
			d.m.vbuf = _skin_batch.posed_vbuf
			inputs := [3]^sdl.GPUBuffer{d.src.bind, d.src.skin, _skin_batch.palette_ssbo}
			sdl.BindGPUComputeStorageBuffers(pass, 0, raw_data(inputs[:]), 3)
			params := _Skin_Params{
				vertex_count      = d.m.vertex_count,
				joint_count       = d.joint_count,
				palette_offset    = d.palette_offset,
				out_vertex_offset = d.out_vertex_offset,
			}
			sdl.PushGPUComputeUniformData(cmd, 0, &params, size_of(params))
			sdl.DispatchGPUCompute(pass, (d.m.vertex_count + _SKIN_THREADS - 1) / _SKIN_THREADS, 1, 1)
		}
		sdl.EndGPUComputePass(pass)
	}
	_clear_pending_skinning_dispatches()
}

skinned_mesh_destroy :: proc(m: ^Skinned_Mesh) {
	if m == nil do return
	if m.queued_frame == frame_index && m.queued_dispatch_idx >= 0 && int(m.queued_dispatch_idx) < len(_skin_batch.dispatches) {
		if _skin_batch.dispatches[m.queued_dispatch_idx].m == m {
			_skin_batch.dispatches[m.queued_dispatch_idx].m = nil
		}
	}
	m^ = {}
}
