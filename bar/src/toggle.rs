//! A click on the bar icon toggles the window (`maprisma-chords --toggle`: shown → hidden, else
//! shown and raised). A click while the window is still starting (the last click opened it less
//! than 2 s ago and it isn't shown yet) waits for it to appear, at most until those 2 s are up,
//! and then toggles, so it closes the window once it is there instead of being lost or showing a
//! half-started one (the maprisma-app toggle rule).
//!
//! The rule itself is maprisma-kit-applet's `toggle`.
pub use maprisma_kit_applet::toggle::{START_WAIT, Toggler, wait_until};

/// The bar process's toggler.
pub static TOGGLER: Toggler = Toggler::new();

/// A click from the tray or the applet: toggles the session's window on a thread of its own.
pub fn click_session() {
    std::thread::spawn(|| {
        let paths = crate::paths::Paths::session();
        let programs = crate::programs::Programs::session();
        TOGGLER.click(|| crate::state::shown(&paths, std::path::Path::new("/proc")), || programs.toggle().spawn_logged(crate::programs::WHO));
    });
}
