use crate::{APP_EXE, APP_NAME};
use std::fs;
use std::path::{Path, PathBuf};

/// Returns the Start Menu Programs shortcut path (`DropNet.lnk`).
pub fn start_menu_shortcut_path(per_machine: bool) -> Option<PathBuf> {
    if per_machine {
        std::env::var("ProgramData").ok().map(|pd| {
            PathBuf::from(pd)
                .join(r"Microsoft\Windows\Start Menu\Programs")
                .join(format!("{APP_NAME}.lnk"))
        })
    } else {
        std::env::var("APPDATA").ok().map(|ad| {
            PathBuf::from(ad)
                .join(r"Microsoft\Windows\Start Menu\Programs")
                .join(format!("{APP_NAME}.lnk"))
        })
    }
}

/// Returns the Desktop shortcut path (`DropNet.lnk`).
pub fn desktop_shortcut_path(per_machine: bool) -> Option<PathBuf> {
    if per_machine {
        std::env::var("PUBLIC")
            .ok()
            .map(|p| PathBuf::from(p).join("Desktop").join(format!("{APP_NAME}.lnk")))
    } else {
        std::env::var("USERPROFILE")
            .ok()
            .map(|p| PathBuf::from(p).join("Desktop").join(format!("{APP_NAME}.lnk")))
    }
}

/// Creates a `.lnk` Windows Shell shortcut using native COM (`IShellLinkW` + `IPersistFile`).
#[cfg(windows)]
pub fn create_shortcut(
    shortcut_path: &Path,
    target_exe: &Path,
    working_dir: &Path,
    description: &str,
) -> Result<(), String> {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use windows::core::{Interface, PCWSTR};
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, IPersistFile, CLSCTX_INPROC_SERVER,
        COINIT_APARTMENTTHREADED,
    };
    use windows::Win32::UI::Shell::{IShellLinkW, ShellLink};

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    if let Some(parent) = shortcut_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed creating shortcut directory: {e}"))?;
    }

    unsafe {
        let init = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let should_uninit = init.is_ok();

        let result = (|| -> Result<(), String> {
            let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)
                .map_err(|e| format!("Failed creating ShellLink COM object: {e}"))?;

            let target_w = to_wide(&target_exe.to_string_lossy());
            let dir_w = to_wide(&working_dir.to_string_lossy());
            let desc_w = to_wide(description);
            let lnk_w = to_wide(&shortcut_path.to_string_lossy());

            link.SetPath(PCWSTR(target_w.as_ptr()))
                .map_err(|e| format!("SetPath failed: {e}"))?;
            link.SetWorkingDirectory(PCWSTR(dir_w.as_ptr()))
                .map_err(|e| format!("SetWorkingDirectory failed: {e}"))?;
            link.SetDescription(PCWSTR(desc_w.as_ptr()))
                .map_err(|e| format!("SetDescription failed: {e}"))?;
            link.SetIconLocation(PCWSTR(target_w.as_ptr()), 0)
                .map_err(|e| format!("SetIconLocation failed: {e}"))?;

            let persist: IPersistFile = link
                .cast()
                .map_err(|e| format!("Failed casting to IPersistFile: {e}"))?;
            persist
                .Save(PCWSTR(lnk_w.as_ptr()), true)
                .map_err(|e| format!("Failed saving shortcut {}: {e}", shortcut_path.display()))?;
            Ok(())
        })();

        if should_uninit {
            CoUninitialize();
        }
        result
    }
}

#[cfg(not(windows))]
pub fn create_shortcut(
    _shortcut_path: &Path,
    _target_exe: &Path,
    _working_dir: &Path,
    _description: &str,
) -> Result<(), String> {
    Ok(())
}

/// Creates Start Menu and/or Desktop shortcuts pointing to `<install_dir>\dropnet.exe`.
pub fn create_app_shortcuts(
    install_dir: &Path,
    per_machine: bool,
    start_menu: bool,
    desktop: bool,
) -> Result<(), String> {
    let target = install_dir.join(APP_EXE);
    let desc = "Fast, private, encrypted local network file sharing";

    if start_menu {
        if let Some(p) = start_menu_shortcut_path(per_machine) {
            create_shortcut(&p, &target, install_dir, desc)?;
        }
    }
    if desktop {
        if let Some(p) = desktop_shortcut_path(per_machine) {
            create_shortcut(&p, &target, install_dir, desc)?;
        }
    }
    Ok(())
}

/// Removes all Start Menu and Desktop shortcuts (both per-user and per-machine).
pub fn remove_all_shortcuts() {
    for per_machine in [false, true] {
        if let Some(p) = start_menu_shortcut_path(per_machine) {
            let _ = fs::remove_file(p);
        }
        if let Some(p) = desktop_shortcut_path(per_machine) {
            let _ = fs::remove_file(p);
        }
    }
}
