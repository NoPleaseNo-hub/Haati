package code_studio

// =============================================================================
// ODIN INTELLISENSE, INLAY HINTS, OCCURRENCES & TICKS (`code_intel.odin`)
// =============================================================================
// Upgrades Code Studio to full Odin / OLS parity:
//   - Chained dot-member + `using` embedded struct + proc return-type inference
//   - Implicit `.Enum` completion across calls, switches, assignments, struct lits
//   - Overload switcher collection for signature help
//   - Odin `#directives` & backtick struct-tag completion
//   - Background-cached EOL inferred-type Inlay Hints (pixel-exact caret safe!)
//   - Tokenized Symbol Occurrence Highlighting (Read blue / Write amber)
//   - Right-edge Scrollbar Diagnostic, Search, Inspection & Occurrence Ticks

import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"
import intel "haati:editor/odin_intel"
import thm "haati:editor/theme"
import "haati:engine"
import im "haati:external/odin-imgui"

Symbol_Occurrence :: struct {
	line:      int,
	col_start: int,
	col_end:   int,
	is_write:  bool,
}

_ODIN_DIRECTIVE_SUGGESTIONS := [?][3]string{
	{"#force_inline",    "force_inline",    "Force inline expansion at call sites"},
	{"#partial",         "partial",         "Allow non-exhaustive switch over enum/union"},
	{"#bounds_check",    "bounds_check",    "Enable bounds checking in scope"},
	{"#no_bounds_check", "no_bounds_check", "Disable bounds checking in scope"},
	{"#assert",          "assert(",         "Compile-time constant assertion"},
	{"#config",          "config(",         "Compile-time `-define:` constant"},
	{"#load",            "load(\"",         "Embed file bytes at compile time"},
	{"#location",        "location",        "Default caller source code location"},
	{"#packed",          "packed",          "Pack struct with zero padding"},
	{"#raw_union",       "raw_union",       "C-style untagged union layout"},
	{"#soa",             "soa",             "Structure-of-Arrays container transform"},
	{"#simd",            "simd",            "SIMD vector type constructor"},
	{"#type",            "type",            "Distinct type expression"},
	{"#unroll",          "unroll",          "Unroll constant-range for loop"},
	{"#optional_ok",     "optional_ok",     "Allow ignoring optional second bool return"},
	{"#any_int",         "any_int",         "Accept any integer type without explicit cast"},
}

_Struct_Tag_Spec :: struct {
	label:       string,
	insert_text: string,
	detail:      string,
	type_hint:   string, // "any", "num", "vec3", "vec4", "color", "asset", "handle", "struct"
}

// Complete Haati struct field tag registry (runtime RTTI + prebuild `decor:*`).
// Sorted dynamically by field-type relevance + fuzzy score inside struct field declarations.
_ODIN_STRUCT_TAG_SUGGESTIONS := [?]_Struct_Tag_Spec{
	// Visibility & Lifetime
	{`hide`,                         `hide`,                         "[Inspector] Hide field from Inspector (works everywhere)",       "any"},
	{`inspect:"-"`,                  `inspect:"-"`,                  "[Inspector] Hide field from Inspector (explicit)",               "any"},
	{`transient`,                    `transient`,                    "[Runtime] Hide from Inspector & skip scene serialization",       "any"},
	{`readonly`,                     `readonly`,                     "[Inspector] Show read-only / disabled (runtime, no prebuild)",   "any"},
	{`save:"-"`,                     `save:"-"`,                     "[SaveGame] Exclude field from SaveGame snapshots",               "any"},
	{`save:"force"`,                 `save:"force"`,                 "[SaveGame] Force-include field in SaveGame snapshots",           "any"},

	// Numeric Bounds & Defaults (Runtime — zero prebuild required)
	{`range:"0, 10"`,                `range:"0, 10"`,                "[Inspector] Slider [min, max] for f32/int (runtime)",            "num"},
	{`min:"0"`,                      `min:"0"`,                      "[Inspector] Clamp minimum value for f32/f64/int (runtime)",      "num"},
	{`default:"0"`,                  `default:"0"`,                  "[Blueprint] Default value hint for Visual Script State",         "any"},
	{`hot_default:"0"`,              `hot_default:"0"`,              "[Hot Reload] Default value hint for cartridge state",            "any"},

	// Inspector Layout & Docs (Runtime — zero prebuild required)
	{`header:"Section"`,             `header:"Section"`,             "[Inspector] Draw section header above field (runtime)",          "any"},
	{`tooltip:"..."`,                `tooltip:""`,                   "[Inspector] Hover tooltip text (runtime)",                       "any"},
	{`separator`,                    `separator`,                    "[Inspector] Draw horizontal divider above field (runtime)",      "any"},
	{`inline:""`,                    `inline:""`,                    "[Inspector] Flatten nested struct fields inline",                "struct"},

	// Vector / Color Semantics & 3D Gizmos
	{`color`,                        `color`,                        "[Color] Render [3]f32/[4]f32 with RGB/RGBA color picker",        "color"},
	{`pos`,                          `pos`,                          "[Gizmo] 3D position with Scene3D pin gizmo",                     "vec3"},
	{`dir`,                          `dir`,                          "[Gizmo] 3D direction vector with Scene3D arrow gizmo",          "vec3"},
	{`rot`,                          `rot`,                          "[Gizmo] Rotation angles or quaternion semantics",                "vec3"},
	{`scale`,                        `scale`,                        "[Gizmo] Scale vector semantics",                                 "vec3"},
	{`raw`,                          `raw`,                          "[Gizmo] Disable auto color/vector semantic detection",           "vec3"},

	// Asset, Entity References & Actions
	{`ext:"mat"`,                    `ext:"mat"`,                    "[Asset] Filter Asset_GUID picker (mat, mesh, tex, scene, wav)",  "asset"},
	{`expand`,                       `expand`,                       "[Asset] Show inline expand card on Asset_GUID (e.g. material)",  "asset"},
	{`pick:"asset"`,                 `pick:"asset"`,                 "[Picker] Picker mode: \"asset\", \"scene\", or \"project\"",     "asset"},
	{`ref:"Transform"`,              `ref:"Transform"`,              "[Ref] Target type for Handle / Ref picker",                      "handle"},
	{`has:"Component"`,              `has:"Component"`,              "[Ref] Require picked entity to have this component",             "handle"},
	{`action:"proc_name"`,           `action:""`,                    "[Action] Bind field to a runtime Inspector button proc",         "any"},
	{`event_proc:"..."`,             `event_proc:""`,                "[Event] Mark field as an event procedure binding",               "any"},

	// Prebuild Decorators (`decor:*`, compiled into static Inspector dispatch)
	{`decor:range(0, 1)`,            `decor:range(0, 1)`,            "[Prebuild] Slider [min, max] decorator",                         "num"},
	{`decor:min(0)`,                 `decor:min(0)`,                 "[Prebuild] Clamp minimum value decorator",                       "num"},
	{`decor:header("...")`,          `decor:header("")`,             "[Prebuild] Inspector section header",                            "any"},
	{`decor:tooltip(desc="...")`,    `decor:tooltip(desc="")`,       "[Prebuild] Inspector hover tooltip",                             "any"},
	{`decor:help("...", kind="info")`,`decor:help("", kind="info")`, "[Prebuild] Info/warning/error help box under field",             "any"},
	{`decor:separator`,              `decor:separator`,              "[Prebuild] Horizontal divider line",                             "any"},
	{`decor:hide`,                   `decor:hide`,                   "[Prebuild] Hide field from Inspector",                           "any"},
	{`decor:readonly`,               `decor:readonly`,               "[Prebuild] Disable editing in Inspector",                        "any"},
	{`decor:color`,                  `decor:color`,                  "[Prebuild] RGB/RGBA color swatch editor",                        "color"},
	{`decor:color_picker`,           `decor:color_picker`,           "[Prebuild] Full inline color wheel picker",                      "color"},
	{`decor:euler`,                  `decor:euler`,                  "[Prebuild] Edit [4]f32 quaternion as XYZ Euler degrees",         "vec4"},
	{`decor:button(my_proc, label="")`,`decor:button(, label="")`,   "[Prebuild] Field-anchored Inspector action button",              "any"},
}

