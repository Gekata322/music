//  api.rs
//  Клиент backend'а: тот же сервер, к которому подключается iOS-приложение
//  (/search, /play/{id}, обложки). Все запросы блокирующие — вызываются
//  из фоновых потоков, UI не блокируется.

use serde::Deserialize;
use std::io::Read;
use std::time::Duration;

const MAX_BODY: u64 = 64 * 1024 * 1024;

/// Трек из выдачи /search. Имена JSON-полей совпадают с backend'ом
/// (videoId, title, artist, duration, thumbnailURL).
#[derive(Debug, Clone, Deserialize)]
pub struct TrackDto {
    #[serde(rename = "videoId", default)]
    pub video_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub artist: String,
    #[serde(default)]
    pub duration: Option<f64>,
    #[serde(rename = "thumbnailURL", default)]
    pub thumbnail_url: Option<String>,
}

#[derive(Debug, Deserialize)]
struct SearchResponse {
    #[serde(default)]
    results: Vec<TrackDto>,
}

pub struct BackendClient {
    base_url: String,
    agent: ureq::Agent,
}

impl BackendClient {
    pub fn new(base_url: &str) -> Self {
        Self {
            base_url: base_url.trim().trim_end_matches('/').to_string(),
            agent: ureq::AgentBuilder::new()
                .timeout_connect(Duration::from_secs(15))
                .timeout_read(Duration::from_secs(30))
                .user_agent("music-desktop/0.1")
                .build(),
        }
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    fn error_text(e: ureq::Error) -> String {
        match e {
            ureq::Error::Status(code, resp) => {
                let body = resp.into_string().unwrap_or_default();
                let short: String = body.chars().take(220).collect();
                if short.trim().is_empty() {
                    format!("HTTP {code}")
                } else {
                    format!("HTTP {code}: {short}")
                }
            }
            other => other.to_string(),
        }
    }

    /// GET /search?q=...&limit=...
    pub fn search(&self, query: &str, limit: u32) -> Result<Vec<TrackDto>, String> {
        let resp = self
            .agent
            .get(&format!("{}/search", self.base_url))
            .query("q", query)
            .query("limit", &limit.to_string())
            .timeout(Duration::from_secs(60))
            .call()
            .map_err(Self::error_text)?;
        let text = resp
            .into_string()
            .map_err(|e| format!("Не удалось прочитать ответ поиска: {e}"))?;
        let parsed: SearchResponse =
            serde_json::from_str(&text).map_err(|e| format!("Некорректный JSON: {e}"))?;
        Ok(parsed.results)
    }

    /// URL аудиопотока — тот же /play/{id}, что использует AVPlayer на iOS.
    pub fn play_url(&self, video_id: &str) -> String {
        format!("{}/play/{}", self.base_url, video_id)
    }

    /// Открывает потоковое чтение URL.
    /// Возвращает (content-length, content-type, читатель).
    pub fn open_stream(
        &self,
        url: &str,
    ) -> Result<(Option<u64>, String, Box<dyn Read + Send>), String> {
        let resp = self.agent.get(url).call().map_err(Self::error_text)?;
        let len = resp
            .header("content-length")
            .and_then(|v| v.parse::<u64>().ok());
        let ctype = resp
            .header("content-type")
            .unwrap_or("application/octet-stream")
            .to_string();
        let reader: Box<dyn Read + Send> = Box::new(resp.into_reader());
        Ok((len, ctype, reader))
    }

    /// Скачивает URL целиком в память (обложки).
    pub fn fetch_bytes(&self, url: &str, timeout: Duration) -> Result<Vec<u8>, String> {
        let resp = self
            .agent
            .get(url)
            .timeout(timeout)
            .call()
            .map_err(Self::error_text)?;
        let mut buf = Vec::new();
        resp.into_reader()
            .take(MAX_BODY)
            .read_to_end(&mut buf)
            .map_err(|e| format!("Скачивание: {e}"))?;
        Ok(buf)
    }
}
