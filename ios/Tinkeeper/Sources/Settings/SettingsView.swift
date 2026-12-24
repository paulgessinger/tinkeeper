import SwiftUI

struct SettingsView: View {
    let api: any TinkeeperAPI
    /// Leads to the scanner, for a new product of this parent product.
    var onScan: (ParentSummary) -> Void = { _ in }

    private enum Page: Hashable { case products, parent(ParentRoute) }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @State private var path: [Page] = []
    @State private var isLeavingPage = false
    /// For the pages of parent products.
    @State private var locations: [Location] = []
    @State private var user = PageLoader<User>()
    @State private var isSigningOut = false
    @State private var asksToSignOut = false
    @State private var signOutProblem: String?

    /// Also while going back to it.
    private var isSettings: Bool { path.isEmpty || (isLeavingPage && path.count == 1) }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section { NavigationLink(.productsTitle, value: Page.products) }
                Section(.settingsAccount) {
                    LabeledContent(.settingsSignedInAs) {
                        if let user = user.value {
                            Text(user.name)
                        } else if user.problem != nil {
                            Text(.settingsUnknown)
                        } else {
                            SkeletonLine(80, .body).skeletonPulse().accessibilityLabel(.commonLoading)
                        }
                    }
                    LabeledContent(
                        .settingsServer,
                        value: model.server.map(ServerAddress.display) ?? String(localized: .settingsExampleData))
                }
                if let problem = user.problem {
                    Section {
                        Text(problem).foregroundStyle(Theme.attention)
                        Button(.commonTryAgain) { Task { await load() } }
                    }
                }
                Section {
                    Button(.settingsSignOut, role: .destructive) {
                        if model.unsentScans > 0 { asksToSignOut = true } else { signOut() }
                    }
                    .disabled(isSigningOut)
                    .confirmationDialog(
                        .settingsSignOutScans(count: model.unsentScans), isPresented: $asksToSignOut,
                        titleVisibility: .visible
                    ) {
                        Button(.settingsSignOut, role: .destructive, action: signOut)
                    }
                }
                Section {
                    Link(destination: URL(string: "https://world.openfoodfacts.org")!) { Text(verbatim: "Open Food Facts") }
                    Link(.settingsDataLicence, destination: URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!)
                } header: {
                    Text(.settingsData)
                } footer: {
                    Text(.settingsDataHint)
                }
                Section {
                    LabeledContent(.settingsVersion, value: Self.version)
                } footer: {
                    HStack {
                        Spacer()
                        AppMark(size: 44)
                        Spacer()
                    }
                    .padding(.top, 24)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(.settingsTitle)
            .pageTitleStyle()
            .toolbar { PageTitle(text: .settingsTitle) }
            .task { await load() }
            .pullToRefresh { await load() }
            .alert(
                .settingsSignOutFailed,
                isPresented: Binding { signOutProblem != nil } set: { if !$0 { signOutProblem = nil } },
                presenting: signOutProblem
            ) { _ in
                Button(.settingsSignOutHere, role: .destructive) { model.signedOut() }
                Button(.commonCancel, role: .cancel) {}
            } message: { problem in
                Text(.settingsSignOutFailedHint(reason: problem))
            }
            .navigationDestination(for: Page.self) { page in
                destination(page).onLeaving { isLeavingPage = $0 && path.last == page }
            }
        }
        // Not hidden by the pages themselves, for the same reason as in ``StockView``.
        .showsTabBar(isSettings)
        .animation(.default, value: isSettings)
        .onChange(of: path) { isLeavingPage = false }
        .onChange(of: changes.deletedParents) { _, deleted in
            path.removeAll { if case let .parent(route) = $0 { deleted.contains(route.id) } else { false } }
        }
    }

    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .products:
            ProductsView(api: api) { path.append(.parent($0)) }
        case let .parent(route):
            ParentView(
                api: api, route: route, locations: locations, onScan: onScan,
                onMerged: { path = [.products, .parent(ParentRoute($0))] })
                .id(route)
                .task { await model.loadLocations(from: api) { locations = $0 } }
        }
    }

    private func load() async {
        await user.load(model, .user) { try await api.me() }
    }

    private func signOut() {
        isSigningOut = true
        Task {
            defer { isSigningOut = false }
            do {
                try await api.signOut()
                model.signedOut()
            } catch APIError.signedOut {
                model.signedOut()
            } catch {
                signOutProblem = model.report(error)
            }
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(version) (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}
