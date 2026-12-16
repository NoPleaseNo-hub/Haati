package plugin_hooks

// =============================================================================
// Core-to-Plugin Editor Hook Registry (L3 EdBase)
// =============================================================================
// Decouples core `haati/editor` packages (Scene viewport, Gizmos, Asset Drop,
// Hierarchy, File Explorer, Material Studio, Window settings) from optional
// domain plugins (`cad_csg`, `control_rig`, `physics3d`, `audio`, `proving_ground`).
//
// Each plugin installs its callbacks during `@(phase={key=engine.Phase.EditorInit})`.
// Every wrapper proc below is nil-safe so disabling or omitting any plugin keeps
// the entire core editor compiling and running cleanly.

import "base:runtime"
import im "haati:external/odin-imgui"
import handles "haati:editor/handles"
import engine "haati:engine"
import gfx "haati:engine/gfx"

// Canonical viewport workspace mode (owned by core editor, persisted in EditorSettings).
Scene_Viewport_Mode :: enum {
	Default,
	Control_Rig,
	UI_Canvas,
	CAD_Blockout,
}

// Canonical character-rig editing sub-mode (owned by core editor, persisted in EditorSettings).
Character_Edit_Mode :: enum {
	Bone_Mode,     // Direct skeleton joint articulation & rest pose editing
	Rig_Controls,  // Posing with Control Rig IK handles (pelvis, hands, feet, look-at)
	Hand_Poses,    // Calibrated Hand Pose Driver & Dynamic Morphing Hand BoxCollider authoring
	Colliders,     // Physics hitbox & ragdoll collider generation, sizing, and editing
}

// Plain data snapshot of a binary `.fmesh` header for File Explorer previews & inspector controls.
Fmesh_Header_Info :: struct {
	hull_count:       i32,
	margin:           f32,
	material_preset:  u8,
	blast_resistance: f32,
	split_on_slice:   bool,
	is_dynamic_rb:    bool,
	mesh_guid:        engine.Asset_GUID,
}

Catalog_PG_Build_Kind :: enum u8 {
	None     = 0,
	Director = 1,
	PBR      = 2,
	Bunker   = 3,
	Outpost  = 4,
	Battle   = 5,
	VFX      = 6,
}

Catalog_Plugin_Preset :: struct {
	name:          string,
	node_name:     string,
	primary_key:   engine.TypeKey,
	keys:          []engine.TypeKey,
	pg_build_kind: Catalog_PG_Build_Kind,
	desc:          string,
}

@(private = "file") _catalog_testing_presets: [16]Catalog_Plugin_Preset
@(private = "file") _catalog_testing_preset_count: int

register_catalog_testing_preset :: proc(preset: Catalog_Plugin_Preset) {
	for i in 0 ..< _catalog_testing_preset_count {
		if _catalog_testing_presets[i].primary_key == preset.primary_key {
			_catalog_testing_presets[i] = preset
			return
		}
	}
	if _catalog_testing_preset_count < len(_catalog_testing_presets) {
		_catalog_testing_presets[_catalog_testing_preset_count] = preset
		_catalog_testing_preset_count += 1
	}
}

catalog_testing_presets :: proc() -> []Catalog_Plugin_Preset {
	return _catalog_testing_presets[:_catalog_testing_preset_count]
}

