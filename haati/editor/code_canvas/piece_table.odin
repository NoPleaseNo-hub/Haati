package code_canvas

// =============================================================================
// PIECE TABLE TEXT ENGINE WITH TIME-COALESCED UNDO (`piece_table.odin`)
// =============================================================================
// Inspired by Bragi's Piece Table, built for Haati's L3 `code_canvas`:
//   - Preserves literal `\t` inside strings, raw strings, and indentation (NEVER
//     strips or mangles tabs!). Normalizes CRLF -> LF on load cleanly.
//   - Append-only `add_buf` + sequential piece coalescing for O(1) typing.
//   - Lazily materialized contiguous `flat_text` + `line_starts` rebuilt on demand
//     so AST parsing, syntax coloring, and compiler `-overlay` reads stay zero-copy!
//   - Time-coalesced piece-slice + cursor undo/redo history with zero leaks.

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_UNDO_FRAMES      :: 512
UNDO_COALESCE_WINDOW :: f64(0.45)

Piece_Source :: enum u8 {
	Original = 0,
	Add      = 1,
}

Piece :: struct {
	source:     Piece_Source,
	start:      int, // Byte offset into `original` or `add_buf`
	length:     int, // Byte length
	line_count: int, // Number of `\n` bytes inside this piece
}

Cursor :: struct {
	pos:         int, // Caret byte offset
	anchor:      int, // Selection anchor byte offset (`anchor == pos` -> no selection)
	desired_col: int, // Preserved column for vertical Up/Down movement
}

Undo_Frame :: struct {
	pieces:      []Piece,
	cursors:     []Cursor,
	timestamp:   f64,
	is_discrete: bool,
}

Piece_Table :: struct {
	allocator:   runtime.Allocator,
	original:    []u8,
	add_buf:     [dynamic]u8,
	pieces:      [dynamic]Piece,
	total_bytes: int,
	total_lines: int, // >= 1
	revision:    u64,
	had_crlf:    bool,

	// Lazy materialized contiguous view & line starts (invalidated when `flat_rev != revision`)
	flat_buf:    [dynamic]u8,
	line_starts: [dynamic]int,
	flat_rev:    u64,

	// Undo / Redo history
	undo_stack:  [dynamic]Undo_Frame,
	redo_stack:  [dynamic]Undo_Frame,
	last_edit_t: f64,
}

pt_init :: proc(pt: ^Piece_Table, initial_text: string = "", allocator := context.allocator) {
	if pt == nil do return
	pt.allocator   = allocator
	pt.add_buf     = make([dynamic]u8, 0, 1024, allocator)
	pt.pieces      = make([dynamic]Piece, 0, 32, allocator)
	pt.flat_buf    = make([dynamic]u8, 0, max(len(initial_text) + 64, 256), allocator)
	pt.line_starts = make([dynamic]int, 0, 64, allocator)
	pt.undo_stack  = make([dynamic]Undo_Frame, 0, 32, allocator)
	pt.redo_stack  = make([dynamic]Undo_Frame, 0, 16, allocator)
	pt.revision    = 1
	pt.flat_rev    = 0
	pt_reset(pt, initial_text)
}

pt_destroy :: proc(pt: ^Piece_Table) {
	if pt == nil do return
	alloc := pt.allocator
	if alloc.procedure == nil do return
	if pt.original != nil do delete(pt.original, alloc)
	delete(pt.add_buf)
	delete(pt.pieces)
	delete(pt.flat_buf)
	delete(pt.line_starts)
	_free_undo_stack(&pt.undo_stack, alloc)
	_free_undo_stack(&pt.redo_stack, alloc)
	delete(pt.undo_stack)
	delete(pt.redo_stack)
	pt^ = {}
}

@(private = "file")
_free_undo_frame :: proc(f: Undo_Frame, alloc: runtime.Allocator) {
	if f.pieces  != nil do delete(f.pieces, alloc)
	if f.cursors != nil do delete(f.cursors, alloc)
}

