//! Records of Open Food Facts, as its API and its exports have them. They are typed in by volunteers,
//! so any field can hold anything. What cannot be understood is left out.

use std::collections::BTreeSet;

use serde_json::Value;
use unicode_normalization::UnicodeNormalization;

use crate::names::{clean_text, fold, is_space, key};
use crate::rows::{ProductInfo, Size, Unit};

/// What to ask the API for
pub const FIELDS: &[&str] = &[
    "code",
    "lang",
    "product_name",
    "product_name_de",
    "product_name_fr",
    "product_name_en",
    "brands",
    "quantity",
    "product_quantity",
    "product_quantity_unit",
    "categories_tags",
    "packaging_tags",
    "packagings",
    "image_front_small_url",
    "image_front_url",
];

/// `product` is a record with these fields, or some of them.
pub fn product_info(code: &str, product: &Value) -> ProductInfo {
    let names = ["product_name", "product_name_de", "product_name_fr", "product_name_en"];
    let categories = categories(product);
    ProductInfo {
        name: names.iter().find_map(|name| text(product[name].as_str()?)),
        brand: product["brands"].as_str().and_then(|all| text(all.split(',').next()?)),
        size: size(product),
        categories: (!categories.is_empty()).then_some(categories),
        shape: shape(product).map(str::to_owned),
        look: None,
        picture: picture_url(product).map(|_| format!("/api/v1/pictures/{code}")),
    }
}

/// The small front picture, if it is where Open Food Facts keeps its pictures.
pub fn picture_url(product: &Value) -> Option<&str> {
    let urls = ["image_front_small_url", "image_front_url"];
    urls.iter().filter_map(|field| product[field].as_str()).find(|url| is_trusted(url))
}

fn is_trusted(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else { return false };
    let host = rest.split(['/', '?', '#']).next().unwrap_or_default().to_ascii_lowercase();
    // No name, password or port, and nothing that others could read in another way
    host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
        && !url.contains(|c: char| c.is_ascii_control())
        && (host == "openfoodfacts.org" || host.ends_with(".openfoodfacts.org"))
}

fn text(value: &str) -> Option<String> {
    let value = clean_text(&htmlize::unescape(value));
    let value: String = value.chars().take(200).collect();
    let value: String = value.trim_end().nfc().collect();
    (!value.is_empty()).then_some(value)
}

fn strings(value: &Value) -> impl Iterator<Item = &str> {
    value.as_array().into_iter().flatten().filter_map(Value::as_str)
}

// Size

fn unit(name: &str) -> Option<(f64, Unit)> {
    Some(match name {
        "g" | "gr" | "gram" | "grams" | "gramm" | "gramme" | "grammes" => (1.0, Unit::Gram),
        "kg" => (1000.0, Unit::Gram),
        "ml" => (1.0, Unit::Millilitre),
        "cl" => (10.0, Unit::Millilitre),
        "dl" => (100.0, Unit::Millilitre),
        "l" | "liter" | "litre" | "litres" => (1000.0, Unit::Millilitre),
        _ => return None,
    })
}

fn in_base_unit(value: f64, name: &str) -> Option<Size> {
    let (factor, unit) = unit(name)?;
    let value: f64 = format!("{:.3}", value * factor).parse().ok()?;
    (0.001..=1_000_000.0).contains(&value).then_some(Size { value, unit })
}

fn size(product: &Value) -> Option<Size> {
    let quantity = match &product["product_quantity"] {
        Value::Number(number) => number.as_f64(),
        Value::String(number) => number.trim_matches(is_space).parse().ok(),
        _ => None,
    };
    let unit = product["product_quantity_unit"].as_str();
    let stated = quantity
        .zip(unit)
        .and_then(|(quantity, unit)| in_base_unit(quantity, &key(unit.trim_matches(is_space))));
    if stated.is_some() {
        return stated;
    }
    let text = product["quantity"].as_str().filter(|text| text.chars().count() <= 100)?;
    let text = text.trim_matches(is_space);
    quantity_in(&key(text)).or_else(|| pieces(&fold(text)))
}

/// Reads a text from the start. What does not fit stays.
#[derive(Clone, Copy)]
struct Reader<'a>(&'a str);

