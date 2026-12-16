#+build windows
package engine

// Windows file-manager integration: move-to-Trash (Recycle Bin),
// reveal-in-Explorer, and open-with-OS.
// Uses native Win32 Shell32 APIs (`SHFileOperationW` & `ShellExecuteW`) for <1ms
// non-blocking execution without spawning PowerShell or cmd.exe subprocesses.

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import core "core"

foreign import shell32 "system:Shell32.lib"
foreign import user32 "system:User32.lib"

@(private = "file")
_WNDENUMPROC :: #type proc "system" (hwnd: win32.HWND, lparam: win32.LPARAM) -> win32.BOOL

@(default_calling_convention = "system")
foreign user32 {
	@(private = "file")
	EnumThreadWindows :: proc(dwThreadId: win32.DWORD, lpfn: _WNDENUMPROC, lParam: win32.LPARAM) -> win32.BOOL ---
	@(private = "file")
	GetAsyncKeyState :: proc(vKey: i32) -> i16 ---
}

@(private = "file")
FO_DELETE          :: u32(0x0003)
@(private = "file")
FOF_SILENT         :: u16(0x0004)
@(private = "file")
FOF_NOCONFIRMATION :: u16(0x0010)
@(private = "file")
FOF_ALLOWUNDO      :: u16(0x0040)
@(private = "file")
FOF_NOERRORUI      :: u16(0x0400)

@(private = "file")
SHFILEOPSTRUCTW :: struct {
	hwnd:                  win32.HWND,
	wFunc:                 u32,
	pFrom:                 [^]u16,
	pTo:                   [^]u16,
	fFlags:                u16,
	fAnyOperationsAborted: win32.BOOL,
	hNameMappings:         rawptr,
	lpszProgressTitle:     win32.LPCWSTR,
}

@(default_calling_convention = "system")
foreign shell32 {
	SHFileOperationW :: proc(lpFileOp: ^SHFILEOPSTRUCTW) -> i32 ---
}

@(private = "file")
_collect_nested_dir_links :: proc(dir: string, out: ^[dynamic]string) -> bool {
	h, err := os.open(dir)
	if err != nil do return false
	defer os.close(h)
	entries, rerr := os.read_dir(h, -1, context.temp_allocator)
	if rerr != nil do return false
	defer os.file_info_slice_delete(entries, context.temp_allocator)
	for e in entries {
		if e.name == "." || e.name == ".." do continue
		child, jerr := filepath.join({dir, e.name}, context.temp_allocator)
		if jerr != nil || child == "" do return false
		if e.type == .Symlink || os_is_symlink_or_junction(child) {
			append(out, child)
			continue
		}
		if e.type == .Directory {
			if !_collect_nested_dir_links(child, out) do return false
		}
	}
	return true
}

@(private = "file")
_unlink_nested_dir_links :: proc(dir: string) -> bool {
	links := make([dynamic]string, 0, 8, context.temp_allocator)
	if !_collect_nested_dir_links(dir, &links) do return false
	for lnk in links {
		if !os_remove_dir_link(lnk) do return false
	}
	return true
}

