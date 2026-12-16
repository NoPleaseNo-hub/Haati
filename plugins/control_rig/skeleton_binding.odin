package control_rig

// Humanoid Skeleton Binding & Real-Time Analytical IK Application.
// Resolves standard humanoid armature bones and articulates them from Procedural_Pose.

import "core:math"
import "core:strings"
import "core:math/linalg"
import engine "haati:engine"

Bone_Rest_Transform :: struct {
	pos:   [3]f32, // character actor-local position
	rot:   [4]f32, // character actor-local rotation
	valid: bool,
}

Limb_Rest_Pose :: struct {
	root_pos: [3]f32, // character actor-local position
	root_rot: [4]f32, // character actor-local rotation
	mid_pos:  [3]f32, // character actor-local position
	mid_rot:  [4]f32, // character actor-local rotation
	tip_pos:  [3]f32, // character actor-local position
	tip_rot:  [4]f32, // character actor-local rotation
	valid:    bool,
}

Humanoid_Bones :: struct {
	pelvis:         engine.Transform_Handle,
	spine:          engine.Transform_Handle,
	chest:          engine.Transform_Handle,
	head:           engine.Transform_Handle,

	left_thigh:     engine.Transform_Handle,
	left_calf:      engine.Transform_Handle,
	left_foot:      engine.Transform_Handle,

	right_thigh:    engine.Transform_Handle,
	right_calf:     engine.Transform_Handle,
	right_foot:     engine.Transform_Handle,

	left_upperarm:  engine.Transform_Handle,
	left_lowerarm:  engine.Transform_Handle,
	left_hand:      engine.Transform_Handle,

	right_upperarm: engine.Transform_Handle,
	right_lowerarm: engine.Transform_Handle,
	right_hand:     engine.Transform_Handle,

	left_toe:       engine.Transform_Handle,
	right_toe:      engine.Transform_Handle,

	// Rest Bind Pose Caches (Stateless Analytical IK reference)
	pelvis_rest:    Bone_Rest_Transform,
	spine_rest:     Bone_Rest_Transform,
	chest_rest:     Bone_Rest_Transform,
	head_rest:      Bone_Rest_Transform,
	left_toe_rest:  Bone_Rest_Transform,
	right_toe_rest: Bone_Rest_Transform,

	left_leg_rest:  Limb_Rest_Pose,
	right_leg_rest: Limb_Rest_Pose,
	left_arm_rest:  Limb_Rest_Pose,
	right_arm_rest: Limb_Rest_Pose,

	bound:          bool,
	rest_captured:  bool,
	search_root:    engine.Transform_Handle,
}

skeleton_bones_alive :: proc(bones: ^Humanoid_Bones) -> bool {
	if !bones.bound do return false
	w := engine.ctx_world()
	if w == nil do return false

	if bones.pelvis != {} && !engine.pool_valid(&w.transforms, engine.Handle(bones.pelvis)) do return false
	if bones.left_thigh != {} && !engine.pool_valid(&w.transforms, engine.Handle(bones.left_thigh)) do return false
	if bones.right_thigh != {} && !engine.pool_valid(&w.transforms, engine.Handle(bones.right_thigh)) do return false
	return true
}

skeleton_find_bone_by_name :: proc(root: engine.Transform_Handle, name: string) -> (engine.Transform_Handle, bool) {
	w := engine.ctx_world()
	if w == nil || root == {} do return {}, false

	queue := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	append(&queue, root)

	for len(queue) > 0 {
		curr := pop_front(&queue)
		t := engine.pool_get(&w.transforms, engine.Handle(curr))
		if t == nil do continue

		// Scene root can never be a bone
		if t.parent.handle != {} {
			if strings.equal_fold(t.name, name) {
				return curr, true
			}
		}

		for child in t.children {
			append(&queue, engine.Transform_Handle(child.handle))
		}
	}
	return {}, false
}

@(private = "file")
_normalize_bone_name :: #force_inline proc(name: string, allocator := context.temp_allocator) -> string {
	return engine.mesh_normalize_bone_name(name, allocator)
}

