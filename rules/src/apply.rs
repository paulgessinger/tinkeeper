//! Doing commands.

use std::collections::BTreeSet;

use uuid::Uuid;

use crate::command::{
    Bought, Command, Content, CreateParent, CreateProduct, DeleteParent, EditParent, EditProduct,
    MergeParent, NamedLocation, RemoveBarcode, ResolveInbox, SetBarcode,
};
use crate::household::{Answered, Changing, Household};
use crate::refusal::{Code, Refusal};
use crate::rows::{
    Barcode, Date, EventType, Gone, InboxItem, Location, Minimum, Parent, Part, Product,
    ProductField, ProductInfo, Row, Thing, Time, Unit,
};
use crate::{barcodes, looks, names};

/// Whether somebody is waiting for the answer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// They see what is there and can choose something else, so whatever does not fit is refused.
    Now,
    /// It was made earlier, by somebody who did not know what others did meanwhile. What has only
    /// one sensible result is done, and only the rest is refused.
    Late,
}

/// Who sent commands, and when they arrived.
#[derive(Clone, Copy, Debug)]
pub struct Sender {
    pub user_id: Uuid,
    /// None for the web
    pub device_id: Option<Uuid>,
    pub now: Time,
}

/// What came out of commands that were all done.
#[derive(Clone, Debug, PartialEq)]
pub struct Applied {
    /// For each command, whether it was done before
    pub repeated: Vec<bool>,
    /// Rows to store
    pub rows: Vec<Row>,
}

/// What came out of one command that may be old.
#[derive(Clone, Debug, PartialEq)]
pub struct Answer {
    pub refusal: Option<Refusal>,
    /// It was answered before, and nothing was done this time.
    pub is_repeated: bool,
    /// Rows to store. Empty if there was nothing left to do.
    pub rows: Vec<Row>,
}

pub(crate) type Done = Result<(), Refusal>;

impl Household {
    /// Changes of somebody who is waiting for the answer: all of them or none, such as everything
    /// in one form. The error has the index of the command that was refused.
    ///
    /// A refusal is not remembered, so the same ids can be used again for the corrected form.
    pub fn apply(
        &mut self,
        commands: &[Command],
        sender: &Sender,
    ) -> Result<Applied, (usize, Refusal)> {
        let is_new = |command: &&Command| !self.answered.contains_key(&command.id);
        let new: Vec<_> = commands.iter().filter(is_new).map(|command| command.id).collect();
        let change = self.change + 1;
        let mut repeated = Vec::new();
        let mut changing = Changing::new(self);
        for (index, command) in commands.iter().enumerate() {
            let mut run = Run { it: &mut changing, sender, change, mode: Mode::Now, command };
            match run.run() {
                Ok(is_repeated) => {
                    repeated.push(is_repeated);
                    changing.household.remember(command, None);
                }
                Err(refusal) => {
                    changing.take_back();
                    for id in new {
                        self.answered.remove(&id);
                    }
                    return Err((index, refusal));
                }
            }
        }
        let has_changed = changing.has_changed();
        let rows = changing.finish();
        if has_changed {
            self.change = change;
        }
        Ok(Applied { repeated, rows })
    }

    /// A command that may be old. Its answer has to be stored, also a refusal: if it does not
    /// arrive, the phone sends the command again after others that came later.
    pub fn answer(&mut self, command: &Command, sender: &Sender) -> Answer {
        let change = self.change + 1;
        let mut changing = Changing::new(self);
        let mut run = Run { it: &mut changing, sender, change, mode: Mode::Late, command };
        match run.run() {
            Ok(is_repeated) => {
                let has_changed = changing.has_changed();
                let rows = changing.finish();
                if has_changed {
                    self.change = change;
                }
                self.remember(command, None);
                Answer { refusal: None, is_repeated, rows }
            }
            Err(refusal) => {
                changing.take_back();
                let is_repeated = self.answered.contains_key(&command.id);
                if !is_repeated {
                    self.remember(command, Some(refusal.clone()));
                }
                Answer { refusal: Some(refusal), is_repeated, rows: Vec::new() }
            }
        }
    }