@(private = "file")
_free_undo_stack :: proc(st: ^[dynamic]Undo_Frame, alloc: runtime.Allocator) {
	for f in st^ do _free_undo_frame(f, alloc)
	clear(st)
}

@(private = "file")
_count_newlines :: proc(data: []u8) -> int {
	n := 0
	for b in data {
		if b == '\n' do n += 1
	}
	return n
}

@(private = "file")
_normalize_crlf_preserving_tabs :: proc(src: string, alloc: runtime.Allocator) -> (out: []u8, had_crlf: bool) {
	if len(src) == 0 do return nil, false
	cr_cnt := 0
	for i in 0 ..< len(src) {
		if src[i] == '\r' do cr_cnt += 1
	}
	if cr_cnt == 0 {
		buf := make([]u8, len(src), alloc)
		copy(buf, src)
		return buf, false
	}
	// Build exact LF bytes while preserving every literal `\t` byte untouched!
	dyn := make([dynamic]u8, 0, len(src), alloc)
	for i := 0; i < len(src); i += 1 {
		if src[i] == '\r' {
			if i + 1 < len(src) && src[i + 1] == '\n' {
				had_crlf = true
				continue // skip `\r` before `\n`
			}
			append(&dyn, '\n')
			continue
		}
		append(&dyn, src[i])
	}
	res := make([]u8, len(dyn), alloc)
	copy(res, dyn[:])
	delete(dyn)
	return res, had_crlf
}

// Resets the Piece Table cleanly to `src`, preserving literal `\t` and clearing undo/redo.
pt_reset :: proc(pt: ^Piece_Table, src: string) {
	if pt == nil do return
	alloc := pt.allocator
	if pt.original != nil {
		delete(pt.original, alloc)
		pt.original = nil
	}
	clear(&pt.add_buf)
	clear(&pt.pieces)
	_free_undo_stack(&pt.undo_stack, alloc)
	_free_undo_stack(&pt.redo_stack, alloc)

	norm, had_cr := _normalize_crlf_preserving_tabs(src, alloc)
	pt.original    = norm
	pt.had_crlf    = had_cr
	pt.total_bytes = len(norm)
	nl := _count_newlines(norm)
	pt.total_lines = nl + 1
	if len(norm) > 0 {
		append(&pt.pieces, Piece{
			source     = .Original,
			start      = 0,
			length     = len(norm),
			line_count = nl,
		})
	}
	pt.revision += 1
	pt.flat_rev = 0
}

pt_len :: #force_inline proc(pt: ^Piece_Table) -> int {
	return pt != nil ? pt.total_bytes : 0
}

pt_line_count :: #force_inline proc(pt: ^Piece_Table) -> int {
	return pt != nil ? max(pt.total_lines, 1) : 1
}

// Reads a single byte at `offset` directly from the piece list without flattening `pt`.
pt_byte_at :: proc(pt: ^Piece_Table, offset: int) -> (b: byte, ok: bool) {
	if pt == nil || offset < 0 || offset >= pt.total_bytes do return 0, false
	if pt.flat_rev == pt.revision && offset < len(pt.flat_buf) {
		return pt.flat_buf[offset], true
	}
	rem := offset
	for pc in pt.pieces {
		if rem < pc.length {
			chunk := _piece_bytes(pt, pc)
			if rem < len(chunk) do return chunk[rem], true
			return 0, false
		}
		rem -= pc.length
	}
	return 0, false
}

// Copies bytes `[lo, hi)` directly from the piece list without flattening `pt`.
pt_slice_range :: proc(pt: ^Piece_Table, lo, hi: int, allocator := context.temp_allocator) -> string {
	if pt == nil || hi <= lo do return ""
	s := clamp(lo, 0, pt.total_bytes)
	e := clamp(hi, s, pt.total_bytes)
	if e <= s do return ""
	if pt.flat_rev == pt.revision && e <= len(pt.flat_buf) {
		return strings.clone(string(pt.flat_buf[s:e]), allocator)
	}
	buf := make([]u8, e - s, allocator)
	dst_i := 0
	cur := 0
	for pc in pt.pieces {
		pc_end := cur + pc.length
		if pc_end > s && cur < e {
			chunk := _piece_bytes(pt, pc)
			c0 := max(s - cur, 0)
			c1 := min(e - cur, len(chunk))
			if c1 > c0 {
				copy(buf[dst_i:], chunk[c0:c1])
				dst_i += c1 - c0
			}
		}
		cur = pc_end
		if cur >= e do break
	}
	return string(buf[:dst_i])
}

