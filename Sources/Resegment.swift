import Foundation

// Turns Azure transcripts into one-sentence-per-entry subtitles (ported from Tuner's transcript.js / text.js).
// The service cuts by pauses, often mid-sentence: re-split by punctuation, then time each sentence from its words.

struct SpokenWord {
    var text: String
    var offsetMs: Double
    var durationMs: Double
}

struct Phrase {
    var text: String
    var isJapanese: Bool
    var offsetMs: Double?
    var durationMs: Double?
    var words: [SpokenWord]
}

struct Transcript {
    var phrases: [Phrase]
    var durationMs: Double?
}

struct TimedSentence: Equatable {
    var text: String
    var startMs: Double
    var endMs: Double
}

enum TranscriptParser {
    static func parse(_ data: Data) -> Transcript? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        let phrases: [Phrase] = (json["phrases"] as? [[String: Any]] ?? []).map { p in
            let words: [SpokenWord] = (p["words"] as? [[String: Any]] ?? []).compactMap { w in
                guard let text = w["text"] as? String, let o = num(w["offsetMilliseconds"]),
                      let d = num(w["durationMilliseconds"]) else { return nil }
                return SpokenWord(text: text, offsetMs: o, durationMs: d)
            }
            let locale = (p["locale"] as? String ?? "").lowercased()
            return Phrase(text: p["text"] as? String ?? "",
                          isJapanese: locale.hasPrefix("ja"),
                          offsetMs: num(p["offsetMilliseconds"]),
                          durationMs: num(p["durationMilliseconds"]),
                          words: words)
        }
        return Transcript(phrases: phrases, durationMs: num(json["durationMilliseconds"]))
    }
}

enum Resegmenter {
    /// Margin added to each side of a sentence: word timings are tighter than pause boundaries and clip speech.
    static let padMs = 120.0

