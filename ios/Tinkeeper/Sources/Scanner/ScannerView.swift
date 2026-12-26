import SwiftUI

struct ScannerView: View {
    let api: any TinkeeperAPI
    @State private var session: ScanSession
    @State private var camera = Camera()
    @State private var isTyping = false
    @State private var editsExpiryOf: ScanRow?
    @State private var editsWeightOf: ScanRow?
    @State private var sorting: Sorting?
    @State private var adding: Adding?
    @State private var openedParent: ParentRoute?
    /// Whose photo is shown.
    @State private var photographed: ScanRow?
    @State private var isFinishing = false
    @State private var asksToLeave = false
    @State private var sortsBeforeLeaving = false
    @Environment(StockChanges.self) private var stockChanges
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

    /// Adding without a barcode opened over the scanner.
    private struct Adding: Identifiable {
        let id = UUID()
        /// With a shop's own barcode. Nil if nothing was scanned.
        var row: ScanRow?
    }

    /// The next unknown product that is sorted out becomes part of `parentOfNext`, unless the user changes that.
    init(api: any TinkeeperAPI, local: LocalStore? = nil, parentOfNext: ParentSummary? = nil) {
        self.api = api
        _session = State(initialValue: ScanSession(api: api, local: local, parentOfNext: parentOfNext))
    }

    /// Ticks off the lines of a receipt. Nothing is kept on the phone: without a connection it is not opened.
    init(api: any TinkeeperAPI, receipt: ReceiptScanning) {
        self.api = api
        _session = State(initialValue: ScanSession(api: api, receipt: receipt))
    }

    private var isCovered: Bool {
        session.rowChoosingLot != nil || editsExpiryOf != nil || editsWeightOf != nil || sorting != nil || adding != nil
            || openedParent != nil || photographed != nil || asksToLeave
    }

    private var runsCamera: Bool { scenePhase == .active && !isCovered }

    var body: some View {
        withCamera(page)
            .task { await session.start() }
            .sensoryFeedback(.impact(weight: .medium), trigger: session.scanCount)
            .sensoryFeedback(trigger: session.feedback) { _, new in new?.kind == .problem ? .warning : nil }
            .onChange(of: session.announcement) { _, new in
                if let new { AccessibilityNotification.Announcement(new.text).post() }
            }
            .sheet(item: choosing) { row in lotChooser(row) }
            .sheet(item: $editsExpiryOf) { row in
                ExpirySheet(title: ScanText.title(of: row), date: row.expiresOn) { session.setExpiry(of: row, to: $0) }
            }
            .sheet(item: $editsWeightOf) { row in
                WeightSheet(title: ScanText.title(of: row), count: row.target.count, weight: row.weight) {
                    session.setWeight(of: row, to: $0)
                }
            }
            .sheet(item: $sorting) { sorting in
                SortingFlow(model: sorting.model) { closed(sorting) }
            }
            .sheet(item: $adding) { addSheet($0) }
            .sheet(item: $photographed) { row in
                PhotoSheet(title: ScanText.title(of: row), photo: session.photos[row.code]) { session.retakePhoto(of: row) }
            }
            .sheet(item: $openedParent) { route in
                ParentSheet(api: api, route: route, locations: session.locations) {
                    session.parentOfNext = $0
                    openedParent = nil
                }
                    .onDisappear {
                        Task {
                            await session.refresh(
                                deletedParents: stockChanges.deletedParents, deletedProducts: stockChanges.deletedProducts,
                                besides: route.id)
                        }
                    }
            }
            .alert(.scanLeaveTitle(count: session.unsentRows.count), isPresented: $asksToLeave) {
                if session.rows.contains(where: \.hasFailed) {
                    Button(.scanSendAgain) { session.sendAllAgain() }
                }
                Button(.scanLeave, role: .destructive, action: leaveAnyway)
                Button(.scanKeepScanning, role: .cancel) {}
            } message: {
                Text(.scanLeaveHint)
            }
    }

