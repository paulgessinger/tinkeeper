//! Makes the product files that Tinkeeper publishes every night, see `api/products.md`.
//!
//! It reads those of the last time, and what Open Food Facts has changed since. About once a month
//! it reads all products, which also shows what was deleted. The result is a folder. Sending it to
//! the registry is up to `.github/workflows/products.yml`.
//!
//! Everything is compared in a database in that folder, of about 2 GB.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

use rusqlite::{Connection, params};

use offimport::convert::Record;
use offimport::download::{Damaged, Source};
use offimport::exports::{self, DATA};
use offimport::files::{self, EMPTY_CONFIG, Layer, Published, Writer};
use offimport::product::Product;
use offimport::registry::Registry;
use offimport::{DAY, REGISTRY, Res, seconds_now, tag};

/// Goes up when `convert.rs` makes something else of the same record. Then all products are read,
/// and everybody loads the new base.
const CONTENTS: i64 = 1;

/// Areas, and which products are in them. The first one has all, for the servers.
const AREAS: [(&str, Option<&str>); 5] = [
    ("world", None),
    ("de", Some("en:germany")),
    ("at", Some("en:austria")),
    ("ch", Some("en:switzerland")),
    ("fr", Some("en:france")),
];

/// How often all products are read
const COMPLETE_AFTER: i64 = 30 * DAY;
/// Differences of one day stay for that long. Then seven of them become one.
const DAILY: i64 = 14 * DAY;
const WEEK: i64 = 7 * DAY;
/// Who has not asked for that long loads the base.
const KEPT: i64 = 90 * DAY;
/// If there are fewer products than this part of what there was, the export is probably broken.
const EXPECTED: f64 = 0.9;

/// The token of the workflow. It can read files that are not public yet.
const PASSWORD: &str = "TINKEEPER_REGISTRY_PASSWORD";

struct Options {
    folder: PathBuf,
    /// Read all products, even if that is not due
    is_complete: bool,
    /// Do not look at what was published before. Everybody then loads the new base.
    starts_over: bool,
    /// The others are for tests.
    registry: String,
    source: String,
    first_delay: Duration,
    now: i64,
}

fn options() -> Res<Options> {
    let mut folder = None;
    let mut options = Options {
        folder: PathBuf::new(),
        is_complete: false,
        starts_over: false,
        registry: REGISTRY.to_owned(),
        source: DATA.to_owned(),
        first_delay: Duration::from_secs(2),
        now: seconds_now(),
    };
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        let mut value = || args.next().ok_or_else(|| format!("{arg} needs a value"));
        match arg.as_str() {
            "--complete" => options.is_complete = true,
            "--start-over" => options.starts_over = true,
            "--registry" => options.registry = value()?,
            "--source" => options.source = value()?,
            "--first-delay" => options.first_delay = Duration::from_secs_f64(value()?.parse()?),
            "--now" => options.now = value()?.parse()?,
            _ if arg.starts_with("--") => return Err(format!("Unknown option {arg}").into()),
            _ => folder = Some(PathBuf::from(arg)),
        }
    }
    options.folder =
        folder.ok_or("Usage: tinkeeper-offpublish FOLDER [--complete] [--start-over]")?;
    Ok(options)
}

