package material_studio

// =============================================================================
// SHADER STUDIO V2 — VISUAL GRAPH, SHARED GLSL CODE CANVAS & LIVE 3D PREVIEW
// (`mat_studio_v2.odin`)
// =============================================================================
// Reuses Haati's shared editor architecture:
//   - `code_canvas.canvas_draw_surface` + `cc.glsl_language_profile()` for GLSL editing
//   - `node_canvas.Async_Code_Graph_Sync(Mat_Graph_V2)` for background `.shader.glsl` <-> graph sync
//   - `node_canvas` (`Node_Canvas`, `canvas_node_block_begin/end`, `canvas_draw_wire`) for graph rendering
//   - `gfx.Render_Target` + `gfx.shader_register_or_replace_fragment` + `gfx.set_preview_debug_mode`
//     for live 3D material preview with PBR channel inspection!
// Zero JSON! Zero `context.allocator =` mutations!

import "base:runtime"
import "core:encoding/uuid"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import cc "haati:editor/code_canvas"
import icons "haati:editor/icons"
import inspector "haati:editor/inspector"
import nc "haati:editor/node_canvas"
import hooks "haati:editor/plugin_hooks"
import thm "haati:editor/theme"
import undo "haati:editor/undo"
import widgets "haati:editor/widgets"
import engine "haati:engine"
import gfx "haati:engine/gfx"
import asset_pipeline "haati:engine_editor/asset_pipeline"
import im "haati:external/odin-imgui"

// Cross-editor integration hooks wired by `file_explorer` (zero circular imports).
on_material_saved:      proc()
get_selected_file_path: proc(alloc := context.temp_allocator) -> (string, bool)

@(private = "package")
_notify_material_saved :: proc() {
	if on_material_saved != nil do on_material_saved()
}

@(private = "package")
_record_overwatch :: proc(detail: string) {
	engine.overwatch_record_event(.User_Action, "MaterialStudio", detail)
}

Mat_Studio_View_Mode :: enum u8 {
	Split      = 0,
	Graph_Only = 1,
	Code_Only  = 2,
}

@(private = "package")
_Mat_Undo_Entry :: struct {
	is_inspector: bool,
	graph:        Mat_Graph_V2,
	mat_guid:     engine.Asset_GUID,
	mat_path:     string,
	mat_val:      engine.Material,
}

@(private = "file")
_mat_undo_entry_destroy :: proc(e: ^_Mat_Undo_Entry) {
	if e == nil do return
	if e.is_inspector {
		if e.mat_path != "" do delete(e.mat_path, runtime.default_allocator())
		engine.material_destroy_with(&e.mat_val, runtime.default_allocator())
	} else {
		mat_graph_v2_destroy(&e.graph)
	}
	e^ = {}
}

@(private = "file")
_MAT_UNDO_MAX :: 48

@(private = "package")
_Studio_V2_State :: struct {
	initialized:          bool,
	session_gen:          u64,
	catalog:              GLSL_Node_Catalog,
	graph:                Mat_Graph_V2,
	cv:                   nc.Node_Canvas,
	code:                 cc.Canvas,
	code_init:            bool,
	async_sync:           nc.Async_Code_Graph_Sync(Mat_Graph_V2),
	view_mode:            Mat_Studio_View_Mode,
	code_split_w:         f32,
	diagnostics:          []cc.Canvas_Diagnostic,

	// Active asset paths
	active_mat_path:           string,
	active_shader_path:        string,
	active_mat_guid:           engine.Asset_GUID,
	pending_disk_flush:        bool,
	code_dirty:                bool,
	edit_rev:                  u64,
	pending_switch_path:       string,
	open_unsaved_switch_modal: bool,
	inline_drag_undo_pushed:   bool,
	raw_shader_unliftable:     bool,

	// Graph interaction state
	wire_drag_active:     bool,
	wire_drag_src_node:   i32,
	wire_drag_src_pin:    i32,
	wire_drag_from_pos:   im.Vec2,
	wire_drag_color:      im.Vec4,
	add_menu_pos_world:   [2]f32,
	add_menu_search_buf:  [96]u8,
	sampler_search_buf:   [64]u8,
	selected_node_id:     i32,
	dragging_node_id:     i32,
	last_f7_frame:        i32,

	// Self-contained Graph + Inspector Undo / Redo stacks (zero leakage into 3D Scene undo!)
	undo_stack:           [dynamic]_Mat_Undo_Entry,
	redo_stack:           [dynamic]_Mat_Undo_Entry,
	left_drag_undo_armed: bool,

	// Live 3D Preview state
	preview_rt:                ^gfx.Render_Target,
	preview_sphere:            gfx.Mesh,
	preview_cube:              gfx.Mesh,
	preview_plane:             gfx.Mesh,
	preview_meshes_init:       bool,
	preview_custom_mesh_guid:  engine.Asset_GUID,
	preview_custom_mesh_part:  i32,
	preview_custom_mesh_label: string,
	preview_mesh_search_buf:   [64]u8,
	preview_yaw:               f32,
	preview_pitch:             f32,
	preview_zoom:              f32,
	preview_shader_ready:      bool,
	preview_shader_rev:        u64,
	preview_has_ubo:           bool,
	preview_block_size:        u32,
	preview_props:             [dynamic]engine.Shader_Property,
	preview_compile_pending:   bool,
	preview_compile_at:        f64,
	preview_paused:            bool,
	preview_frozen_time:       f32,
	preview_last_key:          u64,
	preview_key_valid:         bool,

	// Window focus / hover tracking for editor Edit menu routing
	window_hovered:       bool,
	window_focused:       bool,
	code_pane_focused:    bool,
	focus_frame:          u64,

	// Status banner
	status_text:          string,
	status_is_err:        bool,
}

@(private = "package")
_studio_v2: _Studio_V2_State

// -----------------------------------------------------------------------------
// Async Code <-> Graph Sync Callbacks (shared `nc.Async_Code_Graph_Sync`)
// -----------------------------------------------------------------------------

@(private = "file")
_v2_sync_clone :: proc(src: ^Mat_Graph_V2, alloc: runtime.Allocator) -> Mat_Graph_V2 {
	return mat_graph_v2_clone(src, alloc)
}

@(private = "file")
_v2_sync_destroy :: proc(g: ^Mat_Graph_V2) {
	mat_graph_v2_destroy(g)
}

@(private = "file")
_v2_sync_transfer_layout :: proc(dst, prev: ^Mat_Graph_V2) -> int {
	return mat_v2_transfer_layout(dst, prev)
}

@(private = "file")
_v2_sync_lift_worker :: proc(
	path_cp:     string,
	gname_cp:    string,
	src_cp:      string,
	has_snap:    bool,
	snap_g:      ^Mat_Graph_V2,
	arena_alloc: runtime.Allocator,
) -> nc.Async_Sync_Lift_Result(Mat_Graph_V2) {
	res: nc.Async_Sync_Lift_Result(Mat_Graph_V2)
	// Build a temporary thread-local catalog in `arena_alloc` so we never race UI refreshes!
	local_cat: GLSL_Node_Catalog
	glsl_catalog_refresh(&local_cat, "assets/shaders/lib", arena_alloc)

	lifted, lok, eline, emsg := mat_v2_lift_glsl_to_graph(src_cp, &local_cat, gname_cp, runtime.default_allocator())
	if !lok {
		res.ok          = false
		res.err_line    = eline
		res.err_summary = emsg != "" ? strings.clone(emsg, arena_alloc) : "GLSL syntax incomplete"
		return res
	}
	if has_snap && snap_g != nil {
		res.renamed_count = mat_v2_transfer_layout(&lifted, snap_g)
	} else if path_cp != "" {
		_ = mgraph_load_sidecar(path_cp, &lifted)
	}
	res.graph = lifted
	res.ok    = true
	return res
}

// -----------------------------------------------------------------------------
// Init, Shutdown & Diagnostics Helpers
// -----------------------------------------------------------------------------

@(private = "package")
_studio_v2_set_status :: proc(msg: string, is_err := false) {
	a := runtime.default_allocator()
	if _studio_v2.status_text != "" do delete(_studio_v2.status_text, a)
	_studio_v2.status_text   = msg != "" ? strings.clone(msg, a) : ""
	_studio_v2.status_is_err = is_err
}

@(private = "package")
_studio_v2_set_diagnostics :: proc(diags: []cc.Canvas_Diagnostic) {
	if _studio_v2.diagnostics != nil {
		destroy_canvas_diagnostics(_studio_v2.diagnostics, runtime.default_allocator())
		_studio_v2.diagnostics = nil
	}
	_studio_v2.diagnostics = diags
}

@(private = "package")
_ensure_studio_v2_init :: proc() {
	if _studio_v2.initialized do return
	a := runtime.default_allocator()
	_studio_v2.initialized   = true
	_studio_v2.session_gen   = 1
	_studio_v2.view_mode     = .Split
	_studio_v2.code_split_w  = 420.0
	_studio_v2.preview_yaw   = 0.65
	_studio_v2.preview_pitch = 0.35
	_studio_v2.preview_zoom  = 1.0
	_studio_v2.undo_stack    = make([dynamic]_Mat_Undo_Entry, 0, 16, a)
	_studio_v2.redo_stack    = make([dynamic]_Mat_Undo_Entry, 0, 16, a)

	nc.canvas_init(&_studio_v2.cv)
	glsl_catalog_refresh(&_studio_v2.catalog, "assets/shaders/lib", a)
	mat_graph_v2_make_default(&_studio_v2.graph, &_studio_v2.catalog, "StandardPBR", a)

	init_glsl, _, _ := mat_v2_emit_glsl(&_studio_v2.graph, &_studio_v2.catalog, context.temp_allocator)
	cc.canvas_init(&_studio_v2.code, init_glsl, a)
	_studio_v2.code_init = true

	nc.async_sync_init(
		&_studio_v2.async_sync,
		_v2_sync_lift_worker,
		_v2_sync_clone,
		_v2_sync_destroy,
		_v2_sync_transfer_layout,
		260.0,
		a,
	)
}

@(private = "file")
_clear_undo_redo_stacks :: proc() {
	for &e in _studio_v2.undo_stack do _mat_undo_entry_destroy(&e)
	clear(&_studio_v2.undo_stack)
	for &e in _studio_v2.redo_stack do _mat_undo_entry_destroy(&e)
	clear(&_studio_v2.redo_stack)
	_studio_v2.left_drag_undo_armed = false
}

@(private = "package")
_studio_v2_push_inspector_undo :: proc(mat_path: string, mat_guid: engine.Asset_GUID, before_mat: engine.Material) {
	a := runtime.default_allocator()
	for &e in _studio_v2.redo_stack do _mat_undo_entry_destroy(&e)
	clear(&_studio_v2.redo_stack)
	if len(_studio_v2.undo_stack) >= _MAT_UNDO_MAX {
		_mat_undo_entry_destroy(&_studio_v2.undo_stack[0])
		ordered_remove(&_studio_v2.undo_stack, 0)
	}
	append(&_studio_v2.undo_stack, _Mat_Undo_Entry{
		is_inspector = true,
		mat_guid     = mat_guid,
		mat_path     = mat_path != "" ? strings.clone(mat_path, a) : "",
		mat_val      = engine.material_clone(before_mat, a),
	})
}

@(private = "package")
_studio_v2_push_undo :: proc() {
	_studio_v2.code_dirty = true
	_studio_v2.edit_rev  += 1
	a := runtime.default_allocator()
	for &e in _studio_v2.redo_stack do _mat_undo_entry_destroy(&e)
	clear(&_studio_v2.redo_stack)
	if len(_studio_v2.undo_stack) >= _MAT_UNDO_MAX {
		_mat_undo_entry_destroy(&_studio_v2.undo_stack[0])
		ordered_remove(&_studio_v2.undo_stack, 0)
	}
	append(&_studio_v2.undo_stack, _Mat_Undo_Entry{
		is_inspector = false,
		graph        = mat_graph_v2_clone(&_studio_v2.graph, a),
	})
}

@(private = "package")
_studio_v2_set_preview_reflect :: proc(block_size: u32, props: []engine.Shader_Property) {
	a := runtime.default_allocator()
	for &p in _studio_v2.preview_props {
		if p.name != "" do delete(p.name, a)
	}
	clear(&_studio_v2.preview_props)
	_studio_v2.preview_block_size = block_size
	if _studio_v2.preview_props == nil && len(props) > 0 {
		_studio_v2.preview_props = make([dynamic]engine.Shader_Property, 0, len(props), a)
	}
	for p in props {
		append(&_studio_v2.preview_props, engine.Shader_Property{
			name   = strings.clone(p.name, a),
			offset = p.offset,
			size   = p.size,
		})
	}
}

@(private = "package")
_studio_v2_sync_collapsed_to_canvas :: proc() {
	for &n in _studio_v2.graph.nodes {
		if n.kind == .Comment_Box do continue
		nc.canvas_set_collapsed(&_studio_v2.cv, int(n.id), n.collapsed)
	}
}

@(private = "package")
_studio_v2_reset_canvas_interaction :: proc(clear_layout_caches := false) {
	_studio_v2.selected_node_id     = 0
	_studio_v2.dragging_node_id     = 0
	_studio_v2.wire_drag_active     = false
	_studio_v2.wire_drag_src_node   = 0
	_studio_v2.wire_drag_src_pin    = 0
	_studio_v2.left_drag_undo_armed = false
	nc.canvas_clear_selection(&_studio_v2.cv)
	_studio_v2.cv.marquee_active        = false
	_studio_v2.cv.ctx_hovered_id        = -1
	_studio_v2.cv.ctx_handled           = false
	_studio_v2.cv.suppress_node_drag    = false
	_studio_v2.cv.rmb_pressed_in_canvas = false
	_studio_v2.cv.rmb_pressed_node_id   = -1
	_studio_v2.cv.rmb_pan_travel        = 0
	if clear_layout_caches {
		_studio_v2.cv.pan               = {}
		_studio_v2.cv.zoom              = 1.0
		_studio_v2.cv.default_collapsed = false
		clear(&_studio_v2.cv.collapsed_ids)
		clear(&_studio_v2.cv.node_sizes)
	}
}

@(private = "file")
_hydrate_graph_from_mat :: proc(g: ^Mat_Graph_V2, mat_ptr: ^engine.Material, preserve_existing := false) {
	if g == nil || mat_ptr == nil do return
	_, node_ident, slot_by_node, id_ok, _ := mat_v2_build_node_idents(g, context.temp_allocator)
	for &n in g.nodes {
		canon_name := (id_ok && (n.id in node_ident)) ? node_ident[n.id] : n.var_name
		#partial switch n.kind {
		case .Sampler_Decl:
			if preserve_existing && !engine.asset_guid_is_empty(n.tex_guid) {
				continue
			}
			binding := (id_ok && (n.id in slot_by_node)) ? slot_by_node[n.id] : n.sampler_binding
			if binding == 0 {
				n.tex_guid = mat_ptr.texture
			} else {
				matched := false
				for &mt in mat_ptr.textures {
					if mt.name == canon_name || mt.name == n.var_name {
						n.tex_guid = mt.texture
						matched = true
						break
					}
				}
				if !matched && !preserve_existing do n.tex_guid = {}
			}
		case .Uniform_Param:
			if preserve_existing do continue
			for &mp in mat_ptr.properties {
				if mp.name == canon_name || mp.name == n.var_name {
					n.const_val = mp.value
					break
				}
			}
		}
	}
}

