#+build !windows
package overwatch_app

// =============================================================================
// Overwatch V2 — Cross-Platform SDL3 + Dear ImGui Telemetry Cockpit (macOS & Linux)
// =============================================================================
// Provides the out-of-process Overwatch UI window on macOS (Metal) and Linux /
// SteamOS Desktop Mode (Vulkan) while automatically staying headless inside
// SteamOS Gaming Mode's single-window Gamescope compositor or headless SSH/CI.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"
import im "haati:external/odin-imgui"
import im_sdl "haati:external/odin-imgui/imgui_impl_sdl3"
import im_sdlgpu "haati:external/odin-imgui/imgui_impl_sdlgpu3"
import ow "haati:engine/overwatch_ipc"

@(private = "file")
_POSIX_GUI_State :: struct {
	open:            bool,
	window:          ^sdl.Window,
	device:          ^sdl.GPUDevice,
	im_ctx:          ^im.Context,
	inspected_valid: bool,
	inspected_frame: ow.Overwatch_Frame_Sample,
	paused_snap_ok:  bool,
	paused_ms:       [SPARKLINE_CAP]f32,
	paused_flags:    [SPARKLINE_CAP]u8,
	paused_samples:  [SPARKLINE_CAP]ow.Overwatch_Frame_Sample,
	paused_head:     int,
	paused_count:    int,
	paused_spikes:   u32,
	paused_severe:   u32,
	paused_max_dt:   f32,
	paused_latest:   ow.Overwatch_Frame_Sample,
}

@(private = "file")
_gui: _POSIX_GUI_State

@(private = "file")
_is_gamescope_single_window_env :: proc() -> bool {
	if v, ok := os.lookup_env("SteamDeck", context.temp_allocator); ok && v == "1" {
		if gs, gok := os.lookup_env("GAMESCOPE_WAYLAND_DISPLAY", context.temp_allocator); gok && gs != "" {
			return true
		}
	}
	if gs, ok := os.lookup_env("GAMESCOPE_WAYLAND_DISPLAY", context.temp_allocator); ok && gs != "" {
		return true
	}
	if desk, ok := os.lookup_env("XDG_CURRENT_DESKTOP", context.temp_allocator); ok {
		if strings.contains(strings.to_lower(desk, context.temp_allocator), "gamescope") {
			return true
		}
	}
	return false
}

@(private = "file")
_open_file_external_worker :: proc(path_owned: string) {
	defer delete(path_owned, runtime.default_allocator())
	when ODIN_OS == .Darwin {
		_, stdout, stderr, _ := os.process_exec({command = {"/usr/bin/open", path_owned}}, runtime.default_allocator())
		delete(stdout, runtime.default_allocator())
		delete(stderr, runtime.default_allocator())
	} else when ODIN_OS == .Linux {
		_, stdout, stderr, _ := os.process_exec({command = {"xdg-open", path_owned}}, runtime.default_allocator())
		delete(stdout, runtime.default_allocator())
		delete(stderr, runtime.default_allocator())
	}
}

@(private = "file")
_open_file_external :: proc(path: string) {
	if path == "" || !os.exists(path) do return
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		owned := strings.clone(path, runtime.default_allocator())
		if t := thread.create_and_start_with_poly_data(owned, _open_file_external_worker, self_cleanup = true); t == nil {
			delete(owned, runtime.default_allocator())
		}
	}
}

overwatch_gui_is_open :: proc() -> bool {
	return _gui.open && _gui.window != nil && _gui.device != nil
}

