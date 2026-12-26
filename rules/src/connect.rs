//! Taking a household from a phone that was used without a server to one on a server that has
//! nothing in it yet. See "Connecting a server" in `docs/plans/local-mode.md`. `merge.rs` is about
//! one that has.
//!
//! The commands of the phone are sent as they are, with other locations: each one of the phone
//! becomes one that is there, as the household usually has the same ones already. What is missing
//! there is added before anything of this. Several can become the same. Their lots are then one
//! lot, whose count is the sum of theirs, and moving items between them does nothing.
//!
//! What differs otherwise is what Open Food Facts says: the server may not know a product that the
//! phone has looked up, or not as much about it. `prepare` tries out what will come of the commands
//! and adds what would get lost.

use std::collections::{BTreeMap, BTreeSet};

use serde::Serialize;
use uuid::Uuid;

use crate::apply::{Sender, checked_edits};
use crate::command::{
    Add, AddToInbox, Bought, Command, Content, CreateParent, CreateProduct, EditProduct,
    SetBarcode, SetLeft, Take,
};
use crate::household::Household;
use crate::names;
use crate::rows::{
    InboxItem, Location, Lot, LotRef, Parent, Product, ProductField, ProductInfo, Thing, Time,
};

/// What each location of the phone becomes on the server.
pub type Places = BTreeMap<Uuid, Uuid>;

/// A location of the phone that is in use.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Place {
    pub id: Uuid,
    pub name: String,
    /// How many items are there
    pub count: i64,
    /// The location of the server with the same name
    pub same: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Prepared {
    /// To send after those that were prepared before. They must not change any more once the first
    /// was sent.
    pub commands: Vec<Command>,
    /// Without it, `commands` only make what is there now.
    pub has_history: bool,
}

/// A product of which the server does not have as many as the phone.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Difference {
    pub product_id: Uuid,
    pub name: String,
    pub here: i64,
    pub there: i64,
}

/// The most that one command can put in
pub(crate) const MOST_ITEMS: i64 = 10_000;

/// The picture always comes from the source, and cannot be edited.
pub(crate) const EDITABLE: [ProductField; 6] = [
    ProductField::Name,
    ProductField::Brand,
    ProductField::Size,
    ProductField::Categories,
    ProductField::Shape,
    ProductField::Look,
];

impl Household {
    /// Nothing that somebody has entered. The locations are there from the start.
    pub fn is_empty(&self) -> bool {
        self.parents.values().all(|parent| parent.deleted_at.is_some())
            && self.products.values().all(|product| product.deleted_at.is_some())
            && !self.inbox.values().any(InboxItem::is_waiting)
    }

    /// Whether some of these were done here before.
    pub fn has_any_of(&self, commands: &[Command]) -> bool {
        commands.iter().any(|command| match &command.content {
            Content::CreateParent(new) => {
                self.parents.contains_key(&new.parent_id)
                    || self.is_gone(Thing::Parent, new.parent_id)
            }
            Content::CreateProduct(new) => {
                self.products.contains_key(&new.product_id)
                    || self.is_gone(Thing::Product, new.product_id)
            }
            Content::AddToInbox(new) => self.inbox.contains_key(&new.item_id),
            _ => false,
        })
    }

    /// Whether the server has what this phone has, once it has answered everything. Nothing is
    /// said about products that others have changed the stock of meanwhile (`touched`): their
    /// counts can be different, and nobody can tell which part of that was a mistake.
    pub fn differences(&self, server: &Household, touched: &BTreeSet<Uuid>) -> Vec<Difference> {
        // Another product with the same barcode can have been there first.
        let now = |id: Uuid| server.current(Thing::Product, id);
        let counts = |home: &Household| {
            let mut counts = BTreeMap::new();
            for lot in home.lots.values().filter(|lot| lot.count > 0) {
                *counts.entry(now(lot.product_id)).or_insert(0) += lot.count;
            }
            counts
        };
        let (here, there) = (counts(self), counts(server));
        let touched: BTreeSet<_> = touched.iter().map(|id| now(*id)).collect();
        let ids: BTreeSet<_> = here.keys().chain(there.keys()).copied().collect();
        let mut differences: Vec<_> = ids
            .difference(&touched)
            .filter(|id| here.get(id) != there.get(id))
            .map(|id| {
                let mine = self.products.values().find(|product| now(product.id) == *id);
                let name = mine.map(|product| self.display_name(product));
                let theirs = || server.products.get(id).map(|product| server.display_name(product));
                Difference {
                    product_id: *id,
                    name: name.or_else(theirs).unwrap_or_default(),
                    here: here.get(id).copied().unwrap_or(0),
                    there: there.get(id).copied().unwrap_or(0),
                }
            })
            .collect();
        differences.sort_by_key(|it| (names::fold(&it.name), it.product_id));
        differences
    }

