import Foundation

/// The interfaces and endpoints that a USB configuration descriptor describes, with all of its descriptors that follow it.
struct USBConfigurationLayout: Equatable, Sendable {
    struct Endpoint: Equatable, Sendable {
        var address: UInt8
        var type: USBRedir.EndpointType
        var interval: UInt8
        /// The largest packet, including the extra transactions per microframe of high-speed isochronous endpoints.
        var maxPacketSize: UInt16
        /// How many bulk streams the endpoint supports, which only SuperSpeed bulk endpoints may.
        var maxStreams: UInt32
    }

    struct AlternateSetting: Equatable, Sendable {
        var interfaceNumber: UInt8
        var alternateSetting: UInt8
        var interfaceClass: UInt8
        var interfaceSubclass: UInt8
        var interfaceProtocol: UInt8
        var endpoints: [Endpoint]
    }

    struct Interface: Equatable, Sendable {
        var number: UInt8
        var alternateSettings: [AlternateSetting]

        func alternateSetting(_ value: UInt8) -> AlternateSetting? {
            alternateSettings.first { $0.alternateSetting == value }
        }
    }

    var configurationValue: UInt8
    /// In the order the descriptor lists them.
    var interfaces: [Interface]

    func interface(_ number: UInt8) -> Interface? {
        interfaces.first { $0.number == number }
    }

    private enum DescriptorType {
        static let configuration: UInt8 = 2
        static let interface: UInt8 = 4
        static let endpoint: UInt8 = 5
        static let superSpeedEndpointCompanion: UInt8 = 0x30
    }

    init(descriptor data: Data, speed: USBRedir.Speed) throws {
        let bytes = [UInt8](data)

        guard bytes.count >= 9, bytes[1] == DescriptorType.configuration else {
            throw Failure("The USB device’s configuration descriptor is damaged.")
        }

        let totalLength = min(Int(bytes[2]) | Int(bytes[3]) << 8, bytes.count)
        configurationValue = bytes[5]
        interfaces = []

        var currentSetting: AlternateSetting?
        var offset = 0

        func finishSetting() {
            guard let setting = currentSetting else { return }
            if let index = interfaces.firstIndex(where: { $0.number == setting.interfaceNumber }) {
                interfaces[index].alternateSettings.append(setting)
            } else {
                interfaces.append(Interface(number: setting.interfaceNumber, alternateSettings: [setting]))
            }
            currentSetting = nil
        }

        while offset + 2 <= totalLength {
            let length = Int(bytes[offset])
            let type = bytes[offset + 1]

            guard length >= 2, offset + length <= totalLength else {
                throw Failure("The USB device’s configuration descriptor is damaged.")
            }

            switch type {
            case DescriptorType.interface where length >= 9:
                finishSetting()
                currentSetting = AlternateSetting(
                    interfaceNumber: bytes[offset + 2],
                    alternateSetting: bytes[offset + 3],
                    interfaceClass: bytes[offset + 5],
                    interfaceSubclass: bytes[offset + 6],
                    interfaceProtocol: bytes[offset + 7],
                    endpoints: []
                )

            case DescriptorType.endpoint where length >= 7:
                guard currentSetting != nil else { break }
                let attributes = bytes[offset + 3]
                let type = USBRedir.EndpointType(rawValue: attributes & 0x03) ?? .invalid
                let wMaxPacketSize = UInt16(bytes[offset + 4]) | UInt16(bytes[offset + 5]) << 8
                currentSetting?.endpoints.append(Endpoint(
                    address: bytes[offset + 2],
                    type: type,
                    interval: bytes[offset + 6],
                    maxPacketSize: Self.maxPacketSize(wMaxPacketSize, type: type, speed: speed),
                    maxStreams: 0
                ))

            case DescriptorType.superSpeedEndpointCompanion where length >= 6:
                /// The companion follows its endpoint. Bulk endpoints say how many streams they support as a power of two.
                guard var setting = currentSetting, let last = setting.endpoints.indices.last, setting.endpoints[last].type == .bulk else { break }
                let exponent = bytes[offset + 3] & 0x1F
                if exponent > 0 {
                    setting.endpoints[last].maxStreams = 1 << UInt32(exponent)
                    currentSetting = setting
                }

            default:
                break
            }

            offset += length
        }

        finishSetting()
    }

