import Foundation

/// Future UI sampling can supply normalized key-plane coordinates and elapsed seconds.
public struct SwipeSample {
    public let x: Double
    public let y: Double
    public let time: TimeInterval
    public init(x: Double, y: Double, time: TimeInterval) { self.x = x; self.y = y; self.time = time }
}
public protocol SwipeDecoding {
    func decode(samples: [SwipeSample], precedingText: String) -> [String]
}
/// No-op decoder retained for integrations that disable swipe input.
public struct DisabledSwipeDecoder: SwipeDecoding {
    public init() {}
    public func decode(samples: [SwipeSample], precedingText: String) -> [String] { [] }
}


public struct SwipeKey {
    public let letter: String
    public let x: Double
    public let y: Double
    public init(letter: String, x: Double, y: Double) { self.letter = letter; self.x = x; self.y = y }
}
public struct SwipeWord {
    public let word: String
    public let frequency: Int64
    public init(word: String, frequency: Int64) { self.word = word; self.frequency = frequency }
}

/// Shape matching on a serial background queue. Uses actual visible key centers,
/// endpoint pruning, cached spatial resampling, and banded dynamic time warping.
public final class LocalSwipeDecoder {
    private struct Point: Equatable { let x: Double; let y: Double }
    private struct IndexedWord {
        let word: String
        let letters: [UInt8] // collapsed consecutive duplicates, 0..<26
        let freqBonus: Double
    }
    private struct CachedShape {
        let shape: [Point]
        let length: Double
        let start: Point
        let end: Point
    }

    // 26*26 flat bucket array indexed by start*26 + end for zero-allocation lookup.
    private let buckets: [[IndexedWord]]
    private var cachedLayoutKey: [Point] = []
    private var shapeCache: [String: CachedShape] = [:]

