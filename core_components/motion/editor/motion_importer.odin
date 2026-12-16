package motion_editor

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import cgltf "vendor:cgltf"
import "haati:engine"
import "haati:engine/log"
import "haati:engine_editor/asset_pipeline"
import motion "haati:packages/motion"

@(private = "file")
_MOTION_IMPORTER_EXTS := [1]string{".motion"}

@(phase={key=ImportersInit, order=1, mode=Editor})
motion_importers_init :: proc() {
	asset_pipeline.importer_register({
		name         = "motion",
		version      = 1,
		extensions   = _MOTION_IMPORTER_EXTS[:],
		settings_tid = typeid_of(motion.Motion_Clip_Settings),
		run          = _import_motion,
	})
	engine.asset_pipeline_add_reimport_hook(motion.motion_clip_reimported)
	asset_pipeline.gltf_clip_baker = bake_gltf_motion_clip
	asset_pipeline.gltf_clip_extractor = {
		write    = _extract_gltf_motion_clip,
		decorate = _play_extracted_motion_clip,
	}
}

@(private = "file")
_cgltf_node_label :: proc(data: ^cgltf.data, nd: ^cgltf.node, fallback_prefix: string) -> string {
	if nd != nil && nd.name != nil {
		s := string(nd.name)
		if len(s) > 0 do return s
	}
	if data != nil && nd != nil {
		idx := cgltf.node_index(data, nd)
		return fmt.tprintf("%s_%d", fallback_prefix, idx)
	}
	return ""
}

@(private = "file")
_dot4 :: #force_inline proc(a, b: [4]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
}

@(private = "file")
_norm4 :: #force_inline proc(q: [4]f32) -> [4]f32 {
	l2 := _dot4(q, q)
	if l2 > 1e-12 {
		return q * (1.0 / math.sqrt(l2))
	}
	return engine.QUAT_IDENTITY
}

@(private = "file")
_apply_settings_to_builder :: proc(b: ^motion.Motion_Clip_Builder, s: motion.Motion_Clip_Settings) {
	if b == nil do return
	b.wrap = s.wrap
	if s.sample_rate > 0 && !math.is_nan(s.sample_rate) && !math.is_inf(s.sample_rate, 0) {
		b.sample_rate = s.sample_rate
	}
	if s.extract_root_motion {
		b.flags |= motion.MOTION_HEADER_FLAG_ROOT_MOTION
	} else {
		b.flags &= ~motion.MOTION_HEADER_FLAG_ROOT_MOTION
	}

	if s.trim_start <= 0 && s.trim_end <= 0 do return
	raw_dur := max(b.duration, f32(0.0))
	t_lo := clamp(s.trim_start, f32(0.0), raw_dur)
	t_hi := max(t_lo, raw_dur - max(s.trim_end, f32(0.0)))
	new_dur := t_hi - t_lo

	alloc := b.allocator if b.allocator.procedure != nil else runtime.default_allocator()
	for &tr in b.tracks {
		if len(tr.keys) == 0 do continue
		engine.fcurve_sort_keys(tr.keys[:])
		trimmed := make([dynamic]engine.F_Curve_Key, 0, len(tr.keys) + 2, alloc)

		has_start := false
		has_end := false
		for k in tr.keys {
			if k.t < t_lo - 1e-5 || k.t > t_hi + 1e-5 do continue
			kk := k
			kk.t -= t_lo
			if kk.t < 0 do kk.t = 0
			if kk.t <= 1e-5 do has_start = true
			if abs(k.t - t_hi) <= 1e-5 do has_end = true
			append(&trimmed, kk)
		}

		track_interp := tr.keys[0].interp
		make_boundary_key :: proc(t_pos, val, deriv: f32, ti: engine.F_Curve_Interp) -> engine.F_Curve_Key {
			switch ti {
			case .Hermite:
				return engine.F_Curve_Key{t = t_pos, value = val, in_dt = deriv, out_dt = deriv, interp = .Hermite, handle_mode = .Free}
			case .Bezier:
				return engine.F_Curve_Key{t = t_pos, value = val, interp = .Bezier, handle_mode = .Auto_Clamped}
			case .Constant:
				return engine.F_Curve_Key{t = t_pos, value = val, interp = .Constant, handle_mode = .Vector}
			case .Linear, .Ease:
				return engine.F_Curve_Key{t = t_pos, value = val, interp = ti, handle_mode = .Vector}
			}
			return engine.F_Curve_Key{t = t_pos, value = val, interp = .Linear, handle_mode = .Vector}
		}

		if !has_start {
			v0 := engine.fcurve_eval_slice(tr.keys[:], t_lo, tr.pre_extrap, tr.post_extrap)
			d0 := track_interp == .Hermite ? engine.fcurve_eval_derivative_slice(tr.keys[:], t_lo, tr.pre_extrap, tr.post_extrap) : 0
			inject_at(&trimmed, 0, make_boundary_key(0, v0, d0, track_interp))
		}
		if new_dur > 1e-5 && !has_end {
			v1 := engine.fcurve_eval_slice(tr.keys[:], t_hi, tr.pre_extrap, tr.post_extrap)
			d1 := track_interp == .Hermite ? engine.fcurve_eval_derivative_slice(tr.keys[:], t_hi, tr.pre_extrap, tr.post_extrap) : 0
			append(&trimmed, make_boundary_key(new_dur, v1, d1, track_interp))
		}
		if track_interp == .Bezier {
			engine.fcurve_recompute_handles(trimmed[:])
		}

		delete(tr.keys)
		tr.keys = trimmed
	}

	write_idx := 0
	for ev in b.events {
		if ev.time < t_lo - 1e-5 || ev.time > t_hi + 1e-5 {
			delete(ev.name, alloc)
			continue
		}
		kept := ev
		kept.time = clamp(ev.time - t_lo, f32(0.0), new_dur)
		b.events[write_idx] = kept
		write_idx += 1
	}
	resize(&b.events, write_idx)
	b.duration = new_dur
}

