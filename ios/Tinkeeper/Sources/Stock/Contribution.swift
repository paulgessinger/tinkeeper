import SwiftUI

/// A product that Open Food Facts does not have, for the user to add there in the app of Open Food Facts.
/// Nothing is sent from here, and that app cannot be given any values, only the barcode.
nonisolated struct Contribution: Identifiable, Hashable {
    let code: String
    var name: String?
    var brand: String?
    var size: String?

    var id: String { code }

    /// Nil for a barcode that only means something in one shop.
    /// Without a name of its own it is called `fallback`.
    init?(code: String, info: ProductInfo, fallback: String? = nil) {
        guard !code.isEmpty, code.allSatisfy(\.isNumber), !ScannedCode.isShopInternal(code) else { return nil }
        self.code = code
        name = info.name ?? fallback
        brand = info.brand
        size = info.size.map(StockText.size)
    }

    /// Nil if Open Food Facts has it. Only the first barcode counts, as the server uses no other.
    init?(_ product: Product) {
        guard product.lookedUp == nil, let barcode = product.barcodes.first else { return nil }
        self.init(code: barcode.code, info: product.info, fallback: product.displayName)
    }

    /// Their app opens it, and offers to add the product if it does not know the barcode.
    var page: URL { URL(string: "https://world.openfoodfacts.org/product/\(code)")! }
    static let appStore = URL(string: "https://apps.apple.com/app/id588797948")!
}

/// Shows what to type in the app of Open Food Facts, and opens it.
struct ContributionSheet: View {
    let contribution: Contribution

    @State private var copied: String?
    @State private var isAppMissing = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let name = contribution.name { row(.fieldName, name) }
                    if let brand = contribution.brand { row(.fieldBrand, brand) }
                    if let size = contribution.size { row(.fieldSize, size) }
                    row(.contributeBarcode, contribution.code, shown: ScanText.barcode(contribution.code))
                } footer: {
                    Text(.contributeHint)
                }
                Section {
                    if isAppMissing {
                        Label(.contributeAppMissing, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
                        Button(.contributeAppStore, systemImage: "arrow.down.app") { openURL(Contribution.appStore) }
                    }
                    Button(.contributeOpen, systemImage: "arrow.up.forward.app", action: open)
                } footer: {
                    Text(.contributePublic)
                }
            }
            .navigationTitle(.contributeTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonClose, systemImage: "xmark") { dismiss() }
                }
            }
        }
        .sensoryFeedback(.success, trigger: copied) { _, new in new != nil }
    }

    private func row(_ title: LocalizedStringResource, _ value: String, shown: String? = nil) -> some View {
        Button {
            UIPasteboard.general.string = value
            copied = value
            AccessibilityNotification.Announcement(String(localized: .contributeCopied)).post()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline).foregroundStyle(Theme.secondary)
                    Text(shown ?? value).foregroundStyle(Theme.ink)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: copied == value ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(Theme.tint)
                    .contentTransition(reducesMotion ? .identity : .symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(.contributeCopyHint)
    }

    /// Only in their app. The website has nothing to offer for a barcode it does not know.
    private func open() {
        Task { isAppMissing = await !UIApplication.shared.open(contribution.page, options: [.universalLinksOnly: true]) }
    }
}
