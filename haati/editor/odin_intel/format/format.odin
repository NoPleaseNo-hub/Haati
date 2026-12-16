// Adapted from DanielGavin/ols (MIT License; see haati/editor/odin_intel/builtins_data/LICENSE-OLS.txt).
// Zero-JSON pure-Odin AST formatter entry point (`format.odin`).
package odin_fmt

import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:strings"
import "haati:engine/core"

Format_Config :: Config

DEFAULT_FORMAT_CONFIG :: Config{
	character_width           = 100,
	spaces                    = 4,
	newline_limit             = 2,
	tabs                      = true,
	tabs_width                = 4,
	convert_do                = false,
	brace_style               = ._1TBS,
	indent_cases              = false,
	newline_style             = .LF,
	sort_imports              = true,
	inline_single_stmt_case   = false,
	spaces_around_colons      = false,
}

// Formats Odin source code using the full AST-aware Wadler-Lindig `odinfmt` printer
// inside an isolated temporary `virtual.Arena` (zero leaks, zero JSON, preserves comments
// and raw strings!). Returns `(source, false)` if the buffer has syntax errors.
format_odin_source :: proc(
	source:    string,
	config    := DEFAULT_FORMAT_CONFIG,
	filepath  := "<buffer>.odin",
	allocator := context.temp_allocator,
) -> (formatted: string, ok: bool) {
	if len(strings.trim_space(source)) == 0 {
		return strings.clone(source, allocator), true
	}
	if exceeded, _, _ := core.odin_exceeds_parse_nesting_depth(source, core.MAX_ODIN_PARSE_NESTING_DEPTH); exceeded {
		return strings.clone(source, allocator), false
	}

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return strings.clone(source, allocator), false
	}
	defer virtual.arena_destroy(&arena)
	aa := virtual.arena_allocator(&arena)

	cfg := config
	cfg.newline_limit = clamp(cfg.newline_limit, 0, 16)
	cfg.spaces        = clamp(cfg.spaces, 1, 16)

	prev_a := context.allocator
	context.allocator = aa
	defer context.allocator = prev_a

	pkg := ast.Package{kind = .Normal}
	file := ast.File{
		pkg      = &pkg,
		src      = source,
		fullpath = filepath,
	}

	p := parser.default_parser({.Optional_Semicolons})
	p.err  = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}
	p.warn = proc(pos: tokenizer.Pos, msg: string, args: ..any) {}

	if !parser.parse_file(&p, &file) || file.syntax_error_count > 0 {
		return strings.clone(source, allocator), false
	}

	prnt := make_printer(cfg, aa)
	out := print(&prnt, &file)
	if prnt.errored_out || len(out) == 0 {
		return strings.clone(source, allocator), false
	}
	return strings.clone(out, allocator), true
}
