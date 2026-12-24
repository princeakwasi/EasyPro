import Foundation
import Speech
import AVFoundation
import AudioToolbox

struct SpokenReference {
    let bookCode: String
    let bookName: String
    let chapter: Int
    let verse: Int
    // False for a reference that just happens to be mentioned in passing ("we've talked about
    // John 3:16 before") rather than actually being presented ("turn to John 3:16", or the
    // reference said on its own with nothing else around it). Computed from the words
    // immediately surrounding the match — see isPresentationCue(precedingText:) below.
    let isPresentationCue: Bool
    // True when only a chapter was said ("Psalm 23"). Shown from verse 1 in Preview,
    // and never sent to Live without the operator's click.
    var isChapterOnly: Bool = false
}

@MainActor
final class SpeechScriptureListener: ObservableObject {
    @Published var isListening = false
    @Published var lastHeardText: String = ""
    @Published var lastRecognizedReference: SpokenReference? = nil
    @Published var errorMessage: String? = nil

    // Phrase -> book code corrections taught by the operator (see SpeechCorrectionsStore).
    // Checked before the built-in aliases and fuzzy matching, since these are confirmed exact
    // transcriptions of how this congregation's speech actually comes through.
    var learnedPhrases: [String: String] = [:]

    var onReferenceRecognized: ((SpokenReference) -> Void)?
    // Fired ~0.6s after the transcript stops changing, with the full text so far — the hook
    // for contextual/phrase-based Scripture search (no explicit reference recognized), which
    // needs a settled utterance rather than a firehose of partial-result updates.
    var onUtteranceSettled: ((String) -> Void)?
    // Fired on every change to the transcript, for matching quotations as they are spoken.
    var onTranscriptChanged: ((String) -> Void)?
    private var settleWorkItem: DispatchWorkItem?

    // Ghanaian and British English first, as they suit Ghanaian speakers better than American.
    // Only a model that runs on this Mac is chosen; otherwise American English as before.
    private let recognizer: SFSpeechRecognizer? = ["en-GH", "en-GB"].lazy
        .compactMap { SFSpeechRecognizer(locale: Locale(identifier: $0)) }
        .first { $0.supportsOnDeviceRecognition }
        ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    // A fresh engine per session, so a change of input device always takes effect.
    private var audioEngine = AVAudioEngine()
    // Bumped on every teardown; callbacks from an older session are ignored.
    private var generation = 0
    private var failureCount = 0
    private var configObserver: NSObjectProtocol?

    // Which input to hear ("" = whatever the Mac is set to) and which of its channels.
    @Published var inputDeviceUID: String = UserDefaults.standard.string(forKey: "speechInputDeviceUID") ?? "" {
        didSet {
            guard oldValue != inputDeviceUID else { return }
            UserDefaults.standard.set(inputDeviceUID, forKey: "speechInputDeviceUID")
            inputChannel = 0
            restartIfWanted()
        }
    }
    @Published var inputChannel: Int = UserDefaults.standard.integer(forKey: "speechInputChannel") {
        didSet {
            guard oldValue != inputChannel else { return }
            UserDefaults.standard.set(inputChannel, forKey: "speechInputChannel")
            restartIfWanted()
        }
    }
    var wantsListening: Bool { desiredListening }
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var lastFiredReference: String? = nil
    // Whether the operator has asked to be listening — distinct from `isListening`, which
    // tracks whether audio is actually flowing right now. A recognition task can end with an
    // error mid-service (a brief silence timeout, an audio route change, a transient on-device
    // model hiccup) with no real problem to fix; when that happens while `desiredListening` is
    // still true, the engine restarts itself automatically instead of silently going quiet and
    // leaving the operator to notice "LISTENING OFF" and restart it by hand mid-sermon.
    @Published private var desiredListening = false
    private var restartWorkItem: DispatchWorkItem?

