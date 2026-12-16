package visual_script

// =============================================================================
// INLINE ODIN TYPE PARSER & LIVE AUTOCOMPLETE (`vs_type_autocomplete.odin`)
// =============================================================================
// Replaces closed hardcoded Type / Container dropdowns across Structs & Fields,
// Self-State Variables, and Details Inspector with a freeform Odin type input
// backed by local script declarations (`struct`, `enum`, `bit_field`, `bit_set`),
// full Odin primitives (incl. GPU `f16`, `u128`, pointers, vectors, matrices),
// container prefixes (`[]`, `[dynamic]`, `[N]`, `[<=N]`, `^`), and live
// `Proc_Catalog` package types (`engine.*`, `hot.*`, `csg.*`, `move.*`, etc.).

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import im "haati:external/odin-imgui"
import "haati:engine"
import hot "haati:engine/hot_api"
import thm "haati:editor/theme"
import "haati:editor/widgets"

VS_Type_Sugg_Kind :: enum u8 {
	Local_Struct = 0,
	Local_Enum,
	Local_BitSet,
	Local_BitField,
	Primitive,
	GPU_Scalar,
	Vector_Math,
	Engine_Core,
	Catalog_Type,
	Container_Prefix,
}

VS_Type_Suggestion :: struct {
	insert_text: string,
	badge:       string,
	hint:        string,
	kind:        VS_Type_Sugg_Kind,
	pin_type:    hot.Hot_Pin_Type,
	is_prefix:   bool, // true for `[]`, `[dynamic]`, `^`, `bit_set[` -> keep editing element type
	score:       int,
}

// Splits leading Odin container/pointer prefixes (`[]`, `[dynamic]`, `[<=N]`, `[N]`, `^`, `[^]`)
// while preserving fixed-size math vector types (`[2]f32`, `[3]f32`, `[4]f32`, `[3]u8`) intact.
vs_split_type_prefix :: proc(raw: string) -> (prefix, elem: string) {
	t := strings.trim_space(raw)
	if t == "" do return "", ""
	if t == "[2]f32" || t == "[3]f32" || t == "[4]f32" || t == "[3]u8" ||
	   t == "[2]i32" || t == "[3]i32" || t == "[4]i32" {
		return "", t
	}
	i := 0
	for i < len(t) {
		rest := t[i:]
		if strings.has_prefix(rest, "[dynamic]") {
			i += len("[dynamic]")
			continue
		}
		if strings.has_prefix(rest, "[]") {
			i += 2
			continue
		}
		if strings.has_prefix(rest, "[^]") {
			i += 3
			continue
		}
		if strings.has_prefix(rest, "^") {
			i += 1
			continue
		}
		if strings.has_prefix(rest, "[<=") {
			if rb := strings.index_byte(rest, ']'); rb > 3 {
				i += rb + 1
				continue
			}
			break
		}
		if strings.has_prefix(rest, "[") {
			if rb := strings.index_byte(rest, ']'); rb > 1 {
				if _, ok_n := strconv.parse_int(strings.trim_space(rest[1:rb])); ok_n {
					// Keep `[2]f32` / `[3]f32` / `[4]f32` / `[3]u8` intact when right at the leaf
					if rest == "[2]f32" || rest == "[3]f32" || rest == "[4]f32" || rest == "[3]u8" ||
					   rest == "[2]i32" || rest == "[3]i32" || rest == "[4]i32" {
						break
					}
					i += rb + 1
					continue
				}
			}
			break
		}
		break
	}
	return t[:i], strings.trim_space(t[i:])
}

