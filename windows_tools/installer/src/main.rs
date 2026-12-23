#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use dropnet_win_common::archive::extract_release_zip;
use dropnet_win_common::manifest::{
    compare_builds, download_and_verify, fetch_manifest, format_bytes, DownloadProgress,
    LatestManifest, VersionStatus,
};
use dropnet_win_common::process::{
    close_processes, launch_detached, relaunch_elevated, SingleInstanceGuard,
};
use dropnet_win_common::registry::{
    default_install_dir, detect_installed, requires_elevation, write_install_registration,
    InstalledInfo,
};
use dropnet_win_common::shortcuts::create_app_shortcuts;
use dropnet_win_common::ui::{
    configure_theme, draw_body_panel, draw_footer_bar, draw_hero_header, draw_path_picker,
    draw_progress_bar, draw_toggle_row, load_logo_texture, load_window_icon, primary_button,
    secondary_button, surface_card, BadgeTone,
};
use dropnet_win_common::{manifest_url, APP_EXE, UPDATER_EXE};
use eframe::egui;
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver};

enum InitResult {
    Ready {
        installed: Option<InstalledInfo>,
        manifest: LatestManifest,
    },
    Error(String),
}

enum InstallEvent {
    Status(String),
    Progress(DownloadProgress),
    Done(PathBuf),
    Error(String),
}

enum Screen {
    Checking,
    AlreadyUpToDate {
        installed: InstalledInfo,
        latest: LatestManifest,
    },
    AlreadyUnreleasedOrModified {
        installed: InstalledInfo,
    },
    AlreadyInstalledUpdateAvailable {
        installed: InstalledInfo,
        latest: LatestManifest,
    },
    Configure {
        latest: LatestManifest,
        install_dir: String,
        start_menu: bool,
        desktop: bool,
    },
    Installing {
        latest: LatestManifest,
        status: String,
        progress: Option<DownloadProgress>,
        rx: Receiver<InstallEvent>,
    },
    Completed {
        install_dir: PathBuf,
        version: String,
    },
    Error(String),
}

struct CliOpts {
    install_dir: Option<String>,
    start_menu: bool,
    desktop: bool,
    auto_install: bool,
}

fn parse_cli() -> CliOpts {
    let args: Vec<String> = std::env::args().collect();
    let mut opts = CliOpts {
        install_dir: None,
        start_menu: true,
        desktop: true,
        auto_install: false,
    };
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--install-dir" if i + 1 < args.len() => {
                opts.install_dir = Some(args[i + 1].clone());
                i += 2;
            }
            "--start-menu" if i + 1 < args.len() => {
                opts.start_menu = args[i + 1] != "0";
                i += 2;
            }
            "--desktop" if i + 1 < args.len() => {
                opts.desktop = args[i + 1] != "0";
                i += 2;
            }
            "--auto-install" => {
                opts.auto_install = true;
                i += 1;
            }
            _ => i += 1,
        }
    }
    opts
}

struct SetupApp {
    _guard: SingleInstanceGuard,
    logo: Option<egui::TextureHandle>,
    screen: Screen,
    init_rx: Option<Receiver<InitResult>>,
    cli: CliOpts,
}

impl SetupApp {
    fn new(guard: SingleInstanceGuard, cli: CliOpts) -> Self {
        let (tx, rx) = mpsc::channel();
        let url = manifest_url();
        std::thread::spawn(move || {
            let installed = detect_installed();
            match fetch_manifest(&url) {
                Ok(manifest) => {
                    let _ = tx.send(InitResult::Ready { installed, manifest });
                }
                Err(err) => {
                    let _ = tx.send(InitResult::Error(err));
                }
            }
        });

        Self {
            _guard: guard,
            logo: None,
            screen: Screen::Checking,
            init_rx: Some(rx),
            cli,
        }
    }

