//! Taking what is on a phone to a household on a server that has something in it already. See
//! "Merging into a household with stock" in `docs/plans/local-mode.md`.
//!
//! Only what is there now is sent, not how it got there. `merge` compares the two households and
//! says what is missing, so it can be asked again at any time: before anything is sent, when
//! something was changed on the phone meanwhile, and at the end, when nothing may be missing any
//! more. It never compares counts, as others use the household too, but adds up the events that
//! this phone has sent before (`own`). What they brought is what has arrived.

use std::collections::{BTreeMap, BTreeSet};

use serde::Serialize;
use uuid::Uuid;

use crate::apply::Sender;
use crate::command::{
    Add, AddToInbox, Bought, Command, Content, Correct, CreateParent, CreateProduct, DeleteParent,
    DeleteProduct, DiscardInbox, EditParent, EditProduct, MergeParent, SetBarcode,
};
use crate::connect::{MOST_ITEMS, Places, live_parents, live_products, missing_info, waiting};
use crate::household::Household;
use crate::names;
use crate::rows::{InboxItem, LotRef, Parent, Product, ProductInfo, Thing, Time};

/// What parent products and products of the phone are on the server
pub type Matches = BTreeMap<Uuid, Uuid>;

/// What somebody says about products that both know. Nobody else can.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Food {
    /// The household has counted it already.
    Same,
    /// It adds up.
    Other,
}

#[derive(Clone, Copy, Debug)]
pub struct Request<'a> {
    pub phone: &'a Household,
    /// With its history
    pub server: &'a Household,
    pub places: &'a Places,
    /// What was found to be the same before. A new name on the phone does not change that.
    pub matches: &'a Matches,
    pub food: Food,
    /// The ids of all commands that this phone has ever made for a server
    pub own: &'a BTreeSet<Uuid>,
    /// Also names and settings of what came from this phone before. Without it, only what is
    /// there and how much of it.
    pub updates: bool,
    /// The ids of the commands are made from it.
    pub seed: Uuid,
    pub now: Time,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Merged {
    #[serde(skip)]
    pub commands: Vec<Command>,
    #[serde(skip)]
    pub matches: Matches,
    /// Those of the phone, and what it has brought before
    pub products: Vec<MergedProduct>,
    /// Barcodes that wait to be sorted out and are new
    pub inbox: i64,
    /// All items in the household, before and after
    pub total: i64,
    pub total_after: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Origin {
    New,
    /// The household has it without this phone.
    Known,
    /// It came from this phone before.
    Phone,
}

/// A product of the household, and what becomes of it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct MergedProduct {
    pub product_id: Uuid,
    pub name: String,
    pub brand: Option<String>,
    pub origin: Origin,
    /// How many are on the phone
    pub here: i64,
    /// How many are on the server, before and after
    pub there: i64,
    pub after: i64,
    /// How many of them are to come from this phone, and how many have
    pub wanted: i64,
    pub arrived: i64,
    /// It was changed on both sides since something of it arrived. Nobody can say how many there
    /// are, so the count on the server stays.
    pub is_unclear: bool,
}

/// What an id of the phone stands for on the server.
struct Found {
    /// Something that is there, or an id that is free
    id: Uuid,
    is_there: bool,
    /// Nobody else had it before.
    is_same: bool,
    /// What it stood for before others deleted it
    deleted: Vec<Uuid>,
}

/// What a product of the phone is there.
struct Target {
    id: Uuid,
    origin: Origin,
}

pub fn merge(request: Request) -> Merged {
    let Request { phone, server, .. } = request;
    let anywhere = server.locations.keys().next().copied();
    let mut merge = Merge {
        it: request,
        home: server.clone(),
        anywhere: anywhere.unwrap_or_default(),
        parents: BTreeMap::new(),
        products: BTreeMap::new(),
        from_here: BTreeSet::new(),
        unclear: BTreeSet::new(),
        commands: Vec::new(),
    };
    if anywhere.is_some() {
        merge.run();
    }
    let total = |home: &Household| home.lots.values().map(|lot| lot.count).sum();
    let adds = |command: &&Command| matches!(command.content, Content::AddToInbox(_));
    Merged {
        products: merge.products(phone),
        inbox: merge.commands.iter().filter(adds).count() as i64,
        total: total(server),
        total_after: total(&merge.home),
        matches: merge.matches(),
        commands: merge.commands,
    }
}

