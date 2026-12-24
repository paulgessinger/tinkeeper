import AVFoundation
import CoreImage
import Observation
import SwiftUI
import Synchronization
import Vision

/// What the text in front of the camera is read for.
nonisolated enum ReadingGoal: Equatable {
    /// The expiry date of a package.
    case date
    /// Weight, expiry date and name on the label of a shop that has this barcode.
    case label(barcode: String)
}

/// The scanner's camera as the views see it.
@Observable
final class Camera {
    enum State: Equatable { case off, starting, running, denied, missing }

    private(set) var state = State.off
    private(set) var hasTorch = false
    private(set) var isTorchOn = false

    @ObservationIgnored let capture = CameraCapture()
    @ObservationIgnored private var filter = RepeatFilter()
    @ObservationIgnored private var vote = DateVote()
    @ObservationIgnored private var labelVote = LabelVote()
    @ObservationIgnored private var shouldRun = false
    private let clock = ContinuousClock()

    /// Reads barcodes until cancelled. The camera itself is switched with ``run(_:)``.
    func codes(_ scanned: (String) -> Void) async {
        for await code in capture.codes where state == .running && filter.isNew(code, at: clock.now) {
            scanned(code)
        }
    }

    /// Reads printed dates and labels until cancelled, while there is a ``goal``.
    func texts(
        date: (_ date: LocalDate, _ hasPassed: Bool) -> Void, label: (LabelVote.Found) -> Void,
        photo: (PackagePhoto) -> Void
    ) async {
        for await (lines, taken) in capture.texts where state == .running {
            if let taken, takesPhotos { photo(taken) }
            let today = LocalDate(.now)
            switch goal {
            case nil: break
            case .date:
                let found = PrintedDate.find(in: lines, today: today) ?? PrintedDate.findPassed(in: lines, today: today)
                if let read = vote.add(found) { date(read, read < today) }
            case let .label(barcode):
                let found = labelVote.add(lines, barcode: barcode, today: today)
                capture.reader.turn = labelVote.turn
                label(found)
            }
        }
    }

    /// Reading text takes power, so it is only done while it is of use.
    var goal: ReadingGoal? {
        didSet {
            guard goal != oldValue else { return }
            forgetText()
            capture.reader.readsText = goal != nil
        }
    }

    /// Of the package in front of it.
    var takesPhotos = false {
        didSet { capture.reader.takesPhotos = takesPhotos }
    }

    /// What was seen so far belongs to the item before.
    func forgetText() {
        vote.reset()
        labelVote = LabelVote()
        capture.reader.turn = .none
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

    /// The lines of text in one picture, from top to bottom, and the picture if it is wanted.
    nonisolated let texts: AsyncStream<TextReader.Seen>
    nonisolated let reader: TextReader

    private let output = AVCaptureMetadataOutput()
    private let pictures = AVCaptureVideoDataOutput()
    private let receiver: CodeReceiver
    private var device: AVCaptureDevice?

    init() {
        let (codes, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(64))
        self.codes = codes
        receiver = CodeReceiver(continuation: continuation)
        let (texts, textContinuation) = AsyncStream.makeStream(of: TextReader.Seen.self, bufferingPolicy: .bufferingNewest(1))
        self.texts = texts
        reader = TextReader(continuation: textContinuation)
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
        guard !area.isEmpty else { return }
        output.rectOfInterest = area
        reader.area = area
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
        // Barcodes work without it.
        if session.canAddOutput(pictures) {
            session.addOutput(pictures)
            pictures.alwaysDiscardsLateVideoFrames = true
            pictures.setSampleBufferDelegate(reader, queue: queue)
        }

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

/// Recognizes the text in the camera's pictures, one at a time. All of it happens on the phone.
nonisolated final class TextReader: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    typealias Seen = (lines: [String], photo: PackagePhoto?)

    private struct State {
        var readsText = false
        var takesPhotos = false
        var isBusy = false
        /// The visible part, in the sensor's own orientation with the origin at the top left.
        var area = CGRect(x: 0, y: 0, width: 1, height: 1)
        var turn = LabelVote.Turn.none
    }

    private let state = Mutex(State())
    private let continuation: AsyncStream<Seen>.Continuation
    private let context = CIContext()

    init(continuation: AsyncStream<Seen>.Continuation) {
        self.continuation = continuation
    }

    var readsText: Bool {
        get { state.withLock(\.readsText) }
        set { state.withLock { $0.readsText = newValue } }
    }

    var takesPhotos: Bool {
        get { state.withLock(\.takesPhotos) }
        set { state.withLock { $0.takesPhotos = newValue } }
    }

    /// For text that does not stand upright.
    var turn: LabelVote.Turn {
        get { state.withLock(\.turn) }
        set { state.withLock { $0.turn = newValue } }
    }

    var area: CGRect {
        get { state.withLock(\.area) }
        set { state.withLock { $0.area = newValue } }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
        let wanted: (area: CGRect, turn: LabelVote.Turn, photo: Bool)? = state.withLock {
            guard $0.readsText || $0.takesPhotos, !$0.isBusy else { return nil }
            $0.isBusy = true
            return ($0.area, $0.turn, $0.takesPhotos)
        }
        guard let wanted else { return }
        // Reading takes a while, and there may be another scan meanwhile.
        let takenAt = Date.now
        let image = Self.visiblePart(of: CIImage(cvPixelBuffer: pixels), area: wanted.area, turn: wanted.turn)
        Task {
            let lines = await Self.printed(in: image)
            let photo = wanted.photo ? jpeg(image).map {
                PackagePhoto(jpeg: $0, likeness: PackageFront.likeness(lines), takenAt: takenAt)
            } : nil
            // For a label, an empty picture means that the next one is tried another way.
            continuation.yield((lines.map(\.text), photo))
            // A short rest keeps the phone cool.
            try? await Task.sleep(for: .milliseconds(80))
            state.withLock { $0.isBusy = false }
        }
    }

    /// Cut out and turned upright, and then by `turn`. The app only runs in portrait.
    static func visiblePart(of image: CIImage, area: CGRect, turn: LabelVote.Turn = .none) -> CIImage {
        let size = image.extent.size
        // Core Image counts from the bottom.
        let part = CGRect(
            x: area.minX * size.width, y: (1 - area.maxY) * size.height,
            width: area.width * size.width, height: area.height * size.height)
        let upright = image.cropped(to: part).oriented(.right)
        return switch turn {
        case .none: upright
        case .right: upright.oriented(.right)
        case .half: upright.oriented(.down)
        case .left: upright.oriented(.left)
        }
    }

    private func jpeg(_ image: CIImage) -> Data? {
        guard let colours = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return context.jpegRepresentation(
            of: image, colorSpace: colours, options: [.init(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8])
    }

    static func lines(in image: CIImage) async -> [String] { await printed(in: image).map(\.text) }

    static func printed(in image: CIImage) async -> [PrintedLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Would turn dates into words.
        request.usesLanguageCorrection = false
        request.recognitionLanguages = [Locale.Language(identifier: "de-DE"), Locale.Language(identifier: "en-US")]
        guard let found = try? await request.perform(on: image) else { return [] }
        return found.sorted { $0.boundingBox.origin.y > $1.boundingBox.origin.y }
            .compactMap { PrintedLine($0, in: image.extent.size) }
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