@(private = "file")
_next_unique_var_name :: proc(g: ^Mat_Graph_V2, base: string, alloc := context.temp_allocator) -> string {
	used := make(map[string]bool, len(g.nodes) + 4, context.temp_allocator)
	for &n in g.nodes {
		if n.var_name != "" do used[n.var_name] = true
	}
	if !(base in used) do return strings.clone(base, alloc)
	for suffix := 2; suffix < 9999; suffix += 1 {
		cand := fmt.tprintf("%s_%d", base, suffix)
		if !(cand in used) do return strings.clone(cand, alloc)
	}
	return fmt.aprintf("%s_%d", base, g.next_node_id, allocator = alloc)
}

@(private = "package")
_studio_v2_sync_graph_to_code :: proc(trigger_preview := true, debounce_preview := false) {
	if !_studio_v2.code_init || _studio_v2.raw_shader_unliftable do return
	// Cancel any pending/in-flight code->graph lift so graph edits are never clobbered!
	nc.async_sync_cancel(&_studio_v2.async_sync)
	glsl, ok, err := mat_v2_emit_glsl(&_studio_v2.graph, &_studio_v2.catalog, context.temp_allocator)
	if !ok {
		_studio_v2_set_status(fmt.tprintf("Graph emit error: %s", err), is_err = true)
		return
	}
	if glsl != cc.canvas_text(&_studio_v2.code) {
		cc.canvas_reset_text(&_studio_v2.code, glsl, keep_cursor = true)
	}
	_studio_v2.code_dirty = true
	_studio_v2.edit_rev  += 1
	if trigger_preview {
		if (debounce_preview && im.GetCurrentContext() != nil) || (_mat_sandbox.stage != .Idle && _mat_sandbox.commit_to_disk) {
			_studio_v2.preview_compile_pending = true
			_studio_v2.preview_compile_at      = (debounce_preview && im.GetCurrentContext() != nil) ? im.GetTime() + 0.18 : 0
		} else {
			_studio_v2.preview_compile_pending = false
			_ = _mat_sandbox_start_compile(
				glsl,
				_studio_v2.active_shader_path,
				_studio_v2.active_mat_path,
				_studio_v2.active_mat_guid,
				&_studio_v2.graph,
				commit_to_disk = false,
			)
		}
	}
}

// -----------------------------------------------------------------------------
// Public External Editor API (100% compatible with editor / explorer / hierarchy)
// -----------------------------------------------------------------------------

mat_editor_shutdown :: proc() {
	_mat_sandbox_clear()
	nc.async_sync_shutdown(&_studio_v2.async_sync)
	if _studio_v2.preview_rt != nil {
		gfx.rt_destroy(_studio_v2.preview_rt)
		_studio_v2.preview_rt = nil
	}
	if _studio_v2.preview_meshes_init {
		gfx.mesh_destroy(&_studio_v2.preview_sphere)
		gfx.mesh_destroy(&_studio_v2.preview_cube)
		gfx.mesh_destroy(&_studio_v2.preview_plane)
		_studio_v2.preview_meshes_init = false
	}
	if gfx.device() != nil && gfx.shader_exists(MAT_PREVIEW_SHADER_NAME) {
		gfx.shader_unregister(MAT_PREVIEW_SHADER_NAME)
	}
	_studio_v2.preview_shader_ready = false
	_studio_v2_set_preview_reflect(0, nil)
	delete(_studio_v2.preview_props)
	_studio_v2.preview_props = nil

	a := runtime.default_allocator()
	_studio_v2_set_diagnostics(nil)
	_clear_undo_redo_stacks()
	delete(_studio_v2.undo_stack)
	delete(_studio_v2.redo_stack)
	if _studio_v2.code_init {
		cc.canvas_destroy(&_studio_v2.code)
		_studio_v2.code_init = false
	}
	nc.canvas_destroy(&_studio_v2.cv)
	mat_graph_v2_destroy(&_studio_v2.graph)
	glsl_catalog_destroy(&_studio_v2.catalog)
	if _studio_v2.active_mat_path           != "" do delete(_studio_v2.active_mat_path, a)
	if _studio_v2.active_shader_path        != "" do delete(_studio_v2.active_shader_path, a)
	if _studio_v2.pending_switch_path       != "" do delete(_studio_v2.pending_switch_path, a)
	if _studio_v2.status_text               != "" do delete(_studio_v2.status_text, a)
	if _studio_v2.preview_custom_mesh_label != "" do delete(_studio_v2.preview_custom_mesh_label, a)
	_studio_v2 = {}
}

mat_editor_is_active_this_frame :: proc() -> bool {
	return _studio_v2.focus_frame > 0 && _studio_v2.focus_frame >= gfx.frame_index && (_studio_v2.window_focused || _studio_v2.window_hovered)
}

mat_editor_has_focus :: proc() -> bool {
	return _studio_v2.focus_frame > 0 && _studio_v2.focus_frame >= gfx.frame_index && _studio_v2.window_focused
}

mat_editor_is_hovered_now :: proc() -> bool {
	return _studio_v2.focus_frame > 0 && _studio_v2.focus_frame >= gfx.frame_index && _studio_v2.window_hovered
}

@(private = "package")
_mat_path_is_readonly_engine_pkg :: proc(p: string) -> bool {
	if p == "" do return false
	if engine.has_active_project() {
		return !engine.path_is_writable_in_active_project(p)
	}
	return engine.path_is_readonly_engine_asset(p)
}

@(private = "package")
_mat_apply_bindings_to_material :: proc(
	updated:         ^engine.Material,
	has_primary_tex: bool,
	primary_tex:     engine.Asset_GUID,
	textures:        []engine.Material_Texture,
	properties:      []engine.Material_Property,
	a:               runtime.Allocator,
) {
	if updated == nil do return
	if has_primary_tex {
		updated.texture = primary_tex
	}
	for st in textures {
		found := false
		for &mt in updated.textures {
			if mt.name == st.name {
				mt.texture = st.texture
				found = true
				break
			}
		}
		if !found {
			append(&updated.textures, engine.Material_Texture{
				name    = strings.clone(st.name, a),
				texture = st.texture,
			})
		}
	}
	for sp in properties {
		found := false
		for &mp in updated.properties {
			if mp.name == sp.name {
				mp.value = sp.value
				found = true
				break
			}
		}
		if !found {
			append(&updated.properties, engine.Material_Property{
				name  = strings.clone(sp.name, a),
				value = sp.value,
			})
		}
	}
}

@(private = "package")
_studio_v2_flush_pending_code_lift :: proc() {
	if !_studio_v2.initialized || !_studio_v2.code_init do return
	// First apply any already-completed async lift sitting in the queue!
	if applied, _, _, _ := nc.async_sync_poll_and_apply(&_studio_v2.async_sync, &_studio_v2.graph, _studio_v2.active_shader_path, context.temp_allocator); applied {
		_studio_v2.raw_shader_unliftable = false
		if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			if mat_ptr, lok := engine.material_load(_studio_v2.active_mat_guid); lok && mat_ptr != nil {
				_hydrate_graph_from_mat(&_studio_v2.graph, mat_ptr, preserve_existing = true)
			}
		}
		_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
		clear(&_studio_v2.cv.collapsed_ids)
		clear(&_studio_v2.cv.node_sizes)
		_studio_v2.cv.pan  = _studio_v2.graph.pan
		_studio_v2.cv.zoom = _studio_v2.graph.zoom > 0.05 ? _studio_v2.graph.zoom : 1.0
		_studio_v2_sync_collapsed_to_canvas()
	}
	busy, _, holding_err, _, _, _, _ := nc.async_sync_status(&_studio_v2.async_sync, context.temp_allocator)
	src := cc.canvas_text(&_studio_v2.code)
	if !busy {
		if holding_err || !strings.contains(src, "surface_eval") {
			gname := _studio_v2.graph.shader_name != "" ? _studio_v2.graph.shader_name : "CustomSurface"
			lifted, lok, _, _ := mat_v2_lift_glsl_to_graph(src, &_studio_v2.catalog, gname, runtime.default_allocator())
			if lok {
				_ = mat_v2_transfer_layout(&lifted, &_studio_v2.graph)
				mat_graph_v2_destroy(&_studio_v2.graph)
				_studio_v2.graph = lifted
				_studio_v2.raw_shader_unliftable = false
				if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
					if mat_ptr, mok := engine.material_load(_studio_v2.active_mat_guid); mok && mat_ptr != nil {
						_hydrate_graph_from_mat(&_studio_v2.graph, mat_ptr, preserve_existing = true)
					}
				}
				_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
				clear(&_studio_v2.cv.collapsed_ids)
				clear(&_studio_v2.cv.node_sizes)
				_studio_v2_sync_collapsed_to_canvas()
			} else {
				_studio_v2.raw_shader_unliftable = true
			}
		}
		return
	}
	nc.async_sync_cancel(&_studio_v2.async_sync)
	gname := _studio_v2.graph.shader_name != "" ? _studio_v2.graph.shader_name : "CustomSurface"
	lifted, lok, _, _ := mat_v2_lift_glsl_to_graph(src, &_studio_v2.catalog, gname, runtime.default_allocator())
	if lok {
		_ = mat_v2_transfer_layout(&lifted, &_studio_v2.graph)
		mat_graph_v2_destroy(&_studio_v2.graph)
		_studio_v2.graph = lifted
		_studio_v2.raw_shader_unliftable = false
		if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			if mat_ptr, mok := engine.material_load(_studio_v2.active_mat_guid); mok && mat_ptr != nil {
				_hydrate_graph_from_mat(&_studio_v2.graph, mat_ptr, preserve_existing = true)
			}
		}
		_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
		clear(&_studio_v2.cv.collapsed_ids)
		clear(&_studio_v2.cv.node_sizes)
		_studio_v2_sync_collapsed_to_canvas()
	} else {
		_studio_v2.raw_shader_unliftable = true
	}
}

mat_editor_has_unsaved_changes :: proc() -> bool {
	return _studio_v2.initialized && (_studio_v2.pending_disk_flush || _studio_v2.code_dirty)
}

mat_editor_save_active :: proc(sync_save := false) -> bool {
	if !_studio_v2.initialized do return false
	all_ok := true
	did_any := false
	if _studio_v2.pending_disk_flush {
		if _mat_path_is_readonly_engine_pkg(_studio_v2.active_mat_path) {
			_studio_v2_set_status("Engine material is read-only — clone into project assets/ to save", is_err = true)
			_studio_v2.pending_disk_flush = false
			all_ok = false
		} else if _studio_v2.active_mat_path != "" && !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			if mat_ptr, ok := engine.material_load(_studio_v2.active_mat_guid); ok && mat_ptr != nil {
				if engine.material_save_to_file(_studio_v2.active_mat_path, mat_ptr^) {
					_studio_v2.pending_disk_flush = false
					inspector.asset_doc_sync_material(_studio_v2.active_mat_guid, mat_ptr^, clear_dirty = true)
					did_any = true
				} else {
					all_ok = false
				}
			}
		} else {
			_studio_v2.pending_disk_flush = false
		}
	}
	if _studio_v2.code_dirty && _studio_v2.code_init {
		if _mat_path_is_readonly_engine_pkg(_studio_v2.active_shader_path) || _mat_path_is_readonly_engine_pkg(_studio_v2.active_mat_path) {
			_studio_v2_set_status("Engine material/shader is read-only — clone into project assets/ to save", is_err = true)
			return false
		}
		_studio_v2_flush_pending_code_lift()
		if sync_save {
			target_glsl := _studio_v2.active_shader_path
			if target_glsl == "" {
				_studio_v2_set_status("Shader save blocked: no target .shader.glsl path set", is_err = true)
				return false
			}
			glsl_txt := cc.canvas_text(&_studio_v2.code)
			// Validate GLSL synchronously with real `glslc` + `spirv-cross` BEFORE committing to disk!
			// Allocate diagnostics on `runtime.default_allocator()` because `_studio_v2_set_diagnostics`
			// takes persistent ownership and frees via `runtime.default_allocator()`.
			stem := strings.trim_suffix(filepath.base(target_glsl), filepath.ext(target_glsl))
			if stem == "" do stem = "sync_save_v2"
			comp_res := mat_v2_compile_glsl_sync(glsl_txt, stem, runtime.default_allocator(), target_glsl)
			if comp_res.log_text != "" do delete(comp_res.log_text, runtime.default_allocator())
			if comp_res.reflect_json != "" do delete(comp_res.reflect_json, runtime.default_allocator())
			if !comp_res.ok {
				_studio_v2_set_diagnostics(comp_res.diagnostics)
				_studio_v2_set_status("Shader compile failed — fix GLSL errors before saving", is_err = true)
				return false
			}
			destroy_canvas_diagnostics(comp_res.diagnostics, runtime.default_allocator())
			_studio_v2_set_diagnostics(nil)
			_ = os.make_directory_all(filepath.dir(target_glsl))
			if !engine.os_write_file_atomic(target_glsl, transmute([]u8)glsl_txt) {
				_studio_v2_set_status(fmt.tprintf("Failed writing '%s'", target_glsl), is_err = true)
				return false
			}
			if !_studio_v2.raw_shader_unliftable {
				_ = mgraph_save_sidecar(target_glsl, &_studio_v2.graph)
			}
			_, _ = asset_pipeline.asset_db_register_file(target_glsl)
			_ = asset_pipeline.asset_pipeline_reimport(target_glsl)
			engine.shader_path_changed(target_glsl)
			engine.asset_db_request_refresh()
			if _studio_v2.active_mat_path != "" && !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) && !_mat_path_is_readonly_engine_pkg(_studio_v2.active_mat_path) {
				if sh_guid, has_sh := engine.asset_db_lookup_guid_any(target_glsl); has_sh && !engine.asset_guid_is_empty(sh_guid) {
					if mat_ptr, mok := engine.material_load(_studio_v2.active_mat_guid); mok && mat_ptr != nil {
						a := runtime.default_allocator()
						updated := engine.material_clone(mat_ptr^, a)
						defer engine.material_destroy_with(&updated, a)
						updated.custom_shader = sh_guid
						if !_studio_v2.raw_shader_unliftable {
							if has_pri, pri_guid, texs, props, bok := mat_v2_collect_mat_bindings(&_studio_v2.graph, context.temp_allocator); bok {
								_mat_apply_bindings_to_material(&updated, has_pri, pri_guid, texs, props, a)
							}
						}
						_ = engine.material_sync_properties(&updated)
						if engine.material_save_to_file(_studio_v2.active_mat_path, updated) {
							engine.material_queue_commit(_studio_v2.active_mat_guid, updated)
							inspector.asset_doc_sync_material(_studio_v2.active_mat_guid, updated, clear_dirty = true)
						} else {
							_studio_v2_set_status(fmt.tprintf("Saved shader, but failed linking '%s'", filepath.base(_studio_v2.active_mat_path)), is_err = true)
							return false
						}
					}
				}
			}
			if gfx.device() != nil && gfx.shader_exists(MAT_PREVIEW_SHADER_NAME) {
				gfx.shader_unregister(MAT_PREVIEW_SHADER_NAME)
			}
			// Invalidate any in-flight async sandbox compile so an older snapshot cannot
			// finish afterwards and overwrite this synchronous disk save.
			_mat_sandbox_clear()
			_studio_v2.preview_compile_pending = false
			_studio_v2.preview_shader_ready    = false
			_studio_v2.preview_shader_rev     += 1
			_studio_v2.preview_key_valid       = false
			_studio_v2.code_dirty = false
			_notify_material_saved()
			did_any = true
		} else {
			// Clear any queued debounced preview compile so it cannot race and cancel this disk save!
			_studio_v2.preview_compile_pending = false
			// Leave `code_dirty = true` until `_mat_sandbox_on_validated()` actually commits the files to disk.
			if _mat_sandbox_start_compile(
				cc.canvas_text(&_studio_v2.code),
				_studio_v2.active_shader_path,
				_studio_v2.active_mat_path,
				_studio_v2.active_mat_guid,
				_studio_v2.raw_shader_unliftable ? nil : &_studio_v2.graph,
				commit_to_disk = true,
				raw_unliftable = _studio_v2.raw_shader_unliftable,
			) {
				did_any = true
			} else {
				all_ok = false
			}
		}
	}
	return all_ok && did_any
}

