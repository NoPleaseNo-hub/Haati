package catalog

// =============================================================================
// ZERO-JSON HAATI-KV <-> SCENE_TLV CODEC (`kv_tlv.odin`)
// =============================================================================
// L0 Leaf shared codec (imports `core:*` ONLY) powering:
//   1. Flat `key = value` plugin manifests (`haati.plugin`)
//   2. Structured Haati-KV (minimal TOML-subset) asset `.meta` sidecars
//   3. Zero-JSON `.meta` -> `HTSET001` (`Scene_TLV`) packing in `pack_assets`,
//      `asset_pipeline`, and `engine_editor/asset_pipeline`.
//
// Wire tags mirror `haati/engine/scene_tlv.odin` (`_TLV_Tag`) 1:1.

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

SETTINGS_BIN_MAGIC :: "HTSET001"

TLV_Tag :: enum u8 {
	Null    = 0,
	Boolean = 1,
	Integer = 2,
	Float   = 3,
	String  = 4,
	Array   = 5,
	Object  = 6,
}

_KV_MAX_DEPTH :: 64
_KV_MAX_ITEMS :: 1_000_000

// -----------------------------------------------------------------------------
// Flat KV Helpers (`haati.plugin`)
// -----------------------------------------------------------------------------

@(private = "file")
_kv_strip_bom :: #force_inline proc(s: string) -> string {
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		return s[3:]
	}
	return s
}

// Parses line-oriented `key = value` text. Rejects JSON (`{...}`).
// Comments (`#` or `;`) are recognized only at the start of a line so bare
// values (such as UTF-8 descriptions) keep `#`, `:`, `,`, and dashes verbatim.
kv_parse_flat :: proc(text: string, allocator := context.temp_allocator) -> (out: map[string]string, ok: bool) {
	out = make(map[string]string, 16, allocator)
	rest := _kv_strip_bom(text)
	saw_non_comment := false
	for raw_line in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw_line)
		if line == "" || line[0] == '#' || line[0] == ';' do continue
		if !saw_non_comment && line[0] == '{' {
			return nil, false
		}
		saw_non_comment = true
		eq := strings.index_byte(line, '=')
		if eq <= 0 do return nil, false
		key := strings.trim_space(line[:eq])
		val_raw := strings.trim_space(line[eq + 1:])
		if key == "" do return nil, false
		val := val_raw
		if len(val_raw) >= 2 && val_raw[0] == '"' {
			unesc, uok := _kv_unquote_whole(val_raw, allocator)
			if !uok do return nil, false
			val = unesc
		} else {
			val = strings.clone(val_raw, allocator)
		}
		out[strings.clone(key, allocator)] = val
	}
	return out, true
}

kv_split_list :: proc(val: string, allocator := context.temp_allocator) -> []string {
	if strings.trim_space(val) == "" do return nil
	out := make([dynamic]string, 0, 8, allocator)
	rest := val
	for seg in strings.split_iterator(&rest, ",") {
		item := strings.trim_space(seg)
		if item == "" do continue
		append(&out, strings.clone(item, allocator))
	}
	return out[:]
}

kv_parse_bool :: proc(val: string) -> bool {
	s := strings.trim_space(val)
	return s == "true" || s == "1"
}

kv_format_plugin_manifest :: proc(
	name, guid, description: string,
	dependencies: []string,
	editor_only, disabled_by_default: bool,
	allocator := context.temp_allocator,
) -> string {
	b := strings.builder_make(0, 256, allocator)
	fmt.sbprintf(&b, "name = %s\n", name)
	fmt.sbprintf(&b, "guid = %s\n", guid)
	if _kv_needs_quotes_flat(description) {
		strings.write_string(&b, "description = ")
		_kv_write_quoted(&b, description)
		strings.write_byte(&b, '\n')
	} else {
		fmt.sbprintf(&b, "description = %s\n", description)
	}
	strings.write_string(&b, "dependencies = ")
	for d, i in dependencies {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, d)
	}
	strings.write_byte(&b, '\n')
	if editor_only {
		strings.write_string(&b, "editor_only = true\n")
	}
	if disabled_by_default {
		strings.write_string(&b, "disabled_by_default = true\n")
	}
	return strings.to_string(b)
}

