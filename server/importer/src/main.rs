//! Fills the local copy of Open Food Facts, from the product files that Tinkeeper publishes every
//! night, see `api/products.md`. If they are out of date, it goes on with the exports of Open Food
//! Facts itself.
//!
//! The server starts this every day (`offcopy.py`) and reads the file that it makes. It is a
//! program of its own because all products are several hundred megabytes, and the server has little
//! memory: everything is read as a stream, and nothing is kept but one batch of products.
//!
//! What is stored are the original values, so that they can be converted again.

use std::fs::File;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use offimport::convert::Record;
use offimport::copy::{Before, Copy};
use offimport::download::{Damaged, Source};
use offimport::downloads::Downloads;
use offimport::exports::{self, DATA};
use offimport::files::{self, Layer};
use offimport::product::Product;
use offimport::registry::Registry;
use offimport::{DAY, REGISTRY, Res, seconds_now, tag};

/// Products in memory at once.
const BATCH: usize = 500;
const SPACE_NEEDED: u64 = 4 << 30;
/// If the product files are older than that, their publication has probably stopped.
const OUTDATED: i64 = 3 * DAY;
/// So often in a row the files have to be missing until it goes on without them. After failures the
/// server waits longer each time, so this is after about five hours. The export of Open Food Facts
/// is 14 GB, and not worth it for a short failure.
const PATIENCE: i64 = 5;
/// A setting of the server, which passes on its environment. As an option, other users of the
/// machine could see it.
const CONTACT: &str = "TINKEEPER_OPENFOODFACTS_CONTACT";

struct Options {
    path: PathBuf,
    /// Where the product files are kept, see `downloads.rs`
    downloads: Option<PathBuf>,
    /// Sent to Open Food Facts. The server has checked it.
    contact: Option<String>,
    /// The others are for tests.
    registry: String,
    source: String,
    space_needed: u64,
    first_delay: Duration,
    now: i64,
    /// See `PATIENCE`
    patience: i64,
}