    private var page: some View {
        GeometryReader { space in
            let share = typeSize.isAccessibilitySize ? 0.4 : 0.455
            VStack(spacing: -34) {
                cameraArea
                    .frame(height: (space.size.height + space.safeAreaInsets.top) * share + 34)
                    .frame(maxWidth: .infinity)
                    .clipped()
                ScanList(
                    session: session, isFinishing: isFinishing,
                    onExpiry: { editsExpiryOf = $0 }, onWeight: { editsWeightOf = $0 }, onSort: sort,
                    onParent: { openedParent = ParentRoute($0) }, onPhoto: { photographed = $0 }, onDone: done)
            }
            .ignoresSafeArea(edges: .top)
        }
        // The list may be covered while typing a barcode, but nothing should move.
        .ignoresSafeArea(.keyboard)
        .background(Theme.background)
    }

    /// What the camera sees goes to the session, and what the session wants to the camera.
    private func withCamera(_ page: some View) -> some View {
        page
            .task { await camera.codes { session.scanned($0) } }
            .task { await camera.texts(date: { session.dateRead($0, hasPassed: $1) }, label: session.labelRead, photo: session.photoTaken) }
            .onChange(of: session.scanCount) { camera.forgetText() }
            #if DEBUG && targetEnvironment(simulator)
            // `-photo <file>` stands in for the camera, which the simulator does not have.
            .onChange(of: session.scanCount) {
                guard let path = UserDefaults.standard.string(forKey: "photo"),
                      let jpeg = FileManager.default.contents(atPath: path), let image = CIImage(data: jpeg) else { return }
                Task {
                    let likeness = PackageFront.likeness(await PrintedLine.read(image))
                    session.photoTaken(PackagePhoto(jpeg: jpeg, likeness: likeness, takenAt: .now))
                }
            }
            #endif
            .onChange(of: session.readingGoal) { _, new in
                camera.goal = new
                if case .label = new { LabelName.prepare() }
            }
            .onChange(of: session.takesPhotos) { _, new in camera.takesPhotos = new }
            .task(id: runsCamera) { await camera.run(runsCamera) }
            .onDisappear { Task { [camera] in await camera.run(false) } }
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
        .overlay(alignment: .bottom) {
            bottomBar
        }
        .overlay(alignment: .bottom) {
            ScanBadge(feedback: session.feedback).padding(.bottom, showsField ? 106 : 52)
        }
    }

