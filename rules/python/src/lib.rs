//! The rules for the server in Python. `tinkeeper_rules.pyi` describes everything here.
//!
//! A `Household` never changes, so that requests can use the same one at the same time.

use std::fmt::Display;

use pyo3::create_exception;
use pyo3::exceptions::{PyException, PyValueError};
use pyo3::prelude::*;
use rules::apply::Sender;
use rules::command::{Command, Content};
use rules::household::{Answered, Household as Rows};
use rules::openfoodfacts;
use rules::refusal::Refusal;
use rules::rows::{Row, Thing, Time};
use rules::transfer;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

create_exception!(tinkeeper_rules, Refused, PyException);
create_exception!(tinkeeper_rules, NotUnderstood, PyException);

/// In one part of an import
const ROWS: usize = 2000;

#[pyclass(frozen, module = "tinkeeper_rules")]
struct Household(Rows);

/// A command that was answered before.
#[derive(Deserialize)]
struct Known {
    id: Uuid,
    content: Content,
    refusal: Option<Refusal>,
}

#[derive(Serialize)]
struct Applied {
    repeated: Vec<bool>,
    rows: Vec<Row>,
}

#[derive(Serialize)]
struct Answer {
    refusal: Option<Refusal>,
    is_repeated: bool,
    rows: Vec<Row>,
    made_at: Time,
}

fn wrong(error: impl Display) -> PyErr {
    PyValueError::new_err(error.to_string())
}

fn read<T: DeserializeOwned>(text: &str) -> PyResult<T> {
    serde_json::from_str(text).map_err(wrong)
}

fn write(value: &impl Serialize) -> PyResult<String> {
    serde_json::to_string(value).map_err(wrong)
}

fn maybe(value: Option<impl Serialize>) -> PyResult<Option<String>> {
    value.as_ref().map(write).transpose()
}

fn id(text: &str) -> PyResult<Uuid> {
    text.parse().map_err(wrong)
}

fn refused(index: usize, refusal: Refusal) -> PyErr {
    let code = serde_json::to_value(refusal.code).expect("a code is a text");
    Refused::new_err((index, code.as_str().unwrap_or_default().to_owned(), refusal.message))
}

fn command(text: &str) -> PyResult<Command> {
    Command::read(text).map_err(|error| NotUnderstood::new_err(error.0))
}

fn load_known(home: &mut Rows, known: &str) -> PyResult<()> {
    for Known { id, content, refusal } in read::<Vec<Known>>(known)? {
        home.answered.insert(id, Answered { content, refusal });
    }
    Ok(())
}

fn load(mut home: Rows, rows: &str) -> PyResult<Household> {
    for row in read::<Vec<Row>>(rows)? {
        home.load(row);
    }
    Ok(Household(home))
}

#[pymethods]
impl Household {
    #[staticmethod]
    #[pyo3(name = "load")]
    fn load_all(py: Python<'_>, rows: &str, change: i64) -> PyResult<Self> {
        py.detach(|| load(Rows { change, ..Rows::default() }, rows))
    }

    #[getter]
    fn change(&self) -> i64 {
        self.0.change
    }

    fn rows(&self) -> PyResult<String> {
        write(&self.0.rows().collect::<Vec<_>>())
    }

    fn with_rows(&self, py: Python<'_>, rows: &str) -> PyResult<Self> {
        py.detach(|| load(self.0.clone(), rows))
    }

    fn without_history(&self, py: Python<'_>) -> Self {
        py.detach(|| {
            let mut home = self.0.clone();
            home.forget_history();
            Self(home)
        })
    }

    fn apply(
        &self,
        py: Python<'_>,
        commands: &str,
        known: &str,
        user_id: &str,
        now: &str,
    ) -> PyResult<(Self, String)> {
        py.detach(|| {
            let mut home = self.0.clone();
            let sender =
                Sender { user_id: id(user_id)?, device_id: None, now: now.parse().map_err(wrong)? };
            load_known(&mut home, known)?;
            let commands: Vec<Command> = read(commands)?;
            let done = home.apply(&commands, &sender);
            let done = done.map_err(|(index, refusal)| refused(index, refusal))?;
            let done = write(&Applied { repeated: done.repeated, rows: done.rows })?;
            Ok((Self(home), done))
        })
    }

    fn needed(&self, sent: &str) -> PyResult<String> {
        write(&self.0.needed(&command(sent)?))
    }

    fn answer(
        &self,
        py: Python<'_>,
        sent: &str,
        known: &str,
        user_id: &str,
        device_id: &str,
        now: &str,
    ) -> PyResult<(Self, String)> {
        py.detach(|| {
            let mut home = self.0.clone();
            let (user_id, device_id) = (id(user_id)?, Some(id(device_id)?));
            let sender = Sender { user_id, device_id, now: now.parse().map_err(wrong)? };
            load_known(&mut home, known)?;
            let command = command(sent)?;
            let made_at = command.made_before(sender.now);
            let rules::apply::Answer { refusal, is_repeated, rows } =
                home.answer(&command, &sender);
            let answer = write(&Answer { refusal, is_repeated, rows, made_at })?;
            Ok((Self(home), answer))
        })
    }

    fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    fn export_start(&self, py: Python<'_>, about: &str) -> PyResult<String> {
        py.detach(|| Ok(self.0.export_start(read(about)?)))
    }

