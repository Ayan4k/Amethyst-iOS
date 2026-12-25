// UnzipKitReplacement.swift
//
// Pure-Swift replacement for the external UnzipKit framework
// (UZKArchive / UZKFileInfo), covering exactly the API surface the
// launcher's Swift call sites use, plus a few cheap extras from the
// original headers. No call-site changes are required: the class
// names, @objc selectors, throwing behaviour and the NSProgress /
// KVO shape (`progress.fractionCompleted`) match what the bridging
// header used to import from UnzipKit.h.
//
// Supported:
//   * Reading: stored (0) and deflate (8) entries, ZIP64 (end of
//     central directory record/locator and the 0x0001 extra field),
//     data descriptors, prepended data (self-extracting stubs),
//     directory entries, UTF-8 names (CP-1252 fallback), DOS
//     timestamps plus the UT (0x5455) extra field, POSIX permissions
//     from Unix-made archives, CRC-32 verification on every extract,
//     traditional ZipCrypto decryption when `password` is set.
//   * Writing (writeIntoBuffer / writeData / deleteFile): streaming
//     deflate, ZIP64 when a size/offset/count overflows 32 bits,
//     append to an existing archive, create-on-write for a path that
//     does not exist yet (world export relies on this). Rewriting an
//     existing entry name replaces it in the central directory; the
//     old local data is orphaned, so the file does not shrink.
//
// Not supported (throws UZKErrorCode.badZipFile with a clear
// message): bzip2 (12), LZMA (14), Deflate64 (9, code 115 as in the
// original), Zstandard (93), WinZip AES (99), multi-disk archives,
// and writing encrypted entries. No call site uses passwords, so
// encrypted entries simply fail to extract, as they did before
// (there was never a password prompt).
//
// The only external dependency is the system zlib (`import zlib`),
// used for raw inflate/deflate and CRC-32; the link needs `-lz`.
//
// Behaviour notes / deliberate deviations from UnzipKit:
//   * Entries are parsed once at init and cached; external changes
//     to the file afterwards are not picked up (our own writes are).
//   * `progress` is left in place after an operation finishes
//     instead of being nilled out, so KVO observers do not see the
//     fraction snap back to 0 before they unregister.
//   * extractFiles(to:overwrite:) refuses entries that would escape
//     the destination (absolute paths, ".." components) and writes
//     symlink entries as regular files instead of creating links.
//     Extracted files/directories get owner read/write (execute for
//     directories) OR-ed into the archived permissions so an
//     imported world is always writable by the game.
//   * With overwrite == false, an already-existing destination file
//     is skipped rather than treated as an error.
//   * init(path:) on a missing path succeeds as an empty, writable
//     archive (matching UnzipKit, and required by world export,
//     which deletes the target zip before opening it); reading from
//     it then throws fileNotFoundInArchive. An existing file that is
//     not a zip throws badZipFile from init. A zero-byte file is
//     treated as an empty archive.

import Foundation
import Darwin
import zlib

/// Error domain for every NSError this file throws. Call sites only
/// ever read `localizedDescription`, so the exact string is free.
public let UZKErrorDomain = "UZKErrorDomain"

/// Same raw values as UZKErrorCode in the original UZKArchive.h.
@objc public enum UZKErrorCode: Int {
    case zlibError = -1
    case parameterError = -102
    case badZipFile = -103
    case internalError = -104
    case crcError = -105
    case archiveNotFound = 101
    case fileNavigationError = 102
    case fileNotFoundInArchive = 103
    case outputError = 104
    case outputErrorPathIsAFile = 105
    case invalidPassword = 106
    case fileRead = 107
    case fileOpenForWrite = 108
    case fileWrite = 109
    case fileCloseWriting = 110
    case deleteFile = 111
    case mixedModeAccess = 112
    case readComment = 113
    case preCRCMismatch = 114
    case deflate64 = 115
    case userCancelled = 116
}

/// Same raw values as UZKCompressionMethod in the original
/// UZKFileInfo.h (a compression *level*, despite the name).
@objc public enum UZKCompressionMethod: Int {
    case `default` = -1
    case none = 0
    case fastest = 1
    case best = 9
}

/// Key under which extractFiles(to:overwrite:) publishes the
/// UZKFileInfo currently being extracted in `progress.userInfo`.
public let UZKProgressInfoKeyFileInfoExtracting =
    ProgressUserInfoKey(rawValue: "UZKProgressInfoKeyFileInfoExtracting")

private func uzkError(_ code: UZKErrorCode, _ message: String) -> NSError {
    NSError(domain: UZKErrorDomain, code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message])
}

private func uzkPOSIXError(_ code: UZKErrorCode, _ what: String) -> NSError {
    let reason = String(cString: strerror(errno))
    return uzkError(code, "\(what): \(reason)")
}

// MARK: - Central-directory entry

private struct UZKEntry {
    var filename: String
    var method: UInt16
    var flags: UInt16
    var crc: UInt32
    var compressedSize: UInt64
    var uncompressedSize: UInt64
    /// Offset of the local header, relative to the start of the zip
    /// data (i.e. excluding any prepended stub).
    var localHeaderOffset: UInt64
    var externalAttributes: UInt32
    var versionMadeBy: UInt16
    var dosTime: UInt16
    var dosDate: UInt16
    /// Unix mtime from the UT extra field, when present.
    var unixTimestamp: Int64?

    var isEncrypted: Bool { flags & 0x0001 != 0 }
    var usesDataDescriptor: Bool { flags & 0x0008 != 0 }

    var posixMode: UInt32 {
        // Only Unix-made archives (creator system 3) carry a mode in
        // the high half of the external attributes.
        guard versionMadeBy >> 8 == 3 else { return 0 }
        return externalAttributes >> 16
    }

    var isDirectory: Bool {
        filename.hasSuffix("/") || (posixMode & 0o170000) == 0o040000
    }

    var timestamp: Date {
        if let unixTimestamp {
            return Date(timeIntervalSince1970: TimeInterval(unixTimestamp))
        }
        let year = Int(dosDate >> 9) + 1980
        let month = Int((dosDate >> 5) & 0x0F)
        let day = Int(dosDate & 0x1F)
        guard (1...12).contains(month), (1...31).contains(day) else {
            return Date(timeIntervalSince1970: 0)
        }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = Int(dosTime >> 11)
        components.minute = Int((dosTime >> 5) & 0x3F)
        components.second = Int(dosTime & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: components)
            ?? Date(timeIntervalSince1970: 0)
    }
}

// MARK: - UZKFileInfo

@objc(UZKFileInfo)
public class UZKFileInfo: NSObject {
    @objc public private(set) var filename: String
    @objc public private(set) var timestamp: Date
    @objc public private(set) var CRC: UInt
    @objc public private(set) var uncompressedSize: UInt64
    @objc public private(set) var compressedSize: UInt64
    @objc public private(set) var isEncryptedWithPassword: Bool
    @objc public private(set) var isDirectory: Bool
    @objc public private(set) var compressionMethod: UZKCompressionMethod
    @objc public private(set) var posixPermissions: Int16

