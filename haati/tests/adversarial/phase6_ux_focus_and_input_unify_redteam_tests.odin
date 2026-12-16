package adversarial_tests

// =============================================================================
// Phase 6 Red-Team QA Torture Suite
// Search UX Polish (Animated Focus-Enlarge + Live Tooltips) & Input Unification
// =============================================================================
// Ruthless, fair adversarial audit targeting every Phase 6 UX & Input surface:
//   1. Static `hot_api` Catalog Deduplication & Purity Audit (+ Live Bank Parity)
//   2. Legacy Blueprint Hiding & Qualified Query Semantics
//   3. `vg_add_call_proc_node` Routing (`hot.bind_inputs` -> `.Bind_Input_Batch`)
//      & Blueprint Palette Unification Audit
//   4. Zero-Hardcoding Live `Proc_Catalog` Component/Type Docs & `TypeKey` Parity
//   5. Search Everywhere (`Ctrl+T`) & Autocomplete Qualified Symbol Tooltip Docs
//   6. `focus_list_step_factor` Math, Framerate Independence & NaN/Inf Poisoning
//   7. `focus_list_quantize_font_size` Atlas Safety & `focus_list_compute_lens_geometry`
//   8. Focus Overlay Stack Overflow/Underflow, Reduced Motion & Settings Sync
//   9. Headless ImGui Slot-Cap (>64 Rows) Eviction Thrash, Zero-Spin Idle & Empty ID
//  10. Headless ImGui UTF-8 Mid-Rune Truncation & Delayed Tooltip Contract
//
// Zero weakened assertions: genuine production bugs stay red with exact repros.

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

import cs "haati:editor/code_studio"
import editor_visuals "haati:editor/editor_visuals"
import fe_ed "haati:editor/hierarchy"
import vs "haati:editor/visual_script"
import widgets "haati:editor/widgets"
import engine "haati:engine"
import im "haati:external/odin-imgui"

// =============================================================================
// Headless Dear ImGui 1.92 Test Context Helper (Zero Disk I/O, Zero Leaks)
// =============================================================================

@(private = "file")
_P6_Headless_ImGui :: struct {
	ctx:      ^im.Context,
	prev_ctx: ^im.Context,
}

@(private = "file")
_p6_imgui_begin :: proc(width: f32 = 1280.0, height: f32 = 720.0) -> (h: _P6_Headless_ImGui) {
	h.prev_ctx = im.GetCurrentContext()
	h.ctx = im.CreateContext()
	im.SetCurrentContext(h.ctx)
	io := im.GetIO()
	io.IniFilename = nil
	io.LogFilename = nil
	io.DisplaySize = {width, height}
	io.DeltaTime = 1.0 / 60.0
	io.BackendFlags += {.RendererHasTextures}
	im.FontAtlas_AddFontDefault(io.Fonts)
	widgets.focus_list_reset_anim_state()
	return h
}

@(private = "file")
_p6_imgui_end :: proc(h: ^_P6_Headless_ImGui) {
	widgets.focus_list_reset_anim_state()
	if h.ctx != nil {
		im.DestroyContext(h.ctx)
		h.ctx = nil
	}
	im.SetCurrentContext(h.prev_ctx)
}

@(private = "file")
_p6_tooltip_rendered_after_render :: proc() -> (rendered: bool, height_px: f32, vtx_count: i32) {
	dd := im.GetDrawData()
	if dd == nil || !dd.Valid || dd.CmdListsCount <= 0 || dd.CmdLists.Data == nil do return false, 0.0, 0
	lists := ([^]^im.DrawList)(dd.CmdLists.Data)[:dd.CmdListsCount]
	for dl in lists {
		if dl == nil || dl._OwnerName == nil do continue
		nm := string(dl._OwnerName)
		if strings.contains(nm, "Tooltip") && dl.VtxBuffer.Size > 0 && dl.VtxBuffer.Data != nil {
			verts := ([^]im.DrawVert)(dl.VtxBuffer.Data)[:dl.VtxBuffer.Size]
			min_y := verts[0].pos.y
			max_y := verts[0].pos.y
			for v in verts {
				if v.pos.y < min_y do min_y = v.pos.y
				if v.pos.y > max_y do max_y = v.pos.y
			}
			return true, max_y - min_y, dl.VtxBuffer.Size
		}
	}
	return false, 0.0, 0
}

// =============================================================================
// 1. Static `hot_api` Catalog Deduplication, Purity & Live Bank Audit
// =============================================================================
@(test)
test_p6_ux_static_hot_api_dedup_and_purity_audit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1A. Bounds & zero duplicate `(import_path, name)` entries across `BP_STATIC_HOT_API_CATALOG`
	counts := make(map[string]int, len(engine.BP_STATIC_HOT_API_CATALOG), context.temp_allocator)
	for entry in engine.BP_STATIC_HOT_API_CATALOG {
		p_end := int(entry.param_start) + int(entry.param_count)
		r_end := int(entry.result_start) + int(entry.result_count)
		testing.expectf(t, p_end <= len(engine.BP_STATIC_HOT_API_PARAMS),
			"1A: static entry %s.%s param slice [%d..<%d] out of bounds (%d)",
			entry.import_alias, entry.name, entry.param_start, p_end, len(engine.BP_STATIC_HOT_API_PARAMS))
		testing.expectf(t, r_end <= len(engine.BP_STATIC_HOT_API_PARAMS),
			"1A: static entry %s.%s result slice [%d..<%d] out of bounds (%d)",
			entry.import_alias, entry.name, entry.result_start, r_end, len(engine.BP_STATIC_HOT_API_PARAMS))
		k := fmt.tprintf("%s::%s", entry.import_path, entry.name)
		counts[k] = counts[k] + 1
	}
	for k, cnt in counts {
		testing.expectf(t, cnt == 1,
			"1A: duplicate entry %q in BP_STATIC_HOT_API_CATALOG (count=%d)", k, cnt)
	}

	// 1B. ZERO internal Proc_Group overload leaks in static catalog
	forbidden_overloads := [?]string{
		"bind_input_u32", "bind_input_bitset", "bind_input_enum", "bind_input_self_u32",
		"bind_inputs_ctx", "bind_inputs_self",
		"bind_move_u32", "bind_move_bitset",
		"bind_look_u32", "bind_look_bitset",
		"mask_of_u32", "mask_of_enum", "mask_of_bitset",
		"set_mask_u32", "set_mask_enum", "set_mask_bitset",
		"set_flag_enum", "set_flag_u32",
		"clear_flag_enum", "clear_flag_u32",
		"delay_self", "bind_action_self", "bind_vector_self",
		"bind_debug_key_self", "bind_delegate_self", "broadcast_delegate_self",
	}
	for bad in forbidden_overloads {
		bad_k := fmt.tprintf("haati:engine/hot_api::%s", bad)
		testing.expectf(t, counts[bad_k] == 0,
			"1B: internal Proc_Group overload %q leaked into BP_STATIC_HOT_API_CATALOG!", bad)
	}

	// 1C. ALL 14 unified V15 public entries exist ONCE each with non-empty live doc comments
	required_v15 := [?]string{
		"bind_input", "bind_inputs", "bind_move", "bind_look",
		"swap_input", "set_input_active", "unbind_input", "set_input_enabled",
		"set_mask", "set_flag", "clear_flag", "get_mask", "bit_of", "mask_of",
	}
	find_static :: proc(name: string, imp := "haati:engine/hot_api") -> (e: engine.BP_Catalog_Static_Entry, found: bool) {
		for it in engine.BP_STATIC_HOT_API_CATALOG {
			if it.name == name && (imp == "" || it.import_path == imp) do return it, true
		}
		return {}, false
	}
	for req in required_v15 {
		e, ok := find_static(req)
		req_k := fmt.tprintf("haati:engine/hot_api::%s", req)
		testing.expectf(t, ok && counts[req_k] == 1,
			"1C: unified V15 hot_api entry %q must exist exactly once (found=%v count=%d)", req, ok, counts[req_k])
		if ok {
			testing.expectf(t, len(strings.trim_space(e.doc)) > 0,
				"1C: unified V15 hot_api entry %q must have a non-empty live doc comment", req)
			testing.expectf(t, strings.has_prefix(e.sig, "hot."),
				"1C: unified V15 entry %q sig must start with 'hot.', got %q", req, e.sig)
			testing.expectf(t, e.line > 0,
				"1C: unified V15 entry %q must carry positive source line, got %d", req, e.line)
		}
	}

	// 1D. Strict purity contract (side-effectful mutators MUST be impure; queries/converters MUST be pure)
	must_be_impure := [?]string{
		"swap_input", "bind_input", "bind_inputs", "bind_move", "bind_look",
		"set_input_active", "unbind_input", "set_input_enabled",
		"set_mask", "set_flag", "clear_flag", "delay",
	}
	for nm in must_be_impure {
		e, ok := find_static(nm)
		testing.expectf(t, ok, "1D: expected impure hot_api entry %q to exist", nm)
		if ok {
			testing.expectf(t, !e.is_pure,
				"1D: side-effectful hot.%s MUST have is_pure == false (got true — would lose Exec pins in Blueprint!)", nm)
		}
	}

	must_be_pure := [?]string{
		"get_mask", "bit_of", "mask_of",
	}
	for nm in must_be_pure {
		e, ok := find_static(nm)
		testing.expectf(t, ok, "1D: expected pure hot_api entry %q to exist", nm)
		if ok {
			testing.expectf(t, e.is_pure,
				"1D: query/converter hot.%s MUST have is_pure == true (got false)", nm)
		}
	}

	// 1E. Live initialized Proc_Catalog bank parity (no AST-scan overload leaks back into hot_api)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()
	for bad in forbidden_overloads {
		_, leaked := engine.proc_catalog_find_entry("haati:engine/hot_api", bad, context.temp_allocator)
		testing.expectf(t, !leaked,
			"1E: live Proc_Catalog leaked internal hot_api overload %q after full background AST scan!", bad)
	}
	for req in required_v15 {
		ent, ok := engine.proc_catalog_find_entry("haati:engine/hot_api", req, context.temp_allocator)
		testing.expectf(t, ok, "1E: live Proc_Catalog missing unified hot_api entry %q", req)
		if ok {
			testing.expectf(t, len(strings.trim_space(ent.doc)) > 0,
				"1E: live Proc_Catalog entry hot.%s lost its doc comment", req)
		}
	}
}

