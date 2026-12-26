"""Putting in something by name or barcode, new products, and sorting out unknown scans."""

from collections import Counter
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import date
from typing import Annotated, Any
from uuid import UUID, uuid4, uuid5

from fastapi import APIRouter, Form, Request, Response
from sqlalchemy import Connection

from tinkeeper import admin, presentation, products, stock
from tinkeeper.auth import SignedIn, WebSession
from tinkeeper.barcodes import is_shop_internal, normalise, read_typed
from tinkeeper.db import all_or_nothing
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    BarcodeLookup,
    InboxItem,
    InboxResolve,
    LookupStatus,
    Package,
    PackageShape,
    ParentCreate,
    ParentProducts,
    ParentSummary,
    ParentUpdate,
    Product,
    ProductCreate,
    ProductInfo,
    ProductUpdate,
    SizeUnit,
)
from tinkeeper.routes.changes import explain
from tinkeeper.routes.forms import (
    ParentDraft,
    ProductDraft,
    StockDraft,
    read_count,
    read_date,
    read_location,
    read_weight,
    wrong,
)
from tinkeeper.routes.pages import (
    DONE,
    FROM_THIS_SITE,
    Changed,
    clean_name,
    confirmed,
    go,
    go_changed,
    page,
)

router = APIRouter(include_in_schema=False)

NEW = "new"
"""What is chosen for a new parent product, instead of the id of one."""

WRONG_DIGITS = "This is not a complete barcode. Check the digits."
SHOP_ONLY = "This barcode only means something in one shop. Look for the product by its name."


# Finding what to put in


@router.get("/put-in")
def put_in_page(request: Request, db: Db, session: WebSession, q: str = "") -> Response:
    query = q.strip()
    digits = "".join(query.split())
    if digits.isascii() and digits.isdigit() and len(digits) >= 8:
        return _with_barcode(request, session, query, digits)
    context: dict[str, object] = {"query": query}
    if not query:
        return page(request, "put_in.html", context, session=session)
    try:
        name = clean_name(query)
    except TinkeeperError as error:
        return page(
            request, "put_in.html", context | {"problem": error.message}, error.status, session
        )
    found = {parent.id for parent in stock.search_parents(db, session.household_id, name)}
    entries = stock.list_products(db, session.household_id).parents
    context["found"] = [
        (entry.parent, [_view(product) for product in entry.products])
        for entry in entries
        if entry.parent.id in found
    ]
    context["new_name"] = None if _named(entries, name) else name
    return page(request, "put_in.html", context, session=session)


def _with_barcode(request: Request, session: SignedIn, query: str, digits: str) -> Response:
    try:
        code = read_typed(digits)
    except TinkeeperError as error:
        context: dict[str, object] = {"query": query, "problem": WRONG_DIGITS}
        return page(request, "put_in.html", context, error.status, session)
    if is_shop_internal(code):
        # The field is empty, for the name.
        return page(request, "put_in.html", {"query": "", "problem": SHOP_ONLY}, session=session)
    return go(f"/products/new?code={code}")


def _view(product: Product) -> dict[str, object]:
    return {
        "id": product.id,
        "name": stock.full_name(product),
        "size": product.info.size,
        "count": product.count,
        "drawing": presentation.draw(presentation.one(product)),
    }


def _named(entries: Sequence[ParentProducts], name: str) -> ParentSummary | None:
    key = name.casefold()
    return next((e.parent for e in entries if e.parent.name.casefold() == key), None)


# New products


