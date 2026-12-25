import Foundation

struct BibleTranslation: Identifiable, Codable, Hashable, Sendable {
    var id: String { identifier }
    let identifier: String
    let name: String
    let language: String
    let languageCode: String
    let license: String
}

struct BibleBook: Codable, Hashable, Sendable {
    let id: String
    let name: String
}

struct BibleVerseRecord: Codable, Hashable, Sendable, Identifiable {
    var id: String { "\(bookId)-\(chapter)-\(verse)" }
    let book: String
    let bookId: String
    let chapter: Int
    let verse: Int
    let text: String
}

struct DownloadedBible: Codable {
    let translation: BibleTranslation
    let books: [BibleBook]
    let verses: [BibleVerseRecord]
}

private struct TranslationCatalogResponse: Codable {
    let translations: [BibleTranslation]
}

private struct BooksResponse: Codable {
    let books: [BibleBook]
}

private struct ChapterEntry: Codable {
    let chapter: Int
}

private struct ChaptersResponse: Codable {
    let chapters: [ChapterEntry]
}

private struct VerseEntry: Codable {
    let chapter: Int
    let verse: Int
    let text: String
}

private struct ChapterVersesResponse: Codable {
    let verses: [VerseEntry]
}

private let bibleJSONDecoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
}()

// Curated list of Ghanaian-language translations from eBible.org, all explicitly marked
// "redist" (cleared for redistribution) in eBible's own catalog, under CC BY-SA or eBible's
// standard free-redistribution terms. Identifiers are prefixed "ebible-" to route them to the
// VPL downloader below instead of bible-api.com.
let ghanaianEBibleCatalog: [BibleTranslation] = [
    BibleTranslation(identifier: "ebible-twi", name: "Akuapem Twi Bible", language: "Akuapem Twi", languageCode: "twi", license: "CC BY-SA 4.0 — Biblica, Inc. (via eBible.org)"),
    BibleTranslation(identifier: "ebible-twiasante", name: "Asante Twi Bible", language: "Asante Twi", languageCode: "aka", license: "CC BY-SA 4.0 — Biblica, Inc. (via eBible.org)"),
    BibleTranslation(identifier: "ebible-ewe", name: "Éwé Bible", language: "Éwé", languageCode: "ewe", license: "CC BY-SA 4.0 — Biblica, Inc. (via eBible.org)"),
    BibleTranslation(identifier: "ebible-bim", name: "Bimoba Bible", language: "Bimoba", languageCode: "bim", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-cko", name: "Anufo (Chokosi) New Testament", language: "Anufo", languageCode: "cko", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-bwu", name: "Buli New Testament", language: "Buli", languageCode: "bwu", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-any", name: "Anyin New Testament", language: "Anyin", languageCode: "any", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-bib", name: "Bisa New Testament", language: "Bisa", languageCode: "bib", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-bov", name: "Tuwuli New Testament", language: "Tuwuli", languageCode: "bov", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-kma", name: "Konni New Testament", language: "Konni", languageCode: "kma", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-lip", name: "Sekpele New Testament", language: "Sekpele", languageCode: "lip", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-naw", name: "Nawuri New Testament", language: "Nawuri", languageCode: "naw", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-ncuNT", name: "Chumburung New Testament", language: "Chumburung", languageCode: "ncu", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-nkoNT", name: "Nkonya New Testament", language: "Nkonya", languageCode: "nko", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-ntr", name: "Delo New Testament", language: "Delo", languageCode: "ntr", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-sig", name: "Paasaal New Testament", language: "Paasaal", languageCode: "sig", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-sil", name: "Sisaala-Tumulung New Testament", language: "Sisaala-Tumulung", languageCode: "sil", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-snw", name: "Selee New Testament", language: "Selee", languageCode: "snw", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-akp", name: "Siwu New Testament", language: "Siwu", languageCode: "akp", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-acd", name: "Gikyode New Testament", language: "Gikyode", languageCode: "acd", license: "Free redistribution — eBible.org"),
    BibleTranslation(identifier: "ebible-xon", name: "Konkomba New Testament", language: "Konkomba", languageCode: "xon", license: "Free redistribution — eBible.org")
]

