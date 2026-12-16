package undo

// Edit sessions: one bracketed transaction covering any number of targets.
//
// An edit in the editor is a GESTURE. It begins, runs for some number of frames,
// and ends, and undo needs the value from before it and the value after. The
// older entry points each re-derive "has this started / ended" from per-frame
// widget state, and they disagree with each other — that is the bug class this
// replaces:
//
//   - comp_snapshot DISCARDS an already-open pending edit and replaces it, so
//     two objects edited in one gesture lose the first one's record.
//   - edit_pooled_begin stores a field as (field_ptr - component_base). For a
//     dynamic-array element that spans two unrelated allocations, and applying
//     it later writes far outside the component.
//   - comp_snapshot only opens on IsItemActivated, which a picker popup never
//     triggers — so a picker edit records nothing at all.
//
// A session fixes all three by representing the gesture directly: before-state
// is captured ONCE for every target at the same instant, and held until the
// session closes. Nothing infers anything per frame.
//
// SESSIONS ARE NOT GROUPS. A group (group_begin/group_end) bundles several
// FINISHED operations into one Ctrl+Z — "Create Empty Parent" is one create plus
// two reparents. A session brackets one UNFINISHED edit. A session emits exactly
// one grouped action when it closes, so an N-target session is already one undo
// step and needs no group around it.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strings"
import engine "../../engine"

// One thing being edited. The three kinds cover every call site in the editor:
// pooled components and transforms, plain editor-owned structs, and asset
// documents.
Edit_Target :: struct {
	kind: Owner_Kind,

	// .Pooled — a component or transform in a world pool.
	handle: engine.Handle,

	// .Raw — a struct the editor owns (import settings, project settings).
	raw_ptr: rawptr,
	raw_tid: typeid,

	// .Asset — a document in the asset registry.
	asset_guid: engine.Asset_GUID,
	asset_tid:  typeid,
	asset_doc:  Doc_Kind,

	// .Scene — a scene-level field resolved via Scene_Ref + byte offset.
	scene_ptr:  ^engine.Scene,

	// The field inside it. A nil field_ptr means the WHOLE target, which is what
	// a structural change (array add/remove) needs.
	field_ptr: rawptr,
	field_tid: typeid,
}

// Convenience constructors — the shapes call sites actually have.
edit_target_pooled :: proc(h: engine.Handle, field_ptr: rawptr, field_tid: typeid) -> Edit_Target {
	return Edit_Target{kind = .Pooled, handle = h, field_ptr = field_ptr, field_tid = field_tid}
}

edit_target_transform :: proc(tH: engine.Transform_Handle, field_ptr: rawptr, field_tid: typeid) -> Edit_Target {
	return edit_target_pooled(engine.Handle(tH), field_ptr, field_tid)
}

// The whole component/transform, for structural edits that no offset can name.
edit_target_whole :: proc(h: engine.Handle) -> Edit_Target {
	return Edit_Target{kind = .Pooled, handle = h}
}

edit_target_asset :: proc(guid: engine.Asset_GUID, tid: typeid, doc := Doc_Kind.File) -> Edit_Target {
	return Edit_Target{kind = .Asset, asset_guid = guid, asset_tid = tid, asset_doc = doc}
}

edit_target_scene :: proc(s: ^engine.Scene, field_ptr: rawptr, field_tid: typeid) -> Edit_Target {
	return Edit_Target{kind = .Scene, scene_ptr = s, field_ptr = field_ptr, field_tid = field_tid}
}

@(private)
_Edit_Entry :: struct {
	target:   Property_Target, // resolved once at begin
	old_json: []byte,
	// The pointer the after-state is read from. Re-resolved at end for .Pooled,
	// since a pool slot can be reallocated by an intervening operation.
	ptr:      rawptr,
}

Edit_Session :: struct {
	active:  bool,
	label:   string,
	entries: [dynamic]_Edit_Entry,
}

