//! From the answer of the first model, how likely each pixel is text, to the lines of text.

use crate::picture::{Area, Point};

const LIKELY: f32 = 0.3;
/// How likely a line has to be on average.
const SURE: f32 = 0.6;
/// The model marks the inside of a line. This is by how much it is larger.
const MARGIN: f32 = 1.5;
const SMALLEST: f32 = 3.0;

/// `map` has rows of `width` numbers. The areas are in a picture that is larger by `scale`.
pub fn lines(map: &[f32], width: usize, scale: [f32; 2]) -> Vec<Area> {
    let height = map.len() / width;
    let mut seen = vec![false; map.len()];
    let mut found = Vec::new();
    let mut open = Vec::new();
    for start in 0..map.len() {
        if seen[start] || map[start] <= LIKELY {
            continue;
        }
        // Everything that hangs together. For its outline, both ends of each row are enough.
        let mut ends = vec![None::<(usize, usize)>; height];
        let (mut sum, mut count) = (0.0, 0);
        seen[start] = true;
        open.push(start);
        while let Some(at) = open.pop() {
            let (x, y) = (at % width, at / width);
            (sum, count) = (sum + map[at], count + 1);
            let end = ends[y].get_or_insert((x, x));
            *end = (end.0.min(x), end.1.max(x));
            for y in y.saturating_sub(1)..(y + 2).min(height) {
                for x in x.saturating_sub(1)..(x + 2).min(width) {
                    let next = y * width + x;
                    if !seen[next] && map[next] > LIKELY {
                        seen[next] = true;
                        open.push(next);
                    }
                }
            }
        }
        if sum / (count as f32) < SURE {
            continue;
        }
        let points: Vec<Point> = ends
            .iter()
            .enumerate()
            .filter_map(|(y, end)| {
                end.map(|(from, to)| [[from as f32, y as f32], [to as f32, y as f32]])
            })
            .flatten()
            .collect();
        if let Some(area) = smallest(&points).and_then(larger) {
            found.push(upright(area, scale));
        }
    }
    found
}

/// The smallest rectangle around the points: one of its sides is on a side of their outline.
fn smallest(points: &[Point]) -> Option<Area> {
    let outline = outline(points);
    let mut best: Option<(f32, Area)> = None;
    for (i, a) in outline.iter().enumerate() {
        let b = outline[(i + 1) % outline.len()];
        let length = (b[0] - a[0]).hypot(b[1] - a[1]);
        if length == 0.0 {
            continue;
        }
        let along = [(b[0] - a[0]) / length, (b[1] - a[1]) / length];
        let across = [-along[1], along[0]];
        let range = |by: Point| {
            outline
                .iter()
                .map(|p| p[0] * by[0] + p[1] * by[1])
                .fold((f32::INFINITY, f32::NEG_INFINITY), |(low, high), at| {
                    (low.min(at), high.max(at))
                })
        };
        let ((left, right), (top, bottom)) = (range(along), range(across));
        let size = (right - left) * (bottom - top);
        if best.is_none_or(|(smallest, _)| size < smallest) {
            let area = Area {
                corner: [0, 1].map(|k| along[k] * left + across[k] * top),
                right: along.map(|k| k * (right - left)),
                down: across.map(|k| k * (bottom - top)),
            };
            best = Some((size, area));
        }
    }
    best.map(|(_, area)| area)
}

/// The convex hull, by Andrew's algorithm. The points are sorted by row.
fn outline(points: &[Point]) -> Vec<Point> {
    let mut outline: Vec<Point> = Vec::new();
    let mut half = |points: &mut dyn Iterator<Item = &Point>| {
        let start = outline.len();
        for p in points {
            while let [.., a, b] = outline[start..] {
                if (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]) > 0.0 {
                    break;
                }
                outline.pop();
            }
            outline.push(*p);
        }
        outline.pop();
    };
    half(&mut points.iter());
    half(&mut points.iter().rev());
    outline
}

