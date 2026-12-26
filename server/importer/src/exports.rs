//! The exports of Open Food Facts: all products, and what has changed on each day.

use std::time::SystemTime;

use crate::convert::{self, Record};
use crate::download::{Lines, Source};
use crate::{DAY, Res, seconds};

pub const DATA: &str = "https://static.openfoodfacts.org/data";
/// All products, 14 GB. There is a smaller one, but it lacks the original names.
const ALL: &str = "openfoodfacts-products.jsonl.gz";

/// Up to when an export surely has all changes. `changed_at` is when it was finished. Writing it
/// takes hours, so go back a day.
fn covered_by(changed_at: SystemTime) -> i64 {
    seconds(changed_at) - DAY
}

/// Read all products as they arrive. `store` also gets how much of the export has been read, and
/// of how much. Return up to when it surely has all changes.
pub fn read_all(
    source: &Source,
    mut store: impl FnMut(Record, (i64, Option<i64>)) -> Res<()>,
) -> Res<i64> {
    let mut lines = Lines::of_gzip(source.download(ALL));
    while let Some(line) = lines.next_line()? {
        if let Some(record) = convert::from_json(line) {
            store(record, lines.source().progress())?;
        }
    }
    let changed_at = lines.source().changed_at().ok_or("The export does not say how old it is.")?;
    Ok(covered_by(changed_at))
}

/// One day of changes. Open Food Facts keeps the files for about two weeks.
#[derive(Clone, Debug, PartialEq)]
pub struct Changes {
    name: String,
    start: i64,
    pub end: i64,
}

impl Changes {
    pub fn read(&self, source: &Source, mut store: impl FnMut(Record) -> Res<()>) -> Res<()> {
        let mut lines = Lines::of_gzip(source.download(&format!("delta/{}", self.name)));
        while let Some(line) = lines.next_line()? {
            if let Some(record) = convert::from_json(line) {
                store(record)?;
            }
        }
        Ok(())
    }
}

/// All that there are, the oldest first
pub fn changes(source: &Source) -> Res<Vec<Changes>> {
    let changes = parse_changes(&source.text("delta/index.txt")?);
    if changes.is_empty() {
        return Err("Open Food Facts does not list any changes.".into());
    }
    Ok(changes)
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
pub fn since(covered: Option<i64>, changes: &[Changes]) -> Option<Vec<&Changes>> {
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
        let since = |covered| since(covered, &changes).map(|needed| needed.len());
        assert_eq!(since(None), None);
        assert_eq!(since(Some(9)), None); // One is missing.
        assert_eq!(since(Some(10)), Some(2));
        assert_eq!(since(Some(25)), Some(1));
        assert_eq!(since(Some(30)), Some(0));
    }
}
