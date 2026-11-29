//! JSON-lines protocol: request parsing, replies, events, error codes and a
//! bounded line reader for stdin.

use serde_json::{Map, Value, json};
use std::io::{self, BufRead};
use std::sync::{Arc, Mutex};

/// Longest accepted request line in bytes (newline excluded).
/// Sized for 30–120 minute tracks whose `band` / `melody` / `set_mix` payloads carry thousands of beats/chords.
pub const MAX_LINE: usize = 2 * 1024 * 1024;

/// Machine-readable error codes sent in `error.code`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorCode {
    UnsupportedFormat,
    YoutubeUnavailable,
    Network,
    TooLong,
    NoAudioDevice,
    Cancelled,
    // Additions to the plan's list (protocol hygiene).
    BadRequest,
    UnknownCmd,
    NoTrack,
    Busy,
    Io,
    Internal,
    NothingCaptured,
    NotCapturing,
}

impl ErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::UnsupportedFormat => "unsupported_format",
            ErrorCode::YoutubeUnavailable => "youtube_unavailable",
            ErrorCode::Network => "network",
            ErrorCode::TooLong => "too_long",
            ErrorCode::NoAudioDevice => "no_audio_device",
            ErrorCode::Cancelled => "cancelled",
            ErrorCode::BadRequest => "bad_request",
            ErrorCode::UnknownCmd => "unknown_cmd",
            ErrorCode::NoTrack => "no_track",
            ErrorCode::Busy => "busy",
            ErrorCode::Io => "io",
            ErrorCode::Internal => "internal",
            ErrorCode::NothingCaptured => "nothing_captured",
            ErrorCode::NotCapturing => "not_capturing",
        }
    }
}

/// An error that becomes an `ok:false` reply.
#[derive(Clone, Debug, PartialEq)]
pub struct EngineError {
    pub code: ErrorCode,
    pub message: String,
}

impl EngineError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        EngineError { code, message: message.into() }
    }
}

impl std::fmt::Display for EngineError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for EngineError {}

pub type EResult<T> = Result<T, EngineError>;

pub fn err<T>(code: ErrorCode, message: impl Into<String>) -> EResult<T> {
    Err(EngineError::new(code, message))
}

/// A parsed request line.
#[derive(Clone, Debug)]
pub struct Request {
    pub id: Value,
    pub cmd: String,
    pub params: Map<String, Value>,
}

impl Request {
    pub fn str_param(&self, name: &str) -> EResult<Option<&str>> {
        match self.params.get(name) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) => Ok(Some(s.as_str())),
            Some(_) => err(ErrorCode::BadRequest, format!("`{name}` must be a string")),
        }
    }

    pub fn f64_param(&self, name: &str) -> EResult<Option<f64>> {
        match self.params.get(name) {
            None | Some(Value::Null) => Ok(None),
            Some(v) => match v.as_f64() {
                Some(x) if x.is_finite() => Ok(Some(x)),
                _ => err(ErrorCode::BadRequest, format!("`{name}` must be a number")),
            },
        }
    }
}

/// Parse one request line. On failure returns the reply to send (with the id
/// if one could be recovered, else `null`).
pub fn parse_request(line: &str) -> Result<Request, Value> {
    let v: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(e) => {
            return Err(error_reply(
                &Value::Null,
                &EngineError::new(ErrorCode::BadRequest, format!("invalid JSON: {e}")),
            ));
        }
    };
    let Value::Object(mut obj) = v else {
        return Err(error_reply(
            &Value::Null,
            &EngineError::new(ErrorCode::BadRequest, "request must be a JSON object"),
        ));
    };
    let id = obj.remove("id").unwrap_or(Value::Null);
    if !(id.is_number() || id.is_string()) {
        return Err(error_reply(
            &Value::Null,
            &EngineError::new(ErrorCode::BadRequest, "request needs an `id` (number)"),
        ));
    }
    let cmd = match obj.remove("cmd") {
        Some(Value::String(s)) => s,
        _ => {
            return Err(error_reply(
                &id,
                &EngineError::new(ErrorCode::BadRequest, "request needs a `cmd` (string)"),
            ));
        }
    };
    Ok(Request { id, cmd, params: obj })
}

/// `{"id":N,"ok":true, ...fields}`
pub fn ok_reply(id: &Value, fields: Value) -> Value {
    let mut m = Map::new();
    m.insert("id".into(), id.clone());
    m.insert("ok".into(), Value::Bool(true));
    if let Value::Object(f) = fields {
        for (k, v) in f {
            if k != "id" && k != "ok" {
                m.insert(k, v);
            }
        }
    }
    Value::Object(m)
}

/// `{"id":N,"ok":false,"error":{"code":"…","message":"…"}}`
pub fn error_reply(id: &Value, e: &EngineError) -> Value {
    json!({"id": id, "ok": false, "error": {"code": e.code.as_str(), "message": e.message}})
}

/// `{"event":name, ...fields}`
pub fn event(name: &str, fields: Value) -> Value {
    let mut m = Map::new();
    m.insert("event".into(), Value::String(name.into()));
    if let Value::Object(f) = fields {
        for (k, v) in f {
            if k != "event" {
                m.insert(k, v);
            }
        }
    }
    Value::Object(m)
}

/// Where replies and events go. Cloneable and thread-safe; one line per value.
#[derive(Clone)]
pub struct Out {
    inner: Arc<dyn Fn(String) + Send + Sync>,
}

impl Out {
    pub fn new(f: impl Fn(String) + Send + Sync + 'static) -> Self {
        Out { inner: Arc::new(f) }
    }

