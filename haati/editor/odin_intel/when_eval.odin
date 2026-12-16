package odin_intel

// =============================================================================
// COMPILE-TIME `when` EVALUATOR (`when_eval.odin`)
// =============================================================================
// Evaluates Odin `when` conditions (`ODIN_OS == .Windows`, `ODIN_ARCH`,
// `ODIN_DEBUG`, `ODIN_TEST`, `!`, `&&`, `||`, `==`, `!=`, `<`, `>`, integer &
// string literals, and package-level constants) so AST collection includes
// the active platform branch and skips inactive OS branches cleanly.

import "core:odin/ast"
import "core:strconv"
import "core:strings"

When_Value :: union {
	bool,
	int,
	string,
}

When_Env :: struct {
	os_name:   string, // e.g. "Windows", "Linux", "Darwin"
	arch_name: string, // e.g. "amd64", "arm64"
	is_debug:  bool,
	is_test:   bool,
	consts:    map[string]When_Value,
}

make_default_when_env :: proc(allocator := context.temp_allocator) -> When_Env {
	os_s := "Windows"
	when ODIN_OS == .Linux       { os_s = "Linux" }
	when ODIN_OS == .Darwin      { os_s = "Darwin" }
	when ODIN_OS == .FreeBSD     { os_s = "FreeBSD" }
	when ODIN_OS == .OpenBSD     { os_s = "OpenBSD" }
	when ODIN_OS == .NetBSD      { os_s = "NetBSD" }
	when ODIN_OS == .WASI        { os_s = "WASI" }
	when ODIN_OS == .JS          { os_s = "JS" }
	when ODIN_OS == .Freestanding{ os_s = "Freestanding" }

	arch_s := "amd64"
	when ODIN_ARCH == .arm64     { arch_s = "arm64" }
	when ODIN_ARCH == .i386      { arch_s = "i386" }
	when ODIN_ARCH == .arm32     { arch_s = "arm32" }
	when ODIN_ARCH == .wasm32    { arch_s = "wasm32" }
	when ODIN_ARCH == .wasm64p32 { arch_s = "wasm64p32" }
	when ODIN_ARCH == .riscv64   { arch_s = "riscv64" }

	return When_Env{
		os_name   = os_s,
		arch_name = arch_s,
		is_debug  = ODIN_DEBUG,
		is_test   = false,
		consts    = make(map[string]When_Value, 16, allocator),
	}
}

eval_when_cond :: proc(env: ^When_Env, expr: ^ast.Expr) -> bool {
	val, ok := eval_when_expr(env, expr)
	if !ok do return false
	if b, is_b := val.(bool); is_b do return b
	return false
}