# Both have an ``of``, which is not used here.
class ProductForm(ProductDraft, ParentDraft, StockDraft):  # pyright: ignore[reportIncompatibleMethodOverride]
    """What something is, with a parent product that can be new, and what goes into the stock."""

    # Made with the form, so that sending it again does not store it twice.
    id: UUID
    parent_id: UUID
    product_id: UUID
    into: str = ""
    """``NEW``, or the id of a parent product. In the inbox also that of an existing product."""
    code: str = ""
    items_per_scan: str = ""
    found: bool = False
    """The form was filled with what is known about the barcode."""
    without_stock: bool = False

    def new_parent(self) -> ParentCreate:
        """It gets the name of the product if it has none of its own."""
        name = self.parent_name.strip() or self.name.strip()
        if not name:
            raise wrong("Give the product or its parent product a name.")
        return self.model_copy(update={"parent_name": name}).create(self.parent_id)


def _start(lookup: BarcodeLookup | None, **values: Any) -> ProductForm:
    """A form with what was looked up."""
    info = lookup.info if lookup else None
    suggested = lookup.suggested_parent if lookup else None
    start: dict[str, Any] = {
        "id": uuid4(),
        "parent_id": uuid4(),
        "product_id": uuid4(),
        "into": str(suggested.id) if suggested else "",
        "items_per_scan": str(lookup.items_per_scan) if lookup else "",
        "found": info is not None,
        "count": "1",
        # Such as eggs, which nobody takes out by the box.
        "asks_for_amount": info is not None
        and info.size is not None
        and info.size.unit == SizeUnit.PIECES,
    }
    return ProductForm(**ProductDraft.of(info).model_dump(), **start | values)


@dataclass(frozen=True)
class Checked:
    """Everything in a form, checked."""

    parent: ParentSummary | ParentCreate
    product: Product | ProductCreate
    barcode: Barcode | None
    stock: StockDraft
    sent_before: bool


def _check(db: Connection, household_id: UUID, form: ProductForm, code: str) -> Checked:
    entries = stock.list_products(db, household_id).parents
    parent, product = _chosen(entries, form)
    location_id = (
        read_location(form.location_id) if form.location_id else parent.default_location_id
    )
    places = {place.id for place in admin.list_locations(db, household_id)}
    if not places.issuperset({location_id, parent.default_location_id}):
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This location does not exist")

    barcode = None
    if code:
        items = read_count(form.items_per_scan, "the items per barcode")
        barcode = Barcode(code=code, items_per_scan=items)
    known = products.stored_info(db, [code]).get(code) if form.found else None
    edits = form.changes(ProductDraft.of(known)).edits
    # The field for the weight is only there if the parent product asks for it.
    weighs = parent.asks_for_weight and (product is None or product.info.size is None)
    if weighs and product is None and form.size.strip() and form.weight.strip():
        raise wrong("Enter the size or the weight, not both. All items with a size are the same.")
    into_stock = StockDraft(
        location_id=str(location_id),
        expires_on=form.expires_on,
        weight=form.weight if weighs else "",
        count=form.count,
    )
    read_date(into_stock.expires_on)
    read_weight(into_stock.weight)

    if isinstance(parent, ParentCreate):
        same = _named(entries, parent.name)
        if same and same.id != parent.id:
            raise TinkeeperError(ErrorCode.NAME_TAKEN, f"“{same.name}” exists already")
    if code:
        owner = _owner(db, household_id, code)
        if owner and owner.id != (product.id if product else form.product_id):
            raise TinkeeperError(ErrorCode.BARCODE_TAKEN, "Another product has this barcode")
    new = ProductCreate(id=form.product_id, parent_id=parent.id, barcode=barcode, edits=edits)
    sent_before = stock.find_change(db, household_id, form.id) is not None or any(
        stored.id == form.product_id for entry in entries for stored in entry.products
    )
    return Checked(parent, product or new, barcode, into_stock, sent_before)


def _chosen(
    entries: Sequence[ParentProducts], form: ProductForm
) -> tuple[ParentSummary | ParentCreate, Product | None]:
    if form.into == NEW:
        return form.new_parent(), None
    try:
        chosen = UUID(form.into)
    except ValueError:
        raise wrong("Choose what it is.") from None
    for entry in entries:
        if entry.parent.id == chosen:
            return entry.parent, None
        for product in entry.products:
            if product.id == chosen:
                return entry.parent, product
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This product does not exist")


