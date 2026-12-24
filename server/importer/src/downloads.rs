//! The export as a file that stays, for servers that are used for development.
//!
//! They start with an empty data folder often, or with new tables. With `--downloads` they share
//! one file instead of downloading 1.6 GB each time. A server in real use needs it once, and does
//! without.
//!
//! The file has the name it has at Open Food Facts, and is as old as it is there: how old it is
//! says which changes are still missing. Several servers can use the folder at once. The file is
//! only ever replaced as a whole, so that is safe also between a container and its host, where
//! locks do not work reliably.

use std::fs::{self, File, FileTimes};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::download::{Download, Export};
use crate::{EXPORT, Res, check_space};

const PART: &str = ".part";
/// What is left of a download that was stopped. No download takes that long.
const ABANDONED: Duration = Duration::from_secs(86400);
/// How often the progress is stored, in bytes.
const STEP: u64 = 16 << 20;

pub struct Downloads<'a> {
    pub folder: &'a Path,
}

impl Downloads<'_> {
    fn path(&self) -> PathBuf {
        self.folder.join(EXPORT)
    }

    /// Nothing if there is no file.
    pub fn changed_at(&self) -> Option<SystemTime> {
        self.path().metadata().ok()?.modified().ok()
    }

    pub fn open(&self) -> Res<Stored> {
        let file = File::open(self.path()).map_err(unusable)?;
        let metadata = file.metadata()?;
        Ok(Stored { position: 0, total: metadata.len(), changed_at: metadata.modified()?, file })
    }

    /// So that the next attempt downloads it again.
    pub fn remove(&self) -> Res<()> {
        Ok(fs::remove_file(self.path()).map_err(unusable)?)
    }

    /// In place of the one that is there. `report` gets the progress.
    pub fn renew(
        &self,
        mut download: Download,
        space_needed: u64,
        mut report: impl FnMut((i64, Option<i64>)) -> Res<()>,
    ) -> Res<()> {
        fs::create_dir_all(self.folder).map_err(unusable)?;
        self.clean().map_err(unusable)?;
        check_space(self.folder, space_needed)?;
        let nanos = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?.as_nanos();
        let part = self.folder.join(format!("{EXPORT}.{}-{nanos}{PART}", std::process::id()));
        let result = (|| {
            let mut file = File::create_new(&part).map_err(unusable)?;
            let mut buffer = vec![0; 256 * 1024];
            let mut reported = 0;
            loop {
                let length = download.read(&mut buffer)?;
                if length == 0 {
                    break;
                }
                file.write_all(&buffer[..length]).map_err(unusable)?;
                let progress = download.progress();
                if progress.0 as u64 >= reported + STEP {
                    reported = progress.0 as u64;
                    report(progress)?;
                }
            }
            let changed_at =
                download.changed_at().ok_or("The export does not say how old it is.")?;
            file.set_times(FileTimes::new().set_modified(changed_at)).map_err(unusable)?;
            file.sync_all().map_err(unusable)?;
            fs::rename(&part, self.path()).map_err(unusable)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&part);
        }
        result
    }

    fn clean(&self) -> io::Result<()> {
        for entry in fs::read_dir(self.folder)? {
            let entry = entry?;
            let name = entry.file_name();
            let is_part =
                name.to_str().is_some_and(|it| it.starts_with(EXPORT) && it.ends_with(PART));
            let is_old = |time: SystemTime| time.elapsed().is_ok_and(|age| age > ABANDONED);
            if is_part && entry.metadata()?.modified().is_ok_and(is_old) {
                let _ = fs::remove_file(entry.path());
            }
        }
        Ok(())
    }
}

fn unusable(error: io::Error) -> String {
    format!("The folder for downloads cannot be used: {error}.")
}

pub struct Stored {
    file: File,
    position: u64,
    total: u64,
    changed_at: SystemTime,
}

impl Read for Stored {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let length = self.file.read(buffer)?;
        self.position += length as u64;
        Ok(length)
    }
}

impl Export for Stored {
    fn progress(&self) -> (i64, Option<i64>) {
        (self.position as i64, Some(self.total as i64))
    }

    fn changed_at(&self) -> Option<SystemTime> {
        Some(self.changed_at)
    }
}
