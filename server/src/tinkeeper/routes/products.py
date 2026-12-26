"""Editing, merging and deleting products and parent products on the web."""

from typing import Annotated
from urllib.parse import urlencode
from uuid import UUID

from fastapi import APIRouter, Depends, Form, Request, Response
from fastapi.exceptions import RequestValidationError
from pydantic import ValidationError
from sqlalchemy import Connection

from tinkeeper import admin, presentation, products, stock
from tinkeeper.auth import SignedIn, WebSession
from tinkeeper.barcodes import read_typed
from tinkeeper.db import all_or_nothing
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    ParentCreate,
    ParentMerge,
    ParentProducts,
    Product,
    ProductField,
)
from tinkeeper.routes.forms import Draft, ParentDraft, ProductDraft, read_count, read_seen, wrong
from tinkeeper.routes.pages import DONE, FROM_THIS_SITE, clean_name, go, page

router = APIRouter(include_in_schema=False)

NEW_PARENT = "new"
"""What is chosen instead of the id of a parent product."""

SELECTIONS: tuple[str, ...] = ("/products/delete", "/products/delete/confirmed")
"""These forms have a field or two for each entry, more than other requests may hold."""

MOST_AT_ONCE = 2000
"""How many can be deleted together."""

SELECTION_LIMIT = 128_000
"""In bytes. An entry takes up to 62 when it is confirmed: its id and a number of products."""


def explain(error: TinkeeperError) -> str:
    """What to say in a form that can be sent again. What does not exist has no form."""
    match error.code:
        case ErrorCode.NOT_FOUND:
            raise error
        case ErrorCode.STILL_IN_STOCK:
            return "There is still something of it at home. Take it out first."
        case ErrorCode.PRODUCTS_CHANGED:
            return "It has other products by now. Look at them first."
        case _:
            return error.message


def _read_parent(typed: str) -> UUID:
    try:
        return UUID(typed)
    except ValueError:
        raise wrong("Choose a parent product.") from None


# All products


@router.get("/products")
def products_page(
    request: Request,
    db: Db,
    session: WebSession,
    q: str = "",
    unused: bool = False,
    all: bool = False,
    done: str = "",
) -> Response:
    """``all`` selects everything that is shown, which works without a script."""
    view = View(q=q, unused=unused)
    return _products_page(request, db, session, view, select_all=all, done=DONE.get(done))


class View(Draft):
    """What the table shows."""

    q: str = ""
    unused: bool = False

    def address(self, **more: str) -> str:
        values = {"q": self.q.strip(), "unused": "true" if self.unused else ""} | more
        query = urlencode({key: value for key, value in values.items() if value})
        return f"/products?{query}" if query else "/products"


class Selection(View):
    parent: list[UUID] = []
    product: list[UUID] = []
    product_count: list[int] = []
    """For each parent product, how many products the page said would go with it."""


async def _read_selection(request: Request) -> Selection:
    """FastAPI reads forms of up to 1000 fields only."""
    async with request.form(max_fields=2 * MOST_AT_ONCE + 1000) as form:
        lists = {key: form.getlist(key) for key in ("parent", "product", "product_count")}
        try:
            return Selection.model_validate(
                {"q": form.get("q", ""), "unused": form.get("unused", False), **lists}
            )
        except ValidationError as error:
            raise RequestValidationError(error.errors()) from None


SentSelection = Annotated[Selection, Depends(_read_selection)]


def _is_unused(entry: ParentProducts) -> bool:
    return entry.parent.count == 0 and entry.parent.minimum is None


def _products_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    view: View,
    *,
    select_all: bool = False,
    selected: set[UUID] | None = None,
    problem: str | None = None,
    stayed: list[tuple[str, str]] | None = None,
    done: str | None = None,
    status_code: int = 200,
) -> Response:
    """``stayed`` is what could not be deleted, by name, and why."""
    entries = stock.list_products(db, session.household_id).parents
    query = view.q.strip()
    if query:
        found = stock.search_parents(db, session.household_id, query)
        wanted = {parent.id for parent in found}
        entries = [entry for entry in entries if entry.parent.id in wanted]
    unused = [entry for entry in entries if _is_unused(entry)]
    context: dict[str, object] = {
        "entries": unused if view.unused else entries,
        "names": {place.id: place.name for place in admin.list_locations(db, session.household_id)},
        "query": query,
        "unused": view.unused,
        "unused_count": len(unused),
        "everything": View(q=view.q).address(),
        "only_unused": View(q=view.q, unused=True).address(),
        "without_search": View(unused=view.unused).address(),
        "deselected": view.address(),
        "all_selected": view.address(all="true"),
        "select_all": select_all,
        "selected": selected or set(),
        "problem": problem,
        "stayed": stayed or [],
        "done": done,
    }
    return page(request, "products.html", context, status_code, session)


