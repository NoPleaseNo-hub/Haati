package cad_csg

// Component definitions for the CAD Blockout & Red Faction Destructible CSG System.
//
// `CSGVolume` stores an authored hierarchy of non-destructive CAD brushes (`CSG_Brush`),
// partitioned at compile/runtime into 8m x 8m x 8m Spatial CSG Chunks (`CSG_Chunk`)
// with an SOA AABB broadphase array (`brush_aabbs`) for cache-friendly culling.

import "base:intrinsics"
import "base:runtime"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import physics3d "haati:packages/physics3d"

CSG_DEFAULT_CHUNK_SIZE :: f32(8.0)
// Volume role controls whether a CSGVolume renders visibly, acts as an invisible
// solid blocker, or acts as an overlap-only trigger sensor volume.
CSG_Volume_Role :: enum u8 {
	Solid_Rendered = 0, // Standard visible solid CSG geometry
	Collision_Only = 1, // Invisible solid blocker (primitive or simplified CSG_Convex; no render/shadow/WorldSDF)
	Trigger_Volume = 2, // Invisible overlap sensor volume (primitive or simplified CSG_Convex; is_trigger = true)
}

// Mutually exclusive identity of a CSGVolume (eliminates impossible `is_faker_mesh && is_ghoul_bone_csg` states).
CSG_Volume_Kind :: enum u8 {
	Brush_Volume = 0, // Standard authored CAD/CSG brush or baked convex hull volume
	Faker_Mesh   = 1, // Inner Mesh Instance wrapped by destructible CSG Collider (`.fmesh`)
	Ghoul_Bone   = 2, // Skeletal-rig bone CSG volume for limb dismemberment/slicing
}

// Authored configuration flags for `CSGVolume` (serialized as a single compact integer in TLV & editable in Inspector).
CSG_Volume_Flag :: enum u8 {
	Dynamic_Rigidbody         = 0,  // Dynamic SDF rigidbody instead of static chunks
	Soft_Deform               = 1,  // Coordinate-offset dent/bend deformation enabled
	Spawn_Debris              = 2,  // Spawn cosmetic debris shards on blast
	Preserve_Craters          = 3,  // Replay recorded craters on editor rebuild
	Cast_Planar_Shadows       = 4,  // Cast real-time planar shadows
	Faker_Hide_Outer_Shell    = 5,  // Hide B's outer shell where it encloses inner mesh A
	Faker_Render_Cut_Interior = 6,  // Render B's interior cut faces where B cuts inside A
	Faker_Transfer_Dents      = 7,  // Transfer CSG soft-deformer dents/warps onto Faker Mesh
	Faker_Split_On_Slice      = 8,  // Split Faker Mesh when CSG B is sliced or severed
	Faker_Prune_Empty_Lips    = 9,  // Auto-prune hanging CSG lips with no mesh inside
	Has_Been_Sliced           = 10, // True once clipped/sliced so hybrid CSG SDF path stays active
}
CSG_Volume_Flags :: bit_set[CSG_Volume_Flag; u16]

// Ephemeral RAM-only runtime flags for `CSGVolume` (never serialized to `.scene`).
CSG_Runtime_Flag :: enum u8 {
	Compiled                 = 0,
	GPU_Dirty                = 1,
	Deform_GPU_Dirty         = 2,
	Deform_Debug_Heatmap     = 3,
	Converted_From_Mesh      = 4,
	Faker_Clipped_Empty      = 5,
	Faker_Async_In_Flight    = 6,
	Faker_Hold_Physics       = 7,
	Faker_Hide_Until_Clipped = 8,
	Last_Custom_Mat_White    = 9,
	Has_Cached_Local_AABB    = 10,
	Has_Physics_Sync         = 11,
	Has_Pending_Vel          = 12,
	Fused_Into_Ground        = 13,
}
CSG_Runtime_Flags :: bit_set[CSG_Runtime_Flag; u16]

