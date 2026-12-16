package motion

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"
import "haati:engine"
import catalog "haati:engine/catalog"

MOTION_MAGIC   :: "HTMOT001"
MOTION_VERSION :: u32(1)

Motion_Clip_Kind :: enum u8 {
	Skeleton_Clip        = 0,
	Control_Rig_Sequence = 1,
}

Motion_Wrap_Mode :: enum u8 {
	Clamp     = 0,
	Loop      = 1,
	Ping_Pong = 2,
}

Motion_Target_Kind :: enum u8 {
	Bone_Pos_X     = 0,
	Bone_Pos_Y     = 1,
	Bone_Pos_Z     = 2,
	Bone_Rot_X     = 3,
	Bone_Rot_Y     = 4,
	Bone_Rot_Z     = 5,
	Bone_Rot_W     = 6,
	Bone_Scale_X   = 7,
	Bone_Scale_Y   = 8,
	Bone_Scale_Z   = 9,
	Control_Float  = 10,
	Residual_Rot_X = 11,
	Residual_Rot_Y = 12,
	Residual_Rot_Z = 13,
	Residual_Rot_W = 14,
	User_Curve     = 15,
}

MOTION_HEADER_FLAG_ROOT_MOTION :: u16(1 << 0)

// 56 bytes (8-byte aligned).
Motion_File_Header :: struct #packed {
	magic:                [8]u8,
	version:              u32,
	track_count:          u32,
	event_count:          u32,
	total_key_count:      u32,
	string_table_bytes:   u32,
	duration:             f32,
	sample_rate:          f32,
	kind:                 Motion_Clip_Kind,
	wrap:                 Motion_Wrap_Mode,
	flags:                u16,
	source_skeleton_hash: u64,
	payload_checksum:     u64,
}

#assert(size_of(Motion_File_Header) == 56)

// 40 bytes (8-byte aligned).
Motion_Track_Desc :: struct #packed {
	target_hash: u64,                  // lowercase bone name FNV-1a64, or Control_Channel_ID ordinal
	norm_hash:   u64,                  // normalized bone name FNV-1a64, or Control_Group ordinal
	first_key:   u32,
	key_count:   u32,
	name_offset: u32,
	name_len:    u16,
	target_kind: Motion_Target_Kind,
	pre_extrap:  engine.F_Curve_Extrap,
	post_extrap: engine.F_Curve_Extrap,
	flags:       u8,
	channel_id:  u16,                  // Control_Channel_ID when target_kind == .Control_Float
	_pad:        u32,
}

#assert(size_of(Motion_Track_Desc) == 40)

// 24 bytes (8-byte aligned).
Motion_Event_Desc :: struct #packed {
	time:        f32,
	payload_f32: f32,
	name_offset: u32,
	name_len:    u16,
	flags:       u16,
	tag_hash:    u64,
}

#assert(size_of(Motion_Event_Desc) == 24)

// Single-slab decoded motion asset with zero-copy slice views.
Motion_Clip :: struct {
	slab:                 []u8,
	allocator:            runtime.Allocator,
	tracks:               []Motion_Track_Desc,
	events:               []Motion_Event_Desc,
	keys:                 []engine.F_Curve_Key,
	strings_blob:         []u8,
	duration:             f32,
	sample_rate:          f32,
	kind:                 Motion_Clip_Kind,
	wrap:                 Motion_Wrap_Mode,
	flags:                u16,
	source_skeleton_hash: u64,
}

@(typ_guid={guid="a82f4e61-3d19-4c72-9b85-0e4f7a1c3d92"})
Motion_Clip_Settings :: struct {
	override_header:     bool, // when false, authored .motion header wrap/sample_rate/flags are preserved
	wrap:                Motion_Wrap_Mode,
	sample_rate:         f32,
	trim_start:          f32,
	trim_end:            f32,
	extract_root_motion: bool,
}

default_motion_clip_settings :: proc() -> Motion_Clip_Settings {
	return {sample_rate = 30.0}
}

reset_Motion_Clip_Settings :: proc(s: ^Motion_Clip_Settings) {
	if s == nil do return
	s^ = default_motion_clip_settings()
}

