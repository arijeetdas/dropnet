use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::Path;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LatestManifest {
    pub version: String,
    pub build_number: u32,
    pub zip_url: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub size_bytes: u64,
    #[serde(default)]
    pub release_notes_url: String,
    #[serde(default)]
    pub common_changelog: Vec<String>,
    #[serde(default)]
    pub windows_changelog: Vec<String>,
}

#[derive(Debug, Clone, Copy)]
pub struct DownloadProgress {
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub bytes_per_sec: f64,
}

impl DownloadProgress {
    pub fn fraction(&self) -> f32 {
        if self.total_bytes == 0 {
            0.0
        } else {
            (self.downloaded_bytes as f64 / self.total_bytes as f64).clamp(0.0, 1.0) as f32
        }
    }
}

/// Fetches and parses the latest Windows release manifest from `url`.
pub fn fetch_manifest(url: &str) -> Result<LatestManifest, String> {
    let agent = ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(Duration::from_secs(20))
        .user_agent("DropNet-Windows-Suite/2.7")
        .build();

    let resp = agent
        .get(url)
        .call()
        .map_err(|e| format!("Could not reach update server ({url}): {e}"))?;

    let text = resp
        .into_string()
        .map_err(|e| format!("Failed reading update manifest: {e}"))?;

    parse_manifest(&text)
}

pub fn parse_manifest(json_text: &str) -> Result<LatestManifest, String> {
    let manifest: LatestManifest = serde_json::from_str(json_text)
        .map_err(|e| format!("Invalid update manifest format: {e}"))?;

    if manifest.version.trim().is_empty() {
        return Err("Update manifest is missing version.".into());
    }
    if manifest.build_number == 0 {
        return Err("Update manifest has invalid buildNumber.".into());
    }
    if manifest.zip_url.trim().is_empty() {
        return Err("Update manifest is missing zipUrl.".into());
    }
    Ok(manifest)
}

/// Streams `url` to `dest_path`, computing SHA-256 on the fly and reporting progress.
pub fn download_and_verify<F>(
    url: &str,
    dest_path: &Path,
    expected_sha256: &str,
    expected_size: u64,
    mut on_progress: F,
) -> Result<String, String>
where
    F: FnMut(DownloadProgress),
{
    if let Some(parent) = dest_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed creating download folder: {e}"))?;
    }

    let agent = ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(20))
        .timeout_read(Duration::from_secs(60))
        .user_agent("DropNet-Windows-Suite/2.7")
        .build();

    let resp = agent
        .get(url)
        .call()
        .map_err(|e| format!("Download failed: {e}"))?;

    let content_length = resp
        .header("Content-Length")
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(expected_size);

    let mut reader = resp.into_reader();
    let mut file = File::create(dest_path)
        .map_err(|e| format!("Failed creating temporary download file: {e}"))?;

    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 64 * 1024];
    let mut downloaded: u64 = 0;
    let started = Instant::now();
    let mut last_report = Instant::now();

    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("Network read error during download: {e}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])
            .map_err(|e| format!("Disk write error during download: {e}"))?;
        hasher.update(&buf[..n]);
        downloaded += n as u64;

        if last_report.elapsed() >= Duration::from_millis(60) {
            let elapsed = started.elapsed().as_secs_f64().max(0.001);
            on_progress(DownloadProgress {
                downloaded_bytes: downloaded,
                total_bytes: content_length,
                bytes_per_sec: downloaded as f64 / elapsed,
            });
            last_report = Instant::now();
        }
    }

    file.flush()
        .map_err(|e| format!("Failed flushing downloaded file: {e}"))?;
    drop(file);

    let elapsed = started.elapsed().as_secs_f64().max(0.001);
    on_progress(DownloadProgress {
        downloaded_bytes: downloaded,
        total_bytes: content_length.max(downloaded),
        bytes_per_sec: downloaded as f64 / elapsed,
    });

    let actual_hex = hex::encode(hasher.finalize());
    let expected_norm = expected_sha256.trim().to_ascii_lowercase();
    if !expected_norm.is_empty() && actual_hex != expected_norm {
        let _ = fs::remove_file(dest_path);
        return Err(format!(
            "SHA-256 verification failed (expected {}, got {}). The download may be corrupted.",
            &expected_norm[..expected_norm.len().min(12)],
            &actual_hex[..actual_hex.len().min(12)],
        ));
    }

    Ok(actual_hex)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VersionStatus {
    UpdateAvailable,
    UpToDate,
    UnreleasedOrModified,
}

/// Compares installed build vs latest manifest build.
pub fn compare_builds(installed_build: u32, latest_build: u32) -> VersionStatus {
    if installed_build > latest_build {
        VersionStatus::UnreleasedOrModified
    } else if latest_build > installed_build {
        VersionStatus::UpdateAvailable
    } else {
        VersionStatus::UpToDate
    }
}

/// Compares installed build vs latest manifest build.
/// Returns `true` when an update is available.
pub fn is_update_available(installed_build: u32, latest_build: u32) -> bool {
    compare_builds(installed_build, latest_build) == VersionStatus::UpdateAvailable
}

/// Formats bytes into a human-friendly string (e.g., `18.4 MB`).
pub fn format_bytes(bytes: u64) -> String {
    const KB: f64 = 1024.0;
    const MB: f64 = 1024.0 * 1024.0;
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GB {
        format!("{:.2} GB", b / GB)
    } else if b >= MB {
        format!("{:.1} MB", b / MB)
    } else if b >= KB {
        format!("{:.0} KB", b / KB)
    } else {
        format!("{bytes} B")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_manifest() {
        let raw = r#"{
            "version": "2.7.0",
            "buildNumber": 30,
            "zipUrl": "https://dropnet.arijeet.in/assets/windows/DropNet-v2.7.0-Windows-x64.zip",
            "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "sizeBytes": 24000000,
            "commonChangelog": ["Rust core"],
            "windowsChangelog": ["Windows portable ZIP"]
        }"#;
        let m = parse_manifest(raw).expect("valid manifest");
        assert_eq!(m.version, "2.7.0");
        assert_eq!(m.build_number, 30);
        assert_eq!(m.common_changelog, vec!["Rust core"]);
        assert_eq!(m.windows_changelog, vec!["Windows portable ZIP"]);
        assert_eq!(compare_builds(29, m.build_number), VersionStatus::UpdateAvailable);
        assert_eq!(compare_builds(30, m.build_number), VersionStatus::UpToDate);
        assert_eq!(compare_builds(31, m.build_number), VersionStatus::UnreleasedOrModified);
        assert!(is_update_available(29, m.build_number));
        assert!(!is_update_available(30, m.build_number));
        assert!(!is_update_available(31, m.build_number));
    }

    #[test]
    fn rejects_incomplete_manifest() {
        assert!(parse_manifest(r#"{"version":"","buildNumber":30,"zipUrl":"https://x"}"#).is_err());
        assert!(parse_manifest(r#"{"version":"2.7.0","buildNumber":0,"zipUrl":"https://x"}"#).is_err());
        assert!(parse_manifest(r#"{"version":"2.7.0","buildNumber":30,"zipUrl":""}"#).is_err());
    }
}
