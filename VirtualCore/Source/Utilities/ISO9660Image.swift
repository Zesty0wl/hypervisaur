import Foundation

/// Makes small disc images in memory, with files at the top level of an ISO 9660 volume that has Joliet names.
///
/// It's done without `hdiutil` because security software and management policies on some Macs stop `hdiutil` from reading the
/// files it's given, even when the app itself can read them.
struct ISO9660Image {
    struct File {
        var name: String
        var contents: Data
    }

    private enum NameKind: UInt8 {
        case primary = 1
        case joliet = 2
    }

    private struct Extent {
        var sector: Int
        var length: Int
    }

    private static let sectorSize = 2048
    private static let systemAreaSectorCount = 16
    private static let maximumVolumeNameLength = 16

    private let volumeName: String
    private let files: [File]
    private let date: DateComponents

    /// - Parameters:
    ///   - volumeName: Up to 16 characters, which can be uppercase letters, digits and underscores.
    ///   - date: When the volume and the files in it were made.
    init(volumeName: String, files: [File], date: Date = .now) throws {
        guard (1...Self.maximumVolumeNameLength).contains(volumeName.utf8.count), volumeName.utf8.allSatisfy(Self.isIdentifierCharacter) else {
            throw Failure("“\(volumeName)” can’t be the name of a disc.")
        }

        for file in files {
            guard Self.isValid(fileName: file.name) else {
                throw Failure("“\(file.name)” can’t be the name of a file on a disc.")
            }
            guard UInt32(exactly: file.contents.count) != nil else {
                throw Failure("“\(file.name)” is too large for a disc.")
            }
        }

        guard Set(files.map { Self.primaryName(for: $0.name) }).count == files.count else {
            throw Failure("Files on a disc need names that differ by more than case and punctuation.")
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt

        self.volumeName = volumeName
        self.files = files
        self.date = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    /// The contents of the disc image.
    func data() throws -> Data {
        /// The sizes of the directories don't depend on where anything is, so they're measured with placeholders first.
        let placeholders = files.map { Extent(sector: 0, length: $0.contents.count) }
        let placeholder = Extent(sector: 0, length: 0)
        let primaryLength = directory(.primary, at: placeholder, fileExtents: placeholders).count
        let jolietLength = directory(.joliet, at: placeholder, fileExtents: placeholders).count

        var nextSector = Self.systemAreaSectorCount

        func allocate(_ length: Int) -> Extent {
            defer { nextSector += Self.sectorCount(for: length) }
            return Extent(sector: nextSector, length: length)
        }

        _ = allocate(3 * Self.sectorSize)
        /// Each kind of name has a path table in little-endian order and another in big-endian order.
        let primaryPathTables = allocate(2 * Self.sectorSize)
        let jolietPathTables = allocate(2 * Self.sectorSize)
        let primaryRoot = allocate(primaryLength)
        let jolietRoot = allocate(jolietLength)
        let fileExtents = files.map { allocate($0.contents.count) }

        guard let sectorCount = UInt32(exactly: nextSector) else {
            throw Failure("The files are too large for a disc.")
        }

        var image = Data(count: Self.systemAreaSectorCount * Self.sectorSize)
        image.append(volumeDescriptor(.primary, sectorCount: sectorCount, pathTables: primaryPathTables, root: primaryRoot))
        image.append(volumeDescriptor(.joliet, sectorCount: sectorCount, pathTables: jolietPathTables, root: jolietRoot))
        image.append(Self.padded(Data([255]) + Data("CD001".utf8) + Data([1])))

        for root in [primaryRoot, jolietRoot] {
            image.append(Self.padded(Self.pathTable(rootSector: UInt32(root.sector).littleEndian, parent: UInt16(1).littleEndian)))
            image.append(Self.padded(Self.pathTable(rootSector: UInt32(root.sector).bigEndian, parent: UInt16(1).bigEndian)))
        }

        image.append(directory(.primary, at: primaryRoot, fileExtents: fileExtents))
        image.append(directory(.joliet, at: jolietRoot, fileExtents: fileExtents))

        for file in files {
            image.append(Self.padded(file.contents))
        }

        return image
    }

    // MARK: - Structures

    private func volumeDescriptor(_ kind: NameKind, sectorCount: UInt32, pathTables: Extent, root: Extent) -> Data {
        func text(_ string: String, length: Int) -> Data {
            switch kind {
            case .primary:
                return Data(string.utf8) + Data(repeating: 0x20, count: length - string.utf8.count)
            case .joliet:
                var data = Self.bigEndianUTF16(string)
                while data.count + 2 <= length { data.append(contentsOf: [0x00, 0x20]) }
                return data + Data(count: length - data.count)
            }
        }

        var data = Data([kind.rawValue]) + Data("CD001".utf8) + Data([1, 0])
        data.append(text("", length: 32))
        data.append(text(volumeName, length: 32))
        data.append(Data(count: 8))
        data.append(Self.bothEndian(sectorCount))
        /// The escape sequence for UCS-2 level 3 is what marks a volume descriptor as Joliet.
        data.append(kind == .joliet ? Data("%/E".utf8) + Data(count: 29) : Data(count: 32))
        data.append(Self.bothEndian(UInt16(1)))
        data.append(Self.bothEndian(UInt16(1)))
        data.append(Self.bothEndian(UInt16(Self.sectorSize)))
        data.append(Self.bothEndian(UInt32(Self.pathTableLength)))
        data.append(Self.bytes(UInt32(pathTables.sector).littleEndian))
        data.append(Data(count: 4))
        data.append(Self.bytes(UInt32(pathTables.sector + 1).bigEndian))
        data.append(Data(count: 4))
        data.append(directoryRecord(identifier: Data([0]), extent: root, isDirectory: true))
        /// The volume set, publisher, data preparer and application, then the copyright, abstract and bibliographic files.
        for length in [128, 128, 128, 128, 37, 37, 37] {
            data.append(text("", length: length))
        }
        data.append(volumeDate)
        data.append(volumeDate)
        data.append(Self.unspecifiedVolumeDate)
        data.append(Self.unspecifiedVolumeDate)
        data.append(1)

        return Self.padded(data)
    }

    private func directory(_ kind: NameKind, at extent: Extent, fileExtents: [Extent]) -> Data {
        var records = [
            directoryRecord(identifier: Data([0]), extent: extent, isDirectory: true),
            directoryRecord(identifier: Data([1]), extent: extent, isDirectory: true),
        ]

        let entries = zip(files, fileExtents).map { file, fileExtent in
            switch kind {
            case .primary:
                (name: Data(Self.primaryName(for: file.name).utf8), suffix: Data(";1".utf8), extent: fileExtent)
            case .joliet:
                (name: Self.bigEndianUTF16(file.name), suffix: Data(), extent: fileExtent)
            }
        }
        /// The version number after a primary name doesn't count towards the order.
        records += entries
            .sorted { $0.name.lexicographicallyPrecedes($1.name) }
            .map { directoryRecord(identifier: $0.name + $0.suffix, extent: $0.extent, isDirectory: false) }

        var data = Data()
        for record in records {
            /// Records can't continue from one sector to the next.
            if data.count % Self.sectorSize + record.count > Self.sectorSize {
                data = Self.padded(data)
            }
            data.append(record)
        }
        return Self.padded(data)
    }

    private func directoryRecord(identifier: Data, extent: Extent, isDirectory: Bool) -> Data {
        let unpaddedLength = 33 + identifier.count
        let length = unpaddedLength + unpaddedLength % 2

        var data = Data([UInt8(length), 0])
        data.append(Self.bothEndian(UInt32(extent.sector)))
        data.append(Self.bothEndian(UInt32(extent.length)))
        data.append(contentsOf: [
            UInt8(clamping: (date.year ?? 1900) - 1900),
            UInt8(date.month ?? 1),
            UInt8(date.day ?? 1),
            UInt8(date.hour ?? 0),
            UInt8(date.minute ?? 0),
            UInt8(date.second ?? 0),
            0,
        ])
        data.append(contentsOf: [isDirectory ? 2 : 0, 0, 0])
        data.append(Self.bothEndian(UInt16(1)))
        data.append(UInt8(identifier.count))
        data.append(identifier)
        data.append(Data(count: length - unpaddedLength))
        return data
    }

    private var volumeDate: Data {
        let digits = String(
            format: "%04d%02d%02d%02d%02d%02d00",
            date.year ?? 0, date.month ?? 0, date.day ?? 0, date.hour ?? 0, date.minute ?? 0, date.second ?? 0
        )
        return Data(digits.utf8) + Data([0])
    }

    private static let unspecifiedVolumeDate = Data(repeating: 0x30, count: 16) + Data([0])

    private static let pathTableLength = 10

    /// A path table with only the root directory, whose numbers are already in the byte order of the table.
    private static func pathTable(rootSector: UInt32, parent: UInt16) -> Data {
        Data([1, 0]) + bytes(rootSector) + bytes(parent) + Data([0, 0])
    }

    // MARK: - Names

    private static func isIdentifierCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"): true
        default: false
        }
    }

