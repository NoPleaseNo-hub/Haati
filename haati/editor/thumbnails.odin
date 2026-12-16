package editor

// Asset thumbnails for the project view's grid mode. GPU-resident cache keyed
// by guid, invalidated by the asset db's file stamp, backed by a disk cache
// under library/thumbnails so thumbnails survive sessions.
//
// Generation is budgeted: the project view REQUESTS a thumbnail for each
// visible cell (thumbnail_get), misses queue, and thumbnails_tick handles a
// few per frame — a valid disk entry uploads straight to a texture, everything
// else renders. The tick runs at the top of the frame, BEFORE any view draws:
// scene previews spawn real content into the preview World (preview_world.odin
// — its own pools, so preview copies never collide with the open scene's
// components), render it through the normal collect/execute pipeline into a
// small RT, and destroy it again — nothing survives into the frame's visible
// rendering.
//
// Rendered thumbnails persist asynchronously: the readback submits one frame
// after the render (the frame command buffer must be submitted first) and the
// fence is polled, never waited on — generation costs no GPU sync stalls.
// Disk entries are guid-keyed (library/thumbnails/<xx>/<guid>.thumb, raw RGBA
// + header), so a changed asset overwrites its entry in place — the only
// stale files are deleted assets', pruned once at startup.
//
// Supported: image files (the texture drawn aspect-fit), .mat (a quad drawn
// with the material's shader/block), .scene (the instantiated prefab framed by
// its bounds). Everything else keeps its type icon.

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import engine "../engine"
import gfx "../engine/gfx"
import "subassets"

_THUMB_SIZE :: 128
_THUMB_JOBS_PER_FRAME :: 2
// Reserved render layer for preview content (thumbnails AND the inspector's
// live previews), so preview views draw ONLY it — the open scene's content
// (layer 1) never bleeds in.
_THUMB_LAYER :: u32(1) << 31

_THUMB_CACHE_DIR :: "library/thumbnails"
_THUMB_FILE_MAGIC :: u32(0x42545448) // "HTTB"
// Bump when the render style changes — every disk entry invalidates.
_THUMB_FILE_VERSION :: u32(2) // v2: mesh-part thumbs lit

_Thumb :: struct {
	tex:   ^gfx.Texture, // nil = generation produced nothing, keep the icon
	mtime: i64,
}

// One cache entry per asset OR per sub-asset: sub 0 is the asset itself,
// otherwise the sub-asset's persistent id (a mesh part).
_Thumb_Key :: struct {
	guid: engine.Asset_GUID,
	sub:  engine.Local_ID,
}

// Rendered this frame — the readback can only submit after frame_end, so it
// waits one tick.
_Thumb_Save :: struct {
	key:   _Thumb_Key,
	mtime: i64,
	tex:   ^gfx.Texture,
}

_Thumb_Download :: struct {
	key:   _Thumb_Key,
	mtime: i64,
	dl:    ^gfx.Texture_Download,
}

_Thumb_File_Header :: struct #packed {
	magic:   u32,
	version: u32,
	mtime:   i64,
	width:   i32,
	height:  i32,
}

_Thumb_Disk_Read :: struct {
	key:   _Thumb_Key,
	mtime: i64,
	path:  string, // owned (default_allocator)
	req:   ^engine.Async_Read_Result,
}

_Thumb_Render_Job :: struct {
	key:   _Thumb_Key,
	mtime: i64,
	path:  string, // owned (default_allocator)
}

@(private = "file") _thumbs: map[_Thumb_Key]_Thumb
@(private = "file") _thumb_queue: [dynamic]_Thumb_Key
@(private = "file") _thumb_queued: map[_Thumb_Key]bool
@(private = "file") _thumb_disk_reads: [dynamic]_Thumb_Disk_Read
@(private = "file") _thumb_render_queue: [dynamic]_Thumb_Render_Job
@(private = "file") _thumb_saves: [dynamic]_Thumb_Save
@(private = "file") _thumb_downloads: [dynamic]_Thumb_Download
@(private = "file") _thumb_pruned: bool
@(private = "file") _thumb_rt: ^gfx.Render_Target

_THUMB_DISK_DISPATCH_PER_FRAME :: 6

