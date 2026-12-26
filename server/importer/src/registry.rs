//! Reading from a registry for containers, where the product files are.
//!
//! See the "OCI Distribution Specification". Some registries want a token also from those who may
//! read everything, and say where to get it.

use std::cell::RefCell;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::Path;
use std::time::{Duration, Instant};

use base64::Engine;
use base64::prelude::BASE64_STANDARD;
use serde::Deserialize;
use ureq::Agent;

use crate::Res;
use crate::download::{self, Damaged, Download};
use crate::files::{self, Layer, MANIFEST, Published};

const LONGEST_MANIFEST: u64 = 4 << 20;
/// They work for a few minutes.
const TOKEN_LIFETIME: Duration = Duration::from_secs(120);

pub struct Registry {
    agent: Agent,
    /// `https://<registry>/v2/<repository>`
    address: String,
    /// Only for what is not public
    password: Option<String>,
    first_delay: Duration,
    token: RefCell<Option<(String, Instant)>>,
}

impl Registry {
    pub fn new(address: &str, password: Option<String>, first_delay: Duration) -> Self {
        Registry {
            agent: download::agent(None),
            address: address.to_owned(),
            password,
            first_delay,
            token: RefCell::new(None),
        }
    }

    /// `None` if there is nothing with this name.
    pub fn published(&self, tag: &str) -> Res<Option<Published>> {
        let (status, body) = self.manifest(tag).map_err(unreachable)?;
        match status {
            200 => Published::read(&body).map(Some),
            404 => Ok(None),
            status => Err(unreachable(format!("error {status}"))),
        }
    }

    fn manifest(&self, tag: &str) -> Result<(u16, Vec<u8>), ureq::Error> {
        let url = format!("{}/manifests/{tag}", self.address);
        let get = |token: Option<String>| {
            let mut request = self.agent.get(&url).header("Accept", MANIFEST);
            if let Some(token) = token {
                request = request.header("Authorization", token);
            }
            request.config().http_status_as_error(false).build().call()
        };
        let mut response = get(None)?;
        if response.status() == 401
            && let Some(wanted) = download::header(&response, "WWW-Authenticate")
        {
            *self.token.borrow_mut() = self.ask_for_token(&wanted)?.map(|it| (it, Instant::now()));
            response = get(self.token())?;
        }
        let status = response.status().as_u16();
        Ok((status, response.body_mut().with_config().limit(LONGEST_MANIFEST).read_to_vec()?))
    }

    fn token(&self) -> Option<String> {
        self.token.borrow().as_ref().map(|(token, _)| token.clone())
    }

    /// `Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:…:pull"`
    fn ask_for_token(&self, wanted: &str) -> Result<Option<String>, ureq::Error> {
        #[derive(Deserialize)]
        struct Answer {
            token: String,
        }

        let value = |name: &str| {
            let start = wanted.find(&format!("{name}=\""))? + name.len() + 2;
            wanted[start..].split('"').next()
        };
        let Some(realm) = value("realm").filter(|_| wanted.starts_with("Bearer ")) else {
            return Ok(None);
        };
        let mut request = self.agent.get(realm);
        for name in ["service", "scope"] {
            if let Some(value) = value(name) {
                request = request.query(name, value);
            }
        }
        if let Some(password) = &self.password {
            let user = BASE64_STANDARD.encode(format!("tinkeeper:{password}"));
            request = request.header("Authorization", format!("Basic {user}"));
        }
        let body = request.call()?.body_mut().read_to_vec()?;
        let answer: Option<Answer> = serde_json::from_slice(&body).ok();
        Ok(answer.map(|answer| format!("Bearer {}", answer.token)))
    }

    /// Store a file, and check that it is the right one. `tag` is where it was found. `report`
    /// gets how much of it has arrived.
    pub fn store(
        &self,
        tag: &str,
        layer: &Layer,
        path: &Path,
        mut report: impl FnMut(u64) -> Res<()>,
    ) -> Res<()> {
        let is_old = |(_, since): &(String, Instant)| since.elapsed() > TOKEN_LIFETIME;
        if self.token.borrow().as_ref().is_some_and(is_old) {
            self.manifest(tag).map_err(unreachable)?;
        }
        let url = format!("{}/blobs/sha256:{}", self.address, layer.hash);
        let from = Download::new(&self.agent, url, self.token(), self.first_delay);
        // One byte more than there should be shows that it is another file.
        let mut from = from.take(layer.size + 1);
        let result = (|| {
            let mut file = File::create(path)?;
            let mut buffer = vec![0; 256 * 1024];
            let mut done = 0;
            loop {
                let length = from.read(&mut buffer)?;
                if length == 0 {
                    break;
                }
                file.write_all(&buffer[..length])?;
                done += length as u64;
                report(done)?;
            }
            file.sync_all()?;
            if done != layer.size || files::hash(File::open(path)?)? != layer.hash {
                return Err(Damaged("A product file is not what it should be.").into());
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(path);
        }
        result
    }
}

fn unreachable(reason: impl std::fmt::Display) -> Box<dyn std::error::Error + Send + Sync> {
    format!("The product files cannot be reached ({reason}).").into()
}
