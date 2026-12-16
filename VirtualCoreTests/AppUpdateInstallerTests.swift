import Foundation
import Testing
import BuddyFoundation
@testable import VirtualCore

/// These use small apps with ad hoc signatures, in packages made with the same tools as the real ones. They run
/// one at a time because starting that many tools at once holds up tests that depend on timing.
@Suite(.serialized)
final class AppUpdateInstallerTests {
    private static let identifier = "com.neiljohn.hypervisaur.update-tests"

    private let directory: URL
    private let installedURL: URL
    private let installer: AppUpdateInstaller

    init() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "AppUpdateInstallerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        installedURL = directory.appending(path: "Applications/Example.app", directoryHint: .isDirectory)
        installer = AppUpdateInstaller(
            appURL: installedURL,
            stagingURL: directory.appending(path: "Updates", directoryHint: .isDirectory),
            requirement: "identifier \"\(Self.identifier)\""
        )
        try await Self.makeApp(at: installedURL, version: "1.0.0")
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func makeApp(at url: URL, version: String, identifier: String = identifier, minimumSystem: String = "14.0") async throws {
        let contentsURL = url.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contentsURL.appending(path: "MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: contentsURL.appending(path: "Resources"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: contentsURL.appending(path: "MacOS/Example").path)
        try Data("Resource".utf8).write(to: contentsURL.appending(path: "Resources/resource.txt"))

        let info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleExecutable": "Example",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "LSMinimumSystemVersion": minimumSystem
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contentsURL.appending(path: "Info.plist"))
        try await HostCommand.run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, url.path])
    }

    private func makePackage(version: String, identifier: String = identifier, minimumSystem: String = "14.0", modify: (URL) throws -> Void = { _ in }) async throws -> URL {
        let workURL = directory.appending(path: "Package-\(UUID().uuidString)", directoryHint: .isDirectory)
        let rootURL = workURL.appending(path: "root", directoryHint: .isDirectory)
        let appURL = rootURL.appending(path: "Example.app", directoryHint: .isDirectory)
        try await Self.makeApp(at: appURL, version: version, identifier: identifier, minimumSystem: minimumSystem)
        try modify(appURL)

        let componentURL = workURL.appending(path: "component.pkg")
        let packageURL = workURL.appending(path: "Example.pkg")
        try await HostCommand.run("/usr/bin/pkgbuild", ["--root", rootURL.path, "--install-location", "/Applications", "--identifier", "\(identifier).pkg", "--version", version, componentURL.path])
        try await HostCommand.run("/usr/bin/productbuild", ["--package", componentURL.path, packageURL.path])
        return packageURL
    }

    private func version(of url: URL) throws -> String? {
        let data = try Data(contentsOf: url.appending(path: "Contents/Info.plist"))
        return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    private func expectRejection(of packageURL: URL, because reason: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            _ = try await installer.stage(packageURL: packageURL, version: "1.1.0")
            Issue.record("The package was accepted", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(reason), "\(error.localizedDescription)", sourceLocation: sourceLocation)
        }
    }

    private var stagedItems: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: installer.stagingURL.path)) ?? []
    }

    @Test func updateTakesThePlaceOfTheInstalledApp() async throws {
        #expect(installer.method == .inPlace)

        let packageURL = try await makePackage(version: "1.1.0")
        let update = try await installer.stage(packageURL: packageURL, version: "1.1.0")
        #expect(try version(of: installedURL) == "1.0.0", "nothing is installed yet")
        #expect(stagedItems == ["1.1.0"])

        try installer.install(update)
        #expect(try version(of: installedURL) == "1.1.0")
        try installer.verify(installedURL, version: "1.1.0")

        #expect(installer.restoreStagedUpdate(newerThan: "1.1.0") == nil)
        #expect(stagedItems.isEmpty, "the replaced version is removed")
    }

    @Test func changedAppsAreRejected() async throws {
        let packageURL = try await makePackage(version: "1.1.0") { appURL in
            try Data("Changed".utf8).write(to: appURL.appending(path: "Contents/Resources/resource.txt"))
        }

        await expectRejection(of: packageURL, because: "isn’t signed as expected")
        #expect(stagedItems.isEmpty)
    }

    @Test func appsChangedAfterStagingArentInstalled() async throws {
        let update = try await installer.stage(packageURL: makePackage(version: "1.1.0"), version: "1.1.0")
        try Data("Changed".utf8).write(to: update.appURL.appending(path: "Contents/Resources/resource.txt"))

        #expect(throws: Failure.self) { try installer.install(update) }
        #expect(try version(of: installedURL) == "1.0.0")
    }

    @Test func otherAppsAreRejected() async throws {
        let packageURL = try await makePackage(version: "1.1.0", identifier: "com.example.other")
        await expectRejection(of: packageURL, because: "isn’t signed as expected")
    }

    @Test func packagesWithAnotherVersionAreRejected() async throws {
        let packageURL = try await makePackage(version: "0.9.0")
        await expectRejection(of: packageURL, because: "doesn’t have Hypervisaur 1.1.0")
    }

    @Test func updatesForNewerSystemsAreRejected() async throws {
        let packageURL = try await makePackage(version: "1.1.0", minimumSystem: "99.0")
        await expectRejection(of: packageURL, because: "needs macOS 99")
    }

    @Test func stagedUpdateIsRestoredAfterAnUnexpectedExit() async throws {
        let update = try await installer.stage(packageURL: makePackage(version: "1.1.0"), version: "1.1.0")
        try Data().write(to: installer.stagingURL.appending(path: "Hypervisaur-1.1.0.pkg"))

        let restored = try #require(installer.restoreStagedUpdate(newerThan: "1.0.0"))
        #expect(restored.version == update.version)
        #expect(stagedItems == ["1.1.0"])

        try installer.install(restored)
        #expect(try version(of: installedURL) == "1.1.0")
    }

    @Test func administratorsKeepTheirAccess() async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: installedURL.path)
        let group = try FileManager.default.attributesOfItem(atPath: installedURL.path)[.groupOwnerAccountID] as? NSNumber

        let update = try await installer.stage(packageURL: makePackage(version: "1.1.0"), version: "1.1.0")

        for path in ["", "Contents", "Contents/Resources/resource.txt"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: update.appURL.appending(path: path).path)
            let permissions = try #require(attributes[.posixPermissions] as? Int)
            #expect(permissions & 0o020 != 0)
            #expect(attributes[.groupOwnerAccountID] as? NSNumber == group)
        }
    }

    @Test func methodDependsOnAccessAndSigning() throws {
        #expect(AppUpdateInstaller(appURL: installedURL, stagingURL: installer.stagingURL, requirement: nil).method == .manual)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: installedURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installedURL.path) }
        #expect(installer.method == .installerPackage)
    }
}
