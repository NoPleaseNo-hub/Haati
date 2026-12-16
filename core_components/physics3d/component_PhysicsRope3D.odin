package physics3d

// PhysicsRope3D — Wrappable, Restraining, Cuttable Rope & Chain Component
//
// Features:
// - Backed by Macklin Physics `SDF_Cable` solver (keeps rigid bodies on fast SIMD SI!).
// - Resolves any Rigidbody, dynamic/static CSGVolume, or collider as an endpoint anchor.
// - Supports obstacle wrapping with capstan friction and wrap-subtracted taut-span
//   two-way rigid-body restraint (zero rubber-band stretch under heavy loads).
// - Always-visible procedural PBR mesh rendering in Edit & Play mode:
//   Rope_Tube (Bishop-frame 3D cylinder), Chain_Links (interlocking 3D links), or
//   Ribbon (camera-facing mitered ribbon strip), with shadows & frustum culling.
// - Runtime cutting (`rope_cut_at_point`, `rope_cut_by_plane`, `rope_cut_segment`) and
//   automatic overload breaking (`break_tension`), plus CSG blast/slice integration.

import "core:math"
import "core:math/linalg"
import "core:sync"
import sdf "haati:packages/physics_sdf"
import "haati:engine"
import gfx "haati:engine/gfx"

Rope_Material_Preset :: enum u8 {
	Hemp_Rope      = 0,
	Steel_Cable    = 1,
	Iron_Chain     = 2,
	Elastic_Bungee = 3,
	Custom         = 4,
}

Rope_Visual_Style :: enum u8 {
	Rope_Tube   = 0,
	Chain_Links = 1,
	Ribbon      = 2,
	Hidden      = 3,
}

@(component={menu="Physics/PhysicsRope3D"})
@(typ_guid={guid = "b7c8d9e0-3344-4f5a-8b11-223344556677"})
PhysicsRope3D :: struct {
	using base: engine.CompData,

	// Attachments
	start_body:            engine.Ref `decor:header(text="Endpoints") decor:tooltip(desc="Transform to attach the start of the rope to. Leave empty to anchor to this entity.")`,
	start_offset:          [3]f32     `decor:tooltip(desc="Local-space offset of the start anchor on start_body (or world offset when unattached).")`,
	pin_start:             bool,
	end_body:              engine.Ref `decor:tooltip(desc="Transform to tie the end of the rope to (Rigidbody, CSGVolume, or static target). Leave empty for a free endpoint at end_offset.")`,
	end_offset:            [3]f32     `decor:tooltip(desc="Local-space offset of the end anchor on end_body (hangs downward by length along -Y when end_body and end_offset are empty).")`,
	pin_end:               bool,

	// Visuals (PBR Lit Procedural Mesh)
	visual_style:          Rope_Visual_Style `decor:header(text="Appearance") decor:tooltip(desc="Procedural 3D mesh style rendered at all times (Rope_Tube, Chain_Links, camera-facing Ribbon, or Hidden).")`,
	thickness:             f32               `decor:range(0.005,0.5) decor:tooltip(desc="Visual half-width / collision radius of the rope or chain in meters.")`,
	tint:                  [4]f32            `decor:color`,
	material:              engine.Asset_GUID `ext:"mat"`,
	cast_shadows:          bool,
	radial_sides:          i32               `decor:range(4,16)`,
	link_length_ratio:     f32               `decor:range(1.5,5.0)`,
	uv_tile_per_meter:     f32               `decor:min(0.1)`,

	// Simulation & Wrapping
	material_preset:       Rope_Material_Preset `decor:header(text="Physics & Wrapping") decor:tooltip(desc="Quick physical presets (use Custom to unlock manual stiffness, damping, and friction below).")`,
	length:                f32                  `decor:min(0) decor:tooltip(desc="Total rope rest length in meters. 0 = auto distance * slack_factor.")`,
	slack_factor:          f32                  `decor:range(1.0,2.5) decor:tooltip(desc="Multiplier applied when length == 0 (> 1.0 creates hanging catenary slack).")`,
	segments:              i32                  `decor:range(4,256)`,
	physics_node_cap:      i32                  `decor:range(0,128) decor:tooltip(desc="0 = Auto LOD (caps physics sim nodes at 32/48 while smoothing visuals with Catmull-Rom)")`,
	cuttable:              bool                 `decor:tooltip(desc="Allow CSG blasts, blade slices, and rope_cut_* calls to sever this rope.")`,
	break_tension:         f32                  `decor:min(0) decor:tooltip(desc="Maximum tension force before snapping automatically (0 = unbreakable).")`,
	collide_with_world:    bool,
	enable_wrapping:       bool                 `decor:tooltip(desc="Account for obstacle wrap arc length so taut spans tighten realistically around corners.")`,
	collide_with_attached: bool                 `decor:tooltip(desc="Allow rope interior nodes to collide with start_body / end_body itself (keep false unless tying around large objects).")`,

	// Custom Tuning
	mass_per_meter:        f32 `decor:header(text="Custom Material Tuning") decor:range(0.05,50.0)`,
	stiffness:             f32 `decor:range(0.0,1.0)`,
	bend_stiffness:        f32 `decor:range(0.0,1.0)`,
	damping:               f32 `decor:range(0.0,5.0)`,
	wrap_friction:         f32 `decor:range(0.0,2.0) decor:tooltip(desc="Capstan friction resisting sliding when wrapped around obstacles.")`,

	// Runtime Telemetry & Handles
	is_cut:                bool                 `json:"-"`,
	cut_count:             i32                  `json:"-"`,
	wrapped_length:        f32                  `json:"-"`,
	current_tension:       f32                  `json:"-"`,
	cable_id:              u32                  `json:"-" inspect:"-"`,
	is_bound:              bool                 `json:"-" inspect:"-"`,
	bound_world_gen:       u64                  `json:"-" inspect:"-"`,
	bound_segments:        i32                  `json:"-" inspect:"-"`,
	bound_start_body:      BodyID               `json:"-" inspect:"-"`,
	bound_end_body:        BodyID               `json:"-" inspect:"-"`,
	bound_preset:          Rope_Material_Preset `json:"-" inspect:"-"`,
	bound_authored_length: f32                  `json:"-" inspect:"-"`,
	mesh_guid:             engine.Asset_GUID    `json:"-" inspect:"-"`,
	mesh_uploaded:         bool                 `json:"-" inspect:"-"`,
	last_visual_hash:      u64                  `json:"-" inspect:"-"`,
	last_uploaded_sim_ver: u64                  `json:"-" inspect:"-"`,
}

reset_PhysicsRope3D :: proc(rope: ^PhysicsRope3D) {
	cleanup_PhysicsRope3D(rope)
	rope.pin_start             = true
	rope.pin_end               = true
	rope.start_offset          = {0, 0, 0}
	rope.end_offset            = {0, 0, 0}
	rope.length                = 0.0
	rope.slack_factor          = 1.06
	rope.segments              = 20
	rope.thickness             = 0.035
	rope.mass_per_meter        = 0.6
	rope.material_preset       = .Hemp_Rope
	rope.stiffness             = 1.0
	rope.bend_stiffness        = 0.15
	rope.damping               = 0.85
	rope.wrap_friction         = 0.55
	rope.collide_with_world    = true
	rope.enable_wrapping       = true
	rope.collide_with_attached = false
	rope.cuttable              = true
	rope.break_tension         = 0.0
	rope.visual_style          = .Rope_Tube
	rope.radial_sides          = 8
	rope.link_length_ratio     = 2.8
	rope.tint                  = {0.76, 0.64, 0.46, 1.0}
	rope.uv_tile_per_meter     = 2.0
	rope.cast_shadows          = true
	rope.cable_id              = sdf.SDF_INVALID_BODY
}