@(private = "file")
_kv_needs_quotes_flat :: proc(s: string) -> bool {
	if s == "" do return false
	if s[0] == ' ' || s[0] == '\t' || s[0] == '"' || s[0] == '#' || s[0] == ';' || s[0] == '{' || s[len(s) - 1] == ' ' || s[len(s) - 1] == '\t' {
		return true
	}
	for i in 0 ..< len(s) {
		if s[i] == '\n' || s[i] == '\r' do return true
	}
	return false
}

// -----------------------------------------------------------------------------
// Fast Top-Level `.meta` Header Scanner (Zero Allocations on Unescaped Lines)
// -----------------------------------------------------------------------------

kv_scan_meta_header :: proc(data: []u8) -> (guid: string, importer: string, has_importer: bool, ok: bool) {
	if len(data) == 0 do return "", "", false, false
	rest := _kv_strip_bom(string(data))
	saw_line := false
	for raw_line in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw_line)
		if line == "" || line[0] == '#' do continue
		if !saw_line && line[0] == '{' do return "", "", false, false
		saw_line = true
		if line[0] == '[' do break
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		key := strings.trim_space(line[:eq])
		val_raw := _kv_strip_inline_comment(strings.trim_space(line[eq + 1:]))
		val := _kv_slice_or_unquote(val_raw, context.temp_allocator)
		switch key {
		case "guid":
			guid = val
		case "importer":
			importer = val
			has_importer = val != ""
		}
	}
	return guid, importer, has_importer, guid != ""
}

// -----------------------------------------------------------------------------
// L0 Raw TLV Slice Helpers (Used by `pack_assets` & `kv_to_tlv`)
// -----------------------------------------------------------------------------

tlv_obj_get_field_raw :: proc(obj_tlv: []u8, key: string) -> (val_tlv: []u8, ok: bool) {
	if len(obj_tlv) < 5 || TLV_Tag(obj_tlv[0]) != .Object do return nil, false
	r := _Bin_R{buf = obj_tlv, pos = 1}
	cnt, cok := _br_u32(&r)
	if !cok do return nil, false
	for _ in 0 ..< cnt {
		k, kok := _br_str_slice(&r)
		if !kok do return nil, false
		start := r.pos
		if !_tlv_skip_one(&r, 0) do return nil, false
		if k == key do return r.buf[start:r.pos], true
	}
	return nil, false
}

tlv_decode_string_raw :: proc(val_tlv: []u8) -> (s: string, ok: bool) {
	if len(val_tlv) < 5 || TLV_Tag(val_tlv[0]) != .String do return "", false
	r := _Bin_R{buf = val_tlv, pos = 1}
	return _br_str_slice(&r)
}

@(private = "file")
_Bin_R :: struct {
	buf: []u8,
	pos: int,
}

@(private = "file")
_br_u8 :: proc(r: ^_Bin_R) -> (u8, bool) {
	if r.pos >= len(r.buf) do return 0, false
	v := r.buf[r.pos]
	r.pos += 1
	return v, true
}

@(private = "file")
_br_u32 :: proc(r: ^_Bin_R) -> (u32, bool) {
	if r.pos + 4 > len(r.buf) do return 0, false
	v, ok := endian.get_u32(r.buf[r.pos:r.pos + 4], .Little)
	if !ok do return 0, false
	r.pos += 4
	return v, true
}

@(private = "file")
_br_i64 :: proc(r: ^_Bin_R) -> (i64, bool) {
	if r.pos + 8 > len(r.buf) do return 0, false
	v, ok := endian.get_i64(r.buf[r.pos:r.pos + 8], .Little)
	if !ok do return 0, false
	r.pos += 8
	return v, true
}

@(private = "file")
_br_f64 :: proc(r: ^_Bin_R) -> (f64, bool) {
	if r.pos + 8 > len(r.buf) do return 0, false
	v, ok := endian.get_f64(r.buf[r.pos:r.pos + 8], .Little)
	if !ok do return 0, false
	r.pos += 8
	return v, true
}

