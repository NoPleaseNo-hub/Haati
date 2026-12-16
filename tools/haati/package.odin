package haati_tool

// Standalone shipping packager (`mh package`): builds optimized `packages/app`
// binary, stages & packs runtime assets into `<name>.pak` via `pack_assets`,
// copies required runtime shared libraries (`.dll` / `.so` / `.dylib`), and emits
// native macOS `<Name>.app` bundles and SteamOS/Linux `<Name>.sh` + `.desktop` launchers.
//
// Imports ONLY `core:*` (never `moonhug:`!).

import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

@(private = "file")
_Pkg_Manifest :: struct {
	name:         string,
	main_scene:   string,
	window_title: string,
	version:      string,
	company:      string,
	bundle_id:    string,
	icon:         string,
}

// Wraps a PNG image into a standard Windows Vista+/10/11 PNG-encoded `.ico` container (22B header + PNG).
@(private = "file")
_write_png_as_ico :: proc(png_path, ico_path: string) -> bool {
	png_data, err := os.read_entire_file(png_path, context.temp_allocator)
	if err != nil || len(png_data) < 24 do return false
	png_sig := [8]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}
	for b, i in png_sig {
		if png_data[i] != b do return false
	}
	w, ok_w := endian.get_u32(png_data[16:20], .Big)
	h, ok_h := endian.get_u32(png_data[20:24], .Big)
	if !ok_w || !ok_h || w == 0 || h == 0 do return false

	out := make([]u8, 22 + len(png_data), context.temp_allocator)
	// ICONDIR (6 bytes)
	endian.put_u16(out[0:2], .Little, 0) // reserved
	endian.put_u16(out[2:4], .Little, 1) // type = ICO
	endian.put_u16(out[4:6], .Little, 1) // count = 1
	// ICONDIRENTRY (16 bytes): width/height 0 encodes 256+ px in ICO spec
	out[6] = w >= 256 ? 0 : u8(w)
	out[7] = h >= 256 ? 0 : u8(h)
	out[8] = 0 // palette count
	out[9] = 0 // reserved
	endian.put_u16(out[10:12], .Little, 1)  // planes
	endian.put_u16(out[12:14], .Little, 32) // bpp
	endian.put_u32(out[14:18], .Little, u32(len(png_data)))
	endian.put_u32(out[18:22], .Little, 22) // image data offset
	copy(out[22:], png_data)
	return os.write_entire_file(ico_path, out) == nil
}

@(private = "file")
_parse_version_quad :: proc(ver: string) -> [4]u16 {
	q := [4]u16{1, 0, 0, 0}
	if ver == "" do return q
	parts := strings.split(ver, ".", context.temp_allocator)
	for i in 0 ..< min(len(parts), 4) {
		if v, ok := strconv.parse_int(strings.trim_space(parts[i])); ok && v >= 0 {
			q[i] = u16(clamp(v, 0, 65535))
		}
	}
	return q
}

@(private = "file")
_rc_escape :: proc(s: string) -> string {
	s1, _ := strings.replace_all(s, "\\", "\\\\", context.temp_allocator)
	s2, _ := strings.replace_all(s1, "\"", "\"\"", context.temp_allocator)
	return s2
}

@(private = "file")
_resolve_project_icon :: proc(project_dir, icon_field: string) -> string {
	if icon_field != "" {
		cand := icon_field
		if !filepath.is_abs(cand) && project_dir != "" {
			cand = fmt.tprintf("%s/%s", project_dir, strings.trim_left(icon_field, "/\\"))
		}
		if os.is_file(cand) do return cand
	}
	if project_dir != "" {
		for rel in ([?]string{"icon.ico", "icon.png", "assets/icon.ico", "assets/icon.png"}) {
			cand := fmt.tprintf("%s/%s", project_dir, rel)
			if os.is_file(cand) do return cand
		}
	}
	return ""
}

