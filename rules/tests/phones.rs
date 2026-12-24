//! Several phones that change the same household, without a connection most of the time. Answers
//! get lost, and phones do not know what others did. Afterwards everybody has to have the same.

mod random;

use std::collections::BTreeMap;

use fastrand::Rng;
use random::{check, new_id, some_change, time};
use serde_json::json;
use tinkeeper_rules::apply::{Answer, Sender};
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{Event, Row, Time, User};
use uuid::Uuid;

/// The table and the id of a row.
fn key(row: &Row) -> String {
    let row = json!(row);
    let id = if row["table"] == "record" { &row["row"]["code"] } else { &row["row"]["id"] };
    format!("{} {} {id}", row["table"], row["row"]["thing"])
}

#[derive(Default)]
struct Server {
    home: Household,
    /// What a database would have, if it only stores the rows of the answers.
    stored: Household,
    /// The number of the household when a row last changed
    changed: BTreeMap<String, i64>,
}

impl Server {
    /// With only that part of the history that `needed` asks for, as a database loads it.
    fn lean(&self, command: &Command) -> Household {
        let mut lean = self.home.clone();
        lean.forget_history();
        let ids = lean.needed(command).ids;
        for id in &ids {
            if let Some(answered) = self.home.answered.get(id) {
                lean.answered.insert(*id, answered.clone());
            }
        }
        self.load_events(&mut lean, |event| ids.contains(&event.id));
        let needed = lean.needed(command);
        assert_eq!(needed.ids, ids);
        self.load_events(&mut lean, |event| {
            Some(event.product_id) == needed.transfers_of
                && event.kind.is_transfer()
                && event.change > command.seen.unwrap_or(0)
        });
        lean
    }

    /// Also those that undid them
    fn load_events(&self, lean: &mut Household, is_wanted: impl Fn(&Event) -> bool) {
        let events = &self.home.events;
        for event in events.values() {
            let undone = event.undoes.and_then(|id| events.get(&id));
            if is_wanted(event) || undone.is_some_and(&is_wanted) {
                lean.load(Row::Event(event.clone()));
            }
        }
    }

    /// One request: commands up, answers and all rows that changed since `seen` down.
    fn sync(
        &mut self,
        seen: i64,
        commands: &[Command],
        sender: &Sender,
    ) -> (Vec<Answer>, Vec<Row>) {
        let mut answers = Vec::new();
        for command in commands {
            let command = Command::read(&command.write()).unwrap();
            let before = self.home.change;
            let mut lean = self.lean(&command);
            let answer = self.home.answer(&command, sender);
            assert_eq!(lean.answer(&command, sender), answer, "`needed` lacks something");
            assert_eq!(self.home.change, before + i64::from(!answer.rows.is_empty()));
            for row in &answer.rows {
                self.changed.insert(key(row), self.home.change);
                self.stored.load(row.clone());
            }
            answers.push(answer);
        }
        let is_new = |row: &Row| self.changed.get(&key(row)).is_none_or(|change| *change > seen);
        (answers, self.home.rows().filter(is_new).collect())
    }
}

struct Phone {
    user_id: Uuid,
    device_id: Uuid,
    confirmed: Household,
    shown: Household,
    queue: Vec<Command>,
}

impl Phone {
    fn sender(&self, now: Time) -> Sender {
        Sender { user_id: self.user_id, device_id: Some(self.device_id), now }
    }

    /// Whether it was possible, from what this phone knows.
    fn make(&mut self, rng: &mut Rng, now: Time) -> bool {
        let Some(content) = some_change(rng, &self.shown) else { return false };
        let seen = Some(self.confirmed.change);
        let command = json!({
            "id": new_id(rng), "made_at": now, "seen": seen, "content": content
        });
        let command = Command::read(&command.to_string()).unwrap();
        if self.shown.apply(std::slice::from_ref(&command), &self.sender(now)).is_err() {
            return false;
        }
        self.queue.push(command);
        // What it shows now is what it would show after starting again.
        let (again, _) = self.confirmed.replay(&self.queue, self.user_id, self.device_id);
        assert!(again == self.shown, "{:#?}", self.queue.last());
        true
    }

