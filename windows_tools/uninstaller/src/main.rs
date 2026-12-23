#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use dropnet_win_common::process::{
    close_processes, launch_detached, schedule_delete_on_reboot, SingleInstanceGuard,
};
use dropnet_win_common::registry::{
    app_data_dirs, app_data_parent_dirs, detect_installed, remove_install_registration,
};
use dropnet_win_common::shortcuts::remove_all_shortcuts;
use dropnet_win_common::ui::{
    configure_theme, danger_button, draw_body_panel, draw_footer_bar, draw_hero_header,
    draw_progress_bar, load_logo_texture, load_window_icon, primary_button, secondary_button,
    surface_card, BadgeTone, Palette,
};
use dropnet_win_common::{APP_EXE, UPDATER_EXE};
use eframe::egui;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver};

enum UninstallEvent {
    Status(String),
    Done,
    Error(String),
}

enum Screen {
    Confirm,
    Removing {
        status: String,
        rx: Receiver<UninstallEvent>,
    },
    Completed,
    Error(String),
}

fn perform_clean_uninstall<F>(install_dir: &Path, mut on_status: F) -> Result<(), String>
where
    F: FnMut(&str),
{
    on_status("Closing running DropNet processes...");
    let _ = close_processes(APP_EXE, 4);
    let _ = close_processes(UPDATER_EXE, 3);

    on_status("Removing app preferences, device identity & transfer history...");
    for data_dir in app_data_dirs() {
        if data_dir.exists() {
            let _ = fs::remove_dir_all(&data_dir);
        }
    }
    for parent_dir in app_data_parent_dirs() {
        if parent_dir.exists() {
            let _ = fs::remove_dir(&parent_dir);
        }
    }

    let temp = std::env::temp_dir();
    for temp_sub in ["DropNetUpdate", "DropNetSetup"] {
        let p = temp.join(temp_sub);
        if p.exists() {
            let _ = fs::remove_dir_all(p);
        }
    }

    on_status("Removing Start Menu & Desktop shortcuts...");
    remove_all_shortcuts();

    on_status("Cleaning Windows Registry entries...");
    remove_install_registration();

    on_status("Deleting DropNet installation files...");
    if install_dir.exists() {
        if fs::remove_dir_all(install_dir).is_err() {
            std::thread::sleep(std::time::Duration::from_millis(400));
            if fs::remove_dir_all(install_dir).is_err() {
                schedule_delete_on_reboot(install_dir);
            }
        }
    }

    Ok(())
}

struct UninstallerApp {
    _guard: SingleInstanceGuard,
    logo: Option<egui::TextureHandle>,
    install_dir: PathBuf,
    screen: Screen,
}

impl UninstallerApp {
    fn new(guard: SingleInstanceGuard, install_dir: PathBuf) -> Self {
        Self {
            _guard: guard,
            logo: None,
            install_dir,
            screen: Screen::Confirm,
        }
    }

    fn begin_uninstall(&mut self, ctx: &egui::Context) {
        let (tx, rx) = mpsc::channel();
        let dir = self.install_dir.clone();
        let ctx_bg = ctx.clone();

        std::thread::spawn(move || {
            let res = perform_clean_uninstall(&dir, |s| {
                let _ = tx.send(UninstallEvent::Status(s.to_string()));
                ctx_bg.request_repaint();
            });
            match res {
                Ok(()) => {
                    let _ = tx.send(UninstallEvent::Done);
                }
                Err(e) => {
                    let _ = tx.send(UninstallEvent::Error(e));
                }
            }
            ctx_bg.request_repaint();
        });

        self.screen = Screen::Removing {
            status: "Starting uninstallation...".into(),
            rx,
        };
    }
}

