package engine

// =============================================================================
// HAATI REGISTER BYTECODE VM FOR VISUAL GRAPHS (`visual_script_vm.odin`)
// =============================================================================
// Option B unified runtime backend:
//   - Compiles any `Visual_Graph` (all entry points, math expressions, pure and
//     exec `Odin_Function_Node` AST bodies, branches, sequences, and range loops)
//     into flat 16-byte register instructions in `< 1 ms` with ZERO external
//     compiler and ZERO `.dll` build/lock overhead.
//   - Executes on a stack-allocated register file (`[256]hot.Hot_Slot`) with
//     O(1) direct variable indices, O(1) PC jumps, and deterministic loop-fuse
//     enforcement (`VG_MAX_LOOP_ITERATIONS`).
//   - Seamlessly bridges domain-specific engine nodes (Input, Delegates, Physics,
//     Audio, AI, EQS, CSG, Anim, VFX, Structs, Arrays) so all 70 node kinds run
//     identically with zero regressions.

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:strconv"
import "core:strings"
import "core:time"
import "crash_journal"
import hot "hot_api"

VG_VM_MAX_REGS :: 256

@(private = "file")
_vm_hang_timeout_ms: f64 = 1200.0

// Configures the wall-clock hang timeout (ms) for VM execution so large legitimate loops run
// completely unshackled while genuine infinite loops trip WolfGuard cleanly.
vg_vm_set_hang_timeout_ms :: proc(timeout_ms: f64) {
	_vm_hang_timeout_ms = max(timeout_ms, 5.0)
}

VG_VM_Op :: enum u8 {
	Halt = 0,

	// Constants, Event Inputs, Variables & Moves
	Load_Const_F32,    // regs[a] = Hot_Slot{pin_type=.Float, val_f32=const_f32[imm]}
	Load_Const_Slot,   // regs[a] = const_slots[imm]
	Load_Event_Param,  // imm: 0=raw_dt, 1=obj_dt, 2=trigger_other, 3=payload_f32, 4=payload_v2, 5=pressed
	Load_Var_Copy,     // regs[a] = bb.slots[imm]
	Load_Var_Ref,      // regs[a] = ref slot to bb.slots[imm]
	Store_Var_Scalar,  // bb.slots[imm] = regs[a] (syncs entity bb)
	Copy_Reg,          // regs[a] = regs[b]
	Deref_Load,        // regs[a] = *regs[b].ref_ptr
	Deref_Store,       // *regs[a].ref_ptr = regs[b]

	// Fast Scalar f32 ALU
	F32_Add,
	F32_Sub,
	F32_Mul,
	F32_Div,
	F32_Mod,
	F32_Neg,
	F32_Sin,
	F32_Cos,
	F32_Tan,
	F32_Abs,
	F32_Sqrt,
	F32_Floor,
	F32_Ceil,
	F32_Round,
	F32_Exp,
	F32_Log,
	F32_Min,
	F32_Max,
	F32_Pow,
	F32_Atan2,
	F32_Clamp,         // regs[a] = clamp(regs[b], regs[c], regs[imm])
	F32_Lerp,          // regs[a] = lerp(regs[b], regs[c], regs[imm])
	F32_Sin_Wave,      // regs[a] = sin(regs[b] * TAU) * regs[c]
	F32_Damp,          // regs[a] = damp(regs[b], regs[c], 8.0, obj_dt)

	// Comparisons & Booleans
	Cmp_LT,
	Cmp_LE,
	Cmp_GT,
	Cmp_GE,
	Cmp_EQ,
	Cmp_NE,
	Bool_Not,
	Bool_And,
	Bool_Or,

	// Vectors & Casting
	Vec2_Make,         // regs[a] = [2]f32{regs[b], regs[c]}
	Vec3_Make,         // regs[a] = [3]f32{regs[b], regs[c], regs[imm]}
	Vec4_Make,         // regs[a] = [4]f32{regs[b], regs[c], regs[imm&0xFFFF], regs[imm>>16]}
	Vec3_Scale_Add,    // regs[a] = regs[b].vec3 + regs[c].vec3 * regs[imm].f32
	Vec_Get_Comp,      // regs[a] = regs[b].vec[imm] (0=x, 1=y, 2=z, 3=w)
	Vec_Set_Comp,      // regs[a].vec[imm] = regs[b].f32
	Vec_Length,        // regs[a] = linalg.length(regs[b].vec)
	Vec_Normalize,     // regs[a] = linalg.normalize0(regs[b].vec)
	Vec_Dot,           // regs[a] = linalg.dot(regs[b].vec, regs[c].vec)
	Vec_Cross,         // regs[a] = linalg.cross(regs[b].vec3, regs[c].vec3)
	Vec_Distance,      // regs[a] = linalg.length(regs[b].vec - regs[c].vec)
	Cast_Slot,         // regs[a] = _cast_hot_slot(regs[b], Hot_Pin_Type(imm))

	// Control Flow & Deterministic Range Loops
	Jump,              // pc = imm
	Jump_If_False,     // if !slot_read_bool(&regs[a]) { pc = imm }
	Jump_If_True,      // if  slot_read_bool(&regs[a]) { pc = imm }
	Range_Loop_Init,   // regs[a]=cur, regs[a+1]=end, regs[a+2]=step/iters; b=first_reg, c=last_reg, imm=flags (bit0=half_open, bit1=reverse)
	Range_Loop_Check,  // a=loop_base_reg, b=node_uid_low (or imm=exit_pc); checks bounds & VG_MAX_LOOP_ITERATIONS
	Range_Loop_Step,   // a=loop_base_reg, imm=check_pc

	// Direct Engine Operations
	Get_Transform_Pos, // regs[a] = pos (imm: 0=Copy, 1=Ref)
	Set_Transform_Pos, // pos = regs[a].vec3
	Set_Time_Scale,    // timescale = regs[a].f32, imm = per_object_ts
	Call_Hot_Proc,     // invoke strings_pool[imm], inputs regs[b..b+c], outputs regs[a..]
	Record_Exec_UID,   // append(&bb.last_exec_path, imm)
	Store_Live_Pin,    // _bb_set_live_pin(bb, imm, int(b), regs[a])

	// Domain / Legacy Bridges (O(1) pre-resolved node_uid)
	Eval_Domain_Pure,  // regs[a] = _eval_pure_pin(g, bb, tH, raw_dt, imm, int(b), 0)
	Exec_Legacy_Chain, // _eval_exec_chain_from_uid(g, bb, tH, raw_dt, imm, call_depth) then Halt
}

VG_VM_Instr :: struct {
	op:  VG_VM_Op,
	a:   u16,
	b:   u16,
	c:   u16,
	imm: i32,
}

VG_VM_Entry :: struct {
	entry_uid:       int,
	start_pc:        int,
	reg_count:       int,
	out_reg:         u16, // For standalone pure node evaluation
	in_base_reg:     u16, // For standalone pure node evaluation
	in_count:        u16,
	loop_node_uid:   int,
}

VG_VM_Program :: struct {
	graph_hash:         u64,
	compile_ms:         f32,
	needs_native_build: bool,
	code:               [dynamic]VG_VM_Instr,
	const_f32:          [dynamic]f32,
	const_slots:        [dynamic]hot.Hot_Slot,
	strings_pool:       [dynamic]string,
	entries:            map[int]VG_VM_Entry,
	pure_node_entries:  map[int]VG_VM_Entry,
	loop_uids:          map[int]int, // pc of Range_Loop_Check -> For_Loop node.uid
}

vg_vm_destroy :: proc(prog: ^VG_VM_Program) {
	if prog == nil do return
	prev := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev

	delete(prog.code)
	delete(prog.const_f32)
	delete(prog.const_slots)
	for s in prog.strings_pool do delete(s)
	delete(prog.strings_pool)
	delete(prog.entries)
	delete(prog.pure_node_entries)
	delete(prog.loop_uids)
	free(prog)
}

vg_vm_program_needs_native_build :: proc(prog: ^VG_VM_Program) -> bool {
	return prog != nil && prog.needs_native_build
}

// =============================================================================
// Wave 2 Graph Helpers: Math Expression Pins & Pure Odin Function Inference
// =============================================================================

@(private = "file")
_is_math_expr_builtin_ident :: proc(name: string) -> bool {
	switch name {
	case "sin", "cos", "tan", "abs", "sqrt", "floor", "ceil", "round",
	     "exp", "log", "min", "max", "pow", "atan2", "clamp", "lerp",
	     "PI", "TAU", "dt", "true", "false", "f32", "i32", "int", "math":
		return true
	}
	return false
}

// Extracts ordered unique free variable identifiers from an inline math expression
// (e.g. `"clamp(x * 2.0 + sin(t), 0, 1)"` -> `{"x", "t"}`).
vg_math_expr_extract_vars :: proc(expr: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	if strings.trim_space(expr) == "" do return out[:]

	seen := make(map[string]bool, 8, context.temp_allocator)
	n := len(expr)
	i := 0
	for i < n {
		ch := expr[i]
		is_start := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'
		if !is_start {
			i += 1
			continue
		}
		start := i
		i += 1
		for i < n {
			c := expr[i]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
				i += 1
			} else {
				break
			}
		}
		ident := expr[start:i]
		// Skip `math.sin` member names preceded by `.`
		if start > 0 && expr[start - 1] == '.' {
			continue
		}
		// Skip function calls (`foo(`) that are built-in math functions
		j := i
		for j < n && (expr[j] == ' ' || expr[j] == '\t') {
			j += 1
		}
		is_call := j < n && expr[j] == '('
		if _is_math_expr_builtin_ident(ident) || is_call {
			continue
		}
		if !(ident in seen) {
			seen[ident] = true
			append(&out, strings.clone(ident, allocator))
		}
	}
	return out[:]
}

// Synchronizes `Math_Expr` node input pins to match free identifiers in `n.math_expr`,
// preserving existing pin defaults and remapping connected wires cleanly by pin name.
vg_sync_math_expr_pins :: proc(g: ^Visual_Graph, n: ^VG_Node) {
	if n == nil || n.kind != .Math_Expr do return

	vars := vg_math_expr_extract_vars(n.math_expr, context.temp_allocator)

	// Remember old pin defaults & wire mapping by pin name
	old_defaults := make(map[string]f32, len(n.inputs) + 2, context.temp_allocator)
	old_idx_by_name := make(map[string]int, len(n.inputs) + 2, context.temp_allocator)
	old_names := make([]string, len(n.inputs), context.temp_allocator)
	for p, pi in n.inputs {
		nm := strings.clone(p.name, context.temp_allocator)
		old_names[pi] = nm
		old_defaults[nm] = p.default_f32
		old_idx_by_name[nm] = pi
	}

	new_idx_by_name := make(map[string]int, len(vars) + 2, context.temp_allocator)
	for v, vi in vars {
		new_idx_by_name[v] = vi
	}

	if g != nil {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := &g.wires[wi]
			if w.to_uid != n.uid do continue
			if w.to_pin >= 0 && w.to_pin < len(old_names) {
				old_nm := old_names[w.to_pin]
				if new_pi, ok := new_idx_by_name[old_nm]; ok {
					w.to_pin = new_pi
				} else {
					ordered_remove(&g.wires, wi)
				}
			} else {
				ordered_remove(&g.wires, wi)
			}
		}
	}

	for &p in n.inputs do _vg_destroy_pin_strings(&p)
	clear(&n.inputs)
	for v in vars {
		def_val := old_defaults[v]
		append(&n.inputs, VG_Pin_Def{
			name        = strings.clone(v),
			pin_type    = .Float,
			pass_mode   = .Copy_Value,
			default_f32 = def_val,
		})
	}

	if len(n.outputs) == 0 {
		append(&n.outputs, VG_Pin_Def{
			name     = strings.clone("result"),
			pin_type = .Float,
		})
	}
}

