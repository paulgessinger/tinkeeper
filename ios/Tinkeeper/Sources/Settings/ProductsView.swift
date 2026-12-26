import SwiftUI

/// All parent products with their products, also those that Home hides. The place to delete what is not needed.
struct ProductsView: View {
    let api: any TinkeeperAPI
    let onOpen: (ParentRoute) -> Void

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var page = PageLoader<ProductList>()
    @State private var filter = ProductListing.Filter.all
    @State private var query = ""
    @State private var isSelecting = false
    @State private var selection = ProductSelection()
    @State private var deletion = DeletionDialog()
    @FocusState private var isSearching: Bool

    private var isLoading: Bool { page.value == nil && page.problem == nil }

    private var list: ProductList? {
        page.value?.without(parents: changes.deletedParents, products: changes.deletedProducts)
    }

    var body: some View {
        let list = list ?? ProductList(parents: [])
        let entries = ProductListing.entries(in: list, filter: filter, query: query.trimmed, chosen: selection)
        let chosen = selection.items(in: list)
        List(selection: Binding { selection.rows(in: list) } set: { selection.change(to: $0, in: list) }) {
            if let notice = model.notice(page.notice) {
                PageNoticeView(notice: notice) { await refresh() }
                    .listRowInsets(.init())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            if let hint, !list.parents.isEmpty {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .listRowInsets(.init(top: 4, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            ForEach(entries) { rows($0) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(isSelecting ? .active : .inactive))
        .animation(reducesMotion ? nil : .snappy(duration: 0.3), value: entries.map(\.id))
        .animation(reducesMotion ? nil : .default, value: isSelecting)
        .skeleton(isLoading: isLoading) { ProductsSkeleton() }
        .scrollDisabled(isLoading)
        .overlay { placeholder(list, entries) }
        .background(Theme.background)
        .safeAreaBar(edge: .top, spacing: 0) { filters(list) }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ChangeConfirmation()
                if isSelecting { deleteButton(chosen) }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .tint(Theme.tint)
        .pullToRefresh { await refresh() }
        .task(id: model.stockRevision) { await load() }
        .navigationTitle(isSelecting ? .productsChosen(count: Deletable.total(of: chosen)) : .productsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isSelecting)
        .toolbar { toolbar(entries) }
        .deletes($deletion)
        .onChange(of: changes.isSending) { keepSelection() }
    }

    private func refresh() async {
        await model.sync()
        await load()
    }

    private func load() async {
        await page.load(model) { try await api.products() }
        keepSelection()
    }

    private func show(_ filter: ProductListing.Filter, matching query: String) {
        self.filter = filter
        self.query = query
        guard let list, !selection.isEmpty else { return }
        selection.keep(ProductListing.entries(in: list, filter: filter, query: query.trimmed))
    }

    /// What was not deleted stays chosen, unless it is not shown any more, for example with another name.
    private func keepSelection() {
        guard isSelecting, let list, !selection.isEmpty else { return }
        selection.keep(list)
        selection.keep(ProductListing.entries(in: list, filter: filter, query: query.trimmed, chosen: selection))
        if selection.isEmpty { stopSelecting() }
    }

    private func stopSelecting() {
        selection = ProductSelection()
        isSelecting = false
    }

    private var hint: LocalizedStringResource? {
        if isSelecting { return .productsSelectHint }
        return filter == .unused ? .productsUnusedHint : nil
    }

    // MARK: Bars

    @ToolbarContentBuilder private func toolbar(_ entries: [ProductListing.Entry]) -> some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .topBarLeading) {
                let hasAll = selection.hasAll(of: entries)
                Button(hasAll ? .productsSelectNone : .productsSelectAll) {
                    if hasAll { selection = ProductSelection() } else { selection.chooseAll(of: entries) }
                }
                .tint(Theme.ink)
                .disabled(ProductSelection.deletable(in: entries).isEmpty || changes.isSending)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(.commonCancel, systemImage: "xmark") { stopSelecting() }
                    .tint(Theme.ink)
                    .disabled(changes.isSending)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button(.productsSelect) { isSelecting = true }
                .tint(Theme.ink)
                .disabled(entries.isEmpty)
            }
        }
    }

    private func filters(_ list: ProductList) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SearchField(prompt: .stockSearchPrompt, text: Binding { query } set: { show(filter, matching: $0) }, isFocused: $isSearching)
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    FilterChip(title: String(localized: .stockFilterAll), isOn: filter == .all) { show(.all, matching: query) }
                    let unused = list.parents.count { ProductListing.isUnused($0.parent) }
                    FilterChip(title: String(localized: .productsUnused(count: unused)), isOn: filter == .unused) {
                        show(.unused, matching: query)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 4)
        .disabled(isLoading)
    }

    private func deleteButton(_ items: [Deletable]) -> some View {
        Button(role: .destructive) { deletion.ask(items) } label: {
            Text(.deleteAction)
                .fontWeight(.semibold)
                .opacity(changes.isSending ? 0 : 1)
                .overlay { if changes.isSending { ProgressView().accessibilityHidden(true) } }
                .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .tint(.red)
        .disabled(items.isEmpty || changes.isSending)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    // MARK: Rows

    @ViewBuilder private func rows(_ entry: ProductListing.Entry) -> some View {
        let parent = entry.parent
        row(.parent(parent.id), Deletable(parent), of: parent) {
            VStack(alignment: .leading, spacing: 2) {
                Text(parent.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(StockText.summary(of: parent)).font(.subheadline).foregroundStyle(Theme.secondary)
            }
        }
        .listRowSeparator(entry.products.isEmpty ? .automatic : .hidden, edges: .bottom)
        ForEach(entry.products) { product in
            row(.product(product.id, of: parent.id), Deletable(product), of: parent) {
                HStack(spacing: 12) {
                    let art = PackageArt(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
                    PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 32, height: 36)))
                        .frame(width: 32)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(StockText.title(of: product)).foregroundStyle(Theme.ink)
                        if product.count > 0 {
                            Text(.countAtHome(count: product.count)).font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                }
            }
            .listRowSeparator(.hidden, edges: product.id == entry.products.last?.id ? .top : .all)
        }
    }

    /// Leads to the page of the parent product, or is chosen while selecting.
    private func row(
        _ row: ProductSelection.Row, _ item: Deletable, of parent: ParentSummary, @ViewBuilder _ content: () -> some View
    ) -> some View {
        // One that was refused because it is at home after all stays chosen, and can be left out again.
        let canBeChosen = item.count == 0 || selection.contains(row)
        let label = content()
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(.rect)
        return Group {
            if isSelecting {
                label
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selection.contains(row) ? .isSelected : [])
            } else {
                Button { onOpen(ParentRoute(parent)) } label: { label }
                    .buttonStyle(.plain)
            }
        }
        .opacity(isSelecting && !canBeChosen ? 0.45 : 1)
        .accessibilityHint(isSelecting ? (canBeChosen ? "" : String(localized: .deleteAtHomeHint)) : String(localized: .parentOpenHint))
        .tag(row)
        .selectionDisabled(!canBeChosen || changes.isSending)
        .listRowInsets(.init(top: 7, leading: 20, bottom: 7, trailing: 20))
        .listRowBackground(Theme.background)
        .listRowSeparatorTint(Theme.hairline)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Not a destructive one, which would take the row away before the question.
            Button(.deleteAction, systemImage: "trash") { deletion.ask([item]) }
                .tint(.red)
                .disabled(changes.isSending)
        }
    }

    @ViewBuilder private func placeholder(_ list: ProductList, _ entries: [ProductListing.Entry]) -> some View {
        if page.value == nil {
            if let problem = page.problem { LoadingFailed(message: problem) { await load() } }
        } else if list.parents.isEmpty {
            ContentUnavailableView(
                .productsEmpty, systemImage: "square.stack.3d.up", description: Text(.stockEmptyHint))
        } else if entries.isEmpty {
            if query.trimmed.isEmpty {
                ContentUnavailableView(
                    .productsNoneUnused, systemImage: "checkmark.circle", description: Text(.productsNoneUnusedHint))
            } else {
                ContentUnavailableView.search(text: query.trimmed)
            }
        }
    }
}

private struct ProductsSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        SkeletonLine([130, 90, 160][index % 3], .body)
                        SkeletonLine(80, .subheadline)
                    }
                    ForEach(0..<(index % 2 + 1), id: \.self) { _ in
                        HStack(spacing: 12) {
                            SkeletonBlock(30, 34)
                            SkeletonLine([190, 150, 210][index % 3], .body)
                        }
                    }
                }
                .padding(.vertical, 7)
                Rectangle().fill(Theme.fill).frame(height: 1)
            }
        }
        .padding(.leading, 20)
        .skeletonPulse()
    }
}

#if DEBUG
#Preview {
    let model = AppModel(api: ExampleAPI())
    NavigationStack { ProductsView(api: ExampleAPI()) { _ in } }
        .environment(model)
        .environment(StockChanges(api: ExampleAPI(), model: model))
}
#endif
