import CommonCrypto
import Foundation
import Security

/// Signing with a free Apple ID (no paid developer account): Ferry signs in, then for each app
/// registers App IDs and downloads profiles right before signing, the way Xcode does.
/// The certificate and profiles land in the same `SigningStore` as imported ones, so signing
/// itself works exactly as with your own `.p12`.
@MainActor
final class AppleIDStore: ObservableObject {
    /// Shown while Apple waits for a two-factor code.
    struct CodePrompt: Identifiable {
        let id = UUID()
        let smsNumber: String?
        let lastError: String?
        let respond: (String?) -> Void
    }

    @Published private(set) var email: String?
    @Published private(set) var teamID: String?
    @Published private(set) var teamName: String?
    @Published private(set) var isFree = true
    @Published private(set) var isWorking = false
    @Published private(set) var status: String?
    @Published var codePrompt: CodePrompt?
    /// This iPhone's UDID, registered with the account. Filled in by the install page's
    /// Apple ID setup, or typed in.
    @Published var udid: String {
        didSet { defaults.set(udid, forKey: Keys.udid) }
    }
    /// Anisette server (device information Apple requires at sign-in). Empty: the default.
    @Published var anisetteURL: String {
        didSet { defaults.set(anisetteURL, forKey: Keys.anisette) }
    }

