import Foundation

public struct LexiconMatch {
    public let word: String
    public let frequency: Int64
    public let editCost: Double
    public let personal: Bool
    public init(word: String, frequency: Int64 = 1_000, editCost: Double = 0, personal: Bool = false) {
        self.word = word; self.frequency = frequency; self.editCost = editCost; self.personal = personal
    }
}

public protocol LexiconService {
    func completions(for prefix: String) -> [String]
    func matches(for prefix: String) -> [LexiconMatch]
}
public extension LexiconService {
    func matches(for prefix: String) -> [LexiconMatch] {
        completions(for: prefix).map { LexiconMatch(word: $0) }
    }
}

func normalizedWord(_ word: String) -> String {
    word.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "’", with: "'")
}

public enum EnglishContractions {
    /// Apostrophe-free lookup for common English contractions, used by both tap
    /// suggestions and swipe decoding. Higher-frequency weights reflect real daily
    /// usage rather than the flat 300k placeholder in the upstream word list.
    public static let byStripped: [String: (word: String, swipeFrequency: Int64)] = [
        "aint": ("ain't", 80_000_000),
        "arent": ("aren't", 200_000_000),
        "cant": ("can't", 600_000_000),
        "couldnt": ("couldn't", 250_000_000),
        "couldve": ("could've", 120_000_000),
        "didnt": ("didn't", 450_000_000),
        "doesnt": ("doesn't", 400_000_000),
        "dont": ("don't", 900_000_000),
        "hadnt": ("hadn't", 120_000_000),
        "hasnt": ("hasn't", 180_000_000),
        "havent": ("haven't", 250_000_000),
        "hed": ("he'd", 100_000_000),
        "hell": ("he'll", 90_000_000),
        "heres": ("here's", 180_000_000),
        "hes": ("he's", 350_000_000),
        "howd": ("how'd", 60_000_000),
        "howll": ("how'll", 40_000_000),
        "howre": ("how're", 40_000_000),
        "id": ("I'd", 300_000_000),
        "il": ("I'll", 400_000_000),
        "ill": ("I'll", 400_000_000),
        "im": ("I'm", 900_000_000),
        "isnt": ("isn't", 300_000_000),
        "itd": ("it'd", 80_000_000),
        "itll": ("it'll", 120_000_000),
        "its": ("it's", 550_000_000),
        "iv": ("I've", 350_000_000),
        "ive": ("I've", 350_000_000),
        "lets": ("let's", 300_000_000),
        "mightve": ("might've", 80_000_000),
        "mustnt": ("mustn't", 40_000_000),
        "neednt": ("needn't", 30_000_000),
        "oclock": ("o'clock", 80_000_000),
        "shed": ("she'd", 80_000_000),
        "shell": ("she'll", 80_000_000),
        "shes": ("she's", 300_000_000),
        "shouldnt": ("shouldn't", 200_000_000),
        "shouldve": ("should've", 120_000_000),
        "somebodys": ("somebody's", 60_000_000),
        "someones": ("someone's", 90_000_000),
        "somethings": ("something's", 90_000_000),
        "thats": ("that's", 600_000_000),
        "theres": ("there's", 400_000_000),
        "theyd": ("they'd", 120_000_000),
        "theyll": ("they'll", 180_000_000),
        "theyre": ("they're", 400_000_000),
        "theyve": ("they've", 200_000_000),
        "wasnt": ("wasn't", 300_000_000),
        "wed": ("we'd", 100_000_000),
        "well": ("we'll", 180_000_000),
        "were": ("we're", 250_000_000),
        "werent": ("weren't", 160_000_000),
        "weve": ("we've", 250_000_000),
        "whats": ("what's", 400_000_000),
        "wheres": ("where's", 180_000_000),
        "whod": ("who'd", 60_000_000),
        "wholl": ("who'll", 60_000_000),
        "whore": ("who're", 20_000_000),
        "whos": ("who's", 220_000_000),
        "whyd": ("why'd", 60_000_000),
        "whyre": ("why're", 30_000_000),
        "whys": ("why's", 80_000_000),
        "wont": ("won't", 450_000_000),
        "wouldnt": ("wouldn't", 300_000_000),
        "wouldve": ("would've", 150_000_000),
        "yall": ("y'all", 180_000_000),
        "youd": ("you'd", 160_000_000),
        "youll": ("you'll", 250_000_000),
        "youre": ("you're", 550_000_000),
        "youve": ("you've", 300_000_000)
    ]
}

