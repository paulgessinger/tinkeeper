//! Fills the local copy of Open Food Facts from its exports.
//!
//! The server starts this every day (`offcopy.py`) and reads the file that it makes. It is a
//! program of its own because the export is several gigabytes, and the server has little memory:
//! everything is read as a stream, and nothing is kept but one batch of rows.
//!
//! What is stored are the original values, so that they can be converted again.

mod convert;
mod copy;
mod download;
mod downloads;
mod names;

use std::error::Error;
use std::fs::File;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use convert::{Header, Row};
use copy::{Before, Copy};
use download::{Damaged, Export, Lines, Source};
use downloads::Downloads;

/// Errors are for administrators: the server page shows them.
type Res<T> = Result<T, Box<dyn Error + Send + Sync>>;

const DATA: &str = "https://static.openfoodfacts.org/data";
const EXPORT: &str = "en.openfoodfacts.org.products.csv.gz";
/// Rows in memory at once.
const BATCH: usize = 500;
const SPACE_NEEDED: u64 = 4 << 30;
const DAY: i64 = 86400;
/// A setting of the server, which passes on its environment. As an option, other users of the
/// machine could see it.
const CONTACT: &str = "TINKEEPER_OPENFOODFACTS_CONTACT";

struct Options {
    path: PathBuf,
    /// Where the export is kept, see `downloads.rs`
    downloads: Option<PathBuf>,
    /// Sent to Open Food Facts. The server has checked it.
    contact: Option<String>,
    /// The others are for tests.
    source: String,
    space_needed: u64,
    first_delay: Duration,
}

fn options() -> Res<Options> {
    let mut path = None;
    let mut options = Options {
        path: PathBuf::new(),
        downloads: None,
        contact: std::env::var(CONTACT).ok().filter(|contact| !contact.is_empty()),
        source: DATA.to_owned(),
        space_needed: SPACE_NEEDED,
        first_delay: Duration::from_secs(2),
    };
    let mut args = std::env::args_os().skip(1);
    while let Some(arg) = args.next() {
        let name = arg.to_str().filter(|arg| arg.starts_with("--"));
        let Some(name) = name else {
            path = Some(PathBuf::from(arg));
            continue;
        };
        let value = args.next().and_then(|value| value.into_string().ok());
        let value = value.ok_or_else(|| format!("{name} needs a value"))?;
        match name {
            "--downloads" => options.downloads = Some(PathBuf::from(value)),
            "--source" => options.source = value,
            "--space-needed" => options.space_needed = value.parse()?,
            "--first-delay" => options.first_delay = Duration::from_secs_f64(value.parse()?),
            _ => return Err(format!("Unknown option {name}").into()),
        }
    }
    options.path = path.ok_or("Usage: tinkeeper-offimport FILE [--downloads FOLDER]")?;
    Ok(options)
}

fn main() -> ExitCode {
    match options().and_then(|options| run(&options)) {
        Ok(count) => {
            println!("Open Food Facts: {count} products");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("Open Food Facts: {error}");
            ExitCode::FAILURE
        }
    }
}

/// Import the export if there is no complete copy, then all changes since.
fn run(options: &Options) -> Res<i64> {
    let folder = match options.path.parent() {
        Some(folder) if !folder.as_os_str().is_empty() => folder,
        _ => Path::new("."),
    };
    std::fs::create_dir_all(folder)?;
    // SQLite sorts the index in temporary files. In the container, /tmp takes memory.
    // SAFETY: there are no other threads yet.
    unsafe { std::env::set_var("SQLITE_TMPDIR", folder) };
    let _lock = lock(&options.path.with_extension("lock"))?;

    let copy = Copy::open(&options.path)?;
    let before = copy.start(seconds_now())?;
    let interrupt = copy.interrupt_handle();
    let copy = Arc::new(Mutex::new(copy));
    let is_stopping = Arc::new(AtomicBool::new(false));
    // The server ends it this way when it stops.
    ctrlc::set_handler({
        let (copy, before, is_stopping) = (copy.clone(), before.clone(), is_stopping.clone());
        move || {
            is_stopping.store(true, Ordering::SeqCst);
            interrupt.interrupt();
            // Stopped on purpose, so it can start again at once.
            let _ = access(&copy).stopped(&before);
            eprintln!("Open Food Facts: stopped");
            std::process::exit(1);
        }
    })?;

    let result = update(options, folder, &copy, &before);
    if is_stopping.load(Ordering::SeqCst) {
        loop {
            thread::park(); // The handler ends the process.
        }
    }
    let copy = access(&copy);
    match result {
        Ok(()) => {
            copy.succeeded(seconds_now())?;
            copy.count()
        }
        Err(error) => {
            let _ = copy.failed(&error.to_string());
            Err(error)
        }
    }
}

