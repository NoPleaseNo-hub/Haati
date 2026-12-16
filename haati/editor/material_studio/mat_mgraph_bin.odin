package material_studio

// =============================================================================
// ZERO-JSON BINARY `.mgraph` LAYOUT SIDECAR (`HTMGR001`, `mat_mgraph_bin.odin`)
// =============================================================================
// Stores ONLY visual layout metadata next to a clean `.shader.glsl` master shader:
//   - Canvas pan, zoom, wire style, preview mesh & debug channel
//   - Per-node `(stable_key, x, y, collapsed)` coordinates
//   - Resizable Comment Boxes `(title, x, y, w, h, color)`
// The `.shader.glsl` file remains the sole runtime/compiler source of truth!
// Deleting `.mgraph` loses zero shader logic (Shader Studio simply auto-lays out).

import "core:encoding/endian"
import "core:hash"
import "core:math"
import "core:os"
import "core:strings"
import engine "haati:engine"

MGRAPH_BINARY_MAGIC   :: "HTMGR001"
MGRAPH_BINARY_VERSION :: u32(1)
MGRAPH_BINARY_HDR_SZ  :: 20

mgraph_bytes_is_binary :: #force_inline proc(data: []u8) -> bool {
	return len(data) >= 8 && string(data[:8]) == MGRAPH_BINARY_MAGIC
}

mgraph_sidecar_path_for_shader :: proc(shader_path: string, alloc := context.temp_allocator) -> string {
	if shader_path == "" do return ""
	norm, _ := strings.replace_all(shader_path, "\\", "/", context.temp_allocator)
	lo := strings.to_lower(norm, context.temp_allocator)
	base := norm
	if strings.has_suffix(lo, ".shader.glsl") {
		base = norm[:len(norm) - len(".shader.glsl")]
	} else if strings.has_suffix(lo, ".glsl") {
		base = norm[:len(norm) - len(".glsl")]
	}
	return strings.concatenate({base, ".mgraph"}, alloc)
}

@(private = "file")
_mg_put_u32 :: #force_inline proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_mg_put_i32 :: #force_inline proc(buf: ^[dynamic]u8, v: i32) {
	b: [4]u8
	endian.put_i32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
_mg_put_f32 :: #force_inline proc(buf: ^[dynamic]u8, v: f32) {
	clean := (math.is_nan(v) || math.is_inf(v)) ? f32(0) : v
	b: [4]u8
	endian.put_f32(b[:], .Little, clean)
	append(buf, ..b[:])
}

@(private = "file")
_mg_put_str :: #force_inline proc(buf: ^[dynamic]u8, s: string) {
	_mg_put_u32(buf, u32(len(s)))
	if len(s) > 0 do append(buf, ..transmute([]u8)s)
}

@(private = "file")
_mg_get_u32 :: #force_inline proc(data: []u8, pos: ^int) -> (u32, bool) {
	if pos^ + 4 > len(data) do return 0, false
	v, ok := endian.get_u32(data[pos^ : pos^ + 4], .Little)
	if !ok do return 0, false
	pos^ += 4
	return v, true
}

@(private = "file")
_mg_get_i32 :: #force_inline proc(data: []u8, pos: ^int) -> (i32, bool) {
	if pos^ + 4 > len(data) do return 0, false
	v, ok := endian.get_i32(data[pos^ : pos^ + 4], .Little)
	if !ok do return 0, false
	pos^ += 4
	return v, true
}

@(private = "file")
_mg_get_f32 :: #force_inline proc(data: []u8, pos: ^int) -> (f32, bool) {
	if pos^ + 4 > len(data) do return 0, false
	v, ok := endian.get_f32(data[pos^ : pos^ + 4], .Little)
	if !ok do return 0, false
	pos^ += 4
	if math.is_nan(v) || math.is_inf(v) do v = 0
	return v, true
}

@(private = "file")
_mg_get_str :: #force_inline proc(data: []u8, pos: ^int) -> (string, bool) {
	n, ok := _mg_get_u32(data, pos)
	if !ok || u64(n) > u64(len(data) - pos^) do return "", false
	s := string(data[pos^ : pos^ + int(n)])
	pos^ += int(n)
	return s, true
}

