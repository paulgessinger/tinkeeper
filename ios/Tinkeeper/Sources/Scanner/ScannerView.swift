import SwiftUI

struct ScannerView: View {
    let api: any TinkeeperAPI
    @State private var session: ScanSession
    @State private var camera = Camera()
    @State private var isTyping = false
    @State private var editsExpiryOf: ScanRow?
    @State private var sorting: Sorting?
    @State private var openedParent: ParentRoute?
    @State private var isFinishing = false
    @State private var asksToLeave = false
    @State private var sortsBeforeLeaving = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Sorting out opened over the scanner.
    private struct Sorting: Identifiable {
        let id = UUID()
        let model: SortingModel
        /// Nil at the end of the session, which closes the scanner afterwards.
        var row: ScanRow?
    }

    init(api: any TinkeeperAPI) {
        self.api = api
        _session = State(initialValue: ScanSession(api: api))
    }

    private var isCovered: Bool {
        session.rowChoosingLot != nil || editsExpiryOf != nil || sorting != nil || openedParent != nil || asksToLeave
    }

    private var runsCamera: Bool { scenePhase == .active && !isCovered }

    var body: some View {
        GeometryReader { space in
            let share = typeSize.isAccessibilitySize ? 0.4 : 0.455
            VStack(spacing: -34) {
                cameraArea
                    .frame(height: (space.size.height + space.safeAreaInsets.top) * share + 34)
                    .frame(maxWidth: .infinity)
                    .clipped()
                ScanList(
                    session: session, isFinishing: isFinishing,
                    onExpiry: { editsExpiryOf = $0 }, onSort: sort, onParent: { openedParent = ParentRoute($0) }, onDone: done)
            }
            .ignoresSafeArea(edges: .top)
        }
        // The list may be covered while typing a barcode, but nothing should move.
        .ignoresSafeArea(.keyboard)
        .background(Theme.background)
        .task { await session.start() }
        .task { await camera.codes(session.scanned) }
        .task { await camera.dates { session.dateRead($0, hasPassed: $1) } }
        .onChange(of: session.scanCount) { camera.forgetDate() }
        .onChange(of: session.awaitsDate) { _, new in camera.readsDates = new }
        .task(id: runsCamera) { await camera.run(runsCamera) }
        .onDisappear { Task { [camera] in await camera.run(false) } }
        .sensoryFeedback(.impact(weight: .medium), trigger: session.scanCount)
        .sensoryFeedback(trigger: session.feedback) { _, new in new?.kind == .problem ? .warning : nil }
        .onChange(of: session.announcement) { _, new in
            if let new { AccessibilityNotification.Announcement(new.text).post() }
        }
        .sheet(item: choosing) { row in lotChooser(row) }
        .sheet(item: $editsExpiryOf) { row in
            ExpirySheet(title: ScanText.title(of: row), date: row.expiresOn) { session.setExpiry(of: row, to: $0) }
        }
        .sheet(item: $sorting) { sorting in
            SortingFlow(model: sorting.model) { closed(sorting) }
        }
        .sheet(item: $openedParent) { route in
            ParentSheet(api: api, route: route, locations: session.locations)
                .onDisappear { Task { await session.refresh(route.id) } }
        }
        .alert(leaveTitle, isPresented: $asksToLeave) {
            if session.rows.contains(where: \.hasFailed) {
                Button("Send again") { session.sendAllAgain() }
            }
            Button("Leave anyway", role: .destructive, action: leave)
            Button("Keep scanning", role: .cancel) {}
        } message: {
            Text(session.unsentRows.count == 1 ? "If you leave now, it is lost." : "If you leave now, they are lost.")
        }
    }

    private var leaveTitle: String {
        let count = session.unsentRows.count
        return count == 1 ? "1 entry is not stored" : "\(count) entries are not stored"
    }

    // MARK: Camera

