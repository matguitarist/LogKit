import Foundation

/// The end of a log file as read, and where it sits in the file. A Clear
/// remembers a byte offset in it, which stays right when the start of a big
/// file is no longer read.
public struct LogFileTail: Sendable {
    public var url: URL
    public var maxBytes: Int
    /// The bytes read, starting at the beginning of a line.
    public var data: Data
    /// Where `data` starts in the file.
    public var startOffset: UInt64
    /// The file's number on its disk, to tell a log replaced by a new file.
    public var fileID: UInt64?

    public init(url: URL, maxBytes: Int, data: Data, startOffset: UInt64, fileID: UInt64? = nil) {
        self.url = url
        self.maxBytes = maxBytes
        self.data = data
        self.startOffset = startOffset
        self.fileID = fileID
    }

    /// Where `data` ends in the file.
    public var endOffset: UInt64 { startOffset + UInt64(data.count) }
    /// True when the start of the file wasn't read.
    public var truncated: Bool { startOffset > 0 }
    public var text: String { String(decoding: data, as: UTF8.self) }

    /// The file's offset just after the last complete line read.
    public var lastLineEnd: UInt64 {
        guard let newline = data.lastIndex(of: 0x0A) else { return startOffset }
        return startOffset + UInt64(newline - data.startIndex + 1)
    }

    /// The bytes from `offset` to the end, or nil when `offset` isn't in `data`.
    public func bytes(from offset: UInt64) -> Data? {
        guard offset >= startOffset, offset <= endOffset else { return nil }
        return Data(data[(data.startIndex + Int(offset - startOffset))...])
    }

    /// Up to `count` bytes just before `offset`, as far as `data` holds them.
    public func bytes(before offset: UInt64, count: Int) -> Data? {
        guard offset >= startOffset, offset <= endOffset else { return nil }
        let end = data.startIndex + Int(offset - startOffset)
        return Data(data[max(data.startIndex, end - count)..<end])
    }

    /// The file's end after it grew, reading only the bytes added since. A file
    /// replaced, emptied or written over is read again from its end.
    public func updated() throws -> LogFileTail {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let sameFile = fileID == nil || LogFiles.fileID(of: url) == fileID
        guard sameFile, size >= endOffset else { return try LogFiles.tail(of: url, maxBytes: maxBytes) }
        guard size > endOffset else { return self }
        // The last bytes read must still be there, or the file was written over.
        let check = data.suffix(64)
        if !check.isEmpty {
            try handle.seek(toOffset: endOffset - UInt64(check.count))
            guard try handle.read(upToCount: check.count) == check else {
                return try LogFiles.tail(of: url, maxBytes: maxBytes)
            }
        }
        try handle.seek(toOffset: endOffset)
        var next = self
        next.data.append(try handle.readToEnd() ?? Data())
        if next.data.count > maxBytes {
            // Keep the last maxBytes, from the start of a line, as `LogFiles.tail` does.
            let cut = next.data.startIndex + next.data.count - maxBytes
            let lineStart = next.data[cut...].firstIndex(of: 0x0A).map { $0 + 1 } ?? next.data.endIndex
            next.startOffset += UInt64(lineStart - next.data.startIndex)
            next.data = Data(next.data[lineStart...])
        }
        return next
    }

    public func parse(with parser: any LogParser) -> LogDocument {
        var document = parser.parse(text)
        document.truncated = truncated
        return document
    }
}
