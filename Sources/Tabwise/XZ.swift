import Compression
import CryptoKit
import Foundation

/// Standard .xz (LZMA) files via macOS's Compression framework, so backups take about a quarter of the space.
/// A file can hold several xz streams one after another (the format allows it, and `xz -d` reads them all):
/// that's how a growing transcript is backed up by compressing only its new part and appending it.
enum XZ {
    private static let chunk = 4 << 20

    /// Compresses `src` from `offset` to its end as one xz stream, written at the current position of `out`.
    /// Returns how many bytes of `src` went in.
    static func compress(_ src: FileHandle, from offset: UInt64, to out: FileHandle) throws -> Int64 {
        try src.seek(toOffset: offset)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { compression_stream_destroy(stream) }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buf.deallocate() }
        var total: Int64 = 0
        var finished = false
        while !finished {
            let input = try src.read(upToCount: chunk) ?? Data()
            total += Int64(input.count)
            let last = input.isEmpty
            try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buf)
                stream.pointee.src_size = raw.count
                repeat {
                    stream.pointee.dst_ptr = buf
                    stream.pointee.dst_size = chunk
                    let status = compression_stream_process(stream, last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else { throw CocoaError(.fileWriteUnknown) }
                    let produced = chunk - stream.pointee.dst_size
                    if produced > 0 { try out.write(contentsOf: Data(bytes: buf, count: produced)) }
                    if status == COMPRESSION_STATUS_END { finished = true; break }
                } while last || stream.pointee.src_size > 0
            }
        }
        return total
    }

    /// Decompresses every stream in `url`, handing the output to `sink` piece by piece. False if it's damaged.
    @discardableResult
    static func decompress(_ url: URL, _ sink: (Data) throws -> Void) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buf.deallocate() }
        var pending = Data()   // compressed bytes not yet consumed
        var eof = false
        var open = false       // inside a stream
        defer { if open { compression_stream_destroy(stream) } }
        do {
            while true {
                if pending.count < chunk, !eof {
                    if let more = try file.read(upToCount: chunk), !more.isEmpty { pending.append(more) } else { eof = true }
                }
                if !open {
                    // Between streams: skip xz stream padding (zero bytes), stop at the end.
                    if let first = pending.firstIndex(where: { $0 != 0 }) { pending.removeSubrange(pending.startIndex..<first) }
                    else { pending.removeAll() }
                    if pending.isEmpty { if eof { return true } else { continue } }
                    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else { return false }
                    open = true
                }
                var ended = false, stalled = false
                let consumed: Int = try pending.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    stream.pointee.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buf)
                    stream.pointee.src_size = raw.count
                    stream.pointee.dst_ptr = buf
                    stream.pointee.dst_size = chunk
                    let status = compression_stream_process(stream, eof ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else { throw CocoaError(.fileReadCorruptFile) }
                    let produced = chunk - stream.pointee.dst_size
                    if produced > 0 { try sink(Data(bytes: buf, count: produced)) }
                    ended = status == COMPRESSION_STATUS_END
                    let used = raw.count - stream.pointee.src_size
                    stalled = produced == 0 && used == 0
                    return used
                }
                pending.removeSubrange(pending.startIndex..<(pending.startIndex + consumed))
                if ended { compression_stream_destroy(stream); open = false; continue }
                if stalled && eof { return false } // truncated
            }
        } catch {
            return false
        }
    }

    /// What a backup needs to know about the data in an .xz file: its length and a fingerprint of its end.
    struct Info: Codable, Equatable {
        var length: Int64
        var tail: String
        /// Size of the .xz file this describes; if the file changed size, the info is stale.
        var stored: Int64
    }

    static let tailSize = 4096

    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// The fingerprint of `url`'s bytes just before `length`.
    static func fingerprint(of url: URL, upTo length: Int64) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let n = min(length, Int64(tailSize))
        guard (try? h.seek(toOffset: UInt64(length - n))) != nil, let d = try? h.read(upToCount: Int(n)), d.count == Int(n) else { return nil }
        return fingerprint(d)
    }

    /// Reads the whole file to learn its length and tail. Slow for big files; used only when there's no cached info.
    static func info(_ url: URL) -> Info? {
        guard let stored = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        var length: Int64 = 0
        var tail = Data()
        let ok = decompress(url) { piece in
            length += Int64(piece.count)
            tail.append(piece)
            if tail.count > tailSize * 4 { tail = tail.suffix(tailSize) }
        }
        guard ok else { return nil }
        return Info(length: length, tail: fingerprint(tail.suffix(tailSize)), stored: stored.int64Value)
    }
}