// Compact 1-byte packed hot/wire metadata for `.fmesh` headers, network sync, and SOA broadphase records.
CSG_Packed_Meta :: bit_field u8 {
	role:         CSG_Volume_Role | 2, // 0=Solid_Rendered, 1=Collision_Only, 2=Trigger_Volume
	kind:         CSG_Volume_Kind | 2, // 0=Brush_Volume, 1=Faker_Mesh, 2=Ghoul_Bone
	dynamic_rb:   bool            | 1,
	destructible: bool            | 1,
	soft_deform:  bool            | 1,
	cast_shadows: bool            | 1,
}
#assert(size_of(CSG_Packed_Meta) == 1)

CSG_DEFAULT_VOLUME_FLAGS :: CSG_Volume_Flags{
	.Cast_Planar_Shadows,
	.Faker_Hide_Outer_Shell,
	.Faker_Render_Cut_Interior,
	.Faker_Transfer_Dents,
	.Faker_Split_On_Slice,
	.Faker_Prune_Empty_Lips,
}

// Physical & Destructible Material Presets for the Material Properties DataTable:
// Governs yield force required to break/shatter, crater radius scaling, fracture pattern,
// glass/ice translucency & cascade shatter threshold, and Soft Deformer Body parameters.
CSG_Material_Preset :: enum u8 {
	Concrete            = 0, // Standard structural concrete (medium yield force, Voronoi chunks)
	Reinforced_Concrete = 1, // Rebar-reinforced bunker concrete (high yield force, shallow spalling craters)
	Brick_Masonry       = 2, // Clay brick wall (low-medium yield force, stepped block fracture)
	Tempered_Glass      = 3, // See-through architectural glass (low yield force, concentric spiderweb shatter)
	Reinforced_Glass    = 4, // Laminated / wire-mesh security glass (high yield force, local punch hole only)
	Sheet_Ice           = 5, // Translucent brittle ice (very low yield force, wide crystalline shard shatter, low friction)
	Wood_Plank          = 6, // Timber / structural wood (splintering slabs)
	Steel_Plate         = 7, // Heavy armor steel (very high yield force, plastic denting via Soft Deformer)
	Soft_Metal_Panel    = 8, // Deformable sheet metal / vehicle hull / blast panel (plastic + elastic coordinate-offset denting)
	Soft_Rubber_Gel     = 9, // Elastic soft-body cushion / bumper (deep elastic coordinate-offset bounce-back)
}

// Fracture cleavage & damage response behavior in the Material Properties DataTable.
CSG_Fracture_Pattern :: enum u8 {
	Voronoi_Chunks       = 0, // Standard Red Faction faceted polyhedral crater
	Concentric_Spiderweb = 1, // Tempered glass radial/concentric shatter
	Crystalline_Shards   = 2, // Brittle ice / crystal wide-angle cleavage
	Rebar_Held_Cracks    = 3, // Reinforced concrete shallow spall crater
	Wired_Local_Hole     = 4, // Reinforced glass local punch-through without full pane collapse
	Block_Masonry        = 5, // Stepped brick/block fracture
	Splinter_Slabs       = 6, // Elongated wood splintering
	Plastic_Dent_Only    = 7, // Resists boolean cutting below yield force; deforms via Soft Deformer Coordinate Offset!
}

// Soft Deformer Brush / Impact Mode for vertex & UV-texture coordinate-offset deformation (`p' = p + Δp(x, t)`).
CSG_Soft_Deform_Mode :: enum u8 {
	Dent_Inward      = 0, // Pushes surface inward along -Normal with subtle radial rim bulge
	Bulge_Outward    = 1, // Pulls/bulges surface outward along +Normal
	Shockwave_Ripple = 2, // Damped sinusoidal concentric wave ring
	Twist_Shear      = 3, // Tangential swirl / shear displacement in the surface plane
	Bend_Beam        = 4, // Analytical Barr nonlinear hinge-bend (steel poles, girders, pipes)
}

