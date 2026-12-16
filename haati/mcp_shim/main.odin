package mcp_shim

// MCP stdio server bridging Claude Code (or any MCP client) to the MoonHug
// editor's TCP bridge (docs/McpBridge.md). Speaks newline-delimited JSON-RPC
// 2.0 on stdin/stdout — the small MCP surface an agent needs: initialize,
// tools/list, tools/call, ping. The editor side is moonhug/editor/
// mcp_bridge.odin, the shared wire protocol moonhug/editor/mcp.
//
// The shim owns session stability: it discovers the editor through the
// bridge file, reconnects with fresh state when the editor restarts, and
// answers tool calls with a retry hint while the editor is down — the MCP
// session itself never dies with the editor.
//
// Run from the repo root (the bridge file path is root-relative); an
// explicit path to mcp_bridge.json may be passed as the only argument.

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import mcp "haati:editor/mcp"

PROTOCOL_VERSION :: "2025-06-18"
EDITOR_CALL_TIMEOUT :: 30 * time.Second
CONNECT_TIMEOUT :: 2 * time.Second
MAX_STDIN_LINE_BYTES :: 16 * 1024 * 1024

_shim: struct {
	bridge_path:  string,
	sock:         net.TCP_Socket,
	connected:    bool,
	fb:           mcp.Frame_Buffer,
	next_id:      i64,
	initialized:  u32, // atomic: 1 once client has completed initialize handshake
	shutdown:     u32, // atomic: 1 on stdin EOF so watcher exits cleanly
	link_mutex:   sync.Mutex, // guards sock/connected/fb/next_id
	out_mutex:    sync.Mutex, // guards stdout (watcher notifies from its thread)
	stderr_mutex: sync.Mutex, // guards atomic stderr log writes
}

// A session usually starts before the editor does — tools/list then comes
// back empty. The watcher polls for the bridge and pushes tools/list_changed
// the moment the editor appears (only after MCP initialize), so the client
// re-lists without a reconnect. All socket dial/handshake/auth I/O runs
// WITHOUT holding link_mutex so live stdin RPC calls are never starved.
_watch_editor :: proc(_: ^thread.Thread) {
	context.allocator = runtime.default_allocator()
	for intrinsics.atomic_load_explicit(&_shim.shutdown, .Acquire) == 0 {
		for _ in 0 ..< 20 {
			if intrinsics.atomic_load_explicit(&_shim.shutdown, .Acquire) != 0 do return
			time.sleep(100 * time.Millisecond)
		}
		if intrinsics.atomic_load_explicit(&_shim.shutdown, .Acquire) != 0 do return

		already_connected := false
		bridge_path := ""
		{
			sync.mutex_guard(&_shim.link_mutex)
			already_connected = _shim.connected
			bridge_path = strings.clone(_shim.bridge_path, context.temp_allocator)
		}
		if already_connected {
			free_all(context.temp_allocator)
			continue
		}

		sock, port, resolved_bp, leftover, err_msg := _dial_and_auth_editor(bridge_path, CONNECT_TIMEOUT)
		notify := false
		if err_msg == "" {
			sync.mutex_guard(&_shim.link_mutex)
			if _shim.connected || intrinsics.atomic_load_explicit(&_shim.shutdown, .Acquire) != 0 {
				net.close(sock)
			} else {
				_ = net.set_option(sock, .Receive_Timeout, EDITOR_CALL_TIMEOUT)
				_shim.sock = sock
				_shim.connected = true
				clear(&_shim.fb.data)
				if len(leftover) > 0 {
					append(&_shim.fb.data, ..leftover)
				}
				if resolved_bp != "" && resolved_bp != _shim.bridge_path {
					delete(_shim.bridge_path)
					_shim.bridge_path = strings.clone(resolved_bp, runtime.default_allocator())
				}
				notify = true
			}
		}
		if notify {
			_logf("connected to editor on port %d", port)
			if intrinsics.atomic_load_explicit(&_shim.initialized, .Acquire) != 0 &&
				intrinsics.atomic_load_explicit(&_shim.shutdown, .Acquire) == 0 {
				_out(`{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}`)
			}
		}
		free_all(context.temp_allocator)
	}
}

