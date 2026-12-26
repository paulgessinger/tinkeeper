import SwiftUI

/// Fills its frame. Decoded once per photo.
struct PhotoView: View {
    let photo: PackagePhoto
    var fits = false
    @State private var image: UIImage?

    var body: some View {
        Theme.fill
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: fits ? .fit : .fill)
                }
            }
            .clipped()
            .contentShape(.rect)
            .task(id: photo.takenAt) {
                let jpeg = photo.jpeg
                image = await UIImage(data: jpeg)?.byPreparingForDisplay()
            }
    }
}

/// The whole photo, and a way to another one while the camera is there.
struct PhotoSheet: View {
    let title: String
    let photo: PackagePhoto?
    var retake: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let photo {
                    PhotoView(photo: photo, fits: true)
                        .clipShape(.rect(cornerRadius: 16))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(.photoOfPackage)
                        .accessibilityAddTraits(.isImage)
                }
                Text(.photoHint).font(.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                if let retake {
                    Button(.photoRetake, systemImage: "camera") {
                        retake()
                        dismiss()
                    }
                    .buttonStyle(PillStyle(height: 52, isWide: true))
                }
            }
            .padding(20)
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonClose, systemImage: "xmark") { dismiss() }
                }
            }
        }
    }
}
