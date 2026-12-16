#+build windows amd64
package hot_gas

// =============================================================================
// WIN64 COPY-AND-PATCH ("JIT MASK") BACKEND (`jit_win64.odin`)
// =============================================================================
// Parses embedded real Odin `-o:speed` COFF stencils (`#load`) once at startup,
// locates every slot-offset hole (`HOLE_OFF_A/B/C`), imm32 hole (`HOLE_U32_MASK`,
// `HOLE_I32_DELTA`), and `.rdata` float/SIMD hole (`HOLE_F32_A/B`, negated variants),
// and stitches arbitrary `[]GAS_Op` stacks into strict W^X (`RW -> RX`) native code.

import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign kernel32 {
	FlushInstructionCache :: proc(hProcess: win32.HANDLE, lpBaseAddress: rawptr, dwSize: uintptr) -> win32.BOOL ---
}

@(private = "file")
_EMBEDDED_STENCILS_OBJ :: #load("stencils/compiled/stencils_windows_amd64.obj")

// Sentinel bit patterns matching `stencils/stencils.odin` 1:1.
@(private = "file") _HOLE_OFF_A       :: u32(0x1122_3340)
@(private = "file") _HOLE_OFF_B       :: u32(0x1122_4450)
@(private = "file") _HOLE_OFF_C       :: u32(0x1122_5560)
@(private = "file") _HOLE_F32_A       :: u32(0x3F12_3456)
@(private = "file") _HOLE_F32_A_NEG   :: u32(0xBF12_3456) // LLVM negates constant in `sub_scaled` to emit `mulss + addss`
@(private = "file") _HOLE_F32_B       :: u32(0x4023_4567)
@(private = "file") _HOLE_F32_B_NEG   :: u32(0xC023_4567)
@(private = "file") _HOLE_U32_MASK    :: u32(0x2468_ACE0)
@(private = "file") _HOLE_I32_DELTA   :: u32(0x1357_2460)

@(private = "file") _IMAGE_FILE_MACHINE_AMD64 :: u16(0x8664)
@(private = "file") _IMAGE_REL_AMD64_REL32    :: u16(0x0004)
@(private = "file") _IMAGE_SCN_LNK_NRELOC_OVFL :: u32(0x01000000)

@(private = "file")
_COFF_File_Header :: struct #packed {
	machine:                 u16,
	number_of_sections:      u16,
	time_date_stamp:         u32,
	pointer_to_symbol_table: u32,
	number_of_symbols:       u32,
	size_of_optional_header: u16,
	characteristics:         u16,
}

@(private = "file")
_COFF_Section_Header :: struct #packed {
	name:                   [8]u8,
	virtual_size:           u32,
	virtual_address:        u32,
	size_of_raw_data:       u32,
	pointer_to_raw_data:    u32,
	pointer_to_relocations: u32,
	pointer_to_linenumbers: u32,
	number_of_relocations:  u16,
	number_of_linenumbers:  u16,
	characteristics:        u32,
}

@(private = "file")
_COFF_Relocation :: struct #packed {
	virtual_address:    u32,
	symbol_table_index: u32,
	type:               u16,
}

@(private = "file")
_COFF_Symbol :: struct #packed {
	name:                  [8]u8,
	value:                 u32,
	section_number:        i16,
	type:                  u16,
	storage_class:         u8,
	number_of_aux_symbols: u8,
}

@(private = "file")
_Hole_Kind :: enum u8 {
	None = 0,
	Off_A,
	Off_B,
	Off_C,
	F32_A,
	F32_A_Neg,
	F32_B,
	F32_B_Neg,
	U32_Mask,
	I32_Delta,
}

@(private = "file")
_Code_Hole :: struct {
	offset: u16,
	kind:   _Hole_Kind,
}

@(private = "file")
_Const_Blob :: struct {
	code_reloc_off: u16,
	addend:         i32,
	data:           [16]u8,
	size:           u8,            // 4 or 16 bytes
	lane_holes:     [4]_Hole_Kind, // one per 4-byte lane
}

@(private = "file")
_Stencil_Template :: struct {
	code:        []u8, // points directly into read-only `_EMBEDDED_STENCILS_OBJ` (zero heap alloc!)
	code_holes:  [8]_Code_Hole,
	code_hole_n: int,
	blobs:       [4]_Const_Blob,
	blob_n:      int,
}

