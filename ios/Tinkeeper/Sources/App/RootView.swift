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

    init(api: any TinkeeperAPI, model: AppModel) {
        self.api = api
        self.model = model
        _changes = State(initialValue: StockChanges(api: api, model: model))
    }

    var body: some View {
        TabView(selection: selection) {
            Tab("Stock", systemImage: "square.stack.3d.up", value: .stock) {
                StockView(api: api, onOpenInbox: { isSorting = true })
            }
            Tab("History", systemImage: "clock", value: .history) {
                HistoryView(api: api)
            }
            Tab("Settings", systemImage: "slider.horizontal.3", value: .settings) {
                SettingsView(api: api)
            }
            Tab("Scan", systemImage: "barcode.viewfinder", value: .scan, role: .prominent) {
                Color.clear
            }
        }
        .environment(changes)
        .stockChangeProblem(changes)
        .fullScreenCover(isPresented: $isScanning) {
            model.stockChanged()
        } content: {
            ScannerView(api: api)
        }
        .sheet(isPresented: $isSorting) {
            model.stockChanged()
        } content: {
            InboxView(api: api)
        }
    }

    /// The scan button opens the scanner over the current page instead of becoming one.
    private var selection: Binding<Page> {
        Binding { page } set: { new in
            if new == .scan { isScanning = true } else { page = new }
        }
    }
}
