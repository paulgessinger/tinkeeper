import SwiftUI

/// Finds the parent product that takes over the products of this one.
struct MergeSheet: View {
    let api: any TinkeeperAPI
    let parent: ParentSummary
    let onMerged: (ParentSummary) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [ParentSummary]?
    @State private var chosen: ParentSummary?
    @State private var isAsking = false
    @State private var isMerging = false
    @State private var problem: String?
    @State private var attempt = 0

    private struct Search: Hashable {
        let query: String
        let attempt: Int
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
                        if results == nil {
                            Button(.commonTryAgain) {
                                self.problem = nil
                                attempt += 1
                            }
                        }
                    }
                    if results == nil, problem == nil { SkeletonRows() }
                    ForEach(results ?? []) { row($0) }
                } header: {
                    Text(.mergeChoose(parent: parent.name))
                }
            }
            .disabled(isMerging)
            .accessibilityHidden(isMerging)
            .overlay { overlayContent }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: .parentProduct)
            .navigationTitle(.mergeParent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }.disabled(isMerging)
                }
            }
            .task(id: Search(query: query, attempt: attempt)) { await search() }
            .onChange(of: problem) { _, problem in
                if let problem { AccessibilityNotification.Announcement(problem).post() }
            }
            .alert(.mergeQuestion(target: chosen?.name ?? ""), isPresented: $isAsking, presenting: chosen) { target in
                Button(.mergeTitle, role: .destructive) { merge(into: target) }
                Button(.commonCancel, role: .cancel) {}
            } message: { target in
                Text(explanation(target))
            }
        }
        .interactiveDismissDisabled(isMerging)
    }

    @ViewBuilder private var overlayContent: some View {
        if isMerging {
            ProgressView().accessibilityLabel(.commonLoading)
        } else if results?.isEmpty == true {
            if query.isEmpty {
                ContentUnavailableView(.mergeNoOther, systemImage: "square.stack.3d.up")
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private func row(_ target: ParentSummary) -> some View {
        Button {
            chosen = target
            isAsking = true
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(StockText.atHome(target)).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func explanation(_ target: ParentSummary) -> LocalizedStringResource {
        guard target.minimum == nil, let minimum = parent.minimum else {
            return .mergeHint(parent: parent.name, target: target.name)
        }
        return .mergeHintMinimum(parent: parent.name, target: target.name, minimum: StockText.minimum(minimum))
    }

    private func search() async {
        if results != nil, (try? await Task.sleep(for: .milliseconds(200))) == nil { return }
        do {
            let found = try await api.parents(matching: query.trimmed)
            guard !Task.isCancelled else { return }
            withAnimation(results == nil ? Skeleton.fade : nil) {
                results = found.filter { $0.id != parent.id }
                problem = nil
            }
        } catch {
            if !Task.isCancelled { problem = model.report(error) }
        }
    }

    private func merge(into target: ParentSummary) {
        isMerging = true
        problem = nil
        Task {
            defer { isMerging = false }
            do {
                // Sending it again does no harm, so an answer that got lost needs no special care.
                onMerged(try await api.mergeParent(parent.id, ParentMerge(intoId: target.id)))
                dismiss()
            } catch {
                problem = model.report(error)
            }
        }
    }
}
