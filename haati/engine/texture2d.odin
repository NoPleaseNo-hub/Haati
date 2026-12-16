package engine

import gfx "gfx"
import stbi "vendor:stb/image"
import "base:runtime"
import "core:encoding/uuid"
import "core:strings"

// GUID-keyed texture cache. The GPU side lives in ^gfx.Texture, which is
// heap-allocated by gfx (its embedded imgui binding address must stay stable).
Texture2D :: struct {
    guid:   Asset_GUID,
    width:  i32,
    height: i32,
    // From the texture's import settings (Unity's Pixels Per Unit): sprite
    // world size = pixel size / this. Always > 0.
    pixels_per_unit: f32,
    // Slices from the import settings (sprite_mode = Multiple), cache-owned
    // clones. Empty for Single-mode textures.
    sprites: []Sprite_Rect,
    // Single mode's 9-slice borders (TextureSettings.sprite_border), pixels.
    border: [4]f32,
    gfx:    ^gfx.Texture,
}

// Slice lookup by persistent id; slice counts are small, linear scan.
texture_sprite_rect :: proc(tex: ^Texture2D, id: Local_ID) -> (Sprite_Rect, bool) {
    for s in tex.sprites {
        if s.id == id do return s, true
    }
    return {}, false
}

// Cache-owned slice memory lives on the process heap: texture_load runs
// under arbitrary context allocators (render-pass temp included), so the
// clones and their frees pin the allocator explicitly.
_texture_sprites_free :: proc(tex: ^Texture2D) {
    alloc := runtime.default_allocator()
    for s in tex.sprites do delete(s.name, alloc)
    delete(tex.sprites, alloc)
    tex.sprites = nil
}

texture_cache: map[Asset_GUID]Texture2D

// Negative cache for textures that failed to resolve/decode, mirroring `_mesh_failed`
// so a missing or corrupt texture does not stall every draw frame retrying disk I/O + stbi.
@(private = "file")
_texture_failed: map[Asset_GUID]bool

@(private = "file")
_Pending_Proc_Tex :: struct {
    guid:   Asset_GUID,
    pixels: []u8,
    width:  i32,
    height: i32,
    ppu:    f32,
}

@(private = "file")
_pending_proc_upserts: [dynamic]_Pending_Proc_Tex

texture_cache_init :: proc() {
    texture_cache   = make(map[Asset_GUID]Texture2D, runtime.default_allocator())
    _texture_failed = make(map[Asset_GUID]bool, runtime.default_allocator())
    // Cached textures bake pixels_per_unit at load — evict on reimport so
    // new settings apply without a restart.
    @(static) hooked := false
    if !hooked {
        hooked = true
        asset_pipeline_add_reimport_hook(texture_unload)
    }
}

texture_cache_shutdown :: proc() {
    alloc := runtime.default_allocator()
    for &p in _pending_proc_upserts {
        if p.pixels != nil do delete(p.pixels, alloc)
    }
    delete(_pending_proc_upserts)
    _pending_proc_upserts = nil
    for _, &tex in texture_cache {
        _texture_sprites_free(&tex)
        gfx.texture_destroy(tex.gfx)
    }
    delete(texture_cache)
    texture_cache = {}
    delete(_texture_failed)
    _texture_failed = {}
}

texture_is_failed :: proc(guid: Asset_GUID) -> bool {
    return _texture_failed[guid]
}

_texture_mark_failed :: proc(guid: Asset_GUID) {
    if guid == {} do return
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    if _texture_failed == nil {
        _texture_failed = make(map[Asset_GUID]bool, 8, runtime.default_allocator())
    }
    _texture_failed[guid] = true
}

MAX_TEXTURE_DIM :: i32(16384)

@(private = "file")
_rgba_byte_count :: proc(width, height: i32) -> (needed: int, ok: bool) {
    if width <= 0 || height <= 0 || width > MAX_TEXTURE_DIM || height > MAX_TEXTURE_DIM do return 0, false
    n64 := i64(width) * i64(height) * 4
    if n64 <= 0 || n64 > i64(max(i32)) do return 0, false
    return int(n64), true
}