    fn start_install(
        &mut self,
        latest: LatestManifest,
        install_dir_str: String,
        start_menu: bool,
        desktop: bool,
        ctx: &egui::Context,
    ) {
        let target_dir = PathBuf::from(install_dir_str.trim());
        if target_dir.as_os_str().is_empty() {
            self.screen = Screen::Error("Please select a valid installation directory.".into());
            return;
        }

        let per_machine = requires_elevation(&target_dir);
        if per_machine {
            let probe = target_dir.join(format!(".dropnet_perm_{}", std::process::id()));
            let can_write = std::fs::create_dir_all(&target_dir).is_ok()
                && std::fs::File::create(&probe)
                    .map(|_| {
                        let _ = std::fs::remove_file(&probe);
                    })
                    .is_ok();
            if !can_write {
                let args = format!(
                    "--install-dir \"{}\" --start-menu {} --desktop {} --auto-install",
                    target_dir.to_string_lossy(),
                    if start_menu { 1 } else { 0 },
                    if desktop { 1 } else { 0 },
                );
                match relaunch_elevated(&args) {
                    Ok(()) => {
                        ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                        return;
                    }
                    Err(e) => {
                        self.screen = Screen::Error(e);
                        return;
                    }
                }
            }
        }

        let (tx, rx) = mpsc::channel();
        let latest_bg = latest.clone();
        let ctx_bg = ctx.clone();

        std::thread::spawn(move || {
            let result = (|| -> Result<PathBuf, String> {
                let _ = tx.send(InstallEvent::Status(format!(
                    "Downloading DropNet v{}...",
                    latest_bg.version
                )));
                ctx_bg.request_repaint();

                let temp_zip = std::env::temp_dir()
                    .join("DropNetSetup")
                    .join(format!("DropNet-v{}.zip", latest_bg.version));

                let tx_prog = tx.clone();
                let ctx_prog = ctx_bg.clone();
                download_and_verify(
                    &latest_bg.zip_url,
                    &temp_zip,
                    &latest_bg.sha256,
                    latest_bg.size_bytes,
                    move |p| {
                        let _ = tx_prog.send(InstallEvent::Progress(p));
                        ctx_prog.request_repaint();
                    },
                )?;

                let _ = tx.send(InstallEvent::Status("Closing running DropNet instances...".into()));
                ctx_bg.request_repaint();
                let _ = close_processes(APP_EXE, 4);

                let _ = tx.send(InstallEvent::Status("Extracting DropNet files...".into()));
                ctx_bg.request_repaint();
                extract_release_zip(&temp_zip, &target_dir)?;
                let _ = std::fs::remove_file(&temp_zip);

                let _ = tx.send(InstallEvent::Status("Creating shortcuts & registering DropNet...".into()));
                ctx_bg.request_repaint();
                create_app_shortcuts(&target_dir, per_machine, start_menu, desktop)?;
                write_install_registration(
                    &target_dir,
                    &latest_bg.version,
                    latest_bg.build_number,
                    per_machine,
                    start_menu,
                    desktop,
                )?;

                Ok(target_dir)
            })();

            match result {
                Ok(dir) => {
                    let _ = tx.send(InstallEvent::Done(dir));
                }
                Err(err) => {
                    let _ = tx.send(InstallEvent::Error(err));
                }
            }
            ctx_bg.request_repaint();
        });

        self.screen = Screen::Installing {
            latest,
            status: "Preparing installation...".into(),
            progress: None,
            rx,
        };
    }
}

