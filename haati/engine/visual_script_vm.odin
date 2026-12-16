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
import gfx "gfx"
import hot "hot_api"

VG_VM_MAX_REGS         :: 256
VG_VM_MAX_CALL_DEPTH   :: 12
VG_VM_MAX_EXEC_PATH    :: 4096
VG_VM_MAX_ENTRY_INSTRS :: 4096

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
	Load_Const_Str,    // regs[a] = Hot_Slot{pin_type=Hot_Pin_Type(b), string from strings_pool[imm]}
	Load_Event_Param,  // imm: 0=raw_dt, 1=obj_dt, 2=trigger_other, 3=payload_f32, 4=payload_v2, 5=pressed
	Load_Var_Copy,     // regs[a] = bb.slots[imm]
	Load_Var_Ref,      // regs[a] = ref slot to bb.slots[imm]
	Store_Var_Scalar,  // bb.slots[imm] = regs[a] (syncs entity bb)
	Copy_Reg,          // regs[a] = regs[b]
	Deref_Load,        // regs[a] = *regs[b].ref_ptr
	Deref_Store,       // *regs[a].ref_ptr = regs[b]

	// Fast Scalar f32 ALU & Typed Numeric (Int/Int64/Float/Vec) ALU
	F32_Add,
	F32_Sub,
	F32_Mul,
	F32_Div,
	F32_Mod,
	F32_Neg,
	Num_Add,
	Num_Sub,
	Num_Mul,
	Num_Div,
	Num_Mod,
	Num_Neg,
	F32_Sin,
	F32_Cos,
	F32_Tan,
	F32_Asin,
	F32_Acos,
	F32_Atan,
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
	Range_Loop_Pop,    // b/c=loop_uid (lo/hi 16); pops vm_loop_stack & clears mirrored bb.loop_indices on Break_Loop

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
	out_count:       u16, // Number of data outputs lowered starting at `out_reg`
	in_base_reg:     u16, // For standalone pure node evaluation
	in_count:        u16,
	loop_node_uid:   int,
}

VG_VM_Program :: struct {
	graph_hash:         u64,
	compile_ms:         f32,
	needs_native_build: bool,
	verified:           bool,
	exec_depth:         int, // Active re-entrant `_vm_exec_loop` frames executing on this program
	code:               [dynamic]VG_VM_Instr,
	const_f32:          [dynamic]f32,
	const_slots:        [dynamic]hot.Hot_Slot,
	strings_pool:       [dynamic]string,
	cstrings_pool:      [dynamic]cstring,
	entries:            map[int]VG_VM_Entry,
	pure_node_entries:  map[int]VG_VM_Entry,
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
	for cs in prog.cstrings_pool do delete(cs)
	delete(prog.cstrings_pool)
	delete(prog.entries)
	delete(prog.pure_node_entries)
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
	case "sin", "cos", "tan", "asin", "acos", "atan", "abs", "sqrt", "floor", "ceil", "round",
	     "exp", "log", "ln", "min", "max", "pow", "atan2", "clamp", "lerp",
	     "length", "normalize", "normalize0", "dot", "cross", "distance",
	     "PI", "TAU", "E", "dt", "true", "false", "nil", "f32", "f64", "i32", "i64", "int", "math":
		return true
	}
	return false
}

// Extracts ordered unique free variable identifiers from an inline expression
// (e.g. `"clamp(x * 2.0 + sin(t), 0, 1)"` -> `{"x", "t"}`, `"name == \"hero\""` -> `{"name"}`).
vg_math_expr_extract_vars :: proc(expr: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	if strings.trim_space(expr) == "" do return out[:]

	seen := make(map[string]bool, 8, context.temp_allocator)
	n := len(expr)
	i := 0
	for i < n {
		ch := expr[i]
		// Skip double-quoted string literals (`"hero"`) so words inside quotes never become pins!
		if ch == '"' {
			i += 1
			for i < n {
				if expr[i] == '\\' && i + 1 < n {
					i += 2
					continue
				}
				if expr[i] == '"' {
					i += 1
					break
				}
				i += 1
			}
			continue
		}
		// Skip full numeric tokens (including scientific notation like `1e-5`, `2.5E+3`) so `e`/`E` is never extracted as a variable!
		if (ch >= '0' && ch <= '9') || (ch == '.' && i + 1 < n && expr[i + 1] >= '0' && expr[i + 1] <= '9') {
			i += 1
			for i < n && ((expr[i] >= '0' && expr[i] <= '9') || expr[i] == '.') do i += 1
			if i < n && (expr[i] == 'e' || expr[i] == 'E') {
				e_next := i + 1
				if e_next < n && (expr[e_next] == '+' || expr[e_next] == '-') do e_next += 1
				if e_next < n && expr[e_next] >= '0' && expr[e_next] <= '9' {
					i = e_next + 1
					for i < n && expr[i] >= '0' && expr[i] <= '9' do i += 1
				}
			}
			continue
		}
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

// Returns true when the top-level result of `expr` is a boolean condition
// (comparisons `==`, `!=`, `<`, `<=`, `>`, `>=`, logical `&&`, `||`, leading `!`, or `true`/`false`).
vg_math_expr_is_boolean_expr :: proc(expr: string) -> bool {
	tr := strings.trim_space(expr)
	if tr == "" do return false
	if tr == "true" || tr == "false" do return true

	toks := _lex_math_expr(tr, context.temp_allocator)
	// Strip outer balanced parentheses (`(a == b)` -> `a == b`)
	lo := 0
	hi := len(toks)
	if hi > 0 && toks[hi - 1].kind == .EOF do hi -= 1
	for hi - lo >= 2 && toks[lo].kind == .LParen && toks[hi - 1].kind == .RParen {
		depth := 0
		wraps_all := true
		for k in lo ..< hi {
			if toks[k].kind == .LParen do depth += 1
			else if toks[k].kind == .RParen {
				depth -= 1
				if depth == 0 && k < hi - 1 {
					wraps_all = false
					break
				}
			}
		}
		if !wraps_all do break
		lo += 1
		hi -= 1
	}
	if lo >= hi do return false

	// Ternary (`cond ? a : b`) returns the branch value type, not necessarily bool
	depth := 0
	has_top_ternary := false
	has_top_bool_op := false
	for k in lo ..< hi {
		tk := toks[k].kind
		if tk == .LParen {
			depth += 1
		} else if tk == .RParen {
			if depth > 0 do depth -= 1
		} else if depth == 0 {
			#partial switch tk {
			case .Question:
				has_top_ternary = true
			case .EQ, .NE, .LT, .LE, .GT, .GE, .And, .Or:
				has_top_bool_op = true
			}
		}
	}
	if has_top_ternary do return false
	if has_top_bool_op do return true
	if toks[lo].kind == .Not do return true
	return false
}

// Infers a sensible default pin type for an unwired `Math_Expr` variable from how it is used in `expr`.
@(private = "file")
_infer_math_expr_unwired_var_type :: proc(toks: []_Expr_Tok, name: string) -> hot.Hot_Pin_Type {
	for ti in 0 ..< len(toks) {
		if toks[ti].kind != .Ident || toks[ti].text != name do continue
		// Unary `!flag` -> Bool
		if ti > 0 && toks[ti - 1].kind == .Not do return .Bool
		// Look at immediate neighbor `==` / `!=` operand (`c == nil`, `name == "hero"`, `flag == true`)
		if ti + 2 < len(toks) && (toks[ti + 1].kind == .EQ || toks[ti + 1].kind == .NE) {
			rhs := toks[ti + 2]
			if rhs.kind == .String_Lit do return .String
			if rhs.kind == .Ident && rhs.text == "nil" do return .Raw_Ptr
			if rhs.kind == .Ident && (rhs.text == "true" || rhs.text == "false") do return .Bool
		}
		if ti >= 2 && (toks[ti - 1].kind == .EQ || toks[ti - 1].kind == .NE) {
			lhs := toks[ti - 2]
			if lhs.kind == .String_Lit do return .String
			if lhs.kind == .Ident && lhs.text == "nil" do return .Raw_Ptr
			if lhs.kind == .Ident && (lhs.text == "true" || lhs.text == "false") do return .Bool
		}
		// Standalone boolean operand of `&&` / `||` (`ready && alive`) -> Bool
		prev_k := ti > 0 ? toks[ti - 1].kind : .EOF
		next_k := ti + 1 < len(toks) ? toks[ti + 1].kind : .EOF
		prev_bool_boundary := prev_k == .EOF || prev_k == .LParen || prev_k == .And || prev_k == .Or || prev_k == .Not
		next_bool_boundary := next_k == .EOF || next_k == .RParen || next_k == .And || next_k == .Or
		if prev_bool_boundary && next_bool_boundary && (prev_k == .And || prev_k == .Or || next_k == .And || next_k == .Or) {
			return .Bool
		}
	}
	return .Float
}

// Translates an Odin inline expression into a readable plain-English summary for beginner-friendly tooltips.
vg_math_expr_describe_plain_english :: proc(expr: string, allocator := context.temp_allocator) -> string {
	tr := strings.trim_space(expr)
	if tr == "" do return strings.clone("Empty expression (evaluates to 0)", allocator)
	toks := _lex_math_expr(tr, context.temp_allocator)
	sb := strings.builder_make(0, len(tr) * 2 + 32, context.temp_allocator)
	is_bool := vg_math_expr_is_boolean_expr(tr)
	strings.write_string(&sb, "True when " if is_bool else "Calculates ")
	for t, ti in toks {
		if t.kind == .EOF do break
		need_sp := ti > 0 && t.kind != .RParen && t.kind != .Comma && t.kind != .Dot &&
		           toks[ti - 1].kind != .LParen && toks[ti - 1].kind != .Dot &&
		           !(toks[ti - 1].kind == .Ident && t.kind == .LParen)
		if need_sp do strings.write_byte(&sb, ' ')
		#partial switch t.kind {
		case .Number:     strings.write_string(&sb, t.text)
		case .String_Lit:
			strings.write_byte(&sb, '"')
			strings.write_string(&sb, t.text)
			strings.write_byte(&sb, '"')
		case .Ident:
			if t.text == "nil" {
				strings.write_string(&sb, "empty (nil)")
			} else {
				strings.write_string(&sb, t.text)
			}
		case .EQ:       strings.write_string(&sb, "equals")
		case .NE:       strings.write_string(&sb, "does not equal")
		case .LT:       strings.write_string(&sb, "is less than")
		case .LE:       strings.write_string(&sb, "is at most")
		case .GT:       strings.write_string(&sb, "is greater than")
		case .GE:       strings.write_string(&sb, "is at least")
		case .And:      strings.write_string(&sb, "AND")
		case .Or:       strings.write_string(&sb, "OR")
		case .Not:      strings.write_string(&sb, "NOT")
		case .Plus:     strings.write_string(&sb, "plus")
		case .Minus:    strings.write_string(&sb, "minus")
		case .Star:     strings.write_string(&sb, "times")
		case .Slash:    strings.write_string(&sb, "divided by")
		case .Percent:  strings.write_string(&sb, "modulo")
		case .Question: strings.write_string(&sb, "then")
		case .Colon:    strings.write_string(&sb, "else")
		case .LParen:   strings.write_byte(&sb, '(')
		case .RParen:   strings.write_byte(&sb, ')')
		case .Comma:    strings.write_string(&sb, ", ")
		case .Dot:      strings.write_byte(&sb, '.')
		case .Invalid:  strings.write_byte(&sb, '?')
		}
	}
	return strings.clone(strings.to_string(sb), allocator)
}

// Detects common beginner mistakes inside an expression (`if a = b or a = c`, `not ready and x = 1`)
// WITHOUT silently inventing a non-Odin dialect — returns an actionable hint plus a 1-click valid Odin fix.
vg_math_expr_lint_beginner_syntax :: proc(
	expr:      string,
	allocator := context.temp_allocator,
) -> (has_hint: bool, hint_msg: string, fixed_expr: string) {
	tr := strings.trim_space(expr)
	if tr == "" do return false, "", ""

	found_if  := false
	found_eq  := false
	found_and := false
	found_or  := false
	found_not := false

	sb := strings.builder_make(0, len(tr) + 16, context.temp_allocator)
	n := len(tr)
	i := 0
	// Strip leading `if ` keyword if typed inside an Expression node
	if n >= 3 && strings.equal_fold(tr[:2], "if") && (tr[2] == ' ' || tr[2] == '\t' || tr[2] == '(') {
		found_if = true
		i = 2
		for i < n && (tr[i] == ' ' || tr[i] == '\t') do i += 1
	}

	for i < n {
		ch := tr[i]
		// Preserve string literals verbatim
		if ch == '"' {
			strings.write_byte(&sb, ch)
			i += 1
			for i < n {
				c2 := tr[i]
				strings.write_byte(&sb, c2)
				i += 1
				if c2 == '\\' && i < n {
					strings.write_byte(&sb, tr[i])
					i += 1
					continue
				}
				if c2 == '"' do break
			}
			continue
		}
		// Single `=` (not `==`, `!=`, `<=`, `>=`, `:=`, `+=`, `-=`, `*=`, `/=`)
		if ch == '=' {
			prev: byte = i > 0 ? tr[i - 1] : 0
			nxt:  byte = i + 1 < n ? tr[i + 1] : 0
			if nxt == '=' {
				strings.write_string(&sb, "==")
				i += 2
				continue
			}
			if prev != '!' && prev != '<' && prev != '>' && prev != ':' && prev != '+' && prev != '-' && prev != '*' && prev != '/' {
				found_eq = true
				strings.write_string(&sb, "==")
				i += 1
				continue
			}
		}
		// Word logical operators `and`, `or`, `not` (only when preceded/followed by non-ident chars and not `.field`)
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' {
			s := i
			i += 1
			for i < n && ((tr[i] >= 'a' && tr[i] <= 'z') || (tr[i] >= 'A' && tr[i] <= 'Z') || (tr[i] >= '0' && tr[i] <= '9') || tr[i] == '_') {
				i += 1
			}
			w := tr[s:i]
			after_dot := s > 0 && tr[s - 1] == '.'
			if !after_dot && strings.equal_fold(w, "and") {
				found_and = true
				strings.write_string(&sb, "&&")
			} else if !after_dot && strings.equal_fold(w, "or") {
				found_or = true
				strings.write_string(&sb, "||")
			} else if !after_dot && strings.equal_fold(w, "not") {
				found_not = true
				strings.write_byte(&sb, '!')
				for i < n && (tr[i] == ' ' || tr[i] == '\t') do i += 1
			} else {
				strings.write_string(&sb, w)
			}
			continue
		}
		strings.write_byte(&sb, ch)
		i += 1
	}

	if !found_if && !found_eq && !found_and && !found_or && !found_not {
		return false, "", ""
	}
	reasons := make([dynamic]string, 0, 5, context.temp_allocator)
	if found_if  do append(&reasons, "wire bool output to Branch (no leading `if`)")
	if found_eq  do append(&reasons, "`==` compares equality (`=` assigns)")
	if found_and do append(&reasons, "`&&` means AND")
	if found_or  do append(&reasons, "`||` means OR")
	if found_not do append(&reasons, "`!` means NOT")

	msg := strings.concatenate({"Odin syntax: ", strings.join(reasons[:], ", ", context.temp_allocator)}, allocator)
	fix := strings.clone(strings.trim_space(strings.to_string(sb)), allocator)
	return true, msg, fix
}