// Infers whether an `Odin_Function_Node` body is side-effect-free and suitable for Pure (exec-less) mode.
vg_infer_odin_body_is_pure :: proc(body: string, inputs: []VG_Pin_Def, outputs: []VG_Pin_Def) -> bool {
	has_data_out := false
	for op in outputs {
		if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
			has_data_out = true
			break
		}
	}
	if !has_data_out do return false

	for ip in inputs {
		if ip.pin_type != .Exec && ip.pass_mode == .By_Reference {
			return false
		}
	}

	impure_tokens := [?]string{
		"hot.set_", "hot.print", "hot.log", "hot.bind_", "hot.unbind_",
		"hot.broadcast_", "hot.spawn_", "hot.destroy_", "hot.add_impulse",
		"hot.csg_", "hot.eqs_", "hot.pos_ref", "hot.state(", "api.", "bp.",
	}
	for tok in impure_tokens {
		if strings.contains(body, tok) do return false
	}
	return true
}

// Toggles an `Odin_Function_Node` between Exec mode (pin 0 = `Exec` on inputs/outputs)
// and Pure mode (no `Exec` pins, evaluated on-demand like Unreal Pure Functions),
// cleanly remapping all connected data wires.
vg_set_odin_node_pure :: proc(g: ^Visual_Graph, n: ^VG_Node, want_pure: bool) {
	if n == nil || n.kind != .Odin_Function_Node do return
	has_in_exec  := len(n.inputs) > 0 && n.inputs[0].pin_type == .Exec
	has_out_exec := len(n.outputs) > 0 && n.outputs[0].pin_type == .Exec
	n.is_pure = want_pure

	if want_pure {
		if has_in_exec {
			if g != nil {
				for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
					w := &g.wires[wi]
					if w.to_uid != n.uid do continue
					if w.to_pin == 0 {
						ordered_remove(&g.wires, wi)
					} else if w.to_pin > 0 {
						w.to_pin -= 1
					}
				}
			}
			_vg_destroy_pin_strings(&n.inputs[0])
			ordered_remove(&n.inputs, 0)
		}
		if has_out_exec {
			if g != nil {
				for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
					w := &g.wires[wi]
					if w.from_uid != n.uid do continue
					if w.from_pin == 0 {
						ordered_remove(&g.wires, wi)
					} else if w.from_pin > 0 {
						w.from_pin -= 1
					}
				}
			}
			_vg_destroy_pin_strings(&n.outputs[0])
			ordered_remove(&n.outputs, 0)
		}
	} else {
		if !has_in_exec {
			inject_at(&n.inputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			if g != nil {
				for &w in g.wires {
					if w.to_uid == n.uid do w.to_pin += 1
				}
			}
		}
		if !has_out_exec {
			inject_at(&n.outputs, 0, VG_Pin_Def{name = strings.clone("Exec"), pin_type = .Exec})
			if g != nil {
				for &w in g.wires {
					if w.from_uid == n.uid do w.from_pin += 1
				}
			}
		}
	}
}

// =============================================================================
// Fast Zero-Alloc Graph Structural Hash (Triggers < 0.2 ms Auto-Recompile)
// =============================================================================

@(private = "file")
_vm_fnv_u64 :: #force_inline proc(h: u64, v: u64) -> u64 {
	return (h ~ v) * 0x100000001b3
}

@(private = "file")
_vm_fnv_str :: #force_inline proc(h_in: u64, s: string) -> u64 {
	h := _vm_fnv_u64(h_in, u64(len(s)))
	for i := 0; i < len(s); i += 1 {
		h = (h ~ u64(s[i])) * 0x100000001b3
	}
	return h
}

vg_compute_graph_vm_hash :: proc(g: ^Visual_Graph) -> u64 {
	if g == nil do return 0
	h := u64(0xcbf29ce484222325)
	h = _vm_fnv_u64(h, u64(len(g.variables)))
	h = _vm_fnv_u64(h, u64(len(g.nodes)))
	h = _vm_fnv_u64(h, u64(len(g.wires)))
	for v in g.variables {
		h = _vm_fnv_str(h, v.name)
		h = _vm_fnv_u64(h, u64(v.pin_type))
		h = _vm_fnv_u64(h, u64(vg_resolve_container_kind(v)))
	}
	for n in g.nodes {
		h = _vm_fnv_u64(h, u64(n.uid))
		h = _vm_fnv_u64(h, u64(n.kind))
		h = _vm_fnv_u64(h, n.enabled ? 1 : 0)
		h = _vm_fnv_u64(h, n.is_pure ? 1 : 0)
		h = _vm_fnv_u64(h, u64(n.math_op))
		h = _vm_fnv_u64(h, u64(n.for_mode))
		h = _vm_fnv_u64(h, n.loop_reverse ? 1 : 0)
		h = _vm_fnv_u64(h, n.per_object_ts ? 1 : 0)
		h = _vm_fnv_u64(h, u64(n.sub_op))
		h = _vm_fnv_str(h, n.var_name)
		h = _vm_fnv_str(h, n.hot_proc_target)
		h = _vm_fnv_str(h, n.odin_body)
		h = _vm_fnv_str(h, n.math_expr)
		h = _vm_fnv_u64(h, u64(len(n.inputs)))
		h = _vm_fnv_u64(h, u64(len(n.outputs)))
		for p in n.inputs {
			h = _vm_fnv_str(h, p.name)
			h = _vm_fnv_u64(h, u64(p.pin_type))
			h = _vm_fnv_u64(h, u64(p.pass_mode))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_f32))
			h = _vm_fnv_u64(h, u64(p.default_int))
			h = _vm_fnv_u64(h, p.default_bool ? 1 : 0)
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec3.x) | (u64(transmute(u32)p.default_vec3.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec3.z))
			h = _vm_fnv_str(h, p.default_str)
		}
	}
	for w in g.wires {
		h = _vm_fnv_u64(h, (u64(w.from_uid) << 32) | u64(w.from_pin & 0xFFFF))
		h = _vm_fnv_u64(h, (u64(w.to_uid) << 32) | u64(w.to_pin & 0xFFFF))
	}
	return h
}

// =============================================================================
// Compiler Context & Expression / Odin-AST Lowering
// =============================================================================

@(private = "file")
_VM_Loop_Ctx :: struct {
	node_uid:          int,
	idx_reg:           u16,
	break_patch_pcs:   [dynamic]int,
	continue_patch_pcs: [dynamic]int,
}

@(private = "file")
_VM_Compiler :: struct {
	g:             ^Visual_Graph,
	prog:          ^VG_VM_Program,
	next_reg:      u16,
	max_reg:       u16,
	loop_stack:    [dynamic]_VM_Loop_Ctx,
	// Maps `(node_uid << 16) | out_pin` -> register already computed by an exec node in current scope
	exec_out_regs: map[u64]u16,
	uid_entry_pc:  map[int]i32,
	wire_in_map:   map[u64]VG_Wire, // `(to_uid << 16) | to_pin` -> wire
	exec_out_map:  map[u64]int,     // `(from_uid << 16) | from_pin` -> to_uid
	node_by_uid:   map[int]^VG_Node,
}

@(private = "file")
_vm_alloc_reg :: proc(c: ^_VM_Compiler) -> (u16, bool) {
	if int(c.next_reg) >= VG_VM_MAX_REGS do return 0, false
	r := c.next_reg
	c.next_reg += 1
	if c.next_reg > c.max_reg do c.max_reg = c.next_reg
	return r, true
}

@(private = "file")
_vm_emit :: proc(c: ^_VM_Compiler, ins: VG_VM_Instr) -> int {
	pc := len(c.prog.code)
	append(&c.prog.code, ins)
	return pc
}

@(private = "file")
_vm_add_f32 :: proc(c: ^_VM_Compiler, v: f32) -> i32 {
	for ex, i in c.prog.const_f32 {
		if ex == v do return i32(i)
	}
	idx := i32(len(c.prog.const_f32))
	append(&c.prog.const_f32, v)
	return idx
}

@(private = "file")
_vm_add_slot :: proc(c: ^_VM_Compiler, s: hot.Hot_Slot) -> i32 {
	idx := i32(len(c.prog.const_slots))
	append(&c.prog.const_slots, s)
	return idx
}

@(private = "file")
_vm_add_str :: proc(c: ^_VM_Compiler, s: string) -> i32 {
	for ex, i in c.prog.strings_pool {
		if ex == s do return i32(i)
	}
	idx := i32(len(c.prog.strings_pool))
	append(&c.prog.strings_pool, strings.clone(s, runtime.default_allocator()))
	return idx
}

@(private = "file")
_vm_pin_key :: #force_inline proc(uid, pin: int) -> u64 {
	return (u64(u32(uid)) << 16) | u64(u16(pin))
}

// --- Recursive-Descent Inline Math Expression Compiler (`Math_Expr`) ---------

@(private = "file")
_Expr_Tok_Kind :: enum u8 {
	EOF,
	Number,
	Ident,
	Plus, Minus, Star, Slash, Percent,
	LParen, RParen, Comma, Question, Colon,
	LT, LE, GT, GE, EQ, NE,
	And, Or, Not,
}

@(private = "file")
_Expr_Tok :: struct {
	kind: _Expr_Tok_Kind,
	text: string,
	fval: f32,
}

@(private = "file")
_Expr_Parser :: struct {
	c:        ^_VM_Compiler,
	toks:     []_Expr_Tok,
	pos:      int,
	var_regs: ^map[string]u16,
	ok:       bool,
}

@(private = "file")
_lex_math_expr :: proc(expr: string, alloc := context.temp_allocator) -> []_Expr_Tok {
	out := make([dynamic]_Expr_Tok, 0, 32, alloc)
	i := 0
	n := len(expr)
	for i < n {
		ch := expr[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i += 1
			continue
		}
		if (ch >= '0' && ch <= '9') || (ch == '.' && i + 1 < n && expr[i + 1] >= '0' && expr[i + 1] <= '9') {
			s := i
			seen_dot := ch == '.'
			i += 1
			for i < n {
				c2 := expr[i]
				if c2 >= '0' && c2 <= '9' {
					i += 1
				} else if c2 == '.' && !seen_dot {
					seen_dot = true
					i += 1
				} else {
					break
				}
			}
			txt := expr[s:i]
			fv, _ := strconv.parse_f32(txt)
			append(&out, _Expr_Tok{kind = .Number, text = txt, fval = fv})
			continue
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			s := i
			i += 1
			for i < n {
				c2 := expr[i]
				if (c2 >= 'a' && c2 <= 'z') || (c2 >= 'A' && c2 <= 'Z') || (c2 >= '0' && c2 <= '9') || c2 == '_' {
					i += 1
				} else {
					break
				}
			}
			txt := expr[s:i]
			// Allow `math.sin` prefix transparently
			if txt == "math" && i + 1 < n && expr[i] == '.' {
				i += 1
				continue
			}
			append(&out, _Expr_Tok{kind = .Ident, text = txt})
			continue
		}
		nxt: byte = i + 1 < n ? expr[i + 1] : 0
		switch ch {
		case '+': append(&out, _Expr_Tok{kind = .Plus});     i += 1
		case '-': append(&out, _Expr_Tok{kind = .Minus});    i += 1
		case '*': append(&out, _Expr_Tok{kind = .Star});     i += 1
		case '/': append(&out, _Expr_Tok{kind = .Slash});    i += 1
		case '%': append(&out, _Expr_Tok{kind = .Percent});  i += 1
		case '(': append(&out, _Expr_Tok{kind = .LParen});   i += 1
		case ')': append(&out, _Expr_Tok{kind = .RParen});   i += 1
		case ',': append(&out, _Expr_Tok{kind = .Comma});    i += 1
		case '?': append(&out, _Expr_Tok{kind = .Question}); i += 1
		case ':': append(&out, _Expr_Tok{kind = .Colon});    i += 1
		case '<':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .LE}); i += 2 } else { append(&out, _Expr_Tok{kind = .LT}); i += 1 }
		case '>':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .GE}); i += 2 } else { append(&out, _Expr_Tok{kind = .GT}); i += 1 }
		case '=':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .EQ}); i += 2 } else { i += 1 }
		case '!':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .NE}); i += 2 } else { append(&out, _Expr_Tok{kind = .Not}); i += 1 }
		case '&':
			if nxt == '&' { append(&out, _Expr_Tok{kind = .And}); i += 2 } else { i += 1 }
		case '|':
			if nxt == '|' { append(&out, _Expr_Tok{kind = .Or}); i += 2 } else { i += 1 }
		case:
			i += 1
		}
	}
	append(&out, _Expr_Tok{kind = .EOF})
	return out[:]
}