@(private = "file")
_piece_bytes :: #force_inline proc(pt: ^Piece_Table, p: Piece) -> []u8 {
	if p.length <= 0 do return nil
	if p.source == .Original {
		return pt.original[p.start : p.start + p.length]
	}
	return pt.add_buf[p.start : p.start + p.length]
}

// Ensures the lazy contiguous buffer & `line_starts` are synced with `pt.revision`.
pt_ensure_flat :: proc(pt: ^Piece_Table) {
	if pt == nil || pt.flat_rev == pt.revision do return
	clear(&pt.flat_buf)
	if cap(pt.flat_buf) < pt.total_bytes {
		reserve(&pt.flat_buf, max(pt.total_bytes + 256, cap(pt.flat_buf) * 2))
	}
	clear(&pt.line_starts)
	append(&pt.line_starts, 0)

	off := 0
	for pc in pt.pieces {
		chunk := _piece_bytes(pt, pc)
		if len(chunk) == 0 do continue
		append(&pt.flat_buf, ..chunk)
		for b, i in chunk {
			if b == '\n' {
				append(&pt.line_starts, off + i + 1)
			}
		}
		off += len(chunk)
	}
	pt.total_bytes = len(pt.flat_buf)
	pt.total_lines = max(len(pt.line_starts), 1)
	pt.flat_rev    = pt.revision
}

// Returns the full contiguous text slice (valid until the next mutation of `pt`).
pt_text :: proc(pt: ^Piece_Table) -> string {
	if pt == nil do return ""
	pt_ensure_flat(pt)
	return string(pt.flat_buf[:])
}

pt_line_starts :: proc(pt: ^Piece_Table) -> []int {
	if pt == nil do return nil
	pt_ensure_flat(pt)
	return pt.line_starts[:]
}

// Returns `[start, end)` byte range of 1-based line `line_1b` excluding trailing `\n`.
pt_line_bounds :: proc(pt: ^Piece_Table, line_1b: int) -> (start, end: int) {
	if pt == nil do return 0, 0
	pt_ensure_flat(pt)
	n := len(pt.line_starts)
	if n == 0 do return 0, 0
	idx := clamp(line_1b - 1, 0, n - 1)
	start = pt.line_starts[idx]
	if idx + 1 < n {
		end = max(pt.line_starts[idx + 1] - 1, start)
	} else {
		end = len(pt.flat_buf)
	}
	return start, end
}

pt_line_text :: proc(pt: ^Piece_Table, line_1b: int) -> string {
	s, e := pt_line_bounds(pt, line_1b)
	txt := pt_text(pt)
	if e <= s || s >= len(txt) do return ""
	return txt[s:e]
}

pt_offset_to_line_col :: proc(pt: ^Piece_Table, offset: int) -> (line_1b, col_0b: int) {
	if pt == nil do return 1, 0
	pt_ensure_flat(pt)
	ls := pt.line_starts[:]
	if len(ls) == 0 do return 1, 0
	p := clamp(offset, 0, len(pt.flat_buf))
	lo := 0
	hi := len(ls) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if ls[mid] <= p { lo = mid } else { hi = mid - 1 }
	}
	return lo + 1, max(p - ls[lo], 0)
}

