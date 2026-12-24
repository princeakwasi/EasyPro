import Foundation
let data = try! Data(contentsOf: URL(fileURLWithPath: "Sources/EasyWorshipClone/Resources/kjv.json"))
let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
var last: [String: [Int: Int]] = [:]
for v in root["verses"] as! [[String: Any]] {
    let b = v["bookId"] as! String, c = v["chapter"] as! Int, n = v["verse"] as! Int
    last[b, default: [:]][c] = max(last[b]?[c] ?? 0, n)
}
MainActor.assumeIsolated {
    var total = 0, bad: [String] = []
    for book in SpeechScriptureListener.allBooks {
        guard let chapters = last[book.code] else { bad.append("NO DATA \(book.code)"); continue }
        for (c, max) in chapters.sorted(by: { $0.key < $1.key }) {
            var names = [book.name]
            if book.code == "ROM" { names.append("romance") }
            for name in names {
                for v in Set([1, min(5, max), max]) {
                    for heard in ["\(name) \(c) verse \(v)", "\(name) chapter \(c) verse \(v)", "\(name) \(c):\(v)", "\(name) \(c) \(v)"] {
                        total += 1
                        let r = SpeechScriptureListener.parseSpokenReference(heard)
                        if r?.bookCode != book.code || r?.chapter != c || r?.verse != v {
                            bad.append("\(heard) -> \(r.map { "\($0.bookCode) \($0.chapter):\($0.verse)" } ?? "nothing")")
                        }
                    }
                }
            }
        }
    }
    print("SWEEP books=\(SpeechScriptureListener.allBooks.count) total=\(total) failed=\(bad.count)")
    for b in bad.prefix(60) { print("SWEEP", b) }
}
