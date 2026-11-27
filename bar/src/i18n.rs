//! The bar's texts in the app's 8 languages: the same translations/*.json the window uses
//! (built in), the language from Chords's settings (`auto`: LC_ALL, LC_MESSAGES, LANG).
use std::collections::HashMap;
use std::sync::LazyLock;
use std::sync::atomic::{AtomicUsize, Ordering};

pub const LANGUAGES: [&str; 8] = ["en", "de", "fr", "es", "it", "pt", "nl", "pl"];

static SOURCES: [&str; 8] = [
    include_str!("../../translations/en.json"),
    include_str!("../../translations/de.json"),
    include_str!("../../translations/fr.json"),
    include_str!("../../translations/es.json"),
    include_str!("../../translations/it.json"),
    include_str!("../../translations/pt.json"),
    include_str!("../../translations/nl.json"),
    include_str!("../../translations/pl.json"),
];

static CATALOGS: LazyLock<Vec<HashMap<String, String>>> =
    LazyLock::new(|| SOURCES.iter().map(|s| serde_json::from_str(s).unwrap_or_default()).collect());

static CURRENT: AtomicUsize = AtomicUsize::new(0);

/// The language a setting means: one of the 8, or (`auto`, anything else) the system's.
pub fn resolve(setting: &str, env: &[Option<String>; 3]) -> usize {
    if let Some(i) = LANGUAGES.iter().position(|l| *l == setting) {
        return i;
    }
    let locale = env.iter().flatten().find(|v| !v.is_empty()).map(String::as_str).unwrap_or("en");
    let code = locale.split(['_', '.', '@', '-', ' ']).next().unwrap_or("en").to_lowercase();
    LANGUAGES.iter().position(|l| *l == code).unwrap_or(0)
}

pub fn set_language(setting: &str) {
    let env = ["LC_ALL", "LC_MESSAGES", "LANG"].map(|k| std::env::var(k).ok());
    CURRENT.store(resolve(setting, &env), Ordering::Relaxed);
}

pub fn current() -> &'static str {
    LANGUAGES[CURRENT.load(Ordering::Relaxed)]
}

/// [english] in language [i].
pub fn tr_in(i: usize, english: &str) -> String {
    CATALOGS.get(i).and_then(|c| c.get(english)).cloned().unwrap_or_else(|| english.to_string())
}

pub fn tr(english: &str) -> String {
    tr_in(CURRENT.load(Ordering::Relaxed), english)
}

/// [tr] with {0}, {1}, … filled in.
pub fn trf(english: &str, values: &[&str]) -> String {
    let mut out = tr(english);
    for (i, v) in values.iter().enumerate() {
        out = out.replace(&format!("{{{i}}}"), v);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn languages() {
        let none = [None, None, None];
        assert_eq!(resolve("de", &none), 1);
        assert_eq!(resolve("auto", &[None, None, Some("fr_FR.UTF-8".into())]), 2);
        assert_eq!(resolve("auto", &[Some(String::new()), Some("pl_PL".into()), Some("de_DE".into())]), 7);
        assert_eq!(resolve("auto", &[None, None, Some("ja_JP.UTF-8".into())]), 0);
        assert_eq!(resolve("auto", &none), 0);
    }

    /// Every text the bar shows is in every catalog (tools/i18n-keys --check covers the Rust files too).
    #[test]
    fn bar_texts_are_translated() {
        for key in crate::state::TEXTS {
            for (i, code) in LANGUAGES.iter().enumerate().skip(1) {
                assert_ne!(tr_in(i, key), *key, "{code}: {key}");
            }
        }
    }
}
