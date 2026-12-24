//! Which drawings and colours a product can have.

use crate::drawings::DRAWINGS;
use crate::rows::Look;

pub const NO_SHAPE: &str = "other";
const BOXES: [&str; 2] = ["tall-box", "flat-box"];

pub fn is_shape(shape: &str) -> bool {
    shape == "box" || (!BOXES.contains(&shape) && palettes(shape).is_some())
}

/// Whether a product of this shape can look like this.
pub fn fits(look: &Look, shape: Option<&str>) -> bool {
    let shape = shape.unwrap_or(NO_SHAPE);
    let is_drawn_so =
        if shape == "box" { BOXES.contains(&look.drawing.as_str()) } else { look.drawing == shape };
    is_drawn_so
        && palettes(&look.drawing).is_some_and(|names| names.contains(&look.palette.as_str()))
}

fn palettes(drawing: &str) -> Option<&'static [&'static str]> {
    let index = DRAWINGS.binary_search_by_key(&drawing, |(name, _)| name).ok()?;
    Some(DRAWINGS[index].1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn looks_belong_to_shapes() {
        let look = |drawing: &str, palette: &str| Look {
            drawing: drawing.into(),
            palette: palette.into(),
        };
        assert!(fits(&look("tin", "navy"), Some("tin")));
        assert!(fits(&look("flat-box", "ice"), Some("box")));
        assert!(fits(&look("other", "kraft"), None));
        for (drawing, palette) in [("tall-box", "ice"), ("tin", "navy"), ("box", "ice"), ("?", "?")]
        {
            assert!(!fits(&look(drawing, palette), Some("box")), "{drawing} {palette}");
        }
        assert!(is_shape("box") && is_shape("other") && !is_shape("tall-box"));
    }
}
