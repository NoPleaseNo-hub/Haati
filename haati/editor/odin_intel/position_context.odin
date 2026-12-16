package odin_intel

// =============================================================================
// EXACT AST CURSOR POSITION CONTEXT + BROKEN-SYNTAX RECOVERY (`position_context.odin`)
// =============================================================================
// Modeled on OLS `position_context.odin`: walks `doc.ast_file` to pinpoint the
// exact syntactic context of the cursor (enclosing proc stack, call stack, active
// argument index, named field, selector chain, composite literal, implicit `.`,
// directive `#`, attribute `@(...)`, import path, switch/type-switch), PLUS
// mid-keystroke partial-expression re-parse fallback when syntax is incomplete.

import "base:runtime"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:strings"
import "core:unicode/utf8"

Position_Hint :: enum u8 {
	Completion,
	Signature_Help,
	Definition,
	Hover,
	References,
}

Position_Context :: struct {
	file:                   ast.File,
	offset:                 int,
	line:                   int,
	hint:                   Position_Hint,

	enclosing_proc:         ^ast.Proc_Lit,
	proc_stack:             [dynamic]^ast.Proc_Lit,
	calls:                  [dynamic]^ast.Call_Expr, // Outermost -> innermost enclosing calls
	active_call:            ^ast.Call_Expr,
	active_call_arg:        ^ast.Expr,
	active_call_arg_idx:    int,
	active_call_named_arg:  string,

	selector:               ^ast.Expr,          // Receiver expression before `.` or `->`
	selector_expr:          ^ast.Node,          // Full `Selector_Expr` or `Selector_Call_Expr`
	field:                  ^ast.Expr,          // Member ident after `.`
	identifier:             ^ast.Ident,
	implicit_dot:           bool,               // `.Foo` implicit enum/bitset selector
	arrow_call:             bool,               // `x->method(`
	in_string_lit:          bool,
	in_comment:             bool,

	comp_lit:               ^ast.Comp_Lit,
	parent_comp_lit:        ^ast.Comp_Lit,
	field_value:            ^ast.Field_Value,
	struct_type:            ^ast.Struct_Type,
	struct_field:           ^ast.Field,
	enum_type:              ^ast.Enum_Type,
	union_type:             ^ast.Union_Type,
	bit_set_type:           ^ast.Bit_Set_Type,
	bit_field_type:         ^ast.Bit_Field_Type,

	assign_stmt:            ^ast.Assign_Stmt,
	value_decl:             ^ast.Value_Decl,
	return_stmt:            ^ast.Return_Stmt,
	switch_stmt:            ^ast.Switch_Stmt,
	type_switch_stmt:       ^ast.Type_Switch_Stmt,
	case_clause:            ^ast.Case_Clause,
	import_decl:            ^ast.Import_Decl,
	attribute:              ^ast.Attribute,
	directive:              ^ast.Basic_Directive,
	binary_expr:            ^ast.Binary_Expr,
	type_cast:              ^ast.Type_Cast,
}

get_position_context :: proc(
	doc:       ^Document,
	offset:    int,
	hint:      Position_Hint = .Completion,
	allocator := context.temp_allocator,
) -> (pctx: Position_Context, ok: bool) {
	if doc == nil do return {}, false
	p := clamp(offset, 0, len(doc.src))
	pos := offset_to_pos(doc.src, p)

	pctx = Position_Context{
		file                = doc.ast_file,
		offset              = p,
		line                = pos.line,
		hint                = hint,
		active_call_arg_idx = -1,
		proc_stack          = make([dynamic]^ast.Proc_Lit, 0, 4, allocator),
		calls               = make([dynamic]^ast.Call_Expr, 0, 4, allocator),
	}

	// Check if cursor is inside a comment before walking AST
	pctx.in_comment = _is_offset_in_comment(doc.src, p)
	if pctx.in_comment do return pctx, true

	// Check imports directly
	for imp in doc.ast_file.imports {
		if node_contains_offset(imp, p) {
			pctx.import_decl = imp
			break
		}
	}

	// Walk all top-level declarations covering `p`
	for decl in doc.ast_file.decls {
		if decl == nil do continue
		for attr in _decl_attributes(decl) {
			if node_contains_offset(attr, p) {
				pctx.attribute = attr
				_walk_position_node(attr, &pctx)
				return pctx, true
			}
		}
		if node_contains_offset(decl, p) {
			_walk_position_node(decl, &pctx)
			break
		}
	}

	// Compute active call argument index & named argument if inside a call
	if pctx.active_call != nil {
		pctx.active_call_arg_idx, pctx.active_call_named_arg = _compute_call_arg_index(doc.src, pctx.active_call, p)
	}

	// Graceful mid-typing fallback when the AST broke around an incomplete `.` / `->` / `(` / `,` / `{`
	if (hint == .Completion || hint == .Signature_Help) && pctx.selector == nil && pctx.field == nil && !pctx.in_string_lit {
		_fallback_incomplete_selector(doc, &pctx, allocator)
	}
	if (hint == .Signature_Help || hint == .Completion) && pctx.active_call == nil && !pctx.in_string_lit {
		_fallback_incomplete_call(doc, &pctx, allocator)
	}
	if (hint == .Signature_Help || hint == .Completion) && pctx.comp_lit == nil && !pctx.in_string_lit {
		_fallback_incomplete_comp_lit(doc, &pctx, allocator)
	}

	return pctx, true
}

