//! Comparing names. They are stored in Unicode's composed form (NFC).

use unicode_general_category::{GeneralCategory, get_general_category};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

pub const LONGEST: usize = 200;

/// How a name is stored, without control characters and invisible ones, except where they join
/// emoji. `None` if nothing visible is left or it is too long.
pub fn clean(name: &str) -> Option<String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > LONGEST {
        return None;
    }
    let name: String =
        name.nfc().filter(|&c| is_printable(c) || is_space(c) || c == '\u{200d}').collect();
    let name = name.split(is_space).filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ");
    name.chars().any(|c| is_printable(c) && !is_space(c)).then_some(name)
}

/// Any text without what cannot be seen, and with single spaces.
pub(crate) fn clean_text(text: &str) -> String {
    let text: String = text.chars().filter(|&c| is_printable(c) || is_space(c)).collect();
    text.split(is_space).filter(|word| !word.is_empty()).collect::<Vec<_>>().join(" ")
}

/// Names with the same key are the same.
pub fn key(name: &str) -> String {
    caseless::default_case_fold_str(name)
}

/// For sorting and searching: Äpfel is found as "apfel" and comes before Birnen.
///
/// Not for telling names apart, "Pâté" and "Pate" are different ones.
pub fn fold(text: &str) -> String {
    key(text).nfkd().filter(|&c| !is_combining(c)).collect()
}

/// Like Python's `str.isprintable`, which the server used before.
fn is_printable(c: char) -> bool {
    use GeneralCategory::*;
    c == ' '
        || !matches!(
            get_general_category(c),
            Control
                | Format
                | Surrogate
                | PrivateUse
                | Unassigned
                | LineSeparator
                | ParagraphSeparator
                | SpaceSeparator
        )
}

/// Like Python's `str.isspace`.
pub(crate) fn is_space(c: char) -> bool {
    c.is_whitespace() || ('\u{1c}'..='\u{1f}').contains(&c)
}

fn is_combining(c: char) -> bool {
    // The class of a few marks is 0, and Python keeps those.
    is_combining_mark(c) && unicode_normalization::char::canonical_combining_class(c) != 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cleans() {
        assert_eq!(clean("  Oat \t drink\u{a0}1 l "), Some("Oat drink 1 l".into()));
        assert_eq!(clean("A\u{308}pfel\u{200b}"), Some("Äpfel".into()));
        assert_eq!(clean("👩\u{200d}🍳"), Some("👩\u{200d}🍳".into()));
        for nothing in ["", "  ", "\u{200d}", "\u{200b}", &"x".repeat(201)] {
            assert_eq!(clean(nothing), None, "{nothing:?}");
        }
        assert_eq!(clean(&"ä".repeat(200)), Some("ä".repeat(200)));
    }

    #[test]
    fn folds() {
        assert_eq!(fold("Äpfel"), "apfel");
        assert_eq!(fold("STRAẞE"), "strasse");
        assert_eq!(key("Straße"), key("STRASSE"));
        assert_ne!(key("Pâté"), key("Pate"));
    }
}
