package physics_sdf

// Core data structures for the Substepped XPBD Signed Distance Field (SDF) Physics Engine.
//
// Design highlights:
// - GPU-ready Sparse Brickmap (`8x8x8` cells, `9x9x9` corner samples per active brick)
//   plus a tiny coarse brick-corner SDF so queries outside the narrow band still have
//   smooth metric gradients for sphere-tracing and local optimization.
// - Zero-copy bindings to `cad_csg.CSG_Voxel_Grid` and `.fmesh` (`mesh_sdf - cut_sdf`).
// - Persistent flat arrays in `SDF_World` to avoid per-step heap allocations.

import "core:math/linalg"
import "core:simd"
import engine "haati:engine"
import core "haati:engine/core"

Collision_Channel :: enum u8 {
	Solid_World        = 0,
	Dynamic_Body       = 1,
	Character          = 2,
	Glass_Fenestration = 3,
	Trigger_Sensor     = 4,
	Debris_Cosmetic    = 5,
	Custom_7           = 6,
	Custom_8           = 7,
}

Collision_Mask :: distinct u32

LAYER_NON_MOVING         : u16 : 0
LAYER_MOVING             : u16 : 1
LAYER_CHARACTER          : u16 : 2
LAYER_GLASS_FENESTRATION : u16 : 3
LAYER_TRIGGER_SENSOR     : u16 : 4
LAYER_DEBRIS_COSMETIC    : u16 : 5
LAYER_CUSTOM_7           : u16 : 6
LAYER_CUSTOM_8           : u16 : 7
NUM_LAYERS               :: 8

CHANNEL_SOLID_WORLD        :: Collision_Mask(1 << 0)
CHANNEL_DYNAMIC_BODY       :: Collision_Mask(1 << 1)
CHANNEL_CHARACTER          :: Collision_Mask(1 << 2)
CHANNEL_GLASS_FENESTRATION :: Collision_Mask(1 << 3)
CHANNEL_TRIGGER_SENSOR     :: Collision_Mask(1 << 4)
CHANNEL_DEBRIS_COSMETIC    :: Collision_Mask(1 << 5)
CHANNEL_CUSTOM_7           :: Collision_Mask(1 << 6)
CHANNEL_CUSTOM_8           :: Collision_Mask(1 << 7)

MASK_ALL            :: Collision_Mask(0xFF)
MASK_SOLID_MOVEMENT :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY | CHANNEL_CHARACTER | CHANNEL_GLASS_FENESTRATION
MASK_VISION_LOS     :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY
MASK_WEAPON_TRACE   :: CHANNEL_SOLID_WORLD | CHANNEL_DYNAMIC_BODY | CHANNEL_CHARACTER | CHANNEL_GLASS_FENESTRATION
MASK_CAMERA_BOOM    :: CHANNEL_SOLID_WORLD

// 8-channel collision matrix matching Haati's layer rules:
// - Solid_World <-> Dynamic_Body, Character, Debris_Cosmetic, Custom_7, Custom_8
// - Dynamic_Body <-> Solid_World, Dynamic_Body, Character, Glass_Fenestration, Trigger_Sensor, Custom_7, Custom_8
// - Character <-> Solid_World, Dynamic_Body, Character, Glass_Fenestration, Trigger_Sensor, Custom_7, Custom_8
// - Debris_Cosmetic <-> Solid_World ONLY
// - Custom_7 / Custom_8 <-> all non-debris layers (fine-tuned via blocks_channels / collision_mask)
sdf_should_layers_collide :: #force_inline proc(layer1, layer2: u16) -> bool {
	if layer1 >= NUM_LAYERS || layer2 >= NUM_LAYERS do return false
	row_masks := [NUM_LAYERS]u32{
		(1 << 1) | (1 << 2) | (1 << 5) | (1 << 6) | (1 << 7),                     // 0: Solid_World
		(1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7), // 1: Dynamic_Body
		(1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7), // 2: Character
		(1 << 1) | (1 << 2) | (1 << 6) | (1 << 7),                                // 3: Glass_Fenestration
		(1 << 1) | (1 << 2) | (1 << 6) | (1 << 7),                                // 4: Trigger_Sensor
		(1 << 0),                                                                 // 5: Debris_Cosmetic
		(1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7), // 6: Custom_7
		(1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7), // 7: Custom_8
	}
	return (row_masks[layer1] & (u32(1) << layer2)) != 0
}

SDF_VOXEL_RES       :: 24
SDF_VOXEL_PTS       :: SDF_VOXEL_RES + 1
SDF_VOXEL_BRICK_DIM :: SDF_VOXEL_RES / 4

SDF_VOXEL64_RES         :: 64
SDF_VOXEL64_BRICK_CELLS :: 8
SDF_VOXEL64_BRICK_PTS   :: 9
SDF_VOXEL64_BRICK_DIM   :: 8
SDF_VOXEL64_BRICK_TOTAL :: 512

// Zero-copy view into an external 24^3 Voxel SDF grid (such as `cad_csg.CSG_Voxel_Grid`).
SDF_Voxel_Grid_View :: struct {
	origin:         ^[3]f32,
	voxel_size:     ^f32,
	cut_aabb_min:   ^[3]f32,
	cut_aabb_max:   ^[3]f32,
	has_cuts:       ^bool,
	surface_bricks: []u64,
	cut_bricks:     []u64,
	sdf:            []i8,
	cut_sdf:        []i8,
}

sdf_voxel_view_valid :: #force_inline proc(v: SDF_Voxel_Grid_View) -> bool {
	return v.origin != nil && v.voxel_size != nil && v.voxel_size^ > 1e-5 && len(v.sdf) >= SDF_VOXEL_PTS * SDF_VOXEL_PTS * SDF_VOXEL_PTS
}

// Zero-copy view into an external sparse 64^3 (8x8x8 bricks of 8^3) Cut or Solid `.fcsg` SDF grid (`cad_csg.CSG_Voxel_Grid64`).
SDF_Voxel_Grid64_View :: struct {
	origin:            ^[3]f32,
	voxel_size:        ^f32,
	cut_aabb_min:      ^[3]f32,
	cut_aabb_max:      ^[3]f32,
	has_cuts:          ^bool,
	cut_brick_mask:    ^[8]u64,
	cut_sdf_ptrs:      ^[SDF_VOXEL64_BRICK_TOTAL][^]i8,
	cut_mask_ptrs:     ^[SDF_VOXEL64_BRICK_TOTAL][^]u64,
	// Optional solid `.fcsg` zero-copy brick tables:
	brick_map:         ^[SDF_VOXEL64_BRICK_TOTAL]i16,
	active_mask:       ^[8]u64,
	sdf_ptrs:          ^[SDF_VOXEL64_BRICK_TOTAL][^]i8,
	surface_mask_ptrs: ^[SDF_VOXEL64_BRICK_TOTAL][^]u64,
}

sdf_voxel64_view_valid :: #force_inline proc(v: SDF_Voxel_Grid64_View) -> bool {
	return v.origin != nil && v.voxel_size != nil && v.voxel_size^ > 1e-5 && v.cut_brick_mask != nil && v.cut_sdf_ptrs != nil && v.cut_mask_ptrs != nil
}

sdf_voxel64_solid_view_valid :: #force_inline proc(v: SDF_Voxel_Grid64_View) -> bool {
	return v.origin != nil && v.voxel_size != nil && v.voxel_size^ > 1e-5 && v.brick_map != nil && v.sdf_ptrs != nil && v.surface_mask_ptrs != nil
}

SDF_BRICK_DIM :: 8
SDF_BRICK_PTS :: SDF_BRICK_DIM + 1 // 9x9x9 = 729 corner samples per active brick
SDF_BRICK_SAMPLES :: SDF_BRICK_PTS * SDF_BRICK_PTS * SDF_BRICK_PTS

SDF_BRICK_EMPTY_AIR   :: i32(-1)
SDF_BRICK_SOLID_INNER :: i32(-2)
SDF_INVALID_BODY      :: u32(0xFFFFFFFF)

SDF_Precision_Mode :: enum u8 {
	Precision = 0,
	Fast      = 1,
}

