mod core;

use core::*;
use eframe::egui::{self, pos2, vec2, Color32, FontId, Rect, RichText, Sense, Stroke};
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    thread,
};

// Deep sea-teal surfaces, one amber accent (the lantern in the icon).
const BG: Color32 = Color32::from_rgb(0x0A, 0x13, 0x16);
const PANEL: Color32 = Color32::from_rgb(0x11, 0x1E, 0x22);
const BORDER: Color32 = Color32::from_rgb(0x1E, 0x33, 0x39);
const TEXT: Color32 = Color32::from_rgb(0xE6, 0xEE, 0xF0);
const MUTED: Color32 = Color32::from_rgb(0x82, 0x9C, 0xA3);
const AMBER: Color32 = Color32::from_rgb(0xF2, 0xA3, 0x3A);
const OK: Color32 = Color32::from_rgb(0x4F, 0xC3, 0xA1);
const ERR: Color32 = Color32::from_rgb(0xE5, 0x64, 0x5A);

fn de() -> bool {
    std::env::var("LC_ALL").or_else(|_| std::env::var("LANG")).is_ok_and(|l| l.starts_with("de"))
}

fn t(key: &'static str) -> &'static str {
    let d = de();
    match key {
        "sub" => if d { "Linux-Launcher" } else { "Linux launcher" },
        "game" => if d { "SPIEL" } else { "GAME" },
        "mod" => "MOD",
        "missing" => if d { "Steam-Installation nicht gefunden" } else { "Steam install not found" },
        "pick" => if d { "Ordner wählen …" } else { "Choose folder …" },
        "change" => if d { "Ändern" } else { "Change" },
        "bad_dir" => if d { "In diesem Ordner liegt The Last Caretaker nicht (Voyage.exe fehlt)." } else { "The Last Caretaker is not in this folder (Voyage.exe missing)." },
        "none" => if d { "Nicht installiert" } else { "Not installed" },
        "checking" => if d { "Suche neueste Version …" } else { "Checking latest version …" },
        "offline" => if d { "Neueste Version nicht abrufbar" } else { "Could not check for updates" },
        "uptodate" => if d { "Auf dem neuesten Stand" } else { "Up to date" },
        "install" => if d { "Installieren" } else { "Install" },
        "update" => if d { "Aktualisieren" } else { "Update" },
        "reinstall" => if d { "Neu installieren" } else { "Reinstall" },
        "play" => if d { "Starten" } else { "Play" },
        "step_ue4ss" => "UE4SS …",
        "step_mod" => if d { "Mod herunterladen …" } else { "Downloading mod …" },
        "step_files" => if d { "Dateien kopieren …" } else { "Copying files …" },
        "step_wine" => if d { "Proton einrichten …" } else { "Configuring Proton …" },
        "step_done" => if d { "Fertig" } else { "Done" },
        "installed_ok" => if d { "Installiert. Spiel jetzt starten!" } else { "Installed. You can start the game now!" },
        "no_prefix" => if d {
            "Installiert, aber Proton-Prefix fehlt. Starte das Spiel einmal über Steam und installiere erneut, oder setze die Startoption: WINEDLLOVERRIDES=\"dwmapi=n,b\" %command%"
        } else {
            "Installed, but the Proton prefix is missing. Start the game once from Steam and install again, or set the launch option: WINEDLLOVERRIDES=\"dwmapi=n,b\" %command%"
        },
        _ => key,
    }
}

#[derive(Default)]
struct Shared {
    release: Option<Result<Release, String>>,
    busy: bool,
    progress: f32,
    step: &'static str,
    /// (is_error, text)
    note: Option<(bool, String)>,
    reload_local: bool,
}

struct App {
    game: Option<PathBuf>,
    local: Option<Local>,
    shared: Arc<Mutex<Shared>>,
    banner: egui::TextureHandle,
    started: f64,
}

impl App {
    fn set_game(&mut self, g: Option<PathBuf>) {
        self.local = g.as_deref().map(local_state);
        self.game = g;
    }

    fn start_install(&self, ctx: &egui::Context) {
        let (Some(game), Some(Ok(rel))) = (self.game.clone(), self.shared.lock().unwrap().release.clone()) else { return };
        let sh = self.shared.clone();
        {
            let mut s = sh.lock().unwrap();
            s.busy = true;
            s.progress = 0.0;
            s.note = None;
        }
        let ctx = ctx.clone();
        thread::spawn(move || {
            let report = |p: f32, step: &'static str| {
                let mut s = sh.lock().unwrap();
                s.progress = p;
                s.step = step;
                ctx.request_repaint();
            };
            let res = install(&game, &rel, &report);
            let mut s = sh.lock().unwrap();
            s.busy = false;
            s.reload_local = true;
            s.note = Some(match res {
                Ok(o) if o.override_set => (false, t("installed_ok").into()),
                Ok(_) => (true, t("no_prefix").into()),
                Err(e) => (true, e.to_string()),
            });
            ctx.request_repaint();
        });
    }
}