@(private = "file")
_Node_Parent_Fold :: struct {
	has_fold:                 bool,
	has_nonuniform_or_neg_sc: bool,
	mat:                      matrix[4, 4]f32,
	pos:                      [3]f32,
	rot:                      quaternion128,
	scl:                      [3]f32,
}

@(private = "file")
_decompose_fold_trs :: proc(m: matrix[4, 4]f32) -> _Node_Parent_Fold {
	pos, rot_v, scl := engine.trs_decompose(m)
	c0 := linalg.normalize0([3]f32{m[0, 0], m[1, 0], m[2, 0]})
	c1 := linalg.normalize0([3]f32{m[0, 1], m[1, 1], m[2, 1]})
	c2 := linalg.normalize0([3]f32{m[0, 2], m[1, 2], m[2, 2]})
	has_shear := abs(linalg.dot(c0, c1)) > 1e-4 || abs(linalg.dot(c1, c2)) > 1e-4 || abs(linalg.dot(c2, c0)) > 1e-4
	nonuniform_or_neg := has_shear ||
		scl.x < 0 || scl.y < 0 || scl.z < 0 ||
		abs(scl.x - scl.y) > 1e-4 || abs(scl.y - scl.z) > 1e-4 || abs(scl.x - scl.z) > 1e-4
	non_id := linalg.length(pos) > 1e-6 ||
		abs(rot_v.x) > 1e-5 || abs(rot_v.y) > 1e-5 || abs(rot_v.z) > 1e-5 ||
		abs(scl.x - 1) > 1e-5 || abs(scl.y - 1) > 1e-5 || abs(scl.z - 1) > 1e-5 ||
		has_shear
	return _Node_Parent_Fold{
		has_fold                 = non_id,
		has_nonuniform_or_neg_sc = nonuniform_or_neg,
		mat                      = m,
		pos                      = pos,
		rot                      = engine.quat_to_native(rot_v),
		scl                      = scl,
	}
}

@(private = "file")
_node_has_anim_channel :: proc(an: ^cgltf.animation, nd: ^cgltf.node, path: cgltf.animation_path_type) -> bool {
	if an == nil || nd == nil do return false
	for &ch in an.channels {
		if ch.target_node == nd && ch.target_path == path && ch.sampler != nil &&
		   ch.sampler.input != nil && ch.sampler.output != nil && ch.sampler.input.count > 0 {
			return true
		}
	}
	return false
}