// =============================================================================
// 2. Legacy Blueprint Hiding & Qualified Query Semantics
// =============================================================================
@(test)
test_p6_ux_legacy_bp_hiding_and_qualified_query_audit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	HOT_IMP :: "haati:engine/hot_api"
	legacy_procs := [?]string{"bind_action", "bind_vector", "unbind_action", "unbind_vector", "unbind_all"}
	generic_queries := [?]string{"", "   ", "input", "bind", "jump", "unbind", "move", "look", "hot."}

	// 2A. Generic / empty queries MUST hide all 5 legacy wrappers
	for lp in legacy_procs {
		for q in generic_queries {
			testing.expectf(t, engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, lp, q),
				"2A: legacy hot.%s MUST be hidden for query %q", lp, q)
		}
	}

	// 2B. Explicit bare legacy queries MUST reveal matching legacy proc (case-insensitive & whitespace-trimmed)
	for lp in legacy_procs {
		testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, lp, lp),
			"2B: legacy hot.%s MUST be revealed when explicitly typing %q", lp, lp)
		upper_q := strings.to_upper(lp, context.temp_allocator)
		padded_q := fmt.tprintf("  %s  ", upper_q)
		testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, lp, padded_q),
			"2B: legacy hot.%s MUST be revealed for trimmed/uppercase query %q", lp, padded_q)
	}

	// Cross-isolation: typing "bind_action" must NOT reveal "bind_vector" or "unbind_all"
	testing.expect(t, engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, "bind_vector", "bind_action"),
		"2B: typing 'bind_action' must keep 'bind_vector' hidden")
	testing.expect(t, engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, "unbind_all", "bind_action"),
		"2B: typing 'bind_action' must keep 'unbind_all' hidden")
	testing.expect(t, engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, "bind_action", "bind_vector"),
		"2B: typing 'bind_vector' must keep 'bind_action' hidden")

	// 2C. Explicit QUALIFIED query (`hot.bind_action`, etc.) MUST ALSO reveal the legacy proc!
	//     Blueprint Studio displays every hot_api proc as `hot.<name>` and hints "type 'hot.' to narrow".
	for lp in legacy_procs {
		qual_q := fmt.tprintf("hot.%s", lp)
		testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, lp, qual_q),
			"2C: legacy hot.%s MUST be revealed when user explicitly types qualified name %q!", lp, qual_q)
	}

	// 2D. Unified V15 procs are NEVER hidden under any query
	v15_procs := [?]string{
		"bind_input", "bind_inputs", "bind_move", "bind_look",
		"swap_input", "set_input_active", "unbind_input", "set_input_enabled",
		"set_mask", "set_flag", "clear_flag", "get_mask", "bit_of", "mask_of",
	}
	probe_queries := [?]string{"", "input", "bind", "bind_action", "unbind_all", "hot.bind_input"}
	for vp in v15_procs {
		for q in probe_queries {
			testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(HOT_IMP, vp, q),
				"2D: V15 proc hot.%s must NEVER be hidden for query %q", vp, q)
		}
	}

	// 2E. Unrelated packages are NEVER hidden even if they declare identical proc names
	other_pkgs := [?]string{"", "project:combat", "haati:engine", "haati:packages/input_manager", "core:fmt"}
	for pkg in other_pkgs {
		for lp in legacy_procs {
			testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(pkg, lp, ""),
				"2E: unrelated package %q proc %q must NEVER be hidden", pkg, lp)
			testing.expectf(t, !engine.proc_catalog_is_legacy_bp_hidden(pkg, lp, "input"),
				"2E: unrelated package %q proc %q must NEVER be hidden for 'input'", pkg, lp)
		}
	}
}

// =============================================================================
// 3. `vg_add_call_proc_node` Routing & Blueprint Palette Unification Audit
// =============================================================================
@(test)
test_p6_ux_vg_add_call_proc_routing_and_palette_unification :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&g)

	// 3A. `hot.bind_inputs` MUST route to `.Bind_Input_Batch` with exact pins
	bi_batch_ent, ok_batch := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_inputs", context.temp_allocator)
	testing.expect(t, ok_batch, "3A: hot.bind_inputs must exist in Proc_Catalog")
	if ok_batch {
		uid := engine.vg_add_call_proc_node(&g, bi_batch_ent, {120, 80})
		n := engine.vg_find_node(&g, uid)
		testing.expect(t, n != nil, "3A: vg_add_call_proc_node(hot.bind_inputs) must create a node")
		if n != nil {
			testing.expectf(t, n.kind == .Bind_Input_Batch,
				"3A: hot.bind_inputs MUST spawn .Bind_Input_Batch, got %v", n.kind)
			testing.expectf(t, len(n.inputs) == 2,
				"3A: .Bind_Input_Batch must have 2 inputs (Exec + Inputs), got %d", len(n.inputs))
			testing.expectf(t, len(n.outputs) == 2,
				"3A: .Bind_Input_Batch must have 2 outputs (Exec + Bound), got %d", len(n.outputs))
			if len(n.inputs) == 2 {
				testing.expectf(t, n.inputs[0].name == "Exec" && n.inputs[0].pin_type == .Exec,
					"3A: input[0] must be Exec, got %q (%v)", n.inputs[0].name, n.inputs[0].pin_type)
				testing.expectf(t,
					n.inputs[1].name == "Inputs" &&
					n.inputs[1].pin_type == .Struct_Val &&
					n.inputs[1].container_kind == .Slice &&
					n.inputs[1].is_array &&
					n.inputs[1].custom_type_name == "hot.Hot_Input_Desc",
					"3A: input[1] must be Inputs: []hot.Hot_Input_Desc, got name=%q type=%v cont=%v arr=%v custom=%q",
					n.inputs[1].name, n.inputs[1].pin_type, n.inputs[1].container_kind, n.inputs[1].is_array, n.inputs[1].custom_type_name)
			}
			if len(n.outputs) == 2 {
				testing.expectf(t, n.outputs[0].name == "Exec" && n.outputs[0].pin_type == .Exec,
					"3A: output[0] must be Exec, got %q (%v)", n.outputs[0].name, n.outputs[0].pin_type)
				testing.expectf(t, n.outputs[1].name == "Bound" && n.outputs[1].pin_type == .Int,
					"3A: output[1] must be Bound: .Int, got %q (%v)", n.outputs[1].name, n.outputs[1].pin_type)
			}
		}
	}

	// 3B. `hot.bind_input` MUST spawn `.Call_Proc` (impure, Exec pins, non-empty live doc_comment)
	bi_ent, ok_bi := engine.proc_catalog_find_entry("haati:engine/hot_api", "bind_input", context.temp_allocator)
	testing.expect(t, ok_bi, "3B: hot.bind_input must exist in Proc_Catalog")
	if ok_bi {
		uid := engine.vg_add_call_proc_node(&g, bi_ent, {320, 80})
		n := engine.vg_find_node(&g, uid)
		testing.expect(t, n != nil, "3B: vg_add_call_proc_node(hot.bind_input) must create a node")
		if n != nil {
			testing.expectf(t, n.kind == .Call_Proc,
				"3B: hot.bind_input must spawn .Call_Proc, got %v", n.kind)
			testing.expect(t, !n.is_pure, "3B: hot.bind_input node must be impure (is_pure == false)")
			testing.expectf(t, n.call_import_path == "haati:engine/hot_api" && n.hot_proc_target == "bind_input",
				"3B: call metadata mismatch: path=%q target=%q", n.call_import_path, n.hot_proc_target)
			testing.expectf(t, len(strings.trim_space(n.doc_comment)) > 0,
				"3B: hot.bind_input node must carry non-empty live doc_comment")
			testing.expectf(t, strings.contains(n.doc_comment, "Hot_Input_Slot"),
				"3B: hot.bind_input doc_comment should come from live hot_api.odin source, got %q", n.doc_comment)
			testing.expect(t, len(n.inputs) >= 8 && n.inputs[0].pin_type == .Exec,
				"3B: hot.bind_input must have Exec + 7 data input pins")
			testing.expect(t, len(n.outputs) >= 2 && n.outputs[0].pin_type == .Exec,
				"3B: hot.bind_input must have Exec + Hot_Input_Handle output pins")
		}
	}

	// 3C. `hot.get_mask` MUST spawn pure `.Call_Proc` with ZERO Exec pins and live doc_comment
	gm_ent, ok_gm := engine.proc_catalog_find_entry("haati:engine/hot_api", "get_mask", context.temp_allocator)
	testing.expect(t, ok_gm, "3C: hot.get_mask must exist in Proc_Catalog")
	if ok_gm {
		uid := engine.vg_add_call_proc_node(&g, gm_ent, {520, 80})
		n := engine.vg_find_node(&g, uid)
		testing.expect(t, n != nil, "3C: vg_add_call_proc_node(hot.get_mask) must create a node")
		if n != nil {
			testing.expectf(t, n.kind == .Call_Proc && n.is_pure,
				"3C: hot.get_mask must spawn pure .Call_Proc (kind=%v pure=%v)", n.kind, n.is_pure)
			testing.expectf(t, len(n.inputs) > 0 && n.inputs[0].pin_type != .Exec,
				"3C: pure hot.get_mask must NOT have an Exec input pin")
			testing.expectf(t, len(n.outputs) > 0 && n.outputs[0].pin_type != .Exec,
				"3C: pure hot.get_mask must NOT have an Exec output pin")
			testing.expectf(t, len(strings.trim_space(n.doc_comment)) > 0,
				"3C: hot.get_mask must carry non-empty live doc_comment")
		}
	}

	// 3D. Blueprint Studio compiled palette catalog audit: zero hardcoded legacy input nodes,
	//     zero duplicate Make/Bind Input Array nodes, reusable `Make Array ([]T)` MUST exist!
	n_pal := vs.palette_catalog_count()
	testing.expect(t, n_pal > 0, "3D: compiled Blueprint Studio palette catalog must be non-empty")
	forbidden_labels := [?]string{
		"Bind Input: Jump",
		"[Input] Make Input Mapping Array",
		"[Input] Bind Input Array",
	}
	forbidden_kinds := [?]engine.VG_Node_Kind{
		.Bind_Input_Action,
		.Bind_Input_Vector,
		.Unbind_Input_Action,
		.Unbind_Input_Vector,
		.Unbind_All_Inputs,
		.Bind_Input_Batch,
	}
	has_make_array := false
	for i in 0 ..< n_pal {
		lbl, kind, ok := vs.palette_catalog_entry(i)
		testing.expect(t, ok, "3D: palette_catalog_entry must succeed for valid index")
		for fl in forbidden_labels {
			testing.expectf(t, !strings.contains(lbl, fl),
				"3D: compiled palette must NOT contain legacy/duplicate label %q (got %q)", fl, lbl)
		}
		for fk in forbidden_kinds {
			testing.expectf(t, kind != fk,
				"3D: compiled palette must NOT contain legacy/duplicate node kind %v (%q)", fk, lbl)
		}
		if kind == .Make_Array && strings.contains(lbl, "[Variable] Make Array ([]T)") {
			has_make_array = true
		}
	}
	testing.expect(t, has_make_array,
		"3D: compiled palette MUST contain reusable `[Variable] Make Array ([]T)` (.Make_Array)!")
}

