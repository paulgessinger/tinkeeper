import SwiftUI
import UniformTypeIdentifiers

/// What the settings lead to.
enum SettingsPage: Hashable {
    case products, parent(ParentRoute), locations, countries, licences, licence(Licence)
    /// Only debug builds lead to it.
    case debug
}

struct SettingsView: View {
    let api: any TinkeeperAPI
    /// Leads to the scanner, for a new product of this parent product.
    var onScan: (ParentSummary) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var path: [SettingsPage] = []
    @State private var isLeavingPage = false
    /// For the pages of parent products.
    @State private var locations: [Location] = []
    @State private var user = PageLoader<User>()
    @State private var isSigningOut = false
    @State private var asksToSignOut = false
    @State private var signOutProblem: String?
    @State private var asksToErase = false
    @State private var eraseProblem: String?
    @State private var isEmpty: Bool?
    @State private var isPreparingExport = false
    @State private var exportDocument: HouseholdExportDocument?
    @State private var exportFilename = ""
    @State private var showsExporter = false
    @State private var exportProblem: String?
    @State private var showsImporter = false
    @State private var isImporting = false
    @State private var importResult: TransferImportResult?
    @State private var importProblem: String?

    /// Real household on this iPhone, with or without a server.
    private var localAPI: LocalAPI? { api as? LocalAPI }
    /// Without a server
    private var household: LocalAPI? { localAPI.flatMap { $0.isAlone ? $0 : nil } }

    /// Also while going back to it.
    private var isSettings: Bool { path.isEmpty || (isLeavingPage && path.count == 1) }

