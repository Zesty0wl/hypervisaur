import Foundation

/// The USB network redirection protocol (usbredir), version 0.7, which QEMU's `usb-redir` device speaks to reach a USB device
/// that's attached to the Mac. QEMU is the "usb-guest", which uses the device, and Hypervisaur the "usb-host", which makes it
/// available. Every integer is little-endian and every structure is packed.
///
/// See `docs/usb-redirection-protocol.md` in the usbredir sources.
enum USBRedir {
    /// The version string sent in the hello packet, which is only used for logging.
    static let versionString = "Hypervisaur usb-redir host"

    enum PacketType: UInt32, Sendable {
        case hello = 0
        case deviceConnect = 1
        case deviceDisconnect = 2
        case reset = 3
        case interfaceInfo = 4
        case endpointInfo = 5
        case setConfiguration = 6
        case getConfiguration = 7
        case configurationStatus = 8
        case setAltSetting = 9
        case getAltSetting = 10
        case altSettingStatus = 11
        case startIsoStream = 12
        case stopIsoStream = 13
        case isoStreamStatus = 14
        case startInterruptReceiving = 15
        case stopInterruptReceiving = 16
        case interruptReceivingStatus = 17
        case allocBulkStreams = 18
        case freeBulkStreams = 19
        case bulkStreamsStatus = 20
        case cancelDataPacket = 21
        case filterReject = 22
        case filterFilter = 23
        case deviceDisconnectAck = 24
        case startBulkReceiving = 25
        case stopBulkReceiving = 26
        case bulkReceivingStatus = 27
        case controlPacket = 100
        case bulkPacket = 101
        case isoPacket = 102
        case interruptPacket = 103
        case bufferedBulkPacket = 104
    }

    struct Capabilities: OptionSet, Sendable, Hashable {
        let rawValue: UInt32

        init(rawValue: UInt32) {
            self.rawValue = rawValue
        }

        static let bulkStreams = Capabilities(rawValue: 1 << 0)
        /// The device connect packet carries the device's release number.
        static let connectDeviceVersion = Capabilities(rawValue: 1 << 1)
        static let filter = Capabilities(rawValue: 1 << 2)
        static let deviceDisconnectAck = Capabilities(rawValue: 1 << 3)
        /// The endpoint info packet carries each endpoint's maximum packet size.
        static let endpointInfoMaxPacketSize = Capabilities(rawValue: 1 << 4)
        /// Packet IDs are 64 bits long instead of 32.
        static let ids64Bit = Capabilities(rawValue: 1 << 5)
        /// Bulk packets carry the high 16 bits of their length.
        static let bulkLength32Bit = Capabilities(rawValue: 1 << 6)
        static let bulkReceiving = Capabilities(rawValue: 1 << 7)
    }

    enum Status: UInt8, Sendable {
        case success = 0
        case cancelled = 1
        case invalid = 2
        case ioError = 3
        case stall = 4
        case timeout = 5
        case babble = 6

        /// A status from a newer version of the protocol is an error.
        init(wireValue: UInt8) {
            self = Status(rawValue: wireValue) ?? .ioError
        }
    }

    enum Speed: UInt8, Sendable {
        case low = 0
        case full = 1
        case high = 2
        case superSpeed = 3
        case unknown = 255
    }

    /// The endpoint types match the USB specification's.
    enum EndpointType: UInt8, Sendable {
        case control = 0
        case isochronous = 1
        case bulk = 2
        case interrupt = 3
        case invalid = 255
    }

    /// The number of endpoints a device can have: 16 out, then 16 in.
    static let endpointCount = 32

    /// The index of an endpoint in the endpoint info packet: out endpoints come first, then in endpoints.
    static func endpointIndex(_ address: UInt8) -> Int {
        Int((address & 0x80) >> 3) | Int(address & 0x0F)
    }

    /// The endpoint address at an index in the endpoint info packet.
    static func endpointAddress(atIndex index: Int) -> UInt8 {
        UInt8(((index & 0x10) << 3) | (index & 0x0F))
    }

