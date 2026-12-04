package inspector

import "core:fmt"
import "core:strings"
import im "haati:external/odin-imgui"
import "../../engine"
import "haati:editor/widgets"

@(private = "file")
_tag_create_buf: [128]u8

@(property_drawer={type = engine.Gameplay_Tag, priority = 0})
draw_gameplay_tag_property :: proc(ptr: rawptr, tid: typeid, label: cstring) {
	_ = tid
	tag_ptr := cast(^engine.Gameplay_Tag)ptr
	if tag_ptr == nil do return

	tag_val := tag_ptr^
	tag_name := engine.gameplay_tag_name(tag_val)
	has_value := tag_val != engine.GAMEPLAY_TAG_NONE && tag_name != ""
	display := has_value ? tag_name : "None"

	popup_id := strings.clone_to_cstring(
		fmt.tprintf("gameplay_tag_picker##%s_%p", label, ptr), context.temp_allocator,
	)

	value_clicked, cleared: bool
	if _picker_field_row(label, display, has_value, &value_clicked, &cleared) {
		widgets.buf_clear(_tag_create_buf[:])
		im.OpenPopup(popup_id)
	}
	if cleared {
		tag_ptr^ = engine.GAMEPLAY_TAG_NONE
		mark_inspector_changed()
	}

	if im.BeginPopup(popup_id) {
		search := _picker_search_bar()
		if im.Selectable("None (Clear)") {
			tag_ptr^ = engine.GAMEPLAY_TAG_NONE
			mark_inspector_changed()
			im.CloseCurrentPopup()
		}
		im.Separator()

		// Inline "Create / Intern Tag" input (e.g. Status.Debuff.Burn)
		im.SetNextItemWidth(175)
		submitted := im.InputTextWithHint(
			"##new_tag_name",
			"New Tag (e.g. Status.Burn)",
			cstring(raw_data(_tag_create_buf[:])),
			len(_tag_create_buf),
			{.EnterReturnsTrue},
		)
		im.SameLine()
		if im.Button("+##intern_tag") || submitted {
			candidate := strings.trim_space(string(cstring(raw_data(_tag_create_buf[:]))))
			if candidate != "" {
				tag_ptr^ = engine.gameplay_tag_make(candidate)
				mark_inspector_changed()
				widgets.buf_clear(_tag_create_buf[:])
				im.CloseCurrentPopup()
			}
		}
		im.Separator()

		all_tags := engine.gameplay_tag_list_all(context.temp_allocator)
		shown := 0
		if im.BeginChild("##gameplay_tag_scroll", {260, 180}) {
			for t in all_tags {
				tname := engine.gameplay_tag_name(t)
				if tname == "" do continue
				if !widgets.search_match(tname, search) do continue
				shown += 1
				is_cur := t == tag_val
				row_c := strings.clone_to_cstring(
					fmt.tprintf("%s##tag_%u", tname, u32(t)), context.temp_allocator,
				)
				if im.Selectable(row_c, is_cur) {
					tag_ptr^ = t
					mark_inspector_changed()
					im.CloseCurrentPopup()
				}
			}
			if shown == 0 {
				im.TextDisabledUnformatted("(no matching tags — type above to create)")
			}
		}
		im.EndChild()
		im.EndPopup()
	}
}
