package engine

// Proc Catalog prefix/scope matching, MRU binary recency boost, parallel flat search, fast AC queries & grouped channel search.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "haati:engine/core"

@(private = "file")
_split_package_prefix_query :: proc(
	raw_query: string,
	pkgs:      []Proc_Catalog_Package_Info,
	alloc:     runtime.Allocator,
) -> (pkg_scope: string, member_query: string, has_scope: bool) {
	q := strings.trim_space(raw_query)
	if q == "" do return "", "", false

	sp := strings.index_any(q, " \t")
	tok0 := sp >= 0 ? q[:sp] : q
	rest := sp >= 0 ? strings.trim_space(q[sp + 1:]) : ""

	// 1. Explicit collection import path prefix containing ':' (e.g. "core:mem", "core:mem zero", "project:lib/combat")
	if strings.contains_rune(tok0, ':') {
		return tok0, rest, true
	}

	// 2. Dot-scoped alias / package name prefix (e.g. "mem.", "mem.zero", "combat.calc")
	if dot := strings.index_byte(tok0, '.'); dot > 0 {
		prefix := tok0[:dot]
		valid_ident := (prefix[0] >= 'a' && prefix[0] <= 'z') || (prefix[0] >= 'A' && prefix[0] <= 'Z') || prefix[0] == '_'
		if valid_ident {
			for i in 1 ..< len(prefix) {
				ch := prefix[i]
				if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') {
					valid_ident = false
					break
				}
			}
		}
		if valid_ident {
			matched_any := false
			for pk in pkgs {
				if strings.equal_fold(pk.alias, prefix) || strings.equal_fold(pk.package_name, prefix) {
					matched_any = true
					break
				}
			}
			if matched_any {
				after_dot := dot + 1 < len(tok0) ? tok0[dot + 1:] : ""
				if after_dot != "" && rest != "" {
					return prefix, fmt.aprintf("%s %s", after_dot, rest, allocator = alloc), true
				}
				return prefix, after_dot != "" ? after_dot : rest, true
			}
		}
	}
	return "", q, false
}

@(private = "file")
_ascii_has_prefix_fold :: #force_inline proc(s, prefix: string) -> bool {
	if len(prefix) > len(s) do return false
	for i in 0 ..< len(prefix) {
		a := s[i]
		b := prefix[i]
		if a >= 'A' && a <= 'Z' do a += 'a' - 'A'
		if b >= 'A' && b <= 'Z' do b += 'a' - 'A'
		if a != b do return false
	}
	return true
}

@(private = "file")
_pkg_matches_scope :: proc(import_path, alias, pkg_name, scope: string) -> bool {
	if scope == "" do return true
	if strings.contains_rune(scope, ':') {
		return _ascii_has_prefix_fold(import_path, scope)
	}
	return strings.equal_fold(alias, scope) || strings.equal_fold(pkg_name, scope)
}
@(private = "file")
_cat_entry_compat_pin :: proc(e: ^Proc_Catalog_Entry, f: Proc_Catalog_Search_Filter) -> int {
	if !f.has_pin_filter do return -1
	if f.pin_type == .Exec {
		if e.is_pure do return -1
		return 0
	}
	drag_pin := VG_Pin_Def{
		pin_type         = f.pin_type,
		is_array         = f.is_array,
		custom_type_name = f.custom_type,
	}
	if f.drag_from_out {
		base_in := e.is_pure ? 0 : 1
		for p, pi in e.params {
			cand_p := VG_Pin_Def{
				pin_type         = p.pin_type,
				is_array         = p.container != .Single,
				container_kind   = p.container,
				pass_mode        = p.pass_mode,
				custom_type_name = p.custom_type,
			}
			if ok, _ := vg_can_connect_pins(drag_pin, cand_p); ok || vg_are_types_autocastable(drag_pin, cand_p) {
				return base_in + pi
			}
		}
	} else {
		base_out := e.is_pure ? 0 : 1
		for r, ri in e.results {
			cand_p := VG_Pin_Def{
				pin_type         = r.pin_type,
				is_array         = r.container != .Single,
				container_kind   = r.container,
				pass_mode        = r.pass_mode,
				custom_type_name = r.custom_type,
			}
			if ok, _ := vg_can_connect_pins(cand_p, drag_pin); ok || vg_are_types_autocastable(cand_p, drag_pin) {
				return base_out + ri
			}
		}
	}
	return -1
}

@(private = "file")
_filters_match :: proc(a: Proc_Catalog_Search_Filter, act: string, b: Proc_Catalog_Search_Filter) -> bool {
	return a.source_mask == b.source_mask &&
	       a.has_pin_filter == b.has_pin_filter &&
	       a.drag_from_out == b.drag_from_out &&
	       a.pin_type == b.pin_type &&
	       a.is_array == b.is_array &&
	       a.include_types_and_consts == b.include_types_and_consts &&
	       act == b.custom_type
}

@(private = "file")
_MRU_MAX_ITEMS :: 64

@(private = "file")
_MRU_Snapshot :: struct {
	hashes: [64]u64,
	count:  int,
}

@(private = "file")
_mru_hash_key :: proc(import_alias, name: string) -> u64 {
	h: u64 = 14695981039346656037
	if import_alias != "" {
		for i in 0 ..< len(import_alias) {
			h = (h ~ u64(import_alias[i])) * 1099511628211
		}
		h = (h ~ u64('.')) * 1099511628211
	}
	for i in 0 ..< len(name) {
		h = (h ~ u64(name[i])) * 1099511628211
	}
	return h
}

@(private = "file")
_mru_hash_full :: proc(key: string) -> u64 {
	h: u64 = 14695981039346656037
	for i in 0 ..< len(key) {
		h = (h ~ u64(key[i])) * 1099511628211
	}
	return h
}

@(private = "file")
_MRU_BIN_MAGIC :: "HTMRU001"

proc_catalog_mru_encode_binary :: proc(keys: []string, alloc := context.temp_allocator) -> []u8 {
	count := min(len(keys), _MRU_MAX_ITEMS)
	total := 8 + 4
	for i in 0 ..< count {
		n := min(len(keys[i]), int(max(u16)))
		total += 2 + n
	}
	buf := make([]u8, total, alloc)
	copy(buf[0:8], _MRU_BIN_MAGIC)
	cnt := u32(count)
	buf[8]  = u8(cnt & 0xff)
	buf[9]  = u8((cnt >> 8) & 0xff)
	buf[10] = u8((cnt >> 16) & 0xff)
	buf[11] = u8((cnt >> 24) & 0xff)
	off := 12
	for i in 0 ..< count {
		s := keys[i]
		n := min(len(s), int(max(u16)))
		buf[off]     = u8(n & 0xff)
		buf[off + 1] = u8((n >> 8) & 0xff)
		off += 2
		if n > 0 {
			copy(buf[off:off + n], s[:n])
			off += n
		}
	}
	return buf
}

proc_catalog_mru_decode_binary :: proc(raw: []u8, alloc := context.temp_allocator) -> (keys: [dynamic]string, ok: bool) {
	if len(raw) < 12 || string(raw[0:8]) != _MRU_BIN_MAGIC do return nil, false
	count := int(u32(raw[8]) | (u32(raw[9]) << 8) | (u32(raw[10]) << 16) | (u32(raw[11]) << 24))
	if count < 0 || count > _MRU_MAX_ITEMS do return nil, false
	keys = make([dynamic]string, 0, count, alloc)
	off := 12
	for _ in 0 ..< count {
		if off + 2 > len(raw) {
			for s in keys do delete(s, alloc)
			delete(keys)
			return nil, false
		}
		slen := int(u16(raw[off]) | (u16(raw[off + 1]) << 8))
		off += 2
		if off + slen > len(raw) {
			for s in keys do delete(s, alloc)
			delete(keys)
			return nil, false
		}
		it := string(raw[off:off + slen])
		off += slen
		if it == "" || len(keys) >= _MRU_MAX_ITEMS do continue
		append(&keys, strings.clone(it, alloc))
	}
	return keys, true
}