on_validate_Motion_Clip_Settings :: proc(s: ^Motion_Clip_Settings) {
	if s == nil do return
	if s.sample_rate <= 0 || math.is_nan(s.sample_rate) || math.is_inf(s.sample_rate, 0) {
		s.sample_rate = 30.0
	}
	if math.is_nan(s.trim_start) || s.trim_start < 0 do s.trim_start = 0
	if math.is_nan(s.trim_end) || s.trim_end < 0 do s.trim_end = 0
}

cleanup_Motion_Clip_Settings :: proc(s: ^Motion_Clip_Settings) {
	if s == nil do return
	s^ = {}
}

motion_clip_destroy :: proc(clip: ^Motion_Clip) {
	if clip == nil do return
	if clip.slab != nil {
		alloc := clip.allocator if clip.allocator.procedure != nil else runtime.default_allocator()
		_ = mem.free_bytes(clip.slab, alloc)
	}
	clip^ = {}
}

motion_clip_track_name :: #force_inline proc(clip: ^Motion_Clip, tr: Motion_Track_Desc) -> string {
	if clip == nil do return ""
	start := int(tr.name_offset)
	end := start + int(tr.name_len)
	if start < 0 || end > len(clip.strings_blob) do return ""
	return string(clip.strings_blob[start:end])
}

motion_clip_event_name :: #force_inline proc(clip: ^Motion_Clip, ev: Motion_Event_Desc) -> string {
	if clip == nil do return ""
	start := int(ev.name_offset)
	end := start + int(ev.name_len)
	if start < 0 || end > len(clip.strings_blob) do return ""
	return string(clip.strings_blob[start:end])
}

// Deterministic order-independent structural hash over normalized joint name hashes.
motion_compute_skeleton_hash :: proc(norm_hashes: []u64) -> u64 {
	if len(norm_hashes) == 0 do return 0
	sorted := make([]u64, len(norm_hashes), context.temp_allocator)
	copy(sorted, norm_hashes)
	slice.sort(sorted)
	h: u64 = 14695981039346656037
	for v in sorted {
		bytes := transmute([8]u8)v
		for b in bytes {
			h ~= u64(b)
			h *= 1099511628211
		}
	}
	return h
}

