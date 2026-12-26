//! The SQLite file. The server only reads it, see `offcopy.py`.

use std::path::Path;
use std::time::Duration;

use rusqlite::{Connection, InterruptHandle, Transaction, TransactionBehavior, params};

use crate::Res;
use crate::names;
use crate::product::Product;

/// Raise it when the tables change. The copy is then made again.
const VERSION: i64 = 3; // Also in offcopy.py

/// Besides the id. `write` fills them in this order.
const COLUMNS: [(&str, &str); 13] = [
    ("code", "VARCHAR NOT NULL"),
    // According to Open Food Facts. 0 if it comes from a product file, which is always right.
    ("modified", "INTEGER NOT NULL"),
    ("lang", "VARCHAR"),
    // In that language, the main one of the package.
    ("name", "VARCHAR"),
    // In others, by language.
    ("names", "JSON"),
    ("brands", "VARCHAR"),
    ("quantity", "VARCHAR"),
    ("amount", "FLOAT"),
    ("unit", "VARCHAR"),
    // Tags are joined with commas, which they cannot contain.
    ("categories", "VARCHAR"),
    ("packaging", "VARCHAR"),
    ("packagings", "JSON"),
    // Language and revision of the picture, `de.7`.
    ("front", "VARCHAR"),
];

macro_rules! insert {
    () => {
        "INSERT INTO products (code, modified, lang, name, names, brands, quantity, amount, unit,
            categories, packaging, packagings, front)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)"
    };
}
macro_rules! update {
    () => {
        "modified = excluded.modified, lang = excluded.lang, name = excluded.name,
        names = excluded.names, brands = excluded.brands, quantity = excluded.quantity,
        amount = excluded.amount, unit = excluded.unit, categories = excluded.categories,
        packaging = excluded.packaging, packagings = excluded.packagings, front = excluded.front"
    };
}
const INSERT: &str = insert!();
/// What is already the same costs little: SQLite does not write a page if nothing in it changes.
const REPLACE: &str = concat!(insert!(), " ON CONFLICT (code) DO UPDATE SET ", update!());
const REPLACE_OLDER: &str = concat!(
    insert!(),
    " ON CONFLICT (code) DO UPDATE SET ",
    update!(),
    " WHERE excluded.modified >= products.modified"
);

/// One row. Times are seconds since 1970, as in the exports.
const STATE: &str = "CREATE TABLE state (
    id INTEGER NOT NULL PRIMARY KEY,
    -- Every change up to here is in the copy. Empty until the first import is complete.
    covered_until INTEGER,
    -- The version of the product files that is in the copy. Empty if there is none.
    version INTEGER,
    -- Products after the last successful run
    count INTEGER NOT NULL,
    started_at INTEGER,
    updated_at INTEGER,
    -- Unsuccessful attempts since the last successful one, and why the last one failed.
    failures INTEGER NOT NULL,
    error VARCHAR,
    -- Of the current run: bytes of all products, or files with changes.
    is_full INTEGER NOT NULL,
    done INTEGER NOT NULL,
    total INTEGER
)";

/// The state when the run started.
#[derive(Clone)]
pub struct Before {
    pub covered_until: Option<i64>,
    pub version: Option<i64>,
    started_at: Option<i64>,
    /// Attempts in a row
    pub failures: i64,
    error: Option<String>,
}

pub struct Copy {
    db: Connection,
    /// During the first import. It could take most of the time to keep the index up to date:
    /// barcodes come in no order, so every batch changes pages everywhere in it.
    has_no_index: bool,
}

impl Copy {
    /// A file that cannot be used is made again.
    pub fn open(path: &Path) -> Res<Self> {
        let db = match Self::connect(path).and_then(|db| Ok(Self::is_usable(&db)?.then_some(db))) {
            Ok(Some(db)) => db,
            _ => Self::create(path)?,
        };
        Ok(Copy { db, has_no_index: false })
    }

    fn connect(path: &Path) -> rusqlite::Result<Connection> {
        let db = Connection::open(path)?;
        db.busy_timeout(Duration::from_secs(10))?;
        db.execute_batch("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL")?;
        names::register(&db)?;
        Ok(db)
    }

    fn is_usable(db: &Connection) -> rusqlite::Result<bool> {
        let version: i64 = db.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        Ok(version == VERSION && db.prepare("SELECT covered_until FROM state")?.exists([])?)
    }

