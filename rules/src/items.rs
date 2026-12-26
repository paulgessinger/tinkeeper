//! Commands that change the stock: each becomes an event.

use std::collections::{BTreeMap, BTreeSet};

use uuid::Uuid;

use crate::apply::{Done, Run, checked_bought, checked_count, checked_delta, checked_part};
use crate::command::{Bought, Take};
use crate::refusal::{Code, Refusal};
use crate::rows::{
    Date, Event, EventType, InboxItem, Lot, LotChange, LotRef, Part, Row, Thing, Unit,
};

/// Items that were found to take away, and where.
#[derive(Default)]
struct Found {
    parts: Vec<(LotRef, i64)>,
    /// How many are not there any more
    short: i64,
}

impl Found {
    fn total(&self) -> i64 {
        self.parts.iter().map(|(_, count)| count).sum()
    }
}

impl Run<'_, '_> {
    pub fn add(&mut self, lot: LotRef, count: i64, bought: &Bought) -> Done {
        checked_bought(bought)?;
        let mut lot = self.lot_now(lot);
        self.product(lot.product_id)?;
        match self.left_of(lot, lot.left) {
            Ok(left) => lot.left = left,
            // The size can be another one since a phone has put it in. Its weight cannot.
            Err(_) if self.is_late() && lot.weight.is_none() => {}
            Err(refusal) => return Err(refusal),
        }
        self.location(lot.location_id)?;
        self.put_in(lot, count);
        let event = Event {
            price: bought.price.clone(),
            receipt_line_id: bought.receipt_line_id,
            ..self.event(EventType::Add, lot.product_id, [(lot, count)])
        };
        self.it.put(Row::Event(event));
        Ok(())
    }

    pub fn take(&mut self, kind: EventType, take: &Take) -> Done {
        let count = checked_count(take.count)?;
        let lot = self.lot_now(take.lot);
        if let Some(amount) = checked_part(take.amount)? {
            if count != 1 {
                return Err(Refusal::invalid("A part can only be taken out of one item"));
            }
            return self.take_part(kind, lot, amount);
        }
        let found = self.find(lot, count)?;
        let changes: Vec<_> = found.parts.iter().map(|(lot, count)| (*lot, -count)).collect();
        for (lot, delta) in &changes {
            self.put_in(*lot, *delta);
        }
        let event = Event { short: found.short, ..self.event(kind, lot.product_id, changes) };
        self.it.put(Row::Event(event));
        Ok(())
    }

    /// The item goes into the lot with what is left in it, or away if that is nothing.
    fn take_part(&mut self, kind: EventType, lot: LotRef, amount: Part) -> Done {
        let found = self.find(lot, 1)?;
        let Some((here, _)) = found.parts.first().copied() else {
            let event = Event { short: found.short, ..self.event(kind, lot.product_id, []) };
            self.it.put(Row::Event(event));
            return Ok(());
        };
        let held = self.held(here).ok_or_else(unknown_content)?;
        if held.unit != amount.unit {
            return Err(Refusal::invalid(format!(
                "What is in it is counted in {}",
                held.unit.name()
            )));
        }
        // Whoever took the rest of it did not mean another item. As in `find`, nobody has to be
        // asked if there is no other.
        if amount.value > held.value && !(self.is_late() && self.at_home(here.product_id) == 1) {
            return Err(Refusal::new(Code::NotEnoughStock, "There is not that much left in it"));
        }
        let taken = Part { value: amount.value.min(held.value), ..amount };
        let mut changes = vec![(here, -1)];
        if held.value > taken.value {
            let left = Part { value: held.value - taken.value, ..held };
            changes.push((LotRef { left: Some(left), ..here }, 1));
        }
        for (lot, delta) in &changes {
            self.put_in(*lot, *delta);
        }
        let event = self.event(kind, here.product_id, changes);
        self.it.put(Row::Event(Event { amount: Some(taken), ..event }));
        Ok(())
    }

    /// Says what is in one place, so it does not follow items that were moved away: they are
    /// probably what was missing there.
    pub fn correct(&mut self, lot: LotRef, delta: i64) -> Done {
        let lot = self.lot_now(lot);
        let mut delta = checked_delta(delta)?;
        let mut short = 0;
        if self.is_late() && delta < 0 && self.is_known(lot.product_id) {
            let left = self.count_of(lot);
            short = (-delta - left).max(0);
            delta += short;
        } else {
            self.product(lot.product_id)?;
        }
        if self.count_of(lot) + delta < 0 {
            return Err(not_enough());
        }
        if delta != 0 {
            self.location(lot.location_id)?;
            self.put_in(lot, delta);
        }
        let event = self.event(EventType::Correct, lot.product_id, [(lot, delta)]);
        self.it.put(Row::Event(Event { short, ..event }));
        Ok(())
    }

