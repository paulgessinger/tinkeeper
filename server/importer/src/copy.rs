//! The SQLite file. The server only reads it, see `offcopy.py`.

use std::path::Path;
use std::time::Duration;

use rusqlite::types::{Assign, ToSql};
use rusqlite::{
    Connection, InterruptHandle, Transaction, TransactionBehavior, params, params_from_iter,
};

use crate::Res;
use crate::convert::{Row, Value};
use crate::names;

/// Raise it when the tables change. The copy is then made again.
const VERSION: i64 = 2;

/// Besides the id. Nothing is ever deleted, so the highest id is the number of products.
/// `convert.rs` fills them by position.
pub const COLUMNS: [(&str, &str); 28] = [
    ("code", "VARCHAR NOT NULL"),
    ("modified", "INTEGER NOT NULL"),
    // In the main language of the package. The export does not have it: its names are English
    // where there is an English one.
    ("name", "VARCHAR"),
    ("name_en", "VARCHAR"),
    ("brands", "VARCHAR"),
    ("quantity", "VARCHAR"),
    ("amount", "FLOAT"),
    ("unit", "VARCHAR"),
    // Tags are joined with commas, which they cannot contain.
    ("categories", "VARCHAR"),
    ("packaging", "VARCHAR"),
    // Only the daily changes have these.
    ("packagings", "JSON"),
    ("picture", "VARCHAR"),
    // Not used yet.
    ("ingredients", "VARCHAR"),
    ("allergens", "VARCHAR"),
    ("traces", "VARCHAR"),
    ("additives", "VARCHAR"),
    ("labels", "VARCHAR"),
    ("serving_size", "VARCHAR"),
    ("nutriscore", "VARCHAR"),
    ("nova", "INTEGER"),
    // Per 100 g or 100 ml.
    ("energy_kj", "FLOAT"),
    ("fat", "FLOAT"),
    ("saturated_fat", "FLOAT"),
    ("carbohydrates", "FLOAT"),
    ("sugars", "FLOAT"),
    ("fiber", "FLOAT"),
    ("proteins", "FLOAT"),
    ("salt", "FLOAT"),
];

/// One row. Times are seconds since 1970, as in the exports.
const STATE: &str = "CREATE TABLE state (
    id INTEGER NOT NULL PRIMARY KEY,
    -- Every change up to here is in the copy. Empty until the first import is complete.
    covered_until INTEGER,
    started_at INTEGER,
    updated_at INTEGER,
    -- Unsuccessful attempts since the last successful one, and why the last one failed.
    failures INTEGER NOT NULL,
    error VARCHAR,
    -- Of the current run: bytes of the export, or files with changes.
    is_full INTEGER NOT NULL,
    done INTEGER NOT NULL,
    total INTEGER
)";

impl ToSql for Value {
    fn to_sql(&self, assign: Assign) -> rusqlite::Result<()> {
        match self {
            Value::Null => assign.assign_null(),
            Value::Integer(value) => assign.assign_int(*value),
            Value::Real(value) => assign.assign_real(*value),
            Value::Text(value) => value.to_sql(assign),
        }
    }
}

/// The state when the run started.
#[derive(Clone)]
pub struct Before {
    pub covered_until: Option<i64>,
    started_at: Option<i64>,
    failures: i64,
    error: Option<String>,
}