// Synchronizes `Math_Expr` node input pins to match free identifiers in `n.math_expr`,
// adopts connected upstream wildcard pin types automatically, and switches output `result`
// to `.Bool` whenever the expression is a comparison or boolean condition!
vg_sync_math_expr_pins :: proc(g: ^Visual_Graph, n: ^VG_Node) {
	if n == nil || n.kind != .Math_Expr do return

	vars := vg_math_expr_extract_vars(n.math_expr, context.temp_allocator)
	toks := _lex_math_expr(n.math_expr, context.temp_allocator)

	// Remember old pin defaults, types, and wire mapping by pin name
	_Saved_Pin :: struct {
		pin_type:         hot.Hot_Pin_Type,
		custom_type_name: string,
		default_f32:      f32,
		default_f64:      f64,
		default_int:      i32,
		default_i64:      i64,
		default_u64:      u64,
		default_bool:     bool,
		default_str:      string,
		default_vec3:     [3]f32,
	}
	old_pins := make(map[string]_Saved_Pin, len(n.inputs) + 2, context.temp_allocator)
	old_names := make([]string, len(n.inputs), context.temp_allocator)
	for p, pi in n.inputs {
		nm := strings.clone(p.name, context.temp_allocator)
		old_names[pi] = nm
		old_pins[nm] = _Saved_Pin{
			pin_type         = p.pin_type,
			custom_type_name = p.custom_type_name != "" ? strings.clone(p.custom_type_name, context.temp_allocator) : "",
			default_f32      = p.default_f32,
			default_f64      = p.default_f64,
			default_int      = p.default_int,
			default_i64      = p.default_i64,
			default_u64      = p.default_u64,
			default_bool     = p.default_bool,
			default_str      = p.default_str != "" ? strings.clone(p.default_str, context.temp_allocator) : "",
			default_vec3     = p.default_vec3,
		}
	}

	new_idx_by_name := make(map[string]int, len(vars) + 2, context.temp_allocator)
	for v, vi in vars {
		new_idx_by_name[v] = vi
	}

	// Remap incoming wires by pin name & record each connected upstream output pin's type (wildcard adoption!)
	wired_src_pin := make(map[int]VG_Pin_Def, len(vars) + 2, context.temp_allocator)
	if g != nil {
		for wi := len(g.wires) - 1; wi >= 0; wi -= 1 {
			w := &g.wires[wi]
			if w.to_uid != n.uid do continue
			if w.to_pin >= 0 && w.to_pin < len(old_names) {
				old_nm := old_names[w.to_pin]
				if new_pi, ok := new_idx_by_name[old_nm]; ok {
					w.to_pin = new_pi
					if sn := vg_find_node(g, w.from_uid); sn != nil && w.from_pin >= 0 && w.from_pin < len(sn.outputs) {
						wired_src_pin[new_pi] = sn.outputs[w.from_pin]
					}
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
	for v, vi in vars {
		sv, had_old := old_pins[v]
		in_pt: hot.Hot_Pin_Type = _infer_math_expr_unwired_var_type(toks, v)
		in_ct := ""
		if src_p, is_wired := wired_src_pin[vi]; is_wired {
			in_pt = src_p.pin_type
			in_ct = src_p.custom_type_name
		} else if had_old && in_pt == .Float && sv.pin_type != .Float && sv.pin_type != .Exec && sv.pin_type != .Delegate {
			// Keep user-picked / previously inferred non-float default if still compatible
			in_pt = sv.pin_type
			in_ct = sv.custom_type_name
		}
		append(&n.inputs, VG_Pin_Def{
			name             = strings.clone(v),
			pin_type         = in_pt,
			custom_type_name = in_ct != "" ? strings.clone(in_ct) : "",
			pass_mode        = .Copy_Value,
			default_f32      = sv.default_f32,
			default_f64      = sv.default_f64,
			default_int      = sv.default_int,
			default_i64      = sv.default_i64,
			default_u64      = sv.default_u64,
			default_bool     = sv.default_bool,
			default_str      = sv.default_str != "" ? strings.clone(sv.default_str) : "",
			default_vec3     = sv.default_vec3,
		})
	}

	is_bool_out := vg_math_expr_is_boolean_expr(n.math_expr)
	out_pt: hot.Hot_Pin_Type = .Bool if is_bool_out else .Float
	if len(n.outputs) == 0 {
		append(&n.outputs, VG_Pin_Def{
			name     = strings.clone("result"),
			pin_type = out_pt,
		})
	} else {
		n.outputs[0].pin_type = out_pt
	}
	if n.title == "" || n.title == "Math Expression" || n.title == "Expression" || n.title == "Condition" {
		want_t := "Condition" if is_bool_out else "Expression"
		if n.title != want_t {
			if n.title != "" do delete(n.title)
			n.title = strings.clone(want_t)
		}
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
		"hot.set_", "hot.print", "hot.log", "hot.bind_", "hot.unbind_", "hot.rebind_",
		"hot.broadcast_", "hot.spawn_", "hot.destroy_",
		"hot.pos_ref", "hot.state(", "hot.async_write", "hot.async_dispatch", "hot.async_for",
		"phys.add_", "phys.set_", "phys.bind_", "phys.unbind_",
		"move.collide_and_slide", "move.step_jump_timers",
		"csg.", "vfx.", "audio.play_", "audio.stop_", "audio.pause_", "audio.set_",
		"scene.load", "scene.unload", "scene.reload", "scene.set_", "scene.quit",
		"save.begin_", "save.commit_", "save.delete_", "save.set_",
		"cam.set_", "cam.add_",
		"ui.set_", "ui.bind_", "ui.unbind_",
		"anim.play", "anim.stop", "anim.set_",
		"ai.find_path", "ai.eqs_run",
		"dbg.", "api.", "bp.",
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
	h = _vm_fnv_u64(h, u64(g.domain))
	h = _vm_fnv_u64(h, u64(hot_cartridge_generation()))
	h = _vm_fnv_u64(h, u64(len(g.variables)))
	h = _vm_fnv_u64(h, u64(len(g.nodes)))
	h = _vm_fnv_u64(h, u64(len(g.wires)))
	h = _vm_fnv_str(h, g.primary_state_name)
	for us in g.using_spaces do h = _vm_fnv_str(h, us)
	for dl in g.delegates do h = _vm_fnv_str(h, dl)
	for en in g.enums {
		h = _vm_fnv_str(h, en.name)
		h = _vm_fnv_str(h, en.backing_type)
		h = _vm_fnv_u64(h, en.has_bitset ? 1 : 0)
		h = _vm_fnv_str(h, en.bitset_name)
		h = _vm_fnv_str(h, en.bitset_backing_type)
		for vr in en.variants do h = _vm_fnv_str(h, vr)
		for vv in en.variant_values do h = _vm_fnv_str(h, vv)
	}
	for st in g.structs {
		h = _vm_fnv_str(h, st.name)
		h = _vm_fnv_str(h, st.using_parent_name)
		h = _vm_fnv_str(h, st.using_field_name)
		for f in st.fields {
			h = _vm_fnv_str(h, f.name)
			h = _vm_fnv_u64(h, u64(f.pin_type))
			h = _vm_fnv_u64(h, u64(f.container_kind))
			h = _vm_fnv_u64(h, u64(f.fixed_len))
			h = _vm_fnv_str(h, f.custom_type)
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_f32))
			h = _vm_fnv_u64(h, u64(f.default_int))
			h = _vm_fnv_u64(h, f.default_u64)
			h = _vm_fnv_u64(h, transmute(u64)f.default_f64)
			h = _vm_fnv_u64(h, f.default_bool ? 1 : 0)
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_vec2.x) | (u64(transmute(u32)f.default_vec2.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_vec3.x) | (u64(transmute(u32)f.default_vec3.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_vec3.z))
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_vec4.x) | (u64(transmute(u32)f.default_vec4.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)f.default_vec4.z) | (u64(transmute(u32)f.default_vec4.w) << 32))
			h = _vm_fnv_u64(h, f.is_odin_string ? 1 : 0)
			h = _vm_fnv_u64(h, f.is_hidden ? 1 : 0)
			h = _vm_fnv_u64(h, f.is_using ? 1 : 0)
		}
	}
	for bf in g.bit_fields {
		h = _vm_fnv_str(h, bf.name)
		h = _vm_fnv_str(h, bf.backing_type)
		for f in bf.fields {
			h = _vm_fnv_str(h, f.name)
			h = _vm_fnv_str(h, f.type_name)
			h = _vm_fnv_u64(h, u64(f.bit_width))
		}
	}
	for v in g.variables {
		h = _vm_fnv_str(h, v.name)
		h = _vm_fnv_u64(h, u64(v.pin_type))
		h = _vm_fnv_u64(h, u64(vg_resolve_container_kind(v)))
		h = _vm_fnv_u64(h, u64(v.array_count))
		h = _vm_fnv_u64(h, v.instance_editable ? 1 : 0)
		h = _vm_fnv_u64(h, v.is_using ? 1 : 0)
		h = _vm_fnv_str(h, v.custom_type_name)
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_f32))
		h = _vm_fnv_u64(h, transmute(u64)v.default_f64)
		h = _vm_fnv_u64(h, u64(v.default_int))
		h = _vm_fnv_u64(h, u64(v.default_i64))
		h = _vm_fnv_u64(h, v.default_u64)
		h = _vm_fnv_u64(h, v.default_bool ? 1 : 0)
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_vec2.x) | (u64(transmute(u32)v.default_vec2.y) << 32))
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_vec3.x) | (u64(transmute(u32)v.default_vec3.y) << 32))
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_vec3.z))
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_vec4.x) | (u64(transmute(u32)v.default_vec4.y) << 32))
		h = _vm_fnv_u64(h, u64(transmute(u32)v.default_vec4.z) | (u64(transmute(u32)v.default_vec4.w) << 32))
		h = _vm_fnv_str(h, v.default_str)
		h = _vm_fnv_u64(h, u64(len(v.default_f32_list)))
		for fv in v.default_f32_list do h = _vm_fnv_u64(h, u64(transmute(u32)fv))
	}
	for n in g.nodes {
		if n.inline_parent_uid != 0 do continue
		h = _vm_fnv_u64(h, u64(n.uid))
		h = _vm_fnv_u64(h, u64(n.kind))
		h = _vm_fnv_u64(h, n.enabled ? 1 : 0)
		h = _vm_fnv_u64(h, n.is_pure ? 1 : 0)
		h = _vm_fnv_u64(h, n.var_as_ref ? 1 : 0)
		h = _vm_fnv_u64(h, n.proc_use_odin_body ? 1 : 0)
		h = _vm_fnv_u64(h, u64(n.math_op))
		h = _vm_fnv_u64(h, u64(n.for_mode))
		h = _vm_fnv_u64(h, n.loop_reverse ? 1 : 0)
		h = _vm_fnv_u64(h, n.per_object_ts ? 1 : 0)
		h = _vm_fnv_u64(h, u64(n.sub_op))
		h = _vm_fnv_u64(h, u64(n.trigger_edge))
		h = _vm_fnv_u64(h, u64(n.input_priority))
		h = _vm_fnv_u64(h, n.consume_input ? 1 : 0)
		h = _vm_fnv_u64(h, n.is_look_vector ? 1 : 0)
		h = _vm_fnv_u64(h, u64(n.debug_key_code))
		h = _vm_fnv_str(h, n.var_name)
		h = _vm_fnv_str(h, n.target_var_or_type)
		h = _vm_fnv_str(h, n.action_name)
		h = _vm_fnv_str(h, n.delegate_name)
		h = _vm_fnv_str(h, n.hot_proc_target)
		h = _vm_fnv_str(h, n.call_import_path)
		h = _vm_fnv_str(h, n.call_import_alias)
		if n.hot_proc_target != "" {
			h = _vm_fnv_u64(h, hot_proc_exists(n.hot_proc_target) ? 1 : 0)
		}
		h = _vm_fnv_str(h, n.title)
		h = _vm_fnv_str(h, n.owner_proc)
		h = _vm_fnv_str(h, n.odin_body)
		h = _vm_fnv_str(h, n.math_expr)
		h = _vm_fnv_u64(h, u64(len(n.inputs)))
		h = _vm_fnv_u64(h, u64(len(n.outputs)))
		for p in n.inputs {
			h = _vm_fnv_str(h, p.name)
			h = _vm_fnv_u64(h, u64(p.pin_type))
			h = _vm_fnv_u64(h, u64(p.pass_mode))
			h = _vm_fnv_u64(h, u64(p.container_kind))
			h = _vm_fnv_u64(h, p.is_array ? 1 : 0)
			h = _vm_fnv_u64(h, p.is_addressable ? 1 : 0)
			h = _vm_fnv_u64(h, p.split_expanded ? 1 : 0)
			h = _vm_fnv_str(h, p.split_parent_name)
			h = _vm_fnv_str(h, p.split_field_name)
			h = _vm_fnv_str(h, p.custom_type_name)
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_f32))
			h = _vm_fnv_u64(h, transmute(u64)p.default_f64)
			h = _vm_fnv_u64(h, u64(p.default_int))
			h = _vm_fnv_u64(h, u64(p.default_i64))
			h = _vm_fnv_u64(h, p.default_u64)
			h = _vm_fnv_u64(h, p.default_bool ? 1 : 0)
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec2.x) | (u64(transmute(u32)p.default_vec2.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec3.x) | (u64(transmute(u32)p.default_vec3.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec3.z))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec4.x) | (u64(transmute(u32)p.default_vec4.y) << 32))
			h = _vm_fnv_u64(h, u64(transmute(u32)p.default_vec4.z) | (u64(transmute(u32)p.default_vec4.w) << 32))
			h = _vm_fnv_str(h, p.default_str)
			h = _vm_fnv_str(h, p.bound_expr)
		}
		for p in n.outputs {
			h = _vm_fnv_str(h, p.name)
			h = _vm_fnv_u64(h, u64(p.pin_type))
			h = _vm_fnv_u64(h, u64(p.pass_mode))
			h = _vm_fnv_u64(h, u64(p.container_kind))
			h = _vm_fnv_u64(h, p.is_array ? 1 : 0)
			h = _vm_fnv_u64(h, p.is_addressable ? 1 : 0)
			h = _vm_fnv_u64(h, p.split_expanded ? 1 : 0)
			h = _vm_fnv_str(h, p.split_parent_name)
			h = _vm_fnv_str(h, p.split_field_name)
			h = _vm_fnv_str(h, p.custom_type_name)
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
	g:                ^Visual_Graph,
	prog:             ^VG_VM_Program,
	next_reg:         u16,
	max_reg:          u16,
	entry_start_pc:   int,
	loop_stack:       [dynamic]_VM_Loop_Ctx,
	// Maps `(node_uid << 16) | out_pin` -> register already computed by an exec node in current scope
	exec_out_regs:    map[u64]u16,
	// Maps currently active ancestor `node_uid` -> entry pc (only true cycle back-edges emit Jump)
	active_chain_pcs: map[int]i32,
	wire_in_map:      map[u64]VG_Wire, // `(to_uid << 16) | to_pin` -> wire
	exec_out_map:     map[u64]int,     // `(from_uid << 16) | from_pin` -> to_uid
	node_by_uid:      map[int]^VG_Node,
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
	append(&c.prog.cstrings_pool, strings.clone_to_cstring(s, runtime.default_allocator()))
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
	Invalid,
	Number,
	String_Lit,
	Ident,
	Plus, Minus, Star, Slash, Percent,
	LParen, RParen, Comma, Dot, Question, Colon,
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
	depth:    int,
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
		if ch == '"' {
			i += 1
			sb := strings.builder_make(0, 16, alloc)
			closed := false
			for i < n {
				c2 := expr[i]
				if c2 == '\\' && i + 1 < n {
					esc := expr[i + 1]
					switch esc {
					case 'n': strings.write_byte(&sb, '\n')
					case 't': strings.write_byte(&sb, '\t')
					case 'r': strings.write_byte(&sb, '\r')
					case '"': strings.write_byte(&sb, '"')
					case '\\': strings.write_byte(&sb, '\\')
					case: strings.write_byte(&sb, esc)
					}
					i += 2
					continue
				}
				if c2 == '"' {
					i += 1
					closed = true
					break
				}
				strings.write_byte(&sb, c2)
				i += 1
			}
			append(&out, _Expr_Tok{kind = .String_Lit if closed else .Invalid, text = strings.to_string(sb)})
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
			// Scientific notation exponent (`1e-5`, `2.5E+3`, `1e6`)
			if i < n && (expr[i] == 'e' || expr[i] == 'E') {
				e_next := i + 1
				if e_next < n && (expr[e_next] == '+' || expr[e_next] == '-') do e_next += 1
				if e_next < n && expr[e_next] >= '0' && expr[e_next] <= '9' {
					i = e_next + 1
					for i < n && expr[i] >= '0' && expr[i] <= '9' do i += 1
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
		case '.': append(&out, _Expr_Tok{kind = .Dot});      i += 1
		case '?': append(&out, _Expr_Tok{kind = .Question}); i += 1
		case ':': append(&out, _Expr_Tok{kind = .Colon});    i += 1
		case '<':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .LE}); i += 2 } else { append(&out, _Expr_Tok{kind = .LT}); i += 1 }
		case '>':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .GE}); i += 2 } else { append(&out, _Expr_Tok{kind = .GT}); i += 1 }
		case '=':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .EQ}); i += 2 } else { append(&out, _Expr_Tok{kind = .Invalid}); i += 1 }
		case '!':
			if nxt == '=' { append(&out, _Expr_Tok{kind = .NE}); i += 2 } else { append(&out, _Expr_Tok{kind = .Not}); i += 1 }
		case '&':
			if nxt == '&' { append(&out, _Expr_Tok{kind = .And}); i += 2 } else { append(&out, _Expr_Tok{kind = .Invalid}); i += 1 }
		case '|':
			if nxt == '|' { append(&out, _Expr_Tok{kind = .Or}); i += 2 } else { append(&out, _Expr_Tok{kind = .Invalid}); i += 1 }
		case:
			append(&out, _Expr_Tok{kind = .Invalid})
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
	p.depth += 1
	defer p.depth -= 1
	if p.depth > 64 { p.ok = false; return 0 }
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
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .Cast_Slot, a = dst, b = l, imm = i32(hot.Hot_Pin_Type.Bool)})
		jt := _vm_emit(p.c, VG_VM_Instr{op = .Jump_If_True, a = dst})
		r := _ep_parse_and(p)
		if !p.ok do return 0
		_vm_emit(p.c, VG_VM_Instr{op = .Cast_Slot, a = dst, b = r, imm = i32(hot.Hot_Pin_Type.Bool)})
		p.c.prog.code[jt].imm = i32(len(p.c.prog.code))
		l = dst
	}
	return l
}

