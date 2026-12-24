import Foundation
import TinkeeperRules

/// Answers from the database on this iPhone, with the same rules as the server. For using the app without one.
actor LocalAPI: LocationsAPI {
    private struct Open {
        let file: HouseholdFile
        let userId: UUID
        /// Without the history.
        var home: Household
    }

    private static let page = 50
    /// How long an answer of Open Food Facts is used before asking again.
    private static let recordLifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let notFoundLifetime: TimeInterval = 7 * 24 * 60 * 60

    private let url: URL
    private let firstLocations: [String]
    private let source: OpenFoodFacts
    private let now: @Sendable () -> Date
    /// Opened by the first page that needs it, so that starting the app does not wait for it.
    private var open: Open?
    private var isErased = false

    /// Starts a new household with these locations if there is none.
    init(
        _ url: URL = HouseholdFile.standard, firstLocations: [String], source: OpenFoodFacts = OpenFoodFacts(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.url = url
        self.firstLocations = firstLocations
        self.source = source
        self.now = now
    }

    /// The names are from then on those of the household, whatever the language of the app.
    static func standard(_ url: URL = HouseholdFile.standard) -> LocalAPI {
        LocalAPI(url, firstLocations: [
            String(localized: .startPantry), String(localized: .startCellar), String(localized: .startFreezer),
            String(localized: .startFridge),
        ])
    }

    static func exists(at url: URL = HouseholdFile.standard) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func start(_ file: HouseholdFile) throws -> Open {
        let userId = UUID()
        let user = try Self.write(FirstRow(table: "user", row: .init(id: userId, name: "")))
        let empty = try Household(rows: [user], change: 0)
        let created = try firstLocations.map { name in
            let content = CommandContent(type: .createLocation, locationId: UUID(), name: name)
            let command = Command(id: UUID(), madeAt: now(), content: content)
            return try (id: command.id, text: Self.write(command))
        }
        let applied = try Self.asking {
            try empty.apply(commands: created.map(\.text), known: [], userId: userId, now: time)
        }
        try file.save(
            [user] + applied.rows, of: created, change: applied.household.change(), startingWith: userId)
        return Open(file: file, userId: userId, home: applied.household.withoutHistory())
    }

    private struct FirstRow: Encodable {
        struct Person: Encodable {
            let id: UUID
            let name: String
        }

        let table: String
        let row: Person
    }

    // MARK: Pages

    func me() throws -> User {
        // Whoever has the phone may change everything.
        User(id: try household().userId, name: "", isAdmin: true)
    }

    func signOut() {}

    func stock() throws -> Stock {
        let home = try household().home
        return try read(Self.asking { try home.stock(today: LocalDate(now()).description) })
    }

    func parents(matching query: String) throws -> [ParentSummary] {
        try read(household().home.parents(query: query))
    }

    func parent(_ id: UUID) throws -> ParentDetail {
        let open = try household()
        var detail: ParentDetail = try read(Self.asking { try open.home.parent(id: id) })
        if let last = try open.file.lastEvent(ofProducts: detail.products.map(\.id)) {
            detail.lastEvent = try events([last]).first
        }
        return detail
    }

    func products() throws -> ProductList { try read(household().home.products()) }

    func history(before: UUID?) throws -> History {
        guard let ids = try household().file.events(before: before, limit: Self.page + 1) else { throw Self.notFound }
        let page = Array(ids.prefix(Self.page))
        return try History(events: events(page), nextBefore: ids.count > page.count ? page.last : nil)
    }

    private func events(_ ids: [UUID]) throws -> [StockEvent] {
        let home = try withEvents(ids)
        return try ids.map { try read(home.event(id: $0)) }
    }

    private func withEvents(_ ids: [UUID]) throws -> Household {
        let open = try household()
        let rows = try open.file.rows(ofEvents: ids)
        return rows.isEmpty ? open.home : try Self.asking { try open.home.adding(rows: rows) }
    }

    // MARK: Locations and products

    func createLocation(_ location: Location) throws -> Location {
        let home = try change(CommandContent(type: .createLocation, locationId: location.id, name: location.name))
        return try read(home.location(id: location.id))
    }

    func renameLocation(_ location: Location) throws {
        try change(CommandContent(type: .renameLocation, locationId: location.id, name: location.name))
    }

    func deleteLocation(_ id: UUID) throws {
        try change(CommandContent(type: .deleteLocation, locationId: id))
    }

    func createParent(_ request: ParentCreate) throws -> ParentSummary {
        try summary(request.id, in: change(.parent(request)))
    }

    func updateParent(_ id: UUID, _ request: ParentUpdate) throws -> ParentSummary {
        let old = try summary(id, in: household().home)
        guard let edit = CommandContent.edit(old, to: request) else { return old }
        return try summary(id, in: change(edit))
    }

    func mergeParent(_ id: UUID, _ request: ParentMerge) throws -> ParentSummary {
        let home = try change(CommandContent(type: .mergeParent, parentId: id, intoId: request.intoId))
        return try summary(home.currentParent(id: request.intoId), in: home)
    }

    func deleteParent(_ id: UUID, productCount: Int) throws {
        try change(CommandContent(type: .deleteParent, parentId: id, productCount: productCount))
    }

    func deleteProduct(_ id: UUID) throws {
        try change(CommandContent(type: .deleteProduct, productId: id))
    }

    func createProduct(_ request: ProductCreate) throws -> Product {
        let new = CommandContent(
            type: .createProduct, productId: request.id, parentId: request.parentId, barcode: request.barcode,
            edits: request.edits)
        return try read(change(new).product(id: request.id))
    }

    func updateProduct(_ id: UUID, _ request: ProductUpdate) throws -> Product {
        let edit = CommandContent(
            type: .editProduct, productId: id, parentId: request.parentId, edits: request.edits, clear: request.clear,
            reset: request.reset)
        return try read(change(edit).product(id: id))
    }

    func addBarcode(_ barcode: Barcode, to productId: UUID) throws -> Product {
        let new = CommandContent(
            type: .setBarcode, productId: productId, code: barcode.code, itemsPerScan: barcode.itemsPerScan)
        return try read(change(new).product(id: productId))
    }

    /// Asks Open Food Facts if the household does not have the barcode.
    func lookUp(_ code: String) async throws -> BarcodeLookup {
        let here = try lookUpHere(code)
        if here.status == .known || here.status == .shopInternal { return here }
        let record = try household().file.record(here.code)
        if let record {
            let lifetime = record.product == nil ? Self.notFoundLifetime : Self.recordLifetime
            if now().timeIntervalSince(record.askedAt) < lifetime { return here }
        }
        do {
            // What has disappeared there is still the same product here.
            let product = try await source.product(here.code) ?? record?.product
            try save(HouseholdFile.Record(code: here.code, product: product, askedAt: now()))
        } catch is OpenFoodFacts.Unavailable {
            // An old "not found" says too little.
            return record?.product == nil ? here.unavailable : here
        }
        // Something can have changed while waiting.
        return try lookUpHere(here.code)
    }

    private func lookUpHere(_ code: String) throws -> BarcodeLookup {
        let home = try household().home
        return try read(Self.asking { try home.lookUp(code: code) })
    }

    private func save(_ record: HouseholdFile.Record) throws {
        let new = try household()
        try new.file.save(record)
        open?.home = try new.home.adding(rows: [openFoodFactsRow(code: record.code, product: record.product)])
    }

    /// The path is that of a server: it ends with the barcode.
    func picture(at path: String) async throws -> Data {
        let code = String(path.split(separator: "/").last ?? "")
        guard let product = try household().file.record(code)?.product,
              let picture = await source.picture(code, of: product) else { throw Self.notFound }
        return picture
    }

    private func summary(_ id: UUID, in home: Household) throws -> ParentSummary {
        let detail: ParentDetail = try read(Self.asking { try home.parent(id: id) })
        return detail.parent
    }

    // MARK: Events and inbox

    func send(_ event: EventRequest) throws -> EventResult {
        let home = try household().home
        let content = try CommandContent.event(event) { try LotRef(read(home.lot(id: $0))) }
        return try record(content, id: event.id)
    }

    func inbox() throws -> [InboxItem] { try read(household().home.inbox()) }

    func addToInbox(_ request: InboxCreate) throws -> InboxItem {
        let new = CommandContent(
            type: .addToInbox, itemId: request.id, locationId: request.locationId, expiresOn: request.expiresOn,
            code: request.code, scans: request.scans)
        return try read(change(new).inboxItem(id: request.id))
    }

    func resolveInboxItem(_ id: UUID, _ request: InboxResolve) throws -> EventResult {
        let content = CommandContent(
            type: .resolveInbox, itemId: id, productId: request.productId, locationId: request.locationId,
            expiresOn: request.expiresOn, weight: request.weight)
        return try record(content, id: request.eventId)
    }

    func discardInboxItem(_ id: UUID) throws {
        try change(CommandContent(type: .discardInbox, itemId: id))
    }

    /// `id` belongs to the event, which is recognised when it is sent again.
    private func record(_ content: CommandContent, id: UUID) throws -> EventResult {
        let applied = try apply(content, id: id)
        return try read(applied.household.eventResult(id: id, replayed: applied.repeated.first == true))
    }

    // MARK: Changing

    @discardableResult
    private func change(_ content: CommandContent) throws -> Household {
        try apply(content, id: UUID()).household
    }

    /// Nothing in here waits for anything else, so changes never get in each other's way.
    private func apply(_ content: CommandContent, id: UUID) throws -> Applied {
        let open = try household()
        let command = try Self.write(Command(id: id, madeAt: now(), content: content))
        let known = try open.file.command(id)
        var events = content.eventId.map { [$0] } ?? []
        if known != nil { events.append(id) }
        let home = events.isEmpty ? open.home : try withEvents(events)
        let applied = try Self.asking {
            try home.apply(commands: [command], known: known.map { [$0] } ?? [], userId: open.userId, now: time)
        }
        // Without any rows, there is nothing to do for a server either.
        if !applied.rows.isEmpty {
            try open.file.save(applied.rows, of: [(id, command)], change: applied.household.change())
            self.open?.home = applied.household.withoutHistory()
        }
        return applied
    }

    private var time: String { now().formatted(.iso8601) }

    /// Deletes everything on this iPhone, for good. This cannot be used any more afterwards.
    func erase() async throws {
        // A page that still loads must not start a new household.
        isErased = true
        try open?.file.close()
        open = nil
        let folder = url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        await source.removePictures()
    }

    private func household() throws -> Open {
        guard !isErased else { throw CancellationError() }
        if let open { return open }
        let file = try HouseholdFile(url)
        let opened = if let content = try file.load() {
            try Open(
                file: file, userId: content.userId,
                home: Household(
                    rows: content.rows + content.records.map { try openFoodFactsRow(code: $0.code, product: $0.product) },
                    change: content.change))
        } else {
            try start(file)
        }
        open = opened
        return opened
    }

    // MARK: JSON

    /// The message is only for codes that the app has no text for.
    private static let notFound = APIError.rejected(code: "not_found", message: "")

    /// What the rules refuse looks like a refusal of the server.
    private static func asking<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let RulesError.Refused(_, code, explanation) {
            throw APIError.rejected(code: code, message: explanation)
        }
    }

    private static func write(_ value: some Encodable) throws -> String {
        try String(decoding: JSONEncoder.tinkeeper.encode(value), as: UTF8.self)
    }

    /// Nil is something that does not exist.
    private func read<T: Decodable>(_ text: String?) throws -> T {
        guard let text else { throw Self.notFound }
        return try JSONDecoder.tinkeeper.decode(T.self, from: Data(text.utf8))
    }
}

private nonisolated extension BarcodeLookup {
    var unavailable: Self {
        Self(code: code, status: .unavailable, itemsPerScan: 1, product: nil, info: nil, suggestedParent: nil)
    }
}