    /// What a phone shows: the rows of the server, and on them everything that the server has not
    /// answered yet. Also says what will probably come out of it.
    pub fn replay(&self, queue: &[Command], user_id: Uuid, device_id: Uuid) -> (Self, Vec<Answer>) {
        let mut shown = self.clone();
        let answers = queue
            .iter()
            .map(|command| {
                let device_id = Some(device_id);
                let sender = Sender { user_id, device_id, now: command.made_at };
                shown.answer(command, &sender)
            })
            .collect();
        (shown, answers)
    }

    fn remember(&mut self, command: &Command, refusal: Option<Refusal>) {
        self.answered
            .entry(command.id)
            .or_insert_with(|| Answered { content: command.content.clone(), refusal });
    }
}

/// One command on its way.
pub(crate) struct Run<'a, 'b> {
    pub it: &'a mut Changing<'b>,
    pub sender: &'a Sender,
    pub change: i64,
    pub mode: Mode,
    pub command: &'a Command,
}

impl Run<'_, '_> {
    /// Whether it was done before.
    fn run(&mut self) -> Result<bool, Refusal> {
        if let Some(before) = self.home().answered.get(&self.command.id) {
            if before.content != self.command.content {
                let message = "This id was used for something else";
                return Err(Refusal::new(Code::IdReused, message));
            }
            return before.refusal.clone().map_or(Ok(true), Err);
        }
        if self.home().events.contains_key(&self.command.id) {
            return Ok(true);
        }
        self.dispatch()?;
        Ok(false)
    }

    fn dispatch(&mut self) -> Done {
        let command = self.command;
        match &command.content {
            Content::Add(add) => {
                let lot = checked_lot(&add.lot)?;
                self.add(lot, checked_count(add.count)?, &add.bought)
            }
            Content::Use(take) => self.take(EventType::Use, take),
            Content::Discard(take) => self.take(EventType::Discard, take),
            Content::Correct(correct) => self.correct(correct.lot, correct.delta),
            Content::Move(change) => {
                let count = checked_count(change.count)?;
                self.move_to(change.lot, count, change.location_id)
            }
            Content::SetExpiry(change) => {
                let count = checked_count(change.count)?;
                self.set_expiry(change.lot, count, checked_date(change.expires_on)?)
            }
            Content::SetWeight(change) => {
                let count = checked_count(change.count)?;
                self.set_weight(change.lot, count, checked_weight(change.weight)?)
            }
            Content::SetLeft(change) => {
                let count = checked_count(change.count)?;
                self.set_left(change.lot, count, checked_part(change.left)?)
            }
            Content::Undo(undo) => self.undo(undo.event_id),
            Content::AddToInbox(new) => {
                let item = InboxItem {
                    id: new.item_id,
                    code: barcodes::checked(&new.code)?,
                    scans: checked_count(new.scans)?,
                    location_id: new.location_id.map(|id| self.now(Thing::Location, id)),
                    expires_on: checked_date(new.expires_on)?,
                    user_id: self.sender.user_id,
                    created_at: self.made_at(),
                    event_id: None,
                    discarded_at: None,
                };
                self.add_to_inbox(item)
            }
            Content::ResolveInbox(resolve) => self.resolve_inbox(resolve),
            Content::DiscardInbox(discard) => self.discard_inbox(discard.item_id),
            Content::CreateLocation(new) => self.create_location(new),
            Content::RenameLocation(change) => self.rename_location(change),
            Content::DeleteLocation(delete) => self.delete_location(delete.location_id),
            Content::CreateParent(new) => self.create_parent(new),
            Content::EditParent(edit) => self.edit_parent(edit),
            Content::DeleteParent(delete) => self.delete_parent(delete),
            Content::MergeParent(merge) => self.merge_parent(merge),
            Content::CreateProduct(new) => self.create_product(new),
            Content::EditProduct(edit) => self.edit_product(edit),
            Content::DeleteProduct(delete) => self.delete_product(delete.product_id),
            Content::SetBarcode(set) => self.set_barcode(set),
            Content::RemoveBarcode(remove) => self.remove_barcode(remove),
        }
    }

