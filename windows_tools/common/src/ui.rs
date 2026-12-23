use eframe::egui;

/// Embedded DropNet PNG icon bytes (used for both window taskbar icon and UI header).
const APP_ICON_PNG: &[u8] = include_bytes!("../../../assets/icon/app_icon.png");

#[derive(Clone, Copy)]
pub struct Palette {
    pub bg: egui::Color32,
    pub card: egui::Color32,
    pub card_alt: egui::Color32,
    pub input_bg: egui::Color32,
    pub border: egui::Color32,
    pub text: egui::Color32,
    pub muted: egui::Color32,
    pub accent: egui::Color32,
    pub accent_hover: egui::Color32,
    pub accent_soft: egui::Color32,
    pub accent_text: egui::Color32,
    pub danger: egui::Color32,
    pub danger_hover: egui::Color32,
    pub danger_soft: egui::Color32,
    pub warn: egui::Color32,
    pub warn_soft: egui::Color32,
    pub secondary_bg: egui::Color32,
    pub secondary_hover: egui::Color32,
}

impl Palette {
    pub fn from_ctx(ctx: &egui::Context) -> Self {
        if ctx.style().visuals.dark_mode {
            Self {
                bg: egui::Color32::from_rgb(13, 17, 23),
                card: egui::Color32::from_rgb(21, 27, 36),
                card_alt: egui::Color32::from_rgb(17, 22, 30),
                input_bg: egui::Color32::from_rgb(11, 14, 20),
                border: egui::Color32::from_rgb(36, 45, 61),
                text: egui::Color32::from_rgb(241, 245, 249),
                muted: egui::Color32::from_rgb(148, 163, 184),
                accent: egui::Color32::from_rgb(16, 185, 129),       // DropNet Emerald
                accent_hover: egui::Color32::from_rgb(52, 211, 153),
                accent_soft: egui::Color32::from_rgba_unmultiplied(16, 185, 129, 28),
                accent_text: egui::Color32::from_rgb(6, 20, 14),
                danger: egui::Color32::from_rgb(239, 68, 68),
                danger_hover: egui::Color32::from_rgb(248, 113, 113),
                danger_soft: egui::Color32::from_rgba_unmultiplied(239, 68, 68, 28),
                warn: egui::Color32::from_rgb(245, 158, 11),
                warn_soft: egui::Color32::from_rgba_unmultiplied(245, 158, 11, 28),
                secondary_bg: egui::Color32::from_rgb(30, 38, 52),
                secondary_hover: egui::Color32::from_rgb(42, 52, 70),
            }
        } else {
            Self {
                bg: egui::Color32::from_rgb(244, 247, 251),
                card: egui::Color32::from_rgb(255, 255, 255),
                card_alt: egui::Color32::from_rgb(248, 250, 252),
                input_bg: egui::Color32::from_rgb(241, 245, 249),
                border: egui::Color32::from_rgb(226, 232, 240),
                text: egui::Color32::from_rgb(15, 23, 42),
                muted: egui::Color32::from_rgb(100, 116, 139),
                accent: egui::Color32::from_rgb(5, 150, 105),
                accent_hover: egui::Color32::from_rgb(16, 185, 129),
                accent_soft: egui::Color32::from_rgba_unmultiplied(16, 185, 129, 26),
                accent_text: egui::Color32::WHITE,
                danger: egui::Color32::from_rgb(220, 38, 38),
                danger_hover: egui::Color32::from_rgb(239, 68, 68),
                danger_soft: egui::Color32::from_rgba_unmultiplied(220, 38, 38, 24),
                warn: egui::Color32::from_rgb(217, 119, 6),
                warn_soft: egui::Color32::from_rgba_unmultiplied(217, 119, 6, 24),
                secondary_bg: egui::Color32::from_rgb(226, 232, 240),
                secondary_hover: egui::Color32::from_rgb(203, 213, 225),
            }
        }
    }
}

#[derive(Clone, Copy)]
pub enum BadgeTone {
    Accent,
    Neutral,
    Warn,
    Danger,
}

/// Decodes the embedded DropNet icon into `egui::IconData` for the window/taskbar icon.
pub fn load_window_icon() -> egui::IconData {
    let img = image::load_from_memory(APP_ICON_PNG)
        .expect("embedded app_icon.png must be valid")
        .resize_exact(64, 64, image::imageops::FilterType::Lanczos3)
        .into_rgba8();
    let (width, height) = img.dimensions();
    egui::IconData {
        rgba: img.into_raw(),
        width,
        height,
    }
}