    static func isInput(_ endpoint: UInt8) -> Bool {
        endpoint & 0x80 != 0
    }

    struct DeviceConnect: Equatable, Sendable {
        var speed: Speed
        var deviceClass: UInt8
        var deviceSubclass: UInt8
        var deviceProtocol: UInt8
        var vendorID: UInt16
        var productID: UInt16
        var deviceVersionBCD: UInt16
    }

    struct InterfaceInfo: Equatable, Sendable {
        struct Interface: Equatable, Sendable {
            var number: UInt8
            var interfaceClass: UInt8
            var interfaceSubclass: UInt8
            var interfaceProtocol: UInt8
        }

        /// At most 32 interfaces.
        var interfaces: [Interface]
    }

    struct EndpointInfo: Equatable, Sendable {
        struct Endpoint: Equatable, Sendable {
            var type: EndpointType = .invalid
            var interval: UInt8 = 0
            var interface: UInt8 = 0
            var maxPacketSize: UInt16 = 0
            var maxStreams: UInt32 = 0
        }

        /// Indexed by ``USBRedir/endpointIndex(_:)``.
        var endpoints: [Endpoint]

        /// Only endpoint 0 is usable before a device is configured.
        static var unconfigured: EndpointInfo {
            var endpoints = Array(repeating: Endpoint(), count: USBRedir.endpointCount)
            endpoints[endpointIndex(0x00)].type = .control
            endpoints[endpointIndex(0x80)].type = .control
            return EndpointInfo(endpoints: endpoints)
        }
    }

    struct ControlPacket: Equatable, Sendable {
        var endpoint: UInt8
        var request: UInt8
        var requestType: UInt8
        var status: Status
        var value: UInt16
        var index: UInt16
        var length: UInt16
    }

    struct BulkPacket: Equatable, Sendable {
        var endpoint: UInt8
        var status: Status
        var length: UInt32
        var streamID: UInt32
    }

    /// Interrupt and isochronous packets have the same header.
    struct StreamPacket: Equatable, Sendable {
        var endpoint: UInt8
        var status: Status
        var length: UInt16
    }

    struct BufferedBulkPacket: Equatable, Sendable {
        var streamID: UInt32
        var length: UInt32
        var endpoint: UInt8
        var status: Status
    }

    struct StartIsoStream: Equatable, Sendable {
        var endpoint: UInt8
        var packetsPerTransfer: UInt8
        var transferCount: UInt8
    }

    struct StartBulkReceiving: Equatable, Sendable {
        var streamID: UInt32
        var bytesPerTransfer: UInt32
        var endpoint: UInt8
        var transferCount: UInt8
    }

    enum Message: Equatable, Sendable {
        case hello(version: String, capabilities: Capabilities)
        case deviceConnect(DeviceConnect)
        case deviceDisconnect
        case reset
        case interfaceInfo(InterfaceInfo)
        case endpointInfo(EndpointInfo)
        case setConfiguration(UInt8)
        case getConfiguration
        case configurationStatus(Status, configuration: UInt8)
        case setAltSetting(interface: UInt8, alt: UInt8)
        case getAltSetting(interface: UInt8)
        case altSettingStatus(Status, interface: UInt8, alt: UInt8)
        case startIsoStream(StartIsoStream)
        case stopIsoStream(endpoint: UInt8)
        case isoStreamStatus(Status, endpoint: UInt8)
        case startInterruptReceiving(endpoint: UInt8)
        case stopInterruptReceiving(endpoint: UInt8)
        case interruptReceivingStatus(Status, endpoint: UInt8)
        /// Endpoints are a bit mask of ``USBRedir/endpointIndex(_:)``.
        case allocBulkStreams(endpoints: UInt32, streamCount: UInt32)
        case freeBulkStreams(endpoints: UInt32)
        case bulkStreamsStatus(Status, endpoints: UInt32, streamCount: UInt32)
        case cancelDataPacket
        case filterReject
        case filterFilter(String)
        case deviceDisconnectAck
        case startBulkReceiving(StartBulkReceiving)
        case stopBulkReceiving(streamID: UInt32, endpoint: UInt8)
        case bulkReceivingStatus(Status, streamID: UInt32, endpoint: UInt8)
        case controlPacket(ControlPacket, data: Data)
        case bulkPacket(BulkPacket, data: Data)
        case isoPacket(StreamPacket, data: Data)
        case interruptPacket(StreamPacket, data: Data)
        case bufferedBulkPacket(BufferedBulkPacket, data: Data)