// One active Soft Deformer coordinate-offset impulse stamp in volume-local space (`RAM-only` runtime state).
// Deforms rendered visual vertices & the 2D Deformation Offset Texture (`p' = p + Δp`) with spring-damper
// elastic recovery + permanent plastic denting while the underlying SDF collision evaluates analytical inverse warps!
CSG_Soft_Deform_Stamp :: struct {
	local_pos:      [3]f32,
	local_normal:   [3]f32,
	bend_axis:      [3]f32, // Unit longitudinal pole axis for `.Bend_Beam` (bend direction stored in `local_normal`)
	radius:         f32,
	plastic_depth:  f32, // Permanent plastic dent depth (m) or bend angle (rad for `.Bend_Beam`)
	elastic_depth:  f32, // Transient elastic displacement (m) or elastic bend angle (rad)
	elastic_vel:    f32, // Current elastic velocity (m/s or rad/s)
	stiffness:      f32, // Hooke spring constant k
	damping:        f32, // Damping / recovery rate c
	mode:           CSG_Soft_Deform_Mode,
	age:            f32,
}

// Recorded runtime blast/stamp so rebuilding CSG (when `preserve_craters_on_rebuild` is true)
// faithfully replays craters AND oriented Box/Cylinder/quality stamps unless cleared.
CSG_Recorded_Blast :: struct {
	local_pos:  [3]f32,
	radius:     f32,             // Local bounding radius (backward-compatible default for Sphere)
	local_half: [3]f32,          // Local half-extents (zero => fallback to `{radius, radius, radius}`)
	local_rot:  [4]f32,          // Local xyzw quaternion (zero => identity)
	jaggedness: f32,             // `< 0` => default `csg_settings.blast_jaggedness`, `>= 0` => exact recorded value
	seed:       u32,
	mat_slot:   u8,
	shape:      CSG_Stamp_Shape, // 0 = .Sphere (default)
	quality:    u8,              // 0 => 128 default
	has_stamp:  bool,            // true when `local_half`/`jaggedness`/`quality` were explicitly recorded
	color:      [4]u8,
}

// One authored CAD / CSG brush in a `CSGVolume`'s local space.
CSG_Brush :: struct {
	id:              u32,
	name:            string,
	op:              Brush_Op,
	primitive:       Brush_Primitive,
	material_preset: CSG_Material_Preset, // Physical & destructible material row from DataTable
	center:          [3]f32,
	size:            [3]f32, // Full width (X), height (Y), depth (Z) in meters
	yaw_deg:         f32,    // Rotation around Y in degrees
	uv_scale:        f32,    // Metric UV tiling scale
	uv_offset:       [2]f32, // Tangent-space UV offset (U, V) (RealtimeCSG TexGen)
	uv_rot_deg:      f32,    // Tangent-space UV rotation in degrees (RealtimeCSG TexGen)
	uv_lock_brush:   bool,   // false (default) = World-Locked seamless tiling; true = Brush/Hull-centroid locked
	color:           [4]u8,  // RGBA vertex color tint
	destructible:    bool,   // Can runtime Red Faction blasts carve this brush?
	anchored:        bool,   // Foundation anchor (prevents structural island collapse)

	// 2D Polyline / Catmull-Rom Spline Extrusion fields (used when `primitive == .Profile_2D`)
	profile_points:  [dynamic]CSG_Profile_Point,
	plane_normal:    [3]f32,
	plane_u:         [3]f32,
	plane_v:         [3]f32,
	extrude_height:  f32,
}

CSG_Destruction_Backend :: enum u8 {
	Lazy_Voxel_SDF  = 0, // Severed Steel Mode (Default): Pristine chunks stay exact polygons; blasted chunks convert on demand to sparse 64^3 Voxel SDF + Surface Nets & native SDF colliders!
	Pure_Convex_CSG = 1, // Classic Half-Space Convex Polyhedron boolean splitting
}