@(private = "file")
_decl_attributes :: proc(decl: ^ast.Stmt) -> []^ast.Attribute {
	if decl == nil do return nil
	#partial switch v in decl.derived_stmt {
	case ^ast.Value_Decl:          return v.attributes[:]
	case ^ast.Import_Decl:         return v.attributes[:]
	case ^ast.Foreign_Block_Decl:  return v.attributes[:]
	case ^ast.Foreign_Import_Decl: return v.attributes[:]
	}
	return nil
}

@(private = "file")
_node_attributes :: proc(n: ^ast.Node) -> []^ast.Attribute {
	if n == nil do return nil
	#partial switch v in n.derived {
	case ^ast.Value_Decl:          return v.attributes[:]
	case ^ast.Import_Decl:         return v.attributes[:]
	case ^ast.Foreign_Block_Decl:  return v.attributes[:]
	case ^ast.Foreign_Import_Decl: return v.attributes[:]
	}
	return nil
}

@(private = "file")
_walk_position_node :: proc(node: ^ast.Node, pctx: ^Position_Context) {
	if node == nil do return
	p := pctx.offset

	visitor := ast.Visitor{
		data = pctx,
		visit = proc(v: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
			if n == nil do return nil
			ctx := (^Position_Context)(v.data)
			pos := ctx.offset

			// Fast prune: skip subtrees whose byte range does not touch `pos`
			// Allow same-line trailing-cursor tolerance ONLY for enclosing decl/stmt/comp-lit containers
			// (never for `Field_Value` or leaf exprs, so `Foo{ a = 1, |` does not match `a = 1`!).
			allow_line_tail := false
			if (ctx.hint == .Completion || ctx.hint == .Signature_Help) && n.pos.line == ctx.line && pos >= n.pos.offset {
				#partial switch _ in n.derived {
				case ^ast.Value_Decl, ^ast.Assign_Stmt, ^ast.Return_Stmt, ^ast.Case_Clause, ^ast.Comp_Lit, ^ast.Block_Stmt, ^ast.Proc_Lit:
					allow_line_tail = true
				}
			}
			if !node_contains_offset(n, pos) && !allow_line_tail {
				// Allow declarations whose leading attributes touch `pos`
				has_attr_hit := false
				for a in _node_attributes(n) {
					if node_contains_offset(a, pos) {
						has_attr_hit = true
						break
					}
				}
				if !has_attr_hit do return nil
			}

			#partial switch d in n.derived {
			case ^ast.Ident:
				ctx.identifier = d
			case ^ast.Basic_Lit:
				if d.tok.kind == .String {
					if pos > d.pos.offset && pos < d.end.offset {
						ctx.in_string_lit = true
					}
				}
			case ^ast.Basic_Directive:
				ctx.directive = d
			case ^ast.Attribute:
				ctx.attribute = d
			case ^ast.Import_Decl:
				ctx.import_decl = d
			case ^ast.Proc_Lit:
				ctx.enclosing_proc = d
				append(&ctx.proc_stack, d)
			case ^ast.Value_Decl:
				ctx.value_decl = d
			case ^ast.Assign_Stmt:
				ctx.assign_stmt = d
			case ^ast.Return_Stmt:
				ctx.return_stmt = d
			case ^ast.Switch_Stmt:
				ctx.switch_stmt = d
			case ^ast.Type_Switch_Stmt:
				ctx.type_switch_stmt = d
			case ^ast.Case_Clause:
				ctx.case_clause = d
			case ^ast.Binary_Expr:
				ctx.binary_expr = d
			case ^ast.Type_Cast:
				ctx.type_cast = d
			case ^ast.Struct_Type:
				ctx.struct_type = d
			case ^ast.Field:
				if ctx.struct_type != nil && ctx.struct_type.fields != nil && node_contains_offset(ctx.struct_type, pos) {
					for sf in ctx.struct_type.fields.list {
						if sf == d {
							ctx.struct_field = d
							break
						}
					}
				}
			case ^ast.Enum_Type:
				ctx.enum_type = d
			case ^ast.Union_Type:
				ctx.union_type = d
			case ^ast.Bit_Set_Type:
				ctx.bit_set_type = d
			case ^ast.Bit_Field_Type:
				ctx.bit_field_type = d
			case ^ast.Comp_Lit:
				if ctx.comp_lit != nil {
					ctx.parent_comp_lit = ctx.comp_lit
				}
				ctx.comp_lit = d
			case ^ast.Field_Value:
				ctx.field_value = d
			case ^ast.Implicit_Selector_Expr:
				ctx.implicit_dot = true
				ctx.field = d.field
			case ^ast.Selector_Expr:
				ctx.selector = d.expr
				ctx.selector_expr = d
				ctx.field = d.field
				ctx.arrow_call = (d.op.kind == .Arrow_Right)
			case ^ast.Selector_Call_Expr:
				ctx.selector = d.expr
				ctx.selector_expr = d
				ctx.arrow_call = true
				if d.call != nil {
					if d.call.expr != nil {
						if fid, ok_fid := d.call.expr.derived_expr.(^ast.Ident); ok_fid {
							ctx.field = fid
						}
					}
					if pos >= d.call.open.offset && pos <= d.call.close.offset {
						ctx.active_call = d.call
						append(&ctx.calls, d.call)
					}
				}
			case ^ast.Call_Expr:
				if pos > d.open.offset && (d.close.offset <= d.open.offset || pos <= d.close.offset) {
					ctx.active_call = d
					append(&ctx.calls, d)
					for arg in d.args {
						if node_contains_offset(arg, pos) {
							ctx.active_call_arg = arg
							break
						}
					}
				}
			}
			return v
		},
	}
	ast.walk(&visitor, node)
	_ = p
}