    fn create(path: &Path) -> Res<Connection> {
        for suffix in ["", "-wal", "-shm"] {
            let mut name = path.as_os_str().to_owned();
            name.push(suffix);
            match std::fs::remove_file(&name) {
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                    return Err(error.into());
                }
                _ => {}
            }
        }
        let mut db = Self::connect(path)?;
        let change = writing(&mut db)?;
        change.execute_batch(&create_products())?;
        change.execute_batch(names::CREATE)?;
        change.execute_batch(STATE)?;
        change.execute(
            "INSERT INTO state (id, count, failures, is_full, done) VALUES (1, 0, 0, 1, 0)",
            [],
        )?;
        change.pragma_update(None, "user_version", VERSION)?;
        change.commit()?;
        Ok(db)
    }

    pub fn interrupt_handle(&self) -> InterruptHandle {
        self.db.get_interrupt_handle()
    }

    /// Counted as a failure until it has worked, in case the process is killed.
    pub fn start(&self, now: i64) -> Res<Before> {
        let before = self.db.query_row(
            "SELECT covered_until, version, started_at, failures, error FROM state",
            [],
            |row| {
                Ok(Before {
                    covered_until: row.get(0)?,
                    version: row.get(1)?,
                    started_at: row.get(2)?,
                    failures: row.get(3)?,
                    error: row.get(4)?,
                })
            },
        )?;
        self.db.execute(
            "UPDATE state SET started_at = ?, failures = ?, done = 0, total = NULL,
                error = 'The last update was interrupted.'",
            params![now, before.failures + 1],
        )?;
        Ok(before)
    }

    pub fn stopped(&self, before: &Before) -> Res<()> {
        self.db.execute(
            "UPDATE state SET started_at = ?, failures = ?, error = ?",
            params![before.started_at, before.failures, before.error],
        )?;
        Ok(())
    }

    pub fn failed(&self, error: &str) -> Res<()> {
        self.db.execute("UPDATE state SET error = ?", [error])?;
        Ok(())
    }

    pub fn succeeded(&self, now: i64) -> Res<()> {
        self.db.execute(
            "UPDATE state SET failures = 0, error = NULL, updated_at = ?,
                count = (SELECT count(*) FROM products)",
            [now],
        )?;
        Ok(())
    }

    pub fn set_kind(&self, is_full: bool) -> Res<()> {
        self.db.execute("UPDATE state SET is_full = ?", [is_full])?;
        Ok(())
    }

    pub fn set_progress(&self, done: i64, total: Option<i64>) -> Res<()> {
        self.db
            .prepare_cached("UPDATE state SET done = ?, total = ?")?
            .execute(params![done, total])?;
        Ok(())
    }

    pub fn set_covered(&self, until: i64) -> Res<()> {
        self.db.execute("UPDATE state SET covered_until = ?", [until])?;
        Ok(())
    }

    pub fn set_version(&self, version: i64) -> Res<()> {
        self.db.execute("UPDATE state SET version = ?", [version])?;
        Ok(())
    }

    pub fn count(&self) -> Res<i64> {
        Ok(self.db.query_row("SELECT count FROM state", [], |row| row.get(0))?)
    }

    /// Products of a difference between two versions, or of the base for a new copy.
    pub fn store(&mut self, products: &[Product]) -> Res<()> {
        let is_first = self.has_no_index;
        let change = writing(&mut self.db)?;
        for product in products {
            if product.deleted {
                delete(&change, &product.code)?;
            } else {
                let sql = if is_first { INSERT } else { REPLACE };
                write(&change, sql, product, 0)?;
            }
        }
        Ok(change.commit()?)
    }

    /// Products of Open Food Facts itself, with the time of their last change. The export can be
    /// older than what is here already.
    pub fn store_newer(&mut self, products: &[(Product, i64)]) -> Res<()> {
        let is_first = self.has_no_index;
        let change = writing(&mut self.db)?;
        for (product, modified) in products {
            if product.deleted {
                delete(&change, &product.code)?;
            } else {
                let sql = if is_first { INSERT } else { REPLACE_OLDER };
                write(&change, sql, product, *modified)?;
            }
        }
        Ok(change.commit()?)
    }

    /// Products of the base, for a copy that has some. The base is sorted, so everything between
    /// two of its barcodes is gone. `after` is the last one before these. `None` for `products`
    /// means that there are no more.
    pub fn store_all(&mut self, after: &str, products: Option<&[Product]>) -> Res<()> {
        let change = writing(&mut self.db)?;
        let products = products.unwrap_or_default();
        // Greater than all barcodes
        let last = products.last().map_or("~", |product| &product.code);
        let old: Vec<String> = change
            .prepare_cached("SELECT code FROM products WHERE code > ? AND code <= ?")?
            .query_map([after, last], |row| row.get(0))?
            .collect::<Result<_, _>>()?;
        for code in old {
            if products.binary_search_by(|product| product.code.cmp(&code)).is_err() {
                delete(&change, &code)?;
            }
        }
        for product in products {
            write(&change, REPLACE, product, 0)?;
        }
        Ok(change.commit()?)
    }

    /// Empty the copy for the first import. The server does not use it until that is complete.
    pub fn start_over(&mut self) -> Res<()> {
        let change = writing(&mut self.db)?;
        // The triggers of the index go with the table.
        change.execute_batch(&format!(
            "DROP TABLE products; {}; DROP TABLE names; {}",
            create_products(),
            names::CREATE
        ))?;
        change.commit()?;
        self.has_no_index = true;
        Ok(())
    }

    /// All products are there, with all changes up to `covered_until`. `version` is that of the
    /// product files, if they come from there.
    ///
    /// Of a barcode that is there several times, the newest row stays, and the last of those that
    /// are equally new, as `REPLACE_OLDER` does it.
    pub fn finish_all(&mut self, covered_until: i64, version: Option<i64>) -> Res<()> {
        let change = writing(&mut self.db)?;
        if self.has_no_index {
            change.execute_batch("CREATE INDEX products_code ON products (code)")?;
            change.execute_batch(
                "DELETE FROM products WHERE id IN (
                    SELECT id FROM (
                        SELECT id, row_number() OVER (
                            PARTITION BY code ORDER BY modified DESC, id DESC
                        ) AS place
                        FROM products WHERE code IN (
                            SELECT code FROM products GROUP BY code HAVING count(*) > 1
                        )
                    ) WHERE place > 1
                )",
            )?;
            change.execute_batch(
                "DROP INDEX products_code; CREATE UNIQUE INDEX products_code ON products (code)",
            )?;
            change.execute_batch(names::FILL)?;
        }
        change.execute(
            "UPDATE state SET covered_until = ?, version = coalesce(?, version)",
            params![covered_until, version],
        )?;
        change.commit()?;
        self.has_no_index = false;
        Ok(())
    }
}