fn main() -> ExitCode {
    match options().and_then(|options| run(&options)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn run(options: &Options) -> Res<()> {
    let password = std::env::var(PASSWORD).ok().filter(|password| !password.is_empty());
    let registry = Registry::new(&options.registry, password, options.first_delay);
    let source = Source::new(&options.source, None, options.first_delay);
    fs::create_dir_all(options.folder.join("blobs"))?;
    let mut work = Work::create(&options.folder.join("work.sqlite3"))?;

    let mut before = Vec::new();
    for (area, _) in AREAS {
        // Only "there is none" is a reason to start with nothing. An error ends the program.
        let published = if options.starts_over { None } else { registry.published(&tag(area))? };
        before.push(published.filter(|published| published.contents == CONTENTS));
    }

    let changes = exports::changes(&source)?;
    // The oldest of all areas. `None` if one of them has nothing yet.
    let oldest = |time: fn(&Published) -> i64| {
        before.iter().map(|published| published.as_ref().map(time)).min().flatten()
    };
    let is_due = oldest(|published| published.complete)
        .is_none_or(|complete| options.now - complete >= COMPLETE_AFTER);
    let mut covered = oldest(|published| published.covered);
    let mut needed = exports::since(covered, &changes);
    let is_complete = options.is_complete || is_due || needed.is_none();
    if is_complete {
        println!("Reading all products");
        let mut store = work.storing()?;
        let until = exports::read_all(&source, |record, _| store.add(record))?;
        store.finish()?;
        covered = Some(until);
        needed = exports::since(covered, &changes);
    }
    let needed = needed.ok_or("Open Food Facts does not have all changes since its export.")?;
    if needed.is_empty() && !is_complete {
        println!("There are no new changes.");
        // Only the lists, as what they say about themselves can be different now.
        fs::write(options.folder.join("blobs").join(files::empty_hash()), EMPTY_CONFIG)?;
        for ((area, _), published) in AREAS.iter().zip(before) {
            if let Some(published) = published {
                work.write_list(options, area, &published)?;
            }
        }
        return Ok(());
    }
    for file in needed {
        let mut store = work.storing()?;
        file.read(&source, |record| store.add(record))?;
        store.finish()?;
        covered = Some(file.end);
    }
    let covered = covered.ok_or("There are no changes.")?;

    fs::write(options.folder.join("blobs").join(files::empty_hash()), EMPTY_CONFIG)?;
    for ((number, (area, _)), before) in (0..).zip(AREAS).zip(before) {
        let area = Area { name: area, number, registry: &registry, options };
        let complete = if is_complete {
            options.now
        } else {
            before.as_ref().map_or(options.now, |before| before.complete)
        };
        let files = area.make(&mut work, before, is_complete)?;
        let published = Published { covered, complete, contents: CONTENTS, ..files };
        work.write_list(options, area.name, &published)?;
    }
    drop(work);
    fs::remove_file(options.folder.join("work.sqlite3"))?;
    Ok(())
}

/// The database in which the products are compared
struct Work(Connection);

impl Work {
    fn create(path: &Path) -> Res<Self> {
        let _ = fs::remove_file(path);
        let db = Connection::open(path)?;
        db.execute_batch(
            "PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF; PRAGMA cache_size = -1000000;
            -- What Open Food Facts says now. Each bit of `areas` is one of `AREAS`.
            CREATE TABLE found (
                code TEXT PRIMARY KEY, modified INTEGER, areas INTEGER, line TEXT
            ) WITHOUT ROWID;
            -- What was published, by the number of the area
            CREATE TABLE published (
                area INTEGER, code TEXT, line TEXT, PRIMARY KEY (area, code)
            ) WITHOUT ROWID;",
        )?;
        Ok(Work(db))
    }

    fn write_list(&self, options: &Options, area: &str, published: &Published) -> Res<()> {
        let manifest = published.manifest(area, &self.date(options.now)?);
        let path = options.folder.join(format!("{}.json", tag(area)));
        Ok(fs::write(path, serde_json::to_vec_pretty(&manifest)?)?)
    }

    fn date(&self, time: i64) -> Res<String> {
        let sql = "SELECT strftime('%Y-%m-%dT%H:%M:%SZ', ?, 'unixepoch')";
        Ok(self.0.query_row(sql, [time], |row| row.get(0))?)
    }

    fn storing(&mut self) -> Res<Storing<'_>> {
        self.0.execute_batch("BEGIN")?;
        Ok(Storing(&self.0))
    }

    fn store_published(&self, area: i64, line: &[u8]) -> Res<()> {
        let product: Product =
            serde_json::from_slice(line).map_err(|_| Damaged("A product file cannot be read."))?;
        if product.deleted {
            self.0
                .prepare_cached("DELETE FROM published WHERE area = ? AND code = ?")?
                .execute(params![area, product.code])?;
        } else {
            self.0
                .prepare_cached("INSERT OR REPLACE INTO published VALUES (?, ?, ?)")?
                .execute(params![area, product.code, str::from_utf8(line)?])?;
        }
        Ok(())
    }

    fn count(&self, sql: &str, area: i64) -> Res<i64> {
        Ok(self.0.query_row(sql, [area], |row| row.get(0))?)
    }
}

/// Many products at once
struct Storing<'a>(&'a Connection);

