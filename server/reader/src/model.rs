//! The files of the models, as `prepare.py` writes them: ONNX, whose weights have 16 instead of 32
//! bits, which makes them half as large. They are made longer again here, since that is what the
//! models calculate with.

use rten::Model;
use rten_tensor::prelude::*;
use rten_tensor::{NdTensor, Tensor};

const MAGIC: &[u8] = b"TKM1";

pub struct Network {
    model: Model,
    /// What it can read, by the number it gives. Empty for the one that only finds text.
    pub characters: Vec<String>,
}

impl Network {
    pub fn new(file: &[u8]) -> Result<Self, String> {
        let (characters, onnx) = unpack(file).ok_or("This is not a model for this reader")?;
        let model = Model::load(onnx).map_err(|error| error.to_string())?;
        Ok(Self { model, characters })
    }

    /// `input` has three colours of `height` x `width`. The answer comes with its shape.
    pub fn run(&self, input: Vec<f32>, height: usize, width: usize) -> Result<Tensor<f32>, String> {
        let input = NdTensor::from_data([1, 3, height, width], input);
        // The others are only there for the plan, see `with_stops` in prepare.py.
        let (inputs, outputs) = (self.model.input_ids(), self.model.output_ids());
        let input = vec![(inputs[0], input.view().into())];
        let mut values = self.model.run(input, outputs, None).map_err(|error| error.to_string())?;
        let output = values.pop().ok_or("The model has no answer")?;
        output.try_into().map_err(|_| "The model answered something else".to_string())
    }
}

/// The characters, one in a line, and pieces that take turns: bytes to copy, and numbers of 16 bits.
/// Each has its length in front of it, in bytes.
fn unpack(file: &[u8]) -> Option<(Vec<String>, Vec<u8>)> {
    let mut rest = file.strip_prefix(MAGIC)?;
    let mut piece = || -> Option<&[u8]> {
        let (length, after) = rest.split_first_chunk::<4>()?;
        let (piece, after) = after.split_at_checked(u32::from_le_bytes(*length) as usize)?;
        rest = after;
        Some(piece)
    };
    let characters = std::str::from_utf8(piece()?).ok()?;
    let characters = characters.split('\n').filter(|it| !it.is_empty()).map(String::from).collect();
    let mut onnx = Vec::with_capacity(file.len() * 2);
    while let Some(bytes) = piece() {
        onnx.extend_from_slice(bytes);
        let Some(halves) = piece() else { break };
        for half in halves.as_chunks::<2>().0 {
            onnx.extend_from_slice(&longer(u16::from_le_bytes(*half)).to_le_bytes());
        }
    }
    rest.is_empty().then_some((characters, onnx))
}

fn longer(half: u16) -> f32 {
    let sign = if half & 0x8000 == 0 { 1.0 } else { -1.0 };
    let (exponent, fraction) = (i32::from(half >> 10 & 0x1f), f32::from(half & 0x3ff));
    sign * match exponent {
        0 => fraction * 2f32.powi(-24),
        31 if fraction == 0.0 => f32::INFINITY,
        31 => f32::NAN,
        _ => (1024.0 + fraction) * 2f32.powi(exponent - 25),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_get_longer() {
        for (half, number) in [
            (0x0000, 0.0),
            (0x3c00, 1.0),
            (0xc000, -2.0),
            (0x3555, 0.333_251_95),
            (0x7bff, 65504.0),
            (0x0001, 5.960_464_5e-8),
            (0x0400, 6.103_515_6e-5),
            (0xfc00, f32::NEG_INFINITY),
        ] {
            assert_eq!(longer(half), number);
        }
        assert!(longer(0x7e00).is_nan());
    }

    #[test]
    fn unpacks() {
        let mut file = MAGIC.to_vec();
        for piece in [&b"a\nb\n \n"[..], b"start", &[0x00, 0x3c, 0x00, 0xc0], b"end"] {
            file.extend((piece.len() as u32).to_le_bytes());
            file.extend(piece);
        }
        let (characters, onnx) = unpack(&file).unwrap();
        assert_eq!(characters, ["a", "b", " "]);
        let expected =
            [&b"start"[..], &1f32.to_le_bytes(), &(-2f32).to_le_bytes(), b"end"].concat();
        assert_eq!(onnx, expected);
        assert!(unpack(&file[..file.len() - 1]).is_none());
        assert!(unpack(b"<!doctype html>").is_none());
    }
}
