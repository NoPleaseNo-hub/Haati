package code_canvas

// =============================================================================
// LANGUAGE-AGNOSTIC SYNTAX & FOLDING PROFILES (`language_profile.odin`)
// =============================================================================
// Shared by Code Studio (Odin), Shader Studio V2 (GLSL), and any future
// text+graph studio built on `code_canvas`.

import "core:slice"
import thm "haati:editor/theme"

Syntax_Role :: thm.Studio_Syntax_Role

Syntax_Span :: struct {
	line:      int, // 1-based line number
	col_start: int, // 0-based byte offset within line
	col_end:   int, // 0-based exclusive byte offset within line
	role:      Syntax_Role,
}

Language_Profile :: struct {
	name:           string,
	line_comment:   string,
	tokenize_lines: proc(src: string, first_line, last_line: int, out: ^[dynamic]Syntax_Span),
	detect_folds:   proc(src: string, allocator := context.temp_allocator) -> []Fold_Region,
}

plain_language_profile :: proc() -> Language_Profile {
	return Language_Profile{
		name         = "Plain",
		line_comment = "//",
	}
}

glsl_language_profile :: proc() -> Language_Profile {
	return Language_Profile{
		name           = "GLSL",
		line_comment   = "//",
		tokenize_lines = tokenize_glsl_lines,
		detect_folds   = detect_glsl_fold_regions,
	}
}

@(private = "file")
_is_glsl_ident_start :: #force_inline proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'
}

@(private = "file")
_is_glsl_ident_cont :: #force_inline proc(b: byte) -> bool {
	return _is_glsl_ident_start(b) || (b >= '0' && b <= '9')
}

@(private = "file")
_is_glsl_keyword :: proc(tok: string) -> bool {
	switch tok {
	case "if", "else", "for", "while", "do", "switch", "case", "default",
	     "break", "continue", "return", "discard",
	     "struct", "in", "out", "inout", "uniform", "buffer", "shared", "const",
	     "layout", "flat", "smooth", "noperspective", "centroid", "sample",
	     "invariant", "precise", "coherent", "volatile", "restrict", "readonly", "writeonly",
	     "highp", "mediump", "lowp", "precision",
	     "true", "false":
		return true
	}
	return false
}

@(private = "file")
_is_glsl_type :: proc(tok: string) -> bool {
	switch tok {
	case "void", "bool", "int", "uint", "float", "double",
	     "vec2", "vec3", "vec4", "dvec2", "dvec3", "dvec4",
	     "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4", "bvec2", "bvec3", "bvec4",
	     "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4",
	     "mat3x2", "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4",
	     "sampler1D", "sampler2D", "sampler3D", "samplerCube", "sampler2DShadow", "sampler2DArray",
	     "isampler2D", "usampler2D", "image2D", "uimage2D", "iimage2D",
	     "Surface_Input", "Surface_Output", "MaterialUBO":
		return true
	}
	return false
}

@(private = "file")
_is_glsl_builtin_call :: proc(tok: string) -> bool {
	switch tok {
	case "radians", "degrees", "sin", "cos", "tan", "asin", "acos", "atan",
	     "pow", "exp", "log", "exp2", "log2", "sqrt", "inversesqrt",
	     "abs", "sign", "floor", "trunc", "round", "ceil", "fract", "mod",
	     "min", "max", "clamp", "mix", "step", "smoothstep",
	     "length", "distance", "dot", "cross", "normalize", "faceforward", "reflect", "refract",
	     "texture", "textureLod", "textureGrad", "textureSize", "texelFetch",
	     "dFdx", "dFdy", "fwidth", "transpose", "inverse", "determinant":
		return true
	}
	return false
}

