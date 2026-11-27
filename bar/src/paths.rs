//! Where Chords keeps what the bar reads: the settings (`$XDG_CONFIG_HOME/maprisma-chords/
//! settings.json`, for the language) and the window's pid file
//! (`$XDG_RUNTIME_DIR/maprisma-chords/window.pid`, there only while the window is shown; written by
//! flutter_app/linux/runner/my_application.cc).
use std::path::{Path, PathBuf};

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

    /// The language setting (`auto` when missing or broken).
    pub fn language(&self) -> String {
        std::fs::read_to_string(self.settings())
            .ok()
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
}