overwatch_gui_open_window :: proc(s: ^Recorder_Session) -> bool {
	if overwatch_gui_is_open() do return true
	// In Guardian mode on SteamOS Gaming Mode (Gamescope), keep recording headless
	// so opening Overwatch never steals focus from the single fullscreen game/editor window.
	if s != nil && s.guardian_mode && _is_gamescope_single_window_env() {
		return false
	}
	when ODIN_OS == .Linux {
		disp, has_x := os.lookup_env("DISPLAY", context.temp_allocator)
		wdisp, has_w := os.lookup_env("WAYLAND_DISPLAY", context.temp_allocator)
		if (!has_x || disp == "") && (!has_w || wdisp == "") {
			return false
		}
	}

	_ = sdl.SetHint("SDL_APP_ID", "com.haati.overwatch")
	if !sdl.Init({.VIDEO}) {
		return false
	}

	flags := sdl.WindowFlags{.RESIZABLE, .HIGH_PIXEL_DENSITY}
	if s != nil && s.ui_cfg.always_on_top {
		flags += {.ALWAYS_ON_TOP}
	}
	win := sdl.CreateWindow("Haati Overwatch — Flight Recorder & Telemetry", 620, 680, flags)
	if win == nil {
		sdl.Quit()
		return false
	}

	dev := sdl.CreateGPUDevice({.SPIRV, .MSL}, false, nil)
	if dev == nil || !sdl.ClaimWindowForGPUDevice(dev, win) {
		if dev != nil do sdl.DestroyGPUDevice(dev)
		sdl.DestroyWindow(win)
		sdl.Quit()
		return false
	}

	im.CHECKVERSION()
	ctx := im.CreateContext()
	im.StyleColorsDark()
	style := im.GetStyle()
	style.WindowRounding = 0.0
	style.FrameRounding  = 4.0
	style.ChildRounding  = 5.0

	if !im_sdl.InitForSDLGPU(win) {
		im.DestroyContext(ctx)
		sdl.ReleaseWindowFromGPUDevice(dev, win)
		sdl.DestroyGPUDevice(dev)
		sdl.DestroyWindow(win)
		sdl.Quit()
		return false
	}

	info := im_sdlgpu.InitInfo{
		Device               = dev,
		ColorTargetFormat    = sdl.GetGPUSwapchainTextureFormat(dev, win),
		MSAASamples          = ._1,
		SwapchainComposition = .SDR,
		PresentMode          = .VSYNC,
	}
	if !im_sdlgpu.Init(&info) {
		im_sdl.Shutdown()
		im.DestroyContext(ctx)
		sdl.ReleaseWindowFromGPUDevice(dev, win)
		sdl.DestroyGPUDevice(dev)
		sdl.DestroyWindow(win)
		sdl.Quit()
		return false
	}

	_gui.window = win
	_gui.device = dev
	_gui.im_ctx = ctx
	_gui.open   = true
	return true
}

overwatch_gui_close_window :: proc() {
	if !_gui.open do return
	if _gui.device != nil {
		_ = sdl.WaitForGPUIdle(_gui.device)
	}
	im_sdlgpu.Shutdown()
	im_sdl.Shutdown()
	if _gui.im_ctx != nil {
		im.DestroyContext(_gui.im_ctx)
	}
	if _gui.device != nil && _gui.window != nil {
		sdl.ReleaseWindowFromGPUDevice(_gui.device, _gui.window)
	}
	if _gui.device != nil {
		sdl.DestroyGPUDevice(_gui.device)
	}
	if _gui.window != nil {
		sdl.DestroyWindow(_gui.window)
	}
	sdl.Quit()
	_gui = {}
}

@(private = "file")
_capture_paused_snapshot :: proc(s: ^Recorder_Session) {
	_gui.paused_ms      = s.sparkline_ms
	_gui.paused_flags   = s.sparkline_flags
	_gui.paused_samples = s.sparkline_samples
	_gui.paused_head    = s.sparkline_head
	_gui.paused_count   = s.sparkline_count
	_gui.paused_spikes  = s.total_spikes
	_gui.paused_severe  = s.severe_spikes
	_gui.paused_max_dt  = s.max_dt_ms
	_gui.paused_latest  = s.latest_frame
	_gui.paused_snap_ok = true
}