skeleton_find_bone_by_aliases :: proc(root: engine.Transform_Handle, aliases: []string, excluded: []engine.Transform_Handle = nil) -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil || root == {} do return {}

	is_excluded :: proc(h: engine.Transform_Handle, ex: []engine.Transform_Handle) -> bool {
		for e in ex {
			if e == h do return true
		}
		return false
	}

	queue := make([dynamic]engine.Transform_Handle, context.temp_allocator)
	append(&queue, root)

	all_nodes := make([dynamic]engine.Transform_Handle, context.temp_allocator)

	// Pass 1: Collect hierarchy BFS order, then match by alias priority so e.g. "head" beats "neck".
	for len(queue) > 0 {
		curr := pop_front(&queue)
		t := engine.pool_get(&w.transforms, engine.Handle(curr))
		if t == nil do continue

		// Scene root can never be a bone
		if t.parent.handle != {} && !is_excluded(curr, excluded) {
			append(&all_nodes, curr)
		}

		for child in t.children {
			append(&queue, engine.Transform_Handle(child.handle))
		}
	}

	for alias in aliases {
		for curr in all_nodes {
			t := engine.pool_get(&w.transforms, engine.Handle(curr))
			if t == nil do continue
			if strings.equal_fold(t.name, alias) {
				return curr
			}
		}
	}

	// Pass 2: Prefix-stripped and punctuation-stripped normalized matching
	norm_aliases := make([dynamic]string, context.temp_allocator)
	for alias in aliases {
		append(&norm_aliases, _normalize_bone_name(alias, context.temp_allocator))
	}

	for na in norm_aliases {
		for curr in all_nodes {
			t := engine.pool_get(&w.transforms, engine.Handle(curr))
			if t == nil do continue
			norm_name := _normalize_bone_name(t.name, context.temp_allocator)
			if norm_name == na {
				return curr
			}
		}
	}

	return {}
}

@(private = "file")
_find_bone_in_tree :: proc(root: engine.Transform_Handle, aliases: []string, excluded: []engine.Transform_Handle = nil) -> engine.Transform_Handle {
	return skeleton_find_bone_by_aliases(root, aliases, excluded)
}

skeleton_bind_humanoid :: proc(bones: ^Humanoid_Bones, char_h: engine.Transform_Handle) -> bool {
	w := engine.ctx_world()
	if w == nil do return false

	root_t := engine.pool_get(&w.transforms, engine.Handle(char_h))
	if root_t == nil do return false

	search_root := char_h

	// Resolve search root from ArmatureDeformedMesh if present on character, parent, or children
	_, adm := engine.transform_get_comp(char_h, ArmatureDeformedMesh)
	if adm == nil && root_t.parent.handle != {} {
		_, adm = engine.transform_get_comp(engine.Transform_Handle(root_t.parent.handle), ArmatureDeformedMesh)
	}
	if adm == nil {
		for child in root_t.children {
			_, cadm := engine.transform_get_comp(engine.Transform_Handle(child.handle), ArmatureDeformedMesh)
			if cadm != nil {
				adm = cadm
				break
			}
		}
	}

	if adm != nil && adm.root_bone.handle != {} && engine.pool_valid(&w.transforms, adm.root_bone.handle) {
		search_root = engine.Transform_Handle(adm.root_bone.handle)
	} else if len(root_t.children) == 0 && root_t.parent.handle != {} {
		search_root = engine.Transform_Handle(root_t.parent.handle)
	}

	_do_bind :: proc(bones: ^Humanoid_Bones, root: engine.Transform_Handle) {
		bones.pelvis = _find_bone_in_tree(root, HUMANOID_ALIASES_PELVIS[:])
		bones.spine  = _find_bone_in_tree(root, HUMANOID_ALIASES_SPINE[:], {bones.pelvis})
		bones.chest  = _find_bone_in_tree(root, HUMANOID_ALIASES_CHEST[:], {bones.pelvis, bones.spine})
		bones.head   = _find_bone_in_tree(root, HUMANOID_ALIASES_HEAD[:], {bones.pelvis, bones.spine, bones.chest})

		bones.left_thigh = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_THIGH[:])
		bones.left_calf  = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_CALF[:], {bones.left_thigh})
		bones.left_foot  = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_FOOT[:], {bones.left_thigh, bones.left_calf})
		bones.left_toe   = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_TOE[:], {bones.left_thigh, bones.left_calf, bones.left_foot})

		bones.right_thigh = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_THIGH[:])
		bones.right_calf  = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_CALF[:], {bones.right_thigh})
		bones.right_foot  = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_FOOT[:], {bones.right_thigh, bones.right_calf})
		bones.right_toe   = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_TOE[:], {bones.right_thigh, bones.right_calf, bones.right_foot})

		bones.left_upperarm = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_UPPERARM[:])
		bones.left_lowerarm = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_LOWERARM[:], {bones.left_upperarm})
		bones.left_hand     = _find_bone_in_tree(root, HUMANOID_ALIASES_LEFT_HAND[:], {bones.left_upperarm, bones.left_lowerarm})

		bones.right_upperarm = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_UPPERARM[:])
		bones.right_lowerarm = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_LOWERARM[:], {bones.right_upperarm})
		bones.right_hand     = _find_bone_in_tree(root, HUMANOID_ALIASES_RIGHT_HAND[:], {bones.right_upperarm, bones.right_lowerarm})
	}

	bones.search_root = search_root
	_do_bind(bones, search_root)

	// If initial search root didn't bind, fall back to char_h or parent
	if bones.pelvis == {} && bones.left_thigh == {} && bones.right_thigh == {} {
		if search_root != char_h {
			bones.search_root = char_h
			_do_bind(bones, char_h)
		}
		if (bones.pelvis == {} && bones.left_thigh == {}) && root_t.parent.handle != {} {
			parent_h := engine.Transform_Handle(root_t.parent.handle)
			bones.search_root = parent_h
			_do_bind(bones, parent_h)
		}
	}

	bones.bound = (bones.pelvis != {} || bones.left_thigh != {} || bones.right_thigh != {})
	if bones.bound {
		skeleton_capture_rest_pose(bones, char_h)
	}
	return bones.bound
}


