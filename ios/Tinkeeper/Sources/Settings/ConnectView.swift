import AuthenticationServices
import SwiftUI

/// Takes the household of this iPhone to a server, in a sheet over everything.
struct ConnectView: View {
    let connecting: Connecting

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var places: [UUID: UUID] = [:]
    @State private var asksToCancel = false
    @State private var asksToFinish = false
    @State private var cancelProblem: String?

    var body: some View {
        NavigationStack {
            page
                .navigationTitle(isMatching ? .locationsTitle : .connectTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .interactiveDismissDisabled(isFinished)
        .task { connecting.goOn() }
        // The system stops requests of an app that is not in front.
        .onChange(of: scenePhase) { if scenePhase == .active, connecting.problem != nil { connecting.goOn() } }
        .onDisappear { Task { await connecting.close() } }
        .confirmationDialog(.connectCancelQuestion, isPresented: $asksToCancel, titleVisibility: .visible) {
            Button(.connectCancel, role: .destructive, action: cancel)
        } message: {
            Text(.connectCancelHint)
        }
        .confirmationDialog(.connectAnywayQuestion, isPresented: $asksToFinish, titleVisibility: .visible) {
            Button(.connectAnyway, role: .destructive) { connecting.finishAnyway() }
        } message: {
            Text(.connectAnywayHint)
        }
        .alert(
            .connectCancelFailed, isPresented: Binding { cancelProblem != nil } set: { if !$0 { cancelProblem = nil } },
            presenting: cancelProblem
        ) { _ in
            Button(.commonOk) {}
        } message: {
            Text($0)
        }
    }

    private var isFinished: Bool { if case .finished = connecting.step { true } else { false } }

    private var isMatching: Bool { if case .matching = connecting.step { true } else { false } }

    @ViewBuilder private var page: some View {
        switch connecting.step {
        case .signingIn: ConnectSignIn(connecting: connecting, cancel: { asksToCancel = true })
        case .loading:
            waiting(title: .connectLoading) { ProgressView().controlSize(.large) }
        case .occupied:
            ConnectMessage(icon: "tray.full", title: .connectOccupied, text: .connectOccupiedHint) {
                if let problem = connecting.problem { Text(problem).foregroundStyle(Theme.attention) }
                Button(.commonTryAgain) { connecting.goOn() }
                    .buttonStyle(PillStyle(kind: .tint, height: 50, isWide: true))
                    .disabled(connecting.isBusy)
                cancelButton
            }
        case let .matching(from, to): matching(from, to)
        case let .sending(progress):
            waiting(title: .connectSending) {
                switch progress {
                case let .products(done, all):
                    ProgressView(value: Double(done), total: Double(all)) { Text(.connectProducts(done: done, all: all)) }
                case let .changes(done, all):
                    ProgressView(value: Double(done), total: Double(all)) { Text(.connectChanges(done: done, all: all)) }
                }
            }
        case let .incomplete(shortfall): incomplete(shortfall)
        case let .finished(hasHistory, isComplete):
            ConnectMessage(
                icon: "checkmark.circle", title: .connectFinished,
                text: !isComplete ? .connectFinishedIncomplete
                    : hasHistory ? .connectFinishedHint : .connectFinishedWithoutHistory
            ) {
                Button(.commonDone) { dismiss() }.buttonStyle(PillStyle(kind: .tint, height: 50, isWide: true))
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if !isFinished {
            ToolbarItem(placement: .cancellationAction) {
                Button(.commonClose, systemImage: "xmark") { dismiss() }
            }
        }
        if isMatching {
            ToolbarItem(placement: .confirmationAction) {
                let isEnabled = canMatch && !connecting.isBusy
                Button { connecting.match(places) } label: {
                    Text(.connectButton).foregroundStyle(isEnabled ? Theme.onTint : Theme.secondary)
                }
                .buttonStyle(.glassProminent)
                .disabled(!isEnabled)
            }
        }
    }

    private var cancelButton: some View {
        Button(.connectCancel) { asksToCancel = true }.buttonStyle(PillStyle(kind: .quiet, height: 50, isWide: true))
    }

    private func cancel() {
        Task {
            do {
                try await connecting.cancel()
                dismiss()
            } catch {
                cancelProblem = error.localizedDescription
            }
        }
    }

    /// Or what went wrong
    private func waiting(title: LocalizedStringResource, @ViewBuilder progress: () -> some View) -> some View {
        ConnectMessage(
            icon: connecting.problem == nil ? "arrow.up.circle" : "exclamationmark.triangle",
            title: connecting.problem == nil ? title : .connectPaused, text: .connectSendingHint
        ) {
            if let problem = connecting.problem {
                Text(problem).foregroundStyle(Theme.attention)
                Button(.commonTryAgain) { connecting.goOn() }
                    .buttonStyle(PillStyle(kind: .tint, height: 50, isWide: true))
                cancelButton
            } else {
                progress().monospacedDigit().tint(Theme.tint)
            }
        }
    }

    private func incomplete(_ shortfall: Shortfall) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(.connectIncomplete, systemImage: "exclamationmark.triangle")
                        .font(.headline)
                        .foregroundStyle(Theme.attention)
                        .accessibilityAddTraits(.isHeader)
                    Text(.connectIncompleteHint).foregroundStyle(Theme.secondary)
                    if let problem = connecting.problem { Text(problem).foregroundStyle(Theme.attention) }
                }
            }
            // The lists can be long.
            Section {
                Button(.connectAnyway) { asksToFinish = true }
                Button(.connectCancel, role: .destructive) { asksToCancel = true }
            }
            if !shortfall.differences.isEmpty {
                Section(.connectDifferences) {
                    ForEach(shortfall.differences) { it in
                        incomplete(Text(it.name), Text(.connectCounts(here: it.here, there: it.there)))
                    }
                }
            }
            if !shortfall.refused.isEmpty {
                Section(.refusedTitle) {
                    ForEach(shortfall.refused) { incomplete(Text($0.title), Text($0.reason)) }
                }
            }
        }
        .disabled(connecting.isBusy)
    }