_thumb_supported :: proc(path: string) -> bool {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".dds", ".webp", ".scene", ".mat", ".glb", ".gltf", ".obj", ".fbx":
		return true
	}
	return false
}

// The cached thumbnail texture for an asset, as an imgui texture id. A miss
// (or stale stamp) queues generation and returns false — the caller draws the
// type icon this frame. While regenerating, the previous texture keeps showing.
thumbnail_get :: proc(path: string) -> (id: rawptr, ok: bool) {
	if !_thumb_supported(path) do return nil, false
	tid, tok, _ := _thumb_lookup(path, 0, priority = false)
	return tid, tok
}

// Extended lazy thumbnail query supporting sub-assets (mesh parts / clips),
// hover-priority queue front-loading, and a `pending` flag for non-blocking UI spinners.
thumbnail_get_ex :: proc(path: string, sub: engine.Local_ID = 0, priority: bool = false) -> (id: rawptr, ok: bool, pending: bool) {
	if !_thumb_supported(path) do return nil, false, false
	return _thumb_lookup(path, sub, priority)
}

// The preview for a SUB-ASSET, as a texture region. A sub-asset that carries
// its own image (a sprite slice — the crop of the resident texture) returns
// immediately; anything else (a mesh part) goes through the same render +
// disk-cache pipeline as asset thumbnails, keyed (guid, sub id).
thumbnail_get_sub :: proc(path: string, sub: subassets.Sub_Asset) -> (id: rawptr, uv0, uv1: [2]f32, ok: bool) {
	if sub.image != nil {
		return sub.image, sub.uv0, sub.uv1, true
	}
	tid, tok, _ := _thumb_lookup(path, sub.id, priority = false)
	return tid, {0, 0}, {1, 1}, tok
}

@(private = "file")
_thumb_lookup :: proc(path: string, sub: engine.Local_ID, priority: bool) -> (id: rawptr, ok: bool, pending: bool) {
	raw_guid, gok := engine.asset_db_get_guid(path)
	if !gok do return nil, false, false
	key := _Thumb_Key{engine.Asset_GUID(raw_guid), sub}
	stamp, sok := engine.asset_db_get_stamp(path)
	if !sok do return nil, false, false
	mtime := stamp.mtime._nsec

	th, has := _thumbs[key]
	needs_load := !has || th.mtime != mtime
	if needs_load {
		if !(key in _thumb_queued) {
			prev := context.allocator
			context.allocator = runtime.default_allocator()
			defer context.allocator = prev
			_thumb_queued[key] = true
			if priority {
				inject_at(&_thumb_queue, 0, key)
			} else {
				append(&_thumb_queue, key)
			}
		} else if priority && len(_thumb_queue) > 1 {
			// Promote hovered/focused asset to front of queue for responsive side-pane preview.
			for i in 1 ..< len(_thumb_queue) {
				if _thumb_queue[i] == key {
					ordered_remove(&_thumb_queue, i)
					inject_at(&_thumb_queue, 0, key)
					break
				}
			}
		}
	}
	if has && th.tex != nil {
		return gfx.texture_imgui_id(th.tex), true, needs_load
	}
	return nil, false, needs_load
}

thumbnails_has_pending_work :: proc() -> bool {
	return len(_thumb_queue) > 0 || len(_thumb_disk_reads) > 0 || len(_thumb_render_queue) > 0 || len(_thumb_saves) > 0 || len(_thumb_downloads) > 0
}