def _owner(db: Connection, household_id: UUID, code: str) -> Product | None:
    known = products.look_up_here(db, household_id, code)
    return known.product if known else None


def _store(db: Connection, household_id: UUID, form: ProductForm, checked: Checked) -> Product:
    """The parent product, the product and its barcode. In one transaction with what goes into
    the stock, so if a part of it is there, the form was sent before. Then nothing may differ."""
    new_parent = checked.parent if isinstance(checked.parent, ParentCreate) else None
    if checked.sent_before:
        (product,) = products.get_products(db, household_id, [checked.product.id])
        parent = stock.get_parent(db, household_id, product.parent.id).parent
        if (
            (new_parent and _settings(parent) != _settings(new_parent))
            or _still_to_change(form, checked, product)
            or (checked.barcode and checked.barcode not in product.barcodes)
        ):
            raise TinkeeperError(ErrorCode.ID_REUSED, "This form was sent before")
        return product

    if new_parent:
        stock.create_parent(db, household_id, new_parent)
    if isinstance(checked.product, Product):
        product = checked.product
    else:
        product = products.create_product(db, household_id, checked.product)
        if changes := _still_to_change(form, checked, product):
            product = products.update_product(db, household_id, product.id, changes)
    if checked.barcode and checked.barcode not in product.barcodes:
        product = products.add_barcode(db, household_id, product.id, checked.barcode)
    return product


def _settings(parent: ParentSummary | ParentCreate) -> ParentUpdate:
    return ParentUpdate(**parent.model_dump(include=set(ParentUpdate.model_fields)))


def _still_to_change(form: ProductForm, checked: Checked, product: Product) -> ProductUpdate | None:
    """Fields that were emptied, which cannot be said when it is created, and corrections."""
    if isinstance(checked.product, Product):
        return None
    now = ProductDraft.of(product.info)
    changes = form.changes(now, product.looked_up, product.edited_fields)
    edits = {
        field: value
        for field, value in changes.edits
        if value is not None and value != getattr(product.info, field)
    }
    # Something may have been found out about the barcode that the form did not show.
    clear = [field for field in changes.clear if form.found or field in product.edited_fields]
    parent_id = None if product.parent.id == checked.parent.id else checked.parent.id
    if not (edits or clear or changes.reset or parent_id):
        return None
    return ProductUpdate(
        parent_id=parent_id, edits=ProductInfo(**edits), clear=clear, reset=changes.reset
    )


def _corrected(
    db: Connection, household_id: UUID, form: ProductForm, error: TinkeeperError
) -> tuple[ProductForm, str]:
    """The form to show after it was refused, and what to say."""
    message = explain(error)
    if error.code == ErrorCode.ID_REUSED:
        ids = {"id": uuid4(), "parent_id": uuid4(), "product_id": uuid4()}
        return form.model_copy(update=ids), message
    if error.code == ErrorCode.NAME_TAKEN:
        entries = stock.list_products(db, household_id).parents
        if same := _named(entries, clean_name(form.parent_name.strip() or form.name)):
            message = (
                f"“{same.name}” exists already and is now chosen. Send the form again to use it."
            )
            return form.model_copy(update={"into": str(same.id)}), message
    return form, message


@router.get("/products/new")
def new_product_page(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebSession,
    name: str = "",
    code: str = "",
    parent: UUID | None = None,
) -> Response:
    """``name`` is one for the parent product, as somebody looked for."""
    if parent is not None:
        stock.get_parent(db, session.household_id, parent)
    lookup = error = None
    if code.strip():
        try:
            lookup = products.look_up(db, session.household_id, settings, read_typed(code))
        except TinkeeperError as invalid:
            error = TinkeeperError(invalid.code, WRONG_DIGITS)
    if lookup and lookup.product:
        return go(f"/products/{lookup.product.id}/add?count={lookup.items_per_scan}")
    if lookup and lookup.status == LookupStatus.SHOP_INTERNAL:
        lookup, error = None, wrong(SHOP_ONLY)
    form = _start(lookup, parent_name=name, code=lookup.code if lookup else "")
    if parent is not None:
        form.into = str(parent)
    elif not form.into and name:
        form.into = NEW
    return _new_product_page(request, db, session, form, lookup, code_error=error)


