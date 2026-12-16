package editor

// MCP bridge (docs/McpBridge.md): a loopback TCP endpoint inside the editor
// that the mcp_shim binary translates to MCP for agent clients. Threadless —
// mcp_bridge_tick polls a non-blocking socket once per frame, right after
// gfx.frame_begin, so tools run on the main thread with every editor and
// engine API available. Wire protocol lives in editor/mcp (length-prefixed
// JSON envelope, token auth from the bridge file).
//
// Screenshots complete across frames: the tick runs BEFORE views draw, so a
// view's render target still holds the PREVIOUS frame's submitted contents —
// downloadable immediately (gfx.rt_download_begin), fence polled per tick,
// response sent when the pixels land. Full-resolution PNG goes to
// library/screenshots, a ≤max_size thumbnail rides the wire as base64.

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/uuid"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:slice"
import "core:strings"
import stbi "vendor:stb/image"
import mcp "haati:editor/mcp"
import engine "../engine"
import gfx "../engine/gfx"
import "../engine/log"
import "menu"
import "inspector"
import "haati:editor/handles"
import hooks "haati:editor/plugin_hooks"
import "haati:editor/widgets"
import wnd "haati:editor/window"
import sim "./simulate"

_MCP_PORT_FIRST :: 6600
_MCP_PORT_COUNT :: 100
_MCP_SCREENSHOT_DIR :: "library/screenshots"
_MCP_DEFAULT_IMAGE_MAX :: 640
_MCP_MAX_OUT_BUF :: mcp.MAX_FRAME * 2

_Mcp_Shot :: struct {
	id:       i64,
	dl:       ^gfx.Texture_Download,
	view:     string,
	max_size: int,
}

// A pending full-window capture. Serviced at the END of the frame, because the
// swapchain only holds the finished UI after the imgui pass has drawn and the
// bridge tick runs before it.
_Mcp_Window_Shot :: struct {
	id:       i64,
	max_size: int,
	wanted:   bool,
}

@(private = "file") _mcp: struct {
	active:       bool,
	port:         int,
	listener:     net.TCP_Socket,
	client:       net.TCP_Socket,
	has_client:   bool,
	authed:       bool,
	token:        string,
	fb:           mcp.Frame_Buffer,
	out_buf:      [dynamic]u8,
	out_off:      int,
	shots:        [dynamic]_Mcp_Shot,
	shot_counter: int,
	pending_window_shot: _Mcp_Window_Shot,
}

@(private = "file")
_mcp_remove_bridge_files :: proc() {
	os.remove(mcp.BRIDGE_FILE_FROM_EDITOR)
	if us_p := engine.engine_file_path(mcp.BRIDGE_FILE_USER_SETTINGS, context.temp_allocator); us_p != "" {
		os.remove(us_p)
	}
}

mcp_bridge_status :: proc() -> (active: bool, port: int) {
	return _mcp.active, _mcp.port
}

mcp_bridge_has_pending_work :: proc() -> bool {
	if !_mcp.active do return false
	if len(_mcp.shots) > 0 || _mcp.pending_window_shot.wanted do return true
	return _mcp.has_client && (len(_mcp.fb.data) > 0 || _mcp.out_off < len(_mcp.out_buf))
}

mcp_bridge_set_enabled :: proc(enable: bool) {
	if engine.is_project_hub_startup() do return
	engine.mcp_settings.enabled = enable
	_ = engine.project_settings_save("MCP", &engine.mcp_settings, typeid_of(type_of(engine.mcp_settings)))
	if enable {
		if !_mcp.active {
			mcp_bridge_init()
		}
	} else {
		mcp_bridge_shutdown()
	}
}

mcp_bridge_init :: proc() {
	if engine.is_project_hub_startup() do return
	engine.project_settings_load("MCP", &engine.mcp_settings)
	if !engine.mcp_settings.enabled {
		// A file left by an earlier enabled run would send shims to a port
		// nobody is listening on — remove it so they report "not running".
		_mcp_remove_bridge_files()
		log.info("[MCP] Bridge disabled (Settings -> Editor & Appearance -> AI Agent Bridge)")
		return
	}
	if _mcp.active do return

	port := 0
	for candidate in _MCP_PORT_FIRST ..< _MCP_PORT_FIRST + _MCP_PORT_COUNT {
		listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = candidate})
		if lerr != nil do continue
		_mcp.listener = listener
		port = candidate
		break
	}
	if port == 0 {
		log.error("[MCP] No free port — bridge disabled")
		return
	}
	if net.set_blocking(_mcp.listener, false) != nil {
		net.close(_mcp.listener)
		log.error("[MCP] set_blocking failed — bridge disabled")
		return
	}

	raw: [16]u8
	crypto.rand_bytes(raw[:])
	if _mcp.token != "" do delete(_mcp.token)
	_mcp.token = fmt.aprintf("%032x", transmute(u128be)raw)

	proj_slug := engine.has_active_project() ? engine.active_project_slug(context.temp_allocator) : "haati"
	info := mcp.Bridge_Info{port = port, pid = os.get_pid(), token = _mcp.token, project = proj_slug}
	data, merr := json.marshal(info, {pretty = true}, context.temp_allocator)
	if merr != nil {
		log.error("[MCP] Bridge file marshal failed — bridge disabled")
		net.close(_mcp.listener)
		return
	}
	os.make_directory("library")
	os.make_directory("library/state_cache")
	local_ok := engine.os_write_file_atomic(mcp.BRIDGE_FILE_FROM_EDITOR, data)

	us_ok := false
	if us_p := engine.engine_file_path(mcp.BRIDGE_FILE_USER_SETTINGS, context.temp_allocator); us_p != "" {
		if dir_us := filepath.dir(us_p); dir_us != "" do _ = os.make_directory_all(dir_us)
		us_ok = engine.os_write_file_atomic(us_p, data)
	}
	if !local_ok && !us_ok {
		log.error("[MCP] Bridge file write failed — bridge disabled")
		net.close(_mcp.listener)
		return
	}
	_mcp.active = true
	_mcp.port   = port
	log.infof("[MCP] Bridge listening on 127.0.0.1:%d (project=%s)", port, proj_slug)
}

mcp_bridge_shutdown :: proc() {
	if _mcp.active {
		_mcp_remove_bridge_files()
		net.close(_mcp.listener)
	}
	_mcp_drop_client()
	for shot in _mcp.shots {
		gfx.texture_download_cancel(shot.dl)
	}
	delete(_mcp.shots)
	mcp.frame_buffer_destroy(&_mcp.fb)
	delete(_mcp.out_buf)
	delete(_mcp.token)
	_mcp = {}
}

@(private = "file")
_mcp_drop_client :: proc() {
	if _mcp.has_client do net.close(_mcp.client)
	_mcp.has_client = false
	_mcp.authed = false
	for shot in _mcp.shots {
		gfx.texture_download_cancel(shot.dl)
	}
	clear(&_mcp.shots)
	_mcp.pending_window_shot = {}
	clear(&_mcp.fb.data)
	clear(&_mcp.out_buf)
	_mcp.out_off = 0
}

@(private = "file")
_mcp_flush_out :: proc() {
	for _mcp.has_client && _mcp.out_off < len(_mcp.out_buf) {
		n, serr := net.send_tcp(_mcp.client, _mcp.out_buf[_mcp.out_off:])
		if serr != nil {
			if serr == .Would_Block do break
			_mcp_drop_client()
			return
		}
		if n <= 0 {
			_mcp_drop_client()
			return
		}
		_mcp.out_off += n
	}
	if _mcp.out_off >= len(_mcp.out_buf) {
		clear(&_mcp.out_buf)
		_mcp.out_off = 0
	} else if _mcp.out_off >= 65536 {
		rem := len(_mcp.out_buf) - _mcp.out_off
		copy(_mcp.out_buf[:rem], _mcp.out_buf[_mcp.out_off:])
		resize(&_mcp.out_buf, rem)
		_mcp.out_off = 0
	}
}

@(private = "file")
_mcp_enqueue_raw :: proc(bytes: []u8) {
	if !_mcp.has_client || len(bytes) == 0 do return
	pending := len(_mcp.out_buf) - _mcp.out_off
	if pending + len(bytes) > _MCP_MAX_OUT_BUF {
		_mcp_drop_client()
		return
	}
	if _mcp.out_buf == nil {
		_mcp.out_buf = make([dynamic]u8, 0, max(len(bytes), 4096), runtime.default_allocator())
	}
	append(&_mcp.out_buf, ..bytes)
	_mcp_flush_out()
}

