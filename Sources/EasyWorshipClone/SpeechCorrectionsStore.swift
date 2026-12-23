import Foundation

// Apple's Speech framework doesn't expose any way to retrain or fine-tune its model through
// public APIs, so there's no way to make the recognizer itself "learn" a local accent. What
// this does instead: whenever an operator corrects a missed book-name match, it remembers the
// exact phrase Apple's engine produced for that pronunciation and maps it straight to the
// right book from then on — so the app gets better at this specific congregation's speech
// the more it's corrected, without ever needing to touch Apple's model.
@MainActor
final class SpeechCorrectionsStore: ObservableObject {
    @Published private(set) var phraseToBookCode: [String: String] = [:]

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("EasyWorshipClone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("speechCorrections.json")
    }

    init() {
        load()
    }

    func learn(phrase: String, bookCode: String) {
        let key = phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        phraseToBookCode[key] = bookCode
        save()
    }

    func forget(phrase: String) {
        phraseToBookCode.removeValue(forKey: phrase.lowercased())
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        phraseToBookCode = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(phraseToBookCode) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
