//! maprisma-chords-tray: Chords's icon in the KDE Plasma tray and Maprisma Shell's on Hyprland
//! (COSMIC has the applet). Left click toggles the window (`maprisma-chords --toggle`, src/toggle.rs);
//! middle click opens it; the menu: Open Maprisma Chords, Settings…, Quit tray. The icon is in the
//! accent while the window is shown (src/state.rs).
use chords_bar::i18n::tr;
use chords_bar::paths::Paths;
use chords_bar::programs::Programs;
use chords_bar::state::{self, Look};
use chords_bar::{SNI_ID, TRAY_NAME, toggle};
use maprisma_kit_tray::{Event, MenuItem, Tray};
use std::{error::Error, time::Duration};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    /// Left click: the window shows or hides.
    Toggle,
    Open,
    Settings,
    Quit,
}

/// The app's menu entry, with what it does.
#[derive(Clone, Debug, PartialEq)]
struct Item {
    id: i32,
    label: String,
    separator: bool,
    children: Vec<Item>,
    action: Option<Action>,
}

impl Item {
    fn find(&self, id: i32) -> Option<&Self> {
        if self.id == id { Some(self) } else { self.children.iter().find_map(|c| c.find(id)) }
    }

    /// What clicking the entry [id] does.
    fn activate(&self, id: i32) -> Option<Action> {
        self.find(id).and_then(|i| i.action)
    }
}

fn menu() -> Item {
    let item = |id, label: String, action| Item { id, label, separator: false, children: vec![], action };
    let mut separator = item(5, String::new(), None);
    separator.separator = true;
    let mut root = item(0, String::new(), None);
    root.children = vec![item(1, tr("Open Maprisma Chords"), Some(Action::Open)), item(4, tr("Settings…"), Some(Action::Settings)), separator, item(6, tr("Quit tray"), Some(Action::Quit))];
    root
}

/// The app's menu as the shared tray shows it.
fn menu_of(item: &Item) -> MenuItem {
    let entry = if item.separator { MenuItem::separator(item.id) } else { MenuItem::item(item.id, item.label.clone()) };
    entry.children(item.children.iter().map(menu_of).collect())
}

/// Everything the tray shows while the window is [shown] (or not), in the current language.
/// The title starts with "Maprisma" in every language: the KDE "Maprisma Icons" widget picks it up.
fn look(shown: bool) -> maprisma_kit_tray::Look {
    maprisma_kit_tray::Look {
        id: SNI_ID.into(),
        title: tr("Maprisma Chords"),
        icon_name: state::icon(state::look(shown)).into(),
        tooltip_title: tr("Maprisma Chords"),
        tooltip_body: state::status_line(shown),
        menu: menu_of(&menu()),
        ..Default::default()
    }
}

/// Shows [shown] (or the same again in a new language): icon, title, tooltip, menu.
async fn refresh(tray: &Tray, shown: bool) -> Result<(), Box<dyn Error>> {
    let next = look(shown);
    tray.update(|l| {
        l.icon_name = next.icon_name;
        l.title = next.title;
        l.tooltip_title = next.tooltip_title;
        l.tooltip_body = next.tooltip_body;
        l.menu = next.menu;
    })
    .await?;
    Ok(())
}

/// What a tray event does: left click toggles, middle click shows and raises the window.
fn action_of(event: Event) -> Option<Action> {
    match event {
        Event::Activate { .. } => Some(Action::Toggle),
        Event::SecondaryActivate { .. } => Some(Action::Open),
        Event::Menu(id) => menu().activate(id),
        _ => None, // wheel, menu opened or closed: nothing
    }
}