// Intercepts F7 before the global native editor hot-swap/relaunch dispatcher when Shader Studio V2
// is focused so pressing F7 compiles & saves `.shader.glsl` without relaunching the Editor!
mat_editor_handle_compile_shortcut :: proc() -> bool {
	if !_studio_v2.initialized || !_studio_v2.code_init do return false
	is_active := _studio_v2.focus_frame > 0 && _studio_v2.focus_frame + 1 >= gfx.frame_index && _studio_v2.window_focused
	if !is_active do return false
	if im.GetCurrentContext() != nil {
		cur_f := im.GetFrameCount()
		if cur_f == _studio_v2.last_f7_frame do return true
		_studio_v2.last_f7_frame = cur_f
	}
	if _mat_path_is_readonly_engine_pkg(_studio_v2.active_shader_path) {
		_studio_v2_set_status("Engine shader is read-only — clone into project assets/ to save", is_err = true)
		return true
	}
	// Flush any pending debounced GLSL edit into `_studio_v2.graph` before snapshotting bindings.
	// Leave `code_dirty = true` until `_mat_sandbox_on_validated()` actually commits the shader to disk.
	_studio_v2_flush_pending_code_lift()
	_studio_v2.preview_compile_pending = false
	_ = _mat_sandbox_start_compile(
		cc.canvas_text(&_studio_v2.code),
		_studio_v2.active_shader_path,
		_studio_v2.active_mat_path,
		_studio_v2.active_mat_guid,
		_studio_v2.raw_shader_unliftable ? nil : &_studio_v2.graph,
		commit_to_disk = true,
		raw_unliftable = _studio_v2.raw_shader_unliftable,
	)
	return true
}

mat_editor_can_undo :: proc() -> bool {
	if _studio_v2.code_pane_focused && _studio_v2.code_init {
		return cc.canvas_can_undo(&_studio_v2.code)
	}
	return len(_studio_v2.undo_stack) > 0
}

mat_editor_can_redo :: proc() -> bool {
	if _studio_v2.code_pane_focused && _studio_v2.code_init {
		return cc.canvas_can_redo(&_studio_v2.code)
	}
	return len(_studio_v2.redo_stack) > 0
}

mat_editor_undo :: proc() {
	if _studio_v2.code_pane_focused && _studio_v2.code_init {
		cur_f := im.GetCurrentContext() != nil ? im.GetFrameCount() : i32(-2)
		if cur_f != _studio_v2.code.last_undo_redo_frame && cc.canvas_undo(&_studio_v2.code) {
			_studio_v2.code.last_undo_redo_frame = cur_f
			_studio_v2_notify_code_edited(immediate = false)
		}
		return
	}
	if len(_studio_v2.undo_stack) == 0 do return
	a := runtime.default_allocator()
	entry := pop(&_studio_v2.undo_stack)
	if entry.is_inspector {
		if mat_ptr, lok := engine.material_load(entry.mat_guid); lok && mat_ptr != nil {
			append(&_studio_v2.redo_stack, _Mat_Undo_Entry{
				is_inspector = true,
				mat_guid     = entry.mat_guid,
				mat_path     = entry.mat_path != "" ? strings.clone(entry.mat_path, a) : "",
				mat_val      = engine.material_clone(mat_ptr^, a),
			})
		}
		save_and_preview_connected_material(entry.mat_path, entry.mat_guid, entry.mat_val, sync_graph = false)
		if !_studio_v2.raw_shader_unliftable {
			_hydrate_graph_from_mat(&_studio_v2.graph, &entry.mat_val)
		}
		_mat_undo_entry_destroy(&entry)
		return
	}
	append(&_studio_v2.redo_stack, _Mat_Undo_Entry{
		is_inspector = false,
		graph        = mat_graph_v2_clone(&_studio_v2.graph, a),
	})
	mat_graph_v2_destroy(&_studio_v2.graph)
	_studio_v2.graph = entry.graph
	_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
	clear(&_studio_v2.cv.collapsed_ids)
	_studio_v2_sync_collapsed_to_canvas()
	_studio_v2_sync_graph_to_code(trigger_preview = true)
}

mat_editor_redo :: proc() {
	if _studio_v2.code_pane_focused && _studio_v2.code_init {
		cur_f := im.GetCurrentContext() != nil ? im.GetFrameCount() : i32(-2)
		if cur_f != _studio_v2.code.last_undo_redo_frame && cc.canvas_redo(&_studio_v2.code) {
			_studio_v2.code.last_undo_redo_frame = cur_f
			_studio_v2_notify_code_edited(immediate = false)
		}
		return
	}
	if len(_studio_v2.redo_stack) == 0 do return
	a := runtime.default_allocator()
	entry := pop(&_studio_v2.redo_stack)
	if entry.is_inspector {
		if mat_ptr, lok := engine.material_load(entry.mat_guid); lok && mat_ptr != nil {
			append(&_studio_v2.undo_stack, _Mat_Undo_Entry{
				is_inspector = true,
				mat_guid     = entry.mat_guid,
				mat_path     = entry.mat_path != "" ? strings.clone(entry.mat_path, a) : "",
				mat_val      = engine.material_clone(mat_ptr^, a),
			})
		}
		save_and_preview_connected_material(entry.mat_path, entry.mat_guid, entry.mat_val, sync_graph = false)
		if !_studio_v2.raw_shader_unliftable {
			_hydrate_graph_from_mat(&_studio_v2.graph, &entry.mat_val)
		}
		_mat_undo_entry_destroy(&entry)
		return
	}
	append(&_studio_v2.undo_stack, _Mat_Undo_Entry{
		is_inspector = false,
		graph        = mat_graph_v2_clone(&_studio_v2.graph, a),
	})
	mat_graph_v2_destroy(&_studio_v2.graph)
	_studio_v2.graph = entry.graph
	_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
	clear(&_studio_v2.cv.collapsed_ids)
	_studio_v2_sync_collapsed_to_canvas()
	_studio_v2_sync_graph_to_code(trigger_preview = true)
}

mat_editor_can_duplicate :: proc() -> bool {
	if _studio_v2.selected_node_id <= 0 do return false
	if n := mat_graph_v2_find_node(&_studio_v2.graph, _studio_v2.selected_node_id); n != nil {
		return n.kind != .Surface_Input && n.kind != .Surface_Output
	}
	return false
}

mat_editor_duplicate_selected :: proc() -> bool {
	if !mat_editor_can_duplicate() do return false
	orig := mat_graph_v2_find_node(&_studio_v2.graph, _studio_v2.selected_node_id)
	if orig == nil do return false
	_studio_v2_push_undo()
	a := _studio_v2.graph.allocator
	new_id := _studio_v2.graph.next_node_id
	_studio_v2.graph.next_node_id += 1
	new_vname := fmt.aprintf("%s_%d", orig.var_name, new_id, allocator = a)
	new_custom_code := orig.custom_code != "" ? strings.clone(orig.custom_code, a) : ""
	if orig.kind == .Custom_GLSL_Block && orig.var_name != "" && orig.custom_code != "" {
		// Rewrite declared variable identifier in duplicated Custom_GLSL_Block so it never causes duplicate declaration errors!
		is_id_c :: #force_inline proc(c: u8) -> bool {
			return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
		}
		sb_dup := strings.builder_make(0, len(orig.custom_code) + 16, context.temp_allocator)
		src_c := orig.custom_code
		i := 0
		for i < len(src_c) {
			if is_id_c(src_c[i]) {
				j := i + 1
				for j < len(src_c) && is_id_c(src_c[j]) do j += 1
				tok := src_c[i:j]
				if tok == orig.var_name && (i == 0 || src_c[i - 1] != '.') {
					strings.write_string(&sb_dup, new_vname)
				} else {
					strings.write_string(&sb_dup, tok)
				}
				i = j
			} else {
				strings.write_byte(&sb_dup, src_c[i])
				i += 1
			}
		}
		delete(new_custom_code, a)
		new_custom_code = strings.clone(strings.to_string(sb_dup), a)
	}
	dup_binding := orig.sampler_binding
	if orig.kind == .Sampler_Decl {
		used_b: [engine.SHADER_USER_MAX_SAMPLERS]bool
		for &en in _studio_v2.graph.nodes {
			if en.kind == .Sampler_Decl && en.sampler_binding < engine.SHADER_USER_MAX_SAMPLERS {
				used_b[en.sampler_binding] = true
			}
		}
		dup_binding = min(orig.sampler_binding + 1, u32(engine.SHADER_USER_MAX_SAMPLERS - 1))
		for bi in u32(0) ..< u32(engine.SHADER_USER_MAX_SAMPLERS) {
			if !used_b[bi] {
				dup_binding = bi
				break
			}
		}
	}
	dup := Mat_Node_V2{
		id              = new_id,
		kind            = orig.kind,
		pos             = orig.pos + {36, 36},
		size            = orig.size,
		title           = strings.clone(orig.title, a),
		var_name        = new_vname,
		func_name       = orig.func_name    != "" ? strings.clone(orig.func_name, a)    : "",
		include_file    = orig.include_file != "" ? strings.clone(orig.include_file, a) : "",
		custom_code     = new_custom_code,
		post_surface    = orig.post_surface,
		sampler_binding = dup_binding,
		tex_guid        = orig.tex_guid,
		tex_path        = orig.tex_path != "" ? strings.clone(orig.tex_path, a) : "",
		is_srgb         = orig.is_srgb,
		value_type      = orig.value_type,
		const_val       = orig.const_val,
		param_range_min = orig.param_range_min,
		param_range_max = orig.param_range_max,
		has_range       = orig.has_range,
		inputs          = make([dynamic]Mat_Pin_Input, 0, len(orig.inputs), a),
		outputs         = make([dynamic]Mat_Pin_Output, 0, len(orig.outputs), a),
	}
	for inp in orig.inputs {
		ci := inp
		ci.connected   = false
		ci.src         = {}
		ci.name        = inp.name != "" ? strings.clone(inp.name, a) : ""
		append(&dup.inputs, ci)
	}
	for outp in orig.outputs {
		append(&dup.outputs, Mat_Pin_Output{name = outp.name != "" ? strings.clone(outp.name, a) : "", type = outp.type})
	}
	append(&_studio_v2.graph.nodes, dup)
	_studio_v2.selected_node_id = new_id
	_studio_v2_sync_graph_to_code(trigger_preview = false)
	return true
}

invalidate_folder_tex_cache :: proc() {
	// Kept as lightweight hook for File Explorer callers.
}

resolve_disk_path :: proc(path: string, alloc := context.temp_allocator) -> string {
	if len(path) == 0 do return ""
	clean_p, _ := filepath.clean(path, context.temp_allocator)
	norm_p, _  := strings.replace_all(clean_p, "\\", "/", context.temp_allocator)
	if os.exists(norm_p) do return strings.clone(norm_p, alloc)
	if !filepath.is_abs(norm_p) {
		ws_p := engine.engine_file_path(norm_p, context.temp_allocator)
		if os.exists(ws_p) do return strings.clone(ws_p, alloc)
	}
	if strings.has_prefix(norm_p, "packages/") {
		after_pkg := strings.trim_prefix(norm_p, "packages/")
		for cand in ([?]string{
			engine.engine_file_path(fmt.tprintf("plugins/%s", after_pkg), context.temp_allocator),
			fmt.tprintf("../plugins/%s", after_pkg),
			fmt.tprintf("plugins/%s", after_pkg),
			fmt.tprintf("haati/%s", norm_p),
		}) {
			if os.exists(cand) do return strings.clone(cand, alloc)
		}
	}
	return strings.clone(norm_p, alloc)
}

@(private = "file")
_collect_assets_by_ext :: proc(exts: []string, alloc := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 32, alloc)
	db_paths := engine.asset_db_collect_paths_by_ext(exts, context.temp_allocator)
	for p in db_paths {
		append(&out, strings.clone(p, alloc))
	}
	if len(out) > 1 do slice.sort(out[:])
	return out
}

collect_all_project_textures :: proc(priority_dir := "", alloc := context.temp_allocator) -> [dynamic]string {
	_ = priority_dir
	exts := [5]string{".png", ".jpg", ".jpeg", ".bmp", ".dds"}
	return _collect_assets_by_ext(exts[:], alloc)
}

@(private = "package")
_collect_all_project_materials :: proc(alloc := context.temp_allocator) -> [dynamic]string {
	exts := [1]string{".mat"}
	return _collect_assets_by_ext(exts[:], alloc)
}

@(private = "package")
_collect_all_project_meshes :: proc(alloc := context.temp_allocator) -> [dynamic]string {
	exts := [4]string{".glb", ".gltf", ".obj", ".fbx"}
	return _collect_assets_by_ext(exts[:], alloc)
}

@(private = "package")
_studio_v2_set_custom_preview_mesh :: proc(guid: engine.Asset_GUID, part: i32 = 0, label := "") {
	a := runtime.default_allocator()
	_studio_v2.preview_custom_mesh_guid = guid
	_studio_v2.preview_custom_mesh_part = part
	if _studio_v2.preview_custom_mesh_label != "" {
		delete(_studio_v2.preview_custom_mesh_label, a)
		_studio_v2.preview_custom_mesh_label = ""
	}
	resolved_lbl := label
	if resolved_lbl == "" && !engine.asset_guid_is_empty(guid) {
		if p, ok := engine.asset_db_get_path(uuid.Identifier(guid)); ok && p != "" {
			resolved_lbl = filepath.base(p)
		}
	}
	if resolved_lbl != "" {
		_studio_v2.preview_custom_mesh_label = strings.clone(resolved_lbl, a)
	}
	if !engine.asset_guid_is_empty(guid) {
		_studio_v2.graph.preview_mesh = 3
	}
}

@(private = "file")
_try_mesh_guid_from_entity :: proc(h: engine.Transform_Handle) -> (engine.Asset_GUID, i32, bool) {
	if _, mf := engine.transform_get_comp(h, engine.MeshFilter); mf != nil && !engine.asset_guid_is_empty(mf.mesh.guid) {
		part, ok := engine.mesh_filter_part(mf)
		return mf.mesh.guid, ok ? part : 0, true
	}
	if _, smr := engine.transform_get_comp(h, engine.SkinnedMeshRenderer); smr != nil && !engine.asset_guid_is_empty(smr.bound_guid) {
		return smr.bound_guid, smr.bound_part, true
	}
	return {}, 0, false
}