    pub fn home(&self) -> &Household {
        self.it.household
    }

    pub fn is_late(&self) -> bool {
        self.mode == Mode::Late
    }

    pub fn made_at(&self) -> Time {
        self.command.made_before(self.sender.now)
    }

    /// What this id stands for by now.
    pub fn now(&self, thing: Thing, id: Uuid) -> Uuid {
        self.home().current(thing, id)
    }

    /// Whether there is nothing to do to this thing any more. An old change must not do anything
    /// to what it became, which belongs to others as well.
    fn is_too_late_for(&self, thing: Thing, id: Uuid) -> bool {
        self.is_late() && (self.home().is_gone(thing, id) || self.was_deleted(thing, id))
    }

    fn was_deleted(&self, thing: Thing, id: Uuid) -> bool {
        match thing {
            Thing::Location => false,
            Thing::Parent => self.home().parents.get(&id).is_some_and(|p| p.deleted_at.is_some()),
            Thing::Product => self.home().products.get(&id).is_some_and(|p| p.deleted_at.is_some()),
        }
    }

    // Finding things. The id has to be the current one.

    pub fn location(&self, id: Uuid) -> Result<&Location, Refusal> {
        self.home().locations.get(&id).ok_or_else(|| Refusal::not_found("location"))
    }

    fn parent(&self, id: Uuid) -> Result<&Parent, Refusal> {
        let found = self.home().parents.get(&id).filter(|parent| parent.deleted_at.is_none());
        found.ok_or_else(|| Refusal::not_found("parent product"))
    }

    pub fn product(&self, id: Uuid) -> Result<&Product, Refusal> {
        self.home().live_product(id).ok_or_else(|| Refusal::not_found("product"))
    }

    // Locations

    fn location_named(&self, name: &str) -> Option<Uuid> {
        let key = names::key(name);
        let same = |location: &&Location| names::key(&location.name) == key;
        self.home().locations.values().find(same).map(|location| location.id)
    }

    fn create_location(&mut self, new: &NamedLocation) -> Done {
        let (id, name) = (new.location_id, checked_name(&new.name)?);
        if self.home().locations.contains_key(&id) || self.home().is_gone(Thing::Location, id) {
            return Ok(());
        }
        match self.location_named(&name) {
            Some(same) => self.become_or(Thing::Location, id, same, || name_taken(&name)),
            None => {
                self.it.put(Row::Location(Location { id, name }));
                Ok(())
            }
        }
    }

    /// Two people created the same thing without knowing of each other.
    fn become_or(
        &mut self,
        thing: Thing,
        id: Uuid,
        same: Uuid,
        refuse: impl FnOnce() -> Refusal,
    ) -> Done {
        if !self.is_late() {
            return Err(refuse());
        }
        self.it.put(Row::Gone(Gone { thing, id, became: Some(same) }));
        Ok(())
    }

    fn rename_location(&mut self, change: &NamedLocation) -> Done {
        let (id, name) = (change.location_id, checked_name(&change.name)?);
        if self.is_too_late_for(Thing::Location, id) {
            return Ok(());
        }
        self.location(id)?;
        if self.location_named(&name).is_some_and(|same| same != id) {
            return Err(name_taken(&name));
        }
        self.it.put(Row::Location(Location { id, name }));
        Ok(())
    }

    /// Only if it was never used, because lots and the history refer to it, and not the last one.
    fn delete_location(&mut self, id: Uuid) -> Done {
        if self.home().is_gone(Thing::Location, id) {
            return Ok(());
        }
        let home = self.home();
        let name = &self.location(id)?.name;
        let reason = if home.lots.values().any(|lot| lot.location_id == id && lot.count > 0) {
            Some("there is something here")
        } else if home.parents.values().any(|parent| parent.default_location_id == Some(id)) {
            Some("it is the default of a parent product")
        } else if home.lots.values().any(|lot| lot.location_id == id)
            || home.inbox.values().any(|item| item.location_id == Some(id))
        {
            Some("it is part of the history")
        } else {
            None
        };
        if let Some(reason) = reason {
            if self.is_late() {
                return Ok(()); // Somebody has started to use it, so it stays.
            }
            let message = format!("“{name}” cannot be deleted: {reason}");
            return Err(Refusal::new(Code::LocationInUse, message));
        }
        // Somebody else can have deleted the others meanwhile.
        if home.locations.len() == 1 {
            let message = format!("“{name}” cannot be deleted: it is the only location");
            return Err(Refusal::new(Code::LastLocation, message));
        }
        self.it.put(Row::Gone(Gone { thing: Thing::Location, id, became: None }));
        Ok(())
    }