    // fileprivate: UZKEntry is private to this file, so an internal
    // initializer cannot use it as a parameter type. Every call site
    // (listFileInfo / performOnFilesInArchive / extractFiles) is in
    // this same file.
    fileprivate init(entry: UZKEntry) {
        filename = entry.filename
        timestamp = entry.timestamp
        CRC = UInt(entry.crc)
        uncompressedSize = entry.uncompressedSize
        compressedSize = entry.compressedSize
        isEncryptedWithPassword = entry.isEncrypted
        isDirectory = entry.isDirectory
        compressionMethod = entry.method == 0 ? .none : .default
        posixPermissions = Int16(bitPattern: UInt16(entry.posixMode & 0o7777))
        super.init()
    }
}

// MARK: - Little-endian helpers

private func uzkU16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
}

private func uzkU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
        | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
}

private func uzkU64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
    UInt64(uzkU32(bytes, offset)) | UInt64(uzkU32(bytes, offset + 4)) << 32
}

private func uzkAppendU16(_ value: UInt16, to data: inout Data) {
    var little = value.littleEndian
    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
}

private func uzkAppendU32(_ value: UInt32, to data: inout Data) {
    var little = value.littleEndian
    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
}

private func uzkAppendU64(_ value: UInt64, to data: inout Data) {
    var little = value.littleEndian
    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
}

/// Zip names/comments are UTF-8 when flag bit 11 is set and
/// nominally CP-437 otherwise; like UnzipKit we try UTF-8 first and
/// fall back to CP-1252, which covers the names real packs use.
private func uzkDecodeString(_ bytes: ArraySlice<UInt8>) -> String {
    let data = Data(bytes)
    if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
    if let cp1252 = String(data: data, encoding: .windowsCP1252) {
        return cp1252
    }
    return String(data: data, encoding: .isoLatin1) ?? ""
}

/// Reads exactly `count` bytes at `offset`, or fewer at EOF.
private func uzkPread(_ fd: Int32, count: Int, offset: UInt64) -> Data {
    var data = Data(count: count)
    var done = 0
    while done < count {
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.pread(fd, base + done, count - done,
                                off_t(offset) + off_t(done))
        }
        if read < 0 {
            if errno == EINTR { continue }
            break
        }
        if read == 0 { break }
        done += read
    }
    data.count = done
    return data
}

private func uzkWriteAll(_ fd: Int32, _ data: Data) -> Bool {
    var done = 0
    while done < data.count {
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return Darwin.write(fd, base + done, data.count - done)
        }
        if written < 0 {
            if errno == EINTR { continue }
            return false
        }
        done += written
    }
    return true
}

// MARK: - Traditional ZipCrypto (decryption only)

private struct UZKZipCrypto {
    private var keys: [UInt32] = [0x12345678, 0x23456789, 0x34567890]
    private static let table: [UInt32] = (0...255).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
        }
        return crc
    }

    init(password: String) {
        for byte in password.utf8 { updateKeys(with: byte) }
    }

    private mutating func updateKeys(with byte: UInt8) {
        keys[0] = Self.table[Int((keys[0] ^ UInt32(byte)) & 0xFF)]
            ^ (keys[0] >> 8)
        keys[1] = keys[1] &+ (keys[0] & 0xFF)
        keys[1] = keys[1] &* 134775813 &+ 1
        keys[2] = Self.table[Int((keys[2] ^ (keys[1] >> 24)) & 0xFF)]
            ^ (keys[2] >> 8)
    }

    /// Decrypts in place. The 12-byte encryption header goes through
    /// here first; its last byte is the password check byte.
    mutating func decrypt(_ bytes: UnsafeMutablePointer<UInt8>, count: Int) {
        for index in 0..<count {
            let temp = keys[2] | 2
            let plain = bytes[index]
                ^ UInt8(truncatingIfNeeded: (temp &* (temp ^ 1)) >> 8)
            bytes[index] = plain
            updateKeys(with: plain)
        }
    }
}

// MARK: - UZKArchive

@objc(UZKArchive)
public class UZKArchive: NSObject {
    /// Path of the archive file (the original exposed this as the
    /// weak, nullable `filename` / `fileURL` pair).
    @objc public private(set) var filename: String?
    @objc public private(set) var fileURL: URL?
    /// Password used to decrypt ZipCrypto entries. No call site sets
    /// this; AES entries are rejected regardless.
    @objc public var password: String?
    /// Global archive comment, when present.
    @objc public var comment: String?
    /// Progress of the current/last operation. Observed via KVO on
    /// `progress.fractionCompleted` during world import, hence
    /// `dynamic`.
    @objc public dynamic var progress: Progress?

    private let path: String
    private var entries: [UZKEntry] = []
    /// Bytes of prepended stub before the zip data proper.
    private var shift: UInt64 = 0
    /// Absolute file offset where the central directory starts;
    /// appends truncate here and rewrite the directory.
    private var centralDirectoryStart: UInt64 = 0
    private var fileExists = false
    /// Serialises operations; recursive because
    /// performOnFilesInArchive callbacks call extractData.
    private let lock = NSRecursiveLock()

    // MARK: Initialisation

    @objc(initWithPath:error:)
    public init(path: String) throws {
        self.path = path
        super.init()
        try load()
        filename = path
        fileURL = URL(fileURLWithPath: path)
    }

    @objc(initWithURL:error:)
    public convenience init(url: URL) throws {
        try self.init(path: url.path)
    }

    @objc(initWithPath:password:error:)
    public convenience init(path: String, password: String?) throws {
        try self.init(path: path)
        self.password = password
    }

    @objc(initWithURL:password:error:)
    public convenience init(url: URL, password: String?) throws {
        try self.init(path: url.path)
        self.password = password
    }