// Opens a transaction and captures every target's before-state at one instant.
//
// Granularity is decided HERE, per target, not by the caller:
//   - the field lies inside the target's own storage -> record that field
//     (~17 bytes for a [3]f32)
//   - the field is outside it, or nil -> record the whole target (~149 bytes for
//     a median component). Required for dynamic-array elements, whose storage is
//     a separate allocation that no offset from the component base can address.
//
// Deciding it in one place is the point: two call sites choosing differently for
// the same field is what produced the "undo reverts only one of two objects"
// and the out-of-bounds-write crash.
//
// Returns an inactive session when recording is off or nothing resolved, and
// every proc here tolerates that — callers need no special case.
// `restore_before` is for edits that can only be bracketed AFTER they happened —
// a picker writes from inside a popup, so by the time the caller notices, the
// live value is already the new one and capturing it would record new->new.
//
// The caller supplies a proc that puts the field back to its previous value for
// the duration of the capture. Doing it that way rather than accepting a raw
// payload is what makes it correct at any granularity: an entry may record a
// FIELD or a WHOLE COMPONENT (see _entry_begin), and a payload captured at one
// granularity written into an entry expecting the other corrupts the record —
// undoing a material assignment wrote the active object's whole component onto
// its peer, emptying that peer's materials.
edit_session_begin :: proc(
	targets: []Edit_Target,
	label := "",
	allocator := context.allocator,
	restore_before: proc(user: rawptr) = nil,
	restore_user: rawptr = nil,
	restore_after: proc(user: rawptr) = nil,
) -> Edit_Session {
	s := get()
	if s == nil || !s.recording || s.applying || len(targets) == 0 {
		return {}
	}

	sess := Edit_Session{
		label = len(label) > 0 ? strings.clone(label, runtime.default_allocator()) : "",
	}
	sess.entries = make([dynamic]_Edit_Entry, 0, len(targets), allocator)

	// Roll the edit back, capture every target at its OWN granularity, roll it
	// forward again. Each entry then holds a payload of the shape it will be
	// applied with.
	if restore_before != nil do restore_before(restore_user)
	for t in targets {
		entry, ok := _entry_begin(t)
		if !ok do continue
		append(&sess.entries, entry)
	}
	if restore_after != nil do restore_after(restore_user)

	if len(sess.entries) == 0 {
		delete(sess.entries)
		if len(sess.label) > 0 do delete(sess.label, runtime.default_allocator())
		return {}
	}
	sess.active = true
	return sess
}

// Captures after-state and records ONE grouped action for every target that
// actually changed. Targets whose value is unchanged contribute nothing, so a
// gesture that ends where it started records nothing at all.
edit_session_end :: proc(sess: ^Edit_Session) {
	if sess == nil || !sess.active do return
	defer _session_reset(sess)

	s := get()
	if s == nil || !s.recording || s.applying {
		_session_free_payloads(sess)
		return
	}

	// One group for the whole session: an N-target edit is one Ctrl+Z.
	begin_group_command(s)
	wrote := false

	_Changed_Pooled :: struct {
		target:   Property_Target,
		ptr:      rawptr,
		old_snap: []byte, // non-owning slice kept alive by the open group entry until end_group_command
	}
	changed_pooled := make([dynamic]_Changed_Pooled, 0, len(sess.entries), context.temp_allocator)

	for &e in sess.entries {
		ptr := e.ptr
		if e.target.kind == .Pooled || e.target.kind == .Scene {
			// Re-resolve: a pool slot or Scene pointer can move if something else ran mid-gesture.
			ptr = resolve_target_ptr(e.target)
		} else if e.target.kind == .Asset {
			// Re-resolve: an asset document can be reloaded/replaced mid-gesture.
			ptr = _asset_doc_ptr(e.target.asset_guid, e.target.asset_doc)
		}
		if ptr == nil {
			delete(e.old_json)
			e.old_json = nil
			continue
		}
		new_json := capture_json(ptr, e.target.type_id)
		if new_json == nil {
			delete(e.old_json)
			e.old_json = nil
			continue
		}
		if slice.equal(e.old_json, new_json) {
			delete(e.old_json)
			delete(new_json)
			e.old_json = nil
			continue
		}
		old_view := e.old_json
		// push_value takes ownership of both payloads.
		push_value(s, e.target, e.old_json, new_json, sess.label)
		e.old_json = nil
		wrote = true
		if e.target.kind == .Pooled {
			append(&changed_pooled, _Changed_Pooled{target = e.target, ptr = ptr, old_snap = old_view})
		}
	}

	if wrote {
		// Record nested-prefab overrides INSIDE the same group BEFORE closing it:
		// Undo runs group children LIFO (removing newly created overrides before reverting values),
		// Redo runs FIFO (restoring values before re-recording overrides) — all in ONE Ctrl+Z step.
		for cp in changed_pooled {
			_session_record_nested_override(cp.target, cp.ptr, cp.old_snap)
		}
		end_group_command(s, sess.label)
	} else {
		abort_group_command(s)
	}

}

