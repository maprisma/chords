//! maprisma-chords-tray: Chords's icon in the KDE Plasma tray and Maprisma Shell's on Hyprland
//! (COSMIC has the applet). Left click toggles the window (`maprisma-chords --toggle`, src/toggle.rs);
//! middle click opens it; the menu: Open Maprisma Chords, Settings…, Quit tray. The icon is in the
//! accent while the window is shown (src/state.rs).
use chords_bar::i18n::tr;
use chords_bar::paths::Paths;
use chords_bar::programs::Programs;
use chords_bar::state::{self, Look};
use chords_bar::{SNI_ID, TRAY_NAME, toggle};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::sync::{Mutex, mpsc};
use zbus::{
    Connection,
    object_server::SignalEmitter,
    zvariant::{OwnedObjectPath, OwnedValue, Value as Variant},
};

type Props = HashMap<String, OwnedValue>;
type Layout = (i32, Props, Vec<OwnedValue>);
type Pixmaps = Vec<(i32, i32, Vec<u8>)>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    /// Left click: the window shows or hides.
    Toggle,
    Open,
    Settings,
    Quit,
}

#[derive(Clone, Debug, PartialEq)]
struct Item {
    id: i32,
    label: String,
    enabled: bool,
    separator: bool,
    children: Vec<Item>,
    action: Option<Action>,
}

impl Item {
    fn find(&self, id: i32) -> Option<&Self> {
        if self.id == id { Some(self) } else { self.children.iter().find_map(|c| c.find(id)) }
    }
}

fn menu() -> Item {
    let item = |id, label: String, action| Item { id, label, enabled: true, separator: false, children: vec![], action };
    let mut separator = item(5, String::new(), None);
    separator.separator = true;
    let mut root = item(0, String::new(), None);
    root.children = vec![item(1, tr("Open Maprisma Chords"), Some(Action::Open)), item(4, tr("Settings…"), Some(Action::Settings)), separator, item(6, tr("Quit tray"), Some(Action::Quit))];
    root
}

struct State {
    shown: bool,
    menu: Item,
    revision: u32,
}
type Shared = Arc<Mutex<State>>;

fn owned<T: Into<Variant<'static>>>(value: T) -> OwnedValue {
    OwnedValue::try_from(value.into()).unwrap()
}

fn properties(item: &Item, names: &[String]) -> Props {
    let mut props = Props::new();
    props.insert("label".into(), owned(item.label.clone()));
    props.insert("enabled".into(), owned(item.enabled));
    props.insert("visible".into(), owned(true));
    if item.separator {
        props.insert("type".into(), owned("separator"));
    }
    if !names.is_empty() {
        props.retain(|key, _| names.contains(key));
    }
    props
}

fn layout(item: &Item, depth: i32, names: &[String]) -> Layout {
    let children = if depth == 0 {
        vec![]
    } else {
        item.children.iter().map(|c| OwnedValue::try_from(Variant::new(layout(c, if depth < 0 { -1 } else { depth - 1 }, names))).unwrap()).collect()
    };
    (item.id, properties(item, names), children)
}

#[derive(Clone)]
struct Menu {
    state: Shared,
    tx: mpsc::UnboundedSender<Action>,
}

impl Menu {
    async fn dispatch(&self, id: i32, event: &str) -> bool {
        let s = self.state.lock().await;
        let Some(item) = s.menu.find(id) else { return false };
        if event == "clicked"
            && item.enabled
            && let Some(action) = item.action
        {
            let _ = self.tx.send(action);
        }
        true
    }
}