impl<'a> Reader<'a> {
    /// Between one and `most` of them
    fn take(&mut self, most: usize, fits: impl Fn(char) -> bool) -> Option<&'a str> {
        let mut end = 0;
        for (at, c) in self.0.char_indices().take(most) {
            if !fits(c) {
                break;
            }
            end = at + c.len_utf8();
        }
        let (taken, rest) = self.0.split_at(end);
        self.0 = rest;
        (end > 0).then_some(taken)
    }

    fn digits(&mut self, most: usize) -> Option<&'a str> {
        self.take(most, |c| c.is_ascii_digit())
    }

    fn skip_spaces(&mut self) {
        self.0 = self.0.trim_start_matches(is_space);
    }

    /// 6 x
    fn multiplier(&mut self) -> Option<f64> {
        let mut ahead = *self;
        let count = ahead.digits(4)?;
        ahead.skip_spaces();
        ahead.take(1, is_times)?;
        ahead.skip_spaces();
        *self = ahead;
        count.parse().ok()
    }
}

fn is_times(c: char) -> bool {
    matches!(c, 'x' | '×' | '*')
}

/// The total of a multipack. `None` if there is more than one way to read it. In lower case.
fn quantity_in(text: &str) -> Option<Size> {
    let (text, note) = without_note(text.trim_matches(is_space));
    let mut reader = Reader(text);
    let mut count = 1.0;
    while let Some(times) = reader.multiplier() {
        count *= times;
    }
    // 1,5 l
    let start = reader.0;
    let whole = reader.digits(6)?;
    let mut fraction = reader;
    let part = fraction.take(1, |c| c == '.' || c == ',').and_then(|_| fraction.digits(4));
    if part.is_some() {
        reader = fraction;
    }
    if part.is_some_and(|part| part.len() == 3) && !whole.starts_with('0') {
        return None; // 1.000 can be one or a thousand
    }
    let number: f64 = start[..start.len() - reader.0.len()].replace(',', ".").parse().ok()?;
    reader.skip_spaces();
    let letters = reader;
    let unit = reader.take(usize::MAX, |c| c.is_ascii_lowercase())?;
    // The letters can end with the x of "l x 6", and with the e that stands for "estimated".
    let (unit, after) = (1..=unit.len())
        .rev()
        .find_map(|length| Some((&unit[..length], after_unit(Reader(&letters.0[length..]))?)))?;
    let size = in_base_unit(count * after * number, unit);
    // "1 kg (2 x 500 g)" is clear, "125 g (x 4)" is not.
    if has_multiple(note) && quantity_in(note) != size {
        return None;
    }
    size
}

/// How many of them, if nothing else follows.
fn after_unit(mut rest: Reader) -> Option<f64> {
    rest.take(1, |c| c == '.');
    let mut count = 1.0;
    let mut times = rest;
    times.skip_spaces();
    if times.take(1, is_times).is_some() {
        times.skip_spaces();
        count = times.digits(4)?.parse().ok()?;
        rest = times;
    }
    rest.skip_spaces();
    rest.take(1, |c| c == 'e' || c == '℮');
    rest.0.is_empty().then_some(count)
}

/// What stands in brackets at the end
fn without_note(text: &str) -> (&str, &str) {
    let parts = text.split_once('(').and_then(|(before, rest)| {
        let (note, after) = rest.split_once(')')?;
        let is_note = !before.is_empty()
            && !before.contains(')')
            && !note.contains('(')
            && after.chars().all(|c| is_space(c) || matches!(c, '.' | 'e' | '℮'));
        is_note.then_some((before.trim_matches(is_space), note.trim_matches(is_space)))
    });
    parts.unwrap_or((text, ""))
}

fn has_multiple(note: &str) -> bool {
    let around: Vec<_> = note.split(is_times).collect();
    around.windows(2).any(|sides| {
        let before = sides[0].trim_end_matches(is_space);
        let after = sides[1].trim_start_matches(is_space);
        before.ends_with(|c: char| c.is_ascii_digit())
            || after.starts_with(|c: char| c.is_ascii_digit())
    })
}

