//! The program the bar icon starts: the window (`maprisma-chords`, single instance: a second
//! start toggles it with `--toggle` or hands it words such as `--page settings`). It is looked
//! for next to the bar program (an install puts them together), then in ~/.local/bin, then on
//! PATH. Argv only, never a shell.
use std::path::{Path, PathBuf};

/// A program with its arguments, started detached (maprisma-kit-applet's).
pub use maprisma_kit_applet::programs::Command;
/// [name] next to [exe], else ~/.local/bin/[name], else the bare name (PATH); the kit's.
pub use maprisma_kit_applet::programs::find as program;

pub const WINDOW: &str = "maprisma-chords";

/// Who says "could not start …" on stderr.
pub const WHO: &str = "maprisma-chords bar";

/// The window program, found once.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Programs {
    pub window: PathBuf,
}

impl Programs {
    pub fn find(exe: Option<&Path>, home: &Path) -> Self {
        Programs { window: program(WINDOW, exe, home) }
    }

    pub fn session() -> Self {
        Self::find(std::env::current_exe().ok().as_deref(), &crate::paths::Paths::session().home)
    }

    fn window_with(&self, args: &[&str]) -> Command {
        Command::new(self.window.clone(), args)
    }

    /// Left click: the window's own toggle (shown → hidden, else shown and raised).
    pub fn toggle(&self) -> Command {
        self.window_with(&["--toggle"])
    }

    /// Open (menu): shows and raises the window.
    pub fn open(&self) -> Command {
        self.window_with(&[])
    }

    /// Settings… (menu): the window on its Settings page.
    pub fn settings(&self) -> Command {
        self.window_with(&["--page", "settings"])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finding_the_program() {
        let root = std::env::temp_dir().join(format!("chords-programs-{}", std::process::id()));
        let bin = root.join("prefix/bin");
        let home = root.join("home");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(home.join(".local/bin")).unwrap();
        let tray = bin.join("maprisma-chords-tray");
        assert_eq!(program(WINDOW, Some(&tray), &home), PathBuf::from(WINDOW));
        std::fs::write(home.join(".local/bin").join(WINDOW), "").unwrap();
        assert_eq!(program(WINDOW, Some(&tray), &home), home.join(".local/bin").join(WINDOW));
        std::fs::write(bin.join(WINDOW), "").unwrap();
        assert_eq!(program(WINDOW, Some(&tray), &home), bin.join(WINDOW));
        assert_eq!(program(WINDOW, None, &root.join("nobody")), PathBuf::from(WINDOW));
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn commands() {
        let p = Programs { window: "w".into() };
        let args = |c: Command| (c.program.to_string_lossy().into_owned(), c.args.join(" "));
        assert_eq!(args(p.toggle()), ("w".into(), "--toggle".into()));
        assert_eq!(args(p.open()), ("w".into(), String::new()));
        assert_eq!(args(p.settings()), ("w".into(), "--page settings".into()));
    }
}