// =============================================================================
// 4. Zero-Hardcoding Live `Proc_Catalog` Component/Type Docs & `TypeKey` Parity
// =============================================================================
@(test)
test_p6_ux_live_proc_catalog_type_docs_and_typekey_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 4A. Core engine, hot_api & plugin types MUST resolve live sig + [file:line] + Fields
	expected_types := [?]string{
		// Core engine structs & components
		"Transform", "Camera", "MeshRenderer", "MeshFilter", "SkinnedMeshRenderer",
		"Light", "ReflectionProbe", "VisualScriptRunner", "GPU_VFX_Emitter",
		"NavMeshAgent", "NavInvoker", "Canvas", "RectTransform",
		// hot_api structs & enums
		"Hot_Input_Desc", "Hot_Trigger_Edge",
		// Plugin @(component) structs
		"Rigidbody", "BoxCollider", "SphereCollider", "CapsuleCollider",
		"SpringArm3D", "PhysicsRope3D", "CSGVolume",
		"AudioSource", "AudioListener", "SpriteRenderer", "Rigidbody2D",
		"Button", "Image", "Text", "LayoutGroup", "ControlRig",
		"ArmatureDeformedMesh", "ProvingGroundDirector",
	}
	for tn in expected_types {
		doc := engine.proc_catalog_format_type_doc(tn, context.temp_allocator)
		testing.expectf(t, doc != "",
			"4A: proc_catalog_format_type_doc(%q) returned empty string — type missing from Proc_Catalog!", tn)
		if doc != "" {
			has_kind := strings.contains(doc, "struct (") || strings.contains(doc, "enum (")
			testing.expectf(t, has_kind,
				"4A: type doc for %q missing struct/enum signature, got:\n%s", tn, doc)
			testing.expectf(t, strings.contains(doc, ".odin:") && strings.contains(doc, "["),
				"4A: type doc for %q missing [file:line] provenance, got:\n%s", tn, doc)
			testing.expectf(t, strings.contains(doc, "Fields:"),
				"4A: type doc for %q missing Fields section, got:\n%s", tn, doc)
		}
	}

	// 4B. Real Odin `//` doc comments from source MUST surface in `proc_catalog_format_type_doc`!
	//     Test both plain structs (`Hot_Input_Desc` in hot_api.odin:89) AND `@(component)` structs
	//     with attributes between `//` doc comment and `:: struct` (`RectTransform` & `Canvas` in ui_canvas.odin).
	hid_doc := engine.proc_catalog_format_type_doc("Hot_Input_Desc", context.temp_allocator)
	testing.expectf(t, strings.contains(hid_doc, "24-byte POD descriptor"),
		"4B: Hot_Input_Desc must preserve its real Odin // doc comment, got:\n%s", hid_doc)

	rt_doc := engine.proc_catalog_format_type_doc("RectTransform", context.temp_allocator)
	testing.expectf(t, strings.contains(rt_doc, "PARENT rect") || strings.contains(rt_doc, "anchors"),
		"4B: @(component) RectTransform MUST preserve its Odin // doc comment above @(component) (ui_canvas.odin:27-33), got:\n%s", rt_doc)

	canvas_doc := engine.proc_catalog_format_type_doc("Canvas", context.temp_allocator)
	testing.expectf(t, strings.contains(canvas_doc, "sort_order") || strings.contains(canvas_doc, "Canvases"),
		"4B: @(component) Canvas MUST preserve its Odin // doc comment above @(component) (ui_canvas.odin:157-163), got:\n%s", canvas_doc)

	// 4B2. `proc_catalog_format_type_doc` promises "struct, enum, or type alias" (proc_catalog.odin:4287),
	//      and `Proc_Catalog` indexes `distinct` types as `.Type_Alias` (`proc_catalog.odin:1540`),
	//      so `Hot_Input_Handle` (`distinct u32`) & `Transform_Handle` (`distinct Handle`) MUST return live docs!
	he_doc := engine.proc_catalog_format_type_doc("Hot_Entity", context.temp_allocator)
	testing.expectf(t, he_doc != "" && strings.contains(he_doc, "struct (") && strings.contains(he_doc, "ABI-stable"),
		"4B2: proc_catalog_format_type_doc('Hot_Entity') must return live struct doc, got %q", he_doc)

	hih_doc := engine.proc_catalog_format_type_doc("Hot_Input_Handle", context.temp_allocator)
	testing.expectf(t, hih_doc != "" && strings.contains(hih_doc, "distinct u32") && strings.contains(hih_doc, "generational handle"),
		"4B2: proc_catalog_format_type_doc('Hot_Input_Handle') returned %q — proc_catalog_find_type_info (proc_catalog.odin:4236) excludes .Type_Alias despite format_type_doc promising type aliases!",
		hih_doc)
	th_doc := engine.proc_catalog_format_type_doc("Transform_Handle", context.temp_allocator)
	testing.expectf(t, th_doc != "" && strings.contains(th_doc, "distinct"),
		"4B2: proc_catalog_format_type_doc('Transform_Handle') returned %q — .Type_Alias types drop live hover docs!",
		th_doc)

	// 4C. Type wrapper normalization (^T, []T, pkg.T) & graceful empty return on invalid inputs
	for wrapped in ([?]string{"^Transform", "[]Hot_Input_Desc", "[dynamic]Camera", "hot.Hot_Input_Desc", "engine.Camera", "physics3d.Rigidbody"}) {
		wd := engine.proc_catalog_format_type_doc(wrapped, context.temp_allocator)
		testing.expectf(t, wd != "",
			"4C: wrapped/qualified type %q must resolve cleanly via proc_catalog_format_type_doc", wrapped)
	}
	for invalid in ([?]string{"", "   ", "\t\n", "NonExistent_XYZ_999", "^", "[]", "hot."}) {
		inv_doc := engine.proc_catalog_format_type_doc(invalid, context.temp_allocator)
		testing.expectf(t, inv_doc == "",
			"4C: invalid type name %q must return empty string, got %q", invalid, inv_doc)
	}

	// 4D. CRITICAL `unified_catalog.odin` `TypeKey` -> `fmt.tprintf("%v", key)` parity audit!
	//     Verify EVERY curated bundle in `fe_ed.catalog_collect_items(.Add_Node, nil)` resolves via
	//     the exact `fmt.tprintf("%v", item.primary_key)` lookup used in `_uc_item_delayed_tooltip_text`!
	bundle_items := fe_ed.catalog_collect_items(.Add_Node, nil, context.temp_allocator)
	checked_bundles := 0
	for item in bundle_items {
		if item.kind == .Blueprint do continue
		if item.primary_key == engine.INVALID_TYPE_KEY do continue
		type_cand := fmt.tprintf("%v", item.primary_key)
		doc := engine.proc_catalog_format_type_doc(type_cand, context.temp_allocator)
		testing.expectf(t, doc != "",
			"4D: unified_catalog item %q has primary_key=%v -> %q which FAILED proc_catalog_format_type_doc!",
			item.name, item.primary_key, type_cand)
		checked_bundles += 1
	}
	testing.expectf(t, checked_bundles >= 20,
		"4D: expected at least 20 curated catalog bundles/components checked, got %d", checked_bundles)

	// 4E. Explicit TypeKey zero-value audit: `TypeKey(0) == {}` (`0`) vs `INVALID_TYPE_KEY` (`65535`)!
	//     In `unified_catalog.odin:880`, `_uc_item_delayed_tooltip_text` tests `if item.primary_key != {}`
	//     instead of `!= engine.INVALID_TYPE_KEY` — skipping enum index 0!
	zero_key := engine.TypeKey(0)
	testing.expectf(t, engine.proc_catalog_format_type_doc(fmt.tprintf("%v", zero_key), context.temp_allocator) != "",
		"4E: TypeKey(0) (%q) must resolve in Proc_Catalog", fmt.tprintf("%v", zero_key))
}

