import Foundation
import Testing
import Virtualization
@testable import VirtualCore

@Suite(.serialized)
struct ISO9660ImageTests {
    @Test func mountedDiscHasTheFiles() throws {
        let directory = try TemporaryDirectory()
        let files = [
            ISO9660Image.File(name: "install.sh", contents: Data("#!/bin/sh\n".utf8)),
            ISO9660Image.File(name: "hypervisaur-agent.service", contents: Data(repeating: 0x61, count: 2048)),
            ISO9660Image.File(name: "hypervisaur-agent", contents: Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })),
            ISO9660Image.File(name: "empty", contents: Data()),
        ]
        let discURL = directory.url.appending(path: "Disc.iso")
        try ISO9660Image(volumeName: "HYPERVISAUR", files: files).data().write(to: discURL)

        try withMountedDisc(discURL, in: directory.url) { mountPoint in
            try #expect(FileManager.default.contentsOfDirectory(atPath: mountPoint.path).sorted() == files.map(\.name).sorted())
            for file in files {
                try #expect(Data(contentsOf: mountPoint.appending(path: file.name)) == file.contents, "\(file.name) differs")
            }
        }
    }

    @Test func directoryCanTakeMoreThanOneSector() throws {
        let directory = try TemporaryDirectory()
        let files = (0..<100).map { ISO9660Image.File(name: "file-with-a-long-name-\($0).txt", contents: Data("\($0)".utf8)) }
        let discURL = directory.url.appending(path: "Disc.iso")
        try ISO9660Image(volumeName: "FILES", files: files).data().write(to: discURL)

        try withMountedDisc(discURL, in: directory.url) { mountPoint in
            try #expect(FileManager.default.contentsOfDirectory(atPath: mountPoint.path).count == files.count)
            for file in files {
                try #expect(Data(contentsOf: mountPoint.appending(path: file.name)) == file.contents, "\(file.name) differs")
            }
        }
    }

    @Test func volumeDescriptorsHaveTheNameAndSize() throws {
        let image = try ISO9660Image(volumeName: "SIZE", files: [.init(name: "a.bin", contents: Data(count: 5000))]).data()

        #expect(image.count.isMultiple(of: 2048))
        for (sector, type) in [(16, UInt8(1)), (17, 2)] {
            let descriptor = Data(image[(sector * 2048)..<((sector + 1) * 2048)])
            #expect(descriptor[0] == type)
            #expect(Data(descriptor[1..<6]) == Data("CD001".utf8))
            let volumeName = String(data: descriptor[40..<72], encoding: type == 1 ? .ascii : .utf16BigEndian)
            #expect(volumeName?.trimmingCharacters(in: .whitespaces) == "SIZE")
            let littleEndian = descriptor[80..<84].reversed().reduce(0) { $0 << 8 | Int($1) }
            let bigEndian = descriptor[84..<88].reduce(0) { $0 << 8 | Int($1) }
            #expect(littleEndian * 2048 == image.count)
            #expect(bigEndian == littleEndian)
        }
        #expect(image[18 * 2048] == 255)
    }

    @Test(arguments: ["", ".hidden", "trailing.", "folder/file", "semi;colon", "café", "a-name-that-is-far-too-long-for-a-disc.txt"])
    func invalidFileNamesAreRejected(name: String) {
        #expect(throws: (any Error).self) {
            try ISO9660Image(volumeName: "NAMES", files: [.init(name: name, contents: Data())])
        }
    }

    @Test(arguments: ["", "lowercase", "WITH SPACE", "LONGER_THAN_16_CHARS"])
    func invalidVolumeNamesAreRejected(name: String) {
        #expect(throws: (any Error).self) {
            try ISO9660Image(volumeName: name, files: [])
        }
    }

    @Test func namesThatWouldCollideAreRejected() {
        #expect(throws: (any Error).self) {
            try ISO9660Image(volumeName: "NAMES", files: [.init(name: "a-b", contents: Data()), .init(name: "A_b", contents: Data())])
        }
    }

    @Test func linuxGuestToolsDiscHasTheBundledAgent() throws {
        let directory = try TemporaryDirectory()
        let cacheURL = directory.url.appending(path: "Cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cacheURL, withIntermediateDirectories: true)
        let earlierDiscURL = cacheURL.appending(path: "Hypervisaur-earlier.iso")
        try Data().write(to: earlierDiscURL)

        let discURL = try LinuxGuestTools.discImageURL(in: cacheURL)
        #expect(!FileManager.default.fileExists(atPath: earlierDiscURL.path))

        let sourceURL = try #require(Bundle.virtualCore.url(forResource: LinuxGuestTools.resourceFolderName, withExtension: nil))
        try withMountedDisc(discURL, in: directory.url) { mountPoint in
            for name in LinuxGuestTools.fileNames {
                try #expect(Data(contentsOf: mountPoint.appending(path: name)) == Data(contentsOf: sourceURL.appending(path: name)), "\(name) differs")
            }
        }

        /// The disc is only made again when the files change.
        let modificationDate = try FileManager.default.attributesOfItem(atPath: discURL.path)[.modificationDate] as? Date
        try #expect(LinuxGuestTools.discImageURL(in: cacheURL) == discURL)
        try #expect(FileManager.default.attributesOfItem(atPath: discURL.path)[.modificationDate] as? Date == modificationDate)
    }

    @Test func discIsAttachedUntilTheAgentHasConnected() throws {
        let directory = try TemporaryDirectory()
        let vm = try VBVirtualMachine(creatingLinuxMachineAt: directory.url.appending(path: "Linux.\(VBVirtualMachine.bundleExtension)"))
        let discImageURL = { try LinuxGuestTools.discImageURL(in: directory.url.appending(path: "Cache", directoryHint: .isDirectory)) }

        let devices = LinuxGuestTools.storageDevices(for: vm, discImageURL: discImageURL)
        #expect(devices.count == 1)
        let attachment = try #require(devices.first?.attachment as? VZDiskImageStorageDeviceAttachment)
        #expect(attachment.isReadOnly)

        LinuxGuestTools.recordAgentConnected(in: vm)
        #expect(LinuxGuestTools.storageDevices(for: vm, discImageURL: discImageURL).isEmpty)
    }

    @Test func virtualMachineStartsWithoutADiscThatCannotBeMade() throws {
        let directory = try TemporaryDirectory()
        let vm = try VBVirtualMachine(creatingLinuxMachineAt: directory.url.appending(path: "Linux.\(VBVirtualMachine.bundleExtension)"))

        #expect(LinuxGuestTools.storageDevices(for: vm) { throw Failure("Operation not permitted") }.isEmpty)
        #expect(LinuxGuestTools.storageDevices(for: vm) { directory.url.appending(path: "Missing.iso") }.isEmpty)
    }

    // MARK: - Helpers

    private final class TemporaryDirectory {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory.appending(path: "ISO9660ImageTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        deinit {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func withMountedDisc(_ discURL: URL, in directory: URL, _ body: (URL) throws -> Void) throws {
        let mountPoint = directory.appending(path: "Mount", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try runTool("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, discURL.path])
        defer { try? runTool("/usr/bin/hdiutil", ["detach", "-force", mountPoint.path]) }
        try body(mountPoint)
    }

    private func runTool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure("\(path) failed with exit code \(process.terminationStatus).")
        }
    }
}
