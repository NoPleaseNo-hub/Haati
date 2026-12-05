#+build !windows
package haati_launcher

import "core:fmt"

_show_error :: proc(_text_win: cstring16, text_cli: string) {
	fmt.eprintln(text_cli)
}

_show_start_error :: proc(editor_exe: string, perr: any) {
	fmt.eprintfln("Haati: failed to start %s: %v", editor_exe, perr)
}