// Parses ANY freeform Odin type expression (`f16`, `[3]f32`, `[dynamic]Damage_Info`,
// `^TestMarker`, `bit_set[MyFlags; u8]`, `[8]f16`, `engine.Color`, etc.) into graph
// pin metadata + canonical Odin type text without discarding user types.
vs_parse_odin_type_expr :: proc(
	raw_type: string,
	g:        ^engine.Visual_Graph,
	allocator := context.temp_allocator,
) -> (
	pt:        hot.Hot_Pin_Type,
	ck:        engine.VG_Container_Kind,
	flen:      i32,
	custom:    string,
	canonical: string,
) {
	raw_t := strings.trim_space(raw_type)
	if raw_t == "" do raw_t = "f32"

	ck = .Single
	flen = 0
	elem_t := raw_t
	canon_out := raw_t

	is_builtin_vec := raw_t == "[2]f32" || raw_t == "[3]f32" || raw_t == "[4]f32" || raw_t == "[3]u8"
	if !is_builtin_vec {
		if strings.has_prefix(raw_t, "[]") {
			ck = .Slice
			elem_t = strings.trim_space(raw_t[2:])
		} else if strings.has_prefix(raw_t, "[dynamic]") {
			ck = .Dynamic_Array
			elem_t = strings.trim_space(raw_t[len("[dynamic]"):])
		} else if strings.has_prefix(raw_t, "[<=") {
			if rb := strings.index_byte(raw_t, ']'); rb > 3 {
				if n_val, ok_n := strconv.parse_int(strings.trim_space(raw_t[3:rb])); ok_n && n_val > 0 {
					ck = .Bounded_Array
					flen = i32(clamp(n_val, 1, 4096))
					elem_t = strings.trim_space(raw_t[rb + 1:])
					canon_out = fmt.tprintf("[%d]%s", flen, elem_t)
				}
			}
		} else if strings.has_prefix(raw_t, "[") {
			if rb := strings.index_byte(raw_t, ']'); rb > 1 {
				if n_val, ok_n := strconv.parse_int(strings.trim_space(raw_t[1:rb])); ok_n && n_val > 0 {
					after := strings.trim_space(raw_t[rb + 1:])
					// Preserve nested matrix/2D arrays like `[4][4]f32` verbatim as `.Single`
					if after != "" && after[0] != '[' {
						ck = .Fixed_Array
						flen = i32(clamp(n_val, 1, 4096))
						elem_t = after
					}
				}
			}
		}
	}

	if elem_t == "" do elem_t = "f32"
	pt_m, cust_m, _ := _map_odin_type_str_to_pin(elem_t, g)
	return pt_m, ck, flen, strings.clone(cust_m, allocator), strings.clone(canon_out, allocator)
}

@(private = "file")
_type_match_score :: proc(query_lo, cand: string) -> (score: int, ok: bool) {
	if query_lo == "" do return 10, true
	cand_lo := strings.to_lower(cand, context.temp_allocator)
	if cand_lo == query_lo do return 1000, true
	if strings.has_prefix(cand_lo, query_lo) do return 600 - len(cand), true
	if idx := strings.index(cand_lo, query_lo); idx >= 0 do return 300 - idx * 4 - len(cand), true
	// Subsequence match (e.g. `tm` -> `TestMarker`)
	qi := 0
	for ci in 0 ..< len(cand_lo) {
		if cand_lo[ci] == query_lo[qi] {
			qi += 1
			if qi == len(query_lo) do return 120 - len(cand), true
		}
	}
	return 0, false
}

