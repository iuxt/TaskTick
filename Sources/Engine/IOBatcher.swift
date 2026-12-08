import Foundation

/// Holds a bounded live tail per stream. The pipe reader decodes and updates
/// the tails inline, while the main queue only receives throttled change notices.
final class IOBatcher: @unchecked Sendable {
    private struct StreamBuffer {
        var decoder = ProcessOutputDecoder()
        var lines = LineBuffer()

        mutating func append(_ data: Data) -> Bool {
            let text = decoder.decode(data)
            guard !text.isEmpty else { return false }
            lines.append(text)
            return true
        }
    }

    private let taskId: UUID
    private let lock = NSLock()
    private var stdoutBuffer = StreamBuffer()
    private var stderrBuffer = StreamBuffer()
    private var notificationPending = false

    init(taskId: UUID) {
        self.taskId = taskId
    }

    func appendStdout(_ data: Data) {
        append(data, to: \.stdoutBuffer)
    }

    func appendStderr(_ data: Data) {
        append(data, to: \.stderrBuffer)
    }

    func clear() {
        lock.withLock {
            stdoutBuffer = StreamBuffer()
            stderrBuffer = StreamBuffer()
        }
    }

    func stdout() -> String? {
        let lines = lock.withLock { stdoutBuffer.lines }
        return lines.isEmpty ? nil : lines.materialize()
    }

    func stderr() -> String? {
        let lines = lock.withLock { stderrBuffer.lines }
        return lines.isEmpty ? nil : lines.materialize()
    }

    private func append(_ data: Data, to stream: ReferenceWritableKeyPath<IOBatcher, StreamBuffer>) {
        guard !data.isEmpty else { return }
        let shouldNotify = lock.withLock {
            guard self[keyPath: stream].append(data), !notificationPending else { return false }
            notificationPending = true
            return true
        }
        guard shouldNotify else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.notificationPending = false }
            LiveOutputManager.shared.outputChanged(taskId: self.taskId, buffer: self)
        }
    }
}
