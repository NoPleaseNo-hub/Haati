package tests

import "core:path/filepath"
import "core:strings"
import "core:testing"
import fe "haati:editor/file_explorer"
import inspector "haati:editor/inspector"
import mat_studio "haati:editor/material_studio"
import engine "haati:engine"

@(test)
test_ux_mat_v2_pin_layout_no_clip_or_overlap :: proc(t: ^testing.T) {
	// Long output pin names like `vertex_color` and `world_normal` must sit cleanly
	// inside the right padding (`node_left + node_w - pad_x`) without overlapping the
	// right port dot or colliding with left input controls across zoom levels.
	for zm in ([?]f32{0.5, 1.0, 1.5, 2.0}) {
		pad_x := f32(14.0) * zm
		left_w := f32(140.0) * zm
		out_w := f32(110.0) * zm // e.g. `vertex_color` or `world_normal`

		min_w_c := mat_studio.mat_v2_compute_node_min_width(left_w, out_w, zm, 226.0)
		node_w := min_w_c * zm
		node_left := f32(100.0)
		left_end := node_left + pad_x + left_w

		out_x := mat_studio.mat_v2_output_label_x(node_left, node_w, pad_x, left_end, out_w, zm)
		testing.expectf(t, out_x >= left_end + 13.5 * zm,
			"zoom=%.2f: output label X (%.1f) collided with left input end (%.1f)", zm, out_x, left_end)
		testing.expectf(t, out_x + out_w <= node_left + node_w - pad_x + 0.5,
			"zoom=%.2f: output label right edge (%.1f) clipped past node right padding (%.1f)",
			zm, out_x + out_w, node_left + node_w - pad_x)
	}

	// Output-only node (like Surface Input) with zero inputs still right-aligns cleanly inside node border
	out_only_x := mat_studio.mat_v2_output_label_x(200.0, 226.0, 14.0, 214.0, 96.0, 1.0)
	testing.expectf(t, out_only_x + 96.0 <= 200.0 + 226.0 - 14.0 + 0.5,
		"Surface Input output label must not clip right edge: x=%.1f", out_only_x)
	testing.expectf(t, out_only_x >= 214.0,
		"Surface Input output label must stay inside left padding: x=%.1f", out_only_x)
}

@(test)
test_ux_file_explorer_two_root_jail_blocks_desktop_breakout :: proc(t: ^testing.T) {
	eng_root, has_eng := fe.fe_engine_root_dir(context.temp_allocator)
	testing.expect(t, has_eng && eng_root != "", "Engine root must resolve cleanly")
	if !has_eng do return

	// 1. Exact root & nested Engine subdirs must be inside root
	testing.expect(t, fe.fe_path_is_within_root(eng_root, eng_root), "Exact root must be inside itself")
	haati_sub, _ := filepath.join({eng_root, "haati", "shaders"}, context.temp_allocator)
	testing.expect(t, fe.fe_path_is_within_root(haati_sub, eng_root), "Nested engine subfolder must be inside engine root")

	// 2. Parent directory (e.g. Desktop / repo parent) and `..` traversal MUST be blocked
	parent_dir := filepath.dir(eng_root)
	if parent_dir != eng_root && parent_dir != "" {
		testing.expectf(t, !fe.fe_path_is_within_root(parent_dir, eng_root),
			"Parent directory %q must NOT pass root jail for %q", parent_dir, eng_root)
		det_root, allowed := fe.fe_detect_root_for_path(parent_dir)
		_ = det_root
		if !engine.has_active_project() {
			testing.expectf(t, !allowed, "Parent directory %q must be rejected by fe_detect_root_for_path", parent_dir)
		}
	}
	traversal, _ := filepath.join({eng_root, ".."}, context.temp_allocator)
	testing.expect(t, !fe.fe_path_is_within_root(traversal, eng_root), "`..` traversal above engine root must be blocked")

	// 3. Sibling prefix spoof (`Haati_Engine_Other`) MUST be rejected (requires `/` boundary!)
	sibling_spoof := strings.concatenate({eng_root, "_Other"}, context.temp_allocator)
	testing.expect(t, !fe.fe_path_is_within_root(sibling_spoof, eng_root),
		"Sibling prefix directory must NOT bypass root jail")

	// 4. Clamping an escaped path returns cleanly inside allowed roots
	if parent_dir != eng_root && parent_dir != "" && !engine.has_active_project() {
		clamped, resolved_root, was_clamped := fe.fe_clamp_path_to_allowed_roots(parent_dir, .Engine, context.temp_allocator)
		testing.expect(t, was_clamped, "Escaped parent path must be clamped")
		testing.expect(t, resolved_root == .Engine, "Clamped root should resolve to .Engine")
		testing.expect(t, fe.fe_path_is_within_root(clamped, eng_root), "Clamped path must lie within engine root")
	}
}