fn access(copy: &Mutex<Copy>) -> MutexGuard<'_, Copy> {
    copy.lock().unwrap_or_else(PoisonError::into_inner)
}

/// One process at a time. The lock lasts until the file is closed.
fn lock(path: &Path) -> Res<File> {
    let file = File::options().create(true).append(true).open(path)?;
    for _ in 0..10 {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            // The server page also takes the lock for a moment, to see if it is free.
            Err(std::fs::TryLockError::WouldBlock) => thread::sleep(Duration::from_millis(100)),
            Err(std::fs::TryLockError::Error(error)) => return Err(error.into()),
        }
    }
    Err("An update is running already".into())
}

fn seconds(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH).map_or(0, |time| time.as_secs() as i64)
}

fn seconds_now() -> i64 {
    seconds(SystemTime::now())
}

fn update(options: &Options, folder: &Path, copy: &Mutex<Copy>, before: &Before) -> Res<()> {
    let source = Source::new(&options.source, options.contact.as_deref(), options.first_delay);
    let changes = parse_changes(&source.text("delta/index.txt")?);
    if changes.is_empty() {
        return Err("Open Food Facts does not list any changes.".into());
    }
    let mut covered = before.covered_until;
    let mut needed = changes_since(covered, &changes);
    access(copy).set_kind(needed.is_none())?;
    let downloads = options.downloads.as_deref().map(|folder| Downloads { folder });
    // Of use as long as Open Food Facts still has all changes since.
    let is_outdated = |downloads: &Downloads| {
        let covered = downloads.changed_at().map(covered_by);
        changes_since(covered, &changes).is_none()
    };
    let renew = |downloads: &Downloads| {
        downloads.renew(source.download(EXPORT), options.space_needed, |(done, total)| {
            access(copy).set_progress(done, total)
        })
    };
    if needed.is_none() {
        let is_first = covered.is_none();
        if is_first {
            check_space(folder, options.space_needed)?;
        }
        let until = if let Some(downloads) = &downloads {
            if is_outdated(downloads) {
                renew(downloads)?;
            }
            let result = import_export(Lines::new(downloads.open()?), copy, is_first);
            if result.as_ref().is_err_and(|error| error.is::<Damaged>()) {
                downloads.remove()?;
            }
            result?
        } else {
            import_export(Lines::new(source.download(EXPORT)), copy, is_first)?
        };
        covered = Some(until);
        needed = changes_since(covered, &changes);
    }
    let needed = needed.unwrap_or_default();
    access(copy).set_progress(0, Some(needed.len() as i64))?;
    access(copy).set_kind(false)?;
    for (number, file) in (1..).zip(needed) {
        import_changes(&source, copy, file)?;
        access(copy).set_covered(file.end, number)?;
    }
    // Also if this copy does not need it: the next one will, or that of another server.
    if let Some(downloads) = &downloads
        && is_outdated(downloads)
    {
        renew(downloads)?;
    }
    Ok(())
}

