// Free Apple ID signing: Swift wrapper over `ferry_apple_provision` in Packages/ATVBridge,
// which calls Packages/AppleAccount (isideload).
import ATVBridge
import Foundation

enum AppleIDBridge {
    struct Request: Encodable {
        struct Bundle: Encodable {
            var identifier: String
            var name: String
        }

        var email: String
        var password: String
        var anisetteURL: String?
        var storageDir: String
        /// UDID → name.
        var devices: [[String]]
        var bundles: [Bundle]
        var p12Password: String

        enum CodingKeys: String, CodingKey {
            case email, password, devices, bundles
            case anisetteURL = "anisette_url"
            case storageDir = "storage_dir"
            case p12Password = "p12_password"
        }
    }

    struct Result: Decodable {
        struct Profile: Decodable {
            var bundleIdentifier: String
            var profile: String

            enum CodingKeys: String, CodingKey {
                case bundleIdentifier = "bundle_identifier"
                case profile
            }
        }

        var teamID: String
        var teamName: String?
        var free: Bool
        var p12: String
        var profiles: [Profile]

        enum CodingKeys: String, CodingKey {
            case teamID = "team_id"
            case teamName = "team_name"
            case free, p12, profiles
        }
    }

    struct CodeRequest: Decodable {
        var lastError: String?
        var smsNumber: String?

        enum CodingKeys: String, CodingKey {
            case lastError = "last_error"
            case smsNumber = "sms_number"
        }
    }

    struct BridgeFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let queue = DispatchQueue(label: "ferry.appleid", qos: .userInitiated)

    /// Signs in and provisions. `code` is called on a background thread when Apple asks for a
    /// two-factor code and may block until the person answers; return nil to give up.
    static func provision(_ request: Request, code: @escaping (CodeRequest) -> String?) async throws -> Result {
        let json = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let box = Unmanaged.passRetained(CodeBox(code))
                defer { box.release() }
                var out: UnsafeMutablePointer<CChar>?
                let error = String(decoding: json, as: UTF8.self).withCString { requestJSON in
                    ferry_apple_provision(requestJSON, codeTrampoline, box.toOpaque(), &out)
                }
                if let error {
                    let message = String(cString: error)
                    atv_free_string(error)
                    continuation.resume(throwing: BridgeFailure(message: message))
                    return
                }
                guard let out else {
                    continuation.resume(throwing: BridgeFailure(message: "Apple didn't return anything."))
                    return
                }
                let text = String(cString: out)
                atv_free_string(out)
                do {
                    continuation.resume(returning: try JSONDecoder().decode(Result.self, from: Data(text.utf8)))
                } catch {
                    continuation.resume(throwing: BridgeFailure(message: "Couldn't read Apple's answer."))
                }
            }
        }
    }
}

private final class CodeBox {
    let provide: (AppleIDBridge.CodeRequest) -> String?
    init(_ provide: @escaping (AppleIDBridge.CodeRequest) -> String?) { self.provide = provide }
}

private let codeTrampoline: FerryCodeCallback = { context, requestJSON, outCode, capacity in
    guard let context, let outCode, capacity > 0 else { return }
    let box = Unmanaged<CodeBox>.fromOpaque(context).takeUnretainedValue()
    let request = requestJSON
        .flatMap { try? JSONDecoder().decode(AppleIDBridge.CodeRequest.self, from: Data(String(cString: $0).utf8)) }
        ?? AppleIDBridge.CodeRequest()
    let code = box.provide(request)?.filter(\.isNumber) ?? ""
    let bytes = Array(code.utf8.prefix(capacity - 1))
    for (index, byte) in bytes.enumerated() { outCode[index] = CChar(bitPattern: byte) }
    outCode[bytes.count] = 0
}
