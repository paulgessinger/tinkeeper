"""The API contract. ``api/openapi.json`` is generated from these models.

Ids are UUIDs. Where a request carries an ``id``, the phone creates it, so that the same
request can be sent again without having its effect twice.
"""

from datetime import date
from enum import StrEnum
from typing import Annotated, Any, Literal, Self
from uuid import UUID

from pydantic import (
    AfterValidator,
    AwareDatetime,
    BaseModel,
    BeforeValidator,
    ConfigDict,
    Field,
    StringConstraints,
    field_validator,
    model_validator,
)

from tinkeeper import names
from tinkeeper.errors import ErrorCode

type Name = Annotated[
    str,
    StringConstraints(strip_whitespace=True, min_length=1, max_length=200),
    AfterValidator(names.clean),
]


def _only_text(value: object) -> object:
    # Pydantic would read a number as a time stamp.
    if isinstance(value, int | float) or (isinstance(value, str) and "-" not in value):
        raise ValueError("A date is written as YYYY-MM-DD")
    return value


type ExpiryDate = Annotated[
    date, BeforeValidator(_only_text), Field(ge=date(2000, 1, 1), lt=date(2200, 1, 1))
]
type Count = Annotated[int, Field(ge=1, le=10_000)]
type Weight = Annotated[int, Field(ge=1, le=1_000_000)]
"""Whole grams of one item."""


def _is_count(value: float) -> bool:
    return value.is_integer() and 1 <= value <= 10_000


class Response(BaseModel):
    pass


class Request(BaseModel):
    model_config = ConfigDict(extra="forbid")


class ErrorDetail(Response):
    code: ErrorCode
    message: str


class ErrorResponse(Response):
    error: ErrorDetail


# Product information


class SizeUnit(StrEnum):
    """Sizes are stored in grams, millilitres or pieces. Clients choose how to show them."""

    GRAM = "g"
    MILLILITRE = "ml"
    PIECES = "pieces"


class Size(BaseModel):
    value: Annotated[float, Field(gt=0, allow_inf_nan=False)]
    unit: SizeUnit


class Part(BaseModel):
    """A part of one item, such as 2 of the 6 eggs in a box."""

    value: Annotated[int, Field(ge=1, le=10_000_000)]
    unit: SizeUnit


class PackageShape(StrEnum):
    TIN = "tin"
    CAN = "can"
    JAR = "jar"
    BOTTLE = "bottle"
    CARTON = "carton"
    BOX = "box"
    BAG = "bag"
    POUCH = "pouch"
    TUB = "tub"
    TUBE = "tube"
    SHAKER = "shaker"
    TRAY = "tray"
    PUNNET = "punnet"
    BAR = "bar"
    LOAF = "loaf"
    WEDGE = "wedge"
    NET = "net"
    BLOCK = "block"
    PACK = "pack"
    CONE = "cone"
    JUG = "jug"
    BUNCH = "bunch"
    FRUIT = "fruit"
    HEAD = "head"
    CLAMSHELL = "clamshell"
    SAUSAGE = "sausage"
    WINE = "wine"
    BEER = "beer"
    SODA = "soda"
    SODA_GLASS = "sodaglass"
    CRATE = "crate"
    MULTIPACK = "multipack"
    PORTION = "portion"
    FOIL = "foil"
    BABYJAR = "babyjar"
    BUCKET = "bucket"
    SACK = "sack"
    CUP = "cup"
    CANISTER = "canister"
    SQUEEZE = "squeeze"
    OILTIN = "oiltin"
    JUICEBOX = "juicebox"
    JERRYCAN = "jerrycan"
    FLATTIN = "flattin"
    FILMTRAY = "filmtray"
    SACHET = "sachet"
    SPOUT = "spout"
    CONTAINER = "container"
    ZIPBAG = "zipbag"
    WHEEL = "wheel"
    PARCEL = "parcel"
    ROLL = "roll"
    BUTTER = "butter"
    VACUUM = "vacuum"
    BAGINBOX = "baginbox"
    SIXPACK = "sixpack"
    SPARKLING = "sparkling"
    SPIRITS = "spirits"
    SPRAY = "spray"
    DASHER = "dasher"
    MILL = "mill"
    CLIPJAR = "clipjar"
    CAPSULES = "capsules"
    SPAGHETTI = "spaghetti"
    VEG = "veg"
    BULB = "bulb"
    HERBPOT = "herbpot"
    BAGUETTE = "baguette"
    BUN = "bun"
    POPSICLE = "popsicle"
    OTHER = "other"


