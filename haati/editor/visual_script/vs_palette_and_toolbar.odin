package visual_script

// Visual Script Studio: top toolbar, unified omnibar, namespace palette & new-blueprint modal.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import cs "haati:editor/code_studio"
import "haati:editor/icons"
import nc "haati:editor/node_canvas"
import thm "haati:editor/theme"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import "haati:engine"
import im "haati:external/odin-imgui"

// =============================================================================
// Unified Single Top Toolbar + RAM Sandbox Status Pill + Navigate / Usages
// =============================================================================

@(private = "file")
_count_proc_usages_in_graph_and_code :: proc(proc_name: string) -> int {
	if proc_name == "" do return 0
	total := 0
	for gn in _vs.graph.nodes {
		if (gn.kind == .Call_Hot_Proc || gn.kind == .Call_Blueprint_Proc || gn.kind == .Bind_Input_Action || gn.kind == .Bind_Debug_Key || gn.kind == .Delegate_Bind || gn.kind == .EQS_Run_Query) && gn.hot_proc_target == proc_name {
			total += 1
		}
	}
	z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
	if strings.contains(z1, proc_name) {
		total += len(cs.find_odin_proc_call_sites(z1, "zone1.odin", proc_name, context.temp_allocator))
	}
	return total
}

@(private)
_Palette_Item :: struct {
	ns:           VG_Namespace,
	label:        string,
	kind:         engine.VG_Node_Kind,
	arg:          string,
	is_hot:       bool,
	hot_file:     string,
	hot_name:     string,
	doc_override: string,
	compat_pin:   int,
}

@(private)
_collect_palette_items :: proc(allocator := context.temp_allocator) -> [dynamic]_Palette_Item {
	items := make([dynamic]_Palette_Item, 0, len(_PALETTE_CATALOG) + 48, allocator)
	// Put graph-local Custom Events FIRST so typing `On_jumpPressed` ranks `Call On_jumpPressed()` at #1!
	for cn in _vs.graph.nodes {
		if cn.kind == .Custom_Proc_Entry && cn.inline_parent_uid == 0 && cn.hot_proc_target != "" {
			append(&items, _Palette_Item{
				ns         = .Flow,
				label      = fmt.tprintf("%s Call %s()", icons.ICON_MD_DIAMOND, cn.hot_proc_target),
				kind       = .Call_Blueprint_Proc,
				arg        = cn.hot_proc_target,
				compat_pin = -1,
			})
		}
	}
	for spec in _PALETTE_CATALOG {
		hint := spec.arg != "" ? spec.arg : spec.label
		append(&items, _Palette_Item{
			ns         = vg_node_namespace(spec.kind, hint),
			label      = spec.label,
			kind       = spec.kind,
			arg        = spec.arg,
			compat_pin = -1,
		})
	}
	for meta in engine.hot_proc_all_sig_metas() {
		src_f := ""
		if he, hok := cs.resolve_hot_proc_info(meta.proc_name); hok {
			src_f = he.source_file
		}
		append(&items, _Palette_Item{
			ns           = vg_node_namespace(.Call_Hot_Proc, meta.namespace_name != "" ? meta.namespace_name : meta.display_title),
			label        = fmt.tprintf("%s @(bp_node) %s", icons.ICON_MD_BOLT, meta.display_title != "" ? meta.display_title : meta.proc_name),
			kind         = .Call_Hot_Proc,
			arg          = meta.proc_name,
			is_hot       = true,
			hot_file     = src_f,
			hot_name     = meta.source_proc_name != "" ? meta.source_proc_name : meta.proc_name,
			doc_override = meta.doc_comment,
			compat_pin   = -1,
		})
	}
	for hp in engine.hot_proc_entries() {
		if strings.has_prefix(hp.name, "__bpwrap_") do continue
		if _, has_sig := engine.hot_proc_find_sig_meta(hp.name); has_sig do continue
		append(&items, _Palette_Item{
			ns         = vg_node_namespace(.Call_Hot_Proc, hp.name),
			label      = fmt.tprintf("%s Call @(hot_proc) %s", icons.ICON_MD_BOLT, hp.name),
			kind       = .Call_Hot_Proc,
			arg        = hp.name,
			is_hot     = true,
			hot_file   = hp.source_file,
			hot_name   = hp.name,
			compat_pin = -1,
		})
	}
	for s in _vs.graph.structs {
		append(&items, _Palette_Item{ns = .Variable, label = fmt.tprintf("Make %s (POD Struct)", s.name), kind = .Make_Struct, arg = s.name, compat_pin = -1})
		append(&items, _Palette_Item{ns = .Variable, label = fmt.tprintf("Break %s (POD Struct)", s.name), kind = .Break_Struct, arg = s.name, compat_pin = -1})
	}
	for e in _vs.graph.enums {
		append(&items, _Palette_Item{ns = .Flow, label = fmt.tprintf("Switch on %s (enum u8)", e.name), kind = .Switch_Value, arg = e.name, compat_pin = -1})
		append(&items, _Palette_Item{ns = .Math, label = fmt.tprintf("BitSet Op (%s)", e.name), kind = .BitSet_Op, arg = e.name, compat_pin = -1})
	}
	for v in _vs.graph.variables {
		append(&items, _Palette_Item{
			ns         = .Variable,
			label      = fmt.tprintf("Get `%s` (Copy & ^Ref)", v.name),
			kind       = .Get_Variable,
			arg        = v.name,
			compat_pin = -1,
		})
		append(&items, _Palette_Item{
			ns         = .Variable,
			label      = fmt.tprintf("Set `%s`", v.name),
			kind       = .Set_Variable,
			arg        = v.name,
			compat_pin = -1,
		})
		if engine.vg_resolve_container_kind(v) != .Single {
			append(&items, _Palette_Item{
				ns         = .Variable,
				label      = fmt.tprintf("Array Op `%s` (Get / Append / Len)", v.name),
				kind       = .Array_Op,
				arg        = v.name,
				compat_pin = -1,
			})
			append(&items, _Palette_Item{
				ns         = .Flow,
				label      = fmt.tprintf("For Elem in `%s`", v.name),
				kind       = .For_Loop,
				arg        = v.name,
				compat_pin = -1,
			})
		}
	}
	return items
}

@(private)
_draw_palette_item_menu :: proc(item: _Palette_Item, spawn_pos: [2]f32, show_badge: bool, auto_wire_pin_drop := false) -> bool {
	badge, accent := vg_namespace_style(item.ns)
	has_lead_icon := len(item.label) > 0 && item.label[0] >= 0x80
	tip_doc := ""
	if item.doc_override != "" {
		tip_doc = fmt.tprintf("@(bp_node) %s\n\n%s", item.hot_name, item.doc_override)
	} else if !item.is_hot {
		if tip := _kind_builtin_doc(item.kind); tip != "" {
			tip_doc = tip
		}
	}

	row_res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
		id           = fmt.ctprintf("##pal_%d_%s_%s_%v", int(item.kind), item.arg, badge, auto_wire_pin_drop),
		label        = item.label,
		icon         = has_lead_icon ? nil : vg_node_kind_icon(item.kind),
		badge_text   = show_badge ? badge : "",
		badge_color  = accent,
		accent_color = accent,
		compact      = true,
		tooltip_doc  = tip_doc,
	})
	if row_res.hovered {
		_vs_note_picker_preview_palette(item, tip_doc)
	}
	if row_res.hovered && item.is_hot && tip_doc == "" {
		src_f := item.hot_file != "" ? item.hot_file : "haati/hot_scripts/builtin_hot_scripts.odin"
		doc := cs.resolve_hot_proc_doc_cached(src_f, item.hot_name)
		if doc != "" {
			widgets.tooltip_delayed(fmt.ctprintf("@(hot_proc) %s\n\n%s", item.hot_name, doc))
		}
	}
	if row_res.clicked {
		arg := item.arg
		if item.kind == .Custom_Proc_Entry {
			arg = _next_unique_custom_event_name(arg != "" ? arg : "On_Custom_Event", context.temp_allocator)
		}
		adj_pos := spawn_pos
		if auto_wire_pin_drop && !_vs.pin_drop_from_out {
			adj_pos.x = max(spawn_pos.x - 280.0, 20.0)
		}
		uid := _spawn_graph_node(item.kind, adj_pos, arg)
		if auto_wire_pin_drop {
			if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
				if dp_cur, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out); dp_ok {
					compat := engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, dp_cur, sn)
					if compat >= 0 {
						from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
						from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
						to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
						to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
						_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
					}
				}
			}
		}
		if item.kind == .Odin_Function_Node {
			if nn := engine.vg_find_node(&_vs.graph, uid); nn != nil {
				_open_odin_node_in_popup_ide(nn)
			}
		}
		im.CloseCurrentPopup()
		return true
	}
	return false
}