/// Loads the DropNet logo as an `egui::TextureHandle` for crisp display inside the window.
pub fn load_logo_texture(ctx: &egui::Context) -> egui::TextureHandle {
    let img = image::load_from_memory(APP_ICON_PNG)
        .expect("embedded app_icon.png must be valid")
        .resize_exact(128, 128, image::imageops::FilterType::Lanczos3)
        .into_rgba8();
    let size = [img.width() as usize, img.height() as usize];
    let color_image = egui::ColorImage::from_rgba_unmultiplied(size, img.as_raw());
    ctx.load_texture("dropnet_logo", color_image, egui::TextureOptions::LINEAR)
}

/// Applies the custom DropNet palette, crisp typography spacing, and rounded corners.
pub fn configure_theme(ctx: &egui::Context) {
    let p = Palette::from_ctx(ctx);
    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = egui::vec2(10.0, 10.0);
    style.spacing.button_padding = egui::vec2(16.0, 8.0);
    style.spacing.window_margin = egui::Margin::same(0);

    style.visuals.panel_fill = p.bg;
    style.visuals.window_fill = p.bg;
    style.visuals.extreme_bg_color = p.input_bg;
    style.visuals.override_text_color = Some(p.text);
    style.visuals.selection.bg_fill = p.accent;
    style.visuals.selection.stroke = egui::Stroke::new(1.0_f32, p.accent_text);

    style.visuals.widgets.noninteractive.bg_stroke = egui::Stroke::new(1.0_f32, p.border);
    style.visuals.widgets.noninteractive.fg_stroke = egui::Stroke::new(1.0_f32, p.text);
    style.visuals.widgets.inactive.corner_radius = egui::CornerRadius::same(10);
    style.visuals.widgets.hovered.corner_radius = egui::CornerRadius::same(10);
    style.visuals.widgets.active.corner_radius = egui::CornerRadius::same(10);

    ctx.set_style(style);
}

/// Renders the custom DropNet hero header with subtle ambient glow, animated radar rings
/// around the logo, title/subtitle, and an optional right-aligned status pill badge.
pub fn draw_hero_header(
    ctx: &egui::Context,
    logo: &egui::TextureHandle,
    title: &str,
    subtitle: &str,
    badge: Option<(&str, BadgeTone)>,
    accent_override: Option<egui::Color32>,
) {
    let p = Palette::from_ctx(ctx);
    let glow_color = accent_override.unwrap_or(p.accent);

    egui::TopBottomPanel::top("dropnet_hero")
        .show_separator_line(false)
        .frame(egui::Frame::NONE.fill(p.card_alt).inner_margin(egui::Margin {
            left: 22,
            right: 22,
            top: 18,
            bottom: 16,
        }))
        .show(ctx, |ui| {
            let rect = ui.max_rect();

            // Bottom hairline divider.
            ui.painter().line_segment(
                [
                    egui::pos2(rect.left() - 22.0, rect.bottom() + 16.0),
                    egui::pos2(rect.right() + 22.0, rect.bottom() + 16.0),
                ],
                egui::Stroke::new(1.0_f32, p.border),
            );

            ui.horizontal(|ui| {
                // Allocate logo slot first so ambient glow, sonar pulse, and logo share
                // the exact same center point.
                let (logo_rect, _) =
                    ui.allocate_exact_size(egui::vec2(54.0, 54.0), egui::Sense::hover());
                let center = logo_rect.center();
                let painter = ui.painter();

                // Ambient radial glow strictly centered on the DropNet logo.
                for (r, alpha) in [(92.0, 12u8), (62.0, 20u8), (36.0, 28u8)] {
                    painter.circle_filled(
                        center,
                        r,
                        egui::Color32::from_rgba_unmultiplied(
                            glow_color.r(),
                            glow_color.g(),
                            glow_color.b(),
                            alpha,
                        ),
                    );
                }

                // Animated DropNet sonar ring centered on the exact same point.
                let t = ctx.input(|i| i.time) as f32;
                let pulse = (t * 0.55) % 1.0;
                let ring_radius = 23.0 + pulse * 15.0;
                let ring_alpha = ((1.0 - pulse) * 95.0) as u8;
                painter.circle_stroke(
                    center,
                    ring_radius,
                    egui::Stroke::new(
                        1.5_f32,
                        egui::Color32::from_rgba_unmultiplied(
                            glow_color.r(),
                            glow_color.g(),
                            glow_color.b(),
                            ring_alpha,
                        ),
                    ),
                );
                let img_rect =
                    egui::Rect::from_center_size(center, egui::vec2(46.0, 46.0));
                egui::Image::new(egui::load::SizedTexture::new(
                    logo.id(),
                    egui::vec2(46.0, 46.0),
                ))
                .paint_at(ui, img_rect);

                ui.add_space(6.0);

                ui.vertical(|ui| {
                    ui.add_space(4.0);
                    ui.label(
                        egui::RichText::new(title)
                            .size(20.0)
                            .strong()
                            .color(p.text),
                    );
                    ui.label(
                        egui::RichText::new(subtitle)
                            .size(12.5)
                            .color(p.muted),
                    );
                });

                if let Some((label, tone)) = badge {
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        draw_pill_badge(ui, &p, label, tone);
                    });
                }
            });

            // Smooth ~30fps animation tick for the subtle sonar pulse.
            ctx.request_repaint_after(std::time::Duration::from_millis(33));
        });
}