    public init(words: [SwipeWord]) {
        var grid = Array(repeating: [IndexedWord](), count: 26 * 26)
        func addEntry(display: String, pathWord: String, frequency: Int64) {
            let bytes = Array(pathWord.utf8)
            guard (2...20).contains(bytes.count), bytes.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return }
            var collapsed: [UInt8] = []
            collapsed.reserveCapacity(bytes.count)
            for b in bytes {
                let idx = b - 97
                if collapsed.last != idx { collapsed.append(idx) }
            }
            guard collapsed.count >= 2 else { return }
            let bucket = Int(collapsed.first!) * 26 + Int(collapsed.last!)
            let freqBonus = log10(Double(max(1, frequency))) * 0.035
            grid[bucket].append(IndexedWord(word: display, letters: collapsed, freqBonus: freqBonus))
        }
        var seenContractions = Set<String>()
        for item in words {
            if item.word.contains("'") {
                let stripped = item.word.replacingOccurrences(of: "'", with: "")
                if let curated = EnglishContractions.byStripped[stripped],
                   seenContractions.insert(curated.word.lowercased()).inserted {
                    addEntry(display: curated.word, pathWord: stripped, frequency: max(item.frequency, curated.swipeFrequency))
                }
            } else {
                addEntry(display: item.word, pathWord: item.word, frequency: item.frequency)
            }
        }
        if words.count >= 1_000 {
            for (stripped, curated) in EnglishContractions.byStripped where seenContractions.insert(curated.word.lowercased()).inserted {
                addEntry(display: curated.word, pathWord: stripped, frequency: curated.swipeFrequency)
            }
        }
        // Keep buckets sorted by frequency so common words are scored first and
        // huge buckets stay bounded without sacrificing real vocabulary.
        for i in 0..<grid.count {
            grid[i].sort { $0.freqBonus > $1.freqBonus }
            if grid[i].count > 160 { grid[i].removeSubrange(160...) }
        }
        buckets = grid
    }

    @inline(__always)
    private func distance(_ a: Point, _ b: Point) -> Double { hypot(a.x - b.x, a.y - b.y) }

    private func length(_ points: [Point]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<points.count { total += distance(points[i - 1], points[i]) }
        return total
    }

    private func resample(_ points: [Point], count: Int = 24) -> [Point] {
        guard let first = points.first, let last = points.last else { return [] }
        let total = length(points)
        guard total > 0.001 else { return Array(repeating: first, count: count) }
        var output: [Point] = []
        output.reserveCapacity(count)
        output.append(first)
        var segment = 1, traversed = 0.0
        let denom = Double(count - 1)
        for index in 1..<(count - 1) {
            let target = total * Double(index) / denom
            while segment < points.count - 1 {
                let segLen = distance(points[segment - 1], points[segment])
                if traversed + segLen >= target { break }
                traversed += segLen
                segment += 1
            }
            let a = points[segment - 1], b = points[segment]
            let segLen = distance(a, b)
            let fraction = segLen > 0.001 ? min(1, max(0, (target - traversed) / segLen)) : 0
            output.append(Point(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction))
        }
        output.append(last)
        return output
    }

    private func warpedDistance(_ a: [Point], _ b: [Point]) -> Double {
        let n = a.count, m = b.count
        var previous = Array(repeating: Double.infinity, count: m + 1)
        var current = Array(repeating: Double.infinity, count: m + 1)
        previous[0] = 0
        let band = 6
        for i in 1...n {
            for j in 0...m { current[j] = .infinity }
            let lo = max(1, i - band)
            let hi = min(m, i + band)
            let ai = a[i - 1]
            for j in lo...hi {
                let cost = distance(ai, b[j - 1])
                let diag = previous[j - 1]
                let up = previous[j] + 0.04
                let left = current[j - 1] + 0.04
                current[j] = cost + min(diag, min(up, left))
            }
            swap(&previous, &current)
        }
        return previous[m] / Double(n)
    }

    private func cachedTemplate(for word: String, letters: [UInt8], centers: [Point]) -> CachedShape {
        if let existing = shapeCache[word] { return existing }
        var template: [Point] = []
        template.reserveCapacity(letters.count)
        for idx in letters {
            let pt = centers[Int(idx)]
            if let last = template.last, distance(last, pt) <= 0.001 { continue }
            template.append(pt)
        }
        let shape = resample(template)
        let entry = CachedShape(shape: shape, length: length(template), start: template.first!, end: template.last!)
        if shapeCache.count < 16_000 { shapeCache[word] = entry }
        return entry
    }

    public func decode(samples: [SwipeSample], keys: [SwipeKey], preferred: [String] = [], personal: [String] = []) -> [String] {
        guard (2...256).contains(samples.count), keys.count == 26,
              samples.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.time.isFinite }),
              keys.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return [] }

        var centers = Array(repeating: Point(x: .nan, y: .nan), count: 26)
        var validLetters = 0
        for key in keys {
            guard key.letter.utf8.count == 1, let b = key.letter.utf8.first, b >= 97 && b <= 122 else { return [] }
            let idx = Int(b - 97)
            if centers[idx].x.isNaN { validLetters += 1 }
            centers[idx] = Point(x: key.x, y: key.y)
        }
        guard validLetters == 26 else { return [] }

        if cachedLayoutKey != centers {
            cachedLayoutKey = centers
            shapeCache.removeAll(keepingCapacity: true)
        }

        let observed = samples.map { Point(x: $0.x, y: $0.y) }
        let pathLength = length(observed)
        guard pathLength >= 0.7, samples.last!.time - samples.first!.time <= 8,
              zip(samples, samples.dropFirst()).allSatisfy({ $0.time <= $1.time }) else { return [] }

        // Tolerate sloppy start/end touches (up to 4 nearest keys within 1.65 key-widths).
        func endpoints(_ point: Point) -> [Int] {
            var ranked: [(Int, Double)] = []
            ranked.reserveCapacity(26)
            for idx in 0..<26 {
                let d = distance(point, centers[idx])
                if d <= 1.65 { ranked.append((idx, d)) }
            }
            ranked.sort { $0.1 < $1.1 }
            return Array(ranked.prefix(4).map(\.0))
        }

        let starts = endpoints(observed.first!)
        let ends = endpoints(observed.last!)
        guard !starts.isEmpty, !ends.isEmpty else { return [] }

        let startSet = Set(starts)
        let endSet = Set(ends)
        let path = resample(observed)
        let preferredRanks = Dictionary(uniqueKeysWithValues: preferred.enumerated().map { (normalizedWord($0.element), $0.offset) })

        var scored: [(word: String, rough: Double, shape: [Point], bonus: Double)] = []
        scored.reserveCapacity(256)
        var seen = Set<String>()

        func evaluate(_ entry: IndexedWord) {
            guard seen.insert(entry.word).inserted else { return }
            let cached = cachedTemplate(for: entry.word, letters: entry.letters, centers: centers)
            let shape = cached.shape
            var spatialSum = 0.0
            for i in 0..<path.count { spatialSum += distance(path[i], shape[i]) }
            let spatial = spatialSum / Double(path.count)
            let endpoint = (distance(observed.first!, cached.start) + distance(observed.last!, cached.end)) * 0.34
            let lengthPenalty = abs(log((pathLength + 0.5) / (cached.length + 0.5))) * 0.13
            var bonus = entry.freqBonus
            if let rank = preferredRanks[normalizedWord(entry.word)] {
                bonus += rank < 3 ? 0.18 : 0.10
            }
            scored.append((entry.word, spatial + endpoint + lengthPenalty, shape, bonus))
        }

        // Personal words get a strong frequency prior so saved vocabulary wins on swipe.
        for raw in personal {
            let norm = normalizedWord(raw)
            let bytes = Array(norm.utf8)
            guard (2...20).contains(bytes.count), bytes.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { continue }
            var collapsed: [UInt8] = []
            for b in bytes {
                let idx = b - 97
                if collapsed.last != idx { collapsed.append(idx) }
            }
            guard collapsed.count >= 2, startSet.contains(Int(collapsed.first!)), endSet.contains(Int(collapsed.last!)) else { continue }
            evaluate(IndexedWord(word: norm, letters: collapsed, freqBonus: log10(50_000_000.0) * 0.035))
        }

        for s in starts {
            let row = s * 26
            for e in ends {
                for entry in buckets[row + e] { evaluate(entry) }
            }
        }

        guard !scored.isEmpty else { return [] }
        scored.sort { $0.rough - $0.bonus < $1.rough - $1.bonus }

        let finalists = scored.prefix(50).map { item in
            (word: item.word, geometry: 0.35 * item.rough + 0.65 * warpedDistance(path, item.shape), bonus: item.bonus)
        }.sorted {
            let a = $0.geometry - $0.bonus, b = $1.geometry - $1.bonus
            return a == b ? $0.word < $1.word : a < b
        }

        guard let best = finalists.first, best.geometry < 1.95 else { return [] }
        if finalists.count >= 3 { return Array(finalists.prefix(3).map(\.word)) }

        // Backfill remaining slots from slightly wider start/end neighbors so a clear
        // pick still offers 3 swipe alternatives when the tight buckets had < 3 words.
        var results = finalists.map(\.word)
        let extraStarts = Array(
            (0..<26).map { ($0, distance(observed.first!, centers[$0])) }
                .filter { $0.1 <= 2.25 }.sorted { $0.1 < $1.1 }.prefix(6).map(\.0)
        )
        let extraEnds = Array(
            (0..<26).map { ($0, distance(observed.last!, centers[$0])) }
                .filter { $0.1 <= 2.25 }.sorted { $0.1 < $1.1 }.prefix(6).map(\.0)
        )
        let beforeCount = scored.count
        for s in extraStarts {
            let row = s * 26
            for e in extraEnds {
                for entry in buckets[row + e] { evaluate(entry) }
            }
        }
        if scored.count > beforeCount {
            let extras = scored[beforeCount...].sorted { $0.rough - $0.bonus < $1.rough - $1.bonus }.prefix(30).map { item in
                (word: item.word, geometry: 0.35 * item.rough + 0.65 * warpedDistance(path, item.shape), bonus: item.bonus)
            }.sorted {
                let a = $0.geometry - $0.bonus, b = $1.geometry - $1.bonus
                return a == b ? $0.word < $1.word : a < b
            }
            for item in extras where !results.contains(item.word) {
                results.append(item.word)
                if results.count == 3 { break }
            }
        }
        return results
    }
}