    // Parent products

    fn parent_named(&self, name: &str) -> Option<Uuid> {
        let key = names::key(name);
        let same = |p: &&Parent| p.deleted_at.is_none() && names::key(&p.name) == key;
        self.home().parents.values().find(same).map(|parent| parent.id)
    }

    fn create_parent(&mut self, new: &CreateParent) -> Done {
        let (id, name) = (new.parent_id, checked_name(&new.name)?);
        let minimum = checked_minimum(new.minimum)?;
        if self.home().parents.contains_key(&id) {
            return self.parent(id).map(|_| ());
        }
        if self.home().is_gone(Thing::Parent, id) {
            return Ok(());
        }
        let default_location_id = self.now(Thing::Location, new.default_location_id);
        self.location(default_location_id)?;
        if let Some(same) = self.parent_named(&name) {
            return self.become_or(Thing::Parent, id, same, || name_taken(&name));
        }
        self.it.put(Row::Parent(Parent {
            id,
            name,
            default_location_id: Some(default_location_id),
            asks_for_expiry: new.asks_for_expiry,
            asks_for_weight: new.asks_for_weight,
            asks_for_amount: new.asks_for_amount,
            minimum,
            deleted_at: None,
        }));
        Ok(())
    }

    fn edit_parent(&mut self, edit: &EditParent) -> Done {
        let name = edit.name.as_deref().map(checked_name).transpose()?;
        let minimum = checked_minimum(edit.minimum)?;
        if minimum.is_some() && edit.no_minimum {
            return Err(Refusal::invalid("The minimum can only be set or removed, not both"));
        }
        if self.is_too_late_for(Thing::Parent, edit.parent_id) {
            return Ok(());
        }
        let location = edit.default_location_id.map(|id| self.now(Thing::Location, id));
        if let Some(location) = location {
            self.location(location)?;
        }
        let mut parent = self.parent(edit.parent_id)?.clone();
        if let Some(name) = name {
            if self.parent_named(&name).is_some_and(|same| same != parent.id) {
                return Err(name_taken(&name));
            }
            parent.name = name;
        }
        parent.default_location_id = location.or(parent.default_location_id);
        parent.minimum = if edit.no_minimum { None } else { minimum.or(parent.minimum) };
        parent.asks_for_expiry = edit.asks_for_expiry.unwrap_or(parent.asks_for_expiry);
        parent.asks_for_weight = edit.asks_for_weight.unwrap_or(parent.asks_for_weight);
        parent.asks_for_amount = edit.asks_for_amount.unwrap_or(parent.asks_for_amount);
        self.it.put(Row::Parent(parent));
        Ok(())
    }

    fn delete_parent(&mut self, delete: &DeleteParent) -> Done {
        let id = delete.parent_id;
        if self.is_too_late_for(Thing::Parent, id) || self.was_deleted(Thing::Parent, id) {
            return Ok(());
        }
        let mut parent = self.parent(id)?.clone();
        let children: Vec<_> = self
            .home()
            .products
            .values()
            .filter(|product| product.parent_id == id && product.deleted_at.is_none())
            .map(|product| product.id)
            .collect();
        let has_other_products =
            delete.product_count.is_some_and(|count| count != children.len() as i64);
        let is_in_stock = children.iter().any(|child| self.is_at_home(*child));
        if self.is_late() && (has_other_products || is_in_stock) {
            return Ok(()); // Somebody has started to use it again, so it stays.
        }
        if is_in_stock {
            return Err(still_in_stock());
        }
        if has_other_products {
            return Err(Refusal::new(Code::ProductsChanged, "It has other products by now"));
        }
        for child in children {
            self.mark_deleted(child);
        }
        parent.deleted_at = Some(self.made_at());
        parent.default_location_id = None;
        self.it.put(Row::Parent(parent));
        Ok(())
    }