// Budgeted generation, called once per frame before any view draws (the frame
// command buffer must be live, no pass active).
thumbnails_tick :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	if !_thumb_pruned && len(engine.asset_db.guid_to_path) > 0 {
		_thumb_pruned = true
		_thumb_dispatch_disk_prune_async()
	}

	// Finished readbacks hit the disk, then LAST tick's renders submit theirs —
	// their frame command buffer is submitted by now, so queue order makes the
	// copy see the finished pixels.
	for i := 0; i < len(_thumb_downloads); {
		d := _thumb_downloads[i]
		if !gfx.texture_download_ready(d.dl) {
			i += 1
			continue
		}
		pixels := gfx.texture_download_take(d.dl, context.temp_allocator)
		if pixels != nil {
			_thumb_disk_write(d.key, d.mtime, pixels)
		}
		unordered_remove(&_thumb_downloads, i)
	}
	for save in _thumb_saves {
		th, has := _thumbs[save.key]
		if !has || th.tex != save.tex do continue // superseded before the save
		if dl := gfx.texture_download_begin(save.tex); dl != nil {
			append(&_thumb_downloads, _Thumb_Download{key = save.key, mtime = save.mtime, dl = dl})
		}
	}
	clear(&_thumb_saves)

	// 1. Poll completed non-blocking background disk-cache reads (`engine.async_io_read_file`):
	//    valid blobs upload straight to GPU with zero main-thread disk I/O; misses queue GPU render.
	for i := 0; i < len(_thumb_disk_reads); {
		dr := _thumb_disk_reads[i]
		st := engine.async_io_read_state(dr.req)
		if st == .Pending {
			i += 1
			continue
		}
		tex: ^gfx.Texture
		loaded := false
		if st == .Ready && dr.req != nil && dr.req.data != nil {
			tex, loaded = _thumb_disk_decode(dr.req.data, dr.mtime)
		}
		engine.async_io_read_free(dr.req)
		if loaded {
			if prev_th, has := _thumbs[dr.key]; has && prev_th.tex != nil {
				gfx.texture_destroy(prev_th.tex)
			}
			_thumbs[dr.key] = _Thumb{tex = tex, mtime = dr.mtime}
			delete_key(&_thumb_queued, dr.key)
			delete(dr.path)
		} else {
			append(&_thumb_render_queue, _Thumb_Render_Job{key = dr.key, mtime = dr.mtime, path = dr.path})
		}
		unordered_remove(&_thumb_disk_reads, i)
	}

	// 2. Dispatch a small batch of queued requests to background async disk read
	for _ in 0 ..< _THUMB_DISK_DISPATCH_PER_FRAME {
		if len(_thumb_queue) == 0 do break
		key := _thumb_queue[0]
		ordered_remove(&_thumb_queue, 0)

		path, pok := engine.asset_db_get_path(uuid.Identifier(key.guid))
		if !pok {
			delete_key(&_thumb_queued, key)
			continue
		}
		stamp, sok := engine.asset_db_get_stamp(path)
		if !sok {
			delete_key(&_thumb_queued, key)
			continue
		}
		mtime := stamp.mtime._nsec
		disk_p := _thumb_disk_path(key)
		req := engine.async_io_read_file(disk_p, use_vfs = false)
		append(&_thumb_disk_reads, _Thumb_Disk_Read{
			key   = key,
			mtime = mtime,
			path  = strings.clone(path),
			req   = req,
		})
	}

	// 3. Budgeted GPU thumbnail renders (max `_THUMB_JOBS_PER_FRAME` per frame)
	for _ in 0 ..< _THUMB_JOBS_PER_FRAME {
		if len(_thumb_render_queue) == 0 do break
		job := _thumb_render_queue[0]
		ordered_remove(&_thumb_render_queue, 0)
		defer delete(job.path)
		delete_key(&_thumb_queued, job.key)

		if _thumb_rt == nil do _thumb_rt = gfx.rt_create(_THUMB_SIZE, _THUMB_SIZE)
		tex := _thumb_render(job.key, job.path)
		if tex != nil {
			append(&_thumb_saves, _Thumb_Save{key = job.key, mtime = job.mtime, tex = tex})
		}
		if prev_th, has := _thumbs[job.key]; has && prev_th.tex != nil {
			gfx.texture_destroy(prev_th.tex)
		}
		_thumbs[job.key] = _Thumb{tex = tex, mtime = job.mtime}
	}
}