@(private = "file")
_ep_parse_and :: proc(p: ^_Expr_Parser) -> u16 {
	l := _ep_parse_eq(p)
	for p.ok && _ep_peek(p).kind == .And {
		_ = _ep_next(p)
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, VG_VM_Instr{op = .Cast_Slot, a = dst, b = l, imm = i32(hot.Hot_Pin_Type.Bool)})
		jf := _vm_emit(p.c, VG_VM_Instr{op = .Jump_If_False, a = dst})
		r := _ep_parse_eq(p)
		if !p.ok do return 0
		_vm_emit(p.c, VG_VM_Instr{op = .Cast_Slot, a = dst, b = r, imm = i32(hot.Hot_Pin_Type.Bool)})
		p.c.prog.code[jf].imm = i32(len(p.c.prog.code))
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
	p.depth += 1
	defer p.depth -= 1
	if p.depth > 64 { p.ok = false; return 0 }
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
	case "sin":   if len(args) == 1 { _vm_emit(c, {op = .F32_Sin,   a = dst, b = args[0]}); return dst, true }
	case "cos":   if len(args) == 1 { _vm_emit(c, {op = .F32_Cos,   a = dst, b = args[0]}); return dst, true }
	case "tan":   if len(args) == 1 { _vm_emit(c, {op = .F32_Tan,   a = dst, b = args[0]}); return dst, true }
	case "asin":  if len(args) == 1 { _vm_emit(c, {op = .F32_Asin,  a = dst, b = args[0]}); return dst, true }
	case "acos":  if len(args) == 1 { _vm_emit(c, {op = .F32_Acos,  a = dst, b = args[0]}); return dst, true }
	case "atan":  if len(args) == 1 { _vm_emit(c, {op = .F32_Atan,  a = dst, b = args[0]}); return dst, true }
	case "abs":   if len(args) == 1 { _vm_emit(c, {op = .F32_Abs,   a = dst, b = args[0]}); return dst, true }
	case "sqrt":  if len(args) == 1 { _vm_emit(c, {op = .F32_Sqrt,  a = dst, b = args[0]}); return dst, true }
	case "floor": if len(args) == 1 { _vm_emit(c, {op = .F32_Floor, a = dst, b = args[0]}); return dst, true }
	case "ceil":  if len(args) == 1 { _vm_emit(c, {op = .F32_Ceil,  a = dst, b = args[0]}); return dst, true }
	case "round": if len(args) == 1 { _vm_emit(c, {op = .F32_Round, a = dst, b = args[0]}); return dst, true }
	case "exp":   if len(args) == 1 { _vm_emit(c, {op = .F32_Exp,   a = dst, b = args[0]}); return dst, true }
	case "ln":    if len(args) == 1 { _vm_emit(c, {op = .F32_Log,   a = dst, b = args[0]}); return dst, true }
	case "log":
		if len(args) == 1 {
			_vm_emit(c, {op = .F32_Log, a = dst, b = args[0]})
			return dst, true
		} else if len(args) == 2 {
			// Odin `math.log(x, base)` = ln(x) / ln(base)
			r_num, ok1 := _vm_alloc_reg(c)
			r_den, ok2 := _vm_alloc_reg(c)
			if !ok1 || !ok2 do return 0, false
			_vm_emit(c, {op = .F32_Log, a = r_num, b = args[0]})
			_vm_emit(c, {op = .F32_Log, a = r_den, b = args[1]})
			_vm_emit(c, {op = .F32_Div, a = dst, b = r_num, c = r_den})
			return dst, true
		}
	case "f32":        if len(args) == 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.Float)}); return dst, true }
	case "f64":        if len(args) == 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.F64)}); return dst, true }
	case "i32":        if len(args) == 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.Int)}); return dst, true }
	case "int", "i64": if len(args) == 1 { _vm_emit(c, {op = .Cast_Slot, a = dst, b = args[0], imm = i32(hot.Hot_Pin_Type.Int64)}); return dst, true }
	case "min", "max":
		if len(args) >= 2 {
			op: VG_VM_Op = .F32_Min if fn_name == "min" else .F32_Max
			_vm_emit(c, {op = op, a = dst, b = args[0], c = args[1]})
			acc := dst
			for ai in 2 ..< len(args) {
				nxt, ok_n := _vm_alloc_reg(c)
				if !ok_n do return 0, false
				_vm_emit(c, {op = op, a = nxt, b = acc, c = args[ai]})
				acc = nxt
			}
			return acc, true
		}
	case "pow":   if len(args) == 2 { _vm_emit(c, {op = .F32_Pow,   a = dst, b = args[0], c = args[1]}); return dst, true }
	case "atan2": if len(args) == 2 { _vm_emit(c, {op = .F32_Atan2, a = dst, b = args[0], c = args[1]}); return dst, true }
	case "clamp": if len(args) == 3 { _vm_emit(c, {op = .F32_Clamp, a = dst, b = args[0], c = args[1], imm = i32(args[2])}); return dst, true }
	case "lerp":  if len(args) == 3 { _vm_emit(c, {op = .F32_Lerp,  a = dst, b = args[0], c = args[1], imm = i32(args[2])}); return dst, true }
	case "length":     if len(args) == 1 { _vm_emit(c, {op = .Vec_Length,    a = dst, b = args[0]}); return dst, true }
	case "normalize", "normalize0":
		if len(args) == 1 { _vm_emit(c, {op = .Vec_Normalize, a = dst, b = args[0]}); return dst, true }
	case "dot":        if len(args) == 2 { _vm_emit(c, {op = .Vec_Dot,       a = dst, b = args[0], c = args[1]}); return dst, true }
	case "cross":      if len(args) == 2 { _vm_emit(c, {op = .Vec_Cross,     a = dst, b = args[0], c = args[1]}); return dst, true }
	case "distance":   if len(args) == 2 { _vm_emit(c, {op = .Vec_Distance,  a = dst, b = args[0], c = args[1]}); return dst, true }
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
	case .String_Lit:
		dst, ok_d := _vm_alloc_reg(p.c)
		if !ok_d { p.ok = false; return 0 }
		_vm_emit(p.c, {op = .Load_Const_Str, a = dst, b = u16(hot.Hot_Pin_Type.String), imm = _vm_add_str(p.c, t.text)})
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
		if t.text == "E" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, f32(math.E))})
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
		if t.text == "nil" {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_Slot, a = dst, imm = _vm_add_slot(p.c, {pin_type = .Raw_Ptr, val_ptr = nil})})
			return dst
		}
		base_r: u16
		if r, ok_v := p.var_regs^[t.text]; ok_v {
			base_r = r
		} else {
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(p.c, 0.0)})
			base_r = dst
		}
		// Support vector component swizzles (`.x/.y/.z/.w/.r/.g/.b/.a`) via `.Vec_Get_Comp`.
		for p.ok && _ep_peek(p).kind == .Dot {
			_ = _ep_next(p)
			fld := _ep_next(p)
			if fld.kind != .Ident { p.ok = false; return 0 }
			comp: i32 = -1
			switch fld.text {
			case "x", "r": comp = 0
			case "y", "g": comp = 1
			case "z", "b": comp = 2
			case "w", "a": comp = 3
			}
			if comp < 0 { p.ok = false; return 0 }
			dst, ok_d := _vm_alloc_reg(p.c)
			if !ok_d { p.ok = false; return 0 }
			_vm_emit(p.c, {op = .Vec_Get_Comp, a = dst, b = base_r, imm = comp})
			base_r = dst
		}
		return base_r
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
	saved_code_len := len(c.prog.code)
	saved_next_reg := c.next_reg
	toks := _lex_math_expr(expr, context.temp_allocator)
	p := _Expr_Parser{c = c, toks = toks, pos = 0, var_regs = var_regs, ok = true}
	r := _ep_parse_ternary(&p)
	if !p.ok || _ep_peek(&p).kind != .EOF {
		resize(&c.prog.code, saved_code_len)
		c.next_reg = saved_next_reg
		return 0, false
	}
	return r, true
}

// --- Simple Odin Body AST -> Register Bytecode Lowerer (`Odin_Function_Node`) -

@(private = "file")
_Odin_VM_Loop :: struct {
	break_patch_pcs:    [dynamic]int,
	continue_patch_pcs: [dynamic]int,
}

@(private = "file")
_Odin_VM_Ctx :: struct {
	c:                   ^_VM_Compiler,
	locals:              map[string]u16,
	local_types:         map[string]hot.Hot_Pin_Type,
	ret_regs:            []u16,
	ret_types:           []hot.Hot_Pin_Type,
	ret_patch_pcs:       [dynamic]int,
	loop_stack:          [dynamic]_Odin_VM_Loop,
	halt_on_void_return: bool,
	ok:                  bool,
}

@(private = "file")
_vm_is_vector_pin_type :: #force_inline proc(pt: hot.Hot_Pin_Type) -> bool {
	return pt == .Vec2 || pt == .Vec3 || pt == .Vec4 || pt == .Quat
}

@(private = "file")
_vm_infer_odin_expr_pin_type :: proc(ctx: ^_Odin_VM_Ctx, expr: ^ast.Expr) -> hot.Hot_Pin_Type {
	if expr == nil || ctx == nil do return .Exec
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return _vm_infer_odin_expr_pin_type(ctx, e.expr)
	case ^ast.Ident:
		if pt, ok := ctx.local_types[e.name]; ok do return pt
	case ^ast.Deref_Expr:
		return _vm_infer_odin_expr_pin_type(ctx, e.expr)
	case ^ast.Comp_Lit:
		if _vm_comp_lit_is_vector_type(e.type, len(e.elems)) {
			switch len(e.elems) {
			case 2: return .Vec2
			case 3: return .Vec3
			case 4: return .Vec4
			}
		}
	case ^ast.Selector_Expr:
		if e.field != nil {
			if sid, is_sid := e.expr.derived_expr.(^ast.Ident); is_sid && _vm_is_state_param_ident(ctx, sid.name) {
				if vi, ok_v := _vm_find_scalar_state_var(ctx.c, e.field.name); ok_v {
					return ctx.c.g.variables[vi].pin_type
				}
			}
			switch e.field.name {
			case "x", "y", "z", "w", "r", "g", "b", "a":
				if _vm_is_vector_pin_type(_vm_infer_odin_expr_pin_type(ctx, e.expr)) {
					return .Float
				}
			}
		}
	case ^ast.Unary_Expr:
		return _vm_infer_odin_expr_pin_type(ctx, e.expr)
	case ^ast.Binary_Expr:
		#partial switch e.op.kind {
		case .Cmp_Eq, .Not_Eq, .Lt, .Lt_Eq, .Gt, .Gt_Eq, .Cmp_And, .Cmp_Or:
			return .Bool
		}
		lt := _vm_infer_odin_expr_pin_type(ctx, e.left)
		rt := _vm_infer_odin_expr_pin_type(ctx, e.right)
		if _vm_is_vector_pin_type(lt) do return lt
		if _vm_is_vector_pin_type(rt) do return rt
		_num_rank :: proc(pt: hot.Hot_Pin_Type) -> int {
			#partial switch pt {
			case .F64:              return 6
			case .Float:            return 5
			case .U64:              return 4
			case .Int64:            return 3
			case .U32, .Int:        return 2
			case .U16, .I16, .U8, .I8, .Enum_U8: return 1
			}
			return 0
		}
		if lt != .Exec && rt != .Exec {
			return _num_rank(rt) > _num_rank(lt) ? rt : lt
		}
		if lt != .Exec do return lt
		return rt
	case ^ast.Call_Expr:
		if e.expr != nil {
			fn_nm := ""
			if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id {
				fn_nm = id.name
			} else if sel, is_sel := e.expr.derived_expr.(^ast.Selector_Expr); is_sel && sel.field != nil {
				fn_nm = sel.field.name
			}
			switch fn_nm {
			case "f32":        return .Float
			case "f64":        return .F64
			case "i32":        return .Int
			case "int", "i64": return .Int64
			case "i8":         return .I8
			case "i16":        return .I16
			case "u8":         return .U8
			case "u16":        return .U16
			case "u32":        return .U32
			case "u64":        return .U64
			case "bool":       return .Bool
			case "normalize", "normalize0", "cross", "lerp", "clamp", "min", "max", "abs":
				if len(e.args) > 0 {
					if at := _vm_infer_odin_expr_pin_type(ctx, e.args[0]); at != .Exec {
						return at
					}
				}
			}
		}
		return .Float
	case ^ast.Basic_Lit:
		#partial switch e.tok.kind {
		case .Float:   return .Float
		case .Integer:
			clean, _ := strings.replace_all(e.tok.text, "_", "", context.temp_allocator)
			if _, ok_i := strconv.parse_i64(clean); ok_i {
				return .Int64
			}
			if _, ok_u := strconv.parse_u64(clean); ok_u {
				return .U64
			}
			return .Int64
		case .String:  return .String
		}
	}
	return .Exec
}

@(private = "file")
_vm_comp_lit_is_vector_type :: proc(t: ^ast.Expr, n_el: int) -> bool {
	if t == nil do return true
	#partial switch tv in t.derived_expr {
	case ^ast.Array_Type:
		if tv.len == nil || tv.elem == nil do return false
		// Must be fixed length matching `n_el` (2..4) and scalar float/numeric element
		if bl, ok_bl := tv.len.derived_expr.(^ast.Basic_Lit); ok_bl && bl.tok.kind == .Integer {
			if iv, ok_iv := strconv.parse_int(bl.tok.text); ok_iv && iv == n_el {
				if eid, ok_e := tv.elem.derived_expr.(^ast.Ident); ok_e {
					return eid.name == "f32" || eid.name == "f64" || eid.name == "i32" || eid.name == "int"
				}
			}
		}
		return false
	case ^ast.Ident:
		switch tv.name {
		case "Vec2", "Vector2": return n_el == 2
		case "Vec3", "Vector3": return n_el == 3
		case "Vec4", "Vector4", "Color", "Quat", "Quaternion": return n_el == 4
		}
		return false
	}
	return false
}

@(private = "file")
_vm_find_scalar_state_var :: proc(c: ^_VM_Compiler, name: string) -> (int, bool) {
	if c == nil || c.g == nil || name == "" do return -1, false
	vi := vg_find_var_index(c.g, name)
	if vi < 0 || vi >= VG_MAX_VARS do return -1, false
	vdecl := c.g.variables[vi]
	ck := vg_resolve_container_kind(vdecl)
	if ck != .Single || vdecl.is_array || vdecl.pin_type == .Struct_Val do return -1, false
	return vi, true
}

