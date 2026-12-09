//! Where Chords keeps what the bar reads: the settings (`$XDG_CONFIG_HOME/maprisma-chords/
//! settings.json`, for the language) and the window's pid file
//! (`$XDG_RUNTIME_DIR/maprisma-chords/window.pid`, there only while the window is shown; written by
//! flutter_app/linux/runner/my_application.cc).
use maprisma_kit_applet::files::{Xdg, language_in};
use std::path::PathBuf;

/// The largest settings file read (the window's own cap, `SettingsStore.maxBytes`).
pub const MAX_SETTINGS_BYTES: u64 = 256 * 1024;

/// A small UTF-8 regular file, read bounded: no symlink, no wait on a FIFO, at most `max_bytes`
/// (maprisma-kit-applet's `read_regular_file`).
pub use maprisma_kit_applet::files::read_regular_file as read_small_file;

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
        let xdg = Xdg::from(env);
        Paths {
            config: xdg.config.join("maprisma-chords"),
            runtime: xdg.runtime.map(|r| r.join("maprisma-chords")),
            home: xdg.home,
        }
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
        language_in(&self.settings(), MAX_SETTINGS_BYTES)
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