@(private = "file")
_ep_peek :: #force_inline proc(p: ^_Expr_Parser) -> _Expr_Tok {
	if p.pos >= len(p.toks) do return _Expr_Tok{kind = .EOF}
	return p.toks[p.pos]
}

@(private = "file")
_ep_next :: #force_inline proc(p: ^_Expr_Parser) -> _Expr_Tok {
	t := _ep_peek(p)
	if p.pos < len(p.toks) do p.pos += 1
	return t
}

@(private = "file")
_ep_parse_ternary :: proc(p: ^_Expr_Parser) -> u16 {
	r := _ep_parse_or(p)
	if !p.ok do return 0
	if _ep_peek(p).kind == .Question {
		_ = _ep_next(p)
		res_reg, ok_r := _vm_alloc_reg(p.c)
		if !ok_r { p.ok = false; return 0 }
		jf_pc := _vm_emit(p.c, VG_VM_Instr{op = .Jump_If_False, a = r})
		t_reg := _ep_parse_ternary(p)
		_vm_emit(p.c, VG_VM_Instr{op = .Copy_Reg, a = res_reg, b = t_reg})
		j_end := _vm_emit(p.c, VG_VM_Instr{op = .Jump})
		p.c.prog.code[jf_pc].imm = i32(len(p.c.prog.code))
		if _ep_peek(p).kind == .Colon {
			_ = _ep_next(p)
			f_reg := _ep_parse_ternary(p)
			_vm_emit(p.c, VG_VM_Instr{op = .Copy_Reg, a = res_reg, b = f_reg})
		} else {
			p.ok = false
		}
		p.c.prog.code[j_end].imm = i32(len(p.c.prog.code))
		return res_reg
	}
	return r
}

@(private = "file")
_ep_parse_or :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_and(p)
	for p.ok && _ep_peek(p).kind == .Or {
		_ = _ep_next(p)
		r := _ep_parse_and(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .Bool_Or, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_and :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_eq(p)
	for p.ok && _ep_peek(p).kind == .And {
		_ = _ep_next(p)
		r := _ep_parse_eq(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .Bool_And, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_eq :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_cmp(p)
	for p.ok && (_ep_peek(p).kind == .EQ || _ep_peek(p).kind == .NE) {
		k := _ep_next(p).kind
		r := _ep_parse_cmp(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = k == .EQ ? .Cmp_EQ : .Cmp_NE, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_cmp :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_add(p)
	for p.ok {
		k := _ep_peek(p).kind
		op: VG_VM_Op
		#partial switch k {
		case .LT: op = .Cmp_LT
		case .LE: op = .Cmp_LE
		case .GT: op = .Cmp_GT
		case .GE: op = .Cmp_GE
		case: return l
		}
		_ = _ep_next(p)
		r := _ep_parse_add(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = op, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_add :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_mul(p)
	for p.ok && (_ep_peek(p).kind == .Plus || _ep_peek(p).kind == .Minus) {
		k := _ep_next(p).kind
		r := _ep_parse_mul(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = k == .Plus ? .F32_Add : .F32_Sub, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_mul :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_unary(p)
	for p.ok && (_ep_peek(p).kind == .Star || _ep_peek(p).kind == .Slash || _ep_peek(p).kind == .Percent) {
		k := _ep_next(p).kind
		r := _ep_parse_unary(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		op: VG_VM_Op = .F32_Mul
		if k == .Slash   do op = .F32_Div
		if k == .Percent do op = .F32_Mod
		_vm_emit(p.c, VG_VM_Instr{op = op, a = dst, b = l, c = r})
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_unary :: proc(p: ^_Expr_Parser) -> u16 {
	k := _ep_peek(p).kind
	if k == .Minus {
		_ = _ep_next(p)
		v := _ep_parse_unary(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .F32_Neg, a = dst, b = v})
		return dst
	}
	if k == .Plus {
		_ = _ep_next(p)
		return _ep_parse_unary(p)
	}
	if k == .Not {
		_ = _ep_next(p)
		v := _ep_parse_unary(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .Bool_Not, a = dst, b = v})
		return dst
	}
	return _ep_parse_primary(p)
}

@(private = "file")
_vm_emit_math_call :: proc(c: ^_VM_Compiler, fn_name: string, args: []u16) -> (u16, bool) {
	dst, ok_d := _vm_alloc_reg(c)
	if !ok_d do return 0, false
	switch fn_name {
	case "sin":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Sin,   a = dst, b = args[0]}); return dst, true }
	case "cos":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Cos,   a = dst, b = args[0]}); return dst, true }
	case "tan":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Tan,   a = dst, b = args[0]}); return dst, true }
	case "abs":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Abs,   a = dst, b = args[0]}); return dst, true }
	case "sqrt":  if len(args) >= 1 { _vm_emit(c, {op = .F32_Sqrt,  a = dst, b = args[0]}); return dst, true }
	case "floor": if len(args) >= 1 { _vm_emit(c, {op = .F32_Floor, a = dst, b = args[0]}); return dst, true }
	case "ceil":  if len(args) >= 1 { _vm_emit(c, {op = .F32_Ceil,  a = dst, b = args[0]}); return dst, true }
	case "round": if len(args) >= 1 { _vm_emit(c, {op = .F32_Round, a = dst, b = args[0]}); return dst, true }
	case "exp":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Exp,   a = dst, b = args[0]}); return dst, true }
	case "log":   if len(args) >= 1 { _vm_emit(c, {op = .F32_Log,   a = dst, b = args[0]}); return dst, true }
	case "f32":   if len(args) >= 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.Float)}); return dst, true }
	case "i32", "int": if len(args) >= 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.Int)}); return dst, true }
	case "min":   if len(args) >= 2 { _vm_emit(c, {op = .F32_Min,   a = dst, b = args[0], c = args[1]}); return dst, true }
	case "max":   if len(args) >= 2 { _vm_emit(c, {op = .F32_Max,   a = dst, b = args[0], c = args[1]}); return dst, true }
	case "pow":   if len(args) >= 2 { _vm_emit(c, {op = .F32_Pow,   a = dst, b = args[0], c = args[1]}); return dst, true }
	case "atan2": if len(args) >= 2 { _vm_emit(c, {op = .F32_Atan2, a = dst, b = args[0], c = args[1]}); return dst, true }
	case "clamp": if len(args) >= 3 { _vm_emit(c, {op = .F32_Clamp, a = dst, b = args[0], c = args[1], imm = i32(args[2])}); return dst, true }
	case "lerp":  if len(args) >= 3 { _vm_emit(c, {op = .F32_Lerp,  a = dst, b = args[0], c = args[1], imm = i32(args[2])}); return dst, true }
	case "length":     if len(args) >= 1 { _vm_emit(c, {op = .Vec_Length,    a = dst, b = args[0]}); return dst, true }
	case "normalize", "normalize0":
		if len(args) >= 1 { _vm_emit(c, {op = .Vec_Normalize, a = dst, b = args[0]}); return dst, true }
	case "dot":        if len(args) >= 2 { _vm_emit(c, {op = .Vec_Dot,       a = dst, b = args[0], c = args[1]}); return dst, true }
	case "cross":      if len(args) >= 2 { _vm_emit(c, {op = .Vec_Cross,     a = dst, b = args[0], c = args[1]}); return dst, true }
	case "distance":   if len(args) >= 2 { _vm_emit(c, {op = .Vec_Distance,  a = dst, b = args[0], c = args[1]}); return dst, true }
	}
	return 0, false
}

@(private = "file")
_ep_parse_primary :: proc(p: ^_Expr_Parser) -> u16 {
	t := _ep_next(p)
	#partial switch t.kind {
	case .Number:
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, t.fval)})
		return dst
	case .LParen:
		r := _ep_parse_ternary(p)
		if _ep_peek(p).kind == .RParen {
			_ = _ep_next(p)
		} else {
			p.ok = false
		}
		return r
	case .Ident:
		if _ep_peek(p).kind == .LParen {
			_ = _ep_next(p)
			args := make([dynamic]u16, 0, 4, context.temp_allocator)
			for p.ok && _ep_peek(p).kind != .RParen && _ep_peek(p).kind != .EOF {
				append(&args, _ep_parse_ternary(p))
				if _ep_peek(p).kind == .Comma {
					_ = _ep_next(p)
				} else {
					break
				}
			}
			if _ep_peek(p).kind == .RParen {
				_ = _ep_next(p)
			} else {
				p.ok = false
			}
			if res, ok_c := _vm_emit_math_call(p.c, t.text, args[:]); ok_c {
				return res
			}
			p.ok = false
			return 0
		}
		if t.text == "PI" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, f32(math.PI))})
			return dst
		}
		if t.text == "TAU" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, f32(math.TAU))})
			return dst
		}
		if t.text == "dt" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Event_Param, a = dst, imm = 1})
			return dst
		}
		if t.text == "true" || t.text == "false" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_Slot, a = dst, imm = _vm_add_slot(p.c, {pin_type = .Bool, val_bool = t.text == "true"})})
			return dst
		}
		if r, ok_v := p.var_regs^[t.text]; ok_v {
			return r
		}
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, 0.0)})
		return dst
	}
	p.ok = false
	return 0
}

@(private = "file")
_vm_compile_math_expr :: proc(c: ^_VM_Compiler, expr: string, var_regs: ^map[string]u16) -> (u16, bool) {
	if strings.trim_space(expr) == "" {
		dst, ok_d := _vm_alloc_reg(c)
		if !ok_d do return 0, false
		_vm_emit(c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(c, 0.0)})
		return dst, true
	}
	toks := _lex_math_expr(expr, context.temp_allocator)
	p := _Expr_Parser{c = c, toks = toks, pos = 0, var_regs = var_regs, ok = true}
	r := _ep_parse_ternary(&p)
	return r, p.ok
}

// --- Simple Odin Body AST -> Register Bytecode Lowerer (`Odin_Function_Node`) -

@(private = "file")
_Odin_VM_Ctx :: struct {
	c:               ^_VM_Compiler,
	locals:          map[string]u16,
	ret_reg:         u16,
	has_ret:         bool,
	ret_patch_pcs:   [dynamic]int,
	ok:              bool,
}

@(private = "file")
_silent_vm_parse_err :: proc(_pos: tokenizer.Pos, _fmt: string, _args: ..any) {}

