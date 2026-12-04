package engine

import gfx "gfx"

Camera_Projection_Mode :: enum u8 {
    Perspective  = 0,
    Orthographic = 1,
}

@(component={max=32, menu="Rendering/Camera"})
@(typ_guid={guid = "7a3b9c1d-2e4f-5a6b-8c7d-9e0f1a2b3c4d"})
Camera :: struct {
    using base: CompData,
    order:             i32,
    projection:        Camera_Projection_Mode,
    fov:               f32 `decor:range(1, 179)`,
    orthographic_size: f32,
    near_clip:         f32,
    far_clip:          f32,
    clear_color:       [4]f32 `decor:color()`,
    render_layer_mask: u32, // TODO: use bit_set[RenderLayer]
    bloom_enabled:     bool,
    bloom_threshold:   f32 `decor:range(0, 16)`,
    bloom_intensity:   f32 `decor:range(0, 4)`,
    bloom_scatter:     f32 `decor:range(0, 1)`,
    exposure:          f32 `decor:range(0.05, 16)`,
    tonemap_enabled:   bool,
}

reset_Camera :: proc(cam: ^Camera) {
    cam.order = 0
    cam.projection = .Perspective
    cam.fov = 60
    cam.orthographic_size = 5
    cam.near_clip = 0.3
    cam.far_clip = 1000
    cam.clear_color = graphics_settings.default_camera_clear_color
    cam.render_layer_mask = 0xFFFFFFFF
    cam.bloom_enabled = true
    cam.bloom_threshold = 0.90
    cam.bloom_intensity = 0.30
    cam.bloom_scatter = 0.72
    cam.exposure = 1.0
    cam.tonemap_enabled = true
}

on_validate_Camera :: proc(cam: ^Camera) {
    if cam.orthographic_size <= 0 do cam.orthographic_size = 5
    // Backfill Post-FX defaults on legacy .scene files predating HDR bloom fields.
    if cam.exposure <= 0 {
        cam.exposure = 1.0
        cam.bloom_enabled = true
        cam.bloom_threshold = 0.90
        cam.bloom_intensity = 0.30
        cam.bloom_scatter = 0.72
        cam.tonemap_enabled = true
    }
}

camera_post_fx_config :: proc(cam: ^Camera) -> gfx.Post_FX_Config {
    is_3d_cam := cam == nil || cam.projection == .Perspective || cam.projection == .Orthographic
    ao_on := graphics_settings.gtao_enabled && is_3d_cam
    sscs_on := ao_on && graphics_settings.sscs_enabled
    ao_int := clamp(graphics_settings.gtao_intensity, 0.0, 2.0)
    ao_rad := clamp(graphics_settings.gtao_radius_m, 0.25, 4.0)
    ao_pwr := clamp(graphics_settings.gtao_power, 0.5, 4.0)
    lumen_mode: u8 = 0
    if is_3d_cam && gi_any_sdf_gi_is_active() {
        switch graphics_settings.gi_solver_mode {
        case .Off:                lumen_mode = 0
        case .Screen_Probe_Lumen: lumen_mode = 1
        case .Cascaded_SDFGI:     lumen_mode = 2
        case .Radiance_Cascades:  lumen_mode = 3
        }
    }
    lumen_int := clamp(graphics_settings.lumen_intensity, 0.0, 2.5)
    lumen_dist := clamp(graphics_settings.lumen_max_trace_m, 4.0, 64.0)
    lumen_temp := clamp(graphics_settings.lumen_temporal_blend, 0.0, 0.94)
    sky_top, sky_horizon, void_mode_i := lumen_void_sky_params(.Game)
    void_mode := void_mode_i != 0
    tonemap_mode := u8(graphics_settings.tonemap_mode)
    sharpen_str := is_3d_cam ? clamp(graphics_settings.sharpen_strength, 0.0, 1.0) : f32(0.0)
    if cam == nil {
        cfg := gfx.POST_FX_DEFAULT
        cfg.bloom_enabled        = graphics_settings.bloom_enabled
        cfg.bloom_intensity      = clamp(graphics_settings.bloom_intensity, 0.0, 2.0)
        cfg.bloom_threshold      = max(graphics_settings.bloom_threshold, 0.0)
        cfg.bloom_scatter        = clamp(graphics_settings.bloom_scatter, 0.0, 1.0)
        cfg.ao_enabled           = ao_on
        cfg.sscs_enabled         = sscs_on
        cfg.ao_intensity         = ao_int
        cfg.ao_radius            = ao_rad
        cfg.ao_power             = ao_pwr
        cfg.lumen_mode           = lumen_mode
        cfg.lumen_intensity      = lumen_int
        cfg.lumen_max_trace_m    = lumen_dist
        cfg.lumen_temporal_blend = lumen_temp
        cfg.sky_top              = sky_top
        cfg.sky_horizon          = sky_horizon
        cfg.void_mode            = void_mode
        cfg.tonemap_mode         = tonemap_mode
        cfg.sharpen_strength     = sharpen_str
        return cfg
    }
    return gfx.Post_FX_Config{
        bloom_enabled        = cam.bloom_enabled,
        bloom_threshold      = max(cam.bloom_threshold, 0.0),
        bloom_intensity      = max(cam.bloom_intensity, 0.0),
        bloom_scatter        = clamp(cam.bloom_scatter, 0.0, 1.0),
        exposure             = cam.exposure > 0 ? cam.exposure : 1.0,
        tonemap_enabled      = cam.tonemap_enabled,
        tonemap_mode         = tonemap_mode,
        sharpen_strength     = sharpen_str,
        ao_enabled           = ao_on,
        sscs_enabled         = sscs_on,
        ao_intensity         = ao_int,
        ao_radius            = ao_rad,
        ao_power             = ao_pwr,
        lumen_mode           = lumen_mode,
        lumen_intensity      = lumen_int,
        lumen_max_trace_m    = lumen_dist,
        lumen_temporal_blend = lumen_temp,
        sky_top              = sky_top,
        sky_horizon          = sky_horizon,
        void_mode            = void_mode,
    }
}