/// Renders a crisp, compact tinted pill badge (fixed 26px height).
pub fn draw_pill_badge(ui: &mut egui::Ui, p: &Palette, text: &str, tone: BadgeTone) {
    let (bg, fg, border) = match tone {
        BadgeTone::Accent => (p.accent_soft, p.accent, p.accent),
        BadgeTone::Neutral => (p.secondary_bg, p.muted, p.border),
        BadgeTone::Warn => (p.warn_soft, p.warn, p.warn),
        BadgeTone::Danger => (p.danger_soft, p.danger, p.danger),
    };
    let font = egui::FontId::proportional(11.5);
    let galley = ui.painter().layout_no_wrap(text.to_string(), font, fg);
    let pill_w = galley.size().x + 22.0;
    let (rect, _) = ui.allocate_exact_size(egui::vec2(pill_w, 26.0), egui::Sense::hover());
    let radius = egui::CornerRadius::same(13);
    ui.painter().rect_filled(rect, radius, bg);
    ui.painter().rect_stroke(
        rect,
        radius,
        egui::Stroke::new(
            1.0_f32,
            egui::Color32::from_rgba_unmultiplied(border.r(), border.g(), border.b(), 95),
        ),
        egui::StrokeKind::Inside,
    );
    let text_pos = egui::pos2(
        rect.center().x - galley.size().x * 0.5,
        rect.center().y - galley.size().y * 0.5,
    );
    ui.painter().galley(text_pos, galley, fg);
}

/// Elevated rounded surface card for grouping content cleanly.
pub fn surface_card<R>(
    ui: &mut egui::Ui,
    p: &Palette,
    add_contents: impl FnOnce(&mut egui::Ui) -> R,
) -> egui::InnerResponse<R> {
    egui::Frame::NONE
        .fill(p.card)
        .stroke(egui::Stroke::new(1.0_f32, p.border))
        .corner_radius(egui::CornerRadius::same(14))
        .inner_margin(egui::Margin::same(14))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add_contents(ui)
        })
}

/// Renders a unified, perfectly aligned folder path input + Browse button row.
/// Returns `true` if the Browse button was clicked.
pub fn draw_path_picker(ui: &mut egui::Ui, p: &Palette, path: &mut String) -> bool {
    let mut browse_clicked = false;
    let row_height = 38.0;
    let browse_width = 92.0;
    let gap = 8.0;
    let input_width = (ui.available_width() - browse_width - gap).max(120.0);

    ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = gap;

        // Input well with exact matching height and true vertical centering.
        let (well_rect, _) =
            ui.allocate_exact_size(egui::vec2(input_width, row_height), egui::Sense::hover());
        let radius = egui::CornerRadius::same(10);
        ui.painter().rect_filled(well_rect, radius, p.input_bg);
        ui.painter().rect_stroke(
            well_rect,
            radius,
            egui::Stroke::new(1.0_f32, p.border),
            egui::StrokeKind::Inside,
        );

        let text_h = 18.0;
        let edit_rect = egui::Rect::from_min_max(
            egui::pos2(well_rect.left() + 12.0, well_rect.center().y - text_h * 0.5),
            egui::pos2(well_rect.right() - 12.0, well_rect.center().y + text_h * 0.5),
        );
        ui.allocate_new_ui(egui::UiBuilder::new().max_rect(edit_rect), |ui| {
            ui.add(
                egui::TextEdit::singleline(path)
                    .frame(false)
                    .text_color(p.text)
                    .font(egui::FontId::proportional(13.0))
                    .desired_width(edit_rect.width()),
            );
        });

        // Matching-height Browse button aligned flush on the right.
        if custom_button(
            ui,
            "Browse...",
            egui::vec2(browse_width, row_height),
            p.secondary_bg,
            p.secondary_hover,
            p.text,
            Some(p.border),
        )
        .clicked()
        {
            browse_clicked = true;
        }
    });

    browse_clicked
}

