import Foundation
import IOKit
import IOUSBHost
import OSLog

/// A USB device opened with IOUSBHost, which ``USBRedirHost`` makes available to a virtual machine.
///
/// It's used on the redirection host's queue. IOUSBHost calls back on a queue of its own, which the device was opened with,
/// so that the synchronous calls that abort transfers, which wait for their completions, can be made on the host's queue.
final class IOUSBHostRedirectedDevice: USBRedirectedDevice {
    let speed: USBRedir.Speed
    let deviceDescriptor: Data

    private let device: IOUSBHostDevice
    private let queue: DispatchQueue
    private let ioQueue: DispatchQueue
    private let logger: Logger

    private var layout: USBConfigurationLayout?
    private var alternateSettings = [UInt8: UInt8]()
    private var interfaces = [UInt8: IOUSBHostInterface]()
    private var pipes = [UInt8: IOUSBHostPipe]()
    private var streams = [UInt8: [UInt32: IOUSBHostStream]]()
    private var isClosed = false

    /// How long control requests may take, as long as libusb, which usbredir is usually used with, gives them.
    private static let controlTimeout: TimeInterval = 5
    /// How long to wait for the interfaces of a configuration to be published once it's selected.
    private static let interfaceTimeout: Duration = .seconds(2)

    /// `kUSBHostReturnPipeStalled`, which is how IOUSBHost reports a stall, and `kIOUSBPipeStalled`, which the older USB
    /// family used. Neither macro is imported into Swift.
    private static let stallStatuses: Set<IOReturn> = [IOReturn(bitPattern: 0xE000_5000), IOReturn(bitPattern: 0xE000_404F)]

