// SPDX-License-Identifier: GPL-3.0-or-later
// Installs the xtool-box Linux distro (Debian x86-64 + Swift + xtool) from its tar.xz.
// The unpacker is Madeira's LinuxRuntimeInstaller (GPL-3.0-or-later), adapted: the archive's
// entries are "./usr/...", and hard links are allowed.

import Foundation
import Compression
import CryptoKit

enum DistroError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// One published distro: the .json manifest written by distro/pack-distro.sh.
struct DistroManifest: Codable {
    var file: String
    var size: Int64
    var sha256: String
    var unpacked_size: Int64?
    var versions: [String: String]?
}

enum DistroInstaller {
    /// Releases of this repository; the newest one whose assets hold a distro manifest is used.
    static let releases = URL(string: "https://api.github.com/repos/camhoc/xtool-box/releases?per_page=20")!

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let more: Bool = try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
            if !more { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// "./usr/bin/sh" -> "usr/bin/sh". Nothing may leave the folder.
    static func relativePath(_ entry: String) -> String? {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard !entry.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty else { return nil }
        let path = parts.joined(separator: "/")
        // The guest's /dev, /proc and /sys come from the engine.
        if ["dev", "proc", "sys"].contains(where: { path.hasPrefix($0 + "/") }) { return nil }
        return path
    }

    struct Result { var files = 0, links = 0, directories = 0 }

    /// Unpacks the distro's tar.xz into `destination`. `progress` gets the compressed bytes read.
    static func unpack(tarXZ: URL, into destination: URL, progress: (Int64) -> Void = { _ in }) throws -> Result {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: tarXZ)
        defer { try? input.close() }

        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw DistroError.message("The xz decoder could not start.")
        }
        defer { compression_stream_destroy(&stream) }

        let inCap = 1 << 20, outCap = 1 << 20
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: inCap)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
        defer { inBuf.deallocate(); outBuf.deallocate() }

        var tar = DistroTarReader(destination: destination)
        var inputDone = false, finished = false, read: Int64 = 0
        while !finished {
            try autoreleasepool {
                if stream.src_size == 0 && !inputDone {
                    let chunk = try input.read(upToCount: inCap) ?? Data()
                    if chunk.isEmpty { inputDone = true } else {
                        chunk.copyBytes(to: inBuf, count: chunk.count)
                        stream.src_ptr = UnsafePointer(inBuf)
                        stream.src_size = chunk.count
                        read += Int64(chunk.count)
                        progress(read)
                    }
                }
                stream.dst_ptr = outBuf
                stream.dst_size = outCap
                let status = compression_stream_process(&stream, inputDone ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let produced = outCap - stream.dst_size
                if produced > 0 { try tar.consume(UnsafeBufferPointer(start: outBuf, count: produced)) }
                switch status {
                case COMPRESSION_STATUS_END: finished = true
                case COMPRESSION_STATUS_OK:
                    if inputDone && produced == 0 && stream.src_size == 0 {
                        throw DistroError.message("The archive ended early.")
                    }
                default: throw DistroError.message("The file is not a readable xz archive.")
                }
            }
        }
        try tar.finish()
        guard fm.fileExists(atPath: destination.appendingPathComponent("etc/xtool-box/versions").path) else {
            throw DistroError.message("This archive is not an xtool-box distro (no etc/xtool-box/versions).")
        }
        return tar.result
    }
}

/// A streaming tar reader for the distro archive (from Madeira's LinuxRuntimeInstaller): directories, files with their mode, symbolic
/// links, GNU long names and pax paths/link targets.
struct DistroTarReader {
    let destination: URL
    private(set) var result = DistroInstaller.Result()
    private var header = [UInt8]()
    private var remaining: Int64 = 0
    private var padding: Int64 = 0
    private var sink: FileHandle?
    private var sinkPath: String?
    private var sinkMode: mode_t = 0o644
    private var collecting: UInt8 = 0          // 'L', 'K' or 'x': this entry's data is metadata
    private var collected = [UInt8]()
    private var nextName: String?
    private var nextLink: String?
    private var zeroBlocks = 0

    init(destination: URL) { self.destination = destination }

    mutating func consume(_ bytes: UnsafeBufferPointer<UInt8>) throws {
        var i = 0
        while i < bytes.count {
            if zeroBlocks >= 2 { return }
            if remaining > 0 {
                let n = Int(min(remaining, Int64(bytes.count - i)))
                let slice = UnsafeBufferPointer(rebasing: bytes[i..<(i + n)])
                if let sink { try sink.write(contentsOf: Data(slice)) }
                else if collecting != 0 { collected.append(contentsOf: slice) }
                remaining -= Int64(n); i += n
                if remaining == 0 { try endData() }
                continue
            }
            if padding > 0 {
                let n = Int(min(padding, Int64(bytes.count - i)))
                padding -= Int64(n); i += n
                continue
            }
            let n = min(512 - header.count, bytes.count - i)
            header.append(contentsOf: bytes[i..<(i + n)]); i += n
            if header.count == 512 { try beginEntry(); header.removeAll(keepingCapacity: true) }
        }
    }