// Emits a per-project Windows resource script (.rc) embedding custom icon + VERSIONINFO.
@(private = "file")
_emit_windows_project_rc :: proc(
	rc_dir, app_name: string,
	manifest: _Pkg_Manifest,
	project_dir: string,
) -> (rc_path: string, ok: bool) {
	_ = os.make_directory_all(rc_dir)
	ico_src := _resolve_project_icon(project_dir, manifest.icon)
	ico_for_rc := ""
	if ico_src != "" {
		low := strings.to_lower(ico_src, context.temp_allocator)
		if strings.has_suffix(low, ".ico") {
			ico_dst := fmt.tprintf("%s/app_icon.ico", rc_dir)
			if _copy_file(ico_src, ico_dst) do ico_for_rc = "app_icon.ico"
		} else if strings.has_suffix(low, ".png") {
			ico_dst := fmt.tprintf("%s/app_icon.ico", rc_dir)
			if _write_png_as_ico(ico_src, ico_dst) do ico_for_rc = "app_icon.ico"
		}
	} else if os.exists("haati/editor/haati.ico") {
		ico_dst := fmt.tprintf("%s/app_icon.ico", rc_dir)
		if _copy_file("haati/editor/haati.ico", ico_dst) do ico_for_rc = "app_icon.ico"
	}

	ver_str := manifest.version != "" ? manifest.version : "0.1.0"
	vq := _parse_version_quad(ver_str)
	company := manifest.company != "" ? manifest.company : "Haati"
	prod := manifest.window_title != "" ? manifest.window_title : (manifest.name != "" ? manifest.name : app_name)

	b := strings.builder_make(context.temp_allocator)
	if ico_for_rc != "" {
		fmt.sbprintf(&b, "1 ICON \"%s\"\n\n", _rc_escape(ico_for_rc))
	}
	fmt.sbprintf(
		&b,
		"1 VERSIONINFO\n" +
		"FILEVERSION %d,%d,%d,%d\n" +
		"PRODUCTVERSION %d,%d,%d,%d\n" +
		"FILEOS 0x40004L\n" +
		"FILETYPE 0x1L\n" +
		"BEGIN\n" +
		"    BLOCK \"StringFileInfo\"\n" +
		"    BEGIN\n" +
		"        BLOCK \"040904B0\"\n" +
		"        BEGIN\n" +
		"            VALUE \"CompanyName\", \"%s\\0\"\n" +
		"            VALUE \"FileDescription\", \"%s\\0\"\n" +
		"            VALUE \"FileVersion\", \"%s\\0\"\n" +
		"            VALUE \"InternalName\", \"%s\\0\"\n" +
		"            VALUE \"OriginalFilename\", \"%s.exe\\0\"\n" +
		"            VALUE \"ProductName\", \"%s\\0\"\n" +
		"            VALUE \"ProductVersion\", \"%s\\0\"\n" +
		"        END\n" +
		"    END\n" +
		"    BLOCK \"VarFileInfo\"\n" +
		"    BEGIN\n" +
		"        VALUE \"Translation\", 0x0409, 1200\n" +
		"    END\n" +
		"END\n",
		vq[0], vq[1], vq[2], vq[3],
		vq[0], vq[1], vq[2], vq[3],
		_rc_escape(company),
		_rc_escape(prod),
		_rc_escape(ver_str),
		_rc_escape(app_name),
		_rc_escape(app_name),
		_rc_escape(prod),
		_rc_escape(ver_str),
	)
	rc_path = fmt.tprintf("%s/app_meta.rc", rc_dir)
	if os.write_entire_file(rc_path, transmute([]u8)strings.to_string(b)) != nil do return "", false
	return rc_path, true
}

// Locates Windows SDK `rc.exe` or `llvm-rc.exe` on PATH or standard Windows Kits directories.
@(private = "package")
_find_windows_rc_compiler :: proc() -> (exe_path: string, is_llvm_rc: bool, found: bool) {
	when ODIN_OS == .Windows {
		if p, ok := resolve_system_tool("rc"); ok do return p, false, true
		if p, ok := resolve_system_tool("llvm-rc"); ok do return p, true, true
		kits_bin := "C:/Program Files (x86)/Windows Kits/10/bin"
		if dh, derr := os.open(kits_bin); derr == nil {
			defer os.close(dh)
			if entries, rerr := os.read_dir(dh, -1, context.temp_allocator); rerr == nil {
				best_ver := ""
				best_exe := ""
				for e in entries {
					if e.type != .Directory || !strings.has_prefix(e.name, "10.") do continue
					cand := fmt.tprintf("%s/%s/x64/rc.exe", kits_bin, e.name)
					if os.exists(cand) && e.name > best_ver {
						best_ver = e.name
						best_exe = cand
					}
				}
				if best_exe != "" do return best_exe, false, true
			}
		}
	}
	return "", false, false
}

