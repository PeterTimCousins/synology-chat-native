import XCTest
@testable import SynologyChatNative

@MainActor final class ChatEmojiPreferencesTests: XCTestCase {
    let first = String(repeating: "a", count: 64)
    let second = String(repeating: "b", count: 64)
    func testExactToneVariantsRemainDistinctAndMoveToFront() throws {
        let p = ChatEmojiPreferences(); p.activate(scope: first)
        let toned = try XCTUnwrap(ChatReactionKind(rawValue: "thumbsup_tone3"))
        p.record(.thumbsUp); p.record(toned); p.record(.heart); p.record(toned)
        XCTAssertEqual(p.recent.map(\.rawValue), [toned.rawValue, ChatReactionKind.heart.rawValue, ChatReactionKind.thumbsUp.rawValue])
        p.setSkinTone(5, for: .people)
        XCTAssertEqual(p.recent[0], toned)
    }
    func testBoundedQueueKeepsMostRecentlySelected24() {
        let p = ChatEmojiPreferences(); p.activate(scope: first)
        let choices = Array(ChatReactionKind.allCases.prefix(40))
        choices.forEach(p.record)
        XCTAssertEqual(p.recent, Array(choices.reversed().prefix(24)))
    }
    func testUnknownAccountCannotReadOrWriteAndSwitchRestoresOwnState() {
        let p = ChatEmojiPreferences()
        p.record(.heart); p.setSkinTone(4, for: .people)
        XCTAssertTrue(p.recent.isEmpty); XCTAssertEqual(p.skinTone(for: .people), 0)
        p.activate(scope: first); p.record(.heart); p.setSkinTone(4, for: .people)
        p.activate(scope: second); XCTAssertTrue(p.recent.isEmpty); XCTAssertEqual(p.skinTone(for: .people), 0)
        p.record(.eyes); p.setSkinTone(1, for: .people)
        p.activate(scope: nil); XCTAssertTrue(p.recent.isEmpty); XCTAssertEqual(p.skinTone(for: .people), 0)
        p.activate(scope: first); XCTAssertEqual(p.recent, [.heart]); XCTAssertEqual(p.skinTone(for: .people), 4)
        p.activate(scope: second); XCTAssertEqual(p.recent, [.eyes]); XCTAssertEqual(p.skinTone(for: .people), 1)
    }
    func testInvalidScopeAndToneAreRejected() {
        let p = ChatEmojiPreferences(); p.activate(scope: "https://example.test/private")
        p.record(.heart); XCTAssertTrue(p.recent.isEmpty)
        p.activate(scope: first); p.setSkinTone(3, for: .people); p.setSkinTone(-1, for: .people); p.setSkinTone(6, for: .people)
        XCTAssertEqual(p.skinTone(for: .people), 3)
    }
    func testDurableRestoreSanitizesCatalogueAndDeduplicates() throws {
        let suite = temporaryPreferences("EmojiTests.")
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        d.set(Data(#"{"version":1,"recent":["heart","not_a_real_emoji","heart","thumbsup_tone3"],"tone":99}"#.utf8), forKey: ChatEmojiPreferences.key(first))
        let p = ChatEmojiPreferences(defaults: d); p.activate(scope: first)
        XCTAssertEqual(p.recent.map(\.rawValue), ["heart", "thumbsup_tone3"])
        XCTAssertEqual(p.skinTone(for: .people), 0)
        p.setSkinTone(2, for: .people); p.record(.eyes)
        let restored = ChatEmojiPreferences(defaults: d); restored.activate(scope: first)
        XCTAssertEqual(restored.recent, p.recent); XCTAssertEqual(restored.skinTone(for: .people), 2)
    }
    func testLegacyToneSeedsBothSectionsAndSubsequentChoicesRemainAccountScoped() throws {
        let suite = temporaryPreferences("EmojiTests.")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ChatEmojiPreferences.key(first)
        let legacy = Data(#"{"version":1,"recent":["swimmer_tone4","thumbsup_tone1"],"tone":3}"#.utf8)
        defaults.set(legacy, forKey: key)
        let prefs = ChatEmojiPreferences(defaults: defaults)
        prefs.activate(scope: first)
        XCTAssertEqual(prefs.skinTone(for: .people), 3)
        XCTAssertEqual(prefs.skinTone(for: .activity), 3)
        XCTAssertEqual(defaults.data(forKey: key), legacy)
        prefs.setSkinTone(5, for: .activity)
        prefs.setSkinTone(2, for: .people)
        prefs.setSkinTone(6, for: .activity)
        XCTAssertEqual(prefs.recent.map(\.rawValue), ["swimmer_tone4", "thumbsup_tone1"])

        let restored = ChatEmojiPreferences(defaults: defaults)
        restored.activate(scope: first)
        restored.replaceRecent([.heart])
        restored.activate(scope: second)
        XCTAssertEqual(restored.skinTone(for: .activity), 0)
        restored.setSkinTone(1, for: .activity)
        restored.activate(scope: first)
        XCTAssertEqual(restored.skinTone(for: .people), 2)
        XCTAssertEqual(restored.skinTone(for: .activity), 5)
        XCTAssertEqual(restored.recent, [.heart])
    }

    func testCorruptOversizedAndFutureDataDefaultWithoutRewriting() throws {
        let suite = temporaryPreferences("EmojiTests.")
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        for data in [Data("bad".utf8), Data(repeating: 32, count: 4097), Data(#"{"version":2,"recent":["heart"],"tone":2}"#.utf8)] {
            d.set(data, forKey: ChatEmojiPreferences.key(first))
            let p = ChatEmojiPreferences(defaults: d); p.activate(scope: first)
            XCTAssertTrue(p.recent.isEmpty); XCTAssertEqual(p.skinTone(for: .people), 0)
            XCTAssertEqual(d.data(forKey: ChatEmojiPreferences.key(first)), data)
        }
    }
}