    private var bottomBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // While typing with a camera there is no room, and the way back is next to the field.
            // Adding without a barcode has its own way on the receipt's line page.
            if session.mode != .takeOut, session.receipt == nil, !isTyping { addButton.transition(.opacity) }
            Spacer(minLength: 0)
            if showsField {
                BarcodeField(scanned: { code in
                    isTyping = false
                    session.scanned(code)
                }, isFocusedAtOnce: isTyping)
                .transition(.opacity)
            }
            if camera.state == .running {
                // Goes back in the place where it was opened.
                roundButton(isTyping ? .scanUseCamera : .scanBarcodeField, icon: isTyping ? "camera.fill" : "keyboard") {
                    isTyping.toggle()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 50)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isTyping)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: session.mode)
    }

    private var showsField: Bool {
        isTyping || camera.state == .missing || camera.state == .denied
    }

    private var hint: LocalizedStringResource {
        if session.rows.isEmpty { return .scanNextFirst }
        if case .label = session.readingGoal { return .scanNextLabel }
        return .scanNextThen
    }

    private var showsHint: Bool { session.readingGoal != nil || session.rows.isEmpty && session.mode != .takeOut }

    @ViewBuilder private var middle: some View {
        switch camera.state {
        case .denied:
            VStack(spacing: 10) {
                Text(.scanNoCamera).font(.headline)
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: settings) {
                        Text(.scanOpenSettings)
                            .font(.headline)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                    }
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
                            Button(.scanExpiredUse(date: ScanText.date(date))) { session.useOfferedDate() }
                                .buttonStyle(PillStyle(kind: .attention, height: 44))
                        } else {
                            Text(hint)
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
                .accessibilityHidden(isTyping)
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isTyping)
        }
    }

    @ViewBuilder private var topBar: some View {
        let close = roundButton(.commonClose, icon: "xmark", action: close)
        let torch = roundButton(
            camera.isTorchOn ? .scanLightOff : .scanLightOn,
            icon: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill"
        ) { Task { await camera.toggleTorch() } }
            .opacity(camera.hasTorch && camera.state == .running ? 1 : 0)
            .disabled(!camera.hasTorch || camera.state != .running)
            .accessibilityHidden(!camera.hasTorch || camera.state != .running)
        if typeSize.isAccessibilitySize {
            HStack { close; Spacer(); torch }
            modes
        } else {
            HStack(spacing: 10) { close; modes; torch }
        }
    }

    /// From a receipt it only puts in, so there is nothing to choose.
    @ViewBuilder private var modes: some View {
        if session.receipt == nil {
            ModePicker(mode: $session.mode)
        } else {
            Text(.scanForReceipt)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func roundButton(_ title: LocalizedStringResource, icon: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: icon, action: action)
            .labelStyle(.iconOnly)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Color(hex: 0x1E2421).opacity(0.6)).interactive(), in: .circle)
    }

    /// For loose food. Only its icon where there is little room.
    @ViewBuilder private var addButton: some View {
        if showsField || typeSize.isAccessibilitySize {
            roundButton(.addTitle, icon: "square.and.pencil") { adding = Adding() }
        } else {
            Button { adding = Adding() } label: {
                Label(.scanNoBarcode, systemImage: "square.and.pencil")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Color(hex: 0x1E2421).opacity(0.6)).interactive(), in: .capsule)
            .fixedSize()
            .accessibilityLabel(.addTitle)
        }
    }

    private func addSheet(_ adding: Adding) -> some View {
        AddSheet(
            api: api, start: session.parentOfNext.map { .productOf($0) } ?? .search, count: adding.row?.scans ?? 1,
            expiresOn: adding.row?.readDate, weight: adding.row?.readWeight, labelText: adding.row?.labelText ?? [],
            locations: session.locations,
            onAdded: { added in
                session.parentOfNext = nil
                session.markAdded(added, for: adding.row)
                Task { await session.refresh(added.product.parent.id) }
            })
    }

    // MARK: Which item

    private var choosing: Binding<ScanRow?> {
        Binding {
            let isFree = sorting == nil && adding == nil && editsExpiryOf == nil && editsWeightOf == nil && openedParent == nil
            return isFree ? session.rowChoosingLot : nil
        } set: { new in
            // Closed without an answer. After an answer the row is no longer choosing.
            if new == nil, let row = session.rowChoosingLot { session.cancelLotChoice(for: row) }
        }
    }

    private func lotChooser(_ row: ScanRow) -> some View {
        NavigationStack {
            LotChooser(products: row.product.map { [$0] } ?? [], locations: session.locations) { lot in
                session.choose(lot, for: row)
            }
            .navigationTitle(.lotTakeOutWhich)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { session.cancelLotChoice(for: row) }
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
            // Something else was opened meanwhile.
            guard !isCovered else { return }
            if session.unsentRows.isEmpty { leave() } else { asksToLeave = true }
        }
    }

    /// Something may be on its way again, and only the result says whether it has to be kept.
    private func leaveAnyway() {
        isFinishing = true
        Task {
            await session.idle()
            isFinishing = false
            leave()
        }
    }

    private func leave() {
        session.close()
        let items = session.waitingItems
        if sortsBeforeLeaving, !items.isEmpty {
            sorting = Sorting(model: SortingModel(
                api: api, scanned: items, locations: session.locations, parentOfFirst: session.parentOfNext,
                photos: session.photos))
        } else {
            dismiss()
        }
    }

    /// Waits for what is still being sent, as only that can be sorted out.
    private func sort(_ row: ScanRow) {
        Task {
            await session.idle()
            guard !isCovered else { return }
            if row.phase == .shopInternal {
                adding = Adding(row: row)
            } else if !session.waitingItems(of: row).isEmpty {
                sorting = Sorting(
                    model: SortingModel(
                        api: api, scanned: session.waitingItems.filter { $0.code == row.code },
                        locations: session.locations, parentOfFirst: session.parentOfNext, photos: session.photos),
                    row: row)
            }
        }
    }

    private func closed(_ finished: Sorting) {
        sorting = nil
        guard let row = finished.row else { dismiss(); return }
        guard let entry = finished.model.entries.first else { return }
        switch entry.state {
        case .done:
            session.parentOfNext = nil
            session.markSorted(
                row, as: entry.parentName ?? "", count: entry.itemCount, weight: entry.itemWeight,
                productId: entry.finalProductId, parent: entry.product?.parent)
        case .discarded: session.markSorted(row, as: "")
        case .waiting, .skipped: break
        }
        if let id = entry.product?.parent.id { Task { await session.refresh(id) } }
    }
}