    /// The locations of this phone that these commands need on the server. With all commands of
    /// the phone, these are also `Places`' keys.
    pub fn places_to_match(&self, queue: &[Command], server: &Household) -> Vec<Place> {
        self.places(&locations_of(queue.iter().map(|command| &command.content)), server)
    }

    /// The same for what is on this phone now, without its history.
    pub fn places_in_use(&self, server: &Household) -> Vec<Place> {
        let present = present(self, &|id| id);
        self.places(&locations_of(present.iter().map(|(_, content)| content)), server)
    }

    fn places(&self, used: &BTreeSet<Uuid>, server: &Household) -> Vec<Place> {
        let mut places: Vec<_> = self
            .locations
            .values()
            .filter(|location| used.contains(&location.id))
            .map(|location| {
                let key = names::key(&location.name);
                let same = server.locations.values().find(|other| names::key(&other.name) == key);
                let here = self.lots.values().filter(|lot| lot.location_id == location.id);
                Place {
                    id: location.id,
                    name: location.name.clone(),
                    count: here.map(|lot| lot.count).sum(),
                    same: same.map(|other| other.id),
                }
            })
            .collect();
        places.sort_by_key(|place| (names::fold(&place.name), place.id));
        places
    }

    /// Whether this server would refuse some of these because a location was deleted meanwhile.
    pub fn lacks_locations_of(&self, commands: &[Command]) -> bool {
        locations_of(commands.iter().map(|command| &command.content))
            .iter()
            .any(|id| !self.locations.contains_key(id))
    }
}

/// Barcodes that the server should look up before it gets the commands: a product goes by what is
/// known about it when it is merged or deleted.
pub fn codes(phone: &Household, queue: &[Command]) -> BTreeSet<String> {
    codes_in(phone, queue.iter().map(|command| &command.content))
}

/// The same for what is on the phone now, without its history.
pub fn codes_in_use(phone: &Household) -> BTreeSet<String> {
    let present = present(phone, &|id| id);
    codes_in(phone, present.iter().map(|(_, content)| content))
}

fn codes_in<'a>(
    phone: &Household,
    contents: impl Iterator<Item = &'a Content>,
) -> BTreeSet<String> {
    let of_products = contents.filter_map(|content| match content {
        Content::CreateProduct(new) => new.barcode.as_ref().map(|barcode| &barcode.code),
        Content::SetBarcode(set) => Some(&set.barcode.code),
        _ => None,
    });
    let waiting = phone.inbox.values().filter(|item| item.is_waiting()).map(|item| &item.code);
    of_products.chain(waiting).filter_map(|code| crate::barcodes::checked(code).ok()).collect()
}

/// The commands to send. `phone` is what the phone shows, and `queue` are all its commands since
/// `done`, which were prepared before. Of `server` only the locations and the records are used.
///
/// If the server lacks locations by now, all commands can be prepared again for others. Those that
/// were done before keep their ids, and must not be sent again.
///
/// The server never forgets a refusal. `renaming` gives all commands other ids, always the same
/// ones for the same `renaming`, for starting again with a server that has refused everything.
pub fn prepare(
    phone: &Household,
    queue: &[Command],
    done: &[Command],
    server: &Household,
    places: &Places,
    now: Time,
    renaming: Option<Uuid>,
) -> Prepared {
    let is_there = |id: &&Uuid| server.locations.contains_key(id);
    let Some(&anywhere) = places.values().find(is_there).or(server.locations.keys().next()) else {
        return Prepared { commands: Vec::new(), has_history: true };
    };
    let trying = |done: &[Command]| {
        let home = base(server, done);
        let mut trial = Trial { phone, home, now, renaming, commands: Vec::new() };
        for command in done {
            trial.run(command);
        }
        trial
    };
    // One that was deleted on the phone can still be in old commands, but nothing was ever there.
    let place = |id: Uuid| places.get(&id).filter(is_there).copied().unwrap_or(anywhere);

    let mut trial = trying(done);
    for command in queue {
        if let Some(mut content) = with_locations(&command.content, &mut |id| place(id)) {
            trial.keep_names(command);
            trial.keep_size(command);
            trial.keep_items_per_scan(&mut content);
            trial.add(Command { content, ..command.clone() });
        }
    }
    let seed = queue.last().or(done.last()).map_or(Uuid::nil(), |command| command.id);
    trial.keep_infos(seed);
    // Once something is there, the rest of it has to follow.
    let has_started = !done.is_empty() || server.has_any_of(queue);
    if has_started || trial.is_like_the_phone(&place) {
        return Prepared { commands: trial.commands, has_history: true };
    }
    // This should never happen. If it does, what is there now matters more than how it got there.
    let mut trial = trying(&[]);
    for (name, content) in present(phone, &place) {
        let id = Uuid::new_v5(&seed, name.as_bytes());
        trial.add(Command { id, made_at: now, seen: None, content });
    }
    trial.keep_infos(seed);
    Prepared { commands: trial.commands, has_history: false }
}

