import Foundation

// Finds a verse from a few of its words in a row, fast enough to run on every partial
// transcript, so a quotation is picked up while the preacher is still speaking.
struct VerseQuoteIndex: Sendable {
    private static let length = 4
    // A run of words found in more verses than this says nothing about which one is meant.
    private static let maxVerses = 5
    private var runs: [Int: [Int32]] = [:]

    init(texts: [String]) {
        for (verse, text) in texts.enumerated() {
            let words = Self.words(in: text)
            guard words.count >= Self.length else { continue }
            for start in 0...(words.count - Self.length) {
                let key = Self.key(words[start..<start + Self.length])
                var list = runs[key] ?? []
                if list.last != Int32(verse), list.count <= Self.maxVerses { list.append(Int32(verse)) }
                runs[key] = list
            }
        }
    }

    // Verse positions that match the latest words heard, best first.
    func matches(for heard: String, significant: (String) -> Int) -> [Int] {
        let words = Array(Self.words(in: String(heard.suffix(200))).suffix(14))
        guard words.count >= Self.length else { return [] }
        var score: [Int: (hits: Int, latest: Int, rarest: Int)] = [:]
        for start in 0...(words.count - Self.length) {
            let run = words[start..<start + Self.length]
            guard let verses = runs[Self.key(run)], verses.count <= Self.maxVerses,
                  significant(run.joined(separator: " ")) >= 2 else { continue }
            for verse in verses {
                let old = score[Int(verse)] ?? (0, 0, Self.maxVerses)
                score[Int(verse)] = (old.hits + 1, start, min(old.rarest, verses.count))
            }
        }
        // One run shared by several verses is too weak on its own.
        return score.filter { $0.value.hits >= 2 || $0.value.rarest <= 2 }
            .sorted {
                ($0.value.hits, $0.value.latest, -$0.value.rarest, -$0.key)
                    > ($1.value.hits, $1.value.latest, -$1.value.rarest, -$1.key)
            }
            .map { $0.key }
    }

    static func words(in text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
            .split { !$0.isLetter }
            .map(String.init)
    }

    private static func key(_ run: ArraySlice<String>) -> Int {
        var hasher = Hasher()
        for word in run { hasher.combine(word) }
        return hasher.finalize()
    }
}