// One 8m x 8m x 8m spatial cell inside a `CSGVolume` (like a Voxel Chunk, but for exact CSG polyhedra).
// Owns its local convex polyhedra (or lazy-allocated Severed Steel `voxel_grid64`), cached triangulated vertices/indices,
// its own per-chunk GPU mesh GUID, and its own physics static BodyID.
CSG_Chunk :: struct {
	coord:                [3]i32,
	aabb_min:             [3]f32,
	aabb_max:             [3]f32,
	destructible_hulls:   [dynamic]CSG_Convex,
	indestructible_hulls: [dynamic]CSG_Convex,
	voxel_grid64:         ^CSG_Voxel_Grid64,
	verts:                [dynamic]gfx.Vertex,
	indices:              [dynamic]u32,
	submeshes:            [dynamic]engine.Mesh_Submesh,
	chunk_mesh_guid:      engine.Asset_GUID,
	static_body:          physics3d.BodyID,
	dirty_physics:        bool,
	dirty_gpu:            bool,
	coarse_hulls_dirty:   bool,
	has_analytic_pose:    bool,
	analytic_local_pos:   [3]f32,
	analytic_local_rot:   quaternion128,
	last_analytic_scale:  [3]f32,
}

// Optional Faker Mesh payload (`len == 1` ONLY when `vol.kind == .Faker_Mesh`, `nil` on plain CSG / Collision / Trigger volumes).
// Zero Faker bytes allocated or serialized for normal CSG brushes & collision volumes!
CSG_Faker_State :: struct {
	// 8-byte aligned
	slice_alloc:        runtime.Allocator `json:"-" inspect:"-"`,
	slice_planes:       [dynamic][4]f32   `inspect:"-"`, // Volume-local cut planes for sliced `.fmesh` pieces (dot(n, p) - d > 0 is carved away)
	mesh_local_id:      engine.Local_ID   `inspect:"-"`,
	cut_grid64:         ^CSG_Voxel_Grid64 `json:"-" inspect:"-"`,
	async_clip_gen:     u64               `json:"-" inspect:"-"`,

	// 4-byte aligned
	mesh_scale:         [3]f32,
	mesh_offset:        [3]f32,
	mesh_rot_deg:       [3]f32, // Local Euler rotation (Pitch, Yaw, Roll in degrees) of inner Mesh Instance
	stale_pivot_offset: [3]f32            `json:"-" inspect:"-"`,
	margin:             f32,    // How much larger CSG collider B is than inner mesh A (default +0.04m)

	// 1-byte aligned (Asset_GUID is [16]u8)
	mesh_guid:          engine.Asset_GUID `inspect:"-"`,
	material_guid:      engine.Asset_GUID `inspect:"-"`,
	physics_guid:       engine.Asset_GUID `json:"-" inspect:"-"`,
}

// Analytical SDF primitive kind used by `Analytic_Primitive_Fit` and `Multi_Primitive_Compound` wrappers
// (maps 1:1 to native `sdf.SDF_Shape_Kind` `.Sphere`, `.Box`, `.Capsule`, `.Cylinder` in `SDF_World`!).
CSG_Analytic_Prim_Kind :: enum u8 {
	Sphere   = 0,
	Box      = 1,
	Capsule  = 2,
	Cylinder = 3,
}

CSG_Analytic_Prim :: struct {
	local_rot:    [4]f32, // Quaternion (x, y, z, w) in volume-local space
	local_pos:    [3]f32,
	half_extents: [3]f32, // Box half-extents
	radius:       f32,    // Sphere / Capsule / Cylinder radius (or Box corner bevel)
	half_height:  f32,    // Capsule / Cylinder half-axis height along local Y
	kind:         CSG_Analytic_Prim_Kind,
}