@(private = "package")
_studio_v2_try_preview_mesh_from_selected :: proc() -> bool {
	tH := inspector.current_entity_owner
	if tH == {} do return false
	if g, part, ok := _try_mesh_guid_from_entity(tH); ok {
		_studio_v2_set_custom_preview_mesh(g, part)
		return true
	}
	// Check immediate children (common for imported glTF / rigged prefab roots)
	if w := engine.ctx_world(); w != nil {
		if tr := engine.pool_get(&w.transforms, engine.Handle(tH)); tr != nil {
			for child_pptr in tr.children {
				child_h := engine.Transform_Handle(child_pptr.handle)
				if g, part, ok := _try_mesh_guid_from_entity(child_h); ok {
					_studio_v2_set_custom_preview_mesh(g, part)
					return true
				}
			}
		}
	}
	return false
}

save_and_preview_connected_material :: proc(mat_path: string, mat_guid: engine.Asset_GUID, mat_val: engine.Material, sync_graph := true, allow_defer := true) {
	_ = sync_graph
	disk_p := resolve_disk_path(mat_path, context.temp_allocator)
	if !engine.asset_guid_is_empty(mat_guid) {
		engine.material_queue_commit(mat_guid, mat_val)
		inspector.asset_doc_sync_material(mat_guid, mat_val, clear_dirty = false)
	}
	drag_active := allow_defer && im.GetCurrentContext() != nil && (im.IsAnyItemActive() || im.IsMouseDown(.Left))
	if drag_active {
		_studio_v2.pending_disk_flush = true
		return
	}
	_studio_v2.pending_disk_flush = false
	save_ok := true
	if disk_p != "" {
		if _mat_path_is_readonly_engine_pkg(disk_p) {
			_studio_v2_set_status("Engine material is read-only — clone into project assets/ to save", is_err = true)
			return
		}
		save_ok = engine.material_save_to_file(disk_p, mat_val)
		if save_ok {
			_record_overwatch(fmt.tprintf("Saved material '%s'", filepath.base(disk_p)))
		} else {
			_studio_v2.pending_disk_flush = true
			_studio_v2_set_status(fmt.tprintf("Failed saving '%s'", filepath.base(disk_p)), is_err = true)
		}
	}
	if !engine.asset_guid_is_empty(mat_guid) {
		inspector.asset_doc_sync_material(mat_guid, mat_val, clear_dirty = save_ok)
	}
	if save_ok {
		engine.asset_db_request_refresh()
	}
}

@(private = "package")
_flush_pending_material_disk_write :: proc() {
	if !_studio_v2.pending_disk_flush do return
	if im.GetCurrentContext() != nil && (im.IsAnyItemActive() || im.IsMouseDown(.Left)) do return
	if _studio_v2.active_mat_path == "" || engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
		_studio_v2.pending_disk_flush = false
		return
	}
	if _mat_path_is_readonly_engine_pkg(_studio_v2.active_mat_path) {
		_studio_v2.pending_disk_flush = false
		_studio_v2_set_status("Engine material is read-only — clone into project assets/ to save", is_err = true)
		return
	}
	if mat_ptr, ok := engine.material_load(_studio_v2.active_mat_guid); ok && mat_ptr != nil {
		if engine.material_save_to_file(_studio_v2.active_mat_path, mat_ptr^) {
			_studio_v2.pending_disk_flush = false
			inspector.asset_doc_sync_material(_studio_v2.active_mat_guid, mat_ptr^, clear_dirty = true)
		} else {
			_studio_v2_set_status(fmt.tprintf("Failed saving '%s'", filepath.base(_studio_v2.active_mat_path)), is_err = true)
		}
	} else {
		_studio_v2.pending_disk_flush = false
	}
}

@(private = "package")
_connect_material_editor_to_mat :: proc(raw_path: string, force: bool = false) -> bool {
	if raw_path == "" do return false
	_ensure_studio_v2_init()
	disk_p := resolve_disk_path(raw_path, context.temp_allocator)
	if disk_p == "" do return false

	a := runtime.default_allocator()
	if !force && _studio_v2.active_mat_path != "" && !engine.paths_equal(disk_p, _studio_v2.active_mat_path) {
		if _studio_v2.pending_disk_flush && !_mat_path_is_readonly_engine_pkg(_studio_v2.active_mat_path) && !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			if mat_ptr, ok := engine.material_load(_studio_v2.active_mat_guid); ok && mat_ptr != nil {
				if engine.material_save_to_file(_studio_v2.active_mat_path, mat_ptr^) {
					_studio_v2.pending_disk_flush = false
					inspector.asset_doc_sync_material(_studio_v2.active_mat_guid, mat_ptr^, clear_dirty = true)
				}
			}
		}
		if mat_editor_has_unsaved_changes() && im.GetCurrentContext() != nil {
			if _studio_v2.pending_switch_path != "" do delete(_studio_v2.pending_switch_path, a)
			_studio_v2.pending_switch_path = strings.clone(disk_p, a)
			_studio_v2.open_unsaved_switch_modal = true
			return false
		}
	}
	if _studio_v2.pending_switch_path != "" {
		delete(_studio_v2.pending_switch_path, a)
		_studio_v2.pending_switch_path = ""
	}
	_studio_v2.pending_disk_flush = false
	_studio_v2.session_gen += 1
	_mat_sandbox_clear()
	nc.async_sync_cancel(&_studio_v2.async_sync)
	_studio_v2.preview_compile_pending = false
	_studio_v2.code_dirty = false
	_studio_v2.raw_shader_unliftable = false
	_studio_v2_reset_canvas_interaction(clear_layout_caches = true)
	_clear_undo_redo_stacks()
	_studio_v2_set_diagnostics(nil)

	if _studio_v2.active_mat_path    != "" do delete(_studio_v2.active_mat_path, a)
	if _studio_v2.active_shader_path != "" do delete(_studio_v2.active_shader_path, a)
	_studio_v2.active_mat_path      = strings.clone(disk_p, a)
	_studio_v2.active_shader_path   = ""
	_studio_v2.active_mat_guid      = {}
	if gfx.device() != nil && gfx.shader_exists(MAT_PREVIEW_SHADER_NAME) {
		gfx.shader_unregister(MAT_PREVIEW_SHADER_NAME)
	}
	_studio_v2.preview_shader_ready = false
	_studio_v2_set_preview_reflect(0, nil)

	mat_guid, has_guid := engine.asset_db_lookup_guid_any(disk_p)
	if has_guid {
		_studio_v2.active_mat_guid = mat_guid
	}

	// Determine linked `.shader.glsl` (or default sibling `assets/shaders/<stem>.shader.glsl`).
	stem := strings.trim_suffix(filepath.base(disk_p), filepath.ext(disk_p))
	if stem == "" do stem = "CustomSurface"
	shader_p := ""
	loaded_shader := false

	if has_guid {
		if mat_ptr, lok := engine.material_load(mat_guid); lok && mat_ptr != nil {
			if !engine.asset_guid_is_empty(mat_ptr.custom_shader) {
				if sp, sok := engine.asset_db_get_path(uuid.Identifier(mat_ptr.custom_shader)); sok && sp != "" {
					shader_p = resolve_disk_path(sp, context.temp_allocator)
				}
			}
			if shader_p != "" && os.exists(shader_p) {
				if raw_sh, rerr := os.read_entire_file(shader_p, context.temp_allocator); rerr == nil && len(raw_sh) > 0 {
					lifted, ok_l, _, _ := mat_v2_lift_glsl_to_graph(string(raw_sh), &_studio_v2.catalog, stem, a)
					if ok_l {
						_hydrate_graph_from_mat(&lifted, mat_ptr)
						_ = mgraph_load_sidecar(shader_p, &lifted)
						mat_graph_v2_destroy(&_studio_v2.graph)
						_studio_v2.graph = lifted
						_studio_v2.cv.pan  = _studio_v2.graph.pan
						_studio_v2.cv.zoom = _studio_v2.graph.zoom > 0.05 ? _studio_v2.graph.zoom : 1.0
						_studio_v2_sync_collapsed_to_canvas()
						cc.canvas_reset_text(&_studio_v2.code, string(raw_sh), keep_cursor = false)
						loaded_shader = true
					} else {
						// Hand-written `.glsl` shader without `void surface_eval(...)`:
						// clear prior graph and preserve verbatim in Code-Only mode so F7 / Save NEVER corrupts it!
						mat_graph_v2_destroy(&_studio_v2.graph)
						cc.canvas_reset_text(&_studio_v2.code, string(raw_sh), keep_cursor = false)
						_studio_v2.raw_shader_unliftable = true
						_studio_v2.view_mode = .Code_Only
						loaded_shader = true
					}
				}
			}
		}
	}

	if shader_p == "" {
		shader_p = fmt.tprintf("assets/shaders/%s.shader.glsl", stem)
	}
	_studio_v2.active_shader_path = strings.clone(shader_p, a)

	if !loaded_shader {
		mat_graph_v2_make_default(&_studio_v2.graph, &_studio_v2.catalog, stem, a)
		if has_guid {
			if mat_ptr, lok := engine.material_load(mat_guid); lok && mat_ptr != nil {
				// Seed default graph from material's base texture & PBR parameters
				if out_n := mat_graph_v2_find_by_kind(&_studio_v2.graph, .Surface_Output); out_n != nil {
					out_n.inputs[SURF_OUT_PIN_METALLIC].default_val[0]  = mat_ptr.metallic
					out_n.inputs[SURF_OUT_PIN_ROUGHNESS].default_val[0] = mat_ptr.roughness
					out_n.inputs[SURF_OUT_PIN_AO].default_val[0]        = mat_ptr.ao_strength
					out_n.inputs[SURF_OUT_PIN_ALPHA_CUTOFF].default_val[0] = engine.material_effective_alpha_cutoff(mat_ptr^)
					_studio_v2.graph.unlit = (mat_ptr.shader == .Unlit)
				}
				for &n in _studio_v2.graph.nodes {
					if n.kind == .Sampler_Decl && n.sampler_binding == 0 {
						n.tex_guid = mat_ptr.texture
					} else if n.kind == .Uniform_Param && n.var_name == "base_tint" {
						n.const_val = mat_ptr.color
					}
				}
			}
		}
		_studio_v2.cv.pan  = _studio_v2.graph.pan
		_studio_v2.cv.zoom = _studio_v2.graph.zoom > 0.05 ? _studio_v2.graph.zoom : 1.0
		_studio_v2_sync_collapsed_to_canvas()
		emitted, _, _ := mat_v2_emit_glsl(&_studio_v2.graph, &_studio_v2.catalog, context.temp_allocator)
		cc.canvas_reset_text(&_studio_v2.code, emitted, keep_cursor = false)
	}

	_studio_v2_set_status(fmt.tprintf("Connected '%s' -> '%s'", filepath.base(disk_p), filepath.base(shader_p)))
	return true
}

connect_material_editor_to_path :: proc(path: string) {
	_ = _connect_material_editor_to_mat(path)
}

@(private = "package")
_try_connect_material_from_selected_3d_object :: proc() -> bool {
	tH := inspector.current_entity_owner
	if tH == {} do return false
	m_guid: engine.Asset_GUID
	if hooks.cad.get_selected_csg_material_guid != nil {
		if cg, cok := hooks.cad.get_selected_csg_material_guid(tH); cok && !engine.asset_guid_is_empty(cg) {
			m_guid = cg
		}
	}
	if engine.asset_guid_is_empty(m_guid) {
		if _, mr := engine.transform_get_comp(tH, engine.MeshRenderer); mr != nil && len(mr.materials) > 0 {
			m_guid = mr.materials[0]
		}
	}
	if engine.asset_guid_is_empty(m_guid) do return false
	p, pok := engine.asset_db_get_path(uuid.Identifier(m_guid))
	if !pok || p == "" do return false
	return _connect_material_editor_to_mat(p)
}

@(private = "package")
_apply_material_guid_to_selected_scene_object :: proc(mat_guid: engine.Asset_GUID) -> bool {
	tH := inspector.current_entity_owner
	if tH == {} || engine.asset_guid_is_empty(mat_guid) do return false
	if hooks.cad.apply_material_to_csg_entity != nil && hooks.cad.apply_material_to_csg_entity(tH, mat_guid) {
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		return true
	}
	if mr_h, mr := engine.transform_get_comp(tH, engine.MeshRenderer); mr != nil {
		es := undo.edit_session_begin({undo.edit_target_whole(mr_h.handle)}, "Assign Material")
		if len(mr.materials) == 0 {
			append(&mr.materials, mat_guid)
		} else {
			mr.materials[0] = mat_guid
		}
		undo.edit_session_end(&es)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		return true
	}
	if smr_h, smr := engine.transform_get_comp(tH, engine.SkinnedMeshRenderer); smr != nil {
		es := undo.edit_session_begin({undo.edit_target_whole(smr_h.handle)}, "Assign Material")
		if len(smr.materials) == 0 {
			append(&smr.materials, mat_guid)
		} else {
			smr.materials[0] = mat_guid
		}
		undo.edit_session_end(&es)
		if s := engine.sm_scene_get_active(); s != nil do s.dirty = true
		return true
	}
	return false
}

// -----------------------------------------------------------------------------
// Procedural Preview Meshes & Live 3D Material Preview Widget
// -----------------------------------------------------------------------------

@(private = "file")
_build_preview_sphere :: proc() -> gfx.Mesh {
	stacks :: 20
	slices :: 32
	verts := make([dynamic]gfx.Vertex, 0, (stacks + 1) * (slices + 1), context.temp_allocator)
	idxs  := make([dynamic]u32, 0, stacks * slices * 6, context.temp_allocator)
	for st in 0 ..= stacks {
		v := f32(st) / f32(stacks)
		phi := v * math.PI
		sp := math.sin(phi)
		cp := math.cos(phi)
		for sl in 0 ..= slices {
			u := f32(sl) / f32(slices)
			theta := u * math.TAU
			nx := sp * math.cos(theta)
			ny := cp
			nz := sp * math.sin(theta)
			append(&verts, gfx.Vertex{
				position = {nx * 0.85, ny * 0.85, nz * 0.85},
				normal   = {nx, ny, nz},
				uv       = {u, v},
				color    = {255, 255, 255, 255},
			})
		}
	}
	stride := u32(slices + 1)
	for st in 0 ..< u32(stacks) {
		for sl in 0 ..< u32(slices) {
			a := st * stride + sl
			b := a + stride
			append(&idxs, a, b, a + 1, a + 1, b, b + 1)
		}
	}
	return gfx.mesh_create(verts[:], idxs[:])
}