@(private = "file")
_STENCIL_SYMBOLS := [GAS_OP_KIND_COUNT]string{
	"gas_stencil_add_const",
	"gas_stencil_mul_const",
	"gas_stencil_add_scaled",
	"gas_stencil_sub_scaled",
	"gas_stencil_add_dual",
	"gas_stencil_clamp",
	"gas_stencil_crit_mul_if_roll",
	"gas_stencil_chance_flag_count",
	"gas_stencil_branch_add_flag",
	"gas_stencil_branch_mul_flag",
	"gas_stencil_set_flag_if_gt",
	"gas_stencil_deadzone_scale",
}

@(private = "file") _jit_mu: sync.Mutex
@(private = "file") _jit_initialized: bool
@(private = "file") _jit_ok: bool
@(private = "file") _templates: [GAS_OP_KIND_COUNT]_Stencil_Template
@(private = "file") _total_stencil_bytes: int

@(private = "file")
_match_hole_u32 :: proc(bits: u32) -> _Hole_Kind {
	switch bits {
	case _HOLE_OFF_A:     return .Off_A
	case _HOLE_OFF_B:     return .Off_B
	case _HOLE_OFF_C:     return .Off_C
	case _HOLE_F32_A:     return .F32_A
	case _HOLE_F32_A_NEG: return .F32_A_Neg
	case _HOLE_F32_B:     return .F32_B
	case _HOLE_F32_B_NEG: return .F32_B_Neg
	case _HOLE_U32_MASK:  return .U32_Mask
	case _HOLE_I32_DELTA: return .I32_Delta
	}
	return .None
}

@(private = "file")
_hole_value_u32 :: #force_inline proc "contextless" (kind: _Hole_Kind, op: GAS_Op) -> u32 {
	switch kind {
	case .Off_A:     return u32(_clamp_slot(op.dst)) * 4
	case .Off_B:     return u32(_clamp_slot(op.src)) * 4
	case .Off_C:     return u32(_clamp_slot(op.aux)) * 4
	case .F32_A:     return transmute(u32)op.val_a
	case .F32_A_Neg: return transmute(u32)(-op.val_a)
	case .F32_B:     return transmute(u32)op.val_b
	case .F32_B_Neg: return transmute(u32)(-op.val_b)
	case .U32_Mask:  return op.mask
	case .I32_Delta: return u32(op.delta)
	case .None:      return 0
	}
	return 0
}

@(private = "file")
_strtab_name :: proc(raw: []u8, strtab_off, off: u32) -> string {
	pos := int(strtab_off) + int(off)
	if pos < 0 || pos >= len(raw) do return ""
	end := pos
	for end < len(raw) && raw[end] != 0 do end += 1
	return string(raw[pos:end])
}

@(private = "file")
_short_name :: proc(buf: []u8) -> string {
	end := 0
	for end < len(buf) && buf[end] != 0 do end += 1
	return string(buf[:end])
}