SDF_Brick :: struct {
	samples: [SDF_BRICK_SAMPLES]f32,
}

// Sparse Narrow-Band SDF Brickmap with cached surface features for Macklin Frank-Wolfe collision.
SDF_Brickmap :: struct {
	origin:            [3]f32,
	voxel_size:        f32,
	inv_voxel_size:    f32,
	narrow_band:       f32,
	grid_bricks:       [3]i32, // number of bricks in X, Y, Z
	aabb_min:          [3]f32,
	aabb_max:          [3]f32,
	brick_indices:     [dynamic]i32,   // len = grid_bricks.x * grid_bricks.y * grid_bricks.z
	brick_active_bits: [dynamic]u64,   // 1 bit per brick
	coarse_sdf:        [dynamic]f32,   // (bx+1)*(by+1)*(bz+1) coarse distance field for far-field fallback
	bricks:            [dynamic]SDF_Brick,

	// Surface features extracted at bake time (for Frank-Wolfe / GSS contact optimization)
	surface_verts:     [dynamic][3]f32,
	surface_tris:      [dynamic][3]u32,
	surface_edges:     [dynamic][2]u32,
	surface_samples:   [dynamic][3]f32,

	// Tight brick-indexed triangle lists for local broad-to-narrowphase culling
	brick_tri_off:     [dynamic]i32,
	brick_tri_cnt:     [dynamic]i32,
	brick_tri_ids:     [dynamic]u32,

	// Deterministic pre-baked representative surface & extremal support points per brick
	brick_pt_off:      [dynamic]i32,
	brick_pt_cnt:      [dynamic]i32,
	brick_pts:         [dynamic][3]f32,

	// Mass properties estimated from solid volume
	volume:            f32,
	center_of_mass:    [3]f32,
	inertia_diag:      [3]f32,
}

// Flat packed GPU upload buffer for particle bounce / shader SDF queries.
SDF_GPU_Export :: struct {
	origin:        [3]f32,
	voxel_size:    f32,
	grid_bricks:   [3]i32,
	narrow_band:   f32,
	brick_indices: []i32,
	brick_data:    []f32, // len(bricks) * SDF_BRICK_SAMPLES floats
}

SDF_Shape_Kind :: enum u8 {
	Sphere     = 0,
	Box        = 1,
	Capsule    = 2,
	Plane      = 3,
	CSG_Convex = 4,
	Voxel_Grid = 5,
	Mesh_SDF   = 6,
	Faker_Mesh = 7,
	Compound   = 8,
	Cylinder   = 9,
}

SDF_Convex_Proxy :: struct {
	planes:         [dynamic][4]f32, // (nx, ny, nz, dist): dot(n, x) - dist <= 0 is inside
	verts:          [dynamic][3]f32,
	edges:          [dynamic][2]u32,
	tris:           [dynamic][3]u32,
	plane_nx:       [dynamic]simd.f32x8,
	plane_ny:       [dynamic]simd.f32x8,
	plane_nz:       [dynamic]simd.f32x8,
	plane_w:        [dynamic]simd.f32x8,
	vert_x:         [dynamic]simd.f32x8,
	vert_y:         [dynamic]simd.f32x8,
	vert_z:         [dynamic]simd.f32x8,
	edge_half_lens: [dynamic]f32,
	aabb_min:       [3]f32,
	aabb_max:       [3]f32,
	centroid:       [3]f32,
	volume:         f32,
	bound_radius:   f32,
	unique_edge_dirs:  [12][3]f32,
	unique_edge_count: u8,
}

SDF_Faker_Mesh_Data :: struct {
	mesh_sdf:       ^SDF_Brickmap,
	mesh_offset:    [3]f32,
	cut_offset:     [3]f32, // Shift from CoM-centered body space to original Transform/grid space
	mesh_rot:       quaternion128,
	mesh_inv_rot:   quaternion128,
	mesh_scale:     [3]f32,
	mesh_inv_scale: [3]f32,
	cut_grid:       SDF_Voxel_Grid_View,
	cut_grid64:     SDF_Voxel_Grid64_View,
	cut_planes:     [dynamic][4]f32, // dot(n, p) - d > 0 is carved away
}

SDF_Sub_Shape :: struct {
	local_pos: [3]f32,
	local_rot: quaternion128,
	density:   f32,
	shape:     SDF_Shape,
}

SDF_CUBE_ARRAY_MAX :: 8

SDF_Compound_Data :: struct {
	subs:          [dynamic]SDF_Sub_Shape,
	// Jolt-style flat SoA 8-wide AVX2 Cube-Array accelerator (populated for 1..8 axis-aligned Box compounds)
	is_cube_array: bool,
	cube_count:    u8,
	valid_mask:    u8,
	cube_bevel:    f32,
	bound_radius:  f32,
	cube_cx:       simd.f32x8,
	cube_cy:       simd.f32x8,
	cube_cz:       simd.f32x8,
	cube_hx:       simd.f32x8,
	cube_hy:       simd.f32x8,
	cube_hz:       simd.f32x8,
	cube_raw_hx:   simd.f32x8,
	cube_raw_hy:   simd.f32x8,
	cube_raw_hz:   simd.f32x8,
}

SDF_MAX_BEND_WARPS    :: 4
SDF_MAX_DEFORM_STAMPS :: 16

SDF_Deform_Stamp_Kind :: enum u8 {
	Dent_Inward      = 0,
	Bulge_Outward    = 1,
	Shockwave_Ripple = 2,
	Twist_Shear      = 3,
}

SDF_Deform_Stamp_Warp :: struct {
	center: [3]f32, // Shape-local center (scaled and shifted by -com_local)
	normal: [3]f32, // Unit shape-local surface normal
	radius: f32,    // Influence radius R (> 0.15)
	depth:  f32,    // Net signed displacement depth (plastic + elastic)
	age:    f32,    // Stamp age in seconds (for Shockwave_Ripple)
	kind:   SDF_Deform_Stamp_Kind,
}

SDF_Deform_Stamp_List :: struct {
	stamps: [SDF_MAX_DEFORM_STAMPS]SDF_Deform_Stamp_Warp,
	count:  u8,
}

SDF_Bend_Warp :: struct {
	pivot:     [3]f32, // Hinge/pivot origin in shape-local space
	beam_axis: [3]f32, // Unit axis away from anchor along the member
	bend_dir:  [3]f32, // Unit deflection direction orthogonal to beam_axis
	hinge_rot: [3]f32, // Unit rotation axis = cross(beam_axis, bend_dir)
	half_span: f32,    // Smooth C^2 hinge length along beam_axis (>0)
	max_angle: f32,    // Peak bend angle in radians beyond the hinge
}

SDF_Bend_Warp_List :: struct {
	warps: [SDF_MAX_BEND_WARPS]SDF_Bend_Warp,
	count: u8,
}

SDF_Shape :: struct {
	kind:           SDF_Shape_Kind,
	local_aabb_min: [3]f32,
	local_aabb_max: [3]f32,

	// Analytic primitive params
	radius:         f32,    // Sphere, Capsule
	half_extents:   [3]f32, // Box
	half_height:    f32,    // Capsule half-segment length (along local Y)
	plane_normal:   [3]f32, // Plane
	plane_dist:     f32,    // Plane

	// Complex / volumetric shapes
	convex:         ^SDF_Convex_Proxy,
	owns_convex:    bool,
	voxel_grid:     SDF_Voxel_Grid_View,
	voxel_grid64:   SDF_Voxel_Grid64_View,
	brickmap:       ^SDF_Brickmap,
	owns_brickmap:  bool,
	faker_mesh:     ^SDF_Faker_Mesh_Data,
	owns_faker:     bool,
	compound:       ^SDF_Compound_Data,
	owns_compound:  bool,
	bend_warps:         ^SDF_Bend_Warp_List,
	owns_bend_warps:    bool,
	deform_stamps:      ^SDF_Deform_Stamp_List,
	owns_deform_stamps: bool,
}

SDF_Body_Type :: enum u8 {
	Static    = 0,
	Dynamic   = 1,
	Kinematic = 2,
}