// Encodes layout metadata of `g` into deterministic `HTMGR001` binary with CRC32 integrity.
mgraph_encode_binary :: proc(g: ^Mat_Graph_V2, allocator := context.temp_allocator) -> ([]u8, bool) {
	if g == nil do return nil, false
	payload := make([dynamic]u8, 0, 512, context.temp_allocator)

	_mg_put_f32(&payload, g.pan.x)
	_mg_put_f32(&payload, g.pan.y)
	_mg_put_f32(&payload, g.zoom > 0.05 ? g.zoom : 1.0)
	append(&payload, g.wire_style)
	append(&payload, g.preview_mesh)
	_mg_put_i32(&payload, g.preview_debug_mode)

	node_count: u32 = 0
	comment_count: u32 = 0
	for &n in g.nodes {
		if n.kind == .Comment_Box do comment_count += 1
		else do node_count += 1
	}

	_mg_put_u32(&payload, node_count)
	for &n in g.nodes {
		if n.kind == .Comment_Box do continue
		key := mat_node_v2_stable_key(&n, context.temp_allocator)
		_mg_put_str(&payload, key)
		_mg_put_f32(&payload, n.pos.x)
		_mg_put_f32(&payload, n.pos.y)
		append(&payload, n.collapsed ? 1 : 0)
	}

	_mg_put_u32(&payload, comment_count)
	for &n in g.nodes {
		if n.kind != .Comment_Box do continue
		_mg_put_str(&payload, n.title)
		_mg_put_f32(&payload, n.pos.x)
		_mg_put_f32(&payload, n.pos.y)
		_mg_put_f32(&payload, n.size.x > 40 ? n.size.x : 320)
		_mg_put_f32(&payload, n.size.y > 40 ? n.size.y : 200)
		_mg_put_f32(&payload, n.const_val[0])
		_mg_put_f32(&payload, n.const_val[1])
		_mg_put_f32(&payload, n.const_val[2])
		_mg_put_f32(&payload, n.const_val[3])
	}

	out := make([]u8, MGRAPH_BINARY_HDR_SZ + len(payload), allocator)
	copy(out[0:8], MGRAPH_BINARY_MAGIC)
	endian.put_u32(out[8:12], .Little, MGRAPH_BINARY_VERSION)
	endian.put_u32(out[12:16], .Little, u32(len(payload)))
	endian.put_u32(out[16:20], .Little, hash.crc32(payload[:]))
	if len(payload) > 0 do copy(out[MGRAPH_BINARY_HDR_SZ:], payload[:])
	return out, true
}

