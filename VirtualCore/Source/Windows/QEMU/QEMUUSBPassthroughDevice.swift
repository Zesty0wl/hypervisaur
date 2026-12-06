import AccessoryAccess
import Foundation
import IOUSBHost
import OSLog

/// A USB device from the Mac that's plugged into a Windows virtual machine.
///
/// QEMU's `usb-redir` device reaches it over a socket with the usbredir protocol, which a ``USBRedirHost`` serves by making
/// the guest's requests to the device with IOUSBHost. The device is opened through AccessoryAccess, which only offers the
/// devices that the user has assigned to Hypervisaur in the Virtual Machine Accessories menu bar item.
@available(macOS 27.0, *)
@MainActor
final class QEMUUSBPassthroughDevice {
    /// Names the device and its connection in QEMU.
    let qemuID: String

    /// Called once if the device stops being available to the guest by itself rather than being detached, such as when
    /// QEMU quits, with an error unless the connection ended normally.
    var onEnd: ((Error?) -> Void)?

    private let accessory: AAUSBAccessory
    private let machine: QEMUVirtualMachine
    private let logger: Logger
    private let queue: DispatchQueue
    private var connection: Connection?
    private var hasEnded = false

    /// The device and the redirection host, which are only used on the queue.
    private final class Connection: @unchecked Sendable {
        let device: IOUSBHostRedirectedDevice
        let host: USBRedirHost

        init(device: IOUSBHostRedirectedDevice, host: USBRedirHost) {
            self.device = device
            self.host = host
        }
    }

    /// Hands something that isn't sendable to the queue, which is the only place it's used from then on.
    private struct QueueTransfer<Value>: @unchecked Sendable {
        let value: Value
    }

    private init(accessory: AAUSBAccessory, machine: QEMUVirtualMachine, logger: Logger) {
        self.accessory = accessory
        self.machine = machine
        self.logger = logger
        self.qemuID = "usbredir-\(String(accessory.registryID, radix: 16))"
        self.queue = DispatchQueue(label: "Hypervisaur.USBRedirection.\(qemuID)", qos: .userInitiated)
    }

    /// Opens the device and plugs it into the virtual machine.
    static func attach(_ accessory: AAUSBAccessory, to machine: QEMUVirtualMachine, logger: Logger) async throws -> QEMUUSBPassthroughDevice {
        let device = QEMUUSBPassthroughDevice(accessory: accessory, machine: machine, logger: logger)
        try await device.connect()
        return device
    }

    private func connect() async throws {
        /// IOUSBHost calls back on a queue of its own, so that the host's queue can wait for aborted transfers to complete.
        let ioQueue = DispatchQueue(label: "\(queue.label).io", qos: .userInitiated)
        let hostDevice = try await accessory.open(serviceQueue: ioQueue)

        do {
            let (local, remote) = try OwnedFileDescriptor.socketPair()
            let connection = try await makeConnection(device: QueueTransfer(value: hostDevice), socket: local, ioQueue: ioQueue)
            self.connection = connection

            try await machine.plugUSBRedirection(id: qemuID, socket: remote)
            logger.notice("Attached USB device \(self.qemuID, privacy: .public)")
        } catch {
            hasEnded = true
            if connection != nil {
                await close()
            } else {
                await closeAccessory()
            }
            throw error
        }
    }

    /// The device's interfaces may be opened, which can wait for them to appear, so it's set up on the queue.
    private func makeConnection(device: QueueTransfer<IOUSBHostDevice>, socket: OwnedFileDescriptor, ioQueue: DispatchQueue) async throws -> Connection {
        let descriptor = accessory.deviceDescriptorData
        let onClose: (Error?) -> Void = { [weak self] error in
            Task { @MainActor in self?.connectionDidClose(error) }
        }
        let onCloseTransfer = QueueTransfer(value: onClose)

        return try await withCheckedThrowingContinuation { [queue, logger] continuation in
            queue.async {
                let redirectedDevice = IOUSBHostRedirectedDevice(device: device.value, deviceDescriptor: descriptor, queue: queue, ioQueue: ioQueue, logger: logger)
                let host = USBRedirHost(device: redirectedDevice, socket: socket, queue: queue, logger: logger)
                host.onClose = onCloseTransfer.value

                do {
                    try host.start()
                    continuation.resume(returning: Connection(device: redirectedDevice, host: host))
                } catch {
                    redirectedDevice.close()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Unplugs the device from the virtual machine and gives it back to the Mac.
    func detach() async {
        guard !hasEnded else { return }
        hasEnded = true

        await machine.unplugUSBRedirection(id: qemuID)
        await close()
        logger.notice("Detached USB device \(self.qemuID, privacy: .public)")
    }

    private func connectionDidClose(_ error: Error?) {
        guard !hasEnded else { return }
        hasEnded = true

        Task {
            /// QEMU only ends the connection by itself when the device has gone from the guest. Otherwise the device stays
            /// plugged in without a connection, so it's unplugged.
            if let error {
                logger.error("USB device \(self.qemuID, privacy: .public)’s connection failed: \(error, privacy: .public)")
                await machine.unplugUSBRedirection(id: qemuID)
            }
            await close()
            onEnd?(error)
            onEnd = nil
        }
    }

    private func close() async {
        guard let connection else { return }
        self.connection = nil

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                connection.host.stop()
                connection.device.close()
                continuation.resume()
            }
        }

        await closeAccessory()
    }

    /// Closing the accessory gives it back to the Mac, which mounts its volumes again.
    private func closeAccessory() async {
        do {
            try await accessory.close()
        } catch {
            logger.error("Couldn’t close USB device \(self.qemuID, privacy: .public): \(error, privacy: .public)")
        }
    }
}