    fn merge_parent(&mut self, merge: &MergeParent) -> Done {
        let (id, into_id) = (merge.parent_id, self.now(Thing::Parent, merge.into_id));
        if id == merge.into_id {
            return Err(Refusal::invalid("These are the same parent product"));
        }
        let mut into = self.parent(into_id)?.clone();
        // Merged or deleted before, or the other one was merged into this one.
        let Ok(source) = self.parent(id).cloned() else { return Ok(()) };
        if id == into_id {
            return Ok(());
        }
        // Also those that were deleted, for their history
        let children = self.home().products.values().filter(|product| product.parent_id == id);
        for mut product in children.cloned().collect::<Vec<_>>() {
            // It is shown with its parent's name, which would change what it is.
            if product.deleted_at.is_none() && self.home().info(&product).name.is_none() {
                product.edit(ProductField::Name, |edits| edits.name = Some(source.name.clone()));
            }
            product.parent_id = into_id;
            self.it.put(Row::Product(product));
        }
        into.minimum = into.minimum.or(source.minimum);
        self.it.put(Row::Parent(into));
        self.it.put(Row::Gone(Gone { thing: Thing::Parent, id, became: Some(into_id) }));
        Ok(())
    }

    // Products

    fn create_product(&mut self, new: &CreateProduct) -> Done {
        let id = new.product_id;
        let edits = checked_edits(&new.edits)?;
        let barcode = new.barcode.as_ref().map(checked_barcode).transpose()?;
        if self.home().products.contains_key(&id) {
            return self.product(id).map(|_| ());
        }
        if self.home().is_gone(Thing::Product, id) {
            return Ok(());
        }
        // Before the parent product, which only others may have deleted.
        let owner = barcode.as_ref().and_then(|barcode| self.home().owner(&barcode.code));
        if let (Some(owner), true) = (owner, self.is_late()) {
            return self.become_or(Thing::Product, id, owner, barcode_taken);
        }
        let parent_id = self.now(Thing::Parent, new.parent_id);
        self.parent(parent_id)?;
        if owner.is_some() {
            return Err(barcode_taken());
        }
        let product = Product {
            id,
            parent_id,
            created_at: self.made_at(),
            deleted_at: None,
            barcodes: barcode.into_iter().collect(),
            edits,
            cleared: BTreeSet::new(),
        };
        self.store_product(product);
        Ok(())
    }

    fn edit_product(&mut self, edit: &EditProduct) -> Done {
        let edits = checked_edits(&edit.edits)?;
        let is_edited = |field: &ProductField| edits.has(*field);
        if edit.clear.iter().any(|field| edit.reset.contains(field))
            || edit.clear.iter().chain(&edit.reset).any(is_edited)
        {
            let message = "A field can only be set, cleared or reset, not several";
            return Err(Refusal::invalid(message));
        }
        if self.is_too_late_for(Thing::Product, edit.product_id) {
            return Ok(());
        }
        let mut product = self.product(edit.product_id)?.clone();
        if let Some(parent_id) = edit.parent_id {
            product.parent_id = self.now(Thing::Parent, parent_id);
            self.parent(product.parent_id)?;
        }
        for field in ProductField::ALL.into_iter().filter(is_edited) {
            product.edit(field, |mine| mine.copy(field, &edits));
        }
        for field in edit.clear.iter().chain(&edit.reset) {
            product.edit(*field, |mine| mine.copy(*field, &ProductInfo::default()));
        }
        product.cleared.extend(&edit.clear);
        self.store_product(product);
        Ok(())
    }

    /// Without a look that the shape does not have, so that it does not come back with a later
    /// shape.
    fn store_product(&mut self, mut product: Product) {
        if self.home().info(&product).look.is_none() {
            product.edit(ProductField::Look, |edits| edits.look = None);
        }
        self.it.put(Row::Product(product));
    }