mcp_bridge_tick :: proc() {
	if !_mcp.active do return

	// One shim at a time — a new connection replaces a dead predecessor.
	if client, _, aerr := net.accept_tcp(_mcp.listener); aerr == nil {
		_mcp_drop_client()
		_mcp.client = client
		_mcp.has_client = true
		_ = net.set_blocking(client, false)
		_mcp_enqueue_raw(transmute([]u8)string(mcp.HANDSHAKE))
	}

	_mcp_flush_out()
	_mcp_poll_shots()

	if !_mcp.has_client do return
	buf: [65536]u8
	total_read := 0
	for total_read < mcp.MAX_FRAME + 4 {
		n, rerr := net.recv_tcp(_mcp.client, buf[:])
		if rerr != nil {
			if rerr == .Would_Block do break
			_mcp_drop_client()
			return
		}
		if n == 0 { // orderly shutdown from the peer
			_mcp_drop_client()
			return
		}
		if len(_mcp.fb.data) + n > mcp.MAX_FRAME + 4 {
			_mcp_drop_client()
			return
		}
		mcp.frame_buffer_push(&_mcp.fb, buf[:n])
		total_read += n
		if n < len(buf) do break
	}

	for {
		payload, ok, malformed := mcp.frame_buffer_next(&_mcp.fb)
		if malformed {
			_mcp_drop_client()
			return
		}
		if !ok do break
		keep := _mcp_handle(payload)
		mcp.frame_buffer_consume(&_mcp.fb)
		if !keep {
			_mcp_drop_client()
			return
		}
	}
	_mcp_flush_out()
}

// --- Envelope ------------------------------------------------------------------

@(private = "file")
_mcp_send :: proc(payload: string) {
	if !_mcp.has_client do return
	if len(payload) > mcp.MAX_FRAME {
		_mcp_drop_client()
		return
	}
	hdr: [4]u8
	n := u32(len(payload))
	hdr[0] = u8(n >> 24)
	hdr[1] = u8(n >> 16)
	hdr[2] = u8(n >> 8)
	hdr[3] = u8(n)
	pending := len(_mcp.out_buf) - _mcp.out_off
	if pending + 4 + len(payload) > _MCP_MAX_OUT_BUF {
		_mcp_drop_client()
		return
	}
	if _mcp.out_buf == nil {
		_mcp.out_buf = make([dynamic]u8, 0, max(len(payload) + 4, 4096), runtime.default_allocator())
	}
	append(&_mcp.out_buf, hdr[0], hdr[1], hdr[2], hdr[3])
	append(&_mcp.out_buf, ..transmute([]u8)payload)
	_mcp_flush_out()
}

// result_json must be valid JSON (object/array/scalar). NOTE: fmt treats
// {} as placeholders — JSON braces in format strings are escaped as {{ }}.
@(private = "file")
_mcp_respond :: proc(id: i64, result_json: string) {
	_mcp_send(fmt.tprintf(`{{"id":%d,"status":"ok","result":%s}}`, id, result_json))
}

@(private = "file")
_mcp_respond_error :: proc(id: i64, code: string, message: string) {
	e, _ := json.marshal(mcp.Wire_Error{code = code, message = message}, {}, context.temp_allocator)
	_mcp_send(fmt.tprintf(`{{"id":%d,"status":"error","error":%s}}`, id, string(e)))
}

// Returns false when the connection must close (auth failure, bad payload).
@(private = "file")
_mcp_handle :: proc(payload: []u8) -> bool {
	val, jerr := json.parse(payload, allocator = context.temp_allocator)
	if jerr != nil do return false
	obj, is_obj := val.(json.Object)
	if !is_obj do return false

	if !_mcp.authed {
		token, has := obj["token"].(json.String)
		if !has || token != _mcp.token do return false
		_mcp.authed = true
		_mcp_send(`{"ok":true}`)
		return true
	}

	id := _json_int(obj, "id", 0)
	tool, t_ok := obj["tool"].(json.String)
	if !t_ok {
		_mcp_respond_error(id, "bad_request", "missing tool")
		return true
	}
	params, _ := obj["params"].(json.Object)
	_mcp_dispatch(id, tool, params)
	return true
}

// json numbers parse as Integer OR Float depending on the literal.
@(private = "file")
_json_int :: proc(obj: json.Object, key: string, fallback: i64) -> i64 {
	#partial switch v in obj[key] {
	case json.Integer:
		return v
	case json.Float:
		return i64(v)
	}
	return fallback
}

// Optional float param: missing keys leave the caller's current value.
@(private = "file")
_json_f32 :: proc(obj: json.Object, key: string) -> (f32, bool) {
	#partial switch v in obj[key] {
	case json.Integer:
		return f32(v), true
	case json.Float:
		return f32(v), true
	}
	return 0, false
}

// --- Tool table ------------------------------------------------------------------

// Tools are DECLARED, not registered: @(mcp_tool={description=...,
// param_x="type!:desc"}) on an `mcp_tool_<name>` proc, and mcp_tool_gen emits
// _mcp_tool_table (mcp_tools_generated.odin). The schema the agent reads comes
// from the same declaration as the handler, so the two cannot drift.
//
// A handler returns (result_json, error). Returning a zero Mcp_Error means the
// result is sent as-is; screenshot-style tools that finish frames later return
// MCP_DEFERRED and respond themselves. There is no read/write classification:
// the bridge is on or off (engine.mcp_settings), so no tool needs to declare
// what it touches and none can be mislabeled.
Mcp_Error :: struct {
	code:    string, // "" = success
	message: string,
}

Mcp_Tool_Def :: struct {
	name:        string,
	description: string,
	schema:      string,
	handler:     proc(id: i64, params: json.Object) -> (string, Mcp_Error),
}

// A handler that answers on its own schedule (across frames).
MCP_DEFERRED :: "\x00deferred"

// Runs one tool and hands back its marshaled result, without answering the
// client. Dispatch answers; batch collects. Both go through here so a batched
// call cannot diverge from the same call made on its own.
@(private = "file")
_mcp_invoke :: proc(id: i64, tool: string, params: json.Object) -> (string, Mcp_Error) {
	for def in _mcp_tool_table() {
		if def.name != tool do continue
		return def.handler(id, params)
	}
	return "", Mcp_Error{"unknown_tool", fmt.tprintf("no tool named %q", tool)}
}

// Runs a tool by name the way a client call does, for tests. The handlers are
// where the behaviour is, and reaching them through the socket would need a
// live editor.
mcp_tool_for_test :: proc(tool: string, params: json.Object) -> (string, Mcp_Error) {
	return _mcp_invoke(0, tool, params)
}

@(private = "file")
_mcp_dispatch :: proc(id: i64, tool: string, params: json.Object) {
	if tool == "describe" {
		_mcp_respond(id, _mcp_describe_json())
		return
	}
	result, err := _mcp_invoke(id, tool, params)
	if err.code != "" {
		_mcp_respond_error(id, err.code, err.message)
		return
	}
	if result == MCP_DEFERRED do return // handler responds later
	_mcp_respond(id, result)
}

// tools/list payload, built from the generated table.
@(private = "file")
_mcp_describe_json :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[")
	for def, i in _mcp_tool_table() {
		if i > 0 do strings.write_string(&b, ",")
		name, _ := json.marshal(def.name, {}, context.temp_allocator)
		desc, _ := json.marshal(def.description, {}, context.temp_allocator)
		fmt.sbprintf(&b, `{{"name":%s,"description":%s,"inputSchema":%s}}`,
			string(name), string(desc), def.schema)
	}
	strings.write_string(&b, "]")
	return strings.to_string(b)
}

// --- Tool helpers ----------------------------------------------------------------

@(private = "file")
_mcp_ok :: proc(v: any) -> (string, Mcp_Error) {
	data, merr := json.marshal(v, {}, context.temp_allocator)
	if merr != nil do return "", Mcp_Error{"marshal_failed", fmt.tprintf("%v", merr)}
	return string(data), {}
}

@(private = "file")
_mcp_fail :: proc(code: string, format: string, args: ..any) -> (string, Mcp_Error) {
	return "", Mcp_Error{code, fmt.tprintf(format, ..args)}
}

@(private = "file")
_mcp_selection_names :: proc() -> []string {
	w := engine.ctx_world()
	names := make([dynamic]string, context.temp_allocator)
	for tH in _sel_scene {
		if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil {
			append(&names, t.name)
		}
	}
	return names[:]
}

// --- Read tools ------------------------------------------------------------------

