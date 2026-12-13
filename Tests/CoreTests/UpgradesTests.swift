import XCTest
@testable import JBoardCore

final class UpgradesTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var doc: MockDocument!
    private var settings: KeyboardSettings!
    private var dictionary: PersonalDictionary!
    private var exclusions: SuggestionExclusions!
    private var learned: LearnedWordPairs!
    private var engine: InputController!

    override func setUp() {
        suite = "JBoardUpgradeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        doc = MockDocument()
        settings = KeyboardSettings(defaults: defaults)
        dictionary = PersonalDictionary(defaults: defaults)
        exclusions = SuggestionExclusions(defaults: defaults)
        learned = LearnedWordPairs(defaults: defaults, exclusions: exclusions)
        engine = InputController(
            document: doc,
            candidates: CandidateService(
                lexicons: [FrequencyLexicon(entries: ["hello": 2_000, "help": 3_000, "i'm": 50_000, "i'd": 20_000]), dictionary],
                learnedPairs: learned,
                exclusions: exclusions
            ),
            settings: settings,
            learnedPairs: learned
        )
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testAutoCapitalizationAtStartSentenceAndNewline() {
        engine.refresh()
        XCTAssertEqual(engine.shift, .once)
        engine.type("h"); engine.type("i")
        XCTAssertEqual(doc.text, "Hi")
        XCTAssertEqual(engine.shift, .off)

        engine.type("."); engine.type(" ")
        XCTAssertEqual(engine.shift, .once)
        engine.type("t"); engine.type("here")
        XCTAssertEqual(doc.text, "Hi. There")

        engine.type("\n")
        XCTAssertEqual(engine.shift, .once)
        engine.backspace()
        XCTAssertEqual(engine.shift, .off)
    }

    func testAutoCapitalizationCanBeCancelledManuallyAndDisabled() {
        engine.refresh()
        XCTAssertEqual(engine.shift, .once)
        engine.toggleShift()
        XCTAssertEqual(engine.shift, .off)
        engine.refresh()
        XCTAssertEqual(engine.shift, .off)
        engine.type("a")
        XCTAssertEqual(doc.text, "a")

        settings.autoCapitalizeEnabled = false
        doc.text = ""; engine.refresh()
        XCTAssertEqual(engine.shift, .off)
    }

    func testDoubleSpaceInsertsPeriodAndTriggersAutoCap() {
        engine.type("hello")
        engine.type(" ")
        XCTAssertEqual(doc.text, "hello ")
        engine.type(" ")
        XCTAssertEqual(doc.text, "hello. ")
        XCTAssertEqual(engine.shift, .once)
        engine.type("n"); engine.type("ext")
        XCTAssertEqual(doc.text, "hello. Next")

        // A third space does not insert another period.
        doc.text = "hello"; engine.refresh()
        engine.type(" "); engine.type(" "); engine.type(" ")
        XCTAssertEqual(doc.text, "hello.  ")
    }

    func testDoubleSpacePeriodRespectsSetting() {
        settings.doubleSpacePeriodEnabled = false
        engine.type("hello"); engine.type(" "); engine.type(" ")
        XCTAssertEqual(doc.text, "hello  ")
    }

    func testHeldBackspaceRepeatsAfterInitialGuard() {
        var press = BackspacePress()
        press.begin(at: 10.0, delay: 0.08, repeatAfter: 0.42, repeatInterval: 0.09)
        XCTAssertFalse(press.consume(at: 10.05))
        XCTAssertTrue(press.consume(at: 10.08))
        XCTAssertFalse(press.consume(at: 10.2))
        XCTAssertFalse(press.consumeRepeat(at: 10.40))
        XCTAssertEqual(press.remainingRepeatDelay(at: 10.40)!, 0.02, accuracy: 0.0001)
        XCTAssertTrue(press.consumeRepeat(at: 10.42))
        XCTAssertFalse(press.consumeRepeat(at: 10.49))
        XCTAssertTrue(press.consumeRepeat(at: 10.51))
        press.cancel()
        XCTAssertFalse(press.consumeRepeat(at: 11.0))
        XCTAssertNil(press.remainingRepeatDelay(at: 11.0))
    }

    func testShortContractionsSuggestCapitalizedForms() {
        let candidates = CandidateService(lexicons: [BundledLexicon()])
        XCTAssertTrue(candidates.candidates(for: "im").contains("I'm"))
        XCTAssertTrue(candidates.candidates(for: "id").contains("I'd"))
        XCTAssertTrue(candidates.candidates(for: "il").contains("I'll"))
        XCTAssertTrue(candidates.candidates(for: "iv").contains("I've"))
        XCTAssertTrue(candidates.candidates(for: "IM").contains("I'M"))
        XCTAssertTrue(candidates.candidates(for: "cant").contains("can't"))
        XCTAssertTrue(candidates.candidates(for: "dont").contains("don't"))
        XCTAssertTrue(candidates.candidates(for: "wont").contains("won't"))
        XCTAssertTrue(candidates.candidates(for: "ill").contains("I'll"))
        XCTAssertTrue(candidates.candidates(for: "its").contains("it's"))
        XCTAssertTrue(candidates.candidates(for: "youve").contains("you've"))
    }

    func testSwipeDecodingSupportsContractions() {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        var keys: [SwipeKey] = []
        var centers: [Character: (Double, Double)] = [:]
        for (r, row) in rows.enumerated() {
            let inset = r == 1 ? 0.5 : (r == 2 ? 1.5 : 0.0)
            for (c, ch) in row.enumerated() {
                let x = inset + Double(c), y = Double(r) * 1.2
                keys.append(SwipeKey(letter: String(ch), x: x, y: y))
                centers[ch] = (x, y)
            }
        }
        func swipe(_ letters: String) -> [SwipeSample] {
            letters.enumerated().map { idx, ch in
                let pt = centers[ch]!
                return SwipeSample(x: pt.0, y: pt.1, time: Double(idx) * 0.06)
            }
        }
        let decoder = LocalSwipeDecoder(words: BundledLexicon().swipeWords)
        let cant = decoder.decode(samples: swipe("cant"), keys: keys)
        XCTAssertEqual(cant.first, "can't", "Got \(cant)")
        let dont = decoder.decode(samples: swipe("dont"), keys: keys)
        XCTAssertEqual(dont.first, "don't", "Got \(dont)")
        let ill = decoder.decode(samples: swipe("ill"), keys: keys)
        XCTAssertEqual(ill.first, "I'll", "Got \(ill)")

        // Verify InputController accepts apostrophe swipe results cleanly.
        XCTAssertTrue(engine.insertSwipe(ill))
        XCTAssertEqual(doc.text, "I'll ")
    }

    func testCanSaveCurrentWordAndPersonalSeedAppliesOnce() {
        engine.type("ntmwd")
        XCTAssertTrue(engine.canSaveCurrentWord)
        dictionary.add("NTMWD")
        XCTAssertFalse(engine.canSaveCurrentWord)

        exclusions.hide("blockedword")
        let seed = PersonalSeed(
            version: "test-v1",
            words: ["Newbigin", "blockedword", "clarifier"],
            pairs: [
                .init(previous: "aeration", word: "basin", count: 5),
                .init(previous: "aeration", word: "blockedword", count: 9)
            ]
        )
        XCTAssertTrue(PersonalSeed.apply(seed, dictionary: dictionary, learnedPairs: learned, exclusions: exclusions, defaults: defaults))
        XCTAssertTrue(dictionary.contains("Newbigin"))
        XCTAssertFalse(dictionary.contains("blockedword"))
        XCTAssertEqual(learned.suggestions(after: "aeration "), ["basin"])

        // User removes a word later; re-applying the same seed version must not resurrect it.
        dictionary.remove("Newbigin")
        XCTAssertFalse(PersonalSeed.apply(seed, dictionary: dictionary, learnedPairs: learned, exclusions: exclusions, defaults: defaults))
        XCTAssertFalse(dictionary.contains("Newbigin"))
    }

    func testSloppySwipeReturnsMultipleCandidatesAndHapticSettingPersists() {
        XCTAssertTrue(settings.hapticFeedbackEnabled)
        settings.hapticFeedbackEnabled = false
        XCTAssertFalse(KeyboardSettings(defaults: defaults).hapticFeedbackEnabled)

        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        var keys: [SwipeKey] = []
        var centers: [Character: (Double, Double)] = [:]
        for (r, row) in rows.enumerated() {
            let inset = r == 1 ? 0.5 : (r == 2 ? 1.5 : 0.0)
            for (c, ch) in row.enumerated() {
                let x = inset + Double(c), y = Double(r) * 1.2
                keys.append(SwipeKey(letter: String(ch), x: x, y: y))
                centers[ch] = (x, y)
            }
        }
        // Sloppy swipe for "water" with noticeably offset start/middle/end
        let raw = [
            (centers["w"]!.0 - 0.55, centers["w"]!.1 + 0.45),
            (centers["a"]!.0 + 0.45, centers["a"]!.1 - 0.3),
            (centers["t"]!.0 - 0.35, centers["t"]!.1 + 0.5),
            (centers["e"]!.0 + 0.3, centers["e"]!.1 + 0.4),
            (centers["r"]!.0 + 0.5, centers["r"]!.1 - 0.35)
        ]
        let samples = raw.enumerated().map { SwipeSample(x: $0.element.0, y: $0.element.1, time: Double($0.offset) * 0.08) }
        let decoder = LocalSwipeDecoder(words: BundledLexicon().swipeWords)
        let results = decoder.decode(samples: samples, keys: keys)
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.contains("water"), "Expected sloppy swipe to include 'water', got \(results)")
    }
}