fn button(ui: &mut egui::Ui, label: &str, primary: bool, enabled: bool, size: egui::Vec2) -> egui::Response {
    let (rect, resp) = ui.allocate_exact_size(size, if enabled { Sense::click() } else { Sense::hover() });
    let hover = ui.ctx().animate_bool_with_time(resp.id, resp.hovered() && enabled, 0.15);
    let press = if resp.is_pointer_button_down_on() && enabled { 1.0 } else { 0.0 };
    let r = rect.shrink(press);
    let (fill, fg, stroke) = if primary {
        (AMBER.gamma_multiply(if enabled { 0.88 + 0.12 * hover } else { 0.25 }), BG, Color32::TRANSPARENT)
    } else {
        (PANEL.lerp_to_gamma(BORDER, hover), if enabled { TEXT } else { MUTED }, BORDER.lerp_to_gamma(MUTED, hover))
    };
    let p = ui.painter();
    p.rect_filled(r, 9.0, fill);
    p.rect_stroke(r, 9.0, Stroke::new(1.0, stroke), egui::StrokeKind::Inside);
    p.text(r.center(), egui::Align2::CENTER_CENTER, label, FontId::proportional(15.5), fg);
    if enabled {
        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
    }
    resp
}

fn small_link(ui: &mut egui::Ui, label: &str) -> bool {
    ui.add(egui::Label::new(RichText::new(label).color(AMBER).size(13.0)).sense(Sense::click()))
        .on_hover_cursor(egui::CursorIcon::PointingHand)
        .clicked()
}

fn card(ui: &mut egui::Ui, title: &str, body: impl FnOnce(&mut egui::Ui)) {
    egui::Frame::NONE
        .fill(PANEL)
        .stroke(Stroke::new(1.0, BORDER))
        .corner_radius(12.0)
        .inner_margin(egui::Margin::symmetric(16, 13))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.label(RichText::new(title).color(MUTED).size(11.0).extra_letter_spacing(1.4));
            ui.add_space(5.0);
            body(ui);
        });
}

fn dot(ui: &mut egui::Ui, color: Color32, pulse: bool) {
    let (r, _) = ui.allocate_exact_size(vec2(10.0, 18.0), Sense::hover());
    let t = ui.input(|i| i.time) as f32;
    let a = if pulse { 0.55 + 0.45 * (t * 3.0).sin() } else { 1.0 };
    ui.painter().circle_filled(r.center(), 4.0, color.gamma_multiply(a));
    if pulse {
        ui.ctx().request_repaint();
    }
}

fn ellipsize(s: &str, max: usize) -> String {
    let n = s.chars().count();
    if n <= max { s.into() } else { format!("…{}", s.chars().skip(n - max + 1).collect::<String>()) }
}