@(private = "file")
_build_preview_cube :: proc() -> gfx.Mesh {
	h :: f32(0.62)
	faces := [6]struct{ n: [3]f32, p: [4][3]f32 }{
		{{ 0,  0,  1}, {{-h, -h,  h}, { h, -h,  h}, { h,  h,  h}, {-h,  h,  h}}},
		{{ 0,  0, -1}, {{ h, -h, -h}, {-h, -h, -h}, {-h,  h, -h}, { h,  h, -h}}},
		{{ 1,  0,  0}, {{ h, -h,  h}, { h, -h, -h}, { h,  h, -h}, { h,  h,  h}}},
		{{-1,  0,  0}, {{-h, -h, -h}, {-h, -h,  h}, {-h,  h,  h}, {-h,  h, -h}}},
		{{ 0,  1,  0}, {{-h,  h,  h}, { h,  h,  h}, { h,  h, -h}, {-h,  h, -h}}},
		{{ 0, -1,  0}, {{-h, -h, -h}, { h, -h, -h}, { h, -h,  h}, {-h, -h,  h}}},
	}
	uvs := [4][2]f32{{0, 1}, {1, 1}, {1, 0}, {0, 0}}
	verts := make([dynamic]gfx.Vertex, 0, 24, context.temp_allocator)
	idxs  := make([dynamic]u32, 0, 36, context.temp_allocator)
	for f, fi in faces {
		base := u32(fi * 4)
		for k in 0 ..< 4 {
			append(&verts, gfx.Vertex{position = f.p[k], normal = f.n, uv = uvs[k], color = {255, 255, 255, 255}})
		}
		append(&idxs, base, base + 1, base + 2, base, base + 2, base + 3)
	}
	return gfx.mesh_create(verts[:], idxs[:])
}

@(private = "file")
_build_preview_plane :: proc() -> gfx.Mesh {
	h :: f32(0.88)
	verts := [4]gfx.Vertex{
		{{-h, -h, 0}, {0, 0, 1}, {0, 1}, {255, 255, 255, 255}},
		{{ h, -h, 0}, {0, 0, 1}, {1, 1}, {255, 255, 255, 255}},
		{{ h,  h, 0}, {0, 0, 1}, {1, 0}, {255, 255, 255, 255}},
		{{-h,  h, 0}, {0, 0, 1}, {0, 0}, {255, 255, 255, 255}},
	}
	idxs := [6]u32{0, 1, 2, 0, 2, 3}
	return gfx.mesh_create(verts[:], idxs[:])
}

@(private = "package")
_draw_live_3d_preview :: proc(width, height: f32) {
	if gfx.device() == nil || width < 48 || height < 48 do return
	if !_studio_v2.preview_meshes_init {
		_studio_v2.preview_sphere      = _build_preview_sphere()
		_studio_v2.preview_cube        = _build_preview_cube()
		_studio_v2.preview_plane       = _build_preview_plane()
		_studio_v2.preview_meshes_init = true
	}
	if _studio_v2.preview_rt == nil {
		_studio_v2.preview_rt = gfx.rt_create(max(i32(width), 64), max(i32(height), 64))
	}
	if _studio_v2.preview_rt == nil do return
	gfx.rt_resize(_studio_v2.preview_rt, max(i32(width), 64), max(i32(height), 64))

	// Compact preview toolbar: Mesh shape | From Selected | Debug channel | Time play/pause
	mesh_names := [4]cstring{"Sphere", "Cube", "Plane", "Custom"}
	im.SetNextItemWidth(76)
	cur_m := clamp(i32(_studio_v2.graph.preview_mesh), 0, 3)
	if im.BeginCombo("##pv_mesh", mesh_names[cur_m]) {
		for nm, mi in mesh_names {
			if im.Selectable(nm, i32(mi) == cur_m) {
				_studio_v2.graph.preview_mesh = u8(mi)
				if mi == 3 && engine.asset_guid_is_empty(_studio_v2.preview_custom_mesh_guid) {
					_ = _studio_v2_try_preview_mesh_from_selected()
				}
			}
		}
		im.EndCombo()
	}
	im.SameLine(0, 3)
	if im.SmallButton(fmt.ctprintf("%s##pv_from_sel", icons.ICON_MD_VIEW_IN_AR)) {
		if _studio_v2_try_preview_mesh_from_selected() {
			_studio_v2_set_status(fmt.tprintf("Previewing mesh '%s'", _studio_v2.preview_custom_mesh_label))
		} else {
			_studio_v2_set_status("Selected object has no MeshFilter mesh to preview.")
		}
	}
	widgets.tooltip("Preview on Selected 3D Object's Mesh")
	im.SameLine(0, 4)
	dbg_names := [9]cstring{"Final PBR", "Albedo", "Normal", "Roughness", "Metallic", "AO", "Emissive", "UV Grid", "Alpha"}
	cur_d := clamp(_studio_v2.graph.preview_debug_mode, 0, 8)
	im.SetNextItemWidth(92)
	if im.BeginCombo("##pv_dbg", dbg_names[cur_d]) {
		for nm, di in dbg_names {
			if im.Selectable(nm, i32(di) == cur_d) do _studio_v2.graph.preview_debug_mode = i32(di)
		}
		im.EndCombo()
	}
	im.SameLine(0, 4)
	if im.SmallButton(_studio_v2.preview_paused ? icons.ICON_MD_PLAY_ARROW : icons.ICON_MD_PAUSE) {
		_studio_v2.preview_paused = !_studio_v2.preview_paused
		if _studio_v2.preview_paused {
			_studio_v2.preview_frozen_time = f32(im.GetTime())
		}
	}
	widgets.tooltip("Pause/Resume preview shader time")

	// When Custom mesh mode is active, show a compact searchable mesh picker strip
	if _studio_v2.graph.preview_mesh == 3 {
		cm_lbl: cstring = _studio_v2.preview_custom_mesh_label != "" ? fmt.ctprintf("%s", _studio_v2.preview_custom_mesh_label) : "[Pick or Drop .glb / .obj Mesh]"
		im.SetNextItemWidth(max(width - 4.0, 96.0))
		if im.BeginCombo("##pv_custom_mesh_pick", cm_lbl) {
			im.SetNextItemWidth(-1)
			im.InputTextWithHint("##pv_cm_q", "Search meshes...", cstring(&_studio_v2.preview_mesh_search_buf[0]), len(_studio_v2.preview_mesh_search_buf))
			cm_terms := widgets.search_terms(strings.trim_right_null(string(_studio_v2.preview_mesh_search_buf[:])))
			all_meshes := _collect_all_project_meshes(context.temp_allocator)
			shown_m := 0
			for mp in all_meshes {
				if len(cm_terms) > 0 && !widgets.search_match(mp, cm_terms) do continue
				shown_m += 1
				if mguid, gok := engine.asset_db_lookup_guid_any(mp); gok {
					sel := (mguid == _studio_v2.preview_custom_mesh_guid && _studio_v2.preview_custom_mesh_part == 0)
					if im.Selectable(fmt.ctprintf("%s  (%s)", filepath.base(mp), filepath.dir(mp)), sel) {
						_studio_v2_set_custom_preview_mesh(mguid, 0, filepath.base(mp))
					}
				}
			}
			if shown_m == 0 {
				im.TextDisabledUnformatted("(No .glb / .gltf / .obj / .fbx meshes found)")
			}
			im.EndCombo()
		}
	}

	// Render live preview mesh with compiled in-memory shader OR connected `.mat`
	pv_mesh := _studio_v2.preview_sphere
	pv_model := linalg.MATRIX4F32_IDENTITY
	custom_mesh_fallback := false
	if _studio_v2.graph.preview_mesh == 1 {
		pv_mesh = _studio_v2.preview_cube
	} else if _studio_v2.graph.preview_mesh == 2 {
		pv_mesh = _studio_v2.preview_plane
	} else if _studio_v2.graph.preview_mesh == 3 {
		if !engine.asset_guid_is_empty(_studio_v2.preview_custom_mesh_guid) {
			if cm, cok := engine.mesh_load(_studio_v2.preview_custom_mesh_guid, _studio_v2.preview_custom_mesh_part); cok && cm != nil && cm.gpu.index_count > 0 {
				pv_mesh = cm.gpu
				center := (cm.aabb_min + cm.aabb_max) * 0.5
				extent := cm.aabb_max - cm.aabb_min
				max_dim := max(extent.x, max(extent.y, extent.z))
				norm_s := max_dim > 1e-4 ? (f32(1.55) / max_dim) : f32(1.0)
				pv_model = linalg.matrix4_scale_f32({norm_s, norm_s, norm_s}) * linalg.matrix4_translate_f32(-center)
			} else {
				custom_mesh_fallback = true
			}
		} else {
			custom_mesh_fallback = true
		}
	}

	cp := math.cos(_studio_v2.preview_pitch)
	fwd := [3]f32{-math.cos(_studio_v2.preview_yaw) * cp, -math.sin(_studio_v2.preview_pitch), -math.sin(_studio_v2.preview_yaw) * cp}
	dist := 2.45 * clamp(_studio_v2.preview_zoom, 0.45, 3.0)
	eye  := -fwd * dist
	view := linalg.matrix4_look_at_f32(eye, {0, 0, 0}, {0, 1, 0})
	proj := gfx.matrix4_perspective_z01(math.to_radians(f32(38.0)), max(width / max(height, 1.0), 0.1), 0.05, 25.0)
	vp   := proj * view

	// Resolve draw state: live in-memory preview shader takes precedence when compiled!
	shader := "lit"
	tex: ^gfx.Texture = nil
	color := [4]f32{1, 1, 1, 1}
	mat_data: []u8 = nil
	extra_tex: []^gfx.Texture = nil
	double_sided := false
	blend_mode := engine.Material_Blend_Mode.Opaque

	live_mat: ^engine.Material = nil
	if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
		shader, tex, color, mat_data, extra_tex, double_sided, blend_mode, _ = engine.material_resolve_draw_full(_studio_v2.active_mat_guid, .Lit)
		if mp_live, lok := engine.material_load(_studio_v2.active_mat_guid); lok {
			live_mat = mp_live
		}
	}

	_pack_preview_ubo :: proc(
		block_size: u32,
		props:      []engine.Shader_Property,
		live_mat:   ^engine.Material,
		node_ident: ^map[i32]string,
	) -> []u8 {
		ubo := make([]u8, block_size, context.temp_allocator)
		for sp in props {
			val := [4]f32{}
			found_val := false
			if !_studio_v2.raw_shader_unliftable && node_ident != nil {
				for &n in _studio_v2.graph.nodes {
					if n.kind != .Uniform_Param do continue
					uname := node_ident^[n.id]
					if uname == sp.name || n.var_name == sp.name {
						val = n.const_val
						found_val = true
						break
					}
				}
			}
			if !found_val && live_mat != nil {
				for &mp in live_mat.properties {
					if mp.name == sp.name {
						val = mp.value
						found_val = true
						break
					}
				}
			}
			if found_val {
				vbytes := (^[16]u8)(&val)
				copy_sz := min(u64(sp.size), 16)
				if u64(sp.offset) <= u64(len(ubo)) && copy_sz <= u64(len(ubo)) - u64(sp.offset) {
					copy(ubo[sp.offset:], vbytes[:copy_sz])
				}
			}
		}
		return ubo
	}

	pv_slots: []Mat_Sampler_Slot
	pv_idents: map[i32]string
	has_graph_bindings := false
	if !_studio_v2.raw_shader_unliftable {
		if sl, ni, _, bok, _ := mat_v2_build_node_idents(&_studio_v2.graph, context.temp_allocator); bok {
			pv_slots = sl
			pv_idents = ni
			has_graph_bindings = true
		}
	}

	if _studio_v2.preview_shader_ready && gfx.shader_exists(MAT_PREVIEW_SHADER_NAME) {
		shader = MAT_PREVIEW_SHADER_NAME
		// Pack preview MaterialUBO using exact `spirv-cross --reflect` offsets & sizes,
		// prioritizing live graph `Uniform_Param` values so inline drags reflect in 0 ms!
		if _studio_v2.preview_has_ubo && _studio_v2.preview_block_size > 0 {
			mat_data = _pack_preview_ubo(_studio_v2.preview_block_size, _studio_v2.preview_props[:], live_mat, has_graph_bindings ? &pv_idents : nil)
		}
	} else if has_graph_bindings && live_mat != nil && !engine.asset_guid_is_empty(live_mat.custom_shader) {
		// Before the first live preview shader finishes compiling, still overlay live graph uniform
		// edits onto the connected custom shader's reflected UBO so sliders stay responsive at 0 ms!
		if sr, sh_ok := engine.shader_load(live_mat.custom_shader); sh_ok && sr != nil && sr.block_size > 0 && len(sr.properties) > 0 {
			mat_data = _pack_preview_ubo(sr.block_size, sr.properties, live_mat, &pv_idents)
		}
	}

	if has_graph_bindings && len(pv_slots) > 0 && (_studio_v2.preview_shader_ready || live_mat == nil || !engine.asset_guid_is_empty(live_mat.custom_shader)) {
		max_b := u32(0)
		for s in pv_slots do if s.binding > max_b do max_b = s.binding
		if max_b > 0 {
			ex := make([]^gfx.Texture, int(max_b), context.temp_allocator)
			for s in pv_slots {
				if s.binding == 0 {
					if !engine.asset_guid_is_empty(s.tex_guid) {
						if t, tok := engine.texture_load(s.tex_guid); tok do tex = t.gfx
					} else {
						tex = nil
					}
				} else if int(s.binding - 1) < len(ex) && !engine.asset_guid_is_empty(s.tex_guid) {
					if t, tok := engine.texture_load(s.tex_guid); tok do ex[s.binding - 1] = t.gfx
				}
			}
			extra_tex = ex
		} else if !engine.asset_guid_is_empty(pv_slots[0].tex_guid) {
			if t, tok := engine.texture_load(pv_slots[0].tex_guid); tok do tex = t.gfx
		} else {
			tex = nil
		}
	}

	// Dirty-gate the offscreen 3D preview pass: skip re-rendering when shader, mesh, UBO,
	// textures, debug mode, orbit camera, and viewport dimensions are unchanged and either
	// paused or neither helper functions (`post_ubo_glsl`) nor `surface_eval` reference `time` / `u_time`.
	_glsl_body_uses_time :: proc(src: string) -> bool {
		if len(src) == 0 do return false
		_is_ident :: #force_inline proc(c: u8) -> bool {
			return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
		}
		for i := 0; i < len(src); i += 1 {
			// Skip line comments
			if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '/' {
				for i < len(src) && src[i] != '\n' do i += 1
				continue
			}
			// Skip block comments
			if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '*' {
				i += 2
				for i + 1 < len(src) && !(src[i] == '*' && src[i + 1] == '/') do i += 1
				i += 1
				continue
			}
			// Skip `void surface_eval(...)` / `void surface(...)` parameter list so legacy `float time` params aren't false positives
			if src[i] == 'v' && (strings.has_prefix(src[i:], "void surface_eval(") || strings.has_prefix(src[i:], "void surface(")) {
				for i < len(src) && src[i] != ')' do i += 1
				continue
			}
			if _is_ident(src[i]) {
				j := i
				for j < len(src) && _is_ident(src[j]) do j += 1
				tok := src[i:j]
				if tok == "time" || tok == "u_time" || tok == "haati_time" do return true
				if tok == "cam_pos" && j + 1 < len(src) && src[j] == '.' && src[j + 1] == 'w' &&
				   (j + 2 >= len(src) || !_is_ident(src[j + 2])) {
					return true
				}
				i = j - 1
			}
		}
		return false
	}
	shader_uses_time := false
	if _studio_v2.code_init {
		shader_uses_time = _glsl_body_uses_time(cc.canvas_text(&_studio_v2.code))
	}
	pv_h := u64(14695981039346656037)
	mix_u64 :: #force_inline proc(h: u64, v: u64) -> u64 { return (h ~ v) * 1099511628211 }
	pv_h = mix_u64(pv_h, u64(max(i32(width), 64)))
	pv_h = mix_u64(pv_h, u64(max(i32(height), 64)))
	pv_h = mix_u64(pv_h, u64(_studio_v2.graph.preview_mesh))
	pv_h = mix_u64(pv_h, u64(_studio_v2.graph.preview_debug_mode))
	pv_h = mix_u64(pv_h, u64(transmute(u32)_studio_v2.preview_yaw))
	pv_h = mix_u64(pv_h, u64(transmute(u32)_studio_v2.preview_pitch))
	pv_h = mix_u64(pv_h, u64(transmute(u32)_studio_v2.preview_zoom))
	pv_h = mix_u64(pv_h, u64(_studio_v2.session_gen))
	pv_h = mix_u64(pv_h, u64(_studio_v2.preview_shader_ready ? 1 : 0))
	pv_h = mix_u64(pv_h, _studio_v2.preview_shader_rev)
	pv_h = mix_u64(pv_h, u64(_studio_v2.preview_paused ? 1 : 0))
	pv_h = mix_u64(pv_h, u64(transmute(u32)_studio_v2.preview_frozen_time))
	pv_h = mix_u64(pv_h, u64(uintptr(pv_mesh.vbuf)))
	pv_h = mix_u64(pv_h, u64(pv_mesh.index_count))
	pv_h = mix_u64(pv_h, u64(uintptr(tex)))
	pv_h = mix_u64(pv_h, u64(double_sided ? 1 : 0) | (u64(blend_mode) << 4))
	for c_f in color do pv_h = mix_u64(pv_h, u64(transmute(u32)c_f))
	for b in transmute([]u8)shader do pv_h = mix_u64(pv_h, u64(b))
	for b in mat_data do pv_h = mix_u64(pv_h, u64(b))
	for et in extra_tex do pv_h = mix_u64(pv_h, u64(uintptr(et)))
	for b in _studio_v2.active_mat_guid do pv_h = mix_u64(pv_h, u64(b))
	for b in _studio_v2.preview_custom_mesh_guid do pv_h = mix_u64(pv_h, u64(b))
	pv_h = mix_u64(pv_h, u64(_studio_v2.preview_custom_mesh_part))

	need_render_pv := !_studio_v2.preview_key_valid || pv_h != _studio_v2.preview_last_key || (shader_uses_time && !_studio_v2.preview_paused)
	if need_render_pv {
		// Studio 2-point key + cool rim lighting for clear PBR specular & roughness reading
		lights := [2]gfx.Light{
			{kind = .Directional, direction = linalg.normalize0([3]f32{-0.55, -0.75, -0.35}), color = {1.0, 0.97, 0.92}, intensity = 2.6},
			{kind = .Directional, direction = linalg.normalize0([3]f32{ 0.70,  0.25,  0.65}), color = {0.55, 0.72, 1.0}, intensity = 0.85},
		}
		gfx.set_lights(lights[:], 0.25)
		gfx.set_preview_debug_mode(_studio_v2.graph.preview_debug_mode)
		if _studio_v2.preview_paused {
			gfx.set_preview_time_override(_studio_v2.preview_frozen_time)
		}
		gfx.pass_begin_target(_studio_v2.preview_rt, [4]f32{0.11, 0.12, 0.15, 1.0})
		gfx.set_view_proj(vp, eye)
		gfx.draw_mesh(pv_mesh, tex, pv_model, color, shader, 0, 0, mat_data, extra_tex, no_shadow = true, double_sided = double_sided, blend_mode = blend_mode)
		gfx.pass_end()
		gfx.set_lights_default()
		_studio_v2.preview_last_key  = pv_h
		_studio_v2.preview_key_valid = true
	}

	pos := im.GetCursorScreenPos()
	im.InvisibleButton("##mat_v2_3d_preview", {width, height})
	dl_pv := im.GetWindowDrawList()
	im.DrawList_AddImage(
		dl_pv,
		im.TextureRef{_TexID = im.TextureID(uintptr(gfx.rt_imgui_id(_studio_v2.preview_rt)))},
		pos, {pos.x + width, pos.y + height},
	)
	if custom_mesh_fallback {
		hint := cstring("Drop .glb/.obj here or Pick above")
		hsz := im.CalcTextSize(hint)
		bx0 := pos.x + 6.0
		by0 := pos.y + height - hsz.y - 10.0
		im.DrawList_AddRectFilled(dl_pv, {bx0 - 4, by0 - 2}, {bx0 + hsz.x + 6, by0 + hsz.y + 3}, im.GetColorU32ImVec4({0.06, 0.08, 0.12, 0.78}), 4.0)
		im.DrawList_AddText(dl_pv, {bx0, by0}, im.GetColorU32ImVec4({0.78, 0.84, 0.92, 0.92}), hint)
	}
	if im.BeginDragDropTarget() {
		if payload := im.AcceptDragDropPayload("ASSET_PATH"); payload != nil && payload.Data != nil && payload.DataSize > 0 {
			dropped_p := strings.trim_right_null(string(([^]u8)(payload.Data)[:payload.DataSize]))
			dext := strings.to_lower(filepath.ext(dropped_p), context.temp_allocator)
			if dext == ".glb" || dext == ".gltf" || dext == ".obj" || dext == ".fbx" {
				if mguid, gok := engine.asset_db_lookup_guid_any(dropped_p); gok {
					_studio_v2_set_custom_preview_mesh(mguid, 0, filepath.base(dropped_p))
					_studio_v2_set_status(fmt.tprintf("Previewing custom mesh '%s'", filepath.base(dropped_p)))
				}
			} else if dext == ".mat" {
				_ = _connect_material_editor_to_mat(dropped_p)
			}
		} else if payload_pptr := im.AcceptDragDropPayload("ASSET_PPTR"); payload_pptr != nil && payload_pptr.Data != nil && int(payload_pptr.DataSize) == size_of(engine.PPtr) {
			pptr := (cast(^engine.PPtr)payload_pptr.Data)^
			if !engine.asset_guid_is_empty(pptr.guid) {
				part_idx := i32(0)
				if pptr.local_id != 0 {
					if idx, ok := engine.mesh_part_index(pptr.guid, pptr.local_id); ok {
						part_idx = idx + 1
					}
				}
				_studio_v2_set_custom_preview_mesh(pptr.guid, part_idx)
			}
		}
		im.EndDragDropTarget()
	}
	if im.IsItemActive() && im.IsMouseDragging(.Left, 0) {
		d := im.GetIO().MouseDelta
		_studio_v2.preview_yaw   += d.x * 0.012
		_studio_v2.preview_pitch  = clamp(_studio_v2.preview_pitch + d.y * 0.012, -1.42, 1.42)
	}
	if im.IsItemHovered() {
		if w := im.GetIO().MouseWheel; w != 0 {
			_studio_v2.preview_zoom = clamp(_studio_v2.preview_zoom * math.pow(f32(1.12), -w), 0.45, 3.0)
		}
	}
}

