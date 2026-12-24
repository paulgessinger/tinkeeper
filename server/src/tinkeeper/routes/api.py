from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Query, status
from fastapi.responses import FileResponse

from tinkeeper import auth, products, receipt_store, stock
from tinkeeper import sync as syncing
from tinkeeper.auth import ApiSession, BearerToken
from tinkeeper.deps import AppSettings, Db
from tinkeeper.models import (
    Barcode,
    BarcodeLookup,
    ErrorResponse,
    EventRequest,
    EventResult,
    History,
    InboxCreate,
    InboxItem,
    InboxResolve,
    Location,
    LocationCreate,
    LoginExchange,
    ParentCreate,
    ParentDetail,
    ParentMerge,
    ParentSummary,
    ParentUpdate,
    Product,
    ProductCreate,
    ProductList,
    ProductUpdate,
    ReceiptCreate,
    ReceiptDetail,
    ReceiptPutIn,
    ReceiptSummary,
    Session,
    Stock,
    SyncAnswer,
    SyncRequest,
    User,
)
from tinkeeper.public import LIMITED

router = APIRouter(prefix="/api/v1", responses={"4XX": {"model": ErrorResponse}})


@router.post("/session", dependencies=[LIMITED])
def create_session(db: Db, settings: AppSettings, body: LoginExchange) -> Session:
    return auth.exchange(db, body, settings.app_session_lifetime)


@router.delete("/session", status_code=status.HTTP_204_NO_CONTENT)
def delete_session(db: Db, session: ApiSession, token: BearerToken) -> None:
    auth.sign_out(db, token)


@router.get("/me")
def get_me(session: ApiSession) -> User:
    return session.user


@router.post("/sync")
def sync(db: Db, session: ApiSession, body: SyncRequest) -> SyncAnswer:
    return syncing.sync(db, session, body)


@router.get("/stock")
def get_stock(db: Db, session: ApiSession) -> Stock:
    return stock.get_stock(db, session.household_id)


@router.post("/locations")
def create_location(db: Db, session: ApiSession, body: LocationCreate) -> Location:
    return stock.create_location(db, session.household_id, body)


@router.get("/parents")
def search_parents(
    db: Db, session: ApiSession, query: Annotated[str, Query(max_length=200)] = ""
) -> list[ParentSummary]:
    return stock.search_parents(db, session.household_id, query)


@router.post("/parents")
def create_parent(db: Db, session: ApiSession, body: ParentCreate) -> ParentSummary:
    return stock.create_parent(db, session.household_id, body)


@router.get("/parents/{parent_id}")
def get_parent(db: Db, session: ApiSession, parent_id: UUID) -> ParentDetail:
    return stock.get_parent(db, session.household_id, parent_id)


@router.put("/parents/{parent_id}")
def update_parent(
    db: Db, session: ApiSession, parent_id: UUID, body: ParentUpdate
) -> ParentSummary:
    return stock.update_parent(db, session.household_id, parent_id, body)


@router.delete("/parents/{parent_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_parent(
    db: Db,
    session: ApiSession,
    parent_id: UUID,
    product_count: Annotated[int | None, Query(ge=0)] = None,
) -> None:
    """With its products. Refused with ``still_in_stock`` if one of them is at home, and with
    ``products_changed`` if there are not ``product_count`` of them."""
    stock.delete_parent(db, session.household_id, parent_id, product_count)


@router.post("/parents/{parent_id}/merge")
def merge_parent(db: Db, session: ApiSession, parent_id: UUID, body: ParentMerge) -> ParentSummary:
    return stock.merge_parent(db, session.household_id, parent_id, body)


@router.get("/products")
def list_products(db: Db, session: ApiSession) -> ProductList:
    return stock.list_products(db, session.household_id)


@router.post("/products")
def create_product(db: Db, session: ApiSession, body: ProductCreate) -> Product:
    return products.create_product(db, session.household_id, body)