// Returns true when `offset` sits directly inside a `struct { ... }` block (brace-depth accurate,
// skipping comments and string literals so raw backtick strings inside procs never trigger tag completion).
is_offset_inside_struct_block :: proc(src: string, offset: int) -> bool {
	lim := clamp(offset, 0, len(src))
	if lim == 0 do return false
	// Stack of active `{` block kinds: true = `struct {`, false = other `{` (proc/if/for/etc.)
	stack: [64]bool
	top := 0
	in_line_comment := false
	in_block_comment := 0
	in_dquote := false
	in_bquote := false
	last_kw_struct := false
	word_start := -1

	for i := 0; i < lim; i += 1 {
		c := src[i]
		if in_line_comment {
			if c == '\n' do in_line_comment = false
			continue
		}
		if in_block_comment > 0 {
			if c == '/' && i + 1 < lim && src[i + 1] == '*' {
				in_block_comment += 1; i += 1
			} else if c == '*' && i + 1 < lim && src[i + 1] == '/' {
				in_block_comment -= 1; i += 1
			}
			continue
		}
		if in_dquote {
			if c == '\\' { i += 1; continue }
			if c == '"' do in_dquote = false
			continue
		}
		if in_bquote {
			if c == '`' do in_bquote = false
			continue
		}
		if c == '/' && i + 1 < lim {
			if src[i + 1] == '/' { in_line_comment = true; word_start = -1; continue }
			if src[i + 1] == '*' { in_block_comment = 1; i += 1; word_start = -1; continue }
		}
		if c == '"' { in_dquote = true; word_start = -1; continue }
		if c == '`' { in_bquote = true; word_start = -1; continue }

		if is_odin_ident_char(c) {
			if word_start < 0 do word_start = i
			continue
		}
		if word_start >= 0 {
			w := src[word_start:i]
			if w == "struct" {
				last_kw_struct = true
			} else if w == "proc" || w == "enum" || w == "union" || w == "bit_field" || w == "switch" || w == "if" || w == "for" {
				last_kw_struct = false
			}
			word_start = -1
		}
		if c == '{' {
			if top < len(stack) {
				stack[top] = last_kw_struct
				top += 1
			}
			last_kw_struct = false
		} else if c == '}' {
			if top > 0 do top -= 1
			last_kw_struct = false
		} else if c == ';' || c == '\n' {
			// Keep `last_kw_struct` across `struct #packed` / `struct #align(16)` until `{` or newline after another token
			if c == ';' do last_kw_struct = false
		}
	}
	return top > 0 && stack[top - 1]
}

// Extracts the field type slice from a struct field prefix `name: <type> ...` before a tag.
@(private = "file")
_extract_struct_field_type_prefix :: proc(prefix: string) -> (field_type: string, ok: bool) {
	t := strings.trim_space(prefix)
	if t == "" || strings.has_prefix(t, "//") || strings.contains(t, "::") || strings.contains(t, ":=") {
		return "", false
	}
	colon := strings.index_byte(t, ':')
	if colon <= 0 do return "", false
	lhs := strings.trim_space(t[:colon])
	rhs := strings.trim_space(t[colon + 1:])
	if lhs == "" || rhs == "" do return "", false
	// Reject assignments / `using` without field name check is okay (`using base: CompData` is valid)
	if strings.has_prefix(rhs, "=") || strings.has_prefix(rhs, ":") do return "", false
	return rhs, true
}