@(private = "file")
_br_str_slice :: proc(r: ^_Bin_R) -> (string, bool) {
	n, ok := _br_u32(r)
	if !ok do return "", false
	ni := int(n)
	if ni < 0 || r.pos + ni > len(r.buf) do return "", false
	s := string(r.buf[r.pos:r.pos + ni])
	r.pos += ni
	return s, true
}

@(private = "file")
_tlv_skip_one :: proc(r: ^_Bin_R, depth: int) -> bool {
	if depth > _KV_MAX_DEPTH do return false
	tb, tok := _br_u8(r)
	if !tok do return false
	switch TLV_Tag(tb) {
	case .Null:
		return true
	case .Boolean:
		_, bok := _br_u8(r)
		return bok
	case .Integer, .Float:
		if r.pos + 8 > len(r.buf) do return false
		r.pos += 8
		return true
	case .String:
		_, sok := _br_str_slice(r)
		return sok
	case .Array:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _KV_MAX_ITEMS do return false
		for _ in 0 ..< cnt {
			if !_tlv_skip_one(r, depth + 1) do return false
		}
		return true
	case .Object:
		cnt, cok := _br_u32(r)
		if !cok || cnt > _KV_MAX_ITEMS do return false
		for _ in 0 ..< cnt {
			if _, kok := _br_str_slice(r); !kok do return false
			if !_tlv_skip_one(r, depth + 1) do return false
		}
		return true
	}
	return false
}

// -----------------------------------------------------------------------------
// Structured Haati-KV (TOML-Subset) <-> Scene_TLV Codec
// -----------------------------------------------------------------------------

@(private = "file")
_KV_Node :: struct {
	kind: TLV_Tag,
	b:    bool,
	i:    i64,
	f:    f64,
	s:    string,
	arr:  [dynamic]^_KV_Node,
	obj:  map[string]^_KV_Node,
}

@(private = "file")
_kv_make_obj :: proc(alloc: runtime.Allocator) -> ^_KV_Node {
	n := new(_KV_Node, alloc)
	n.kind = .Object
	n.obj = make(map[string]^_KV_Node, 8, alloc)
	return n
}

@(private = "file")
_KV_Parser :: struct {
	src:   string,
	pos:   int,
	alloc: runtime.Allocator,
}

@(private = "file")
_kvp_skip_hspace :: proc(p: ^_KV_Parser) {
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		if c != ' ' && c != '\t' do break
		p.pos += 1
	}
}

@(private = "file")
_kvp_skip_ws_comments :: proc(p: ^_KV_Parser) {
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			p.pos += 1
			continue
		}
		if c == '#' {
			for p.pos < len(p.src) && p.src[p.pos] != '\n' {
				p.pos += 1
			}
			continue
		}
		break
	}
}

@(private = "file")
_kvp_skip_inline_ws_comments :: proc(p: ^_KV_Parser) {
	_kvp_skip_hspace(p)
	if p.pos < len(p.src) && p.src[p.pos] == '#' {
		for p.pos < len(p.src) && p.src[p.pos] != '\n' {
			p.pos += 1
		}
	}
}

@(private = "file")
_kvp_parse_ident :: proc(p: ^_KV_Parser) -> (string, bool) {
	_kvp_skip_hspace(p)
	if p.pos < len(p.src) && p.src[p.pos] == '"' {
		return _kvp_parse_quoted(p)
	}
	start := p.pos
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		is_ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !is_ok do break
		p.pos += 1
	}
	if p.pos == start do return "", false
	return strings.clone(p.src[start:p.pos], p.alloc), true
}

