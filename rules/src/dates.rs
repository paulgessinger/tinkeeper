//! Finds the expiry date in text printed on a package, or typed by the user.
//!
//! A wrong date is worse than none, as it is set or suggested without asking for it. So a date has to
//! lie ahead, which also leaves out production dates, and if there are several, one of them has to be
//! marked as the expiry date. One that has passed is only offered.

use std::collections::BTreeSet;
use std::sync::LazyLock;

use chrono::{Datelike, Days, NaiveDate};
use fancy_regex::Regex;
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

/// `lines` from top to bottom.
pub fn find(lines: &[impl AsRef<str>], today: NaiveDate) -> Option<NaiveDate> {
    only(lines, today, |date| date >= today && date.year() <= today.year() + 10)
}

/// None if there is also a date that lies ahead.
pub fn find_passed(lines: &[impl AsRef<str>], today: NaiveDate) -> Option<NaiveDate> {
    only(lines, today, |_| true).filter(|date| *date < today)
}

fn only(
    lines: &[impl AsRef<str>],
    today: NaiveDate,
    is_possible: impl Fn(NaiveDate) -> bool,
) -> Option<NaiveDate> {
    let (mut marked, mut unmarked) = (BTreeSet::new(), BTreeSet::new());
    let mut follows = false;
    for line in lines {
        let line = tidied(line.as_ref());
        let is_marked = FORMATS.marks.is_match(&line).unwrap_or(false);
        for date in dates(line, is_marked || follows, today) {
            if is_possible(date) {
                if is_marked || follows {
                    marked.insert(date)
                } else {
                    unmarked.insert(date)
                };
            }
        }
        // "Mindestens haltbar bis:" often stands above the date.
        follows = is_marked;
    }
    let found = if marked.is_empty() { unmarked } else { marked };
    if found.len() == 1 { found.first().copied() } else { None }
}

/// Also takes digits alone, as the number pad has nothing else: 120327, 12032027, 0327 and 032027.
/// Dates that have passed are allowed.
pub fn typed(text: &str, today: NaiveDate) -> Option<NaiveDate> {
    let text = tidied(text);
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    if !text.bytes().all(|byte| byte.is_ascii_digit()) {
        let found: BTreeSet<_> = dates(text.to_owned(), true, today).into_iter().collect();
        return if found.len() == 1 { found.first().copied() } else { None };
    }
    let number = |range: std::ops::Range<usize>| text[range].parse::<u32>().unwrap_or(0);
    match text.len() {
        4 => end_of_month(number(0..2), full_year(number(2..4)), today),
        6 => day(number(0..2), number(2..4), full_year(number(4..6)), today)
            .or_else(|| end_of_month(number(0..2), number(2..6) as i32, today)),
        8 => day(number(0..2), number(2..4), number(4..8) as i32, today),
        _ => None,
    }
}

// Formats

struct Formats {
    year_first: Regex,
    /// The first digit of the day is missing, or was read as a letter: "E6.01.27" for "05.01.27". Nobody
    /// prints "6.01.27", with a zero for the month only. Better none than a wrong one.
    cut_off: Regex,
    day_first: Regex,
    /// Only with nothing around it, since phone and batch numbers look alike. A time may follow, also
    /// after the number of the production line, which is often read as part of it: "21 11 26 210:43".
    spaced: Regex,
    day_and_name: Regex,
    month_name: Regex,
    month_and_year: Regex,
    short_month: Regex,
    loose_month: Regex,
    /// "05.01.", usual on bread and eggs.
    day_and_month: Regex,
    loose_day: Regex,
    marks: Regex,
    zeros: Regex,
}