impl eframe::App for App {
    fn ui(&mut self, root: &mut egui::Ui, _: &mut eframe::Frame) {
        let ctx = &root.ctx().clone();
        if std::mem::take(&mut self.shared.lock().unwrap().reload_local) {
            self.local = self.game.as_deref().map(local_state);
        }
        let (busy, progress, step, note, release) = {
            let s = self.shared.lock().unwrap();
            (s.busy, s.progress, s.step, s.note.clone(), s.release.clone())
        };
        let shown = ctx.animate_value_with_time(egui::Id::new("prog"), progress, 0.3);
        let fade = ctx.animate_value_with_time(egui::Id::new("fade"), 1.0, 0.6);
        let _ = self.started;

        egui::CentralPanel::default().frame(egui::Frame::NONE.fill(BG)).show_inside(root, |ui| {
            ui.spacing_mut().item_spacing = vec2(0.0, 10.0);
            ui.set_opacity(fade);

            // Banner with a fade into the background and the title over it.
            let w = ui.available_width();
            let (rect, _) = ui.allocate_exact_size(vec2(w, w * 432.0 / 820.0), Sense::hover());
            let p = ui.painter();
            p.image(self.banner.id(), rect, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
            let mut m = egui::Mesh::default();
            let top = pos2(rect.left(), rect.top() + rect.height() * 0.35);
            for (pos, c) in [(top, BG.gamma_multiply(0.0)), (pos2(rect.right(), top.y), BG.gamma_multiply(0.0)), (rect.right_bottom(), BG), (rect.left_bottom(), BG)] {
                m.vertices.push(egui::epaint::Vertex { pos, uv: egui::epaint::WHITE_UV, color: c });
            }
            m.indices.extend([0, 1, 2, 0, 2, 3]);
            p.add(m);
            p.text(pos2(rect.left() + 24.0, rect.bottom() - 40.0), egui::Align2::LEFT_BOTTOM, "Caretakers Multiplayer", FontId::proportional(27.0), TEXT);
            p.text(pos2(rect.left() + 24.0, rect.bottom() - 18.0), egui::Align2::LEFT_BOTTOM, format!("The Last Caretaker · {}", t("sub")), FontId::proportional(13.0), MUTED);

            egui::Frame::NONE.inner_margin(egui::Margin::symmetric(24, 0)).show(ui, |ui| {
                ui.spacing_mut().item_spacing = vec2(0.0, 12.0);

                // --- game
                let mut picked: Option<PathBuf> = None;
                card(ui, t("game"), |ui| {
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 8.0;
                        match &self.game {
                            Some(g) => {
                                dot(ui, OK, false);
                                ui.label(RichText::new(ellipsize(&g.to_string_lossy(), 44)).color(TEXT).size(13.5)).on_hover_text(g.to_string_lossy());
                            }
                            None => {
                                dot(ui, ERR, false);
                                ui.label(RichText::new(t("missing")).color(TEXT).size(13.5));
                            }
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if small_link(ui, if self.game.is_some() { t("change") } else { t("pick") }) && !busy {
                                picked = rfd::FileDialog::new().set_title("The Last Caretaker").pick_folder();
                            }
                        });
                    });
                });
                if let Some(dir) = picked {
                    match normalize_game_dir(&dir) {
                        Some(g) => {
                            save_game(&g);
                            self.set_game(Some(g));
                            self.shared.lock().unwrap().note = None;
                        }
                        None => self.shared.lock().unwrap().note = Some((true, t("bad_dir").into())),
                    }
                }

                // --- mod
                let latest = match &release {
                    Some(Ok(r)) => Some(r.version.clone()),
                    _ => None,
                };
                let installed = self.local.as_ref().filter(|l| l.installed);
                let inst_ver = installed.map(|l| l.version.clone().unwrap_or_else(|| "?".into()));
                let update = match (&latest, &inst_ver) {
                    (Some(l), Some(i)) => i == "?" || is_newer(l, i),
                    _ => false,
                };
                card(ui, t("mod"), |ui| {
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 8.0;
                        let (color, pulse, text) = match (&inst_ver, &release) {
                            (Some(i), _) if update => (AMBER, false, format!("v{i}  →  v{}", latest.clone().unwrap_or_default())),
                            (Some(i), Some(Ok(_))) => (OK, false, format!("v{i} · {}", t("uptodate"))),
                            (Some(i), _) => (MUTED, false, format!("v{i}")),
                            (None, None) => (MUTED, true, t("checking").into()),
                            (None, _) => (MUTED, false, t("none").into()),
                        };
                        dot(ui, color, pulse);
                        ui.label(RichText::new(text).color(TEXT).size(13.5));
                        if let (Some(Err(_)), true) = (&release, true) {
                            ui.label(RichText::new(t("offline")).color(ERR).size(12.0));
                        }
                    });
                });

                // --- progress / message (fixed height, no layout jump)
                ui.allocate_ui(vec2(ui.available_width(), 38.0), |ui| {
                    ui.spacing_mut().item_spacing.y = 6.0;
                    let (r, _) = ui.allocate_exact_size(vec2(ui.available_width(), 5.0), Sense::hover());
                    ui.painter().rect_filled(r, 3.0, PANEL);
                    if busy || shown > 0.001 && shown < 0.999 || note.is_some() && shown > 0.0 {
                        let mut f = r;
                        f.set_width(r.width() * shown.clamp(0.0, 1.0));
                        ui.painter().rect_filled(f, 3.0, AMBER);
                    }
                    if busy {
                        ui.label(RichText::new(t(step)).color(MUTED).size(12.5));
                    } else if let Some((err, msg)) = &note {
                        ui.label(RichText::new(msg).color(if *err { ERR } else { OK }).size(12.5));
                    }
                });

                // --- actions
                let can_install = self.game.is_some() && matches!(release, Some(Ok(_))) && !busy;
                let can_play = self.game.is_some() && !busy && installed.is_some();
                let bw = (ui.available_width() - 12.0) / 2.0;
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 12.0;
                    let label = if update { t("update") } else if installed.is_some() { t("reinstall") } else { t("install") };
                    let primary = update || installed.is_none();
                    if button(ui, label, primary, can_install, vec2(bw, 46.0)).clicked() {
                        self.start_install(ctx);
                    }
                    if button(ui, t("play"), !primary, can_play, vec2(bw, 46.0)).clicked() {
                        if let Err(e) = launch() {
                            self.shared.lock().unwrap().note = Some((true, e.to_string()));
                        }
                    }
                });
            });
        });
    }
}