/// In lower case and without accents. Eggs are what is most often sold by number.
#[rustfmt::skip]
const PIECES: &[&str] = &[
    "piece", "pieces", "pc", "pcs", "egg", "eggs",
    "stuck", "stucke", "stk", "stck", "ei", "eier",
    "oeuf", "oeufs", "œuf", "œufs", // "pièces" is like the English word
    "pezzo", "pezzi", "pz", "uovo", "uova",
    "pieza", "piezas", "huevo", "huevos",
    "stuks", "eieren",
    "τεμαχιο", "τεμαχια", "τεμ", "αυγο", "αυγα",
];

/// Only if it says nothing else: "10 Stück", but neither "10" nor "6 eggs, 318 g".
///
/// One piece says nothing about the size, and is often something that is weighed.
fn pieces(text: &str) -> Option<Size> {
    let mut reader = Reader(text);
    let count: u32 = reader.digits(5)?.parse().ok()?;
    reader.skip_spaces();
    let word = reader.0.strip_suffix('.').unwrap_or(reader.0);
    let fits = PIECES.contains(&word) && (2..=10_000).contains(&count);
    fits.then(|| Size { value: count.into(), unit: Unit::Pieces })
}

// Categories

/// Most general first, as they come. Tags without an English name are left out.
fn categories(product: &Value) -> Vec<String> {
    let mut result: Vec<String> = Vec::new();
    for tag in english_categories(product) {
        let words: Vec<_> = tag.split('-').filter(|word| !word.is_empty()).collect();
        let mut name = words.join(" ").replace(" based", "-based");
        if let Some(rest) = name.strip_prefix("non ") {
            name = format!("non-{rest}");
        }
        let mut name = name.replace(" non ", " non-").replace("-non ", "-non-");
        name[..1].make_ascii_uppercase();
        if !result.contains(&name) {
            result.push(name);
        }
    }
    result
}

fn english_categories(product: &Value) -> Vec<&str> {
    strings(&product["categories_tags"])
        .filter_map(|tag| tag.strip_prefix("en:"))
        .filter(|tag| {
            (2..=100).contains(&tag.len())
                && !tag.starts_with('-')
                && tag.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
                && tag.bytes().any(|b| b.is_ascii_lowercase())
        })
        .collect()
}

// Shapes of packages

type Words = BTreeSet<String>;

fn has(words: &Words, any: &[&str]) -> bool {
    any.iter().any(|word| words.contains(*word))
}

fn shape(product: &Value) -> Option<&'static str> {
    let categories = english_categories(product);
    let usual = categories.iter().rev().find_map(|category| {
        CATEGORY_SHAPES.iter().find(|(name, _)| name == category).map(|(_, shape)| *shape)
    });
    let shape = packaging_shape(product, &categories);
    match (shape, usual) {
        // The packaging only says that it is a bottle, the category which kind.
        (Some("bottle"), Some("wine" | "beer" | "sparkling" | "spirits" | "dasher"))
        | (Some("tin"), Some("flattin"))
        | (Some("filmtray"), Some("tray"))
        | (Some("bag"), Some("sachet" | "vacuum" | "spaghetti"))
        | (Some("box" | "tin"), Some("capsules")) => usual,
        (Some("bottle"), _) if categories.contains(&"sodas") => {
            Some(if is_glass(product) { "sodaglass" } else { "soda" })
        }
        _ => shape.or(usual),
    }
}

fn is_glass(product: &Value) -> bool {
    let mut all = tag_words(product).into_iter().chain(part_words(product));
    all.any(|words| has(&words, GLASS) || has(&words, &["glasflasche"]))
}

fn packaging_shape(product: &Value, categories: &[&str]) -> Option<&'static str> {
    let tags = tag_words(product);
    // The tags describe one package together, each of the packagings stands for itself.
    let together = tags.iter().flatten().cloned().collect();
    first_shape(&[together]).or_else(|| first_shape(&part_words(product))).or_else(|| {
        let is_conserved = tags.iter().any(|words| has(words, CONSERVED))
            || categories.iter().any(|category| category.starts_with("canned-"));
        is_conserved.then_some("tin")
    })
}

fn tag_words(product: &Value) -> Vec<Words> {
    let all = strings(&product["packaging_tags"]).map(words);
    all.filter(|words| !has(words, PARTS)).collect()
}

