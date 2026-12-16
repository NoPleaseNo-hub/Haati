package control_rig

// =============================================================================
// HAND POSE DRIVER & DYNAMIC HAND BOX COLLIDER SOLVER
// =============================================================================
// Data-oriented, auto-calibrated hand & finger rig solver.
//
// Key Architectural Improvements over the Godot C# Prototype:
// 1. Auto-Calibrated Anatomical Axes (Zero Hardcoded Bone Roll Assumptions):
//    At bind time, computes the true 3D palm basis (Distal Finger Dir, Radial Knuckle
//    Row Dir, and Palmar Inward Normal) directly from the bind-pose joint positions,
//    then projects the exact Curl, Splay, Abduction, and Axial Roll axes into each
//    phalanx's local rest space. Left and Right hands are 100% symmetrical regardless
//    of how Blender/glTF rolled the bones.
// 2. Vector4 Finger Controls + One-Way Master Macro Drivers:
//    Each of the 4 fingers (Index, Middle, Ring, Pinky) is a [4]f32:
//      .x = Base (MCP) Curl, .y = Mid (PIP) Curl, .z = Tip (DIP) Curl, .w = Lateral Splay.
//    Master Curl / Claw / Spread write directly into the 4 finger vectors so you can
//    dial a master fist and immediately open individual fingers (Point, Trigger, etc.).
// 3. Aligned Anatomical Thumb (2D Pad + Sweep + Roll + 1-DOF Hinges):
//    All 3 thumb segments (thumb_01, thumb_02, thumb_03) share the same calibrated
//    trans-palmar flexion plane so curling thumb_02 and thumb_03 never corkscrews.
// 4. Dynamic Morphing Hand BoxCollider:
//    Each Hand_Pose_Profile carries a fitted BoxCollider (size + center), and the
//    driver can both blend the collider smoothly between poses AND mathematically
//    fit the BoxCollider to the live posed finger joints every frame.

import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import cgltf "vendor:cgltf"
import engine "haati:engine"
import motion "haati:packages/motion"
import physics3d "haati:packages/physics3d"

Hand_Pose_Preset :: enum i32 {
	Relaxed        = 0,
	Fist           = 1,
	Open_Palm      = 2,
	Point_Trigger  = 3,
	Pistol_Grip    = 4,
	Rifle_Grip     = 5,
	Claw_Grip      = 6,
	Lightning_Cast = 7,
	Custom         = 8,
}

Hand_Collider_Mode :: enum i32 {
	Pose_And_Auto     = 0, // Blends per-pose custom box and adapts to live finger curl/spread
	Auto_From_Fingers = 1, // Pure mathematical OBB fit around wrist + all 15 posed finger joints
	Custom_Pose_Box   = 2, // Uses the exact per-pose custom collider_size and collider_center
	Disabled          = 3, // Does not modify the hand's BoxCollider
}

// Universal Hand Pose Profile: works identically on Left and Right hands.
// Stores the pose name inline (POD value type) so copies, Undo snapshots, and folder cache
// invalidations never allocate or dangle.
Hand_Pose_Profile :: struct {
	name_buf:        [64]u8 `json:"-" inspect:"-"`,
	name_len:        u8     `json:"-" inspect:"-"`,

	// Thumb Controls (2D Abduction/Elevation + Sweep + Axial Roll + 2 Hinges)
	thumb_pos_2d:    [2]f32, // .x = Abduct/Spread (-1..1), .y = Distal/Up along palm (-1..1)
	thumb_sweep:     f32,    // 0 = neutral at side, 1 = swept across palm toward pinky
	thumb_roll:      f32,    // 0 = neutral, 1 = rolled into opposition facing fingers
	thumb_mid_curl:  f32,    // thumb_02 MCP hinge (0 = straight, 1 = 75 deg curl)
	thumb_tip_curl:  f32,    // thumb_03 IP hinge  (0 = straight, 1 = 90 deg curl)

	// 4 Fingers ([4]f32: .x = Base MCP, .y = Mid PIP, .z = Tip DIP, .w = Lateral Splay)
	index_finger:    [4]f32,
	middle_finger:   [4]f32,
	ring_finger:     [4]f32,
	pinky_finger:    [4]f32,

	// Per-Pose Hand BoxCollider Shape (in Canonical Left-Hand Local Coordinates:
	//   .x = Palmar/Dorsal Thickness, .y = Distal Length along fingers, .z = Radial/Ulnar Width)
	collider_size:   [3]f32,
	collider_center: [3]f32,
}

// Per-Hand Runtime & Authoring State
Hand_Side_State :: struct {
	preset:         Hand_Pose_Preset,
	master_curl:    f32,
	master_claw:    f32,
	master_spread:  f32,
	pose:           Hand_Pose_Profile,

	// Runtime smooth transition state
	blend_start:      Hand_Pose_Profile `json:"-" inspect:"-"`,
	blend_target:     Hand_Pose_Profile `json:"-" inspect:"-"`,
	blend_time:       f32 `json:"-" inspect:"-"`,
	blend_duration:   f32 `json:"-" inspect:"-"`,
	is_blending:      bool `json:"-" inspect:"-"`,
	authored_box_sig: u64 `inspect:"-"`,
}

// Auto-Calibrated Anatomical Finger Bone Cache for one hand (15 phalanges + 5 leaf tips)
Hand_Calibrated_Bones :: struct {
	hand_bone:        engine.Transform_Handle,
	// [5 digits: 0=Thumb, 1=Index, 2=Middle, 3=Ring, 4=Pinky][3 phalanges: 0=Proximal, 1=Intermediate, 2=Distal]
	phalanges:        [5][3]engine.Transform_Handle,
	leaf_tips:        [5]engine.Transform_Handle,

	rest_local_pos:   [5][3][3]f32,
	rest_local_rot:   [5][3][4]f32,
	segment_length:   [5][3]f32,

	// Calibrated unit rotation axes in each phalanx's own local rest frame:
	// - curl_axis_local: positive angle curls phalanx into the palm (or across palm for thumb)
	// - splay_axis_local: positive angle fans finger toward ulnar/pinky side (or abducts thumb outward)
	// - thumb_up_axis_local: positive angle elevates thumb distally toward fingers
	// - thumb_roll_axis_local: positive angle rolls thumb into opposition around its own bone length
	curl_axis_local:       [5][3][3]f32,
	splay_axis_local:      [5][3]f32,
	thumb_up_axis_local:   [3]f32,
	thumb_roll_axis_local: [3]f32,

	// Calibrated canonical hand-space basis (in hand_bone's local space):
	// Used to transform canonical collider_center & collider_size and fit live finger AABBs.
	palm_inward_local: [3]f32, // Unit vector pointing out of the palm (anterior)
	distal_local:      [3]f32, // Unit vector pointing from wrist to middle knuckle
	radial_local:      [3]f32, // Unit vector pointing from pinky knuckle to index/thumb knuckle
	distal_axis_local: [5][3]f32, // Unit bone-length axis in each distal phalanx's own local space

	bound:             bool,
}

@(component={menu="Animation/HandPoseDriver"})
@(typ_guid={guid = "c48e912a-7b3d-4f16-9a52-1d8e6f0b3c74"})
HandPoseDriver :: struct {
	using base:        engine.CompData,
	active:            bool,
	weight:            f32,
	mirror_hands:      bool,
	collider_mode:     Hand_Collider_Mode,

	left:              Hand_Side_State,
	right:             Hand_Side_State,

	// Runtime calibrated bone caches (never serialized to scene JSON)
	left_calib:          Hand_Calibrated_Bones `json:"-" inspect:"-"`,
	right_calib:         Hand_Calibrated_Bones `json:"-" inspect:"-"`,
	applied_pose_active: bool `json:"-" inspect:"-"`,
}

// =============================================================================
// FOLDER-BACKED POSE PRESET LIBRARY (Seeded from Godot Assets/HandPoses)
// =============================================================================

hand_pose_preset_filename :: proc(preset: Hand_Pose_Preset) -> string {
	switch preset {
	case .Relaxed:        return "Relaxed.mhpose"
	case .Fist:           return "Fist.mhpose"
	case .Open_Palm:      return "Open_Palm.mhpose"
	case .Point_Trigger:  return "Point_Trigger.mhpose"
	case .Pistol_Grip:    return "Pistol_Grip.mhpose"
	case .Rifle_Grip:     return "Rifle_Grip.mhpose"
	case .Claw_Grip:      return "Claw_Grip.mhpose"
	case .Lightning_Cast: return "Lightning_Cast.mhpose"
	case .Custom:         return ""
	}
	return ""
}

// Returns the default writable hand-pose folder: project `assets/hand_poses` when a user project is open,
// falling back to the built-in plugin library directory when editing the engine itself.
hand_poses_default_user_dir :: proc(allocator := context.temp_allocator) -> string {
	if proj := engine.active_project_root(context.temp_allocator); proj != "" {
		return strings.concatenate({strings.trim_right(proj, "/\\"), "/assets/hand_poses"}, allocator)
	}
	return strings.clone(HAND_POSES_DIR, allocator)
}

// Resolves `plugins/...` hand-pose folders relative to the engine root so running with
// CWD inside `haati/` or an external project never spawns an orphan `haati/plugins/` copy.
@(private = "file")
_resolve_hand_poses_dir :: proc(dir_path: string, allocator := context.temp_allocator) -> string {
	if len(dir_path) == 0 do return ""
	if strings.has_prefix(dir_path, "plugins/") || strings.has_prefix(dir_path, "plugins\\") {
		if engine.vfs_is_mounted() {
			norm, _ := strings.replace_all(dir_path, "\\", "/", context.temp_allocator)
			return strings.concatenate({"packages/", norm[len("plugins/"):]}, allocator)
		}
		return engine.engine_file_path(dir_path, allocator)
	}
	return dir_path
}

// Loads the pose from plugins/control_rig/assets/hand_poses/<Name>.mhpose if it exists on disk,
// falling back to the built-in calibrated defaults otherwise.
hand_pose_preset_get :: proc(preset: Hand_Pose_Preset, dir_path: string = HAND_POSES_DIR) -> Hand_Pose_Profile {
	fname := hand_pose_preset_filename(preset)
	resolved := _resolve_hand_poses_dir(dir_path, context.temp_allocator)
	if len(fname) > 0 && len(resolved) > 0 {
		full_path := fmt.tprintf("%s/%s", resolved, fname)
		if prof, ok := hand_pose_profile_load_from_disk(full_path, context.temp_allocator); ok {
			fb := hand_pose_builtin_fallback_get(preset)
			prof.name_buf = fb.name_buf
			prof.name_len = fb.name_len
			return prof
		}
	}
	return hand_pose_builtin_fallback_get(preset)
}

hand_pose_profile_name :: proc(p: ^Hand_Pose_Profile) -> string {
	if p == nil do return ""
	n := min(int(p.name_len), len(p.name_buf))
	return string(p.name_buf[:n])
}

hand_pose_profile_set_name :: proc(p: ^Hand_Pose_Profile, s: string) {
	if p == nil do return
	n := min(len(s), len(p.name_buf) - 1)
	p.name_buf = {}
	if n > 0 do copy(p.name_buf[:n], transmute([]u8)s[:n])
	p.name_len = u8(n)
}