// =============================================================================
// 5. Search Everywhere (`Ctrl+T`) & Autocomplete Qualified Symbol Tooltip Docs
// =============================================================================
@(test)
test_p6_ux_search_everywhere_and_autocomplete_tooltip_doc_resolution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	engine.proc_catalog_init()
	engine.proc_catalog_wait_idle()

	// 5A. Prime Search Everywhere query `"bind_input"` -> must produce `hot.bind_input` symbol hit
	_ = cs.query_search_everywhere_hits("bind_input", .Symbols, context.temp_allocator)
	engine.proc_catalog_wait_idle()
	hits := cs.query_search_everywhere_hits("bind_input", .Symbols, context.temp_allocator)
	found_bi := false
	bi_idx := -1
	for h, i in hits {
		if h.kind == .Symbols && h.title == "hot.bind_input" {
			found_bi = true
			bi_idx = i
			break
		}
	}
	testing.expectf(t, found_bi,
		"5A: query_search_everywhere_hits('bind_input', .Symbols) must include 'hot.bind_input' (got %d hits)", len(hits))
	if !found_bi do return

	// 5B. Autocomplete tooltip lookup pattern (splitting `pkg.sym`) resolves `hot.bind_input` live doc
	ent_split, ok_split := engine.proc_catalog_find_entry("hot", "bind_input", context.temp_allocator)
	testing.expect(t, ok_split && len(ent_split.doc) > 0,
		"5B: proc_catalog_find_entry('hot', 'bind_input') must return live doc comment")

	// 5C. Drive REAL `cs.draw_search_everywhere_modal()` in headless ImGui and hover `hot.bind_input`!
	//     Because `code_search_everywhere.odin:248` calls `proc_catalog_find_entry("", h.title)`
	//     with unsplit `h.title == "hot.bind_input"`, it FAILS the lookup and falls back to a
	//     single-line `title — subtitle` tooltip instead of the multi-line live Odin doc comment!
	prev_delay := widgets.tooltip_idle_delay_sec
	widgets.tooltip_idle_delay_sec = 0.0 // allow immediate tooltip inspection for content check
	defer widgets.tooltip_idle_delay_sec = prev_delay

	h := _p6_imgui_begin(1280.0, 720.0)
	defer _p6_imgui_end(&h)
	io := im.GetIO()
	im.IO_AddFocusEvent(io, true)

	cs.open_search_everywhere(.Symbols)
	// Frames 1-2: open modal & let `SetKeyboardFocusHere()` activate `##se_q`
	for _ in 0 ..< 2 {
		im.NewFrame()
		cs.draw_search_everywhere_modal()
		im.Render()
	}

	// Frame 3: type "bind_input" into the focused `##se_q` search input
	im.IO_AddInputCharactersUTF8(io, "bind_input")
	im.NewFrame()
	cs.draw_search_everywhere_modal()
	im.Render()
	engine.proc_catalog_wait_idle()

	// Frames 4-5: let async search snapshot populate hits & child window layout settle
	modal_win: ^im.Window = nil
	var_se_child: ^im.Window = nil
	for _ in 0 ..< 2 {
		im.NewFrame()
		cs.draw_search_everywhere_modal()
		modal_win = im.FindWindowByName("##mh_search_everywhere")
		if gctx := im.GetCurrentContext(); gctx != nil && gctx.Windows.Data != nil && gctx.Windows.Size > 0 {
			wins := ([^]^im.Window)(gctx.Windows.Data)[:gctx.Windows.Size]
			for w in wins {
				if w != nil && w.Name != nil && strings.contains(string(w.Name), "##se_results") {
					var_se_child = w
					break
				}
			}
		}
		im.Render()
	}

	testing.expect(t, modal_win != nil && var_se_child != nil,
		"5C: Search Everywhere modal and ##se_results child window must exist")
	if modal_win != nil && var_se_child != nil {
		// Hover exact `bi_idx` row inside `##se_results` (26px row + ItemSpacing.y stride)
		item_sp_y := im.GetStyle().ItemSpacing.y
		hover_x := var_se_child.Pos.x + 120.0
		hover_y := var_se_child.Pos.y + 13.0 + f32(bi_idx) * (26.0 + item_sp_y)
		im.IO_AddMousePosEvent(io, hover_x, hover_y)

		// 5C1. REAL USER WORKFLOW: User pressed Ctrl+T, typed "bind_input" (search input `##se_q` still holds ActiveId),
		//      and moves mouse over the result row!
		//      Check whether active `InputText` blocks `focus_list_row` hover/tooltip!
		tip_while_typing := false
		tip_h_typing: f32 = 0.0
		for _ in 0 ..< 4 {
			im.NewFrame()
			cs.draw_search_everywhere_modal()
			im.Render()
			ok_t, th, _ := _p6_tooltip_rendered_after_render()
			if ok_t {
				tip_while_typing = true
				tip_h_typing = max(tip_h_typing, th)
			}
		}
		testing.expectf(t, tip_while_typing,
			"5C1: hovering a Search Everywhere row while search InputText is focused MUST trigger hover tooltip (child ContentSize.y=%.1f, ActiveId=%d; focus_list_row.odin:394 omits HoveredFlags_AllowWhenBlockedByActiveItem)",
			var_se_child.ContentSize.y, im.GetCurrentContext().ActiveId)

		// 5C2. Now blur `##se_q` (click empty header area of modal), then hover row `bi_idx`
		//      to isolate and inspect `_se_hit_tooltip_doc` rendered height directly!
		im.IO_AddMousePosEvent(io, modal_win.Pos.x + 580.0, modal_win.Pos.y + 12.0)
		im.IO_AddMouseButtonEvent(io, 0, true)
		im.NewFrame()
		cs.draw_search_everywhere_modal()
		im.Render()
		im.IO_AddMouseButtonEvent(io, 0, false)
		im.NewFrame()
		cs.draw_search_everywhere_modal()
		im.Render()

		im.IO_AddMousePosEvent(io, hover_x, hover_y)
		tip_rendered := false
		tip_h: f32 = 0.0
		line_h: f32 = 13.0
		for _ in 0 ..< 6 {
			im.NewFrame()
			line_h = im.GetTextLineHeight()
			cs.draw_search_everywhere_modal()
			im.Render()
			ok_tip, th, _ := _p6_tooltip_rendered_after_render()
			if ok_tip {
				tip_rendered = true
				tip_h = max(tip_h, th)
			}
		}
		// Close Search Everywhere cleanly via Escape
		im.IO_AddKeyEvent(io, .Escape, true)
		im.NewFrame()
		cs.draw_search_everywhere_modal()
		im.Render()
		im.IO_AddKeyEvent(io, .Escape, false)

		testing.expectf(t, tip_rendered,
			"5C2: hovering a Search Everywhere symbol row (after blurring input) must display its tooltip (child Pos=%v ContentSize=%v hover=(%.1f,%.1f) bi_idx=%d ActiveId=%d)",
			var_se_child.Pos, var_se_child.ContentSize, hover_x, hover_y, bi_idx, im.GetCurrentContext().ActiveId)
		// Live `hot.bind_input` doc has 5 lines (`sig\n[file:line]\n\ndoc_line1\ndoc_line2`),
		// so its rendered tooltip box height MUST be >= 4.0 * line_h (~65+ px)!
		// The broken unsplit fallback (`h.title — h.subtitle`) is only 1 single line (~29 px incl. padding)!
		testing.expectf(t, tip_h >= line_h * 4.0,
			"5C2: Search Everywhere tooltip for 'hot.bind_input' lost its live Odin doc comment! (tooltip height=%.1f px vs line_h=%.1f px — expected >= %.1f px multi-line doc, got 1-line fallback because code_search_everywhere.odin:248 passes unsplit 'hot.bind_input' to proc_catalog_find_entry)",
			tip_h, line_h, line_h * 4.0)
	}
}

// =============================================================================
// 6. `focus_list_step_factor` Math, Framerate Independence & NaN/Inf Poisoning
// =============================================================================
@(test)
test_p6_ux_focus_step_factor_math_framerate_and_nan_poison :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 6A. Monotonic 0 -> 1 and 1 -> 0 across 60Hz, 120Hz, 240Hz, settling within <= 60 frames at 60Hz
	{
		cur: f32 = 0.0
		settled_at := -1
		for step in 1 ..< 65 {
			nxt, act := widgets.focus_list_step_factor(cur, 1.0, 1.0 / 60.0)
			testing.expectf(t, nxt >= cur && nxt <= 1.0,
				"6A: 0->1 must be monotonic in [0,1] (step=%d prev=%.6f next=%.6f)", step, cur, nxt)
			cur = nxt
			if !act {
				settled_at = step
				break
			}
		}
		testing.expectf(t, settled_at > 0 && settled_at <= 60 && cur == 1.0,
			"6A: 0->1 at 60Hz must settle cleanly to 1.0 within <= 60 frames (settled_at=%d cur=%.6f)", settled_at, cur)
	}
	{
		cur: f32 = 1.0
		settled_at := -1
		for step in 1 ..< 65 {
			nxt, act := widgets.focus_list_step_factor(cur, 0.0, 1.0 / 60.0)
			testing.expectf(t, nxt <= cur && nxt >= 0.0,
				"6A: 1->0 must be monotonically decreasing in [0,1] (step=%d prev=%.6f next=%.6f)", step, cur, nxt)
			cur = nxt
			if !act {
				settled_at = step
				break
			}
		}
		testing.expectf(t, settled_at > 0 && settled_at <= 60 && cur == 0.0,
			"6A: 1->0 at 60Hz must settle cleanly to 0.0 within <= 60 frames (settled_at=%d cur=%.6f)", settled_at, cur)
	}

	// 6B. Framerate independence: 60Hz vs 120Hz vs 240Hz at identical elapsed wall time (0.05s, 0.10s, 0.20s)
	sim_elapsed :: proc(hz: int, total_sec: f32) -> f32 {
		dt := 1.0 / f32(hz)
		steps := int(math.round(total_sec * f32(hz)))
		v: f32 = 0.0
		for _ in 0 ..< steps {
			v, _ = widgets.focus_list_step_factor(v, 1.0, dt, 18.0, 0.0001, true)
		}
		return v
	}
	for elapsed in ([?]f32{0.05, 0.10, 0.20}) {
		v60  := sim_elapsed(60,  elapsed)
		v120 := sim_elapsed(120, elapsed)
		v240 := sim_elapsed(240, elapsed)
		analytic := f32(1.0) - math.exp(f32(-18.0) * elapsed)
		testing.expectf(t, abs(v60 - v120) < 1e-4 && abs(v120 - v240) < 1e-4 && abs(v60 - analytic) < 1e-4,
			"6B: framerate independence failed at T=%.2fs (60Hz=%.6f 120Hz=%.6f 240Hz=%.6f exact=%.6f)",
			elapsed, v60, v120, v240, analytic)
	}

	// 6C. Reduced-motion instant snap (`enabled == false`)
	{
		n1, a1 := widgets.focus_list_step_factor(0.0, 1.0, 0.0, 18.0, 0.002, false)
		testing.expectf(t, n1 == 1.0 && !a1, "6C: disabled must snap 0->1 immediately with active=false (got %.4f, %v)", n1, a1)
		n2, a2 := widgets.focus_list_step_factor(1.0, 0.0, math.nan_f32(), 18.0, 0.002, false)
		testing.expectf(t, n2 == 0.0 && !a2, "6C: disabled must snap 1->0 even on NaN dt (got %.4f, %v)", n2, a2)
	}

	// 6D. NaN / +Inf / -Inf / negative / huge dt safety on `current`, `target`, `dt`
	nan_v  := math.nan_f32()
	pinf_v := math.inf_f32(1)
	ninf_v := math.inf_f32(-1)

	bad_vals := [?]f32{nan_v, pinf_v, ninf_v, -10.0, 0.0, 999.0}
	for bv in bad_vals {
		n_cur, _ := widgets.focus_list_step_factor(bv, 1.0, 1.0 / 60.0)
		testing.expectf(t, !math.is_nan(n_cur) && !math.is_inf(n_cur) && n_cur >= 0.0 && n_cur <= 1.0,
			"6D: bad current=%v produced invalid next=%v", bv, n_cur)

		n_tgt, _ := widgets.focus_list_step_factor(0.5, bv, 1.0 / 60.0)
		testing.expectf(t, !math.is_nan(n_tgt) && !math.is_inf(n_tgt) && n_tgt >= 0.0 && n_tgt <= 1.0,
			"6D: bad target=%v produced invalid next=%v", bv, n_tgt)

		n_dt, _ := widgets.focus_list_step_factor(0.25, 1.0, bv)
		testing.expectf(t, !math.is_nan(n_dt) && !math.is_inf(n_dt) && n_dt >= 0.0 && n_dt <= 1.0,
			"6D: bad dt=%v produced invalid next=%v", bv, n_dt)
	}

	// 6E. Adversarial NaN/Inf poisoning on `speed` and `settle_eps`!
	//     Must NEVER output NaN and MUST still settle in finite frames (no infinite busy-spin!).
	n_spd, _ := widgets.focus_list_step_factor(0.0, 1.0, 1.0 / 60.0, nan_v, 0.002, true)
	testing.expectf(t, !math.is_nan(n_spd) && !math.is_inf(n_spd) && n_spd >= 0.0 && n_spd <= 1.0,
		"6E: NaN speed poisoned focus_list_step_factor output to %v!", n_spd)

	eps_cur: f32 = 0.0
	eps_settled := false
	for _ in 0 ..< 120 {
		nxt, act := widgets.focus_list_step_factor(eps_cur, 1.0, 1.0 / 60.0, 18.0, nan_v, true)
		testing.expectf(t, !math.is_nan(nxt) && !math.is_inf(nxt),
			"6E: NaN settle_eps produced NaN/Inf next=%v!", nxt)
		eps_cur = nxt
		if !act {
			eps_settled = true
			break
		}
	}
	testing.expectf(t, eps_settled,
		"6E: NaN settle_eps caused INFINITE SPIN (never settled in 120 frames, cur=%.6f)!", eps_cur)
}

