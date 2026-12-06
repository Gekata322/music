//  app.rs
//  Интерфейс десктопного плеера на egui: настройка backend'а, поиск,
//  список треков с обложками и панель управления воспроизведением.

use std::collections::HashMap;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use eframe::egui;

use crate::api::{BackendClient, TrackDto};
use crate::player::{Command, Event, PlayerEngine};

const SEARCH_LIMIT: u32 = 20;

enum CoverState {
    Loading,
    Ready(egui::TextureHandle),
    Failed,
}

enum CoverMsg {
    Loaded { url: String, image: egui::ColorImage },
    Failed { url: String },
}

pub struct MusicApp {
    client: Arc<BackendClient>,
    backend_buf: String,
    search_buf: String,
    searching: bool,
    search_tx: Sender<Result<Vec<TrackDto>, String>>,
    search_rx: Receiver<Result<Vec<TrackDto>, String>>,
    tracks: Vec<TrackDto>,
    covers: HashMap<String, CoverState>,
    cover_tx: Sender<CoverMsg>,
    cover_rx: Receiver<CoverMsg>,
    engine: PlayerEngine,
    current_index: Option<usize>,
    playing: bool,
    position: f64,
    duration: f64,
    volume: f32,
    status: String,
    error: Option<String>,
}

impl MusicApp {
    pub fn new(_cc: &eframe::CreationContext<'_>) -> Self {
        let backend_url = std::env::var("MUSIC_BACKEND_URL")
            .ok()
            .map(|s| s.trim().trim_end_matches('/').to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "http://127.0.0.1:8000".to_string());

        let (search_tx, search_rx) = channel();
        let (cover_tx, cover_rx) = channel();

        Self {
            client: Arc::new(BackendClient::new(&backend_url)),
            backend_buf: backend_url.clone(),
            search_buf: String::new(),
            searching: false,
            search_tx,
            search_rx,
            tracks: Vec::new(),
            covers: HashMap::new(),
            cover_tx,
            cover_rx,
            engine: PlayerEngine::new(),
            current_index: None,
            playing: false,
            position: 0.0,
            duration: 0.0,
            volume: 0.8,
            status: format!("Backend: {backend_url}"),
            error: None,
        }
    }

    // ---------------------------------------------------------- действия

    fn start_search(&mut self) {
        let query = self.search_buf.trim().to_string();
        if query.is_empty() || self.searching {
            return;
        }
        self.searching = true;
        self.error = None;
        self.status = "Поиск…".to_string();
        let client = self.client.clone();
        let tx = self.search_tx.clone();
        thread::Builder::new()
            .name("search".into())
            .spawn(move || {
                let result = client.search(&query, SEARCH_LIMIT);
                let _ = tx.send(result);
            })
            .ok();
    }

    fn play_index(&mut self, index: usize) {
        let Some(track) = self.tracks.get(index) else {
            return;
        };
        let url = self.client.play_url(&track.video_id);
        let client = self.client.clone();
        self.engine.command(Command::Play { client, url, index });
        self.current_index = Some(index);
        self.playing = true;
        self.position = 0.0;
        self.duration = track.duration.unwrap_or(0.0);
        self.error = None;
        self.status = format!("Загрузка «{}»…", track.title);
    }

    fn advance(&mut self, delta: i32) {
        let Some(current) = self.current_index else {
            return;
        };
        let next = current as i64 + delta as i64;
        if next < 0 || next as usize >= self.tracks.len() {
            return;
        }
        self.play_index(next as usize);
    }

    fn spawn_cover_load(&self, url: String) {
        let client = self.client.clone();
        let tx = self.cover_tx.clone();
        thread::Builder::new()
            .name("cover".into())
            .spawn(move || match load_cover_image(&client, &url) {
                Ok(image) => {
                    let _ = tx.send(CoverMsg::Loaded { url, image });
                }
                Err(_) => {
                    let _ = tx.send(CoverMsg::Failed { url });
                }
            })
            .ok();
    }

