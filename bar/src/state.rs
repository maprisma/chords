//! What the bar icon shows: whether the window is shown. The window writes
//! `$XDG_RUNTIME_DIR/maprisma-chords/window.pid` while it is shown and removes it when it hides or
//! ends (flutter_app/linux/runner/my_application.cc):
//!
//! ```text
//! 4242 123456
//! ```
//!
//! the window's pid and its start time (field 22 of /proc/<pid>/stat). The file is tiny and in
//! memory, so it is simply read every second. It is trusted only while the process it names runs:
//! the same pid, the same start time (a reused pid does not count) and the name maprisma-chords.
//! A missing or broken file, or one whose window is gone (a crash leaves the file), means hidden.
use crate::i18n::tr;
use crate::paths::Paths;
use std::path::Path;

/// The window's process as the file names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Process {
    pub pid: u32,
    /// Start time in clock ticks since boot (field 22 of /proc/<pid>/stat).
    pub start: u64,
}

/// "<pid> <start>" (one line), or None.
pub fn parse_pid_file(text: &str) -> Option<Process> {
    let mut words = text.split_whitespace();
    let pid = words.next()?.parse::<u32>().ok().filter(|p| *p > 0)?;
    let start = words.next()?.parse::<u64>().ok().filter(|s| *s > 0)?;
    words.next().is_none().then_some(Process { pid, start })
}

/// Field 22 (`starttime`) of a stat line; the name in field 2 may hold spaces or ')', so the
/// fields are counted after the last ')'.
pub fn start_time(stat: &str) -> Option<u64> {
    let rest = &stat[stat.rfind(')')? + 1..];
    rest.split_whitespace().nth(19)?.parse().ok()
}

/// The process is the Chords window the file names (under [proc], normally /proc): same start
/// time and name.
pub fn window_alive(proc: &Path, p: Process) -> bool {
    let dir = proc.join(p.pid.to_string());
    let named = std::fs::read_to_string(dir.join("comm")).map(|c| c.trim_end() == crate::programs::WINDOW).unwrap_or(false);
    named && std::fs::read_to_string(dir.join("stat")).ok().as_deref().and_then(start_time) == Some(p.start)
}

/// Whether the window is shown now (its pid file names a running Chords window).
pub fn shown(paths: &Paths, proc: &Path) -> bool {
    Reader::default().shown(paths, proc)
}

/// [shown] for a bar that looks every second: the pid file is read again only when it changed;
/// whether the window it names still runs is checked every time.
#[derive(Default)]
pub struct Reader {
    pid: crate::stamp::Cached<Option<Process>>,
}

impl Reader {
    pub fn shown(&mut self, paths: &Paths, proc: &Path) -> bool {
        let Some(file) = paths.pid_file() else { return false };
        // one short line; a link, a FIFO or anything larger is not ours
        let process = *self.pid.get(&file, |f| crate::paths::read_small_file(f, 64).as_deref().and_then(parse_pid_file));
        process.is_some_and(|p| window_alive(proc, p))
    }
}

/// The icon's state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Look {
    /// The window is shown: the icon in the accent.
    Shown,
    /// Hidden or closed.
    Hidden,
}

pub fn look(shown: bool) -> Look {
    if shown { Look::Shown } else { Look::Hidden }
}

/// Symbolic icons (currentColor + KDE's ColorScheme-Text); the shown one ends in
/// `-active-symbolic` (KDE's ColorScheme-Highlight; Maprisma Shell tints those, as every Maprisma
/// icon that is "on").
pub fn icon(look: Look) -> &'static str {
    match look {
        Look::Shown => "io.github.ubruckhaus.CosmicMaprismaChords-active-symbolic",
        Look::Hidden => "io.github.ubruckhaus.CosmicMaprismaChords-symbolic",
    }
}

pub const ALL_ICONS: [Look; 2] = [Look::Hidden, Look::Shown];

