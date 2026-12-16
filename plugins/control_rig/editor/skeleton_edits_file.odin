package control_rig_editor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import engine "haati:engine"
import crig "haati:packages/control_rig"

SKELETON_EDITS_DIR :: "assets/skeleton_edits"
SKEL_EDITS_EXT     :: ".mhskel"
SKEL_BINARY_MAGIC  :: [4]u8{'M', 'H', 'S', 'K'}
SKEL_BINARY_VER    :: u32(1)

// Flat binary header for .mhskel files (84 bytes, #packed, zero reflection overhead).
Skeleton_Edits_Bin_Header :: struct #packed {
	magic:                [4]u8,
	version:              u32,
	mesh_name_len:        u8,
	mesh_name_buf:        [63]u8,
	custom_bone_count:    u32,
	bone_transform_count: u32,
	skin_vertex_count:    u32,
}

// Flat binary record for a custom hierarchy bone and its optional SpringBone parameters.
Skeleton_Custom_Bone_Bin :: struct #packed {
	name_len:         u8,
	name_buf:         [63]u8,
	parent_name_len:  u8,
	parent_name_buf:  [63]u8,
	local_pos:        [3]f32,
	local_rot:        [4]f32,
	local_scale:      [3]f32,
	has_spring_bone:  u8,
	_pad:             [3]u8,
	spring_stiffness: f32,
	spring_damping:   f32,
	spring_gravity:   [3]f32,
	spring_drag:      f32,
	spring_max_angle: f32,
	spring_bone_len:  f32,
	spring_axis:      [3]f32,
}

// Flat binary record for a joint local transform override.
Skeleton_Bone_Transform_Bin :: struct #packed {
	name_len:        u8,
	name_buf:        [63]u8,
	parent_name_len: u8,
	parent_name_buf: [63]u8,
	local_pos:       [3]f32,
	local_rot:       [4]f32,
	local_scale:     [3]f32,
}

// Flat binary record for a sparse vertex skinning override (28 bytes).
Skeleton_Skin_Vertex_Bin :: struct #packed {
	idx:     u32,
	joints:  [4]u16,
	weights: [4]f32,
}

@(private = "file")
_pack_fixed_name :: proc(dst_buf: ^[63]u8, src: string) -> u8 {
	n := min(len(src), 63)
	dst_buf^ = {}
	if n > 0 {
		copy(dst_buf[:n], transmute([]u8)src[:n])
	}
	return u8(n)
}

@(private = "file")
_unpack_fixed_name :: proc(src_buf: ^[63]u8, n: u8) -> string {
	clamped := min(int(n), 63)
	if clamped <= 0 do return ""
	return string(src_buf[:clamped])
}

@(private = "file")
_skeleton_edits_dir :: proc(allocator := context.temp_allocator) -> string {
	if proj := engine.active_project_root(context.temp_allocator); proj != "" {
		return strings.concatenate({strings.trim_right(proj, "/\\"), "/", SKELETON_EDITS_DIR}, allocator)
	}
	return strings.clone(SKELETON_EDITS_DIR, allocator)
}

// Ensures the project's assets/skeleton_edits directory exists.
ensure_skeleton_edits_dir :: proc() -> bool {
	dir := _skeleton_edits_dir(context.temp_allocator)
	if !engine.path_is_writable_in_active_project(dir) do return false
	if !os.is_dir(dir) {
		if err := os.make_directory_all(dir); err != nil {
			return false
		}
	}
	return true
}

// Returns a list of all saved .mhskel file basenames in assets/skeleton_edits.
skeleton_edits_list_files :: proc(allocator := context.temp_allocator) -> [dynamic]string {
	res := make([dynamic]string, allocator)
	dir := _skeleton_edits_dir(context.temp_allocator)
	if !os.is_dir(dir) do return res

	handle, err := os.open(dir)
	if err != nil do return res
	defer os.close(handle)

	entries, rerr := os.read_dir(handle, -1, context.temp_allocator)
	if rerr != nil do return res
	defer os.file_info_slice_delete(entries, context.temp_allocator)

	for entry in entries {
		if strings.has_suffix(entry.name, SKEL_EDITS_EXT) {
			name := entry.name[:len(entry.name) - len(SKEL_EDITS_EXT)]
			append(&res, strings.clone(name, allocator))
		}
	}
	return res
}

