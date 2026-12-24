import AVFoundation
import SwiftUI
import UIKit

/// The system's camera, for one photo of a package that the user takes on purpose.
struct PackageCamera: UIViewControllerRepresentable {
    let onPhoto: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if standIn != nil { return true }
        #endif
        return UIImagePickerController.isSourceTypeAvailable(.camera)
            && ![.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))
    }

    #if DEBUG && targetEnvironment(simulator)
    /// `-photo <file>` stands in for the camera, which the simulator does not have.
    static var standIn: UIImage? { UserDefaults.standard.string(forKey: "photo").flatMap(UIImage.init(contentsOfFile:)) }
    #endif

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator { image in
            if let image { onPhoto(image) }
            dismiss()
        }
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onEnd: (UIImage?) -> Void

        init(onEnd: @escaping (UIImage?) -> Void) { self.onEnd = onEnd }

        func imagePickerController(
            _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            onEnd(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onEnd(nil) }
    }
}

nonisolated extension PackagePhoto {
    /// Enough for small print, without keeping all of what the camera delivers.
    private static let longestSide: CGFloat = 2400

    /// Taken by hand, so it counts as a front. Upright, as what reads it ignores the orientation of the file.
    @concurrent static func byHand(_ image: UIImage, at now: Date = .now) async -> PackagePhoto? {
        let size = image.size
        let scale = min(1, longestSide / max(size.width, size.height, 1))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let jpeg = UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return jpeg.isEmpty ? nil : PackagePhoto(jpeg: jpeg, likeness: PackageFront.threshold, takenAt: now)
    }
}