impl Storing<'_> {
    /// Of the same barcode, the newest record counts.
    fn add(&mut self, record: Record) -> Res<()> {
        let sold_in = |area: Option<&str>| {
            area.is_none_or(|country| record.countries.iter().any(|other| other == country))
        };
        let areas =
            (0..).zip(AREAS).filter(|(_, (_, country))| record.is_food && sold_in(*country));
        let areas: i64 = areas.map(|(number, _)| 1 << number).sum();
        self.0
            .prepare_cached(
                "INSERT INTO found VALUES (?, ?, ?, ?) ON CONFLICT DO UPDATE
                SET modified = excluded.modified, areas = excluded.areas, line = excluded.line
                WHERE excluded.modified >= modified",
            )?
            .execute(params![
                record.product.code,
                record.modified,
                areas,
                record.product.write()
            ])?;
        Ok(())
    }

    fn finish(self) -> Res<()> {
        Ok(self.0.execute_batch("COMMIT")?)
    }
}

struct Area<'a> {
    name: &'static str,
    number: i64,
    registry: &'a Registry,
    options: &'a Options,
}

impl Area<'_> {
    /// Write the new files. `covered` and the others are up to the caller.
    fn make(
        &self,
        work: &mut Work,
        before: Option<Published>,
        is_complete: bool,
    ) -> Res<Published> {
        let Some(mut published) = before else {
            return self.start(work);
        };
        // Later than all before, whatever the clock says.
        let to = self.options.now.max(published.newest() + 1);
        for layer in published.needed(None) {
            let file = self.load(layer)?;
            work.0.execute_batch("BEGIN")?;
            let mut lines = files::lines(&file)?;
            while let Some(line) = lines.next_line()? {
                work.store_published(self.number, line)?;
            }
            work.0.execute_batch("COMMIT")?;
        }
        if is_complete {
            let was = work.count("SELECT count(*) FROM published WHERE area = ?", self.number)?;
            let is = work.count("SELECT count(*) FROM found WHERE areas >> ? & 1", self.number)?;
            if (is as f64) < was as f64 * EXPECTED {
                return Err(format!(
                    "Open Food Facts has {is} products for {}, after {was} before. That looks \
                     wrong. If it is right, start over.",
                    self.name
                )
                .into());
            }
        }

        let (count, difference) =
            self.write_difference(work, published.newest(), to, is_complete)?;
        published.steps.extend(difference);
        if is_complete {
            published.base = self.write_base(work, to)?;
        }
        println!("{}: {count} products changed", self.name);
        self.tidy_up(&mut published)?;
        Ok(published)
    }

    fn start(&self, work: &Work) -> Res<Published> {
        let base = self.write_base(work, self.options.now)?;
        println!("{}: a new start, {:.1} MB", self.name, base.size as f64 / 1e6);
        Ok(Published { base, steps: Vec::new(), covered: 0, complete: 0, contents: CONTENTS })
    }

    fn write_base(&self, work: &Work, to: i64) -> Res<Layer> {
        let sql = "SELECT line FROM found WHERE areas >> ? & 1 ORDER BY code";
        let mut statement = work.0.prepare(sql)?;
        let mut rows = statement.query([self.number])?;
        let mut lines = 0;
        let layer = self.write(None, to, |writer| {
            while let Some(row) = rows.next()? {
                writer.write(row.get_ref(0)?.as_str()?)?;
                lines += 1;
            }
            Ok(())
        })?;
        if lines == 0 {
            return Err(format!("Open Food Facts has no products for {}.", self.name).into());
        }
        Ok(layer)
    }

    /// What is different now, and how much that is. `None` if nothing is.
    fn write_difference(
        &self,
        work: &Work,
        from: i64,
        to: i64,
        is_complete: bool,
    ) -> Res<(i64, Option<Layer>)> {
        // A product that was not found can only be deleted if all products were read.
        let mut statement = work.0.prepare(
            "SELECT found.code AS code, found.line AS line
                FROM found LEFT JOIN published ON area = ?1 AND published.code = found.code
                WHERE areas >> ?1 & 1 AND published.line IS NOT found.line
            UNION ALL
            SELECT published.code, NULL
                FROM published LEFT JOIN found ON found.code = published.code
                WHERE area = ?1 AND iif(found.code IS NULL, ?2, NOT areas >> ?1 & 1)
            ORDER BY 1",
        )?;
        let mut rows = statement.query(params![self.number, is_complete])?;
        let mut count = 0;
        let layer = self.write(Some(from), to, |writer| {
            while let Some(row) = rows.next()? {
                match row.get_ref(1)?.as_str_or_null()? {
                    Some(line) => writer.write(line)?,
                    None => writer.write(&Product::deleted(row.get_ref(0)?.as_str()?).write())?,
                }
                count += 1;
            }
            Ok(())
        })?;
        if count == 0 {
            fs::remove_file(self.path(&layer.hash))?;
            return Ok((0, None));
        }
        Ok((count, Some(layer)))
    }

    /// So that there are never many files: daily ones become weekly ones, and those that are too
    /// old go.
    fn tidy_up(&self, published: &mut Published) -> Res<()> {
        let (now, base) = (self.options.now, published.base.to);
        published.steps.retain(|step| step.to > now - KEPT || step.to > base);
        while let Some(range) = week(&published.steps, now) {
            let week = &published.steps[range.clone()];
            let mut products = BTreeMap::new();
            for step in week {
                let mut lines = files::lines(&self.load(step)?)?;
                while let Some(line) = lines.next_line()? {
                    let product: Product = serde_json::from_slice(line)
                        .map_err(|_| Damaged("A product file cannot be read."))?;
                    products.insert(product.code, str::from_utf8(line)?.to_owned());
                }
            }
            let (from, to) = (week[0].from, week[week.len() - 1].to);
            let layer = self.write(from, to, |writer| {
                Ok(products.values().try_for_each(|line| writer.write(line))?)
            })?;
            published.steps.splice(range, [layer]);
        }
        Ok(())
    }

    fn path(&self, hash: &str) -> PathBuf {
        self.options.folder.join("blobs").join(hash)
    }

    fn write(
        &self,
        from: Option<i64>,
        to: i64,
        fill: impl FnOnce(&mut Writer) -> Res<()>,
    ) -> Res<Layer> {
        let path = self.path("new");
        let mut writer = Writer::create(&path)?;
        fill(&mut writer)?;
        writer.finish()?;
        let hash = files::hash(File::open(&path)?)?;
        let size = path.metadata()?.len();
        fs::rename(&path, self.path(&hash))?;
        Ok(Layer { hash, size, from, to })
    }

    /// A file that was published before, or has just been written.
    fn load(&self, layer: &Layer) -> Res<PathBuf> {
        let new = self.path(&layer.hash);
        if new.exists() {
            return Ok(new);
        }
        let folder = self.options.folder.join("before");
        let path = folder.join(&layer.hash);
        if !path.exists() {
            fs::create_dir_all(folder)?;
            self.registry.store(&tag(self.name), layer, &path, |_| Ok(()))?;
        }
        Ok(path)
    }
}