// Standard 3-letter book codes used in eBible.org's VPL export format, in canonical order,
// mapped to full English book names for display.
private let vplBookNames: [(code: String, name: String)] = [
    ("GEN", "Genesis"), ("EXO", "Exodus"), ("LEV", "Leviticus"), ("NUM", "Numbers"), ("DEU", "Deuteronomy"),
    ("JOS", "Joshua"), ("JDG", "Judges"), ("RUT", "Ruth"), ("1SA", "1 Samuel"), ("2SA", "2 Samuel"),
    ("1KI", "1 Kings"), ("2KI", "2 Kings"), ("1CH", "1 Chronicles"), ("2CH", "2 Chronicles"),
    ("EZR", "Ezra"), ("NEH", "Nehemiah"), ("EST", "Esther"), ("JOB", "Job"), ("PSA", "Psalms"),
    ("PRO", "Proverbs"), ("ECC", "Ecclesiastes"), ("SNG", "Song of Solomon"), ("ISA", "Isaiah"),
    ("JER", "Jeremiah"), ("LAM", "Lamentations"), ("EZK", "Ezekiel"), ("DAN", "Daniel"), ("HOS", "Hosea"),
    ("JOL", "Joel"), ("AMO", "Amos"), ("OBA", "Obadiah"), ("JON", "Jonah"), ("MIC", "Micah"),
    ("NAM", "Nahum"), ("HAB", "Habakkuk"), ("ZEP", "Zephaniah"), ("HAG", "Haggai"), ("ZEC", "Zechariah"),
    ("MAL", "Malachi"), ("MAT", "Matthew"), ("MRK", "Mark"), ("LUK", "Luke"), ("JHN", "John"),
    ("ACT", "Acts"), ("ROM", "Romans"), ("1CO", "1 Corinthians"), ("2CO", "2 Corinthians"),
    ("GAL", "Galatians"), ("EPH", "Ephesians"), ("PHP", "Philippians"), ("COL", "Colossians"),
    ("1TH", "1 Thessalonians"), ("2TH", "2 Thessalonians"), ("1TI", "1 Timothy"), ("2TI", "2 Timothy"),
    ("TIT", "Titus"), ("PHM", "Philemon"), ("HEB", "Hebrews"), ("JAS", "James"), ("1PE", "1 Peter"),
    ("2PE", "2 Peter"), ("1JN", "1 John"), ("2JN", "2 John"), ("3JN", "3 John"), ("JUD", "Jude"),
    ("REV", "Revelation")
]

// eBible.org spells some book codes differently from the ones the app (and voice detection) uses.
private let vplCodeAliases: [String: String] = [
    "SOL": "SNG", "EZE": "EZK", "JOE": "JOL", "NAH": "NAM", "MAR": "MRK", "JOH": "JHN",
    "PHI": "PHP", "JAM": "JAS", "1JO": "1JN", "2JO": "2JN", "3JO": "3JN"
]
private let vplBookNameLookup: [String: String] = Dictionary(uniqueKeysWithValues: vplBookNames.map { ($0.code, $0.name) })
private let vplBookOrderLookup: [String: Int] = Dictionary(uniqueKeysWithValues: vplBookNames.enumerated().map { ($1.code, $0) })

private func extractZipSync(zipURL: URL, to destination: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = ["-o", zipURL.path, "-d", destination.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "EBibleDownload", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "unzip failed"])
    }
}

private func fetchJSON(_ url: URL, maxRetries: Int = 6) async throws -> Data {
    var lastError: Error = URLError(.unknown)
    for attempt in 0..<maxRetries {
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            let looksLikeJSON = data.first == UInt8(ascii: "{") || data.first == UInt8(ascii: "[")
            if let http = response as? HTTPURLResponse, http.statusCode == 200, looksLikeJSON {
                return data
            }
            lastError = URLError(.badServerResponse)
        } catch {
            lastError = error
        }
        let delaySeconds = min(0.4 * pow(2.0, Double(attempt)), 6.0)
        try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
    }
    throw lastError
}

@MainActor
final class BibleLibrary: ObservableObject {
    @Published var availableTranslations: [BibleTranslation] = []
    @Published var installed: [String: DownloadedBible] = [:]
    @Published var downloadProgress: [String: (completed: Int, total: Int)] = [:]
    @Published var downloadingIDs: Set<String> = []
    @Published var isLoadingCatalog = false
    @Published var catalogError: String? = nil