    // Half-width '.' only ends a sentence before whitespace or end of line, so "3.5" and "U.S.A" stay whole.
    private static let terminators = try! NSRegularExpression(pattern: "([。．！？!?…]+|\\.(?=\\s|$))")

    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        text.enumerateLines { line, _ in
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let ns = t as NSString
            var cut = 0
            for m in terminators.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                let end = m.range.location + m.range.length
                let piece = ns.substring(with: NSRange(location: cut, length: end - cut))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { out.append(piece) }
                cut = end
            }
            let tail = ns.substring(from: cut).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { out.append(tail) }
        }
        return out
    }

    private struct TimelineWord {
        var offsetMs: Double
        var durationMs: Double
        var start: Int
        var end: Int
    }

    static func sentences(from transcript: Transcript) -> [TimedSentence] {
        let precise = resegment(transcript.phrases, totalMs: transcript.durationMs)
        return precise.isEmpty ? fromPhrases(transcript.phrases) : precise
    }

    static func fromPhrases(_ phrases: [Phrase]) -> [TimedSentence] {
        phrases.compactMap { p in
            let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let o = p.offsetMs, let d = p.durationMs else { return nil }
            return TimedSentence(text: text, startMs: o, endMs: o + d)
        }
    }

    static func resegment(_ phrases: [Phrase], totalMs: Double?) -> [TimedSentence] {
        // Join all words into one text, recording each word's character range, so a punctuation split maps straight back to timings.
        var text: [Unicode.Scalar] = []
        var words: [TimelineWord] = []
        func needsSpace() -> Bool {
            guard let last = text.last else { return false }
            return !last.properties.isWhitespace
        }
        var previousJapanese = false
        for phrase in phrases {
            // Phrases are joined with a space (an English '.' needs whitespace after it to end a sentence); Japanese-to-Japanese joins directly unless the previous ends in '.'
            if needsSpace(), !(previousJapanese && phrase.isJapanese && text.last != ".") { text.append(" ") }
            previousJapanese = phrase.isJapanese
            for word in phrase.words where !word.text.isEmpty {
                if !phrase.isJapanese && needsSpace() { text.append(" ") }
                let start = text.count
                text.append(contentsOf: word.text.unicodeScalars)
                words.append(TimelineWord(offsetMs: word.offsetMs, durationMs: word.durationMs,
                                          start: start, end: text.count))
            }
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: text)
        let full = String(view)
        guard !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !words.isEmpty else { return [] }

        var result: [TimedSentence] = []
        var cursor = 0
        for sentence in sentences(full) {
            let needle = Array(sentence.unicodeScalars)
            guard let start = find(needle, in: text, from: cursor) else { continue }
            let end = start + needle.count
            cursor = end
            for (ps, pe) in pieces(start: start, end: end, text: text, words: words) {
                var pv = String.UnicodeScalarView()
                pv.append(contentsOf: text[ps..<pe])
                let pieceText = String(pv).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pieceText.isEmpty else { continue }
                let idx = words.indices.filter { words[$0].start < pe && words[$0].end > ps }
                guard let firstI = idx.first, let lastI = idx.last else { continue }
                let first = words[firstI], last = words[lastI]
                let prev = firstI > 0 ? words[firstI - 1] : nil
                let next = lastI < words.count - 1 ? words[lastI + 1] : nil
                let (s, e) = padBounds(
                    startMs: first.offsetMs, endMs: last.offsetMs + last.durationMs,
                    prevEndMs: prev.map { $0.offsetMs + $0.durationMs },
                    nextStartMs: next?.offsetMs, totalMs: totalMs)
                result.append(TimedSentence(text: pieceText, startMs: s, endMs: e))
            }
        }
        return result
    }

    static let longLength = 28
    static let minPiece = 12
    static let minTail = 6
    static let pauseMs = 450.0
    private static let commas: Set<Unicode.Scalar> = ["、", "，", ",", "､"]

    private static func isJapaneseScalar(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xFF66...0xFF9F: return true
        default: return false
        }
    }

    private static func pieces(start: Int, end: Int, text: [Unicode.Scalar], words: [TimelineWord]) -> [(Int, Int)] {
        let whole = [(start, end)]
        guard end - start > longLength else { return whole }
        let jp = text[start..<end].filter(isJapaneseScalar).count
        guard jp * 2 >= end - start else { return whole }

        var cuts = Set<Int>()
        for p in (start + 1)..<end where commas.contains(text[p - 1]) { cuts.insert(p) }
        if words.count > 1 {
            for i in 0..<(words.count - 1) {
                let a = words[i], b = words[i + 1]
                guard a.end > start, a.end < end else { continue }
                if b.offsetMs - (a.offsetMs + a.durationMs) >= pauseMs { cuts.insert(a.end) }
            }
        }
        var out: [(Int, Int)] = []
        var cur = start
        for c in cuts.sorted() where c - cur >= minPiece && end - c >= minTail {
            out.append((cur, c))
            cur = c
        }
        out.append((cur, end))
        return out
    }

    /// Pad each side by up to padMs, capped at half the silence to the neighbouring word, so adjacent sentences meet but never overlap.
    static func padBounds(startMs: Double, endMs: Double, prevEndMs: Double?, nextStartMs: Double?,
                          totalMs: Double?) -> (Double, Double) {
        let leftGap = prevEndMs.map { max(0, startMs - $0) } ?? .infinity
        let rightGap = nextStartMs.map { max(0, $0 - endMs) } ?? .infinity
        let s = max(0, startMs - min(padMs, leftGap / 2))
        var e = endMs + min(padMs, rightGap / 2)
        if let total = totalMs { e = min(total, e) }
        return (s, max(s, e))
    }

    private static func find(_ needle: [Unicode.Scalar], in hay: [Unicode.Scalar], from: Int) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }
}

enum SRTWriter {
    static func srt(_ sentences: [TimedSentence]) -> String {
        sentences.enumerated().map { i, s in
            "\(i + 1)\n\(stamp(s.startMs)) --> \(stamp(max(s.endMs, s.startMs + 100)))\n\(s.text)\n"
        }.joined(separator: "\n")
    }

    static func stamp(_ ms: Double) -> String {
        let total = Int(max(0, ms).rounded())
        return String(format: "%02d:%02d:%02d,%03d", total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, total % 1000)
    }

    static func save(_ srt: String, besideAudioNamed audio: String, in dir: URL) throws -> String {
        let base = (audio as NSString).deletingPathExtension
        var name = "\(base).srt"
        var n = 1
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(base)-\(n).srt"
            n += 1
        }
        try srt.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        return name
    }
}
