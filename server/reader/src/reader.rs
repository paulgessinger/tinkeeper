//! One picture after the other, until two agree on the date.

use std::sync::LazyLock;

use chrono::NaiveDate;
use fancy_regex::Regex;
use rten_tensor::prelude::*;
use serde::Serialize;
use tinkeeper_rules::dates;

use crate::detect;
use crate::model::Network;
use crate::picture::{Area, Picture};

/// The longer side of the picture in which text is searched. The date takes about a third of it.
const SEARCHED: f32 = 480.0;
/// The first model needs multiples of this.
const STEP: f32 = 32.0;
/// How high a line is for the second model, and how wide at least and at most.
const LINE: usize = 48;
const NARROWEST: usize = 320;
const WIDEST: usize = 1600;
/// Reading a line takes almost as long as finding all of them. Those in the middle come first.
const MOST_LINES: usize = 12;
/// What is less certain on average is not text, or cannot be read.
const SURE: f32 = 0.5;
/// How certain each digit of a date has to be. On photos, all dates with a digit that was taken for
/// another one had one below 0.5. Two pictures shortly after each other often have the same mistake.
const SURE_DIGIT: f32 = 0.6;

pub struct Reader {
    find: Network,
    read: Network,
    vote: Vote,
}

#[derive(Debug, PartialEq)]
struct Line {
    text: String,
    /// Whether this is so for all digits.
    is_certain: bool,
}

#[derive(Debug, Default, PartialEq, Serialize)]
pub struct Reading {
    /// From top to bottom.
    pub lines: Vec<String>,
    /// The expiry date in this picture.
    pub date: Option<NaiveDate>,
    /// Only one that has passed was found. It can also be the day the product was made.
    pub passed: Option<NaiveDate>,
    /// Otherwise a digit of the date may be another one, and it does not count.
    pub is_certain: bool,
    /// The last picture with a date that is certain said the same.
    pub is_sure: bool,
}

impl Reader {
    /// The files are described in `model.rs`.
    pub fn new(find: &[u8], read: &[u8]) -> Result<Self, String> {
        let (find, read) = (Network::new(find)?, Network::new(read)?);
        if read.characters.is_empty() {
            return Err("The second model does not say what it reads".into());
        }
        Ok(Self { find, read, vote: Vote::default() })
    }

    /// The next picture shows another package.
    pub fn next(&mut self) {
        self.vote = Vote::default();
    }

    /// Four bytes for each pixel, as a canvas has them.
    pub fn read(
        &mut self,
        pixels: &[u8],
        width: usize,
        height: usize,
        today: NaiveDate,
    ) -> Result<Reading, String> {
        let lines = self.lines(&Picture::new(pixels, width, height)?)?;
        // An uncertain line is not just left out, or another date would be taken instead.
        let certain: Vec<&str> =
            lines.iter().map(|it| if it.is_certain { it.text.as_str() } else { "" }).collect();
        let lines: Vec<String> = lines.iter().map(|it| it.text.clone()).collect();
        let date = dates::find(&lines, today);
        let passed = if date.is_none() { dates::find_passed(&lines, today) } else { None };
        let is_certain = match date {
            Some(_) => dates::find(&certain, today) == date,
            None => passed.is_some() && dates::find_passed(&certain, today) == passed,
        };
        let is_sure = self.vote.add(date.or(passed).filter(|_| is_certain)).is_some();
        Ok(Reading { lines, date, passed, is_certain, is_sure })
    }

    fn lines(&self, picture: &Picture) -> Result<Vec<Line>, String> {
        let mut areas = self.find(picture)?;
        let middle = picture.whole().centre();
        areas.sort_by(|a, b| {
            let far = |area: &Area| {
                let centre = area.centre();
                (centre[0] - middle[0]).hypot(centre[1] - middle[1])
            };
            far(a).total_cmp(&far(b))
        });
        areas.truncate(MOST_LINES);
        areas.sort_by(|a, b| a.centre()[1].total_cmp(&b.centre()[1]));
        let mut lines = Vec::new();
        for area in areas {
            lines.extend(self.text(picture, &area)?);
        }
        Ok(lines)
    }

    fn find(&self, picture: &Picture) -> Result<Vec<Area>, String> {
        const MEAN: [f32; 3] = [0.485, 0.456, 0.406];
        const SPREAD: [f32; 3] = [0.229, 0.224, 0.225];
        let whole = picture.whole();
        let scale = (SEARCHED / whole.width().max(whole.height())).min(1.0);
        let [width, height] = [whole.width(), whole.height()]
            .map(|side| ((side * scale / STEP).round() * STEP).max(STEP) as usize);
        let mut input = vec![0.0; 3 * height * width];
        picture.draw(&whole, width, height, width, &mut input, |colour, value| {
            (value - MEAN[colour]) / SPREAD[colour]
        });
        let map = self.find.run(input, height, width)?.to_vec();
        if map.len() != width * height {
            return Err("The first model answered something else".into());
        }
        let scale = [whole.width() / width as f32, whole.height() / height as f32];
        Ok(detect::lines(&map, width, scale))
    }