@(private = "package")
_mru_ensure_loaded_bg :: proc() {
	sync.mutex_lock(&_cat.mru_mu)
	if _cat.mru_loaded {
		sync.mutex_unlock(&_cat.mru_mu)
		return
	}
	_cat.mru_loaded = true
	sync.mutex_unlock(&_cat.mru_mu)

	path := engine_file_path("UserSettings/bp_mru.bin", context.temp_allocator)
	if path == "" || !os.exists(path) do return
	raw, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return
	def_alloc := runtime.default_allocator()
	decoded, ok := proc_catalog_mru_decode_binary(raw, def_alloc)
	if !ok do return

	sync.mutex_lock(&_cat.mru_mu)
	if len(_cat.mru_keys) == 0 {
		if _cat.mru_keys != nil do delete(_cat.mru_keys)
		_cat.mru_keys = decoded
	} else {
		for s in decoded do delete(s, def_alloc)
		delete(decoded)
	}
	sync.mutex_unlock(&_cat.mru_mu)
}

@(private = "file")
_mru_snapshot :: proc() -> _MRU_Snapshot {
	snap: _MRU_Snapshot
	sync.mutex_lock(&_cat.mru_mu)
	n := min(len(_cat.mru_keys), _MRU_MAX_ITEMS)
	for i in 0 ..< n {
		snap.hashes[i] = _mru_hash_full(_cat.mru_keys[i])
	}
	snap.count = n
	sync.mutex_unlock(&_cat.mru_mu)
	return snap
}

@(private = "file")
_mru_boost_from_snapshot :: #force_inline proc(snap: ^_MRU_Snapshot, import_alias, name: string) -> int {
	if snap == nil || snap.count == 0 do return 0
	h := _mru_hash_key(import_alias, name)
	for i in 0 ..< snap.count {
		if snap.hashes[i] == h {
			return max(64 - i * 2, 10)
		}
	}
	return 0
}

// Records a spawned Blueprint catalog procedure in the MRU ranking list and
// persists `UserSettings/bp_mru.bin` asynchronously via `async_io_write_file`.
proc_catalog_record_mru :: proc(import_alias, name: string, persist := true) {
	if name == "" do return
	key := import_alias != "" ? fmt.tprintf("%s.%s", import_alias, name) : name
	def_alloc := runtime.default_allocator()

	payload: []u8 = nil
	sync.mutex_lock(&_cat.mru_mu)
	if _cat.mru_keys == nil {
		_cat.mru_keys = make([dynamic]string, 0, _MRU_MAX_ITEMS, def_alloc)
	}
	// Remove existing entry if present
	for existing, idx in _cat.mru_keys {
		if existing == key {
			delete(existing, def_alloc)
			ordered_remove(&_cat.mru_keys, idx)
			break
		}
	}
	// Insert at front (rank 0 = most recent)
	if len(_cat.mru_keys) >= _MRU_MAX_ITEMS {
		last := pop(&_cat.mru_keys)
		if last != "" do delete(last, def_alloc)
	}
	inject_at(&_cat.mru_keys, 0, strings.clone(key, def_alloc))
	if persist {
		payload = proc_catalog_mru_encode_binary(_cat.mru_keys[:], context.temp_allocator)
	}
	sync.mutex_unlock(&_cat.mru_mu)

	if persist && len(payload) > 0 {
		path := engine_file_path("UserSettings/bp_mru.bin", context.temp_allocator)
		if path != "" {
			_ = async_io_write_file(path, payload, ensure_dir = true, atomic = true)
		}
	}
}

// Clears in-memory MRU boost state (for deterministic tests).
proc_catalog_clear_mru :: proc() {
	def_alloc := runtime.default_allocator()
	sync.mutex_lock(&_cat.mru_mu)
	for s in _cat.mru_keys {
		if s != "" do delete(s, def_alloc)
	}
	clear(&_cat.mru_keys)
	_cat.mru_loaded = true
	sync.mutex_unlock(&_cat.mru_mu)
}

// Soft developer-intent score boost applied ONLY to live Haati (`Hot_API` / `Engine` / `Plugin`)
// catalog entries. Never fabricates nodes and never touches Odin stdlib.
@(private = "file")
_intent_boost_score :: proc(q_lower: string, e: ^Proc_Catalog_Entry) -> int {
	if q_lower == "" || e == nil do return 0
	if e.source == .Stdlib || e.source == .Project do return 0

	is_hot := e.source == .Hot_API || e.import_alias == "hot"
	if strings.contains(q_lower, "print") || strings.contains(q_lower, "debug text") || strings.contains(q_lower, "screen text") {
		if is_hot {
			wants_3d := strings.contains(q_lower, "3d") || strings.contains(q_lower, "world")
			switch e.name {
			case "print":    return wants_3d ? 210 : 280
			case "print_3d": return wants_3d ? 300 : 230
			case "printf":   return 200
			case "log_info": return 170
			}
		}
	}
	if strings.contains(q_lower, "log") && is_hot {
		if e.name == "log_info" do return 240
		if e.name == "print"    do return 160
	}
	if strings.contains(q_lower, "bind") || strings.contains(q_lower, "input") || strings.contains(q_lower, "keybind") {
		if is_hot {
			switch e.name {
			case "bind_input":     return 260
			case "bind_inputs":    return 250
			case "bind_move":      return 240
			case "bind_look":      return 230
			case "bind_debug_key": return 210
			case "bind_on_hit":    return 200
			case "bind_on_overlap":return 200
			case "bind_on_event":  return 200
			case "unbind_input":   return 140
			}
		} else if e.import_alias == "input_manager" {
			return 120
		}
	}
	if strings.contains(q_lower, "spawn") || strings.contains(q_lower, "instantiate") {
		if is_hot {
			if e.import_alias == "hot" && e.name == "spawn_prefab"  do return 260
			if e.import_alias == "vfx" && e.name == "emitter_spawn" do return 210
		}
	}
	if strings.contains(q_lower, "destroy") || strings.contains(q_lower, "despawn") || strings.contains(q_lower, "delete entity") {
		if is_hot && e.import_alias == "hot" && e.name == "destroy_entity" do return 260
	}
	if strings.contains(q_lower, "raycast") || strings.contains(q_lower, "line trace") || strings.contains(q_lower, "trace") {
		if is_hot && e.import_alias == "phys" && e.name == "raycast" do return 280
	}
	if strings.contains(q_lower, "overlap") && is_hot && e.import_alias == "phys" && e.name == "overlap_sphere" {
		return 240
	}
	if (strings.contains(q_lower, "impulse") || strings.contains(q_lower, "add force")) && is_hot && e.import_alias == "phys" && e.name == "add_impulse" {
		return 240
	}
	if strings.contains(q_lower, "jump") && is_hot && e.import_alias == "move" && e.name == "step_jump_timers" {
		return 260
	}
	if strings.contains(q_lower, "move") && is_hot && e.import_alias == "move" && e.name == "collide_and_slide" {
		return 210
	}
	if strings.contains(q_lower, "sound") || strings.contains(q_lower, "audio") {
		if is_hot && e.import_alias == "audio" {
			if e.name == "play_spatial_3d" do return 260
			if e.name == "set_bus_send"    do return 170
		}
	}
	if strings.contains(q_lower, "vfx") || strings.contains(q_lower, "particle") {
		if is_hot && e.import_alias == "vfx" {
			if e.name == "emitter_spawn" do return 240
			if e.name == "emit_burst"    do return 220
		}
	}
	if strings.contains(q_lower, "csg") || strings.contains(q_lower, "carve") || strings.contains(q_lower, "stamp") {
		if is_hot && e.import_alias == "csg" {
			if e.name == "mesh_stamp"        do return 250
			if e.name == "mesh_stamp_impact" do return 230
			if e.name == "slice_entity"      do return 200
		}
	}
	return 0
}

@(private = "file")
_Search_Cand :: struct {
	idx:    int,
	score:  int,
	compat: int,
}

@(private = "file")
_Bucket_Search_Task :: struct {
	bank:       ^_Catalog_Bank,
	indices:    []int,
	f:          Proc_Catalog_Search_Filter,
	pq:         ^Prepared_Search_Query,
	pkg_scope:  string,
	has_scope:  bool,
	mru:        ^_MRU_Snapshot,
	seq:        u64,
	cands:      [dynamic]_Search_Cand,
	aborted:    bool,
	_pad:       [64]u8, // avoid cross-core false sharing
}

