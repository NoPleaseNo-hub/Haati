package visual_script

// Visual Script Studio: RAM compile, disk save, bake-to-.odin & full-script mode handoff.

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:engine"

has_unbaked_changes :: proc() -> bool {
	return _vs.initialized && (_vs.dirty_unbaked || _vs.ram_zone1_override != "")
}

// Bakes and hot-swaps the active Blueprint graph if initialized and either dirty or focused.
// Returns true if this call took ownership of triggering the hot-swap build.
trigger_bake_and_hot_swap :: proc() -> bool {
	if !_vs.initialized do return false
	if _vs.view_mode == .Full_Odin_Script {
		_sync_open_bodin_ast_to_graph_on_return()
	}
	if _vs.dirty_unbaked || _vs.ram_zone1_override != "" || _vs.window_focused {
		_ = compile_in_ram_only()
		return true
	}
	return false
}

// Fast allocation-free structural hash of code-affecting Blueprint graph state
// (ignores pure canvas `(x, y)` drags so moving nodes never churns the open `.odin` buffer!).
@(private)
_compute_visual_graph_code_hash :: proc(g: ^engine.Visual_Graph) -> u64 {
	if g == nil do return 0
	h: u64 = 14695981039346656037
	mix_u64 :: #force_inline proc(acc: ^u64, v: u64) {
		acc^ = (acc^ ~ v) * 1099511628211
	}
	mix_str :: #force_inline proc(acc: ^u64, s: string) {
		mix_u64(acc, u64(len(s)))
		if len(s) > 0 {
			mix_u64(acc, hash.fnv64a(transmute([]u8)s))
		}
	}
	mix_str(&h, g.name)
	mix_str(&h, g.primary_state_name)
	mix_u64(&h, u64(g.domain))
	mix_u64(&h, u64(len(g.using_spaces)))
	for us in g.using_spaces {
		mix_str(&h, us)
	}
	mix_u64(&h, u64(len(g.delegates)))
	for dl in g.delegates {
		mix_str(&h, dl)
	}
	mix_u64(&h, u64(len(g.nodes)))
	mix_u64(&h, u64(len(g.wires)))
	mix_u64(&h, u64(len(g.variables)))
	mix_u64(&h, u64(len(g.structs)))
	mix_u64(&h, u64(len(g.enums)))
	mix_u64(&h, u64(len(g.bit_fields)))
	for v in g.variables {
		mix_str(&h, v.name)
		mix_u64(&h, u64(v.pin_type))
		mix_u64(&h, u64(engine.vg_resolve_container_kind(v)))
		mix_u64(&h, u64(v.array_count))
		mix_str(&h, v.custom_type_name)
		mix_str(&h, v.default_str)
		mix_u64(&h, u64(transmute(u32)v.default_f32))
		mix_u64(&h, transmute(u64)v.default_f64)
		mix_u64(&h, u64(v.default_int))
		mix_u64(&h, transmute(u64)v.default_i64)
		mix_u64(&h, v.default_u64)
		mix_u64(&h, v.default_bool ? 1 : 0)
		mix_u64(&h, v.instance_editable ? 1 : 0)
		mix_u64(&h, v.is_using ? 1 : 0)
		mix_u64(&h, u64(len(v.default_f32_list)))
		for fv in v.default_f32_list do mix_u64(&h, u64(transmute(u32)fv))
		mix_u64(&h, u64(transmute(u32)v.default_vec2.x))
		mix_u64(&h, u64(transmute(u32)v.default_vec2.y))
		mix_u64(&h, u64(transmute(u32)v.default_vec3.x))
		mix_u64(&h, u64(transmute(u32)v.default_vec3.y))
		mix_u64(&h, u64(transmute(u32)v.default_vec3.z))
		mix_u64(&h, u64(transmute(u32)v.default_vec4.x))
		mix_u64(&h, u64(transmute(u32)v.default_vec4.y))
		mix_u64(&h, u64(transmute(u32)v.default_vec4.z))
		mix_u64(&h, u64(transmute(u32)v.default_vec4.w))
	}
	for s in g.structs {
		mix_str(&h, s.name)
		mix_str(&h, s.using_parent_name)
		mix_str(&h, s.using_field_name)
		mix_u64(&h, u64(len(s.fields)))
		for f in s.fields {
			mix_str(&h, f.name)
			mix_u64(&h, u64(f.pin_type))
			mix_u64(&h, u64(f.container_kind))
			mix_u64(&h, u64(f.fixed_len))
			mix_str(&h, f.custom_type)
			mix_u64(&h, u64(transmute(u32)f.default_f32))
			mix_u64(&h, transmute(u64)f.default_f64)
			mix_u64(&h, u64(f.default_int))
			mix_u64(&h, f.default_u64)
			mix_u64(&h, f.default_bool ? 1 : 0)
			mix_u64(&h, u64(transmute(u32)f.default_vec2.x))
			mix_u64(&h, u64(transmute(u32)f.default_vec2.y))
			mix_u64(&h, u64(transmute(u32)f.default_vec3.x))
			mix_u64(&h, u64(transmute(u32)f.default_vec3.y))
			mix_u64(&h, u64(transmute(u32)f.default_vec3.z))
			mix_u64(&h, u64(transmute(u32)f.default_vec4.x))
			mix_u64(&h, u64(transmute(u32)f.default_vec4.y))
			mix_u64(&h, u64(transmute(u32)f.default_vec4.z))
			mix_u64(&h, u64(transmute(u32)f.default_vec4.w))
			mix_u64(&h, f.is_hidden ? 1 : 0)
			mix_u64(&h, f.is_odin_string ? 1 : 0)
		}
	}
	for e in g.enums {
		mix_str(&h, e.name)
		mix_str(&h, e.backing_type)
		mix_u64(&h, e.has_bitset ? 1 : 0)
		mix_str(&h, e.bitset_name)
		mix_str(&h, e.bitset_backing_type)
		mix_u64(&h, u64(len(e.variants)))
		for vname in e.variants {
			mix_str(&h, vname)
		}
		mix_u64(&h, u64(len(e.variant_values)))
		for vv in e.variant_values {
			mix_str(&h, vv)
		}
	}
	for bf in g.bit_fields {
		mix_str(&h, bf.name)
		mix_str(&h, bf.backing_type)
		mix_u64(&h, u64(len(bf.fields)))
		for m in bf.fields {
			mix_str(&h, m.name)
			mix_str(&h, m.type_name)
			mix_u64(&h, u64(m.bit_width))
		}
	}
	for n in g.nodes {
		mix_u64(&h, u64(n.uid))
		mix_u64(&h, u64(n.kind))
		mix_u64(&h, n.enabled ? 1 : 0)
		mix_str(&h, n.owner_proc)
		mix_str(&h, n.title)
		mix_str(&h, n.var_name)
		mix_u64(&h, n.var_as_ref ? 1 : 0)
		mix_u64(&h, n.per_object_ts ? 1 : 0)
		mix_str(&h, n.hot_proc_target)
		mix_str(&h, n.call_import_path)
		mix_str(&h, n.call_import_alias)
		mix_str(&h, n.odin_body)
		mix_str(&h, n.math_expr)
		mix_str(&h, n.action_name)
		mix_str(&h, n.delegate_name)
		mix_str(&h, n.target_var_or_type)
		mix_u64(&h, u64(n.trigger_edge))
		mix_u64(&h, u64(n.input_priority))
		mix_u64(&h, n.consume_input ? 1 : 0)
		mix_u64(&h, n.is_look_vector ? 1 : 0)
		mix_u64(&h, u64(n.debug_key_code))
		mix_u64(&h, u64(n.for_mode))
		mix_u64(&h, n.loop_reverse ? 1 : 0)
		mix_u64(&h, n.is_pure ? 1 : 0)
		mix_u64(&h, n.proc_use_odin_body ? 1 : 0)
		mix_u64(&h, u64(n.sub_op))
		mix_u64(&h, u64(n.math_op))
		mix_u64(&h, u64(len(n.inputs)))
		for inp in n.inputs {
			mix_str(&h, inp.name)
			mix_u64(&h, u64(inp.pin_type))
			mix_u64(&h, u64(inp.pass_mode))
			mix_u64(&h, u64(inp.container_kind))
			mix_u64(&h, inp.is_array ? 1 : 0)
			mix_u64(&h, inp.split_expanded ? 1 : 0)
			mix_str(&h, inp.split_parent_name)
			mix_str(&h, inp.custom_type_name)
			mix_str(&h, inp.bound_expr)
			mix_str(&h, inp.default_str)
			mix_u64(&h, u64(transmute(u32)inp.default_f32))
			mix_u64(&h, transmute(u64)inp.default_f64)
			mix_u64(&h, u64(inp.default_int))
			mix_u64(&h, transmute(u64)inp.default_i64)
			mix_u64(&h, inp.default_u64)
			mix_u64(&h, inp.default_bool ? 1 : 0)
			mix_u64(&h, u64(transmute(u32)inp.default_vec2.x))
			mix_u64(&h, u64(transmute(u32)inp.default_vec2.y))
			mix_u64(&h, u64(transmute(u32)inp.default_vec3.x))
			mix_u64(&h, u64(transmute(u32)inp.default_vec3.y))
			mix_u64(&h, u64(transmute(u32)inp.default_vec3.z))
			mix_u64(&h, u64(transmute(u32)inp.default_vec4.x))
			mix_u64(&h, u64(transmute(u32)inp.default_vec4.y))
			mix_u64(&h, u64(transmute(u32)inp.default_vec4.z))
			mix_u64(&h, u64(transmute(u32)inp.default_vec4.w))
		}
		mix_u64(&h, u64(len(n.outputs)))
		for outp in n.outputs {
			mix_str(&h, outp.name)
			mix_u64(&h, u64(outp.pin_type))
			mix_u64(&h, u64(outp.pass_mode))
			mix_u64(&h, u64(outp.container_kind))
			mix_u64(&h, outp.is_array ? 1 : 0)
			mix_u64(&h, outp.split_expanded ? 1 : 0)
			mix_str(&h, outp.split_parent_name)
			mix_str(&h, outp.custom_type_name)
		}
	}
	for wr in g.wires {
		mix_u64(&h, u64(wr.from_uid))
		mix_u64(&h, u64(wr.from_pin))
		mix_u64(&h, u64(wr.to_uid))
		mix_u64(&h, u64(wr.to_pin))
	}
	return h
}