    /// Parses the central directory. A missing or zero-byte file is
    /// an empty archive (created on first write); an existing
    /// non-zip file throws.
    private func load() throws {
        guard !path.isEmpty else {
            throw uzkError(.archiveNotFound, "No archive path was given.")
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default
                .attributesOfItem(atPath: path)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileReadNoSuchFileError {
            return // empty, writable archive, created on first write
        } catch {
            throw uzkError(.archiveNotFound,
                           "Could not open \(path): \(error.localizedDescription)")
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular
        else {
            throw uzkError(.archiveNotFound,
                           "\(path) is not a regular file.")
        }
        fileExists = true
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        if fileSize == 0 { return }
        guard fileSize >= 22 else { throw notAZip() }

        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else {
            throw uzkPOSIXError(.archiveNotFound,
                                "Could not open \(path)")
        }
        defer { Darwin.close(fd) }

        // Find the End Of Central Directory record by scanning the
        // tail (22-byte record + up to 64K of comment).
        let tailCount = Int(min(fileSize, 22 + 65535))
        let tail = [UInt8](uzkPread(fd, count: tailCount,
                                     offset: fileSize - UInt64(tailCount)))
        guard tail.count == tailCount else { throw notAZip() }
        var eocdOffset: Int? // within `tail`
        // Prefer a record whose comment ends exactly at EOF; fall
        // back to one with trailing junk after it (some jars).
        for exact in [true, false] where eocdOffset == nil {
            var index = tailCount - 22
            while index >= 0 {
                if uzkU32(tail, index) == 0x06054B50 {
                    let end = index + 22 + Int(uzkU16(tail, index + 20))
                    if exact ? end == tailCount : end <= tailCount {
                        eocdOffset = index
                        break
                    }
                }
                index -= 1
            }
        }
        guard let eocd = eocdOffset else { throw notAZip() }
        let eocdFileOffset = fileSize - UInt64(tailCount) + UInt64(eocd)

        let diskNumber = uzkU16(tail, eocd + 4)
        let directoryDisk = uzkU16(tail, eocd + 6)
        var entryCount = UInt64(uzkU16(tail, eocd + 10))
        var directorySize = UInt64(uzkU32(tail, eocd + 12))
        var directoryOffset = UInt64(uzkU32(tail, eocd + 16))
        let commentLength = Int(uzkU16(tail, eocd + 20))
        if commentLength > 0 {
            comment = uzkDecodeString(
                tail[(eocd + 22)..<(eocd + 22 + commentLength)])
        }
        guard diskNumber == 0, directoryDisk == 0 else {
            throw uzkError(.badZipFile,
                           "Multi-disk zip archives are not supported.")
        }

        // ZIP64: saturated fields mean the real values live in the
        // ZIP64 EOCD record, located via the locator just before the
        // plain EOCD.
        if entryCount == 0xFFFF || directorySize == 0xFFFFFFFF
            || directoryOffset == 0xFFFFFFFF {
            guard eocdFileOffset >= 20 else { throw notAZip() }
            let locator = [UInt8](uzkPread(fd, count: 20,
                                           offset: eocdFileOffset - 20))
            guard locator.count == 20,
                  uzkU32(locator, 0) == 0x07064B50 else { throw notAZip() }
            // The record sits immediately before the locator. Scan
            // backwards for its signature (its size field says where
            // it ends) rather than trusting the locator's offset,
            // which is stub-relative like every other offset.
            let locatorOffset = eocdFileOffset - 20
            let scanCount = Int(min(locatorOffset, 65536))
            let scan = [UInt8](uzkPread(
                fd, count: scanCount,
                offset: locatorOffset - UInt64(scanCount)))
            var record: [UInt8] = []
            var recordFileOffset: UInt64 = 0
            var scanIndex = scanCount - 56
            while scanIndex >= 0 {
                if uzkU32(scan, scanIndex) == 0x06064B50,
                   UInt64(scanIndex) + 12 + uzkU64(scan, scanIndex + 4)
                       == UInt64(scanCount) {
                    record = Array(scan[scanIndex..<(scanIndex + 56)])
                    recordFileOffset = locatorOffset
                        - UInt64(scanCount - scanIndex)
                    break
                }
                scanIndex -= 1
            }
            guard !record.isEmpty else { throw notAZip() }
            if uzkU32(record, 16) != 0 || uzkU32(record, 20) != 0 {
                throw uzkError(.badZipFile,
                               "Multi-disk zip archives are not supported.")
            }
            entryCount = uzkU64(record, 32)
            directorySize = uzkU64(record, 40)
            directoryOffset = uzkU64(record, 48)
            // Stub size: where the directory + record actually end
            // versus where the stored offsets say they should.
            let expectedEnd = directoryOffset + directorySize
            let actualEnd = recordFileOffset
            shift = actualEnd >= expectedEnd ? actualEnd - expectedEnd : 0
        } else {
            let expectedEnd = directoryOffset + directorySize
            shift = eocdFileOffset >= expectedEnd
                ? eocdFileOffset - expectedEnd : 0
        }

        guard directorySize <= fileSize,
              directoryOffset <= fileSize - directorySize,
              shift <= fileSize - directorySize - directoryOffset,
              entryCount <= 10_000_000 else { throw notAZip() }
        centralDirectoryStart = directoryOffset + shift
        let directory = [UInt8](uzkPread(fd, count: Int(directorySize),
                                         offset: centralDirectoryStart))
        guard directory.count == Int(directorySize) else { throw notAZip() }
        entries = try Self.parseCentralDirectory(directory,
                                                 count: entryCount)
    }

    private func notAZip() -> NSError {
        uzkError(.badZipFile,
                 "\((path as NSString).lastPathComponent) is not a valid zip archive.")
    }

    private static func parseCentralDirectory(_ bytes: [UInt8],
                                              count: UInt64) throws -> [UZKEntry] {
        var result: [UZKEntry] = []
        result.reserveCapacity(Int(min(count, 100_000)))
        var offset = 0
        for _ in 0..<count {
            guard offset + 46 <= bytes.count,
                  uzkU32(bytes, offset) == 0x02014B50 else {
                throw uzkError(.badZipFile,
                               "The zip central directory is corrupted.")
            }
            let nameLength = Int(uzkU16(bytes, offset + 28))
            let extraLength = Int(uzkU16(bytes, offset + 30))
            let commentLength = Int(uzkU16(bytes, offset + 32))
            let nameStart = offset + 46
            let extraStart = nameStart + nameLength
            let entryEnd = extraStart + extraLength + commentLength
            guard entryEnd <= bytes.count else {
                throw uzkError(.badZipFile,
                               "The zip central directory is corrupted.")
            }
            var entry = UZKEntry(
                filename: uzkDecodeString(bytes[nameStart..<extraStart]),
                method: uzkU16(bytes, offset + 10),
                flags: uzkU16(bytes, offset + 8),
                crc: uzkU32(bytes, offset + 16),
                compressedSize: UInt64(uzkU32(bytes, offset + 20)),
                uncompressedSize: UInt64(uzkU32(bytes, offset + 24)),
                localHeaderOffset: UInt64(uzkU32(bytes, offset + 42)),
                externalAttributes: uzkU32(bytes, offset + 38),
                versionMadeBy: uzkU16(bytes, offset + 4),
                dosTime: uzkU16(bytes, offset + 12),
                dosDate: uzkU16(bytes, offset + 14),
                unixTimestamp: nil)

            // Extra fields: ZIP64 sizes/offset (only the fields that
            // were saturated, in uncompressed/compressed/offset
            // order) and the UT timestamp.
            var extra = extraStart
            let extraEnd = extraStart + extraLength
            while extra + 4 <= extraEnd {
                let tag = uzkU16(bytes, extra)
                let size = Int(uzkU16(bytes, extra + 2))
                let body = extra + 4
                guard body + size <= extraEnd else { break }
                if tag == 0x0001 {
                    var field = body
                    if entry.uncompressedSize == 0xFFFFFFFF, field + 8 <= body + size {
                        entry.uncompressedSize = uzkU64(bytes, field)
                        field += 8
                    }
                    if entry.compressedSize == 0xFFFFFFFF, field + 8 <= body + size {
                        entry.compressedSize = uzkU64(bytes, field)
                        field += 8
                    }
                    if entry.localHeaderOffset == 0xFFFFFFFF, field + 8 <= body + size {
                        entry.localHeaderOffset = uzkU64(bytes, field)
                        field += 8
                    }
                } else if tag == 0x5455, size >= 5, bytes[body] & 1 != 0 {
                    entry.unixTimestamp = Int64(Int32(bitPattern:
                        uzkU32(bytes, body + 1)))
                }
                extra = body + size
            }

            result.append(entry)
            offset = entryEnd
        }
        return result
    }

    // MARK: Identification

    @objc public class func pathIsAZip(_ filePath: String) -> Bool {
        guard let archive = try? UZKArchive(path: filePath),
              archive.fileExists else { return false }
        return !archive.entries.isEmpty || hasZipSignature(filePath)
    }

    @objc public class func urlIsAZip(_ fileURL: URL) -> Bool {
        pathIsAZip(fileURL.path)
    }

    private static func hasZipSignature(_ filePath: String) -> Bool {
        let fd = Darwin.open(filePath, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let head = [UInt8](uzkPread(fd, count: 4, offset: 0))
        guard head.count == 4 else { return false }
        let signature = uzkU32(head, 0)
        // Local header, empty archive (bare EOCD), spanned marker.
        return signature == 0x04034B50 || signature == 0x06054B50
            || signature == 0x08074B50
    }

    // MARK: Listing

    @objc(listFilenames:)
    public func listFilenames() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.filename)
    }

    @objc(listFileInfo:)
    public func listFileInfo() throws -> [UZKFileInfo] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(UZKFileInfo.init(entry:))
    }

