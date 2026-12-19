#![cfg_attr(windows, windows_subsystem = "windows")]

mod auth;
mod callback;
mod chatgpt;
mod gui;
mod i18n;

use eframe::egui;
use std::sync::Arc;

const NAME: &str = "IC Authenticator";

#[tokio::main(worker_threads = 2)]
async fn main() -> eframe::Result<()> {
    let logo = Arc::new(
        eframe::icon_data::from_png_bytes(include_bytes!(concat!(
            env!("OUT_DIR"),
            "/authenticator.png"
        )))
        .expect("embedded IC Authenticator icon"),
    );
    // On macOS, leave the application bundle's icon in the Dock.
    #[cfg(target_os = "macos")]
    let icon = egui::IconData::default();
    #[cfg(not(target_os = "macos"))]
    let icon = logo.clone();
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_icon(icon)
            .with_inner_size([600.0, 510.0])
            .with_min_inner_size([490.0, 400.0]),
        persist_window: false,
        ..Default::default()
    };
    eframe::run_native(
        NAME,
        options,
        Box::new(move |cc| {
            let image = egui::ColorImage::from_rgba_unmultiplied(
                [logo.width as usize, logo.height as usize],
                &logo.rgba,
            );
            Ok(Box::new(gui::App::new(&cc.egui_ctx, image)))
        }),
    )
}