_destroy_rope_runtime :: proc(rope: ^PhysicsRope3D) {
	if rope == nil do return
	{
		wlock := physics_write_lock()
		defer physics_write_unlock(wlock)
		if rope.is_bound && rope.cable_id != sdf.SDF_INVALID_BODY &&
		   rope.bound_world_gen == _state.world_generation &&
		   _state.world_ready && _state.world != nil {
			sdf.sdf_remove_cable(_state.world, rope.cable_id)
		}
		rope.cable_id = sdf.SDF_INVALID_BODY
		rope.is_bound = false
		rope.bound_world_gen = 0
		rope.bound_segments = 0
		rope.bound_start_body = 0
		rope.bound_end_body = 0
		rope.bound_authored_length = 0
		rope.is_cut = false
		rope.cut_count = 0
		rope.wrapped_length = 0
		rope.current_tension = 0
	}
	// Release `physics_write_lock` BEFORE GPU/mesh cache removal to preserve lock ordering.
	if rope.mesh_uploaded && !engine.asset_guid_is_empty(rope.mesh_guid) {
		engine.mesh_remove_procedural(rope.mesh_guid)
	}
	rope.mesh_uploaded = false
	rope.last_visual_hash = 0
	rope.last_uploaded_sim_ver = 0
}

cleanup_PhysicsRope3D :: proc(rope: ^PhysicsRope3D) {
	_destroy_rope_runtime(rope)
	engine.comp_zero(rope)
	rope.cable_id = sdf.SDF_INVALID_BODY
}

on_destroy_PhysicsRope3D :: proc(rope: ^PhysicsRope3D) {
	_destroy_rope_runtime(rope)
}

@(private = "file")
_make_rope_mesh_guid :: proc(owner: engine.Transform_Handle) -> engine.Asset_GUID {
	if owner == {} do return {}
	b: [16]u8
	b[0] = 0x52; b[1] = 0x4F; b[2] = 0x50; b[3] = 0x45 // "ROPE"
	idx := owner.index
	gen := owner.generation
	b[4] = u8(idx); b[5] = u8(idx >> 8); b[6] = u8(idx >> 16); b[7] = u8(idx >> 24)
	b[8] = u8(gen); b[9] = u8(gen >> 8); b[10] = u8(gen >> 16); b[11] = u8(gen >> 24)
	b[12] = 0x7E; b[13] = 0x3D; b[14] = 0x91; b[15] = 0xA4
	return engine.Asset_GUID(b)
}

@(private = "file")
_resolve_rope_material_params :: proc(rope: ^PhysicsRope3D) -> (compliance, bend, damping, fric, mpm: f32) {
	mpm = max(rope.mass_per_meter, f32(0.05))
	switch rope.material_preset {
	case .Hemp_Rope:
		compliance = 0.0
		bend = 0.12
		damping = 0.85
		fric = 0.65
		mpm = max(mpm, f32(0.4))
	case .Steel_Cable:
		compliance = 0.0
		bend = 0.35
		damping = 0.45
		fric = 0.30
		mpm = max(mpm, f32(1.5))
	case .Iron_Chain:
		compliance = 0.0
		bend = 0.0
		damping = 1.10
		fric = 0.55
		mpm = max(mpm, f32(3.0))
	case .Elastic_Bungee:
		compliance = 0.0008
		bend = 0.05
		damping = 0.35
		fric = 0.45
	case .Custom:
		compliance = (1.0 - clamp(rope.stiffness, f32(0.0), f32(1.0))) * 0.002
		bend = clamp(rope.bend_stiffness, f32(0.0), f32(1.0))
		damping = max(rope.damping, f32(0.0))
		fric = clamp(rope.wrap_friction, f32(0.0), f32(2.0))
	}
	return
}

@(private = "file")
_resolve_ref_transform :: proc(w: ^engine.World, owner: engine.Transform_Handle, ref: ^engine.Ref) -> (engine.Transform_Handle, bool) {
	if w == nil || ref == nil do return {}, false
	if ref.handle != {} && engine.pool_valid(&w.transforms, ref.handle) {
		return engine.Transform_Handle(ref.handle), true
	}
	if ref.pptr.local_id != 0 {
		if ot := engine.pool_get(&w.transforms, engine.Handle(owner)); ot != nil && ot.scene != nil {
			if h, ok := engine.bimap_get(&ot.scene.local_ids, ref.pptr.local_id); ok && engine.pool_valid(&w.transforms, h) {
				ref.handle = h
				return engine.Transform_Handle(h), true
			}
		}
	}
	return {}, false
}

@(private)
_resolve_rope_endpoints :: proc(w: ^engine.World, rope: ^PhysicsRope3D) -> (
	start_pos: [3]f32,
	end_pos:   [3]f32,
	start_bid: BodyID,
	end_bid:   BodyID,
	start_h:   engine.Transform_Handle,
	end_h:     engine.Transform_Handle,
	ok:        bool,
) {
	if w == nil || rope == nil || !engine.pool_valid(&w.transforms, engine.Handle(rope.owner)) {
		return {}, {}, 0, 0, {}, {}, false
	}

	owner_tw := engine.transform_world(rope.owner)
	owner_q := _world_quat(owner_tw.rotation)

	// Start endpoint: uses `start_body` if assigned (via handle or serialized local_id), else `rope.owner`
	start_h = rope.owner
	if sh, has_s := _resolve_ref_transform(w, rope.owner, &rope.start_body); has_s {
		start_h = sh
	}
	start_tw := owner_tw if start_h == rope.owner else engine.transform_world(start_h)
	start_q := owner_q if start_h == rope.owner else _world_quat(start_tw.rotation)
	start_pos = start_tw.position + linalg.quaternion128_mul_vector3(start_q, rope.start_offset)
	if bid, has_b := any_body_of(start_h); has_b && is_body_valid(bid) {
		start_bid = bid
	}

	// End endpoint: uses `end_body` if assigned (via handle or serialized local_id), else hangs downward along -Y
	// by `max(rope.length, 2.0)` when `end_offset == {}` instead of jutting sideways at {3,0,0}!
	if eh, has_e := _resolve_ref_transform(w, rope.owner, &rope.end_body); has_e {
		end_h = eh
		end_tw := engine.transform_world(end_h)
		end_q := _world_quat(end_tw.rotation)
		end_pos = end_tw.position + linalg.quaternion128_mul_vector3(end_q, rope.end_offset)
		if bid, has_b := any_body_of(end_h); has_b && is_body_valid(bid) {
			end_bid = bid
		}
	} else {
		eff_off := rope.end_offset
		if eff_off == {} {
			drop_len := rope.length if rope.length > 1e-4 else f32(2.0)
			end_pos = start_pos - [3]f32{0, max(drop_len, f32(0.25)), 0}
		} else {
			end_pos = owner_tw.position + linalg.quaternion128_mul_vector3(owner_q, eff_off)
		}
	}

	return start_pos, end_pos, start_bid, end_bid, start_h, end_h, true
}