    pub fn move_to(&mut self, lot: LotRef, count: i64, location_id: Uuid) -> Done {
        let location_id = self.now(Thing::Location, location_id);
        self.require_product_unless_late(self.lot_now(lot))?;
        self.location(location_id)?;
        let change = |_: &Self, lot: LotRef| LotRef { location_id, ..lot };
        self.transfer(EventType::Move, lot, count, change, "It is there already")
    }

    pub fn set_expiry(&mut self, lot: LotRef, count: i64, expires_on: Option<Date>) -> Done {
        let change = |_: &Self, lot: LotRef| LotRef { expires_on, ..lot };
        self.transfer(EventType::SetExpiry, lot, count, change, "It has this date already")
    }

    pub fn set_weight(&mut self, lot: LotRef, count: i64, weight: Option<i64>) -> Done {
        // It cannot hold more than it weighed, or something that is counted in another way.
        let change = |run: &Self, lot: LotRef| {
            let lot = LotRef { weight, ..lot };
            LotRef { left: run.left_of(lot, lot.left).unwrap_or(None), ..lot }
        };
        self.transfer(EventType::SetWeight, lot, count, change, "It has this weight already")
    }

    pub fn set_left(&mut self, lot: LotRef, count: i64, left: Option<Part>) -> Done {
        // Compared with the item that it is by now, which can have got a weight meanwhile.
        for (here, _) in self.find(self.lot_now(lot), count)?.parts {
            self.left_of(here, left)?;
        }
        let change = |run: &Self, lot: LotRef| LotRef {
            left: run.left_of(lot, left).unwrap_or(None),
            ..lot
        };
        self.transfer(EventType::SetLeft, lot, count, change, "It has this much left already")
    }

    /// What is `left` in an item of this lot. As much as in a full one is the same as if nobody
    /// has opened it.
    fn left_of(&self, lot: LotRef, left: Option<Part>) -> Result<Option<Part>, Refusal> {
        let (Some(left), Some(full)) = (left, self.full(lot)) else { return Ok(left) };
        if left.unit != full.unit {
            let message = format!("What is in it is counted in {}", full.unit.name());
            return Err(Refusal::invalid(message));
        }
        if left.value > full.value {
            return Err(Refusal::invalid("A full one does not hold that much"));
        }
        Ok((left.value < full.value).then_some(left))
    }

    /// What one item holds that nothing was taken out of. None if nobody knows
    fn full(&self, lot: LotRef) -> Option<Part> {
        if let Some(value) = lot.weight {
            return Some(Part { value, unit: Unit::Gram });
        }
        let home = self.home();
        let product = home.products.get(&lot.product_id)?;
        home.info(product).size.and_then(Part::of)
    }

    /// What is in one item now
    fn held(&self, lot: LotRef) -> Option<Part> {
        lot.left.or_else(|| self.full(lot))
    }

    fn require_product_unless_late(&self, lot: LotRef) -> Done {
        if self.is_late() { Ok(()) } else { self.product(lot.product_id).map(|_| ()) }
    }

    /// From one lot into the one with the other location, date, weight or content.
    fn transfer(
        &mut self,
        kind: EventType,
        lot: LotRef,
        count: i64,
        change: impl Fn(&Self, LotRef) -> LotRef,
        unchanged: &str,
    ) -> Done {
        let lot = self.lot_now(lot);
        self.require_product_unless_late(lot)?;
        if change(self, lot) == lot && !self.is_late() {
            return Err(Refusal::invalid(unchanged));
        }
        let found = self.find(lot, count)?;
        let changes: Vec<_> = found
            .parts
            .iter()
            .flat_map(|(lot, n)| [(*lot, -n), (change(self, *lot), *n)])
            .collect();
        for (lot, delta) in &changes {
            self.put_in(*lot, *delta);
        }
        let event = Event { short: found.short, ..self.event(kind, lot.product_id, changes) };
        self.it.put(Row::Event(event));
        Ok(())
    }