@(private = "file")
_sample_cgltf_channel_at :: proc(
	an:       ^cgltf.animation,
	nd:       ^cgltf.node,
	path:     cgltf.animation_path_type,
	t:        f32,
	fallback: [4]f32,
) -> [4]f32 {
	if an == nil || nd == nil do return fallback
	comp_count := uint(4) if path == .rotation else uint(3)
	for &ch in an.channels {
		if ch.target_node != nd || ch.target_path != path do continue
		if ch.sampler == nil || ch.sampler.input == nil || ch.sampler.output == nil || ch.sampler.input.count == 0 do continue
		n := int(ch.sampler.input.count)
		is_cubic := ch.sampler.interpolation == .cubic_spline && int(ch.sampler.output.count) >= 3 * n
		read_val :: proc(acc: ^cgltf.accessor, ki: int, cubic: bool, cc: uint) -> [4]f32 {
			v: [4]f32
			idx := uint(3 * ki + 1) if cubic else uint(ki)
			_ = cgltf.accessor_read_float(acc, idx, &v[0], cc)
			return v
		}
		t0: f32
		_ = cgltf.accessor_read_float(ch.sampler.input, 0, &t0, 1)
		if n == 1 || t <= t0 {
			v := read_val(ch.sampler.output, 0, is_cubic, comp_count)
			return _norm4(v) if path == .rotation else v
		}
		tn: f32
		_ = cgltf.accessor_read_float(ch.sampler.input, uint(n - 1), &tn, 1)
		if t >= tn {
			v := read_val(ch.sampler.output, n - 1, is_cubic, comp_count)
			return _norm4(v) if path == .rotation else v
		}
		prev_t := t0
		for ki in 1 ..< n {
			cur_t: f32
			_ = cgltf.accessor_read_float(ch.sampler.input, uint(ki), &cur_t, 1)
			if t <= cur_t || ki == n - 1 {
				va := read_val(ch.sampler.output, ki - 1, is_cubic, comp_count)
				if ch.sampler.interpolation == .step || cur_t <= prev_t {
					return _norm4(va) if path == .rotation else va
				}
				vb := read_val(ch.sampler.output, ki, is_cubic, comp_count)
				a := clamp((t - prev_t) / (cur_t - prev_t), f32(0), f32(1))
				if path == .rotation {
					va = _norm4(va)
					vb = _norm4(vb)
					if _dot4(va, vb) < 0 do vb = -vb
					return _norm4(va * (1.0 - a) + vb * a)
				}
				return va * (1.0 - a) + vb * a
			}
			prev_t = cur_t
		}
	}
	return fallback
}

// Computes the non-joint ancestor transform folded into `nd` by `RIGMESH3` (`importer_mesh.odin`),
// so animated root/intermediate skin joints match `RIGMESH3` rest space even under Blender/Mixamo
// Armature scale/rotation parents.
@(private = "file")
_skin_joint_parent_fold :: proc(
	nd:          ^cgltf.node,
	joint_nodes: map[^cgltf.node]bool,
) -> _Node_Parent_Fold {
	if nd == nil || nd.parent == nil || !(nd in joint_nodes) do return {}
	if nd.parent in joint_nodes do return {}

	// Walk ancestors above nd.parent to find closest skin joint (if any).
	skin_parent: ^cgltf.node = nil
	curr := nd.parent.parent
	for curr != nil {
		if curr in joint_nodes {
			skin_parent = curr
			break
		}
		curr = curr.parent
	}

	pw_flat: [16]f32
	cgltf.node_transform_world(nd.parent, &pw_flat[0])
	pw := transmute(matrix[4, 4]f32)pw_flat
	if abs(linalg.determinant(pw)) <= 1e-12 do return {}
	if skin_parent != nil {
		sp_flat: [16]f32
		cgltf.node_transform_world(skin_parent, &sp_flat[0])
		sp := transmute(matrix[4, 4]f32)sp_flat
		if abs(linalg.determinant(sp)) <= 1e-12 do return {}
		return _decompose_fold_trs(linalg.inverse(sp) * pw)
	}
	return _decompose_fold_trs(pw)
}

