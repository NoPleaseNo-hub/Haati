package editor

// macOS Dock icon + Dark Aqua appearance for the editor binary.
// Applies `NSAppearanceNameDarkAqua` to `NSApplication` so window titlebars
// stay dark even when macOS system appearance is set to Light Mode.

import "base:intrinsics"
import "core:os"
import NS "core:sys/darwin/Foundation"

@(private = "file")
msgSend :: intrinsics.objc_send

@(objc_class = "NSAppearance")
@(private = "file")
_Mac_NSAppearance :: struct {
	using _: NS.Object,
}

set_dock_icon :: proc(image_path: string) {
	app := NS.Application_sharedApplication()
	if app == nil do return

	dark_name := NS.String_initWithOdinString(NS.String_alloc(), "NSAppearanceNameDarkAqua")
	if dark_name != nil {
		app_cls := msgSend(^_Mac_NSAppearance, _Mac_NSAppearance, "appearanceNamed:", dark_name)
		if app_cls != nil {
			msgSend(nil, app, "setAppearance:", app_cls)
		}
	}

	if len(image_path) == 0 || !os.exists(image_path) do return
	ns_path := NS.String_initWithOdinString(NS.String_alloc(), image_path)
	img := msgSend(^NS.Image, NS.Image_alloc(), "initWithContentsOfFile:", ns_path)
	if img != nil {
		msgSend(nil, app, "setApplicationIconImage:", img)
	}
}
