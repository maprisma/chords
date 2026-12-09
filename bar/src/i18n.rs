//! The bar's texts in the app's 8 languages: the same translations/*.json the window uses
//! (built in), the language from Chords's settings (`auto`: LC_ALL, LC_MESSAGES, LANG).
//! The language and lookup are maprisma-kit-applet's `i18n`; the catalogs are the app's.
use maprisma_kit_applet::i18n::Catalogs;
pub use maprisma_kit_applet::i18n::{LANGUAGES, fill, resolve};

static TEXTS: Catalogs = Catalogs::new([
    include_str!("../../translations/en.json"),
    include_str!("../../translations/de.json"),
    include_str!("../../translations/fr.json"),
    include_str!("../../translations/es.json"),
    include_str!("../../translations/it.json"),
    include_str!("../../translations/pt.json"),
    include_str!("../../translations/nl.json"),
    include_str!("../../translations/pl.json"),
]);

/// Shows the language `setting` means from now on (`auto`: LC_ALL, LC_MESSAGES, LANG).
pub fn set_language(setting: &str) {
    TEXTS.set_language(setting);
}

pub fn current() -> &'static str {
    TEXTS.current()
}

/// [english] in language [i].
pub fn tr_in(i: usize, english: &str) -> String {
    TEXTS.tr_in(i, english)
}

pub fn tr(english: &str) -> String {
    TEXTS.tr(english)
}

/// [tr] with {0}, {1}, … filled in, in one pass (a value holding `{1}` is not filled again).
pub fn trf(english: &str, values: &[&str]) -> String {
    TEXTS.trf(english, values)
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
