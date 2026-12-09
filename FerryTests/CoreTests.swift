import XCTest
import Security
@testable import Ferry

final class ProvisioningProfileTests: XCTestCase {
    func testParsesPlistEmbeddedInCMSBlob() throws {
        let profile = try ProvisioningProfile.parse(TestData.profileBlob(devices: ["00008006-000A1B2C3D4E5F60"]))
        XCTAssertEqual(profile.name, "Test Ad Hoc")
        XCTAssertEqual(profile.teamIdentifiers, ["ABCDE12345"])
        XCTAssertEqual(profile.kind, .adHoc)
        XCTAssertTrue(profile.includesDevice(" 00008006-000a1b2c3d4e5f60 "))
        XCTAssertFalse(profile.includesDevice("1234"))
        XCTAssertFalse(profile.isExpired(at: Date(timeIntervalSince1970: 0)))
    }

    func testKinds() throws {
        XCTAssertEqual(try ProvisioningProfile.parse(TestData.profileBlob(devices: nil)).kind, .appStore)
        XCTAssertEqual(try ProvisioningProfile.parse(TestData.profileBlob(devices: [], getTaskAllow: true)).kind, .development)
        XCTAssertEqual(try ProvisioningProfile.parse(TestData.profileBlob(devices: nil, allDevices: true)).kind, .enterprise)
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try ProvisioningProfile.parse(Data([0x30, 0x82, 0x01])))
    }
}

final class ManifestBuilderTests: XCTestCase {
    func testManifestAndInstallURL() throws {
        let ipa = URL(string: "https://127.0.0.1:8443/x/app.ipa")!
        let data = try ManifestBuilder.manifest(ipaURL: ipa, bundleIdentifier: "com.a.b", bundleVersion: "1.2", title: "Hi")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let item = try XCTUnwrap((plist["items"] as? [[String: Any]])?.first)
        let asset = try XCTUnwrap((item["assets"] as? [[String: String]])?.first)
        XCTAssertEqual(asset["url"], ipa.absoluteString)
        XCTAssertEqual((item["metadata"] as? [String: String])?["bundle-identifier"], "com.a.b")

        let link = ManifestBuilder.installURL(manifestURL: URL(string: "https://127.0.0.1:8443/x/manifest.plist")!)
        XCTAssertEqual(link?.absoluteString,
                       "itms-services://?action=download-manifest&url=https%3A%2F%2F127.0.0.1%3A8443%2Fx%2Fmanifest.plist")
    }
}

final class HTTPMessageTests: XCTestCase {
    func testParsesRequest() {
        let raw = Data("GET /abc/app%20x.ipa?x=1 HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-9\r\n\r\n".utf8)
        let request = HTTPRequest.parse(raw)
        XCTAssertEqual(request?.method, "GET")
        XCTAssertEqual(request?.path, "/abc/app x.ipa")
        XCTAssertEqual(request?.headers["range"], "bytes=0-9")
    }

    func testIncompleteRequest() {
        XCTAssertNil(HTTPRequest.parse(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)))
    }

    func testRanges() {
        XCTAssertNil(ByteRange.parse(nil, resourceSize: 100) as ByteRange??)
        XCTAssertEqual(ByteRange.parse("bytes=10-19", resourceSize: 100), .some(ByteRange(lowerBound: 10, upperBound: 19)))
        XCTAssertEqual(ByteRange.parse("bytes=90-", resourceSize: 100), .some(ByteRange(lowerBound: 90, upperBound: 99)))
        XCTAssertEqual(ByteRange.parse("bytes=-5", resourceSize: 100), .some(ByteRange(lowerBound: 95, upperBound: 99)))
        XCTAssertEqual(ByteRange.parse("bytes=50-500", resourceSize: 100), .some(ByteRange(lowerBound: 50, upperBound: 99)))
        XCTAssertEqual(ByteRange.parse("bytes=200-", resourceSize: 100), .some(nil))
    }
}

final class PackageValidatorTests: XCTestCase {
    func testValidAdHocPackageHasNoErrors() throws {
        let package = try TestData.package()
        XCTAssertTrue(package.canInstall, "\(package.issues)")
    }

    func testMissingWatchAppIsOnlyAWarning() throws {
        var package = try TestData.package()
        package.watchApps = []
        XCTAssertTrue(package.canInstall)
        XCTAssertTrue(package.issues.contains { $0.severity == .warning })
    }