        var type: PacketType {
            switch self {
            case .hello: .hello
            case .deviceConnect: .deviceConnect
            case .deviceDisconnect: .deviceDisconnect
            case .reset: .reset
            case .interfaceInfo: .interfaceInfo
            case .endpointInfo: .endpointInfo
            case .setConfiguration: .setConfiguration
            case .getConfiguration: .getConfiguration
            case .configurationStatus: .configurationStatus
            case .setAltSetting: .setAltSetting
            case .getAltSetting: .getAltSetting
            case .altSettingStatus: .altSettingStatus
            case .startIsoStream: .startIsoStream
            case .stopIsoStream: .stopIsoStream
            case .isoStreamStatus: .isoStreamStatus
            case .startInterruptReceiving: .startInterruptReceiving
            case .stopInterruptReceiving: .stopInterruptReceiving
            case .interruptReceivingStatus: .interruptReceivingStatus
            case .allocBulkStreams: .allocBulkStreams
            case .freeBulkStreams: .freeBulkStreams
            case .bulkStreamsStatus: .bulkStreamsStatus
            case .cancelDataPacket: .cancelDataPacket
            case .filterReject: .filterReject
            case .filterFilter: .filterFilter
            case .deviceDisconnectAck: .deviceDisconnectAck
            case .startBulkReceiving: .startBulkReceiving
            case .stopBulkReceiving: .stopBulkReceiving
            case .bulkReceivingStatus: .bulkReceivingStatus
            case .controlPacket: .controlPacket
            case .bulkPacket: .bulkPacket
            case .isoPacket: .isoPacket
            case .interruptPacket: .interruptPacket
            case .bufferedBulkPacket: .bufferedBulkPacket
            }
        }
    }

    struct Packet: Equatable, Sendable {
        /// Chosen by the usb-guest for its requests, and echoed in the usb-host's replies.
        var id: UInt64
        var message: Message

        init(id: UInt64 = 0, _ message: Message) {
            self.id = id
            self.message = message
        }
    }

    enum ProtocolError: Error, Equatable, LocalizedError {
        case unknownPacketType(UInt32)
        case invalidLength(PacketType, Int)
        case helloExpected(PacketType)
        case packetTooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .unknownPacketType(let type):
                "The USB redirection peer sent a packet of unknown type \(type)."
            case .invalidLength(let type, let length):
                "The USB redirection peer sent a \(type) packet of the wrong length (\(length) bytes)."
            case .helloExpected(let type):
                "The USB redirection peer sent a \(type) packet before saying hello."
            case .packetTooLarge(let length):
                "The USB redirection peer sent a packet that's too large (\(length) bytes)."
            }
        }
    }
}

// MARK: - Codec

extension USBRedir {
    /// Encodes and decodes packets for one connection. Until both sides have said hello, packets have 32-bit IDs and none of
    /// the optional fields: only the capabilities that both sides have change the packets' layout.
    struct Codec: Sendable {
        let localCapabilities: Capabilities
        private(set) var peerCapabilities: Capabilities?

        /// The largest packet that's accepted, which is larger than any transfer QEMU makes.
        static let maximumPacketLength = 64 * 1024 * 1024

        init(localCapabilities: Capabilities) {
            self.localCapabilities = localCapabilities
        }

        /// What both sides can do, once the peer has said hello.
        var sharedCapabilities: Capabilities {
            peerCapabilities.map { localCapabilities.intersection($0) } ?? []
        }

        private var headerLength: Int {
            sharedCapabilities.contains(.ids64Bit) ? 16 : 12
        }

        // MARK: Encoding