/// Every text of the bar, for the translation test (tools/i18n-keys reads the tr() calls).
/// ("Maprisma Chords", the title, is a name and stays as it is.)
pub const TEXTS: &[&str] = &["Click to open Maprisma Chords", "Click to hide Maprisma Chords", "Open Maprisma Chords", "Settings…", "Quit tray"];

/// The tooltip's line.
pub fn status_line(shown: bool) -> String {
    if shown { tr("Click to hide Maprisma Chords") } else { tr("Click to open Maprisma Chords") }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("chords-bar-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn parsing() {
        assert_eq!(parse_pid_file("42 777\n"), Some(Process { pid: 42, start: 777 }));
        assert_eq!(parse_pid_file("42"), None, "no start time: not trusted");
        assert_eq!(parse_pid_file("0 777"), None);
        assert_eq!(parse_pid_file("42 0"), None);
        assert_eq!(parse_pid_file("42 777 9"), None);
        assert_eq!(parse_pid_file("x y"), None);
        assert_eq!(parse_pid_file(""), None);
    }

    #[test]
    fn looks_and_lines() {
        crate::i18n::set_language("en");
        assert_eq!(look(true), Look::Shown);
        assert_eq!(look(false), Look::Hidden);
        assert!(icon(Look::Shown).ends_with("-active-symbolic"));
        for l in ALL_ICONS {
            assert!(icon(l).starts_with(crate::APP_ID) && icon(l).ends_with("-symbolic"));
        }
        assert_eq!(status_line(false), "Click to open Maprisma Chords");
        assert_eq!(status_line(true), "Click to hide Maprisma Chords");
    }

    #[test]
    fn start_times() {
        assert_eq!(start_time("42 (a) b)) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 123456 9"), Some(123456), "a name with ') ' in it");
        assert_eq!(start_time("42 (maprisma-chords) S 1"), None);
        assert_eq!(start_time("garbage"), None);
        let own = std::fs::read_to_string("/proc/self/stat").unwrap();
        assert!(start_time(&own).unwrap() > 0);
    }

    #[test]
    fn reading_the_file() {
        let root = temp("read");
        let proc = root.join("proc");
        let paths = Paths { home: root.clone(), config: root.join("config"), runtime: Some(root.join("run")) };
        let file = paths.pid_file().unwrap();
        assert!(!shown(&paths, &proc), "no file: hidden");
        std::fs::create_dir_all(root.join("run")).unwrap();
        std::fs::write(&file, "4242 5000\n").unwrap();
        let stat = |start: u64| format!("4242 (maprisma-chords) S 1 4242 4242 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 30 0 {start} 1000 50");
        assert!(!shown(&paths, &proc), "its window is gone (a crash left the file)");
        std::fs::create_dir_all(proc.join("4242")).unwrap();
        std::fs::write(proc.join("4242/stat"), stat(5000)).unwrap();
        std::fs::write(proc.join("4242/comm"), "bash\n").unwrap();
        assert!(!shown(&paths, &proc), "the pid belongs to another program now");
        std::fs::write(proc.join("4242/comm"), "maprisma-chords\n").unwrap();
        assert!(shown(&paths, &proc));
        std::fs::write(proc.join("4242/stat"), stat(9999)).unwrap();
        assert!(!shown(&paths, &proc), "the pid was reused by a later maprisma-chords");
        std::fs::write(proc.join("4242/stat"), stat(5000)).unwrap();
        std::fs::write(&file, "x".repeat(100)).unwrap();
        assert!(!shown(&paths, &proc), "too large");
        std::fs::remove_file(&file).unwrap();
        let other = root.join("other.pid");
        std::fs::write(&other, "4242 5000\n").unwrap();
        std::os::unix::fs::symlink(&other, &file).unwrap();
        assert!(!shown(&paths, &proc), "a link is not followed");
        std::fs::remove_file(&file).unwrap();
        assert!(std::process::Command::new("mkfifo").arg(&file).status().unwrap().success());
        assert!(!shown(&paths, &proc), "a FIFO is not waited on");
        assert!(!shown(&Paths { runtime: None, ..paths }, &proc));
        std::fs::remove_dir_all(&root).unwrap();
    }
}