// Converts an authored rope endpoint into the solver body's COM-local frame, properly
// preserving child socket transforms attached under an ancestor Rigidbody!
@(private = "file")
_rope_anchor_to_body_local :: proc(
	w:             ^engine.World,
	anchor_h:      engine.Transform_Handle,
	anchor_pos:    [3]f32,
	anchor_offset: [3]f32,
	b:             ^sdf.SDF_Body,
) -> [3]f32 {
	if b == nil do return anchor_offset
	if b.body_type == .Dynamic {
		if anchor_h != {} && b.owner != {} && anchor_h != b.owner && engine.pool_valid(&w.transforms, engine.Handle(b.owner)) {
			rb_tw := engine.transform_world(b.owner)
			rb_local := sdf.sdf_quat_inv_rotate(_world_quat(rb_tw.rotation), anchor_pos - rb_tw.position)
			return rb_local - b.com_local
		}
		return anchor_offset - b.com_local
	}
	return sdf.sdf_quat_inv_rotate(b.rot, anchor_pos - b.pos)
}

_sync_ropes :: proc(w: ^engine.World) {
	pool := physics_rope3_ds(w)
	if pool == nil || !_state.world_ready || _state.world == nil do return

	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled ||
		   !engine.pool_valid(&w.transforms, engine.Handle(rope.owner)) ||
		   !engine.transform_active_in_hierarchy(rope.owner) {
			if rope.is_bound {
				if rope.cable_id != sdf.SDF_INVALID_BODY && rope.bound_world_gen == _state.world_generation {
					sdf.sdf_remove_cable(_state.world, rope.cable_id)
				}
				rope.cable_id = sdf.SDF_INVALID_BODY
				rope.is_bound = false
				rope.bound_world_gen = 0
			}
			continue
		}

		start_pos, end_pos, start_bid, end_bid, start_h, end_h, ep_ok := _resolve_rope_endpoints(w, rope)
		if !ep_ok do continue

		eff_segs := clamp(rope.segments, i32(4), i32(256))
		auto_cap := i32(48) if (rope.enable_wrapping && rope.pin_start && rope.pin_end) else i32(32)
		sim_cap  := rope.physics_node_cap if rope.physics_node_cap > 0 else auto_cap
		sim_segs := clamp(min(eff_segs, sim_cap), i32(4), i32(128))
		if rope.is_bound {
			still_valid := rope.bound_world_gen == _state.world_generation && sdf.sdf_cable_is_valid(_state.world, rope.cable_id)
			needs_rebind := !still_valid ||
				rope.bound_segments != sim_segs ||
				rope.bound_start_body != start_bid ||
				rope.bound_end_body != end_bid
			if needs_rebind {
				if still_valid {
					sdf.sdf_remove_cable(_state.world, rope.cable_id)
				}
				rope.cable_id = sdf.SDF_INVALID_BODY
				rope.is_bound = false
				rope.bound_world_gen = 0
			}
		}

		comp, bend, damp, fric, mpm := _resolve_rope_material_params(rope)
		eff_radius := max(rope.thickness, f32(0.005))

		s_sdf := body_id_to_sdf(start_bid) if is_body_valid(start_bid) else sdf.SDF_INVALID_BODY
		e_sdf := body_id_to_sdf(end_bid)   if is_body_valid(end_bid)   else sdf.SDF_INVALID_BODY

		if !rope.is_bound {
			span := linalg.length(end_pos - start_pos)
			slack := max(rope.slack_factor, f32(1.0))
			target_len := rope.length if rope.length > 1e-4 else max(span * slack, f32(0.15))

			cid := sdf.sdf_add_cable(
				_state.world,
				start_pos,
				end_pos,
				int(sim_segs),
				target_len,
				eff_radius,
				mpm,
				s_sdf,
				e_sdf,
				rope.pin_start,
				rope.pin_end,
				comp,
				bend,
				damp,
				fric,
				max(rope.break_tension, f32(0.0)),
				rope.collide_with_world,
				rope.enable_wrapping,
				sdf.MASK_ALL,
				rope.collide_with_attached,
			)
			if cid != sdf.SDF_INVALID_BODY {
				rope.cable_id = cid
				rope.is_bound = true
				rope.bound_world_gen = _state.world_generation
				rope.bound_segments = sim_segs
				rope.bound_start_body = start_bid
				rope.bound_end_body = end_bid
				rope.bound_preset = rope.material_preset
				rope.bound_authored_length = rope.length
				rope.is_cut = false
				rope.cut_count = 0
				rope.last_uploaded_sim_ver = 0
				// Convert Transform-local anchor (including child sockets under ancestor RBs) into body-local frame.
				s_body_off := rope.start_offset
				if s_sdf != sdf.SDF_INVALID_BODY && int(s_sdf) < len(_state.world.bodies) {
					s_body_off = _rope_anchor_to_body_local(w, start_h, start_pos, rope.start_offset, &_state.world.bodies[s_sdf])
				}
				e_body_off := rope.end_offset
				if e_sdf != sdf.SDF_INVALID_BODY && int(e_sdf) < len(_state.world.bodies) {
					e_body_off = _rope_anchor_to_body_local(w, end_h, end_pos, rope.end_offset, &_state.world.bodies[e_sdf])
				}
				sdf.sdf_cable_set_body_local_offsets(_state.world, cid, s_body_off, e_body_off)
			}
		} else {
			cb := &_state.world.cables[rope.cable_id]
			if rope.bound_preset != rope.material_preset {
				rope.bound_preset = rope.material_preset
				cb.dirty_mesh = true
				cb.sim_version += 1
			}
			cb.radius = eff_radius
			cb.mass_per_meter = mpm
			cb.stretch_compliance = comp
			cb.bend_stiffness = bend
			cb.damping = damp
			cb.wrap_friction = fric
			cb.break_tension = max(rope.break_tension, f32(0.0))
			cb.collide_with_world = rope.collide_with_world
			cb.collide_with_attached = rope.collide_with_attached
			cb.enable_wrapping = rope.enable_wrapping

			sdf.sdf_cable_update_pins(_state.world, rope.cable_id, rope.pin_start, rope.pin_end, start_pos, end_pos)
			// Transform authored offsets (including child socket offsets under dynamic RBs) into solver body frame.
			s_body_off := rope.start_offset
			if s_sdf != sdf.SDF_INVALID_BODY && int(s_sdf) < len(_state.world.bodies) {
				s_body_off = _rope_anchor_to_body_local(w, start_h, start_pos, rope.start_offset, &_state.world.bodies[s_sdf])
			}
			e_body_off := rope.end_offset
			if e_sdf != sdf.SDF_INVALID_BODY && int(e_sdf) < len(_state.world.bodies) {
				e_body_off = _rope_anchor_to_body_local(w, end_h, end_pos, rope.end_offset, &_state.world.bodies[e_sdf])
			}
			sdf.sdf_cable_set_body_local_offsets(_state.world, rope.cable_id, s_body_off, e_body_off)
			if rope.length > 1e-4 && !rope.is_cut && len(cb.strands) == 1 {
				if abs(rope.bound_authored_length - rope.length) > 1e-4 {
					rope.bound_authored_length = rope.length
					sdf.sdf_cable_set_length(_state.world, rope.cable_id, rope.length)
				}
			}
		}
	}
}

