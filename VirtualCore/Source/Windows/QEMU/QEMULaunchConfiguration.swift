import Foundation

/// Describes how QEMU is launched for a Windows virtual machine.
struct QEMULaunchConfiguration {
    struct RuntimePaths {
        var monitorSocket: URL
        /// Where QEMU's VNC server listens, which keyboard and mouse input and the clipboard go through. See ``VNCClient``.
        var vncSocket: URL
        var tpmSocket: URL
        var agentSocket: URL
        /// Where the networks of the virtual machine's network devices listen for QEMU. See ``networkSocket(forDeviceAt:)``.
        var networkSocketsDirectory: URL

        /// Stands in for the sockets' locations, which are different each time QEMU starts.
        static let placeholder = RuntimePaths(
            monitorSocket: URL(fileURLWithPath: "/$RUNTIME/qmp.sock"),
            vncSocket: URL(fileURLWithPath: "/$RUNTIME/vnc.sock"),
            tpmSocket: URL(fileURLWithPath: "/$RUNTIME/tpm.sock"),
            agentSocket: URL(fileURLWithPath: "/$RUNTIME/agent.sock"),
            networkSocketsDirectory: URL(fileURLWithPath: "/$RUNTIME", isDirectory: true)
        )

        func networkSocket(forDeviceAt index: Int) -> URL {
            networkSocketsDirectory.appending(path: "net\(index).sock")
        }

        /// Where the network that only serves the shared folders listens. See ``QEMULaunchConfiguration/hasFolderSharingNetwork(_:)``.
        var folderSharingNetworkSocket: URL {
            networkSocketsDirectory.appending(path: "sharing.sock")
        }
    }

    /// What runs the network that each network device is connected to.
    enum Network: String, Codable, Equatable, Sendable {
        /// QEMU's own user networking, which gives the guest the Mac's loopback interface at the host's address.
        /// Only sessions that were saved with it are restored with it, since the network is part of their state.
        case qemu
        /// ``QEMUNetwork``, which runs the same user networking without the Mac's loopback interface for NAT devices,
        /// and bridges the others to the Mac's network interfaces.
        case hypervisaur
    }

    enum DisplayAdapter: String, Codable, Equatable, Sendable {
        /// A framebuffer that the firmware and Windows can use without drivers, at a fixed size.
        case framebuffer
        /// A virtio GPU, which Windows can only use with its driver. Windows uses the size it has when Windows starts.
        case virtioGPU
    }

    var model: VBVirtualMachine
    var toolchain: QEMUToolchain
    var runtimePaths: RuntimePaths
    var installDiskURL: URL?
    var driversDiskURL: URL?
    var displayAdapter = DisplayAdapter.framebuffer
    var network = Network.hypervisaur
    /// The machine type, which is pinned to the version a saved session was saved with when restoring it.
    var machineType = Self.defaultMachineType
    /// Whether QEMU waits for a saved session's state to be loaded through its monitor instead of booting.
    ///
    /// QEMU starts with the same devices as when it boots, even though the sound device was unplugged before the state was
    /// saved. QEMU adds a USB hub when a device takes the last free port, so the devices only end up on the same ports as
    /// when the state was saved if the sound device is plugged in at first, and unplugged before the state is loaded.
    var restoresSavedState = false
    /// Serves the folders that are shared with Windows through the first NAT network device, or the folder sharing network
    /// if there's none. See ``WindowsFolderSharing`` and ``hasFolderSharingNetwork(_:)``.
    ///
    /// It isn't part of the virtual machine's state, so it's left out of the arguments that a saved session is compared with,
    /// and it's set up from the folders that are shared when the virtual machine starts.
    var folderSharing: WindowsFolderSharing?

    /// The identifier of the QEMU network backend that the network device at the index is connected to, which its link
    /// state is changed with.
    static func netdevID(forDeviceAt index: Int) -> String {
        "net\(index)"
    }

    /// Windows reaches the shared folders through a NAT device's network. A virtual machine whose network devices are all
    /// bridged has a network device of its own for them, which only reaches the shared folders, so that it can still use them.
    /// It doesn't depend on which folders are shared, which can change between runs without changing the virtual machine's
    /// devices, so that saved sessions can still be restored.
    static func hasFolderSharingNetwork(_ hardware: VBMacDevice) -> Bool {
        hardware.networkDevices.contains { $0.kind == .bridge } && !hardware.networkDevices.contains { $0.kind == .NAT }
    }

    static let folderSharingNetdevID = "vbsharing"

