import SwiftUI

struct ScannerView: View {
    let api: any TinkeeperAPI
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ContentUnavailableView("Scanner", systemImage: "barcode.viewfinder", description: Text("Not built yet"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                }
        }
    }
}