@(private = "file")
_kvp_parse_quoted :: proc(p: ^_KV_Parser) -> (string, bool) {
	if p.pos >= len(p.src) || p.src[p.pos] != '"' do return "", false
	p.pos += 1
	b := strings.builder_make(0, 32, p.alloc)
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		p.pos += 1
		if c == '"' {
			return strings.to_string(b), true
		}
		if c == '\r' || c == '\n' do return "", false
		if c == '\\' {
			if p.pos >= len(p.src) do return "", false
			esc := p.src[p.pos]
			p.pos += 1
			switch esc {
			case '"':  strings.write_byte(&b, '"')
			case '\\': strings.write_byte(&b, '\\')
			case '/':  strings.write_byte(&b, '/')
			case 'b':  strings.write_byte(&b, '\b')
			case 'f':  strings.write_byte(&b, '\f')
			case 'n':  strings.write_byte(&b, '\n')
			case 'r':  strings.write_byte(&b, '\r')
			case 't':  strings.write_byte(&b, '\t')
			case 'u':
				if p.pos + 4 > len(p.src) do return "", false
				cp, cok := strconv.parse_u64(p.src[p.pos:p.pos + 4], 16)
				if !cok do return "", false
				p.pos += 4
				strings.write_rune(&b, rune(cp))
			case:
				return "", false
			}
			continue
		}
		strings.write_byte(&b, c)
	}
	return "", false
}

@(private = "file")
_kvp_parse_value :: proc(p: ^_KV_Parser, depth: int) -> (^_KV_Node, bool) {
	if depth > _KV_MAX_DEPTH do return nil, false
	_kvp_skip_hspace(p)
	if p.pos >= len(p.src) do return nil, false

	c := p.src[p.pos]
	if c == '"' {
		s, sok := _kvp_parse_quoted(p)
		if !sok do return nil, false
		n := new(_KV_Node, p.alloc)
		n.kind = .String
		n.s = s
		return n, true
	}
	if c == '[' {
		p.pos += 1
		n := new(_KV_Node, p.alloc)
		n.kind = .Array
		n.arr = make([dynamic]^_KV_Node, 0, 8, p.alloc)
		for {
			_kvp_skip_ws_comments(p)
			if p.pos >= len(p.src) do return nil, false
			if p.src[p.pos] == ']' {
				p.pos += 1
				return n, true
			}
			elem, eok := _kvp_parse_value(p, depth + 1)
			if !eok do return nil, false
			append(&n.arr, elem)
			_kvp_skip_ws_comments(p)
			if p.pos >= len(p.src) do return nil, false
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == ']' {
				p.pos += 1
				return n, true
			}
			return nil, false
		}
	}
	if c == '{' {
		p.pos += 1
		n := _kv_make_obj(p.alloc)
		for {
			_kvp_skip_hspace(p)
			if p.pos >= len(p.src) do return nil, false
			if p.src[p.pos] == '}' {
				p.pos += 1
				return n, true
			}
			k, kok := _kvp_parse_ident(p)
			if !kok do return nil, false
			_kvp_skip_hspace(p)
			if p.pos >= len(p.src) || p.src[p.pos] != '=' do return nil, false
			p.pos += 1
			v, vok := _kvp_parse_value(p, depth + 1)
			if !vok do return nil, false
			n.obj[k] = v
			_kvp_skip_hspace(p)
			if p.pos >= len(p.src) do return nil, false
			if p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.src[p.pos] == '}' {
				p.pos += 1
				return n, true
			}
			return nil, false
		}
	}

	// Bare scalar token: true, false, null, integer, float.
	start := p.pos
	for p.pos < len(p.src) {
		ch := p.src[p.pos]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == ',' || ch == ']' || ch == '}' || ch == '#' {
			break
		}
		p.pos += 1
	}
	tok := p.src[start:p.pos]
	if tok == "" do return nil, false
	switch tok {
	case "true":
		n := new(_KV_Node, p.alloc)
		n.kind = .Boolean
		n.b = true
		return n, true
	case "false":
		n := new(_KV_Node, p.alloc)
		n.kind = .Boolean
		n.b = false
		return n, true
	case "null":
		n := new(_KV_Node, p.alloc)
		n.kind = .Null
		return n, true
	}

	has_float_marker := false
	for i in 0 ..< len(tok) {
		ch := tok[i]
		if ch == '.' || ch == 'e' || ch == 'E' {
			has_float_marker = true
			break
		}
	}
	if has_float_marker {
		fv, fok := strconv.parse_f64(tok)
		if !fok do return nil, false
		n := new(_KV_Node, p.alloc)
		n.kind = .Float
		n.f = fv
		return n, true
	}
	iv, iok := strconv.parse_i64(tok, 10)
	if !iok do return nil, false
	n := new(_KV_Node, p.alloc)
	n.kind = .Integer
	n.i = iv
	return n, true
}