@router.post("/products/new", dependencies=FROM_THIS_SITE)
def create_product(
    request: Request, db: Db, session: WebSession, form: Annotated[ProductForm, Form()]
) -> Response:
    try:
        code = normalise(form.code) if form.code else ""
        if is_shop_internal(code):
            raise wrong(SHOP_ONLY)
        with all_or_nothing(db):
            checked = _check(db, session.household_id, form, code)
            product = _store(db, session.household_id, form, checked)
            if not form.without_stock:
                event = checked.stock.add(form.id, product.id)
                stock.record_event(db, session.household_id, session.user, event)
    except TinkeeperError as error:
        return _new_product_page(request, db, session, form, error=error)
    if form.without_stock:
        return go(f"/parents/{product.parent.id}", "product-created")
    return go_changed(f"/parents/{product.parent.id}", form.id)


def _new_product_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    form: ProductForm,
    lookup: BarcodeLookup | None = None,
    *,
    error: TinkeeperError | None = None,
    code_error: TinkeeperError | None = None,
) -> Response:
    """``code_error`` is about a barcode to look up, which has a form of its own."""
    problem = None
    if error:
        form, problem = _corrected(db, session.household_id, form, error)
    context = _form_context(db, session, form, lookup) | {
        "problem": problem,
        "code_problem": code_error.message if code_error else None,
        # Not with a form that was filled in, which would be lost.
        "asks_for_code": error is None and not form.code,
    }
    if error and error.code == ErrorCode.BARCODE_TAKEN:
        known = products.look_up_here(db, session.household_id, normalise(form.code))
        if known and known.product:
            context["taken_by"] = (known, stock.full_name(known.product))
    failed = error or code_error
    return page(request, "new_product.html", context, failed.status if failed else 200, session)


def _form_context(
    db: Connection, session: SignedIn, form: ProductForm, lookup: BarcodeLookup | None
) -> dict[str, object]:
    locations = admin.list_locations(db, session.household_id)
    entries = stock.list_products(db, session.household_id).parents
    if not form.into and not entries:
        form.into = NEW
    if not form.default_location_id and locations:
        # The first one, as in the apps
        form.default_location_id = form.location_id or str(locations[0].id)
    return {
        "form": form,
        "entries": entries,
        "locations": locations,
        "choices": presentation.shape_choices(form.product_id, form.chosen_look()),
        "status": lookup.status if lookup else None,
        "suggested": lookup.suggested_parent if lookup else None,
        "full_name": stock.full_name,
    }


# The inbox


@dataclass(frozen=True)
class Scanned:
    """All that is waiting with the same barcode, which is sorted out together, as in the app."""

    items: list[InboxItem]
    """Oldest first, at least one."""

    @property
    def first(self) -> InboxItem:
        return self.items[0]

    @property
    def scans(self) -> int:
        return sum(item.scans for item in self.items)

    @property
    def people(self) -> str:
        return ", ".join(dict.fromkeys(item.user_name for item in self.items))

    @property
    def location_id(self) -> UUID | None:
        """Where it is put. The first that somebody chose, as they are the same product."""
        return next((item.location_id for item in self.items if item.location_id), None)

    @property
    def dates(self) -> dict[date | None, int]:
        """How often it was scanned with each expiry date, those without one last."""
        scans: Counter[date | None] = Counter()
        for item in self.items:
            scans[item.expires_on] += item.scans
        return dict(sorted(scans.items(), key=lambda entry: entry[0] or date.max))