    /// The MAC address of the folder sharing network's device, which comes from the virtual machine's identifier so that it's
    /// the same each time, and Windows recognizes the device as the same one. It's locally administered, and only ever on
    /// that network.
    static func folderSharingNetworkMACAddress(for model: VBVirtualMachine) -> String {
        let identifier = model.uuid.uuid
        let bytes = [(identifier.0 & 0xFC) | 0x02, identifier.1, identifier.2, identifier.3, identifier.4, identifier.5]
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// QEMU's current version of the machine type.
    static let defaultMachineType = "virt"

    /// The size of the virtio GPU's display when Windows starts.
    static let virtioGPUDisplaySizeRange = (width: 640...7680, height: 480...4320)

    /// The size the virtio GPU offers Windows for a display, as far as it supports it.
    static func virtioGPUDisplaySize(for display: VBDisplayDevice) -> (width: Int, height: Int) {
        let widthRange = virtioGPUDisplaySizeRange.width
        let heightRange = virtioGPUDisplaySizeRange.height
        return (min(max(display.width, widthRange.lowerBound), widthRange.upperBound),
                min(max(display.height, heightRange.lowerBound), heightRange.upperBound))
    }

    /// The port that the SPICE agent in the guest looks for.
    static let spiceAgentPortName = "com.redhat.spice.0"

    /// The port that the Hypervisaur agent in the guest looks for, which runs programs there for the Mac.
    static let guestAgentPortName = "hypervisaur.agent"

    /// The USB controller that USB devices from the Mac are plugged into.
    static let usbPassthroughControllerID = "usbpassthrough"
    /// How many USB 2 ports, and as many USB 3 ports, it has, which is how many devices from the Mac can be attached at once.
    static let usbPassthroughPortCount = 8
    static var usbPassthroughBus: String { "\(usbPassthroughControllerID).0" }

    func arguments() throws -> [String] {
        let configuration = model.configuration
        let hardware = configuration.hardware

        var arguments = [
            "-name", "\(model.name.qemuOptionEscaped),debug-threads=on",
            /// A virtual machine must not outlive the app, for example if it crashes. swtpm exits by itself when QEMU does.
            "-run-with", "exit-with-parent=on",
            "-nodefaults",
            "-machine", machineType,
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", "\(hardware.cpuCount)",
            "-m", "\(hardware.memorySize / .storageMegabyte)M",
            "-rtc", "base=localtime",
            /// Skips the firmware's countdown before it boots.
            "-boot", "menu=on,splash-time=0",
            "-drive", Self.firmwareCodeDriveOptions + toolchain.firmwareCodeURL.path.qemuOptionEscaped,
            "-drive", "if=pflash,format=raw,file=\(model.windowsEFIVariablesURL.path.qemuOptionEscaped)",
            "-device", displayDeviceArgument,
            "-device", "qemu-xhci,id=xhci",
            "-device", "usb-kbd,bus=xhci.0",
            "-device", "usb-tablet,bus=xhci.0",
            "-chardev", "socket,id=tpmchr,path=\(runtimePaths.tpmSocket.path.qemuOptionEscaped)",
            "-tpmdev", "emulator,id=tpm0,chardev=tpmchr",
            /// The physical presence interface is a RAM region that isn't aligned to the host page size, which the Hypervisor framework rejects.
            "-device", "tpm-tis-device,tpmdev=tpm0,ppi=off",
        ]

        arguments += try storageArguments()
        arguments += try networkArguments()
        arguments += audioArguments()

        /// The installer disk comes after the boot disk so that Windows Setup lists the boot disk first, and the firmware
        /// only boots from it while the boot disk is empty. It's writable because Windows Setup doesn't recognize
        /// the installer on a disk that rejects writes.
        if let installDiskURL {
            arguments += [
                "-drive", "if=none,id=installer,format=raw,file=\(installDiskURL.path.qemuOptionEscaped),cache=writeback",
                "-device", "nvme,drive=installer,serial=VBINSTALLER,bootindex=1",
            ]
        }

        /// Hypervisaur replaces the drivers disk while Windows is shut down. When Windows resumes with Fast Startup, it assumes
        /// that its disks haven't changed, and goes on using what it remembers of them. It checks removable disks again, so the
        /// drivers disk is a removable USB drive. It's read-only, since Windows only reads it, so that nothing can be written over it.
        if let driversDiskURL {
            arguments += [
                "-drive", "if=none,id=drivers,format=raw,file=\(driversDiskURL.path.qemuOptionEscaped),readonly=on",
                "-device", "usb-storage,bus=xhci.0,drive=drivers,removable=on",
            ]
        }

        /// QEMU empties the status file when it starts. See ``WindowsGuestStatus``.
        arguments += [
            "-device", "virtio-serial-pci,id=vbserial",
            "-chardev", "file,id=vbstatus,path=\(model.windowsGuestStatusURL.path.qemuOptionEscaped)",
            "-device", "virtserialport,bus=vbserial.0,chardev=vbstatus,name=\(WindowsGuestStatus.portName)",
            /// Hypervisaur connects to the agent's port through this socket once QEMU has started.
            "-chardev", "socket,id=vbagent,path=\(runtimePaths.agentSocket.path.qemuOptionEscaped),server=on,wait=off",
            "-device", "virtserialport,bus=vbserial.0,chardev=vbagent,name=\(Self.guestAgentPortName)",
            "-pidfile", model.qemuPIDFileURL.path,
        ]

        /// The SPICE agent in the guest shares its clipboard through this port, which QEMU relays to the display connection.
        if model.configuration.clipboardSharingEnabled {
            arguments += [
                "-chardev", "qemu-vdagent,id=vdagent,clipboard=on",
                "-device", "virtserialport,bus=vbserial.0,chardev=vdagent,name=\(Self.spiceAgentPortName)",
            ]
        }

        /// USB devices from the Mac are plugged into a controller of their own, so that the guest's own USB devices can't use
        /// up its ports. It comes after every other PCI device, so that they keep the slots they had before it was added.
        /// See ``QEMUUSBPassthrough``.
        arguments += [
            "-device", "qemu-xhci,id=\(Self.usbPassthroughControllerID),p2=\(Self.usbPassthroughPortCount),p3=\(Self.usbPassthroughPortCount)",
        ]

        /// The display is served to Hypervisaur over D-Bus once QEMU is given a socket for it. See ``QEMUDisplay``.
        arguments += [
            "-display", Self.displayBackend,
            "-vnc", "unix:\(runtimePaths.vncSocket.path.qemuOptionEscaped)",
            "-qmp", "unix:\(runtimePaths.monitorSocket.path.qemuOptionEscaped),server=on,wait=off",
            /// The guest starts once the display is connected, so that nothing that's shown during boot is missed.
            "-S",
        ]

        if restoresSavedState {
            arguments += ["-incoming", "defer"]
        }

        return arguments
    }

    /// QEMU's arguments for booting the virtual machine, without anything that's allowed to change between runs: where the
    /// virtual machine and QEMU's sockets are, its name, and how Hypervisaur connects to its display and input. A saved
    /// session can only be restored with the same arguments.
    func comparableArguments() throws -> [String] {
        var configuration = self
        configuration.runtimePaths = .placeholder
        configuration.machineType = Self.defaultMachineType
        configuration.restoresSavedState = false
        configuration.folderSharing = nil

        let bundlePath = model.bundleURL.path
        var arguments = try configuration.arguments().map { argument in
            argument
                .replacingOccurrences(of: bundlePath.qemuOptionEscaped, with: "$BUNDLE")
                .replacingOccurrences(of: bundlePath, with: "$BUNDLE")
        }

        if let index = arguments.firstIndex(of: "-name"), arguments.indices.contains(index + 1) {
            arguments[index + 1] = "$NAME"
        }

        return Self.comparable(arguments)
    }

    /// The arguments of a saved session as they're compared with those of the virtual machine as it's set up now.
    /// See ``comparableArguments()``.
    static func comparable(_ arguments: [String]) -> [String] {
        withoutFirmwareLocation(withoutConnections(arguments))
    }

    static let firmwareCodeDriveOptions = "if=pflash,format=raw,readonly=on,file="

    /// The firmware is the same wherever it is, but it moves with the app, and it came from Homebrew before QEMU came
    /// with Hypervisaur, so where it is is left out when comparing arguments.
    static func withoutFirmwareLocation(_ arguments: [String]) -> [String] {
        arguments.map { argument in
            argument.hasPrefix(firmwareCodeDriveOptions) ? firmwareCodeDriveOptions + "$FIRMWARE" : argument
        }
    }

    static let displayBackend = "dbus,p2p=yes"

    /// How Hypervisaur connects to the guest's display and input isn't part of the virtual machine's state, so it's left
    /// out when comparing arguments, including those of sessions saved before the display was served over D-Bus.
    static func withoutConnections(_ arguments: [String]) -> [String] {
        var remaining = [String]()
        var index = arguments.startIndex

        while index < arguments.endIndex {
            if ["-display", "-vnc"].contains(arguments[index]) {
                index += 2
            } else {
                remaining.append(arguments[index])
                index += 1
            }
        }

        return remaining
    }

    private var displayDeviceArgument: String {
        switch displayAdapter {
        case .framebuffer:
            return "ramfb"
        case .virtioGPU:
            let size = Self.virtioGPUDisplaySize(for: model.configuration.hardware.displayDevices.first ?? .windowsDisplay)
            return "virtio-gpu-pci,xres=\(size.width),yres=\(size.height)"
        }
    }

    /// The firmware boots from the devices with a boot index, in order, and doesn't try to boot from anything else,
    /// such as the network or the drivers disk.
    private func storageArguments() throws -> [String] {
        var arguments = [String]()

        let devices = model.configuration.hardware.storageDevices
            .filter(\.isEnabled)
            .sorted { $0.isBootVolume && !$1.isBootVolume }

        for (index, device) in devices.enumerated() {
            if case .managedImage(let image) = device.backing, image.format != .raw {
                throw Failure("The disk image “\(device.displayName)” uses the \(image.format.displayName) format, which Windows virtual machines can’t use. Use a raw image instead.")
            }

            let url = model.diskImageURL(for: device)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw Failure("The disk image “\(device.displayName)” doesn’t exist at \(url.path).")
            }

            let driveID = "disk\(index)"
            var drive = "if=none,id=\(driveID),format=raw,file=\(url.path.qemuOptionEscaped),cache=writeback,discard=unmap,detect-zeroes=unmap"
            if device.isReadOnly { drive += ",readonly=on" }

            arguments += ["-drive", drive]

            let bootIndex = index == 0 && device.isBootVolume ? ",bootindex=0" : ""

            if device.isUSBMassStorageDevice {
                arguments += ["-device", "usb-storage,bus=xhci.0,drive=\(driveID),removable=on\(bootIndex)"]
            } else {
                arguments += ["-device", "nvme,drive=\(driveID),serial=\(Self.serialNumber(for: device))\(bootIndex)"]
            }
        }

        return arguments
    }