@(private = "file")
_draw_overwatch_cockpit :: proc(s: ^Recorder_Session) {
	vp := im.GetMainViewport()
	im.SetNextWindowPos(vp.Pos, .Always)
	im.SetNextWindowSize(vp.Size, .Always)
	wflags := im.WindowFlags{.NoTitleBar, .NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoBringToFrontOnFocus}
	if !im.Begin("##OverwatchCockpitRoot", nil, wflags) {
		im.End()
		return
	}
	defer im.End()

	_, bn_label := sysmon_classify_bottleneck(&s.sysmon)
	status_txt := "RECORDING"
	status_col := im.Vec4{0.25, 0.88, 0.52, 1.0}
	switch s.health {
	case .Connecting:
		status_txt = "CONNECTING"
		status_col = im.Vec4{0.75, 0.78, 0.85, 1.0}
	case .Recording:
		status_txt = s.paused_display ? "PAUSED (REC)" : "RECORDING"
		status_col = s.paused_display ? im.Vec4{0.98, 0.78, 0.28, 1.0} : im.Vec4{0.25, 0.88, 0.52, 1.0}
	case .Frozen:
		status_txt = "FROZEN"
		status_col = im.Vec4{1.0, 0.55, 0.20, 1.0}
	case .Crashed:
		status_txt = "CRASHED"
		status_col = im.Vec4{1.0, 0.30, 0.32, 1.0}
	case .Stopped:
		status_txt = "STOPPED"
		status_col = im.Vec4{0.62, 0.68, 0.76, 1.0}
	}

	im.TextColoredUnformatted(status_col, fmt.ctprintf("[%s]", status_txt))
	im.SameLine()
	im.TextUnformatted(fmt.ctprintf("PID %d  |  %s", s.engine_pid, bn_label))
	im.SameLine()
	if im.SmallButton(s.paused_display ? "Resume" : "Pause") {
		s.paused_display = !s.paused_display
		if s.paused_display {
			_capture_paused_snapshot(s)
		} else {
			_gui.paused_snap_ok = false
		}
	}
	im.SameLine()
	if im.SmallButton("+Mark") {
		session_request_bookmark(s)
	}
	im.SameLine()
	if im.SmallButton("Report") {
		_open_file_external(s.md_latest_path)
	}
	im.SameLine()
	if im.SmallButton("Stop") {
		session_request_stop(s)
	}

	im.Separator()

	// Card Toggle Bar
	cfg_dirty := false
	if im.Checkbox("Frame", &s.ui_cfg.show_frame)       do cfg_dirty = true
	im.SameLine()
	if im.Checkbox("CPU", &s.ui_cfg.show_cpu)           do cfg_dirty = true
	im.SameLine()
	if im.Checkbox("Threads", &s.ui_cfg.show_threads)   do cfg_dirty = true
	im.SameLine()
	if im.Checkbox("GPU", &s.ui_cfg.show_gpu)           do cfg_dirty = true
	im.SameLine()
	if im.Checkbox("Memory", &s.ui_cfg.show_memory)     do cfg_dirty = true
	im.SameLine()
	if im.Checkbox("Events", &s.ui_cfg.show_events)     do cfg_dirty = true
	if cfg_dirty {
		overwatch_ui_config_save(s.repo_root, s.ui_cfg)
	}

	use_paused := s.paused_display && _gui.paused_snap_ok
	lat        := use_paused ? _gui.paused_latest : s.latest_frame
	sp_count   := use_paused ? _gui.paused_count  : s.sparkline_count
	sp_head    := use_paused ? _gui.paused_head   : s.sparkline_head
	sp_spikes  := use_paused ? _gui.paused_spikes : s.total_spikes
	sp_severe  := use_paused ? _gui.paused_severe : s.severe_spikes
	sp_max_dt  := use_paused ? _gui.paused_max_dt : s.max_dt_ms

	if s.ui_cfg.show_frame {
		im.SeparatorText(fmt.ctprintf("Frame Pacing — %.2f ms (%.0f FPS) | Max %.1f ms | Spikes: %d (%d severe)",
			lat.dt_ms, lat.fps, sp_max_dt, sp_spikes, sp_severe))
		im.TextDisabledUnformatted(fmt.ctprintf("Sim: %.2f ms  |  UI: %.2f ms  |  Render: %.2f ms  |  Present: %.2f ms  |  Culprit: %s",
			lat.sim_ms, lat.ui_ms, lat.render_ms, lat.present_ms, ow.phase_name(lat.culprit_phase)))

		avail_w := max(im.GetContentRegionAvail().x, 120.0)
		bar_h   := f32(72.0)
		p0      := im.GetCursorScreenPos()
		im.InvisibleButton("##SparklineCanvas", im.Vec2{avail_w, bar_h})
		dl := im.GetWindowDrawList()
		im.DrawList_AddRectFilled(dl, p0, im.Vec2{p0.x + avail_w, p0.y + bar_h}, im.GetColorU32ImVec4({0.09, 0.11, 0.14, 1.0}), 4.0)
		y_16 := p0.y + bar_h * (1.0 - clamp(f32(16.67 / 50.0), 0.0, 1.0))
		im.DrawList_AddLine(dl, im.Vec2{p0.x, y_16}, im.Vec2{p0.x + avail_w, y_16}, im.GetColorU32ImVec4({0.28, 0.55, 0.36, 0.65}), 1.0)

		if sp_count > 0 {
			start_idx := (sp_head - sp_count + SPARKLINE_CAP) % SPARKLINE_CAP
			bw := avail_w / f32(SPARKLINE_CAP)
			mp := im.GetIO().MousePos
			hovered := im.IsItemHovered()
			for i in 0 ..< sp_count {
				ring_i := (start_idx + i) % SPARKLINE_CAP
				ms    := use_paused ? _gui.paused_ms[ring_i]      : s.sparkline_ms[ring_i]
				fl    := use_paused ? _gui.paused_flags[ring_i]   : s.sparkline_flags[ring_i]
				samp  := use_paused ? _gui.paused_samples[ring_i] : s.sparkline_samples[ring_i]
				norm  := clamp(ms / 50.0, 0.03, 1.0)
				x0    := p0.x + f32(i) * bw
				x1    := max(x0 + bw - 1.0, x0 + 1.0)
				y0    := p0.y + bar_h * (1.0 - norm)
				col   := im.Vec4{0.28, 0.72, 0.96, 0.92}
				if (fl & ow.OW_FLAG_SPIKE_SEVERE) != 0 {
					col = {0.98, 0.30, 0.32, 0.98}
				} else if (fl & ow.OW_FLAG_SPIKE_WARN) != 0 {
					col = {0.98, 0.74, 0.24, 0.96}
				}
				im.DrawList_AddRectFilled(dl, im.Vec2{x0, y0}, im.Vec2{x1, p0.y + bar_h}, im.GetColorU32ImVec4(col))
				if hovered && mp.x >= x0 && mp.x <= x1 + 1.0 {
					if im.BeginTooltip() {
						im.TextUnformatted(fmt.ctprintf("Frame #%d — %.2f ms (%.1f FPS)", samp.frame_number, samp.dt_ms, samp.fps))
						im.TextUnformatted(fmt.ctprintf("Culprit: %s", ow.phase_name(samp.culprit_phase)))
						im.TextUnformatted(fmt.ctprintf("Sim %.2f | UI %.2f | Render %.2f | Present %.2f ms",
							samp.sim_ms, samp.ui_ms, samp.render_ms, samp.present_ms))
						im.EndTooltip()
					}
					if im.IsMouseClicked(.Left) {
						_gui.inspected_valid = true
						_gui.inspected_frame = samp
					}
				}
			}
		}

		if _gui.inspected_valid {
			ins := _gui.inspected_frame
			im.TextColoredUnformatted({0.98, 0.80, 0.32, 1.0}, fmt.ctprintf("Pinned Frame #%d: %.2f ms | Culprit: %s (Sim %.2f / UI %.2f / Render %.2f / Present %.2f)",
				ins.frame_number, ins.dt_ms, ow.phase_name(ins.culprit_phase),
				ins.sim_ms, ins.ui_ms, ins.render_ms, ins.present_ms))
		}
	}

	if s.ui_cfg.show_cpu {
		im.SeparatorText(fmt.ctprintf("CPU — Engine %.1f%% (%.2f cores) | System %.1f%% (%dP/%dL)",
			s.sysmon.engine_cpu_pct, s.sysmon.engine_cpu_cores_used, s.sysmon.sys_cpu_pct,
			s.sysmon.cpu_physical_cores, s.sysmon.cpu_logical_cores))
		im.ProgressBar(clamp(s.sysmon.engine_cpu_pct / 100.0, 0.0, 1.0), im.Vec2{-1, 0},
			fmt.ctprintf("Engine %.1f%% (Peak %.1f%%)", s.sysmon.engine_cpu_pct, s.peak_engine_cpu_pct))
	}

	if s.ui_cfg.show_threads {
		im.SeparatorText(fmt.ctprintf("Threads — Main %.1f%% | %d Workers Avg %.1f%% | Jobs/fr: %d",
			s.sysmon.main_thread_pct, s.worker_count, s.sysmon.workers_avg_pct, s.frame_jobs))
		im.ProgressBar(clamp(s.sysmon.main_thread_pct / 100.0, 0.0, 1.0), im.Vec2{-1, 0},
			fmt.ctprintf("Main Thread %.1f%%", s.sysmon.main_thread_pct))
	}

	if s.ui_cfg.show_gpu {
		gpu_nm := sysmon_gpu_name_str(&s.sysmon)
		im.SeparatorText(fmt.ctprintf("GPU — %s | %.1f%%",
			gpu_nm != "" ? gpu_nm : "GPU", s.sysmon.engine_gpu_pct))
		im.ProgressBar(clamp(s.sysmon.engine_gpu_pct / 100.0, 0.0, 1.0), im.Vec2{-1, 0},
			fmt.ctprintf("GPU %.1f%% (Sys %.1f%%)", s.sysmon.engine_gpu_pct, s.sysmon.sys_gpu_pct))
	}

	if s.ui_cfg.show_memory {
		im.SeparatorText(fmt.ctprintf("Memory — Engine %.0f MB | Sys %.0f / %.0f MB | VRAM %.0f / %.0f MB",
			s.sysmon.engine_ram_working_mb, s.sysmon.sys_ram_used_mb, s.sysmon.sys_ram_total_mb,
			s.sysmon.engine_vram_ded_mb, s.sysmon.gpu_vram_total_mb))
	}

	if s.ui_cfg.show_events {
		im.SeparatorText(fmt.ctprintf("Recent Spikes & Milestones (%d)", len(s.events_log)))
		if im.BeginChild("##OverwatchEventsScroll", im.Vec2{0, 0}, {.Borders}) {
			total := len(s.events_log)
			limit := max(total - 80, 0)
			for idx := total - 1; idx >= limit; idx -= 1 {
				ev  := s.events_log[idx]
				det := ow.read_fixed_str(ev.detail[:])
				col := im.Vec4{0.78, 0.82, 0.88, 1.0}
				#partial switch ev.kind {
				case .Frame_Spike:   col = {0.98, 0.74, 0.26, 1.0}
				case .Warning_Error: col = {1.00, 0.36, 0.36, 1.0}
				case .Hot_Reload:    col = {0.72, 0.56, 1.00, 1.0}
				case .Bookmark:      col = {0.36, 0.82, 1.00, 1.0}
				}
				im.TextColoredUnformatted(col, fmt.ctprintf("[%6.1fs #%d] %-7s %s",
					ev.elapsed_ms / 1000.0, ev.frame_number,
					ow.event_kind_name(ev.kind), det))
			}
		}
		im.EndChild()
	}
}

