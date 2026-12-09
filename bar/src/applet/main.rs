//! maprisma-chords-applet: Chords's icon in the COSMIC panel (KDE and Hyprland have the tray).
//! Minimal on purpose: a click toggles the window (`maprisma-chords --toggle`, src/toggle.rs), and
//! the icon is in the accent while the window is shown (src/state.rs). The applet itself (panel
//! size, click on press, tooltip at the panel side, the watch loop) is maprisma-kit-applet's.
use chords_bar::paths::Paths;
use chords_bar::state::{self, Look};
use maprisma_kit_applet::bar::{self, Bar, Face, Watch};
use maprisma_kit_applet::watch::Language;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::Duration;

fn main() -> maprisma_kit_applet::cosmic::iced::Result {
    bar::run::<Chords>()
}

struct Chords;

impl Bar for Chords {
    const APP_ID: &'static str = chords_bar::APP_ID;
    const AUTOSIZE_ID: &'static str = "chords-autosize";
    /// Whether the window is shown.
    type State = bool;
    type Watch = ChordsWatch;

    fn face(shown: &bool) -> Face {
        let look = state::look(*shown);
        // in the accent while the window is shown, as every Maprisma bar icon that is on
        Face::symbolic(state::icon(look)).accent(look == Look::Shown)
    }

    fn tooltip(shown: &bool) -> Option<String> {
        Some(state::status_line(*shown))
    }

    fn click(_: &bool) {
        chords_bar::toggle::click_session();
    }
}

/// The window's pid file each second, and the language (files read again only when they changed).
struct ChordsWatch {
    paths: Paths,
    /// /proc (another folder in tests).
    proc: PathBuf,
    language: Language,
    reader: state::Reader,
}

impl ChordsWatch {
    fn new(paths: Paths, proc: &Path) -> Self {
        ChordsWatch { language: Language::new(paths.settings()), paths, proc: proc.to_path_buf(), reader: state::Reader::default() }
    }
}

impl Watch for ChordsWatch {
    type State = bool;
    const PERIOD: Duration = Duration::from_secs(1);

    fn start() -> Option<Self> {
        Some(Self::new(Paths::session(), Path::new("/proc")))
    }

    fn language_changed(&mut self) -> bool {
        let paths = &self.paths;
        self.language.check(|_| chords_bar::i18n::set_language(&paths.language()))
    }

    fn read(&mut self) -> impl Future<Output = bool> + Send {
        std::future::ready(self.reader.shown(&self.paths, &self.proc))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use maprisma_kit_applet::bar::TooltipAt;
    use std::sync::Mutex;

    /// The bar's language is one per process: tests that set it take turns.
    static LANGUAGE: Mutex<()> = Mutex::new(());

    #[test]
    fn ids_and_loop_as_before() {
        assert_eq!(<Chords as Bar>::APP_ID, "io.github.ubruckhaus.CosmicMaprismaChords");
        assert_eq!(Chords::AUTOSIZE_ID, "chords-autosize");
        assert_eq!(Chords::TOOLTIP_AT, TooltipAt::PanelSide);
        const { assert!(!Chords::KEEP_FONTS) };
        assert_eq!(ChordsWatch::PERIOD, Duration::from_secs(1));
        assert!(!Chords::init(), "hidden until the loop looks");
    }

    #[test]
    fn faces() {
        assert_eq!(Chords::face(&false), Face::symbolic("io.github.ubruckhaus.CosmicMaprismaChords-symbolic"));
        assert_eq!(
            Chords::face(&true),
            Face::symbolic("io.github.ubruckhaus.CosmicMaprismaChords-active-symbolic").accent(true),
            "in the accent while shown"
        );
    }

    #[test]
    fn tooltips() {
        let _turn = LANGUAGE.lock().unwrap_or_else(|e| e.into_inner());
        chords_bar::i18n::set_language("en");
        assert_eq!(Chords::tooltip(&false).as_deref(), Some("Click to open Maprisma Chords"));
        assert_eq!(Chords::tooltip(&true).as_deref(), Some("Click to hide Maprisma Chords"));
    }

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("chords-applet-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("config")).unwrap();
        dir
    }

    fn watch_in(root: &Path) -> ChordsWatch {
        let paths = Paths { home: root.to_path_buf(), config: root.join("config"), runtime: Some(root.join("run")) };
        ChordsWatch::new(paths, &root.join("proc"))
    }

    #[test]
    fn the_watch_follows_the_language() {
        let _turn = LANGUAGE.lock().unwrap_or_else(|e| e.into_inner());
        let root = temp("lang");
        let mut watch = watch_in(&root);
        std::fs::write(watch.paths.settings(), r#"{"language": "fr"}"#).unwrap();
        assert!(watch.language_changed(), "the first look");
        assert_eq!(chords_bar::i18n::current(), "fr");
        assert!(!watch.language_changed(), "unchanged");
        std::fs::write(watch.paths.settings(), r#"{"language": "pl", "x": 1}"#).unwrap();
        assert!(watch.language_changed());
        assert_eq!(chords_bar::i18n::current(), "pl");
        chords_bar::i18n::set_language("en");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn the_watch_reads_the_pid_file() {
        let root = temp("read");
        let mut watch = watch_in(&root);
        let rt = tokio::runtime::Builder::new_current_thread().build().unwrap();
        assert!(!rt.block_on(watch.read()), "no pid file: hidden");
        std::fs::create_dir_all(root.join("run")).unwrap();
        std::fs::write(watch.paths.pid_file().unwrap(), "4242 5000\n").unwrap();
        assert!(!rt.block_on(watch.read()), "its window is gone");
        let proc = root.join("proc/4242");
        std::fs::create_dir_all(&proc).unwrap();
        std::fs::write(proc.join("comm"), "maprisma-chords\n").unwrap();
        std::fs::write(proc.join("stat"), "4242 (maprisma-chords) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 5000 1").unwrap();
        assert!(rt.block_on(watch.read()), "the window runs: shown");
        std::fs::remove_file(watch.paths.pid_file().unwrap()).unwrap();
        assert!(!rt.block_on(watch.read()), "hidden again");
        std::fs::remove_dir_all(&root).unwrap();
    }
}
