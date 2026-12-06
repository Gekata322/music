use eframe::egui;

mod api;
mod app;
mod player;

fn main() -> eframe::Result<()> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Music Player")
            .with_inner_size([480.0, 780.0])
            .with_min_inner_size([380.0, 600.0]),
        ..Default::default()
    };

    eframe::run_native(
        "music-desktop",
        options,
        Box::new(|cc| {
            let app = app::MusicApp::new(cc);
            Ok(Box::new(app) as Box<dyn eframe::App>)
        }),
    )
}
