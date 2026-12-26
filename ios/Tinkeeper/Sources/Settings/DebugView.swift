#if DEBUG
import SwiftUI

/// What only debug builds have: keeping the photos of receipts with what was found in them, see ``ReceiptCollection``.
struct DebugView: View {
    @AppStorage(ReceiptCollection.key) private var isOn = false
    @State private var count = 0
    @State private var asksToDelete = false

    private let collection = ReceiptCollection()

    var body: some View {
        Form {
            Section {
                Toggle(.receiptCollect, isOn: $isOn)
            } footer: {
                Text(.receiptCollectHint)
            }
            if count > 0 {
                Section(String(localized: .receiptCollected(count: count))) {
                    ShareLink(
                        item: ReceiptCollection.Archive(directory: collection.directory),
                        preview: SharePreview(String(localized: .receiptCollected(count: count)))
                    ) {
                        Text(.receiptCollectedShare)
                    }
                    Button(.receiptCollectedDelete, role: .destructive) { asksToDelete = true }
                        .confirmationDialog(
                            .receiptCollectedDeleteQuestion, isPresented: $asksToDelete, titleVisibility: .visible
                        ) {
                            Button(.receiptCollectedDelete, role: .destructive) {
                                try? collection.removeAll()
                                count = collection.entries.count
                            }
                        }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(.settingsDebug)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { count = collection.entries.count }
    }
}
#endif