fn larger(area: Area) -> Option<Area> {
    let (width, height) = (area.width(), area.height());
    if width.min(height) < SMALLEST {
        return None;
    }
    let by = width * height * MARGIN / (2.0 * (width + height));
    let (along, across) = (area.right.map(|k| k / width), area.down.map(|k| k / height));
    Some(Area {
        corner: [0, 1].map(|k| area.corner[k] - by * (along[k] + across[k])),
        right: along.map(|k| k * (width + 2.0 * by)),
        down: across.map(|k| k * (height + 2.0 * by)),
    })
}

/// Text goes to the right, or from the top to the bottom if the line is much higher than wide.
/// Which side of the rectangle is which depends only on how it was found.
fn upright(area: Area, scale: [f32; 2]) -> Area {
    let scaled = |p: Point| [p[0] * scale[0], p[1] * scale[1]];
    let mut area =
        Area { corner: scaled(area.corner), right: scaled(area.right), down: scaled(area.down) };
    // The side that is more level goes to the right.
    if area.right[0].abs() < area.right[1].abs() {
        area = Area { corner: area.corner, right: area.down, down: area.right };
    }
    let turn = |corner: Point, side: Point| [0, 1].map(|k| corner[k] + side[k]);
    if area.right[0] < 0.0 {
        area.corner = turn(area.corner, area.right);
        area.right = area.right.map(|k| -k);
    }
    if area.down[1] < 0.0 {
        area.corner = turn(area.corner, area.down);
        area.down = area.down.map(|k| -k);
    }
    if area.height() > 1.5 * area.width() {
        area = Area {
            corner: turn(area.corner, area.right),
            right: area.down,
            down: area.right.map(|k| -k),
        };
    }
    area
}

#[cfg(test)]
mod tests {
    use super::*;

    const WIDTH: usize = 100;

    /// A map with a bar of 60 x 8 around the middle, turned by some degrees.
    fn bar(degrees: f32, likely: f32) -> Vec<f32> {
        let (sin, cos) = degrees.to_radians().sin_cos();
        (0..WIDTH * WIDTH)
            .map(|at| {
                let (x, y) = ((at % WIDTH) as f32 - 50.0, (at / WIDTH) as f32 - 50.0);
                let (along, across) = (x * cos + y * sin, y * cos - x * sin);
                if along.abs() <= 30.0 && across.abs() <= 4.0 { likely } else { 0.0 }
            })
            .collect()
    }

    fn one(map: &[f32]) -> Area {
        let found = lines(map, WIDTH, [2.0, 2.0]);
        assert_eq!(found.len(), 1);
        found[0]
    }

    #[test]
    fn finds_lines() {
        for degrees in [0.0, 12.0, -30.0] {
            let area = one(&bar(degrees, 0.9));
            let turned = area.right[1].atan2(area.right[0]).to_degrees();
            assert!((turned - degrees).abs() < 2.0, "{turned} for {degrees}");
            // Larger by 60 x 8 x 1.5 / (2 x 68) = 5.3 on each side, and twice as large.
            assert!((area.width() - 141.0).abs() < 5.0, "{area:?}");
            assert!((area.height() - 37.0).abs() < 5.0, "{area:?}");
            let centre = area.centre();
            assert!((centre[0] - 100.0).abs() < 2.0 && (centre[1] - 100.0).abs() < 2.0);
        }
    }

    #[test]
    fn reads_from_the_top_to_the_bottom() {
        let area = one(&bar(90.0, 0.9));
        assert!(area.right[1] > 0.0 && area.down[0] < 0.0, "{area:?}");
        assert!(area.width() > area.height());
    }

    #[test]
    fn leaves_out_what_is_not_likely() {
        assert!(lines(&bar(0.0, 0.5), WIDTH, [1.0, 1.0]).is_empty());
        assert!(lines(&bar(0.0, 0.2), WIDTH, [1.0, 1.0]).is_empty());
        let mut dot = vec![0.0; WIDTH * WIDTH];
        dot[5050] = 1.0;
        assert!(lines(&dot, WIDTH, [1.0, 1.0]).is_empty());
    }
}