SDF_Body :: struct {
	id:                u32,
	active:            bool,
	body_type:         SDF_Body_Type,
	sleeping:          bool,
	sleep_timer:       f32,
	owner:             engine.Transform_Handle,

	channel:           Collision_Channel,
	blocks_channels:   Collision_Mask,
	collision_mask:    Collision_Mask,

	pos:               [3]f32, // World position of body center of mass (`origin + rot * com_local`)
	prev_pos:          [3]f32,
	rot:               quaternion128,
	prev_rot:          quaternion128,
	vel:               [3]f32,
	ang_vel:           [3]f32,
	com_local:         [3]f32, // Offset from Transform origin to CoM in body-local space

	inv_mass:             f32,
	inv_inertia_local:    [3]f32,
	inv_inertia_scalar:   f32,
	inv_inertia_world:    matrix[3, 3]f32,
	is_isotropic_inertia: bool,

	static_friction:   f32,
	dynamic_friction:  f32,
	restitution:       f32,
	linear_damping:    f32,
	angular_damping:   f32,
	gravity_scale:      f32,
	custom_gravity:     [3]f32,
	has_custom_gravity: bool,

	dof_lock_pos:      [3]bool,
	dof_lock_rot:      [3]bool,
	continuous_cd:     bool,

	has_kinematic_target: bool,
	kinematic_target_pos: [3]f32,
	kinematic_target_rot: quaternion128,

	shape:             SDF_Shape,
	world_aabb_min:    [3]f32,
	world_aabb_max:    [3]f32,

	precision:         SDF_Precision_Mode,
	use_gravity:       bool,
	is_trigger:        bool,
	np_anchor_pos:     [3]f32,
	np_anchor_rot:     quaternion128,
	np_anchor_valid:   bool,
	sleep_anchor_pos:  [3]f32,
	sleep_anchor_rot:  quaternion128,
	sleep_anchor_valid:bool,
	sleep_prev_v2:     f32,
	sleep_prev_w2:     f32,
	sleep_prev_w:      [3]f32,
	sleep_in_contact:  bool,
}

sdf_reset_body_sleep_state :: #force_inline proc(b: ^SDF_Body) {
	b.sleeping = false
	b.sleep_timer = 0
	b.sleep_anchor_valid = false
	b.sleep_prev_v2 = 0
	b.sleep_prev_w2 = 0
	b.sleep_prev_w = {}
}

SDF_Particle :: struct {
	active:         bool,
	pinned:         bool,
	pin_body:       u32, // SDF_INVALID_BODY if unattached or world-pinned
	pin_local:      [3]f32,
	pos:            [3]f32,
	prev_pos:       [3]f32,
	vel:            [3]f32,
	radius:         f32,
	inv_mass:       f32,
	restitution:    f32,
	friction:       f32,
	use_gravity:    bool,
	hit_normal:     [3]f32,
	had_hit:        bool,
	collision_mask: Collision_Mask,
}

SDF_Rope_Link :: struct {
	a, b:       u32,
	rest_len:   f32,
	compliance: f32,
}

SDF_Rope :: struct {
	active:         bool,
	first_particle: u32,
	particle_count: u32,
	first_link:     u32,
	link_count:     u32,
}

SDF_Cable_Node :: struct {
	pos:              [3]f32,
	prev_pos:         [3]f32,
	frame_pos:        [3]f32,
	vel:              [3]f32,
	inv_mass:         f32,
	contact_body:     u32,
	contact_normal:   [3]f32,
	contact_friction: f32,
}

SDF_Cable_Strand :: struct {
	nodes:            [dynamic]SDF_Cable_Node,
	pin_start:        bool,
	start_body:       u32,
	start_local:      [3]f32,
	pin_end:          bool,
	end_body:         u32,
	end_local:        [3]f32,
	total_length:     f32,
	seg_len:          f32,
	wrapped_length:   f32,
	free_length:      f32,
	last_max_tension: f32,
}

SDF_Cable :: struct {
	id:                 u32,
	active:             bool,
	sleeping:           bool,
	sleep_timer:        f32,
	strands:            [dynamic]SDF_Cable_Strand,
	radius:             f32,
	mass_per_meter:     f32,
	stretch_compliance: f32,
	bend_stiffness:     f32,
	damping:            f32,
	wrap_friction:      f32,
	break_tension:      f32,
	collide_with_world:    bool,
	collide_with_attached: bool,
	enable_wrapping:       bool,
	collision_mask:     Collision_Mask,
	aabb_min:           [3]f32,
	aabb_max:           [3]f32,
	cached_start_pos:   [3]f32,
	cached_end_pos:     [3]f32,
	dirty_mesh:         bool,
	cut_count:          i32,
}

SDF_Joint_Kind :: enum u8 {
	Distance    = 0,
	Ball_Socket = 1,
	Hinge       = 2,
	Slider      = 3,
	Fixed       = 4,
	Swing_Twist = 5,
}

SDF_Joint :: struct {
	active:              bool,
	broken:              bool,
	kind:                SDF_Joint_Kind,
	body_a:              u32,
	body_b:              u32, // SDF_INVALID_BODY attaches anchor to static world space `local_b`
	local_a:             [3]f32,
	local_b:             [3]f32,
	axis_a:              [3]f32,
	axis_b:              [3]f32,
	axis_normal_a:       [3]f32,
	axis_normal_b:       [3]f32,
	ref_rel_rot:         quaternion128,
	target_dist:         f32,
	compliance:          f32,
	min_limit:           f32,
	max_limit:           f32,
	swing_half_cone:     f32,
	twist_min:           f32,
	twist_max:           f32,
	max_friction_torque: f32,
	use_limits:          bool,
	break_force:         f32, // <= 0 = unbreakable
	last_lambda:         f32,
	last_impulse_mag:    f32,
}

SDF_Contact_Event :: struct {
	body_a, body_b:   u32,
	owner_a, owner_b: engine.Transform_Handle,
}

SDF_Body_Pair :: struct {
	a, b: u32,
}

SDF_Contact :: struct {
	body_a:      u32,
	body_b:      u32,
	point_world: [3]f32,
	local_a:     [3]f32,
	local_b:     [3]f32,
	normal:      [3]f32, // Points from B -> A (separation push for A)
	penetration: f32,    // > 0 when overlapping (<= 0 for speculative approaching gap)
	lambda_n:    f32,    // XPBD accumulated normal impulse multiplier
	pre_rel_vn:  f32,    // Pre-solve normal relative velocity (A - B) dot normal
}

SDF_Raycast_Hit :: struct {
	body_id:  u32,
	owner:    engine.Transform_Handle,
	channel:  Collision_Channel,
	position: [3]f32,
	normal:   [3]f32,
	distance: f32,
}

SDF_Solver_Body :: struct {
	pos:                [3]f32,
	inv_mass:           f32,
	rot:                quaternion128,
	prev_pos:           [3]f32,
	inv_inertia_scalar: f32,
	prev_rot:           quaternion128,
	vel:                [3]f32,
	is_isotropic:       bool,
	is_dynamic:         bool,
	ang_vel:            [3]f32,
	inv_inertia_world:  matrix[3, 3]f32,
}

SDF_Solver_Contact :: struct {
	body_a:      u32,
	body_b:      u32,
	local_a:     [3]f32,
	local_b:     [3]f32,
	normal:      [3]f32,
	penetration: f32,
	prev_pa:     [3]f32,
	prev_pb:     [3]f32,
	lambda_n:    f32,
	pre_rel_vn:  f32,
	mu_s:        f32,
	mu_d:        f32,
	restitution: f32,
}

SDF_Vel_Body :: struct #align(16) {
	vel:      [3]f32,
	inv_mass: f32,
	ang_vel:  [3]f32,
	_pad:     f32,
}

SDF_Pseudo_Body :: struct #align(16) {
	p_vel:     [3]f32,
	_pad0:     f32,
	p_ang_vel: [3]f32,
	_pad1:     f32,
}