    private var cameraArea: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x59645E), Color(hex: 0x8B958F)], startPoint: .top, endPoint: .bottom)
            if camera.state != .missing && camera.state != .denied {
                CameraPreview(camera: camera).accessibilityHidden(true)
            }
            VStack(spacing: 12) {
                topBar
                Spacer(minLength: 0)
                middle
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            // Below the status bar, whose safe area the camera ignores, and above the list's corners.
            .padding(.top, 60)
            .padding(.bottom, 46)
        }
        // Just above the list, within reach of the thumb.
        .overlay(alignment: .bottomTrailing) {
            HStack(alignment: .bottom, spacing: 8) {
                if showsField {
                    BarcodeField(scanned: { code in
                        isTyping = false
                        session.scanned(code)
                    }, isFocusedAtOnce: isTyping)
                    .transition(.opacity)
                }
                if camera.state == .running {
                    // Goes back in the place where it was opened.
                    roundButton(isTyping ? "Use the camera" : "Type a barcode", icon: isTyping ? "camera.fill" : "keyboard") {
                        isTyping.toggle()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 50)
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isTyping)
        }
        .overlay(alignment: .bottom) {
            ScanBadge(feedback: session.feedback).padding(.bottom, showsField ? 106 : 52)
        }
    }

    private var showsField: Bool {
        isTyping || camera.state == .missing || camera.state == .denied
    }

    private var showsHint: Bool { session.awaitsDate || session.rows.isEmpty && session.mode != .takeOut }

    @ViewBuilder private var middle: some View {
        switch camera.state {
        case .denied:
            VStack(spacing: 10) {
                Text("Tinkeeper may not use the camera").font(.headline)
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: settings)
                        .font(.headline).frame(minHeight: 44)
                }
            }
            .foregroundStyle(.white)
        case .missing:
            EmptyView()
        case .off, .starting, .running:
            ScanFrame().stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: 170, height: 112)
                .accessibilityHidden(true)
                .overlay(alignment: .top) {
                    Group {
                        if let date = session.offeredDate {
                            Button("Expired \(ScanText.date(date)). Use this date") { session.useOfferedDate() }
                                .buttonStyle(PillStyle(kind: .attention, height: 44))
                        } else {
                            Text(session.rows.isEmpty ? "The barcode, then the expiry date" : "Now the expiry date, or the next barcode")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Color(hex: 0x1E2421).opacity(0.6), in: .capsule)
                                .opacity(showsHint ? 1 : 0)
                                .accessibilityHidden(!showsHint)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .frame(width: 350)
                    .fixedSize()
                    .alignmentGuide(.top) { $0[.bottom] + 12 }
                }
                .opacity(isTyping ? 0 : 1)
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isTyping)
        }
    }

    @ViewBuilder private var topBar: some View {
        let close = roundButton("Close", icon: "xmark", action: close)
        let torch = roundButton(
            camera.isTorchOn ? "Turn light off" : "Turn light on",
            icon: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill"
        ) { Task { await camera.toggleTorch() } }
            .opacity(camera.hasTorch && camera.state == .running ? 1 : 0)
            .disabled(!camera.hasTorch || camera.state != .running)
            .accessibilityHidden(!camera.hasTorch || camera.state != .running)
        if typeSize.isAccessibilitySize {
            HStack { close; Spacer(); torch }
            ModePicker(mode: $session.mode)
        } else {
            HStack(spacing: 10) { close; ModePicker(mode: $session.mode); torch }
        }
    }

    private func roundButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Color(hex: 0x1E2421).opacity(0.6)).interactive(), in: .circle)
    }

    // MARK: Which item

    private var choosing: Binding<ScanRow?> {
        Binding { sorting == nil && editsExpiryOf == nil && openedParent == nil ? session.rowChoosingLot : nil } set: { new in
            // Closed without an answer. After an answer the row is no longer choosing.
            if new == nil, let row = session.rowChoosingLot { session.cancelLotChoice(for: row) }
        }
    }

    private func lotChooser(_ row: ScanRow) -> some View {
        NavigationStack {
            LotChooser(products: row.product.map { [$0] } ?? [], locations: session.locations) { lot in
                session.choose(lot, for: row)
            }
            .navigationTitle("Take out which one?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { session.cancelLotChoice(for: row) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Leaving

    /// Leaves unknown products waiting.
    private func close() {
        sortsBeforeLeaving = false
        finish()
    }

    private func done() {
        sortsBeforeLeaving = true
        finish()
    }

    /// Waits for what is still being sent, and asks if anything could not be.
    private func finish() {
        guard !isFinishing else { return }
        isFinishing = true
        Task {
            await session.idle()
            isFinishing = false
            if session.unsentRows.isEmpty { leave() } else { asksToLeave = true }
        }
    }

    private func leave() {
        let items = session.waitingItems
        if sortsBeforeLeaving, !items.isEmpty {
            sorting = Sorting(model: SortingModel(api: api, scanned: items, locations: session.locations))
        } else {
            dismiss()
        }
    }

    /// Waits for what is still being sent, as only that can be sorted out.
    private func sort(_ row: ScanRow) {
        Task {
            await session.idle()
            guard sorting == nil, row.phase == .shopInternal || !session.waitingItems(of: row).isEmpty else { return }
            openSorting(row)
        }
    }

    private func openSorting(_ row: ScanRow) {
        let model = row.phase == .shopInternal
            ? SortingModel(api: api, byHand: row.scans, expiresOn: row.readDate, locations: session.locations)
            : SortingModel(api: api, scanned: session.waitingItems.filter { $0.code == row.code }, locations: session.locations)
        sorting = Sorting(model: model, row: row)
    }

    private func closed(_ finished: Sorting) {
        sorting = nil
        guard let row = finished.row else { dismiss(); return }
        guard let entry = finished.model.entries.first else { return }
        switch entry.state {
        case .done:
            session.markSorted(
                row, as: entry.parentName ?? "", count: entry.itemCount, productId: entry.finalProductId,
                parent: entry.product?.parent)
        case .discarded: session.markSorted(row, as: "")
        case .waiting, .skipped: break
        }
    }
}

/// The three modes. The knob is white in both appearances, as it lies on the camera picture.
private struct ModePicker: View {
    @Binding var mode: ScanSession.Mode
    @Namespace private var knob
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ScanSession.Mode.allCases, id: \.self) { choice in
                Button { mode = choice } label: {
                    Text(choice.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(mode == choice ? Color(hex: 0x0F5B46) : .white)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if mode == choice { Capsule().fill(.white).matchedGeometryEffect(id: "knob", in: knob) }
                        }
                        .padding(.vertical, 3)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == choice ? .isSelected : [])
                .accessibilityHint(choice.hint)
            }
        }
        .padding(.horizontal, 3)
        .glassEffect(.regular.tint(Color(hex: 0x1E2421).opacity(0.6)), in: .capsule)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mode")
    }
}