    mutating func finish() throws {
        guard remaining == 0, header.isEmpty || header.allSatisfy({ $0 == 0 }) else {
            throw DistroError.message("The archive ended in the middle of a file.")
        }
        try closeSink()
    }

    private func field(_ start: Int, _ length: Int) -> String {
        String(decoding: header[start..<(start + length)].prefix { $0 != 0 }, as: UTF8.self)
    }

    private func octal(_ start: Int, _ length: Int) throws -> Int64 {
        let text = field(start, length).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        if text.isEmpty { return 0 }
        guard let value = Int64(text, radix: 8) else { throw DistroError.message("The archive has a damaged header.") }
        return value
    }

    private func clear(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR { return }
        try FileManager.default.removeItem(at: url)
    }

    private mutating func beginEntry() throws {
        if header.allSatisfy({ $0 == 0 }) { zeroBlocks += 1; return }
        zeroBlocks = 0
        let size = try octal(124, 12)
        let mode = mode_t(try octal(100, 8) & 0o7777)
        let type = header[156]
        var name = field(0, 100)
        if Array(header[257..<263]) == Array("ustar\0".utf8) {
            let prefix = field(345, 155)
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        var link = field(157, 100)
        if let long = nextName { name = long; nextName = nil }
        if let long = nextLink { link = long; nextLink = nil }
        remaining = size
        padding = (512 - size % 512) % 512
        collecting = 0
        let fm = FileManager.default
        switch type {
        case UInt8(ascii: "L"), UInt8(ascii: "K"), UInt8(ascii: "x"):
            collecting = type; collected.removeAll(keepingCapacity: true)
        case UInt8(ascii: "g"):
            break
        case UInt8(ascii: "5"):
            if let path = DistroInstaller.relativePath(name) {
                try fm.createDirectory(at: destination.appendingPathComponent(path, isDirectory: true), withIntermediateDirectories: true)
                result.directories += 1
            }
        case UInt8(ascii: "0"), 0, UInt8(ascii: "7"):
            if let path = DistroInstaller.relativePath(name) {
                let url = destination.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try clear(url)
                guard fm.createFile(atPath: url.path, contents: nil) else {
                    throw DistroError.message("Could not write \(path).")
                }
                sink = try FileHandle(forWritingTo: url)
                sinkPath = url.path
                sinkMode = mode == 0 ? 0o644 : mode
                result.files += 1
            }
        case UInt8(ascii: "2"):
            if let path = DistroInstaller.relativePath(name) {
                guard !link.isEmpty else { throw DistroError.message("A link in the archive has no target: \(path).") }
                let url = destination.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try clear(url)
                try fm.createSymbolicLink(atPath: url.path, withDestinationPath: link)
                result.links += 1
            }
        case UInt8(ascii: "1"):
            // Debian has a few hard links (same file under two names): made as hard links here too.
            if let path = DistroInstaller.relativePath(name), let target = DistroInstaller.relativePath(link) {
                let url = destination.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try clear(url)
                if Darwin.link(destination.appendingPathComponent(target).path, url.path) != 0 {
                    try fm.copyItem(at: destination.appendingPathComponent(target), to: url)
                }
                result.files += 1
            }
        default:
            break
        }
        if remaining == 0 { try endData() }
    }

    private mutating func closeSink() throws {
        if let sink {
            try sink.close()
            if let sinkPath { chmod(sinkPath, sinkMode) }
        }
        sink = nil; sinkPath = nil
    }

    private mutating func endData() throws {
        try closeSink()
        let text = { (bytes: [UInt8]) in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        if collecting == UInt8(ascii: "L") { nextName = text(collected) }
        else if collecting == UInt8(ascii: "K") { nextLink = text(collected) }
        else if collecting == UInt8(ascii: "x") {
            for record in String(decoding: collected, as: UTF8.self).split(separator: "\n") {
                guard let space = record.firstIndex(of: " ") else { continue }
                let pair = record[record.index(after: space)...]
                if pair.hasPrefix("path=") { nextName = String(pair.dropFirst(5)) }
                else if pair.hasPrefix("linkpath=") { nextLink = String(pair.dropFirst(9)) }
            }
        }
        collecting = 0
    }
}