fn part_words(product: &Value) -> Vec<Words> {
    let packagings = product["packagings"].as_array().into_iter().flatten();
    packagings
        .filter(|part| part.is_object())
        .map(|part| {
            let texts = [&part["shape"], &part["material"]];
            texts.iter().filter_map(|text| text.as_str()).flat_map(words).collect()
        })
        .filter(|words| !has(words, PARTS))
        .collect()
}

/// Without language, accents and plural: `fr:boîtes-métal` is `boite`, `metal`.
fn words(tag: &str) -> Words {
    let tag = key(&tag.chars().take(200).collect::<String>());
    let is_language = |start: &str| start.bytes().all(|b| b.is_ascii_lowercase());
    let tag = match tag.split_once(':') {
        Some((start, rest)) if start.len() == 2 && is_language(start) => rest,
        _ => &tag,
    };
    let tag = fold(tag);
    // In "jar with metal lid", only the jar matters.
    let is_letter = |c: char| c.is_alphanumeric() || c == '_';
    let mut parts = tag.split(|c| !is_letter(c));
    let end = parts.find(|part| matches!(*part, "with" | "avec" | "mit"));
    let end = end.map_or(tag.len(), |word| word.as_ptr() as usize - tag.as_ptr() as usize);
    let mut result = Words::new();
    for word in tag[..end].split(|c: char| !c.is_ascii_lowercase()).filter(|word| !word.is_empty())
    {
        if let Some(single) = word.strip_suffix('s').filter(|_| word != "glass") {
            result.insert(single.to_owned());
        }
        result.insert(word.to_owned());
    }
    result
}

fn replace(shapes: &mut BTreeSet<&'static str>, old: &[&str], new: &'static str) {
    shapes.retain(|shape| !old.contains(shape));
    shapes.insert(new);
}

fn first_shape(parts: &[Words]) -> Option<&'static str> {
    let mut found = BTreeSet::new();
    for words in parts {
        let fitting = SHAPE_WORDS.iter().filter(|(_, names)| has(words, names));
        let mut shapes: BTreeSet<&str> = fitting.map(|(shape, _)| *shape).collect();
        let both = |a: &[&str], b: &[&str]| has(words, a) && has(words, b);
        if words.contains("brick") && has(words, CARDBOARD) && !has(words, &["tetra", "composite"])
        {
            replace(&mut shapes, &["carton"], "box");
        }
        if both(&["pot"], GLASS) {
            replace(&mut shapes, &["tub"], "jar");
        }
        if shapes.contains("box") && has(words, METAL) && !has(words, CARDBOARD) {
            replace(&mut shapes, &["box"], "tin");
        }
        if shapes.contains("tin") && has(words, &["drink", "beverage", "boisson", "getranke"]) {
            replace(&mut shapes, &["tin"], "can");
        }
        if has(words, &["egg", "oeuf", "eier"])
            && (shapes.contains("box") || shapes.contains("filmtray"))
        {
            shapes = BTreeSet::from(["tray"]);
        }
        if ["bag", "in", "box"].iter().all(|word| words.contains(*word)) {
            replace(&mut shapes, &["bag", "box"], "baginbox");
        }
        if both(&["six"], &["pack"]) {
            shapes.insert("sixpack");
        }
        if both(&["sous"], &["vide"]) {
            shapes.insert("vacuum");
        }
        if both(&["butcher", "boucher", "metzger"], &["paper", "papier"]) {
            shapes.insert("parcel");
        }
        if both(&["clip", "bail"], &["jar"]) {
            replace(&mut shapes, &["jar"], "clipjar");
        }
        found.extend(shapes);
    }
    SHAPE_WORDS.iter().map(|(shape, _)| *shape).find(|shape| found.contains(shape))
}

const PARTS: &[&str] = &[
    "lid",
    "cap",
    "cork",
    "couvercle",
    "bouchon",
    "capsule",
    "opercule",
    "deckel",
    "verschluss",
    "seal",
    "label",
    "etikett",
    "etiquette",
    "sleeve",
    "straw",
];
const GLASS: &[&str] = &["glass", "verre", "glas"];
const METAL: &[&str] =
    &["metal", "metall", "steel", "acier", "stahl", "aluminium", "tinplate", "weissblech"];
const CARDBOARD: &[&str] = &["cardboard", "carton", "karton", "pappe"];
const CONSERVED: &[&str] = &["canned", "conserve", "konserve"];