@(private = "file")
_score_catalog_entry :: #force_inline proc(
	e:         ^Proc_Catalog_Entry,
	pk:        ^Proc_Catalog_Package_Info,
	pq:        ^Prepared_Search_Query,
	mru:       ^_MRU_Snapshot,
) -> (score: int, matched: bool) {
	sc := 100
	if pq != nil && pq.term_count > 0 {
		concepts := pk != nil ? pk.concept_tags : ""
		rank := search_rank_fields(pq, false, e.name, e.import_alias, e.import_path, e.category, e.sig, e.doc, concepts)
		intent := _intent_boost_score(pq.raw_lower, e)
		if rank == 0 && intent == 0 do return 0, false
		sc = rank * 25 + intent
	}
	sc += _mru_boost_from_snapshot(mru, e.import_alias, e.name)
	switch e.source {
	case .Hot_API: sc += 12
	case .Project: sc += 10
	case .Engine:  sc += 4
	case .Plugin:  sc += 3
	case .Stdlib:
	}
	if pk != nil {
		if pk.is_library {
			sc += 18
		} else if pk.is_pinned {
			sc += 12
		}
		if pk.is_deprioritized {
			sc -= 15
		}
	}
	return sc, true
}

@(private = "file")
_bucket_search_worker :: proc(user_data: rawptr) {
	t := (^_Bucket_Search_Task)(user_data)
	if t == nil || t.bank == nil || len(t.indices) == 0 do return

	bank      := t.bank
	f         := t.f
	pq        := t.pq
	pkg_scope := t.pkg_scope
	has_scope := t.has_scope
	mru       := t.mru
	seq       := t.seq

	for ci, step in t.indices {
		if (step & 63) == 63 && intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != seq {
			t.aborted = true
			return
		}
		if ci < 0 || ci >= len(bank.entries) do continue
		e := &bank.entries[ci]
		if !f.include_types_and_consts && e.kind != .Procedure && e.kind != .Proc_Group do continue
		if f.source_mask != {} && !(e.source in f.source_mask) do continue
		if has_scope && !_pkg_matches_scope(e.import_path, e.import_alias, e.package_name, pkg_scope) do continue
		compat := -1
		if f.has_pin_filter {
			compat = _cat_entry_compat_pin(e, f)
			if compat < 0 do continue
		}
		pk := _find_pkg_info_sorted(bank.packages, e.import_path)
		sc, ok_m := _score_catalog_entry(e, pk, pq, mru)
		if !ok_m do continue
		append(&t.cands, _Search_Cand{idx = ci, score = sc, compat = compat})
	}
}

@(private = "file")
_Search_Job_Args :: struct {
	seq:         u64,
	query:       string,
	filter:      Proc_Catalog_Search_Filter,
	filter_ct:   string,
	max_results: int,
}

@(private = "file")
_run_search_job :: proc(user_data: rawptr) {
	args := (^_Search_Job_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			if args.query != ""     do delete(args.query, def_alloc)
			if args.filter_ct != "" do delete(args.filter_ct, def_alloc)
			free(args, def_alloc)
		}
		intrinsics.atomic_add_explicit(&_cat.active_searches, -1, .Acq_Rel)
	}
	if args == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return

	// Bail immediately if user already typed a newer query
	if intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq do return

	// Prepare query in a job-local arena so sibling workers never touch thread-local temp memory
	q_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&q_arena, def_alloc, def_alloc)
	defer mem.dynamic_arena_destroy(&q_arena)
	qa := mem.dynamic_arena_allocator(&q_arena)

	f := args.filter
	f.custom_type = args.filter_ct
	max_out := clamp(args.max_results > 0 ? args.max_results : 64, 1, 512)
	mru_snap := _mru_snapshot()

	// Read active bank under shared lock and fan out all 3 buckets in parallel
	sync.rw_mutex_shared_lock(&_cat.mu)
	bank := _cat.bank
	if bank == nil {
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return
	}

	pkg_scope, member_q, has_scope := _split_package_prefix_query(args.query, bank.packages, qa)
	pq := prepare_search_query(member_q, qa)

	// Check per-bucket incremental narrowing against previously published matches
	narrow_idx: [PROC_CATALOG_BUCKET_COUNT][]int
	sync.mutex_lock(&_cat.search_mu)
	old_had_scope_sep := strings.contains_any(_cat.published.query, ".:")
	new_had_scope_sep := strings.contains_any(args.query, ".:")
	can_narrow := _cat.published.catalog_gen == bank.gen &&
	              old_had_scope_sep == new_had_scope_sep &&
	              _filters_match(_cat.published.filter, _cat.published.filter_ct, f) &&
	              can_narrow_search_query(_cat.published.query, args.query)
	if can_narrow {
		for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
			if len(_cat.published.bucket_all_matches[b]) > 0 {
				narrow_idx[b] = make([]int, len(_cat.published.bucket_all_matches[b]), qa)
				copy(narrow_idx[b], _cat.published.bucket_all_matches[b])
			}
		}
	}
	sync.mutex_unlock(&_cat.search_mu)

	btasks: [PROC_CATALOG_BUCKET_COUNT]_Bucket_Search_Task
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		src_indices := narrow_idx[b] != nil ? narrow_idx[b] : bank.bucket_indices[b]
		btasks[b] = _Bucket_Search_Task{
			bank      = bank,
			indices   = src_indices,
			f         = f,
			pq        = &pq,
			pkg_scope = pkg_scope,
			has_scope = has_scope,
			mru       = &mru_snap,
			seq       = args.seq,
			cands     = make([dynamic]_Search_Cand, 0, min(len(src_indices), 128), def_alloc),
		}
	}
	defer {
		for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
			if btasks[b].cands != nil do delete(btasks[b].cands)
		}
	}

	// Fan out buckets 1 (Odin) and 2 (Project) in parallel while bucket 0 (Haati) runs on this worker.
	bfence: core.Job_Fence
	for b in 1 ..< PROC_CATALOG_BUCKET_COUNT {
		if len(btasks[b].indices) > 0 {
			core.job_dispatch(_bucket_search_worker, &btasks[b], &bfence, lane = .Frame)
		}
	}
	_bucket_search_worker(&btasks[0])
	core.job_wait(&bfence, assist_bg = false)

	aborted := btasks[0].aborted || btasks[1].aborted || btasks[2].aborted
	if aborted || intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) != args.seq {
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return
	}

	bucket_hits_buf:   [PROC_CATALOG_BUCKET_COUNT][]Proc_Catalog_View_Hit
	bucket_totals:     [PROC_CATALOG_BUCKET_COUNT]int
	bucket_all_buf:    [PROC_CATALOG_BUCKET_COUNT][]int
	merged_cands := make([dynamic]_Search_Cand, 0, min(max_out * 3, 256), qa)

	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		cands := btasks[b].cands[:]
		slice.sort_by(cands, proc(a, b: _Search_Cand) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})
		bucket_totals[b] = len(cands)
		keep_b := min(len(cands), max_out)
		if keep_b > 0 {
			bucket_hits_buf[b] = make([]Proc_Catalog_View_Hit, keep_b, def_alloc)
			for hi in 0 ..< keep_b {
				c := cands[hi]
				bucket_hits_buf[b][hi] = Proc_Catalog_View_Hit{
					entry      = _clone_cat_entry(bank.entries[c.idx], def_alloc),
					score      = c.score,
					compat_pin = c.compat,
				}
				append(&merged_cands, c)
			}
		}
		if len(cands) > 0 && len(cands) <= 1024 {
			bucket_all_buf[b] = make([]int, len(cands), def_alloc)
			for c, ci in cands do bucket_all_buf[b][ci] = c.idx
		}
	}

	slice.sort_by(merged_cands[:], proc(a, b: _Search_Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.idx < b.idx
	})
	keep_all := min(len(merged_cands), max_out)
	hits_buf: []Proc_Catalog_View_Hit = nil
	if keep_all > 0 {
		hits_buf = make([]Proc_Catalog_View_Hit, keep_all, def_alloc)
		for hi in 0 ..< keep_all {
			c := merged_cands[hi]
			hits_buf[hi] = Proc_Catalog_View_Hit{
				entry      = _clone_cat_entry(bank.entries[c.idx], def_alloc),
				score      = c.score,
				compat_pin = c.compat,
			}
		}
	}
	bank_gen := bank.gen
	sync.rw_mutex_shared_unlock(&_cat.mu)

	// Publish only if this job is still the latest requested sequence
	sync.mutex_lock(&_cat.search_mu)
	if intrinsics.atomic_load_explicit(&_cat.search_seq, .Acquire) == args.seq && !intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		_destroy_published_search(&_cat.published)
		_cat.published = _Published_Search{
			query                = _clone_cat_str(args.query, def_alloc),
			filter               = args.filter,
			filter_ct            = _clone_cat_str(args.filter_ct, def_alloc),
			catalog_gen          = bank_gen,
			search_seq           = args.seq,
			max_results          = max_out,
			hits                 = hits_buf,
			bucket_hits          = bucket_hits_buf,
			bucket_total_matches = bucket_totals,
			bucket_all_matches   = bucket_all_buf,
		}
		sync.mutex_unlock(&_cat.search_mu)
		return
	}
	sync.mutex_unlock(&_cat.search_mu)

	for &h in hits_buf do proc_catalog_destroy_entry(&h.entry, def_alloc)
	if hits_buf != nil do delete(hits_buf, def_alloc)
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		for &h in bucket_hits_buf[b] do proc_catalog_destroy_entry(&h.entry, def_alloc)
		if bucket_hits_buf[b] != nil do delete(bucket_hits_buf[b], def_alloc)
		if bucket_all_buf[b] != nil  do delete(bucket_all_buf[b], def_alloc)
	}
}