    fn cover_texture(&self, url: &str) -> Option<&egui::TextureHandle> {
        match self.covers.get(url) {
            Some(CoverState::Ready(tex)) => Some(tex),
            _ => None,
        }
    }

    // ---------------------------------------------------------- потоки событий

    fn pump_events(&mut self) {
        let mut ended_or_failed: Option<Event> = None;
        while let Ok(ev) = self.engine.events.try_recv() {
            match ev {
                Event::Started { index } => {
                    self.current_index = Some(index);
                    self.playing = true;
                    self.position = 0.0;
                    self.duration = self
                        .tracks
                        .get(index)
                        .and_then(|t| t.duration)
                        .unwrap_or(0.0);
                }
                Event::Progress {
                    index,
                    seconds,
                    bytes_written,
                    bytes_total,
                    download_done,
                } => {
                    if self.current_index == Some(index) {
                        self.position = seconds;
                        if download_done {
                            self.status.clear();
                        } else {
                            let written_mb = bytes_written as f64 / 1_000_000.0;
                            self.status = match bytes_total {
                                Some(total) => format!(
                                    "Загрузка: {written_mb:.1} / {:.1} МБ",
                                    total as f64 / 1_000_000.0
                                ),
                                None => format!("Загрузка: {written_mb:.1} МБ"),
                            };
                        }
                    }
                }
                // Ended/Failed обрабатываем после цикла: advance() мутирует список
                ev @ (Event::Ended { .. } | Event::Failed { .. }) => {
                    ended_or_failed = Some(ev);
                }
            }
        }

        if let Some(ev) = ended_or_failed {
            match ev {
                Event::Ended { index } => {
                    if self.current_index == Some(index) {
                        self.advance(1);
                    }
                }
                Event::Failed { index, message } => {
                    if self.current_index == Some(index) || index == usize::MAX {
                        self.error = Some(format!("Ошибка воспроизведения: {message}"));
                        self.playing = false;
                        self.status.clear();
                    }
                }
                _ => {}
            }
        }
    }

    fn pump_search(&mut self) {
        let mut result: Option<Result<Vec<TrackDto>, String>> = None;
        while let Ok(r) = self.search_rx.try_recv() {
            result = Some(r);
        }
        if let Some(r) = result {
            self.searching = false;
            match r {
                Ok(tracks) => {
                    if tracks.is_empty() {
                        self.status = "Ничего не найдено".to_string();
                    } else {
                        self.status = format!("Найдено треков: {}", tracks.len());
                    }
                    self.tracks = tracks;
                }
                Err(e) => {
                    self.error = Some(format!("Поиск не удался: {e}"));
                }
            }
        }
    }

    fn pump_covers(&mut self, ctx: &egui::Context) {
        while let Ok(msg) = self.cover_rx.try_recv() {
            match msg {
                CoverMsg::Loaded { url, image } => {
                    let tex = ctx.load_texture(&url, image, egui::TextureOptions::LINEAR);
                    self.covers.insert(url, CoverState::Ready(tex));
                }
                CoverMsg::Failed { url } => {
                    self.covers.insert(url, CoverState::Failed);
                }
            }
        }
    }

    // ---------------------------------------------------------- панели