// Canonical tab/CRLF-normalized FNV-1a64 hash for comparing Odin source generated by Graph->Code
// against the open Code Studio buffer (which expands `\t` -> 4 spaces).
vg_hash_normalized_odin_src :: proc(src: string) -> u64 {
	norm, _ := cs.normalize_tabs_preserving_cursor(src, 0, context.temp_allocator)
	return hash.fnv64a(transmute([]u8)norm)
}

// Live-syncs Blueprint Graph edits directly into the open sibling `Clean .odin` RAM tab
// (without touching disk!) so wiring nodes on the canvas immediately updates `Odin Code` below.
// When `force_replace == false` and the open `.odin` buffer currently has a user syntax error
// (e.g. half-typed line), returns `false` non-destructively so user typing is never clobbered.
sync_graph_to_open_clean_odin_tab :: proc(
	g:              ^engine.Visual_Graph,
	graph_rel_path: string,
	force_replace:  bool = false,
	allocator       := context.temp_allocator,
) -> (
	synced:    bool,
	generated: string,
) {
	if g == nil || graph_rel_path == "" do return false, ""
	abs_bp := _vs_resolve_graph_path(graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_bp, context.temp_allocator)
	if sib_odin == "" do return false, ""

	open_ram, is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator)
	if !is_open do return false, ""
	if strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) do return false, ""

	has_tab_syn_err := false
	if !force_replace && strings.trim_space(open_ram) != "" {
		syn_d, _ := cs.check_odin_syntax_in_ram(open_ram, false, context.temp_allocator)
		for sd in syn_d {
			if !sd.is_warning {
				has_tab_syn_err = true
				break
			}
		}
	}
	if has_tab_syn_err && !force_replace {
		return false, ""
	}

	dir_pkg, _ := engine.expected_odin_package_for_dir(filepath.dir(sib_odin), sib_odin, context.temp_allocator)
	existing_base := force_replace ? "" : open_ram
	gen := transpile_graph_to_clean_v2_odin(g, existing_base, allocator, dir_pkg)
	if gen == "" {
		return false, gen
	}
	gen_hash := vg_hash_normalized_odin_src(gen)
	if gen == open_ram || gen_hash == vg_hash_normalized_odin_src(open_ram) {
		_vs.last_g2c_written_hash  = gen_hash
		_vs.last_seen_sib_tab_hash = gen_hash
		return false, gen
	}
	cs.upsert_open_tab_ram_text(sib_odin, gen, mark_dirty = true)
	_vs.async_sync_dirty_rev   = cs.dirty_tabs_revision()
	_vs.last_g2c_written_hash  = gen_hash
	_vs.last_seen_sib_tab_hash = gen_hash
	if _vs.lift_diag_summary != "" {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		delete(_vs.lift_diag_summary)
		_vs.lift_diag_summary = ""
		context.allocator = pa
	}
	return true, gen
}