@(private = "file")
_hpd_make_profile_with_name :: proc(name: string, base: Hand_Pose_Profile) -> Hand_Pose_Profile {
	out := base
	hand_pose_profile_set_name(&out, name)
	return out
}

hand_pose_builtin_fallback_get :: proc(preset: Hand_Pose_Preset) -> Hand_Pose_Profile {
	switch preset {
	case .Relaxed:
		return _hpd_make_profile_with_name("Relaxed", Hand_Pose_Profile{
			thumb_pos_2d    = {0.20, 0.15},
			thumb_sweep     = 0.20,
			thumb_roll      = 0.15,
			thumb_mid_curl  = 0.20,
			thumb_tip_curl  = 0.20,
			index_finger    = {0.20, 0.22, 0.20, -0.08},
			middle_finger   = {0.26, 0.28, 0.25, -0.01},
			ring_finger     = {0.32, 0.34, 0.30,  0.04},
			pinky_finger    = {0.38, 0.40, 0.35,  0.10},
			collider_size   = {0.052, 0.175, 0.105},
			collider_center = {0.012, 0.088, 0.004},
		})

	case .Fist:
		return _hpd_make_profile_with_name("Fist", Hand_Pose_Profile{
			thumb_pos_2d    = {-0.10, 0.35},
			thumb_sweep     = 0.65,
			thumb_roll      = 0.55,
			thumb_mid_curl  = 0.65,
			thumb_tip_curl  = 0.85,
			index_finger    = {1.00, 1.00, 0.95, 0.00},
			middle_finger   = {1.00, 1.00, 0.95, 0.00},
			ring_finger     = {1.00, 1.00, 0.95, 0.00},
			pinky_finger    = {1.00, 1.00, 0.95, 0.00},
			collider_size   = {0.078, 0.118, 0.096},
			collider_center = {0.024, 0.062, 0.000},
		})

	case .Open_Palm:
		return _hpd_make_profile_with_name("Open Palm", Hand_Pose_Profile{
			thumb_pos_2d    = {0.60, 0.05},
			thumb_sweep     = 0.00,
			thumb_roll      = 0.00,
			thumb_mid_curl  = 0.00,
			thumb_tip_curl  = 0.00,
			index_finger    = {0.00, 0.00, 0.00, -0.25},
			middle_finger   = {0.00, 0.00, 0.00, -0.04},
			ring_finger     = {0.00, 0.00, 0.00,  0.12},
			pinky_finger    = {0.00, 0.00, 0.00,  0.30},
			collider_size   = {0.038, 0.195, 0.145},
			collider_center = {0.002, 0.098, 0.008},
		})

	case .Point_Trigger:
		return _hpd_make_profile_with_name("Point / Trigger", Hand_Pose_Profile{
			thumb_pos_2d    = {0.05, 0.25},
			thumb_sweep     = 0.45,
			thumb_roll      = 0.40,
			thumb_mid_curl  = 0.50,
			thumb_tip_curl  = 0.65,
			index_finger    = {0.00, 0.02, 0.02,  0.00},
			middle_finger   = {0.95, 0.98, 0.92,  0.00},
			ring_finger     = {0.98, 1.00, 0.95,  0.00},
			pinky_finger    = {1.00, 1.00, 0.95,  0.00},
			collider_size   = {0.065, 0.190, 0.096},
			collider_center = {0.016, 0.094, 0.004},
		})

	case .Pistol_Grip:
		return _hpd_make_profile_with_name("Pistol Grip", Hand_Pose_Profile{
			thumb_pos_2d    = {0.20, 0.10},
			thumb_sweep     = 0.30,
			thumb_roll      = 0.30,
			thumb_mid_curl  = 0.40,
			thumb_tip_curl  = 0.40,
			index_finger    = {0.05, 0.35, 0.30, -0.05},
			middle_finger   = {0.90, 0.90, 0.90,  0.00},
			ring_finger     = {0.90, 0.90, 0.90,  0.00},
			pinky_finger    = {0.90, 0.90, 0.90,  0.00},
			collider_size   = {0.072, 0.155, 0.096},
			collider_center = {0.022, 0.078, 0.002},
		})

	case .Rifle_Grip:
		return _hpd_make_profile_with_name("Rifle Grip", Hand_Pose_Profile{
			thumb_pos_2d    = {0.20, 0.05},
			thumb_sweep     = 0.75,
			thumb_roll      = 0.65,
			thumb_mid_curl  = 0.75,
			thumb_tip_curl  = 0.80,
			index_finger    = {0.75, 0.75, 0.75, -0.05},
			middle_finger   = {0.85, 0.85, 0.85,  0.00},
			ring_finger     = {0.90, 0.90, 0.90,  0.00},
			pinky_finger    = {0.90, 0.90, 0.90,  0.00},
			collider_size   = {0.076, 0.132, 0.098},
			collider_center = {0.024, 0.068, 0.000},
		})

	case .Claw_Grip:
		return _hpd_make_profile_with_name("Claw Grip", Hand_Pose_Profile{
			thumb_pos_2d    = {0.35, 0.10},
			thumb_sweep     = 0.55,
			thumb_roll      = 0.50,
			thumb_mid_curl  = 0.45,
			thumb_tip_curl  = 0.85,
			index_finger    = {-0.30, 0.95, 0.95, -0.22},
			middle_finger   = {-0.30, 0.95, 0.95, -0.04},
			ring_finger     = {-0.30, 0.95, 0.95,  0.12},
			pinky_finger    = {-0.30, 0.95, 0.95,  0.28},
			collider_size   = {0.074, 0.155, 0.132},
			collider_center = {0.020, 0.078, 0.004},
		})

	case .Lightning_Cast:
		return _hpd_make_profile_with_name("Lightning Cast", Hand_Pose_Profile{
			thumb_pos_2d    = {0.75, 0.35},
			thumb_sweep     = 0.20,
			thumb_roll      = 0.20,
			thumb_mid_curl  = 0.55,
			thumb_tip_curl  = -0.25,
			index_finger    = {-0.40, 0.75, -0.25, -0.45},
			middle_finger   = {-0.40, 0.75, -0.25, -0.07},
			ring_finger     = {-0.40, 0.75, -0.25,  0.24},
			pinky_finger    = {-0.40, 0.75, -0.25,  0.55},
			collider_size   = {0.070, 0.172, 0.155},
			collider_center = {0.015, 0.086, 0.008},
		})

	case .Custom:
		return hand_pose_preset_get(.Relaxed)
	}
	return hand_pose_preset_get(.Relaxed)
}

// Linearly interpolates both finger joint values AND the hand BoxCollider shape!
hand_pose_profile_lerp :: proc(a, b: Hand_Pose_Profile, t: f32) -> Hand_Pose_Profile {
	alpha := math.clamp(t, 0.0, 1.0)
	return Hand_Pose_Profile{
		name_buf        = alpha < 0.5 ? a.name_buf : b.name_buf,
		name_len        = alpha < 0.5 ? a.name_len : b.name_len,
		thumb_pos_2d    = linalg.lerp(a.thumb_pos_2d, b.thumb_pos_2d, alpha),
		thumb_sweep     = math.lerp(a.thumb_sweep, b.thumb_sweep, alpha),
		thumb_roll      = math.lerp(a.thumb_roll, b.thumb_roll, alpha),
		thumb_mid_curl  = math.lerp(a.thumb_mid_curl, b.thumb_mid_curl, alpha),
		thumb_tip_curl  = math.lerp(a.thumb_tip_curl, b.thumb_tip_curl, alpha),
		index_finger    = linalg.lerp(a.index_finger, b.index_finger, alpha),
		middle_finger   = linalg.lerp(a.middle_finger, b.middle_finger, alpha),
		ring_finger     = linalg.lerp(a.ring_finger, b.ring_finger, alpha),
		pinky_finger    = linalg.lerp(a.pinky_finger, b.pinky_finger, alpha),
		collider_size   = linalg.lerp(a.collider_size, b.collider_size, alpha),
		collider_center = linalg.lerp(a.collider_center, b.collider_center, alpha),
	}
}

// =============================================================================
// COMBINABLE MACRO DRIVERS (CURL + CLAW + SPREAD) & PROFILE APPLICATION
// =============================================================================

// Computes the combined (Base MCP, Mid PIP, Tip DIP) knuckle vector from Master Curl and Master Claw.
// Master Curl flexes all 3 joints forward (+C), while Master Claw hyper-extends Base (-0.65*K)
// and tightly hooks Mid & Tip (+0.85*K), allowing full combination of both sliders!
@(private = "file")
_compute_curl_claw_vec :: #force_inline proc(curl, claw: f32) -> [3]f32 {
	return {
		curl - 0.65 * claw,
		curl + 0.85 * claw,
		curl + 0.85 * claw,
	}
}

// Infers master_curl, master_claw, and master_spread from a pose profile's finger vectors.
hand_side_infer_macros_from_pose :: proc(side: ^Hand_Side_State) {
	if side == nil do return
	avg_x  := (side.pose.index_finger.x + side.pose.middle_finger.x + side.pose.ring_finger.x + side.pose.pinky_finger.x) * 0.25
	avg_yz := (side.pose.index_finger.y + side.pose.middle_finger.y + side.pose.ring_finger.y + side.pose.pinky_finger.y +
	           side.pose.index_finger.z + side.pose.middle_finger.z + side.pose.ring_finger.z + side.pose.pinky_finger.z) * 0.125

	// Since avg_yz - avg_x = 1.50 * claw:
	inferred_claw := math.clamp((avg_yz - avg_x) / 1.50, 0.0, 1.0)
	inferred_curl := math.clamp(avg_x + 0.65 * inferred_claw, -0.35, 1.25)

	side.master_claw   = inferred_claw
	side.master_curl   = inferred_curl
	side.master_spread = math.clamp((side.pose.pinky_finger.w - side.pose.index_finger.w) / 1.55, -0.5, 1.0)
}

@(private = "file")
_hand_pose_finger_sig :: proc(p: Hand_Pose_Profile) -> u64 {
	h := u64(14695981039346656037)
	mix_f :: #force_inline proc(h: ^u64, v: f32) {
		h^ = (h^ ~ u64(transmute(u32)v)) * 1099511628211
	}
	mix_f(&h, p.thumb_pos_2d.x); mix_f(&h, p.thumb_pos_2d.y)
	mix_f(&h, p.thumb_sweep); mix_f(&h, p.thumb_roll); mix_f(&h, p.thumb_mid_curl); mix_f(&h, p.thumb_tip_curl)
	for v in ([4][4]f32{p.index_finger, p.middle_finger, p.ring_finger, p.pinky_finger}) {
		mix_f(&h, v.x); mix_f(&h, v.y); mix_f(&h, v.z); mix_f(&h, v.w)
	}
	return h == 0 ? 1 : h
}

hand_side_apply_profile :: proc(side: ^Hand_Side_State, prof: Hand_Pose_Profile, preset: Hand_Pose_Preset = .Custom) {
	if side == nil do return
	side.preset = preset
	side.pose   = prof
	hand_side_infer_macros_from_pose(side)
	side.is_blending = false
	if prof.collider_size.x >= 0.01 && prof.collider_size.y >= 0.01 && prof.collider_size.z >= 0.01 {
		side.authored_box_sig = _hand_pose_finger_sig(prof)
	} else {
		side.authored_box_sig = 0
	}
}