class SortForm(ProductForm):
    items: list[UUID] = []
    """What the form was shown for. What was scanned since has to wait."""
    as_scanned: bool = False
    """Everything keeps the expiry date it was scanned with."""

    def resolve(self, item: InboxItem, product: Product, into: StockDraft) -> InboxResolve:
        is_first = item.id == self.items[0]
        expires_on = item.expires_on if self.as_scanned else read_date(into.expires_on)
        return InboxResolve(
            # One for each, but always the same ones, for when the form is sent again.
            event_id=self.id if is_first else uuid5(self.id, str(item.id)),
            product_id=product.id,
            location_id=read_location(into.location_id),
            expires_on=expires_on,
            weight=read_weight(into.weight),
        )


@router.get("/inbox")
def inbox_page(
    request: Request, db: Db, session: WebSession, changed: Changed, done: str = ""
) -> Response:
    return _inbox_page(request, db, session, changed=changed, done=DONE.get(done))


def _inbox_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    problem: TinkeeperError | None = None,
    changed: Sequence[UUID] = (),
    done: str | None = None,
) -> Response:
    context: dict[str, object] = {
        "entries": [
            (scanned, _drawing(scanned.first, _owner(db, session.household_id, code)))
            for code, scanned in _waiting(db, session.household_id).items()
        ],
        "names": {place.id: place.name for place in admin.list_locations(db, session.household_id)},
        "changed": confirmed(db, session.household_id, changed),
        "done": done,
        "problem": explain(problem) if problem else None,
    }
    return page(request, "inbox.html", context, problem.status if problem else 200, session)


def _drawing(item: InboxItem, known: Product | None) -> presentation.Drawing:
    """``known`` is the product that has got the barcode since it was scanned."""
    if known:
        return presentation.draw(presentation.one(known))
    shape = (item.info and item.info.shape) or PackageShape.OTHER
    return presentation.draw(Package(product_id=item.id, shape=shape, count=1))


def _waiting(db: Connection, household_id: UUID) -> dict[str, Scanned]:
    """By barcode, in the order in which they were first scanned."""
    result: dict[str, Scanned] = {}
    for item in stock.list_inbox(db, household_id):
        result.setdefault(item.code, Scanned([])).items.append(item)
    return result


def _waiting_with(db: Connection, household_id: UUID, item: InboxItem) -> Scanned | None:
    """Unless the item itself is not waiting any more."""
    scanned = _waiting(db, household_id).get(item.code)
    return scanned if scanned and item.id in {other.id for other in scanned.items} else None


def _still_waiting(db: Connection, household_id: UUID, items: list[InboxItem]) -> list[InboxItem]:
    waiting = {item.id for item in stock.list_inbox(db, household_id)}
    return [item for item in items if item.id in waiting]


def _sent(db: Connection, household_id: UUID, item_id: UUID, sent: list[UUID]) -> list[InboxItem]:
    """The items a form is about, also those that are not waiting any more."""
    first = stock.get_inbox_item(db, household_id, item_id)
    others = [stock.get_inbox_item(db, household_id, other) for other in dict.fromkeys(sent)]
    if any(other.code != first.code for other in others):
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This scan does not exist")
    return others or [first]


def _sorted_out() -> TinkeeperError:
    return TinkeeperError(ErrorCode.ALREADY_RESOLVED, "This scan is not waiting any more.")


@router.get("/inbox/{item_id}")
def sort_page(
    request: Request, db: Db, settings: AppSettings, session: WebSession, item_id: UUID
) -> Response:
    item = stock.get_inbox_item(db, session.household_id, item_id)
    scanned = _waiting_with(db, session.household_id, item)
    if not scanned:
        return _inbox_page(request, db, session, _sorted_out())
    lookup = products.look_up(db, session.household_id, settings, item.code)
    form = SortForm(
        **_start(lookup, location_id=str(scanned.location_id or "")).model_dump(),
        as_scanned=True,
    )
    return _sort_page(request, db, session, scanned, form, lookup)