_resolve_bridge_path :: proc(explicit_arg: string, allocator := context.temp_allocator) -> string {
	if explicit_arg != "" do return strings.clone(explicit_arg, allocator)
	// Walk upward from CWD (and exe dir) checking standard UserSettings / haati/UserSettings bridge files.
	probe_root :: proc(base: string, allocator: runtime.Allocator) -> (string, bool) {
		rel_paths := [4]string{
			mcp.BRIDGE_FILE_USER_SETTINGS,
			mcp.BRIDGE_FILE_HAATI_USER_SETTINGS,
			mcp.BRIDGE_FILE_FROM_EDITOR,
			mcp.BRIDGE_FILE_FROM_ROOT,
		}
		dir := base
		for _ in 0 ..< 4 {
			if dir == "" do break
			for rel in rel_paths {
				if p, err := filepath.join({dir, rel}, context.temp_allocator); err == nil && os.exists(p) {
					return strings.clone(p, allocator), true
				}
			}
			// Also handle workspace-root invocation (`Haati_Engine/` subdirectory).
			if p, err := filepath.join({dir, "Haati_Engine", mcp.BRIDGE_FILE_USER_SETTINGS}, context.temp_allocator); err == nil && os.exists(p) {
				return strings.clone(p, allocator), true
			}
			if p, err := filepath.join({dir, "Haati_Engine", mcp.BRIDGE_FILE_HAATI_USER_SETTINGS}, context.temp_allocator); err == nil && os.exists(p) {
				return strings.clone(p, allocator), true
			}
			parent := filepath.dir(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
		return "", false
	}

	if cwd, cerr := os.get_working_directory(context.temp_allocator); cerr == nil {
		if found, ok := probe_root(cwd, allocator); ok do return found
	}
	if exe_path, eerr := os.get_executable_path(context.temp_allocator); eerr == nil && exe_path != "" {
		exe_dir := filepath.dir(exe_path)
		if found, ok := probe_root(exe_dir, allocator); ok do return found
	}
	return strings.clone(mcp.BRIDGE_FILE_USER_SETTINGS, allocator)
}

main :: proc() {
	explicit_arg := len(os.args) > 1 ? os.args[1] : ""
	_shim.bridge_path = _resolve_bridge_path(explicit_arg, runtime.default_allocator())
	_shim.fb.data = make([dynamic]u8, 0, 0, runtime.default_allocator())

	watcher := thread.create(_watch_editor)
	if watcher != nil do thread.start(watcher)
	defer {
		intrinsics.atomic_store_explicit(&_shim.shutdown, 1, .Release)
		if watcher != nil {
			thread.join(watcher)
			thread.destroy(watcher)
		}
		sync.mutex_guard(&_shim.link_mutex)
		_disconnect()
		delete(_shim.fb.data)
		delete(_shim.bridge_path)
	}

	stdin_buf := make([dynamic]u8, 0, 0, runtime.default_allocator())
	defer delete(stdin_buf)
	discarding_long_line := false
	chunk: [65536]u8
	for {
		n, rerr := os.read(os.stdin, chunk[:])
		if n > 0 {
			incoming := chunk[:n]
			for len(incoming) > 0 {
				if discarding_long_line {
					nl := -1
					for b, i in incoming {
						if b == '\n' {
							nl = i
							break
						}
					}
					if nl < 0 {
						incoming = nil
						break
					}
					incoming = incoming[nl + 1:]
					discarding_long_line = false
					continue
				}

				nl := -1
				for b, i in incoming {
					if b == '\n' {
						nl = i
						break
					}
				}
				if nl >= 0 {
					line_part := incoming[:nl]
					incoming = incoming[nl + 1:]
					if len(stdin_buf) + len(line_part) > MAX_STDIN_LINE_BYTES {
						_logf("dropping oversized stdin line (>%d bytes)", MAX_STDIN_LINE_BYTES)
						clear(&stdin_buf)
						continue
					}
					append(&stdin_buf, ..line_part)
					line := strings.trim_space(string(stdin_buf[:]))
					if len(line) > 0 do _handle_line(line)
					clear(&stdin_buf)
					free_all(context.temp_allocator)
				} else {
					if len(stdin_buf) + len(incoming) > MAX_STDIN_LINE_BYTES {
						_logf("dropping oversized stdin line (>%d bytes)", MAX_STDIN_LINE_BYTES)
						clear(&stdin_buf)
						discarding_long_line = true
						incoming = nil
						break
					}
					append(&stdin_buf, ..incoming)
					incoming = nil
				}
			}
		}
		if rerr != nil || n <= 0 {
			if !discarding_long_line && len(stdin_buf) > 0 {
				line := strings.trim_space(string(stdin_buf[:]))
				if len(line) > 0 do _handle_line(line)
				clear(&stdin_buf)
				free_all(context.temp_allocator)
			}
			break // client closed stdin: exit cleanly
		}
	}
}

_out :: proc(line: string) {
	sync.mutex_guard(&_shim.out_mutex)
	payload := strings.concatenate({line, "\n"}, context.temp_allocator)
	bytes := transmute([]u8)payload
	written := 0
	for written < len(bytes) {
		n, err := os.write(os.stdout, bytes[written:])
		if err != nil || n <= 0 {
			_logf("stdout write failed after %d/%d bytes: %v", written, len(bytes), err)
			break
		}
		written += n
	}
}

_logf :: proc(f: string, args: ..any) {
	body := fmt.tprintf(f, ..args)
	full := fmt.tprintf("[mcp_shim] %s\n", body)
	sync.mutex_guard(&_shim.stderr_mutex)
	_, _ = os.write(os.stderr, transmute([]u8)full)
}

// --- JSON value writer -----------------------------------------------------------
// core json can't re-marshal a parsed json.Value, so the shim writes values
// itself (id echo, argument forwarding, image-field stripping).

_write_value :: proc(b: ^strings.Builder, v: json.Value) {
	switch t in v {
	case json.Null:
		strings.write_string(b, "null")
	case json.Boolean:
		strings.write_string(b, t ? "true" : "false")
	case json.Integer:
		fmt.sbprintf(b, "%d", t)
	case json.Float:
		if math.is_nan(f64(t)) || math.is_inf(f64(t)) {
			strings.write_string(b, "null")
		} else {
			fmt.sbprintf(b, "%.17g", t)
		}
	case json.String:
		_write_json_string(b, t)
	case json.Array:
		strings.write_byte(b, '[')
		for e, i in t {
			if i > 0 do strings.write_byte(b, ',')
			_write_value(b, e)
		}
		strings.write_byte(b, ']')
	case json.Object:
		strings.write_byte(b, '{')
		first := true
		for k, e in t {
			if !first do strings.write_byte(b, ',')
			first = false
			_write_json_string(b, k)
			strings.write_byte(b, ':')
			_write_value(b, e)
		}
		strings.write_byte(b, '}')
	}
}

_write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for r in s {
		switch r {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			if r < 0x20 {
				fmt.sbprintf(b, `\u%04x`, int(r))
			} else {
				strings.write_rune(b, r)
			}
		}
	}
	strings.write_byte(b, '"')
}

_json_string_text :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	_write_json_string(&b, s)
	return strings.to_string(b)
}