@(private = "file")
_skel_is_safe_preset_name :: proc(name: string) -> bool {
	if len(name) == 0 || name == "." || name == ".." do return false
	if strings.contains(name, "..") do return false
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '/' || c == '\\' || c == ':' || c == 0 do return false
	}
	return true
}

@(private = "file")
_skel_f32_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private = "file")
_skel_vec3_finite :: proc(v: [3]f32) -> bool {
	return _skel_f32_finite(v.x) && _skel_f32_finite(v.y) && _skel_f32_finite(v.z)
}

@(private = "file")
_skel_vec4_finite :: proc(v: [4]f32) -> bool {
	return _skel_f32_finite(v.x) && _skel_f32_finite(v.y) && _skel_f32_finite(v.z) && _skel_f32_finite(v.w)
}

// Saves all current bone transforms, custom bones, and skin weights to assets/skeleton_edits/<preset_name>.mhskel
skeleton_edits_save_to_file :: proc(adm: ^crig.ArmatureDeformedMesh, preset_name: string) -> (path: string, count: int, ok: bool) {
	if adm == nil do return "", 0, false
	w := engine.ctx_world()
	if w == nil do return "", 0, false

	cleaned := strings.trim_space(preset_name)
	if !_skel_is_safe_preset_name(cleaned) do return "", 0, false

	ensure_skeleton_edits_dir()

	owner_h := engine.Transform_Handle(adm.owner)
	mesh_name := "Mesh"
	if bt := engine.pool_get(&w.transforms, engine.Handle(owner_h)); bt != nil {
		mesh_name = bt.name
	}

	custom_bones    := make([dynamic]Skeleton_Custom_Bone_Bin, context.temp_allocator)
	bone_transforms := make([dynamic]Skeleton_Bone_Transform_Bin, context.temp_allocator)
	custom_weights  := make([dynamic]Skeleton_Skin_Vertex_Bin, context.temp_allocator)

	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = owner_h

	// 1. Record Custom Bones
	for cname in adm.custom_joint_names {
		bone_h, found := _find_bone_in_adm_hierarchy(search_root, owner_h, cname)
		if found && bone_h != {} && engine.pool_valid(&w.transforms, engine.Handle(bone_h)) {
			bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
			parent_name := ""
			if bt.parent.handle != {} {
				if pt := engine.pool_get(&w.transforms, bt.parent.handle); pt != nil {
					parent_name = pt.name
				}
			}
			cbd: Skeleton_Custom_Bone_Bin
			cbd.name_len        = _pack_fixed_name(&cbd.name_buf, cname)
			cbd.parent_name_len = _pack_fixed_name(&cbd.parent_name_buf, parent_name)
			cbd.local_pos       = bt.position
			cbd.local_rot       = bt.rotation
			cbd.local_scale     = bt.scale

			_, sb := engine.transform_get_comp(bone_h, crig.SpringBone)
			if sb != nil {
				cbd.has_spring_bone  = 1
				cbd.spring_stiffness = sb.stiffness
				cbd.spring_damping   = sb.damping
				cbd.spring_gravity   = sb.gravity
				cbd.spring_drag      = sb.drag
				cbd.spring_max_angle = sb.max_angle_deg
				cbd.spring_bone_len  = sb.bone_length
				cbd.spring_axis      = sb.forward_axis
			}
			append(&custom_bones, cbd)
		}
	}

	// 2. Record All Bone Transforms
	for j in adm.joints {
		if j != {} && engine.pool_valid(&w.transforms, engine.Handle(j)) {
			bt := engine.pool_get(&w.transforms, engine.Handle(j))
			parent_name := ""
			if bt.parent.handle != {} {
				if pt := engine.pool_get(&w.transforms, bt.parent.handle); pt != nil {
					parent_name = pt.name
				}
			}
			btd: Skeleton_Bone_Transform_Bin
			btd.name_len        = _pack_fixed_name(&btd.name_buf, bt.name)
			btd.parent_name_len = _pack_fixed_name(&btd.parent_name_buf, parent_name)
			btd.local_pos       = bt.position
			btd.local_rot       = bt.rotation
			btd.local_scale     = bt.scale
			append(&bone_transforms, btd)
		}
	}

	// 3. Record Custom Weights (if any)
	mesh_guid, mesh_part, has_ref := crig.armature_resolve_mesh_ref(adm)
	if has_ref {
		mesh, mok := engine.mesh_load(mesh_guid, mesh_part)
		if mok && mesh != nil && len(adm.custom_skin) == len(mesh.bind_vertices) && len(mesh.skin) >= len(adm.custom_skin) {
			for i in 0 ..< len(adm.custom_skin) {
				c_sv := adm.custom_skin[i]
				m_sv := mesh.skin[i]
				if c_sv.joints != m_sv.joints || c_sv.weights != m_sv.weights {
					append(&custom_weights, Skeleton_Skin_Vertex_Bin{
						idx     = u32(i),
						joints  = c_sv.joints,
						weights = c_sv.weights,
					})
				}
			}
		}
	}

	// 4. Write contiguous flat binary buffer directly to disk
	hdr: Skeleton_Edits_Bin_Header
	hdr.magic                = SKEL_BINARY_MAGIC
	hdr.version              = SKEL_BINARY_VER
	hdr.mesh_name_len        = _pack_fixed_name(&hdr.mesh_name_buf, mesh_name)
	hdr.custom_bone_count    = u32(len(custom_bones))
	hdr.bone_transform_count = u32(len(bone_transforms))
	hdr.skin_vertex_count    = u32(len(custom_weights))

	hdr_bytes  := mem.ptr_to_bytes(&hdr)
	cb_bytes   := mem.slice_to_bytes(custom_bones[:])
	bt_bytes   := mem.slice_to_bytes(bone_transforms[:])
	sv_bytes   := mem.slice_to_bytes(custom_weights[:])
	total_size := len(hdr_bytes) + len(cb_bytes) + len(bt_bytes) + len(sv_bytes)

	buf := make([]u8, total_size, context.temp_allocator)
	offset := 0
	copy(buf[offset:], hdr_bytes); offset += len(hdr_bytes)
	copy(buf[offset:], cb_bytes);  offset += len(cb_bytes)
	copy(buf[offset:], bt_bytes);  offset += len(bt_bytes)
	copy(buf[offset:], sv_bytes)

	dir := _skeleton_edits_dir(context.temp_allocator)
	out_path := fmt.tprintf("%s/%s%s", dir, cleaned, SKEL_EDITS_EXT)
	if !engine.path_is_writable_in_active_project(out_path) {
		return "", 0, false
	}
	if !engine.os_write_file_atomic(out_path, buf) {
		return "", 0, false
	}

	return out_path, len(bone_transforms), true
}

