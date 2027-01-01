import AuthenticationServices
import CryptoKit
import SwiftUI

struct SignInView: View {
    @State private var showingAgentSetup = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Spacer()
                Image(decorative: "BrandMark")
                    .resizable().scaledToFit()
                    .frame(width: 152, height: 152)
                    .clipShape(RoundedRectangle(cornerRadius: 30))
                Image("BrandWordmark")
                    .resizable().scaledToFit().frame(width: 240, height: 76)
                    .accessibilityLabel("00Food")
                    .accessibilityAddTraits(.isHeader)
                Text("Your food log. Your AI agent.")
                    .font(.headline).multilineTextAlignment(.center)
                Text("Bring your own AI agent to estimate foods and help you review your day. You approve the estimates and build your own food library.")
                    .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("No built-in food catalogue or bundled AI agent. Manual logging is always available.")
                    .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Text("Designed for Apple Watch and other trackers that sync active and resting energy to Apple Health.")
                    .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("See how to connect your agent") { showingAgentSetup = true }
                    .font(.subheadline)
                Spacer()
                AppleSignInControl()
                Text("You choose your agent and what to share. Health history stays on your device unless you request daily feedback.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(28)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showingAgentSetup) { AgentSetupView() }
    }

    static func makeNonce() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private struct AppleSignInControl: View {
    @Environment(FoodStore.self) private var store
    @State private var nonce = ""
    @State private var busy = false
    @State private var errorText: String?
    var title: SignInWithAppleButton.Label = .signIn
    var onSignedIn: () -> Void = {}

    var body: some View {
        VStack(spacing: 12) {
            SignInWithAppleButton(title, onRequest: { request in
                nonce = SignInView.makeNonce()
                request.requestedScopes = [.email]
                request.nonce = SignInView.hash(nonce)
            }, onCompletion: complete)
            .signInWithAppleButtonStyle(.black)
            .frame(height: 52).disabled(busy)
            if busy { ProgressView("Signing in…") }
        }
        .alert("Could not sign in", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    private func complete(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .failure(let error):
            if (error as? ASAuthorizationError)?.code != .canceled { errorText = error.localizedDescription }
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let identityData = credential.identityToken,
                  let codeData = credential.authorizationCode,
                  let identityToken = String(data: identityData, encoding: .utf8),
                  let code = String(data: codeData, encoding: .utf8), !nonce.isEmpty else {
                errorText = "Apple did not return a usable sign-in. Please try again."
                return
            }
            let requestNonce = nonce
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await store.signIn(identityToken: identityToken, code: code, nonce: requestNonce)
                    onSignedIn()
                } catch { errorText = error.localizedDescription }
            }
        }
    }
}

struct SessionRecoveryButton: View {
    @State private var showingSignIn = false

    var body: some View {
        Button("Sign in again") { showingSignIn = true }
            .sheet(isPresented: $showingSignIn) {
                NavigationStack {
                    ScrollView {
                        VStack(spacing: 18) {
                            Text("Use the same Apple account to resume syncing. Any changes waiting to sync are saved on this iPhone.")
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                            AppleSignInControl(title: .continue, onSignedIn: { showingSignIn = false })
                        }
                        .padding(28)
                        .frame(maxWidth: 520)
                        .frame(maxWidth: .infinity)
                    }
                    .navigationTitle("Sign in again")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showingSignIn = false }
                        }
                    }
                }
            }
    }
}
