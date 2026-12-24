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
        /// Somebody has put something into the household there.
        case occupied
        case matching([PlaceToMatch], [Location])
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

    /// Once every location has one on the server
    func match(_ places: [UUID: UUID]) { start { try await self.run(places) } }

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
        _ matched: [UUID: UUID] = [:], accepted: Shortfall? = nil, isAgain: Bool = false
    ) async throws {
        guard let login else { return }
        if step == .signingIn { step = .loading }
        let other = open(login)
        let wasRefused = try await other.wasRefused()
        // Not sent before it is clear what is there.
        try await other.withdraw()
        let home = try await other.latest()
        switch try await phone.begin(at: login.server, with: home, renames: wasRefused && accepted == nil) {
        case .occupied: return step = .occupied
        case .starts: try await other.withdraw(all: true)
        case .resumes: break
        }
        model.unfinishedServer = login.server
        let places = try await phone.placesToMatch(on: home, settled: other.settled())
        let locations = try await other.stock().locations
        let isMatched = places.allSatisfy { place in locations.contains { $0.id == matched[place.id] } }
        guard isMatched else { return step = .matching(places, locations) }
        guard let ending = try await send(matched, to: other, login, accepted) else {
            // A location that is new on this phone, or gone on the server
            return try await run(matched)
        }
        guard case let .incomplete(shortfall) = ending else { return }
        let hasArrived = try await phone.hasArrived(on: other.current())
        if !isAgain, !hasArrived {
            // Nothing of it is there, so it can start again.
            return try await run(isAgain: true)
        }
        try await other.replace(shortfall.refused)
        step = .incomplete(shortfall)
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
        var hasHistory = true, ending = Ending.changed
        while ending == .changed {
            guard let commands = try await phone.prepare(
                for: other.current(), places: places, settled: other.settled())
            else { return nil }
            while try await other.take(commands) {
                try await showProgress(of: other, total: commands.count)
                try await other.sync()
                guard try await other.syncState().unsent == 0 else { throw SyncError.busy(seconds: 0) }
            }
            try await other.keep(phone.ownLookups())
            model.local?.copyPhotos(to: store(login))
            hasHistory = try await phone.connection()?.hasHistory ?? true
            try Task.checkCancellation()
            ending = try await phone.finishConnection(
                with: other.current(), touched: other.touched(), refused: other.refusedOfPhone(), accepted: accepted)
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
        try await phone.removeConnection()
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
