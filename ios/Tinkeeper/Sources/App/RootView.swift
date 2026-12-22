import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let api = model.api {
            MainView(api: api)
        } else {
            SignInView()
        }
    }
}

private struct MainView: View {
    private enum Page: Hashable { case stock, history, settings, scan }

    let api: any TinkeeperAPI
    @State private var page = Page.stock
    @State private var isScanning = false
    /// Changes when the scanner closes, so that the pages behind it load again.
    @State private var scanSessions = 0

    var body: some View {
        TabView(selection: selection) {
            Tab("Stock", systemImage: "square.stack.3d.up", value: .stock) {
                StockView(api: api).id(scanSessions)
            }
            Tab("History", systemImage: "clock", value: .history) {
                HistoryView(api: api).id(scanSessions)
            }
            Tab("Settings", systemImage: "slider.horizontal.3", value: .settings) {
                SettingsView(api: api)
            }
            Tab("Scan", systemImage: "barcode.viewfinder", value: .scan, role: .prominent) {
                Color.clear
            }
        }
        .fullScreenCover(isPresented: $isScanning) {
            scanSessions += 1
        } content: {
            ScannerView(api: api)
        }
    }

    /// The scan button opens the scanner over the current page instead of becoming one.
    private var selection: Binding<Page> {
        Binding { page } set: { new in
            if new == .scan { isScanning = true } else { page = new }
        }
    }
}