    // The church's chosen default translation per language (languageCode -> translation
    // identifier) — what the AI Scripture Assistant uses so it never has to guess which of
    // several installed translations in the same language (e.g. Akuapem vs. Asante Twi) to
    // show. Manually browsing/selecting a translation in the Scriptures tab is untouched by
    // this; it only drives the automatic voice-detection path.
    @Published var languageDefaults: [String: String] = [:]

    // Every language with at least one installed translation, for a "default Bible per
    // language" settings UI.
    var installedLanguages: [(code: String, name: String)] {
        var seen: [String: String] = [:]
        for bible in installed.values {
            seen[bible.translation.languageCode] = bible.translation.language
        }
        return seen.map { (code: $0.key, name: $0.value) }.sorted { $0.name < $1.name }
    }

    func installedTranslations(forLanguageCode code: String) -> [BibleTranslation] {
        installed.values.map(\.translation).filter { $0.languageCode == code }.sorted { $0.name < $1.name }
    }

    // The saved default if it's still installed, else whichever translation for that language
    // happens to be installed first — so the AI always has something to fall back to rather
    // than silently doing nothing just because the church hasn't opened Bible Settings yet.
    func defaultTranslationID(forLanguageCode code: String) -> String? {
        if let saved = languageDefaults[code], installed[saved] != nil {
            return saved
        }
        return installed.values.first { $0.translation.languageCode == code }?.translation.identifier
    }

    func setDefault(translationID: String, forLanguageCode code: String) {
        languageDefaults[code] = translationID
        saveLanguageDefaults()
    }