@(mcp_tool={description="Editor status: active scene, simulate state, selection. Call first to orient."})
mcp_tool_editor_state :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	scene_path: string
	if s := engine.sm_scene_get_active(); s != nil do scene_path = s.path

	// local_ids alongside names because names repeat — the ids are what select
	// and set_transform address, and what makes a multi-selection reproducible.
	w := engine.ctx_world()
	ids := make([dynamic]engine.Local_ID, 0, len(_sel_scene), context.temp_allocator)
	for tH in _sel_scene {
		if t := engine.pool_get(&w.transforms, engine.Handle(tH)); t != nil {
			append(&ids, t.local_id)
		}
	}

	return _mcp_ok(struct {
		scene:              string,
		simulate:           string,
		selection:          []string,
		selection_local_ids: []engine.Local_ID,
	}{
		scene              = scene_path,
		simulate           = fmt.tprintf("%v", sim.state()),
		selection          = _mcp_selection_names(),
		selection_local_ids = ids[:],
	})
}

@(mcp_tool={
	description="Recent editor console entries, newest last.",
	param_max="integer:How many entries to return (default 30)",
})
mcp_tool_read_log :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	raw_max := _json_int(params, "max", 30)
	max_entries := int(clamp(raw_max, i64(0), i64(len(log.entries))))
	Entry :: struct {
		level:   string,
		message: string,
	}
	out := make([dynamic]Entry, context.temp_allocator)
	first := len(log.entries) - max_entries
	for e in log.entries[first:] {
		append(&out, Entry{level = fmt.tprintf("%v", e.level), message = e.message})
	}
	return _mcp_ok(out[:])
}

@(mcp_tool={
	description="Active scene contents: a summary (roots, transform count, selection) or the full serialized scene. A full dump is the whole file and can be very large — it is refused above max_bytes, and list_objects plus get_property answer most questions for a fraction of it.",
	param_full="boolean:Return the complete serialized scene JSON instead of the summary",
	param_max_bytes="integer:Refuse a full dump larger than this (default 8000)",
})
mcp_tool_scene_dump :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	s := engine.sm_scene_get_active()
	if s == nil do return _mcp_fail("no_scene", "no active scene")

	full, _ := params["full"].(json.Boolean)
	if full {
		data, ok := engine.scene_serialize(s)
		if !ok do return _mcp_fail("serialize_failed", "scene_serialize failed")
		defer delete(data)

		sf: engine.SceneFile
		if engine.scene_file_unmarshal(data, &sf) != nil {
			return _mcp_fail("serialize_failed", "failed to decode serialized scene")
		}
		defer engine.scene_file_destroy(&sf)

		Dump_Transform :: struct {
			local_id:     engine.Local_ID,
			name:         string,
			is_active:    bool,
			position:     [3]f32,
			rotation:     [4]f32,
			scale:        [3]f32,
			parent:       engine.Local_ID,
			children:     []engine.Local_ID,
			components:   []engine.Local_ID,
			render_layer: u32,
			tags:         []string,
		}
		Dump_Override :: struct {
			target_local_id: engine.Local_ID,
			property_path:   string,
			value:           json.Value,
		}
		Dump_Nested :: struct {
			local_id:      engine.Local_ID,
			source_prefab: string,
			overrides:     []Dump_Override,
		}
		Dump_Scene :: struct {
			schema_version: int,
			root:           engine.Local_ID,
			transforms:     []Dump_Transform,
			components:     []json.Value,
			nested_scenes:  []Dump_Nested,
		}

		d_transforms := make([dynamic]Dump_Transform, 0, len(sf.transforms), context.temp_allocator)
		for &tr in sf.transforms {
			kids := make([]engine.Local_ID, len(tr.children), context.temp_allocator)
			for ch, i in tr.children do kids[i] = ch.pptr.local_id
			comps := make([]engine.Local_ID, len(tr.components), context.temp_allocator)
			for c, i in tr.components do comps[i] = c.local_id
			tag_names := make([dynamic]string, 0, int(tr.tags.count), context.temp_allocator)
			for ti in 0 ..< int(tr.tags.count) {
				if nm := engine.gameplay_tag_name(tr.tags.tags[ti]); nm != "" {
					append(&tag_names, nm)
				}
			}
			append(&d_transforms, Dump_Transform{
				local_id     = tr.local_id,
				name         = tr.name,
				is_active    = tr.is_active,
				position     = tr.position,
				rotation     = tr.rotation,
				scale        = tr.scale,
				parent       = tr.parent.pptr.local_id,
				children     = kids,
				components   = comps,
				render_layer = tr.render_layer,
				tags         = tag_names[:],
			})
		}

		d_comps := make([dynamic]json.Value, 0, len(sf.components), context.temp_allocator)
		for cv in sf.components {
			if jv, jok := engine.tlv_to_json_value(cv, context.temp_allocator); jok {
				append(&d_comps, jv)
			}
		}

		d_nested := make([dynamic]Dump_Nested, 0, len(sf.nested_scenes), context.temp_allocator)
		for &ns in sf.nested_scenes {
			ovs := make([dynamic]Dump_Override, 0, len(ns.overrides), context.temp_allocator)
			for &ov in ns.overrides {
				jv, _ := engine.tlv_to_json_value(ov.value, context.temp_allocator)
				append(&ovs, Dump_Override{
					target_local_id = ov.target.local_id,
					property_path   = ov.property_path,
					value           = jv,
				})
			}
			prefab_str := ""
			if !engine.asset_guid_is_empty(ns.source_prefab) {
				prefab_str, _ = uuid.to_string_allocated(uuid.Identifier(ns.source_prefab), context.temp_allocator)
			}
			append(&d_nested, Dump_Nested{
				local_id      = ns.local_id,
				source_prefab = prefab_str,
				overrides     = ovs[:],
			})
		}

		dump_bytes, merr := json.marshal(Dump_Scene{
			schema_version = sf.schema_version,
			root           = sf.root,
			transforms     = d_transforms[:],
			components     = d_comps[:],
			nested_scenes  = d_nested[:],
		}, {pretty = false}, context.temp_allocator)
		if merr != nil {
			return _mcp_fail("serialize_failed", "failed to encode scene JSON dump")
		}
		// 8000 bytes is roughly 2000 tokens. Half the sample scenes fit under
		// it; the ones that do not are exactly the ones worth refusing, since
		// a 32 KB dump costs more context than every other call in a session
		// put together and almost always answers a question list_objects and
		// get_property would have answered for a fraction.
		max_bytes := int(_json_int(params, "max_bytes", 8000))
		if max_bytes > 0 && len(dump_bytes) > max_bytes {
			return _mcp_fail("too_large",
				"the full scene JSON is %d bytes, over max_bytes %d — raise max_bytes deliberately, or use list_objects and get_property",
				len(dump_bytes), max_bytes)
		}
		return _mcp_ok(struct {
			path:  string,
			scene: string,
		}{path = s.path, scene = string(dump_bytes)})
	}

	w := engine.ctx_world()
	roots := make([dynamic]string, context.temp_allocator)
	count := 0
	it := engine.pool_iterator(&w.transforms)
	for t, _ in engine.pool_next(&it) {
		if t.scene != s do continue
		count += 1
		if t.parent.handle == s.root.handle do append(&roots, t.name)
	}
	return _mcp_ok(struct {
		path:            string,
		transform_count: int,
		roots:           []string,
		selection:       []string,
	}{path = s.path, transform_count = count, roots = roots[:], selection = _mcp_selection_names()})
}

