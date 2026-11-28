import Foundation
import GreedPhoneKit
import Testing

@Suite("Instance store")
struct InstanceStoreTests {
    private func legacyFile(_ dir: URL, instanceID: String = "inst-old", token: String = "OLD-SECRET-TOKEN-VALUE") throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pairing.json")
        try Data(#"{"version":1,"instanceID":"\#(instanceID)","token":"\#(token)"}"#.utf8).write(to: url)
        return url
    }

    @Test func createsOnFirstLoadAndReloadsTheSameIdentity() throws {
        let dir = TempDirectory()
        let store = InstanceStore(directory: dir.url.appendingPathComponent("Greed"))
        let first = try store.load()
        #expect(!first.isEmpty)
        #expect(try store.load() == first)
    }

    @Test func differentStoresGetDifferentIdentities() throws {
        let dirA = TempDirectory()
        let dirB = TempDirectory()
        #expect(try InstanceStore(directory: dirA.url).load() != InstanceStore(directory: dirB.url).load())
    }

    @Test func anUpgradedInstallKeepsItsInstanceIDAndNoTokenRemainsOnDisk() throws {
        let dir = TempDirectory()
        let old = try legacyFile(dir.url)
        let id = try InstanceStore(directory: dir.url).load()
        #expect(id == "inst-old", "the Mac recognises the phone by this")
        #expect(!FileManager.default.fileExists(atPath: old.path), "the old file with the secret is gone")
        var everything = ""
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.url.path) {
            everything += String(decoding: try Data(contentsOf: dir.url.appendingPathComponent(name)), as: UTF8.self)
        }
        #expect(!everything.contains("OLD-SECRET-TOKEN-VALUE"))
        #expect(!everything.lowercased().contains("token"))
        // A second launch reads the new file.
        #expect(try InstanceStore(directory: dir.url).load() == "inst-old")
    }

    @Test func whenTheNewFileCannotBeWrittenTheIDSurvivesInTheOldFileWithoutTheToken() throws {
        let dir = TempDirectory()
        let old = try legacyFile(dir.url)
        // A folder where the new file belongs makes the write fail.
        try FileManager.default.createDirectory(at: dir.url.appendingPathComponent("instance.json"), withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try InstanceStore(directory: dir.url).load() }
        let left = String(decoding: try Data(contentsOf: old), as: UTF8.self)
        #expect(left.contains("inst-old"))
        #expect(!left.contains("OLD-SECRET-TOKEN-VALUE"))
        try FileManager.default.removeItem(at: dir.url.appendingPathComponent("instance.json"))
        #expect(try InstanceStore(directory: dir.url).load() == "inst-old")
    }

    @Test func theOldFileIsRemovedEvenWhenTheNewOneAlreadyExists() throws {
        let dir = TempDirectory()
        let store = InstanceStore(directory: dir.url)
        let id = try store.load()
        let old = try legacyFile(dir.url, instanceID: "someone-else")
        #expect(try store.load() == id)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func anUnreadableOldFileIsDeletedAndANewIdentityMade() throws {
        let dir = TempDirectory()
        try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
        let old = dir.url.appendingPathComponent("pairing.json")
        try Data("not json, but still a leftover".utf8).write(to: old)
        #expect(!(try InstanceStore(directory: dir.url).load()).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test func aCorruptFileIsReplaced() throws {
        let dir = TempDirectory()
        let store = InstanceStore(directory: dir.url)
        _ = try store.load()
        try Data("garbage".utf8).write(to: store.fileURL)
        #expect(!(try store.load()).isEmpty)
        #expect(try store.load() == store.load())
    }

    @Test func wipeMakesTheNextLoadNew() throws {
        let dir = TempDirectory()
        let store = InstanceStore(directory: dir.url)
        let before = try store.load()
        try store.wipe()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(try store.load() != before)
        try store.wipe()
        try store.wipe()
    }

    @Test func theFileIsPrivateAndKeptOutOfBackups() throws {
        let dir = TempDirectory()
        let store = InstanceStore(directory: dir.url.appendingPathComponent("Greed"))
        _ = try store.load()
        let attrs = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func theDefaultDirectoryIsInApplicationSupport() {
        #expect(InstanceStore.defaultDirectory().path.contains("Greed"))
    }
}
