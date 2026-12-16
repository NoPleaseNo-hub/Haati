package control_rig

import "base:runtime"
import "core:mem"
import "core:sync"
import engine "haati:engine"

Humanoid_Bone_Slot :: enum u8 {
	Pelvis = 0,
	Spine,
	Chest,
	Head,

	Left_Thigh,
	Left_Calf,
	Left_Foot,
	Left_Toe,

	Right_Thigh,
	Right_Calf,
	Right_Foot,
	Right_Toe,

	Left_UpperArm,
	Left_LowerArm,
	Left_Hand,

	Right_UpperArm,
	Right_LowerArm,
	Right_Hand,
}

HUMANOID_SLOT_COUNT :: len(Humanoid_Bone_Slot)
HUMANOID_MAX_ALIASES :: 20

// Compact zero-allocation humanoid joint index map resolved from Skeleton_Data.
Humanoid_Skeleton_Map :: struct {
	slots: [HUMANOID_SLOT_COUNT]i16,
	valid: bool,
}

// Canonical shared humanoid bone alias lists (alias priority order).
HUMANOID_ALIASES_PELVIS         := [?]string{"pelvis", "hips", "hip", "root_bone", "bip01_pelvis", "bip01_hips", "def-pelvis", "def-hips", "mixamorig:hips", "barriga", "piv_hips", "bones_pelvis", "j_bip_c_hips", "cc_base_pelvis", "cc_base_hip", "cog"}
HUMANOID_ALIASES_SPINE          := [?]string{"spine_01", "spine", "spine1", "spine_02", "mixamorig:spine", "def-spine", "bip01_spine", "bip01_spine1", "barriga.001", "vertebrae", "bones_spine", "j_bip_c_spine", "cc_base_spine01", "abdomen"}
HUMANOID_ALIASES_CHEST          := [?]string{"spine_02", "spine_03", "chest", "upper_chest", "mixamorig:spine1", "mixamorig:spine2", "def-spine.001", "def-spine.002", "def-chest", "bip01_spine2", "peito", "peito.001", "piv_chest", "sternum", "j_bip_c_chest", "cc_base_spine02"}
HUMANOID_ALIASES_HEAD           := [?]string{"head", "neck_01", "neck", "mixamorig:head", "def-head", "bip01_head", "cabeca", "bones_head", "j_bip_c_head", "cc_base_head"}

HUMANOID_ALIASES_LEFT_THIGH     := [?]string{"thigh_l", "leftupleg", "upper_leg.l", "thigh.l", "leg_l", "upperleg_l", "femur.l", "perna_l", "mixamorig:leftupleg", "def-thigh.l", "def-upper_leg.l", "bip01_l_thigh", "j_bip_l_upperleg", "cc_base_l_thigh", "l_thigh", "l_upleg"}
HUMANOID_ALIASES_LEFT_CALF      := [?]string{"calf_l", "leftleg", "shin.l", "calf.l", "knee_l", "lowerleg_l", "tibia.l", "antperna_l", "mixamorig:leftleg", "def-shin.l", "def-calf.l", "bip01_l_calf", "j_bip_l_lowerleg", "cc_base_l_calf", "l_calf", "l_shin"}
HUMANOID_ALIASES_LEFT_FOOT      := [?]string{"foot_l", "leftfoot", "foot.l", "ankle_l", "pe_l", "mixamorig:leftfoot", "def-foot.l", "def-ankle.l", "bip01_l_foot", "j_bip_l_foot", "cc_base_l_foot", "l_foot"}
HUMANOID_ALIASES_LEFT_TOE       := [?]string{"toe_l", "ball_l", "lefttoebase", "toe.l", "ball.l", "left_toe", "lefttoe", "ped_l", "mixamorig:lefttoebase", "def-toe.l", "bip01_l_toe0", "j_bip_l_toebase", "cc_base_l_toe", "l_toe"}