fn writing(db: &mut Connection) -> rusqlite::Result<Transaction<'_>> {
    db.transaction_with_behavior(TransactionBehavior::Immediate)
}

/// Without the index on the barcode, see `Copy::finish_all`.
fn create_products() -> String {
    let columns: Vec<_> = COLUMNS.iter().map(|(name, kind)| format!("{name} {kind}")).collect();
    format!("CREATE TABLE products (id INTEGER NOT NULL PRIMARY KEY, {})", columns.join(", "))
}

fn write(change: &Transaction<'_>, sql: &str, product: &Product, modified: i64) -> Res<()> {
    let names = product.names();
    let json = |is_empty: bool, text: serde_json::Result<String>| {
        if is_empty { Ok(None) } else { text.map(Some) }
    };
    let tags = |tags: &[String]| (!tags.is_empty()).then(|| tags.join(","));
    change.prepare_cached(sql)?.execute(params![
        product.code,
        modified,
        product.lang,
        product.product_name,
        json(names.is_empty(), serde_json::to_string(&names))?,
        product.brands,
        product.quantity,
        product.product_quantity,
        product.product_quantity_unit,
        tags(&product.categories_tags),
        tags(&product.packaging_tags),
        json(product.packagings.is_empty(), serde_json::to_string(&product.packagings))?,
        product.front,
    ])?;
    Ok(())
}

fn delete(change: &Transaction<'_>, code: &str) -> Res<()> {
    change.prepare_cached("DELETE FROM products WHERE code = ?")?.execute([code])?;
    Ok(())
}
