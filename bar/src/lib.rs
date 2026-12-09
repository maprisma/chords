//! Maprisma Chords' bar icon, shared by the COSMIC applet (`maprisma-chords-applet`) and the SNI
//! tray for KDE Plasma and Hyprland (`maprisma-chords-tray`):
//!
//! - [state]: whether the window is shown (the pid file the window writes while it is shown);
//! - [toggle]: a click toggles the window (`maprisma-chords --toggle`), waiting up to 2 s for a
//!   window that is still starting so the click closes it once it appears;
//! - [programs]: the commands the icon starts (argv only, never a shell).
pub mod i18n;
pub mod paths;
pub mod programs;
/// Re-read a file only after it changed (maprisma-kit-applet's).
pub use maprisma_kit_applet::stamp;
pub mod state;
pub mod toggle;

/// The applet's id (its desktop entry and icon names), as every Maprisma panel applet.
pub const APP_ID: &str = "io.github.ubruckhaus.CosmicMaprismaChords";
/// The tray's own name (one tray per session).
pub const TRAY_NAME: &str = "io.github.ubruckhaus.CosmicMaprismaChords.Tray";
/// The StatusNotifierItem `Id` (Maprisma Settings' `kdeId`, Maprisma Shell's `tray:<id>`).
pub const SNI_ID: &str = "maprisma-chords";
