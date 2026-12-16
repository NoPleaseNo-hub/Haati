package audio_editor

// Unreal-style Dockable Audio Mixer Console & Live WorldSDF Acoustics Telemetry.
// Controls all 6 submix buses (Master, Music, SFX, Voice, UI, Ambience) with
// real-time post-mix VU peak/hold meters, dB faders, Mute/Solo isolation,
// per-bus 2-pole Biquad Low-Pass filters, Voice->Music sidechain ducking readout,
// and an active 3D AudioSource acoustics table (distance, occlusion, diffraction,
// room enclosure, effective cutoff).

import "core:fmt"
import "core:math"
import im "haati:external/odin-imgui"
import engine "haati:engine"
import thm "haati:editor/theme"
import wnd "haati:editor/window"
import widgets "haati:editor/widgets"
import undo "haati:editor/undo"
import audio "haati:packages/audio"

@(menu_item={path="Window/Audio Mixer", order=-9, shortcut=""})
menu_open_audio_mixer :: proc() {
	wnd.open("haati_audio_mixer")
}

@(private = "file")
_bus_accent_color :: proc(bus: audio.Audio_Bus_Kind) -> im.Vec4 {
	switch bus {
	case .Master:         return {0.92, 0.72, 0.28, 1.0}
	case .Music:          return {0.58, 0.45, 0.96, 1.0}
	case .SFX:            return {0.28, 0.78, 0.92, 1.0}
	case .Voice_Dialogue: return {0.36, 0.86, 0.56, 1.0}
	case .UI:             return {0.92, 0.52, 0.36, 1.0}
	case .Ambience:       return {0.42, 0.74, 0.78, 1.0}
	}
	return {0.6, 0.7, 0.8, 1.0}
}

@(private = "file")
_peak_to_meter_frac :: proc(lin: f32) -> f32 {
	if lin <= 1e-4 do return 0.0
	db := audio.audio_linear_to_db(lin)
	// Map [-60 dB .. +6 dB] -> [0.0 .. 1.0]
	return clamp((db + 60.0) / 66.0, f32(0.0), f32(1.0))
}

@(private = "file")
_draw_vu_meter :: proc(dl: ^im.DrawList, p0, p1: im.Vec2, peak_lin, hold_lin: f32, muted: bool) {
	p := thm.palette()
	im.DrawList_AddRectFilled(dl, p0, p1, im.GetColorU32ImVec4(p.bg_recessed), 3.0)
	im.DrawList_AddRect(dl, p0, p1, im.GetColorU32ImVec4(p.border_subtle), 3.0, 1.0)

	inner_min := im.Vec2{p0.x + 2, p0.y + 2}
	inner_max := im.Vec2{p1.x - 2, p1.y - 2}
	h := max(inner_max.y - inner_min.y, 1.0)

	// Segmented LED-style meter (24 bars: green -> amber -> red above 0 dB)
	SEGS :: 24
	frac := _peak_to_meter_frac(peak_lin)
	lit := int(math.round(frac * f32(SEGS)))
	seg_h := h / f32(SEGS)
	for s in 0 ..< SEGS {
		sy1 := inner_max.y - f32(s) * seg_h
		sy0 := sy1 - max(seg_h - 1.5, 1.0)
		sf := f32(s + 1) / f32(SEGS)
		col: im.Vec4
		if sf > 0.90 {
			col = {0.96, 0.24, 0.28, 1.0} // > 0 dB clip red
		} else if sf > 0.72 {
			col = {0.98, 0.72, 0.20, 1.0} // -12..0 dB amber
		} else {
			col = {0.24, 0.84, 0.48, 1.0} // safe green
		}
		if muted {
			col = {0.42, 0.44, 0.48, 0.55}
		}
		if s < lit {
			im.DrawList_AddRectFilled(dl, {inner_min.x, sy0}, {inner_max.x, sy1}, im.GetColorU32ImVec4(col), 1.0)
		} else {
			im.DrawList_AddRectFilled(dl, {inner_min.x, sy0}, {inner_max.x, sy1}, im.GetColorU32ImVec4({col.x, col.y, col.z, 0.10}), 1.0)
		}
	}

	// Unity 0 dB tick mark (~90.9% up)
	y_0db := inner_max.y - (60.0 / 66.0) * h
	im.DrawList_AddLine(dl, {p0.x - 1, y_0db}, {p1.x + 1, y_0db}, im.GetColorU32ImVec4({1, 1, 1, 0.35}), 1.0)

	// Peak-hold bar
	hfrac := _peak_to_meter_frac(hold_lin)
	if hfrac > 0.01 {
		hy := inner_max.y - hfrac * h
		hcol := im.Vec4{0.98, 0.30, 0.32, 0.95} if hfrac > 0.90 else im.Vec4{0.92, 0.96, 1.0, 0.90}
		im.DrawList_AddRectFilled(dl, {inner_min.x, hy - 1.5}, {inner_max.x, hy + 1.0}, im.GetColorU32ImVec4(hcol), 0.5)
	}
}