@router.patch("/products/{product_id}")
def update_product(db: Db, session: ApiSession, product_id: UUID, body: ProductUpdate) -> Product:
    return products.update_product(db, session.household_id, product_id, body)


@router.delete("/products/{product_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_product(db: Db, session: ApiSession, product_id: UUID) -> None:
    """Refused with ``still_in_stock`` if it is at home. Its parent product stays."""
    products.delete_product(db, session.household_id, product_id)


@router.post("/products/{product_id}/barcodes")
def add_barcode(db: Db, session: ApiSession, product_id: UUID, body: Barcode) -> Product:
    return products.add_barcode(db, session.household_id, product_id, body)


@router.get("/barcodes/{code}")
def look_up_barcode(db: Db, settings: AppSettings, session: ApiSession, code: str) -> BarcodeLookup:
    return products.look_up(db, session.household_id, settings, code)


@router.get("/pictures/{code}", response_class=FileResponse)
def get_picture(db: Db, settings: AppSettings, session: ApiSession, code: str) -> FileResponse:
    return FileResponse(products.picture_file(db, session.household_id, settings, code))


@router.post("/events")
def record_event(db: Db, session: ApiSession, body: EventRequest) -> EventResult:
    return stock.record_event(db, session.household_id, session.user, body)


@router.get("/events")
def get_history(
    db: Db,
    session: ApiSession,
    before: UUID | None = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 50,
) -> History:
    return stock.get_history(db, session.household_id, before, limit)


@router.get("/inbox")
def list_inbox(db: Db, session: ApiSession) -> list[InboxItem]:
    return stock.list_inbox(db, session.household_id)


@router.post("/inbox")
def add_to_inbox(db: Db, session: ApiSession, body: InboxCreate) -> InboxItem:
    return stock.add_to_inbox(db, session.household_id, session.user, body)


@router.post("/inbox/{item_id}/resolve")
def resolve_inbox_item(
    db: Db, session: ApiSession, item_id: UUID, body: InboxResolve
) -> EventResult:
    return stock.resolve_inbox_item(db, session.household_id, session.user, item_id, body)


@router.delete("/inbox/{item_id}", status_code=status.HTTP_204_NO_CONTENT)
def discard_inbox_item(db: Db, session: ApiSession, item_id: UUID) -> None:
    stock.discard_inbox_item(db, session.household_id, item_id)


@router.post("/receipts")
def read_receipt(
    db: Db, session: ApiSession, settings: AppSettings, body: ReceiptCreate
) -> ReceiptDetail:
    return receipt_store.read_receipt(db, session.household_id, session.user, settings, body)


@router.get("/receipts")
def list_receipts(db: Db, session: ApiSession) -> list[ReceiptSummary]:
    return receipt_store.list_open(db, session.household_id)


@router.get("/receipts/{receipt_id}")
def get_receipt(
    db: Db, session: ApiSession, settings: AppSettings, receipt_id: UUID
) -> ReceiptDetail:
    return receipt_store.get_receipt(db, session.household_id, settings, receipt_id)


@router.post("/receipts/{receipt_id}/put-in")
def put_in_receipt_lines(
    db: Db, session: ApiSession, settings: AppSettings, receipt_id: UUID, body: ReceiptPutIn
) -> ReceiptDetail:
    return receipt_store.put_in(db, session.household_id, session.user, settings, receipt_id, body)


@router.post("/receipts/{receipt_id}/lines/{line_id}/not-food")
def mark_not_food(
    db: Db, session: ApiSession, settings: AppSettings, receipt_id: UUID, line_id: UUID
) -> ReceiptDetail:
    return receipt_store.set_not_food(
        db, session.household_id, settings, receipt_id, line_id, not_food=True
    )


@router.delete("/receipts/{receipt_id}/lines/{line_id}/not-food")
def unmark_not_food(
    db: Db, session: ApiSession, settings: AppSettings, receipt_id: UUID, line_id: UUID
) -> ReceiptDetail:
    return receipt_store.set_not_food(
        db, session.household_id, settings, receipt_id, line_id, not_food=False
    )