// Builds a per-project `.res` file (custom icon + VERSIONINFO) when a resource compiler
// is present, falling back cleanly to precompiled `haati/editor/haati.res` so packaging
// NEVER fails on machines without Windows SDK `rc.exe`.
@(private = "file")
_resolve_windows_package_resource :: proc(
	rc_stage_dir, app_name: string,
	manifest: _Pkg_Manifest,
	project_dir: string,
) -> string {
	when ODIN_OS == .Windows {
		if rc_exe, is_llvm, has_rc := _find_windows_rc_compiler(); has_rc {
			if rc_path, rc_ok := _emit_windows_project_rc(rc_stage_dir, app_name, manifest, project_dir); rc_ok {
				res_path := fmt.tprintf("%s/app_meta.res", rc_stage_dir)
				rc_abs, _  := filepath.abs(rc_path, context.temp_allocator)
				res_abs, _ := filepath.abs(res_path, context.temp_allocator)
				code: int
				if is_llvm {
					code = run_in(rc_stage_dir, rc_exe, "/fo", res_abs, rc_abs)
				} else {
					code = run_in(rc_stage_dir, rc_exe, "/nologo", "/fo", res_abs, rc_abs)
				}
				if code == 0 && os.exists(res_path) {
					return res_path
				}
				fmt.eprintfln("haati: warning: resource compiler failed (exit %d) — falling back to precompiled %s", code, WIN_ICON_RES)
			}
		} else {
			fmt.printfln("haati: Windows SDK rc.exe not found — using bundled precompiled %s", WIN_ICON_RES)
		}
		if os.exists(WIN_ICON_RES) {
			return WIN_ICON_RES
		}
	}
	return ""
}

RUNTIME_DLLS := []string{
	"SDL3.dll",
	"SDL3_mixer.dll",
	"libgme.dll",
	"libogg-0.dll",
	"libopus-0.dll",
	"libopusfile-0.dll",
	"libwavpack-1.dll",
	"libxmp.dll",
}

@(private = "package")
_copy_file :: proc(src, dst: string) -> bool {
	in_f, ierr := os.open(src)
	if ierr != nil do return false
	defer os.close(in_f)

	when ODIN_OS != .Windows {
		if os.exists(dst) do _ = os.remove(dst)
	}
	out_f, oerr := os.open(dst, {.Create, .Trunc, .Write}, os.Permissions_Read_Write_All)
	if oerr != nil do return false
	ok := true
	buf: [64 * 1024]u8
	for {
		n, rerr := os.read(in_f, buf[:])
		if n > 0 {
			written := 0
			for written < n {
				wn, werr := os.write(out_f, buf[written:n])
				if werr != nil || wn <= 0 {
					ok = false
					break
				}
				written += wn
			}
			if !ok do break
		}
		if rerr != nil {
			if rerr != .EOF do ok = false
			break
		}
		if n == 0 do break
	}
	if cerr := os.close(out_f); cerr != nil do ok = false
	if !ok do _ = os.remove(dst)
	return ok
}

@(private = "file")
_chmod_executable_posix :: proc(path: string) {
	when ODIN_OS != .Windows {
		if !os.exists(path) do return
		for bin in ([?]string{"/bin/chmod", "/usr/bin/chmod"}) {
			if os.exists(bin) {
				p, err := os.process_start({command = {bin, "+x", path}})
				if err == nil {
					_, _ = os.process_wait(p)
				}
				break
			}
		}
	} else {
		_ = path
	}
}

@(private = "file")
_matches_runtime_lib_prefix :: proc(name: string) -> bool {
	return strings.has_prefix(name, "libSDL3") ||
		strings.has_prefix(name, "libgme") ||
		strings.has_prefix(name, "libogg") ||
		strings.has_prefix(name, "libopus") ||
		strings.has_prefix(name, "libwavpack") ||
		strings.has_prefix(name, "libxmp")
}