hand_side_apply_preset :: proc(side: ^Hand_Side_State, preset: Hand_Pose_Preset) {
	if side == nil do return
	side.preset = preset
	if preset != .Custom {
		hand_side_apply_profile(side, hand_pose_preset_get(preset), preset)
	}
	side.is_blending = false
}

// Smoothly transitions a hand from its current pose to `target` over `duration` seconds.
hand_side_blend_to_profile :: proc(side: ^Hand_Side_State, target: Hand_Pose_Profile, duration: f32 = 0.20) {
	if side == nil do return
	if duration <= 0.001 {
		hand_side_apply_profile(side, target, .Custom)
		return
	}
	side.blend_start    = side.pose
	side.blend_target   = target
	side.blend_time     = 0.0
	side.blend_duration = duration
	side.is_blending    = true
}

// Combinable Master Curl: updates master_curl and combines it with master_claw (plus any per-finger offsets!)
hand_side_set_master_curl :: proc(side: ^Hand_Side_State, curl: f32, include_thumb: bool = false) {
	if side == nil do return
	old_m := _compute_curl_claw_vec(side.master_curl, side.master_claw)
	side.master_curl = curl
	new_m := _compute_curl_claw_vec(side.master_curl, side.master_claw)
	delta := new_m - old_m

	side.preset = .Custom
	side.pose.index_finger.xyz  = linalg.clamp(side.pose.index_finger.xyz  + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.middle_finger.xyz = linalg.clamp(side.pose.middle_finger.xyz + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.ring_finger.xyz   = linalg.clamp(side.pose.ring_finger.xyz   + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.pinky_finger.xyz  = linalg.clamp(side.pose.pinky_finger.xyz  + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})

	if include_thumb {
		c := math.clamp(curl, 0.0, 1.0)
		side.pose.thumb_sweep    = math.lerp(f32(0.15), f32(0.65), c)
		side.pose.thumb_roll     = math.lerp(f32(0.10), f32(0.55), c)
		side.pose.thumb_mid_curl = math.lerp(f32(0.10), f32(0.65), c)
		side.pose.thumb_tip_curl = math.lerp(f32(0.10), f32(0.85), c)
	}
}

// Combinable Master Claw: extends MCP base while hooking PIP & DIP joints ON TOP OF current Master Curl!
hand_side_set_master_claw :: proc(side: ^Hand_Side_State, claw: f32) {
	if side == nil do return
	old_m := _compute_curl_claw_vec(side.master_curl, side.master_claw)
	side.master_claw = claw
	new_m := _compute_curl_claw_vec(side.master_curl, side.master_claw)
	delta := new_m - old_m

	side.preset = .Custom
	side.pose.index_finger.xyz  = linalg.clamp(side.pose.index_finger.xyz  + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.middle_finger.xyz = linalg.clamp(side.pose.middle_finger.xyz + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.ring_finger.xyz   = linalg.clamp(side.pose.ring_finger.xyz   + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
	side.pose.pinky_finger.xyz  = linalg.clamp(side.pose.pinky_finger.xyz  + delta, [3]f32{-0.45, -0.45, -0.45}, [3]f32{1.25, 1.25, 1.25})
}

// Combinable Master Spread: fans all 4 fingers apart (propagates into .w splay component)
hand_side_set_master_spread :: proc(side: ^Hand_Side_State, spread: f32) {
	if side == nil do return
	side.master_spread = spread
	side.preset = .Custom
	side.pose.index_finger.w  = -0.70 * spread
	side.pose.middle_finger.w = -0.10 * spread
	side.pose.ring_finger.w   =  0.35 * spread
	side.pose.pinky_finger.w  =  0.85 * spread
}

// =============================================================================
// COMPONENT LIFECYCLE
// =============================================================================

reset_HandPoseDriver :: proc(driver: ^HandPoseDriver) {
	driver.active = true
	driver.weight = 1.0
	driver.mirror_hands = false
	driver.collider_mode = .Pose_And_Auto
	hand_side_apply_preset(&driver.left, .Relaxed)
	hand_side_apply_preset(&driver.right, .Relaxed)
	driver.left_calib = {}
	driver.right_calib = {}
}

cleanup_HandPoseDriver :: proc(driver: ^HandPoseDriver) {
	engine.comp_zero(driver)
}

on_destroy_HandPoseDriver :: proc(driver: ^HandPoseDriver) {
	cleanup_HandPoseDriver(driver)
}

@(inspector_button={label="Rebind & Calibrate Hand Bones", row=-1})
hand_pose_driver_rebind :: proc(driver: ^HandPoseDriver) {
	if driver == nil do return
	driver.left_calib.bound = false
	driver.right_calib.bound = false
	hand_pose_driver_ensure_bound(driver)
	if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
}

// =============================================================================
// AUTO-CALIBRATED HAND & FINGER BONE BINDING
// =============================================================================

@(private = "file")
_calib_alive :: proc(c: ^Hand_Calibrated_Bones) -> bool {
	if !c.bound || c.hand_bone == {} do return false
	w := engine.ctx_world()
	if w == nil do return false
	if !engine.pool_valid(&w.transforms, engine.Handle(c.hand_bone)) do return false
	for d in 0 ..< 5 {
		for p in 0 ..< 3 {
			bh := c.phalanges[d][p]
			if bh != {} && !engine.pool_valid(&w.transforms, engine.Handle(bh)) do return false
		}
		if c.leaf_tips[d] != {} && !engine.pool_valid(&w.transforms, engine.Handle(c.leaf_tips[d])) do return false
	}
	return true
}

@(private = "file")
_find_finger_bone :: proc(root: engine.Transform_Handle, digit_name: string, index: int, is_left: bool) -> engine.Transform_Handle {
	side_char := "l" if is_left else "r"
	side_word := "left" if is_left else "right"

	// 3ds Max Bip01 naming: `finger0` = thumb, `finger1` = index, `finger2` = middle, `finger3` = ring, `finger4` = pinky;
	// phalanges are `finger<d>`, `finger<d>1`, `finger<d>2`.
	bip_digit := 1
	switch digit_name {
	case "thumb":  bip_digit = 0
	case "index":  bip_digit = 1
	case "middle": bip_digit = 2
	case "ring":   bip_digit = 3
	case "pinky":  bip_digit = 4
	}
	bip_phalanx := "" if index <= 1 else fmt.tprintf("%d", index - 1)

	// Common naming conventions across Quaternius UAL, Unreal Mannequin, Mixamo, Rigify, Blender, VRM, CC4, Bip01
	aliases := [10]string{
		fmt.tprintf("%s_0%d_%s", digit_name, index, side_char),
		fmt.tprintf("%s.0%d.%s", digit_name, index, side_char),
		fmt.tprintf("%s%d_%s", digit_name, index, side_char),
		fmt.tprintf("f_%s.0%d.%s", digit_name, index, side_char),
		fmt.tprintf("def-f_%s.0%d.%s", digit_name, index, side_char),
		fmt.tprintf("def-%s.0%d.%s", digit_name, index, side_char),
		fmt.tprintf("%shand%s%d", side_word, digit_name, index),
		fmt.tprintf("mixamorig:%shand%s%d", side_word, digit_name, index),
		fmt.tprintf("bip01_%s_finger%d%s", side_char, bip_digit, bip_phalanx),
		fmt.tprintf("%s_0%d.%s", digit_name, index, side_char),
	}
	return skeleton_find_bone_by_aliases(root, aliases[:])
}

@(private = "file")
_find_finger_leaf :: proc(root: engine.Transform_Handle, last_phalanx: engine.Transform_Handle, digit_name: string, is_left: bool) -> engine.Transform_Handle {
	w := engine.ctx_world()
	if w == nil do return {}
	// First check direct child of phalanx 03 (e.g. index_04_leaf_l or index_end)
	if last_phalanx != {} {
		if t := engine.pool_get(&w.transforms, engine.Handle(last_phalanx)); t != nil && len(t.children) > 0 {
			return engine.Transform_Handle(t.children[0].handle)
		}
	}
	side_char := "l" if is_left else "r"
	side_word := "left" if is_left else "right"
	aliases := [4]string{
		fmt.tprintf("%s_04_leaf_%s", digit_name, side_char),
		fmt.tprintf("%s_04_%s", digit_name, side_char),
		fmt.tprintf("%shand%s4", side_word, digit_name),
		fmt.tprintf("mixamorig:%shand%s4", side_word, digit_name),
	}
	return skeleton_find_bone_by_aliases(root, aliases[:])
}

safe_normalize :: #force_inline proc(v: [3]f32, fallback := [3]f32{0, 1, 0}) -> [3]f32 {
	len_sq := linalg.length2(v)
	if len_sq > 1e-8 && !math.is_nan(len_sq) && !math.is_inf(len_sq) {
		return v * (1.0 / math.sqrt(len_sq))
	}
	return fallback
}

@(private = "package")
_find_character_mesh_source :: proc(
	w:           ^engine.World,
	owner:       engine.Transform_Handle,
	search_root: engine.Transform_Handle,
) -> (mesh_guid: engine.Asset_GUID, part: i32, ok: bool) {
	check_smr_on :: proc(h: engine.Transform_Handle) -> (engine.Asset_GUID, i32, bool) {
		if h == {} do return {}, 0, false
		if _, smr := engine.transform_get_comp(h, engine.SkinnedMeshRenderer); smr != nil {
			if _, mf := engine.transform_get_comp(h, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
				p, pok := engine.mesh_filter_part(mf)
				return mf.mesh.guid, p if pok else smr.bound_part, true
			}
		}
		return {}, 0, false
	}

	if g, p, found := check_smr_on(owner); found do return g, p, true
	if search_root != {} && search_root != owner {
		if g, p, found := check_smr_on(search_root); found do return g, p, true
	}
	// Check direct children of owner/search_root (common glTF layout: root -> {Body_SMR, Armature}).
	for root_h in ([2]engine.Transform_Handle{owner, search_root}) {
		if root_h == {} do continue
		if rt := engine.pool_get(&w.transforms, engine.Handle(root_h)); rt != nil {
			for ch in rt.children {
				if g, p, found := check_smr_on(engine.Transform_Handle(ch.handle)); found do return g, p, true
			}
		}
	}
	// Scan SkinnedMeshRenderers matching owner or root_bone.
	smr_it := engine.pool_iterator(engine.skinned_mesh_renderers(w))
	for smr, _ in engine.pool_next(&smr_it) {
		if smr.owner == owner || smr.owner == search_root ||
			(search_root != {} && smr.root_bone.handle == engine.Handle(search_root)) {
			if g, p, found := check_smr_on(engine.Transform_Handle(smr.owner)); found do return g, p, true
		}
	}
	// Legacy fallback: ArmatureDeformedMesh.
	_, adm := engine.transform_get_comp(owner, ArmatureDeformedMesh)
	if adm == nil && search_root != {} && search_root != owner {
		_, adm = engine.transform_get_comp(search_root, ArmatureDeformedMesh)
	}
	if adm == nil {
		it := engine.pool_iterator(armature_deformed_meshes(w))
		for candidate, _ in engine.pool_next(&it) {
			if candidate.owner == owner || candidate.root_bone.handle == engine.Handle(search_root) {
				adm = candidate
				break
			}
		}
	}
	if adm != nil {
		mg := adm.mesh
		if engine.asset_guid_is_empty(mg) {
			if _, mf := engine.transform_get_comp(engine.Transform_Handle(adm.owner), engine.MeshFilter); mf != nil {
				mg = mf.mesh.guid
			}
		}
		if !engine.asset_guid_is_empty(mg) do return mg, adm.bound_part, true
	}
	return {}, 0, false
}

@(private = "file")
_restore_hand_phalanges_to_bind_pose :: proc(owner: engine.Transform_Handle, search_root: engine.Transform_Handle, calib: ^Hand_Calibrated_Bones) {
	w := engine.ctx_world()
	if w == nil || owner == {} do return

	mesh_guid, bound_part, found_mesh := _find_character_mesh_source(w, owner, search_root)
	if !found_mesh || engine.asset_guid_is_empty(mesh_guid) do return

	// 1. Primary path: Reconstruct exact bind-pose local position & rotation from the engine's
	//    imported binary mesh cache (`mesh.inverse_binds`), falling back to headless skeleton load.
	joint_names: []string
	inverse_binds: []matrix[4, 4]f32
	if mesh, mok := engine.mesh_load(mesh_guid, bound_part); mok && mesh != nil && len(mesh.joint_names) > 0 && len(mesh.inverse_binds) > 0 {
		joint_names = mesh.joint_names
		inverse_binds = mesh.inverse_binds
	} else if jn, ib, _, sk_ok := engine.mesh_load_skeleton(mesh_guid, bound_part, context.temp_allocator); sk_ok && len(jn) > 0 && len(ib) > 0 {
		joint_names = jn
		inverse_binds = ib
	}

	if len(joint_names) > 0 && len(inverse_binds) > 0 {
		n_joints := min(len(joint_names), len(inverse_binds))
		bind_mats := make([]matrix[4, 4]f32, n_joints, context.temp_allocator)
		for i in 0 ..< n_joints {
			det := linalg.determinant(inverse_binds[i])
			if math.is_nan(det) || math.is_inf(det, 0) || abs(det) < 1e-15 {
				bind_mats[i] = linalg.MATRIX4F32_IDENTITY
			} else {
				bind_mats[i] = linalg.inverse(inverse_binds[i])
			}
		}

		_find_joint_idx :: proc(names: []string, count: int, target: string) -> int {
			for i in 0 ..< count {
				if strings.equal_fold(names[i], target) do return i
			}
			return -1
		}

		actor_tw := engine.transform_world(owner)
		actor_world := engine.trs_matrix(actor_tw.position, actor_tw.rotation, actor_tw.scale)
		restored_any := false
		for d in 0 ..< 5 {
			for p in 0 ..< 3 {
				bh := calib.phalanges[d][p]
				if bh == {} do continue
				bt := engine.pool_get(&w.transforms, engine.Handle(bh))
				if bt == nil || bt.parent.handle == {} do continue

				b_idx := _find_joint_idx(joint_names, n_joints, bt.name)
				if b_idx < 0 do continue

				p_idx := -1
				scene_parent := engine.Transform_Handle(bt.parent.handle)
				if pt := engine.pool_get(&w.transforms, bt.parent.handle); pt != nil {
					p_idx = _find_joint_idx(joint_names, n_joints, pt.name)
				}

				m_bone := bind_mats[b_idx]
				m_local: matrix[4, 4]f32
				if p_idx >= 0 {
					m_parent := bind_mats[p_idx]
					p_det := linalg.determinant(m_parent)
					if math.is_nan(p_det) || math.is_inf(p_det, 0) || abs(p_det) < 1e-15 do continue
					m_local = linalg.inverse(m_parent) * m_bone
				} else if scene_parent != owner && engine.pool_valid(&w.transforms, engine.Handle(scene_parent)) {
					ptw := engine.transform_world(scene_parent)
					pw := engine.trs_matrix(ptw.position, ptw.rotation, ptw.scale)
					p_det := linalg.determinant(pw)
					if math.is_nan(p_det) || math.is_inf(p_det, 0) || abs(p_det) < 1e-15 do continue
					m_local = linalg.inverse(pw) * (actor_world * m_bone)
				} else {
					m_local = m_bone
				}

				local_pos, local_rot, _ := engine.trs_decompose(m_local)
				lp_len2 := linalg.length2(local_pos)
				if !math.is_nan(lp_len2) && !math.is_inf(lp_len2, 0) && lp_len2 > 1e-10 {
					bt.position = local_pos
				}
				bt.rotation = safe_quat(local_rot)
				engine.wg_mark_transform_dirty(engine.Handle(bh))
				restored_any = true
			}
		}
		if restored_any do return
	}

	// 2. Headless / unit-test fallback (when gfx.device() == nil so mesh_load returns false):
	//    Read bind-pose node transforms directly from the source model file if available.
	if source_path, path_ok := engine.asset_db_get_path(uuid.Identifier(mesh_guid)); path_ok {
		path_c := strings.clone_to_cstring(source_path, context.temp_allocator)
		opts := cgltf.options{}
		if data, parse_res := cgltf.parse_file(opts, path_c); parse_res == .success {
			defer cgltf.free(data)
			for d in 0 ..< 5 {
				for p in 0 ..< 3 {
					bh := calib.phalanges[d][p]
					if bh == {} do continue
					bt := engine.pool_get(&w.transforms, engine.Handle(bh))
					if bt == nil || bt.parent.handle == {} do continue
					for &node in data.nodes {
						if node.name != nil && strings.equal_fold(string(node.name), bt.name) {
							if node.has_translation do bt.position = node.translation
							bt.rotation = node.rotation if node.has_rotation else [4]f32{0, 0, 0, 1}
							engine.wg_mark_transform_dirty(engine.Handle(bh))
							break
						}
					}
				}
			}
		}
	}
}

@(private = "file")
_calibrate_single_hand :: proc(calib: ^Hand_Calibrated_Bones, owner: engine.Transform_Handle, search_root: engine.Transform_Handle, hand_h: engine.Transform_Handle, is_left: bool) -> bool {
	w := engine.ctx_world()
	if w == nil || hand_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(hand_h)) do return false

	calib^ = {}
	calib.hand_bone = hand_h

	digit_names := [5]string{"thumb", "index", "middle", "ring", "pinky"}
	found_digits := 0

	// Search within the hand subtree first for speed and precision, falling back to search_root
	for d in 0 ..< 5 {
		for p in 0 ..< 3 {
			bh := _find_finger_bone(hand_h, digit_names[d], p + 1, is_left)
			if bh == {} do bh = _find_finger_bone(search_root, digit_names[d], p + 1, is_left)
			calib.phalanges[d][p] = bh
		}
		if calib.phalanges[d][0] != {} && calib.phalanges[d][1] != {} && calib.phalanges[d][2] != {} {
			found_digits += 1
		}
		calib.leaf_tips[d] = _find_finger_leaf(hand_h, calib.phalanges[d][2], digit_names[d], is_left)
	}

	if found_digits == 0 do return false

	// CRITICAL FIX: Ensure the 15 finger phalanges are in their authentic uncurled bind pose
	// before measuring rest_local_rot, joint_wpos, and curl/splay axes! Otherwise, if a scene
	// was saved while the character's hands were already curled into a Fist, calibrating from
	// the curled transforms corrupts the axes and double-curls the mesh on first interaction!
	_restore_hand_phalanges_to_bind_pose(owner, search_root, calib)

	// Capture rest local transforms and world positions of all joints
	actor_scale := f32(1.0)
	if owner != {} && engine.pool_valid(&w.transforms, engine.Handle(owner)) {
		atw := engine.transform_world(owner)
		as := max(max(abs(atw.scale.x), abs(atw.scale.y)), abs(atw.scale.z))
		if as > 1e-4 && !math.is_nan(as) && !math.is_inf(as, 0) do actor_scale = as
	}
	inv_actor_scale := f32(1.0) / actor_scale

	joint_wpos: [5][4][3]f32
	joint_wrot: [5][3]quaternion128

	for d in 0 ..< 5 {
		for p in 0 ..< 3 {
			bh := calib.phalanges[d][p]
			if bh == {} do continue
			if bt := engine.pool_get(&w.transforms, engine.Handle(bh)); bt != nil {
				calib.rest_local_pos[d][p] = bt.position
				calib.rest_local_rot[d][p] = safe_quat(bt.rotation)
			}
			joint_wpos[d][p] = engine.transform_world_position(bh)
			joint_wrot[d][p] = safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(bh)))
		}
		// Tip position (04_leaf or extrapolated from 02 -> 03)
		if calib.leaf_tips[d] != {} {
			joint_wpos[d][3] = engine.transform_world_position(calib.leaf_tips[d])
		} else if calib.phalanges[d][1] != {} && calib.phalanges[d][2] != {} {
			dir_12 := joint_wpos[d][2] - joint_wpos[d][1]
			joint_wpos[d][3] = joint_wpos[d][2] + dir_12 * 0.85
		}
		for p in 0 ..< 3 {
			// Store canonical 1.0-actor-scale meters so scaling the actor post-calibration stays accurate!
			calib.segment_length[d][p] = linalg.distance(joint_wpos[d][p], joint_wpos[d][p + 1]) * inv_actor_scale
			if calib.segment_length[d][p] < 0.005 do calib.segment_length[d][p] = 0.030
		}
	}

	// -------------------------------------------------------------------------
	// 1. DERIVE TRUE ANATOMICAL PALM BASIS IN WORLD SPACE
	// -------------------------------------------------------------------------
	hand_wpos := engine.transform_world_position(hand_h)
	hand_wrot := safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(hand_h)))
	inv_hand_wrot := linalg.quaternion_inverse(hand_wrot)

	// Distal direction: wrist -> middle knuckle (or index knuckle fallback)
	mid_knuckle := joint_wpos[2][0] if calib.phalanges[2][0] != {} else joint_wpos[1][0]
	distal_w := safe_normalize(mid_knuckle - hand_wpos, {0, 1, 0})

	// Radial direction across knuckles: pinky_01 -> index_01 (orthogonalized against distal_w)
	across_raw := joint_wpos[1][0] - joint_wpos[4][0]
	across_ortho := across_raw - distal_w * linalg.dot(across_raw, distal_w)
	radial_w := safe_normalize(across_ortho, {0, 0, 1})

	// Palmar inward normal (pointing out of the palm):
	// By right-hand rule on human anatomy:
	// - Left hand:  distal_w x radial_w points out of the palm
	// - Right hand: radial_w x distal_w points out of the palm
	palmar_w := safe_normalize(
		linalg.cross(distal_w, radial_w) if is_left else linalg.cross(radial_w, distal_w),
		{1, 0, 0},
	)

	// Verify palmar_w using thumb_01 position (the thumb base always sits on the palmar-radial side of the hand)
	if calib.phalanges[0][0] != {} && calib.phalanges[1][0] != {} {
		thumb_offset := joint_wpos[0][0] - joint_wpos[1][0]
		if linalg.dot(thumb_offset, palmar_w) < -0.005 * actor_scale {
			palmar_w = -palmar_w
		}
	}

	// Store canonical basis in hand_bone's local space for dynamic BoxCollider fitting & mirroring
	calib.palm_inward_local = safe_normalize(linalg.quaternion128_mul_vector3(inv_hand_wrot, palmar_w), {1, 0, 0})
	calib.distal_local      = safe_normalize(linalg.quaternion128_mul_vector3(inv_hand_wrot, distal_w), {0, 1, 0})
	calib.radial_local      = safe_normalize(linalg.quaternion128_mul_vector3(inv_hand_wrot, radial_w), {0, 0, 1})

	// -------------------------------------------------------------------------
	// 2. CALIBRATE THE 4 FINGERS (Index=1, Middle=2, Ring=3, Pinky=4)
	// -------------------------------------------------------------------------
	for d in 1 ..= 4 {
		for p in 0 ..< 3 {
			if calib.phalanges[d][p] == {} do continue
			inv_q := linalg.quaternion_inverse(joint_wrot[d][p])

			// Bone length vector in world space
			bone_dir_w := safe_normalize(joint_wpos[d][p + 1] - joint_wpos[d][p], distal_w)
			if p == 2 {
				calib.distal_axis_local[d] = safe_normalize(linalg.quaternion128_mul_vector3(inv_q, bone_dir_w), {0, 1, 0})
			}

			// Positive Curl rotates bone_dir_w toward palmar_w: axis = normalize(bone_dir_w x palmar_w)
			curl_w := safe_normalize(linalg.cross(bone_dir_w, palmar_w), radial_w)
			calib.curl_axis_local[d][p] = safe_normalize(linalg.quaternion128_mul_vector3(inv_q, curl_w), {1, 0, 0})

			if p == 0 {
				// Positive Splay (.w > 0) rotates bone_dir_w toward ulnar/pinky side (-radial_w):
				// axis = normalize(bone_dir_w x (-radial_w))
				splay_w := safe_normalize(linalg.cross(bone_dir_w, -radial_w), palmar_w)
				calib.splay_axis_local[d] = safe_normalize(linalg.quaternion128_mul_vector3(inv_q, splay_w), {0, 0, 1})
			}
		}
	}

	// -------------------------------------------------------------------------
	// 3. CALIBRATE THE THUMB (d = 0: thumb_01, thumb_02, thumb_03)
	// -------------------------------------------------------------------------
	if calib.phalanges[0][0] != {} {
		thumb_base_w := joint_wpos[0][0]
		thumb_tip_w  := joint_wpos[0][3]
		thumb_dir_w  := safe_normalize(thumb_tip_w - thumb_base_w, safe_normalize(distal_w + radial_w, {0, 1, 0}))

		// Anatomical thumb sweep/flexion target: sweeps across the palm toward the ring/pinky knuckle on the palmar side
		pinch_target_w := joint_wpos[3][0] + palmar_w * (0.035 * actor_scale)
		inward_sweep_w := safe_normalize(pinch_target_w - thumb_base_w, palmar_w)

		// Shared anatomical thumb flexion hinge axis (rotates thumb_dir_w across palm toward pinch_target_w)
		thumb_flex_axis_w := safe_normalize(linalg.cross(thumb_dir_w, inward_sweep_w), distal_w)

		// Thumb abduction / spread axis (rotates thumb_dir_w outward away from palm/index toward +radial_w)
		outward_abduct_w := safe_normalize(radial_w * 0.80 - palmar_w * 0.40, radial_w)
		thumb_abduct_axis_w := safe_normalize(linalg.cross(thumb_dir_w, outward_abduct_w), palmar_w)

		// Thumb elevation axis (moves thumb distally up over curled fingers vs down toward wrist)
		thumb_up_axis_w := safe_normalize(linalg.cross(thumb_dir_w, distal_w), radial_w)

		inv_q0 := linalg.quaternion_inverse(joint_wrot[0][0])
		calib.splay_axis_local[0]    = safe_normalize(linalg.quaternion128_mul_vector3(inv_q0, thumb_abduct_axis_w), {0, 0, 1})
		calib.thumb_up_axis_local    = safe_normalize(linalg.quaternion128_mul_vector3(inv_q0, thumb_up_axis_w), {1, 0, 0})

		// Thumb axial roll axis (rotates around thumb_01's own bone length into opposition)
		d0_w := safe_normalize(joint_wpos[0][1] - joint_wpos[0][0], thumb_dir_w)
		// Ensure positive roll rotates thumb pad toward fingers (right-hand rule along +d0_w or -d0_w)
		roll_sign: f32 = -1.0 if is_left else 1.0
		calib.thumb_roll_axis_local = safe_normalize(linalg.quaternion128_mul_vector3(inv_q0, d0_w * roll_sign), {0, 1, 0})

		// Project the exact same anatomical flexion plane into thumb_01, thumb_02, and thumb_03!
		for p in 0 ..< 3 {
			if calib.phalanges[0][p] == {} do continue
			inv_qp := linalg.quaternion_inverse(joint_wrot[0][p])
			calib.curl_axis_local[0][p] = safe_normalize(linalg.quaternion128_mul_vector3(inv_qp, thumb_flex_axis_w), {1, 0, 0})
			if p == 2 {
				d2_w := safe_normalize(joint_wpos[0][3] - joint_wpos[0][2], thumb_dir_w)
				calib.distal_axis_local[0] = safe_normalize(linalg.quaternion128_mul_vector3(inv_qp, d2_w), {0, 1, 0})
			}
		}
	}

	calib.bound = true
	return true
}

