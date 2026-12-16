package motion

import "core:encoding/uuid"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "haati:engine"
import "haati:engine/gfx"

// Zero-allocation blend parameter entry stored inline per MotionPlayer.
Motion_Blend_Param :: struct {
	name_buf: [64]u8,
	name_len: u8,
	value:    f32,
}

@(component={menu="Animation/MotionPlayer", ref_tags="Output"})
@(typ_guid={guid = "c31e94a7-2d84-4b61-8f52-91a3c7e04d28"})
MotionPlayer :: struct {
	using base: engine.CompData,

	clip:                 engine.Asset_GUID `ext:"motion"`,
	playing:              bool,
	play_automatically:   bool,
	speed:                f32,
	sync_bone_transforms: bool,
	// Heap-owned proc name (always mutate via `motion_player_set_rig_eval_proc`).
	rig_eval_proc:        string `inspect:"-"`,
	blend_params:         [dynamic]Motion_Blend_Param `inspect:"-"`,

	// Runtime state (not serialized / not shown in inspector)
	time:                 f32 `json:"-" inspect:"-"`,
	prev_time:            f32 `json:"-" inspect:"-"`,
	ping_pong_dir:        i8 `json:"-" inspect:"-"`,
	blend_weight:         f32 `json:"-" inspect:"-"`,
	blend_fade_dur:       f32 `json:"-" inspect:"-"`,
	blend_time:           f32 `json:"-" inspect:"-"`,
	blend_prev_time:      f32 `json:"-" inspect:"-"`,
	blend_ping_pong_dir:  i8 `json:"-" inspect:"-"`,
	active_blend_clip:    engine.Asset_GUID `json:"-" inspect:"-"`,
	rig_eval_user_data:   rawptr `json:"-" inspect:"-"`,
	last_rig_fn:          Motion_Rig_Eval_Proc `json:"-" inspect:"-"`,
	rig_eval_ctx:         Motion_Rig_Eval_Ctx `json:"-" inspect:"-"`,

	runtime_pose:         Pose_SOA_Storage `json:"-" inspect:"-"`,
	blend_pose:           Pose_SOA_Storage `json:"-" inspect:"-"`,
	control_frame:        Control_Frame `json:"-" inspect:"-"`,
	blend_control_frame:  Control_Frame `json:"-" inspect:"-"`,
	residual_rot:         [dynamic][4]f32 `json:"-" inspect:"-"`,
	residual_mask:        [dynamic]u8 `json:"-" inspect:"-"`,
	blend_residual_rot:   [dynamic][4]f32 `json:"-" inspect:"-"`,
	blend_residual_mask:  [dynamic]u8 `json:"-" inspect:"-"`,
	world_mats:           [dynamic]matrix[4, 4]f32 `json:"-" inspect:"-"`,
	palette:              [dynamic]matrix[4, 4]f32 `json:"-" inspect:"-"`,

	bound_mesh_guid:      engine.Asset_GUID `json:"-" inspect:"-"`,
	bound_mesh_part:      i32 `json:"-" inspect:"-"`,
	bound_clip_guid:      engine.Asset_GUID `json:"-" inspect:"-"`,
	bound_blend_guid:     engine.Asset_GUID `json:"-" inspect:"-"`,
	cpu_skel:             engine.Skeleton_Data `json:"-" inspect:"-"`,
	cpu_joint_names:      []string `json:"-" inspect:"-"`,
	cpu_inverse_binds:    []matrix[4, 4]f32 `json:"-" inspect:"-"`,
	cpu_skel_guid:        engine.Asset_GUID `json:"-" inspect:"-"`,
	cpu_skel_part:        i32 `json:"-" inspect:"-"`,
	cpu_skel_loaded:      bool `json:"-" inspect:"-"`,
	track_binding:        [dynamic]i16 `json:"-" inspect:"-"`,
	track_hints:          [dynamic]u32 `json:"-" inspect:"-"`,
	blend_binding:        [dynamic]i16 `json:"-" inspect:"-"`,
	blend_hints:          [dynamic]u32 `json:"-" inspect:"-"`,
	fired_events:         [dynamic]Motion_Event_Desc `json:"-" inspect:"-"`,
	bone_handles:         [dynamic]engine.Transform_Handle `json:"-" inspect:"-"`,
	bone_map_built:       bool `json:"-" inspect:"-"`,
	auto_started:         bool `json:"-" inspect:"-"`,
	has_posed:            bool `json:"-" inspect:"-"`,
}

@(private = "file")
_free_cpu_skeleton :: proc(mp: ^MotionPlayer) {
	if mp == nil || !mp.cpu_skel_loaded do return
	for jn in mp.cpu_joint_names do delete(jn)
	delete(mp.cpu_joint_names)
	delete(mp.cpu_inverse_binds)
	engine.skeleton_data_destroy(&mp.cpu_skel, context.allocator)
	mp.cpu_joint_names = nil
	mp.cpu_inverse_binds = nil
	mp.cpu_skel = {}
	mp.cpu_skel_guid = {}
	mp.cpu_skel_part = 0
	mp.cpu_skel_loaded = false
}

cleanup_MotionPlayer :: proc(mp: ^MotionPlayer) {
	if mp == nil do return
	if len(mp.rig_eval_proc) > 0 {
		delete(mp.rig_eval_proc)
		mp.rig_eval_proc = ""
	}
	_free_cpu_skeleton(mp)
	pose_soa_storage_destroy(&mp.runtime_pose)
	pose_soa_storage_destroy(&mp.blend_pose)
	delete(mp.residual_rot)
	delete(mp.residual_mask)
	delete(mp.blend_residual_rot)
	delete(mp.blend_residual_mask)
	delete(mp.world_mats)
	delete(mp.palette)
	delete(mp.track_binding)
	delete(mp.track_hints)
	delete(mp.blend_binding)
	delete(mp.blend_hints)
	delete(mp.blend_params)
	delete(mp.fired_events)
	delete(mp.bone_handles)
	engine.comp_zero(mp)
}

reset_MotionPlayer :: proc(mp: ^MotionPlayer) {
	if mp == nil do return
	cleanup_MotionPlayer(mp)
	mp.speed = 1.0
	mp.play_automatically = true
	mp.prev_time = -1e-5
	mp.ping_pong_dir = 1
	mp.blend_prev_time = -1e-5
	mp.blend_ping_pong_dir = 1
	mp.control_frame = control_frame_default()
	mp.blend_control_frame = control_frame_default()
	mp.rig_eval_ctx = Motion_Rig_Eval_Ctx{
		ctx_magic = MOTION_RIG_CTX_MAGIC,
	}
}

on_destroy_MotionPlayer :: proc(mp: ^MotionPlayer) {
	cleanup_MotionPlayer(mp)
}

motion_player_set_rig_eval_proc :: proc(mp: ^MotionPlayer, name: string) {
	if mp == nil do return
	if mp.rig_eval_proc == name do return
	if len(mp.rig_eval_proc) > 0 {
		delete(mp.rig_eval_proc)
		mp.rig_eval_proc = ""
	}
	if len(name) > 0 {
		mp.rig_eval_proc = strings.clone(name, context.allocator)
	}
	mp.rig_eval_ctx.state_buf = {}
	mp.rig_eval_ctx.state_owner_hash = 0
	mp.last_rig_fn = nil
}

// Returns true when `owner` has an active, enabled MotionPlayer currently driving
// (or holding a posed `.Clamp` frame of) a clip or Body Harmonics `rig_eval_proc`.
motion_player_is_actively_driving :: proc(owner: engine.Transform_Handle) -> bool {
	if owner == {} do return false
	_, mp := engine.transform_get_comp(owner, MotionPlayer)
	if mp == nil || !mp.enabled || !engine.transform_active_in_hierarchy(owner) do return false
	if mp.has_posed do return true
	if !mp.playing do return false
	if !engine.asset_guid_is_empty(mp.clip) do return true
	return len(mp.rig_eval_proc) > 0 && motion_find_rig_eval_proc(mp.rig_eval_proc) != nil
}