// sync_runtime_dlls copies runtime shared libraries (SDL3, SDL3_mixer, audio codecs)
// into `dst_dir`, skipping files whose size already matches so running builds stay untouched.
sync_runtime_dlls :: proc(dst_dir: string, strict: bool = false, bundle_system_libs: bool = false) -> bool {
	when ODIN_OS == .Windows {
		_ = bundle_system_libs
		os.make_directory_all(dst_dir)
		for dll in RUNTIME_DLLS {
			src := ""
			if os.exists(dll) {
				src = dll
			} else {
				alt := fmt.tprintf("haati/%s", dll)
				if os.exists(alt) {
					src = alt
				}
			}
			if src == "" {
				if strict {
					fmt.eprintfln("haati: required runtime DLL missing: %s", dll)
					return false
				}
				continue
			}

			dst := fmt.tprintf("%s/%s", dst_dir, dll)
			src_info, serr := os.stat(src, context.temp_allocator)
			dst_info, derr := os.stat(dst, context.temp_allocator)
			if serr == nil && derr == nil && src_info.size == dst_info.size {
				continue
			}
			if file_is_write_locked(dst) {
				if strict {
					fmt.eprintfln("haati: %s is currently locked and cannot be updated", dst)
					return false
				}
				continue
			}
			if !_copy_file(src, dst) {
				fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
				if strict do return false
			}
		}
	} else when ODIN_OS == .Linux {
		os.make_directory_all(dst_dir)
		search_dirs := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&search_dirs, "haati/lib/linux", "haati")
		if bundle_system_libs {
			append(
				&search_dirs,
				"/usr/local/lib",
				"/usr/lib",
				"/usr/lib64",
				"/usr/lib/x86_64-linux-gnu",
				"/usr/lib/aarch64-linux-gnu",
			)
		}
		copied_names := make(map[string]bool, 16, context.temp_allocator)
		for src_dir in search_dirs {
			dh, derr := os.open(src_dir)
			if derr != nil do continue
			entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
			os.close(dh)
			if rerr != nil do continue
			for e in entries {
				if e.type == .Directory || copied_names[e.name] do continue
				if !strings.has_suffix(e.name, ".so") && !strings.contains(e.name, ".so.") do continue
				if !_matches_runtime_lib_prefix(e.name) do continue
				src := fmt.tprintf("%s/%s", src_dir, e.name)
				dst := fmt.tprintf("%s/%s", dst_dir, e.name)
				src_info, serr := os.stat(src, context.temp_allocator)
				if serr != nil do continue
				dst_info, dserr := os.stat(dst, context.temp_allocator)
				if dserr == nil && src_info.size == dst_info.size {
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
					continue
				}
				if _copy_file(src, dst) {
					_chmod_executable_posix(dst)
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
				} else if strict {
					fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
					return false
				}
			}
		}
		if strict && bundle_system_libs && len(copied_names) == 0 {
			fmt.eprintln("haati: failed to locate any SDL3/audio runtime .so libraries for packaging")
			return false
		}
	} else when ODIN_OS == .Darwin {
		os.make_directory_all(dst_dir)
		search_dirs := make([dynamic]string, 0, 6, context.temp_allocator)
		append(&search_dirs, "haati/lib/darwin", "haati")
		if bundle_system_libs {
			append(&search_dirs, "/opt/homebrew/lib", "/usr/local/lib", "/opt/local/lib")
		}
		copied_names := make(map[string]bool, 16, context.temp_allocator)
		for src_dir in search_dirs {
			dh, derr := os.open(src_dir)
			if derr != nil do continue
			entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
			os.close(dh)
			if rerr != nil do continue
			for e in entries {
				if e.type == .Directory || copied_names[e.name] do continue
				if !strings.has_suffix(e.name, ".dylib") do continue
				if !_matches_runtime_lib_prefix(e.name) do continue
				src := fmt.tprintf("%s/%s", src_dir, e.name)
				dst := fmt.tprintf("%s/%s", dst_dir, e.name)
				src_info, serr := os.stat(src, context.temp_allocator)
				if serr != nil do continue
				dst_info, dserr := os.stat(dst, context.temp_allocator)
				if dserr == nil && src_info.size == dst_info.size {
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
					continue
				}
				if _copy_file(src, dst) {
					_chmod_executable_posix(dst)
					adhoc_codesign_darwin(dst)
					copied_names[strings.clone(e.name, context.temp_allocator)] = true
				} else if strict {
					fmt.eprintfln("haati: failed to copy %s -> %s", src, dst)
					return false
				}
			}
		}
		if strict && bundle_system_libs && len(copied_names) == 0 {
			fmt.eprintln("haati: failed to locate any SDL3/audio runtime .dylib libraries for packaging")
			return false
		}
	}
	return true
}

@(private = "file")
_sanitize_app_name :: proc(raw: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(raw) {
		c := raw[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' || c == ' ' {
			strings.write_byte(&b, c)
		}
	}
	s := strings.trim(strings.to_string(b), " .")
	if s == "" || s == "." || s == ".." || strings.contains(s, "..") {
		return "HaatiGame"
	}
	return s
}