// Several tools in one round trip. The frame-polled bridge answers one call
// per frame, so N separate calls cost N frames and N envelopes; authoring a
// scene is mostly repetition, which is exactly what that penalizes.
//
// Every command goes through _mcp_invoke — the same path a standalone call
// takes — so batching changes when a tool runs, never what it does. Each
// command keeps its own undo step: a batch is a convenience, not a transaction,
// and nothing here merges or rolls back across commands.
@(mcp_tool={
	description="Run several tools in one round trip. Strongly preferred for repetitive work — setting many properties, renaming several objects — since the bridge otherwise answers one call per frame. Each command is {\"tool\": name, \"params\": {...}} and keeps its own undo step, so this is a convenience, not a transaction: a later failure does not roll back an earlier success. Max 100 commands. Cannot nest, and cannot carry screenshot (it answers across frames).",
	param_commands="object[]!:Commands to run in order, each {\"tool\": name, \"params\": {...}}",
	param_fail_fast="boolean:Stop at the first failure (default true)",
})
mcp_tool_batch :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	raw, has := params["commands"].(json.Array)
	if !has do return _mcp_fail("bad_request", "need commands: an array of {tool, params}")
	if len(raw) == 0 do return _mcp_fail("bad_request", "commands is empty")
	if len(raw) > 100 do return _mcp_fail("bad_request", "%d commands, max 100", len(raw))
	fail_fast := true
	if v, hf := params["fail_fast"].(json.Boolean); hf do fail_fast = bool(v)

	// Results splice each handler's already-marshaled JSON, the way
	// _mcp_describe_json does — no parse-and-remarshal round trip.
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[")
	ran, failed := 0, 0
	for entry, i in raw {
		if i > 0 do strings.write_string(&b, ",")
		cmd, is_obj := entry.(json.Object)
		tool: string
		if is_obj {
			tool, _ = cmd["tool"].(json.String)
		}
		name_json, _ := json.marshal(tool, {}, context.temp_allocator)

		err: Mcp_Error
		result: string
		switch {
		case !is_obj:
			err = {"bad_request", "each command must be an object"}
		case tool == "":
			err = {"bad_request", "command has no tool"}
		case tool == "batch":
			err = {"bad_request", "batch cannot nest"}
		case tool == "screenshot":
			err = {"bad_request", "screenshot answers across frames and cannot run in a batch"}
		case:
			cmd_params, _ := cmd["params"].(json.Object)
			result, err = _mcp_invoke(id, tool, cmd_params)
			if err.code == "" && result == MCP_DEFERRED {
				// The batch answers once, so a handler that replies across
				// frames would strand its result.
				err = {"bad_request", fmt.tprintf("%s answers across frames and cannot run in a batch", tool)}
				result = ""
			}
		}

		if err.code != "" {
			failed += 1
			code, _ := json.marshal(err.code, {}, context.temp_allocator)
			msg, _ := json.marshal(err.message, {}, context.temp_allocator)
			fmt.sbprintf(&b, `{{"tool":%s,"status":"error","code":%s,"message":%s}}`,
				string(name_json), string(code), string(msg))
			if fail_fast {
				ran += 1
				break
			}
		} else {
			fmt.sbprintf(&b, `{{"tool":%s,"status":"ok","result":%s}}`, string(name_json), result)
		}
		ran += 1
	}
	strings.write_string(&b, "]")
	return fmt.tprintf(`{{"ran":%d,"failed":%d,"stopped_early":%t,"results":%s}}`,
		ran, failed, ran < len(raw), strings.to_string(b)), {}
}

// What a component IS, from the live registry and Odin reflection — the
// question an agent otherwise answers by guessing a field name and reading the
// error. The registry is the same one the inspector draws from, so a plugin's
// components appear here and a disabled plugin's do not.
//
// Type-level, so it needs no object: `path` walks field names, skipping array
// indices (`layers[0].states` and `layers.states` describe the same type),
// which means the path that addresses a value in get_property also describes
// its shape here.
@(private = "file")
_describe_find_type :: proc(name: string) -> (typeid, engine.TypeKey, bool) {
	for desc, key in engine.component_registry {
		if desc.tid == nil do continue
		if fmt.tprintf("%v", desc.tid) == name || fmt.tprintf("%v", key) == name {
			return desc.tid, key, true
		}
	}
	return nil, {}, false
}

// Unwraps arrays and pointers to the type a path segment can name fields on.
@(private = "file")
_describe_elem :: proc(tid: typeid) -> typeid {
	cur := tid
	for {
		ti := runtime.type_info_base(type_info_of(cur))
		#partial switch v in ti.variant {
		case ^runtime.Type_Info_Array:         cur = v.elem.id
		case ^runtime.Type_Info_Dynamic_Array: cur = v.elem.id
		case ^runtime.Type_Info_Slice:         cur = v.elem.id
		case ^runtime.Type_Info_Pointer:
			if v.elem == nil do return cur
			cur = v.elem.id
		case:
			return cur
		}
	}
}

// Fields of `tid` as JSON, omitting what a field does not declare — a listing
// of empty tag strings would be most of the payload.
@(private = "file")
_describe_fields_json :: proc(tid: typeid) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[")
	ti := runtime.type_info_base(type_info_of(tid))
	if _, is_struct := ti.variant.(^runtime.Type_Info_Struct); !is_struct {
		strings.write_string(&b, "]")
		return strings.to_string(b)
	}
	n := 0
	for f in reflect.struct_fields_zipped(tid) {
		if n > 0 do strings.write_string(&b, ",")
		n += 1
		name, _ := json.marshal(f.name, {}, context.temp_allocator)
		ftype, _ := json.marshal(fmt.tprintf("%v", f.type.id), {}, context.temp_allocator)
		fmt.sbprintf(&b, `{{"name":%s,"type":%s`, string(name), string(ftype))
		for tag in ([?]string{"ref", "has", "pick", "ext"}) {
			v, has := reflect.struct_tag_lookup(f.tag, tag)
			if !has || v == "" do continue
			tv, _ := json.marshal(v, {}, context.temp_allocator)
			fmt.sbprintf(&b, `,"%s":%s`, tag, string(tv))
		}
		// A field the serializer skips can be written, but the write does not
		// survive a save — worth knowing before setting one.
		if j, has_j := reflect.struct_tag_lookup(f.tag, "json"); has_j && j == "-" {
			strings.write_string(&b, `,"serialized":false`)
		}
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, "]")
	return strings.to_string(b)
}

@(mcp_tool={
	description="What a component looks like: its fields, their types, and the ref:/has: tags that say what a reference field accepts. Omit type to list every registered component. Type-level, so it needs no object — check a field exists and what it admits BEFORE calling set_property, instead of learning it from the error. path walks into a field and describes that type, ignoring array indices, so the same path that addresses a value in get_property describes its shape here.",
	param_type="string:Component type name as list_objects prints it; omit to list every registered component",
	param_path="string:Field path into the type, e.g. layers or layers[0].states",
})
mcp_tool_describe_type :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	name, has_name := params["type"].(json.String)
	if !has_name || name == "" {
		names := make([dynamic]string, context.temp_allocator)
		for desc in engine.component_registry {
			if desc.tid == nil do continue
			append(&names, fmt.tprintf("%v", desc.tid))
		}
		slice.sort(names[:])
		return _mcp_ok(struct {
			components: []string,
		}{components = names[:]})
	}

	tid, key, found := _describe_find_type(string(name))
	if !found do return _mcp_fail("not_found", "no registered component named %q — call describe_type with no type to list them", name)

	cur := tid
	path, _ := params["path"].(json.String)
	if path != "" {
		for seg in strings.split(string(path), ".", context.temp_allocator) {
			field := seg
			if open := strings.index_byte(field, '['); open >= 0 do field = field[:open]
			if field == "" do return _mcp_fail("bad_path", "%s: empty segment", path)
			owner := _describe_elem(cur)
			f := reflect.struct_field_by_name(owner, field)
			if f.name == "" {
				return _mcp_fail("bad_path", "%v has no field %q", owner, field)
			}
			cur = f.type.id
		}
	}

	elem := _describe_elem(cur)
	ref_tags := engine.component_registry[key].ref_tags
	if ref_tags == nil do ref_tags = {}
	return fmt.tprintf(
		`{{"type":%q,"element":%q,"ref_tags":%s,"fields":%s}}`,
		fmt.tprintf("%v", cur), fmt.tprintf("%v", elem),
		_mcp_strings_json(ref_tags), _describe_fields_json(elem)), {}
}

@(private = "file")
_mcp_strings_json :: proc(xs: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[")
	for x, i in xs {
		if i > 0 do strings.write_string(&b, ",")
		v, _ := json.marshal(x, {}, context.temp_allocator)
		strings.write_string(&b, string(v))
	}
	strings.write_string(&b, "]")
	return strings.to_string(b)
}

@(mcp_tool={description="Every invokable editor menu path, actions and toggles alike, including per-view menus addressed View/<view>/<label>. invoke_menu fires any of them: an action runs, a toggle flips and the reply says which way it landed."})
mcp_tool_list_menus :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	// The main menu and the per-view menus are separate registries, so a
	// listing that showed only one would hide half the editor's commands.
	paths := make([dynamic]string, context.temp_allocator)
	append(&paths, ..menu.collect_invokable_paths())
	append(&paths, ..view_menu_paths())
	return _mcp_ok(paths[:])
}

@(mcp_tool={
	description="Open a scene file as the active scene — same flow as double-clicking it in the project view (unloads every loaded scene first).",
	param_path="string:Scene path relative to the project root, e.g. assets/scenes/main.scene",
})
mcp_tool_open_scene :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	path, ok := params["path"].(json.String)
	if !ok || !strings.has_suffix(string(path), ".scene") {
		return _mcp_fail("bad_path", "path must name a .scene file")
	}
	if _, gok := engine.asset_db_get_guid(string(path)); !gok {
		return _mcp_fail("not_found", "no asset at %q", string(path))
	}
	_project_activate_file(string(path))
	s := engine.sm_scene_get_active()
	if s == nil do return _mcp_fail("load_failed", "scene did not load")
	return _mcp_ok(struct{ path: string }{path = s.path})
}

