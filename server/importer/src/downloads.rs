//! Where the product files are while they are read.
//!
//! They are stored first, so that one is only used if it is what it should be. Servers for
//! development start with an empty data folder often, or with new tables. With `--downloads` they
//! share a folder in which the files stay. Several can use it at once: a file has its hash in its
//! name, and appears there when it is complete.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::Res;
use crate::files::{self, Layer};
use crate::registry::Registry;

const START: &str = "products-";
const PART: &str = ".part";
/// What is left of a download that was stopped. No download takes that long.
const ABANDONED: Duration = Duration::from_secs(86400);
/// There is a new base after a month.
const OLD: Duration = Duration::from_secs(35 * 86400);

pub struct Downloads<'a> {
    folder: &'a Path,
    /// Whether the files stay. Otherwise nobody else uses the folder for them.
    keeps: bool,
}

/// A file that can be read now
pub struct Stored {
    pub path: PathBuf,
    keeps: bool,
}

impl Drop for Stored {
    fn drop(&mut self) {
        if !self.keeps {
            let _ = fs::remove_file(&self.path);
        }
    }
}

impl<'a> Downloads<'a> {
    pub fn open(folder: &'a Path, keeps: bool) -> Res<Self> {
        let downloads = Downloads { folder, keeps };
        fs::create_dir_all(folder)
            .and_then(|()| downloads.clean())
            .map_err(|error| format!("The folder for downloads cannot be used: {error}."))?;
        Ok(downloads)
    }

    fn clean(&self) -> std::io::Result<()> {
        for entry in fs::read_dir(self.folder)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(name) = name.to_str().filter(|name| name.starts_with(START)) else { continue };
            let lifetime = match (self.keeps, name.ends_with(PART)) {
                (false, _) => Duration::ZERO,
                (true, true) => ABANDONED,
                (true, false) => OLD,
            };
            let is_old = |time: SystemTime| {
                self.keeps
                    .then(|| time.elapsed())
                    .is_none_or(|age| age.is_ok_and(|it| it > lifetime))
            };
            if entry.metadata()?.modified().is_ok_and(is_old) {
                let _ = fs::remove_file(entry.path());
            }
        }
        Ok(())
    }

    pub fn get(
        &self,
        registry: &Registry,
        tag: &str,
        layer: &Layer,
        report: impl FnMut(u64) -> Res<()>,
    ) -> Res<Stored> {
        let path = self.folder.join(format!("{START}{}.jsonl.xz", layer.hash));
        // It can have been damaged since.
        let is_there = self.keeps
            && File::open(&path)
                .is_ok_and(|file| files::hash(file).is_ok_and(|it| it == layer.hash));
        if !is_there {
            let nanos = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_nanos();
            let part = self.folder.join(format!("{START}{}-{nanos}{PART}", std::process::id()));
            registry.store(tag, layer, &part, report)?;
            fs::rename(&part, &path)?;
        }
        Ok(Stored { path, keeps: self.keeps })
    }
}