_post_step_ropes :: proc(w: ^engine.World) {
	pool := physics_rope3_ds(w)
	if pool == nil || !_state.world_ready || _state.world == nil do return

	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.is_bound || rope.bound_world_gen != _state.world_generation || !sdf.sdf_cable_is_valid(_state.world, rope.cable_id) do continue
		cb := &_state.world.cables[rope.cable_id]
		rope.cut_count = cb.cut_count
		rope.is_cut = cb.cut_count > 0
		wlen := f32(0.0)
		max_t := f32(0.0)
		for &st in cb.strands {
			wlen += st.wrapped_length
			if st.last_max_tension > max_t do max_t = st.last_max_tension
		}
		rope.wrapped_length = wlen
		rope.current_tension = max_t
	}
}

// --- Public Cutting & Winch API -----------------------------------------------

rope_cut_segment :: proc(rope: ^PhysicsRope3D, strand_idx, seg_idx: int) -> bool {
	if rope == nil || !rope.cuttable || !rope.is_bound do return false
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil || rope.bound_world_gen != _state.world_generation do return false
	if sdf.sdf_cable_cut_segment(_state.world, rope.cable_id, strand_idx, seg_idx) {
		rope.cut_count = _state.world.cables[rope.cable_id].cut_count
		rope.is_cut = true
		return true
	}
	return false
}

rope_cut_at_point :: proc(w: ^engine.World, world_pt: [3]f32, radius: f32 = 0.25) -> int {
	if w == nil do return 0
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil do return 0
	pool := physics_rope3_ds(w)
	if pool == nil do return 0
	cuts := 0
	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || !rope.cuttable || !rope.is_bound || rope.bound_world_gen != _state.world_generation do continue
		if sdf.sdf_cable_cut_at_point(_state.world, rope.cable_id, world_pt, radius) {
			rope.cut_count = _state.world.cables[rope.cable_id].cut_count
			rope.is_cut = true
			cuts += 1
		}
	}
	return cuts
}

rope_cut_by_plane :: proc(
	w:            ^engine.World,
	plane_point:  [3]f32,
	plane_normal: [3]f32,
	max_radius:   f32 = 0.0,
) -> int {
	if w == nil do return 0
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if !_state.world_ready || _state.world == nil do return 0
	pool := physics_rope3_ds(w)
	if pool == nil do return 0
	cuts := 0
	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || !rope.cuttable || !rope.is_bound || rope.bound_world_gen != _state.world_generation do continue
		n := sdf.sdf_cable_cut_by_plane(_state.world, rope.cable_id, plane_point, plane_normal, max_radius)
		if n > 0 {
			rope.cut_count = _state.world.cables[rope.cable_id].cut_count
			rope.is_cut = true
			cuts += n
		}
	}
	return cuts
}

rope_set_length :: proc(rope: ^PhysicsRope3D, new_length: f32) {
	if rope == nil do return
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	rope.length = max(new_length, f32(0.05))
	if rope.is_bound && rope.bound_world_gen == _state.world_generation && _state.world_ready && _state.world != nil {
		sdf.sdf_cable_set_length(_state.world, rope.cable_id, rope.length)
	}
}

rope_reset :: proc(rope: ^PhysicsRope3D) {
	if rope == nil do return
	wlock := physics_write_lock()
	defer physics_write_unlock(wlock)
	if rope.is_bound && rope.bound_world_gen == _state.world_generation && rope.cable_id != sdf.SDF_INVALID_BODY && _state.world_ready && _state.world != nil {
		sdf.sdf_remove_cable(_state.world, rope.cable_id)
	}
	rope.cable_id = sdf.SDF_INVALID_BODY
	rope.is_bound = false
	rope.is_cut = false
	rope.cut_count = 0
	rope.wrapped_length = 0
	rope.current_tension = 0
	rope.last_visual_hash = 0
}

// --- Procedural PBR Rope Tube, Chain Links & Camera-Facing Ribbon Builder -----

@(private = "file")
_rgba_from_tint :: #force_inline proc(tint: [4]f32) -> [4]u8 {
	t := tint
	if t.a <= 0.0 && t.r == 0.0 && t.g == 0.0 && t.b == 0.0 {
		t = {0.76, 0.64, 0.46, 1.0}
	}
	return {
		u8(clamp(t.r, f32(0.0), f32(1.0)) * 255.0 + 0.5),
		u8(clamp(t.g, f32(0.0), f32(1.0)) * 255.0 + 0.5),
		u8(clamp(t.b, f32(0.0), f32(1.0)) * 255.0 + 0.5),
		u8(clamp(t.a, f32(0.0), f32(1.0)) * 255.0 + 0.5),
	}
}

@(private = "file")
_ortho_frame_for_dir :: #force_inline proc(t: [3]f32) -> (u, v: [3]f32) {
	ref := [3]f32{0, 1, 0}
	if abs(linalg.dot(t, ref)) > 0.92 {
		ref = {1, 0, 0}
	}
	u = linalg.normalize0(linalg.cross(ref, t))
	if linalg.length2(u) < 1e-6 do u = {0, 0, 1}
	v = linalg.normalize0(linalg.cross(t, u))
	return
}

@(private = "file")
_emit_rope_tube_strand :: proc(
	pts:       [][3]f32,
	radius:    f32,
	sides:     int,
	uv_tile:   f32,
	col:       [4]u8,
	out_verts: ^[dynamic]gfx.Vertex,
	out_inds:  ^[dynamic]u32,
) {
	n := len(pts)
	if n < 2 do return

	r := max(radius, f32(0.004))
	s := clamp(sides, 4, 16)
	base_v := u32(len(out_verts^))

	prev_t := linalg.normalize0(pts[1] - pts[0])
	if linalg.length2(prev_t) < 1e-8 do prev_t = {0, -1, 0}
	u_vec, v_vec := _ortho_frame_for_dir(prev_t)

	cum_len := f32(0.0)
	inv_s := 1.0 / f32(s)

	for i in 0 ..< n {
		t: [3]f32
		if i == 0 {
			t = linalg.normalize0(pts[1] - pts[0])
		} else if i == n - 1 {
			t = linalg.normalize0(pts[n - 1] - pts[n - 2])
		} else {
			t = linalg.normalize0(pts[i + 1] - pts[i - 1])
		}
		if linalg.length2(t) < 1e-8 do t = prev_t
		if i > 0 {
			cum_len += linalg.length(pts[i] - pts[i - 1])
			// Parallel transport Bishop frame (twist-free even through sharp 90-deg wraps)
			u_proj := u_vec - t * linalg.dot(u_vec, t)
			if linalg.length2(u_proj) > 1e-6 {
				u_vec = linalg.normalize(u_proj)
				v_vec = linalg.normalize0(linalg.cross(t, u_vec))
			} else {
				u_vec, v_vec = _ortho_frame_for_dir(t)
			}
			prev_t = t
		}

		v_coord := cum_len * uv_tile
		for si in 0 ..= s {
			ang := f32(si) * inv_s * f32(2.0 * math.PI)
			ca := math.cos(ang)
			sa := math.sin(ang)
			norm := u_vec * ca + v_vec * sa
			pos := pts[i] + norm * r
			append(out_verts, gfx.Vertex{
				position = pos,
				normal   = norm,
				uv       = {f32(si) * inv_s, v_coord},
				color    = col,
			})
		}
	}

	ring_stride := u32(s + 1)
	for i in 0 ..< n - 1 {
		r0 := base_v + u32(i) * ring_stride
		r1 := r0 + ring_stride
		for si in 0 ..< s {
			i0 := r0 + u32(si)
			i1 := i0 + 1
			i2 := r1 + u32(si)
			i3 := i2 + 1
			append(out_inds, i0, i1, i2)
			append(out_inds, i1, i3, i2)
		}
	}

	// Start & end caps (CCW outward winding)
	t_start := linalg.normalize0(pts[1] - pts[0])
	if linalg.length2(t_start) < 1e-8 do t_start = {0, 1, 0}
	t_end := linalg.normalize0(pts[n - 1] - pts[n - 2])
	if linalg.length2(t_end) < 1e-8 do t_end = {0, -1, 0}

	u0, v0 := _ortho_frame_for_dir(t_start)
	start_ctr_idx := u32(len(out_verts^))
	append(out_verts, gfx.Vertex{position = pts[0], normal = -t_start, uv = {0.5, 0.5}, color = col})
	start_ring_idx := u32(len(out_verts^))
	for si in 0 ..= s {
		ang := f32(si) * inv_s * f32(2.0 * math.PI)
		p := pts[0] + (u0 * math.cos(ang) + v0 * math.sin(ang)) * r
		append(out_verts, gfx.Vertex{position = p, normal = -t_start, uv = {f32(si) * inv_s, 0.0}, color = col})
	}
	for si in 0 ..< s {
		append(out_inds, start_ctr_idx, start_ring_idx + u32(si + 1), start_ring_idx + u32(si))
	}

	u1, v1 := _ortho_frame_for_dir(t_end)
	end_ctr_idx := u32(len(out_verts^))
	append(out_verts, gfx.Vertex{position = pts[n - 1], normal = t_end, uv = {0.5, 0.5}, color = col})
	end_ring_idx := u32(len(out_verts^))
	for si in 0 ..= s {
		ang := f32(si) * inv_s * f32(2.0 * math.PI)
		p := pts[n - 1] + (u1 * math.cos(ang) + v1 * math.sin(ang)) * r
		append(out_verts, gfx.Vertex{position = p, normal = t_end, uv = {f32(si) * inv_s, 1.0}, color = col})
	}
	for si in 0 ..< s {
		append(out_inds, end_ctr_idx, end_ring_idx + u32(si), end_ring_idx + u32(si + 1))
	}
}