impl eframe::App for UninstallerApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        if self.logo.is_none() {
            configure_theme(ctx);
            self.logo = Some(load_logo_texture(ctx));
        }

        let mut next_screen: Option<Screen> = None;
        if let Screen::Removing { status, rx } = &mut self.screen {
            while let Ok(ev) = rx.try_recv() {
                match ev {
                    UninstallEvent::Status(s) => *status = s,
                    UninstallEvent::Done => {
                        next_screen = Some(Screen::Completed);
                        break;
                    }
                    UninstallEvent::Error(e) => {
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
        let palette = Palette::from_ctx(ctx);
        let mut do_uninstall = false;
        let mut close_now = false;

        let (badge, hero_glow) = match &self.screen {
            Screen::Confirm => (Some(("Clean Removal", BadgeTone::Danger)), Some(palette.danger)),
            Screen::Removing { .. } => (Some(("Removing", BadgeTone::Warn)), Some(palette.warn)),
            Screen::Completed => (Some(("Completed", BadgeTone::Accent)), None),
            Screen::Error(_) => (Some(("Error", BadgeTone::Danger)), Some(palette.danger)),
        };

        draw_hero_header(
            ctx,
            &logo,
            "Uninstaller",
            "Cleanly remove DropNet from this computer",
            badge,
            hero_glow,
        );

        let show_footer = !matches!(self.screen, Screen::Removing { .. });
        if show_footer {
            draw_footer_bar(ctx, |ui, p| match &self.screen {
                Screen::Confirm => {
                    if danger_button(ui, p, "Uninstall DropNet").clicked() {
                        do_uninstall = true;
                    }
                    if secondary_button(ui, p, "Cancel").clicked() {
                        close_now = true;
                    }
                }
                Screen::Completed => {
                    if primary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Error(_) => {
                    if secondary_button(ui, p, "Close").clicked() {
                        close_now = true;
                    }
                }
                Screen::Removing { .. } => {}
            });
        }

        draw_body_panel(ctx, |ui, p| match &self.screen {
            Screen::Confirm => {
                ui.label(
                    egui::RichText::new("Are you sure you want to uninstall DropNet?")
                        .size(15.0)
                        .strong()
                        .color(p.text),
                );
                ui.add_space(4.0);

                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("THE FOLLOWING WILL BE REMOVED")
                            .size(11.0)
                            .strong()
                            .color(p.danger),
                    );
                    ui.add_space(4.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "•  Application files ({})",
                            self.install_dir.display()
                        ))
                        .size(12.5)
                        .color(p.text),
                    );
                    ui.label(
                        egui::RichText::new(
                            "•  Welcome state, device name, preferences, paired devices & transfer history",
                        )
                        .size(12.5)
                        .color(p.text),
                    );
                    ui.label(
                        egui::RichText::new(
                            "•  Start Menu & Desktop shortcuts and Windows Registry entries",
                        )
                        .size(12.5)
                        .color(p.text),
                    );
                });

                ui.add_space(6.0);
                ui.label(
                    egui::RichText::new(
                        "Safe to proceed: your received files in Downloads will NOT be deleted.",
                    )
                    .size(12.0)
                    .color(p.accent),
                );
            }

            Screen::Removing { status, .. } => {
                ui.add_space(28.0);
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new(status.as_str())
                            .size(14.5)
                            .strong()
                            .color(p.text),
                    );
                    ui.add_space(10.0);
                    draw_progress_bar(ui, p, None);
                });
            }

            Screen::Completed => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("DropNet Uninstalled")
                            .size(16.0)
                            .strong()
                            .color(p.accent),
                    );
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(
                            "DropNet and all of its preferences, history, shortcuts, and registry entries have been cleanly removed.",
                        )
                        .size(13.0)
                        .color(p.text),
                    );
                });
            }

            Screen::Error(err) => {
                surface_card(ui, p, |ui| {
                    ui.label(
                        egui::RichText::new("Uninstallation Error")
                            .size(15.5)
                            .strong()
                            .color(p.danger),
                    );
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new(err.as_str()).size(13.0).color(p.text));
                });
            }
        });

        if do_uninstall {
            self.begin_uninstall(ctx);
        }
        if close_now {
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        }
    }
}

fn main() -> eframe::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    let mut target_dir: Option<PathBuf> = None;
    let mut quiet = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--target-dir" if i + 1 < args.len() => {
                target_dir = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--quiet" => {
                quiet = true;
                i += 1;
            }
            _ => i += 1,
        }
    }

    let current_exe = std::env::current_exe().unwrap_or_default();
    if target_dir.is_none() {
        let resolved_dir = current_exe
            .parent()
            .map(|p| p.to_path_buf())
            .or_else(|| detect_installed().map(|i| i.install_dir))
            .unwrap_or_else(|| PathBuf::from("."));

        let temp_copy = std::env::temp_dir()
            .join(format!("DropNet-Uninstaller-{}.exe", std::process::id()));
        if fs::copy(&current_exe, &temp_copy).is_ok() {
            let dir_str = resolved_dir.to_string_lossy().to_string();
            let mut relaunch_args: Vec<&str> = vec!["--target-dir", &dir_str];
            if quiet {
                relaunch_args.push("--quiet");
            }
            if launch_detached(&temp_copy, &relaunch_args).is_ok() {
                return Ok(());
            }
        }
        target_dir = Some(resolved_dir);
    }

    let install_dir = target_dir.unwrap();

    if current_exe.starts_with(std::env::temp_dir()) {
        schedule_delete_on_reboot(&current_exe);
    }

    if quiet {
        let _ = perform_clean_uninstall(&install_dir, |_| {});
        return Ok(());
    }

    let Some(guard) = SingleInstanceGuard::acquire("Local\\DropNetUninstallerSingleInstance") else {
        return Ok(());
    };

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Uninstaller")
            .with_inner_size([560.0, 395.0])
            .with_resizable(false)
            .with_maximize_button(false)
            .with_icon(load_window_icon()),
        ..Default::default()
    };

    eframe::run_native(
        "Uninstaller",
        options,
        Box::new(move |_cc| Ok(Box::new(UninstallerApp::new(guard, install_dir)))),
    )
}