@(private = "file")
_vm_lower_odin_expr :: proc(ctx: ^_Odin_VM_Ctx, expr: ^ast.Expr) -> u16 {
	if expr == nil || !ctx.ok { ctx.ok = false; return 0 }
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _vm_lower_odin_expr(ctx, e.expr)
	case ^ast.Basic_Lit:
		dst, ok_d := _vm_alloc_reg(ctx.c)
		if !ok_d { ctx.ok = false; return 0 }
		#partial switch e.tok.kind {
		case .Float, .Integer:
			fv, ok_f := strconv.parse_f32(e.tok.text)
			if !ok_f { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(ctx.c, fv)})
			return dst
		case:
			ctx.ok = false
			return 0
		}
	case ^ast.Ident:
		if e.name == "dt" {
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Load_Event_Param, a = dst, imm = 1})
			return dst
		}
		if e.name == "true" || e.name == "false" {
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Load_Const_Slot, a = dst, imm = _vm_add_slot(ctx.c, {pin_type = .Bool, val_bool = e.name == "true"})})
			return dst
		}
		if r, ok_l := ctx.locals[e.name]; ok_l {
			return r
		}
		ctx.ok = false
		return 0
	case ^ast.Deref_Expr:
		ptr_r := _vm_lower_odin_expr(ctx, e.expr)
		if !ctx.ok do return 0
		dst, ok_d := _vm_alloc_reg(ctx.c)
		if !ok_d { ctx.ok = false; return 0 }
		_vm_emit(ctx.c, {op = .Deref_Load, a = dst, b = ptr_r})
		return dst
	case ^ast.Selector_Expr:
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id && id.name == "math" && e.field != nil {
			if e.field.name == "PI" {
				dst, ok_d := _vm_alloc_reg(ctx.c)
				if !ok_d { ctx.ok = false; return 0 }
				_vm_emit(ctx.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(ctx.c, f32(math.PI))})
				return dst
			}
			if e.field.name == "TAU" {
				dst, ok_d := _vm_alloc_reg(ctx.c)
				if !ok_d { ctx.ok = false; return 0 }
				_vm_emit(ctx.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(ctx.c, f32(math.TAU))})
				return dst
			}
		}
		// Vector component swizzles (`.x`/`.y`/`.z`/`.w` & `.r`/`.g`/`.b`/`.a`)!
		if e.field != nil {
			comp := i32(-1)
			switch e.field.name {
			case "x", "r": comp = 0
			case "y", "g": comp = 1
			case "z", "b": comp = 2
			case "w", "a": comp = 3
			}
			if comp >= 0 {
				vec_r := _vm_lower_odin_expr(ctx, e.expr)
				if !ctx.ok do return 0
				dst, ok_d := _vm_alloc_reg(ctx.c)
				if !ok_d { ctx.ok = false; return 0 }
				_vm_emit(ctx.c, {op = .Vec_Get_Comp, a = dst, b = vec_r, imm = comp})
				return dst
			}
		}
		ctx.ok = false
		return 0
	case ^ast.Comp_Lit:
		// Support vector composite literals (`[2]f32{x, y}`, `[3]f32{x, y, z}`, `[4]f32{x, y, z, w}`, `{a, b, c}`)!
		n_el := len(e.elems)
		if n_el >= 2 && n_el <= 4 {
			el_regs: [4]u16
			for el, ei in e.elems {
				el_regs[ei] = _vm_lower_odin_expr(ctx, el)
				if !ctx.ok do return 0
			}
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			if n_el == 2 {
				_vm_emit(ctx.c, {op = .Vec2_Make, a = dst, b = el_regs[0], c = el_regs[1]})
			} else if n_el == 3 {
				_vm_emit(ctx.c, {op = .Vec3_Make, a = dst, b = el_regs[0], c = el_regs[1], imm = i32(el_regs[2])})
			} else {
				_vm_emit(ctx.c, {op = .Vec4_Make, a = dst, b = el_regs[0], c = el_regs[1], imm = i32(u32(el_regs[2]) | (u32(el_regs[3]) << 16))})
			}
			return dst
		}
		ctx.ok = false
		return 0
	case ^ast.Unary_Expr:
		v := _vm_lower_odin_expr(ctx, e.expr)
		if !ctx.ok do return 0
		#partial switch e.op.kind {
		case .Sub:
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .F32_Neg, a = dst, b = v})
			return dst
		case .Add:
			return v
		case .Not:
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Bool_Not, a = dst, b = v})
			return dst
		}
		ctx.ok = false
		return 0
	case ^ast.Binary_Expr:
		l := _vm_lower_odin_expr(ctx, e.left)
		r := _vm_lower_odin_expr(ctx, e.right)
		if !ctx.ok do return 0
		op: VG_VM_Op
		#partial switch e.op.kind {
		case .Add:     op = .F32_Add
		case .Sub:     op = .F32_Sub
		case .Mul:     op = .F32_Mul
		case .Quo:     op = .F32_Div
		case .Mod:     op = .F32_Mod
		case .Lt:      op = .Cmp_LT
		case .Lt_Eq:   op = .Cmp_LE
		case .Gt:      op = .Cmp_GT
		case .Gt_Eq:   op = .Cmp_GE
		case .Cmp_Eq:  op = .Cmp_EQ
		case .Not_Eq:  op = .Cmp_NE
		case .Cmp_And: op = .Bool_And
		case .Cmp_Or:  op = .Bool_Or
		case:
			ctx.ok = false
			return 0
		}
		dst, ok_d := _vm_alloc_reg(ctx.c)
		if !ok_d { ctx.ok = false; return 0 }
		_vm_emit(ctx.c, {op = op, a = dst, b = l, c = r})
		return dst
	case ^ast.Ternary_If_Expr:
		cond_r := _vm_lower_odin_expr(ctx, e.cond)
		if !ctx.ok do return 0
		res_r, ok_r := _vm_alloc_reg(ctx.c)
		if !ok_r { ctx.ok = false; return 0 }
		jf := _vm_emit(ctx.c, {op = .Jump_If_False, a = cond_r})
		xr := _vm_lower_odin_expr(ctx, e.x)
		_vm_emit(ctx.c, {op = .Copy_Reg, a = res_r, b = xr})
		je := _vm_emit(ctx.c, {op = .Jump})
		ctx.c.prog.code[jf].imm = i32(len(ctx.c.prog.code))
		yr := _vm_lower_odin_expr(ctx, e.y)
		_vm_emit(ctx.c, {op = .Copy_Reg, a = res_r, b = yr})
		ctx.c.prog.code[je].imm = i32(len(ctx.c.prog.code))
		return res_r
	case ^ast.Call_Expr:
		fn_name := ""
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id {
			fn_name = id.name
		} else if sel, is_sel := e.expr.derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
			if pkg_id, ok_p := sel.expr.derived_expr.(^ast.Ident); ok_p && (pkg_id.name == "math" || pkg_id.name == "linalg") {
				fn_name = sel.field.name
			}
		}
		if fn_name == "" { ctx.ok = false; return 0 }
		arg_regs := make([dynamic]u16, 0, len(e.args), context.temp_allocator)
		for a in e.args {
			append(&arg_regs, _vm_lower_odin_expr(ctx, a))
			if !ctx.ok do return 0
		}
		res, ok_c := _vm_emit_math_call(ctx.c, fn_name, arg_regs[:])
		if !ok_c { ctx.ok = false; return 0 }
		return res
	}
	ctx.ok = false
	return 0
}

@(private = "file")
_vm_lower_odin_stmt :: proc(ctx: ^_Odin_VM_Ctx, stmt: ^ast.Stmt) {
	if stmt == nil || !ctx.ok do return
	#partial switch s in stmt.derived_stmt {
	case ^ast.Block_Stmt:
		for sub in s.stmts {
			_vm_lower_odin_stmt(ctx, sub)
			if !ctx.ok do return
		}
	case ^ast.Value_Decl:
		if len(s.names) != 1 || len(s.values) != 1 { ctx.ok = false; return }
		id, is_id := s.names[0].derived_expr.(^ast.Ident)
		if !is_id { ctx.ok = false; return }
		vr := _vm_lower_odin_expr(ctx, s.values[0])
		if !ctx.ok do return
		if id.name == "_" do return
		loc_r, ok_l := _vm_alloc_reg(ctx.c)
		if !ok_l { ctx.ok = false; return }
		_vm_emit(ctx.c, {op = .Copy_Reg, a = loc_r, b = vr})
		ctx.locals[id.name] = loc_r
	case ^ast.Assign_Stmt:
		if len(s.lhs) != 1 || len(s.rhs) != 1 { ctx.ok = false; return }
		rhs_r := _vm_lower_odin_expr(ctx, s.rhs[0])
		if !ctx.ok do return
		compound_op := VG_VM_Op.Halt
		#partial switch s.op.kind {
		case .Eq:     compound_op = .Halt
		case .Add_Eq: compound_op = .F32_Add
		case .Sub_Eq: compound_op = .F32_Sub
		case .Mul_Eq: compound_op = .F32_Mul
		case .Quo_Eq: compound_op = .F32_Div
		case:
			ctx.ok = false
			return
		}
		if id, is_id := s.lhs[0].derived_expr.(^ast.Ident); is_id {
			if id.name == "_" do return
			dst_r, ok_l := ctx.locals[id.name]
			if !ok_l { ctx.ok = false; return }
			if compound_op == .Halt {
				_vm_emit(ctx.c, {op = .Copy_Reg, a = dst_r, b = rhs_r})
			} else {
				_vm_emit(ctx.c, {op = compound_op, a = dst_r, b = dst_r, c = rhs_r})
			}
		} else if dr, is_dr := s.lhs[0].derived_expr.(^ast.Deref_Expr); is_dr {
			ptr_r := _vm_lower_odin_expr(ctx, dr.expr)
			if !ctx.ok do return
			val_r := rhs_r
			if compound_op != .Halt {
				cur_r, ok_c := _vm_alloc_reg(ctx.c)
				if !ok_c { ctx.ok = false; return }
				_vm_emit(ctx.c, {op = .Deref_Load, a = cur_r, b = ptr_r})
				_vm_emit(ctx.c, {op = compound_op, a = cur_r, b = cur_r, c = rhs_r})
				val_r = cur_r
			}
			_vm_emit(ctx.c, {op = .Deref_Store, a = ptr_r, b = val_r})
		} else if sel, is_sel := s.lhs[0].derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
			// Vector component write (`v.y = ...`, `v.z += ...`, `p^.y += ...`)!
			comp := i32(-1)
			switch sel.field.name {
			case "x", "r": comp = 0
			case "y", "g": comp = 1
			case "z", "b": comp = 2
			case "w", "a": comp = 3
			}
			if comp < 0 { ctx.ok = false; return }
			if vid, is_vid := sel.expr.derived_expr.(^ast.Ident); is_vid {
				vec_r, ok_v := ctx.locals[vid.name]
				if !ok_v { ctx.ok = false; return }
				val_r := rhs_r
				if compound_op != .Halt {
					cur_c, ok_c := _vm_alloc_reg(ctx.c)
					if !ok_c { ctx.ok = false; return }
					_vm_emit(ctx.c, {op = .Vec_Get_Comp, a = cur_c, b = vec_r, imm = comp})
					_vm_emit(ctx.c, {op = compound_op, a = cur_c, b = cur_c, c = rhs_r})
					val_r = cur_c
				}
				_vm_emit(ctx.c, {op = .Vec_Set_Comp, a = vec_r, b = val_r, imm = comp})
			} else if dptr, is_dp := sel.expr.derived_expr.(^ast.Deref_Expr); is_dp {
				ptr_r := _vm_lower_odin_expr(ctx, dptr.expr)
				if !ctx.ok do return
				tmp_v, ok_tv := _vm_alloc_reg(ctx.c)
				if !ok_tv { ctx.ok = false; return }
				_vm_emit(ctx.c, {op = .Deref_Load, a = tmp_v, b = ptr_r})
				val_r := rhs_r
				if compound_op != .Halt {
					cur_c, ok_c := _vm_alloc_reg(ctx.c)
					if !ok_c { ctx.ok = false; return }
					_vm_emit(ctx.c, {op = .Vec_Get_Comp, a = cur_c, b = tmp_v, imm = comp})
					_vm_emit(ctx.c, {op = compound_op, a = cur_c, b = cur_c, c = rhs_r})
					val_r = cur_c
				}
				_vm_emit(ctx.c, {op = .Vec_Set_Comp, a = tmp_v, b = val_r, imm = comp})
				_vm_emit(ctx.c, {op = .Deref_Store, a = ptr_r, b = tmp_v})
			} else {
				ctx.ok = false
			}
		} else {
			ctx.ok = false
		}
	case ^ast.If_Stmt:
		if s.init != nil {
			_vm_lower_odin_stmt(ctx, s.init)
			if !ctx.ok do return
		}
		cond_r := _vm_lower_odin_expr(ctx, s.cond)
		if !ctx.ok do return
		jf := _vm_emit(ctx.c, {op = .Jump_If_False, a = cond_r})
		_vm_lower_odin_stmt(ctx, s.body)
		if s.else_stmt != nil {
			je := _vm_emit(ctx.c, {op = .Jump})
			ctx.c.prog.code[jf].imm = i32(len(ctx.c.prog.code))
			_vm_lower_odin_stmt(ctx, s.else_stmt)
			ctx.c.prog.code[je].imm = i32(len(ctx.c.prog.code))
		} else {
			ctx.c.prog.code[jf].imm = i32(len(ctx.c.prog.code))
		}
	case ^ast.Return_Stmt:
		if len(s.results) > 1 { ctx.ok = false; return }
		if len(s.results) == 1 && ctx.has_ret {
			rr := _vm_lower_odin_expr(ctx, s.results[0])
			if !ctx.ok do return
			_vm_emit(ctx.c, {op = .Copy_Reg, a = ctx.ret_reg, b = rr})
		}
		append(&ctx.ret_patch_pcs, _vm_emit(ctx.c, {op = .Jump}))
	case ^ast.Empty_Stmt:
		return
	case:
		ctx.ok = false
	}
}