        func encode(_ packet: Packet) -> Data {
            let body = encodeBody(packet.message)

            var data = Data(capacity: headerLength + body.count)
            data.appendLittleEndian(packet.message.type.rawValue)
            data.appendLittleEndian(UInt32(body.count))
            if headerLength == 16 {
                data.appendLittleEndian(packet.id)
            } else {
                data.appendLittleEndian(UInt32(truncatingIfNeeded: packet.id))
            }
            data.append(body)
            return data
        }

        private func encodeBody(_ message: Message) -> Data {
            let shared = sharedCapabilities
            var data = Data()

            switch message {
            case .hello(let version, let capabilities):
                var versionBytes = Data(version.utf8.prefix(63))
                versionBytes.append(contentsOf: repeatElement(0, count: 64 - versionBytes.count))
                data.append(versionBytes)
                data.appendLittleEndian(capabilities.rawValue)

            case .deviceConnect(let connect):
                data.append(contentsOf: [connect.speed.rawValue, connect.deviceClass, connect.deviceSubclass, connect.deviceProtocol])
                data.appendLittleEndian(connect.vendorID)
                data.appendLittleEndian(connect.productID)
                if shared.contains(.connectDeviceVersion) {
                    data.appendLittleEndian(connect.deviceVersionBCD)
                }

            case .deviceDisconnect, .reset, .getConfiguration, .cancelDataPacket, .filterReject, .deviceDisconnectAck:
                break

            case .interfaceInfo(let info):
                let interfaces = info.interfaces.prefix(32)
                data.appendLittleEndian(UInt32(interfaces.count))
                for field in [\InterfaceInfo.Interface.number, \.interfaceClass, \.interfaceSubclass, \.interfaceProtocol] {
                    var bytes = interfaces.map { $0[keyPath: field] }
                    bytes.append(contentsOf: repeatElement(0, count: 32 - bytes.count))
                    data.append(contentsOf: bytes)
                }

            case .endpointInfo(let info):
                let endpoints = (0..<endpointCount).map { info.endpoints.indices.contains($0) ? info.endpoints[$0] : EndpointInfo.Endpoint() }
                data.append(contentsOf: endpoints.map(\.type.rawValue))
                data.append(contentsOf: endpoints.map(\.interval))
                data.append(contentsOf: endpoints.map(\.interface))
                if shared.contains(.endpointInfoMaxPacketSize) {
                    endpoints.forEach { data.appendLittleEndian($0.maxPacketSize) }
                }
                if shared.contains(.bulkStreams) {
                    endpoints.forEach { data.appendLittleEndian($0.maxStreams) }
                }

            case .setConfiguration(let configuration):
                data.append(configuration)

            case .configurationStatus(let status, let configuration):
                data.append(contentsOf: [status.rawValue, configuration])

            case .setAltSetting(let interface, let alt):
                data.append(contentsOf: [interface, alt])

            case .getAltSetting(let interface):
                data.append(interface)

            case .altSettingStatus(let status, let interface, let alt):
                data.append(contentsOf: [status.rawValue, interface, alt])

            case .startIsoStream(let start):
                data.append(contentsOf: [start.endpoint, start.packetsPerTransfer, start.transferCount])

            case .stopIsoStream(let endpoint), .startInterruptReceiving(let endpoint), .stopInterruptReceiving(let endpoint):
                data.append(endpoint)

            case .isoStreamStatus(let status, let endpoint), .interruptReceivingStatus(let status, let endpoint):
                data.append(contentsOf: [status.rawValue, endpoint])

            case .allocBulkStreams(let endpoints, let streamCount):
                data.appendLittleEndian(endpoints)
                data.appendLittleEndian(streamCount)

            case .freeBulkStreams(let endpoints):
                data.appendLittleEndian(endpoints)

            case .bulkStreamsStatus(let status, let endpoints, let streamCount):
                data.appendLittleEndian(endpoints)
                data.appendLittleEndian(streamCount)
                data.append(status.rawValue)

            case .filterFilter(let filter):
                data.append(Data(filter.utf8))
                data.append(0)

            case .startBulkReceiving(let start):
                data.appendLittleEndian(start.streamID)
                data.appendLittleEndian(start.bytesPerTransfer)
                data.append(contentsOf: [start.endpoint, start.transferCount])

            case .stopBulkReceiving(let streamID, let endpoint):
                data.appendLittleEndian(streamID)
                data.append(endpoint)

            case .bulkReceivingStatus(let status, let streamID, let endpoint):
                data.appendLittleEndian(streamID)
                data.append(contentsOf: [endpoint, status.rawValue])

            case .controlPacket(let header, let payload):
                data.append(contentsOf: [header.endpoint, header.request, header.requestType, header.status.rawValue])
                data.appendLittleEndian(header.value)
                data.appendLittleEndian(header.index)
                data.appendLittleEndian(header.length)
                data.append(payload)

            case .bulkPacket(let header, let payload):
                data.append(contentsOf: [header.endpoint, header.status.rawValue])
                data.appendLittleEndian(UInt16(truncatingIfNeeded: header.length))
                data.appendLittleEndian(header.streamID)
                if shared.contains(.bulkLength32Bit) {
                    data.appendLittleEndian(UInt16(truncatingIfNeeded: header.length >> 16))
                }
                data.append(payload)

            case .isoPacket(let header, let payload), .interruptPacket(let header, let payload):
                data.append(contentsOf: [header.endpoint, header.status.rawValue])
                data.appendLittleEndian(header.length)
                data.append(payload)

            case .bufferedBulkPacket(let header, let payload):
                data.appendLittleEndian(header.streamID)
                data.appendLittleEndian(header.length)
                data.append(contentsOf: [header.endpoint, header.status.rawValue])
                data.append(payload)
            }

            return data
        }

