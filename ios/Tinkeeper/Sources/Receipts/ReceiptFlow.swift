import CoreImage
import PhotosUI
import SwiftUI
import VisionKit

/// Reading a receipt, from the photo to the list. A sheet over the home screen.
struct ReceiptFlow: View {
    @State private var model: ReceiptModel
    @State private var photo: PhotosPickerItem?
    @State private var isTakingPhoto = false
    @State private var showsRows = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(api: any TinkeeperAPI) {
        _model = State(initialValue: ReceiptModel(api: api))
    }

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark") { dismiss() }
                    }
                    #if DEBUG
                    ToolbarItem(placement: .primaryAction) { ReceiptCollectionMenu(phase: model.phase) }
                    if !model.rows.isEmpty, model.detail != nil {
                        ToolbarItem(placement: .primaryAction) {
                            Button(.receiptRows, systemImage: "text.alignleft") { showsRows = true }
                        }
                    }
                    #endif
                }
        }
        .sheet(isPresented: $showsRows) { ReceiptRowsSheet(rows: model.rows) }
        .fullScreenCover(isPresented: $isTakingPhoto) {
            DocumentCamera { pages in
                isTakingPhoto = false
                guard !pages.isEmpty else { return }
                Task { await model.read(pages) }
            }
            .ignoresSafeArea()
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = ReceiptReader.image(from: data) else {
                    return
                }
                await model.read([image])
            }
        }
        // What was already put in would be lost from sight.
        .interactiveDismissDisabled(!model.done.isEmpty && !model.toLookAt.isEmpty)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .choosing: choosing
        case .reading: ReceiptSkeleton()
        case .read:
            if model.detail != nil {
                ReceiptView(model: model) { dismiss() }
            } else {
                // A debug build with a server that cannot match receipts yet.
                ReceiptRows(rows: model.rows)
            }
        case let .failed(message):
            ContentUnavailableView {
                Label(.receiptNotRead, systemImage: "doc.text.magnifyingglass")
            } description: {
                Text(message)
            } actions: {
                Button(.receiptOtherPhoto) { model.startOver() }.buttonStyle(PillStyle(kind: .tint))
                #if DEBUG
                if !model.rows.isEmpty {
                    Button(.receiptRows) { showsRows = true }.buttonStyle(PillStyle())
                }
                #endif
            }
        }
    }

    /// Scrolls only when it does not fit, as with large text.
    private var choosing: some View {
        GeometryReader { proxy in
            ScrollView {
                choices.frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .task { await model.loadOpenReceipts() }
    }

    private var choices: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(systemName: "receipt")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(Theme.tint)
                .accessibilityHidden(true)
            Text(.receiptTitle).font(.wide(.title2)).padding(.top, 16)
            Text(.receiptHint)
                .font(.subheadline)
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Spacer()
            if !model.openReceipts.isEmpty { openReceipts.padding(.bottom, 24) }
            VStack(spacing: 8) {
                if VNDocumentCameraViewController.isSupported {
                    Button { isTakingPhoto = true } label: {
                        Label(.receiptTakePhoto, systemImage: "camera")
                    }
                    .buttonStyle(PillStyle(kind: .tint, height: 54, isWide: true))
                }
                PhotosPicker(selection: $photo, matching: .images) {
                    Label(.receiptChoosePhoto, systemImage: "photo.on.rectangle")
                }
                .buttonStyle(PillStyle(height: 54, isWide: true))
                #if DEBUG
                Button { Task { await model.read(rows: ExampleReceipt.lines) } } label: {
                    Label(.receiptExample, systemImage: "ladybug")
                }
                .buttonStyle(PillStyle(height: 54, isWide: true))
                #endif
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
    }

    /// Without these, the only way back to an unfinished receipt would be another photo of it.
    private var openReceipts: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.receiptOpenSection).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
            ForEach(model.openReceipts.prefix(3)) { summary in
                Button { Task { await model.open(summary) } } label: {
                    HStack(spacing: 12) {
                        if !dynamicTypeSize.isAccessibilitySize {
                            Image(systemName: "receipt").foregroundStyle(Theme.tint).accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.chain?.rawValue ?? String(localized: .receiptUnknownShop))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.ink)
                            Text(.receiptOpenLines(count: summary.openCount, day: day(of: summary)))
                                .font(.subheadline)
                                .foregroundStyle(Theme.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                            .accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Theme.fill, in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Wed 23 Dec", or the day it was read if the receipt had no date.
    private func day(of summary: ReceiptSummary) -> String {
        (summary.date?.date ?? summary.createdAt).formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// The list while the photo is read.
private struct ReceiptSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkeletonLine(110, .largeTitle)
            SkeletonLine(200, .subheadline).padding(.top, 6)
            SkeletonLine(80, .subheadline).padding(.top, 28)
            ForEach([150, 120, 170, 100, 140], id: \.self) { width in
                HStack(spacing: 12) {
                    Circle().fill(Theme.fill).frame(width: 28, height: 28)
                    SkeletonBlock(22, 36)
                    VStack(alignment: .leading, spacing: 4) {
                        SkeletonLine(CGFloat(width) * 0.8, .caption)
                        SkeletonLine(CGFloat(width), .body)
                        SkeletonLine(90, .subheadline)
                    }
                    Spacer()
                }
                .padding(.vertical, 10)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .skeletonPulse()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(.receiptReading)
    }
}

/// VisionKit's camera for documents, which finds the edges of the paper and straightens it.
private struct DocumentCamera: UIViewControllerRepresentable {
    /// Empty if it was cancelled.
    let finished: ([CIImage]) -> Void

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let camera = VNDocumentCameraViewController()
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ camera: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(finished: finished) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let finished: ([CIImage]) -> Void

        init(finished: @escaping ([CIImage]) -> Void) { self.finished = finished }

        func documentCameraViewController(_ camera: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            finished((0..<scan.pageCount).compactMap { CIImage(image: scan.imageOfPage(at: $0)) })
        }

        func documentCameraViewControllerDidCancel(_ camera: VNDocumentCameraViewController) { finished([]) }

        func documentCameraViewController(_ camera: VNDocumentCameraViewController, didFailWithError error: any Error) {
            finished([])
        }
    }
}

/// The rows that ``ReceiptReader`` recognized, to collect the layouts of other chains. Only in debug builds, and only
/// text: the picture stays on the phone.
struct ReceiptRows: View {
    let rows: [String]
    @State private var isCopied = false

    var body: some View {
        List {
            Section {
                Button {
                    UIPasteboard.general.string = rows.joined(separator: "\n")
                    isCopied = true
                } label: {
                    Label(isCopied ? .receiptRowsCopied : .receiptRowsCopy, systemImage: isCopied ? "checkmark" : "doc.on.doc")
                }
            } footer: {
                Text(.receiptRowsHint)
            }
            Section {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Text(row).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
        }
        .navigationTitle(.receiptRows)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReceiptRowsSheet: View {
    let rows: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ReceiptRows(rows: rows)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark") { dismiss() }
                    }
                }
        }
    }
}

#if DEBUG
/// Keeps the photos with what was found in them, see ``ReceiptCollection``.
private struct ReceiptCollectionMenu: View {
    /// A photo may have been added since.
    let phase: ReceiptModel.Phase
    @AppStorage(ReceiptCollection.key) private var isOn = false
    @State private var count = 0
    @State private var asksToDelete = false

    private var collection: ReceiptCollection { ReceiptCollection() }

    var body: some View {
        Menu {
            Toggle(.receiptCollect, isOn: $isOn)
            if count > 0 {
                Section(String(localized: .receiptCollected(count: count))) {
                    ShareLink(
                        item: ReceiptCollection.Archive(directory: collection.directory),
                        preview: SharePreview(String(localized: .receiptCollected(count: count)))
                    ) {
                        Label(.receiptCollectedShare, systemImage: "square.and.arrow.up")
                    }
                    Button(.receiptCollectedDelete, systemImage: "trash", role: .destructive) { asksToDelete = true }
                }
            }
        } label: {
            Label(.receiptCollect, systemImage: isOn ? "ladybug.fill" : "ladybug")
        }
        .confirmationDialog(.receiptCollectedDeleteQuestion, isPresented: $asksToDelete, titleVisibility: .visible) {
            Button(.receiptCollectedDelete, role: .destructive) {
                try? collection.removeAll()
                count = collection.entries.count
            }
        }
        .task(id: phase) { count = collection.entries.count }
    }
}
#endif
