package decorator_gen

// decorator_gen: ECS prebuild module for decorators_generated.odin.
//
//   provide  - walk the decls, recognise struct decls whose fields carry
//              `decor:` struct tags, tag each with a Decorator_GenComp carrying the
//              per-type FieldDecorators (a nested [dynamic] owned by the world
//              for the run).
//   generate - join {decls, Decorator_GenComp}, rebuild TypeDecorators rows,
//              sort, build decorators_generated.odin, emit it (gen_db writes).
//
// String-building output is identical to the previous collect/generate version.

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import db "../gen_db"
import "../gen_facts"

DecoratorCall :: struct {
	call_with_ctx: string, // e.g. `header(ctx, text="Hello")`
	is_button:     bool,   // buttons are position-sorted by row, not tag order
	row:           int,    // button row: >= 0 above the field, < 0 below
}

FieldDecorators :: struct {
	field_name: string,
	calls:      [dynamic]DecoratorCall,
	// The `decor:` tags as written, with the file and line of the field they
	// sit on, rendered by gen_facts.tag_origin. A decorator draws part of the
	// field's row, so debug tooltips show this while that row draws.
	origin:     string,
}

TypeDecorators :: struct {
	pkg_name:  string,
	pkg_path:  string,
	type_name: string,
	fields:    [dynamic]FieldDecorators,
}

// Decorator_GenComp marks a DeclInfo entity as a struct with decorator tags and
// carries the per-type data the generator needs. The nested [dynamic] arrays
// are owned by the world for the run and rebuilt into rows by generate.
Decorator_GenComp :: struct {
	pkg_name: string,
	pkg_path: string,
	fields:   [dynamic]FieldDecorators,
}


@(init)
_register :: proc "contextless" () {
	db.provider("decorator/provide", provide)
	db.generator("decorator/generate", generate)
}


// Writes call line verbatim to builder — struct tags are already unquoted once by
// StructFieldTag, so \" inside string literals must stay escaped for valid Odin syntax
// and to prevent quote-breakout code injection.
_write_call_line :: proc(b: ^strings.Builder, call_with_ctx: string) {
	strings.write_string(b, "\t\t")
	strings.write_string(b, call_with_ctx)
	strings.write_string(b, "\n")
}

// Finds `needle` in `s` outside `"..."` string literals. When `ident_boundary` is true,
// the character immediately preceding the match must not be an identifier character.
@(private = "file")
_find_unquoted :: proc(s: string, needle: string, ident_boundary := false) -> int {
	if len(needle) == 0 || len(needle) > len(s) do return -1
	in_str := false
	esc := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			}
			continue
		}
		if c == '"' {
			in_str = true
			continue
		}
		if i + len(needle) <= len(s) && s[i:i + len(needle)] == needle {
			if ident_boundary && i > 0 {
				p := s[i - 1]
				if (p >= 'a' && p <= 'z') || (p >= 'A' && p <= 'Z') || (p >= '0' && p <= '9') || p == '_' {
					continue
				}
			}
			return i
		}
	}
	return -1
}

// `button(proc_name, args...)` references a PROC, not a literal — qualify it
// with the component's package so the generated file compiles the reference
// (a renamed proc then fails the build there), and default the label to the
// proc name when the tag doesn't set one. Also extracts `row` so emission can
// position-sort buttons (row >= 0 above the field, < 0 below).
_rewrite_button_call :: proc(rest: string, pkg_name: string) -> (call: string, row: int) {
	// rest is everything after "button(" e.g. `tank_fire, label="Fire", row=0)`
	end := _find_unquoted(rest, ",")
	tail: string
	proc_name: string
	if end < 0 {
		close := _find_unquoted(rest, ")")
		if close < 0 do return "", 0
		proc_name = strings.trim_space(rest[:close])
		tail = ")"
	} else {
		proc_name = strings.trim_space(rest[:end])
		tail = rest[end:] // ", label=..., row=...)"
	}
	if !_is_valid_decor_ident(proc_name) do return "", 0
	if ri := _find_unquoted(tail, "row=", ident_boundary = true); ri >= 0 {
		rv := strings.trim_left_space(tail[ri + len("row="):])
		re := 0
		for re < len(rv) && (rv[re] == '-' || (rv[re] >= '0' && rv[re] <= '9')) do re += 1
		if v, rok := strconv.parse_int(rv[:re]); rok do row = v
	}
	qualified := proc_name
	if pkg_name != "" && pkg_name != "inspector" {
		qualified = fmt.tprintf("%s.%s", pkg_name, proc_name)
	}
	if _find_unquoted(tail, "label=", ident_boundary = true) < 0 {
		tail = fmt.tprintf(", label=%q%s", proc_name, tail)
	}
	return fmt.tprintf("decorator_button(ctx, %s%s", qualified, tail), row
}

