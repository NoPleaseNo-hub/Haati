package physics_sdf

// Dynamic-Axis 1D Sweep-and-Prune (SAP) + Static-Overlap Broadphase for `SDF_World`.
// - Packs each dynamic body into a single 32-byte `SDF_SAP_Entry` (min/max on 3 axes + id + flags)
//   so the sweep inner loop runs linearly in L1 cache without chasing `w.bodies`.
// - Dynamically picks the highest-variance spread axis (with hysteresis) and maintains
//   frame-to-frame order via O(N) insertion sort.

import "core:slice"
import core "haati:engine/core"

@(private = "file")
_aabb_overlap :: #force_inline proc(min_a, max_a, min_b, max_b: [3]f32) -> bool {
	return min_a.x <= max_b.x && max_a.x >= min_b.x &&
	       min_a.y <= max_b.y && max_a.y >= min_b.y &&
	       min_a.z <= max_b.z && max_a.z >= min_b.z
}

@(private = "package")
_layers_compatible :: #force_inline proc(a, b: ^SDF_Body) -> bool {
	if !sdf_should_layers_collide(u16(a.channel), u16(b.channel)) do return false
	if a.is_trigger && b.is_trigger do return false
	if a.is_trigger {
		return (u32(a.collision_mask) & u32(b.blocks_channels)) != 0
	}
	if b.is_trigger {
		return (u32(b.collision_mask) & u32(a.blocks_channels)) != 0
	}
	return (u32(a.collision_mask) & u32(b.blocks_channels)) != 0 &&
	       (u32(b.collision_mask) & u32(a.blocks_channels)) != 0
}

@(private = "file")
_pack_sap_flags :: #force_inline proc(b: ^SDF_Body) -> u32 {
	f := u32(0)
	if b.sleeping do f |= 1
	if b.is_trigger do f |= 2
	f |= (u32(b.blocks_channels) & 0xFF) << 2
	f |= (u32(b.collision_mask)  & 0xFF) << 10
	f |= (u32(b.channel)         & 0x07) << 18
	return f
}

@(private = "file")
_flags_compatible :: #force_inline proc(fa, fb: u32) -> bool {
	ca := u16((fa >> 18) & 0x07)
	cb := u16((fb >> 18) & 0x07)
	if !sdf_should_layers_collide(ca, cb) do return false

	trig_a := (fa & 2) != 0
	trig_b := (fb & 2) != 0
	if trig_a && trig_b do return false

	blk_a := (fa >> 2) & 0xFF
	msk_a := (fa >> 10) & 0xFF
	blk_b := (fb >> 2) & 0xFF
	msk_b := (fb >> 10) & 0xFF

	if trig_a do return (msk_a & blk_b) != 0
	if trig_b do return (msk_b & blk_a) != 0
	return (msk_a & blk_b) != 0 && (msk_b & blk_a) != 0
}

@(private = "file")
_pack_sap_entry :: #force_inline proc(b: ^SDF_Body, axis: int) -> SDF_SAP_Entry {
	mn := b.world_aabb_min
	mx := b.world_aabb_max
	fl := _pack_sap_flags(b)
	switch axis {
	case 0:
		return SDF_SAP_Entry{mn.x, mx.x, mn.y, mx.y, mn.z, mx.z, b.id, fl}
	case 1:
		return SDF_SAP_Entry{mn.y, mx.y, mn.x, mx.x, mn.z, mx.z, b.id, fl}
	case:
		return SDF_SAP_Entry{mn.z, mx.z, mn.x, mx.x, mn.y, mx.y, b.id, fl}
	}
}

@(private = "file")
_AABB_Update_Ctx :: struct {
	bodies: []SDF_Body,
	ids:    []u32,
	dt:     f32,
	margin: f32,
}

