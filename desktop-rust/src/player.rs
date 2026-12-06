//  player.rs
//  Аудио-движок десктопного плеера: скачивание потока backend'а в temp-файл
//  (с прозрачной поддержкой HLS: m3u8-плейлист разворачивается в сегменты),
//  декодирование symphonia и вывод через rodio.
//
//  Схема работы:
//    UI (app.rs) шлёт Command в движок и читает Event из очереди.
//    Движок (отдельный поток): на Play запускает поток скачивания, открывает
//    декодер — чтение temp-файла блокируется, пока данные не докачаются,
//    поэтому трек начинает играть ещё до полной загрузки. Дальше rodio Sink
//    играет, а поток-наблюдатель шлёт в UI Progress / Ended / Failed.

use std::collections::VecDeque;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use rodio::{Sink, Source};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, FormatReader, SeekMode, SeekTo};
use symphonia::core::io::{MediaSource, MediaSourceStream, MediaSourceStreamOptions};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

use crate::api::BackendClient;

fn lock_or_recover<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

// ---------------------------------------------------------------- Состояние скачивания

#[derive(Default)]
struct DownloadInner {
    written: u64,
    content_len: Option<u64>,
    done: bool,
    error: Option<String>,
}

/// Общее состояние скачивания: его читают поток загрузки, блокирующий
/// источник данных декодера и наблюдатель.
#[derive(Default)]
struct DownloadState {
    inner: Mutex<DownloadInner>,
}

impl DownloadState {
    fn new() -> Self {
        Self::default()
    }

    fn snapshot(&self) -> (u64, Option<u64>, bool, Option<String>) {
        let g = lock_or_recover(&self.inner);
        (g.written, g.content_len, g.done, g.error.clone())
    }

    fn set_len(&self, len: Option<u64>) {
        let mut g = lock_or_recover(&self.inner);
        g.content_len = len;
    }

    fn add_written(&self, n: u64) {
        let mut g = lock_or_recover(&self.inner);
        g.written += n;
    }

    fn finish(&self, error: Option<String>) {
        let mut g = lock_or_recover(&self.inner);
        g.done = true;
        if error.is_some() {
            g.error = error;
        }
    }

    /// Ждёт финальный размер файла (до конца скачивания). Нужен symphonia,
    /// когда она ищет от конца файла (moov-атом MP4).
    fn wait_final_len(&self, timeout_ms: u64) -> u64 {
        let deadline = std::time::Instant::now() + Duration::from_millis(timeout_ms);
        loop {
            let (written, _len, done, _err) = self.snapshot();
            if done || std::time::Instant::now() >= deadline {
                return written;
            }
            thread::sleep(Duration::from_millis(50));
        }
    }
}

// -------------------------------------------------- Источник данных для декодера

/// Read+Seek поверх temp-файла, который параллельно докачивается.
/// Чтение за пределами скачанного БЛОКИРУЕТСЯ, пока данные не появятся —
/// декодер стартует сразу, воспроизведение идёт «на обгон» загрузке.
struct AudioFileSource {
    file: File,
    pos: u64,
    state: Arc<DownloadState>,
}

impl Read for AudioFileSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut waited_ms: u64 = 0;
        loop {
            let (written, _len, done, error) = self.state.snapshot();
            if self.pos < written {
                self.file.seek(SeekFrom::Start(self.pos))?;
                let want = ((buf.len() as u64).min(written - self.pos)) as usize;
                let n = self.file.read(&mut buf[..want])?;
                if n == 0 {
                    return Ok(0);
                }
                self.pos += n as u64;
                return Ok(n);
            }
            if let Some(err) = error {
                // скачивание упало и новых данных уже не будет
                return Err(io::Error::new(io::ErrorKind::Other, err));
            }
            if done {
                return Ok(0); // честный конец потока
            }
            if waited_ms >= 60_000 {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "данные не поступают 60 секунд",
                ));
            }
            thread::sleep(Duration::from_millis(60));
            waited_ms += 60;
        }
    }
}

impl Seek for AudioFileSource {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        let target: i128 = match pos {
            SeekFrom::Start(n) => n as i128,
            SeekFrom::Current(d) => self.pos as i128 + d as i128,
            SeekFrom::End(d) => {
                let final_len = self.state.wait_final_len(30_000) as i128;
                final_len + d as i128
            }
        };
        self.pos = if target < 0 { 0 } else { target as u64 };
        Ok(self.pos)
    }
}