@(private)
_world_to_actor_local_pos :: proc(w_pos: [3]f32, c_pos: [3]f32, inv_r: quaternion128, c_scale: [3]f32) -> [3]f32 {
	delta := w_pos - c_pos
	unrot := linalg.quaternion128_mul_vector3(inv_r, delta)
	sx := c_scale.x != 0 ? c_scale.x : 1.0
	sy := c_scale.y != 0 ? c_scale.y : 1.0
	sz := c_scale.z != 0 ? c_scale.z : 1.0
	return {unrot.x / sx, unrot.y / sy, unrot.z / sz}
}

@(private)
_world_to_actor_local_rot :: proc(w_rot: [4]f32, inv_r: quaternion128) -> [4]f32 {
	q_w := safe_quat_native(engine.quat_to_native(safe_quat(w_rot)))
	return engine.quat_from_native(safe_quat_native(inv_r * q_w))
}

skeleton_capture_limb_rest :: proc(
	root_h, mid_h, tip_h: engine.Transform_Handle,
	char_h: engine.Transform_Handle,
) -> Limb_Rest_Pose {
	w := engine.ctx_world()
	if w == nil || char_h == {} do return {}
	if !engine.pool_valid(&w.transforms, engine.Handle(root_h)) do return {}
	if !engine.pool_valid(&w.transforms, engine.Handle(mid_h)) do return {}
	if !engine.pool_valid(&w.transforms, engine.Handle(tip_h)) do return {}

	char_tw := engine.transform_world(char_h)
	char_pos := char_tw.position
	char_rot := safe_quat_native(engine.quat_to_native(char_tw.rotation))
	char_scale := char_tw.scale
	inv_rot := linalg.quaternion_inverse(char_rot)

	r_pos := engine.transform_world_position(root_h)
	m_pos := engine.transform_world_position(mid_h)
	t_pos := engine.transform_world_position(tip_h)

	if math.is_nan(r_pos.x) || math.is_nan(m_pos.x) || math.is_nan(t_pos.x) {
		return {}
	}

	return Limb_Rest_Pose{
		root_pos = _world_to_actor_local_pos(r_pos, char_pos, inv_rot, char_scale),
		root_rot = _world_to_actor_local_rot(engine.transform_world_rotation(root_h), inv_rot),
		mid_pos  = _world_to_actor_local_pos(m_pos, char_pos, inv_rot, char_scale),
		mid_rot  = _world_to_actor_local_rot(engine.transform_world_rotation(mid_h), inv_rot),
		tip_pos  = _world_to_actor_local_pos(t_pos, char_pos, inv_rot, char_scale),
		tip_rot  = _world_to_actor_local_rot(engine.transform_world_rotation(tip_h), inv_rot),
		valid    = true,
	}
}