@(private = "file")
_emit_rope_ribbon_strand :: proc(
	pts:       [][3]f32,
	radius:    f32,
	uv_tile:   f32,
	col:       [4]u8,
	cam_pos:   [3]f32,
	out_verts: ^[dynamic]gfx.Vertex,
	out_inds:  ^[dynamic]u32,
) {
	n := len(pts)
	if n < 2 do return

	r := max(radius, f32(0.004))
	base_v := u32(len(out_verts^))
	cum_len := f32(0.0)
	prev_t := linalg.normalize0(pts[1] - pts[0])
	if linalg.length2(prev_t) < 1e-8 do prev_t = {0, -1, 0}

	for i in 0 ..< n {
		t: [3]f32
		if i == 0 {
			t = linalg.normalize0(pts[1] - pts[0])
		} else if i == n - 1 {
			t = linalg.normalize0(pts[n - 1] - pts[n - 2])
		} else {
			t = linalg.normalize0(pts[i + 1] - pts[i - 1])
		}
		if linalg.length2(t) < 1e-8 do t = prev_t
		prev_t = t

		if i > 0 {
			cum_len += linalg.length(pts[i] - pts[i - 1])
		}

		to_cam := linalg.normalize0(cam_pos - pts[i])
		if linalg.length2(to_cam) < 1e-6 do to_cam = {0, 0, 1}
		side := linalg.normalize0(linalg.cross(t, to_cam))
		if linalg.length2(side) < 1e-6 {
			side, _ = _ortho_frame_for_dir(t)
		}
		nrm := linalg.normalize0(linalg.cross(side, t))
		if linalg.length2(nrm) < 1e-6 do nrm = to_cam

		v_coord := cum_len * uv_tile
		append(out_verts, gfx.Vertex{position = pts[i] - side * r, normal = nrm, uv = {0, v_coord}, color = col})
		append(out_verts, gfx.Vertex{position = pts[i] + side * r, normal = nrm, uv = {1, v_coord}, color = col})
	}

	for i in 0 ..< n - 1 {
		r0 := base_v + u32(i) * 2
		r1 := r0 + 2
		// Emit double-sided quad triangles so shadow casters & steep angles never disappear
		append(out_inds, r0, r0 + 1, r1 + 1)
		append(out_inds, r0, r1 + 1, r1)
		append(out_inds, r0, r1 + 1, r0 + 1)
		append(out_inds, r0, r1, r1 + 1)
	}
}

@(private = "file")
_emit_single_chain_link :: proc(
	center:        [3]f32,
	tangent:       [3]f32,
	u_axis:        [3]f32,
	v_axis:        [3]f32,
	major_r:       f32,
	minor_r:       f32,
	half_ext:      f32,
	loop_stations: int,
	tube_sides:    int,
	col:           [4]u8,
	out_verts:     ^[dynamic]gfx.Vertex,
	out_inds:      ^[dynamic]u32,
) {
	base_v := u32(len(out_verts^))

	for li in 0 ..= loop_stations {
		phi := f32(li) / f32(loop_stations) * f32(2.0 * math.PI)
		cp := math.cos(phi)
		sp := math.sin(phi)
		elong := half_ext if cp >= 0.0 else -half_ext

		// Centerline point of link cross-section in local (tangent, u_axis, v_axis) frame
		loop_pt := center + tangent * (cp * major_r + elong) + u_axis * (sp * minor_r)
		// Outward loop normal (weighted smoothly around stadium ends)
		rad_dir := linalg.normalize0(tangent * cp + u_axis * sp)
		if linalg.length2(rad_dir) < 1e-6 do rad_dir = u_axis

		tube_r := minor_r * 0.42
		for ti in 0 ..= tube_sides {
			theta := f32(ti) / f32(tube_sides) * f32(2.0 * math.PI)
			nrm := linalg.normalize0(rad_dir * math.cos(theta) + v_axis * math.sin(theta))
			pos := loop_pt + nrm * tube_r
			append(out_verts, gfx.Vertex{
				position = pos,
				normal   = nrm,
				uv       = {f32(li) / f32(loop_stations), f32(ti) / f32(tube_sides)},
				color    = col,
			})
		}
	}

	stride := u32(tube_sides + 1)
	for li in 0 ..< loop_stations {
		r0 := base_v + u32(li) * stride
		r1 := r0 + stride
		for ti in 0 ..< tube_sides {
			i0 := r0 + u32(ti)
			i1 := i0 + 1
			i2 := r1 + u32(ti)
			i3 := i2 + 1
			append(out_inds, i0, i2, i1)
			append(out_inds, i1, i2, i3)
		}
	}
}