// =============================================================================
// 7. `focus_list_quantize_font_size` & `focus_list_compute_lens_geometry`
// =============================================================================
@(test)
test_p6_ux_focus_quantize_and_lens_geometry_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	nan_v  := math.nan_f32()
	pinf_v := math.inf_f32(1)
	ninf_v := math.inf_f32(-1)

	// 7A. Font quantization: strict integer pixels, bounded [6..96], NaN/Inf/neg safe
	for base in ([?]f32{nan_v, pinf_v, ninf_v, -50.0, 0.0, 0.5, 6.0, 13.37, 14.0, 16.5, 72.0, 500.0}) {
		for sc in ([?]f32{nan_v, pinf_v, ninf_v, -5.0, 0.0, 0.8, 1.0, 1.073, 1.14, 1.35, 99.0}) {
			q := widgets.focus_list_quantize_font_size(base, sc)
			testing.expectf(t, !math.is_nan(q) && !math.is_inf(q),
				"7A: quantize(base=%v, scale=%v) produced NaN/Inf: %v", base, sc, q)
			testing.expectf(t, q >= 6.0 && q <= 96.0,
				"7A: quantize(base=%v, scale=%v) out of [6..96]: %v", base, sc, q)
			testing.expectf(t, math.floor(q) == q,
				"7A: quantize(base=%v, scale=%v) must be exact integer pixel, got %.4f", base, sc, q)
		}
	}

	// 7B. Font-atlas thrashing guard: <= 4 unique baked sizes across 200 tween steps
	for base_px in ([?]f32{13.0, 14.0, 15.0, 16.0}) {
		seen := make(map[int]bool, 8, context.temp_allocator)
		for i in 0 ..= 200 {
			ft := f32(i) / 200.0
			g := widgets.focus_list_compute_lens_geometry({0, 0}, {300, 26}, ft)
			q := widgets.focus_list_quantize_font_size(base_px, g.text_scale)
			seen[int(q)] = true
		}
		testing.expectf(t, len(seen) <= 4,
			"7B: Dear ImGui 1.92 font-atlas thrash! base=%.0fpx baked %d unique sizes across 200 tween steps (must be <= 4)",
			base_px, len(seen))
	}

	// 7C. Lens geometry: exact identity at t=0, symmetric pop-forward at t=1, clamping & NaN safety
	bmin := [2]f32{40.0, 100.0}
	bmax := [2]f32{340.0, 126.0}

	g0 := widgets.focus_list_compute_lens_geometry(bmin, bmax, 0.0)
	testing.expect(t, g0.card_min == bmin && g0.card_max == bmax, "7C: t=0 must be exact card rect identity")
	testing.expect(t, g0.text_scale == 1.0 && g0.slide_x == 0.0 && g0.shadow_alpha == 0.0 && g0.border_alpha == 0.0,
		"7C: t=0 must have zero scale/slide/shadow/border")
	testing.expect(t, g0.pill_max.x == g0.pill_min.x, "7C: t=0 must have zero-width pill")

	g1 := widgets.focus_list_compute_lens_geometry(bmin, bmax, 1.0)
	cfg := widgets.FOCUS_ROW_DEFAULT_CFG
	testing.expectf(t, g1.card_min == ({bmin.x - 2.0, bmin.y - cfg.expand_y_px}),
		"7C: t=1 card_min must expand symmetrically, got %v", g1.card_min)
	testing.expectf(t, g1.card_max == ({bmax.x + 2.0, bmax.y + cfg.expand_y_px}),
		"7C: t=1 card_max must expand symmetrically, got %v", g1.card_max)
	testing.expectf(t, abs(g1.text_scale - cfg.max_scale) < 1e-5 && abs(g1.slide_x - cfg.slide_px) < 1e-5,
		"7C: t=1 text_scale=%.4f slide_x=%.4f mismatch default cfg", g1.text_scale, g1.slide_x)
	testing.expect(t, g1.pill_max.x > g1.pill_min.x && g1.pill_max.y > g1.pill_min.y,
		"7C: t=1 must have positive-area pill")

	for bad_t in ([?]f32{-5.0, nan_v, pinf_v, ninf_v}) {
		gb := widgets.focus_list_compute_lens_geometry(bmin, bmax, bad_t)
		testing.expectf(t, gb.card_min == bmin && gb.card_max == bmax && gb.text_scale == 1.0,
			"7C: t=%v must clamp safely to t=0 identity, got %v", bad_t, gb)
	}
	g99 := widgets.focus_list_compute_lens_geometry(bmin, bmax, 99.0)
	testing.expect(t, g99.card_min == g1.card_min && g99.card_max == g1.card_max && g99.text_scale == g1.text_scale,
		"7C: t=99 must clamp cleanly to t=1")

	// 7D. Adversarial tiny 2px base rect: NO inverted rects and pill MUST stay inside card vertical bounds!
	tiny_min := [2]f32{10.0, 10.0}
	tiny_max := [2]f32{12.0, 12.0}
	for ft in ([?]f32{0.0, 0.5, 1.0}) {
		gt := widgets.focus_list_compute_lens_geometry(tiny_min, tiny_max, ft)
		testing.expectf(t, gt.card_max.x >= gt.card_min.x && gt.card_max.y >= gt.card_min.y,
			"7D: tiny 2px rect at t=%.1f produced inverted card: min=%v max=%v", ft, gt.card_min, gt.card_max)
		testing.expectf(t, gt.pill_max.x >= gt.pill_min.x && gt.pill_max.y >= gt.pill_min.y,
			"7D: tiny 2px rect at t=%.1f produced inverted pill: min=%v max=%v", ft, gt.pill_min, gt.pill_max)
		testing.expectf(t, gt.pill_min.y >= gt.card_min.y && gt.pill_max.y <= gt.card_max.y,
			"7D: tiny 2px rect at t=%.1f pushed pill OUTSIDE card bounds! card_y=[%.1f..%.1f] pill_y=[%.1f..%.1f]",
			ft, gt.card_min.y, gt.card_max.y, gt.pill_min.y, gt.pill_max.y)
	}

	// 7E. Adversarial INVERTED base rect (`base_min > base_max`): MUST NOT produce inverted card or pill rects!
	inv_min := [2]f32{200.0, 100.0}
	inv_max := [2]f32{50.0, 20.0}
	for ft in ([?]f32{0.0, 0.5, 1.0}) {
		gi := widgets.focus_list_compute_lens_geometry(inv_min, inv_max, ft)
		testing.expectf(t, gi.card_max.x >= gi.card_min.x && gi.card_max.y >= gi.card_min.y,
			"7E: inverted base rect at t=%.1f produced INVERTED card rect! card_min=%v card_max=%v",
			ft, gi.card_min, gi.card_max)
		testing.expectf(t, gi.pill_max.x >= gi.pill_min.x && gi.pill_max.y >= gi.pill_min.y,
			"7E: inverted base rect at t=%.1f produced INVERTED pill rect! pill_min=%v pill_max=%v",
			ft, gi.pill_min, gi.pill_max)
	}

	// 7F. Poisoned NaN `Focus_Row_Anim_Config` must NEVER emit NaN geometry
	bad_cfg := widgets.Focus_Row_Anim_Config{
		max_scale   = nan_v,
		slide_px    = nan_v,
		expand_y_px = nan_v,
		speed       = nan_v,
		settle_eps  = nan_v,
	}
	gn := widgets.focus_list_compute_lens_geometry(bmin, bmax, 0.5, bad_cfg)
	testing.expectf(t,
		!math.is_nan(gn.card_min.x) && !math.is_nan(gn.card_min.y) &&
		!math.is_nan(gn.card_max.x) && !math.is_nan(gn.card_max.y) &&
		!math.is_nan(gn.text_scale) && !math.is_nan(gn.slide_x),
		"7F: NaN config fields poisoned lens geometry with NaN: %v", gn)
}

