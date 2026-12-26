import Network
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ZStack {
            if let api = model.api {
                // Pages keep what they know of one household.
                MainView(api: api, model: model).id(model.apiNumber)
            } else {
                SignInView()
            }
        }
        // Stays while the household moves from one to the other.
        .sheet(item: $model.connecting) { ConnectView(connecting: $0) }
    }
}

private struct MainView: View {
    private enum Page: Hashable { case stock, history, settings, scan }

    private struct Scan: Identifiable {
        let id = UUID()
        /// Opened to add a product to this one.
        var parent: ParentSummary?
    }

    let api: any TinkeeperAPI
    let model: AppModel
    @State private var changes: StockChanges
    @State private var page = Page.stock
    @State private var scan: Scan?
    @State private var isSorting = false
    @Environment(\.scenePhase) private var scenePhase

    init(api: any TinkeeperAPI, model: AppModel) {
        self.api = api
        self.model = model
        _changes = State(initialValue: StockChanges(api: api, model: model))
    }

    var body: some View {
        TabView(selection: $page) {
            Tab(.tabStock, systemImage: "square.stack.3d.up", value: .stock) {
                StockView(
                    api: api, onOpenInbox: { isSorting = true }, onScan: { scan = Scan(parent: $0) })
            }
            Tab(.historyTitle, systemImage: "clock", value: .history) {
                HistoryView(api: api, onScan: { scan = Scan(parent: $0) })
            }
            Tab(.settingsTitle, systemImage: "slider.horizontal.3", value: .settings) {
                SettingsView(api: api, onScan: { scan = Scan(parent: $0) })
            }
            Tab(.tabScan, systemImage: "barcode.viewfinder", value: .scan, role: .prominent) {
                Color.clear
            }
        }
        // The scan button opens the scanner over the current page instead of becoming one. The tab bar has
        // switched by then, so the page has to change and go back. Refusing the change would leave it there.
        .onChange(of: page) { old, new in
            guard new == .scan else { return }
            scan = Scan()
            page = old
        }
        .stockChangeProblem(changes, isEnabled: scan == nil && !isSorting)
        .fullScreenCover(item: $scan) {
            model.stockChanged()
        } content: {
            ScannerView(api: api, local: model.local, parentOfNext: $0.parent)
        }
        .sheet(isPresented: $isSorting) {
            model.stockChanged()
        } content: {
            InboxView(api: api, local: model.local)
        }
        // Only one can be over the tabs.
        .onChange(of: model.connecting?.id) { _, new in if new != nil { (scan, isSorting) = (nil, false) } }
        .task {
            for await _ in NWPathMonitor().dropFirst() { await model.sync() }
        }
        .task(id: scenePhase == .active) {
            while scenePhase == .active, !Task.isCancelled {
                await model.sync()
                try? await Task.sleep(for: Syncing.interval)
            }
        }
        .task(id: scenePhase == .active) {
            if scenePhase == .active { await (api as? LocalAPI)?.products?.update() }
        }
        .onChange(of: model.syncing?.state.refused) { _, new in changes.bringBack(new ?? []) }
        // Also for what is shown over the tabs.
        .environment(changes)
    }
}
