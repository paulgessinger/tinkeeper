import AuthenticationServices
import SwiftUI

/// Takes the household of this iPhone to a server, in a sheet over everything.
struct ConnectView: View {
    let connecting: Connecting

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var places: [UUID: UUID] = [:]
    @State private var food: Food?
    @State private var asksToCancel = false
    @State private var asksToFinish = false
    @State private var cancelProblem: String?

    var body: some View {
        NavigationStack {
            page
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .interactiveDismissDisabled(isFinished)
        .task { connecting.goOn() }
        // The system stops requests of an app that is not in front.
        .onChange(of: scenePhase) { if scenePhase == .active, connecting.problem != nil { connecting.goOn() } }
        .onChange(of: connecting.problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .onDisappear { Task { await connecting.close() } }
        .confirmationDialog(.connectCancelQuestion, isPresented: $asksToCancel, titleVisibility: .visible) {
            Button(.connectCancel, role: .destructive, action: cancel)
        } message: {
            Text(.connectCancelHint)
        }
        .confirmationDialog(.connectAnywayQuestion, isPresented: $asksToFinish, titleVisibility: .visible) {
            Button(.connectAnyway, role: .destructive) { connecting.finishAnyway() }
        } message: {
            Text(isOnlyUnclear ? .connectUnclearHint : .connectAnywayHint)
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

    /// Short enough beside the button
    private var title: LocalizedStringResource {
        isMatching ? .locationsTitle : preview != nil ? .connectHousehold : .connectTitle
    }

    private var isFinished: Bool { if case .finished = connecting.step { true } else { false } }

    private var isMatching: Bool { if case .matching = connecting.step { true } else { false } }

    private var preview: MergePreview? { if case let .asking(preview, _) = connecting.step { preview } else { nil } }

    @ViewBuilder private var page: some View {
        switch connecting.step {
        case .signingIn: ConnectSignIn(connecting: connecting, cancel: { asksToCancel = true })
        case .loading:
            waiting(title: .connectLoading) { ProgressView().controlSize(.large) }
        case let .matching(from, to): matching(from, to)
        case let .asking(preview, hasChanged):
            ConnectQuestion(
                preview: preview, hasChanged: hasChanged, problem: connecting.problem, food: $food,
                cancel: { asksToCancel = true }
            )
            .disabled(connecting.isBusy)
        case .withoutHistory:
            ConnectMessage(
                icon: "clock.arrow.circlepath", title: .connectWithoutHistory, text: .connectWithoutHistoryHint
            ) {
                if let problem = connecting.problem {
                    Text(problem).foregroundStyle(Theme.attention)
                }
                Button(.connectButton) { connecting.connectWithoutHistory() }
                    .buttonStyle(PillStyle(kind: .tint, height: 50, isWide: true))
                    .disabled(connecting.isBusy)
                cancelButton
                    .disabled(connecting.isBusy)
            }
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
        if isMatching || preview != nil {
            ToolbarItem(placement: .confirmationAction) {
                let isEnabled = (canMatch || canMerge) && !connecting.isBusy
                Button(action: connect) {
                    Text(.connectButton).foregroundStyle(isEnabled ? Theme.onTint : Theme.secondary)
                }
                .buttonStyle(.glassProminent)
                .disabled(!isEnabled)
            }
        }
    }

    private var canMerge: Bool { preview.map { food != nil || !$0.isQuestion } ?? false }

    private func connect() {
        // If both are the same, the answer does not matter now. Later, it is the one that never counts twice.
        if preview != nil { connecting.merge(food ?? .same) } else { connecting.match(places) }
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
                progress().monospacedDigit().multilineTextAlignment(.leading).tint(Theme.tint)
            }
        }
    }

    /// Everything has arrived, but some counts have to be looked at.
    private var isOnlyUnclear: Bool {
        guard case let .incomplete(shortfall) = connecting.step else { return false }
        return shortfall.refused.isEmpty && shortfall.differences.allSatisfy { $0.isUnclear == true }
    }

    private func incomplete(_ shortfall: Shortfall) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(isOnlyUnclear ? .connectUnclear : .connectIncomplete, systemImage: "exclamationmark.triangle")
                        .font(.headline)
                        .foregroundStyle(Theme.attention)
                        .accessibilityAddTraits(.isHeader)
                    Text(isOnlyUnclear ? .connectUnclearHint : .connectIncompleteHint).foregroundStyle(Theme.secondary)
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
                        incomplete(Text(it.name), Text(it.counts))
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
                        // First, as a long list or large text would hide it.
                        if isMissing(place, in: to) {
                            Text(.connectLocationNew(name: place.name)).tag(UUID?.some(place.id))
                            Divider()
                        }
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
            Section { Button(.connectCancel, role: .destructive) { asksToCancel = true } }
        }
        .disabled(connecting.isBusy)
        .onChange(of: Lists(from: from, to: to), initial: true) { _, lists in
            for place in lists.from {
                let chosen = places[place.id] ?? place.same
                let isNew = chosen == place.id && isMissing(place, in: lists.to)
                places[place.id] = isNew || lists.to.contains { $0.id == chosen } ? chosen : place.same
            }
        }
    }

    /// Then it can be added there, and stands for itself until it is.
    private func isMissing(_ place: PlaceToMatch, in locations: [Location]) -> Bool {
        place.same == nil && !locations.contains { $0.id == place.id }
    }

    private struct Lists: Equatable {
        let from: [PlaceToMatch]
        let to: [Location]
    }
}

private extension Shortfall.Difference {
    var counts: LocalizedStringResource {
        // With a server that had something before, only what has come from here can be compared.
        isUnclear == false ? .connectArrived(wanted: here, arrived: there) : .connectCounts(here: here, there: there)
    }
}

/// Whether it is the same food, and what will happen, before anything is sent
private struct ConnectQuestion: View {
    let preview: MergePreview
    let hasChanged: Bool
    let problem: String?
    @Binding var food: Food?
    let cancel: () -> Void