class PackageLook(BaseModel):
    """A drawing and its colours, by their names in ``brand/packages.json``."""

    drawing: str = Field(description="As the shape. A box is a `tall-box` or a `flat-box`")
    palette: str


class ProductField(StrEnum):
    NAME = "name"
    BRAND = "brand"
    SIZE = "size"
    CATEGORIES = "categories"
    SHAPE = "shape"
    LOOK = "look"
    PICTURE = "picture"


class ProductInfo(BaseModel):
    """What a source knows about a product. ``None`` means that it does not know."""

    name: Name | None = None
    brand: Name | None = None
    size: Size | None = None
    categories: list[str] | None = None
    shape: PackageShape | None = None
    look: PackageLook | None = Field(
        default=None,
        description="Chosen by the user. Without it, the id of the product decides. One that the "
        "shape does not have is dropped",
    )
    picture: str | None = Field(default=None, description="Path of the picture on this server")

    # Not in Size, because the total of a parent product can be more.
    @field_validator("size")
    @classmethod
    def _whole_pieces(cls, size: Size | None) -> Size | None:
        if size and size.unit == SizeUnit.PIECES and not _is_count(size.value):
            raise ValueError("Pieces are whole numbers from 1 to 10000")
        return size


# Places, parents, products, lots


class Location(Response):
    id: UUID
    name: str


class LocationCreate(Request):
    id: UUID
    name: Name


class ParentRef(Response):
    id: UUID
    name: str


class Package(Response):
    """How many items of one product to draw on the shelf."""

    product_id: UUID
    shape: PackageShape
    look: PackageLook | None = None
    count: int


class MinimumUnit(StrEnum):
    ITEMS = "items"
    GRAM = "g"
    MILLILITRE = "ml"
    PIECES = "pieces"


class Minimum(BaseModel):
    """How much should always be at home: a number of items, a weight, a volume or pieces."""

    value: Annotated[float, Field(gt=0, le=10_000_000, allow_inf_nan=False)]
    unit: MinimumUnit

    @model_validator(mode="after")
    def _whole_items(self) -> Self:
        if self.unit in (MinimumUnit.ITEMS, MinimumUnit.PIECES) and not _is_count(self.value):
            raise ValueError("Items and pieces are counted in whole numbers up to 10000")
        return self


class ParentSummary(Response):
    id: UUID
    name: str
    count: int
    product_count: int = Field(description="All its products, also those that are not at home now")
    minimum: Minimum | None
    held: float | None = Field(
        description="What counts towards the minimum, in its unit. None without a minimum"
    )
    uncounted: int = Field(
        description="Items at home that do not count, because no weight or size of that kind "
        "is known"
    )
    started: int = Field(description="Items at home that something was taken out of")
    total: Size | None = Field(
        description="What all items at home hold together. None without any, or if it is not "
        "known for all of them or in different units"
    )
    is_low: bool
    default_location_id: UUID
    asks_for_expiry: bool
    asks_for_weight: bool
    asks_for_amount: bool = Field(
        description="Taking something out asks how much of it, and not only which item"
    )
    location_ids: list[UUID] = Field(description="Where there is stock now")
    next_expiry: date | None
    packages: list[Package]
    missing: Package | None = Field(
        description="What to draw for the missing part, about as many as would fill it"
    )


class ParentCreate(Request):
    """A name that exists already, ignoring case, is an error (``name_taken``)."""

    id: UUID
    name: Name
    default_location_id: UUID
    minimum: Minimum | None = None
    asks_for_expiry: bool = False
    asks_for_weight: bool = False
    asks_for_amount: bool = False


class ParentUpdate(Request):
    """Replaces all settings of the parent product."""

    name: Name
    default_location_id: UUID
    minimum: Minimum | None
    asks_for_expiry: bool
    asks_for_weight: bool | None = Field(
        default=None, description="Without it, the setting stays as it is"
    )
    asks_for_amount: bool | None = Field(
        default=None, description="Without it, the setting stays as it is"
    )