// -----------------------------------------------------------------------------
// Visual Graph Canvas + Shared GLSL Code Editor Split Workspace
// -----------------------------------------------------------------------------

@(private = "package")
_studio_v2_notify_code_edited :: proc(immediate := false) {
	if !_studio_v2.code_init do return
	_studio_v2.code_dirty = true
	_studio_v2.edit_rev  += 1
	src := cc.canvas_text(&_studio_v2.code)
	gname := _studio_v2.graph.shader_name != "" ? _studio_v2.graph.shader_name : "CustomSurface"
	target := _studio_v2.active_shader_path != "" ? _studio_v2.active_shader_path : "assets/shaders/CustomSurface.shader.glsl"
	nc.async_sync_notify_edit(&_studio_v2.async_sync, target, gname, src, &_studio_v2.graph, immediate)
}

@(private = "file")
_node_header_color :: proc(kind: Mat_Node_Kind) -> im.Vec4 {
	p := thm.palette()
	switch kind {
	case .Surface_Input:     return p.status_info
	case .Surface_Output:    return p.status_success
	case .Func_Call:         return p.accent
	case .Uniform_Param:     return {0.92, 0.62, 0.22, 1.0}
	case .Sampler_Decl:      return {0.68, 0.42, 0.92, 1.0}
	case .Constant:          return {0.42, 0.78, 0.56, 1.0}
	case .Custom_GLSL_Block: return {0.88, 0.36, 0.46, 1.0}
	case .Comment_Box:       return p.text_secondary
	}
	return p.accent
}

// Pure layout helper for Material Shader Graph V2 pin geometry:
// Computes the right-aligned screen X for an output pin label so it never overlaps
// the right node edge/port dot or collides with the left input column at any zoom.
mat_v2_output_label_x :: proc(node_left, node_w, pad_x, left_end_x, out_text_w, zm: f32) -> f32 {
	right_aligned := node_left + node_w - pad_x - out_text_w
	return max(left_end_x + 14.0 * zm, right_aligned)
}

// Pure layout helper computing minimum canvas-unit node width needed to keep input
// labels (+ inline controls) and right-aligned output labels cleanly separated.
mat_v2_compute_node_min_width :: proc(max_left_w_screen, max_right_w_screen, zm: f32, base_min_w: f32 = 226.0) -> f32 {
	z := max(zm, nc.CANVAS_ZOOM_MIN)
	gap_screen: f32 = (max_left_w_screen > 0 && max_right_w_screen > 0) ? (18.0 * z) : 0.0
	req_canvas := (max_left_w_screen + gap_screen + max_right_w_screen) / z + nc.NODE_PAD_X * 2.0 + 10.0
	return max(base_min_w, req_canvas)
}