    var isSignedIn: Bool { email != nil && password(for: email ?? "") != nil }

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let email = "appleID.email"
        static let team = "appleID.team"
        static let teamName = "appleID.teamName"
        static let free = "appleID.free"
        static let udid = "appleID.udid"
        static let anisette = "appleID.anisette"
    }
    private static let keychainService = "Ferry.AppleID"

    /// Anisette state and the certificate's private key live here, so Apple keeps seeing the
    /// same "device" (no repeated 2FA) and the same certificate is re-used.
    let storageDirectory: URL

    init(directory: URL? = nil) {
        storageDirectory = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppleID", isDirectory: true)
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let saved = UserDefaults.standard
        udid = saved.string(forKey: Keys.udid) ?? ""
        anisetteURL = saved.string(forKey: Keys.anisette) ?? ""
        email = saved.string(forKey: Keys.email)
        teamID = saved.string(forKey: Keys.team)
        teamName = saved.string(forKey: Keys.teamName)
        isFree = saved.object(forKey: Keys.free) as? Bool ?? true
    }

    // MARK: Signing in

    enum AppleIDError: LocalizedError {
        case notSignedIn
        case needsUDID

        var errorDescription: String? {
            switch self {
            case .notSignedIn: return "Sign in with your Apple ID in Settings › Signing first."
            case .needsUDID: return "Enter this iPhone's UDID in Settings › Signing › Apple ID, so Apple can register it."
            }
        }
    }

    /// Signs in, gets the development certificate and saves it for signing.
    func signIn(email: String, password: String, signing: SigningStore) async throws {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        importSetupIfPresent(password: password, email: email)
        let result = try await run(email: email, password: password, bundles: [], extraDevices: [])
        try savePassword(password, for: email)
        self.email = email
        defaults.set(email, forKey: Keys.email)
        try importCertificate(result, password: lastP12Password, into: signing)
    }

    func signOut() {
        if let email { deletePassword(for: email) }
        email = nil
        teamID = nil
        teamName = nil
        for key in [Keys.email, Keys.team, Keys.teamName, Keys.free] { defaults.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: storageDirectory)
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
    }

    // MARK: Preparing an app

    /// Bundle IDs a free account can register for `package`: its own (if it's Ferry, or the
    /// person chose some), otherwise `<original>.<team>`, which no other account can have.
    /// Saved as the app's signing override, so updates use the same IDs.
    func chooseBundleIdentifiers(for package: AppPackage, signing: SigningStore) {
        guard let teamID else { return }
        // Ferry itself keeps the ID it already has; choices someone made stay as they are.
        if package.container.bundleIdentifier == Bundle.main.bundleIdentifier { return }
        if let existing = signing.signingOverride(for: package),
           !existing.bundleIdentifiers.isEmpty || existing.teamIdentifier != nil { return }
        var choices = signing.signingOverride(for: package) ?? SigningOverride()
        let original = package.container.bundleIdentifier
        choices.rebase(package, to: "\(original).\(teamID)")
        // Extensions with unrelated IDs go under the app's new ID.
        let newApp = choices.bundleIdentifier(for: original)
        for bundle in package.signableBundles where choices.bundleIdentifiers[bundle.bundleIdentifier] == nil
            && bundle.bundleIdentifier != original {
            let last = bundle.bundleIdentifier.split(separator: ".").last.map(String.init) ?? "extension"
            choices.bundleIdentifiers[bundle.bundleIdentifier] = "\(newApp).\(last)"
        }
        choices.teamIdentifier = teamID
        signing.setOverride(choices, for: package)
    }

    /// Registers App IDs and fetches fresh profiles for every bundle in `package`, then saves
    /// them (and the certificate) for signing. Call right before signing.
    func prepare(_ package: AppPackage, signing: SigningStore, appleTVs: [String]) async throws {
        guard let email, let password = password(for: email) else { throw AppleIDError.notSignedIn }
        chooseBundleIdentifiers(for: package, signing: signing)
        let choices = signing.signingOverride(for: package)
        let bundles = package.signableBundles.map { bundle in
            AppleIDBridge.Request.Bundle(
                identifier: choices?.bundleIdentifier(for: bundle.bundleIdentifier) ?? bundle.bundleIdentifier,
                name: bundle.displayName
            )
        }
        status = "Getting profiles from Apple…"
        defer { status = nil }
        let result = try await run(email: email, password: password, bundles: bundles, extraDevices: appleTVs)
        try importCertificate(result, password: lastP12Password, into: signing)
        signing.replaceProfiles(result.profiles.compactMap { Data(base64Encoded: $0.profile) })
    }

    /// For unit tests: act as if signed in to `team`.
    func setTeamForTesting(_ team: String) { teamID = team }

    // MARK: Talking to Apple

    private var lastP12Password = ""

    private func run(
        email: String,
        password: String,
        bundles: [AppleIDBridge.Request.Bundle],
        extraDevices: [String]
    ) async throws -> AppleIDBridge.Result {
        isWorking = true
        defer { isWorking = false }
        var devices: [[String]] = []
        let ownUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !ownUDID.isEmpty { devices.append([ownUDID, "iPhone"]) }
        for tv in extraDevices where !tv.isEmpty { devices.append([tv, "Apple TV"]) }
        if devices.isEmpty && !bundles.isEmpty { throw AppleIDError.needsUDID }

        lastP12Password = UUID().uuidString
        let request = AppleIDBridge.Request(
            email: email,
            password: password,
            anisetteURL: anisetteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : anisetteURL,
            storageDir: storageDirectory.path,
            devices: devices,
            bundles: bundles,
            p12Password: lastP12Password
        )
        let result = try await AppleIDBridge.provision(request) { [weak self] ask in
            self?.askForCode(ask)
        }
        teamID = result.teamID
        teamName = result.teamName
        isFree = result.free
        defaults.set(result.teamID, forKey: Keys.team)
        defaults.set(result.teamName, forKey: Keys.teamName)
        defaults.set(result.free, forKey: Keys.free)
        return result
    }

    private func importCertificate(_ result: AppleIDBridge.Result, password: String, into signing: SigningStore) throws {
        guard let p12 = Data(base64Encoded: result.p12) else { return }
        try signing.importCertificate(p12: p12, password: password)
    }

    /// Called from the bridge's thread; blocks until the person answers.
    nonisolated private func askForCode(_ ask: AppleIDBridge.CodeRequest) -> String? {
        final class Box: @unchecked Sendable {
            var value: String?
            var answered = false
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            self.codePrompt = CodePrompt(smsNumber: ask.smsNumber, lastError: ask.lastError) { code in
                guard !box.answered else { return }
                box.answered = true
                box.value = code
                done.signal()
            }
        }
        done.wait()
        return box.value
    }

    // MARK: Hand-over from the install page

    /// The install page's Apple ID route leaves its sign-in state in Ferry's bundle, encrypted
    /// with the Apple ID password. Using it means no second two-factor prompt, and the same
    /// certificate that signed this copy of Ferry.
    private func importSetupIfPresent(password: String, email: String) {
        let state = storageDirectory.appendingPathComponent("state.json")
        guard !FileManager.default.fileExists(atPath: state.path),
              let url = Bundle.main.url(forResource: "AppleIDSetup", withExtension: "enc"),
              let encrypted = try? Data(contentsOf: url),
              let plain = Self.decryptOpenSSL(encrypted, password: password, iterations: 200_000),
              let setup = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              (setup["email"] as? String)?.lowercased() == email.lowercased(),
              let stateObject = setup["state"],
              let stateData = try? JSONSerialization.data(withJSONObject: stateObject) else { return }
        try? stateData.write(to: state, options: [.atomic, .completeFileProtection])
        if udid.isEmpty, let setupUDID = setup["udid"] as? String { udid = setupUDID }
    }

    /// Whether this copy of Ferry came with Apple ID sign-in from the install page.
    var hasSetupFromInstallPage: Bool {
        Bundle.main.url(forResource: "AppleIDSetup", withExtension: "enc") != nil
    }

    /// Decrypts `openssl enc -aes-256-cbc -pbkdf2 -iter N -salt` output.
    nonisolated static func decryptOpenSSL(_ data: Data, password: String, iterations: UInt32) -> Data? {
        let magic = Data("Salted__".utf8)
        guard data.count > 16 + kCCBlockSizeAES128, data.prefix(8) == magic else { return nil }
        let salt = data.subdata(in: 8..<16)
        let cipher = data.subdata(in: 16..<data.count)

        var derived = [UInt8](repeating: 0, count: 48)
        let passwordBytes = Array(password.utf8)
        let status = salt.withUnsafeBytes { saltPtr in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                passwordBytes.map { Int8(bitPattern: $0) }, passwordBytes.count,
                saltPtr.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                &derived, derived.count
            )
        }
        guard Int(status) == kCCSuccess else { return nil }
        let key = Array(derived[0..<32])
        let iv = Array(derived[32..<48])

        var output = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var moved = 0
        let result = cipher.withUnsafeBytes { cipherPtr in
            CCCrypt(
                CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                key, key.count, iv,
                cipherPtr.baseAddress, cipher.count,
                &output, output.count, &moved
            )
        }
        guard Int(result) == kCCSuccess else { return nil }
        return Data(output.prefix(moved))
    }

    // MARK: Keychain

    private func password(for email: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: email,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func savePassword(_ password: String, for email: String) throws {
        deletePassword(for: email)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: email,
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw AppleIDBridge.BridgeFailure(message: "Couldn't save the password in the Keychain (\(status)).")
        }
    }

    private func deletePassword(for email: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: email,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
