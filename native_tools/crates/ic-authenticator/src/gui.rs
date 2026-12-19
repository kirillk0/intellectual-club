use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::Instant;

use arboard::Clipboard;
use eframe::egui::{self, Button, Color32, RichText, Ui};

use crate::auth::{Error, Flow, Progress, Result, Secret, TIMEOUT};
use crate::chatgpt::{Registration, RESOURCE};
use crate::i18n::{Locale, Text::*};

const GREEN: Color32 = Color32::from_rgb(16, 116, 88);
const RED: Color32 = Color32::from_rgb(171, 46, 56);
const CODEX_URL: &str = "https://chatgpt.com/backend-api/codex";

pub struct App {
    logo: egui::TextureHandle,
    locale: Locale,
    codex: bool,
    reconnect: bool,
    ids: Option<Result<Registration>>,
    screen: Screen,
}

enum Screen {
    Setup,
    Pending(Attempt),
    Failed(Flow, Error),
    // Keep the clipboard owner alive for Linux until the user has pasted the result.
    Ready(
        Secret,
        Option<std::result::Result<Clipboard, arboard::Error>>,
    ),
}

enum Event {
    Progress(Progress),
    Finished(Flow, Result<Secret>),
}

struct Attempt {
    worker: tokio::task::JoinHandle<()>,
    events: mpsc::Receiver<Event>,
    started: Instant,
    phase: Option<Progress>,
    browser_failed: Arc<AtomicBool>,
}

impl Drop for Attempt {
    fn drop(&mut self) {
        // Cancelling also drops this attempt's channel: stale events cannot update a retry.
        self.worker.abort();
    }
}

impl Attempt {
    fn start(mut flow: Flow, locale: Locale, ctx: egui::Context) -> Screen {
        let (tx, events) = mpsc::channel();
        let worker = tokio::spawn(async move {
            let notify = |stage| {
                let _ = tx.send(Event::Progress(stage));
                ctx.request_repaint();
            };
            let result = tokio::time::timeout(TIMEOUT, flow.authorize(notify, locale))
                .await
                .unwrap_or(Err(Error::Timeout));
            let _ = tx.send(Event::Finished(flow, result));
            ctx.request_repaint();
        });
        Screen::Pending(Self {
            worker,
            events,
            started: Instant::now(),
            phase: None,
            browser_failed: Arc::new(AtomicBool::new(false)),
        })
    }

    fn open_browser(&self) {
        if let Some(Progress::Waiting(url)) = &self.phase {
            let url = url.clone();
            let failed = self.browser_failed.clone();
            failed.store(false, Ordering::Relaxed);
            tokio::task::spawn_blocking(move || {
                failed.store(webbrowser::open(&url).is_err(), Ordering::Relaxed);
            });
        }
    }

    fn poll(&mut self) -> Option<Screen> {
        let mut next_phase = None;
        while let Ok(event) = self.events.try_recv() {
            match event {
                Event::Progress(stage) => next_phase = Some(stage),
                Event::Finished(flow, result) => {
                    return Some(match result {
                        Ok(value) => Screen::Ready(value, None),
                        Err(error) => Screen::Failed(flow, error),
                    })
                }
            }
        }
        // An inactive window may have accumulated a timeout after the waiting event.
        if next_phase.is_some() {
            self.phase = next_phase;
            self.open_browser();
        }
        None
    }

    fn ui(&self, ui: &mut Ui, lang: Locale) -> bool {
        let waiting = matches!(self.phase, Some(Progress::Waiting(_)));
        ui.horizontal(|ui| {
            ui.spinner();
            ui.strong(lang.text(match self.phase {
                None => Opening,
                Some(Progress::Waiting(_)) => Waiting,
                Some(Progress::Exchanging) => Exchanging,
            }));
            let left = TIMEOUT
                .as_secs()
                .saturating_sub(self.started.elapsed().as_secs());
            ui.monospace(format!("{}:{:02}", left / 60, left % 60));
        });
        if waiting && self.browser_failed.load(Ordering::Relaxed) {
            ui.colored_label(RED, lang.text(BrowserFailed));
        }
        ui.horizontal(|ui| {
            if waiting && ui.button(lang.text(OpenAgain)).clicked() {
                self.open_browser();
            }
            ui.button(lang.text(Cancel)).clicked()
        })
        .inner
    }
}