// Detects a mistaken single-quoted struct field tag like `speed: f32 'hide',` on `line`.
detect_single_quoted_struct_field_tag :: proc(src: string, line_start: int, line: string) -> (sq_start, sq_end: int, tag_body: string, ok: bool) {
	if !is_offset_inside_struct_block(src, line_start) do return 0, 0, "", false
	// Strip line comment outside quotes
	code_end := len(line)
	in_q := byte(0)
	for i := 0; i < len(line); i += 1 {
		c := line[i]
		if in_q != 0 {
			if c == '\\' && in_q != '`' { i += 1; continue }
			if c == in_q do in_q = 0
			continue
		}
		if c == '"' || c == '\'' || c == '`' { in_q = c; continue }
		if c == '/' && i + 1 < len(line) && line[i + 1] == '/' {
			code_end = i
			break
		}
	}
	code := line[:code_end]
	sq := strings.index_byte(code, '\'')
	if sq < 0 do return 0, 0, "", false
	// Must follow `<field>: <type> ` with whitespace before `'`
	before := code[:sq]
	if len(before) == 0 || (before[len(before) - 1] != ' ' && before[len(before) - 1] != '\t') do return 0, 0, "", false
	if _, has_ft := _extract_struct_field_type_prefix(before); !has_ft do return 0, 0, "", false
	sq2_rel := strings.index_byte(code[sq + 1:], '\'')
	if sq2_rel <= 0 do return 0, 0, "", false
	sq2 := sq + 1 + sq2_rel
	body := strings.trim_space(code[sq + 1 : sq2])
	// Single-char rune literal (`'a'`) can still be a default? Struct field declarations cannot have `=` defaults in Odin —
	// anything after `<name>: <type> '...'` is ALWAYS a mistaken tag (typically `'hide'`, `'range:"0,10"'`, etc.).
	if len(body) < 2 do return 0, 0, "", false
	return sq, sq2 + 1, body, true
}

@(private = "file")
_tag_type_relevance_bonus :: proc(hint, field_type: string) -> int {
	if field_type == "" || hint == "" || hint == "any" do return 0
	ft := strings.trim_space(field_type)
	ft_lo := strings.to_lower(ft, context.temp_allocator)
	switch hint {
	case "num":
		if ft_lo == "f32" || ft_lo == "f64" || ft_lo == "int" || ft_lo == "i32" || ft_lo == "i64" || ft_lo == "u32" || ft_lo == "u16" || ft_lo == "u8" {
			return 220
		}
		return -80
	case "color":
		if strings.contains(ft_lo, "[3]f32") || strings.contains(ft_lo, "[4]f32") || strings.contains(ft_lo, "vec3") || strings.contains(ft_lo, "vec4") || strings.contains(ft_lo, "color") {
			return 220
		}
		return -90
	case "vec3":
		if strings.contains(ft_lo, "[3]f32") || strings.contains(ft_lo, "vec3") {
			return 210
		}
		return -90
	case "vec4":
		if strings.contains(ft_lo, "[4]f32") || strings.contains(ft_lo, "vec4") || strings.contains(ft_lo, "quaternion") {
			return 210
		}
		return -90
	case "asset":
		if strings.contains(ft_lo, "asset_guid") || strings.contains(ft_lo, "guid") {
			return 240
		}
		return -100
	case "handle":
		if strings.contains(ft_lo, "handle") || strings.contains(ft_lo, "ref") {
			return 240
		}
		return -100
	case "struct":
		if !strings.has_prefix(ft_lo, "[") && ft_lo != "f32" && ft_lo != "f64" && ft_lo != "int" && ft_lo != "bool" && ft_lo != "string" {
			return 120
		}
		return -80
	}
	return 0
}

// Detects `#directive` or struct field tag completion contexts.
// Returns `mode = 0` (none), `1` (`#directive`), `2` (inside backtick `` `tag ``),
// `3` (mistaken single-quote `'tag` on struct field -> inserts backtick-wrapped),
// or `4` (Ctrl+Space right after struct field type -> inserts backtick-wrapped).
detect_directive_or_tag_context :: proc(src: string, cursor_pos: int, force_open: bool = false) -> (mode: int, query: string, rep_start: int, field_type: string) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	line_pre := src[ls:pos]

	// Struct field tag context (ONLY when inside `struct { ... }` and line is `name: <type> ...`)
	if is_offset_inside_struct_block(src, ls) {
		// 1. Inside backtick `` `... `` (supports multi-tag: `` `range:"0,10" hi| ``!)
		bt_count := 0
		last_bt := -1
		for i := 0; i < len(line_pre); i += 1 {
			if line_pre[i] == '`' {
				bt_count += 1
				last_bt = i
			}
		}
		if bt_count % 2 == 1 && last_bt >= 0 {
			if ft, ok_ft := _extract_struct_field_type_prefix(line_pre[:last_bt]); ok_ft {
				inside := line_pre[last_bt + 1:]
				in_dq := false
				tok_start := 0
				for i := 0; i < len(inside); i += 1 {
					if inside[i] == '"' && (i == 0 || inside[i - 1] != '\\') {
						in_dq = !in_dq
					} else if !in_dq && (inside[i] == ' ' || inside[i] == '\t') {
						tok_start = i + 1
					}
				}
				if !in_dq {
					q := inside[tok_start:]
					return 2, q, ls + last_bt + 1 + tok_start, ft
				}
			}
		}

		// 2. Single-quote rescue on struct field (`speed: f32 'hi|` -> wraps in backticks!)
		if bt_count % 2 == 0 {
			sq_count := 0
			last_sq := -1
			for i := 0; i < len(line_pre); i += 1 {
				if line_pre[i] == '\'' {
					sq_count += 1
					last_sq = i
				}
			}
			if sq_count % 2 == 1 && last_sq > 0 && (line_pre[last_sq - 1] == ' ' || line_pre[last_sq - 1] == '\t') {
				if ft, ok_ft := _extract_struct_field_type_prefix(line_pre[:last_sq]); ok_ft {
					q := strings.trim_left_space(line_pre[last_sq + 1:])
					return 3, q, ls + last_sq, ft
				}
			}

			// 3. Explicit Ctrl+Space right after `<field>: <type> ` (suggests backtick-wrapped tags!)
			if force_open && len(line_pre) > 0 && (line_pre[len(line_pre) - 1] == ' ' || line_pre[len(line_pre) - 1] == '\t') && strings.index_byte(line_pre, ',') < 0 {
				if ft, ok_ft := _extract_struct_field_type_prefix(line_pre); ok_ft {
					return 4, "", pos, ft
				}
			}

			// 4. Bare tag keyword right after `<field>: <type> <prefix>` (e.g. `speed: f32 hi|`) -> auto-wraps in backticks!
			if len(line_pre) > 0 && strings.index_byte(line_pre, ',') < 0 {
				w_start := len(line_pre)
				for w_start > 0 && (is_odin_ident_char(line_pre[w_start - 1]) || line_pre[w_start - 1] == ':') {
					w_start -= 1
				}
				if w_start > 0 && w_start < len(line_pre) && (line_pre[w_start - 1] == ' ' || line_pre[w_start - 1] == '\t') {
					if ft, ok_ft := _extract_struct_field_type_prefix(line_pre[:w_start]); ok_ft {
						return 5, line_pre[w_start:], ls + w_start, ft
					}
				}
			}
		}
	}

	// Directive context: `#ident` outside strings
	start := pos
	for start > ls && is_odin_ident_char(src[start - 1]) {
		start -= 1
	}
	if start > ls && src[start - 1] == '#' {
		// Ensure not inside `"`
		in_q := false
		for i := ls; i < start - 1; i += 1 {
			if src[i] == '"' && (i == ls || src[i - 1] != '\\') do in_q = !in_q
		}
		if !in_q {
			return 1, src[start:pos], start, ""
		}
	}
	return 0, "", pos, ""
}