/// Sorted prefix lookup plus hash lookups for one-edit errors: no full dictionary
/// edit-distance scan and no large precomputed deletion index in the extension.
public final class FrequencyLexicon: LexiconService {
    private let frequencies: [String: Int64]
    private let sortedWords: [String]
    // Immutable dictionary results are reused while typing/backspacing. Bounded
    // to avoid retaining an unbounded history of queried prefixes.
    private var matchCache: [String: [LexiconMatch]] = [:]
    private var cacheOrder: [String] = []
    public var count: Int { sortedWords.count }
    public var swipeWords: [SwipeWord] { frequencies.map { SwipeWord(word: $0.key, frequency: $0.value) } }

    public init(entries: [String: Int64]) {
        var normalized: [String: Int64] = [:]
        for (word, frequency) in entries where frequency > 0 {
            let key = normalizedWord(word)
            guard !key.isEmpty, key.count <= 48,
                  key.allSatisfy({ $0.isLetter || $0 == "'" }) else { continue }
            normalized[key] = max(normalized[key] ?? 0, frequency)
        }
        frequencies = normalized
        sortedWords = normalized.keys.sorted()
    }
    public convenience init(contentsOf url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var entries: [String: Int64] = [:]
        entries.reserveCapacity(85_000)
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let count = Int64(fields[1]), count > 0 else { continue }
            let word = String(fields[0]).replacingOccurrences(of: "\u{feff}", with: "")
            entries[word] = max(entries[word] ?? 0, count)
        }
        self.init(entries: entries)
    }
    public func completions(for prefix: String) -> [String] {
        let query = normalizedWord(prefix)
        guard !query.isEmpty, query.count <= 48 else { return [] }
        var low = 0, high = sortedWords.count
        while low < high {
            let middle = (low + high) / 2
            if sortedWords[middle] < query { low = middle + 1 } else { high = middle }
        }
        var matches: [String] = []
        var index = low
        while index < sortedWords.count && sortedWords[index].hasPrefix(query) {
            matches.append(sortedWords[index]); index += 1
        }
        return Array(matches.sorted {
            let left = frequencies[$0] ?? 0, right = frequencies[$1] ?? 0
            return left == right ? $0 < $1 : left > right
        }.prefix(24))
    }
    public func matches(for prefix: String) -> [LexiconMatch] {
        let query = normalizedWord(prefix)
        guard !query.isEmpty, query.count <= 48 else { return [] }
        if let cached = matchCache[query] { return cached }
        var results = completions(for: query).map { LexiconMatch(word: $0, frequency: frequencies[$0] ?? 1) }
        if let entry = EnglishContractions.byStripped[query] {
            // Only suggest contractions present in this lexicon (or standard I-contractions in full dictionaries).
            if frequencies[entry.word.lowercased()] != nil || frequencies.count >= 1_000 {
                let frequency = max(frequencies[entry.word.lowercased()] ?? 0, 5_000_000_000)
                results.append(LexiconMatch(word: entry.word, frequency: frequency, editCost: 0.1))
            }
        }
        // Generate bounded one-edit neighbors for unknown words, or to fill remaining
        // suggestion slots when a known word has fewer than two prefix completions.
        let isKnown = frequencies[query] != nil
        guard (!isKnown || results.count < 3), (3...24).contains(query.count),
              query.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return cache(results, for: query) }
        let neighborPenalty = isKnown ? 2.5 : 0.0
        let letters = Array(query)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz'")
        var corrections: [String: Double] = [:]
        func consider(_ variant: [Character], cost: Double) {
            let word = String(variant)
            guard word != query, !word.hasPrefix(query) else { return }
            if frequencies[word] != nil {
                corrections[word] = min(corrections[word] ?? .infinity, cost + neighborPenalty)
            }
            // A one-edit repair may itself be an unfinished prefix: worki → working.
            // Binary prefix lookup avoids scanning the dictionary. Keep short,
            // ambiguous inputs and known words on the direct path.
            guard !isKnown, (4...16).contains(query.count), word.count >= 4 else { return }
            for completion in completions(for: word) where completion.count > word.count && !completion.hasPrefix(query) {
                corrections[completion] = min(corrections[completion] ?? .infinity, cost)
            }
        }
        for index in letters.indices {
            var deleted = letters; deleted.remove(at: index); consider(deleted, cost: 1)
            if index + 1 < letters.count {
                var swapped = letters; swapped.swapAt(index, index + 1); consider(swapped, cost: 0.8)
            }
            for letter in alphabet where letter != letters[index] {
                var replaced = letters; replaced[index] = letter; consider(replaced, cost: 1)
            }
        }
        for index in 0...letters.count {
            for letter in alphabet {
                var inserted = letters; inserted.insert(letter, at: index); consider(inserted, cost: 1)
            }
        }
        results += corrections.map { LexiconMatch(word: $0.key, frequency: frequencies[$0.key] ?? 1, editCost: $0.value) }
        return cache(results, for: query)
    }
    private func cache(_ results: [LexiconMatch], for query: String) -> [LexiconMatch] {
        if matchCache.count >= 128, let oldest = cacheOrder.first {
            matchCache.removeValue(forKey: oldest); cacheOrder.removeFirst()
        }
        matchCache[query] = results; cacheOrder.append(query)
        return results
    }
}