// Non-blocking async search trigger. Safe to call every keystroke from UI.
proc_catalog_search_request :: proc(
	query:       string,
	filter:      Proc_Catalog_Search_Filter = {},
	max_results: int = 64,
) -> u64 {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init()
	}
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return 0

	def_alloc := runtime.default_allocator()
	seq := intrinsics.atomic_add_explicit(&_cat.search_seq, 1, .Acq_Rel) + 1
	intrinsics.atomic_add_explicit(&_cat.active_searches, 1, .Acq_Rel)

	args := new(_Search_Job_Args, def_alloc)
	args.seq         = seq
	args.query       = _clone_cat_str(query, def_alloc)
	args.filter      = filter
	args.filter.custom_type = ""
	args.filter_ct   = _clone_cat_str(filter.custom_type, def_alloc)
	args.max_results = max_results > 0 ? max_results : 64
	core.job_dispatch(_run_search_job, args, &_cat.search_fence, lane = .Frame)
	return seq
}

// Non-blocking snapshot of the latest published async search results.
proc_catalog_search_snapshot :: proc(allocator := context.temp_allocator) -> Proc_Catalog_Snapshot_View {
	view: Proc_Catalog_Snapshot_View
	sync.rw_mutex_shared_lock(&_cat.mu)
	view.indexing      = _cat.indexing
	view.total_entries = _cat.bank != nil ? len(_cat.bank.entries) : 0
	view.catalog_gen   = _cat.bank != nil ? _cat.bank.gen : 0
	sync.rw_mutex_shared_unlock(&_cat.mu)

	sync.mutex_lock(&_cat.search_mu)
	view.query      = _clone_cat_str(_cat.published.query, allocator)
	view.search_seq = _cat.published.search_seq
	view.searching  = intrinsics.atomic_load_explicit(&_cat.active_searches, .Acquire) > 0
	view.bucket_total_matches = _cat.published.bucket_total_matches
	if len(_cat.published.hits) > 0 {
		view.hits = make([]Proc_Catalog_View_Hit, len(_cat.published.hits), allocator)
		for h, i in _cat.published.hits {
			view.hits[i] = Proc_Catalog_View_Hit{
				entry      = _clone_cat_entry(h.entry, allocator),
				score      = h.score,
				compat_pin = h.compat_pin,
			}
		}
	}
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		if len(_cat.published.bucket_hits[b]) > 0 {
			view.bucket_hits[b] = make([]Proc_Catalog_View_Hit, len(_cat.published.bucket_hits[b]), allocator)
			for h, i in _cat.published.bucket_hits[b] {
				view.bucket_hits[b][i] = Proc_Catalog_View_Hit{
					entry      = _clone_cat_entry(h.entry, allocator),
					score      = h.score,
					compat_pin = h.compat_pin,
				}
			}
		}
	}
	sync.mutex_unlock(&_cat.search_mu)
	return view
}

// Deterministic synchronous search helper (used by unit/adversarial tests or direct lookups).
proc_catalog_search_sync :: proc(
	query:       string,
	filter:      Proc_Catalog_Search_Filter = {},
	max_results: int = 64,
	allocator := context.temp_allocator,
) -> Proc_Catalog_Snapshot_View {
	_ = proc_catalog_search_request(query, filter, max_results)
	core.job_wait(&_cat.search_fence, assist_bg = false)
	return proc_catalog_search_snapshot(allocator)
}

proc_catalog_find_entry :: proc(
	import_path: string,
	proc_name:   string,
	allocator := context.temp_allocator,
) -> (entry: Proc_Catalog_Entry, ok: bool) {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init()
	}
	return proc_catalog_find_entry_readonly(import_path, proc_name, allocator)
}

// Side-effect-free lookup: queries the live catalog if already initialized, or falls back
// directly to the zero-alloc static `BP_STATIC_HOT_API_CATALOG` without spawning threads or
// mutating global heap state (safe for AST lifters and Leak-Checked unit tests!).
proc_catalog_find_entry_readonly :: proc(
	import_path: string,
	proc_name:   string,
	allocator := context.temp_allocator,
) -> (entry: Proc_Catalog_Entry, ok: bool) {
	if proc_name == "" do return {}, false
	if intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		sync.rw_mutex_shared_lock(&_cat.mu)
		defer sync.rw_mutex_shared_unlock(&_cat.mu)
		if _cat.bank != nil {
			if import_path != "" && strings.contains_rune(import_path, ':') {
				if idxs, found := _cat.bank.pkg_entry_indices[import_path]; found {
					for ci in idxs {
						if ci >= 0 && ci < len(_cat.bank.entries) {
							e := _cat.bank.entries[ci]
							if e.name == proc_name {
								return _clone_cat_entry(e, allocator), true
							}
						}
					}
				}
				return {}, false
			}
			for e in _cat.bank.entries {
				if e.name == proc_name && (import_path == "" || e.import_path == import_path || e.import_alias == import_path) {
					return _clone_cat_entry(e, allocator), true
				}
			}
			return {}, false
		}
	}

	// Uninitialized fallback: resolve directly from static `BP_STATIC_HOT_API_CATALOG`
	// across all 6 L0 gameplay API packages (`hot_api`, `move`, `phys`, `csg`, `vfx`, `audio`).
	for st in BP_STATIC_HOT_API_CATALOG {
		if st.name != proc_name do continue
		eff_imp := st.import_path  != "" ? st.import_path  : "haati:engine/hot_api"
		eff_al  := st.import_alias != "" ? st.import_alias : "hot"
		eff_pkg := st.package_name != "" ? st.package_name : "hot_api"
		eff_cat := st.category     != "" ? st.category     : "Hot API"
		if import_path != "" && import_path != eff_imp && import_path != eff_al && import_path != eff_pkg {
			continue
		}
		params: []Proc_Catalog_Param
		if st.param_count > 0 {
			st_params := BP_STATIC_HOT_API_PARAMS[int(st.param_start) : int(st.param_start) + int(st.param_count)]
			params = make([]Proc_Catalog_Param, len(st_params), allocator)
			for sp, pi in st_params {
				params[pi] = Proc_Catalog_Param{
					name          = _clone_cat_str(sp.name, allocator),
					pin_type      = sp.pin_type,
					odin_type     = _clone_cat_str(sp.odin_type, allocator),
					custom_type   = _clone_cat_str(sp.custom_type, allocator),
					enum_variants = _clone_cat_str(sp.enum_variants, allocator),
					pass_mode     = sp.pass_mode,
					container     = sp.container,
					default_bool  = sp.default_bool,
					default_int   = sp.default_int,
					default_u64   = sp.default_u64,
					default_f32   = sp.default_f32,
					default_vec3  = sp.default_vec3,
					default_vec4  = sp.default_vec4,
					default_str   = _clone_cat_str(sp.default_str, allocator),
				}
			}
		}
		results: []Proc_Catalog_Param
		if st.result_count > 0 {
			st_results := BP_STATIC_HOT_API_PARAMS[int(st.result_start) : int(st.result_start) + int(st.result_count)]
			results = make([]Proc_Catalog_Param, len(st_results), allocator)
			for sr, ri in st_results {
				results[ri] = Proc_Catalog_Param{
					name          = _clone_cat_str(sr.name, allocator),
					pin_type      = sr.pin_type,
					odin_type     = _clone_cat_str(sr.odin_type, allocator),
					custom_type   = _clone_cat_str(sr.custom_type, allocator),
					enum_variants = _clone_cat_str(sr.enum_variants, allocator),
					pass_mode     = sr.pass_mode,
					container     = sr.container,
				}
			}
		}
		return Proc_Catalog_Entry{
			name         = _clone_cat_str(st.name, allocator),
			import_alias = _clone_cat_str(eff_al, allocator),
			import_path  = _clone_cat_str(eff_imp, allocator),
			package_name = _clone_cat_str(eff_pkg, allocator),
			category     = _clone_cat_str(eff_cat, allocator),
			kind         = .Procedure,
			source       = .Hot_API,
			rel_file     = _clone_cat_str(st.rel_file, allocator),
			line         = st.line,
			doc          = _clone_cat_str(st.doc, allocator),
			sig          = _clone_cat_str(st.sig, allocator),
			is_pure      = st.is_pure,
			params       = params,
			results      = results,
		}, true
	}
	return {}, false
}