_value_text :: proc(v: json.Value) -> string {
	b := strings.builder_make(context.temp_allocator)
	_write_value(&b, v)
	return strings.to_string(b)
}

// --- JSON-RPC dispatch -----------------------------------------------------------

_handle_line :: proc(line: string) {
	val, jerr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if jerr != nil {
		_logf("bad json-rpc line: %v", jerr)
		_out(`{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}`)
		return
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		_out(`{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}`)
		return
	}

	id_val, has_id := obj["id"]
	id_text := has_id ? _value_text(id_val) : "null"

	method_val, has_method := obj["method"]
	method, method_is_str := method_val.(json.String)
	if !has_method || !method_is_str || method == "" {
		_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32600,"message":"Invalid Request"}}}}`, id_text))
		return
	}

	switch method {
	case "notifications/initialized":
		intrinsics.atomic_store_explicit(&_shim.initialized, 1, .Release)
		return
	case "notifications/cancelled", "notifications/roots/list_changed":
		// fire-and-forget JSON-RPC notifications
		return
	}
	// JSON-RPC 2.0: messages without `id` are notifications and must NEVER receive a response.
	if !has_id {
		return
	}

	switch method {
	case "initialize":
		requested := PROTOCOL_VERSION
		if params, has := obj["params"].(json.Object); has {
			if pv, pv_ok := params["protocolVersion"].(json.String); pv_ok do requested = pv
		}
		_out(fmt.tprintf(
			`{{"jsonrpc":"2.0","id":%s,"result":{{"protocolVersion":%s,"capabilities":{{"tools":{{"listChanged":true}}}},"serverInfo":{{"name":"haati-editor","version":"0.1.0"}}}}}}`,
			id_text, _json_string_text(requested)))
		intrinsics.atomic_store_explicit(&_shim.initialized, 1, .Release)
	case "ping":
		_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{}}}}`, id_text))
	case "tools/list":
		_tools_list(id_text)
	case "tools/call":
		params, _ := obj["params"].(json.Object)
		_tools_call(id_text, params)
	case:
		err_msg := fmt.tprintf("method not found: %s", method)
		_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32601,"message":%s}}}}`, id_text, _json_string_text(err_msg)))
	}
}

_tools_list :: proc(id_text: string) {
	result, err_msg := _editor_call("describe", "{}")
	if err_msg != "" {
		// No editor: an empty tool list keeps the session alive; the client
		// re-lists later and finds the tools once the editor is up.
		_logf("tools/list without editor: %s", err_msg)
		_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{"tools":[]}}}}`, id_text))
		return
	}
	_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":{{"tools":%s}}}}`, id_text, result))
}

