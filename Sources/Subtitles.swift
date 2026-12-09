import Foundation

struct Cue: Identifiable, Equatable {
    let id: Int
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

enum SubtitleParser {
    static func parse(_ raw: String, ext: String) -> [Cue] {
        let text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        switch ext.lowercased() {
        case "lrc": return parseLRC(text)
        default: return parseSRT(text)
        }
    }

    // MARK: SRT

    private static func parseSRT(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let blocks = text.components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timeIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIdx].components(separatedBy: "-->")
            guard parts.count == 2,
                  let s = srtTime(parts[0]), let e = srtTime(parts[1]) else { continue }
            let body = lines[(timeIdx + 1)...].joined(separator: "\n")
            if body.isEmpty { continue }
            cues.append(Cue(id: cues.count, start: s, end: e, text: body))
        }
        return cues
    }

    private static func srtTime(_ s: String) -> TimeInterval? {
        let t = s.trimmingCharacters(in: .whitespaces)
            .split(separator: " ").first.map(String.init) ?? ""
        let norm = t.replacingOccurrences(of: ",", with: ".")
        let p = norm.split(separator: ":").map(String.init)
        guard p.count == 3, let h = Double(p[0]), let m = Double(p[1]), let sec = Double(p[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }

    // MARK: LRC

    private static func parseLRC(_ text: String) -> [Cue] {
        var items: [(TimeInterval, String)] = []
        for line in text.split(separator: "\n") {
            var rest = Substring(line)
            var times: [TimeInterval] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                rest = rest[rest.index(after: close)...]
                let p = tag.split(separator: ":")
                if p.count == 2, let m = Double(p[0]), let s = Double(p[1]) {
                    times.append(m * 60 + s)
                }
            }
            let body = rest.trimmingCharacters(in: .whitespaces)
            guard !times.isEmpty, !body.isEmpty else { continue }
            for t in times { items.append((t, body)) }
        }
        items.sort { $0.0 < $1.0 }
        var cues: [Cue] = []
        for (i, item) in items.enumerated() {
            let end = i + 1 < items.count ? items[i + 1].0 : item.0 + 5
            cues.append(Cue(id: i, start: item.0, end: end, text: item.1))
        }
        return cues
    }
}
