import Foundation
import BuddyFoundation
import CryptoKit
import OSLog
import Security

/// A newer version of the app that's been downloaded and checked, ready to take the place of the installed one.
public struct StagedAppUpdate: Hashable, Sendable {
    public var appURL: URL
    public var version: SoftwareVersion
}

/// Updates the app from the installer package that its releases are published with, without running the installer.
///
/// The app is taken out of the package, checked, and kept in a staging folder until it's swapped with the installed app, which
/// is a single step that either happens or doesn't. The version that was replaced ends up in the staging folder, and is
/// removed the next time that the app starts.
///
/// Nothing here asks for an administrator's password: the installer package lets administrators change the installed app, as
/// they can change the Applications folder. Where that isn't so, ``method`` says that the package has to be opened instead.
public struct AppUpdateInstaller: Sendable {
    public enum Method: Sendable {
        /// The app can replace itself.
        case inPlace
        /// The person using the Mac can't change the app, so the package has to be opened in Installer, which asks for a password.
        case installerPackage
        /// This isn't a released version of the app, such as a development build, and isn't replaced with one.
        case manual
    }

    private static let logger = Logger(subsystem: VirtualCoreConstants.subsystemName, category: "AppUpdateInstaller")
    private var logger: Logger { Self.logger }

    /// The installed app.
    public let appURL: URL
    let stagingURL: URL
    /// The code signing requirement that the installed app and its updates have to meet, or `nil` if the installed app isn't
    /// signed for distribution.
    let requirement: String?

    /// An installer that updates the running app.
    public init() {
        let appURL = Bundle.main.bundleURL
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.init(
            appURL: appURL,
            stagingURL: cachesURL
                .appending(path: Bundle.main.bundleIdentifier ?? "Hypervisaur", directoryHint: .isDirectory)
                .appending(path: "Updates", directoryHint: .isDirectory),
            requirement: Self.releaseRequirement(forAppAt: appURL)
        )
    }

    init(appURL: URL, stagingURL: URL, requirement: String?) {
        self.appURL = appURL
        self.stagingURL = stagingURL
        self.requirement = requirement
    }

    public var method: Method {
        guard requirement != nil else { return .manual }
        return canReplaceApp ? .inPlace : .installerPackage
    }

    /// Swapping needs both folders that the app moves between, and the app itself, to be writable and on the same volume.
    private var canReplaceApp: Bool {
        let fileManager = FileManager.default
        let contentsURL = appURL.appending(path: "Contents", directoryHint: .isDirectory)
        guard [appURL.deletingLastPathComponent(), appURL, contentsURL].allSatisfy({ fileManager.isWritableFile(atPath: $0.path) }) else { return false }

        do {
            try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            let appAttributes = try fileManager.attributesOfItem(atPath: appURL.path)
            let stagingAttributes = try fileManager.attributesOfItem(atPath: stagingURL.path)
            guard let appVolume = appAttributes[.systemNumber] as? Int else { return false }
            return appVolume == stagingAttributes[.systemNumber] as? Int
        } catch {
            logger.error("Couldn't prepare the folder for updates: \(error, privacy: .public)")
            return false
        }
    }

    // MARK: Downloading

    /// Downloads a release's installer package into the staging folder and checks that it arrived as it was published.
    ///
    /// - Parameter progress: Reports how much has been downloaded through a child of this progress, which has to have a unit to spare.
    public func download(_ package: AppRelease.Package, version: SoftwareVersion, progress: Progress? = nil, session: URLSession = .shared) async throws -> URL {
        try FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)

