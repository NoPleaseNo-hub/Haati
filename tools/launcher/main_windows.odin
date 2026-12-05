#+build windows
package haati_launcher

import "core:fmt"
import win "core:sys/windows"

foreign import user32 "system:User32.lib"

@(default_calling_convention = "system")
foreign user32 {
	MessageBoxW :: proc(hWnd: rawptr, lpText: cstring16, lpCaption: cstring16, uType: u32) -> i32 ---
}

MB_ICONERROR :: 0x00000010

_show_error :: proc(text_win: cstring16, _text_cli: string) {
	_ = MessageBoxW(nil, text_win, "Haati Engine", MB_ICONERROR)
}

_show_start_error :: proc(editor_exe: string, perr: any) {
	msg := fmt.tprintf("Failed to start %s:\n%v", editor_exe, perr)
	_ = MessageBoxW(nil, cstring16(win.utf8_to_wstring(msg, context.temp_allocator)), "Haati Engine", MB_ICONERROR)
}