@(private = "file")
_is_valid_decor_ident :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || (i > 0 && c >= '0' && c <= '9')
		if !ok do return false
	}
	return true
}

// Scans from the opening `(` of a decorator call to its matching `)` in an already-unquoted
// struct tag, respecting Odin `"..."` string escapes while rejecting unquoted statement
// separators (`;`, `}`, `\n`, `\r`) to prevent raw code injection.
@(private = "file")
_scan_decor_arg_list :: proc(s: string) -> (end_inclusive: int, ok: bool) {
	if len(s) == 0 || s[0] != '(' do return 0, false
	depth := 0
	in_str := false
	esc := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			} else if c == '\n' || c == '\r' {
				return 0, false
			}
			continue
		}
		if c == '"' {
			in_str = true
		} else if c == '(' {
			depth += 1
		} else if c == ')' {
			depth -= 1
			if depth == 0 do return i, true
		} else if c == ';' || c == '}' || c == '\n' || c == '\r' {
			return 0, false
		}
	}
	return 0, false
}

// `raw` is every decor: value of the tag as written, joined — what debug tooltips
// shows as the origin of the field's decorators.
parse_decor_calls_from_tag :: proc(tag: string, pkg_name: string) -> (out: [dynamic]DecoratorCall, raw: string) {
	calls: [dynamic]DecoratorCall
	defer if len(calls) > 0 do delete(calls)
	raw_b := strings.builder_make()

	key := "decor:"
	pos := 0
	for {
		i := strings.index(tag[pos:], key)
		if i < 0 do break
		start := pos + i + len(key)
		pos = start
		// Skip leading whitespace before decorator name
		for pos < len(tag) && (tag[pos] == ' ' || tag[pos] == '\t') {
			pos += 1
		}
		ident_start := pos
		for pos < len(tag) {
			c := tag[pos]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
				pos += 1
			} else {
				break
			}
		}
		decor_name := tag[ident_start:pos]
		if !_is_valid_decor_ident(decor_name) do continue

		val: string
		has_parens := false
		if pos < len(tag) && tag[pos] == '(' {
			close_rel, ok := _scan_decor_arg_list(tag[pos:])
			if !ok {
				pos += 1
				continue
			}
			val = tag[ident_start : pos + close_rel + 1]
			pos = pos + close_rel + 1
			has_parens = true
		} else {
			val = decor_name
		}

		if strings.builder_len(raw_b) > 0 do strings.write_byte(&raw_b, ' ')
		strings.write_string(&raw_b, "decor:")
		strings.write_string(&raw_b, val)

		if has_parens {
			paren := len(decor_name)
			if decor_name == "button" {
				call, row := _rewrite_button_call(val[paren+1:], pkg_name)
				if call != "" do append(&calls, DecoratorCall{call_with_ctx = call, is_button = true, row = row})
				continue
			}
			proc_name := fmt.tprintf("decorator_%s", decor_name)
			rest := val[paren+1:]
			call_with_ctx: string
			if len(rest) > 0 && rest[0] == ')' {
				call_with_ctx = fmt.tprintf("%s(ctx)", proc_name)
			} else {
				// Only pass `ctx=ctx` when the FIRST argument itself is named (`k=v`),
				// so mixed positional+named calls like `(1, label="hi")` stay valid Odin `(ctx, 1, label="hi")`.
				first_arg := rest
				if comma := _find_unquoted(rest, ","); comma >= 0 {
					first_arg = rest[:comma]
				}
				if _find_unquoted(first_arg, "=") >= 0 {
					call_with_ctx = fmt.tprintf("%s(ctx=ctx, %s", proc_name, rest)
				} else {
					call_with_ctx = fmt.tprintf("%s(ctx, %s", proc_name, rest)
				}
			}
			append(&calls, DecoratorCall{call_with_ctx = call_with_ctx})
		} else {
			append(&calls, DecoratorCall{call_with_ctx = fmt.tprintf("decorator_%s(ctx)", decor_name)})
		}
	}

	result: [dynamic]DecoratorCall
	for c in calls do append(&result, c)
	return result, strings.to_string(raw_b)
}