hand_pose_driver_ensure_bound :: proc(driver: ^HandPoseDriver) -> bool {
	if driver == nil || driver.owner == {} do return false
	if _calib_alive(&driver.left_calib) && _calib_alive(&driver.right_calib) {
		return true
	}

	w := engine.ctx_world()
	if w == nil do return false

	// Resolve Humanoid_Bones from sibling ControlRig pointer if available, else bind locally
	local_bones: Humanoid_Bones
	bones: ^Humanoid_Bones = nil
	if _, rig := engine.transform_get_comp(driver.owner, ControlRig); rig != nil {
		bones = control_rig_ensure_bones(rig)
	} else {
		skeleton_bind_humanoid(&local_bones, driver.owner)
		bones = &local_bones
	}
	if bones == nil || !bones.bound do return false

	search_root := bones.search_root != {} ? bones.search_root : driver.owner

	newly_calibrated := false
	if !_calib_alive(&driver.left_calib) && bones.left_hand != {} {
		if _calibrate_single_hand(&driver.left_calib, driver.owner, search_root, bones.left_hand, true) {
			newly_calibrated = true
		}
	}
	if !_calib_alive(&driver.right_calib) && bones.right_hand != {} {
		if _calibrate_single_hand(&driver.right_calib, driver.owner, search_root, bones.right_hand, false) {
			newly_calibrated = true
		}
	}

	// Re-apply the current hand pose immediately after bind-pose calibration so the fingers
	// seamlessly display their active Hand_Pose_Profile without waiting for a slider drag.
	if newly_calibrated && driver.enabled && driver.active && driver.weight > 0.001 {
		if driver.mirror_hands {
			driver.right.preset        = driver.left.preset
			driver.right.master_curl   = driver.left.master_curl
			driver.right.master_claw   = driver.left.master_claw
			driver.right.master_spread = driver.left.master_spread
			driver.right.pose          = driver.left.pose
		}
		_solve_single_hand(&driver.left_calib, &driver.left, driver.weight, driver.collider_mode, driver.owner)
		_solve_single_hand(&driver.right_calib, &driver.right, driver.weight, driver.collider_mode, driver.owner)
		if _, adm := engine.transform_get_comp(driver.owner, ArmatureDeformedMesh); adm != nil {
			adm.posed_frame = max(u64)
		}
	}

	return driver.left_calib.bound || driver.right_calib.bound
}