// Queues a procedural RGBA8 texture upload to commit safely at the next frame boundary
// before any scene/probe render pass begins, coalescing rapid slider edits per GUID.
texture_queue_procedural_upsert :: proc(guid: Asset_GUID, rgba_pixels: []u8, width, height: i32, ppu: f32 = PIXELS_PER_UNIT) {
    if guid == {} do return
    needed, dim_ok := _rgba_byte_count(width, height)
    if !dim_ok || len(rgba_pixels) < needed do return
    alloc := runtime.default_allocator()
    if _pending_proc_upserts == nil {
        _pending_proc_upserts = make([dynamic]_Pending_Proc_Tex, 0, 4, alloc)
    }
    px_copy := make([]u8, needed, alloc)
    copy(px_copy, rgba_pixels[:needed])
    use_ppu := ppu if ppu > 0 else PIXELS_PER_UNIT
    for &p in _pending_proc_upserts {
        if p.guid == guid {
            if p.pixels != nil do delete(p.pixels, alloc)
            p.pixels = px_copy
            p.width  = width
            p.height = height
            p.ppu    = use_ppu
            return
        }
    }
    append(&_pending_proc_upserts, _Pending_Proc_Tex{
        guid   = guid,
        pixels = px_copy,
        width  = width,
        height = height,
        ppu    = use_ppu,
    })
}

// Drains queued procedural texture uploads at the frame boundary; returns number flushed.
texture_flush_pending_upserts :: proc() -> int {
    if len(_pending_proc_upserts) == 0 do return 0
    alloc := runtime.default_allocator()
    flushed := 0
    for &p in _pending_proc_upserts {
        if len(p.pixels) > 0 {
            if _, ok := texture_upsert_procedural(p.guid, p.pixels, p.width, p.height, p.ppu); ok {
                flushed += 1
            }
        }
        if p.pixels != nil do delete(p.pixels, alloc)
    }
    clear(&_pending_proc_upserts)
    return flushed
}

texture_load :: proc(guid: Asset_GUID) -> (^Texture2D, bool) {
    if tex, ok := &texture_cache[guid]; ok {
        return tex, true
    }
    if _texture_failed[guid] {
        return nil, false
    }
    // Headless contexts (tests, scene tooling) have no GPU device.
    if gfx.device() == nil do return nil, false

    // Artifact first, like every other loader: the artifact is what an export
    // ships (catalog.export_from copies no source for an imported asset), so
    // reading the source first would work in the editor and fail in a build.
    // The source is the fallback for a dev run whose import has not happened.
    // The path stays the key for settings even when the file is not there.
    path, path_ok := asset_db_get_path(uuid.Identifier(guid))
    if !path_ok {
        _texture_mark_failed(guid)
        return nil, false
    }
    artifact := _artifact_path(uuid.Identifier(guid))
    defer delete(artifact)
    g := artifact != "" ? _texture_decode_file(artifact) : nil
    if g == nil && asset_pipeline_request_import(path, force = artifact != "") {
        delete(artifact)
        artifact = _artifact_path(uuid.Identifier(guid))
        if artifact != "" do g = _texture_decode_file(artifact)
    }
    if g == nil do g = _texture_decode_file(path)
    if g == nil {
        _texture_mark_failed(guid)
        return nil, false
    }

    ppu := f32(PIXELS_PER_UNIT)
    sprites: []Sprite_Rect
    border: [4]f32
    if settings, sok := asset_pipeline_get_settings(path, context.temp_allocator); sok {
        if ts, is_tex := settings.(TextureSettings); is_tex {
            if ts.pixels_per_unit > 0 do ppu = ts.pixels_per_unit
            border = ts.sprite_border
            g.filter = ts.filter == .Nearest ? .Nearest : .Linear
            switch ts.wrap {
            case .Repeat: g.wrap = .Default // Default: Repeat on meshes, Clamp on sprite quads
            case .Clamp:  g.wrap = .Clamp
            case .Mirror: g.wrap = .Mirror
            }
            // Settings live on the temp allocator — the cache owns clones
            // (_texture_sprites_free frees them, same pinned allocator).
            if ts.sprite_mode == .Multiple && len(ts.sprites) > 0 {
                alloc := runtime.default_allocator()
                sprites = make([]Sprite_Rect, len(ts.sprites), alloc)
                for s, i in ts.sprites {
                    sprites[i] = s
                    sprites[i].name = strings.clone(s.name, alloc)
                }
            }
        }
    }

    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    texture_cache[guid] = Texture2D{
        guid   = guid,
        width  = g.width,
        height = g.height,
        pixels_per_unit = ppu,
        sprites = sprites,
        border = border,
        gfx    = g,
    }
    return &texture_cache[guid], true
}