    fn delete_product(&mut self, id: Uuid) -> Done {
        if self.is_too_late_for(Thing::Product, id) || self.was_deleted(Thing::Product, id) {
            return Ok(());
        }
        self.product(id)?;
        if self.is_at_home(id) {
            // Somebody has put some in meanwhile, so it stays.
            return if self.is_late() { Ok(()) } else { Err(still_in_stock()) };
        }
        self.mark_deleted(id);
        Ok(())
    }

    pub fn is_at_home(&self, product_id: Uuid) -> bool {
        self.home().lots.values().any(|lot| lot.product_id == product_id && lot.count > 0)
    }

    /// Lots and events refer to it, so it stays. Its barcodes are free again.
    fn mark_deleted(&mut self, id: Uuid) {
        let mut product = self.home().products[&id].clone();
        // What the history shows. The barcode's record is out of reach afterwards, and the parent
        // product can get another name.
        let name = self.home().display_name(&product);
        let brand = self.home().info(&product).brand;
        product.edit(ProductField::Name, |edits| edits.name = Some(name));
        if brand.is_some() {
            product.edit(ProductField::Brand, |edits| edits.brand = brand);
        }
        product.barcodes.clear();
        product.deleted_at = Some(self.made_at());
        self.it.put(Row::Product(product));
    }

    fn set_barcode(&mut self, set: &SetBarcode) -> Done {
        let barcode = checked_barcode(&set.barcode)?;
        let owner = self.home().owner(&barcode.code);
        let mut id = set.product_id;
        if self.is_late() {
            // A barcode that is new also counts for what the product became. It changes nothing
            // that others have entered.
            let became_another = self.home().is_gone(Thing::Product, id);
            id = self.now(Thing::Product, id);
            if self.was_deleted(Thing::Product, id) || (became_another && owner.is_some()) {
                return Ok(());
            }
        }
        let mut product = self.product(id)?.clone();
        match owner {
            Some(owner) if owner != id => return Err(barcode_taken()),
            Some(_) => {
                for known in product.barcodes.iter_mut().filter(|b| b.code == barcode.code) {
                    known.items_per_scan = barcode.items_per_scan;
                }
            }
            None => product.barcodes.push(barcode),
        }
        self.it.put(Row::Product(product));
        Ok(())
    }

    fn remove_barcode(&mut self, remove: &RemoveBarcode) -> Done {
        if self.is_too_late_for(Thing::Product, remove.product_id) {
            return Ok(());
        }
        let mut product = self.product(remove.product_id)?.clone();
        let code = barcodes::normalise(&remove.code)?;
        product.barcodes.retain(|barcode| barcode.code != code);
        self.it.put(Row::Product(product));
        Ok(())
    }

    // Inbox

    fn add_to_inbox(&mut self, item: InboxItem) -> Done {
        if let Some(known) = self.home().inbox.get(&item.id) {
            let what = |item: &InboxItem| {
                (item.code.clone(), item.scans, item.location_id, item.expires_on)
            };
            if what(known) != what(&item) {
                let message = "This id was used for something else";
                return Err(Refusal::new(Code::IdReused, message));
            }
            return Ok(());
        }
        if let Some(location_id) = item.location_id {
            self.location(location_id)?;
        }
        self.it.put(Row::Inbox(item));
        Ok(())
    }

    fn inbox_item(&self, id: Uuid) -> Result<&InboxItem, Refusal> {
        self.home().inbox.get(&id).ok_or_else(|| Refusal::not_found("inbox item"))
    }

    fn resolve_inbox(&mut self, resolve: &ResolveInbox) -> Done {
        let lot = checked_lot(&resolve.lot)?;
        let mut item = self.inbox_item(resolve.item_id)?.clone();
        let product_id = self.now(Thing::Product, lot.product_id);
        if !item.is_waiting() {
            // Somebody else has sorted it out in the same way, and it can only go in once.
            let event = item.event_id.and_then(|id| self.home().events.get(&id));
            if self.is_late() && event.is_some_and(|event| event.product_id == product_id) {
                return Ok(());
            }
            return Err(already_resolved());
        }
        let product = self.product(product_id)?;
        let Some(barcode) = product.barcodes.iter().find(|barcode| barcode.code == item.code)
        else {
            return Err(Refusal::invalid("The product does not have this barcode"));
        };
        let items_per_scan = match resolve.items_per_scan {
            Some(of_then) => checked_count(of_then)?,
            None => barcode.items_per_scan,
        };
        let count = item.scans * items_per_scan;
        self.add(lot, count, &resolve.bought)?;
        item.event_id = Some(self.command.id);
        self.it.put(Row::Inbox(item));
        Ok(())
    }