impl Household {
    /// Whether everything on the server came from this phone, and nobody else has used it.
    pub fn is_origin_of(&self, server: &Household, own: &BTreeSet<Uuid>) -> bool {
        let is_known = |thing, id| match thing {
            Thing::Parent => self.parents.contains_key(&id) || self.is_gone(thing, id),
            _ => self.products.contains_key(&id) || self.is_gone(thing, id),
        };
        live_parents(server).all(|parent| is_known(Thing::Parent, parent.id))
            && live_products(server).all(|product| is_known(Thing::Product, product.id))
            && server.inbox.keys().all(|id| self.inbox.contains_key(id))
            && server.events.keys().all(|id| own.contains(id))
    }

    fn is_live(&self, thing: Thing, id: Uuid) -> bool {
        match thing {
            Thing::Location => self.locations.contains_key(&id),
            Thing::Parent => self.parents.get(&id).is_some_and(|it| it.deleted_at.is_none()),
            Thing::Product => self.live_product(id).is_some(),
        }
    }

    fn was_there(&self, thing: Thing, id: Uuid) -> bool {
        self.parents.contains_key(&id) || self.products.contains_key(&id) || self.is_gone(thing, id)
    }

    /// Ids of what was deleted cannot be used again, so what is on the phone gets another one,
    /// always the same.
    fn find_on(&self, thing: Thing, id: Uuid) -> Found {
        let mut deleted = Vec::new();
        for number in 0_u32.. {
            let mine = match number {
                0 => id,
                _ => Uuid::new_v5(&id, &number.to_be_bytes()),
            };
            let now = self.current(thing, mine);
            if self.is_live(thing, now) {
                return Found { id: now, is_there: true, is_same: now == mine, deleted };
            }
            if !self.was_there(thing, now) {
                return Found { id: mine, is_there: false, is_same: true, deleted };
            }
            deleted.push(now);
        }
        unreachable!("only so many were deleted")
    }

    fn count_of_product(&self, id: Uuid) -> i64 {
        self.lots.values().filter(|lot| lot.product_id == id).map(|lot| lot.count).sum()
    }
}

struct Merge<'a> {
    it: Request<'a>,
    /// The server after the commands
    home: Household,
    anywhere: Uuid,
    /// By their ids on the phone, only those that are there now
    parents: BTreeMap<Uuid, Uuid>,
    products: BTreeMap<Uuid, Target>,
    /// Products on the server that came from this phone, also if it has deleted them since
    from_here: BTreeSet<Uuid>,
    unclear: BTreeSet<Uuid>,
    commands: Vec<Command>,
}