impl eframe::App for SetupApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if self.logo.is_none() {
            configure_theme(ctx);
            self.logo = Some(load_logo_texture(ctx));
        }

        if let Some(rx) = &self.init_rx {
            if let Ok(result) = rx.try_recv() {
                self.init_rx = None;
                match result {
                    InitResult::Ready { installed, manifest } => {
                        if let Some(inst) = installed {
                            if !self.cli.auto_install {
                                match compare_builds(inst.build_number, manifest.build_number) {
                                    VersionStatus::UpdateAvailable => {
                                        self.screen = Screen::AlreadyInstalledUpdateAvailable {
                                            installed: inst,
                                            latest: manifest,
                                        };
                                    }
                                    VersionStatus::UpToDate => {
                                        self.screen = Screen::AlreadyUpToDate {
                                            installed: inst,
                                            latest: manifest,
                                        };
                                    }
                                    VersionStatus::UnreleasedOrModified => {
                                        self.screen = Screen::AlreadyUnreleasedOrModified {
                                            installed: inst,
                                        };
                                    }
                                }
                            } else {
                                let dir = self
                                    .cli
                                    .install_dir
                                    .clone()
                                    .unwrap_or_else(|| inst.install_dir.to_string_lossy().into());
                                self.start_install(
                                    manifest,
                                    dir,
                                    self.cli.start_menu,
                                    self.cli.desktop,
                                    ctx,
                                );
                            }
                        } else if self.cli.auto_install {
                            let dir = self
                                .cli
                                .install_dir
                                .clone()
                                .unwrap_or_else(|| default_install_dir().to_string_lossy().into());
                            self.start_install(
                                manifest,
                                dir,
                                self.cli.start_menu,
                                self.cli.desktop,
                                ctx,
                            );
                        } else {
                            let dir = self
                                .cli
                                .install_dir
                                .clone()
                                .unwrap_or_else(|| default_install_dir().to_string_lossy().into());
                            self.screen = Screen::Configure {
                                latest: manifest,
                                install_dir: dir,
                                start_menu: self.cli.start_menu,
                                desktop: self.cli.desktop,
                            };
                        }
                    }
                    InitResult::Error(err) => {
                        self.screen = Screen::Error(err);
                    }
                }
            } else {
                ctx.request_repaint_after(std::time::Duration::from_millis(50));
            }
        }

        let mut next_screen: Option<Screen> = None;
        if let Screen::Installing {
            latest,
            status,
            progress,
            rx,
        } = &mut self.screen
        {
            while let Ok(ev) = rx.try_recv() {
                match ev {
                    InstallEvent::Status(s) => *status = s,
                    InstallEvent::Progress(p) => *progress = Some(p),
                    InstallEvent::Done(dir) => {
                        next_screen = Some(Screen::Completed {
                            install_dir: dir,
                            version: latest.version.clone(),
                        });
                        break;
                    }
                    InstallEvent::Error(e) => {
                        next_screen = Some(Screen::Error(e));
                        break;
                    }
                }
            }
            ctx.request_repaint_after(std::time::Duration::from_millis(50));
        }
        if let Some(s) = next_screen.take() {
            self.screen = s;
        }

        let logo = self.logo.as_ref().unwrap().clone();
        let mut trigger_install: Option<(LatestManifest, String, bool, bool)> = None;
        let mut close_now = false;

        let badge_owned: Option<(String, BadgeTone)> = match &self.screen {
            Screen::Checking => Some(("Connecting".into(), BadgeTone::Neutral)),
            Screen::Configure { latest, .. } => {
                Some((format!("v{}", latest.version), BadgeTone::Accent))
            }
            Screen::Installing { latest, .. } => {
                Some((format!("Installing v{}", latest.version), BadgeTone::Accent))
            }
            Screen::AlreadyUpToDate { latest, .. } => {
                Some((format!("v{} Installed", latest.version), BadgeTone::Accent))
            }
            Screen::AlreadyInstalledUpdateAvailable { latest, .. } => {
                Some((format!("v{} Ready", latest.version), BadgeTone::Warn))
            }
            Screen::AlreadyUnreleasedOrModified { .. } => {
                Some(("Custom Build".into(), BadgeTone::Warn))
            }
            Screen::Completed { version, .. } => {
                Some((format!("v{version} Ready"), BadgeTone::Accent))
            }
            Screen::Error(_) => Some(("Error".into(), BadgeTone::Danger)),
        };

        draw_hero_header(
            ctx,
            &logo,
            "DropNet Installer",
            "Fast, private, encrypted local file sharing",
            badge_owned.as_ref().map(|(s, t)| (s.as_str(), *t)),
            None,
        );

        let show_footer = !matches!(self.screen, Screen::Checking | Screen::Installing { .. });
        if show_footer {
            draw_footer_bar(ctx, |ui, p| match &self.screen {
                Screen::AlreadyUpToDate { .. } | Screen::AlreadyUnreleasedOrModified { .. } => {
                    if primary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::AlreadyInstalledUpdateAvailable { installed, latest } => {
                    if primary_button(ui, p, "Update").clicked() {
                        let updater_path = installed.install_dir.join(UPDATER_EXE);
                        if updater_path.exists() {
                            match launch_detached(&updater_path, &["--auto"]) {
                                Ok(()) => close_now = true,
                                Err(e) => {
                                    next_screen = Some(Screen::Error(e));
                                }
                            }
                        } else {
                            trigger_install = Some((
                                latest.clone(),
                                installed.install_dir.to_string_lossy().into(),
                                installed.start_menu_shortcut,
                                installed.desktop_shortcut,
                            ));
                        }
                    }
                    if secondary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Configure {
                    latest,
                    install_dir,
                    start_menu,
                    desktop,
                } => {
                    if primary_button(ui, p, "Install").clicked() {
                        trigger_install = Some((
                            latest.clone(),
                            install_dir.clone(),
                            *start_menu,
                            *desktop,
                        ));
                    }
                    if secondary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Completed { install_dir, .. } => {
                    if primary_button(ui, p, "Launch DropNet").clicked() {
                        let _ = launch_detached(&install_dir.join(APP_EXE), &[]);
                        close_now = true;
                    }
                    if secondary_button(ui, p, "Close").clicked() {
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

        draw_body_panel(ctx, |ui, p| match &mut self.screen {
            Screen::Checking => {
                ui.add_space(42.0);
                ui.vertical_centered(|ui| {
                    ui.label(
                        egui::RichText::new("Checking installation & latest release...")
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

            Screen::AlreadyUpToDate { installed, latest } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("The Latest Version is Already Installed")
                            .size(15.5)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(4.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "The latest version of DropNet (v{}) is already installed on this computer.",
                            latest.version
                        ))
                        .size(13.0)
                        .color(p.text),
                    );
                    ui.add_space(8.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "Location: {}",
                            installed.install_dir.display()
                        ))
                        .size(12.0)
                        .color(p.muted),
                    );
                });
            }

            Screen::AlreadyUnreleasedOrModified { installed } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Cannot Check for Updates")
                            .size(15.5)
                            .strong()
                            .color(p.warn),
                    );
                    ui.add_space(4.0);
                    ui.label(
                        egui::RichText::new(
                            "This is an internal or modified or an unreleased build. Cannot check for updates.",
                        )
                        .size(13.0)
                        .color(p.text),
                    );
                    ui.add_space(8.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "Installed: v{} ({})",
                            installed.version,
                            installed.install_dir.display()
                        ))
                        .size(12.0)
                        .color(p.muted),
                    );
                });
            }

            Screen::AlreadyInstalledUpdateAvailable { installed, latest } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new(format!(
                            "Update Available (v{} -> v{})",
                            installed.version, latest.version
                        ))
                        .size(15.5)
                        .strong()
                        .color(p.accent),
                    );
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(
                            "DropNet is already installed, but there is an update. Please keep it updated to use the latest features and fixes.",
                        )
                        .size(13.0)
                        .color(p.text),
                    );
                    ui.add_space(8.0);
                    ui.label(
                        egui::RichText::new(
                            "Clicking Update will open DropNet's built-in Updater.",
                        )
                        .size(12.0)
                        .color(p.muted),
                    );
                });
            }

            Screen::Configure {
                latest,
                install_dir,
                start_menu,
                desktop,
            } => {
                ui.label(
                    egui::RichText::new(format!(
                        "Installs DropNet v{} with native Windows integration.",
                        latest.version
                    ))
                    .size(12.5)
                    .color(p.muted),
                );
                ui.add_space(6.0);

                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Installation Location")
                            .size(13.0)
                            .strong()
                            .color(p.text),
                    );
                    ui.add_space(4.0);
                    if draw_path_picker(ui, p, install_dir) {
                        if let Some(folder) = rfd::FileDialog::new()
                            .set_title("Choose DropNet Installation Folder")
                            .pick_folder()
                        {
                            *install_dir = folder.join("DropNet").to_string_lossy().into();
                        }
                    }
                });

                ui.add_space(6.0);

                surface_card(ui, p, |ui| {
                    draw_toggle_row(
                        ui,
                        p,
                        start_menu,
                        "Start Menu Shortcut",
                        "Add DropNet to Windows Search and the Start Menu",
                    );
                    ui.add_space(2.0);
                    draw_toggle_row(
                        ui,
                        p,
                        desktop,
                        "Desktop Shortcut",
                        "Place a quick-launch DropNet icon on your Desktop",
                    );
                });
            }

            Screen::Installing {
                status, progress, ..
            } => {
                ui.add_space(16.0);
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
                            egui::RichText::new("Please wait while DropNet finishes setting up...")
                                .size(12.0)
                                .color(p.muted),
                        );
                    }
                });
            }

            Screen::Completed {
                install_dir,
                version,
            } => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new(format!("DropNet v{version} Installed"))
                            .size(16.0)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new("DropNet has been installed and is ready to use.")
                            .size(13.0)
                            .color(p.text),
                    );
                    ui.add_space(8.0);
                    ui.label(
                        egui::RichText::new(format!("Installed to: {}", install_dir.display()))
                            .size(12.0)
                            .color(p.muted),
                    );
                });
            }

            Screen::Error(err) => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Installation Failed")
                            .size(15.5)
                            .strong()
                            .color(p.danger),
                    );
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new(err.as_str()).size(13.0).color(p.text));
                });
            }
        });

        if let Some(s) = next_screen {
            self.screen = s;
        }
        if let Some((latest, dir, sm, dt)) = trigger_install {
            self.start_install(latest, dir, sm, dt, ctx);
        }
        if close_now {
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        }
    }
}

fn main() -> eframe::Result<()> {
    let Some(guard) = SingleInstanceGuard::acquire("Local\\DropNetSetupSingleInstance") else {
        return Ok(());
    };
    let cli = parse_cli();

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("DropNet Installer")
            .with_inner_size([560.0, 462.0])
            .with_resizable(false)
            .with_maximize_button(false)
            .with_icon(load_window_icon()),
        ..Default::default()
    };

    eframe::run_native(
        "DropNet Installer",
        options,
        Box::new(move |_cc| Ok(Box::new(SetupApp::new(guard, cli)))),
    )
}