    fn text(&self, picture: &Picture, area: &Area) -> Result<Option<Line>, String> {
        let width = (LINE as f32 * area.width() / area.height()).ceil() as usize;
        let width = width.clamp(LINE, WIDEST);
        // What is left on the right stays grey.
        let row = width.max(NARROWEST);
        let mut input = vec![0.0; 3 * LINE * row];
        picture.draw(area, width, LINE, row, &mut input, |_, value| (value - 0.5) / 0.5);
        let output = self.read.run(input, LINE, row)?;
        let &[_, _, kinds] = output.shape() else {
            return Err("The second model answered something else".into());
        };
        Ok(spell(&output.to_vec(), kinds, &self.read.characters))
    }
}

/// A date counts once two readings in a row agree, as single ones may have wrong digits.
#[derive(Default)]
struct Vote {
    last: Option<NaiveDate>,
}

impl Vote {
    /// The date, if this reading confirms the one before. Readings without a date do not matter.
    fn add(&mut self, date: Option<NaiveDate>) -> Option<NaiveDate> {
        let date = date?;
        (self.last.replace(date) == Some(date)).then_some(date)
    }
}

/// The model says for each piece of the line how likely each character is. The first stands for
/// nothing, which also separates two of the same, and the last one that it knows is the space.
fn spell(likely: &[f32], kinds: usize, characters: &[String]) -> Option<Line> {
    let (mut text, mut last, mut sum, mut count) = (String::new(), 0, 0.0, 0);
    let mut is_certain = true;
    for piece in likely.chunks_exact(kinds) {
        let (best, value) = piece.iter().enumerate().max_by(|a, b| a.1.total_cmp(b.1))?;
        if best != 0 && best != last {
            let character = characters.get(best - 1).map_or(" ", String::as_str);
            text.push_str(character);
            is_certain &=
                *value >= SURE_DIGIT || !character.starts_with(|it: char| it.is_ascii_digit());
            (sum, count) = (sum + value, count + 1);
        }
        last = best;
    }
    let text = text.trim();
    (!text.is_empty() && sum / count as f32 >= SURE)
        .then(|| Line { text: with_dots(text), is_certain })
}

/// The model often takes the dots of a printer for commas: "2023.12,08". The rules for dates do not
/// know them, as no other reader does this.
fn with_dots(text: &str) -> String {
    static DATE: LazyLock<Regex> = LazyLock::new(|| {
        // Without `\d`, which would need the tables of Unicode.
        Regex::new("(?<![0-9])[0-9]{1,4}[.,] ?[0-9]{1,2}[.,] ?[0-9]{1,4}(?![0-9])")
            .expect("a valid pattern")
    });
    DATE.replace_all(text, |date: &fancy_regex::Captures| date[0].replace(',', ".")).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spells() {
        let characters = ["1", "2"].map(String::from);
        let spelt = |best: &[usize], sure: f32| {
            let mut likely = vec![0.0; best.len() * 4];
            for (at, best) in best.iter().enumerate() {
                likely[at * 4 + best] = sure;
            }
            spell(&likely, 4, &characters)
        };
        let line = |text: &str, is_certain| Some(Line { text: text.into(), is_certain });
        assert_eq!(spelt(&[0, 1, 1, 0, 1, 2, 3, 2, 0], 0.9), line("112 2", true));
        assert_eq!(spelt(&[1, 2], 0.55), line("12", false));
        assert_eq!(spelt(&[1, 2], 0.4), None);
        assert_eq!(spelt(&[0, 0], 0.9), None);
    }

    #[test]
    fn reads_commas_in_dates_as_dots() {
        assert_eq!(with_dots("2023.12,08_F3"), "2023.12.08_F3");
        assert_eq!(with_dots("EXP 23,02.2022"), "EXP 23.02.2022");
        assert_eq!(with_dots("1,99 1,234,567"), "1,99 1,234,567");
    }

    #[test]
    fn two_readings_have_to_agree() {
        let [one, other] = ["2027-03-12", "2027-08-12"].map(|it| it.parse().ok());
        let mut vote = Vote::default();
        assert_eq!(vote.add(one), None);
        assert_eq!(vote.add(other), None);
        assert_eq!(vote.add(None), None);
        assert_eq!(vote.add(other), other);
    }

    #[test]
    fn says_what_the_page_expects() {
        let reading = Reading {
            lines: vec!["MHD".into()],
            date: NaiveDate::from_ymd_opt(2027, 3, 12),
            ..Default::default()
        };
        let text = r#"{"lines":["MHD"],"date":"2027-03-12","passed":null,"is_certain":false,"is_sure":false}"#;
        assert_eq!(serde_json::to_string(&reading).unwrap(), text);
    }
}