// Lifts fresh RAM edits from the open sibling `<name>.odin` tab back into `_vs.graph`
// (preserving existing node `(x, y)` positions & comments!) so `Clean .odin` <-> Graph stays 2-way live-synced.
@(private)
_sync_clean_odin_tab_into_graph_if_dirty :: proc(allocator := context.temp_allocator) -> (
	custom_odin_src:  string,
	lifted_from_tab:  bool,
	tab_syntax_err:   string,
	has_open_tab_src: bool,
) {
	open_txt := ""
	is_open  := false
	disk_txt := ""
	if _vs.graph_rel_path != "" {
		abs_base := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
		sib_odin := engine.vg_bodin_sibling_odin_path(abs_base, context.temp_allocator)
		open_txt, is_open = cs.get_open_tab_text(sib_odin, context.temp_allocator)
		if os.exists(sib_odin) {
			if raw, err := os.read_entire_file(sib_odin, context.temp_allocator); err == nil {
				disk_txt = string(raw)
			}
		}
	}
	if (!is_open || strings.trim_space(open_txt) == "") && _vs.clean_preview_user_dirty && strings.trim_space(_vs.clean_preview_sp.last_src) != "" {
		open_txt = _vs.clean_preview_sp.last_src
		is_open  = true
		disk_txt = ""
	}
	if !is_open || strings.trim_space(open_txt) == "" do return "", false, "", false
	if strings.contains(open_txt, engine.BODIN_GENERATED_BEGIN) do return "", false, "", false

	open_norm_hash := vg_hash_normalized_odin_src(open_txt)
	if disk_txt != "" && open_norm_hash == vg_hash_normalized_odin_src(disk_txt) {
		// Open `.odin` tab has zero user edits relative to disk (accounting for `\t` -> 4-space / CRLF normalization).
		// Preserve loaded `.bodin` visual nodes (`Make_Vec4`, `Get_Variable`, etc.) rather than re-lifting!
		return "", false, "", false
	}
	// Non-Destructive Compile Lock: ONLY push Graph -> `.odin` when the visual graph itself has
	// pending unbaked edits (`_vs.dirty_unbaked`) AND the user hasn't modified the open `.odin` tab
	// since our last Graph->Code sync (including edits made while docked in Code Studio).
	tab_edited_externally := (cs.dirty_tabs_revision() != _vs.async_sync_dirty_rev) &&
		(_vs.last_g2c_written_hash == 0 || open_norm_hash != _vs.last_g2c_written_hash)
	if _vs.last_edit_origin == .Visual_Graph && _vs.dirty_unbaked && !cs.code_studio_is_actively_editing() && !tab_edited_externally {
		_, _ = sync_graph_to_open_clean_odin_tab(&_vs.graph, _vs.graph_rel_path, force_replace = false)
		return "", false, "", false
	}
	// If the open `.odin` RAM text is byte-equivalent to what our Graph->Code live sync just wrote,
	// DO NOT re-lift it back over `_vs.graph` on Compile/Save — otherwise pure visual nodes like
	// `Make Vec4` / `Get Variable` / `Call_Proc` wired on the canvas would collapse!
	if _vs.last_g2c_written_hash != 0 && open_norm_hash == _vs.last_g2c_written_hash {
		return "", false, "", false
	}

	// Snapshot current layout (positions + comments + camera) before lifting fresh Odin edits
	saved_b3 := engine.vg_serialize_bodin_v3(&_vs.graph, {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style), context.temp_allocator)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	g_name := _vs.graph.name != "" ? strings.clone(_vs.graph.name, context.temp_allocator) : "blueprint"
	// Lift into a temporary graph first so syntax errors NEVER clobber the valid `_vs.graph`
	// (true Syntax-Error Hold).
	tmp_g: engine.Visual_Graph
	diags, ok := engine.vg_lift_odin_source_to_graph(&tmp_g, open_txt, g_name, context.temp_allocator)
	if _vs.lift_diag_summary != "" {
		delete(_vs.lift_diag_summary)
		_vs.lift_diag_summary = ""
	}
	err_msg := ""
	if len(diags) > 0 {
		_vs.lift_diag_summary = strings.clone(fmt.tprintf("%d Odin syntax hint(s) — first at Ln %d: %s", len(diags), diags[0].line, diags[0].message))
		err_msg = fmt.aprintf("Odin syntax Ln %d: %s", diags[0].line, diags[0].message, allocator = allocator)
	} else {
		// Also run fast Stage-A linter (`check_odin_syntax_in_ram`) so valid-grammar typos like `retrun`,
		// `float`, `if a {} esle {}`, `while`, etc. block F7/Ctrl+S cleanly just like Code Studio!
		syn_diags, _ := cs.check_odin_syntax_in_ram(open_txt, false, context.temp_allocator)
		for sd in syn_diags {
			if sd.is_warning do continue
			_vs.lift_diag_summary = strings.clone(fmt.tprintf("Odin Ln %d: %s", sd.line, sd.message))
			err_msg = fmt.aprintf("Odin Ln %d: %s", sd.line, sd.message, allocator = allocator)
			break
		}
	}
	if !ok && err_msg == "" {
		_vs.lift_diag_summary = strings.clone("Odin syntax error prevented lifting into graph")
		err_msg = strings.clone("Odin syntax error prevented lifting into graph", allocator)
	}

	raw_copy := strings.clone(open_txt, allocator)
	if ok && err_msg == "" {
		_, _, _, _ = engine.vg_apply_bodin_v2_layout_overlay(&tmp_g, string(saved_b3))
		_vs_cancel_wire_and_pin_drop()
		engine.vg_destroy_graph(&_vs.graph)
		_vs.graph = tmp_g
		return raw_copy, true, "", true
	}
	engine.vg_destroy_graph(&tmp_g)
	return raw_copy, false, err_msg, true
}

