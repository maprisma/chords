//! YouTube audio download, pure Rust: our own minimal Innertube "player"
//! request (reqwest + rustls) with clients that need neither YouTube's player
//! JavaScript nor a PO token, then a bounded, HTTPS-only, ranged download of
//! the audio-only m4a/AAC stream into `dest_dir/audio.m4a`.
//!
//! Clients (state 2026-11-27, same as yt-dlp's JS-less defaults):
//! 1. `IOS_PRODUCER` (no visitor data needed),
//! 2. `VISIONOS` (needs a visitor-data id from the YouTube Music home page).
//!
//! Network goes only to youtube.com / music.youtube.com / *.googlevideo.com
//! over HTTPS (redirects to other hosts are refused).

use crate::decode::{DEFAULT_MAX_SECONDS, MAX_SECONDS};
use crate::fsutil;
use crate::protocol::{EResult, EngineError, ErrorCode, err};
use reqwest::Url;
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

pub const MAX_BYTES: u64 = 250 * 1024 * 1024;
/// Range size per request (players fetch ~1 MB pieces too).
const CHUNK: u64 = 1024 * 1024;
const API_TIMEOUT: Duration = Duration::from_secs(30);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const CHUNK_TIMEOUT: Duration = Duration::from_secs(60);
/// Largest API / home page answer we read.
const MAX_API_BYTES: usize = 8 * 1024 * 1024;
pub const AUDIO_FILE: &str = "audio.m4a";

/// Extract the 11-character video id from a YouTube watch / shorts /
/// youtu.be / embed / live URL. Only `https://` is accepted.
pub fn video_id(url: &str) -> EResult<String> {
    let u = Url::parse(url.trim())
        .map_err(|_| EngineError::new(ErrorCode::BadRequest, "not a valid URL"))?;
    if u.scheme() != "https" {
        return err(ErrorCode::BadRequest, "only https:// YouTube links are accepted");
    }
    let host = u.host_str().unwrap_or("").to_ascii_lowercase();
    let host = host.strip_prefix("www.").unwrap_or(&host);
    let segs: Vec<&str> = u.path_segments().map(|s| s.filter(|x| !x.is_empty()).collect()).unwrap_or_default();
    let id = match host {
        "youtu.be" => segs.first().map(|s| s.to_string()),
        "youtube.com" | "m.youtube.com" | "music.youtube.com" | "youtube-nocookie.com" => {
            match segs.first().copied() {
                Some("watch") => u.query_pairs().find(|(k, _)| k == "v").map(|(_, v)| v.into_owned()),
                Some("shorts") | Some("embed") | Some("live") | Some("v") => segs.get(1).map(|s| s.to_string()),
                _ => None,
            }
        }
        _ => return err(ErrorCode::BadRequest, "not a YouTube link"),
    };
    match id {
        Some(id)
            if id.len() == 11
                && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') =>
        {
            Ok(id)
        }
        _ => err(ErrorCode::BadRequest, "no video id in the YouTube link"),
    }
}

/// Hosts the engine may talk to.
pub fn allowed_url(u: &Url) -> bool {
    if u.scheme() != "https" {
        return false;
    }
    let h = u.host_str().unwrap_or("").to_ascii_lowercase();
    h == "youtube.com" || h.ends_with(".youtube.com") || h.ends_with(".googlevideo.com")
}

struct Client {
    name: &'static str,
    number: &'static str,
    version: &'static str,
    user_agent: &'static str,
    device_make: &'static str,
    device_model: &'static str,
    os_name: &'static str,
    os_version: &'static str,
    needs_visitor: bool,
}

const CLIENTS: [Client; 2] = [
    Client {
        name: "IOS_PRODUCER",
        number: "92",
        version: "0.147.945",
        user_agent: "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        device_make: "Apple",
        device_model: "iPhone16,2",
        os_name: "iPhone",
        os_version: "18.3.2.22D82",
        needs_visitor: false,
    },
    Client {
        name: "VISIONOS",
        number: "101",
        version: "1.02",
        user_agent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        device_make: "Apple",
        device_model: "RealityDevice17,1",
        os_name: "visionOS",
        os_version: "26.5.23O471",
        needs_visitor: true,
    },
];