        // MARK: Decoding

        /// Decodes the first packet in the buffer and removes it, or returns `nil` if the buffer doesn't hold all of it yet.
        /// The peer's hello must come first, and decoding it sets ``peerCapabilities``.
        mutating func decode(from buffer: inout Data) throws -> Packet? {
            let headerLength = headerLength
            guard buffer.count >= headerLength else { return nil }

            let start = buffer.startIndex
            let rawType = buffer.littleEndian(UInt32.self, at: start)
            let length = Int(buffer.littleEndian(UInt32.self, at: start + 4))
            let id = headerLength == 16 ? buffer.littleEndian(UInt64.self, at: start + 8) : UInt64(buffer.littleEndian(UInt32.self, at: start + 8))

            guard length <= Self.maximumPacketLength else { throw ProtocolError.packetTooLarge(length) }
            guard let type = PacketType(rawValue: rawType) else { throw ProtocolError.unknownPacketType(rawType) }
            guard peerCapabilities != nil || type == .hello else { throw ProtocolError.helloExpected(type) }
            guard buffer.count >= headerLength + length else { return nil }

            let body = Data(buffer[(start + headerLength)..<(start + headerLength + length)])
            /// Slicing keeps what follows where it is, instead of moving it to the start.
            let end = start + headerLength + length
            buffer = end == buffer.endIndex ? Data() : buffer[end...]

            let message = try decodeBody(type, body)
            if case .hello(_, let capabilities) = message {
                peerCapabilities = capabilities
            }
            return Packet(id: id, message)
        }