thumbnails_shutdown :: proc() {
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev
	for dr in _thumb_disk_reads {
		engine.async_io_read_free(dr.req)
		delete(dr.path)
	}
	delete(_thumb_disk_reads)
	_thumb_disk_reads = nil
	for rj in _thumb_render_queue {
		delete(rj.path)
	}
	delete(_thumb_render_queue)
	_thumb_render_queue = nil
	for _, th in _thumbs {
		if th.tex != nil do gfx.texture_destroy(th.tex)
	}
	delete(_thumbs)
	_thumbs = nil
	delete(_thumb_queue)
	_thumb_queue = nil
	delete(_thumb_queued)
	_thumb_queued = nil
	// Unfinished saves just regenerate next session (at most a couple).
	for d in _thumb_downloads {
		gfx.texture_download_cancel(d.dl)
	}
	delete(_thumb_downloads)
	_thumb_downloads = nil
	delete(_thumb_saves)
	_thumb_saves = nil
	if _thumb_rt != nil {
		gfx.rt_destroy(_thumb_rt)
		_thumb_rt = nil
	}
}

@(private = "file")
_thumb_render :: proc(key: _Thumb_Key, path: string) -> ^gfx.Texture {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	if key.sub != 0 {
		// The only rendered sub-asset today is a model's part (sprite slices
		// preview as crops of the resident texture, no render).
		switch ext {
		case ".glb", ".gltf", ".obj", ".fbx":
			if _, is_part := engine.mesh_part_index(key.guid, key.sub); is_part {
				return _thumb_render_mesh_part(key.guid, key.sub)
			}
			return _thumb_render_clip(key.guid, key.sub, path)
		}
		return nil
	}
	switch ext {
	case ".scene":
		return _thumb_render_scene(key.guid)
	case ".mat":
		return _thumb_render_material(key.guid)
	case ".glb", ".gltf", ".obj", ".fbx":
		return _thumb_render_mesh(key.guid, 0)
	case:
		return _thumb_render_image(key.guid)
	}
}

// Fan-out by the guid's first two hex chars, Unity's Library layout.
// Sub-asset entries suffix the sub id: <guid>_s<id>.thumb.
@(private = "file")
_thumb_disk_path :: proc(key: _Thumb_Key) -> string {
	id := uuid.to_string(uuid.Identifier(key.guid), context.temp_allocator)
	if key.sub != 0 {
		return fmt.tprintf("%s/%s/%s_s%d.thumb", _THUMB_CACHE_DIR, id[:2], id, i64(key.sub))
	}
	return fmt.tprintf("%s/%s/%s.thumb", _THUMB_CACHE_DIR, id[:2], id)
}

@(private = "file")
_thumb_disk_write :: proc(key: _Thumb_Key, mtime: i64, pixels: []u8) {
	path := _thumb_disk_path(key)

	header := _Thumb_File_Header{
		magic   = _THUMB_FILE_MAGIC,
		version = _THUMB_FILE_VERSION,
		mtime   = mtime,
		width   = _THUMB_SIZE,
		height  = _THUMB_SIZE,
	}
	blob := make([]u8, size_of(_Thumb_File_Header) + len(pixels), context.temp_allocator)
	mem.copy(raw_data(blob), &header, size_of(_Thumb_File_Header))
	copy(blob[size_of(_Thumb_File_Header):], pixels)
	_ = engine.async_io_write_file(path, blob, ensure_dir = true, atomic = true)
}

// Decodes a validated disk-cache `.thumb` blob (read asynchronously by `engine.async_io_read_file`)
// directly into a GPU texture with zero synchronous disk I/O on the main thread.
@(private = "file")
_thumb_disk_decode :: proc(blob: []u8, mtime: i64) -> (^gfx.Texture, bool) {
	if len(blob) <= size_of(_Thumb_File_Header) do return nil, false
	header := (^_Thumb_File_Header)(raw_data(blob))^
	if header.magic != _THUMB_FILE_MAGIC || header.version != _THUMB_FILE_VERSION || header.mtime != mtime {
		return nil, false
	}
	if header.width <= 0 || header.height <= 0 || header.width > 1024 || header.height > 1024 {
		return nil, false
	}
	pixels := blob[size_of(_Thumb_File_Header):]
	if len(pixels) != int(header.width) * int(header.height) * 4 do return nil, false
	tex := gfx.texture_create(pixels, header.width, header.height)
	return tex, tex != nil
}

// Entries whose guid left the asset db (deleted assets) and unparseable files
// are removed asynchronously on a worker job using a snapshot of valid GUIDs
// so startup never stalls the main UI thread or races with `engine.asset_db`.
@(private = "file")
_Thumb_Prune_Job :: struct {
	live_guids: map[uuid.Identifier]bool,
}