// Moves a file or directory into the OS Recycle Bin cleanly (no permanent delete).
os_move_to_trash :: proc(path: string) -> bool {
	abs, abs_err := filepath.abs(path, context.temp_allocator)
	if abs_err != nil do abs = path
	// Refuse direct symlinks/junctions (callers must unlink via os_remove_dir_link),
	// and fail closed if any nested directory/symlink cannot be enumerated or unlinked
	// BEFORE handing the tree to SHFileOperationW.
	if os_is_symlink_or_junction(abs) do return false
	if os.is_dir(abs) {
		if !_unlink_nested_dir_links(abs) do return false
	}
	win_path, _ := strings.replace_all(abs, "/", "\\", context.temp_allocator)
	// SHFileOperationW requires no trailing backslash on directories and double-NUL termination (\0\0)
	for len(win_path) > 3 && strings.ends_with(win_path, "\\") {
		win_path = win_path[:len(win_path) - 1]
	}

	wstr := win32.utf8_to_utf16(win_path, context.temp_allocator)
	if len(wstr) == 0 {
		return false
	}
	double_nul := make([]u16, len(wstr) + 2, context.temp_allocator)
	copy(double_nul[:len(wstr)], wstr)
	double_nul[len(wstr)]     = 0
	double_nul[len(wstr) + 1] = 0

	op := SHFILEOPSTRUCTW{
		wFunc  = FO_DELETE,
		pFrom  = raw_data(double_nul),
		fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI,
	}
	wolf_guard_blocking_begin()
	res := SHFileOperationW(&op)
	wolf_guard_blocking_end()
	// NEVER fall back to permanent `os.remove`: user cancel or Recycle Bin error must preserve files.
	return res == 0 && !bool(op.fAnyOperationsAborted)
}

// Opens a file or folder with its OS-associated application.
os_open_in_os :: proc(path: string) -> bool {
	abs, abs_err := filepath.abs(path, context.temp_allocator)
	if abs_err != nil do abs = path
	win_path, _ := strings.replace_all(abs, "/", "\\", context.temp_allocator)
	wpath := win32.utf8_to_wstring(win_path, context.temp_allocator)
	inst := win32.ShellExecuteW(nil, win32.L("open"), wpath, nil, nil, win32.SW_SHOWNORMAL)
	return uintptr(inst) > 32
}

// Reveals (selects) a file or directory in Windows Explorer without leaking a process handle.
os_reveal_in_os :: proc(path: string) -> bool {
	abs, abs_err := filepath.abs(path, context.temp_allocator)
	if abs_err != nil do abs = path
	win_path, _ := strings.replace_all(abs, "/", "\\", context.temp_allocator)
	wargs := win32.utf8_to_wstring(fmt.tprintf("/select,%s", win_path), context.temp_allocator)
	inst := win32.ShellExecuteW(nil, win32.L("open"), win32.L("explorer.exe"), wargs, nil, win32.SW_SHOWNORMAL)
	return uintptr(inst) > 32
}

@(private = "file")
_CLSCTX_INPROC_SERVER :: u32(0x1)
@(private = "file")
_FOS_NOCHANGEDIR     :: u32(0x00000008)
@(private = "file")
_FOS_PICKFOLDERS     :: u32(0x00000020)
@(private = "file")
_FOS_FORCEFILESYSTEM :: u32(0x00000040)
@(private = "file")
_FOS_PATHMUSTEXIST   :: u32(0x00000800)
@(private = "file")
_SIGDN_FILESYSPATH   :: u32(0x80058000)

@(private = "file")
_CLSID_FileOpenDialog := win32.GUID{0xDC1C5A9C, 0xE88A, 0x4DDE, {0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7}}
@(private = "file")
_IID_IFileOpenDialog  := win32.GUID{0xD57C7288, 0xD4AD, 0x4768, {0xBE, 0x02, 0x9D, 0x96, 0x95, 0x32, 0xD9, 0x60}}
@(private = "file")
_IID_IShellItem       := win32.GUID{0x43826D1E, 0xE718, 0x42EE, {0xBC, 0x55, 0xA1, 0xE2, 0x61, 0xC3, 0x7B, 0xFE}}

@(private = "file")
_IShellItem :: struct {
	lpVtbl: ^_IShellItem_Vtbl,
}

@(private = "file")
_IShellItem_Vtbl :: struct {
	QueryInterface: proc "system" (This: ^_IShellItem, riid: ^win32.GUID, ppvObject: ^rawptr) -> win32.HRESULT,
	AddRef:         proc "system" (This: ^_IShellItem) -> u32,
	Release:        proc "system" (This: ^_IShellItem) -> u32,
	BindToHandler:  rawptr,
	GetParent:      rawptr,
	GetDisplayName: proc "system" (This: ^_IShellItem, sigdnName: u32, ppszName: ^win32.wstring) -> win32.HRESULT,
	GetAttributes:  rawptr,
	Compare:        rawptr,
}