    /// Writes to the process stdout, one flushed line per message.
    pub fn stdout() -> Self {
        let lock = Arc::new(Mutex::new(()));
        Out::new(move |line| {
            use std::io::Write;
            let _g = lock.lock().unwrap_or_else(|p| p.into_inner());
            let mut so = io::stdout().lock();
            // A broken pipe means the parent is gone: exit quietly.
            if so.write_all(line.as_bytes()).is_err()
                || so.write_all(b"\n").is_err()
                || so.flush().is_err()
            {
                crate::fsutil::cleanup_all();
                std::process::exit(0);
            }
        })
    }

    pub fn send(&self, v: Value) {
        (self.inner)(v.to_string());
    }

    pub fn reply(&self, id: &Value, r: EResult<Value>) {
        match r {
            Ok(fields) => self.send(ok_reply(id, fields)),
            Err(e) => self.send(error_reply(id, &e)),
        }
    }
}

/// Result of reading one bounded line.
#[derive(Debug, PartialEq, Eq)]
pub enum Line {
    Text(String),
    /// The line was longer than the limit; it has been skipped.
    TooLong,
    Eof,
}

/// Read one line of at most `max` bytes. Longer lines are consumed and
/// reported as [`Line::TooLong`] without buffering them.
pub fn read_bounded_line<R: BufRead>(r: &mut R, max: usize) -> io::Result<Line> {
    let mut buf: Vec<u8> = Vec::new();
    let mut overflow = false;
    loop {
        let available = match r.fill_buf() {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        if available.is_empty() {
            if overflow {
                return Ok(Line::TooLong);
            }
            if buf.is_empty() {
                return Ok(Line::Eof);
            }
            break;
        }
        let (chunk, found, used) = match available.iter().position(|&b| b == b'\n') {
            Some(i) => (&available[..i], true, i + 1),
            None => (available, false, available.len()),
        };
        if !overflow {
            // One extra byte for a CR before the newline.
            if buf.len() + chunk.len() > max + 1 {
                overflow = true;
                buf.clear();
            } else {
                buf.extend_from_slice(chunk);
            }
        }
        r.consume(used);
        if found {
            if overflow {
                return Ok(Line::TooLong);
            }
            break;
        }
    }
    if buf.last() == Some(&b'\r') {
        buf.pop();
    }
    if buf.len() > max {
        return Ok(Line::TooLong);
    }
    Ok(Line::Text(String::from_utf8_lossy(&buf).into_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_request_with_params() {
        let r = parse_request(r#"{"id":7,"cmd":"seek","position":12.5}"#).unwrap();
        assert_eq!(r.id, json!(7));
        assert_eq!(r.cmd, "seek");
        assert_eq!(r.f64_param("position").unwrap(), Some(12.5));
        assert_eq!(r.f64_param("missing").unwrap(), None);
    }

    #[test]
    fn bad_json_gives_bad_request_with_null_id() {
        let e = parse_request("{nope").unwrap_err();
        assert_eq!(e["id"], Value::Null);
        assert_eq!(e["ok"], json!(false));
        assert_eq!(e["error"]["code"], json!("bad_request"));
    }

    #[test]
    fn missing_cmd_keeps_id() {
        let e = parse_request(r#"{"id":3}"#).unwrap_err();
        assert_eq!(e["id"], json!(3));
        assert_eq!(e["error"]["code"], json!("bad_request"));
    }

    #[test]
    fn missing_id_is_rejected() {
        let e = parse_request(r#"{"cmd":"hello"}"#).unwrap_err();
        assert_eq!(e["error"]["code"], json!("bad_request"));
    }

    #[test]
    fn wrong_param_type_is_bad_request() {
        let r = parse_request(r#"{"id":1,"cmd":"seek","position":"x"}"#).unwrap();
        assert_eq!(r.f64_param("position").unwrap_err().code, ErrorCode::BadRequest);
        let r = parse_request(r#"{"id":1,"cmd":"load","path":5}"#).unwrap();
        assert_eq!(r.str_param("path").unwrap_err().code, ErrorCode::BadRequest);
    }

    #[test]
    fn reply_shapes() {
        let ok = ok_reply(&json!(1), json!({"duration": 2.0}));
        assert_eq!(ok, json!({"id":1,"ok":true,"duration":2.0}));
        let e = error_reply(&json!(2), &EngineError::new(ErrorCode::TooLong, "x"));
        assert_eq!(e, json!({"id":2,"ok":false,"error":{"code":"too_long","message":"x"}}));
        let ev = event("position", json!({"t": 1.5, "playing": true}));
        assert_eq!(ev, json!({"event":"position","t":1.5,"playing":true}));
    }

    #[test]
    fn bounded_reader_skips_long_lines() {
        let long = "x".repeat(100);
        let input = format!("short\n{long}\nafter\r\nlast");
        let mut r = io::BufReader::with_capacity(16, input.as_bytes());
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Text("short".into()));
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::TooLong);
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Text("after".into()));
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Text("last".into()));
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Eof);
    }

    #[test]
    fn bounded_reader_long_line_at_eof() {
        let input = "y".repeat(80);
        let mut r = io::BufReader::with_capacity(8, input.as_bytes());
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::TooLong);
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Eof);
    }

    #[test]
    fn crlf_line_of_exactly_max_bytes_is_accepted() {
        let body = "a".repeat(50);
        let input = format!("{body}\r\n{body}a\r\n");
        let mut r = io::BufReader::with_capacity(8, input.as_bytes());
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::Text(body));
        assert_eq!(read_bounded_line(&mut r, 50).unwrap(), Line::TooLong);
    }
}