// Decodes an HTMOT001 binary buffer into a single-slab Motion_Clip on `alloc`.
// Rejects malformed headers, size mismatches, corrupt FNV-1a64 checksums,
// non-monotonic timestamps, or out-of-range track/string indices.
motion_clip_decode :: proc(raw: []u8, alloc := context.allocator) -> (clip: Motion_Clip, ok: bool) {
	if len(raw) < size_of(Motion_File_Header) do return {}, false

	hdr: Motion_File_Header
	mem.copy_non_overlapping(&hdr, raw_data(raw), size_of(Motion_File_Header))
	if string(hdr.magic[:]) != MOTION_MAGIC do return {}, false
	if hdr.version != MOTION_VERSION do return {}, false
	if u8(hdr.kind) > u8(Motion_Clip_Kind.Control_Rig_Sequence) do return {}, false
	if u8(hdr.wrap) > u8(Motion_Wrap_Mode.Ping_Pong) do return {}, false
	if math.is_nan(hdr.duration) || math.is_inf(hdr.duration, 0) || hdr.duration < 0 do return {}, false
	if math.is_nan(hdr.sample_rate) || math.is_inf(hdr.sample_rate, 0) || hdr.sample_rate < 0 do return {}, false

	tracks_bytes := u64(hdr.track_count) * u64(size_of(Motion_Track_Desc))
	events_bytes := u64(hdr.event_count) * u64(size_of(Motion_Event_Desc))
	keys_bytes   := u64(hdr.total_key_count) * u64(size_of(engine.F_Curve_Key))
	strs_bytes   := u64(hdr.string_table_bytes)
	total_bytes  := u64(size_of(Motion_File_Header)) + tracks_bytes + events_bytes + keys_bytes + strs_bytes
	if total_bytes != u64(len(raw)) do return {}, false

	payload := raw[size_of(Motion_File_Header):]
	if catalog.pak_fnv1a64(payload) != hdr.payload_checksum do return {}, false

	slab, slab_err := mem.alloc_bytes(len(raw), 8, alloc)
	if slab_err != .None || len(slab) != len(raw) {
		if len(slab) > 0 do _ = mem.free_bytes(slab, alloc)
		return {}, false
	}
	mem.copy_non_overlapping(raw_data(slab), raw_data(raw), len(raw))
	if uintptr(raw_data(slab)) % 8 != 0 {
		_ = mem.free_bytes(slab, alloc)
		return {}, false
	}

	off := size_of(Motion_File_Header)
	tracks: []Motion_Track_Desc
	if hdr.track_count > 0 {
		tracks = ([^]Motion_Track_Desc)(raw_data(slab[off:]))[:hdr.track_count]
		off += int(tracks_bytes)
	}
	events: []Motion_Event_Desc
	if hdr.event_count > 0 {
		events = ([^]Motion_Event_Desc)(raw_data(slab[off:]))[:hdr.event_count]
		off += int(events_bytes)
	}
	keys: []engine.F_Curve_Key
	if hdr.total_key_count > 0 {
		keys = ([^]engine.F_Curve_Key)(raw_data(slab[off:]))[:hdr.total_key_count]
		off += int(keys_bytes)
	}
	strings_blob: []u8
	if hdr.string_table_bytes > 0 {
		strings_blob = slab[off:off + int(strs_bytes)]
	}

	// Validate track bounds, extrap/target enums, string slices, and key timestamp monotonicity.
	for tr in tracks {
		if u8(tr.target_kind) > u8(Motion_Target_Kind.User_Curve) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
		if u8(tr.pre_extrap) > u8(engine.F_Curve_Extrap.Linear) || u8(tr.post_extrap) > u8(engine.F_Curve_Extrap.Linear) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
		if u64(tr.first_key) + u64(tr.key_count) > u64(hdr.total_key_count) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
		if u64(tr.name_offset) + u64(tr.name_len) > u64(len(strings_blob)) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
		k_slice := keys[int(tr.first_key):int(tr.first_key) + int(tr.key_count)]
		for k, ki in k_slice {
			if math.is_nan(k.t) || math.is_inf(k.t, 0) ||
			   math.is_nan(k.value) || math.is_inf(k.value, 0) ||
			   math.is_nan(k.in_dt) || math.is_inf(k.in_dt, 0) ||
			   math.is_nan(k.in_dv) || math.is_inf(k.in_dv, 0) ||
			   math.is_nan(k.out_dt) || math.is_inf(k.out_dt, 0) ||
			   math.is_nan(k.out_dv) || math.is_inf(k.out_dv, 0) {
				_ = mem.free_bytes(slab, alloc); return {}, false
			}
			if ki > 0 && k.t < k_slice[ki - 1].t {
				_ = mem.free_bytes(slab, alloc); return {}, false
			}
		}
	}
	for ev in events {
		if math.is_nan(ev.time) || math.is_inf(ev.time, 0) ||
		   math.is_nan(ev.payload_f32) || math.is_inf(ev.payload_f32, 0) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
		if u64(ev.name_offset) + u64(ev.name_len) > u64(len(strings_blob)) {
			_ = mem.free_bytes(slab, alloc); return {}, false
		}
	}

	clip = Motion_Clip{
		slab                 = slab,
		allocator            = alloc,
		tracks               = tracks,
		events               = events,
		keys                 = keys,
		strings_blob         = strings_blob,
		duration             = hdr.duration,
		sample_rate          = hdr.sample_rate,
		kind                 = hdr.kind,
		wrap                 = hdr.wrap,
		flags                = hdr.flags,
		source_skeleton_hash = hdr.source_skeleton_hash,
	}
	return clip, true
}

Motion_Track_Input :: struct {
	name:        string,
	target_kind: Motion_Target_Kind,
	channel_id:  u16,
	target_hash: u64,
	norm_hash:   u64,
	pre_extrap:  engine.F_Curve_Extrap,
	post_extrap: engine.F_Curve_Extrap,
	flags:       u8,
	keys:        [dynamic]engine.F_Curve_Key,
}

Motion_Event_Input :: struct {
	name:        string,
	time:        f32,
	payload_f32: f32,
	flags:       u16,
	tag_hash:    u64,
}

Motion_Clip_Builder :: struct {
	allocator:            runtime.Allocator,
	duration:             f32,
	sample_rate:          f32,
	kind:                 Motion_Clip_Kind,
	wrap:                 Motion_Wrap_Mode,
	flags:                u16,
	source_skeleton_hash: u64,
	tracks:               [dynamic]Motion_Track_Input,
	events:               [dynamic]Motion_Event_Input,
}