@(private = "file")
_vm_is_state_param_ident :: proc(ctx: ^_Odin_VM_Ctx, name: string) -> bool {
	if name == "" || (name in ctx.locals) do return false
	// `self` is `hot.Hot_Entity` in transpiled Odin — never alias it to graph `State`!
	return name == "st" || name == "state"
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
		case .Float:
			clean_f, _ := strings.remove_all(e.tok.text, "_", context.temp_allocator)
			fv, ok_f := strconv.parse_f32(clean_f)
			if !ok_f { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(ctx.c, fv)})
			return dst
		case .Integer:
			clean_i, _ := strings.remove_all(e.tok.text, "_", context.temp_allocator)
			if iv, ok_i := strconv.parse_i64(clean_i); ok_i {
				_vm_emit(ctx.c, {op = .Load_Const_Slot, a = dst, imm = _vm_add_slot(ctx.c, {pin_type = .Int64, val_i64 = iv})})
				return dst
			}
			if uv, ok_u := strconv.parse_u64(clean_i); ok_u {
				_vm_emit(ctx.c, {op = .Load_Const_Slot, a = dst, imm = _vm_add_slot(ctx.c, {pin_type = .U64, val_u64 = uv})})
				return dst
			}
			ctx.ok = false
			return 0
		case:
			ctx.ok = false
			return 0
		}
	case ^ast.Ident:
		if r, ok_l := ctx.locals[e.name]; ok_l {
			return r
		}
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
		if id, is_id := e.expr.derived_expr.(^ast.Ident); is_id && e.field != nil {
			if id.name == "math" {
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
				if e.field.name == "E" {
					dst, ok_d := _vm_alloc_reg(ctx.c)
					if !ok_d { ctx.ok = false; return 0 }
					_vm_emit(ctx.c, {op = .Load_Const_F32, a = dst, imm = _vm_add_f32(ctx.c, f32(math.E))})
					return dst
				}
			}
			// Graph state variable read (`st.<var>`) inside inline Odin statement blocks!
			if _vm_is_state_param_ident(ctx, id.name) {
				if vi, ok_v := _vm_find_scalar_state_var(ctx.c, e.field.name); ok_v {
					dst, ok_d := _vm_alloc_reg(ctx.c)
					if !ok_d { ctx.ok = false; return 0 }
					_vm_emit(ctx.c, {op = .Load_Var_Copy, a = dst, imm = i32(vi)})
					return dst
				}
			}
		}
		// Vector component swizzles (`.x`/`.y`/`.z`/`.w` & `.r`/`.g`/`.b`/`.a`) — ONLY on known vector types!
		if e.field != nil {
			comp := i32(-1)
			switch e.field.name {
			case "x", "r": comp = 0
			case "y", "g": comp = 1
			case "z", "b": comp = 2
			case "w", "a": comp = 3
			}
			if comp >= 0 && _vm_is_vector_pin_type(_vm_infer_odin_expr_pin_type(ctx, e.expr)) {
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
		// Support vector composite literals (`[2]f32{x, y}`, `[3]f32{x, y, z}`, `[4]f32{x, y, z, w}`, untyped `{a, b, c}`),
		// rejecting named struct literals (`MyStruct{...}`) and keyed field literals (`{hp = 10, mp = 20}`).
		n_el := len(e.elems)
		if n_el >= 2 && n_el <= 4 && _vm_comp_lit_is_vector_type(e.type, n_el) {
			el_regs: [4]u16
			for el, ei in e.elems {
				if el == nil { ctx.ok = false; return 0 }
				if _, is_fv := el.derived_expr.(^ast.Field_Value); is_fv { ctx.ok = false; return 0 }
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
			_vm_emit(ctx.c, {op = .Num_Neg, a = dst, b = v})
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
		if e.op.kind == .Cmp_And || e.op.kind == .Cmp_Or {
			// True short-circuit evaluation: skip RHS completely when LHS decides the boolean outcome.
			l := _vm_lower_odin_expr(ctx, e.left)
			if !ctx.ok do return 0
			dst, ok_d := _vm_alloc_reg(ctx.c)
			if !ok_d { ctx.ok = false; return 0 }
			_vm_emit(ctx.c, {op = .Cast_Slot, a = dst, b = l, imm = i32(hot.Hot_Pin_Type.Bool)})
			jmp_op := e.op.kind == .Cmp_And ? VG_VM_Op.Jump_If_False : VG_VM_Op.Jump_If_True
			j_pc := _vm_emit(ctx.c, {op = jmp_op, a = dst})
			r := _vm_lower_odin_expr(ctx, e.right)
			if !ctx.ok do return 0
			_vm_emit(ctx.c, {op = .Cast_Slot, a = dst, b = r, imm = i32(hot.Hot_Pin_Type.Bool)})
			ctx.c.prog.code[j_pc].imm = i32(len(ctx.c.prog.code))
			return dst
		}
		l := _vm_lower_odin_expr(ctx, e.left)
		r := _vm_lower_odin_expr(ctx, e.right)
		if !ctx.ok do return 0
		op: VG_VM_Op
		#partial switch e.op.kind {
		case .Add:     op = .Num_Add
		case .Sub:     op = .Num_Sub
		case .Mul:     op = .Num_Mul
		case .Quo:     op = .Num_Div
		case .Mod:     op = .Num_Mod
		case .Lt:      op = .Cmp_LT
		case .Lt_Eq:   op = .Cmp_LE
		case .Gt:      op = .Cmp_GT
		case .Gt_Eq:   op = .Cmp_GE
		case .Cmp_Eq:  op = .Cmp_EQ
		case .Not_Eq:  op = .Cmp_NE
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
_vm_odin_type_expr_to_slot_type :: proc(te: ^ast.Expr) -> (hot.Hot_Pin_Type, bool) {
	if te == nil do return .Float, false
	#partial switch e in te.derived_expr {
	case ^ast.Ident:
		switch e.name {
		case "f32":          return .Float, true
		case "f64":          return .F64, true
		case "i32":          return .Int, true
		case "int", "i64":   return .Int64, true
		case "i8":           return .I8, true
		case "i16":          return .I16, true
		case "u8":           return .U8, true
		case "u16":          return .U16, true
		case "u32":          return .U32, true
		case "u64":          return .U64, true
		case "bool":         return .Bool, true
		case "string":       return .String, true
		}
	case ^ast.Array_Type:
		if e.len != nil && e.elem != nil {
			if eid, is_e := e.elem.derived_expr.(^ast.Ident); is_e && eid.name == "f32" {
				if lit, is_l := e.len.derived_expr.(^ast.Basic_Lit); is_l {
					switch lit.tok.text {
					case "2": return .Vec2, true
					case "3": return .Vec3, true
					case "4": return .Vec4, true
					}
				}
			}
		}
	}
	return .Float, false
}

@(private = "file")
_vm_lower_odin_stmt :: proc(ctx: ^_Odin_VM_Ctx, stmt: ^ast.Stmt) {
	if stmt == nil || !ctx.ok do return
	#partial switch s in stmt.derived_stmt {
	case ^ast.Block_Stmt:
		// Scope `ctx.locals` & `ctx.local_types` to this block so inner shadowed declarations
		// NEVER overwrite outer variable register/type mappings!
		saved_locals := make(map[string]u16, len(ctx.locals) + 2, context.temp_allocator)
		for k, v in ctx.locals do saved_locals[k] = v
		saved_types := make(map[string]hot.Hot_Pin_Type, len(ctx.local_types) + 2, context.temp_allocator)
		for k, v in ctx.local_types do saved_types[k] = v
		defer {
			clear(&ctx.locals)
			for k, v in saved_locals do ctx.locals[k] = v
			clear(&ctx.local_types)
			for k, v in saved_types do ctx.local_types[k] = v
		}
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
		loc_pt := _vm_infer_odin_expr_pin_type(ctx, s.values[0])
		if s.type != nil {
			cast_pt, ok_ct := _vm_odin_type_expr_to_slot_type(s.type)
			if !ok_ct { ctx.ok = false; return }
			loc_pt = cast_pt
			_vm_emit(ctx.c, {op = .Cast_Slot, a = loc_r, b = vr, imm = i32(cast_pt)})
		} else {
			_vm_emit(ctx.c, {op = .Copy_Reg, a = loc_r, b = vr})
		}
		ctx.locals[id.name] = loc_r
		ctx.local_types[id.name] = loc_pt
	case ^ast.Assign_Stmt:
		if len(s.lhs) != 1 || len(s.rhs) != 1 { ctx.ok = false; return }
		rhs_r := _vm_lower_odin_expr(ctx, s.rhs[0])
		if !ctx.ok do return
		compound_op := VG_VM_Op.Halt
		#partial switch s.op.kind {
		case .Eq:     compound_op = .Halt
		case .Add_Eq: compound_op = .Num_Add
		case .Sub_Eq: compound_op = .Num_Sub
		case .Mul_Eq: compound_op = .Num_Mul
		case .Quo_Eq: compound_op = .Num_Div
		case:
			ctx.ok = false
			return
		}
		if id, is_id := s.lhs[0].derived_expr.(^ast.Ident); is_id {
			if id.name == "_" do return
			dst_r, ok_l := ctx.locals[id.name]
			if !ok_l { ctx.ok = false; return }
			decl_pt, has_dt := ctx.local_types[id.name]
			if compound_op == .Halt {
				if has_dt && decl_pt != .Exec {
					_vm_emit(ctx.c, {op = .Cast_Slot, a = dst_r, b = rhs_r, imm = i32(decl_pt)})
				} else {
					_vm_emit(ctx.c, {op = .Copy_Reg, a = dst_r, b = rhs_r})
				}
			} else {
				_vm_emit(ctx.c, {op = compound_op, a = dst_r, b = dst_r, c = rhs_r})
				if has_dt && decl_pt != .Exec {
					_vm_emit(ctx.c, {op = .Cast_Slot, a = dst_r, b = dst_r, imm = i32(decl_pt)})
				}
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
			// Graph state variable write (`st.<var> = ...`, `st.<var> += ...`) inside inline Odin blocks!
			if sid, is_sid := sel.expr.derived_expr.(^ast.Ident); is_sid && _vm_is_state_param_ident(ctx, sid.name) {
				if vi, ok_v := _vm_find_scalar_state_var(ctx.c, sel.field.name); ok_v {
					val_r := rhs_r
					if compound_op != .Halt {
						cur_r, ok_c := _vm_alloc_reg(ctx.c)
						if !ok_c { ctx.ok = false; return }
						_vm_emit(ctx.c, {op = .Load_Var_Copy, a = cur_r, imm = i32(vi)})
						_vm_emit(ctx.c, {op = compound_op, a = cur_r, b = cur_r, c = rhs_r})
						val_r = cur_r
					}
					_vm_emit(ctx.c, {op = .Store_Var_Scalar, a = val_r, imm = i32(vi)})
					return
				}
			}
			// Vector component write (`v.y = ...`, `v.z += ...`, `p^.y += ...`, `st.pos.y += ...`) — ONLY on known vector types!
			comp := i32(-1)
			switch sel.field.name {
			case "x", "r": comp = 0
			case "y", "g": comp = 1
			case "z", "b": comp = 2
			case "w", "a": comp = 3
			}
			if comp < 0 || !_vm_is_vector_pin_type(_vm_infer_odin_expr_pin_type(ctx, sel.expr)) { ctx.ok = false; return }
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
			} else if inner_sel, is_is := sel.expr.derived_expr.(^ast.Selector_Expr); is_is && inner_sel.field != nil {
				if sid, is_sid := inner_sel.expr.derived_expr.(^ast.Ident); is_sid && _vm_is_state_param_ident(ctx, sid.name) {
					if vi, ok_v := _vm_find_scalar_state_var(ctx.c, inner_sel.field.name); ok_v {
						tmp_v, ok_tv := _vm_alloc_reg(ctx.c)
						if !ok_tv { ctx.ok = false; return }
						_vm_emit(ctx.c, {op = .Load_Var_Copy, a = tmp_v, imm = i32(vi)})
						val_r := rhs_r
						if compound_op != .Halt {
							cur_c, ok_c := _vm_alloc_reg(ctx.c)
							if !ok_c { ctx.ok = false; return }
							_vm_emit(ctx.c, {op = .Vec_Get_Comp, a = cur_c, b = tmp_v, imm = comp})
							_vm_emit(ctx.c, {op = compound_op, a = cur_c, b = cur_c, c = rhs_r})
							val_r = cur_c
						}
						_vm_emit(ctx.c, {op = .Vec_Set_Comp, a = tmp_v, b = val_r, imm = comp})
						_vm_emit(ctx.c, {op = .Store_Var_Scalar, a = tmp_v, imm = i32(vi)})
						return
					}
				}
				ctx.ok = false
			} else {
				ctx.ok = false
			}
		} else {
			ctx.ok = false
		}
	case ^ast.If_Stmt:
		saved_locals := make(map[string]u16, len(ctx.locals) + 2, context.temp_allocator)
		for k, v in ctx.locals do saved_locals[k] = v
		saved_types := make(map[string]hot.Hot_Pin_Type, len(ctx.local_types) + 2, context.temp_allocator)
		for k, v in ctx.local_types do saved_types[k] = v
		defer {
			clear(&ctx.locals)
			for k, v in saved_locals do ctx.locals[k] = v
			clear(&ctx.local_types)
			for k, v in saved_types do ctx.local_types[k] = v
		}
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
	case ^ast.For_Stmt:
		saved_locals := make(map[string]u16, len(ctx.locals) + 2, context.temp_allocator)
		for k, v in ctx.locals do saved_locals[k] = v
		saved_types := make(map[string]hot.Hot_Pin_Type, len(ctx.local_types) + 2, context.temp_allocator)
		for k, v in ctx.local_types do saved_types[k] = v
		defer {
			clear(&ctx.locals)
			for k, v in saved_locals do ctx.locals[k] = v
			clear(&ctx.local_types)
			for k, v in saved_types do ctx.local_types[k] = v
		}
		if s.init != nil {
			_vm_lower_odin_stmt(ctx, s.init)
			if !ctx.ok do return
		}
		loop_head := i32(len(ctx.c.prog.code))
		cond_jf := -1
		if s.cond != nil {
			cond_r := _vm_lower_odin_expr(ctx, s.cond)
			if !ctx.ok do return
			cond_jf = _vm_emit(ctx.c, {op = .Jump_If_False, a = cond_r})
		}
		append(&ctx.loop_stack, _Odin_VM_Loop{
			break_patch_pcs    = make([dynamic]int, 0, 2, context.temp_allocator),
			continue_patch_pcs = make([dynamic]int, 0, 2, context.temp_allocator),
		})
		_vm_lower_odin_stmt(ctx, s.body)
		lctx := pop(&ctx.loop_stack)
		if !ctx.ok do return
		cont_pc := i32(len(ctx.c.prog.code))
		for cpc in lctx.continue_patch_pcs {
			ctx.c.prog.code[cpc].imm = cont_pc
		}
		if s.post != nil {
			_vm_lower_odin_stmt(ctx, s.post)
			if !ctx.ok do return
		}
		_vm_emit(ctx.c, {op = .Jump, imm = loop_head})
		exit_pc := i32(len(ctx.c.prog.code))
		if cond_jf >= 0 {
			ctx.c.prog.code[cond_jf].imm = exit_pc
		}
		for bpc in lctx.break_patch_pcs {
			ctx.c.prog.code[bpc].imm = exit_pc
		}
	case ^ast.Branch_Stmt:
		if len(ctx.loop_stack) == 0 || s.label != nil {
			ctx.ok = false
			return
		}
		top := &ctx.loop_stack[len(ctx.loop_stack) - 1]
		#partial switch s.tok.kind {
		case .Break:
			append(&top.break_patch_pcs, _vm_emit(ctx.c, {op = .Jump}))
		case .Continue:
			append(&top.continue_patch_pcs, _vm_emit(ctx.c, {op = .Jump}))
		case:
			ctx.ok = false
		}
	case ^ast.Return_Stmt:
		if len(s.results) > 0 && len(s.results) != len(ctx.ret_regs) { ctx.ok = false; return }
		if len(s.results) > 0 {
			eval_regs := make([dynamic]u16, 0, len(s.results), context.temp_allocator)
			for res_e in s.results {
				rr := _vm_lower_odin_expr(ctx, res_e)
				if !ctx.ok do return
				append(&eval_regs, rr)
			}
			for rr, ri in eval_regs {
				cast_ret := false
				ret_pt := hot.Hot_Pin_Type.Exec
				if ri < len(ctx.ret_types) {
					ret_pt = ctx.ret_types[ri]
					#partial switch ret_pt {
					case .Float, .F64, .Int, .Int64, .I8, .I16, .U8, .U16, .U32, .U64, .Bool:
						cast_ret = true
					}
				}
				if cast_ret {
					_vm_emit(ctx.c, {op = .Cast_Slot, a = ctx.ret_regs[ri], b = rr, imm = i32(ret_pt)})
				} else {
					_vm_emit(ctx.c, {op = .Copy_Reg, a = ctx.ret_regs[ri], b = rr})
				}
			}
		}
		if len(s.results) == 0 && ctx.halt_on_void_return {
			_vm_emit(ctx.c, {op = .Halt})
		} else {
			append(&ctx.ret_patch_pcs, _vm_emit(ctx.c, {op = .Jump}))
		}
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
	c:                   ^_VM_Compiler,
	n:                   ^VG_Node,
	in_regs:             map[string]u16,
	out_regs:            []u16,
	halt_on_void_return: bool = false,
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

	ret_types := make([dynamic]hot.Hot_Pin_Type, 0, len(out_regs), context.temp_allocator)
	for op in n.outputs {
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		append(&ret_types, op.pin_type)
	}
	ctx := _Odin_VM_Ctx{
		c                   = c,
		locals              = make(map[string]u16, len(in_regs) + len(out_regs) + 8, context.temp_allocator),
		local_types         = make(map[string]hot.Hot_Pin_Type, len(in_regs) + len(out_regs) + 8, context.temp_allocator),
		ret_regs            = out_regs,
		ret_types           = ret_types[:],
		ret_patch_pcs       = make([dynamic]int, 0, 4, context.temp_allocator),
		loop_stack          = make([dynamic]_Odin_VM_Loop, 0, 4, context.temp_allocator),
		halt_on_void_return = halt_on_void_return,
		ok                  = true,
	}
	// Copy non-reference input registers into fresh locals so mutating value-copy inputs inside
	// an Odin body never aliases/corrupts upstream node outputs or enclosing loop indices.
	for k, v in in_regs {
		is_ref_in := false
		in_pt := hot.Hot_Pin_Type.Exec
		for ip in n.inputs {
			if ip.name == k {
				in_pt = ip.pin_type
				if ip.pass_mode == .By_Reference {
					is_ref_in = true
				}
				break
			}
		}
		if is_ref_in {
			ctx.locals[k] = v
		} else if lr, ok_r := _vm_alloc_reg(c); ok_r {
			_vm_emit(c, {op = .Copy_Reg, a = lr, b = v})
			ctx.locals[k] = lr
		} else {
			ctx.locals[k] = v
		}
		ctx.local_types[k] = in_pt
	}
	// Zero-initialize every output register with its typed zero value at proc entry (so named
	// returns inside loops never retain stale values across iterations) and bind named returns.
	if len(out_regs) > 0 {
		oi := 0
		for op in n.outputs {
			if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
			if oi >= len(out_regs) do break
			zslot := hot.Hot_Slot{pin_type = op.pin_type}
			if op.pin_type == .Quat do zslot.val_vec4 = {0, 0, 0, 1}
			_vm_emit(c, {op = .Load_Const_Slot, a = out_regs[oi], imm = _vm_add_slot(c, zslot)})
			if op.name != "" && !(op.name in ctx.locals) {
				ctx.locals[op.name] = out_regs[oi]
				ctx.local_types[op.name] = op.pin_type
			}
			oi += 1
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
		if vg_pin_container_kind(pdef) == .Single && pdef.pass_mode == .Copy_Value {
			cur_uid, cur_pin := w.from_uid, w.from_pin
			for _ in 0 ..< 32 {
				src_n, ok_sn := c.node_by_uid[cur_uid]
				if !ok_sn || src_n == nil do break
				if src_n.kind == .Reroute_Knot {
					rw, ok_rw := c.wire_in_map[_vm_pin_key(src_n.uid, 0)]
					if !ok_rw do break
					cur_uid, cur_pin = rw.from_uid, rw.from_pin
					continue
				}
				if cur_pin >= 0 && cur_pin < len(src_n.outputs) {
					src_out := src_n.outputs[cur_pin]
					if src_out.pass_mode == .By_Reference || src_out.is_addressable {
						dr, ok_dr := _vm_alloc_reg(c)
						if !ok_dr do return 0, false
						_vm_emit(c, {op = .Deref_Load, a = dr, b = val_r})
						val_r = dr
					}
				}
				break
			}
		}
		return val_r, true
	}

	// AnimGraph-style inline pin binding (`st.Color`, `self`, etc.)
	if pdef.bound_expr != "" {
		be := strings.trim_space(pdef.bound_expr)
		is_proc_param_shadow := false
		if dst_node.owner_proc != "" && !strings.has_prefix(be, "st.") && !strings.has_prefix(be, "state.") && !strings.has_prefix(be, "bp.") && !strings.has_prefix(be, "_bp.") && !strings.has_prefix(be, "&") {
			if entry := vg_find_custom_proc_node(c.g, dst_node.owner_proc); entry != nil {
				for oi in 2 ..< len(entry.outputs) {
					if entry.outputs[oi].name == be {
						is_proc_param_shadow = true
						break
					}
				}
			}
		}
		if !is_proc_param_shadow {
			if var_nm, ok_v := vg_pin_bound_var_name(c.g, pdef.bound_expr); ok_v {
				vi := vg_find_var_index(c.g, var_nm)
				if vi >= 0 && vi < VG_MAX_VARS {
					vdecl := c.g.variables[vi]
					ck := vg_resolve_container_kind(vdecl)
					if ck == .Single && !vdecl.is_array && vdecl.pin_type != .Struct_Val {
						r, ok := _vm_alloc_reg(c)
						if !ok do return 0, false
						_vm_emit(c, {op = pdef.pass_mode == .By_Reference ? .Load_Var_Ref : .Load_Var_Copy, a = r, imm = i32(vi)})
						if pdef.pass_mode != .By_Reference && vdecl.pin_type != pdef.pin_type {
							cr, ok_c := _vm_alloc_reg(c)
							if !ok_c do return 0, false
							_vm_emit(c, {op = .Cast_Slot, a = cr, b = r, imm = i32(pdef.pin_type)})
							return cr, true
						}
						return r, true
					}
				}
			}
		}
		// Delegate complex, param-shadowed, or entity inline bindings cleanly to domain eval
		return 0, false
	}

	// Unwired constant default!
	r, ok_r := _vm_alloc_reg(c)
	if !ok_r do return 0, false
	if pdef.pin_type == .Float {
		_vm_emit(c, {op = .Load_Const_F32, a = r, imm = _vm_add_f32(c, pdef.default_f32)})
	} else if pdef.pin_type == .String || pdef.pin_type == .Asset {
		_vm_emit(c, {op = .Load_Const_Str, a = r, b = u16(pdef.pin_type), imm = _vm_add_str(c, pdef.default_str)})
	} else {
		slot := _slot_init_from_defaults(
			pdef.pin_type,
			pdef.default_f32, pdef.default_f64,
			pdef.default_int, pdef.default_i64, pdef.default_u64,
			pdef.default_bool, pdef.default_vec2, pdef.default_vec3, pdef.default_vec4,
			pdef.default_str, alloc_cstr = false,
		)
		if pdef.pin_type == .Enum_U8 {
			slot.val_u64 = vg_enum_resolve_value(c.g, pdef.custom_type_name, pdef.default_str, pdef.default_u64, pdef.default_int)
			if vg_enum_is_signed(c.g, pdef.custom_type_name) do slot.flags |= hot.HOT_SLOT_FLAG_SIGNED
		}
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

	case .Event_On_Trigger, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = 2})
		return r, true

	case .Event_On_Hit:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		imm := i32(2)
		switch out_pin_idx {
		case 1: imm = 2
		case 2: imm = 6
		case 3: imm = 7
		case 4: imm = 8
		}
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = imm})
		return r, true

	case .Event_On_Gameplay_Event:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		imm := i32(9)
		switch out_pin_idx {
		case 1: imm = 9
		case 2: imm = 11
		case 3: imm = 12
		case 4: imm = 13
		}
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = imm})
		return r, true

	case .Event_Rig_Eval:
		r, ok := _vm_alloc_reg(c)
		if !ok do return 0, false
		imm := i32(14)
		switch out_pin_idx {
		case 1: imm = 14
		case 2: imm = 0
		case 3: imm = 15
		}
		_vm_emit(c, {op = .Load_Event_Param, a = r, imm = imm})
		return r, true

	case .Custom_Proc_Entry:
		// Delegate signature-derived custom event parameters cleanly to domain eval (reads `bb.custom_call_args`)
		return 0, false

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
		saved_code := len(c.prog.code); saved_reg := c.next_reg
		ra, oka := _vm_compile_node_input(c, n, 0, depth + 1)
		rb, okb := _vm_compile_node_input(c, n, 1, depth + 1)
		if oka && okb {
			if r, ok := _vm_alloc_reg(c); ok {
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
		}
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Math_Expr:
		saved_code := len(c.prog.code); saved_reg := c.next_reg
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
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Odin_Function_Node:
		if n.is_pure {
			saved_code := len(c.prog.code); saved_reg := c.next_reg
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			all_ok := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
				ir, oki := _vm_compile_node_input(c, n, ipi, depth + 1)
				if !oki { all_ok = false; break }
				in_regs[ip.name] = ir
			}
			// Map `out_pin_idx` to its exact data-output ordinal so multi-return pure nodes never alias output 0!
			out_regs := make([dynamic]u16, 0, len(n.outputs), context.temp_allocator)
			target_ord := -1
			for op, opi in n.outputs {
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				if opi == out_pin_idx do target_ord = len(out_regs)
				or, ok_o := _vm_alloc_reg(c)
				if !ok_o { all_ok = false; break }
				append(&out_regs, or)
			}
			if all_ok && target_ord >= 0 && _vm_try_lower_odin_node_body(c, n, in_regs, out_regs[:]) {
				return out_regs[target_ord], true
			}
			resize(&c.prog.code, saved_code); c.next_reg = saved_reg
		}

	case .Vec3_Scale_Add:
		saved_code := len(c.prog.code); saved_reg := c.next_reg
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		if ok0 && ok1 && ok2 {
			if r, ok := _vm_alloc_reg(c); ok {
				_vm_emit(c, {op = .Vec3_Scale_Add, a = r, b = r0, c = r1, imm = i32(r2)})
				return r, true
			}
		}
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Make_Vec2:
		saved_code := len(c.prog.code); saved_reg := c.next_reg
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		if ok0 && ok1 {
			if r, ok := _vm_alloc_reg(c); ok {
				_vm_emit(c, {op = .Vec2_Make, a = r, b = r0, c = r1})
				return r, true
			}
		}
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Make_Vec3:
		saved_code := len(c.prog.code); saved_reg := c.next_reg
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		if ok0 && ok1 && ok2 {
			if r, ok := _vm_alloc_reg(c); ok {
				_vm_emit(c, {op = .Vec3_Make, a = r, b = r0, c = r1, imm = i32(r2)})
				return r, true
			}
		}
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Make_Vec4:
		saved_code := len(c.prog.code); saved_reg := c.next_reg
		r0, ok0 := _vm_compile_node_input(c, n, 0, depth + 1)
		r1, ok1 := _vm_compile_node_input(c, n, 1, depth + 1)
		r2, ok2 := _vm_compile_node_input(c, n, 2, depth + 1)
		r3, ok3 := _vm_compile_node_input(c, n, 3, depth + 1)
		if ok0 && ok1 && ok2 && ok3 {
			if r, ok := _vm_alloc_reg(c); ok {
				_vm_emit(c, {op = .Vec4_Make, a = r, b = r0, c = r1, imm = i32(u32(r2) | (u32(r3) << 16))})
				return r, true
			}
		}
		resize(&c.prog.code, saved_code); c.next_reg = saved_reg

	case .Make_Color, .Make_Literal:
		if len(n.inputs) > 0 {
			saved_code := len(c.prog.code); saved_reg := c.next_reg
			if r, ok := _vm_compile_node_input(c, n, 0, depth + 1); ok do return r, true
			resize(&c.prog.code, saved_code); c.next_reg = saved_reg
		}

	case .Auto_Cast:
		if len(n.inputs) > 0 && len(n.outputs) > 0 && n.outputs[0].pin_type != .Raw_Ptr {
			saved_code := len(c.prog.code); saved_reg := c.next_reg
			if src_r, ok_s := _vm_compile_node_input(c, n, 0, depth + 1); ok_s {
				if r, ok := _vm_alloc_reg(c); ok {
					_vm_emit(c, {op = .Cast_Slot, a = r, b = src_r, imm = i32(n.outputs[0].pin_type)})
					return r, true
				}
			}
			resize(&c.prog.code, saved_code); c.next_reg = saved_reg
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
_vm_try_emit_hot_proc_call :: proc(c: ^_VM_Compiler, cur_uid: int, n: ^VG_Node) -> bool {
	saved_code := len(c.prog.code)
	saved_reg  := c.next_reg
	arg_regs: [hot.HOT_MAX_ARGS]u16
	arg_cnt := 0
	arg_ok := true
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
		if arg_cnt >= hot.HOT_MAX_ARGS { arg_ok = false; break }
		ir, oki := _vm_compile_node_input(c, n, ipi, 0)
		if !oki { arg_ok = false; break }
		arg_regs[arg_cnt] = ir
		arg_cnt += 1
	}
	out_cnt := 0
	for op in n.outputs do if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" do out_cnt += 1
	if arg_ok && int(c.next_reg) + arg_cnt + max(out_cnt, 1) < VG_VM_MAX_REGS {
		in_base := c.next_reg
		for i in 0 ..< arg_cnt {
			slot_r, ok_r := _vm_alloc_reg(c)
			if !ok_r { arg_ok = false; break }
			if slot_r != arg_regs[i] do _vm_emit(c, {op = .Copy_Reg, a = slot_r, b = arg_regs[i]})
		}
		if arg_ok {
			for _ in 0 ..< max(out_cnt, 1) {
				if _, ok_o := _vm_alloc_reg(c); !ok_o { arg_ok = false; break }
			}
		}
		if arg_ok {
			out_base := in_base + u16(arg_cnt)
			alloc_out := max(out_cnt, 1)
			packed_io := u16(arg_cnt & 0xFF) | (u16(min(alloc_out, 255)) << 8)
			_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
			_vm_emit(c, {op = .Call_Hot_Proc, a = out_base, b = in_base, c = packed_io, imm = _vm_add_str(c, n.hot_proc_target)})
			oi_slot := u16(0)
			for op, opi in n.outputs {
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				c.exec_out_regs[_vm_pin_key(cur_uid, opi)] = out_base + oi_slot
				_vm_emit(c, {op = .Store_Live_Pin, a = out_base + oi_slot, b = u16(opi), imm = i32(cur_uid)})
				oi_slot += 1
			}
			return true
		}
	}
	resize(&c.prog.code, saved_code)
	c.next_reg = saved_reg
	return false
}