@(test)
test_ux_file_explorer_virtual_breadcrumbs_strip_os_host_path :: proc(t: ^testing.T) {
	eng_root, has_eng := fe.fe_engine_root_dir(context.temp_allocator)
	testing.expect(t, has_eng && eng_root != "", "Engine root must resolve")
	if !has_eng do return

	nested, _ := filepath.join({eng_root, "haati", "shaders"}, context.temp_allocator)
	crumbs := fe.fe_virtual_breadcrumbs(nested, eng_root, "ENGINE", context.temp_allocator)
	testing.expectf(t, len(crumbs) == 3, "Expected 3 virtual crumbs [ENGINE, haati, shaders], got %d", len(crumbs))
	if len(crumbs) == 3 {
		testing.expect(t, crumbs[0].label == "ENGINE", "Crumb 0 must be virtual root label")
		testing.expect(t, crumbs[1].label == "haati", "Crumb 1 must be 'haati'")
		testing.expect(t, crumbs[2].label == "shaders", "Crumb 2 must be 'shaders'")
		for c in crumbs {
			testing.expectf(t, fe.fe_path_is_within_root(c.disk_path, eng_root),
				"Breadcrumb %q disk_path %q must stay strictly inside engine root", c.label, c.disk_path)
			testing.expect(t, !strings.equal_fold(c.label, "Desktop") && !strings.equal_fold(c.label, "Users"),
				"Virtual breadcrumbs must never expose OS host folders like Desktop or Users")
		}
	}

	vdisp := fe.fe_virtual_display_path(nested, .Engine, eng_root, context.temp_allocator)
	testing.expectf(t, vdisp == "Engine://haati/shaders", "Expected 'Engine://haati/shaders', got %q", vdisp)
}

@(test)
test_ux_shared_asset_picker_focus_and_classification :: proc(t: ^testing.T) {
	// Arrow focus stepping clamps cleanly at bounds and handles empty lists safely
	testing.expect(t, inspector.asset_picker_step_focus(-1, 0, 1) == -1, "Empty list must keep focus -1")
	testing.expect(t, inspector.asset_picker_step_focus(-1, 5, 1) == 0, "Down from -1 enters index 0")
	testing.expect(t, inspector.asset_picker_step_focus(-1, 5, -1) == 4, "Up from -1 wraps to last index")
	testing.expect(t, inspector.asset_picker_step_focus(0, 5, -1) == 0, "Up at top clamps to 0")
	testing.expect(t, inspector.asset_picker_step_focus(4, 5, 1) == 4, "Down at bottom clamps to last")
	testing.expect(t, inspector.asset_picker_step_focus(2, 5, 1) == 3, "Down steps +1")

	k_mesh, _ := inspector.asset_picker_classify_badge(".glb")
	k_tex, _  := inspector.asset_picker_classify_badge("png")
	k_mat, _  := inspector.asset_picker_classify_badge(".mat")
	k_scn, _  := inspector.asset_picker_classify_badge(".scene")
	k_aud, _  := inspector.asset_picker_classify_badge(".wav")
	k_shd, _  := inspector.asset_picker_classify_badge(".glsl")
	k_scr, _  := inspector.asset_picker_classify_badge(".odin")
	k_oth, _  := inspector.asset_picker_classify_badge(".bin")
	testing.expect(t, k_mesh == "3D Mesh", "glb badge mismatch")
	testing.expect(t, k_tex == "Texture", "png badge mismatch")
	testing.expect(t, k_mat == "Material", "mat badge mismatch")
	testing.expect(t, k_scn == "Scene / Prefab", "scene badge mismatch")
	testing.expect(t, k_aud == "Audio", "wav badge mismatch")
	testing.expect(t, k_shd == "Shader", "glsl badge mismatch")
	testing.expect(t, k_scr == "Script", "odin badge mismatch")
	testing.expect(t, k_oth == "Asset", "unknown badge mismatch")
}