@(private = "file")
_thumb_prune_worker :: proc(user_data: rawptr) {
	job := cast(^_Thumb_Prune_Job)user_data
	if job == nil do return
	defer {
		delete(job.live_guids)
		free(job, runtime.default_allocator())
	}
	dir, derr := os.open(_THUMB_CACHE_DIR)
	if derr != nil do return
	subdirs, srerr := os.read_dir(dir, -1, runtime.default_allocator())
	os.close(dir)
	if srerr != nil do return
	defer os.file_info_slice_delete(subdirs, runtime.default_allocator())
	for sub in subdirs {
		if sub.type != .Directory do continue
		sub_path := fmt.tprintf("%s/%s", _THUMB_CACHE_DIR, sub.name)
		sd, sderr := os.open(sub_path)
		if sderr != nil do continue
		files, frerr := os.read_dir(sd, -1, runtime.default_allocator())
		os.close(sd)
		if frerr != nil do continue
		defer os.file_info_slice_delete(files, runtime.default_allocator())
		for f in files {
			path := fmt.tprintf("%s/%s", sub_path, f.name)
			name := strings.trim_suffix(f.name, ".thumb")
			if us := strings.index(name, "_s"); us >= 0 {
				name = name[:us]
			}
			raw_guid, perr := uuid.read(name)
			if perr != nil {
				os.remove(path)
				continue
			}
			if !(raw_guid in job.live_guids) {
				os.remove(path)
			}
		}
	}
}

@(private = "file")
_thumb_dispatch_disk_prune_async :: proc() {
	job := new(_Thumb_Prune_Job, runtime.default_allocator())
	job.live_guids = make(map[uuid.Identifier]bool, len(engine.asset_db.guid_to_path), runtime.default_allocator())
	for id in engine.asset_db.guid_to_path {
		job.live_guids[id] = true
	}
	engine.job_dispatch(_thumb_prune_worker, job)
}

// stb rows are top-down: v=1 on the bottom corners (matches render_execute).
@(private = "file")
_THUMB_UVS :: [4][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}

// The texture drawn aspect-fit on a transparent background. The quad's corners
// are in clip space directly (identity view-proj): bl, br, tr, tl.
@(private = "file")
_thumb_render_image :: proc(guid: engine.Asset_GUID) -> ^gfx.Texture {
	t2d, ok := engine.texture_load(guid)
	if !ok || t2d.gfx == nil do return nil
	sx, sy: f32 = 1, 1
	if t2d.width > t2d.height {
		sy = f32(t2d.height) / f32(t2d.width)
	} else if t2d.height > 0 {
		sx = f32(t2d.width) / f32(t2d.height)
	}
	corners := [4][3]f32{{-sx, -sy, 0}, {sx, -sy, 0}, {sx, sy, 0}, {-sx, sy, 0}}

	gfx.pass_begin_target(_thumb_rt, [4]f32{0, 0, 0, 0})
	gfx.set_view_proj(linalg.MATRIX4F32_IDENTITY)
	gfx.draw_quad(corners, _THUMB_UVS, {1, 1, 1, 1}, t2d.gfx)
	gfx.pass_end()
	return gfx.rt_snapshot(_thumb_rt)
}

// A full-cell quad drawn with the material's shader, block and textures — a
// flat swatch (no preview mesh exists yet).
@(private = "file")
_thumb_render_material :: proc(guid: engine.Asset_GUID) -> ^gfx.Texture {
	shader, tex, color, data, extra := engine.material_resolve_draw(guid)
	corners := [4][3]f32{{-0.9, -0.9, 0}, {0.9, -0.9, 0}, {0.9, 0.9, 0}, {-0.9, 0.9, 0}}

	gfx.pass_begin_target(_thumb_rt, [4]f32{0.16, 0.16, 0.18, 1})
	gfx.set_view_proj(linalg.MATRIX4F32_IDENTITY)
	gfx.draw_quad(corners, _THUMB_UVS, color, tex, shader, data, {0, 0, 1}, extra)
	gfx.pass_end()
	return gfx.rt_snapshot(_thumb_rt)
}

