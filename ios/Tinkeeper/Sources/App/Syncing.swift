import Foundation
import Observation

/// Keeps this phone and the server the same, and says how that goes. Pages never wait for it.
@Observable
final class Syncing {
    /// While the app is in front
    static let interval: Duration = .seconds(30)
    /// How old something may be before it is worth a word that the server takes its time.
    private static let lifetime: TimeInterval = 60

    private(set) var state = SyncState()
    private(set) var problem: String?
    private var isOffline = false
    private var isSlow = false

    let api: LocalAPI
    @ObservationIgnored private let onNews: () -> Void
    /// Returns what to tell the user.
    @ObservationIgnored private let onProblem: (any Error) -> String?
    @ObservationIgnored private var listening: Task<Void, Never>?

    init(_ api: LocalAPI, onNews: @escaping () -> Void, onProblem: @escaping (any Error) -> String?) {
        self.api = api
        self.onNews = onNews
        self.onProblem = onProblem
        listening = Task { [weak self, happenings = api.happenings] in
            for await happening in happenings {
                guard let self else { return }
                switch happening {
                case .news: self.onNews()
                case .sent: await updateState()
                case .queued:
                    await updateState()
                    // Not waiting for the end: more may come up, which joins in.
                    Task { await self.sync() }
                }
            }
        }
    }

    func stop() { listening?.cancel() }

    /// What to say above every page. Nil before there is anything to show, as the pages then say why.
    var notice: PageNotice? {
        guard let date = state.syncedAt else { return nil }
        if isOffline { return .old(date, isOffline: true, unsent: state.unsent) }
        if let problem { return .problem(problem, unsent: state.unsent) }
        guard isSlow, Date.now.timeIntervalSince(date) > Self.lifetime else { return nil }
        return .old(date, isOffline: false, unsent: state.unsent)
    }

    func sync() async {
        let slow = Task {
            try await Task.sleep(for: .milliseconds(500))
            isSlow = true
        }
        do {
            try await api.sync()
            (problem, isOffline) = (nil, false)
        } catch {
            if let message = onProblem(error) {
                (problem, isOffline) = (message, (error as? APIError)?.isUnreachable == true)
            }
        }
        slow.cancel()
        isSlow = false
        await updateState()
    }

    func updateState() async {
        guard let new = try? await api.syncState(), new != state else { return }
        state = new
    }
}
