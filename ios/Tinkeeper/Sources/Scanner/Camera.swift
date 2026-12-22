import AVFoundation
import Observation
import SwiftUI

/// The scanner's camera as the views see it.
@Observable
final class Camera {
    enum State: Equatable { case off, starting, running, denied, missing }

    private(set) var state = State.off
    private(set) var hasTorch = false
    private(set) var isTorchOn = false

    @ObservationIgnored let capture = CameraCapture()
    @ObservationIgnored private var filter = RepeatFilter()
    @ObservationIgnored private var shouldRun = false
    private let clock = ContinuousClock()

    /// Reads barcodes until cancelled. The camera itself is switched with ``run(_:)``.
    func codes(_ scanned: (String) -> Void) async {
        for await code in capture.codes where state == .running && filter.isNew(code, at: clock.now) {
            scanned(code)
        }
    }

    func run(_ on: Bool) async {
        shouldRun = on
        guard on else {
            filter.pause(at: clock.now)
            isTorchOn = false
            if state == .running || state == .starting { state = .off }
            await capture.stop()
            return
        }
        guard CameraCapture.isAvailable else { state = .missing; return }
        if state != .running { state = .starting }
        guard await AVCaptureDevice.requestAccess(for: .video) else { state = .denied; return }
        guard shouldRun else { return }
        let started = await capture.start()
        // A sheet may have opened in the meantime.
        guard shouldRun else { await capture.stop(); return }
        guard let started else { state = .missing; return }
        hasTorch = started.hasTorch
        filter.resume(at: clock.now)
        state = .running
    }

    func toggleTorch() async {
        isTorchOn = await capture.setTorch(!isTorchOn)
    }
}

/// Owns the capture session. Starting one blocks, so all of it happens on its own queue.
actor CameraCapture {
    struct Started { let hasTorch: Bool }

    private let queue = DispatchSerialQueue(label: "Tinkeeper.camera")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Changed on the queue only. The preview layer just shows it.
    nonisolated(unsafe) let session = AVCaptureSession()
    nonisolated let codes: AsyncStream<String>

    private let output = AVCaptureMetadataOutput()
    private let receiver: CodeReceiver
    private var device: AVCaptureDevice?

    init() {
        let (codes, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(64))
        self.codes = codes
        receiver = CodeReceiver(continuation: continuation)
    }

    static nonisolated var isAvailable: Bool { bestDevice != nil }

    /// The cameras that switch to macro by themselves come first, for small barcodes held close.
    private static nonisolated var bestDevice: AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back
        ).devices.first
    }

    /// Nil if the camera cannot be used.
    func start() -> Started? {
        if device == nil { configure() }
        guard let device else { return nil }
        if !session.isRunning { session.startRunning() }
        return session.isRunning ? Started(hasTorch: device.hasTorch) : nil
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    /// The new state of the torch.
    func setTorch(_ on: Bool) -> Bool {
        guard let device, device.hasTorch, (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        device.torchMode = on ? .on : .off
        return on
    }

    /// Only what is visible is read, not what the list covers.
    func limit(to area: CGRect) {
        let area = area.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        if !area.isEmpty { output.rectOfInterest = area }
    }

    private func configure() {
        guard let camera = Self.bestDevice, let input = try? AVCaptureDeviceInput(device: camera) else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(receiver, queue: queue)
        let wanted: [AVMetadataObject.ObjectType] = [.ean13, .ean8, .upce, .itf14]
        output.metadataObjectTypes = wanted.filter(output.availableMetadataObjectTypes.contains)

        if (try? camera.lockForConfiguration()) != nil {
            // A camera with several lenses starts at the widest one. Go to the ordinary view.
            if let ordinary = camera.virtualDeviceSwitchOverVideoZoomFactors.first {
                camera.videoZoomFactor = CGFloat(truncating: ordinary)
            }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            camera.unlockForConfiguration()
        }
        device = camera
    }
}

private nonisolated final class CodeReceiver: NSObject, AVCaptureMetadataOutputObjectsDelegate, Sendable {
    let continuation: AsyncStream<String>.Continuation

    init(continuation: AsyncStream<String>.Continuation) {
        self.continuation = continuation
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection
    ) {
        for case let object as AVMetadataMachineReadableCodeObject in objects {
            guard let text = object.stringValue else { continue }
            if let code = object.type == .upce ? ScannedCode.expandingUPCE(text) : text {
                continuation.yield(code)
            }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: Camera

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.session = camera.capture.session
        view.preview.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        // The conversion is only right once the camera runs.
        view.visibleAreaChanged = camera.state == .running
            ? { [capture = camera.capture] area in Task { await capture.limit(to: area) } } : nil
        view.setNeedsLayout()
    }

    final class PreviewView: UIView {
        var visibleAreaChanged: ((CGRect) -> Void)?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            visibleAreaChanged?(preview.metadataOutputRectConverted(fromLayerRect: bounds))
        }
    }
}