// Compiles & hot-swaps the current graph in RAM ONLY (never overwrites user `.odin`/`.bodin` on disk).
// Safe for rapid testing (`F7`): if compile fails, disk remains 100% untouched.
compile_in_ram_only :: proc() -> bool {
	if !_vs.initialized do return false
	bodin_async_sync_cancel()
	_, lifted_tab, tab_syn_err, _ := _sync_clean_odin_tab_into_graph_if_dirty(context.temp_allocator)
	err_msg, valid := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc
	if _vs.compile_block_err != "" {
		delete(_vs.compile_block_err)
		_vs.compile_block_err = ""
	}
	if tab_syn_err != "" {
		_vs.compile_block_err = strings.clone(fmt.tprintf("Compile blocked (%s) — fix syntax before running.", tab_syn_err))
		_vs.last_compile_ok   = false
		return false
	}
	if !valid {
		_vs.compile_block_err = strings.clone(err_msg)
		_vs.last_compile_ok   = false
		return false
	}

	if lifted_tab {
		_vs.dirty_unbaked = true
	}

	// Fast Register Bytecode VM compile in RAM (< 0.1 ms, zero DLL, zero disk writes!)
	vm_prog, _ := engine.vg_vm_ensure_compiled(&_vs.graph)
	if vm_prog == nil || !vm_prog.verified {
		_vs.compile_block_err = strings.clone("Compile blocked: VM bytecode verification failed — check node pins and wiring.")
		_vs.last_compile_ok   = false
		return false
	}
	_vs.last_compile_ok = true
	_sync_ide_blueprint_context()
	_rearm_matching_runners_for_live_graph()
	if vm_prog != nil && !engine.vg_vm_program_needs_native_build(vm_prog) && _vs.ram_zone1_override == "" {
		fmt.printfln("[Blueprint VM RAM] Compiled '%s' (%d ops) in %.3f ms (RAM-only swap, disk untouched)", _vs.graph.name, len(vm_prog.code), vm_prog.compile_ms)
		return true
	}

	// Graph contains custom inline Odin / native project library calls that cannot run in the RAM VM:
	// Surface an explicit visible warning in Blueprint Studio instead of silently looking green!
	if _vs.lift_diag_summary != "" {
		delete(_vs.lift_diag_summary)
	}
	_vs.lift_diag_summary = strings.clone("Warning: Contains native Odin calls not executed by RAM VM — use Native Rebuild (Relaunch) or hot.* calls for live execution.")
	fmt.printfln("[Blueprint Native] '%s' validated in RAM — contains native Odin calls (Compile & Save + Native Rebuild to link natively, zero DLLs)", _vs.graph.name)
	return true
}