    // Book code -> every spoken form we should recognize (longest form first isn't required;
    // matching sorts by length at lookup time).
    private static let bookAliases: [(forms: [String], code: String, name: String)] = [
        (["genesis"], "GEN", "Genesis"),
        (["exodus"], "EXO", "Exodus"),
        (["leviticus"], "LEV", "Leviticus"),
        (["numbers"], "NUM", "Numbers"),
        (["deuteronomy"], "DEU", "Deuteronomy"),
        (["joshua"], "JOS", "Joshua"),
        (["judges"], "JDG", "Judges"),
        (["ruth"], "RUT", "Ruth"),
        (["1 samuel", "first samuel"], "1SA", "1 Samuel"),
        (["2 samuel", "second samuel"], "2SA", "2 Samuel"),
        (["1 kings", "first kings"], "1KI", "1 Kings"),
        (["2 kings", "second kings"], "2KI", "2 Kings"),
        (["1 chronicles", "first chronicles"], "1CH", "1 Chronicles"),
        (["2 chronicles", "second chronicles"], "2CH", "2 Chronicles"),
        (["ezra"], "EZR", "Ezra"),
        (["nehemiah"], "NEH", "Nehemiah"),
        (["esther"], "EST", "Esther"),
        (["job"], "JOB", "Job"),
        (["psalms", "psalm"], "PSA", "Psalms"),
        (["proverbs"], "PRO", "Proverbs"),
        (["ecclesiastes"], "ECC", "Ecclesiastes"),
        (["song of solomon", "song of songs"], "SNG", "Song of Solomon"),
        (["isaiah"], "ISA", "Isaiah"),
        (["jeremiah"], "JER", "Jeremiah"),
        (["lamentations"], "LAM", "Lamentations"),
        (["ezekiel"], "EZK", "Ezekiel"),
        (["daniel"], "DAN", "Daniel"),
        (["hosea"], "HOS", "Hosea"),
        (["joel"], "JOL", "Joel"),
        (["amos"], "AMO", "Amos"),
        (["obadiah"], "OBA", "Obadiah"),
        (["jonah"], "JON", "Jonah"),
        (["micah"], "MIC", "Micah"),
        (["nahum"], "NAM", "Nahum"),
        (["habakkuk"], "HAB", "Habakkuk"),
        (["zephaniah"], "ZEP", "Zephaniah"),
        (["haggai"], "HAG", "Haggai"),
        (["zechariah"], "ZEC", "Zechariah"),
        (["malachi"], "MAL", "Malachi"),
        (["matthew"], "MAT", "Matthew"),
        (["mark"], "MRK", "Mark"),
        (["luke"], "LUK", "Luke"),
        (["john"], "JHN", "John"),
        (["acts"], "ACT", "Acts"),
        (["romans"], "ROM", "Romans"),
        (["1 corinthians", "first corinthians"], "1CO", "1 Corinthians"),
        (["2 corinthians", "second corinthians"], "2CO", "2 Corinthians"),
        (["galatians"], "GAL", "Galatians"),
        (["ephesians"], "EPH", "Ephesians"),
        (["philippians"], "PHP", "Philippians"),
        (["colossians"], "COL", "Colossians"),
        (["1 thessalonians", "first thessalonians"], "1TH", "1 Thessalonians"),
        (["2 thessalonians", "second thessalonians"], "2TH", "2 Thessalonians"),
        (["1 timothy", "first timothy"], "1TI", "1 Timothy"),
        (["2 timothy", "second timothy"], "2TI", "2 Timothy"),
        (["titus"], "TIT", "Titus"),
        (["philemon"], "PHM", "Philemon"),
        (["hebrews"], "HEB", "Hebrews"),
        (["james"], "JAS", "James"),
        (["1 peter", "first peter"], "1PE", "1 Peter"),
        (["2 peter", "second peter"], "2PE", "2 Peter"),
        (["1 john", "first john"], "1JN", "1 John"),
        (["2 john", "second john"], "2JN", "2 John"),
        (["3 john", "third john"], "3JN", "3 John"),
        (["jude"], "JUD", "Jude"),
        (["revelation", "revelations"], "REV", "Revelation")
    ]

    private static let sortedAliases: [(form: String, code: String, name: String)] = {
        bookAliases.flatMap { entry in entry.forms.map { (form: $0, code: entry.code, name: entry.name) } }
            .sorted { $0.form.count > $1.form.count }
    }()

    // Lead-in phrases that mean "I'm about to present this," not just mention it in passing.
    // Checked against the words immediately around a match — see isPresentationCue below —
    // rather than the whole (potentially very long, ever-growing) transcript.
    static let intentPhrases: [String] = [
        "turn to", "turn with me to", "let's turn to", "please turn to",
        "let's read", "lets read", "let's look at", "lets look at", "look at",
        "look with me at", "reading from", "read in", "as we read in", "as we read",
        "open your bible", "open your bibles", "go to", "flip to", "let's go to"
    ]

    static func containsScriptureIntent(_ text: String) -> Bool {
        let lower = text.lowercased()
        return Self.intentPhrases.contains { lower.contains($0) }
    }

    // A reference said with nothing meaningful around it ("John 3:16", "John 3:16 says...")
    // is itself a strong presentation cue, same as an explicit lead-in phrase — so this checks
    // BOTH the phrase list and whether `precedingText` (a short window right before the match,
    // not the full transcript) is essentially empty.
    private static func isPresentationCue(precedingText: String) -> Bool {
        if containsScriptureIntent(precedingText) { return true }
        let trimmed = precedingText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
    }

    struct BookOption: Identifiable, Hashable {
        let code: String
        let name: String
        var id: String { code }
    }