// =============================================================================
// REAL-TIME FINGER ARTICULATION & DYNAMIC HAND BOX COLLIDER SOLVER
// =============================================================================

@(private = "file")
_solve_single_hand :: proc(
	calib: ^Hand_Calibrated_Bones,
	side: ^Hand_Side_State,
	weight: f32,
	collider_mode: Hand_Collider_Mode,
	actor_h: engine.Transform_Handle = {},
) {
	if !calib.bound || calib.hand_bone == {} do return
	w := engine.ctx_world()
	if w == nil || !engine.pool_valid(&w.transforms, engine.Handle(calib.hand_bone)) do return

	pose := &side.pose
	eff_w := math.clamp(weight, 0.0, 1.0)

	// -------------------------------------------------------------------------
	// 1. SOLVE 4 FINGERS (Index, Middle, Ring, Pinky)
	// -------------------------------------------------------------------------
	digit_vecs := [4][4]f32{
		pose.index_finger,
		pose.middle_finger,
		pose.ring_finger,
		pose.pinky_finger,
	}

	for f in 0 ..< 4 {
		d := f + 1 // 1..4
		v := digit_vecs[f]

		// Phalanx curl angles in radians (Base=80 deg, Mid=90 deg, Tip=80 deg)
		curl_rad := [3]f32{
			linalg.to_radians(80.0 * v.x),
			linalg.to_radians(90.0 * v.y),
			linalg.to_radians(80.0 * v.z),
		}
		splay_rad := linalg.to_radians(45.0 * v.w)

		for p in 0 ..< 3 {
			bh := calib.phalanges[d][p]
			if bh == {} do continue
			bt := engine.pool_get(&w.transforms, engine.Handle(bh))
			if bt == nil do continue

			q_rest := safe_quat_native(engine.quat_to_native(calib.rest_local_rot[d][p]))
			q_curl := linalg.quaternion_angle_axis_f32(curl_rad[p], calib.curl_axis_local[d][p])

			q_target: quaternion128
			if p == 0 {
				q_splay := linalg.quaternion_angle_axis_f32(splay_rad, calib.splay_axis_local[d])
				q_target = safe_quat_native(q_rest * q_splay * q_curl)
			} else {
				q_target = safe_quat_native(q_rest * q_curl)
			}

			if eff_w < 0.999 {
				q_target = safe_quat_native(linalg.quaternion_slerp(q_rest, q_target, eff_w))
			}
			bt.rotation = engine.quat_from_native(q_target)
		}
	}

	// -------------------------------------------------------------------------
	// 2. SOLVE ALIGNED ANATOMICAL THUMB (thumb_01, thumb_02, thumb_03)
	// -------------------------------------------------------------------------
	if calib.phalanges[0][0] != {} {
		// Base CMC joint (thumb_01): 2D Abduction/Elevation + Sweep across palm + Axial Opposition Roll
		abduct_rad := linalg.to_radians(40.0 * pose.thumb_pos_2d.x)
		elev_rad   := linalg.to_radians(35.0 * pose.thumb_pos_2d.y)
		sweep_rad  := linalg.to_radians(50.0 * pose.thumb_sweep)
		roll_rad   := linalg.to_radians(65.0 * pose.thumb_roll)

		if bt0 := engine.pool_get(&w.transforms, engine.Handle(calib.phalanges[0][0])); bt0 != nil {
			q_rest0   := safe_quat_native(engine.quat_to_native(calib.rest_local_rot[0][0]))
			q_abduct  := linalg.quaternion_angle_axis_f32(abduct_rad, calib.splay_axis_local[0])
			q_elev    := linalg.quaternion_angle_axis_f32(elev_rad, calib.thumb_up_axis_local)
			q_sweep   := linalg.quaternion_angle_axis_f32(sweep_rad, calib.curl_axis_local[0][0])
			q_roll    := linalg.quaternion_angle_axis_f32(roll_rad, calib.thumb_roll_axis_local)

			q_target0 := safe_quat_native(q_rest0 * q_abduct * q_elev * q_sweep * q_roll)
			if eff_w < 0.999 {
				q_target0 = safe_quat_native(linalg.quaternion_slerp(q_rest0, q_target0, eff_w))
			}
			bt0.rotation = engine.quat_from_native(q_target0)
		}

		// Mid MCP hinge (thumb_02): 1-DOF flexion in the shared thumb flexion plane
		if calib.phalanges[0][1] != {} {
			if bt1 := engine.pool_get(&w.transforms, engine.Handle(calib.phalanges[0][1])); bt1 != nil {
				q_rest1   := safe_quat_native(engine.quat_to_native(calib.rest_local_rot[0][1]))
				mid_rad   := linalg.to_radians(75.0 * pose.thumb_mid_curl)
				q_hinge1  := linalg.quaternion_angle_axis_f32(mid_rad, calib.curl_axis_local[0][1])
				q_target1 := safe_quat_native(q_rest1 * q_hinge1)
				if eff_w < 0.999 {
					q_target1 = safe_quat_native(linalg.quaternion_slerp(q_rest1, q_target1, eff_w))
				}
				bt1.rotation = engine.quat_from_native(q_target1)
			}
		}

		// Tip IP hinge (thumb_03): 1-DOF flexion in the shared thumb flexion plane
		if calib.phalanges[0][2] != {} {
			if bt2 := engine.pool_get(&w.transforms, engine.Handle(calib.phalanges[0][2])); bt2 != nil {
				q_rest2   := safe_quat_native(engine.quat_to_native(calib.rest_local_rot[0][2]))
				tip_rad   := linalg.to_radians(90.0 * pose.thumb_tip_curl)
				q_hinge2  := linalg.quaternion_angle_axis_f32(tip_rad, calib.curl_axis_local[0][2])
				q_target2 := safe_quat_native(q_rest2 * q_hinge2)
				if eff_w < 0.999 {
					q_target2 = safe_quat_native(linalg.quaternion_slerp(q_rest2, q_target2, eff_w))
				}
				bt2.rotation = engine.quat_from_native(q_target2)
			}
		}
	}

	// -------------------------------------------------------------------------
	// 3. DYNAMIC HAND BOX COLLIDER UPDATE
	// -------------------------------------------------------------------------
	if collider_mode != .Disabled {
		_update_hand_box_collider(calib, side, collider_mode, actor_h)
	}
}