/// The household on the server before the first command. Some of its locations can be gone by now.
fn base(server: &Household, done: &[Command]) -> Household {
    let of_then = locations_of(done.iter().map(|command| &command.content))
        .into_iter()
        .map(|id| Location { id, name: String::new() });
    let of_then = of_then.map(|location| (location.id, location));
    Household {
        locations: of_then.chain(server.locations.clone()).collect(),
        records: server.records.clone(),
        ..Household::default()
    }
}

/// Finds out what comes of commands on the server.
struct Trial<'a> {
    phone: &'a Household,
    home: Household,
    now: Time,
    renaming: Option<Uuid>,
    commands: Vec<Command>,
}

impl Trial<'_> {
    fn run(&mut self, command: &Command) {
        // All are from the same phone, whoever that is.
        let device_id = Some(Uuid::nil());
        self.home.answer(command, &Sender { user_id: Uuid::nil(), device_id, now: self.now });
    }

    fn add(&mut self, mut command: Command) {
        if let Some(renaming) = &self.renaming {
            let renamed = |id: Uuid| Uuid::new_v5(renaming, id.as_bytes());
            command.id = renamed(command.id);
            if let Content::Undo(undo) = &mut command.content {
                undo.event_id = renamed(undo.event_id);
            }
        }
        self.run(&command);
        self.commands.push(command);
    }

    fn edit(&mut self, seed: Uuid, made_at: Time, product_id: Uuid, edits: ProductInfo) {
        if edits == ProductInfo::default() {
            return;
        }
        let id = Uuid::new_v5(&seed, format!("edits/{product_id}").as_bytes());
        let edit = EditProduct {
            product_id,
            parent_id: None,
            edits,
            clear: Vec::new(),
            reset: Vec::new(),
        };
        self.add(Command { id, made_at, seen: None, content: Content::EditProduct(edit) });
    }

    /// What is deleted keeps the name that it has at that moment, for the history.
    fn keep_names(&mut self, command: &Command) {
        let is_deleted = |product: &&Product| match &command.content {
            Content::DeleteProduct(delete) => product.id == delete.product_id,
            Content::DeleteParent(delete) => product.parent_id == delete.parent_id,
            _ => false,
        };
        let live = self.home.products.values().filter(|product| product.deleted_at.is_none());
        let edits: Vec<_> = live
            .filter(is_deleted)
            .filter_map(|product| {
                let kept = &self.phone.products.get(&product.id)?.edits;
                let mut edits = ProductInfo::default();
                if kept.name.as_ref() != Some(&self.home.display_name(product)) {
                    edits.name.clone_from(&kept.name);
                }
                if kept.brand != self.home.info(product).brand {
                    edits.brand.clone_from(&kept.brand);
                }
                Some((product.id, checked(edits)))
            })
            .collect();
        for (product_id, edits) in edits {
            self.edit(command.id, command.made_at, product_id, edits);
        }
    }

    /// Nobody can take a part out of something without knowing how much is in it, so the server
    /// has to know that before, and not only at the end. It can also know another size.
    fn keep_size(&mut self, command: &Command) {
        let (Content::Use(Take { lot, amount: part @ Some(_), .. })
        | Content::Discard(Take { lot, amount: part @ Some(_), .. })
        | Content::SetLeft(SetLeft { lot, left: part, .. })) = &command.content
        else {
            return;
        };
        // What was weighed holds that, whatever the size.
        if lot.weight.is_some() {
            return;
        }
        let id = self.home.current(Thing::Product, lot.product_id);
        let Some(product) = self.home.live_product(id) else { return };
        // As the phone knew it then: by now, it may be deleted there or have another size.
        let mine = Household { records: self.phone.records.clone(), ..Household::default() };
        let mine = mine.info(product).size;
        let unit = part.map(|part| part.unit);
        let is_meant = mine.is_some_and(|size| unit.is_none_or(|unit| size.unit == unit));
        if is_meant && self.home.info(product).size != mine {
            let edits = checked(ProductInfo { size: mine, ..ProductInfo::default() });
            self.edit(command.id, command.made_at, id, edits);
        }
    }

    /// Older versions of the app did not write down what a barcode stood for. Somebody else can
    /// change that on the server before this arrives there.
    fn keep_items_per_scan(&self, content: &mut Content) {
        let Content::ResolveInbox(resolve) = content else { return };
        if resolve.items_per_scan.is_some() {
            return;
        }
        let id = self.home.current(Thing::Product, resolve.lot.product_id);
        let (Some(item), Some(product)) =
            (self.home.inbox.get(&resolve.item_id), self.home.live_product(id))
        else {
            return;
        };
        let barcode = product.barcodes.iter().find(|barcode| barcode.code == item.code);
        resolve.items_per_scan = barcode.map(|barcode| barcode.items_per_scan);
    }

    /// What the phone knows about its products and the server would not. It becomes a local edit,
    /// as a phone cannot say what Open Food Facts knows.
    fn keep_infos(&mut self, seed: Uuid) {
        let edits: Vec<_> = live_products(&self.home)
            .filter_map(|product| {
                let mine = self.phone.live_product(product.id)?;
                Some((product.id, missing_info(self.phone, mine, &self.home, product)))
            })
            .collect();
        for (product_id, edits) in edits {
            self.edit(seed, self.now, product_id, edits);
        }
    }

    fn is_like_the_phone(&self, place: &impl Fn(Uuid) -> Uuid) -> bool {
        let same = |id: Uuid| id;
        Present::of(&self.home, &same) == Present::of(self.phone, place)
    }
}

