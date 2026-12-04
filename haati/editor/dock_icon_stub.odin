#+build !darwin
package editor

import "core:os"
import "core:strings"
import sdl "vendor:sdl3"
import stbi "vendor:stb/image"
import gfx "haati:engine/gfx"

@(private = "file")
_EMBEDDED_ICON_PNG := #load("../../EditorIcon.png")

// Sets the native OS window and taskbar icon on Windows and Linux/SteamOS via SDL3,
// falling back to the embedded `EditorIcon.png` bytes when launched outside the repo root.
set_dock_icon :: proc(image_path: string) {
	win := gfx.window()
	if win == nil do return
	w, h, channels: i32
	pixels: [^]byte = nil
	if len(image_path) > 0 && os.exists(image_path) {
		cpath := strings.clone_to_cstring(image_path, context.temp_allocator)
		pixels = stbi.load(cpath, &w, &h, &channels, 4)
	}
	if pixels == nil && len(_EMBEDDED_ICON_PNG) > 0 {
		pixels = stbi.load_from_memory(raw_data(_EMBEDDED_ICON_PNG), i32(len(_EMBEDDED_ICON_PNG)), &w, &h, &channels, 4)
	}
	if pixels == nil do return
	defer stbi.image_free(pixels)
	surface := sdl.CreateSurfaceFrom(w, h, .RGBA32, pixels, w * 4)
	if surface != nil {
		_ = sdl.SetWindowIcon(win, surface)
		sdl.DestroySurface(surface)
	}
}
