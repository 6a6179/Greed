import Darwin
import Foundation
import Testing

@Suite struct LegacyPairingTests {
    private func temporaryDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("greed-legacy-\(UInt32.random(in: 0...UInt32.max))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    @Test func aLeftoverFileIsRemoved() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pairing.json")
        try Data("{}".utf8).write(to: file)
        let other = dir.appendingPathComponent("other.json")
        try Data("{}".utf8).write(to: other)
        #expect(LegacyPairing.removeLeftover(in: dir))
        #expect(!exists(file))
        #expect(exists(other), "only the pairing file goes")
    }

    @Test func nothingThereIsFine() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!LegacyPairing.removeLeftover(in: dir))
        #expect(!LegacyPairing.removeLeftover(in: dir.appendingPathComponent("missing")))
    }

    @Test func aLinkAtThatNameIsLeftAloneAndSoIsWhatItPointsTo() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.json")
        try Data("{}".utf8).write(to: target)
        let link = dir.appendingPathComponent("pairing.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(!LegacyPairing.removeLeftover(in: dir))
        #expect(exists(link))
        #expect(exists(target))
    }

    @Test func aFolderAtThatNameIsLeftAlone() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("pairing.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("inside"))
        #expect(!LegacyPairing.removeLeftover(in: dir))
        #expect(exists(folder.appendingPathComponent("inside")))
    }

    @Test func aFolderThatIsItselfALinkIsNotFollowed() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let file = real.appendingPathComponent("pairing.json")
        try Data("{}".utf8).write(to: file)
        let link = dir.appendingPathComponent("Greed")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(!LegacyPairing.removeLeftover(in: link))
        #expect(exists(file))
    }
}