motion_player_play :: proc(mp: ^MotionPlayer, clip_guid: engine.Asset_GUID, fade_sec: f32 = 0) {
	if mp == nil || engine.asset_guid_is_empty(clip_guid) do return
	mp.auto_started = true
	if fade_sec <= 1e-4 || !mp.playing || engine.asset_guid_is_empty(mp.clip) || mp.clip == clip_guid {
		mp.clip = clip_guid
		mp.active_blend_clip = {}
		mp.blend_fade_dur = 0
		mp.blend_weight = 0
		mp.blend_time = 0
		mp.blend_prev_time = -1e-5
		mp.blend_ping_pong_dir = 1
		mp.time = 0
		mp.prev_time = -1e-5
		mp.ping_pong_dir = 1
		mp.playing = true
		return
	}
	mp.active_blend_clip = clip_guid
	mp.blend_time = 0
	mp.blend_prev_time = -1e-5
	mp.blend_ping_pong_dir = 1
	mp.blend_fade_dur = fade_sec
	mp.blend_weight = 0
	mp.playing = true
}

@(private = "package")
_find_mesh_filter_in_subtree :: proc(w: ^engine.World, root: engine.Transform_Handle) -> (mf: ^engine.MeshFilter, mf_owner: engine.Transform_Handle) {
	if w == nil || root == {} do return nil, {}
	if _, direct := engine.transform_get_comp(root, engine.MeshFilter); direct != nil && !engine.asset_guid_is_empty(direct.mesh.guid) {
		return direct, root
	}
	t := engine.pool_get(&w.transforms, engine.Handle(root))
	if t == nil do return nil, {}
	for ch in t.children {
		found, found_owner := _find_mesh_filter_in_subtree(w, engine.Transform_Handle(ch.handle))
		if found != nil do return found, found_owner
	}
	return nil, {}
}

motion_player_play_by_ref :: proc(mp: ^MotionPlayer, clip_or_state: string, fade_sec: f32 = 0) -> bool {
	if mp == nil || len(clip_or_state) == 0 do return false
	trimmed := strings.trim_space(clip_or_state)
	if len(trimmed) == 0 do return false

	if parsed, err := uuid.read(trimmed); err == nil {
		guid := engine.Asset_GUID(parsed)
		if !engine.asset_guid_is_empty(guid) {
			motion_player_play(mp, guid, fade_sec)
			return true
		}
	}

	if guid, ok := engine.asset_db_lookup_guid_any(trimmed); ok && !engine.asset_guid_is_empty(guid) {
		motion_player_play(mp, guid, fade_sec)
		return true
	}

	// Fall back to resolving embedded clip names on the attached model's MeshFilter.
	w := engine.ctx_world()
	if mf, _ := _find_mesh_filter_in_subtree(w, mp.owner); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
		for mc in engine.mesh_clips(mf.mesh.guid) {
			if !mc.orphan && mc.name == trimmed && !engine.asset_guid_is_empty(mc.guid) {
				motion_player_play(mp, mc.guid, fade_sec)
				return true
			}
		}
	}

	return false
}

motion_player_stop :: proc(mp: ^MotionPlayer) {
	if mp == nil do return
	mp.playing = false
	mp.has_posed = false
	mp.auto_started = true
	mp.active_blend_clip = {}
	mp.blend_weight = 0
	mp.blend_fade_dur = 0
}

motion_player_set_speed :: proc(mp: ^MotionPlayer, speed: f32) {
	if mp == nil do return
	if math.is_nan(speed) || math.is_inf(speed, 0) do return
	mp.speed = speed
}

motion_player_set_blend_param :: proc(mp: ^MotionPlayer, name: string, value: f32) -> bool {
	if mp == nil || len(name) == 0 || len(name) > len(Motion_Blend_Param{}.name_buf) do return false
	if math.is_nan(value) || math.is_inf(value, 0) do return false
	for &p in mp.blend_params {
		if string(p.name_buf[:p.name_len]) == name {
			p.value = value
			return true
		}
	}
	entry := Motion_Blend_Param{
		name_len = u8(len(name)),
		value    = value,
	}
	copy(entry.name_buf[:len(name)], transmute([]u8)name)
	append(&mp.blend_params, entry)
	return true
}

motion_player_get_blend_param :: proc(mp: ^MotionPlayer, name: string) -> (f32, bool) {
	if mp == nil || len(name) == 0 do return 0, false
	for &p in mp.blend_params {
		if string(p.name_buf[:p.name_len]) == name {
			return p.value, true
		}
	}
	return 0, false
}

Armature_Target_Resolver_Proc :: proc(w: ^engine.World, node: engine.Transform_Handle) -> (mesh_guid: engine.Asset_GUID, part: i32, root_bone: engine.Transform_Handle, ok: bool)
Armature_Invalidate_Proc      :: proc(w: ^engine.World, owner: engine.Transform_Handle)

@(private = "file") _armature_resolver:    Armature_Target_Resolver_Proc
@(private = "file") _armature_invalidator: Armature_Invalidate_Proc

motion_register_armature_hooks :: proc(resolver: Armature_Target_Resolver_Proc, invalidator: Armature_Invalidate_Proc) {
	_armature_resolver    = resolver
	_armature_invalidator = invalidator
}

motion_invalidate_armature_owner :: proc(w: ^engine.World, owner: engine.Transform_Handle) {
	if _armature_invalidator != nil && w != nil && owner != {} {
		_armature_invalidator(w, owner)
	}
}

@(private = "file")
_SMR_Target :: struct {
	smr:         ^engine.SkinnedMeshRenderer,
	smr_owner:   engine.Transform_Handle,
	mesh_guid:   engine.Asset_GUID,
	mesh_part:   i32,
	joint_count: int,
	root_bone:   engine.Transform_Handle,
	is_armature: bool,
}

@(private = "file")
_collect_target_smrs_rec :: proc(
	w:    ^engine.World,
	node: engine.Transform_Handle,
	out:  ^[dynamic]_SMR_Target,
) {
	if w == nil || node == {} || out == nil do return
	t := engine.pool_get(&w.transforms, engine.Handle(node))
	if t == nil || !t.is_active do return

	found_on_node := false
	_, cand_mf := engine.transform_get_comp(node, engine.MeshFilter)
	if cand_mf != nil && !engine.asset_guid_is_empty(cand_mf.mesh.guid) {
		if part, part_ok := engine.mesh_filter_part(cand_mf); part_ok {
			_, cand_smr := engine.transform_get_comp(node, engine.SkinnedMeshRenderer)
			if cand_smr == nil || cand_smr.enabled {
				if gfx.device() != nil {
					if loaded, loaded_ok := engine.mesh_load(cand_mf.mesh.guid, part); loaded_ok && loaded != nil && len(loaded.skeleton.parent_indices) > 0 && len(loaded.inverse_binds) > 0 {
						append(out, _SMR_Target{
							smr         = cand_smr,
							smr_owner   = node,
							mesh_guid   = cand_mf.mesh.guid,
							mesh_part   = part,
							joint_count = len(loaded.skeleton.parent_indices),
						})
						found_on_node = true
					}
				} else {
					_, ib_h, skel_h, skel_ok := engine.mesh_load_skeleton(cand_mf.mesh.guid, part, context.temp_allocator)
					if skel_ok && len(skel_h.parent_indices) > 0 && len(ib_h) > 0 {
						append(out, _SMR_Target{
							smr         = cand_smr,
							smr_owner   = node,
							mesh_guid   = cand_mf.mesh.guid,
							mesh_part   = part,
							joint_count = len(skel_h.parent_indices),
						})
						found_on_node = true
					}
				}
			}
		}
	}

	// Support drag-dropped `.glb`/`.gltf` rigged characters driven by `ArmatureDeformedMesh` (no `MeshFilter`/`SkinnedMeshRenderer`).
	if !found_on_node && _armature_resolver != nil {
		if ag, ap, aroot, aok := _armature_resolver(w, node); aok && !engine.asset_guid_is_empty(ag) {
			jcnt := 0
			if gfx.device() != nil {
				if loaded, loaded_ok := engine.mesh_load(ag, ap); loaded_ok && loaded != nil && len(loaded.skeleton.parent_indices) > 0 && len(loaded.inverse_binds) > 0 {
					jcnt = len(loaded.skeleton.parent_indices)
				}
			} else {
				_, ib_h, skel_h, skel_ok := engine.mesh_load_skeleton(ag, ap, context.temp_allocator)
				if skel_ok && len(skel_h.parent_indices) > 0 && len(ib_h) > 0 {
					jcnt = len(skel_h.parent_indices)
				}
			}
			if jcnt > 0 {
				append(out, _SMR_Target{
					smr         = nil,
					smr_owner   = node,
					mesh_guid   = ag,
					mesh_part   = ap,
					joint_count = jcnt,
					root_bone   = aroot,
					is_armature = true,
				})
			}
		}
	}

	for ch in t.children {
		_collect_target_smrs_rec(w, engine.Transform_Handle(ch.handle), out)
	}
}