    pub fn undo(&mut self, event_id: Uuid) -> Done {
        let home = self.home();
        let Some(event) = home.events.get(&event_id).cloned() else {
            // It did nothing itself, so there is nothing to take back.
            if self.is_late() && home.answered.contains_key(&event_id) {
                return Ok(());
            }
            return Err(Refusal::not_found("change"));
        };
        if event.kind == EventType::Undo {
            return Err(Refusal::new(Code::CannotUndo, "An undo cannot be undone"));
        }
        let was_undone = home.events.values().any(|other| other.undoes == Some(event_id));
        if self.is_late() && was_undone {
            return Ok(());
        }
        let mut brought: Vec<_> = Vec::new();
        let mut taken: Vec<_> = Vec::new();
        for change in &event.changes {
            let lot = home.lots.get(&change.lot_id).ok_or_else(|| Refusal::not_found("item"))?;
            let side = if change.delta > 0 { &mut brought } else { &mut taken };
            side.push((lot.of(), change.delta.abs()));
        }
        if self.product(event.product_id).is_err() && !(self.is_late() && !brought.is_empty()) {
            return Err(Refusal::new(Code::CannotUndo, "This product was deleted"));
        }
        if was_undone {
            return Err(Refusal::new(Code::AlreadyUndone, "This was undone already"));
        }

        if let (Some(amount), [(lot, 1)], [(before, 1)]) = (event.amount, &brought[..], &taken[..])
        {
            return self.put_back(&event, amount, *lot, *before);
        }

        // First what the change has brought, then back to where it was taken from.
        let mut changes = Vec::new();
        let mut short = 0;
        let mut left = if brought.is_empty() { i64::MAX } else { 0 };
        for (lot, count) in brought {
            let gone = |_| Refusal::new(Code::CannotUndo, "Some of these items are gone already");
            let found = self.find(lot, count).map_err(gone)?;
            left += found.total();
            short += found.short;
            for (lot, count) in found.parts {
                self.put_in(lot, -count);
                changes.push((lot, -count));
            }
        }
        for (lot, count) in taken {
            let count = count.min(left);
            left -= count;
            self.put_in(lot, count);
            changes.push((lot, count));
        }
        let undoing = self.event(EventType::Undo, event.product_id, changes);
        // Nothing comes back if somebody else has taken the item as well.
        let amount = event.amount.filter(|_| !undoing.changes.is_empty());
        let undoes = Some(event_id);
        self.it.put(Row::Event(Event { undoes, amount, short, ..undoing }));
        // What was sorted out waits in the inbox again, so that nobody has to scan it again.
        let resolved = self.home().inbox.values().find(|item| item.event_id == Some(event_id));
        if let Some(item) = resolved.cloned() {
            self.it.put(Row::Inbox(InboxItem { event_id: None, ..item }));
        }
        Ok(())
    }

    /// Undoes `event`, which took this much out of an item. `lot` is where that put it, and
    /// `before` where it was. Others can have taken out more meanwhile, which stays gone.
    fn put_back(&mut self, event: &Event, amount: Part, lot: LotRef, before: LotRef) -> Done {
        let gone = |_| {
            let message = "Something else has happened to it since. Undo that first";
            Refusal::new(Code::CannotUndo, message)
        };
        let found = self.find(lot, 1).map_err(gone)?;
        let mut changes = Vec::new();
        if let Some((here, _)) = found.parts.first().copied() {
            let there = if here == lot { before } else { self.refilled(here, amount)? };
            changes = vec![(here, -1), (there, 1)];
        }
        for (lot, delta) in &changes {
            self.put_in(*lot, *delta);
        }
        let undoing = self.event(EventType::Undo, event.product_id, changes);
        self.it.put(Row::Event(Event {
            undoes: Some(event.id),
            amount: (!undoing.changes.is_empty()).then_some(amount),
            short: found.short,
            ..undoing
        }));
        Ok(())
    }

    fn refilled(&self, lot: LotRef, amount: Part) -> Result<LotRef, Refusal> {
        // Somebody has said that it is full.
        let Some(left) = lot.left else { return Ok(lot) };
        if left.unit != amount.unit {
            let message = "What is in it is counted in something else now";
            return Err(Refusal::new(Code::CannotUndo, message));
        }
        let left = Part { value: left.value + amount.value, ..left };
        let is_full = self.full(lot).is_some_and(|full| left.is_as_much_as(full));
        if !is_full && left.value > Part::LARGEST {
            let message = "Somebody has said since how much is in it";
            return Err(Refusal::new(Code::CannotUndo, message));
        }
        Ok(LotRef { left: (!is_full).then_some(left), ..lot })
    }

    /// Where the items are that somebody means. Nothing is changed yet.
    ///
    /// For a late command, others may have moved them or taken them out meanwhile:
    ///
    /// - What was moved, got another date or weight, or had a part taken out of it, is followed, if
    ///   it went to one place only. So is what went back because that was undone.
    /// - If then too few are left, and nothing else of the product is at home, nobody has to be
    ///   asked: those that are missing are gone, and that was what the command was about.
    /// - Otherwise nobody can say which other items were meant.
    fn find(&self, lot: LotRef, count: i64) -> Result<Found, Refusal> {
        if !self.is_late() {
            self.product(lot.product_id)?;
            if self.count_of(lot) < count {
                return Err(not_enough());
            }
            return Ok(Found { parts: vec![(lot, count)], short: 0 });
        }
        if !self.is_known(lot.product_id) {
            return Err(Refusal::not_found("product"));
        }
        let parts = self.follow(lot, count);
        let found: i64 = parts.iter().map(|(_, count)| count).sum();
        if found < count && self.at_home(lot.product_id) > found {
            return Err(not_enough());
        }
        Ok(Found { parts, short: count - found })
    }