// Explicitly compiles, verifies syntax/sanity, and saves the clean 2-file `.bodin` V2 pair
// (`<name>.odin` + `<name>.bodin`). Refuses to write broken code to disk unless `force_save == true`.
compile_and_save_v2 :: proc(force_save := false) -> bool {
	if !_vs.initialized do return false
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	if _vs.compile_block_err != "" {
		delete(_vs.compile_block_err)
		_vs.compile_block_err = ""
	}

	custom_odin_tab, lifted_tab, tab_syn_err, has_open_tab_src := _sync_clean_odin_tab_into_graph_if_dirty(context.temp_allocator)

	if !force_save {
		if tab_syn_err != "" {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (%s) — fix or use 'Save Anyway'", tab_syn_err))
			_vs.last_compile_ok   = false
			return false
		}
		err_msg, valid := vg_validate_graph_for_compile(&_vs.graph, context.temp_allocator)
		if !valid {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (compile failed): %s — use 'Save Anyway' to override", err_msg))
			_vs.last_compile_ok   = false
			return false
		}
		// Verify clean V2 `.odin` (either edited tab or generated) parses with 0 syntax errors before touching disk!
		check_abs := _vs.graph_rel_path != "" ? _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator) : _vs_resolve_graph_path("assets/scripts/new_blueprint.bodin", context.temp_allocator)
		check_pkg, _ := engine.expected_odin_package_for_dir(filepath.dir(check_abs), engine.vg_bodin_sibling_odin_path(check_abs, context.temp_allocator), context.temp_allocator)
		check_odin := lifted_tab ? custom_odin_tab : transpile_graph_to_clean_v2_odin(&_vs.graph, "", context.temp_allocator, check_pkg)
		tmp_g: engine.Visual_Graph
		defer engine.vg_destroy_graph(&tmp_g)
		diags, _ := engine.vg_lift_odin_source_to_graph(&tmp_g, check_odin, _vs.graph.name, context.temp_allocator)
		if len(diags) > 0 {
			_vs.compile_block_err = strings.clone(fmt.tprintf("Save blocked (Odin syntax Ln %d: %s) — fix or use 'Save Anyway'", diags[0].line, diags[0].message))
			_vs.last_compile_ok   = false
			return false
		}
	}

	if _vs.graph_rel_path == "" {
		if _vs.graph.name == "" do _vs.graph.name = strings.clone("new_blueprint")
		clean := sanitize_odin_ident(_vs.graph.name, context.temp_allocator)
		_vs.graph_rel_path = strings.clone(fmt.tprintf("assets/scripts/%s.bodin", clean != "" ? clean : "new_blueprint"))
	}

	bodin_async_sync_cancel()
	// Project & protected-script save jail: block overwriting engine/plugin scripts in both
	// external-project and engine-repo modes.
	dst_abs_jail := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	if !engine.path_is_writable_in_active_project(dst_abs_jail) {
		_vs.compile_block_err = strings.clone("Save blocked: Blueprint path is outside the active project folder (use Save As / New Script inside your project)")
		_vs.last_compile_ok   = false
		return false
	}
	if cs.is_protected_readonly_script_path(dst_abs_jail) {
		_vs.compile_block_err = strings.clone("Save blocked: protected engine/plugin script is read-only")
		_vs.last_compile_ok   = false
		return false
	}

	// Pure `.odin` mode saves ONLY the `.odin` file + async `library/graph_layout/` cache
	if _vs.pure_odin_mode {
		preserve_odin := (has_open_tab_src && custom_odin_tab != "" && (lifted_tab || force_save)) ? custom_odin_tab : ""
		_sync_canvas_to_graph_comments(&_vs.graph)
		_, ok_save := save_pure_odin_only(
			&_vs.graph,
			_vs.graph_rel_path,
			preserve_odin,
			{_vs.canvas.pan.x, _vs.canvas.pan.y},
			_vs.canvas.zoom,
			int(_vs.canvas.wire_style),
		)
		if !ok_save {
			_vs.compile_block_err = strings.clone("Failed to write `.odin` file to disk")
			return false
		}
		_vs.dirty_unbaked            = false
		_vs.clean_preview_user_dirty = false
		_vs.clean_preview_gen_hash   = 0
		_vs.layout_cache_dirty       = false
		_vs.last_compile_ok          = (tab_syn_err == "" && (!has_open_tab_src || lifted_tab))
		cs.clear_embedded_scoped_dirty()
		if _vs.ram_zone1_override != "" {
			delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = ""
		}
		_rescan_blueprint_assets()
		_sync_ide_blueprint_context()
		if !force_save {
			_ = compile_in_ram_only()
		} else {
			_rearm_matching_runners_for_live_graph()
		}
		engine.vg_mark_graph_live_override(_vs.graph_rel_path)
		_vs.dirty_unbaked = false
		return true
	}

	// Preserve open tab WIP Odin verbatim when saving (`force_save` keeps even unliftable broken WIP code!)
	preserve_odin := (has_open_tab_src && custom_odin_tab != "" && (lifted_tab || force_save)) ? custom_odin_tab : ""
	_sync_canvas_to_graph_comments(&_vs.graph)
	_, _, ok_save := save_bodin_v2_clean_pair(
		&_vs.graph,
		_vs.graph_rel_path,
		preserve_odin,
		{_vs.canvas.pan.x, _vs.canvas.pan.y},
		_vs.canvas.zoom,
		int(_vs.canvas.wire_style),
	)
	if !ok_save {
		_vs.compile_block_err = strings.clone("Failed to write `.odin` + `.bodin` V2 files to disk")
		return false
	}

	_vs.dirty_unbaked            = false
	_vs.clean_preview_user_dirty = false
	_vs.clean_preview_gen_hash   = 0
	_vs.last_compile_ok          = (tab_syn_err == "" && (!has_open_tab_src || lifted_tab))
	cs.clear_embedded_scoped_dirty()
	if _vs.ram_zone1_override != "" {
		delete(_vs.ram_zone1_override)
		_vs.ram_zone1_override = ""
	}
	_rescan_blueprint_assets()
	_sync_ide_blueprint_context()

	// Refresh VM and re-arm live scene runners after clean save (prefer updated VM over stale native binary procs!)
	if !force_save {
		_ = compile_in_ram_only()
	} else {
		_rearm_matching_runners_for_live_graph()
	}
	engine.vg_mark_graph_live_override(_vs.graph_rel_path)
	_vs.dirty_unbaked = false
	return true
}

