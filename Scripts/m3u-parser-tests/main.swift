import Foundation

// MARK: - The original implementation, verbatim, as the reference.
enum Reference {
    static let attrRegex = try! NSRegularExpression(pattern: #"([\w-]+)="([^"]*)""#)
    static func parseExtINF(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        if let commaIndex = line.lastIndex(of: ",") {
            let name = String(line[line.index(after: commaIndex)...]).trimmingCharacters(in: .whitespaces)
            result["name"] = name
        }
        let nsLine = line as NSString
        let matches = attrRegex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        for match in matches where match.numberOfRanges == 3 {
            let key = nsLine.substring(with: match.range(at: 1)).lowercased()
            let value = nsLine.substring(with: match.range(at: 2))
            result[key] = value
        }
        return result
    }
}

var failures = 0
var passed = 0
@MainActor func check(_ line: String, file: String = #file, at: Int = #line) {
    let a = Reference.parseExtINF(line), b = M3UAttributeScanner.parse(line)
    if a == b { passed += 1 } else {
        failures += 1
        if failures <= 10 { print("MISMATCH (line \(at)): \(line.debugDescription)\n  regex:   \(a)\n  scanner: \(b)") }
    }
}

// MARK: - Edge cases
let edges: [String] = [
    #"#EXTINF:-1 tvg-id="a" tvg-name="X",Name"#,
    #"#EXTINF:-1 TVG-ID="Up" Group-Title="G",  Trim me  "#,
    #"#EXTINF:-1 tvg-name="Has, comma" group-title="G",After, last comma"#,
    #"#EXTINF:-1 tvg-id="" tvg-logo="",N"#,
    #"#EXTINF:-1 a="1" a="2",dup"#,
    #"#EXTINF:-1 tvg-name="unterminated,Name"#,
    #"#EXTINF:-1 junk tvg-id="z" more=nothing x="y",N"#,
    #"#EXTINF:-1,Only name"#,
    #"#EXTINF:-1 tvg-id="a"tvg-name="b",N"#,
    #"#EXTINF:-1 =" x="1" -="d" _k="u",N"#,
    "#EXTINF:-1 tvg-id=\"a\"\t tvg-name=\"b\",\t Tabbed\t",
    #"#EXTINF:-1 name="override",Comma Name"#,
    "", ",", ",,", #"=""#, #"a=""#, #"a="""#, #"a="b"#,
    // non-ASCII: names, values, keys, padding, combining marks after the comma
    #"#EXTINF:-1 tvg-name="Café Français" group-title="Ünï",Café"#,
    #"#EXTINF:-1 grøup-title="Ünï" tvg-id="x",N"#,
    "#EXTINF:-1 tvg-id=\"x\",\u{00A0}Padded\u{00A0}",
    "#EXTINF:-1 tvg-id=\"x\",\u{0301}Combining after comma",
    "#EXTINF:-1 tvg-id=\"x\",é, final \u{0301}",
    #"#EXTINF:-1 😀="x" ok="y",N"#,
    #"#EXTINF:-1 abc😀="x" ok="y",N"#,
    #"#EXTINF:-1 😀abc="x" ok="y",N"#,
    #"#EXTINF:-1 日本語="x" tvg-id="y",名前"#,
    #"#EXTINF:-1 tvg-name="日本語, 名前" group-title="ニュース",ニュース"#,
    #"#EXTINF:-1 ×="x" y="z",N"#,
    #"#EXTINF:-1 tvg-id="a" ٣="3" tvg-name="b",N"#,
]
for e in edges { check(e) }

// MARK: - Randomized corpus (deterministic seed)
struct Rng: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
}
var rng = Rng(s: 0x9E3779B97F4A7C15)
let pieces = ["tvg-id", "tvg-name", "TVG-Logo", "group-title", "tvg-chno", "radio", "a", "_k", "-", "x1", "é", "ø", "日本", "😀", "×", "٣",
              "=", "=\"", "\"", ",", ", ", " ", "  ", "\t", "\u{00A0}", "\u{0301}", "value", "Some Title", "http://x/y.png", "1.2", "#EXTINF:-1", "\u{200B}"]
let fuzzCount = 300_000
for _ in 0..<fuzzCount {
    var s = ""
    for _ in 0..<Int.random(in: 1...14, using: &rng) { s += pieces[Int.random(in: 0..<pieces.count, using: &rng)] }
    check(s)
}
print("\(passed) checks passed (\(edges.count) edge cases + \(fuzzCount) random lines), \(failures) failed")

// MARK: - Timing (opt-in)
func fixtureLines(live: Int, vod: Int, series: Int) -> [String] {
    let groups = ["News", "Sports", "Movies", "Kids", "Music", "Documentary", "Local", "PPV", "Entertainment", "Adult-Free"]
    var out: [String] = []; out.reserveCapacity(live + vod + series)
    for i in 0..<live { out.append("#EXTINF:-1 tvg-id=\"ch\(i).us\" tvg-name=\"Channel \(i) HD\" tvg-logo=\"http://logos.example.com/logo/\(i).png\" tvg-chno=\"\(i + 1)\" group-title=\"\(groups[i % 10])\",Channel \(i) HD") }
    for i in 0..<vod { out.append("#EXTINF:-1 tvg-id=\"\" tvg-name=\"Movie Title Number \(i) (2024)\" tvg-logo=\"http://image.example.com/t/p/w600_and_h900_bestv2/poster\(i).jpg\" group-title=\"VOD | \(groups[i % 10])\",Movie Title Number \(i) (2024)") }
    for i in 0..<series { out.append("#EXTINF:-1 tvg-id=\"\" tvg-name=\"Show \(i) S01 E\(i % 24)\" tvg-logo=\"http://image.example.com/t/p/w600_and_h900_bestv2/show\(i).jpg\" group-title=\"SERIES | \(groups[i % 10])\",Show \(i) S01 E\(i % 24)") }
    return out
}
func medianMs(_ f: () -> Void, runs: Int = 5) -> Double {
    f()
    var t: [Double] = []
    for _ in 0..<runs { let d = ContinuousClock().measure(f); t.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }
    return t.sorted()[runs / 2]
}
if CommandLine.arguments.contains("--bench") {
    for (label, l, v, s) in [("plain 5,000 channels", 5_000, 0, 0), ("Xtream panel, 292,000 rows", 53_000, 194_000, 45_000)] {
        let lines = fixtureLines(live: l, vod: v, series: s)
        let old = medianMs { for ln in lines { _ = Reference.parseExtINF(ln) } }
        let new = medianMs { for ln in lines { _ = M3UAttributeScanner.parse(ln) } }
        print(String(format: "BENCH %@: regex %.0f ms -> scanner %.0f ms (%.0f%% less)", label, old, new, 100 * (1 - new / old)))
    }
}
if failures > 0 { exit(1) }
print("ALL TESTS PASSED")