        private func decodeBody(_ type: PacketType, _ body: Data) throws -> Message {
            let shared = sharedCapabilities
            var reader = Reader(body)

            func expect(_ length: Int) throws {
                guard body.count == length else { throw ProtocolError.invalidLength(type, body.count) }
            }

            func expectAtLeast(_ length: Int) throws {
                guard body.count >= length else { throw ProtocolError.invalidLength(type, body.count) }
            }

            switch type {
            case .hello:
                try expectAtLeast(64)
                let versionBytes = reader.bytes(64)
                let version = String(decoding: versionBytes.prefix { $0 != 0 }, as: UTF8.self)
                /// Only the first 32 capabilities are known. Any after them are left out.
                let capabilities = reader.remaining >= 4 ? Capabilities(rawValue: reader.uint32()) : []
                return .hello(version: version, capabilities: capabilities)

            case .deviceConnect:
                let hasVersion = shared.contains(.connectDeviceVersion)
                try expect(hasVersion ? 10 : 8)
                let speed = Speed(rawValue: reader.uint8()) ?? .unknown
                return .deviceConnect(DeviceConnect(
                    speed: speed,
                    deviceClass: reader.uint8(),
                    deviceSubclass: reader.uint8(),
                    deviceProtocol: reader.uint8(),
                    vendorID: reader.uint16(),
                    productID: reader.uint16(),
                    deviceVersionBCD: hasVersion ? reader.uint16() : 0
                ))

            case .deviceDisconnect:
                try expect(0)
                return .deviceDisconnect

            case .reset:
                try expect(0)
                return .reset

            case .interfaceInfo:
                try expect(4 + 4 * 32)
                let count = min(Int(reader.uint32()), 32)
                let numbers = reader.bytes(32), classes = reader.bytes(32), subclasses = reader.bytes(32), protocols = reader.bytes(32)
                return .interfaceInfo(InterfaceInfo(interfaces: (0..<count).map {
                    InterfaceInfo.Interface(number: numbers[$0], interfaceClass: classes[$0], interfaceSubclass: subclasses[$0], interfaceProtocol: protocols[$0])
                }))

            case .endpointInfo:
                let hasMaxPacketSize = shared.contains(.endpointInfoMaxPacketSize)
                let hasMaxStreams = shared.contains(.bulkStreams)
                try expect(96 + (hasMaxPacketSize ? 64 : 0) + (hasMaxStreams ? 128 : 0))
                let types = reader.bytes(32), intervals = reader.bytes(32), interfaces = reader.bytes(32)
                let maxPacketSizes = hasMaxPacketSize ? (0..<32).map { _ in reader.uint16() } : Array(repeating: 0, count: 32)
                let maxStreams = hasMaxStreams ? (0..<32).map { _ in reader.uint32() } : Array(repeating: 0, count: 32)
                return .endpointInfo(EndpointInfo(endpoints: (0..<32).map {
                    EndpointInfo.Endpoint(
                        type: EndpointType(rawValue: types[$0]) ?? .invalid,
                        interval: intervals[$0],
                        interface: interfaces[$0],
                        maxPacketSize: maxPacketSizes[$0],
                        maxStreams: maxStreams[$0]
                    )
                }))

            case .setConfiguration:
                try expect(1)
                return .setConfiguration(reader.uint8())

            case .getConfiguration:
                try expect(0)
                return .getConfiguration

            case .configurationStatus:
                try expect(2)
                return .configurationStatus(Status(wireValue: reader.uint8()), configuration: reader.uint8())

            case .setAltSetting:
                try expect(2)
                return .setAltSetting(interface: reader.uint8(), alt: reader.uint8())

            case .getAltSetting:
                try expect(1)
                return .getAltSetting(interface: reader.uint8())

            case .altSettingStatus:
                try expect(3)
                return .altSettingStatus(Status(wireValue: reader.uint8()), interface: reader.uint8(), alt: reader.uint8())

            case .startIsoStream:
                try expect(3)
                return .startIsoStream(StartIsoStream(endpoint: reader.uint8(), packetsPerTransfer: reader.uint8(), transferCount: reader.uint8()))

            case .stopIsoStream:
                try expect(1)
                return .stopIsoStream(endpoint: reader.uint8())

            case .isoStreamStatus:
                try expect(2)
                return .isoStreamStatus(Status(wireValue: reader.uint8()), endpoint: reader.uint8())

            case .startInterruptReceiving:
                try expect(1)
                return .startInterruptReceiving(endpoint: reader.uint8())

            case .stopInterruptReceiving:
                try expect(1)
                return .stopInterruptReceiving(endpoint: reader.uint8())

            case .interruptReceivingStatus:
                try expect(2)
                return .interruptReceivingStatus(Status(wireValue: reader.uint8()), endpoint: reader.uint8())

            case .allocBulkStreams:
                try expect(8)
                return .allocBulkStreams(endpoints: reader.uint32(), streamCount: reader.uint32())

            case .freeBulkStreams:
                try expect(4)
                return .freeBulkStreams(endpoints: reader.uint32())

            case .bulkStreamsStatus:
                try expect(9)
                let endpoints = reader.uint32(), streamCount = reader.uint32()
                return .bulkStreamsStatus(Status(wireValue: reader.uint8()), endpoints: endpoints, streamCount: streamCount)

            case .cancelDataPacket:
                try expect(0)
                return .cancelDataPacket

            case .filterReject:
                try expect(0)
                return .filterReject

            case .filterFilter:
                return .filterFilter(String(decoding: body.prefix { $0 != 0 }, as: UTF8.self))

            case .deviceDisconnectAck:
                try expect(0)
                return .deviceDisconnectAck

            case .startBulkReceiving:
                try expect(10)
                return .startBulkReceiving(StartBulkReceiving(
                    streamID: reader.uint32(),
                    bytesPerTransfer: reader.uint32(),
                    endpoint: reader.uint8(),
                    transferCount: reader.uint8()
                ))

            case .stopBulkReceiving:
                try expect(5)
                return .stopBulkReceiving(streamID: reader.uint32(), endpoint: reader.uint8())

            case .bulkReceivingStatus:
                try expect(6)
                let streamID = reader.uint32(), endpoint = reader.uint8()
                return .bulkReceivingStatus(Status(wireValue: reader.uint8()), streamID: streamID, endpoint: endpoint)

            case .controlPacket:
                try expectAtLeast(10)
                let header = ControlPacket(
                    endpoint: reader.uint8(),
                    request: reader.uint8(),
                    requestType: reader.uint8(),
                    status: Status(wireValue: reader.uint8()),
                    value: reader.uint16(),
                    index: reader.uint16(),
                    length: reader.uint16()
                )
                return .controlPacket(header, data: reader.rest())

            case .bulkPacket:
                let hasHighLength = shared.contains(.bulkLength32Bit)
                try expectAtLeast(hasHighLength ? 10 : 8)
                let endpoint = reader.uint8(), status = Status(wireValue: reader.uint8())
                let lowLength = UInt32(reader.uint16()), streamID = reader.uint32()
                let highLength = hasHighLength ? UInt32(reader.uint16()) : 0
                let header = BulkPacket(endpoint: endpoint, status: status, length: highLength << 16 | lowLength, streamID: streamID)
                return .bulkPacket(header, data: reader.rest())

            case .isoPacket, .interruptPacket:
                try expectAtLeast(4)
                let header = StreamPacket(endpoint: reader.uint8(), status: Status(wireValue: reader.uint8()), length: reader.uint16())
                return type == .isoPacket ? .isoPacket(header, data: reader.rest()) : .interruptPacket(header, data: reader.rest())

            case .bufferedBulkPacket:
                try expectAtLeast(10)
                let header = BufferedBulkPacket(
                    streamID: reader.uint32(),
                    length: reader.uint32(),
                    endpoint: reader.uint8(),
                    status: Status(wireValue: reader.uint8())
                )
                return .bufferedBulkPacket(header, data: reader.rest())
            }
        }
    }

    /// Reads little-endian fields from a packet whose length has been checked.
    private struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        var remaining: Int { data.endIndex - offset }

        mutating func uint8() -> UInt8 {
            defer { offset += 1 }
            return data[offset]
        }

        mutating func uint16() -> UInt16 {
            defer { offset += 2 }
            return data.littleEndian(UInt16.self, at: offset)
        }

        mutating func uint32() -> UInt32 {
            defer { offset += 4 }
            return data.littleEndian(UInt32.self, at: offset)
        }

        mutating func bytes(_ count: Int) -> [UInt8] {
            defer { offset += count }
            return Array(data[offset..<(offset + count)])
        }

        mutating func rest() -> Data {
            defer { offset = data.endIndex }
            return Data(data[offset...])
        }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func littleEndian<T: FixedWidthInteger>(_: T.Type, at index: Index) -> T {
        var value = T.zero
        for byte in (0..<MemoryLayout<T>.size).reversed() {
            value = value << 8 | T(self[index + byte])
        }
        return value
    }
}