query_directive_or_tag_completions :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator, force_open: bool = false) -> (items: []Autocomplete_Item, rep_start: int, ok: bool) {
	mode, q, rs, ft := detect_directive_or_tag_context(src, cursor_pos, force_open)
	if mode == 0 do return nil, cursor_pos, false
	cands := make([dynamic]Autocomplete_Item, 0, 24, allocator)
	if mode == 1 {
		match_q := strings.trim_prefix(q, "#")
		for row in _ODIN_DIRECTIVE_SUGGESTIONS {
			sc := len(match_q) == 0 ? 850 : fuzzy_match_score(match_q, strings.trim_prefix(row[0], "#"))
			if sc <= 0 do continue
			append(&cands, Autocomplete_Item{
				label       = strings.clone(row[0], allocator),
				insert_text = strings.clone(row[1], allocator),
				detail      = strings.clone(row[2], allocator),
				kind        = .Keyword,
				score       = sc + 400,
			})
		}
	} else {
		wrap_backticks := (mode == 3 || mode == 4 || mode == 5)
		for row in _ODIN_STRUCT_TAG_SUGGESTIONS {
			sc := len(q) == 0 ? 850 : fuzzy_match_score(q, row.label)
			if sc <= 0 do continue
			sc += _tag_type_relevance_bonus(row.type_hint, ft)
			ins := fmt.aprintf("`%s`", row.insert_text, allocator = allocator) if wrap_backticks else strings.clone(row.insert_text, allocator)
			append(&cands, Autocomplete_Item{
				label       = strings.clone(row.label, allocator),
				insert_text = ins,
				detail      = strings.clone(row.detail, allocator),
				kind        = .Keyword,
				score       = sc + 400,
			})
		}
		if mode == 5 && len(cands) == 0 {
			return nil, cursor_pos, false
		}
	}
	slice.sort_by(cands[:], proc(a, b: Autocomplete_Item) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.label < b.label
	})
	max_out := 18 if mode >= 2 else AUTOCOMPLETE_MAX_RESULTS
	lim := min(len(cands), max_out)
	return cands[:lim], rs, true
}

@(private = "file")
_lookup_struct_member_or_using :: proc(
	type_name: string,
	field_nm:  string,
	buf_syms:  []Indexed_Symbol,
	pkg_syms:  []Indexed_Symbol,
	usings:    map[string][]string,
	depth:     int = 0,
) -> string {
	if type_name == "" || field_nm == "" || depth >= 4 do return ""
	ck := _clean_type_name(type_name)
	for s in buf_syms {
		if s.kind == .Field && s.receiver == ck && s.name == field_nm do return s.detail
	}
	if parents, ok_u := usings[ck]; ok_u {
		for pt in parents {
			if found := _lookup_struct_member_or_using(pt, field_nm, buf_syms, pkg_syms, usings, depth + 1); found != "" {
				return found
			}
		}
	}
	return ""
}

// Extracts `using` embedded struct relationships from `src` (`StructA :: struct { using base: StructB }`).
extract_struct_using_map :: proc(src: string, allocator := context.temp_allocator) -> map[string][]string {
	out := make(map[string][]string, 8, allocator)
	if !strings.contains(src, "using") || !strings.contains(src, "struct") do return out
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	pf, _, used := parse_odin_in_arena(src, "using_map.odin", false, &arena)
	for decl in pf.decls {
		vd, ok_v := decl.derived.(^ast.Value_Decl)
		if !ok_v || len(vd.names) == 0 || len(vd.values) == 0 do continue
		id, ok_i := vd.names[0].derived_expr.(^ast.Ident)
		st, ok_s := vd.values[0].derived_expr.(^ast.Struct_Type)
		if !ok_i || !ok_s || st.fields == nil do continue
		parents: [dynamic]string
		for fld in st.fields.list {
			if fld == nil || !(.Using in fld.flags) || fld.type == nil do continue
			if parents == nil do parents = make([dynamic]string, 0, 2, allocator)
			append(&parents, strings.clone(_clean_type_name(_node_slice(used, fld.type)), allocator))
		}
		if parents != nil && len(parents) > 0 {
			out[strings.clone(id.name, allocator)] = parents[:]
		}
	}
	return out
}