fn copy(value: &str) -> std::result::Result<Clipboard, arboard::Error> {
    let mut clipboard = Clipboard::new()?;
    let set = clipboard.set();
    #[cfg(target_os = "macos")]
    let set = arboard::SetExtApple::exclude_from_history(set);
    #[cfg(windows)]
    let set = arboard::SetExtWindows::exclude_from_monitoring(set);
    #[cfg(target_os = "linux")]
    let set = arboard::SetExtLinux::exclude_from_history(set);
    set.text(value)?;
    Ok(clipboard)
}

fn primary(label: &str) -> Button<'_> {
    Button::new(RichText::new(label).color(Color32::WHITE).strong())
        .fill(Color32::from_rgb(26, 32, 42))
        .corner_radius(8)
        .min_size(egui::vec2(0.0, 38.0))
}

fn card(ui: &mut Ui, body: impl FnOnce(&mut Ui)) {
    egui::Frame::group(ui.style())
        .fill(Color32::WHITE)
        .inner_margin(16)
        .corner_radius(12)
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            body(ui);
        });
}

impl App {
    pub fn new(ctx: &egui::Context, logo: egui::ColorImage) -> Self {
        let mut visuals = egui::Visuals::light();
        visuals.panel_fill = Color32::from_rgb(244, 246, 249);
        visuals.selection.bg_fill = Color32::from_rgb(211, 231, 251);
        visuals.selection.stroke.color = Color32::from_rgb(24, 76, 133);
        visuals.weak_text_color = Some(Color32::from_rgb(92, 103, 119));
        ctx.set_visuals(visuals);
        ctx.style_mut(|style| {
            style.spacing.item_spacing = egui::vec2(10.0, 9.0);
            style.spacing.button_padding = egui::vec2(12.0, 7.0);
            style.spacing.interact_size.y = 30.0;
            for kind in [egui::TextStyle::Body, egui::TextStyle::Button] {
                style
                    .text_styles
                    .insert(kind, egui::FontId::proportional(14.0));
            }
        });
        Self {
            logo: ctx.load_texture("IC", logo, egui::TextureOptions::LINEAR),
            locale: Locale::from_env(),
            codex: false,
            reconnect: false,
            ids: None,
            screen: Screen::Setup,
        }
    }

    fn reconnect_form(&mut self, ui: &mut Ui) {
        let lang = self.locale;
        ui.label(lang.text(ReconnectHelp));
        ui.horizontal_wrapped(|ui| {
            if ui.button(lang.text(Paste)).clicked() {
                self.ids = Some(
                    Clipboard::new()
                        .and_then(|mut c| c.get_text())
                        .map_err(|_| Error::Reconnect)
                        .and_then(|s| Registration::reconnect(&s)),
                );
            }
            // Never display or retain arbitrary pasted text, even if it contains tokens.
            ui.input(|input| {
                for event in &input.events {
                    if let egui::Event::Paste(s) = event {
                        self.ids = Some(Registration::reconnect(s));
                    }
                }
            });
            match &self.ids {
                Some(Ok(_)) => {
                    ui.colored_label(GREEN, lang.text(Loaded));
                }
                Some(Err(e)) => {
                    ui.colored_label(RED, lang.error(*e));
                }
                None => (),
            }
        });
    }

    fn setup(&mut self, ui: &mut Ui) {
        let lang = self.locale;
        if self.codex {
            ui.label(lang.text(Codex));
        } else {
            if ui
                .checkbox(&mut self.reconnect, lang.text(Reconnect))
                .changed()
            {
                self.ids = None;
            }
            if self.reconnect {
                self.reconnect_form(ui);
            } else {
                ui.label(lang.text(Plan));
            }
        }
        let label = lang.text(if self.codex { ContinueCodex } else { Continue });
        let button = primary(label).min_size(egui::vec2(ui.available_width(), 38.0));
        let ready = self.codex || !self.reconnect || matches!(self.ids, Some(Ok(_)));
        if ui.add_enabled(ready, button).clicked() {
            let flow = match (self.codex, self.reconnect, &self.ids) {
                (true, _, _) => Flow::Codex,
                (_, false, _) => Flow::ChatGpt(Registration::new()),
                (_, true, Some(Ok(ids))) => Flow::ChatGpt(ids.clone()),
                _ => return,
            };
            self.screen = Attempt::start(flow, lang, ui.ctx().clone());
        }
    }