SDF_SI_Contact :: struct {
	body_a:     u32,
	body_b:     u32,
	normal:     [3]f32,
	inv_eff_n:  f32,
	rn_a:       [3]f32,
	bias_v:     f32,
	rn_b:       [3]f32,
	bias_p:     f32,
	i_rn_a:     [3]f32,
	lambda_n:   f32,
	i_rn_b:     [3]f32,
	lambda_p:   f32,
	t1:         [3]f32,
	inv_eff_t1: f32,
	rt1_a:      [3]f32,
	lambda_t1:  f32,
	rt1_b:      [3]f32,
	mu:         f32,
	i_rt1_a:    [3]f32,
	inv_eff_t2: f32,
	i_rt1_b:    [3]f32,
	lambda_t2:  f32,
	t2:         [3]f32,
	rt2_a:      [3]f32,
	rt2_b:      [3]f32,
	i_rt2_a:    [3]f32,
	i_rt2_b:    [3]f32,
	orig_idx:   u32,
}

SDF_Cached_Pt :: struct {
	local_a:  [3]f32,
	lambda_n: f32,
	local_b:  [3]f32,
	pen0:     f32,
}

SDF_Pair_Cache_Entry :: struct {
	key:        u64,
	stamp:      u32,
	count:      u8,
	_pad:       [3]u8,
	normal_ref: [3]f32,
	jt_world:   [3]f32,
	avg_pw_ref: [3]f32,
	pts:        [4]SDF_Cached_Pt,
}

SDF_SI_Manifold_Pt :: struct {
	rn_a:      [3]f32,
	inv_eff_n: f32,
	rn_b:      [3]f32,
	bias_v:    f32,
	i_rn_a:    [3]f32,
	bias_p:    f32,
	i_rn_b:    [3]f32,
	lambda_n:  f32,
	lambda_p:  f32,
	orig_idx:  u32,
}

SDF_SI_Manifold :: struct {
	body_a:     u32,
	body_b:     u32,
	count:      u8,
	_pad0:      [3]u8,
	mu:         f32,
	normal:     [3]f32,
	t1:         [3]f32,
	inv_eff_t1: f32,
	rt1_a:      [3]f32,
	lambda_t1:  f32,
	rt1_b:      [3]f32,
	inv_eff_t2: f32,
	i_rt1_a:    [3]f32,
	lambda_t2:  f32,
	i_rt1_b:    [3]f32,
	t2:         [3]f32,
	rt2_a:      [3]f32,
	rt2_b:      [3]f32,
	i_rt2_a:    [3]f32,
	i_rt2_b:    [3]f32,
	i_n_a:      [3]f32,
	inv_eff_tw: f32,
	i_n_b:      [3]f32,
	lambda_tw:  f32,
	twist_rad:  f32,
	pts:        [4]SDF_SI_Manifold_Pt,
}

SDF_SI_Manifold_Span :: struct {
	start: u32,
	count: u8,
}

SDF_SI_Batch4_Pt :: struct {
	rn_ax, rn_ay, rn_az:       simd.f32x4,
	rn_bx, rn_by, rn_bz:       simd.f32x4,
	i_rn_ax, i_rn_ay, i_rn_az: simd.f32x4,
	i_rn_bx, i_rn_by, i_rn_bz: simd.f32x4,
	inv_eff_n:                 simd.f32x4,
	bias_v:                    simd.f32x4,
	bias_p:                    simd.f32x4,
	lambda_n:                  simd.f32x4,
	lambda_p:                  simd.f32x4,
	orig_idx:                  [4]u32,
}

SDF_SI_Batch4 :: struct {
	body_a:                      [4]u32,
	body_b:                      [4]u32,
	pt_cnt:                      [4]u8,
	max_pts:                     u8,
	_pad0:                       [3]u8,
	nx, ny, nz, mu:              simd.f32x4,
	t1x, t1y, t1z:               simd.f32x4,
	t2x, t2y, t2z:               simd.f32x4,
	rt1_ax, rt1_ay, rt1_az:      simd.f32x4,
	rt1_bx, rt1_by, rt1_bz:      simd.f32x4,
	i_rt1_ax, i_rt1_ay, i_rt1_az: simd.f32x4,
	i_rt1_bx, i_rt1_by, i_rt1_bz: simd.f32x4,
	rt2_ax, rt2_ay, rt2_az:      simd.f32x4,
	rt2_bx, rt2_by, rt2_bz:      simd.f32x4,
	i_rt2_ax, i_rt2_ay, i_rt2_az: simd.f32x4,
	i_rt2_bx, i_rt2_by, i_rt2_bz: simd.f32x4,
	i_n_ax, i_n_ay, i_n_az:       simd.f32x4,
	i_n_bx, i_n_by, i_n_bz:       simd.f32x4,
	inv_eff_t1:                  simd.f32x4,
	inv_eff_t2:                  simd.f32x4,
	inv_eff_tw:                  simd.f32x4,
	lambda_t1:                   simd.f32x4,
	lambda_t2:                   simd.f32x4,
	lambda_tw:                   simd.f32x4,
	twist_rad:                   simd.f32x4,
	pts:                         [4]SDF_SI_Batch4_Pt,
}

SDF_SI_Batch4_Spans :: struct {
	spans: [4]SDF_SI_Manifold_Span,
}

SDF_SI_Batch8_Pt :: struct {
	rn_ax, rn_ay, rn_az:       simd.f32x8,
	rn_bx, rn_by, rn_bz:       simd.f32x8,
	i_rn_ax, i_rn_ay, i_rn_az: simd.f32x8,
	i_rn_bx, i_rn_by, i_rn_bz: simd.f32x8,
	inv_eff_n:                 simd.f32x8,
	bias_v:                    simd.f32x8,
	bias_p:                    simd.f32x8,
	lambda_n:                  simd.f32x8,
	lambda_p:                  simd.f32x8,
	orig_idx:                  [8]u32,
}

SDF_SI_Batch8 :: struct {
	body_a:                      [8]u32,
	body_b:                      [8]u32,
	pt_cnt:                      [8]u8,
	max_pts:                     u8,
	_pad0:                       [7]u8,
	nx, ny, nz, mu:              simd.f32x8,
	t1x, t1y, t1z:               simd.f32x8,
	t2x, t2y, t2z:               simd.f32x8,
	rt1_ax, rt1_ay, rt1_az:      simd.f32x8,
	rt1_bx, rt1_by, rt1_bz:      simd.f32x8,
	i_rt1_ax, i_rt1_ay, i_rt1_az: simd.f32x8,
	i_rt1_bx, i_rt1_by, i_rt1_bz: simd.f32x8,
	rt2_ax, rt2_ay, rt2_az:      simd.f32x8,
	rt2_bx, rt2_by, rt2_bz:      simd.f32x8,
	i_rt2_ax, i_rt2_ay, i_rt2_az: simd.f32x8,
	i_rt2_bx, i_rt2_by, i_rt2_bz: simd.f32x8,
	i_n_ax, i_n_ay, i_n_az:       simd.f32x8,
	i_n_bx, i_n_by, i_n_bz:       simd.f32x8,
	inv_eff_t1:                  simd.f32x8,
	inv_eff_t2:                  simd.f32x8,
	inv_eff_tw:                  simd.f32x8,
	lambda_t1:                   simd.f32x8,
	lambda_t2:                   simd.f32x8,
	lambda_tw:                   simd.f32x8,
	twist_rad:                   simd.f32x8,
	pts:                         [4]SDF_SI_Batch8_Pt,
}

SDF_SI_Batch8_Spans :: struct {
	spans: [8]SDF_SI_Manifold_Span,
}

SDF_World_Config :: struct {
	gravity:                 [3]f32,
	substeps:                int,
	pos_iterations:          int,
	compliance:              f32,
	contact_margin:          f32,
	speculative_narrowphase: bool, // Once-per-frame speculative narrowphase reuse across substeps
	speculative_margin:      f32,
	adaptive_substeps:       bool, // Velocity-based substep tiering on calm rigid islands
	use_linearized_solver:   bool, // Hybrid precomputed-Jacobian warm-started SI + split-impulse solver for rigid piles
	si_substeps:             int,
	si_vel_iterations:       int,
	si_pos_iterations:       int,
	particle_self_collision: bool,
	use_multithreading:      bool,
	max_contacts_per_pair:   int,
	sleep_lin_vel_sq:        f32,
	sleep_ang_vel_sq:        f32,
	sleep_delay:             f32,
	track_contact_events:    bool,
}