class ParentMerge(Request):
    """Moves all products to another parent product and removes this one.

    The other one keeps its settings, but takes over the minimum if it has none.
    """

    into_id: UUID


class Lot(Response):
    id: UUID
    product_id: UUID
    location_id: UUID
    expires_on: date | None
    weight: int | None = Field(
        description="Of one item, in grams, as it was bought. None if it was not weighed"
    )
    left: Part | None = Field(
        description="What is still in one item. None if nothing was taken out of it"
    )
    count: int


class Barcode(BaseModel):
    code: str
    items_per_scan: Count = 1


class Product(Response):
    id: UUID
    parent: ParentRef
    info: ProductInfo = Field(description="Merged from all sources")
    display_name: str = Field(description="Falls back to the name of the parent product")
    edited_fields: list[ProductField] = Field(description="Fields with a local edit")
    looked_up: ProductInfo | None = Field(description="What the sources say, without local edits")
    barcodes: list[Barcode]
    count: int
    lots: list[Lot] = Field(description="Not empty lots, earliest expiry date first, none last")


class ProductCreate(Request):
    id: UUID
    parent_id: UUID
    barcode: Barcode | None = None
    edits: ProductInfo = Field(
        default_factory=ProductInfo,
        description="Only what the user typed or changed, not what was looked up",
    )


class ProductUpdate(Request):
    parent_id: UUID | None = Field(default=None, description="Moves the product if set")
    edits: ProductInfo = Field(default_factory=ProductInfo, description="Fields to set")
    clear: list[ProductField] = Field(
        default_factory=list[ProductField],
        description="Fields to make deliberately empty, whatever other sources say",
    )
    reset: list[ProductField] = Field(
        default_factory=list[ProductField], description="Fields whose local edit is removed"
    )


class ParentProducts(Response):
    parent: ParentSummary
    products: list[Product] = Field(description="All of them, also those that are not at home now")


class ProductList(Response):
    """Everything there is, also what Home hides."""

    parents: list[ParentProducts] = Field(
        description="All parent products by name, also those without products"
    )


class ParentDetail(Response):
    parent: ParentSummary
    products: list[Product]
    last_event: Event | None


class ExpiringLot(Response):
    lot_id: UUID
    product_id: UUID
    parent: ParentRef
    shape: PackageShape
    look: PackageLook | None
    expires_on: date
    weight: int | None = Field(description="Of one item, in grams. None if it was not weighed")
    left: Part | None = Field(
        description="What is still in one item. None if nothing was taken out of it"
    )
    count: int


class Stock(Response):
    """Everything Home shows."""

    parents: list[ParentSummary] = Field(
        description="By name, without those that have neither stock nor a minimum"
    )
    use_soon: list[ExpiringLot] = Field(description="Earliest date first")
    locations: list[Location]
    inbox_count: int


# Events


class Price(BaseModel):
    """What one item cost."""

    value: Annotated[float, Field(ge=0, le=1_000_000, allow_inf_nan=False)]
    currency: Annotated[str, Field(pattern=r"^[A-Z]{3}$", description="ISO 4217, such as EUR")]


class AddRequest(Request):
    type: Literal["add"]
    id: UUID
    product_id: UUID
    location_id: UUID
    expires_on: ExpiryDate | None = None
    weight: Weight | None = Field(default=None, description="Of one item, in grams")
    left: Part | None = Field(
        default=None, description="What is in one item, if some of it is gone already"
    )
    count: Count
    price: Price | None = Field(default=None, description="Of one item")
    receipt_line_id: UUID | None = None


class TakeRequest(Request):
    type: Literal["use", "discard"]
    id: UUID
    lot_id: UUID
    count: Count
    amount: Part | None = Field(
        default=None, description="Only this much of one item. The `count` is then 1"
    )


class MoveRequest(Request):
    type: Literal["move"]
    id: UUID
    lot_id: UUID
    location_id: UUID
    count: Count