@(private = "file")
_parse_embedded_stencils :: proc() -> bool {
	raw := _EMBEDDED_STENCILS_OBJ
	if len(raw) < size_of(_COFF_File_Header) do return false
	hdr := (^_COFF_File_Header)(raw_data(raw))
	if hdr.machine != _IMAGE_FILE_MACHINE_AMD64 do return false

	symtab_off := hdr.pointer_to_symbol_table
	num_syms := hdr.number_of_symbols
	strtab_off := symtab_off + num_syms * u32(size_of(_COFF_Symbol))
	sec_off := size_of(_COFF_File_Header) + int(hdr.size_of_optional_header)
	num_secs := int(hdr.number_of_sections)
	if sec_off + num_secs * size_of(_COFF_Section_Header) > len(raw) do return false

	Parsed_Sec :: struct {
		raw_data: []u8,
		relocs:   []_COFF_Relocation,
	}
	sections := make([]Parsed_Sec, num_secs, context.temp_allocator)
	for i in 0 ..< num_secs {
		sh := (^_COFF_Section_Header)(raw_data(raw[sec_off + i * size_of(_COFF_Section_Header):]))
		sbytes: []u8 = nil
		if sh.pointer_to_raw_data > 0 && sh.size_of_raw_data > 0 {
			rs := int(sh.pointer_to_raw_data)
			re := rs + int(sh.size_of_raw_data)
			if re <= len(raw) do sbytes = raw[rs:re]
		}
		rels: []_COFF_Relocation = nil
		if sh.pointer_to_relocations > 0 && (sh.number_of_relocations > 0 || (sh.characteristics & _IMAGE_SCN_LNK_NRELOC_OVFL) != 0) {
			ro := int(sh.pointer_to_relocations)
			rc := int(sh.number_of_relocations)
			if (sh.characteristics & _IMAGE_SCN_LNK_NRELOC_OVFL) != 0 && sh.number_of_relocations == 0xFFFF {
				first := (^_COFF_Relocation)(raw_data(raw[ro:]))
				rc = int(first.virtual_address) - 1
				ro += size_of(_COFF_Relocation)
			}
			if ro + rc * size_of(_COFF_Relocation) <= len(raw) {
				rels = slice.from_ptr((^_COFF_Relocation)(raw_data(raw[ro:])), rc)
			}
		}
		sections[i] = Parsed_Sec{raw_data = sbytes, relocs = rels}
	}

	Parsed_Sym :: struct {
		name:           string,
		value:          u32,
		section_number: i16,
	}
	symbols := make([]Parsed_Sym, int(num_syms), context.temp_allocator)
	for idx := u32(0); idx < num_syms; {
		so := int(symtab_off) + int(idx) * size_of(_COFF_Symbol)
		if so + size_of(_COFF_Symbol) > len(raw) do break
		sym := (^_COFF_Symbol)(raw_data(raw[so:]))
		sname := ""
		if (^u32)(&sym.name[0])^ == 0 {
			sname = _strtab_name(raw, strtab_off, (^u32)(&sym.name[4])^)
		} else {
			sname = _short_name(sym.name[:])
		}
		symbols[idx] = Parsed_Sym{name = sname, value = sym.value, section_number = sym.section_number}
		idx += 1 + u32(sym.number_of_aux_symbols)
	}

	Sym_Off :: struct { value: u32 }
	sec_syms := make([][dynamic]Sym_Off, num_secs, context.temp_allocator)
	for si in 0 ..< num_secs {
		sec_syms[si] = make([dynamic]Sym_Off, 0, 8, context.temp_allocator)
	}
	for s in symbols {
		if s.name == "" || s.section_number <= 0 do continue
		si := int(s.section_number) - 1
		if si >= 0 && si < num_secs {
			append(&sec_syms[si], Sym_Off{value = s.value})
		}
	}
	for si in 0 ..< num_secs {
		slice.sort_by(sec_syms[si][:], proc(a, b: Sym_Off) -> bool { return a.value < b.value })
	}

	total_bytes := 0
	for kind_idx in 0 ..< GAS_OP_KIND_COUNT {
		want := _STENCIL_SYMBOLS[kind_idx]
		found := false
		for sym in symbols {
			if sym.name != want || sym.section_number <= 0 do continue
			si := int(sym.section_number) - 1
			sec := sections[si]
			start := int(sym.value)
			end := len(sec.raw_data)
			for sp in sec_syms[si] {
				if int(sp.value) > start {
					end = int(sp.value)
					break
				}
			}
			ret_pos := end - 1
			for ret_pos > start && sec.raw_data[ret_pos] != 0xC3 {
				ret_pos -= 1
			}
			if ret_pos <= start || sec.raw_data[ret_pos] != 0xC3 do return false
			body := sec.raw_data[start:ret_pos]

			tpl := _Stencil_Template{code = body}

			// 1. Record all RIP-relative .rdata constant blobs referenced by this stencil.
			reloc_ranges: [8][2]int
			reloc_n := 0
			for rel in sec.relocs {
				rva := int(rel.virtual_address)
				if rva < start || rva + 4 > ret_pos do continue
				if rel.type != _IMAGE_REL_AMD64_REL32 do return false
				if int(rel.symbol_table_index) >= len(symbols) do return false
				tsym := symbols[rel.symbol_table_index]
				if tsym.section_number <= 0 do return false
				tsec := sections[int(tsym.section_number) - 1]
				toff := int(tsym.value)
				blob_sz := 16 if (len(tsec.raw_data) - toff >= 16 && strings.has_prefix(tsym.name, "__xmm")) else 4
				if toff + blob_sz > len(tsec.raw_data) {
					blob_sz = min(len(tsec.raw_data) - toff, 16)
				}
				if tpl.blob_n >= len(tpl.blobs) do return false
				blob := _Const_Blob{
					code_reloc_off = u16(rva - start),
					addend         = (^i32)(&sec.raw_data[rva])^,
					size           = u8(blob_sz),
				}
				mem.copy(&blob.data[0], &tsec.raw_data[toff], blob_sz)
				for lane := 0; lane * 4 + 4 <= blob_sz && lane < 4; lane += 1 {
					bits := (^u32)(&blob.data[lane * 4])^
					blob.lane_holes[lane] = _match_hole_u32(bits)
				}
				tpl.blobs[tpl.blob_n] = blob
				tpl.blob_n += 1
				if reloc_n < len(reloc_ranges) {
					reloc_ranges[reloc_n] = {rva - start, rva - start + 4}
					reloc_n += 1
				}
			}

			// 2. Locate inline disp32/imm32 sentinel holes directly inside `body` (skipping REL32 slots).
			for off := 0; off + 4 <= len(body); off += 1 {
				in_reloc := false
				for ri in 0 ..< reloc_n {
					if off < reloc_ranges[ri][1] && off + 4 > reloc_ranges[ri][0] {
						in_reloc = true
						break
					}
				}
				if in_reloc do continue
				hk := _match_hole_u32((^u32)(&body[off])^)
				if hk != .None {
					if tpl.code_hole_n >= len(tpl.code_holes) do return false
					tpl.code_holes[tpl.code_hole_n] = _Code_Hole{offset = u16(off), kind = hk}
					tpl.code_hole_n += 1
					off += 3 // advance past the 4-byte sentinel
				}
			}

			_templates[kind_idx] = tpl
			total_bytes += len(body)
			found = true
			break
		}
		if !found do return false
	}
	_total_stencil_bytes = total_bytes
	return true
}