@(private)
_enter_full_odin_script_mode :: proc() {
	// Never flush an unsaved scratch graph to disk just by pressing F12 — only call
	// `_ensure_bodin_backed_without_clobbering` when a backing path already exists on disk!
	if _vs.graph_rel_path != "" {
		abs_chk := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
		sib_chk := engine.vg_bodin_sibling_odin_path(abs_chk, context.temp_allocator)
		if os.exists(sib_chk) || os.exists(abs_chk) {
			_ = _ensure_bodin_backed_without_clobbering()
		}
	}
	// Push unsaved visual graph edits into the sibling `.odin` RAM tab BEFORE entering F12
	// so opening & returning from F12 never overwrites unsaved graph edits with stale disk text.
	if _vs.dirty_unbaked && _vs.graph_rel_path != "" {
		_, _ = sync_graph_to_open_clean_odin_tab(&_vs.graph, _vs.graph_rel_path, force_replace = false)
	}
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	_vs.f12_entry_tab_hash = 0
	if sib_odin != "" {
		if open_ram, sib_is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator); sib_is_open {
			_vs.f12_entry_tab_hash = vg_hash_normalized_odin_src(open_ram)
		} else if raw_o, rerr := os.read_entire_file(sib_odin, context.temp_allocator); rerr == nil {
			_vs.f12_entry_tab_hash = vg_hash_normalized_odin_src(string(raw_o))
		}
	}
	_vs.view_mode = .Full_Odin_Script
}