@router.post("/inbox/{item_id}", dependencies=FROM_THIS_SITE)
def sort_out(
    request: Request,
    db: Db,
    session: WebSession,
    item_id: UUID,
    form: Annotated[SortForm, Form()],
) -> Response:
    household_id = session.household_id
    items = _sent(db, household_id, item_id, form.items)
    code = items[0].code
    form.items = [item.id for item in items]
    try:
        with all_or_nothing(db):
            checked = _check(db, household_id, form, code)
            if not checked.sent_before and _still_waiting(db, household_id, items) != items:
                raise TinkeeperError(
                    ErrorCode.ALREADY_RESOLVED,
                    "Some of these scans are not waiting any more. This is what is left.",
                )
            product = _store(db, household_id, form, checked)
            resolved = [form.resolve(item, product, checked.stock) for item in items]
            for item, resolve in zip(items, resolved, strict=True):
                stock.resolve_inbox_item(db, household_id, session.user, item.id, resolve)
    except TinkeeperError as error:
        if left := _still_waiting(db, household_id, items):
            return _sort_page(request, db, session, Scanned(left), form, error=error)
        if error.code == ErrorCode.ALREADY_RESOLVED:
            error = _sorted_out()
        return _inbox_page(request, db, session, error)
    others = stock.list_inbox(db, household_id)
    path = "/inbox" if others else f"/parents/{product.parent.id}"
    return go_changed(path, *(resolve.event_id for resolve in resolved))


def _sort_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    scanned: Scanned,
    form: SortForm,
    lookup: BarcodeLookup | None = None,
    error: TinkeeperError | None = None,
) -> Response:
    """If a product has the barcode by now, it can only be that one."""
    problem = None
    if error:
        corrected, problem = _corrected(db, session.household_id, form, error)
        form = form.model_copy(update=corrected.model_dump())
    if form.as_scanned and len(scanned.dates) == 1:
        # There is only a field for it.
        form = form.model_copy(update={"expires_on": str(scanned.first.expires_on or "")})
    code = scanned.first.code
    known = products.look_up_here(db, session.household_id, code)
    owner = known.product if known else None
    if known and owner and form.into != str(owner.id):
        choice = {"into": str(owner.id), "items_per_scan": str(known.items_per_scan)}
        form = form.model_copy(update=choice)
        if error:
            problem = (
                "A product has this barcode by now. Send the form again to put these items in."
            )
    context = _form_context(db, session, form, lookup) | {
        "scanned": scanned,
        "known": owner,
        "asks_for_weight": owner is not None
        and owner.info.size is None
        and stock.get_parent(db, session.household_id, owner.parent.id).parent.asks_for_weight,
        "problem": problem,
    }
    return page(request, "sort_out.html", context, error.status if error else 200, session)


@router.get("/inbox/{item_id}/discard")
def discard_page(request: Request, db: Db, session: WebSession, item_id: UUID) -> Response:
    item = stock.get_inbox_item(db, session.household_id, item_id)
    scanned = _waiting_with(db, session.household_id, item)
    if not scanned:
        return _inbox_page(request, db, session, _sorted_out())
    return page(request, "discard_scan.html", {"scanned": scanned}, session=session)


@router.post("/inbox/{item_id}/discard", dependencies=FROM_THIS_SITE)
def discard(
    request: Request,
    db: Db,
    session: WebSession,
    item_id: UUID,
    items: Annotated[list[UUID], Form(default_factory=list)],
) -> Response:
    discarded = _sent(db, session.household_id, item_id, items)
    try:
        with all_or_nothing(db):
            for item in discarded:
                stock.discard_inbox_item(db, session.household_id, item.id)
    except TinkeeperError as error:
        return _inbox_page(request, db, session, error)
    is_one = sum(item.scans for item in discarded) == 1
    return go("/inbox", "scan-discarded" if is_one else "scans-discarded")
