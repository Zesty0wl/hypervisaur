import Foundation
import Testing
@testable import VirtualCore

@MainActor
struct VMControllerInstallOptionsTests {
    @Test(arguments: [nil, VMSessionOptions.default, VMSessionOptions(autoBoot: true)])
    func newVirtualMachineStartsFromItsInstallDisc(options: VMSessionOptions?) throws {
        try withVirtualMachine(installFinished: false) { vm in
            let controller = VMController(with: vm, library: .preview, options: options)

            #expect(controller.options.bootOnInstallDevice)
            #expect(controller.options.autoBoot == (options?.autoBoot ?? false))
        }
    }

    @Test func newVirtualMachineKeepsItsInstallDiscWhenTheOptionsChange() throws {
        try withVirtualMachine(installFinished: false) { vm in
            let controller = VMController(with: vm, library: .preview)
            controller.updateOptions(VMSessionOptions(autoBoot: true))

            #expect(controller.options == VMSessionOptions(bootOnInstallDevice: true, autoBoot: true))
        }
    }

    /// Linux virtual machines are marked as installed when they first start, even if the installer was closed without installing.
    @Test(arguments: [nil, 0, 15_000_000])
    func linuxStartsFromItsInstallDiscUntilItsInstalled(diskSize: Int?) throws {
        try withVirtualMachine(installFinished: true, diskSize: diskSize) { vm in
            #expect(VMController(with: vm, library: .preview, options: VMSessionOptions(autoBoot: true)).options.bootOnInstallDevice)
        }
    }

    @Test func installedLinuxOnlyStartsFromItsInstallDiscWhenAsked() throws {
        try withVirtualMachine(installFinished: true, diskSize: 80_000_000) { vm in
            let controller = VMController(with: vm, library: .preview, options: VMSessionOptions(autoBoot: true))
            #expect(!controller.options.bootOnInstallDevice)

            controller.updateOptions(VMSessionOptions(bootOnInstallDevice: true))
            #expect(controller.options.bootOnInstallDevice)
        }
    }

    @Test func installDiscThatWasDeletedIsntNeededOnceLinuxHasStarted() throws {
        try withVirtualMachine(installFinished: true, hasInstallDisc: false) { vm in
            #expect(!vm.needsInstallDisc)
        }
    }

    @Test func otherSystemsOnlyGoByWhetherInstallingFinished() throws {
        try withVirtualMachine(systemType: .windows, installFinished: true) { vm in
            #expect(!vm.needsInstallDisc)
        }
        try withVirtualMachine(systemType: .windows, installFinished: false) { vm in
            #expect(vm.needsInstallDisc)
        }
    }

    /// - Parameter diskSize: How much has been written to the boot disk, or `nil` for no disk image at all.
    private func withVirtualMachine(
        systemType: VBGuestType = .linux,
        installFinished: Bool,
        hasInstallDisc: Bool = true,
        diskSize: Int? = nil,
        _ body: (VBVirtualMachine) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VMControllerInstallOptionsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let installDiscURL = directory.appending(path: "Installer.iso")
        if hasInstallDisc {
            try Data("installer".utf8).write(to: installDiscURL)
        }

        let bundleURL = directory.appending(path: "Test.\(VBVirtualMachine.bundleExtension)")
        var vm = systemType == .windows ? try VBVirtualMachine(creatingWindowsMachineAt: bundleURL) : try VBVirtualMachine(creatingLinuxMachineAt: bundleURL)
        vm.metadata.updateInstallImageURL(installDiscURL)
        vm.metadata.installFinished = installFinished
        try vm.saveMetadata()

        if let diskSize {
            let diskURL = vm.diskImageURL(for: try vm.bootDevice)
            try Data(repeating: 0xA5, count: diskSize).write(to: diskURL)
            /// The rest of the disk doesn't take up any space until it's written to.
            let handle = try FileHandle(forWritingTo: diskURL)
            try handle.truncate(atOffset: 8 * 1_000_000_000)
            try handle.close()
        }

        try body(vm)
    }
}