class SetExpiryRequest(Request):
    type: Literal["set_expiry"]
    id: UUID
    lot_id: UUID
    expires_on: ExpiryDate | None = Field(default=None, description="Without it, they have no date")
    count: Count


class SetWeightRequest(Request):
    type: Literal["set_weight"]
    id: UUID
    lot_id: UUID
    weight: Weight | None = Field(
        default=None, description="Of one item, in grams. Without it, they are not weighed"
    )
    count: Count


class SetLeftRequest(Request):
    """Somebody has looked at how much is in it. To take something out, send ``use``."""

    type: Literal["set_left"]
    id: UUID
    lot_id: UUID
    left: Part | None = Field(
        default=None, description="What is still in one item. Without it, they are full"
    )
    count: Count


class CorrectRequest(Request):
    """Counted differently than expected. ``delta`` is the difference, never the new count."""

    type: Literal["correct"]
    id: UUID
    lot_id: UUID
    delta: Annotated[int, Field(ge=-10_000, le=10_000)]


class UndoRequest(Request):
    type: Literal["undo"]
    id: UUID
    event_id: UUID


type EventRequest = Annotated[
    AddRequest
    | TakeRequest
    | MoveRequest
    | SetExpiryRequest
    | SetWeightRequest
    | SetLeftRequest
    | CorrectRequest
    | UndoRequest,
    Field(discriminator="type"),
]


class EventType(StrEnum):
    ADD = "add"
    USE = "use"
    DISCARD = "discard"
    MOVE = "move"
    SET_EXPIRY = "set_expiry"
    SET_WEIGHT = "set_weight"
    SET_LEFT = "set_left"
    CORRECT = "correct"
    UNDO = "undo"


class Moved(Response):
    count: int
    location: str = Field(description="Name of the place they are in now")


class Dated(Response):
    count: int
    expires_on: date | None = Field(description="The date they have now")


class Weighed(Response):
    count: int
    weight: int | None = Field(description="What one of them weighs now, in grams")


class Measured(Response):
    count: int
    left: Part | None = Field(description="What is in one of them now. None if they are full")


class Event(Response):
    id: UUID
    type: EventType
    product_id: UUID
    product_name: str
    parent: ParentRef
    parent_deleted: bool = Field(
        description="Then there is no page to open. The names are those from before"
    )
    delta: int = Field(description="Change of the product's count, negative when taken out")
    moved: Moved | None = Field(description="Only for a move and for undoing one")
    dated: Dated | None = Field(description="Only for a new expiry date and for undoing one")
    weighed: Weighed | None = Field(description="Only for a new weight and for undoing one")
    measured: Measured | None = Field(
        description="Only if somebody said what is left, and for undoing that"
    )
    weight: int | None = Field(
        description="Of one item, in grams, if it was weighed. Only for add, use, discard and "
        "correct, and for undoing one"
    )
    amount: Part | None = Field(
        description="What was taken out of one item, or put back by undoing that. None if it was "
        "about whole items. The `delta` is then 0, or -1 if this was the rest of it, and 1 if that "
        "was undone"
    )
    left: Part | None = Field(
        description="With an `amount`, what is in the item since then: None if it is full or gone. "
        "Otherwise what is in one of the items that were added, taken out or corrected, if it was "
        "started"
    )
    user_name: str
    created_at: AwareDatetime
    undoes: UUID | None = Field(description="The event this one reverses")
    undone_by: UUID | None = Field(description="The event that reversed this one")


class EventResult(Response):
    event: Event
    replayed: bool = Field(description="The event had been stored before")
    lots: list[Lot] = Field(description="The lots it changed, as they are now, even if empty")
    parent: ParentSummary


class History(Response):
    events: list[Event] = Field(description="Newest first")
    next_before: UUID | None = Field(description="Pass as ``before`` for the next page")


# Scanning


class LookupStatus(StrEnum):
    KNOWN = "known"
    """A product here has this barcode."""
    FOUND = "found"
    """No product yet, but a source has information about it."""
    NOT_FOUND = "not_found"
    SHOP_INTERNAL = "shop_internal"
    """Only means something in one shop. Never looked up or remembered."""
    UNAVAILABLE = "unavailable"
    """The source could not be asked now. Not the same as not found."""