impl MediaSource for AudioFileSource {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        self.state.snapshot().1
    }
}

// -------------------------------------------------- Декодирующий источник

#[derive(Clone, Copy)]
struct AudioMeta {
    pub channels: u16,
    pub sample_rate: u32,
}

/// Источник сэмплов f32 для rodio: декодирует пакеты symphonia по мере
/// вытягивания. Позиция воспроизведения считается по числу выданных сэмплов.
struct SymphoniaSource {
    format: Box<dyn FormatReader>,
    decoder: Box<dyn symphonia::core::codecs::Decoder>,
    track_id: u32,
    channels: u16,
    sample_rate: u32,
    pending: VecDeque<f32>,
    decode_errors: u32,
    samples_played: Arc<AtomicU64>,
    error_slot: Arc<Mutex<Option<String>>>,
    finished: bool,
}

impl SymphoniaSource {
    /// Открывает файл декодером; seek_seconds — если нужно начать с середины.
    fn open(
        path: &Path,
        state: Arc<DownloadState>,
        seek_seconds: Option<f64>,
        samples_played: Arc<AtomicU64>,
        error_slot: Arc<Mutex<Option<String>>>,
    ) -> Result<(Self, AudioMeta), String> {
        let file = File::open(path)
            .map_err(|e| format!("Не удалось открыть временный файл: {e}"))?;
        let source: Box<dyn MediaSource> = Box::new(AudioFileSource { file, pos: 0, state });
        let mss = MediaSourceStream::new(source, MediaSourceStreamOptions::default());

        let probed = symphonia::default::get_probe()
            .format(
                &Hint::new(),
                mss,
                &FormatOptions::default(),
                &MetadataOptions::default(),
            )
            .map_err(|e| format!("Не удалось распознать аудиоформат: {e}"))?;

        let mut format = probed.format;
        let (decoder, track_id, channels, sample_rate) = {
            let track = format
                .tracks()
                .iter()
                .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
                .ok_or("В потоке нет аудиодорожки")?;
            let decoder = symphonia::default::get_codecs()
                .make(&track.codec_params, &DecoderOptions::default())
                .map_err(|e| format!("Не удалось создать декодер: {e}"))?;
            let channels = track
                .codec_params
                .channels
                .map(|c| c.count() as u16)
                .unwrap_or(2)
                .max(1);
            (
                decoder,
                track.id,
                channels,
                track.codec_params.sample_rate.unwrap_or(44_100),
            )
        };

        if let Some(sec) = seek_seconds {
            if sec > 0.05 {
                let target = Time::from(Duration::from_secs_f64(sec));
                let _ = format.seek(
                    SeekMode::Accurate,
                    SeekTo::Time {
                        time: target,
                        track_id: Some(track_id),
                    },
                );
            }
        }

        Ok((
            Self {
                format,
                decoder,
                track_id,
                channels,
                sample_rate,
                pending: VecDeque::new(),
                decode_errors: 0,
                samples_played,
                error_slot,
                finished: false,
            },
            AudioMeta { channels, sample_rate },
        ))
    }

    fn report_error(&mut self, msg: &str) {
        if let Ok(mut slot) = self.error_slot.lock() {
            if slot.is_none() {
                *slot = Some(msg.to_string());
            }
        }
    }

    fn refill(&mut self) -> Result<bool, String> {
        loop {
            let packet = match self.format.next_packet() {
                Ok(p) => p,
                Err(SymphoniaError::IoError(e)) => {
                    if e.kind() == io::ErrorKind::UnexpectedEof {
                        return Ok(false);
                    }
                    let msg = format!("Чтение потока: {e}");
                    self.report_error(&msg);
                    return Err(msg);
                }
                Err(SymphoniaError::ResetRequired) => return Ok(false),
                Err(e) => {
                    let msg = format!("Формат потока: {e}");
                    self.report_error(&msg);
                    return Err(msg);
                }
            };

            if packet.track_id() != self.track_id {
                continue;
            }

            let decoded = match self.decoder.decode(&packet) {
                Ok(d) => d,
                Err(SymphoniaError::DecodeError(_)) | Err(SymphoniaError::Unsupported(_)) => {
                    // одиночный битый пакет пропускаем
                    self.decode_errors += 1;
                    if self.decode_errors > 256 {
                        let msg = "Слишком много повреждённых пакетов в потоке".to_string();
                        self.report_error(&msg);
                        return Err(msg);
                    }
                    continue;
                }
                Err(SymphoniaError::IoError(e)) => {
                    let msg = format!("Чтение потока: {e}");
                    self.report_error(&msg);
                    return Err(msg);
                }
                Err(e) => {
                    let msg = format!("Декодирование: {e}");
                    self.report_error(&msg);
                    return Err(msg);
                }
            };

            let mut sample_buf =
                SampleBuffer::<f32>::new(decoded.capacity() as u64, *decoded.spec());
            sample_buf.copy_interleaved_ref(decoded);
            self.pending.extend(sample_buf.samples().iter().copied());

            if !self.pending.is_empty() {
                return Ok(true);
            }
        }
    }
}