    private var outcome: MergeOutcome? { food.map { preview[$0] } ?? (preview.isQuestion ? nil : preview.same) }

    var body: some View {
        Form {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
            } else if hasChanged {
                Label(.connectAskAgain, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
            }
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.connectOccupied).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(.connectOccupiedHint).foregroundStyle(Theme.secondary)
                }
            }
            if preview.isQuestion {
                Section {
                    choice(.same, .connectSame, .connectSameHint)
                    choice(.other, .connectOther, .connectOtherHint)
                } header: {
                    Text(.connectQuestion)
                } footer: {
                    Text(.connectQuestionHint)
                }
            }
            if let outcome { result(outcome) }
            Section { Button(.connectCancel, role: .destructive, action: cancel) }
        }
    }

    private func choice(
        _ food: Food, _ title: LocalizedStringResource, _ hint: LocalizedStringResource
    ) -> some View {
        Button { self.food = food } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: self.food == food ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(self.food == food ? Theme.tint : Theme.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Theme.ink)
                    Text(hint).font(.subheadline).foregroundStyle(Theme.secondary)
                }
            }
        }
        .accessibilityAddTraits(self.food == food ? .isSelected : [])
    }

    @ViewBuilder private func result(_ outcome: MergeOutcome) -> some View {
        let clear = outcome.products.filter { !$0.isUnclear }
        let new = clear.filter { $0.origin == .new }, known = clear.filter { $0.origin == .known }
        let sent = clear.filter { $0.origin == .phone }, unclear = outcome.products.filter(\.isUnclear)
        Section(.connectResult) {
            LabeledContent(.connectNew) { Text(new.count, format: .number) }
            LabeledContent(.connectKnown) { Text(known.count, format: .number) }
            if outcome.inbox > 0 { LabeledContent(.connectInbox) { Text(outcome.inbox, format: .number) } }
            LabeledContent(.connectTotal) { counts(outcome.total, outcome.totalAfter) }
        }
        products(.connectUnclear, unclear, footer: .connectUnclearHint)
        products(.connectNew, new)
        products(.connectKnown, known)
        products(.connectSent, sent)
    }

    @ViewBuilder private func products(
        _ title: LocalizedStringResource, _ products: [MergeOutcome.Product], footer: LocalizedStringResource? = nil
    ) -> some View {
        if !products.isEmpty {
            Section {
                ForEach(products) { product in
                    LabeledContent {
                        counts(product.there, product.after)
                    } label: {
                        Text([product.brand, product.name].compactMap(\.self).joined(separator: " "))
                        if product.origin != .new { Text(.connectHere(count: product.here)) }
                    }
                }
            } header: {
                Text(title)
            } footer: {
                if let footer { Text(footer) }
            }
        }
    }

    private func counts(_ before: Int, _ after: Int) -> some View {
        Text(before == after ? .connectCountStays(count: after) : .connectCountBecomes(before: before, after: after))
            .monospacedDigit()
            .foregroundStyle(before == after ? Theme.secondary : Theme.ink)
            .accessibilityLabel(
                before == after
                    ? .connectCountStaysSpoken(count: after)
                    : .connectCountBecomesSpoken(after: after, before: before))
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
                        if isSigningIn { ProgressView().accessibilityHidden(true) }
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
        .onChange(of: problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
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