// Instantiates the prefab into the scratch scene, frames its bounds with a
// perspective camera (front-on when the content is flat — sprite scenes),
// renders through the normal pipeline, and destroys the content again.
@(private = "file")
_thumb_render_scene :: proc(guid: engine.Asset_GUID) -> ^gfx.Texture {
	prev := preview_world_begin()
	defer preview_world_end(prev)
	// The world renders whole: a live preview's kept instance goes first.
	preview_world_release_held()
	spawned := engine.scene_instantiate_guid(guid, preview_world_root())
	if spawned == {} do return nil
	defer engine.transform_destroy(spawned)
	return _thumb_render_framed(spawned)
}

// Renders a whole 3D mesh (`part == 0`) or a single mesh part (`part > 0`) lit with
// a 3/4 studio key + cool rim fill — drawn directly into `_thumb_rt`, no scene spawn.
@(private = "file")
_thumb_render_mesh :: proc(guid: engine.Asset_GUID, part: i32) -> ^gfx.Texture {
	mesh, mok := engine.mesh_load(guid, part)
	if !mok || mesh == nil || mesh.gpu.index_count == 0 do return nil

	center := (mesh.aabb_min + mesh.aabb_max) * 0.5
	radius := max(linalg.length(mesh.aabb_max - mesh.aabb_min) * 0.5, 0.01)
	forward := linalg.normalize([3]f32{-1, -0.7, -1})
	fov := math.to_radians(f32(35))
	dist := radius / math.sin(fov * 0.5) * 1.08
	eye := center - forward * dist
	view := linalg.matrix4_look_at_f32(eye, center, [3]f32{0, 1, 0})
	proj := gfx.matrix4_perspective_z01(fov, 1, max(dist - radius * 2.5, 0.01), dist + radius * 2.5)
	rv := engine.render_view_make(view, proj, _THUMB_SIZE, _THUMB_SIZE, _THUMB_LAYER, .Preview)

	lights := [2]gfx.Light{
		{kind = .Directional, direction = forward, color = {1.0, 0.98, 0.94}, intensity = 2.6},
		{kind = .Directional, direction = linalg.normalize([3]f32{0.8, 0.3, 0.7}), color = {0.55, 0.72, 1.0}, intensity = 0.75},
	}
	gfx.set_lights(lights[:], 0.30)
	gfx.pass_begin_target(_thumb_rt, [4]f32{0.14, 0.15, 0.18, 1})
	gfx.set_view_proj(rv.view_proj, rv.cam_pos)
	for s in mesh.submeshes {
		gfx.draw_mesh(mesh.gpu, nil, linalg.MATRIX4F32_IDENTITY, {0.92, 0.94, 0.97, 1}, "lit", s.first_index, s.index_count, nil, nil)
	}
	gfx.pass_end()
	gfx.set_lights_default()
	return gfx.rt_snapshot(_thumb_rt)
}

@(private = "file")
_thumb_render_mesh_part :: proc(guid: engine.Asset_GUID, sub: engine.Local_ID) -> ^gfx.Texture {
	idx, iok := engine.mesh_part_index(guid, sub)
	if !iok do return nil
	return _thumb_render_mesh(guid, idx + 1)
}

// Frames `tH`'s bounds with a perspective camera (front-on when the content
// is flat — sprite scenes), renders through the normal pipeline, snapshots.
@(private = "file")
// A clip inside a model: the model's rig posed at the clip's midpoint, built
// in the preview world for the one frame and torn down again. Cached to disk
// like every thumbnail, so the rig is built once per clip, not per frame.
_thumb_render_clip :: proc(guid: engine.Asset_GUID, sub: engine.Local_ID, path: string) -> ^gfx.Texture {
	prev := preview_world_begin()
	defer preview_world_end(prev)
	// The world renders whole: a live preview's kept instance goes first.
	preview_world_release_held()
	rig, ok := model_clip_rig_build(path, guid, sub, preview_world_root())
	if !ok do return nil
	defer model_clip_rig_destroy(&rig)
	model_clip_rig_pose(&rig, rig.length * 0.5)
	return _thumb_render_framed(rig.root)
}

