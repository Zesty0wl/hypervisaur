import Foundation
import OSLog

/// Streams packets to or from an isochronous endpoint, which QEMU starts when the guest first uses the endpoint, as the
/// reference usbredir host does.
///
/// Packets are moved `packetsPerTransfer` at a time, in up to `transferCount` transfers that are queued on the endpoint one
/// after the other, so that the device has a packet for each of its service intervals.
///
/// - An in endpoint keeps all of its transfers queued, and every packet that one receives is sent to QEMU, which buffers
///   them for the guest. Packets are dropped while too many are waiting to be sent, rather than delaying the rest.
/// - QEMU sends the guest's packets for an out endpoint one at a time, as the guest's controller would send them to the
///   device. The device takes them at a steady rate, but the guest sends them whenever it gets to run, so they're held
///   back until enough have built up to cover the guest's pauses. From then on they're gathered into transfers, and a
///   transfer is queued as soon as it's full, or with whatever has come in when the device is about to run out. If the
///   device runs out all the same, the stream waits for more packets than before it carries on, so that a pause as long
///   as that one won't stop it again. When the guest gets too far ahead, its next packets are dropped.
///
/// It's only used on the queue that the device completes transfers on.
final class USBIsochronousStream {
    let endpoint: UInt8
    let packetsPerTransfer: Int
    let transferCount: Int
    /// The most that a packet can hold.
    let maxPacketSize: Int
    /// How many packets the endpoint moves each second.
    let packetsPerSecond: Int

    /// Sends a packet to QEMU.
    var send: ((USBRedir.Packet) -> Void)?
    /// How many bytes are waiting to be sent to QEMU, which decides whether received packets are dropped.
    var pendingOutput: (() -> Int)?
    /// Called when the device has been unplugged.
    var onDeviceLost: (() -> Void)?
    /// Called when the stream stops by itself, after telling QEMU, because the endpoint keeps failing.
    var onFailure: (() -> Void)?

    private let device: USBRedirectedDevice
    private let logger: Logger
    private var isInput: Bool { USBRedir.isInput(endpoint) }

    private var isActive = false
    /// Changes whenever the endpoint's transfers are abandoned, so that their completions are ignored.
    private var generation = 0
    /// Transfers in a row that failed as a whole, after which the stream stops instead of failing forever.
    private var consecutiveFailures = 0
    private static let failureLimit = 8

    // In endpoints
    private var nextPacketID: UInt64 = 0
    private var isDroppingReceivedPackets = false
    private let pendingOutputLimits: (low: Int, high: Int)

    // Out endpoints
    /// Packets from the guest that haven't been queued on the device yet.
    private var waitingPackets = [Data]()
    private var queuedTransfers = 0
    private var queuedPackets = 0
    private var isStreaming = false
    /// How many packets have to build up before the device gets any.
    private(set) var prefill: Int
    private let maxPrefill: Int
    /// How many more of the guest's packets to drop, after it got too far ahead.
    private var packetsToDrop = 0
    private var statistics = Statistics()

    init(
        device: USBRedirectedDevice,
        endpoint: UInt8,
        packetsPerTransfer: Int,
        transferCount: Int,
        maxPacketSize: Int,
        packetsPerSecond: Int,
        logger: Logger
    ) {
        precondition(packetsPerTransfer > 0 && transferCount > 0 && maxPacketSize > 0 && packetsPerSecond > 0, "The stream needs packets to move.")

        self.device = device
        self.endpoint = endpoint
        self.packetsPerTransfer = packetsPerTransfer
        self.transferCount = transferCount
        self.maxPacketSize = maxPacketSize
        self.packetsPerSecond = packetsPerSecond
        self.logger = logger

        /// QEMU sizes the stream to hold about as much as it buffers itself, and half of it is a start.
        let prefill = max(packetsPerTransfer * transferCount / 2, 1)
        self.prefill = prefill
        self.maxPrefill = max(prefill, packetsPerSecond * Self.maxPrefillMilliseconds / 1000)

        /// About as much as the stream holds, as the reference host allows.
        let buffered = packetsPerTransfer * transferCount * maxPacketSize
        self.pendingOutputLimits = (low: buffered / 2, high: buffered * 3)
    }

    /// Starts receiving from an in endpoint. An out endpoint starts once it has enough packets.
    func start() {
        guard !isActive else { return }
        isActive = true

        if isInput {
            for _ in 0..<transferCount {
                submitReceive()
            }
        }
    }