// Resolves any Odin import path (`haati:*`, `core:*`, `base:*`, `vendor:*`, `project:*`,
// or relative `"../lib"`) to its live directory on disk using the Proc_Catalog bank and
// engine/Odin/project roots — works even before background indexing finishes.
proc_catalog_resolve_import_dir :: proc(
	import_path:     string,
	current_pkg_dir: string = "",
	allocator := context.temp_allocator,
) -> (dir_path: string, ok: bool) {
	imp := strings.trim_space(import_path)
	if imp == "" do return "", false

	odin_r_snap := ""
	proj_r_snap := ""
	if intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		sync.rw_mutex_shared_lock(&_cat.mu)
		if _cat.bank != nil {
			for pk in _cat.bank.packages {
				if pk.import_path == imp && pk.dir_path != "" {
					cand := strings.clone(pk.dir_path, context.temp_allocator)
					sync.rw_mutex_shared_unlock(&_cat.mu)
					if os.is_dir(cand) {
						return strings.clone(cand, allocator), true
					}
					// Fall through to root-based resolution if cached dir moved
					sync.rw_mutex_shared_lock(&_cat.mu)
					break
				}
			}
			if _cat.bank.odin_root_used != "" do odin_r_snap = strings.clone(_cat.bank.odin_root_used, context.temp_allocator)
			if _cat.bank.project_root != ""   do proj_r_snap = strings.clone(_cat.bank.project_root, context.temp_allocator)
		}
		if proj_r_snap == "" && _cat.project_override != "" {
			proj_r_snap = strings.clone(_cat.project_override, context.temp_allocator)
		}
		sync.rw_mutex_shared_unlock(&_cat.mu)
	}

	if proj_r_snap == "" {
		proj_r_snap = active_project_root()
	}
	if odin_r_snap == "" {
		if r, rok := resolve_odin_root(context.temp_allocator); rok {
			odin_r_snap = r
		}
	}

	cand := ""
	if colon := strings.index_byte(imp, ':'); colon > 0 {
		coll := imp[:colon]
		rest := strings.trim_left(imp[colon + 1:], "/\\")
		switch coll {
		case "haati":
			eng_r := engine_root(context.temp_allocator)
			if eng_r != "" {
				if rest != "" {
					cand, _ = filepath.join({eng_r, "haati", rest}, context.temp_allocator)
				} else {
					cand, _ = filepath.join({eng_r, "haati"}, context.temp_allocator)
				}
			}
		case "core", "base", "vendor":
			if odin_r_snap != "" {
				if rest != "" {
					cand, _ = filepath.join({odin_r_snap, coll, rest}, context.temp_allocator)
				} else {
					cand, _ = filepath.join({odin_r_snap, coll}, context.temp_allocator)
				}
			}
		case "project":
			if proj_r_snap != "" {
				if rest != "" {
					cand, _ = filepath.join({proj_r_snap, rest}, context.temp_allocator)
				} else {
					cand = proj_r_snap
				}
			}
		}
	} else if current_pkg_dir != "" {
		cand, _ = filepath.join({current_pkg_dir, imp}, context.temp_allocator)
	}

	if cand != "" && os.is_dir(cand) {
		if cleaned, err := filepath.clean(cand, allocator); err == nil {
			return cleaned, true
		}
		return strings.clone(cand, allocator), true
	}
	return "", false
}

// Resolves a `Proc_Catalog_Entry`'s `(import_path, rel_file, source)` to its real `.odin` file on disk.
proc_catalog_resolve_entry_file :: proc(
	import_path:     string,
	rel_file:        string,
	source:          Proc_Catalog_Source,
	current_pkg_dir: string = "",
	allocator := context.temp_allocator,
) -> (abs_path: string, ok: bool) {
	rel := strings.trim_space(rel_file)
	if rel != "" && os.exists(rel) && !os.is_dir(rel) {
		if cleaned, err := filepath.clean(rel, allocator); err == nil {
			return cleaned, true
		}
		return strings.clone(rel, allocator), true
	}

	if dir, dir_ok := proc_catalog_resolve_import_dir(import_path, current_pkg_dir, context.temp_allocator); dir_ok {
		if rel != "" {
			if joined, err := filepath.join({dir, filepath.base(rel)}, context.temp_allocator); err == nil && os.exists(joined) && !os.is_dir(joined) {
				if cleaned, cerr := filepath.clean(joined, allocator); cerr == nil {
					return cleaned, true
				}
				return strings.clone(joined, allocator), true
			}
		}
	}

	if rel != "" {
		rel_trim := strings.trim_left(rel, "/\\")
		base_dir := ""
		switch source {
		case .Hot_API, .Engine, .Plugin:
			base_dir = engine_root(context.temp_allocator)
		case .Stdlib:
			if r, rok := resolve_odin_root(context.temp_allocator); rok {
				base_dir = r
			}
		case .Project:
			sync.rw_mutex_shared_lock(&_cat.mu)
			if _cat.bank != nil && _cat.bank.project_root != "" {
				base_dir = strings.clone(_cat.bank.project_root, context.temp_allocator)
			} else if _cat.project_override != "" {
				base_dir = strings.clone(_cat.project_override, context.temp_allocator)
			}
			sync.rw_mutex_shared_unlock(&_cat.mu)
			if base_dir == "" {
				base_dir = active_project_root()
			}
		}
		if base_dir != "" {
			if joined, err := filepath.join({base_dir, rel_trim}, context.temp_allocator); err == nil && os.exists(joined) && !os.is_dir(joined) {
				if cleaned, cerr := filepath.clean(joined, allocator); cerr == nil {
					return cleaned, true
				}
				return strings.clone(joined, allocator), true
			}
		}
	}

	if import_path == "haati:engine/hot_api" {
		if eng_r := engine_root(context.temp_allocator); eng_r != "" {
			if joined, err := filepath.join({eng_r, "haati", "engine", "hot_api", "hot_api.odin"}, context.temp_allocator); err == nil && os.exists(joined) {
				if cleaned, cerr := filepath.clean(joined, allocator); cerr == nil {
					return cleaned, true
				}
				return strings.clone(joined, allocator), true
			}
		}
	}
	return "", false
}

