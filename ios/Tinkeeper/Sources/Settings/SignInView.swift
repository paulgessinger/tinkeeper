import AuthenticationServices
import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var browser
    @State private var server = SessionStore().server
    @State private var address = ""
    @State private var isEditing = false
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
                        Text("Tinkeeper").font(.wide(.largeTitle)).accessibilityAddTraits(.isHeader)
                        Text("Know what food you have at home.").font(.title3)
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
        .animation(.snappy, value: isAddressFocused)
        .environment(\.colorScheme, .light)
        .onAppear { problem = model.signInNotice }
        .onChange(of: model.suggestedServer, initial: true) { _, suggested in
            guard let suggested, !isSigningIn else { return }
            address = ServerAddress.display(suggested)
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
            if asksForServer {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Address of your server").font(.subheadline.weight(.semibold))
                    TextField(
                        "Address of your server", text: $address,
                        prompt: Text("tinkeeper.example.org").foregroundStyle(Theme.secondary))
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
                    Text("Opens the login page of").foregroundStyle(Color(hex: 0xDCEBE5))
                    Text(ServerAddress.display(server)).fontWeight(.semibold)
                }
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .accessibilityElement(children: .combine)
            }
            Button(action: signIn) {
                ZStack {
                    Text("Sign in").opacity(isSigningIn ? 0 : 1)
                    if isSigningIn { ProgressView().tint(Theme.brand) }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.brand)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(.white.opacity(canSignIn ? 1 : 0.6), in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(!canSignIn)
            if server != nil {
                Button(isEditing ? "Cancel" : "Use a different server") {
                    isEditing.toggle()
                    isAddressFocused = isEditing
                    problem = nil
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .buttonStyle(.plain)
                .disabled(isSigningIn)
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
                let attempt = LoginAttempt(server: target)
                let callback = try await browser.authenticate(
                    using: attempt.url, callback: .customScheme(LoginAttempt.callbackScheme),
                    additionalHeaderFields: [:])
                let session = try await ServerAPI(server: target, token: nil).exchange(attempt.exchange(for: callback))
                try model.signedIn(to: target, with: session)
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                // The user closed the page.
            } catch {
                problem = model.report(error) ?? "Signing in did not work. Please try again."
            }
        }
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