@(private = "file")
_emit_chain_links_strand :: proc(
	pts:               [][3]f32,
	radius:            f32,
	link_length_ratio: f32,
	cam_pos:           [3]f32,
	col:               [4]u8,
	out_verts:         ^[dynamic]gfx.Vertex,
	out_inds:          ^[dynamic]u32,
) {
	n := len(pts)
	if n < 2 do return

	r := max(radius, f32(0.005))
	ratio := max(link_length_ratio, f32(1.8))
	link_pitch := max(r * ratio, f32(0.02))
	major_r := link_pitch * 0.45
	minor_r := r * 0.85
	half_ext := link_pitch * 0.22

	// Choose chain link tessellation LOD from camera distance and approximate link count
	total_len := f32(0.0)
	for i in 0 ..< n - 1 {
		total_len += linalg.length(pts[i + 1] - pts[i])
	}
	mid_pt := pts[n / 2]
	cam_dist := linalg.length(cam_pos - mid_pt)
	est_links := int(total_len / link_pitch)
	loop_stations, tube_sides := 8, 4
	if cam_dist > 24.0 || est_links > 180 {
		loop_stations, tube_sides = 4, 3
	} else if cam_dist > 10.0 || est_links > 64 {
		loop_stations, tube_sides = 6, 3
	}

	// Sample evenly along the strand polyline at `link_pitch` intervals
	prev_t := linalg.normalize0(pts[1] - pts[0])
	if linalg.length2(prev_t) < 1e-8 do prev_t = {0, -1, 0}
	u_vec, v_vec := _ortho_frame_for_dir(prev_t)

	next_sample := link_pitch * 0.5
	accum := f32(0.0)
	link_idx := 0

	for i in 0 ..< n - 1 {
		a := pts[i]
		b := pts[i + 1]
		seg_v := b - a
		seg_l := linalg.length(seg_v)
		if seg_l < 1e-6 do continue
		t := seg_v / seg_l

		u_proj := u_vec - t * linalg.dot(u_vec, t)
		if linalg.length2(u_proj) > 1e-6 {
			u_vec = linalg.normalize(u_proj)
			v_vec = linalg.normalize0(linalg.cross(t, u_vec))
		} else {
			u_vec, v_vec = _ortho_frame_for_dir(t)
		}

		for accum + seg_l >= next_sample && link_idx < 512 {
			frac := clamp((next_sample - accum) / seg_l, f32(0.0), f32(1.0))
			ctr := linalg.lerp(a, b, frac)
			lu := u_vec if (link_idx & 1) == 0 else v_vec
			lv := v_vec if (link_idx & 1) == 0 else -u_vec
			_emit_single_chain_link(ctr, t, lu, lv, major_r, minor_r, half_ext, loop_stations, tube_sides, col, out_verts, out_inds)
			link_idx += 1
			next_sample += link_pitch
		}
		accum += seg_l
	}

	if link_idx == 0 {
		ctr := (pts[0] + pts[n - 1]) * 0.5
		t := linalg.normalize0(pts[n - 1] - pts[0])
		if linalg.length2(t) < 1e-6 do t = {0, -1, 0}
		u0, v0 := _ortho_frame_for_dir(t)
		_emit_single_chain_link(ctr, t, u0, v0, major_r, minor_r, half_ext, loop_stations, tube_sides, col, out_verts, out_inds)
	}
}

@(private = "file")
_upsample_catmull_rom :: proc(pts: [][3]f32, target_segs: int, alloc := context.temp_allocator) -> [][3]f32 {
	n := len(pts)
	if n < 3 || target_segs <= n - 1 do return pts
	out := make([dynamic][3]f32, 0, target_segs + 1, alloc)
	append(&out, pts[0])
	spans := n - 1
	for s in 1 ..= target_segs {
		u := f32(s) / f32(target_segs) * f32(spans)
		i := clamp(int(u), 0, spans - 1)
		t := u - f32(i)
		p0 := pts[max(i - 1, 0)]
		p1 := pts[i]
		p2 := pts[i + 1]
		p3 := pts[min(i + 2, n - 1)]
		t2 := t * t
		t3 := t2 * t
		q := 0.5 * ((2.0 * p1) + (-p0 + p2) * t + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)
		append(&out, q)
	}
	return out[:]
}

build_rope_mesh_geometry :: proc(
	strands:           [][][3]f32,
	style:             Rope_Visual_Style,
	radius:            f32,
	radial_sides:      int,
	link_length_ratio: f32,
	uv_tile:           f32,
	tint:              [4]f32,
	out_verts:         ^[dynamic]gfx.Vertex,
	out_inds:          ^[dynamic]u32,
	cam_pos:           [3]f32 = {0, 0, 10},
) {
	clear(out_verts)
	clear(out_inds)
	if style == .Hidden || len(strands) == 0 do return

	col := _rgba_from_tint(tint)
	eff_uv := max(uv_tile, f32(0.05))
	for pts in strands {
		if len(pts) < 2 do continue
		switch style {
		case .Rope_Tube:
			_emit_rope_tube_strand(pts, radius, radial_sides, eff_uv, col, out_verts, out_inds)
		case .Chain_Links:
			_emit_chain_links_strand(pts, radius, link_length_ratio, cam_pos, col, out_verts, out_inds)
		case .Ribbon:
			_emit_rope_ribbon_strand(pts, radius, eff_uv, col, cam_pos, out_verts, out_inds)
		case .Hidden:
		}
	}
}

// --- Render Collector (Live Play Mode + Edit Mode Catenary Preview) ----------

@(phase={key=engine.Phase.ImportersInit, order=5})
physics_rope_render_init :: proc() {
	@(static) registered := false
	if registered do return
	registered = true
	engine.render_register_collector(_collect_physics_ropes)
}

@(private = "file")
_hash_rope_preview :: proc(rope: ^PhysicsRope3D, start_pos, end_pos: [3]f32, sag: f32, cam_pos: [3]f32) -> u64 {
	q :: #force_inline proc(v: f32) -> u64 { return u64(i64(math.round(v * 1000.0))) }
	h := u64(0x9e3779b97f4a7c15)
	h ~= q(start_pos.x) * 73856093 ~ q(start_pos.y) * 19349663 ~ q(start_pos.z) * 83492791
	h ~= q(end_pos.x) * 41 ~ q(end_pos.y) * 43 ~ q(end_pos.z) * 47
	h ~= q(sag) * 101 ~ q(rope.thickness) * 103 ~ q(rope.uv_tile_per_meter) * 107 ~ q(rope.link_length_ratio) * 109
	h ~= u64(rope.visual_style) * 257 ~ u64(rope.radial_sides) * 263 ~ u64(rope.segments) * 269
	h ~= q(rope.tint.r) * 307 ~ q(rope.tint.g) * 311 ~ q(rope.tint.b) * 313 ~ q(rope.tint.a) * 317
	if rope.pin_end do h ~= 0x55AA55AA
	if rope.visual_style == .Ribbon {
		h ~= u64(i64(math.round(cam_pos.x * 20.0))) * 401 ~ u64(i64(math.round(cam_pos.y * 20.0))) * 409 ~ u64(i64(math.round(cam_pos.z * 20.0))) * 419
	}
	return h
}

@(private = "file")
_hash_rope_visual_style :: proc(rope: ^PhysicsRope3D, cam_pos: [3]f32) -> u64 {
	q :: #force_inline proc(v: f32) -> u64 { return u64(i64(math.round(v * 1000.0))) }
	h := u64(0x517cc1b727220a95)
	h ~= u64(rope.visual_style) * 257 ~ u64(rope.radial_sides) * 263
	h ~= q(rope.thickness) * 103 ~ q(rope.uv_tile_per_meter) * 107 ~ q(rope.link_length_ratio) * 109
	h ~= q(rope.tint.r) * 307 ~ q(rope.tint.g) * 311 ~ q(rope.tint.b) * 313 ~ q(rope.tint.a) * 317
	if rope.visual_style == .Ribbon {
		h ~= u64(i64(math.round(cam_pos.x * 20.0))) * 401 ~ u64(i64(math.round(cam_pos.y * 20.0))) * 409 ~ u64(i64(math.round(cam_pos.z * 20.0))) * 419
	}
	return h
}