@(private = "file")
_collect_target_smrs :: proc(
	w:    ^engine.World,
	node: engine.Transform_Handle,
	out:  ^[dynamic]_SMR_Target,
) {
	start := len(out)
	_collect_target_smrs_rec(w, node, out)
	// Promote the SMR with the richest skeleton to primary (`out[start]`) so full-body rigs
	// win over subset clothing/hair meshes regardless of scene tree DFS order.
	best := start
	for i in start + 1 ..< len(out) {
		if out[i].joint_count > out[best].joint_count {
			best = i
		}
	}
	if best != start {
		out[start], out[best] = out[best], out[start]
	}
}

@(private = "file")
_ensure_cpu_skeleton :: proc(mp: ^MotionPlayer, guid: engine.Asset_GUID, part: i32) -> bool {
	if mp == nil || engine.asset_guid_is_empty(guid) do return false
	if mp.cpu_skel_loaded && mp.cpu_skel_guid == guid && mp.cpu_skel_part == part {
		return len(mp.cpu_skel.parent_indices) > 0 && len(mp.cpu_inverse_binds) > 0
	}
	_free_cpu_skeleton(mp)
	jn, ib, skel, ok := engine.mesh_load_skeleton(guid, part, context.allocator)
	if !ok || len(skel.parent_indices) == 0 || len(ib) == 0 {
		for n in jn do delete(n)
		delete(jn)
		delete(ib)
		engine.skeleton_data_destroy(&skel, context.allocator)
		return false
	}
	mp.cpu_joint_names = jn
	mp.cpu_inverse_binds = ib
	mp.cpu_skel = skel
	mp.cpu_skel_guid = guid
	mp.cpu_skel_part = part
	mp.cpu_skel_loaded = true
	return true
}

@(private = "file")
_populate_bone_name_map :: proc(w: ^engine.World, h: engine.Transform_Handle, out_exact, out_norm: ^map[string]engine.Transform_Handle) {
	t := engine.pool_get(&w.transforms, engine.Handle(h))
	if t == nil do return
	if len(t.name) > 0 {
		if t.name not_in out_exact^ do out_exact^[t.name] = h
		norm := engine.mesh_normalize_bone_name(t.name, context.temp_allocator)
		if len(norm) > 0 && (norm not_in out_norm^) do out_norm^[norm] = h
	}
	for ch in t.children {
		_populate_bone_name_map(w, engine.Transform_Handle(ch.handle), out_exact, out_norm)
	}
}

@(private = "file")
_sync_pose_to_scene_bones :: proc(
	w:             ^engine.World,
	owner:         engine.Transform_Handle,
	bone_handles:  []engine.Transform_Handle,
	skel:          ^engine.Skeleton_Data,
	pose:          Pose_SOA,
	root_world:    matrix[4, 4]f32,
	world_mats:    []matrix[4, 4]f32,
) {
	j_count := min(len(bone_handles), pose.joint_count)
	if w == nil || j_count == 0 do return
	use_topo := skel != nil && len(skel.topo_order) == j_count
	for step in 0 ..< j_count {
		ji := int(skel.topo_order[step]) if use_topo else step
		if ji < 0 || ji >= j_count do continue
		bh := bone_handles[ji]
		if bh == {} || bh == owner do continue
		t := engine.pool_get(&w.transforms, engine.Handle(bh))
		if t == nil do continue

		p_idx := int(skel.parent_indices[ji]) if (skel != nil && ji < len(skel.parent_indices)) else -1
		expected_parent := owner if p_idx < 0 else (bone_handles[p_idx] if p_idx < len(bone_handles) else engine.Transform_Handle{})
		scene_parent := engine.Transform_Handle(t.parent.handle)

		is_folded_parent := (p_idx < 0 && scene_parent != owner) ||
			(p_idx >= 0 && (expected_parent == {} || scene_parent != expected_parent))
		if !is_folded_parent {
			t.position = pose.pos[ji]
			t.rotation = pose.rot[ji]
			t.scale = pose.scale[ji]
		} else {
			// Scene bone sits under an intermediate non-joint node (e.g. `Armature` with 0.01 scale / 90deg X)
			// or an unmapped skeleton parent whose transform was already folded into `RIGMESH3` rest/runtime space.
			// Convert desired world matrix into `scene_parent` local space so the intermediate transform is never double-applied.
			desired_w := world_mats[ji] if ji < len(world_mats) else (root_world * engine.trs_matrix(pose.pos[ji], pose.rot[ji], pose.scale[ji]))
			if scene_parent != {} && engine.pool_valid(&w.transforms, engine.Handle(scene_parent)) {
				ptw := engine.transform_world(scene_parent)
				pw := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
				if abs(linalg.determinant(pw)) > 1e-12 {
					t.position, t.rotation, t.scale = engine.trs_decompose(linalg.matrix4_inverse(pw) * desired_w)
				} else {
					t.position, t.rotation, t.scale = engine.trs_decompose(desired_w)
				}
			} else {
				t.position, t.rotation, t.scale = engine.trs_decompose(desired_w)
			}
		}
		engine.wg_mark_transform_dirty(engine.Handle(bh))
	}
}

@(private = "file")
_sync_bone_transforms :: proc(
	w:           ^engine.World,
	mp:          ^MotionPlayer,
	smr:         ^engine.SkinnedMeshRenderer,
	skel:        ^engine.Skeleton_Data,
	joint_names: []string,
	root_world:  matrix[4, 4]f32,
	world_mats:  []matrix[4, 4]f32,
	root_override: engine.Transform_Handle = {},
) {
	if w == nil || mp == nil do return
	j_count := min(len(joint_names), mp.runtime_pose.pos != nil ? len(mp.runtime_pose.pos) : 0)
	if j_count == 0 do return

	need_rebuild := !mp.bone_map_built || len(mp.bone_handles) != j_count
	if !need_rebuild {
		for bh in mp.bone_handles {
			if bh == {} do continue
			if !engine.pool_valid(&w.transforms, engine.Handle(bh)) {
				need_rebuild = true
				break
			}
		}
	}

	if need_rebuild {
		root := root_override if root_override != {} else mp.owner
		if smr != nil {
			if rh := engine.resolve_ref_local_transform(w, smr.root_bone.handle); rh != {} {
				root = rh
			}
		}
		exact := make(map[string]engine.Transform_Handle, max(j_count * 2, 16), context.temp_allocator)
		norm_map := make(map[string]engine.Transform_Handle, max(j_count * 2, 16), context.temp_allocator)
		_populate_bone_name_map(w, root, &exact, &norm_map)

		resize(&mp.bone_handles, j_count)
		for name, ji in joint_names[:j_count] {
			bh, ok := exact[name]
			if !ok {
				nn := engine.mesh_normalize_bone_name(name, context.temp_allocator)
				bh, ok = norm_map[nn]
			}
			mp.bone_handles[ji] = ok ? bh : {}
		}
		mp.bone_map_built = true
	}

	_sync_pose_to_scene_bones(w, mp.owner, mp.bone_handles[:j_count], skel, pose_soa_storage_view(&mp.runtime_pose), root_world, world_mats)
}