// Counts active 0-based parameter index inside `call` cleanly across `Bad_Expr` mid-typing gaps!
@(private = "file")
_compute_call_arg_index :: proc(src: string, call: ^ast.Call_Expr, offset: int) -> (arg_idx: int, named: string) {
	if call == nil do return -1, ""
	open_off := call.open.offset
	if offset <= open_off do return -1, ""

	// Check if cursor sits inside a named `field = value` argument
	for arg in call.args {
		if arg == nil do continue
		if node_contains_offset(arg, offset) {
			if fv, is_fv := arg.derived_expr.(^ast.Field_Value); is_fv && fv.field != nil {
				if id, is_id := fv.field.derived_expr.(^ast.Ident); is_id {
					named = id.name
				}
			}
		}
	}

	// Count top-level commas between `call.open.offset + 1` and `offset` (immune to `Bad_Expr` AST loss!)
	dp, db, dc := 0, 0, 0
	in_dq, in_sq, in_bt, esc := false, false, false, false
	commas := 0
	end_scan := min(offset, len(src))
	for i := clamp(open_off + 1, 0, end_scan); i < end_scan; i += 1 {
		c := src[i]
		if in_bt { if c == '`' { in_bt = false }; continue }
		if in_dq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '"' { in_dq = false }; continue }
		if in_sq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '\'' { in_sq = false }; continue }
		if c == '/' && i + 1 < end_scan && src[i + 1] == '/' {
			for i < end_scan && src[i] != '\n' do i += 1
			continue
		}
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
		case ',':
			if dp == 0 && db == 0 && dc == 0 do commas += 1
		}
	}
	return commas, named
}

@(private = "file")
_silent_fallback_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