@(private = "file")
_xml_escape :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(s) {
		switch s[i] {
		case '&':  strings.write_string(&b, "&amp;")
		case '<':  strings.write_string(&b, "&lt;")
		case '>':  strings.write_string(&b, "&gt;")
		case '"':  strings.write_string(&b, "&quot;")
		case '\'': strings.write_string(&b, "&apos;")
		case:      strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
_sh_single_quote :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '\'')
	for i in 0 ..< len(s) {
		if s[i] == '\'' {
			strings.write_string(&b, "'\\''")
		} else {
			strings.write_byte(&b, s[i])
		}
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}

@(private = "file")
_desktop_exec_quote :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"', '`', '$', '\\':
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, c)
		case '%':
			strings.write_string(&b, "%%")
		case:
			strings.write_byte(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
_rewrite_darwin_dylib_refs :: proc(target_macho: string, bundled_names: map[string]bool) {
	when ODIN_OS == .Darwin {
		st, out, _, err := os.process_exec({command = {"otool", "-L", target_macho}}, context.temp_allocator)
		if err != nil || st.exit_code != 0 do return
		text := string(out)
		first := true
		for line in strings.split_lines_iterator(&text) {
			if first {
				first = false
				continue
			}
			t := strings.trim_space(line)
			if t == "" do continue
			sp := strings.index_byte(t, ' ')
			dep := sp > 0 ? t[:sp] : t
			if strings.has_prefix(dep, "/System/") || strings.has_prefix(dep, "/usr/lib/") || strings.has_prefix(dep, "@") {
				continue
			}
			slash := strings.last_index_byte(dep, '/')
			base := slash >= 0 ? dep[slash + 1:] : dep
			if base != "" && bundled_names[base] {
				_ = run("install_name_tool", "-change", dep, fmt.tprintf("@rpath/%s", base), target_macho)
			}
		}
	} else {
		_ = target_macho
		_ = bundled_names
	}
}

@(private = "file")
_emit_macos_app_bundle :: proc(out_dir, app_name, exe_out, pak_out: string, manifest: _Pkg_Manifest, project_dir: string) -> bool {
	bundle_dir     := fmt.tprintf("%s/%s.app", out_dir, app_name)
	contents_dir   := fmt.tprintf("%s/Contents", bundle_dir)
	macos_dir      := fmt.tprintf("%s/MacOS", contents_dir)
	resources_dir  := fmt.tprintf("%s/Resources", contents_dir)
	frameworks_dir := fmt.tprintf("%s/Frameworks", contents_dir)
	_ = os.make_directory_all(macos_dir)
	_ = os.make_directory_all(resources_dir)
	_ = os.make_directory_all(frameworks_dir)

	bundle_exe := fmt.tprintf("%s/%s", macos_dir, app_name)
	if !_copy_file(exe_out, bundle_exe) {
		fmt.eprintfln("haati: package failed — could not copy %s into macOS bundle %s", exe_out, bundle_exe)
		return false
	}
	_chmod_executable_posix(bundle_exe)
	// Place `.pak` beside `Contents/MacOS/<AppName>` for CWD-agnostic VFS mounting (app.odin probes `<stem>.pak`).
	bundle_pak := fmt.tprintf("%s/%s.pak", macos_dir, app_name)
	if !_copy_file(pak_out, bundle_pak) {
		fmt.eprintfln("haati: package failed — could not copy %s into macOS bundle %s", pak_out, bundle_pak)
		return false
	}
	proj_icon := _resolve_project_icon(project_dir, manifest.icon)
	if proj_icon != "" && strings.has_suffix(strings.to_lower(proj_icon, context.temp_allocator), ".png") {
		_ = _copy_file(proj_icon, fmt.tprintf("%s/AppIcon.png", resources_dir))
	} else if os.exists("EditorIcon.png") {
		_ = _copy_file("EditorIcon.png", fmt.tprintf("%s/AppIcon.png", resources_dir))
	}
	_ = sync_runtime_dlls(frameworks_dir, false, true)
	when ODIN_OS == .Darwin {
		// Collect bundled dylib names so non-system Homebrew/MacPorts paths get rewritten to `@rpath/<name>`.
		bundled := make(map[string]bool, 16, context.temp_allocator)
		if dh, derr := os.open(frameworks_dir); derr == nil {
			if fentries, ferr := os.read_dir(dh, -1, context.temp_allocator); ferr == nil {
				for fe in fentries {
					if strings.has_suffix(fe.name, ".dylib") {
						bundled[strings.clone(fe.name, context.temp_allocator)] = true
					}
				}
			}
			os.close(dh)
		}
		// Only add `@executable_path/../Frameworks` rpath if not already present (avoids duplicate-rpath error).
		has_fw_rpath := false
		if st, lout, _, lerr := os.process_exec({command = {"otool", "-l", bundle_exe}}, context.temp_allocator); lerr == nil && st.exit_code == 0 {
			has_fw_rpath = strings.contains(string(lout), "@executable_path/../Frameworks")
		}
		if !has_fw_rpath {
			_ = run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", bundle_exe)
		}
		_rewrite_darwin_dylib_refs(bundle_exe, bundled)
		for dname in bundled {
			dpath := fmt.tprintf("%s/%s", frameworks_dir, dname)
			_ = run("install_name_tool", "-id", fmt.tprintf("@rpath/%s", dname), dpath)
			_rewrite_darwin_dylib_refs(dpath, bundled)
		}
	}

	xml_name := _xml_escape(app_name)
	xml_id_buf := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(app_name) {
		c := app_name[i]
		if c >= 'A' && c <= 'Z' do c += 'a' - 'A'
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' {
			strings.write_byte(&xml_id_buf, c)
		} else {
			strings.write_byte(&xml_id_buf, '-')
		}
	}
	xml_id := _xml_escape(strings.to_string(xml_id_buf))
	bundle_id := manifest.bundle_id != "" ? _xml_escape(manifest.bundle_id) : fmt.tprintf("com.haati.%s", xml_id)
	bundle_ver := manifest.version != "" ? _xml_escape(manifest.version) : "0.1.0"
	bundle_disp := manifest.window_title != "" ? _xml_escape(manifest.window_title) : xml_name
	plist := fmt.tprintf(
		"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
		"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
		"<plist version=\"1.0\">\n" +
		"<dict>\n" +
		"\t<key>CFBundleExecutable</key>\n\t<string>%s</string>\n" +
		"\t<key>CFBundleIdentifier</key>\n\t<string>%s</string>\n" +
		"\t<key>CFBundleName</key>\n\t<string>%s</string>\n" +
		"\t<key>CFBundlePackageType</key>\n\t<string>APPL</string>\n" +
		"\t<key>CFBundleShortVersionString</key>\n\t<string>%s</string>\n" +
		"\t<key>LSMinimumSystemVersion</key>\n\t<string>11.0</string>\n" +
		"\t<key>NSHighResolutionCapable</key>\n\t<true/>\n" +
		"</dict>\n" +
		"</plist>\n",
		xml_name,
		bundle_id,
		bundle_disp,
		bundle_ver,
	)
	_ = os.write_entire_file(fmt.tprintf("%s/Info.plist", contents_dir), transmute([]u8)plist)
	adhoc_codesign_darwin(bundle_dir)
	return true
}