// Immediately pushes the last evaluated `runtime_pose` into scene bone Transforms.
// Called by post-MotionPlayer modifiers (HandPoseDriver / SpringBone) when auto-enabling
// `sync_bone_transforms` so Frame 1 never flashes T-pose.
motion_player_sync_transforms_now :: proc(w: ^engine.World, mp: ^MotionPlayer) {
	if w == nil || mp == nil || mp.runtime_pose.pos == nil || len(mp.runtime_pose.pos) == 0 do return
	targets := make([dynamic]_SMR_Target, 0, 4, context.temp_allocator)
	_collect_target_smrs(w, mp.owner, &targets)
	if len(targets) == 0 do return
	primary := targets[0]
	joint_names: []string
	skel: ^engine.Skeleton_Data
	if gfx.device() != nil {
		if loaded, ok := engine.mesh_load(primary.mesh_guid, primary.mesh_part); ok && loaded != nil {
			joint_names = loaded.joint_names
			skel = &loaded.skeleton
		}
	}
	if len(joint_names) == 0 && _ensure_cpu_skeleton(mp, primary.mesh_guid, primary.mesh_part) {
		joint_names = mp.cpu_joint_names
		skel = &mp.cpu_skel
	}
	if len(joint_names) > 0 {
		root_tw := engine.transform_world(mp.owner)
		root_world := engine.trs_matrix(root_tw.position, root_tw.rotation, root_tw.scale)
		_sync_bone_transforms(w, mp, primary.smr, skel, joint_names, root_world, mp.world_mats[:], primary.root_bone)
	}
}

@(private = "file")
_Motion_Work_Item :: struct {
	mp:            ^MotionPlayer,
	targets_start: int,
	targets_count: int,
	skel:          engine.Skeleton_Data,
	joint_names:   []string,
	inverse_binds: []matrix[4, 4]f32,
	skel_hash:     u64,
	clip:          ^Motion_Clip,
	blend_clip:    ^Motion_Clip,
	solver_fn:     Control_Frame_Solver_Proc,
	extractor_fn:  Control_Frame_Extractor_Proc,
	rig_fn:        Motion_Rig_Eval_Proc,
	root_world:    matrix[4, 4]f32,
	time:          f32,
	prev_t:        f32,
	did_wrap:      bool,
	reverse:       bool,
	blend_time:    f32,
	blend_weight:  f32,
	dt:            f32,
}

@(private = "file")
_Motion_Batch_Ctx :: struct {
	items: []_Motion_Work_Item,
}

@(private = "file")
_clip_matches_rig :: #force_inline proc(clip: ^Motion_Clip, skel_hash: u64) -> bool {
	return clip != nil && (clip.source_skeleton_hash == 0 || skel_hash == 0 || clip.source_skeleton_hash == skel_hash)
}

@(private = "file")
_solve_control_frame_pose :: proc(
	clip:           ^Motion_Clip,
	skel:           engine.Skeleton_Data,
	joint_names:    []string,
	inverse_binds:  []matrix[4, 4]f32,
	skel_hash:      u64,
	solver_fn:      Control_Frame_Solver_Proc,
	cf:             ^Control_Frame,
	pose:           ^Pose_SOA,
	residual_rot:   [][4]f32,
	residual_mask:  []u8,
	rig_user_data:  rawptr,
	apply_override: int = -1, // -1 = auto from clip/skel_hash, 0 = skip residuals, 1 = apply pre-gated residuals
) {
	// Apply secondary non-IK joint residuals (clavicles, neck, extra spine, fingers) BEFORE the
	// analytical IK solver when playing on a matching skeleton so limb origins incorporate shoulder/
	// spine animation and IK handles never fight baked limb residuals; cross-skeleton retargeting
	// uses pure proportion-normalized Control_Frame solves.
	same_rig := (apply_override == 1) if apply_override >= 0 else (clip == nil || clip.source_skeleton_hash == 0 || skel_hash == 0 || clip.source_skeleton_hash == skel_hash)
	if same_rig && len(residual_rot) > 0 && len(residual_mask) > 0 {
		pose_soa_apply_residual(pose, residual_rot, residual_mask, cf.residual_weight)
	}
	if solver_fn != nil {
		_ = solver_fn(cf, skel, joint_names, inverse_binds, pose, rig_user_data)
	}
}

@(private = "file")
_submit_palette_to_targets :: proc(
	targets:       []_SMR_Target,
	skel:          engine.Skeleton_Data,
	inverse_binds: []matrix[4, 4]f32,
	root_world:    matrix[4, 4]f32,
	world_mats:    []matrix[4, 4]f32,
	palette:       []matrix[4, 4]f32,
) {
	if len(targets) == 0 || len(palette) == 0 do return
	primary := targets[0]
	exact_lookup: map[u64]int
	norm_lookup:  map[u64]int
	lookups_built := false

	for tgt, ti in targets {
		if tgt.smr == nil do continue
		// Resolve `^engine.Mesh` fresh per target right before submission (never cached across
		// intervening `mesh_load` calls that could rehash `mesh_cache`).
		submit_mesh: ^engine.Mesh
		headless_mesh: engine.Mesh
		if gfx.device() != nil {
			if loaded, ok := engine.mesh_load(tgt.mesh_guid, tgt.mesh_part); ok && loaded != nil {
				submit_mesh = loaded
			}
		}
		same_asset := tgt.mesh_guid == primary.mesh_guid && tgt.mesh_part == primary.mesh_part
		if submit_mesh == nil {
			if ti > 0 && !same_asset {
				_, sec_ib, sec_skel, sec_ok := engine.mesh_load_skeleton(tgt.mesh_guid, tgt.mesh_part, context.temp_allocator)
				if !sec_ok || len(sec_ib) == 0 do continue
				headless_mesh.skeleton = sec_skel
				headless_mesh.inverse_binds = sec_ib
			} else {
				headless_mesh.skeleton = skel
				headless_mesh.inverse_binds = inverse_binds
			}
			submit_mesh = &headless_mesh
		}

		if ti == 0 || same_asset {
			_ = engine.skinned_mesh_submit_palette(tgt.smr, submit_mesh, tgt.mesh_guid, tgt.mesh_part, palette)
			continue
		}

		sec_count := len(submit_mesh.inverse_binds)
		if sec_count == 0 do continue
		sec_pal := make([]matrix[4, 4]f32, sec_count, context.temp_allocator)

		same_layout := sec_count == len(world_mats) &&
			len(submit_mesh.skeleton.joint_name_hashes) == sec_count &&
			len(skel.joint_name_hashes) == sec_count &&
			slice.equal(submit_mesh.skeleton.joint_name_hashes, skel.joint_name_hashes)
		if same_layout {
			for j in 0 ..< sec_count {
				sec_pal[j] = world_mats[j] * submit_mesh.inverse_binds[j]
			}
		} else {
			if !lookups_built {
				n_p := len(world_mats)
				exact_lookup = make(map[u64]int, max(n_p * 2, 16), context.temp_allocator)
				norm_lookup = make(map[u64]int, max(n_p * 2, 16), context.temp_allocator)
				for pi in 0 ..< min(n_p, len(skel.joint_name_hashes)) {
					h := skel.joint_name_hashes[pi]
					if h != 0 && !(h in exact_lookup) do exact_lookup[h] = pi
				}
				for pi in 0 ..< min(n_p, len(skel.joint_norm_hashes)) {
					nh := skel.joint_norm_hashes[pi]
					if nh != 0 && !(nh in norm_lookup) do norm_lookup[nh] = pi
				}
				lookups_built = true
			}
			sec_skel := &submit_mesh.skeleton
			sec_exact := sec_skel.joint_name_hashes
			sec_norm := sec_skel.joint_norm_hashes
			sec_world := make([]matrix[4, 4]f32, sec_count, context.temp_allocator)
			has_topo := len(sec_skel.topo_order) >= sec_count && len(sec_skel.parent_indices) >= sec_count &&
				len(sec_skel.rest_local_pos) >= sec_count && len(sec_skel.rest_local_rot) >= sec_count && len(sec_skel.rest_local_scale) >= sec_count
			for ti in 0 ..< sec_count {
				j := int(sec_skel.topo_order[ti]) if has_topo else ti
				if j < 0 || j >= sec_count do continue
				pi := -1
				if j < len(sec_exact) {
					if idx, ok := exact_lookup[sec_exact[j]]; ok do pi = idx
				}
				if pi < 0 && j < len(sec_norm) {
					if idx, ok := norm_lookup[sec_norm[j]]; ok do pi = idx
				}
				if pi >= 0 && pi < len(world_mats) {
					sec_world[j] = world_mats[pi]
				} else if has_topo {
					p_idx := int(sec_skel.parent_indices[j])
					parent_w := (p_idx >= 0 && p_idx < sec_count) ? sec_world[p_idx] : root_world
					local_m := engine.trs_matrix(sec_skel.rest_local_pos[j], sec_skel.rest_local_rot[j], sec_skel.rest_local_scale[j])
					sec_world[j] = parent_w * local_m
				} else {
					sec_world[j] = root_world
				}
				sec_pal[j] = sec_world[j] * submit_mesh.inverse_binds[j]
			}
		}
		_ = engine.skinned_mesh_submit_palette(tgt.smr, submit_mesh, tgt.mesh_guid, tgt.mesh_part, sec_pal)
	}
}

