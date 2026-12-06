import Foundation
import OSLog

/// Loads the media of the drives behind a device's bulk-only mass storage interfaces.
///
/// macOS ejects a drive's media when it gives the drive up, as it does when the drive is handed to Hypervisaur, and the
/// drive then reports that it has none until it's told to load them or loses power. Windows doesn't load media that a
/// drive says aren't there, so the drive would stay empty. A drive that's just been plugged in has its media loaded, so
/// they're loaded before the guest first uses the drive.
///
/// Each logical unit is sent SCSI's START STOP UNIT command with its load and start bits set, which does nothing to media
/// that are loaded already. Nothing that goes wrong is reported, since the guest can still use the drive: at worst, it
/// finds it empty.
final class USBMassStorageMediaLoader {
    /// A bulk-only SCSI interface, with the endpoints of the alternate setting that a configuration starts with.
    struct Target: Equatable {
        var interfaceNumber: UInt8
        var inEndpoint: UInt8
        var outEndpoint: UInt8
    }

    static func targets(in layout: USBConfigurationLayout) -> [Target] {
        layout.interfaces.compactMap { interface in
            guard let setting = interface.alternateSetting(0),
                  setting.interfaceClass == massStorageClass,
                  setting.interfaceSubclass == scsiSubclass,
                  setting.interfaceProtocol == bulkOnlyProtocol,
                  let inEndpoint = setting.endpoints.first(where: { $0.type == .bulk && USBRedir.isInput($0.address) }),
                  let outEndpoint = setting.endpoints.first(where: { $0.type == .bulk && !USBRedir.isInput($0.address) })
            else { return nil }

            return Target(interfaceNumber: interface.number, inEndpoint: inEndpoint.address, outEndpoint: outEndpoint.address)
        }
    }

    /// How long loading may take altogether. A drive that doesn't answer in time has its transfers aborted.
    static let timeout: DispatchTimeInterval = .seconds(5)

    private static let massStorageClass: UInt8 = 0x08
    private static let scsiSubclass: UInt8 = 0x06
    private static let bulkOnlyProtocol: UInt8 = 0x50
    private static let commandSignature: UInt32 = 0x4342_5355
    private static let statusSignature: UInt32 = 0x5342_5355
    private static let statusLength = 13

    private let device: USBRedirectedDevice
    private let queue: DispatchQueue
    private let logger: Logger
    private var nextTag: UInt32 = 1

    private var pendingTargets = [Target]()
    private var currentTarget: Target?
    private var completion: (() -> Void)?
    private var timeoutWorkItem: DispatchWorkItem?

    /// - Parameters:
    ///   - device: The device, whose transfers complete on the queue.
    ///   - queue: The queue that the loader is used on.
    init(device: USBRedirectedDevice, queue: DispatchQueue, logger: Logger) {
        self.device = device
        self.queue = queue
        self.logger = logger
    }

    /// Loads the media behind the interfaces, then calls the completion handler on the queue. Only one load can run at once.
    func load(_ targets: [Target], completion: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        precondition(self.completion == nil, "The media are already being loaded.")

        guard !targets.isEmpty else {
            completion()
            return
        }

        self.completion = completion
        pendingTargets = targets

        let timeoutWorkItem = DispatchWorkItem { [weak self] in self?.loadingTimedOut() }
        self.timeoutWorkItem = timeoutWorkItem
        queue.asyncAfter(deadline: .now() + Self.timeout, execute: timeoutWorkItem)

        loadNextTarget()
    }

    private func loadNextTarget() {
        guard !pendingTargets.isEmpty else {
            finish()
            return
        }

        let target = pendingTargets.removeFirst()
        currentTarget = target

        /// Drives that have only one logical unit may stall the request that asks how many they have.
        let setup = USBControlSetup(requestType: 0xA1, request: 0xFE, value: 0, index: UInt16(target.interfaceNumber), length: 1)
        device.controlTransfer(setup, data: Data()) { [weak self] result in
            guard let self, completion != nil else { return }

            let highestUnit = result.outcome == .completed ? result.data.first.map { min($0, 15) } ?? 0 : 0
            loadUnit(0, through: highestUnit, of: target)
        }
    }