Cad_Editor_Hooks :: struct {
	left_drawer_wants_mouse:             proc() -> bool,
	get_floating_obstruction_rect:       proc() -> (im.Vec2, im.Vec2, bool),
	draw_left_drawer:                    proc(vp_min, vp_max: im.Vec2, tl_off, tr_off: f32),
	draw_context_menu_filtered:          proc(target: engine.Transform_Handle, terms: []string, match_count: ^int, trigger_first: bool) -> bool,
	draw_context_menu:                   proc(target: engine.Transform_Handle),
	is_cad_tool_active:                  proc() -> bool,
	deactivate_cad_tool:                 proc(),
	is_in_cad_mode:                      proc() -> bool,
	is_cad_tool_busy:                    proc() -> bool,
	is_editing_csg_brush:                proc() -> bool,
	are_transform_tool_hotkeys_enabled:  proc() -> bool,
	are_subtool_number_hotkeys_enabled:  proc() -> bool,
	is_bool_preview_active:              proc() -> bool,
	bool_preview_consumed_escape:        proc() -> bool,
	mesh_editor_owns_viewport:           proc() -> bool,
	mesh_editor_wants_mouse:             proc() -> bool,
	mesh_editor_can_undo:                proc() -> bool,
	mesh_editor_can_redo:                proc() -> bool,
	mesh_editor_undo:                    proc(),
	mesh_editor_redo:                    proc(),
	mesh_editor_has_sub_selection:       proc() -> bool,
	mesh_editor_delete_selection:        proc(),
	cad_sketch_can_undo:                 proc() -> bool,
	cad_sketch_can_redo:                 proc() -> bool,
	cad_sketch_undo:                     proc(),
	cad_sketch_redo:                     proc(),
	draw_gizmos:                         proc(mode: handles.Tool),
	get_object_world_aabb_for_ruler:     proc(tH: engine.Transform_Handle) -> ([3]f32, [3]f32, bool),
	resolve_dropped_material_guid:       proc(raw_path: string) -> (engine.Asset_GUID, engine.Asset_GUID, bool),
	apply_dropped_material_or_texture:   proc(raw_path: string, target_tH: engine.Transform_Handle, drop_ray: engine.Ray, has_ray: bool) -> bool,
	get_selected_csg_material_guid:      proc(tH: engine.Transform_Handle) -> (engine.Asset_GUID, bool),
	apply_material_to_csg_entity:        proc(tH: engine.Transform_Handle, mat_guid: engine.Asset_GUID) -> bool,
	spawn_faker_mesh_from_binary:        proc(pos: [3]f32, path: string) -> engine.Transform_Handle,
	raycast_csg_world:                   proc(ray: engine.Ray) -> ([3]f32, bool),
	is_faker_mesh_entity:                proc(tH: engine.Transform_Handle) -> bool,
	is_faker_mesh_comp_handle:           proc(h: engine.Handle) -> bool,
	set_faker_mesh_guid:                 proc(tH: engine.Transform_Handle, mesh_guid: engine.Asset_GUID) -> bool,
	read_faker_binary_header:            proc(path: string) -> (Fmesh_Header_Info, bool),
	update_faker_binary_settings:        proc(path: string, preset: u8, blast_res: f32, split_on_slice, is_dynamic_rb: bool) -> bool,
	add_box_brush_to_volume:             proc(vol_ptr: rawptr, name: string, subtract: bool, pos, size: [3]f32, color: [4]u8, destructible, anchored: bool),
	rebuild_csg_volume:                  proc(vol_ptr: rawptr),
}

Control_Rig_Editor_Hooks :: struct {
	get_viewport_mode:               proc() -> Scene_Viewport_Mode,
	set_viewport_mode:               proc(m: Scene_Viewport_Mode),
	get_char_edit_mode:              proc() -> Character_Edit_Mode,
	set_char_edit_mode:              proc(m: Character_Edit_Mode),
	is_brush_or_slider_dragging:     proc() -> bool,
	is_rig_gizmo_dragging:           proc() -> bool,
	get_armature_root_bone:          proc(tH: engine.Transform_Handle) -> engine.Transform_Handle,
	rig_controls_mode_active:        proc() -> bool,
	clear_rig_selection_if_any:      proc() -> bool,
	should_suppress_root_trs:        proc(sel: engine.Transform_Handle) -> bool,
	draw_collider_transform_gizmo:   proc(sel: engine.Transform_Handle, mode: handles.Tool),
	end_collider_gizmo_drag:         proc(),
	instantiate_gltf_model_auto:     proc(mesh_guid: engine.Asset_GUID, name: string, parent: engine.Transform_Handle, world_pos: [3]f32, set_pos: bool) -> (engine.Transform_Handle, bool),
	apply_dropped_material_to_rig:   proc(mat_guid: engine.Asset_GUID, target_tH: engine.Transform_Handle, drop_ray: engine.Ray, has_ray: bool) -> bool,
	has_armature_mesh:                  proc(tH: engine.Transform_Handle) -> (exists: bool, enabled: bool),
	set_armature_mesh_enabled:          proc(tH: engine.Transform_Handle, enabled: bool) -> bool,
	extract_posed_local_geometry:       proc(tH: engine.Transform_Handle, allocator: runtime.Allocator) -> (verts: []gfx.Vertex, inds: []u32, ok: bool),
	reset_ghoul_wounds:                 proc(tH: engine.Transform_Handle) -> bool,
	invert_clip_to_control_rig_sequence: proc(ent: engine.Transform_Handle, out_path: string) -> bool,
	invert_clip_blob_for_entity:        proc(ent: engine.Transform_Handle, src_clip_raw: []u8, alloc: runtime.Allocator) -> (out_blob: []u8, ok: bool),
	extract_canonical_control_frame:    proc(ent: engine.Transform_Handle, out_vals: []f32) -> int,
	apply_canonical_control_frame:      proc(ent: engine.Transform_Handle, vals: []f32) -> bool,
	extract_preview_spine_chest:        proc(ent: engine.Transform_Handle) -> (spine_pos, chest_pos: [3]f32, ok: bool),
	apply_preview_spine_chest:          proc(ent: engine.Transform_Handle, spine_pos, chest_pos: [3]f32),
}

