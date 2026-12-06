import Foundation
import OSLog
import Testing
@testable import VirtualCore

struct USBRedirProtocolTests {
    private func connectedCodecs(
        host: USBRedir.Capabilities = USBRedirHost.capabilities,
        guest: USBRedir.Capabilities
    ) throws -> (USBRedir.Codec, USBRedir.Codec) {
        var hostCodec = USBRedir.Codec(localCapabilities: host)
        var guestCodec = USBRedir.Codec(localCapabilities: guest)

        var toHost = guestCodec.encode(USBRedir.Packet(.hello(version: "guest", capabilities: guest)))
        var toGuest = hostCodec.encode(USBRedir.Packet(.hello(version: "host", capabilities: host)))
        _ = try hostCodec.decode(from: &toHost)
        _ = try guestCodec.decode(from: &toGuest)

        return (hostCodec, guestCodec)
    }

    @Test func helloMatchesQEMUsLayout() throws {
        /// QEMU's hello, as it sent it when hot-plugged: a 12 byte header, 64 bytes of version and one word of capabilities.
        var data = Data()
        data.append(contentsOf: [0, 0, 0, 0, 68, 0, 0, 0, 0, 0, 0, 0])
        var version = Data("qemu usb-redir guest 11.1.4".utf8)
        version.append(contentsOf: repeatElement(0, count: 64 - version.count))
        data.append(version)
        data.append(contentsOf: [0xFF, 0, 0, 0])

        var codec = USBRedir.Codec(localCapabilities: USBRedirHost.capabilities)
        let packet = try #require(try codec.decode(from: &data))

        #expect(packet.message == .hello(version: "qemu usb-redir guest 11.1.4", capabilities: USBRedir.Capabilities(rawValue: 0xFF)))
        #expect(data.isEmpty)
        #expect(codec.sharedCapabilities == USBRedirHost.capabilities)
    }

    @Test func packetsBeforeHelloAreRejected() {
        var codec = USBRedir.Codec(localCapabilities: USBRedirHost.capabilities)
        var data = Data([3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])

        #expect(throws: USBRedir.ProtocolError.helloExpected(.reset)) {
            try codec.decode(from: &data)
        }
    }

    @Test func partialPacketsWaitForTheRest() throws {
        let (hostCodec, guestCodec) = try connectedCodecs(guest: USBRedir.Capabilities(rawValue: 0xFF))
        var host = hostCodec
        let encoded = guestCodec.encode(USBRedir.Packet(id: 7, .setConfiguration(1)))

        var buffer = encoded.prefix(10)
        #expect(try host.decode(from: &buffer) == nil)
        #expect(buffer.count == 10)

        buffer.append(encoded.dropFirst(10))
        #expect(try host.decode(from: &buffer) == USBRedir.Packet(id: 7, .setConfiguration(1)))
        #expect(buffer.isEmpty)
    }

    @Test func idsAre64BitsLongWhenBothSidesCanSendThem() throws {
        let (hostCodec, guestCodec) = try connectedCodecs(guest: USBRedir.Capabilities(rawValue: 0xFF))
        var host = hostCodec
        let id: UInt64 = 0x1_0000_0002

        var data = guestCodec.encode(USBRedir.Packet(id: id, .getConfiguration))

        #expect(data.count == 16)
        #expect(try host.decode(from: &data)?.id == id)
    }

    @Test func idsAre32BitsLongWithoutTheCapability() throws {
        let (_, guestCodec) = try connectedCodecs(guest: [.endpointInfoMaxPacketSize])

        #expect(guestCodec.encode(USBRedir.Packet(id: 5, .getConfiguration)).count == 12)
    }

    @Test func bulkPacketsCarryTheHighBitsOfTheirLength() throws {
        let (hostCodec, guestCodec) = try connectedCodecs(guest: USBRedir.Capabilities(rawValue: 0xFF))
        var host = hostCodec
        let header = USBRedir.BulkPacket(endpoint: 0x82, status: .success, length: 0x0002_0010, streamID: 3)

        var data = guestCodec.encode(USBRedir.Packet(id: 1, .bulkPacket(header, data: Data())))

        #expect(data.count == 16 + 10)
        #expect(try host.decode(from: &data)?.message == .bulkPacket(header, data: Data()))
    }

    @Test func optionalFieldsAreLeftOutWithoutTheCapabilities() throws {
        let (hostCodec, _) = try connectedCodecs(guest: [])
        let connect = USBRedir.DeviceConnect(speed: .high, deviceClass: 0, deviceSubclass: 0, deviceProtocol: 0, vendorID: 0x0781, productID: 0x5581, deviceVersionBCD: 0x0100)

        #expect(hostCodec.encode(USBRedir.Packet(.deviceConnect(connect))).count == 12 + 8)
        #expect(hostCodec.encode(USBRedir.Packet(.endpointInfo(.unconfigured))).count == 12 + 96)
    }

    @Test func everyMessageSurvivesARoundTrip() throws {
        let (hostCodec, guestCodec) = try connectedCodecs(guest: USBRedir.Capabilities(rawValue: 0xFF))

        var endpointInfo = USBRedir.EndpointInfo.unconfigured
        endpointInfo.endpoints[USBRedir.endpointIndex(0x82)] = .init(type: .bulk, interval: 0, interface: 0, maxPacketSize: 1024, maxStreams: 32)

        let messages: [USBRedir.Message] = [
            .deviceConnect(.init(speed: .superSpeed, deviceClass: 0, deviceSubclass: 0, deviceProtocol: 0, vendorID: 0x0781, productID: 0x5581, deviceVersionBCD: 0x0100)),
            .deviceDisconnect,
            .interfaceInfo(.init(interfaces: [.init(number: 0, interfaceClass: 8, interfaceSubclass: 6, interfaceProtocol: 0x62)])),
            .endpointInfo(endpointInfo),
            .configurationStatus(.success, configuration: 1),
            .altSettingStatus(.invalid, interface: 2, alt: 0xFF),
            .isoStreamStatus(.stall, endpoint: 0x83),
            .interruptReceivingStatus(.success, endpoint: 0x81),
            .bulkStreamsStatus(.success, endpoints: 0x0004_0002, streamCount: 32),
            .bulkReceivingStatus(.ioError, streamID: 0, endpoint: 0x81),
            .controlPacket(.init(endpoint: 0x80, request: 6, requestType: 0x80, status: .success, value: 0x100, index: 0, length: 3), data: Data([1, 2, 3])),
            .interruptPacket(.init(endpoint: 0x81, status: .success, length: 2), data: Data([4, 5])),
            .isoPacket(.init(endpoint: 0x83, status: .success, length: 1), data: Data([6])),
            .bufferedBulkPacket(.init(streamID: 0, length: 1, endpoint: 0x81, status: .success), data: Data([7])),
        ]

        var guest = guestCodec
        for message in messages {
            var data = hostCodec.encode(USBRedir.Packet(id: 9, message))
            #expect(try guest.decode(from: &data) == USBRedir.Packet(id: 9, message))
            #expect(data.isEmpty)
        }

        let requests: [USBRedir.Message] = [
            .reset,
            .setConfiguration(1),
            .getConfiguration,
            .setAltSetting(interface: 0, alt: 1),
            .getAltSetting(interface: 0),
            .startIsoStream(.init(endpoint: 0x83, packetsPerTransfer: 8, transferCount: 4)),
            .stopIsoStream(endpoint: 0x83),
            .startInterruptReceiving(endpoint: 0x81),
            .stopInterruptReceiving(endpoint: 0x81),
            .allocBulkStreams(endpoints: 0x0004_0002, streamCount: 32),
            .freeBulkStreams(endpoints: 0x0004_0002),
            .cancelDataPacket,
            .filterReject,
            .filterFilter("-1,-1,-1,-1,1"),
            .deviceDisconnectAck,
            .startBulkReceiving(.init(streamID: 0, bytesPerTransfer: 512, endpoint: 0x81, transferCount: 4)),
            .stopBulkReceiving(streamID: 0, endpoint: 0x81),
            .bulkPacket(.init(endpoint: 0x01, status: .success, length: 3, streamID: 0), data: Data([1, 2, 3])),
        ]

        var host = hostCodec
        for message in requests {
            var data = guestCodec.encode(USBRedir.Packet(id: 4, message))
            #expect(try host.decode(from: &data) == USBRedir.Packet(id: 4, message))
        }
    }

    @Test func endpointIndicesPutOutEndpointsFirst() {
        #expect(USBRedir.endpointIndex(0x02) == 2)
        #expect(USBRedir.endpointIndex(0x82) == 18)
        #expect(USBRedir.endpointAddress(atIndex: 18) == 0x82)
        #expect(USBRedir.endpointAddress(atIndex: 2) == 0x02)
    }
}