/// Renders a lively custom toggle switch row with label & helper text.
pub fn draw_toggle_row(
    ui: &mut egui::Ui,
    p: &Palette,
    value: &mut bool,
    title: &str,
    subtitle: &str,
) {
    let row_height = 42.0;
    let (rect, resp) = ui.allocate_exact_size(
        egui::vec2(ui.available_width(), row_height),
        egui::Sense::click(),
    );
    if resp.clicked() {
        *value = !*value;
    }

    if resp.hovered() {
        ui.painter().rect_filled(
            rect.expand2(egui::vec2(6.0, 2.0)),
            egui::CornerRadius::same(10),
            egui::Color32::from_rgba_unmultiplied(255, 255, 255, if ui.visuals().dark_mode { 8 } else { 14 }),
        );
    }

    // Left text block.
    let text_rect = egui::Rect::from_min_max(
        rect.min,
        egui::pos2(rect.right() - 56.0, rect.bottom()),
    );
    ui.allocate_new_ui(egui::UiBuilder::new().max_rect(text_rect), |ui| {
        ui.vertical(|ui| {
            ui.add_space(3.0);
            ui.label(egui::RichText::new(title).size(13.5).strong().color(p.text));
            ui.label(egui::RichText::new(subtitle).size(11.5).color(p.muted));
        });
    });

    // Right animated pill toggle switch.
    let anim = ui.ctx().animate_bool_responsive(resp.id, *value);
    let switch_size = egui::vec2(40.0, 22.0);
    let switch_rect = egui::Rect::from_center_size(
        egui::pos2(rect.right() - 22.0, rect.center().y),
        switch_size,
    );
    let track_color = egui::Color32::from_rgb(
        lerp_u8(p.secondary_bg.r(), p.accent.r(), anim),
        lerp_u8(p.secondary_bg.g(), p.accent.g(), anim),
        lerp_u8(p.secondary_bg.b(), p.accent.b(), anim),
    );
    ui.painter()
        .rect_filled(switch_rect, egui::CornerRadius::same(11), track_color);
    let thumb_x = egui::lerp(
        (switch_rect.left() + 11.0)..=(switch_rect.right() - 11.0),
        anim,
    );
    ui.painter().circle_filled(
        egui::pos2(thumb_x, switch_rect.center().y),
        8.0,
        egui::Color32::WHITE,
    );
}

fn lerp_u8(a: u8, b: u8, t: f32) -> u8 {
    (a as f32 + (b as f32 - a as f32) * t).round().clamp(0.0, 255.0) as u8
}

/// Renders a sleek custom progress bar (determinate or animated indeterminate).
pub fn draw_progress_bar(
    ui: &mut egui::Ui,
    p: &Palette,
    fraction: Option<f32>,
) {
    let height = 10.0;
    let (rect, _) = ui.allocate_exact_size(
        egui::vec2(ui.available_width(), height),
        egui::Sense::hover(),
    );
    let painter = ui.painter();
    let radius = egui::CornerRadius::same(5);

    painter.rect_filled(rect, radius, p.input_bg);
    painter.rect_stroke(
        rect,
        radius,
        egui::Stroke::new(1.0_f32, p.border),
        egui::StrokeKind::Inside,
    );

    match fraction {
        Some(f) => {
            let clamped = f.clamp(0.0, 1.0);
            let fill_w = (rect.width() * clamped).max(if clamped > 0.0 { 10.0 } else { 0.0 });
            if fill_w > 0.0 {
                let fill_rect =
                    egui::Rect::from_min_size(rect.min, egui::vec2(fill_w, rect.height()));
                painter.rect_filled(fill_rect, radius, p.accent);
            }
        }
        None => {
            let t = ui.ctx().input(|i| i.time) as f32;
            let cycle = (t * 0.85) % 1.0;
            let seg_w = rect.width() * 0.32;
            let x = rect.left() - seg_w + (rect.width() + seg_w) * cycle;
            let fill_rect = egui::Rect::from_min_max(
                egui::pos2(x.max(rect.left()), rect.top()),
                egui::pos2((x + seg_w).min(rect.right()), rect.bottom()),
            );
            if fill_rect.width() > 2.0 {
                painter.rect_filled(fill_rect, radius, p.accent);
            }
            ui.ctx().request_repaint_after(std::time::Duration::from_millis(16));
        }
    }
}