    @objc public func isPasswordProtected() -> Bool {
        entries.contains(where: \.isEncrypted)
    }

    /// True when the archive is unencrypted, or `password` decrypts
    /// the first encrypted entry's header check byte.
    @objc public func validatePassword() -> Bool {
        guard let entry = entries.first(where: \.isEncrypted) else {
            return true
        }
        guard let password, !password.isEmpty,
              entry.compressedSize >= 12,
              let header = try? readEntryHeader(entry, count: 12)
        else { return false }
        var crypto = UZKZipCrypto(password: password)
        var bytes = [UInt8](header)
        bytes.withUnsafeMutableBufferPointer { buffer in
            if let base = buffer.baseAddress {
                crypto.decrypt(base, count: buffer.count)
            }
        }
        return bytes.last == Self.checkByte(for: entry)
    }

    private static func checkByte(for entry: UZKEntry) -> UInt8 {
        // With a data descriptor the CRC is not known when the
        // header is written, so the DOS time's high byte is used.
        entry.usesDataDescriptor
            ? UInt8(truncatingIfNeeded: entry.dosTime >> 8)
            : UInt8(truncatingIfNeeded: entry.crc >> 24)
    }

    // MARK: Extraction core

    /// Offset of the entry's compressed data, from its local header
    /// (whose name/extra lengths may differ from the central copy).
    private func entryDataOffset(_ entry: UZKEntry, fd: Int32) throws -> UInt64 {
        let fileSize = UInt64(max(lseek(fd, 0, SEEK_END), 0))
        guard entry.localHeaderOffset <= fileSize,
              shift <= fileSize - entry.localHeaderOffset else {
            throw uzkError(.badZipFile,
                           "Entry \(entry.filename) points outside the archive.")
        }
        let headerOffset = entry.localHeaderOffset + shift
        let header = [UInt8](uzkPread(fd, count: 30, offset: headerOffset))
        guard header.count == 30, uzkU32(header, 0) == 0x04034B50 else {
            throw uzkError(.badZipFile,
                           "Entry \(entry.filename) has a corrupted local header.")
        }
        let nameLength = UInt64(uzkU16(header, 26))
        let extraLength = UInt64(uzkU16(header, 28))
        return headerOffset + 30 + nameLength + extraLength
    }