@(private)
_catalog_source_badge_info :: proc(src: engine.Proc_Catalog_Source) -> (label: cstring, col: im.Vec4) {
	p := thm.palette()
	switch src {
	case .Hot_API: return "hot", thm.studio_pin_color(.Delegate)
	case .Stdlib:  return "std", p.accent
	case .Engine:  return "eng", thm.studio_pin_color(.Vec3)
	case .Plugin:  return "plg", thm.studio_pin_color(.Entity)
	case .Project: return "prj", thm.studio_pin_color(.Bool)
	}
	return "odin", p.text_muted
}

@(private)
_draw_proc_catalog_palette_section :: proc(
	spawn_pos:          [2]f32,
	q:                  string,
	pin_filter:         engine.Proc_Catalog_Search_Filter,
	auto_wire_pin_drop: bool,
	id_tag:             string,
	expanded_by_default := false,
) -> (spawned: bool) {
	p := thm.palette()

	// Compact view toggle: By Package (default, shared with Text IDE) | Flat (3-bucket relevance list)
	im.PushStyleColorImVec4(.Button, !_vs.catalog_flat_mode ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
	if im.SmallButton(fmt.ctprintf("%s By Package##pcat_m_pkg_%s", icons.ICON_MD_FOLDER, id_tag)) {
		_vs.catalog_flat_mode = false
	}
	im.PopStyleColor()
	im.SameLine(0, 4)
	im.PushStyleColorImVec4(.Button, _vs.catalog_flat_mode ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
	if im.SmallButton(fmt.ctprintf("%s Flat##pcat_m_flt_%s", icons.ICON_MD_FUNCTIONS, id_tag)) {
		_vs.catalog_flat_mode = true
	}
	im.PopStyleColor()
	widgets.tooltip("Switch between Package-Grouped Tree (Project -> Haati -> Odin) and Flat relevance list")
	im.SameLine(0, 6)
	im.PushStyleColorImVec4(.Button, _vs.show_engine_internals ? thm.with_alpha(p.status_warning, 0.36) : thm.with_alpha(p.text_muted, 0.14))
	if im.SmallButton(fmt.ctprintf("%s Engine Internals##pcat_eng_int_%s", icons.ICON_MD_TUNE, id_tag)) {
		_vs.show_engine_internals = !_vs.show_engine_internals
	}
	im.PopStyleColor()
	widgets.tooltip("Show low-level native engine/plugin APIs (e.g. input_manager.claim_action with compiled proc callbacks & rawptr owner; no hot-reload).\nGameplay scripts & Blueprints should use hot.bind_input — both share the exact same core 16-byte Hot_Input_Table.")

	if !_vs.catalog_flat_mode {
		act := widgets.package_catalog_tree_draw(&_vs.pkg_tree, widgets.Package_Catalog_Tree_Opts{
			id                    = id_tag,
			mode                  = .Blueprint_Popup,
			query                 = q,
			pin_filter            = pin_filter,
			max_hits_per_pkg      = 20,
			show_filter_chips     = true,
			show_new_lib_button   = true,
			expanded_by_default   = expanded_by_default,
			show_engine_internals = _vs.show_engine_internals,
		})
		if act.has_hovered_entry {
			_vs_note_picker_preview_proc(act.hovered_entry)
		}
		switch act.kind {
		case .Select_Proc:
			adj := spawn_pos
			if auto_wire_pin_drop && !_vs.pin_drop_from_out {
				adj.x = max(spawn_pos.x - 280.0, 20.0)
			}
			uid := _spawn_call_proc_node(act.entry, adj)
			if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
				if auto_wire_pin_drop {
					dp_cur, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out)
					compat := act.compat_pin >= 0 ? act.compat_pin : (dp_ok ? engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, dp_cur, sn) : -1)
					if compat >= 0 {
						from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
						from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
						to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
						to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
						_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
					}
				}
				if act.entry.graph_compat == .Text_Inline_Only && sn.kind == .Odin_Function_Node {
					_open_odin_node_in_popup_ide(sn)
				}
			}
			im.CloseCurrentPopup()
			return true
		case .Created_Library:
			if act.created_file_path != "" {
				_ = cs.open_file_in_studio(act.created_file_path)
			}
		case .None, .Insert_Import, .Toggled_Pin:
		}
		return false
	}

	snap := engine.proc_catalog_search_snapshot(context.temp_allocator)

	// Draw compact 3-bucket filter bar: All | Haati | Project | Odin
	HAATI_MASK   :: bit_set[engine.Proc_Catalog_Source; u8]{.Hot_API, .Engine, .Plugin}
	ODIN_MASK    :: bit_set[engine.Proc_Catalog_Source; u8]{.Stdlib}
	PROJECT_MASK :: bit_set[engine.Proc_Catalog_Source; u8]{.Project}

	_Bucket_Chip :: struct {
		lbl:    cstring,
		mask:   bit_set[engine.Proc_Catalog_Source; u8],
		bucket: int, // -1 for All
		accent: im.Vec4,
	}
	chips := [4]_Bucket_Chip{
		{"All",     {},           -1, p.accent},
		{"Haati",   HAATI_MASK,   int(engine.Proc_Catalog_Bucket.Haati),   thm.studio_pin_color(.Delegate)},
		{"Project", PROJECT_MASK, int(engine.Proc_Catalog_Bucket.Project), thm.studio_pin_color(.Bool)},
		{"Odin",    ODIN_MASK,    int(engine.Proc_Catalog_Bucket.Odin),    p.accent},
	}
	for ch, ci in chips {
		if ci > 0 do im.SameLine(0, 4)
		active := _vs.catalog_source_mask == ch.mask
		if active do im.PushStyleColorImVec4(.Button, thm.with_alpha(ch.accent, 0.36))
		else      do im.PushStyleColorImVec4(.Button, thm.with_alpha(p.text_muted, 0.14))
		btn_lbl: cstring
		if ch.bucket >= 0 && snap.bucket_total_matches[ch.bucket] > 0 {
			btn_lbl = fmt.ctprintf("%s (%d)##cat_chip_%s_%d", ch.lbl, snap.bucket_total_matches[ch.bucket], id_tag, ci)
		} else {
			btn_lbl = fmt.ctprintf("%s##cat_chip_%s_%d", ch.lbl, id_tag, ci)
		}
		if im.SmallButton(btn_lbl) {
			if active && ch.mask != {} {
				_vs.catalog_source_mask = {}
			} else {
				_vs.catalog_source_mask = ch.mask
			}
		}
		im.PopStyleColor()
	}
	im.SameLine(0, 6)
	if snap.indexing || snap.searching {
		im.TextDisabledUnformatted(fmt.ctprintf("(%d, indexing...)", snap.total_entries))
	} else {
		im.TextDisabledUnformatted(fmt.ctprintf("(%d)", snap.total_entries))
	}

	// Dispatch parallel 3-bucket async search when query, filter, pin signature, or catalog generation changes
	pin_sig: u64 = 0
	if pin_filter.has_pin_filter {
		pin_sig = u64(pin_filter.pin_type) * 131 + (pin_filter.drag_from_out ? 7 : 3) + (pin_filter.is_array ? 17 : 0)
		for b in pin_filter.custom_type do pin_sig = pin_sig * 31 + u64(b)
	}
	eff_filter := pin_filter
	eff_filter.source_mask = _vs.catalog_source_mask
	last_q := widgets.buf_str(_vs.catalog_last_query[:])
	if !_vs.catalog_init_requested ||
	   q != last_q ||
	   _vs.catalog_source_mask != _vs.catalog_last_mask ||
	   pin_sig != _vs.catalog_last_pin_sig ||
	   snap.catalog_gen != _vs.catalog_last_gen {
		_vs.catalog_init_requested = true
		widgets.buf_set(_vs.catalog_last_query[:], q)
		_vs.catalog_last_mask    = _vs.catalog_source_mask
		_vs.catalog_last_pin_sig = pin_sig
		_vs.catalog_last_gen     = snap.catalog_gen
		_ = engine.proc_catalog_search_request(q, eff_filter, 48)
		snap = engine.proc_catalog_search_snapshot(context.temp_allocator)
	}

	total_bucket_hits := len(snap.bucket_hits[0]) + len(snap.bucket_hits[1]) + len(snap.bucket_hits[2])
	if total_bucket_hits == 0 {
		if snap.searching {
			im.TextDisabledUnformatted("Searching 3 buckets asynchronously...")
		} else if q != "" || pin_filter.has_pin_filter {
			im.TextDisabledUnformatted("No matching procedures in Haati, Project, or Odin.")
		}
		return false
	}

	render_hits :: proc(
		hits: []engine.Proc_Catalog_View_Hit,
		limit: int,
		spawn_pos: [2]f32,
		auto_wire_pin_drop: bool,
		id_tag: string,
		bucket_tag: string,
	) -> bool {
		show_n := min(len(hits), limit)
		widgets.focus_list_begin()
		defer widgets.focus_list_end()
		for hi in 0 ..< show_n {
			h := hits[hi]
			e := h.entry
			if engine.proc_catalog_is_legacy_bp_hidden(e.import_path, e.name, widgets.buf_str(_vs.catalog_last_query[:])) {
				continue
			}
			if !_vs.show_engine_internals && engine.proc_catalog_is_engine_internal_bp(e) {
				continue
			}
			badge, scol := _catalog_source_badge_info(e.source)
			disp := e.import_alias != "" ? fmt.tprintf("%s.%s", e.import_alias, e.name) : e.name
			tag  := e.is_pure ? " (pure)" : ""
			api_note := engine.proc_catalog_input_api_tooltip_note(e)
			tip := e.doc != "" \
				? fmt.tprintf("%s\n[%s:%d]%s\n\n%s", e.sig, e.rel_file, e.line, api_note, e.doc) \
				: fmt.tprintf("%s\n[%s:%d]%s", e.sig, e.rel_file, e.line, api_note)
			row_res := widgets.focus_list_row(widgets.Focus_List_Row_Opts{
				id           = fmt.ctprintf("##pcat_%s_%s_%d_%s", id_tag, bucket_tag, hi, e.name),
				label        = fmt.tprintf("%s%s", disp, tag),
				icon         = icons.ICON_MD_FUNCTIONS,
				badge_text   = string(badge),
				badge_color  = scol,
				accent_color = scol,
				compact      = true,
				tooltip_doc  = tip,
			})
			if row_res.hovered {
				_vs_note_picker_preview_proc(e)
			}
			if row_res.clicked {
				adj := spawn_pos
				if auto_wire_pin_drop && !_vs.pin_drop_from_out {
					adj.x = max(spawn_pos.x - 280.0, 20.0)
				}
				uid := _spawn_call_proc_node(e, adj)
				if sn := engine.vg_find_node(&_vs.graph, uid); sn != nil {
					if auto_wire_pin_drop {
						dp_cur, dp_ok := _vs_live_pin_def(_vs.pin_drop_from_uid, _vs.pin_drop_from_pin, _vs.pin_drop_from_out)
						compat := h.compat_pin >= 0 ? h.compat_pin : (dp_ok ? engine.vg_find_compatible_pin_on_node(_vs.pin_drop_from_out, dp_cur, sn) : -1)
						if compat >= 0 {
							from_uid := _vs.pin_drop_from_out ? _vs.pin_drop_from_uid : uid
							from_pin := _vs.pin_drop_from_out ? _vs.pin_drop_from_pin : compat
							to_uid   := _vs.pin_drop_from_out ? uid                   : _vs.pin_drop_from_uid
							to_pin   := _vs.pin_drop_from_out ? compat                : _vs.pin_drop_from_pin
							_connect_vg_wire_checked(from_uid, from_pin, to_uid, to_pin, push_undo = false)
						}
					}
					if e.graph_compat == .Text_Inline_Only && sn.kind == .Odin_Function_Node {
						_open_odin_node_in_popup_ide(sn)
					}
				}
				im.CloseCurrentPopup()
				return true
			}
		}
		return false
	}

	_Bucket_Section :: struct {
		bucket:       engine.Proc_Catalog_Bucket,
		title:        cstring,
		tag:          string,
		accent:       im.Vec4,
		default_open: bool,
	}
	// Display order: Haati -> Project -> Odin so engine/game procedures are never drowned by stdlib.
	sections := [3]_Bucket_Section{
		{.Haati,   "Haati Engine & Hot API", "haati",   thm.studio_pin_color(.Delegate), true},
		{.Project, "Project Scripts",        "project", thm.studio_pin_color(.Bool),     true},
		{.Odin,    "Odin Standard Library",  "odin",    p.accent,                        q != "" || _vs.catalog_source_mask == ODIN_MASK},
	}

	per_bucket_cap := _vs.catalog_source_mask != {} ? 48 : (q != "" ? 16 : 20)
	for sec in sections {
		bi := int(sec.bucket)
		bhits := snap.bucket_hits[bi]
		if len(bhits) == 0 do continue
		btotal := snap.bucket_total_matches[bi]
		shown  := min(len(bhits), per_bucket_cap)

		im.PushStyleColorImVec4(.Text, sec.accent)
		open_default := sec.default_open || expanded_by_default || _vs.catalog_source_mask != {}
		im.SetNextItemOpen(open_default, .Appearing)
		hdr := btotal > shown \
			? fmt.ctprintf("%s  (%d / %d)##pcat_b_%s_%s", sec.title, shown, btotal, id_tag, sec.tag) \
			: fmt.ctprintf("%s  (%d)##pcat_b_%s_%s", sec.title, btotal, id_tag, sec.tag)
		open := im.TreeNodeEx(hdr, {.SpanAvailWidth})
		im.PopStyleColor()
		if open {
			ok_hit := render_hits(bhits, per_bucket_cap, spawn_pos, auto_wire_pin_drop, id_tag, sec.tag)
			im.TreePop()
			if ok_hit do return true
		}
	}
	return false
}