HUMANOID_ALIASES_RIGHT_THIGH    := [?]string{"thigh_r", "rightupleg", "upper_leg.r", "thigh.r", "leg_r", "upperleg_r", "femur.r", "perna_r", "mixamorig:rightupleg", "def-thigh.r", "def-upper_leg.r", "bip01_r_thigh", "j_bip_r_upperleg", "cc_base_r_thigh", "r_thigh", "r_upleg"}
HUMANOID_ALIASES_RIGHT_CALF     := [?]string{"calf_r", "rightleg", "shin.r", "calf.r", "knee_r", "lowerleg_r", "tibia.r", "antperna_r", "mixamorig:rightleg", "def-shin.r", "def-calf.r", "bip01_r_calf", "j_bip_r_lowerleg", "cc_base_r_calf", "r_calf", "r_shin"}
HUMANOID_ALIASES_RIGHT_FOOT     := [?]string{"foot_r", "rightfoot", "foot.r", "ankle_r", "pe_r", "mixamorig:rightfoot", "def-foot.r", "def-ankle.r", "bip01_r_foot", "j_bip_r_foot", "cc_base_r_foot", "r_foot"}
HUMANOID_ALIASES_RIGHT_TOE      := [?]string{"toe_r", "ball_r", "righttoebase", "toe.r", "ball.r", "right_toe", "righttoe", "ped_r", "mixamorig:righttoebase", "def-toe.r", "bip01_r_toe0", "j_bip_r_toebase", "cc_base_r_toe", "r_toe"}

HUMANOID_ALIASES_LEFT_UPPERARM  := [?]string{"upperarm_l", "leftarm", "upper_arm.l", "arm.l", "shoulder_l", "braco_l", "humerus.l", "mixamorig:leftarm", "def-upper_arm.l", "def-arm.l", "bip01_l_upperarm", "j_bip_l_upperarm", "cc_base_l_upperarm", "l_upperarm", "l_arm"}
HUMANOID_ALIASES_LEFT_LOWERARM  := [?]string{"lowerarm_l", "forearm_l", "leftforearm", "forearm.l", "elbow_l", "antbraco_l", "radius.l", "ulna.l", "mixamorig:leftforearm", "def-forearm.l", "bip01_l_forearm", "j_bip_l_lowerarm", "cc_base_l_forearm", "l_lowerarm", "l_forearm"}
HUMANOID_ALIASES_LEFT_HAND      := [?]string{"hand_l", "lefthand", "hand.l", "wrist_l", "mao_l", "mixamorig:lefthand", "def-hand.l", "bip01_l_hand", "j_bip_l_hand", "cc_base_l_hand", "l_hand", "l_wrist"}

HUMANOID_ALIASES_RIGHT_UPPERARM := [?]string{"upperarm_r", "rightarm", "upper_arm.r", "arm.r", "shoulder_r", "braco_r", "humerus.r", "mixamorig:rightarm", "def-upper_arm.r", "def-arm.r", "bip01_r_upperarm", "j_bip_r_upperarm", "cc_base_r_upperarm", "r_upperarm", "r_arm"}
HUMANOID_ALIASES_RIGHT_LOWERARM := [?]string{"lowerarm_r", "forearm_r", "rightforearm", "forearm.r", "elbow_r", "antbraco_r", "radius.r", "ulna.r", "mixamorig:rightforearm", "def-forearm.r", "bip01_r_forearm", "j_bip_r_lowerarm", "cc_base_r_forearm", "r_lowerarm", "r_forearm"}
HUMANOID_ALIASES_RIGHT_HAND     := [?]string{"hand_r", "righthand", "hand.r", "wrist_r", "mao_r", "mixamorig:righthand", "def-hand.r", "bip01_r_hand", "j_bip_r_hand", "cc_base_r_hand", "r_hand", "r_wrist"}

@(private = "file") _humanoid_exact_hashes: [HUMANOID_SLOT_COUNT][HUMANOID_MAX_ALIASES]u64
@(private = "file") _humanoid_norm_hashes:  [HUMANOID_SLOT_COUNT][HUMANOID_MAX_ALIASES]u64
@(private = "file") _humanoid_alias_counts: [HUMANOID_SLOT_COUNT]u8

