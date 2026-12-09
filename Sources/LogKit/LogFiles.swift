import Foundation

/// Reading log files: only their end when they're big, and the sessions a folder holds.
public enum LogFiles {
    /// The last `maxBytes` of a file, without the partial first line a cut leaves.
    /// `truncated` tells the viewer to say that earlier lines were left out.
    public static func readTail(of url: URL, maxBytes: Int = 8 << 20) throws -> (text: String, truncated: Bool) {
        let tail = try tail(of: url, maxBytes: maxBytes)
        return (tail.text, tail.truncated)
    }

    /// The last `maxBytes` of a file as bytes, with where they sit in the file:
    /// what a Clear remembers, and what `LogFileTail.updated()` reads on from.
    public static func tail(of url: URL, maxBytes: Int = 8 << 20) throws -> LogFileTail {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try handle.seek(toOffset: start)
        var data = try handle.readToEnd() ?? Data()
        var offset = start
        // By bytes: "\r\n" is one Character, so firstIndex(of: "\n") misses it.
        if start > 0, let newline = data.firstIndex(of: 0x0A) {
            offset += UInt64(newline - data.startIndex + 1)
            data = Data(data[(newline + 1)...])
        }
        return LogFileTail(url: url, maxBytes: maxBytes, data: data, startOffset: offset, fileID: fileID(of: url))
    }

    /// Reads and parses a log file, or its end when it's bigger than `maxBytes`.
    public static func load(_ url: URL, parser: any LogParser, maxBytes: Int = 8 << 20) throws -> LogDocument {
        try tail(of: url, maxBytes: maxBytes).parse(with: parser)
    }

    /// Copies a log to `destination`, replacing what's there only once the copy
    /// is complete: on failure the destination is left as it was and the error says why.
    public static func export(_ url: URL, to destination: URL) throws {
        let manager = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try manager.copyItem(at: url.resolvingSymlinksInPath(), to: staging)
        do {
            if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
                _ = try manager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try manager.moveItem(at: staging, to: destination)
            }
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    /// The file's number on its disk (inode): a log replaced by a new file gets another.
    static func fileID(of url: URL) -> UInt64? {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        return ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// The date of the file a link points to, for logs like "latest.log" that
    /// link to the newest session: the link's own date never changes.
    public static func modificationDate(of url: URL) -> Date? {
        let file = url.resolvingSymlinksInPath()
        return (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date
    }

    /// The log files in a folder, newest first: one per session for apps
    /// that start a new file on every launch.
    public static func sessions(in folder: URL, extensions: Set<String> = ["log", "txt"], prefix: String? = nil) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .filter { prefix == nil || $0.lastPathComponent.hasPrefix(prefix!) }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }
}