    /// Stops the stream, which aborts its transfers.
    func stop() {
        guard isActive else { return }
        isActive = false
        generation += 1
        device.abortTransfers(endpoint: endpoint)
    }

    // MARK: - Out Endpoints

    /// The longest that packets are held back for, however long the guest pauses for.
    private static let maxPrefillMilliseconds = 200

    /// How far ahead of the device the guest can get before its packets are dropped.
    private var bufferLimit: Int { prefill * 3 }

    /// Takes a packet from the guest, and returns the status to report to QEMU when it can't.
    func enqueue(_ packet: Data) -> USBRedir.Status {
        guard isActive, !isInput else { return .invalid }
        guard packet.count <= maxPacketSize else { return .invalid }

        statistics.receivedPacket(at: DispatchTime.now().uptimeNanoseconds)

        if packetsToDrop > 0 {
            packetsToDrop -= 1
            return .success
        }

        let buffered = waitingPackets.count + queuedPackets
        guard buffered < bufferLimit else {
            logger.debug("The guest got ahead of isochronous endpoint \(self.endpoint, format: .hex), dropping packets")
            /// This one and enough after it to bring the buffer back to where it started.
            packetsToDrop = buffered - prefill - 1
            return .success
        }

        waitingPackets.append(packet)

        if !isStreaming {
            guard waitingPackets.count >= prefill else { return .success }
            isStreaming = true
        }
        submitFullTransfers()
        return .success
    }

    private func submitFullTransfers() {
        while waitingPackets.count >= packetsPerTransfer {
            submitSend(packetCount: packetsPerTransfer)
        }
    }

    private func submitSend(packetCount: Int) {
        let packets = Array(waitingPackets.prefix(packetCount))
        waitingPackets.removeFirst(packets.count)
        queuedTransfers += 1
        queuedPackets += packets.count

        let generation = generation
        device.isochronousTransfer(endpoint: endpoint, request: .send(packets)) { [weak self] result in
            self?.sendDidComplete(packetCount: packets.count, generation: generation, result: result)
        }
    }

    private func sendDidComplete(packetCount: Int, generation: Int, result: USBIsochronousResult) {
        guard isActive, generation == self.generation else { return }

        queuedTransfers -= 1
        queuedPackets -= packetCount

        switch result.outcome {
        case .completed:
            consecutiveFailures = 0
            /// One status is enough for a transfer, as the guest can't tell which of its packets failed anyway.
            if let failure = result.packets.first(where: { $0.outcome != .completed }) {
                send?(USBRedir.Packet(.isoStreamStatus(Self.status(for: failure.outcome), endpoint: endpoint)))
            }
        case .stalled:
            restartAfterStall()
            return
        case .noDevice:
            onDeviceLost?()
            return
        default:
            guard recordFailure(result.outcome) else { return }
            send?(USBRedir.Packet(.isoStreamStatus(Self.status(for: result.outcome), endpoint: endpoint)))
        }

        guard isStreaming else { return }

        if queuedPackets < packetsPerTransfer, !waitingPackets.isEmpty {
            /// The device is about to run out, so it gets what there is rather than waiting for a full transfer.
            submitSend(packetCount: waitingPackets.count)
        } else if queuedTransfers == 0 {
            ranOut()
        }

        statistics.queuedPackets(queuedPackets)
        logStatisticsIfDue()
    }

    private func ranOut() {
        isStreaming = false
        let previous = prefill
        prefill = min(prefill * 3 / 2, maxPrefill)
        logger.debug("Isochronous endpoint \(self.endpoint, format: .hex) ran out of packets, waiting for \(self.milliseconds(self.prefill)) ms of them (was \(self.milliseconds(previous)) ms)")
    }

    private func resetOutput() {
        waitingPackets.removeAll()
        queuedTransfers = 0
        queuedPackets = 0
        packetsToDrop = 0
        isStreaming = false
    }

    private func milliseconds(_ packets: Int) -> Int {
        packets * 1000 / packetsPerSecond
    }

    // MARK: - Statistics

    /// How the guest's timing and the device's compare, which is what decides how much has to be buffered.
    private struct Statistics {
        static let period: UInt64 = 10_000_000_000

        var periodStart: UInt64?
        var packetsReceived = 0
        var lastPacketTime: UInt64?
        var longestGap: UInt64 = 0
        var fewestQueuedPackets = Int.max