@router.post("/products/delete", dependencies=FROM_THIS_SITE)
def ask_to_delete(
    request: Request, db: Db, session: WebSession, selection: SentSelection
) -> Response:
    """Changes nothing. It is sent as a form, because an address could get too long."""
    if not selection.parent and not selection.product:
        problem = wrong("Select what to delete first.")
        return _products_page(
            request, db, session, selection, problem=problem.message, status_code=problem.status
        )
    if len(selection.parent) + len(selection.product) > MOST_AT_ONCE:
        problem = wrong(f"Select up to {MOST_AT_ONCE} at once.")
        return _products_page(
            request, db, session, selection, problem=problem.message, status_code=problem.status
        )
    entries = stock.list_products(db, session.household_id).parents
    there = {entry.parent.id for entry in entries}
    there |= {product.id for entry in entries for product in entry.products}
    if not there.issuperset([*selection.parent, *selection.product]):
        message = "Something that was selected does not exist any more. Select it again."
        raise TinkeeperError(ErrorCode.NOT_FOUND, message)

    parents = [entry for entry in entries if entry.parent.id in selection.parent]
    # Those of the parent products are deleted with them.
    single = [
        product
        for entry in entries
        if entry.parent.id not in selection.parent
        for product in entry.products
        if product.id in selection.product
    ]
    counts = [(entry.parent.name, entry.parent.count) for entry in parents]
    counts += [(stock.full_name(product), product.count) for product in single]
    context: dict[str, object] = {
        "parents": [entry for entry in parents if not entry.parent.count],
        "products": [_named(product) for product in single if not product.count],
        "at_home": [(name, count) for name, count in counts if count],
        "full_name": stock.full_name,
        "view": selection,
        "back": selection.address(),
    }
    return page(request, "delete_products.html", context, session=session)


@router.post("/products/delete/confirmed", dependencies=FROM_THIS_SITE)
def delete_several(
    request: Request, db: Db, session: WebSession, selection: SentSelection
) -> Response:
    """Each on its own, so that one that cannot be deleted does not keep the others."""
    if len(selection.parent) != len(selection.product_count):
        raise wrong("This form is not complete.")
    failed: dict[UUID, TinkeeperError] = {}
    for parent_id, count in zip(selection.parent, selection.product_count, strict=True):
        try:
            stock.delete_parent(db, session.household_id, parent_id, count)
        except TinkeeperError as error:
            failed[parent_id] = error
    for product_id in selection.product:
        try:
            products.delete_product(db, session.household_id, product_id)
        except TinkeeperError as error:
            failed[product_id] = error
    if not failed:
        return go(selection.address(done="products-deleted"))

    chosen = len(selection.parent) + len(selection.product)
    if len(failed) == chosen and all(e.code == ErrorCode.NOT_FOUND for e in failed.values()):
        raise next(iter(failed.values()))
    names: dict[UUID, str] = {}
    for entry in stock.list_products(db, session.household_id).parents:
        names[entry.parent.id] = entry.parent.name
        names |= {product.id: stock.full_name(product) for product in entry.products}
    stayed = [
        # Such as a parent product that was merged into another one in the meantime.
        (names[i], explain(error)) if i in names else ("One of them", "It does not exist any more.")
        for i, error in failed.items()
    ]
    return _products_page(
        request, db, session, selection, selected=set(failed), stayed=stayed, status_code=409
    )


def _named(product: Product) -> dict[str, object]:
    return {
        "id": product.id,
        "name": stock.full_name(product),
        "size": product.info.size,
        "parent": product.parent,
    }


# Parent products


class ParentEdit(ParentDraft):
    seen: str = ""
    """See ``read_seen``."""