/// The oldest differences of single days that are a week together, if they are old enough.
fn week(steps: &[Layer], now: i64) -> Option<std::ops::Range<usize>> {
    let length = |step: &Layer| step.to - step.from.unwrap_or(step.to);
    // The nightly job does not start at exactly the same time.
    let almost = WEEK - DAY / 2;
    let start = steps.iter().position(|step| length(step) < almost)?;
    let end = (start + 1..steps.len())
        .find(|end| steps[*end].to - steps[start].from.unwrap_or(steps[start].to) >= almost)?;
    (steps[end].to <= now - DAILY).then_some(start..end + 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn old_differences_become_weekly_ones() {
        // The job starts up to an hour later each day.
        let time = |day: i64| day * DAY + (day * 997) % 3600;
        let mut steps: Vec<Layer> = Vec::new();
        let mut most = 0;
        for day in 1..200 {
            let now = time(day);
            steps.push(Layer { hash: String::new(), size: 0, from: Some(time(day - 1)), to: now });
            steps.retain(|step| step.to > now - KEPT);
            while let Some(range) = week(&steps, now) {
                assert!((2..=8).contains(&range.len()));
                let (from, to) = (steps[range.start].from, steps[range.end - 1].to);
                steps.splice(range, [Layer { hash: String::new(), size: 0, from, to }]);
            }
            assert!(steps.windows(2).all(|pair| pair[1].from == Some(pair[0].to)));
            most = most.max(steps.len());
            // Each of the last 14 days has its own.
            assert!(steps.iter().rev().take(14).all(|step| step.to - step.from.unwrap() < 2 * DAY));
        }
        assert!((20..=35).contains(&most), "{most}");
        assert!(steps[0].from.unwrap() <= time(199 - 83));
    }

    #[test]
    fn a_long_break_needs_no_merging() {
        let step = |from, to| Layer { hash: String::new(), size: 0, from: Some(from), to };
        let steps = [step(0, 30 * DAY), step(30 * DAY, 31 * DAY), step(31 * DAY, 60 * DAY)];
        assert_eq!(week(&steps[..2], 100 * DAY), None);
        assert_eq!(week(&steps, 100 * DAY), Some(1..3));
    }
}