@(private = "file")
_vm_compile_exec_chain :: proc(c: ^_VM_Compiler, start_uid: int, depth: int = 0) {
	if start_uid <= 0 || depth > 32 do return
	pushed_uids := make([dynamic]int, 0, 8, context.temp_allocator)
	defer {
		for uid in pushed_uids {
			delete_key(&c.active_chain_pcs, uid)
		}
	}
	cur_uid := start_uid
	hops := 0
	for cur_uid > 0 && hops < 128 {
		hops += 1
		if prev_pc, is_cycle := c.active_chain_pcs[cur_uid]; is_cycle {
			_vm_emit(c, {op = .Jump, imm = prev_pc})
			return
		}
		if len(c.prog.code) - c.entry_start_pc >= VG_VM_MAX_ENTRY_INSTRS {
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return
		}
		n, ok_n := c.node_by_uid[cur_uid]
		if !ok_n || n == nil do break
		c.active_chain_pcs[cur_uid] = i32(len(c.prog.code))
		append(&pushed_uids, cur_uid)

		if !n.enabled {
			_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
			pass_pin := vg_muted_passthrough_exec_pin(n.kind)
			if pass_pin < 0 do break
			cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, pass_pin)]
			continue
		}

		#partial switch n.kind {
		case .Set_Variable:
			vi := vg_find_var_index(c.g, n.var_name)
			if vi >= 0 && vi < VG_MAX_VARS {
				vdecl := c.g.variables[vi]
				ck := vg_resolve_container_kind(vdecl)
				if ck == .Single && !vdecl.is_array && vdecl.pin_type != .Struct_Val && vdecl.pin_type != .String && vdecl.pin_type != .Asset {
					saved_code := len(c.prog.code); saved_reg := c.next_reg
					if val_r, ok_v := _vm_compile_node_input(c, n, 1, 0); ok_v {
						out_r := val_r
						if cr, ok_c := _vm_alloc_reg(c); ok_c {
							signed_flag: u16 = (vdecl.pin_type == .Enum_U8 && vg_enum_is_signed(c.g, vdecl.custom_type_name)) ? 1 : 0
							_vm_emit(c, {op = .Cast_Slot, a = cr, b = val_r, c = signed_flag, imm = i32(vdecl.pin_type)})
							out_r = cr
						}
						_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
						_vm_emit(c, {op = .Store_Var_Scalar, a = out_r, imm = i32(vi)})
						_vm_emit(c, {op = .Store_Live_Pin, a = out_r, b = 1, imm = i32(cur_uid)})
						c.exec_out_regs[_vm_pin_key(cur_uid, 1)] = out_r
						cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
						continue
					}
					resize(&c.prog.code, saved_code); c.next_reg = saved_reg
				}
			}
			// Complex variable (string/array/struct) -> seamless legacy bridge
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Set_Transform_Pos:
			saved_code_tp := len(c.prog.code); saved_reg_tp := c.next_reg
			if pos_r, ok_p := _vm_compile_node_input(c, n, 1, 0); ok_p {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				_vm_emit(c, {op = .Set_Transform_Pos, a = pos_r})
				cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				continue
			}
			resize(&c.prog.code, saved_code_tp); c.next_reg = saved_reg_tp
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Set_Time_Scale:
			saved_code_ts := len(c.prog.code); saved_reg_ts := c.next_reg
			if ts_r, ok_t := _vm_compile_node_input(c, n, 1, 0); ok_t {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				_vm_emit(c, {op = .Set_Time_Scale, a = ts_r, imm = n.per_object_ts ? 1 : 0})
				cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				continue
			}
			resize(&c.prog.code, saved_code_ts); c.next_reg = saved_reg_ts
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Branch_If:
			saved_code_br := len(c.prog.code); saved_reg_br := c.next_reg
			if cond_r, ok_c := _vm_compile_node_input(c, n, 1, 0); ok_c {
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				jf_pc := _vm_emit(c, {op = .Jump_If_False, a = cond_r})
				true_uid  := c.exec_out_map[_vm_pin_key(cur_uid, 0)]
				false_uid := c.exec_out_map[_vm_pin_key(cur_uid, 1)]
				// Isolate `exec_out_regs` per branch arm so registers bound only in True never leak into False or after Branch_If.
				saved_regs := make(map[u64]u16, len(c.exec_out_regs) + 2, context.temp_allocator)
				for k, v in c.exec_out_regs do saved_regs[k] = v
				_vm_compile_exec_chain(c, true_uid, depth + 1)
				clear(&c.exec_out_regs)
				for k, v in saved_regs do c.exec_out_regs[k] = v
				j_end := _vm_emit(c, {op = .Jump})
				c.prog.code[jf_pc].imm = i32(len(c.prog.code))
				_vm_compile_exec_chain(c, false_uid, depth + 1)
				clear(&c.exec_out_regs)
				for k, v in saved_regs do c.exec_out_regs[k] = v
				c.prog.code[j_end].imm = i32(len(c.prog.code))
				return
			}
			resize(&c.prog.code, saved_code_br); c.next_reg = saved_reg_br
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
				saved_code := len(c.prog.code)
				saved_reg  := c.next_reg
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
					check_pc := _vm_emit(c, {op = .Range_Loop_Check, a = r_base, b = u16(cur_uid & 0xFFFF), c = u16((u32(cur_uid) >> 16) & 0xFFFF)})

					append(&c.loop_stack, _VM_Loop_Ctx{
						node_uid           = cur_uid,
						idx_reg            = r_base,
						break_patch_pcs    = make([dynamic]int, 0, 2, context.temp_allocator),
						continue_patch_pcs = make([dynamic]int, 0, 2, context.temp_allocator),
					})
					saved_regs := make(map[u64]u16, len(c.exec_out_regs) + 2, context.temp_allocator)
					for k, v in c.exec_out_regs do saved_regs[k] = v
					_vm_compile_exec_chain(c, body_uid, depth + 1)
					clear(&c.exec_out_regs)
					for k, v in saved_regs do c.exec_out_regs[k] = v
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
				resize(&c.prog.code, saved_code)
				c.next_reg = saved_reg
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Break_Loop:
			if len(c.loop_stack) > 0 {
				luid := c.loop_stack[len(c.loop_stack) - 1].node_uid
				_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
				_vm_emit(c, {op = .Range_Loop_Pop, b = u16(luid & 0xFFFF), c = u16((u32(luid) >> 16) & 0xFFFF)})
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
			saved_code_body := len(c.prog.code)
			saved_reg_body  := c.next_reg
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			all_in_ok := true
			for ip, ipi in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
				ir, oki := _vm_compile_node_input(c, n, ipi, 0)
				if !oki { all_in_ok = false; break }
				in_regs[ip.name] = ir
			}
			out_pin_indices := make([dynamic]int, 0, len(n.outputs), context.temp_allocator)
			for op, opi in n.outputs {
				if op.pin_type != .Exec && op.pin_type != .Delegate && op.split_parent_name == "" {
					append(&out_pin_indices, opi)
				}
			}
			if all_in_ok {
				out_regs := make([dynamic]u16, 0, len(out_pin_indices), context.temp_allocator)
				ok_out := true
				for _ in out_pin_indices {
					or, ok_o := _vm_alloc_reg(c)
					if !ok_o { ok_out = false; break }
					append(&out_regs, or)
				}
				inline_void_ret := vg_is_inline_odin_stmt_node(n)
				if ok_out && _vm_try_lower_odin_node_body(c, n, in_regs, out_regs[:], inline_void_ret) {
					_vm_emit(c, {op = .Record_Exec_UID, imm = i32(cur_uid)})
					for opi, idx in out_pin_indices {
						c.exec_out_regs[_vm_pin_key(cur_uid, opi)] = out_regs[idx]
						_vm_emit(c, {op = .Store_Live_Pin, a = out_regs[idx], b = u16(opi), imm = i32(cur_uid)})
					}
					cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
					continue
				}
			}
			resize(&c.prog.code, saved_code_body)
			c.next_reg = saved_reg_body
			// If not lowerable to VM bytecode, check if already compiled natively as a static/hot proc!
			if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				if _vm_try_emit_hot_proc_call(c, cur_uid, n) {
					cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
					continue
				}
			} else {
				c.prog.needs_native_build = true
			}
			_vm_emit(c, {op = .Exec_Legacy_Chain, imm = i32(cur_uid)})
			return

		case .Call_Hot_Proc:
			if n.hot_proc_target != "" && hot_proc_exists(n.hot_proc_target) {
				if _vm_try_emit_hot_proc_call(c, cur_uid, n) {
					cur_uid = c.exec_out_map[_vm_pin_key(cur_uid, 0)]
					continue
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
	prog.cstrings_pool     = make([dynamic]cstring, 0, 8)
	prog.entries           = make(map[int]VG_VM_Entry, 8)
	prog.pure_node_entries = make(map[int]VG_VM_Entry, 8)

	c := _VM_Compiler{
		g                = g,
		prog             = prog,
		loop_stack       = make([dynamic]_VM_Loop_Ctx, 0, 4, context.temp_allocator),
		exec_out_regs    = make(map[u64]u16, 32, context.temp_allocator),
		active_chain_pcs = make(map[int]i32, 32, context.temp_allocator),
		wire_in_map      = make(map[u64]VG_Wire, len(g.wires) + 8, context.temp_allocator),
		exec_out_map     = make(map[u64]int, len(g.wires) + 8, context.temp_allocator),
		node_by_uid      = make(map[int]^VG_Node, len(g.nodes) + 8, context.temp_allocator),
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

	// Body Harmonics `.Anim_Motion` graphs compile to native `Motion_Rig_Eval_Proc` workers via
	// `hot_cartridge_gen` (never simulated as no-ops in the Tier-1 ECS runner VM).
	if g.domain == .Anim_Motion {
		prog.needs_native_build = true
	}

	// 1. Compile all entry-point exec chains
	for &n in g.nodes {
		if !n.enabled || n.inline_parent_uid != 0 do continue
		#partial switch n.kind {
		case .Event_Rig_Eval, .Rig_Set_Control, .Rig_Get_Control, .Rig_Get_Blend_Param:
			prog.needs_native_build = true
		}
		#partial switch n.kind {
		case .Event_Init, .Event_Tick, .Event_Destroy, .Event_On_Trigger,
		     .Event_On_Hit, .Event_On_Overlap_Enter, .Event_On_Overlap_Exit,
		     .Event_On_Gameplay_Event, .Event_Rig_Eval, .Custom_Proc_Entry, .Delay_Timer:
			start_pc := len(prog.code)
			c.next_reg       = 0
			c.max_reg        = 0
			c.entry_start_pc = start_pc
			clear(&c.exec_out_regs)
			clear(&c.active_chain_pcs)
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
		if !n.enabled || n.inline_parent_uid != 0 do continue
		if n.kind == .Math_Expr {
			start_pc := len(prog.code)
			c.next_reg = 0
			c.max_reg  = 0
			var_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			in_base := c.next_reg
			in_cnt := u16(0)
			for ip in n.inputs {
				ir, ok_r := _vm_alloc_reg(&c)
				if !ok_r do break
				var_regs[ip.name] = ir
				in_cnt += 1
			}
			if int(in_cnt) == len(n.inputs) {
				if out_r, ok_e := _vm_compile_math_expr(&c, n.math_expr, &var_regs); ok_e {
					_vm_emit(&c, {op = .Halt})
					prog.pure_node_entries[n.uid] = VG_VM_Entry{
						entry_uid   = n.uid,
						start_pc    = start_pc,
						reg_count   = int(c.max_reg),
						out_reg     = out_r,
						out_count   = 1,
						in_base_reg = in_base,
						in_count    = in_cnt,
					}
				} else {
					resize(&prog.code, start_pc)
				}
			} else {
				resize(&prog.code, start_pc)
			}
		} else if n.kind == .Odin_Function_Node {
			start_pc := len(prog.code)
			c.next_reg = 0
			c.max_reg  = 0
			in_regs := make(map[string]u16, len(n.inputs) + 2, context.temp_allocator)
			in_base := c.next_reg
			in_cnt := u16(0)
			all_in := true
			for ip in n.inputs {
				if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
				ir, ok_r := _vm_alloc_reg(&c)
				if !ok_r { all_in = false; break }
				in_regs[ip.name] = ir
				in_cnt += 1
			}
			out_regs := make([dynamic]u16, 0, len(n.outputs), context.temp_allocator)
			out_base := c.next_reg
			ok_outs := all_in
			for op in n.outputs {
				if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
				or, ok_o := _vm_alloc_reg(&c)
				if !ok_o { ok_outs = false; break }
				append(&out_regs, or)
			}
			is_inline_stmt := !n.is_pure && vg_is_inline_odin_stmt_node(&n)
			ret_flag_reg: u16 = 0
			if ok_outs && is_inline_stmt {
				r_flg, ok_f := _vm_alloc_reg(&c)
				if !ok_f {
					ok_outs = false
				} else {
					ret_flag_reg = r_flg
					_vm_emit(&c, {op = .Load_Const_F32, a = ret_flag_reg, imm = _vm_add_f32(&c, 1.0)})
				}
			}
			can_store := ok_outs && (len(out_regs) > 0 || !n.is_pure)
			if can_store && _vm_try_lower_odin_node_body(&c, &n, in_regs, out_regs[:], is_inline_stmt) {
				if is_inline_stmt {
					_vm_emit(&c, {op = .Load_Const_F32, a = ret_flag_reg, imm = _vm_add_f32(&c, 0.0)})
				}
				_vm_emit(&c, {op = .Halt})
				prog.pure_node_entries[n.uid] = VG_VM_Entry{
					entry_uid     = n.uid,
					start_pc      = start_pc,
					reg_count     = int(c.max_reg),
					out_reg       = out_base,
					out_count     = u16(len(out_regs)),
					in_base_reg   = in_base,
					in_count      = in_cnt,
					loop_node_uid = is_inline_stmt ? (int(ret_flag_reg) + 1) : 0,
				}
			} else {
				resize(&prog.code, start_pc)
				if n.hot_proc_target == "" || !hot_proc_exists(n.hot_proc_target) {
					prog.needs_native_build = true
				}
			}
		}
	}

	prog.verified   = vg_vm_verify_program(prog, len(g.variables))
	compile_ms      = f32(time.duration_milliseconds(time.tick_since(t0)))
	prog.compile_ms = compile_ms
	return prog, compile_ms
}

// O(N) bytecode verifier validating every opcode's register, pool, variable, and jump bounds before execution.
vg_vm_verify_program :: proc(prog: ^VG_VM_Program, max_vars: int = VG_MAX_VARS) -> bool {
	if prog == nil do return false
	n_code := len(prog.code)
	var_cap := min(max_vars, VG_MAX_VARS)
	for ins in prog.code {
		switch ins.op {
		case .Halt, .Record_Exec_UID, .Exec_Legacy_Chain, .Range_Loop_Pop:
			// No register or pool operands
		case .Load_Const_F32:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) >= len(prog.const_f32) do return false
		case .Load_Const_Slot:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) >= len(prog.const_slots) do return false
		case .Load_Const_Str:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) >= len(prog.strings_pool) || int(ins.imm) >= len(prog.cstrings_pool) do return false
			if int(ins.b) > int(max(hot.Hot_Pin_Type)) do return false
		case .Load_Event_Param:
			if int(ins.a) >= VG_VM_MAX_REGS || ins.imm < 0 || ins.imm > 15 do return false
		case .Load_Var_Copy, .Load_Var_Ref, .Store_Var_Scalar:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) >= var_cap do return false
		case .Copy_Reg, .Deref_Load, .Deref_Store,
		     .F32_Neg, .Num_Neg, .F32_Sin, .F32_Cos, .F32_Tan, .F32_Asin, .F32_Acos, .F32_Atan, .F32_Abs, .F32_Sqrt,
		     .F32_Floor, .F32_Ceil, .F32_Round, .F32_Exp, .F32_Log,
		     .Bool_Not, .Vec_Get_Comp, .Vec_Set_Comp, .Vec_Length, .Vec_Normalize:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS do return false
		case .Cast_Slot:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS do return false
			if ins.imm < 0 || int(ins.imm) > int(max(hot.Hot_Pin_Type)) do return false
		case .F32_Add, .F32_Sub, .F32_Mul, .F32_Div, .F32_Mod,
		     .Num_Add, .Num_Sub, .Num_Mul, .Num_Div, .Num_Mod,
		     .F32_Min, .F32_Max, .F32_Pow, .F32_Atan2, .F32_Sin_Wave, .F32_Damp,
		     .Cmp_LT, .Cmp_LE, .Cmp_GT, .Cmp_GE, .Cmp_EQ, .Cmp_NE, .Bool_And, .Bool_Or,
		     .Vec2_Make, .Vec_Dot, .Vec_Cross, .Vec_Distance:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS || int(ins.c) >= VG_VM_MAX_REGS do return false
		case .F32_Clamp, .F32_Lerp, .Vec3_Make, .Vec3_Scale_Add:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS || int(ins.c) >= VG_VM_MAX_REGS do return false
			if ins.imm < 0 || int(ins.imm) >= VG_VM_MAX_REGS do return false
		case .Vec4_Make:
			r2 := int(u32(ins.imm) & 0xFFFF)
			r3 := int((u32(ins.imm) >> 16) & 0xFFFF)
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS || int(ins.c) >= VG_VM_MAX_REGS || r2 >= VG_VM_MAX_REGS || r3 >= VG_VM_MAX_REGS do return false
		case .Jump:
			if int(ins.imm) < 0 || int(ins.imm) > n_code do return false
		case .Jump_If_False, .Jump_If_True:
			if int(ins.a) >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) > n_code do return false
		case .Range_Loop_Init:
			if int(ins.a) + 2 >= VG_VM_MAX_REGS || int(ins.b) >= VG_VM_MAX_REGS || int(ins.c) >= VG_VM_MAX_REGS do return false
		case .Range_Loop_Check:
			if int(ins.a) + 2 >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) > n_code do return false
		case .Range_Loop_Step:
			if int(ins.a) + 2 >= VG_VM_MAX_REGS || int(ins.imm) < 0 || int(ins.imm) >= n_code do return false
		case .Get_Transform_Pos, .Set_Transform_Pos, .Set_Time_Scale, .Store_Live_Pin, .Eval_Domain_Pure:
			if int(ins.a) >= VG_VM_MAX_REGS do return false
		case .Call_Hot_Proc:
			if int(ins.imm) < 0 || int(ins.imm) >= len(prog.strings_pool) do return false
			arg_cnt := int(ins.c & 0xFF)
			max_out := int(ins.c >> 8)
			if max_out <= 0 do max_out = 1
			if arg_cnt > hot.HOT_MAX_ARGS || int(ins.b) + arg_cnt > VG_VM_MAX_REGS || int(ins.a) + max_out > VG_VM_MAX_REGS do return false
		case:
			return false
		}
	}
	for _, e in prog.entries {
		if e.start_pc < 0 || (n_code > 0 && e.start_pc >= n_code) || (n_code == 0 && e.start_pc != 0) do return false
	}
	for _, e in prog.pure_node_entries {
		if e.start_pc < 0 || (n_code > 0 && e.start_pc >= n_code) || (n_code == 0 && e.start_pc != 0) do return false
		if int(e.in_base_reg) + int(e.in_count) > VG_VM_MAX_REGS do return false
		if int(e.out_reg) + int(e.out_count) > VG_VM_MAX_REGS do return false
	}
	return true
}

