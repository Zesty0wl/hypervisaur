//
//  SoftwareUpdateController.swift
//  VirtualBuddy
//
//  Created by Guilherme Rambo on 25/06/22.
//

import SwiftUI
import VirtualCore
import BuddyFoundation
import OSLog

/// Finds newer releases of Hypervisaur on GitHub and installs them.
///
/// An update is downloaded and checked while the app is in use, and takes the place of the installed app when the app quits,
/// after its virtual machines have been saved or shut down. See ``AppUpdateInstaller``.
@MainActor
final class SoftwareUpdateController: NSObject, ObservableObject {

    private let logger = Logger(subsystem: kShellAppSubsystem, category: "SoftwareUpdateController")

    static let shared = SoftwareUpdateController()

    private static let checkInterval: TimeInterval = 24 * 60 * 60

    /// How long to wait before checking again after a check failed, such as when the Mac is offline.
    private static let retryInterval: TimeInterval = 60 * 60

    /// Gives the app a moment to finish launching before the first check.
    private static let launchDelay: TimeInterval = 10

    private enum Keys {
        static let automaticallyChecks = "automaticallyChecksForUpdates"
        static let automaticallyInstalls = "automaticallyInstallsUpdates"
        static let lastCheckDate = "lastUpdateCheckDate"
        static let skippedVersion = "skippedUpdateVersion"
        /// A version that couldn't replace the installed one, which is offered as an installer package instead.
        static let failedVersion = "failedUpdateVersion"
    }

    private let defaults = UserDefaults.standard
    private let installer = AppUpdateInstaller()
    private let currentVersion = Bundle.main.softwareVersion

    @Published var automaticUpdatesEnabled: Bool {
        didSet {
            guard automaticUpdatesEnabled != oldValue else { return }
            defaults.set(automaticUpdatesEnabled, forKey: Keys.automaticallyChecks)
            scheduleAutomaticChecks()
        }
    }

    @Published var automaticInstallationEnabled: Bool {
        didSet {
            guard automaticInstallationEnabled != oldValue else { return }
            defaults.set(automaticInstallationEnabled, forKey: Keys.automaticallyInstalls)

            if automaticInstallationEnabled {
                /// A release that people have been told about already is installed without waiting for the next day's check.
                defaults.removeObject(forKey: Keys.lastCheckDate)
                scheduleAutomaticChecks()
            } else {
                quietPreparation?.cancel()
                if !isPendingUpdateRequested { discardPendingUpdate() }
            }
        }
    }

    /// The update that's installed when the app quits.
    @Published private(set) var pendingUpdate: StagedAppUpdate?
    /// Whether the pending update was chosen by the user, rather than downloaded automatically.
    private var isPendingUpdateRequested = false
    private var relaunchesAfterTermination = false

    private var restoration: Task<Void, Never>?
    private var automaticCheckTask: Task<Void, Never>?
    @Published private var quietPreparation: Task<StagedAppUpdate, Error>?
    private var lastFailureDate: Date?
    private var isChecking = false

    override init() {
        defaults.register(defaults: [Keys.automaticallyChecks: true])
        automaticUpdatesEnabled = defaults.bool(forKey: Keys.automaticallyChecks)
        automaticInstallationEnabled = defaults.bool(forKey: Keys.automaticallyInstalls)
        super.init()
    }

    func activate() {
        restoreStagedUpdate()
        scheduleAutomaticChecks()
    }

    /// The title of the menu item for ``performMenuAction()``.
    var menuTitle: String {
        if let pendingUpdate {
            "Relaunch to Update to \(pendingUpdate.version)"
        } else if quietPreparation != nil {
            "Downloading Update…"
        } else {
            "Check for Updates…"
        }
    }

    var isMenuActionEnabled: Bool { pendingUpdate != nil || quietPreparation == nil }

    func performMenuAction() {
        if pendingUpdate != nil {
            relaunchToInstall()
        } else {
            Task { await check(userInitiated: true) }
        }
    }

    // MARK: Checking

