import Foundation
import TinkeeperRules

/// Answers from the database on this iPhone, with the same rules as the server.
///
/// Without a server that is all there is. With one, every change is made here first and waits in a queue, until
/// ``sync()`` sends it and gets what everybody else has changed. So nothing here has to wait for a connection, apart from
/// the first time, and from what only the server knows: new barcodes, pictures and receipts.
actor LocalAPI: TinkeeperAPI {
    struct Open {
        let file: HouseholdFile
        let userId: UUID
        /// What the pages show, without the history.
        var home: Household
        /// The same without the changes in the queue. Nil until it is needed.
        var confirmed: Household?
        /// The number of the household that the pages are from. Nil without a server.
        var seen: Int64?
    }

    private static let page = 50
    /// How long an answer of Open Food Facts is used before asking again.
    private static let recordLifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let notFoundLifetime: TimeInterval = 7 * 24 * 60 * 60

    private let url: URL
    private let firstLocations: [String]
    private let source: OpenFoodFacts
    /// Nil if there are none, as with a server.
    nonisolated let products: ProductFiles?
    let now: @Sendable () -> Date
    /// Nil for using the app without one.
    nonisolated let server: ServerAPI?
    private let appVersion: String
    private var file: HouseholdFile?
    /// Opened by the first page that needs it, so that starting the app does not wait for it.
    var open: Open?
    /// Erased or signed out: nothing is read or written any more.
    private(set) var isClosed = false

    // Syncing, see the extension.
    var running: Task<Void, any Error>?
    var asksAgain = false
    /// Something has arrived that the pages do not show yet.
    var hasNews = false
    /// When the server last did not answer.
    var unreachableAt: Date?
    /// Barcodes that the server was asked for once more.
    var askedInVain: Set<String> = []
    /// For ``Syncing``, which has to be the only one.
    nonisolated let happenings: AsyncStream<Happening>
    let happened: AsyncStream<Happening>.Continuation

    /// Starts a new household with these locations if there is none.
    init(
        _ url: URL = HouseholdFile.standard, firstLocations: [String], source: OpenFoodFacts = OpenFoodFacts(),
        products: ProductFiles? = nil, now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.url = url
        self.firstLocations = firstLocations
        self.source = source
        self.products = products
        self.now = now
        server = nil
        appVersion = ""
        (happenings, happened) = AsyncStream.makeStream()
    }

    /// The household of whoever is signed in there. `appVersion` is any text that changes with every update.
    init(
        _ url: URL, server: ServerAPI, appVersion: String = Bundle.main.version, source: OpenFoodFacts = OpenFoodFacts(),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.url = url
        firstLocations = []
        self.source = source
        products = nil
        self.now = now
        self.server = server
        self.appVersion = appVersion
        (happenings, happened) = AsyncStream.makeStream()
    }

    nonisolated var isAlone: Bool { server == nil }

    /// The names are from then on those of the household, whatever the language of the app.
    static func standard(_ url: URL = HouseholdFile.standard) -> LocalAPI {
        LocalAPI(url, firstLocations: [
            String(localized: .startPantry), String(localized: .startCellar), String(localized: .startFreezer),
            String(localized: .startFridge),
        ], products: ProductFiles())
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

    func me() async throws -> User {
        try await ready()
        let open = try household()
        struct Row: Decodable {
            struct Person: Decodable { let name: String }
            let row: Person
        }
        let row: Row? = try open.file.row("user", open.userId).map { try read($0) }
        // Without a server, whoever has the phone may change everything, and has no name.
        return User(id: open.userId, name: row?.row.name ?? "", isAdmin: server == nil)
    }

    func signOut() async throws { try await server?.signOut() }

    func stock() async throws -> Stock {
        try await ready()
        let home = try household().home
        return try read(Self.asking { try home.stock(today: LocalDate(now()).description) })
    }

    func parents(matching query: String) async throws -> [ParentSummary] {
        try await ready()
        return try read(household().home.parents(query: query))
    }

    func parent(_ id: UUID) async throws -> ParentDetail {
        try await ready()
        let open = try household()
        var detail: ParentDetail = try read(Self.asking { try open.home.parent(id: id) })
        if let last = try open.file.lastEvent(ofProducts: detail.products.map(\.id)) {
            detail.lastEvent = try events([last]).first
        }
        return detail
    }

    func products() async throws -> ProductList {
        try await ready()
        return try read(household().home.products())
    }

    func history(before: UUID?) async throws -> History {
        try await ready()
        guard let ids = try household().file.events(before: before, limit: Self.page + 1) else { throw Self.notFound }
        let page = Array(ids.prefix(Self.page))
        return try History(events: events(page), nextBefore: ids.count > page.count ? page.last : nil)
    }

    func events(_ ids: [UUID]) throws -> [StockEvent] {
        let home = try withEvents(ids)
        return try ids.map { try read(home.event(id: $0)) }
    }

    func withEvents(_ ids: [UUID]) throws -> Household {
        let open = try household()
        let rows = try open.file.rows(ofEvents: ids)
        return rows.isEmpty ? open.home : try Self.asking { try open.home.adding(rows: rows) }
    }

    // MARK: Locations and products

    func createLocation(_ location: Location) async throws -> Location {
        try await ready()
        let home = try change(CommandContent(type: .createLocation, locationId: location.id, name: location.name))
        return try read(home.location(id: location.id))
    }

    func renameLocation(_ location: Location) async throws {
        try await ready()
        try change(CommandContent(type: .renameLocation, locationId: location.id, name: location.name))
    }

    func deleteLocation(_ id: UUID) async throws {
        try await ready()
        try change(CommandContent(type: .deleteLocation, locationId: id))
    }

    func createParent(_ request: ParentCreate) async throws -> ParentSummary {
        try await ready()
        return try summary(request.id, in: change(.parent(request)))
    }

    func updateParent(_ id: UUID, _ request: ParentUpdate) async throws -> ParentSummary {
        try await ready()
        let old = try summary(id, in: household().home)
        guard let edit = CommandContent.edit(old, to: request) else { return old }
        return try summary(id, in: change(edit))
    }

    func mergeParent(_ id: UUID, _ request: ParentMerge) async throws -> ParentSummary {
        try await ready()
        let home = try change(CommandContent(type: .mergeParent, parentId: id, intoId: request.intoId))
        return try summary(home.currentParent(id: request.intoId), in: home)
    }

    func deleteParent(_ id: UUID, productCount: Int) async throws {
        try await ready()
        try change(CommandContent(type: .deleteParent, parentId: id, productCount: productCount))
    }

    func deleteProduct(_ id: UUID) async throws {
        try await ready()
        try change(CommandContent(type: .deleteProduct, productId: id))
    }

    func createProduct(_ request: ProductCreate) async throws -> Product {
        try await ready()
        let new = CommandContent(
            type: .createProduct, productId: request.id, parentId: request.parentId, barcode: request.barcode,
            edits: request.edits)
        return try read(change(new).product(id: request.id))
    }

    func updateProduct(_ id: UUID, _ request: ProductUpdate) async throws -> Product {
        try await ready()
        let edit = CommandContent(
            type: .editProduct, productId: id, parentId: request.parentId, edits: request.edits, clear: request.clear,
            reset: request.reset)
        return try read(change(edit).product(id: id))
    }

    func addBarcode(_ barcode: Barcode, to productId: UUID) async throws -> Product {
        try await ready()
        let new = CommandContent(
            type: .setBarcode, productId: productId, code: barcode.code, itemsPerScan: barcode.itemsPerScan)
        return try read(change(new).product(id: productId))
    }

    /// If the household does not have the barcode, asks the server. Without one, looks into the files with products on
    /// this iPhone, and asks Open Food Facts if they do not have it either.
    func lookUp(_ code: String) async throws -> BarcodeLookup {
        try await ready()
        let here = try lookUpHere(code)
        if here.status == .known || here.status == .shopInternal { return here }
        if let server { return try await lookUp(here, at: server) }
        let record = try household().file.record(here.code)
        var isRecent = false
        if let record {
            let lifetime = record.product == nil ? Self.notFoundLifetime : Self.recordLifetime
            isRecent = now().timeIntervalSince(record.askedAt) < lifetime
            if isRecent, record.product != nil { return here }
        }
        // The files can have it since it was not found.
        if let product = await products?.product(here.code) {
            try save(HouseholdFile.Record(code: here.code, product: product, askedAt: now()))
            return try lookUpHere(here.code)
        }
        if isRecent { return here }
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

    func lookUpHere(_ code: String) throws -> BarcodeLookup {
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
        if let server {
            do {
                return try await server.picture(at: path)
            } catch let error as APIError where error != .signedOut {
                // The phone can still have it from before it had a server, which gets it later.
                guard let picture = await source.storedPicture(code) else { throw error }
                return picture
            }
        }
        guard let product = try household().file.record(code)?.product,
              let picture = await source.picture(code, of: product) else { throw Self.notFound }
        return picture
    }

    private func summary(_ id: UUID, in home: Household) throws -> ParentSummary {
        let detail: ParentDetail = try read(Self.asking { try home.parent(id: id) })
        return detail.parent
    }

    // MARK: Events and inbox

    func send(_ event: EventRequest) async throws -> EventResult {
        try await ready()
        // Whether somebody else has put in the line of a receipt has to be known at once.
        if case .add(_, _, _, _, _, _, _, receipt: .some) = event, server != nil {
            return try await online { try await $0.send(event) }
        }
        let home = try household().home
        let content = try CommandContent.event(event) { try LotRef(read(home.lot(id: $0))) }
        return try record(content, id: event.id)
    }

    func inbox() async throws -> [InboxItem] {
        try await ready()
        return try read(household().home.inbox())
    }

    func addToInbox(_ request: InboxCreate) async throws -> InboxItem {
        try await ready()
        let new = CommandContent(
            type: .addToInbox, itemId: request.id, locationId: request.locationId, expiresOn: request.expiresOn,
            code: request.code, scans: request.scans)
        return try read(change(new).inboxItem(id: request.id))
    }

    func resolveInboxItem(_ id: UUID, _ request: InboxResolve) async throws -> EventResult {
        try await ready()
        let home = try household().home
        let item: InboxItem? = try? read(home.inboxItem(id: id))
        let product: Product? = try? read(home.product(id: request.productId))
        let barcode = product?.barcodes.first { $0.code == item?.code }
        // Somebody else can change what the barcode stands for before the server gets this.
        let content = CommandContent(
            type: .resolveInbox, itemId: id, productId: request.productId, locationId: request.locationId,
            expiresOn: request.expiresOn, weight: request.weight, itemsPerScan: barcode?.itemsPerScan)
        return try record(content, id: request.eventId)
    }

    func discardInboxItem(_ id: UUID) async throws {
        try await ready()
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
        let command = try Self.write(Command(id: id, madeAt: now(), seen: open.seen, content: content))
        let known = try open.file.command(id)
        // A server can have answered a command that is sent once more.
        let home = try withEvents([id] + (content.eventId.map { [$0] } ?? []))
        let applied = try Self.asking {
            try home.apply(commands: [command], known: known.map { [$0] } ?? [], userId: open.userId, now: time)
        }
        // Without any rows, there is nothing to do for a server either.
        if !applied.rows.isEmpty {
            try open.file.save(applied.rows, of: [(id, command)], change: applied.household.change())
            self.open?.home = applied.household.withoutHistory()
            happened.yield(.queued)
        }
        return applied
    }

    var time: String { now().formatted(.iso8601) }

    /// Deletes everything on this iPhone, for good. This cannot be used any more afterwards. Pictures can stay for a
    /// server that has everything else.
    func erase(keepingPictures: Bool = false) async throws {
        try close()
        let folder = url.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        if !keepingPictures { await source.removePictures() }
        await products?.removeAll()
    }

    func removePictures() async { await source.removePictures() }

    /// A page that still loads, or an answer on its way, must not start or change anything after this.
    func close() throws {
        isClosed = true
        happened.finish()
        running?.cancel()
        open = nil
        try file?.close()
        file = nil
    }

    /// Has to come before ``household()``: with a server, there is nothing before it has sent everything once. After
    /// this, whoever calls it goes on without waiting for anything else, so changes never get in each other's way.
    func ready() async throws {
        if server != nil, try openIfThere() == nil { try await sync() }
    }

    func household() throws -> Open {
        if let open = try openIfThere() { return open }
        guard server == nil else { throw Self.notFound }
        let started = try start(openFile())
        open = started
        return started
    }

    /// Nil if there is no household yet.
    private func openIfThere() throws -> Open? {
        if let open { return open }
        let file = try openFile()
        guard let content = try file.load() else { return nil }
        let records = try content.records.map { try openFoodFactsRow(code: $0.code, product: $0.product) }
        open = try Open(
            file: file, userId: content.userId, home: Household(rows: content.rows + records, change: content.change),
            seen: file.server().change)
        return open
    }

    func openFile() throws -> HouseholdFile {
        guard !isClosed else { throw CancellationError() }
        if let file { return file }
        let new = try HouseholdFile(url)
        if server != nil {
            try new.startSyncing(appVersion: appVersion)
            try new.forgetLookups(before: now().addingTimeInterval(-Self.recordLifetime))
        }
        file = new
        return new
    }

    // MARK: JSON

    /// The message is only for codes that the app has no text for.
    static let notFound = APIError.rejected(code: "not_found", message: "")

    /// What the rules refuse looks like a refusal of the server.
    static func asking<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let RulesError.Refused(_, code, explanation) {
            throw APIError.rejected(code: code, message: explanation)
        }
    }

    static func write(_ value: some Encodable) throws -> String {
        try String(decoding: JSONEncoder.tinkeeper.encode(value), as: UTF8.self)
    }

    /// Nil is something that does not exist.
    func read<T: Decodable>(_ text: String?) throws -> T {
        guard let text else { throw Self.notFound }
        return try JSONDecoder.tinkeeper.decode(T.self, from: Data(text.utf8))
    }
}

nonisolated extension BarcodeLookup {
    var unavailable: Self {
        Self(code: code, status: .unavailable, itemsPerScan: 1, product: nil, info: nil, suggestedParent: nil)
    }
}

nonisolated extension Bundle {
    /// "1.0 (3)"
    var version: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(version) (\(infoDictionary?["CFBundleVersion"] as? String ?? "?"))"
    }
}