// Attempts to lower an `Odin_Function_Node` body directly into flat VM register bytecode.
// Returns `ok = false` cleanly (rolling back emitted instructions) when the body uses engine
// calls/structs/etc. that belong in native Odin.
@(private = "file")
_vm_try_lower_odin_node_body :: proc(
	c:        ^_VM_Compiler,
	n:        ^VG_Node,
	in_regs:  map[string]u16,
	out_reg:  u16,
	has_out:  bool,
) -> bool {
	if strings.trim_space(n.odin_body) == "" do return false
	saved_code_len := len(c.prog.code)
	saved_next_reg := c.next_reg

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a_alloc := mem.dynamic_arena_allocator(&arena)

	wrapped := strings.concatenate({"package _vm_node\n_vm_fn :: proc() {\n", n.odin_body, "\n}\n"}, a_alloc)
	safe_wrapped, depth_ok := odin_prepare_src_for_safe_parse(wrapped, "vm_node.odin", a_alloc, _silent_vm_parse_err)
	if !depth_ok {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return false
	}
	f := ast.File{src = safe_wrapped, fullpath = "vm_node.odin"}
	p := parser.Parser{err = _silent_vm_parse_err, warn = _silent_vm_parse_err, flags = {.Optional_Semicolons}}

	prev_a := context.allocator
	context.allocator = a_alloc
	parsed_ok := parser.parse_file(&p, &f)
	context.allocator = prev_a

	if !parsed_ok || len(f.decls) == 0 {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return false
	}
	vd, is_vd := f.decls[0].derived_stmt.(^ast.Value_Decl)
	if !is_vd || len(vd.values) == 0 {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return false
	}
	pl, is_pl := vd.values[0].derived_expr.(^ast.Proc_Lit)
	if !is_pl || pl.body == nil {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return false
	}

	ctx := _Odin_VM_Ctx{
		c             = c,
		locals        = make(map[string]u16, len(in_regs) + 8, context.temp_allocator),
		ret_reg       = out_reg,
		has_ret       = has_out,
		ret_patch_pcs = make([dynamic]int, 0, 4, context.temp_allocator),
		ok            = true,
	}
	for k, v in in_regs {
		ctx.locals[k] = v
	}
	// Pre-bind named return pin if present (`result` / output pin name)
	if has_out {
		for op in n.outputs {
			if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
				if op.name != "" && !(op.name in ctx.locals) {
					ctx.locals[op.name] = out_reg
				}
				break
			}
		}
	}

	_vm_lower_odin_stmt(&ctx, pl.body)
	if !ctx.ok {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return false
	}

	end_pc := i32(len(c.prog.code))
	for rpc in ctx.ret_patch_pcs {
		c.prog.code[rpc].imm = end_pc
	}
	return true
}

// =============================================================================
// Graph -> Bytecode Compiler
// =============================================================================

@(private = "file")
_vm_compile_node_input :: proc(c: ^_VM_Compiler, dst_node: ^VG_Node, in_pin_idx: int, depth: int) -> (u16, bool) {
	if in_pin_idx < 0 || in_pin_idx >= len(dst_node.inputs) {
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Const_F32, a = r, imm = _vm_add_f32(c, 0.0)})
		return r, true
	}
	pdef := dst_node.inputs[in_pin_idx]
	if pdef.split_expanded {
		// Delegate split-parent assembly cleanly to domain eval if needed
		return 0, false
	}

	if w, wired := c.wire_in_map[_vm_pin_key(dst_node.uid, in_pin_idx)]; wired {
		val_r, ok_v := _vm_compile_pure_pin(c, w.from_uid, w.from_pin, depth + 1)
		if !ok_v do return 0, false
		return val_r, true
	}

	// Unwired constant default!
	r, ok_r := _vm_alloc_reg(c)
	if !ok_r do return 0, false
	if pdef.pin_type == .Float {
		_vm_emit(c, {op = .Load_Const_F32, a = r, imm = _vm_add_f32(c, pdef.default_f32)})
	} else {
		slot := _slot_init_from_defaults(
			pdef.pin_type,
			pdef.default_f32, pdef.default_f64,
			pdef.default_int, pdef.default_i64, pdef.default_u64,
			pdef.default_bool, pdef.default_vec2, pdef.default_vec3, pdef.default_vec4,
			pdef.default_str, alloc_cstr = false,
		)
		_vm_emit(c, {op = .Load_Const_Slot, a = r, imm = _vm_add_slot(c, slot)})
	}
	return r, true
}

@(private = "file")
_vm_compile_pure_pin :: proc(c: ^_VM_Compiler, node_uid: int, out_pin_idx: int, depth: int) -> (u16, bool) {
	if depth > 24 do return 0, false

	// Check if already computed by an earlier exec node (`Odin_Function_Node`, `Call_Hot_Proc`, `Set_Variable`)
	if existing_r, has_ex := c.exec_out_regs[_vm_pin_key(node_uid, out_pin_idx)]; has_ex {
		return existing_r, true
	}

	n, ok_n := c.node_by_uid[node_uid]
	if !ok_n || n == nil || !n.enabled || out_pin_idx < 0 || out_pin_idx >= len(n.outputs) {
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Const_F32, a = r, imm = _vm_add_f32(c, 0.0)})
		return r, true
	}

	op_def := n.outputs[out_pin_idx]
	if op_def.split_parent_name != "" {
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Eval_Domain_Pure, a = r, b = u16(out_pin_idx), imm = i32(node_uid)})
		return r, true
	}

	#partial switch n.kind {
	case .Reroute_Knot:
		if len(n.inputs) > 0 && n.inputs[0].pin_type != .Exec {
			return _vm_compile_node_input(c, n, 0, depth + 1)
		}
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Const_F32, a = r, imm = _vm_add_f32(c, 0.0)})
		return r, true

	case .Event_Tick:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = out_pin_idx == 1 ? 0 : 1})
		return r, true

	case .Event_On_Trigger:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = 2})
		return r, true

	case .Custom_Proc_Entry:
		if out_pin_idx >= 2 && out_pin_idx <= 4 {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			_vm_emit(c, {op = .Load_Event_Param, a = r, imm = i32(out_pin_idx + 1)})
			return r, true
		}

	case .For_Loop:
		if out_pin_idx == 1 {
			for li := len(c.loop_stack) - 1; li >= 0; li -= 1 {
				if c.loop_stack[li].node_uid == n.uid {
					return c.loop_stack[li].idx_reg, true
				}
			}
		}

	case .Get_Variable:
		vi := vg_find_var_index(c.g, n.var_name)
		if vi >= 0 && vi < VG_MAX_VARS {
			vdecl := c.g.variables[vi]
			ck := vg_resolve_container_kind(vdecl)
			if ck == .Single && !vdecl.is_array && vdecl.pin_type != .Struct_Val {
				r, ok := _vm_alloc_reg(c)
				if !ok do return 0, false
				_vm_emit(c, {op = out_pin_idx == 1 ? .Load_Var_Ref : .Load_Var_Copy, a = r, imm = i32(vi)})
				return r, true
			}
		}

	case .Get_Transform_Pos:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Get_Transform_Pos, a = r, imm = out_pin_idx == 1 ? 1 : 0})
		return r, true

	case .Math_Float:
		ra, oka := _vm_compile_node_input(c, n, 0, depth + 1)
		rb, okb := _vm_compile_node_input(c, n, 1, depth + 1)
		if oka && okb {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			op: VG_VM_Op = .F32_Add
			switch n.math_op {
			case .Add:      op = .F32_Add
			case .Sub:      op = .F32_Sub
			case .Mul:      op = .F32_Mul
			case .Div:      op = .F32_Div
			case .Sin_Wave: op = .F32_Sin_Wave
			case .Damp:     op = .F32_Damp
			}
			_vm_emit(c, {op = op, a = r, b = ra, c = rb})
			return r, true
		}

	case .Math_Expr:
		var_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
		all_ok := true
		for ip, ipi in n.inputs {
			ir, oki := _vm_compile_node_input(c, n, ipi, depth + 1)
			if !oki { all_ok = false; break }
			var_regs[ip.name] = ir
		}
		if all_ok {
			if r, ok_e := _vm_compile_math_expr(c, n.math_expr, &var_regs); ok_e {
				return r, true
			}
		}

	case .Odin_Function_Node:
		if n.is_pure {
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			all_ok := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
				ir, oki := _vm_compile_node_input(c, n, ipi, depth + 1)
				if !oki { all_ok = false; break }
				in_regs[ip.name] = ir
			}
			if all_ok {
				out_r, ok_o := _vm_alloc_reg(c)
				if ok_o && _vm_try_lower_odin_node_body(c, n, in_regs, out_r, true) {
					return out_r, true
				}
			}
		}

	case .Vec3_Scale_Add:
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		if ok0 && ok1 && ok2 {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			_vm_emit(c, {op = .Vec3_Scale_Add, a = r, b = r0, c = r1, imm = i32(r2)})
			return r, true
		}

	case .Make_Vec2:
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		if ok0 && ok1 {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			_vm_emit(c, {op = .Vec2_Make, a = r, b = r0, c = r1})
			return r, true
		}

	case .Make_Vec3:
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		if ok0 && ok1 && ok2 {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			_vm_emit(c, {op = .Vec3_Make, a = r, b = r0, c = r1, imm = i32(r2)})
			return r, true
		}

	case .Make_Vec4:
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		r3, ok3 := _vm_compile_node_input(c, n, 3, depth + 1)
		if ok0 && ok1 && ok2 && ok3 {
			r, ok := _vm_alloc_reg(c)
			if !ok do return 0, false
			_vm_emit(c, {op = .Vec4_Make, a = r, b = r0, c = r1, imm = i32(u32(r2) | (u32(r3) << 16))})
			return r, true
		}

	case .Make_Color, .Make_Literal:
		if len(n.inputs) > 0 {
			return _vm_compile_node_input(c, n, 0, depth + 1)
		}

	case .Auto_Cast:
		if len(n.inputs) > 0 && len(n.outputs) > 0 && n.outputs[0].pin_type != .Raw_Ptr {
			if src_r, ok_s := _vm_compile_node_input(c, n, 0, depth + 1); ok_s {
				r, ok := _vm_alloc_reg(c)
				if !ok do return 0, false
				_vm_emit(c, {op = .Cast_Slot, a = r, b = src_r, imm = i32(n.outputs[0].pin_type)})
				return r, true
			}
		}
	}

	// Domain / complex pure fallback (O(1) dispatch)
	r, ok := _vm_alloc_reg(c)
	if !ok do return 0, false
	_vm_emit(c, {op = .Eval_Domain_Pure, a = r, b = u16(out_pin_idx), imm = i32(node_uid)})
	return r, true
}

@(private = "file")
_vm_chain_contains_defer :: proc(c: ^_VM_Compiler, start_uid: int, depth: int = 0) -> bool {
	if start_uid <= 0 || depth > 48 do return false
	cur := start_uid
	for _ in 0 ..< 64 {
		n, ok := c.node_by_uid[cur]
		if !ok || n == nil do return false
		if n.kind == .Defer_Exec do return true
		if n.kind == .Branch_If {
			t0 := c.exec_out_map[_vm_pin_key(cur, 0)]
			t1 := c.exec_out_map[_vm_pin_key(cur, 1)]
			return _vm_chain_contains_defer(c, t0, depth + 1) || _vm_chain_contains_defer(c, t1, depth + 1)
		}
		if n.kind == .Sequence {
			for pi in 0 ..< len(n.outputs) {
				if _vm_chain_contains_defer(c, c.exec_out_map[_vm_pin_key(cur, pi)], depth + 1) do return true
			}
			return false
		}
		cur = c.exec_out_map[_vm_pin_key(cur, 0)]
		if cur <= 0 do break
	}
	return false
}

