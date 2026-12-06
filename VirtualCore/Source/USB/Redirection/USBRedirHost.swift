import Foundation
import OSLog

/// Makes a USB device available to QEMU's `usb-redir` device, as the usb-host side of the usbredir protocol, over a connected
/// socket. Everything happens on its queue, which must be the one the device calls back on.
///
/// QEMU handles addressing itself, and turns the guest's `SET_CONFIGURATION` and `SET_INTERFACE` requests into packets, so
/// that the device's configuration is selected here. Isochronous endpoints aren't supported: starting a stream on one fails.
final class USBRedirHost: @unchecked Sendable {
    /// Bulk receiving and filters are left out. QEMU only uses bulk receiving for a few serial adapters, which work without it.
    static let capabilities: USBRedir.Capabilities = [
        .bulkStreams,
        .connectDeviceVersion,
        .deviceDisconnectAck,
        .endpointInfoMaxPacketSize,
        .ids64Bit,
        .bulkLength32Bit,
    ]

    /// How many transfers are kept waiting on an interrupt endpoint that's being read, so that none of its data is missed.
    static let interruptTransferCount = 4

    let queue: DispatchQueue
    private let device: USBRedirectedDevice
    private let socket: OwnedFileDescriptor
    private let logger: Logger

    /// Called on the queue once the connection ends, with an error unless ``stop()`` or QEMU ended it normally.
    var onClose: ((Error?) -> Void)?

    private var codec = USBRedir.Codec(localCapabilities: USBRedirHost.capabilities)
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var isWriteSourceResumed = false
    private var readBuffer = [UInt8](repeating: 0, count: 256 * 1024)
    private var inbox = Data()
    private var outbox = Data()
    private var isClosed = false

    private var isConnected = false
    private var isDisconnected = false
    /// Set when the device has been reset and nothing has used it since, so that consecutive resets do nothing.
    private var isFreshlyReset = false
    /// Set once the media of the device's drives have been loaded. See ``USBMassStorageMediaLoader``.
    private var hasLoadedMedia = false
    /// Changes whenever the configuration is loaded, so that work that finishes later can tell whether it still applies.
    private var configurationGeneration = 0
    private lazy var mediaLoader = USBMassStorageMediaLoader(device: device, queue: queue, logger: logger)

    private var layout: USBConfigurationLayout?
    private var alternateSettings = [UInt8: UInt8]()
    private var endpointInfo = USBRedir.EndpointInfo.unconfigured
    private var streamEndpoints = Set<UInt8>()

    private struct PendingTransfer {
        enum Kind {
            case control(USBRedir.ControlPacket, USBControlSetup, Data)
            case bulk(USBRedir.BulkPacket, Data)
            case interrupt(USBRedir.StreamPacket, Data)
        }

        var id: UInt64
        var kind: Kind
        /// The endpoint whose transfers are aborted to cancel this one: 0 for control transfers.
        var endpoint: UInt8
        var isCancelled = false
        /// Set when another transfer to the same endpoint was cancelled, which aborted this one as well, so that it's
        /// submitted again instead of failing.
        var resubmitsIfAborted = false

        /// Describes the transfer in the debug log.
        var summary: String {
            switch kind {
            case .control(_, let setup, _):
                String(format: "control %02X %02X value %04X index %04X length %d", setup.requestType, setup.request, setup.value, setup.index, setup.length)
            case .bulk(let header, let data):
                "bulk stream \(header.streamID), \(USBRedir.isInput(header.endpoint) ? header.length : UInt32(data.count)) bytes"
            case .interrupt(_, let data):
                "interrupt, \(data.count) bytes"
            }
        }
    }

    private var pendingTransfers = [UInt64: PendingTransfer]()
    private var nextTransferToken: UInt64 = 0

    private struct InterruptReceiver {
        var generation: UInt64
        var nextPacketID: UInt64 = 0
    }

    private var interruptReceivers = [UInt8: InterruptReceiver]()
    private var nextReceiverGeneration: UInt64 = 0

    private var isochronousStreams = [UInt8: USBIsochronousStream]()

    init(device: USBRedirectedDevice, socket: OwnedFileDescriptor, queue: DispatchQueue, logger: Logger) {
        self.device = device
        self.socket = socket
        self.queue = queue
        self.logger = logger
    }