// =============================================================================
// 8. Focus Stack Overflow/Underflow, Reduced Motion & Editor Settings Defaults
// =============================================================================
@(test)
test_p6_ux_focus_stack_overflow_underflow_and_settings_sync :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 8A. Settings defaults: both `editor_visuals.appearance_settings.animated_search_focus`
	//     and `widgets.animated_search_focus` default to `true`.
	testing.expect(t, editor_visuals.appearance_settings.animated_search_focus == true,
		"8A: editor_visuals.appearance_settings.animated_search_focus must default to true")
	testing.expect(t, widgets.animated_search_focus == true,
		"8A: widgets.animated_search_focus must default to true")

	// 8B. `focus_list_has_active_anim()` with nil ImGui context must safely return false
	prev_ctx := im.GetCurrentContext()
	im.SetCurrentContext(nil)
	testing.expect(t, !widgets.focus_list_has_active_anim(),
		"8B: focus_list_has_active_anim() with nil ImGui context must return false")
	im.SetCurrentContext(prev_ctx)

	// 8C. Stack underflow & overflow torture (10x extra ends, 16-deep nesting > cap 8)
	widgets.focus_list_reset_anim_state()
	for _ in 0 ..< 10 {
		widgets.focus_list_end()
	}

	h := _p6_imgui_begin(1280.0, 720.0)
	defer _p6_imgui_end(&h)

	im.NewFrame()
	if im.Begin("##p6_stack_torture") {
		// 10 extra underflow pops inside a live window
		for _ in 0 ..< 10 {
			widgets.focus_list_end()
		}
		// Nest 16 levels deep (> _FOCUS_OVERLAY_STACK_MAX = 8)
		for d in 0 ..< 16 {
			widgets.focus_list_begin()
			_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id       = fmt.ctprintf("##nest_%d", d),
				label    = fmt.tprintf("Nested Row %d", d),
				selected = (d == 0 || d == 7 || d == 15),
			})
		}
		// Pop all 16 + 10 extra underflow pops
		for _ in 0 ..< 26 {
			widgets.focus_list_end()
		}
		// Verify normal balanced begin/end still renders cleanly afterwards
		widgets.focus_list_begin()
		r := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
			id       = "##post_torture",
			label    = "Post Torture Row",
			selected = true,
		})
		widgets.focus_list_end()
		testing.expect(t, r.focus_t > 0.0 && r.focus_t <= 1.0,
			"8C: focus_list_row must remain functional after 16-deep overflow & 10x underflow torture")
	}
	im.End()
	im.Render()

	// 8D. Reduced motion toggle (`widgets.animated_search_focus = false`) -> instant snap & zero active anim
	prev_anim := widgets.animated_search_focus
	defer widgets.animated_search_focus = prev_anim

	widgets.animated_search_focus = false
	testing.expect(t, !widgets.focus_list_has_active_anim(),
		"8D: focus_list_has_active_anim() must be false when animated_search_focus == false")

	im.NewFrame()
	if im.Begin("##p6_reduced_motion") {
		widgets.focus_list_begin()
		r := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
			id       = "##rm_row",
			label    = "Reduced Motion Row",
			selected = true,
		})
		widgets.focus_list_end()
		testing.expectf(t, r.focus_t == 1.0,
			"8D: reduced motion must snap focus_t to 1.0 on frame 1, got %.4f", r.focus_t)
		testing.expect(t, !widgets.focus_list_has_active_anim(),
			"8D: reduced motion must keep focus_list_has_active_anim() == false")
	}
	im.End()
	im.Render()
}

// =============================================================================
// 9. Headless ImGui Slot-Cap (>64 Rows) Eviction Thrash, 0-Spin Idle & Empty ID
// =============================================================================
@(test)
test_p6_ux_headless_imgui_slot_cap_thrash_and_zero_spin_idle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	prev_anim := widgets.animated_search_focus
	widgets.animated_search_focus = true
	defer widgets.animated_search_focus = prev_anim

	h := _p6_imgui_begin(1280.0, 900.0)
	defer _p6_imgui_end(&h)
	io := im.GetIO()
	io.DeltaTime = 1.0 / 60.0

	// 9A. Baseline small list (12 rows): Row 0 rises smoothly, converges to 1.0, and drops back to 0-spin idle!
	saw_active := false
	first_t: f32 = 0.0
	final_t: f32 = 0.0
	for f in 0 ..< 60 {
		im.NewFrame()
		if im.Begin("##p6_small_list") {
			widgets.focus_list_begin()
			for i in 0 ..< 12 {
				rr := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
					id       = fmt.ctprintf("##sm_%d", i),
					label    = fmt.tprintf("Small Item %d", i),
					selected = (i == 0),
				})
				if i == 0 {
					if f == 0 do first_t = rr.focus_t
					final_t = rr.focus_t
				}
			}
			widgets.focus_list_end()
		}
		im.End()
		if widgets.focus_list_has_active_anim() do saw_active = true
		im.Render()
	}
	testing.expectf(t, saw_active && first_t > 0.0 && first_t < 0.6,
		"9A: 12-row list must animate smoothly on frame 1 (saw_active=%v first_t=%.4f)", saw_active, first_t)
	testing.expectf(t, final_t == 1.0,
		"9A: 12-row list selected row must settle to 1.0 within 60 frames, got %.4f", final_t)
	testing.expect(t, !widgets.focus_list_has_active_anim(),
		"9A: 12-row list MUST release 0-spin idle pacing (focus_list_has_active_anim() == false) once settled!")

	// 9B. REALISTIC LARGE LIST (80 rows > `_FOCUS_SLOT_CAP = 64`, e.g. Unified Catalog's ~90 items!):
	//     Row 0 (default selected item) MUST converge to 1.0 and release 0-spin idle pacing!
	widgets.focus_list_reset_anim_state()
	large_row0_t: f32 = 0.0
	large_active_at_end := false
	for _ in 0 ..< 90 {
		im.NewFrame()
		if im.Begin("##p6_large_list_row0") {
			widgets.focus_list_begin()
			for i in 0 ..< 80 {
				rr := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
					id       = fmt.ctprintf("##lg_%d", i),
					label    = fmt.tprintf("Catalog Component %d", i),
					selected = (i == 0),
				})
				if i == 0 do large_row0_t = rr.focus_t
			}
			widgets.focus_list_end()
		}
		im.End()
		large_active_at_end = widgets.focus_list_has_active_anim()
		im.Render()
	}
	testing.expectf(t, large_row0_t >= 0.99,
		"9B: 80-row list (> 64 slot cap) Row 0 NEVER converged after 90 frames (stuck at focus_t=%.4f — LRU evicted slot 0 every frame!)",
		large_row0_t)
	testing.expectf(t, !large_active_at_end,
		"9B: 80-row list (> 64 slot cap) caused PERMANENT BUSY-SPIN! focus_list_has_active_anim() stayed TRUE after 90 idle frames!")

	// Also verify a selected row past index 64 (Row 72) converges and idles cleanly
	widgets.focus_list_reset_anim_state()
	large_row72_t: f32 = 0.0
	large72_active_at_end := false
	for _ in 0 ..< 90 {
		im.NewFrame()
		if im.Begin("##p6_large_list_row72") {
			widgets.focus_list_begin()
			for i in 0 ..< 80 {
				rr := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
					id       = fmt.ctprintf("##lg72_%d", i),
					label    = fmt.tprintf("Catalog Component %d", i),
					selected = (i == 72),
				})
				if i == 72 do large_row72_t = rr.focus_t
			}
			widgets.focus_list_end()
		}
		im.End()
		large72_active_at_end = widgets.focus_list_has_active_anim()
		im.Render()
	}
	testing.expectf(t, large_row72_t >= 0.99 && !large72_active_at_end,
		"9B: 80-row list Row 72 must settle cleanly (t=%.4f, active=%v)", large_row72_t, large72_active_at_end)

	// 9C. Empty string `id = ""` with distinct labels MUST NOT collide onto the same ImGui ItemID / anim slot!
	//     NOTE: Calling `focus_list_row(id = "")` at window root (without PushID) actually hard-aborts with
	//     Dear ImGui `IM_ASSERT(id != window->ID)` at `imgui.cpp:12041` because `focus_list_row.odin:389` checks
	//     `opts.id != nil` instead of `opts.id != nil && opts.id != ""`! Wrapping in `PushIDInt(1)` avoids
	//     aborting the test process while still exposing the exact ID/slot collision bug deterministically.
	widgets.focus_list_reset_anim_state()
	alpha_t: f32 = 0.0
	beta_t:  f32 = 0.0
	for _ in 0 ..< 10 {
		im.NewFrame()
		if im.Begin("##p6_empty_id_collision") {
			im.PushIDInt(1)
			widgets.focus_list_begin()
			ra := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id       = "",
				label    = "Row_Alpha",
				selected = true,
			})
			rb := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id       = "",
				label    = "Row_Beta",
				selected = false,
			})
			alpha_t = ra.focus_t
			beta_t  = rb.focus_t
			widgets.focus_list_end()
			im.PopID()
		}
		im.End()
		im.Render()
	}
	testing.expectf(t, alpha_t > 0.5 && beta_t < 0.05,
		"9C: rows with empty id='' and distinct labels collided on the SAME anim slot (and crash at window root via IM_ASSERT)! (alpha_t=%.4f beta_t=%.4f)",
		alpha_t, beta_t)
}