        let (temporaryURL, response) = try await session.download(from: package.url, delegate: DownloadObserver(progress: progress))
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw Failure("Downloading Hypervisaur \(version) failed with HTTP \(status).")
        }
        guard try Self.sha256(of: temporaryURL) == package.sha256 else {
            throw Failure("The download of Hypervisaur \(version) is damaged.")
        }

        let packageURL = stagingURL.appending(path: "Hypervisaur-\(version).pkg")
        try? FileManager.default.removeItem(at: packageURL)
        try FileManager.default.moveItem(at: temporaryURL, to: packageURL)
        return packageURL
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Marks the package as downloaded, so that macOS checks who it's from when it's opened in Installer.
    public func prepareForInstaller(_ packageURL: URL) throws {
        var packageURL = packageURL
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try packageURL.setResourceValues(values)
    }

    // MARK: Staging

    /// Takes the app out of the package, checks it, and keeps it until it's installed. The package is removed.
    public func stage(packageURL: URL, version: SoftwareVersion) async throws -> StagedAppUpdate {
        defer { try? FileManager.default.removeItem(at: packageURL) }

        try FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)
        let expandedURL = stagingURL.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: expandedURL) }
        try await HostCommand.run("/usr/sbin/pkgutil", ["--expand-full", packageURL.path, expandedURL.path])
        try Task.checkCancellation()

        let packagedAppURL = try Self.app(inExpandedPackageAt: expandedURL)
        try verify(packagedAppURL, version: version)
        try copyAccess(to: packagedAppURL)

        let versionURL = stagingURL.appending(path: version.description, directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: versionURL)
        try FileManager.default.createDirectory(at: versionURL, withIntermediateDirectories: true)

        let stagedURL = versionURL.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: packagedAppURL, to: stagedURL)

        logger.notice("Hypervisaur \(version, privacy: .public) is ready to install")
        return StagedAppUpdate(appURL: stagedURL, version: version)
    }

    /// Finds the app in a product archive, which has a folder for each package in it, and each of those has its files in `Payload`.
    static func app(inExpandedPackageAt url: URL) throws -> URL {
        func contents(of url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        }
        let apps = contents(of: url)
            .filter { $0.pathExtension == "pkg" }
            .flatMap { contents(of: $0.appending(path: "Payload", directoryHint: .isDirectory)) }
            .filter { $0.pathExtension == "app" }

        guard let app = apps.first, apps.count == 1 else {
            throw Failure("The installer package doesn’t have the app where it’s expected.")
        }
        return app
    }

    /// An update that was staged earlier and is still good to install, such as when the Mac lost power before the app was quit.
    /// Anything else in the staging folder is removed, which includes the version that the last update replaced.
    public func restoreStagedUpdate(newerThan currentVersion: SoftwareVersion) -> StagedAppUpdate? {
        let contents = (try? FileManager.default.contentsOfDirectory(at: stagingURL, includingPropertiesForKeys: nil)) ?? []
        var restored: StagedAppUpdate?

        for url in contents {
            if let version = SoftwareVersion(string: url.lastPathComponent), version.description == url.lastPathComponent, version > currentVersion, version > restored?.version ?? .empty {
                let stagedURL = url.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)
                if (try? verify(stagedURL, version: version)) != nil {
                    if let restored { remove(restored) }
                    restored = StagedAppUpdate(appURL: stagedURL, version: version)
                    continue
                }
            }

            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                logger.error("Couldn't remove \(url.lastPathComponent, privacy: .public) from the updates folder: \(error, privacy: .public)")
            }
        }

        return restored
    }

    public func remove(_ update: StagedAppUpdate) {
        try? FileManager.default.removeItem(at: update.appURL.deletingLastPathComponent())
    }

    // MARK: Installing

    /// Swaps the installed app with the staged one. Only call this when the app is about to exit, since what it loads from its
    /// bundle afterwards comes from the new version.
    public func install(_ update: StagedAppUpdate) throws {
        try verify(update.appURL, version: update.version)

        guard renamex_np(update.appURL.path, appURL.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            throw Failure("Hypervisaur \(update.version) couldn’t replace the installed version. \(String(cString: strerror(code))).")
        }

        logger.notice("Installed Hypervisaur \(update.version, privacy: .public)")
    }

    /// Gives the new app the group and the group's write access that the installed one has, so that whoever could update the
    /// installed app can also update the new one.
    private func copyAccess(to newAppURL: URL) throws {
        let groupWrite = 0o020
        let attributes = try FileManager.default.attributesOfItem(atPath: appURL.path)
        guard let permissions = attributes[.posixPermissions] as? Int, permissions & groupWrite != 0,
              let group = attributes[.groupOwnerAccountID] as? NSNumber
        else { return }

        let enumerator = FileManager.default.enumerator(at: newAppURL, includingPropertiesForKeys: nil)
        let descendants = enumerator?.compactMap { $0 as? URL } ?? []
        for url in [newAppURL] + descendants {
            let current = try FileManager.default.attributesOfItem(atPath: url.path)
            guard current[.type] as? FileAttributeType != .typeSymbolicLink else { continue }

            var changes: [FileAttributeKey: Any] = [.groupOwnerAccountID: group]
            if let permissions = current[.posixPermissions] as? Int {
                changes[.posixPermissions] = permissions | groupWrite
            }
            try FileManager.default.setAttributes(changes, ofItemAtPath: url.path)
        }
    }

    // MARK: Checking

    /// Checks that the app is the release that it's meant to be, that it's from the same developer as the installed app and is
    /// notarized by Apple, that nothing in it has been changed, and that it works with this version of macOS.
    func verify(_ candidateURL: URL, version: SoftwareVersion) throws {
        guard let requirement else {
            throw Failure("This version of Hypervisaur can’t be updated.")
        }

        try Self.checkSignature(of: candidateURL, requirement: requirement, flags: SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))

        /// The information is read from the file because `Bundle` remembers what it has seen at a location before.
        let data = try Data(contentsOf: candidateURL.appending(path: "Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]

        guard let versionString = info?["CFBundleShortVersionString"] as? String, SoftwareVersion(string: versionString) == version else {
            throw Failure("The installer package doesn’t have Hypervisaur \(version) in it.")
        }

        if let minimumString = info?["LSMinimumSystemVersion"] as? String, let minimum = SoftwareVersion(string: minimumString) {
            let required = OperatingSystemVersion(majorVersion: minimum.major, minorVersion: minimum.minor, patchVersion: minimum.patch)
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(required) else {
                throw Failure("Hypervisaur \(version) needs macOS \(minimum.shortDescription) or later.")
            }
        }
    }

    /// What a release of the app has to be signed with, or `nil` if the app isn't signed with a Developer ID certificate itself.
    private static func releaseRequirement(forAppAt url: URL) -> String? {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [CFString: Any],
              let team = information[kSecCodeInfoTeamIdentifier] as? String,
              let identifier = information[kSecCodeInfoIdentifier] as? String
        else { return nil }

        /// The certificates are Developer ID's intermediate certificate and Developer ID Application certificates.
        let developerID = """
        anchor apple generic and identifier "\(identifier)" \
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "\(team)"
        """

        do {
            try checkSignature(of: url, requirement: developerID, flags: SecCSFlags(rawValue: kSecCSBasicValidateOnly))
        } catch {
            logger.info("This isn't a released version of the app, so it doesn't update itself: \(error, privacy: .public)")
            return nil
        }

        return developerID + " and notarized"
    }

    private static func checkSignature(of url: URL, requirement string: String, flags: SecCSFlags) throws {
        func check(_ status: OSStatus) throws {
            guard status == errSecSuccess else {
                let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)."
                throw Failure("\(url.lastPathComponent) isn’t signed as expected. \(reason)")
            }
        }

        var requirement: SecRequirement?
        try check(SecRequirementCreateWithString(string as CFString, [], &requirement))
        var code: SecStaticCode?
        try check(SecStaticCodeCreateWithPath(url as CFURL, [], &code))
        guard let code else { return try check(errSecInternalComponent) }
        try check(SecStaticCodeCheckValidity(code, flags, requirement))
    }
}

/// Connects a download's progress to a progress that's shown to the user.
private final class DownloadObserver: NSObject, URLSessionTaskDelegate {
    private let progress: Progress?

    init(progress: Progress?) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        progress?.addChild(task.progress, withPendingUnitCount: 1)
    }
}
