//! The program the bar icon starts: the window (`maprisma-chords`, single instance: a second
//! start toggles it with `--toggle` or hands it words such as `--page settings`). It is looked
//! for next to the bar program (an install puts them together), then in ~/.local/bin, then on
//! PATH. Argv only, never a shell.
use std::path::{Path, PathBuf};

pub const WINDOW: &str = "maprisma-chords";

/// [name] next to [exe], else ~/.local/bin/[name], else the bare name (PATH).
pub fn program(name: &str, exe: Option<&Path>, home: &Path) -> PathBuf {
    if let Some(sibling) = exe.and_then(Path::parent).map(|dir| dir.join(name))
        && sibling.is_file()
    {
        return sibling;
    }
    let local = home.join(".local/bin").join(name);
    if local.is_file() { local } else { PathBuf::from(name) }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Command {
    pub program: PathBuf,
    pub args: Vec<String>,
}

impl Command {
    /// Starts it in the background (stdin closed); a thread reaps it.
    pub fn spawn(&self) -> std::io::Result<()> {
        let mut child = std::process::Command::new(&self.program).args(&self.args).stdin(std::process::Stdio::null()).spawn()?;
        std::thread::spawn(move || {
            let _ = child.wait();
        });
        Ok(())
    }

    /// [spawn], a failure on stderr (the bar has nowhere else to say it).
    pub fn spawn_logged(&self) {
        if let Err(error) = self.spawn() {
            eprintln!("maprisma-chords bar: could not start {}: {error}", self.program.display());
        }
    }
}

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
        Command { program: self.window.clone(), args: args.iter().map(|a| a.to_string()).collect() }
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