// Builds ranked Odin type autocomplete suggestions for `raw_input` combining local script
// types (`struct`/`enum`/`bit_set`/`bit_field`), full Odin primitives (incl. `f16`),
// containers, and live `Proc_Catalog` package types.
vs_collect_odin_type_suggestions :: proc(
	g:         ^engine.Visual_Graph,
	raw_input: string,
	max_items: int = 14,
	allocator := context.temp_allocator,
) -> []VS_Type_Suggestion {
	prefix, elem_q := vs_split_type_prefix(raw_input)
	q_lo := strings.to_lower(elem_q, context.temp_allocator)

	out := make([dynamic]VS_Type_Suggestion, 0, 32, allocator)
	seen := make(map[string]bool, 48, context.temp_allocator)

	_push :: proc(
		out:       ^[dynamic]VS_Type_Suggestion,
		seen:      ^map[string]bool,
		prefix:    string,
		q_lo:      string,
		cand:      string,
		badge:     string,
		hint:      string,
		kind:      VS_Type_Sugg_Kind,
		pt:        hot.Hot_Pin_Type,
		bonus:     int,
		is_prefix: bool,
		alloc:     runtime.Allocator,
	) {
		if cand == "" do return
		sc, matched := _type_match_score(q_lo, cand)
		if !matched do return
		full_ins := (prefix != "" && !is_prefix) ? strings.concatenate({prefix, cand}, alloc) : strings.clone(cand, alloc)
		if seen^[full_ins] do return
		seen^[full_ins] = true
		append(out, VS_Type_Suggestion{
			insert_text = full_ins,
			badge       = badge,
			hint        = hint,
			kind        = kind,
			pin_type    = pt,
			is_prefix   = is_prefix,
			score       = sc + bonus,
		})
	}

	// 1. Local script declarations (highest priority — always discoverable!)
	if g != nil {
		for st in g.structs {
			_push(&out, &seen, prefix, q_lo, st.name, "struct", "Local Odin struct", .Local_Struct, .Struct_Val, 260, false, allocator)
		}
		for bf in g.bit_fields {
			_push(&out, &seen, prefix, q_lo, bf.name, "bit_field", fmt.tprintf("Packed bit_field %s", bf.backing_type), .Local_BitField, .Struct_Val, 255, false, allocator)
		}
		for en in g.enums {
			_push(&out, &seen, prefix, q_lo, en.name, "enum", "Local Odin enum", .Local_Enum, .Enum_U8, 250, false, allocator)
			bs_txt := en.has_bitset && en.bitset_name != "" ? en.bitset_name : fmt.tprintf("bit_set[%s]", en.name)
			_push(&out, &seen, prefix, q_lo, bs_txt, "bit_set", "Bitmask flags for enum", .Local_BitSet, .BitSet_U8, 235, false, allocator)
		}
	}

	// 2. Full Odin primitives, GPU scalars (`f16`), math vectors, and Haati core handles
	_Builtin :: struct { name, badge, hint: string, kind: VS_Type_Sugg_Kind, pt: hot.Hot_Pin_Type, bonus: int }
	builtins := [?]_Builtin{
		{"f32",                  "prim",   "32-bit float",                          .Primitive,   .Float,        220},
		{"f64",                  "prim",   "64-bit double float",                   .Primitive,   .F64,          185},
		{"f16",                  "gpu",    "16-bit half float (GPU compute / pack)",.GPU_Scalar,  .Float,        205},
		{"i32",                  "prim",   "32-bit signed integer",                 .Primitive,   .Int,          215},
		{"int",                  "prim",   "Platform signed integer",               .Primitive,   .Int64,        200},
		{"i64",                  "prim",   "64-bit signed integer",                 .Primitive,   .Int64,        175},
		{"i16",                  "prim",   "16-bit signed integer",                 .Primitive,   .I16,          165},
		{"i8",                   "prim",   "8-bit signed integer",                  .Primitive,   .I8,           160},
		{"u32",                  "prim",   "32-bit unsigned integer",               .Primitive,   .U32,          200},
		{"u64",                  "prim",   "64-bit unsigned integer",               .Primitive,   .U64,          175},
		{"u16",                  "prim",   "16-bit unsigned integer",               .Primitive,   .U16,          170},
		{"u8",                   "prim",   "8-bit unsigned byte",                   .Primitive,   .U8,           195},
		{"uint",                 "prim",   "Platform unsigned integer",             .Primitive,   .U64,          155},
		{"byte",                 "prim",   "Alias for u8",                          .Primitive,   .U8,           150},
		{"uintptr",              "prim",   "Pointer-sized unsigned integer",        .Primitive,   .U64,          140},
		{"bool",                 "prim",   "Boolean (true / false)",                .Primitive,   .Bool,         218},
		{"b32",                  "gpu",    "32-bit boolean (GPU / C ABI)",          .GPU_Scalar,  .Bool,         145},
		{"string",               "prim",   "UTF-8 string slice",                    .Primitive,   .String,       210},
		{"cstring",              "prim",   "Null-terminated C string",              .Primitive,   .String,       145},
		{"rune",                 "prim",   "Unicode code point (i32)",              .Primitive,   .Int,          130},
		{"rawptr",               "ptr",    "Untyped memory pointer",                .Primitive,   .Raw_Ptr,      160},
		{"[2]f32",               "vec",    "2D float vector",                       .Vector_Math, .Vec2,         208},
		{"[3]f32",               "vec",    "3D float vector / position",            .Vector_Math, .Vec3,         216},
		{"[4]f32",               "vec",    "4D float vector / RGBA color",          .Vector_Math, .Vec4,         206},
		{"[3]u8",                "vec",    "Compact 3-byte RGB color",              .Vector_Math, .Vec3,         165},
		{"[2]i32",               "vec",    "2D integer grid coordinate",            .Vector_Math, .Vec2,         150},
		{"[3]i32",               "vec",    "3D voxel / grid coordinate",            .Vector_Math, .Vec3,         150},
		{"[4]i32",               "vec",    "4D integer vector",                     .Vector_Math, .Vec4,         140},
		{"quaternion128",        "vec",    "3D unit rotation quaternion",           .Vector_Math, .Vec4,         180},
		{"matrix[4, 4]f32",      "vec",    "4x4 float transform matrix",            .Vector_Math, .Struct_Val,   170},
		{"hot.Hot_Entity",       "engine", "Scene entity handle",                   .Engine_Core, .Entity,       195},
		{"engine.Gameplay_Tag",  "engine", "Hierarchical gameplay tag (u32)",       .Engine_Core, .Gameplay_Tag, 190},
		{"engine.Asset_GUID",    "engine", "128-bit asset GUID reference",          .Engine_Core, .Asset,        188},
		{"engine.Transform_Handle", "engine", "Entity transform pool handle",       .Engine_Core, .Entity,       175},
		{"f16le",                "gpu",    "Little-endian 16-bit half float",       .GPU_Scalar,  .Float,        135},
		{"i128",                 "prim",   "128-bit signed integer",                .Primitive,   .Int64,        120},
		{"u128",                 "prim",   "128-bit unsigned integer",              .Primitive,   .U64,          120},
	}
	for b in builtins {
		_push(&out, &seen, prefix, q_lo, b.name, b.badge, b.hint, b.kind, b.pt, b.bonus, false, allocator)
	}

	// 3. Container / modifier prefixes (when no prefix typed yet, or user started typing `[`/`^`/`bit`)
	if prefix == "" || elem_q == "" {
		_Pref :: struct { text, badge, hint: string, bonus: int }
		prefs := [?]_Pref{
			{"[]",        "slice",   "Slice view ([]T)",                  172},
			{"[dynamic]", "dyn[]",   "Growable dynamic array ([dynamic]T)", 170},
			{"[8]",       "fixed",   "Fixed stack array ([N]T)",          158},
			{"[<=8]",     "bound",   "Bounded stack array ([<=N]T)",      152},
			{"^",         "ptr",     "Typed pointer (^T)",                168},
			{"bit_set[",  "flags",   "Bitmask set (bit_set[Enum; u8])",   156},
		}
		raw_lo := strings.to_lower(strings.trim_space(raw_input), context.temp_allocator)
		for pf in prefs {
			full_p := prefix != "" ? strings.concatenate({prefix, pf.text}, context.temp_allocator) : pf.text
			_push(&out, &seen, "", raw_lo, full_p, pf.badge, pf.hint, .Container_Prefix, .Struct_Val, pf.bonus, true, allocator)
		}
	}

	// 4. Live `Proc_Catalog` types (package-qualified like `engine.Tra` or bare >= 2 chars like `Light`)
	pkg_alias := ""
	sym_q     := elem_q
	if dot := strings.index_byte(elem_q, '.'); dot > 0 {
		pkg_alias = elem_q[:dot]
		sym_q     = elem_q[dot + 1:]
	}
	if pkg_alias != "" || len(sym_q) >= 2 {
		cat_hits := engine.proc_catalog_query_ac_types(sym_q, pkg_alias, 24, context.temp_allocator)
		for ch in cat_hits {
			qual := ch.alias != "" ? fmt.tprintf("%s.%s", ch.alias, ch.name) : ch.name
			bdg  := ch.kind == .Enum ? "enum" : (ch.kind == .Type_Alias ? "alias" : "struct")
			pt_c := ch.kind == .Enum ? hot.Hot_Pin_Type.Enum_U8 : hot.Hot_Pin_Type.Struct_Val
			_push(&out, &seen, prefix, q_lo, qual, bdg, ch.import_path, .Catalog_Type, pt_c, 195, false, allocator)
		}
	}

	// Insertion-sort descending by score (small slice <= 64 items)
	for i := 1; i < len(out); i += 1 {
		key := out[i]
		j := i - 1
		for j >= 0 && out[j].score < key.score {
			out[j + 1] = out[j]
			j -= 1
		}
		out[j + 1] = key
	}

	lim := clamp(max_items, 1, 24)
	if len(out) > lim {
		resize(&out, lim)
	}
	return out[:]
}