@(private = "file")
_thumb_render_framed :: proc(tH: engine.Transform_Handle) -> ^gfx.Texture {
	_thumb_set_layer(tH)

	bmin, bmax, bok := _thumb_bounds(tH)
	if !bok do return nil
	center := (bmin + bmax) * 0.5
	radius := max(linalg.length(bmax - bmin) * 0.5, 0.01)

	// Flat content (2D scenes) reads best front-on; anything with depth gets
	// the standard 3/4 view.
	forward := [3]f32{0, 0, -1}
	up := [3]f32{0, 1, 0}
	if bmax.z - bmin.z > radius * 0.1 {
		forward = linalg.normalize([3]f32{-1, -0.7, -1})
	}
	fov := math.to_radians(f32(35))
	dist := radius / math.sin(fov * 0.5) * 1.05
	eye := center - forward * dist
	view := linalg.matrix4_look_at_f32(eye, center, up)
	proj := gfx.matrix4_perspective_z01(fov, 1, max(dist - radius * 2, 0.01), dist + radius * 2)
	rv := engine.render_view_make(view, proj, _THUMB_SIZE, _THUMB_SIZE, _THUMB_LAYER, .Preview)

	cmds := make([dynamic]engine.Render_Command, 0, 64, context.temp_allocator)
	engine.render_collect_commands(rv, &cmds)
	if len(cmds) == 0 do return nil // nothing drawable — keep the icon

	gfx.pass_begin_target(_thumb_rt, [4]f32{0.16, 0.16, 0.18, 1})
	engine.render_execute(rv, cmds[:])
	gfx.pass_end()
	return gfx.rt_snapshot(_thumb_rt)
}

_thumb_set_layer :: proc(tH: engine.Transform_Handle) {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	t.render_layer = _THUMB_LAYER
	for child in t.children {
		_thumb_set_layer(engine.Transform_Handle(child.handle))
	}
}

// World bounds of a subtree on the thumbnail layer: mesh AABBs and the quads
// package renderers draw where present, transform positions otherwise. The
// quads come from a collect with a stand-in view: a quad's corners are world
// space, whatever the camera.
_thumb_bounds :: proc(tH: engine.Transform_Handle) -> (bmin, bmax: [3]f32, ok: bool) {
	bmin = {max(f32), max(f32), max(f32)}
	bmax = {min(f32), min(f32), min(f32)}
	probe := engine.render_view_make(linalg.MATRIX4F32_IDENTITY, linalg.MATRIX4F32_IDENTITY, _THUMB_SIZE, _THUMB_SIZE, _THUMB_LAYER, .Preview)
	_thumb_bounds_walk(tH, drawn_quads(probe), &bmin, &bmax, &ok)
	return
}

@(private = "file")
_thumb_bounds_walk :: proc(tH: engine.Transform_Handle, quads: Drawn_Quads, bmin, bmax: ^[3]f32, any_point: ^bool) {
	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return
	tw := engine.transform_world(tH)

	grow :: proc(bmin, bmax: ^[3]f32, any_point: ^bool, p: [3]f32) {
		bmin^ = linalg.min(bmin^, p)
		bmax^ = linalg.max(bmax^, p)
		any_point^ = true
	}

	if _, mf := engine.transform_get_comp(tH, engine.MeshFilter); mf != nil && mf.mesh != {} {
		if mesh, mok := engine.mesh_load_filter(mf); mok {
			model := engine.trs_matrix(tw.position, tw.rotation, tw.scale)
			for i in 0 ..< 8 {
				c := [4]f32{
					i & 1 == 0 ? mesh.aabb_min.x : mesh.aabb_max.x,
					i & 2 == 0 ? mesh.aabb_min.y : mesh.aabb_max.y,
					i & 4 == 0 ? mesh.aabb_min.z : mesh.aabb_max.z,
					1,
				}
				p := model * c
				grow(bmin, bmax, any_point, p.xyz)
			}
		}
	}
	for i in quads.by_owner[tH] or_else nil {
		for p in quads.all[i].variant.(engine.Draw_Quad).corners do grow(bmin, bmax, any_point, p)
	}
	grow(bmin, bmax, any_point, tw.position)

	for child in t.children {
		_thumb_bounds_walk(engine.Transform_Handle(child.handle), quads, bmin, bmax, any_point)
	}
}