    private func incomplete(_ what: Text, _ why: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            what
            why.font(.subheadline).foregroundStyle(Theme.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Matching the locations

    private var canMatch: Bool {
        guard case let .matching(from, _) = connecting.step else { return false }
        return from.allSatisfy { places[$0.id] != nil }
    }

    private func matching(_ from: [PlaceToMatch], _ to: [Location]) -> some View {
        Form {
            if let problem = connecting.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
            }
            Section {
                ForEach(from) { place in
                    Picker(selection: $places[place.id]) {
                        if places[place.id] == nil { Text(.connectChoose).tag(UUID?.none) }
                        ForEach(to) { Text($0.name).tag(UUID?.some($0.id)) }
                    } label: {
                        Text(place.name)
                        Text(.scanItems(count: place.count))
                    }
                }
            } header: {
                Text(.connectLocationsHint)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .textCase(nil)
                    .padding(.bottom, 8)
            } footer: {
                Text(.connectLocationsTogether)
            }
            Section {
                if let server = connecting.server {
                    Link(.connectLocationsAdd, destination: server.appending(path: "settings"))
                }
                Button(.connectLocationsAgain) { connecting.goOn() }
            } footer: {
                Text(.connectLocationsAdmin)
            }
            Section { Button(.connectCancel, role: .destructive) { asksToCancel = true } }
        }
        .disabled(connecting.isBusy)
        .onChange(of: Lists(from: from, to: to), initial: true) { _, lists in
            for place in lists.from {
                let chosen = places[place.id] ?? place.same
                places[place.id] = lists.to.contains { $0.id == chosen } ? chosen : place.same
            }
        }
    }

    private struct Lists: Equatable {
        let from: [PlaceToMatch]
        let to: [Location]
    }
}

private struct ConnectSignIn: View {
    let connecting: Connecting
    let cancel: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var browser
    @State private var address = ""
    @State private var isSigningIn = false
    @State private var problem: String?

    var body: some View {
        Form {
            if let problem = problem ?? connecting.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
            }
            Section {
                TextField(.signinAddress, text: $address, prompt: Text(verbatim: "tinkeeper.example.org"))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit(signIn)
            } header: {
                Text(.signinAddress)
            } footer: {
                Text(.connectHint)
            }
            Section {
                Button(action: signIn) {
                    HStack {
                        Text(.signinButton)
                        Spacer()
                        if isSigningIn { ProgressView() }
                    }
                }
                .disabled(isSigningIn || address.trimmed.isEmpty)
            }
            // Until then, closing is enough.
            if model.unfinishedServer != nil {
                Section { Button(.connectCancel, role: .destructive, action: cancel) }
            }
        }
        .onChange(of: connecting.server, initial: true) { _, server in
            if let server { address = ServerAddress.display(server) }
        }
    }

    private func signIn() {
        guard !isSigningIn else { return }
        problem = nil
        isSigningIn = true
        Task {
            defer { isSigningIn = false }
            do {
                let server = try ServerAddress.parse(address)
                // This page can be closed before the server has answered.
                guard let session = try await browser.signIn(to: server), model.connecting === connecting else { return }
                try await connecting.signedIn(to: server, with: session)
            } catch {
                problem = model.report(error) ?? String(localized: .signinFailed)
            }
        }
    }
}

/// Something large to look at, what is going on, and what can be done
private struct ConnectMessage<Actions: View>: View {
    let icon: String
    let title: LocalizedStringResource
    let text: LocalizedStringResource
    @ViewBuilder let actions: Actions

    var body: some View {
        GeometryReader { area in
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: icon).font(.system(size: 52)).foregroundStyle(Theme.tint).accessibilityHidden(true)
                    Text(title).font(.wide(.title2)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                    Text(text).foregroundStyle(Theme.secondary)
                    VStack(spacing: 10) { actions }.padding(.top, 14)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Theme.background)
    }
}