/// A USB Attached SCSI stick like the SanDisk one Hypervisaur was tried with: interface 0 is Bulk-Only Transport in alternate
/// setting 0 and UAS, with bulk streams, in alternate setting 1.
enum USBTestDescriptors {
    static let device = Data([0x12, 0x01, 0x20, 0x03, 0, 0, 0, 0x09, 0x81, 0x07, 0x81, 0x55, 0x00, 0x01, 1, 2, 3, 1])

    static func endpoint(_ address: UInt8, attributes: UInt8 = 2, maxPacketSize: UInt16 = 1024, streamsExponent: UInt8? = nil) -> [UInt8] {
        var bytes: [UInt8] = [7, 5, address, attributes, UInt8(maxPacketSize & 0xFF), UInt8(maxPacketSize >> 8), 0]
        bytes += [6, 0x30, 15, streamsExponent ?? 0, 0, 0]
        if streamsExponent != nil {
            /// UAS's pipe usage descriptor, which isn't one the parser knows.
            bytes += [4, 0x24, 1, 0]
        }
        return bytes
    }

    /// A UAS drive: bulk-only transport as alternate setting 0, and UAS, with streams, as alternate setting 1.
    static let configuration = massStorageConfiguration(alternateClass: 8, alternateSubclass: 6, alternateProtocol: 0x62)

    /// The same endpoints, with streams in a vendor-specific alternate setting, which the guest is shown.
    static let vendorStreamsConfiguration = massStorageConfiguration(alternateClass: 0xFF, alternateSubclass: 0xFF, alternateProtocol: 0xFF)

    /// What the guest is shown of ``configuration``: only its bulk-only transport.
    static let bulkOnlyConfiguration: Data = {
        let body: [UInt8] = [9, 4, 0, 0, 2, 8, 6, 0x50, 0] + endpoint(0x81) + endpoint(0x02)
        let total = 9 + body.count
        return Data([9, 2, UInt8(total & 0xFF), UInt8(total >> 8), 1, 1, 0, 0x80, 0x70] + body)
    }()

    private static func massStorageConfiguration(alternateClass: UInt8, alternateSubclass: UInt8, alternateProtocol: UInt8) -> Data {
        var body: [UInt8] = []
        body += [9, 4, 0, 0, 2, 8, 6, 0x50, 0]
        body += endpoint(0x81)
        body += endpoint(0x02)
        body += [9, 4, 0, 1, 4, alternateClass, alternateSubclass, alternateProtocol, 0]
        body += endpoint(0x01, streamsExponent: nil)
        body += endpoint(0x82, streamsExponent: 5)
        body += endpoint(0x83, streamsExponent: 5)
        body += endpoint(0x04, streamsExponent: nil)

        let total = 9 + body.count
        return Data([9, 2, UInt8(total & 0xFF), UInt8(total >> 8), 1, 1, 0, 0x80, 0x70] + body)
    }

    /// An audio device, whose streaming interface has no endpoints in alternate setting 0, and in setting 1 an isochronous
    /// out endpoint and the in endpoint that it takes feedback from.
    static let audioConfiguration: Data = {
        var body: [UInt8] = []
        body += [9, 4, 0, 0, 0, 1, 2, 0x20, 0]
        body += [9, 4, 0, 1, 2, 1, 2, 0x20, 0]
        body += [7, 5, 0x01, 0x05, 192, 0, 1]
        body += [7, 5, 0x81, 0x11, 4, 0, 4]
        let total = 9 + body.count
        return Data([9, 2, UInt8(total), 0, 1, 1, 0, 0x80, 50] + body)
    }()