@(private)
_draw_namespace_palette_filtered :: proc(
	items: []_Palette_Item,
	spawn_pos: [2]f32,
	q: string,
	only_compat: bool,
	auto_expand_max := 0,
	tree_prefix := "ns",
	auto_wire_pin_drop := false,
	empty_search_msg: cstring = "No matching BP_Nodes in any namespace.",
) -> (spawned: bool) {
	pq := engine.prepare_search_query(q, context.temp_allocator)
	if pq.term_count > 0 {
		_Scored_Item :: struct {
			idx:   int,
			score: int,
		}
		scored := make([dynamic]_Scored_Item, 0, min(len(items), 64), context.temp_allocator)
		for item, idx in items {
			if only_compat && item.compat_pin < 0 do continue
			badge, _ := vg_namespace_style(item.ns)
			sc := engine.search_rank_fields(&pq, false, item.label, item.hot_name, item.arg, badge, item.doc_override)
			if sc == 0 do continue
			append(&scored, _Scored_Item{idx = idx, score = sc})
		}
		slice.sort_by(scored[:], proc(a, b: _Scored_Item) -> bool {
			if a.score != b.score do return a.score > b.score
			return a.idx < b.idx
		})

		if len(scored) > 0 {
			p := thm.palette()
			im.PushStyleColorImVec4(.Text, p.text_muted)
			im.SetNextItemOpen(true, .Appearing)
			bp_open := im.TreeNodeEx(fmt.ctprintf("Blueprint Nodes  (%d)##bp_built_%s", len(scored), tree_prefix), {.SpanAvailWidth})
			im.PopStyleColor()
			if bp_open {
				show_n := min(len(scored), 24)
				widgets.focus_list_begin()
				for si in 0 ..< show_n {
					if _draw_palette_item_menu(items[scored[si].idx], spawn_pos, true, auto_wire_pin_drop = auto_wire_pin_drop) {
						widgets.focus_list_end()
						im.TreePop()
						return true
					}
				}
				widgets.focus_list_end()
				im.TreePop()
			}
			im.Separator()
		}
		if !only_compat {
			if _draw_proc_catalog_palette_section(spawn_pos, q, {}, auto_wire_pin_drop, tree_prefix, expanded_by_default = true) {
				return true
			}
		} else if len(scored) == 0 {
			im.TextDisabledUnformatted(empty_search_msg)
		}
		return false
	}

	total_compat := 0
	if auto_expand_max > 0 {
		if only_compat {
			for it in items do if it.compat_pin >= 0 do total_compat += 1
		} else {
			total_compat = len(items)
		}
	}

	for ns in _NAMESPACE_PALETTE_ORDER {
		count := 0
		for item in items {
			if only_compat && item.compat_pin < 0 do continue
			if item.ns == ns do count += 1
		}
		if count == 0 do continue

		badge, accent := vg_namespace_style(ns)
		im.PushStyleColorImVec4(.Text, accent)
		if auto_expand_max > 0 {
			im.SetNextItemOpen(total_compat <= auto_expand_max, .Appearing)
		}
		hdr_lbl := fmt.ctprintf("%s  (%d)##%s_%d", badge, count, tree_prefix, int(ns))
		open := im.TreeNodeEx(hdr_lbl, {.SpanAvailWidth})
		im.PopStyleColor()
		if open {
			widgets.focus_list_begin()
			for item in items {
				if (only_compat && item.compat_pin < 0) || item.ns != ns do continue
				if _draw_palette_item_menu(item, spawn_pos, false, auto_wire_pin_drop = auto_wire_pin_drop) {
					widgets.focus_list_end()
					im.TreePop()
					return true
				}
			}
			widgets.focus_list_end()
			im.TreePop()
		}
	}
	if !only_compat {
		im.Separator()
		if _draw_proc_catalog_palette_section(spawn_pos, q, {}, auto_wire_pin_drop, tree_prefix, expanded_by_default = false) {
			return true
		}
	}
	return false
}

@(private)
_vs_clear_picker_preview :: proc() {
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a
	if _vs.picker_preview_has_node {
		engine.vg_destroy_node(&_vs.picker_preview_node)
		_vs.picker_preview_has_node = false
	}
	if _vs.picker_preview_pkg != "" { delete(_vs.picker_preview_pkg); _vs.picker_preview_pkg = "" }
	if _vs.picker_preview_sig != "" { delete(_vs.picker_preview_sig); _vs.picker_preview_sig = "" }
	if _vs.picker_preview_doc != "" { delete(_vs.picker_preview_doc); _vs.picker_preview_doc = "" }
	_vs.picker_preview_key = 0
}