// Worker-thread Stage 1 (Pose/Control evaluation) + Stage 2 (FK/Palette build).
// Must perform ZERO heap/temp allocations, ZERO mutex locks, and ZERO ECS mutations.
@(private = "file")
_motion_worker_batch :: proc(start, end: int, user_data: rawptr) {
	ctx := cast(^_Motion_Batch_Ctx)user_data
	if ctx == nil do return

	for idx in start ..< end {
		item := ctx.items[idx]
		mp := item.mp
		pose := pose_soa_storage_view(&mp.runtime_pose)
		pose_soa_reset_to_rest(&pose, item.skel)
		mp.control_frame = control_frame_default()
		for &m in mp.residual_mask do m = 0

		eval_ud := rawptr(&mp.rig_eval_ctx)
		primary_is_rig := item.clip != nil && item.clip.kind == .Control_Rig_Sequence
		has_blend := item.blend_clip != nil && item.blend_weight > 1e-5
		blend_is_rig := has_blend && item.blend_clip.kind == .Control_Rig_Sequence

		if item.clip != nil {
			motion_clip_sample(
				item.clip,
				mp.track_binding[:],
				item.time,
				mp.track_hints[:],
				&pose,
				mp.residual_rot[:],
				mp.residual_mask[:],
				&mp.control_frame,
			)
		}

		if has_blend && primary_is_rig && blend_is_rig {
			// Dual Control_Rig_Sequence crossfade: blend controls AND joint-local residuals before solving once.
			mp.blend_control_frame = control_frame_default()
			for &m in mp.blend_residual_mask do m = 0
			motion_clip_sample(
				item.blend_clip,
				mp.blend_binding[:],
				item.blend_time,
				mp.blend_hints[:],
				nil,
				mp.blend_residual_rot[:],
				mp.blend_residual_mask[:],
				&mp.blend_control_frame,
			)
			mp.control_frame = control_frame_blend(mp.control_frame, mp.blend_control_frame, item.blend_weight)
			primary_same_rig := _clip_matches_rig(item.clip, item.skel_hash)
			blend_same_rig   := _clip_matches_rig(item.blend_clip, item.skel_hash)
			n_res := min(len(mp.residual_mask), len(mp.blend_residual_mask))
			for j in 0 ..< n_res {
				ha := primary_same_rig && mp.residual_mask[j] != 0
				hb := blend_same_rig && mp.blend_residual_mask[j] != 0
				if ha || hb {
					qa := ha ? mp.residual_rot[j] : engine.QUAT_IDENTITY
					qb := hb ? mp.blend_residual_rot[j] : engine.QUAT_IDENTITY
					mp.residual_rot[j] = quat_nlerp(qa, qb, item.blend_weight)
					mp.residual_mask[j] = 1
				} else {
					mp.residual_mask[j] = 0
				}
			}
			if item.rig_fn != nil {
				item.rig_fn(mp.owner, item.dt, item.time, &mp.control_frame, &pose, eval_ud)
			}
			_solve_control_frame_pose(
				item.clip, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
				item.solver_fn, &mp.control_frame, &pose, mp.residual_rot[:], mp.residual_mask[:], eval_ud,
				apply_override = (primary_same_rig || blend_same_rig) ? 1 : 0,
			)
		} else if has_blend && (primary_is_rig != blend_is_rig) {
			// Mixed Control_Rig_Sequence <-> Skeleton_Clip crossfade: solve whichever side is ControlRig, then blend poses.
			if primary_is_rig {
				_solve_control_frame_pose(
					item.clip, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
					item.solver_fn, &mp.control_frame, &pose, mp.residual_rot[:], mp.residual_mask[:], eval_ud,
				)
			}
			bpose := pose_soa_storage_view(&mp.blend_pose)
			pose_soa_reset_to_rest(&bpose, item.skel)
			mp.blend_control_frame = control_frame_default()
			for &m in mp.blend_residual_mask do m = 0
			motion_clip_sample(
				item.blend_clip,
				mp.blend_binding[:],
				item.blend_time,
				mp.blend_hints[:],
				&bpose,
				mp.blend_residual_rot[:],
				mp.blend_residual_mask[:],
				&mp.blend_control_frame,
			)
			if blend_is_rig {
				_solve_control_frame_pose(
					item.blend_clip, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
					item.solver_fn, &mp.blend_control_frame, &bpose, mp.blend_residual_rot[:], mp.blend_residual_mask[:], eval_ud,
				)
			}
			pose_soa_blend(&pose, pose, bpose, item.blend_weight)
			if item.rig_fn != nil {
				if item.extractor_fn != nil {
					_ = item.extractor_fn(pose, item.skel, &mp.control_frame)
				}
				cf_before := mp.control_frame
				item.rig_fn(mp.owner, item.dt, item.time, &mp.control_frame, &pose, eval_ud)
				if mp.control_frame != cf_before {
					_solve_control_frame_pose(
						nil, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
						item.solver_fn, &mp.control_frame, &pose, nil, nil, eval_ud,
					)
				}
			}
		} else if primary_is_rig || (item.clip == nil && item.rig_fn != nil) {
			// Single Control_Rig_Sequence or pure procedural Body Harmonics (no clip).
			if item.rig_fn != nil {
				item.rig_fn(mp.owner, item.dt, item.time, &mp.control_frame, &pose, eval_ud)
			}
			_solve_control_frame_pose(
				item.clip, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
				item.solver_fn, &mp.control_frame, &pose, mp.residual_rot[:], mp.residual_mask[:], eval_ud,
			)
		} else {
			// Skeleton_Clip (optionally blending with another Skeleton_Clip). If `rig_fn` edits
			// Control_Frame effectors, extract the current pose's Control_Frame first and re-solve IK;
			// bone-only `rig_fn` mutations to `pose` pass through untouched.
			if has_blend {
				bpose := pose_soa_storage_view(&mp.blend_pose)
				pose_soa_reset_to_rest(&bpose, item.skel)
				motion_clip_sample(
					item.blend_clip,
					mp.blend_binding[:],
					item.blend_time,
					mp.blend_hints[:],
					&bpose,
					nil,
					nil,
					nil,
				)
				pose_soa_blend(&pose, pose, bpose, item.blend_weight)
			}
			if item.rig_fn != nil {
				if item.extractor_fn != nil {
					_ = item.extractor_fn(pose, item.skel, &mp.control_frame)
				}
				cf_before := mp.control_frame
				item.rig_fn(mp.owner, item.dt, item.time, &mp.control_frame, &pose, eval_ud)
				if mp.control_frame != cf_before {
					_solve_control_frame_pose(
						nil, item.skel, item.joint_names, item.inverse_binds, item.skel_hash,
						item.solver_fn, &mp.control_frame, &pose, nil, nil, eval_ud,
					)
				}
			}
		}

		pose_soa_compute_fk_and_palette(
			pose,
			item.skel,
			item.inverse_binds,
			item.root_world,
			mp.world_mats[:],
			mp.palette[:],
		)
	}
}

