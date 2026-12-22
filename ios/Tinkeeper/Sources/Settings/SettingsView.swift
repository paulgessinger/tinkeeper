import SwiftUI

struct SettingsView: View {
    let api: any TinkeeperAPI

    @Environment(AppModel.self) private var model
    @State private var user = PageLoader<User>()
    @State private var isSigningOut = false
    @State private var signOutProblem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    LabeledContent("Signed in as") {
                        if let user = user.value {
                            Text(user.name)
                        } else if user.problem != nil {
                            Text("Unknown")
                        } else {
                            ProgressView()
                        }
                    }
                    LabeledContent("Server", value: model.server.map(ServerAddress.display) ?? "Example data")
                }
                if let problem = user.problem {
                    Section {
                        Text(problem).foregroundStyle(Theme.attention)
                        Button("Try again") { Task { await load() } }
                    }
                }
                Section {
                    Button("Sign out", role: .destructive, action: signOut).disabled(isSigningOut)
                }
                Section {
                    Link("Open Food Facts", destination: URL(string: "https://world.openfoodfacts.org")!)
                    Link("Licence of the data", destination: URL(string: "https://opendatacommons.org/licenses/odbl/1-0/")!)
                } header: {
                    Text("Product data")
                } footer: {
                    Text("""
                        What Tinkeeper knows about products comes from Open Food Facts, under the Open Database \
                        License. The pictures are under CC BY-SA.
                        """)
                }
                Section {
                    LabeledContent("Version", value: Self.version)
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
            .navigationTitle("Settings")
            .pageTitleStyle()
            .toolbar { PageTitle(text: "Settings") }
            .task { await load() }
            .pullToRefresh { await load() }
            .alert(
                "The server could not be told",
                isPresented: Binding { signOutProblem != nil } set: { if !$0 { signOutProblem = nil } },
                presenting: signOutProblem
            ) { _ in
                Button("Sign out here only", role: .destructive) { model.signedOut() }
                Button("Cancel", role: .cancel) {}
            } message: { problem in
                Text("\(problem) You can sign out on this phone only.")
            }
        }
    }

    private func load() async {
        await user.load(model) { try await api.me() }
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