    private var languageDefaultsFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EasyWorshipClone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("bibleLanguageDefaults.json")
    }

    func loadLanguageDefaults() {
        guard let data = try? Data(contentsOf: languageDefaultsFileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        languageDefaults = decoded
    }

    private func saveLanguageDefaults() {
        guard let data = try? JSONEncoder().encode(languageDefaults) else { return }
        try? data.write(to: languageDefaultsFileURL, options: .atomic)
    }

    private let baseURL = URL(string: "https://bible-api.com")!
    private let bundledIdentifiers: Set<String> = ["kjv", "ga2020-private", "niv2011-private", "nkjv1982-private"]

    func isBundled(_ identifier: String) -> Bool {
        bundledIdentifiers.contains(identifier)
    }

    private var storageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EasyWorshipClone/Bibles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileURL(for identifier: String) -> URL {
        storageDirectory.appendingPathComponent("\(identifier).json")
    }

    func loadInstalledFromDisk() {
        if let files = try? FileManager.default.contentsOfDirectory(at: storageDirectory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let bible = try? bibleJSONDecoder.decode(DownloadedBible.self, from: data) else { continue }
                // Also repairs Bibles downloaded before the book codes were translated.
                installed[bible.translation.identifier] = standardisingBookCodes(bible)
            }
        }

        for identifier in bundledIdentifiers where installed[identifier] == nil {
            guard let url = bundledResourceURL(forResource: identifier, withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let bible = try? bibleJSONDecoder.decode(DownloadedBible.self, from: data) else { continue }
            installed[identifier] = bible
        }
    }

    private func standardisingBookCodes(_ bible: DownloadedBible) -> DownloadedBible {
        guard bible.translation.identifier.hasPrefix("ebible-"),
              bible.books.contains(where: { vplCodeAliases[$0.id] != nil }) else { return bible }
        let books = bible.books.map { book -> BibleBook in
            guard let code = vplCodeAliases[book.id] else { return book }
            return BibleBook(id: code, name: vplBookNameLookup[code] ?? code)
        }
        let verses = bible.verses.map { verse -> BibleVerseRecord in
            guard let code = vplCodeAliases[verse.bookId] else { return verse }
            return BibleVerseRecord(book: vplBookNameLookup[code] ?? code, bookId: code, chapter: verse.chapter, verse: verse.verse, text: verse.text)
        }
        let order = { (id: String) in vplBookOrderLookup[id] ?? 999 }
        return DownloadedBible(
            translation: bible.translation,
            books: books.sorted { order($0.id) < order($1.id) },
            verses: verses.sorted { (order($0.bookId), $0.chapter, $0.verse) < (order($1.bookId), $1.chapter, $1.verse) }
        )
    }

    // Akuapem and Asante Twi are fetched once, so they're there without visiting the Bible list.
    func installTwiBibles() async {
        for translation in ghanaianEBibleCatalog
        where ["ebible-twi", "ebible-twiasante"].contains(translation.identifier) && installed[translation.identifier] == nil {
            await download(translation)
        }
    }

    // SwiftPM's generated Bundle.module accessor looks for the resource bundle at
    // Bundle.main.bundleURL (the packaged .app's own top level, sitting beside Contents/) and
    // otherwise falls back to a path hardcoded to wherever the package was originally built —
    // neither works for a distributed .app, and merely *accessing* Bundle.module crashes the
    // whole app outright (via fatalError) if its lookup fails, with no way to catch that. This
    // checks the actual, codesign-correct location directly instead: Contents/Resources/, which
    // is where the resource bundle is packaged for real distribution.
    private func bundledResourceURL(forResource name: String, withExtension ext: String) -> URL? {
        let bundleName = "EasyWorshipClone_EasyWorshipClone.bundle"
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent(bundleName),
            Bundle.main.bundleURL.appendingPathComponent(bundleName)
        ]
        for case let candidate? in candidates {
            guard let bundle = Bundle(url: candidate) else { continue }
            if let url = bundle.url(forResource: name, withExtension: ext) {
                return url
            }
        }
        return nil
    }

    func loadCatalog() async {
        isLoadingCatalog = true
        catalogError = nil
        defer { isLoadingCatalog = false }
        do {
            let url = baseURL.appendingPathComponent("data")
            let data = try await fetchJSON(url)
            let decoded = try bibleJSONDecoder.decode(TranslationCatalogResponse.self, from: data)
            availableTranslations = (decoded.translations + ghanaianEBibleCatalog).sorted { $0.language < $1.language }
        } catch {
            // The main catalog fetch failed, but the curated Ghanaian list doesn't depend on it.
            availableTranslations = ghanaianEBibleCatalog.sorted { $0.language < $1.language }
        }
    }

    func download(_ translation: BibleTranslation) async {
        guard !downloadingIDs.contains(translation.identifier) else { return }

        if translation.identifier.hasPrefix("ebible-") {
            await downloadEBible(translation)
            return
        }

        downloadingIDs.insert(translation.identifier)
        downloadProgress[translation.identifier] = (0, 0)
        defer {
            downloadingIDs.remove(translation.identifier)
            downloadProgress[translation.identifier] = nil
        }

        do {
            let booksURL = baseURL.appendingPathComponent("data/\(translation.identifier)")
            let booksData = try await fetchJSON(booksURL)
            let booksResponse = try bibleJSONDecoder.decode(BooksResponse.self, from: booksData)

            var chapterTargets: [(book: BibleBook, chapter: Int)] = []
            for book in booksResponse.books {
                let chURL = baseURL.appendingPathComponent("data/\(translation.identifier)/\(book.id)")
                let chData = try await fetchJSON(chURL)
                let chResponse = try bibleJSONDecoder.decode(ChaptersResponse.self, from: chData)
                for entry in chResponse.chapters {
                    chapterTargets.append((book: book, chapter: entry.chapter))
                }
            }

            downloadProgress[translation.identifier] = (0, chapterTargets.count)

            let identifier = translation.identifier
            let base = baseURL
            var allVerses: [BibleVerseRecord] = []
            allVerses.reserveCapacity(chapterTargets.count * 25)

            try await withThrowingTaskGroup(of: [BibleVerseRecord].self) { group in
                var iterator = chapterTargets.makeIterator()
                let maxConcurrent = 4

                func addNext() {
                    guard let target = iterator.next() else { return }
                    group.addTask { [base, identifier] in
                        let url = base.appendingPathComponent("data/\(identifier)/\(target.book.id)/\(target.chapter)")
                        let data = try await fetchJSON(url)
                        let response = try bibleJSONDecoder.decode(ChapterVersesResponse.self, from: data)
                        return response.verses.map {
                            BibleVerseRecord(
                                book: target.book.name,
                                bookId: target.book.id,
                                chapter: $0.chapter,
                                verse: $0.verse,
                                text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                        }
                    }
                }

                for _ in 0..<maxConcurrent { addNext() }

                var completed = 0
                while let verses = try await group.next() {
                    allVerses.append(contentsOf: verses)
                    completed += 1
                    downloadProgress[translation.identifier] = (completed, chapterTargets.count)
                    addNext()
                }
            }

            let bookOrder = Dictionary(uniqueKeysWithValues: booksResponse.books.enumerated().map { ($1.id, $0) })
            allVerses.sort { a, b in
                let orderA = bookOrder[a.bookId] ?? 0
                let orderB = bookOrder[b.bookId] ?? 0
                if orderA != orderB { return orderA < orderB }
                if a.chapter != b.chapter { return a.chapter < b.chapter }
                return a.verse < b.verse
            }

            let downloaded = DownloadedBible(translation: translation, books: booksResponse.books, verses: allVerses)
            let encoded = try JSONEncoder().encode(downloaded)
            try encoded.write(to: fileURL(for: translation.identifier), options: .atomic)
            installed[translation.identifier] = downloaded
        } catch {
            // Leave the translation not-installed; the UI's Download button reappears so the user can retry.
        }
    }

    private func downloadEBible(_ translation: BibleTranslation) async {
        let identifier = translation.identifier
        downloadingIDs.insert(identifier)
        downloadProgress[identifier] = (0, 0)
        defer {
            downloadingIDs.remove(identifier)
            downloadProgress[identifier] = nil
        }

        let ebibleID = String(identifier.dropFirst("ebible-".count))

        do {
            let zipURL = URL(string: "https://ebible.org/Scriptures/\(ebibleID)_vpl.zip")!
            let (data, response) = try await URLSession.shared.data(from: zipURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count > 100 else {
                throw URLError(.badServerResponse)
            }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let zipFile = tempDir.appendingPathComponent("bible.zip")
            try data.write(to: zipFile)

            let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
            try await Task.detached(priority: .utility) {
                try extractZipSync(zipURL: zipFile, to: extractDir)
            }.value

            let textFile = extractDir.appendingPathComponent("\(ebibleID)_vpl.txt")
            guard let content = try? String(contentsOf: textFile, encoding: .utf8) else {
                throw NSError(domain: "EBibleDownload", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not read extracted text file"])
            }

            var verses: [BibleVerseRecord] = []
            var seenBookCodes: [String] = []
            var seenBookSet = Set<String>()

            for line in content.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3 else { continue }
                let code = vplCodeAliases[String(parts[0])] ?? String(parts[0])
                let ref = parts[1]
                let text = String(parts[2])

                let refParts = ref.split(separator: ":", maxSplits: 1)
                guard refParts.count == 2,
                      let chapter = Int(refParts[0]),
                      let verse = Int(refParts[1].prefix(while: { $0.isNumber })) else { continue }

                if !seenBookSet.contains(code) {
                    seenBookSet.insert(code)
                    seenBookCodes.append(code)
                }

                verses.append(BibleVerseRecord(
                    book: vplBookNameLookup[code] ?? code,
                    bookId: code,
                    chapter: chapter,
                    verse: verse,
                    text: text.trimmingCharacters(in: .whitespaces)
                ))
            }

            guard !verses.isEmpty else {
                throw NSError(domain: "EBibleDownload", code: 2, userInfo: [NSLocalizedDescriptionKey: "No verses parsed"])
            }

            let orderedBookCodes = seenBookCodes.sorted { (vplBookOrderLookup[$0] ?? 999) < (vplBookOrderLookup[$1] ?? 999) }
            let books = orderedBookCodes.map { BibleBook(id: $0, name: vplBookNameLookup[$0] ?? $0) }

            verses.sort { a, b in
                let orderA = vplBookOrderLookup[a.bookId] ?? 999
                let orderB = vplBookOrderLookup[b.bookId] ?? 999
                if orderA != orderB { return orderA < orderB }
                if a.chapter != b.chapter { return a.chapter < b.chapter }
                return a.verse < b.verse
            }

            let downloaded = DownloadedBible(translation: translation, books: books, verses: verses)
            let encoded = try JSONEncoder().encode(downloaded)
            try encoded.write(to: fileURL(for: identifier), options: .atomic)
            installed[identifier] = downloaded
        } catch {
            // Leave the translation not-installed; the UI's Download button reappears so the user can retry.
        }
    }

    func delete(_ translation: BibleTranslation) {
        installed[translation.identifier] = nil
        try? FileManager.default.removeItem(at: fileURL(for: translation.identifier))
    }
}