/// German, English and French, without accents. No other endings, or "Margarine 30" would be a date.
const MONTHS: [&[&str]; 12] = [
    &["JAN", "JANUAR", "JANUARY", "JANV", "JANVIER"],
    &["FEB", "FEBRUAR", "FEBRUARY", "FEV", "FEVR", "FEVRIER"],
    &["MAR", "MRZ", "MARZ", "MAERZ", "MARCH", "MARS"],
    &["APR", "APRIL", "AVR", "AVRIL"],
    &["MAI", "MAY"],
    &["JUN", "JUNI", "JUNE", "JUIN"],
    &["JUL", "JULI", "JULY", "JUIL", "JUILLET"],
    &["AUG", "AUGUST", "AOU", "AOUT"],
    &["SEP", "SEPT", "SEPTEMBER", "SEPTEMBRE"],
    &["OKT", "OCT", "OKTOBER", "OCTOBER", "OCTOBRE"],
    &["NOV", "NOVEMBER", "NOVEMBRE"],
    &["DEZ", "DEC", "DEZEMBER", "DECEMBER", "DECEMBRE"],
];

static FORMATS: LazyLock<Formats> = LazyLock::new(|| {
    // The longest first, so that the short ones do not cut them off.
    let mut names = MONTHS.concat();
    names.sort_by_key(|name| std::cmp::Reverse(name.len()));
    let names = names.join("|");
    let gap = r"(?:\s?[./-]\s?|\s)";
    let start = r"(?<!\d)(?<!\d[.,:/-])";
    let end = r"(?!\d)(?![.,:/-]\d)";
    let year = r"(20\d\d|\d\d)";
    let (word, end_of_word) = ("(?<![A-Z0-9])", "(?![A-Z0-9])");
    // The tables of Unicode are left out, as they would make the apps 1 MB larger. So these stand for
    // ASCII only, and dates have nothing else once they are `tidied`.
    let regex = |pattern: String| {
        let pattern = pattern.replace(r"\d", "[0-9]").replace(r"\s", r"[\t-\r ]");
        Regex::new(&pattern).expect("a pattern that is valid")
    };
    Formats {
        year_first: regex(format!(
            r"{start}(20\d\d)\s?[./-]\s?(\d{{1,2}})\s?[./-]\s?(\d{{1,2}}){end}"
        )),
        cut_off: regex(format!(
            r"{start}(?:(?<=[A-Z])\d(?:\s?[./-]\s?\d{{1,2}}|[\s./-]*(?:{names}))|\d\s?[./-]\s?0\d)[\s./-]*{year}{end}"
        )),
        day_first: regex(format!(
            r"{start}(\d{{1,2}})\s?[./-]\s?(\d{{1,2}})\s?[./-]\s?{year}{end}"
        )),
        spaced: regex(format!(
            r"(?<!\d)(?<!\d\s)(\d\d)\s(\d\d)\s{year}(?!\d)(?!\s(?!\d?\s?\d\d?:\d\d(?!\d))\d)"
        )),
        day_and_name: regex(format!(r"{start}(\d{{1,2}})[\s./-]*({names})[\s./-]*{year}{end}")),
        month_name: regex(format!(r"(?<![A-Z])({names})[\s./-]*{year}{end}")),
        month_and_year: regex(format!(r"{start}(\d{{1,2}}){gap}(20\d\d){end}")),
        short_month: regex(format!(r"{start}(\d\d)\s?/\s?(\d\d){end}")),
        loose_month: regex(format!(r"{start}(\d\d){gap}(\d\d){end}")),
        day_and_month: regex(format!(r"{start}(\d\d)\.\s?(\d\d)\.(?!\s?\d)")),
        loose_day: regex(format!(r"{start}(\d\d)\.\s?(\d\d){end}")),
        marks: regex(format!(
            "{word}(?:MHD{end_of_word}|BIS{end_of_word}|BBE?{end_of_word}|D(?:LUO|DM|LC){end_of_word}|EXP)\
            |HALTBAR|VERBRAUCH|BEST BEFORE|USE BY|CONSOMMER"
        )),
        zeros: regex(r"(?<=\d)O(?=[\d./-]|$)|(?<![A-Z])O(?=\d)".into()),
    }
});

