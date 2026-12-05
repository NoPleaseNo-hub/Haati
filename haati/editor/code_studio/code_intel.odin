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

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"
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

_ODIN_STRUCT_TAG_SUGGESTIONS := [?][3]string{
	{`json:"-"`,           `json:"-"`,           "Omit field from JSON marshaling"},
	{`json:"name"`,        `json:""`,            "Rename field in JSON"},
	{`inspect:"-"`,        `inspect:"-"`,        "Hide field in Haati Inspector"},
	{`hide`,               `hide`,               "Hide Blueprint variable from Inspector"},
	{`default:"0"`,        `default:"0"`,        "Default value hint for Blueprint State"},
	{`decor:header("...")`,`decor:header("")`,   "Group Inspector section header"},
	{`decor:range(0, 1)`,  `decor:range(0, 1)`,  "Inspector slider min/max bounds"},
	{`decor:tooltip("")`,  `decor:tooltip("")`,  "Inspector hover tooltip text"},
}

// Detects `#directive` or struct field backtick tag completion contexts.
// Returns `mode = 0` (none), `1` (`#directive`), or `2` (`` `tag ``).
detect_directive_or_tag_context :: proc(src: string, cursor_pos: int) -> (mode: int, query: string, rep_start: int) {
	pos := clamp(cursor_pos, 0, len(src))
	ls := pos
	for ls > 0 && src[ls - 1] != '\n' do ls -= 1
	line_pre := src[ls:pos]

	// Backtick tag context: odd number of backticks on current line before caret
	bt_count := 0
	last_bt := -1
	for i := 0; i < len(line_pre); i += 1 {
		if line_pre[i] == '`' {
			bt_count += 1
			last_bt = i
		}
	}
	if bt_count % 2 == 1 && last_bt >= 0 {
		q := strings.trim_left_space(line_pre[last_bt + 1:])
		if !strings.contains_rune(q, '"') {
			seg := ls + len(line_pre) - len(q)
			return 2, q, seg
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
			return 1, src[start:pos], start
		}
	}
	return 0, "", pos
}

query_directive_or_tag_completions :: proc(src: string, cursor_pos: int, allocator := context.temp_allocator) -> (items: []Autocomplete_Item, rep_start: int, ok: bool) {
	mode, q, rs := detect_directive_or_tag_context(src, cursor_pos)
	if mode == 0 do return nil, cursor_pos, false
	cands := make([dynamic]Autocomplete_Item, 0, 16, allocator)
	table := mode == 1 ? _ODIN_DIRECTIVE_SUGGESTIONS[:] : _ODIN_STRUCT_TAG_SUGGESTIONS[:]
	for row in table {
		match_q := strings.trim_prefix(q, "#")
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
	slice.sort_by(cands[:], proc(a, b: Autocomplete_Item) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.label < b.label
	})
	lim := min(len(cands), AUTOCOMPLETE_MAX_RESULTS)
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
	for s in pkg_syms {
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
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	mem.dynamic_arena_init(&arena)
	context.allocator = prev_a
	defer {
		pa := context.allocator
		context.allocator = runtime.default_allocator()
		mem.dynamic_arena_destroy(&arena)
		context.allocator = pa
	}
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
		for s in pkg_s {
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

// Extracts parameter type names from a signature string `proc(a: f32, b, c: Action_State) -> ...`
extract_param_types_from_sig :: proc(sig: string, allocator := context.temp_allocator) -> []string {
	open := strings.index_byte(sig, '(')
	close := strings.index_byte(sig, ')')
	if open < 0 || close <= open do return nil
	inner := strings.trim_space(sig[open + 1:close])
	if inner == "" do return nil

	groups := strings.split(inner, ",", context.temp_allocator)
	raw_types := make([]string, len(groups), context.temp_allocator)
	// Walk backwards so grouped params `b, c: Trigger_Edge` inherit `Trigger_Edge`!
	cur_t := ""
	for gi := len(groups) - 1; gi >= 0; gi -= 1 {
		g := strings.trim_space(groups[gi])
		if colon := strings.index_byte(g, ':'); colon >= 0 {
			tp := strings.trim_space(g[colon + 1:])
			if eq := strings.index_byte(tp, '='); eq >= 0 {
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
		out[i] = strings.clone(_clean_type_name(rt), allocator)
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
	if is_imp && lhs_ident != "" {
		for s in buf_syms do if s.kind == .Field && s.name == lhs_ident && s.detail != "" do return true, _clean_type_name(s.detail)
		for s in pkg_syms do if s.kind == .Field && s.name == lhs_ident && s.detail != "" do return true, _clean_type_name(s.detail)
	}
	return is_imp, ""
}

// Collects all matching overload signatures for signature help cycling.
collect_call_overloads :: proc(callee, receiver: string, buf_syms, pkg_syms: []Indexed_Symbol, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)
	_push_sig :: proc(out: ^[dynamic]string, seen: ^map[string]bool, sig: string, alloc: mem.Allocator) {
		if sig == "" || !strings.contains(sig, "(") || (sig in seen^) do return
		seen^[sig] = true
		append(out, strings.clone(sig, alloc))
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
	if receiver != "" {
		for ce in engine.proc_catalog_entries_for_package(receiver, context.temp_allocator) {
			if ce.name == callee {
				_push_sig(&out, &seen, ce.sig, allocator)
			}
		}
	}
	if cat_e, found := engine.proc_catalog_find_entry(receiver, callee, context.temp_allocator); found {
		_push_sig(&out, &seen, cat_e.sig, allocator)
	}
	return out[:]
}

// Computes subtle end-of-line inferred `: Type` inlay hints for `name := expr` lines without explicit type annotations.
compute_eol_inlay_hints :: proc(src: string, local_types: map[string]string, allocator := context.temp_allocator) -> map[int]string {
	hints := make(map[int]string, 16, allocator)
	if len(src) == 0 do return hints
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
		t := ""
		if local_types != nil {
			t = local_types[lhs]
		}
		if t == "" {
			if strings.has_prefix(rhs, "hot.get_pos(") || strings.has_prefix(rhs, "hot.damp_vec3(") {
				t = "[3]f32"
			} else if strings.has_prefix(rhs, "hot.pos_ref(") {
				t = "^[3]f32"
			} else if strings.has_prefix(rhs, "hot.get_rot(") {
				t = "quaternion128"
			}
		}
		if t != "" && len(t) <= 32 {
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
