//! Pictures, and what the models get of them.

pub type Point = [f32; 2];

/// The colours are in the order red, green, blue and one that is not used.
pub struct Picture<'a> {
    pixels: &'a [u8],
    pub width: usize,
    pub height: usize,
}

/// Part of a picture that is a rectangle, but can be turned: a corner and the two sides from there.
#[derive(Clone, Copy, Debug)]
pub struct Area {
    pub corner: Point,
    pub right: Point,
    pub down: Point,
}

impl Area {
    pub fn width(&self) -> f32 {
        self.right[0].hypot(self.right[1])
    }

    pub fn height(&self) -> f32 {
        self.down[0].hypot(self.down[1])
    }

    pub fn centre(&self) -> Point {
        [0, 1].map(|i| self.corner[i] + (self.right[i] + self.down[i]) / 2.0)
    }
}

impl<'a> Picture<'a> {
    pub fn new(pixels: &'a [u8], width: usize, height: usize) -> Result<Self, String> {
        if width == 0 || height == 0 || pixels.len() != width * height * 4 {
            return Err("This is not a picture of this size".into());
        }
        Ok(Self { pixels, width, height })
    }

    pub fn whole(&self) -> Area {
        Area {
            corner: [0.0, 0.0],
            right: [self.width as f32, 0.0],
            down: [0.0, self.height as f32],
        }
    }

    /// Writes an area in another size into the left of `into`, which has the three colours one after
    /// the other, blue first as the models know it, each with rows of `row` numbers. `tone` gets the
    /// colour and its value from 0 to 1.
    pub fn draw(
        &self,
        area: &Area,
        width: usize,
        height: usize,
        row: usize,
        into: &mut [f32],
        tone: impl Fn(usize, f32) -> f32,
    ) {
        // A pixel of the result is the mean of several, or thin lines would be lost in small ones.
        let steps = |from: f32, to: usize| (from / to as f32).round().clamp(1.0, 6.0) as usize;
        let (across, along) = (steps(area.width(), width), steps(area.height(), height));
        let share = 1.0 / (across * along * 255) as f32;
        for y in 0..height {
            for x in 0..width {
                let mut sum = [0.0f32; 3];
                for j in 0..along {
                    let v = (y as f32 + (j as f32 + 0.5) / along as f32) / height as f32;
                    for i in 0..across {
                        let u = (x as f32 + (i as f32 + 0.5) / across as f32) / width as f32;
                        let at = [0, 1]
                            .map(|k| area.corner[k] + u * area.right[k] + v * area.down[k] - 0.5);
                        self.add(at, &mut sum);
                    }
                }
                for (colour, sum) in sum.iter().rev().enumerate() {
                    into[(colour * height + y) * row + x] = tone(colour, sum * share);
                }
            }
        }
    }

    /// Adds the colour between four pixels. Outside, the picture goes on as it is at its edge.
    fn add(&self, at: Point, sum: &mut [f32; 3]) {
        let x = at[0].clamp(0.0, (self.width - 1) as f32);
        let y = at[1].clamp(0.0, (self.height - 1) as f32);
        let (left, top) = (x as usize, y as usize);
        let (right, bottom) = ((left + 1).min(self.width - 1), (top + 1).min(self.height - 1));
        let (u, v) = (x - left as f32, y - top as f32);
        for (x, y, share) in [
            (left, top, (1.0 - u) * (1.0 - v)),
            (right, top, u * (1.0 - v)),
            (left, bottom, (1.0 - u) * v),
            (right, bottom, u * v),
        ] {
            let pixel = &self.pixels[(y * self.width + x) * 4..][..3];
            for (sum, value) in sum.iter_mut().zip(pixel) {
                *sum += share * f32::from(*value);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Two by two: red, green, blue, white.
    const PIXELS: [u8; 16] = [255, 0, 0, 9, 0, 255, 0, 9, 0, 0, 255, 9, 255, 255, 255, 9];

    fn drawn(area: &Area, width: usize, height: usize) -> Vec<f32> {
        let mut into = vec![0.0; 3 * width * height];
        let picture = Picture::new(&PIXELS, 2, 2).unwrap();
        picture.draw(area, width, height, width, &mut into, |_, value| value);
        into.iter().map(|value| (value * 100.0).round() / 100.0).collect()
    }

    #[test]
    fn draws() {
        let whole = Picture::new(&PIXELS, 2, 2).unwrap().whole();
        // Blue, green, red
        assert_eq!(drawn(&whole, 2, 2), [0., 0., 1., 1., 0., 1., 0., 1., 1., 0., 0., 1.]);
        assert_eq!(drawn(&whole, 1, 1), [0.5, 0.5, 0.5]);
        // Read from the bottom to the top
        let turned = Area { corner: [0.0, 2.0], right: [0.0, -2.0], down: [2.0, 0.0] };
        assert_eq!(drawn(&turned, 2, 2)[..4], [1., 0., 1., 0.]);
    }

    #[test]
    fn refuses_other_sizes() {
        assert!(Picture::new(&PIXELS, 2, 3).is_err());
        assert!(Picture::new(&[], 0, 0).is_err());
    }
}