@(private = "file")
_emit_linux_steamos_launchers :: proc(out_dir, app_name: string, manifest: _Pkg_Manifest, project_dir: string) {
	sh_path := fmt.tprintf("%s/%s.sh", out_dir, app_name)
	quoted_name := _sh_single_quote(app_name)
	sh_src := fmt.tprintf(
		"#!/usr/bin/env sh\n" +
		"set -eu\n" +
		"HERE=\"$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)\"\n" +
		"export LD_LIBRARY_PATH=\"$HERE:${{LD_LIBRARY_PATH:-}}\"\n" +
		"export SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR=1\n" +
		"cd \"$HERE\"\n" +
		"exec \"$HERE/\"%s \"$@\"\n",
		quoted_name,
	)
	_ = os.write_entire_file(sh_path, transmute([]u8)sh_src)
	_chmod_executable_posix(sh_path)
	_chmod_executable_posix(fmt.tprintf("%s/%s", out_dir, app_name))

	proj_icon := _resolve_project_icon(project_dir, manifest.icon)
	if proj_icon != "" && strings.has_suffix(strings.to_lower(proj_icon, context.temp_allocator), ".png") {
		_ = _copy_file(proj_icon, fmt.tprintf("%s/%s.png", out_dir, app_name))
	} else if os.exists("EditorIcon.png") {
		_ = _copy_file("EditorIcon.png", fmt.tprintf("%s/%s.png", out_dir, app_name))
	}
	desktop_path := fmt.tprintf("%s/%s.desktop", out_dir, app_name)
	desktop_exec_arg := _desktop_exec_quote(app_name)
	desktop_src := fmt.tprintf(
		"[Desktop Entry]\n" +
		"Type=Application\n" +
		"Name=%s\n" +
		"Exec=sh -c 'cd \"$(dirname \"$1\")\" && exec \"./$2.sh\"' _ %%k %s\n" +
		"Icon=%s.png\n" +
		"Categories=Game;\n" +
		"Terminal=false\n" +
		"StartupWMClass=%s\n",
		app_name,
		desktop_exec_arg,
		app_name,
		app_name,
	)
	_ = os.write_entire_file(desktop_path, transmute([]u8)desktop_src)
	_chmod_executable_posix(desktop_path)
}

