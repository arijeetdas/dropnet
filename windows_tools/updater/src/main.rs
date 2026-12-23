#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use dropnet_win_common::archive::{cleanup_old_updater, extract_release_zip};
use dropnet_win_common::manifest::{
    compare_builds, download_and_verify, fetch_manifest, format_bytes, DownloadProgress,
    LatestManifest, VersionStatus,
};
use dropnet_win_common::process::{
    close_processes, is_process_running, launch_detached, SingleInstanceGuard,
};
use dropnet_win_common::registry::{
    detect_installed, read_version_from_pubspec, requires_elevation, write_install_registration,
};
use dropnet_win_common::ui::{
    configure_theme, draw_body_panel, draw_footer_bar, draw_hero_header, draw_progress_bar,
    load_logo_texture, load_window_icon, primary_button, secondary_button, surface_card, BadgeTone,
    Palette,
};
use dropnet_win_common::{manifest_url, APP_EXE};
use eframe::egui;
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver};

enum CheckResult {
    UpToDate {
        current_version: String,
        latest: LatestManifest,
    },
    UnreleasedOrModified {
        current_version: String,
    },
    Available {
        current_version: String,
        latest: LatestManifest,
    },
    Error(String),
}

enum UpdateEvent {
    Status(String),
    Progress(DownloadProgress),
    Done { version: String },
    Error(String),
}

enum Screen {
    Checking,
    UpToDate {
        current_version: String,
        latest: LatestManifest,
    },
    UnreleasedOrModified {
        current_version: String,
    },
    UpdateAvailable {
        current_version: String,
        latest: LatestManifest,
    },
    Updating {
        status: String,
        progress: Option<DownloadProgress>,
        rx: Receiver<UpdateEvent>,
    },
    Completed {
        version: String,
    },
    Error(String),
}

struct UpdaterApp {
    _guard: SingleInstanceGuard,
    logo: Option<egui::TextureHandle>,
    install_dir: PathBuf,
    was_app_running: bool,
    auto_start: bool,
    screen: Screen,
    check_rx: Option<Receiver<CheckResult>>,
}

impl UpdaterApp {
    fn new(
        guard: SingleInstanceGuard,
        auto_start: bool,
        install_dir_override: Option<PathBuf>,
    ) -> Self {
        let install_dir = install_dir_override
            .filter(|d| d.join(APP_EXE).exists())
            .or_else(|| {
                std::env::current_exe()
                    .ok()
                    .and_then(|p| p.parent().map(|d| d.to_path_buf()))
                    .filter(|d| d.join(APP_EXE).exists())
            })
            .or_else(|| detect_installed().map(|i| i.install_dir))
            .unwrap_or_else(|| PathBuf::from("."));

        cleanup_old_updater(&install_dir);

        // Relaunch button is shown ONLY when DropNet was already running.
        let was_app_running = is_process_running(APP_EXE);

        let (tx, rx) = mpsc::channel();
        let dir_bg = install_dir.clone();
        let url = manifest_url();

        std::thread::spawn(move || {
            let (cur_ver, cur_build) = read_version_from_pubspec(&dir_bg)
                .or_else(|| detect_installed().map(|i| (i.version, i.build_number)))
                .unwrap_or_else(|| ("0.0.0".into(), 0));

            match fetch_manifest(&url) {
                Ok(latest) => match compare_builds(cur_build, latest.build_number) {
                    VersionStatus::UpdateAvailable => {
                        let _ = tx.send(CheckResult::Available {
                            current_version: cur_ver,
                            latest,
                        });
                    }
                    VersionStatus::UpToDate => {
                        let _ = tx.send(CheckResult::UpToDate {
                            current_version: cur_ver,
                            latest,
                        });
                    }
                    VersionStatus::UnreleasedOrModified => {
                        let _ = tx.send(CheckResult::UnreleasedOrModified {
                            current_version: cur_ver,
                        });
                    }
                },
                Err(err) => {
                    let _ = tx.send(CheckResult::Error(err));
                }
            }
        });

        Self {
            _guard: guard,
            logo: None,
            install_dir,
            was_app_running,
            auto_start,
            screen: Screen::Checking,
            check_rx: Some(rx),
        }
    }