@(private = "file")
_vs_preview_hash :: proc(parts: ..string) -> u64 {
	h: u64 = 14695981039346656037
	for s in parts {
		for i in 0 ..< len(s) {
			h ~= u64(s[i])
			h *= 1099511628211
		}
		h ~= 0xFF
		h *= 1099511628211
	}
	return h == 0 ? 1 : h
}

@(private)
_vs_note_picker_preview_palette :: proc(item: _Palette_Item, doc: string) {
	key := _vs_preview_hash("pal", item.label, item.arg, item.hot_name) ~ (u64(item.kind) << 40)
	_vs.picker_preview_seen_frm = im.GetFrameCount()
	if key == _vs.picker_preview_key && _vs.picker_preview_has_node {
		return
	}
	_vs_clear_picker_preview()
	_vs.picker_preview_key   = key
	_vs.picker_preview_since = im.GetTime()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	tmp_g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&tmp_g)
	// Seed variables/structs minimally so Get/Set/Make_Struct previews show exact pins
	for v in _vs.graph.variables {
		append(&tmp_g.variables, engine.VG_Var_Decl{
			name             = strings.clone(v.name),
			pin_type         = v.pin_type,
			is_array         = v.is_array,
			container_kind   = v.container_kind,
			custom_type_name = v.custom_type_name != "" ? strings.clone(v.custom_type_name) : "",
		})
	}
	uid := engine.vg_add_node(&tmp_g, item.kind, {}, item.arg)
	if n := engine.vg_find_node(&tmp_g, uid); n != nil {
		_vs.picker_preview_node     = engine.vg_clone_node(n, runtime.default_allocator())
		_vs.picker_preview_has_node = true
		badge, _ := vg_namespace_style(item.ns)
		_vs.picker_preview_pkg = strings.clone(fmt.tprintf("Blueprint · %s", badge))
		_vs.picker_preview_sig = strings.clone(item.label)
		_vs.picker_preview_doc = doc != "" ? strings.clone(doc) : ""
	}
}

@(private)
_vs_note_picker_preview_proc :: proc(e: engine.Proc_Catalog_Entry) {
	key := _vs_preview_hash("proc", e.import_path, e.name, e.sig)
	_vs.picker_preview_seen_frm = im.GetFrameCount()
	if key == _vs.picker_preview_key && _vs.picker_preview_has_node {
		return
	}
	_vs_clear_picker_preview()
	_vs.picker_preview_key   = key
	_vs.picker_preview_since = im.GetTime()

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_a

	tmp_g: engine.Visual_Graph
	defer engine.vg_destroy_graph(&tmp_g)
	uid := engine.vg_add_call_proc_node(&tmp_g, e, {})
	if n := engine.vg_find_node(&tmp_g, uid); n != nil {
		_vs.picker_preview_node     = engine.vg_clone_node(n, runtime.default_allocator())
		_vs.picker_preview_has_node = true
		_vs.picker_preview_pkg = e.import_path != "" ? strings.clone(e.import_path) : strings.clone("local")
		_vs.picker_preview_sig = e.sig != "" ? strings.clone(e.sig) : strings.clone(n.title)
		_vs.picker_preview_doc = e.doc != "" ? strings.clone(e.doc) : ""
	}
}

// Renders a docked live mini-preview of the hovered BP_Node beside the Add-Node / Pin-Drop popup
// slightly after the tooltip dwell delay, auto-flipping left/right so it never covers the picker!
@(private)
_draw_picker_side_node_preview :: proc(pop_pos, pop_size: im.Vec2) {
	cur_frm := im.GetFrameCount()
	if !_vs.picker_preview_has_node || (cur_frm - _vs.picker_preview_seen_frm) > 1 {
		return
	}
	dwell := im.GetTime() - _vs.picker_preview_since
	show_after := f64(max(widgets.tooltip_idle_delay_sec, 0.18)) + 0.14
	if dwell < show_after {
		return
	}
	fade_a := clamp(f32((dwell - show_after) / 0.12), 0.0, 1.0)
	if fade_a <= 0.01 do return

	n := &_vs.picker_preview_node
	p := thm.palette()
	hint := n.kind == .Call_Proc ? (n.call_import_alias != "" ? n.call_import_alias : "local") : (n.hot_proc_target != "" ? n.hot_proc_target : n.title)
	cat, col := _node_category_and_color(n.kind, hint)

	// Compute compact preview card dimensions cleanly before placing the side overlay
	pin_rows := max(len(n.inputs), len(n.outputs))
	show_rows := min(pin_rows, 10)
	row_h := im.GetTextLineHeight() + 6.0
	hdr_h := f32(28.0)
	node_w := f32(292.0)
	node_h := hdr_h + max(f32(show_rows) * row_h + 14.0, 28.0)
	if pin_rows > show_rows do node_h += row_h

	panel_w := node_w + 22.0
	vp := im.GetWindowViewport()
	px := pop_pos.x + pop_size.x + 10.0
	py := pop_pos.y
	if vp != nil {
		if px + panel_w > vp.WorkPos.x + vp.WorkSize.x - 6.0 {
			px = max(pop_pos.x - panel_w - 10.0, vp.WorkPos.x + 6.0)
		}
		py = clamp(py, vp.WorkPos.y + 6.0, max(vp.WorkPos.y + vp.WorkSize.y - node_h - 120.0, vp.WorkPos.y + 6.0))
	}

	im.SetNextWindowPos({px, py}, .Always)
	im.SetNextWindowSizeConstraints({panel_w, 90.0}, {panel_w + 48.0, 520.0})
	im.PushStyleVar(.Alpha, fade_a)
	im.PushStyleVar(.WindowRounding, 8.0)
	im.PushStyleVarImVec2(.WindowPadding, {10.0, 10.0})
	im.PushStyleColorImVec4(.WindowBg, thm.with_alpha(p.bg_elevated, 0.97))
	im.PushStyleColorImVec4(.Border, thm.with_alpha(col, 0.65))
	flags: im.WindowFlags = {.NoTitleBar, .NoResize, .NoMove, .NoSavedSettings, .NoFocusOnAppearing, .NoMouseInputs, .NoNavInputs, .NoNavFocus, .AlwaysAutoResize, .NoDocking}
	if im.Begin("##vs_picker_node_preview", nil, flags) {
		im.TextDisabled("NODE PREVIEW")
		im.SameLine(0, 8)
		role_lbl: cstring = n.is_pure ? "PURE" : (cat != nil ? cat : "EXEC")
		widgets.text_coloredf(col, "%s", role_lbl)

		// Draw live styled mini Haati BP_Node directly on DrawList
		dl := im.GetWindowDrawList()
		c0 := im.GetCursorScreenPos()
		c1 := im.Vec2{c0.x + node_w, c0.y + node_h}
		im.Dummy({node_w, node_h})

		// Shadow + Card body
		im.DrawList_AddRectFilled(dl, c0 + {2, 4}, c1 + {2, 4}, im.GetColorU32ImVec4({0, 0, 0, 0.34}), 7.0)
		body_bg := p.is_light ? p.bg_recessed : p.bg_canvas
		im.DrawList_AddRectFilled(dl, c0, c1, im.GetColorU32ImVec4(body_bg), 7.0)

		// Header gradient + top accent bar
		hdr_top := thm.lerp_col(body_bg, col, 0.42)
		hdr_bot := thm.lerp_col(body_bg, col, 0.22)
		im.DrawList_AddRectFilledMultiColor(
			dl, c0, {c1.x, c0.y + hdr_h},
			im.GetColorU32ImVec4(hdr_top), im.GetColorU32ImVec4(hdr_top),
			im.GetColorU32ImVec4(hdr_bot), im.GetColorU32ImVec4(hdr_bot),
		)
		im.DrawList_AddRectFilled(dl, c0, {c1.x, c0.y + 2.5}, im.GetColorU32ImVec4(thm.with_alpha(col, 0.95)), 7.0, im.DrawFlags_RoundCornersTop)
		im.DrawList_AddLine(dl, {c0.x + 1, c0.y + hdr_h}, {c1.x - 1, c0.y + hdr_h}, im.GetColorU32ImVec4(thm.with_alpha(col, 0.45)), 1.0)
		im.DrawList_AddRect(dl, c0, c1, im.GetColorU32ImVec4(thm.lerp_col(p.border_subtle, col, 0.55)), 7.0, 1.2)

		// Header icon + title
		ic := vg_node_kind_icon(n.kind)
		hdr_txt := fmt.ctprintf("%s  %s", ic, n.title)
		im.DrawList_PushClipRect(dl, c0 + {8, 2}, {c1.x - 8, c0.y + hdr_h}, true)
		im.DrawList_AddText(dl, {c0.x + 9.0, c0.y + (hdr_h - im.GetTextLineHeight()) * 0.5}, im.GetColorU32ImVec4(p.text_primary), hdr_txt)
		im.DrawList_PopClipRect(dl)

		// Pin rows (left = inputs, right = outputs)
		mid_x := c0.x + node_w * 0.52
		for ri in 0 ..< show_rows {
			ry := c0.y + hdr_h + 7.0 + f32(ri) * row_h
			cy := ry + row_h * 0.5
			if ri % 2 == 1 {
				im.DrawList_AddRectFilled(dl, {c0.x + 2, ry}, {c1.x - 2, ry + row_h}, im.GetColorU32ImVec4({1, 1, 1, 0.025}))
			}
			if ri < len(n.inputs) {
				ip := n.inputs[ri]
				pc := _pin_color(ip)
				if ip.pin_type == .Exec {
					im.DrawList_AddTriangleFilled(dl, {c0.x + 7, cy - 4}, {c0.x + 14, cy}, {c0.x + 7, cy + 4}, im.GetColorU32ImVec4(pc))
				} else {
					im.DrawList_AddCircleFilled(dl, {c0.x + 10, cy}, 4.0, im.GetColorU32ImVec4(pc))
				}
				tnm := ip.custom_type_name != "" ? ip.custom_type_name : engine.vg_pin_odin_type(ip.pin_type, ip.is_array)
				plbl := ip.pin_type == .Exec ? cstring("Exec") : fmt.ctprintf("%s : %s", ip.name, tnm)
				im.DrawList_PushClipRect(dl, {c0.x + 18, ry}, {mid_x - 4, ry + row_h}, true)
				im.DrawList_AddText(dl, {c0.x + 19, ry + 2}, im.GetColorU32ImVec4(p.text_primary), plbl)
				im.DrawList_PopClipRect(dl)
			}
			if ri < len(n.outputs) {
				op := n.outputs[ri]
				pc := _pin_color(op)
				if op.pin_type == .Exec {
					im.DrawList_AddTriangleFilled(dl, {c1.x - 14, cy - 4}, {c1.x - 7, cy}, {c1.x - 14, cy + 4}, im.GetColorU32ImVec4(pc))
				} else {
					im.DrawList_AddCircleFilled(dl, {c1.x - 10, cy}, 4.0, im.GetColorU32ImVec4(pc))
				}
				tnm := op.custom_type_name != "" ? op.custom_type_name : engine.vg_pin_odin_type(op.pin_type, op.is_array)
				plbl := op.pin_type == .Exec ? cstring("Exec") : fmt.ctprintf("%s : %s", op.name, tnm)
				pw := im.CalcTextSize(plbl).x
				im.DrawList_PushClipRect(dl, {mid_x + 2, ry}, {c1.x - 18, ry + row_h}, true)
				im.DrawList_AddText(dl, {max(c1.x - 19 - pw, mid_x + 4), ry + 2}, im.GetColorU32ImVec4(pc), plbl)
				im.DrawList_PopClipRect(dl)
			}
		}
		if pin_rows > show_rows {
			more_y := c0.y + hdr_h + 7.0 + f32(show_rows) * row_h
			im.DrawList_AddText(dl, {c0.x + 12, more_y + 2}, im.GetColorU32ImVec4(p.text_muted), fmt.ctprintf("... +%d more pin(s)", pin_rows - show_rows))
		}

		// Metadata footer (Package + Signature + Doc)
		im.Spacing()
		if _vs.picker_preview_pkg != "" {
			im.TextColored(thm.with_alpha(col, 0.90), "%s", fmt.ctprintf("%s", _vs.picker_preview_pkg))
		}
		if _vs.picker_preview_sig != "" {
			im.PushTextWrapPos(im.GetCursorPosX() + node_w)
			im.TextDisabled("%s", fmt.ctprintf("%s", _vs.picker_preview_sig))
			im.PopTextWrapPos()
		}
		if _vs.picker_preview_doc != "" {
			im.Separator()
			im.PushTextWrapPos(im.GetCursorPosX() + node_w)
			im.TextUnformatted(fmt.ctprintf("%s", widgets.utf8_safe_prefix(_vs.picker_preview_doc, 260)))
			im.PopTextWrapPos()
		}
	}
	im.End()
	im.PopStyleColor(2)
	im.PopStyleVar(3)
}

