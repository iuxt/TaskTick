@preconcurrency import Combine
import Foundation
import TaskTickCore

/// O(1)-per-chunk append-only line buffer. Replaces the previous design that
/// re-allocated the entire stdout/stderr String on every chunk via
/// `String(s.suffix(maxOutputSize))` — that was the smoking gun behind
/// issue #28 (single-core pegged at 100% by `appendStdout`, UI freeze).
///
/// Design:
/// - Lines accumulate in a normal `[String]`. Each newline-terminated chunk
///   becomes one entry. Append is O(1) amortized.
/// - Over the cap, we `removeFirst(N)` in a batch (amortized O(1) per append).
/// - The trailing incomplete line lives in `pending` so a chunk that ends
///   mid-line doesn't get stranded as a half-line in `lines`.
/// - `\r` (carriage return) resets the current line — that's the same
///   terminal semantics the old `appendWithCR` simulated, but O(C) on chunk
///   size only, never O(N) on existing buffer.
public struct LineBuffer: Sendable {
    /// Cap on retained lines. Beyond `maxLines + trimChunk`, drop oldest
    /// `trimChunk` lines. The batched trim is what keeps append amortized O(1).
    let maxLines: Int
    let trimChunk: Int
    /// Cap on the pending incomplete line. Without this, a script emitting
    /// long lines without newlines (e.g. `printf` progress) could grow
    /// `pending` unbounded.
    let maxPendingBytes: Int

    private(set) var lines: [String] = []
    private(set) var pending: String = ""
    private var pendingCarriageReturn = false

    public init(maxLines: Int = 5000, trimChunk: Int = 1000, maxPendingBytes: Int = 8 * 1024) {
        self.maxLines = maxLines
        self.trimChunk = trimChunk
        self.maxPendingBytes = maxPendingBytes
    }

    /// Append a chunk. The chunk may contain zero or more newlines.
    public mutating func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        // Scan scalar boundaries so CRLF is handled identically whether its
        // bytes arrive together or separately. A CR moves the write position;
        // it does not erase the visible line until replacement text arrives.
        var segmentStart = chunk.startIndex
        for index in chunk.unicodeScalars.indices {
            let scalar = chunk.unicodeScalars[index]
            guard scalar == "\r" || scalar == "\n" else { continue }
            appendSegment(chunk[segmentStart..<index])
            if scalar == "\n" {
                lines.append(pending)
                pending = ""
                pendingCarriageReturn = false
            } else {
                pendingCarriageReturn = true
            }
            segmentStart = chunk.unicodeScalars.index(after: index)
        }
        appendSegment(chunk[segmentStart...])
        var p = pending
        if p.utf8.count > maxPendingBytes {
            // Pending overflows — promote the suffix as a "line" so it shows
            // in materialize() and reset pending. Otherwise an output without
            // newlines (rare but possible) would get stranded.
            let suffix = String(p.suffix(maxPendingBytes))
            lines.append(String(suffix.dropLast(maxPendingBytes / 2)))
            p = String(suffix.suffix(maxPendingBytes / 2))
        }
        pending = p

        // Amortized trim: drop a batch of oldest lines when significantly
        // over cap. This keeps append amortized O(1).
        if lines.count > maxLines + trimChunk {
            lines.removeFirst(lines.count - maxLines)
        }
    }

    private mutating func appendSegment(_ segment: Substring) {
        guard !segment.isEmpty else { return }
        if pendingCarriageReturn {
            pending = ""
            pendingCarriageReturn = false
        }
        pending.append(contentsOf: segment)
    }

    /// Build a single string for display. O(N) but called only from UI
    /// (~10 Hz at most), not on every chunk arrival.
    public func materialize() -> String {
        if pending.isEmpty {
            return lines.joined(separator: "\n")
        }
        if lines.isEmpty {
            return pending
        }
        return lines.joined(separator: "\n") + "\n" + pending
    }

    public var isEmpty: Bool {
        lines.isEmpty && pending.isEmpty
    }
}

@MainActor
final class LiveOutputManager: ObservableObject {
    static let shared = LiveOutputManager()

    /// Only change counters are published. The bounded output is maintained by
    /// the worker that reads the pipe and materialized only when a view asks.
    @Published private(set) var tick: [UUID: Int] = [:]

    private var trackingIDs: Set<UUID> = []
    private var buffers: [UUID: IOBatcher] = [:]
    private var waitingForRegistration: Set<UUID> = []

    private init() {}

    func startTracking(taskId: UUID, waitForRegistration: Bool = false) {
        buffers[taskId] = IOBatcher(taskId: taskId)
        trackingIDs.insert(taskId)
        if waitForRegistration { waitingForRegistration.insert(taskId) }
        tick[taskId, default: 0] += 1
    }

    func processRegistered(taskId: UUID) {
        if waitingForRegistration.remove(taskId) != nil {
            tick[taskId, default: 0] += 1
        }
    }

    func stopTracking(taskId: UUID, preservingOutput: Bool = false) {
        waitingForRegistration.remove(taskId)
        trackingIDs.remove(taskId)
        if preservingOutput {
            tick[taskId, default: 0] += 1
        } else {
            buffers.removeValue(forKey: taskId)
            tick.removeValue(forKey: taskId)
        }
    }

    func outputBuffer(for taskId: UUID) -> IOBatcher? {
        buffers[taskId]
    }

    func outputChanged(taskId: UUID, buffer: IOBatcher) {
        guard buffers[taskId] === buffer, trackingIDs.contains(taskId),
              !waitingForRegistration.contains(taskId) else { return }
        tick[taskId, default: 0] += 1
    }

    func clear(taskId: UUID) {
        buffers[taskId]?.clear()
        if buffers[taskId] != nil { tick[taskId, default: 0] += 1 }
    }

    func appendStdout(taskId: UUID, data: Data) {
        buffers[taskId]?.appendStdout(data)
    }

    func appendStderr(taskId: UUID, data: Data) {
        buffers[taskId]?.appendStderr(data)
    }

    func stdout(for taskId: UUID) -> String? {
        guard !waitingForRegistration.contains(taskId) else { return nil }
        return buffers[taskId]?.stdout()
    }

    func stderr(for taskId: UUID) -> String? {
        guard !waitingForRegistration.contains(taskId) else { return nil }
        return buffers[taskId]?.stderr()
    }

    func isTracking(_ taskId: UUID) -> Bool {
        trackingIDs.contains(taskId)
    }
}