pub struct Copy {
    db: Connection,
    upsert: String,
    insert: String,
    /// During the first import. It would take most of the time to keep the index up to date:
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
        Ok(Copy { db, upsert: upsert(), insert: insert(), has_no_index: false })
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
        change
            .execute("INSERT INTO state (id, failures, is_full, done) VALUES (1, 0, 1, 0)", [])?;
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
            "SELECT covered_until, started_at, failures, error FROM state",
            [],
            |row| {
                Ok(Before {
                    covered_until: row.get(0)?,
                    started_at: row.get(1)?,
                    failures: row.get(2)?,
                    error: row.get(3)?,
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
        self.db.execute("UPDATE state SET failures = 0, error = NULL, updated_at = ?", [now])?;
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

    pub fn set_covered(&self, until: i64, done: i64) -> Res<()> {
        self.db.execute("UPDATE state SET covered_until = ?, done = ?", [until, done])?;
        Ok(())
    }

    pub fn count(&self) -> Res<i64> {
        Ok(self.db.query_row("SELECT coalesce(max(id), 0) FROM products", [], |row| row.get(0))?)
    }

    pub fn store(&mut self, rows: &[Row], progress: Option<(i64, Option<i64>)>) -> Res<()> {
        let change = writing(&mut self.db)?;
        {
            let sql = if self.has_no_index { &self.insert } else { &self.upsert };
            let mut statement = change.prepare_cached(sql)?;
            for row in rows {
                statement.execute(params_from_iter(row))?;
            }
            if let Some((done, total)) = progress {
                change
                    .prepare_cached("UPDATE state SET done = ?, total = ?")?
                    .execute(params![done, total])?;
            }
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

    /// Of a barcode that is there several times, the newest row stays, and the last of those that
    /// are equally new. That is what the upsert does.
    pub fn finish_export(&mut self, covered_until: i64) -> Res<()> {
        let change = writing(&mut self.db)?;
        if self.has_no_index {
            change.execute_batch("CREATE INDEX products_code ON products (code)")?;
            let older: Vec<i64> = change
                .prepare(
                    "SELECT id FROM (
                        SELECT id, row_number() OVER (
                            PARTITION BY code ORDER BY modified DESC, id DESC
                        ) AS place
                        FROM products WHERE code IN (
                            SELECT code FROM products GROUP BY code HAVING count(*) > 1
                        )
                    ) WHERE place > 1 ORDER BY id DESC",
                )?
                .query_map([], |row| row.get(0))?
                .collect::<Result<_, _>>()?;
            // The last row fills the gap, because the highest id is the number of products. The
            // highest is deleted first, so that none of the others is the one that moves.
            for id in older {
                change.execute("DELETE FROM products WHERE id = ?", [id])?;
                change.execute(
                    "UPDATE products SET id = ?1
                     WHERE id = (SELECT max(id) FROM products) AND id > ?1",
                    [id],
                )?;
            }
            change.execute_batch(
                "DROP INDEX products_code; CREATE UNIQUE INDEX products_code ON products (code)",
            )?;
            change.execute_batch(names::FILL)?;
        }
        change.execute("UPDATE state SET covered_until = ?", [covered_until])?;
        change.commit()?;
        self.has_no_index = false;
        Ok(())
    }
}

fn writing(db: &mut Connection) -> rusqlite::Result<Transaction<'_>> {
    db.transaction_with_behavior(TransactionBehavior::Immediate)
}

/// Without the index on the barcode, see `Copy::finish_export`.
fn create_products() -> String {
    let columns: Vec<_> = COLUMNS.iter().map(|(name, kind)| format!("{name} {kind}")).collect();
    format!("CREATE TABLE products (id INTEGER NOT NULL PRIMARY KEY, {})", columns.join(", "))
}

fn insert() -> String {
    let names = COLUMNS.map(|(name, _)| name).join(", ");
    let places = ["?"; COLUMNS.len()].join(", ");
    format!("INSERT INTO products ({names}) VALUES ({places})")
}

fn upsert() -> String {
    let new = COLUMNS[1..].iter().map(|(name, _)| match *name {
        // What the export does not have stays as the changes said.
        "name" | "packagings" => (name, format!("coalesce(excluded.{name}, products.{name})")),
        _ => (name, format!("excluded.{name}")),
    });
    let set: Vec<_> = new.map(|(name, new)| format!("{name} = {new}")).collect();
    // The export can be older than the changes that are already here. Rows that are already the
    // same cost little: SQLite does not write a page if nothing in it changes.
    format!(
        "{} ON CONFLICT (code) DO UPDATE SET {} WHERE excluded.modified >= products.modified",
        insert(),
        set.join(", ")
    )
}