@(private)
_sync_open_bodin_ast_to_graph_on_return :: proc() {
	abs_p := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
	sib_odin := engine.vg_bodin_sibling_odin_path(abs_p, context.temp_allocator)
	open_ram, sib_is_open := cs.get_open_tab_text(sib_odin, context.temp_allocator)
	if sib_odin != "" && (sib_is_open || os.exists(sib_odin)) {
		if sib_is_open && !strings.contains(open_ram, engine.BODIN_GENERATED_BEGIN) {
			cur_h := vg_hash_normalized_odin_src(open_ram)
			// Only re-lift if the user actually modified the text while in F12 mode.
			if _vs.f12_entry_tab_hash == 0 || cur_h != _vs.f12_entry_tab_hash {
				g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
				_vs.last_edit_origin = .Text_Tab
				bodin_async_sync_notify_edit(sib_odin, g_name, open_ram, &_vs.graph, immediate = true)
				_vs.async_sync_dirty_rev   = cs.dirty_tabs_revision()
				_vs.last_seen_sib_tab_hash = cur_h
			}
		} else if raw_o, rerr := os.read_entire_file(sib_odin, context.temp_allocator); rerr == nil && !strings.contains(string(raw_o), engine.BODIN_GENERATED_BEGIN) {
			cur_h := vg_hash_normalized_odin_src(string(raw_o))
			if _vs.f12_entry_tab_hash == 0 || cur_h != _vs.f12_entry_tab_hash {
				g_name := _vs.graph.name != "" ? _vs.graph.name : "blueprint"
				_vs.last_edit_origin = .Text_Tab
				bodin_async_sync_notify_edit(sib_odin, g_name, string(raw_o), &_vs.graph, immediate = true)
			}
		}
		_vs.f12_entry_tab_hash = 0
		_sync_ide_blueprint_context()
		return
	}

	src := ""
	if open_s, is_open := cs.get_open_tab_text(abs_p, context.temp_allocator); is_open {
		src = open_s
	} else if raw, err := os.read_entire_file(abs_p, context.temp_allocator); err == nil {
		if engine.vg_is_bodin_sidecar_bytes(raw) do return
		src = string(raw)
	}
	if src != "" {
		if sync_bodin_source_into_graph(&_vs.graph, src) {
			_vs.dirty_unbaked = true
		}
		if z1, has_z1 := engine.vg_extract_bodin_user_zone(src, context.temp_allocator); has_z1 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			if _vs.ram_zone1_override != "" do delete(_vs.ram_zone1_override)
			_vs.ram_zone1_override = strings.clone(z1)
			context.allocator = prev_alloc
		}
		_sync_ide_blueprint_context()
	}
}