@(mcp_tool={
	description="Ping an asset in the project view — reveal its folder and flash it, the same as clicking a scene title or a Ref field value. Navigating the project view also renders thumbnails for the revealed folder. Pass select to also make it the active file, which is what Assets menu actions like Extract Assets act on.",
	param_path="string:Asset path relative to the project root",
	param_select="boolean:Also select it, so Assets menu actions target it",
})
mcp_tool_ping_asset :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	path, ok := params["path"].(json.String)
	if !ok do return _mcp_fail("bad_path", "path required")
	guid, gok := engine.asset_db_get_guid(string(path))
	if !gok do return _mcp_fail("not_found", "no asset at %q", string(path))
	select, _ := params["select"].(json.Boolean)
	if select {
		engine.inspector_request_select_asset(engine.Asset_GUID(guid))
	} else {
		engine.inspector_request_ping_asset(engine.Asset_GUID(guid))
	}
	return _mcp_ok(struct{ pinged: string, selected: bool }{pinged = string(path), selected = bool(select)})
}

@(mcp_tool={
	description="Objects in the active scene: local_id, name, parent and the components each carries — enough to pick what to read with get_property. Filter by name and/or component, which is how you answer \"every object with an X\" without listing the scene. PAGINATED: 50 per page by default, next_cursor is -1 on the last page. World positions are opt-in, since they are the bulk of the payload. Names repeat, so address an object by local_id.",
	param_name="string:Only objects whose name contains this text",
	param_component="string:Only objects carrying this component, named as this tool prints it (see describe_type)",
	param_page_size="integer:Objects per page (default 50, max 500)",
	param_cursor="integer:Index to resume from — next_cursor from the previous page",
	param_detail="boolean:Also return each object's world position",
})
mcp_tool_list_objects :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	s := engine.sm_scene_get_active()
	if s == nil do return _mcp_fail("no_scene", "no active scene")
	filter, _ := params["name"].(json.String)
	comp_filter, _ := params["component"].(json.String)
	// A component name that matches nothing is a typo, not an empty scene —
	// an empty list would read as "no such objects" and send the caller
	// looking in the wrong place.
	if comp_filter != "" {
		if _, _, known := _describe_find_type(string(comp_filter)); !known {
			return _mcp_fail("not_found",
				"no registered component named %q — call describe_type with no type to list them", comp_filter)
		}
	}

	// `position` is a slice so it can be absent: a scene's worth of full-
	// precision floats is most of the payload, and a listing is usually asked
	// to find an object, not to measure one.
	Obj :: struct {
		local_id:   u64,
		name:       string,
		parent:     string,
		components: []string,
		position:   []f32,
	}
	page_size := int(_json_int(params, "page_size", 50))
	if page_size <= 0 do page_size = 50
	if page_size > 500 do page_size = 500
	cursor := int(_json_int(params, "cursor", 0))
	if cursor < 0 do cursor = 0
	detail, _ := params["detail"].(json.Boolean)

	w := engine.ctx_world()
	out := make([dynamic]Obj, context.temp_allocator)
	total := 0
	it := engine.pool_iterator(&w.transforms)
	for t, h in engine.pool_next(&it) {
		if t.scene != s do continue
		if filter != "" && !strings.contains(t.name, filter) do continue

		// Component names are needed for the filter and for the reply, so they
		// are collected once, before the paging cut.
		comps := make([dynamic]string, context.temp_allocator)
		for c in t.components {
			if tid := engine.get_typeid_by_type_key(c.handle.type_key); tid != nil {
				append(&comps, fmt.tprintf("%v", tid))
			}
		}
		if comp_filter != "" {
			carries := false
			for cn in comps do if cn == string(comp_filter) { carries = true; break }
			if !carries do continue
		}
		total += 1
		index := total - 1
		if index < cursor || len(out) >= page_size do continue

		parent_name: string
		if pt := engine.pool_get(&w.transforms, t.parent.handle); pt != nil do parent_name = pt.name
		h := h
		h.type_key = .Transform
		obj := Obj{
			local_id   = u64(t.local_id),
			name       = t.name,
			parent     = parent_name,
			components = comps[:],
		}
		if detail {
			p := engine.transform_world(engine.Transform_Handle(h)).position
			pos := make([]f32, 3, context.temp_allocator)
			pos[0], pos[1], pos[2] = p.x, p.y, p.z
			obj.position = pos
		}
		append(&out, obj)
	}

	next := cursor + len(out)
	if next >= total do next = -1
	return _mcp_ok(struct {
		objects:     []Obj,
		total:       int,
		next_cursor: int,
	}{objects = out[:], total = total, next_cursor = next})
}

// --- Write tools -----------------------------------------------------------------
// Every mutation runs through the editor's own undo stack, so an agent edit is
// Ctrl+Z-able and indistinguishable from a manual one.

// Resolves an object by local_id (from list_objects), else by exact name.
@(private = "file")
// Matches prefab-instance contents too — everything list_objects prints. Every
// bridge write goes through inspector.property_set_json, which records the
// override the inspector would, so instance content is as writable here as
// in the inspector.
_mcp_find_object :: proc(params: json.Object) -> (engine.Transform_Handle, Mcp_Error) {
	s := engine.sm_scene_get_active()
	if s == nil do return {}, Mcp_Error{"no_scene", "no active scene"}

	if lid := _json_int(params, "local_id", 0); lid != 0 {
		if tH, ok := engine.scene_find_selectable_transform_local_id(s, engine.Local_ID(lid)); ok {
			return tH, {}
		}
		return {}, Mcp_Error{"not_found", fmt.tprintf("no object with local_id %d — see list_objects", lid)}
	}

	name, has := params["name"].(json.String)
	if !has do return {}, Mcp_Error{"bad_request", "need local_id or name"}
	w := engine.ctx_world()
	found: engine.Transform_Handle
	matches := 0
	it := engine.pool_iterator(&w.transforms)
	for t, h in engine.pool_next(&it) {
		if t.scene != s || t.name != name do continue
		matches += 1
		h := h
		h.type_key = .Transform
		found = engine.Transform_Handle(h)
	}
	if matches == 0 do return {}, Mcp_Error{"not_found", fmt.tprintf("no object named %q — see list_objects", name)}
	if matches > 1 {
		return {}, Mcp_Error{"ambiguous", fmt.tprintf("%d objects named %q — use local_id from list_objects", matches, name)}
	}
	return found, {}
}

@(mcp_tool={
	description="Select objects in the scene. Pass local_ids for an exact set (multi-selection, which is what the inspector multi-edits), or name to select every object with that name. Empty call clears the selection.",
	param_local_ids="integer[]:Object local_ids from list_objects; selects exactly these, in order (last = active)",
	param_name="string:Object name to select; selects ALL objects with this name",
	param_add="boolean:Add to the current selection instead of replacing it",
})
mcp_tool_select :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	add, _ := params["add"].(json.Boolean)

	// An explicit id list is the precise form: it can build any selection,
	// including several objects that share a name.
	if raw_ids, has_ids := params["local_ids"].(json.Array); has_ids {
		s := engine.sm_scene_get_active()
		if s == nil do return _mcp_fail("no_scene", "no active scene")
		if !add do sel_scene_clear()

		missing := make([dynamic]i64, 0, len(raw_ids), context.temp_allocator)
		count := 0
		for entry in raw_ids {
			raw_id: i64
			#partial switch v in entry {
			case json.Integer: raw_id = i64(v)
			case json.Float:   raw_id = i64(v)
			case:
				return _mcp_fail("bad_param", "local_ids must contain numbers")
			}
			lid := engine.Local_ID(raw_id)
			tH, found := engine.scene_find_selectable_transform_local_id(s, lid)
			if !found {
				append(&missing, raw_id)
				continue
			}
			sel_scene_add(tH)
			count += 1
		}
		if len(missing) > 0 {
			return _mcp_fail("not_found", "local_ids not in the active scene: %v — see list_objects", missing[:])
		}
		return _mcp_ok(struct{ selected: int }{count})
	}

	name, has := params["name"].(json.String)
	if !has || name == "" {
		sel_scene_clear()
		return _mcp_ok(struct{ selected: int }{0})
	}
	s := engine.sm_scene_get_active()
	if s == nil do return _mcp_fail("no_scene", "no active scene")
	w := engine.ctx_world()
	if !add do sel_scene_clear()
	count := 0
	it := engine.pool_iterator(&w.transforms)
	for t, h in engine.pool_next(&it) {
		if t.scene != s || t.name != name do continue
		h := h
		h.type_key = .Transform
		sel_scene_add(engine.Transform_Handle(h))
		count += 1
	}
	if count == 0 do return _mcp_fail("not_found", "no object named %q — see list_objects", name)
	return _mcp_ok(struct{ selected: int }{count})
}

