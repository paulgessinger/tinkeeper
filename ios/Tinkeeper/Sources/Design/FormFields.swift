import SwiftUI

/// One line of a form: what it is, then its value. Looks the same in a ``FormSheet`` and in a ``FieldList``.
struct FieldRow<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.fieldHeight) private var height

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Text(title).font(.subheadline).foregroundStyle(Theme.secondary)
                .frame(minWidth: 74, alignment: .leading)
                .accessibilityHidden(true)
            content
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.ink)
        }
        .frame(minHeight: height)
    }
}

extension EnvironmentValues {
    /// Of a ``FieldRow`` in a ``FieldList``, also with something below it. A `Form` has its own margins.
    @Entry fileprivate var fieldHeight: CGFloat?
}

/// Lines of a form outside of a `Form`.
struct FieldList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(subviews: content) { field in
                field.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                Theme.hairline.frame(height: 1)
            }
        }
        .environment(\.fieldHeight, 48)
    }
}

/// Everything the user can say about a product.
struct ProductFields: View {
    @Binding var details: ProductDetails
    let productId: UUID
    /// What it is called without a name.
    var namePrompt: String?
    /// Offered where the user has something else.
    var lookedUp: ProductInfo?
    var source = FieldSource.openFoodFacts
    /// Not where the name is a ``NameField`` above.
    var showsName = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.fieldHeight) private var height

    var body: some View {
        if showsName {
            row(.name) {
                TextField(.fieldName, text: $details.name, prompt: namePrompt.map { Text($0) } ?? Text(.fieldNameAdd))
            }
        }
        row(.brand) {
            TextField(.fieldBrand, text: $details.brand, prompt: Text(.fieldBrandAdd))
        }
        row(.size, hint: details.wantsPieces ? .fieldSizeEggs : nil) {
            TextField(.fieldSize, text: $details.size, prompt: Text(.fieldSizeAdd))
                .keyboardType(details.unit == .pieces ? .numberPad : .decimalPad)
                .foregroundStyle(details.hasInvalidSize ? Theme.attention : Theme.ink)
            Picker(.fieldUnit, selection: $details.unit) {
                ForEach(SizeUnit.allCases, id: \.self) { Text($0.title) }
            }
            .labelsHidden()
            .tint(Theme.ink)
            .fixedSize()
        }
        row(.shape) {
            ShapeField(shape: $details.shape, look: details.look, productId: productId)
            LookField(look: $details.look, shape: details.shape ?? .other, productId: productId)
                // The outline has no colours.
                .disabled(details.shape == nil)
        }
    }

    private func row(
        _ field: ProductField, hint: LocalizedStringResource? = nil, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FieldRow(title: field.title) { HStack(spacing: 8, content: content) }
            Group {
                LookedUpValue(field: field, details: $details, lookedUp: lookedUp, source: source)
                if let hint {
                    Text(hint).font(.footnote).foregroundStyle(Theme.secondary).padding(.bottom, 8)
                }
            }
            // Below the value
            .padding(.leading, typeSize.isAccessibilitySize ? 0 : 82)
            // Closer to it than the height of the line would leave
            .padding(.top, height == nil ? 0 : -8)
        }
    }
}

/// Where a value comes from that is offered below a field.
nonisolated enum FieldSource { case openFoodFacts, photo }

/// What Open Food Facts or the photo says about a field, with a button to use it. Nothing if the user has the same.
private struct LookedUpValue: View {
    let field: ProductField
    @Binding var details: ProductDetails
    let lookedUp: ProductInfo?
    let source: FieldSource
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let lookedUp, let text = text(field, of: lookedUp), !details.isSame(field, as: lookedUp) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                Text(source == .photo ? .fieldOnPhoto(value: text) : .fieldLookedUp(value: text))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { details.use(field, from: lookedUp) } label: {
                    Text(.fieldLookedUpUse)
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.tint)
                        .frame(minWidth: 44, minHeight: 44, alignment: typeSize.isAccessibilitySize ? .leading : .trailing)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(source == .photo ? .fieldOnPhotoUseLabel(value: text) : .fieldLookedUpUseLabel(value: text))
            }
            .font(.footnote)
        }
    }

    private func text(_ field: ProductField, of info: ProductInfo) -> String? {
        switch field {
        case .name: info.name
        case .brand: info.brand
        case .size: info.size.map(StockText.size)
        case .shape: info.shape.map { PackageShape.name(of: $0) }
        case .look, .categories, .picture: nil
        }
    }
}