fn main() -> eframe::Result {
    let icon = image::load_from_memory(include_bytes!("../assets/icon.png")).unwrap().to_rgba8();
    let (w, h) = icon.dimensions();
    let vp = egui::ViewportBuilder::default()
        .with_inner_size([480.0, 565.0])
        .with_resizable(false)
        .with_title("Caretakers Multiplayer")
        .with_app_id("tk.weslie.CaretakersLauncher")
        .with_icon(egui::IconData { rgba: icon.into_raw(), width: w, height: h });
    eframe::run_native(
        "Caretakers Multiplayer",
        eframe::NativeOptions { viewport: vp, ..Default::default() },
        Box::new(|cc| {
            let img = image::load_from_memory(include_bytes!("../assets/banner.jpg")).unwrap().to_rgba8();
            let size = [img.width() as usize, img.height() as usize];
            let banner = cc.egui_ctx.load_texture("banner", egui::ColorImage::from_rgba_unmultiplied(size, img.as_raw()), egui::TextureOptions::LINEAR);

            cc.egui_ctx.set_visuals(egui::Visuals::dark());
            let shared = Arc::new(Mutex::new(Shared::default()));
            let (s, ctx) = (shared.clone(), cc.egui_ctx.clone());
            thread::spawn(move || {
                let r = latest_release().map_err(|e| e.to_string());
                s.lock().unwrap().release = Some(r);
                ctx.request_repaint();
            });
            let mut app = App { game: None, local: None, shared, banner, started: 0.0 };
            app.set_game(find_game().or_else(load_saved_game));
            Ok(Box::new(app))
        }),
    )
}