// Parses an arbitrary Odin expression fragment in `allocator` for incomplete-syntax recovery.
@(private = "file")
_parse_expr_fragment :: proc(full_src: string, start_off, end_off: int, line_1based: int, allocator: runtime.Allocator) -> ^ast.Expr {
	s := clamp(start_off, 0, len(full_src))
	e := clamp(end_off, s, len(full_src))
	if e <= s do return nil

	line_off := s
	for line_off > 0 && full_src[line_off - 1] != '\n' do line_off -= 1

	prev_a := context.allocator
	context.allocator = allocator
	defer context.allocator = prev_a

	f := new(ast.File, allocator)
	if exceeds_parse_nesting_depth(full_src[s:e]) do return nil
	f.src = full_src[:e]
	p := parser.Parser{
		err   = _silent_fallback_err,
		warn  = _silent_fallback_err,
		flags = {.Optional_Semicolons},
		file  = f,
	}
	tokenizer.init(&p.tok, f.src, "", _silent_fallback_err)
	p.tok.ch          = ' '
	p.tok.line_count  = max(line_1based, 1)
	p.tok.line_offset = line_off
	p.tok.offset      = s
	p.tok.read_offset = s
	tokenizer.advance_rune(&p.tok)
	if p.tok.ch == utf8.RUNE_BOM do tokenizer.advance_rune(&p.tok)
	parser.advance_token(&p)
	return parser.parse_expr(&p, true)
}

// Mid-typing fallback for trailing `expr.` / `expr->` / `.` when full-file parse failed on that line.
@(private = "file")
_fallback_incomplete_selector :: proc(doc: ^Document, pctx: ^Position_Context, allocator: runtime.Allocator) {
	src := doc.src
	p := pctx.offset
	if p <= 0 || p > len(src) do return

	// Skip partial identifier being typed after `.`
	dot_end := p
	for dot_end > 0 && is_ident_byte(src[dot_end - 1]) do dot_end -= 1
	if dot_end <= 0 do return

	is_arrow := false
	recv_end := dot_end
	if src[dot_end - 1] == '.' {
		// Guard against `..` range/variadic operator
		if dot_end >= 2 && src[dot_end - 2] == '.' do return
		recv_end = dot_end - 1
	} else if dot_end >= 2 && src[dot_end - 2] == '-' && src[dot_end - 1] == '>' {
		is_arrow = true
		recv_end = dot_end - 2
	} else {
		return
	}

	// Scan backward to start of receiver expression (respecting balanced `()`, `[]`)
	dp, db := 0, 0
	i := recv_end - 1
	for i >= 0 {
		c := src[i]
		if c == ')' { dp += 1; i -= 1; continue }
		if c == '(' {
			if dp == 0 do break
			dp -= 1; i -= 1; continue
		}
		if c == ']' { db += 1; i -= 1; continue }
		if c == '[' {
			if db == 0 do break
			db -= 1; i -= 1; continue
		}
		if dp > 0 || db > 0 { i -= 1; continue }
		if is_ident_byte(c) || c == '.' || c == '^' {
			i -= 1
			continue
		}
		if c == '>' && i > 0 && src[i - 1] == '-' {
			i -= 2
			continue
		}
		break
	}
	recv_start := i + 1
	if recv_start >= recv_end {
		// Standalone leading `.` (implicit enum selector!)
		if !is_arrow {
			pctx.implicit_dot = true
		}
		return
	}

	if expr := _parse_expr_fragment(src, recv_start, recv_end, pctx.line, allocator); expr != nil {
		pctx.selector = expr
		pctx.arrow_call = is_arrow
		if p > dot_end {
			if fid := _parse_expr_fragment(src, dot_end, p, pctx.line, allocator); fid != nil {
				pctx.field = fid
			}
		}
	}
}