// How a 3D Mesh (or posed Skeletal Character / Statue) is decomposed & wrapped into a `CSGVolume` / SDF Collider!
CSG_Mesh_Wrap_Mode :: enum u8 {
	Exact_Face_Decompose     = 0, // Exact Concave-Plane Partitioning + 5-Ray Interior Classifier (low-poly CAD)
	Single_Bounding_Hull     = 1, // High-Density Geodesic k-DOP Hull (14..128 Fibonacci planes + tunable margin)
	Multi_Ray_Line_Trace     = 2, // Multi-Section Spherical Ray-Traced Hulls (2..16 sections + multipass refine)
	Anatomy_Sliced_Statue    = 3, // Humanoid / Statue Sliced Line-Trace (bands + limb/torso island separation)
	Analytic_Primitive_Fit   = 4, // Exact Analytical SDF Primitive (Auto Best-Fit or Sphere / Capsule / Cylinder / Box)
	Multi_Primitive_Compound = 5, // Jolt-Style Multi-Collider SDF Compound (2..64 packed Spheres + Capsules + Boxes)
	FMesh_Brickmap_SDF       = 6, // Cached Mesh-SDF Brickmap + Sparse 64^3 Voxel Cuts (.fmesh)
}

// Fields ordered strictly descending by alignment (8 -> 4 -> 2 -> 1) for near-zero internal padding.
// Faker Mesh fields live in optional `faker_data` (`len == 0` on plain CSG / Collision / Trigger volumes).
@(component={menu="CSG/CSGVolume"})
@(typ_guid={guid = "a48c7e21-9b34-4d12-8f65-3c91a7b4e210"})
CSGVolume :: struct {
	// 8-byte aligned fields
	using base:              engine.CompData,
	brushes:                 [dynamic]CSG_Brush,
	runtime_hulls:           [dynamic]CSG_Convex            `inspect:"-"`, // Pre-carved / baked hulls (Mesh->CSG, Bake CSG, or detached islands)
	analytic_prims:          [dynamic]CSG_Analytic_Prim     `inspect:"-"`, // Exact SDF Sphere / Capsule / Cylinder / Box or Multi-Primitive Compound
	recorded_blasts:         [dynamic]CSG_Recorded_Blast    `inspect:"-"`,
	cut_material_palette:    [dynamic]engine.Asset_GUID     `inspect:"-"`, // Per-destruction material slots `1..7`
	soft_deform_stamps:      [dynamic]CSG_Soft_Deform_Stamp `json:"-" inspect:"-"`,
	brush_aabbs:             [dynamic][2][3]f32             `hide`,
	chunks:                  map[[3]i32]^CSG_Chunk          `json:"-" inspect:"-"`,
	surface_tag:             string,                                       // Open-ended Gameplay Tag (e.g. "Surface.Wood", "Surface.Metal")
	faker_data:              []CSG_Faker_State              `inspect:"-"`, // Empty (`nil`) for plain CSG/Collision/Trigger; 1 element for `.Faker_Mesh`
	csg_tri_async_gen:       u64                            `json:"-" inspect:"-"`,
	blast_async_gen:         u64                            `json:"-" inspect:"-"`,
	physics_world_id:        u64                            `json:"-" inspect:"-"`,
	physics_world_gen:       u64                            `json:"-" inspect:"-"`,

	// 4-byte aligned fields
	last_physics_rot:        [4]f32                         `json:"-" inspect:"-"`,
	last_physics_pos:        [3]f32                         `json:"-" inspect:"-"`,
	last_physics_scale:      [3]f32                         `json:"-" inspect:"-"`,
	cached_local_aabb_min:   [3]f32                         `json:"-" inspect:"-"`,
	cached_local_aabb_max:   [3]f32                         `json:"-" inspect:"-"`,
	pending_lin_vel:         [3]f32                         `json:"-" inspect:"-"`,
	pending_ang_vel:         [3]f32                         `json:"-" inspect:"-"`,
	chunk_size:              f32,
	blast_resistance:        f32, // Custom resistance multiplier (default 1.0)
	damage_strain_threshold: f32,
	blocks_channels:         physics3d.Collision_Mask,
	collision_mask:          physics3d.Collision_Mask,
	next_brush_id:           u32                            `inspect:"-"`,
	async_blast_in_flight:   i32                            `json:"-" inspect:"-"`,
	dynamic_body:            physics3d.BodyID               `json:"-" inspect:"-"`,
	faker_static_body:       physics3d.BodyID               `json:"-" inspect:"-"`,
	debris_settle_timer:     f32                            `json:"-" inspect:"-"`,

	// 2-byte aligned fields
	flags:                   CSG_Volume_Flags,
	runtime_flags:           CSG_Runtime_Flags              `json:"-" inspect:"-"`,

	// 1-byte aligned fields (Asset_GUID = [16]u8)
	custom_material_guid:    engine.Asset_GUID              `inspect:"-"`,
	damage_material_guid:    engine.Asset_GUID              `inspect:"-"`, // Optional bent/strained/scarred override material
	faker_cut_material_guid: engine.Asset_GUID              `inspect:"-"`, // Shared interior cut/crater/wound material override (all 3 kinds)
	mesh_guid:               engine.Asset_GUID              `json:"-" inspect:"-"`,
	material_preset:         CSG_Material_Preset,
	volume_role:             CSG_Volume_Role,
	kind:                    CSG_Volume_Kind,
	collision_channel:       physics3d.Collision_Channel,
	destruction_backend:     CSG_Destruction_Backend,
	wrap_mode_used:          CSG_Mesh_Wrap_Mode             `inspect:"-"`,
	lazy_collider_tier:      u8                             `json:"-" inspect:"-"`,
}