/// Everything about what is there now that commands decide, without edits.
#[derive(PartialEq)]
struct Present {
    parents: Vec<Parent>,
    products: Vec<Product>,
    lots: BTreeMap<LotRef, i64>,
    inbox: Vec<InboxItem>,
}

impl Present {
    fn of(home: &Household, place: &impl Fn(Uuid) -> Uuid) -> Self {
        let mut lots = BTreeMap::new();
        for lot in home.lots.values().filter(|lot| lot.count > 0) {
            *lots.entry(moved(lot, place)).or_insert(0) += lot.count;
        }
        let parent = |parent: &Parent| Parent {
            default_location_id: parent.default_location_id.map(place),
            ..parent.clone()
        };
        let product = |product: &Product| Product {
            created_at: Time::UNIX_EPOCH,
            edits: ProductInfo::default(),
            ..product.clone()
        };
        let item = |item: &InboxItem| InboxItem {
            location_id: item.location_id.map(place),
            user_id: Uuid::nil(),
            created_at: Time::UNIX_EPOCH,
            ..item.clone()
        };
        Self {
            parents: live_parents(home).map(parent).collect(),
            products: live_products(home).map(product).collect(),
            lots,
            inbox: waiting(home).map(item).collect(),
        }
    }
}

/// Commands that make what is there now, each with a name of its own.
fn present(phone: &Household, place: &impl Fn(Uuid) -> Uuid) -> Vec<(String, Content)> {
    let mut contents = Vec::new();
    for parent in live_parents(phone) {
        let new = CreateParent {
            parent_id: parent.id,
            name: parent.name.clone(),
            default_location_id: place(parent.default_location_id.unwrap_or_default()),
            minimum: parent.minimum,
            asks_for_expiry: parent.asks_for_expiry,
            asks_for_weight: parent.asks_for_weight,
            asks_for_amount: parent.asks_for_amount,
        };
        contents.push((format!("parent/{}", parent.id), Content::CreateParent(new)));
    }
    for product in live_products(phone) {
        let product_id = product.id;
        let mut barcodes = product.barcodes.iter().cloned();
        let new = CreateProduct {
            product_id,
            parent_id: product.parent_id,
            barcode: barcodes.next(),
            edits: product.edits.clone(),
        };
        contents.push((format!("product/{product_id}"), Content::CreateProduct(new)));
        for barcode in barcodes {
            let name = format!("barcode/{}", barcode.code);
            contents.push((name, Content::SetBarcode(SetBarcode { product_id, barcode })));
        }
        if !product.cleared.is_empty() {
            let clear = EditProduct {
                product_id,
                parent_id: None,
                edits: ProductInfo::default(),
                clear: product.cleared.iter().copied().collect(),
                reset: Vec::new(),
            };
            contents.push((format!("cleared/{product_id}"), Content::EditProduct(clear)));
        }
    }
    for lot in phone.lots.values() {
        let mut left = lot.count;
        while left > 0 {
            let count = left.min(MOST_ITEMS);
            let add = Add { lot: moved(lot, place), count, bought: Bought::default() };
            contents.push((format!("lot/{}/{left}", lot.id), Content::Add(add)));
            left -= count;
        }
    }
    for item in waiting(phone) {
        let new = AddToInbox {
            item_id: item.id,
            code: item.code.clone(),
            scans: item.scans,
            location_id: item.location_id.map(place),
            expires_on: item.expires_on,
        };
        contents.push((format!("inbox/{}", item.id), Content::AddToInbox(new)));
    }
    contents
}

