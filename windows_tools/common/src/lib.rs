pub mod archive;
pub mod manifest;
pub mod process;
pub mod registry;
pub mod shortcuts;
pub mod ui;

pub const APP_NAME: &str = "DropNet";
pub const PUBLISHER: &str = "Arijeet Das";
pub const APP_EXE: &str = "dropnet.exe";
pub const UPDATER_EXE: &str = "Updater.exe";
pub const UNINSTALLER_EXE: &str = "Uninstaller.exe";
pub const DEFAULT_MANIFEST_URL: &str = "https://dropnet.arijeet.in/updates/windows/latest.json";

/// Returns the manifest URL, allowing `DROPNET_MANIFEST_URL` to override it
/// during local verification.
pub fn manifest_url() -> String {
    std::env::var("DROPNET_MANIFEST_URL")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_MANIFEST_URL.to_string())
}