#[zbus::interface(name = "com.canonical.dbusmenu")]
impl Menu {
    #[zbus(property)]
    fn version(&self) -> u32 {
        3
    }
    #[zbus(property)]
    fn text_direction(&self) -> &str {
        "ltr"
    }
    #[zbus(property)]
    fn status(&self) -> &str {
        "normal"
    }
    #[zbus(property)]
    fn icon_theme_path(&self) -> Vec<String> {
        vec![]
    }
    async fn get_layout(&self, parent_id: i32, recursion_depth: i32, property_names: Vec<String>) -> zbus::fdo::Result<(u32, Layout)> {
        let s = self.state.lock().await;
        let item = s.menu.find(parent_id).ok_or_else(|| zbus::fdo::Error::InvalidArgs("unknown menu id".into()))?;
        Ok((s.revision, layout(item, recursion_depth, &property_names)))
    }
    async fn get_group_properties(&self, ids: Vec<i32>, property_names: Vec<String>) -> Vec<(i32, Props)> {
        let s = self.state.lock().await;
        ids.iter().filter_map(|id| s.menu.find(*id).map(|i| (*id, properties(i, &property_names)))).collect()
    }
    async fn get_property(&self, id: i32, name: String) -> zbus::fdo::Result<OwnedValue> {
        let s = self.state.lock().await;
        s.menu.find(id).and_then(|i| properties(i, &[]).remove(&name)).ok_or_else(|| zbus::fdo::Error::InvalidArgs("unknown menu property".into()))
    }
    async fn event(&self, id: i32, event_id: String, _data: OwnedValue, _timestamp: u32) {
        self.dispatch(id, &event_id).await;
    }
    async fn event_group(&self, events: Vec<(i32, String, OwnedValue, u32)>) -> Vec<i32> {
        let mut errors = vec![];
        for (id, event, _, _) in events {
            if !self.dispatch(id, &event).await {
                errors.push(id);
            }
        }
        errors
    }
    async fn about_to_show(&self, _id: i32) -> bool {
        false
    }
    async fn about_to_show_group(&self, ids: Vec<i32>) -> (Vec<i32>, Vec<i32>) {
        let s = self.state.lock().await;
        (vec![], ids.into_iter().filter(|id| s.menu.find(*id).is_none()).collect())
    }
    #[zbus(signal)]
    async fn layout_updated(emitter: &SignalEmitter<'_>, revision: u32, parent: i32) -> zbus::Result<()>;
}

struct Tray {
    state: Shared,
    tx: mpsc::UnboundedSender<Action>,
}

/// Where the icons are when they aren't in the icon theme's search path (a prefix install).
fn icon_theme_path() -> String {
    let exe = std::env::current_exe().ok();
    let Some(icons) = exe.as_deref().and_then(std::path::Path::parent).and_then(std::path::Path::parent).map(|p| p.join("share/icons")) else { return String::new() };
    if icons.join(format!("hicolor/scalable/apps/{}.svg", state::icon(Look::Hidden))).is_file() { icons.to_string_lossy().into_owned() } else { String::new() }
}

#[zbus::interface(name = "org.kde.StatusNotifierItem")]
impl Tray {
    #[zbus(property)]
    fn category(&self) -> &str {
        "ApplicationStatus"
    }
    #[zbus(property)]
    fn id(&self) -> &str {
        SNI_ID
    }
    /// Starts with "Maprisma" in every language: the KDE "Maprisma Icons" widget picks it up.
    #[zbus(property)]
    fn title(&self) -> String {
        tr("Maprisma Chords")
    }
    #[zbus(property)]
    fn status(&self) -> &str {
        "Active"
    }
    #[zbus(property)]
    fn window_id(&self) -> u32 {
        0
    }
    #[zbus(property)]
    async fn icon_name(&self) -> &str {
        state::icon(state::look(self.state.lock().await.shown))
    }
    #[zbus(property)]
    fn icon_pixmap(&self) -> Pixmaps {
        vec![]
    }
    #[zbus(property)]
    fn icon_theme_path(&self) -> String {
        icon_theme_path()
    }
    #[zbus(property)]
    fn overlay_icon_name(&self) -> &str {
        ""
    }
    #[zbus(property)]
    fn overlay_icon_pixmap(&self) -> Pixmaps {
        vec![]
    }
    #[zbus(property)]
    fn attention_icon_name(&self) -> &str {
        ""
    }
    #[zbus(property)]
    fn attention_icon_pixmap(&self) -> Pixmaps {
        vec![]
    }
    #[zbus(property)]
    fn attention_movie_name(&self) -> &str {
        ""
    }
    #[zbus(property)]
    async fn tool_tip(&self) -> (String, Pixmaps, String, String) {
        let shown = self.state.lock().await.shown;
        (state::icon(state::look(shown)).into(), vec![], tr("Maprisma Chords"), state::status_line(shown))
    }
    #[zbus(property)]
    fn item_is_menu(&self) -> bool {
        false
    }
    #[zbus(property)]
    fn menu(&self) -> OwnedObjectPath {
        OwnedObjectPath::try_from("/MenuBar").unwrap()
    }
    fn activate(&self, _x: i32, _y: i32) {
        let _ = self.tx.send(Action::Toggle);
    }
    // Middle click: shows and raises the window.
    fn secondary_activate(&self, _x: i32, _y: i32) {
        let _ = self.tx.send(Action::Open);
    }
    fn context_menu(&self, _x: i32, _y: i32) {} // The host shows the exported menu.
    fn scroll(&self, _delta: i32, _orientation: String) {}
    #[zbus(signal)]
    async fn new_status(emitter: &SignalEmitter<'_>, status: &str) -> zbus::Result<()>;
    #[zbus(signal)]
    async fn new_tool_tip(emitter: &SignalEmitter<'_>) -> zbus::Result<()>;
    #[zbus(signal)]
    async fn new_icon(emitter: &SignalEmitter<'_>) -> zbus::Result<()>;
}

/// Shows [shown] (or the same again in a new language): icon, tooltip, menu.
async fn refresh(state: &Shared, connection: &Connection, shown: bool) -> zbus::Result<()> {
    let mut s = state.lock().await;
    let menu = menu();
    let relabelled = s.menu != menu;
    if relabelled {
        s.menu = menu;
        s.revision += 1;
        Menu::layout_updated(&SignalEmitter::new(connection, "/MenuBar")?, s.revision, 0).await?;
    }
    let changed = s.shown != shown;
    s.shown = shown;
    drop(s);
    let emitter = SignalEmitter::new(connection, "/StatusNotifierItem")?;
    if changed {
        Tray::new_icon(&emitter).await?;
    }
    if changed || relabelled {
        Tray::new_tool_tip(&emitter).await?;
    }
    Ok(())
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let paths = Paths::session();
    chords_bar::i18n::set_language(&paths.language());
    let programs = Programs::session();
    let proc = std::path::Path::new("/proc");
    let state = Arc::new(Mutex::new(State { shown: state::shown(&paths, proc), menu: menu(), revision: 1 }));
    let (tx, mut rx) = mpsc::unbounded_channel();
    let connection = zbus::connection::Builder::session()?
        .serve_at("/StatusNotifierItem", Tray { state: state.clone(), tx: tx.clone() })?
        .serve_at("/MenuBar", Menu { state: state.clone(), tx })?
        .build()
        .await?;
    // One tray per session: a second one ends here (Builder::name would queue the request).
    match connection.request_name_with_flags(TRAY_NAME, zbus::fdo::RequestNameFlags::DoNotQueue.into()).await {
        Ok(_) => (),
        Err(zbus::Error::NameTaken) => return Ok(()),
        Err(error) => return Err(error.into()),
    }
    // Register with the watcher, again whenever it changes (Plasma or the shell restarted).
    let watcher_connection = connection.clone();
    tokio::spawn(async move {
        let mut registered = String::new();
        loop {
            let owner = match zbus::fdo::DBusProxy::new(&watcher_connection).await {
                Ok(p) => p.get_name_owner("org.kde.StatusNotifierWatcher".try_into().unwrap()).await.map(|s| s.to_string()).unwrap_or_default(),
                Err(_) => String::new(),
            };
            if owner.is_empty() {
                registered.clear();
            } else if owner != registered
                && let Ok(proxy) = zbus::Proxy::new(&watcher_connection, owner.as_str(), "/StatusNotifierWatcher", "org.kde.StatusNotifierWatcher").await
                // Register with the well-known name (not unique `:1.x`): Quickshell's
                // StatusNotifierWatcher matches unregistrations with `startsWith(service)` without
                // a `/` boundary, so a `:1.29` exit evicts `:1.294` and leaves `:1.29` as a ghost.
                && proxy.call::<_, _, ()>("RegisterStatusNotifierItem", &(TRAY_NAME,)).await.is_ok()
            {
                registered = owner;
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    });
    // The window's pid file each second (a tiny file in memory); the language each tick too.
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            _ = tick.tick() => {
                chords_bar::i18n::set_language(&paths.language());
                refresh(&state, &connection, state::shown(&paths, proc)).await?;
            }
            Some(action) = rx.recv() => {
                match action {
                    Action::Toggle => toggle::click_session(),
                    Action::Open => programs.open().spawn_logged(),
                    Action::Settings => programs.settings().spawn_logged(),
                    Action::Quit => return Ok(()),
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn menu_entries() {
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
    fn dbus_layout() {
        let m = menu();
        assert_eq!(Variant::new(layout(&m, -1, &[])).value_signature().to_string(), "(ia{sv}av)");
        assert!(layout(&m, 0, &[]).2.is_empty());
        assert_eq!(layout(&m, 1, &[]).2.len(), 4);
        assert_eq!(properties(m.find(1).unwrap(), &["label".into()]).len(), 1);
    }

    #[tokio::test]
    async fn menu_events() {
        let state = Arc::new(Mutex::new(State { shown: false, menu: menu(), revision: 1 }));
        let (tx, mut rx) = mpsc::unbounded_channel();
        let m = Menu { state, tx };
        m.event(1, "clicked".into(), owned(0i32), 0).await;
        assert_eq!(rx.try_recv().unwrap(), Action::Open);
        m.event(4, "hovered".into(), owned(0i32), 0).await;
        assert!(rx.try_recv().is_err());
        assert_eq!(m.event_group(vec![(99, "clicked".into(), owned(0i32), 0), (4, "clicked".into(), owned(0i32), 0)]).await, vec![99]);
        assert_eq!(rx.try_recv().unwrap(), Action::Settings);
    }
}
