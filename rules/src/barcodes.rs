use crate::refusal::{Code, Refusal};

/// The form barcodes are stored in: 8, 13 or 14 digits with a valid check digit.
///
/// A UPC-A code is an EAN-13 code without its leading zero. Clients have to expand UPC-E.
pub fn normalise(code: &str) -> Result<String, Refusal> {
    if !code.bytes().all(|b| b.is_ascii_digit()) || !matches!(code.len(), 8 | 12 | 13 | 14) {
        return Err(Refusal::new(Code::InvalidBarcode, "This is not a product barcode"));
    }
    let sum: u32 = code
        .bytes()
        .rev()
        .enumerate()
        .map(|(i, b)| u32::from(b - b'0') * if i % 2 == 0 { 1 } else { 3 })
        .sum();
    if !sum.is_multiple_of(10) {
        return Err(Refusal::new(Code::InvalidBarcode, "The barcode was not read correctly"));
    }
    Ok(match code.len() {
        12 => format!("0{code}"),
        14 => code.strip_prefix('0').unwrap_or(code).to_owned(),
        _ => code.to_owned(),
    })
}

/// As `normalise`, for what somebody typed or a handheld scanner did.
///
/// They are often printed with spaces. A UPC-E code is expanded, as nobody else can do it here.
pub fn read_typed(text: &str) -> Result<String, Refusal> {
    let code: String = text.chars().filter(|&c| c != '-' && !c.is_whitespace()).collect();
    normalise(&code).or_else(|refusal| match code.as_bytes() {
        [start @ (b'0' | b'1'), short @ .., check]
            if code.len() == 8 && code.bytes().all(|b| b.is_ascii_digit()) =>
        {
            let mut whole = vec![*start];
            whole.extend(expand(short));
            whole.push(*check);
            normalise(&String::from_utf8_lossy(&whole))
        }
        _ => Err(refusal),
    })
}

/// The ten digits between number system and check digit, which are the same in both forms.
fn expand(short: &[u8]) -> Vec<u8> {
    let (start, last) = (&short[..5], short[5]);
    match last {
        b'0'..=b'2' => [&start[..2], &[last], b"0000", &start[2..]].concat(),
        b'3' => [&start[..3], b"00000", &start[3..]].concat(),
        b'4' => [&start[..4], b"00000", &start[4..]].concat(),
        _ => [start, b"0000", &[last]].concat(),
    }
}

/// Whether a normalised code is from a range that shops use for themselves.
///
/// Eight digits starting with 2 are such a range too, but Lidl, Aldi, Penny and others print them
/// on their own brands, always the same for a product. They have no room for a price or weight.
pub fn is_shop_internal(code: &str) -> bool {
    match code.len() {
        8 => code.starts_with('0'),
        13 => code.starts_with('2') || code.starts_with("02") || code.starts_with("04"),
        _ => false,
    }
}

/// Normalised, and one that means the same everywhere.
pub fn checked(code: &str) -> Result<String, Refusal> {
    let code = normalise(code)?;
    if is_shop_internal(&code) {
        let message = "This barcode only means something in one shop";
        return Err(Refusal::new(Code::InvalidBarcode, message));
    }
    Ok(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalises() {
        for (scanned, stored) in [
            ("3017620422003", "3017620422003"),
            ("036000291452", "0036000291452"),
            ("0036000291452", "0036000291452"),
            ("03017620422003", "3017620422003"),
            ("96385074", "96385074"),
        ] {
            assert_eq!(normalise(scanned).unwrap(), stored);
        }
        for wrong in ["", "3017620422004", "123", "30176204220o3", "٣٠١٧٦٢٠٤"] {
            assert_eq!(normalise(wrong).unwrap_err().code, Code::InvalidBarcode, "{wrong}");
        }
    }

    #[test]
    fn reads_what_was_typed() {
        assert_eq!(read_typed(" 3 017620-422003 ").unwrap(), "3017620422003");
        // UPC-E, one for each way to shorten it
        assert_eq!(read_typed("04252614").unwrap(), "0042100005264");
        for wrong in ["", "04252615", "24252615", "0425261", "0425261x", "٠٤٢٥٢٦١٤"] {
            assert_eq!(read_typed(wrong).unwrap_err().code, Code::InvalidBarcode, "{wrong}");
        }
    }

    #[test]
    fn finds_codes_of_one_shop() {
        for (code, internal) in [
            ("2012345678900", true),
            ("0212345678909", true),
            ("3017620422003", false),
            ("01234565", true),
            ("20238902", false), // A wafer from Lidl
        ] {
            assert_eq!(is_shop_internal(code), internal, "{code}");
        }
    }
}