    fn start_update(&mut self, latest: LatestManifest, ctx: &egui::Context) {
        if is_process_running(APP_EXE) {
            self.was_app_running = true;
        }

        let (tx, rx) = mpsc::channel();
        let install_dir = self.install_dir.clone();
        let ctx_bg = ctx.clone();

        std::thread::spawn(move || {
            let result = (|| -> Result<String, String> {
                let _ = tx.send(UpdateEvent::Status(format!(
                    "Downloading DropNet v{}...",
                    latest.version
                )));
                ctx_bg.request_repaint();

                let temp_zip = std::env::temp_dir()
                    .join("DropNetUpdate")
                    .join(format!("DropNet-v{}.zip", latest.version));

                let tx_p = tx.clone();
                let ctx_p = ctx_bg.clone();
                download_and_verify(
                    &latest.zip_url,
                    &temp_zip,
                    &latest.sha256,
                    latest.size_bytes,
                    move |p| {
                        let _ = tx_p.send(UpdateEvent::Progress(p));
                        ctx_p.request_repaint();
                    },
                )?;

                let _ = tx.send(UpdateEvent::Status("Closing DropNet...".into()));
                ctx_bg.request_repaint();
                close_processes(APP_EXE, 4)?;

                let _ = tx.send(UpdateEvent::Status("Applying update...".into()));
                ctx_bg.request_repaint();
                extract_release_zip(&temp_zip, &install_dir)?;
                let _ = std::fs::remove_file(&temp_zip);

                if let Some(inst) = detect_installed() {
                    let _ = write_install_registration(
                        &install_dir,
                        &latest.version,
                        latest.build_number,
                        inst.per_machine || requires_elevation(&install_dir),
                        inst.start_menu_shortcut,
                        inst.desktop_shortcut,
                    );
                }

                Ok(latest.version)
            })();

            match result {
                Ok(version) => {
                    let _ = tx.send(UpdateEvent::Done { version });
                }
                Err(err) => {
                    let _ = tx.send(UpdateEvent::Error(err));
                }
            }
            ctx_bg.request_repaint();
        });

        self.screen = Screen::Updating {
            status: "Preparing update...".into(),
            progress: None,
            rx,
        };
    }
}

