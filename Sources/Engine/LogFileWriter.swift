import Foundation
import Darwin
import TaskTickCore

/// Streams a single running script's stdout/stderr to a plain-text log file
/// under `~/Library/Logs/TaskTick/`. Designed for the manual-script /
/// dev-server scenario where the user wants `tail -f` from a terminal or
/// drag the file into Console.app.
///
/// Manual tasks truncate on each run. Background programs append and can
/// rotate by size. Failure to open or write is silently swallowed: logging
/// breakage must never take down a task run.
final class LogFileWriter: @unchecked Sendable {
    let fileURL: URL
    private var handle: FileHandle?
    private let queue = DispatchQueue(label: "com.iuxt.tasktick.logwriter")
    private let maximumBytes: Int64
    private let rotationCount: Int
    private let truncateAtLimit: Bool
    private var didReachLimit = false
    private var currentBytes: Int64
    enum Stream { case stdout, stderr }
    private var stdoutDecoder = ProcessOutputDecoder()
    private var stderrDecoder = ProcessOutputDecoder()

    init?(
        taskName: String,
        taskId: UUID? = nil,
        path: String? = nil,
        append: Bool = false,
        maximumBytes: Int64 = 0,
        rotationCount: Int = 0,
        truncateAtLimit: Bool = false
    ) {
        let url: URL
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = NSString(string: path).expandingTildeInPath
            url = URL(fileURLWithPath: expanded)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } else {
            guard let defaultURL = Self.fileURL(for: taskName, taskId: taskId) else { return nil }
            url = defaultURL
        }
        let fm = FileManager.default
        if !append, fm.fileExists(atPath: url.path) {
            guard (try? Data().write(to: url)) != nil else { return nil }
        } else if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil) else { return nil }
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        if append { _ = try? handle.seekToEnd() }
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        self.fileURL = url
        self.handle = handle
        self.maximumBytes = max(0, maximumBytes)
        self.rotationCount = max(0, rotationCount)
        self.truncateAtLimit = truncateAtLimit && maximumBytes > 0
        self.currentBytes = size
    }

    /// Serialize each chunk with clear and rotation. If the disk falls behind,
    /// backpressure reaches the pipe reader instead of queuing unbounded output.
    ///
    /// Each stream keeps its own ANSI and UTF-8 state between pipe reads.
    func append(_ data: Data, stream: Stream = .stdout) {
        guard !data.isEmpty else { return }
        queue.sync {
            guard handle != nil, !didReachLimit else { return }
            let text: String
            switch stream {
            case .stdout: text = stdoutDecoder.decode(data)
            case .stderr: text = stderrDecoder.decode(data)
            }
            write(Data(text.utf8))
        }
    }

    private static let limitMarker = Data("\n[Log file size limit reached]\n".utf8)
    static let scheduledRunMaximumBytes: Int64 = 10 * 1024 * 1024

    private func write(_ data: Data) {
        guard !data.isEmpty, let handle, !didReachLimit else { return }
        guard truncateAtLimit else {
            writeRotating(data)
            return
        }

        let marker = Self.limitMarker.prefix(Int(maximumBytes))
        let available = max(0, Int(maximumBytes - currentBytes))
        let remaining = max(0, available - marker.count)
        if data.count <= remaining {
            do {
                try handle.write(contentsOf: data)
                currentBytes += Int64(data.count)
            } catch {
                // The failed write may have advanced the file offset.
                didReachLimit = true
            }
        } else {
            let count = Self.scalarBoundary(in: data, at: remaining)
            var finalChunk = data.prefix(count)
            finalChunk.append(marker.prefix(available - count))
            didReachLimit = true
            try? handle.write(contentsOf: finalChunk)
        }
    }

    /// Writes all bytes while keeping each active file at or below the limit
    /// (unless rotation is disabled). Large pipe chunks are split across
    /// rotations rather than temporarily exceeding the configured maximum.
    private func writeRotating(_ data: Data) {
        guard handle != nil else { return }
        guard maximumBytes > 0 else {
            try? handle?.write(contentsOf: data)
            currentBytes += Int64(data.count)
            return
        }

        var offset = 0
        while offset < data.count {
            if currentBytes >= maximumBytes {
                rotate()
            }
            let capacity = Int(maximumBytes - currentBytes)
            guard capacity > 0 else { return }
            var count = min(capacity, data.count - offset)
            // `data` is valid UTF-8 from UTF8StreamDecoder. Rotate before a
            // scalar rather than splitting its continuation bytes between two
            // individually-invalid log files.
            if offset + count < data.count {
                count = Self.scalarBoundary(in: data, at: offset + count, floor: offset) - offset
            }
            if count == 0 {
                if currentBytes > 0 {
                    rotate()
                    continue
                }
                // A pathological byte limit smaller than one scalar: keep the
                // scalar intact even if that single write exceeds the limit.
                var scalarEnd = offset + 1
                while scalarEnd < data.count, Self.isUTF8Continuation(data[scalarEnd]) {
                    scalarEnd += 1
                }
                count = scalarEnd - offset
            }
            let chunk = data.subdata(in: offset..<(offset + count))
            do {
                try handle?.write(contentsOf: chunk)
                currentBytes += Int64(count)
                offset += count
            } catch {
                return
            }
        }
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default

        if rotationCount > 0 {
            for index in stride(from: rotationCount, through: 1, by: -1) {
                let destination = rotatedURL(index)
                let source = index == 1 ? fileURL : rotatedURL(index - 1)
                if fm.fileExists(atPath: destination.path) {
                    try? fm.removeItem(at: destination)
                }
                if fm.fileExists(atPath: source.path) {
                    try? fm.moveItem(at: source, to: destination)
                }
            }
        } else {
            try? fm.removeItem(at: fileURL)
        }

        guard fm.createFile(atPath: fileURL.path, contents: nil),
              let newHandle = try? FileHandle(forWritingTo: fileURL) else { return }
        handle = newHandle
        currentBytes = 0
    }

    private static func isUTF8Continuation(_ byte: UInt8) -> Bool {
        (byte & 0xC0) == 0x80
    }

    private static func scalarBoundary(in data: Data, at end: Int, floor: Int = 0) -> Int {
        var boundary = end
        while boundary > floor, isUTF8Continuation(data[boundary]) {
            boundary -= 1
        }
        return boundary
    }

    private func rotatedURL(_ index: Int) -> URL {
        URL(fileURLWithPath: fileURL.path + ".\(index)")
    }

    /// Truncate in place so a running process keeps writing to the same file.
    /// Serializing with append/rotation also resets the current byte count.
    func clear(includingArchives: Bool = false) throws {
        try queue.sync {
            if includingArchives {
                for url in Self.filesIncludingArchives(at: fileURL) where url != fileURL {
                    try Self.truncate(url)
                }
            }
            if let handle {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
            } else {
                try Self.truncate(fileURL)
            }
            currentBytes = 0
            didReachLimit = false
            stdoutDecoder = ProcessOutputDecoder()
            stderrDecoder = ProcessOutputDecoder()
        }
    }

    static func truncate(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
    }

    /// Idempotent — closes the underlying handle. Subsequent appends are
    /// no-ops. The on-disk file is left in place for the user to inspect.
    func close() {
        queue.sync { [self] in
            write(Data(stdoutDecoder.finish().utf8))
            write(Data(stderrDecoder.finish().utf8))
            try? handle?.close()
            handle = nil
        }
    }

    deinit {
        // Defensive: `close()` should have been called explicitly when the
        // process ended, but if the executor was deallocated mid-flight we
        // still want the fd released so the file isn't held open forever.
        try? handle?.close()
    }

    // MARK: - Static helpers

    /// `~/Library/Logs/TaskTick/<bundle-id>/`. Returns nil only if the user's
    /// Library directory itself can't be located or created — extremely rare.
    /// Bundle-ID subdir keeps dev / release log files isolated. Pre-bundle-ID
    /// logs at `~/Library/Logs/TaskTick/<slug>.log` are orphaned; acceptable
    /// per the comment above that log files are ephemeral.
    static func logsDirectory() -> URL? {
        let fm = FileManager.default
        guard let lib = try? fm.url(
            for: .libraryDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let bundleId = BundleContext.bundleID
        let dir = lib.appendingPathComponent("Logs/TaskTick/\(bundleId)", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    /// Map a user-visible task name to a filesystem-safe filename stem.
    /// Keeps CJK and most printable characters — only neutralizes the few
    /// that confuse macOS (`/`, `:`, `\`) plus control characters. Falls
    /// back to "task" when sanitization leaves an empty string.
    static func slug(for taskName: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:")
            .union(.controlCharacters)
        var result = ""
        for scalar in taskName.unicodeScalars {
            result.unicodeScalars.append(forbidden.contains(scalar) ? "-" : scalar)
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "task" : trimmed
    }

    /// URL of a task's log file (without checking existence). Used by views
    /// that want to surface the path even when no run has happened yet.
    static func fileURL(for taskName: String, taskId: UUID? = nil) -> URL? {
        guard let dir = logsDirectory() else { return nil }
        let suffix = taskId.map { "-\($0.uuidString.prefix(8).lowercased())" } ?? ""
        return dir.appendingPathComponent("\(slug(for: taskName))\(suffix).log")
    }

    /// The folder uses the visible task name; each execution has its own file.
    static func executionDirectory(for taskName: String) -> URL? {
        logsDirectory()?.appendingPathComponent(slug(for: taskName), isDirectory: true)
    }

    static func legacyExecutionDirectory(for taskId: UUID) -> URL? {
        logsDirectory()?.appendingPathComponent(taskId.uuidString.lowercased(), isDirectory: true)
    }

    static func executionFileURL(taskName: String, logId: UUID, startedAt: Date) -> URL? {
        executionDirectory(for: taskName).map { executionFileURL(in: $0, logId: logId, startedAt: startedAt) }
    }

    static func executionFileURL(in directory: URL, logId: UUID, startedAt: Date) -> URL {
        let stamp = startedAt.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("\(stamp)-\(logId.uuidString.lowercased()).log")
    }

    /// Never recursively remove a name-based folder: another task can share it.
    static func removeEmptyDirectory(_ url: URL) {
        _ = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.rmdir($0) } ?? -1
        }
    }

    /// Includes all numeric rotation archives, even after the configured count
    /// is reduced. Never includes unrelated files beside a custom log path.
    static func filesIncludingArchives(at url: URL) -> [URL] {
        let siblings = (try? FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )) ?? []
        let prefix = url.lastPathComponent + "."
        return [url] + siblings.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(prefix) && Int(name.dropFirst(prefix.count)).map { $0 > 0 } == true
        }
    }

    /// Best-effort cleanup of only the deleted task's execution and stream files.
    static func deleteFile(
        for taskName: String,
        taskId: UUID? = nil,
        path: String? = nil,
        rotationCount: Int = 0,
        executionFilePaths: [String] = []
    ) {
        let url: URL?
        if let path, !path.isEmpty {
            url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        } else {
            url = fileURL(for: taskName, taskId: taskId)
        }
        guard let url else { return }
        for path in executionFilePaths {
            let file = URL(fileURLWithPath: path)
            try? FileManager.default.removeItem(at: file)
            removeEmptyDirectory(file.deletingLastPathComponent())
        }
        if let taskId, let directory = legacyExecutionDirectory(for: taskId) {
            removeEmptyDirectory(directory)
        }
        try? FileManager.default.removeItem(at: url)
        if rotationCount > 0 {
            for index in 1...rotationCount {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + ".\(index)"))
            }
        }
    }
}
