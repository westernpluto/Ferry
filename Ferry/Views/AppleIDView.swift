import SwiftUI
import UIKit

/// Settings › Signing › Apple ID: sign in with a free Apple ID instead of importing a
/// certificate and profiles.
struct AppleIDView: View {
    @EnvironmentObject private var appleID: AppleIDStore
    @EnvironmentObject private var signing: SigningStore

    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var confirmingSignOut = false

    var body: some View {
        Form {
            if let signedIn = appleID.email, appleID.isSignedIn {
                Section {
                    LabeledContent("Apple ID", value: signedIn)
                    if let team = appleID.teamName ?? appleID.teamID {
                        LabeledContent("Team", value: team)
                    }
                    LabeledContent("Account", value: appleID.isFree ? "Free" : "Paid developer")
                } footer: {
                    Text(appleID.isFree
                         ? "Ferry registers App IDs and gets fresh profiles when you install an app. Free accounts: apps last 7 days (Ferry renews them), up to 3 apps at a time and 10 new App IDs a week, and no push notifications."
                         : "Ferry registers App IDs and gets fresh profiles when you install an app.")
                }
            } else {
                Section {
                    TextField("Apple ID", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                    Button {
                        signIn()
                    } label: {
                        HStack {
                            Text("Sign In")
                            if appleID.isWorking { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(email.isEmpty || password.isEmpty || appleID.isWorking)
                } header: {
                    Text("Sign in with your Apple ID")
                } footer: {
                    Text(appleID.hasSetupFromInstallPage
                         ? "Use the Apple ID you installed Ferry with. Ferry picks up where the install page left off, so there's no second code."
                         : "Any Apple ID works; no paid developer account needed. Apple may send a code to your devices. Your password stays in this iPhone's Keychain.")
                }
            }

            Section {
                TextField("00008110-…", text: $appleID.udid)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
            } header: {
                Text("This iPhone's UDID")
            } footer: {
                Text("Apple needs it to let apps run on this iPhone. If you installed Ferry with your Apple ID, it's already filled in. Paired Apple TVs are registered automatically.")
            }

            Section {
                DisclosureGroup("Advanced") {
                    TextField("Anisette server (default)", text: $appleID.anisetteURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("Apple asks for device information at sign-in that iOS doesn't let apps create, so it comes from an anisette server. It never sees your password. Leave empty for the default (\(Self.defaultAnisette)), or use your own.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if appleID.isSignedIn {
                Section {
                    Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                }
            }
        }
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if email.isEmpty { email = appleID.email ?? "" } }
        // Signing in usually happens inside the Settings sheet, where the app-wide sheet can't show.
        .sheet(item: $appleID.codePrompt) { prompt in
            AppleIDCodeSheet(prompt: prompt)
        }
        .confirmationDialog("Sign out of your Apple ID?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { appleID.signOut() }
        } message: {
            Text("Apps you installed keep working until they expire. Sign in again to renew them.")
        }
        .alert("Apple ID", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    static let defaultAnisette = "ani.iloader.app"

    private func signIn() {
        Task {
            do {
                try await appleID.signIn(email: email, password: password, signing: signing)
                password = ""
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Asks for the two-factor code Apple sent. Shown from anywhere Ferry talks to Apple.
struct AppleIDCodeSheet: View {
    let prompt: AppleIDStore.CodePrompt
    @EnvironmentObject private var appleID: AppleIDStore
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.tint)
                    .padding(.top, 28)
                Text(prompt.smsNumber.map { "Enter the code Apple texted to the number ending \($0)" }
                     ?? "Enter the code Apple sent to your devices")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let lastError = prompt.lastError {
                    Text("That code didn't work (\(lastError)). Try again.")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                TextField("123456", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 36, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 48)
                    .onSubmit(submit)
                Button(action: submit) {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 48)
                .disabled(code.filter(\.isNumber).count < 6)
                Spacer()
            }
            .padding(.horizontal)
            .navigationTitle("Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { finish(nil) }
                }
            }
        }
        .interactiveDismissDisabled()
        .onAppear { focused = true }
        .onDisappear { prompt.respond(nil) }
    }

    private func submit() {
        let digits = code.filter(\.isNumber)
        guard digits.count >= 6 else { return }
        finish(digits)
    }

    private func finish(_ value: String?) {
        prompt.respond(value)
        appleID.codePrompt = nil
    }
}
