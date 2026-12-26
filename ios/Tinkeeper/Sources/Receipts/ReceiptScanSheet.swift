import SwiftUI

/// "Scan the package" on a line of a receipt: one barcode, from the camera or typed.
struct ReceiptScanSheet: View {
    let scanned: (String) -> Void
    @State private var camera = Camera()
    @State private var typed = ""
    @State private var isWrong = false
    @State private var isDone = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Theme.fill
                    if camera.state == .denied {
                        VStack(spacing: 10) {
                            Text(.scanNoCamera).font(.headline).multilineTextAlignment(.center)
                            if let settings = URL(string: UIApplication.openSettingsURLString) {
                                Link(destination: settings) {
                                    Text(.scanOpenSettings)
                                        .font(.headline)
                                        .foregroundStyle(Theme.tint)
                                        .frame(minHeight: 44)
                                        .contentShape(.rect)
                                }
                            }
                        }
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 16)
                    } else if camera.state != .missing {
                        CameraPreview(camera: camera).accessibilityHidden(true)
                    } else {
                        Image(systemName: "barcode.viewfinder")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(Theme.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(height: 260)
                .clipShape(.rect(cornerRadius: 20))
                HStack(spacing: 8) {
                    TextField(String(localized: .scanBarcodeField), text: $typed)
                        .keyboardType(.numberPad)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(Theme.fill, in: .capsule)
                    Button(.scanBarcodeSend) {
                        if let code = ScannedCode.typed(typed) {
                            send(code)
                        } else {
                            isWrong = true
                            AccessibilityNotification.Announcement(String(localized: .scanBarcodeWrong)).post()
                        }
                    }
                        .buttonStyle(PillStyle(kind: .tint, height: 44))
                        .disabled(typed.isEmpty)
                }
                if isWrong {
                    Text(.scanBarcodeWrong).font(.subheadline).foregroundStyle(Theme.attention)
                }
                Spacer()
            }
            .padding(20)
            .background(Theme.background)
            .navigationTitle(.receiptScanPackage)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
            }
            .onChange(of: typed) { isWrong = false }
            .task { await camera.codes { send($0) } }
            .task { await camera.run(true) }
            .onDisappear { Task { [camera] in await camera.run(false) } }
        }
        .presentationDetents([.medium, .large])
    }

    /// Only the first: the sheet closes with it.
    private func send(_ code: String) {
        guard !isDone else { return }
        isDone = true
        scanned(code)
    }
}
