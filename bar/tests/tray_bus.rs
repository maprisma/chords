//! The real tray program on a private session bus (never the user's), in a temporary home whose
//! ~/.local/bin has a fake window that logs its arguments:
//!
//!   dbus-run-session -- cargo test --no-default-features --test tray_bus -- --ignored
//!
//! A fake StatusNotifierWatcher takes its registration; a left click toggles the window; a second
//! click while the window is still starting waits until it is shown and then toggles (it closes
//! it); the icon turns "active" while the pid file names a running maprisma-chords; the menu's
//! Open and Settings… start the window with their words.

use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Default, Clone)]
struct Watcher {
    items: Arc<Mutex<Vec<String>>>,
}

#[zbus::interface(name = "org.kde.StatusNotifierWatcher")]
impl Watcher {
    fn register_status_notifier_item(&self, service: String) {
        self.items.lock().unwrap().push(service);
    }
}

struct Home {
    root: PathBuf,
    tray: Child,
    window: Option<Child>,
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = self.tray.kill();
        let _ = self.tray.wait();
        if let Some(w) = self.window.as_mut() {
            let _ = w.kill();
            let _ = w.wait();
        }
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn fake_window(bin: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let file = bin.join("maprisma-chords");
    std::fs::write(&file, "#!/bin/sh\necho \"maprisma-chords $*\" >> \"$CHORDS_LOG\"\nexit 0\n").unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn log(home: &Home) -> Vec<String> {
    std::fs::read_to_string(home.root.join("log")).unwrap_or_default().lines().map(str::to_string).collect()
}

fn toggles(home: &Home) -> usize {
    log(home).iter().filter(|l| *l == "maprisma-chords --toggle").count()
}

async fn wait_for(what: &str, mut f: impl FnMut() -> bool) {
    for _ in 0..200 {
        if f() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("timed out waiting for {what}");
}

/// Field 22 of /proc/<pid>/stat.
fn start_time(pid: u32) -> u64 {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
    stat[stat.rfind(')').unwrap() + 1..].split_whitespace().nth(19).unwrap().parse().unwrap()
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs a private session bus: dbus-run-session -- cargo test --no-default-features --test tray_bus -- --ignored"]
async fn the_tray_end_to_end() {
    assert!(std::env::var("DBUS_SESSION_BUS_ADDRESS").is_ok(), "run it under dbus-run-session");
    let watcher = Watcher::default();
    let _w = zbus::connection::Builder::session().unwrap().name("org.kde.StatusNotifierWatcher").unwrap().serve_at("/StatusNotifierWatcher", watcher.clone()).unwrap().build().await.unwrap();

    let root = std::env::temp_dir().join(format!("chords-tray-{}", std::process::id()));
    let bin = root.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(root.join("run/maprisma-chords")).unwrap();
    fake_window(&bin);
    let tray = Command::new(env!("CARGO_BIN_EXE_maprisma-chords-tray"))
        .env("HOME", &root)
        .env("XDG_CONFIG_HOME", root.join("config"))
        .env("XDG_RUNTIME_DIR", root.join("run"))
        .env("LANG", "en_US.UTF-8")
        .env_remove("LC_ALL")
        .env_remove("LC_MESSAGES")
        .env("CHORDS_LOG", root.join("log"))
        .spawn()
        .unwrap();
    let mut home = Home { root, tray, window: None };

    let client = zbus::Connection::session().await.unwrap();
    wait_for("the registration", || !watcher.items.lock().unwrap().is_empty()).await;
    let item = watcher.items.lock().unwrap()[0].clone();
    let sni = zbus::Proxy::new(&client, item.as_str(), "/StatusNotifierItem", "org.kde.StatusNotifierItem").await.unwrap();
    assert_eq!(sni.get_property::<String>("Id").await.unwrap(), "maprisma-chords");
    assert_eq!(sni.get_property::<String>("Title").await.unwrap(), "Maprisma Guitar Chords");
    assert_eq!(sni.get_property::<String>("IconName").await.unwrap(), "io.github.ubruckhaus.CosmicMaprismaChords-symbolic");

    // hidden: the click toggles right away (the window starts)
    let _: () = sni.call("Activate", &(0i32, 0i32)).await.unwrap();
    wait_for("the first toggle", || toggles(&home) == 1).await;
    // a second click while it starts waits for the window to be shown
    let clicked = Instant::now();
    let _: () = sni.call("Activate", &(0i32, 0i32)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(toggles(&home), 1, "not before the window is shown");
    // "the window": a process named maprisma-chords, and its pid file
    let shown = home.root.join("proc-bin/maprisma-chords");
    std::fs::create_dir_all(shown.parent().unwrap()).unwrap();
    std::fs::copy("/usr/bin/sleep", &shown).unwrap();
    let window = Command::new(&shown).arg("30").spawn().unwrap();
    let pid = window.id();
    home.window = Some(window);
    tokio::time::sleep(Duration::from_millis(50)).await;
    std::fs::write(home.root.join("run/maprisma-chords/window.pid"), format!("{pid} {}\n", start_time(pid))).unwrap();
    wait_for("the second toggle", || toggles(&home) == 2).await;
    assert!(clicked.elapsed() < Duration::from_millis(2000), "within the 2 s");
    // shown: the icon in the accent ("-active-symbolic")
    let mut icon = String::new();
    for _ in 0..40 {
        // a fresh proxy: a proxy caches properties, and the tray signals NewIcon, not PropertiesChanged
        icon = zbus::Proxy::new(&client, item.as_str(), "/StatusNotifierItem", "org.kde.StatusNotifierItem").await.unwrap().get_property::<String>("IconName").await.unwrap();
        if icon.ends_with("-active-symbolic") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(icon, "io.github.ubruckhaus.CosmicMaprismaChords-active-symbolic");
    // shown: a click toggles at once
    let _: () = sni.call("Activate", &(0i32, 0i32)).await.unwrap();
    wait_for("the third toggle", || toggles(&home) == 3).await;

    // menu: Open (id 1), Settings… (id 4)
    let menu = zbus::Proxy::new(&client, item.as_str(), "/MenuBar", "com.canonical.dbusmenu").await.unwrap();
    let _: () = menu.call("Event", &(1i32, "clicked", zbus::zvariant::OwnedValue::from(0i32), 0u32)).await.unwrap();
    let _: () = menu.call("Event", &(4i32, "clicked", zbus::zvariant::OwnedValue::from(0i32), 0u32)).await.unwrap();
    wait_for("the menu's commands", || {
        let l = log(&home);
        l.contains(&"maprisma-chords ".to_string()) && l.contains(&"maprisma-chords --page settings".to_string())
    })
    .await;

    // the window hides: its pid file goes, the icon is plain again
    std::fs::remove_file(home.root.join("run/maprisma-chords/window.pid")).unwrap();
    for _ in 0..40 {
        // a fresh proxy: a proxy caches properties, and the tray signals NewIcon, not PropertiesChanged
        icon = zbus::Proxy::new(&client, item.as_str(), "/StatusNotifierItem", "org.kde.StatusNotifierItem").await.unwrap().get_property::<String>("IconName").await.unwrap();
        if !icon.ends_with("-active-symbolic") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(icon, "io.github.ubruckhaus.CosmicMaprismaChords-symbolic");
}