@(private = "file")
_draw_graph_v2_canvas :: proc(avail_w, avail_h: f32) {
	p := thm.palette()
	g := &_studio_v2.graph
	cv := &_studio_v2.cv

	im.BeginChild("##mat_v2_graph_host", {avail_w, avail_h}, {}, {.NoScrollbar, .NoScrollWithMouse})
	defer im.EndChild()

	c_min := im.GetWindowPos()
	c_max := c_min + im.GetWindowSize()

	graph_changed := false
	uniform_val_only_changed := false
	continuous_edit := false

	if nc.canvas_begin(cv, "##mat_v2_node_canvas") {
		dl := im.GetWindowDrawList()
		zm := max(cv.zoom, nc.CANVAS_ZOOM_MIN)
		g.pan  = cv.pan
		g.zoom = cv.zoom
		st_base := im.GetStyle()
		node_font_px := clamp(st_base.FontSizeBase * zm, 6.0, 52.0)
		pin_row_h := max(node_font_px + 8.0 * zm, 22.0 * zm)
		pin_row_step := pin_row_h + 4.0 * zm

		// Draw Comment Boxes behind all nodes
		for &n in g.nodes {
			if n.kind != .Comment_Box do continue
			bmin := nc.canvas_to_screen(cv, n.pos)
			bmax := nc.canvas_to_screen(cv, n.pos + n.size)
			nc.canvas_draw_comment_box(dl, bmin, bmax, 26.0 * zm, n.const_val, fmt.ctprintf("%s", n.title), n.id == _studio_v2.selected_node_id, zm)
		}

		// Collect screen positions of every pin for accurate Bezier wire rendering
		Pin_Key :: struct { nid: i32, idx: i32, is_out: bool }
		pin_pos := make(map[Pin_Key]im.Vec2, len(g.nodes) * 6, context.temp_allocator)

		// First pass: deterministic pin anchor coordinates matching body row cadence
		for &n in g.nodes {
			if n.kind == .Comment_Box do continue
			nsz := nc.canvas_get_node_size(cv, int(n.id), {232, 120})
			rmin := nc.canvas_to_screen(cv, n.pos)
			w_sc := nsz.x * zm
			y_base := rmin.y + (nc.NODE_HEADER_H + 8.0) * zm + pin_row_h * 0.5
			for _, ii in n.inputs {
				pin_pos[{n.id, i32(ii), false}] = {rmin.x, y_base + f32(ii) * pin_row_step}
			}
			for _, oi in n.outputs {
				pin_pos[{n.id, i32(oi), true}] = {rmin.x + w_sc, y_base + f32(oi) * pin_row_step}
			}
		}

		// Render existing wires
		wstyle := nc.global_wire_style
		for &n in g.nodes {
			for &inp, ii in n.inputs {
				if !inp.connected do continue
				p0, ok0 := pin_pos[{inp.src.node_id, inp.src.pin_idx, true}]
				p1, ok1 := pin_pos[{n.id, i32(ii), false}]
				if !ok0 || !ok1 do continue
				wcol := im.GetColorU32ImVec4(glsl_type_pin_color(inp.type))
				swz_lbl: cstring = inp.src.swizzle != "" ? fmt.ctprintf(".%s", inp.src.swizzle) : nil
				nc.canvas_draw_wire(dl, p0, p1, wcol, wstyle, 2.1, 0.0, zm, swz_lbl)
			}
		}

		// Render active wire drag preview
		if _studio_v2.wire_drag_active {
			nc.canvas_draw_wire(dl, _studio_v2.wire_drag_from_pos, im.GetIO().MousePos, im.GetColorU32ImVec4(_studio_v2.wire_drag_color), wstyle, 2.2, 0.0, zm)
		}

		// Render all interactive nodes via shared `nc.canvas_node_block_begin` / `end`
		if !im.IsAnyItemActive() do _studio_v2.inline_drag_undo_pushed = false
		_push_inline_undo_once :: proc() {
			if !_studio_v2.inline_drag_undo_pushed {
				_studio_v2_push_undo()
				if im.IsAnyItemActive() do _studio_v2.inline_drag_undo_pushed = true
			}
		}
		delete_id: i32 = 0
		for &n in g.nodes {
			if n.kind == .Comment_Box do continue
			im.PushIDInt(n.id)
			npos := im.Vec2{n.pos.x, n.pos.y}
			cat_lbl: cstring = "NODE"
			switch n.kind {
			case .Surface_Input:     cat_lbl = "INPUT"
			case .Surface_Output:    cat_lbl = "MASTER PBR"
			case .Func_Call:         cat_lbl = "GLSL FN"
			case .Uniform_Param:     cat_lbl = "MATERIAL UBO"
			case .Sampler_Decl:      cat_lbl = fmt.ctprintf("BINDING %d", n.sampler_binding)
			case .Constant:          cat_lbl = "CONST"
			case .Custom_GLSL_Block: cat_lbl = "CUSTOM GLSL"
			case .Comment_Box:
			}

			// Measure exact pin text widths at node zoom BEFORE creating the node block
			// so output labels NEVER clip past the right edge or overlap input controls!
			im.PushFontFloat(nil, node_font_px)
			max_left_w: f32 = 0.0
			for &inp in n.inputs {
				iw := im.CalcTextSize(fmt.ctprintf("%s", inp.name)).x
				if !inp.connected && inp.type != .Sampler2D {
					iw += 84.0 * zm
				}
				max_left_w = max(max_left_w, iw)
			}
			max_right_w: f32 = 0.0
			for &outp in n.outputs {
				ow := im.CalcTextSize(fmt.ctprintf("%s", outp.name)).x
				max_right_w = max(max_right_w, ow)
			}
			im.PopFont()
			dyn_min_w := mat_v2_compute_node_min_width(max_left_w, max_right_w, zm, 226.0)

			spec := nc.Node_Block_Spec{
				id               = int(n.id),
				title            = fmt.ctprintf("%s", n.title),
				category         = cat_lbl,
				color            = _node_header_color(n.kind),
				min_width        = dyn_min_w,
				label_col_width  = 64.0,
				ctrl_col_width   = 64.0,
				has_code_btn     = (n.kind == .Func_Call || n.kind == .Custom_GLSL_Block),
				code_btn_tooltip = "Jump to GLSL code pane",
			}
			blk, _ := nc.canvas_node_block_begin(cv, &npos, spec)
			if npos.x != n.pos.x || npos.y != n.pos.y {
				if _studio_v2.dragging_node_id != n.id {
					_studio_v2_push_undo()
					_studio_v2.dragging_node_id = n.id
				}
				n.pos = {npos.x, npos.y}
			}
			n.collapsed = blk.collapsed
			if blk.selected {
				_studio_v2.selected_node_id = n.id
			}
			if blk.clicked_code {
				if _studio_v2.view_mode == .Graph_Only do _studio_v2.view_mode = .Split
				_studio_v2.code_pane_focused = true
			}

			if blk.body_open {
				io := im.GetIO()
				max_rows := max(len(n.inputs), len(n.outputs))
				body_x0 := blk.rmin.x + blk.pad_x
				row_y0_start := blk.rmin.y + (nc.NODE_HEADER_H + 8.0) * zm
				nc.canvas_node_note_body_width(&blk, max_left_w + max_right_w + ((max_left_w > 0 && max_right_w > 0) ? 18.0 * zm : 0.0) + 8.0 * zm)
				text_h := im.GetTextLineHeight()

				for ri in 0 ..< max_rows {
					row_top := row_y0_start + f32(ri) * pin_row_step
					row_y := row_top + pin_row_h * 0.5
					text_y := row_top + (pin_row_h - text_h) * 0.5
					left_end_x := body_x0

					im.SetCursorScreenPos({body_x0, row_top})

					// Left Input Pin + Inline Default Control
					if ri < len(n.inputs) {
						inp := &n.inputs[ri]
						p_in := im.Vec2{blk.rmin.x, row_y}
						p_col := glsl_type_pin_color(inp.type)
						dist_in := linalg.length([2]f32{io.MousePos.x - p_in.x, io.MousePos.y - p_in.y})
						hov_in := dist_in < 10.0 * zm
						nc.canvas_draw_port(dl, p_in, p_col, hov_in, _studio_v2.wire_drag_active && hov_in, inp.connected, zm)

						if _studio_v2.wire_drag_active && hov_in && im.IsMouseReleased(.Left) {
							if mat_graph_v2_can_connect(g, _studio_v2.wire_drag_src_node, _studio_v2.wire_drag_src_pin, n.id, i32(ri)) {
								_studio_v2_push_undo()
								if mat_graph_v2_connect(g, _studio_v2.wire_drag_src_node, _studio_v2.wire_drag_src_pin, n.id, i32(ri)) {
									graph_changed = true
								}
							}
							_studio_v2.wire_drag_active = false
						}
						if hov_in && inp.connected && im.IsMouseClicked(.Right) {
							_studio_v2_push_undo()
							mat_graph_v2_disconnect(g, n.id, i32(ri))
							cv.rmb_pressed_in_canvas = false
							graph_changed = true
						}

						im.SetCursorScreenPos({body_x0, text_y})
						in_lbl := fmt.ctprintf("%s", inp.name)
						im.TextColoredUnformatted(p.text_secondary, in_lbl)
						left_end_x = max(left_end_x, im.GetItemRectMax().x)
						if !inp.connected && inp.type != .Sampler2D {
							ctrl_x := left_end_x + 6.0 * zm
							im.SetCursorScreenPos({ctrl_x, row_top + max(f32(0), (pin_row_h - im.GetFrameHeight()) * 0.5)})
							im.SetNextItemWidth(76.0 * zm)
							im.PushIDInt(i32(ri) + 100)
							#partial switch inp.type {
							case .Float:
								lo := inp.has_range ? inp.range_min : f32(-1000)
								hi := inp.has_range ? inp.range_max : f32(1000)
								fv := inp.default_val[0]
								if im.DragFloat("##fv", &fv, 0.01, lo, hi, "%.2f") {
									_push_inline_undo_once()
									inp.default_val[0] = fv
									graph_changed = true
									continuous_edit = true
								}
							case .Int:
								iv := i32(inp.default_val[0])
								if im.DragInt("##iv", &iv, 0.2, i32(inp.has_range ? inp.range_min : -64), i32(inp.has_range ? inp.range_max : 64)) {
									_push_inline_undo_once()
									inp.default_val[0] = f32(iv)
									graph_changed = true
									continuous_edit = true
								}
							case .Vec2:
								v2 := [2]f32{inp.default_val[0], inp.default_val[1]}
								if im.DragFloat2("##v2", &v2, 0.02) {
									_push_inline_undo_once()
									inp.default_val[0], inp.default_val[1] = v2[0], v2[1]
									graph_changed = true
									continuous_edit = true
								}
							case .Vec3:
								v3 := [3]f32{inp.default_val[0], inp.default_val[1], inp.default_val[2]}
								if im.ColorEdit3("##c3", &v3, {.NoInputs}) {
									_push_inline_undo_once()
									inp.default_val[0], inp.default_val[1], inp.default_val[2] = v3[0], v3[1], v3[2]
									graph_changed = true
									continuous_edit = true
								}
							case .Vec4:
								v4 := inp.default_val
								if im.ColorEdit4("##c4", &v4, {.NoInputs}) {
									_push_inline_undo_once()
									inp.default_val = v4
									graph_changed = true
									continuous_edit = true
								}
							}
							left_end_x = max(left_end_x, im.GetItemRectMax().x)
							im.PopID()
						}
					}

					// Right Output Pin (dynamically right-aligned to exact text width — zero overlap!)
					if ri < len(n.outputs) {
						outp := &n.outputs[ri]
						p_out := im.Vec2{blk.rmin.x + blk.est_w_screen, row_y}
						p_col := glsl_type_pin_color(outp.type)
						dist_out := linalg.length([2]f32{io.MousePos.x - p_out.x, io.MousePos.y - p_out.y})
						hov_out := dist_out < 10.0 * zm
						nc.canvas_draw_port(dl, p_out, p_col, hov_out, false, true, zm)
						if hov_out && im.IsMouseClicked(.Left) {
							_studio_v2.wire_drag_active   = true
							_studio_v2.wire_drag_src_node = n.id
							_studio_v2.wire_drag_src_pin  = i32(ri)
							_studio_v2.wire_drag_from_pos = p_out
							_studio_v2.wire_drag_color    = p_col
						}
						out_lbl := fmt.ctprintf("%s", outp.name)
						out_tw := im.CalcTextSize(out_lbl).x
						out_x := mat_v2_output_label_x(blk.rmin.x, blk.est_w_screen, blk.pad_x, left_end_x, out_tw, zm)
						im.SetCursorScreenPos({out_x, text_y})
						im.TextColoredUnformatted(p_col, out_lbl)
					}

					// Advance group cursor cleanly to the exact bottom of this row
					im.SetCursorScreenPos({body_x0, row_top + pin_row_h})
					im.Dummy({1.0, 1.0})
				}
				if max_rows > 0 {
					im.SetCursorScreenPos({body_x0, row_y0_start + f32(max_rows) * pin_row_step})
				}

				// Node-kind specific inline editors (Uniform default value, Constant value, Custom GLSL preview)
				#partial switch n.kind {
				case .Uniform_Param, .Constant:
					im.SetNextItemWidth(130.0 * zm)
					val_ed := false
					#partial switch n.value_type {
					case .Float:
						lo := n.has_range ? n.param_range_min : f32(-1000)
						hi := n.has_range ? n.param_range_max : f32(1000)
						fv := n.const_val[0]
						if im.DragFloat("##uv_f", &fv, 0.02, lo, hi, "%.3f") {
							_push_inline_undo_once()
							n.const_val[0] = fv; val_ed = true
						}
					case .Vec2:
						v2 := [2]f32{n.const_val[0], n.const_val[1]}
						if im.DragFloat2("##uv_2", &v2, 0.02) {
							_push_inline_undo_once()
							n.const_val[0], n.const_val[1] = v2[0], v2[1]; val_ed = true
						}
					case .Vec3:
						v3 := [3]f32{n.const_val[0], n.const_val[1], n.const_val[2]}
						if im.ColorEdit3("##uv_3", &v3) {
							_push_inline_undo_once()
							n.const_val[0], n.const_val[1], n.const_val[2] = v3[0], v3[1], v3[2]; val_ed = true
						}
					case .Vec4:
						v4 := n.const_val
						if im.ColorEdit4("##uv_4", &v4) {
							_push_inline_undo_once()
							n.const_val = v4; val_ed = true
						}
					case .Bool:
						bv := n.const_val[0] >= 0.5
						if im.Checkbox("Enabled##uv_b", &bv) {
							_push_inline_undo_once()
							n.const_val[0] = bv ? 1.0 : 0.0; val_ed = true
						}
					case .Int:
						lo := n.has_range ? i32(n.param_range_min) : i32(-10000)
						hi := n.has_range ? i32(n.param_range_max) : i32(10000)
						iv := i32(math.round(n.const_val[0]))
						if im.DragInt("##uv_i", &iv, 1.0, lo, hi) {
							_push_inline_undo_once()
							n.const_val[0] = f32(iv); val_ed = true
						}
					case .UInt:
						lo := n.has_range ? max(i32(n.param_range_min), i32(0)) : i32(0)
						hi := n.has_range ? max(i32(n.param_range_max), lo) : i32(10000)
						uv := max(i32(math.round(n.const_val[0])), i32(0))
						if im.DragInt("##uv_u", &uv, 1.0, lo, hi) {
							_push_inline_undo_once()
							n.const_val[0] = f32(max(uv, i32(0))); val_ed = true
						}
					}
					if val_ed {
						if n.kind == .Uniform_Param {
							// Uniform default drags update live preview UBO in 0ms without spawning glslc!
							uniform_val_only_changed = true
						} else {
							graph_changed = true
							continuous_edit = true
						}
					}
				case .Sampler_Decl:
					// Texture thumbnail preview + searchable project texture picker + sRGB flag (all bindings 0..9!)
					tex_lbl := "None (White)"
					if !engine.asset_guid_is_empty(n.tex_guid) {
						if tp, tok := engine.asset_db_get_path(uuid.Identifier(n.tex_guid)); tok && tp != "" {
							tex_lbl = filepath.base(tp)
						} else if n.tex_path != "" {
							tex_lbl = filepath.base(n.tex_path)
						}
						if t_asset, t_ok := engine.texture_load(n.tex_guid); t_ok && t_asset.gfx != nil {
							thumb_sz := 42.0 * zm
							tpos := im.GetCursorScreenPos()
							im.Dummy({thumb_sz, thumb_sz})
							im.DrawList_AddImage(
								dl,
								im.TextureRef{_TexID = im.TextureID(uintptr(gfx.texture_imgui_id(t_asset.gfx)))},
								tpos, {tpos.x + thumb_sz, tpos.y + thumb_sz},
							)
							im.DrawList_AddRect(dl, tpos, {tpos.x + thumb_sz, tpos.y + thumb_sz}, im.GetColorU32ImVec4(p.border_strong), 3.0)
							im.SameLine(0, 6.0 * zm)
						}
					}
					im.BeginGroup()
					im.SetNextItemWidth(132.0 * zm)
					if im.BeginCombo("##smp_tex", fmt.ctprintf("%s", tex_lbl)) {
						im.SetNextItemWidth(-1)
						im.InputTextWithHint("##smp_tex_q", "Search textures...", cstring(&_studio_v2.sampler_search_buf[0]), len(_studio_v2.sampler_search_buf))
						s_terms := widgets.search_terms(strings.trim_right_null(string(_studio_v2.sampler_search_buf[:])))
						if len(s_terms) == 0 && im.Selectable("[None]", engine.asset_guid_is_empty(n.tex_guid)) {
							_studio_v2_push_undo()
							n.tex_guid = {}
							if n.tex_path != "" { delete(n.tex_path, g.allocator); n.tex_path = "" }
							graph_changed = true
						}
						for rt in collect_all_project_textures("", context.temp_allocator) {
							if len(s_terms) > 0 && !widgets.search_match(rt, s_terms) do continue
							if tid, tok := engine.asset_db_lookup_guid_any(rt); tok {
								if im.Selectable(fmt.ctprintf("%s (%s)", filepath.base(rt), filepath.dir(rt)), n.tex_guid == tid) {
									_studio_v2_push_undo()
									n.tex_guid = tid
									if n.tex_path != "" do delete(n.tex_path, g.allocator)
									n.tex_path = strings.clone(rt, g.allocator)
									graph_changed = true
								}
							}
						}
						im.EndCombo()
					}
					srgb_v := n.is_srgb
					if im.Checkbox("sRGB##smp_srgb", &srgb_v) {
						_studio_v2_push_undo()
						n.is_srgb = srgb_v
						graph_changed = true
					}
					im.EndGroup()
				case .Custom_GLSL_Block:
					im.TextColoredUnformatted(p.text_muted, fmt.ctprintf("%.42s", n.custom_code))
				}
			}

			nc.canvas_node_block_end(&blk)
			if blk.selected && !_studio_v2.code_pane_focused && im.IsWindowFocused(im.FocusedFlags_RootAndChildWindows) && im.IsKeyPressed(.Delete, false) && !im.GetIO().WantTextInput {
				delete_id = n.id
			}
			im.PopID()
		}

		if delete_id > 0 {
			if del_n := mat_graph_v2_find_node(g, delete_id); del_n != nil && del_n.kind != .Surface_Input && del_n.kind != .Surface_Output {
				_studio_v2_push_undo()
				if mat_graph_v2_remove_node(g, delete_id) {
					if _studio_v2.selected_node_id == delete_id do _studio_v2.selected_node_id = 0
					if _studio_v2.dragging_node_id == delete_id do _studio_v2.dragging_node_id = 0
					if _studio_v2.wire_drag_active && _studio_v2.wire_drag_src_node == delete_id {
						_studio_v2.wire_drag_active = false
						_studio_v2.wire_drag_src_node = 0
						_studio_v2.wire_drag_src_pin = 0
					}
					if _studio_v2.cv.sel == int(delete_id) do _studio_v2.cv.sel = -1
					delete_key(&_studio_v2.cv.selected_ids, int(delete_id))
					delete_key(&_studio_v2.cv.collapsed_ids, int(delete_id))
					delete_key(&_studio_v2.cv.node_sizes, int(delete_id))
					graph_changed = true
				}
			}
		}

		if !im.IsMouseDown(.Left) {
			_studio_v2.dragging_node_id = 0
		}
		if _studio_v2.wire_drag_active && im.IsMouseReleased(.Left) {
			_studio_v2.wire_drag_active = false
		}

		// Right-click Dynamic GLSL Function Catalog Add-Node Menu (ZERO hardcoded node enums!)
		if nc.canvas_begin_context_menu(cv, nil, 0, true) {
			if im.IsWindowAppearing() {
				zm_c := max(cv.zoom, nc.CANVAS_ZOOM_MIN)
				mp := im.GetMousePosOnOpeningCurrentPopup()
				_studio_v2.add_menu_pos_world = {(mp.x - cv.origin.x) / zm_c - cv.pan.x, (mp.y - cv.origin.y) / zm_c - cv.pan.y}
				_studio_v2.add_menu_search_buf = {}
			}
			im.TextColored(p.accent, "Add Shader Node (Auto-Discovered GLSL Catalog)")
			im.SetNextItemWidth(240)
			im.InputTextWithHint("##mat_v2_add_search", "Search mat_lib / user GLSL...", cstring(&_studio_v2.add_menu_search_buf[0]), len(_studio_v2.add_menu_search_buf))
			q := strings.trim_right_null(string(_studio_v2.add_menu_search_buf[:]))
			terms := widgets.search_terms(q)
			im.Separator()

			spawn_p := _studio_v2.add_menu_pos_world
			if len(terms) == 0 || widgets.search_match("Uniform Parameter Float Vec3 Vec4 Color MaterialUBO", terms) {
				if im.BeginMenu("Parameters & Samplers") {
					if im.MenuItem("Float Uniform (MaterialUBO)") {
						_studio_v2_push_undo()
						un := _next_unique_var_name(g, "u_scalar", context.temp_allocator)
						_ = mat_graph_v2_add_uniform_node(g, un, .Float, {1, 0, 0, 0}, spawn_p)
						graph_changed = true
					}
					if im.MenuItem("Vec3 / Color Uniform (MaterialUBO)") {
						_studio_v2_push_undo()
						un := _next_unique_var_name(g, "u_color", context.temp_allocator)
						_ = mat_graph_v2_add_uniform_node(g, un, .Vec3, {1, 1, 1, 1}, spawn_p)
						graph_changed = true
					}
					if im.MenuItem("Vec4 Uniform (MaterialUBO)") {
						_studio_v2_push_undo()
						un := _next_unique_var_name(g, "u_rgba", context.temp_allocator)
						_ = mat_graph_v2_add_uniform_node(g, un, .Vec4, {1, 1, 1, 1}, spawn_p)
						graph_changed = true
					}
					if im.MenuItem("Texture Sampler2D (set=2)") {
						_studio_v2_push_undo()
						next_b: u32 = 0
						for &en in g.nodes do if en.kind == .Sampler_Decl && en.sampler_binding >= next_b do next_b = en.sampler_binding + 1
						_ = mat_graph_v2_add_sampler_node(g, "", next_b, {}, "", true, spawn_p)
						graph_changed = true
					}
					if im.MenuItem("Custom GLSL Statement Block") {
						_studio_v2_push_undo()
						vn := _next_unique_var_name(g, "custom_col", context.temp_allocator)
						stmt := fmt.tprintf("vec3 %s = in_surf.world_normal * 0.5 + 0.5;", vn)
						_ = mat_graph_v2_add_custom_block(g, "Custom GLSL", stmt, vn, .Vec3, spawn_p)
						graph_changed = true
					}
					if im.MenuItem("Comment Box") {
						_studio_v2_push_undo()
						_ = mat_graph_v2_add_comment_box(g, "Shader Group", spawn_p)
					}
					im.EndMenu()
				}
			}

			// Group discovered GLSL functions by category automatically
			cats := make([dynamic]string, 0, 8, context.temp_allocator)
			cat_seen := make(map[string]bool, 8, context.temp_allocator)
			for &f in _studio_v2.catalog.funcs {
				if !(f.category in cat_seen) {
					cat_seen[f.category] = true
					append(&cats, f.category)
				}
			}
			slice.sort(cats[:])

			if len(terms) > 0 {
				for &f, fi in _studio_v2.catalog.funcs {
					hay := fmt.tprintf("%s %s %s %s", f.display_name, f.name, f.category, f.desc)
					if !widgets.search_match(hay, terms) do continue
					im.PushIDInt(i32(fi))
					if im.MenuItem(fmt.ctprintf("%s  [%s]", f.display_name, f.category)) {
						_studio_v2_push_undo()
						_ = mat_graph_v2_add_func_node(g, &f, spawn_p)
						graph_changed = true
					}
					im.PopID()
				}
			} else {
				for cat_name in cats {
					if im.BeginMenu(fmt.ctprintf("%s", cat_name)) {
						for &f, fi in _studio_v2.catalog.funcs {
							if f.category != cat_name do continue
							im.PushIDInt(i32(fi))
							if im.MenuItem(fmt.ctprintf("%s", f.display_name)) {
								_studio_v2_push_undo()
								_ = mat_graph_v2_add_func_node(g, &f, spawn_p)
								graph_changed = true
							}
							if f.desc != "" && im.IsItemHovered() {
								im.BeginTooltip()
								im.TextUnformatted(fmt.ctprintf("%s\n%s (%s)", f.desc, f.name, f.include_file))
								im.EndTooltip()
							}
							im.PopID()
						}
						im.EndMenu()
					}
				}
			}
			im.Separator()
			if im.MenuItem("Refresh GLSL Library Catalog") {
				glsl_catalog_refresh(&_studio_v2.catalog, "assets/shaders/lib", runtime.default_allocator())
				_studio_v2_set_status(fmt.tprintf("Catalog refreshed: %d GLSL material functions discovered", len(_studio_v2.catalog.funcs)))
			}
			im.EndPopup()
		}

		nc.canvas_end(cv)
	}

	// Shared async sync veil / Syntax-Error Hold badge!
	jump_ln := nc.draw_async_sync_overlay(
		&_studio_v2.async_sync,
		c_min, c_max,
		"Syncing .shader.glsl to Graph...",
		"Parsing GLSL edit — syncing Shader Graph...",
	)
	if jump_ln > 0 {
		if _studio_v2.view_mode == .Graph_Only do _studio_v2.view_mode = .Split
		ls, _ := cc.pt_line_bounds(&_studio_v2.code.pt, jump_ln)
		cc.canvas_set_cursor(&_studio_v2.code, ls)
		_studio_v2.code_pane_focused = true
	}

	if graph_changed {
		_studio_v2_sync_graph_to_code(trigger_preview = true, debounce_preview = continuous_edit)
	} else if uniform_val_only_changed {
		// Sync `@default(...)` comments in code pane without spawning `glslc`!
		_studio_v2_sync_graph_to_code(trigger_preview = false)
	}
}