    private func readEntryHeader(_ entry: UZKEntry, count: Int) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else {
            throw uzkPOSIXError(.archiveNotFound, "Could not open \(path)")
        }
        defer { Darwin.close(fd) }
        let offset = try entryDataOffset(entry, fd: fd)
        return uzkPread(fd, count: count, offset: offset)
    }

    private func unsupportedMethodError(_ entry: UZKEntry) -> NSError {
        switch entry.method {
        case 9:
            return uzkError(.deflate64,
                            "\(entry.filename) uses Deflate64 compression, which is not supported.")
        case 12:
            return uzkError(.badZipFile,
                            "\(entry.filename) uses bzip2 compression, which is not supported.")
        case 14:
            return uzkError(.badZipFile,
                            "\(entry.filename) uses LZMA compression, which is not supported.")
        case 93:
            return uzkError(.badZipFile,
                            "\(entry.filename) uses Zstandard compression, which is not supported.")
        case 99:
            return uzkError(.invalidPassword,
                            "\(entry.filename) is AES-encrypted, which is not supported.")
        default:
            return uzkError(.badZipFile,
                            "\(entry.filename) uses unsupported compression method \(entry.method).")
        }
    }

    /// Streams one entry's decompressed bytes to `sink`, verifying
    /// size and CRC-32. `onProgress` receives decompressed bytes so
    /// far for this entry.
    private func extractEntry(_ entry: UZKEntry,
                              onProgress: ((UInt64) -> Void)? = nil,
                              sink: (Data) throws -> Void) throws {
        if entry.isDirectory {
            onProgress?(0)
            return
        }
        guard entry.method == 0 || entry.method == 8 else {
            throw unsupportedMethodError(entry)
        }
        var crypto: UZKZipCrypto?
        var payloadSize = entry.compressedSize
        if entry.isEncrypted {
            guard let password, !password.isEmpty else {
                throw uzkError(.invalidPassword,
                               "\(entry.filename) is password-protected.")
            }
            guard payloadSize >= 12 else {
                throw uzkError(.badZipFile,
                               "Entry \(entry.filename) is corrupted.")
            }
            crypto = UZKZipCrypto(password: password)
            payloadSize -= 12
        }

        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else {
            throw uzkPOSIXError(.archiveNotFound, "Could not open \(path)")
        }
        defer { Darwin.close(fd) }
        var readOffset = try entryDataOffset(entry, fd: fd)
        let fileSize = UInt64(max(lseek(fd, 0, SEEK_END), 0))
        guard readOffset <= fileSize,
              entry.compressedSize <= fileSize - readOffset else {
            throw uzkError(.badZipFile,
                           "Entry \(entry.filename) extends past the end of the archive.")
        }

        if crypto != nil {
            var header = [UInt8](uzkPread(fd, count: 12, offset: readOffset))
            guard header.count == 12 else {
                throw uzkError(.fileRead,
                               "Could not read \(entry.filename).")
            }
            header.withUnsafeMutableBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    crypto!.decrypt(base, count: buffer.count)
                }
            }
            guard header.last == Self.checkByte(for: entry) else {
                throw uzkError(.invalidPassword,
                               "The password does not unlock \(entry.filename).")
            }
            readOffset += 12
        }

        var crc = crc32(0, nil, 0)
        var produced: UInt64 = 0
        func emit(_ chunk: Data) throws {
            if chunk.isEmpty { return }
            // Refuse to produce more than the directory promised, so
            // a crafted archive cannot fill memory/disk first and
            // fail the size check afterwards.
            guard produced + UInt64(chunk.count)
                    <= entry.uncompressedSize else {
                throw uzkError(.badZipFile,
                               "Entry \(entry.filename) decompresses to more than its declared size.")
            }
            crc = chunk.withUnsafeBytes { buffer in
                crc32(crc, buffer.baseAddress?
                    .assumingMemoryBound(to: Bytef.self),
                      uInt(chunk.count))
            }
            produced += UInt64(chunk.count)
            try sink(chunk)
            onProgress?(produced)
            if progress?.isCancelled == true {
                throw uzkError(.userCancelled, "Extraction was cancelled.")
            }
        }

        let chunkSize = 256 * 1024
        if entry.method == 0 {
            var remaining = payloadSize
            while remaining > 0 {
                let wanted = Int(min(UInt64(chunkSize), remaining))
                var chunk = uzkPread(fd, count: wanted, offset: readOffset)
                guard chunk.count == wanted else {
                    throw uzkError(.fileRead,
                                   "Could not read \(entry.filename).")
                }
                readOffset += UInt64(wanted)
                remaining -= UInt64(wanted)
                if crypto != nil {
                    chunk.withUnsafeMutableBytes { buffer in
                        if let base = buffer.baseAddress?
                            .assumingMemoryBound(to: UInt8.self) {
                            crypto!.decrypt(base, count: buffer.count)
                        }
                    }
                }
                try emit(chunk)
            }
        } else {
            var stream = z_stream()
            stream.zalloc = nil
            stream.zfree = nil
            stream.opaque = nil
            guard inflateInit2_(&stream, -15, zlibVersion(),
                                Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else {
                throw uzkError(.zlibError, "Could not start zlib inflate.")
            }
            defer { inflateEnd(&stream) }

            var remaining = payloadSize
            var input = Data()
            let outputCapacity = chunkSize
            var output = Data(count: outputCapacity)
            var finished = false
            while !finished {
                if stream.avail_in == 0 {
                    if remaining == 0 { break }
                    let wanted = Int(min(UInt64(chunkSize), remaining))
                    input = uzkPread(fd, count: wanted, offset: readOffset)
                    guard input.count == wanted else {
                        throw uzkError(.fileRead,
                                       "Could not read \(entry.filename).")
                    }
                    readOffset += UInt64(wanted)
                    remaining -= UInt64(wanted)
                    if crypto != nil {
                        input.withUnsafeMutableBytes { buffer in
                            if let base = buffer.baseAddress?
                                .assumingMemoryBound(to: UInt8.self) {
                                crypto!.decrypt(base, count: buffer.count)
                            }
                        }
                    }
                    stream.next_in = input.withUnsafeMutableBytes { buffer in
                        buffer.baseAddress?
                            .assumingMemoryBound(to: Bytef.self)
                    }
                    stream.avail_in = uInt(input.count)
                }
                stream.next_out = output.withUnsafeMutableBytes { buffer in
                    buffer.baseAddress?.assumingMemoryBound(to: Bytef.self)
                }
                stream.avail_out = uInt(outputCapacity)
                let status = inflate(&stream, Z_NO_FLUSH)
                let made = outputCapacity - Int(stream.avail_out)
                if made > 0 {
                    try emit(output.prefix(made))
                }
                if status == Z_STREAM_END {
                    finished = true
                } else if status != Z_OK {
                    // A wrong ZipCrypto password that slipped past
                    // the 1-in-256 check byte lands here.
                    if entry.isEncrypted {
                        throw uzkError(.invalidPassword,
                                       "The password does not unlock \(entry.filename).")
                    }
                    throw uzkError(.zlibError,
                                   "Could not decompress \(entry.filename) (zlib error \(status)).")
                } else if made == 0 && stream.avail_in == 0 && remaining == 0 {
                    break
                }
            }
        }

        guard produced == entry.uncompressedSize else {
            throw uzkError(.badZipFile,
                           "Entry \(entry.filename) decompressed to \(produced) bytes, expected \(entry.uncompressedSize).")
        }
        guard UInt32(truncatingIfNeeded: crc) == entry.crc else {
            if entry.isEncrypted {
                throw uzkError(.invalidPassword,
                               "The password does not unlock \(entry.filename).")
            }
            throw uzkError(.crcError,
                           "Entry \(entry.filename) failed its CRC check.")
        }
    }

    private func entry(named filename: String) throws -> UZKEntry {
        guard let entry = entries.first(where: { $0.filename == filename })
        else {
            throw uzkError(.fileNotFoundInArchive,
                           "\(filename) was not found in the archive.")
        }
        return entry
    }

    private func beginProgress(totalUnitCount: Int64) -> Progress {
        let operation = Progress(totalUnitCount: max(totalUnitCount, 1))
        progress = operation
        return operation
    }

    // MARK: Extract to memory

    @objc(extractData:error:)
    public func extractData(_ fileInfo: UZKFileInfo) throws -> Data {
        try extractData(fromFile: fileInfo.filename)
    }

    @objc(extractDataFromFile:error:)
    public func extractData(fromFile filePath: String) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let entry = try entry(named: filePath)
        let operation = beginProgress(
            totalUnitCount: Int64(clamping: entry.uncompressedSize))
        var data = Data()
        data.reserveCapacity(Int(min(entry.uncompressedSize, 64 << 20)))
        try extractEntry(entry, onProgress: { produced in
            operation.completedUnitCount = Int64(clamping: produced)
        }) { chunk in
            data.append(chunk)
        }
        operation.completedUnitCount = operation.totalUnitCount
        return data
    }

    @objc(extractBufferedDataFromFile:error:action:)
    public func extractBufferedData(
        fromFile filePath: String,
        action: (Data, CGFloat) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        let entry = try entry(named: filePath)
        var produced: UInt64 = 0
        try extractEntry(entry, onProgress: { produced = $0 }) { chunk in
            let fraction = entry.uncompressedSize > 0
                ? CGFloat(produced + UInt64(chunk.count))
                    / CGFloat(entry.uncompressedSize)
                : 1
            action(chunk, min(fraction, 1))
        }
    }

    // MARK: Iteration

    // No @objc: closure parameter with UnsafeMutablePointer<ObjCBool>
    // is not representable in Objective-C. Callers are Swift.
    public func performOnFilesInArchive(
        _ action: (UZKFileInfo, UnsafeMutablePointer<ObjCBool>) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        let operation = beginProgress(totalUnitCount: Int64(entries.count))
        for (index, entry) in entries.enumerated() {
            var stop = ObjCBool(false)
            action(UZKFileInfo(entry: entry), &stop)
            operation.completedUnitCount = Int64(index + 1)
            if stop.boolValue { break }
            if operation.isCancelled {
                throw uzkError(.userCancelled, "Extraction was cancelled.")
            }
        }
    }

    // No @objc: see performOnFilesInArchive above.
    public func performOnDataInArchive(
        _ action: (UZKFileInfo, Data, UnsafeMutablePointer<ObjCBool>) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        for entry in entries {
            let data = try extractData(fromFile: entry.filename)
            var stop = ObjCBool(false)
            action(UZKFileInfo(entry: entry), data, &stop)
            if stop.boolValue { break }
        }
    }

    @objc public func checkDataIntegrity() -> Bool {
        entries.allSatisfy { checkDataIntegrity(ofFile: $0.filename) }
    }

    @objc(checkDataIntegrityOfFile:)
    public func checkDataIntegrity(ofFile filePath: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = try? entry(named: filePath) else { return false }
        return (try? extractEntry(entry) { _ in }) != nil
    }

    // MARK: Extract to disk

    @objc(extractFilesTo:overwrite:error:)
    public func extractFiles(to destinationDirectory: String,
                             overwrite: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            atPath: destinationDirectory,
            withIntermediateDirectories: true, attributes: nil)
        let base = (destinationDirectory as NSString).standardizingPath

        let totalBytes = entries.reduce(UInt64(0)) { total, entry in
            // Capped so crafted sizes cannot overflow the sum.
            let size = entry.isDirectory ? 0 : entry.uncompressedSize
            return size > UInt64.max - total ? UInt64.max : total + size
        }
        let operation = beginProgress(
            totalUnitCount: Int64(clamping: totalBytes))
        var completedBytes: UInt64 = 0
        var directories: [(path: String, entry: UZKEntry)] = []

        for entry in entries {
            // Zip-slip guard: nothing may escape the destination.
            // (World import pre-validates this too; modpack overrides
            // go through ModpackUtils' own safe-path check instead.)
            guard !entry.filename.hasPrefix("/"),
                  !entry.filename.split(separator: "/")
                      .contains("..") else {
                throw uzkError(.outputError,
                               "Entry \(entry.filename) would be extracted outside the destination folder.")
            }
            let destination = ((base as NSString)
                .appendingPathComponent(entry.filename) as NSString)
                .standardizingPath
            guard destination == base
                    || destination.hasPrefix(base + "/") else {
                throw uzkError(.outputError,
                               "Entry \(entry.filename) would be extracted outside the destination folder.")
            }
            operation.setUserInfoObject(
                UZKFileInfo(entry: entry),
                forKey: UZKProgressInfoKeyFileInfoExtracting)
            if operation.isCancelled {
                throw uzkError(.userCancelled, "Extraction was cancelled.")
            }

            if entry.isDirectory {
                try fileManager.createDirectory(
                    atPath: destination,
                    withIntermediateDirectories: true, attributes: nil)
                directories.append((destination, entry))
                continue
            }

            try fileManager.createDirectory(
                atPath: (destination as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true, attributes: nil)
            var isDirectory = ObjCBool(false)
            if fileManager.fileExists(atPath: destination,
                                      isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    throw uzkError(.outputErrorPathIsAFile,
                                   "\(destination) is a directory.")
                }
                if !overwrite {
                    completedBytes += entry.uncompressedSize
                    operation.completedUnitCount =
                        Int64(clamping: completedBytes)
                    continue
                }
                try fileManager.removeItem(atPath: destination)
            }

            // Symlink entries are written as regular files holding
            // the link target text; creating links from an untrusted
            // archive could point later entries outside the staging
            // folder. Nothing extracted here (worlds) needs links.
            let fd = Darwin.open(destination, O_WRONLY | O_CREAT | O_TRUNC,
                                 mode_t(0o644))
            guard fd >= 0 else {
                throw uzkPOSIXError(.outputError,
                                    "Could not create \(destination)")
            }
            let entryBase = completedBytes
            do {
                try extractEntry(entry, onProgress: { produced in
                    operation.completedUnitCount =
                        Int64(clamping: entryBase + produced)
                }) { chunk in
                    guard uzkWriteAll(fd, chunk) else {
                        throw uzkPOSIXError(.outputError,
                                            "Could not write \(destination)")
                    }
                }
            } catch {
                Darwin.close(fd)
                try? fileManager.removeItem(atPath: destination)
                throw error
            }
            Darwin.close(fd)
            completedBytes += entry.uncompressedSize
            operation.completedUnitCount = Int64(clamping: completedBytes)
            applyAttributes(of: entry, to: destination, isDirectory: false)
        }

        // Directory timestamps/permissions last, after children have
        // been written into them.
        for (path, entry) in directories {
            applyAttributes(of: entry, to: path, isDirectory: true)
        }
        operation.completedUnitCount = operation.totalUnitCount
    }

    private func applyAttributes(of entry: UZKEntry, to path: String,
                                 isDirectory: Bool) {
        let archived = mode_t(entry.posixMode & 0o777)
        if archived != 0 {
            // Keep the result usable by the game even if the archive
            // stored read-only permissions.
            let mode = archived | (isDirectory ? mode_t(0o700)
                                               : mode_t(0o600))
            chmod(path, mode)
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: entry.timestamp], ofItemAtPath: path)
    }

    // MARK: Writing

    /// Streams a new entry into the archive. The action receives a
    /// `writeData` block to feed chunks through and returns whether
    /// it succeeded; throwing (or returning false) rolls the archive
    /// back to its previous central directory. The archive file is
    /// complete and valid as soon as this returns, which world
    /// export relies on (it shares the zip while this object is
    /// still alive).
    // No @objc here (unlike the rest of the writing API): the block
    // parameter is a nested throwing closure taking an
    // UnsafeRawPointer, which is not representable in Objective-C.
    // Both call sites are Swift, and one of them throws from inside
    // the block, so the throwing Swift signature is kept as-is.
    public func writeIntoBuffer(
        _ filePath: String,
        block action: ((UnsafeRawPointer?, UInt32) -> Bool) throws -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !filePath.isEmpty else {
            throw uzkError(.parameterError, "No entry name was given.")
        }
        if let password, !password.isEmpty {
            throw uzkError(.invalidPassword,
                           "Writing password-protected entries is not supported.")
        }

        let fd = Darwin.open(path, O_RDWR | O_CREAT, mode_t(0o644))
        guard fd >= 0 else {
            throw uzkPOSIXError(.fileOpenForWrite,
                                "Could not open \(path) for writing")
        }
        defer { Darwin.close(fd) }

        let previousEntries = entries
        let previousDirectoryStart = centralDirectoryStart
        // Drop any same-named entry from the directory (its local
        // data is orphaned) so the new entry replaces it.
        entries.removeAll { $0.filename == filePath }

        func rollback() {
            entries = previousEntries
            centralDirectoryStart = previousDirectoryStart
            ftruncate(fd, off_t(previousDirectoryStart))
            lseek(fd, off_t(previousDirectoryStart), SEEK_SET)
            try? writeCentralDirectory(fd: fd)
        }

        // Truncate the old central directory; the new local entry
        // goes where it was.
        guard ftruncate(fd, off_t(previousDirectoryStart)) == 0,
              lseek(fd, off_t(previousDirectoryStart), SEEK_SET) >= 0 else {
            let error = uzkPOSIXError(.fileWrite,
                                      "Could not prepare \(path)")
            rollback()
            throw error
        }

        let (dosTime, dosDate) = Self.dosDateTime(from: Date())
        let nameBytes = [UInt8](filePath.utf8)
        // Local header with a ZIP64 extra field reserved up front,
        // so CRC/sizes can be patched in place after streaming
        // (no data descriptor needed; the file is seekable).
        var header = Data()
        uzkAppendU32(0x04034B50, to: &header)
        uzkAppendU16(45, to: &header) // version needed (ZIP64 extra)
        uzkAppendU16(0x0800, to: &header) // UTF-8 name
        uzkAppendU16(8, to: &header) // deflate
        uzkAppendU16(dosTime, to: &header)
        uzkAppendU16(dosDate, to: &header)
        uzkAppendU32(0, to: &header) // CRC, patched below
        uzkAppendU32(0, to: &header) // compressed size, patched
        uzkAppendU32(0, to: &header) // uncompressed size, patched
        uzkAppendU16(UInt16(nameBytes.count), to: &header)
        uzkAppendU16(20, to: &header) // ZIP64 extra length
        header.append(contentsOf: nameBytes)
        uzkAppendU16(0x0001, to: &header)
        uzkAppendU16(16, to: &header)
        uzkAppendU64(0, to: &header) // uncompressed, patched
        uzkAppendU64(0, to: &header) // compressed, patched
        guard uzkWriteAll(fd, header) else {
            let error = uzkPOSIXError(.fileWrite,
                                      "Could not write \(filePath)")
            rollback()
            throw error
        }

        var stream = z_stream()
        stream.zalloc = nil
        stream.zfree = nil
        stream.opaque = nil
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED,
                            -15, 8, Z_DEFAULT_STRATEGY, zlibVersion(),
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else {
            rollback()
            throw uzkError(.zlibError, "Could not start zlib deflate.")
        }

        var crc = crc32(0, nil, 0)
        var uncompressedSize: UInt64 = 0
        var compressedSize: UInt64 = 0
        var writeError: NSError?
        let outputCapacity = 256 * 1024
        var output = Data(count: outputCapacity)

        // Feeds one chunk through deflate into the file. With
        // `finish`, flushes the stream end.
        func deflateChunk(_ bytes: UnsafeRawPointer?, _ count: Int,
                          finish: Bool) -> Bool {
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: bytes?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(count)
            var status: Int32 = Z_OK
            repeat {
                stream.next_out = output.withUnsafeMutableBytes { buffer in
                    buffer.baseAddress?.assumingMemoryBound(to: Bytef.self)
                }
                stream.avail_out = uInt(outputCapacity)
                status = deflate(&stream,
                                 finish ? Z_FINISH : Z_NO_FLUSH)
                let made = outputCapacity - Int(stream.avail_out)
                if made > 0 {
                    guard uzkWriteAll(fd, output.prefix(made)) else {
                        if writeError == nil {
                            writeError = uzkPOSIXError(
                                .fileWrite, "Could not write \(filePath)")
                        }
                        return false
                    }
                    compressedSize += UInt64(made)
                }
                if finish {
                    if status == Z_STREAM_END { return true }
                    if status != Z_OK {
                        if writeError == nil {
                            writeError = uzkError(
                                .zlibError,
                                "Could not compress \(filePath) (zlib error \(status)).")
                        }
                        return false
                    }
                } else if status != Z_OK {
                    if writeError == nil {
                        writeError = uzkError(
                            .zlibError,
                            "Could not compress \(filePath) (zlib error \(status)).")
                    }
                    return false
                }
            } while stream.avail_in > 0 || stream.avail_out == 0
                || (finish && status != Z_STREAM_END)
            return true
        }

        let writeData: (UnsafeRawPointer?, UInt32) -> Bool = { bytes, count in
            if count == 0 { return true }
            guard let bytes else { return false }
            crc = crc32(crc, bytes.assumingMemoryBound(to: Bytef.self),
                        count)
            uncompressedSize += UInt64(count)
            return deflateChunk(bytes, Int(count), finish: false)
        }

        var actionError: Error?
        var actionSucceeded = false
        do {
            actionSucceeded = try action(writeData)
        } catch {
            actionError = error
        }
        if actionSucceeded {
            actionSucceeded = deflateChunk(nil, 0, finish: true)
        }
        deflateEnd(&stream)
        guard actionSucceeded else {
            rollback()
            if let actionError { throw actionError }
            if let writeError { throw writeError }
            throw uzkError(.fileWrite, "Could not write \(filePath).")
        }

        // Patch CRC/sizes into the local header (32-bit fields when
        // they fit, ZIP64 extra always carries the real values).
        let crcValue = UInt32(truncatingIfNeeded: crc)
        var patch = Data()
        uzkAppendU32(crcValue, to: &patch)
        uzkAppendU32(uncompressedSize > 0xFFFFFFFF
                        || compressedSize > 0xFFFFFFFF
                        ? 0xFFFFFFFF
                        : UInt32(compressedSize), to: &patch)
        uzkAppendU32(uncompressedSize > 0xFFFFFFFF
                        ? 0xFFFFFFFF
                        : UInt32(uncompressedSize), to: &patch)
        let extraOffset = previousDirectoryStart + 30
            + UInt64(nameBytes.count) + 4
        var extraPatch = Data()
        uzkAppendU64(uncompressedSize, to: &extraPatch)
        uzkAppendU64(compressedSize, to: &extraPatch)
        let dataEnd = previousDirectoryStart + UInt64(header.count)
            + compressedSize
        guard Self.pwriteAll(fd, patch,
                             at: previousDirectoryStart + 14),
              Self.pwriteAll(fd, extraPatch, at: extraOffset),
              lseek(fd, off_t(dataEnd), SEEK_SET) >= 0 else {
            let error = uzkPOSIXError(.fileWrite,
                                      "Could not finish \(filePath)")
            rollback()
            throw error
        }

        entries.append(UZKEntry(
            filename: filePath, method: 8, flags: 0x0800, crc: crcValue,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: previousDirectoryStart - shift,
            externalAttributes: UInt32(0o100644) << 16,
            versionMadeBy: (3 << 8) | 45,
            dosTime: dosTime, dosDate: dosDate,
            unixTimestamp: Int64(Date().timeIntervalSince1970)))
        centralDirectoryStart = dataEnd
        do {
            try writeCentralDirectory(fd: fd)
        } catch {
            rollback()
            throw error
        }
        fileExists = true
    }

    @objc(writeData:filePath:error:)
    public func writeData(_ data: Data, filePath: String) throws {
        try writeIntoBuffer(filePath) { writeData in
            var offset = 0
            while offset < data.count {
                let count = min(data.count - offset, 1 << 30)
                let wrote = data.withUnsafeBytes { buffer -> Bool in
                    guard let base = buffer.baseAddress else { return false }
                    return writeData(base + offset, UInt32(count))
                }
                if !wrote { return false }
                offset += count
            }
            return true
        }
    }

    /// Removes the entry from the central directory. The local data
    /// stays in the file as orphaned bytes, so the archive does not
    /// shrink.
    @objc(deleteFile:error:)
    public func deleteFile(_ filePath: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard entries.contains(where: { $0.filename == filePath }) else {
            throw uzkError(.fileNotFoundInArchive,
                           "\(filePath) was not found in the archive.")
        }
        let fd = Darwin.open(path, O_RDWR)
        guard fd >= 0 else {
            throw uzkPOSIXError(.fileOpenForWrite,
                                "Could not open \(path) for writing")
        }
        defer { Darwin.close(fd) }
        let previousEntries = entries
        entries.removeAll { $0.filename == filePath }
        guard ftruncate(fd, off_t(centralDirectoryStart)) == 0,
              lseek(fd, off_t(centralDirectoryStart), SEEK_SET) >= 0
        else {
            entries = previousEntries
            throw uzkPOSIXError(.fileWrite, "Could not update \(path)")
        }
        do {
            try writeCentralDirectory(fd: fd)
        } catch {
            entries = previousEntries
            ftruncate(fd, off_t(centralDirectoryStart))
            lseek(fd, off_t(centralDirectoryStart), SEEK_SET)
            try? writeCentralDirectory(fd: fd)
            throw error
        }
    }

    /// Writes the central directory + EOCD (ZIP64 variants when a
    /// count/size/offset no longer fits) at the current file
    /// position, which must be `centralDirectoryStart`.
    private func writeCentralDirectory(fd: Int32) throws {
        var directory = Data()
        for entry in entries {
            let nameBytes = [UInt8](entry.filename.utf8)
            let needsZip64 = entry.uncompressedSize > 0xFFFFFFFF
                || entry.compressedSize > 0xFFFFFFFF
                || entry.localHeaderOffset > 0xFFFFFFFF
            uzkAppendU32(0x02014B50, to: &directory)
            uzkAppendU16(entry.versionMadeBy, to: &directory)
            uzkAppendU16(needsZip64 ? 45 : 20, to: &directory)
            uzkAppendU16(entry.flags | 0x0800, to: &directory)
            uzkAppendU16(entry.method, to: &directory)
            uzkAppendU16(entry.dosTime, to: &directory)
            uzkAppendU16(entry.dosDate, to: &directory)
            uzkAppendU32(entry.crc, to: &directory)
            uzkAppendU32(entry.compressedSize > 0xFFFFFFFF
                            ? 0xFFFFFFFF
                            : UInt32(entry.compressedSize), to: &directory)
            uzkAppendU32(entry.uncompressedSize > 0xFFFFFFFF
                            ? 0xFFFFFFFF
                            : UInt32(entry.uncompressedSize), to: &directory)
            uzkAppendU16(UInt16(nameBytes.count), to: &directory)
            // ZIP64 extra: only the saturated fields, in
            // uncompressed/compressed/offset order.
            var extra = Data()
            if entry.uncompressedSize > 0xFFFFFFFF {
                uzkAppendU64(entry.uncompressedSize, to: &extra)
            }
            if entry.compressedSize > 0xFFFFFFFF {
                uzkAppendU64(entry.compressedSize, to: &extra)
            }
            if entry.localHeaderOffset > 0xFFFFFFFF {
                uzkAppendU64(entry.localHeaderOffset, to: &extra)
            }
            uzkAppendU16(extra.isEmpty ? 0 : UInt16(extra.count + 4),
                         to: &directory)
            uzkAppendU16(0, to: &directory) // entry comment length
            uzkAppendU16(0, to: &directory) // disk number start
            uzkAppendU16(0, to: &directory) // internal attributes
            uzkAppendU32(entry.externalAttributes, to: &directory)
            uzkAppendU32(entry.localHeaderOffset > 0xFFFFFFFF
                            ? 0xFFFFFFFF
                            : UInt32(entry.localHeaderOffset), to: &directory)
            directory.append(contentsOf: nameBytes)
            if !extra.isEmpty {
                uzkAppendU16(0x0001, to: &directory)
                uzkAppendU16(UInt16(extra.count), to: &directory)
                directory.append(extra)
            }
        }

        let directoryOffset = centralDirectoryStart - shift
        let directorySize = UInt64(directory.count)
        let needsZip64End = entries.count > 0xFFFF
            || directorySize > 0xFFFFFFFF
            || directoryOffset > 0xFFFFFFFF
        var tail = Data()
        if needsZip64End {
            // ZIP64 EOCD record, then its locator.
            uzkAppendU32(0x06064B50, to: &tail)
            uzkAppendU64(44, to: &tail) // record size after this field
            uzkAppendU16((3 << 8) | 45, to: &tail)
            uzkAppendU16(45, to: &tail)
            uzkAppendU32(0, to: &tail) // disk
            uzkAppendU32(0, to: &tail) // directory disk
            uzkAppendU64(UInt64(entries.count), to: &tail)
            uzkAppendU64(UInt64(entries.count), to: &tail)
            uzkAppendU64(directorySize, to: &tail)
            uzkAppendU64(directoryOffset, to: &tail)
            uzkAppendU32(0x07064B50, to: &tail)
            uzkAppendU32(0, to: &tail) // disk with ZIP64 EOCD
            uzkAppendU64(directoryOffset + directorySize, to: &tail)
            uzkAppendU32(1, to: &tail) // total disks
        }
        let commentBytes = [UInt8]((comment ?? "").utf8)
        uzkAppendU32(0x06054B50, to: &tail)
        uzkAppendU16(0, to: &tail)
        uzkAppendU16(0, to: &tail)
        uzkAppendU16(entries.count > 0xFFFF ? 0xFFFF
                        : UInt16(entries.count), to: &tail)
        uzkAppendU16(entries.count > 0xFFFF ? 0xFFFF
                        : UInt16(entries.count), to: &tail)
        uzkAppendU32(directorySize > 0xFFFFFFFF ? 0xFFFFFFFF
                        : UInt32(directorySize), to: &tail)
        uzkAppendU32(directoryOffset > 0xFFFFFFFF ? 0xFFFFFFFF
                        : UInt32(directoryOffset), to: &tail)
        uzkAppendU16(UInt16(min(commentBytes.count, 0xFFFF)), to: &tail)
        tail.append(contentsOf: commentBytes.prefix(0xFFFF))

        guard uzkWriteAll(fd, directory), uzkWriteAll(fd, tail) else {
            throw uzkPOSIXError(.fileWrite,
                                "Could not write the zip directory")
        }
        // Drop anything left over from a previous, longer directory.
        ftruncate(fd, lseek(fd, 0, SEEK_CUR))
    }

    private static func pwriteAll(_ fd: Int32, _ data: Data,
                                  at offset: UInt64) -> Bool {
        var done = 0
        while done < data.count {
            let written = data.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return Darwin.pwrite(fd, base + done, data.count - done,
                                     off_t(offset) + off_t(done))
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            done += written
        }
        return true
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let components = Calendar(identifier: .gregorian)
            .dateComponents([.year, .month, .day, .hour, .minute, .second],
                            from: date)
        // Every field is a plain Int before any shifting: the nested
        // (components.x ?? n) << k | ... expressions inside UInt16(...)
        // made the type checker time out on this function.
        let year: Int = min(max(components.year ?? 1980, 1980), 2107)
        let month: Int = components.month ?? 1
        let day: Int = components.day ?? 1
        let hour: Int = components.hour ?? 0
        let minute: Int = components.minute ?? 0
        let second: Int = components.second ?? 0
        let dosDateValue: Int = ((year - 1980) << 9) | (month << 5) | day
        let dosTimeValue: Int = (hour << 11) | (minute << 5) | (second / 2)
        return (UInt16(dosTimeValue), UInt16(dosDateValue))
    }
}