    private func networkArguments() throws -> [String] {
        var arguments = [String]()

        for (index, device) in model.configuration.hardware.networkDevices.enumerated() {
            let netdevID = Self.netdevID(forDeviceAt: index)
            let netdev: String
            switch network {
            case .qemu:
                /// Only sessions saved before bridged networking was available for Windows use QEMU's networking.
                guard device.kind == .NAT else {
                    throw Failure("This saved session can only use NAT networking. Change the network device “\(device.name)” to NAT, or discard the saved session.")
                }
                var options = "user,id=\(netdevID)"
                /// QEMU runs Samba for each connection that Windows makes to the server's address, on the SMB port.
                if index == 0, let folderSharing {
                    options += ",guestfwd=tcp:\(WindowsFolderSharing.serverAddress):\(WindowsFolderSharing.serverPort)-cmd:\(folderSharing.serverCommand.qemuOptionEscaped)"
                }
                netdev = options
            case .hypervisaur:
                /// NAT and bridged devices are connected the same way, so a device's kind isn't part of the arguments that a
                /// saved session is compared with. The first NAT device's network runs Samba. See ``QEMUNetwork``.
                netdev = "stream,id=\(netdevID),server=off,addr.type=unix,addr.path=\(runtimePaths.networkSocket(forDeviceAt: index).path.qemuOptionEscaped)"
            }

            arguments += [
                "-netdev", netdev,
                "-device", "virtio-net-pci,netdev=\(netdevID),mac=\(device.macAddress.lowercased())",
            ]
        }

        /// Only sessions saved before bridged networking was available for Windows use QEMU's networking, and they don't have it.
        if network == .hypervisaur, Self.hasFolderSharingNetwork(model.configuration.hardware) {
            arguments += [
                "-netdev", "stream,id=\(Self.folderSharingNetdevID),server=off,addr.type=unix,addr.path=\(runtimePaths.folderSharingNetworkSocket.path.qemuOptionEscaped)",
                "-device", "virtio-net-pci,netdev=\(Self.folderSharingNetdevID),mac=\(Self.folderSharingNetworkMACAddress(for: model))",
            ]
        }

        return arguments
    }