@(mcp_tool={
	description="Set a transform field on one object. Address it by local_id (preferred) or exact name. One undo step.",
	param_local_id="integer:Object local_id from list_objects",
	param_name="string:Exact object name (alternative to local_id)",
	param_field="string!:position, rotation (euler degrees) or scale",
	param_x="number:X component",
	param_y="number:Y component",
	param_z="number:Z component",
})
mcp_tool_set_transform :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	tH, ferr := _mcp_find_object(params)
	if ferr.code != "" do return "", ferr
	field, has := params["field"].(json.String)
	if !has do return _mcp_fail("bad_request", "need field (position, rotation or scale)")

	w := engine.ctx_world()
	t := engine.pool_get(&w.transforms, engine.Handle(tH))
	if t == nil do return _mcp_fail("not_found", "object went away")

	// Missing components keep their current value (partial edits).
	current: [3]f32
	switch field {
	case "position": current = t.position
	case "scale":    current = t.scale
	case "rotation": current = engine.quat_to_euler_xyz(t.rotation)
	case:
		return _mcp_fail("bad_request", "field must be position, rotation or scale")
	}
	v := current
	if f, ok := _json_f32(params, "x"); ok do v.x = f
	if f, ok := _json_f32(params, "y"); ok do v.y = f
	if f, ok := _json_f32(params, "z"); ok do v.z = f

	// Through the property path: one undo step, and on prefab-instance content
	// the override the inspector's transform rows would record. The euler
	// conversion is this tool's own convenience — the field stores a quaternion.
	p, pok := inspector.inspect_transform(tH)
	if !pok do return _mcp_fail("not_found", "object went away")
	fp, _ := inspector.property(p, field)
	encoded: []byte
	merr: json.Marshal_Error
	if field == "rotation" {
		encoded, merr = json.marshal(engine.quat_from_euler_xyz(v.x, v.y, v.z), {}, context.temp_allocator)
	} else {
		encoded, merr = json.marshal(v, {}, context.temp_allocator)
	}
	if merr != nil do return _mcp_fail("bad_value", "could not encode %s", field)
	if ok, why := inspector.property_set_json(fp, encoded, fmt.tprintf("Set %s (MCP)", strings.to_pascal_case(field, context.temp_allocator))); !ok {
		return _mcp_fail("bad_value", "%s", why)
	}
	return _mcp_ok(struct {
		field: string,
		value: [3]f32,
	}{field = field, value = v})
}

// A component on an object, named the way list_objects prints it. An empty or
// "Transform" name is the transform itself.
@(private = "file")
_mcp_find_property :: proc(params: json.Object) -> (inspector.Property, Mcp_Error) {
	tH, ferr := _mcp_find_object(params)
	if ferr.code != "" do return {}, ferr
	comp_name, _ := params["component"].(json.String)
	path, _ := params["path"].(json.String) // empty: the whole component

	root: inspector.Property
	if comp_name == "" || comp_name == "Transform" {
		p, ok := inspector.inspect_transform(tH)
		if !ok do return {}, Mcp_Error{"not_found", "object went away"}
		root = p
	} else {
		w := engine.ctx_world()
		t := engine.pool_get(&w.transforms, engine.Handle(tH))
		if t == nil do return {}, Mcp_Error{"not_found", "object went away"}
		found := false
		for c in t.components {
			tid := engine.get_typeid_by_type_key(c.handle.type_key)
			if tid == nil do continue
			if fmt.tprintf("%v", tid) != comp_name && fmt.tprintf("%v", c.handle.type_key) != comp_name do continue
			p, ok := inspector.inspect_comp(c.handle)
			if !ok do return {}, Mcp_Error{"not_found", "component went away"}
			root = p
			found = true
			break
		}
		if !found do return {}, Mcp_Error{"not_found", fmt.tprintf("object has no component %q — see list_objects", comp_name)}
	}
	prop, err := inspector.property(root, path)
	if err != .None do return {}, Mcp_Error{"bad_path", fmt.tprintf("%s: %v", path, err)}
	return prop, {}
}

@(mcp_tool={
	description="Read a component (or the transform) on an object as JSON, or one field of it. Address the object by local_id (preferred) or exact name, the component as list_objects prints it. Omit path for the whole component — the way to learn its field names — or give a dotted path with [i] for array elements, e.g. color, layers[0].states[1].speed.",
	param_local_id="integer:Object local_id from list_objects",
	param_name="string:Exact object name (alternative to local_id)",
	param_component="string:Component type as list_objects prints it; omit or Transform for the transform",
	param_path="string:Field path, dot-separated, [i] indexes an array; omit for the whole component",
})
mcp_tool_get_property :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	p, perr := _mcp_find_property(params)
	if perr.code != "" do return "", perr
	bytes := inspector.property_get_json(p)
	defer delete(bytes)
	path, _ := params["path"].(json.String)
	return _mcp_ok(struct {
		path:  string,
		type:  string,
		value: json.Value,
	}{path = path, type = fmt.tprintf("%v", p.tid), value = _mcp_parse_value(bytes)})
}

@(mcp_tool={
	description="Set one field of a component (or the transform) on an object. Same addressing as get_property. The value is JSON in the field's own shape — get_property shows it. A reference field accepts only what its ref: tag admits, as the picker does. One undo step. On a prefab instance the write records an override on the field, or on the whole array when the path indexes one.",
	param_local_id="integer:Object local_id from list_objects",
	param_name="string:Exact object name (alternative to local_id)",
	param_component="string:Component type as list_objects prints it; omit or Transform for the transform",
	param_path="string!:Field path, dot-separated, [i] indexes an array",
	param_value="string!:JSON-encoded value, e.g. 2.5, true, [1,0,0,1], {\"local_id\":12}",
})
mcp_tool_set_property :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	p, perr := _mcp_find_property(params)
	if perr.code != "" do return "", perr
	value, has_value := params["value"].(json.String)
	if !has_value do return _mcp_fail("bad_request", "need value (JSON-encoded, as a string)")
	path, _ := params["path"].(json.String)
	if path == "" do return _mcp_fail("bad_request", "set needs a field path — a whole component is not assignable")
	if ok, why := inspector.property_set_json(p, transmute([]byte)string(value), fmt.tprintf("Set %s (MCP)", path)); !ok {
		return _mcp_fail("bad_value", "%s: %s", value, why)
	}
	bytes := inspector.property_get_json(p)
	defer delete(bytes)
	return _mcp_ok(struct {
		path:  string,
		value: json.Value,
	}{path = path, value = _mcp_parse_value(bytes)})
}

// Captured field bytes as a json.Value, so the reply nests the value instead
// of quoting it. Temp-allocated.
@(private = "file")
_mcp_parse_value :: proc(bytes: []byte) -> json.Value {
	v, err := json.parse(bytes, allocator = context.temp_allocator)
	if err != nil do return json.String(string(bytes))
	return v
}

@(mcp_tool={
	description="Rename one object. Address it by local_id (preferred) or exact current name. One undo step.",
	param_local_id="integer:Object local_id from list_objects",
	param_name="string:Exact current name (alternative to local_id)",
	param_new_name="string!:The new name",
})
mcp_tool_rename_object :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	tH, ferr := _mcp_find_object(params)
	if ferr.code != "" do return "", ferr
	new_name, has := params["new_name"].(json.String)
	if !has || new_name == "" do return _mcp_fail("bad_request", "need new_name")

	// Through the property path, so a rename on prefab-instance content records
	// the override the inspector's name field would.
	p, pok := inspector.inspect_transform(tH)
	if !pok do return _mcp_fail("not_found", "object went away")
	np, _ := inspector.property(p, "name")
	encoded, merr := json.marshal(new_name, {}, context.temp_allocator)
	if merr != nil do return _mcp_fail("bad_value", "could not encode name")
	if ok, why := inspector.property_set_json(np, encoded, "Rename (MCP)"); !ok {
		return _mcp_fail("bad_value", "%s", why)
	}
	return _mcp_ok(struct{ name: string }{new_name})
}