    private func scheduleAutomaticChecks() {
        automaticCheckTask?.cancel()
        automaticCheckTask = nil

        guard automaticUpdatesEnabled else { return }

        automaticCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.delayUntilNextCheck else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.check(userInitiated: false)
            }
        }
    }

    /// Checks are a day apart, including across launches.
    private var delayUntilNextCheck: TimeInterval {
        let nextCheck = (defaults.object(forKey: Keys.lastCheckDate) as? Date)?.addingTimeInterval(Self.checkInterval)
        let nextRetry = lastFailureDate?.addingTimeInterval(Self.retryInterval)
        let next = [nextCheck, nextRetry].compactMap { $0 }.max() ?? .distantPast
        return max(next.timeIntervalSinceNow, Self.launchDelay)
    }

    private func check(userInitiated: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        await restoration?.value

        let release: AppRelease
        do {
            release = try await AppRelease.latest()
            defaults.set(Date.now, forKey: Keys.lastCheckDate)
            lastFailureDate = nil
        } catch {
            logger.error("Update check failed: \(error, privacy: .public)")
            lastFailureDate = .now

            /// Automatic checks fail quietly, such as when the Mac is offline, and try again later.
            if userInitiated {
                await presentFailure("Hypervisaur Couldn’t Check for Updates", error: error)
            }
            return
        }

        logger.info("Newest release is \(release.version, privacy: .public), this is \(self.currentVersion, privacy: .public)")

        if let pendingUpdate {
            /// Otherwise it's been overtaken by a newer release, or it was withdrawn.
            if pendingUpdate.version == release.version { return }
            discardPendingUpdate()
        }

        guard release.version > currentVersion else {
            if userInitiated { await presentUpToDate() }
            return
        }

        guard userInitiated || defaults.string(forKey: Keys.skippedVersion) != release.version.description else { return }

        if !userInitiated, automaticInstallationEnabled, method(for: release) == .inPlace, let package = release.package {
            do {
                try await prepareQuietly(package, version: release.version)
                return
            } catch is CancellationError {
                return
            } catch let error as URLError {
                logger.error("Downloading the update failed: \(error, privacy: .public)")
                defaults.removeObject(forKey: Keys.lastCheckDate)
                lastFailureDate = .now
                return
            } catch {
                logger.error("Preparing the update failed, so it's offered instead: \(error, privacy: .public)")
            }
        }

        await presentAvailable(release, canSkip: !userInitiated)
    }

    private func method(for release: AppRelease) -> AppUpdateInstaller.Method {
        guard release.package != nil else { return .manual }
        let method = installer.method
        if method == .inPlace, defaults.string(forKey: Keys.failedVersion) == release.version.description {
            return .installerPackage
        }
        return method
    }

    // MARK: Preparing

    /// Picks up an update that was ready when the app last exited without installing it, and clears out what earlier updates left.
    private func restoreStagedUpdate() {
        guard installer.method == .inPlace else { return }

        restoration = Task { [installer, currentVersion] in
            let update = await Task.detached(priority: .utility) {
                installer.restoreStagedUpdate(newerThan: currentVersion)
            }.value
            guard let update else { return }

            if automaticInstallationEnabled {
                pendingUpdate = update
            } else {
                installer.remove(update)
            }
        }
    }

    private func prepareQuietly(_ package: AppRelease.Package, version: SoftwareVersion) async throws {
        let preparation = Task { [installer] in
            let packageURL = try await installer.download(package, version: version)
            return try await installer.stage(packageURL: packageURL, version: version)
        }
        quietPreparation = preparation
        defer { quietPreparation = nil }

        let update = try await preparation.value
        guard automaticInstallationEnabled else {
            installer.remove(update)
            return
        }
        isPendingUpdateRequested = false
        pendingUpdate = update
    }

    private func discardPendingUpdate() {
        guard let pendingUpdate else { return }
        installer.remove(pendingUpdate)
        self.pendingUpdate = nil
        isPendingUpdateRequested = false
    }

    /// Downloads an update that the user asked for, with its progress in a window.
    private func prepareWithProgress(_ release: AppRelease, package: AppRelease.Package, method: AppUpdateInstaller.Method) async {
        let progress = Progress(totalUnitCount: 1)

        /// The update, or `nil` if its package has to be opened in Installer.
        let preparation = Task { [installer] () -> (packageURL: URL, update: StagedAppUpdate?) in
            let packageURL = try await installer.download(package, version: release.version, progress: progress)
            let update = method == .inPlace ? try await installer.stage(packageURL: packageURL, version: release.version) : nil
            return (packageURL, update)
        }

        let window = NSWindow(contentViewController: NSHostingController(rootView: UpdateProgressView(name: release.name, progress: progress) {
            preparation.cancel()
        }))
        window.title = "Updating Hypervisaur"
        window.styleMask = [.titled]
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        do {
            let (packageURL, update) = try await preparation.value

            if let update {
                isPendingUpdateRequested = true
                pendingUpdate = update
                relaunchToInstall()
            } else {
                try installer.prepareForInstaller(packageURL)
                NSWorkspace.shared.open(packageURL)
            }
        } catch {
            guard !preparation.isCancelled else { return }
            logger.error("Updating to \(release.version, privacy: .public) failed: \(error, privacy: .public)")
            window.close()
            await presentFailure("Hypervisaur Couldn’t Be Updated", error: error)
        }
    }

    // MARK: Installing

    private func relaunchToInstall() {
        relaunchesAfterTermination = true
        /// Quitting waits for tasks to finish on the main actor, which can't happen while it's called from one of them.
        RunLoop.main.perform(inModes: [.common]) {
            NSApp.terminate(nil)
        }
    }

    /// The update stays pending, and is installed the next time that the app quits.
    func terminationWasCancelled() {
        relaunchesAfterTermination = false
    }

    /// Installs the pending update. This is the last thing that the app does before it exits.
    func applicationWillTerminate() {
        if let pendingUpdate {
            do {
                try installer.install(pendingUpdate)
                defaults.removeObject(forKey: Keys.failedVersion)
            } catch {
                logger.error("Installing the update failed: \(error, privacy: .public)")
                defaults.set(pendingUpdate.version.description, forKey: Keys.failedVersion)
                /// Offers the installer package soon after the next launch.
                defaults.removeObject(forKey: Keys.lastCheckDate)
                installer.remove(pendingUpdate)
            }
        }

        if relaunchesAfterTermination {
            relaunchAfterExit()
        }
    }

    /// Waits for this process to exit and opens the app. It's opened as a new instance because macOS can take a moment longer to
    /// notice that the old one is gone, and would otherwise try to bring that one to the front instead.
    private func relaunchAfterExit() {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            "-c",
            #"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n "$2""#,
            "relaunch",
            String(ProcessInfo.processInfo.processIdentifier),
            installer.appURL.path
        ]

        do {
            try process.run()
        } catch {
            logger.error("Couldn't arrange for the app to open again: \(error, privacy: .public)")
        }
    }

    // MARK: Alerts

    private func presentAvailable(_ release: AppRelease, canSkip: Bool) async {
        let method = method(for: release)

        let alert = NSAlert()
        alert.messageText = "\(release.name) Is Available"

        let notesLink = NSHostingView(rootView: Link("See What’s New", destination: release.pageURL))
        notesLink.setFrameSize(notesLink.fittingSize)

        switch method {
        case .inPlace:
            alert.informativeText = "You have Hypervisaur \(currentVersion). To finish updating, Hypervisaur quits and opens again. Your virtual machines stay as they are."
            alert.addButton(withTitle: "Install and Relaunch")
            alert.accessoryView = notesLink
            if !automaticInstallationEnabled {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Install updates automatically from now on"
            }
        case .installerPackage:
            alert.informativeText = "You have Hypervisaur \(currentVersion). An administrator’s password is needed to update it on this Mac. Your virtual machines stay as they are."
            alert.addButton(withTitle: "Download and Open Installer")
            alert.accessoryView = notesLink
        case .manual:
            alert.informativeText = "You have Hypervisaur \(currentVersion). To update, download the installer from GitHub and open it. Your virtual machines stay as they are."
            alert.addButton(withTitle: "View on GitHub")
        }

        alert.addButton(withTitle: "Not Now")
        if canSkip {
            alert.addButton(withTitle: "Skip This Version")
        }

        let response = await present(alert)

        switch response {
        case .alertFirstButtonReturn:
            if let package = release.package, method != .manual {
                await prepareWithProgress(release, package: package, method: method)
            } else {
                NSWorkspace.shared.open(release.pageURL)
            }
        case .alertThirdButtonReturn:
            defaults.set(release.version.description, forKey: Keys.skippedVersion)
        default:
            break
        }

        if alert.suppressionButton?.state == .on {
            automaticInstallationEnabled = true
        }
    }

    private func presentUpToDate() async {
        let alert = NSAlert()
        alert.messageText = "Hypervisaur Is Up to Date"
        alert.informativeText = "Hypervisaur \(currentVersion) is the newest version."
        _ = await present(alert)
    }

    private func presentFailure(_ message: String, error: Error) async {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "\(error.localizedDescription) You can see the newest release on GitHub."
        alert.addButton(withTitle: "View Releases")
        alert.addButton(withTitle: "OK")

        if await present(alert) == .alertFirstButtonReturn {
            NSWorkspace.shared.open(AppRelease.releasesPageURL)
        }
    }

    /// Runs the alert from the run loop rather than from a task, which would keep every other task on the main actor waiting
    /// until the alert is closed, including those of running virtual machines.
    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    continuation.resume(returning: alert.runModal())
                }
            }
        }
    }

}

private struct UpdateProgressView: View {
    var name: String
    var progress: Progress
    var cancel: () -> Void

    @State private var fractionCompleted = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(fractionCompleted < 1 ? "Downloading \(name)…" : "Checking \(name)…")

            /// Checking takes a moment after the download, and isn't measured.
            ProgressView(value: fractionCompleted < 1 ? fractionCompleted : nil)
                .progressViewStyle(.linear)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onReceive(progress.publisher(for: \.fractionCompleted).receive(on: DispatchQueue.main)) { fractionCompleted = $0 }
    }
}
