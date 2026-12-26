//! The full-text index of brands and names, for matching the lines of receipts.
//!
//! Receipts shorten words anywhere and write umlauts out: `GOESS.RADL.` is "Gösser Radler". So
//! the names are folded the same way before they are indexed, and the server folds the lines with
//! `receipts.fold`, which has to do the same. Other accents are left to the tokenizer.
//!
//! The index holds no text of its own (`content=''`): a match gives the id of the product. It is
//! built at the end of the first import, like the index of the barcodes, and kept up to date by
//! triggers after that.

use std::collections::BTreeMap;

use rusqlite::Connection;
use rusqlite::functions::{Context, FunctionFlags};
use rusqlite::types::ValueRef;

pub const CREATE: &str = "CREATE VIRTUAL TABLE names USING fts5(
    brands, name,
    content = '', contentless_delete = 1,
    tokenize = 'unicode61 remove_diacritics 2'
)";

/// After the first import. `fold` has to be there wherever something is written.
pub const FILL: &str = "
    INSERT INTO names (rowid, brands, name)
        SELECT id, fold(brands), fold_names(name, names) FROM products;
    INSERT INTO names (names) VALUES ('optimize');
    CREATE TRIGGER names_insert AFTER INSERT ON products BEGIN
        INSERT INTO names (rowid, brands, name)
            VALUES (new.id, fold(new.brands), fold_names(new.name, new.names));
    END;
    CREATE TRIGGER names_update AFTER UPDATE OF id, name, names, brands ON products
    WHEN old.id IS NOT new.id OR old.name IS NOT new.name OR old.names IS NOT new.names
        OR old.brands IS NOT new.brands
    BEGIN
        DELETE FROM names WHERE rowid = old.id;
        INSERT INTO names (rowid, brands, name)
            VALUES (new.id, fold(new.brands), fold_names(new.name, new.names));
    END;
    CREATE TRIGGER names_delete AFTER DELETE ON products BEGIN
        DELETE FROM names WHERE rowid = old.id;
    END;
";

/// In what the receipts of the shops here are, and English. The same as what the rules look for if
/// there is no name in the main language, see `product_info` there.
const LANGUAGES: [&str; 3] = ["de", "fr", "en"];

/// `fold(text)`, and `fold_names(name, names)` with the names in these languages, from JSON.
pub fn register(db: &Connection) -> rusqlite::Result<()> {
    let flags = FunctionFlags::SQLITE_UTF8 | FunctionFlags::SQLITE_DETERMINISTIC;
    db.create_scalar_function("fold", 1, flags, |context: &mut Context<'_>| {
        Ok(fold(text(context.get_raw(0))))
    })?;
    db.create_scalar_function("fold_names", 2, flags, |context: &mut Context<'_>| {
        let others: BTreeMap<String, String> =
            serde_json::from_str(text(context.get_raw(1))).unwrap_or_default();
        let others = LANGUAGES.iter().filter_map(|language| others.get(*language));
        let mut texts = vec![fold(text(context.get_raw(0)))];
        for name in others.map(|name| fold(name)) {
            if !texts.contains(&name) {
                texts.push(name);
            }
        }
        Ok(texts.join(" "))
    })
}

fn text(value: ValueRef<'_>) -> &str {
    match value {
        ValueRef::Text(text) => std::str::from_utf8(text).unwrap_or_default(),
        _ => "",
    }
}

/// Lower case, and ä → ae, ö → oe, ü → ue, ß → ss, also when the dots are a combining character
/// of their own.
pub fn fold(text: &str) -> String {
    let mut folded = String::with_capacity(text.len() + 4);
    let mut last = ' ';
    for c in text.chars() {
        match c {
            'ä' | 'Ä' => folded.push_str("ae"),
            'ö' | 'Ö' => folded.push_str("oe"),
            'ü' | 'Ü' => folded.push_str("ue"),
            'ß' | 'ẞ' => folded.push_str("ss"),
            '\u{308}' if matches!(last, 'a' | 'o' | 'u' | 'A' | 'O' | 'U') => folded.push('e'),
            _ => folded.extend(c.to_lowercase()),
        }
        last = c;
    }
    folded
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn umlauts_are_written_out() {
        assert_eq!(fold("Gösser Natur Radler"), "goesser natur radler");
        assert_eq!(fold("ÄPFEL Grieß"), "aepfel griess");
        assert_eq!(fold("Mu\u{308}sli"), "muesli");
        // The tokenizer takes care of the rest.
        assert_eq!(fold("Crème Brûlée"), "crème brûlée");
    }

    #[test]
    fn index_is_found_by_the_start_of_words() {
        let db = Connection::open_in_memory().unwrap();
        register(&db).unwrap();
        db.execute_batch(&format!(
            "CREATE TABLE products (id INTEGER PRIMARY KEY, name, names, brands);
            {CREATE};
            INSERT INTO products VALUES (1, 'Natur Radler', NULL, 'Gösser');
            {FILL}
            INSERT INTO products VALUES (2, 'Passierte Tomaten', '{{\"en\":\"Passata\",\"it\":\"Pomodoro\"}}', 'REWE Bio');
            INSERT INTO products VALUES (3, 'Crème fraîche', NULL, NULL);"
        ))
        .unwrap();
        let find = |query: &str| -> Vec<i64> {
            let mut statement =
                db.prepare("SELECT rowid FROM names WHERE names MATCH ? ORDER BY rank").unwrap();
            statement.query_map([query], |row| row.get(0)).unwrap().map(Result::unwrap).collect()
        };
        assert_eq!(find("goess* radl*"), [1]);
        assert_eq!(find("rewe* bio* tom* pass*"), [2]);
        assert_eq!(find("creme* fr*"), [3]);
        assert_eq!(find("pomodoro"), [] as [i64; 0]);

        db.execute("UPDATE products SET name = 'Märzen' WHERE id = 1", []).unwrap();
        assert_eq!(find("goess* radl*"), [] as [i64; 0]);
        assert_eq!(find("goess* maer*"), [1]);
        db.execute("UPDATE products SET id = 4 WHERE id = 3", []).unwrap();
        assert_eq!(find("creme*"), [4]);
        db.execute("DELETE FROM products WHERE id = 2", []).unwrap();
        assert_eq!(find("tom*"), [] as [i64; 0]);
    }
}