/// Starts a command in the background (stdin closed); a task on the tray's one thread reaps it.
fn start(c: chords_bar::programs::Command) {
    match tokio::process::Command::new(&c.program).args(&c.args).stdin(std::process::Stdio::null()).spawn() {
        Ok(mut child) => {
            tokio::spawn(async move {
                let _ = child.wait().await;
            });
        }
        Err(error) => eprintln!("maprisma-chords bar: could not start {}: {error}", c.program.display()),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn Error>> {
    let paths = Paths::session();
    chords_bar::i18n::set_language(&paths.language());
    let programs = Programs::session();
    let proc = std::path::Path::new("/proc");
    // One tray per session: a second one ends here. It registers with the watcher now and
    // whenever one (re)appears (Plasma or the shell restarted), with the well-known name (not
    // unique `:1.x`): Quickshell's StatusNotifierWatcher matches unregistrations with
    // `startsWith(service)` without a `/` boundary, so a `:1.29` exit evicts `:1.294` and leaves
    // `:1.29` as a ghost.
    let first = maprisma_kit_tray::Look {
        // Where the icons are when they aren't in the icon theme's search path (a prefix install).
        icon_theme_path: maprisma_kit_tray::bundled_icons(state::icon(Look::Hidden)),
        ..look(state::shown(&paths, proc))
    };
    let Some((tray, mut events)) = maprisma_kit_tray::start(TRAY_NAME, first).await? else {
        return Ok(());
    };
    // The window's pid file each second (a tiny file in memory) and the language: each read
    // again only when it changed; the window's process is checked every second.
    let mut reader = state::Reader::default();
    let mut settings = chords_bar::stamp::Watch::default();
    settings.changed(&paths.settings()); // read above
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            _ = tick.tick() => {
                if settings.changed(&paths.settings()) {
                    chords_bar::i18n::set_language(&paths.language());
                }
                refresh(&tray, reader.shown(&paths, proc)).await?;
            }
            Some(event) = events.recv() => {
                match action_of(event) {
                    Some(Action::Toggle) => toggle::click_session(),
                    Some(Action::Open) => start(programs.open()),
                    Some(Action::Settings) => start(programs.settings()),
                    Some(Action::Quit) => return Ok(()),
                    None => {}
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use maprisma_kit_tray::Kind;

    /// The language is global: tests that switch it or read texts take turns.
    static LANGUAGE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    fn language() -> std::sync::MutexGuard<'static, ()> {
        LANGUAGE.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[test]
    fn menu_entries() {
        let _language = language();
        chords_bar::i18n::set_language("en");
        let m = menu();
        let labels: Vec<&str> = m.children.iter().map(|c| c.label.as_str()).collect();
        assert_eq!(labels, ["Open Maprisma Chords", "Settings…", "", "Quit tray"]);
        assert_eq!(m.find(1).unwrap().action, Some(Action::Open));
        assert_eq!(m.find(4).unwrap().action, Some(Action::Settings));
        assert!(m.find(5).unwrap().separator);
        assert_eq!(m.find(6).unwrap().action, Some(Action::Quit));
        assert!(m.find(99).is_none());
        chords_bar::i18n::set_language("de");
        assert_eq!(menu().find(1).unwrap().label, "Maprisma Chords öffnen");
        chords_bar::i18n::set_language("en");
    }

    #[test]
    fn the_shared_menu_mirrors_the_apps() {
        let _language = language();
        let ours = menu();
        let shown = menu_of(&ours);
        assert_eq!(shown.id, 0);
        let entries: Vec<(i32, &str, bool, &Kind)> = shown.children.iter().map(|c| (c.id, c.label.as_str(), c.enabled, &c.kind)).collect();
        let label = |id| ours.find(id).unwrap().label.as_str();
        assert_eq!(entries, [(1, label(1), true, &Kind::Normal), (4, label(4), true, &Kind::Normal), (5, "", true, &Kind::Separator), (6, label(6), true, &Kind::Normal)]);
    }

    #[test]
    fn clicks_map_to_the_same_actions() {
        assert_eq!(action_of(Event::Activate { x: 0, y: 0 }), Some(Action::Toggle));
        assert_eq!(action_of(Event::SecondaryActivate { x: 0, y: 0 }), Some(Action::Open));
        assert_eq!(action_of(Event::Menu(1)), Some(Action::Open));
        assert_eq!(action_of(Event::Menu(4)), Some(Action::Settings));
        assert_eq!(action_of(Event::Menu(6)), Some(Action::Quit));
        assert_eq!(action_of(Event::Menu(5)), None);
        assert_eq!(action_of(Event::Menu(99)), None);
        assert_eq!(action_of(Event::Scroll { delta: 1, orientation: "vertical".into() }), None);
        assert_eq!(action_of(Event::MenuOpened(0)), None);
    }

    #[test]
    fn the_look_follows_the_window() {
        let _language = language();
        // ("Maprisma Chords" is a name and stays as it is in every language.)
        let l = look(false);
        assert_eq!((l.id.as_str(), l.title.as_str(), l.tooltip_title.as_str()), ("maprisma-chords", "Maprisma Chords", "Maprisma Chords"));
        assert_eq!(l.icon_name, state::icon(Look::Hidden));
        assert_eq!(l.tooltip_body, state::status_line(false));
        // The tooltip shows the item's icon; no attention icon; always Active.
        assert!(l.tooltip_icon.is_empty() && l.attention_icon_name.is_empty());
        assert_eq!(l.status, maprisma_kit_tray::Status::Active);
        let l = look(true);
        assert_eq!(l.icon_name, state::icon(Look::Shown));
        assert_eq!(l.tooltip_body, state::status_line(true));
    }
}