/// The three modes. The knob is white in both appearances, as it lies on the camera picture.
private struct ModePicker: View {
    @Binding var mode: ScanSession.Mode
    @Namespace private var knob
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // One size for all three, however long their names are in this language.
        ViewThatFits(in: .horizontal) {
            choices(.callout)
            choices(.subheadline)
            choices(.footnote)
        }
        .padding(.horizontal, 3)
        .glassEffect(.regular.tint(Color(hex: 0x1E2421).opacity(0.6)), in: .capsule)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(.scanMode)
    }

    private func choices(_ font: Font) -> some View {
        SegmentLayout {
            ForEach(ScanSession.Mode.allCases, id: \.self) { choice in
                Button { mode = choice } label: {
                    Text(choice.title)
                        .font(font.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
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
    }
}

/// Equal widths if every name fits into its share, and otherwise more for the longer names.
private struct SegmentLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        let sum = ideal.reduce(0, +)
        let width = proposal.width.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? sum
        // Names that have to shrink are also less high.
        let heights = zip(subviews, Self.widths(ideal, in: width)).map {
            $0.sizeThatFits(.init(width: $1, height: nil)).height
        }
        return CGSize(width: width, height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = Self.widths(subviews.map { $0.sizeThatFits(.unspecified).width }, in: bounds.width)
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths) {
            subview.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .init(width: width, height: bounds.height))
            x += width
        }
    }

    private static func widths(_ ideal: [CGFloat], in total: CGFloat) -> [CGFloat] {
        let share = total / CGFloat(max(ideal.count, 1)), sum = ideal.reduce(0, +)
        if ideal.allSatisfy({ $0 <= share }) { return ideal.map { _ in share } }
        if sum <= total { return ideal.map { $0 + (total - sum) / CGFloat(ideal.count) } }
        return ideal.map { $0 * total / sum }
    }
}

extension ScanSession.Mode {
    var title: LocalizedStringResource {
        switch self {
        case .ask: .scanModeAsk
        case .putIn: .stockPutIn
        case .takeOut: .stockTakeOut
        }
    }

    var hint: LocalizedStringResource {
        switch self {
        case .ask: .scanHintAsk
        case .putIn: .scanHintPutIn
        case .takeOut: .scanHintTakeOut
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
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .snappy(duration: 0.2)) { shown = feedback }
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
                Text(.scanBarcodeWrong)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(hex: 0x1E2421).opacity(0.6), in: .capsule)
            }
            HStack(spacing: 8) {
                TextField(.scanBarcodeField, text: $text)
                    .keyboardType(.numberPad)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .focused($isFocused)
                    .onSubmit(send)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(Theme.background, in: .capsule)
                    .foregroundStyle(Theme.ink)
                    .accessibilityIdentifier("barcode-field")
                Button(.scanBarcodeSend, action: send)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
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
            AccessibilityNotification.Announcement(String(localized: .scanBarcodeWrong)).post()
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