    /// - Parameters:
    ///   - device: The device, opened with `ioQueue` as its queue.
    ///   - queue: The queue it's used on, which transfers complete on.
    init(device: IOUSBHostDevice, deviceDescriptor: Data, queue: DispatchQueue, ioQueue: DispatchQueue, logger: Logger) {
        self.device = device
        self.deviceDescriptor = deviceDescriptor
        self.queue = queue
        self.ioQueue = ioQueue
        self.logger = logger
        self.speed = Self.speed(of: device.ioService)

        if let current = device.configurationDescriptor {
            let value = current.pointee.bConfigurationValue
            layout = try? USBConfigurationLayout(descriptor: Self.data(of: current), speed: speed)
            if layout != nil {
                do {
                    try openInterfaces()
                } catch {
                    logger.error("Couldn’t open the interfaces of the USB device’s configuration \(value): \(error, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Descriptors

    var configurationValue: UInt8 {
        device.configurationDescriptor?.pointee.bConfigurationValue ?? 0
    }

    func configurationDescriptor(value: UInt8) -> Data? {
        guard let descriptor = try? device.configurationDescriptor(withConfigurationValue: Int(value)) else { return nil }
        return Self.data(of: descriptor)
    }

    func configurationDescriptor(index: UInt8) -> Data? {
        guard let descriptor = try? device.configurationDescriptor(with: Int(index)) else { return nil }
        return Self.data(of: descriptor)
    }

    private static func data(of descriptor: UnsafePointer<IOUSBConfigurationDescriptor>) -> Data {
        let length = Int(UInt16(littleEndian: descriptor.pointee.wTotalLength))
        return Data(bytes: descriptor, count: max(length, MemoryLayout<IOUSBConfigurationDescriptor>.size))
    }

    private static func speed(of service: io_service_t) -> USBRedir.Speed {
        let property = IORegistryEntryCreateCFProperty(service, "USBSpeed" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()

        /// The values are `tIOUSBHostConnectionSpeed`'s.
        switch (property as? NSNumber)?.intValue {
        case 1: return .full
        case 2: return .low
        case 3: return .high
        case 4, 5, 6: return .superSpeed
        default: return .unknown
        }
    }

    // MARK: - Configuration

    func configure(_ value: UInt8) throws {
        closeInterfaces()
        layout = nil

        do {
            try device.__configure(withValue: Int(value), matchInterfaces: false)
        } catch {
            throw Self.transferError(error)
        }

        guard value != 0, let descriptor = configurationDescriptor(value: value) else { return }

        layout = try USBConfigurationLayout(descriptor: descriptor, speed: speed)
        try openInterfaces()
    }

    /// The interfaces are published asynchronously once a configuration has been selected.
    private func openInterfaces() throws {
        guard let layout else { return }

        let expected = Set(layout.interfaces.map(\.number))
        let deadline = ContinuousClock.now + Self.interfaceTimeout

        while true {
            for (number, service) in interfaceServices() {
                defer { IOObjectRelease(service) }
                guard expected.contains(number), interfaces[number] == nil else { continue }
                do {
                    interfaces[number] = try IOUSBHostInterface(__ioService: service, options: [], queue: ioQueue, interestHandler: nil)
                } catch {
                    throw USBTransferError(outcome: .failed, underlyingError: error)
                }
            }

            if Set(interfaces.keys).isSuperset(of: expected) { return }

            guard ContinuousClock.now < deadline else {
                throw Failure("The USB device’s interfaces didn’t appear after its configuration was selected.")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// The device's interface services, by interface number, which the caller releases.
    private func interfaceServices() -> [(UInt8, io_service_t)] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device.ioService, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var services = [(UInt8, io_service_t)]()
        var child = IOIteratorNext(iterator)
        while child != 0 {
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0,
               let number = IORegistryEntryCreateCFProperty(child, "bInterfaceNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
            {
                services.append((number.uint8Value, child))
            } else {
                IOObjectRelease(child)
            }
            child = IOIteratorNext(iterator)
        }
        return services
    }

    private func closeInterfaces() {
        streams.removeAll()
        pipes.removeAll()
        for interface in interfaces.values {
            interface.destroy()
        }
        interfaces.removeAll()
        alternateSettings.removeAll()
    }

    func selectAlternateSetting(_ alternateSetting: UInt8, interface number: UInt8) throws {
        guard let interface = interfaces[number] else {
            throw USBTransferError(outcome: .failed, underlyingError: Failure("The USB device has no interface \(number)."))
        }

        /// Selecting a setting closes the interface's pipes.
        for endpoint in endpoints(of: number) {
            pipes[endpoint] = nil
            streams[endpoint] = nil
        }

        do {
            try interface.selectAlternateSetting(Int(alternateSetting))
        } catch {
            throw Self.transferError(error)
        }
        alternateSettings[number] = alternateSetting
    }

    private func endpoints(of interface: UInt8) -> [UInt8] {
        guard let setting = layout?.interface(interface)?.alternateSetting(alternateSettings[interface] ?? 0) else { return [] }
        return setting.endpoints.map(\.address)
    }

    private func interfaceNumber(owning endpoint: UInt8) -> UInt8? {
        layout?.interfaces.first { endpoints(of: $0.number).contains(endpoint) }?.number
    }

    private func pipe(for endpoint: UInt8) throws -> IOUSBHostPipe {
        if let pipe = pipes[endpoint] { return pipe }

        guard let number = interfaceNumber(owning: endpoint), let interface = interfaces[number] else {
            throw USBTransferError(outcome: .failed, underlyingError: Failure("The USB device has no endpoint \(String(endpoint, radix: 16))."))
        }

        do {
            let pipe = try interface.copyPipe(withAddress: Int(endpoint))
            pipes[endpoint] = pipe
            return pipe
        } catch {
            throw Self.transferError(error)
        }
    }

    // MARK: - Transfers

    func controlTransfer(_ setup: USBControlSetup, data: Data, completion: @escaping (USBTransferResult) -> Void) {
        /// Requests for an interface or endpoint go through the interface, which owns them.
        let object: IOUSBHostObject = switch setup.recipient {
        case .interface(let number): interfaces[number] ?? device
        case .endpoint(let endpoint): interfaceNumber(owning: endpoint).flatMap { interfaces[$0] } ?? device
        case .device, .other: device
        }

        let request = IOUSBDeviceRequest(
            bmRequestType: setup.requestType,
            bRequest: setup.request,
            wValue: setup.value,
            wIndex: setup.index,
            wLength: setup.length
        )

        do {
            let buffer = TransferBuffer(try makeBuffer(sending: setup.isDeviceToHost ? nil : data, receiving: Int(setup.length), from: object))
            try object.__enqueue(request, data: buffer.data, completionTimeout: Self.controlTimeout) { [queue] status, bytesTransferred in
                let result = Self.result(status: status, bytesTransferred: bytesTransferred, buffer: setup.isDeviceToHost ? buffer.data : nil)
                queue.async { completion(result) }
            }
        } catch {
            fail(completion, with: error)
        }
    }

    func transfer(endpoint: UInt8, streamID: UInt32, data: Data, length: Int, completion: @escaping (USBTransferResult) -> Void) {
        let isInput = USBRedir.isInput(endpoint)

        do {
            let pipe = try pipe(for: endpoint)
            let buffer = TransferBuffer(try makeBuffer(sending: isInput ? nil : data, receiving: length, from: device))

            let handler: @Sendable (IOReturn, Int) -> Void = { [queue] status, bytesTransferred in
                let result = Self.result(status: status, bytesTransferred: bytesTransferred, buffer: isInput ? buffer.data : nil)
                queue.async { completion(result) }
            }

            if streamID == 0 {
                try pipe.enqueueIORequest(with: buffer.data, completionTimeout: 0, completionHandler: handler)
            } else {
                try stream(streamID, on: endpoint, pipe: pipe).enqueueIORequest(with: buffer.data, completionHandler: handler)
            }
        } catch {
            fail(completion, with: error)
        }
    }

    func isochronousTransfer(endpoint: UInt8, request: USBIsochronousRequest, completion: @escaping (USBIsochronousResult) -> Void) {
        let lengths: [Int] = switch request {
        case .send(let packets): packets.map(\.count)
        case .receive(let count, let length): Array(repeating: length, count: count)
        }
        guard !lengths.isEmpty else {
            queue.async { completion(USBIsochronousResult(outcome: .completed, packets: [])) }
            return
        }

        let isInput = USBRedir.isInput(endpoint)
        var offsets = [Int]()
        var total = 0
        for length in lengths {
            offsets.append(total)
            total += length
        }

        let transactions = IsochronousTransactions(count: lengths.count)
        do {
            let pipe = try pipe(for: endpoint)

            /// IOUSBHost can't make an empty buffer, which a transfer of empty packets needs all the same.
            let data = try device.ioData(withCapacity: max(total, 1))
            let buffer = TransferBuffer(data)
            if case .send(let packets) = request {
                for (packet, offset) in zip(packets, offsets) where !packet.isEmpty {
                    packet.withUnsafeBytes { bytes in
                        data.replaceBytes(in: NSRange(location: offset, length: packet.count), withBytes: bytes.baseAddress!)
                    }
                }
            }

            for index in lengths.indices {
                transactions.pointer[index] = IOUSBHostIsochronousTransaction(
                    status: kIOReturnInvalid,
                    requestCount: UInt32(lengths[index]),
                    offset: UInt32(offsets[index]),
                    completeCount: 0,
                    timeStamp: 0,
                    options: []
                )
            }

            /// The packets go out in the service intervals that follow the endpoint's earlier transfers.
            try pipe.enqueueIORequest(
                with: data,
                transactionList: transactions.pointer,
                transactionListCount: lengths.count,
                firstFrameNumber: 0,
                options: []
            ) { [queue] status, list in
                let packets = (0..<lengths.count).map { index in
                    let transaction = list[index]
                    let received = isInput ? Self.bytes(of: buffer.data, at: offsets[index], count: Int(transaction.completeCount)) : Data()
                    return USBIsochronousResult.Packet(outcome: Self.outcome(for: transaction.status), data: received)
                }
                transactions.deallocate()

                let result = USBIsochronousResult(outcome: Self.outcome(for: status), packets: packets)
                queue.async { completion(result) }
            }
        } catch {
            transactions.deallocate()
            let outcome = Self.transferError(error).outcome
            queue.async { completion(.failure(outcome)) }
        }
    }

    /// The transactions of an isochronous transfer, which IOUSBHost uses until the transfer completes.
    private final class IsochronousTransactions: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<IOUSBHostIsochronousTransaction>

        init(count: Int) {
            pointer = .allocate(capacity: count)
        }

        func deallocate() {
            pointer.deallocate()
        }
    }

    private static func bytes(of data: NSMutableData?, at offset: Int, count: Int) -> Data {
        guard let data, count > 0, offset + count <= data.length else { return Data() }
        return Data(bytes: data.bytes.advanced(by: offset), count: count)
    }

    private func stream(_ streamID: UInt32, on endpoint: UInt8, pipe: IOUSBHostPipe) throws -> IOUSBHostStream {
        if let stream = streams[endpoint]?[streamID] { return stream }

        do {
            let stream = try pipe.copyStream(withStreamID: Int(streamID))
            streams[endpoint, default: [:]][streamID] = stream
            return stream
        } catch {
            throw Self.transferError(error)
        }
    }

    /// The memory of a transfer, which IOUSBHost uses until the transfer completes, and which is only read afterwards.
    private struct TransferBuffer: @unchecked Sendable {
        let data: NSMutableData?

        init(_ data: NSMutableData?) {
            self.data = data
        }
    }

    /// Requests without data take no buffer. Data that's sent is copied into memory that IOUSBHost can transfer directly.
    ///
    /// That memory is as long as it was asked to be, and changing its length raises an exception, so data is copied in place.
    private func makeBuffer(sending data: Data?, receiving length: Int, from object: IOUSBHostObject) throws -> NSMutableData? {
        let length = data?.count ?? length
        guard length > 0 else { return nil }

        let buffer = try object.ioData(withCapacity: length)
        guard buffer.length == length else {
            throw USBTransferError(outcome: .failed, underlyingError: nil)
        }
        if let data {
            data.withUnsafeBytes { bytes in
                buffer.replaceBytes(in: NSRange(location: 0, length: length), withBytes: bytes.baseAddress!)
            }
        }
        return buffer
    }

    private func fail(_ completion: @escaping (USBTransferResult) -> Void, with error: Error) {
        let outcome = Self.transferError(error).outcome
        queue.async { completion(.failure(outcome)) }
    }

    func abortTransfers(endpoint: UInt8) {
        do {
            if endpoint & 0x0F == 0 {
                try device.__abortDeviceRequests(with: .asynchronous)
                for interface in interfaces.values {
                    try interface.__abortDeviceRequests(with: .asynchronous)
                }
            } else if let pipe = pipes[endpoint] {
                for stream in (streams[endpoint] ?? [:]).values {
                    try stream.abort(with: .asynchronous)
                }
                try pipe.__abort(with: .asynchronous)
            }
        } catch {
            logger.error("Couldn’t abort the transfers of endpoint \(endpoint, format: .hex): \(error, privacy: .public)")
        }
    }

    func clearStall(endpoint: UInt8) throws {
        /// The default control endpoint recovers from a stall by itself.
        guard endpoint & 0x0F != 0 else { return }

        let pipe = try pipe(for: endpoint)

        /// This clears the halt on both sides of the endpoint. IOUSBHost doesn't let clients send the device the request
        /// that clears its side themselves.
        do {
            try pipe.clearStall()
        } catch {
            throw Self.transferError(error)
        }
    }

    func enableStreams(endpoint: UInt8) throws {
        do {
            try pipe(for: endpoint).enableStreams()
        } catch let error as USBTransferError {
            throw error
        } catch {
            throw Self.transferError(error)
        }
    }

    func disableStreams(endpoint: UInt8) throws {
        streams[endpoint] = nil
        do {
            try pipe(for: endpoint).disableStreams()
        } catch let error as USBTransferError {
            throw error
        } catch {
            throw Self.transferError(error)
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true

        try? device.__abortDeviceRequests(with: .asynchronous)
        closeInterfaces()
    }

    // MARK: - Results

    private static func result(status: IOReturn, bytesTransferred: Int, buffer: NSMutableData?) -> USBTransferResult {
        let outcome = outcome(for: status)
        let data = buffer.map { Data(bytes: $0.bytes, count: min(bytesTransferred, $0.length)) } ?? Data()
        return USBTransferResult(outcome: outcome, data: data, bytesTransferred: bytesTransferred)
    }

    private static func outcome(for status: IOReturn) -> USBTransferResult.Outcome {
        switch status {
        /// A short read from the device isn't an error.
        case kIOReturnSuccess, kIOReturnUnderrun: .completed
        case kIOReturnAborted: .aborted
        case _ where stallStatuses.contains(status): .stalled
        case kIOReturnTimeout: .timedOut
        case kIOReturnOverrun: .overrun
        case kIOReturnNoDevice, kIOReturnNotResponding, kIOReturnOffline, kIOReturnNotAttached: .noDevice
        default: .failed
        }
    }

    /// IOUSBHost reports an `IOReturn` as the error's code.
    private static func transferError(_ error: Error) -> USBTransferError {
        if let error = error as? USBTransferError { return error }
        let code = IOReturn(truncatingIfNeeded: (error as NSError).code)
        return USBTransferError(outcome: outcome(for: code) == .completed ? .failed : outcome(for: code), underlyingError: error)
    }
}
