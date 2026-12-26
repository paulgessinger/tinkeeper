//! The product files that are published every night, see `api/products.md`.
//!
//! A manifest lists them: the base has all products, a difference those that have changed between
//! two versions. A version is the time at which it was made, in seconds since 1970.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, BufReader, Read, Write};
use std::path::Path;

use liblzma::read::XzDecoder;
use liblzma::stream::{Check, Filters, LzmaOptions, MtStreamBuilder, PRESET_EXTREME};
use liblzma::write::XzEncoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::Res;
use crate::download::{Damaged, Lines};

pub const MANIFEST: &str = "application/vnd.oci.image.manifest.v1+json";
const ARTIFACT: &str = "application/vnd.tinkeeper.products.v1";
/// Files of other kinds are left out, so that there can be some later.
const PRODUCTS: &str = "application/vnd.tinkeeper.products.v1.jsonl+xz";
const EMPTY: &str = "application/vnd.oci.empty.v1+json";

const FROM: &str = "io.github.paulgessinger.tinkeeper.from";
const TO: &str = "io.github.paulgessinger.tinkeeper.to";
const COVERED: &str = "io.github.paulgessinger.tinkeeper.covered";
const COMPLETE: &str = "io.github.paulgessinger.tinkeeper.complete";
const CONTENTS: &str = "io.github.paulgessinger.tinkeeper.contents";

/// Phones unpack the files too, so what this takes of memory is limited.
const WINDOW: u32 = 8 << 20;

/// Of the OCI image format, which registries for containers store
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    schema_version: u32,
    #[serde(default)]
    media_type: String,
    #[serde(default)]
    artifact_type: String,
    config: Descriptor,
    layers: Vec<Descriptor>,
    #[serde(default)]
    annotations: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Descriptor {
    media_type: String,
    digest: String,
    size: u64,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    annotations: BTreeMap<String, String>,
}

/// One file
#[derive(Clone, Debug, PartialEq)]
pub struct Layer {
    /// SHA-256 in hexadecimal digits
    pub hash: String,
    pub size: u64,
    /// `None` for the base
    pub from: Option<i64>,
    pub to: i64,
}

/// What a manifest says
#[derive(Clone, Debug, PartialEq)]
pub struct Published {
    pub base: Layer,
    /// The oldest first. Each begins where the one before ends.
    pub steps: Vec<Layer>,
    /// All changes of Open Food Facts up to here are in it.
    pub covered: i64,
    /// When all products were last read, not only the changes
    pub complete: i64,
    /// Goes up when the products are written in another way
    pub contents: i64,
}

impl Published {
    pub fn newest(&self) -> i64 {
        self.steps.last().map_or(self.base.to, |step| step.to)
    }

    /// The files that bring someone who has the version `at` up to date, in this order. If the
    /// first one is the base, it replaces everything.
    ///
    /// A difference can begin before `at`: it has the products as they were at its end, so nothing
    /// is lost by applying what is there already.
    pub fn needed(&self, at: Option<i64>) -> Vec<&Layer> {
        let since = |at: i64| self.steps.iter().filter(move |step| step.to > at);
        match at {
            Some(at) if at == self.newest() => Vec::new(),
            Some(at)
                if at < self.newest()
                    && self.steps.first().is_some_and(|step| step.from <= Some(at)) =>
            {
                since(at).collect()
            }
            _ => [&self.base].into_iter().chain(since(self.base.to)).collect(),
        }
    }

    pub fn read(manifest: &[u8]) -> Res<Self> {
        let manifest: Manifest = serde_json::from_slice(manifest)
            .map_err(|_| Damaged("The list of the product files cannot be read."))?;
        Self::from_manifest(&manifest)
            .ok_or_else(|| Damaged("The list of the product files is damaged.").into())
    }

    fn from_manifest(manifest: &Manifest) -> Option<Self> {
        let time = |from: &BTreeMap<String, String>, name: &str| from.get(name)?.parse().ok();
        let mut base = None;
        let mut steps = Vec::new();
        for file in manifest.layers.iter().filter(|file| file.media_type == PRODUCTS) {
            let hash = file.digest.strip_prefix("sha256:")?;
            if hash.len() != 64 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
                return None;
            }
            let layer = Layer {
                hash: hash.to_owned(),
                size: file.size,
                from: time(&file.annotations, FROM),
                to: time(&file.annotations, TO)?,
            };
            if layer.from.is_some() {
                steps.push(layer);
            } else if base.replace(layer).is_some() {
                return None;
            }
        }
        steps.sort_by_key(|step| step.to);
        let base = base?;
        let is_chain = steps.windows(2).all(|pair| pair[1].from == Some(pair[0].to));
        let fits = steps.first().is_none_or(|step| step.from <= Some(base.to))
            && steps.last().is_none_or(|step| step.to >= base.to);
        (is_chain && fits).then_some(Published {
            base,
            steps,
            covered: time(&manifest.annotations, COVERED)?,
            complete: time(&manifest.annotations, COMPLETE)?,
            contents: time(&manifest.annotations, CONTENTS)?,
        })
    }

    /// `created` is a time as RFC 3339 has it.
    pub fn manifest(&self, area: &str, created: &str) -> Manifest {
        let text = |pairs: &[(&str, String)]| {
            pairs.iter().map(|(name, value)| ((*name).to_owned(), value.clone())).collect()
        };
        let file = |layer: &Layer| {
            let mut annotations = vec![(TO, layer.to.to_string())];
            annotations.extend(layer.from.map(|from| (FROM, from.to_string())));
            Descriptor {
                media_type: PRODUCTS.to_owned(),
                digest: format!("sha256:{}", layer.hash),
                size: layer.size,
                annotations: text(&annotations),
            }
        };
        Manifest {
            schema_version: 2,
            media_type: MANIFEST.to_owned(),
            artifact_type: ARTIFACT.to_owned(),
            config: Descriptor {
                media_type: EMPTY.to_owned(),
                digest: format!("sha256:{}", empty_hash()),
                size: EMPTY_CONFIG.len() as u64,
                annotations: BTreeMap::new(),
            },
            layers: [&self.base].into_iter().chain(&self.steps).map(file).collect(),
            annotations: text(&[
                (COVERED, self.covered.to_string()),
                (COMPLETE, self.complete.to_string()),
                (CONTENTS, self.contents.to_string()),
                ("org.opencontainers.image.created", created.to_owned()),
                ("org.opencontainers.image.title", format!("Food products ({area})")),
                (
                    "org.opencontainers.image.description",
                    "A part of the Open Food Facts database (https://openfoodfacts.org), republished \
                     by Tinkeeper. Available under the Open Database License, not under the MIT \
                     licence of the program: https://opendatacommons.org/licenses/odbl/1-0/"
                        .to_owned(),
                ),
                ("org.opencontainers.image.licenses", "ODbL-1.0".to_owned()),
                (
                    "org.opencontainers.image.source",
                    "https://github.com/paulgessinger/tinkeeper".to_owned(),
                ),
            ]),
        }
    }
}