@(editor_window={id="haati_audio_mixer", title="Audio Mixer", icon="TUNE", width=900, height=480})
audio_mixer_window_draw :: proc() {
	// Keep VU meters, editor song preview, and live scene AudioSource tracks in sync even in Edit Mode.
	w := engine.ctx_world()
	audio.preview_sync_bus_gain()
	_ = audio.audio_sync_all_source_gains(w)
	// Step VU meters whenever `audio_update` did not already tick this frame (Edit Mode & Paused Play Mode).
	audio.audio_buses_step_editor_if_needed(im.GetIO().DeltaTime)

	p := thm.palette()
	sr := int(audio.audio_mixer_sample_rate())
	one_shots, managed, listener_ok, _ := audio.audio_voice_stats()
	_, _, duck_db := audio.audio_bus_get_duck_state()

	// Top console transport / telemetry header
	im.AlignTextToFramePadding()
	im.TextColored(p.accent, "HAATI AUDIO MIXER")
	im.SameLine(0, 14)
	im.TextDisabledUnformatted(fmt.ctprintf("%d Hz", sr))
	im.SameLine(0, 14)
	if listener_ok {
		im.TextColored(p.status_success, "3D Listener: Active")
	} else {
		im.TextDisabledUnformatted("3D Listener: Inactive (Edit Mode / None)")
	}
	im.SameLine(0, 14)
	im.TextDisabledUnformatted(fmt.ctprintf("One-Shots: %d  |  Managed: %d", one_shots, managed))
	im.SameLine(0, 14)
	if duck_db < -0.2 {
		im.TextColoredUnformatted(p.status_warning, fmt.ctprintf("Voice->Music Duck: %.1f dB", duck_db))
	} else {
		im.TextDisabledUnformatted("Sidechain: Idle")
	}
	im.SameLine(max(im.GetWindowWidth() - 108.0, im.GetCursorPosX() + 12.0))
	if im.Button("Reset Mix", {92, 0}) {
		audio.audio_buses_reset_mix()
		audio.preview_sync_bus_gain()
		_ = audio.audio_sync_all_source_gains(w)
	}
	widgets.tooltip("Reset all bus faders to 0 dB, clear Mute/Solo, and bypass all bus LPFs.")
	im.Separator()

	// --- Channel Strips (Unreal Submix / DAW console) ---
	strip_h :: f32(252.0)
	any_solo := audio.audio_bus_any_solo()
	master_muted := audio.audio_bus_is_muted(.Master)

	if im.BeginChild("##audio_mixer_strips", {0, strip_h}, {.Borders}, {.HorizontalScrollbar}) {
		avail_w := im.GetContentRegionAvail().x
		strip_w := max(f32(126.0), (avail_w - f32(audio.AUDIO_BUS_COUNT - 1) * 6.0) / f32(audio.AUDIO_BUS_COUNT))

		for bi in 0 ..< audio.AUDIO_BUS_COUNT {
			bus := audio.Audio_Bus_Kind(bi)
			if bi > 0 do im.SameLine(0, 6)
			im.PushIDInt(i32(bi))
			accent := _bus_accent_color(bus)

			if im.BeginChild("##bus_strip", {strip_w, strip_h - 16.0}, {.Borders}, {.NoScrollbar}) {
				dl := im.GetWindowDrawList()
				wp := im.GetWindowPos()
				ws := im.GetWindowSize()
				// Colored top accent bar
				im.DrawList_AddRectFilled(dl, wp, {wp.x + ws.x, wp.y + 4.0}, im.GetColorU32ImVec4(accent), 2.0)
				im.SetCursorPosY(im.GetCursorPosY() + 4.0)

				// Bus title centered
				bname := fmt.ctprintf("%s", audio.audio_bus_name(bus))
				tsz := im.CalcTextSize(bname)
				im.SetCursorPosX(max(4.0, (ws.x - tsz.x) * 0.5))
				im.TextColoredUnformatted(accent, bname)
				im.Separator()

				vol := audio.audio_bus_get_volume(bus)
				muted := audio.audio_bus_is_muted(bus)
				solo := audio.audio_bus_is_solo(bus)
				eff_muted := master_muted || muted || (bus != .Master && any_solo && !solo)
				peak, hold := audio.audio_bus_get_meter(bus)

				// Fader + Live VU Meter row
				fader_h :: f32(120.0)
				fader_w :: f32(26.0)
				meter_w :: f32(18.0)
				pair_w := fader_w + 10.0 + meter_w
				im.SetCursorPosX(max(8.0, (ws.x - pair_w) * 0.5))

				if im.VSliderFloat("##fader", {fader_w, fader_h}, &vol, 0.0, 1.5, "") {
					audio.audio_bus_set_volume(bus, vol)
					audio.preview_sync_bus_gain()
					_ = audio.audio_sync_all_source_gains(w)
				}
				if im.IsItemHovered() && im.IsMouseDoubleClicked(.Left) {
					audio.audio_bus_set_volume(bus, 1.0)
					audio.preview_sync_bus_gain()
					_ = audio.audio_sync_all_source_gains(w)
				}
				widgets.tooltip("Drag to adjust bus volume (double-click to reset to 0.0 dB)")

				im.SameLine(0, 10)
				mpos := im.GetCursorScreenPos()
				im.Dummy({meter_w, fader_h})
				_draw_vu_meter(dl, mpos, {mpos.x + meter_w, mpos.y + fader_h}, peak, hold, eff_muted)

				// Live dB readout
				db_str: cstring = (vol <= 1e-4 || eff_muted) ? "-inf dB" : fmt.ctprintf("%+.1f dB", audio.audio_linear_to_db(vol))
				dsz := im.CalcTextSize(db_str)
				im.SetCursorPosX(max(4.0, (ws.x - dsz.x) * 0.5))
				im.TextDisabledUnformatted(db_str)

				// Mute & Solo buttons
				btn_w := (ws.x - 18.0) * 0.5
				im.SetCursorPosX(6.0)
				if muted {
					im.PushStyleColorImVec4(.Button, {0.82, 0.22, 0.24, 0.95})
					im.PushStyleColorImVec4(.ButtonHovered, {0.92, 0.30, 0.32, 1.0})
				}
				if im.Button("M##mute", {bus == .Master ? (ws.x - 12.0) : btn_w, 20}) {
					audio.audio_bus_set_mute(bus, !muted)
					audio.preview_sync_bus_gain()
					_ = audio.audio_sync_all_source_gains(w)
				}
				if muted do im.PopStyleColor(2)
				widgets.tooltip("Mute bus")

				if bus != .Master {
					im.SameLine(0, 6)
					if solo {
						im.PushStyleColorImVec4(.Button, {0.88, 0.68, 0.16, 0.95})
						im.PushStyleColorImVec4(.ButtonHovered, {0.96, 0.78, 0.24, 1.0})
					}
					if im.Button("S##solo", {btn_w, 20}) {
						audio.audio_bus_set_solo(bus, !solo)
						audio.preview_sync_bus_gain()
						_ = audio.audio_sync_all_source_gains(w)
					}
					if solo do im.PopStyleColor(2)
					widgets.tooltip("Solo bus (silences other non-solo submixes)")
				}

				// Per-bus Low-Pass Filter slider
				lpf_hz := audio.audio_bus_get_lowpass(bus)
				lpf_fmt: cstring = lpf_hz >= 19500.0 ? "LPF: Off" : (lpf_hz >= 1000.0 ? fmt.ctprintf("LPF: %.1fk", lpf_hz / 1000.0) : fmt.ctprintf("LPF: %.0fHz", lpf_hz))
				im.SetCursorPosX(6.0)
				im.SetNextItemWidth(ws.x - 12.0)
				if im.SliderFloat("##lpf", &lpf_hz, 200.0, 22000.0, lpf_fmt, {.Logarithmic}) {
					audio.audio_bus_set_lowpass(bus, lpf_hz)
				}
				widgets.tooltip("2-Pole Biquad Low-Pass Filter cutoff (200 Hz .. 22 kHz)")
			}
			im.EndChild()
			im.PopID()
		}
	}
	im.EndChild()

	// --- Active World AudioSources & WorldSDF Air Acoustics Table ---
	im.Spacing()
	im.TextColored(p.text_secondary, "Active Audio Sources & WorldSDF Air Acoustics")
	if w == nil {
		im.TextDisabledUnformatted("(No active world)")
		return
	}
	pool := audio.audio_sources(w)
	if pool == nil {
		im.TextDisabledUnformatted("(No AudioSource components in current scene)")
		return
	}

	flags := im.TableFlags_Borders | im.TableFlags_RowBg | im.TableFlags_Resizable | im.TableFlags_ScrollY | im.TableFlags_SizingStretchProp
	if im.BeginTable("##audio_sources_tbl", 8, flags, im.GetContentRegionAvail()) {
		im.TableSetupScrollFreeze(0, 1)
		im.TableSetupColumn("Entity", {.WidthStretch}, 1.6)
		im.TableSetupColumn("Bus", {.WidthFixed}, 68)
		im.TableSetupColumn("State", {.WidthFixed}, 64)
		im.TableSetupColumn("Dist", {.WidthFixed}, 56)
		im.TableSetupColumn("Occlusion", {.WidthFixed}, 74)
		im.TableSetupColumn("Diffraction", {.WidthFixed}, 78)
		im.TableSetupColumn("Room", {.WidthFixed}, 64)
		im.TableSetupColumn("Cutoff / Control", {.WidthFixed}, 148)
		im.TableHeadersRow()

		row_idx := 0
		it := engine.pool_iterator(pool)
		for src, src_h in engine.pool_next(&it) {
			if !engine.pool_valid(&w.transforms, engine.Handle(src.owner)) do continue
			t := engine.pool_get(&w.transforms, engine.Handle(src.owner))
			name := (t != nil && len(t.name) > 0) ? t.name : "(unnamed)"
			playing := audio.audio_is_playing(src)

			im.TableNextRow()
			im.PushIDInt(i32(row_idx))
			row_idx += 1

			im.TableSetColumnIndex(0)
			if im.Selectable(fmt.ctprintf("%s##sel", name), false, {}) {
				engine.inspector_request_select(src.owner)
			}

			im.TableSetColumnIndex(1)
			im.TextColoredUnformatted(_bus_accent_color(src.bus), fmt.ctprintf("%s", audio.audio_bus_name(src.bus)))

			im.TableSetColumnIndex(2)
			if playing {
				im.TextColored(p.status_success, "Playing")
			} else if !src.enabled {
				im.TextDisabledUnformatted("Disabled")
			} else {
				im.TextDisabledUnformatted("Stopped")
			}

			im.TableSetColumnIndex(3)
			if src.spatial_blend > 0 && src.last_distance > 0 {
				im.TextUnformatted(fmt.ctprintf("%.1fm", src.last_distance))
			} else {
				im.TextDisabledUnformatted("2D")
			}

			im.TableSetColumnIndex(4)
			occ_pct := int(math.round(clamp(src.occlusion_factor, 0, 1) * 100.0))
			if occ_pct > 5 {
				im.TextColoredUnformatted(p.status_warning, fmt.ctprintf("%d%%", occ_pct))
			} else {
				im.TextDisabledUnformatted("0%")
			}

			im.TableSetColumnIndex(5)
			diff_pct := int(math.round(clamp(src.diffraction_factor, 0, 1) * 100.0))
			if diff_pct > 5 {
				im.TextColoredUnformatted(p.status_info, fmt.ctprintf("%d%%", diff_pct))
			} else {
				im.TextDisabledUnformatted("0%")
			}

			im.TableSetColumnIndex(6)
			enc_pct := int(math.round(clamp(src.room_enclosure, 0, 1) * 100.0))
			im.TextUnformatted(fmt.ctprintf("%d%%", enc_pct))

			im.TableSetColumnIndex(7)
			cf := src.effective_cutoff_hz > 0 ? src.effective_cutoff_hz : f32(22000.0)
			cf_str: cstring = cf >= 21000.0 ? "22k" : (cf >= 1000.0 ? fmt.ctprintf("%.1fk", cf / 1000.0) : fmt.ctprintf("%.0fHz", cf))
			im.TextUnformatted(cf_str)
			im.SameLine(0, 8)
			if playing {
				if im.SmallButton("Stop") do audio.audio_stop(src)
			} else {
				if im.SmallButton("Play") do _ = audio.audio_play(src)
			}
			im.SameLine(0, 4)
			if im.SmallButton(src.mute ? "Unmute" : "Mute") {
				typed_h := src_h
				if tk, ok_tk := engine.get_type_key_by_typeid(audio.AudioSource); ok_tk {
					typed_h.type_key = tk
				}
				sess := undo.edit_session_begin({undo.edit_target_pooled(typed_h, &src.mute, typeid_of(bool))}, "Toggle AudioSource Mute")
				src.mute = !src.mute
				undo.edit_session_end(&sess)
				audio.source_apply_gains(src.track, src, 1)
			}

			im.PopID()
		}
		im.EndTable()
	}
}