provide :: proc(w: ^db.World) -> bool {
	_decorators := db.get_or_create_comps(w, Decorator_GenComp)
	decls       := db.get_comps_DeclInfo()
	field_comps := db.get_comps(w, gen_facts.Fields_GenComp)

	m := db.all_of(db.r(decls), db.r(field_comps)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		if decl.name == "" do continue

		struct_fields := db.get(field_comps, entity).fields

		fields: [dynamic]FieldDecorators
		has_any := false
		for sf in struct_fields {
			if sf.name == "" do continue
			calls, raw := parse_decor_calls_from_tag(sf.tag, decl.pkg.name)
			defer delete(calls)
			if len(calls) == 0 {
				append(&fields, FieldDecorators{field_name = sf.name})
				continue
			}
			has_any = true
			origin := gen_facts.tag_origin(
				raw,
				gen_facts.decl_rel_path(decl),
				sf.line,
				fmt.aprintf("%s.%s", decl.name, sf.name),
			)
			fd: FieldDecorators = {field_name = sf.name, origin = origin}
			for c in calls do append(&fd.calls, c)
			append(&fields, fd)
		}
		if has_any {
			if decl.pkg_path == "haati/editor" {
				fmt.eprintf("decorator_gen: %s in haati/editor cannot use decor: tags (would create editor <-> inspector import cycle)\n", decl.name)
				for fd in fields do delete(fd.calls)
				delete(fields)
				return false
			}
			db.set(_decorators, entity, Decorator_GenComp{pkg_name = decl.pkg.name, pkg_path = decl.pkg_path, fields = fields})
		} else {
			for fd in fields do delete(fd.calls)
			delete(fields)
		}
	}
	return true
}