// Collects all visible fields of `struct_type` PLUS any `using`-embedded parent struct fields recursively!
collect_using_inherited_fields :: proc(
	type_name: string,
	buf_syms:  []Indexed_Symbol,
	pkg_syms:  []Indexed_Symbol,
	usings:    map[string][]string,
	allocator  := context.temp_allocator,
) -> []Indexed_Symbol {
	out := make([dynamic]Indexed_Symbol, 0, 12, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	_walk :: proc(
		t:       string,
		buf_s:   []Indexed_Symbol,
		pkg_s:   []Indexed_Symbol,
		us:      map[string][]string,
		seen:    ^map[string]bool,
		out:     ^[dynamic]Indexed_Symbol,
		alloc:   mem.Allocator,
		depth:   int,
	) {
		if t == "" || depth >= 4 do return
		ck := _clean_type_name(t)
		for s in buf_s {
			if s.kind == .Field && s.receiver == ck && !(s.name in seen^) {
				seen^[s.name] = true
				append(out, _clone_indexed_symbol(s, alloc))
			}
		}
		if parents, ok_u := us[ck]; ok_u {
			for pt in parents {
				_walk(pt, buf_s, pkg_s, us, seen, out, alloc, depth + 1)
			}
		}
	}
	_walk(type_name, buf_syms, pkg_syms, usings, &seen, &out, allocator, 0)
	return out[:]
}

// Resolves multi-segment expressions ending in `.` such as `get_outer(a, b).inner.` or `st.items[0].pos.`.
resolve_chained_member_type :: proc(
	src:         string,
	replace_start: int,
	buf_syms:    []Indexed_Symbol,
	pkg_syms:    []Indexed_Symbol,
	pins:        []Scoped_Pin_Badge,
	bp_vars:     []Scoped_Pin_Badge,
	local_types: map[string]string,
	allocator    := context.temp_allocator,
) -> string {
	p := clamp(replace_start, 0, len(src))
	// Walk backward across `.`, skipping optional `(...)` call args & `[...]` indexers
	segs := make([dynamic][2]string, 0, 6, context.temp_allocator) // [name, "call"|"var"]
	for len(segs) < 8 {
		for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t') do p -= 1
		if p <= 0 || src[p - 1] != '.' do break
		p -= 1 // consume '.'
		for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t' || src[p - 1] == '^') do p -= 1
		// Skip optional `[idx]`
		for p > 0 && src[p - 1] == ']' {
			depth := 1
			p -= 1
			for p > 0 && depth > 0 {
				if src[p - 1] == ']' do depth += 1
				else if src[p - 1] == '[' do depth -= 1
				p -= 1
			}
		}
		is_call := false
		if p > 0 && src[p - 1] == ')' {
			depth := 1
			p -= 1
			for p > 0 && depth > 0 {
				if src[p - 1] == ')' do depth += 1
				else if src[p - 1] == '(' do depth -= 1
				p -= 1
			}
			is_call = true
		}
		for p > 0 && (src[p - 1] == ' ' || src[p - 1] == '\t') do p -= 1
		end := p
		for p > 0 && is_odin_ident_char(src[p - 1]) do p -= 1
		if end <= p do break
		append(&segs, [2]string{src[p:end], is_call ? "call" : "var"})
	}
	if len(segs) == 0 do return ""
	// Reverse segments to root -> leaf order
	for i := 0; i < len(segs) / 2; i += 1 {
		j := len(segs) - 1 - i
		segs[i], segs[j] = segs[j], segs[i]
	}

	resolve_proc_ret :: proc(fn_name, rec: string, buf_s, pkg_s: []Indexed_Symbol) -> string {
		for s in buf_s {
			if s.kind == .Procedure && s.name == fn_name && (rec == "" || s.receiver == rec) {
				if rt := _extract_proc_return_type(s.detail); rt != "" do return rt
			}
		}
		for s in pkg_s {
			if s.kind == .Procedure && s.name == fn_name && (rec == "" || s.receiver == rec) {
				if rt := _extract_proc_return_type(s.detail); rt != "" do return rt
			}
		}
		for b in _BUILTIN_ENTRIES {
			if b.name == fn_name && (rec == "" || b.receiver == rec) {
				if rt := _extract_proc_return_type(b.detail); rt != "" do return rt
			}
		}
		if e, ok_cat := engine.proc_catalog_find_entry(rec, fn_name, context.temp_allocator); ok_cat {
			if rt := _extract_proc_return_type(e.sig); rt != "" do return rt
		}
		return ""
	}

	usings := extract_struct_using_map(src, context.temp_allocator)
	root := segs[0]
	cur_t := ""
	start_idx := 1
	if root[1] == "call" {
		cur_t = resolve_proc_ret(root[0], "", buf_syms, pkg_syms)
	} else {
		for pn in pins do if pn.name == root[0] { cur_t = pn.odin_type; break }
		if cur_t == "" {
			for bv in bp_vars do if bv.name == root[0] { cur_t = bv.odin_type; break }
		}
		if cur_t == "" && local_types != nil {
			if lt, ok_l := local_types[root[0]]; ok_l do cur_t = lt
		}
		// Package-qualified call `pkg.make_thing().field.`
		if cur_t == "" && len(segs) >= 2 && segs[1][1] == "call" {
			cur_t = resolve_proc_ret(segs[1][0], root[0], buf_syms, pkg_syms)
			start_idx = 2
		}
	}
	if cur_t == "" do return ""

	// Unwrap slice/array `[N]T` or `[]T` or `^T`
	_unwrap_container :: proc(t: string) -> string {
		s := strings.trim_space(t)
		for strings.has_prefix(s, "^") do s = strings.trim_space(s[1:])
		if strings.has_prefix(s, "[dynamic]") do s = strings.trim_space(s[9:])
		else if strings.has_prefix(s, "[]") do s = strings.trim_space(s[2:])
		return s
	}

	for si in start_idx ..< len(segs) {
		cur_t = _unwrap_container(cur_t)
		seg := segs[si]
		nxt := seg[1] == "call" \
			? resolve_proc_ret(seg[0], _clean_type_name(cur_t), buf_syms, pkg_syms) \
			: _lookup_struct_member_or_using(cur_t, seg[0], buf_syms, pkg_syms, usings)
		if nxt == "" do return ""
		cur_t = nxt
	}
	return strings.clone(cur_t, allocator)
}

// Splits top-level comma-separated parameters from a signature like
// `foo(a: int, cb: proc(x: f32, y: f32) -> bool, color: [4]f32 = {1, 1, 1, 1}) -> bool`
// without ever breaking on nested `(...)`, `[...]`, `{...}`, or string/rune literals.
split_top_level_odin_params :: proc(sig: string, allocator := context.temp_allocator) -> []string {
	open := strings.index_byte(sig, '(')
	if open < 0 do return nil

	depth_p := 1
	depth_b := 0
	depth_c := 0
	in_dq, in_sq, in_bt := false, false, false
	esc := false
	close := -1

	out := make([dynamic]string, 0, 6, allocator)
	part_start := open + 1
	for i := open + 1; i < len(sig); i += 1 {
		ch := sig[i]
		if in_bt {
			if ch == '`' do in_bt = false
			continue
		}
		if in_dq {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '"' do in_dq = false
			continue
		}
		if in_sq {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '\'' do in_sq = false
			continue
		}
		switch ch {
		case '"':  in_dq = true
		case '\'': in_sq = true
		case '`':  in_bt = true
		case '(':  depth_p += 1
		case ')':
			depth_p -= 1
			if depth_p == 0 {
				close = i
			}
		case '[':  depth_b += 1
		case ']':  if depth_b > 0 do depth_b -= 1
		case '{':  depth_c += 1
		case '}':  if depth_c > 0 do depth_c -= 1
		case ',':
			if depth_p == 1 && depth_b == 0 && depth_c == 0 {
				part := strings.trim_space(sig[part_start:i])
				if part != "" do append(&out, strings.clone(part, allocator))
				part_start = i + 1
			}
		}
		if close >= 0 {
			part := strings.trim_space(sig[part_start:close])
			if part != "" do append(&out, strings.clone(part, allocator))
			break
		}
	}
	if close < 0 {
		part := strings.trim_space(sig[part_start:])
		if part != "" do append(&out, strings.clone(part, allocator))
	}
	return out[:]
}

// Finds first top-level `ch` outside nested parens/brackets/braces/quotes.
@(private = "file")
_index_byte_top_level :: proc(s: string, target: byte) -> int {
	dp, db, dc := 0, 0, 0
	in_dq, in_sq, in_bt, esc := false, false, false, false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if in_bt { if c == '`' { in_bt = false }; continue }
		if in_dq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '"' { in_dq = false }; continue }
		if in_sq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '\'' { in_sq = false }; continue }
		switch c {
		case '"':  in_dq = true
		case '\'': in_sq = true
		case '`':  in_bt = true
		case '(':  dp += 1
		case ')':  if dp > 0 do dp -= 1
		case '[':  db += 1
		case ']':  if db > 0 do db -= 1
		case '{':  dc += 1
		case '}':  if dc > 0 do dc -= 1
		case:
			if c == target && dp == 0 && db == 0 && dc == 0 do return i
		}
	}
	return -1
}