/// The same packaged data is used by the extension and Swift package tests.
public final class BundledLexicon: LexiconService {
    private static let loaded: FrequencyLexicon = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        if let url = bundle.url(forResource: "english-frequency", withExtension: "txt"),
           let lexicon = try? FrequencyLexicon(contentsOf: url), lexicon.count > 0 { return lexicon }
        // Keep typing functional if a development build omits the resource.
        return FrequencyLexicon(entries: ["hello": 2_000, "help": 3_000, "the": 10_000])
    }()
    public var count: Int { Self.loaded.count }
    public var swipeWords: [SwipeWord] { Self.loaded.swipeWords }
    public var isFallback: Bool { count < 1_000 }
    public init() {}
    public func completions(for prefix: String) -> [String] { Self.loaded.completions(for: prefix) }
    public func matches(for prefix: String) -> [LexiconMatch] { Self.loaded.matches(for: prefix) }
}

/// Only explicitly saved words persist. Never records typed text automatically.
public final class PersonalDictionary: LexiconService {
    private let defaults: UserDefaults
    private let key = "personalWords"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var words: [String] { defaults.stringArray(forKey: key) ?? [] }
    public func contains(_ word: String) -> Bool {
        let query = normalizedWord(word)
        guard !query.isEmpty else { return false }
        return words.contains { normalizedWord($0) == query }
    }
    public func add(_ word: String) {
        guard !word.isEmpty, word.count <= 48, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) else { return }
        var saved = words
        guard !saved.contains(where: { normalizedWord($0) == normalizedWord(word) }), saved.count < 1000 else { return }
        saved.append(word)
        defaults.set(saved, forKey: key)
    }
    public func addAll(_ candidates: [String]) {
        var saved = words
        var existing = Set(saved.map(normalizedWord))
        var changed = false
        for word in candidates {
            guard saved.count < 1000 else { break }
            guard !word.isEmpty, word.count <= 48, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" }) else { continue }
            let normalized = normalizedWord(word)
            guard existing.insert(normalized).inserted else { continue }
            saved.append(word)
            changed = true
        }
        if changed { defaults.set(saved, forKey: key) }
    }
    public func remove(_ word: String) {
        defaults.set(words.filter { normalizedWord($0) != normalizedWord(word) }, forKey: key)
    }
    public func removeAll() { defaults.removeObject(forKey: key) }
    public func completions(for prefix: String) -> [String] {
        let query = normalizedWord(prefix)
        guard !query.isEmpty else { return [] }
        return words.filter { normalizedWord($0).hasPrefix(query) }
    }
    public func matches(for prefix: String) -> [LexiconMatch] {
        completions(for: prefix).map { LexiconMatch(word: $0, personal: true) }
    }
}

/// Optional local-only vocabulary seed (gitignored) applied once per version
/// without overwriting words the user later adds, edits, or hides.
public struct PersonalSeed: Codable, Equatable {
    public struct Pair: Codable, Equatable {
        public let previous: String
        public let word: String
        public let count: Int
        public init(previous: String, word: String, count: Int) {
            self.previous = previous; self.word = word; self.count = count
        }
    }
    public let version: String
    public let words: [String]
    public let pairs: [Pair]
    public init(version: String, words: [String], pairs: [Pair]) {
        self.version = version; self.words = words; self.pairs = pairs
    }
    private static let appliedVersionKey = "personalSeedVersion.v1"
    @discardableResult
    public static func applyBundledIfNeeded(dictionary: PersonalDictionary, learnedPairs: LearnedWordPairs, exclusions: SuggestionExclusions, defaults: UserDefaults = .standard, bundle: Bundle = .main) -> Bool {
        guard let url = bundle.url(forResource: "personal-seed", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let seed = try? JSONDecoder().decode(PersonalSeed.self, from: data) else { return false }
        return apply(seed, dictionary: dictionary, learnedPairs: learnedPairs, exclusions: exclusions, defaults: defaults)
    }
    @discardableResult
    public static func apply(_ seed: PersonalSeed, dictionary: PersonalDictionary, learnedPairs: LearnedWordPairs, exclusions: SuggestionExclusions, defaults: UserDefaults = .standard) -> Bool {
        guard !seed.version.isEmpty, defaults.string(forKey: appliedVersionKey) != seed.version else { return false }
        let allowedWords = seed.words.filter { !exclusions.contains($0) }
        dictionary.addAll(allowedWords)
        learnedPairs.seed(seed.pairs.map { ($0.previous, $0.word, $0.count) })
        defaults.set(seed.version, forKey: appliedVersionKey)
        return true
    }
}