/// Renders a dedicated bottom footer bar with consistent padding and hairline top border.
pub fn draw_footer_bar(ctx: &egui::Context, add_buttons: impl FnOnce(&mut egui::Ui, &Palette)) {
    let p = Palette::from_ctx(ctx);
    egui::TopBottomPanel::bottom("dropnet_footer")
        .show_separator_line(false)
        .frame(egui::Frame::NONE.fill(p.card_alt).inner_margin(egui::Margin {
            left: 22,
            right: 22,
            top: 13,
            bottom: 14,
        }))
        .show(ctx, |ui| {
            let rect = ui.max_rect();
            ui.painter().line_segment(
                [
                    egui::pos2(rect.left() - 22.0, rect.top() - 13.0),
                    egui::pos2(rect.right() + 22.0, rect.top() - 13.0),
                ],
                egui::Stroke::new(1.0_f32, p.border),
            );
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.spacing_mut().item_spacing.x = 10.0;
                add_buttons(ui, &p);
            });
        });
}

/// Central content container with consistent 22px horizontal / 18px vertical padding.
pub fn draw_body_panel(ctx: &egui::Context, add_contents: impl FnOnce(&mut egui::Ui, &Palette)) {
    let p = Palette::from_ctx(ctx);
    egui::CentralPanel::default()
        .frame(egui::Frame::NONE.fill(p.bg).inner_margin(egui::Margin {
            left: 22,
            right: 22,
            top: 18,
            bottom: 16,
        }))
        .show(ctx, |ui| {
            add_contents(ui, &p);
        });
}

fn custom_button(
    ui: &mut egui::Ui,
    label: &str,
    size: egui::Vec2,
    fill: egui::Color32,
    hover_fill: egui::Color32,
    text_color: egui::Color32,
    border: Option<egui::Color32>,
) -> egui::Response {
    let (rect, resp) = ui.allocate_exact_size(size, egui::Sense::click());
    let bg = if resp.is_pointer_button_down_on() {
        fill
    } else if resp.hovered() {
        hover_fill
    } else {
        fill
    };
    let radius = egui::CornerRadius::same(10);
    ui.painter().rect_filled(rect, radius, bg);
    if let Some(b) = border {
        ui.painter().rect_stroke(
            rect,
            radius,
            egui::Stroke::new(1.0_f32, b),
            egui::StrokeKind::Inside,
        );
    }
    ui.painter().text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        label,
        egui::FontId::proportional(13.5),
        text_color,
    );
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn primary_button(ui: &mut egui::Ui, p: &Palette, label: &str) -> egui::Response {
    let width = (label.len() as f32 * 8.0 + 38.0).max(116.0);
    custom_button(
        ui,
        label,
        egui::vec2(width, 38.0),
        p.accent,
        p.accent_hover,
        p.accent_text,
        None,
    )
}

pub fn danger_button(ui: &mut egui::Ui, p: &Palette, label: &str) -> egui::Response {
    let width = (label.len() as f32 * 8.0 + 38.0).max(138.0);
    custom_button(
        ui,
        label,
        egui::vec2(width, 38.0),
        p.danger,
        p.danger_hover,
        egui::Color32::WHITE,
        None,
    )
}

pub fn secondary_button(ui: &mut egui::Ui, p: &Palette, label: &str) -> egui::Response {
    let width = (label.len() as f32 * 8.0 + 34.0).max(96.0);
    custom_button(
        ui,
        label,
        egui::vec2(width, 38.0),
        p.secondary_bg,
        p.secondary_hover,
        p.text,
        Some(p.border),
    )
}