@(private = "file")
_struct_field_path_at_offset :: proc(struct_tid: typeid, target_off: uintptr, target_tid: typeid, allocator := context.temp_allocator) -> (string, bool) {
	if struct_tid == nil || target_tid == nil do return "", false
	ti := type_info_of(struct_tid)
	if ti == nil do return "", false
	base := reflect.type_info_base(ti)
	sinfo, is_struct := base.variant.(^reflect.Type_Info_Struct)
	if !is_struct do return "", false

	for i in 0 ..< int(sinfo.field_count) {
		ft := sinfo.types[i]
		if ft == nil || ft.id == typeid_of(engine.CompData) do continue
		fname := sinfo.names[i]
		foff := sinfo.offsets[i]
		tag := reflect.Struct_Tag(sinfo.tags[i])
		if jv, has_j := reflect.struct_tag_lookup(tag, "json"); has_j && jv == "-" do continue
		if foff == target_off && ft.id == target_tid {
			return fname, true
		}
		if foff <= target_off && target_off < foff + uintptr(ft.size) {
			if sub, sok := _struct_field_path_at_offset(ft.id, target_off - foff, target_tid, allocator); sok {
				return fmt.aprintf("%s.%s", fname, sub, allocator = allocator), true
			}
		}
	}
	return "", false
}