@(private = "file", optimization_mode = "favor_size")
_update_aabb_worker :: proc(s, e: int, raw: rawptr) #no_bounds_check {
	ctx := cast(^_AABB_Update_Ctx)raw
	for i in s ..< e {
		b := &ctx.bodies[ctx.ids[i]]
		if !b.active || b.body_type == .Static || b.sleeping do continue
		sdf_update_body_world_aabb(b)
		pad := [3]f32{
			abs(b.vel.x) * ctx.dt + ctx.margin,
			abs(b.vel.y) * ctx.dt + ctx.margin,
			abs(b.vel.z) * ctx.dt + ctx.margin,
		}
		b.world_aabb_min -= pad
		b.world_aabb_max += pad
	}
}

@(private = "file")
_emit_sap_pair :: #force_inline proc(out: ^[dynamic]SDF_Body_Pair, id_a, id_b: u32) {
	if id_a < id_b {
		append(out, SDF_Body_Pair{a = id_a, b = id_b})
	} else {
		append(out, SDF_Body_Pair{a = id_b, b = id_a})
	}
}

@(private = "file")
_Static_BP_Ctx :: struct {
	bodies:            []SDF_Body,
	active_dyn_ids:    []u32,
	inf_static_ids:    []u32,
	static_entries:    []SDF_SAP_Entry,
	static_prefix_max: []f32,
	batch_size:        int,
	batches:           [][dynamic]SDF_Body_Pair,
}