// =============================================================================
// 10. Headless ImGui UTF-8 Mid-Rune Truncation & Delayed Tooltip Contract
// =============================================================================
@(test)
test_p6_ux_headless_imgui_utf8_truncation_and_tooltip_delay_contract :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	prev_anim  := widgets.animated_search_focus
	prev_delay := widgets.tooltip_idle_delay_sec
	widgets.animated_search_focus  = true
	widgets.tooltip_idle_delay_sec = 0.55
	defer {
		widgets.animated_search_focus  = prev_anim
		widgets.tooltip_idle_delay_sec = prev_delay
	}

	// Wide headless canvas (4096px) so 255-char text is never CPU-clipped before vertex emission!
	h := _p6_imgui_begin(4096.0, 720.0)
	defer _p6_imgui_end(&h)
	io := im.GetIO()
	io.DeltaTime = 1.0 / 60.0

	// 10A. Delayed Tooltip Contract:
	//      Every caller omits `tooltip_delay` (`0.0` default in `Focus_List_Row_Opts`).
	//      Hovering for 1 frame (0.0167s << 0.55s) MUST NOT spawn a tooltip immediately;
	//      resting calmly for > 0.55s (40 frames = 0.67s) MUST open the tooltip!
	row_center: [2]f32
	// Warmup 2 frames so window rect is established and visible before hovering
	for _ in 0 ..< 2 {
		im.NewFrame()
		im.SetNextWindowPos({20.0, 20.0}, .Always)
		im.SetNextWindowSize({500.0, 200.0}, .Always)
		if im.Begin("##p6_tooltip_delay_win") {
			p0 := im.GetCursorScreenPos()
			widgets.focus_list_begin()
			_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id          = "##td_row",
				label       = "hot.bind_input",
				row_width   = 420.0,
				row_height  = 26.0,
				tooltip_doc = "hot.bind_input(self: Hot_Entity, ...) -> Hot_Input_Handle",
			})
			widgets.focus_list_end()
			row_center = {p0.x + 80.0, p0.y + 13.0}
		}
		im.End()
		im.Render()
	}

	// Move pointer onto row and stay stationary for 3 frames (elapsed = 0.05s << 0.55s).
	// NOTE: Dear ImGui hides a brand-new auto-fit tooltip for 1 single layout frame before drawing vertices,
	// so checking at Frame 3 (50ms << 550ms) cleanly distinguishes an instant 0s tooltip from a real 0.55s delayed tooltip!
	im.IO_AddMousePosEvent(io, row_center.x, row_center.y)
	tip_at_50ms := false
	hovered_frame1 := false
	for hf in 0 ..< 3 {
		im.NewFrame()
		im.SetNextWindowPos({20.0, 20.0}, .Always)
		im.SetNextWindowSize({500.0, 200.0}, .Always)
		if im.Begin("##p6_tooltip_delay_win") {
			widgets.focus_list_begin()
			rr := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id          = "##td_row",
				label       = "hot.bind_input",
				row_width   = 420.0,
				row_height  = 26.0,
				tooltip_doc = "hot.bind_input(self: Hot_Entity, ...) -> Hot_Input_Handle",
			})
			widgets.focus_list_end()
			if hf == 0 do hovered_frame1 = rr.hovered
		}
		im.End()
		im.Render()
		if ok_t, _, _ := _p6_tooltip_rendered_after_render(); ok_t {
			tip_at_50ms = true
		}
	}

	testing.expect(t, hovered_frame1, "10A: test harness cursor must hover the focus_list_row")
	testing.expect(t, !tip_at_50ms,
		"10A: default focus_list_row MUST respect widgets.tooltip_idle_delay_sec (0.55s), NOT pop up at 50ms! (Focus_List_Row_Opts.tooltip_delay defaults to 0.0, bypassing _check_idle_hover_ready's `< 0` global fallback)")

	// Now rest calmly for 40 frames (0.67s > 0.55s) -> tooltip MUST appear!
	tip_after_idle := false
	for _ in 0 ..< 40 {
		im.NewFrame()
		im.SetNextWindowPos({20.0, 20.0}, .Always)
		im.SetNextWindowSize({500.0, 200.0}, .Always)
		if im.Begin("##p6_tooltip_delay_win") {
			widgets.focus_list_begin()
			_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id          = "##td_row",
				label       = "hot.bind_input",
				row_width   = 420.0,
				row_height  = 26.0,
				tooltip_doc = "hot.bind_input(self: Hot_Entity, ...) -> Hot_Input_Handle",
			})
			widgets.focus_list_end()
		}
		im.End()
		im.Render()
		tip_after_idle, _, _ = _p6_tooltip_rendered_after_render()
	}
	testing.expect(t, tip_after_idle,
		"10A: delayed tooltip must open after resting stationary for > 0.55s")

	// Move mouse away before UTF-8 test
	im.IO_AddMousePosEvent(io, -100.0, -100.0)

	// 10B. UTF-8 Mid-Rune Truncation Torture in `_copy_zbuf` (`label_buf: [256]u8`, `badge_buf: [48]u8`, `sub_buf: [192]u8`):
	//      Compare exact overlay DrawList vertex count for:
	//        - Clean 254 ASCII 'A' chars (`254` bytes, fits completely)
	//        - 254 ASCII 'A' chars + 3-byte UTF-8 em-dash `"—"` (`0xE2 0x80 0x94`, total 257 bytes, straddling byte 255!)
	//      With UTF-8-safe truncation (`utf8_safe_prefix`), BOTH emit identical 254 glyphs (identical VtxBuffer delta).
	//      With raw byte slicing (`_copy_zbuf` copying 255 bytes = 254*'A' + orphan 0xE2), Dear ImGui decodes the broken
	//      lead byte `0xE2` as a 255th replacement glyph (`U+FFFD`/`?`), emitting +4 extra corrupt vertices!
	// Warm up `##p6_utf8_vtx_probe` window layout & font atlas once before measuring
	for _ in 0 ..< 2 {
		im.NewFrame()
		im.SetNextWindowPos({10.0, 10.0}, .Always)
		im.SetNextWindowSize({3900.0, 200.0}, .Always)
		if im.Begin("##p6_utf8_vtx_probe") {
			widgets.focus_list_begin()
			_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id         = "##utf8_warm",
				label      = "Warmup",
				badge_text = "W",
				subtitle   = "W",
				selected   = true,
				row_width  = 3800.0,
				row_height = 28.0,
			})
			widgets.focus_list_end()
		}
		im.End()
		im.Render()
	}

	measure_overlay_vtx_delta :: proc(label, badge, sub: string) -> i32 {
		widgets.focus_list_reset_anim_state()
		vtx_delta: i32 = 0
		im.NewFrame()
		im.SetNextWindowPos({10.0, 10.0}, .Always)
		im.SetNextWindowSize({3900.0, 200.0}, .Always)
		if im.Begin("##p6_utf8_vtx_probe") {
			dl := im.GetWindowDrawList()
			widgets.focus_list_begin()
			_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id         = "##utf8_row",
				label      = label,
				badge_text = badge,
				subtitle   = sub,
				selected   = true,
				row_width  = 3800.0,
				row_height = 28.0,
			})
			vtx_before := dl.VtxBuffer.Size
			widgets.focus_list_end()
			vtx_delta = dl.VtxBuffer.Size - vtx_before
		}
		im.End()
		im.Render()
		return vtx_delta
	}

	// Em-dash `"—"` is 3 UTF-8 bytes: 0xE2 0x80 0x94
	EM_DASH :: "\u2014"
	lbl_254 := strings.repeat("A", 254, context.temp_allocator)
	lbl_254_straddle := strings.concatenate({lbl_254, EM_DASH}, context.temp_allocator)
	vtx_lbl_clean    := measure_overlay_vtx_delta(lbl_254, "", "")
	vtx_lbl_straddle := measure_overlay_vtx_delta(lbl_254_straddle, "", "")
	testing.expectf(t, vtx_lbl_clean > 0 && vtx_lbl_straddle == vtx_lbl_clean,
		"10B: focus_list_row label_buf[256] split a 3-byte UTF-8 rune mid-sequence! (clean 254B vtx=%d vs 254B+emdash vtx=%d, diff=%+d corrupt replacement glyph verts)",
		vtx_lbl_clean, vtx_lbl_straddle, vtx_lbl_straddle - vtx_lbl_clean)

	bdg_46 := strings.repeat("B", 46, context.temp_allocator)
	bdg_46_straddle := strings.concatenate({bdg_46, EM_DASH}, context.temp_allocator)
	vtx_bdg_clean    := measure_overlay_vtx_delta("X", bdg_46, "")
	vtx_bdg_straddle := measure_overlay_vtx_delta("X", bdg_46_straddle, "")
	testing.expectf(t, vtx_bdg_clean > 0 && vtx_bdg_straddle == vtx_bdg_clean,
		"10B: focus_list_row badge_buf[48] split a 3-byte UTF-8 rune mid-sequence! (clean 46B vtx=%d vs 46B+emdash vtx=%d, diff=%+d corrupt replacement glyph verts)",
		vtx_bdg_clean, vtx_bdg_straddle, vtx_bdg_straddle - vtx_bdg_clean)

	sub_190 := strings.repeat("C", 190, context.temp_allocator)
	sub_190_straddle := strings.concatenate({sub_190, EM_DASH}, context.temp_allocator)
	vtx_sub_clean    := measure_overlay_vtx_delta("X", "", sub_190)
	vtx_sub_straddle := measure_overlay_vtx_delta("X", "", sub_190_straddle)
	testing.expectf(t, vtx_sub_clean > 0 && vtx_sub_straddle == vtx_sub_clean,
		"10B: focus_list_row sub_buf[192] split a 3-byte UTF-8 rune mid-sequence! (clean 190B vtx=%d vs 190B+emdash vtx=%d, diff=%+d corrupt replacement glyph verts)",
		vtx_sub_clean, vtx_sub_straddle, vtx_sub_straddle - vtx_sub_clean)
}