/// If several fit, the first one wins: what is around the food (a jar) before what several of
/// them are sold in (a box). Words are in lower case and without accents.
const SHAPE_WORDS: &[(&str, &[&str])] = &[
    (
        "carton",
        &[
            "tetra",
            "tetrapak",
            "tetrabrik",
            "elopak",
            "combibloc",
            "brick",
            "brik",
            "brique",
            "getrankekarton",
        ],
    ),
    ("spray", &["aerosol", "spray", "spruhdose", "spruhflasche", "vaporisateur"]),
    ("can", &["canette", "getrankedose"]),
    ("tin", &["can", "tin", "dose", "dosen", "konservendose", "blechdose"]),
    ("clipjar", &["bugelglas", "weckglas", "clipjar", "bailjar"]),
    ("jar", &["jar", "bocal", "bocaux", "konservenglas", "schraubglas", "einmachglas"]),
    ("sixpack", &["sixpack", "sechserpack", "sechsertrager"]),
    ("crate", &["bierkasten", "getrankekasten"]),
    ("jerrycan", &["jerrycan", "kanister", "bidon"]),
    ("squeeze", &["squeeze"]),
    ("bottle", &["bottle", "bouteille", "flasche", "glasflasche", "plastikflasche", "flacon"]),
    ("jug", &["jug"]),
    ("tube", &["tube"]),
    ("mill", &["grinder", "mill", "muhle", "gewurzmuhle", "pfeffermuhle", "salzmuhle", "moulin"]),
    ("shaker", &["shaker", "streuer", "saupoudreur"]),
    ("punnet", &["punnet"]),
    ("clamshell", &["clamshell"]),
    ("multipack", &["multipack"]),
    ("canister", &["canister"]),
    ("bucket", &["bucket", "eimer", "seau", "seaux"]),
    ("herbpot", &["blumentopf", "krautertopf", "kraeutertopf", "plantpot"]),
    ("tub", &["tub", "pot", "cup", "becher", "plastikbecher", "gobelet"]),
    ("foil", &["aluschale"]),
    ("tray", &["eierkarton", "eierschachtel"]),
    ("filmtray", &["tray", "barquette", "schale"]),
    ("baginbox", &["baginbox", "bib", "cubi", "cubitainer", "zapfbox"]),
    ("capsules", &["pod", "kapsel", "kapseln", "kaffeekapsel", "kaffeekapseln", "dosette"]),
    ("box", &["box", "boite", "schachtel", "faltschachtel", "etui"]),
    ("spout", &["gourde", "quetschbeutel", "spout"]),
    ("vacuum", &["vacuum", "vakuum", "vakuumverpackung", "vakuumbeutel", "vakuumpackung"]),
    ("parcel", &["metzgerpapier"]),
    ("roll", &["roll", "rolle", "rouleau", "rouleaux"]),
    ("pouch", &["pouch", "doypack", "standbeutel"]),
    ("net", &["net", "netz", "filet"]),
    ("sachet", &["tutchen", "beutelchen"]),
    ("zipbag", &["ziplock", "ziploc", "zipbag", "gefrierbeutel"]),
    ("bag", &["bag", "sachet", "beutel", "plastikbeutel", "tute", "sac"]),
];

