import Network
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let api = model.api {
            MainView(api: api, model: model)
        } else {
            SignInView()
        }
    }
}

private struct MainView: View {
    private enum Page: Hashable { case stock, history, settings, scan }

    let api: any TinkeeperAPI
    let model: AppModel
    @State private var changes: StockChanges
    @State private var page = Page.stock
    @State private var isScanning = false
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
                StockView(api: api, onOpenInbox: { isSorting = true }, onOpenScanner: { isScanning = true })
            }
            Tab(.historyTitle, systemImage: "clock", value: .history) {
                HistoryView(api: api)
            }
            Tab(.settingsTitle, systemImage: "slider.horizontal.3", value: .settings) {
                SettingsView(api: api)
            }
            Tab(.tabScan, systemImage: "barcode.viewfinder", value: .scan, role: .prominent) {
                Color.clear
            }
        }
        // The scan button opens the scanner over the current page instead of becoming one. The tab bar has
        // switched by then, so the page has to change and go back. Refusing the change would leave it there.
        .onChange(of: page) { old, new in
            guard new == .scan else { return }
            isScanning = true
            page = old
        }
        .stockChangeProblem(changes, isEnabled: !isScanning)
        .fullScreenCover(isPresented: $isScanning) {
            model.stockChanged()
        } content: {
            ScannerView(api: api, local: model.local)
        }
        .sheet(isPresented: $isSorting) {
            model.stockChanged()
        } content: {
            InboxView(api: api)
        }
        .task {
            for await _ in NWPathMonitor().dropFirst() { model.connectionMayBeBack() }
        }
        .onChange(of: scenePhase) { _, new in
            if new == .active { model.connectionMayBeBack() }
        }
        // Also for what is shown over the tabs.
        .environment(changes)
    }
}