// Evaluates an arbitrary Motion_Clip at time `t` onto `owner`'s skeleton/SkinnedMeshRenderer(s)
// for Edit-Mode Motion Studio scrubbing and live preview (works headless and with GPU).
@(private = "file")
_mp_clip_matches_reimport :: proc(clip_guid, reimported_guid: engine.Asset_GUID) -> bool {
	if engine.asset_guid_is_empty(clip_guid) do return false
	if clip_guid == reimported_guid do return true
	if sub, ok := engine.asset_db_get_sub(clip_guid); ok {
		if sub.owner == reimported_guid do return true
	}
	return false
}

@(private = "package")
_mp_invalidate_reimported_guid :: proc(guid: engine.Asset_GUID) {
	w := engine.ctx_world()
	if w == nil do return
	pool := motion_players(w)
	if pool == nil do return
	it := engine.pool_iterator(pool)
	for mp, _ in engine.pool_next(&it) {
		if mp.bound_mesh_guid == guid || mp.cpu_skel_guid == guid {
			mp.cpu_skel_guid = {}
			mp.bound_mesh_guid = {}
			mp.bound_clip_guid = {}
			mp.bound_blend_guid = {}
			mp.bone_map_built = false
			continue
		}
		if _mp_clip_matches_reimport(mp.clip, guid) || _mp_clip_matches_reimport(mp.bound_clip_guid, guid) {
			mp.bound_clip_guid = {}
		}
		if _mp_clip_matches_reimport(mp.active_blend_clip, guid) || _mp_clip_matches_reimport(mp.bound_blend_guid, guid) {
			mp.bound_blend_guid = {}
		}
	}
}

@(private = "file")
_mp_on_mesh_reimported :: proc(guid: engine.Asset_GUID) {
	_mp_invalidate_reimported_guid(guid)
}

@(private = "file")
_mp_ensure_reimport_hook :: proc() {
	@(static) hooked := false
	if !hooked {
		hooked = true
		engine.asset_pipeline_add_reimport_hook(_mp_on_mesh_reimported)
	}
}

motion_player_preview_clip_at_time :: proc(
	w:                ^engine.World,
	owner:            engine.Transform_Handle,
	clip:             ^Motion_Clip,
	t:                f32,
	dt:               f32 = 0.0,
	allow_sync_bones: bool = false,
) -> (ok: bool, out_frame: Control_Frame) {
	_mp_ensure_reimport_hook()
	if w == nil || owner == {} || clip == nil || !engine.pool_valid(&w.transforms, engine.Handle(owner)) ||
	   math.is_nan(t) || math.is_inf(t, 0) || math.is_nan(dt) || math.is_inf(dt, 0) {
		return false, control_frame_default()
	}

	targets := make([dynamic]_SMR_Target, 0, 4, context.temp_allocator)
	_collect_target_smrs(w, owner, &targets)
	if len(targets) == 0 do return false, control_frame_default()
	primary := targets[0]

	_, mp := engine.transform_get_comp(owner, MotionPlayer)
	skel: engine.Skeleton_Data
	joint_names: []string
	inverse_binds: []matrix[4, 4]f32
	loaded_ok := false
	if gfx.device() != nil {
		if loaded, ok := engine.mesh_load(primary.mesh_guid, primary.mesh_part); ok && loaded != nil {
			skel = loaded.skeleton
			joint_names = loaded.joint_names
			inverse_binds = loaded.inverse_binds
			loaded_ok = true
		}
	}
	if !loaded_ok {
		if mp != nil && _ensure_cpu_skeleton(mp, primary.mesh_guid, primary.mesh_part) {
			skel = mp.cpu_skel
			joint_names = mp.cpu_joint_names
			inverse_binds = mp.cpu_inverse_binds
		} else {
			jn, ib, temp_skel, skel_ok := engine.mesh_load_skeleton(primary.mesh_guid, primary.mesh_part, context.temp_allocator)
			if !skel_ok do return false, control_frame_default()
			skel = temp_skel
			joint_names = jn
			inverse_binds = ib
		}
	}

	j_count := len(skel.parent_indices)
	if j_count <= 0 || len(skel.topo_order) < j_count || len(inverse_binds) < j_count {
		return false, control_frame_default()
	}

	binding := make([dynamic]i16, 0, len(clip.tracks), context.temp_allocator)
	motion_bind_clip_to_skeleton(clip, skel, &binding)
	hints := make([]u32, len(clip.tracks), context.temp_allocator)

	pos_buf := make([][3]f32, j_count, context.temp_allocator)
	rot_buf := make([][4]f32, j_count, context.temp_allocator)
	scl_buf := make([][3]f32, j_count, context.temp_allocator)
	pose := Pose_SOA{joint_count = j_count, pos = pos_buf, rot = rot_buf, scale = scl_buf}
	pose_soa_reset_to_rest(&pose, skel)

	res_rot := make([][4]f32, j_count, context.temp_allocator)
	res_mask := make([]u8, j_count, context.temp_allocator)
	world_mats := make([]matrix[4, 4]f32, j_count, context.temp_allocator)
	palette := make([]matrix[4, 4]f32, j_count, context.temp_allocator)

	eval_t := t
	if clip.duration > 1e-6 {
		eval_t, _ = motion_wrap_time(t, clip.duration, clip.wrap)
	} else {
		eval_t = max(t, f32(0.0))
	}

	cf := control_frame_default()
	motion_clip_sample(clip, binding[:], eval_t, hints, &pose, res_rot, res_mask, &cf)

	root_h := mp != nil ? mp.owner : primary.smr_owner
	root_tw := engine.transform_world(root_h)
	root_world := engine.trs_matrix(root_tw.position, root_tw.rotation, root_tw.scale)
	skel_hash := skel.skeleton_hash != 0 ? skel.skeleton_hash : motion_compute_skeleton_hash(skel.joint_norm_hashes)
	solver_fn := motion_get_control_solver()
	extractor_fn := motion_get_control_extractor()
	use_rig := clip.kind == .Control_Rig_Sequence
	cf_modified_by_rig := false

	eval_ud: rawptr = nil
	if mp != nil {
		mp.rig_eval_ctx.ctx_magic = MOTION_RIG_CTX_MAGIC
		mp.rig_eval_ctx.custom_user_data = mp.rig_eval_user_data
		mp.rig_eval_ctx.blend_params = mp.blend_params[:]
		eval_ud = rawptr(&mp.rig_eval_ctx)
		if len(mp.rig_eval_proc) > 0 {
			if rig_fn := motion_find_rig_eval_proc(mp.rig_eval_proc); rig_fn != nil {
				if mp.last_rig_fn != rig_fn {
					mp.rig_eval_ctx.state_buf = {}
					mp.rig_eval_ctx.state_owner_hash = 0
					mp.last_rig_fn = rig_fn
				}
				if !use_rig && extractor_fn != nil {
					_ = extractor_fn(pose, skel, &cf)
				}
				cf_before := cf
				rig_fn(owner, max(dt, f32(0.0)), eval_t, &cf, &pose, eval_ud)
				cf_modified_by_rig = (cf != cf_before)
			}
		}
	}

	if use_rig {
		_solve_control_frame_pose(
			clip, skel, joint_names, inverse_binds, skel_hash,
			solver_fn, &cf, &pose, res_rot, res_mask, eval_ud,
		)
	} else if cf_modified_by_rig {
		_solve_control_frame_pose(
			nil, skel, joint_names, inverse_binds, skel_hash,
			solver_fn, &cf, &pose, nil, nil, eval_ud,
		)
	}
	pose_soa_compute_fk_and_palette(pose, skel, inverse_binds, root_world, world_mats, palette)

	any_armature := false
	for tgt in targets {
		if tgt.is_armature {
			any_armature = true
			break
		}
	}
	if mp != nil {
		mp.time = eval_t
		mp.control_frame = cf
		if (allow_sync_bones && mp.sync_bone_transforms) || any_armature {
			pose_soa_storage_resize(&mp.runtime_pose, j_count, context.allocator)
			copy(mp.runtime_pose.pos[:j_count], pose.pos[:j_count])
			copy(mp.runtime_pose.rot[:j_count], pose.rot[:j_count])
			copy(mp.runtime_pose.scale[:j_count], pose.scale[:j_count])
			_sync_bone_transforms(w, mp, primary.smr, &skel, joint_names, root_world, world_mats, primary.root_bone)
		}
	} else if any_armature {
		// Drag-dropped ArmatureDeformedMesh character previewed without a MotionPlayer component:
		// drive the scene bone hierarchy directly and invalidate ArmatureDeformedMesh for this frame.
		search_root := primary.root_bone if primary.root_bone != {} else owner
		exact := make(map[string]engine.Transform_Handle, max(j_count * 2, 16), context.temp_allocator)
		norm_map := make(map[string]engine.Transform_Handle, max(j_count * 2, 16), context.temp_allocator)
		_populate_bone_name_map(w, search_root, &exact, &norm_map)
		tmp_handles := make([]engine.Transform_Handle, j_count, context.temp_allocator)
		for name, ji in joint_names[:j_count] {
			bh, ok := exact[name]
			if !ok {
				bh, ok = norm_map[engine.mesh_normalize_bone_name(name, context.temp_allocator)]
			}
			tmp_handles[ji] = ok ? bh : {}
		}
		_sync_pose_to_scene_bones(w, owner, tmp_handles, &skel, pose, root_world, world_mats)
	}
	if any_armature {
		motion_invalidate_armature_owner(w, owner)
	}

	_submit_palette_to_targets(targets[:], skel, inverse_binds, root_world, world_mats, palette)
	return true, cf
}

