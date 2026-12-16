package widgets

// Shared Async Package & Procedure Tree UI Widget (`Package_Catalog_Tree`).
//
// Used by BOTH Blueprint Studio's node picker and Odin Code Studio's Packages & Imports Drawer
// so text scripting and visual scripting share one package-grouped mental model:
//   - Zero UI-thread catalog scans: backed by an independent per-widget
//     `engine.Proc_Catalog_Grouped_Channel` double-buffer (no cross-panel ping-pong!).
//   - Zero allocations on idle frames: clones the published grouped snapshot only when
//     `(catalog_gen, grouped_seq, project_epoch)` actually advances.
//   - Instant project-switch hygiene: refuses stale snapshots the instant `project_epoch` bumps.
//   - 1-click Pin / Unpin (persisted off-thread to `<Project>/ProjectSettings/imports.json`).
//   - 1-click `+ New Library` scaffolder (`<Project>/lib/<name>/<name>.odin`).
//   - Never hides procedures: `.Text_Inline_Only` procs show an `[Odin Inline]` badge.

import "base:runtime"
import "core:fmt"
import "core:strings"
import im "haati:external/odin-imgui"
import icons "haati:editor/icons"
import thm "haati:editor/theme"
import engine "../../engine"

Package_Catalog_Tree_Mode :: enum u8 {
	Blueprint_Popup, // Compact menu-item rows that spawn `.Call_Proc` / inline `.Odin_Function_Node`
	Code_Drawer,     // Side-drawer rows with `+ import` action and call insertion into active `.odin` tab
}

Package_Catalog_Tree_Action_Kind :: enum u8 {
	None = 0,
	Select_Proc,
	Insert_Import,
	Created_Library,
	Toggled_Pin,
}

Package_Catalog_Tree_Action :: struct {
	kind:              Package_Catalog_Tree_Action_Kind,
	entry:             engine.Proc_Catalog_Entry,
	compat_pin:        int,
	import_path:       string,
	import_alias:      string,
	created_file_path: string,
	has_hovered_entry: bool,
	hovered_entry:     engine.Proc_Catalog_Entry,
}

Package_Catalog_Tree_Opts :: struct {
	id:                    string,
	mode:                  Package_Catalog_Tree_Mode,
	query:                 string,
	pin_filter:            engine.Proc_Catalog_Search_Filter,
	max_hits_per_pkg:      int,
	show_filter_chips:     bool,
	show_new_lib_button:   bool,
	expanded_by_default:   bool,
	show_engine_internals: bool,
}

Package_Catalog_Tree_State :: struct {
	channel:          engine.Proc_Catalog_Grouped_Channel,
	cached_view:      engine.Proc_Catalog_Grouped_View,
	cached_seq:       u64,
	cached_epoch:     u64,

	// Dispatched request signature (prevents duplicate async requests on steady frames)
	dispatched_once:    bool,
	dispatched_gen:     u64,
	dispatched_epoch:   u64,
	dispatched_mask:    bit_set[engine.Proc_Catalog_Source; u8],
	dispatched_pin_sig: u64,
	dispatched_max:     int,
	dispatched_query:   [128]u8,

	// User UI controls
	source_mask:        bit_set[engine.Proc_Catalog_Source; u8],
	new_lib_open:       bool,
	new_lib_focus_next: bool,
	new_lib_buf:        [64]u8,
	new_lib_err:        [160]u8,
}

@(private = "file")
_pct_c_str :: proc(buf: []u8) -> string {
	for b, i in buf {
		if b == 0 do return string(buf[:i])
	}
	return string(buf)
}

@(private = "file")
_pct_set_buf :: proc(buf: []u8, s: string) {
	if len(buf) == 0 do return
	n := min(len(s), len(buf) - 1)
	if n > 0 do copy(buf[:n], s[:n])
	buf[n] = 0
}