impl Iterator for SymphoniaSource {
    type Item = f32;

    fn next(&mut self) -> Option<f32> {
        if self.pending.is_empty() && !self.finished {
            match self.refill() {
                Ok(true) => {}
                _ => self.finished = true,
            }
        }
        let sample = self.pending.pop_front()?;
        self.samples_played.fetch_add(1, Ordering::Relaxed);
        Some(sample)
    }
}

impl Source for SymphoniaSource {
    // rodio 0.17 вызывает с &self; очередь SourcesQueueOutput корректно
    // переживает None (fallback на size_hint и THRESHOLD) — без refill.
    fn current_frame_len(&self) -> Option<usize> {
        let len = self.pending.len();
        if len == 0 {
            None
        } else {
            Some(len / self.channels as usize)
        }
    }

    fn channels(&self) -> u16 {
        self.channels
    }

    fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    fn total_duration(&self) -> Option<Duration> {
        None
    }
}

// -------------------------------------------------- Команды и события

pub enum Command {
    Play {
        client: Arc<BackendClient>,
        url: String,
        index: usize,
    },
    Toggle,
    Pause,
    Resume,
    SetVolume(f32),
    Seek(f64),
    Stop,
}

pub enum Event {
    Started { index: usize },
    Progress {
        index: usize,
        seconds: f64,
        bytes_written: u64,
        bytes_total: Option<u64>,
        download_done: bool,
    },
    Ended { index: usize },
    Failed { index: usize, message: String },
}

// -------------------------------------------------- Скачивание

fn spawn_download(
    client: Arc<BackendClient>,
    url: String,
    path: PathBuf,
    state: Arc<DownloadState>,
) {
    thread::Builder::new()
        .name("audio-download".into())
        .spawn(move || {
            let result = download_stream(&client, &url, &path, &state);
            match result {
                Ok(()) => state.finish(None),
                Err(e) => state.finish(Some(e)),
            }
        })
        .ok();
}

fn download_stream(
    client: &BackendClient,
    url: &str,
    path: &Path,
    state: &DownloadState,
) -> Result<(), String> {
    let (len, ctype, mut reader) = client.open_stream(url)?;
    let is_hls_playlist = ctype.to_ascii_lowercase().contains("mpegurl");
    if !is_hls_playlist {
        state.set_len(len);
    }

    let mut file = File::create(path).map_err(|e| format!("Временный файл: {e}"))?;

    if !is_hls_playlist {
        copy_to_file(&mut reader, &mut file, state)?;
        return Ok(());
    }

    // ----- HLS: backend вернул переписанный m3u8; сегменты лежат на CDN.
    // Скачиваем их последовательно и склеиваем в один файл — получится
    // непрерывный MP3/ADTS-поток, который symphonia декодирует сама.
    let mut text = String::new();
    reader
        .read_to_string(&mut text)
        .map_err(|e| format!("Плейлист: {e}"))?;
    drop(reader);

    let base = url.to_string();
    let mut queue: VecDeque<String> = parse_m3u8(&text).into_iter().collect();
    let mut segments_left: usize = 200;
    while let Some(seg) = queue.pop_front() {
        if segments_left == 0 {
            return Err("Слишком много сегментов HLS".to_string());
        }
        segments_left -= 1;
        let abs = absolutize(&seg, &base);
        let (_seg_len, seg_ctype, mut seg_reader) = client.open_stream(&abs)?;
        if seg_ctype.to_ascii_lowercase().contains("mpegurl") {
            // вложенный плейлист (master) — разворачиваем
            let mut inner = String::new();
            seg_reader
                .read_to_string(&mut inner)
                .map_err(|e| format!("Плейлист: {e}"))?;
            for line in parse_m3u8(&inner) {
                queue.push_front(absolutize(&line, &abs));
            }
            continue;
        }
        copy_to_file(&mut seg_reader, &mut file, state)?;
    }
    Ok(())
}