@(private)
_draw_namespace_node_palette :: proc(spawn_pos: [2]f32, q: string) -> (spawned: bool) {
	items := _collect_palette_items(context.temp_allocator)
	return _draw_namespace_palette_filtered(items[:], spawn_pos, q, only_compat = false)
}
@(private)
_toolbar_wrap :: #force_inline proc(est_w: f32) {
	im.SameLine()
	if im.GetContentRegionAvail().x < est_w {
		im.NewLine()
	}
}

@(private)
_draw_blueprint_top_toolbar :: proc() {
	p := thm.palette()
	hot_st, hot_gen, hot_ms, hot_msg, hot_stderr := engine.hot_cartridge_status()
	ram_dirty := _vs.dirty_unbaked || _vs.ram_zone1_override != ""

	// 1. Graph Switcher + Compact `[ + ]` New Blueprint button
	cur_base := ""
	if _vs.graph_rel_path != "" {
		b_nm := filepath.base(_vs.graph_rel_path)
		if dot_i := strings.last_index_byte(b_nm, '.'); dot_i > 0 {
			cur_base = b_nm[:dot_i]
		} else {
			cur_base = b_nm
		}
	}
	if cur_base == "" {
		cur_base = (_vs.graph.name != "" && _vs.graph.name != "scripts") ? _vs.graph.name : "Untitled"
	}
	im.SetNextItemWidth(164)
	if im.BeginCombo("##bp_asset_combo", fmt.ctprintf("Graph: %s", cur_base)) {
		for rel in _vs.discovered_graphs {
			is_sel := rel == _vs.graph_rel_path
			if im.Selectable(fmt.ctprintf("%s", filepath.base(rel)), is_sel) {
				open_blueprint_in_studio(rel)
			}
		}
		im.EndCombo()
	}
	widgets.tooltip("Switch active `.bodin` / `.odin` graph asset")

	im.SameLine(0, 2)
	if im.Button(fmt.ctprintf("%s##bp_new_btn", icons.ICON_MD_ADD)) {
		bp_dir := _vs_new_script_parent_dir(context.temp_allocator)
		sug_bp := strings.trim_suffix(engine.suggest_new_script_filename(bp_dir, ".bodin", context.temp_allocator), ".bodin")
		widgets.buf_set(_vs.new_bp_name_buf[:], sug_bp)
		im.OpenPopup("##new_bp_popup")
	}
	widgets.tooltip("Create a new Event-Driven Odin subpackage script (`<name>/<name>.odin` + `.bodin`)")

	if im.BeginPopup("##new_bp_popup") {
		bp_dir := _vs_new_script_parent_dir(context.temp_allocator)
		nm_preview := sanitize_odin_ident(strings.trim_space(widgets.buf_str(_vs.new_bp_name_buf[:])), context.temp_allocator)
		if nm_preview == "" do nm_preview = "my_script"
		im.TextColored(p.accent, "Create New Subpackage Script (.odin + .bodin V3)")
		im.TextDisabled("%s", fmt.ctprintf("Subpackage: %s/%s/  |  package %s", filepath.base(bp_dir), nm_preview, nm_preview))
		im.SetNextItemWidth(260)
		enter_bp := im.InputTextWithHint("##new_bp_in", "e.g. player_dash", cstring(raw_data(_vs.new_bp_name_buf[:])), len(_vs.new_bp_name_buf), {.EnterReturnsTrue})
		im.Checkbox("Body Harmonics (.Anim_Motion rig_eval)", &_vs.new_bp_anim_motion)
		widgets.tooltip("Scaffolds a worker-safe Body Harmonics Control Rig evaluator (@(event = \"rig_eval:...\"))")
		if !_vs.new_bp_anim_motion {
			im.Checkbox("Include Event: On Tick (continuous update)", &_vs.new_bp_include_tick)
			widgets.tooltip("Default is Event-Driven (On Init only — zero per-frame overhead until an event fires)")
		}
		if im.Button("Create Subpackage Script", {-1, 0}) || enter_bp {
			nm := strings.trim_space(widgets.buf_str(_vs.new_bp_name_buf[:]))
			if nm != "" {
				if has_unsaved_changes() {
					_vs_clear_pending_switch()
					prev_a := context.allocator
					context.allocator = runtime.default_allocator()
					_vs.pending_switch_kind = .New_Asset
					_vs.pending_new_name    = strings.clone(nm)
					_vs.pending_new_dir     = strings.clone(bp_dir)
					_vs.pending_new_tick    = _vs.new_bp_include_tick
					_vs.pending_new_anim    = _vs.new_bp_anim_motion
					_vs.open_unsaved_modal  = true
					context.allocator = prev_a
					_vs.new_bp_name_buf[0] = 0
					im.CloseCurrentPopup()
				} else if _, _, ok := create_new_blueprint_asset(nm, bp_dir, _vs.new_bp_include_tick, _vs.new_bp_anim_motion); ok {
					_vs.new_bp_name_buf[0] = 0
					im.CloseCurrentPopup()
				}
			}
		}
		im.EndPopup()
	}

	if _vs.open_unsaved_modal {
		im.OpenPopup("Unsaved Blueprint Changes##vs_unsaved")
		_vs.open_unsaved_modal = false
	}
	if im.BeginPopupModal("Unsaved Blueprint Changes##vs_unsaved", nil, {.AlwaysAutoResize}) {
		im.TextUnformatted("Save changes to the current Blueprint graph before continuing?")
		im.Separator()
		if im.Button("Save & Continue") {
			if compile_and_save_v2(false) {
				im.CloseCurrentPopup()
				_vs_execute_pending_switch()
			}
		}
		im.SameLine()
		if im.Button("Discard Changes") {
			// Cancel any in-flight async sync and revert sibling `.odin` RAM tab back to disk
			// so reopening this Blueprint never resurrects discarded edits.
			bodin_async_sync_cancel()
			if _vs.graph_rel_path != "" {
				abs_cur := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
				sib_cur := engine.vg_bodin_sibling_odin_path(abs_cur, context.temp_allocator)
				if sib_cur != "" {
					if _, is_open := cs.get_open_tab_text(sib_cur, context.temp_allocator); is_open {
						if disk_raw, derr := os.read_entire_file(sib_cur, context.temp_allocator); derr == nil {
							cs.upsert_open_tab_ram_text(sib_cur, string(disk_raw), mark_dirty = false)
							cs.clear_tab_dirty(sib_cur)
						}
					}
				}
			}
			if _vs.ram_zone1_override != "" {
				delete(_vs.ram_zone1_override, runtime.default_allocator())
				_vs.ram_zone1_override = ""
			}
			_vs.dirty_unbaked            = false
			_vs.clean_preview_user_dirty = false
			_vs.last_g2c_written_hash    = 0
			_vs.last_seen_sib_tab_hash   = 0
			im.CloseCurrentPopup()
			_vs_execute_pending_switch()
		}
		im.SameLine()
		if im.Button("Cancel") {
			_vs_clear_pending_switch()
			im.CloseCurrentPopup()
		}
		im.EndPopup()
	}

	// 2. Explicit Compile (RAM-only) + Compile & Save (V2 2-file pair) + Force Save Anyway
	_toolbar_wrap(260.0)
	compiling_now := hot_st == .Compiling
	hs_bg := compiling_now ? thm.with_alpha(p.accent, 0.34) : (ram_dirty ? thm.with_alpha(p.status_warning, 0.28) : thm.with_alpha(p.accent, 0.26))
	hs_lbl := compiling_now \
		? fmt.ctprintf("%s Compiling...", icons.ICON_MD_SYNC) \
		: fmt.ctprintf("%s Compile (F7)", icons.ICON_MD_BOLT)
	im.PushStyleColorImVec4(.Button, hs_bg)
	if im.Button(hs_lbl) {
		_ = compile_in_ram_only()
	}
	im.PopStyleColor()
	widgets.tooltip("Compile & hot-swap in RAM only (< 1 ms VM or native cartridge). Disk files are NEVER modified if compile fails (F7)")

	im.SameLine(0, 2)
	save_bg := ram_dirty ? thm.with_alpha(p.status_success, 0.30) : thm.with_alpha(p.text_muted, 0.16)
	im.PushStyleColorImVec4(.Button, save_bg)
	if im.Button(fmt.ctprintf("%s Compile & Save%s", icons.ICON_MD_SAVE, ram_dirty ? "*" : "")) {
		_ = compile_and_save_v2(false)
	}
	im.PopStyleColor()
	widgets.tooltip("Verifies compile & syntax first, then saves clean `<name>.odin` + compact `<name>.bodin` V2 layout (Ctrl+S). Blocks saving broken code.")

	im.SameLine(0, 1)
	if im.Button("v##bp_save_menu_btn") {
		im.OpenPopup("##bp_save_options_pop")
	}
	widgets.tooltip("Save options (including Force Save Anyway)")
	if im.BeginPopup("##bp_save_options_pop") {
		if im.MenuItem(fmt.ctprintf("%s Compile & Save Clean (.odin + .bodin V2)", icons.ICON_MD_SAVE)) {
			_ = compile_and_save_v2(false)
		}
		if im.MenuItem(fmt.ctprintf("%s Compile in RAM Only (Do Not Save)", icons.ICON_MD_BOLT)) {
			_ = compile_in_ram_only()
		}
		im.Separator()
		im.PushStyleColorImVec4(.Text, p.status_warning)
		if im.MenuItem(fmt.ctprintf("%s Save Anyway (Force Save Broken/WIP Code)", icons.ICON_MD_WARNING)) {
			_ = compile_and_save_v2(true)
		}
		im.PopStyleColor()
		widgets.tooltip("Writes `.odin` + `.bodin` to disk even if compile fails (Wolf Guard / Kernel Vault still guards against crashes)")
		im.EndPopup()
	}

	// 3. Direct Dockable Panel Toggles (`My BP` | `Code` | `Details`) + `Full Code (F12)` + `Layout v`
	_toolbar_wrap(336.0)
	{
		// Direct 1-click panel visibility pills so users never have to hunt in a submenu
		im.PushStyleColorImVec4(.Button, _vs.show_my_bp_panel ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s My BP##bp_tog_mybp", icons.ICON_MD_LIST_ALT)) {
			_vs.show_my_bp_panel = !_vs.show_my_bp_panel
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle My Blueprint panel (Variables, Structs, Enums, Events)")

		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, _vs.show_code_panel ? thm.with_alpha(p.accent, 0.38) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s Code##bp_tog_code", icons.ICON_MD_CODE)) {
			_vs.show_code_panel = !_vs.show_code_panel
			if _vs.show_code_panel && _vs.view_mode == .Full_Odin_Script {
				_vs.view_mode = .Blueprint_Graph
			}
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle dockable Odin Code panel (Clean .odin / Scoped Node / Inspect ABI). Drag its tab to any edge or pick Layout -> Dock Code Side!")

		im.SameLine(0, 2)
		im.PushStyleColorImVec4(.Button, _vs.show_details_panel ? thm.with_alpha(p.accent, 0.34) : thm.with_alpha(p.text_muted, 0.14))
		if im.Button(fmt.ctprintf("%s Details##bp_tog_det", icons.ICON_MD_TUNE)) {
			_vs.show_details_panel = !_vs.show_details_panel
		}
		im.PopStyleColor()
		widgets.tooltip("Toggle Details Inspector panel")

		im.SameLine(0, 4)
		is_max_code := _vs.view_mode == .Full_Odin_Script
		im.PushStyleColorImVec4(.Button, is_max_code ? thm.with_alpha(p.accent, 0.42) : thm.with_alpha(p.text_muted, 0.16))
		if im.Button(is_max_code ? fmt.ctprintf("%s Restore Studio (F12)", icons.ICON_MD_ACCOUNT_TREE) : fmt.ctprintf("%s Full Code (F12)", icons.ICON_MD_OPEN_IN_FULL)) {
			if is_max_code {
				_sync_open_bodin_ast_to_graph_on_return()
				_vs.view_mode = .Blueprint_Graph
			} else {
				_enter_full_odin_script_mode()
			}
		}
		im.PopStyleColor()
		widgets.tooltip("Maximize full-screen Clean Odin Code View (F12)")

		im.SameLine(0, 2)
		if im.Button(fmt.ctprintf("%s Layout v", icons.ICON_MD_DOCK)) {
			im.OpenPopup("##bp_panels_pop")
		}
		widgets.tooltip("Dock Code Side/Bottom/Left presets, Auto-Arrange graph, or Reset Studio Layout")
		if im.BeginPopup("##bp_panels_pop") {
			im.TextDisabled("Dock Odin Code Panel:")
			if im.MenuItem(fmt.ctprintf("%s Dock Code Right (Side-by-Side)", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 1) {
				_vs.code_dock_preset   = 1
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			if im.MenuItem(fmt.ctprintf("%s Dock Code Bottom (Classic)", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 0) {
				_vs.code_dock_preset   = 0
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			if im.MenuItem(fmt.ctprintf("%s Dock Code Left", icons.ICON_MD_DOCK), "", _vs.code_dock_preset == 2) {
				_vs.code_dock_preset   = 2
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			im.Separator()
			im.MenuItemBoolPtr(fmt.ctprintf("%s My Blueprint", icons.ICON_MD_LIST_ALT), nil, &_vs.show_my_bp_panel)
			im.MenuItemBoolPtr(fmt.ctprintf("%s Details Inspector", icons.ICON_MD_TUNE), nil, &_vs.show_details_panel)
			im.MenuItemBoolPtr(fmt.ctprintf("%s Odin Code Panel", icons.ICON_MD_CODE), nil, &_vs.show_code_panel)
			im.Separator()
			if im.MenuItem(fmt.ctprintf("%s Auto-Arrange Graph (Ctrl+Shift+L)", icons.ICON_MD_ACCOUNT_TREE)) {
				vs_push_undo()
				engine.vg_auto_layout_graph(&_vs.graph)
				_vs.dirty_unbaked = true
			}
			if im.MenuItem(fmt.ctprintf("%s Reset Studio Dock Layout", icons.ICON_MD_REFRESH)) {
				_vs.code_dock_preset   = 0
				_vs.show_my_bp_panel   = true
				_vs.show_details_panel = true
				_vs.show_code_panel    = true
				_vs.view_mode          = .Blueprint_Graph
				_vs.reset_inner_layout = true
			}
			im.EndPopup()
		}
	}

	io := im.GetIO()
	can_f12 := _vs.window_focused && !io.KeyShift && !io.KeyCtrl && !io.KeyAlt && im.IsKeyPressed(.F12, false) && (_vs.view_mode == .Full_Odin_Script || (!io.WantTextInput && !im.IsAnyItemActive()))
	if can_f12 {
		if _vs.view_mode == .Full_Odin_Script {
			_sync_open_bodin_ast_to_graph_on_return()
			_vs.view_mode = .Blueprint_Graph
		} else {
			_enter_full_odin_script_mode()
		}
	}
	if _vs.window_focused && io.KeyCtrl && io.KeyShift && !io.KeyAlt && im.IsKeyPressed(.L, false) && !io.WantTextInput {
		vs_push_undo()
		engine.vg_auto_layout_graph(&_vs.graph)
		_vs.dirty_unbaked = true
	}

	// 4. Compact Undo / Redo Pair
	_toolbar_wrap(64.0)
	im.BeginDisabled(!vs_can_undo())
	if im.Button(fmt.ctprintf("%s##bp_tb_undo", icons.ICON_MD_UNDO)) {
		vs_undo()
	}
	im.EndDisabled()
	widgets.tooltip("Undo (Ctrl+Z)")

	im.SameLine(0, 2)
	im.BeginDisabled(!vs_can_redo())
	if im.Button(fmt.ctprintf("%s##bp_tb_redo", icons.ICON_MD_REDO)) {
		vs_redo()
	}
	im.EndDisabled()
	widgets.tooltip("Redo (Ctrl+Shift+Z / Ctrl+Y)")

	// 5. Single `+ Node` Button (merges `+ Odin Node` & `Add Node` into one palette popup)
	_toolbar_wrap(88.0)
	if im.Button(fmt.ctprintf("%s + Node", icons.ICON_MD_ADD_CIRCLE_OUTLINE)) {
		im.OpenPopup("##vs_toolbar_add_node_popup")
	}
	widgets.tooltip("Add Blueprint or Scoped Odin node (or Right-Click canvas)")
	if im.BeginPopup("##vs_toolbar_add_node_popup") {
		im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.26))
		if im.Button(fmt.ctprintf("%s + New Scoped Odin Node (O)", icons.ICON_MD_CODE), {-1, 0}) {
			im.CloseCurrentPopup()
			new_uid := _spawn_graph_node(.Odin_Function_Node, _canvas_view_spawn_pos(0.42))
			if n := engine.vg_find_node(&_vs.graph, new_uid); n != nil {
				_open_odin_node_in_popup_ide(n)
			}
		}
		im.PopStyleColor()
		im.Separator()
		sr := widgets.search_bar(_vs.toolbar_add_search_buf[:], widgets.Search_Bar_Opts{
			id         = "##vs_tb_add_q",
			hint       = "Search nodes, namespaces, @hot_proc, variables...",
			mode       = .Popup,
			width      = 340,
			auto_focus = im.IsWindowAppearing(),
		})
		if sr.escape_close {
			im.CloseCurrentPopup()
		} else {
			im.Separator()
			center_c := _canvas_view_spawn_pos(0.42)
			if im.BeginChild("##vs_tb_add_scroll", {360, 290}) {
				_draw_namespace_node_palette(center_c, sr.query)
			}
			im.EndChild()
		}
		im.EndPopup()
	}

	// 6. Consolidated `Tools v` Menu (Using, Sim Input, Navigate, Wire Style, .bodin, Revert, Settings) + `?` Legend
	_toolbar_wrap(120.0)
	if im.Button(fmt.ctprintf("%s Tools v", icons.ICON_MD_TUNE)) {
		im.OpenPopup("##bp_tools_popup")
	}
	widgets.tooltip("Using namespaces, Sim Input tester, Navigate/Usages, Wire routing, Open `.bodin`, Revert RAM, and IDE Settings")

	im.SameLine(0, 4)
	if im.Button("?##bp_legend_btn") {
		im.OpenPopup("##bp_legend_popup")
	}
	widgets.tooltip("Pin Discipline Legend (Exec, Copy Value T, Mutable Ref ^T)")
	if im.BeginPopup("##bp_legend_popup") {
		im.TextColored(p.accent, "Pin Discipline Legend")
		im.Separator()
		im.TextColored(thm.studio_pin_color(.Exec), "%s", fmt.ctprintf("  %s  Exec Flow", icons.ICON_MD_PLAY_ARROW))
		im.TextColored(thm.studio_pin_color(.Float), "%s", fmt.ctprintf("  %s  Copy Value (T)", icons.ICON_MD_CIRCLE))
		im.TextColored(thm.studio_pin_color(.Float, true), "%s", fmt.ctprintf("  %s  Mutable Ref (^T)", icons.ICON_MD_DIAMOND))
		im.EndPopup()
	}

	if im.BeginPopup("##bp_tools_popup") {
		if im.BeginMenu(fmt.ctprintf("%s Using Namespaces (%d)", icons.ICON_MD_CODE, len(_vs.graph.using_spaces))) {
			sr := widgets.search_bar(_vs.using_search_buf[:], widgets.Search_Bar_Opts{
				id    = "##bp_us_q",
				hint  = "Search self, math, linalg, ease...",
				mode  = .Popup,
				width = 240,
			})
			uterms := widgets.search_terms(sr.query)
			im.Separator()
			for spec in cs.get_using_space_catalog(context.temp_allocator) {
				if !spec.hot_safe do continue
				if len(uterms) > 0 && !widgets.search_match(fmt.tprintf("%s %s", spec.label, spec.description), uterms) {
					continue
				}
				active := engine.vg_has_using_space(&_vs.graph, spec.id)
				if im.MenuItem(fmt.ctprintf("%s %s", active ? icons.ICON_MD_CHECK : " ", spec.label)) {
					vs_push_undo()
					prev_alloc := context.allocator
					context.allocator = _vs_alloc()
					engine.vg_toggle_using_space(&_vs.graph, spec.id)
					context.allocator = prev_alloc
					_vs.dirty_unbaked = true
					_sync_ide_blueprint_context()
				}
				widgets.tooltip(fmt.ctprintf("%s", spec.description))
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Simulate Input", icons.ICON_MD_GAMEPAD)) {
			im.TextDisabled("Fire Bound Input / Debug Event")
			im.Separator()
			for act in _merged_input_actions(context.temp_allocator) {
				if im.MenuItem(fmt.ctprintf("Fire Action: %s (Pressed)", act)) {
					engine.visual_script_fire_action_for_test(act, true)
				}
			}
			im.Separator()
			for kp in _DEBUG_KEY_PRESETS[:6] {
				if im.MenuItem(fmt.ctprintf("Fire [DEV] Key: %s", kp.label)) {
					engine.visual_script_fire_debug_key_for_test(int(kp.code), true)
				}
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Navigate / Usages", icons.ICON_MD_ROUTE)) {
			widgets.popup_header(icons.ICON_MD_ACCOUNT_TREE, "Graph Odin Nodes & Procedures", p.accent)
			any_g := false
			for &gn in _vs.graph.nodes {
				if gn.kind == .Odin_Function_Node {
					any_g = true
					u_cnt := _count_proc_usages_in_graph_and_code(gn.title)
					if im.MenuItem(fmt.ctprintf("%s %s [Node #%d] (%d usages)##nav_nd_%d", icons.ICON_MD_CODE, gn.title, gn.uid, u_cnt, gn.uid)) {
						_vs.view_mode = .Blueprint_Graph
						_focus_canvas_on_node(&gn)
					}
				} else if gn.kind == .Custom_Proc_Entry && gn.hot_proc_target != "" {
					any_g = true
					u_cnt := _count_proc_usages_in_graph_and_code(gn.hot_proc_target)
					if im.MenuItem(fmt.ctprintf("%s %s [SubGraph] (%d callers)##nav_sg_%d", icons.ICON_MD_DIAMOND, gn.hot_proc_target, u_cnt, gn.uid)) {
						_vs.view_mode = .Blueprint_Graph
						_navigate_to_subgraph(gn.hot_proc_target)
					}
				}
			}
			if !any_g {
				im.TextDisabled("  (No custom Odin nodes or procedures yet)")
			}
			im.Separator()
			widgets.popup_header(icons.ICON_MD_DESCRIPTION, "Zone 1 Odin Declarations (.bodin)", p.status_info)
			z1 := _current_bodin_zone1_in_ram(context.temp_allocator)
			syms := cs.extract_odin_outline_symbols(z1, context.temp_allocator)
			if len(syms) == 0 {
				im.TextDisabled("  (No declarations in Zone 1)")
			} else {
				for sy, si in syms {
					u_cnt := _count_proc_usages_in_graph_and_code(sy.name)
					if im.MenuItem(fmt.ctprintf("%s %s (Ln %d — %d refs)##nav_z1_%d", icons.ICON_MD_CODE, sy.name, sy.line, u_cnt, si)) {
						_jump_to_bodin_line(sy.line)
					}
				}
			}
			im.EndMenu()
		}

		if im.BeginMenu(fmt.ctprintf("%s Wire Style", icons.ICON_MD_MEDIATION)) {
			style_names := [5]cstring{"Smooth Bezier", "45° Electronic", "Electric (Arc)", "90° Orthogonal", "75° Electronic"}
			cur_ws := clamp(i32(nc.global_wire_style), 0, 4)
			for sn, sidx in style_names {
				if im.MenuItem(sn, "", i32(sidx) == cur_ws) {
					nc.set_global_wire_style(nc.Canvas_Wire_Style(sidx), true)
					_vs.canvas.wire_style = nc.global_wire_style
				}
			}
			im.EndMenu()
		}
		if im.MenuItem(fmt.ctprintf("%s Show Debug Node UIDs (#N)", icons.ICON_MD_TAG), "", _vs.show_debug_node_uids) {
			_vs.show_debug_node_uids = !_vs.show_debug_node_uids
		}

		im.Separator()
		if im.MenuItem(fmt.ctprintf("%s Open .bodin in Odin Micro-Studio", icons.ICON_MD_DESCRIPTION)) {
			target_open := _ensure_bodin_backed_without_clobbering()
			if target_open == "" || !os.exists(target_open) {
				target_open = _vs.last_baked_odin
			}
			if target_open != "" {
				cs.open_file_in_studio(target_open)
				wnd.open("odin_micro_studio")
			}
		}
		if !ram_dirty do im.BeginDisabled()
		if im.MenuItem(fmt.ctprintf("%s Revert Unsaved RAM Changes", icons.ICON_MD_REFRESH)) {
			_revert_ram_sandbox_from_disk()
		}
		if !ram_dirty do im.EndDisabled()
		if im.MenuItem(fmt.ctprintf("%s Code & Script IDE Settings...", icons.ICON_MD_SETTINGS)) {
			wnd.open_settings_tab("Code & Script IDE")
		}
		im.EndPopup()
	}

	// 7. Compact Live Status Badge + Loop Fuse Reset (details live in hover tooltip)
	_toolbar_wrap(120.0)
	has_tick := engine.vg_has_tick_event(&_vs.graph)
	st_col := p.status_success
	st_lbl: cstring
	if hot_st == .Compile_Failed || !_vs.last_compile_ok || _vs.compile_block_err != "" {
		st_col = p.status_error
		st_lbl = fmt.ctprintf("%s Failed", icons.ICON_MD_ERROR)
	} else if hot_st == .Rolled_Back {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Rolled Back", icons.ICON_MD_WARNING)
	} else if hot_st == .Schema_Changed {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Schema", icons.ICON_MD_WARNING)
	} else if hot_st == .Compiling {
		st_col = p.accent
		st_lbl = fmt.ctprintf("%s Compiling...", icons.ICON_MD_SYNC)
	} else if ram_dirty {
		st_col = p.status_warning
		st_lbl = fmt.ctprintf("%s Unsaved", icons.ICON_MD_CIRCLE)
	} else if hot_gen > 0 {
		st_col = p.status_success
		st_lbl = fmt.ctprintf("%s Gen #%d", icons.ICON_MD_CHECK, hot_gen)
	} else {
		st_col = p.status_success
		st_lbl = fmt.ctprintf("%s Synced", icons.ICON_MD_CHECK)
	}
	im.PushStyleColorImVec4(.Text, st_col)
	im.TextUnformatted(st_lbl)
	im.PopStyleColor()
	{
		cost_s := has_tick ? "Opt-In Tick Active" : "Event-Driven (0.00 ms Idle)"
		extra_s := _vs.compile_block_err != "" ? _vs.compile_block_err : (hot_stderr != "" ? hot_stderr : (hot_msg != "" ? hot_msg : (hot_gen > 0 ? fmt.tprintf("Swapped in %.0f ms", hot_ms) : "RAM matches `.bodin` on disk")))
		widgets.tooltip(fmt.ctprintf("%s\n%s", cost_s, extra_s))
	}

	// Debounced async layout/WIP-node cache flush for Pure `.odin` files (never touches source folder!)
	if _vs.pure_odin_mode && _vs.layout_cache_dirty && (im.GetTime() - _vs.layout_cache_dirty_since >= 0.60) {
		abs_cur := _vs_resolve_graph_path(_vs.graph_rel_path, context.temp_allocator)
		_sync_canvas_to_graph_comments(&_vs.graph)
		engine.vg_save_local_layout_cache_async(abs_cur, &_vs.graph, {_vs.canvas.pan.x, _vs.canvas.pan.y}, _vs.canvas.zoom, int(_vs.canvas.wire_style))
		_vs.layout_cache_dirty = false
	}

	if _vs.pure_odin_mode {
		im.SameLine(0, 6)
		im.TextColored(p.accent, "[Pure .odin]")
		widgets.tooltip("Editing pure `.odin` directly — no sibling `.bodin` is written; node positions, comment bubbles & loose WIP nodes cache asynchronously under `library/graph_layout/`.")
	}

	bb, ent := _active_debug_bb()
	if bb != nil && bb.loop_fuse_tripped_uid != 0 {
		im.SameLine()
		widgets.text_coloredf(p.status_error, "%s FUSE #%d", icons.ICON_MD_WARNING, bb.loop_fuse_tripped_uid)
		im.SameLine()
		if im.SmallButton("Reset Loop Fuse") {
			engine.visual_script_reset_loop_fuse(ent)
		}
	}
}

draw_runner_perf_and_fuse_status :: proc(
	g: ^engine.Visual_Graph,
	bb: ^engine.VG_Runtime_Blackboard,
	ent: engine.Transform_Handle,
	inline := false,
	reset_btn_id: cstring = "Reset Loop Fuse##bp_fuse",
) {
	p := thm.palette()
	has_tick := engine.vg_has_tick_event(g)
	if !has_tick {
		im.TextColored(p.status_success, "%s", fmt.ctprintf("%s Event-Driven (0.00 ms Idle)", icons.ICON_MD_BOLT))
	} else {
		im.TextColored(p.status_warning, "%s", fmt.ctprintf("%s Opt-In Tick Active", icons.ICON_MD_SYNC))
	}
	widgets.tooltip("Omitting `Event: On Tick` makes this graph 100% Event-Driven (`0.00 ns` per-frame CPU cost when idle)!")

	if inline {
		hot_st, _, _, hot_msg, hot_stderr := engine.hot_cartridge_status()
		if hot_st == .Compile_Failed {
			im.SameLine()
			im.TextColored(p.status_error, "%s", fmt.ctprintf("| %s Compile Failed", icons.ICON_MD_ERROR))
			err_tip := hot_stderr != "" ? hot_stderr : (hot_msg != "" ? hot_msg : "Hot-swap compilation failed")
			widgets.tooltip(fmt.ctprintf("%s", err_tip))
		} else if hot_st == .Rolled_Back {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s WolfGuard Rolled Back", icons.ICON_MD_WARNING))
			rb_tip := hot_stderr != "" ? fmt.tprintf("%s\n%s", hot_msg, hot_stderr) : hot_msg
			if rb_tip != "" do widgets.tooltip(fmt.ctprintf("%s", rb_tip))
		} else if hot_st == .Schema_Changed {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s Schema Changed (Relaunch)", icons.ICON_MD_WARNING))
			if hot_msg != "" do widgets.tooltip(fmt.ctprintf("%s", hot_msg))
		} else if hot_st == .Compiling {
			im.SameLine()
			im.TextColored(p.accent, "%s", fmt.ctprintf("| %s Compiling...", icons.ICON_MD_SYNC))
			if hot_msg != "" do widgets.tooltip(fmt.ctprintf("%s", hot_msg))
		} else if _vs.dirty_unbaked {
			im.SameLine()
			im.TextColored(p.status_warning, "%s", fmt.ctprintf("| %s Live Preview (F7 to Bake)", icons.ICON_MD_CIRCLE))
		} else if hot_st == .Swapped_OK && hot_msg != "" {
			im.SameLine()
			im.TextColored(p.status_success, "%s", fmt.ctprintf("| %s %s", icons.ICON_MD_CHECK, hot_msg))
		}
	}
	if bb != nil && bb.loop_fuse_tripped_uid != 0 {
		if inline do im.SameLine()
		widgets.text_coloredf(p.status_error, "%s%s Good job, you played yourself! LOOP FUSE TRIPPED (#%d)", inline ? "| " : "", icons.ICON_MD_WARNING, bb.loop_fuse_tripped_uid)
		im.SameLine()
		if im.SmallButton(reset_btn_id) {
			engine.visual_script_reset_loop_fuse(ent)
		}
	}
}