@router.get("/parents/{parent_id}/edit")
def edit_parent_page(request: Request, db: Db, session: WebSession, parent_id: UUID) -> Response:
    return _edit_parent_page(request, db, session, parent_id)


@router.post("/parents/{parent_id}/edit", dependencies=FROM_THIS_SITE)
def edit_parent(
    request: Request,
    db: Db,
    session: WebSession,
    parent_id: UUID,
    draft: Annotated[ParentEdit, Form()],
) -> Response:
    try:
        with all_or_nothing(db):
            parent = stock.get_parent(db, session.household_id, parent_id).parent
            seen = read_seen(ParentDraft, draft.seen, ParentDraft.of(parent))
            changes = draft.changed(seen, parent)
            stock.update_parent(db, session.household_id, parent_id, changes)
    except TinkeeperError as error:
        return _edit_parent_page(request, db, session, parent_id, draft, error)
    return go(f"/parents/{parent_id}", "parent-changed")


def _edit_parent_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    parent_id: UUID,
    draft: ParentEdit | None = None,
    error: TinkeeperError | None = None,
) -> Response:
    parent = stock.get_parent(db, session.household_id, parent_id).parent
    now = ParentDraft.of(parent)
    context: dict[str, object] = {
        "parent": parent,
        "draft": draft or now,
        "seen": (draft and draft.seen) or now.model_dump_json(),
        "locations": admin.list_locations(db, session.household_id),
        "problem": explain(error) if error else None,
    }
    return page(request, "edit_parent.html", context, error.status if error else 200, session)


@router.get("/parents/{parent_id}/merge")
def merge_page(
    request: Request, db: Db, session: WebSession, parent_id: UUID, into: str | None = None
) -> Response:
    """First to choose the other parent product, then to confirm it."""
    if into is None:
        return _choose_other(request, db, session, parent_id)
    try:
        into_id = _read_parent(into)
        if into_id == parent_id:
            raise wrong("Choose another parent product.")
    except TinkeeperError as error:
        return _choose_other(request, db, session, parent_id, error)
    detail = stock.get_parent(db, session.household_id, parent_id)
    context: dict[str, object] = {
        "parent": detail.parent,
        "products": [_named(product) for product in detail.products],
        "nameless": any(product.info.name is None for product in detail.products),
        "into": stock.get_parent(db, session.household_id, into_id).parent,
    }
    return page(request, "merge.html", context, session=session)


@router.post("/parents/{parent_id}/merge", dependencies=FROM_THIS_SITE)
def merge(
    request: Request,
    db: Db,
    session: WebSession,
    parent_id: UUID,
    into: Annotated[str, Form()] = "",
) -> Response:
    try:
        into_id = _read_parent(into)
        stock.merge_parent(db, session.household_id, parent_id, ParentMerge(into_id=into_id))
    except TinkeeperError as error:
        return _choose_other(request, db, session, parent_id, error)
    return go(f"/parents/{into_id}", "parents-merged")


def _choose_other(
    request: Request,
    db: Connection,
    session: SignedIn,
    parent_id: UUID,
    error: TinkeeperError | None = None,
) -> Response:
    problem = explain(error) if error else None
    everything = stock.search_parents(db, session.household_id, "")
    context: dict[str, object] = {
        "parent": stock.get_parent(db, session.household_id, parent_id).parent,
        "others": [parent for parent in everything if parent.id != parent_id],
        "problem": problem,
    }
    return page(request, "merge.html", context, error.status if error else 200, session)


@router.get("/parents/{parent_id}/delete")
def delete_parent_page(request: Request, db: Db, session: WebSession, parent_id: UUID) -> Response:
    return _delete_parent_page(request, db, session, parent_id)


@router.post("/parents/{parent_id}/delete", dependencies=FROM_THIS_SITE)
def delete_parent(
    request: Request,
    db: Db,
    session: WebSession,
    parent_id: UUID,
    product_count: Annotated[int, Form()],
) -> Response:
    try:
        stock.delete_parent(db, session.household_id, parent_id, product_count)
    except TinkeeperError as error:
        return _delete_parent_page(request, db, session, parent_id, error)
    return go("/products", "parent-deleted")