// Lightweight package alias hit for low-latency autocomplete without deep-cloning 350+ packages.
Proc_Catalog_Package_Alias :: struct {
	alias:       string,
	import_path: string,
	source:      Proc_Catalog_Source,
}

// Lightweight procedure hit for low-latency bare-word autocomplete (omits params/results slices).
Proc_Catalog_AC_Proc :: struct {
	name:         string,
	sig:          string,
	doc:          string,
	import_path:  string,
	package_name: string,
	alias:        string,
	dir_path:     string,
	source:       Proc_Catalog_Source,
	is_library:   bool,
	is_pinned:    bool,
}

@(private = "file")
_ascii_to_lower :: #force_inline proc(c: u8) -> u8 {
	return (c >= 'A' && c <= 'Z') ? (c + ('a' - 'A')) : c
}

@(private = "file")
_ascii_is_subseq_fold :: #force_inline proc(needle, hay: string) -> bool {
	if len(needle) == 0 do return true
	if len(needle) > len(hay) do return false
	ni := 0
	for hi in 0 ..< len(hay) {
		if _ascii_to_lower(hay[hi]) == _ascii_to_lower(needle[ni]) {
			ni += 1
			if ni == len(needle) do return true
		}
	}
	return false
}

@(private = "file")
_ascii_is_subseq_pair_fold :: #force_inline proc(needle, a, b: string) -> bool {
	if len(needle) == 0 do return true
	if len(needle) > len(a) + 1 + len(b) do return false
	ni := 0
	for i in 0 ..< len(a) {
		if _ascii_to_lower(a[i]) == _ascii_to_lower(needle[ni]) {
			ni += 1
			if ni == len(needle) do return true
		}
	}
	if needle[ni] == '.' {
		ni += 1
		if ni == len(needle) do return true
	}
	for i in 0 ..< len(b) {
		if _ascii_to_lower(b[i]) == _ascii_to_lower(needle[ni]) {
			ni += 1
			if ni == len(needle) do return true
		}
	}
	return false
}

@(private = "file")
_ascii_contains_fold :: #force_inline proc(hay, needle: string) -> bool {
	if len(needle) == 0 do return true
	if len(needle) > len(hay) do return false
	first := _ascii_to_lower(needle[0])
	limit := len(hay) - len(needle)
	for i := 0; i <= limit; i += 1 {
		if _ascii_to_lower(hay[i]) != first do continue
		ok := true
		for j in 1 ..< len(needle) {
			if _ascii_to_lower(hay[i + j]) != _ascii_to_lower(needle[j]) {
				ok = false
				break
			}
		}
		if ok do return true
	}
	return false
}

// Fast, zero-full-clone package alias match for keystroke autocomplete.
proc_catalog_match_package_aliases :: proc(
	prefix: string,
	allocator := context.temp_allocator,
) -> []Proc_Catalog_Package_Alias {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil || len(_cat.bank.packages) == 0 do return nil

	out := make([dynamic]Proc_Catalog_Package_Alias, 0, 16, allocator)
	for pk in _cat.bank.packages {
		if pk.alias == "" do continue
		if prefix != "" && !_ascii_is_subseq_fold(prefix, pk.alias) do continue
		append(&out, Proc_Catalog_Package_Alias{
			alias       = _clone_cat_str(pk.alias, allocator),
			import_path = _clone_cat_str(pk.import_path, allocator),
			source      = pk.source,
		})
	}
	return out[:]
}

// Fast O(1)-indexed bare-word procedure query across `haati:engine/hot_api`, Project Libraries,
// and per-project Pinned Packages (never scans non-pinned stdlib, never deep-clones params).
proc_catalog_query_ac_procs :: proc(
	prefix: string,
	allocator := context.temp_allocator,
) -> []Proc_Catalog_AC_Proc {
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil || len(_cat.bank.packages) == 0 do return nil

	out := make([dynamic]Proc_Catalog_AC_Proc, 0, 64, allocator)
	check_doc := len(prefix) >= 3
	for pk in _cat.bank.packages {
		if pk.import_path == "" do continue
		is_hot := pk.source == .Hot_API
		if !is_hot && !pk.is_library && !pk.is_pinned do continue

		idxs, has_idxs := _cat.bank.pkg_entry_indices[pk.import_path]
		if !has_idxs || len(idxs) == 0 do continue

		// Lazily clone package metadata strings ONCE per matching package
		cloned_pkg := false
		c_imp, c_pname, c_alias, c_dir: string

		for ci in idxs {
			if ci < 0 || ci >= len(_cat.bank.entries) do continue
			e := &_cat.bank.entries[ci]
			if e.kind != .Procedure && e.kind != .Proc_Group do continue
			// Include all `hot_api` procs (~100 entries) so intent-boost synonyms (`input` -> `bind_action`) work;
			// filter pinned/library packages right inside the lock before cloning a single string!
			if !is_hot && prefix != "" {
				hit := _ascii_is_subseq_fold(prefix, e.name) ||
				       _ascii_is_subseq_pair_fold(prefix, pk.alias, e.name) ||
				       (check_doc && e.doc != "" && _ascii_contains_fold(e.doc, prefix))
				if !hit do continue
			}
			if !cloned_pkg {
				c_imp   = _clone_cat_str(pk.import_path, allocator)
				c_pname = _clone_cat_str(pk.package_name, allocator)
				c_alias = _clone_cat_str(pk.alias, allocator)
				c_dir   = _clone_cat_str(pk.dir_path, allocator)
				cloned_pkg = true
			}
			append(&out, Proc_Catalog_AC_Proc{
				name         = _clone_cat_str(e.name, allocator),
				sig          = _clone_cat_str(e.sig, allocator),
				doc          = _clone_cat_str(e.doc, allocator),
				import_path  = c_imp,
				package_name = c_pname,
				alias        = c_alias,
				dir_path     = c_dir,
				source       = pk.source,
				is_library   = pk.is_library,
				is_pinned    = pk.is_pinned,
			})
		}
	}
	return out[:]
}

Proc_Catalog_AC_Type :: struct {
	name:        string,
	alias:       string,
	import_path: string,
	kind:        Proc_Catalog_Entry_Kind,
	source:      Proc_Catalog_Source,
}

// Fast zero-deep-clone Odin type autocomplete query across indexed structs, enums, and type aliases.
// When `pkg_alias != ""` (e.g. typing `engine.` or `move.`), queries that exact package (including stdlib);
// otherwise searches Hot_API / Engine / Plugin / Project packages when `len(prefix) >= 2`.
proc_catalog_query_ac_types :: proc(
	prefix:    string,
	pkg_alias: string = "",
	max_hits:  int = 24,
	allocator := context.temp_allocator,
) -> []Proc_Catalog_AC_Type {
	if pkg_alias == "" && len(prefix) < 2 do return nil
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	sync.rw_mutex_shared_lock(&_cat.mu)
	defer sync.rw_mutex_shared_unlock(&_cat.mu)
	if _cat.bank == nil || len(_cat.bank.packages) == 0 do return nil

	cap_n := clamp(max_hits, 4, 64)
	out := make([dynamic]Proc_Catalog_AC_Type, 0, cap_n, allocator)
	for pk in _cat.bank.packages {
		if pk.import_path == "" do continue
		if pkg_alias != "" {
			if pk.alias != pkg_alias && pk.package_name != pkg_alias do continue
		} else {
			if pk.source == .Stdlib && !pk.is_pinned && !pk.is_library do continue
		}

		idxs, has_idxs := _cat.bank.pkg_entry_indices[pk.import_path]
		if !has_idxs || len(idxs) == 0 do continue

		cloned_pkg := false
		c_imp, c_alias: string
		for ci in idxs {
			if len(out) >= cap_n do return out[:]
			if ci < 0 || ci >= len(_cat.bank.entries) do continue
			e := &_cat.bank.entries[ci]
			if e.kind != .Struct && e.kind != .Enum && e.kind != .Type_Alias do continue
			if len(e.name) == 0 || e.name[0] == '_' do continue
			if prefix != "" && !_ascii_contains_fold(e.name, prefix) && !_ascii_is_subseq_fold(prefix, e.name) {
				continue
			}
			if !cloned_pkg {
				c_imp   = _clone_cat_str(pk.import_path, allocator)
				c_alias = _clone_cat_str(pk.alias != "" ? pk.alias : pk.package_name, allocator)
				cloned_pkg = true
			}
			append(&out, Proc_Catalog_AC_Type{
				name        = _clone_cat_str(e.name, allocator),
				alias       = c_alias,
				import_path = c_imp,
				kind        = e.kind,
				source      = pk.source,
			})
		}
	}
	return out[:]
}
@(private = "file")
_clone_package_group :: proc(g: Proc_Catalog_Package_Group, alloc: runtime.Allocator) -> Proc_Catalog_Package_Group {
	out := g
	out.import_path  = _clone_cat_str(g.import_path, alloc)
	out.package_name = _clone_cat_str(g.package_name, alloc)
	out.alias        = _clone_cat_str(g.alias, alloc)
	out.dir_path     = _clone_cat_str(g.dir_path, alloc)
	out.concept_tags = _clone_cat_str(g.concept_tags, alloc)
	if len(g.hits) > 0 {
		out.hits = make([]Proc_Catalog_View_Hit, len(g.hits), alloc)
		for h, i in g.hits {
			out.hits[i] = Proc_Catalog_View_Hit{
				entry      = _clone_cat_entry(h.entry, alloc),
				score      = h.score,
				compat_pin = h.compat_pin,
			}
		}
	} else {
		out.hits = nil
	}
	return out
}

