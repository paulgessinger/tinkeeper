import SwiftUI

struct SettingsView: View {
    let api: any TinkeeperAPI

    @Environment(AppModel.self) private var model
    @State private var user = PageLoader<User>()
    @State private var isSigningOut = false
    @State private var asksToSignOut = false
    @State private var signOutProblem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(.settingsAccount) {
                    LabeledContent(.settingsSignedInAs) {
                        if let user = user.value {
                            Text(user.name)
                        } else if user.problem != nil {
                            Text(.settingsUnknown)
                        } else {
                            SkeletonLine(80, .body).skeletonPulse().accessibilityLabel(.commonLoading)
                        }
                    }
                    LabeledContent(
                        .settingsServer,
                        value: model.server.map(ServerAddress.display) ?? String(localized: .settingsExampleData))
                }
                if let problem = user.problem {
                    Section {
                        Text(problem).foregroundStyle(Theme.attention)
                        Button(.commonTryAgain) { Task { await load() } }
                    }
                }
                Section {
                    Button(.settingsSignOut, role: .destructive) {
                        if model.unsentScans > 0 { asksToSignOut = true } else { signOut() }
                    }
                    .disabled(isSigningOut)
                    .confirmationDialog(
                        .settingsSignOutScans(count: model.unsentScans), isPresented: $asksToSignOut,
                        titleVisibility: .visible
                    ) {
                        Button(.settingsSignOut, role: .destructive, action: signOut)
                    }
                }
                Section {
                    Link(destination: URL(string: "https://world.openfoodfacts.org")!) { Text(verbatim: "Open Food Facts") }
                    Link(.settingsDataLicence, destination: URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!)
                } header: {
                    Text(.settingsData)
                } footer: {
                    Text(.settingsDataHint)
                }
                Section {
                    LabeledContent(.settingsVersion, value: Self.version)
                } footer: {
                    HStack {
                        Spacer()
                        AppMark(size: 44)
                        Spacer()
                    }
                    .padding(.top, 24)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(.settingsTitle)
            .pageTitleStyle()
            .toolbar { PageTitle(text: .settingsTitle) }
            .task { await load() }
            .pullToRefresh { await load() }
            .alert(
                .settingsSignOutFailed,
                isPresented: Binding { signOutProblem != nil } set: { if !$0 { signOutProblem = nil } },
                presenting: signOutProblem
            ) { _ in
                Button(.settingsSignOutHere, role: .destructive) { model.signedOut() }
                Button(.commonCancel, role: .cancel) {}
            } message: { problem in
                Text(.settingsSignOutFailedHint(reason: problem))
            }
        }
    }

    private func load() async {
        await user.load(model, .user) { try await api.me() }
    }

    private func signOut() {
        isSigningOut = true
        Task {
            defer { isSigningOut = false }
            do {
                try await api.signOut()
                model.signedOut()
            } catch APIError.signedOut {
                model.signedOut()
            } catch {
                signOutProblem = model.report(error)
            }
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        return "\(version) (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}
