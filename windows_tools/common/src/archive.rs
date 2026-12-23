use crate::UPDATER_EXE;
use std::fs::{self, File};
use std::io;
use std::path::{Component, Path, PathBuf};
use zip::ZipArchive;

/// Extracts a DropNet Windows release ZIP into `dest_dir`.
///
/// Automatically strips a leading `DropNet/` wrapper folder if all entries live inside it
/// (matching our `DropNet-vX.Y.Z-Windows-x64.zip` layout), protects against Zip Slip,
/// and safely handles updating a running `Updater.exe` by renaming it to `Updater.exe.old`.
pub fn extract_release_zip(zip_path: &Path, dest_dir: &Path) -> Result<(), String> {
    let file = File::open(zip_path)
        .map_err(|e| format!("Failed opening archive {}: {e}", zip_path.display()))?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| format!("Invalid ZIP archive: {e}"))?;

    // Check whether all files sit inside a single top-level `DropNet/` directory.
    let strip_prefix = detect_single_root_folder(&mut archive);

    fs::create_dir_all(dest_dir)
        .map_err(|e| format!("Failed creating install directory {}: {e}", dest_dir.display()))?;

    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("Failed reading ZIP entry #{i}: {e}"))?;

        let raw_name = entry.name().replace('\\', "/");
        let rel_str = match &strip_prefix {
            Some(prefix) => raw_name.strip_prefix(prefix).unwrap_or(&raw_name),
            None => raw_name.as_str(),
        };
        if rel_str.is_empty() {
            continue;
        }

        let rel_path = sanitize_relative_path(rel_str)?;
        let out_path = dest_dir.join(&rel_path);

        if entry.is_dir() || raw_name.ends_with('/') {
            fs::create_dir_all(&out_path)
                .map_err(|e| format!("Failed creating directory {}: {e}", out_path.display()))?;
            continue;
        }

        if let Some(parent) = out_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed creating parent dir {}: {e}", parent.display()))?;
        }

        // Windows cannot overwrite a running executable, but it CAN rename it.
        if out_path.exists()
            && out_path
                .file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.eq_ignore_ascii_case(UPDATER_EXE))
                .unwrap_or(false)
        {
            let old_path = dest_dir.join(format!("{UPDATER_EXE}.old"));
            let _ = fs::remove_file(&old_path);
            let _ = fs::rename(&out_path, &old_path);
        }

        let mut out_file = File::create(&out_path)
            .map_err(|e| format!("Failed writing {}: {e}", out_path.display()))?;
        io::copy(&mut entry, &mut out_file)
            .map_err(|e| format!("Failed extracting {}: {e}", out_path.display()))?;
    }

    Ok(())
}

/// Deletes any leftover `Updater.exe.old` from a previous self-update.
pub fn cleanup_old_updater(install_dir: &Path) {
    let old = install_dir.join(format!("{UPDATER_EXE}.old"));
    if old.exists() {
        let _ = fs::remove_file(old);
    }
}

fn detect_single_root_folder(archive: &mut ZipArchive<File>) -> Option<String> {
    let mut root: Option<String> = None;
    for i in 0..archive.len() {
        let entry = archive.by_index(i).ok()?;
        let name = entry.name().replace('\\', "/");
        let trimmed = name.trim_start_matches('/');
        if trimmed.is_empty() {
            continue;
        }
        let first_seg = trimmed.split('/').next()?;
        if !trimmed.contains('/') {
            // Top-level file directly in archive root -> do not strip.
            return None;
        }
        let prefix = format!("{first_seg}/");
        match &root {
            None => root = Some(prefix),
            Some(existing) if existing == &prefix => {}
            Some(_) => return None,
        }
    }
    root
}

fn sanitize_relative_path(raw: &str) -> Result<PathBuf, String> {
    let mut clean = PathBuf::new();
    for comp in Path::new(raw).components() {
        match comp {
            Component::Normal(part) => clean.push(part),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!("Unsafe archive entry path rejected: {raw}"));
            }
        }
    }
    Ok(clean)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_zip_slip() {
        assert!(sanitize_relative_path("../evil.exe").is_err());
        assert!(sanitize_relative_path("a/../../evil.exe").is_err());
        assert_eq!(
            sanitize_relative_path("data/flutter_assets/pubspec.yaml").unwrap(),
            PathBuf::from("data/flutter_assets/pubspec.yaml")
        );
    }
}
