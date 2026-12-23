use std::path::Path;
use std::process::Command;

#[cfg(windows)]
use std::ffi::OsStr;
#[cfg(windows)]
use std::os::windows::ffi::OsStrExt;
#[cfg(windows)]
use std::time::{Duration, Instant};

#[cfg(windows)]
fn to_wide(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
}

/// Checks if any process with the given executable name (case-insensitive, e.g. `dropnet.exe`)
/// is currently running.
#[cfg(windows)]
pub fn is_process_running(exe_name: &str) -> bool {
    !find_process_ids(exe_name).is_empty()
}

#[cfg(not(windows))]
pub fn is_process_running(_exe_name: &str) -> bool {
    false
}

#[cfg(windows)]
pub fn find_process_ids(exe_name: &str) -> Vec<u32> {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
        TH32CS_SNAPPROCESS,
    };

    let mut pids = Vec::new();
    let self_pid = std::process::id();
    let target = exe_name.to_ascii_lowercase();

    unsafe {
        let Ok(snapshot) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) else {
            return pids;
        };

        let mut entry = PROCESSENTRY32W {
            dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };

        if Process32FirstW(snapshot, &mut entry).is_ok() {
            loop {
                let len = entry
                    .szExeFile
                    .iter()
                    .position(|&c| c == 0)
                    .unwrap_or(entry.szExeFile.len());
                let name = String::from_utf16_lossy(&entry.szExeFile[..len]).to_ascii_lowercase();
                if name == target && entry.th32ProcessID != self_pid {
                    pids.push(entry.th32ProcessID);
                }
                if Process32NextW(snapshot, &mut entry).is_err() {
                    break;
                }
            }
        }
        let _ = CloseHandle(snapshot);
    }

    pids
}

/// Gracefully closes processes matching `exe_name` (via `WM_CLOSE`), waits up to
/// `timeout_secs`, then force-terminates any remaining instances so file handles are released.
#[cfg(windows)]
pub fn close_processes(exe_name: &str, timeout_secs: u64) -> Result<(), String> {
    use windows::core::BOOL;
    use windows::Win32::Foundation::{CloseHandle, HWND, LPARAM, WPARAM};
    use windows::Win32::System::Threading::{OpenProcess, TerminateProcess, PROCESS_TERMINATE};
    use windows::Win32::UI::WindowsAndMessaging::{
        EnumWindows, GetWindowThreadProcessId, PostMessageW, WM_CLOSE,
    };

    let pids = find_process_ids(exe_name);
    if pids.is_empty() {
        return Ok(());
    }

    // 1. Ask top-level windows belonging to these PIDs to close gracefully.
    struct CloseCtx {
        pids: Vec<u32>,
    }
    unsafe extern "system" fn enum_cb(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let ctx = &*(lparam.0 as *const CloseCtx);
        let mut pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if ctx.pids.contains(&pid) {
            let _ = PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
        BOOL(1)
    }

    let ctx = CloseCtx { pids: pids.clone() };
    unsafe {
        let _ = EnumWindows(Some(enum_cb), LPARAM(&ctx as *const CloseCtx as isize));
    }

    // 2. Wait for graceful shutdown.
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    while Instant::now() < deadline {
        if find_process_ids(exe_name).is_empty() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(150));
    }

    // 3. Force-terminate any stubborn processes.
    for pid in find_process_ids(exe_name) {
        unsafe {
            if let Ok(handle) = OpenProcess(PROCESS_TERMINATE, false, pid) {
                let _ = TerminateProcess(handle, 0);
                let _ = CloseHandle(handle);
            }
        }
    }

    // Brief pause for OS to release file locks.
    std::thread::sleep(Duration::from_millis(300));
    Ok(())
}

#[cfg(not(windows))]
pub fn close_processes(_exe_name: &str, _timeout_secs: u64) -> Result<(), String> {
    Ok(())
}

/// Launches an executable detached.
pub fn launch_detached(exe: &Path, args: &[&str]) -> Result<(), String> {
    let mut cmd = Command::new(exe);
    cmd.args(args);
    if let Some(dir) = exe.parent() {
        cmd.current_dir(dir);
    }
    cmd.spawn()
        .map(|_| ())
        .map_err(|e| format!("Failed to launch {}: {e}", exe.display()))
}

/// Relaunches the current executable with UAC elevation (`runas`).
#[cfg(windows)]
pub fn relaunch_elevated(args: &str) -> Result<(), String> {
    use windows::core::PCWSTR;
    use windows::Win32::UI::Shell::ShellExecuteW;
    use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    let exe = std::env::current_exe().map_err(|e| format!("Cannot resolve exe path: {e}"))?;
    let op = to_wide("runas");
    let file = to_wide(&exe.to_string_lossy());
    let params = to_wide(args);

    let res = unsafe {
        ShellExecuteW(
            None,
            PCWSTR(op.as_ptr()),
            PCWSTR(file.as_ptr()),
            PCWSTR(params.as_ptr()),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        )
    };
    if res.0 as isize <= 32 {
        return Err("Administrator permission was declined or failed to start.".into());
    }
    Ok(())
}

#[cfg(not(windows))]
pub fn relaunch_elevated(_args: &str) -> Result<(), String> {
    Ok(())
}

/// Schedules a file to be deleted on next reboot if it cannot be removed right now.
#[cfg(windows)]
pub fn schedule_delete_on_reboot(path: &Path) {
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_DELAY_UNTIL_REBOOT};

    let wide = to_wide(&path.to_string_lossy());
    unsafe {
        let _ = MoveFileExW(PCWSTR(wide.as_ptr()), PCWSTR::null(), MOVEFILE_DELAY_UNTIL_REBOOT);
    }
}

#[cfg(not(windows))]
pub fn schedule_delete_on_reboot(_path: &Path) {}

/// Acquires a named single-instance mutex. Returns `None` if another instance is already running.
#[cfg(windows)]
pub struct SingleInstanceGuard {
    handle: windows::Win32::Foundation::HANDLE,
}

#[cfg(windows)]
impl SingleInstanceGuard {
    pub fn acquire(name: &str) -> Option<Self> {
        use windows::core::PCWSTR;
        use windows::Win32::Foundation::{CloseHandle, GetLastError, ERROR_ALREADY_EXISTS};
        use windows::Win32::System::Threading::CreateMutexW;

        let wide = to_wide(name);
        unsafe {
            let Ok(handle) = CreateMutexW(None, false, PCWSTR(wide.as_ptr())) else {
                return None;
            };
            if GetLastError() == ERROR_ALREADY_EXISTS {
                let _ = CloseHandle(handle);
                return None;
            }
            Some(Self { handle })
        }
    }
}

#[cfg(windows)]
impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = windows::Win32::Foundation::CloseHandle(self.handle);
        }
    }
}

#[cfg(not(windows))]
pub struct SingleInstanceGuard;

#[cfg(not(windows))]
impl SingleInstanceGuard {
    pub fn acquire(_name: &str) -> Option<Self> {
        Some(Self)
    }
}
