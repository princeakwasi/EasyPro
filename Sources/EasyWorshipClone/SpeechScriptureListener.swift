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
    private var settleWorkItem: DispatchWorkItem?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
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

    // When speech-to-text collapses a chapter:verse into one run of digits with no separator
    // at all (e.g. "3:16" transcribed as "316", no colon and no space), split it into the two
    // most plausible parts. There's no way to be 100% certain from digits alone (e.g. "316"
    // could theoretically be chapter 31 verse 6), so this picks the split matching the most
    // common real-world shape: a short chapter number followed by whatever's left for the verse.
    private static func splitMergedNumber(_ n: Int) -> (chapter: Int, verse: Int)? {
        let digits = String(n)
        let chapterLength: Int
        switch digits.count {
        case 2: chapterLength = 1
        case 3: chapterLength = 1
        case 4: chapterLength = 2
        case 5: chapterLength = 2
        case 6: chapterLength = 3
        default: return nil
        }
        guard let chapter = Int(digits.prefix(chapterLength)), let verse = Int(digits.suffix(digits.count - chapterLength)) else {
            return nil
        }
        guard chapter > 0, verse > 0 else { return nil }
        return (chapter, verse)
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
        if let split = splitMergedNumber(first), split.chapter <= chapters {
            return (split.chapter, split.verse, false)
        }
        return nil
    }

    private static func normalize(_ text: String) -> String {
        var normalized = text.lowercased()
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