@(private = "file") _HUMANOID_CACHE_SIZE :: 64
@(private = "file")
_Humanoid_Map_Cache_Entry :: struct {
	key:  u64,
	hmap: Humanoid_Skeleton_Map,
}
@(private = "file") _humanoid_cache_mu: sync.RW_Mutex
@(private = "file") _humanoid_cache:    [_HUMANOID_CACHE_SIZE]_Humanoid_Map_Cache_Entry

@(init)
_init_humanoid_alias_hashes :: proc "contextless" () {
	context = runtime.default_context()
	scratch_buf: [2048]u8
	arena: mem.Arena
	mem.arena_init(&arena, scratch_buf[:])
	scratch := mem.arena_allocator(&arena)

	slot_lists := [HUMANOID_SLOT_COUNT][]string{
		Humanoid_Bone_Slot.Pelvis         = HUMANOID_ALIASES_PELVIS[:],
		Humanoid_Bone_Slot.Spine          = HUMANOID_ALIASES_SPINE[:],
		Humanoid_Bone_Slot.Chest          = HUMANOID_ALIASES_CHEST[:],
		Humanoid_Bone_Slot.Head           = HUMANOID_ALIASES_HEAD[:],
		Humanoid_Bone_Slot.Left_Thigh     = HUMANOID_ALIASES_LEFT_THIGH[:],
		Humanoid_Bone_Slot.Left_Calf      = HUMANOID_ALIASES_LEFT_CALF[:],
		Humanoid_Bone_Slot.Left_Foot      = HUMANOID_ALIASES_LEFT_FOOT[:],
		Humanoid_Bone_Slot.Left_Toe       = HUMANOID_ALIASES_LEFT_TOE[:],
		Humanoid_Bone_Slot.Right_Thigh    = HUMANOID_ALIASES_RIGHT_THIGH[:],
		Humanoid_Bone_Slot.Right_Calf     = HUMANOID_ALIASES_RIGHT_CALF[:],
		Humanoid_Bone_Slot.Right_Foot     = HUMANOID_ALIASES_RIGHT_FOOT[:],
		Humanoid_Bone_Slot.Right_Toe      = HUMANOID_ALIASES_RIGHT_TOE[:],
		Humanoid_Bone_Slot.Left_UpperArm  = HUMANOID_ALIASES_LEFT_UPPERARM[:],
		Humanoid_Bone_Slot.Left_LowerArm  = HUMANOID_ALIASES_LEFT_LOWERARM[:],
		Humanoid_Bone_Slot.Left_Hand      = HUMANOID_ALIASES_LEFT_HAND[:],
		Humanoid_Bone_Slot.Right_UpperArm = HUMANOID_ALIASES_RIGHT_UPPERARM[:],
		Humanoid_Bone_Slot.Right_LowerArm = HUMANOID_ALIASES_RIGHT_LOWERARM[:],
		Humanoid_Bone_Slot.Right_Hand     = HUMANOID_ALIASES_RIGHT_HAND[:],
	}

	for aliases, si in slot_lists {
		cnt := min(len(aliases), HUMANOID_MAX_ALIASES)
		_humanoid_alias_counts[si] = u8(cnt)
		for ai in 0 ..< cnt {
			a := aliases[ai]
			_humanoid_exact_hashes[si][ai] = engine.mesh_hash_lower_fnv1a64(a)
			mem.arena_free_all(&arena)
			norm := engine.mesh_normalize_bone_name(a, scratch)
			_humanoid_norm_hashes[si][ai] = engine.mesh_hash_fnv1a64(norm)
		}
	}
}