/// One adaptive format from the player response.
#[derive(Clone, Debug, PartialEq)]
pub struct Fmt {
    pub itag: u64,
    pub url: Option<String>,
    pub mime: String,
    pub bitrate: u64,
    pub size: u64,
    pub default_track: bool,
    pub drm: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PlayerInfo {
    pub title: Option<String>,
    pub length: f64,
    pub live: bool,
    pub formats: Vec<Fmt>,
}

fn unavailable(m: impl Into<String>) -> EngineError {
    EngineError::new(ErrorCode::YoutubeUnavailable, m)
}

/// Parse an Innertube player response.
pub fn parse_player(v: &Value) -> EResult<PlayerInfo> {
    let ps = &v["playabilityStatus"];
    let status = ps["status"].as_str().unwrap_or("");
    if status != "OK" {
        let reason = ps["reason"].as_str().unwrap_or("no reason given");
        return Err(unavailable(format!("YouTube says {status}: {reason}")));
    }
    let vd = &v["videoDetails"];
    let length = vd["lengthSeconds"].as_str().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
    let live = vd["isLive"].as_bool().unwrap_or(false);
    let formats = v["streamingData"]["adaptiveFormats"]
        .as_array()
        .map(|a| {
            a.iter()
                .map(|f| Fmt {
                    itag: f["itag"].as_u64().unwrap_or(0),
                    url: f["url"].as_str().map(str::to_string),
                    mime: f["mimeType"].as_str().unwrap_or("").to_string(),
                    bitrate: f["bitrate"].as_u64().unwrap_or(0),
                    size: f["contentLength"].as_str().and_then(|s| s.parse().ok()).unwrap_or(0),
                    default_track: f["audioTrack"]["audioIsDefault"].as_bool().unwrap_or(true),
                    drm: !f["drmFamilies"].is_null(),
                })
                .collect()
        })
        .unwrap_or_default();
    Ok(PlayerInfo { title: vd["title"].as_str().map(str::to_string), length, live, formats })
}

/// Best audio-only AAC/MP4 stream with a direct URL, no DRM, default track.
pub fn select_stream(formats: &[Fmt]) -> EResult<Fmt> {
    let usable: Vec<&Fmt> = formats
        .iter()
        // AAC only (mp4a): symphonia cannot decode ec-3 / ac-3 in MP4.
        .filter(|f| f.mime.starts_with("audio/mp4") && f.mime.contains("mp4a"))
        .filter(|f| f.url.is_some() && !f.drm && f.default_track)
        .collect();
    if usable.is_empty() {
        return Err(unavailable("no m4a/AAC audio stream offered"));
    }
    usable
        .iter()
        .filter(|f| f.size <= MAX_BYTES)
        .max_by_key(|f| f.bitrate)
        .map(|f| (*f).clone())
        .ok_or_else(|| EngineError::new(ErrorCode::TooLong, "audio is larger than 250 MB"))
}

pub struct Downloaded {
    pub path: PathBuf,
    pub title: Option<String>,
    /// True when an existing `audio.m4a` was reused (no network).
    pub reused: bool,
}

/// One YouTube video/stream candidate returned by [`search`].
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct SearchVideo {
    pub id: String,
    pub title: String,
    pub channel: String,
    pub duration_text: String,
    pub duration_seconds: u64,
    pub url: String,
}

fn parse_duration_text(s: &str) -> Option<u64> {
    let parts: Vec<u64> = s.trim().split(':').map(|p| p.parse::<u64>().ok()).collect::<Option<_>>()?;
    match parts.as_slice() {
        [m, sec] if *sec < 60 => m.checked_mul(60)?.checked_add(*sec),
        [h, m, sec] if *m < 60 && *sec < 60 => h.checked_mul(3600)?.checked_add(m * 60 + sec),
        _ => None,
    }
}

fn runs_text(v: &Value) -> String {
    if let Some(s) = v.get("simpleText").and_then(Value::as_str) {
        return s.trim().to_string();
    }
    v.get("runs")
        .and_then(Value::as_array)
        .map(|arr| arr.iter().filter_map(|r| r.get("text").and_then(Value::as_str)).collect::<String>())
        .unwrap_or_default()
        .trim()
        .to_string()
}

/// Extract verified, playable videos from an Innertube `/youtubei/v1/search` JSON payload.
/// Skips livestreams (no duration), Shorts (< 45 s), duplicates, and videos exceeding `max_seconds`.
pub fn parse_search_results(v: &Value, limit: usize, max_seconds: u64) -> Vec<SearchVideo> {
    fn walk(node: &Value, limit: usize, max_seconds: u64, seen: &mut HashSet<String>, out: &mut Vec<SearchVideo>) {
        if out.len() >= limit {
            return;
        }
        match node {
            Value::Object(map) => {
                if let Some(vr) = map.get("videoRenderer")
                    && let Some(id) = vr.get("videoId").and_then(Value::as_str)
                    && id.len() == 11
                    && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                    && !seen.contains(id)
                {
                    let title = vr.get("title").map(runs_text).unwrap_or_default();
                    let channel = vr
                        .get("ownerText")
                        .or_else(|| vr.get("longBylineText"))
                        .map(runs_text)
                        .unwrap_or_default();
                    let duration_text = vr.get("lengthText").map(runs_text).unwrap_or_default();
                    if !title.is_empty()
                        && let Some(secs) = parse_duration_text(&duration_text)
                        && secs >= 45
                        && secs <= max_seconds
                    {
                        seen.insert(id.to_string());
                        out.push(SearchVideo {
                            id: id.to_string(),
                            title,
                            channel,
                            duration_text,
                            duration_seconds: secs,
                            url: format!("https://www.youtube.com/watch?v={id}"),
                        });
                        if out.len() >= limit {
                            return;
                        }
                    }
                }
                for val in map.values() {
                    walk(val, limit, max_seconds, seen, out);
                    if out.len() >= limit {
                        return;
                    }
                }
            }
            Value::Array(arr) => {
                for val in arr {
                    walk(val, limit, max_seconds, seen, out);
                    if out.len() >= limit {
                        return;
                    }
                }
            }
            _ => {}
        }
    }
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    walk(v, limit.clamp(1, 12), max_seconds, &mut seen, &mut out);
    out
}

/// Search YouTube via Innertube HTTPS API (zero external tools) for importable videos/streams.
pub fn search(query: &str, limit: usize, max_seconds: f64) -> EResult<Vec<SearchVideo>> {
    let q = query.trim();
    if q.is_empty() {
        return err(ErrorCode::BadRequest, "search query must not be empty");
    }
    if q.chars().count() > 200 {
        return err(ErrorCode::BadRequest, "search query is too long");
    }
    let cap_secs = max_seconds.clamp(60.0, MAX_SECONDS) as u64;
    let limit = limit.clamp(1, 12);
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::new(ErrorCode::Internal, format!("runtime: {e}")))?;
    rt.block_on(async move {
        const SEARCH_UA: &str = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
        let http = http_client(SEARCH_UA)?;
        let body = json!({
            "context": {
                "client": {
                    "clientName": "WEB",
                    "clientVersion": "2.20261101.00.00",
                    "hl": "en",
                    "gl": "US",
                }
            },
            "query": q,
        });
        let resp = http
            .post("https://www.youtube.com/youtubei/v1/search?prettyPrint=false")
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .header(reqwest::header::ORIGIN, "https://www.youtube.com")
            .timeout(Duration::from_secs(15))
            .body(body.to_string())
            .send()
            .await
            .map_err(net_err)?;
        let status = resp.status().as_u16();
        if status != 200 {
            return Err(EngineError::new(ErrorCode::Network, format!("YouTube search HTTP {status}")));
        }
        let bytes = read_capped(resp, MAX_API_BYTES).await?;
        let v: Value = serde_json::from_slice(&bytes)
            .map_err(|e| EngineError::new(ErrorCode::Network, format!("YouTube search JSON: {e}")))?;
        Ok(parse_search_results(&v, limit, cap_secs))
    })
}

