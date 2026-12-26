//! Getting files, line by line.

use std::error::Error;
use std::fmt;
use std::io::{self, BufReader, Read};
use std::thread;
use std::time::{Duration, SystemTime};

use flate2::read::MultiGzDecoder;
use ureq::http::Response;
use ureq::{Agent, Body, BodyReader};

use crate::Res;

const NAME: &str = "Tinkeeper/0.1";
/// Sent if whoever runs the server gives no address
const PROJECT: &str = "https://github.com/paulgessinger/tinkeeper";
const ATTEMPTS: u32 = 8;
/// Real ones have up to 0.3 MB. What is in memory of a line can be many times as long.
const LONGEST_LINE: usize = 4 << 20;

pub struct Source {
    agent: Agent,
    address: String,
    first_delay: Duration,
}

impl Source {
    /// `contact` is the email address of whoever runs the server, if it is known.
    pub fn new(address: &str, contact: Option<&str>, first_delay: Duration) -> Self {
        Source { agent: agent(contact), address: address.to_owned(), first_delay }
    }

    /// A short one.
    pub fn text(&self, name: &str) -> Res<String> {
        let get = || {
            self.agent.get(format!("{}/{name}", self.address)).call()?.body_mut().read_to_string()
        };
        get().map_err(|error| {
            format!("Open Food Facts cannot be reached ({}).", reason(&error)).into()
        })
    }

    pub fn download(&self, name: &str) -> Download {
        let url = format!("{}/{name}", self.address);
        Download::new(&self.agent, url, None, self.first_delay)
    }
}

/// `contact` is sent in place of the page of the project.
pub fn agent(contact: Option<&str>) -> Agent {
    Agent::config_builder()
        .timeout_resolve(Some(Duration::from_secs(10)))
        .timeout_connect(Some(Duration::from_secs(10)))
        .timeout_per_read(Some(Duration::from_secs(60)))
        .timeout_per_write(Some(Duration::from_secs(60)))
        .user_agent(format!("{NAME} ({})", contact.unwrap_or(PROJECT)))
        .accept_encoding("identity")
        .build()
        .into()
}

/// The message is for administrators.
#[derive(Debug)]
struct Failed(String);

impl fmt::Display for Failed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl Error for Failed {}

fn failed(message: impl Into<String>) -> io::Error {
    io::Error::other(Failed(message.into()))
}

/// The file itself is of no use. All other errors can go away.
#[derive(Debug)]
pub struct Damaged(pub &'static str);

impl fmt::Display for Damaged {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.0)
    }
}

impl Error for Damaged {}

/// A file as it arrives. If the connection breaks, it goes on where it stopped.
pub struct Download {
    agent: Agent,
    url: String,
    /// Not sent on to another server, if this one says that the file is there
    authorization: Option<String>,
    first_delay: Duration,
    body: Option<BodyReader<'static>>,
    etag: Option<String>,
    failures: u32,
    position: u64,
    total: Option<u64>,
    changed_at: Option<SystemTime>,
}

impl Download {
    pub fn new(
        agent: &Agent,
        url: String,
        authorization: Option<String>,
        first_delay: Duration,
    ) -> Self {
        Download {
            agent: agent.clone(),
            url,
            authorization,
            first_delay,
            body: None,
            etag: None,
            failures: 0,
            position: 0,
            total: None,
            changed_at: None,
        }
    }

    /// Bytes that have arrived, and of how many.
    pub fn progress(&self) -> (i64, Option<i64>) {
        (self.position as i64, self.total.map(|total| total as i64))
    }

    /// When the file was made
    pub fn changed_at(&self) -> Option<SystemTime> {
        self.changed_at
    }

    fn open(&mut self) -> Result<Result<BodyReader<'static>, ureq::Error>, io::Error> {
        let mut request = self.agent.get(&self.url);
        if let Some(authorization) = &self.authorization {
            request = request.header("Authorization", authorization);
        }
        if self.position > 0 {
            request = request.header("Range", format!("bytes={}-", self.position));
            if let Some(etag) = &self.etag {
                request = request.header("If-Range", etag);
            }
        }
        let response = match request.call() {
            Ok(response) => response,
            Err(error) => return Ok(Err(error)),
        };
        let etag = header(&response, "ETag");
        if self.position == 0 {
            self.etag = etag;
            self.changed_at = header(&response, "Last-Modified")
                .and_then(|date| httpdate::parse_http_date(&date).ok());
            self.total = header(&response, "Content-Length").and_then(|length| length.parse().ok());
        } else if response.status() != 206 || etag != self.etag {
            return Err(failed("The file was replaced during the download."));
        }
        // What is read is limited by the length of a line, and written to disk.
        Ok(Ok(response.into_body().into_with_config().limit(u64::MAX).reader()))
    }

    fn wait(&mut self, reason: String, is_final: bool) -> io::Result<()> {
        self.body = None;
        self.failures += 1;
        if is_final || self.failures == ATTEMPTS {
            return Err(failed(format!("The download failed ({reason}).")));
        }
        let delay = self.first_delay * 2u32.pow(self.failures - 1);
        thread::sleep(delay.min(Duration::from_secs(60)));
        Ok(())
    }
}

