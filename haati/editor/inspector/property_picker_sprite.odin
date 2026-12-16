package inspector

// Reusable Sprite object row (Unity's sprite picker): the reference is
// PPtr{texture guid, slice id 0 = whole texture}, the row shows
// "texture/slice", the popup lists every pickable sprite flat (Single-mode
// textures as their one sprite, sliced textures contributing their slices),
// and the field accepts texture drops (whole) and ASSET_PPTR sub-asset drops
// (exact slice). Slices are engine data (TextureSettings), so any package's
// editor half can use this row — SpriteRenderer does.
//
// Returns changed=true after writing `ref` — the caller commits (undo mark +
// override recording with its own property path).

import "core:encoding/uuid"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import im "haati:external/odin-imgui"
import "../../engine"
import gfx "../../engine/gfx"

_SPRITE_REF_EXTS := [?]string{".png", ".jpg", ".jpeg", ".bmp"}

_sprite_ref_is_texture :: proc(path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	for e in _SPRITE_REF_EXTS do if ext == e do return true
	return false
}

sprite_ref_display :: proc(ref: engine.PPtr) -> string {
	if engine.asset_guid_is_empty(ref.guid) do return "None"
	path, pok := engine.asset_db_get_path(uuid.Identifier(ref.guid))
	if !pok do return fmt.tprintf("%v", ref.guid)
	base := filepath.stem(filepath.base(path))
	if ref.local_id == 0 do return base
	if tex, tok := engine.texture_load(ref.guid); tok {
		if s, found := engine.texture_sprite_rect(tex, ref.local_id); found {
			return fmt.tprintf("%s/%s", base, s.name)
		}
	}
	return fmt.tprintf("%s/(missing)", base)
}

sprite_ref_row :: proc(label: cstring, ref: ^engine.PPtr) -> (changed: bool) {
	has_value := !engine.asset_guid_is_empty(ref.guid)
	display := sprite_ref_display(ref^)

	value_clicked, value_double, cleared: bool
	dropped: string
	dropped_ref: engine.PPtr
	dropped_ref_ok: bool
	popup_id := fmt.ctprintf("sprite_ref_picker##%s", label)
	if _picker_field_row(label, display, has_value, &value_clicked, &cleared, &value_double, &dropped, &dropped_ref, &dropped_ref_ok) {
		im.OpenPopup(popup_id)
	}
	if value_clicked && has_value {
		engine.inspector_request_ping_asset(ref.guid)
	}
	if cleared {
		ref^ = {}
		changed = true
	}
	// A texture drop assigns its whole-texture sprite, a sub-asset drop (a
	// slice row from the project window) the exact slice.
	if dropped != "" && _sprite_ref_is_texture(dropped) {
		if guid, gok := engine.asset_db_get_guid(dropped); gok {
			ref^ = engine.PPtr{guid = engine.Asset_GUID(guid)}
			changed = true
		}
	}
	if dropped_ref_ok {
		if path, pok := engine.asset_db_get_path(uuid.Identifier(dropped_ref.guid)); pok && _sprite_ref_is_texture(path) {
			ref^ = dropped_ref
			changed = true
		}
	}

	im.SetNextWindowSizeConstraints({520, 340}, {660, 480})
	if im.BeginPopup(popup_id) {
		search := _picker_search_bar()
		items := _collect_sprite_picker_items()
		res := draw_asset_picker_panel("sprite_picker_panel", items[:], search, Asset_Picker_Opts{
			show_none   = true,
			show_locate = has_value,
			current     = ref^,
			popup_h     = 300,
		})
		if res.cleared {
			ref^ = {}
			changed = true
		}
		if res.locate_clicked && has_value {
			engine.inspector_request_ping_asset(ref.guid)
		}
		if res.has_picked {
			ref^ = res.picked
			changed = true
		}
		im.EndPopup()
	}
	return changed
}

// Collects every pickable sprite (whole texture or slice) WITHOUT synchronously
// decoding uncached textures on the main thread!
@(private = "file")
_collect_sprite_picker_items :: proc() -> [dynamic]Asset_Picker_Item {
	items := make([dynamic]Asset_Picker_Item, 0, 48, context.temp_allocator)
	for path, raw_guid in engine.asset_db.path_to_guid {
		if !_sprite_ref_is_texture(path) do continue
		guid := engine.Asset_GUID(raw_guid)
		base := filepath.stem(filepath.base(path))
		ext := filepath.ext(path)

		// Read slice rects from resident texture_cache first, else lightweight import settings
		listed := false
		if tex, cached := &engine.texture_cache[guid]; cached && tex != nil {
			tex_id: im.TextureID = tex.gfx != nil ? im.TextureID(uintptr(gfx.texture_imgui_id(tex.gfx))) : 0
			for s in tex.sprites {
				if s.id == 0 do continue
				listed = true
				uv0 := [2]f32{0, 0}
				uv1 := [2]f32{1, 1}
				has_uv := false
				if tex.width > 0 && tex.height > 0 && s.rect[2] > 0 && s.rect[3] > 0 {
					w := f32(tex.width)
					h := f32(tex.height)
					uv0 = {s.rect[0] / w, s.rect[1] / h}
					uv1 = {(s.rect[0] + s.rect[2]) / w, (s.rect[1] + s.rect[3]) / h}
					has_uv = true
				}
				append(&items, Asset_Picker_Item{
					path       = path,
					label      = fmt.tprintf("%s / %s", base, s.name),
					sub_label  = fmt.tprintf("Slice %.0fx%.0f", s.rect[2], s.rect[3]),
					ext        = ext,
					entry      = engine.PPtr{guid = guid, local_id = s.id},
					uv0        = uv0,
					uv1        = uv1,
					has_uv     = has_uv,
					direct_tex = tex_id,
				})
			}
			if !listed {
				append(&items, Asset_Picker_Item{
					path       = path,
					label      = base,
					sub_label  = tex.width > 0 ? fmt.tprintf("%dx%d px", tex.width, tex.height) : "",
					ext        = ext,
					entry      = engine.PPtr{guid = guid},
					direct_tex = tex_id,
				})
			}
			continue
		}

		if settings, sok := engine.asset_pipeline_get_settings(path, context.temp_allocator); sok {
			if ts, is_tex := settings.(engine.TextureSettings); is_tex && ts.sprite_mode == .Multiple && len(ts.sprites) > 0 {
				for s in ts.sprites {
					if s.id == 0 do continue
					listed = true
					append(&items, Asset_Picker_Item{
						path      = path,
						label     = fmt.tprintf("%s / %s", base, s.name),
						sub_label = fmt.tprintf("Slice %.0fx%.0f", s.rect[2], s.rect[3]),
						ext       = ext,
						entry     = engine.PPtr{guid = guid, local_id = s.id},
					})
				}
			}
		}
		if !listed {
			append(&items, Asset_Picker_Item{
				path  = path,
				label = base,
				ext   = ext,
				entry = engine.PPtr{guid = guid},
			})
		}
	}
	return items
}