    /// How many items there are of a product
    fn at_home(&self, product_id: Uuid) -> i64 {
        let of_product = |lot: &&Lot| lot.product_id == product_id;
        self.home().lots.values().filter(of_product).map(|lot| lot.count).sum()
    }

    fn follow(&self, lot: LotRef, count: i64) -> Vec<(LotRef, i64)> {
        let mut parts = Vec::new();
        let mut visited = BTreeSet::new();
        let (mut here, mut wanted) = (lot, count);
        loop {
            visited.insert(here.id());
            let taken = self.count_of(here).min(wanted);
            if taken > 0 {
                parts.push((here, taken));
            }
            wanted -= taken;
            if wanted == 0 {
                return parts;
            }
            let mut next = self.moved_from(here);
            next.retain(|id, _| !visited.contains(id));
            if next.len() > 1 {
                next.retain(|id, _| self.home().lots.get(id).is_some_and(|lot| lot.count > 0));
            }
            let (Some((id, moved)), None) = (next.pop_first(), next.pop_first()) else {
                return parts;
            };
            let Some(there) = self.home().lots.get(&id) else { return parts };
            here = there.of();
            wanted = wanted.min(moved);
        }
    }

    /// The lots that items went to from this one, and how many, without the phone knowing it.
    fn moved_from(&self, lot: LotRef) -> BTreeMap<Uuid, i64> {
        let id = lot.id();
        let seen = self.command.seen.unwrap_or(0);
        let home = self.home();
        let mut moved = BTreeMap::new();
        let undone: BTreeSet<_> = home.events.values().filter_map(|event| event.undoes).collect();
        let unknown_transfers = home.events.values().filter(|event| {
            event.is_transfer()
                && event.product_id == lot.product_id
                && event.change > seen
                && (event.device_id.is_none() || event.device_id != self.sender.device_id)
        });
        for event in unknown_transfers {
            let left = event.changes.iter().find(|change| change.lot_id == id && change.delta < 0);
            let Some(left) = left else { continue };
            if undone.contains(&event.id) {
                continue;
            }
            for change in event.changes.iter().filter(|change| change.delta > 0) {
                *moved.entry(change.lot_id).or_insert(0) += change.delta.min(-left.delta);
            }
        }
        moved
    }

    fn lot_now(&self, lot: LotRef) -> LotRef {
        LotRef {
            product_id: self.now(Thing::Product, lot.product_id),
            location_id: self.now(Thing::Location, lot.location_id),
            ..lot
        }
    }

    fn is_known(&self, product_id: Uuid) -> bool {
        self.home().products.contains_key(&product_id)
    }

    fn count_of(&self, lot: LotRef) -> i64 {
        self.home().lots.get(&lot.id()).map_or(0, |lot| lot.count)
    }

    /// Or takes out, with a negative count. There have to be enough.
    fn put_in(&mut self, lot: LotRef, count: i64) {
        let id = lot.id();
        let LotRef { product_id, location_id, expires_on, weight, left } = lot;
        let count = self.count_of(lot) + count;
        assert!(count >= 0, "nobody can take out more than there is");
        self.it.put(Row::Lot(Lot { id, product_id, location_id, expires_on, weight, left, count }));
    }

    fn event(
        &self,
        kind: EventType,
        product_id: Uuid,
        changes: impl IntoIterator<Item = (LotRef, i64)>,
    ) -> Event {
        let mut sums = BTreeMap::new();
        for (lot, delta) in changes {
            *sums.entry(lot.id()).or_insert(0) += delta;
        }
        let sums = sums.into_iter().filter(|(_, delta)| *delta != 0);
        Event {
            id: self.command.id,
            kind,
            product_id,
            user_id: self.sender.user_id,
            device_id: self.sender.device_id,
            undoes: None,
            changes: sums.map(|(lot_id, delta)| LotChange { lot_id, delta }).collect(),
            amount: None,
            short: 0,
            price: None,
            receipt_line_id: None,
            made_at: self.made_at(),
            arrived_at: self.sender.now,
            change: self.change,
        }
    }
}

fn unknown_content() -> Refusal {
    Refusal::invalid("Nobody has said how much is in it. Give the product a size first")
}

fn not_enough() -> Refusal {
    Refusal::new(Code::NotEnoughStock, "There are not that many left")
}