@(private = "file")
_dyn_vs_static_append_for_range :: proc(
	ctx:   ^_Static_BP_Ctx,
	dyn_s: int,
	dyn_e: int,
	out:   ^[dynamic]SDF_Body_Pair,
) {
	se_len := len(ctx.static_entries)
	for di in dyn_s ..< dyn_e {
		did := ctx.active_dyn_ids[di]
		da := &ctx.bodies[did]
		if !da.active || da.sleeping do continue

		for sid in ctx.inf_static_ids {
			sb := &ctx.bodies[sid]
			if !_layers_compatible(da, sb) do continue
			if _aabb_overlap(da.world_aabb_min, da.world_aabb_max, sb.world_aabb_min, sb.world_aabb_max) {
				append(out, SDF_Body_Pair{a = did, b = sid})
			}
		}

		if se_len == 0 do continue
		da_e := _pack_sap_entry(da, 0)
		lo := 0
		hi := se_len
		for lo < hi {
			mid := lo + ((hi - lo) >> 1)
			if ctx.static_entries[mid].min_a <= da_e.max_a {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		for idx := hi - 1; idx >= 0; idx -= 1 {
			if ctx.static_prefix_max[idx] < da_e.min_a do break
			se := ctx.static_entries[idx]
			if se.max_a >= da_e.min_a &&
			   se.min_b <= da_e.max_b && se.max_b >= da_e.min_b &&
			   se.min_c <= da_e.max_c && se.max_c >= da_e.min_c &&
			   _flags_compatible(da_e.flags, se.flags) {
				append(out, SDF_Body_Pair{a = did, b = se.id})
			}
		}
	}
}

@(private = "file")
_dyn_vs_static_batch_worker :: proc(bs, be: int, raw: rawptr) {
	ctx := cast(^_Static_BP_Ctx)raw
	n_dyn := len(ctx.active_dyn_ids)
	for bi in bs ..< be {
		ds := bi * ctx.batch_size
		if ds >= n_dyn do continue
		de := min(ds + ctx.batch_size, n_dyn)
		_dyn_vs_static_append_for_range(ctx, ds, de, &ctx.batches[bi])
	}
}

@(optimization_mode = "favor_size")
sdf_broadphase_collect_pairs :: proc(w: ^SDF_World, dt: f32) #no_bounds_check {
	clear(&w.broadphase_pairs)
	clear(&w._bp_static_ids)
	clear(&w._bp_dyn_ids)

	n := len(w.bodies)
	if n == 0 do return

	sum_c := [3]f32{0, 0, 0}
	sum_c2 := [3]f32{0, 0, 0}
	awake_cnt := 0
	static_sig := u64(0xcbf29ce484222325)
	for &b in w.bodies {
		if !b.active do continue
		if b.body_type == .Static {
			append(&w._bp_static_ids, b.id)
			// Fast AABB + SAP-flag fingerprint so unchanged static worlds skip SAP repack/sort completely.
			h := u64(b.id) | (u64(_pack_sap_flags(&b)) << 32)
			static_sig = (static_sig ~ h) * 0x100000001b3
			lo_h := u64(transmute(u32)b.world_aabb_min.x) | (u64(transmute(u32)b.world_aabb_min.y) << 32)
			hi_h := u64(transmute(u32)b.world_aabb_max.x) | (u64(transmute(u32)b.world_aabb_max.y) << 32)
			z_h  := u64(transmute(u32)b.world_aabb_min.z) | (u64(transmute(u32)b.world_aabb_max.z) << 32)
			static_sig = (static_sig ~ lo_h) * 0x100000001b3
			static_sig = (static_sig ~ hi_h) * 0x100000001b3
			static_sig = (static_sig ~ z_h)  * 0x100000001b3
		} else {
			append(&w._bp_dyn_ids, b.id)
			if !b.sleeping do awake_cnt += 1
			p := b.pos
			sum_c += p
			sum_c2 += p * p
		}
	}
	m := len(w._bp_dyn_ids)
	if m == 0 || awake_cnt == 0 do return

	// Always rebuild w._active_dyn_ids from w._bp_dyn_ids so same-count wake+sleep
	// swaps within one step never leave stale sleeping IDs in the active list.
	clear(&w._active_dyn_ids)
	for did in w._bp_dyn_ids {
		if !w.bodies[did].sleeping {
			append(&w._active_dyn_ids, did)
		}
	}

	spec_pad := w.config.speculative_margin if w.config.speculative_narrowphase else f32(0.0)
	aabb_ctx := _AABB_Update_Ctx{
		bodies = w.bodies[:],
		ids    = w._active_dyn_ids[:],
		dt     = dt,
		margin = min(w.config.contact_margin, f32(0.01)) + spec_pad + 0.005,
	}
	if w.config.use_multithreading && awake_cnt >= 128 {
		core.job_parallel_for(awake_cnt, 32, _update_aabb_worker, &aabb_ctx)
	} else {
		_update_aabb_worker(0, awake_cnt, &aabb_ctx)
	}

	// 1. Dynamic/Kinematic (awake only) vs Static pairs via cached sorted-X binary search + prefix-max early-out
	static_cached_ok := len(w._bp_static_ids) == w._bp_static_count &&
		static_sig == w._bp_static_sig &&
		(len(w._bp_static_entries) + len(w._bp_infinite_static_ids) == len(w._bp_static_ids))
	if !static_cached_ok {
		clear(&w._bp_static_entries)
		clear(&w._bp_infinite_static_ids)
		for sid in w._bp_static_ids {
			sb := &w.bodies[sid]
			if sb.world_aabb_max.x - sb.world_aabb_min.x >= 1e6 {
				append(&w._bp_infinite_static_ids, sid)
			} else {
				append(&w._bp_static_entries, _pack_sap_entry(sb, 0))
			}
		}
		se_len := len(w._bp_static_entries)
		if se_len > 1 {
			if se_len <= 32 {
				es_s := w._bp_static_entries[:]
				for i in 1 ..< se_len {
					key := es_s[i]
					j := i - 1
					for j >= 0 && es_s[j].min_a > key.min_a {
						es_s[j + 1] = es_s[j]
						j -= 1
					}
					es_s[j + 1] = key
				}
			} else {
				slice.sort_by(w._bp_static_entries[:], proc(a, b: SDF_SAP_Entry) -> bool {
					return a.min_a < b.min_a
				})
			}
		}
		resize(&w._bp_static_prefix_max, se_len)
		if se_len > 0 {
			cur_max := w._bp_static_entries[0].max_a
			w._bp_static_prefix_max[0] = cur_max
			for i in 1 ..< se_len {
				if w._bp_static_entries[i].max_a > cur_max {
					cur_max = w._bp_static_entries[i].max_a
				}
				w._bp_static_prefix_max[i] = cur_max
			}
		}
		w._bp_static_sig   = static_sig
		w._bp_static_count = len(w._bp_static_ids)
		w._bp_static_ready = true
	}

	n_active_dyn := len(w._active_dyn_ids)
	sctx := _Static_BP_Ctx{
		bodies            = w.bodies[:],
		active_dyn_ids    = w._active_dyn_ids[:],
		inf_static_ids    = w._bp_infinite_static_ids[:],
		static_entries    = w._bp_static_entries[:],
		static_prefix_max = w._bp_static_prefix_max[:],
	}
	if w.config.use_multithreading && awake_cnt >= 24 && len(w._bp_static_ids) >= 8 {
		batch_sz := max(16, (n_active_dyn + 15) / 16)
		num_batches := (n_active_dyn + batch_sz - 1) / batch_sz
		alloc := w._bp_static_pair_batches.allocator
		for len(w._bp_static_pair_batches) < num_batches {
			append(&w._bp_static_pair_batches, make([dynamic]SDF_Body_Pair, 0, 32, alloc))
		}
		for bi in 0 ..< num_batches {
			clear(&w._bp_static_pair_batches[bi])
		}
		sctx.batch_size = batch_sz
		sctx.batches = w._bp_static_pair_batches[:num_batches]
		core.job_parallel_for(num_batches, 1, _dyn_vs_static_batch_worker, &sctx)
		for bi in 0 ..< num_batches {
			if len(w._bp_static_pair_batches[bi]) > 0 {
				append(&w.broadphase_pairs, ..w._bp_static_pair_batches[bi][:])
			}
		}
	} else {
		_dyn_vs_static_append_for_range(&sctx, 0, n_active_dyn, &w.broadphase_pairs)
	}

	if m < 2 {
		if w._sap_dirty || len(w._sap_entries) != m {
			resize(&w._sap_entries, m)
			if m == 1 {
				w._sap_entries[0] = _pack_sap_entry(&w.bodies[w._bp_dyn_ids[0]], w._sap_axis)
			}
			w._sap_dirty = false
		}
		return
	}

	// 2. Dynamic vs Dynamic via Dynamic-Axis 1D Sweep-and-Prune (32-byte L1 cache scan)
	inv_m := 1.0 / f32(m)
	mean := sum_c * inv_m
	var_xyz := sum_c2 * inv_m - mean * mean

	best_ax := 0
	if var_xyz.y > var_xyz.x && var_xyz.y >= var_xyz.z {
		best_ax = 1
	} else if var_xyz.z > var_xyz.x && var_xyz.z > var_xyz.y {
		best_ax = 2
	}

	prev_ax := w._sap_axis
	cur_var := var_xyz[prev_ax]
	best_var := var_xyz[best_ax]
	axis_changed := false
	if best_ax != prev_ax && best_var > cur_var * 1.5 + 1e-4 {
		w._sap_axis = best_ax
		axis_changed = true
	}
	ax := w._sap_axis

	if !w._sap_dirty && len(w._sap_entries) == m && !axis_changed {
		// Preserve frame-to-frame sorted order and update AABBs in place
		for &e in w._sap_entries {
			e = _pack_sap_entry(&w.bodies[e.id], ax)
		}
		// O(N) insertion sort (almost already sorted!)
		es := w._sap_entries[:]
		for i in 1 ..< m {
			key := es[i]
			j := i - 1
			for j >= 0 && es[j].min_a > key.min_a {
				es[j + 1] = es[j]
				j -= 1
			}
			es[j + 1] = key
		}
	} else {
		resize(&w._sap_entries, m)
		for did, i in w._bp_dyn_ids {
			w._sap_entries[i] = _pack_sap_entry(&w.bodies[did], ax)
		}
		slice.sort_by(w._sap_entries[:], proc(a, b: SDF_SAP_Entry) -> bool {
			return a.min_a < b.min_a
		})
		w._sap_dirty = false
	}

	es := w._sap_entries[:]

	// Sparse-Awake Prefix-Max SAP: when <1/3 of dynamic bodies are awake, sweep only from awake
	// entries (forward + bounded backward via prefix max_a), skipping 100% of sleeping piles!
	if awake_cnt * 3 < m {
		if len(w._bp_prefix_max) < m do resize(&w._bp_prefix_max, m)
		pm := w._bp_prefix_max[:m]
		pm[0] = es[0].max_a
		for i in 1 ..< m {
			pm[i] = max(pm[i - 1], es[i].max_a)
		}
		for i in 0 ..< m {
			ea := es[i]
			if (ea.flags & 1) != 0 do continue
			for j := i + 1; j < m; j += 1 {
				eb := es[j]
				if eb.min_a > ea.max_a do break
				if ea.min_b > eb.max_b || ea.max_b < eb.min_b do continue
				if ea.min_c > eb.max_c || ea.max_c < eb.min_c do continue
				if !_flags_compatible(ea.flags, eb.flags) do continue
				_emit_sap_pair(&w.broadphase_pairs, ea.id, eb.id)
			}
			for j := i - 1; j >= 0; j -= 1 {
				if pm[j] < ea.min_a do break
				eb := es[j]
				if (eb.flags & 1) == 0 do continue // awake-awake emitted by j's forward scan
				if eb.max_a < ea.min_a do continue
				if ea.min_b > eb.max_b || ea.max_b < eb.min_b do continue
				if ea.min_c > eb.max_c || ea.max_c < eb.min_c do continue
				if !_flags_compatible(ea.flags, eb.flags) do continue
				_emit_sap_pair(&w.broadphase_pairs, ea.id, eb.id)
			}
		}
		return
	}

	if w.config.use_multithreading && m >= 128 {
		NUM_TASKS :: 8
		for len(w._bp_batches) < NUM_TASKS {
			append(&w._bp_batches, make([dynamic]SDF_Body_Pair, 0, 2048, w.bodies.allocator))
		}
		_SAP_Sweep_Ctx :: struct {
			es:        []SDF_SAP_Entry,
			m:         int,
			num_tasks: int,
			batches:   [][dynamic]SDF_Body_Pair,
		}
		_sap_sweep_worker :: proc(s, e: int, raw: rawptr) {
			ctx := cast(^_SAP_Sweep_Ctx)raw
			es := ctx.es
			m := ctx.m
			stride := ctx.num_tasks
			for tid in s ..< e {
				out := &ctx.batches[tid]
				clear(out)
				for i := tid; i < m; i += stride {
					ea := es[i]
					for j := i + 1; j < m; j += 1 {
						eb := es[j]
						if eb.min_a > ea.max_a do break
						if ea.min_b > eb.max_b || ea.max_b < eb.min_b do continue
						if ea.min_c > eb.max_c || ea.max_c < eb.min_c do continue
						if ((ea.flags & eb.flags) & 1) != 0 do continue // both sleeping
						if !_flags_compatible(ea.flags, eb.flags) do continue
						_emit_sap_pair(out, ea.id, eb.id)
					}
				}
			}
		}
		sctx := _SAP_Sweep_Ctx{es = es, m = m, num_tasks = NUM_TASKS, batches = w._bp_batches[:NUM_TASKS]}
		core.job_parallel_for(NUM_TASKS, 1, _sap_sweep_worker, &sctx)
		for tid in 0 ..< NUM_TASKS {
			append(&w.broadphase_pairs, ..w._bp_batches[tid][:])
		}
		return
	}

	for i in 0 ..< m {
		ea := es[i]
		for j := i + 1; j < m; j += 1 {
			eb := es[j]
			if eb.min_a > ea.max_a do break
			if ea.min_b > eb.max_b || ea.max_b < eb.min_b do continue
			if ea.min_c > eb.max_c || ea.max_c < eb.min_c do continue
			if ((ea.flags & eb.flags) & 1) != 0 do continue // both sleeping
			if !_flags_compatible(ea.flags, eb.flags) do continue
			_emit_sap_pair(&w.broadphase_pairs, ea.id, eb.id)
		}
	}
}

// Refreshes world AABBs and pre-sorts the 1D SAP broadphase array along the highest-variance
// axis so frame 0 starts immediately in the O(N) insertion-sort fast path.
sdf_world_optimize_broadphase :: proc(w: ^SDF_World) {
	if w == nil || len(w.bodies) == 0 do return
	clear(&w._bp_dyn_ids)
	clear(&w._bp_static_ids)
	clear(&w._bp_infinite_static_ids)
	clear(&w._bp_static_entries)
	sum_c := [3]f32{0, 0, 0}
	sum_c2 := [3]f32{0, 0, 0}
	static_sig: u64 = 14695981039346656037
	for &b in w.bodies {
		if !b.active do continue
		sdf_update_body_world_aabb(&b)
		if b.body_type != .Static {
			append(&w._bp_dyn_ids, b.id)
			p := b.pos
			sum_c += p
			sum_c2 += p * p
		} else {
			append(&w._bp_static_ids, b.id)
			static_sig = (static_sig ~ u64(b.id + 1)) * 1099511628211
			static_sig = (static_sig ~ u64(transmute(u32)b.world_aabb_min.x)) * 1099511628211
			static_sig = (static_sig ~ u64(transmute(u32)b.world_aabb_max.x)) * 1099511628211
			static_sig = (static_sig ~ u64(transmute(u32)b.world_aabb_min.y)) * 1099511628211
			static_sig = (static_sig ~ u64(transmute(u32)b.world_aabb_max.z)) * 1099511628211
			if b.shape.kind == .Plane {
				append(&w._bp_infinite_static_ids, b.id)
			} else {
				append(&w._bp_static_entries, _pack_sap_entry(&b, 0))
			}
		}
	}
	se_len := len(w._bp_static_entries)
	if se_len > 1 {
		slice.sort_by(w._bp_static_entries[:], proc(a, b: SDF_SAP_Entry) -> bool {
			return a.min_a < b.min_a
		})
	}
	resize(&w._bp_static_prefix_max, se_len)
	if se_len > 0 {
		cur_max := w._bp_static_entries[0].max_a
		w._bp_static_prefix_max[0] = cur_max
		for i in 1 ..< se_len {
			if w._bp_static_entries[i].max_a > cur_max {
				cur_max = w._bp_static_entries[i].max_a
			}
			w._bp_static_prefix_max[i] = cur_max
		}
	}
	w._bp_static_sig   = static_sig
	w._bp_static_count = len(w._bp_static_ids)
	w._bp_static_ready = true

	m := len(w._bp_dyn_ids)
	if m == 0 {
		clear(&w._sap_entries)
		w._sap_dirty = false
		return
	}
	inv_m := 1.0 / f32(m)
	mean := sum_c * inv_m
	var_xyz := sum_c2 * inv_m - mean * mean
	best_ax := 0
	if var_xyz.y > var_xyz.x && var_xyz.y >= var_xyz.z {
		best_ax = 1
	} else if var_xyz.z > var_xyz.x && var_xyz.z > var_xyz.y {
		best_ax = 2
	}
	w._sap_axis = best_ax
	resize(&w._sap_entries, m)
	for did, i in w._bp_dyn_ids {
		w._sap_entries[i] = _pack_sap_entry(&w.bodies[did], best_ax)
	}
	slice.sort_by(w._sap_entries[:], proc(a, b: SDF_SAP_Entry) -> bool {
		return a.min_a < b.min_a
	})
	w._sap_dirty = false
}
