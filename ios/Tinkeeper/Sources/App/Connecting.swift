import Foundation
import Observation

/// Takes the household of this iPhone to a server, for ``ConnectView``. It can stop and go on at any point: what is done
/// is in the two databases, see ``Connection``.
@Observable
final class Connecting: Identifiable {
    enum Step: Equatable {
        case signingIn
        /// Finding out what the server has
        case loading
        case matching([PlaceToMatch], [Location])
        /// There is something in the household on the server already. If it `hasChanged`, the answer was for how it was
        /// before.
        case asking(MergePreview, hasChanged: Bool)
        /// The household was imported, so only what is there now can go to the server.
        case withoutHistory
        case sending(Progress)
        /// The server has answered everything, but does not have all of it.
        case incomplete(Shortfall)
        case finished(hasHistory: Bool, isComplete: Bool = true)
    }

    enum Progress: Equatable {
        /// The server finds out what the products are.
        case products(Int, of: Int)
        case changes(Int, of: Int)
    }

    private(set) var step = Step.signingIn
    private(set) var problem: String?
    private(set) var isBusy = false
    /// To sign in to, if it is known
    private(set) var server: URL?

    @ObservationIgnored private let phone: LocalAPI
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private var login: PendingLogin?
    @ObservationIgnored private var other: LocalAPI?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var listening: Task<Void, Never>?
    /// While something is asked
    @ObservationIgnored private var places: [UUID: UUID] = [:]
    /// The ids on the server for locations that are added there, so that trying again does not add another one.
    @ObservationIgnored private var newPlaces: [UUID: UUID] = [:]
    /// Counts that nobody can know, as somebody has seen before.
    @ObservationIgnored private var unclear: Shortfall?

    /// `suggested` comes from a link, and does not change where a household is already on its way to.
    init(_ phone: LocalAPI, model: AppModel, suggested: URL? = nil) {
        self.phone = phone
        self.model = model
        login = try? model.store?.pendingLogin()
        // Left behind, or of a household that is on another iPhone by now
        if model.unfinishedServer == nil { login = nil }
        server = login?.server ?? model.unfinishedServer ?? suggested
        if login != nil { step = .loading }
    }

    func suggest(_ server: URL) {
        if step == .signingIn, model.unfinishedServer == nil { self.server = server }
    }

    func signedIn(to server: URL, with session: Session) async throws {
        await close()
        let login = PendingLogin(server: server, session: session)
        try model.store?.save(login)
        if try await phone.connection() == nil { try await phone.startConnection(to: server) }
        self.login = login
        self.server = server
        model.unfinishedServer = server
        goOn()
    }

    /// From wherever it was.
    func goOn() { start { try await self.run() } }

    /// Once every location has one on the server. One that is to be added there has its own id.
    func match(_ places: [UUID: UUID]) { start { try await self.run(places) } }

    /// Sends what was shown.
    func merge(_ food: Food) {
        guard case let .asking(preview, _) = step else { return }
        start { try await self.run(self.places, answer: (food, preview[food])) }
    }

    /// Connects without taking the history along, after somebody has confirmed that.
    func connectWithoutHistory() {
        guard step == .withoutHistory else { return }
        start { try await self.run(self.places, confirmsWithoutHistory: true) }
    }

    /// Without what the server does not have, which somebody has seen.
    func finishAnyway() {
        guard case let .incomplete(shortfall) = step else { return }
        start { try await self.run(accepted: shortfall) }
    }