// Loads bone transforms, custom bones, and weights from assets/skeleton_edits/<preset_name>.mhskel
skeleton_edits_load_from_file :: proc(adm: ^crig.ArmatureDeformedMesh, preset_name: string) -> (bone_count: int, custom_count: int, ok: bool) {
	if adm == nil do return 0, 0, false
	w := engine.ctx_world()
	if w == nil do return 0, 0, false

	cleaned := strings.trim_space(preset_name)
	if !_skel_is_safe_preset_name(cleaned) do return 0, 0, false

	dir := _skeleton_edits_dir(context.temp_allocator)
	in_path := fmt.tprintf("%s/%s%s", dir, cleaned, SKEL_EDITS_EXT)
	data, rerr := os.read_entire_file(in_path, context.temp_allocator)
	if rerr != nil || len(data) < size_of(Skeleton_Edits_Bin_Header) {
		return 0, 0, false
	}

	hdr := (^Skeleton_Edits_Bin_Header)(raw_data(data))
	if hdr.magic != SKEL_BINARY_MAGIC || hdr.version != SKEL_BINARY_VER {
		return 0, 0, false
	}

	cb_u64 := u64(hdr.custom_bone_count) * u64(size_of(Skeleton_Custom_Bone_Bin))
	bt_u64 := u64(hdr.bone_transform_count) * u64(size_of(Skeleton_Bone_Transform_Bin))
	sv_u64 := u64(hdr.skin_vertex_count) * u64(size_of(Skeleton_Skin_Vertex_Bin))
	hdr_u64 := u64(size_of(Skeleton_Edits_Bin_Header))
	data_u64 := u64(len(data))
	if cb_u64 > data_u64 || bt_u64 > data_u64 - cb_u64 || sv_u64 > data_u64 - cb_u64 - bt_u64 ||
	   hdr_u64 + cb_u64 + bt_u64 + sv_u64 > data_u64 {
		return 0, 0, false
	}
	cb_size := int(cb_u64)
	bt_size := int(bt_u64)

	offset := size_of(Skeleton_Edits_Bin_Header)
	custom_bones := slice.from_ptr((^Skeleton_Custom_Bone_Bin)(raw_data(data[offset:])), int(hdr.custom_bone_count)) if hdr.custom_bone_count > 0 else nil
	offset += cb_size
	bone_transforms := slice.from_ptr((^Skeleton_Bone_Transform_Bin)(raw_data(data[offset:])), int(hdr.bone_transform_count)) if hdr.bone_transform_count > 0 else nil
	offset += bt_size
	custom_weights := slice.from_ptr((^Skeleton_Skin_Vertex_Bin)(raw_data(data[offset:])), int(hdr.skin_vertex_count)) if hdr.skin_vertex_count > 0 else nil

	owner_h := engine.Transform_Handle(adm.owner)
	search_root := engine.Transform_Handle(adm.root_bone.handle)
	if search_root == {} do search_root = owner_h

	// 1. Restore / Spawn Custom Bones
	loaded_custom := 0
	for &cbd in custom_bones {
		cname := _unpack_fixed_name(&cbd.name_buf, cbd.name_len)
		pname := _unpack_fixed_name(&cbd.parent_name_buf, cbd.parent_name_len)
		bone_h, found := _find_bone_in_adm_hierarchy(search_root, owner_h, cname)
		if !found || bone_h == {} {
			parent_h, p_found := _find_bone_in_adm_hierarchy(search_root, owner_h, pname)
			if !p_found || parent_h == {} do parent_h = search_root
			new_h, sok := crig.armature_add_child_bone(adm, parent_h, cname, cbd.local_pos)
			if sok {
				bone_h = new_h
				loaded_custom += 1
			}
		} else {
			loaded_custom += 1
		}

		if bone_h != {} && engine.pool_valid(&w.transforms, engine.Handle(bone_h)) {
			bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
			if bt != nil {
				if _skel_vec3_finite(cbd.local_pos) do bt.position = cbd.local_pos
				bt.rotation = crig.safe_quat(cbd.local_rot)
				if _skel_vec3_finite(cbd.local_scale) do bt.scale = cbd.local_scale
			}
			if cbd.has_spring_bone != 0 {
				_, sb := engine.transform_get_comp(bone_h, crig.SpringBone)
				if sb == nil {
					_, raw := engine.transform_add_comp(bone_h, .SpringBone)
					sb = cast(^crig.SpringBone)raw
				}
				if sb != nil {
					if _skel_f32_finite(cbd.spring_stiffness) do sb.stiffness     = clamp(cbd.spring_stiffness, 0, 10000)
					if _skel_f32_finite(cbd.spring_damping)   do sb.damping       = clamp(cbd.spring_damping, 0, 1000)
					if _skel_vec3_finite(cbd.spring_gravity)  do sb.gravity       = cbd.spring_gravity
					if _skel_f32_finite(cbd.spring_drag)      do sb.drag          = clamp(cbd.spring_drag, 0, 1000)
					if _skel_f32_finite(cbd.spring_max_angle) do sb.max_angle_deg = clamp(cbd.spring_max_angle, 5, 85)
					if _skel_f32_finite(cbd.spring_bone_len) && cbd.spring_bone_len > 1e-4 do sb.bone_length = cbd.spring_bone_len
					if _skel_vec3_finite(cbd.spring_axis)     do sb.forward_axis  = crig.safe_normalize(cbd.spring_axis, {0, 0, 1})
				}
			}
		}
	}

	// 2. Restore Bone Transforms
	loaded_bones := 0
	for &btd in bone_transforms {
		bname := _unpack_fixed_name(&btd.name_buf, btd.name_len)
		bone_h, found := _find_bone_in_adm_hierarchy(search_root, owner_h, bname)
		if found && bone_h != {} && engine.pool_valid(&w.transforms, engine.Handle(bone_h)) {
			bt := engine.pool_get(&w.transforms, engine.Handle(bone_h))
			if bt != nil {
				if _skel_vec3_finite(btd.local_pos) do bt.position = btd.local_pos
				bt.rotation = crig.safe_quat(btd.local_rot)
				if _skel_vec3_finite(btd.local_scale) do bt.scale = btd.local_scale
				loaded_bones += 1
			}
		}
	}

	// 3. Restore Custom Weights (resolving both explicit `adm.mesh` and `MeshFilter` fallback).
	//    Always reset prior `custom_skin` state back to the bind mesh skin before applying sparse overrides
	//    so switching presets or loading a clean preset never leaks stale edits from earlier presets!
	mesh_guid, mesh_part, has_ref := crig.armature_resolve_mesh_ref(adm)
	if len(custom_weights) == 0 {
		clear(&adm.custom_skin)
	} else if has_ref {
		mesh, mok := engine.mesh_load(mesh_guid, mesh_part)
		if mok && mesh != nil {
			if adm.custom_skin == nil do adm.custom_skin = make([dynamic]engine.Mesh_Skin_Vertex, runtime.default_allocator())
			resize(&adm.custom_skin, len(mesh.bind_vertices))
			copy_n := min(len(adm.custom_skin), len(mesh.skin))
			if copy_n > 0 do copy(adm.custom_skin[:copy_n], mesh.skin[:copy_n])
			for ci in copy_n ..< len(adm.custom_skin) do adm.custom_skin[ci] = {}
			max_joints := max(len(adm.joints), len(mesh.joint_names) + len(adm.custom_joint_names))
			for &wd in custom_weights {
				idx := int(wd.idx)
				if idx < 0 || idx >= len(adm.custom_skin) do continue
				if !_skel_vec4_finite(wd.weights) do continue
				joints_ok := max_joints > 0
				if joints_ok {
					for j in wd.joints {
						if int(j) >= max_joints {
							joints_ok = false
							break
						}
					}
				}
				if !joints_ok do continue
				adm.custom_skin[idx].joints  = wd.joints
				adm.custom_skin[idx].weights = wd.weights
			}
		}
	}

	// 4. Update rest poses for all custom bones so no polygon jumping occurs!
	crig.armature_set_all_custom_bones_rest_pose(adm)
	crig.armature_mark_skin_dirty(adm)
	if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true

	return loaded_bones, loaded_custom, true
}