    /// A keyboard with an interrupt in endpoint.
    static let keyboardConfiguration: Data = {
        let body: [UInt8] = [9, 4, 0, 0, 1, 3, 1, 1, 0, 9, 0x21, 0x11, 1, 0, 1, 0x22, 0x3F, 0, 7, 5, 0x81, 3, 8, 0, 10]
        let total = 9 + body.count
        return Data([9, 2, UInt8(total), 0, 1, 1, 0, 0xA0, 50] + body)
    }()
}

struct USBConfigurationLayoutTests {
    @Test func alternateSettingsAndStreamsAreRead() throws {
        let layout = try USBConfigurationLayout(descriptor: USBTestDescriptors.configuration, speed: .superSpeed)

        #expect(layout.configurationValue == 1)
        #expect(layout.interfaces.count == 1)

        let interface = try #require(layout.interface(0))
        #expect(interface.alternateSettings.map(\.interfaceProtocol) == [0x50, 0x62])

        let uas = try #require(interface.alternateSetting(1))
        #expect(uas.endpoints.map(\.address) == [0x01, 0x82, 0x83, 0x04])
        #expect(uas.endpoints.map(\.maxStreams) == [0, 32, 32, 0])
        #expect(uas.endpoints.allSatisfy { $0.type == .bulk && $0.maxPacketSize == 1024 })
    }

    @Test func redirectionInfoDescribesTheSelectedSetting() throws {
        let layout = try USBConfigurationLayout(descriptor: USBTestDescriptors.configuration, speed: .superSpeed)

        let (bot, botEndpoints) = layout.redirectionInfo(alternateSettings: [:])
        #expect(bot.interfaces == [.init(number: 0, interfaceClass: 8, interfaceSubclass: 6, interfaceProtocol: 0x50)])
        #expect(botEndpoints.endpoints[USBRedir.endpointIndex(0x81)].type == .bulk)
        #expect(botEndpoints.endpoints[USBRedir.endpointIndex(0x83)].type == .invalid)
        #expect(botEndpoints.endpoints[USBRedir.endpointIndex(0x00)].type == .control)
        #expect(botEndpoints.endpoints[USBRedir.endpointIndex(0x80)].type == .control)

        let (uas, uasEndpoints) = layout.redirectionInfo(alternateSettings: [0: 1])
        #expect(uas.interfaces.first?.interfaceProtocol == 0x62)
        #expect(uasEndpoints.endpoints[USBRedir.endpointIndex(0x83)].maxStreams == 32)
        #expect(uasEndpoints.endpoints[USBRedir.endpointIndex(0x81)].type == .invalid)
    }

    @Test func highSpeedIsochronousEndpointsCountTheirExtraTransactions() throws {
        var body: [UInt8] = [9, 4, 0, 1, 1, 1, 2, 0, 0]
        body += [7, 5, 0x83, 0x05, 0x00, 0x14, 1]
        let total = 9 + body.count
        let descriptor = Data([9, 2, UInt8(total), 0, 1, 1, 0, 0x80, 50] + body)

        let layout = try USBConfigurationLayout(descriptor: descriptor, speed: .high)

        let endpoint = try #require(layout.interfaces.first?.alternateSettings.first?.endpoints.first)
        #expect(endpoint.maxPacketSize == UInt16(1024 * 3))
    }

    @Test func theGuestIsOnlyShownTheBulkOnlyTransportOfUASDrives() {
        #expect(USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: USBTestDescriptors.configuration) == USBTestDescriptors.bulkOnlyConfiguration)
    }

    @Test(arguments: [USBTestDescriptors.keyboardConfiguration, USBTestDescriptors.vendorStreamsConfiguration, USBTestDescriptors.bulkOnlyConfiguration])
    func otherConfigurationsAreShownAsTheyAre(_ descriptor: Data) {
        #expect(USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: descriptor) == descriptor)
    }

    @Test func uasDrivesWithoutBulkOnlyTransportKeepUAS() {
        var descriptor = [UInt8](USBTestDescriptors.configuration)
        /// Makes the first setting UAS too, which the device starts in, so it can't be hidden. The second still can.
        descriptor[9 + 7] = 0x62

        let shown = [UInt8](USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: Data(descriptor)))
        #expect(shown.count == USBTestDescriptors.bulkOnlyConfiguration.count)
        #expect(shown[9 + 7] == 0x62)
    }

    @Test func damagedDescriptorsAreShownAsTheyAre() {
        var descriptor = [UInt8](USBTestDescriptors.configuration)
        descriptor[9 + 9] = 200

        #expect(USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: Data(descriptor)) == Data(descriptor))
    }

    @Test func damagedDescriptorsAreRejected() {
        var descriptor = [UInt8](USBTestDescriptors.configuration)
        descriptor[9] = 0

        #expect(throws: Failure.self) {
            try USBConfigurationLayout(descriptor: Data(descriptor), speed: .superSpeed)
        }
    }
}

// MARK: - Host

/// A device whose transfers are completed by the test.
private final class FakeRedirectedDevice: USBRedirectedDevice {
    let queue: DispatchQueue
    let speed = USBRedir.Speed.superSpeed
    let deviceDescriptor = USBTestDescriptors.device
    var configurations: [UInt8: Data] = [1: USBTestDescriptors.configuration]
    var configurationValue: UInt8 = 0

    struct Transfer {
        var endpoint: UInt8
        var streamID: UInt32
        var setup: USBControlSetup?
        var data: Data
        var length: Int
        var completion: (USBTransferResult) -> Void
    }

    struct IsochronousTransfer {
        var endpoint: UInt8
        var request: USBIsochronousRequest
        var completion: (USBIsochronousResult) -> Void
    }

    var transfers = [Transfer]()
    var isochronousTransfers = [IsochronousTransfer]()
    var calls = [String]()
    /// What control requests read, keyed by request.
    var controlResponses = [UInt8: Data]()

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func configurationDescriptor(value: UInt8) -> Data? {
        configurations[value]
    }

    func configurationDescriptor(index: UInt8) -> Data? {
        let values = configurations.keys.sorted()
        return Int(index) < values.count ? configurations[values[Int(index)]] : nil
    }