// Extracts parameter type names from a signature string `proc(a: f32, b, c: Action_State, cb: proc(x: int) -> bool) -> ...`
extract_param_types_from_sig :: proc(sig: string, allocator := context.temp_allocator) -> []string {
	groups := split_top_level_odin_params(sig, context.temp_allocator)
	if len(groups) == 0 do return nil

	raw_types := make([]string, len(groups), context.temp_allocator)
	// Walk backwards so grouped params `b, c: Trigger_Edge` inherit `Trigger_Edge`!
	cur_t := ""
	for gi := len(groups) - 1; gi >= 0; gi -= 1 {
		g := strings.trim_space(groups[gi])
		if colon := _index_byte_top_level(g, ':'); colon >= 0 {
			tp := strings.trim_space(g[colon + 1:])
			if eq := _index_byte_top_level(tp, '='); eq >= 0 {
				tp = strings.trim_space(tp[:eq])
			}
			cur_t = tp
			raw_types[gi] = tp
		} else {
			raw_types[gi] = cur_t != "" ? cur_t : g
		}
	}
	out := make([]string, len(groups), allocator)
	for rt, i in raw_types {
		// Preserve full `proc(...)` delegate signatures instead of stripping them down!
		if strings.has_prefix(rt, "proc(") || strings.has_prefix(rt, "proc ") {
			out[i] = strings.clone(rt, allocator)
		} else {
			out[i] = strings.clone(_clean_type_name(rt), allocator)
		}
	}
	return out
}

// Infers expected enum type for `.Variant` inside call args, `switch` arms, assignments, and struct literals.
infer_implicit_enum_context :: proc(
	src:         string,
	replace_start: int,
	buf_syms:    []Indexed_Symbol,
	pkg_syms:    []Indexed_Symbol,
	pins:        []Scoped_Pin_Badge,
	bp_vars:     []Scoped_Pin_Badge,
	local_types: map[string]string,
) -> (is_implicit: bool, enum_type: string) {
	is_imp, lhs_ident := _detect_implicit_dot_enum_context(src, replace_start)
	if is_imp && lhs_ident != "" {
		// Resolve lhs_ident's type
		for p in pins do if p.name == lhs_ident do return true, _clean_type_name(p.odin_type)
		for b in bp_vars do if b.name == lhs_ident do return true, _clean_type_name(b.odin_type)
		if local_types != nil {
			if lt, ok_l := local_types[lhs_ident]; ok_l do return true, _clean_type_name(lt)
		}
	}

	p := clamp(replace_start, 0, len(src))
	if p <= 0 || src[p - 1] != '.' do return is_imp, ""
	if p >= 2 {
		prev := src[p - 2]
		if is_odin_ident_char(prev) || prev == '^' || prev == ')' || prev == ']' || prev == '.' {
			return false, ""
		}
	}

	// Check call-site parameter type (`hot.bind_action(self, "Jump", "On_Jump", .|`)
	if tip, has_tip := extract_call_tip_info(src, p, context.temp_allocator); has_tip && tip.callee != "" {
		ptypes := extract_param_types_from_sig(tip.signature, context.temp_allocator)
		if tip.active_param >= 0 && tip.active_param < len(ptypes) && ptypes[tip.active_param] != "" {
			return true, ptypes[tip.active_param]
		}
		// Fallback to proc_catalog signature (often carries concrete Haati enums like `Hot_Input_Trigger`!)
		if cat_e, found := engine.proc_catalog_find_entry(tip.receiver, tip.callee, context.temp_allocator); found {
			cpt := extract_param_types_from_sig(cat_e.sig, context.temp_allocator)
			if tip.active_param >= 0 && tip.active_param < len(cpt) && cpt[tip.active_param] != "" {
				return true, cpt[tip.active_param]
			}
		}
	}

	// Check struct literal field assignment `MyStruct{ field = .|`
	_ = pkg_syms
	if is_imp && lhs_ident != "" {
		for s in buf_syms do if s.kind == .Field && s.name == lhs_ident && s.detail != "" do return true, _clean_type_name(s.detail)
	}
	return is_imp, ""
}