// Converts a cgltf animation into an F_Curve-backed Motion_Clip_Builder, preserving
// STEP (Constant), LINEAR (Linear), and CUBICSPLINE (Hermite slopes in `in_dt`/`out_dt`)
// plus quaternion hemisphere continuity, import_scale, non-joint Armature parent folding,
// and RIGMESH3-compatible skeleton hash.
motion_clip_builder_from_gltf :: proc(
	data:         ^cgltf.data,
	an:           ^cgltf.animation,
	s:            motion.Motion_Clip_Settings,
	out_b:        ^motion.Motion_Clip_Builder,
	alloc := context.allocator,
	import_scale: f32 = 1.0,
) -> bool {
	if data == nil || an == nil || out_b == nil || len(an.channels) == 0 do return false
	scale := import_scale != 0 ? import_scale : f32(1.0)

	joint_nodes := make(map[^cgltf.node]bool, 64, context.temp_allocator)
	for &sk in data.skins {
		for jnd in sk.joints {
			joint_nodes[jnd] = true
		}
	}
	// Animation-only GLBs (e.g. Mixamo "Without Skin") have no `skins` table; treat animated
	// target nodes as the skeleton so non-animated Armature parent scale/rot still folds cleanly.
	if len(joint_nodes) == 0 {
		for &ch in an.channels {
			if ch.target_node != nil {
				joint_nodes[ch.target_node] = true
			}
		}
	}

	skel_hash: u64 = 0
	if len(data.skins) > 0 && len(data.skins[0].joints) > 0 {
		hashes := make([]u64, len(data.skins[0].joints), context.temp_allocator)
		for jnd, ji in data.skins[0].joints {
			lbl := _cgltf_node_label(data, jnd, "joint")
			norm := engine.mesh_normalize_bone_name(lbl, context.temp_allocator)
			hashes[ji] = engine.mesh_hash_fnv1a64(norm)
		}
		skel_hash = motion.motion_compute_skeleton_hash(hashes)
	} else {
		seen := make(map[string]bool, max(len(an.channels), 8), context.temp_allocator)
		hashes := make([dynamic]u64, 0, len(an.channels), context.temp_allocator)
		for &ch in an.channels {
			if ch.target_node == nil do continue
			lbl := _cgltf_node_label(data, ch.target_node, "node")
			if len(lbl) == 0 || (lbl in seen) do continue
			seen[lbl] = true
			norm := engine.mesh_normalize_bone_name(lbl, context.temp_allocator)
			append(&hashes, engine.mesh_hash_fnv1a64(norm))
		}
		skel_hash = motion.motion_compute_skeleton_hash(hashes[:])
	}

	motion.motion_clip_builder_init(
		out_b,
		kind                 = .Skeleton_Clip,
		wrap                 = s.wrap,
		sample_rate          = s.sample_rate,
		source_skeleton_hash = skel_hash,
		alloc                = alloc,
	)

	POS_KINDS   := [3]motion.Motion_Target_Kind{.Bone_Pos_X, .Bone_Pos_Y, .Bone_Pos_Z}
	ROT_KINDS   := [4]motion.Motion_Target_Kind{.Bone_Rot_X, .Bone_Rot_Y, .Bone_Rot_Z, .Bone_Rot_W}
	SCALE_KINDS := [3]motion.Motion_Target_Kind{.Bone_Scale_X, .Bone_Scale_Y, .Bone_Scale_Z}

	added_tracks := 0
	for &ch in an.channels {
		if ch.sampler == nil || ch.target_node == nil do continue
		if ch.sampler.input == nil || ch.sampler.output == nil || ch.sampler.input.count == 0 do continue

		comp_count := 0
		kinds: []motion.Motion_Target_Kind
		#partial switch ch.target_path {
		case .translation:
			comp_count = 3
			kinds = POS_KINDS[:]
		case .rotation:
			comp_count = 4
			kinds = ROT_KINDS[:]
		case .scale:
			comp_count = 3
			kinds = SCALE_KINDS[:]
		case:
			continue
		}

		node_name := _cgltf_node_label(data, ch.target_node, "node")
		if len(node_name) == 0 do continue
		pfold := _skin_joint_parent_fold(ch.target_node, joint_nodes)

		rest_t := [3]f32{0, 0, 0}
		rest_r := engine.QUAT_IDENTITY
		rest_s := [3]f32{1, 1, 1}
		if pfold.has_fold && pfold.has_nonuniform_or_neg_sc {
			loc_flat: [16]f32
			cgltf.node_transform_local(ch.target_node, &loc_flat[0])
			rest_t, rest_r, rest_s = engine.trs_decompose(transmute(matrix[4, 4]f32)loc_flat)
		}
		emit_induced_scale := pfold.has_fold && pfold.has_nonuniform_or_neg_sc &&
			ch.target_path == .rotation && !_node_has_anim_channel(an, ch.target_node, .scale)

		key_count := int(ch.sampler.input.count)
		is_cubic := ch.sampler.interpolation == .cubic_spline && int(ch.sampler.output.count) >= 3 * key_count
		interp: engine.F_Curve_Interp = .Linear
		hmode: engine.F_Curve_Handle_Mode = .Vector
		#partial switch ch.sampler.interpolation {
		case .step:
			interp = .Constant
		case .linear:
			interp = .Linear
		case .cubic_spline:
			if is_cubic {
				interp = .Hermite
				hmode = .Free
			}
		}

		comp_keys: [4][]engine.F_Curve_Key
		for ci in 0 ..< comp_count {
			comp_keys[ci] = make([]engine.F_Curve_Key, key_count, context.temp_allocator)
		}
		induced_scl_keys: [3][]engine.F_Curve_Key
		if emit_induced_scale {
			for ci in 0 ..< 3 {
				induced_scl_keys[ci] = make([]engine.F_Curve_Key, key_count, context.temp_allocator)
			}
		}

		prev_q := engine.QUAT_IDENTITY
		for ki in 0 ..< key_count {
			t_val: f32 = 0
			_ = cgltf.accessor_read_float(ch.sampler.input, uint(ki), &t_val, 1)

			in_tan:  [4]f32
			val:     [4]f32
			out_tan: [4]f32
			ind_scl := rest_s

			if is_cubic {
				base_idx := uint(3 * ki)
				_ = cgltf.accessor_read_float(ch.sampler.output, base_idx + 0, &in_tan[0], uint(comp_count))
				_ = cgltf.accessor_read_float(ch.sampler.output, base_idx + 1, &val[0], uint(comp_count))
				_ = cgltf.accessor_read_float(ch.sampler.output, base_idx + 2, &out_tan[0], uint(comp_count))
			} else {
				_ = cgltf.accessor_read_float(ch.sampler.output, uint(ki), &val[0], uint(comp_count))
			}

			#partial switch ch.target_path {
			case .translation:
				p := [3]f32{val[0], val[1], val[2]}
				if pfold.has_fold {
					p = (pfold.mat * [4]f32{p.x, p.y, p.z, 1.0}).xyz
				}
				p *= scale
				val[0], val[1], val[2] = p.x, p.y, p.z
				if is_cubic {
					it := [3]f32{in_tan[0], in_tan[1], in_tan[2]}
					ot := [3]f32{out_tan[0], out_tan[1], out_tan[2]}
					if pfold.has_fold {
						it = (pfold.mat * [4]f32{it.x, it.y, it.z, 0.0}).xyz
						ot = (pfold.mat * [4]f32{ot.x, ot.y, ot.z, 0.0}).xyz
					}
					it *= scale
					ot *= scale
					in_tan[0], in_tan[1], in_tan[2] = it.x, it.y, it.z
					out_tan[0], out_tan[1], out_tan[2] = ot.x, ot.y, ot.z
				}
			case .rotation:
				val = _norm4(val)
				if pfold.has_fold {
					if !pfold.has_nonuniform_or_neg_sc {
						val = engine.quat_from_native(linalg.normalize(pfold.rot * engine.quat_to_native(val)))
						if is_cubic {
							in_tan = engine.quat_from_native(pfold.rot * engine.quat_to_native(in_tan))
							out_tan = engine.quat_from_native(pfold.rot * engine.quat_to_native(out_tan))
						}
					} else {
						cur_s := _sample_cgltf_channel_at(an, ch.target_node, .scale, t_val, {rest_s.x, rest_s.y, rest_s.z, 0}).xyz
						raw_q := val
						_, dec_rot, dec_scl := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, raw_q, cur_s))
						val = dec_rot
						ind_scl = dec_scl
						if is_cubic {
							eps := f32(1e-3)
							_, rip, _ := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, _norm4(raw_q + in_tan * eps), cur_s))
							_, rim, _ := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, _norm4(raw_q - in_tan * eps), cur_s))
							if _dot4(rip, dec_rot) < 0 do rip = -rip
							if _dot4(rim, dec_rot) < 0 do rim = -rim
							in_tan = (rip - rim) / (2.0 * eps)
							_, rop, _ := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, _norm4(raw_q + out_tan * eps), cur_s))
							_, rom, _ := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, _norm4(raw_q - out_tan * eps), cur_s))
							if _dot4(rop, dec_rot) < 0 do rop = -rop
							if _dot4(rom, dec_rot) < 0 do rom = -rom
							out_tan = (rop - rom) / (2.0 * eps)
						}
					}
				}
				if ki > 0 && _dot4(prev_q, val) < 0 {
					val = -val
					if is_cubic {
						in_tan = -in_tan
						out_tan = -out_tan
					}
				}
				prev_q = val
			case .scale:
				if pfold.has_fold {
					if !pfold.has_nonuniform_or_neg_sc {
						val[0] *= pfold.scl.x
						val[1] *= pfold.scl.y
						val[2] *= pfold.scl.z
						if is_cubic {
							in_tan[0] *= pfold.scl.x;  in_tan[1] *= pfold.scl.y;  in_tan[2] *= pfold.scl.z
							out_tan[0] *= pfold.scl.x; out_tan[1] *= pfold.scl.y; out_tan[2] *= pfold.scl.z
						}
					} else {
						cur_r := _norm4(_sample_cgltf_channel_at(an, ch.target_node, .rotation, t_val, rest_r))
						raw_s := [3]f32{val[0], val[1], val[2]}
						_, _, dec_scl := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, cur_r, raw_s))
						val[0], val[1], val[2] = dec_scl.x, dec_scl.y, dec_scl.z
						if is_cubic {
							eps := f32(1e-3)
							it_v := [3]f32{in_tan[0], in_tan[1], in_tan[2]}
							ot_v := [3]f32{out_tan[0], out_tan[1], out_tan[2]}
							_, _, sip := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, cur_r, raw_s + it_v * eps))
							_, _, sim := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, cur_r, raw_s - it_v * eps))
							d_in := (sip - sim) / (2.0 * eps)
							_, _, sop := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, cur_r, raw_s + ot_v * eps))
							_, _, som := engine.trs_decompose(pfold.mat * engine.trs_matrix(rest_t, cur_r, raw_s - ot_v * eps))
							d_out := (sop - som) / (2.0 * eps)
							in_tan[0], in_tan[1], in_tan[2] = d_in.x, d_in.y, d_in.z
							out_tan[0], out_tan[1], out_tan[2] = d_out.x, d_out.y, d_out.z
						}
					}
				}
			}

			for ci in 0 ..< comp_count {
				comp_keys[ci][ki] = engine.F_Curve_Key{
					t           = t_val,
					value       = val[ci],
					in_dt       = in_tan[ci],
					out_dt      = out_tan[ci],
					interp      = interp,
					handle_mode = hmode,
				}
			}
			if emit_induced_scale {
				scl_interp := engine.F_Curve_Interp.Constant if interp == .Constant else engine.F_Curve_Interp.Linear
				for ci in 0 ..< 3 {
					induced_scl_keys[ci][ki] = engine.F_Curve_Key{
						t           = t_val,
						value       = ind_scl[ci],
						interp      = scl_interp,
						handle_mode = .Vector,
					}
				}
			}
		}

		for ci in 0 ..< comp_count {
			motion.motion_clip_builder_add_track(
				out_b,
				node_name,
				kinds[ci],
				comp_keys[ci],
			)
			added_tracks += 1
		}
		if emit_induced_scale {
			for ci in 0 ..< 3 {
				motion.motion_clip_builder_add_track(
					out_b,
					node_name,
					SCALE_KINDS[ci],
					induced_scl_keys[ci],
				)
				added_tracks += 1
			}
		}
	}

	if added_tracks == 0 {
		motion.motion_clip_builder_destroy(out_b)
		return false
	}

	_apply_settings_to_builder(out_b, s)
	return true
}

