package code_canvas

// =============================================================================
// LIVE-SHIFTING BYTE MARKERS & SNIPPET TABSTOPS (`markers.odin`)
// =============================================================================
// Keeps snippet tabstops (`${1:item}`, `${2:list}`, `$0`), squiggles, and inline
// range highlights 100% synchronized across arbitrary edits without drifting!

import "core:strconv"
import "core:strings"

Byte_Marker :: struct {
	id:    u32,
	start: int,
	end:   int,
	tag:   u32,
}

Tabstop_Session :: struct {
	active:   bool,
	idx:      int,
	count:    int,
	stops:    [8]Byte_Marker,
	final_at: int, // `$0` exit offset (`-1` if none)
}

// Shifts a byte marker cleanly in response to replacing `[edit_start, edit_start + del_len)`
// with `ins_len` bytes.
marker_shift :: proc(m: ^Byte_Marker, edit_start, del_len, ins_len: int) {
	if m == nil do return
	delta := ins_len - del_len
	edit_end := edit_start + del_len

	// Shift `start`: pure insertions right at `m.start` of a non-empty marker expand it
	// (e.g., typing at the left edge of a snippet tabstop), whereas zero-width point markers
	// and deletions/replacements strictly ending at `m.start` shift right.
	if m.start > edit_end || (m.start == edit_end && (del_len > 0 || m.end == m.start)) {
		m.start += delta
	} else if m.start > edit_start {
		m.start = edit_start + ins_len
	}

	// Shift `end` (edits strictly inside `[start, end]` expand/contract the marker!)
	if m.end >= edit_end {
		m.end += delta
	} else if m.end >= edit_start {
		m.end = edit_start + ins_len
	}
	if m.end < m.start do m.end = m.start
}

tabstop_shift_on_edit :: proc(ts: ^Tabstop_Session, edit_start, del_len, ins_len: int) {
	if ts == nil || !ts.active do return
	for i in 0 ..< ts.count {
		marker_shift(&ts.stops[i], edit_start, del_len, ins_len)
	}
	if ts.final_at >= 0 {
		fm := Byte_Marker{start = ts.final_at, end = ts.final_at}
		marker_shift(&fm, edit_start, del_len, ins_len)
		ts.final_at = fm.start
	}
}

tabstop_clear :: proc(ts: ^Tabstop_Session) {
	if ts == nil do return
	ts.active   = false
	ts.idx      = 0
	ts.count    = 0
	ts.final_at = -1
}

// Expands VS Code / Odin snippet syntax (`$0`, `$1`, `${1:default}`) relative to `base_offset`,
// returning the expanded plain text + populated live-shifting `Tabstop_Session`!
expand_snippet_into_tabstops :: proc(
	snippet:     string,
	base_offset: int,
	allocator   := context.temp_allocator,
) -> (expanded: string, session: Tabstop_Session) {
	sb := strings.builder_make(0, len(snippet), allocator)
	session.final_at = -1

	_Stop_Slot :: struct {
		num:   int,
		start: int,
		end:   int,
	}
	raw_stops := make([dynamic]_Stop_Slot, 0, 8, context.temp_allocator)

	i := 0
	for i < len(snippet) {
		if snippet[i] == '$' && i + 1 < len(snippet) {
			if snippet[i + 1] == '{' {
				// `${N:default}` or `${N}`
				close_b := strings.index_byte(snippet[i + 2:], '}')
				if close_b >= 0 {
					inner := snippet[i + 2 : i + 2 + close_b]
					num_s := inner
					def_s := ""
					if colon := strings.index_byte(inner, ':'); colon >= 0 {
						num_s = inner[:colon]
						def_s = inner[colon + 1:]
					}
					if n, ok := strconv.parse_int(num_s); ok {
						st_off := base_offset + strings.builder_len(sb)
						strings.write_string(&sb, def_s)
						en_off := base_offset + strings.builder_len(sb)
						if n == 0 {
							session.final_at = en_off
						} else {
							append(&raw_stops, _Stop_Slot{n, st_off, en_off})
						}
						i += close_b + 3
						continue
					}
				}
			} else if snippet[i + 1] >= '0' && snippet[i + 1] <= '9' {
				n := int(snippet[i + 1] - '0')
				cur_off := base_offset + strings.builder_len(sb)
				if n == 0 {
					session.final_at = cur_off
				} else {
					append(&raw_stops, _Stop_Slot{n, cur_off, cur_off})
				}
				i += 2
				continue
			}
		}
		strings.write_byte(&sb, snippet[i])
		i += 1
	}

	// Sort numbered tabstops 1, 2, 3... into `session.stops`
	for a in 0 ..< len(raw_stops) {
		for b in a + 1 ..< len(raw_stops) {
			if raw_stops[b].num < raw_stops[a].num {
				raw_stops[a], raw_stops[b] = raw_stops[b], raw_stops[a]
			}
		}
	}
	for rs in raw_stops {
		if session.count >= len(session.stops) do break
		session.stops[session.count] = Byte_Marker{
			id    = u32(rs.num),
			start = rs.start,
			end   = rs.end,
		}
		session.count += 1
	}
	if session.count > 0 {
		session.active = true
		session.idx    = 0
	}
	return strings.to_string(sb), session
}

// Advances to the next tabstop, returning its byte selection `(start, end)` and whether a stop was jumped to.
tabstop_advance :: proc(ts: ^Tabstop_Session, reverse: bool = false) -> (start, end: int, jumped: bool) {
	if ts == nil || !ts.active do return 0, 0, false
	if reverse {
		if ts.idx > 0 {
			ts.idx -= 1
			m := ts.stops[ts.idx]
			return m.start, m.end, true
		}
		return 0, 0, false
	}
	if ts.idx + 1 < ts.count {
		ts.idx += 1
		m := ts.stops[ts.idx]
		return m.start, m.end, true
	}
	// Jump to `$0` exit offset and finish session
	fin := ts.final_at
	tabstop_clear(ts)
	if fin >= 0 {
		return fin, fin, true
	}
	return 0, 0, false
}