SDF_Step_Stats :: struct {
	step_ms:           f64,
	broadphase_ms:     f64,
	narrowphase_ms:    f64,
	solver_ms:         f64,
	broadphase_pairs:  int,
	raw_contacts:      int,
	reduced_contacts:  int,
	active_bodies:     int,
	sleeping_bodies:   int,
	active_particles:  int,
	active_joints:     int,
	active_cables:     int,
	islands:           int,
	speculative_reused:bool,
}

SDF_SAP_Entry :: struct {
	min_a, max_a: f32,
	min_b, max_b: f32,
	min_c, max_c: f32,
	id:           u32,
	flags:        u32,
}

SDF_World :: struct {
	config:          SDF_World_Config,
	bodies:          [dynamic]SDF_Body,
	free_ids:        [dynamic]u32,
	particles:       [dynamic]SDF_Particle,
	rope_links:      [dynamic]SDF_Rope_Link,
	ropes:           [dynamic]SDF_Rope,
	cables:          [dynamic]SDF_Cable,
	joints:          [dynamic]SDF_Joint,
	broadphase_pairs:[dynamic]SDF_Body_Pair,
	contacts:        [dynamic]SDF_Contact,
	stats:           SDF_Step_Stats,
	brickmap_cache:  map[engine.Asset_GUID]^SDF_Brickmap,

	// Reusable scratch buffers for zero per-step heap churn
	_active_dyn_ids:   [dynamic]u32,
	_sap_entries:      [dynamic]SDF_SAP_Entry,
	_sap_axis:         int,
	_sap_dirty:        bool,
	_np_active_pairs:  [dynamic]SDF_Body_Pair,
	_np_pair_active:   [dynamic]u8,
	_solver_bodies:    [dynamic]SDF_Solver_Body,
	_solver_contacts:  [dynamic]SDF_Solver_Contact,
	_colored_contacts: [dynamic]SDF_Solver_Contact,
	_color_body_mask:  [dynamic]u64,
	_contact_color:    [dynamic]u8,
	_bp_static_ids:         [dynamic]u32,
	_bp_static_entries:     [dynamic]SDF_SAP_Entry,
	_bp_infinite_static_ids:[dynamic]u32,
	_bp_static_prefix_max:  [dynamic]f32,
	_bp_static_pair_batches:[dynamic][dynamic]SDF_Body_Pair,
	_bp_dyn_ids:            [dynamic]u32,
	_bp_prefix_max:    [dynamic]f32,
	_bp_cell_head:     [dynamic]i32,
	_bp_cell_stamp:    [dynamic]u32,
	_bp_cur_stamp:     u32,
	_bp_node_body:     [dynamic]u32,
	_bp_node_next:     [dynamic]i32,
	_bp_seen_stamp:    [dynamic]u32,
	_bp_seen_tick:     u32,
	_uf_parent:        [dynamic]i32,
	_uf_rank:          [dynamic]u8,
	_island_roots:     [dynamic]i32,
	_island_map:       [dynamic]i32,
	_island_offsets:   [dynamic]int,
	_island_counts:    [dynamic]int,
	_island_cursor:    [dynamic]int,
	_sorted_contacts:  [dynamic]SDF_Contact,
	_np_batches:       [dynamic][dynamic]SDF_Contact,
	_np_raw_scratch:   [dynamic][dynamic]SDF_Contact,
	_np_raw_cnts:      [dynamic]int,
	_p_cell_head:      [dynamic]i32,
	_p_cell_stamp:     [dynamic]u32,
	_p_cur_stamp:      u32,
	_p_node_next:      [dynamic]i32,
	_cable_obs_ids:    [dynamic]u32,
	_cable_anchors:    [dynamic]int,
	_cable_node_dists: [dynamic]f32,
	_vel_bodies:       [dynamic]SDF_Vel_Body,
	_pseudo_bodies:    [dynamic]SDF_Pseudo_Body,
	_si_contacts:      [dynamic]SDF_SI_Contact,
	_si_colored:       [dynamic]SDF_SI_Contact,
	_si_manifolds:     [dynamic]SDF_SI_Manifold,
	_si_spans:         [dynamic]SDF_SI_Manifold_Span,
	_si_batches4:      [dynamic]SDF_SI_Batch4,
	_si_b4_spans:      [dynamic]SDF_SI_Batch4_Spans,
	_si_batches8:      [dynamic]SDF_SI_Batch8,
	_si_b8_spans:      [dynamic]SDF_SI_Batch8_Spans,
	_si_tail_spans:    [dynamic]SDF_SI_Manifold_Span,
	_body_moved_bits:  [dynamic]u64,
	_bp_batches:       [dynamic][dynamic]SDF_Body_Pair,
	_pair_cache:       [dynamic]SDF_Pair_Cache_Entry,
	_pair_cache_stamp: u32,

	// Parallel batch4/batch8 wave coloring buffers (for LargeIsland multi-core solve)
	_si_b4_wave_off:   [dynamic]int,
	_si_b4_wave_cnt:   [dynamic]int,
	_si_b4_reordered:  [dynamic]SDF_SI_Batch4,
	_si_b8_reordered:  [dynamic]SDF_SI_Batch8,

	// Contact & Sensor begin/end event tracking
	contact_begin:       [dynamic]SDF_Contact_Event,
	contact_end:         [dynamic]SDF_Contact_Event,
	sensor_begin:        [dynamic]SDF_Contact_Event,
	sensor_end:          [dynamic]SDF_Contact_Event,
	_prev_contact_pairs: map[u64]SDF_Contact_Event,
	_curr_contact_pairs: map[u64]SDF_Contact_Event,
	_prev_sensor_pairs:  map[u64]SDF_Contact_Event,
	_curr_sensor_pairs:  map[u64]SDF_Contact_Event,
}

sdf_default_config :: proc() -> SDF_World_Config {
	return SDF_World_Config{
		gravity                 = {0, -9.81, 0},
		substeps                = 6,
		pos_iterations          = 2,
		compliance              = 0.0,
		contact_margin          = 0.005,
		speculative_narrowphase = false,
		speculative_margin      = 0.025,
		adaptive_substeps       = false,
		use_linearized_solver   = true,
		si_substeps             = 1,
		si_vel_iterations       = 4,
		si_pos_iterations       = 2,
		particle_self_collision = false,
		use_multithreading      = true,
		max_contacts_per_pair   = 8,
		sleep_lin_vel_sq        = 0.0025, // (0.05 m/s)^2
		sleep_ang_vel_sq        = 0.0025, // (0.05 rad/s)^2
		sleep_delay             = 0.45,
	}
}

// Tiered "Good-Enough" high-throughput preset: warm-started SI + split-impulse solver
// with SIMD convex narrowphase and fast settling for maximum rigid-body pile throughput.
sdf_fast_config :: proc() -> SDF_World_Config {
	cfg := sdf_default_config()
	cfg.substeps = 4
	cfg.pos_iterations = 2
	cfg.compliance = 1e-6
	cfg.speculative_narrowphase = false
	cfg.adaptive_substeps = true
	cfg.use_linearized_solver = true
	cfg.si_substeps = 1
	cfg.si_vel_iterations = 2
	cfg.si_pos_iterations = 2
	cfg.sleep_lin_vel_sq = 0.0144 // (0.12 m/s)^2
	cfg.sleep_ang_vel_sq = 0.0064 // (0.08 rad/s)^2
	cfg.sleep_delay = 0.25
	return cfg
}