eval_when_expr :: proc(env: ^When_Env, expr: ^ast.Expr) -> (When_Value, bool) {
	if expr == nil do return false, false
	#partial switch e in expr.derived_expr {
	case ^ast.Paren_Expr:
		return eval_when_expr(env, e.expr)

	case ^ast.Ident:
		switch e.name {
		case "true":       return true, true
		case "false":      return false, true
		case "ODIN_OS":    return env != nil ? env.os_name : "Windows", true
		case "ODIN_ARCH":  return env != nil ? env.arch_name : "amd64", true
		case "ODIN_DEBUG": return env != nil ? env.is_debug : false, true
		case "ODIN_TEST":  return env != nil ? env.is_test : false, true
		case "ODIN_ENDIAN":return "Little", true
		}
		if env != nil && env.consts != nil {
			if v, has := env.consts[e.name]; has {
				return v, true
			}
		}
		return false, false

	case ^ast.Implicit_Selector_Expr:
		if e.field != nil {
			return e.field.name, true
		}
		return "", false

	case ^ast.Basic_Lit:
		#partial switch e.tok.kind {
		case .Integer:
			if v, ok := strconv.parse_int(e.tok.text); ok do return v, true
		case .String:
			s := e.tok.text
			if len(s) >= 2 && (s[0] == '"' || s[0] == '`') {
				return s[1 : len(s) - 1], true
			}
			return s, true
		}
		return false, false

	case ^ast.Unary_Expr:
		v, ok := eval_when_expr(env, e.expr)
		if !ok do return false, false
		#partial switch e.op.kind {
		case .Not:
			if b, is_b := v.(bool); is_b do return !b, true
		case .Sub:
			if iv, is_i := v.(int); is_i do return -iv, true
		case .Add:
			if iv, is_i := v.(int); is_i do return iv, true
		}
		return false, false

	case ^ast.Binary_Expr:
		lv, lok := eval_when_expr(env, e.left)
		// Short-circuit `&&` / `||`
		if e.op.kind == .Cmp_And {
			if lb, is_b := lv.(bool); lok && is_b && !lb do return false, true
			rv, rok := eval_when_expr(env, e.right)
			if !lok || !rok do return false, false
			lb, is_lb := lv.(bool)
			rb, is_rb := rv.(bool)
			if is_lb && is_rb do return lb && rb, true
			return false, false
		}
		if e.op.kind == .Cmp_Or {
			if lb, is_b := lv.(bool); lok && is_b && lb do return true, true
			rv, rok := eval_when_expr(env, e.right)
			if !rok do return false, false
			if rb, is_rb := rv.(bool); is_rb do return rb, true
			return false, false
		}
		rv, rok := eval_when_expr(env, e.right)
		if !lok || !rok do return false, false

		switch l in lv {
		case string:
			if r, ok_r := rv.(string); ok_r {
				#partial switch e.op.kind {
				case .Cmp_Eq:     return strings.equal_fold(l, r), true
				case .Not_Eq:     return !strings.equal_fold(l, r), true
				}
			}
		case int:
			if r, ok_r := rv.(int); ok_r {
				#partial switch e.op.kind {
				case .Cmp_Eq: return l == r, true
				case .Not_Eq: return l != r, true
				case .Lt:     return l < r, true
				case .Lt_Eq:  return l <= r, true
				case .Gt:     return l > r, true
				case .Gt_Eq:  return l >= r, true
				case .Add:    return l + r, true
				case .Sub:    return l - r, true
				case .Mul:    return l * r, true
				case .Quo:    if r != 0 && !(l == min(int) && r == -1) do return l / r, true
				}
			}
		case bool:
			if r, ok_r := rv.(bool); ok_r {
				#partial switch e.op.kind {
				case .Cmp_Eq: return l == r, true
				case .Not_Eq: return l != r, true
				}
			}
		}
	}
	return false, false
}

// Checks Odin filename OS build suffix rules (`*_linux.odin`, `*_darwin.odin`, `*_windows.odin`, `*_unix.odin`, etc.)
// so package indexing skips foreign-OS files just like the Odin compiler does!
file_matches_target_os :: proc(filename: string, env: ^When_Env) -> bool {
	stem := strings.trim_suffix(filename, ".odin")
	os_target := env != nil ? env.os_name : "Windows"

	// Extract trailing `_tag` segments (up to 2 suffixes like `_windows_amd64`)
	us := strings.last_index_byte(stem, '_')
	if us < 0 do return true
	tag := strings.to_lower(stem[us + 1:], context.temp_allocator)

	// Skip architecture mismatches if specified
	switch tag {
	case "amd64", "arm64", "i386", "arm32", "wasm32", "wasm64p32", "riscv64":
		arch_t := env != nil ? env.arch_name : "amd64"
		if !strings.equal_fold(tag, arch_t) do return false
		// Check preceding OS tag too (e.g. `foo_linux_amd64.odin`)
		stem = stem[:us]
		us = strings.last_index_byte(stem, '_')
		if us < 0 do return true
		tag = strings.to_lower(stem[us + 1:], context.temp_allocator)
	}

	switch tag {
	case "windows":      return os_target == "Windows"
	case "linux":        return os_target == "Linux"
	case "darwin":       return os_target == "Darwin"
	case "freebsd":      return os_target == "FreeBSD"
	case "openbsd":      return os_target == "OpenBSD"
	case "netbsd":       return os_target == "NetBSD"
	case "wasi":         return os_target == "WASI"
	case "js":           return os_target == "JS"
	case "freestanding": return os_target == "Freestanding"
	case "unix", "posix":
		return os_target == "Linux" || os_target == "Darwin" || os_target == "FreeBSD" || os_target == "OpenBSD" || os_target == "NetBSD"
	}
	return true
}