    func testBareWatchBinaryCannotBeFixedBySigning() throws {
        var package = try TestData.package()
        package.container = package.watchApps[0]
        XCTAssertTrue(package.structuralIssues.contains { $0.severity == .error })
    }

    func testSigningIssuesAreMarked() throws {
        var package = try TestData.package()
        package.container.profile = nil
        let problem = try XCTUnwrap(package.issues.first { $0.severity == .error })
        XCTAssertTrue(problem.isSigning)
        XCTAssertFalse(package.structuralIssues.contains { $0.severity == .error })
    }

    func testAppStoreProfileIsError() throws {
        var package = try TestData.package()
        package.container.profile = try ProvisioningProfile.parse(TestData.profileBlob(devices: nil))
        XCTAssertFalse(package.canInstall)
    }

    func testExpiredProfileIsError() throws {
        let package = try TestData.package()
        let future = Date().addingTimeInterval(20 * 365 * 24 * 3600)
        XCTAssertTrue(PackageValidator.validate(package, now: future).contains { $0.severity == .error })
    }
}

final class SigningPlannerTests: XCTestCase {
    private func stored(_ appID: String, devices: [String]? = ["abc"], expires: TimeInterval = 3600) throws -> StoredProfile {
        var profile = try ProvisioningProfile.parse(TestData.profileBlob(devices: devices))
        profile.applicationIdentifier = appID
        profile.expirationDate = Date().addingTimeInterval(expires)
        return StoredProfile(id: UUID(), fileName: "x", profile: profile, importedAt: Date())
    }

    func testCovers() throws {
        let wildcard = try stored("ABCDE12345.com.example.*").profile
        XCTAssertTrue(wildcard.covers(bundleIdentifier: "com.example.app.watchkitapp"))
        XCTAssertFalse(wildcard.covers(bundleIdentifier: "org.other.app"))
        let exact = try stored("ABCDE12345.com.example.app").profile
        XCTAssertTrue(exact.covers(bundleIdentifier: "com.example.app"))
        XCTAssertFalse(exact.covers(bundleIdentifier: "com.example.app.watchkitapp"))
        XCTAssertEqual(exact.appIDPrefix, "ABCDE12345")
    }

    func testExactProfileBeatsWildcard() throws {
        let package = try TestData.package()
        let wildcard = try stored("ABCDE12345.*")
        let exactWatch = try stored("ABCDE12345.com.example.app.watchkitapp")
        let plan = SigningPlanner.plan(for: package, profiles: [wildcard, exactWatch], certificateFingerprint: nil)
        XCTAssertTrue(plan.isComplete)
        let watch = try XCTUnwrap(plan.assignments.first { $0.bundle.isWatchApp })
        XCTAssertEqual(watch.profile.id, exactWatch.id)
        XCTAssertEqual(watch.applicationIdentifier, "ABCDE12345.com.example.app.watchkitapp")
        let container = try XCTUnwrap(plan.assignments.first { !$0.bundle.isWatchApp })
        XCTAssertEqual(container.profile.id, wildcard.id)
    }

    func testMissingAndUnusableProfiles() throws {
        let package = try TestData.package()
        let expired = try stored("ABCDE12345.*", expires: -60)
        let appStore = try stored("ABCDE12345.*", devices: nil)
        let containerOnly = try stored("ABCDE12345.com.example.app")
        let plan = SigningPlanner.plan(for: package, profiles: [expired, appStore, containerOnly], certificateFingerprint: nil)
        XCTAssertFalse(plan.isComplete)
        XCTAssertEqual(plan.missing.map(\.bundleIdentifier), ["com.example.app.watchkitapp"])
    }

    func testCertificateMustBeInProfile() throws {
        var profile = try stored("ABCDE12345.*")
        profile.profile.certificateFingerprints = ["aaaa"]
        let package = try TestData.package()
        XCTAssertFalse(SigningPlanner.plan(for: package, profiles: [profile], certificateFingerprint: "bbbb").isComplete)
        XCTAssertTrue(SigningPlanner.plan(for: package, profiles: [profile], certificateFingerprint: "AAAA").isComplete)
    }

