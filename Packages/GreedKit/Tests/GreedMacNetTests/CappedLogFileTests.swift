import Darwin
import Foundation
import Testing

@testable import GreedMacNet

extension MacNetTests {
    /// The helper's log keeps its newest part once it grows past the limit.
    @Suite struct CappedLogFileTests {
        /// A directory of our own under the temporary directory, removed at the end of each test.
        final class Scratch {
            let directory: String
            var path: String { directory + "/helper.log" }

            init() throws {
                var template = Array((NSTemporaryDirectory() + "greed-log-XXXXXX").utf8CString)
                guard mkdtemp(&template) != nil else { throw TestFailure("mkdtemp") }
                directory = String(cString: template)
            }

            deinit { try? FileManager.default.removeItem(atPath: directory) }

            /// Opens the way launchd does for StandardErrorPath: write-only, append, create.
            func open(path: String? = nil, append: Bool = true) -> Int32 {
                Darwin.open(path ?? self.path, O_WRONLY | O_CREAT | (append ? O_APPEND : 0), 0o644)
            }

            func contents(_ path: String? = nil) throws -> String {
                String(decoding: try Data(contentsOf: URL(fileURLWithPath: path ?? self.path)), as: UTF8.self)
            }
        }

        static func lines(_ range: Range<Int>) -> String { range.map { "line \($0) xxxxxxxxxx\n" }.joined() }

        @Test(arguments: [true, false]) func aFilePastTheLimitKeepsItsNewestPart(append: Bool) throws {
            let scratch = try Scratch()
            let fd = scratch.open(append: append)
            defer { close(fd) }
            let log = CappedLogFile(descriptor: fd, path: scratch.path, limit: 1000, keep: 300)
            for i in 0..<200 { log.append("line \(i) xxxxxxxxxx\n") }
            let text = try scratch.contents()
            #expect(text.utf8.count <= 1000 + 30)
            #expect(text.hasSuffix("line 199 xxxxxxxxxx\n"))
            #expect(text.hasPrefix("line "), "the file starts on a whole line")
            // Whole lines, in order, nothing repeated.
            let numbers = text.split(separator: "\n").compactMap { $0.split(separator: " ").dropFirst().first.flatMap { Int($0) } }
            #expect(numbers == Array((numbers.first!)...199))
            #expect(numbers.count > 1, "it kept something")
        }

        @Test func aFileUnderTheLimitIsLeftAlone() throws {
            let scratch = try Scratch()
            let fd = scratch.open()
            defer { close(fd) }
            let log = CappedLogFile(descriptor: fd, path: scratch.path, limit: 10_000, keep: 300)
            for i in 0..<50 { log.append("line \(i) xxxxxxxxxx\n") }
            #expect(try scratch.contents() == Self.lines(0..<50))
        }

        @Test func trimmingKeepsThePermissionsAndTheSameFile() throws {
            let scratch = try Scratch()
            let fd = scratch.open()
            defer { close(fd) }
            fchmod(fd, 0o640)
            var before = stat()
            fstat(fd, &before)
            let log = CappedLogFile(descriptor: fd, path: scratch.path, limit: 500, keep: 100)
            for i in 0..<100 { log.append("line \(i) xxxxxxxxxx\n") }
            var after = stat()
            #expect(stat(scratch.path, &after) == 0)
            #expect(after.st_ino == before.st_ino)
            #expect(after.st_mode & 0o777 == 0o640)
        }

        @Test func aSymbolicLinkAtThePathIsNeverFollowed() throws {
            let scratch = try Scratch()
            let real = scratch.directory + "/real.log"
            let other = scratch.directory + "/other.log"
            try Self.lines(0..<100).write(toFile: other, atomically: true, encoding: .utf8)
            let fd = scratch.open(path: real)
            defer { close(fd) }
            symlink(other, scratch.path)
            let log = CappedLogFile(descriptor: fd, path: scratch.path, limit: 500, keep: 100)
            for i in 0..<100 { log.append("line \(i) xxxxxxxxxx\n") }
            #expect(try scratch.contents(other) == Self.lines(0..<100), "the file behind the link is untouched")
            #expect(try scratch.contents(real).hasPrefix("line 0 "), "the real file was not trimmed either")
        }

        @Test func aPathThatIsAnotherFileIsNotUsed() throws {
            let scratch = try Scratch()
            let fd = scratch.open(path: scratch.directory + "/a.log")
            defer { close(fd) }
            try Self.lines(0..<100).write(toFile: scratch.path, atomically: true, encoding: .utf8)
            let log = CappedLogFile(descriptor: fd, path: scratch.path, limit: 500, keep: 100)
            for i in 0..<100 { log.append("line \(i) xxxxxxxxxx\n") }
            #expect(try scratch.contents() == Self.lines(0..<100))
        }

        @Test func aDescriptorThatIsNotAFileIsOnlyWrittenTo() throws {
            var ends: [Int32] = [0, 0]
            #expect(pipe(&ends) == 0)
            defer { close(ends[0]); close(ends[1]) }
            let log = CappedLogFile(descriptor: ends[1], path: "/nonexistent/greed", limit: 1, keep: 1)
            log.append("hello\n")
            var buffer = [UInt8](repeating: 0, count: 16)
            #expect(read(ends[0], &buffer, buffer.count) == 6)
        }
    }
}