motion_clip_builder_init :: proc(
	b:                    ^Motion_Clip_Builder,
	kind:                 Motion_Clip_Kind = .Skeleton_Clip,
	wrap:                 Motion_Wrap_Mode = .Loop,
	sample_rate:          f32 = 30.0,
	source_skeleton_hash: u64 = 0,
	alloc := context.allocator,
) {
	b^ = {
		allocator            = alloc,
		sample_rate          = sample_rate > 0 ? sample_rate : 30.0,
		kind                 = kind,
		wrap                 = wrap,
		source_skeleton_hash = source_skeleton_hash,
		tracks               = make([dynamic]Motion_Track_Input, alloc),
		events               = make([dynamic]Motion_Event_Input, alloc),
	}
}

motion_clip_builder_destroy :: proc(b: ^Motion_Clip_Builder) {
	if b == nil do return
	alloc := b.allocator if b.allocator.procedure != nil else runtime.default_allocator()
	for &tr in b.tracks {
		delete(tr.name, alloc)
		delete(tr.keys)
	}
	delete(b.tracks)
	for &ev in b.events {
		delete(ev.name, alloc)
	}
	delete(b.events)
	b^ = {}
}

motion_clip_builder_add_track :: proc(
	b:           ^Motion_Clip_Builder,
	name:        string,
	target_kind: Motion_Target_Kind,
	keys:        []engine.F_Curve_Key,
	channel_id:  u16 = 0,
	target_hash: u64 = 0,
	norm_hash:   u64 = 0,
	pre_extrap:  engine.F_Curve_Extrap = .Hold,
	post_extrap: engine.F_Curve_Extrap = .Hold,
	flags:       u8 = 0,
) {
	if b == nil || len(keys) == 0 do return
	alloc := b.allocator if b.allocator.procedure != nil else runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	copied_keys := make([dynamic]engine.F_Curve_Key, len(keys), alloc)
	copy(copied_keys[:], keys)
	engine.fcurve_sort_keys(copied_keys[:])

	th := target_hash
	nh := norm_hash
	if th == 0 && len(name) > 0 {
		th = engine.mesh_hash_lower_fnv1a64(name)
	}
	if nh == 0 && len(name) > 0 {
		norm := engine.mesh_normalize_bone_name(name, context.temp_allocator)
		nh = engine.mesh_hash_fnv1a64(norm)
	}

	name_clone := make([]u8, len(name), alloc)
	if len(name) > 0 do copy(name_clone, transmute([]u8)name)

	append(&b.tracks, Motion_Track_Input{
		name        = string(name_clone),
		target_kind = target_kind,
		channel_id  = channel_id,
		target_hash = th,
		norm_hash   = nh,
		pre_extrap  = pre_extrap,
		post_extrap = post_extrap,
		flags       = flags,
		keys        = copied_keys,
	})
	last_t := copied_keys[len(copied_keys) - 1].t
	if last_t > b.duration do b.duration = last_t
}

motion_clip_builder_add_event :: proc(
	b:           ^Motion_Clip_Builder,
	name:        string,
	time:        f32,
	payload_f32: f32 = 0,
	flags:       u16 = 0,
) {
	if b == nil || len(name) == 0 do return
	alloc := b.allocator if b.allocator.procedure != nil else runtime.default_allocator()
	prev_alloc := context.allocator
	context.allocator = alloc
	defer context.allocator = prev_alloc

	name_clone := make([]u8, len(name), alloc)
	copy(name_clone, transmute([]u8)name)

	append(&b.events, Motion_Event_Input{
		name        = string(name_clone),
		time        = time,
		payload_f32 = payload_f32,
		flags       = flags,
		tag_hash    = engine.mesh_hash_fnv1a64(name),
	})
}