@(private = "file")
_collect_physics_ropes :: proc(view: engine.Render_View, out: ^[dynamic]engine.Render_Command) {
	w := engine.ctx_world()
	if w == nil do return
	pool := physics_rope3_ds(w)
	if pool == nil do return

	temp_verts := make([dynamic]gfx.Vertex, 0, 256, context.temp_allocator)
	temp_inds := make([dynamic]u32, 0, 1024, context.temp_allocator)

	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || rope.visual_style == .Hidden do continue
		owner_h := engine.Transform_Handle(rope.owner)
		t := engine.pool_get(&w.transforms, engine.Handle(owner_h))
		if t == nil || !engine.transform_active_in_hierarchy(rope.owner) do continue
		if t.render_layer & view.layer_mask == 0 do continue

		if engine.asset_guid_is_empty(rope.mesh_guid) {
			rope.mesh_guid = _make_rope_mesh_guid(rope.owner)
		}
		if engine.asset_guid_is_empty(rope.mesh_guid) do continue

		needs_upload := !rope.mesh_uploaded || !engine.mesh_is_cached(rope.mesh_guid)

		// Snapshot live cable strands under shared lock so physics writes cannot race render reads,
		// and release the lock before procedural GPU mesh upload.
		live_ok := false
		need_build := false
		snap_sim_ver := u64(0)
		strands_pts: [][][3]f32
		vis_h := _hash_rope_visual_style(rope, view.cam_pos)
		eff_vis_segs := int(clamp(rope.segments, i32(4), i32(256)))
		{
			need_rlock := !physics_is_write_locked_on_current_thread()
			if need_rlock do sync.rw_mutex_shared_lock(&_state.query_rw_mu)
			defer if need_rlock do sync.rw_mutex_shared_unlock(&_state.query_rw_mu)

			live_ok = rope.is_bound && rope.bound_world_gen == _state.world_generation &&
				_state.world_ready && _state.world != nil && sdf.sdf_cable_is_valid(_state.world, rope.cable_id)
			if live_ok {
				cb := &_state.world.cables[rope.cable_id]
				snap_sim_ver = cb.sim_version
				if cb.sim_version != rope.last_uploaded_sim_ver || vis_h != rope.last_visual_hash || needs_upload {
					need_build = true
					strands_pts = make([][][3]f32, len(cb.strands), context.temp_allocator)
					for &st, si in cb.strands {
						pts := make([][3]f32, len(st.nodes), context.temp_allocator)
						for &nd, ni in st.nodes {
							pts[ni] = nd.pos
						}
						if len(pts) >= 3 && eff_vis_segs > len(pts) - 1 {
							pts = _upsample_catmull_rom(pts, eff_vis_segs, context.temp_allocator)
						}
						strands_pts[si] = pts
					}
				}
			}
		}
		if live_ok {
			if need_build {
				build_rope_mesh_geometry(
					strands_pts,
					rope.visual_style,
					max(rope.thickness, f32(0.005)),
					int(rope.radial_sides),
					rope.link_length_ratio,
					rope.uv_tile_per_meter,
					rope.tint,
					&temp_verts,
					&temp_inds,
					view.cam_pos,
				)
				if len(temp_verts) > 0 && len(temp_inds) > 0 {
					engine.mesh_upsert_procedural(rope.mesh_guid, temp_verts[:], temp_inds[:], nil, keep_cpu_buffers = false)
					rope.mesh_uploaded = true
					rope.last_visual_hash = vis_h
					rope.last_uploaded_sim_ver = snap_sim_ver
				}
			}
		} else {
			start_pos, end_pos, _, _, _, _, ep_ok := _resolve_rope_endpoints(w, rope)
			if !ep_ok do continue

			segs := clamp(int(rope.segments), 4, 256)
			span := linalg.length(end_pos - start_pos)
			eff_len := rope.length if rope.length > 1e-4 else span * max(rope.slack_factor, f32(1.0))
			if !rope.pin_end {
				end_pos = start_pos - {0, max(eff_len, f32(0.25)), 0}
			}
			sag := f32(0.0)
			if rope.pin_end && eff_len > span + 1e-3 {
				sag = min(math.sqrt(max(eff_len * eff_len - span * span, 0.0)) * 0.4, eff_len * 0.45)
			}

			prev_h := _hash_rope_preview(rope, start_pos, end_pos, sag, view.cam_pos)
			if prev_h != rope.last_visual_hash || needs_upload {
				pts := make([][3]f32, segs + 1, context.temp_allocator)
				for i in 0 ..= segs {
					f := f32(i) / f32(segs)
					p := linalg.lerp(start_pos, end_pos, f)
					if sag > 0.0 {
						p.y -= sag * 4.0 * f * (1.0 - f)
					}
					pts[i] = p
				}
				strands_pts := [?][][3]f32{pts}
				build_rope_mesh_geometry(
					strands_pts[:],
					rope.visual_style,
					max(rope.thickness, f32(0.005)),
					int(rope.radial_sides),
					rope.link_length_ratio,
					rope.uv_tile_per_meter,
					rope.tint,
					&temp_verts,
					&temp_inds,
					view.cam_pos,
				)
				if len(temp_verts) > 0 && len(temp_inds) > 0 {
					engine.mesh_upsert_procedural(rope.mesh_guid, temp_verts[:], temp_inds[:], nil, keep_cpu_buffers = false)
					rope.mesh_uploaded = true
					rope.last_visual_hash = prev_h
				}
			}
		}

		if !rope.mesh_uploaded || !engine.mesh_is_cached(rope.mesh_guid) do continue

		ident := linalg.MATRIX4F32_IDENTITY
		if view.has_frustum {
			if bmin, bmax, has_b := engine.mesh_cached_bounds(rope.mesh_guid, 0); has_b {
				if !engine.render_view_frustum_test_aabb(view, bmin, bmax, ident) do continue
			}
		}

		mats: []engine.Asset_GUID
		if !engine.asset_guid_is_empty(rope.material) {
			ms := make([]engine.Asset_GUID, 1, context.temp_allocator)
			ms[0] = rope.material
			mats = ms
		}

		append(out, engine.Render_Command{
			owner   = owner_h,
			variant = engine.Draw_Mesh{
				mesh      = rope.mesh_guid,
				part      = 0,
				model     = ident,
				materials = mats,
				no_shadow = !rope.cast_shadows,
			},
		})
	}
}

// --- Scene Picking, World Bounds & Strand Sampling Helpers --------------------