// Mid-typing fallback for unclosed `foo(arg1, ` calls where the parser couldn't produce an `ast.Call_Expr`.
@(private = "file")
_fallback_incomplete_call :: proc(doc: ^Document, pctx: ^Position_Context, allocator: runtime.Allocator) {
	src := doc.src
	p := clamp(pctx.offset, 0, len(src))
	if p <= 1 do return

	dp, db, dc := 0, 0, 0
	in_dq, in_sq, in_bt := false, false, false
	open_at := -1
	commas := 0
	limit := max(0, p - 512)
	for i := p - 1; i >= limit; i -= 1 {
		c := src[i]
		if c == '`' { in_bt = !in_bt; continue }
		if in_bt do continue
		if c == '"' && (i == 0 || src[i - 1] != '\\') { in_dq = !in_dq; continue }
		if in_dq do continue
		if c == '\'' && (i == 0 || src[i - 1] != '\\') { in_sq = !in_sq; continue }
		if in_sq do continue
		switch c {
		case ')': dp += 1
		case '(':
			if dp > 0 {
				dp -= 1
			} else {
				open_at = i
			}
		case ']': db += 1
		case '[': if db > 0 do db -= 1
		case '}': dc += 1
		case '{': if dc > 0 do dc -= 1
		case ',':
			if dp == 0 && db == 0 && dc == 0 do commas += 1
		}
		if open_at >= 0 do break
	}
	if open_at <= 0 do return

	// Scan callee expression immediately before `open_at`
	ce := open_at
	for ce > 0 && (src[ce - 1] == ' ' || src[ce - 1] == '\t') do ce -= 1
	cs := ce
	for cs > 0 && (is_ident_byte(src[cs - 1]) || src[cs - 1] == '.' || src[cs - 1] == '^') do cs -= 1
	if ce <= cs do return

	callee_txt := src[cs:ce]
	switch callee_txt {
	case "if", "for", "switch", "proc", "when", "struct", "union", "enum", "cast", "transmute", "bit_set":
		return
	}

	callee_expr := _parse_expr_fragment(src, cs, ce, pctx.line, allocator)
	if callee_expr == nil do return

	synth := new(ast.Call_Expr, allocator)
	synth.derived = synth
	synth.derived_expr = synth
	synth.expr = callee_expr
	synth.open = tokenizer.Pos{offset = open_at, line = pctx.line}
	synth.close = tokenizer.Pos{offset = p, line = pctx.line}
	pctx.active_call = synth
	pctx.active_call_arg_idx = commas
	append(&pctx.calls, synth)
}