fn options() -> Res<Options> {
    let mut path = None;
    let mut options = Options {
        path: PathBuf::new(),
        downloads: None,
        contact: std::env::var(CONTACT).ok().filter(|contact| !contact.is_empty()),
        registry: REGISTRY.to_owned(),
        source: DATA.to_owned(),
        space_needed: SPACE_NEEDED,
        first_delay: Duration::from_secs(2),
        now: seconds_now(),
        patience: PATIENCE,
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
            "--registry" => options.registry = value,
            "--source" => options.source = value,
            "--space-needed" => options.space_needed = value.parse()?,
            "--first-delay" => options.first_delay = Duration::from_secs_f64(value.parse()?),
            "--patience" => options.patience = value.parse()?,
            "--now" => options.now = value.parse()?,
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

/// Make a copy if there is none, or bring it up to date.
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

fn update(options: &Options, folder: &Path, copy: &Mutex<Copy>, before: &Before) -> Res<()> {
    if before.covered_until.is_none() {
        check_space(folder, options.space_needed)?;
    }
    match use_product_files(options, folder, copy, before) {
        Err(error) if before.failures < options.patience => Err(error),
        Err(_) => use_exports(options, copy, before.covered_until),
        Ok(covered) if options.now - covered < OUTDATED => Ok(()),
        Ok(covered) => use_exports(options, copy, Some(covered)),
    }
}

/// Return up to when the copy has all changes.
fn use_product_files(
    options: &Options,
    folder: &Path,
    copy: &Mutex<Copy>,
    before: &Before,
) -> Res<i64> {
    let tag = tag("world");
    let registry = Registry::new(&options.registry, None, options.first_delay);
    let published = registry.published(&tag)?.ok_or("There are no product files.")?;
    if let Some(covered) = before.covered_until.filter(|covered| *covered > published.covered) {
        return Ok(covered); // From Open Food Facts itself, while there were no new files.
    }
    let needed = published.needed(before.version);
    let is_all = needed.first().is_some_and(|layer| layer.from.is_none());
    access(copy).set_kind(is_all)?;
    let total: u64 = needed.iter().map(|layer| layer.size).sum();
    let downloads = match &options.downloads {
        Some(folder) => Downloads::open(folder, true)?,
        None => Downloads::open(folder, false)?,
    };
    let mut done = 0;
    for layer in needed {
        // Downloading and importing are half of it each.
        let report = |bytes: u64| {
            access(copy).set_progress((2 * done + bytes) as i64, Some(2 * total as i64))
        };
        let file = downloads.get(&registry, &tag, layer, report)?;
        if layer.from.is_none() {
            let is_first = before.covered_until.is_none();
            import_base(copy, &file.path, is_first, |bytes| report(layer.size + bytes))?;
            access(copy).finish_all(published.covered, Some(layer.to))?;
        } else {
            import_difference(copy, layer, &file.path)?;
        }
        done += layer.size;
    }
    access(copy).set_covered(published.covered)?;
    Ok(published.covered)
}

fn import_base(
    copy: &Mutex<Copy>,
    path: &Path,
    is_first: bool,
    report: impl Fn(u64) -> Res<()>,
) -> Res<()> {
    if is_first {
        // Of an earlier attempt there can be a part, which is of no use.
        access(copy).start_over()?;
    }
    let mut after = String::new();
    let mut lines = files::lines(path)?;
    loop {
        let products = next_products(&mut lines)?;
        let Some(last) = products.last() else { break };
        if !products.is_sorted_by(|a, b| a.code < b.code) || products[0].code <= after {
            return Err(Damaged("A product file is not sorted.").into());
        }
        let last = last.code.clone();
        if is_first {
            access(copy).store(&products)?;
        } else {
            access(copy).store_all(&after, Some(&products))?;
        }
        after = last;
        report(lines.text().total_in())?;
    }
    if !is_first {
        access(copy).store_all(&after, None)?;
    }
    Ok(())
}

fn import_difference(copy: &Mutex<Copy>, layer: &Layer, path: &Path) -> Res<()> {
    let mut lines = files::lines(path)?;
    loop {
        let products = next_products(&mut lines)?;
        if products.is_empty() {
            return access(copy).set_version(layer.to);
        }
        access(copy).store(&products)?;
    }
}

fn next_products(lines: &mut files::ProductLines) -> Res<Vec<Product>> {
    let mut products = Vec::with_capacity(BATCH);
    while products.len() < BATCH
        && let Some(line) = lines.next_line()?
    {
        let product = serde_json::from_slice(line);
        products.push(product.map_err(|_| Damaged("A product file cannot be read."))?);
    }
    Ok(products)
}

/// Go on with the daily changes of Open Food Facts, or start with all of its products if it does
/// not have all changes since.
fn use_exports(options: &Options, copy: &Mutex<Copy>, mut covered: Option<i64>) -> Res<()> {
    let source = Source::new(&options.source, options.contact.as_deref(), options.first_delay);
    let changes = exports::changes(&source)?;
    let mut needed = exports::since(covered, &changes);
    access(copy).set_kind(needed.is_none())?;
    if needed.is_none() {
        if covered.is_none() {
            access(copy).start_over()?;
        }
        let mut products = Vec::with_capacity(BATCH);
        let until = exports::read_all(&source, |record, (done, total)| {
            products.push(newer(record));
            if products.len() == BATCH {
                access(copy).store_newer(&products)?;
                access(copy).set_progress(done, total)?;
                products.clear();
            }
            Ok(())
        })?;
        access(copy).store_newer(&products)?;
        access(copy).finish_all(until, None)?;
        covered = Some(until);
        needed = exports::since(covered, &changes);
    }
    let needed = needed.unwrap_or_default();
    let count = needed.len() as i64;
    access(copy).set_kind(false)?;
    for (number, file) in (0..).zip(needed) {
        access(copy).set_progress(number, Some(count))?;
        let mut products = Vec::with_capacity(BATCH);
        file.read(&source, |record| {
            products.push(newer(record));
            if products.len() == BATCH {
                access(copy).store_newer(&products)?;
                products.clear();
            }
            Ok(())
        })?;
        access(copy).store_newer(&products)?;
        access(copy).set_covered(file.end)?;
    }
    Ok(())
}

fn newer(record: Record) -> (Product, i64) {
    let Record { product, modified, is_food, .. } = record;
    (if is_food { product } else { Product::deleted(&product.code) }, modified)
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