@(private = "file")
_kvp_parse_header_path :: proc(p: ^_KV_Parser) -> (segs: []string, is_array: bool, ok: bool) {
	if p.pos >= len(p.src) || p.src[p.pos] != '[' do return nil, false, false
	p.pos += 1
	if p.pos < len(p.src) && p.src[p.pos] == '[' {
		is_array = true
		p.pos += 1
	}
	list := make([dynamic]string, 0, 4, p.alloc)
	for {
		seg, sok := _kvp_parse_ident(p)
		if !sok do return nil, false, false
		append(&list, seg)
		_kvp_skip_hspace(p)
		if p.pos >= len(p.src) do return nil, false, false
		if p.src[p.pos] == '.' {
			p.pos += 1
			continue
		}
		if p.src[p.pos] == ']' {
			p.pos += 1
			if is_array {
				if p.pos >= len(p.src) || p.src[p.pos] != ']' do return nil, false, false
				p.pos += 1
			}
			_kvp_skip_inline_ws_comments(p)
			if p.pos < len(p.src) && p.src[p.pos] != '\n' && p.src[p.pos] != '\r' do return nil, false, false
			return list[:], is_array, true
		}
		return nil, false, false
	}
}

@(private = "file")
_kv_walk_for_subtable :: proc(root: ^_KV_Node, segs: []string, alloc: runtime.Allocator) -> (^_KV_Node, bool) {
	cur := root
	for seg in segs {
		if cur.kind != .Object do return nil, false
		existing, has := cur.obj[seg]
		if !has {
			next := _kv_make_obj(alloc)
			cur.obj[seg] = next
			cur = next
			continue
		}
		if existing.kind == .Object {
			cur = existing
			continue
		}
		if existing.kind == .Array {
			if len(existing.arr) == 0 do return nil, false
			last := existing.arr[len(existing.arr) - 1]
			if last.kind != .Object do return nil, false
			cur = last
			continue
		}
		return nil, false
	}
	return cur, cur.kind == .Object
}

@(private = "file")
_kv_write_tlv_node :: proc(buf: ^[dynamic]u8, n: ^_KV_Node, depth: int) -> bool {
	if n == nil || depth > _KV_MAX_DEPTH do return false
	switch n.kind {
	case .Null:
		append(buf, u8(TLV_Tag.Null))
		return true
	case .Boolean:
		append(buf, u8(TLV_Tag.Boolean))
		append(buf, n.b ? 1 : 0)
		return true
	case .Integer:
		append(buf, u8(TLV_Tag.Integer))
		b: [8]u8
		endian.put_i64(b[:], .Little, n.i)
		append(buf, ..b[:])
		return true
	case .Float:
		append(buf, u8(TLV_Tag.Float))
		b: [8]u8
		clean := (math.is_nan(n.f) || math.is_inf(n.f) || n.f == 0) ? f64(0) : n.f
		endian.put_f64(b[:], .Little, clean)
		append(buf, ..b[:])
		return true
	case .String:
		append(buf, u8(TLV_Tag.String))
		_kv_bw_str(buf, n.s)
		return true
	case .Array:
		append(buf, u8(TLV_Tag.Array))
		_kv_bw_u32(buf, u32(len(n.arr)))
		for elem in n.arr {
			if !_kv_write_tlv_node(buf, elem, depth + 1) do return false
		}
		return true
	case .Object:
		append(buf, u8(TLV_Tag.Object))
		keys := make([dynamic]string, 0, len(n.obj), context.temp_allocator)
		for k in n.obj do append(&keys, k)
		slice.sort(keys[:])
		_kv_bw_u32(buf, u32(len(keys)))
		for k in keys {
			_kv_bw_str(buf, k)
			if !_kv_write_tlv_node(buf, n.obj[k], depth + 1) do return false
		}
		return true
	}
	return false
}