fn copy_to_file(
    reader: &mut dyn Read,
    file: &mut File,
    state: &DownloadState,
) -> Result<(), String> {
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("Скачивание: {e}"))?;
        if n == 0 {
            return Ok(());
        }
        file.write_all(&buf[..n])
            .map_err(|e| format!("Запись в temp: {e}"))?;
        state.add_written(n as u64);
    }
}

fn parse_m3u8(text: &str) -> Vec<String> {
    text.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(String::from)
        .collect()
}

fn absolutize(link: &str, base: &str) -> String {
    if link.starts_with("http://") || link.starts_with("https://") {
        return link.to_string();
    }
    match base.rfind('/') {
        Some(idx) => format!("{}{}", &base[..idx + 1], link),
        None => link.to_string(),
    }
}

// -------------------------------------------------- Движок

struct Active {
    sink: Arc<Mutex<Sink>>,
    index: usize,
    samples: Arc<AtomicU64>,
    error_slot: Arc<Mutex<Option<String>>>,
    path: PathBuf,
    state: Arc<DownloadState>,
    paused: bool,
}

impl Active {
    fn toggle(&mut self) {
        let sink = lock_or_recover(&self.sink);
        if self.paused {
            sink.play();
        } else {
            sink.pause();
        }
        self.paused = !self.paused;
    }

    fn pause(&mut self) {
        if !self.paused {
            lock_or_recover(&self.sink).pause();
            self.paused = true;
        }
    }

    fn resume(&mut self) {
        if self.paused {
            lock_or_recover(&self.sink).play();
            self.paused = false;
        }
    }

    fn set_volume(&self, volume: f32) {
        lock_or_recover(&self.sink).set_volume(volume);
    }