sdf_world_create :: proc(config := SDF_World_Config{}, alloc := context.allocator) -> ^SDF_World {
	cfg := config
	if cfg.substeps <= 0 do cfg = sdf_default_config()
	if cfg.speculative_margin <= 0 do cfg.speculative_margin = 0.025
	w := new(SDF_World, alloc)
	w.config = cfg
	w.bodies = make([dynamic]SDF_Body, 0, 256, alloc)
	w.free_ids = make([dynamic]u32, 0, 64, alloc)
	w.particles = make([dynamic]SDF_Particle, 0, 256, alloc)
	w.rope_links = make([dynamic]SDF_Rope_Link, 0, 256, alloc)
	w.ropes = make([dynamic]SDF_Rope, 0, 16, alloc)
	w.cables = make([dynamic]SDF_Cable, 0, 16, alloc)
	w.joints = make([dynamic]SDF_Joint, 0, 64, alloc)
	w.broadphase_pairs = make([dynamic]SDF_Body_Pair, 0, 1024, alloc)
	w.contacts = make([dynamic]SDF_Contact, 0, 2048, alloc)
	w.brickmap_cache = make(map[engine.Asset_GUID]^SDF_Brickmap, 32, alloc)

	w._active_dyn_ids = make([dynamic]u32, 0, 256, alloc)
	w._sap_entries = make([dynamic]SDF_SAP_Entry, 0, 256, alloc)
	w._sap_axis = 0
	w._np_active_pairs = make([dynamic]SDF_Body_Pair, 0, 1024, alloc)
	w._np_pair_active = make([dynamic]u8, 0, 1024, alloc)
	w._solver_bodies = make([dynamic]SDF_Solver_Body, 0, 256, alloc)
	w._solver_contacts = make([dynamic]SDF_Solver_Contact, 0, 2048, alloc)
	w._colored_contacts = make([dynamic]SDF_Solver_Contact, 0, 2048, alloc)
	w._color_body_mask = make([dynamic]u64, 0, 256, alloc)
	w._contact_color = make([dynamic]u8, 0, 2048, alloc)
	w._bp_static_ids = make([dynamic]u32, 0, 64, alloc)
	w._bp_static_entries = make([dynamic]SDF_SAP_Entry, 0, 64, alloc)
	w._bp_infinite_static_ids = make([dynamic]u32, 0, 8, alloc)
	w._bp_static_prefix_max = make([dynamic]f32, 0, 64, alloc)
	w._bp_static_pair_batches = make([dynamic][dynamic]SDF_Body_Pair, 0, 16, alloc)
	w._bp_dyn_ids = make([dynamic]u32, 0, 256, alloc)
	w._bp_prefix_max = make([dynamic]f32, 0, 256, alloc)
	w._bp_cell_head = make([dynamic]i32, 4096, alloc)
	w._bp_cell_stamp = make([dynamic]u32, 4096, alloc)
	w._bp_node_body = make([dynamic]u32, 0, 1024, alloc)
	w._bp_node_next = make([dynamic]i32, 0, 1024, alloc)
	w._bp_seen_stamp = make([dynamic]u32, 0, 256, alloc)
	w._uf_parent = make([dynamic]i32, 0, 256, alloc)
	w._uf_rank = make([dynamic]u8, 0, 256, alloc)
	w._island_roots = make([dynamic]i32, 0, 256, alloc)
	w._island_map = make([dynamic]i32, 0, 256, alloc)
	w._island_offsets = make([dynamic]int, 0, 256, alloc)
	w._island_counts = make([dynamic]int, 0, 256, alloc)
	w._island_cursor = make([dynamic]int, 0, 256, alloc)
	w._sorted_contacts = make([dynamic]SDF_Contact, 0, 2048, alloc)
	w._np_batches = make([dynamic][dynamic]SDF_Contact, 0, 64, alloc)
	w._np_raw_scratch = make([dynamic][dynamic]SDF_Contact, 0, 64, alloc)
	w._np_raw_cnts = make([dynamic]int, 0, 64, alloc)
	w._p_cell_head = make([dynamic]i32, 2048, alloc)
	w._p_cell_stamp = make([dynamic]u32, 2048, alloc)
	w._p_node_next = make([dynamic]i32, 0, 256, alloc)
	w._cable_obs_ids = make([dynamic]u32, 0, 64, alloc)
	w._cable_anchors = make([dynamic]int, 0, 64, alloc)
	w._cable_node_dists = make([dynamic]f32, 0, 128, alloc)
	w._vel_bodies = make([dynamic]SDF_Vel_Body, 0, 256, alloc)
	w._pseudo_bodies = make([dynamic]SDF_Pseudo_Body, 0, 256, alloc)
	w._si_contacts = make([dynamic]SDF_SI_Contact, 0, 2048, alloc)
	w._si_colored = make([dynamic]SDF_SI_Contact, 0, 2048, alloc)
	w._si_manifolds = make([dynamic]SDF_SI_Manifold, 0, 1024, alloc)
	w._si_spans = make([dynamic]SDF_SI_Manifold_Span, 0, 1024, alloc)
	w._si_batches4 = make([dynamic]SDF_SI_Batch4, 0, 256, alloc)
	w._si_b4_spans = make([dynamic]SDF_SI_Batch4_Spans, 0, 256, alloc)
	w._si_batches8 = make([dynamic]SDF_SI_Batch8, 0, 128, alloc)
	w._si_b8_spans = make([dynamic]SDF_SI_Batch8_Spans, 0, 128, alloc)
	w._si_tail_spans = make([dynamic]SDF_SI_Manifold_Span, 0, 256, alloc)
	w._body_moved_bits = make([dynamic]u64, 0, 32, alloc)
	w._bp_batches = make([dynamic][dynamic]SDF_Body_Pair, 0, 16, alloc)
	w._pair_cache = make([dynamic]SDF_Pair_Cache_Entry, 2048, alloc)
	w._pair_cache_stamp = 1
	w._si_b4_wave_off = make([dynamic]int, 0, 32, alloc)
	w._si_b4_wave_cnt = make([dynamic]int, 0, 32, alloc)
	w._si_b4_reordered = make([dynamic]SDF_SI_Batch4, 0, 256, alloc)
	w._si_b8_reordered = make([dynamic]SDF_SI_Batch8, 0, 128, alloc)
	w.contact_begin = make([dynamic]SDF_Contact_Event, 0, 64, alloc)
	w.contact_end = make([dynamic]SDF_Contact_Event, 0, 64, alloc)
	w.sensor_begin = make([dynamic]SDF_Contact_Event, 0, 32, alloc)
	w.sensor_end = make([dynamic]SDF_Contact_Event, 0, 32, alloc)
	w._prev_contact_pairs = make(map[u64]SDF_Contact_Event, 128, alloc)
	w._curr_contact_pairs = make(map[u64]SDF_Contact_Event, 128, alloc)
	w._prev_sensor_pairs = make(map[u64]SDF_Contact_Event, 32, alloc)
	w._curr_sensor_pairs = make(map[u64]SDF_Contact_Event, 32, alloc)
	if cfg.use_multithreading {
		core.job_system_init()
	}
	return w
}

@(private = "file")
_prefault_dyn :: #force_inline proc(arr: ^[dynamic]$T, cap_needed: int) {
	if cap_needed <= cap(arr^) do return
	if len(arr^) == 0 {
		resize(arr, cap_needed)
		clear(arr)
	} else {
		reserve(arr, cap_needed)
	}
}

// Pre-allocates and pre-faults all internal scratch arrays, worker pools, and pair
// caches for a target body/manifold budget so steady-state steps do zero heap ops.
sdf_world_reserve :: proc(w: ^SDF_World, max_bodies: int, max_manifolds: int = 0) {
	if w == nil do return
	nb := max(max_bodies, 64)
	nm := max_manifolds if max_manifolds > 0 else max(nb * 8, 2048)
	npairs := max(nm * 2, 4096)
	ncontacts := max(nm * 3, 4096)
	b4_cap := (nm + 3) / 4 + 16
	words := (nb + 63) / 64
	alloc := w.bodies.allocator

	reserve(&w.bodies, nb)
	_prefault_dyn(&w._active_dyn_ids, nb)
	_prefault_dyn(&w._bp_dyn_ids, nb)
	_prefault_dyn(&w._bp_prefix_max, nb)
	_prefault_dyn(&w._bp_static_ids, 64)
	_prefault_dyn(&w._sap_entries, nb)
	_prefault_dyn(&w._vel_bodies, nb)
	_prefault_dyn(&w._pseudo_bodies, nb)
	_prefault_dyn(&w._body_moved_bits, words)
	_prefault_dyn(&w.broadphase_pairs, npairs)
	_prefault_dyn(&w.contacts, ncontacts)
	_prefault_dyn(&w._si_spans, nm)
	_prefault_dyn(&w._si_tail_spans, nm)
	_prefault_dyn(&w._si_manifolds, nm)
	_prefault_dyn(&w._si_b4_spans, b4_cap)
	_prefault_dyn(&w._si_batches4, b4_cap)
	b8_cap := (nm + 7) / 8 + 16
	_prefault_dyn(&w._si_b8_spans, b8_cap)
	_prefault_dyn(&w._si_batches8, b8_cap)

	bp_each := max(npairs / 4, 2048)
	for len(w._bp_batches) < 8 {
		append(&w._bp_batches, make([dynamic]SDF_Body_Pair, 0, bp_each, alloc))
	}
	for &bb in w._bp_batches {
		_prefault_dyn(&bb, bp_each)
	}

	np_each := max(ncontacts / 16, 512)
	for len(w._np_batches) < 32 {
		append(&w._np_batches, make([dynamic]SDF_Contact, 0, np_each, alloc))
	}
	for &nb_arr in w._np_batches {
		_prefault_dyn(&nb_arr, np_each)
	}
	for len(w._np_raw_scratch) < 32 {
		append(&w._np_raw_scratch, make([dynamic]SDF_Contact, 0, 64, alloc))
	}
	for &rs in w._np_raw_scratch {
		_prefault_dyn(&rs, 64)
	}
	if len(w._np_raw_cnts) < 32 {
		resize(&w._np_raw_cnts, 32)
	}

	_si_cache_ensure_cap(w, nm, 0)
}