fn dates(line: String, is_marked: bool, today: NaiveDate) -> Vec<NaiveDate> {
    let mut rest = line;
    let mut found = Vec::new();
    // What one format has matched is not read again as another.
    let mut take = |regex: &Regex, make: &dyn Fn(&[&str]) -> Option<NaiveDate>| {
        while let Ok(Some(match_)) = regex.captures(&rest) {
            let parts: Vec<&str> =
                match_.iter().skip(1).map(|part| part.map_or("", |it| it.as_str())).collect();
            found.extend(make(&parts));
            let range = match_.get(0).expect("the whole match").range();
            rest.replace_range(range, " # ");
        }
    };
    let month = |text: &str| {
        MONTHS.iter().position(|names| names.contains(&text)).map_or(0, |at| at as u32 + 1)
    };
    let number = |text: &str| text.parse::<u32>().unwrap_or(0);
    let year = |text: &str| full_year(number(text));

    let it = &*FORMATS;
    take(&it.year_first, &|p| day(number(p[2]), number(p[1]), year(p[0]), today));
    take(&it.cut_off, &|_| None);
    take(&it.day_first, &|p| day(number(p[0]), number(p[1]), year(p[2]), today));
    take(&it.day_and_name, &|p| day(number(p[0]), month(p[1]), year(p[2]), today));
    take(&it.spaced, &|p| day(number(p[0]), number(p[1]), year(p[2]), today));
    take(&it.month_name, &|p| end_of_month(month(p[0]), year(p[1]), today));
    take(&it.month_and_year, &|p| end_of_month(number(p[0]), year(p[1]), today));
    take(&it.short_month, &|p| end_of_month(number(p[0]), year(p[1]), today));
    take(&it.day_and_month, &|p| next_day(number(p[0]), number(p[1]), today));
    if is_marked {
        // 05.27 is a month, 05.01 a day. No month is above 12, and no year so close is below that.
        take(&it.loose_month, &|p| {
            end_of_month(number(p[0]), year(p[1]), today)
                .or_else(|| next_day(number(p[0]), number(p[1]), today))
        });
        take(&it.loose_day, &|p| next_day(number(p[0]), number(p[1]), today));
    }
    found
}

// Helpers

fn full_year(year: u32) -> i32 {
    if year < 100 { 2000 + year as i32 } else { year as i32 }
}

fn day(day: u32, month: u32, year: i32, today: NaiveDate) -> Option<NaiveDate> {
    let is_near = (today.year() - 2..=today.year() + 30).contains(&year);
    NaiveDate::from_ymd_opt(year, month, day).filter(|_| is_near)
}

/// "03/2027" is good until the end of March.
fn end_of_month(month: u32, year: i32, today: NaiveDate) -> Option<NaiveDate> {
    [31, 30, 29, 28].into_iter().find_map(|last| day(last, month, year, today))
}

/// Without a year it can only be soon. Otherwise a date of last week would become one of next year.
fn next_day(on: u32, month: u32, today: NaiveDate) -> Option<NaiveDate> {
    [today.year(), today.year() + 1]
        .into_iter()
        .filter_map(|year| day(on, month, year, today))
        .find(|date| *date >= today)
        .filter(|date| *date < today + Days::new(180))
}