/// The name of a product as a title that can be typed over. Long names wrap.
struct NameField: View {
    @Binding var details: ProductDetails
    /// What it is called without a name.
    var prompt: String?
    var lookedUp: ProductInfo?
    var source = FieldSource.openFoodFacts
    @FocusState private var isFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                TextField(
                    .fieldName, text: $details.name, prompt: prompt.map { Text($0) } ?? Text(.fieldNameAdd), axis: .vertical)
                    .font(.wide(.title2))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                    .submitLabel(.done)
                    .focused($isFocused)
                    .accessibilityLabel(.fieldName)
                // In the middle of the first line. Keeps its place while typing, so that the text does not wrap anew.
                Text(verbatim: "M").font(.wide(.title2)).hidden()
                    .overlay { Image(systemName: "pencil").font(.body.weight(.semibold)).foregroundStyle(Theme.tint) }
                    .opacity(isFocused ? 0 : 1)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
            LookedUpValue(field: .name, details: $details, lookedUp: lookedUp, source: source)
        }
        .onChange(of: details.name) { old, new in
            // A field with several lines takes the return key as text.
            guard new.contains(where: \.isNewline) else { return }
            if new.filter({ !$0.isNewline }) == old {
                details.name = old
                isFocused = false
            } else {
                details.name = new.split(whereSeparator: \.isNewline).joined(separator: " ")
            }
        }
    }
}

/// The settings of a parent product.
struct ParentFields: View {
    @Binding var draft: ParentDraft
    @Binding var locationId: UUID?
    let locations: [Location]
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    /// Of a new one, for ``ParentDraft/asksForAmount``.
    var comesInPieces = false

    private var asksForAmount: Binding<Bool> {
        Binding { draft.asksForAmount ?? comesInPieces } set: { draft.asksForAmount = $0 }
    }

    private var hasMinimum: Binding<Bool> {
        Binding { draft.minimum != nil } set: { draft.minimum = $0 ? MinimumDraft() : nil }
    }

    private var minimum: Binding<MinimumDraft> {
        Binding { draft.minimum ?? MinimumDraft() } set: { if draft.minimum != nil { draft.minimum = $0 } }
    }

    var body: some View {
        FieldRow(title: .fieldName) {
            TextField(.parentName, text: $draft.name, prompt: Text(.parentNameExample))
        }
        FieldRow(title: .parentKeptIn) {
            Picker(.parentUsualLocation, selection: $locationId) {
                if locationId == nil { Text(.fieldLocationChoose).tag(UUID?.none) }
                ForEach(locations) { Text($0.name).tag(Optional($0.id)) }
            }
            .labelsHidden()
            .tint(Theme.ink)
            .fixedSize()
            .padding(.leading, -12)
            Spacer(minLength: 0)
        }
        Toggle(.parentKeepMinimum, isOn: hasMinimum.animation(reducesMotion ? nil : .default)).tint(Theme.tint)
        if draft.minimum != nil {
            FieldRow(title: .parentAtLeast) {
                if minimum.wrappedValue.isCounted {
                    CountField(title: .parentMinimum, count: minimum.count, range: 1...10_000, showsTitle: false)
                } else {
                    AmountField(title: .parentMinimum, amount: minimum.amount, prompt: .parentMinimumAdd)
                        .multilineTextAlignment(.trailing)
                        .font(.wide(.title3))
                }
                Picker(.parentCountedIn, selection: minimum.unit) { MinimumDraft.unitChoices }
                    .labelsHidden()
                    .tint(Theme.ink)
                    .fixedSize()
            }
        }
        Toggle(.parentAskExpiry, isOn: $draft.asksForExpiry).tint(Theme.tint)
        Toggle(.parentAskWeight, isOn: $draft.asksForWeight).tint(Theme.tint)
        Toggle(isOn: asksForAmount) {
            Text(.parentAskAmount)
            Text(.parentAskAmountHint)
        }
        .tint(Theme.tint)
    }
}

/// Shows the drawing of a package and opens all of them to choose from.
struct ShapeField: View {
    @Binding var shape: PackageShape?
    let look: PackageLook?
    let productId: UUID
    @State private var isChoosing = false