#assert(size_of(CSGVolume) <= 608)

// Returns the optional Faker Mesh payload pointer, or `nil` for non-Faker volumes.
csg_faker :: #force_inline proc(vol: ^CSGVolume) -> ^CSG_Faker_State {
	if vol == nil || len(vol.faker_data) == 0 do return nil
	return &vol.faker_data[0]
}

// Ensures `vol.faker_data` is allocated (1 element with default margin=0.04, scale={1,1,1}) and returns it.
csg_ensure_faker :: proc(vol: ^CSGVolume, alloc := context.allocator) -> ^CSG_Faker_State {
	if vol == nil do return nil
	if len(vol.faker_data) == 0 {
		use_alloc := alloc if alloc.procedure != nil else runtime.default_allocator()
		vol.faker_data = make([]CSG_Faker_State, 1, use_alloc)
		vol.faker_data[0] = CSG_Faker_State{
			slice_alloc = use_alloc,
			margin      = 0.04,
			mesh_scale  = {1, 1, 1},
		}
	}
	return &vol.faker_data[0]
}

// Releases `vol.faker_data` and its runtime buffers (used when switching away from `.Faker_Mesh` or cleaning up).
csg_free_faker_data :: proc(vol: ^CSGVolume) {
	if vol == nil || len(vol.faker_data) == 0 do return
	f := &vol.faker_data[0]
	if f.slice_planes != nil {
		delete(f.slice_planes)
		f.slice_planes = nil
	}
	if f.cut_grid64 != nil {
		csg_voxel64_free(f.cut_grid64)
		f.cut_grid64 = nil
	}
	use_alloc := f.slice_alloc if f.slice_alloc.procedure != nil else context.allocator
	delete(vol.faker_data, use_alloc)
	vol.faker_data = nil
}

csg_faker_mesh_guid :: #force_inline proc(vol: ^CSGVolume) -> engine.Asset_GUID {
	if f := csg_faker(vol); f != nil do return f.mesh_guid
	return {}
}

csg_faker_material_guid :: #force_inline proc(vol: ^CSGVolume) -> engine.Asset_GUID {
	if f := csg_faker(vol); f != nil do return f.material_guid
	return {}
}

csg_faker_mesh_local_id :: #force_inline proc(vol: ^CSGVolume) -> engine.Local_ID {
	if f := csg_faker(vol); f != nil do return f.mesh_local_id
	return 0
}

csg_faker_margin :: #force_inline proc(vol: ^CSGVolume) -> f32 {
	if f := csg_faker(vol); f != nil do return f.margin
	return 0.04
}

csg_faker_scale :: #force_inline proc(vol: ^CSGVolume) -> [3]f32 {
	if f := csg_faker(vol); f != nil do return f.mesh_scale
	return {1, 1, 1}
}