    fn shutdown(self) {
        lock_or_recover(&self.sink).stop();
        drop(self.sink);
        // даём rodio время отпустить дескриптор файла, затем чистим temp
        thread::sleep(Duration::from_millis(150));
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Фасад над потоком-движком: UI шлёт команды и читает события.
pub struct PlayerEngine {
    cmd_tx: Sender<Command>,
    pub events: Receiver<Event>,
}

impl PlayerEngine {
    pub fn new() -> Self {
        let (cmd_tx, cmd_rx) = std::sync::mpsc::channel();
        let (ev_tx, ev_rx) = std::sync::mpsc::channel();
        thread::Builder::new()
            .name("audio-engine".into())
            .spawn(move || engine_loop(cmd_rx, ev_tx))
            .expect("не удалось запустить поток аудио-движка");
        Self {
            cmd_tx,
            events: ev_rx,
        }
    }

    pub fn command(&self, cmd: Command) {
        let _ = self.cmd_tx.send(cmd);
    }
}

fn engine_loop(cmd_rx: Receiver<Command>, ev_tx: Sender<Event>) {
    let (_stream, handle) = match rodio::OutputStream::try_default() {
        Ok(v) => v,
        Err(e) => {
            let _ = ev_tx.send(Event::Failed {
                index: usize::MAX,
                message: format!("Аудиоустройство недоступно: {e}"),
            });
            for cmd in cmd_rx {
                if let Command::Play { index, .. } = cmd {
                    let _ = ev_tx.send(Event::Failed {
                        index,
                        message: "нет доступного аудиоустройства".to_string(),
                    });
                }
            }
            return;
        }
    };

    let mut active: Option<Active> = None;
    let mut volume: f32 = 0.8;

    for cmd in cmd_rx {
        match cmd {
            Command::Play { client, url, index } => {
                if let Some(old) = active.take() {
                    old.shutdown();
                }
                match start_track(&handle, client, &url, index, volume, &ev_tx) {
                    Ok(a) => active = Some(a),
                    Err(e) => {
                        let _ = ev_tx.send(Event::Failed { index, message: e });
                    }
                }
            }
            Command::Toggle => {
                if let Some(a) = &mut active {
                    a.toggle();
                }
            }
            Command::Pause => {
                if let Some(a) = &mut active {
                    a.pause();
                }
            }
            Command::Resume => {
                if let Some(a) = &mut active {
                    a.resume();
                }
            }
            Command::SetVolume(v) => {
                volume = v.clamp(0.0, 1.0);
                if let Some(a) = &active {
                    a.set_volume(volume);
                }
            }
            Command::Seek(seconds) => {
                if let Some(a) = &mut active {
                    match seek_active(&handle, a, seconds, volume) {
                        Ok(rebuilt) => {
                            *a = rebuilt;
                        }
                        Err(e) => {
                            let _ = ev_tx.send(Event::Failed { index: a.index, message: e });
                        }
                    }
                }
            }
            Command::Stop => {
                if let Some(old) = active.take() {
                    old.shutdown();
                }
            }
        }
    }
}

fn start_track(
    handle: &rodio::OutputStreamHandle,
    client: Arc<BackendClient>,
    url: &str,
    index: usize,
    volume: f32,
    ev_tx: &Sender<Event>,
) -> Result<Active, String> {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let path = std::env::temp_dir().join(format!("music_desktop_{index}_{stamp}.bin"));

    let state = Arc::new(DownloadState::new());
    spawn_download(client, url.to_string(), path.clone(), state.clone());

    let samples = Arc::new(AtomicU64::new(0));
    let error_slot = Arc::new(Mutex::new(None::<String>));

    // open может подождать первые килобайты данных — трек стартует сразу,
    // как только декодер распознал формат (до полной загрузки)
    let (source, meta) = SymphoniaSource::open(
        &path,
        state.clone(),
        None,
        samples.clone(),
        error_slot.clone(),
    )?;

    let sink = Sink::try_new(handle).map_err(|e| format!("Не удалось создать Sink: {e}"))?;
    sink.set_volume(volume);
    sink.append(source);
    sink.play();
    let sink = Arc::new(Mutex::new(sink));

    let _ = ev_tx.send(Event::Started { index });

    spawn_watcher(
        state.clone(),
        sink.clone(),
        samples.clone(),
        error_slot.clone(),
        meta,
        index,
        ev_tx.clone(),
    );

    Ok(Active {
        sink,
        index,
        samples,
        error_slot,
        path,
        state,
        paused: false,
    })
}

/// Перемотка: пересоздаём декодер на том же temp-файле с позиции seconds.
fn seek_active(
    handle: &rodio::OutputStreamHandle,
    a: &Active,
    seconds: f64,
    volume: f32,
) -> Result<Active, String> {
    let target = seconds.max(0.0);
    let (source, meta) = SymphoniaSource::open(
        &a.path,
        a.state.clone(),
        Some(target),
        a.samples.clone(),
        a.error_slot.clone(),
    )?;

    let new_sink = Sink::try_new(handle).map_err(|e| format!("Не удалось создать Sink: {e}"))?;
    new_sink.set_volume(volume);
    new_sink.append(source);
    if a.paused {
        new_sink.pause();
    }

    let samples_per_sec = meta.sample_rate as f64 * meta.channels as f64;
    a.samples
        .store((target * samples_per_sec) as u64, Ordering::Relaxed);

    // старый sink останавливаем ПОСЛЕ создания нового
    lock_or_recover(&a.sink).stop();

    Ok(Active {
        sink: Arc::new(Mutex::new(new_sink)),
        index: a.index,
        samples: a.samples.clone(),
        error_slot: a.error_slot.clone(),
        path: a.path.clone(),
        state: a.state.clone(),
        paused: a.paused,
    })
}

fn spawn_watcher(
    state: Arc<DownloadState>,
    sink: Arc<Mutex<Sink>>,
    samples: Arc<AtomicU64>,
    error_slot: Arc<Mutex<Option<String>>>,
    meta: AudioMeta,
    index: usize,
    ev_tx: Sender<Event>,
) {
    thread::Builder::new()
        .name("audio-watcher".into())
        .spawn(move || {
            let denom = (meta.sample_rate as f64 * meta.channels as f64).max(1.0);
            loop {
                thread::sleep(Duration::from_millis(300));
                let seconds = samples.load(Ordering::Relaxed) as f64 / denom;
                let (written, total, done, _err) = state.snapshot();
                let _ = ev_tx.send(Event::Progress {
                    index,
                    seconds,
                    bytes_written: written,
                    bytes_total: total,
                    download_done: done,
                });
                let is_empty = lock_or_recover(&sink).empty();
                if is_empty {
                    let decode_err = lock_or_recover(&error_slot).take();
                    let download_err = state.snapshot().3;
                    if let Some(e) = decode_err.or(download_err) {
                        let _ = ev_tx.send(Event::Failed { index, message: e });
                    } else {
                        let _ = ev_tx.send(Event::Ended { index });
                    }
                    return;
                }
            }
        })
        .ok();
}