bake_gltf_motion_clip :: proc(
	data:         ^cgltf.data,
	an:           ^cgltf.animation,
	settings:     engine.Opaque_TLV,
	out_path:     string,
	import_scale: f32 = 1.0,
) -> bool {
	s := motion.default_motion_clip_settings()
	if len(settings) > 0 {
		_ = engine.tlv_decode_over_reset(engine.Scene_TLV(settings), &s, typeid_of(motion.Motion_Clip_Settings), context.temp_allocator)
		motion.on_validate_Motion_Clip_Settings(&s)
	}

	builder: motion.Motion_Clip_Builder
	if !motion_clip_builder_from_gltf(data, an, s, &builder, context.temp_allocator, import_scale) {
		return false
	}
	defer motion.motion_clip_builder_destroy(&builder)

	blob := motion.motion_clip_encode(&builder, context.temp_allocator)
	if len(blob) == 0 || !engine.os_write_file_atomic(out_path, blob) {
		log.errorf("[Pipeline] Failed to write HTMOT001 clip artifact: %s", out_path)
		return false
	}
	return true
}

@(private = "file")
_extract_gltf_motion_clip :: proc(data: ^cgltf.data, an: ^cgltf.animation, out_path: string, import_scale: f32 = 1.0) -> bool {
	s := motion.default_motion_clip_settings()
	builder: motion.Motion_Clip_Builder
	if !motion_clip_builder_from_gltf(data, an, s, &builder, context.temp_allocator, import_scale) {
		return false
	}
	defer motion.motion_clip_builder_destroy(&builder)

	blob := motion.motion_clip_encode(&builder, context.temp_allocator)
	if len(blob) == 0 || !engine.os_write_file_atomic(out_path, blob) {
		return false
	}
	return true
}