// Visual column helpers (accounting for hard `\t` tab stops and multi-byte UTF-8 runes)
pt_offset_to_visual_col :: proc(pt: ^Piece_Table, offset: int, tab_width: int = 4) -> int {
	if pt == nil do return 0
	tw := max(tab_width, 1)
	ln, _ := pt_offset_to_line_col(pt, offset)
	ls, le := pt_line_bounds(pt, ln)
	txt := pt_text(pt)
	target := clamp(offset, ls, le)
	vis := 0
	i := ls
	for i < target {
		if txt[i] == '\t' {
			vis += tw - (vis % tw)
			i += 1
		} else {
			_, sz := utf8.decode_rune_in_string(txt[i:target])
			vis += 1
			i += max(sz, 1)
		}
	}
	return vis
}

pt_line_visual_col_to_offset :: proc(pt: ^Piece_Table, line_1b, target_vis_col: int, tab_width: int = 4) -> int {
	if pt == nil do return 0
	tw := max(tab_width, 1)
	s, e := pt_line_bounds(pt, line_1b)
	if target_vis_col <= 0 || e <= s do return s
	txt := pt_text(pt)
	vis := 0
	i := s
	for i < e {
		next_vis := vis
		step := 1
		if txt[i] == '\t' {
			next_vis = vis + (tw - (vis % tw))
		} else {
			_, sz := utf8.decode_rune_in_string(txt[i:e])
			step = max(sz, 1)
			next_vis = vis + 1
		}
		if next_vis > target_vis_col {
			// Pick closest visual boundary
			if target_vis_col - vis < next_vis - target_vis_col do return i
			return min(i + step, e)
		}
		vis = next_vis
		i += step
		if vis == target_vis_col do return i
	}
	return e
}

pt_line_col_to_offset :: proc(pt: ^Piece_Table, line_1b, col_0b: int) -> int {
	s, e := pt_line_bounds(pt, line_1b)
	off := clamp(s + max(col_0b, 0), s, e)
	return pt_clamp_utf8(pt, off)
}