// Parses structured Haati-KV `.meta` bytes directly into canonical `Scene_TLV`.
// Rejects JSON (`{...}`) cleanly so malformed or legacy JSON files fail loudly.
kv_to_tlv :: proc(data: []u8, allocator := context.allocator) -> (tlv: []u8, ok: bool) {
	if len(data) == 0 do return nil, false
	p := _KV_Parser{
		src   = _kv_strip_bom(string(data)),
		pos   = 0,
		alloc = context.temp_allocator,
	}
	root := _kv_make_obj(p.alloc)
	cur := root

	for {
		_kvp_skip_ws_comments(&p)
		if p.pos >= len(p.src) do break
		c := p.src[p.pos]
		if c == '{' {
			return nil, false
		}
		if c == '[' {
			segs, is_arr, hok := _kvp_parse_header_path(&p)
			if !hok || len(segs) == 0 do return nil, false
			if is_arr {
				parent, pok := _kv_walk_for_subtable(root, segs[:len(segs) - 1], p.alloc)
				if !pok do return nil, false
				leaf_name := segs[len(segs) - 1]
				arr_node, has := parent.obj[leaf_name]
				if !has {
					arr_node = new(_KV_Node, p.alloc)
					arr_node.kind = .Array
					arr_node.arr = make([dynamic]^_KV_Node, 0, 4, p.alloc)
					parent.obj[leaf_name] = arr_node
				} else if arr_node.kind != .Array {
					return nil, false
				}
				elem := _kv_make_obj(p.alloc)
				append(&arr_node.arr, elem)
				cur = elem
			} else {
				tbl, tok := _kv_walk_for_subtable(root, segs, p.alloc)
				if !tok do return nil, false
				cur = tbl
			}
			continue
		}

		key, kok := _kvp_parse_ident(&p)
		if !kok do return nil, false
		_kvp_skip_hspace(&p)
		if p.pos >= len(p.src) || p.src[p.pos] != '=' do return nil, false
		p.pos += 1
		val, vok := _kvp_parse_value(&p, 0)
		if !vok do return nil, false
		_kvp_skip_inline_ws_comments(&p)
		if p.pos < len(p.src) && p.src[p.pos] != '\n' && p.src[p.pos] != '\r' do return nil, false
		cur.obj[key] = val
	}

	out := make([dynamic]u8, 0, 128, allocator)
	if !_kv_write_tlv_node(&out, root, 0) {
		delete(out)
		return nil, false
	}
	return out[:], true
}

// -----------------------------------------------------------------------------
// Scene_TLV -> Deterministic Structured Haati-KV Printer
// -----------------------------------------------------------------------------

@(private = "file")
_TLV_KV_Entry :: struct {
	key: string,
	raw: []u8,
	tag: TLV_Tag,
}

@(private = "file")
_kv_tlv_is_array_of_objects :: proc(arr_tlv: []u8) -> bool {
	if len(arr_tlv) < 5 || TLV_Tag(arr_tlv[0]) != .Array do return false
	r := _Bin_R{buf = arr_tlv, pos = 1}
	cnt, ok := _br_u32(&r)
	if !ok || cnt == 0 do return false
	for _ in 0 ..< cnt {
		if r.pos >= len(r.buf) || TLV_Tag(r.buf[r.pos]) != .Object do return false
		if !_tlv_skip_one(&r, 0) do return false
	}
	return true
}

@(private = "file")
_kv_read_obj_entries :: proc(obj_tlv: []u8, alloc: runtime.Allocator) -> ([]_TLV_KV_Entry, bool) {
	if len(obj_tlv) < 5 || TLV_Tag(obj_tlv[0]) != .Object do return nil, false
	r := _Bin_R{buf = obj_tlv, pos = 1}
	cnt, ok := _br_u32(&r)
	if !ok || cnt > _KV_MAX_ITEMS do return nil, false
	out := make([]_TLV_KV_Entry, int(cnt), alloc)
	for i in 0 ..< int(cnt) {
		k, kok := _br_str_slice(&r)
		if !kok do return nil, false
		vstart := r.pos
		if vstart >= len(r.buf) do return nil, false
		tag := TLV_Tag(r.buf[vstart])
		if !_tlv_skip_one(&r, 0) do return nil, false
		out[i] = _TLV_KV_Entry{key = k, raw = r.buf[vstart:r.pos], tag = tag}
	}
	return out, true
}