@(mcp_tool={
	description="Read editor settings (no args) or set ONE scalar field.",
	param_name="string:Setting field name, e.g. scene_fly_speed",
	param_value="string:JSON-encoded scalar, e.g. 0.5 or true",
})
mcp_tool_editor_setting :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	name, has_name := params["name"].(json.String)
	if !has_name do return _mcp_ok(editor_settings)
	value, has_value := params["value"].(json.String)
	if !has_value do return _mcp_fail("bad_request", "set needs value (JSON-encoded scalar as string)")

	// Validate value parses as JSON and properly quote/escape the field name to prevent injection.
	val_parsed, perr := json.parse(transmute([]u8)value, .JSON, false, context.temp_allocator)
	if perr != nil {
		return _mcp_fail("bad_value", "invalid JSON value %s", value)
	}
	name_json, nerr := json.marshal(name, {}, context.temp_allocator)
	if nerr != nil {
		return _mcp_fail("bad_value", "could not encode setting name")
	}
	val_json, verr := json.marshal(val_parsed, {}, context.temp_allocator)
	if verr != nil {
		return _mcp_fail("bad_value", "could not encode setting value")
	}
	patch := fmt.tprintf("{%s: %s}", string(name_json), string(val_json))
	// Validate that `name` is an actual patchable field on `editor_settings`
	// (rejecting unknown names and dynamic/map containers that would leak on overwrite).
	def_alloc := runtime.default_allocator()
	old_str_field: ^string = nil
	old_str_val: string
	found_field := false
	field_patchable := false
	if ti := reflect.type_info_base(type_info_of(type_of(editor_settings))); ti != nil {
		if si, is_s := ti.variant.(^reflect.Type_Info_Struct); is_s {
			for fi in 0 ..< int(si.field_count) {
				if si.names[fi] != name do continue
				found_field = true
				fti := reflect.type_info_base(si.types[fi])
				if fti != nil {
					#partial switch v in fti.variant {
					case ^reflect.Type_Info_Integer, ^reflect.Type_Info_Float, ^reflect.Type_Info_Boolean, ^reflect.Type_Info_Enum:
						field_patchable = true
					case ^reflect.Type_Info_String:
						field_patchable = true
						old_str_field = cast(^string)(uintptr(&editor_settings) + si.offsets[fi])
						old_str_val = old_str_field^
					case ^reflect.Type_Info_Array:
						field_patchable = true
					case ^reflect.Type_Info_Struct:
						// Allow plain value structs (e.g. Grid_Settings, Snap_Settings) with no heap containers.
						plain := true
						for sfi in 0 ..< int(v.field_count) {
							sb := reflect.type_info_base(v.types[sfi])
							if sb == nil { plain = false; break }
							#partial switch _ in sb.variant {
							case ^reflect.Type_Info_Dynamic_Array, ^reflect.Type_Info_Map, ^reflect.Type_Info_Slice, ^reflect.Type_Info_String:
								plain = false
							}
						}
						field_patchable = plain
					}
				}
				break
			}
		}
	}
	if !found_field {
		return _mcp_fail("unknown_setting", "unknown editor setting %q", name)
	}
	if !field_patchable {
		return _mcp_fail("unsupported_setting", "editor setting %q is a collection and cannot be patched directly", name)
	}
	if json.unmarshal(transmute([]u8)patch, &editor_settings, allocator = def_alloc) != nil {
		return _mcp_fail("bad_value", "could not apply %s = %s", name, value)
	}
	if old_str_field != nil && raw_data(old_str_val) != raw_data(old_str_field^) && len(old_str_val) > 0 {
		delete(old_str_val, def_alloc)
	}
	// Sync ALL live runtime globals mirrored from `editor_settings` so changes take effect immediately
	// and are not overwritten by the next `save_editor_settings()` call.
	switch name {
	case "theme", "theme_id", "ui_density", "corner_style", "use_custom_accent", "custom_accent":
		if name == "ui_density" do editor_settings.has_ui_density = true
		apply_editor_theme()
	case "main_scale":
		if editor_settings.main_scale > 0.1 do wnd.set_main_scale(editor_settings.main_scale)
	case "show_console":        menu.show_console        = editor_settings.show_console
	case "show_scene":          menu.show_scene          = editor_settings.show_scene
	case "show_scene_2d":       menu.show_scene_2d       = editor_settings.show_scene_2d
	case "show_game":           menu.show_game           = editor_settings.show_game
	case "show_output":         menu.show_output         = editor_settings.show_output
	case "show_history":        menu.show_history        = editor_settings.show_history
	case "grid":                grid_settings            = editor_settings.grid
	case "snap":                snap_settings            = editor_settings.snap
	case "scene_ortho":
		scene_cam_ortho = editor_settings.scene_ortho
		_pre_2d_ortho = editor_settings.scene_ortho
	case "scene_2d":            scene_2d_mode            = editor_settings.scene_2d
	case "scene_2d_angle":      scene_2d_angle           = editor_settings.scene_2d_angle
	case "scene_2d_wheel_step": scene_2d_wheel_step      = editor_settings.scene_2d_wheel_step
	case "gizmo_mode":          gizmo_mode               = editor_settings.gizmo_mode
	case "gizmo_space":         gizmo_space              = editor_settings.gizmo_space
	case "gizmo_pivot":         gizmo_pivot              = editor_settings.gizmo_pivot
	case "viewport_mode":       hooks.rig_set_viewport_mode(editor_settings.viewport_mode)
	case "char_edit_mode":      hooks.rig_set_char_edit_mode(editor_settings.char_edit_mode)
	case "game_size_index":     game_size_index          = editor_settings.game_size_index
	case "game_scale":
		if editor_settings.game_scale > 0 do game_scale = editor_settings.game_scale
	case "game_size_flipped":   game_size_flipped        = editor_settings.game_size_flipped
	case "game_gizmos":         game_gizmos              = editor_settings.game_gizmos
	case "scene_gizmos_off":    scene_gizmos             = !editor_settings.scene_gizmos_off
	case "gizmo_icon_px":
		if editor_settings.gizmo_icon_px > 0 do handles.icon_px = editor_settings.gizmo_icon_px
	case "scene_fly_smooth_tau":
		if editor_settings.scene_fly_smooth_tau > 0 do scene_fly_move_smooth_tau = editor_settings.scene_fly_smooth_tau
	case "scene_look_sensitivity":
		if editor_settings.scene_look_sensitivity > 0 do scene_look_sensitivity = editor_settings.scene_look_sensitivity
	case "scene_fly_speed":
		if editor_settings.scene_fly_speed > 0 {
			scene_fly_speed = clamp(editor_settings.scene_fly_speed, FLYTHROUGH_MIN_SPEED, FLYTHROUGH_MAX_SPEED)
			_fly_speed_cur = scene_fly_speed
		}
	case "scene_cam_pos":       scene_cam_pos            = editor_settings.scene_cam_pos
	case "scene_cam_yaw":
		scene_cam_yaw = editor_settings.scene_cam_yaw
		_pre_2d_yaw = editor_settings.scene_cam_yaw
	case "scene_cam_pitch":
		scene_cam_pitch = editor_settings.scene_cam_pitch
		_pre_2d_pitch = editor_settings.scene_cam_pitch
	case "scene_cam_dist":      scene_cam_dist           = editor_settings.scene_cam_dist
	case "dock_drawers":        dock_apply_drawer_settings(editor_settings.dock_drawers)
	case "bp_dock_drawers":     wnd.dock_drawer_apply_settings(&wnd.bp_studio_dock_drawers, editor_settings.bp_dock_drawers)
	}
	save_editor_settings()
	return _mcp_ok(struct{ applied: bool }{true})
}

@(mcp_tool={
	description="Invoke an editor menu item by path, e.g. Edit/Undo (same as clicking it). An action runs. A TOGGLE FLIPS — it does not take a value — so the reply carries its resulting state, and asking twice puts it back.",
	param_path="string!:Menu path from list_menus",
})
mcp_tool_invoke_menu :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	path, has := params["path"].(json.String)
	if !has do return _mcp_fail("bad_request", "missing path")
	ok, state := menu.invoke_path(path)
	if !ok do ok, state = view_menu_invoke(path)
	if !ok {
		return _mcp_fail("menu_unavailable", "%q not found, not invokable, or disabled — see list_menus", path)
	}
	// A toggle FLIPS, so the reply carries where it landed — an agent has no
	// other way to read menu state, and asking twice would undo the first ask.
	// An item that asks first (Delete) opens a dialog: the reply names it, so
	// the agent knows to answer it with the dialog tool.
	d, _ := widgets.dialog_current()
	return _mcp_ok(struct {
		invoked: bool,
		state:   bool,
		dialog:  string,
	}{invoked = true, state = state, dialog = d.title})
}