Motion_Editor_Hooks :: struct {
	open_clip_path:          proc(path: string) -> bool,
	open_clip_guid:          proc(guid: engine.Asset_GUID, target_entity: engine.Transform_Handle) -> bool,
	is_auto_key_armed:       proc() -> bool,
	record_control_channels: proc(owner: engine.Transform_Handle, channel_ids: []u16, values: []f32) -> int,
	is_focused:              proc() -> bool,
	has_unsaved_changes:     proc() -> bool,
	save_active:             proc() -> bool,
	undo_active:             proc() -> bool,
	redo_active:             proc() -> bool,
	can_undo:                proc() -> bool,
	can_redo:                proc() -> bool,
	apply_preview:           proc() -> bool,
	restore_preview:         proc(),
	notify_rig_edited:       proc(),
	is_preview_active:       proc() -> bool,
}

Physics_Editor_Hooks :: struct {
	apply_dropped_material_to_rope: proc(mat_guid: engine.Asset_GUID, target_tH: engine.Transform_Handle) -> bool,
	spring_arm_child_local_offset:  proc(parent_tH: engine.Transform_Handle) -> ([3]f32, bool),
}

Audio_Probe_Info :: struct {
	duration_sec: f32,
	sample_rate:  int,
	channels:     int,
	waveform:     [32]f32,
	ok:           bool,
}

Audio_Preview_Hooks :: struct {
	preview_playing:  proc(guid: engine.Asset_GUID) -> bool,
	preview_play:     proc(guid: engine.Asset_GUID) -> bool,
	preview_stop:     proc(),
	decode_file_f32:  proc(path: string, allocator: runtime.Allocator) -> (pcm: []f32, channels: int, freq: int, ok: bool),
	probe_audio_file: proc(path: string) -> Audio_Probe_Info,
	set_play_paused:  proc(paused: bool),
}

cad:              Cad_Editor_Hooks
rig:              Control_Rig_Editor_Hooks
phys:             Physics_Editor_Hooks
audio:            Audio_Preview_Hooks
motion:           Motion_Editor_Hooks
catalog_pg_build: proc(kind: Catalog_PG_Build_Kind, key: engine.TypeKey, ptr: rawptr)

// --- Nil-safe convenience wrappers ---

cad_left_drawer_wants_mouse :: #force_inline proc() -> bool {
	return cad.left_drawer_wants_mouse != nil && cad.left_drawer_wants_mouse()
}

cad_floating_obstruction_rect :: #force_inline proc() -> (im.Vec2, im.Vec2, bool) {
	if cad.get_floating_obstruction_rect == nil do return {}, {}, false
	return cad.get_floating_obstruction_rect()
}

cad_is_tool_active :: #force_inline proc() -> bool {
	return cad.is_cad_tool_active != nil && cad.is_cad_tool_active()
}

cad_deactivate_tool :: #force_inline proc() {
	if cad.deactivate_cad_tool != nil do cad.deactivate_cad_tool()
}

cad_is_in_mode :: #force_inline proc() -> bool {
	return cad.is_in_cad_mode != nil && cad.is_in_cad_mode()
}

cad_is_tool_busy :: #force_inline proc() -> bool {
	return cad.is_cad_tool_busy != nil && cad.is_cad_tool_busy()
}

cad_is_bool_preview_active :: #force_inline proc() -> bool {
	return cad.is_bool_preview_active != nil && cad.is_bool_preview_active()
}

cad_is_editing_brush :: #force_inline proc() -> bool {
	return cad.is_editing_csg_brush != nil && cad.is_editing_csg_brush()
}

cad_mesh_editor_owns_viewport :: #force_inline proc() -> bool {
	return cad.mesh_editor_owns_viewport != nil && cad.mesh_editor_owns_viewport()
}

cad_mesh_editor_wants_mouse :: #force_inline proc() -> bool {
	return cad.mesh_editor_wants_mouse != nil && cad.mesh_editor_wants_mouse()
}

@(private = "file")
_fallback_viewport_mode: Scene_Viewport_Mode

rig_get_viewport_mode :: #force_inline proc() -> Scene_Viewport_Mode {
	if rig.get_viewport_mode == nil do return _fallback_viewport_mode
	return rig.get_viewport_mode()
}

rig_set_viewport_mode :: #force_inline proc(m: Scene_Viewport_Mode) {
	_fallback_viewport_mode = m
	if rig.set_viewport_mode != nil do rig.set_viewport_mode(m)
}

rig_has_armature_mesh :: #force_inline proc(tH: engine.Transform_Handle) -> (exists: bool, enabled: bool) {
	if rig.has_armature_mesh == nil do return false, false
	return rig.has_armature_mesh(tH)
}