class BarcodeLookup(Response):
    code: str = Field(description="In normal form, use this one from here on")
    status: LookupStatus
    items_per_scan: int
    product: Product | None = Field(description="Only if known")
    info: ProductInfo | None = Field(description="Only if found")
    suggested_parent: ParentRef | None


class InboxItem(Response):
    """Something put in that nobody has sorted out yet. Not part of the stock."""

    id: UUID
    code: str
    scans: int
    location_id: UUID | None
    expires_on: date | None
    info: ProductInfo | None
    user_name: str
    created_at: AwareDatetime


class InboxCreate(Request):
    id: UUID
    code: str
    scans: Count
    location_id: UUID | None = None
    expires_on: ExpiryDate | None = None


class InboxResolve(Request):
    """Adds ``scans`` x ``items_per_scan`` items of a product that has this barcode."""

    event_id: UUID
    product_id: UUID
    location_id: UUID
    expires_on: ExpiryDate | None = None
    weight: Weight | None = Field(default=None, description="Of one item, in grams")


# Receipts, see "Receipts" in docs/design.md


class Chain(StrEnum):
    REWE = "REWE"
    LIDL = "Lidl"
    ALDI = "Aldi"
    EDEKA = "Edeka"
    PENNY = "Penny"
    NETTO = "Netto"
    KAUFLAND = "Kaufland"
    MIGROS = "Migros"
    COOP = "Coop"
    DENNER = "Denner"
    CARREFOUR = "Carrefour"
    SPAR = "Spar"
    BILLA = "Billa"
    HOFER = "Hofer"


class ReceiptLineKind(StrEnum):
    ITEM = "item"
    DEPOSIT = "deposit"
    """Deposit that does not follow an item, and returned bottles."""
    BAG = "bag"


type Day = date
"""For fields named ``date``, which would hide the type."""
type Cents = Annotated[int, Field(ge=-10_000_000, le=10_000_000)]
type ReceiptText = Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)]


class ReceiptLineCreate(Request):
    id: UUID
    kind: ReceiptLineKind
    text: ReceiptText = Field(description="As printed, without the amount")
    amount: Cents = Field(description="After discounts, without deposit")
    count: Count = 1
    count_from_deposit: bool = Field(
        default=False, description="Guessed from the deposit, as the line does not say it"
    )
    unit_price: Cents | None = None
    grams: Weight | None = Field(default=None, description="Of weighed food")
    deposit: Cents = Field(default=0, description="Printed right after the item")
    discount: Cents = 0


class ReceiptCreate(Request):
    """What the phone read. Never the photo."""

    id: UUID
    chain: Chain | None = None
    date: Day | None = None
    time: Annotated[str, StringConstraints(pattern=r"^\d{1,2}:\d{2}$")] | None = None
    number: Annotated[str, StringConstraints(strip_whitespace=True, max_length=40)] | None = None
    currency: Annotated[str, Field(pattern=r"^[A-Z]{3}$")]
    total: Cents | None = None
    lines: Annotated[list[ReceiptLineCreate], Field(min_length=1, max_length=300)]


class MatchLevel(StrEnum):
    SURE = "sure"
    LIKELY = "likely"
    GUESS = "guess"
    UNKNOWN = "unknown"


class ReceiptLineState(StrEnum):
    PUT_IN = "put_in"
    NOT_FOOD = "not_food"


class FoundProduct(Response):
    """A product of Open Food Facts that the household does not have yet."""

    code: str
    info: ProductInfo
    suggested_parent: ParentRef | None
    without_barcode: bool = Field(
        description="The barcode only means something in one shop, so the product is created "
        "without it"
    )


class ReceiptCandidate(Response):
    """One of the household's products, or one of Open Food Facts."""

    product: Product | None
    found: FoundProduct | None


class ReceiptLineDetail(Response):
    id: UUID
    kind: ReceiptLineKind
    text: str
    amount: int
    count: int
    count_from_deposit: bool
    unit_price: int | None
    grams: int | None
    deposit: int
    discount: int
    state: ReceiptLineState | None = Field(description="Nil while open")
    level: MatchLevel | None = Field(description="Only for open items")
    candidates: list[ReceiptCandidate] = Field(description="Best first, at most three")
    product_id: UUID | None = Field(description="What it was put in as")
    event_id: UUID | None


