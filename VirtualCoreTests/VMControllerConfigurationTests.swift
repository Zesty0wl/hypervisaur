import Foundation
import Testing
@testable import VirtualCore

/// Another process, such as `vbmcp`'s `configure_vm`, can change a virtual machine's settings while its window is open.
@MainActor
struct VMControllerConfigurationTests {
    private static let changedMemory: UInt64 = 6 * .storageGigabyte
    private static let changedCPUCount = 3

    @Test func metadataChangesDontOverwriteSettingsChangedElsewhere() async throws {
        try await withVirtualMachine { vm in
            let controller = VMController(with: vm, library: .preview)
            try changeSettingsElsewhere(vm)

            controller.virtualMachineModel.metadata.lastKnownSystem = "Ubuntu 26.04"
            try await waitForSave()

            let saved = try VBVirtualMachine(bundleURL: vm.bundleURL, createIfNeeded: false)
            #expect(saved.configuration.hardware.memorySize == Self.changedMemory)
            #expect(saved.configuration.hardware.cpuCount == Self.changedCPUCount)
            #expect(saved.metadata.lastKnownSystem == "Ubuntu 26.04")
        }
    }

    @Test func startingPicksUpSettingsChangedElsewhere() async throws {
        try await withVirtualMachine { vm in
            let controller = VMController(with: vm, library: .preview)
            try changeSettingsElsewhere(vm)

            controller.reloadConfigurationIfUnchanged()

            #expect(controller.virtualMachineModel.configuration.hardware.memorySize == Self.changedMemory)
            #expect(controller.virtualMachineModel.configuration.hardware.cpuCount == Self.changedCPUCount)
        }
    }

    @Test func settingsChangedHereStillWin() async throws {
        try await withVirtualMachine { vm in
            let controller = VMController(with: vm, library: .preview)
            try changeSettingsElsewhere(vm)

            controller.virtualMachineModel.configuration.hardware.cpuCount = 2
            controller.reloadConfigurationIfUnchanged()
            #expect(controller.virtualMachineModel.configuration.hardware.cpuCount == 2)

            try await waitForSave()
            let saved = try VBVirtualMachine(bundleURL: vm.bundleURL, createIfNeeded: false)
            #expect(saved.configuration.hardware.cpuCount == 2)
        }
    }

    /// Changes the settings the way `vbmcp` does: by loading the virtual machine afresh and saving it.
    private func changeSettingsElsewhere(_ vm: VBVirtualMachine) throws {
        var other = try VBVirtualMachine(bundleURL: vm.bundleURL, createIfNeeded: false)
        other.configuration.hardware.memorySize = Self.changedMemory
        other.configuration.hardware.cpuCount = Self.changedCPUCount
        try other.saveMetadata()
    }

    /// The controller saves its model shortly after it changes.
    private func waitForSave() async throws {
        try await Task.sleep(for: .milliseconds(300))
    }

    private func withVirtualMachine(_ body: (VBVirtualMachine) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VMControllerConfigurationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let bundleURL = directory.appending(path: "Test.\(VBVirtualMachine.bundleExtension)")
        var vm = try VBVirtualMachine(creatingLinuxMachineAt: bundleURL)
        vm.metadata.installFinished = true
        vm.configuration.hardware.memorySize = 4 * .storageGigabyte
        vm.configuration.hardware.cpuCount = 4
        try vm.saveMetadata()

        try await body(vm)
    }
}