@(private = "file")
_IFileOpenDialog :: struct {
	lpVtbl: ^_IFileOpenDialog_Vtbl,
}

@(private = "file")
_IFileOpenDialog_Vtbl :: struct {
	// IUnknown (0..2)
	QueryInterface:      proc "system" (This: ^_IFileOpenDialog, riid: ^win32.GUID, ppvObject: ^rawptr) -> win32.HRESULT,
	AddRef:              proc "system" (This: ^_IFileOpenDialog) -> u32,
	Release:             proc "system" (This: ^_IFileOpenDialog) -> u32,
	// IModalWindow (3)
	Show:                proc "system" (This: ^_IFileOpenDialog, hwndOwner: win32.HWND) -> win32.HRESULT,
	// IFileDialog (4..26)
	SetFileTypes:        rawptr,
	SetFileTypeIndex:    rawptr,
	GetFileTypeIndex:    rawptr,
	Advise:              rawptr,
	Unadvise:            rawptr,
	SetOptions:          proc "system" (This: ^_IFileOpenDialog, fos: u32) -> win32.HRESULT,
	GetOptions:          proc "system" (This: ^_IFileOpenDialog, pfos: ^u32) -> win32.HRESULT,
	SetDefaultFolder:    proc "system" (This: ^_IFileOpenDialog, psi: ^_IShellItem) -> win32.HRESULT,
	SetFolder:           proc "system" (This: ^_IFileOpenDialog, psi: ^_IShellItem) -> win32.HRESULT,
	GetFolder:           rawptr,
	GetCurrentSelection: rawptr,
	SetFileName:         rawptr,
	GetFileName:         rawptr,
	SetTitle:            proc "system" (This: ^_IFileOpenDialog, pszTitle: win32.LPCWSTR) -> win32.HRESULT,
	SetOkButtonLabel:    rawptr,
	SetFileNameLabel:    rawptr,
	GetResult:           proc "system" (This: ^_IFileOpenDialog, ppsi: ^^_IShellItem) -> win32.HRESULT,
	AddPlace:            rawptr,
	SetDefaultExtension: rawptr,
	Close:               rawptr,
	SetClientGuid:       rawptr,
	ClearClientData:     rawptr,
	SetFilter:           rawptr,
	// IFileOpenDialog (27..28)
	GetResults:          rawptr,
	GetSelectedItems:    rawptr,
}

@(private = "file")
_Folder_Pick_Job :: struct {
	owner_hwnd:  win32.HWND,
	default_dir: string,
	title:       string,
	cb:          OS_Folder_Pick_Callback,
	userdata:    rawptr,
}

@(private = "file")
_Folder_Pick_Commit :: struct {
	cb:       OS_Folder_Pick_Callback,
	userdata: rawptr,
	picked:   string,
}

@(private = "file")
_folder_pick_commit_main :: proc(raw: rawptr) {
	c := (^_Folder_Pick_Commit)(raw)
	if c == nil do return
	alloc := runtime.default_allocator()
	defer {
		if c.picked != "" do delete(c.picked, alloc)
		free(c, alloc)
	}
	if intrinsics.atomic_load_explicit(&_os_folder_pick_shutting_down, .Acquire) != 0 do return
	if c.cb != nil {
		c.cb(c.userdata, c.picked)
	}
}