@(private = "file")
_pct_pin_filter_sig :: proc(f: engine.Proc_Catalog_Search_Filter) -> u64 {
	h: u64 = f.include_types_and_consts ? 1 : 0
	if !f.has_pin_filter do return h
	h = (h * 131 + u64(f.pin_type) + 17) * 31 + (f.drag_from_out ? 7 : 3) + (f.is_array ? 19 : 0)
	for i in 0 ..< len(f.custom_type) {
		h = h * 31 + u64(f.custom_type[i])
	}
	return h
}

// Safely cancels any in-flight grouped search on `st.channel`, waits for worker exit,
// and releases all heap allocations owned by `st` (0 leaks).
package_catalog_tree_destroy :: proc(st: ^Package_Catalog_Tree_State) {
	if st == nil do return
	engine.proc_catalog_grouped_channel_destroy(&st.channel)
	engine.proc_catalog_destroy_grouped_view(&st.cached_view, runtime.default_allocator())
	st.cached_seq       = 0
	st.cached_epoch     = 0
	st.dispatched_once  = false
	st.dispatched_gen   = 0
	st.dispatched_epoch = 0
	st.new_lib_open     = false
	st.new_lib_buf[0]   = 0
	st.new_lib_err[0]   = 0
}

// Synchronizes `st`'s local double-buffered `cached_view` with `st.channel` without blocking
// the UI thread. Dispatches a new async worker job ONLY when query, filter, catalog_gen, or
// project_epoch changed; clones the published buffer ONLY when a newer grouped_seq arrived.
// Returns `(dispatched_new_job, swapped_new_snapshot, searching, indexing)`.
package_catalog_tree_sync :: proc(
	st:               ^Package_Catalog_Tree_State,
	query:            string,
	pin_filter:       engine.Proc_Catalog_Search_Filter = {},
	max_hits_per_pkg: int = 24,
) -> (dispatched: bool, swapped: bool, searching: bool, indexing: bool) {
	if st == nil do return false, false, false, false

	live_gen, live_seq, live_epoch, srch, idx := engine.proc_catalog_grouped_channel_revision(&st.channel)
	searching = srch
	indexing  = idx

	// Immediately discard stale cached view if active project switched (`project_epoch` changed)
	if st.cached_seq != 0 && st.cached_epoch != live_epoch {
		engine.proc_catalog_destroy_grouped_view(&st.cached_view, runtime.default_allocator())
		st.cached_seq   = 0
		st.cached_epoch = live_epoch
	}

	eff_max := max_hits_per_pkg > 0 ? max_hits_per_pkg : 24
	eff_filter := pin_filter
	if st.source_mask != {} {
		eff_filter.source_mask = st.source_mask
	}
	pin_sig := _pct_pin_filter_sig(eff_filter)
	last_q  := _pct_c_str(st.dispatched_query[:])
	// Compare clipped query length cleanly on UTF-8 rune boundaries so long queries don't spuriously re-dispatch every frame
	q_clip  := utf8_safe_prefix(query, len(st.dispatched_query) - 1)

	need_dispatch := !st.dispatched_once ||
		q_clip != last_q ||
		eff_filter.source_mask != st.dispatched_mask ||
		pin_sig != st.dispatched_pin_sig ||
		eff_max != st.dispatched_max ||
		live_gen != st.dispatched_gen ||
		live_epoch != st.dispatched_epoch

	if need_dispatch {
		st.dispatched_once    = true
		st.dispatched_gen     = live_gen
		st.dispatched_epoch   = live_epoch
		st.dispatched_mask    = eff_filter.source_mask
		st.dispatched_pin_sig = pin_sig
		st.dispatched_max     = eff_max
		_pct_set_buf(st.dispatched_query[:], q_clip)
		_ = engine.proc_catalog_grouped_channel_request(&st.channel, query, eff_filter, eff_max)
		dispatched = true
		// Re-check revision in case worker already completed synchronously/instantly
		_, live_seq, live_epoch, searching, indexing = engine.proc_catalog_grouped_channel_revision(&st.channel)
	}

	if live_seq != 0 && (live_seq != st.cached_seq || live_epoch != st.cached_epoch) {
		fresh := engine.proc_catalog_grouped_channel_snapshot(&st.channel, runtime.default_allocator())
		if fresh.grouped_seq != 0 {
			engine.proc_catalog_destroy_grouped_view(&st.cached_view, runtime.default_allocator())
			st.cached_view  = fresh
			st.cached_seq   = fresh.grouped_seq
			st.cached_epoch = live_epoch
			swapped = true
		} else {
			engine.proc_catalog_destroy_grouped_view(&fresh, runtime.default_allocator())
		}
	}
	return
}

