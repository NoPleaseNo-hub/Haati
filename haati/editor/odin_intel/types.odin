package odin_intel

// =============================================================================
// L0 PURE-ODIN SEMANTIC ENGINE — CORE TYPES & POSITION HELPERS (`types.odin`)
// =============================================================================
// Layer: L0 Leaf (imports `base:*` and `core:*` ONLY; zero JSON, zero ImGui).
// Shared single source of truth for Code Studio, Blueprint Studio, Proc_Catalog,
// and headless tests.

import "core:odin/ast"
import "core:path/filepath"
import "core:strings"

// 1-based line and 1-based byte column (matching Odin compiler diagnostics).
Pos :: struct {
	line: int,
	col:  int,
}

Range :: struct {
	start: Pos,
	end:   Pos,
}

Byte_Span :: struct {
	start: int,
	end:   int,
}

Diagnostic_Severity :: enum u8 {
	Error   = 0,
	Warning = 1,
	Hint    = 2,
}

Diagnostic :: struct {
	file:       string,
	line:       int,
	col:        int,
	end_col:    int,
	offset:     int,
	severity:   Diagnostic_Severity,
	message:    string,
}

Text_Edit :: struct {
	start_off: int,
	end_off:   int,
	new_text:  string,
}

Import_Decl_Info :: struct {
	alias:       string, // Explicit alias or derived package base name (`"linalg"`, `"hot"`, `"fmt"`)
	full_path:   string, // Unquoted import path (`"core:math/linalg"`, `"haati:engine/hot_api"`, `"../lib"`)
	collection:  string, // Collection prefix before `:` if any (`"core"`, `"haati"`, `"project"`), else `""`
	rel_path:    string, // Path after `:` (or full relative path if no `:`)
	line:        int,
	offset:      int,
	end_offset:  int,
	is_using:    bool,
	node:        ^ast.Import_Decl,
}

is_ident_start :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

is_ident_byte :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

// Normalizes a filesystem path into a canonical forward-slash key (lowercased on Windows).
canonical_path_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	if path == "" do return ""
	cleaned, err := filepath.clean(path, context.temp_allocator)
	p := err == nil ? cleaned : path
	fwd, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
	when ODIN_OS == .Windows {
		return strings.to_lower(fwd, allocator)
	} else {
		return strings.clone(fwd, allocator)
	}
}

// Safely slices `src` covered by `node`.
ast_slice :: proc(src: string, node: ^ast.Node) -> string {
	if node == nil || len(src) == 0 do return ""
	start := node.pos.offset
	// Odin's parser anchors Array/Dynamic_Array/Pointer `pos` at `[` or `^`, after
	// any leading `#simd`/`#soa`/`#sparse` directive stored in `.tag`.
	#partial switch n in node.derived {
	case ^ast.Array_Type:
		if n.tag != nil && n.tag.pos.offset < start do start = n.tag.pos.offset
	case ^ast.Dynamic_Array_Type:
		if n.tag != nil && n.tag.pos.offset < start do start = n.tag.pos.offset
	case ^ast.Fixed_Capacity_Dynamic_Array_Type:
		if n.tag != nil && n.tag.pos.offset < start do start = n.tag.pos.offset
	case ^ast.Pointer_Type:
		if n.tag != nil && n.tag.pos.offset < start do start = n.tag.pos.offset
	}
	s := clamp(start, 0, len(src))
	e := clamp(node.end.offset, s, len(src))
	return src[s:e]
}

// Returns true if byte `offset` lies within `[node.pos.offset, node.end.offset]` (inclusive).
node_contains_offset :: #force_inline proc(node: ^ast.Node, offset: int) -> bool {
	if node == nil do return false
	return offset >= node.pos.offset && offset <= node.end.offset
}

// Returns the byte span `[start, end)` of the identifier touching `offset`.
ident_bounds_at :: proc(src: string, offset: int) -> (start, end: int, ok: bool) {
	if len(src) == 0 do return 0, 0, false
	p := clamp(offset, 0, len(src))
	if (p >= len(src) || !is_ident_byte(src[p])) && p > 0 && is_ident_byte(src[p - 1]) {
		p -= 1
	}
	if p >= len(src) || !is_ident_byte(src[p]) do return 0, 0, false
	s := p
	for s > 0 && is_ident_byte(src[s - 1]) do s -= 1
	e := p + 1
	for e < len(src) && is_ident_byte(src[e]) do e += 1
	if !is_ident_start(src[s]) do return 0, 0, false
	return s, e, true
}

// Converts a byte offset in `src` to 1-based `(line, col)`.
offset_to_pos :: proc(src: string, offset: int) -> Pos {
	p := clamp(offset, 0, len(src))
	ln := 1
	ls := 0
	for i := 0; i < p; i += 1 {
		if src[i] == '\n' {
			ln += 1
			ls = i + 1
		}
	}
	return Pos{line = ln, col = (p - ls) + 1}
}

// Converts 1-based `(line, col)` to a byte offset clamped to `[0, len(src)]`.
pos_to_offset :: proc(src: string, pos: Pos) -> int {
	target_ln := max(pos.line, 1)
	target_col := max(pos.col, 1)
	cur_ln := 1
	ls := 0
	for i := 0; i < len(src) && cur_ln < target_ln; i += 1 {
		if src[i] == '\n' {
			cur_ln += 1
			ls = i + 1
		}
	}
	le := ls
	for le < len(src) && src[le] != '\n' && src[le] != '\r' do le += 1
	return clamp(ls + (target_col - 1), ls, le)
}

// Derives Odin's default import alias from an import path (`"core:math/linalg"` -> `"linalg"`).
derive_import_alias :: proc(explicit_name, full_path: string) -> string {
	if explicit_name != "" do return explicit_name
	p := strings.trim(full_path, "\"` \t")
	if colon := strings.index_byte(p, ':'); colon >= 0 {
		p = p[colon + 1:]
	}
	p = strings.trim_right(p, "/\\")
	if sl := strings.last_index_any(p, "/\\"); sl >= 0 {
		p = p[sl + 1:]
	}
	return p
}

// Splits `"collection:sub/path"` into `(collection, sub/path)` or `("", rel)` for relative imports.
split_import_collection :: proc(full_path: string) -> (collection, rel_path: string) {
	p := strings.trim(full_path, "\"` \t")
	if colon := strings.index_byte(p, ':'); colon > 0 {
		return p[:colon], strings.trim_left(p[colon + 1:], "/\\")
	}
	return "", p
}