    fn discard_inbox(&mut self, id: Uuid) -> Done {
        let mut item = self.inbox_item(id)?.clone();
        if item.event_id.is_some() {
            return Err(already_resolved());
        }
        item.discarded_at.get_or_insert(self.made_at());
        self.it.put(Row::Inbox(item));
        Ok(())
    }
}

impl Product {
    /// Changes a local edit. It is not empty on purpose any more.
    fn edit(&mut self, field: ProductField, change: impl FnOnce(&mut ProductInfo)) {
        self.cleared.remove(&field);
        change(&mut self.edits);
    }
}

impl Household {
    pub(crate) fn live_product(&self, id: Uuid) -> Option<&Product> {
        self.products.get(&id).filter(|product| product.deleted_at.is_none())
    }

    /// The product with this normalised barcode.
    pub fn owner(&self, code: &str) -> Option<Uuid> {
        let has_it = |p: &&Product| p.barcodes.iter().any(|barcode| barcode.code == code);
        self.products.values().find(has_it).map(|product| product.id)
    }

    /// What the source says about a product, which goes by its first barcode.
    pub fn looked_up(&self, product: &Product) -> Option<&ProductInfo> {
        self.records.get(&product.barcodes.first()?.code)?.info.as_ref()
    }

    /// Merged: local edits first, then the source.
    pub fn info(&self, product: &Product) -> ProductInfo {
        let mut info = product.edits.clone();
        if let Some(source) = self.looked_up(product) {
            for field in ProductField::ALL {
                if !info.has(field) && !product.cleared.contains(&field) {
                    info.copy(field, source);
                }
            }
        }
        info.look = info.look.filter(|look| looks::fits(look, info.shape.as_deref()));
        info
    }

    /// A product without a name of its own has that of its parent.
    pub fn display_name(&self, product: &Product) -> String {
        let of_parent = || self.parents.get(&product.parent_id).map(|parent| parent.name.clone());
        self.info(product).name.or_else(of_parent).unwrap_or_default()
    }
}

// Refusals that are needed several times

fn name_taken(name: &str) -> Refusal {
    Refusal::new(Code::NameTaken, format!("“{name}” exists already"))
}

fn barcode_taken() -> Refusal {
    Refusal::new(Code::BarcodeTaken, "Another product has this barcode")
}

fn still_in_stock() -> Refusal {
    Refusal::new(Code::StillInStock, "There is still something of it at home")
}

fn already_resolved() -> Refusal {
    Refusal::new(Code::AlreadyResolved, "Someone has sorted this out already")
}

// Checking values. On a phone nothing else does it.

const MOST_ITEMS: i64 = 10_000;
const HEAVIEST: i64 = 1_000_000;
const LARGEST_MINIMUM: f64 = 10_000_000.0;
const SMALLEST_SIZE: f64 = 0.001;
const HIGHEST_PRICE: f64 = 1_000_000.0;

pub(crate) fn checked_name(name: &str) -> Result<String, Refusal> {
    let message = "A name needs a visible character and has at most 200";
    names::clean(name).ok_or_else(|| Refusal::invalid(message))
}

pub(crate) fn checked_count(count: i64) -> Result<i64, Refusal> {
    let is_right = (1..=MOST_ITEMS).contains(&count);
    is_right.then_some(count).ok_or_else(|| Refusal::invalid("A count is from 1 to 10000"))
}

