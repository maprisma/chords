//! Where Chords keeps what the bar reads: the settings (`$XDG_CONFIG_HOME/maprisma-chords/
//! settings.json`, for the language) and the window's pid file
//! (`$XDG_RUNTIME_DIR/maprisma-chords/window.pid`, there only while the window is shown; written by
//! flutter_app/linux/runner/my_application.cc).
use std::path::{Path, PathBuf};

/// The largest settings file read (the window's own cap, `SettingsStore.maxBytes`).
pub const MAX_SETTINGS_BYTES: u64 = 256 * 1024;

/// A small UTF-8 regular file at `p`, read bounded: no symlink as the last part (`O_NOFOLLOW`),
/// no wait on a FIFO (`O_NONBLOCK`), nothing but a regular file and at most `max_bytes` (a file
/// that grows while it is read is refused too). None for anything else.
pub fn read_small_file(p: &Path, max_bytes: u64) -> Option<String> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    let f = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(p)
        .ok()?;
    let meta = f.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() > max_bytes {
        return None;
    }
    let mut buf = Vec::with_capacity(meta.len() as usize);
    f.take(max_bytes.saturating_add(1)).read_to_end(&mut buf).ok()?;
    if buf.len() as u64 > max_bytes {
        return None;
    }
    String::from_utf8(buf).ok()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    pub home: PathBuf,
    pub config: PathBuf,
    /// None without an absolute XDG_RUNTIME_DIR (the window then writes no pid file: plain icon).
    pub runtime: Option<PathBuf>,
}

impl Paths {
    /// From an environment lookup (XDG_* when absolute, else the defaults under HOME).
    pub fn from(env: impl Fn(&str) -> Option<String>) -> Self {
        let home = PathBuf::from(env("HOME").unwrap_or_else(|| "/".into()));
        let config = match env("XDG_CONFIG_HOME") {
            Some(v) if Path::new(&v).is_absolute() => PathBuf::from(v),
            _ => home.join(".config"),
        };
        let runtime = env("XDG_RUNTIME_DIR").filter(|v| Path::new(v).is_absolute()).map(|v| PathBuf::from(v).join("maprisma-chords"));
        Paths { config: config.join("maprisma-chords"), runtime, home }
    }

    pub fn session() -> Self {
        Self::from(|k| std::env::var(k).ok())
    }

    pub fn settings(&self) -> PathBuf {
        self.config.join("settings.json")
    }

    /// The window's pid file (None without a runtime folder).
    pub fn pid_file(&self) -> Option<PathBuf> {
        self.runtime.as_ref().map(|r| r.join("window.pid"))
    }

    /// The language setting (`auto` when missing, broken, too large or not a regular file).
    pub fn language(&self) -> String {
        read_small_file(&self.settings(), MAX_SETTINGS_BYTES)
            .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok())
            .and_then(|v| v.get("language").and_then(|l| l.as_str()).map(str::to_string))
            .unwrap_or_else(|| "auto".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xdg_and_defaults() {
        let p = Paths::from(|k| match k {
            "HOME" => Some("/home/u".into()),
            "XDG_CONFIG_HOME" => Some("relative".into()),
            "XDG_RUNTIME_DIR" => Some("/run/user/1000".into()),
            _ => None,
        });
        assert_eq!(p.settings(), PathBuf::from("/home/u/.config/maprisma-chords/settings.json"));
        assert_eq!(p.pid_file(), Some(PathBuf::from("/run/user/1000/maprisma-chords/window.pid")));
        let none = Paths::from(|k| if k == "XDG_RUNTIME_DIR" { Some("run".into()) } else { None });
        assert_eq!(none.pid_file(), None, "a relative runtime folder is not used");
    }

    #[test]
    fn language_setting() {
        let dir = std::env::temp_dir().join(format!("chords-bar-paths-{}", std::process::id()));
        let p = Paths { home: dir.clone(), config: dir.clone(), runtime: None };
        assert_eq!(p.language(), "auto");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(p.settings(), r#"{"language": "nl", "window_size": [1, 2]}"#).unwrap();
        assert_eq!(p.language(), "nl");
        std::fs::write(p.settings(), "{broken").unwrap();
        assert_eq!(p.language(), "auto");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn hostile_settings_files_are_not_read() {
        let dir = std::env::temp_dir().join(format!("chords-bar-hostile-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = Paths { home: dir.clone(), config: dir.clone(), runtime: None };
        // larger than the cap (valid JSON with the language up front): refused, not read whole
        let pad = "x".repeat(MAX_SETTINGS_BYTES as usize);
        std::fs::write(p.settings(), format!(r#"{{"language": "nl", "pad": "{pad}"}}"#)).unwrap();
        assert_eq!(p.language(), "auto");
        // exactly at the cap still reads
        let head = r#"{"language": "de", "pad": ""#;
        let fill = "y".repeat(MAX_SETTINGS_BYTES as usize - head.len() - 2);
        std::fs::write(p.settings(), format!("{head}{fill}\"}}")).unwrap();
        assert_eq!(std::fs::metadata(p.settings()).unwrap().len(), MAX_SETTINGS_BYTES);
        assert_eq!(p.language(), "de");
        // a symlink to a valid file is not followed
        std::fs::remove_file(p.settings()).unwrap();
        let real = dir.join("real.json");
        std::fs::write(&real, r#"{"language": "fr"}"#).unwrap();
        std::os::unix::fs::symlink(&real, p.settings()).unwrap();
        assert_eq!(p.language(), "auto");
        // a FIFO never blocks the bar (no writer: a blocking open would hang here)
        std::fs::remove_file(p.settings()).unwrap();
        let status = std::process::Command::new("mkfifo").arg(p.settings()).status().unwrap();
        assert!(status.success());
        assert_eq!(p.language(), "auto");
        // a folder in its place
        std::fs::remove_file(p.settings()).unwrap();
        std::fs::create_dir(p.settings()).unwrap();
        assert_eq!(p.language(), "auto");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