def _delete_parent_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    parent_id: UUID,
    error: TinkeeperError | None = None,
) -> Response:
    problem = explain(error) if error else None
    detail = stock.get_parent(db, session.household_id, parent_id)
    context: dict[str, object] = {
        "parent": detail.parent,
        "products": [_named(product) for product in detail.products],
        "problem": problem,
    }
    return page(request, "delete_parent.html", context, error.status if error else 200, session)


# Products


class ProductEdit(ProductDraft):
    """A product's details, and the parent product it is part of."""

    parent: str = ""
    """An id or ``NEW_PARENT``."""
    new_parent_name: str = ""
    new_parent_id: UUID | None = None
    """Made with the form, so that sending it again does not create a second one."""
    seen: str = ""
    """See ``read_seen``. The parent product is ``seen_parent``."""
    seen_parent: str = ""


class BarcodeDraft(Draft):
    code: str = ""
    items_per_scan: str = ""
    is_new: bool = False

    def barcode(self) -> Barcode:
        items = read_count(self.items_per_scan)
        return Barcode(code=read_typed(self.code), items_per_scan=items)


@router.get("/products/{product_id}/edit")
def edit_product_page(
    request: Request, db: Db, session: WebSession, product_id: UUID, done: str = ""
) -> Response:
    return _edit_product_page(request, db, session, product_id, done=DONE.get(done))


@router.post("/products/{product_id}/edit", dependencies=FROM_THIS_SITE)
def edit_product(
    request: Request,
    db: Db,
    session: WebSession,
    product_id: UUID,
    draft: Annotated[ProductEdit, Form()],
) -> Response:
    try:
        with all_or_nothing(db):
            (product,) = products.get_products(db, session.household_id, [product_id])
            seen = read_seen(ProductDraft, draft.seen, ProductDraft.of(product.info))
            changes = draft.changes(seen, product.looked_up, product.edited_fields)
            if draft.parent == NEW_PARENT:
                changes.parent_id = _create_parent(db, session, product, draft)
            elif not draft.parent or draft.parent != draft.seen_parent:
                changes.parent_id = _read_parent(draft.parent)
            updated = products.update_product(db, session.household_id, product_id, changes)
    except TinkeeperError as error:
        return _edit_product_page(request, db, session, product_id, draft, error)
    return go(f"/parents/{updated.parent.id}", "product-changed")


def _create_parent(db: Connection, session: SignedIn, product: Product, draft: ProductEdit) -> UUID:
    """With the settings of the present one, but not its minimum."""
    if draft.new_parent_id is None:
        raise wrong("This form is not complete.")
    present = stock.get_parent(db, session.household_id, product.parent.id).parent
    new = ParentCreate(
        id=draft.new_parent_id,
        name=clean_name(draft.new_parent_name),
        default_location_id=present.default_location_id,
        asks_for_expiry=present.asks_for_expiry,
        asks_for_weight=present.asks_for_weight,
        asks_for_amount=present.asks_for_amount,
    )
    created = stock.create_parent(db, session.household_id, new)
    if created.name != new.name:
        # The browser went back to a form that was sent before.
        message = "This form was sent before. Check the parent product, and send it again."
        raise TinkeeperError(ErrorCode.ID_REUSED, message)
    return created.id


@router.post("/products/{product_id}/barcodes", dependencies=FROM_THIS_SITE)
def save_barcode(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebSession,
    product_id: UUID,
    draft: Annotated[BarcodeDraft, Form()],
) -> Response:
    try:
        barcode = draft.barcode()
        (product,) = products.get_products(db, session.household_id, [product_id])
        # Only a different number, as sending the form twice does no harm.
        if draft.is_new and any(
            known.code == barcode.code and known != barcode for known in product.barcodes
        ):
            raise wrong("This product has this barcode already. Change its items above.")
        products.add_barcode(db, session.household_id, product_id, barcode)
    except TinkeeperError as error:
        return _edit_product_page(
            request, db, session, product_id, barcode=draft, barcode_error=error
        )
    done = "barcode-saved"
    # Also if it was there already, as Open Food Facts may not have answered the first time.
    if draft.is_new and not products.update_record(
        db, session.household_id, settings, barcode.code
    ):
        done = "barcode-not-looked-up"
    return go(f"/products/{product_id}/edit", done)