    private func loadUnit(_ unit: UInt8, through highestUnit: UInt8, of target: Target) {
        guard unit <= highestUnit else {
            loadNextTarget()
            return
        }

        let tag = nextTag
        nextTag &+= 1

        device.transfer(endpoint: target.outEndpoint, streamID: 0, data: Self.startUnitCommand(tag: tag, unit: unit), length: 31) { [weak self] result in
            guard let self, completion != nil else { return }

            guard result.outcome == .completed else {
                logger.debug("Couldn’t send the command that loads the media of USB drive unit \(unit): \(String(describing: result.outcome), privacy: .public)")
                finish()
                return
            }

            readStatus(tag: tag, unit: unit, of: target, afterStall: false) { [weak self] in
                self?.loadUnit(unit + 1, through: highestUnit, of: target)
            }
        }
    }

    /// A command that fails may stall the in endpoint before its status, which can be read once the stall is cleared.
    private func readStatus(tag: UInt32, unit: UInt8, of target: Target, afterStall: Bool, then next: @escaping () -> Void) {
        device.transfer(endpoint: target.inEndpoint, streamID: 0, data: Data(), length: Self.statusLength) { [weak self] result in
            guard let self, completion != nil else { return }

            switch result.outcome {
            case .completed:
                logStatus(result.data, tag: tag, unit: unit)
                next()

            case .stalled where !afterStall:
                do {
                    try device.clearStall(endpoint: target.inEndpoint)
                    readStatus(tag: tag, unit: unit, of: target, afterStall: true, then: next)
                } catch {
                    logger.debug("Couldn’t clear the stall of USB drive unit \(unit): \(error, privacy: .public)")
                    finish()
                }

            default:
                logger.debug("Couldn’t read whether USB drive unit \(unit) loaded its media: \(String(describing: result.outcome), privacy: .public)")
                finish()
            }
        }
    }

    private func logStatus(_ status: Data, tag: UInt32, unit: UInt8) {
        let bytes = [UInt8](status)
        guard bytes.count == Self.statusLength,
              UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24 == Self.statusSignature,
              UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24 == tag
        else {
            logger.debug("USB drive unit \(unit) answered the command that loads its media with an invalid status")
            return
        }

        /// A drive whose media can't be ejected may reject the command, which leaves them as they are.
        logger.debug("USB drive unit \(unit) answered the command that loads its media with status \(bytes[12])")
    }

    private func loadingTimedOut() {
        guard completion != nil else { return }

        logger.debug("A USB drive took too long to load its media")

        let target = currentTarget
        finish()

        /// The transfers that are still waiting complete as aborted, which no longer has any effect.
        if let target {
            device.abortTransfers(endpoint: target.outEndpoint)
            device.abortTransfers(endpoint: target.inEndpoint)
        }
    }

    private func finish() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        pendingTargets = []
        currentTarget = nil

        let completion = completion
        self.completion = nil
        completion?()
    }

    /// A bulk-only transport command block wrapper for SCSI's START STOP UNIT, which sets LOEJ and START to load the media.
    static func startUnitCommand(tag: UInt32, unit: UInt8) -> Data {
        var bytes = [UInt8]()
        bytes += withUnsafeBytes(of: commandSignature.littleEndian, Array.init)
        bytes += withUnsafeBytes(of: tag.littleEndian, Array.init)
        /// No data is transferred, in either direction.
        bytes += [0, 0, 0, 0, 0]
        bytes += [unit & 0x0F, 6]
        bytes += [0x1B, 0, 0, 0, 0x03, 0] + [UInt8](repeating: 0, count: 10)
        return Data(bytes)
    }
}