cmd_package :: proc(args: []string) -> int {
	out_dir := flag_value(args, "--out")
	if out_dir == "" do out_dir = "builds/dist"
	app_name := flag_value(args, "--name")
	scene := flag_value(args, "--scene")
	// Ensure `haati/packages/<plugin>` links exist on fresh clones before validating host_pkg.
	_ = ensure_package_links()
	host_pkg := flag_value(args, "--host")
	if host_pkg == "" do host_pkg = "haati/packages/app"
	if strings.contains(host_pkg, "..") || !os.is_dir(host_pkg) {
		fmt.eprintfln("haati: invalid --host package directory: %q", host_pkg)
		return 1
	}
	want_console := has_flag(args, "--console")
	skip_import := has_flag(args, "--skip-import")

	mount := mount_project_for_compile(args)
	defer unmount_project_for_compile(&mount)
	if mount.failed do return 1

	src_catalog := "haati/library/catalog.bin"
	manifest := _Pkg_Manifest{}
	if mount.project_dir != "" {
		mpath := fmt.tprintf("%s/haati.project", mount.project_dir)
		if mdata, merr := os.read_entire_file(mpath, context.temp_allocator); merr == nil && len(mdata) > 0 {
			_ = json.unmarshal(mdata, &manifest, allocator = context.temp_allocator)
		}
		if app_name == "" {
			if manifest.name != "" {
				app_name = manifest.name
			} else {
				prev_alloc := context.allocator
				context.allocator = context.temp_allocator
				app_name = filepath.base(mount.project_dir)
				context.allocator = prev_alloc
			}
		}
		if scene == "" && manifest.main_scene != "" {
			scene = manifest.main_scene
		}
		src_catalog = fmt.tprintf("%s/library/catalog.bin", mount.project_dir)
	} else {
		if app_name == "" do app_name = "HaatiGame"
	}
	app_name = _sanitize_app_name(app_name)

	if !ensure_hot_gas_stencils() do return 1
	if !prebuild_for_project(mount.compiled_project_dir) do return 1
	if !shaders_if_available() do return 1

	os.make_directory_all(out_dir)

	rc_stage_dir := fmt.tprintf("%s/_rc_meta", out_dir)
	defer if os.exists(rc_stage_dir) && _unlink_all_junctions_under(rc_stage_dir) do os.remove_all(rc_stage_dir)

	exe_out := fmt.tprintf("%s/%s%s", out_dir, app_name, EXE)
	build_cmd := make([dynamic]string, context.temp_allocator)
	append(&build_cmd, odin_bin(), "build", host_pkg, IGNORE_ATTRS, COLLECTION_HAATI)
	if mount.collection_flag != "" do append(&build_cmd, mount.collection_flag)
	append(&build_cmd, VET, "-o:speed", fmt.tprintf("-out:%s", exe_out))
	when ODIN_OS == .Windows {
		if !want_console {
			append(&build_cmd, "-subsystem:windows")
		}
		if res_path := _resolve_windows_package_resource(rc_stage_dir, app_name, manifest, mount.project_dir); res_path != "" {
			append(&build_cmd, fmt.tprintf("-resource:%s", res_path))
		}
	} else {
		_ = want_console
		if lf := host_extra_linker_flags(false); lf != "" {
			append(&build_cmd, lf)
		}
	}
	if !step("shipping executable build", ..build_cmd[:]) do return 1
	adhoc_codesign_darwin(exe_out)

	// Unmount the temporary compile-time project junction BEFORE running `pack_assets`
	// so `_bootstrap_catalog` scanning `haati/packages/*` never double-scans the external
	// project and overwrites `"assets/..."` entries with `"packages/<slug>/assets/..."`.
	unmount_project_for_compile(&mount)

	// After `haati clean --all` or on a fresh clone, engine or project compiled artifacts
	// may not exist yet — run the headless importer pass so `pack_assets` succeeds from CLI
	// without needing a manual GUI editor boot first.
	_run_headless_import :: proc(project_arg: string) -> bool {
		editor_bin := fmt.tprintf("builds/Haati%s", EXE)
		cmd := make([dynamic]string, context.temp_allocator)
		if os.exists(editor_bin) {
			append(&cmd, editor_bin, "--import-only", project_arg)
		} else {
			when ODIN_OS != .Windows {
				if !ensure_odin_imgui_archive(false) do return false
			}
			append(&cmd, odin_bin(), "run", "haati/editor", IGNORE_ATTRS, COLLECTION_HAATI)
			when ODIN_OS != .Windows {
				if lf := host_extra_linker_flags(false); lf != "" {
					append(&cmd, lf)
				}
			}
			append(&cmd, "--", "--import-only", project_arg)
		}
		return step("headless asset import", ..cmd[:])
	}
	if !skip_import {
		// If `builds/Haati[.exe]` is missing and an external project needs both engine & project
		// imports, build the editor binary ONCE instead of running `odin run haati/editor` twice!
		if !os.exists(EDITOR_BIN) && mount.project_dir != "" {
			fmt.println("haati: building editor binary once for headless asset import")
			if !build_editor(false) {
				fmt.eprintln("haati: failed to build editor binary for headless import")
				return 1
			}
		}
		fmt.println("haati: refreshing engine asset library via headless import")
		if !_run_headless_import("--no-project") {
			fmt.eprintln("haati: headless engine asset import failed")
			return 1
		}
		if mount.project_dir != "" {
			fmt.printfln("haati: refreshing project asset library (%s) via headless import", src_catalog)
			if !_run_headless_import(fmt.tprintf("--project=%s", mount.project_dir)) {
				fmt.eprintfln("haati: headless project import failed for %s — aborting package to avoid shipping stale catalog", src_catalog)
				return 1
			}
			if !os.exists(src_catalog) {
				fmt.eprintfln("haati: headless project import completed but %s does not exist", src_catalog)
				return 1
			}
		}
	}

	pack_bin, pok := tool_bin("pack_assets", "haati/prebuild/pack_assets", {"haati/engine/catalog"}, COLLECTION_HAATI)
	if !pok do return 1

	stage_dir := fmt.tprintf("%s/_stage_data", out_dir)
	if os.exists(stage_dir) && _unlink_all_junctions_under(stage_dir) do os.remove_all(stage_dir)
	defer if os.exists(stage_dir) && _unlink_all_junctions_under(stage_dir) do os.remove_all(stage_dir)

	pak_out := fmt.tprintf("%s/%s.pak", out_dir, app_name)
	pak_args := make([dynamic]string, context.temp_allocator)
	append(&pak_args, pack_bin)
	if mount.project_dir != "" {
		append(&pak_args, fmt.tprintf("--project=%s", mount.project_dir))
	}
	append(&pak_args, src_catalog, stage_dir, pak_out)
	if scene != "" {
		append(&pak_args, scene)
	}
	if !step("asset pak archive", ..pak_args[:]) {
		return 1
	}

	when ODIN_OS == .Windows {
		if !sync_runtime_dlls(out_dir, strict = true) do return 1
	} else when ODIN_OS == .Linux {
		if !sync_runtime_dlls(out_dir, strict = true, bundle_system_libs = true) do return 1
		_emit_linux_steamos_launchers(out_dir, app_name, manifest, mount.project_dir)
	} else when ODIN_OS == .Darwin {
		if !sync_runtime_dlls(out_dir, strict = true, bundle_system_libs = true) do return 1
		if !_emit_macos_app_bundle(out_dir, app_name, exe_out, pak_out, manifest, mount.project_dir) do return 1
	}

	// Strip debug & linker artifacts from the shipping directory.
	if dh, derr := os.open(out_dir); derr == nil {
		entries, rerr := os.read_dir(dh, -1, context.temp_allocator)
		os.close(dh)
		if rerr == nil {
			strip_exts := []string{".pdb", ".ilk", ".exp", ".lib"}
			for e in entries {
				lower := strings.to_lower(e.name, context.temp_allocator)
				for ext in strip_exts {
					if strings.has_suffix(lower, ext) {
						_ = os.remove(fmt.tprintf("%s/%s", out_dir, e.name))
						break
					}
				}
			}
		}
	}

	fmt.printfln("haati: packaged %s + %s", exe_out, pak_out)
	return 0
}