// Core grouped package-tree builder shared by both synchronous `proc_catalog_grouped_snapshot`
// and the background worker `_run_grouped_job`. Caller MUST hold `_cat.mu` shared lock.
@(private = "file")
_build_grouped_view_locked :: proc(
	bank:             ^_Catalog_Bank,
	query:            string,
	filter:           Proc_Catalog_Search_Filter,
	max_hits_per_pkg: int,
	mru_snap:         ^_MRU_Snapshot,
	cancel_seq_ptr:   ^u64, // nil = no cancellation check
	cancel_seq:       u64,
	expected_epoch:   u64,
	scratch_alloc:    runtime.Allocator,
	out_alloc:        runtime.Allocator,
) -> (view: Proc_Catalog_Grouped_View, aborted: bool) {
	view.query       = _clone_cat_str(query, out_alloc)
	view.catalog_gen = bank.gen

	pkg_scope, member_q, has_scope := _split_package_prefix_query(query, bank.packages, scratch_alloc)
	pq := prepare_search_query(member_q, scratch_alloc)
	has_query := pq.term_count > 0 || has_scope

	_Group_Acc :: struct {
		pkg_idx:   int,
		top_score: int,
		cands:     [dynamic]_Search_Cand,
	}
	acc_map := make(map[string]int, max(len(bank.packages), 16), scratch_alloc)
	accs    := make([dynamic]_Group_Acc, 0, max(len(bank.packages), 16), scratch_alloc)

	for &e, ci in bank.entries {
		if cancel_seq_ptr != nil && (ci & 63) == 63 {
			if intrinsics.atomic_load_explicit(cancel_seq_ptr, .Acquire) != cancel_seq ||
			   intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire) != expected_epoch {
				proc_catalog_destroy_grouped_view(&view, out_alloc)
				return {}, true
			}
		}
		if !filter.include_types_and_consts && e.kind != .Procedure && e.kind != .Proc_Group do continue
		if filter.source_mask != {} && !(e.source in filter.source_mask) do continue
		if has_scope && !_pkg_matches_scope(e.import_path, e.import_alias, e.package_name, pkg_scope) do continue
		compat := -1
		if filter.has_pin_filter {
			compat = _cat_entry_compat_pin(&e, filter)
			if compat < 0 do continue
		}
		pk := _find_pkg_info_sorted(bank.packages, e.import_path)
		sc, ok_m := _score_catalog_entry(&e, pk, &pq, mru_snap)
		if !ok_m do continue

		g_idx, exists := acc_map[e.import_path]
		if !exists {
			pi := -1
			if pk != nil {
				pi = int(uintptr(pk) - uintptr(&bank.packages[0])) / size_of(Proc_Catalog_Package_Info)
			}
			g_idx = len(accs)
			acc_map[e.import_path] = g_idx
			append(&accs, _Group_Acc{
				pkg_idx   = pi,
				top_score = sc,
				cands     = make([dynamic]_Search_Cand, 0, 8, scratch_alloc),
			})
		} else if sc > accs[g_idx].top_score {
			accs[g_idx].top_score = sc
		}
		append(&accs[g_idx].cands, _Search_Cand{idx = ci, score = sc, compat = compat})
	}

	if cancel_seq_ptr != nil {
		if intrinsics.atomic_load_explicit(cancel_seq_ptr, .Acquire) != cancel_seq ||
		   intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire) != expected_epoch {
			proc_catalog_destroy_grouped_view(&view, out_alloc)
			return {}, true
		}
	}

	_Group_Sort_Item :: struct {
		group:     Proc_Catalog_Package_Group,
		top_score: int,
		has_query: bool,
	}
	bucket_lists: [PROC_CATALOG_BUCKET_COUNT][dynamic]_Group_Sort_Item
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		bucket_lists[b] = make([dynamic]_Group_Sort_Item, 0, 16, scratch_alloc)
	}

	for &acc in accs {
		if len(acc.cands) == 0 do continue
		slice.sort_by(acc.cands[:], proc(a, b: _Search_Cand) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})

		first_e := &bank.entries[acc.cands[0].idx]
		pk: ^Proc_Catalog_Package_Info = acc.pkg_idx >= 0 && acc.pkg_idx < len(bank.packages) ? &bank.packages[acc.pkg_idx] : nil

		src := pk != nil ? pk.source : first_e.source
		bkt := proc_catalog_source_bucket(src)

		keep_n := max_hits_per_pkg > 0 ? min(len(acc.cands), max_hits_per_pkg) : len(acc.cands)
		hits := make([]Proc_Catalog_View_Hit, keep_n, out_alloc)
		for hi in 0 ..< keep_n {
			c := acc.cands[hi]
			hits[hi] = Proc_Catalog_View_Hit{
				entry      = _clone_cat_entry(bank.entries[c.idx], out_alloc),
				score      = c.score,
				compat_pin = c.compat,
			}
		}

		grp := Proc_Catalog_Package_Group{
			import_path      = _clone_cat_str(pk != nil ? pk.import_path : first_e.import_path, out_alloc),
			package_name     = _clone_cat_str(pk != nil ? pk.package_name : first_e.package_name, out_alloc),
			alias            = _clone_cat_str(pk != nil ? pk.alias : first_e.import_alias, out_alloc),
			dir_path         = _clone_cat_str(pk != nil ? pk.dir_path : "", out_alloc),
			concept_tags     = _clone_cat_str(pk != nil ? pk.concept_tags : "", out_alloc),
			source           = src,
			bucket           = bkt,
			is_pinned        = pk != nil ? pk.is_pinned : false,
			is_library       = pk != nil ? pk.is_library : false,
			is_deprioritized = pk != nil ? pk.is_deprioritized : false,
			total_in_pkg     = len(acc.cands),
			hits             = hits,
		}
		append(&bucket_lists[int(bkt)], _Group_Sort_Item{
			group     = grp,
			top_score = acc.top_score,
			has_query = has_query,
		})
		view.total_matches += len(acc.cands)
		view.total_packages += 1
	}

	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		lst := bucket_lists[b][:]
		slice.sort_by(lst, proc(a, b: _Group_Sort_Item) -> bool {
			if a.has_query && a.top_score != b.top_score {
				return a.top_score > b.top_score
			}
			if a.group.is_library != b.group.is_library do return a.group.is_library
			if a.group.is_pinned != b.group.is_pinned do return a.group.is_pinned
			if a.group.is_deprioritized != b.group.is_deprioritized do return !a.group.is_deprioritized
			if a.group.source != b.group.source do return u8(a.group.source) < u8(b.group.source)
			return a.group.import_path < b.group.import_path
		})
		if len(lst) > 0 {
			out_g := make([]Proc_Catalog_Package_Group, len(lst), out_alloc)
			for item, i in lst do out_g[i] = item.group
			view.buckets[b] = out_g
		}
	}

	return view, false
}