generate :: proc(w: ^db.World) -> bool {
	entries: [dynamic]TypeDecorators
	defer delete(entries)

	decls := db.get_comps_DeclInfo()
	_decorators := db.get_comps(w, Decorator_GenComp)
	m := db.all_of(db.r(decls), db.r(_decorators)); defer db.matcher_destroy(&m)
	for entity in db.matched(w, &m) {
		decl := db.get(decls, entity)
		deco := db.get(_decorators, entity)
		append(&entries, TypeDecorators{
			pkg_name  = deco.pkg_name,
			pkg_path  = deco.pkg_path,
			type_name = decl.name,
			fields    = deco.fields,
		})
	}

	// Preserve previous collect_finalize ordering: sort by (pkg_name, type_name).
	slice.sort_by(entries[:], proc(a, b: TypeDecorators) -> bool {
		if a.pkg_name != b.pkg_name do return a.pkg_name < b.pkg_name
		return a.type_name < b.type_name
	})

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "package inspector\n\n")
	packages_used: map[string]string // declared name -> pkg_path
	defer delete(packages_used)
	for e in entries {
		if e.pkg_name != "" && e.pkg_name != "inspector" do packages_used[e.pkg_name] = e.pkg_path
	}
	import_pkgs: [dynamic]string
	defer delete(import_pkgs)
	for pkg in packages_used {
		append(&import_pkgs, pkg)
	}
	slice.sort(import_pkgs[:])
	for pkg in import_pkgs {
		// Engine sits beside the editor; every other decorated type lives in
		// an installed package (app included) reached via the collection, at
		// its pkg_path (subpackages live below their folder name).
		p := packages_used[pkg]
		if pkg == "engine" {
			fmt.sbprintf(&b, "import \"../../%s\"\n", pkg)
		} else if strings.has_prefix(p, "haati/") {
			fmt.sbprintf(&b, "import %s \"haati:%s\"\n", pkg, p[len("haati/"):])
		} else if p != "" {
			rel := gen_facts.resolve_import_path("haati/editor/inspector", p)
			fmt.sbprintf(&b, "import %s %q\n", pkg, rel)
		}
	}
	if len(import_pkgs) > 0 do strings.write_string(&b, "\n")
	strings.write_string(&b, "// Code generated by decorator_gen. Do not edit.\n\n")

	for e in entries {
		sym_prefix := e.pkg_name != "" ? fmt.tprintf("%s__%s", e.pkg_name, e.type_name) : e.type_name
		type_prefix := fmt.tprintf("__decorator__%s__", sym_prefix)
		type_slice_name := fmt.tprintf("__decorators__%s", sym_prefix)
		origin_slice_name := fmt.tprintf("__decorator_origins__%s", sym_prefix)

		for fd in e.fields {
			if len(fd.calls) == 0 do continue
			proc_name := fmt.tprintf("%s%s", type_prefix, fd.field_name)
			strings.write_string(&b, proc_name)
			strings.write_string(&b, " :: proc(ctx: ^DrawContext) {\n")

			// Buttons are position-sorted by row (HIGHER row renders HIGHER on
			// screen): row >= 0 rows stack above the field in the pre pass,
			// row < 0 rows below it in the post pass. Non-button decorators
			// keep tag order; the above-field button block sits where the
			// first button appeared in the tag. Ties (same row) keep tag order
			// left-to-right on the shared line.
			above: [dynamic]DecoratorCall
			below: [dynamic]DecoratorCall
			others: [dynamic]DecoratorCall
			defer { delete(above); delete(below); delete(others) }
			first_button := -1
			for c in fd.calls {
				if c.is_button {
					if first_button < 0 do first_button = len(others)
					if c.row >= 0 do append(&above, c)
					else do append(&below, c)
				} else {
					append(&others, c)
				}
			}
			slice.stable_sort_by(above[:], proc(a, b: DecoratorCall) -> bool { return a.row > b.row })
			slice.stable_sort_by(below[:], proc(a, b: DecoratorCall) -> bool { return a.row > b.row })

			if len(above) == 0 && len(below) == 0 && len(others) == 1 {
				fmt.sbprintf(&b, "\t%s\n", others[0].call_with_ctx)
			} else {
				strings.write_string(&b, "\tif ctx.is_pre {\n")
				insert_at := first_button < 0 ? len(others) : first_button
				for c, ci in others {
					if ci == insert_at do for a in above do _write_call_line(&b, a.call_with_ctx)
					_write_call_line(&b, c.call_with_ctx)
				}
				if insert_at == len(others) do for a in above do _write_call_line(&b, a.call_with_ctx)
				strings.write_string(&b, "\t} else {\n")
				// Non-buttons run reversed (push/pop symmetry: readonly's End,
				// tooltip against the just-drawn field), THEN the below-field rows.
				for i := len(others) - 1; i >= 0; i -= 1 do _write_call_line(&b, others[i].call_with_ctx)
				for c in below do _write_call_line(&b, c.call_with_ctx)
				strings.write_string(&b, "\t}\n")
			}
			strings.write_string(&b, "}\n\n")
		}

		strings.write_string(&b, type_slice_name)
		strings.write_string(&b, ": []DecoratorProc\n")
		fmt.sbprintf(&b, "%s: []string\n\n", origin_slice_name)
	}

	strings.write_string(&b, "init_decorators :: proc() {\n")
	for e in entries {
		sym_prefix := e.pkg_name != "" ? fmt.tprintf("%s__%s", e.pkg_name, e.type_name) : e.type_name
		type_slice_name := fmt.tprintf("__decorators__%s", sym_prefix)
		origin_slice_name := fmt.tprintf("__decorator_origins__%s", sym_prefix)
		type_prefix := fmt.tprintf("__decorator__%s__", sym_prefix)
		qual := e.type_name
		if e.pkg_name != "" && e.pkg_name != "inspector" do qual = fmt.tprintf("%s.%s", e.pkg_name, e.type_name)
		n := len(e.fields)
		fmt.sbprintf(&b, "\t%s = make([]DecoratorProc, %d)\n", type_slice_name, n)
		fmt.sbprintf(&b, "\t%s = make([]string, %d)\n", origin_slice_name, n)
		for fd, idx in e.fields {
			if len(fd.calls) == 0 do continue
			fmt.sbprintf(&b, "\t%s[%d] = %s%s\n", type_slice_name, idx, type_prefix, fd.field_name)
			fmt.sbprintf(&b, "\t%s[%d] = %q\n", origin_slice_name, idx, fd.origin)
		}
		strings.write_string(&b, "\tdecorator_registry[typeid_of(")
		strings.write_string(&b, qual)
		strings.write_string(&b, ")] = ")
		strings.write_string(&b, type_slice_name)
		strings.write_string(&b, "\n")
		fmt.sbprintf(&b, "\tdecorator_origin_registry[typeid_of(%s)] = %s\n", qual, origin_slice_name)
	}
	strings.write_string(&b, "}\n")

	db.emit(w, "haati/editor/inspector/decorators_generated.odin", strings.to_string(b))
	return true
}