// Serializes a Motion_Clip_Builder into a single self-contained HTMOT001 byte slab.
motion_clip_encode :: proc(b: ^Motion_Clip_Builder, alloc := context.temp_allocator) -> []u8 {
	if b == nil do return nil

	total_keys := 0
	for &tr in b.tracks do total_keys += len(tr.keys)

	str_blob := make([dynamic]u8, 0, 256, context.temp_allocator)
	str_off_map := make(map[string]u32, max(len(b.tracks) + len(b.events), 8), context.temp_allocator)
	intern_str :: proc(blob: ^[dynamic]u8, m: ^map[string]u32, s: string) -> (u32, u16) {
		if len(s) == 0 do return 0, 0
		if existing, ok := m^[s]; ok do return existing, u16(min(len(s), int(max(u16))))
		off := u32(len(blob^))
		n := min(len(s), int(max(u16)))
		append(blob, ..(transmute([]u8)s)[:n])
		append(blob, 0)
		m^[s] = off
		return off, u16(n)
	}

	tracks_out := make([]Motion_Track_Desc, len(b.tracks), context.temp_allocator)
	keys_out := make([]engine.F_Curve_Key, total_keys, context.temp_allocator)
	key_cursor := 0
	for &tr, ti in b.tracks {
		engine.fcurve_sort_keys(tr.keys[:])
		noff, nlen := intern_str(&str_blob, &str_off_map, tr.name)
		tracks_out[ti] = Motion_Track_Desc{
			target_hash = tr.target_hash,
			norm_hash   = tr.norm_hash,
			first_key   = u32(key_cursor),
			key_count   = u32(len(tr.keys)),
			name_offset = noff,
			name_len    = nlen,
			target_kind = tr.target_kind,
			pre_extrap  = tr.pre_extrap,
			post_extrap = tr.post_extrap,
			flags       = tr.flags,
			channel_id  = tr.channel_id,
		}
		if len(tr.keys) > 0 {
			copy(keys_out[key_cursor:key_cursor + len(tr.keys)], tr.keys[:])
			key_cursor += len(tr.keys)
		}
	}

	events_out := make([]Motion_Event_Desc, len(b.events), context.temp_allocator)
	for &ev, ei in b.events {
		noff, nlen := intern_str(&str_blob, &str_off_map, ev.name)
		events_out[ei] = Motion_Event_Desc{
			time        = ev.time,
			payload_f32 = ev.payload_f32,
			name_offset = noff,
			name_len    = nlen,
			flags       = ev.flags,
			tag_hash    = ev.tag_hash != 0 ? ev.tag_hash : engine.mesh_hash_fnv1a64(ev.name),
		}
	}
	slice.sort_by(events_out, proc(a, b: Motion_Event_Desc) -> bool {
		return a.time < b.time
	})

	hdr := Motion_File_Header{
		version              = MOTION_VERSION,
		track_count          = u32(len(tracks_out)),
		event_count          = u32(len(events_out)),
		total_key_count      = u32(total_keys),
		string_table_bytes   = u32(len(str_blob)),
		duration             = max(b.duration, f32(0.0)),
		sample_rate          = b.sample_rate > 0 ? b.sample_rate : 30.0,
		kind                 = b.kind,
		wrap                 = b.wrap,
		flags                = b.flags,
		source_skeleton_hash = b.source_skeleton_hash,
	}
	copy(hdr.magic[:], MOTION_MAGIC)

	tracks_bytes := len(tracks_out) * size_of(Motion_Track_Desc)
	events_bytes := len(events_out) * size_of(Motion_Event_Desc)
	keys_bytes   := len(keys_out) * size_of(engine.F_Curve_Key)
	strs_bytes   := len(str_blob)
	total_bytes  := size_of(Motion_File_Header) + tracks_bytes + events_bytes + keys_bytes + strs_bytes

	out := make([]u8, total_bytes, alloc)
	off := size_of(Motion_File_Header)
	if tracks_bytes > 0 {
		mem.copy_non_overlapping(raw_data(out[off:]), raw_data(tracks_out), tracks_bytes)
		off += tracks_bytes
	}
	if events_bytes > 0 {
		mem.copy_non_overlapping(raw_data(out[off:]), raw_data(events_out), events_bytes)
		off += events_bytes
	}
	if keys_bytes > 0 {
		mem.copy_non_overlapping(raw_data(out[off:]), raw_data(keys_out), keys_bytes)
		off += keys_bytes
	}
	if strs_bytes > 0 {
		mem.copy_non_overlapping(raw_data(out[off:]), raw_data(str_blob), strs_bytes)
	}
	hdr.payload_checksum = catalog.pak_fnv1a64(out[size_of(Motion_File_Header):])
	mem.copy_non_overlapping(raw_data(out), &hdr, size_of(Motion_File_Header))
	return out
}