    var body: some View {
        Button {
            // The keyboard would leave little room for the choice.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            isChoosing = true
        } label: {
            HStack(spacing: 10) {
                ShapeDrawing(shape: shape, look: look, productId: productId, size: CGSize(width: 34, height: 34))
                Text(PackageShape.name(of: shape)).foregroundStyle(Theme.ink)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.fieldShape)
        .accessibilityValue(PackageShape.name(of: shape))
        .popover(isPresented: $isChoosing) {
            ShapeChooser(selection: shape, look: look, productId: productId) {
                shape = $0
                isChoosing = false
            }
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// Opens the colours of a shape to choose from. The drawing next to it shows the current one.
struct LookField: View {
    @Binding var look: PackageLook?
    let shape: PackageShape
    let productId: UUID
    @State private var isChoosing = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            isChoosing = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "paintpalette").foregroundStyle(Theme.ink)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
            }
            .accessibilityHidden(true)
            .opacity(isEnabled ? 1 : 0.3)
            // Its arrows stand below those of the unit
            .padding(.trailing, 12)
            .frame(minWidth: 60, minHeight: 44, alignment: .trailing)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.fieldLook)
        .accessibilityValue(Text(value))
        .popover(isPresented: $isChoosing) {
            LookChooser(selection: look, shape: shape, productId: productId) {
                look = $0
                isChoosing = false
            }
            .presentationCompactAdaptation(.popover)
        }
    }

    private var value: LocalizedStringResource {
        guard let look, let index = shape.looks.firstIndex(of: look) else { return .fieldLookAuto }
        return .fieldLookNumber(number: index + 1, count: shape.looks.count)
    }
}

/// The colours of a shape, below the choice to leave it to the app.
private struct LookChooser: View {
    let selection: PackageLook?
    let shape: PackageShape
    let productId: UUID
    let onChoose: (PackageLook?) -> Void

    var body: some View {
        let looks = shape.looks
        // Most shapes have four colours. The two kinds of boxes get a line each.
        let columns = looks.count.isMultiple(of: 4) ? 4 : 3
        VStack(spacing: 4) {
            choice(nil, label: .fieldLookAuto) {
                HStack(spacing: 8) {
                    drawing(nil)
                    Text(.fieldLookAuto).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                }
                .padding(.horizontal, 12)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 4) {
                ForEach(Array(looks.enumerated()), id: \.element) { index, look in
                    choice(look, label: .fieldLookNumber(number: index + 1, count: looks.count)) { drawing(look) }
                }
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func drawing(_ look: PackageLook?) -> some View {
        ShapeDrawing(shape: shape, look: look, productId: productId, size: CGSize(width: 42, height: 42))
    }

    private func choice(
        _ choice: PackageLook?, label: LocalizedStringResource, @ViewBuilder content: () -> some View
    ) -> some View {
        let isOn = choice == selection
        return Button { onChoose(choice) } label: {
            content()
                .frame(maxWidth: .infinity, minHeight: 60)
                .background(isOn ? Theme.tint.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
                .overlay { if isOn { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.tint, lineWidth: 2) } }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct ShapeDrawing: View {
    /// Nil draws an outline.
    let shape: PackageShape?
    let look: PackageLook?
    let productId: UUID
    let size: CGSize

    var body: some View {
        let art = PackageArt(shape: shape ?? .other, look: look, productId: productId)
        PackageDrawing(art: art, isMissing: shape == nil, scale: art.scale(filling: size, limit: 1.3))
            .frame(width: size.width, height: size.height, alignment: .bottom)
    }
}

private struct ShapeChooser: View {
    let selection: PackageShape?
    /// Of the selected one.
    let look: PackageLook?
    let productId: UUID
    let onChoose: (PackageShape?) -> Void
    @ScaledMetric(relativeTo: .caption) private var cellWidth: CGFloat = 72

    private static let choices: [PackageShape?] = PackageShape.allCases.map(Optional.some) + [nil]

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: cellWidth), spacing: 4)], spacing: 4) {
                    ForEach(Self.choices, id: \.self) { shape in cell(shape).id(shape) }
                }
                .padding(12)
            }
            .onAppear { if selection != nil { scroll.scrollTo(selection, anchor: .center) } }
        }
        .frame(idealWidth: 340, maxWidth: 340, idealHeight: 440)
    }

    private func cell(_ shape: PackageShape?) -> some View {
        let isOn = shape == selection
        return Button { onChoose(shape) } label: {
            VStack(spacing: 6) {
                ShapeDrawing(shape: shape, look: look, productId: productId, size: CGSize(width: 50, height: 42))
                Text(PackageShape.name(of: shape))
                    .font(.caption.weight(isOn ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(Theme.ink)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isOn ? Theme.tint.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
            .overlay {
                if isOn { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.tint, lineWidth: 2) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

#if DEBUG
#Preview {
    @Previewable @State var details = ProductDetails(ProductInfo(name: "Peeled tomatoes", shape: .tin))
    let id = UUID()
    Form { ProductFields(details: $details, productId: id, lookedUp: ProductInfo(name: "Tomatoes")) }
}
#endif