sdf_brickmap_destroy :: proc(bm: ^SDF_Brickmap, alloc := context.allocator) {
	if bm == nil do return
	delete(bm.brick_indices)
	delete(bm.brick_active_bits)
	delete(bm.coarse_sdf)
	delete(bm.bricks)
	delete(bm.surface_verts)
	delete(bm.surface_tris)
	delete(bm.surface_edges)
	delete(bm.surface_samples)
	delete(bm.brick_tri_off)
	delete(bm.brick_tri_cnt)
	delete(bm.brick_tri_ids)
	delete(bm.brick_pt_off)
	delete(bm.brick_pt_cnt)
	delete(bm.brick_pts)
	free(bm, alloc)
}

sdf_gpu_export_destroy :: proc(exp: ^SDF_GPU_Export, alloc := context.allocator) {
	if exp == nil do return
	if exp.brick_indices != nil do delete(exp.brick_indices, alloc)
	if exp.brick_data != nil do delete(exp.brick_data, alloc)
	exp.brick_indices = nil
	exp.brick_data = nil
}

sdf_brickmap_export_gpu_buffers :: proc(bm: ^SDF_Brickmap, alloc := context.allocator) -> SDF_GPU_Export {
	if bm == nil do return {}
	exp: SDF_GPU_Export
	exp.origin = bm.origin
	exp.voxel_size = bm.voxel_size
	exp.grid_bricks = bm.grid_bricks
	exp.narrow_band = bm.narrow_band
	if len(bm.brick_indices) > 0 {
		exp.brick_indices = make([]i32, len(bm.brick_indices), alloc)
		copy(exp.brick_indices, bm.brick_indices[:])
	}
	if len(bm.bricks) > 0 {
		exp.brick_data = make([]f32, len(bm.bricks) * SDF_BRICK_SAMPLES, alloc)
		for &b, bi in bm.bricks {
			dst := exp.brick_data[bi * SDF_BRICK_SAMPLES : (bi + 1) * SDF_BRICK_SAMPLES]
			copy(dst, b.samples[:])
		}
	}
	return exp
}

sdf_convex_proxy_destroy :: proc(cp: ^SDF_Convex_Proxy, alloc := context.allocator) {
	if cp == nil do return
	delete(cp.planes)
	delete(cp.verts)
	delete(cp.edges)
	delete(cp.tris)
	delete(cp.plane_nx)
	delete(cp.plane_ny)
	delete(cp.plane_nz)
	delete(cp.plane_w)
	delete(cp.vert_x)
	delete(cp.vert_y)
	delete(cp.vert_z)
	delete(cp.edge_half_lens)
	free(cp, alloc)
}

sdf_faker_mesh_data_destroy :: proc(fm: ^SDF_Faker_Mesh_Data, alloc := context.allocator) {
	if fm == nil do return
	delete(fm.cut_planes)
	free(fm, alloc)
}

sdf_shape_destroy :: proc(s: ^SDF_Shape, alloc := context.allocator) {
	if s == nil do return
	if s.owns_convex && s.convex != nil {
		sdf_convex_proxy_destroy(s.convex, alloc)
		s.convex = nil
	}
	if s.owns_brickmap && s.brickmap != nil {
		sdf_brickmap_destroy(s.brickmap, alloc)
		s.brickmap = nil
	}
	if s.owns_faker && s.faker_mesh != nil {
		sdf_faker_mesh_data_destroy(s.faker_mesh, alloc)
		s.faker_mesh = nil
	}
	if s.owns_compound && s.compound != nil {
		for &sub in s.compound.subs {
			sdf_shape_destroy(&sub.shape, alloc)
		}
		delete(s.compound.subs)
		free(s.compound, alloc)
		s.compound = nil
	}
	if s.owns_bend_warps && s.bend_warps != nil {
		free(s.bend_warps, alloc)
		s.bend_warps = nil
		s.owns_bend_warps = false
	}
	if s.owns_deform_stamps && s.deform_stamps != nil {
		free(s.deform_stamps, alloc)
		s.deform_stamps = nil
		s.owns_deform_stamps = false
	}
}

sdf_world_destroy :: proc(w: ^SDF_World, alloc := context.allocator) {
	if w == nil do return
	for &b in w.bodies {
		if b.active {
			sdf_shape_destroy(&b.shape, alloc)
		}
	}
	for _, bm in w.brickmap_cache {
		sdf_brickmap_destroy(bm, alloc)
	}
	delete(w.brickmap_cache)
	delete(w.bodies)
	delete(w.free_ids)
	delete(w.particles)
	delete(w.rope_links)
	delete(w.ropes)
	for &cb in w.cables {
		for &st in cb.strands {
			delete(st.nodes)
		}
		delete(cb.strands)
	}
	delete(w.cables)
	delete(w.joints)
	delete(w.broadphase_pairs)
	delete(w.contacts)

	delete(w._active_dyn_ids)
	delete(w._sap_entries)
	delete(w._np_active_pairs)
	delete(w._np_pair_active)
	delete(w._solver_bodies)
	delete(w._solver_contacts)
	delete(w._colored_contacts)
	delete(w._color_body_mask)
	delete(w._contact_color)
	delete(w._bp_static_ids)
	delete(w._bp_static_entries)
	delete(w._bp_infinite_static_ids)
	delete(w._bp_static_prefix_max)
	for &sb in w._bp_static_pair_batches do delete(sb)
	delete(w._bp_static_pair_batches)
	delete(w._bp_dyn_ids)
	delete(w._bp_prefix_max)
	delete(w._bp_cell_head)
	delete(w._bp_cell_stamp)
	delete(w._bp_node_body)
	delete(w._bp_node_next)
	delete(w._bp_seen_stamp)
	delete(w._uf_parent)
	delete(w._uf_rank)
	delete(w._island_roots)
	delete(w._island_map)
	delete(w._island_offsets)
	delete(w._island_counts)
	delete(w._island_cursor)
	delete(w._sorted_contacts)
	for &bc in w._np_batches do delete(bc)
	delete(w._np_batches)
	for &rs in w._np_raw_scratch do delete(rs)
	delete(w._np_raw_scratch)
	delete(w._np_raw_cnts)
	delete(w._p_cell_head)
	delete(w._p_cell_stamp)
	delete(w._p_node_next)
	delete(w._cable_obs_ids)
	delete(w._cable_anchors)
	delete(w._cable_node_dists)
	delete(w._vel_bodies)
	delete(w._pseudo_bodies)
	delete(w._si_contacts)
	delete(w._si_colored)
	delete(w._si_manifolds)
	delete(w._si_spans)
	delete(w._si_batches4)
	delete(w._si_b4_spans)
	delete(w._si_batches8)
	delete(w._si_b8_spans)
	delete(w._si_tail_spans)
	delete(w._body_moved_bits)
	for &bp in w._bp_batches do delete(bp)
	delete(w._bp_batches)
	delete(w._pair_cache)
	delete(w._si_b4_wave_off)
	delete(w._si_b4_wave_cnt)
	delete(w._si_b4_reordered)
	delete(w._si_b8_reordered)
	delete(w.contact_begin)
	delete(w.contact_end)
	delete(w.sensor_begin)
	delete(w.sensor_end)
	delete(w._prev_contact_pairs)
	delete(w._curr_contact_pairs)
	delete(w._prev_sensor_pairs)
	delete(w._curr_sensor_pairs)
	free(w, alloc)
}