    func configure(_ value: UInt8) throws {
        calls.append("configure \(value)")
        abortAll()
        configurationValue = value
    }

    func selectAlternateSetting(_ alternateSetting: UInt8, interface: UInt8) throws {
        calls.append("alt \(interface) \(alternateSetting)")
    }

    func controlTransfer(_ setup: USBControlSetup, data: Data, completion: @escaping (USBTransferResult) -> Void) {
        if let response = controlResponses[setup.request] {
            let data = response.prefix(Int(setup.length))
            queue.async { completion(USBTransferResult(outcome: .completed, data: Data(data), bytesTransferred: data.count)) }
        } else {
            transfers.append(Transfer(endpoint: 0, streamID: 0, setup: setup, data: data, length: Int(setup.length), completion: completion))
        }
    }

    func transfer(endpoint: UInt8, streamID: UInt32, data: Data, length: Int, completion: @escaping (USBTransferResult) -> Void) {
        transfers.append(Transfer(endpoint: endpoint, streamID: streamID, setup: nil, data: data, length: length, completion: completion))
    }

    func isochronousTransfer(endpoint: UInt8, request: USBIsochronousRequest, completion: @escaping (USBIsochronousResult) -> Void) {
        isochronousTransfers.append(IsochronousTransfer(endpoint: endpoint, request: request, completion: completion))
    }

    func abortTransfers(endpoint: UInt8) {
        calls.append("abort \(String(endpoint, radix: 16))")
        let aborted = transfers.filter { $0.endpoint == endpoint }
        transfers.removeAll { $0.endpoint == endpoint }
        for transfer in aborted {
            queue.async { transfer.completion(.failure(.aborted)) }
        }
        abortIsochronousTransfers { $0.endpoint == endpoint }
    }

    private func abortAll() {
        let aborted = transfers
        transfers.removeAll()
        for transfer in aborted {
            queue.async { transfer.completion(.failure(.aborted)) }
        }
        abortIsochronousTransfers { _ in true }
    }

    private func abortIsochronousTransfers(where isAborted: (IsochronousTransfer) -> Bool) {
        let aborted = isochronousTransfers.filter(isAborted)
        isochronousTransfers.removeAll(where: isAborted)
        for transfer in aborted {
            queue.async { transfer.completion(.failure(.aborted)) }
        }
    }

    /// Completes the oldest isochronous transfer of the endpoint.
    func completeIsochronous(endpoint: UInt8, _ result: USBIsochronousResult) {
        guard let index = isochronousTransfers.firstIndex(where: { $0.endpoint == endpoint }) else {
            Issue.record("No isochronous transfer to endpoint \(endpoint) is pending")
            return
        }
        let transfer = isochronousTransfers.remove(at: index)
        queue.async { transfer.completion(result) }
    }

    func clearStall(endpoint: UInt8) throws {
        calls.append("clear \(String(endpoint, radix: 16))")
    }

    func enableStreams(endpoint: UInt8) throws {
        calls.append("streams \(String(endpoint, radix: 16))")
    }

    func disableStreams(endpoint: UInt8) throws {
        calls.append("no streams \(String(endpoint, radix: 16))")
    }

    func close() {
        calls.append("close")
    }

    /// Completes the oldest transfer to the endpoint.
    func complete(endpoint: UInt8, _ result: USBTransferResult) {
        guard let index = transfers.firstIndex(where: { $0.endpoint == endpoint }) else {
            Issue.record("No transfer to endpoint \(endpoint) is pending")
            return
        }
        let transfer = transfers.remove(at: index)
        queue.async { transfer.completion(result) }
    }
}

private final class ClosingObserver {
    var didClose = false
    var error: Error?
}

/// QEMU's side of a redirection connection.
private final class FakeRedirGuest {
    let socket: OwnedFileDescriptor
    var codec = USBRedir.Codec(localCapabilities: USBRedir.Capabilities(rawValue: 0xFF))
    private var buffer = Data()

    init(socket: OwnedFileDescriptor) throws {
        self.socket = socket
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(socket.rawValue, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw POSIXError.current
        }
    }

    func send(_ packet: USBRedir.Packet) throws {
        let data = codec.encode(packet)
        let written = data.withUnsafeBytes { write(socket.rawValue, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError.current }
    }

    func receive() throws -> USBRedir.Packet {
        while true {
            if let packet = try codec.decode(from: &buffer) { return packet }

            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = bytes.withUnsafeMutableBytes { read(socket.rawValue, $0.baseAddress, $0.count) }
            guard count > 0 else { throw Failure("The host didn’t send anything.") }
            buffer.append(contentsOf: bytes[0..<count])
        }
    }

    func receive(_ count: Int) throws -> [USBRedir.Message] {
        try (0..<count).map { _ in try receive().message }
    }

    /// Says hello and reads the host's hello, interface and endpoint info, and device connect.
    func connect() throws -> [USBRedir.Message] {
        try send(USBRedir.Packet(.hello(version: "test guest", capabilities: codec.localCapabilities)))
        return try receive(4)
    }
}

@Suite(.serialized)
struct USBRedirHostTests {
    private let queue = DispatchQueue(label: "USBRedirHostTests")

    private func makeHost(
        configurationValue: UInt8 = 0,
        configuration: Data = USBTestDescriptors.configuration
    ) throws -> (USBRedirHost, FakeRedirectedDevice, FakeRedirGuest) {
        let device = FakeRedirectedDevice(queue: queue)
        device.configurations[1] = configuration
        device.configurationValue = configurationValue
        let (local, remote) = try OwnedFileDescriptor.socketPair()
        let host = USBRedirHost(device: device, socket: local, queue: queue, logger: Logger(subsystem: "Tests", category: "USBRedirHost"))
        try queue.sync { try host.start() }
        return (host, device, try FakeRedirGuest(socket: remote))
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(execute: body)
    }