skeleton_capture_bone_rest :: proc(bone_h: engine.Transform_Handle, char_h: engine.Transform_Handle) -> Bone_Rest_Transform {
	w := engine.ctx_world()
	if w == nil || char_h == {} || bone_h == {} do return {}
	if !engine.pool_valid(&w.transforms, engine.Handle(bone_h)) do return {}

	char_tw := engine.transform_world(char_h)
	char_pos := char_tw.position
	char_rot := safe_quat_native(engine.quat_to_native(char_tw.rotation))
	char_scale := char_tw.scale
	inv_rot := linalg.quaternion_inverse(char_rot)

	b_pos := engine.transform_world_position(bone_h)
	if math.is_nan(b_pos.x) || math.is_nan(b_pos.y) || math.is_nan(b_pos.z) {
		return {}
	}

	return Bone_Rest_Transform{
		pos   = _world_to_actor_local_pos(b_pos, char_pos, inv_rot, char_scale),
		rot   = _world_to_actor_local_rot(engine.transform_world_rotation(bone_h), inv_rot),
		valid = true,
	}
}

skeleton_capture_rest_pose :: proc(bones: ^Humanoid_Bones, char_h: engine.Transform_Handle) {
	w := engine.ctx_world()
	// Derive actor-local rest transforms from the authoritative bind skeleton (`mesh.skeleton`)
	// whenever available so Ctrl+Z, Play-Mode entry, or Scene reload never re-captures a live posed
	// character as its rest pose! Falls back to live scene bone transforms when no mesh skeleton exists.
	bind_names: []string
	bind_pos:   [][3]f32
	bind_rot:   [][4]f32
	has_bind := false
	if w != nil && char_h != {} {
		if mesh_guid, bound_part, found := _find_character_mesh_source(w, char_h, char_h); found && !engine.asset_guid_is_empty(mesh_guid) {
			jn: []string
			skel: engine.Skeleton_Data
			loaded := false
			if mesh, mok := engine.mesh_load(mesh_guid, bound_part); mok && mesh != nil && len(mesh.joint_names) > 0 && len(mesh.skeleton.parent_indices) > 0 {
				jn = mesh.joint_names
				skel = mesh.skeleton
				loaded = true
			} else if jn_cpu, _, sk_cpu, sk_ok := engine.mesh_load_skeleton(mesh_guid, bound_part, context.temp_allocator); sk_ok && len(jn_cpu) > 0 && len(sk_cpu.parent_indices) > 0 {
				jn = jn_cpu
				skel = sk_cpu
				loaded = true
			}
			if loaded {
				n := min(len(jn), min(len(skel.parent_indices), len(skel.topo_order)))
				if n > 0 {
					if len(skel.rest_actor_pos) >= n && len(skel.rest_actor_rot) >= n {
						bind_names = jn[:n]
						bind_pos   = skel.rest_actor_pos[:n]
						bind_rot   = skel.rest_actor_rot[:n]
						has_bind   = true
					} else if len(skel.rest_local_pos) >= n && len(skel.rest_local_rot) >= n && len(skel.rest_local_scale) >= n {
						rp := make([][3]f32, n, context.temp_allocator)
						rr := make([][4]f32, n, context.temp_allocator)
						rs := make([][3]f32, n, context.temp_allocator)
						fk_compute_actor_space(n, skel, skel.rest_local_pos, skel.rest_local_rot, skel.rest_local_scale, rp, rr, rs)
						bind_names = jn[:n]
						bind_pos   = rp
						bind_rot   = rr
						has_bind   = true
					}
				}
			}
		}
	}

	_capture_bone :: proc(
		w: ^engine.World, bone_h, char_h: engine.Transform_Handle,
		has_bind: bool, bind_names: []string, bind_pos: [][3]f32, bind_rot: [][4]f32,
	) -> Bone_Rest_Transform {
		if has_bind && w != nil && bone_h != {} {
			if bt := engine.pool_get(&w.transforms, engine.Handle(bone_h)); bt != nil && len(bt.name) > 0 {
				for nm, ji in bind_names {
					if strings.equal_fold(nm, bt.name) {
						return Bone_Rest_Transform{pos = bind_pos[ji], rot = safe_quat(bind_rot[ji]), valid = true}
					}
				}
				bt_norm := engine.mesh_normalize_bone_name(bt.name, context.temp_allocator)
				for nm, ji in bind_names {
					if engine.mesh_normalize_bone_name(nm, context.temp_allocator) == bt_norm {
						return Bone_Rest_Transform{pos = bind_pos[ji], rot = safe_quat(bind_rot[ji]), valid = true}
					}
				}
			}
		}
		return skeleton_capture_bone_rest(bone_h, char_h)
	}
	_capture_limb :: proc(
		w: ^engine.World, root_h, mid_h, tip_h, char_h: engine.Transform_Handle,
		has_bind: bool, bind_names: []string, bind_pos: [][3]f32, bind_rot: [][4]f32,
	) -> Limb_Rest_Pose {
		if has_bind {
			r := _capture_bone(w, root_h, char_h, true, bind_names, bind_pos, bind_rot)
			m := _capture_bone(w, mid_h, char_h, true, bind_names, bind_pos, bind_rot)
			t := _capture_bone(w, tip_h, char_h, true, bind_names, bind_pos, bind_rot)
			if r.valid && m.valid && t.valid {
				return Limb_Rest_Pose{
					root_pos = r.pos, root_rot = r.rot,
					mid_pos  = m.pos, mid_rot  = m.rot,
					tip_pos  = t.pos, tip_rot  = t.rot,
					valid    = true,
				}
			}
		}
		return skeleton_capture_limb_rest(root_h, mid_h, tip_h, char_h)
	}

	if bones.pelvis != {} do bones.pelvis_rest = _capture_bone(w, bones.pelvis, char_h, has_bind, bind_names, bind_pos, bind_rot)
	if bones.spine  != {} do bones.spine_rest  = _capture_bone(w, bones.spine,  char_h, has_bind, bind_names, bind_pos, bind_rot)
	if bones.chest  != {} do bones.chest_rest  = _capture_bone(w, bones.chest,  char_h, has_bind, bind_names, bind_pos, bind_rot)
	if bones.head   != {} do bones.head_rest   = _capture_bone(w, bones.head,   char_h, has_bind, bind_names, bind_pos, bind_rot)

	if bones.left_thigh != {} && bones.left_calf != {} && bones.left_foot != {} {
		bones.left_leg_rest = _capture_limb(w, bones.left_thigh, bones.left_calf, bones.left_foot, char_h, has_bind, bind_names, bind_pos, bind_rot)
	}
	if bones.right_thigh != {} && bones.right_calf != {} && bones.right_foot != {} {
		bones.right_leg_rest = _capture_limb(w, bones.right_thigh, bones.right_calf, bones.right_foot, char_h, has_bind, bind_names, bind_pos, bind_rot)
	}
	if bones.left_upperarm != {} && bones.left_lowerarm != {} && bones.left_hand != {} {
		bones.left_arm_rest = _capture_limb(w, bones.left_upperarm, bones.left_lowerarm, bones.left_hand, char_h, has_bind, bind_names, bind_pos, bind_rot)
	}
	if bones.right_upperarm != {} && bones.right_lowerarm != {} && bones.right_hand != {} {
		bones.right_arm_rest = _capture_limb(w, bones.right_upperarm, bones.right_lowerarm, bones.right_hand, char_h, has_bind, bind_names, bind_pos, bind_rot)
	}

	if bones.left_toe  != {} do bones.left_toe_rest  = _capture_bone(w, bones.left_toe,  char_h, has_bind, bind_names, bind_pos, bind_rot)
	if bones.right_toe != {} do bones.right_toe_rest = _capture_bone(w, bones.right_toe, char_h, has_bind, bind_names, bind_pos, bind_rot)
	bones.rest_captured = true
}

// Backward-compatibility wrapper for ControlRig when HumanoidIkSolver is not attached
skeleton_apply_controls :: proc(bones: ^Humanoid_Bones, char_h: engine.Transform_Handle, rig: ^ControlRig) {
	humanoid_ik_solve(
		bones,
		char_h,
		rig,
		look_at_max_angle = 85.0,
		wrist_twist_ratio = 0.5,
	)
}

