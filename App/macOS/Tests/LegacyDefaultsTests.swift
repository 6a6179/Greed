import Foundation
import Testing

@Suite struct LegacyDefaultsTests {
    private struct Domains {
        let oldName = "greed.test.old.\(UUID().uuidString)"
        let newName = "greed.test.new.\(UUID().uuidString)"
        let old: UserDefaults
        let new: UserDefaults

        init() {
            old = UserDefaults(suiteName: oldName)!
            new = UserDefaults(suiteName: newName)!
        }

        func cleanUp() {
            old.removePersistentDomain(forName: oldName)
            new.removePersistentDomain(forName: newName)
        }

        func adopt(current: String?? = nil) -> [String] {
            LegacyDefaults.adopt(from: old, into: new, oldDomain: oldName, currentDomain: current ?? newName)
        }
    }

    @Test func copiesGreedKeysOfSeveralTypes() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set(true, forKey: "greed.killSwitch")
        d.old.set("direct", forKey: "greed.mode")
        d.old.set(Data([1, 2, 3]), forKey: "greed.signingMemory")
        d.old.set(12.5, forKey: "greed.lastShownRestoreAt")
        let copied = d.adopt()
        #expect(copied == ["greed.killSwitch", "greed.lastShownRestoreAt", "greed.mode", "greed.signingMemory"])
        #expect(d.new.bool(forKey: "greed.killSwitch"))
        #expect(d.new.string(forKey: "greed.mode") == "direct")
        #expect(d.new.data(forKey: "greed.signingMemory") == Data([1, 2, 3]))
        #expect(d.new.double(forKey: "greed.lastShownRestoreAt") == 12.5)
    }

    @Test func aKeyAlreadySavedInTheNewDomainWins() {
        let d = Domains()
        defer { d.cleanUp() }
        d.new.set("usb", forKey: "greed.mode")
        d.old.set("direct", forKey: "greed.mode")
        d.old.set(true, forKey: "greed.lanFallback")
        #expect(d.adopt() == ["greed.lanFallback"])
        #expect(d.new.string(forKey: "greed.mode") == "usb")
        #expect(d.new.bool(forKey: "greed.lanFallback"))
    }

    @Test func keysWithoutThePrefixStayBehind() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set("x", forKey: "other.key")
        d.old.set("y", forKey: "greedy")
        d.old.set(true, forKey: "greed.killSwitch")
        #expect(d.adopt() == ["greed.killSwitch"])
        #expect(d.new.object(forKey: "other.key") == nil)
        #expect(d.new.object(forKey: "greedy") == nil)
    }

    @Test func theOldDomainIsRemoved() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set(true, forKey: "greed.killSwitch")
        d.old.set("x", forKey: "other.key")
        d.adopt()
        #expect(d.old.persistentDomain(forName: d.oldName) == nil)
    }

    @Test func aSecondRunDoesNothing() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set(true, forKey: "greed.killSwitch")
        #expect(d.adopt() == ["greed.killSwitch"])
        d.new.set(false, forKey: "greed.killSwitch")
        #expect(d.adopt().isEmpty)
        #expect(!d.new.bool(forKey: "greed.killSwitch"))
    }

    @Test func theCurrentDomainIsNeverTouched() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set(true, forKey: "greed.killSwitch")
        #expect(d.adopt(current: .some(d.oldName)).isEmpty)
        #expect(d.old.bool(forKey: "greed.killSwitch"))
        #expect(d.old.persistentDomain(forName: d.oldName) != nil)
    }

    @Test func noCurrentDomainDoesNothing() {
        let d = Domains()
        defer { d.cleanUp() }
        d.old.set(true, forKey: "greed.killSwitch")
        #expect(d.adopt(current: .some(nil)).isEmpty)
        #expect(d.old.bool(forKey: "greed.killSwitch"))
        #expect(d.new.object(forKey: "greed.killSwitch") == nil)
    }

    @Test func nothingToAdoptIsFine() {
        let d = Domains()
        defer { d.cleanUp() }
        #expect(d.adopt().isEmpty)
    }
}