    fn backend_row(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.label("Backend:");
            let resp = ui.add(
                egui::TextEdit::singleline(&mut self.backend_buf)
                    .hint_text("http://… или https://….onrender.com")
                    .desired_width(ui.available_width() - 64.0),
            );
            let submit = (resp.lost_focus()
                && ui.input(|i| i.key_pressed(egui::Key::Enter)))
                || ui.button("ОК").clicked();
            if submit {
                let new_url = self
                    .backend_buf
                    .trim()
                    .trim_end_matches('/')
                    .to_string();
                if !new_url.is_empty() && new_url != self.client.base_url() {
                    self.client = Arc::new(BackendClient::new(&new_url));
                    self.status = format!("Backend: {new_url}");
                    self.error = None;
                }
            }
        });
    }

    fn search_row(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            let resp = ui.add(
                egui::TextEdit::singleline(&mut self.search_buf)
                    .hint_text("Название трека или исполнитель…")
                    .desired_width(ui.available_width() - 110.0),
            );
            let submit = (resp.lost_focus()
                && ui.input(|i| i.key_pressed(egui::Key::Enter)))
                || ui.button("Найти").clicked();
            if submit {
                self.start_search();
            }
        });
    }

    fn track_list(&mut self, ui: &mut egui::Ui) {
        // каких обложек не хватает — запускаем загрузку (мутация до чтения списка)
        let wanted: Vec<String> = self
            .tracks
            .iter()
            .filter_map(|t| t.thumbnail_url.clone())
            .take(60)
            .collect();
        let mut to_spawn: Vec<String> = Vec::new();
        for url in &wanted {
            if !self.covers.contains_key(url) {
                self.covers.insert(url.clone(), CoverState::Loading);
                to_spawn.push(url.clone());
            }
        }
        for url in to_spawn {
            self.spawn_cover_load(url);
        }

        let mut clicked: Option<usize> = None;

        egui::ScrollArea::vertical()
            .auto_shrink(false)
            .show(ui, |ui| {
                if self.tracks.is_empty() {
                    ui.vertical_centered(|ui| {
                        ui.add_space(48.0);
                        ui.weak("Введите запрос выше, чтобы найти музыку");
                    });
                    return;
                }
                for (idx, track) in self.tracks.iter().enumerate() {
                    let selected = self.current_index == Some(idx);
                    let title = track.title.clone();
                    let artist = track.artist.clone();
                    let dur = track.duration.unwrap_or(0.0);
                    let cover_url = track.thumbnail_url.clone();

                    let fill = if selected {
                        ui.visuals().selection.bg_fill
                    } else {
                        egui::Color32::TRANSPARENT
                    };

                    let resp = egui::Frame::none()
                        .fill(fill)
                        .inner_margin(6.0)
                        .show(ui, |ui| {
                            ui.horizontal(|ui| {
                                if let Some(url) = cover_url.as_deref() {
                                    if let Some(tex) = self.cover_texture(url) {
                                        ui.add(
                                            egui::Image::new(tex)
                                                .max_size(egui::vec2(44.0, 44.0)),
                                        );
                                    } else {
                                        ui.add_sized(
                                            [44.0, 44.0],
                                            egui::Label::new(
                                                egui::RichText::new(" ").weak(),
                                            ),
                                        );
                                    }
                                }
                                ui.vertical(|ui| {
                                    ui.label(egui::RichText::new(&title).strong().size(14.0));
                                    ui.label(
                                        egui::RichText::new(&artist).weak().size(12.0),
                                    );
                                });
                                ui.with_layout(
                                    egui::Layout::right_to_left(egui::Align::Center),
                                    |ui| {
                                        ui.label(
                                            egui::RichText::new(fmt_time(dur))
                                                .weak()
                                                .size(12.0),
                                        );
                                    },
                                );
                            });
                        })
                        .response
                        .interact(egui::Sense::click());

                    if resp.clicked() {
                        clicked = Some(idx);
                    }
                    ui.add_space(2.0);
                }
            });

        if let Some(idx) = clicked {
            self.play_index(idx);
        }
    }

    fn controls_panel(&mut self, ui: &mut egui::Ui) {
        ui.add_space(6.0);

        if let Some(err) = self.error.clone() {
            ui.colored_label(egui::Color32::from_rgb(0xE5, 0x6C, 0x60), err);
        }
        if !self.status.is_empty() {
            ui.weak(&self.status);
        }
        ui.separator();

        // текущий трек с большой обложкой
        let current = self.current_index.and_then(|i| self.tracks.get(i));
        if let Some(track) = current {
            let title = track.title.clone();
            let artist = track.artist.clone();
            let cover = track.thumbnail_url.clone();
            ui.horizontal(|ui| {
                if let Some(url) = cover.as_deref() {
                    if let Some(tex) = self.cover_texture(url) {
                        ui.add(
                            egui::Image::new(tex).max_size(egui::vec2(56.0, 56.0)),
                        );
                    }
                }
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new(&title).strong());
                    ui.label(egui::RichText::new(&artist).weak());
                });
            });
        }
        ui.add_space(4.0);

        // слайдер позиции (seek по отпусканию мыши)
        let dur = self.duration.max(0.1) as f32;
        let mut pos_value = (self.position as f32).clamp(0.0, dur);
        let slider_resp = ui.add(
            egui::Slider::new(&mut pos_value, 0.0..=dur).show_value(false),
        );
        if slider_resp.drag_stopped() {
            self.engine.command(Command::Seek(pos_value as f64));
        }

        ui.horizontal(|ui| {
            ui.label(fmt_time(self.position));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.label(fmt_time(self.duration));
            });
        });
        ui.add_space(4.0);

        ui.horizontal(|ui| {
            if ui.button("Пред.").clicked() {
                self.advance(-1);
            }
            let pause_label = if self.playing { "Пауза" } else { "Продолжить" };
            if ui.button(pause_label).clicked() {
                self.engine.command(Command::Toggle);
                self.playing = !self.playing;
            }
            if ui.button("След.").clicked() {
                self.advance(1);
            }
            ui.separator();
            ui.label("Громкость");
            let vol_resp = ui.add(
                egui::Slider::new(&mut self.volume, 0.0..=1.0).show_value(false),
            );
            if vol_resp.changed() {
                self.engine.command(Command::SetVolume(self.volume));
            }
        });
    }
}