// Mid-typing fallback for unclosed composite literals `Hit_Info{ damage = 10, ` where parser dropped `Comp_Lit`.
@(private = "file")
_fallback_incomplete_comp_lit :: proc(doc: ^Document, pctx: ^Position_Context, allocator: runtime.Allocator) {
	src := doc.src
	p := clamp(pctx.offset, 0, len(src))
	if p <= 1 do return

	dp, db, dc := 0, 0, 0
	in_dq, in_sq, in_bt := false, false, false
	open_at := -1
	limit := max(0, p - 512)
	for i := p - 1; i >= limit; i -= 1 {
		c := src[i]
		if c == '`' { in_bt = !in_bt; continue }
		if in_bt do continue
		if c == '"' && (i == 0 || src[i - 1] != '\\') { in_dq = !in_dq; continue }
		if in_dq do continue
		if c == '\'' && (i == 0 || src[i - 1] != '\\') { in_sq = !in_sq; continue }
		if in_sq do continue
		switch c {
		case ')': dp += 1
		case '(': if dp > 0 do dp -= 1
		case ']': db += 1
		case '[': if db > 0 do db -= 1
		case '}': dc += 1
		case '{':
			if dc > 0 {
				dc -= 1
			} else {
				open_at = i
			}
		}
		if open_at >= 0 do break
	}
	if open_at <= 0 do return

	// Scan type expression immediately before `{` (`Hit_Info`, `pkg.Hit_Info`)
	te := open_at
	for te > 0 && (src[te - 1] == ' ' || src[te - 1] == '\t') do te -= 1
	ts := te
	for ts > 0 && (is_ident_byte(src[ts - 1]) || src[ts - 1] == '.') do ts -= 1
	if te <= ts do return
	t_txt := src[ts:te]
	switch t_txt {
	case "struct", "enum", "union", "bit_field", "if", "else", "for", "switch", "when", "defer", "proc", "where", "do", "or_else", "or_return", "or_break", "or_continue":
		return
	}
	// Reject procedure bodies whose return type sits directly before `{` (e.g. `foo :: proc() -> MyType { ... }`)
	prev := ts
	for prev > 0 && (src[prev - 1] == ' ' || src[prev - 1] == '\t' || src[prev - 1] == '^' || src[prev - 1] == ']' || src[prev - 1] == '[') {
		prev -= 1
	}
	if prev >= 2 && src[prev - 2 : prev] == "->" do return
	if prev > 0 && (src[prev - 1] == ')' || src[prev - 1] == ',') do return

	// Try parsing `TypeName{ <inside> }` as a clean expression fragment so `elems` are real `Field_Value` AST nodes!
	inner := src[open_at + 1 : p]
	if strings.contains(inner, ":=") || strings.contains(inner, "\n\treturn") || strings.contains(inner, "\n    return") || strings.contains(inner, "\n\tfor ") || strings.contains(inner, "\n\tif ") {
		return
	}
	wrapped := make([dynamic]u8, 0, len(t_txt) + len(inner) + 32, allocator)
	append(&wrapped, "package _f\n_ := ")
	append(&wrapped, t_txt)
	append(&wrapped, "{")
	append(&wrapped, inner)
	append(&wrapped, "}\n")

	pr := parser.default_parser()
	pr.err  = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	pr.warn = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	pr.flags = {.Optional_Semicolons}
	f := ast.File{src = string(wrapped[:]), fullpath = "<frag>"}
	if exceeds_parse_nesting_depth(f.src) do return
	prev_a := context.allocator
	context.allocator = allocator
	_ = parser.parse_file(&pr, &f)
	context.allocator = prev_a

	if len(f.decls) > 0 {
		if vd, is_vd := f.decls[0].derived_stmt.(^ast.Value_Decl); is_vd && len(vd.values) > 0 {
			if cl, is_cl := vd.values[0].derived_expr.(^ast.Comp_Lit); is_cl {
				// Rebase synthetic fragment offsets into real `doc.src` byte coordinates!
				_Rebase_Ctx :: struct {
					prefix_len:   int,
					type_end_syn: int,
					ts:           int,
					open_at:      int,
					src_len:      int,
					doc_path:     string,
				}
				rctx := _Rebase_Ctx{
					prefix_len   = len("package _f\n_ := "),
					type_end_syn = len("package _f\n_ := ") + len(t_txt),
					ts           = ts,
					open_at      = open_at,
					src_len      = len(src),
					doc_path     = doc.path,
				}
				rv := ast.Visitor{
					data = &rctx,
					visit = proc(vis: ^ast.Visitor, n: ^ast.Node) -> ^ast.Visitor {
						if n == nil do return nil
						c := (^_Rebase_Ctx)(vis.data)
						remap :: proc(off: int, c: ^_Rebase_Ctx) -> int {
							if off < c.type_end_syn {
								return clamp(c.ts + (off - c.prefix_len), 0, c.src_len)
							}
							return clamp(c.open_at + (off - c.type_end_syn), 0, c.src_len)
						}
						n.pos.offset = remap(n.pos.offset, c)
						n.end.offset = remap(n.end.offset, c)
						n.pos.file   = c.doc_path
						n.end.file   = c.doc_path
						return vis
					},
				}
				ast.walk(&rv, cl)
				pctx.comp_lit = cl
			}
		}
	}
}

@(private = "file")
_is_offset_in_comment :: proc(src: string, offset: int) -> bool {
	p := clamp(offset, 0, len(src))
	in_dq, in_sq, in_bt, esc := false, false, false, false
	block_depth := 0
	in_line := false
	for i := 0; i < p; i += 1 {
		c := src[i]
		nxt := i + 1 < len(src) ? src[i + 1] : byte(0)
		if in_line {
			if c == '\n' do in_line = false
			continue
		}
		if block_depth > 0 {
			if c == '/' && nxt == '*' {
				block_depth += 1
				i += 1
			} else if c == '*' && nxt == '/' {
				block_depth -= 1
				i += 1
			}
			continue
		}
		if in_bt { if c == '`' { in_bt = false }; continue }
		if in_dq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '"' { in_dq = false }; continue }
		if in_sq { if esc { esc = false; continue }; if c == '\\' { esc = true; continue }; if c == '\'' { in_sq = false }; continue }
		if c == '/' && nxt == '/' { in_line = true; i += 1; continue }
		if c == '/' && nxt == '*' { block_depth = 1; i += 1; continue }
		switch c {
		case '"':  in_dq = true
		case '\'': in_sq = true
		case '`':  in_bt = true
		}
	}
	return in_line || block_depth > 0
}