    fn sync(&mut self, rng: &mut Rng, server: &mut Server, now: Time, outcome: &mut Outcome) {
        let count = rng.usize(0..=self.queue.len());
        let sender = self.sender(now);
        let (answers, rows) = server.sync(self.confirmed.change, &self.queue[..count], &sender);
        if outcome.is_lossy && rng.u8(..4) == 0 {
            return; // The answer is lost, and the phone sends the same again later.
        }
        for (answer, command) in answers.iter().zip(&self.queue) {
            outcome.count(answer, command);
        }
        self.queue.drain(..count);
        for row in rows {
            self.confirmed.load(row);
        }
        self.confirmed.change = server.home.change;
        self.shown = self.confirmed.replay(&self.queue, self.user_id, self.device_id).0;
    }
}

#[derive(Default)]
struct Outcome {
    is_lossy: bool,
    seen: BTreeMap<String, usize>,
}

impl Outcome {
    fn count(&mut self, answer: &Answer, command: &Command) {
        let kind = json!(command.content)["type"].as_str().unwrap().to_owned();
        let what = match &answer.refusal {
            Some(refusal) => format!("{kind}: {:?}", refusal.code),
            None if answer.is_repeated => "repeated".into(),
            None if answer.rows.is_empty() => format!("{kind}: nothing to do"),
            None => "done".into(),
        };
        *self.seen.entry(what).or_default() += 1;
        for row in &answer.rows {
            match row {
                Row::Gone(gone) if gone.became.is_some() => {
                    *self.seen.entry("became another".into()).or_default() += 1;
                }
                Row::Event(event) if event.short > 0 => {
                    *self.seen.entry("short".into()).or_default() += 1;
                }
                _ => {}
            }
        }
    }
}

#[test]
fn everybody_ends_up_with_the_same() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let mut outcome = Outcome::default();
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut server = Server::default();
        let mut phones = Vec::new();
        for number in 0..rng.usize(2..5) {
            // Two of the phones belong to the same person.
            let user = User { id: Uuid::from_u128(1 + number as u128 / 2), name: "Anna".into() };
            server.home.load(Row::User(user.clone()));
            server.stored.load(Row::User(user.clone()));
            phones.push(Phone {
                user_id: user.id,
                device_id: new_id(&mut rng),
                confirmed: Household::default(),
                shown: Household::default(),
                queue: Vec::new(),
            });
        }
        outcome.is_lossy = true;
        let sync_chance = *rng.choice(&[0.03, 0.1, 0.5]).unwrap();
        for second in 0..400 {
            let phone = rng.choice(phones.iter_mut()).unwrap();
            // Some clocks are ahead or behind.
            let made_at = time(second + (phone.device_id.as_u128() % 7) as i64 * 60 - 180);
            if rng.f64() < sync_chance {
                phone.sync(&mut rng, &mut server, time(second), &mut outcome);
                check(&server.home);
            } else {
                phone.make(&mut rng, made_at);
            }
            check(&phone.shown);
        }

        outcome.is_lossy = false;
        while phones.iter().any(|phone| !phone.queue.is_empty()) {
            for phone in &mut phones {
                phone.sync(&mut rng, &mut server, time(500), &mut outcome);
            }
        }
        check(&server.home);
        let rows: Vec<_> = server.home.rows().collect();
        assert!(server.stored.rows().eq(rows.iter().cloned()), "seed {seed}: answers lack rows");
        for phone in &mut phones {
            phone.sync(&mut rng, &mut server, time(501), &mut outcome);
            assert!(phone.confirmed.rows().eq(rows.iter().cloned()), "seed {seed}");
            assert!(phone.shown == phone.confirmed, "seed {seed}");
        }
    }

    // Otherwise the test would not be about what it is meant for.
    for (what, count) in &outcome.seen {
        println!("{count:7} {what}");
    }
    for what in ["done", "repeated", "became another", "short", "undo: nothing to do"] {
        assert!(outcome.seen.contains_key(what), "never happened: {what}");
    }
    assert!(outcome.seen.keys().any(|what| what.ends_with("NotEnoughStock")));
}