@router.get("/products/{product_id}/barcodes/{code}/remove")
def remove_barcode_page(
    request: Request, db: Db, session: WebSession, product_id: UUID, code: str
) -> Response:
    (product,) = products.get_products(db, session.household_id, [product_id])
    codes = [known.code for known in product.barcodes]
    if code not in codes:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This product does not have this barcode")
    context: dict[str, object] = {
        "product": product,
        "name": stock.full_name(product),
        "code": code,
        "lost": _from_source(product) if code == codes[0] else [],
        "next": codes[1] if len(codes) > 1 else None,
    }
    return page(request, "remove_barcode.html", context, session=session)


@router.post("/products/{product_id}/barcodes/{code}/remove", dependencies=FROM_THIS_SITE)
def remove_barcode(db: Db, session: WebSession, product_id: UUID, code: str) -> Response:
    products.remove_barcode(db, session.household_id, product_id, code)
    return go(f"/products/{product_id}/edit", "barcode-removed")


def _from_source(product: Product) -> list[str]:
    """What the product only has from Open Food Facts, which goes by its first barcode."""
    source = product.looked_up
    shown = (ProductField.NAME, ProductField.BRAND, ProductField.SIZE, ProductField.SHAPE)
    return [
        field.value
        for field in shown
        if source and getattr(source, field) is not None and field not in product.edited_fields
    ]


def _edit_product_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    product_id: UUID,
    draft: ProductEdit | None = None,
    error: TinkeeperError | None = None,
    barcode: BarcodeDraft | None = None,
    barcode_error: TinkeeperError | None = None,
    done: str | None = None,
) -> Response:
    problem = explain(error) if error else None
    barcode_problem = explain(barcode_error) if barcode_error else None
    (product,) = products.get_products(db, session.household_id, [product_id])
    if draft is None:
        draft = ProductEdit.of(product.info)
        draft.parent = draft.seen_parent = str(product.parent.id)
        draft.seen = ProductDraft.of(product.info).model_dump_json()
    context: dict[str, object] = {
        "product": product,
        "name": stock.full_name(product),
        "draft": draft,
        "problem": problem,
        "parents": stock.search_parents(db, session.household_id, ""),
        "new_parent": NEW_PARENT,
        "choices": presentation.shape_choices(product.id, draft.chosen_look()),
        "says": _source_says(product),
        "barcode": barcode or BarcodeDraft(items_per_scan="1"),
        "barcode_problem": barcode_problem,
        "done": done,
    }
    failed = error or barcode_error
    return page(request, "edit_product.html", context, failed.status if failed else 200, session)


def _source_says(product: Product) -> dict[str, str]:
    """What Open Food Facts has in the fields that were edited here, where it is different."""
    source, here = product.looked_up, product.info
    result: dict[str, str] = {}
    if source is None:
        return result
    edited = product.edited_fields
    if ProductField.NAME in edited and source.name and source.name != here.name:
        result["name"] = source.name
    if ProductField.BRAND in edited and source.brand and source.brand != here.brand:
        result["brand"] = source.brand
    if ProductField.SIZE in edited and source.size and source.size != here.size:
        result["size"] = presentation.size(source.size)
    if ProductField.SHAPE in edited and source.shape and source.shape != here.shape:
        result["shape"] = presentation.shape_name(source.shape)
    return result


@router.get("/products/{product_id}/delete")
def delete_product_page(
    request: Request, db: Db, session: WebSession, product_id: UUID
) -> Response:
    return _delete_product_page(request, db, session, product_id)


@router.post("/products/{product_id}/delete", dependencies=FROM_THIS_SITE)
def delete_product(request: Request, db: Db, session: WebSession, product_id: UUID) -> Response:
    # It is gone already if the form is sent twice, which leads to the same page.
    (product,) = products.get_products(db, session.household_id, [product_id], with_deleted=True)
    try:
        products.delete_product(db, session.household_id, product_id)
    except TinkeeperError as error:
        return _delete_product_page(request, db, session, product_id, error)
    return go(f"/parents/{product.parent.id}", "product-deleted")


def _delete_product_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    product_id: UUID,
    error: TinkeeperError | None = None,
) -> Response:
    problem = explain(error) if error else None
    (product,) = products.get_products(db, session.household_id, [product_id])
    context: dict[str, object] = {
        "product": product,
        "name": stock.full_name(product),
        "problem": problem,
    }
    return page(request, "delete_product.html", context, error.status if error else 200, session)