texture_unload :: proc(guid: Asset_GUID) {
    delete_key(&_texture_failed, guid)
    if tex, ok := &texture_cache[guid]; ok {
        _texture_sprites_free(tex)
        gfx.texture_destroy(tex.gfx)
        delete_key(&texture_cache, guid)
        material_resolve_cache_invalidate()
    }
}

// Evicts every cached texture whose GUID is not present in `keep`, reclaiming
// GPU VRAM cleanly via gfx's 3-frame deferred release queue. Returns eviction count.
texture_cache_evict_unused :: proc(keep: map[Asset_GUID]bool) -> int {
    if len(texture_cache) == 0 do return 0
    to_evict := make([dynamic]Asset_GUID, 0, 16, context.temp_allocator)
    for guid in texture_cache {
        if !(guid in keep) {
            append(&to_evict, guid)
        }
    }
    for guid in to_evict {
        texture_unload(guid)
    }
    return len(to_evict)
}

// Cacheless load for editor UI images (About logo). Caller owns the texture
// (gfx.texture_destroy).
texture_load_file :: proc(path: string) -> (^gfx.Texture, bool) {
    if gfx.device() == nil do return nil, false
    g := _texture_decode_file(path)
    return g, g != nil
}

// Upserts a procedural RGBA8 texture into `texture_cache` by `guid`.
// Safe in headless tests (returns `nil, false` when `gfx.device() == nil`).
texture_upsert_procedural :: proc(guid: Asset_GUID, rgba_pixels: []u8, width, height: i32, ppu: f32 = PIXELS_PER_UNIT) -> (^Texture2D, bool) {
    needed, dim_ok := _rgba_byte_count(width, height)
    if guid == {} || !dim_ok || len(rgba_pixels) < needed {
        return nil, false
    }
    if gfx.device() == nil do return nil, false
    delete_key(&_texture_failed, guid)
    if existing, ok := &texture_cache[guid]; ok {
        _texture_sprites_free(existing)
        gfx.texture_destroy(existing.gfx)
        delete_key(&texture_cache, guid)
    }
    g := gfx.texture_create(rgba_pixels[:needed], width, height)
    if g == nil do return nil, false
    prev_alloc := context.allocator
    context.allocator = runtime.default_allocator()
    defer context.allocator = prev_alloc
    texture_cache[guid] = Texture2D{
        guid            = guid,
        width           = width,
        height          = height,
        pixels_per_unit = ppu if ppu > 0 else PIXELS_PER_UNIT,
        gfx             = g,
    }
    return &texture_cache[guid], true
}

// stb decodes top-down RGBA8, matching SDL_GPU's top-left uv origin; pre-compressed DDS streams straight to BCn GPU memory.
_texture_decode_file :: proc(path: string) -> ^gfx.Texture {
    data, read_err := vfs_read_entire_file(path, context.temp_allocator)
    if read_err != nil do return nil

    if len(data) >= 4 && string(data[:4]) == "DDS " {
        return gfx.texture_create_dds(data)
    }

    w, h, channels: i32
    pixels := stbi.load_from_memory(raw_data(data), i32(len(data)), &w, &h, &channels, 4)
    if pixels == nil do return nil
    defer stbi.image_free(pixels)

    needed, dim_ok := _rgba_byte_count(w, h)
    if !dim_ok do return nil
    return gfx.texture_create(pixels[:needed], w, h)
}