@(private = "file")
_kv_write_tlv_inline :: proc(b: ^strings.Builder, raw: []u8, depth: int) -> bool {
	if len(raw) == 0 || depth > _KV_MAX_DEPTH do return false
	tag := TLV_Tag(raw[0])
	r := _Bin_R{buf = raw, pos = 1}
	switch tag {
	case .Null:
		strings.write_string(b, "null")
	case .Boolean:
		v, ok := _br_u8(&r)
		if !ok do return false
		strings.write_string(b, "true" if v != 0 else "false")
	case .Integer:
		iv, ok := _br_i64(&r)
		if !ok do return false
		fmt.sbprintf(b, "%d", iv)
	case .Float:
		fv, ok := _br_f64(&r)
		if !ok do return false
		_kv_write_float(b, fv)
	case .String:
		s, ok := _br_str_slice(&r)
		if !ok do return false
		_kv_write_quoted(b, s)
	case .Array:
		cnt, ok := _br_u32(&r)
		if !ok do return false
		strings.write_byte(b, '[')
		for i in 0 ..< int(cnt) {
			if i > 0 do strings.write_string(b, ", ")
			vstart := r.pos
			if !_tlv_skip_one(&r, depth + 1) do return false
			if !_kv_write_tlv_inline(b, r.buf[vstart:r.pos], depth + 1) do return false
		}
		strings.write_byte(b, ']')
	case .Object:
		entries, eok := _kv_read_obj_entries(raw, context.temp_allocator)
		if !eok do return false
		strings.write_byte(b, '{')
		for e, i in entries {
			if i > 0 do strings.write_string(b, ", ")
			_kv_write_key(b, e.key)
			strings.write_string(b, " = ")
			if !_kv_write_tlv_inline(b, e.raw, depth + 1) do return false
		}
		strings.write_byte(b, '}')
	}
	return true
}

@(private = "file")
_kv_key_priority :: proc(k: string) -> int {
	switch k {
	case "guid":        return 0
	case "importer":    return 1
	case "__type_guid": return 2
	}
	return 10
}

@(private = "file")
_kv_write_tlv_table :: proc(b: ^strings.Builder, obj_tlv: []u8, prefix: ^[dynamic]string, depth: int) -> bool {
	if depth > _KV_MAX_DEPTH do return false
	entries, ok := _kv_read_obj_entries(obj_tlv, context.temp_allocator)
	if !ok do return false
	slice.sort_by(entries, proc(a, b: _TLV_KV_Entry) -> bool {
		pa, pb := _kv_key_priority(a.key), _kv_key_priority(b.key)
		if pa != pb do return pa < pb
		return a.key < b.key
	})

	sub_objs := make([dynamic]_TLV_KV_Entry, 0, 4, context.temp_allocator)
	sub_arrs := make([dynamic]_TLV_KV_Entry, 0, 4, context.temp_allocator)

	for e in entries {
		if e.tag == .Object {
			append(&sub_objs, e)
			continue
		}
		if e.tag == .Array && _kv_tlv_is_array_of_objects(e.raw) {
			append(&sub_arrs, e)
			continue
		}
		_kv_write_key(b, e.key)
		strings.write_string(b, " = ")
		if !_kv_write_tlv_inline(b, e.raw, depth + 1) do return false
		strings.write_byte(b, '\n')
	}

	for sub in sub_objs {
		append(prefix, sub.key)
		strings.write_byte(b, '\n')
		strings.write_byte(b, '[')
		_kv_write_header_segments(b, prefix[:])
		strings.write_string(b, "]\n")
		ok_sub := _kv_write_tlv_table(b, sub.raw, prefix, depth + 1)
		pop(prefix)
		if !ok_sub do return false
	}

	for arr in sub_arrs {
		append(prefix, arr.key)
		r := _Bin_R{buf = arr.raw, pos = 1}
		cnt, cok := _br_u32(&r)
		if !cok {
			pop(prefix)
			return false
		}
		for _ in 0 ..< cnt {
			vstart := r.pos
			if !_tlv_skip_one(&r, depth + 1) {
				pop(prefix)
				return false
			}
			strings.write_byte(b, '\n')
			strings.write_string(b, "[[")
			_kv_write_header_segments(b, prefix[:])
			strings.write_string(b, "]]\n")
			if !_kv_write_tlv_table(b, r.buf[vstart:r.pos], prefix, depth + 1) {
				pop(prefix)
				return false
			}
		}
		pop(prefix)
	}
	return true
}