    fn sign_in(&mut self, ui: &mut Ui) {
        let lang = self.locale;
        ui.add_enabled_ui(matches!(self.screen, Screen::Setup), |ui| {
            ui.columns(2, |cols| {
                for (col, (codex, label)) in cols
                    .iter_mut()
                    .zip([(false, lang.text(ChatGpt)), (true, "OpenAI OAuth (Codex)")])
                {
                    if col
                        .add_sized(
                            [col.available_width(), 36.0],
                            Button::selectable(self.codex == codex, label),
                        )
                        .clicked()
                    {
                        self.codex = codex;
                    }
                }
            });
        });
        ui.add_space(3.0);
        match &mut self.screen {
            Screen::Setup => self.setup(ui),
            Screen::Pending(attempt) => {
                if attempt.ui(ui, lang) {
                    self.screen = Screen::Setup;
                }
            }
            Screen::Failed(flow, error) => {
                ui.colored_label(RED, lang.error(*error));
                let next = ui
                    .horizontal(|ui| {
                        if ui.add(primary(lang.text(Retry))).clicked() {
                            Some(Attempt::start(flow.clone(), lang, ui.ctx().clone()))
                        } else if ui.button(lang.text(Back)).clicked() {
                            Some(Screen::Setup)
                        } else {
                            None
                        }
                    })
                    .inner;
                if let Some(screen) = next {
                    self.screen = screen;
                }
            }
            Screen::Ready(value, copied) => {
                ui.colored_label(GREEN, RichText::new(lang.text(Success)).strong());
                if !self.codex && !self.reconnect {
                    ui.label(lang.text(PlanEnabled));
                }
                let done = ui
                    .horizontal(|ui| {
                        let label = lang.text(if self.codex { CopyToken } else { CopyJson });
                        if ui.add(primary(label)).clicked() {
                            *copied = Some(copy(value));
                        }
                        ui.button(lang.text(Done)).clicked()
                    })
                    .inner;
                if let Some(result) = copied {
                    if result.is_ok() {
                        ui.colored_label(GREEN, lang.text(Copied));
                    } else {
                        ui.colored_label(RED, lang.text(ClipboardFailed));
                    }
                }
                if done {
                    self.ids = None;
                    self.reconnect = false;
                    self.screen = Screen::Setup;
                }
            }
        }
    }

    fn render(&mut self, ctx: &egui::Context) {
        egui::CentralPanel::default()
            .frame(egui::Frame::central_panel(&ctx.style()).inner_margin(20))
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.image((self.logo.id(), egui::vec2(40.0, 40.0)));
                    ui.heading(crate::NAME);
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.selectable_value(&mut self.locale, Locale::Ru, "Русский");
                        ui.selectable_value(&mut self.locale, Locale::En, "English");
                    });
                });
                ui.add_space(5.0);
                egui::ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        card(ui, |ui| self.sign_in(ui));
                        card(ui, |ui| {
                            ui.strong(self.locale.text(Import));
                            ui.horizontal_wrapped(|ui| {
                                ui.label(self.locale.text(BaseUrl));
                                ui.code(if self.codex { CODEX_URL } else { RESOURCE });
                                if !self.codex {
                                    ui.label(self.locale.text(Or));
                                    ui.code("wss://api.openai.com/v1");
                                }
                            });
                            ui.label(self.locale.text(if self.codex {
                                ImportCodex
                            } else {
                                ImportPlan
                            }));
                        });
                        ui.weak(self.locale.text(Safety));
                    });
            });
    }
}

impl eframe::App for App {
    fn update(&mut self, ctx: &egui::Context, _: &mut eframe::Frame) {
        if let Screen::Pending(attempt) = &mut self.screen {
            if let Some(next) = attempt.poll() {
                self.screen = next;
            }
        }
        self.render(ctx);
    }
}

#[cfg(test)]
mod tests;