    var body: some View {
        NavigationStack(path: $path) {
            settingsForm
                .navigationDestination(for: SettingsPage.self) { page in
                    destination(page).onLeaving { isLeavingPage = $0 && path.last == page }
                }
        }
        .fileExporter(
            isPresented: $showsExporter,
            document: exportDocument,
            contentTypes: [.json],
            defaultFilename: exportFilename,
            onCompletion: handleExport,
            onCancellation: cleanUpExport
        )
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.json], onCompletion: handleImport)
        .alert(
            .settingsImportDone,
            isPresented: Binding { importResult != nil } set: { if !$0 { importResult = nil } },
            presenting: importResult
        ) { _ in
            Button(.commonOk) {}
        } message: { result in
            Text(result.droppedReceiptData ? .settingsImportDoneWithoutReceipts : .settingsImportDoneHint)
        }
        // Not hidden by the pages themselves, for the same reason as in ``StockView``.
        .showsTabBar(isSettings)
        .animation(reducesMotion ? nil : .default, value: isSettings)
        .onChange(of: path) { isLeavingPage = false }
        .onChange(of: model.stockRevision) {
            guard let household else { return }
            Task { isEmpty = try? await household.isEmpty() }
        }
        .onChange(of: changes.deletedParents) { _, deleted in
            path.removeAll { if case let .parent(route) = $0 { deleted.contains(route.id) } else { false } }
        }
    }

    private func handleExport(_ result: Result<URL, any Error>) {
        cleanUpExport()
        if case let .failure(error) = result {
            exportProblem = model.report(error)
        }
    }

    private func handleImport(_ result: Result<URL, any Error>) {
        guard let household else { return }
        switch result {
        case let .success(url):
            importFile(url, into: household)
        case let .failure(error):
            importProblem = model.report(error)
        }
    }

    private var settingsForm: some View {
        Form {
            Section {
                NavigationLink(.productsTitle, value: SettingsPage.products)
                NavigationLink(.locationsTitle, value: SettingsPage.locations)
            }
            if let household { thisPhone(household) } else { account }
            #if DEBUG
            Section { NavigationLink(.settingsDebug, value: SettingsPage.debug) }
            #endif
            Section {
                if household?.products != nil {
                    NavigationLink(.countriesTitle, value: SettingsPage.countries)
                }
                Link(destination: URL(string: "https://world.openfoodfacts.org")!) { Text(verbatim: "Open Food Facts") }
                Link(.settingsDataLicence, destination: URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!)
            } header: {
                Text(.settingsData)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.settingsDataHint)
                    if household != nil { Text(.settingsDataAsked) }
                }
            }
            Section {
                NavigationLink(.settingsLicences, value: SettingsPage.licences)
                LabeledContent(.settingsVersion, value: Bundle.main.version)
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
        .pullToRefresh {
            await model.sync()
            await load()
        }
        .alert(
            .settingsSignOutFailed,
            isPresented: Binding { signOutProblem != nil } set: { if !$0 { signOutProblem = nil } },
            presenting: signOutProblem
        ) { _ in
            Button(.settingsSignOutHere, role: .destructive) { Task { await model.signOut() } }
            Button(.commonCancel, role: .cancel) {}
        } message: { problem in
            Text(.settingsSignOutFailedHint(reason: problem))
        }
    }

    @ViewBuilder private var account: some View {
        Section(.settingsAccount) {
            LabeledContent(.settingsSignedInAs) {
                if let user = user.value {
                    Text(user.name)
                } else if user.problem != nil {
                    Text(.settingsUnknown)
                } else {
                    SkeletonLine(80, .body).skeletonPulse()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(.commonLoading)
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
        if let localAPI { transferSection(localAPI) }
        Section {
            Button(.settingsSignOut, role: .destructive) {
                askToSignOut()
            }
            .disabled(isSigningOut)
            .confirmationDialog(
                .settingsSignOutUnsent(count: unsent), isPresented: $asksToSignOut,
                titleVisibility: .visible
            ) {
                Button(.settingsSignOut, role: .destructive, action: signOut)
            }
        }
    }

    @ViewBuilder private func thisPhone(_ household: LocalAPI) -> some View {
        Section {
            LabeledContent(.settingsKeptOn, value: String(localized: .settingsThisPhone))
        } header: {
            Text(.settingsYourData)
        } footer: {
            Text(.settingsThisPhoneHint)
        }
        Section {
            Button(model.unfinishedServer == nil ? .startConnect : .connectGoOn) { model.connect() }
                .disabled(isImporting)
        } footer: {
            if let server = model.unfinishedServer {
                // Not a link
                Text(verbatim: String(localized: .connectUnfinished(server: ServerAddress.display(server))))
            } else {
                Text(.connectSettingsHint)
            }
        }
        transferSection(household)
        Section {
            Button(.settingsErase, role: .destructive) { asksToErase = true }
                .disabled(isImporting)
                .confirmationDialog(.settingsEraseQuestion, isPresented: $asksToErase, titleVisibility: .visible) {
                    Button(.settingsEraseConfirm, role: .destructive) { erase(household) }
                } message: {
                    Text(.settingsEraseHint)
                }
                .alert(
                    .settingsEraseFailed,
                    isPresented: Binding { eraseProblem != nil } set: { if !$0 { eraseProblem = nil } },
                    presenting: eraseProblem
                ) { _ in
                    Button(.commonOk) {}
                } message: {
                    Text($0)
                }
        }
    }

    @ViewBuilder private func transferSection(_ localAPI: LocalAPI) -> some View {
        Section {
            Button {
                export(localAPI)
            } label: {
                HStack {
                    Text(.settingsExportAction)
                    if isPreparingExport {
                        Spacer()
                        ProgressView().accessibilityHidden(true)
                    }
                }
            }
            .disabled(isPreparingExport)
            .alert(
                .settingsExportFailed,
                isPresented: Binding { exportProblem != nil } set: { if !$0 { exportProblem = nil } },
                presenting: exportProblem
            ) { _ in
                Button(.commonOk) {}
            } message: {
                Text($0)
            }
            if household != nil {
                Button {
                    showsImporter = true
                } label: {
                    HStack {
                        Text(.settingsImportAction)
                        if isImporting {
                            Spacer()
                            ProgressView().accessibilityHidden(true)
                        }
                    }
                }
                .disabled(isImporting || isEmpty != true || model.unfinishedServer != nil)
                .alert(
                    .settingsImportFailed,
                    isPresented: Binding { importProblem != nil } set: { if !$0 { importProblem = nil } },
                    presenting: importProblem
                ) { _ in
                    Button(.commonOk) {}
                } message: {
                    Text($0)
                }
            }
        } header: {
            Text(household != nil ? .settingsExportAndImport : .settingsExport)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(household != nil ? .settingsExportHint : .settingsExportHintServer)
                if household != nil {
                    if model.unfinishedServer != nil {
                        Text(.settingsImportConnecting)
                    } else if let isEmpty {
                        Text(isEmpty ? .settingsImportHint : .settingsImportNeedsEmpty)
                    }
                }
            }
        }
    }

    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .products:
            ProductsView(api: api) { path.append(.parent($0)) }
        case .locations:
            LocationsView(api: api)
        case .countries:
            if let files = household?.products { CountriesView(files: files) }
        case .licences: LicencesView()
        case .debug:
            #if DEBUG
            DebugView()
            #endif
        case let .licence(licence): LicenceView(licence: licence)
        case let .parent(route):
            ParentView(
                api: api, route: route, locations: locations, onScan: onScan,
                onMerged: { path = [.products, .parent(ParentRoute($0))] })
                .id(route)
                .task { await model.loadLocations(from: api) { locations = $0 } }
        }
    }

    private func load() async {
        // Without a server there are no users.
        if let household {
            isEmpty = try? await household.isEmpty()
            return
        }
        await user.load(model) { try await api.me() }
    }

    private func export(_ localAPI: LocalAPI) {
        isPreparingExport = true
        Task {
            defer { isPreparingExport = false }
            do {
                let url = try await localAPI.exportToTemporaryFile()
                cleanUpExport()
                exportDocument = HouseholdExportDocument(url: url)
                exportFilename = "tinkeeper-\(LocalDate(.now)).json"
                showsExporter = true
            } catch {
                exportProblem = model.report(error)
            }
        }
    }

    private func cleanUpExport() {
        if let url = exportDocument?.url {
            try? FileManager.default.removeItem(at: url)
        }
        exportDocument = nil
    }

    private func importFile(_ url: URL, into household: LocalAPI) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let data = try await LocalAPI.readImportFile(at: url)
                let result = try await household.importHousehold(from: data)
                model.stockChanged()
                isEmpty = try? await household.isEmpty()
                importResult = result
            } catch {
                importProblem = model.report(error)
            }
        }
    }

    private func erase(_ household: LocalAPI) {
        Task {
            do {
                try await model.eraseHousehold(household)
            } catch {
                eraseProblem = model.report(error)
            }
        }
    }

    private var unsent: Int { model.syncing?.state.unsent ?? 0 }

    /// Only if something would be lost
    private func askToSignOut() {
        guard unsent > 0 else { return signOut() }
        isSigningOut = true
        Task {
            await model.sync()
            isSigningOut = false
            if unsent > 0 { asksToSignOut = true } else { signOut() }
        }
    }

    private func signOut() {
        isSigningOut = true
        Task {
            defer { isSigningOut = false }
            do {
                try await api.signOut()
                await model.signOut()
            } catch APIError.signedOut {
                await model.signOut()
            } catch {
                signOutProblem = model.report(error)
            }
        }
    }
}