fn net_err(e: impl std::fmt::Display) -> EngineError {
    EngineError::new(ErrorCode::Network, format!("network error: {e}"))
}

/// Resolve when `cancel` becomes true.
async fn cancelled(cancel: &AtomicBool) {
    while !cancel.load(Ordering::Relaxed) {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Download the audio of a YouTube video to `dest_dir/audio.m4a` using
/// [`DEFAULT_MAX_SECONDS`] (30 minutes).
#[allow(dead_code)]
pub fn download(
    url: &str,
    dest_dir: &Path,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Downloaded> {
    download_with_limit(url, dest_dir, DEFAULT_MAX_SECONDS, cancel, progress)
}

/// Download the audio of a YouTube video to `dest_dir/audio.m4a` up to
/// `max_seconds` (clamped to [`MAX_SECONDS`]; reused when a regular file is
/// present). Blocking; runs its own small tokio runtime.
pub fn download_with_limit(
    url: &str,
    dest_dir: &Path,
    max_seconds: f64,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Downloaded> {
    let limit = max_seconds.clamp(60.0, MAX_SECONDS);
    let id = video_id(url)?;
    let dest_dir = &fsutil::clean_dir(dest_dir)?;
    fsutil::ensure_real_dir(dest_dir)?;
    let path = dest_dir.join(AUDIO_FILE);
    if fsutil::is_regular_nonempty(&path) {
        progress(1.0);
        return Ok(Downloaded { path, title: None, reused: true });
    }
    if cancel.load(Ordering::Relaxed) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| EngineError::new(ErrorCode::Internal, format!("runtime: {e}")))?;
    let mut temp: Option<PathBuf> = None;
    let r = rt.block_on(async {
        tokio::select! {
            r = fetch(&id, &path, limit, cancel, progress, &mut temp) => r,
            _ = cancelled(cancel) => err(ErrorCode::Cancelled, "cancelled"),
        }
    });
    if r.is_err()
        && let Some(t) = temp
    {
        fsutil::discard(&t);
    }
    // Do not wait for a hanging DNS lookup after a cancel.
    rt.shutdown_background();
    r
}

fn http_client(user_agent: &str) -> EResult<reqwest::Client> {
    reqwest::Client::builder()
        .user_agent(user_agent)
        .https_only(true)
        .connect_timeout(CONNECT_TIMEOUT)
        .timeout(CHUNK_TIMEOUT)
        .redirect(reqwest::redirect::Policy::custom(|a| {
            if a.previous().len() >= 5 {
                a.error("too many redirects")
            } else if allowed_url(a.url()) {
                a.follow()
            } else {
                a.stop()
            }
        }))
        .build()
        .map_err(net_err)
}

/// Read a response body, at most `cap` bytes.
async fn read_capped(mut resp: reqwest::Response, cap: usize) -> EResult<Vec<u8>> {
    let mut out = Vec::new();
    while let Some(c) = resp.chunk().await.map_err(net_err)? {
        if out.len() + c.len() > cap {
            return err(ErrorCode::Network, "answer too large");
        }
        out.extend_from_slice(&c);
    }
    Ok(out)
}

/// Visitor-data id from the YouTube Music home page.
async fn visitor_data(http: &reqwest::Client) -> EResult<String> {
    let resp = http
        .get("https://music.youtube.com/")
        .header(reqwest::header::COOKIE, "SOCS=CAISAiAD")
        .timeout(API_TIMEOUT)
        .send()
        .await
        .map_err(net_err)?;
    for c in resp.headers().get_all(reqwest::header::SET_COOKIE) {
        if let Some(v) = c.to_str().ok().and_then(|c| c.strip_prefix("__Secure-YEC="))
            && let Some(v) = v.split(';').next().filter(|v| valid_visitor(v))
        {
            return Ok(v.to_string());
        }
    }
    // A refused redirect (another host) or an error page is no home page.
    if !resp.status().is_success() {
        return Err(unavailable(format!("YouTube Music home page: HTTP {}", resp.status().as_u16())));
    }
    let html = read_capped(resp, MAX_API_BYTES).await?;
    find_visitor_data(&String::from_utf8_lossy(&html)).ok_or_else(|| unavailable("no visitor data on the YouTube page"))
}

fn valid_visitor(v: &str) -> bool {
    !v.is_empty() && v.len() < 200 && v.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-%=".contains(&b))
}

pub fn find_visitor_data(html: &str) -> Option<String> {
    let key = "\"visitorData\":\"";
    let i = html.find(key)? + key.len();
    let end = html[i..].find('"')? + i;
    let v = &html[i..end];
    valid_visitor(v).then(|| v.to_string())
}

/// A refused player request (4xx) lets the next client try; 5xx is a
/// network problem.
pub fn player_status_error(status: u16) -> EngineError {
    if (400..500).contains(&status) {
        unavailable(format!("YouTube API refused this client: HTTP {status}"))
    } else {
        EngineError::new(ErrorCode::Network, format!("YouTube API: HTTP {status}"))
    }
}

/// Largest body we read for one answer: a whole file (HTTP 200 on the first
/// request) may be up to the 250 MB limit, a range at most two chunks.
pub fn body_cap(status: u16, start: u64) -> usize {
    if status == 200 && start == 0 { MAX_BYTES as usize + 1 } else { (CHUNK * 2) as usize }
}

async fn player_request(http: &reqwest::Client, c: &Client, id: &str, visitor: Option<&str>) -> EResult<PlayerInfo> {
    let mut client = json!({
        "clientName": c.name, "clientVersion": c.version, "userAgent": c.user_agent,
        "deviceMake": c.device_make, "deviceModel": c.device_model,
        "osName": c.os_name, "osVersion": c.os_version, "hl": "en", "gl": "US",
    });
    if let Some(v) = visitor {
        client["visitorData"] = json!(v);
    }
    let body = json!({"context": {"client": client}, "videoId": id, "contentCheckOk": true, "racyCheckOk": true});
    let mut req = http
        .post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false")
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .header("X-YouTube-Client-Name", c.number)
        .header("X-YouTube-Client-Version", c.version)
        .timeout(API_TIMEOUT)
        .body(body.to_string());
    if let Some(v) = visitor {
        req = req.header("X-Goog-Visitor-Id", v);
    }
    let resp = req.send().await.map_err(net_err)?;
    if !resp.status().is_success() {
        return Err(player_status_error(resp.status().as_u16()));
    }
    let bytes = read_capped(resp, MAX_API_BYTES).await?;
    let v: Value = serde_json::from_slice(&bytes).map_err(|_| net_err("YouTube API answer is not JSON"))?;
    parse_player(&v)
}

async fn fetch(
    id: &str,
    path: &Path,
    max_seconds: f64,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
    temp: &mut Option<PathBuf>,
) -> EResult<Downloaded> {
    progress(0.0);
    let mut problems: Vec<String> = Vec::new();
    for c in CLIENTS.iter() {
        let http = http_client(c.user_agent)?;
        let visitor = if c.needs_visitor {
            match visitor_data(&http).await {
                Ok(v) => Some(v),
                Err(e) => {
                    problems.push(format!("{}: {}", c.name, e.message));
                    continue;
                }
            }
        } else {
            None
        };
        let info = match player_request(&http, c, id, visitor.as_deref()).await {
            Ok(i) => i,
            Err(e) if e.code == ErrorCode::YoutubeUnavailable => {
                problems.push(format!("{}: {}", c.name, e.message));
                continue;
            }
            Err(e) => return Err(e),
        };
        if info.live {
            return err(ErrorCode::YoutubeUnavailable, "live streams are not supported");
        }
        if info.length > max_seconds {
            let mins = (max_seconds / 60.0).round() as u32;
            return err(ErrorCode::TooLong, format!("video is longer than {mins} minutes"));
        }
        let stream = match select_stream(&info.formats) {
            Ok(s) => s,
            Err(e) if e.code == ErrorCode::YoutubeUnavailable => {
                problems.push(format!("{}: {}", c.name, e.message));
                continue;
            }
            Err(e) => return Err(e),
        };
        let url = Url::parse(stream.url.as_deref().unwrap_or("")).map_err(|_| net_err("bad stream URL"))?;
        if !allowed_url(&url) {
            return err(ErrorCode::Network, "stream URL is not an https googlevideo.com address");
        }
        let (mut file, tmp) = fsutil::create_temp(path)?;
        *temp = Some(tmp.clone());
        let mut write = |b: &[u8]| {
            file.write_all(b).map_err(|e| EngineError::new(ErrorCode::Io, format!("write error: {e}")))
        };
        let get = async |start: u64, end: u64| -> EResult<(u16, Body)> {
            let resp = http
                .get(url.clone())
                .header(reqwest::header::RANGE, format!("bytes={start}-{end}"))
                .send()
                .await
                .map_err(net_err)?;
            let st = resp.status().as_u16();
            if st == 200 || st == 206 {
                Ok((st, Body::Http(resp)))
            } else {
                Ok((st, Body::Pieces(Default::default())))
            }
        };
        let r = fetch_ranges(stream.size, get, &mut write, cancel, progress).await;
        match r {
            Ok(_) => {
                file.sync_all().ok();
                drop(file);
                fsutil::commit(&tmp, path)?;
                *temp = None;
                progress(1.0);
                return Ok(Downloaded { path: path.to_path_buf(), title: info.title, reused: false });
            }
            Err(e) if e.code == ErrorCode::YoutubeUnavailable => {
                drop(file);
                fsutil::discard(&tmp);
                *temp = None;
                problems.push(format!("{}: {}", c.name, e.message));
                continue;
            }
            Err(e) => return Err(e),
        }
    }
    err(ErrorCode::YoutubeUnavailable, format!("no YouTube client could get the audio ({})", problems.join("; ")))
}

/// The body of one download answer, read piece by piece.
pub enum Body {
    Http(reqwest::Response),
    /// Scripted pieces (tests), or none (error statuses).
    Pieces(std::collections::VecDeque<Vec<u8>>),
    /// `left` pieces of `piece` zero bytes, made one at a time (tests).
    #[cfg(test)]
    Zeros { piece: usize, left: usize },
}

impl Body {
    async fn chunk(&mut self) -> EResult<Option<Vec<u8>>> {
        match self {
            Body::Http(r) => Ok(r.chunk().await.map_err(net_err)?.map(|b| b.to_vec())),
            Body::Pieces(p) => Ok(p.pop_front()),
            #[cfg(test)]
            Body::Zeros { piece, left } => Ok((*left > 0).then(|| {
                *left -= 1;
                vec![0; *piece]
            })),
        }
    }
}

/// Ranged download loop. `get(start, end)` returns (HTTP status, body);
/// `total` 0 = unknown size. Every body is streamed into `write` as it
/// arrives (never held whole in memory, also a whole-file HTTP 200 of up to
/// 250 MB), with progress and the size caps checked per piece.
pub async fn fetch_ranges(
    total: u64,
    mut get: impl AsyncFnMut(u64, u64) -> EResult<(u16, Body)>,
    write: &mut dyn FnMut(&[u8]) -> EResult<()>,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<u64> {
    if total > MAX_BYTES {
        return err(ErrorCode::TooLong, "audio is larger than 250 MB");
    }
    let mut done: u64 = 0;
    loop {
        if cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        let start = done;
        let end = if total > 0 { (start + CHUNK).min(total) - 1 } else { start + CHUNK - 1 };
        let (status, mut body) = get(start, end).await?;
        let whole = match status {
            206 => false,
            200 if done == 0 => true,
            200 => return err(ErrorCode::Network, "the server ignored the byte range mid-download"),
            416 if done > 0 && total == 0 => break,
            403 => {
                let msg = if done > 0 {
                    format!("YouTube stopped the download after {done} of {total} bytes")
                } else {
                    "YouTube refused the audio stream (HTTP 403)".to_string()
                };
                return err(ErrorCode::YoutubeUnavailable, msg);
            }
            s => return err(ErrorCode::Network, format!("download failed: HTTP {s}")),
        };
        let cap = body_cap(status, start) as u64;
        let mut got: u64 = 0;
        while let Some(piece) = body.chunk().await? {
            if cancel.load(Ordering::Relaxed) {
                return err(ErrorCode::Cancelled, "cancelled");
            }
            let n = piece.len() as u64;
            if done + n > MAX_BYTES {
                return err(ErrorCode::TooLong, "audio is larger than 250 MB");
            }
            if got + n > cap {
                return err(ErrorCode::Network, "answer too large");
            }
            write(&piece)?;
            got += n;
            done += n;
            if total > 0 {
                progress((done as f64 / total as f64).min(1.0));
            }
        }
        if whole || got == 0 || (total > 0 && done >= total) || got < end - start + 1 {
            break;
        }
    }
    if done == 0 {
        return err(ErrorCode::Network, "the download was empty");
    }
    if total > 0 && done < total {
        return err(ErrorCode::Network, format!("download incomplete ({done} of {total} bytes)"));
    }
    // A cancel during the last read (the end of the body) must not commit
    // `audio.m4a`: the per-piece check only runs when a piece arrives.
    if cancel.load(Ordering::SeqCst) {
        return err(ErrorCode::Cancelled, "cancelled");
    }
    Ok(done)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_youtube_urls() {
        let id = "dQw4w9WgXcQ";
        for u in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com/watch?feature=share&v=dQw4w9WgXcQ&t=10",
            "https://m.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RD",
            "https://youtu.be/dQw4w9WgXcQ?si=abc",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ",
            "https://www.youtube.com/embed/dQw4w9WgXcQ",
            "https://www.youtube.com/live/dQw4w9WgXcQ",
            "  https://www.youtube.com/watch?v=dQw4w9WgXcQ  ",
        ] {
            assert_eq!(video_id(u).unwrap(), id, "{u}");
        }
    }

    #[test]
    fn rejects_non_https_and_foreign_urls() {
        for u in [
            "http://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://example.com/watch?v=dQw4w9WgXcQ",
            "https://www.youtube.com/watch?v=short",
            "https://www.youtube.com/watch?v=dQw4w9WgXc!",
            "https://www.youtube.com/channel/abc",
            "ftp://youtu.be/dQw4w9WgXcQ",
            "not a url",
            "file:///etc/passwd",
        ] {
            assert_eq!(video_id(u).unwrap_err().code, ErrorCode::BadRequest, "{u}");
        }
    }

    #[test]
    fn only_youtube_hosts_over_https() {
        for (u, ok) in [
            ("https://rr3---sn-abc.googlevideo.com/videoplayback?x=1", true),
            ("https://www.youtube.com/youtubei/v1/player", true),
            ("https://music.youtube.com/", true),
            ("http://rr3---sn-abc.googlevideo.com/videoplayback", false),
            ("https://googlevideo.com.evil.net/x", false),
            ("https://evil.net/?h=youtube.com", false),
        ] {
            assert_eq!(allowed_url(&Url::parse(u).unwrap()), ok, "{u}");
        }
    }

    fn fmt(itag: u64, mime: &str, bitrate: u64, size: u64) -> Value {
        json!({"itag": itag, "url": format!("https://x.googlevideo.com/{itag}"), "mimeType": mime,
               "bitrate": bitrate, "contentLength": size.to_string()})
    }

    #[test]
    fn player_response_and_stream_choice() {
        let v = json!({
            "playabilityStatus": {"status": "OK"},
            "videoDetails": {"title": "Song", "lengthSeconds": "200"},
            "streamingData": {"adaptiveFormats": [
                fmt(140, "audio/mp4; codecs=\"mp4a.40.2\"", 130000, 3_000_000),
                fmt(139, "audio/mp4; codecs=\"mp4a.40.5\"", 48000, 1_000_000),
                fmt(251, "audio/webm; codecs=\"opus\"", 160000, 3_500_000),
                {"itag": 141, "signatureCipher": "s=..", "mimeType": "audio/mp4", "bitrate": 256000, "contentLength": "6000000"},
            ]}
        });
        let p = parse_player(&v).unwrap();
        assert_eq!(p.title.as_deref(), Some("Song"));
        assert_eq!(p.length, 200.0);
        assert!(!p.live);
        assert_eq!(select_stream(&p.formats).unwrap().itag, 140);
        let bad = json!({"playabilityStatus": {"status": "LOGIN_REQUIRED", "reason": "Sign in"}});
        let e = parse_player(&bad).unwrap_err();
        assert_eq!(e.code, ErrorCode::YoutubeUnavailable);
        assert!(e.message.contains("Sign in"));
    }

    #[test]
    fn oversized_streams_are_too_long_not_unavailable() {
        let v = json!({"playabilityStatus": {"status": "OK"}, "videoDetails": {"lengthSeconds": "800"},
            "streamingData": {"adaptiveFormats": [fmt(140, "audio/mp4; codecs=\"mp4a.40.2\"", 130000, MAX_BYTES + 1)]}});
        let p = parse_player(&v).unwrap();
        assert_eq!(select_stream(&p.formats).unwrap_err().code, ErrorCode::TooLong);
        let none = parse_player(&json!({"playabilityStatus": {"status": "OK"}})).unwrap();
        assert_eq!(select_stream(&none.formats).unwrap_err().code, ErrorCode::YoutubeUnavailable);
    }

    #[test]
    fn visitor_data_from_html() {
        let html = r#"<script>ytcfg.set({"visitorData":"CgtabcDEF_-%3D%3D","x":1})</script>"#;
        assert_eq!(find_visitor_data(html).as_deref(), Some("CgtabcDEF_-%3D%3D"));
        assert_eq!(find_visitor_data(r#""visitorData":"bad<script>""#), None);
    }

    /// Run `fetch_ranges` against scripted (status, body) answers.
    fn run_ranges(total: u64, answers: Vec<(u16, Vec<u8>)>) -> (EResult<u64>, Vec<u8>, Vec<(u64, u64)>) {
        let answers = answers.into_iter().map(|(s, b)| (s, if b.is_empty() { vec![] } else { vec![b] })).collect();
        let (r, got, asked, _) = run_ranges_pieces(total, answers);
        (r, got, asked)
    }

    /// Result, bytes written, ranges asked and progress reports.
    type RangesRun = (EResult<u64>, Vec<u8>, Vec<(u64, u64)>, Vec<f64>);

    /// Like `run_ranges`, every body split into pieces (one network read
    /// each); also returns the progress reports.
    fn run_ranges_pieces(total: u64, answers: Vec<(u16, Vec<Vec<u8>>)>) -> RangesRun {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let mut answers = answers.into_iter();
        let mut asked = Vec::new();
        let mut got = Vec::new();
        let mut reports = Vec::new();
        let r = rt.block_on(async {
            let get = async |s: u64, e: u64| {
                asked.push((s, e));
                let (st, pieces) = answers.next().unwrap_or((500, Vec::new()));
                Ok((st, Body::Pieces(pieces.into())))
            };
            let mut write = |b: &[u8]| {
                got.extend_from_slice(b);
                Ok(())
            };
            fetch_ranges(total, get, &mut write, &AtomicBool::new(false), &mut |f| reports.push(f)).await
        });
        (r, got, asked, reports)
    }

    /// agy M3: a whole-file HTTP 200 is written piece by piece with progress
    /// (it was read into one buffer of up to 250 MB first, without progress),
    /// and the 250 MB cap still holds while streaming.
    #[test]
    fn whole_file_answer_is_streamed_with_progress() {
        let piece = vec![7u8; 64 * 1024];
        let total = 64 * 1024 * 10;
        let (r, got, asked, reports) = run_ranges_pieces(total, vec![(200, vec![piece.clone(); 10])]);
        assert_eq!(r.unwrap(), total);
        assert_eq!(got.len() as u64, total);
        assert_eq!(asked.len(), 1);
        assert_eq!(reports.len(), 10, "{reports:?}");
        assert!(reports.windows(2).all(|w| w[0] < w[1]) && reports[9] == 1.0);
        // Unknown size, a body past 250 MB is too_long (checked per piece).
        let piece = 8 * 1024 * 1024;
        let left = (MAX_BYTES / piece as u64 + 1) as usize;
        let mut written = 0u64;
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let r = rt.block_on(async {
            let get = async |_: u64, _: u64| Ok((200, Body::Zeros { piece, left }));
            let mut write = |b: &[u8]| {
                written += b.len() as u64;
                Ok(())
            };
            fetch_ranges(0, get, &mut write, &AtomicBool::new(false), &mut |_| {}).await
        });
        assert_eq!(r.unwrap_err().code, ErrorCode::TooLong);
        assert!(written <= MAX_BYTES);
        // A range answer longer than two chunks is refused.
        let (r, _, _, _) = run_ranges_pieces(CHUNK * 4, vec![(206, vec![vec![0; CHUNK as usize]; 3])]);
        assert_eq!(r.unwrap_err().code, ErrorCode::Network);
    }

    /// agy r1 #18: a cancel that comes during the last read (here from the
    /// progress report of the last piece, after which the body ends) is
    /// `cancelled`, so `fetch` never commits `audio.m4a`.
    #[test]
    fn cancel_during_the_last_read_is_cancelled() {
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        for (status, total) in [(206u16, 3 * 1024u64), (200, 3 * 1024), (200, 0)] {
            let cancel = AtomicBool::new(false);
            let r = rt.block_on(async {
                let mut first = true;
                let get = async |_: u64, _: u64| {
                    let pieces = if std::mem::take(&mut first) { vec![vec![1u8; 1024]; 3] } else { Vec::new() };
                    Ok((if pieces.is_empty() { 416 } else { status }, Body::Pieces(pieces.into())))
                };
                let mut n = 0;
                let mut write = |_: &[u8]| {
                    n += 1;
                    if n == 3 {
                        cancel.store(true, Ordering::SeqCst);
                    }
                    Ok(())
                };
                fetch_ranges(total, get, &mut write, &cancel, &mut |_| {}).await
            });
            assert_eq!(r.unwrap_err().code, ErrorCode::Cancelled, "{status} total {total}");
        }
    }

    #[test]
    fn ranged_download_in_pieces() {
        let total = CHUNK * 2 + 10;
        let (r, got, asked) = run_ranges(
            total,
            vec![(206, vec![1; CHUNK as usize]), (206, vec![2; CHUNK as usize]), (206, vec![3; 10])],
        );
        assert_eq!(r.unwrap(), total);
        assert_eq!(got.len() as u64, total);
        assert_eq!(asked, vec![(0, CHUNK - 1), (CHUNK, 2 * CHUNK - 1), (2 * CHUNK, total - 1)]);
    }

    #[test]
    fn download_edge_cases() {
        // 403 after the first piece: the "first minute only" wall.
        let (r, _, _) = run_ranges(CHUNK * 3, vec![(206, vec![0; CHUNK as usize]), (403, vec![])]);
        assert_eq!(r.unwrap_err().code, ErrorCode::YoutubeUnavailable);
        // 200 (whole file) in the middle would corrupt the file.
        let (r, _, _) = run_ranges(CHUNK * 3, vec![(206, vec![0; CHUNK as usize]), (200, vec![0; 100])]);
        assert_eq!(r.unwrap_err().code, ErrorCode::Network);
        // An empty answer never becomes an empty audio file.
        let (r, _, _) = run_ranges(0, vec![(206, vec![])]);
        assert_eq!(r.unwrap_err().code, ErrorCode::Network);
        // Over 250 MB.
        let (r, _, _) = run_ranges(MAX_BYTES + 1, vec![]);
        assert_eq!(r.unwrap_err().code, ErrorCode::TooLong);
        // Whole file at once (no range support) is fine.
        let (r, got, _) = run_ranges(500, vec![(200, vec![9; 500])]);
        assert_eq!((r.unwrap(), got.len()), (500, 500));
        // Short read before the declared size.
        let (r, _, _) = run_ranges(CHUNK * 2, vec![(206, vec![0; 100])]);
        assert_eq!(r.unwrap_err().code, ErrorCode::Network);
    }

    #[test]
    fn existing_audio_is_reused_offline_but_symlinks_are_not() {
        let dir = crate::decode::tests::temp_dir("yt-reuse");
        std::fs::write(dir.join(AUDIO_FILE), b"x").unwrap();
        let d = download("https://youtu.be/dQw4w9WgXcQ", &dir, &AtomicBool::new(false), &mut |_| {})
            .unwrap();
        assert!(d.reused);
        assert_eq!(d.path, dir.join(AUDIO_FILE));
        // A symlink named audio.m4a is never reused (cancelled before any network).
        std::fs::remove_file(dir.join(AUDIO_FILE)).unwrap();
        std::fs::write(dir.join("outside.wav"), b"x").unwrap();
        std::os::unix::fs::symlink(dir.join("outside.wav"), dir.join(AUDIO_FILE)).unwrap();
        let r = download("https://youtu.be/dQw4w9WgXcQ", &dir, &AtomicBool::new(true), &mut |_| {});
        assert_eq!(r.err().map(|e| e.code), Some(ErrorCode::Cancelled));
        // A symlinked dest_dir is refused.
        let link = dir.join("lib-link");
        std::os::unix::fs::symlink(&dir, &link).unwrap();
        let r = download("https://youtu.be/dQw4w9WgXcQ", &link, &AtomicBool::new(false), &mut |_| {});
        assert_eq!(r.err().map(|e| e.code), Some(ErrorCode::Io));
        std::fs::remove_dir_all(dir).ok();
    }

    /// Real network, full-length song (~2.5 min): `cargo test -- --ignored youtube_real`.
    #[test]
    #[ignore]
    fn youtube_real_download_full_song() {
        let dir = crate::decode::tests::temp_dir("yt-real");
        let d = download(
            "https://www.youtube.com/watch?v=rm9coqlk8fY",
            &dir,
            &AtomicBool::new(false),
            &mut |_| {},
        )
        .unwrap();
        assert!(!d.reused);
        assert!(d.title.unwrap_or_default().contains("Heaven"));
        let dec = crate::decode::decode_file(&d.path, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!((dec.duration() - 151.0).abs() < 3.0, "duration {}", dec.duration());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn refused_player_request_falls_through_to_next_client() {
        for st in [400, 403, 429] {
            assert_eq!(player_status_error(st).code, ErrorCode::YoutubeUnavailable, "{st}");
        }
        assert_eq!(player_status_error(503).code, ErrorCode::Network);
    }

    #[test]
    fn whole_file_answer_may_be_large() {
        assert!(body_cap(200, 0) > 6 * 1024 * 1024);
        assert_eq!(body_cap(206, 0), (CHUNK * 2) as usize);
        assert_eq!(body_cap(200, CHUNK), (CHUNK * 2) as usize);
    }

    #[test]
    fn dolby_mp4_streams_are_not_chosen() {
        let v = json!({"playabilityStatus": {"status": "OK"}, "videoDetails": {"lengthSeconds": "200"},
            "streamingData": {"adaptiveFormats": [
                fmt(328, "audio/mp4; codecs=\"ec-3\"", 384000, 9_000_000),
                fmt(140, "audio/mp4; codecs=\"mp4a.40.2\"", 130000, 3_000_000),
            ]}});
        assert_eq!(select_stream(&parse_player(&v).unwrap().formats).unwrap().itag, 140);
    }

    #[test]
    fn parse_search_extracts_valid_videos_and_filters_shorts_and_long() {
        let payload = json!({
            "contents": [
                {"videoRenderer": {
                    "videoId": "MMFj8uDubsE",
                    "title": {"runs": [{"text": "Bob Dylan - Blowin' in the Wind"}]},
                    "ownerText": {"runs": [{"text": "Bob Dylan"}]},
                    "lengthText": {"simpleText": "2:51"}
                }},
                {"videoRenderer": {
                    "videoId": "MMFj8uDubsE", // duplicate
                    "title": {"runs": [{"text": "Duplicate"}]},
                    "ownerText": {"runs": [{"text": "Bob Dylan"}]},
                    "lengthText": {"simpleText": "2:51"}
                }},
                {"videoRenderer": {
                    "videoId": "ShortVideo1", // < 45 s Short -> skipped
                    "title": {"runs": [{"text": "Short clip"}]},
                    "ownerText": {"runs": [{"text": "Shorts"}]},
                    "lengthText": {"simpleText": "0:30"}
                }},
                {"videoRenderer": {
                    "videoId": "LiveStream1", // no duration -> skipped
                    "title": {"runs": [{"text": "Live stream"}]},
                    "ownerText": {"runs": [{"text": "Radio"}]}
                }},
                {"videoRenderer": {
                    "videoId": "TooLongVid1", // > 1800 s -> skipped
                    "title": {"runs": [{"text": "2 hour concert"}]},
                    "ownerText": {"runs": [{"text": "Concert"}]},
                    "lengthText": {"simpleText": "2:00:00"}
                }},
                {"videoRenderer": {
                    "videoId": "vmDDOFXSgAs",
                    "title": {"runs": [{"text": "Dave Brubeck - Take Five"}]},
                    "ownerText": {"runs": [{"text": "Dave Brubeck"}]},
                    "lengthText": {"simpleText": "5:30"}
                }}
            ]
        });
        let got = parse_search_results(&payload, 6, 1800);
        assert_eq!(got.len(), 2);
        assert_eq!(got[0].id, "MMFj8uDubsE");
        assert_eq!(got[0].duration_seconds, 171);
        assert_eq!(got[0].url, "https://www.youtube.com/watch?v=MMFj8uDubsE");
        assert_eq!(got[1].id, "vmDDOFXSgAs");
        assert_eq!(got[1].duration_seconds, 330);

        // Respects limit cutoff.
        let capped = parse_search_results(&payload, 1, 1800);
        assert_eq!(capped.len(), 1);
        assert_eq!(capped[0].id, "MMFj8uDubsE");
    }

    #[test]
    fn parse_duration_text_handles_edge_cases() {
        assert_eq!(parse_duration_text("0:45"), Some(45));
        assert_eq!(parse_duration_text("2:51"), Some(171));
        assert_eq!(parse_duration_text("1:02:03"), Some(3723));
        assert_eq!(parse_duration_text("5:75"), None);
        assert_eq!(parse_duration_text("1:65:00"), None);
        assert_eq!(parse_duration_text("1:2:3:4"), None);
        assert_eq!(parse_duration_text("LIVE"), None);
        assert_eq!(parse_duration_text("18446744073709551615:00"), None);
        assert_eq!(parse_duration_text("18446744073709551615:00:00"), None);
        assert_eq!(parse_duration_text(""), None);
    }
}
