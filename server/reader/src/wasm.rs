//! What `static/dates-worker.js` calls. Only numbers can be passed, so everything else goes through
//! the memory: the script asks for room with `room`, writes there, and passes the address on.

use std::cell::RefCell;

use chrono::NaiveDate;

use crate::reader::Reader;

thread_local! {
    static READER: RefCell<Option<Reader>> = const { RefCell::new(None) };
    static ANSWER: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

#[unsafe(no_mangle)]
extern "C" fn room(length: usize) -> *mut u8 {
    Box::into_raw(vec![0u8; length].into_boxed_slice()).cast()
}

/// # Safety
/// `start` is from `room` with the same length, and was not used before.
unsafe fn take(start: *mut u8, length: usize) -> Vec<u8> {
    unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(start, length)) }.into_vec()
}

/// Leaves the text at `answer` and returns its length.
fn say(text: String) -> usize {
    ANSWER.with_borrow_mut(|answer| {
        *answer = text.into_bytes();
        answer.len()
    })
}

#[unsafe(no_mangle)]
extern "C" fn answer() -> *const u8 {
    ANSWER.with_borrow(|answer| answer.as_ptr())
}

/// Takes the two models. The answer is empty, or what went wrong.
#[unsafe(no_mangle)]
unsafe extern "C" fn start(
    find: *mut u8,
    find_length: usize,
    read: *mut u8,
    read_length: usize,
) -> usize {
    let (find, read) = unsafe { (take(find, find_length), take(read, read_length)) };
    match Reader::new(&find, &read) {
        Ok(reader) => {
            READER.set(Some(reader));
            say(String::new())
        }
        Err(error) => say(error),
    }
}

/// Takes a picture of four bytes for each pixel, as a canvas has it. The answer is a `Reading` as
/// JSON, or empty if it did not work.
#[unsafe(no_mangle)]
unsafe extern "C" fn read(
    pixels: *mut u8,
    width: usize,
    height: usize,
    year: i32,
    month: u32,
    day: u32,
) -> usize {
    let pixels = unsafe { take(pixels, width * height * 4) };
    let reading = NaiveDate::from_ymd_opt(year, month, day).and_then(|today| {
        READER.with_borrow_mut(|reader| reader.as_mut()?.read(&pixels, width, height, today).ok())
    });
    say(reading.map_or(String::new(), |it| serde_json::to_string(&it).unwrap_or_default()))
}

/// The next picture shows another package.
#[unsafe(no_mangle)]
extern "C" fn next() {
    READER.with_borrow_mut(|reader| {
        if let Some(reader) = reader {
            reader.next();
        }
    });
}
