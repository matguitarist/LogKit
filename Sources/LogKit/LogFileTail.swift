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

    public func parse(with parser: any LogParser) -> LogDocument {
        var document = parser.parse(text)
        document.truncated = truncated
        return document
    }
}