@(private = "file")
_folder_pick_thread_proc :: proc "system" (param: rawptr) -> win32.DWORD {
	context = runtime.default_context()
	j := (^_Folder_Pick_Job)(param)
	if j == nil do return 0
	alloc := runtime.default_allocator()
	defer {
		delete(j.default_dir, alloc)
		delete(j.title, alloc)
		free(j, alloc)
		free_all(context.temp_allocator)
	}

	picked := ""
	co_mode := win32.COINIT(u32(win32.COINIT.APARTMENTTHREADED) | u32(win32.COINIT.DISABLE_OLE1DDE))
	hr := win32.CoInitializeEx(nil, co_mode)
	if hr >= 0 {
		defer win32.CoUninitialize()
		dlg: ^_IFileOpenDialog = nil
		if win32.CoCreateInstance(cast(win32.REFCLSID)&_CLSID_FileOpenDialog, nil, _CLSCTX_INPROC_SERVER, cast(win32.REFIID)&_IID_IFileOpenDialog, (^rawptr)(&dlg)) >= 0 && dlg != nil {
			defer dlg.lpVtbl.Release(dlg)

			opts: u32 = 0
			_ = dlg.lpVtbl.GetOptions(dlg, &opts)
			_ = dlg.lpVtbl.SetOptions(dlg, opts | _FOS_PICKFOLDERS | _FOS_FORCEFILESYSTEM | _FOS_PATHMUSTEXIST | _FOS_NOCHANGEDIR)

			if j.title != "" {
				wtitle := win32.utf8_to_wstring(j.title, context.temp_allocator)
				_ = dlg.lpVtbl.SetTitle(dlg, wtitle)
			}
			if j.default_dir != "" && os.is_dir(j.default_dir) {
				abs_d, aerr := filepath.abs(j.default_dir, context.temp_allocator)
				if aerr != nil do abs_d = j.default_dir
				win_d, _ := strings.replace_all(abs_d, "/", "\\", context.temp_allocator)
				for len(win_d) > 3 && strings.ends_with(win_d, "\\") {
					win_d = win_d[:len(win_d) - 1]
				}
				wdir := win32.utf8_to_wstring(win_d, context.temp_allocator)
				folder_item: ^_IShellItem = nil
				if win32.SHCreateItemFromParsingName(wdir, nil, cast(win32.REFIID)&_IID_IShellItem, (^rawptr)(&folder_item)) >= 0 && folder_item != nil {
					_ = dlg.lpVtbl.SetFolder(dlg, folder_item)
					_ = dlg.lpVtbl.SetDefaultFolder(dlg, folder_item)
					folder_item.lpVtbl.Release(folder_item)
				}
			}

			if dlg.lpVtbl.Show(dlg, j.owner_hwnd) >= 0 {
				res_item: ^_IShellItem = nil
				if dlg.lpVtbl.GetResult(dlg, &res_item) >= 0 && res_item != nil {
					defer res_item.lpVtbl.Release(res_item)
					psz: win32.wstring = nil
					if res_item.lpVtbl.GetDisplayName(res_item, _SIGDN_FILESYSPATH, &psz) >= 0 && psz != nil {
						defer win32.CoTaskMemFree(rawptr(psz))
						if utf8, uerr := win32.wstring_to_utf8(psz, -1, context.temp_allocator); uerr == nil {
							picked = utf8
						}
					}
				}
			}
		}
	}

	if j.cb != nil && intrinsics.atomic_load_explicit(&_os_folder_pick_shutting_down, .Acquire) == 0 && core.job_system_is_running() {
		commit := new(_Folder_Pick_Commit, alloc)
		commit.cb       = j.cb
		commit.userdata = j.userdata
		if picked != "" {
			commit.picked = strings.clone(picked, alloc)
		}
		core.job_commit_main(_folder_pick_commit_main, rawptr(commit))
	}
	return 0
}

@(private = "file")
_Folder_Pick_Thread_Entry :: struct {
	handle: win32.HANDLE,
	tid:    win32.DWORD,
}
@(private = "file")
_fp_threads_mu: sync.Mutex
@(private = "file")
_fp_threads: [dynamic]_Folder_Pick_Thread_Entry