csg_faker_offset :: #force_inline proc(vol: ^CSGVolume) -> [3]f32 {
	if f := csg_faker(vol); f != nil do return f.mesh_offset
	return {}
}

csg_faker_rot_deg :: #force_inline proc(vol: ^CSGVolume) -> [3]f32 {
	if f := csg_faker(vol); f != nil do return f.mesh_rot_deg
	return {}
}

csg_faker_slice_planes :: #force_inline proc(vol: ^CSGVolume) -> [][4]f32 {
	if f := csg_faker(vol); f != nil do return f.slice_planes[:]
	return nil
}

csg_is_faker_mesh :: #force_inline proc(vol: ^CSGVolume) -> bool {
	return vol != nil && vol.kind == .Faker_Mesh
}

csg_is_ghoul_bone :: #force_inline proc(vol: ^CSGVolume) -> bool {
	return vol != nil && vol.kind == .Ghoul_Bone
}

csg_has_flag :: #force_inline proc(vol: ^CSGVolume, f: CSG_Volume_Flag) -> bool {
	return vol != nil && (f in vol.flags)
}

csg_set_flag :: #force_inline proc(vol: ^CSGVolume, f: CSG_Volume_Flag, on: bool) {
	if vol == nil do return
	if on {
		vol.flags += {f}
	} else {
		vol.flags -= {f}
	}
}

csg_has_rflag :: #force_inline proc(vol: ^CSGVolume, f: CSG_Runtime_Flag) -> bool {
	return vol != nil && (f in vol.runtime_flags)
}

csg_set_rflag :: #force_inline proc(vol: ^CSGVolume, f: CSG_Runtime_Flag, on: bool) {
	if vol == nil do return
	if on {
		vol.runtime_flags += {f}
	} else {
		vol.runtime_flags -= {f}
	}
}

csg_volume_pack_meta :: proc(vol: ^CSGVolume) -> CSG_Packed_Meta {
	if vol == nil do return {}
	any_dest := vol.volume_role == .Solid_Rendered
	if any_dest && len(vol.brushes) > 0 && len(vol.runtime_hulls) == 0 && vol.kind == .Brush_Volume {
		any_dest = false
		for &b in vol.brushes {
			if b.destructible {
				any_dest = true
				break
			}
		}
	}
	return CSG_Packed_Meta{
		role         = vol.volume_role,
		kind         = vol.kind,
		dynamic_rb   = .Dynamic_Rigidbody in vol.flags,
		destructible = any_dest,
		soft_deform  = .Soft_Deform in vol.flags,
		cast_shadows = .Cast_Planar_Shadows in vol.flags,
	}
}

csg_volume_apply_packed_meta :: proc(vol: ^CSGVolume, meta: CSG_Packed_Meta) {
	if vol == nil do return
	vol.volume_role = meta.role
	vol.kind        = meta.kind
	csg_set_flag(vol, .Dynamic_Rigidbody,   meta.dynamic_rb)
	csg_set_flag(vol, .Soft_Deform,         meta.soft_deform)
	csg_set_flag(vol, .Cast_Planar_Shadows, meta.cast_shadows)
	if vol.volume_role != .Solid_Rendered {
		vol.kind = .Brush_Volume
		vol.flags -= {.Dynamic_Rigidbody, .Soft_Deform, .Spawn_Debris, .Cast_Planar_Shadows}
	}
}