// Computes the canonical BoxCollider size & center from the current posed finger joints
// normalized into canonical 1.0-actor-scale meters (so scaled characters never hit unscaled clamps).
// Canonical coordinates:
//   .x = Palmar/Dorsal thickness (along calib.palm_inward_local)
//   .y = Distal length from wrist to fingertips (along calib.distal_local)
//   .z = Radial/Ulnar width across knuckles/splayed fingers (along calib.radial_local)
hand_pose_compute_auto_box :: proc(calib: ^Hand_Calibrated_Bones, actor_h: engine.Transform_Handle = {}) -> (canonical_size: [3]f32, canonical_center: [3]f32) {
	if !calib.bound || calib.hand_bone == {} {
		return {0.052, 0.175, 0.105}, {0.012, 0.088, 0.004}
	}

	hand_tw := engine.transform_world(calib.hand_bone)
	hand_pos := hand_tw.position
	hand_rot := safe_quat_native(engine.quat_to_native(hand_tw.rotation))
	inv_hand_rot := linalg.quaternion_inverse(hand_rot)

	actor_scale := f32(1.0)
	ax, ay, az := f32(1.0), f32(1.0), f32(1.0)
	if actor_h != {} {
		atw := engine.transform_world(actor_h)
		ax = max(abs(atw.scale.x), f32(1e-4))
		ay = max(abs(atw.scale.y), f32(1e-4))
		az = max(abs(atw.scale.z), f32(1e-4))
		as := max(max(ax, ay), az)
		if as > 1e-4 && !math.is_nan(as) && !math.is_inf(as, 0) do actor_scale = as
	}
	inv_actor_scale := f32(1.0) / actor_scale

	// Exact inverse of `_update_hand_box_collider`'s `(local / {sx, sy, sz})` hand-local transform:
	// Transform world joint positions via `inv(hand_m)` into `hand_bone` local space and multiply by
	// bone-relative scale `{sx, sy, sz}` so non-uniform / Mixamo / scaled rigs round-trip identically.
	hand_m := engine.trs_matrix(hand_tw.position, hand_tw.rotation, hand_tw.scale)
	has_inv_hand_m := abs(linalg.determinant(hand_m)) > 1e-12
	inv_hand_m := linalg.matrix4_inverse(hand_m) if has_inv_hand_m else linalg.MATRIX4F32_IDENTITY
	rel_scale := [3]f32{
		max(abs(hand_tw.scale.x) / ax, f32(1e-4)),
		max(abs(hand_tw.scale.y) / ay, f32(1e-4)),
		max(abs(hand_tw.scale.z) / az, f32(1e-4)),
	}

	// Start bounds at the wrist joint with anatomical wrist pad thickness
	b_min := [3]f32{-0.014, 0.000, -0.036}
	b_max := [3]f32{ 0.018, 0.040,  0.036}

	pad := [3]f32{0.011, 0.012, 0.011} // Finger flesh pad radius (~1.1 cm)

	for d in 0 ..< 5 {
		for p in 0 ..< 3 {
			bh := calib.phalanges[d][p]
			if bh == {} do continue
			wpos := engine.transform_world_position(bh)
			rel_local := ((inv_hand_m * [4]f32{wpos.x, wpos.y, wpos.z, 1.0}).xyz * rel_scale) if has_inv_hand_m else linalg.quaternion128_mul_vector3(inv_hand_rot, (wpos - hand_pos) * inv_actor_scale)

			// Project into canonical (palmar, distal, radial) coordinates
			cx := linalg.dot(rel_local, calib.palm_inward_local)
			cy := linalg.dot(rel_local, calib.distal_local)
			cz := linalg.dot(rel_local, calib.radial_local)

			b_min.x = math.min(b_min.x, cx - pad.x)
			b_max.x = math.max(b_max.x, cx + pad.x)
			b_min.y = math.min(b_min.y, cy - pad.y)
			b_max.y = math.max(b_max.y, cy + pad.y)
			b_min.z = math.min(b_min.z, cz - pad.z)
			b_max.z = math.max(b_max.z, cz + pad.z)
		}

		// Also include leaf fingertip if present, or extrapolate along the calibrated distal bone axis
		tip_wpos: [3]f32
		has_tip := false
		if calib.leaf_tips[d] != {} {
			tip_wpos = engine.transform_world_position(calib.leaf_tips[d])
			has_tip = true
		} else if calib.phalanges[d][2] != {} {
			p2_wpos := engine.transform_world_position(calib.phalanges[d][2])
			p2_wrot := safe_quat_native(engine.quat_to_native(engine.transform_world_rotation(calib.phalanges[d][2])))
			tip_axis := linalg.length2(calib.distal_axis_local[d]) > 0.25 ? calib.distal_axis_local[d] : [3]f32{0, 1, 0}
			tip_wpos = p2_wpos + linalg.quaternion128_mul_vector3(p2_wrot, tip_axis * (calib.segment_length[d][2] * actor_scale))
			has_tip = true
		}
		if has_tip {
			rel_local := ((inv_hand_m * [4]f32{tip_wpos.x, tip_wpos.y, tip_wpos.z, 1.0}).xyz * rel_scale) if has_inv_hand_m else linalg.quaternion128_mul_vector3(inv_hand_rot, (tip_wpos - hand_pos) * inv_actor_scale)
			cx := linalg.dot(rel_local, calib.palm_inward_local)
			cy := linalg.dot(rel_local, calib.distal_local)
			cz := linalg.dot(rel_local, calib.radial_local)

			b_min.x = math.min(b_min.x, cx - pad.x)
			b_max.x = math.max(b_max.x, cx + pad.x)
			b_min.y = math.min(b_min.y, cy - pad.y)
			b_max.y = math.max(b_max.y, cy + pad.y)
			b_min.z = math.min(b_min.z, cz - pad.z)
			b_max.z = math.max(b_max.z, cz + pad.z)
		}
	}

	canonical_size = {
		math.clamp(b_max.x - b_min.x, 0.025, 0.25),
		math.clamp(b_max.y - b_min.y, 0.060, 0.30),
		math.clamp(b_max.z - b_min.z, 0.050, 0.28),
	}
	canonical_center = (b_min + b_max) * 0.5
	return
}

@(private = "file")
_update_hand_box_collider :: proc(
	calib:   ^Hand_Calibrated_Bones,
	side:    ^Hand_Side_State,
	mode:    Hand_Collider_Mode,
	actor_h: engine.Transform_Handle = {},
) {
	w := engine.ctx_world()
	if w == nil || calib.hand_bone == {} do return

	// Passive evaluation NEVER adds or destroys components on the hand bone (that would bypass
	// Scene Undo and clobber restored SphereColliders on undo/redo poll). Structural swaps are
	// performed exclusively by explicit undo-recorded editor actions.
	_, box := engine.transform_get_comp(calib.hand_bone, physics3d.BoxCollider)
	if box == nil do return

	can_size   := side.pose.collider_size
	can_center := side.pose.collider_center

	switch mode {
	case .Auto_From_Fingers:
		can_size, can_center = hand_pose_compute_auto_box(calib, actor_h)
		side.pose.collider_size   = can_size
		side.pose.collider_center = can_center

	case .Pose_And_Auto:
		// Preserve authored `.mhpose` collider_size/collider_center on load; only auto-fit when
		// fingers have been edited away from the loaded profile or when the box is unset/degenerate.
		fingers_edited := side.authored_box_sig == 0 || _hand_pose_finger_sig(side.pose) != side.authored_box_sig
		if (side.preset == .Custom && !side.is_blending && fingers_edited) ||
		   can_size.x < 0.01 || can_size.y < 0.01 || can_size.z < 0.01 {
			can_size, can_center = hand_pose_compute_auto_box(calib, actor_h)
			side.pose.collider_size   = can_size
			side.pose.collider_center = can_center
		}

	case .Custom_Pose_Box:
		if can_size.x < 0.01 || can_size.y < 0.01 || can_size.z < 0.01 {
			can_size   = {0.052, 0.175, 0.105}
			can_center = {0.012, 0.088, 0.004}
			side.pose.collider_size   = can_size
			side.pose.collider_center = can_center
		}

	case .Disabled:
		return
	}

	// Map canonical (Palmar, Distal, Radial) center & size into hand_bone's actual local axes!
	// This guarantees that even if hand_r has -X as palm_inward and hand_l has +X as palm_inward,
	// the BoxCollider center is automatically placed on the palm side of BOTH hands!
	local_center := calib.palm_inward_local * can_center.x +
	                calib.distal_local      * can_center.y +
	                calib.radial_local      * can_center.z

	local_size := [3]f32{
		abs(calib.palm_inward_local.x) * can_size.x + abs(calib.distal_local.x) * can_size.y + abs(calib.radial_local.x) * can_size.z,
		abs(calib.palm_inward_local.y) * can_size.x + abs(calib.distal_local.y) * can_size.y + abs(calib.radial_local.y) * can_size.z,
		abs(calib.palm_inward_local.z) * can_size.x + abs(calib.distal_local.z) * can_size.y + abs(calib.radial_local.z) * can_size.z,
	}

	// Divide ONLY by bone-relative scale (hand_world / actor_world) so Mixamo 0.01x rigs convert
	// cleanly to local cm units while intentional character actor scale still scales the hand collider!
	hand_tw := engine.transform_world(calib.hand_bone)
	ax, ay, az := f32(1.0), f32(1.0), f32(1.0)
	if actor_h != {} {
		atw := engine.transform_world(actor_h)
		ax = max(abs(atw.scale.x), f32(1e-4))
		ay = max(abs(atw.scale.y), f32(1e-4))
		az = max(abs(atw.scale.z), f32(1e-4))
	}
	sx := max(abs(hand_tw.scale.x) / ax, f32(1e-4))
	sy := max(abs(hand_tw.scale.y) / ay, f32(1e-4))
	sz := max(abs(hand_tw.scale.z) / az, f32(1e-4))
	scaled_center := [3]f32{local_center.x / sx, local_center.y / sy, local_center.z / sz}
	scaled_size   := [3]f32{local_size.x / sx, local_size.y / sy, local_size.z / sz}

	if _hpd_vec3_finite(scaled_size) && _hpd_vec3_finite(scaled_center) {
		box.rotation = {0, 0, 0, 1}
		box.size     = {max(scaled_size.x, 0.005 / sx), max(scaled_size.y, 0.005 / sy), max(scaled_size.z, 0.005 / sz)}
		box.center   = scaled_center
	}
}