@(private = "file")
_draw_glsl_code_pane :: proc(avail_w, avail_h: f32) {
	if !_studio_v2.code_init do return
	p := thm.palette()
	im.BeginChild("##mat_v2_code_pane", {avail_w, avail_h}, {}, {.NoScrollbar})
	defer im.EndChild()

	// Code pane mini-header
	im.TextColoredUnformatted(p.status_info, fmt.ctprintf("%s %s", icons.ICON_MD_CODE,
		_studio_v2.active_shader_path != "" ? filepath.base(_studio_v2.active_shader_path) : "CustomSurface.shader.glsl"))
	im.SameLine()
	if len(_studio_v2.diagnostics) > 0 {
		im.TextColoredUnformatted(p.status_error, fmt.ctprintf("(%d error%s)", len(_studio_v2.diagnostics), len(_studio_v2.diagnostics) == 1 ? "" : "s"))
		im.SameLine()
	}
	if im.SmallButton("Recompile Preview") {
		_studio_v2_flush_pending_code_lift()
		_ = _mat_sandbox_start_compile(
			cc.canvas_text(&_studio_v2.code),
			_studio_v2.active_shader_path,
			_studio_v2.active_mat_path,
			_studio_v2.active_mat_guid,
			&_studio_v2.graph,
			commit_to_disk = false,
			raw_unliftable = _studio_v2.raw_shader_unliftable,
		)
	}
	im.SameLine()
	if im.SmallButton("Re-lift -> Graph") {
		_studio_v2_notify_code_edited(immediate = true)
	}
	im.Separator()

	rem := im.GetContentRegionAvail()
	cfg := cc.Canvas_View_Config{
		profile           = cc.glsl_language_profile(),
		show_line_numbers = true,
		show_fold_gutter  = true,
	}
	ov := cc.Canvas_Overlays{
		diagnostics = _studio_v2.diagnostics,
	}
	res := cc.canvas_draw_surface(&_studio_v2.code, "##mat_v2_glsl_surface", {max(rem.x, 80), max(rem.y, 80)}, cfg, ov)
	_studio_v2.code_pane_focused = res.focused
	if res.edited {
		_studio_v2_notify_code_edited(immediate = false)
	}
}

@(private = "package")
_draw_shader_studio_v2_workspace :: proc() {
	p := thm.palette()

	// Poll completed background `.shader.glsl` -> `Mat_Graph_V2` async lift in ALL view modes (including `.Code_Only`!).
	if applied, _, _, _ := nc.async_sync_poll_and_apply(&_studio_v2.async_sync, &_studio_v2.graph, _studio_v2.active_shader_path, context.temp_allocator); applied {
		_studio_v2.raw_shader_unliftable = false
		if !engine.asset_guid_is_empty(_studio_v2.active_mat_guid) {
			if mat_ptr, lok := engine.material_load(_studio_v2.active_mat_guid); lok && mat_ptr != nil {
				_hydrate_graph_from_mat(&_studio_v2.graph, mat_ptr, preserve_existing = true)
			}
		}
		_studio_v2_reset_canvas_interaction(clear_layout_caches = false)
		clear(&_studio_v2.cv.collapsed_ids)
		clear(&_studio_v2.cv.node_sizes)
		_studio_v2.cv.pan  = _studio_v2.graph.pan
		_studio_v2.cv.zoom = _studio_v2.graph.zoom > 0.05 ? _studio_v2.graph.zoom : 1.0
		_studio_v2_sync_collapsed_to_canvas()
	}

	// Drain debounced preview compile once continuous slider drag settles (never preempt an in-flight disk commit!)
	if _studio_v2.preview_compile_pending && _studio_v2.code_init && !im.IsMouseDown(.Left) && im.GetTime() >= _studio_v2.preview_compile_at && !(_mat_sandbox.stage != .Idle && _mat_sandbox.commit_to_disk) {
		_studio_v2.preview_compile_pending = false
		_ = _mat_sandbox_start_compile(
			cc.canvas_text(&_studio_v2.code),
			_studio_v2.active_shader_path,
			_studio_v2.active_mat_path,
			_studio_v2.active_mat_guid,
			&_studio_v2.graph,
			commit_to_disk = false,
			raw_unliftable = _studio_v2.raw_shader_unliftable,
		)
	}

	// Top Workspace Mode & Compile Bar
	modes := [3]struct{ m: Mat_Studio_View_Mode, lbl: cstring }{
		{.Split,      "Split (Graph + GLSL)"},
		{.Graph_Only, "Visual Graph"},
		{.Code_Only,  "GLSL Code"},
	}
	for bm, bi in modes {
		if bi > 0 do im.SameLine(0, 4)
		dis := _studio_v2.raw_shader_unliftable && bm.m != .Code_Only
		if dis do im.BeginDisabled(true)
		act := (_studio_v2.view_mode == bm.m)
		if act do im.PushStyleColorImVec4(.Button, p.accent)
		if im.SmallButton(bm.lbl) && !dis do _studio_v2.view_mode = bm.m
		if act do im.PopStyleColor(1)
		if dis {
			im.EndDisabled()
			if im.IsItemHovered(im.HoveredFlags_AllowWhenDisabled) {
				widgets.tooltip("Raw GLSL shader without `void surface_eval(...)` — add `surface_eval` to enable Visual Graph.")
			}
		}
	}

	im.SameLine(0, 12)
	btn_ok := thm.lerp_col(p.bg_elevated, p.status_success, p.is_light ? 0.35 : 0.45)
	im.PushStyleColorImVec4(.Button, btn_ok)
	compile_clicked := im.SmallButton(fmt.ctprintf("%s Compile & Save .shader.glsl (F7)", icons.ICON_MD_PLAY_ARROW))
	im.PopStyleColor(1)
	if compile_clicked || (_studio_v2.window_focused && im.IsKeyPressed(.F7, false) && im.GetFrameCount() != _studio_v2.last_f7_frame) {
		_studio_v2.last_f7_frame = im.GetFrameCount()
		if _mat_path_is_readonly_engine_pkg(_studio_v2.active_shader_path) {
			_studio_v2_set_status("Engine shader is read-only — clone into project assets/ to save", is_err = true)
		} else {
			_studio_v2.preview_compile_pending = false
			_studio_v2_flush_pending_code_lift()
			_ = _mat_sandbox_start_compile(
				cc.canvas_text(&_studio_v2.code),
				_studio_v2.active_shader_path,
				_studio_v2.active_mat_path,
				_studio_v2.active_mat_guid,
				_studio_v2.raw_shader_unliftable ? nil : &_studio_v2.graph,
				commit_to_disk = true,
				raw_unliftable = _studio_v2.raw_shader_unliftable,
			)
		}
	}

	im.SameLine(0, 8)
	im.TextDisabledUnformatted(fmt.ctprintf("Catalog: %d GLSL nodes", len(_studio_v2.catalog.funcs)))
	if _studio_v2.status_text != "" {
		im.SameLine(0, 12)
		im.TextColoredUnformatted(_studio_v2.status_is_err ? p.status_error : p.status_info, fmt.ctprintf("%s", _studio_v2.status_text))
	}
	im.Separator()

	if _studio_v2.open_unsaved_switch_modal {
		im.OpenPopup("Unsaved Material Changes##mat_v2_unsaved")
		_studio_v2.open_unsaved_switch_modal = false
	}
	if im.BeginPopupModal("Unsaved Material Changes##mat_v2_unsaved", nil, {.AlwaysAutoResize}) {
		im.TextUnformatted("Save changes to the current material / shader graph before switching?")
		im.Separator()
		if im.Button("Save & Switch") {
			if mat_editor_save_active(sync_save = true) {
				target := strings.clone(_studio_v2.pending_switch_path, context.temp_allocator)
				im.CloseCurrentPopup()
				_ = _connect_material_editor_to_mat(target, force = true)
			}
		}
		im.SameLine()
		if im.Button("Discard & Switch") {
			target := strings.clone(_studio_v2.pending_switch_path, context.temp_allocator)
			im.CloseCurrentPopup()
			_ = _connect_material_editor_to_mat(target, force = true)
		}
		im.SameLine()
		if im.Button("Cancel") {
			if _studio_v2.pending_switch_path != "" {
				delete(_studio_v2.pending_switch_path, runtime.default_allocator())
				_studio_v2.pending_switch_path = ""
			}
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	avail := im.GetContentRegionAvail()
	if avail.x < 60 || avail.y < 60 do return

	switch _studio_v2.view_mode {
	case .Graph_Only:
		_studio_v2.code_pane_focused = false
		_draw_graph_v2_canvas(avail.x, avail.y)
	case .Code_Only:
		_draw_glsl_code_pane(avail.x, avail.y)
	case .Split:
		code_w := clamp(_studio_v2.code_split_w, 240.0, max(avail.x - 260.0, 240.0))
		graph_w := max(avail.x - code_w - widgets.SPLITTER_SIZE, 200.0)
		_draw_graph_v2_canvas(graph_w, avail.y)
		im.SameLine(0, 0)
		if widgets.splitter("##mat_v2_code_split", true, &graph_w, &code_w, 200.0, 240.0) {
			_studio_v2.code_split_w = code_w
		}
		im.SameLine(0, 0)
		_draw_glsl_code_pane(max(avail.x - graph_w - widgets.SPLITTER_SIZE, 200.0), avail.y)
	}
}