// Worker-safe, zero-allocation humanoid joint resolver using precomputed FNV-1a64 tables
// and a fixed-size static RW-locked cache (O(1) on repeat calls, zero heap allocations).
// Searches exact lowercase hashes before normalized hashes, respecting alias priority
// (so e.g. `head` beats `neck`) and preventing two slots from claiming the same joint index.
humanoid_map_from_skeleton :: proc(skel: engine.Skeleton_Data) -> Humanoid_Skeleton_Map {
	res: Humanoid_Skeleton_Map
	for si in 0 ..< HUMANOID_SLOT_COUNT {
		res.slots[si] = -1
	}

	j_count := min(len(skel.joint_name_hashes), min(len(skel.joint_norm_hashes), len(skel.topo_order)))
	if j_count <= 0 do return res

	claimed: [512]bool
	eff_j := min(j_count, len(claimed))

	// Order- and index-exact 64-bit cache key (~30ns for 65 joints vs ~37k loop iterations).
	cache_key: u64 = 14695981039346656037
	for ji_u16 in skel.topo_order[:eff_j] {
		ji := int(ji_u16)
		h := ji >= 0 && ji < eff_j ? skel.joint_name_hashes[ji] : 0
		cache_key = (cache_key ~ h ~ (u64(ji) << 32)) * 1099511628211
	}
	if cache_key == 0 do cache_key = 1

	base_slot := int(cache_key & (_HUMANOID_CACHE_SIZE - 1))
	sync.rw_mutex_shared_lock(&_humanoid_cache_mu)
	for probe in 0 ..< 8 {
		e := _humanoid_cache[(base_slot + probe) & (_HUMANOID_CACHE_SIZE - 1)]
		if e.key == cache_key {
			sync.rw_mutex_shared_unlock(&_humanoid_cache_mu)
			return e.hmap
		}
		if e.key == 0 do break
	}
	sync.rw_mutex_shared_unlock(&_humanoid_cache_mu)

	for si in 0 ..< HUMANOID_SLOT_COUNT {
		acnt := int(_humanoid_alias_counts[si])
		matched: i16 = -1

		// Pass 1: exact lowercase hash match (alias-priority outer, topo_order inner)
		pass1: for ai in 0 ..< acnt {
			target_h := _humanoid_exact_hashes[si][ai]
			for ji_u16 in skel.topo_order[:eff_j] {
				ji := int(ji_u16)
				if ji < 0 || ji >= eff_j || claimed[ji] do continue
				if skel.joint_name_hashes[ji] == target_h {
					matched = i16(ji)
					break pass1
				}
			}
		}

		// Pass 2: normalized hash fallback
		if matched < 0 {
			pass2: for ai in 0 ..< acnt {
				target_nh := _humanoid_norm_hashes[si][ai]
				for ji_u16 in skel.topo_order[:eff_j] {
					ji := int(ji_u16)
					if ji < 0 || ji >= eff_j || claimed[ji] do continue
					if skel.joint_norm_hashes[ji] == target_nh {
						matched = i16(ji)
						break pass2
					}
				}
			}
		}

		if matched >= 0 {
			claimed[int(matched)] = true
			res.slots[si] = matched
		}
	}

	has_left_leg  := res.slots[int(Humanoid_Bone_Slot.Left_Thigh)] >= 0 && res.slots[int(Humanoid_Bone_Slot.Left_Calf)] >= 0 && res.slots[int(Humanoid_Bone_Slot.Left_Foot)] >= 0
	has_right_leg := res.slots[int(Humanoid_Bone_Slot.Right_Thigh)] >= 0 && res.slots[int(Humanoid_Bone_Slot.Right_Calf)] >= 0 && res.slots[int(Humanoid_Bone_Slot.Right_Foot)] >= 0
	res.valid = res.slots[int(Humanoid_Bone_Slot.Pelvis)] >= 0 || has_left_leg || has_right_leg

	sync.rw_mutex_lock(&_humanoid_cache_mu)
	stored := false
	for probe in 0 ..< 8 {
		idx := (base_slot + probe) & (_HUMANOID_CACHE_SIZE - 1)
		if _humanoid_cache[idx].key == 0 || _humanoid_cache[idx].key == cache_key {
			_humanoid_cache[idx] = _Humanoid_Map_Cache_Entry{key = cache_key, hmap = res}
			stored = true
			break
		}
	}
	if !stored {
		_humanoid_cache[base_slot] = _Humanoid_Map_Cache_Entry{key = cache_key, hmap = res}
	}
	sync.rw_mutex_unlock(&_humanoid_cache_mu)
	return res
}