// Applies a validated `HTMGR001` binary layout sidecar onto `g` (preserving graph logic untouched).
mgraph_apply_layout_binary :: proc(g: ^Mat_Graph_V2, data: []u8) -> (applied_nodes: int, ok: bool) {
	if g == nil || !mgraph_bytes_is_binary(data) || len(data) < MGRAPH_BINARY_HDR_SZ do return 0, false
	ver, vok := endian.get_u32(data[8:12], .Little)
	plen, lok := endian.get_u32(data[12:16], .Little)
	want_crc, cok := endian.get_u32(data[16:20], .Little)
	if !vok || !lok || !cok || ver != MGRAPH_BINARY_VERSION do return 0, false
	if int(plen) != len(data) - MGRAPH_BINARY_HDR_SZ do return 0, false

	payload := data[MGRAPH_BINARY_HDR_SZ:]
	if hash.crc32(payload) != want_crc do return 0, false

	pos := 0
	px, ok1 := _mg_get_f32(payload, &pos)
	py, ok2 := _mg_get_f32(payload, &pos)
	zm, ok3 := _mg_get_f32(payload, &pos)
	if !ok1 || !ok2 || !ok3 || pos + 2 > len(payload) do return 0, false
	wstyle := payload[pos]; pos += 1
	pmesh  := payload[pos]; pos += 1
	pdebug, ok4 := _mg_get_i32(payload, &pos)
	if !ok4 do return 0, false

	// Validate & decode ALL records into temp buffers BEFORE mutating `g` (100% atomic on corruption!)
	node_cnt, nok := _mg_get_u32(payload, &pos)
	if !nok || node_cnt > 4096 do return 0, false

	Layout_Entry :: struct { pos: [2]f32, collapsed: bool }
	lmap := make(map[string]Layout_Entry, int(node_cnt), context.temp_allocator)
	for _ in 0 ..< node_cnt {
		k, kok := _mg_get_str(payload, &pos)
		nx, xok := _mg_get_f32(payload, &pos)
		ny, yok := _mg_get_f32(payload, &pos)
		if !kok || !xok || !yok || pos >= len(payload) do return 0, false
		col := payload[pos] != 0
		pos += 1
		lmap[k] = {pos = {nx, ny}, collapsed = col}
	}

	comment_cnt, cmok := _mg_get_u32(payload, &pos)
	if !cmok || comment_cnt > 512 do return 0, false
	Parsed_Comment :: struct {
		title: string,
		pos:   [2]f32,
		size:  [2]f32,
		color: [4]f32,
	}
	parsed_comments := make([]Parsed_Comment, int(comment_cnt), context.temp_allocator)
	for ci in 0 ..< int(comment_cnt) {
		title, tok := _mg_get_str(payload, &pos)
		cx, ok_x := _mg_get_f32(payload, &pos)
		cy, ok_y := _mg_get_f32(payload, &pos)
		cw, ok_w := _mg_get_f32(payload, &pos)
		ch, ok_h := _mg_get_f32(payload, &pos)
		r, ok_r := _mg_get_f32(payload, &pos)
		gr, ok_g := _mg_get_f32(payload, &pos)
		b, ok_b := _mg_get_f32(payload, &pos)
		a, ok_a := _mg_get_f32(payload, &pos)
		if !tok || !ok_x || !ok_y || !ok_w || !ok_h || !ok_r || !ok_g || !ok_b || !ok_a do return 0, false
		parsed_comments[ci] = {title = title, pos = {cx, cy}, size = {cw, ch}, color = {r, gr, b, a}}
	}

	// All records validated — now commit atomically onto `g`!
	g.pan                = {px, py}
	g.zoom               = clamp(zm, 0.25, 2.5)
	g.wire_style         = min(wstyle, 4)
	g.preview_mesh       = min(pmesh, 3)
	g.preview_debug_mode = clamp(pdebug, 0, 8)

	for &n in g.nodes {
		if n.kind == .Comment_Box do continue
		key := mat_node_v2_stable_key(&n, context.temp_allocator)
		if le, hit := lmap[key]; hit {
			n.pos       = le.pos
			n.collapsed = le.collapsed
			applied_nodes += 1
		}
	}

	for i := len(g.nodes) - 1; i >= 0; i -= 1 {
		if g.nodes[i].kind == .Comment_Box {
			mat_node_v2_destroy(&g.nodes[i], g.allocator)
			ordered_remove(&g.nodes, i)
		}
	}
	for pc in parsed_comments {
		cid := mat_graph_v2_add_comment_box(g, pc.title, pc.pos, pc.size, pc.color)
		if cid > 0 do applied_nodes += 1
	}
	return applied_nodes, true
}

mgraph_save_sidecar :: proc(shader_path: string, g: ^Mat_Graph_V2) -> bool {
	if shader_path == "" || g == nil do return false
	sp := mgraph_sidecar_path_for_shader(shader_path, context.temp_allocator)
	if engine.has_active_project() && (!engine.path_is_writable_in_active_project(shader_path) || !engine.path_is_writable_in_active_project(sp)) do return false
	blob, ok := mgraph_encode_binary(g, context.temp_allocator)
	if !ok || len(blob) == 0 do return false
	return engine.os_write_file_atomic(sp, blob)
}

mgraph_load_sidecar :: proc(shader_path: string, g: ^Mat_Graph_V2) -> bool {
	if shader_path == "" || g == nil do return false
	sp := mgraph_sidecar_path_for_shader(shader_path, context.temp_allocator)
	if !os.exists(sp) do return false
	raw, err := os.read_entire_file(sp, context.temp_allocator)
	if err != nil do return false
	_, ok := mgraph_apply_layout_binary(g, raw)
	return ok
}