    /// Says hello and starts serving the device. Call it on the queue.
    func start() throws {
        dispatchPrecondition(condition: .onQueue(queue))

        let flags = fcntl(socket.rawValue, F_GETFL)
        guard flags >= 0, fcntl(socket.rawValue, F_SETFL, flags | O_NONBLOCK) == 0 else { throw POSIXError.current }
        var noSignal: Int32 = 1
        guard setsockopt(socket.rawValue, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError.current
        }

        let readSource = DispatchSource.makeReadSource(fileDescriptor: socket.rawValue, queue: queue)
        readSource.setEventHandler { [weak self] in self?.readAvailableData() }
        self.readSource = readSource

        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: socket.rawValue, queue: queue)
        writeSource.setEventHandler { [weak self] in self?.flush() }
        self.writeSource = writeSource

        readSource.resume()

        if device.configurationValue != 0 {
            loadConfiguration(device.configurationValue)
        }

        send(USBRedir.Packet(.hello(version: USBRedir.versionString, capabilities: Self.capabilities)))
    }

    /// Stops serving the device, without telling QEMU, and aborts every transfer. Call it on the queue.
    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        close(error: nil)
    }

    /// Tells QEMU that the device is gone, when it's been unplugged. Call it on the queue.
    func deviceDidDisconnect() {
        dispatchPrecondition(condition: .onQueue(queue))
        handleDeviceLost()
    }

    // MARK: - Connection

    private func readAvailableData() {
        while !isClosed {
            let count = readBuffer.withUnsafeMutableBytes { read(socket.rawValue, $0.baseAddress, $0.count) }

            if count > 0 {
                inbox.append(contentsOf: readBuffer[0..<count])
            } else if count == 0 {
                /// QEMU closes the connection when the device is unplugged from the guest and when QEMU quits.
                close(error: nil)
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                close(error: POSIXError.current)
                return
            }
        }

        do {
            while !isClosed, let packet = try codec.decode(from: &inbox) {
                handle(packet)
            }
        } catch {
            logger.error("USB redirection protocol error: \(error, privacy: .public)")
            close(error: error)
        }
    }

    private func send(_ packet: USBRedir.Packet) {
        guard !isClosed else { return }
        outbox.append(codec.encode(packet))
        flush()
    }

    private func flush() {
        while !isClosed, !outbox.isEmpty {
            let count = outbox.withUnsafeBytes { write(socket.rawValue, $0.baseAddress, $0.count) }

            if count > 0 {
                /// Slicing keeps the rest where it is, instead of moving it to the start.
                outbox = outbox.count == count ? Data() : outbox[(outbox.startIndex + count)...]
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                close(error: count < 0 ? POSIXError.current : Failure("QEMU closed the USB redirection connection."))
                return
            }
        }

        guard let writeSource, !isClosed else { return }

        /// The write source only runs while there's something waiting to be written.
        if outbox.isEmpty, isWriteSourceResumed {
            writeSource.suspend()
            isWriteSourceResumed = false
        } else if !outbox.isEmpty, !isWriteSourceResumed {
            writeSource.resume()
            isWriteSourceResumed = true
        }
    }

    private func close(error: Error?) {
        guard !isClosed else { return }
        isClosed = true

        readSource?.cancel()
        if let writeSource {
            /// A suspended source has to be resumed before it's released.
            if !isWriteSourceResumed { writeSource.resume() }
            writeSource.cancel()
        }
        readSource = nil
        writeSource = nil

        abortEverything()

        onClose?(error)
        onClose = nil
    }

    // MARK: - Packets

    private func handle(_ packet: USBRedir.Packet) {
        switch packet.message {
        case .hello(let version, let capabilities):
            logger.debug("USB redirection peer is \(version, privacy: .public) with capabilities \(capabilities.rawValue, format: .hex)")
            connectDevice()

        case .reset:
            logger.debug("The guest reset the USB device")
            reset()

        case .setConfiguration(let value):
            setConfiguration(value, id: packet.id)

        case .getConfiguration:
            send(USBRedir.Packet(id: packet.id, .configurationStatus(isDisconnected ? .ioError : .success, configuration: currentConfigurationValue)))

        case .setAltSetting(let interface, let alt):
            setAlternateSetting(alt, interface: interface, id: packet.id)

        case .getAltSetting(let interface):
            if isDisconnected {
                send(USBRedir.Packet(id: packet.id, .altSettingStatus(.ioError, interface: interface, alt: 0xFF)))
            } else if layout?.interface(interface) != nil {
                send(USBRedir.Packet(id: packet.id, .altSettingStatus(.success, interface: interface, alt: alternateSettings[interface] ?? 0)))
            } else {
                send(USBRedir.Packet(id: packet.id, .altSettingStatus(.invalid, interface: interface, alt: 0xFF)))
            }

        case .startIsoStream(let start):
            startIsochronousStream(start, id: packet.id)

        case .stopIsoStream(let endpoint):
            stopIsochronousStream(endpoint)
            send(USBRedir.Packet(id: packet.id, .isoStreamStatus(.success, endpoint: endpoint)))

        case .startInterruptReceiving(let endpoint):
            startInterruptReceiving(endpoint, id: packet.id)

        case .stopInterruptReceiving(let endpoint):
            stopInterruptReceiving(endpoint)
            send(USBRedir.Packet(id: packet.id, .interruptReceivingStatus(.success, endpoint: endpoint)))

        case .allocBulkStreams(let endpoints, let streamCount):
            allocateBulkStreams(endpoints: endpoints, count: streamCount, id: packet.id)

        case .freeBulkStreams(let endpoints):
            freeBulkStreams(endpoints: endpoints, id: packet.id)

        case .cancelDataPacket:
            cancelTransfer(id: packet.id)

        case .startBulkReceiving(let start):
            /// Only sent to hosts that can receive bulk data, which this doesn't say it can.
            send(USBRedir.Packet(id: packet.id, .bulkReceivingStatus(.invalid, streamID: start.streamID, endpoint: start.endpoint)))

        case .stopBulkReceiving(let streamID, let endpoint):
            send(USBRedir.Packet(id: packet.id, .bulkReceivingStatus(.success, streamID: streamID, endpoint: endpoint)))

        case .controlPacket(let header, let data):
            submitControlTransfer(header, data: data, id: packet.id)

        case .bulkPacket(let header, let data):
            submitBulkTransfer(header, data: data, id: packet.id)

        case .interruptPacket(let header, let data):
            submitInterruptTransfer(header, data: data, id: packet.id)

        case .isoPacket(let header, let data):
            enqueueIsochronousPacket(header, data: data, id: packet.id)

        case .filterReject:
            logger.notice("QEMU rejected the USB device")

        case .filterFilter, .deviceDisconnectAck:
            break

        case .deviceConnect, .deviceDisconnect, .interfaceInfo, .endpointInfo, .configurationStatus, .altSettingStatus,
             .isoStreamStatus, .interruptReceivingStatus, .bulkStreamsStatus, .bulkReceivingStatus, .bufferedBulkPacket:
            logger.error("Ignoring a \(String(describing: packet.message.type), privacy: .public) packet, which only a USB redirection host sends")
        }
    }

    private func connectDevice() {
        guard !isConnected, !isDisconnected else { return }

        let descriptor = [UInt8](device.deviceDescriptor)
        guard descriptor.count >= 18 else {
            logger.error("The USB device’s descriptor is too short to connect it")
            handleDeviceLost()
            return
        }

        sendInterfaceAndEndpointInfo()
        send(USBRedir.Packet(.deviceConnect(USBRedir.DeviceConnect(
            speed: device.speed,
            deviceClass: descriptor[4],
            deviceSubclass: descriptor[5],
            deviceProtocol: descriptor[6],
            vendorID: UInt16(descriptor[8]) | UInt16(descriptor[9]) << 8,
            productID: UInt16(descriptor[10]) | UInt16(descriptor[11]) << 8,
            deviceVersionBCD: UInt16(descriptor[12]) | UInt16(descriptor[13]) << 8
        ))))
        isConnected = true
    }

    private func handleDeviceLost() {
        guard !isDisconnected else { return }
        isDisconnected = true

        abortEverything()

        if isConnected {
            send(USBRedir.Packet(.deviceDisconnect))
        }
    }

    // MARK: - Configuration

    private var currentConfigurationValue: UInt8 {
        layout?.configurationValue ?? 0
    }

    private func loadConfiguration(_ value: UInt8) {
        configurationGeneration += 1
        alternateSettings = [:]
        streamEndpoints = []

        guard value != 0 else {
            layout = nil
            endpointInfo = .unconfigured
            return
        }

        do {
            guard let descriptor = device.configurationDescriptor(value: value) else {
                throw Failure("The USB device has no configuration \(value).")
            }
            layout = try USBConfigurationLayout(
                descriptor: USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: descriptor),
                speed: device.speed
            )
        } catch {
            logger.error("Couldn’t read the USB device’s configuration \(value): \(error, privacy: .public)")
            layout = nil
        }

        updateEndpointInfo()
    }

    private func updateEndpointInfo() {
        endpointInfo = layout?.redirectionInfo(alternateSettings: alternateSettings).1 ?? .unconfigured
    }

    private func sendInterfaceAndEndpointInfo() {
        let (interfaceInfo, endpointInfo) = layout?.redirectionInfo(alternateSettings: alternateSettings)
            ?? (USBRedir.InterfaceInfo(interfaces: []), .unconfigured)
        send(USBRedir.Packet(.interfaceInfo(interfaceInfo)))
        send(USBRedir.Packet(.endpointInfo(endpointInfo)))
    }

    private func setConfiguration(_ value: UInt8, id: UInt64) {
        guard !isDisconnected else {
            send(USBRedir.Packet(id: id, .configurationStatus(.ioError, configuration: currentConfigurationValue)))
            return
        }

        guard value != currentConfigurationValue else {
            send(USBRedir.Packet(id: id, .configurationStatus(.success, configuration: value)))
            return
        }

        isFreshlyReset = false
        stopAllInterruptReceivers()
        stopAllIsochronousStreams()

        var status = USBRedir.Status.success
        do {
            try device.configure(value)
            loadConfiguration(value)
        } catch {
            logger.error("Couldn’t select the USB device’s configuration \(value): \(error, privacy: .public)")
            status = .ioError
            loadConfiguration(device.configurationValue)
        }

        let targets = layout.map(USBMassStorageMediaLoader.targets(in:)) ?? []
        guard status == .success, !hasLoadedMedia, !targets.isEmpty else {
            sendInterfaceAndEndpointInfo()
            send(USBRedir.Packet(id: id, .configurationStatus(status, configuration: currentConfigurationValue)))
            return
        }

        /// The guest is told about the configuration once the drives are ready, before it uses them.
        hasLoadedMedia = true
        let generation = configurationGeneration
        mediaLoader.load(targets) { [weak self] in
            guard let self, !isClosed else { return }

            /// A reset while the media were loading has told the guest about the configuration that replaced this one.
            let isCurrent = generation == configurationGeneration && !isDisconnected
            if isCurrent {
                sendInterfaceAndEndpointInfo()
            }
            send(USBRedir.Packet(id: id, .configurationStatus(isCurrent ? .success : .ioError, configuration: currentConfigurationValue)))
        }
    }

    private func setAlternateSetting(_ alt: UInt8, interface: UInt8, id: UInt64) {
        guard !isDisconnected else {
            send(USBRedir.Packet(id: id, .altSettingStatus(.ioError, interface: interface, alt: 0xFF)))
            return
        }

        guard let layoutInterface = layout?.interface(interface) else {
            send(USBRedir.Packet(id: id, .altSettingStatus(.invalid, interface: interface, alt: 0xFF)))
            return
        }

        guard layoutInterface.alternateSetting(alt) != nil else {
            send(USBRedir.Packet(id: id, .altSettingStatus(.invalid, interface: interface, alt: alternateSettings[interface] ?? 0)))
            return
        }

        isFreshlyReset = false

        /// Selecting the setting aborts the interface's transfers.
        for (endpoint, _) in interruptReceivers where endpointInfo.endpoints[USBRedir.endpointIndex(endpoint)].interface == interface {
            stopInterruptReceiving(endpoint, abortsTransfers: false)
        }
        for (endpoint, _) in isochronousStreams where endpointInfo.endpoints[USBRedir.endpointIndex(endpoint)].interface == interface {
            stopIsochronousStream(endpoint)
        }

        var status = USBRedir.Status.success
        do {
            try device.selectAlternateSetting(alt, interface: interface)
            alternateSettings[interface] = alt
            streamEndpoints = streamEndpoints.filter { endpointInfo.endpoints[USBRedir.endpointIndex($0)].interface != interface }
            updateEndpointInfo()
            sendInterfaceAndEndpointInfo()
        } catch {
            logger.error("Couldn’t select alternate setting \(alt) of USB interface \(interface): \(error, privacy: .public)")
            status = Self.status(for: error)
        }

        send(USBRedir.Packet(id: id, .altSettingStatus(status, interface: interface, alt: alternateSettings[interface] ?? 0)))
    }

    /// QEMU asks for a reset whenever the guest resets the port. The device isn't really reset, which would make the Mac
    /// enumerate it again as a new device. It's unconfigured instead, which leaves it as a reset would, apart from its address,
    /// which QEMU looks after.
    private func reset() {
        guard !isDisconnected, !isFreshlyReset else { return }
        isFreshlyReset = true

        abortEverything()

        guard currentConfigurationValue != 0 else { return }

        do {
            try device.configure(0)
        } catch {
            logger.error("Couldn’t unconfigure the USB device to reset it: \(error, privacy: .public)")
        }
        loadConfiguration(0)
        sendInterfaceAndEndpointInfo()
    }

    // MARK: - Transfers

    private func endpointType(_ endpoint: UInt8) -> USBRedir.EndpointType {
        endpointInfo.endpoints[USBRedir.endpointIndex(endpoint)].type
    }

    private func submitControlTransfer(_ header: USBRedir.ControlPacket, data: Data, id: UInt64) {
        func reply(_ status: USBRedir.Status) {
            var header = header
            header.status = status
            header.length = 0
            send(USBRedir.Packet(id: id, .controlPacket(header, data: Data())))
        }

        guard !isDisconnected else { return reply(.ioError) }
        guard endpointType(header.endpoint) == .control else { return reply(.invalid) }

        isFreshlyReset = false

        let setup = USBControlSetup(requestType: header.requestType, request: header.request, value: header.value, index: header.index, length: header.length)

        /// Clearing a halt is done by the Mac, which has to reset its side of the endpoint as well.
        if setup.requestType == 0x02, setup.request == 0x01, setup.value == 0, setup.length == 0, case .endpoint(let endpoint) = setup.recipient {
            logger.debug("The guest cleared endpoint \(endpoint, format: .hex)’s halt")
            do {
                try device.clearStall(endpoint: endpoint)
                reply(.success)
            } catch {
                logger.error("Couldn’t clear endpoint \(endpoint, format: .hex)’s halt: \(error, privacy: .public)")
                reply(Self.status(for: error))
            }
            return
        }

        if let descriptor = guestConfigurationDescriptor(for: setup) {
            var header = header
            header.status = .success
            header.length = UInt16(descriptor.count)
            send(USBRedir.Packet(id: id, .controlPacket(header, data: descriptor)))
            return
        }

        let outData = setup.isDeviceToHost ? Data() : data
        submit(PendingTransfer(id: id, kind: .control(header, setup, outData), endpoint: 0))
    }

    /// Answers the guest's request for a configuration descriptor when the guest is shown less of it than the device has.
    /// See ``USBConfigurationLayout/hidingUnsupportedAlternateSettings(in:)``.
    private func guestConfigurationDescriptor(for setup: USBControlSetup) -> Data? {
        let isGetConfigurationDescriptor = setup.requestType == 0x80 && setup.request == 0x06 && setup.value >> 8 == 0x02
        guard isGetConfigurationDescriptor,
              let descriptor = device.configurationDescriptor(index: UInt8(setup.value & 0xFF))
        else { return nil }

        let shown = USBConfigurationLayout.hidingUnsupportedAlternateSettings(in: descriptor)
        guard shown != descriptor else { return nil }

        return Data(shown.prefix(Int(setup.length)))
    }

    private func submitBulkTransfer(_ header: USBRedir.BulkPacket, data: Data, id: UInt64) {
        guard !isDisconnected, endpointType(header.endpoint) == .bulk else {
            var header = header
            header.status = isDisconnected ? .ioError : .invalid
            header.length = 0
            send(USBRedir.Packet(id: id, .bulkPacket(header, data: Data())))
            return
        }

        isFreshlyReset = false
        submit(PendingTransfer(id: id, kind: .bulk(header, USBRedir.isInput(header.endpoint) ? Data() : data), endpoint: header.endpoint))
    }

    /// Only out endpoints take interrupt packets. In endpoints are read by ``startInterruptReceiving(_:id:)``.
    private func submitInterruptTransfer(_ header: USBRedir.StreamPacket, data: Data, id: UInt64) {
        guard !isDisconnected, endpointType(header.endpoint) == .interrupt, !USBRedir.isInput(header.endpoint) else {
            var header = header
            header.status = isDisconnected ? .ioError : .invalid
            header.length = 0
            send(USBRedir.Packet(id: id, .interruptPacket(header, data: Data())))
            return
        }

        isFreshlyReset = false
        submit(PendingTransfer(id: id, kind: .interrupt(header, data), endpoint: header.endpoint))
    }

    private func submit(_ transfer: PendingTransfer) {
        logger.debug("USB transfer \(transfer.id) on endpoint \(transfer.endpoint, format: .hex): \(transfer.summary, privacy: .public)")

        let token = nextTransferToken
        nextTransferToken += 1
        pendingTransfers[token] = transfer
        perform(transfer, token: token)
    }

    private func perform(_ transfer: PendingTransfer, token: UInt64) {
        let completion: (USBTransferResult) -> Void = { [weak self] result in
            self?.transferDidComplete(token: token, result: result)
        }

        switch transfer.kind {
        case .control(_, let setup, let data):
            device.controlTransfer(setup, data: data, completion: completion)
        case .bulk(let header, let data):
            device.transfer(endpoint: header.endpoint, streamID: header.streamID, data: data, length: Int(header.length), completion: completion)
        case .interrupt(let header, let data):
            device.transfer(endpoint: header.endpoint, streamID: 0, data: data, length: Int(header.length), completion: completion)
        }
    }

    private func transferDidComplete(token: UInt64, result: USBTransferResult) {
        guard var transfer = pendingTransfers.removeValue(forKey: token), !transfer.isCancelled else { return }

        if result.outcome == .aborted, transfer.resubmitsIfAborted, result.bytesTransferred == 0, !isDisconnected {
            transfer.resubmitsIfAborted = false
            pendingTransfers[token] = transfer
            perform(transfer, token: token)
            return
        }

        if result.outcome == .noDevice {
            handleDeviceLost()
            return
        }

        let status = Self.status(for: result.outcome)
        let received = result.data.prefix(result.bytesTransferred)
        logger.debug("USB transfer \(transfer.id) on endpoint \(transfer.endpoint, format: .hex) ended: \(String(describing: result.outcome), privacy: .public), \(result.bytesTransferred) bytes")

        switch transfer.kind {
        case .control(var header, let setup, _):
            header.status = status
            header.length = UInt16(clamping: result.bytesTransferred)
            send(USBRedir.Packet(id: transfer.id, .controlPacket(header, data: setup.isDeviceToHost ? Data(received) : Data())))

        case .bulk(var header, _):
            header.status = status
            header.length = UInt32(clamping: result.bytesTransferred)
            send(USBRedir.Packet(id: transfer.id, .bulkPacket(header, data: USBRedir.isInput(header.endpoint) ? Data(received) : Data())))

        case .interrupt(var header, _):
            header.status = status
            header.length = UInt16(clamping: result.bytesTransferred)
            send(USBRedir.Packet(id: transfer.id, .interruptPacket(header, data: Data())))
        }
    }

    /// The transfer is answered as cancelled straight away. Transfers can only be aborted an endpoint at a time, so the
    /// endpoint's other transfers are submitted again once they've been aborted.
    private func cancelTransfer(id: UInt64) {
        guard let (token, transfer) = pendingTransfers.first(where: { $0.value.id == id && !$0.value.isCancelled }) else { return }
        logger.debug("The guest cancelled USB transfer \(id) on endpoint \(transfer.endpoint, format: .hex)")

        pendingTransfers[token]?.isCancelled = true

        switch transfer.kind {
        case .control(var header, _, _):
            header.status = .cancelled
            header.length = 0
            send(USBRedir.Packet(id: id, .controlPacket(header, data: Data())))
        case .bulk(var header, _):
            header.status = .cancelled
            header.length = 0
            send(USBRedir.Packet(id: id, .bulkPacket(header, data: Data())))
        case .interrupt(var header, _):
            header.status = .cancelled
            header.length = 0
            send(USBRedir.Packet(id: id, .interruptPacket(header, data: Data())))
        }

        for (otherToken, other) in pendingTransfers where other.endpoint == transfer.endpoint && !other.isCancelled {
            pendingTransfers[otherToken]?.resubmitsIfAborted = true
        }

        device.abortTransfers(endpoint: transfer.endpoint)
    }

    /// Aborts every transfer, which are answered as cancelled, and stops reading interrupt endpoints.
    private func abortEverything() {
        stopAllInterruptReceivers()
        stopAllIsochronousStreams()

        let endpoints = Set(pendingTransfers.values.map(\.endpoint))
        for endpoint in endpoints {
            device.abortTransfers(endpoint: endpoint)
        }
    }

    // MARK: - Interrupt Receiving

    private func startInterruptReceiving(_ endpoint: UInt8, id: UInt64) {
        guard !isDisconnected else {
            send(USBRedir.Packet(id: id, .interruptReceivingStatus(.ioError, endpoint: endpoint)))
            return
        }

        guard USBRedir.isInput(endpoint), endpointType(endpoint) == .interrupt else {
            send(USBRedir.Packet(id: id, .interruptReceivingStatus(.invalid, endpoint: endpoint)))
            return
        }

        isFreshlyReset = false

        if interruptReceivers[endpoint] == nil {
            let generation = nextReceiverGeneration
            nextReceiverGeneration += 1
            interruptReceivers[endpoint] = InterruptReceiver(generation: generation)

            for _ in 0..<Self.interruptTransferCount {
                receiveInterrupt(endpoint, generation: generation)
            }
        }

        send(USBRedir.Packet(id: id, .interruptReceivingStatus(.success, endpoint: endpoint)))
    }

    private func receiveInterrupt(_ endpoint: UInt8, generation: UInt64) {
        let length = Int(endpointInfo.endpoints[USBRedir.endpointIndex(endpoint)].maxPacketSize)

        device.transfer(endpoint: endpoint, streamID: 0, data: Data(), length: max(length, 1)) { [weak self] result in
            self?.interruptDidComplete(endpoint, generation: generation, result: result)
        }
    }

    private func interruptDidComplete(_ endpoint: UInt8, generation: UInt64, result: USBTransferResult) {
        guard var receiver = interruptReceivers[endpoint], receiver.generation == generation else { return }

        switch result.outcome {
        case .completed:
            let header = USBRedir.StreamPacket(endpoint: endpoint, status: .success, length: UInt16(clamping: result.bytesTransferred))
            send(USBRedir.Packet(id: receiver.nextPacketID, .interruptPacket(header, data: Data(result.data.prefix(result.bytesTransferred)))))
            receiver.nextPacketID += 1
            interruptReceivers[endpoint] = receiver
            receiveInterrupt(endpoint, generation: generation)

        case .noDevice:
            handleDeviceLost()

        default:
            /// QEMU reports the error to the guest, which clears the halt and starts receiving again.
            stopInterruptReceiving(endpoint)
            send(USBRedir.Packet(.interruptReceivingStatus(.stall, endpoint: endpoint)))
        }
    }

    private func stopInterruptReceiving(_ endpoint: UInt8, abortsTransfers: Bool = true) {
        guard interruptReceivers.removeValue(forKey: endpoint) != nil else { return }

        if abortsTransfers {
            device.abortTransfers(endpoint: endpoint)
        }
    }

    private func stopAllInterruptReceivers() {
        for endpoint in Array(interruptReceivers.keys) {
            stopInterruptReceiving(endpoint)
        }
    }

    // MARK: - Isochronous Streams

    private func startIsochronousStream(_ start: USBRedir.StartIsoStream, id: UInt64) {
        let endpoint = start.endpoint
        let info = endpointInfo.endpoints[USBRedir.endpointIndex(endpoint)]

        /// QEMU stops a stream that stalls, and starts it again when the guest next uses the endpoint.
        guard !isDisconnected,
              info.type == .isochronous,
              info.maxPacketSize > 0,
              (1...Self.isochronousPacketsPerTransferLimit).contains(start.packetsPerTransfer),
              (1...Self.isochronousTransferCountLimit).contains(start.transferCount)
        else {
            logger.error("Can’t stream \(start.transferCount) transfers of \(start.packetsPerTransfer) packets with endpoint \(endpoint, format: .hex)")
            send(USBRedir.Packet(id: id, .isoStreamStatus(.stall, endpoint: endpoint)))
            return
        }

        guard isochronousStreams[endpoint] == nil else {
            send(USBRedir.Packet(id: id, .isoStreamStatus(.invalid, endpoint: endpoint)))
            return
        }

        isFreshlyReset = false
        logger.debug("Streaming \(start.transferCount) transfers of \(start.packetsPerTransfer) packets with isochronous endpoint \(endpoint, format: .hex)")

        let stream = USBIsochronousStream(
            device: device,
            endpoint: endpoint,
            packetsPerTransfer: Int(start.packetsPerTransfer),
            transferCount: Int(start.transferCount),
            maxPacketSize: Int(info.maxPacketSize),
            packetsPerSecond: Self.isochronousPacketsPerSecond(interval: info.interval, speed: device.speed),
            logger: logger
        )
        stream.send = { [weak self] packet in self?.send(packet) }
        stream.pendingOutput = { [weak self] in self?.outbox.count ?? 0 }
        stream.onDeviceLost = { [weak self] in self?.handleDeviceLost() }
        stream.onFailure = { [weak self, weak stream] in
            guard let self, let stream, isochronousStreams[endpoint] === stream else { return }
            isochronousStreams[endpoint] = nil
        }
        isochronousStreams[endpoint] = stream

        send(USBRedir.Packet(id: id, .isoStreamStatus(.success, endpoint: endpoint)))
        stream.start()
    }

    private func enqueueIsochronousPacket(_ header: USBRedir.StreamPacket, data: Data, id: UInt64) {
        let status: USBRedir.Status
        if isDisconnected {
            status = .ioError
        } else if let stream = isochronousStreams[header.endpoint] {
            status = stream.enqueue(data)
        } else {
            status = .invalid
        }

        if status != .success {
            send(USBRedir.Packet(id: id, .isoStreamStatus(status, endpoint: header.endpoint)))
        }
    }

    private func stopIsochronousStream(_ endpoint: UInt8) {
        isochronousStreams.removeValue(forKey: endpoint)?.stop()
    }

    private func stopAllIsochronousStreams() {
        for endpoint in Array(isochronousStreams.keys) {
            stopIsochronousStream(endpoint)
        }
    }

    /// An isochronous endpoint moves a packet every 2^(bInterval - 1) frames at full speed, and every that many microframes
    /// at high speed and above.
    static func isochronousPacketsPerSecond(interval: UInt8, speed: USBRedir.Speed) -> Int {
        let framesPerSecond = speed == .full || speed == .low ? 1000 : 8000
        let exponent = Int(min(max(interval, 1), 16)) - 1
        return max(framesPerSecond >> exponent, 1)
    }

    /// The most that the reference host takes, and that QEMU asks for.
    private static let isochronousPacketsPerTransferLimit: UInt8 = 32
    private static let isochronousTransferCountLimit: UInt8 = 16

    // MARK: - Bulk Streams

    private func endpoints(inMask mask: UInt32) -> [UInt8] {
        (0..<USBRedir.endpointCount).filter { mask & (1 << UInt32($0)) != 0 }.map(USBRedir.endpointAddress(atIndex:))
    }

    private func allocateBulkStreams(endpoints mask: UInt32, count: UInt32, id: UInt64) {
        let endpoints = endpoints(inMask: mask)

        let isValid = !endpoints.isEmpty && endpoints.allSatisfy {
            let info = endpointInfo.endpoints[USBRedir.endpointIndex($0)]
            return info.type == .bulk && count <= info.maxStreams
        }

        guard !isDisconnected, isValid else {
            send(USBRedir.Packet(id: id, .bulkStreamsStatus(isDisconnected ? .ioError : .invalid, endpoints: mask, streamCount: 0)))
            return
        }

        isFreshlyReset = false

        do {
            for endpoint in endpoints where !streamEndpoints.contains(endpoint) {
                try device.enableStreams(endpoint: endpoint)
                streamEndpoints.insert(endpoint)
            }
            send(USBRedir.Packet(id: id, .bulkStreamsStatus(.success, endpoints: mask, streamCount: count)))
        } catch {
            logger.error("Couldn’t enable bulk streams: \(error, privacy: .public)")
            send(USBRedir.Packet(id: id, .bulkStreamsStatus(Self.status(for: error), endpoints: mask, streamCount: 0)))
        }
    }

    private func freeBulkStreams(endpoints mask: UInt32, id: UInt64) {
        var status = USBRedir.Status.success

        for endpoint in endpoints(inMask: mask) where streamEndpoints.contains(endpoint) {
            do {
                try device.disableStreams(endpoint: endpoint)
            } catch {
                logger.error("Couldn’t disable bulk streams on endpoint \(endpoint, format: .hex): \(error, privacy: .public)")
                status = Self.status(for: error)
            }
            streamEndpoints.remove(endpoint)
        }

        send(USBRedir.Packet(id: id, .bulkStreamsStatus(status, endpoints: mask, streamCount: 0)))
    }

    // MARK: - Statuses

    private static func status(for outcome: USBTransferResult.Outcome) -> USBRedir.Status {
        switch outcome {
        case .completed: .success
        case .aborted: .cancelled
        case .stalled: .stall
        case .timedOut: .timeout
        case .overrun: .babble
        case .noDevice, .failed: .ioError
        }
    }

    private static func status(for error: Error) -> USBRedir.Status {
        (error as? USBTransferError).map { status(for: $0.outcome) } ?? .ioError
    }
}

/// An error from the device, with what it means for a transfer.
struct USBTransferError: LocalizedError {
    var outcome: USBTransferResult.Outcome
    var underlyingError: Error?

    var errorDescription: String? {
        underlyingError?.localizedDescription ?? "The USB request failed (\(outcome))."
    }
}