// Collects all matching overload signatures for signature help cycling.
collect_call_overloads :: proc(
	callee, receiver: string,
	buf_syms, pkg_syms: []Indexed_Symbol,
	allocator := context.temp_allocator,
	src: string = "",
) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	_push_sig :: proc(out: ^[dynamic]string, seen: ^map[string]bool, sig: string, alloc: mem.Allocator) {
		if sig == "" || !strings.contains(sig, "(") || (sig in seen^) do return
		seen^[sig] = true
		append(out, strings.clone(sig, alloc))
	}
	_push_entry_sigs :: proc(out: ^[dynamic]string, seen: ^map[string]bool, ce: engine.Proc_Catalog_Entry, alloc: mem.Allocator) {
		if len(ce.overload_sigs) > 0 {
			for osig in ce.overload_sigs do _push_sig(out, seen, osig, alloc)
		}
		_push_sig(out, seen, ce.sig, alloc)
	}

	// Resolve custom import aliases (`import h "haati:engine/hot_api"` -> `h.print(`)
	resolved_pkg := ""
	if receiver != "" && src != "" {
		imp_map := _extract_buffer_import_alias_map(src, context.temp_allocator)
		if spec, ok_imp := imp_map[receiver]; ok_imp {
			resolved_pkg = spec
		}
	}

	for b in _BUILTIN_ENTRIES {
		if b.name == callee && (b.receiver == receiver || (receiver == "" && (b.receiver == "math" || b.receiver == "linalg" || b.receiver == ""))) {
			_push_sig(&out, &seen, b.detail, allocator)
		}
	}
	for s in buf_syms {
		if s.name == callee && (s.receiver == receiver || receiver == "") {
			_push_sig(&out, &seen, s.detail, allocator)
		}
	}
	for s in pkg_syms {
		if s.name == callee && (s.receiver == receiver || receiver == "") {
			_push_sig(&out, &seen, s.detail, allocator)
		}
	}
	if resolved_pkg != "" {
		for ce in engine.proc_catalog_entries_for_package(resolved_pkg, context.temp_allocator) {
			if ce.name == callee {
				_push_entry_sigs(&out, &seen, ce, allocator)
			}
		}
		if cat_e, found := engine.proc_catalog_find_entry(resolved_pkg, callee, context.temp_allocator); found {
			_push_entry_sigs(&out, &seen, cat_e, allocator)
		}
	}
	if receiver != "" {
		for ce in engine.proc_catalog_entries_for_package(receiver, context.temp_allocator) {
			if ce.name == callee {
				_push_entry_sigs(&out, &seen, ce, allocator)
			}
		}
	}
	if cat_e, found := engine.proc_catalog_find_entry(receiver, callee, context.temp_allocator); found {
		_push_entry_sigs(&out, &seen, cat_e, allocator)
	}
	// Resolve bare or legacy `hot_*` / Blueprint names against `haati:engine/hot_api` (NEVER remap `bind_input` -> `bind_action`!)
	if len(out) == 0 && (receiver == "" || receiver == "hot" || resolved_pkg == "haati:engine/hot_api") {
		norm := strings.to_lower(callee, context.temp_allocator)
		if strings.has_prefix(norm, "custom_hot_") {
			norm = norm[len("custom_hot_"):]
		} else if strings.has_prefix(norm, "hot_") {
			norm = norm[len("hot_"):]
		}
		switch norm {
		case "print_string":         norm = "print"
		case "print_string_3d":      norm = "print_3d"
		case "bind_input_action":    norm = "bind_input"
		case "bind_input_vector":    norm = "bind_move"
		case "bind_custom_delegate": norm = "bind_delegate"
		}
		for ce in engine.proc_catalog_entries_for_package("haati:engine/hot_api", context.temp_allocator) {
			if strings.equal_fold(ce.name, callee) || strings.equal_fold(ce.name, norm) {
				_push_entry_sigs(&out, &seen, ce, allocator)
			}
		}
	}
	return out[:]
}

// Computes subtle end-of-line inferred `: Type` inlay hints backed by `odin_intel`'s AST +
// package index + CBOR semantics engine (single source of truth; tiny fallback for scoped snippets).
// Thread-safe: parses into a stack-local `intel.Document` (never touches UI `_studio.tabs` or shared `Document_Store`!).
compute_eol_inlay_hints :: proc(
	src:         string,
	local_types: map[string]string,
	allocator   := context.temp_allocator,
	file_path:   string = "",
	doc_ver:     u64 = 0,
) -> map[int]string {
	hints := make(map[int]string, 16, allocator)
	if len(src) == 0 do return hints

	// Primary AST + semantic path (`odin_intel`) for complete Odin files
	if odin_source_has_package_decl(src) {
		doc_path := file_path != "" ? file_path : "<memory>/inlay.odin"
		local_doc: intel.Document
		if intel.document_init(&local_doc, doc_path, context.temp_allocator) {
			defer intel.document_destroy(&local_doc, context.temp_allocator)
			_ = intel.document_update(&local_doc, src, doc_ver)
			cfg := intel.Inlay_Hint_Config{
				show_param_names    = false,
				show_inferred_types = true,
				show_default_params = false,
			}
			ast_hints := intel.compute_inlay_hints(&local_doc, get_studio_intel_index(), get_compiler_semantics_store(), 1, 0, cfg, context.temp_allocator)
			for h in ast_hints {
				if h.kind != .Inferred_Type || h.line <= 0 || h.label == "" || len(h.label) > 36 do continue
				if h.line not_in hints {
					hints[h.line] = strings.clone(h.label, allocator)
				}
			}
			if len(hints) > 0 do return hints
		}
	}

	// Lightweight fallback for scoped Blueprint node snippets without `package` decl
	if local_types == nil do return hints
	lines := strings.split_lines(src, context.temp_allocator)
	for raw_ln, li in lines {
		ln := strings.trim_space(strings.trim_suffix(raw_ln, "\r"))
		if ln == "" || strings.has_prefix(ln, "//") do continue
		col := strings.index(ln, ":=")
		if col <= 0 do continue
		lhs := strings.trim_space(ln[:col])
		if strings.contains_any(lhs, " ,()[]{}.") do continue
		rhs := strings.trim_space(ln[col + 2:])
		if strings.has_prefix(rhs, "proc") || strings.has_prefix(rhs, "struct") || strings.has_prefix(rhs, "enum") do continue
		if t := local_types[lhs]; t != "" && len(t) <= 32 {
			hints[li + 1] = fmt.aprintf(": %s", t, allocator = allocator)
		}
	}
	return hints
}