    /// Limited to what both kinds of names can have without being shortened: ASCII, with up to 30 characters besides the dot.
    private static func isValid(fileName: String) -> Bool {
        let allowedPunctuation = Set("-_.".utf8)
        return fileName.utf8.allSatisfy { byte in
            isIdentifierCharacter(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || allowedPunctuation.contains(byte)
        }
        && !fileName.hasPrefix(".")
        && !fileName.hasSuffix(".")
        && (2...31).contains(primaryName(for: fileName).utf8.count)
    }

    /// The name for systems without Joliet, with uppercase letters, digits, underscores and exactly one dot.
    private static func primaryName(for fileName: String) -> String {
        func identifier(_ text: Substring) -> String {
            String(decoding: text.uppercased().utf8.map { isIdentifierCharacter($0) ? $0 : UInt8(ascii: "_") }, as: UTF8.self)
        }

        guard let dot = fileName.lastIndex(of: ".") else { return identifier(fileName[...]) + "." }
        return identifier(fileName[..<dot]) + "." + identifier(fileName[fileName.index(after: dot)...])
    }

    // MARK: - Encoding

    private static func sectorCount(for length: Int) -> Int {
        (length + sectorSize - 1) / sectorSize
    }

    private static func padded(_ data: Data) -> Data {
        data + Data(count: sectorCount(for: data.count) * sectorSize - data.count)
    }

    private static func bytes(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value) { Data($0) }
    }

    private static func bothEndian(_ value: some FixedWidthInteger) -> Data {
        bytes(value.littleEndian) + bytes(value.bigEndian)
    }

    private static func bigEndianUTF16(_ string: String) -> Data {
        string.utf16.reduce(into: Data()) { $0.append(bytes($1.bigEndian)) }
    }
}
