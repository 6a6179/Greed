import Darwin
import Foundation
import GreedProtocol
import GreedTestSupport
import Testing

@testable import GreedLink

private func record(_ instance: String = "inst-1") -> PairRecord {
    PairRecord(instanceID: instance, token: AuthToken.generate().base64URL, port: 41080, addresses: [PairAddress(interface: "en0", family: "ipv4", address: "192.168.1.50")])
}

private func mode(_ url: URL) -> mode_t {
    var info = stat()
    stat(url.path, &info)
    return info.st_mode & 0o7777
}

extension LinkTests {
    @Suite struct PairingStoreTests {
        @Test func theFileIsPrivateAndTheFolderToo() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir.appendingPathComponent("Greed"))
            try store.save(record())
            #expect(mode(store.fileURL) == 0o600)
            #expect(mode(store.directory) == 0o700)
        }

        @Test func aRecordRoundTripsAndOverwritesWithoutLeavingTemporaries() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            #expect(try store.load() == nil)
            let first = record("a")
            try store.save(first)
            let loaded = try store.load()
            #expect(loaded?.instanceID == "a" && loaded?.token == first.token && loaded?.addresses == first.addresses)
            try store.save(record("b"))
            #expect(try store.load()?.instanceID == "b")
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["pairing.json"])
            #expect(mode(store.fileURL) == 0o600)
        }

        @Test func aFileOthersCanReadIsRefused() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(record())
            for bad: mode_t in [0o644, 0o640, 0o604, 0o660, 0o666] {
                chmod(store.fileURL.path, bad)
                #expect(throws: PairingStoreError.self, "mode \(String(bad, radix: 8))") { _ = try store.load() }
            }
            chmod(store.fileURL.path, 0o600)
            #expect(try store.load() != nil)
        }

        @Test func aFolderOthersCanWriteIsRefused() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(record())
            chmod(dir.path, 0o770)
            #expect(throws: PairingStoreError.self) { _ = try store.load() }
        }

        @Test func aSymlinkInPlaceOfTheFileIsRefused() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let real = dir.appendingPathComponent("elsewhere.json")
            let store = PairingStore(directory: dir)
            try store.save(record())
            try FileManager.default.moveItem(at: store.fileURL, to: real)
            try FileManager.default.createSymbolicLink(at: store.fileURL, withDestinationURL: real)
            #expect(throws: PairingStoreError.self) { _ = try store.load() }
        }

        @Test func garbageIsMalformedNotACrash() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(record())
            try Data("not json".utf8).write(to: store.fileURL)
            chmod(store.fileURL.path, 0o600)
            #expect(throws: PairingStoreError.malformed) { _ = try store.load() }
            // A token that is not 32 bytes is not a token.
            try Data(#"{"instanceID":"x","token":"AAAA","port":41080,"addresses":[],"savedAt":"2026-01-01T00:00:00Z"}"#.utf8).write(to: store.fileURL)
            chmod(store.fileURL.path, 0o600)
            #expect(throws: PairingStoreError.malformed) { _ = try store.load() }
        }

        @Test func theTokenNeverAppearsInADescription() {
            let r = record()
            #expect(!"\(r)".contains(r.token))
            #expect(!String(reflecting: r).contains(r.token))
            #expect(!"\(r.authToken!)".contains(r.token))
        }

        @Test func removeIsIdempotent() throws {
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            try store.save(record())
            try store.remove()
            try store.remove()
            #expect(try store.load() == nil)
        }

        @Test func pairingOverUsbStoresThePhonesTokenAndInstance() async throws {
            let rig = try await Rig.make()
            defer { Task { await rig.stop() } }
            let dir = try temporaryDirectory("pair")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = PairingStore(directory: dir)
            let saved = try await Pairing.fetchAndStore(over: rig.dialer(), into: store)
            #expect(saved.instanceID == rig.phone.instanceID)
            #expect(try store.load()?.instanceID == rig.phone.instanceID)
            #expect(mode(store.fileURL) == 0o600)
        }
    }
}