    // Every book, for a "teach the correct book" picker UI.
    static let allBooks: [BookOption] = bookAliases.map { BookOption(code: $0.code, name: $0.name) }

    // All recognizable wordings, handed to the speech recognizer as vocabulary hints so it's
    // biased toward correctly transcribing Bible book names regardless of accent.
    private static let contextualVocabulary: [String] = {
        bookAliases.flatMap { $0.forms } + ["chapter", "verse", "first", "second", "third"]
    }()

    // Apple's speech recognizer doesn't reliably convert spoken numbers to digits for short,
    // context-free utterances like a Bible reference — "John 3:16" can come back as literal
    // "3 16" or as spelled-out "three sixteen" depending on the moment. Handling both keeps
    // recognition working regardless of which form a given utterance happens to transcribe as.
    private static let onesWords: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
        "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
        "eighteen": 18, "nineteen": 19
    ]
    private static let tensWords: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60,
        "seventy": 70, "eighty": 80, "ninety": 90
    ]

    private static func extractNumbers(from text: String) -> [Int] {
        let tokens = text.split(separator: " ").map(String.init)
        var results: [Int] = []
        var pendingTens: Int? = nil

        func flushTens() {
            if let tens = pendingTens { results.append(tens) }
            pendingTens = nil
        }

        var afterHundred = false
        for token in tokens {
            if token == "hundred" {
                flushTens()
                if let last = results.last, last < 10 {
                    results[results.count - 1] = last * 100
                    afterHundred = true
                }
                continue
            }
            if afterHundred {
                if token == "and" { continue }
                if let tens = tensWords[token] { results[results.count - 1] += tens; continue }
                if let ones = onesWords[token] { results[results.count - 1] += ones; afterHundred = false; continue }
                if let digits = Int(token), digits < 100, results[results.count - 1] % 100 != 0 { results.append(digits); afterHundred = false; continue }
                afterHundred = false
            }
            if let digitValue = Int(token) {
                flushTens()
                results.append(digitValue)
            } else if let tensValue = tensWords[token] {
                flushTens()
                pendingTens = tensValue
            } else if let onesValue = onesWords[token] {
                if let tens = pendingTens {
                    results.append(tens + onesValue)
                    pendingTens = nil
                } else {
                    results.append(onesValue)
                }
            } else {
                flushTens()
            }
        }
        flushTens()
        return results
    }

    // Verses in each chapter (KJV), so a run of digits is only split into a verse that exists.
    private static let verseCounts: [String: [Int]] = [
        "GEN": [31, 25, 24, 26, 32, 22, 24, 22, 29, 32, 32, 20, 18, 24, 21, 16, 27, 33, 38, 18, 34, 24, 20, 67, 34, 35, 46, 22, 35, 43, 55, 32, 20, 31, 29, 43, 36, 30, 23, 23, 57, 38, 34, 34, 28, 34, 31, 22, 33, 26],
        "EXO": [22, 25, 22, 31, 23, 30, 25, 32, 35, 29, 10, 51, 22, 31, 27, 36, 16, 27, 25, 26, 36, 31, 33, 18, 40, 37, 21, 43, 46, 38, 18, 35, 23, 35, 35, 38, 29, 31, 43, 38],
        "LEV": [17, 16, 17, 35, 19, 30, 38, 36, 24, 20, 47, 8, 59, 57, 33, 34, 16, 30, 37, 27, 24, 33, 44, 23, 55, 46, 34],
        "NUM": [54, 34, 51, 49, 31, 27, 89, 26, 23, 36, 35, 16, 33, 45, 41, 50, 13, 32, 22, 29, 35, 41, 30, 25, 18, 65, 23, 31, 40, 16, 54, 42, 56, 29, 34, 13],
        "DEU": [46, 37, 29, 49, 33, 25, 26, 20, 29, 22, 32, 32, 18, 29, 23, 22, 20, 22, 21, 20, 23, 30, 25, 22, 19, 19, 26, 68, 29, 20, 30, 52, 29, 12],
        "JOS": [18, 24, 17, 24, 15, 27, 26, 35, 27, 43, 23, 24, 33, 15, 63, 10, 18, 28, 51, 9, 45, 34, 16, 33],
        "JDG": [36, 23, 31, 24, 31, 40, 25, 35, 57, 18, 40, 15, 25, 20, 20, 31, 13, 31, 30, 48, 25],
        "RUT": [22, 23, 18, 22],
        "1SA": [28, 36, 21, 22, 12, 21, 17, 22, 27, 27, 15, 25, 23, 52, 35, 23, 58, 30, 24, 42, 15, 23, 29, 22, 44, 25, 12, 25, 11, 31, 13],
        "2SA": [27, 32, 39, 12, 25, 23, 29, 18, 13, 19, 27, 31, 39, 33, 37, 23, 29, 33, 43, 26, 22, 51, 39, 25],
        "1KI": [53, 46, 28, 34, 18, 38, 51, 66, 28, 29, 43, 33, 34, 31, 34, 34, 24, 46, 21, 43, 29, 53],
        "2KI": [18, 25, 27, 44, 27, 33, 20, 29, 37, 36, 21, 21, 25, 29, 38, 20, 41, 37, 37, 21, 26, 20, 37, 20, 30],
        "1CH": [54, 55, 24, 43, 26, 81, 40, 40, 44, 14, 47, 40, 14, 17, 29, 43, 27, 17, 19, 8, 30, 19, 32, 31, 31, 32, 34, 21, 30],
        "2CH": [17, 18, 17, 22, 14, 42, 22, 18, 31, 19, 23, 16, 22, 15, 19, 14, 19, 34, 11, 37, 20, 12, 21, 27, 28, 23, 9, 27, 36, 27, 21, 33, 25, 33, 27, 23],
        "EZR": [11, 70, 13, 24, 17, 22, 28, 36, 15, 44],
        "NEH": [11, 20, 32, 23, 19, 19, 73, 18, 38, 39, 36, 47, 31],
        "EST": [22, 23, 15, 17, 14, 14, 10, 17, 32, 3],
        "JOB": [22, 13, 26, 21, 27, 30, 21, 22, 35, 22, 20, 25, 28, 22, 35, 22, 16, 21, 29, 29, 34, 30, 17, 25, 6, 14, 23, 28, 25, 31, 40, 22, 33, 37, 16, 33, 24, 41, 30, 24, 34, 17],
        "PSA": [6, 12, 8, 8, 12, 10, 17, 9, 20, 18, 7, 8, 6, 7, 5, 11, 15, 50, 14, 9, 13, 31, 6, 10, 22, 12, 14, 9, 11, 12, 24, 11, 22, 22, 28, 12, 40, 22, 13, 17, 13, 11, 5, 26, 17, 11, 9, 14, 20, 23, 19, 9, 6, 7, 23, 13, 11, 11, 17, 12, 8, 12, 11, 10, 13, 20, 7, 35, 36, 5, 24, 20, 28, 23, 10, 12, 20, 72, 13, 19, 16, 8, 18, 12, 13, 17, 7, 18, 52, 17, 16, 15, 5, 23, 11, 13, 12, 9, 9, 5, 8, 28, 22, 35, 45, 48, 43, 13, 31, 7, 10, 10, 9, 8, 18, 19, 2, 29, 176, 7, 8, 9, 4, 8, 5, 6, 5, 6, 8, 8, 3, 18, 3, 3, 21, 26, 9, 8, 24, 13, 10, 7, 12, 15, 21, 10, 20, 14, 9, 6],
        "PRO": [33, 22, 35, 27, 23, 35, 27, 36, 18, 32, 31, 28, 25, 35, 33, 33, 28, 24, 29, 30, 31, 29, 35, 34, 28, 28, 27, 28, 27, 33, 31],
        "ECC": [18, 26, 22, 16, 20, 12, 29, 17, 18, 20, 10, 14],
        "SNG": [17, 17, 11, 16, 16, 13, 13, 14],
        "ISA": [31, 22, 26, 6, 30, 13, 25, 22, 21, 34, 16, 6, 22, 32, 9, 14, 14, 7, 25, 6, 17, 25, 18, 23, 12, 21, 13, 29, 24, 33, 9, 20, 24, 17, 10, 22, 38, 22, 8, 31, 29, 25, 28, 28, 25, 13, 15, 22, 26, 11, 23, 15, 12, 17, 13, 12, 21, 14, 21, 22, 11, 12, 19, 12, 25, 24],
        "JER": [19, 37, 25, 31, 31, 30, 34, 22, 26, 25, 23, 17, 27, 22, 21, 21, 27, 23, 15, 18, 14, 30, 40, 10, 38, 24, 22, 17, 32, 24, 40, 44, 26, 22, 19, 32, 21, 28, 18, 16, 18, 22, 13, 30, 5, 28, 7, 47, 39, 46, 64, 34],
        "LAM": [22, 22, 66, 22, 22],
        "EZK": [28, 10, 27, 17, 17, 14, 27, 18, 11, 22, 25, 28, 23, 23, 8, 63, 24, 32, 14, 49, 32, 31, 49, 27, 17, 21, 36, 26, 21, 26, 18, 32, 33, 31, 15, 38, 28, 23, 29, 49, 26, 20, 27, 31, 25, 24, 23, 35],
        "DAN": [21, 49, 30, 37, 31, 28, 28, 27, 27, 21, 45, 13],
        "HOS": [11, 23, 5, 19, 15, 11, 16, 14, 17, 15, 12, 14, 16, 9],
        "JOL": [20, 32, 21],
        "AMO": [15, 16, 15, 13, 27, 14, 17, 14, 15],
        "OBA": [21],
        "JON": [17, 10, 10, 11],
        "MIC": [16, 13, 12, 13, 15, 16, 20],
        "NAM": [15, 13, 19],
        "HAB": [17, 20, 19],
        "ZEP": [18, 15, 20],
        "HAG": [15, 23],
        "ZEC": [21, 13, 10, 14, 11, 15, 14, 23, 17, 12, 17, 14, 9, 21],
        "MAL": [14, 17, 18, 6],
        "MAT": [25, 23, 17, 25, 48, 34, 29, 34, 38, 42, 30, 50, 58, 36, 39, 28, 27, 35, 30, 34, 46, 46, 39, 51, 46, 75, 66, 20],
        "MRK": [45, 28, 35, 41, 43, 56, 37, 38, 50, 52, 33, 44, 37, 72, 47, 20],
        "LUK": [80, 52, 38, 44, 39, 49, 50, 56, 62, 42, 54, 59, 35, 35, 32, 31, 37, 43, 48, 47, 38, 71, 56, 53],
        "JHN": [51, 25, 36, 54, 47, 71, 53, 59, 41, 42, 57, 50, 38, 31, 27, 33, 26, 40, 42, 31, 25],
        "ACT": [26, 47, 26, 37, 42, 15, 60, 40, 43, 48, 30, 25, 52, 28, 41, 40, 34, 28, 41, 38, 40, 30, 35, 27, 27, 32, 44, 31],
        "ROM": [32, 29, 31, 25, 21, 23, 25, 39, 33, 21, 36, 21, 14, 23, 33, 27],
        "1CO": [31, 16, 23, 21, 13, 20, 40, 13, 27, 33, 34, 31, 13, 40, 58, 24],
        "2CO": [24, 17, 18, 18, 21, 18, 16, 24, 15, 18, 33, 21, 14],
        "GAL": [24, 21, 29, 31, 26, 18],
        "EPH": [23, 22, 21, 32, 33, 24],
        "PHP": [30, 30, 21, 23],
        "COL": [29, 23, 25, 18],
        "1TH": [10, 20, 13, 18, 28],
        "2TH": [12, 17, 18],
        "1TI": [20, 15, 16, 16, 25, 21],
        "2TI": [18, 26, 17, 22],
        "TIT": [16, 15, 15],
        "PHM": [25],
        "HEB": [14, 18, 19, 16, 14, 20, 28, 13, 28, 39, 40, 29, 25],
        "JAS": [27, 26, 18, 17, 20],
        "1PE": [25, 25, 22, 19, 14],
        "2PE": [21, 22, 18],
        "1JN": [10, 29, 24, 21, 21],
        "2JN": [13],
        "3JN": [14],
        "JUD": [25],
        "REV": [20, 29, 22, 11, 14, 17, 17, 13, 21, 11, 19, 17, 18, 20, 8, 21, 18, 24, 21, 15, 27, 21]
    ]

    // "Genesis 16 3" is often transcribed as "Genesis 163". Try the usual split first (short
    // chapter, rest is the verse), then the others, and keep only one that exists in the Bible.
    private static func splitMergedNumber(_ n: Int, code: String) -> (chapter: Int, verse: Int)? {
        let digits = String(n)
        guard digits.count >= 2, digits.count <= 6, let verses = verseCounts[code] else { return nil }
        let usual = digits.count <= 3 ? 1 : (digits.count <= 5 ? 2 : 3)
        for length in [usual] + (1..<digits.count).filter({ $0 != usual }) {
            let rest = digits.dropFirst(length)
            guard !rest.hasPrefix("0"), let chapter = Int(digits.prefix(length)), let verse = Int(rest),
                  chapter > 0, chapter <= verses.count, verse <= verses[chapter - 1] else { continue }
            return (chapter, verse)
        }
        return nil
    }

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        var previousRow = Array(0...b.count)
        for i in 1...a.count {
            var currentRow = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                currentRow[j] = min(
                    previousRow[j] + 1,
                    currentRow[j - 1] + 1,
                    previousRow[j - 1] + cost
                )
            }
            previousRow = currentRow
        }
        return previousRow[b.count]
    }

    // How many character differences still count as "close enough" for a given book name —
    // scaled to length so short names like "Ruth" don't accidentally swallow unrelated words.
    private static func fuzzyThreshold(for form: String) -> Int {
        switch form.count {
        case 0...4: return 1
        case 5...9: return 2
        default: return 3
        }
    }

    // Chapters per book, used to tell "Psalm 23" (a chapter) from "John 316" (3:16 run together).
    private static let chapterCounts: [String: Int] = [
        "GEN": 50, "EXO": 40, "LEV": 27, "NUM": 36, "DEU": 34, "JOS": 24, "JDG": 21, "RUT": 4,
        "1SA": 31, "2SA": 24, "1KI": 22, "2KI": 25, "1CH": 29, "2CH": 36, "EZR": 10, "NEH": 13,
        "EST": 10, "JOB": 42, "PSA": 150, "PRO": 31, "ECC": 12, "SNG": 8, "ISA": 66, "JER": 52,
        "LAM": 5, "EZK": 48, "DAN": 12, "HOS": 14, "JOL": 3, "AMO": 9, "OBA": 1, "JON": 4,
        "MIC": 7, "NAM": 3, "HAB": 3, "ZEP": 3, "HAG": 2, "ZEC": 14, "MAL": 4, "MAT": 28,
        "MRK": 16, "LUK": 24, "JHN": 21, "ACT": 28, "ROM": 16, "1CO": 16, "2CO": 13, "GAL": 6,
        "EPH": 6, "PHP": 4, "COL": 4, "1TH": 5, "2TH": 3, "1TI": 6, "2TI": 4, "TIT": 3,
        "PHM": 1, "HEB": 13, "JAS": 5, "1PE": 5, "2PE": 3, "1JN": 5, "2JN": 1, "3JN": 1,
        "JUD": 1, "REV": 22
    ]

    // Only the numbers that directly follow the book name count; "Psalm 23, we have 5 points"
    // must not read as 23:5.
    private static func numbersAfterMatch(_ rest: Substring, code: String) -> (chapter: Int, verse: Int, chapterOnly: Bool)? {
        let fillers: Set<String> = ["and", "from", "the"]
        var run: [String] = []
        for token in rest.split(separator: " ").map(String.init) {
            if Int(token) != nil || onesWords[token] != nil || tensWords[token] != nil || token == "hundred" {
                run.append(token)
            } else if !fillers.contains(token) {
                break
            }
        }
        let numbers = extractNumbers(from: run.joined(separator: " "))
        guard let first = numbers.first, first > 0 else { return nil }
        let chapters = chapterCounts[code] ?? 150
        if numbers.count >= 2 { return (first, numbers[1], false) }
        if chapters == 1 { return (1, first, false) }
        if first <= chapters { return (first, 1, true) }
        if let split = splitMergedNumber(first, code: code) {
            return (split.chapter, split.verse, false)
        }
        return nil
    }

    private static func normalize(_ text: String) -> String {
        var normalized = text.lowercased()
        // "Romans" is often heard as "romance".
        normalized = normalized.replacingOccurrences(of: "\\bromance\\b", with: "romans", options: .regularExpression)
        // The recognizer often writes "1st Corinthians", "one John" or "23rd Psalm".
        normalized = normalized.replacingOccurrences(of: "\\b(\\d+)(st|nd|rd|th)\\b", with: "$1", options: .regularExpression)
        for (word, digit) in [("one", "1"), ("two", "2"), ("three", "3")] {
            normalized = normalized.replacingOccurrences(of: "\\b\(word) (?=(samuel|kings|chronicles|corinthians|thessalonians|timothy|peter|john)\\b)", with: "\(digit) ", options: .regularExpression)
        }
        // Number mishearings, fixed only right after "chapter" or "verse" so ordinary speech is left alone.
        for (heard, digit) in [("won", "1"), ("to", "2"), ("too", "2"), ("for", "4"), ("fore", "4"), ("ate", "8")] {
            normalized = normalized.replacingOccurrences(of: "\\b(chapter|verse) \(heard)\\b(?=\\s*($|[.,;:!?]|verse\\b))", with: "$1 \(digit)", options: .regularExpression)
        }
        // "Genesis is the one verse 4" means "Genesis 1 verse 4".
        normalized = normalized.replacingOccurrences(of: "\\bis (the )?(?=(\\d+|one|two|three|four|five|six|seven|eight|nine|ten),? verses?\\b)", with: "", options: .regularExpression)
        // "versus" is a common mishearing of "verse" and has to be removed before it.
        for word in ["chapter", "versus", "verses", "verse"] {
            normalized = normalized.replacingOccurrences(of: word, with: " ")
        }
        for mark in [":", "-", ".", ",", ";", "!", "?"] {
            normalized = normalized.replacingOccurrences(of: mark, with: " ")
        }
        return normalized
    }

    // The words in a heard phrase that come before any number — i.e. the part that's supposed
    // to be the book name. Used both to resolve a reference and, when nothing matches, as the
    // key to remember once the operator manually teaches the correct book for this phrase.
    static func leadingPhrase(from text: String) -> String {
        var normalized = text.lowercased()
        normalized = normalized.replacingOccurrences(of: "chapter", with: " ")
        normalized = normalized.replacingOccurrences(of: "verse", with: " ")
        normalized = normalized.replacingOccurrences(of: ":", with: " ")
        normalized = normalized.replacingOccurrences(of: "-", with: " ")
        var leading: [String] = []
        for word in normalized.split(separator: " ").map(String.init) {
            if Int(word) != nil || onesWords[word] != nil || tensWords[word] != nil { break }
            leading.append(word)
        }
        return leading.joined(separator: " ")
    }

    static func parseSpokenReference(_ text: String, learnedPhrases: [String: String] = [:]) -> SpokenReference? {
        let normalized = normalize(text)

        var candidates = sortedAliases
        for (phrase, code) in learnedPhrases {
            guard let name = bookAliases.first(where: { $0.code == code })?.name else { continue }
            candidates.append((form: phrase, code: code, name: name))
        }

        // The transcript keeps growing while listening, so the LATEST reference wins. When two
        // names end at the same place ("john" inside "1 john"), the longer one wins.
        var best: (reference: SpokenReference, end: String.Index, length: Int)? = nil
        for alias in candidates where !alias.form.isEmpty {
            var searchEnd = normalized.endIndex
            while let range = normalized.range(of: alias.form, options: .backwards, range: normalized.startIndex..<searchEnd) {
                searchEnd = normalized.index(before: range.upperBound)
                let startsWord = range.lowerBound == normalized.startIndex || !normalized[normalized.index(before: range.lowerBound)].isLetter
                let endsWord = range.upperBound == normalized.endIndex || !normalized[range.upperBound].isLetter
                guard startsWord, endsWord,
                      let found = numbersAfterMatch(normalized[range.upperBound...], code: alias.code) else { continue }
                if let current = best,
                   (current.end, current.length) >= (range.upperBound, alias.form.count) { break }
                let precedingStart = normalized.index(range.lowerBound, offsetBy: -40, limitedBy: normalized.startIndex) ?? normalized.startIndex
                let preceding = String(normalized[precedingStart..<range.lowerBound])
                let reference = SpokenReference(bookCode: alias.code, bookName: alias.name, chapter: found.chapter, verse: found.verse, isPresentationCue: isPresentationCue(precedingText: preceding), isChapterOnly: found.chapterOnly)
                best = (reference, range.upperBound, alias.form.count)
                break
            }
        }
        if let best { return best.reference }

        // Fuzzy fallback for a near-miss book name, newest words first.
        let words = normalized.split(separator: " ").map(String.init)
        for windowSize in [1, 2] where words.count >= windowSize {
            for start in (0...(words.count - windowSize)).reversed() {
                let phrase = words[start..<(start + windowSize)].joined(separator: " ")
                guard phrase.count >= 3 else { continue }
                for alias in bookAliases {
                    for form in alias.forms {
                        guard levenshteinDistance(phrase, form) <= fuzzyThreshold(for: form) else { continue }
                        let afterPhrase = words[(start + windowSize)...].joined(separator: " ")
                        guard let found = numbersAfterMatch(Substring(afterPhrase), code: alias.code) else { continue }
                        // A guessed book plus one small number ("make 3") is too weak to act on.
                        if found.chapterOnly && found.chapter < 10 { continue }
                        let preceding = words[max(0, start - 6)..<start].joined(separator: " ")
                        return SpokenReference(bookCode: alias.code, bookName: alias.name, chapter: found.chapter, verse: found.verse, isPresentationCue: isPresentationCue(precedingText: preceding), isChapterOnly: found.chapterOnly)
                    }
                }
            }
        }

        return nil
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { speechStatus in
            AVCaptureDevice.requestAccess(for: .audio) { micGranted in
                DispatchQueue.main.async {
                    completion(speechStatus == .authorized && micGranted)
                }
            }
        }
    }

    func start() {
        desiredListening = true
        restartWorkItem?.cancel()
        restartWorkItem = nil
        errorMessage = nil
        failureCount = 0
        beginListening()
    }

    private func restartIfWanted() {
        guard desiredListening else { return }
        teardownAudio()
        errorMessage = nil
        scheduleRestart(after: 0.3)
    }

    private func scheduleRestart(after delay: Double) {
        restartWorkItem?.cancel()
        let restart = DispatchWorkItem { [weak self] in
            guard let self, self.desiredListening else { return }
            self.beginListening()
        }
        restartWorkItem = restart
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: restart)
    }

    private func beginListening() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognizer is unavailable right now. Retrying..."
            scheduleRestart(after: 3)
            return
        }

        var device = AudioInputs.defaultDevice()
        if !inputDeviceUID.isEmpty {
            // Never fall back to another microphone without saying so.
            guard let chosen = AudioInputs.all().first(where: { $0.uid == inputDeviceUID }) else {
                errorMessage = "The chosen audio input isn't connected. Reconnect it or pick another."
                scheduleRestart(after: 3)
                return
            }
            device = chosen
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        // .dictation biases the recognizer toward literal word-for-word transcription rather
        // than reformatting short numeric phrases (e.g. it otherwise sometimes collapses
        // "3:16" into a single run like "316" with no separator at all).
        req.taskHint = .dictation
        // Bible audio should never leave the device, and on-device recognition also sidesteps
        // the ~1 minute continuous-audio cap that Apple's server-side recognition imposes —
        // without this, a long sermon could silently stop transcribing partway through and the
        // operator would see nothing telling them why. Falls back to server-side only on an
        // older OS/language combination that genuinely has no on-device model at all.
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        // Bias the recognizer toward Bible book names (and any phrases already taught for this
        // congregation's pronunciation) so it's more likely to transcribe them accurately.
        req.contextualStrings = Self.contextualVocabulary + Array(learnedPhrases.keys)
        request = req

        audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        if !inputDeviceUID.isEmpty, var deviceID = device?.id, let unit = inputNode.audioUnit {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                errorMessage = "Couldn't switch to that audio input. Retrying..."
                scheduleRestart(after: 3)
                return
            }
        }
        // Apple's voice processing is deliberately left off: switching it on reconfigures the
        // audio devices, which stops the engine and restarts listening over and over.
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            errorMessage = "That audio input isn't delivering sound. Retrying..."
            scheduleRestart(after: 3)
            return
        }
        let channel = device?.isRoomMic == true ? 0 : inputChannel
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak req] buffer, _ in
            req?.append(singleChannelCopy(of: buffer, channel: channel) ?? buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorMessage = "Couldn't start the audio engine: \(error.localizedDescription)"
            inputNode.removeTap(onBus: 0)
            scheduleRestart(after: 3)
            return
        }

        isListening = true
        if failureCount == 0 { errorMessage = nil }
        let session = generation

        // Unplugging or reconfiguring a device stops the engine without any recognizer error.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, session == self.generation, !self.audioEngine.isRunning else { return }
                self.restartIfWanted()
            }
        }

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                guard session == self.generation else { return }
                if let result {
                    self.failureCount = 0
                    self.errorMessage = nil
                    let text = result.bestTranscription.formattedString
                    self.lastHeardText = text
                    self.onTranscriptChanged?(text)
                    if let reference = Self.parseSpokenReference(text, learnedPhrases: self.learnedPhrases) {
                        let key = "\(reference.bookCode)-\(reference.chapter)-\(reference.verse)-\(reference.isPresentationCue)"
                        if key != self.lastFiredReference {
                            self.lastFiredReference = key
                            self.lastRecognizedReference = reference
                            self.onReferenceRecognized?(reference)
                        }
                    }

                    self.settleWorkItem?.cancel()
                    let workItem = DispatchWorkItem { [weak self] in
                        guard let self, self.desiredListening else { return }
                        self.onUtteranceSettled?(text)
                    }
                    self.settleWorkItem = workItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: workItem)
                }
                if let error {
                    self.handleRecognitionError(error)
                } else if result?.isFinal == true {
                    // The task is over even though nothing failed; start the next one.
                    self.teardownAudio(keepPendingUtterance: true)
                    if self.desiredListening { self.scheduleRestart(after: 0.05) }
                }
            }
        }
    }

    // Recognition errors are usually passing ones, so listening restarts by itself. Silence is
    // normal; anything else that keeps happening is shown to the operator.
    private func handleRecognitionError(_ error: Error) {
        teardownAudio()
        guard desiredListening else { return }
        if (error as NSError).code != 1110 {   // 1110 = no speech detected
            failureCount += 1
            if failureCount >= 3 {
                errorMessage = "Listening keeps failing: \(error.localizedDescription). Check that Dictation is on in System Settings > Keyboard."
            }
        }
        // After plain silence, start again at once so the next words aren't missed.
        let silence = (error as NSError).code == 1110
        scheduleRestart(after: failureCount >= 3 ? 5 : (silence ? 0.1 : 1))
    }

    func stop() {
        desiredListening = false
        restartWorkItem?.cancel()
        restartWorkItem = nil
        errorMessage = nil
        teardownAudio()
    }

    private func teardownAudio(keepPendingUtterance: Bool = false) {
        guard isListening else { return }
        generation += 1
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        isListening = false
        lastFiredReference = nil
        if !keepPendingUtterance {
            settleWorkItem?.cancel()
            settleWorkItem = nil
        }
    }
}