@(private = "file")
_Type_AC_State :: struct {
	active_id:      im.ID,
	refocus_id:     im.ID,
	sel_idx:        int,
	hovering_popup: bool,
	last_query_hash: u64,
}

@(private = "file")
_type_ac: _Type_AC_State

@(private = "file")
_type_ac_fnv1a :: proc(s: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	return h
}

@(private = "file")
_type_ac_cursor_end_cb :: proc "c" (data: ^im.InputTextCallbackData) -> i32 {
	if data != nil {
		data.SelectionStart = data.BufTextLen
		data.SelectionEnd   = data.BufTextLen
		data.CursorPos      = data.BufTextLen
	}
	return 0
}

// Renders a sleek Odin type input field with a color-coded type accent strip and a
// non-focus-stealing JetBrains-style autocomplete popup directly underneath.
// Returns:
//   - `committed`: true when the user pressed Enter, accepted a complete suggestion, or finished editing
//   - `changed`:   true whenever `buf` text mutated this frame
vs_draw_odin_type_autocomplete :: proc(
	id:    cstring,
	buf:   []byte,
	g:     ^engine.Visual_Graph,
	width: f32,
	hint:  cstring = "f32",
) -> (committed: bool, changed: bool) {
	p := thm.palette()
	item_id := im.GetID(id)

	// Peek parsed type color for subtle left accent bar
	cur_txt := strings.trim_space(widgets.buf_str(buf))
	pt_now, _, _, _, _ := vs_parse_odin_type_expr(cur_txt != "" ? cur_txt : "f32", g, context.temp_allocator)
	accent_col := thm.studio_pin_color(pt_now)

	is_refocus := (_type_ac.refocus_id == item_id)
	if is_refocus {
		im.SetKeyboardFocusHere()
		_type_ac.refocus_id = 0
	}

	flags := im.InputTextFlags{.EnterReturnsTrue}
	cb: im.InputTextCallback = nil
	if is_refocus {
		flags += {.CallbackAlways}
		cb = _type_ac_cursor_end_cb
	}

	im.PushStyleVarImVec2(.FramePadding, {thm.px(7.0), thm.px(3.5)})
	im.SetNextItemWidth(width)
	enter_pressed := im.InputTextWithHint(id, hint, cstring(raw_data(buf)), len(buf), flags, cb)
	im.PopStyleVar()

	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	if dl := im.GetWindowDrawList(); dl != nil {
		bar_w := max(thm.px(2.5), 2.0)
		im.DrawList_AddRectFilled(dl, {rmin.x + 1.0, rmin.y + 2.0}, {rmin.x + 1.0 + bar_w, rmax.y - 2.0}, im.GetColorU32ImVec4(accent_col), 1.0)
	}

	is_active := im.IsItemActive()
	deactivated_edit := im.IsItemDeactivatedAfterEdit()
	if is_active {
		if _type_ac.active_id != item_id {
			_type_ac.active_id = item_id
			_type_ac.sel_idx = 0
		}
		changed = im.IsItemEdited()
	}

	show_popup := (_type_ac.active_id == item_id) && (is_active || _type_ac.hovering_popup)
	if !show_popup {
		if _type_ac.active_id == item_id {
			_type_ac.active_id = 0
			_type_ac.hovering_popup = false
		}
		return enter_pressed || deactivated_edit, changed
	}

	cur_now := widgets.buf_str(buf)
	qh := _type_ac_fnv1a(cur_now)
	if qh != _type_ac.last_query_hash {
		_type_ac.last_query_hash = qh
		_type_ac.sel_idx = 0
	}

	suggs := vs_collect_odin_type_suggestions(g, cur_now, 12, context.temp_allocator)
	if len(suggs) == 0 {
		_type_ac.hovering_popup = false
		return enter_pressed || deactivated_edit, changed
	}
	if _type_ac.sel_idx >= len(suggs) do _type_ac.sel_idx = 0
	if _type_ac.sel_idx < 0 do _type_ac.sel_idx = len(suggs) - 1

	accept_idx := -1
	if is_active {
		if im.IsKeyPressed(.DownArrow, true) {
			_type_ac.sel_idx = (_type_ac.sel_idx + 1) % len(suggs)
		} else if im.IsKeyPressed(.UpArrow, true) {
			_type_ac.sel_idx = (_type_ac.sel_idx + len(suggs) - 1) % len(suggs)
		} else if im.IsKeyPressed(.Escape, false) {
			_type_ac.active_id = 0
			_type_ac.hovering_popup = false
			return false, changed
		} else if im.IsKeyPressed(.Tab, false) {
			accept_idx = _type_ac.sel_idx
		}
	}

	// Anchor floating popup neatly below (or above if near bottom edge) the input box
	pop_w := max(rmax.x - rmin.x, thm.px(236.0))
	row_h := im.GetTextLineHeightWithSpacing() + thm.px(4.0)
	pop_h := min(f32(len(suggs)) * row_h + thm.px(24.0), thm.px(240.0))
	pop_pos := im.Vec2{rmin.x, rmax.y + thm.px(2.0)}
	if vp := im.GetWindowViewport(); vp != nil {
		if pop_pos.y + pop_h > vp.WorkPos.y + vp.WorkSize.y {
			pop_pos.y = max(vp.WorkPos.y + 4.0, rmin.y - pop_h - thm.px(2.0))
		}
		if pop_pos.x + pop_w > vp.WorkPos.x + vp.WorkSize.x {
			pop_pos.x = max(vp.WorkPos.x + 4.0, vp.WorkPos.x + vp.WorkSize.x - pop_w - 4.0)
		}
		im.SetNextWindowViewport(vp.ID_)
	}

	im.SetNextWindowPos(pop_pos, .Always)
	im.SetNextWindowSize({pop_w, pop_h}, .Always)
	im.PushStyleColorImVec4(.WindowBg, p.bg_elevated)
	im.PushStyleColorImVec4(.Border, thm.with_alpha(p.accent, 0.70))
	im.PushStyleVar(.WindowRounding, thm.px(6.0))
	im.PushStyleVar(.WindowBorderSize, 1.0)
	im.PushStyleVarImVec2(.WindowPadding, {thm.px(6.0), thm.px(5.0)})
	pop_flags := im.WindowFlags{.NoTitleBar, .NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoFocusOnAppearing, .NoNavFocus, .NoDocking}
	pop_hov := false
	if im.Begin(fmt.ctprintf("##vs_type_ac_pop_%u", u32(item_id)), nil, pop_flags) {
		pop_hov = im.IsWindowHovered(im.HoveredFlags_ChildWindows | im.HoveredFlags_AllowWhenBlockedByActiveItem)
		// Footer hint at top for zero-guess discovery
		im.TextDisabled("Tab / Click to complete · Enter to apply")
		im.Separator()
		if im.BeginChild("##vs_type_ac_scroll", {0, 0}) {
			for sg, si in suggs {
				is_sel := (si == _type_ac.sel_idx)
				sg_col := thm.studio_pin_color(sg.pin_type)
				if sg.kind == .GPU_Scalar {
					sg_col = p.accent
				} else if sg.kind == .Container_Prefix {
					sg_col = p.text_secondary
				}
				im.PushIDInt(i32(si))
				row_min := im.GetCursorScreenPos()
				row_w   := max(im.GetContentRegionAvail().x, thm.px(120.0))
				im.PushStyleColorImVec4(.Header, thm.with_alpha(p.accent, 0.24))
				im.PushStyleColorImVec4(.HeaderHovered, thm.with_alpha(p.accent, 0.16))
				clicked := im.Selectable(fmt.ctprintf("##ac_row_%d", si), is_sel, {.AllowOverlap}, {row_w, row_h - thm.px(2.0)})
				im.PopStyleColor(2)
				if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem) {
					_type_ac.sel_idx = si
					if im.IsMouseClicked(.Left) {
						accept_idx = si
					}
				}
				if clicked {
					accept_idx = si
				}
				if rdl := im.GetWindowDrawList(); rdl != nil {
					ty := row_min.y + (row_h - thm.px(2.0) - im.GetTextLineHeight()) * 0.5
					// Kind dot + Odin type name
					im.DrawList_AddCircleFilled(rdl, {row_min.x + thm.px(6.0), row_min.y + (row_h - thm.px(2.0)) * 0.5}, thm.px(3.0), im.GetColorU32ImVec4(sg_col))
					name_cs := fmt.ctprintf("%s", sg.insert_text)
					im.DrawList_AddText(rdl, {row_min.x + thm.px(14.0), ty}, im.GetColorU32ImVec4(p.text_primary), name_cs)
					// Right-aligned kind pill (`struct`, `enum`, `gpu`, `prim`, `vec`, `slice`)
					bdg_cs := fmt.ctprintf("%s", sg.badge)
					bsz := im.CalcTextSize(bdg_cs)
					bx := row_min.x + row_w - bsz.x - thm.px(8.0)
					im.DrawList_AddRectFilled(rdl, {bx - thm.px(4.0), ty - 1.0}, {bx + bsz.x + thm.px(4.0), ty + bsz.y + 1.0}, im.GetColorU32ImVec4(thm.with_alpha(sg_col, 0.18)), thm.px(3.0))
					im.DrawList_AddText(rdl, {bx, ty}, im.GetColorU32ImVec4(sg_col), bdg_cs)
				}
				if im.IsItemHovered(im.HoveredFlags_AllowWhenBlockedByActiveItem) && sg.hint != "" {
					widgets.tooltip(fmt.ctprintf("%s — %s", sg.insert_text, sg.hint))
				}
				im.PopID()
			}
		}
		im.EndChild()
	}
	im.End()
	im.PopStyleVar(3)
	im.PopStyleColor(2)
	_type_ac.hovering_popup = pop_hov

	if accept_idx >= 0 && accept_idx < len(suggs) {
		chosen := suggs[accept_idx]
		widgets.buf_set(buf, chosen.insert_text)
		changed = true
		im.ClearActiveID()
		if chosen.is_prefix {
			// Accepted a container/pointer prefix (`[]`, `[dynamic]`, `^`): keep focus at end so user types element type next!
			_type_ac.refocus_id = item_id
			_type_ac.active_id  = item_id
			_type_ac.sel_idx    = 0
			return false, true
		}
		_type_ac.active_id = 0
		_type_ac.hovering_popup = false
		return true, true
	}

	if enter_pressed {
		_type_ac.active_id = 0
		_type_ac.hovering_popup = false
		return true, changed
	}
	if deactivated_edit && !pop_hov {
		_type_ac.active_id = 0
		_type_ac.hovering_popup = false
		return true, changed
	}
	return false, changed
}