pub(crate) fn checked_delta(delta: i64) -> Result<i64, Refusal> {
    match delta {
        0 => Err(Refusal::invalid("The count is unchanged")),
        delta if delta.unsigned_abs() > MOST_ITEMS as u64 => {
            Err(Refusal::invalid("A count can change by up to 10000 at a time"))
        }
        delta => Ok(delta),
    }
}

pub(crate) fn checked_date(date: Option<Date>) -> Result<Option<Date>, Refusal> {
    use chrono::Datelike;
    match date {
        Some(date) if !(2000..2200).contains(&date.year()) => {
            Err(Refusal::invalid("A date is from 2000 to 2199"))
        }
        date => Ok(date),
    }
}

pub(crate) fn checked_weight(weight: Option<i64>) -> Result<Option<i64>, Refusal> {
    match weight {
        Some(weight) if !(1..=HEAVIEST).contains(&weight) => {
            Err(Refusal::invalid("A weight is from 1 to 1000000 g"))
        }
        weight => Ok(weight),
    }
}

pub(crate) fn checked_part(part: Option<Part>) -> Result<Option<Part>, Refusal> {
    let Some(Part { value, unit }) = part else { return Ok(None) };
    if matches!(unit, Unit::Items | Unit::Other) {
        return Err(Refusal::invalid("A part of an item is in g, ml or pieces"));
    }
    if !(1..=Part::LARGEST).contains(&value) {
        return Err(Refusal::invalid("A part of an item is from 1 to 10000000"));
    }
    Ok(part)
}

/// For something that is put in. A lot that is there already was checked then.
fn checked_lot(lot: &crate::rows::LotRef) -> Result<crate::rows::LotRef, Refusal> {
    checked_date(lot.expires_on)?;
    checked_weight(lot.weight)?;
    // `Run::add` compares it with the size.
    checked_part(lot.left)?;
    Ok(*lot)
}

fn is_whole_count(value: f64) -> bool {
    value.fract() == 0.0 && (1.0..=MOST_ITEMS as f64).contains(&value)
}

pub(crate) fn checked_minimum(minimum: Option<Minimum>) -> Result<Option<Minimum>, Refusal> {
    let Some(Minimum { value, unit }) = minimum else { return Ok(None) };
    if matches!(unit, Unit::Items | Unit::Pieces) && !is_whole_count(value) {
        let message = "Items and pieces are counted in whole numbers up to 10000";
        return Err(Refusal::invalid(message));
    }
    if !(value > 0.0 && value <= LARGEST_MINIMUM) {
        return Err(Refusal::invalid("A minimum is more than 0 and at most 10000000"));
    }
    Ok(minimum)
}

pub(crate) fn checked_edits(edits: &ProductInfo) -> Result<ProductInfo, Refusal> {
    if edits.picture.is_some() {
        return Err(Refusal::invalid("The picture cannot be edited"));
    }
    if let Some(size) = edits.size {
        if size.unit == Unit::Pieces && !is_whole_count(size.value) {
            return Err(Refusal::invalid("Pieces are whole numbers from 1 to 10000"));
        }
        if !(size.value.is_finite() && size.value >= SMALLEST_SIZE) {
            return Err(Refusal::invalid("The size has to be at least 0.001 g or ml"));
        }
    }
    Ok(ProductInfo {
        name: edits.name.as_deref().map(checked_name).transpose()?,
        brand: edits.brand.as_deref().map(checked_name).transpose()?,
        ..edits.clone()
    })
}

pub(crate) fn checked_barcode(barcode: &Barcode) -> Result<Barcode, Refusal> {
    let items_per_scan = checked_count(barcode.items_per_scan)?;
    Ok(Barcode { code: barcodes::checked(&barcode.code)?, items_per_scan })
}

pub(crate) fn checked_bought(bought: &Bought) -> Done {
    let Some(price) = &bought.price else { return Ok(()) };
    if !(0.0..=HIGHEST_PRICE).contains(&price.value) {
        return Err(Refusal::invalid("A price is from 0 to 1000000"));
    }
    if price.currency.len() != 3 || !price.currency.bytes().all(|b| b.is_ascii_uppercase()) {
        return Err(Refusal::invalid("A currency has three capital letters, such as EUR"));
    }
    Ok(())
}