// Fast single-pass GLSL 450 syntax highlighter for `[first_line..=last_line]` (1-based inclusive).
// Tracks `/* ... */` multi-line block comments from file start so scrolled viewports stay accurate.
tokenize_glsl_lines :: proc(src: string, first_line, last_line: int, out: ^[dynamic]Syntax_Span) {
	if out == nil || len(src) == 0 do return
	lo_line := max(first_line, 1)
	hi_line := last_line >= lo_line ? last_line : max(int)

	n := len(src)
	line := 1
	line_start := 0
	in_block_comment := false
	i := 0
	for i < n && line <= hi_line {
		if src[i] == '\n' {
			line += 1
			i += 1
			line_start = i
			continue
		}
		emit := line >= lo_line
		if in_block_comment {
			seg_s := i - line_start
			for i < n && src[i] != '\n' {
				if src[i] == '*' && i + 1 < n && src[i + 1] == '/' {
					i += 2
					in_block_comment = false
					break
				}
				i += 1
			}
			if emit && i - line_start > seg_s {
				append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .Comment})
			}
			continue
		}
		c := src[i]
		// Preprocessor directives (`#version`, `#include`, `#define`, `#ifdef`, ...)
		if c == '#' {
			seg_s := i - line_start
			for i < n && src[i] != '\n' {
				if src[i] == '/' && i + 1 < n && (src[i + 1] == '/' || src[i + 1] == '*') do break
				if src[i] == '"' {
					if emit && i - line_start > seg_s {
						append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .Attribute})
					}
					str_s := i - line_start
					i += 1
					for i < n && src[i] != '\n' && src[i] != '"' {
						if src[i] == '\\' && i + 1 < n && src[i + 1] != '\n' do i += 1
						i += 1
					}
					if i < n && src[i] == '"' do i += 1
					if emit do append(out, Syntax_Span{line = line, col_start = str_s, col_end = i - line_start, role = .String})
					seg_s = i - line_start
					continue
				}
				i += 1
			}
			if emit && i - line_start > seg_s {
				append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .Attribute})
			}
			continue
		}
		// Line comment `//` or doc tag `/// @mat_node`
		if c == '/' && i + 1 < n && src[i + 1] == '/' {
			seg_s := i - line_start
			is_doc_tag := i + 2 < n && src[i + 2] == '/'
			for i < n && src[i] != '\n' do i += 1
			if emit {
				append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = is_doc_tag ? .Attribute : .Comment})
			}
			continue
		}
		// Block comment `/* ... */`
		if c == '/' && i + 1 < n && src[i + 1] == '*' {
			seg_s := i - line_start
			i += 2
			in_block_comment = true
			for i < n && src[i] != '\n' {
				if src[i] == '*' && i + 1 < n && src[i + 1] == '/' {
					i += 2
					in_block_comment = false
					break
				}
				i += 1
			}
			if emit {
				append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .Comment})
			}
			continue
		}
		// String literal
		if c == '"' {
			seg_s := i - line_start
			i += 1
			for i < n && src[i] != '\n' && src[i] != '"' {
				if src[i] == '\\' && i + 1 < n && src[i + 1] != '\n' do i += 1
				i += 1
			}
			if i < n && src[i] == '"' do i += 1
			if emit do append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .String})
			continue
		}
		// Numbers (hex, float, scientific, `u`/`f` suffix)
		if (c >= '0' && c <= '9') || (c == '.' && i + 1 < n && src[i + 1] >= '0' && src[i + 1] <= '9') {
			seg_s := i - line_start
			i += 1
			for i < n {
				b := src[i]
				if (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F') ||
				   b == '.' || b == 'x' || b == 'X' || b == 'u' || b == 'U' || b == 'f' || b == 'F' {
					i += 1
				} else if (b == '+' || b == '-') && i > 0 && (src[i - 1] == 'e' || src[i - 1] == 'E') {
					i += 1
				} else {
					break
				}
			}
			if emit do append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = .Number})
			continue
		}
		// Identifiers, keywords, types, calls
		if _is_glsl_ident_start(c) {
			seg_s := i - line_start
			tok_s := i
			i += 1
			for i < n && _is_glsl_ident_cont(src[i]) do i += 1
			if emit {
				tok := src[tok_s:i]
				role := Syntax_Role.Plain
				if _is_glsl_keyword(tok) {
					role = .Keyword
				} else if _is_glsl_type(tok) {
					role = .Type
				} else if _is_glsl_builtin_call(tok) {
					role = .Call
				} else {
					k := i
					for k < n && (src[k] == ' ' || src[k] == '\t') do k += 1
					if k < n && src[k] == '(' {
						role = .Call
					}
				}
				if role != .Plain {
					append(out, Syntax_Span{line = line, col_start = seg_s, col_end = i - line_start, role = role})
				}
			}
			continue
		}
		// Operators
		switch c {
		case '+', '-', '*', '/', '%', '=', '!', '<', '>', '&', '|', '^', '~', '?', ':':
			if emit {
				append(out, Syntax_Span{line = line, col_start = i - line_start, col_end = i - line_start + 1, role = .Operator})
			}
		}
		i += 1
	}
}

// Brace-based multi-line fold detector for GLSL (skips `//` and `/* ... */` comments & strings).
detect_glsl_fold_regions :: proc(src: string, allocator := context.temp_allocator) -> []Fold_Region {
	if len(src) == 0 do return nil
	out := make([dynamic]Fold_Region, 0, 16, allocator)
	stack := make([dynamic]int, 0, 16, context.temp_allocator)

	n := len(src)
	line := 1
	in_block := false
	i := 0
	for i < n {
		c := src[i]
		if c == '\n' {
			line += 1
			i += 1
			continue
		}
		if in_block {
			if c == '*' && i + 1 < n && src[i + 1] == '/' {
				in_block = false
				i += 2
				continue
			}
			i += 1
			continue
		}
		if c == '/' && i + 1 < n && src[i + 1] == '/' {
			for i < n && src[i] != '\n' do i += 1
			continue
		}
		if c == '/' && i + 1 < n && src[i + 1] == '*' {
			in_block = true
			i += 2
			continue
		}
		if c == '"' {
			i += 1
			for i < n && src[i] != '\n' && src[i] != '"' {
				if src[i] == '\\' && i + 1 < n && src[i + 1] != '\n' do i += 1
				i += 1
			}
			if i < n && src[i] == '"' do i += 1
			continue
		}
		if c == '{' {
			append(&stack, line)
		} else if c == '}' && len(stack) > 0 {
			st_ln := pop(&stack)
			if line > st_ln {
				append(&out, Fold_Region{start_line = st_ln, end_line = line})
			}
		}
		i += 1
	}
	slice.sort_by(out[:], proc(a, b: Fold_Region) -> bool {
		if a.start_line != b.start_line do return a.start_line < b.start_line
		return a.end_line > b.end_line
	})
	return out[:]
}