impl Read for Download {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        loop {
            let Some(body) = &mut self.body else {
                match self.open()? {
                    Ok(body) => self.body = Some(body),
                    Err(error) => {
                        let is_final = matches!(error, ureq::Error::StatusCode(status) if status < 500 && status != 429);
                        self.wait(reason(&error), is_final)?;
                    }
                }
                continue;
            };
            match body.read(buffer) {
                Ok(0) if self.total.is_some_and(|total| self.position < total) => {
                    self.wait("the connection was closed".to_owned(), false)?;
                }
                Ok(length) => {
                    self.position += length as u64;
                    if length > 0 {
                        self.failures = 0;
                    }
                    return Ok(length);
                }
                Err(error) => self.wait(error.to_string(), false)?,
            }
        }
    }
}

pub fn header(response: &Response<Body>, name: &str) -> Option<String> {
    Some(response.headers().get(name)?.to_str().ok()?.to_owned())
}

fn reason(error: &ureq::Error) -> String {
    match error {
        ureq::Error::StatusCode(status) => format!("error {status}"),
        error => error.to_string(),
    }
}

/// What a compressed file consists of. In memory is not more than the longest line.
pub struct Lines<R> {
    text: R,
    buffer: Vec<u8>,
    /// What was read into the buffer, and what of it was not returned yet.
    start: usize,
    end: usize,
    /// Up to here there is no line break.
    searched: usize,
    is_at_end: bool,
}

/// How Open Food Facts compresses files
type Gzip<R> = MultiGzDecoder<BufReader<R>>;

impl<R: Read> Lines<Gzip<R>> {
    pub fn of_gzip(compressed: R) -> Self {
        Lines::new(MultiGzDecoder::new(BufReader::with_capacity(64 * 1024, compressed)))
    }

    pub fn source(&self) -> &R {
        self.text.get_ref().get_ref()
    }
}

impl<R: Read> Lines<R> {
    /// `text` unpacks the file.
    pub fn new(text: R) -> Self {
        Lines { text, buffer: vec![0; 256 * 1024], start: 0, end: 0, searched: 0, is_at_end: false }
    }

    /// What unpacks the file
    pub fn text(&self) -> &R {
        &self.text
    }

    pub fn next_line(&mut self) -> Res<Option<&[u8]>> {
        loop {
            if let Some(length) = memchr::memchr(b'\n', &self.buffer[self.searched..self.end]) {
                let line = self.start..self.searched + length;
                self.start = line.end + 1;
                self.searched = self.start;
                return Ok(Some(&self.buffer[line]));
            }
            self.searched = self.end;
            if self.is_at_end {
                let line = self.start..self.end;
                self.start = self.end;
                return Ok((!line.is_empty()).then(|| &self.buffer[line]));
            }
            self.fill()?;
        }
    }

    fn fill(&mut self) -> Res<()> {
        if self.start > 0 {
            self.buffer.copy_within(self.start..self.end, 0);
            self.end -= self.start;
            self.searched -= self.start;
            self.start = 0;
        }
        if self.end == self.buffer.len() {
            if self.end >= LONGEST_LINE {
                return Err(Damaged("The file is damaged: a line does not end.").into());
            }
            self.buffer.resize(2 * self.end, 0);
        }
        let read = self.text.read(&mut self.buffer[self.end..]);
        let length = read.map_err(|error| -> Box<dyn Error + Send + Sync> {
            // One of the system is about the disk, not about what is in the file.
            if error.raw_os_error().is_some()
                || error.get_ref().is_some_and(|inner| inner.is::<Failed>())
            {
                error.to_string().into()
            } else if error.kind() == io::ErrorKind::UnexpectedEof {
                Damaged("The file is incomplete.").into()
            } else {
                Damaged("The file is damaged.").into()
            }
        })?;
        self.is_at_end = length == 0;
        self.end += length;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use flate2::Compression;
    use flate2::write::GzEncoder;

    use super::*;

    fn compress(text: &[u8]) -> Vec<u8> {
        let mut file = GzEncoder::new(Vec::new(), Compression::fast());
        file.write_all(text).unwrap();
        file.finish().unwrap()
    }

    fn read(compressed: &[u8]) -> Res<Vec<Vec<u8>>> {
        let mut lines = Lines::of_gzip(compressed);
        let mut found = Vec::new();
        while let Some(line) = lines.next_line()? {
            found.push(line.to_vec());
        }
        Ok(found)
    }

    #[test]
    fn lines_of_several_files() {
        let text = [b"one\n\ntwo\n".as_slice(), &[b'3'; 3_000_000], b"\nlast"].concat();
        let file = [compress(&text[..7]), compress(&text[7..])].concat();
        let expected: Vec<_> = text.split(|c| *c == b'\n').map(<[u8]>::to_vec).collect();
        assert_eq!(read(&file).unwrap(), expected);
        assert_eq!(read(&compress(b"a\n")).unwrap(), [b"a"]);
    }

    #[test]
    fn damaged_files() {
        let error = |file: &[u8]| read(file).unwrap_err().to_string();
        assert_eq!(error(b"no gzip at all"), "The file is damaged.");
        let file = compress(&[b'x'; 1000]);
        assert_eq!(error(&file[..file.len() - 10]), "The file is incomplete.");
        assert!(error(&compress(&vec![b'x'; LONGEST_LINE + 1])).contains("does not end"));
    }
}