@(private = "file")
_session_record_nested_override :: proc(t: Property_Target, live_ptr: rawptr, old_snap: []byte) {
	if live_ptr == nil || t.kind != .Pooled do return
	s := resolve_scene(t.scene)
	w := engine.ctx_world()
	if s == nil || w == nil do return

	owner_tid: typeid
	tH: engine.Transform_Handle
	target_lid: engine.Local_ID

	if t.handle.type_key == .Transform {
		h, found := _find_transform_for_undo(s, t.local_id)
		if !found do return
		tH = engine.Transform_Handle(h)
		tr := engine.pool_get(&w.transforms, engine.Handle(tH))
		if tr == nil do return
		is_host := engine.scene_find_nested_scene_for_host(tr.scene, tH) != nil
		if !tr.nested_owned && !is_host do return
		owner_tid = typeid_of(engine.Transform)
		target_lid = tr.local_id
	} else {
		comp_h, found := scene_find_component_by_local_id(s, t.local_id)
		if !found do return
		comp_base := engine.world_pool_get(w, comp_h)
		if comp_base == nil do return
		cd := cast(^engine.CompData)comp_base
		// Host-added components (`!cd.nested_owned`) are NOT prefab content:
		// recording an `Override` for them would target the source prefab's
		// namespace with an unrelated host Local_ID! Their current field values
		// are serialized directly in `Added_Component.data` at save time.
		if !cd.nested_owned do return
		tH = cd.owner
		tr := engine.pool_get(&w.transforms, engine.Handle(tH))
		if tr == nil do return
		is_host := engine.scene_find_nested_scene_for_host(tr.scene, tH) != nil
		if !tr.nested_owned && !is_host do return
		owner_tid = engine.get_typeid_by_type_key(t.handle.type_key)
		target_lid = cd.local_id
	}

	if owner_tid == nil do return

	tr := engine.pool_get(&w.transforms, engine.Handle(tH))
	if tr == nil do return
	is_host := engine.scene_find_nested_scene_for_host(tr.scene, tH) != nil
	host_tH := tH if is_host else engine.transform_immediate_nested_host(tH)
	if host_tH == {} do return
	if t.handle.type_key == .Transform && tH == host_tH {
		if ns := engine.scene_find_nested_scene_for_host(tr.scene, host_tH); ns != nil && ns.source_root_id != 0 {
			target_lid = ns.source_root_id
		}
	}
	ht := engine.pool_get(&w.transforms, engine.Handle(host_tH))
	if ht == nil || ht.scene == nil do return

	// Whole-component / whole-transform structural edit (e.g. dynamic array add/remove/reorder,
	// union variant change): diff top-level serializable fields against the pre-edit snapshot
	// and record a prefab override for every field that changed.
	if t.type_id == owner_tid {
		if !engine.binary_snapshot_is_tagged(old_snap) do return
		ti := type_info_of(owner_tid)
		if ti == nil || ti.size <= 0 do return
		base := reflect.type_info_base(ti)
		sinfo, is_struct := base.variant.(^reflect.Type_Info_Struct)
		if !is_struct do return
		old_buf, perr := mem.alloc_bytes(ti.size, max(ti.align, 1), context.temp_allocator)
		if perr != nil do return
		mem.zero_slice(old_buf)
		if !engine.binary_snapshot_decode_tagged(old_snap, raw_data(old_buf), owner_tid, false, context.temp_allocator) do return
		old_base := raw_data(old_buf)
		for i in 0 ..< int(sinfo.field_count) {
			ft := sinfo.types[i]
			if ft == nil || ft.id == typeid_of(engine.CompData) do continue
			fname := sinfo.names[i]
			if len(fname) > 0 && fname[0] == '_' do continue
			tag := reflect.Struct_Tag(sinfo.tags[i])
			if jv, has_j := reflect.struct_tag_lookup(tag, "json"); has_j && jv == "-" do continue
			foff := sinfo.offsets[i]
			live_fp := rawptr(uintptr(live_ptr) + foff)
			old_fp  := rawptr(uintptr(old_base) + foff)
			old_snap_f := capture_json(old_fp, ft.id, context.temp_allocator)
			new_snap_f := capture_json(live_fp, ft.id, context.temp_allocator)
			if old_snap_f == nil || new_snap_f == nil || slice.equal(old_snap_f, new_snap_f) do continue
			created, ok := engine.nested_scene_record_override_for_host(ht.scene, host_tH, target_lid, fname, live_fp, ft.id)
			if ok && created {
				record_override_created(ht.scene, host_tH, target_lid, fname)
			}
		}
		return
	}

	prop_path, pok := _struct_field_path_at_offset(owner_tid, uintptr(t.offset), t.type_id, context.temp_allocator)
	if !pok || prop_path == "" do return
	created, ok := engine.nested_scene_record_override_for_host(ht.scene, host_tH, target_lid, prop_path, live_ptr, t.type_id)
	if ok && created {
		record_override_created(ht.scene, host_tH, target_lid, prop_path)
	}
}

// Abandons the transaction without recording. Values the caller already wrote
// stay written — this only drops the pending record, for a gesture that should
// not appear in the undo history.
edit_session_abort :: proc(sess: ^Edit_Session) {
	if sess == nil || !sess.active do return
	_session_free_payloads(sess)
	_session_reset(sess)
}

edit_session_active :: proc(sess: ^Edit_Session) -> bool {
	return sess != nil && sess.active
}

@(private = "file")
_session_free_payloads :: proc(sess: ^Edit_Session) {
	for &e in sess.entries {
		if e.old_json != nil {
			delete(e.old_json)
			e.old_json = nil
		}
	}
}

@(private = "file")
_session_reset :: proc(sess: ^Edit_Session) {
	if sess.entries != nil do delete(sess.entries)
	if len(sess.label) > 0 do delete(sess.label, runtime.default_allocator())
	sess^ = {}
}

