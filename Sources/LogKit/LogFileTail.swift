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
        self.maxBytes = max(0, maxBytes)
        self.data = data
        self.startOffset = startOffset
        self.fileID = fileID
    }

    /// Result of reading incremental changes from a log file.
    public struct Update: Sendable {
        public var tail: LogFileTail
        /// Newly appended bytes when the file grew cleanly without reloading or trimming
        /// and the previous buffer ended on a line boundary; `nil` means parse `tail` in full.
        public var appended: Data?
        /// True when the file has not changed since the previous tail.
        public var unchanged: Bool

        public init(tail: LogFileTail, appended: Data? = nil, unchanged: Bool = false) {
            self.tail = tail
            self.appended = appended
            self.unchanged = unchanged
        }

        /// Produces the updated document, incrementally parsing `appended` when possible.
        public func parse(with parser: any LogParser, previous: LogDocument?) -> LogDocument {
            if unchanged, let previous { return previous }
            if let appended, let previous {
                return parser.parseAppended(String(decoding: appended, as: UTF8.self), onto: previous, tail: tail)
            }
            return tail.parse(with: parser)
        }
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
        guard count >= 0, offset >= startOffset, offset <= endOffset else { return nil }
        let end = data.startIndex + Int(offset - startOffset)
        return Data(data[max(data.startIndex, end - count)..<end])
    }

    /// Reads changes since this tail, returning the new tail and (when appended cleanly)
    /// the newly added bytes so callers can parse incrementally instead of reparsing the whole buffer.
    public func update() throws -> Update {
        let limit = max(0, maxBytes)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let sameFile = fileID == nil || LogFiles.fileID(of: url) == fileID
        guard sameFile, size >= endOffset else {
            return Update(tail: try LogFiles.tail(of: url, maxBytes: limit))
        }
        guard size > endOffset else {
            return Update(tail: self, unchanged: true)
        }
        // When growth exceeds maxBytes, skip directly to the new tail to avoid reading huge spikes into RAM.
        if size - endOffset > UInt64(limit) {
            return Update(tail: try LogFiles.tail(of: url, maxBytes: limit))
        }
        // The last bytes read must still be there, or the file was written over.
        let check = data.suffix(64)
        if !check.isEmpty {
            try handle.seek(toOffset: endOffset - UInt64(check.count))
            guard try handle.read(upToCount: check.count) == check else {
                return Update(tail: try LogFiles.tail(of: url, maxBytes: limit))
            }
        }
        try handle.seek(toOffset: endOffset)
        // Guard against concurrent growth past limit between seekToEnd and read.
        let added = try handle.read(upToCount: limit + 1) ?? Data()
        if added.count > limit {
            return Update(tail: try LogFiles.tail(of: url, maxBytes: limit))
        }
        let previousEndedOnLine = data.isEmpty || data.last == 0x0A
        var next = self
        next.maxBytes = limit
        next.data.append(added)
        if next.data.count > limit {
            // Keep the last limit bytes, from the start of a line when one exists;
            // if no newline exists in the slice, keep the slice instead of wiping all data.
            let cut = next.data.startIndex + next.data.count - limit
            let lineStart = next.data[cut...].firstIndex(of: 0x0A).map { $0 + 1 } ?? cut
            next.startOffset += UInt64(lineStart - next.data.startIndex)
            next.data = Data(next.data[lineStart...])
            return Update(tail: next)
        }
        return Update(tail: next, appended: previousEndedOnLine ? added : nil)
    }

    /// The file's end after it grew, reading only the bytes added since. A file
    /// replaced, emptied or written over is read again from its end.
    public func updated() throws -> LogFileTail {
        try update().tail
    }

    public func parse(with parser: any LogParser) -> LogDocument {
        var document = parser.parse(text)
        document.truncated = truncated
        return document
    }
}