@(private = "file")
_Grouped_Job_Args :: struct {
	ch:          ^Proc_Catalog_Grouped_Channel,
	seq:         u64,
	epoch:       u64,
	query:       string,
	filter:      Proc_Catalog_Search_Filter,
	filter_ct:   string,
	max_per_pkg: int,
}

@(private = "file")
_run_grouped_job :: proc(user_data: rawptr) {
	args := (^_Grouped_Job_Args)(user_data)
	def_alloc := runtime.default_allocator()
	defer {
		if args != nil {
			ch_ref := args.ch
			if args.query != ""     do delete(args.query, def_alloc)
			if args.filter_ct != "" do delete(args.filter_ct, def_alloc)
			free(args, def_alloc)
			if ch_ref != nil {
				intrinsics.atomic_add_explicit(&ch_ref.active, -1, .Acq_Rel)
			}
		}
	}
	if args == nil || args.ch == nil || intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return
	ch := args.ch
	if intrinsics.atomic_load_explicit(&ch.seq, .Acquire) != args.seq ||
	   intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire) != args.epoch {
		return
	}

	q_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&q_arena, def_alloc, def_alloc)
	defer mem.dynamic_arena_destroy(&q_arena)
	qa := mem.dynamic_arena_allocator(&q_arena)

	f := args.filter
	f.custom_type = args.filter_ct
	mru_snap := _mru_snapshot()

	sync.rw_mutex_shared_lock(&_cat.mu)
	bank := _cat.bank
	if bank == nil {
		sync.rw_mutex_shared_unlock(&_cat.mu)
		return
	}
	built, aborted := _build_grouped_view_locked(bank, args.query, f, args.max_per_pkg, &mru_snap, &ch.seq, args.seq, args.epoch, qa, def_alloc)
	sync.rw_mutex_shared_unlock(&_cat.mu)

	if aborted {
		return
	}

	sync.mutex_lock(&ch.mu)
	if intrinsics.atomic_load_explicit(&ch.seq, .Acquire) == args.seq &&
	   intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire) == args.epoch &&
	   !intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) {
		_destroy_published_grouped(&ch.published)
		ch.published = _Published_Grouped{
			query          = built.query, // ownership transferred
			filter         = args.filter,
			filter_ct      = _clone_cat_str(args.filter_ct, def_alloc),
			max_per_pkg    = args.max_per_pkg,
			catalog_gen    = built.catalog_gen,
			grouped_seq    = args.seq,
			project_epoch  = args.epoch,
			total_matches  = built.total_matches,
			total_packages = built.total_packages,
			buckets        = built.buckets, // ownership transferred
		}
		sync.mutex_unlock(&ch.mu)
		return
	}
	sync.mutex_unlock(&ch.mu)
	proc_catalog_destroy_grouped_view(&built, def_alloc)
}

proc_catalog_grouped_channel_wait_idle :: proc(ch: ^Proc_Catalog_Grouped_Channel) {
	if ch == nil do return
	core.job_wait(&ch.fence, assist_bg = false)
}

// Safely cancels any in-flight job on `ch`, waits for worker exit, and frees owned buffers (0 leaks).
proc_catalog_grouped_channel_destroy :: proc(ch: ^Proc_Catalog_Grouped_Channel) {
	if ch == nil do return
	intrinsics.atomic_add_explicit(&ch.seq, 1, .Acq_Rel)
	core.job_wait(&ch.fence, assist_bg = false)
	sync.mutex_lock(&ch.mu)
	_destroy_published_grouped(&ch.published)
	sync.mutex_unlock(&ch.mu)
}

// Non-blocking async grouped package-tree request targeting an independent channel.
proc_catalog_grouped_channel_request :: proc(
	ch:               ^Proc_Catalog_Grouped_Channel,
	query:            string,
	filter:           Proc_Catalog_Search_Filter = {},
	max_hits_per_pkg: int = 32,
) -> u64 {
	if ch == nil do return 0
	if !intrinsics.atomic_load_explicit(&_cat.initialized, .Relaxed) {
		proc_catalog_init_deferred()
	}
	if intrinsics.atomic_load_explicit(&_cat.shutting_down, .Acquire) do return 0

	def_alloc := runtime.default_allocator()
	seq   := intrinsics.atomic_add_explicit(&ch.seq, 1, .Acq_Rel) + 1
	epoch := intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire)
	intrinsics.atomic_add_explicit(&ch.active, 1, .Acq_Rel)

	args := new(_Grouped_Job_Args, def_alloc)
	args.ch          = ch
	args.seq         = seq
	args.epoch       = epoch
	args.query       = _clone_cat_str(query, def_alloc)
	args.filter      = filter
	args.filter.custom_type = ""
	args.filter_ct   = _clone_cat_str(filter.custom_type, def_alloc)
	args.max_per_pkg = max_hits_per_pkg > 0 ? max_hits_per_pkg : 32
	core.job_dispatch(_run_grouped_job, args, &ch.fence, lane = .Frame)
	return seq
}

// Zero-allocation poll for a channel so UI widgets skip cloning on unchanged frames.
proc_catalog_grouped_channel_revision :: proc(ch: ^Proc_Catalog_Grouped_Channel) -> (
	catalog_gen:   u64,
	grouped_seq:   u64,
	project_epoch: u64,
	searching:     bool,
	indexing:      bool,
) {
	sync.rw_mutex_shared_lock(&_cat.mu)
	catalog_gen = _cat.bank != nil ? _cat.bank.gen : 0
	indexing    = _cat.indexing
	sync.rw_mutex_shared_unlock(&_cat.mu)
	project_epoch = intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire)

	if ch != nil {
		sync.mutex_lock(&ch.mu)
		if ch.published.project_epoch == project_epoch {
			grouped_seq = ch.published.grouped_seq
		}
		sync.mutex_unlock(&ch.mu)
		searching = intrinsics.atomic_load_explicit(&ch.active, .Acquire) > 0
	}
	return
}

// Non-blocking snapshot of `ch`'s latest published grouped package tree (0 disk I/O, 0 catalog scan).
// Automatically refuses stale data if `project_epoch` advanced due to a project switch.
proc_catalog_grouped_channel_snapshot :: proc(
	ch:        ^Proc_Catalog_Grouped_Channel,
	allocator := context.temp_allocator,
) -> Proc_Catalog_Grouped_View {
	view: Proc_Catalog_Grouped_View
	sync.rw_mutex_shared_lock(&_cat.mu)
	view.indexing  = _cat.indexing
	live_bank_gen := _cat.bank != nil ? _cat.bank.gen : 0
	sync.rw_mutex_shared_unlock(&_cat.mu)
	live_epoch := intrinsics.atomic_load_explicit(&_cat.project_epoch, .Acquire)

	if ch == nil {
		view.catalog_gen = live_bank_gen
		return view
	}

	sync.mutex_lock(&ch.mu)
	defer sync.mutex_unlock(&ch.mu)

	view.searching = intrinsics.atomic_load_explicit(&ch.active, .Acquire) > 0
	if ch.published.grouped_seq == 0 || ch.published.project_epoch != live_epoch {
		view.catalog_gen = live_bank_gen
		return view
	}

	view.query          = _clone_cat_str(ch.published.query, allocator)
	view.catalog_gen    = ch.published.catalog_gen
	view.grouped_seq    = ch.published.grouped_seq
	view.total_matches  = ch.published.total_matches
	view.total_packages = ch.published.total_packages
	for b in 0 ..< PROC_CATALOG_BUCKET_COUNT {
		if len(ch.published.buckets[b]) > 0 {
			out_b := make([]Proc_Catalog_Package_Group, len(ch.published.buckets[b]), allocator)
			for g, i in ch.published.buckets[b] {
				out_b[i] = _clone_package_group(g, allocator)
			}
			view.buckets[b] = out_b
		}
	}
	return view
}