/// Only where one shape is usual
const CATEGORY_SHAPES: &[(&str, &str)] = &[
    ("waters", "bottle"),
    ("wines", "wine"),
    ("sparkling-wines", "sparkling"),
    ("champagnes", "sparkling"),
    ("proseccos", "sparkling"),
    ("cavas", "sparkling"),
    ("cremants", "sparkling"),
    ("sekts", "sparkling"),
    ("spirits", "spirits"),
    ("whiskies", "spirits"),
    ("gins", "spirits"),
    ("rums", "spirits"),
    ("vodkas", "spirits"),
    ("liqueurs", "spirits"),
    ("brandies", "spirits"),
    ("eaux-de-vie", "spirits"),
    ("schnapps", "spirits"),
    ("beers", "beer"),
    ("cooking-sprays", "spray"),
    ("vinegars", "bottle"),
    ("vegetable-oils", "bottle"),
    ("olive-oils", "bottle"),
    ("soy-sauces", "dasher"),
    ("hot-sauces", "dasher"),
    ("worcestershire-sauces", "dasher"),
    ("fish-sauces", "dasher"),
    ("teriyaki-sauces", "dasher"),
    ("balsamic-glazes", "dasher"),
    ("ketchup", "squeeze"),
    ("jams", "jar"),
    ("honeys", "jar"),
    ("pestos", "jar"),
    ("pickles", "jar"),
    ("chocolate-spreads", "jar"),
    ("uht-milks", "carton"),
    ("plant-based-milk-alternatives", "carton"),
    ("fruit-juices", "carton"),
    ("breakfast-cereals", "box"),
    ("dry-pastas", "box"),
    ("spaghetti", "spaghetti"),
    ("spaghettis", "spaghetti"),
    ("linguine", "spaghetti"),
    ("bucatini", "spaghetti"),
    ("fettuccine", "spaghetti"),
    ("tagliatelle", "spaghetti"),
    ("soba-noodles", "spaghetti"),
    ("coffee-capsules", "capsules"),
    ("coffee-pods", "capsules"),
    ("espresso-capsules", "capsules"),
    ("tea-capsules", "capsules"),
    ("frozen-pizzas", "box"),
    ("fish-fingers", "box"),
    ("tea-bags", "box"),
    ("yogurts", "tub"),
    ("margarines", "tub"),
    ("ice-cream-tubs", "tub"),
    ("energy-drinks", "can"),
    ("salts", "shaker"),
    ("eggs", "tray"),
    ("strawberries", "punnet"),
    ("blueberries", "punnet"),
    ("butters", "butter"),
    ("salted-butters", "butter"),
    ("unsalted-butters", "butter"),
    ("fresh-yeasts", "butter"),
    ("chocolate-bars", "bar"),
    ("breads", "loaf"),
    ("baguettes", "baguette"),
    ("garlic-breads", "baguette"),
    ("bread-rolls", "bun"),
    ("buns", "bun"),
    ("burger-buns", "bun"),
    ("brioche-buns", "bun"),
    ("puff-pastries", "roll"),
    ("pizza-doughs", "roll"),
    ("shortcrust-pastries", "roll"),
    ("pie-doughs", "roll"),
    ("hard-cheeses", "wedge"),
    ("camemberts", "wheel"),
    ("bries", "wheel"),
    ("soft-cheeses-with-bloomy-rind", "wheel"),
    ("tommes", "wheel"),
    ("feta", "block"),
    ("halloumi", "block"),
    ("hams", "pack"),
    ("sliced-cheeses", "pack"),
    ("smoked-salmons", "vacuum"),
    ("cooked-beetroots", "vacuum"),
    ("ice-cream-cones", "cone"),
    ("ice-cream-bars", "popsicle"),
    ("water-ices", "popsicle"),
    ("popsicles", "popsicle"),
    ("ice-lollies", "popsicle"),
    ("onions", "net"),
    ("potatoes", "net"),
    ("carrots", "veg"),
    ("cucumbers", "veg"),
    ("zucchinis", "veg"),
    ("courgettes", "veg"),
    ("leeks", "veg"),
    ("parsnips", "veg"),
    ("garlic", "bulb"),
    ("garlics", "bulb"),
    ("shallots", "bulb"),
    ("fennels", "bulb"),
    ("beetroots", "bulb"),
    ("fresh-herbs", "herbpot"),
    ("potted-herbs", "herbpot"),
    ("bananas", "bunch"),
    ("apples", "fruit"),
    ("lemons", "fruit"),
    ("avocados", "fruit"),
    ("lettuces", "head"),
    ("cabbages", "head"),
    ("cauliflowers", "head"),
    ("salamis", "sausage"),
    ("chorizos", "sausage"),
    ("canned-tunas", "flattin"),
    ("canned-sardines", "flattin"),
    ("canned-mackerels", "flattin"),
    ("canned-anchovies", "flattin"),
    ("baking-powders", "sachet"),
    ("vanilla-sugars", "sachet"),
    ("dry-yeasts", "sachet"),
    ("dehydrated-soups", "sachet"),
    ("seasoning-mixes", "sachet"),
    ("dry-sauces", "sachet"),
    ("crisps", "bag"),
    ("flours", "bag"),
    ("rices", "bag"),
    ("sugars", "bag"),
];