pub(crate) fn live_parents(home: &Household) -> impl Iterator<Item = &Parent> {
    home.parents.values().filter(|parent| parent.deleted_at.is_none())
}

pub(crate) fn live_products(home: &Household) -> impl Iterator<Item = &Product> {
    home.products.values().filter(|product| product.deleted_at.is_none())
}

pub(crate) fn waiting(home: &Household) -> impl Iterator<Item = &InboxItem> {
    home.inbox.values().filter(|item| item.is_waiting())
}

fn moved(lot: &Lot, place: &impl Fn(Uuid) -> Uuid) -> LotRef {
    LotRef { location_id: place(lot.location_id), ..lot.of() }
}

fn is_same(field: ProductField, one: &ProductInfo, two: &ProductInfo) -> bool {
    let only = |info: &ProductInfo| {
        let mut only = ProductInfo::default();
        only.copy(field, info);
        only
    };
    only(one) == only(two)
}

/// What the phone knows about its product (`mine`) and the server does not, or says otherwise.
pub(crate) fn missing_info(
    phone: &Household,
    mine: &Product,
    server: &Household,
    product: &Product,
) -> ProductInfo {
    let (wanted, there) = (phone.info(mine), server.info(product));
    let mut edits = ProductInfo::default();
    for field in EDITABLE.into_iter().filter(|field| wanted.has(*field)) {
        // Merging gives a product a name if none is known.
        let is_edited = product.edits.has(field) || mine.edits.has(field);
        if !there.has(field) || is_edited && !is_same(field, &wanted, &there) {
            edits.copy(field, &wanted);
        }
    }
    checked(edits)
}

/// Only the fields that an edit can have. A source can say more than somebody may type.
pub(crate) fn checked(edits: ProductInfo) -> ProductInfo {
    let mut right = ProductInfo::default();
    for field in EDITABLE.into_iter().filter(|field| edits.has(*field)) {
        let mut only = ProductInfo::default();
        only.copy(field, &edits);
        for text in [&mut only.name, &mut only.brand].into_iter().flatten() {
            *text = text.chars().take(names::LONGEST).collect();
        }
        if let Ok(only) = checked_edits(&only) {
            right.copy(field, &only);
        }
    }
    right
}

fn locations_of<'a>(contents: impl Iterator<Item = &'a Content>) -> BTreeSet<Uuid> {
    let mut ids = BTreeSet::new();
    for content in contents {
        with_locations(content, &mut |id| {
            ids.insert(id);
            id
        });
    }
    ids
}

/// The same with other locations, or nothing if it is about the locations themselves.
fn with_locations(content: &Content, place: &mut impl FnMut(Uuid) -> Uuid) -> Option<Content> {
    let mut content = content.clone();
    let mut change = |id: &mut Uuid| *id = place(*id);
    match &mut content {
        Content::CreateLocation(_) | Content::RenameLocation(_) | Content::DeleteLocation(_) => {
            return None;
        }
        Content::Add(add) => change(&mut add.lot.location_id),
        Content::Use(take) | Content::Discard(take) => change(&mut take.lot.location_id),
        Content::Move(to) => {
            change(&mut to.lot.location_id);
            change(&mut to.location_id);
        }
        Content::SetExpiry(set) => change(&mut set.lot.location_id),
        Content::SetWeight(set) => change(&mut set.lot.location_id),
        Content::SetLeft(set) => change(&mut set.lot.location_id),
        Content::Correct(correct) => change(&mut correct.lot.location_id),
        Content::ResolveInbox(resolve) => change(&mut resolve.lot.location_id),
        Content::AddToInbox(new) => new.location_id.iter_mut().for_each(change),
        Content::CreateParent(new) => change(&mut new.default_location_id),
        Content::EditParent(edit) => edit.default_location_id.iter_mut().for_each(change),
        Content::Undo(_)
        | Content::DiscardInbox(_)
        | Content::DeleteParent(_)
        | Content::MergeParent(_)
        | Content::CreateProduct(_)
        | Content::EditProduct(_)
        | Content::DeleteProduct(_)
        | Content::SetBarcode(_)
        | Content::RemoveBarcode(_) => {}
    }
    Some(content)
}