impl Merge<'_> {
    fn run(&mut self) {
        let Request { phone, server, updates, .. } = self.it;
        let merged: Vec<_> = phone
            .gone
            .values()
            .filter_map(|gone| {
                let into = gone.became.filter(|_| gone.thing == Thing::Parent && updates)?;
                let there = server.find_on(Thing::Parent, gone.id);
                (there.is_there && there.is_same).then_some((there.id, into))
            })
            .collect();
        self.from_here = phone
            .products
            .keys()
            .map(|id| server.find_on(Thing::Product, *id))
            .filter(|it| it.is_there && it.is_same && self.is_from_here(it.id))
            .map(|it| it.id)
            .collect();
        self.find_parents(&merged);
        self.find_products();
        self.find_unclear();

        self.stock();
        self.inbox();
        if !updates {
            return;
        }
        // Something else can have its barcode or its name by now.
        let is_used = |id: &Uuid| {
            self.parents.values().any(|used| used == id)
                || self.products.values().any(|used| used.id == *id)
        };
        let deleted_products: Vec<_> =
            self.from_here.iter().filter(|id| !is_used(id)).copied().collect();
        let deleted_parents: Vec<_> = phone
            .parents
            .values()
            .filter(|parent| parent.deleted_at.is_some())
            .map(|parent| server.find_on(Thing::Parent, parent.id))
            .filter(|there| there.is_there && there.is_same && !is_used(&there.id))
            .map(|there| there.id)
            .collect();
        for id in deleted_products {
            let delete = DeleteProduct { product_id: id };
            self.add(format!("delete/{id}"), Content::DeleteProduct(delete));
        }
        for id in deleted_parents {
            // Unless somebody else has put something under it
            let delete = DeleteParent { parent_id: id, product_count: Some(0) };
            self.add(format!("delete/{id}"), Content::DeleteParent(delete));
        }
    }

    /// Tries it out first. What would be refused is not worth sending: somebody else has the name,
    /// for example, and what the household has stays.
    fn add(&mut self, name: String, content: Content) -> bool {
        let id = Uuid::new_v5(&self.it.seed, name.as_bytes());
        let command = Command { id, made_at: self.it.now, seen: None, content };
        let sender = Sender { user_id: Uuid::nil(), device_id: None, now: self.it.now };
        let is_done = self.home.answer(&command, &sender).refusal.is_none();
        if is_done {
            self.commands.push(command);
        }
        is_done
    }

    fn place(&self, id: Option<Uuid>) -> Uuid {
        let there = id.and_then(|id| self.it.places.get(&id));
        let is_there = |id: &&Uuid| self.it.server.locations.contains_key(id);
        there.filter(is_there).copied().unwrap_or(self.anywhere)
    }

    fn matched(&self, thing: Thing, id: Uuid) -> Option<Uuid> {
        let server = self.it.server;
        let there = server.current(thing, *self.it.matches.get(&id)?);
        server.is_live(thing, there).then_some(there)
    }

    fn matches(&self) -> Matches {
        let products = self.products.iter().map(|(id, target)| (*id, target.id));
        self.parents.iter().map(|(id, there)| (*id, *there)).chain(products).collect()
    }

    // Parent products

    /// Each has one there afterwards. `merged` were merged into others on the phone.
    fn find_parents(&mut self, merged: &[(Uuid, Uuid)]) {
        let Request { phone, server, updates, .. } = self.it;
        let found: Vec<_> = live_parents(phone)
            .map(|parent| (parent, server.find_on(Thing::Parent, parent.id)))
            .collect();
        let mut from_here: BTreeSet<_> = merged.iter().map(|(id, _)| *id).collect();
        from_here
            .extend(found.iter().filter(|(_, it)| it.is_there && it.is_same).map(|it| it.1.id));
        let mut new = Vec::new();
        for (parent, there) in found {
            let key = names::key(&parent.name);
            let same_name = || {
                live_parents(server)
                    .filter(|other| !from_here.contains(&other.id))
                    .find(|other| names::key(&other.name) == key)
                    .map(|other| other.id)
            };
            if there.is_there {
                self.parents.insert(parent.id, there.id);
            } else if let Some(other) = self.matched(Thing::Parent, parent.id).or_else(same_name) {
                self.parents.insert(parent.id, other);
            } else {
                new.push((parent, there));
            }
        }
        // First those that make names free.
        let merge_all = |this: &mut Self| {
            for (id, into) in merged {
                let Some(&into_id) = this.parents.get(&phone.current(Thing::Parent, *into)) else {
                    continue;
                };
                let merge = MergeParent { parent_id: *id, into_id };
                if *id != into_id && this.home.is_live(Thing::Parent, *id) {
                    this.add(format!("merge/{id}"), Content::MergeParent(merge));
                }
            }
        };
        merge_all(self);
        for parent in live_parents(phone).filter(|_| updates) {
            let there = self.parents.get(&parent.id).filter(|id| from_here.contains(id)).copied();
            if let Some(id) = there {
                self.update_parent(parent, id);
            }
        }
        for (parent, there) in new {
            let has_stock = |product: &Product| {
                product.parent_id == parent.id && phone.count_of_product(product.id) > 0
            };
            // Somebody has deleted it there.
            if !there.deleted.is_empty() && !live_products(phone).any(has_stock) {
                continue;
            }
            // Its products are under another one there and stay so, so it would be empty.
            let mut products =
                live_products(phone).filter(|it| it.parent_id == parent.id).peekable();
            let is_elsewhere = |product: &Product| {
                self.known(product).is_some_and(|id| !(updates && self.from_here.contains(&id)))
            };
            if products.peek().is_some() && products.all(is_elsewhere) {
                continue;
            }
            let create = CreateParent {
                parent_id: there.id,
                name: parent.name.clone(),
                default_location_id: self.place(parent.default_location_id),
                minimum: parent.minimum,
                asks_for_expiry: parent.asks_for_expiry,
                asks_for_weight: parent.asks_for_weight,
                asks_for_amount: parent.asks_for_amount,
            };
            if self.add(format!("parent/{}", parent.id), Content::CreateParent(create)) {
                let id = self.home.current(Thing::Parent, there.id);
                self.parents.insert(parent.id, id);
            }
        }
        merge_all(self);
    }

    /// What is only there stays: somebody else has added it.
    fn update_parent(&mut self, parent: &Parent, id: Uuid) {
        let Some(there) = self.home.parents.get(&id) else { return };
        let place = parent.default_location_id.map(|id| self.place(Some(id)));
        let same = EditParent { parent_id: id, ..EditParent::default() };
        let edit = EditParent {
            default_location_id: place.filter(|id| there.default_location_id != Some(*id)),
            minimum: parent.minimum.filter(|minimum| there.minimum != Some(*minimum)),
            asks_for_expiry: (parent.asks_for_expiry && !there.asks_for_expiry).then_some(true),
            asks_for_weight: (parent.asks_for_weight && !there.asks_for_weight).then_some(true),
            asks_for_amount: (parent.asks_for_amount && !there.asks_for_amount).then_some(true),
            ..same.clone()
        };
        let name = (parent.name != there.name).then(|| parent.name.clone());
        if edit != same {
            self.add(format!("edit/{id}"), Content::EditParent(edit));
        }
        if name.is_some() {
            self.add(format!("name/{id}"), Content::EditParent(EditParent { name, ..same }));
        }
    }

    // Products

    fn is_own(&self, id: Uuid) -> bool {
        self.it.own.contains(&id)
    }

    /// Whether a product with an id of this phone is not one that another phone has brought, which
    /// can be from the same backup.
    fn is_from_here(&self, id: Uuid) -> bool {
        let events = || self.it.server.events.values().filter(|event| event.product_id == id);
        events().next().is_none() || events().any(|event| self.is_own(event.id))
    }

    fn find_products(&mut self) {
        let Request { phone, server, updates, .. } = self.it;
        let found: Vec<_> = live_products(phone)
            .map(|product| (product, server.find_on(Thing::Product, product.id)))
            .collect();
        let from_here = &self.from_here;
        let mut new = Vec::new();
        for (product, there) in found {
            let id = self.known(product).or_else(|| self.same_name(product));
            if let Some(id) = id {
                let is_from_here = from_here.contains(&id);
                let origin = if is_from_here { Origin::Phone } else { Origin::Known };
                self.products.insert(product.id, Target { id, origin });
            } else {
                new.push((product, there));
            }
        }
        for (product, there) in new {
            let has_stock = phone.count_of_product(product.id) > 0;
            let is_own = |id| {
                let mut events = server.events.values().filter(|event| event.product_id == id);
                events.any(|event| self.is_own(event.id))
            };
            // Somebody has deleted it there. If some of its stock had arrived, they knew it.
            if there.deleted.iter().any(|id| is_own(*id)) {
                self.products.insert(product.id, Target { id: there.id, origin: Origin::New });
                self.unclear.insert(there.id);
                self.unclear.extend(there.deleted);
            } else if (there.deleted.is_empty() || has_stock) && self.create(product, there.id) {
                self.products.insert(product.id, Target { id: there.id, origin: Origin::New });
            }
        }
        if !updates {
            return;
        }
        for product in live_products(phone) {
            let Some(target) = self.products.get(&product.id) else { continue };
            let id = target.id;
            match target.origin {
                Origin::New => {}
                Origin::Known => self.add_barcodes(product, id),
                Origin::Phone => self.update_product(product, id),
            }
        }
    }

    /// What a product of the phone is there, without looking at names.
    fn known(&self, product: &Product) -> Option<Uuid> {
        let server = self.it.server;
        let there = server.find_on(Thing::Product, product.id);
        let owner = || product.barcodes.iter().find_map(|it| server.owner(&it.code));
        let there = there.is_there.then_some(there.id);
        there.or_else(|| self.matched(Thing::Product, product.id)).or_else(owner)
    }

    /// Only for products without a barcode, which nothing else tells apart
    fn same_name(&self, product: &Product) -> Option<Uuid> {
        let Request { phone, server, .. } = self.it;
        if !product.barcodes.is_empty() {
            return None;
        }
        let parent_id = *self.parents.get(&product.parent_id)?;
        let name = |home: &Household, product| names::key(&home.display_name(product));
        let brand = |home: &Household, product| home.info(product).brand.as_deref().map(names::key);
        let (my_name, my_brand) = (name(phone, product), brand(phone, product));
        live_products(server)
            .filter(|other| other.parent_id == parent_id && !self.from_here.contains(&other.id))
            .filter(|other| name(server, other) == my_name)
            .filter(|other| {
                let brand = brand(server, other);
                brand.is_none() || my_brand.is_none() || brand == my_brand
            })
            .min_by_key(|other| (!other.barcodes.is_empty(), other.id))
            .map(|other| other.id)
    }

    fn create(&mut self, product: &Product, id: Uuid) -> bool {
        let Some(&parent_id) = self.parents.get(&product.parent_id) else { return false };
        let new = CreateProduct {
            product_id: id,
            parent_id,
            barcode: product.barcodes.first().cloned(),
            edits: product.edits.clone(),
        };
        let is_done = self.add(format!("product/{id}"), Content::CreateProduct(new));
        if is_done {
            self.add_barcodes(product, id);
            self.edit(product, id);
        }
        is_done
    }

    /// Those that nobody has
    fn add_barcodes(&mut self, product: &Product, id: Uuid) {
        for barcode in &product.barcodes {
            if self.home.owner(&barcode.code).is_none() {
                let set = SetBarcode { product_id: id, barcode: barcode.clone() };
                self.add(format!("barcode/{}", barcode.code), Content::SetBarcode(set));
            }
        }
    }

    /// What the server would not know
    fn edit(&mut self, product: &Product, id: Uuid) {
        let Some(there) = self.home.live_product(id) else { return };
        let same = EditProduct {
            product_id: id,
            parent_id: None,
            edits: ProductInfo::default(),
            clear: Vec::new(),
            reset: Vec::new(),
        };
        let parent_id = self.parents.get(&product.parent_id).copied();
        let edit = EditProduct {
            parent_id: parent_id.filter(|id| there.parent_id != *id),
            clear: product.cleared.difference(&there.cleared).copied().collect(),
            edits: missing_info(self.it.phone, product, &self.home, there),
            ..same.clone()
        };
        if edit != same {
            self.add(format!("edit/{id}"), Content::EditProduct(edit));
        }
    }

    fn update_product(&mut self, product: &Product, id: Uuid) {
        for barcode in &product.barcodes {
            let there = self.home.live_product(id).into_iter().flat_map(|it| &it.barcodes);
            let differs = |it: &&crate::rows::Barcode| it.code == barcode.code && *it != barcode;
            if there.into_iter().any(|it| differs(&it)) {
                let set = SetBarcode { product_id: id, barcode: barcode.clone() };
                self.add(format!("barcode/{}", barcode.code), Content::SetBarcode(set));
            }
        }
        self.add_barcodes(product, id);
        self.edit(product, id);
    }

    // Stock

    /// What is to come from the phone, in the lots of the server
    fn wanted(&self) -> BTreeMap<LotRef, i64> {
        let mut wanted = BTreeMap::new();
        for lot in self.it.phone.lots.values().filter(|lot| lot.count > 0) {
            let Some(target) = self.products.get(&lot.product_id) else { continue };
            if target.origin != Origin::Known || self.it.food == Food::Other {
                let location_id = self.place(Some(lot.location_id));
                let there = LotRef { product_id: target.id, location_id, ..lot.of() };
                *wanted.entry(there).or_insert(0) += lot.count;
            }
        }
        wanted
    }

    /// What has come from it
    fn arrived(&self) -> BTreeMap<LotRef, i64> {
        let server = self.it.server;
        let mut arrived = BTreeMap::new();
        for event in server.events.values().filter(|event| self.is_own(event.id)) {
            for change in &event.changes {
                if let Some(lot) = server.lots.get(&change.lot_id) {
                    *arrived.entry(lot.of()).or_insert(0) += change.delta;
                }
            }
        }
        arrived.retain(|_, count| *count != 0);
        arrived
    }

    fn difference(&self) -> BTreeMap<LotRef, i64> {
        let mut difference = self.wanted();
        for (lot, count) in self.arrived() {
            *difference.entry(lot).or_insert(0) -= count;
        }
        difference.retain(|_, count| *count != 0);
        difference
    }

    fn find_unclear(&mut self) {
        let Request { phone, server, .. } = self.it;
        let changed: BTreeSet<_> = self.difference().keys().map(|lot| lot.product_id).collect();
        for id in changed {
            let events = || server.events.values().filter(|event| event.product_id == id);
            let own = events().filter(|event| self.is_own(event.id));
            let Some(first) = own.map(|event| event.change).min() else { continue };
            if events().any(|event| !self.is_own(event.id) && event.change > first) {
                self.unclear.insert(id);
            }
        }
        // Somebody has sorted out there what was sorted out here as well.
        for item in phone.inbox.values().filter(|item| item.event_id.is_some()) {
            let there = server.inbox.get(&item.id).and_then(|item| item.event_id);
            let product = phone.owner(&item.code).and_then(|id| self.products.get(&id));
            if let (true, Some(target)) = (there.is_some_and(|id| !self.is_own(id)), product) {
                self.unclear.insert(target.id);
            }
        }
    }

    fn stock(&mut self) {
        for (lot, count) in self.difference() {
            if self.unclear.contains(&lot.product_id) {
                continue;
            }
            let mut left = count;
            while left != 0 {
                let delta = left.clamp(-MOST_ITEMS, MOST_ITEMS);
                let content = if delta > 0 {
                    Content::Add(Add { lot, count: delta, bought: Bought::default() })
                } else {
                    Content::Correct(Correct { lot, delta })
                };
                self.add(format!("lot/{}/{left}", lot.id()), content);
                left -= delta;
            }
        }
    }

    // Inbox

    fn inbox(&mut self) {
        let Request { phone, server, .. } = self.it;
        for item in waiting(phone) {
            if !server.inbox.contains_key(&item.id) && !self.is_counted_there(item) {
                let new = AddToInbox {
                    item_id: item.id,
                    code: item.code.clone(),
                    scans: item.scans,
                    location_id: item.location_id.map(|id| self.place(Some(id))),
                    expires_on: item.expires_on,
                };
                self.add(format!("inbox/{}", item.id), Content::AddToInbox(new));
            }
        }
        for item in phone.inbox.values().filter(|item| !item.is_waiting()) {
            if server.inbox.get(&item.id).is_some_and(InboxItem::is_waiting) {
                let discard = DiscardInbox { item_id: item.id };
                self.add(format!("discard/{}", item.id), Content::DiscardInbox(discard));
            }
        }
    }

    /// The same food, which the household knows or has scanned as well
    fn is_counted_there(&self, item: &InboxItem) -> bool {
        let Request { phone, server, food, .. } = self.it;
        food == Food::Same
            && (server.owner(&item.code).is_some_and(|id| !self.from_here.contains(&id))
                || waiting(server)
                    .any(|other| other.code == item.code && !phone.inbox.contains_key(&other.id)))
    }

    // What comes of it

    fn products(&self, phone: &Household) -> Vec<MergedProduct> {
        let server = self.it.server;
        let sums = |lots: BTreeMap<LotRef, i64>| {
            let mut sums = BTreeMap::new();
            for (lot, count) in lots {
                *sums.entry(lot.product_id).or_insert(0) += count;
            }
            sums
        };
        let (wanted, arrived) = (sums(self.wanted()), sums(self.arrived()));
        let mut mine: BTreeMap<Uuid, Vec<Uuid>> = BTreeMap::new();
        for (id, target) in &self.products {
            mine.entry(target.id).or_default().push(*id);
        }
        // Of these, there is nothing on the phone any more.
        for id in arrived.keys().filter(|id| server.live_product(**id).is_some()) {
            mine.entry(*id).or_default();
        }
        let mut products: Vec<_> = mine
            .into_iter()
            .map(|(id, mine)| {
                let origin = mine.first().and_then(|id| self.products.get(id));
                let there = self.home.live_product(id).map(|product| (&self.home, product));
                let first = mine.first().and_then(|id| phone.live_product(*id));
                let shown = there.or(first.map(|product| (phone, product)));
                MergedProduct {
                    product_id: id,
                    name: shown.map(|(home, it)| home.display_name(it)).unwrap_or_default(),
                    brand: shown.and_then(|(home, it)| home.info(it).brand),
                    origin: origin.map_or(Origin::Phone, |target| target.origin),
                    here: mine.iter().map(|id| phone.count_of_product(*id)).sum(),
                    there: server.count_of_product(id),
                    after: self.home.count_of_product(id),
                    wanted: wanted.get(&id).copied().unwrap_or(0),
                    arrived: arrived.get(&id).copied().unwrap_or(0),
                    is_unclear: self.unclear.contains(&id),
                }
            })
            .collect();
        products.sort_by_key(|it| (names::fold(&it.name), it.product_id));
        products
    }
}