@(private = "file")
_restore_single_hand_rest :: proc(calib: ^Hand_Calibrated_Bones) {
	if calib == nil || !calib.bound || calib.hand_bone == {} do return
	w := engine.ctx_world()
	if w == nil do return
	for d in 0 ..< 5 {
		for p in 0 ..< 3 {
			bh := calib.phalanges[d][p]
			if bh == {} do continue
			if bt := engine.pool_get(&w.transforms, engine.Handle(bh)); bt != nil {
				bt.rotation = safe_quat(calib.rest_local_rot[d][p])
			}
		}
	}
}

// Evaluates a single HandPoseDriver immediately (called by tick and by editor sliders)
hand_pose_driver_evaluate :: proc(driver: ^HandPoseDriver, dt: f32 = 0.0) {
	if driver == nil do return
	safe_dt := (math.is_nan(dt) || math.is_inf(dt, 0)) ? f32(0.0) : dt
	if !driver.enabled || !driver.active || driver.weight <= 0.001 {
		if driver.applied_pose_active {
			_restore_single_hand_rest(&driver.left_calib)
			_restore_single_hand_rest(&driver.right_calib)
			driver.applied_pose_active = false
			if _, adm := engine.transform_get_comp(driver.owner, ArmatureDeformedMesh); adm != nil {
				adm.posed_frame = max(u64)
			}
			invalidate_character_smr_palettes(engine.ctx_world(), driver.owner)
		}
		return
	}
	if !hand_pose_driver_ensure_bound(driver) do return
	_ensure_character_motion_bone_sync(engine.ctx_world(), driver.owner)

	// Advance runtime blends if active
	if safe_dt > 0.0 {
		if driver.left.is_blending {
			driver.left.blend_time += safe_dt
			t := math.clamp(driver.left.blend_time / math.max(driver.left.blend_duration, 0.001), 0.0, 1.0)
			driver.left.pose = hand_pose_profile_lerp(driver.left.blend_start, driver.left.blend_target, t)
			if t >= 1.0 do driver.left.is_blending = false
		}
		if driver.right.is_blending {
			driver.right.blend_time += safe_dt
			t := math.clamp(driver.right.blend_time / math.max(driver.right.blend_duration, 0.001), 0.0, 1.0)
			driver.right.pose = hand_pose_profile_lerp(driver.right.blend_start, driver.right.blend_target, t)
			if t >= 1.0 do driver.right.is_blending = false
		}
	}

	if driver.mirror_hands {
		driver.right.preset           = driver.left.preset
		driver.right.master_curl      = driver.left.master_curl
		driver.right.master_claw      = driver.left.master_claw
		driver.right.master_spread    = driver.left.master_spread
		driver.right.pose             = driver.left.pose
		driver.right.authored_box_sig = driver.left.authored_box_sig
	}

	_solve_single_hand(&driver.left_calib, &driver.left, driver.weight, driver.collider_mode, driver.owner)
	_solve_single_hand(&driver.right_calib, &driver.right, driver.weight, driver.collider_mode, driver.owner)
	driver.applied_pose_active = true

	if _, adm := engine.transform_get_comp(driver.owner, ArmatureDeformedMesh); adm != nil {
		adm.posed_frame = max(u64)
	}
	invalidate_character_smr_palettes(engine.ctx_world(), driver.owner)
}

@(private = "package")
_find_character_rig_root :: proc(w: ^engine.World, node: engine.Transform_Handle) -> engine.Transform_Handle {
	if w == nil || node == {} do return {}
	has_child_smr :: proc(w: ^engine.World, h: engine.Transform_Handle) -> bool {
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do return false
		for ch in t.children {
			if _, smr := engine.transform_get_comp(engine.Transform_Handle(ch.handle), engine.SkinnedMeshRenderer); smr != nil {
				return true
			}
		}
		return false
	}
	is_multi_char_folder :: proc(w: ^engine.World, h: engine.Transform_Handle) -> bool {
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do return false
		rig_kids := 0
		for ch in t.children {
			ch_h := engine.Transform_Handle(ch.handle)
			if _, mp := engine.transform_get_comp(ch_h, motion.MotionPlayer); mp != nil {
				rig_kids += 1
			} else if _, cr := engine.transform_get_comp(ch_h, ControlRig); cr != nil {
				rig_kids += 1
			}
			if rig_kids >= 1 do return true
		}
		return false
	}

	// Walk the full ancestor chain (including top-level scene-root character nodes) so an
	// ancestor `MotionPlayer`/`ControlRig` always wins over child `HandPoseDriver`/`SkinnedMeshRenderer`.
	best_fallback: engine.Transform_Handle
	best_has_child_smr := false
	curr := node
	for steps := 0; steps < 32; steps += 1 {
		if _, mp := engine.transform_get_comp(curr, motion.MotionPlayer); mp != nil do return curr
		if _, cr := engine.transform_get_comp(curr, ControlRig); cr != nil do return curr

		if !is_multi_char_folder(w, curr) {
			if has_child_smr(w, curr) {
				best_fallback = curr
				best_has_child_smr = true
			} else if !best_has_child_smr && best_fallback == {} {
				if _, hpd := engine.transform_get_comp(curr, HandPoseDriver); hpd != nil {
					best_fallback = curr
				} else if _, smr := engine.transform_get_comp(curr, engine.SkinnedMeshRenderer); smr != nil {
					best_fallback = curr
				}
			}
		}

		t := engine.pool_get(&w.transforms, engine.Handle(curr))
		if t == nil || t.parent.handle == {} do break
		curr = engine.Transform_Handle(t.parent.handle)
	}
	return best_fallback != {} ? best_fallback : node
}

// Ensures any `MotionPlayer` driving `node`'s character has `sync_bone_transforms = true`
// and has pushed its current pose into bone Transforms before post-MotionPlayer modifiers run.
@(private = "package")
_ensure_character_motion_bone_sync :: proc(w: ^engine.World, node: engine.Transform_Handle) {
	if w == nil || node == {} do return
	root := _find_character_rig_root(w, node)
	if _, mp := engine.transform_get_comp(root, motion.MotionPlayer); mp != nil && !mp.sync_bone_transforms {
		mp.sync_bone_transforms = true
		motion.motion_player_sync_transforms_now(w, mp)
	}
}

// Clears BOTH `external_palette_frame` AND `posed_frame` on SkinnedMeshRenderers belonging
// to `node`'s own character root (never climbing into sibling-holding folders) so post-
// MotionPlayer modifiers (HandPoseDriver / SpringBone / Edit gizmos) re-skin every frame.
invalidate_character_smr_palettes :: proc(w: ^engine.World, node: engine.Transform_Handle) {
	if w == nil || node == {} do return
	clear_subtree :: proc(w: ^engine.World, h: engine.Transform_Handle) {
		if _, smr := engine.transform_get_comp(h, engine.SkinnedMeshRenderer); smr != nil {
			smr.external_palette_frame = max(u64)
			smr.posed_frame = max(u64)
		}
		if _, adm := engine.transform_get_comp(h, ArmatureDeformedMesh); adm != nil {
			adm.posed_frame = max(u64)
		}
		t := engine.pool_get(&w.transforms, engine.Handle(h))
		if t == nil do return
		for ch in t.children {
			clear_subtree(w, engine.Transform_Handle(ch.handle))
		}
	}
	root := _find_character_rig_root(w, node)
	clear_subtree(w, root)
}

@(update={order=4})
hand_pose_driver_tick :: proc(dt: f32) {
	if math.is_nan(dt) || math.is_inf(dt, 0) do return
	w := engine.ctx_world()
	if w == nil do return

	it := engine.pool_iterator(hand_pose_drivers(w))
	for driver, _ in engine.pool_next(&it) {
		if !engine.transform_active_in_hierarchy(driver.owner) do continue
		hand_pose_driver_evaluate(driver, dt)
	}
}

// =============================================================================
// ODIN FLAT BINARY HAND POSE LIBRARY (plugins/control_rig/assets/hand_poses/*.mhpose)
// =============================================================================
// Zero-allocation, zero-reflection, fixed-layout binary struct serialization.
// Odin writes and reads the entire Hand_Pose_Binary_Record in a single memory block!

HAND_POSES_DIR          :: "plugins/control_rig/assets/hand_poses"
HAND_POSE_BINARY_EXT    :: ".mhpose"
HAND_POSE_BINARY_MAGIC  :: [4]u8{'M', 'H', 'H', 'P'}
HAND_POSE_BINARY_VER    :: u32(1)

Hand_Pose_Binary_Record :: struct #packed {
	magic:           [4]u8,
	version:         u32,
	name_len:        u32,
	name_buf:        [64]u8,
	thumb_pos_2d:    [2]f32,
	thumb_sweep:     f32,
	thumb_roll:      f32,
	thumb_mid_curl:  f32,
	thumb_tip_curl:  f32,
	index_finger:    [4]f32,
	middle_finger:   [4]f32,
	ring_finger:     [4]f32,
	pinky_finger:    [4]f32,
	collider_size:   [3]f32,
	collider_center: [3]f32,
}

Hand_Pose_Folder_Entry :: struct {
	display_name: string,
	filename:     string,
	full_path:    string,
	profile:      Hand_Pose_Profile,
}