class ReceiptDetail(Response):
    id: UUID
    chain: Chain | None
    date: Day | None
    time: str | None
    number: str | None
    currency: str
    total: int | None
    already_read: bool = Field(description="It was sent before, maybe with another id")
    adds_up: bool | None = Field(description="Nil without a total")
    lines: list[ReceiptLineDetail]


class ReceiptSummary(Response):
    id: UUID
    chain: Chain | None
    date: Day | None
    time: str | None
    open_count: int = Field(description="Item lines not put in and not marked as not food")
    created_at: AwareDatetime


class ReceiptPutInLine(Request):
    """An existing product, or with ``code`` a new one from Open Food Facts, created with this
    id in ``parent_id``, as sorting out a scan would. A barcode of one shop is not stored."""

    line_id: UUID
    event_id: UUID
    product_id: UUID
    code: str | None = None
    parent_id: UUID | None = None
    location_id: UUID
    count: Count
    weight: Weight | None = Field(default=None, description="Of one item, in grams")
    expires_on: ExpiryDate | None = None

    @model_validator(mode="after")
    def _new_has_parent(self) -> Self:
        if (self.code is None) != (self.parent_id is None):
            raise ValueError("A new product needs both its barcode and its parent product")
        return self


class ReceiptPutIn(Request):
    lines: Annotated[list[ReceiptPutInLine], Field(min_length=1, max_length=300)]


# Users


class User(Response):
    id: UUID
    name: str
    is_admin: bool


class LoginExchange(Request):
    code: Annotated[str, StringConstraints(pattern=r"^[A-Za-z0-9_-]{1,200}$")]
    code_verifier: Annotated[str, StringConstraints(pattern=r"^[A-Za-z0-9._~-]{43,128}$")]


class Session(Response):
    token: str = Field(description="Sent as ``Authorization: Bearer``")
    expires_at: AwareDatetime
    user: User


ParentDetail.model_rebuild()


# Syncing


class SyncTable(StrEnum):
    USER = "user"
    LOCATION = "location"
    PARENT = "parent"
    PRODUCT = "product"
    LOT = "lot"
    EVENT = "event"
    INBOX = "inbox"
    GONE = "gone"


class SyncPlace(BaseModel):
    """The last row that was sent. Phones only keep it and send it back."""

    change: int = Field(ge=0, lt=2**63)
    table: SyncTable
    id: UUID


class SyncPosition(BaseModel):
    """What a phone has. It keeps this together with the rows, and sends it back as it is."""

    change: int = Field(ge=0, lt=2**63, description="The number of the household: `seen`")
    id: UUID | None = Field(description="Tells whether the server still knows this number")
    after: SyncPlace | None = Field(
        description="More is to come after this row. Until it is empty, the rows do not fit "
        "together"
    )


class SyncRequest(Request):
    position: SyncPosition | None = Field(
        default=None, description="That of the last answer. Nothing for a phone that has no rows"
    )
    commands: list[dict[str, Any]] = Field(
        default=[],
        max_length=100,
        description="The next ones of the queue, in order, as in `commands.md`",
    )


class SyncRefusal(Response):
    code: ErrorCode
    message: str


class SyncResult(Response):
    id: UUID = Field(description="Of the command")
    refusal: SyncRefusal | None = Field(description="Empty if it was done")


class SyncAnswer(Response):
    results: list[SyncResult] = Field(
        description="Of the first commands, in order. Those without a result were not done, and "
        "are sent again"
    )
    needs_update: bool = Field(
        description="The first command without a result is from a newer app. It and all after it "
        "have to wait for an update of the server"
    )
    starts_over: bool = Field(
        description="The rows start from the beginning, so the phone removes all it has"
    )
    rows: list[dict[str, Any]] = Field(
        description="With `table` and `row`, as in `rules/src/rows.rs`"
    )
    position: SyncPosition = Field(description="After these rows")
    user_id: UUID = Field(description="Whoever is signed in, and has sent the commands")
    device_id: UUID = Field(description="What the events of this phone have as their `device_id`")