overwatch_gui_pump_frame :: proc(s: ^Recorder_Session) {
	if !overwatch_gui_is_open() do return
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		im_sdl.ProcessEvent(&ev)
		if ev.type == .QUIT || ev.type == .WINDOW_CLOSE_REQUESTED {
			if s != nil {
				session_request_stop(s)
				session_finalize(s)
			}
			overwatch_gui_close_window()
			return
		}
	}

	flags := sdl.GetWindowFlags(_gui.window)
	if .MINIMIZED in flags || .HIDDEN in flags {
		return
	}

	im_sdlgpu.NewFrame()
	im_sdl.NewFrame()
	im.NewFrame()
	_draw_overwatch_cockpit(s)
	im.Render()

	cmd := sdl.AcquireGPUCommandBuffer(_gui.device)
	if cmd == nil do return
	swap_tex: ^sdl.GPUTexture
	sw, sh: u32
	if sdl.AcquireGPUSwapchainTexture(cmd, _gui.window, &swap_tex, &sw, &sh) && swap_tex != nil && sw > 0 && sh > 0 {
		dd := im.GetDrawData()
		im_sdlgpu.PrepareDrawData(dd, cmd)
		ct := sdl.GPUColorTargetInfo{
			texture     = swap_tex,
			clear_color = {0.07, 0.08, 0.11, 1.0},
			load_op     = .CLEAR,
			store_op    = .STORE,
		}
		rp := sdl.BeginGPURenderPass(cmd, &ct, 1, nil)
		if rp != nil {
			im_sdlgpu.RenderDrawData(dd, cmd, rp)
			sdl.EndGPURenderPass(rp)
		}
	}
	_ = sdl.SubmitGPUCommandBuffer(cmd)
}

run_overwatch_gui :: proc(s: ^Recorder_Session) {
	has_win := overwatch_gui_open_window(s)
	defer if has_win do overwatch_gui_close_window()

	for {
		session_poll_and_drain(s)
		if has_win {
			if !overwatch_gui_is_open() do break
			overwatch_gui_pump_frame(s)
		}
		if s.health == .Stopped || s.health == .Crashed do break
		free_all(context.temp_allocator)
		time.sleep(16 * time.Millisecond)
	}
}
