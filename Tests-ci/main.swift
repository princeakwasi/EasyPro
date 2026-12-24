import Foundation
let cases: [(String, String)] = [
  ("Genesis 4 5", "GEN 4:5"), ("Genesis 16 verse 3", "GEN 16:3"), ("Genesis 16 3", "GEN 16:3"),
  ("Genesis 4:5", "GEN 4:5"), ("Genesis four five", "GEN 4:5"), ("Genesis sixteen three", "GEN 16:3"),
  ("Genesis 4, 5", "GEN 4:5"), ("Genesis 163", "GEN 16:3"), ("John 316", "JHN 3:16"), ("John 3 16", "JHN 3:16"),
  ("Romans 828", "ROM 8:28"), ("Psalm 119105", "PSA 119:105"), ("Psalm 23", "PSA 23:1"), ("Matthew 633", "MAT 6:33"),
  ("Genesis 45", "GEN 45:1"), ("Matthew 45", "MAT 4:5"), ("romance 3 verse 5", "ROM 3:5"), ("Romance 8 28", "ROM 8:28")
]
var failed = 0
MainActor.assumeIsolated {
for (heard, want) in cases {
    let r = SpeechScriptureListener.parseSpokenReference(heard)
    let got = r.map { "\($0.bookCode) \($0.chapter):\($0.verse)" } ?? "nothing"
    if got != want { failed += 1 }
    print("CASE", got == want ? "OK  " : "FAIL", heard, "->", got)
}
}
exit(failed == 0 ? 0 : 1)