@(private = "file")
_fp_close_thread_window_cb :: proc "system" (hwnd: win32.HWND, lparam: win32.LPARAM) -> win32.BOOL {
	_ = lparam
	win32.PostMessageW(hwnd, win32.WM_CLOSE, 0, 0)
	return win32.TRUE
}

@(private = "package")
_os_folder_pick_windows_shutdown :: proc() {
	entries := make([dynamic]_Folder_Pick_Thread_Entry, 0, 4, context.temp_allocator)
	sync.mutex_lock(&_fp_threads_mu)
	if _fp_threads != nil {
		for e in _fp_threads do append(&entries, e)
		delete(_fp_threads)
		_fp_threads = nil
	}
	sync.mutex_unlock(&_fp_threads_mu)

	for e in entries {
		if e.handle == nil do continue
		for attempt in 0 ..< 4 {
			if e.tid != 0 {
				EnumThreadWindows(e.tid, _fp_close_thread_window_cb, 0)
			}
			wait_ms := win32.DWORD(150 if attempt < 3 else 1000)
			if win32.WaitForSingleObject(e.handle, wait_ms) == win32.WAIT_OBJECT_0 {
				break
			}
		}
		win32.CloseHandle(e.handle)
	}
}

// Opens the modern Windows Explorer folder picker (IFileOpenDialog + FOS_PICKFOLDERS) on a
// dedicated Single-Threaded Apartment OS thread so SDL3 GPU/WASAPI COM MTA never degrades
// into the legacy Win95 SHBrowseForFolder tree dialog.
os_pick_folder_async :: proc(owner_hwnd: rawptr, default_dir: string, title: string, cb: OS_Folder_Pick_Callback, userdata: rawptr = nil) {
	if intrinsics.atomic_load_explicit(&_os_folder_pick_shutting_down, .Acquire) != 0 {
		if cb != nil do cb(userdata, "")
		return
	}
	alloc := runtime.default_allocator()
	job := new(_Folder_Pick_Job, alloc)
	job.owner_hwnd  = win32.HWND(owner_hwnd)
	job.default_dir = strings.clone(default_dir, alloc)
	job.title       = strings.clone(title, alloc)
	job.cb          = cb
	job.userdata    = userdata

	tid: win32.DWORD = 0
	th := win32.CreateThread(nil, 0, _folder_pick_thread_proc, rawptr(job), 0, &tid)
	if th != nil {
		sync.mutex_lock(&_fp_threads_mu)
		if _fp_threads == nil {
			_fp_threads = make([dynamic]_Folder_Pick_Thread_Entry, 0, 4, alloc)
		}
		// Reap any already-exited picker handles so OS handles never accumulate across sessions.
		for i := len(_fp_threads) - 1; i >= 0; i -= 1 {
			if win32.WaitForSingleObject(_fp_threads[i].handle, 0) == win32.WAIT_OBJECT_0 {
				win32.CloseHandle(_fp_threads[i].handle)
				unordered_remove(&_fp_threads, i)
			}
		}
		if intrinsics.atomic_load_explicit(&_os_folder_pick_shutting_down, .Acquire) != 0 {
			sync.mutex_unlock(&_fp_threads_mu)
			if tid != 0 do EnumThreadWindows(tid, _fp_close_thread_window_cb, 0)
			_ = win32.WaitForSingleObject(th, 1000)
			win32.CloseHandle(th)
			return
		}
		append(&_fp_threads, _Folder_Pick_Thread_Entry{handle = th, tid = tid})
		sync.mutex_unlock(&_fp_threads_mu)
		return
	}
	delete(job.default_dir, alloc)
	delete(job.title, alloc)
	free(job, alloc)
	if cb != nil {
		cb(userdata, "")
	}
}

// Queries whether Shift is currently held (safe to call before SDL/window init).
os_shift_key_held :: proc() -> bool {
	return (u16(GetAsyncKeyState(0x10)) & 0x8000) != 0
}