impl eframe::App for UpdaterApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if self.logo.is_none() {
            configure_theme(ctx);
            self.logo = Some(load_logo_texture(ctx));
        }

        let mut auto_trigger: Option<LatestManifest> = None;
        if let Some(rx) = &self.check_rx {
            if let Ok(res) = rx.try_recv() {
                self.check_rx = None;
                match res {
                    CheckResult::UpToDate {
                        current_version,
                        latest,
                    } => {
                        self.screen = Screen::UpToDate {
                            current_version,
                            latest,
                        };
                    }
                    CheckResult::UnreleasedOrModified { current_version } => {
                        self.screen = Screen::UnreleasedOrModified { current_version };
                    }
                    CheckResult::Available {
                        current_version,
                        latest,
                    } => {
                        if self.auto_start {
                            auto_trigger = Some(latest);
                        } else {
                            self.screen = Screen::UpdateAvailable {
                                current_version,
                                latest,
                            };
                        }
                    }
                    CheckResult::Error(err) => {
                        self.screen = Screen::Error(err);
                    }
                }
            } else {
                ctx.request_repaint_after(std::time::Duration::from_millis(50));
            }
        }
        if let Some(latest) = auto_trigger {
            self.start_update(latest, ctx);
        }

        let mut next_screen: Option<Screen> = None;
        if let Screen::Updating {
            status,
            progress,
            rx,
        } = &mut self.screen
        {
            while let Ok(ev) = rx.try_recv() {
                match ev {
                    UpdateEvent::Status(s) => *status = s,
                    UpdateEvent::Progress(p) => *progress = Some(p),
                    UpdateEvent::Done { version } => {
                        next_screen = Some(Screen::Completed { version });
                        break;
                    }
                    UpdateEvent::Error(e) => {
                        next_screen = Some(Screen::Error(e));
                        break;
                    }
                }
            }
            ctx.request_repaint_after(std::time::Duration::from_millis(50));
        }
        if let Some(s) = next_screen {
            self.screen = s;
        }

        let logo = self.logo.as_ref().unwrap().clone();
        let was_running = self.was_app_running;
        let install_dir = self.install_dir.clone();
        let mut trigger_update: Option<LatestManifest> = None;
        let mut close_now = false;

        let badge_owned: Option<(String, BadgeTone)> = match &self.screen {
            Screen::Checking => Some(("Checking".into(), BadgeTone::Neutral)),
            Screen::UpToDate { current_version, .. } => {
                Some((format!("v{current_version} • Latest"), BadgeTone::Accent))
            }
            Screen::UnreleasedOrModified { .. } => {
                Some(("Custom Build".into(), BadgeTone::Warn))
            }
            Screen::UpdateAvailable { latest, .. } => {
                Some((format!("v{} Available", latest.version), BadgeTone::Accent))
            }
            Screen::Updating { .. } => Some(("Updating".into(), BadgeTone::Accent)),
            Screen::Completed { version } => {
                Some((format!("v{version} Installed"), BadgeTone::Accent))
            }
            Screen::Error(_) => Some(("Error".into(), BadgeTone::Danger)),
        };

        draw_hero_header(
            ctx,
            &logo,
            "Updater",
            "DropNet Windows Update Service",
            badge_owned.as_ref().map(|(s, t)| (s.as_str(), *t)),
            None,
        );

        let show_footer = !matches!(self.screen, Screen::Checking | Screen::Updating { .. });
        if show_footer {
            draw_footer_bar(ctx, |ui, p| match &self.screen {
                Screen::UpToDate { .. } | Screen::UnreleasedOrModified { .. } => {
                    if primary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::UpdateAvailable { latest, .. } => {
                    if primary_button(ui, p, "Update Now").clicked() {
                        trigger_update = Some(latest.clone());
                    }
                    if secondary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Completed { .. } => {
                    if was_running {
                        if primary_button(ui, p, "Relaunch DropNet").clicked() {
                            let _ = launch_detached(&install_dir.join(APP_EXE), &[]);
                            close_now = true;
                        }
                        if secondary_button(ui, p, "Close").clicked() {
                            close_now = true;
                        }
                    } else if primary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Error(_) => {
                    if secondary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                _ => {}
            });
        }

        draw_body_panel(ctx, |ui, p| match &self.screen {
            Screen::Checking => {
                ui.add_space(48.0);
                ui.vertical_centered(|ui| {
                    ui.label(
                        egui::RichText::new("Checking for updates...")
                            .size(14.5)
                            .strong()
                            .color(p.text),
                    );
                    ui.add_space(12.0);
                    ui.allocate_ui(egui::vec2(280.0, 12.0), |ui| {
                        draw_progress_bar(ui, p, None);
                    });
                });
            }

            Screen::UpToDate {
                current_version,
                latest,
            } => {
                ui.label(
                    egui::RichText::new(format!(
                        "You're running the latest DropNet release (v{current_version})."
                    ))
                    .size(13.5)
                    .color(p.muted),
                );
                ui.add_space(4.0);
                draw_changelog_panel(ui, p, latest);
            }

            Screen::UnreleasedOrModified { current_version } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Cannot Check for Updates")
                            .size(15.5)
                            .strong()
                            .color(p.warn),
                    );
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(
                            "This is an internal or modified or an unreleased build. Cannot check for updates.",
                        )
                        .size(13.0)
                        .color(p.text),
                    );
                    ui.add_space(8.0);
                    ui.label(
                        egui::RichText::new(format!("Installed version: v{current_version}"))
                            .size(12.0)
                            .color(p.muted),
                    );
                });
            }

            Screen::UpdateAvailable {
                current_version,
                latest,
            } => {
                ui.label(
                    egui::RichText::new(format!(
                        "An update from v{current_version} to v{} is ready to download.",
                        latest.version
                    ))
                    .size(13.0)
                    .color(p.muted),
                );
                ui.add_space(4.0);
                draw_changelog_panel(ui, p, latest);
            }

            Screen::Updating { status, progress, .. } => {
                ui.add_space(20.0);
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new(status.as_str())
                            .size(14.5)
                            .strong()
                            .color(p.text),
                    );
                    ui.add_space(10.0);
                    draw_progress_bar(ui, p, progress.map(|pr| pr.fraction()));
                    ui.add_space(8.0);
                    if let Some(pr) = progress {
                        ui.horizontal(|ui| {
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} / {}",
                                    format_bytes(pr.downloaded_bytes),
                                    format_bytes(pr.total_bytes),
                                ))
                                .size(12.0)
                                .color(p.muted),
                            );
                            ui.with_layout(
                                egui::Layout::right_to_left(egui::Align::Center),
                                |ui| {
                                    ui.label(
                                        egui::RichText::new(format!(
                                            "{:.0}%  •  {}/s",
                                            pr.fraction() * 100.0,
                                            format_bytes(pr.bytes_per_sec as u64),
                                        ))
                                        .size(12.0)
                                        .strong()
                                        .color(p.accent),
                                    );
                                },
                            );
                        });
                    } else {
                        ui.label(
                            egui::RichText::new("Verifying and applying update files...")
                                .size(12.0)
                                .color(p.muted),
                        );
                    }
                });
            }

            Screen::Completed { version } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new(format!("DropNet Updated to v{version}"))
                            .size(16.0)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(if was_running {
                            "The update is complete. Click Relaunch DropNet to continue right where you left off."
                        } else {
                            "The update has been installed cleanly. You can close this window now."
                        })
                        .size(13.0)
                        .color(p.text),
                    );
                });
            }

            Screen::Error(err) => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Update Failed")
                            .size(15.5)
                            .strong()
                            .color(p.danger),
                    );
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new(err.as_str()).size(13.0).color(p.text));
                });
            }
        });

        if let Some(latest) = trigger_update {
            self.start_update(latest, ctx);
        }
        if close_now {
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        }
    }
}