@(mcp_tool={
	description="The open confirmation dialog (title, text, buttons), or none. Pass press=<button label> to answer it, same as clicking the button.",
	param_press="string:Label of the button to press",
})
mcp_tool_dialog :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	d, open := widgets.dialog_current()
	press, has_press := params["press"].(json.String)
	if !has_press {
		labels := make([]string, len(d.buttons), context.temp_allocator)
		for b, i in d.buttons do labels[i] = b.label
		return _mcp_ok(struct {
			open:        bool,
			title:       string,
			description: string,
			buttons:     []string,
		}{open = open, title = d.title, description = d.description, buttons = labels})
	}
	if !open do return _mcp_fail("no_dialog", "no dialog is open")
	for b, i in d.buttons {
		if b.label == press {
			widgets.dialog_choose(i)
			return _mcp_ok(struct{ pressed: string }{press})
		}
	}
	return _mcp_fail("bad_request", "%q is not a button of %q", press, d.title)
}

// --- Screenshot ------------------------------------------------------------------

@(mcp_tool={
	description="Capture a view's render target (previous frame). Full PNG saved to library/screenshots, downscaled copy returned inline as an image. Costs context — prefer text tools unless the question is visual.",
	param_view="string:scene (default), game, or editor for the whole editor window including the inspector and other panels",
	param_max_size="integer:Inline image longest edge in pixels (default 640)",
})
mcp_tool_screenshot :: proc(id: i64, params: json.Object) -> (string, Mcp_Error) {
	view, _ := params["view"].(json.String)
	if view == "" do view = "scene"
	max_size := int(_json_int(params, "max_size", _MCP_DEFAULT_IMAGE_MAX))

	// The shot completes frames later, after this frame's temp allocations
	// are gone — store the STATIC literal, never the parsed param string.
	// The whole editor window, imgui panels included. Those panels draw straight
	// to the swapchain and never reach a render target, so this copies the
	// swapchain itself — which is only legal AFTER the UI pass has drawn, and the
	// bridge tick runs before it. So the request is queued and serviced at the
	// end of this frame (mcp_bridge_capture_frame). Nothing outside the editor's
	// own window exists in a swapchain image, so there is nothing else to leak.
	if view == "editor" {
		if _mcp.pending_window_shot.wanted {
			return _mcp_fail("busy", "an editor screenshot capture is already pending")
		}
		_mcp.pending_window_shot = _Mcp_Window_Shot{
			id = id, max_size = max(max_size, 16), wanted = true,
		}
		return MCP_DEFERRED, {} // answered once the frame's image is copied
	}

	rt: ^gfx.Render_Target
	switch view {
	case "scene":
		rt = scene_rt
		view = "scene"
	case "game":
		rt = game_rt
		view = "game"
	case:
		return _mcp_fail("bad_request", "view must be scene, game or editor")
	}
	if rt == nil || rt.width < 2 || rt.height < 2 {
		return _mcp_fail("view_not_available", "%s view has not rendered yet", view)
	}
	dl := gfx.rt_download_begin(rt)
	if dl == nil do return _mcp_fail("readback_failed", "could not begin GPU readback")

	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	append(&_mcp.shots, _Mcp_Shot{id = id, dl = dl, view = view, max_size = max(max_size, 16)})
	context.allocator = prev_a
	return MCP_DEFERRED, {} // _mcp_poll_shots responds when the pixels land
}

// Rejects a queued full-window screenshot when the frame was skipped (minimized/hidden
// window or failed `frame_begin`) so MCP callers never hang waiting on a swapchain copy.
mcp_bridge_cancel_pending_window_shot :: proc() {
	if !_mcp.active || !_mcp.pending_window_shot.wanted do return
	req := _mcp.pending_window_shot
	_mcp.pending_window_shot = {}
	_mcp_respond_error(req.id, "capture_failed", "no swapchain image this frame (window minimized?)")
}

// Services a queued full-window capture. Called at the END of the frame, after
// the imgui pass has drawn into the swapchain and while the command buffer is
// still open — the only moment the swapchain holds the finished UI and can
// still be copied from.
mcp_bridge_capture_frame :: proc() {
	if !_mcp.active || !_mcp.pending_window_shot.wanted do return
	req := _mcp.pending_window_shot
	_mcp.pending_window_shot = {}

	// Copy AND download are encoded into this frame's command buffer, so they
	// land in queue order behind the UI draw. Starting a separate download here
	// would submit ahead of the copy and read an untouched texture.
	dl := gfx.swapchain_capture_begin()
	if dl == nil {
		_mcp_respond_error(req.id, "capture_failed", "no swapchain image this frame (window minimized?)")
		return
	}
	prev_a := context.allocator
	context.allocator = runtime.default_allocator()
	append(&_mcp.shots, _Mcp_Shot{id = req.id, dl = dl, view = "editor", max_size = req.max_size})
	context.allocator = prev_a
}

@(private = "file")
_mcp_poll_shots :: proc() {
	for i := 0; i < len(_mcp.shots); {
		shot := _mcp.shots[i]
		if !gfx.texture_download_ready(shot.dl) {
			i += 1
			continue
		}
		unordered_remove(&_mcp.shots, i)
		w := int(shot.dl.width)
		h := int(shot.dl.height)
		pixels := gfx.texture_download_take(shot.dl, context.temp_allocator) // frees dl
		if pixels == nil {
			_mcp_respond_error(shot.id, "readback_failed", "GPU readback returned no pixels")
			continue
		}
		_mcp_finish_shot(shot, pixels, w, h)
	}
}

// PNG bytes in memory via stb's to-func writer (c callback, no context).
@(private = "file")
_mcp_png_encode :: proc(pixels: []u8, w, h: int) -> []u8 {
	sink := make([dynamic]u8, 0, w * h, context.temp_allocator)
	cb :: proc "c" (ctx: rawptr, data: rawptr, size: c.int) {
		context = runtime.default_context()
		context.allocator = context.temp_allocator
		out := (^[dynamic]u8)(ctx)
		bytes := ([^]u8)(data)[:size]
		append(out, ..bytes)
	}
	if stbi.write_png_to_func(cb, &sink, c.int(w), c.int(h), 4, raw_data(pixels), c.ptrdiff_t(w * 4)) == 0 {
		return nil
	}
	return sink[:]
}

@(private = "file")
_mcp_finish_shot :: proc(shot: _Mcp_Shot, pixels: []u8, w, h: int) {
	// Full resolution to disk.
	os.make_directory("library")
	os.make_directory(_MCP_SCREENSHOT_DIR)
	_mcp.shot_counter += 1
	path := fmt.tprintf("%s/%s_%03d.png", _MCP_SCREENSHOT_DIR, shot.view, _mcp.shot_counter)
	full_png := _mcp_png_encode(pixels, w, h)
	if full_png == nil {
		_mcp_respond_error(shot.id, "encode_failed", "PNG encode failed")
		return
	}
	if os.write_entire_file(path, full_png) != nil {
		log.errorf("[MCP] Screenshot write failed: %s", path)
		path = ""
	}

	// Inline copy, downscaled so the longest edge fits max_size.
	inline_pixels := pixels
	iw, ih := w, h
	if w > shot.max_size || h > shot.max_size {
		scale := f32(shot.max_size) / f32(max(w, h))
		iw = max(int(f32(w) * scale), 1)
		ih = max(int(f32(h) * scale), 1)
		scaled := make([]u8, iw * ih * 4, context.temp_allocator)
		if stbi.resize_uint8_srgb(raw_data(pixels), i64(w), i64(h), i64(w * 4),
			raw_data(scaled), i64(iw), i64(ih), i64(iw * 4), .RGBA) == nil {
			_mcp_respond_error(shot.id, "encode_failed", "downscale failed")
			return
		}
		inline_pixels = scaled
	}
	inline_png := _mcp_png_encode(inline_pixels, iw, ih)
	if inline_png == nil {
		_mcp_respond_error(shot.id, "encode_failed", "PNG encode failed")
		return
	}
	b64, b64err := base64.encode(inline_png, allocator = context.temp_allocator)
	if b64err != nil {
		_mcp_respond_error(shot.id, "encode_failed", "base64 encode failed")
		return
	}

	result, err := _mcp_ok(struct {
		path:         string,
		width:        int,
		height:       int,
		image_base64: string,
		image_mime:   string,
	}{
		path = path, width = w, height = h,
		image_base64 = b64, image_mime = "image/png",
	})
	if err.code != "" {
		_mcp_respond_error(shot.id, err.code, err.message)
		return
	}
	_mcp_respond(shot.id, result)
}
