package cad_csg_editor

// Role- and Kind-aware custom Inspector for `cad_csg.CSGVolume`.
// Replaces the raw 18-field reflection dump so:
//   - `Collision_Only` / `Trigger_Volume` shows only role, collision channels/masks, surface tag, and brushes.
//   - `Brush_Volume` hides all Faker Mesh fields and Faker-only flags.
//   - `Faker_Mesh` exposes its optional `CSG_Faker_State` payload (mesh/margin/offset/rot/scale + Faker flags)
//     in a dedicated section without bloating non-Faker volumes.
//   - Destruction settings live in a clean collapsible section on `Solid_Rendered` volumes.

import "core:fmt"
import "core:strings"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import "haati:editor/inspector"
import thm "haati:editor/theme"
import "haati:editor/undo"
import cad_csg "haati:packages/cad_csg"

@(phase={key=engine.Phase.EditorInit, order=2, mode=Editor})
_cad_csg_inspector_install :: proc() {
	inspector.add_component_wrapper(typeid_of(cad_csg.CSGVolume), _csg_volume_inspector)
}

@(private = "file")
_draw_prop_if_matches :: proc(
	comp_p:    inspector.Property,
	field:     string,
	label:     string,
) -> bool {
	if inspector.filter_is_active() {
		if !inspector.filter_matches(field, label, "CSGVolume", false) {
			return false
		}
	}
	fp, err := inspector.property(comp_p, field)
	if err != .None do return false
	return inspector.property_row(fp, label)
}

@(private = "file")
_draw_filtered_flags_combo :: proc(
	vol:      ^cad_csg.CSGVolume,
	comp_h:   engine.Handle,
	label:    cstring,
	allowed:  []cad_csg.CSG_Volume_Flag,
) -> bool {
	if inspector.filter_is_active() {
		if !inspector.filter_matches("flags", string(label), "CSGVolume", false) {
			return false
		}
	}

	sb := strings.builder_make(0, 64, context.temp_allocator)
	active_cnt := 0
	for fl in allowed {
		if fl in vol.flags {
			if active_cnt > 0 && active_cnt < 2 do strings.write_string(&sb, ", ")
			if active_cnt < 2 do fmt.sbprintf(&sb, "%v", fl)
			active_cnt += 1
		}
	}
	preview: cstring = "None"
	if active_cnt > 2 {
		preview = fmt.ctprintf("%d active", active_cnt)
	} else if active_cnt > 0 {
		preview = strings.clone_to_cstring(strings.to_string(sb), context.temp_allocator)
	}

	changed := false
	uid := inspector.field_row(label)
	if im.BeginCombo(uid, preview, {}) {
		for fl in allowed {
			checked := fl in vol.flags
			item_lbl := fmt.ctprintf("%v", fl)
			if im.Checkbox(item_lbl, &checked) {
				sess := undo.edit_session_begin({undo.edit_target_pooled(comp_h, &vol.flags, typeid_of(cad_csg.CSG_Volume_Flags))}, "Edit CSG Flags")
				if checked {
					vol.flags += {fl}
				} else {
					vol.flags -= {fl}
				}
				undo.edit_session_end(&sess)
				inspector.mark_inspector_changed()
				changed = true
			}
		}
		im.EndCombo()
	}
	return changed
}