@(private = "file")
_pct_source_badge :: proc(src: engine.Proc_Catalog_Source) -> (label: string, col: im.Vec4) {
	p := thm.palette()
	switch src {
	case .Hot_API: return "hot",    thm.studio_pin_color(.Delegate)
	case .Engine:  return "engine", thm.studio_pin_color(.Entity)
	case .Plugin:  return "plugin", thm.studio_pin_color(.Vec3)
	case .Project: return "proj",   thm.studio_pin_color(.Bool)
	case .Stdlib:  return "odin",   p.accent
	}
	return "odin", p.text_muted
}

// Draws the shared Package & Procedure Tree UI (Origin -> Package Group -> Procedures),
// backed by `st`'s zero-stall double-buffered async channel.
// Any returned `Package_Catalog_Tree_Action` strings/entries are allocated in `context.temp_allocator`.
package_catalog_tree_draw :: proc(
	st:   ^Package_Catalog_Tree_State,
	opts: Package_Catalog_Tree_Opts,
) -> Package_Catalog_Tree_Action {
	if st == nil do return {}
	p := thm.palette()
	id_tag := opts.id != "" ? opts.id : "pkg_tree"
	q := strings.trim_space(opts.query)

	_, _, searching, indexing := package_catalog_tree_sync(st, q, opts.pin_filter, opts.max_hits_per_pkg)
	view := &st.cached_view

	action: Package_Catalog_Tree_Action

	// 1. Origin filter chips + `+ New Library` scaffold trigger
	HAATI_MASK   :: bit_set[engine.Proc_Catalog_Source; u8]{.Hot_API, .Engine, .Plugin}
	PROJECT_MASK :: bit_set[engine.Proc_Catalog_Source; u8]{.Project}
	ODIN_MASK    :: bit_set[engine.Proc_Catalog_Source; u8]{.Stdlib}

	if opts.show_filter_chips {
		_Chip :: struct {
			lbl:    cstring,
			mask:   bit_set[engine.Proc_Catalog_Source; u8],
			bkt:    int,
			accent: im.Vec4,
		}
		chips := [4]_Chip{
			{"All",     {},           -1,                                    p.accent},
			{"Project", PROJECT_MASK, int(engine.Proc_Catalog_Bucket.Project), thm.studio_pin_color(.Bool)},
			{"Haati",   HAATI_MASK,   int(engine.Proc_Catalog_Bucket.Haati),   thm.studio_pin_color(.Delegate)},
			{"Odin",    ODIN_MASK,    int(engine.Proc_Catalog_Bucket.Odin),    p.accent},
		}
		for ch, ci in chips {
			if ci > 0 do im.SameLine(0, 4)
			active := st.source_mask == ch.mask
			im.PushStyleColorImVec4(.Button, active ? thm.with_alpha(ch.accent, 0.36) : thm.with_alpha(p.text_muted, 0.14))
			pkg_cnt := ch.bkt >= 0 ? len(view.buckets[ch.bkt]) : view.total_packages
			btn_lbl := pkg_cnt > 0 \
				? fmt.ctprintf("%s (%d)##pct_chip_%s_%d", ch.lbl, pkg_cnt, id_tag, ci) \
				: fmt.ctprintf("%s##pct_chip_%s_%d", ch.lbl, id_tag, ci)
			if im.SmallButton(btn_lbl) {
				if active && ch.mask != {} {
					st.source_mask = {}
				} else {
					st.source_mask = ch.mask
				}
			}
			im.PopStyleColor()
		}
	}

	if opts.show_new_lib_button {
		if opts.show_filter_chips do im.SameLine(0, 6)
		im.PushStyleColorImVec4(.Button, thm.with_alpha(thm.studio_pin_color(.Bool), st.new_lib_open ? 0.34 : 0.18))
		if im.SmallButton(fmt.ctprintf("%s + Lib##pct_newlib_%s", icons.ICON_MD_ADD, id_tag)) {
			st.new_lib_open = !st.new_lib_open
			st.new_lib_focus_next = st.new_lib_open
			st.new_lib_err[0] = 0
		}
		im.PopStyleColor()
		tooltip("Create a new reusable project procedure library under `lib/<name>/` (auto-indexed across Blueprint Studio & Code Studio)")
	}

	if searching || indexing {
		im.SameLine(0, 6)
		im.TextDisabledUnformatted(indexing ? "(indexing...)" : "(searching...)")
	}

	// 2. Inline `+ New Procedure Library` bar (when toggled open)
	if opts.show_new_lib_button && st.new_lib_open {
		im.Spacing()
		if st.new_lib_focus_next {
			im.SetKeyboardFocusHere()
			st.new_lib_focus_next = false
		}
		im.SetNextItemWidth(max(im.GetContentRegionAvail().x - 76.0, 96.0))
		submit_lib := im.InputTextWithHint(
			fmt.ctprintf("##pct_newlib_in_%s", id_tag),
			"Library name (e.g. combat, utils)...",
			cstring(raw_data(st.new_lib_buf[:])),
			len(st.new_lib_buf),
			{.EnterReturnsTrue},
		)
		im.SameLine(0, 4)
		if im.SmallButton(fmt.ctprintf("Create##pct_newlib_go_%s", id_tag)) || submit_lib {
			raw_name := _pct_c_str(st.new_lib_buf[:])
			abs_f, imp_p, pkg_n, err_m, ok_lib := engine.proc_catalog_scaffold_library_package(raw_name, "", context.temp_allocator)
			if ok_lib {
				st.new_lib_open   = false
				st.new_lib_buf[0] = 0
				st.new_lib_err[0] = 0
				action = Package_Catalog_Tree_Action{
					kind              = .Created_Library,
					import_path       = imp_p,
					import_alias      = pkg_n,
					created_file_path = abs_f,
				}
			} else {
				_pct_set_buf(st.new_lib_err[:], err_m)
			}
		}
		err_s := _pct_c_str(st.new_lib_err[:])
		if err_s != "" {
			text_colored(p.status_error, err_s)
		}
		im.Separator()
	}

	if view.total_packages == 0 {
		if searching || indexing {
			im.TextDisabledUnformatted("Loading package catalog asynchronously...")
		} else if q != "" || opts.pin_filter.has_pin_filter {
			im.TextDisabledUnformatted("No matching procedures. Try a concept (e.g. 'int to string') or package prefix ('mem.').")
		} else {
			im.TextDisabledUnformatted("No packages indexed yet.")
		}
		return action
	}

	// 3. Render Origin Buckets -> Package Groups -> Procedures
	// Order: Project -> Haati -> Odin so user procedure libraries always come first!
	_Bucket_Spec :: struct {
		bucket:       engine.Proc_Catalog_Bucket,
		title:        cstring,
		tag:          string,
		accent:       im.Vec4,
		default_open: bool,
	}
	buckets := [3]_Bucket_Spec{
		{.Project, "Project Libraries & Scripts", "project", thm.studio_pin_color(.Bool),     true},
		{.Haati,   "Haati Engine & Hot API",      "haati",   thm.studio_pin_color(.Delegate), true},
		{.Odin,    "Odin Standard Library",       "odin",    p.accent,                        q != "" || st.source_mask == ODIN_MASK || opts.expanded_by_default},
	}

	for bspec in buckets {
		bi := int(bspec.bucket)
		groups := view.buckets[bi]
		if len(groups) == 0 do continue

		im.PushStyleColorImVec4(.Text, bspec.accent)
		b_open_def := bspec.default_open || opts.expanded_by_default || st.source_mask != {}
		im.SetNextItemOpen(b_open_def, q != "" ? .Always : .Appearing)
		bhdr := fmt.ctprintf("%s  (%d pkg)##pct_b_%s_%s", bspec.title, len(groups), id_tag, bspec.tag)
		b_open := im.TreeNodeEx(bhdr, {.SpanAvailWidth})
		im.PopStyleColor()

		if !b_open do continue
		defer im.TreePop()

		// Cap visible packages per bucket when query is empty to keep ImGui draw cost tiny,
		// while always allowing full search across all 400+ packages!
		max_pkgs := q != "" ? 64 : (st.source_mask != {} ? 64 : 24)
		show_pkgs := min(len(groups), max_pkgs)

		for gi in 0 ..< show_pkgs {
			grp := &groups[gi]

			// Compact inline Pin/Unpin button to the left of each package node
			pin_col := grp.is_pinned ? thm.studio_pin_color(.Float) : thm.with_alpha(p.text_muted, 0.45)
			im.PushStyleColorImVec4(.Button, {0, 0, 0, 0})
			im.PushStyleColorImVec4(.ButtonHovered, thm.with_alpha(pin_col, 0.22))
			im.PushStyleColorImVec4(.Text, pin_col)
			if im.SmallButton(fmt.ctprintf("%s##pct_pin_%s_%d_%d", icons.ICON_MD_PUSH_PIN, id_tag, bi, gi)) {
				next_pin := !grp.is_pinned
				_ = engine.proc_catalog_toggle_pin_package(grp.import_path, next_pin)
				if action.kind == .None {
					action = Package_Catalog_Tree_Action{
						kind         = .Toggled_Pin,
						import_path  = strings.clone(grp.import_path, context.temp_allocator),
						import_alias = strings.clone(grp.alias, context.temp_allocator),
					}
				}
			}
			im.PopStyleColor(3)
			if im.IsItemHovered() {
				tooltip(grp.is_pinned \
					? fmt.ctprintf("Pinned for this project (`ProjectSettings/imports.json`). Click to unpin %s.", grp.import_path) \
					: fmt.ctprintf("Pin %s to the top of autocomplete & package tree for this project.", grp.import_path))
			}
			im.SameLine(0, 2)

			if opts.mode == .Code_Drawer {
				im.PushStyleColorImVec4(.Button, thm.with_alpha(p.accent, 0.16))
				if im.SmallButton(fmt.ctprintf("+imp##pct_imp_%s_%d_%d", id_tag, bi, gi)) {
					if action.kind == .None {
						action = Package_Catalog_Tree_Action{
							kind         = .Insert_Import,
							import_path  = strings.clone(grp.import_path, context.temp_allocator),
							import_alias = strings.clone(grp.alias, context.temp_allocator),
						}
					}
				}
				im.PopStyleColor()
				if im.IsItemHovered() {
					tooltip(fmt.ctprintf("Insert `import %q` at top of active file", grp.import_path))
				}
				im.SameLine(0, 4)
			}

			// Package folder header
			tag_prefix := grp.is_library ? "[LIB] " : (grp.is_pinned ? "[PIN] " : "")
			pkg_open_def := (q != "" && gi < 4) || (q == "" && gi == 0 && (grp.is_library || grp.source == .Hot_API))
			im.SetNextItemOpen(pkg_open_def, q != "" ? .Always : .Appearing)
			pkg_lbl := fmt.ctprintf("%s%s %s  [%s] (%d)##pct_g_%s_%d_%d",
				tag_prefix,
				grp.source == .Plugin ? icons.ICON_MD_FOLDER_LINK : icons.ICON_MD_FOLDER,
				grp.alias != "" ? grp.alias : grp.package_name,
				grp.import_path,
				grp.total_in_pkg,
				id_tag, bi, gi)
			pkg_open := im.TreeNodeEx(pkg_lbl, {.SpanAvailWidth})
			if im.IsItemHovered() {
				if grp.concept_tags != "" {
					tooltip_delayed(fmt.ctprintf("%s (package %s)\n%d procedure(s)\nConcepts: %s", grp.import_path, grp.package_name, grp.total_in_pkg, grp.concept_tags))
				} else {
					tooltip_delayed(fmt.ctprintf("%s (package %s)\n%d procedure(s)", grp.import_path, grp.package_name, grp.total_in_pkg))
				}
			}

			if !pkg_open do continue
			defer im.TreePop()

			focus_list_begin()
			for hi in 0 ..< len(grp.hits) {
				h := &grp.hits[hi]
				e := &h.entry
				if opts.mode == .Blueprint_Popup {
					if engine.proc_catalog_is_legacy_bp_hidden(e.import_path, e.name, q) do continue
					if !opts.show_engine_internals && engine.proc_catalog_is_engine_internal_bp(e^) do continue
				}
				badge, scol := _pct_source_badge(e.source)
				is_inline := e.graph_compat == .Text_Inline_Only

				disp := e.import_alias != "" ? fmt.tprintf("%s.%s", e.import_alias, e.name) : e.name
				pure_tag := e.is_pure ? " (pure)" : ""
				compat_note := is_inline \
					? "\n[Odin Inline: polymorphic/varargs — spawns pre-wired inline Odin node in graphs]" \
					: ""
				api_note := engine.proc_catalog_input_api_tooltip_note(e^)
				tip := e.doc != "" \
					? fmt.tprintf("%s\n[%s:%d]%s%s\n\n%s", e.sig, e.rel_file, e.line, compat_note, api_note, e.doc) \
					: fmt.tprintf("%s\n[%s:%d]%s%s", e.sig, e.rel_file, e.line, compat_note, api_note)

				row_res := focus_list_row(Focus_List_Row_Opts{
					id           = fmt.ctprintf("##pct_h_%s_%d_%d_%d", id_tag, bi, gi, hi),
					label        = fmt.tprintf("%s%s", disp, pure_tag),
					icon         = is_inline ? icons.ICON_MD_CODE : icons.ICON_MD_FUNCTIONS,
					badge_text   = is_inline ? "inline" : badge,
					badge_color  = is_inline ? thm.studio_pin_color(.String) : scol,
					accent_color = is_inline ? thm.studio_pin_color(.String) : scol,
					compact      = true,
					tooltip_doc  = tip,
				})

				if row_res.hovered && !action.has_hovered_entry {
					action.has_hovered_entry = true
					action.hovered_entry     = engine.proc_catalog_clone_entry(e^, context.temp_allocator)
				}
				if row_res.clicked && action.kind == .None {
					// O(1) deep-clone into temp_allocator (zero RW-lock scan) so caller stays safe if `cached_view` swaps
					action.kind         = .Select_Proc
					action.entry        = engine.proc_catalog_clone_entry(e^, context.temp_allocator)
					action.compat_pin   = h.compat_pin
					action.import_path  = strings.clone(e.import_path, context.temp_allocator)
					action.import_alias = strings.clone(e.import_alias, context.temp_allocator)
				}
			}
			focus_list_end()
			if grp.total_in_pkg > len(grp.hits) {
				im.TextDisabledUnformatted(fmt.ctprintf("  ... +%d more (type '%s.' to narrow)", grp.total_in_pkg - len(grp.hits), grp.alias))
			}
		}
		if len(groups) > show_pkgs {
			im.TextDisabledUnformatted(fmt.ctprintf("  ... +%d more packages (type a package or concept to filter)", len(groups) - show_pkgs))
		}
	}

	return action
}