    private func start(_ body: @escaping () async throws -> Void) {
        guard task == nil, login != nil else { return }
        (problem, isBusy) = (nil, true)
        task = Task {
            defer { (task, isBusy) = (nil, false) }
            do {
                try await body()
            } catch is CancellationError {
            } catch APIError.signedOut {
                login = nil
                try? model.store?.removePendingLogin()
                step = .signingIn
                problem = String(localized: .signinEnded)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func run(
        _ chosen: [UUID: UUID] = [:], answer: (food: Food, to: MergeOutcome)? = nil, accepted: Shortfall? = nil,
        confirmsWithoutHistory: Bool = false, isAgain: Bool = false
    ) async throws {
        guard let login else { return }
        if step == .signingIn { step = .loading }
        let other = open(login)
        let wasRefused = try await other.wasRefused()
        // Not sent before it is clear what is there.
        try await other.withdraw()
        var home = try await other.latest()
        let beginning = try await phone.begin(at: login.server, with: home, renames: wasRefused && accepted == nil)
        if beginning != .resumes { try await other.withdraw(all: true) }
        model.unfinishedServer = login.server
        let hasHistory = try await phone.hasHistory()
        let isMerging = try await phone.isMerging(), merges = isMerging || beginning == .merges || !hasHistory
        let toMatch = try await phone.placesToMatch(on: home, settled: other.settled(), merging: merges)
        let locations = try await other.stock().locations
        let (matched, new) = matched(toMatch, chosen, locations)
        let isMatched = toMatch.allSatisfy { place in (locations + new).contains { $0.id == matched[place.id] } }
        guard isMatched else { return step = .matching(toMatch, locations) }
        if beginning == .merges {
            // They are only added once somebody has seen what will happen.
            let preview = try await phone.preview(on: LocalAPI.adding(new, to: home), places: matched)
            guard let answer, preview[answer.food] == answer.to else {
                places = chosen
                return step = .asking(preview, hasChanged: answer != nil)
            }
            unclear = Shortfall(unclear: answer.to)
        } else if beginning == .starts, !hasHistory, !confirmsWithoutHistory {
            places = chosen
            return step = .withoutHistory
        }
        if !new.isEmpty {
            home = try await other.add(new)
            // Somebody else can have been faster with a name, or have deleted one again.
            if new.contains(where: { home.location(id: $0.id) == nil }) {
                newPlaces = [:]
                return try await run(chosen, answer: answer, confirmsWithoutHistory: confirmsWithoutHistory)
            }
        }
        if beginning == .merges, let answer {
            try await phone.startMerging(answer.food, places: matched)
        } else if beginning == .starts, !hasHistory {
            try await phone.startMerging(.other, places: matched)
        }
        guard let ending = try await send(matched, to: other, login, accepted) else {
            // A location that is new on this phone, or gone on the server
            return try await run(matched)
        }
        guard case let .incomplete(shortfall) = ending else { return }
        if !isAgain, !merges, try await !phone.hasArrived(on: other.current()) {
            // Nothing of it is there, so it can start again.
            return try await run(isAgain: true)
        }
        try await other.replace(shortfall.refused)
        step = .incomplete(shortfall)
    }

    /// With the ids that new locations have on the server, and those that are not there yet.
    private func matched(
        _ toMatch: [PlaceToMatch], _ chosen: [UUID: UUID], _ locations: [Location]
    ) -> ([UUID: UUID], new: [Location]) {
        var matched = chosen, new: [Location] = []
        for place in toMatch where chosen[place.id] == place.id {
            let id = newPlaces[place.id, default: UUID()]
            if !locations.contains(where: { $0.id == id }) {
                // Somebody else has added it meanwhile.
                if let same = place.same {
                    matched[place.id] = same
                    continue
                }
                new.append(Location(id: id, name: place.name))
            }
            (newPlaces[place.id], matched[place.id]) = (id, id)
        }
        return (matched, new)
    }

    /// Nil if a location is needed that is not matched.
    private func send(
        _ places: [UUID: UUID], to other: LocalAPI, _ login: PendingLogin, _ accepted: Shortfall?
    ) async throws -> Ending? {
        let codes = try await phone.codesToLookUp()
        for start in stride(from: 0, to: codes.count, by: 4) {
            step = .sending(.products(start, of: codes.count))
            try await other.ask(for: Array(codes[start..<min(start + 4, codes.count)]))
        }
        var hasHistory = true, merges = false, ending = Ending.changed, tries = 0
        while ending == .changed {
            tries += 1
            let isLast = accepted != nil || tries > Self.mostTries
            guard let commands = try await phone.prepare(
                for: other.current(), places: places, settled: other.settled(), isLast: isLast)
            else { return nil }
            while try await other.take(commands) {
                try await showProgress(of: other, total: commands.count)
                try await other.sync()
                guard try await other.syncState().unsent == 0 else { throw SyncError.busy(seconds: 0) }
            }
            try await other.keep(phone.ownLookups())
            model.local?.copyPhotos(to: store(login))
            if let connection = try await phone.connection() {
                (hasHistory, merges) = (connection.hasHistory, connection.merging != nil)
            }
            try Task.checkCancellation()
            ending = try await phone.finishConnection(
                with: other.current(), touched: other.touched(), refused: other.refusedOfPhone(),
                accepted: accepted ?? unclear, isLast: isLast)
        }
        if merges {
            // What is not missing was made good. The others are listed with the stock later.
            var missing = accepted
            if case let .incomplete(shortfall) = ending { missing = shortfall }
            try? await other.forgetRefusedOfPhone(except: missing?.refused ?? [])
        }
        guard ending == .finished else { return ending }
        // From here on the household on this phone is out of date, so nothing may wait or fail.
        self.other = nil
        listening?.cancel()
        model.connected(login)
        step = .finished(hasHistory: hasHistory, isComplete: accepted == nil)
        try? await other.close()
        return ending
    }

    /// Others can be faster now and then, but not always.
    private static let mostTries = 3

    private func open(_ login: PendingLogin) -> LocalAPI {
        if let other { return other }
        let new = model.api(for: login.server, token: login.session.token, in: store(login))
        other = new
        listening = Task { [weak self, happenings = new.happenings] in
            for await happening in happenings where happening == .sent {
                guard let self, case let .sending(.changes(_, total)) = self.step else { continue }
                try? await self.showProgress(of: new, total: total)
            }
        }
        return new
    }

    private func store(_ login: PendingLogin) -> LocalStore {
        .beside(server: login.server, user: login.session.user.id.uuidString, in: model.stores)
    }

    private func showProgress(of other: LocalAPI, total: Int) async throws {
        guard total > 0 else { return }
        let unsent = try await other.syncState().unsent
        step = .sending(.changes(total - unsent, of: total))
    }

    // MARK: Stopping

    /// Until somebody goes on with it.
    func close() async {
        task?.cancel()
        let old = other
        (other, listening) = (nil, nil)
        try? await old?.close()
        await task?.value
    }

    /// For good. What the server has got stays there, and everything stays here.
    func cancel() async throws {
        await close()
        if case .finished = step { return }
        try await phone.stopConnection()
        await forget()
    }

    /// What was only needed for connecting
    func forget() async {
        model.unfinishedServer = nil
        guard let login else { return }
        self.login = nil
        try? model.store?.removePendingLogin()
        let store = store(login), api = model.api(for: login.server, token: login.session.token, in: store)
        try? await api.withdraw(all: true)
        // Somebody can have been signed in there before, and have left changes for the next time.
        let isEmpty = try? await api.syncState().unsent == 0
        try? await api.close()
        if isEmpty == true { store.remove() }
        // The server can take its time.
        Task { try? await api.signOut() }
    }
}
