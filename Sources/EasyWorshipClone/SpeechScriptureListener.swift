import Foundation
import Speech
import AVFoundation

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
    // Fired ~1.2s after the transcript stops changing, with the full text so far — the hook
    // for contextual/phrase-based Scripture search (no explicit reference recognized), which
    // needs a settled utterance rather than a firehose of partial-result updates.
    var onUtteranceSettled: ((String) -> Void)?
    private var settleWorkItem: DispatchWorkItem?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var lastFiredReference: String? = nil
    // Whether the operator has asked to be listening — distinct from `isListening`, which
    // tracks whether audio is actually flowing right now. A recognition task can end with an
    // error mid-service (a brief silence timeout, an audio route change, a transient on-device
    // model hiccup) with no real problem to fix; when that happens while `desiredListening` is
    // still true, the engine restarts itself automatically instead of silently going quiet and
    // leaving the operator to notice "LISTENING OFF" and restart it by hand mid-sermon.
    private var desiredListening = false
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

        for token in tokens {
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

    private static func numbersAfterMatch(_ rest: Substring) -> (chapter: Int, verse: Int)? {
        let numbers = extractNumbers(from: String(rest))
        if numbers.count >= 2 { return (numbers[0], numbers[1]) }
        if numbers.count == 1, let split = splitMergedNumber(numbers[0]) { return split }
        return nil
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
        var normalized = text.lowercased()
        normalized = normalized.replacingOccurrences(of: "chapter", with: " ")
        normalized = normalized.replacingOccurrences(of: "verse", with: " ")
        normalized = normalized.replacingOccurrences(of: ":", with: " ")
        normalized = normalized.replacingOccurrences(of: "-", with: " ")

        // Confirmed corrections first (exact phrase this operator already taught us), then the
        // built-in aliases — both are exact substring matches, so longer/more-specific phrases
        // are tried first to avoid a short phrase matching inside a longer one by accident.
        var candidates = sortedAliases
        for (phrase, code) in learnedPhrases {
            guard let name = bookAliases.first(where: { $0.code == code })?.name else { continue }
            candidates.append((form: phrase, code: code, name: name))
        }
        candidates.sort { $0.form.count > $1.form.count }

        for alias in candidates {
            guard let range = normalized.range(of: alias.form) else { continue }
            if let split = numbersAfterMatch(normalized[range.upperBound...]) {
                let precedingStart = normalized.index(range.lowerBound, offsetBy: -40, limitedBy: normalized.startIndex) ?? normalized.startIndex
                let preceding = String(normalized[precedingStart..<range.lowerBound])
                return SpokenReference(bookCode: alias.code, bookName: alias.name, chapter: split.chapter, verse: split.verse, isPresentationCue: isPresentationCue(precedingText: preceding))
            }
        }

        // Fuzzy fallback: a near-miss transcription of the book name itself (different accents
        // commonly produce a one- or two-letter difference rather than a completely different
        // word), tried over 1- and 2-word windows against every book's known forms.
        let words = normalized.split(separator: " ").map(String.init)
        for windowSize in [1, 2] where words.count >= windowSize {
            for start in 0...(words.count - windowSize) {
                let phrase = words[start..<(start + windowSize)].joined(separator: " ")
                guard phrase.count >= 3 else { continue }
                for alias in bookAliases {
                    for form in alias.forms {
                        guard levenshteinDistance(phrase, form) <= fuzzyThreshold(for: form) else { continue }
                        let afterPhrase = words[(start + windowSize)...].joined(separator: " ")
                        if let split = numbersAfterMatch(Substring(afterPhrase)) {
                            let preceding = words[max(0, start - 6)..<start].joined(separator: " ")
                            return SpokenReference(bookCode: alias.code, bookName: alias.name, chapter: split.chapter, verse: split.verse, isPresentationCue: isPresentationCue(precedingText: preceding))
                        }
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
        beginListening()
    }

    private func beginListening() {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognizer is unavailable right now."
            return
        }

        errorMessage = nil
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

        let inputNode = audioEngine.inputNode
        // Apple's voice-processing I/O path — the same acoustic echo cancellation, noise
        // suppression and automatic gain control VoIP apps use — measurably helps in a church
        // room with background music, congregational singing, and PA/monitor reverberation.
        // Best-effort: some audio interfaces don't support it, and recognition still works
        // fine without it, just less robustly in heavy noise.
        try? inputNode.setVoiceProcessingEnabled(true)
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak req] buffer, _ in
            req?.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorMessage = "Couldn't start the audio engine: \(error.localizedDescription)"
            try? inputNode.setVoiceProcessingEnabled(false)
            return
        }

        isListening = true

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.lastHeardText = text
                    if let reference = Self.parseSpokenReference(text, learnedPhrases: self.learnedPhrases) {
                        let key = "\(reference.bookCode)-\(reference.chapter)-\(reference.verse)"
                        if key != self.lastFiredReference {
                            self.lastFiredReference = key
                            self.lastRecognizedReference = reference
                            self.onReferenceRecognized?(reference)
                        }
                    }

                    self.settleWorkItem?.cancel()
                    let workItem = DispatchWorkItem { [weak self] in
                        guard let self, self.isListening else { return }
                        self.onUtteranceSettled?(text)
                    }
                    self.settleWorkItem = workItem
                    // Shortened from 1.2s — still enough of a pause to avoid firing on a
                    // mid-sentence breath, but noticeably snappier for an indirect quotation
                    // like "For God so loved the world" than the old delay.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: workItem)
                }
                if error != nil {
                    self.handleRecognitionError()
                }
            }
        }
    }

    // The operator never asked to stop — a mid-session recognizer error (e.g. a silence
    // timeout, or an audio route change from a Bluetooth mic dropping) is usually transient,
    // so pick listening back up automatically rather than leaving it off until someone
    // notices and clicks Start again.
    private func handleRecognitionError() {
        teardownAudio()
        guard desiredListening else { return }
        let restart = DispatchWorkItem { [weak self] in
            guard let self, self.desiredListening else { return }
            self.beginListening()
        }
        restartWorkItem = restart
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: restart)
    }

    func stop() {
        desiredListening = false
        restartWorkItem?.cancel()
        restartWorkItem = nil
        teardownAudio()
    }

    private func teardownAudio() {
        guard isListening else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        try? audioEngine.inputNode.setVoiceProcessingEnabled(false)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        isListening = false
        lastFiredReference = nil
        settleWorkItem?.cancel()
        settleWorkItem = nil
    }
}
