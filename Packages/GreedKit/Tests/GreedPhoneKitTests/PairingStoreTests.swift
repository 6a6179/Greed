import Foundation
import GreedPhoneKit
import GreedProtocol
import Testing

@Suite("Pairing store")
struct PairingStoreTests {
    @Test func createsOnFirstLoadAndReloadsTheSameIdentity() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url.appendingPathComponent("Greed"))
        let first = try store.load()
        let second = try store.load()
        #expect(first == second)
        #expect(!first.instanceID.isEmpty)
        #expect(first.token.bytes.count == Wire.Auth.tokenLength)
    }

    @Test func differentStoresGetDifferentIdentities() throws {
        // Named, so the directories live (and are removed) with the test instead of being deleted the moment .url is read.
        let dirA = TempDirectory()
        let dirB = TempDirectory()
        let a = try PairingStore(directory: dirA.url).load()
        let b = try PairingStore(directory: dirB.url).load()
        #expect(a.instanceID != b.instanceID)
        #expect(a.token != b.token)
    }

    @Test func rotateChangesOnlyTheToken() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        let before = try store.load()
        let rotated = try store.rotateToken()
        #expect(rotated.instanceID == before.instanceID)
        #expect(rotated.token != before.token)
        #expect(try store.load() == rotated)
    }

    @Test func wipeRemovesTheFileAndTheNextLoadIsFresh() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        let before = try store.load()
        try store.wipe()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        try store.wipe() // wiping nothing is fine
        let after = try store.load()
        #expect(after.instanceID != before.instanceID)
        #expect(after.token != before.token)
    }

    @Test func aCorruptFileIsReplacedNotTrusted() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        _ = try store.load()
        try Data("{not json".utf8).write(to: store.fileURL)
        let fresh = try store.load()
        #expect(fresh.token.bytes.count == Wire.Auth.tokenLength)
        #expect(try store.load() == fresh)
    }

    @Test func aFileWithAShortTokenIsReplaced() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        let bad = #"{"version":1,"instanceID":"abc","token":"AAAA"}"#
        try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
        try Data(bad.utf8).write(to: store.fileURL)
        let loaded = try store.load()
        #expect(loaded.instanceID != "abc")
    }

    @Test func fileIsPrivateAndExcludedFromBackup() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        _ = try store.load()
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let values = try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let dirValues = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(dirValues.isExcludedFromBackup == true)
    }

    @Test func fileHoldsTheTokenButDescriptionsDoNot() throws {
        let dir = TempDirectory()
        let store = PairingStore(directory: dir.url)
        let pairing = try store.load()
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(text.contains(pairing.token.base64URL))
        #expect(!"\(pairing)".contains(pairing.token.base64URL))
    }

    @Test func defaultDirectoryIsApplicationSupportNotDocuments() {
        let path = PairingStore.defaultDirectory().path
        #expect(path.hasSuffix("/Greed"))
        #expect(!path.contains("/Documents/"))
    }
}