sdf_world_clear :: proc(w: ^SDF_World, alloc := context.allocator) {
	if w == nil do return
	for &b in w.bodies {
		if b.active {
			sdf_shape_destroy(&b.shape, alloc)
			b.active = false
		}
	}
	clear(&w.bodies)
	clear(&w.free_ids)
	clear(&w.particles)
	clear(&w.rope_links)
	clear(&w.ropes)
	for &cb in w.cables {
		for &st in cb.strands {
			delete(st.nodes)
		}
		delete(cb.strands)
	}
	clear(&w.cables)
	clear(&w.joints)
	clear(&w.broadphase_pairs)
	clear(&w.contacts)
	clear(&w._active_dyn_ids)
	clear(&w._bp_prefix_max)
	clear(&w._sap_entries)
	clear(&w._np_active_pairs)
	clear(&w._vel_bodies)
	clear(&w._pseudo_bodies)
	clear(&w._si_contacts)
	clear(&w._si_colored)
	clear(&w._si_manifolds)
	clear(&w._si_spans)
	clear(&w._si_batches4)
	clear(&w._si_b4_spans)
	clear(&w._si_batches8)
	clear(&w._si_b8_spans)
	clear(&w._si_tail_spans)
	clear(&w.contact_begin)
	clear(&w.contact_end)
	clear(&w.sensor_begin)
	clear(&w.sensor_end)
	clear(&w._prev_contact_pairs)
	clear(&w._curr_contact_pairs)
	clear(&w._prev_sensor_pairs)
	clear(&w._curr_sensor_pairs)
	w._pair_cache_stamp += 2
}

@(optimization_mode = "favor_size")
sdf_quat_rotate :: #force_inline proc(q: quaternion128, v: [3]f32) -> [3]f32 #no_bounds_check {
	return linalg.quaternion128_mul_vector3(q, v)
}

@(optimization_mode = "favor_size")
sdf_quat_inv_rotate :: #force_inline proc(q: quaternion128, v: [3]f32) -> [3]f32 #no_bounds_check {
	return linalg.quaternion128_mul_vector3(conj(q), v)
}

@(optimization_mode = "favor_size")
sdf_update_body_inertia_world :: #force_inline proc(b: ^SDF_Body) #no_bounds_check {
	if b.body_type != .Dynamic || b.inv_mass <= 0 {
		b.inv_inertia_world = {}
		return
	}
	if b.is_isotropic_inertia {
		s := b.inv_inertia_scalar
		b.inv_inertia_world = matrix[3, 3]f32{
			s, 0, 0,
			0, s, 0,
			0, 0, s,
		}
		return
	}
	R := linalg.matrix3_from_quaternion(b.rot)
	D := matrix[3, 3]f32{
		b.inv_inertia_local.x, 0, 0,
		0, b.inv_inertia_local.y, 0,
		0, 0, b.inv_inertia_local.z,
	}
	b.inv_inertia_world = R * D * linalg.transpose(R)
}

sdf_update_body_world_aabb :: proc(b: ^SDF_Body) {
	if b.shape.kind == .Plane {
		// Semi-infinite static ground/wall plane AABB
		n := b.shape.plane_normal
		huge := f32(1e4)
		b.world_aabb_min = {-huge, -huge, -huge}
		b.world_aabb_max = { huge,  huge,  huge}
		if abs(n.y) > 0.999 {
			if n.y > 0 {
				b.world_aabb_max.y = b.pos.y + b.shape.plane_dist + 0.05
			} else {
				b.world_aabb_min.y = b.pos.y - b.shape.plane_dist - 0.05
			}
		}
		return
	}
	if b.shape.kind == .Sphere {
		r := b.shape.radius
		b.world_aabb_min = b.pos - [3]f32{r, r, r}
		b.world_aabb_max = b.pos + [3]f32{r, r, r}
		return
	}
	if b.shape.kind == .Compound && b.shape.compound != nil && len(b.shape.compound.subs) > 0 {
		wmin := [3]f32{1e30, 1e30, 1e30}
		wmax := [3]f32{-1e30, -1e30, -1e30}
		for &sub in b.shape.compound.subs {
			sub_pos := b.pos + sdf_quat_rotate(b.rot, sub.local_pos)
			sub_rot := linalg.normalize(b.rot * sub.local_rot)
			smin, smax: [3]f32
			if sub.shape.kind == .Sphere {
				r := sub.shape.radius
				smin = sub_pos - [3]f32{r, r, r}
				smax = sub_pos + [3]f32{r, r, r}
			} else {
				lc := (sub.shape.local_aabb_min + sub.shape.local_aabb_max) * 0.5
				le := (sub.shape.local_aabb_max - sub.shape.local_aabb_min) * 0.5
				R := linalg.matrix3_from_quaternion(sub_rot)
				wc := sub_pos + R * lc
				we := [3]f32{
					abs(R[0, 0]) * le.x + abs(R[0, 1]) * le.y + abs(R[0, 2]) * le.z,
					abs(R[1, 0]) * le.x + abs(R[1, 1]) * le.y + abs(R[1, 2]) * le.z,
					abs(R[2, 0]) * le.x + abs(R[2, 1]) * le.y + abs(R[2, 2]) * le.z,
				}
				smin = wc - we
				smax = wc + we
			}
			wmin = {min(wmin.x, smin.x), min(wmin.y, smin.y), min(wmin.z, smin.z)}
			wmax = {max(wmax.x, smax.x), max(wmax.y, smax.y), max(wmax.z, smax.z)}
		}
		has_warp := (b.shape.bend_warps != nil && b.shape.bend_warps.count > 0) ||
		            (b.shape.deform_stamps != nil && b.shape.deform_stamps.count > 0)
		if has_warp && b.shape.local_aabb_max != b.shape.local_aabb_min {
			lc := (b.shape.local_aabb_min + b.shape.local_aabb_max) * 0.5
			le := (b.shape.local_aabb_max - b.shape.local_aabb_min) * 0.5
			R := linalg.matrix3_from_quaternion(b.rot)
			wc := b.pos + R * lc
			we := [3]f32{
				abs(R[0, 0]) * le.x + abs(R[0, 1]) * le.y + abs(R[0, 2]) * le.z,
				abs(R[1, 0]) * le.x + abs(R[1, 1]) * le.y + abs(R[1, 2]) * le.z,
				abs(R[2, 0]) * le.x + abs(R[2, 1]) * le.y + abs(R[2, 2]) * le.z,
			}
			wmin = {min(wmin.x, wc.x - we.x), min(wmin.y, wc.y - we.y), min(wmin.z, wc.z - we.z)}
			wmax = {max(wmax.x, wc.x + we.x), max(wmax.y, wc.y + we.y), max(wmax.z, wc.z + we.z)}
		}
		b.world_aabb_min = wmin
		b.world_aabb_max = wmax
		return
	}
	lmin := b.shape.local_aabb_min
	lmax := b.shape.local_aabb_max
	c := (lmin + lmax) * 0.5
	e := (lmax - lmin) * 0.5
	R := linalg.matrix3_from_quaternion(b.rot)
	wc := b.pos + R * c
	we := [3]f32{
		abs(R[0, 0]) * e.x + abs(R[0, 1]) * e.y + abs(R[0, 2]) * e.z,
		abs(R[1, 0]) * e.x + abs(R[1, 1]) * e.y + abs(R[1, 2]) * e.z,
		abs(R[2, 0]) * e.x + abs(R[2, 1]) * e.y + abs(R[2, 2]) * e.z,
	}
	b.world_aabb_min = wc - we
	b.world_aabb_max = wc + we
}