/// Registries want a file with settings, but there are none.
pub const EMPTY_CONFIG: &[u8] = b"{}";

pub fn empty_hash() -> String {
    hex(&Sha256::digest(EMPTY_CONFIG))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn hash(mut file: File) -> Res<String> {
    let mut hasher = Sha256::new();
    let mut buffer = vec![0; 256 * 1024];
    loop {
        let length = file.read(&mut buffer)?;
        if length == 0 {
            return Ok(hex(&hasher.finalize()));
        }
        hasher.update(&buffer[..length]);
    }
}

pub type ProductLines = Lines<XzDecoder<BufReader<File>>>;

/// Reads one of the files.
pub fn lines(path: &Path) -> Res<ProductLines> {
    Ok(Lines::new(XzDecoder::new(BufReader::with_capacity(64 * 1024, File::open(path)?))))
}

/// Writes one of the files, line by line.
pub struct Writer(XzEncoder<File>);

impl Writer {
    pub fn create(path: &Path) -> Res<Self> {
        let mut options = LzmaOptions::new_preset(9 | PRESET_EXTREME)?;
        options.dict_size(WINDOW);
        let mut filters = Filters::new();
        filters.lzma2(&options);
        let threads = std::thread::available_parallelism().map_or(1, |count| count.get() as u32);
        let stream = MtStreamBuilder::new()
            .threads(threads)
            // The larger they are, the less is lost by starting anew in each of them.
            .block_size(u64::from(8 * WINDOW))
            .filters(filters)
            .check(Check::Crc32)
            .encoder()?;
        Ok(Writer(XzEncoder::new_stream(File::create(path)?, stream)))
    }

    pub fn write(&mut self, line: &str) -> io::Result<()> {
        self.0.write_all(line.as_bytes())?;
        self.0.write_all(b"\n")
    }

    pub fn finish(self) -> Res<()> {
        self.0.finish()?.sync_all()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn layer(from: Option<i64>, to: i64) -> Layer {
        Layer { hash: format!("{to:064x}"), size: 1, from, to }
    }

    fn published(base: i64, steps: &[(i64, i64)]) -> Published {
        let steps = steps.iter().map(|(from, to)| layer(Some(*from), *to)).collect();
        Published { base: layer(None, base), steps, covered: 9, complete: 8, contents: 1 }
    }

    #[test]
    fn needed_files() {
        let needed = |published: &Published, at| -> Vec<(Option<i64>, i64)> {
            published.needed(at).iter().map(|layer| (layer.from, layer.to)).collect()
        };
        let some = published(20, &[(0, 10), (10, 25), (25, 30)]);
        assert_eq!(needed(&some, Some(30)), []);
        assert_eq!(needed(&some, Some(25)), [(Some(25), 30)]);
        assert_eq!(needed(&some, Some(12)), [(Some(10), 25), (Some(25), 30)]);
        assert_eq!(needed(&some, Some(0)).len(), 3);
        // The difference that begins before the base brings what came after it.
        let from_base = [(None, 20), (Some(10), 25), (Some(25), 30)];
        for at in [None, Some(-1), Some(31)] {
            assert_eq!(needed(&some, at), from_base, "{at:?}");
        }
        let only_base = published(20, &[]);
        assert_eq!(needed(&only_base, Some(20)), []);
        assert_eq!(needed(&only_base, Some(10)), [(None, 20)]);
    }

    #[test]
    fn manifests() {
        let write = |published: &Published| {
            serde_json::to_vec(&published.manifest("de", "2026-12-25T00:00:00Z")).unwrap()
        };
        let some = published(20, &[(0, 10), (10, 25)]);
        assert_eq!(Published::read(&write(&some)).unwrap(), some);

        // Files of another kind are for newer versions.
        let mut newer = some.manifest("de", "");
        let mut file = newer.layers[0].clone();
        file.media_type = "application/vnd.tinkeeper.nutrition.v1.jsonl+xz".to_owned();
        newer.layers.push(file);
        assert_eq!(Published::read(&serde_json::to_vec(&newer).unwrap()).unwrap(), some);

        for damaged in [
            published(20, &[(0, 10), (15, 25)]),
            published(20, &[(21, 25)]),
            published(20, &[(0, 10)]),
        ] {
            assert!(Published::read(&write(&damaged)).is_err(), "{damaged:?}");
        }
        assert!(Published::read(b"{}").is_err());
    }
}