// Converts a root Object `Scene_TLV` into deterministic structured Haati-KV text.
tlv_to_kv :: proc(obj_tlv: []u8, allocator := context.allocator) -> (text: string, ok: bool) {
	if len(obj_tlv) < 5 || TLV_Tag(obj_tlv[0]) != .Object do return "", false
	b := strings.builder_make(0, 256, allocator)
	prefix := make([dynamic]string, 0, 8, context.temp_allocator)
	if !_kv_write_tlv_table(&b, obj_tlv, &prefix, 0) {
		strings.builder_destroy(&b)
		return "", false
	}
	return strings.to_string(b), true
}

// -----------------------------------------------------------------------------
// Tiny Formatting & Quoting Helpers
// -----------------------------------------------------------------------------

@(private = "file")
_kv_bw_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_kv_bw_str :: proc(buf: ^[dynamic]u8, s: string) {
	_kv_bw_u32(buf, u32(len(s)))
	if len(s) > 0 do append(buf, ..transmute([]u8)s)
}

@(private = "file")
_kv_write_float :: proc(b: ^strings.Builder, v: f64) {
	clean := (math.is_nan(v) || math.is_inf(v) || v == 0) ? f64(0) : v
	buf: [48]byte
	s := strconv.write_float(buf[:], clean, 'g', -1, 64)
	if len(s) > 0 && s[0] == '+' do s = s[1:]
	strings.write_string(b, s)
	has_dot_or_exp := false
	for i in 0 ..< len(s) {
		if s[i] == '.' || s[i] == 'e' || s[i] == 'E' {
			has_dot_or_exp = true
			break
		}
	}
	if !has_dot_or_exp do strings.write_string(b, ".0")
}

@(private = "file")
_kv_write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				fmt.sbprintf(b, `\u%04x`, u32(c))
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
_kv_is_bare_ident :: proc(s: string) -> bool {
	if s == "" do return false
	for i in 0 ..< len(s) {
		c := s[i]
		is_ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !is_ok do return false
	}
	return true
}

@(private = "file")
_kv_write_key :: proc(b: ^strings.Builder, k: string) {
	if _kv_is_bare_ident(k) {
		strings.write_string(b, k)
	} else {
		_kv_write_quoted(b, k)
	}
}

@(private = "file")
_kv_write_header_segments :: proc(b: ^strings.Builder, segs: []string) {
	for seg, i in segs {
		if i > 0 do strings.write_byte(b, '.')
		_kv_write_key(b, seg)
	}
}

@(private = "file")
_kv_unquote_whole :: proc(raw: string, alloc: runtime.Allocator) -> (string, bool) {
	p := _KV_Parser{src = raw, pos = 0, alloc = alloc}
	s, sok := _kvp_parse_quoted(&p)
	if !sok do return "", false
	_kvp_skip_hspace(&p)
	return s, p.pos == len(raw)
}

@(private = "file")
_kv_strip_inline_comment :: proc(s: string) -> string {
	in_q := false
	esc := false
	for i in 0 ..< len(s) {
		c := s[i]
		if in_q {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_q = false
			}
			continue
		}
		if c == '"' {
			in_q = true
			continue
		}
		if c == '#' {
			return strings.trim_space(s[:i])
		}
	}
	return s
}

@(private = "file")
_kv_slice_or_unquote :: proc(s: string, alloc: runtime.Allocator) -> string {
	if len(s) >= 2 && s[0] == '"' && s[len(s) - 1] == '"' {
		inner := s[1:len(s) - 1]
		if strings.index_byte(inner, '\\') < 0 do return inner
		if u, ok := _kv_unquote_whole(s, alloc); ok do return u
	}
	return s
}