    fn export_history(&self, py: Python<'_>, rows: &str, is_first: bool) -> PyResult<String> {
        py.detach(|| {
            let event = |row| if let Row::Event(event) = row { Some(event) } else { None };
            let events = read::<Vec<Row>>(rows)?.into_iter().filter_map(event).collect();
            Ok(self.0.export_history(events, is_first))
        })
    }

    fn import_file(
        &self,
        py: Python<'_>,
        file: &str,
        seed: &str,
        user_id: &str,
        now: &str,
    ) -> PyResult<(String, Vec<String>)> {
        py.detach(|| {
            let refuse = |refusal| refused(0, refusal);
            let file = transfer::File::read(file).map_err(refuse)?;
            let now = now.parse().map_err(wrong)?;
            let done = transfer::import(&file, &self.0, id(seed)?, id(user_id)?, now);
            drop(file);
            let mut done = done.map_err(refuse)?;
            let rows = std::mem::take(&mut done.rows);
            let parts = rows.chunks(ROWS).map(|part| write(&part)).collect::<PyResult<_>>()?;
            Ok((write(&done)?, parts))
        })
    }

    fn location(&self, location_id: &str) -> PyResult<Option<String>> {
        maybe(self.0.locations.get(&id(location_id)?))
    }

    /// What the id of a parent product stands for by now.
    fn current_parent(&self, parent_id: &str) -> PyResult<String> {
        Ok(self.0.current(Thing::Parent, id(parent_id)?).to_string())
    }

    fn lot(&self, lot_id: &str) -> PyResult<Option<String>> {
        maybe(self.0.lots.get(&id(lot_id)?))
    }

    fn stock(&self, py: Python<'_>, today: &str) -> PyResult<String> {
        py.detach(|| write(&self.0.stock(today.parse().map_err(wrong)?)))
    }

    fn list_products(&self, py: Python<'_>) -> PyResult<String> {
        py.detach(|| write(&self.0.list_products()))
    }

    fn search_parents(&self, py: Python<'_>, query: &str) -> PyResult<String> {
        py.detach(|| write(&self.0.search_parents(query)))
    }

    fn parent_detail(&self, py: Python<'_>, parent_id: &str) -> PyResult<String> {
        py.detach(|| {
            let found = self.0.parent_detail(id(parent_id)?);
            write(&found.map_err(|refusal| refused(0, refusal))?)
        })
    }

    fn product_ids(&self) -> Vec<String> {
        let products = self.0.products.values().filter(|product| product.deleted_at.is_none());
        products.map(|product| product.id.to_string()).collect()
    }

    fn product(&self, product_id: &str, with_deleted: bool) -> PyResult<Option<String>> {
        let product_id = id(product_id)?;
        maybe(if with_deleted {
            self.0.product_or_deleted(product_id)
        } else {
            self.0.product(product_id)
        })
    }

    fn event(&self, event_id: &str) -> PyResult<Option<String>> {
        maybe(self.0.event(id(event_id)?))
    }

    fn event_result(&self, event_id: &str, replayed: bool) -> PyResult<Option<String>> {
        maybe(self.0.event_result(id(event_id)?, replayed))
    }

    fn list_inbox(&self) -> PyResult<String> {
        write(&self.0.list_inbox())
    }

    fn inbox_item(&self, item_id: &str) -> PyResult<Option<String>> {
        maybe(self.0.inbox_item(id(item_id)?))
    }

    fn look_up(&self, py: Python<'_>, code: &str) -> PyResult<String> {
        py.detach(|| write(&self.0.look_up(code).map_err(|refusal| refused(0, refusal))?))
    }
}

/// What cannot be read at all is a record without any fields.
fn record(product: &str) -> Value {
    serde_json::from_str(product).unwrap_or_default()
}

#[pyfunction]
fn product_info(code: &str, product: &str) -> PyResult<String> {
    write(&openfoodfacts::product_info(code, &record(product)))
}

#[pyfunction]
fn codes_in_file(py: Python<'_>, file: &str) -> PyResult<Vec<String>> {
    let file = py.detach(|| transfer::File::read(file));
    Ok(file.map_err(|refusal| refused(0, refusal))?.codes().into_iter().collect())
}

#[pyfunction]
fn only_known(rows: &str) -> PyResult<String> {
    write(&read::<Vec<Row>>(rows)?)
}

#[pyfunction]
fn picture_url(product: &str) -> Option<String> {
    openfoodfacts::picture_url(&record(product)).map(str::to_owned)
}

#[pymodule]
fn tinkeeper_rules(module: &Bound<'_, PyModule>) -> PyResult<()> {
    module.add_class::<Household>()?;
    module.add("OPEN_FOOD_FACTS_FIELDS", openfoodfacts::FIELDS.to_vec())?;
    module.add("EXPORT_END", transfer::END)?;
    module.add_function(wrap_pyfunction!(product_info, module)?)?;
    module.add_function(wrap_pyfunction!(picture_url, module)?)?;
    module.add_function(wrap_pyfunction!(only_known, module)?)?;
    module.add_function(wrap_pyfunction!(codes_in_file, module)?)?;
    module.add("NotUnderstood", module.py().get_type::<NotUnderstood>())?;
    module.add("Refused", module.py().get_type::<Refused>())
}
