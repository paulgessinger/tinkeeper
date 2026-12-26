import AuthenticationServices
import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var browser
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var server = SessionStore().server
    @State private var address = ""
    @State private var isEditing = false
    /// Chosen instead of starting on this iPhone. Not asked again of who was signed in before.
    @State private var usesServer = SessionStore().server != nil
    @State private var isStarting = false
    @State private var isSigningIn = false
    @State private var problem: String?
    @FocusState private var isAddressFocused: Bool

    private var asksForServer: Bool { server == nil || isEditing }

    var body: some View {
        GeometryReader { area in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !isAddressFocused {
                        SignInShelves().padding(.top, 8)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        AppMark(size: 60).padding(.bottom, 4)
                        Text(verbatim: "Tinkeeper").font(.wide(.largeTitle)).accessibilityAddTraits(.isHeader)
                        Text(.signinTagline).font(.title3)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 28)
                    Spacer(minLength: 24)
                    controls.padding(.horizontal, 20).padding(.bottom, 12)
                }
                .frame(minHeight: area.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(.white)
        .background(Theme.brand.ignoresSafeArea())
        .animation(reducesMotion ? nil : .snappy, value: isAddressFocused)
        .environment(\.colorScheme, .light)
        .onAppear { problem = model.signInNotice }
        .onChange(of: problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .onChange(of: model.suggestedServer, initial: true) { _, suggested in
            guard let suggested, !isSigningIn else { return }
            address = ServerAddress.display(suggested)
            usesServer = true
            isEditing = true
            problem = nil
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.black.opacity(0.22), in: .rect(cornerRadius: 14))
            }
            if usesServer { signingIn } else { starting }
        }
    }

    @ViewBuilder private var starting: some View {
        MainButton(title: .startHere, isBusy: isStarting, isEnabled: !isStarting, action: start)
        Text(.startHereHint)
            .font(.subheadline)
            .foregroundStyle(Color(hex: 0xDCEBE5))
            .multilineTextAlignment(.center)
        Button(.startConnect) { show(server: true) }
            .font(.body.weight(.semibold))
            .largeButtonShape()
            .overlay { Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1.5) }
            .contentShape(.capsule)
            .buttonStyle(.plain)
            .padding(.top, 6)
            .disabled(isStarting)
    }

    @ViewBuilder private var signingIn: some View {
        if asksForServer {
            VStack(alignment: .leading, spacing: 8) {
                Text(.signinAddress).font(.subheadline.weight(.semibold)).accessibilityHidden(true)
                TextField(
                    .signinAddress, text: $address,
                    prompt: Text(verbatim: "tinkeeper.example.org").foregroundStyle(Theme.secondary))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .focused($isAddressFocused)
                    .onSubmit(signIn)
                    .foregroundStyle(Color(hex: 0x15201B))
                    .tint(Theme.brand)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                    .background(.white, in: .rect(cornerRadius: 26))
            }
        } else if let server {
            VStack(spacing: 0) {
                Text(.signinOpens).foregroundStyle(Color(hex: 0xDCEBE5))
                Text(ServerAddress.display(server)).fontWeight(.semibold)
            }
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
        }
        MainButton(title: .signinButton, isBusy: isSigningIn, isEnabled: canSignIn, action: signIn)
        VStack(spacing: 0) {
            if server != nil {
                link(isEditing ? .commonCancel : .signinOtherServer) {
                    isEditing.toggle()
                    isAddressFocused = isEditing
                    problem = nil
                }
            }
            if server == nil || !isEditing { link(.startWithout) { show(server: false) } }
        }
    }

    private func link(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 44)
            .buttonStyle(.plain)
            .disabled(isSigningIn)
    }

    private func show(server: Bool) {
        usesServer = server
        isAddressFocused = false
        problem = nil
    }

    private func start() {
        problem = nil
        isStarting = true
        Task {
            defer { isStarting = false }
            do {
                try await model.startWithoutServer()
            } catch {
                problem = model.report(error)
            }
        }
    }

    private var canSignIn: Bool {
        !isSigningIn && (!asksForServer || !address.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private func signIn() {
        guard canSignIn else { return }
        problem = nil
        let target: URL
        do {
            target = try asksForServer ? ServerAddress.parse(address) : server!
        } catch {
            problem = error.localizedDescription
            return
        }
        isAddressFocused = false
        isSigningIn = true
        Task {
            defer { isSigningIn = false }
            do {
                guard let session = try await browser.signIn(to: target) else { return }
                try model.signedIn(to: target, with: session)
            } catch {
                problem = model.report(error) ?? String(localized: .signinFailed)
            }
        }
    }
}

extension WebAuthenticationSession {
    /// Shows the login page of the server. Nil if the user closes it.
    func signIn(to server: URL) async throws -> Session? {
        let attempt = LoginAttempt(server: server)
        do {
            let callback = try await authenticate(
                using: attempt.url, callback: .customScheme(LoginAttempt.callbackScheme), additionalHeaderFields: [:])
            return try await ServerAPI(server: server, token: nil).exchange(attempt.exchange(for: callback))
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return nil
        }
    }
}

/// White on the green of the page
private struct MainButton: View {
    let title: LocalizedStringResource
    let isBusy: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(isBusy ? 0 : 1)
                if isBusy { ProgressView().tint(Theme.brand).accessibilityHidden(true) }
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.brand)
            .largeButtonShape()
            .background(.white.opacity(isEnabled ? 1 : 0.6), in: .capsule)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

private extension View {
    /// Room for a second line, which large text needs.
    func largeButtonShape() -> some View {
        multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56)
    }
}

/// The full shelves of the mockup.
struct SignInShelves: View {
    private typealias Art = PackageArt

    static let shelves: [(start: CGFloat, items: [PackageArt])] = [
        (26, [
            Art("tall-box", "pasta"), Art("tall-box", "pasta"), Art("tin", "tomato"), Art("tin", "tomato"),
            Art("tin", "basil"), Art("jar", "apricot"), Art("jar", "honey"), Art("carton", "apple"),
        ]),
        (0, [
            Art("carton", "milk"), Art("carton", "milk"), Art("tray", "eggs"), Art("bottle", "bottle-green"),
            Art("tin", "teal"), Art("tin", "teal"), Art("bag", "wrap"),
        ]),
        (22, [
            Art("jar", "honey"), Art("flat-box", "ice"), Art("tin", "amber"), Art("tin", "amber"),
            Art("tin", "amber"), Art("carton", "apple"), Art("carton", "apple"), Art("bottle", "bottle-green"),
        ]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.shelves.indices, id: \.self) { index in
                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(Self.shelves[index].items.indices, id: \.self) { item in
                        PackageDrawing(art: Self.shelves[index].items[item], scale: 2)
                    }
                }
                .padding(.leading, Self.shelves[index].start)
                .fixedSize()
                .frame(height: 104, alignment: .bottom)
                Rectangle().fill(Theme.brandShelf).frame(height: 4)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .accessibilityHidden(true)
    }
}

#Preview {
    SignInView().environment(AppModel())
}