impl eframe::App for MusicApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.pump_events();
        self.pump_covers(ctx);
        self.pump_search();

        // периодическая перерисовка: ход загрузки и позиция трека
        ctx.request_repaint_after(Duration::from_millis(300));

        egui::TopBottomPanel::top("top_bar").show(ctx, |ui| {
            ui.add_space(4.0);
            self.backend_row(ui);
            ui.add_space(4.0);
            self.search_row(ui);
            ui.add_space(4.0);
        });

        egui::TopBottomPanel::bottom("controls").show(ctx, |ui| {
            self.controls_panel(ui);
            ui.add_space(6.0);
        });

        egui::CentralPanel::default().show(ctx, |ui| {
            self.track_list(ui);
        });
    }
}

/// Обложка из сети -> egui::ColorImage (текстуру создаём уже в UI-потоке).
fn load_cover_image(
    client: &BackendClient,
    url: &str,
) -> Result<egui::ColorImage, String> {
    let bytes = client.fetch_bytes(url, Duration::from_secs(20))?;
    let img = image::load_from_memory(&bytes).map_err(|e| e.to_string())?;
    // уменьшаем до 256px по большей стороне — экономия памяти текстур
    let img = if img.width().max(img.height()) > 256 {
        img.resize(256, 256, image::imageops::FilterType::Triangle)
    } else {
        img
    };
    let rgba = img.to_rgba8();
    let (width, height) = rgba.dimensions();
    let raw = rgba.into_raw();
    let pixels: Vec<egui::Color32> = raw
        .chunks_exact(4)
        .map(|c| egui::Color32::from_rgba_unmultiplied(c[0], c[1], c[2], c[3]))
        .collect();
    Ok(egui::ColorImage {
        size: [width as usize, height as usize],
        pixels,
    })
}

fn fmt_time(seconds: f64) -> String {
    if !seconds.is_finite() || seconds <= 0.0 {
        return "--:--".to_string();
    }
    let total = seconds as u64;
    let h = total / 3600;
    let m = (total % 3600) / 60;
    let s = total % 60;
    if h > 0 {
        format!("{h}:{m:02}:{s:02}")
    } else {
        format!("{m:02}:{s:02}")
    }
}