@(private = "package")
_jit_platform_init :: proc() -> bool {
	sync.mutex_lock(&_jit_mu)
	defer sync.mutex_unlock(&_jit_mu)
	if _jit_initialized do return _jit_ok
	_jit_ok = _parse_embedded_stencils()
	_jit_initialized = true
	return _jit_ok
}

@(private = "package")
_jit_platform_ensure_init :: proc() -> bool {
	if _jit_initialized do return _jit_ok
	return _jit_platform_init()
}

@(private = "package")
_jit_platform_shutdown :: proc() {
	sync.mutex_lock(&_jit_mu)
	defer sync.mutex_unlock(&_jit_mu)
	_jit_initialized = false
	_jit_ok = false
	_total_stencil_bytes = 0
	mem.zero(&_templates[0], size_of(_templates))
}

@(private = "package")
_jit_platform_info :: proc() -> (supported: bool, count: int, bytes: int) {
	ok := _jit_platform_ensure_init()
	return ok, GAS_OP_KIND_COUNT if ok else 0, _total_stencil_bytes
}

@(private = "file")
_measure_fused_size :: proc(ops: []GAS_Op) -> (code_size: uintptr, pool_rel_off: uintptr, total_size: uintptr, ok: bool) {
	c_sz := uintptr(0)
	p_sz := uintptr(0)
	for op in ops {
		ki := int(op.kind)
		if ki < 0 || ki >= GAS_OP_KIND_COUNT do return 0, 0, 0, false
		tpl := &_templates[ki]
		c_sz += uintptr(len(tpl.code))
		for bi in 0 ..< tpl.blob_n {
			b := &tpl.blobs[bi]
			if b.size == 16 {
				p_sz = (p_sz + 15) & ~uintptr(15)
				p_sz += 16
			} else {
				p_sz = (p_sz + 3) & ~uintptr(3)
				p_sz += 4
			}
		}
	}
	c_sz += 1 // single trailing 0xC3 (retq)
	pool_off := (c_sz + 15) & ~uintptr(15)
	return c_sz, pool_off, pool_off + p_sz, true
}