rig_set_armature_mesh_enabled :: #force_inline proc(tH: engine.Transform_Handle, enabled: bool) -> bool {
	if rig.set_armature_mesh_enabled == nil do return false
	return rig.set_armature_mesh_enabled(tH, enabled)
}

rig_extract_posed_local_geometry :: #force_inline proc(tH: engine.Transform_Handle, allocator := context.temp_allocator) -> (verts: []gfx.Vertex, inds: []u32, ok: bool) {
	if rig.extract_posed_local_geometry == nil do return nil, nil, false
	return rig.extract_posed_local_geometry(tH, allocator)
}

rig_reset_ghoul_wounds :: #force_inline proc(tH: engine.Transform_Handle) -> bool {
	if rig.reset_ghoul_wounds == nil do return false
	return rig.reset_ghoul_wounds(tH)
}

rig_get_char_edit_mode :: #force_inline proc() -> Character_Edit_Mode {
	if rig.get_char_edit_mode == nil do return .Rig_Controls
	return rig.get_char_edit_mode()
}

rig_set_char_edit_mode :: #force_inline proc(m: Character_Edit_Mode) {
	if rig.set_char_edit_mode != nil do rig.set_char_edit_mode(m)
}

rig_is_brush_or_slider_dragging :: #force_inline proc() -> bool {
	return rig.is_brush_or_slider_dragging != nil && rig.is_brush_or_slider_dragging()
}

rig_is_gizmo_dragging :: #force_inline proc() -> bool {
	return rig.is_rig_gizmo_dragging != nil && rig.is_rig_gizmo_dragging()
}

rig_get_armature_root_bone :: #force_inline proc(tH: engine.Transform_Handle) -> engine.Transform_Handle {
	if rig.get_armature_root_bone == nil do return {}
	return rig.get_armature_root_bone(tH)
}

rig_invert_clip_blob_for_entity :: #force_inline proc(ent: engine.Transform_Handle, src_clip_raw: []u8, alloc := context.temp_allocator) -> ([]u8, bool) {
	if rig.invert_clip_blob_for_entity == nil do return nil, false
	return rig.invert_clip_blob_for_entity(ent, src_clip_raw, alloc)
}

rig_extract_canonical_control_frame :: #force_inline proc(ent: engine.Transform_Handle, out_vals: []f32) -> int {
	if rig.extract_canonical_control_frame == nil do return 0
	return rig.extract_canonical_control_frame(ent, out_vals)
}

rig_apply_canonical_control_frame :: #force_inline proc(ent: engine.Transform_Handle, vals: []f32) -> bool {
	if rig.apply_canonical_control_frame == nil do return false
	return rig.apply_canonical_control_frame(ent, vals)
}

rig_extract_preview_spine_chest :: #force_inline proc(ent: engine.Transform_Handle) -> (spine_pos, chest_pos: [3]f32, ok: bool) {
	if rig.extract_preview_spine_chest == nil do return {}, {}, false
	return rig.extract_preview_spine_chest(ent)
}

rig_apply_preview_spine_chest :: #force_inline proc(ent: engine.Transform_Handle, spine_pos, chest_pos: [3]f32) {
	if rig.apply_preview_spine_chest != nil do rig.apply_preview_spine_chest(ent, spine_pos, chest_pos)
}

motion_open_clip_path :: #force_inline proc(path: string) -> bool {
	if motion.open_clip_path == nil do return false
	return motion.open_clip_path(path)
}

motion_open_clip_guid :: #force_inline proc(guid: engine.Asset_GUID, target_entity: engine.Transform_Handle = {}) -> bool {
	if motion.open_clip_guid == nil do return false
	return motion.open_clip_guid(guid, target_entity)
}

motion_is_auto_key_armed :: #force_inline proc() -> bool {
	return motion.is_auto_key_armed != nil && motion.is_auto_key_armed()
}

motion_record_control_channels :: #force_inline proc(owner: engine.Transform_Handle, channel_ids: []u16, values: []f32) -> int {
	if motion.record_control_channels == nil do return 0
	return motion.record_control_channels(owner, channel_ids, values)
}

motion_apply_preview :: #force_inline proc() -> bool {
	return motion.apply_preview != nil && motion.apply_preview()
}

motion_restore_preview :: #force_inline proc() {
	if motion.restore_preview != nil do motion.restore_preview()
}

motion_notify_rig_edited :: #force_inline proc() {
	if motion.notify_rig_edited != nil do motion.notify_rig_edited()
}

motion_is_preview_active :: #force_inline proc() -> bool {
	return motion.is_preview_active != nil && motion.is_preview_active()
}