// Resolves one target and captures its before-state. Where the field-vs-whole
// decision is made.
@(private = "file")
_entry_begin :: proc(t: Edit_Target) -> (_Edit_Entry, bool) {
	switch t.kind {
	case .None:
		return {}, false

	case .Asset:
		// Asset documents are applied through the asset hook, which replaces the
		// whole document — there is no field-level form.
		if t.asset_tid == nil do return {}, false
		doc_ptr := _asset_doc_ptr(t.asset_guid, t.asset_doc)
		if doc_ptr == nil do return {}, false
		old := capture_json(doc_ptr, t.asset_tid)
		if old == nil do return {}, false
		return _Edit_Entry{
			target = make_asset_target(t.asset_guid, t.asset_tid, t.asset_doc),
			old_json = old,
			ptr = doc_ptr,
		}, true

	case .Raw:
		if t.raw_ptr == nil || t.raw_tid == nil do return {}, false
		base := t.raw_ptr
		field_ptr := t.field_ptr
		field_tid := t.field_tid
		offset := uintptr(0)
		if field_ptr == nil || !_ptr_within(base, t.raw_tid, field_ptr, field_tid) {
			field_ptr = base
			field_tid = t.raw_tid
		} else {
			offset = uintptr(field_ptr) - uintptr(base)
		}
		old := capture_json(field_ptr, field_tid)
		if old == nil do return {}, false
		return _Edit_Entry{
			target = make_raw_target(base, offset, field_tid),
			old_json = old,
			ptr = field_ptr,
		}, true

	case .Pooled:
		w := engine.ctx_world()
		if w == nil do return {}, false
		base := engine.world_pool_get(w, t.handle)
		if base == nil do return {}, false
		owner_tid := engine.get_typeid_by_type_key(t.handle.type_key)
		if owner_tid == nil do return {}, false

		field_ptr := t.field_ptr
		field_tid := t.field_tid
		offset := uintptr(0)

		// THE granularity rule. A field outside the component's own storage —
		// an element of a dynamic array, which lives in its own allocation —
		// cannot be named by an offset from the base, so the whole component is
		// recorded instead. Doing this here rather than at the call site is what
		// stops two callers disagreeing about the same field.
		if field_ptr == nil || !_ptr_within(base, owner_tid, field_ptr, field_tid) {
			field_ptr = base
			field_tid = owner_tid
		} else {
			offset = uintptr(field_ptr) - uintptr(base)
		}

		old := capture_json(field_ptr, field_tid)
		if old == nil do return {}, false
		return _Edit_Entry{
			target = make_pooled_target(t.handle, offset, field_tid),
			old_json = old,
			ptr = field_ptr,
		}, true

	case .Scene:
		if t.scene_ptr == nil || t.field_ptr == nil || t.field_tid == nil do return {}, false
		if !_ptr_within(t.scene_ptr, typeid_of(engine.Scene), t.field_ptr, t.field_tid) do return {}, false
		offset := uintptr(t.field_ptr) - uintptr(t.scene_ptr)
		old := capture_json(t.field_ptr, t.field_tid)
		if old == nil do return {}, false
		return _Edit_Entry{
			target = make_scene_target(t.scene_ptr, offset, t.field_tid),
			old_json = old,
			ptr = t.field_ptr,
		}, true
	}
	return {}, false
}

// Whether `field` (of size field_tid) lies entirely inside `base` (of size
// base_tid). A field-level undo target is an offset from the base, so this is
// exactly the condition under which such a target is meaningful.
@(private = "file")
_ptr_within :: proc(base: rawptr, base_tid: typeid, field: rawptr, field_tid: typeid) -> bool {
	if base == nil || field == nil || base_tid == nil || field_tid == nil do return false
	bti := type_info_of(base_tid)
	fti := type_info_of(field_tid)
	if bti == nil || fti == nil do return false
	lo := uintptr(base)
	hi := lo + uintptr(bti.size)
	p := uintptr(field)
	return p >= lo && p + uintptr(fti.size) <= hi
}

// The live document pointer for an asset guid, via the same hook the asset
// apply path uses. nil when the inspector has no document open for it.
@(private = "file")
_asset_doc_ptr :: proc(guid: engine.Asset_GUID, doc: Doc_Kind) -> rawptr {
	if _asset_doc_lookup == nil do return nil
	return _asset_doc_lookup(guid, doc)
}

// Installed by the inspector at init, like set_asset_apply — the undo package
// cannot import the inspector.
@(private)
_asset_doc_lookup: proc(guid: engine.Asset_GUID, doc: Doc_Kind) -> rawptr

set_asset_doc_lookup :: proc(fn: proc(guid: engine.Asset_GUID, doc: Doc_Kind) -> rawptr) {
	_asset_doc_lookup = fn
}