reset_CSGVolume :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	cleanup_CSGVolume(vol)
	vol.chunk_size = CSG_DEFAULT_CHUNK_SIZE
	vol.material_preset = .Concrete
	vol.blast_resistance = 1.0
	vol.custom_material_guid = {}
	vol.damage_material_guid = {}
	vol.damage_strain_threshold = 0.35
	vol.volume_role = .Solid_Rendered
	vol.kind = .Brush_Volume
	vol.flags = CSG_DEFAULT_VOLUME_FLAGS
	vol.runtime_flags = {}
	vol.destruction_backend = .Lazy_Voxel_SDF
	vol.faker_cut_material_guid = {}
	vol.collision_channel = .Solid_World
	vol.blocks_channels   = physics3d.CHANNEL_SOLID_WORLD
	vol.collision_mask    = physics3d.MASK_ALL
	vol.next_brush_id = 1
	_csg_invalidate_async_jobs(vol)
	vol.pending_lin_vel = {}
	vol.pending_ang_vel = {}
	vol.lazy_collider_tier = 0
	vol.debris_settle_timer = 0
	vol.physics_world_id = 0
	vol.physics_world_gen = 0
	_csg_has_unsynced_volumes = true
}

@(private = "file")
_next_csg_async_gen: u64 = 0

@(private = "package")
_csg_next_async_gen :: #force_inline proc() -> u64 {
	return intrinsics.atomic_add(&_next_csg_async_gen, 1) + 1
}

@(private = "package")
_csg_invalidate_async_jobs :: #force_inline proc(vol: ^CSGVolume) {
	if vol == nil do return
	vol.blast_async_gen       = _csg_next_async_gen()
	vol.csg_tri_async_gen     = _csg_next_async_gen()
	if f := csg_faker(vol); f != nil {
		f.async_clip_gen = _csg_next_async_gen()
	}
	vol.async_blast_in_flight = 0
}

on_validate_CSGVolume :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	if vol.volume_role != .Solid_Rendered {
		vol.kind = .Brush_Volume
		vol.flags -= {.Dynamic_Rigidbody, .Soft_Deform, .Spawn_Debris, .Cast_Planar_Shadows}
	}
	if vol.kind == .Faker_Mesh {
		f := csg_ensure_faker(vol)
		if f.margin <= 0 do f.margin = 0.04
		if f.mesh_scale == {} do f.mesh_scale = {1, 1, 1}
	} else if len(vol.faker_data) > 0 {
		csg_free_faker_data(vol)
	}
	_csg_invalidate_async_jobs(vol)
	vol.runtime_flags -= {.Compiled}
	_csg_has_unsynced_volumes = true
}

on_destroy_CSGVolume :: proc(vol: ^CSGVolume) {
	cleanup_CSGVolume(vol)
}

// Frees all brush strings and profile point buffers using `vol.brushes`'s recorded allocator
// (preventing allocator mismatch crashes when clearing brushes from `runtime.default_allocator()` scopes).
csg_volume_clear_brushes :: proc(vol: ^CSGVolume) {
	if vol == nil || vol.brushes == nil do return
	b_alloc := vol.brushes.allocator if vol.brushes.allocator.procedure != nil else runtime.default_allocator()
	for &b in vol.brushes {
		if len(b.name) > 0 do delete(b.name, b_alloc)
		if b.profile_points != nil do delete(b.profile_points)
	}
	clear(&vol.brushes)
}

cleanup_CSGVolume :: proc(vol: ^CSGVolume) {
	if vol == nil do return
	csg_volume_free_runtime(vol, true)
	if vol.runtime_hulls != nil {
		for &h in vol.runtime_hulls do convex_destroy(&h)
		delete(vol.runtime_hulls)
		vol.runtime_hulls = nil
	}
	if vol.brushes != nil {
		csg_volume_clear_brushes(vol)
		delete(vol.brushes)
		vol.brushes = nil
	}
	if vol.soft_deform_stamps != nil {
		delete(vol.soft_deform_stamps)
		vol.soft_deform_stamps = nil
	}
	if vol.cut_material_palette != nil {
		delete(vol.cut_material_palette)
		vol.cut_material_palette = nil
	}
	if vol.recorded_blasts != nil {
		delete(vol.recorded_blasts)
		vol.recorded_blasts = nil
	}
	if vol.analytic_prims != nil {
		delete(vol.analytic_prims)
		vol.analytic_prims = nil
	}
	if len(vol.faker_data) > 0 {
		csg_free_faker_data(vol)
	}
	engine.comp_zero(vol)
}

csg_volumes :: c_s_g_volumes


