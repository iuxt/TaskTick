import Foundation
import Testing
@testable import TaskTickApp

@Suite("Rotating file output")
struct LogFileWriterTests {
    @Test("Task folders preserve names and sanitize unsafe path components",
          arguments: [("每日备份", "每日备份"), ("backup/job:daily\\run", "backup-job-daily-run"),
                      ("..", "task"), (".", "task"), ("  ", "task")])
    func taskFolderNames(_ names: (String, String)) throws {
        let root = try #require(LogFileWriter.logsDirectory())
        let folder = try #require(LogFileWriter.executionDirectory(for: names.0))
        #expect(folder.deletingLastPathComponent() == root)
        #expect(folder.lastPathComponent == names.1)
        let start = Date()
        let first = try #require(LogFileWriter.executionFileURL(taskName: names.0, logId: UUID(), startedAt: start))
        let second = try #require(LogFileWriter.executionFileURL(taskName: names.0, logId: UUID(), startedAt: start))
        #expect(first != second)
        #expect(first.deletingLastPathComponent() == folder)
        #expect(first.pathExtension == "log")
    }

    @Test("Clearing an open writer preserves the file and resets its offset and rotation size")
    func clearOpenWriter() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("service.log")
        let writer = try #require(LogFileWriter(taskName: "service", path: url.path,
                                               maximumBytes: 10, rotationCount: 1))
        writer.append(Data("123456789".utf8))
        try writer.clear()
        #expect(try Data(contentsOf: url).isEmpty)
        writer.append(Data("after".utf8))
        writer.close()
        #expect(try String(contentsOf: url, encoding: .utf8) == "after")
        #expect(!FileManager.default.fileExists(atPath: url.path + ".1"))
    }

    @Test("Rotates at the byte limit and retains configured archives")
    func rotatesAndRetainsArchives() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("service.log").path
        let writer = try #require(LogFileWriter(
            taskName: "service",
            path: path,
            append: true,
            maximumBytes: 10,
            rotationCount: 2
        ))
        writer.append(Data("0123456789abcdefghijKLMNO".utf8))
        writer.close()

        let active = try String(contentsOfFile: path, encoding: .utf8)
        let firstArchive = try String(contentsOfFile: path + ".1", encoding: .utf8)
        let secondArchive = try String(contentsOfFile: path + ".2", encoding: .utf8)
        #expect(active == "KLMNO")
        #expect(firstArchive == "abcdefghij")
        #expect(secondArchive == "0123456789")
    }

    @Test("Append mode preserves an existing partial log")
    func appendModePreservesExistingOutput() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("service.log")
        try Data("before\n".utf8).write(to: url)
        let writer = try #require(LogFileWriter(
            taskName: "service",
            path: url.path,
            append: true,
            maximumBytes: 1_024,
            rotationCount: 1
        ))
        writer.append(Data("after\n".utf8))
        writer.close()

        let output = try String(contentsOf: url, encoding: .utf8)
        #expect(output == "before\nafter\n")
    }

    @Test("Rotation never splits a UTF-8 scalar between files")
    func rotationPreservesUTF8Boundaries() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("unicode-rotation.log").path
        let writer = try #require(LogFileWriter(
            taskName: "unicode",
            path: path,
            maximumBytes: 5,
            rotationCount: 2
        ))
        writer.append(Data("abc🙂def".utf8))
        writer.close()

        let active = try String(contentsOfFile: path, encoding: .utf8)
        let first = try String(contentsOfFile: path + ".1", encoding: .utf8)
        let second = try String(contentsOfFile: path + ".2", encoding: .utf8)
        #expect(second + first + active == "abc🙂def")
    }

    @Test("A capped execution file preserves UTF-8 and accepts new output after clear")
    func cappedExecutionFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("execution.log")
        let writer = try #require(LogFileWriter(
            taskName: "scheduled", path: url.path, maximumBytes: 64, truncateAtLimit: true
        ))
        writer.append(Data(String(repeating: "🙂", count: 30).utf8))
        writer.append(Data("discarded".utf8))
        let content = try String(contentsOf: url, encoding: .utf8)
        #expect(content.hasPrefix("🙂"))
        #expect(content.hasSuffix("[Log file size limit reached]\n"))
        #expect(content.utf8.count <= 64)
        #expect(!content.contains("discarded"))
        #expect(LogFileWriter.filesIncludingArchives(at: url) == [url])
        try writer.clear()
        writer.append(Data("fresh output".utf8))
        writer.close()
        #expect(try String(contentsOf: url, encoding: .utf8) == "fresh output")
    }
}