_tools_call :: proc(id_text: string, params: json.Object) {
	name, n_ok := params["name"].(json.String)
	if !n_ok {
		_tool_error(id_text, "tools/call needs params.name")
		return
	}
	args_text := "{}"
	if args, has := params["arguments"]; has {
		if _, is_null := args.(json.Null); !is_null {
			if _, is_o := args.(json.Object); is_o {
				args_text = _value_text(args)
			} else {
				_out(fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"error":{{"code":-32602,"message":"params.arguments must be a JSON object"}}}}`, id_text))
				return
			}
		}
	}

	result, err_msg := _editor_call(name, args_text)
	if err_msg != "" {
		_tool_error(id_text, err_msg)
		return
	}

	// Result → MCP content. A result carrying image_base64 becomes text +
	// image blocks, with the blob stripped from the text copy.
	rval, rerr := json.parse(transmute([]u8)result, allocator = context.temp_allocator)
	image_b64, image_mime: string
	text := result
	if rerr == nil {
		if robj, is_o := rval.(json.Object); is_o {
			if b64, has := robj["image_base64"].(json.String); has {
				image_b64 = b64
				image_mime = "image/png"
				if m, m_has := robj["image_mime"].(json.String); m_has do image_mime = m
				delete_key(&robj, "image_base64")
				delete_key(&robj, "image_mime")
				text = _value_text(robj)
			}
		}
	}

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"jsonrpc":"2.0","id":%s,"result":{{"content":[{{"type":"text","text":`, id_text)
	_write_json_string(&b, text)
	strings.write_byte(&b, '}')
	if image_b64 != "" {
		strings.write_string(&b, `,{"type":"image","data":`)
		_write_json_string(&b, image_b64)
		strings.write_string(&b, `,"mimeType":`)
		_write_json_string(&b, image_mime)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `]}}`)
	_out(strings.to_string(b))
}

// MCP tool-level failure: isError result, not a protocol error — the model
// sees the message and can act on it (retry, fix arguments).
_tool_error :: proc(id_text: string, message: string) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"jsonrpc":"2.0","id":%s,"result":{{"isError":true,"content":[{{"type":"text","text":`, id_text)
	_write_json_string(&b, message)
	strings.write_string(&b, `}]}}`)
	_out(strings.to_string(b))
}

// --- Editor link -----------------------------------------------------------------

_disconnect :: proc() {
	if _shim.connected do net.close(_shim.sock)
	_shim.connected = false
	clear(&_shim.fb.data)
}

_parse_auth_ok :: proc(payload: []u8) -> bool {
	val, err := json.parse(payload, allocator = context.temp_allocator)
	if err != nil do return false
	obj, is_obj := val.(json.Object)
	if !is_obj do return false
	ok_val, is_bool := obj["ok"].(json.Boolean)
	return is_bool && bool(ok_val)
}

_dial_and_auth_editor :: proc(
	cur_bridge_path: string,
	timeout: time.Duration,
) -> (sock: net.TCP_Socket, port: int, resolved_bp: string, leftover: []u8, err_msg: string) {
	bp := cur_bridge_path
	if len(os.args) <= 1 && !os.exists(bp) {
		cand := _resolve_bridge_path("", context.temp_allocator)
		if os.exists(cand) {
			bp = cand
			resolved_bp = cand
		}
	}
	data, rerr := os.read_entire_file(bp, context.temp_allocator)
	if rerr != nil {
		return {}, 0, "", nil, "Haati editor is not running (no bridge file) — start the editor and retry in a few seconds"
	}
	info: mcp.Bridge_Info
	if json.unmarshal(data, &info, allocator = context.temp_allocator) != nil || info.port == 0 {
		return {}, 0, "", nil, "bridge file unreadable — editor restarting? retry in a few seconds"
	}

	// Single aggregate monotonic wall-clock deadline across dial + handshake + auth.
	deadline := time.tick_now()

	s, derr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = info.port})
	if derr != nil {
		return {}, 0, "", nil, "Haati editor is not reachable (stale bridge file?) — start the editor and retry in a few seconds"
	}
	if rem := timeout - time.tick_since(deadline); rem <= 0 {
		net.close(s)
		return {}, 0, "", nil, "editor connect timed out"
	} else {
		_ = net.set_option(s, .Send_Timeout, rem)
		_ = net.set_option(s, .Receive_Timeout, rem)
	}

	// Handshake line, then token auth.
	line: [64]u8
	got := 0
	for got < len(line) {
		rem := timeout - time.tick_since(deadline)
		if rem <= 0 {
			net.close(s)
			return {}, 0, "", nil, "editor handshake timed out"
		}
		_ = net.set_option(s, .Receive_Timeout, rem)
		n, lerr := net.recv_tcp(s, line[got:got + 1])
		if lerr != nil || n == 0 {
			net.close(s)
			return {}, 0, "", nil, "editor handshake failed"
		}
		if line[got] == '\n' {
			got += 1
			break
		}
		got += 1
	}
	if string(line[:got]) != mcp.HANDSHAKE {
		net.close(s)
		return {}, 0, "", nil, fmt.tprintf("editor protocol mismatch (expected %q)", strings.trim_space(mcp.HANDSHAKE))
	}

	auth := fmt.tprintf(`{{"token":%s}}`, _json_string_text(info.token))
	if !mcp.write_frame(s, transmute([]u8)auth) {
		net.close(s)
		return {}, 0, "", nil, "editor auth send failed"
	}

	local_fb: mcp.Frame_Buffer
	local_fb.data = make([dynamic]u8, 0, 256, context.temp_allocator)
	buf: [4096]u8
	auth_ok := false
	for {
		rem := timeout - time.tick_since(deadline)
		if rem <= 0 {
			net.close(s)
			return {}, 0, "", nil, "editor auth timed out — retry in a few seconds"
		}
		payload, ok, malformed := mcp.frame_buffer_next(&local_fb)
		if malformed {
			net.close(s)
			return {}, 0, "", nil, "editor returned malformed auth frame"
		}
		if ok {
			auth_ok = _parse_auth_ok(payload)
			mcp.frame_buffer_consume(&local_fb)
			break
		}
		_ = net.set_option(s, .Receive_Timeout, rem)
		n, recv_err := net.recv_tcp(s, buf[:])
		if recv_err != nil || n == 0 {
			net.close(s)
			return {}, 0, "", nil, "editor auth connection closed"
		}
		mcp.frame_buffer_push(&local_fb, buf[:n])
	}
	if !auth_ok {
		net.close(s)
		return {}, 0, "", nil, "editor rejected the auth token (stale bridge file?) — retry in a few seconds"
	}
	return s, info.port, resolved_bp, local_fb.data[:], ""
}

_connect :: proc() -> (err_msg: string) {
	if _shim.connected do return ""
	sock, port, resolved_bp, leftover, derr := _dial_and_auth_editor(_shim.bridge_path, CONNECT_TIMEOUT)
	if derr != "" do return derr
	_ = net.set_option(sock, .Receive_Timeout, EDITOR_CALL_TIMEOUT)
	_shim.sock = sock
	_shim.connected = true
	clear(&_shim.fb.data)
	if len(leftover) > 0 {
		append(&_shim.fb.data, ..leftover)
	}
	if resolved_bp != "" && resolved_bp != _shim.bridge_path {
		delete(_shim.bridge_path)
		_shim.bridge_path = strings.clone(resolved_bp, runtime.default_allocator())
	}
	_logf("connected to editor on port %d", port)
	return ""
}

// One complete frame from the editor, bounded by aggregate monotonic wall-clock deadline.
_read_frame :: proc(deadline_start: time.Tick, timeout: time.Duration) -> ([]u8, bool) {
	buf: [65536]u8
	for {
		payload, ok, malformed := mcp.frame_buffer_next(&_shim.fb)
		if malformed {
			_disconnect()
			return nil, false
		}
		if ok do return payload, true
		rem := timeout - time.tick_since(deadline_start)
		if rem <= 0 {
			_disconnect()
			return nil, false
		}
		_ = net.set_option(_shim.sock, .Receive_Timeout, rem)
		n, rerr := net.recv_tcp(_shim.sock, buf[:])
		if rerr != nil || n == 0 {
			_disconnect()
			return nil, false
		}
		mcp.frame_buffer_push(&_shim.fb, buf[:n])
	}
}

// Sends one tool request and returns the matching result JSON text. err_msg
// is human-readable and pre-phrased for the model (includes retry guidance).
// Serialized against the watcher thread by link_mutex. Transparently reconnects
// once if an existing idle socket died (e.g., after editor restart).
_editor_call :: proc(tool: string, params_json: string) -> (result: string, err_msg: string) {
	sync.mutex_guard(&_shim.link_mutex)

	for attempt in 0 ..< 2 {
		was_connected := _shim.connected
		if msg := _connect(); msg != "" do return "", msg

		_shim.next_id += 1
		req_id := _shim.next_id
		req := fmt.tprintf(`{{"id":%d,"tool":%s,"params":%s}}`, req_id, _json_string_text(tool), params_json)
		if !mcp.write_frame(_shim.sock, transmute([]u8)req) {
			_disconnect()
			if was_connected && attempt == 0 do continue
			return "", "editor connection lost while sending — retry in a few seconds"
		}

		deadline := time.tick_now()
		retry_dead_socket := false
		for {
			if time.tick_since(deadline) > EDITOR_CALL_TIMEOUT {
				_disconnect()
				return "", "editor call timed out (>30s) — retry in a few seconds"
			}
			payload, ok := _read_frame(deadline, EDITOR_CALL_TIMEOUT)
			if !ok {
				// Never retry arbitrary tools after `write_frame` succeeded (could double-execute
				// mutating editor tools). Only idempotent `"describe"` (`tools/list`) may retry.
				if tool == "describe" && was_connected && attempt == 0 && time.tick_since(deadline) < 2 * time.Second {
					retry_dead_socket = true
					break
				}
				return "", "editor connection lost while waiting (editor closed or busy >30s) — retry in a few seconds"
			}
			val, jerr := json.parse(payload, allocator = context.temp_allocator)
			mcp.frame_buffer_consume(&_shim.fb)
			if jerr != nil do continue
			obj, is_o := val.(json.Object)
			if !is_o do continue
			id_f: i64
			#partial switch idv in obj["id"] {
			case json.Integer:
				id_f = idv
			case json.Float:
				id_f = i64(idv)
			}
			if id_f != req_id do continue

			status, _ := obj["status"].(json.String)
			if status == "ok" {
				r, has := obj["result"]
				if !has do return "{}", ""
				return _value_text(r), ""
			}
			if eobj, e_ok := obj["error"].(json.Object); e_ok {
				code, _ := eobj["code"].(json.String)
				message, _ := eobj["message"].(json.String)
				return "", fmt.tprintf("editor error [%s]: %s", code, message)
			}
			return "", "editor returned a malformed response"
		}
		if retry_dead_socket do continue
	}
	return "", "editor connection lost — retry in a few seconds"
}