// =============================================================================
// 11. Cylindrical Drum-Roll Projection, Analytical Packing & Damped Focus Torture
// =============================================================================
@(test)
test_p6_ux_cylindrical_drum_roll_math_and_settling_torture :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	nan_v  := math.nan_f32()
	pinf_v := math.inf_f32(1)
	ninf_v := math.inf_f32(-1)
	cfg    := widgets.FOCUS_DRUM_DEFAULT_CFG

	// 11A. Exact cylindrical projection formulas on a 400px panel (R = 0.55 * 400 = 220px)
	pmin := [2]f32{100.0, 50.0}
	pmax := [2]f32{500.0, 450.0}
	fy   := f32(250.0)
	bh   := f32(28.0)
	R    := f32(400.0 * 0.55)

	v0 := widgets.focus_list_calc_drum_row(pmin, pmax, fy, fy, bh, cfg, pack_y = true)
	testing.expectf(t, abs(v0.cos_theta - 1.0) < 1e-5 && abs(v0.w_scale - 1.0) < 1e-5 && abs(v0.h_scale - 1.0) < 1e-5,
		"11A: focal row (t=0) must have cos=w=h=1.0, got %v", v0)
	testing.expectf(t, abs(v0.alpha - 1.0) < 1e-5 && abs(v0.text_scale - 1.0) < 1e-5,
		"11A: focal row (t=0) must have alpha=text_scale=1.0, got %v", v0)
	testing.expectf(t, abs((v0.rect_min.x + v0.rect_max.x) * 0.5 - 300.0) < 1e-4,
		"11A: focal pill must be centered horizontally at panel center 300.0")
	testing.expectf(t, abs((v0.rect_min.y + v0.rect_max.y) * 0.5 - fy) < 1e-4,
		"11A: focal packed center must equal focus_y=%.1f", fy)

	// Verify uniform horizontal width (`w_scale == 1.0`, zero length-wise shrinking!), c height, c^1.5 alpha, c text_scale & mirror symmetry across +/- offsets
	for frac in ([?]f32{0.25, 0.5, 0.75, 1.0}) {
		dy := frac * R
		vp := widgets.focus_list_calc_drum_row(pmin, pmax, fy + dy, fy, bh, cfg, pack_y = true)
		vn := widgets.focus_list_calc_drum_row(pmin, pmax, fy - dy, fy, bh, cfg, pack_y = true)
		c_exp  := math.cos(frac * 1.25)
		w_exp  := f32(1.0)
		h_exp  := math.lerp(cfg.min_h_scale, f32(1.0), c_exp)
		a_exp  := math.lerp(cfg.min_alpha, f32(1.0), c_exp * math.sqrt(c_exp))
		ts_exp := math.lerp(cfg.min_text_scale, f32(1.0), c_exp)

		testing.expectf(t, abs(vp.w_scale - w_exp) < 1e-4 && abs(vp.h_scale - h_exp) < 1e-4 &&
			abs(vp.alpha - a_exp) < 1e-4 && abs(vp.text_scale - ts_exp) < 1e-4,
			"11A: cylindrical curve mismatch at t=%.2f: got %v", frac, vp)
		testing.expectf(t, abs(vp.w_scale - vn.w_scale) < 1e-5 && abs(vp.h_scale - vn.h_scale) < 1e-5 &&
			abs(vp.alpha - vn.alpha) < 1e-5 && abs(vp.text_scale - vn.text_scale) < 1e-5,
			"11A: cylindrical curve must be perfectly symmetric at +/-%.2f", frac)
		// Width stays full uniform (`1.0`) while height, text_scale, and alpha smoothly taper!
		testing.expectf(t, abs(vp.w_scale - 1.0) < 1e-5 && vp.h_scale < v0.h_scale && vp.alpha < v0.alpha && vp.text_scale < v0.text_scale,
			"11A: outer pills at t=%.2f must preserve full width while tapering height/alpha/text_scale", frac)
	}

	// 11B. Analytical outward vertical packing: strict monotonicity, tighter spacing, zero pill overlap & C1 horizon continuity!
	stride := f32(30.0) // 26px row + 4px spacing
	prev_bot: f32 = -1e9
	prev_cy:  f32 = -1e9
	for i := -15; i <= 15; i += 1 {
		lin_cy := fy + f32(i) * stride
		v := widgets.focus_list_calc_drum_row(pmin, pmax, lin_cy, fy, 26.0, cfg, pack_y = true)
		cy_p := (v.rect_min.y + v.rect_max.y) * 0.5
		if i > -15 {
			testing.expectf(t, cy_p > prev_cy,
				"11B: packed_y MUST be strictly monotonic (row %d: %.2f <= prev %.2f)", i, cy_p, prev_cy)
			testing.expectf(t, v.rect_min.y >= prev_bot - 0.01,
				"11B: packed pills overlapped! row %d top=%.2f < prev bottom=%.2f", i, v.rect_min.y, prev_bot)
		}
		if i != 0 {
			testing.expectf(t, abs(cy_p - fy) < abs(lin_cy - fy),
				"11B: packed pill %d must pull tighter toward focus (|%.2f| >= |%.2f|)", i, cy_p - fy, lin_cy - fy)
		}
		prev_cy  = cy_p
		prev_bot = v.rect_max.y
	}
	// C1 continuity right across |t| = 1.0 boundary
	y_below := widgets.focus_list_calc_drum_packed_y(fy + R - 0.1, fy, 400.0, 26.0, cfg)
	y_at    := widgets.focus_list_calc_drum_packed_y(fy + R,       fy, 400.0, 26.0, cfg)
	y_above := widgets.focus_list_calc_drum_packed_y(fy + R + 0.1, fy, 400.0, 26.0, cfg)
	testing.expectf(t, abs((y_above - y_at) - (y_at - y_below)) < 0.005,
		"11B: packed_y must be C1 continuous across cylinder horizon |t|=1 (d- = %.5f, d+ = %.5f)",
		y_at - y_below, y_above - y_at)

	// 11C. Damped `focus_list_step_focus_y` (`1 - exp(-22 * dt)`): exact step, 0-spin settle, reduced motion & NaN guard
	y1, act1 := widgets.focus_list_step_focus_y(100.0, 300.0, 1.0 / 60.0, 22.0, 0.25, true)
	exp_y1 := 100.0 + 200.0 * (1.0 - math.exp(f32(-22.0 / 60.0)))
	testing.expectf(t, act1 && abs(y1 - exp_y1) < 1e-3,
		"11C: focus_y frame 1 expected %.4f (active=true), got %.4f (active=%v)", exp_y1, y1, act1)

	cur_y := f32(100.0)
	settled := false
	for _ in 0 ..< 60 {
		ny, a := widgets.focus_list_step_focus_y(cur_y, 300.0, 1.0 / 60.0, 22.0, 0.25, true)
		cur_y = ny
		if !a {
			settled = true
			break
		}
	}
	testing.expectf(t, settled && cur_y == 300.0,
		"11C: focus_y must converge to exact target 300.0 and settle within 60 frames (settled=%v cur=%.4f)", settled, cur_y)

	y_rm, act_rm := widgets.focus_list_step_focus_y(100.0, 300.0, 1.0 / 60.0, 22.0, 0.25, false)
	testing.expect(t, !act_rm && y_rm == 300.0, "11C: reduced motion must snap focus_y immediately with active=false")

	// NaN/Inf torture on `focus_list_step_focus_y` & `focus_list_calc_drum_row`
	for bv in ([?]f32{nan_v, pinf_v, ninf_v, -100.0, 0.0}) {
		ny, _ := widgets.focus_list_step_focus_y(bv, 200.0, 1.0 / 60.0, bv, bv, true)
		testing.expectf(t, !math.is_nan(ny) && !math.is_inf(ny), "11C: bad input %v poisoned focus_y: %v", bv, ny)
		vr := widgets.focus_list_calc_drum_row({bv, bv}, {200.0, 100.0}, bv, bv, bv, cfg, pack_y = true)
		testing.expectf(t,
			!math.is_nan(vr.rect_min.x) && !math.is_nan(vr.rect_min.y) &&
			!math.is_nan(vr.rect_max.x) && !math.is_nan(vr.rect_max.y) &&
			!math.is_nan(vr.alpha) && !math.is_nan(vr.text_scale) &&
			vr.rect_max.x >= vr.rect_min.x && vr.rect_max.y >= vr.rect_min.y &&
			vr.alpha >= 0.0 && vr.alpha <= 1.0,
			"11C: bad input %v poisoned drum visual: %v", bv, vr)
	}

	// 11D. Font-atlas quantization stays tightly bounded across full cylindrical drum sweep [0.78 .. 1.14]
	seen_px := make(map[int]bool, 16, context.temp_allocator)
	for i in 0 ..= 200 {
		frac := f32(i) / 200.0
		v := widgets.focus_list_calc_drum_row(pmin, pmax, fy + frac * R, fy, bh, cfg, pack_y = true)
		seen_px[int(widgets.focus_list_quantize_font_size(14.0, v.text_scale))] = true
	}
	testing.expectf(t, len(seen_px) <= 6,
		"11D: drum text scaling should bake <= 6 crisp integer sizes for base 14px, got %d", len(seen_px))

	// 11E. Headless ImGui live drum sweep: sweeping mouse spins drum (`has_active_anim == true`),
	//      stopping mouse settles cleanly back to 0-spin idle (`has_active_anim == false`)!
	prev_anim := widgets.animated_search_focus
	widgets.animated_search_focus = true
	defer widgets.animated_search_focus = prev_anim

	h := _p6_imgui_begin(1280.0, 720.0)
	defer _p6_imgui_end(&h)
	io := im.GetIO()
	io.DeltaTime = 1.0 / 60.0

	draw_drum_40 :: proc(sel_idx: int, nav_moved: bool) {
		im.NewFrame()
		im.SetNextWindowPos({40.0, 40.0}, .Always)
		im.SetNextWindowSize({440.0, 360.0}, .Always)
		if im.Begin("##p6_drum_sweep") {
			widgets.focus_list_begin()
			for i in 0 ..< 40 {
				_ = widgets.focus_list_row(widgets.Focus_List_Row_Opts{
					id          = fmt.ctprintf("##dr_%d", i),
					label       = fmt.tprintf("Drum Item %d", i),
					badge_text  = "NODE",
					subtitle    = "[engine]",
					selected    = (i == sel_idx),
					scroll_into = nav_moved && (i == sel_idx),
					row_height  = 26.0,
				})
			}
			widgets.focus_list_end()
		}
		im.End()
		im.Render()
	}

	// Open & hover near top, then sweep mouse down to bottom of drum
	im.IO_AddMousePosEvent(io, 180.0, 80.0)
	draw_drum_40(0, false)
	draw_drum_40(0, false)
	im.IO_AddMousePosEvent(io, 180.0, 340.0)
	draw_drum_40(0, false)
	testing.expect(t, widgets.focus_list_has_active_anim(),
		"11E: sweeping mouse across drum MUST activate smooth focus_y spin animation")

	// Hold stationary -> MUST settle cleanly to 0-spin idle within 60 frames!
	for _ in 0 ..< 60 {
		draw_drum_40(0, false)
	}
	testing.expect(t, !widgets.focus_list_has_active_anim(),
		"11E: drum MUST settle back to 0-spin idle (focus_list_has_active_anim == false) once mouse stops")

	// Keyboard Up/Down jump (`scroll_into = true`) spins drum cleanly & settles back to 0-spin idle!
	draw_drum_40(6, true)
	testing.expect(t, widgets.focus_list_has_active_anim(),
		"11E: keyboard step with scroll_into must smoothly spin drum to new selection")
	for _ in 0 ..< 60 {
		draw_drum_40(6, false)
	}
	testing.expect(t, !widgets.focus_list_has_active_anim(),
		"11E: keyboard-stepped drum MUST settle cleanly back to 0-spin idle")
}