pt_clamp_utf8 :: proc(pt: ^Piece_Table, offset: int) -> int {
	txt := pt_text(pt)
	p := clamp(offset, 0, len(txt))
	for p > 0 && p < len(txt) && (txt[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

pt_prev_rune_offset :: proc(pt: ^Piece_Table, offset: int) -> int {
	txt := pt_text(pt)
	p := clamp(offset, 0, len(txt))
	if p == 0 do return 0
	p -= 1
	for p > 0 && (txt[p] & 0xC0) == 0x80 do p -= 1
	return p
}

pt_next_rune_offset :: proc(pt: ^Piece_Table, offset: int) -> int {
	txt := pt_text(pt)
	p := clamp(offset, 0, len(txt))
	if p >= len(txt) do return len(txt)
	_, sz := utf8.decode_rune_in_string(txt[p:])
	return min(p + max(sz, 1), len(txt))
}

// Inserts `text` at byte `offset` into the Piece Table (preserving literal `\t`, normalizing `\r\n` -> `\n`).
// Coalesces consecutive typing at the tail of `add_buf` into the existing piece in O(1)!
pt_insert :: proc(pt: ^Piece_Table, offset: int, text: string) -> (inserted_len: int) {
	if pt == nil || len(text) == 0 do return 0
	off := clamp(offset, 0, pt.total_bytes)

	add_start := len(pt.add_buf)
	nl := 0
	for i := 0; i < len(text); i += 1 {
		b := text[i]
		if b == '\r' {
			if i + 1 < len(text) && text[i + 1] == '\n' do continue
			b = '\n'
		}
		if b == '\n' do nl += 1
		append(&pt.add_buf, b)
	}
	ins_len := len(pt.add_buf) - add_start
	if ins_len <= 0 do return 0

	new_piece := Piece{
		source     = .Add,
		start      = add_start,
		length     = ins_len,
		line_count = nl,
	}

	// Find piece covering `off`
	cur_off := 0
	piece_idx := len(pt.pieces)
	rel_off := 0
	for pc, i in pt.pieces {
		if off <= cur_off + pc.length {
			piece_idx = i
			rel_off   = off - cur_off
			break
		}
		cur_off += pc.length
	}

	if piece_idx == len(pt.pieces) {
		// Append at very end: coalesce if last piece ends right at `add_start`!
		if len(pt.pieces) > 0 {
			last := &pt.pieces[len(pt.pieces) - 1]
			if last.source == .Add && last.start + last.length == add_start {
				last.length     += ins_len
				last.line_count += nl
				pt.total_bytes  += ins_len
				pt.total_lines  += nl
				pt.revision     += 1
				return ins_len
			}
		}
		append(&pt.pieces, new_piece)
	} else if rel_off == 0 {
		// Boundary BEFORE `piece_idx`: coalesce into previous piece if contiguous in `add_buf`!
		if piece_idx > 0 {
			prev := &pt.pieces[piece_idx - 1]
			if prev.source == .Add && prev.start + prev.length == add_start {
				prev.length     += ins_len
				prev.line_count += nl
				pt.total_bytes  += ins_len
				pt.total_lines  += nl
				pt.revision     += 1
				return ins_len
			}
		}
		inject_at(&pt.pieces, piece_idx, new_piece)
	} else if rel_off == pt.pieces[piece_idx].length {
		// Boundary AFTER `piece_idx`: coalesce into `piece_idx` if contiguous in `add_buf`!
		cur := &pt.pieces[piece_idx]
		if cur.source == .Add && cur.start + cur.length == add_start {
			cur.length     += ins_len
			cur.line_count += nl
			pt.total_bytes += ins_len
			pt.total_lines += nl
			pt.revision    += 1
			return ins_len
		}
		inject_at(&pt.pieces, piece_idx + 1, new_piece)
	} else {
		// Split `pt.pieces[piece_idx]` into `[left, new_piece, right]`
		orig := pt.pieces[piece_idx]
		left_len  := rel_off
		right_len := orig.length - rel_off
		left_nl   := _count_newlines(_piece_bytes(pt, Piece{orig.source, orig.start, left_len, 0}))
		right_nl  := orig.line_count - left_nl
		left_p := Piece{orig.source, orig.start, left_len, left_nl}
		right_p := Piece{orig.source, orig.start + rel_off, right_len, right_nl}
		pt.pieces[piece_idx] = left_p
		inject_at(&pt.pieces, piece_idx + 1, new_piece)
		inject_at(&pt.pieces, piece_idx + 2, right_p)
	}

	pt.total_bytes += ins_len
	pt.total_lines += nl
	pt.revision    += 1
	return ins_len
}

// Deletes byte range `[start, end)` from the Piece Table cleanly across any number of pieces.
pt_delete :: proc(pt: ^Piece_Table, start, end: int) -> (deleted_len: int) {
	if pt == nil do return 0
	s := clamp(min(start, end), 0, pt.total_bytes)
	e := clamp(max(start, end), 0, pt.total_bytes)
	if e <= s do return 0

	new_pieces := make([dynamic]Piece, 0, len(pt.pieces) + 1, context.temp_allocator)
	cur_off := 0
	new_bytes := 0
	new_nl := 0

	for pc in pt.pieces {
		ps := cur_off
		pe := cur_off + pc.length
		cur_off = pe

		if pe <= s || ps >= e {
			// Disjoint: keep untouched
			append(&new_pieces, pc)
			new_bytes += pc.length
			new_nl    += pc.line_count
			continue
		}
		// Keep left remainder `[ps, s)` if any
		if s > ps {
			l_len := s - ps
			l_nl  := _count_newlines(_piece_bytes(pt, Piece{pc.source, pc.start, l_len, 0}))
			append(&new_pieces, Piece{pc.source, pc.start, l_len, l_nl})
			new_bytes += l_len
			new_nl    += l_nl
		}
		// Keep right remainder `[e, pe)` if any
		if e < pe {
			r_off := e - ps
			r_len := pe - e
			r_nl  := _count_newlines(_piece_bytes(pt, Piece{pc.source, pc.start + r_off, r_len, 0}))
			append(&new_pieces, Piece{pc.source, pc.start + r_off, r_len, r_nl})
			new_bytes += r_len
			new_nl    += r_nl
		}
	}

	clear(&pt.pieces)
	append(&pt.pieces, ..new_pieces[:])
	deleted_len    = pt.total_bytes - new_bytes
	pt.total_bytes = new_bytes
	pt.total_lines = new_nl + 1
	pt.revision   += 1
	return deleted_len
}

pt_replace :: proc(pt: ^Piece_Table, start, end: int, new_text: string) -> (del_len, ins_len: int) {
	s := clamp(min(start, end), 0, pt_len(pt))
	e := clamp(max(start, end), 0, pt_len(pt))
	del_len = pt_delete(pt, s, e)
	ins_len = pt_insert(pt, s, new_text)
	return del_len, ins_len
}

// Snapshots current pieces + cursors BEFORE an edit (time-coalescing rapid typing!).
pt_push_undo :: proc(pt: ^Piece_Table, cursors: []Cursor, now_sec: f64, force_discrete: bool = false) {
	if pt == nil do return
	alloc := pt.allocator
	_free_undo_stack(&pt.redo_stack, alloc)

	// Coalesce continuous typing bursts (< 450 ms) into the latest non-discrete undo checkpoint
	if !force_discrete && len(pt.undo_stack) > 0 {
		top := &pt.undo_stack[len(pt.undo_stack) - 1]
		if !top.is_discrete && now_sec > 0 && (now_sec - pt.last_edit_t) < UNDO_COALESCE_WINDOW {
			pt.last_edit_t = now_sec
			return
		}
	}

	if len(pt.undo_stack) >= MAX_UNDO_FRAMES {
		_free_undo_frame(pt.undo_stack[0], alloc)
		ordered_remove(&pt.undo_stack, 0)
	}
	append(&pt.undo_stack, Undo_Frame{
		pieces      = slice.clone(pt.pieces[:], alloc),
		cursors     = slice.clone(cursors, alloc),
		timestamp   = now_sec,
		is_discrete = force_discrete,
	})
	pt.last_edit_t = now_sec
}

pt_undo :: proc(pt: ^Piece_Table, cursors: ^[dynamic]Cursor) -> bool {
	if pt == nil || len(pt.undo_stack) == 0 do return false
	alloc := pt.allocator

	// Push current state onto redo stack
	append(&pt.redo_stack, Undo_Frame{
		pieces      = slice.clone(pt.pieces[:], alloc),
		cursors     = slice.clone(cursors^[:], alloc),
		is_discrete = true,
	})

	frame := pop(&pt.undo_stack)
	defer _free_undo_frame(frame, alloc)
	_restore_frame(pt, cursors, frame)
	pt.last_edit_t = 0
	return true
}

pt_redo :: proc(pt: ^Piece_Table, cursors: ^[dynamic]Cursor) -> bool {
	if pt == nil || len(pt.redo_stack) == 0 do return false
	alloc := pt.allocator

	append(&pt.undo_stack, Undo_Frame{
		pieces      = slice.clone(pt.pieces[:], alloc),
		cursors     = slice.clone(cursors^[:], alloc),
		is_discrete = true,
	})

	frame := pop(&pt.redo_stack)
	defer _free_undo_frame(frame, alloc)
	_restore_frame(pt, cursors, frame)
	pt.last_edit_t = 0
	return true
}

@(private = "file")
_restore_frame :: proc(pt: ^Piece_Table, cursors: ^[dynamic]Cursor, frame: Undo_Frame) {
	clear(&pt.pieces)
	append(&pt.pieces, ..frame.pieces)
	bytes := 0
	nl := 0
	for pc in pt.pieces {
		bytes += pc.length
		nl    += pc.line_count
	}
	pt.total_bytes = bytes
	pt.total_lines = nl + 1
	pt.revision   += 1
	pt.flat_rev    = 0

	if cursors != nil {
		clear(cursors)
		append(cursors, ..frame.cursors)
		if len(cursors^) == 0 {
			append(cursors, Cursor{pos = 0, anchor = 0})
		}
	}
}