    @Test func theDeviceIsDescribedBeforeItConnects() throws {
        let (host, _, guest) = try makeHost()
        defer { onQueue { host.stop() } }

        let messages = try guest.connect()

        #expect(messages[0] == .hello(version: USBRedir.versionString, capabilities: USBRedirHost.capabilities))
        #expect(messages[1] == .interfaceInfo(.init(interfaces: [])))
        #expect(messages[2] == .endpointInfo(.unconfigured))
        #expect(messages[3] == .deviceConnect(.init(
            speed: .superSpeed, deviceClass: 0, deviceSubclass: 0, deviceProtocol: 0,
            vendorID: 0x0781, productID: 0x5581, deviceVersionBCD: 0x0100
        )))
    }

    @Test func aConfiguredDeviceDescribesItsConfiguration() throws {
        let (host, _, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }

        let messages = try guest.connect()

        guard case .interfaceInfo(let info) = messages[1] else { throw Failure("Expected interface info, got \(messages[1])") }
        #expect(info.interfaces.map(\.interfaceProtocol) == [0x50])
    }

    @Test func settingTheConfigurationDescribesItBeforeReplying() throws {
        let (host, device, guest) = try makeHost(configuration: USBTestDescriptors.keyboardConfiguration)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(id: 3, .setConfiguration(1)))
        let messages = try guest.receive(3)

        guard case .interfaceInfo = messages[0], case .endpointInfo(let endpoints) = messages[1] else {
            throw Failure("Expected interface and endpoint info, got \(messages)")
        }
        #expect(endpoints.endpoints[USBRedir.endpointIndex(0x81)].type == .interrupt)
        #expect(messages[2] == .configurationStatus(.success, configuration: 1))
        #expect(onQueue { device.calls } == ["configure 1"])

        /// The same configuration again needs nothing from the device.
        try guest.send(USBRedir.Packet(id: 4, .setConfiguration(1)))
        #expect(try guest.receive().message == .configurationStatus(.success, configuration: 1))
        #expect(onQueue { device.calls } == ["configure 1"])
    }

    @Test func drivesHaveTheirMediaLoadedBeforeTheGuestIsTold() throws {
        let (host, device, guest) = try makeHost()
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(id: 3, .setConfiguration(1)))

        /// The drive doesn't say how many units it has, so it has one.
        try waitForTransfer(on: 0, of: device)
        let maxLUN = try #require(onQueue { device.transfers.first?.setup })
        #expect(maxLUN == USBControlSetup(requestType: 0xA1, request: 0xFE, value: 0, index: 0, length: 1))
        onQueue { device.complete(endpoint: 0, .failure(.stalled)) }

        try waitForTransfer(on: 0x02, of: device)
        #expect(onQueue { device.transfers.first?.data } == USBMassStorageMediaLoader.startUnitCommand(tag: 1, unit: 0))
        onQueue { device.complete(endpoint: 0x02, USBTransferResult(outcome: .completed, data: Data(), bytesTransferred: 31)) }

        /// A drive may stall before its status.
        try waitForTransfer(on: 0x81, of: device)
        onQueue { device.complete(endpoint: 0x81, .failure(.stalled)) }
        try waitForTransfer(on: 0x81, of: device)
        let status = Data([0x55, 0x53, 0x42, 0x53, 1, 0, 0, 0, 0, 0, 0, 0, 1])
        onQueue { device.complete(endpoint: 0x81, USBTransferResult(outcome: .completed, data: status, bytesTransferred: 13)) }

        let messages = try guest.receive(3)
        guard case .interfaceInfo = messages[0], case .endpointInfo = messages[1] else {
            throw Failure("Expected interface and endpoint info, got \(messages)")
        }
        #expect(messages[2] == .configurationStatus(.success, configuration: 1))
        #expect(onQueue { device.calls } == ["configure 1", "clear 81"])

        /// The media are only loaded the first time.
        try guest.send(USBRedir.Packet(id: 4, .setConfiguration(0)))
        _ = try guest.receive(3)
        try guest.send(USBRedir.Packet(id: 5, .setConfiguration(1)))
        #expect(try guest.receive(3).last == .configurationStatus(.success, configuration: 1))
        #expect(onQueue { device.transfers.isEmpty })
    }

    @Test func theCommandThatLoadsMediaIsABulkOnlyStartUnit() {
        let command = [UInt8](USBMassStorageMediaLoader.startUnitCommand(tag: 0x0102_0304, unit: 2))

        #expect(command.count == 31)
        #expect(command[0..<4] == [0x55, 0x53, 0x42, 0x43])
        #expect(command[4..<8] == [0x04, 0x03, 0x02, 0x01])
        #expect(command[8..<15] == [0, 0, 0, 0, 0, 2, 6])
        #expect(command[15..<21] == [0x1B, 0, 0, 0, 0x03, 0])
        #expect(command[21...].allSatisfy { $0 == 0 })
    }

    @Test func onlyBulkOnlySCSIInterfacesHaveMediaToLoad() throws {
        let drive = try USBConfigurationLayout(descriptor: USBTestDescriptors.configuration, speed: .superSpeed)
        #expect(USBMassStorageMediaLoader.targets(in: drive) == [.init(interfaceNumber: 0, inEndpoint: 0x81, outEndpoint: 0x02)])

        let keyboard = try USBConfigurationLayout(descriptor: USBTestDescriptors.keyboardConfiguration, speed: .full)
        #expect(USBMassStorageMediaLoader.targets(in: keyboard).isEmpty)
    }

    @Test func alternateSettingsChangeTheEndpoints() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1, configuration: USBTestDescriptors.vendorStreamsConfiguration)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(id: 5, .setAltSetting(interface: 0, alt: 1)))
        let messages = try guest.receive(3)

        guard case .endpointInfo(let endpoints) = messages[1] else { throw Failure("Expected endpoint info, got \(messages)") }
        #expect(endpoints.endpoints[USBRedir.endpointIndex(0x83)].maxStreams == 32)
        #expect(messages[2] == .altSettingStatus(.success, interface: 0, alt: 1))
        #expect(onQueue { device.calls } == ["alt 0 1"])

        try guest.send(USBRedir.Packet(id: 6, .setAltSetting(interface: 0, alt: 7)))
        #expect(try guest.receive().message == .altSettingStatus(.invalid, interface: 0, alt: 1))

        try guest.send(USBRedir.Packet(id: 7, .getAltSetting(interface: 0)))
        #expect(try guest.receive().message == .altSettingStatus(.success, interface: 0, alt: 1))
    }

    @Test func controlTransfersReadFromTheDevice() throws {
        let (host, device, guest) = try makeHost()
        defer { onQueue { host.stop() } }
        _ = try guest.connect()
        onQueue { device.controlResponses[6] = USBTestDescriptors.device }

        let request = USBRedir.ControlPacket(endpoint: 0x80, request: 6, requestType: 0x80, status: .success, value: 0x100, index: 0, length: 64)
        try guest.send(USBRedir.Packet(id: 11, .controlPacket(request, data: Data())))
        let reply = try guest.receive()

        var expected = request
        expected.length = 18
        #expect(reply == USBRedir.Packet(id: 11, .controlPacket(expected, data: USBTestDescriptors.device)))
    }

    @Test(arguments: [9, 255])
    func uasDrivesAreDescribedAsBulkOnlyDrives(length: UInt16) throws {
        let (host, device, guest) = try makeHost()
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        let request = USBRedir.ControlPacket(endpoint: 0x80, request: 6, requestType: 0x80, status: .success, value: 0x200, index: 0, length: length)
        try guest.send(USBRedir.Packet(id: 13, .controlPacket(request, data: Data())))

        let shown = USBTestDescriptors.bulkOnlyConfiguration.prefix(Int(length))
        var expected = request
        expected.length = UInt16(shown.count)
        #expect(try guest.receive() == USBRedir.Packet(id: 13, .controlPacket(expected, data: Data(shown))))
        #expect(onQueue { device.transfers.isEmpty })
    }

    @Test func theUASSettingCantBeSelected() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(id: 14, .setAltSetting(interface: 0, alt: 1)))
        #expect(try guest.receive().message == .altSettingStatus(.invalid, interface: 0, alt: 0))
        #expect(onQueue { device.calls }.isEmpty)
    }

    @Test func clearingAHaltGoesThroughTheMac() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        let request = USBRedir.ControlPacket(endpoint: 0x00, request: 1, requestType: 0x02, status: .success, value: 0, index: 0x81, length: 0)
        try guest.send(USBRedir.Packet(id: 12, .controlPacket(request, data: Data())))

        #expect(try guest.receive() == USBRedir.Packet(id: 12, .controlPacket(request, data: Data())))
        #expect(onQueue { device.calls } == ["clear 81"])
    }

    @Test func bulkTransfersReplyWithWhatWasRead() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        let request = USBRedir.BulkPacket(endpoint: 0x81, status: .success, length: 512, streamID: 0)
        try guest.send(USBRedir.Packet(id: 20, .bulkPacket(request, data: Data())))
        try waitUntil { device.transfers.count == 1 }

        onQueue {
            #expect(device.transfers.first?.length == 512)
            device.complete(endpoint: 0x81, USBTransferResult(outcome: .completed, data: Data([1, 2, 3, 0]), bytesTransferred: 3))
        }

        var expected = request
        expected.length = 3
        #expect(try guest.receive() == USBRedir.Packet(id: 20, .bulkPacket(expected, data: Data([1, 2, 3]))))
    }

    @Test func bulkTransfersToEndpointsThatArentInUseAreInvalid() throws {
        let (host, _, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        let request = USBRedir.BulkPacket(endpoint: 0x83, status: .success, length: 512, streamID: 0)
        try guest.send(USBRedir.Packet(id: 21, .bulkPacket(request, data: Data())))

        var expected = request
        expected.status = .invalid
        expected.length = 0
        #expect(try guest.receive() == USBRedir.Packet(id: 21, .bulkPacket(expected, data: Data())))
    }

    @Test func cancellingATransferResubmitsTheOthersOnItsEndpoint() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        let first = USBRedir.BulkPacket(endpoint: 0x81, status: .success, length: 512, streamID: 0)
        try guest.send(USBRedir.Packet(id: 30, .bulkPacket(first, data: Data())))
        try guest.send(USBRedir.Packet(id: 31, .bulkPacket(first, data: Data())))
        try waitUntil { device.transfers.count == 2 }

        try guest.send(USBRedir.Packet(id: 30, .cancelDataPacket))

        var cancelled = first
        cancelled.status = .cancelled
        cancelled.length = 0
        #expect(try guest.receive() == USBRedir.Packet(id: 30, .bulkPacket(cancelled, data: Data())))

        /// The second transfer was aborted with the first, and submitted again.
        try waitUntil { device.transfers.count == 1 }
        onQueue { device.complete(endpoint: 0x81, USBTransferResult(outcome: .completed, data: Data([9]), bytesTransferred: 1)) }

        var completed = first
        completed.length = 1
        #expect(try guest.receive() == USBRedir.Packet(id: 31, .bulkPacket(completed, data: Data([9]))))
    }

    @Test func interruptEndpointsAreReadContinuously() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1, configuration: USBTestDescriptors.keyboardConfiguration)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(id: 40, .startInterruptReceiving(endpoint: 0x81)))
        #expect(try guest.receive() == USBRedir.Packet(id: 40, .interruptReceivingStatus(.success, endpoint: 0x81)))
        try waitUntil { device.transfers.count == USBRedirHost.interruptTransferCount }
        #expect(onQueue { device.transfers.allSatisfy { $0.length == 8 } })

        onQueue { device.complete(endpoint: 0x81, USBTransferResult(outcome: .completed, data: Data([0, 0, 4, 0, 0, 0, 0, 0]), bytesTransferred: 8)) }
        let report = try guest.receive()
        #expect(report.id == 0)
        #expect(report.message == .interruptPacket(.init(endpoint: 0x81, status: .success, length: 8), data: Data([0, 0, 4, 0, 0, 0, 0, 0])))

        /// Another transfer takes the completed one's place.
        try waitUntil { device.transfers.count == USBRedirHost.interruptTransferCount }

        try guest.send(USBRedir.Packet(id: 41, .stopInterruptReceiving(endpoint: 0x81)))
        #expect(try guest.receive() == USBRedir.Packet(id: 41, .interruptReceivingStatus(.success, endpoint: 0x81)))
        try waitUntil { device.transfers.isEmpty }
    }

    @Test func bulkStreamsAreOnlyAllocatedOnEndpointsThatHaveThem() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1, configuration: USBTestDescriptors.vendorStreamsConfiguration)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()
        try guest.send(USBRedir.Packet(id: 1, .setAltSetting(interface: 0, alt: 1)))
        _ = try guest.receive(3)

        let mask = UInt32(1 << USBRedir.endpointIndex(0x82) | 1 << USBRedir.endpointIndex(0x83))
        try guest.send(USBRedir.Packet(id: 50, .allocBulkStreams(endpoints: mask, streamCount: 32)))
        #expect(try guest.receive().message == .bulkStreamsStatus(.success, endpoints: mask, streamCount: 32))
        #expect(onQueue { device.calls.filter { $0.hasPrefix("streams") }.sorted() } == ["streams 82", "streams 83"])

        let tooMany = UInt32(1 << USBRedir.endpointIndex(0x01))
        try guest.send(USBRedir.Packet(id: 51, .allocBulkStreams(endpoints: tooMany, streamCount: 4)))
        #expect(try guest.receive().message == .bulkStreamsStatus(.invalid, endpoints: tooMany, streamCount: 0))
    }

    @Test func resetUnconfiguresTheDeviceOnce() throws {
        let (host, device, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        try guest.send(USBRedir.Packet(.reset))
        #expect(try guest.receive(2) == [.interfaceInfo(.init(interfaces: [])), .endpointInfo(.unconfigured)])

        try guest.send(USBRedir.Packet(.reset))
        try guest.send(USBRedir.Packet(id: 60, .getConfiguration))
        #expect(try guest.receive().message == .configurationStatus(.success, configuration: 0))
        #expect(onQueue { device.calls } == ["configure 0"])
    }

    @Test func unpluggingTheDeviceDisconnectsIt() throws {
        let (host, _, guest) = try makeHost(configurationValue: 1)
        defer { onQueue { host.stop() } }
        _ = try guest.connect()

        onQueue { host.deviceDidDisconnect() }
        #expect(try guest.receive().message == .deviceDisconnect)

        try guest.send(USBRedir.Packet(id: 70, .setConfiguration(1)))
        #expect(try guest.receive().message == .configurationStatus(.ioError, configuration: 1))
    }

    @Test func theHostClosesWhenQEMUDoes() throws {
        let (host, _, guest) = try makeHost()
        /// Only used on the queue, which the host calls back on.
        let closing = ClosingObserver()
        onQueue {
            host.onClose = { error in
                closing.didClose = true
                closing.error = error
            }
        }
        _ = try guest.connect()

        shutdown(guest.socket.rawValue, SHUT_RDWR)

        try waitUntil { closing.didClose }
        #expect(onQueue { closing.error } == nil, "QEMU closing the connection is how it normally ends")
    }

    // MARK: Isochronous Streams

    /// A host for the audio device, with its streaming setting selected.
    private func makeAudioHost() throws -> (USBRedirHost, FakeRedirectedDevice, FakeRedirGuest) {
        let (host, device, guest) = try makeHost(configurationValue: 1, configuration: USBTestDescriptors.audioConfiguration)
        _ = try guest.connect()
        try guest.send(USBRedir.Packet(id: 1, .setAltSetting(interface: 0, alt: 1)))
        _ = try guest.receive(3)
        return (host, device, guest)
    }

    private func startStream(_ endpoint: UInt8, packetsPerTransfer: UInt8, transferCount: UInt8, guest: FakeRedirGuest) throws {
        let start = USBRedir.StartIsoStream(endpoint: endpoint, packetsPerTransfer: packetsPerTransfer, transferCount: transferCount)
        try guest.send(USBRedir.Packet(id: 9, .startIsoStream(start)))
        #expect(try guest.receive() == USBRedir.Packet(id: 9, .isoStreamStatus(.success, endpoint: endpoint)))
    }

    private func sendAudio(_ bytes: [UInt8], guest: FakeRedirGuest) throws {
        for byte in bytes {
            let header = USBRedir.StreamPacket(endpoint: 0x01, status: .success, length: 1)
            try guest.send(USBRedir.Packet(.isoPacket(header, data: Data([byte]))))
        }
        /// The host answers in order, so once this is answered, it's taken the packets.
        try guest.send(USBRedir.Packet(id: 99, .getConfiguration))
        #expect(try guest.receive().message == .configurationStatus(.success, configuration: 1))
    }

    private func sentAudio(_ device: FakeRedirectedDevice) -> [[UInt8]] {
        onQueue {
            device.isochronousTransfers.compactMap { transfer in
                guard case .send(let packets) = transfer.request else { return nil }
                return packets.flatMap { [UInt8]($0) }
            }
        }
    }

    private static let completedSend = USBIsochronousResult(outcome: .completed, packets: [])

    @Test func feedbackIsStreamedToQEMU() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }

        try startStream(0x81, packetsPerTransfer: 2, transferCount: 3, guest: guest)
        try waitUntil { device.isochronousTransfers.count == 3 }
        #expect(onQueue { device.isochronousTransfers.map(\.request) } == Array(repeating: .receive(packets: 2, length: 4), count: 3))

        onQueue {
            device.completeIsochronous(endpoint: 0x81, USBIsochronousResult(outcome: .completed, packets: [
                .init(outcome: .completed, data: Data([1, 2, 3, 4])),
                .init(outcome: .failed, data: Data()),
            ]))
        }

        #expect(try guest.receive(2) == [
            .isoPacket(.init(endpoint: 0x81, status: .success, length: 4), data: Data([1, 2, 3, 4])),
            .isoPacket(.init(endpoint: 0x81, status: .ioError, length: 0), data: Data()),
        ])
        /// The transfer goes back in the queue.
        try waitUntil { device.isochronousTransfers.count == 3 }

        try guest.send(USBRedir.Packet(id: 10, .stopIsoStream(endpoint: 0x81)))
        #expect(try guest.receive() == USBRedir.Packet(id: 10, .isoStreamStatus(.success, endpoint: 0x81)))
        #expect(onQueue { device.isochronousTransfers.isEmpty && device.calls.contains("abort 81") })
    }

    @Test func audioIsSentOnceHalfOfTheBufferIsFull() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x01, packetsPerTransfer: 2, transferCount: 4, guest: guest)

        try sendAudio([1, 2, 3], guest: guest)
        #expect(sentAudio(device).isEmpty)

        try sendAudio([4], guest: guest)
        #expect(sentAudio(device) == [[1, 2], [3, 4]])

        /// From then on, each transfer is sent as soon as it's full.
        try sendAudio([5, 6], guest: guest)
        #expect(sentAudio(device) == [[1, 2], [3, 4], [5, 6]])
    }

    @Test func runningOutMakesTheStreamWaitForMoreAudio() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x01, packetsPerTransfer: 2, transferCount: 4, guest: guest)
        try sendAudio([1, 2, 3, 4], guest: guest)

        for _ in 0..<2 {
            onQueue { device.completeIsochronous(endpoint: 0x01, Self.completedSend) }
        }

        /// Half as much again has to build up as at the start.
        try sendAudio([5, 6, 7, 8, 9], guest: guest)
        #expect(sentAudio(device).isEmpty)
        try sendAudio([10], guest: guest)
        #expect(sentAudio(device) == [[5, 6], [7, 8], [9, 10]])
    }

    @Test func aDeviceThatsAboutToRunOutGetsWhatThereIs() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x01, packetsPerTransfer: 4, transferCount: 2, guest: guest)
        try sendAudio([1, 2, 3, 4, 5, 6], guest: guest)
        #expect(sentAudio(device) == [[1, 2, 3, 4]])

        onQueue { device.completeIsochronous(endpoint: 0x01, Self.completedSend) }

        try waitUntil { !device.isochronousTransfers.isEmpty }
        #expect(sentAudio(device) == [[5, 6]])
    }

    @Test func audioIsDroppedWhenTheGuestGetsTooFarAhead() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x01, packetsPerTransfer: 1, transferCount: 4, guest: guest)

        try sendAudio([1, 2, 3, 4, 5, 6], guest: guest)
        #expect(sentAudio(device) == [[1], [2], [3], [4], [5], [6]])

        /// Three times as much as the stream started with is with the device, so these are dropped until it's back to
        /// where it started.
        try sendAudio([7, 8, 9, 10], guest: guest)
        onQueue { device.completeIsochronous(endpoint: 0x01, Self.completedSend) }
        try sendAudio([11], guest: guest)
        #expect(sentAudio(device) == [[2], [3], [4], [5], [6], [11]])
    }

    @Test(arguments: [
        (USBRedir.Speed.high, UInt8(1), 8000),
        (.superSpeed, 4, 1000),
        (.full, 1, 1000),
        (.full, 3, 250),
    ])
    func isochronousEndpointsMoveAPacketEachInterval(speed: USBRedir.Speed, interval: UInt8, packetsPerSecond: Int) {
        #expect(USBRedirHost.isochronousPacketsPerSecond(interval: interval, speed: speed) == packetsPerSecond)
    }

    @Test func aStalledStreamIsClearedAndStartedAgain() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x81, packetsPerTransfer: 1, transferCount: 2, guest: guest)
        try waitUntil { device.isochronousTransfers.count == 2 }

        onQueue { device.completeIsochronous(endpoint: 0x81, .failure(.stalled)) }

        try waitUntil { device.calls.contains("clear 81") }
        try waitUntil { device.isochronousTransfers.count == 2 }
        #expect(onQueue { device.calls } == ["alt 0 1", "abort 81", "clear 81"])
    }

    @Test func aStreamThatKeepsFailingStops() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x81, packetsPerTransfer: 1, transferCount: 1, guest: guest)

        for attempt in 1...8 {
            try waitUntil { device.isochronousTransfers.count == 1 }
            onQueue { device.completeIsochronous(endpoint: 0x81, .failure(.failed)) }
            if attempt < 8 {
                #expect(try guest.receive().message == .isoPacket(.init(endpoint: 0x81, status: .ioError, length: 0), data: Data()))
            }
        }

        /// QEMU starts it again when the guest next uses the endpoint.
        #expect(try guest.receive().message == .isoStreamStatus(.stall, endpoint: 0x81))
        try startStream(0x81, packetsPerTransfer: 1, transferCount: 1, guest: guest)
    }

    @Test func streamsOnlyRunOnIsochronousEndpoints() throws {
        let (host, _, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }

        let bulk = USBRedir.StartIsoStream(endpoint: 0x82, packetsPerTransfer: 1, transferCount: 1)
        try guest.send(USBRedir.Packet(id: 11, .startIsoStream(bulk)))
        #expect(try guest.receive() == USBRedir.Packet(id: 11, .isoStreamStatus(.stall, endpoint: 0x82)))

        let header = USBRedir.StreamPacket(endpoint: 0x01, status: .success, length: 1)
        try guest.send(USBRedir.Packet(id: 12, .isoPacket(header, data: Data([1]))))
        #expect(try guest.receive() == USBRedir.Packet(id: 12, .isoStreamStatus(.invalid, endpoint: 0x01)))
    }

    @Test func changingTheAlternateSettingStopsItsStreams() throws {
        let (host, device, guest) = try makeAudioHost()
        defer { onQueue { host.stop() } }
        try startStream(0x81, packetsPerTransfer: 1, transferCount: 2, guest: guest)
        try waitUntil { device.isochronousTransfers.count == 2 }

        try guest.send(USBRedir.Packet(id: 13, .setAltSetting(interface: 0, alt: 0)))
        #expect(try guest.receive(3).last == .altSettingStatus(.success, interface: 0, alt: 0))
        #expect(onQueue { device.isochronousTransfers.isEmpty && device.calls.contains("abort 81") })
    }

    private func waitForTransfer(on endpoint: UInt8, of device: FakeRedirectedDevice) throws {
        try waitUntil { device.transfers.contains { $0.endpoint == endpoint } }
    }

    /// Waits for something that happens on the queue.
    private func waitUntil(_ condition: () -> Bool) throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !onQueue(condition) {
            guard ContinuousClock.now < deadline else { throw Failure("Timed out waiting for the host.") }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}