fn check_space(folder: &Path, needed: u64) -> Res<()> {
    let free = fs4::available_space(folder)?;
    if free < needed {
        return Err(format!(
            "There is not enough space: {:.1} GB are free, {} GB are needed.",
            free as f64 / (1u64 << 30) as f64,
            needed >> 30
        )
        .into());
    }
    Ok(())
}

/// Up to when an export surely has all changes. `changed_at` is when it was finished. Writing it
/// takes hours, so go back a day.
fn covered_by(changed_at: SystemTime) -> i64 {
    seconds(changed_at) - DAY
}

// The daily changes. Open Food Facts keeps the files for about two weeks.

#[derive(Debug, PartialEq)]
struct Changes {
    name: String,
    start: i64,
    end: i64,
}

fn parse_changes(index: &str) -> Vec<Changes> {
    let parse = |line: &str| {
        let name = line.trim_end();
        let times = name.strip_prefix("openfoodfacts_products_")?.strip_suffix(".json.gz")?;
        let (start, end) = times.split_once('_')?;
        let time = |text: &str| {
            let is_time = text.len() <= 12 && text.bytes().all(|c| c.is_ascii_digit());
            text.parse().ok().filter(|_| is_time)
        };
        Some(Changes { name: name.to_owned(), start: time(start)?, end: time(end)? })
    };
    let mut changes: Vec<_> = index.lines().filter_map(parse).collect();
    changes.sort_by_key(|file| file.start);
    changes
}

/// In order. `None` if some are missing, so that the export is needed.
fn changes_since(covered: Option<i64>, changes: &[Changes]) -> Option<Vec<&Changes>> {
    let mut until = covered?;
    let mut needed = Vec::new();
    for file in changes {
        if file.end <= until {
            continue;
        }
        if file.start > until {
            return None;
        }
        needed.push(file);
        until = file.end;
    }
    Some(needed)
}

fn import_changes(source: &Source, copy: &Mutex<Copy>, file: &Changes) -> Res<()> {
    let mut lines = Lines::new(source.download(&format!("delta/{}", file.name)));
    let mut rows = Vec::with_capacity(BATCH);
    while let Some(line) = lines.next()? {
        rows.extend(convert::from_json(line));
        if rows.len() == BATCH {
            access(copy).store(&rows, None)?;
            rows.clear();
        }
    }
    access(copy).store(&rows, None)
}

/// Return up to when the copy surely has all changes.
fn import_export<R: Export>(mut lines: Lines<R>, copy: &Mutex<Copy>, is_first: bool) -> Res<i64> {
    if is_first {
        // Of an earlier attempt there can be a part, which is of no use.
        access(copy).start_over()?;
    }
    let header = Header::new(lines.next()?.unwrap_or_default())?;
    let mut rows: Vec<Row> = Vec::with_capacity(BATCH);
    while let Some(line) = lines.next()? {
        rows.extend(convert::from_csv(&header, line));
        if rows.len() == BATCH {
            let progress = lines.progress();
            access(copy).store(&rows, Some(progress))?;
            rows.clear();
        }
    }
    access(copy).store(&rows, Some(lines.progress()))?;
    let changed_at = lines.changed_at().ok_or("The export does not say how old it is.")?;
    let covered = covered_by(changed_at);
    access(copy).finish_export(covered)?;
    Ok(covered)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn changes_are_found_and_sorted() {
        let changes = parse_changes(
            "openfoodfacts_products_20_30.json.gz\r\nother.json.gz\n\
             openfoodfacts_products_10_20.json.gz\nopenfoodfacts_products_+1_20.json.gz\n",
        );
        assert_eq!(
            changes.iter().map(|c| (c.start, c.end)).collect::<Vec<_>>(),
            [(10, 20), (20, 30)]
        );
        let since = |covered| changes_since(covered, &changes).map(|needed| needed.len());
        assert_eq!(since(None), None);
        assert_eq!(since(Some(9)), None); // One is missing.
        assert_eq!(since(Some(10)), Some(2));
        assert_eq!(since(Some(25)), Some(1));
        assert_eq!(since(Some(30)), Some(0));
    }
}