@(private = "file")
_csg_volume_inspector :: proc(ctx: ^inspector.Component_Ctx) {
	vol := cast(^cad_csg.CSGVolume)ctx.ptr
	if vol == nil {
		inspector.draw(ctx)
		return
	}

	comp_h: engine.Handle
	if o, ok := undo.current_owner(); ok && o.kind == .Pooled {
		comp_h = o.handle
	} else if vol.owner != {} {
		if ch, _ := engine.transform_get_comp(engine.Transform_Handle(vol.owner), cad_csg.CSGVolume); ch.handle != {} {
			comp_h = ch.handle
		}
	}
	comp_p, p_ok := inspector.inspect_comp(comp_h)
	if !p_ok {
		inspector.draw(ctx)
		return
	}

	prev_role   := vol.volume_role
	prev_kind   := vol.kind
	prev_preset := vol.material_preset
	prev_chunk  := vol.chunk_size

	need_rebuild  := false
	need_collider := false
	pal := thm.palette()
	filtering := inspector.filter_is_active()

	// ── 1. Core Identity & Collision (all roles/kinds) ────────────────────────
	if _draw_prop_if_matches(comp_p, "volume_role", "Volume Role") {
		need_rebuild  = true
		need_collider = true
	}
	if _draw_prop_if_matches(comp_p, "kind", "Kind") {
		if vol.kind == .Faker_Mesh {
			_ = cad_csg.csg_ensure_faker(vol)
		}
		need_rebuild  = true
		need_collider = true
	}
	if _draw_prop_if_matches(comp_p, "collision_channel", "Collision Channel") do need_collider = true
	if _draw_prop_if_matches(comp_p, "blocks_channels", "Blocks Channels")     do need_collider = true
	if _draw_prop_if_matches(comp_p, "collision_mask", "Collision Mask")       do need_collider = true
	_ = _draw_prop_if_matches(comp_p, "surface_tag", "Surface Tag")

	// ── 2. Non-rendered Collision / Trigger Volumes (minimal view) ────────────
	if vol.volume_role != .Solid_Rendered {
		trigger_flags := [?]cad_csg.CSG_Volume_Flag{.Dynamic_Rigidbody}
		if _draw_filtered_flags_combo(vol, comp_h, "Flags", trigger_flags[:]) {
			need_collider = true
		}
		if vol.kind == .Brush_Volume {
			if _draw_prop_if_matches(comp_p, "brushes", "Brushes") {
				need_rebuild  = true
				need_collider = true
			}
		}
		if !filtering {
			role_hint: cstring = "Invisible Collision Volume (render & destruction fields hidden)" if vol.volume_role == .Collision_Only else "Overlap Trigger Volume (render & destruction fields hidden)"
			im.TextColored(pal.text_muted, role_hint)
		}
	} else {
		// ── 3. Solid Rendered Volume ──────────────────────────────────────────
		if _draw_prop_if_matches(comp_p, "material_preset", "Material Preset") {
			need_rebuild = true
		}

		// Flags filtered by kind so Brush Volumes never expose Faker-only flags.
		if vol.kind == .Faker_Mesh {
			faker_vol_flags := [?]cad_csg.CSG_Volume_Flag{
				.Dynamic_Rigidbody,
				.Soft_Deform,
				.Spawn_Debris,
				.Preserve_Craters,
				.Cast_Planar_Shadows,
				.Faker_Hide_Outer_Shell,
				.Faker_Render_Cut_Interior,
				.Faker_Transfer_Dents,
				.Faker_Split_On_Slice,
				.Faker_Prune_Empty_Lips,
			}
			if _draw_filtered_flags_combo(vol, comp_h, "Flags", faker_vol_flags[:]) {
				need_rebuild  = true
				need_collider = true
			}
		} else {
			brush_vol_flags := [?]cad_csg.CSG_Volume_Flag{
				.Dynamic_Rigidbody,
				.Soft_Deform,
				.Spawn_Debris,
				.Preserve_Craters,
				.Cast_Planar_Shadows,
			}
			if _draw_filtered_flags_combo(vol, comp_h, "Flags", brush_vol_flags[:]) {
				need_rebuild  = true
				need_collider = true
			}
		}

		switch vol.kind {
		case .Brush_Volume:
			if _draw_prop_if_matches(comp_p, "chunk_size", "Chunk Size") {
				need_rebuild  = true
				need_collider = true
			}
			if _draw_prop_if_matches(comp_p, "brushes", "Brushes") {
				need_rebuild  = true
				need_collider = true
			}

		case .Faker_Mesh:
			fk := cad_csg.csg_ensure_faker(vol)
			faker_flags := im.TreeNodeFlags{.DefaultOpen, .SpanAvailWidth}
			if filtering do im.SetNextItemOpen(true, .Always)
			if im.TreeNodeEx("Faker Mesh##csg_faker_sec", faker_flags) {
				// Source mesh summary row
				mesh_lbl: cstring = "<None>"
				if !engine.asset_guid_is_empty(fk.mesh_guid) {
					if mpath, pok := engine.asset_db_get_path(auto_cast fk.mesh_guid); pok && len(mpath) > 0 {
						mesh_lbl = strings.clone_to_cstring(mpath, context.temp_allocator)
					} else {
						mesh_lbl = fmt.ctprintf("0x%X", fk.mesh_guid)
					}
				}
				_ = inspector.field_row("Source Mesh")
				im.AlignTextToFramePadding()
				im.TextColored(pal.text_secondary, mesh_lbl)

				fk_changed := false
				if !filtering || inspector.filter_matches("margin", "Faker Margin", "CSGVolume", false) {
					uid := inspector.field_row("Margin (m)")
					v := fk.margin
					if im.SliderFloat(uid, &v, 0.0, 0.25, "%.3f") {
						sess := undo.edit_session_begin({undo.edit_target_whole(comp_h)}, "Edit Faker Margin")
						fk.margin = v
						undo.edit_session_end(&sess)
						fk_changed = true
					}
				}
				if !filtering || inspector.filter_matches("mesh_offset", "Mesh Offset", "CSGVolume", false) {
					uid := inspector.field_row("Mesh Offset")
					v := fk.mesh_offset
					if im.DragFloat3(uid, &v, 0.01, -25.0, 25.0, "%.3f") {
						sess := undo.edit_session_begin({undo.edit_target_whole(comp_h)}, "Edit Faker Offset")
						fk.mesh_offset = v
						undo.edit_session_end(&sess)
						fk_changed = true
					}
				}
				if !filtering || inspector.filter_matches("mesh_rot_deg", "Mesh Rot (deg)", "CSGVolume", false) {
					uid := inspector.field_row("Mesh Rot (deg)")
					v := fk.mesh_rot_deg
					if im.DragFloat3(uid, &v, 0.5, -180.0, 180.0, "%.1f") {
						sess := undo.edit_session_begin({undo.edit_target_whole(comp_h)}, "Edit Faker Rotation")
						fk.mesh_rot_deg = v
						undo.edit_session_end(&sess)
						fk_changed = true
					}
				}
				if !filtering || inspector.filter_matches("mesh_scale", "Mesh Scale", "CSGVolume", false) {
					uid := inspector.field_row("Mesh Scale")
					v := fk.mesh_scale
					if im.DragFloat3(uid, &v, 0.01, 0.01, 50.0, "%.3f") {
						sess := undo.edit_session_begin({undo.edit_target_whole(comp_h)}, "Edit Faker Scale")
						fk.mesh_scale = v
						undo.edit_session_end(&sess)
						fk_changed = true
					}
				}
				if fk_changed {
					vol.runtime_flags += {.GPU_Dirty}
					need_collider = true
					inspector.mark_inspector_changed()
				}
				im.TreePop()
			}

		case .Ghoul_Bone:
			if !filtering {
				im.TextColored(pal.text_muted, "Ghoul Skeletal Bone Volume (bone-attached CSG cuts)")
			}
			if len(vol.brushes) > 0 {
				if _draw_prop_if_matches(comp_p, "brushes", "Brushes") {
					need_rebuild  = true
					need_collider = true
				}
			}
		}

		// ── 4. Collapsible Destruction Section ────────────────────────────────
		destr_match := !filtering ||
			inspector.filter_matches("destruction_backend", "Destruction Backend", "CSGVolume", false) ||
			inspector.filter_matches("blast_resistance", "Blast Resistance", "CSGVolume", false) ||
			inspector.filter_matches("damage_strain_threshold", "Damage Strain Threshold", "CSGVolume", false)
		if destr_match {
			if filtering do im.SetNextItemOpen(true, .Always)
			if im.TreeNodeEx("Destruction##csg_destr_sec", {.SpanAvailWidth}) {
				_ = _draw_prop_if_matches(comp_p, "destruction_backend", "Backend")
				_ = _draw_prop_if_matches(comp_p, "blast_resistance", "Blast Resistance")
				_ = _draw_prop_if_matches(comp_p, "damage_strain_threshold", "Strain Threshold")
				im.TreePop()
			}
		}
	}

	if vol.volume_role != prev_role || vol.kind != prev_kind || vol.material_preset != prev_preset || vol.chunk_size != prev_chunk {
		need_rebuild  = true
		need_collider = true
	}

	if need_rebuild {
		vol.runtime_flags += {.GPU_Dirty}
		cad_csg.csg_volume_rebuild(vol)
	}
	if need_collider {
		cad_csg.csg_volume_sync_colliders_only(vol)
	}
	if need_rebuild || need_collider {
		if sc := engine.sm_scene_get_active(); sc != nil do sc.dirty = true
	}
}