@(private = "file")
_play_extracted_motion_clip :: proc(root: engine.Transform_Handle, clip: engine.Asset_GUID) {
	if root == {} do return
	_, mp := engine.transform_get_or_add_comp(root, motion.MotionPlayer)
	if mp != nil {
		mp.clip = clip
		mp.play_automatically = true
	}
}

@(private = "file")
_import_motion :: proc(source_path, artifact_path: string, settings: rawptr) -> bool {
	raw, read_err := os.read_entire_file(source_path, context.temp_allocator)
	if read_err != nil || len(raw) == 0 {
		log.errorf("[Pipeline] Failed to read .motion clip: %s", source_path)
		return false
	}

	clip, dec_ok := motion.motion_clip_decode(raw, context.temp_allocator)
	if !dec_ok {
		log.errorf("[Pipeline] Invalid or corrupt HTMOT001 .motion clip: %s", source_path)
		return false
	}
	defer motion.motion_clip_destroy(&clip)

	s := motion.default_motion_clip_settings()
	s.wrap = clip.wrap
	s.sample_rate = clip.sample_rate > 0 ? clip.sample_rate : 30.0
	s.extract_root_motion = (clip.flags & motion.MOTION_HEADER_FLAG_ROOT_MOTION) != 0
	if settings != nil {
		meta_s := (cast(^motion.Motion_Clip_Settings)settings)^
		motion.on_validate_Motion_Clip_Settings(&meta_s)
		s.trim_start = meta_s.trim_start
		s.trim_end = meta_s.trim_end
		if meta_s.override_header {
			s.wrap = meta_s.wrap
			s.sample_rate = meta_s.sample_rate
			s.extract_root_motion = meta_s.extract_root_motion
		}
	}

	builder: motion.Motion_Clip_Builder
	motion.motion_clip_builder_init(
		&builder,
		kind                 = clip.kind,
		wrap                 = s.wrap,
		sample_rate          = s.sample_rate,
		source_skeleton_hash = clip.source_skeleton_hash,
		alloc                = context.temp_allocator,
	)
	defer motion.motion_clip_builder_destroy(&builder)
	builder.duration = clip.duration
	builder.flags = clip.flags

	for tr in clip.tracks {
		tname := motion.motion_clip_track_name(&clip, tr)
		k_slice := clip.keys[int(tr.first_key):int(tr.first_key) + int(tr.key_count)]
		motion.motion_clip_builder_add_track(
			&builder,
			tname,
			tr.target_kind,
			k_slice,
			channel_id  = tr.channel_id,
			target_hash = tr.target_hash,
			norm_hash   = tr.norm_hash,
			pre_extrap  = tr.pre_extrap,
			post_extrap = tr.post_extrap,
			flags       = tr.flags,
		)
	}
	for ev in clip.events {
		ename := motion.motion_clip_event_name(&clip, ev)
		if len(ename) > 0 {
			motion.motion_clip_builder_add_event(&builder, ename, ev.time, ev.payload_f32, ev.flags)
		}
	}

	_apply_settings_to_builder(&builder, s)
	out_blob := motion.motion_clip_encode(&builder, context.temp_allocator)
	if len(out_blob) == 0 || !engine.os_write_file_atomic(artifact_path, out_blob) {
		log.errorf("[Pipeline] Failed to write .motion artifact: %s", artifact_path)
		return false
	}
	return true
}