// Ensures `g.vm_prog` is up to date for the current graph structure (`< 5 us` cache hit, `< 0.2 ms` recompile).
// Never destroys a `VG_VM_Program` while an outer `_vm_exec_loop` frame is still executing on it (`exec_depth > 0`);
// instead retires it to `g.vm_retired_progs` and reclaims once `exec_depth == 0` (or on `vg_destroy_graph`).
vg_vm_ensure_compiled :: proc(g: ^Visual_Graph) -> (prog: ^VG_VM_Program, recompiled: bool) {
	if g == nil do return nil, false
	// Reclaim any retired programs that are no longer executing.
	for i := len(g.vm_retired_progs) - 1; i >= 0; i -= 1 {
		rp := g.vm_retired_progs[i]
		if rp == nil || rp.exec_depth <= 0 {
			if rp != nil do vg_vm_destroy(rp)
			unordered_remove(&g.vm_retired_progs, i)
		}
	}
	cur_h := vg_compute_graph_vm_hash(g)
	if g.vm_prog != nil && g.vm_prog.graph_hash == cur_h {
		return g.vm_prog, false
	}
	if g.vm_prog != nil {
		if g.vm_prog.exec_depth > 0 {
			prev_alloc := context.allocator
			context.allocator = runtime.default_allocator()
			append(&g.vm_retired_progs, g.vm_prog)
			context.allocator = prev_alloc
		} else {
			vg_vm_destroy(g.vm_prog)
		}
		g.vm_prog = nil
	}
	g.vm_prog, _ = vg_vm_compile(g)
	return g.vm_prog, true
}

// =============================================================================
// Zero-Allocation Register Bytecode VM Execution Loop
// =============================================================================

@(private = "file")
_VM_Run_Budget :: struct {
	active:    bool,
	t0:        time.Tick,
	steps:     int,
	timed_out: bool,
	depth:     int,
}

@(private = "file")
@(thread_local)
_vm_budget: _VM_Run_Budget

@(private = "file")
_vm_slot_is_int :: #force_inline proc "contextless" (pt: hot.Hot_Pin_Type) -> bool {
	#partial switch pt {
	case .Int, .Int64, .I8, .I16, .U8, .U16, .U32, .U64, .Enum_U8:
		return true
	}
	return false
}

// Thread-local static register frame pool: zero heap allocation per VM call and zero
// leaks if WolfGuard `longjmp`s out of nested frames on a sandbox fault.
@(private = "file")
@(thread_local)
_vm_reg_frames: [VG_VM_MAX_CALL_DEPTH][VG_VM_MAX_REGS]hot.Hot_Slot

vg_vm_reset_budget :: proc() {
	_vm_budget = {}
}

@(private = "file")
_vm_vec_arith :: proc(op: VG_VM_Op, rb, rc: ^hot.Hot_Slot) -> (res: hot.Hot_Slot, is_vec: bool) {
	pt := rb.pin_type
	if pt != .Vec4 && rc.pin_type == .Vec4 {
		pt = .Vec4
	} else if pt != .Vec4 && pt != .Vec3 && rc.pin_type == .Vec3 {
		pt = .Vec3
	} else if pt != .Vec4 && pt != .Vec3 && pt != .Vec2 && rc.pin_type == .Vec2 {
		pt = .Vec2
	}
	if pt != .Vec4 && pt != .Vec3 && pt != .Vec2 do return {}, false

	_sdiv :: #force_inline proc(a, b: f32) -> f32 { return abs(b) > 1e-6 ? a / b : 0 }
	#partial switch pt {
	case .Vec4:
		vb := rb.pin_type == .Vec4 ? hot.slot_read_vec4(rb) : [4]f32{hot.slot_read_f32(rb), hot.slot_read_f32(rb), hot.slot_read_f32(rb), hot.slot_read_f32(rb)}
		vc := rc.pin_type == .Vec4 ? hot.slot_read_vec4(rc) : [4]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
		out: [4]f32
		#partial switch op {
		case .F32_Add, .Num_Add: out = vb + vc
		case .F32_Sub, .Num_Sub: out = vb - vc
		case .F32_Mul, .Num_Mul: out = vb * vc
		case .F32_Div, .Num_Div: out = {_sdiv(vb.x, vc.x), _sdiv(vb.y, vc.y), _sdiv(vb.z, vc.z), _sdiv(vb.w, vc.w)}
		}
		return {pin_type = .Vec4, val_vec4 = out}, true
	case .Vec3:
		vb := rb.pin_type == .Vec3 ? hot.slot_read_vec3(rb) : [3]f32{hot.slot_read_f32(rb), hot.slot_read_f32(rb), hot.slot_read_f32(rb)}
		vc := rc.pin_type == .Vec3 ? hot.slot_read_vec3(rc) : [3]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
		out: [3]f32
		#partial switch op {
		case .F32_Add, .Num_Add: out = vb + vc
		case .F32_Sub, .Num_Sub: out = vb - vc
		case .F32_Mul, .Num_Mul: out = vb * vc
		case .F32_Div, .Num_Div: out = {_sdiv(vb.x, vc.x), _sdiv(vb.y, vc.y), _sdiv(vb.z, vc.z)}
		}
		return {pin_type = .Vec3, val_vec3 = out}, true
	case .Vec2:
		vb := rb.pin_type == .Vec2 ? hot.slot_read_vec2(rb) : [2]f32{hot.slot_read_f32(rb), hot.slot_read_f32(rb)}
		vc := rc.pin_type == .Vec2 ? hot.slot_read_vec2(rc) : [2]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
		out: [2]f32
		#partial switch op {
		case .F32_Add, .Num_Add: out = vb + vc
		case .F32_Sub, .Num_Sub: out = vb - vc
		case .F32_Mul, .Num_Mul: out = vb * vc
		case .F32_Div, .Num_Div: out = {_sdiv(vb.x, vc.x), _sdiv(vb.y, vc.y)}
		}
		return {pin_type = .Vec2, val_vec2 = out}, true
	}
	return {}, false
}

