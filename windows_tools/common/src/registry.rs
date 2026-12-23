use crate::{APP_EXE, APP_NAME, PUBLISHER, UNINSTALLER_EXE};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstalledInfo {
    pub install_dir: PathBuf,
    pub version: String,
    pub build_number: u32,
    pub per_machine: bool,
    pub start_menu_shortcut: bool,
    pub desktop_shortcut: bool,
}

pub const DROPNET_REG_SUBKEY: &str = r"Software\DropNet";
pub const UNINSTALL_REG_SUBKEY: &str =
    r"Software\Microsoft\Windows\CurrentVersion\Uninstall\DropNet";

/// Default per-user install path (`%LOCALAPPDATA%\Programs\DropNet`).
pub fn default_install_dir() -> PathBuf {
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        PathBuf::from(local).join("Programs").join(APP_NAME)
    } else {
        PathBuf::from(r"C:\Program Files").join(APP_NAME)
    }
}

/// Returns true if `dir` is under `Program Files` or cannot be written without elevation.
pub fn requires_elevation(dir: &Path) -> bool {
    let lower = dir.to_string_lossy().to_ascii_lowercase();
    if lower.contains(r"\program files") || lower.contains(r"\windows\") {
        return true;
    }
    // Probe write access by walking up to the nearest existing ancestor.
    let mut probe = dir.to_path_buf();
    while !probe.exists() {
        if !probe.pop() {
            return true;
        }
    }
    let test_file = probe.join(format!(".dropnet_write_test_{}", std::process::id()));
    match fs::File::create(&test_file) {
        Ok(_) => {
            let _ = fs::remove_file(&test_file);
            false
        }
        Err(_) => true,
    }
}

/// Parses `version: 2.7.0+30` from `<install_dir>\data\flutter_assets\pubspec.yaml`.
pub fn read_version_from_pubspec(install_dir: &Path) -> Option<(String, u32)> {
    let pubspec_path = install_dir
        .join("data")
        .join("flutter_assets")
        .join("pubspec.yaml");
    let content = fs::read_to_string(pubspec_path).ok()?;
    parse_pubspec_version(&content)
}

pub fn parse_pubspec_version(content: &str) -> Option<(String, u32)> {
    for line in content.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("version:") {
            let val = rest.trim();
            if let Some((ver, build)) = val.split_once('+') {
                if let Ok(num) = build.trim().parse::<u32>() {
                    return Some((ver.trim().to_string(), num));
                }
            }
        }
    }
    None
}

/// All DropNet user-data directories on Windows (preferences, welcome flag,
/// device name, paired peers, TLS certs, SQLite history DB).
pub fn app_data_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Ok(roaming) = std::env::var("APPDATA") {
        dirs.push(PathBuf::from(roaming).join("com.dropnet").join("DropNet"));
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        dirs.push(PathBuf::from(local).join("com.dropnet").join("DropNet"));
    }
    dirs
}

/// Parent `com.dropnet` vendor folders to remove if empty after deleting `DropNet`.
pub fn app_data_parent_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Ok(roaming) = std::env::var("APPDATA") {
        dirs.push(PathBuf::from(roaming).join("com.dropnet"));
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        dirs.push(PathBuf::from(local).join("com.dropnet"));
    }
    dirs
}

#[cfg(windows)]
pub fn detect_installed() -> Option<InstalledInfo> {
    use winreg::enums::*;
    use winreg::RegKey;

    for (root, per_machine) in [(HKEY_CURRENT_USER, false), (HKEY_LOCAL_MACHINE, true)] {
        let hive = RegKey::predef(root);
        if let Ok(key) = hive.open_subkey(DROPNET_REG_SUBKEY) {
            let install_path: String = key.get_value("InstallPath").unwrap_or_default();
            if !install_path.is_empty() {
                let dir = PathBuf::from(&install_path);
                if dir.join(APP_EXE).exists() {
                    let (pubspec_ver, pubspec_build) = read_version_from_pubspec(&dir)
                        .unwrap_or_else(|| ("0.0.0".into(), 0));
                    let version: String = key
                        .get_value("Version")
                        .unwrap_or_else(|_| pubspec_ver.clone());
                    let build_number: u32 = key
                        .get_value("BuildNumber")
                        .unwrap_or(pubspec_build);
                    let start_menu_shortcut: u32 = key.get_value("StartMenuShortcut").unwrap_or(1);
                    let desktop_shortcut: u32 = key.get_value("DesktopShortcut").unwrap_or(0);
                    return Some(InstalledInfo {
                        install_dir: dir,
                        version,
                        build_number: if build_number > 0 { build_number } else { pubspec_build },
                        per_machine,
                        start_menu_shortcut: start_menu_shortcut != 0,
                        desktop_shortcut: desktop_shortcut != 0,
                    });
                }
            }
        }
    }
    None
}