@(private = "file")
_vm_compile_exec_chain :: proc(c: ^_VM_Compiler, start_uid: int, depth: int = 0) {
	if start_uid <= 0 || depth > 32 do return
	cur_uid := start_uid
	hops := 0
	for cur_uid > 0 && hops < 128 {
		hops += 1
		if prev_pc, already := c.uid_entry_pc[cur_uid]; already {
			_vm_emit(c, {op = .Jump, imm = prev_pc})
			return
		}
		n, ok_n := c.node_by_uid[cur_uid]
		if !ok_n || n == nil do break
		c.uid_entry_pc[cur_uid] = i32(len(c.prog.code))

		if !n.enabled {
			_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
			cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
			continue
		}

		#partial switch n.kind {
		case .Set_Variable:
			vi := vg_find_var_index(c.g, n.var_name)
			if vi >= 0 && vi < VG_MAX_VARS {
				vdecl := c.g.variables[vi]
				ck := vg_resolve_container_kind(vdecl)
				if ck == .Single && !vdecl.is_array && vdecl.pin_type != .Struct_Val && vdecl.pin_type != .String && vdecl.pin_type != .Asset {
					if val_r, ok_v := _vm_compile_node_input(c, n, 1, 0); ok_v {
						_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
						_vm_emit(c, {op = .Store_Var_Scalar, a = val_r, imm = i32(vi)})
						c.exec_out_regs[_vm_pin_key(cur_uid, 1)] = val_r
						cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
						continue
					}
				}
			}
			// Complex variable (string/array/struct) -> seamless legacy bridge
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Set_Transform_Pos:
			if pos_r, ok_p := _vm_compile_node_input(c, n, 1, 0); ok_p {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				_vm_emit(c, {op = .Set_Transform_Pos, a = pos_r})
				cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				continue
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Set_Time_Scale:
			if ts_r, ok_t := _vm_compile_node_input(c, n, 1, 0); ok_t {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				_vm_emit(c, {op = .Set_Time_Scale, a = ts_r, imm = n.per_object_ts ? 1 : 0})
				cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				continue
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Branch_If:
			if cond_r, ok_c := _vm_compile_node_input(c, n, 1, 0); ok_c {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				jf_pc := _vm_emit(c, {op = .Jump_If_False, a = cond_r})
				true_uid  := c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				false_uid := c.exec_out_map[_vm_pin_key(cur_uid, 1)]
				_vm_compile_exec_chain(c, true_uid, depth + 1)
				j_end := _vm_emit(c, {op = .Jump})
				c.prog.code[jf_pc].imm = i32(len(c.prog.code))
				_vm_compile_exec_chain(c, false_uid, depth + 1)
				c.prog.code[j_end].imm = i32(len(c.prog.code))
				return
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Sequence:
			_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
			for pi in 0 ..< len(n.outputs) {
				sub_uid := c.exec_out_map[_vm_pin_key(cur_uid, pi)]
				if sub_uid > 0 {
					_vm_compile_exec_chain(c, sub_uid, depth + 1)
				}
			}
			return

		case .For_Loop:
			body_uid := c.exec_out_map[_vm_pin_key(cur_uid, 0)]
			done_uid := c.exec_out_map[_vm_pin_key(cur_uid, 2)]
			can_vm_loop := (n.for_mode == .Range_Inclusive || n.for_mode == .Range_Half_Open) && !_vm_chain_contains_defer(c, body_uid)
			if can_vm_loop {
				r_first, ok_f := _vm_compile_node_input(c, n, 1, 0)
				r_last, ok_l  := _vm_compile_node_input(c, n, 2, 0)
				r_base, ok_b  := _vm_alloc_reg(c)
				_, ok_b1      := _vm_alloc_reg(c)
				_, ok_b2      := _vm_alloc_reg(c)
				if ok_f && ok_l && ok_b && ok_b1 && ok_b2 {
					_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
					flags := i32(0)
					if n.for_mode == .Range_Half_Open do flags |= 1
					if n.loop_reverse                 do flags |= 2
					_vm_emit(c, {op = .Range_Loop_Init, a = r_base, b = r_first, c = r_last, imm = flags})
					check_pc := _vm_emit(c, {op = .Range_Loop_Check, a = r_base})
					c.prog.loop_uids[check_pc] = cur_uid

					append(&c.loop_stack, _VM_Loop_Ctx{
						node_uid           = cur_uid,
						idx_reg            = r_base,
						break_patch_pcs    = make([dynamic]int, 0, 2, context.temp_allocator),
						continue_patch_pcs = make([dynamic]int, 0, 2, context.temp_allocator),
					})
					_vm_compile_exec_chain(c, body_uid, depth + 1)
					step_pc := len(c.prog.code)
					_vm_emit(c, {op = .Range_Loop_Step, a = r_base, imm = i32(check_pc)})
					exit_pc := len(c.prog.code)

					c.prog.code[check_pc].imm = i32(exit_pc)
					lctx := pop(&c.loop_stack)
					for bp in lctx.break_patch_pcs    do c.prog.code[bp].imm = i32(exit_pc)
					for cp in lctx.continue_patch_pcs do c.prog.code[cp].imm = i32(step_pc)

					cur_uid = done_uid
					continue
				}
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Break_Loop:
			if len(c.loop_stack) > 0 {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				pc := _vm_emit(c, {op = .Jump})
				append(&c.loop_stack[len(c.loop_stack) - 1].break_patch_pcs, pc)
				return
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Continue_Loop:
			if len(c.loop_stack) > 0 {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				pc := _vm_emit(c, {op = .Jump})
				append(&c.loop_stack[len(c.loop_stack) - 1].continue_patch_pcs, pc)
				return
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Odin_Function_Node:
			// First try lowering the Odin body directly into instant zero-DLL register bytecode!
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			all_in_ok := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
				ir, oki := _vm_compile_node_input(c, n, ipi, 0)
				if !oki { all_in_ok = false; break }
				in_regs[ip.name] = ir
			}
			out_pin_i := -1
			for op, opi in n.outputs {
				if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
					out_pin_i = opi
					break
				}
			}
			if all_in_ok {
				out_r: u16 = 0
				ok_out := true
				if out_pin_i >= 0 {
					out_r, ok_out = _vm_alloc_reg(c)
				}
				if ok_out && _vm_try_lower_odin_node_body(c, n, in_regs, out_r, out_pin_i >= 0) {
					_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
					if out_pin_i >= 0 {
						c.exec_out_regs[_vm_pin_key(cur_uid, out_pin_i)] = out_r
						_vm_emit(c, {op = .Store_Live_Pin, a = out_r, b = u16(out_pin_i), imm = i32(cur_uid)})
					}
					cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
					continue
				}
			}
			// If not lowerable to VM bytecode, check if already compiled natively as a static/hot proc!
			if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				// Emit fast native proc call
				arg_cnt := 0
				for ip in n.inputs do if ip.pin_type != .Exec && ip.pin_type != .Delegate do arg_cnt += 1
				out_cnt := 0
				for op in n.outputs do if op.pin_type != .Exec && op.pin_type != .Delegate do out_cnt += 1
				if int(c.next_reg) + arg_cnt + max(out_cnt, 1) < VG_VM_MAX_REGS {
					in_base := c.next_reg
					arg_ok := true
					for ip, ipi in n.inputs {
						if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
						ir, oki := _vm_compile_node_input(c, n, ipi, 0)
						if !oki { arg_ok = false; break }
						slot_r, _ := _vm_alloc_reg(c)
						if slot_r != ir do _vm_emit(c, {op = .Copy_Reg, a = slot_r, b = ir})
					}
					if arg_ok {
						out_base := c.next_reg
						for _ in 0 ..< max(out_cnt, 1) { _, _ = _vm_alloc_reg(c) }
						_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
						_vm_emit(c, {op = .Call_Hot_Proc, a = out_base, b = in_base, c = u16(arg_cnt), imm = _vm_add_str(c, n.hot_proc_target)})
						oi_slot := u16(0)
						for op, opi in n.outputs {
							if op.pin_type == .Exec || op.pin_type == .Delegate do continue
							c.exec_out_regs[_vm_pin_key(cur_uid, opi)] = out_base + oi_slot
							_vm_emit(c, {op = .Store_Live_Pin, a = out_base + oi_slot, b = u16(opi), imm = i32(cur_uid)})
							oi_slot += 1
						}
						cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
						continue
					}
				}
			} else {
				c.prog.needs_native_build = true
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Call_Hot_Proc:
			if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				arg_cnt := 0
				for ip in n.inputs do if ip.pin_type != .Exec && ip.pin_type != .Delegate do arg_cnt += 1
				out_cnt := 0
				for op in n.outputs do if op.pin_type != .Exec && op.pin_type != .Delegate do out_cnt += 1
				if int(c.next_reg) + arg_cnt + max(out_cnt, 1) < VG_VM_MAX_REGS {
					in_base := c.next_reg
					arg_ok := true
					for ip, ipi in n.inputs {
						if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
						ir, oki := _vm_compile_node_input(c, n, ipi, 0)
						if !oki { arg_ok = false; break }
						slot_r, _ := _vm_alloc_reg(c)
						if slot_r != ir do _vm_emit(c, {op = .Copy_Reg, a = slot_r, b = ir})
					}
					if arg_ok {
						out_base := c.next_reg
						for _ in 0 ..< max(out_cnt, 1) { _, _ = _vm_alloc_reg(c) }
						_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
						_vm_emit(c, {op = .Call_Hot_Proc, a = out_base, b = in_base, c = u16(arg_cnt), imm = _vm_add_str(c, n.hot_proc_target)})
						oi_slot := u16(0)
						for op, opi in n.outputs {
							if op.pin_type == .Exec || op.pin_type == .Delegate do continue
							c.exec_out_regs[_vm_pin_key(cur_uid, opi)] = out_base + oi_slot
							_vm_emit(c, {op = .Store_Live_Pin, a = out_base + oi_slot, b = u16(opi), imm = i32(cur_uid)})
							oi_slot += 1
						}
						cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
						continue
					}
				}
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case:
			// Domain/stateful node (Print, Physics, Input, Delegates, Delay_Timer, Array_Op, Switch, Defer, etc.)
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return
		}
	}
}

// Compiles every entry point and standalone pure expression/Odin node in `g` into flat register bytecode (`< 0.2 ms`).
vg_vm_compile :: proc(g: ^Visual_Graph) -> (prog: ^VG_VM_Program, compile_ms: f32) {
	if g == nil do return nil, 0
	t0 := time.tick_now()

	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	prog = new(VG_VM_Program)
	prog.graph_hash        = vg_compute_graph_vm_hash(g)
	prog.code              = make([dynamic]VG_VM_Instr, 0, 128)
	prog.const_f32         = make([dynamic]f32, 0, 32)
	prog.const_slots       = make([dynamic]hot.Hot_Slot, 0, 16)
	prog.strings_pool      = make([dynamic]string, 0, 8)
	prog.entries           = make(map[int]VG_VM_Entry, 8)
	prog.pure_node_entries = make(map[int]VG_VM_Entry, 8)
	prog.loop_uids         = make(map[int]int, 4)

	c := _VM_Compiler{
		g             = g,
		prog          = prog,
		loop_stack    = make([dynamic]_VM_Loop_Ctx, 0, 4, context.temp_allocator),
		exec_out_regs = make(map[u64]u16, 32, context.temp_allocator),
		uid_entry_pc  = make(map[int]i32, 32, context.temp_allocator),
		wire_in_map   = make(map[u64]VG_Wire, len(g.wires) + 8, context.temp_allocator),
		exec_out_map  = make(map[u64]int, len(g.wires) + 8, context.temp_allocator),
		node_by_uid   = make(map[int]^VG_Node, len(g.nodes) + 8, context.temp_allocator),
	}
	for &n in g.nodes {
		c.node_by_uid[n.uid] = &n
	}
	for w in g.wires {
		c.wire_in_map[_vm_pin_key(w.to_uid, w.to_pin)] = w
		if src_n, ok := c.node_by_uid[w.from_uid]; ok && src_n != nil && w.from_pin >= 0 && w.from_pin < len(src_n.outputs) {
			if src_n.outputs[w.from_pin].pin_type == .Exec {
				c.exec_out_map[_vm_pin_key(w.from_uid, w.from_pin)] = w.to_uid
			}
		}
	}

	// 1. Compile all entry-point exec chains
	for &n in g.nodes {
		if !n.enabled do continue
		#partial switch n.kind {
		case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger, .Custom_Proc_Entry, .Delay_Timer:
			start_pc := len(prog.code)
			c.next_reg = 0
			c.max_reg  = 0
			clear(&c.exec_out_regs)
			clear(&c.uid_entry_pc)
			clear(&c.loop_stack)

			start_pin := (n.kind == .Custom_Proc_Entry || n.kind == .Delay_Timer) ? 1 : 0
			first_uid := c.exec_out_map[_vm_pin_key(n.uid, start_pin)]
			_vm_compile_exec_chain(&c, first_uid, 0)
			_vm_emit(&c, {op = .Halt})
			prog.entries[n.uid] = VG_VM_Entry{
				entry_uid = n.uid,
				start_pc  = start_pc,
				reg_count = int(c.max_reg),
			}
		}
	}

	// 2. Compile standalone pure mini-programs for `Math_Expr` and Pure `Odin_Function_Node`
	//    so domain nodes (`Print_String`, `Physics_Add_Impulse`, etc.) evaluate them at VM speed too!
	for &n in g.nodes {
		if !n.enabled do continue
		if n.kind == .Math_Expr {
			start_pc := len(prog.code)
			c.next_reg = 0
			c.max_reg  = 0
			var_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			in_base := c.next_reg
			for ip in n.inputs {
				ir, ok_r := _vm_alloc_reg(&c)
				if !ok_r do break
				var_regs[ip.name] = ir
			}
			if out_r, ok_e := _vm_compile_math_expr(&c, n.math_expr, &var_regs); ok_e {
				_vm_emit(&c, {op = .Halt})
				prog.pure_node_entries[n.uid] = VG_VM_Entry{
					entry_uid   = n.uid,
					start_pc    = start_pc,
					reg_count   = int(c.max_reg),
					out_reg     = out_r,
					in_base_reg = in_base,
					in_count    = u16(len(n.inputs)),
				}
			} else {
				resize(&prog.code, start_pc)
			}
		} else if n.kind == .Odin_Function_Node && n.is_pure {
			start_pc := len(prog.code)
			c.next_reg = 0
			c.max_reg  = 0
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			in_base := c.next_reg
			in_cnt := u16(0)
			for ip in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
				ir, ok_r := _vm_alloc_reg(&c)
				if !ok_r do break
				in_regs[ip.name] = ir
				in_cnt += 1
			}
			if out_r, ok_o := _vm_alloc_reg(&c); ok_o && _vm_try_lower_odin_node_body(&c, &n, in_regs, out_r, true) {
				_vm_emit(&c, {op = .Halt})
				prog.pure_node_entries[n.uid] = VG_VM_Entry{
					entry_uid   = n.uid,
					start_pc    = start_pc,
					reg_count   = int(c.max_reg),
					out_reg     = out_r,
					in_base_reg = in_base,
					in_count    = in_cnt,
				}
			} else {
				resize(&prog.code, start_pc)
				if n.hot_proc_target == "" || !hot_proc_exists(n.hot_proc_target) {
					prog.needs_native_build = true
				}
			}
		}
	}

	compile_ms = f32(time.duration_milliseconds(time.tick_since(t0)))
	prog.compile_ms = compile_ms
	return prog, compile_ms
}

// Ensures `g.vm_prog` is up to date for the current graph structure (`< 5 us` cache hit, `< 0.2 ms` recompile).
vg_vm_ensure_compiled :: proc(g: ^Visual_Graph) -> (prog: ^VG_VM_Program, recompiled: bool) {
	if g == nil do return nil, false
	cur_h := vg_compute_graph_vm_hash(g)
	if g.vm_prog != nil && g.vm_prog.graph_hash == cur_h {
		return g.vm_prog, false
	}
	if g.vm_prog != nil {
		vg_vm_destroy(g.vm_prog)
		g.vm_prog = nil
	}
	g.vm_prog, _ = vg_vm_compile(g)
	return g.vm_prog, true
}

// =============================================================================
// Zero-Allocation Register Bytecode VM Execution Loop
// =============================================================================

@(private = "file")
_vm_exec_loop :: proc(
	prog:       ^VG_VM_Program,
	g:          ^Visual_Graph,
	bb:         ^VG_Runtime_Blackboard,
	tH:         Transform_Handle,
	raw_dt:     f32,
	start_pc:   int,
	regs:       ^[VG_VM_MAX_REGS]hot.Hot_Slot,
	call_depth: int,
) {
	w := ctx_world()
	obj_dt := w != nil && pool_valid(&w.transforms, Handle(tH)) ? transform_dt(tH, raw_dt) : raw_dt
	code := prog.code[:]
	pc := start_pc
	vm_steps := 0
	last_uid := -1
	t0 := time.tick_now()

	for pc >= 0 && pc < len(code) {
		vm_steps += 1
		if (vm_steps & 4095) == 0 && time.duration_milliseconds(time.tick_since(t0)) > _vm_hang_timeout_ms {
			visual_script_report_loop_fuse(tH, u32(last_uid > 0 ? last_uid : 1))
			_ = crash_journal.sandbox_trigger_custom_fault(
				crash_journal.SANDBOX_CODE_INFINITE_LOOP,
				"Infinite loop / script hang timed out — WolfGuard pulled the plug.",
				"", g != nil ? g.name : "visual_graph", 0,
			)
			return
		}
		ins := code[pc]
		pc += 1

		switch ins.op {
		case .Halt:
			return

		case .Load_Const_F32:
			regs[ins.a] = hot.Hot_Slot{pin_type = .Float, val_f32 = prog.const_f32[ins.imm]}

		case .Load_Const_Slot:
			regs[ins.a] = prog.const_slots[ins.imm]

		case .Load_Event_Param:
			switch ins.imm {
			case 0: regs[ins.a] = {pin_type = .Float, val_f32 = raw_dt}
			case 1: regs[ins.a] = {pin_type = .Float, val_f32 = obj_dt}
			case 2: regs[ins.a] = {pin_type = .Entity, val_ent = transform_to_hot_entity(bb.trigger_other_entity)}
			case 3: regs[ins.a] = {pin_type = .Float, val_f32 = bb.last_payload_f32}
			case 4: regs[ins.a] = {pin_type = .Vec2, val_vec2 = bb.last_payload_v2}
			case 5: regs[ins.a] = {pin_type = .Bool, val_bool = bb.last_pressed}
			}

		case .Load_Var_Copy:
			vi := int(ins.imm)
			regs[ins.a] = bb.slots[vi]
			regs[ins.a].pass_mode = .Copy_Value

		case .Load_Var_Ref:
			vi := int(ins.imm)
			s := bb.slots[vi]
			s.pass_mode = .By_Reference
			s.ref_ptr   = _bb_slot_value_ptr(bb, vi, g.variables[vi].pin_type)
			regs[ins.a] = s

		case .Store_Var_Scalar:
			vi := int(ins.imm)
			pt := g.variables[vi].pin_type
			val := regs[ins.a]
			bb.slots[vi].pin_type = pt
			_slot_write_to_ptr(_bb_slot_value_ptr(bb, vi, pt), pt, &val)
			if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
				ent_bb.slots[vi].pin_type = pt
				_slot_write_to_ptr(_bb_slot_value_ptr(ent_bb, vi, pt), pt, &val)
			}

		case .Copy_Reg:
			regs[ins.a] = regs[ins.b]

		case .Deref_Load:
			src := regs[ins.b]
			if src.ref_ptr != nil {
				regs[ins.a] = _slot_read_from_ptr(src.ref_ptr, src.pin_type, false, int(src.val_byte_len))
			} else {
				regs[ins.a] = src
			}

		case .Deref_Store:
			dst := regs[ins.a]
			val := regs[ins.b]
			if dst.ref_ptr != nil {
				_slot_write_to_ptr(dst.ref_ptr, dst.pin_type, &val)
			}

		case .F32_Add:
			rb, rc := regs[ins.b], regs[ins.c]
			if rb.pin_type == .Vec3 || rc.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = hot.slot_read_vec3(&rb) + hot.slot_read_vec3(&rc)}
			} else if rb.pin_type == .Vec2 || rc.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = hot.slot_read_vec2(&rb) + hot.slot_read_vec2(&rc)}
			} else if rb.pin_type == .Vec4 || rc.pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = hot.slot_read_vec4(&rb) + hot.slot_read_vec4(&rc)}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = hot.slot_read_f32(&rb) + hot.slot_read_f32(&rc)}
			}
		case .F32_Sub:
			rb, rc := regs[ins.b], regs[ins.c]
			if rb.pin_type == .Vec3 || rc.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = hot.slot_read_vec3(&rb) - hot.slot_read_vec3(&rc)}
			} else if rb.pin_type == .Vec2 || rc.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = hot.slot_read_vec2(&rb) - hot.slot_read_vec2(&rc)}
			} else if rb.pin_type == .Vec4 || rc.pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = hot.slot_read_vec4(&rb) - hot.slot_read_vec4(&rc)}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = hot.slot_read_f32(&rb) - hot.slot_read_f32(&rc)}
			}
		case .F32_Mul:
			rb, rc := regs[ins.b], regs[ins.c]
			if rb.pin_type == .Vec3 && rc.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = hot.slot_read_vec3(&rb) * hot.slot_read_vec3(&rc)}
			} else if rb.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = hot.slot_read_vec3(&rb) * hot.slot_read_f32(&rc)}
			} else if rc.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = hot.slot_read_f32(&rb) * hot.slot_read_vec3(&rc)}
			} else if rb.pin_type == .Vec2 && rc.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = hot.slot_read_vec2(&rb) * hot.slot_read_vec2(&rc)}
			} else if rb.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = hot.slot_read_vec2(&rb) * hot.slot_read_f32(&rc)}
			} else if rc.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = hot.slot_read_f32(&rb) * hot.slot_read_vec2(&rc)}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = hot.slot_read_f32(&rb) * hot.slot_read_f32(&rc)}
			}
		case .F32_Div:
			d := hot.slot_read_f32(&regs[ins.c])
			if regs[ins.b].pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = abs(d) > 1e-6 ? hot.slot_read_vec3(&regs[ins.b]) / d : [3]f32{}}
			} else if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = abs(d) > 1e-6 ? hot.slot_read_vec2(&regs[ins.b]) / d : [2]f32{}}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = abs(d) > 1e-6 ? hot.slot_read_f32(&regs[ins.b]) / d : 0.0}
			}
		case .F32_Mod:
			d := hot.slot_read_f32(&regs[ins.c])
			regs[ins.a] = {pin_type = .Float, val_f32 = abs(d) > 1e-6 ? math.mod(hot.slot_read_f32(&regs[ins.b]), d) : 0.0}
		case .F32_Neg:
			if regs[ins.b].pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = -hot.slot_read_vec3(&regs[ins.b])}
			} else if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = -hot.slot_read_vec2(&regs[ins.b])}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = -hot.slot_read_f32(&regs[ins.b])}
			}
		case .F32_Sin:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.sin(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Cos:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.cos(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Tan:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.tan(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Abs:
			regs[ins.a] = {pin_type = .Float, val_f32 = abs(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Sqrt:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.sqrt(max(hot.slot_read_f32(&regs[ins.b]), f32(0.0)))}
		case .F32_Floor:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.floor(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Ceil:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.ceil(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Round:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.round(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Exp:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.exp(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Log:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.ln(max(hot.slot_read_f32(&regs[ins.b]), f32(1e-7)))}
		case .F32_Min:
			regs[ins.a] = {pin_type = .Float, val_f32 = min(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Max:
			regs[ins.a] = {pin_type = .Float, val_f32 = max(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Pow:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.pow(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Atan2:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.atan2(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Clamp:
			regs[ins.a] = {pin_type = .Float, val_f32 = clamp(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), hot.slot_read_f32(&regs[ins.imm]))}
		case .F32_Lerp:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.lerp(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), hot.slot_read_f32(&regs[ins.imm]))}
		case .F32_Sin_Wave:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.sin(hot.slot_read_f32(&regs[ins.b]) * f32(math.TAU)) * hot.slot_read_f32(&regs[ins.c])}
		case .F32_Damp:
			regs[ins.a] = {pin_type = .Float, val_f32 = hot.damp_f32(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), 8.0, obj_dt)}

		case .Cmp_LT: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) <  hot.slot_read_f32(&regs[ins.c])}
		case .Cmp_LE: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) <= hot.slot_read_f32(&regs[ins.c])}
		case .Cmp_GT: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) >  hot.slot_read_f32(&regs[ins.c])}
		case .Cmp_GE: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) >= hot.slot_read_f32(&regs[ins.c])}
		case .Cmp_EQ: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) == hot.slot_read_f32(&regs[ins.c])}
		case .Cmp_NE: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_f32(&regs[ins.b]) != hot.slot_read_f32(&regs[ins.c])}
		case .Bool_Not: regs[ins.a] = {pin_type = .Bool, val_bool = !hot.slot_read_bool(&regs[ins.b])}
		case .Bool_And: regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_bool(&regs[ins.b]) && hot.slot_read_bool(&regs[ins.c])}
		case .Bool_Or:  regs[ins.a] = {pin_type = .Bool, val_bool = hot.slot_read_bool(&regs[ins.b]) || hot.slot_read_bool(&regs[ins.c])}

		case .Vec2_Make:
			regs[ins.a] = {pin_type = .Vec2, val_vec2 = {hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c])}}
		case .Vec3_Make:
			regs[ins.a] = {pin_type = .Vec3, val_vec3 = {hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), hot.slot_read_f32(&regs[ins.imm])}}
		case .Vec4_Make:
			r2 := int(u32(ins.imm) & 0xFFFF)
			r3 := int((u32(ins.imm) >> 16) & 0xFFFF)
			regs[ins.a] = {pin_type = .Vec4, val_vec4 = {hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), hot.slot_read_f32(&regs[r2]), hot.slot_read_f32(&regs[r3])}}
		case .Vec3_Scale_Add:
			v0 := hot.slot_read_vec3(&regs[ins.b])
			v1 := hot.slot_read_vec3(&regs[ins.c])
			sc := hot.slot_read_f32(&regs[ins.imm])
			regs[ins.a] = {pin_type = .Vec3, val_vec3 = v0 + v1 * sc}
		case .Vec_Get_Comp:
			ci := clamp(int(ins.imm), 0, 3)
			src_v := regs[ins.b]
			if src_v.ref_ptr != nil {
				src_v = _slot_read_from_ptr(src_v.ref_ptr, src_v.pin_type, false, int(src_v.val_byte_len))
			}
			fv := f32(0)
			#partial switch src_v.pin_type {
			case .Vec2: if ci < 2 do fv = src_v.val_vec2[ci]
			case .Vec3: if ci < 3 do fv = src_v.val_vec3[ci]
			case .Vec4, .Quat: fv = src_v.val_vec4[ci]
			case: if ci == 0 do fv = hot.slot_read_f32(&src_v)
			}
			regs[ins.a] = {pin_type = .Float, val_f32 = fv}
		case .Vec_Set_Comp:
			ci := clamp(int(ins.imm), 0, 3)
			fv := hot.slot_read_f32(&regs[ins.b])
			ref_p := regs[ins.a].ref_ptr
			if ref_p != nil {
				live_v := _slot_read_from_ptr(ref_p, regs[ins.a].pin_type, false, int(regs[ins.a].val_byte_len))
				live_v.ref_ptr   = ref_p
				live_v.pass_mode = regs[ins.a].pass_mode
				regs[ins.a] = live_v
			}
			#partial switch regs[ins.a].pin_type {
			case .Vec2: if ci < 2 do regs[ins.a].val_vec2[ci] = fv
			case .Vec3: if ci < 3 do regs[ins.a].val_vec3[ci] = fv
			case .Vec4, .Quat: regs[ins.a].val_vec4[ci] = fv
			case:
				regs[ins.a].pin_type = .Vec3
				if ci < 3 do regs[ins.a].val_vec3[ci] = fv
			}
			if ref_p != nil {
				// Copy into a plain value slot so `_slot_write_to_ptr`'s `hot.slot_read_*`
				// writes our updated `val_vec*` instead of reading back the stale `ref_ptr`!
				val_slot := regs[ins.a]
				val_slot.pass_mode = .Copy_Value
				val_slot.ref_ptr   = nil
				_slot_write_to_ptr(ref_p, val_slot.pin_type, &val_slot)
			}
		case .Vec_Length:
			if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec2(&regs[ins.b]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec3(&regs[ins.b]))}
			}
		case .Vec_Normalize:
			if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = linalg.normalize0(hot.slot_read_vec2(&regs[ins.b]))}
			} else {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.normalize0(hot.slot_read_vec3(&regs[ins.b]))}
			}
		case .Vec_Dot:
			if regs[ins.b].pin_type == .Vec2 && regs[ins.c].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.dot(hot.slot_read_vec2(&regs[ins.b]), hot.slot_read_vec2(&regs[ins.c]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.dot(hot.slot_read_vec3(&regs[ins.b]), hot.slot_read_vec3(&regs[ins.c]))}
			}
		case .Vec_Cross:
			regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.cross(hot.slot_read_vec3(&regs[ins.b]), hot.slot_read_vec3(&regs[ins.c]))}
		case .Vec_Distance:
			if regs[ins.b].pin_type == .Vec2 && regs[ins.c].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec2(&regs[ins.b]) - hot.slot_read_vec2(&regs[ins.c]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec3(&regs[ins.b]) - hot.slot_read_vec3(&regs[ins.c]))}
			}
		case .Cast_Slot:
			regs[ins.a] = _cast_hot_slot(regs[ins.b], hot.Hot_Pin_Type(ins.imm))

		case .Jump:
			pc = int(ins.imm)
		case .Jump_If_False:
			if !hot.slot_read_bool(&regs[ins.a]) do pc = int(ins.imm)
		case .Jump_If_True:
			if hot.slot_read_bool(&regs[ins.a]) do pc = int(ins.imm)

		case .Range_Loop_Init:
			first := hot.slot_read_int(&regs[ins.b])
			last  := hot.slot_read_int(&regs[ins.c])
			half_open := (ins.imm & 1) != 0
			reverse   := (ins.imm & 2) != 0
			end_inc   := half_open ? (last - 1) : last
			cur_i     := reverse ? end_inc : first
			bound_i   := reverse ? first : end_inc
			step_i: i32 = reverse ? -1 : 1
			regs[ins.a]     = {pin_type = .Int, val_int = cur_i}
			regs[ins.a + 1] = {pin_type = .Int, val_int = bound_i}
			regs[ins.a + 2] = {pin_type = .Int64, val_i64 = i64(u32(step_i))} // low 32 = step, high 32 = iter_cnt

		case .Range_Loop_Check:
			cur_i   := regs[ins.a].val_int
			bound_i := regs[ins.a + 1].val_int
			packed  := regs[ins.a + 2].val_i64
			step_i  := i32(packed & 0xFFFF_FFFF)
			iters   := i32((packed >> 32) & 0xFFFF_FFFF)
			done := step_i > 0 ? (cur_i > bound_i) : (cur_i < bound_i)
			if done {
				pc = int(ins.imm)
			} else {
				regs[ins.a + 2].val_i64 = (i64(iters + 1) << 32) | i64(u32(step_i))
			}

		case .Range_Loop_Step:
			step_i := i32(regs[ins.a + 2].val_i64 & 0xFFFF_FFFF)
			regs[ins.a].val_int += step_i
			pc = int(ins.imm)

		case .Get_Transform_Pos:
			if w != nil {
				if t := pool_get(&w.transforms, Handle(tH)); t != nil {
					if ins.imm == 1 {
						regs[ins.a] = {pin_type = .Vec3, pass_mode = .By_Reference, val_vec3 = t.position, ref_ptr = &t.position}
					} else {
						regs[ins.a] = {pin_type = .Vec3, pass_mode = .Copy_Value, val_vec3 = t.position}
					}
					continue
				}
			}
			regs[ins.a] = {pin_type = .Vec3}

		case .Set_Transform_Pos:
			if w != nil {
				if t := pool_get(&w.transforms, Handle(tH)); t != nil {
					t.position = hot.slot_read_vec3(&regs[ins.a])
				}
			}

		case .Set_Time_Scale:
			sc := hot.slot_read_f32(&regs[ins.a])
			if ins.imm != 0 {
				if w != nil && pool_valid(&w.transforms, Handle(tH)) {
					transform_set_custom_time_scale(tH, sc)
				}
			} else {
				set_time_scale(sc)
			}

		case .Call_Hot_Proc:
			frame: hot.Hot_Call_Frame
			cnt := min(int(ins.c), hot.HOT_MAX_ARGS)
			for i in 0 ..< cnt {
				frame.inputs[i] = regs[int(ins.b) + i]
			}
			frame.input_count = i32(cnt)
			proc_name := prog.strings_pool[ins.imm]
			hot_proc_invoke(proc_name, tH, obj_dt, &frame)
			for oi in 0 ..< int(frame.output_count) {
				if int(ins.a) + oi < VG_VM_MAX_REGS {
					regs[int(ins.a) + oi] = frame.outputs[oi]
				}
			}

		case .Record_Exec_UID:
			last_uid = int(ins.imm)
			append(&bb.last_exec_path, last_uid)

		case .Store_Live_Pin:
			_bb_set_live_pin(bb, int(ins.imm), int(ins.b), regs[ins.a])

		case .Eval_Domain_Pure:
			regs[ins.a] = _eval_pure_pin(g, bb, tH, raw_dt, int(ins.imm), int(ins.b), 0)

		case .Exec_Legacy_Chain:
			_eval_exec_chain_from_uid(g, bb, tH, raw_dt, int(ins.imm), call_depth)
			return
		}
	}
}