        mutating func receivedPacket(at time: UInt64) {
            if periodStart == nil { periodStart = time }
            if let lastPacketTime { longestGap = max(longestGap, time - lastPacketTime) }
            lastPacketTime = time
            packetsReceived += 1
        }

        mutating func queuedPackets(_ count: Int) {
            fewestQueuedPackets = min(fewestQueuedPackets, count)
        }
    }

    private func logStatisticsIfDue() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard let start = statistics.periodStart, now - start >= Statistics.period else { return }

        let seconds = Double(now - start) / 1e9
        let rate = Int((Double(statistics.packetsReceived) / seconds).rounded())
        let longestGap = statistics.longestGap / 1_000_000
        let fewestQueued = statistics.fewestQueuedPackets == .max ? 0 : statistics.fewestQueuedPackets
        logger.debug("Isochronous endpoint \(self.endpoint, format: .hex): \(rate) packets a second from the guest (\(self.packetsPerSecond) expected), longest gap \(longestGap) ms, fewest queued \(self.milliseconds(fewestQueued)) ms, holding back \(self.milliseconds(self.prefill)) ms")

        statistics = Statistics()
        statistics.periodStart = now
        statistics.lastPacketTime = now
    }

    // MARK: - In Endpoints

    private func submitReceive() {
        let generation = generation
        device.isochronousTransfer(endpoint: endpoint, request: .receive(packets: packetsPerTransfer, length: maxPacketSize)) { [weak self] result in
            self?.receiveDidComplete(generation: generation, result: result)
        }
    }

    private func receiveDidComplete(generation: Int, result: USBIsochronousResult) {
        guard isActive, generation == self.generation else { return }

        switch result.outcome {
        case .completed:
            consecutiveFailures = 0
            for packet in result.packets {
                deliver(status: Self.status(for: packet.outcome), data: packet.outcome == .completed ? packet.data : Data())
            }
        case .stalled:
            restartAfterStall()
            return
        case .noDevice:
            onDeviceLost?()
            return
        default:
            guard recordFailure(result.outcome) else { return }
            deliver(status: Self.status(for: result.outcome), data: Data())
        }

        submitReceive()
    }

    private func deliver(status: USBRedir.Status, data: Data) {
        let pending = pendingOutput?() ?? 0
        if pending >= pendingOutputLimits.high {
            if !isDroppingReceivedPackets {
                logger.debug("QEMU is behind on isochronous endpoint \(self.endpoint, format: .hex), dropping packets")
            }
            isDroppingReceivedPackets = true
        } else if pending < pendingOutputLimits.low {
            isDroppingReceivedPackets = false
        }
        guard !isDroppingReceivedPackets else { return }

        let header = USBRedir.StreamPacket(endpoint: endpoint, status: status, length: UInt16(clamping: data.count))
        send?(USBRedir.Packet(id: nextPacketID, .isoPacket(header, data: data)))
        nextPacketID += 1
    }

    // MARK: - Failures

    /// Clears the endpoint's halt and starts again, as the guest can't clear a halt of an endpoint that it streams through.
    private func restartAfterStall() {
        logger.debug("Isochronous endpoint \(self.endpoint, format: .hex) stalled, clearing it")
        generation += 1
        device.abortTransfers(endpoint: endpoint)

        do {
            try device.clearStall(endpoint: endpoint)
        } catch {
            logger.error("Couldn’t clear the halt of isochronous endpoint \(self.endpoint, format: .hex): \(error, privacy: .public)")
            fail()
            return
        }

        if isInput {
            for _ in 0..<transferCount {
                submitReceive()
            }
        } else {
            resetOutput()
        }
    }

    /// Returns whether the stream carries on after a transfer that failed as a whole.
    private func recordFailure(_ outcome: USBTransferResult.Outcome) -> Bool {
        consecutiveFailures += 1
        guard consecutiveFailures >= Self.failureLimit else { return true }

        logger.error("Isochronous endpoint \(self.endpoint, format: .hex) keeps failing (\(String(describing: outcome), privacy: .public)), stopping its stream")
        fail()
        return false
    }

    /// Stops the stream and tells QEMU, which starts it again when the guest next uses the endpoint.
    private func fail() {
        stop()
        send?(USBRedir.Packet(.isoStreamStatus(.stall, endpoint: endpoint)))
        onFailure?()
    }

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
}