#[cfg(not(windows))]
pub fn detect_installed() -> Option<InstalledInfo> {
    None
}

#[cfg(windows)]
pub fn write_install_registration(
    install_dir: &Path,
    version: &str,
    build_number: u32,
    per_machine: bool,
    start_menu_shortcut: bool,
    desktop_shortcut: bool,
) -> Result<(), String> {
    use winreg::enums::*;
    use winreg::RegKey;

    let root = if per_machine {
        HKEY_LOCAL_MACHINE
    } else {
        HKEY_CURRENT_USER
    };
    let hive = RegKey::predef(root);

    let (app_key, _) = hive
        .create_subkey(DROPNET_REG_SUBKEY)
        .map_err(|e| format!("Failed writing DropNet registry key: {e}"))?;
    let dir_str = install_dir.to_string_lossy().to_string();
    app_key
        .set_value("InstallPath", &dir_str)
        .map_err(|e| format!("Failed setting InstallPath: {e}"))?;
    app_key
        .set_value("Version", &version)
        .map_err(|e| format!("Failed setting Version: {e}"))?;
    app_key
        .set_value("BuildNumber", &build_number)
        .map_err(|e| format!("Failed setting BuildNumber: {e}"))?;
    app_key
        .set_value("StartMenuShortcut", &(if start_menu_shortcut { 1u32 } else { 0u32 }))
        .map_err(|e| format!("Failed setting StartMenuShortcut: {e}"))?;
    app_key
        .set_value("DesktopShortcut", &(if desktop_shortcut { 1u32 } else { 0u32 }))
        .map_err(|e| format!("Failed setting DesktopShortcut: {e}"))?;

    let (uninst_key, _) = hive
        .create_subkey(UNINSTALL_REG_SUBKEY)
        .map_err(|e| format!("Failed writing Uninstall registry key: {e}"))?;

    let exe_path = install_dir.join(APP_EXE);
    let uninst_path = install_dir.join(UNINSTALLER_EXE);
    let est_size_kb = dir_size_bytes(install_dir) / 1024;

    let _ = uninst_key.set_value("DisplayName", &APP_NAME);
    let _ = uninst_key.set_value("DisplayVersion", &version);
    let _ = uninst_key.set_value("Publisher", &PUBLISHER);
    let _ = uninst_key.set_value("DisplayIcon", &format!("{},0", exe_path.to_string_lossy()));
    let _ = uninst_key.set_value("InstallLocation", &dir_str);
    let _ = uninst_key.set_value(
        "UninstallString",
        &format!("\"{}\"", uninst_path.to_string_lossy()),
    );
    let _ = uninst_key.set_value(
        "QuietUninstallString",
        &format!("\"{}\" --quiet", uninst_path.to_string_lossy()),
    );
    let _ = uninst_key.set_value("URLInfoAbout", &"https://dropnet.arijeet.in");
    let _ = uninst_key.set_value("EstimatedSize", &(est_size_kb as u32));
    let _ = uninst_key.set_value("NoModify", &1u32);
    let _ = uninst_key.set_value("NoRepair", &1u32);

    Ok(())
}

#[cfg(not(windows))]
pub fn write_install_registration(
    _install_dir: &Path,
    _version: &str,
    _build_number: u32,
    _per_machine: bool,
    _start_menu_shortcut: bool,
    _desktop_shortcut: bool,
) -> Result<(), String> {
    Ok(())
}

#[cfg(windows)]
pub fn remove_install_registration() {
    use winreg::enums::*;
    use winreg::RegKey;

    for root in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] {
        let hive = RegKey::predef(root);
        let _ = hive.delete_subkey_all(UNINSTALL_REG_SUBKEY);
        let _ = hive.delete_subkey_all(DROPNET_REG_SUBKEY);
    }
}

#[cfg(not(windows))]
pub fn remove_install_registration() {}

pub fn dir_size_bytes(path: &Path) -> u64 {
    let mut total = 0u64;
    if let Ok(entries) = fs::read_dir(path) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.is_dir() {
                total = total.saturating_add(dir_size_bytes(&p));
            } else if let Ok(meta) = entry.metadata() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_pubspec_version_and_build() {
        let sample = "name: dropnet\nversion: 2.7.0+30\nenvironment:\n";
        assert_eq!(parse_pubspec_version(sample), Some(("2.7.0".into(), 30)));
    }
}