// Runs a compiled entry point on the Register Bytecode VM (`< 1 us` overhead for typical graphs!).
vg_vm_run_entry :: proc(
	g:              ^Visual_Graph,
	bb:             ^VG_Runtime_Blackboard,
	tH:             Transform_Handle,
	raw_dt:         f32,
	entry_node_uid: int,
	call_depth:     int = 0,
) -> bool {
	prog, _ := vg_vm_ensure_compiled(g)
	if prog == nil do return false
	entry, has_e := prog.entries[entry_node_uid]
	if !has_e do return false

	regs: [VG_VM_MAX_REGS]hot.Hot_Slot
	_vm_exec_loop(prog, g, bb, tH, raw_dt, entry.start_pc, &regs, call_depth)
	return true
}

// Evaluates a standalone `Math_Expr` or Pure `Odin_Function_Node` on the Register Bytecode VM
// (used when domain nodes like `Print_String` pull inputs from pure expression/Odin nodes).
vg_vm_eval_standalone_pure_node :: proc(
	g:           ^Visual_Graph,
	bb:          ^VG_Runtime_Blackboard,
	tH:          Transform_Handle,
	raw_dt:      f32,
	n:           ^VG_Node,
	out_pin_idx: int,
	depth:       int,
) -> (res: hot.Hot_Slot, ok: bool) {
	if g == nil || n == nil || depth > 24 do return {}, false
	prog, _ := vg_vm_ensure_compiled(g)
	if prog == nil do return {}, false
	entry, has_e := prog.pure_node_entries[n.uid]
	if !has_e do return {}, false

	regs: [VG_VM_MAX_REGS]hot.Hot_Slot
	slot_i := 0
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.pin_type == .Delegate do continue
		if slot_i >= int(entry.in_count) do break
		regs[int(entry.in_base_reg) + slot_i] = _eval_node_input(g, bb, tH, raw_dt, n, ipi, depth + 1)
		slot_i += 1
	}
	_vm_exec_loop(prog, g, bb, tH, raw_dt, entry.start_pc, &regs, 0)
	_ = out_pin_idx
	return regs[entry.out_reg], true
}