// Deletes a save file from assets/skeleton_edits/<preset_name>.mhskel
skeleton_edits_delete_file :: proc(preset_name: string) -> bool {
	cleaned := strings.trim_space(preset_name)
	if !_skel_is_safe_preset_name(cleaned) do return false

	dir := _skeleton_edits_dir(context.temp_allocator)
	path := fmt.tprintf("%s/%s%s", dir, cleaned, SKEL_EDITS_EXT)
	if !engine.path_is_writable_in_active_project(path) do return false
	if !os.exists(path) do return false

	if os.remove(path) != nil do return false
	meta := fmt.tprintf("%s.meta", path)
	if os.exists(meta) do _ = os.remove(meta)
	return true
}

@(private = "file")
_find_bone_in_adm_hierarchy :: proc(search_root, owner_h: engine.Transform_Handle, name: string) -> (engine.Transform_Handle, bool) {
	w := engine.ctx_world()
	if w == nil do return {}, false

	_find_recursive :: proc(h: engine.Transform_Handle, target: string, w: ^engine.World) -> (engine.Transform_Handle, bool) {
		if h == {} || !engine.pool_valid(&w.transforms, engine.Handle(h)) do return {}, false
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do return {}, false
		if strings.equal_fold(t.name, target) do return h, true
		for c in t.children {
			if pool_c := engine.Transform_Handle(c.handle); pool_c != {} {
				if res, ok := _find_recursive(pool_c, target, w); ok do return res, true
			}
		}
		return {}, false
	}

	if h, ok := _find_recursive(search_root, name, w); ok do return h, true
	if search_root != owner_h {
		if h, ok := _find_recursive(owner_h, name, w); ok do return h, true
	}
	return {}, false
}