extension ScanSession.Mode {
    var title: String {
        switch self {
        case .ask: "Ask"
        case .putIn: "Put in"
        case .takeOut: "Take out"
        }
    }

    var hint: String {
        switch self {
        case .ask: "Asks what to do with each scan"
        case .putIn: "Every scan is put into the stock"
        case .takeOut: "Every scan is taken out of the stock"
        }
    }
}

/// Four rounded corners, where to hold the barcode.
private nonisolated struct ScanFrame: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius: CGFloat = 14, arm: CGFloat = 12
        for (x, y) in [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.maxY), (rect.minX, rect.maxY)] {
            let inX: CGFloat = x == rect.minX ? 1 : -1, inY: CGFloat = y == rect.minY ? 1 : -1
            path.move(to: CGPoint(x: x, y: y + inY * (radius + arm)))
            path.addLine(to: CGPoint(x: x, y: y + inY * radius))
            path.addQuadCurve(to: CGPoint(x: x + inX * radius, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x + inX * (radius + arm), y: y))
        }
        return path
    }
}

/// "+1" for a moment after each scan.
private struct ScanBadge: View {
    let feedback: ScanSession.Feedback?
    @State private var shown: ScanSession.Feedback?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let shown {
                Text(shown.text)
                    .font(shown.kind == .counted ? .wide(.title3) : .headline)
                    .foregroundStyle(shown.kind == .counted ? .white : Theme.onTag)
                    .padding(.horizontal, 20)
                    .frame(minWidth: 74, minHeight: 40)
                    .background(shown.kind == .counted ? Color(hex: 0x0F5B46) : Theme.tag, in: .capsule)
                    .padding(3)
                    .background(.white, in: .capsule)
                    .id(shown.id)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .accessibilityHidden(true) // Announced instead.
        .allowsHitTesting(false)
        .task(id: feedback) {
            guard let feedback else { return }
            withAnimation(.snappy(duration: 0.2)) { shown = feedback }
            guard (try? await Task.sleep(for: .seconds(1.4))) != nil else { return }
            withAnimation(.easeOut(duration: 0.2)) { shown = nil }
        }
    }
}

/// Typing a barcode, for damaged ones and where there is no camera.
private struct BarcodeField: View {
    let scanned: (String) -> Void
    var isFocusedAtOnce = false
    @State private var text = ""
    @State private var isWrong = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isWrong {
                Text("This is not a complete barcode. Check the digits.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(hex: 0x1E2421).opacity(0.6), in: .capsule)
            }
            HStack(spacing: 8) {
                TextField("Type a barcode", text: $text)
                    .keyboardType(.numberPad)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .focused($isFocused)
                    .onSubmit(send)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Theme.background, in: .capsule)
                    .foregroundStyle(Theme.ink)
                    .accessibilityIdentifier("barcode-field")
                Button("Look up", action: send)
                    .font(.headline)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .foregroundStyle(Theme.onTint)
                    .background(Theme.tint, in: .capsule)
                    .buttonStyle(.plain)
            }
        }
        .onChange(of: text) { isWrong = false }
        .onAppear { if isFocusedAtOnce { isFocused = true } }
    }

    private func send() {
        guard let code = ScannedCode.typed(text) else {
            isWrong = true
            AccessibilityNotification.Announcement("This is not a complete barcode").post()
            return
        }
        text = ""
        isFocused = false
        scanned(code)
    }
}

#if DEBUG
#Preview {
    let model = AppModel(api: ExampleAPI())
    ScannerView(api: ExampleAPI())
        .environment(model)
        .environment(StockChanges(api: ExampleAPI(), model: model))
}
#endif