/// Strips non-BMP emoji characters that egui's bundled font cannot render cleanly.
fn clean_changelog_line(raw: &str) -> String {
    raw.chars()
        .filter(|&c| (c as u32) <= 0xFFFF && c != '\u{FE0F}' && c != '\u{200D}')
        .collect::<String>()
        .trim()
        .to_string()
}

fn draw_changelog_panel(ui: &mut egui::Ui, p: &Palette, latest: &LatestManifest) {
    let has_win = !latest.windows_changelog.is_empty();
    let has_common = !latest.common_changelog.is_empty();
    if !has_win && !has_common {
        return;
    }

    let max_h = (ui.available_height() - 52.0).max(150.0);
    surface_card(ui, p, |ui| {
        ui.label(
            egui::RichText::new(format!("What's New in v{}", latest.version))
                .size(14.0)
                .strong()
                .color(p.text),
        );
        ui.add_space(4.0);

        egui::ScrollArea::vertical()
            .max_height(max_h)
            .auto_shrink([false, false])
            .show(ui, |ui| {
                if has_win {
                    ui.label(
                        egui::RichText::new("WINDOWS-SPECIFIC CHANGES")
                            .size(11.0)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(2.0);
                    for item in &latest.windows_changelog {
                        let text = clean_changelog_line(item);
                        if !text.is_empty() {
                            ui.label(
                                egui::RichText::new(format!("•  {text}"))
                                    .size(12.5)
                                    .color(p.text),
                            );
                        }
                    }
                    if has_common {
                        ui.add_space(10.0);
                    }
                }

                if has_common {
                    ui.label(
                        egui::RichText::new("COMMON IMPROVEMENTS (ALL PLATFORMS)")
                            .size(11.0)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(2.0);
                    for item in &latest.common_changelog {
                        let text = clean_changelog_line(item);
                        if !text.is_empty() {
                            ui.label(
                                egui::RichText::new(format!("•  {text}"))
                                    .size(12.5)
                                    .color(p.muted),
                            );
                        }
                    }
                }
            });
    });
}

fn main() -> eframe::Result<()> {
    let Some(guard) = SingleInstanceGuard::acquire("Local\\DropNetUpdaterSingleInstance") else {
        return Ok(());
    };
    let args: Vec<String> = std::env::args().collect();
    let mut auto_start = false;
    let mut install_dir_override: Option<PathBuf> = None;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--auto" => {
                auto_start = true;
                i += 1;
            }
            "--install-dir" if i + 1 < args.len() => {
                install_dir_override = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            _ => i += 1,
        }
    }

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Updater")
            .with_inner_size([560.0, 500.0])
            .with_resizable(false)
            .with_maximize_button(false)
            .with_icon(load_window_icon()),
        ..Default::default()
    };

    eframe::run_native(
        "Updater",
        options,
        Box::new(move |_cc| Ok(Box::new(UpdaterApp::new(guard, auto_start, install_dir_override)))),
    )
}
