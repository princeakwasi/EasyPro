import Foundation
let data = try! Data(contentsOf: URL(fileURLWithPath: "Sources/EasyWorshipClone/Resources/kjv.json"))
let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
let verses = root["verses"] as! [[String: Any]]
let start = Date()
let index = VerseQuoteIndex(texts: verses.map { $0["text"] as! String })
print("CASE built in", Date().timeIntervalSince(start), "s")
let stop: Set<String> = ["the","and","that","for","with","you","his","him","her","they","them","this","was","are","but","not","all","have","shall","unto","from","said"]
let significant = { (s: String) in s.split(separator: " ").filter { $0.count >= 3 && !stop.contains(String($0)) }.count }
let cases: [(String, String)] = [
  ("God so loved the world", "JHN 3:16"),
  ("and you know brothers for God so loved the", "JHN 3:16"),
  ("the Lord is my shepherd I shall not want", "PSA 23:1"),
  ("I can do all things through Christ", "PHP 4:13"),
  ("seek ye first the kingdom of God", "MAT 6:33"),
  ("trust in the Lord with all thine heart", "PRO 3:5"),
  ("in the beginning God created the heaven", "GEN 1:1"),
  ("faith is the substance of things hoped for", "HEB 11:1"),
  ("all things work together for good", "ROM 8:28"),
  ("good morning church how are you all doing today", "none"),
  ("i want you to turn to your neighbour and say", "none"),
  ("we thank God for what he has done in our lives this year", "none")
]
var failed = 0
for (heard, want) in cases {
    let t = Date()
    let got = index.matches(for: heard, significant: significant).first.map { i in
        "\(verses[i]["bookId"]!) \(verses[i]["chapter"]!):\(verses[i]["verse"]!)" } ?? "none"
    if got != want { failed += 1 }
    print("CASE", got == want ? "OK  " : "FAIL", heard, "->", got, String(format: "%.4f", Date().timeIntervalSince(t)))
}
print("CASE failed", failed)