// Re-submits already-posed GPU skinning palettes for Edit-Mode paused Motion Studio preview
// (required by the `cycle = true` shared GPU skinning pool) WITHOUT re-evaluating curves or
// overwriting ControlRig 3D gizmos.
motion_player_keep_preview_palette_alive :: proc(w: ^engine.World, owner: engine.Transform_Handle) {
	if w == nil || owner == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner)) do return
	targets := make([dynamic]_SMR_Target, 0, 4, context.temp_allocator)
	_collect_target_smrs(w, owner, &targets)
	for tgt in targets {
		if tgt.smr == nil || len(tgt.smr.palette) == 0 do continue
		if tgt.smr.external_palette_frame == max(u64) || tgt.smr.external_palette_frame == gfx.frame_index do continue
		if gfx.device() != nil {
			if loaded, ok := engine.mesh_load(tgt.mesh_guid, tgt.mesh_part); ok && loaded != nil {
				_ = engine.skinned_mesh_submit_palette(tgt.smr, loaded, tgt.mesh_guid, tgt.mesh_part, tgt.smr.palette[:])
			}
		}
	}
}

motion_player_step_world :: proc(w: ^engine.World, dt: f32) {
	if w == nil do return
	if math.is_nan(dt) || math.is_inf(dt, 0) do return
	step_dt := max(dt, f32(0.0))

	solver_fn := motion_get_control_solver()
	extractor_fn := motion_get_control_extractor()
	work_items := make([dynamic]_Motion_Work_Item, 0, 16, context.temp_allocator)
	all_targets := make([dynamic]_SMR_Target, 0, 16, context.temp_allocator)

	// Stage 0 (Main Thread): snapshot active players, warm-load clips, advance clocks, pre-size SOA buffers.
	it := engine.pool_iterator(motion_players(w))
	for mp, _ in engine.pool_next(&it) {
		if !mp.enabled || !engine.transform_active_in_hierarchy(mp.owner) do continue

		rig_fn := motion_find_rig_eval_proc(mp.rig_eval_proc) if len(mp.rig_eval_proc) > 0 else nil
		if !mp.playing && mp.play_automatically && !mp.auto_started && (!engine.asset_guid_is_empty(mp.clip) || rig_fn != nil) {
			mp.playing = true
			mp.auto_started = true
			mp.time = 0
			mp.prev_time = -1e-5
			mp.ping_pong_dir = 1
		}

		t_start := len(all_targets)
		_collect_target_smrs(w, mp.owner, &all_targets)
		t_count := len(all_targets) - t_start
		if t_count == 0 do continue
		primary := all_targets[t_start]

		skel: engine.Skeleton_Data
		joint_names: []string
		inverse_binds: []matrix[4, 4]f32
		loaded_skel := false
		if gfx.device() != nil {
			if loaded, ok := engine.mesh_load(primary.mesh_guid, primary.mesh_part); ok && loaded != nil {
				skel = loaded.skeleton
				joint_names = loaded.joint_names
				inverse_binds = loaded.inverse_binds
				loaded_skel = true
			}
		}
		if !loaded_skel {
			if !_ensure_cpu_skeleton(mp, primary.mesh_guid, primary.mesh_part) {
				resize(&all_targets, t_start)
				continue
			}
			skel = mp.cpu_skel
			joint_names = mp.cpu_joint_names
			inverse_binds = mp.cpu_inverse_binds
		}

		j_count := len(skel.parent_indices)
		if j_count <= 0 || len(skel.topo_order) < j_count || len(inverse_binds) < j_count {
			resize(&all_targets, t_start)
			continue
		}

		if !mp.playing {
			// Hold last evaluated pose (`.Clamp` completion or `motion_player_stop`) against
			// the live root transform so the character never snaps back to T-pose or detaches
			// when the root entity moves.
			if mp.has_posed && mp.runtime_pose.pos != nil && len(mp.runtime_pose.pos) == j_count {
				if len(mp.world_mats) != j_count do resize(&mp.world_mats, j_count)
				if len(mp.palette) != j_count do resize(&mp.palette, j_count)
				root_tw := engine.transform_world(mp.owner)
				root_world := engine.trs_matrix(root_tw.position, root_tw.rotation, root_tw.scale)
				pose_soa_compute_fk_and_palette(
					pose_soa_storage_view(&mp.runtime_pose),
					skel, inverse_binds, root_world,
					mp.world_mats[:], mp.palette[:],
				)
				tgts := all_targets[t_start:t_start + t_count]
				_submit_palette_to_targets(tgts, skel, inverse_binds, root_world, mp.world_mats[:], mp.palette[:])
			}
			resize(&all_targets, t_start)
			continue
		}

		clip: ^Motion_Clip
		if !engine.asset_guid_is_empty(mp.clip) {
			clip, _ = motion_clip_load(mp.clip)
		}
		blend_clip: ^Motion_Clip
		if !engine.asset_guid_is_empty(mp.active_blend_clip) {
			blend_clip, _ = motion_clip_load(mp.active_blend_clip)
		}
		if clip == nil && rig_fn == nil {
			resize(&all_targets, t_start)
			continue
		}

		mesh_changed := mp.bound_mesh_guid != primary.mesh_guid || mp.bound_mesh_part != primary.mesh_part
		_mp_ensure_reimport_hook()
		if mesh_changed {
			mp.bound_mesh_guid = primary.mesh_guid
			mp.bound_mesh_part = primary.mesh_part
			mp.bound_clip_guid = {}
			mp.bound_blend_guid = {}
			mp.bone_map_built = false
		}

		if clip != nil && (mp.bound_clip_guid != mp.clip || len(mp.track_binding) != len(clip.tracks)) {
			motion_bind_clip_to_skeleton(clip, skel, &mp.track_binding)
			resize(&mp.track_hints, len(clip.tracks))
			slice.fill(mp.track_hints[:], 0)
			mp.bound_clip_guid = mp.clip
		}

		if blend_clip != nil && (mp.bound_blend_guid != mp.active_blend_clip || len(mp.blend_binding) != len(blend_clip.tracks)) {
			motion_bind_clip_to_skeleton(blend_clip, skel, &mp.blend_binding)
			resize(&mp.blend_hints, len(blend_clip.tracks))
			slice.fill(mp.blend_hints[:], 0)
			mp.bound_blend_guid = mp.active_blend_clip
		}

		// Clock advance & crossfade ramp (scrub non-finite speed/time fields so bad scene data can never poison poses)
		eff_speed := (math.is_nan(mp.speed) || math.is_inf(mp.speed, 0)) ? f32(1.0) : mp.speed
		if math.is_nan(mp.time) || math.is_inf(mp.time, 0) do mp.time = 0
		if math.is_nan(mp.blend_time) || math.is_inf(mp.blend_time, 0) do mp.blend_time = 0
		eff_dt := step_dt * eff_speed
		prev_t := mp.prev_time < 0 ? mp.prev_time : mp.time
		curr_t := max(mp.time + eff_dt, f32(0.0))
		did_wrap := false
		reverse := eff_dt < 0

		if clip != nil {
			hit_end := false
			curr_t, did_wrap, reverse, hit_end = motion_advance_clip_clock(mp.time, eff_dt, clip.duration, clip.wrap, &mp.ping_pong_dir)
			if hit_end && blend_clip == nil do mp.playing = false
		}

		if blend_clip != nil {
			b_prev := mp.blend_prev_time < 0 ? mp.blend_prev_time : mp.blend_time
			b_next, b_wrap, b_rev, _ := motion_advance_clip_clock(mp.blend_time, eff_dt, blend_clip.duration, blend_clip.wrap, &mp.blend_ping_pong_dir)
			mp.blend_time = b_next
			mp.blend_prev_time = max(b_prev, f32(0.0))

			if mp.blend_fade_dur > 1e-5 {
				mp.blend_weight = min(mp.blend_weight + step_dt / mp.blend_fade_dur, f32(1.0))
			} else {
				mp.blend_weight = 1.0
			}
			if mp.blend_weight >= 1.0 - 1e-5 {
				// Promote blended clip into primary slot, preserving blend clock history (no event burst).
				mp.clip = mp.active_blend_clip
				mp.bound_clip_guid = mp.clip
				curr_t = mp.blend_time
				prev_t = b_prev
				did_wrap = b_wrap
				reverse = b_rev
				mp.ping_pong_dir = mp.blend_ping_pong_dir
				resize(&mp.track_binding, len(mp.blend_binding))
				if len(mp.blend_binding) > 0 do copy(mp.track_binding[:], mp.blend_binding[:])
				resize(&mp.track_hints, len(mp.blend_hints))
				if len(mp.blend_hints) > 0 do copy(mp.track_hints[:], mp.blend_hints[:])
				clip = blend_clip
				blend_clip = nil
				mp.active_blend_clip = {}
				mp.bound_blend_guid = {}
				mp.blend_weight = 0
				mp.blend_fade_dur = 0
				clear(&mp.blend_binding)
				clear(&mp.blend_hints)
			}
		}

		mp.time = curr_t
		mp.prev_time = max(prev_t, f32(0.0))

		// Pre-size worker buffers on main thread so parallel jobs never allocate.
		pose_soa_storage_resize(&mp.runtime_pose, j_count, context.allocator)
		if blend_clip != nil {
			pose_soa_storage_resize(&mp.blend_pose, j_count, context.allocator)
			if len(mp.blend_residual_rot) != j_count do resize(&mp.blend_residual_rot, j_count)
			if len(mp.blend_residual_mask) != j_count do resize(&mp.blend_residual_mask, j_count)
		}
		if len(mp.residual_rot) != j_count do resize(&mp.residual_rot, j_count)
		if len(mp.residual_mask) != j_count do resize(&mp.residual_mask, j_count)
		if len(mp.world_mats) != j_count do resize(&mp.world_mats, j_count)
		if len(mp.palette) != j_count do resize(&mp.palette, j_count)

		root_tw := engine.transform_world(mp.owner)
		root_world := engine.trs_matrix(root_tw.position, root_tw.rotation, root_tw.scale)
		skel_hash := skel.skeleton_hash != 0 ? skel.skeleton_hash : motion_compute_skeleton_hash(skel.joint_norm_hashes)

		if mp.last_rig_fn != rig_fn {
			mp.rig_eval_ctx.state_buf = {}
			mp.rig_eval_ctx.state_owner_hash = 0
			mp.last_rig_fn = rig_fn
		}
		mp.rig_eval_ctx.ctx_magic = MOTION_RIG_CTX_MAGIC
		mp.rig_eval_ctx.custom_user_data = mp.rig_eval_user_data
		mp.rig_eval_ctx.blend_params = mp.blend_params[:]

		append(&work_items, _Motion_Work_Item{
			mp            = mp,
			targets_start = t_start,
			targets_count = t_count,
			skel          = skel,
			joint_names   = joint_names,
			inverse_binds = inverse_binds,
			skel_hash     = skel_hash,
			clip          = clip,
			blend_clip    = blend_clip,
			solver_fn     = solver_fn,
			extractor_fn  = extractor_fn,
			rig_fn        = rig_fn,
			root_world    = root_world,
			time          = curr_t,
			prev_t        = prev_t,
			did_wrap      = did_wrap,
			reverse       = reverse,
			blend_time    = mp.blend_time,
			blend_weight  = mp.blend_weight,
			dt            = step_dt,
		})
	}

	if len(work_items) == 0 do return

	// Stage 1 + 2 (Multi-Core Workers via job_parallel_for)
	ctx := _Motion_Batch_Ctx{items = work_items[:]}
	engine.job_parallel_for(len(work_items), 4, _motion_worker_batch, &ctx)

	// Stage 3 (Main Thread): submit palettes to GPU batch, optional transform sync, fire gameplay events.
	for &item in work_items {
		tgts := all_targets[item.targets_start:item.targets_start + item.targets_count]
		_submit_palette_to_targets(tgts, item.skel, item.inverse_binds, item.root_world, item.mp.world_mats[:], item.mp.palette[:])
		item.mp.has_posed = true
		any_armature := false
		for tgt in tgts {
			if tgt.is_armature {
				any_armature = true
				break
			}
		}
		if item.mp.sync_bone_transforms || any_armature {
			_sync_bone_transforms(w, item.mp, tgts[0].smr, &item.skel, item.joint_names, item.root_world, item.mp.world_mats[:], tgts[0].root_bone)
		}
		if any_armature {
			motion_invalidate_armature_owner(w, item.mp.owner)
		}
		if item.clip != nil && len(item.clip.events) > 0 {
			clear(&item.mp.fired_events)
			motion_clip_collect_events(item.clip, item.prev_t, item.time, item.did_wrap, &item.mp.fired_events, item.reverse)
			for ev in item.mp.fired_events {
				ev_name := motion_clip_event_name(item.clip, ev)
				if len(ev_name) == 0 do continue
				tag := engine.gameplay_tag_make(ev_name)
				if tag != engine.GAMEPLAY_TAG_NONE {
					engine.gameplay_event_emit_tag(
						tag,
						sender = item.mp.owner,
						target = item.mp.owner,
						vec    = {ev.payload_f32, item.time, 0, 0},
						flags  = u32(ev.flags),
					)
				}
			}
		}
	}
}

@(update={order=2})
motion_player_tick :: proc(dt: f32) {
	motion_player_step_world(engine.ctx_world(), dt)
}