@(private = "file")
_vm_cmp_slots :: proc(rb, rc: ^hot.Hot_Slot) -> (cmp: i8, ordered: bool) {
	if _vm_slot_is_int(rb.pin_type) && _vm_slot_is_int(rc.pin_type) {
		rb_u64 := rb.pin_type == .U64 || (rb.pin_type == .Enum_U8 && (rb.flags & hot.HOT_SLOT_FLAG_SIGNED) == 0 && hot.slot_read_u64(rb) > u64(max(i64)))
		rc_u64 := rc.pin_type == .U64 || (rc.pin_type == .Enum_U8 && (rc.flags & hot.HOT_SLOT_FLAG_SIGNED) == 0 && hot.slot_read_u64(rc) > u64(max(i64)))
		if rb_u64 || rc_u64 {
			if rb_u64 && !rc_u64 {
				si := hot.slot_read_i64(rc)
				if si < 0 do return 1, true
				ua, ub := hot.slot_read_u64(rb), u64(si)
				return ua < ub ? -1 : (ua > ub ? 1 : 0), true
			}
			if rc_u64 && !rb_u64 {
				si := hot.slot_read_i64(rb)
				if si < 0 do return -1, true
				ua, ub := u64(si), hot.slot_read_u64(rc)
				return ua < ub ? -1 : (ua > ub ? 1 : 0), true
			}
			ua, ub := hot.slot_read_u64(rb), hot.slot_read_u64(rc)
			return ua < ub ? -1 : (ua > ub ? 1 : 0), true
		}
		ia, ib := hot.slot_read_i64(rb), hot.slot_read_i64(rc)
		return ia < ib ? -1 : (ia > ib ? 1 : 0), true
	}
	fa, fb := hot.slot_read_f64(rb), hot.slot_read_f64(rc)
	if math.is_nan(fa) || math.is_nan(fb) do return 0, false
	return fa < fb ? -1 : (fa > fb ? 1 : 0), true
}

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
	if prog == nil || !prog.verified do return
	if _vm_budget.active && _vm_budget.timed_out do return
	if call_depth >= VG_VM_MAX_CALL_DEPTH {
		visual_script_report_loop_fuse(tH, 1)
		return
	}

	is_root := !_vm_budget.active
	prev_depth := _vm_budget.depth
	next_depth := max(call_depth + 1, prev_depth)
	if is_root {
		_vm_budget = _VM_Run_Budget{
			active    = true,
			t0        = time.tick_now(),
			steps     = 0,
			timed_out = false,
			depth     = next_depth,
		}
	} else {
		_vm_budget.depth = next_depth
	}
	defer {
		if is_root {
			_vm_budget = {}
			_vm_budget.depth = prev_depth
		} else {
			_vm_budget.depth = prev_depth
		}
	}

	prog.exec_depth += 1
	defer prog.exec_depth -= 1

	w := ctx_world()
	entry_was_valid := w != nil && pool_valid(&w.transforms, Handle(tH))
	obj_dt := entry_was_valid ? transform_dt(tH, raw_dt) : raw_dt
	code := prog.code[:]
	pc := start_pc
	last_uid := -1
	tpos_ref_regs: [VG_VM_MAX_REGS]bool
	_VM_Active_Loop :: struct {
		node_uid: int,
		exit_pc:  int,
		bb_slot:  int,
	}
	vm_loop_stack: [8]_VM_Active_Loop
	vm_loop_depth := 0
	defer {
		if bb != nil {
			for i in 0 ..< vm_loop_depth {
				s := vm_loop_stack[i].bb_slot
				if s >= 0 && s < len(bb.loop_indices) && bb.loop_indices[s].node_uid == vm_loop_stack[i].node_uid {
					bb.loop_indices[s].active   = false
					bb.loop_indices[s].elem_ptr = nil
				}
			}
		}
	}

	refresh_tpos_ref :: proc(w: ^World, tH: Transform_Handle, regs: ^[VG_VM_MAX_REGS]hot.Hot_Slot, tpos_ref_regs: ^[VG_VM_MAX_REGS]bool, idx: u16) {
		if int(idx) >= VG_VM_MAX_REGS || !tpos_ref_regs[idx] do return
		if w != nil {
			if t := pool_get(&w.transforms, Handle(tH)); t != nil {
				regs[idx].ref_ptr = &t.position
				regs[idx].val_vec3 = t.position
				return
			}
		}
		regs[idx].ref_ptr = nil
		regs[idx].pass_mode = .Copy_Value
		tpos_ref_regs[idx] = false
	}

	for pc >= 0 && pc < len(code) {
		_vm_budget.steps += 1
		if _vm_budget.timed_out || ((_vm_budget.steps & 511) == 0 && time.duration_milliseconds(time.tick_since(_vm_budget.t0)) > _vm_hang_timeout_ms) {
			if !_vm_budget.timed_out {
				_vm_budget.timed_out = true
				visual_script_report_loop_fuse(tH, u32(last_uid > 0 ? last_uid : 1))
				// Reset thread-local budget BEFORE triggering a sandbox fault that may `longjmp` past `defer`!
				_vm_budget = {}
				_ = crash_journal.sandbox_trigger_custom_fault(
					crash_journal.SANDBOX_CODE_INFINITE_LOOP,
					"Infinite loop / script hang timed out — WolfGuard pulled the plug.",
					"", g != nil ? g.name : "visual_graph", 0,
				)
			}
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

		case .Load_Const_Str:
			s := prog.strings_pool[ins.imm]
			slot := hot.Hot_Slot{pass_mode = .Copy_Value}
			if len(s) < hot.HOT_MAX_STRUCT_BYTES {
				hot.slot_write_string(&slot, s)
			} else {
				slot.str_inline = false
				slot.str_ptr    = len(s) > 0 ? raw_data(s) : nil
				slot.str_len    = i32(len(s))
				slot.val_cstr   = prog.cstrings_pool[ins.imm]
			}
			slot.pin_type = hot.Hot_Pin_Type(ins.b)
			regs[ins.a] = slot

		case .Load_Event_Param:
			switch ins.imm {
			case 0: regs[ins.a] = {pin_type = .Float,  val_f32  = raw_dt}
			case 1: regs[ins.a] = {pin_type = .Float,  val_f32  = obj_dt}
			case 2: regs[ins.a] = {pin_type = .Entity, val_ent  = transform_to_hot_entity(bb.trigger_other_entity)}
			case 3: regs[ins.a] = {pin_type = .Float,  val_f32  = bb.last_payload_f32}
			case 4: regs[ins.a] = {pin_type = .Vec2,   val_vec2 = bb.last_payload_v2}
			case 5: regs[ins.a] = {pin_type = .Bool,   val_bool = bb.last_pressed}
			case 6:  regs[ins.a] = {pin_type = .Vec3,         val_vec3 = bb.hit_point}
			case 7:  regs[ins.a] = {pin_type = .Vec3,         val_vec3 = bb.hit_normal}
			case 8:  regs[ins.a] = {pin_type = .Float,        val_f32  = bb.hit_impulse}
			case 9:  regs[ins.a] = {pin_type = .Entity,       val_ent  = transform_to_hot_entity(bb.last_event_sender)}
			case 10: regs[ins.a] = {pin_type = .Entity,       val_ent  = transform_to_hot_entity(bb.last_event_target)}
			case 11: regs[ins.a] = {pin_type = .Gameplay_Tag, val_u32  = u32(bb.last_event_tag)}
			case 12: regs[ins.a] = {pin_type = .Vec4,         val_vec4 = bb.last_event_vec}
			case 13: regs[ins.a] = {pin_type = .U32,          val_u32  = bb.last_event_flags}
			case 14: regs[ins.a] = {pin_type = .Entity,       val_ent  = transform_to_hot_entity(tH)}
			case 15: regs[ins.a] = {pin_type = .Float,        val_f32  = (bb != nil && bb.last_rig_time != 0) ? bb.last_rig_time : gfx.elapsed_time()}
			}

		case .Load_Var_Copy:
			vi := int(ins.imm)
			s := bb.slots[vi]
			s.pass_mode = .Copy_Value
			_vm_decouple_string_slot(bb, &s)
			regs[ins.a] = s

		case .Load_Var_Ref:
			vi := int(ins.imm)
			if g == nil || vi >= len(g.variables) do return
			vpt := g.variables[vi].pin_type
			s := bb.slots[vi]
			s.pass_mode = .By_Reference
			s.ref_ptr   = rawptr(uintptr(_bb_slot_value_ptr(bb, vi, vpt)))
			if vpt == .Enum_U8 || vpt == .BitSet_U8 {
				s.byte_size = 8
			} else if vpt == .U8 {
				s.byte_size = 1
			}
			regs[ins.a] = s

		case .Store_Var_Scalar:
			vi := int(ins.imm)
			if g == nil || vi >= len(g.variables) do return
			pt := g.variables[vi].pin_type
			val := regs[ins.a]
			w_bytes := (pt == .Enum_U8 || pt == .BitSet_U8) ? 8 : 0
			bb.slots[vi].pin_type = pt
			if pt == .String || pt == .Asset {
				_bb_write_string_slot(bb, vi, hot.slot_read_string(&val))
			} else {
				_slot_write_to_ptr(_bb_slot_value_ptr(bb, vi, pt), pt, &val, w_bytes, bb)
			}
			if ent_bb := visual_script_get_entity_bb(tH); ent_bb != nil && ent_bb != bb {
				ent_bb.slots[vi].pin_type = pt
				if pt == .String || pt == .Asset {
					_bb_write_string_slot(ent_bb, vi, hot.slot_read_string(&val))
				} else {
					_slot_write_to_ptr(_bb_slot_value_ptr(ent_bb, vi, pt), pt, &val, w_bytes, ent_bb)
				}
			}

		case .Copy_Reg:
			regs[ins.a] = regs[ins.b]
			tpos_ref_regs[ins.a] = tpos_ref_regs[ins.b]

		case .Deref_Load:
			refresh_tpos_ref(w, tH, regs, &tpos_ref_regs, ins.b)
			tpos_ref_regs[ins.a] = false
			src := regs[ins.b]
			if src.pass_mode == .By_Reference && src.ref_ptr != nil {
				copy_sz := src.byte_size > 0 ? int(src.byte_size) : int(src.val_byte_len)
				regs[ins.a] = _slot_read_from_ptr(src.ref_ptr, src.pin_type, false, copy_sz, bb, (src.flags & hot.HOT_SLOT_FLAG_SIGNED) != 0)
			} else {
				regs[ins.a] = src
			}

		case .Deref_Store:
			refresh_tpos_ref(w, tH, regs, &tpos_ref_regs, ins.a)
			dst := regs[ins.a]
			val := regs[ins.b]
			if dst.ref_ptr != nil {
				w_bytes := int(dst.byte_size)
				_slot_write_to_ptr(dst.ref_ptr, dst.pin_type, &val, w_bytes, bb)
			}

		case .F32_Add, .F32_Sub, .F32_Mul, .F32_Div:
			rb, rc := &regs[ins.b], &regs[ins.c]
			if vr, is_v := _vm_vec_arith(ins.op, rb, rc); is_v {
				regs[ins.a] = vr
			} else {
				fa, fb := hot.slot_read_f32(rb), hot.slot_read_f32(rc)
				fv: f32
				#partial switch ins.op {
				case .F32_Add: fv = fa + fb
				case .F32_Sub: fv = fa - fb
				case .F32_Mul: fv = fa * fb
				case .F32_Div: fv = abs(fb) > 1e-6 ? fa / fb : 0.0
				}
				regs[ins.a] = {pin_type = .Float, val_f32 = fv}
			}
		case .F32_Mod:
			d := hot.slot_read_f32(&regs[ins.c])
			regs[ins.a] = {pin_type = .Float, val_f32 = abs(d) > 1e-6 ? math.mod(hot.slot_read_f32(&regs[ins.b]), d) : 0.0}
		case .F32_Neg:
			if regs[ins.b].pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = -hot.slot_read_vec4(&regs[ins.b])}
			} else if regs[ins.b].pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = -hot.slot_read_vec3(&regs[ins.b])}
			} else if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = -hot.slot_read_vec2(&regs[ins.b])}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = -hot.slot_read_f32(&regs[ins.b])}
			}

		case .Num_Add, .Num_Sub, .Num_Mul, .Num_Div:
			rb, rc := &regs[ins.b], &regs[ins.c]
			if vr, is_v := _vm_vec_arith(ins.op, rb, rc); is_v {
				regs[ins.a] = vr
			} else if _vm_slot_is_int(rb.pin_type) && _vm_slot_is_int(rc.pin_type) {
				if rb.pin_type == .U64 || rc.pin_type == .U64 {
					ua, ub := hot.slot_read_u64(rb), hot.slot_read_u64(rc)
					uv: u64
					#partial switch ins.op {
					case .Num_Add: uv = ua + ub
					case .Num_Sub: uv = ua - ub
					case .Num_Mul: uv = ua * ub
					case .Num_Div: uv = ub != 0 ? (ua / ub) : 0
					}
					regs[ins.a] = {pin_type = .U64, val_u64 = uv}
				} else {
					ia, ib := hot.slot_read_i64(rb), hot.slot_read_i64(rc)
					iv: i64
					#partial switch ins.op {
					case .Num_Add: iv = ia + ib
					case .Num_Sub: iv = ia - ib
					case .Num_Mul: iv = ia * ib
					case .Num_Div: iv = (ib != 0 && !(ia == min(i64) && ib == -1)) ? (ia / ib) : 0
					}
					if rb.pin_type == .Int64 || rc.pin_type == .Int64 {
						regs[ins.a] = {pin_type = .Int64, val_i64 = iv}
					} else if rb.pin_type == .U32 || rc.pin_type == .U32 {
						regs[ins.a] = {pin_type = .U32, val_u32 = u32(iv)}
					} else {
						regs[ins.a] = {pin_type = .Int, val_int = i32(iv)}
					}
				}
			} else if rb.pin_type == .F64 || rc.pin_type == .F64 {
				da, db := hot.slot_read_f64(rb), hot.slot_read_f64(rc)
				dv: f64
				#partial switch ins.op {
				case .Num_Add: dv = da + db
				case .Num_Sub: dv = da - db
				case .Num_Mul: dv = da * db
				case .Num_Div: dv = abs(db) > 1e-12 ? da / db : 0.0
				}
				regs[ins.a] = {pin_type = .F64, val_f64 = dv}
			} else {
				fa, fb := hot.slot_read_f32(rb), hot.slot_read_f32(rc)
				fv: f32
				#partial switch ins.op {
				case .Num_Add: fv = fa + fb
				case .Num_Sub: fv = fa - fb
				case .Num_Mul: fv = fa * fb
				case .Num_Div: fv = abs(fb) > 1e-6 ? fa / fb : 0.0
				}
				regs[ins.a] = {pin_type = .Float, val_f32 = fv}
			}
		case .Num_Mod:
			rb, rc := &regs[ins.b], &regs[ins.c]
			if _vm_slot_is_int(rb.pin_type) && _vm_slot_is_int(rc.pin_type) {
				if rb.pin_type == .U64 || rc.pin_type == .U64 {
					num_u := hot.slot_read_u64(rb)
					den_u := hot.slot_read_u64(rc)
					regs[ins.a] = {pin_type = .U64, val_u64 = den_u != 0 ? (num_u % den_u) : 0}
				} else {
					num := hot.slot_read_i64(rb)
					den := hot.slot_read_i64(rc)
					rem := i64(0)
					if den != 0 && !(num == min(i64) && den == -1) {
						rem = num % den
					}
					if rb.pin_type == .Int64 || rc.pin_type == .Int64 {
						regs[ins.a] = {pin_type = .Int64, val_i64 = rem}
					} else if rb.pin_type == .U32 || rc.pin_type == .U32 {
						regs[ins.a] = {pin_type = .U32, val_u32 = u32(rem)}
					} else {
						regs[ins.a] = {pin_type = .Int, val_int = i32(rem)}
					}
				}
			} else if rb.pin_type == .F64 || rc.pin_type == .F64 {
				d := hot.slot_read_f64(rc)
				regs[ins.a] = {pin_type = .F64, val_f64 = abs(d) > 1e-12 ? math.mod(hot.slot_read_f64(rb), d) : 0.0}
			} else {
				d := hot.slot_read_f32(rc)
				regs[ins.a] = {pin_type = .Float, val_f32 = abs(d) > 1e-6 ? math.mod(hot.slot_read_f32(rb), d) : 0.0}
			}
		case .Num_Neg:
			rb := &regs[ins.b]
			if rb.pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = -hot.slot_read_vec4(rb)}
			} else if rb.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = -hot.slot_read_vec3(rb)}
			} else if rb.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = -hot.slot_read_vec2(rb)}
			} else if _vm_slot_is_int(rb.pin_type) {
				if rb.pin_type == .Int64 || rb.pin_type == .U64 {
					regs[ins.a] = {pin_type = .Int64, val_i64 = -hot.slot_read_i64(rb)}
				} else {
					regs[ins.a] = {pin_type = .Int, val_int = -hot.slot_read_int(rb)}
				}
			} else if rb.pin_type == .F64 {
				regs[ins.a] = {pin_type = .F64, val_f64 = -hot.slot_read_f64(rb)}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = -hot.slot_read_f32(rb)}
			}
		case .F32_Sin:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.sin(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Cos:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.cos(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Tan:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.tan(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Asin:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.asin(clamp(hot.slot_read_f32(&regs[ins.b]), f32(-1.0), f32(1.0)))}
		case .F32_Acos:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.acos(clamp(hot.slot_read_f32(&regs[ins.b]), f32(-1.0), f32(1.0)))}
		case .F32_Atan:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.atan(hot.slot_read_f32(&regs[ins.b]))}
		case .F32_Abs:
			rb := &regs[ins.b]
			#partial switch rb.pin_type {
			case .Vec2:
				v := hot.slot_read_vec2(rb)
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = {abs(v.x), abs(v.y)}}
			case .Vec3:
				v := hot.slot_read_vec3(rb)
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = {abs(v.x), abs(v.y), abs(v.z)}}
			case .Vec4:
				v := hot.slot_read_vec4(rb)
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = {abs(v.x), abs(v.y), abs(v.z), abs(v.w)}}
			case .Int, .I8, .I16:
				regs[ins.a] = {pin_type = .Int, val_int = abs(hot.slot_read_int(rb))}
			case .U8, .U16, .U32:
				regs[ins.a] = {pin_type = .U32, val_u32 = hot.slot_read_u32(rb)}
			case .Int64:
				regs[ins.a] = {pin_type = .Int64, val_i64 = abs(hot.slot_read_i64(rb))}
			case .U64:
				regs[ins.a] = {pin_type = .U64, val_u64 = hot.slot_read_u64(rb)}
			case .F64:
				regs[ins.a] = {pin_type = .F64, val_f64 = abs(hot.slot_read_f64(rb))}
			case:
				regs[ins.a] = {pin_type = .Float, val_f32 = abs(hot.slot_read_f32(rb))}
			}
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
		case .F32_Min, .F32_Max:
			rb, rc := &regs[ins.b], &regs[ins.c]
			is_min := ins.op == .F32_Min
			if rb.pin_type == .Vec4 || rc.pin_type == .Vec4 {
				va, vb := hot.slot_read_vec4(rb), hot.slot_read_vec4(rc)
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = is_min ? linalg.min(va, vb) : linalg.max(va, vb)}
			} else if rb.pin_type == .Vec3 || rc.pin_type == .Vec3 {
				va, vb := hot.slot_read_vec3(rb), hot.slot_read_vec3(rc)
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = is_min ? linalg.min(va, vb) : linalg.max(va, vb)}
			} else if rb.pin_type == .Vec2 || rc.pin_type == .Vec2 {
				va, vb := hot.slot_read_vec2(rb), hot.slot_read_vec2(rc)
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = is_min ? linalg.min(va, vb) : linalg.max(va, vb)}
			} else if _vm_slot_is_int(rb.pin_type) && _vm_slot_is_int(rc.pin_type) {
				if rb.pin_type == .U64 || rc.pin_type == .U64 {
					c, _ := _vm_cmp_slots(rb, rc)
					pick := (is_min ? (c <= 0) : (c >= 0)) ? rb : rc
					regs[ins.a] = pick^
				} else {
					ia, ib := hot.slot_read_i64(rb), hot.slot_read_i64(rc)
					mv := is_min ? min(ia, ib) : max(ia, ib)
					if rb.pin_type == .Int64 || rc.pin_type == .Int64 {
						regs[ins.a] = {pin_type = .Int64, val_i64 = mv}
					} else if rb.pin_type == .U32 || rc.pin_type == .U32 {
						regs[ins.a] = {pin_type = .U32, val_u32 = u32(mv)}
					} else {
						regs[ins.a] = {pin_type = .Int, val_int = i32(mv)}
					}
				}
			} else if rb.pin_type == .F64 || rc.pin_type == .F64 {
				da, db := hot.slot_read_f64(rb), hot.slot_read_f64(rc)
				regs[ins.a] = {pin_type = .F64, val_f64 = is_min ? min(da, db) : max(da, db)}
			} else {
				fa, fb := hot.slot_read_f32(rb), hot.slot_read_f32(rc)
				regs[ins.a] = {pin_type = .Float, val_f32 = is_min ? min(fa, fb) : max(fa, fb)}
			}
		case .F32_Pow:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.pow(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Atan2:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.atan2(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]))}
		case .F32_Clamp:
			rb, rc, rd := &regs[ins.b], &regs[ins.c], &regs[ins.imm]
			if rb.pin_type == .Vec4 {
				lo := rc.pin_type == .Vec4 ? hot.slot_read_vec4(rc) : [4]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
				hi := rd.pin_type == .Vec4 ? hot.slot_read_vec4(rd) : [4]f32{hot.slot_read_f32(rd), hot.slot_read_f32(rd), hot.slot_read_f32(rd), hot.slot_read_f32(rd)}
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = linalg.clamp(hot.slot_read_vec4(rb), lo, hi)}
			} else if rb.pin_type == .Vec3 {
				lo := rc.pin_type == .Vec3 ? hot.slot_read_vec3(rc) : [3]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
				hi := rd.pin_type == .Vec3 ? hot.slot_read_vec3(rd) : [3]f32{hot.slot_read_f32(rd), hot.slot_read_f32(rd), hot.slot_read_f32(rd)}
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.clamp(hot.slot_read_vec3(rb), lo, hi)}
			} else if rb.pin_type == .Vec2 {
				lo := rc.pin_type == .Vec2 ? hot.slot_read_vec2(rc) : [2]f32{hot.slot_read_f32(rc), hot.slot_read_f32(rc)}
				hi := rd.pin_type == .Vec2 ? hot.slot_read_vec2(rd) : [2]f32{hot.slot_read_f32(rd), hot.slot_read_f32(rd)}
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = linalg.clamp(hot.slot_read_vec2(rb), lo, hi)}
			} else if _vm_slot_is_int(rb.pin_type) && _vm_slot_is_int(rc.pin_type) && _vm_slot_is_int(rd.pin_type) {
				if rb.pin_type == .U64 || rc.pin_type == .U64 || rd.pin_type == .U64 {
					c_lo, _ := _vm_cmp_slots(rb, rc)
					if c_lo < 0 {
						regs[ins.a] = rc^
					} else {
						c_hi, _ := _vm_cmp_slots(rb, rd)
						regs[ins.a] = c_hi > 0 ? rd^ : rb^
					}
				} else {
					cv := clamp(hot.slot_read_i64(rb), hot.slot_read_i64(rc), hot.slot_read_i64(rd))
					if rb.pin_type == .Int64 || rc.pin_type == .Int64 || rd.pin_type == .Int64 {
						regs[ins.a] = {pin_type = .Int64, val_i64 = cv}
					} else if rb.pin_type == .U32 || rc.pin_type == .U32 || rd.pin_type == .U32 {
						regs[ins.a] = {pin_type = .U32, val_u32 = u32(cv)}
					} else {
						regs[ins.a] = {pin_type = .Int, val_int = i32(cv)}
					}
				}
			} else if rb.pin_type == .F64 || rc.pin_type == .F64 || rd.pin_type == .F64 {
				regs[ins.a] = {pin_type = .F64, val_f64 = clamp(hot.slot_read_f64(rb), hot.slot_read_f64(rc), hot.slot_read_f64(rd))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = clamp(hot.slot_read_f32(rb), hot.slot_read_f32(rc), hot.slot_read_f32(rd))}
			}
		case .F32_Lerp:
			rb, rc, rt := &regs[ins.b], &regs[ins.c], &regs[ins.imm]
			t_v := hot.slot_read_f32(rt)
			if rb.pin_type == .Vec4 || rc.pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = linalg.lerp(hot.slot_read_vec4(rb), hot.slot_read_vec4(rc), t_v)}
			} else if rb.pin_type == .Vec3 || rc.pin_type == .Vec3 {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.lerp(hot.slot_read_vec3(rb), hot.slot_read_vec3(rc), t_v)}
			} else if rb.pin_type == .Vec2 || rc.pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = linalg.lerp(hot.slot_read_vec2(rb), hot.slot_read_vec2(rc), t_v)}
			} else if rb.pin_type == .F64 || rc.pin_type == .F64 || rt.pin_type == .F64 {
				regs[ins.a] = {pin_type = .F64, val_f64 = math.lerp(hot.slot_read_f64(rb), hot.slot_read_f64(rc), hot.slot_read_f64(rt))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = math.lerp(hot.slot_read_f32(rb), hot.slot_read_f32(rc), t_v)}
			}
		case .F32_Sin_Wave:
			regs[ins.a] = {pin_type = .Float, val_f32 = math.sin(hot.slot_read_f32(&regs[ins.b]) * f32(math.TAU)) * hot.slot_read_f32(&regs[ins.c])}
		case .F32_Damp:
			regs[ins.a] = {pin_type = .Float, val_f32 = hot.damp_f32(hot.slot_read_f32(&regs[ins.b]), hot.slot_read_f32(&regs[ins.c]), 8.0, obj_dt)}

		case .Cmp_LT: c, ord := _vm_cmp_slots(&regs[ins.b], &regs[ins.c]); regs[ins.a] = {pin_type = .Bool, val_bool = ord && c <  0}
		case .Cmp_LE: c, ord := _vm_cmp_slots(&regs[ins.b], &regs[ins.c]); regs[ins.a] = {pin_type = .Bool, val_bool = ord && c <= 0}
		case .Cmp_GT: c, ord := _vm_cmp_slots(&regs[ins.b], &regs[ins.c]); regs[ins.a] = {pin_type = .Bool, val_bool = ord && c >  0}
		case .Cmp_GE: c, ord := _vm_cmp_slots(&regs[ins.b], &regs[ins.c]); regs[ins.a] = {pin_type = .Bool, val_bool = ord && c >= 0}
		case .Cmp_EQ: regs[ins.a] = {pin_type = .Bool, val_bool = _vm_slots_equal(&regs[ins.b], &regs[ins.c])}
		case .Cmp_NE: regs[ins.a] = {pin_type = .Bool, val_bool = !_vm_slots_equal(&regs[ins.b], &regs[ins.c])}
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
			refresh_tpos_ref(w, tH, regs, &tpos_ref_regs, ins.b)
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
			refresh_tpos_ref(w, tH, regs, &tpos_ref_regs, ins.a)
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
				_slot_write_to_ptr(ref_p, val_slot.pin_type, &val_slot, 0, bb)
			}
		case .Vec_Length:
			if regs[ins.b].pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec4(&regs[ins.b]))}
			} else if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec2(&regs[ins.b]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec3(&regs[ins.b]))}
			}
		case .Vec_Normalize:
			if regs[ins.b].pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Vec4, val_vec4 = linalg.normalize0(hot.slot_read_vec4(&regs[ins.b]))}
			} else if regs[ins.b].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Vec2, val_vec2 = linalg.normalize0(hot.slot_read_vec2(&regs[ins.b]))}
			} else {
				regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.normalize0(hot.slot_read_vec3(&regs[ins.b]))}
			}
		case .Vec_Dot:
			if regs[ins.b].pin_type == .Vec4 && regs[ins.c].pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.dot(hot.slot_read_vec4(&regs[ins.b]), hot.slot_read_vec4(&regs[ins.c]))}
			} else if regs[ins.b].pin_type == .Vec2 && regs[ins.c].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.dot(hot.slot_read_vec2(&regs[ins.b]), hot.slot_read_vec2(&regs[ins.c]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.dot(hot.slot_read_vec3(&regs[ins.b]), hot.slot_read_vec3(&regs[ins.c]))}
			}
		case .Vec_Cross:
			regs[ins.a] = {pin_type = .Vec3, val_vec3 = linalg.cross(hot.slot_read_vec3(&regs[ins.b]), hot.slot_read_vec3(&regs[ins.c]))}
		case .Vec_Distance:
			if regs[ins.b].pin_type == .Vec4 && regs[ins.c].pin_type == .Vec4 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec4(&regs[ins.b]) - hot.slot_read_vec4(&regs[ins.c]))}
			} else if regs[ins.b].pin_type == .Vec2 && regs[ins.c].pin_type == .Vec2 {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec2(&regs[ins.b]) - hot.slot_read_vec2(&regs[ins.c]))}
			} else {
				regs[ins.a] = {pin_type = .Float, val_f32 = linalg.length(hot.slot_read_vec3(&regs[ins.b]) - hot.slot_read_vec3(&regs[ins.c]))}
			}
		case .Cast_Slot:
			cs := _cast_hot_slot(regs[ins.b], hot.Hot_Pin_Type(ins.imm))
			if ins.c != 0 do cs.flags |= hot.HOT_SLOT_FLAG_SIGNED
			regs[ins.a] = cs

		case .Jump:
			pc = int(ins.imm)
		case .Jump_If_False:
			if !hot.slot_read_bool(&regs[ins.a]) do pc = int(ins.imm)
		case .Jump_If_True:
			if hot.slot_read_bool(&regs[ins.a]) do pc = int(ins.imm)

		case .Range_Loop_Init:
			first := i64(hot.slot_read_int(&regs[ins.b]))
			last  := i64(hot.slot_read_int(&regs[ins.c]))
			half_open := (ins.imm & 1) != 0
			reverse   := (ins.imm & 2) != 0
			end_inc   := half_open ? (last - 1) : last
			cur_i64   := reverse ? end_inc : first
			bound_i64 := reverse ? first : end_inc
			step_i: i32 = reverse ? -1 : 1
			regs[ins.a]     = {pin_type = .Int, val_int = i32(cur_i64)}
			regs[ins.a + 1] = {pin_type = .Int64, val_i64 = bound_i64}
			regs[ins.a + 2] = {pin_type = .Int64, val_i64 = cur_i64, slice_len = 0, slice_cap = step_i}

		case .Range_Loop_Check:
			cur_i64   := regs[ins.a + 2].val_i64
			bound_i64 := regs[ins.a + 1].val_i64
			step_i    := regs[ins.a + 2].slice_cap
			iters     := regs[ins.a + 2].slice_len
			loop_uid  := int(u32(ins.b) | (u32(ins.c) << 16))
			done := step_i > 0 ? (cur_i64 > bound_i64) : (cur_i64 < bound_i64)
			if done || int(iters) >= VG_MAX_LOOP_ITERATIONS {
				if !done {
					fuse_uid := loop_uid != 0 ? loop_uid : (last_uid > 0 ? last_uid : 1)
					visual_script_report_loop_fuse(tH, u32(fuse_uid))
				}
				// Release any blackboard loop slot mirrored for this VM loop.
				if vm_loop_depth > 0 && vm_loop_stack[vm_loop_depth - 1].node_uid == loop_uid {
					top := vm_loop_stack[vm_loop_depth - 1]
					vm_loop_depth -= 1
					if bb != nil && top.bb_slot >= 0 && top.bb_slot < len(bb.loop_indices) {
						bb.loop_indices[top.bb_slot].active   = false
						bb.loop_indices[top.bb_slot].elem_ptr = nil
					}
				}
				pc = int(ins.imm)
			} else {
				regs[ins.a] = {pin_type = .Int, val_int = i32(cur_i64)}
				regs[ins.a + 2].slice_len = iters + 1
				// Mirror active loop index into `bb.loop_indices` so legacy/domain nodes
				// invoked via `.Exec_Legacy_Chain` or `.Eval_Domain_Pure` read the real index.
				if bb != nil && loop_uid != 0 {
					slot := -1
					if vm_loop_depth > 0 && vm_loop_stack[vm_loop_depth - 1].node_uid == loop_uid {
						slot = vm_loop_stack[vm_loop_depth - 1].bb_slot
					} else {
						for &li, idx in bb.loop_indices {
							if !li.active {
								li = {node_uid = loop_uid, cur_idx = i32(cur_i64), active = true}
								slot = idx
								break
							}
						}
						if vm_loop_depth < len(vm_loop_stack) {
							vm_loop_stack[vm_loop_depth] = {node_uid = loop_uid, exit_pc = int(ins.imm), bb_slot = slot}
							vm_loop_depth += 1
						}
					}
					if slot >= 0 && slot < len(bb.loop_indices) {
						bb.loop_indices[slot].cur_idx = i32(cur_i64)
						bb.loop_indices[slot].active  = true
					}
				}
			}

		case .Range_Loop_Step:
			step_i := regs[ins.a + 2].slice_cap
			next_i64 := regs[ins.a + 2].val_i64 + i64(step_i)
			regs[ins.a + 2].val_i64 = next_i64
			regs[ins.a] = {pin_type = .Int, val_int = i32(next_i64)}
			pc = int(ins.imm)

		case .Range_Loop_Pop:
			loop_uid := int(u32(ins.b) | (u32(ins.c) << 16))
			if vm_loop_depth > 0 && (loop_uid == 0 || vm_loop_stack[vm_loop_depth - 1].node_uid == loop_uid) {
				vm_loop_depth -= 1
				top := vm_loop_stack[vm_loop_depth]
				if bb != nil && top.bb_slot >= 0 && top.bb_slot < len(bb.loop_indices) {
					bb.loop_indices[top.bb_slot].active   = false
					bb.loop_indices[top.bb_slot].elem_ptr = nil
				}
			}

		case .Get_Transform_Pos:
			tpos_ref_regs[ins.a] = false
			if w != nil {
				if t := pool_get(&w.transforms, Handle(tH)); t != nil {
					if ins.imm == 1 {
						regs[ins.a] = {pin_type = .Vec3, pass_mode = .By_Reference, val_vec3 = t.position, ref_ptr = &t.position}
						tpos_ref_regs[ins.a] = true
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
			cnt := min(int(ins.c & 0xFF), hot.HOT_MAX_ARGS)
			max_out := int(ins.c >> 8)
			if max_out <= 0 do max_out = 1
			for i in 0 ..< cnt {
				reg_idx := int(ins.b) + i
				if reg_idx < VG_VM_MAX_REGS {
					refresh_tpos_ref(w, tH, regs, &tpos_ref_regs, u16(reg_idx))
					frame.inputs[i] = regs[reg_idx]
				}
			}
			frame.input_count = i32(cnt)
			proc_name := prog.strings_pool[ins.imm]
			hot_proc_invoke(proc_name, tH, obj_dt, &frame)
			if entry_was_valid && !pool_valid(&w.transforms, Handle(tH)) do return
			_bb_sync_ref_string_slots_after_call(bb, &frame)
			out_cnt := clamp(int(frame.output_count), 0, min(len(frame.outputs), max_out))
			for oi in 0 ..< out_cnt {
				if int(ins.a) + oi < VG_VM_MAX_REGS {
					tpos_ref_regs[int(ins.a) + oi] = false
					regs[int(ins.a) + oi] = frame.outputs[oi]
				}
			}

		case .Record_Exec_UID:
			last_uid = int(ins.imm)
			_bb_record_exec_uid(bb, last_uid)

		case .Store_Live_Pin:
			_bb_set_live_pin(bb, int(ins.imm), int(ins.b), regs[ins.a])

		case .Eval_Domain_Pure:
			regs[ins.a] = _eval_pure_pin(g, bb, tH, raw_dt, int(ins.imm), int(ins.b), 0)

		case .Exec_Legacy_Chain:
			_eval_exec_chain_from_uid(g, bb, tH, raw_dt, int(ins.imm), call_depth)
			if entry_was_valid && !pool_valid(&w.transforms, Handle(tH)) do return
			if bb != nil {
				if bb.custom_returned do return
				if bb.loop_break_requested && vm_loop_depth > 0 {
					bb.loop_break_requested = false
					vm_loop_depth -= 1
					top := vm_loop_stack[vm_loop_depth]
					if top.bb_slot >= 0 && top.bb_slot < len(bb.loop_indices) {
						bb.loop_indices[top.bb_slot].active   = false
						bb.loop_indices[top.bb_slot].elem_ptr = nil
					}
					pc = top.exit_pc
					continue
				}
				if bb.loop_continue_requested && vm_loop_depth > 0 {
					bb.loop_continue_requested = false
					top := vm_loop_stack[vm_loop_depth - 1]
					if top.exit_pc > 0 && top.exit_pc - 1 < len(code) && code[top.exit_pc - 1].op == .Range_Loop_Step {
						pc = top.exit_pc - 1
						continue
					}
				}
			}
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
	// Never wipe an active outer `_vm_budget` on nested re-entry (e.g. hot proc -> delegate -> VM):
	// `_vm_exec_loop` tracks nesting via `_vm_budget.active`/`depth`, and sandbox fault recovery calls `vg_vm_reset_budget()`.
	eff_depth := max(call_depth, _vm_budget.depth)
	if eff_depth >= VG_VM_MAX_CALL_DEPTH {
		visual_script_report_loop_fuse(tH, u32(entry_node_uid > 0 ? entry_node_uid : 1))
		return true
	}
	prog, _ := vg_vm_ensure_compiled(g)
	if prog == nil || !prog.verified do return false
	entry, has_e := prog.entries[entry_node_uid]
	if !has_e do return false

	regs := &_vm_reg_frames[eff_depth]
	mem.zero(regs, size_of(regs^))
	defer mem.zero(regs, size_of(regs^))
	_vm_exec_loop(prog, g, bb, tH, raw_dt, entry.start_pc, regs, eff_depth)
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
	eff_depth := max(depth, _vm_budget.depth)
	if g == nil || n == nil || eff_depth >= VG_VM_MAX_CALL_DEPTH do return {}, false
	if out_pin_idx < 0 || out_pin_idx >= len(n.outputs) do return {}, false
	prog, _ := vg_vm_ensure_compiled(g)
	if prog == nil || !prog.verified do return {}, false
	entry, has_e := prog.pure_node_entries[n.uid]
	if !has_e do return {}, false

	// Map `out_pin_idx` to its data-output ordinal so multi-return pure nodes never alias output 0!
	data_out_i := 0
	if out_pin_idx > 0 {
		for op, opi in n.outputs {
			if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
			if opi == out_pin_idx do break
			data_out_i += 1
		}
	}
	if data_out_i < 0 || data_out_i >= int(max(entry.out_count, u16(1))) {
		return {}, false
	}

	regs := &_vm_reg_frames[eff_depth]
	mem.zero(regs, size_of(regs^))
	defer mem.zero(regs, size_of(regs^))
	prev_depth := _vm_budget.depth
	_vm_budget.depth = eff_depth + 1
	defer _vm_budget.depth = prev_depth
	slot_i := 0
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
		if slot_i >= int(entry.in_count) do break
		regs[int(entry.in_base_reg) + slot_i] = _eval_node_input(g, bb, tH, raw_dt, n, ipi, eff_depth + 1)
		slot_i += 1
	}
	_vm_exec_loop(prog, g, bb, tH, raw_dt, entry.start_pc, regs, eff_depth)
	return regs[int(entry.out_reg) + data_out_i], true
}

// Executes a standalone exec `Odin_Function_Node` / inline `Odin_Stmt_*` when reached via `.Exec_Legacy_Chain`.
// Returns `halted = true` when an inline statement block executed an early `return`.
vg_vm_exec_standalone_odin_node :: proc(
	g:          ^Visual_Graph,
	bb:         ^VG_Runtime_Blackboard,
	tH:         Transform_Handle,
	raw_dt:     f32,
	n:          ^VG_Node,
	call_depth: int,
) -> (ran: bool, halted: bool) {
	eff_depth := max(call_depth, _vm_budget.depth)
	if g == nil || n == nil || eff_depth >= VG_VM_MAX_CALL_DEPTH do return false, false
	prog, _ := vg_vm_ensure_compiled(g)
	if prog == nil || !prog.verified do return false, false
	entry, has_e := prog.pure_node_entries[n.uid]
	if !has_e do return false, false

	regs := &_vm_reg_frames[eff_depth]
	mem.zero(regs, size_of(regs^))
	defer mem.zero(regs, size_of(regs^))
	prev_depth := _vm_budget.depth
	_vm_budget.depth = eff_depth + 1
	defer _vm_budget.depth = prev_depth
	slot_i := 0
	for ip, ipi in n.inputs {
		if ip.pin_type == .Exec || ip.pin_type == .Delegate || ip.split_parent_name != "" do continue
		if slot_i >= int(entry.in_count) do break
		regs[int(entry.in_base_reg) + slot_i] = _eval_node_input(g, bb, tH, raw_dt, n, ipi, eff_depth + 1)
		slot_i += 1
	}
	_vm_exec_loop(prog, g, bb, tH, raw_dt, entry.start_pc, regs, eff_depth)
	if entry.loop_node_uid > 0 {
		ret_flag_reg := entry.loop_node_uid - 1
		if ret_flag_reg >= 0 && ret_flag_reg < VG_VM_MAX_REGS && regs[ret_flag_reg].val_f32 > 0.5 {
			return true, true
		}
	}
	out_i := 0
	for op, opi in n.outputs {
		if op.pin_type == .Exec || op.pin_type == .Delegate || op.split_parent_name != "" do continue
		if out_i >= int(entry.out_count) do break
		_bb_set_live_pin(bb, n.uid, opi, regs[int(entry.out_reg) + out_i])
		out_i += 1
	}
	return true, false
}

@(private = "file")
_vm_slots_equal :: proc(a, b: ^hot.Hot_Slot) -> bool {
	if a == nil || b == nil do return a == b
	pt := a.pin_type
	// If either side is a non-numeric domain type, compare using its exact typed reader (never f32!)
	if pt == .String || pt == .Asset || b.pin_type == .String || b.pin_type == .Asset {
		return hot.slot_read_string(a) == hot.slot_read_string(b)
	}
	if pt == .Entity || b.pin_type == .Entity {
		return hot.slot_read_entity(a) == hot.slot_read_entity(b)
	}
	if pt == .Raw_Ptr || b.pin_type == .Raw_Ptr {
		return hot.slot_read_rawptr(a) == hot.slot_read_rawptr(b)
	}
	if pt == .Gameplay_Tag || b.pin_type == .Gameplay_Tag {
		return hot.slot_read_tag(a) == hot.slot_read_tag(b)
	}
	if pt == .Delegate || b.pin_type == .Delegate {
		return hot.slot_read_delegate(a) == hot.slot_read_delegate(b)
	}
	if pt == .Vec2 || b.pin_type == .Vec2 {
		return hot.slot_read_vec2(a) == hot.slot_read_vec2(b)
	}
	if pt == .Vec3 || b.pin_type == .Vec3 {
		return hot.slot_read_vec3(a) == hot.slot_read_vec3(b)
	}
	if pt == .Vec4 || pt == .Quat || b.pin_type == .Vec4 || b.pin_type == .Quat {
		return hot.slot_read_vec4(a) == hot.slot_read_vec4(b)
	}
	if pt == .Bool && b.pin_type == .Bool {
		return hot.slot_read_bool(a) == hot.slot_read_bool(b)
	}
	if pt == .U64 || b.pin_type == .U64 || pt == .BitSet_U8 || b.pin_type == .BitSet_U8 {
		if pt == .Float || pt == .F64 || b.pin_type == .Float || b.pin_type == .F64 {
			return hot.slot_read_f64(a) == hot.slot_read_f64(b)
		}
		if (pt == .U64 || pt == .BitSet_U8) && b.pin_type != .U64 && b.pin_type != .BitSet_U8 {
			si := hot.slot_read_i64(b)
			if si < 0 do return false
			return hot.slot_read_u64(a) == u64(si)
		}
		if (b.pin_type == .U64 || b.pin_type == .BitSet_U8) && pt != .U64 && pt != .BitSet_U8 {
			si := hot.slot_read_i64(a)
			if si < 0 do return false
			return u64(si) == hot.slot_read_u64(b)
		}
		return hot.slot_read_u64(a) == hot.slot_read_u64(b)
	}
	if pt == .Int64 || b.pin_type == .Int64 {
		if pt == .Float || pt == .F64 || b.pin_type == .Float || b.pin_type == .F64 {
			return hot.slot_read_f64(a) == hot.slot_read_f64(b)
		}
		return hot.slot_read_i64(a) == hot.slot_read_i64(b)
	}
	if pt == .Int || pt == .U8 || pt == .I8 || pt == .U16 || pt == .I16 || pt == .U32 || pt == .Enum_U8 || pt == .BitSet_U8 {
		if b.pin_type != .Float && b.pin_type != .F64 {
			return hot.slot_read_i64(a) == hot.slot_read_i64(b)
		}
	}
	if pt == .F64 || b.pin_type == .F64 {
		return hot.slot_read_f64(a) == hot.slot_read_f64(b)
	}
	return hot.slot_read_f32(a) == hot.slot_read_f32(b)
}