@(private = "file")
_ensure_dir_recursive :: proc(dir_path: string) {
	if len(dir_path) == 0 || os.is_dir(dir_path) do return
	parts := strings.split(dir_path, "/", context.temp_allocator)
	cur := ""
	for p, i in parts {
		if len(p) == 0 do continue
		cur = p if i == 0 else fmt.tprintf("%s/%s", cur, p)
		if !os.is_dir(cur) {
			_ = os.make_directory(cur)
		}
	}
}

// Seeds the 8 default hand poses into `dir_path` as fast binary .mhpose files.
// When `force_overwrite` is false, only missing files are written so user adjustments are preserved!
hand_pose_seed_default_folder :: proc(dir_path: string = HAND_POSES_DIR, force_overwrite: bool = false) {
	resolved := _resolve_hand_poses_dir(dir_path, context.temp_allocator)
	if len(resolved) == 0 do return
	if !engine.path_is_writable_in_active_project(resolved) do return
	_ensure_dir_recursive(resolved)

	presets := [8]Hand_Pose_Preset{
		.Relaxed,
		.Fist,
		.Open_Palm,
		.Point_Trigger,
		.Pistol_Grip,
		.Rifle_Grip,
		.Claw_Grip,
		.Lightning_Cast,
	}

	for p in presets {
		fname := hand_pose_preset_filename(p)
		if len(fname) == 0 do continue
		full_path := fmt.tprintf("%s/%s", resolved, fname)
		if force_overwrite || !os.exists(full_path) {
			prof := hand_pose_builtin_fallback_get(p)
			_ = hand_pose_profile_save_to_folder(prof, fname, resolved)
		}
	}
}

// Dynamically scans `dir_path` for all .mhpose binary files and returns them in sorted order.
// Automatically seeds the default 8 files on first run if the folder is empty.
hand_pose_scan_folder :: proc(dir_path: string = HAND_POSES_DIR, allocator := context.temp_allocator) -> [dynamic]Hand_Pose_Folder_Entry {
	entries := make([dynamic]Hand_Pose_Folder_Entry, allocator)
	resolved := _resolve_hand_poses_dir(dir_path, context.temp_allocator)
	if len(resolved) == 0 do return entries

	if !engine.vfs_is_mounted() && !os.is_dir(resolved) {
		hand_pose_seed_default_folder(resolved, false)
	}

	_scan_into :: proc(dir_path: string, entries: ^[dynamic]Hand_Pose_Folder_Entry, allocator: mem.Allocator) {
		dir_h, oerr := os.open(dir_path)
		if oerr != nil do return
		defer os.close(dir_h)

		infos, rerr := os.read_dir(dir_h, -1, context.temp_allocator)
		if rerr != nil do return
		defer os.file_info_slice_delete(infos, context.temp_allocator)

		slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
			return a.name < b.name
		})

		for fi in infos {
			if strings.has_suffix(fi.name, HAND_POSE_BINARY_EXT) {
				full_p := fmt.tprintf("%s/%s", dir_path, fi.name)
				if prof, ok := hand_pose_profile_load_from_disk(full_p, allocator); ok {
					disp := fi.name[:len(fi.name) - len(HAND_POSE_BINARY_EXT)]
					if prof.name_len == 0 do hand_pose_profile_set_name(&prof, disp)
					append(entries, Hand_Pose_Folder_Entry{
						display_name = strings.clone(disp, allocator),
						filename     = strings.clone(fi.name, allocator),
						full_path    = strings.clone(full_p, allocator),
						profile      = prof,
					})
				}
			}
		}
	}

	if engine.vfs_is_mounted() {
		vfs_files := engine.vfs_list_dir(resolved, HAND_POSE_BINARY_EXT, context.temp_allocator)
		if len(vfs_files) == 0 && resolved != dir_path {
			vfs_files = engine.vfs_list_dir(dir_path, HAND_POSE_BINARY_EXT, context.temp_allocator)
		}
		for full_p in vfs_files {
			fname := full_p
			if sl := strings.last_index_byte(full_p, '/'); sl >= 0 && sl + 1 < len(full_p) {
				fname = full_p[sl + 1:]
			}
			if prof, ok := hand_pose_profile_load_from_disk(full_p, allocator); ok {
				disp := fname[:len(fname) - len(HAND_POSE_BINARY_EXT)]
				if prof.name_len == 0 do hand_pose_profile_set_name(&prof, disp)
				append(&entries, Hand_Pose_Folder_Entry{
					display_name = strings.clone(disp, allocator),
					filename     = strings.clone(fname, allocator),
					full_path    = strings.clone(full_p, allocator),
					profile      = prof,
				})
			}
		}
		if len(entries) > 0 do return entries
	}

	_scan_into(resolved, &entries, allocator)
	if len(entries) == 0 && !engine.vfs_is_mounted() {
		hand_pose_seed_default_folder(resolved, false)
		_scan_into(resolved, &entries, allocator)
	}

	return entries
}

@(private = "file")
_hpd_f32_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v, 0)
}

@(private = "file")
_hpd_vec2_finite :: proc(v: [2]f32) -> bool {
	return _hpd_f32_finite(v.x) && _hpd_f32_finite(v.y)
}

@(private = "file")
_hpd_vec3_finite :: proc(v: [3]f32) -> bool {
	return _hpd_f32_finite(v.x) && _hpd_f32_finite(v.y) && _hpd_f32_finite(v.z)
}

@(private = "file")
_hpd_finger_finite :: proc(f: [4]f32) -> bool {
	return _hpd_f32_finite(f.x) && _hpd_f32_finite(f.y) &&
	       _hpd_f32_finite(f.z) && _hpd_f32_finite(f.w)
}

// Rejects path traversal and directory separators so pose files stay confined inside `dir_path`.
@(private = "file")
_hpd_is_safe_filename :: proc(name: string) -> bool {
	if len(name) == 0 || name == "." || name == ".." do return false
	if strings.contains(name, "..") do return false
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '/' || c == '\\' || c == ':' || c == 0 do return false
	}
	return true
}

// Writes `profile` directly as a 188-byte packed binary struct (.mhpose) with zero heap allocations!
hand_pose_profile_save_to_folder :: proc(profile: Hand_Pose_Profile, filename: string, dir_path: string = HAND_POSES_DIR) -> bool {
	resolved := _resolve_hand_poses_dir(dir_path, context.temp_allocator)
	if len(filename) == 0 || len(resolved) == 0 do return false
	if !engine.path_is_writable_in_active_project(resolved) do return false

	clean_name := strings.trim_space(filename)
	if !_hpd_is_safe_filename(clean_name) do return false
	if !strings.has_suffix(clean_name, HAND_POSE_BINARY_EXT) {
		clean_name = fmt.tprintf("%s%s", clean_name, HAND_POSE_BINARY_EXT)
	}
	full_path := fmt.tprintf("%s/%s", resolved, clean_name)
	if !engine.path_is_writable_in_active_project(full_path) do return false
	_ensure_dir_recursive(resolved)

	prof_copy := profile
	disp_name := hand_pose_profile_name(&prof_copy)
	if len(disp_name) == 0 {
		disp_name = clean_name[:len(clean_name) - len(HAND_POSE_BINARY_EXT)]
	}

	rec := Hand_Pose_Binary_Record{
		magic           = HAND_POSE_BINARY_MAGIC,
		version         = HAND_POSE_BINARY_VER,
		thumb_pos_2d    = profile.thumb_pos_2d,
		thumb_sweep     = profile.thumb_sweep,
		thumb_roll      = profile.thumb_roll,
		thumb_mid_curl  = profile.thumb_mid_curl,
		thumb_tip_curl  = profile.thumb_tip_curl,
		index_finger    = profile.index_finger,
		middle_finger   = profile.middle_finger,
		ring_finger     = profile.ring_finger,
		pinky_finger    = profile.pinky_finger,
		collider_size   = profile.collider_size,
		collider_center = profile.collider_center,
	}

	nlen := min(len(disp_name), len(rec.name_buf) - 1)
	rec.name_len = u32(nlen)
	if nlen > 0 {
		copy(rec.name_buf[:nlen], transmute([]u8)disp_name[:nlen])
	}

	return engine.os_write_file_atomic(full_path, mem.ptr_to_bytes(&rec))
}

hand_pose_profile_save_to_disk :: proc(profile: Hand_Pose_Profile, filename: string) -> bool {
	return hand_pose_profile_save_to_folder(profile, filename, HAND_POSES_DIR)
}

// Reads a 188-byte .mhpose binary file directly into a Hand_Pose_Profile by pointer cast!
// `allocator` owns the cloned `profile.name` string (defaults to `context.allocator`).
hand_pose_profile_load_from_disk :: proc(full_path: string, allocator := context.allocator) -> (Hand_Pose_Profile, bool) {
	data, rerr := engine.vfs_read_entire_file(full_path, context.temp_allocator)
	if rerr != nil do return {}, false
	if len(data) < size_of(Hand_Pose_Binary_Record) do return {}, false

	rec := (^Hand_Pose_Binary_Record)(raw_data(data))
	if rec.magic != HAND_POSE_BINARY_MAGIC || rec.version != HAND_POSE_BINARY_VER {
		return {}, false
	}
	if !_hpd_vec2_finite(rec.thumb_pos_2d) ||
	   !_hpd_f32_finite(rec.thumb_sweep) || !_hpd_f32_finite(rec.thumb_roll) ||
	   !_hpd_f32_finite(rec.thumb_mid_curl) || !_hpd_f32_finite(rec.thumb_tip_curl) ||
	   !_hpd_finger_finite(rec.index_finger) || !_hpd_finger_finite(rec.middle_finger) ||
	   !_hpd_finger_finite(rec.ring_finger) || !_hpd_finger_finite(rec.pinky_finger) ||
	   !_hpd_vec3_finite(rec.collider_size) || !_hpd_vec3_finite(rec.collider_center) ||
	   rec.collider_size.x < 0 || rec.collider_size.y < 0 || rec.collider_size.z < 0 {
		return {}, false
	}

	_ = allocator
	out := Hand_Pose_Profile{
		thumb_pos_2d    = rec.thumb_pos_2d,
		thumb_sweep     = rec.thumb_sweep,
		thumb_roll      = rec.thumb_roll,
		thumb_mid_curl  = rec.thumb_mid_curl,
		thumb_tip_curl  = rec.thumb_tip_curl,
		index_finger    = rec.index_finger,
		middle_finger   = rec.middle_finger,
		ring_finger     = rec.ring_finger,
		pinky_finger    = rec.pinky_finger,
		collider_size   = rec.collider_size,
		collider_center = rec.collider_center,
	}
	nlen := min(int(rec.name_len), len(rec.name_buf) - 1)
	if nlen > 0 {
		hand_pose_profile_set_name(&out, string(rec.name_buf[:nlen]))
	}
	return out, true
}

hand_pose_delete_from_disk :: proc(full_path: string) -> bool {
	if len(full_path) == 0 || strings.contains(full_path, "..") || !strings.has_suffix(full_path, HAND_POSE_BINARY_EXT) do return false
	if !engine.path_is_writable_in_active_project(full_path) do return false
	if !os.exists(full_path) do return false
	return os.remove(full_path) == nil
}