// Extracts the full Odin identifier spanning byte offset `pos` (or empty if not on an identifier).
extract_ident_at :: proc(src: string, pos: int) -> string {
	if len(src) == 0 do return ""
	p := clamp(pos, 0, len(src))
	if p == len(src) && p > 0 do p -= 1
	if !is_odin_ident_char(src[p]) {
		if p > 0 && is_odin_ident_char(src[p - 1]) {
			p -= 1
		} else {
			return ""
		}
	}
	s := p
	for s > 0 && is_odin_ident_char(src[s - 1]) do s -= 1
	e := p + 1
	for e < len(src) && is_odin_ident_char(src[e]) do e += 1
	if s < len(src) && src[s] >= '0' && src[s] <= '9' do return ""
	return src[s:e]
}

// Finds all occurrences of the Odin identifier under `caret_pos` (distinguishing writes from reads).
collect_symbol_occurrences :: proc(src: string, caret_pos: int, allocator := context.temp_allocator) -> (occs: []Symbol_Occurrence, ident: string) {
	if len(src) == 0 do return nil, ""
	pos := clamp(caret_pos, 0, len(src))
	ident = extract_ident_at(src, pos)
	if ident == "" && pos > 0 {
		ident = extract_ident_at(src, pos - 1)
	}
	if ident == "" do return nil, ""
	switch ident {
	case "if", "else", "for", "switch", "case", "return", "defer", "break", "continue", "in", "proc", "struct", "enum", "union", "package", "import", "true", "false", "nil", "using":
		return nil, ""
	}

	t: tokenizer.Tokenizer
	tokenizer.init(&t, src, "occ.odin", proc(_pos: tokenizer.Pos, _msg: string, _args: ..any) {})
	out := make([dynamic]Symbol_Occurrence, 0, 16, allocator)
	prev_tok := tokenizer.Token{}
	tokens := make([dynamic]tokenizer.Token, 0, 128, context.temp_allocator)
	for {
		tok := tokenizer.scan(&t)
		if tok.kind == .EOF do break
		append(&tokens, tok)
	}
	for tok, ti in tokens {
		if tok.kind != .Ident || tok.text != ident {
			prev_tok = tok
			continue
		}
		is_write := false
		if ti + 1 < len(tokens) {
			nk := tokens[ti + 1].kind
			if nk == .Colon || nk == .Eq || nk == .Add_Eq || nk == .Sub_Eq || nk == .Mul_Eq || nk == .Quo_Eq {
				is_write = true
			} else if nk == .Pointer && ti + 2 < len(tokens) && tokens[ti + 2].kind == .Eq {
				is_write = true
			}
		}
		_ = prev_tok
		append(&out, Symbol_Occurrence{
			line      = tok.pos.line,
			col_start = max(tok.pos.column - 1, 0),
			col_end   = max(tok.pos.column - 1 + len(tok.text), 0),
			is_write  = is_write,
		})
	}
	return out[:], strings.clone(ident, allocator)
}

// Draws crisp horizontal markers along the right edge of the code surface scrollbar for
// diagnostics (red/amber), Find matches (cyan), inspections (orange), and symbol occurrences (blue).
draw_scrollbar_ticks :: proc(
	dl:          ^im.DrawList,
	win_pos:     im.Vec2,
	win_size:    im.Vec2,
	total_lines: int,
	diags:       []Studio_Diagnostic,
	active_file: string,
	find_lines:  []int,
	occs:        []Symbol_Occurrence,
	insp_lines:  []int,
) {
	if dl == nil || total_lines <= 0 || win_size.y < 32.0 do return
	p := thm.palette()
	st := thm.studio_tokens()
	track_x0 := win_pos.x + win_size.x - 10.0
	track_x1 := win_pos.x + win_size.x - 2.0
	denom := f32(max(total_lines, 1))

	_draw_tick :: proc(dl: ^im.DrawList, x0, x1, y0, y1: f32, col: im.Vec4) {
		im.DrawList_AddRectFilled(dl, {x0, y0}, {x1, max(y1, y0 + 2.5)}, im.GetColorU32ImVec4(col), 1.0)
	}

	for ln in find_lines {
		y := win_pos.y + (f32(ln - 1) / denom) * win_size.y
		_draw_tick(dl, track_x0, track_x1, y, y + 3.0, thm.with_alpha(p.accent, 0.82))
	}
	for occ in occs {
		y := win_pos.y + (f32(occ.line - 1) / denom) * win_size.y
		col := occ.is_write ? thm.with_alpha(p.status_warning, 0.78) : thm.with_alpha(p.status_info, 0.65)
		_draw_tick(dl, track_x0 + 2.0, track_x1, y, y + 2.5, col)
	}
	for ln in insp_lines {
		y := win_pos.y + (f32(ln - 1) / denom) * win_size.y
		_draw_tick(dl, track_x0, track_x1, y, y + 3.0, thm.with_alpha(st.diag_warn_fg, 0.85))
	}
	for d in diags {
		if !diagnostic_matches_active_file(d.file, active_file) do continue
		y := win_pos.y + (f32(max(d.line - 1, 0)) / denom) * win_size.y
		col := d.is_warning ? st.diag_warn_fg : st.diag_err_fg
		_draw_tick(dl, track_x0 - 1.0, track_x1, y, y + 3.5, thm.with_alpha(col, 0.94))
	}
}
