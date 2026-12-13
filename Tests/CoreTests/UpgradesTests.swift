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
}