    /// High-speed isochronous endpoints can make up to three transactions per microframe, which bits 11 and 12 count.
    private static func maxPacketSize(_ wMaxPacketSize: UInt16, type: USBRedir.EndpointType, speed: USBRedir.Speed) -> UInt16 {
        let size = wMaxPacketSize & 0x7FF
        guard speed == .high, type == .isochronous else { return size }

        switch (wMaxPacketSize >> 11) & 3 {
        case 1: return size * 2
        case 2: return size * 3
        default: return size
        }
    }

    /// The interfaces and endpoints in use, given each interface's alternate setting, which is 0 if it isn't in the dictionary.
    func redirectionInfo(alternateSettings: [UInt8: UInt8]) -> (USBRedir.InterfaceInfo, USBRedir.EndpointInfo) {
        var endpointInfo = USBRedir.EndpointInfo.unconfigured
        var interfaceInfo = USBRedir.InterfaceInfo(interfaces: [])

        for interface in interfaces.prefix(32) {
            guard let setting = interface.alternateSetting(alternateSettings[interface.number] ?? 0) ?? interface.alternateSettings.first else { continue }

            interfaceInfo.interfaces.append(USBRedir.InterfaceInfo.Interface(
                number: setting.interfaceNumber,
                interfaceClass: setting.interfaceClass,
                interfaceSubclass: setting.interfaceSubclass,
                interfaceProtocol: setting.interfaceProtocol
            ))

            for endpoint in setting.endpoints where endpoint.address & 0x0F != 0 {
                endpointInfo.endpoints[USBRedir.endpointIndex(endpoint.address)] = USBRedir.EndpointInfo.Endpoint(
                    type: endpoint.type,
                    interval: endpoint.interval,
                    interface: setting.interfaceNumber,
                    maxPacketSize: endpoint.maxPacketSize,
                    maxStreams: endpoint.maxStreams
                )
            }
        }

        return (interfaceInfo, endpointInfo)
    }
}

// MARK: - What the Guest Sees

extension USBConfigurationLayout {
    /// The configuration descriptor without the USB Attached SCSI alternate settings of the mass storage interfaces that
    /// also have a bulk-only one, so that the guest uses the bulk-only transport.
    ///
    /// UAS spreads each command over bulk streams, and the device's data never arrives on those through the redirection,
    /// so the guest finds a drive without media. Bulk-only transport uses plain bulk transfers. UAS devices have to offer
    /// it as alternate setting 0, which is the setting that a configuration starts with. A UAS setting that is alternate
    /// setting 0 is kept, since the device is in it whether the guest knows or not.
    ///
    /// A descriptor that can't be read is returned as it is.
    static func hidingUnsupportedAlternateSettings(in descriptor: Data) -> Data {
        let bytes = [UInt8](descriptor)
        guard bytes.count >= 9, bytes[1] == 2 else { return descriptor }

        var ranges = [Range<Int>]()
        var offset = Int(bytes[0])
        while offset < bytes.count {
            let length = Int(bytes[offset])
            guard length >= 2, offset + length <= bytes.count else { return descriptor }
            ranges.append(offset..<(offset + length))
            offset += length
        }

        func isInterface(_ range: Range<Int>) -> Bool {
            range.count >= 9 && bytes[range.lowerBound + 1] == 4
        }

        func isHidden(_ range: Range<Int>) -> Bool {
            let start = range.lowerBound
            return bytes[start + 3] != 0 && bytes[start + 5] == massStorageClass && bytes[start + 7] == uasProtocol
        }

        var body = [UInt8]()
        var isSkipping = false
        for range in ranges {
            if isInterface(range) {
                isSkipping = isHidden(range)
            } else if bytes[range.lowerBound + 1] == interfaceAssociationDescriptorType {
                isSkipping = false
            }

            if !isSkipping {
                body += bytes[range]
            }
        }

        let header = Array(bytes[0..<Int(bytes[0])])
        guard header.count + body.count < bytes.count else { return descriptor }

        var result = header + body
        let total = UInt16(result.count)
        result[2] = UInt8(total & 0xFF)
        result[3] = UInt8(total >> 8)
        return Data(result)
    }

    private static let massStorageClass: UInt8 = 0x08
    private static let uasProtocol: UInt8 = 0x62
    private static let interfaceAssociationDescriptorType: UInt8 = 0x0B
}
