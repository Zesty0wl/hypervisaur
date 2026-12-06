import Foundation

/// The setup packet of a control transfer.
struct USBControlSetup: Equatable, Sendable {
    var requestType: UInt8
    var request: UInt8
    var value: UInt16
    var index: UInt16
    var length: UInt16

    var isDeviceToHost: Bool { requestType & 0x80 != 0 }

    enum Recipient: Equatable, Sendable {
        case device
        case interface(UInt8)
        case endpoint(UInt8)
        case other
    }

    var recipient: Recipient {
        switch requestType & 0x1F {
        case 0: .device
        case 1: .interface(UInt8(truncatingIfNeeded: index))
        case 2: .endpoint(UInt8(truncatingIfNeeded: index))
        default: .other
        }
    }
}

/// How a transfer ended.
struct USBTransferResult: Sendable {
    enum Outcome: Equatable, Sendable {
        case completed
        /// The transfer was aborted, by ``USBRedirectedDevice/abortTransfers(endpoint:)`` or because the endpoint went away.
        case aborted
        case stalled
        case timedOut
        case overrun
        /// The device was unplugged.
        case noDevice
        case failed
    }

    var outcome: Outcome
    /// What was read, for transfers from the device.
    var data: Data
    var bytesTransferred: Int

    static func failure(_ outcome: Outcome) -> USBTransferResult {
        USBTransferResult(outcome: outcome, data: Data(), bytesTransferred: 0)
    }
}

/// An isochronous transfer, which moves a packet in each of a run of consecutive service intervals of an endpoint, starting
/// as soon as the endpoint's earlier transfers have.
enum USBIsochronousRequest: Equatable, Sendable {
    /// Sends a packet to an out endpoint for each element, which may be empty.
    case send([Data])
    /// Receives packets of up to `length` bytes from an in endpoint.
    case receive(packets: Int, length: Int)

    var packetCount: Int {
        switch self {
        case .send(let packets): packets.count
        case .receive(let packets, _): packets
        }
    }
}

/// How an isochronous transfer ended, as a whole and packet by packet.
struct USBIsochronousResult: Sendable {
    struct Packet: Equatable, Sendable {
        var outcome: USBTransferResult.Outcome
        /// What was received, for in endpoints.
        var data: Data
    }

    var outcome: USBTransferResult.Outcome
    /// A packet for each one requested, unless the transfer as a whole failed.
    var packets: [Packet]

    static func failure(_ outcome: USBTransferResult.Outcome) -> USBIsochronousResult {
        USBIsochronousResult(outcome: outcome, packets: [])
    }
}

/// A USB device that ``USBRedirHost`` makes available to a virtual machine. It's only used on the queue it was created for,
/// and calls the completion handlers of transfers on that queue.
protocol USBRedirectedDevice: AnyObject {
    var speed: USBRedir.Speed { get }
    /// The device descriptor, 18 bytes long.
    var deviceDescriptor: Data { get }
    /// The value of the current configuration, which is 0 while the device isn't configured.
    var configurationValue: UInt8 { get }
    /// The descriptor of the configuration with the value, and the descriptors that follow it.
    func configurationDescriptor(value: UInt8) -> Data?

    /// The descriptor of the configuration at the index, which is how the guest asks for it, with the descriptors that
    /// follow it.
    func configurationDescriptor(index: UInt8) -> Data?

    /// Selects a configuration, or unconfigures the device with 0, and opens the configuration's interfaces in their first
    /// alternate setting. Pending transfers are aborted.
    func configure(_ value: UInt8) throws
    func selectAlternateSetting(_ alternateSetting: UInt8, interface: UInt8) throws

    /// Sends a request on the default control endpoint. Data is only sent for requests to the device.
    func controlTransfer(_ setup: USBControlSetup, data: Data, completion: @escaping (USBTransferResult) -> Void)
    /// Transfers to or from a bulk or interrupt endpoint. Data is only sent to out endpoints, and `length` bytes are read
    /// from in endpoints. Stream 0 is the endpoint itself.
    func transfer(endpoint: UInt8, streamID: UInt32, data: Data, length: Int, completion: @escaping (USBTransferResult) -> Void)
    /// Transfers to or from an isochronous endpoint.
    func isochronousTransfer(endpoint: UInt8, request: USBIsochronousRequest, completion: @escaping (USBIsochronousResult) -> Void)
    /// Aborts the pending transfers to or from an endpoint. Endpoint 0 aborts control transfers. They complete as aborted.
    func abortTransfers(endpoint: UInt8)
    /// Clears a halted endpoint and resets its data toggle, which aborts its transfers.
    func clearStall(endpoint: UInt8) throws

    func enableStreams(endpoint: UInt8) throws
    func disableStreams(endpoint: UInt8) throws

    /// Stops using the device, which aborts every transfer.
    func close()
}