    func testEntitlementsAreMadeConcrete() {
        let source: [String: Any] = [
            "application-identifier": "ABCDE12345.*",
            "keychain-access-groups": ["ABCDE12345.*", "com.apple.token"],
            "com.apple.developer.associated-domains": "*",
            "get-task-allow": true,
            "aps-environment": "development",
        ]
        let result = SigningPlanner.entitlements(
            fromProfileEntitlements: source,
            applicationIdentifier: "ABCDE12345.com.example.app",
            teamIdentifier: "ABCDE12345"
        )
        XCTAssertEqual(result["application-identifier"] as? String, "ABCDE12345.com.example.app")
        XCTAssertEqual(result["keychain-access-groups"] as? [String], ["ABCDE12345.com.example.app", "com.apple.token"])
        XCTAssertNil(result["com.apple.developer.associated-domains"])
        XCTAssertEqual(result["get-task-allow"] as? Bool, true)
        XCTAssertEqual(result["aps-environment"] as? String, "development")
        XCTAssertEqual(result["com.apple.developer.team-identifier"] as? String, "ABCDE12345")
    }
}

final class BuildNumberTests: XCTestCase {
    func testFreshBuildNumberIsValidAndIncreasing() {
        let earlier = SigningService.freshBuildNumber(basedOn: "45", now: Date(timeIntervalSince1970: 1_790_000_000))
        let later = SigningService.freshBuildNumber(basedOn: "45", now: Date(timeIntervalSince1970: 1_790_000_600))
        XCTAssertTrue(earlier.hasPrefix("45."))
        XCTAssertNotNil(earlier.range(of: #"^\d+\.\d+$"#, options: .regularExpression))
        XCTAssertEqual(earlier.compare(later, options: .numeric), .orderedAscending)
        XCTAssertTrue(SigningService.freshBuildNumber(basedOn: "1.2.3").hasPrefix("1."))
        XCTAssertTrue(SigningService.freshBuildNumber(basedOn: "abc").hasPrefix("1."))
    }
}

final class IPAInspectorTests: XCTestCase {
    func testFindsNestedExtensions() {
        let paths: Set<String> = [
            "Payload/A.app/Info.plist",
            "Payload/A.app/PlugIns/Widget.appex/Info.plist",
            "Payload/A.app/PlugIns/Widget.appex/Widget",
            "Payload/A.app/Watch/W.app/Info.plist",
            "Payload/A.app/Watch/W.app/PlugIns/Complication.appex/Info.plist",
            "Payload/A.app/Frameworks/Lib.framework/Info.plist",
        ]
        XCTAssertEqual(IPAInspector.extensionRoots(in: paths, under: "Payload/A.app/"), [
            "Payload/A.app/PlugIns/Widget.appex/",
            "Payload/A.app/Watch/W.app/PlugIns/Complication.appex/",
        ])
    }
}

final class LocalCertificateTests: XCTestCase {
    func testGeneratedCertificateImportsAndRootIsReused() throws {
        let first = try LocalCertificate.makeMaterial(reusingRoot: nil, password: "pw")
        let identity = try PKCS12Vault.importPKCS12(first.serverPKCS12, password: "pw")
        let leaf = try XCTUnwrap(PKCS12Vault.certificate(of: identity))
        XCTAssertEqual(SecCertificateCopySubjectSummary(leaf) as String?, "localhost")
        _ = try PKCS12Vault.importPKCS12(first.rootPKCS12, password: "pw")
        XCTAssertNotNil(SecCertificateCreateWithData(nil, first.rootCertificate as CFData))

        let renewed = try LocalCertificate.makeMaterial(reusingRoot: first.rootPKCS12, password: "pw")
        XCTAssertEqual(renewed.rootCertificate, first.rootCertificate)
        XCTAssertNotEqual(renewed.serverPKCS12, first.serverPKCS12)

        let fresh = try LocalCertificate.makeMaterial(reusingRoot: nil, password: "pw")
        XCTAssertNotEqual(fresh.rootCertificate, first.rootCertificate)
    }

    func testServerCertificateChainsToRootForLoopbackOnly() throws {
        let material = try LocalCertificate.makeMaterial(reusingRoot: nil, password: "pw")
        let identity = try PKCS12Vault.importPKCS12(material.serverPKCS12, password: "pw")
        let leaf = try XCTUnwrap(PKCS12Vault.certificate(of: identity))
        let root = try XCTUnwrap(SecCertificateCreateWithData(nil, material.rootCertificate as CFData))

        func evaluate(_ host: String) -> Bool {
            var trust: SecTrust?
            SecTrustCreateWithCertificates([leaf] as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust)
            guard let trust else { return false }
            SecTrustSetAnchorCertificates(trust, [root] as CFArray)
            SecTrustSetNetworkFetchAllowed(trust, false)
            return SecTrustEvaluateWithError(trust, nil)
        }
        XCTAssertTrue(evaluate("localhost"))
        XCTAssertTrue(evaluate("127.0.0.1"))
        for option in LocalHostOption.allCases {
            XCTAssertTrue(evaluate(option.rawValue), option.rawValue)
        }
        XCTAssertFalse(evaluate("example.com"))
        XCTAssertFalse(evaluate("evil.sslip.io"))
    }
}

final class SigningOverrideTests: XCTestCase {
    private func stored(_ appID: String, team: String = "ABCDE12345") throws -> StoredProfile {
        var profile = try ProvisioningProfile.parse(TestData.profileBlob(devices: ["abc"]))
        profile.applicationIdentifier = appID
        profile.teamIdentifiers = [team]
        return StoredProfile(id: UUID(), fileName: "x", profile: profile, importedAt: Date())
    }

    func testOverrideRenamesBundlesAndMatchesProfiles() throws {
        let package = try TestData.package()
        var choices = SigningOverride()
        choices.rebase(package, to: "com.me.app")
        XCTAssertEqual(choices.bundleIdentifiers, [
            "com.example.app": "com.me.app",
            "com.example.app.watchkitapp": "com.me.app.watchkitapp",
        ])

        let mine = try stored("TEAM999999.com.me.*", team: "TEAM999999")
        XCTAssertFalse(SigningPlanner.plan(for: package, profiles: [mine], certificateFingerprint: nil).isComplete)
        let plan = SigningPlanner.plan(for: package, profiles: [mine], certificateFingerprint: nil, override: choices)
        XCTAssertTrue(plan.isComplete)
        XCTAssertEqual(plan.bundleIdentifierChanges["com.example.app.watchkitapp"], "com.me.app.watchkitapp")
        let watch = try XCTUnwrap(plan.assignments.first { $0.bundle.isWatchApp })
        XCTAssertEqual(watch.applicationIdentifier, "TEAM999999.com.me.app.watchkitapp")
    }

    func testTeamFilter() throws {
        let package = try TestData.package()
        let other = try stored("OTHER00000.*", team: "OTHER00000")
        let chosen = try stored("ABCDE12345.*")
        var choices = SigningOverride()
        choices.teamIdentifier = "ABCDE12345"
        let plan = SigningPlanner.plan(for: package, profiles: [other, chosen], certificateFingerprint: nil, override: choices)
        XCTAssertTrue(plan.isComplete)
        XCTAssertTrue(plan.assignments.allSatisfy { $0.profile.id == chosen.id })
        choices.teamIdentifier = "NOBODY0000"
        XCTAssertFalse(SigningPlanner.plan(for: package, profiles: [other, chosen], certificateFingerprint: nil, override: choices).isComplete)
    }

    func testMatchMyProfilesUsesWildcard() throws {
        let package = try TestData.package()
        let wildcard = try stored("TEAM999999.com.me.*", team: "TEAM999999")
        let suggestion = try XCTUnwrap(SigningPlanner.suggestOverride(for: package, profiles: [wildcard], certificateFingerprint: nil))
        XCTAssertEqual(suggestion.bundleIdentifier(for: "com.example.app"), "com.me.app")
        XCTAssertEqual(suggestion.bundleIdentifier(for: "com.example.app.watchkitapp"), "com.me.app.watchkitapp")
        XCTAssertTrue(SigningPlanner.plan(for: package, profiles: [wildcard], certificateFingerprint: nil, override: suggestion).isComplete)
    }

    func testMatchMyProfilesUsesExplicitProfiles() throws {
        let package = try TestData.package()
        let app = try stored("TEAM999999.org.mine.app", team: "TEAM999999")
        let watch = try stored("TEAM999999.org.mine.app.watchkitapp", team: "TEAM999999")
        let suggestion = try XCTUnwrap(SigningPlanner.suggestOverride(for: package, profiles: [app, watch], certificateFingerprint: nil))
        let plan = SigningPlanner.plan(for: package, profiles: [app, watch], certificateFingerprint: nil, override: suggestion)
        XCTAssertTrue(plan.isComplete, "\(suggestion)")
        XCTAssertEqual(plan.assignments.first { $0.bundle.isWatchApp }?.profile.id, watch.id)
    }

    func testNoSuggestionWithoutProfiles() throws {
        XCTAssertNil(SigningPlanner.suggestOverride(for: try TestData.package(), profiles: [], certificateFingerprint: nil))
    }
}

final class AltSourceTests: XCTestCase {
    func testDecodesModernAndLegacyApps() throws {
        let json = """
        {
          "name": "Test Source",
          "identifier": "com.test.source",
          "apps": [
            {
              "name": "Modern", "bundleIdentifier": "com.test.modern", "developerName": "Dev",
              "versions": [
                {"version": "2.0", "buildVersion": "20", "date": "2026-10-01T12:00:00Z",
                 "downloadURL": "https://example.com/m2.ipa", "size": 1234},
                {"version": "1.0", "date": "2025-01-01", "downloadURL": "https://example.com/m1.ipa"}
              ]
            },
            {
              "name": "Legacy", "bundleIdentifier": "com.test.legacy", "version": "3.1",
              "versionDate": "2024-05-01", "downloadURL": "https://example.com/l.ipa", "size": "99"
            },
            { "name": "Broken" },
            { "name": "No versions", "bundleIdentifier": "com.test.none", "versions": [{"version": "1"}] }
          ],
          "news": []
        }
        """
        let source = try JSONDecoder().decode(AltSource.self, from: Data(json.utf8))
        XCTAssertEqual(source.name, "Test Source")
        XCTAssertEqual(source.apps.map(\.bundleIdentifier), ["com.test.modern", "com.test.legacy", "com.test.none"])
        let modern = source.apps[0]
        XCTAssertEqual(modern.latest?.version, "2.0")
        XCTAssertEqual(modern.latest?.buildVersion, "20")
        XCTAssertEqual(modern.latest?.size, 1234)
        XCTAssertNotNil(modern.latest?.releaseDate)
        XCTAssertNotNil(modern.versions[1].releaseDate)
        let legacy = source.apps[1]
        XCTAssertEqual(legacy.latest?.version, "3.1")
        XCTAssertEqual(legacy.latest?.size, 99)
        XCTAssertEqual(legacy.latest?.downloadURL.absoluteString, "https://example.com/l.ipa")
        XCTAssertNil(source.apps[2].latest)

        // Round-trips through the cache format.
        let again = try JSONDecoder().decode(AltSource.self, from: JSONEncoder().encode(source))
        XCTAssertEqual(again, source)
    }

    func testVersionComparison() {
        XCTAssertTrue(AppVersion.isNewer(version: "1.10", build: nil, than: "1.9", installedBuild: "9"))
        XCTAssertFalse(AppVersion.isNewer(version: "1.9", build: nil, than: "1.10", installedBuild: "1"))
        XCTAssertFalse(AppVersion.isNewer(version: "2.0", build: nil, than: "2.0", installedBuild: "5"))
        XCTAssertTrue(AppVersion.isNewer(version: "2.0", build: "6", than: "2.0", installedBuild: "5"))
        XCTAssertFalse(AppVersion.isNewer(version: "2.0", build: "5", than: "2.0", installedBuild: "5"))
    }

    @MainActor
    func testSourceLinks() {
        XCTAssertEqual(SourceStore.sourceURL(from: " example.com/apps.json ")?.absoluteString, "https://example.com/apps.json")
        XCTAssertEqual(SourceStore.sourceURL(from: "altstore://source?url=https://a.b/s.json")?.absoluteString, "https://a.b/s.json")
        XCTAssertEqual(SourceStore.sourceURL(from: "feather://source/https://a.b/s.json")?.absoluteString, "https://a.b/s.json")
        XCTAssertNil(SourceStore.sourceURL(from: "nonsense"))
    }
}

final class InstallHistoryTests: XCTestCase {
    private func record(version: String, build: String, expires: Date? = nil) -> InstallRecord {
        InstallRecord(title: "App", packageID: nil, originalBundleIdentifier: "com.example.app",
                      installedBundleIdentifier: "com.example.app", version: version, build: build,
                      installedAt: Date(), expiresAt: expires, destination: .iPhone)
    }

    private func version(_ value: String, build: String? = nil) -> AltSource.Version {
        AltSource.Version(version: value, buildVersion: build, date: nil, localizedDescription: nil,
                          downloadURL: URL(string: "https://example.com/a.ipa")!, size: nil, minOSVersion: nil)
    }

    func testStatus() throws {
        var package = try TestData.package() // version 1.0, build 1.0
        let installed = record(version: "1.0", build: "1.0")
        XCTAssertFalse(InstallStatus.check(installed, library: package, sourceVersion: version("1.0")).needsAttention)

        let fromSource = InstallStatus.check(installed, library: package, sourceVersion: version("1.1"))
        XCTAssertEqual(fromSource.availableVersion, "1.1")
        XCTAssertFalse(fromSource.availableInLibrary)

        package.container.shortVersion = "1.1"
        let downloaded = InstallStatus.check(installed, library: package, sourceVersion: version("1.1"))
        XCTAssertEqual(downloaded.availableVersion, "1.1")
        XCTAssertTrue(downloaded.availableInLibrary)

        let libraryOnly = InstallStatus.check(installed, library: package, sourceVersion: nil)
        XCTAssertEqual(libraryOnly.availableVersion, "1.1")
        XCTAssertTrue(libraryOnly.availableInLibrary)

        let soon = InstallStatus.check(record(version: "1.0", build: "1.0", expires: Date().addingTimeInterval(3600)), library: nil, sourceVersion: nil)
        XCTAssertTrue(soon.expiresSoon && !soon.expired)
        let gone = InstallStatus.check(record(version: "1.0", build: "1.0", expires: Date().addingTimeInterval(-60)), library: nil, sourceVersion: nil)
        XCTAssertTrue(gone.expired)
    }

    @MainActor
    func testRecordAndReconcileAppleTV() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = InstallHistory(directory: folder)
        let package = try TestData.package()
        let tv = UUID()

        // Installed by Ferry under a different bundle ID.
        var signed = package
        signed.container.bundleIdentifier = "com.me.app"
        history.recordInstall(original: package, installed: signed, destination: .appleTV(id: tv, name: "Den"), confirmed: true)
        history.recordInstall(original: package, installed: signed, destination: .iPhone, confirmed: false)
        XCTAssertEqual(history.records.count, 2)

        // The TV still has it, at the same version; and it has a source app Ferry didn't install.
        let sourceApp = AltSource.App(name: "Other", bundleIdentifier: "com.other.tv", developerName: nil, subtitle: nil,
                                      localizedDescription: nil, iconURL: nil, versions: [])
        let reconcileWith: ([AppleTVApp]) -> Void = { apps in
            history.reconcile(appleTV: tv, name: "Den", apps: apps, packages: [package], overrides: [:]) { id in
                id == "com.other.tv" ? (URL(string: "https://example.com/s.json")!, sourceApp) : nil
            }
        }
        reconcileWith([
            AppleTVApp(bundleId: "com.me.app", name: "App", version: "1.0", build: "1.28000000"),
            AppleTVApp(bundleId: "com.other.tv", name: "Other", version: "2.0", build: "5"),
            AppleTVApp(bundleId: "com.unrelated", name: "Unrelated", version: "1", build: "1"),
        ])
        let onTV = history.records.filter { $0.destination.key == tv.uuidString }
        XCTAssertEqual(Set(onTV.map(\.installedBundleIdentifier)), ["com.me.app", "com.other.tv"])
        // Same version as recorded, so the app's own build number is kept (not Ferry's signed one).
        XCTAssertEqual(onTV.first { $0.installedBundleIdentifier == "com.me.app" }?.build, "1.0")

        // Removed from the TV: its record goes; the iPhone record stays.
        reconcileWith([])
        XCTAssertTrue(history.records.allSatisfy { $0.destination == .iPhone })
        XCTAssertEqual(history.records.count, 1)

        // Persisted.
        XCTAssertEqual(InstallHistory(directory: folder).records, history.records)
        history.pruneAppleTVs(keeping: [])
        XCTAssertEqual(history.records.count, 1)
    }
}

final class EntitlementMergeTests: XCTestCase {
    /// A minimal 64-bit Mach-O whose code signature holds `entitlements`.
    static func machO(entitlements: [String: Any]) throws -> Data {
        func le(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
        func be(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
        let xml = [UInt8](try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0))
        let entitlementsBlob = be(0xFADE7171) + be(UInt32(8 + xml.count)) + xml
        let superBlob = be(0xFADE0CC0) + be(UInt32(12 + 8 + entitlementsBlob.count)) + be(1)
            + be(5) + be(20) + entitlementsBlob
        let signatureOffset: UInt32 = 32 + 16
        let header = le(0xFEEDFACF) + le(0x0100000C) + le(0) + le(2) + le(1) + le(16) + le(0) + le(0)
        let command = le(0x1D) + le(16) + le(signatureOffset) + le(UInt32(superBlob.count))
        return Data(header + command + superBlob)
    }

    func testReadsEntitlementsFromThinAndFatBinaries() throws {
        let wanted: [String: Any] = ["keychain-access-groups": ["OLDTEAM123.com.dev.shared"], "aps-environment": "production"]
        let thin = try Self.machO(entitlements: wanted)
        XCTAssertEqual(MachOEntitlements.read(thin)?["keychain-access-groups"] as? [String], ["OLDTEAM123.com.dev.shared"])

        func be(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
        let offset: UInt32 = 4096
        var fat = be(0xCAFEBABE) + be(1) + be(0x0100000C) + be(0) + be(offset) + be(UInt32(thin.count)) + be(14)
        fat += [UInt8](repeating: 0, count: Int(offset) - fat.count) + [UInt8](thin)
        XCTAssertEqual(MachOEntitlements.read(Data(fat))?["aps-environment"] as? String, "production")

        XCTAssertNil(MachOEntitlements.read(Data([1, 2, 3])))
        XCTAssertNil(MachOEntitlements.read(Data(repeating: 0, count: 64)))
    }

    func testSharedKeychainGroupsSurviveSigning() {
        let profile: [String: Any] = [
            "application-identifier": "NEWTEAM999.*",
            "keychain-access-groups": ["NEWTEAM999.*", "com.apple.token"],
            "aps-environment": "development",
        ]
        let binary: [String: Any] = ["keychain-access-groups": [
            "OLDTEAM123.com.dev.app.shared", "OLDTEAM123.com.dev.app", "com.apple.token", "group.not.allowed",
        ]]
        let result = SigningPlanner.entitlements(
            fromProfileEntitlements: profile,
            applicationIdentifier: "NEWTEAM999.com.dev.app.notifications",
            teamIdentifier: "NEWTEAM999",
            binaryEntitlements: binary
        )
        XCTAssertEqual(result["keychain-access-groups"] as? [String],
                       ["NEWTEAM999.com.dev.app.shared", "NEWTEAM999.com.dev.app", "com.apple.token"])
        XCTAssertEqual(result["aps-environment"] as? String, "development")

        // Renamed bundle IDs move with their keychain group.
        let renamed = SigningPlanner.keychainGroups(["OLDTEAM123.com.dev.app"], prefix: "NEWTEAM999",
                                                    allowed: ["NEWTEAM999.*"], changes: ["com.dev.app": "com.me.app"])
        XCTAssertEqual(renamed, ["NEWTEAM999.com.me.app"])

        // A profile with only specific groups keeps out anything else.
        let narrow = SigningPlanner.keychainGroups(["OLDTEAM123.a", "OLDTEAM123.b"], prefix: "NEWTEAM999",
                                                   allowed: ["NEWTEAM999.a"], changes: [:])
        XCTAssertEqual(narrow, ["NEWTEAM999.a"])

        // Without the binary's groups, the bundle's own group is used as before.
        let plain = SigningPlanner.entitlements(fromProfileEntitlements: profile,
                                                applicationIdentifier: "NEWTEAM999.com.dev.app", teamIdentifier: "NEWTEAM999")
        XCTAssertEqual(plain["keychain-access-groups"] as? [String], ["NEWTEAM999.com.dev.app", "com.apple.token"])
    }
}

final class AppleIDTests: XCTestCase {
    /// Made with: openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt (password "pass word"),
    /// the way the install workflow hands sign-in state to the app.
    private let fixture = "U2FsdGVkX1/MKkuAgMSsh5d4k6+BGyThvbhnhIUKvFU3nBjV7nofP8bFhPMUIsStEOAMJye8Bnlwj/lAzKrw2XF7RfiI06rcUT6HT9F7QqYOBekRPQFXWyHGSZtZGf6j"

    func testDecryptsInstallPageHandOver() throws {
        let data = try XCTUnwrap(Data(base64Encoded: fixture))
        let plain = try XCTUnwrap(AppleIDStore.decryptOpenSSL(data, password: "pass word", iterations: 200_000))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertEqual(json["email"] as? String, "me@example.com")
        XCTAssertEqual(json["udid"] as? String, "00008110-001A2B3C4D5E6F70")
        XCTAssertNil(AppleIDStore.decryptOpenSSL(data, password: "wrong", iterations: 200_000))
        XCTAssertNil(AppleIDStore.decryptOpenSSL(Data("nope".utf8), password: "pass word", iterations: 200_000))
    }

    @MainActor
    func testFreeAccountBundleIdentifiers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let signing = SigningStore(directory: folder.appendingPathComponent("profiles"))
        let appleID = AppleIDStore(directory: folder.appendingPathComponent("appleid"))
        var package = try TestData.package()
        package.extensions = [BundleInfo(path: "Payload/Host.app/PlugIns/W.appex/",
                                         plist: ["CFBundleIdentifier": "org.other.widget"],
                                         hasCodeSignature: true, profile: nil)]
        appleID.setTeamForTesting("TEAM123456")
        appleID.chooseBundleIdentifiers(for: package, signing: signing)
        let choices = try XCTUnwrap(signing.signingOverride(for: package))
        XCTAssertEqual(choices.bundleIdentifier(for: "com.example.app"), "com.example.app.TEAM123456")
        XCTAssertEqual(choices.bundleIdentifier(for: "com.example.app.watchkitapp"), "com.example.app.TEAM123456.watchkitapp")
        XCTAssertEqual(choices.bundleIdentifier(for: "org.other.widget"), "com.example.app.TEAM123456.widget")

        // Choices already made are kept.
        var mine = SigningOverride()
        mine.rebase(package, to: "com.me.app")
        signing.setOverride(mine, for: package)
        appleID.chooseBundleIdentifiers(for: package, signing: signing)
        XCTAssertEqual(signing.signingOverride(for: package)?.bundleIdentifier(for: "com.example.app"), "com.me.app")
        signing.setOverride(nil, for: package)
    }
}

enum TestData {
    static func profileBlob(devices: [String]?, getTaskAllow: Bool = false, allDevices: Bool = false) throws -> Data {
        var plist: [String: Any] = [
            "Name": "Test Ad Hoc",
            "TeamIdentifier": ["ABCDE12345"],
            "TeamName": "Test Team",
            "ExpirationDate": Date().addingTimeInterval(365 * 24 * 3600),
            "Entitlements": ["application-identifier": "ABCDE12345.com.example.app", "get-task-allow": getTaskAllow],
        ]
        if let devices { plist["ProvisionedDevices"] = devices }
        if allDevices { plist["ProvisionsAllDevices"] = true }
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return Data([0x30, 0x80, 0x06, 0x09]) + xml + Data([0xA0, 0x82, 0x00, 0x00])
    }

    static func package() throws -> AppPackage {
        let profile = try ProvisioningProfile.parse(profileBlob(devices: ["abc"]))
        let container = BundleInfo(
            path: "Payload/Host.app/",
            plist: ["CFBundleIdentifier": "com.example.app", "CFBundleShortVersionString": "1.0", "DTPlatformName": "iphoneos", "UIDeviceFamily": [1]],
            hasCodeSignature: true,
            profile: profile
        )
        let watch = BundleInfo(
            path: "Payload/Host.app/Watch/Face.app/",
            plist: ["CFBundleIdentifier": "com.example.app.watchkitapp", "DTPlatformName": "watchos", "UIDeviceFamily": [4],
                    "WKApplication": true, "WKCompanionAppBundleIdentifier": "com.example.app"],
            hasCodeSignature: true,
            profile: profile
        )
        return AppPackage(id: UUID(), storedFileName: "x.ipa", originalFileName: "x.ipa", importedAt: Date(),
                          fileSize: 1, container: container, watchApps: [watch])
    }
}