/// Capitals without accents, and zeros where an O was read among digits.
fn tidied(line: &str) -> String {
    let line: String = line.nfkd().filter(|it| !is_combining_mark(*it)).collect();
    FORMATS.zeros.replace_all(&line.to_uppercase(), "0").into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn today() -> NaiveDate {
        "2026-12-22".parse().unwrap()
    }

    fn found(lines: &[&str]) -> Option<String> {
        find(lines, today()).map(|date| date.to_string())
    }

    #[test]
    fn reads() {
        for (text, date) in [
            ("12.03.2027", "2027-03-12"),
            ("12.03.27", "2027-03-12"),
            ("MHD 12 03 27", "2027-03-12"),
            ("12/03/27 14:05 L1234", "2027-03-12"),
            ("L 4711 12-03-27", "2027-03-12"),
            ("2027-03-12", "2027-03-12"),
            ("1. 3. 2027", "2027-03-01"),
            ("EXP 6.1.27", "2027-01-06"),
            ("EXP26.01.27", "2027-01-26"),
            ("12 MÄR 2027", "2027-03-12"),
            ("12MRZ27", "2027-03-12"),
            ("31 DÉC 27", "2027-12-31"),
            ("12.O3.2O27", "2027-03-12"),
            ("12OKT27", "2027-10-12"),
            // Good until the end of the month.
            ("03/27", "2027-03-31"),
            ("02.2028", "2028-02-29"),
            ("02 2027", "2027-02-28"),
            ("Best before SEPT 2028", "2028-09-30"),
            ("EXP 03.27", "2027-03-31"),
            // Followed by the line and the time, on a bag from Lidl.
            ("21 01 27 2 10:43", "2027-01-21"),
            ("21 01 27 210:43", "2027-01-21"),
            ("06 04 27 14:05", "2027-04-06"),
            // Without a year.
            ("05.01.", "2027-01-05"),
            ("zu verbrauchen bis 05.01", "2027-01-05"),
            ("MHD: 24.12.", "2026-12-24"),
        ] {
            assert_eq!(found(&[text]).as_deref(), Some(date), "{text}");
        }
    }

    #[test]
    fn ignores() {
        for text in [
            "400 g",
            "1.99 €",
            "3.12",
            "0800 12 03 27 5",
            "12 03 27 5",
            "12 03 27 210",
            "12 03 27 210:435",
            "4 000000 002741",
            "12:30",
            "Margarine 30",
            "Fett 10.11 g",
            "50/50",
            "31.02.2027",
            // Without the first digit of the day
            "E6.01.27 -26",
            "6.01.27",
            "6. 01. 2027",
            "I2 MAR 27",
            "192.168.12.10",
            "12.03.2099",
            "03.27",
            // Passed, so more likely the day it was made.
            "12.03.2026",
            "11/26",
            "20.12.",
        ] {
            assert_eq!(found(&[text]), None, "{text}");
        }
    }

    #[test]
    fn passed() {
        let found = |lines: &[&str]| find_passed(lines, today()).map(|date| date.to_string());
        let bag = ["suma de preferință", "21 11 26 210:43", "OSI1263071"];
        assert_eq!(found(&bag).as_deref(), Some("2026-11-21"));
        assert_eq!(found(&["12.03.26", "MHD 18.04.26"]).as_deref(), Some("2026-04-18"));
        assert_eq!(found(&["12.03.26", "18.04.26"]), None);
        assert_eq!(found(&["12.03.26", "18.04.27"]), None);
        assert_eq!(found(&["18.04.27"]), None);
        assert_eq!(found(&["12.03.14"]), None);
    }

    #[test]
    fn several_dates() {
        assert_eq!(found(&["12.03.27", "18.04.27"]), None);
        assert_eq!(found(&["12.03.27", "12.03.2027"]).as_deref(), Some("2027-03-12"));
        assert_eq!(found(&["Produktion 12.03.26", "18.04.27"]).as_deref(), Some("2027-04-18"));
        assert_eq!(found(&["12.03.27", "MHD 18.04.27"]).as_deref(), Some("2027-04-18"));
        let above = ["Mindestens haltbar bis:", "18.04.27", "12.03.27"];
        assert_eq!(found(&above).as_deref(), Some("2027-04-18"));
        assert_eq!(found(&[]), None);
    }

    #[test]
    fn reads_what_was_typed() {
        for (text, date) in [
            ("120327", "2027-03-12"),
            ("12032027", "2027-03-12"),
            ("0327", "2027-03-31"),
            ("032027", "2027-03-31"),
            ("12.3.27", "2027-03-12"),
            ("100126", "2026-01-10"),
        ] {
            let found = typed(text, today()).map(|date| date.to_string());
            assert_eq!(found.as_deref(), Some(date), "{text}");
        }
        for text in ["", "1", "12", "12032", "991327", "abc", "1327"] {
            assert_eq!(typed(text, today()), None, "{text}");
        }
    }
}