@(private = "file")
_emit_fused_into :: proc(base_u8: [^]u8, start_off, pool_rel_off: uintptr, ops: []GAS_Op) {
	code_cursor := start_off
	pool_cursor := start_off + pool_rel_off

	for op in ops {
		tpl := &_templates[int(op.kind)]
		stencil_dst := code_cursor
		mem.copy(&base_u8[stencil_dst], raw_data(tpl.code), len(tpl.code))
		code_cursor += uintptr(len(tpl.code))

		// Stamp inline disp32 / imm32 holes (slot offsets, bitmasks, deltas).
		for hi in 0 ..< tpl.code_hole_n {
			h := tpl.code_holes[hi]
			(^u32)(&base_u8[stencil_dst + uintptr(h.offset)])^ = _hole_value_u32(h.kind, op)
		}

		// Copy & stamp .rdata constant blobs into the adjacent constant pool + patch REL32.
		for bi in 0 ..< tpl.blob_n {
			b := &tpl.blobs[bi]
			if b.size == 16 {
				pool_cursor = (pool_cursor + 15) & ~uintptr(15)
			} else {
				pool_cursor = (pool_cursor + 3) & ~uintptr(3)
			}
			const_dst := pool_cursor
			mem.copy(&base_u8[const_dst], &b.data[0], int(b.size))
			for lane := 0; lane * 4 + 4 <= int(b.size) && lane < 4; lane += 1 {
				hk := b.lane_holes[lane]
				if hk != .None {
					(^u32)(&base_u8[const_dst + uintptr(lane * 4)])^ = _hole_value_u32(hk, op)
				}
			}
			pool_cursor += uintptr(b.size)

			patch_off := stencil_dst + uintptr(b.code_reloc_off)
			disp := i64(const_dst) - i64(patch_off + 4) + i64(b.addend)
			(^i32)(&base_u8[patch_off])^ = i32(disp)
		}
	}
	base_u8[code_cursor] = 0xC3 // single retq for the entire fused modifier stack
}

@(private = "package")
_jit_compile_standalone :: proc(ops: []GAS_Op) -> (fn: GAS_Fused_Fn, slab: rawptr, slab_size: uintptr, code_bytes: uintptr, ok: bool) {
	if !_jit_ok do return nil, nil, 0, 0, false
	code_sz, pool_off, total_sz, mok := _measure_fused_size(ops)
	if !mok do return nil, nil, 0, 0, false

	alloc_sz := (total_sz + 4095) & ~uintptr(4095)
	ptr := win32.VirtualAlloc(nil, uint(alloc_sz), win32.MEM_COMMIT | win32.MEM_RESERVE, win32.PAGE_READWRITE)
	if ptr == nil do return nil, nil, 0, 0, false

	_emit_fused_into(([^]u8)(ptr), 0, pool_off, ops)

	old_prot: win32.DWORD
	if !win32.VirtualProtect(ptr, uint(alloc_sz), win32.PAGE_EXECUTE_READ, &old_prot) {
		_ = win32.VirtualFree(ptr, 0, win32.MEM_RELEASE)
		return nil, nil, 0, 0, false
	}
	_ = FlushInstructionCache(win32.GetCurrentProcess(), ptr, alloc_sz)
	return transmute(GAS_Fused_Fn)ptr, ptr, alloc_sz, code_sz, true
}

@(private = "package")
_jit_batch_begin :: proc(cap_bytes: uintptr) -> (arena: GAS_Batch_Arena, ok: bool) {
	if !_jit_ok || cap_bytes == 0 do return {}, false
	ptr := win32.VirtualAlloc(nil, uint(cap_bytes), win32.MEM_COMMIT | win32.MEM_RESERVE, win32.PAGE_READWRITE)
	if ptr == nil do return {}, false
	return GAS_Batch_Arena{base = ptr, capacity = cap_bytes, used = 0, sealed = false}, true
}

@(private = "package")
_jit_batch_fuse :: proc(arena: ^GAS_Batch_Arena, ops: []GAS_Op) -> (fn: GAS_Fused_Fn, bytes_used: uintptr, ok: bool) {
	if !_jit_ok do return nil, 0, false
	_, pool_off, total_sz, mok := _measure_fused_size(ops)
	if !mok do return nil, 0, false

	start_off := (arena.used + 15) & ~uintptr(15)
	if start_off + total_sz > arena.capacity do return nil, 0, false

	base_u8 := ([^]u8)(arena.base)
	_emit_fused_into(base_u8, start_off, pool_off, ops)
	arena.used = start_off + total_sz
	return transmute(GAS_Fused_Fn)&base_u8[start_off], total_sz, true
}

@(private = "package")
_jit_batch_seal :: proc(arena: ^GAS_Batch_Arena) -> bool {
	if arena == nil || arena.base == nil || arena.capacity == 0 do return false
	old_prot: win32.DWORD
	if !win32.VirtualProtect(arena.base, uint(arena.capacity), win32.PAGE_EXECUTE_READ, &old_prot) {
		return false
	}
	_ = FlushInstructionCache(win32.GetCurrentProcess(), arena.base, arena.capacity)
	return true
}

@(private = "package")
_jit_free_slab :: proc(slab: rawptr) {
	if slab != nil {
		_ = win32.VirtualFree(slab, 0, win32.MEM_RELEASE)
	}
}