    /// Whether the virtual machine has a sound device.
    static func hasSoundDevice(_ model: VBVirtualMachine) -> Bool {
        model.configuration.hardware.soundDevices.contains(where: \.enableOutput)
    }

    /// The sound device's properties for plugging it in with QEMU's `device_add` command. It can't be saved with a session,
    /// so it's unplugged before saving, and plugged in again when the guest resumes.
    static var soundDeviceProperties: [String: Any] {
        ["driver": "usb-audio", "id": soundDeviceID, "bus": "xhci.0", "audiodev": "audio0"]
    }

    static let soundDeviceID = "sound0"

    private func audioArguments() -> [String] {
        guard Self.hasSoundDevice(model) else { return [] }

        return [
            "-audiodev", "coreaudio,id=audio0",
            "-device", "usb-audio,id=\(Self.soundDeviceID),bus=xhci.0,audiodev=audio0",
        ]
    }

    /// NVMe serial numbers are limited to 20 characters.
    private static func serialNumber(for device: VBStorageDevice) -> String {
        let characters = device.id.uppercased().filter { $0.isLetter || $0.isNumber }
        return "VB" + String(characters.prefix(18))
    }
}

private extension String {
    /// Commas separate options in QEMU arguments, so they're escaped by doubling them.
    var qemuOptionEscaped: String {
        replacingOccurrences(of: ",", with: ",,")
    }
}