// Samples a rope's current world-space polylines (live simulated strands when
// bound to a valid SDF_Cable, or the Edit Mode catenary preview polyline).
rope_sample_world_strands :: proc(
	w:         ^engine.World,
	rope:      ^PhysicsRope3D,
	allocator := context.temp_allocator,
) -> [][][3]f32 {
	if w == nil || rope == nil do return nil

	{
		rlock := physics_read_lock()
		defer physics_read_unlock(rlock)
		live_ok := rope.is_bound && rope.bound_world_gen == _state.world_generation && _state.world_ready && _state.world != nil && sdf.sdf_cable_is_valid(_state.world, rope.cable_id)
		if live_ok {
			cb := &_state.world.cables[rope.cable_id]
			if len(cb.strands) == 0 do return nil
			out := make([][][3]f32, len(cb.strands), allocator)
			for &st, si in cb.strands {
				pts := make([][3]f32, len(st.nodes), allocator)
				for &nd, ni in st.nodes {
					pts[ni] = nd.pos
				}
				out[si] = pts
			}
			return out
		}
	}

	start_pos, end_pos, _, _, _, _, ep_ok := _resolve_rope_endpoints(w, rope)
	if !ep_ok do return nil

	segs := clamp(int(rope.segments), 4, 96)
	span := linalg.length(end_pos - start_pos)
	eff_len := rope.length if rope.length > 1e-4 else span * max(rope.slack_factor, f32(1.0))
	if !rope.pin_end {
		end_pos = start_pos - {0, max(eff_len, f32(0.25)), 0}
	}
	sag := f32(0.0)
	if rope.pin_end && eff_len > span + 1e-3 {
		sag = min(math.sqrt(max(eff_len * eff_len - span * span, 0.0)) * 0.4, eff_len * 0.45)
	}

	pts := make([][3]f32, segs + 1, allocator)
	for i in 0 ..= segs {
		f := f32(i) / f32(segs)
		p := linalg.lerp(start_pos, end_pos, f)
		if sag > 0.0 {
			p.y -= sag * 4.0 * f * (1.0 - f)
		}
		pts[i] = p
	}
	out := make([][][3]f32, 1, allocator)
	out[0] = pts
	return out
}

// World-space AABB enclosing all points of `rope` (live or Edit preview), padded by thickness.
rope_world_bounds :: proc(w: ^engine.World, rope: ^PhysicsRope3D) -> (lo, hi: [3]f32, ok: bool) {
	strands := rope_sample_world_strands(w, rope, context.temp_allocator)
	if len(strands) == 0 do return {}, {}, false

	has_pt := false
	for pts in strands {
		for p in pts {
			if !has_pt {
				lo, hi = p, p
				has_pt = true
			} else {
				lo = linalg.min(lo, p)
				hi = linalg.max(hi, p)
			}
		}
	}
	if !has_pt do return {}, {}, false

	pad := max(rope.thickness, f32(0.02))
	lo -= [3]f32{pad, pad, pad}
	hi += [3]f32{pad, pad, pad}
	return lo, hi, true
}

// Exact closest-point distance between ray `O + t*D` (t >= 0) and line segment `a..b` (u in [0, 1]).
rope_raycast_segment_distance :: proc(ray: engine.Ray, a, b: [3]f32) -> (
	ray_t:       f32,
	seg_u:       f32,
	dist:        f32,
	closest_ray: [3]f32,
	closest_seg: [3]f32,
) {
	d_vec := ray.direction
	e_vec := b - a
	w0 := ray.origin - a

	a_dot := linalg.dot(d_vec, d_vec)
	if a_dot < 1e-12 {
		c_dot := linalg.dot(e_vec, e_vec)
		seg_u = clamp(linalg.dot(e_vec, w0) / c_dot, f32(0.0), f32(1.0)) if c_dot > 1e-10 else 0.0
		closest_ray = ray.origin
		closest_seg = a + e_vec * seg_u
		dist = linalg.length(closest_ray - closest_seg)
		return 0.0, seg_u, dist, closest_ray, closest_seg
	}

	b_dot := linalg.dot(d_vec, e_vec)
	c_dot := linalg.dot(e_vec, e_vec)
	d_dot := linalg.dot(d_vec, w0)
	e_dot := linalg.dot(e_vec, w0)
	denom := a_dot * c_dot - b_dot * b_dot

	if c_dot < 1e-10 {
		seg_u = 0.0
		ray_t = max(-d_dot / a_dot, f32(0.0))
	} else if denom < 1e-10 {
		// Near-parallel ray and segment: test both endpoints and pick the closer one.
		t0 := max(-d_dot / a_dot, f32(0.0))
		t1 := max((b_dot - d_dot) / a_dot, f32(0.0))
		p0 := ray.origin + d_vec * t0
		p1 := ray.origin + d_vec * t1
		if linalg.length2(p0 - a) <= linalg.length2(p1 - b) {
			ray_t = t0
			seg_u = 0.0
		} else {
			ray_t = t1
			seg_u = 1.0
		}
	} else {
		t_raw := (b_dot * e_dot - c_dot * d_dot) / denom
		u_raw := (a_dot * e_dot - b_dot * d_dot) / denom
		if u_raw < 0.0 {
			seg_u = 0.0
			ray_t = max(-d_dot / a_dot, f32(0.0))
		} else if u_raw > 1.0 {
			seg_u = 1.0
			ray_t = max((b_dot - d_dot) / a_dot, f32(0.0))
		} else {
			seg_u = u_raw
			if t_raw < 0.0 {
				ray_t = 0.0
				seg_u = clamp(e_dot / c_dot, f32(0.0), f32(1.0))
			} else {
				ray_t = t_raw
			}
		}
	}

	closest_ray = ray.origin + d_vec * ray_t
	closest_seg = a + e_vec * seg_u
	dist = linalg.length(closest_ray - closest_seg)
	return
}

// Raycasts against all visible, active PhysicsRope3D components in `w` (both live simulated strands and Edit previews).
rope_raycast_world :: proc(
	w:            ^engine.World,
	ray:          engine.Ray,
	min_radius:   f32  = 0.04,
	radius_scale: f32  = 1.4,
	skip_locked:  bool = false,
) -> (
	hit_rope:   ^PhysicsRope3D,
	hit_t:      f32,
	hit_pos:    [3]f32,
	strand_idx: int,
	seg_idx:    int,
	ok:         bool,
) {
	if w == nil do return nil, 0, {}, 0, 0, false
	pool := physics_rope3_ds(w)
	if pool == nil do return nil, 0, {}, 0, 0, false

	best_t := max(f32)
	it := engine.pool_iterator(pool)
	for rope, _ in engine.pool_next(&it) {
		if !rope.enabled || rope.visual_style == .Hidden do continue
		owner_h := engine.Transform_Handle(rope.owner)
		if owner_h == {} || !engine.pool_valid(&w.transforms, engine.Handle(owner_h)) do continue
		if !engine.transform_active_in_hierarchy(owner_h) do continue
		if skip_locked && engine.node_is_locked_in_hierarchy(owner_h) do continue

		strands := rope_sample_world_strands(w, rope, context.temp_allocator)
		if len(strands) == 0 do continue

		hit_r := max(rope.thickness * radius_scale, min_radius)

		has_pt := false
		lo, hi: [3]f32
		for pts in strands {
			for p in pts {
				if !has_pt {
					lo, hi = p, p
					has_pt = true
				} else {
					lo = linalg.min(lo, p)
					hi = linalg.max(hi, p)
				}
			}
		}
		if !has_pt do continue
		lo -= [3]f32{hit_r, hit_r, hit_r}
		hi += [3]f32{hit_r, hit_r, hit_r}
		if _, aabb_ok := engine.ray_hit_aabb(ray, lo, hi); !aabb_ok do continue

		surf_pad := max(rope.thickness, f32(0.01))
		for pts, si in strands {
			for i in 0 ..< len(pts) - 1 {
				ray_t, _, dist, _, closest_seg := rope_raycast_segment_distance(ray, pts[i], pts[i + 1])
				if ray_t <= 0.001 || dist > hit_r do continue
				cand_t := max(ray_t - surf_pad, f32(0.001))
				if cand_t < best_t {
					best_t = cand_t
					hit_rope = rope
					hit_pos = closest_seg
					strand_idx = si
					seg_idx = i
					ok = true
				}
			}
		}
	}
	hit_t = best_t if ok else 0.0
	return
}
