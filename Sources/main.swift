// 词幕 Cimu — shows synced Apple Music lyrics in the macOS menu bar.
// (Bundle id, settings domain and status item name stay "lyricsbar" so existing settings,
// the Automation permission and the menu bar position carry over from the old name.)
// Fixed, user-set width; long lines scroll in step with the singing.

import Cocoa
import CryptoKit
import ServiceManagement

// MARK: - Settings

/// How one lyric line replaces the previous one.
enum TransitionEffect: String, CaseIterable {
    case none, fade, slideUp, slideDown, scale, typewriter, shatter

    var title: String {
        switch self {
        case .none: return "无"
        case .fade: return "淡入淡出"
        case .slideUp: return "上滑"
        case .slideDown: return "下滑"
        case .scale: return "缩放"
        case .typewriter: return "打字机"
        case .shatter: return "雪花"
        }
    }
}

/// Karaoke-style progress through the current line.
enum KaraokeStyle: String, CaseIterable {
    case off, highlight, reveal

    var title: String {
        switch self {
        case .off: return "关闭"
        case .highlight: return "逐字高亮"
        case .reveal: return "逐字浮现"
        }
    }
}

/// The step in which the karaoke progress advances.
enum KaraokeUnit: String, CaseIterable {
    case char, word, phrase

    var title: String {
        switch self {
        case .char: return "字"
        case .word: return "词"
        case .phrase: return "短语"
        }
    }
}

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard
    static let transitionSpeeds: [(title: String, seconds: Double)] = [("快", 0.15), ("中", 0.25), ("慢", 0.4)]

    private init() {
        d.register(defaults: [
            "width": 180.0,
            "fontSize": 14.0,         // 0 = system menu bar font size (13)
            "showTranslation": false,
            "showCredits": false,
            "centered": true,
            "transition": TransitionEffect.slideUp.rawValue,
            "transitionSpeed": 0.25,
            "karaoke": KaraokeStyle.highlight.rawValue,
            "karaokeUnit": KaraokeUnit.char.rawValue,
        ])
    }

    var transition: TransitionEffect {
        get { TransitionEffect(rawValue: d.string(forKey: "transition") ?? "") ?? .slideUp }
        set { d.set(newValue.rawValue, forKey: "transition") }
    }
    /// Seconds a line transition takes.
    var transitionSpeed: Double {
        get { min(1, max(0.05, d.double(forKey: "transitionSpeed"))) }
        set { d.set(newValue, forKey: "transitionSpeed") }
    }
    var karaoke: KaraokeStyle {
        get { KaraokeStyle(rawValue: d.string(forKey: "karaoke") ?? "") ?? .highlight }
        set { d.set(newValue.rawValue, forKey: "karaoke") }
    }
    var karaokeUnit: KaraokeUnit {
        get { KaraokeUnit(rawValue: d.string(forKey: "karaokeUnit") ?? "") ?? .char }
        set { d.set(newValue.rawValue, forKey: "karaokeUnit") }
    }

    var width: CGFloat {
        get { CGFloat(d.double(forKey: "width")) }
        set { d.set(Double(newValue), forKey: "width") }
    }
    var fontSize: CGFloat {
        get { CGFloat(d.double(forKey: "fontSize")) }
        set { d.set(Double(newValue), forKey: "fontSize") }
    }
    var showTranslation: Bool {
        get { d.bool(forKey: "showTranslation") }
        set { d.set(newValue, forKey: "showTranslation") }
    }
    var showCredits: Bool {
        get { d.bool(forKey: "showCredits") }
        set { d.set(newValue, forKey: "showCredits") }
    }
    var centered: Bool {
        get { d.bool(forKey: "centered") }
        set { d.set(newValue, forKey: "centered") }
    }

    /// Per-song timing offset in seconds. Positive = lyrics appear earlier.
    func offset(for key: String) -> Double {
        (d.dictionary(forKey: "offsets")?[key] as? Double) ?? 0
    }
    func setOffset(_ v: Double, for key: String) {
        var dict = d.dictionary(forKey: "offsets") ?? [:]
        if abs(v) < 0.001 { dict.removeValue(forKey: key) } else { dict[key] = v }
        d.set(dict, forKey: "offsets")
    }
}

// MARK: - Apple Music bridge

struct TrackInfo: Equatable {
    let key: String
    let title: String
    let artist: String
    let album: String
    let duration: Double
}

enum PlayerSnapshot {
    case notRunning
    case stopped
    case denied
    case active(track: TrackInfo, playing: Bool, position: Double, sampledAt: CFTimeInterval)
}

final class MusicBridge {
    private let queue = DispatchQueue(label: "cimu.music")
    private var script: NSAppleScript?
    private var busy = false

    private let source = """
    tell application "Music"
        try
            set ps to player state
            if ps is stopped then return {"stopped"}
            set isPlaying to (ps is playing)
            set pos to player position
            set t to current track
            return {"track", isPlaying, pos, name of t, artist of t, album of t, duration of t, persistent ID of t}
        on error errMsg number errNum
            return {"error", errNum}
        end try
    end tell
    """

    static var isMusicRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            .contains { !$0.isTerminated }
    }

    func poll(_ completion: @escaping (PlayerSnapshot) -> Void) {
        // Never send Apple Events when Music isn't running: that would launch it.
        guard MusicBridge.isMusicRunning else { completion(.notRunning); return }
        if busy { return }
        busy = true
        queue.async {
            if self.script == nil {
                let s = NSAppleScript(source: self.source)
                s?.compileAndReturnError(nil)
                self.script = s
            }
            var err: NSDictionary?
            let t0 = CACurrentMediaTime()
            let desc = self.script?.executeAndReturnError(&err)
            let t1 = CACurrentMediaTime()
            let snap = MusicBridge.parse(desc: desc, error: err, sampledAt: (t0 + t1) / 2)
            DispatchQueue.main.async {
                self.busy = false
                completion(snap)
            }
        }
    }

    private static func parse(desc: NSAppleEventDescriptor?, error: NSDictionary?, sampledAt: CFTimeInterval) -> PlayerSnapshot {
        if let error {
            let code = (error[NSAppleScript.errorNumber] as? Int) ?? 0
            return (code == -1743 || code == -1744) ? .denied : .stopped
        }
        guard let desc, desc.numberOfItems >= 1, let kind = desc.atIndex(1)?.stringValue else { return .stopped }
        if kind == "error" {
            let code = Int(desc.atIndex(2)?.int32Value ?? 0)
            return (code == -1743 || code == -1744) ? .denied : .stopped
        }
        guard kind == "track", desc.numberOfItems >= 8 else { return .stopped }
        let playing = desc.atIndex(2)?.booleanValue ?? false
        let pos = desc.atIndex(3)?.doubleValue ?? 0
        let title = desc.atIndex(4)?.stringValue ?? ""
        let artist = desc.atIndex(5)?.stringValue ?? ""
        let album = desc.atIndex(6)?.stringValue ?? ""
        let duration = desc.atIndex(7)?.doubleValue ?? 0
        let pid = desc.atIndex(8)?.stringValue ?? ""
        let key = pid.isEmpty ? "\(title)|\(artist)" : pid
        let track = TrackInfo(key: key, title: title, artist: artist, album: album, duration: duration)
        return .active(track: track, playing: playing, position: pos, sampledAt: sampledAt)
    }
}

// MARK: - LRC parsing

/// Real timing of a word: when the singing reaches `offset` (UTF-16) in the line text and,
/// when the source says so (Kugou KRC), when that word is done.
struct WordTime: Equatable {
    let offset: Int
    let time: Double
    var end: Double? = nil
}

struct LyricLine {
    let time: Double
    let text: String
    var translation: String?
    var words: [WordTime] = []   // real word timing (enhanced LRC / LRCLIB lyricsfile); empty = estimate
    var end: Double? = nil       // when the singing of this line ends, if the source says so
}

enum LRC {
    struct Entry {
        let time: Double
        let text: String
        var words: [WordTime] = []
        var end: Double? = nil
    }

    private static let timeTag = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
    private static let wordTag = try! NSRegularExpression(pattern: #"<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>"#)
    private static let offsetTag = try! NSRegularExpression(pattern: #"^\[offset:\s*([+-]?\d+)\s*\]"#, options: [.caseInsensitive])
    private static let creditPattern = try! NSRegularExpression(
        pattern: #"^\s*[^:：]{1,16}?\s*[:：]"#)
    private static let creditWords = ["作词", "作曲", "编曲", "制作", "词", "詞", "曲", "混音", "录音", "錄音", "和声", "和聲",
                                      "监制", "監製", "製作", "編曲", "母带", "主唱", "演唱", "原唱",
                                      "Lyrics", "Composed", "Produced", "Arranged", "Vocal", "Singer",
                                      "吉他", "贝斯", "鼓", "弦乐", "OP", "SP", "出品", "发行", "企划", "统筹",
                                      "Lyricist", "Composer", "Arranger", "Producer", "Written", "Mixing", "Mastering"]

    private static func seconds(_ m: NSTextCheckingResult, in ns: NSString) -> Double {
        let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
        let ss = Double(ns.substring(with: m.range(at: 2))) ?? 0
        var frac = 0.0
        if m.range(at: 3).location != NSNotFound {
            let f = ns.substring(with: m.range(at: 3))
            frac = (Double(f) ?? 0) / pow(10, Double(f.count))
        }
        return mm * 60 + ss + frac
    }

    static func parse(_ s: String) -> [Entry] {
        var out: [Entry] = []
        var globalOffset = 0.0
        for raw in s.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let ns = line as NSString
            if let m = offsetTag.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                globalOffset = (Double(ns.substring(with: m.range(at: 1))) ?? 0) / 1000
                continue
            }
            var times: [Double] = []
            var pos = 0
            while pos < ns.length,
                  let m = timeTag.firstMatch(in: line, options: .anchored, range: NSRange(location: pos, length: ns.length - pos)) {
                times.append(seconds(m, in: ns))
                pos = m.range.location + m.range.length
            }
            guard !times.isEmpty else { continue }
            let (text, words, end) = parseWordTags(ns.substring(from: pos))
            for t in times {
                // Word tags are absolute; a line reused at several times shifts with it.
                let shift = t - times[0] - globalOffset
                out.append(Entry(time: max(0, t - globalOffset), text: text,
                                 words: words.map { WordTime(offset: $0.offset, time: max(0, $0.time + shift)) },
                                 end: end.map { max(0, $0 + shift) }))
            }
        }
        // Stable sort by time.
        return out.enumerated().sorted { a, b in
            a.element.time == b.element.time ? a.offset < b.offset : a.element.time < b.element.time
        }.map { $0.element }
    }

    /// Enhanced LRC: "<00:12.34>word <00:12.80>word2 <00:13.50>". Returns the plain text,
    /// word start offsets (only if at least two words are timed) and a trailing end tag.
    static func parseWordTags(_ body: String) -> (text: String, words: [WordTime], end: Double?) {
        let ns = body as NSString
        let matches = wordTag.matches(in: body, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (body.trimmingCharacters(in: .whitespaces), [], nil) }
        var text = ""
        var len = 0
        var tags: [WordTime] = []
        var cursor = 0
        for m in matches {
            let piece = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            text += piece
            len += (piece as NSString).length
            tags.append(WordTime(offset: len, time: seconds(m, in: ns)))
            cursor = m.range.location + m.range.length
        }
        text += ns.substring(from: cursor)
        // Trim, moving the offsets along.
        let tns = text as NSString
        var lead = 0
        while lead < tns.length, let u = Unicode.Scalar(tns.character(at: lead)), CharacterSet.whitespaces.contains(u) { lead += 1 }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let n = (trimmed as NSString).length
        var words: [WordTime] = []
        var end: Double?
        for tag in tags {
            let o = max(0, tag.offset - lead)
            if o >= n { end = max(end ?? 0, tag.time); continue }
            if let last = words.last {
                if o == last.offset || tag.time < last.time { continue }
            }
            words.append(WordTime(offset: o, time: tag.time))
        }
        if words.count < 2 { words = [] }
        return (trimmed, words, end)
    }

    static func isCredit(_ text: String) -> Bool {
        let ns = text as NSString
        guard creditPattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil else { return false }
        if text.contains(" : ") { return true }   // NetEase style "作词 : xxx"
        let head = text.split(whereSeparator: { $0 == ":" || $0 == "：" }).first.map(String.init) ?? ""
        return creditWords.contains { head.localizedCaseInsensitiveContains($0) }
    }

    static func buildLines(lrc: String, tlrc: String?, lyricsfile: String? = nil, krc: String? = nil,
                           showCredits: Bool) -> [LyricLine] {
        var main = krc.map(KRC.parse).flatMap { $0.isEmpty ? nil : $0 } ?? parse(lrc)
        if !showCredits { main = main.filter { !isCredit($0.text) } }
        var lines = main.map { LyricLine(time: $0.time, text: $0.text, translation: nil, words: $0.words, end: $0.end) }
        if let lf = lyricsfile { LyricsFile.attach(LyricsFile.parse(lf), to: &lines) }
        let trans = (tlrc.map(parse) ?? []).filter { !$0.text.isEmpty && $0.text != "//" }
        if !trans.isEmpty {
            var j = 0
            for i in lines.indices {
                while j < trans.count && trans[j].time < lines[i].time - 0.06 { j += 1 }
                if j < trans.count && abs(trans[j].time - lines[i].time) <= 0.06 && !lines[i].text.isEmpty {
                    lines[i].translation = trans[j].text
                }
            }
        }
        // Collapse runs of empty lines.
        var result: [LyricLine] = []
        for l in lines {
            if l.text.isEmpty, let last = result.last, last.text.isEmpty { continue }
            result.append(l)
        }
        return result
    }
}

// MARK: - Kugou KRC (per-character timing)

/// Kugou's KRC lyrics time every character (or word): "[lineStart,lineLength]<offset,length,0>字…"
/// in milliseconds, offsets relative to the line. The download is base64 of "krc1" followed by
/// XOR-scrambled zlib data.
enum KRC {
    private static let key: [UInt8] = [64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105]
    private static let lineTag = try! NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    private static let wordTag = try! NSRegularExpression(pattern: #"<(\d+),(\d+),-?\d+>([^<]*)"#)
    private static let titleTag = try! NSRegularExpression(pattern: #"^\[ti:(.*)\]$"#)
    private static let artistTag = try! NSRegularExpression(pattern: #"^\[ar:(.*)\]$"#)
    private static let infoWords = ["原声带", "原聲帶", "主题曲", "主題曲", "片头曲", "片頭曲", "片尾曲", "插曲",
                                    "OST", "Soundtrack", "Lyrics by", "Composed by", "Produced by", "Arranged by"]

    /// Kugou often opens a file with lines that are not sung: "title - singer", credits, a
    /// soundtrack note. They are machine-timed (every character the same length) or name the
    /// song / singer.
    private static func isInfoLine(_ text: String, words: [WordTime], title: String?, artist: String?) -> Bool {
        if LRC.isCredit(text) { return true }
        if infoWords.contains(where: { text.localizedCaseInsensitiveContains($0) }) { return true }
        let lengths = words.compactMap { w in w.end.map { $0 - w.time } }
        if lengths.count >= 3, let lo = lengths.min(), let hi = lengths.max(), hi - lo < 0.02 { return true }
        let n = LyricsFetcher.norm(text)
        if ["歌词", "lyrics", "lyric"].contains(n) { return true }   // a bare "歌詞" heading
        let t = LyricsFetcher.norm(title ?? ""), a = LyricsFetcher.norm(artist ?? "")
        if !t.isEmpty && n == t { return true }
        if !a.isEmpty && n == a { return true }
        // "title - singer", "title(singer)", "singer - title"
        if !t.isEmpty, !a.isEmpty, n.contains(t), n.contains(a) { return true }
        return false
    }

    static func decode(base64 s: String) -> String? {
        guard let raw = Data(base64Encoded: s), raw.count > 6, raw.prefix(4) == Data("krc1".utf8) else { return nil }
        var bytes = [UInt8](raw.dropFirst(4))
        for i in bytes.indices { bytes[i] ^= key[i % key.count] }
        // A zlib stream: skip its 2-byte header, Foundation's .zlib inflates raw DEFLATE.
        guard bytes.count > 2,
              let out = try? (Data(bytes.dropFirst(2)) as NSData).decompressed(using: .zlib) else { return nil }
        return String(data: out as Data, encoding: .utf8)
    }

    static func parse(_ s: String) -> [LRC.Entry] {
        var out: [LRC.Entry] = []
        var title: String?, artist: String?
        for raw in s.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = line as NSString
            let full = NSRange(location: 0, length: ns.length)
            if let m = titleTag.firstMatch(in: line, range: full) { title = ns.substring(with: m.range(at: 1)); continue }
            if let m = artistTag.firstMatch(in: line, range: full) { artist = ns.substring(with: m.range(at: 1)); continue }
            guard let m = lineTag.firstMatch(in: line, range: full) else { continue }
            let start = (Double(ns.substring(with: m.range(at: 1))) ?? 0) / 1000
            let lineLength = (Double(ns.substring(with: m.range(at: 2))) ?? 0) / 1000
            let body = ns.substring(with: m.range(at: 3))
            let bns = body as NSString
            var text = ""
            var len = 0
            var words: [WordTime] = []
            for w in wordTag.matches(in: body, range: NSRange(location: 0, length: bns.length)) {
                let piece = bns.substring(with: w.range(at: 3))
                let n = (piece as NSString).length
                guard n > 0 else { continue }
                let off = (Double(bns.substring(with: w.range(at: 1))) ?? 0) / 1000
                let dur = (Double(bns.substring(with: w.range(at: 2))) ?? 0) / 1000
                if !piece.trimmingCharacters(in: .whitespaces).isEmpty {
                    words.append(WordTime(offset: len, time: start + off, end: start + off + max(0, dur)))
                }
                text += piece
                len += n
            }
            // Trim, moving the offsets along.
            let leadN = (String(text.prefix(while: { $0.isWhitespace })) as NSString).length
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let n = (trimmed as NSString).length
            words = words.compactMap { w in
                let o = w.offset - leadN
                return o >= 0 && o < n ? WordTime(offset: o, time: w.time, end: w.end) : nil
            }
            // Opening lines that are not sung (the title marquee already shows the song).
            if out.allSatisfy({ $0.text.isEmpty }), isInfoLine(trimmed, words: words, title: title, artist: artist) { continue }
            out.append(LRC.Entry(time: start, text: trimmed, words: words.count >= 2 ? words : [],
                                 end: words.last?.end ?? start + lineLength))
        }
        return out.enumerated().sorted { a, b in
            a.element.time == b.element.time ? a.offset < b.offset : a.element.time < b.element.time
        }.map { $0.element }
    }

    /// Plain LRC (line times only) for code that only needs the lines.
    static func plainLRC(_ entries: [LRC.Entry]) -> String {
        entries.map { e in
            String(format: "[%02d:%05.2f]", Int(e.time) / 60, e.time.truncatingRemainder(dividingBy: 60)) + e.text
        }.joined(separator: "\n")
    }
}

// MARK: - LRCLIB "lyricsfile" (word timing)

/// LRCLIB's `lyricsfile` is a small YAML document. Only the subset we need is read:
///
///     lines:
///     - text: The club isn't the best place
///       start_ms: 9850
///       end_ms: 12010
///       words:
///       - text: 'The '
///         start_ms: 10023
///
/// Anything unexpected invalidates just that line, so the plain LRC path is never affected.
enum LyricsFile {
    struct Word { let text: String; let start: Double }
    struct Line {
        var text: String?
        var start: Double?
        var end: Double?
        var words: [Word] = []
        var valid = true
    }

    static func parse(_ s: String) -> [Line] {
        var out: [Line] = []
        var inLines = false
        var cur: Line?
        var word: (text: String?, start: Double?)?
        var lineIndent = -1, wordIndent = -1
        var expectWords = false
        var skipDeeperThan = Int.max   // inside an unknown nested block

        func flushWord() {
            guard let w = word else { return }
            word = nil
            if let t = w.text, let st = w.start { cur?.words.append(Word(text: t, start: st)) } else { cur?.valid = false }
        }
        func flushLine() {
            flushWord()
            if let c = cur, c.valid, c.text != nil, c.start != nil { out.append(c) }
            cur = nil
            wordIndent = -1
            expectWords = false
        }

        for raw in s.components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if !inLines {
                if indent == 0 && trimmed == "lines:" { inLines = true }
                continue
            }
            var body = Substring(trimmed)
            let dash = body == "-" || body.hasPrefix("- ")
            if dash { body = body.dropFirst().drop(while: { $0 == " " }) }
            if indent == 0 && !dash { break }   // the next top-level key ends the list
            if indent > skipDeeperThan { continue }
            skipDeeperThan = .max
            if lineIndent < 0 {
                guard dash else { continue }
                lineIndent = indent
            }

            let isWordKey: Bool
            if dash && indent == lineIndent {
                flushLine()
                cur = Line()
                isWordKey = false
            } else if dash && cur != nil && indent > lineIndent && (expectWords || indent == wordIndent) {
                if expectWords { wordIndent = indent; expectWords = false }
                flushWord()
                word = (nil, nil)
                isWordKey = true
            } else if dash {
                cur?.valid = false   // a list we don't know
                skipDeeperThan = indent
                continue
            } else {
                isWordKey = word != nil && wordIndent >= 0 && indent > wordIndent
                if !isWordKey { flushWord() }
            }
            guard cur != nil, !body.isEmpty else { continue }
            guard let colon = body.range(of: ":"),
                  body[colon.upperBound...].isEmpty || body[colon.upperBound...].hasPrefix(" ") else {
                cur?.valid = false
                continue
            }
            let key = body[..<colon.lowerBound]
            let value = body[colon.upperBound...].trimmingCharacters(in: .whitespaces)

            if isWordKey {
                switch key {
                case "text": if let v = scalar(value) { word?.text = v } else { cur?.valid = false }
                case "start_ms": word?.start = Double(value).map { $0 / 1000 }
                default: if value.isEmpty { skipDeeperThan = indent }
                }
            } else {
                if value.isEmpty && key != "words" { expectWords = false; wordIndent = -1 }
                switch key {
                case "text": if let v = scalar(value) { cur?.text = v } else { cur?.valid = false }
                case "start_ms": cur?.start = Double(value).map { $0 / 1000 }
                case "end_ms": cur?.end = Double(value).map { $0 / 1000 }
                case "words":
                    if value.isEmpty { expectWords = true; wordIndent = -1 } else if value != "[]" { cur?.valid = false }
                default: if value.isEmpty { skipDeeperThan = indent }
                }
            }
        }
        flushLine()
        return out
    }

    /// Plain, 'single-quoted' or "double-quoted" one-line YAML scalar; nil if unsupported.
    static func scalar(_ v: String) -> String? {
        if v.hasPrefix("'") {
            guard v.count >= 2, v.hasSuffix("'") else { return nil }
            let inner = v.dropFirst().dropLast()
            // A lone quote inside means the scalar continues on another line.
            if inner.replacingOccurrences(of: "''", with: "").contains("'") { return nil }
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        if v.hasPrefix("\"") {
            var out = ""
            var it = v.dropFirst().makeIterator()
            while let c = it.next() {
                if c == "\"" { return it.next() == nil ? out : nil }
                guard c == "\\" else { out.append(c); continue }
                guard let e = it.next() else { return nil }
                switch e {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "\"", "\\", "/", " ": out.append(e)
                case "x", "u", "U":
                    let n = e == "x" ? 2 : e == "u" ? 4 : 8
                    var hex = ""
                    for _ in 0..<n { if let h = it.next() { hex.append(h) } }
                    guard let code = UInt32(hex, radix: 16), let u = Unicode.Scalar(code) else { return nil }
                    out.unicodeScalars.append(u)
                default: return nil
                }
            }
            return nil   // unterminated
        }
        if v.hasPrefix("|") || v.hasPrefix(">") || v.hasPrefix("&") || v.hasPrefix("*") || v.hasPrefix("!") { return nil }
        if let r = v.range(of: " #") { return String(v[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
        return v
    }

    /// Letters and digits only, for matching texts that differ in spacing or punctuation.
    private static func alnum(_ s: String) -> [(scalar: Unicode.Scalar, offset: Int)] {
        var out: [(Unicode.Scalar, Int)] = []
        var o = 0
        for u in s.unicodeScalars {
            if CharacterSet.alphanumerics.contains(u) { out.append((u, o)) }
            o += u.utf16.count
        }
        return out
    }

    private static func key(_ a: [(scalar: Unicode.Scalar, offset: Int)]) -> String {
        var s = String.UnicodeScalarView()
        s.append(contentsOf: a.map(\.scalar))
        return LyricsFetcher.simplified(String(s)).lowercased()
    }

    /// Gives each LRC line the end time and, where it has real word timing, the word start
    /// times of the matching lyricsfile line (same text, start within 1.5 s).
    static func attach(_ lf: [Line], to lines: inout [LyricLine]) {
        guard !lf.isEmpty else { return }
        let prepared = lf.map { l -> (line: Line, chars: [(scalar: Unicode.Scalar, wordIndex: Int)], key: String) in
            var chars: [(Unicode.Scalar, Int)] = []
            if l.words.isEmpty {
                chars = alnum(l.text ?? "").map { ($0.scalar, 0) }
            } else {
                for (i, w) in l.words.enumerated() { chars += alnum(w.text).map { ($0.scalar, i) } }
            }
            var s = String.UnicodeScalarView()
            s.append(contentsOf: chars.map(\.0))
            return (l, chars.map { (scalar: $0.0, wordIndex: $0.1) }, LyricsFetcher.simplified(String(s)).lowercased())
        }
        for i in lines.indices where !lines[i].text.isEmpty {
            let mine = alnum(lines[i].text)
            guard !mine.isEmpty else { continue }
            let k = key(mine)
            let t = lines[i].time
            guard let m = prepared.filter({ abs(($0.line.start ?? -99) - t) <= 1.5 && $0.key == k && $0.chars.count == mine.count })
                .min(by: { abs($0.line.start! - t) < abs($1.line.start! - t) }) else { continue }
            let delta = t - m.line.start!
            if lines[i].end == nil, let e = m.line.end, e > m.line.start! { lines[i].end = e + delta }
            guard lines[i].words.isEmpty, m.line.words.count >= 2 else { continue }
            var words: [WordTime] = []
            var lastWord = -1
            for (j, c) in m.chars.enumerated() where c.wordIndex != lastWord {
                lastWord = c.wordIndex
                let time = m.line.words[c.wordIndex].start + delta
                if let prev = words.last, time < prev.time { continue }
                words.append(WordTime(offset: words.isEmpty ? 0 : mine[j].offset, time: time))
            }
            if words.count >= 2 { lines[i].words = words }
        }
    }
}

// MARK: - Karaoke timing

/// When the singing reaches each point of one lyric line.
final class LineTimeline {
    let length: Int             // UTF-16 length of the original lyric (translation excluded)
    let start: Double
    let end: Double
    let knotOffsets: [Int]      // grapheme boundaries 0…length
    let knotTimes: [Double]     // when the singing reaches each boundary (non-decreasing)
    let unitOffsets: [Int]      // where each 词 / 短语 starts; empty for 字 (continuous)
    let unitTimes: [Double]
    static let unitFade = 0.12  // a word / phrase fades in over this long
    let exact: Bool             // every word's start and end come from the source (no estimate)

    init(length: Int, knotOffsets: [Int], knotTimes: [Double], unitOffsets: [Int], exact: Bool = false) {
        self.exact = exact
        self.length = length
        self.knotOffsets = knotOffsets
        self.knotTimes = knotTimes
        self.start = knotTimes.first ?? 0
        self.end = knotTimes.last ?? 0
        self.unitOffsets = unitOffsets
        self.unitTimes = unitOffsets.map { o in
            var lo = 0, hi = knotOffsets.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if knotOffsets[mid] <= o { lo = mid } else { hi = mid - 1 }
            }
            return knotTimes[lo]
        }
    }

    /// Fractional UTF-16 position of the singing at song time `t`.
    func position(at t: Double) -> Double {
        guard let first = knotTimes.first, t > first else { return 0 }
        let n = knotTimes.count
        if t >= knotTimes[n - 1] { return Double(length) }
        var lo = 0, hi = n - 1   // last index with time <= t
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if knotTimes[mid] <= t { lo = mid } else { hi = mid - 1 }
        }
        let t0 = knotTimes[lo], t1 = knotTimes[lo + 1]
        let f = t1 > t0 ? (t - t0) / (t1 - t0) : 1
        return Double(knotOffsets[lo]) + f * Double(knotOffsets[lo + 1] - knotOffsets[lo])
    }

    /// 0…1 brightness of unit `i` at time `t` (eased fade-in starting when it is reached).
    func unitAlpha(_ i: Int, at t: Double) -> Double {
        let x = min(1, max(0, (t - unitTimes[i]) / Self.unitFade))
        return x * x * (3 - 2 * x)
    }
}

enum Karaoke {
    static func isCJK(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        return (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x20000...0x2FA1F).contains(v)
    }

    static func containsCJK(_ s: String) -> Bool { s.unicodeScalars.contains(where: isCJK) }

    /// UTF-16 offsets of the grapheme boundaries, 0…length.
    static func graphemes(_ s: String) -> [Int] {
        var b = [0]
        var o = 0
        for c in s { o += c.utf16.count; b.append(o) }
        return b
    }

    private static let vowels = Set("aeiouyàáâãäåèéêëìíîïòóôõöøùúûüýÿæœаеёиоуыэюяіїє")
    private static let apostrophes: Set<Character> = ["'", "’"]
    private static let openers: Set<Character> = ["(", "[", "{", "（", "「", "『", "《", "〈", "【", "“", "‘"]

    /// Rough syllable count of a Latin word (vowel groups, minus a silent final e).
    static func syllables(_ word: String) -> Double {
        let w = word.lowercased().filter { !apostrophes.contains($0) }
        if w.allSatisfy(\.isNumber) { return max(1, Double(w.count) * 0.7) }
        var groups = 0
        var inVowel = false
        for c in w {
            let v = vowels.contains(c)
            if v && !inVowel { groups += 1 }
            inVowel = v
        }
        if groups == 0 {
            // No Latin/Cyrillic vowels (e.g. bopomofo, Thai): ~3 letters per syllable.
            return w.contains(where: { $0.isASCII }) ? 1 : max(1, (Double(w.count) / 3).rounded(.up))
        }
        if groups >= 2, w.hasSuffix("e"), !w.hasSuffix("le"), w.count >= 3,
           !vowels.contains(w[w.index(w.endIndex, offsetBy: -2)]) {
            groups -= 1
        }
        return Double(groups)
    }

    private enum Kind { case cjk, letter, sep }

    /// Grapheme boundaries and how long (relative) each grapheme takes to sing:
    /// a CJK character ≈ 1, a Latin word ≈ its syllables spread over its letters,
    /// spaces and punctuation ≈ 0 (a short breath between CJK phrases).
    static func weights(_ text: String) -> (boundaries: [Int], weights: [Double]) {
        let chars = Array(text)
        let b = graphemes(text)
        var kinds: [Kind] = chars.map { c in
            guard let u = c.unicodeScalars.first else { return .sep }
            if isCJK(u) { return .cjk }
            return CharacterSet.alphanumerics.contains(u) ? .letter : .sep
        }
        for i in chars.indices where apostrophes.contains(chars[i]) && i > 0 && i + 1 < chars.count
            && kinds[i - 1] == .letter && kinds[i + 1] == .letter {
            kinds[i] = .letter
        }
        var w = [Double](repeating: 0, count: chars.count)
        var i = 0
        while i < chars.count {
            var j = i
            while j < chars.count && kinds[j] == kinds[i] && kinds[i] != .cjk { j += 1 }
            switch kinds[i] {
            case .cjk:
                w[i] = 1
                j = i + 1
            case .letter:
                let s = syllables(String(chars[i..<j]))
                for k in i..<j { w[k] = s / Double(j - i) }
            case .sep:
                let interior = i > 0 && j < chars.count
                let nearCJK = (i > 0 && kinds[i - 1] == .cjk) || (j < chars.count && kinds[j] == .cjk)
                if interior && nearCJK { for k in i..<j { w[k] = 0.3 / Double(j - i) } }
            }
            i = j
        }
        return (b, w)
    }

    /// UTF-16 offsets where each display unit starts (always begins with 0); empty for 字.
    static func units(_ text: String, _ unit: KaraokeUnit) -> [Int] {
        let chars = Array(text)
        guard unit != .char, !chars.isEmpty else { return [] }
        let b = graphemes(text)
        func isSpace(_ c: Character) -> Bool { c.isWhitespace }
        func isPunct(_ c: Character) -> Bool {
            guard !apostrophes.contains(c), c != "-" else { return false }
            return c.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) }
        }
        var starts: [Int] = []   // grapheme indices
        let cjk = containsCJK(text)
        if unit == .word && cjk {
            let ns = text as NSString
            var offs: [Int] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { sub, r, _, _ in
                if let sub, !sub.trimmingCharacters(in: .whitespaces).isEmpty { offs.append(r.location) }
            }
            starts = offs.compactMap { o in b.firstIndex(of: o) }
        } else {
            // Units start at the first non-separator after a separator run.
            let sep: (Character) -> Bool = (unit == .word || cjk) ? { isSpace($0) || isPunct($0) } : isPunct
            var prevSep = true
            for (k, c) in chars.enumerated() {
                let s = sep(c)
                if !s && prevSep { starts.append(k) }
                prevSep = s
            }
            if unit == .phrase && !cjk {
                // Latin phrases without punctuation: chunks of about three words.
                var out: [Int] = []
                for (n, s) in starts.enumerated() {
                    let e = n + 1 < starts.count ? starts[n + 1] : chars.count
                    var words: [Int] = []
                    var prevSpace = true
                    for k in s..<e {
                        if !isSpace(chars[k]) && prevSpace { words.append(k) }
                        prevSpace = isSpace(chars[k])
                    }
                    guard !words.isEmpty else { continue }
                    let chunks = max(1, Int((Double(words.count) / 3.5).rounded(.up)))
                    for c in 0..<chunks { out.append(words[c * words.count / chunks]) }
                }
                starts = out
            }
        }
        // Opening brackets / quotes belong to the unit they open.
        starts = starts.map { s in
            var s = s
            while s > 0 && openers.contains(chars[s - 1]) { s -= 1 }
            return s
        }
        var result = [0]
        for s in starts.sorted() where s > 0 && s < chars.count && b[s] > result.last! { result.append(b[s]) }
        return result
    }

    /// Builds the timeline of a line sung from `start` to `end`. Real word timing pins the
    /// word starts; between pins (or across the whole line) time is spread by weight.
    static func timeline(text: String, words: [WordTime], start: Double, end: Double, hasEnd: Bool,
                         unit: KaraokeUnit) -> LineTimeline? {
        let len = (text as NSString).length
        guard len > 0 else { return nil }
        if words.count >= 2, words.allSatisfy({ $0.end != nil }),
           let exact = exactTimeline(text: text, length: len, words: words, unit: unit) {
            return exact
        }
        let (b, w) = weights(text)
        func boundary(_ o: Int) -> Int {   // index of the last boundary <= o
            var lo = 0, hi = b.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if b[mid] <= o { lo = mid } else { hi = mid - 1 }
            }
            return lo
        }
        func weight(_ k0: Int, _ k1: Int) -> Double { k1 > k0 ? w[k0..<k1].reduce(0, +) : 0 }

        // Anchors: (grapheme boundary index, time).
        var anchors: [(k: Int, t: Double)] = []
        var pins: [(k: Int, t: Double)] = []
        for word in words where word.offset >= 0 && word.offset < len {
            let k = boundary(word.offset)
            let t = max(word.time, pins.last?.t ?? -Double.infinity)
            if let last = pins.last, last.k == k { continue }
            pins.append((k, t))
        }
        var lineEnd = end
        if let first = pins.first, let last = pins.last {
            if first.k > 0 {
                // Text before the first timed word: sung from the line start if it has any weight.
                anchors.append((0, weight(0, first.k) > 0 ? min(start, first.t) : first.t))
            }
            anchors += pins
            if !hasEnd {
                // The last word ends about as fast as the others went.
                let done = weight(first.k, last.k)
                var rate = 0.3
                if pins.count >= 2, done > 0 { rate = min(0.6, max(0.12, (last.t - first.t) / done)) }
                let est = last.t + max(0.2, weight(last.k, w.count) * rate)
                lineEnd = end > last.t + 0.2 ? min(est, end) : est
            }
            lineEnd = max(lineEnd, last.t)
        } else {
            anchors = [(0, start)]
            lineEnd = max(end, start)
        }
        anchors.append((w.count, max(lineEnd, anchors.last!.t)))

        var times = [Double](repeating: anchors[0].t, count: b.count)
        for a in 0..<(anchors.count - 1) {
            let (k0, t0) = anchors[a], (k1, t1) = anchors[a + 1]
            guard k1 > k0 else { continue }
            let total = weight(k0, k1)
            var cum = 0.0
            for k in k0..<k1 {
                times[k] = t0 + (total > 0 ? cum / total : 0) * (t1 - t0)
                cum += w[k]
            }
            times[k1] = t1
        }
        return LineTimeline(length: len, knotOffsets: b, knotTimes: times, unitOffsets: units(text, unit))
    }

    /// Every word has a start and an end (Kugou KRC): the highlight crosses each word over
    /// exactly the time it is sung, and waits during the pauses between words.
    static func exactTimeline(text: String, length len: Int, words: [WordTime], unit: KaraokeUnit) -> LineTimeline? {
        let ws = words.filter { $0.offset >= 0 && $0.offset < len }.sorted { $0.offset < $1.offset }
        guard ws.count >= 2 else { return nil }
        var offs: [Int] = [], times: [Double] = []
        if ws[0].offset > 0 { offs.append(0); times.append(ws[0].time) }   // leading text lights with the first word
        for (i, w) in ws.enumerated() {
            let next = i + 1 < ws.count ? ws[i + 1].offset : len
            let s = max(w.time, times.last ?? w.time)
            let e = max(w.end ?? s, s)
            offs += [w.offset, next]
            times += [s, e]
        }
        return LineTimeline(length: len, knotOffsets: offs, knotTimes: times, unitOffsets: units(text, unit), exact: true)
    }
}

// MARK: - Lyrics fetching (LRCLIB + NetEase), with disk cache

struct RawLyrics: Codable {
    let source: String
    let lrc: String
    let tlrc: String?
    /// LRCLIB's `lyricsfile` (word timing), when it has any. Optional so older cache files still decode.
    var lyricsfile: String? = nil
    /// Kugou KRC text (per-character timing). Optional so older cache files still decode.
    var krc: String? = nil
}

final class LyricsFetcher {
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()
    private let cacheDir: URL

    init() {
        cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cimu", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private func cacheURL(_ t: TrackInfo) -> URL {
        // "v2": results cached before per-character timing existed are not reused.
        let h = SHA256.hash(data: Data("v2|\(t.title)|\(t.artist)|\(Int(t.duration.rounded()))".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(h + ".json")
    }

    func fetch(_ t: TrackInfo, useCache: Bool) async -> RawLyrics? {
        let url = cacheURL(t)
        if useCache, let data = try? Data(contentsOf: url), let r = try? JSONDecoder().decode(RawLyrics.self, from: data) {
            return r
        }
        // Kugou first: it times every character, so the karaoke follows the real singing.
        var result = await kugou(t)
        if result == nil { result = await search(t) }
        if result?.krc == nil, let local = await localizedTrack(t) {
            // e.g. Music shows "Thinking of Someone - Pets Tseng" but the lyric sites
            // only know "一個人想著一個人 - 曾沛慈".
            NSLog("Cimu: retrying as \(local.title) - \(local.artist)")
            if let k = await kugou(local) { result = k } else if result == nil { result = await search(local) }
        }
        if let result, let data = try? JSONEncoder().encode(result) {
            try? data.write(to: url)
        }
        return result
    }

    private func search(_ t: TrackInfo) async -> RawLyrics? {
        let cjk = Self.containsCJK(t.title + t.artist)
        let get: () async -> RawLyrics? = { await self.lrclibGet(t) }
        let ne: () async -> RawLyrics? = { await self.netease(t) }
        let lsearch: () async -> RawLyrics? = { await self.lrclibSearch(t) }
        for step in cjk ? [get, ne, lsearch] : [get, lsearch, ne] {
            if let r = await step(), Self.isUsable(r) { return r }
        }
        return nil
    }

    /// A placeholder like "纯音乐，请欣赏" or a one-line stub is not real synced lyrics.
    static func isUsable(_ r: RawLyrics) -> Bool {
        LRC.parse(r.lrc).filter { !$0.text.isEmpty && !LRC.isCredit($0.text) }.count >= 3
    }

    /// When Music shows English metadata for an Asian song, find the same recording in
    /// Apple's Asian storefronts (matched by exact duration) to get its original-language title.
    private func localizedTrack(_ t: TrackInfo) async -> TrackInfo? {
        guard t.duration > 0, !Self.containsCJK(t.title) || !Self.containsCJK(t.artist) else { return nil }
        let term = "\(Self.cleanTitle(t.title)) \(Self.primaryArtist(t.artist))"
        for country in ["tw", "hk", "jp", "kr", "cn"] {
            guard let obj = await getJSON(url("https://itunes.apple.com/search",
                                              [("term", term), ("entity", "song"), ("limit", "15"), ("country", country)])) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else { continue }
            let match = results.compactMap { r -> (diff: Double, title: String, artist: String, album: String)? in
                guard let name = r["trackName"] as? String, let artist = r["artistName"] as? String,
                      let ms = (r["trackTimeMillis"] as? NSNumber)?.doubleValue else { return nil }
                let diff = abs(ms / 1000 - t.duration)
                guard diff <= 1.0, name != t.title || artist != t.artist else { return nil }
                return (diff, name, artist, r["collectionName"] as? String ?? "")
            }.min { $0.diff < $1.diff }
            if let m = match {
                return TrackInfo(key: t.key, title: m.title, artist: m.artist, album: m.album, duration: t.duration)
            }
        }
        return nil
    }

    // MARK: helpers

    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) || (0xAC00...0xD7AF).contains($0.value) }
    }

    /// Removes "(feat. …)", "[Live]", " - Remastered 2011" style suffixes.
    static func cleanTitle(_ s: String) -> String {
        var t = s
        for pattern in [#"\s*[\(\[（【][^\)\]）】]*[\)\]）】]"#, #"\s+-\s+.*$"#] {
            t = t.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? s : t
    }

    static func primaryArtist(_ s: String) -> String {
        let parts = s.components(separatedBy: CharacterSet(charactersIn: "&,，、/;")).first ?? s
        let p = parts.replacingOccurrences(of: #"\s+(feat\.?|ft\.?|with|x)\s+.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
        return p.trimmingCharacters(in: .whitespaces)
    }

    /// Normalized titles match when equal, or when one contains the other and the shorter
    /// is long enough not to match by accident (e.g. "多年後 - 八大…片尾曲" vs "多年後").
    static func titlesMatch(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        return short.count >= 3 && long.hasPrefix(short)
    }

    static func simplified(_ s: String) -> String {
        s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
    }

    static func norm(_ s: String) -> String {
        simplified(s).lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private func url(_ base: String, _ items: [(String, String)]) -> URL {
        var c = URLComponents(string: base)!
        c.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    private func getJSON(_ url: URL, netease: Bool = false) async -> Any? {
        var req = URLRequest(url: url)
        if netease {
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        } else {
            req.setValue("Cimu/1.0 (macOS menu bar lyrics)", forHTTPHeaderField: "User-Agent")
        }
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: LRCLIB

    private func lrclibGet(_ t: TrackInfo) async -> RawLyrics? {
        var items = [("track_name", t.title), ("artist_name", t.artist), ("album_name", t.album)]
        if t.duration > 0 { items.append(("duration", String(Int(t.duration.rounded())))) }
        guard let obj = await getJSON(url("https://lrclib.net/api/get", items)) as? [String: Any],
              let s = obj["syncedLyrics"] as? String, !LRC.parse(s).isEmpty else { return nil }
        return RawLyrics(source: "LRCLIB", lrc: s, tlrc: nil, lyricsfile: Self.wordSync(obj))
    }

    /// The lyricsfile, only when LRCLIB says it has word-level timing.
    private static func wordSync(_ o: [String: Any]) -> String? {
        guard (o["hasWordSync"] as? Bool) == true, let f = o["lyricsfile"] as? String, !f.isEmpty else { return nil }
        return f
    }

    private func lrclibSearch(_ t: TrackInfo) async -> RawLyrics? {
        let title = Self.cleanTitle(t.title), artist = Self.primaryArtist(t.artist)
        let nTitle = Self.norm(title), nArtist = Self.norm(artist)
        // (query, max duration difference, needs title match)
        let queries: [([(String, String)], Double, Bool)] = [
            ([("track_name", title), ("artist_name", artist)], 3, false),
            ([("q", "\(title) \(artist)")], 3, false),
        ]
        for (q, maxDiff, _) in queries {
            guard let arr = await getJSON(url("https://lrclib.net/api/search", q)) as? [[String: Any]] else { continue }
            let cands = arr.compactMap { o -> (diff: Double, lrc: String, wordSync: String?)? in
                guard let s = o["syncedLyrics"] as? String, !s.isEmpty else { return nil }
                let d = (o["duration"] as? NSNumber)?.doubleValue ?? 0
                let diff = t.duration > 0 ? abs(d - t.duration) : 0
                guard diff <= maxDiff else { return nil }
                let name = Self.norm(Self.cleanTitle(o["trackName"] as? String ?? ""))
                let art = Self.norm(o["artistName"] as? String ?? "")
                let titleOK = Self.titlesMatch(name, nTitle)
                let artistOK = !nArtist.isEmpty && !art.isEmpty && (art.contains(nArtist) || nArtist.contains(art))
                // The title must always match: the same singer often has several songs of
                // nearly the same length.
                guard titleOK, artistOK || diff <= 1.5 else { return nil }
                return (diff, s, Self.wordSync(o))
            }.sorted { $0.diff < $1.diff }
            if let best = cands.first(where: { Self.isUsable(RawLyrics(source: "", lrc: $0.lrc, tlrc: nil)) }) {
                return RawLyrics(source: "LRCLIB", lrc: best.lrc, tlrc: nil, lyricsfile: best.wordSync)
            }
        }
        return nil
    }

    // MARK: Kugou (per-character timing)

    private func kugou(_ t: TrackInfo) async -> RawLyrics? {
        guard t.duration > 0 else { return nil }
        let title = Self.cleanTitle(t.title), artist = Self.primaryArtist(t.artist)
        let nTitle = Self.norm(title), nArtist = Self.norm(artist)
        guard let obj = await getJSON(url("https://lyrics.kugou.com/search", [
            ("ver", "1"), ("man", "yes"), ("client", "pc"), ("keyword", "\(artist) - \(title)"),
            ("duration", String(Int(t.duration * 1000))), ("hash", "")])) as? [String: Any],
              let cands = obj["candidates"] as? [[String: Any]] else { return nil }
        var tries = 0
        for c in cands {   // in Kugou's own ranking
            guard tries < 3,
                  let id = (c["id"] as? String) ?? (c["id"] as? NSNumber)?.stringValue,
                  let key = c["accesskey"] as? String,
                  let ms = (c["duration"] as? NSNumber)?.doubleValue else { continue }
            let diff = abs(ms / 1000 - t.duration)
            let song = Self.norm(Self.cleanTitle(c["song"] as? String ?? ""))
            let singer = Self.norm(c["singer"] as? String ?? "")
            let artistOK = !nArtist.isEmpty && !singer.isEmpty && (singer.contains(nArtist) || nArtist.contains(singer))
            // Per-character timing only fits the same recording: the length must agree closely.
            guard Self.titlesMatch(song, nTitle), diff <= 1.5, artistOK || diff <= 0.5 else { continue }
            tries += 1
            guard let dl = await getJSON(url("https://lyrics.kugou.com/download", [
                ("ver", "1"), ("client", "pc"), ("id", id), ("accesskey", key), ("fmt", "krc"), ("charset", "utf8")])) as? [String: Any],
                  let content = dl["content"] as? String, let krc = KRC.decode(base64: content) else { continue }
            let r = RawLyrics(source: "酷狗音乐（逐字）", lrc: KRC.plainLRC(KRC.parse(krc)), tlrc: nil, krc: krc)
            if Self.isUsable(r) { return r }
        }
        return nil
    }

    // MARK: NetEase Cloud Music

    private func netease(_ t: TrackInfo) async -> RawLyrics? {
        let title = Self.simplified(Self.cleanTitle(t.title)), artist = Self.primaryArtist(t.artist)
        let nTitle = Self.norm(title), nArtist = Self.norm(t.artist), nPrimary = Self.norm(artist)
        let badWords = ["cover", "翻唱", "翻自", "原唱", "伴奏", "钢琴", "纯音乐", "instrumental", "karaoke", "remix", "dj", "live", "铃声"]
        let originalLower = t.title.lowercased()

        var best: (score: Double, id: Int)?
        for q in ["\(title) \(artist)", title] {
            guard let obj = await getJSON(url("https://music.163.com/api/search/get", [("s", q), ("type", "1"), ("limit", "30")]), netease: true) as? [String: Any],
                  let songs = (obj["result"] as? [String: Any])?["songs"] as? [[String: Any]] else { continue }
            for (rank, s) in songs.enumerated() {
                guard let id = (s["id"] as? NSNumber)?.intValue else { continue }
                let name = s["name"] as? String ?? ""
                let lname = name.lowercased()
                if badWords.contains(where: { lname.contains($0) && !originalLower.contains($0) }) { continue }
                let dur = ((s["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
                let artists = ((s["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.map(Self.norm)
                let dd = t.duration > 0 ? abs(dur - t.duration) : 0
                let nName = Self.norm(Self.cleanTitle(name))
                let titleMatch = !nTitle.isEmpty && (nName == nTitle)
                let artistMatch = artists.contains { a in
                    !a.isEmpty && (nArtist.contains(a) || (!nPrimary.isEmpty && a.contains(nPrimary)))
                }
                // Title + duration alone is too weak: common titles ("Years Later") collide.
                // Artists written differently ("Jay Chou" vs 周杰伦) are handled by the
                // Apple storefront lookup, which retries with the original-language names.
                // Both must match: same singer + similar length alone picked the wrong song
                // (牽掛 -> 说分手的人也会难过, 2.8 s apart).
                guard artistMatch, titleMatch, dd <= 3 else { continue }
                let score = dd - (titleMatch ? 2 : 0) - (artistMatch ? 3 : 0) + Double(rank) * 0.02
                if best == nil || score < best!.score { best = (score, id) }
            }
            if let b = best, b.score < -2 { break }   // good enough after the first query
        }
        guard let b = best,
              let obj = await getJSON(url("https://music.163.com/api/song/lyric", [("id", String(b.id)), ("lv", "-1"), ("tv", "-1")]), netease: true) as? [String: Any],
              let lrc = (obj["lrc"] as? [String: Any])?["lyric"] as? String,
              !LRC.parse(lrc).isEmpty else { return nil }
        let tl = (obj["tlyric"] as? [String: Any])?["lyric"] as? String
        return RawLyrics(source: "网易云音乐", lrc: lrc, tlrc: (tl?.isEmpty ?? true) ? nil : tl)
    }
}

// MARK: - The view inside the status item

/// One line of text laid out once (CTLine), with the x position of every UTF-16 offset.
/// Drawing reuses the line every frame; its color comes from the context's fill color.
final class TextLayout {
    let text: String
    let line: CTLine
    let size: NSSize
    let baseline: CGFloat      // from the bottom of the line box
    let xs: [CGFloat]          // x of each UTF-16 offset 0…length
    let boundaries: [Int]      // grapheme boundaries (typewriter steps)

    init(text: String, font: NSFont) {
        self.text = text
        let a = NSAttributedString(string: text, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true])
        size = a.size()
        baseline = size.height - Self.baselineFromTop(a, font: font)
        let ct = CTLineCreateWithAttributedString(a)
        line = ct
        let n = (text as NSString).length
        xs = (0...n).map { CTLineGetOffsetForStringIndex(ct, $0, nil) }
        boundaries = Karaoke.graphemes(text)
    }

    var length: Int { xs.count - 1 }

    /// Where string drawing (TextKit) puts the baseline, so CTLine drawing lands on the same
    /// pixels: it rounds, and fallback fonts (e.g. CJK) can move it.
    private static func baselineFromTop(_ a: NSAttributedString, font: NSFont) -> CGFloat {
        let storage = NSTextStorage(attributedString: a)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 100_000, height: 1000))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        guard manager.numberOfGlyphs > 0 else { return manager.defaultBaselineOffset(for: font) }
        return manager.location(forGlyphAt: 0).y
    }

    /// x of a fractional UTF-16 position.
    func x(at pos: Double) -> CGFloat {
        let p = min(max(0, pos), Double(length))
        let i = Int(p)
        if i >= length { return xs[length] }
        return xs[i] + CGFloat(p - Double(i)) * (xs[i + 1] - xs[i])
    }

    func draw(in ctx: CGContext, at p: CGPoint) {
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: p.x, y: p.y + baseline)
        CTLineDraw(line, ctx)
    }
}

final class LyricView: NSView {
    enum Scroll {
        case synced(LineTimeline?, Double)   // timeline of the original lyric (nil = nothing to sync), song time
        case marquee                         // constant-speed loop, for titles / unsynced text
    }

    private var text = ""
    private var lineID = Int.min
    private var lay = TextLayout(text: "", font: NSFont.menuBarFont(ofSize: 0))
    private var timeline: LineTimeline?
    private var songTime = 0.0
    private var offset: CGFloat = 0
    private var textSetAt: CFTimeInterval = 0
    private var dimmed = false
    private var lastKaraokeSig: Int?
    private var lastKaraokeRedraw: CFTimeInterval = 0

    private struct Snapshot {
        let layout: TextLayout
        let timeline: LineTimeline?
        let time: Double
        let x: CGFloat
    }
    private var prev: Snapshot?
    private var transitionStart: CFTimeInterval = 0
    private var frameTime: CFTimeInterval = 0   // `now` of the latest update, used by draw

    private let fadeMask = CAGradientLayer()
    private let pad: CGFloat = 4
    private let fade: CGFloat = 10
    private let black = CGColor(gray: 0, alpha: 1)
    private var gradients: [CGFloat: CGGradient] = [:]
    // labelColor resolved for the current (light / dark) menu bar appearance.
    private var textColor: CGColor?
    private var textColorFor: NSAppearance.Name?

    var font: NSFont = NSFont.menuBarFont(ofSize: 0) {
        didSet { lay = TextLayout(text: text, font: font); lastKaraokeSig = nil; needsDisplay = true }
    }
    var centered = false { didSet { needsDisplay = true } }
    var karaoke: KaraokeStyle = .highlight { didSet { lastKaraokeSig = nil; needsDisplay = true } }
    var effect: TransitionEffect = .slideUp
    var transitionDuration: CFTimeInterval = 0.25

    /// Typing needs a little longer than a fade to read as typing; shattering plays two
    /// stages (the old line blows away, then the new one slides up).
    private var effectiveDuration: CFTimeInterval {
        switch effect {
        case .typewriter: return transitionDuration * 1.6
        case .shatter: return transitionDuration * 4
        default: return transitionDuration
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        layer?.mask = fadeMask
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // let the button get clicks
    override var isFlipped: Bool { false }

    override func layout() {
        super.layout()
        updateMask(force: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        textColor = nil
        needsDisplay = true
    }

    private func labelColor() -> CGColor {
        let appearance = effectiveAppearance
        if let c = textColor, textColorFor == appearance.name { return c }
        var c = NSColor.labelColor.cgColor
        appearance.performAsCurrentDrawingAppearance { c = NSColor.labelColor.cgColor }
        textColor = c
        textColorFor = appearance.name
        return c
    }

    private var innerWidth: CGFloat { max(1, bounds.width - pad * 2) }

    /// Called every frame by the controller. `id` identifies the lyric line, so a repeated
    /// line still counts as a new one.
    func update(text newText: String, id: Int = 0, scroll: Scroll, dimmed newDimmed: Bool, now: CFTimeInterval) {
        var dirty = false
        frameTime = now
        if newText != text || id != lineID {
            if !text.isEmpty && effect != .none {
                prev = Snapshot(layout: lay, timeline: timeline, time: songTime, x: textX())
                pieces = nil
                transitionStart = now
            } else {
                prev = nil
            }
            text = newText
            lineID = id
            lay = TextLayout(text: newText, font: font)
            offset = 0
            textSetAt = now
            lastKaraokeSig = nil
            dirty = true
        }
        if newDimmed != dimmed { dimmed = newDimmed; dirty = true }
        switch scroll {
        case let .synced(tl, t):
            if tl !== timeline { dirty = true; lastKaraokeSig = nil }
            timeline = tl
            songTime = t
        case .marquee:
            if timeline != nil { dirty = true }
            timeline = nil
        }

        let overflow = max(0, lay.size.width - innerWidth)
        var newOffset: CGFloat = 0
        if overflow > 0 {
            switch scroll {
            case let .synced(tl, t):
                guard let tl else { break }
                // Keep the currently-sung point (the same one the karaoke highlight uses)
                // ~40% from the left edge. A translation after the original scrolls into
                // view as the line goes on, without pushing the sung point off-screen.
                let sungX = lay.x(at: tl.position(at: t))
                var target = sungX
                let transW = lay.size.width - lay.xs[min(tl.length, lay.length)]
                if transW > 0, tl.end > tl.start {
                    target += transW * CGFloat(min(1, max(0, (t - tl.start) / (tl.end - tl.start))))
                }
                newOffset = min(max(0, target - innerWidth * 0.4), overflow)
                if karaoke != .off { newOffset = min(newOffset, max(0, sungX - innerWidth * 0.15)) }
            case .marquee:
                let speed: CGFloat = 30, hold = 1.8
                let travel = Double(overflow / speed)
                let cycle = hold + travel + hold
                let phase = (now - textSetAt).truncatingRemainder(dividingBy: cycle)
                let t = min(max(0, phase - hold), travel)
                newOffset = CGFloat(t) * speed
            }
        }
        if abs(newOffset - offset) > 0.2 || (newOffset == 0 && offset != 0) || (newOffset == overflow && offset != overflow) {
            offset = newOffset
            dirty = true
        }
        if karaoke != .off, let tl = timeline {
            // Every redraw also re-snapshots the status item for other displays' menu bars,
            // so karaoke progress alone redraws at most ~30 times a second.
            let sig = karaokeSignature(tl)
            if sig != lastKaraokeSig && (dirty || lastKaraokeSig == nil || now - lastKaraokeRedraw >= 1.0 / 32) {
                lastKaraokeSig = sig
                dirty = true
            }
        }
        if dirty { lastKaraokeRedraw = now }
        if prev != nil {
            if now - transitionStart >= effectiveDuration { prev = nil; pieces = nil }
            dirty = true
        }
        if dirty {
            updateMask(force: false)
            needsDisplay = true
        }
    }

    /// Changes whenever the karaoke drawing would change (so idle frames don't redraw).
    private func karaokeSignature(_ tl: LineTimeline) -> Int {
        if tl.unitOffsets.isEmpty {
            // A full point per step: the edge is a ~12 pt soft ramp, so this looks continuous
            // while redrawing far less often than every frame.
            return Int((charEdge(lay, tl, songTime) * 2).rounded())   // half-point steps
        }
        var full = 0, fading = 0.0
        for i in tl.unitOffsets.indices {
            let a = tl.unitAlpha(i, at: songTime)
            if a >= 1 { full += 1 } else if a > 0 { fading += a * Double(i + 1) }
        }
        return full * 1_000_000 + Int(fading * 1000)
    }

    /// Width of the soft lit/unlit boundary. With real per-character timing it is kept
    /// narrow, so it is clear which character is being sung.
    private func softEdge(_ tl: LineTimeline?) -> CGFloat {
        tl?.exact == true ? max(2, font.pointSize * 0.22) : max(6, font.pointSize * 0.9)
    }

    /// Center of the soft lit/unlit boundary (relative to the text origin) in 字 mode. It
    /// drifts by half the edge width over the line so nothing is lit at the start and
    /// everything is lit at the end.
    private func charEdge(_ l: TextLayout, _ tl: LineTimeline, _ t: Double) -> CGFloat {
        let pos = tl.position(at: t)
        return l.x(at: pos) + softEdge(tl) * CGFloat(pos / Double(max(1, tl.length)) - 0.5)
    }

    private func textX() -> CGFloat {
        let overflow = lay.size.width - innerWidth
        if overflow > 0 { return pad - offset }
        return centered ? (bounds.width - lay.size.width) / 2 : pad
    }

    private var lastMaskState: (Bool, Bool, CGFloat)?
    private func updateMask(force: Bool) {
        let overflow = max(0, lay.size.width - innerWidth)
        let left = overflow > 0 && offset > 0.5
        let right = overflow > 0 && offset < overflow - 0.5
        let state = (left, right, bounds.width)
        if !force, let l = lastMaskState, l == state { return }
        lastMaskState = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        let f = NSNumber(value: Double(min(0.45, fade / max(1, bounds.width))))
        let p = NSNumber(value: Double(pad / max(1, bounds.width)))
        let clear = NSColor.clear.cgColor, black = NSColor.black.cgColor
        fadeMask.colors = [left ? clear : black, black, black, right ? clear : black]
        fadeMask.locations = [p, NSNumber(value: p.doubleValue + f.doubleValue),
                              NSNumber(value: 1 - p.doubleValue - f.doubleValue), NSNumber(value: 1 - p.doubleValue)]
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        let base: CGFloat = dimmed ? 0.5 : 1
        let x = textX()
        guard let p = prev else {
            drawLine(lay, timeline, songTime, x: x, alpha: base)
            return
        }
        let raw = CGFloat(min(1, max(0, (frameTime - transitionStart) / effectiveDuration)))
        let e = 1 - pow(1 - raw, 3)   // ease-out
        let shift: CGFloat = 5
        switch effect {
        case .none:
            drawLine(lay, timeline, songTime, x: x, alpha: base)
        case .fade:
            drawLine(p.layout, p.timeline, p.time, x: p.x, alpha: base * (1 - e))
            drawLine(lay, timeline, songTime, x: x, alpha: base * e)
        case .slideUp:
            drawLine(p.layout, p.timeline, p.time, x: p.x, dy: e * shift, alpha: base * (1 - e))
            drawLine(lay, timeline, songTime, x: x, dy: -(1 - e) * shift, alpha: base * e)
        case .slideDown:
            drawLine(p.layout, p.timeline, p.time, x: p.x, dy: -e * shift, alpha: base * (1 - e))
            drawLine(lay, timeline, songTime, x: x, dy: (1 - e) * shift, alpha: base * e)
        case .scale:
            drawLine(p.layout, p.timeline, p.time, x: p.x, alpha: base * (1 - e), scale: 1 + 0.06 * e)
            drawLine(lay, timeline, songTime, x: x, alpha: base * e, scale: 0.9 + 0.1 * e)
        case .shatter:
            // The old line crumbles into confetti that blows away to the upper right; once
            // most of it is gone the new line slides up (as in 上滑).
            if pieces == nil { pieces = makePieces(p) }
            drawShatter(min(1, raw / 0.72), alpha: base)
            let s = min(1, max(0, (raw - 0.5) / 0.5))
            if s > 0 {
                let es = 1 - pow(1 - s, 3)
                drawLine(lay, timeline, songTime, x: x, dy: -(1 - es) * shift, alpha: base * es)
            }
        case .typewriter:
            // The new line types over the old one, which stays visible right of the cursor.
            let cursor = typewriterCursor(lay, raw, x0: x)
            drawLine(p.layout, p.timeline, p.time, x: p.x, alpha: base * (1 - e), hideLeftOf: cursor.x1)
            drawLine(lay, timeline, songTime, x: x, alpha: base, typed: raw)
        }
    }

    // MARK: shatter (雪花)

    private struct Piece {
        let image: CGImage
        let rect: CGRect       // where the piece sits in the view
        let delay: CGFloat     // when it breaks loose, as a fraction of the shatter phase
        let life: CGFloat      // how long it flies, same unit
        let dx, dy: CGFloat    // total drift (to the right and up)
        let spin: CGFloat      // radians turned over its flight
        let flips: CGFloat     // paper-like flips over its flight
        let phase: CGFloat
        let nudge: CGFloat     // little shake just before it breaks loose
    }
    private var pieces: [Piece]?

    /// Small deterministic random numbers, so a line always shatters the same way.
    private struct SplitMix {
        var state: UInt64
        mutating func next() -> CGFloat {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return CGFloat((z ^ (z >> 31)) >> 11) / CGFloat(1 << 53)
        }
    }

    /// Renders the outgoing line once and cuts it into ~3 pt confetti, keeping only pieces
    /// that contain ink.
    private func makePieces(_ p: Snapshot) -> [Piece] {
        let scale = window?.backingScaleFactor ?? 2
        let w = Int((bounds.width * scale).rounded(.up)), h = Int((bounds.height * scale).rounded(.up))
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        drawLine(p.layout, p.timeline, p.time, x: p.x, alpha: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let image = ctx.makeImage(), let data = ctx.data else { return [] }
        let bytes = data.assumingMemoryBound(to: UInt8.self), bpr = ctx.bytesPerRow

        let cell: CGFloat = 3
        var found: [(CGRect, CGImage)] = []
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        let cols = Int((bounds.width / cell).rounded(.up)), rows = Int((bounds.height / cell).rounded(.up))
        for r in 0..<rows {
            for c in 0..<cols {
                let rect = CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell).intersection(bounds)
                // Bitmap rows run top-down; view y runs bottom-up.
                let x0 = Int(rect.minX * scale), x1 = min(w, Int((rect.maxX * scale).rounded(.up)))
                let y0 = max(0, Int(((bounds.height - rect.maxY) * scale).rounded(.down)))
                let y1 = min(h, Int(((bounds.height - rect.minY) * scale).rounded(.up)))
                guard x1 > x0, y1 > y0 else { continue }
                var ink = false
                scan: for y in y0..<y1 {
                    for x in x0..<x1 where bytes[y * bpr + x * 4 + 3] > 24 { ink = true; break scan }
                }
                guard ink, let crop = image.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) else { continue }
                let shown = CGRect(x: CGFloat(x0) / scale, y: bounds.height - CGFloat(y1) / scale,
                                   width: CGFloat(x1 - x0) / scale, height: CGFloat(y1 - y0) / scale)
                found.append((shown, crop))
                minX = min(minX, shown.midX); maxX = max(maxX, shown.midX)
            }
        }
        var rng = SplitMix(state: UInt64(bitPattern: Int64(lineID)) ^ 0xC0FFEE)
        let span = max(1, maxX - minX)
        return found.map { rect, crop in
            // Crumbles from left to right, with some randomness so it looks torn, not wiped.
            let delay = 0.36 * (rect.midX - minX) / span + rng.next() * 0.14
            let life = min(1 - delay, 0.45 + rng.next() * 0.2)
            return Piece(image: crop, rect: rect, delay: delay, life: life,
                         dx: 24 + rng.next() * 46, dy: 7 + rng.next() * 16,
                         spin: (rng.next() * 2 - 1) * 3.5, flips: 0.6 + rng.next() * 1.6,
                         phase: rng.next() * 2 * .pi, nudge: (rng.next() * 2 - 1) * 0.5)
        }
    }

    /// `sh` is progress through the shatter phase, 0…1.
    private func drawShatter(_ sh: CGFloat, alpha base: CGFloat) {
        guard let pieces, let ctx = NSGraphicsContext.current?.cgContext else { return }
        for pc in pieces {
            let q = (sh - pc.delay) / max(0.01, pc.life)
            if q >= 1 { continue }
            ctx.saveGState()
            if q <= 0 {
                // Still in place; trembles a little right before it breaks loose.
                let shake = q > -0.15 ? (1 + q / 0.15) * pc.nudge : 0
                ctx.setAlpha(base)
                ctx.draw(pc.image, in: pc.rect.offsetBy(dx: shake, dy: -shake * 0.5))
            } else {
                let m = pow(q, 1.6)   // blown away, gathering speed
                let cx = pc.rect.midX + pc.dx * m
                let cy = pc.rect.midY + pc.dy * m + sin(q * .pi * 2 + pc.phase) * 1.2 * q
                let size = 1 - 0.35 * q
                ctx.setAlpha(base * pow(1 - q, 1.3))
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: pc.spin * q)
                ctx.scaleBy(x: size * max(0.15, abs(cos(pc.flips * q * 2 * .pi + pc.phase))), y: size)
                ctx.draw(pc.image, in: CGRect(x: -pc.rect.width / 2, y: -pc.rect.height / 2,
                                              width: pc.rect.width, height: pc.rect.height))
            }
            ctx.restoreGState()
        }
    }

    /// Draws one line. Karaoke and typewriter effects are applied as alpha masks
    /// (destination-in) over the text inside a transparency layer.
    private func drawLine(_ l: TextLayout, _ tl: LineTimeline?, _ t: Double, x: CGFloat, dy: CGFloat = 0,
                          alpha: CGFloat, scale: CGFloat = 1, typed: CGFloat? = nil, hideLeftOf: CGFloat? = nil) {
        guard alpha > 0.004, !l.text.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if scale != 1 {
            let v0 = max(x, pad), v1 = min(x + l.size.width, bounds.width - pad)
            let cx = v1 > v0 ? (v0 + v1) / 2 : bounds.midX
            ctx.translateBy(x: cx, y: bounds.midY)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -cx, y: -bounds.midY)
        }
        ctx.setAlpha(alpha)
        let backing = window?.backingScaleFactor ?? 2
        let y = (((bounds.height - l.size.height) / 2 + dy) * backing).rounded() / backing
        ctx.setFillColor(labelColor())
        let kara = karaoke != .off ? tl : nil
        guard kara != nil || typed != nil || hideLeftOf != nil else {
            l.draw(in: ctx, at: CGPoint(x: x, y: y))
            return
        }
        ctx.beginTransparencyLayer(in: bounds.insetBy(dx: -2, dy: -2), auxiliaryInfo: nil)
        l.draw(in: ctx, at: CGPoint(x: x, y: y))
        ctx.setBlendMode(.destinationIn)
        ctx.setFillColor(black)
        if let kara { karaokeMask(ctx, l, kara, t, x0: x) }
        if let typed { typewriterMask(ctx, l, typed, x0: x) }
        if let h = hideLeftOf { fill(ctx, 0, -10_000, h) }
        ctx.endTransparencyLayer()
    }

    private func fill(_ ctx: CGContext, _ a: CGFloat, _ x1: CGFloat, _ x2: CGFloat) {
        guard x2 > x1 else { return }
        ctx.setAlpha(a)
        ctx.fill(CGRect(x: x1, y: bounds.minY - 20, width: x2 - x1, height: bounds.height + 40))
    }

    private func gradient(to a: CGFloat) -> CGGradient {
        if let g = gradients[a] { return g }
        let g = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                           colorComponents: [0, 1, 0, a], locations: [0, 1], count: 2)!
        gradients[a] = g
        return g
    }

    /// Sung part at full strength, the rest dimmed (逐字高亮) or hidden (逐字浮现).
    /// A translation after the original is shown at a fixed secondary strength.
    private func karaokeMask(_ ctx: CGContext, _ l: TextLayout, _ tl: LineTimeline, _ t: Double, x0: CGFloat) {
        let dimA: CGFloat = karaoke == .highlight ? 0.38 : 0
        let n = min(tl.length, l.length)
        let origEnd = x0 + l.xs[n]
        let big: CGFloat = 10_000
        fill(ctx, l.length > n ? 0.6 : 1, origEnd, big)
        if tl.unitOffsets.isEmpty {
            let g = softEdge(tl)
            let c = x0 + charEdge(l, tl, t)
            let a0 = c - g / 2, a1 = c + g / 2
            fill(ctx, 1, -big, min(a0, origEnd))
            if a0 < origEnd {
                ctx.saveGState()
                ctx.setAlpha(1)
                ctx.clip(to: CGRect(x: a0, y: bounds.minY - 20, width: min(a1, origEnd) - a0, height: bounds.height + 40))
                ctx.drawLinearGradient(gradient(to: dimA), start: CGPoint(x: a0, y: 0), end: CGPoint(x: a1, y: 0), options: [])
                ctx.restoreGState()
            }
            fill(ctx, dimA, a1, origEnd)
        } else {
            let us = tl.unitOffsets
            for i in us.indices {
                let u1 = i == 0 ? -big : x0 + l.xs[min(us[i], n)]
                let u2 = i + 1 < us.count ? x0 + l.xs[min(us[i + 1], n)] : origEnd
                let a = CGFloat(tl.unitAlpha(i, at: t))
                fill(ctx, dimA + (1 - dimA) * a, u1, u2)
            }
        }
    }

    /// The character being typed at fraction `f` of the typewriter transition: its view x
    /// range and how far it has appeared. Characters appear one after another across the
    /// visible width.
    private func typewriterCursor(_ l: TextLayout, _ f: CGFloat, x0: CGFloat) -> (x0: CGFloat, x1: CGFloat, alpha: CGFloat) {
        let b = l.boundaries
        guard b.count >= 2 else { return (x0, x0, 1) }
        let visL = max(0, pad - x0), visR = min(l.size.width, bounds.width - pad - x0)
        let r = visL + min(1, max(0, f)) * max(0, visR - visL)
        var lo = 0, hi = b.count - 2   // last grapheme starting at or before r
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if l.xs[b[mid]] <= r { lo = mid } else { hi = mid - 1 }
        }
        let xa = l.xs[b[lo]], xb = l.xs[b[lo + 1]]
        let frac = xb > xa ? min(1, (r - xa) / (xb - xa) * 2) : 1
        return (x0 + xa, x0 + xb, frac)
    }

    private func typewriterMask(_ ctx: CGContext, _ l: TextLayout, _ f: CGFloat, x0: CGFloat) {
        let c = typewriterCursor(l, f, x0: x0)
        fill(ctx, 1, -10_000, c.x0)
        fill(ctx, c.alpha, c.x0, c.x1)
        fill(ctx, 0, c.x1, 10_000)
    }
}

// MARK: - Slider row inside the menu

final class SliderMenuView: NSView {
    private let label = NSTextField(labelWithString: "")
    private let slider: NSSlider
    private let format: (Double) -> String
    private let onChange: (_ value: Double, _ finished: Bool) -> Void

    init(min: Double, max: Double, value: Double, format: @escaping (Double) -> String,
         onChange: @escaping (_ value: Double, _ finished: Bool) -> Void) {
        self.format = format
        self.onChange = onChange
        slider = NSSlider(value: value, minValue: min, maxValue: max, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 48))
        label.font = NSFont.menuFont(ofSize: 0)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 20, y: 26, width: 270, height: 18)
        slider.frame = NSRect(x: 18, y: 4, width: 248, height: 20)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(changed)
        addSubview(label)
        addSubview(slider)
        label.stringValue = format(value)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func changed() {
        let v = slider.doubleValue.rounded()
        label.stringValue = format(v)
        onChange(v, NSApp.currentEvent?.type == .leftMouseUp)
    }
}

// MARK: - App controller

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let lyricView = LyricView(frame: .zero)
    private let menu = NSMenu()
    private let bridge = MusicBridge()
    private let fetcher = LyricsFetcher()
    private let settings = Settings.shared

    private var pollTimer: Timer?
    private var renderTimer: Timer?

    // Playback state
    private var track: TrackInfo?
    private var playing = false
    private var anchorPos = 0.0
    private var anchorTime: CFTimeInterval = 0
    private var denied = false

    // Lyrics state
    private enum LyricsState { case none, loading, found(String), notFound }
    private var lyricsState = LyricsState.none
    private var raw: RawLyrics?
    private var lines: [LyricLine] = []
    private var linesVersion = 0
    private var fetchToken = 0

    // Karaoke timeline of the current line, rebuilt only when the line or its timing changes.
    private struct TimelineKey: Equatable {
        let version: Int, index: Int, unit: KaraokeUnit, start: Double, end: Double
    }
    private var timelineKey: TimelineKey?
    private var timeline: LineTimeline?

    private var collapsed: Bool? = nil

    func applicationDidFinishLaunching(_ note: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Shows lyrics in the menu bar")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "LyricsBar"
        statusItem.behavior = []
        if let button = statusItem.button {
            lyricView.frame = button.bounds
            lyricView.autoresizingMask = [.width, .height]
            button.addSubview(lyricView)
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        applyFont()
        lyricView.centered = settings.centered
        applyEffects()
        setCollapsed(true)

        pollTimer = Timer(timeInterval: 0.5, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        RunLoop.main.add(pollTimer!, forMode: .common)
        renderTimer = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(render), userInfo: nil, repeats: true)
        RunLoop.main.add(renderTimer!, forMode: .common)

        // Re-check the room right of the notch as other menu bar items come and go.
        let fitTimer = Timer(timeInterval: 2, target: self, selector: #selector(updateFitLimit), userInfo: nil, repeats: true)
        RunLoop.main.add(fitTimer, forMode: .common)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFitLimit),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        updateFitLimit()

        // Music broadcasts this on play / pause / skip — poll right away for snappy updates.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(poll), name: NSNotification.Name("com.apple.Music.playerInfo"), object: nil)
        poll()
    }

    // MARK: polling & timing

    @objc private func poll() {
        bridge.poll { [weak self] snap in self?.handle(snap) }
    }

    private func handle(_ snap: PlayerSnapshot) {
        switch snap {
        case .notRunning, .stopped:
            lastReport = nil
            stalled = false
            denied = false
            if track != nil { track = nil; resetLyrics() }
            playing = false
        case .denied:
            if !denied { NSLog("Cimu: not allowed to control Music") }
            denied = true
            track = nil
            playing = false
        case let .active(newTrack, isPlaying, pos, sampledAt):
            denied = false
            if newTrack.key == track?.key, newTrack != track, lines.isEmpty == false {
                track = newTrack   // same song, metadata filled in later (e.g. streaming duration)
            }
            if newTrack.key != track?.key {
                NSLog("Cimu: track \(newTrack.title) - \(newTrack.artist) [\(Int(newTrack.duration))s] at \(String(format: "%.1f", pos))s playing=\(isPlaying)")
                track = newTrack
                anchor(pos, sampledAt)
                playing = isPlaying
                loadLyrics(useCache: true)
            } else if isPlaying != playing {
                playing = isPlaying
                anchor(pos, sampledAt)
            } else if playing {
                let predicted = anchorPos + (sampledAt - anchorTime)
                let diff = pos - predicted
                if abs(diff) > 0.35 { anchor(pos, sampledAt) }       // seek
                else { anchorPos += diff * 0.2 }                       // gentle drift correction
            } else {
                anchor(pos, sampledAt)
            }

            // While a song is still loading Music says "playing" but the position doesn't
            // move. Freeze our clock until it really advances, otherwise the display bounces
            // between the title and the first line each time a poll pulls it back.
            let wasStalled = stalled
            let isNewTrack = lastReport?.key != newTrack.key
            if isPlaying, !isNewTrack, let last = lastReport {
                let elapsed = sampledAt - last.at
                stalled = elapsed > 0.2 && abs(pos - last.pos) < elapsed * 0.3
            } else {
                stalled = isPlaying   // a fresh track counts as loading until it advances
            }
            lastReport = (newTrack.key, pos, sampledAt)
            if stalled || wasStalled { anchor(pos, sampledAt) }   // resume exactly where it is
        }
    }

    private var stalled = false
    private var lastReport: (key: String, pos: Double, at: CFTimeInterval)?

    private func anchor(_ pos: Double, _ at: CFTimeInterval) {
        anchorPos = pos
        anchorTime = at
    }

    private func position(now: CFTimeInterval) -> Double {
        playing && !stalled ? anchorPos + (now - anchorTime) : anchorPos
    }

    // MARK: lyrics

    private func resetLyrics() {
        fetchToken += 1
        raw = nil
        lines = []
        linesVersion += 1
        lyricsState = .none
    }

    private func loadLyrics(useCache: Bool) {
        resetLyrics()
        guard let t = track else { return }
        lyricsState = .loading
        let token = fetchToken
        Task { [weak self] in
            guard let self else { return }
            let r = await self.fetcher.fetch(t, useCache: useCache)
            await MainActor.run {
                guard token == self.fetchToken else { return }
                self.raw = r
                self.rebuildLines()
                self.lyricsState = r.map { .found($0.source) } ?? .notFound
                let timed = self.lines.filter { !$0.words.isEmpty }.count
                NSLog("Cimu: lyrics \(r?.source ?? "not found") (\(self.lines.count) lines, \(timed) with word timing)")
            }
        }
    }

    private func rebuildLines() {
        linesVersion += 1
        guard let r = raw else { lines = []; return }
        lines = LRC.buildLines(lrc: r.lrc, tlrc: r.tlrc, lyricsfile: r.lyricsfile, krc: r.krc, showCredits: settings.showCredits)
    }

    // MARK: rendering

    private func setCollapsed(_ c: Bool) {
        guard c != collapsed else { return }
        collapsed = c
        guard let button = statusItem.button else { return }
        if c {
            statusItem.length = NSStatusItem.squareLength
            let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "词幕")
            img?.isTemplate = true
            button.image = img
            lyricView.isHidden = true
        } else {
            button.image = nil
            statusItem.length = effectiveWidth
            lyricView.isHidden = false
        }
    }

    @objc private func render() {
        guard let t = track else { setCollapsed(true); return }
        setCollapsed(false)
        let now = CACurrentMediaTime()
        let titleLine = t.artist.isEmpty ? t.title : "\(t.title) - \(t.artist)"

        guard !lines.isEmpty else {
            lyricView.update(text: titleLine, id: -1, scroll: .marquee, dimmed: !playing, now: now)
            return
        }

        let pos = position(now: now) + settings.offset(for: t.key)
        // Binary search for the last line whose time <= pos.
        var lo = 0, hi = lines.count - 1, idx = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= pos { idx = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        // An empty line marks a pause after a line is sung (interlude, end of song): keep showing
        // the line that was just sung, fully lit, until the next one starts. Same id, so no
        // transition plays. Before the first sung line, show the title.
        while idx >= 0 && lines[idx].text.isEmpty { idx -= 1 }
        guard idx >= 0 else {
            lyricView.update(text: titleLine, id: -1, scroll: .marquee, dimmed: !playing, now: now)
            return
        }

        let line = lines[idx]
        var text = line.text
        if settings.showTranslation, let tr = line.translation, !tr.isEmpty { text += "  \(tr)" }

        let start = line.time
        let end = idx + 1 < lines.count ? lines[idx + 1].time : max(start + 6, t.duration)
        let gap = max(0.5, end - start)
        // The singing usually stops a bit before the next line starts; across long
        // instrumental gaps, cap by an estimate of how long the words take to sing.
        // A source that knows when the line ends (lyricsfile, enhanced LRC) wins.
        let singDuration: Double
        if let e = line.end, e - start >= 0.3 {
            singDuration = min(e, end) - start
        } else if gap <= 8 {
            singDuration = gap * 0.92
        } else {
            singDuration = min(gap * 0.92, max(4, Self.estimatedSingTime(line.text) * 1.3))
        }
        if idx != lastLoggedLine && UserDefaults.standard.bool(forKey: "debug") {
            lastLoggedLine = idx
            NSLog("Cimu: [%.2f] line %d @%.2f: %@", pos, idx, start, text)
        }
        let key = TimelineKey(version: linesVersion, index: idx, unit: settings.karaokeUnit,
                              start: start, end: start + singDuration)
        if key != timelineKey {
            timelineKey = key
            timeline = Karaoke.timeline(text: line.text, words: line.words, start: start, end: start + singDuration,
                                        hasEnd: line.end != nil, unit: key.unit)
        }
        lyricView.update(text: text, id: idx, scroll: .synced(timeline, pos), dimmed: !playing, now: now)
    }
    private var lastLoggedLine = -1

    private static func estimatedSingTime(_ s: String) -> Double {
        var t = 0.0
        for u in s.unicodeScalars {
            if (0x3040...0x30FF).contains(u.value) || (0x3400...0x9FFF).contains(u.value) || (0xAC00...0xD7AF).contains(u.value) {
                t += 0.32
            } else if CharacterSet.letters.contains(u) {
                t += 0.07
            }
        }
        return t
    }

    private func applyFont() {
        let size = settings.fontSize
        lyricView.font = NSFont.menuBarFont(ofSize: size)
    }

    private func applyEffects() {
        lyricView.effect = settings.transition
        lyricView.transitionDuration = settings.transitionSpeed
        lyricView.karaoke = settings.karaoke
    }

    // MARK: menu

    private var pendingWidth: CGFloat?

    func menuDidClose(_ menu: NSMenu) {
        if let w = pendingWidth { pendingWidth = nil; setWidth(w) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if denied {
            let warn = item("⚠️ 需要允许 Cimu 控制「音乐」…", #selector(openAutomationSettings))
            menu.addItem(warn)
            menu.addItem(.separator())
        }

        if let t = track {
            let head = NSMenuItem(title: t.artist.isEmpty ? t.title : "\(t.title) — \(t.artist)", action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            let status: String
            switch lyricsState {
            case .none: status = ""
            case .loading: status = "正在搜索歌词…"
            case .found(let src): status = "歌词来源：\(src)"
            case .notFound: status = "未找到同步歌词"
            }
            if !status.isEmpty {
                let s = NSMenuItem(title: status, action: nil, keyEquivalent: "")
                s.isEnabled = false
                menu.addItem(s)
            }
            menu.addItem(item("重新搜索歌词", #selector(refetch)))
            menu.addItem(.separator())

            let off = settings.offset(for: t.key)
            let offHead = NSMenuItem(title: String(format: "本曲时间偏移：%+.1f 秒", off), action: nil, keyEquivalent: "")
            offHead.isEnabled = false
            menu.addItem(offHead)
            menu.addItem(item("歌词提前 0.2 秒", #selector(offsetEarlier)))
            menu.addItem(item("歌词延后 0.2 秒", #selector(offsetLater)))
            let reset = item("重置偏移", #selector(offsetReset))
            reset.isEnabled = abs(off) > 0.001
            menu.addItem(reset)
            menu.addItem(.separator())
        } else if !denied {
            let idle = NSMenuItem(title: MusicBridge.isMusicRunning ? "「音乐」未在播放" : "「音乐」未运行", action: nil, keyEquivalent: "")
            idle.isEnabled = false
            menu.addItem(idle)
            menu.addItem(.separator())
        }

        // Width slider
        let widthItem = NSMenuItem()
        // Range ends at what currently fits, so the whole track is usable.
        let maxWidth = max(100, fitLimit ?? 900)
        widthItem.view = SliderMenuView(min: 60, max: maxWidth, value: Double(min(settings.width, maxWidth)),
                                        format: { [weak self] v in
                                            if let limit = self?.fitLimit, v > limit {
                                                return "显示宽度：\(Int(v)) pt（当前最多 \(Int(limit))）"
                                            }
                                            return "显示宽度：\(Int(v)) pt"
                                        },
                                        onChange: { [weak self] v, finished in
                                            // Resizing the item while dragging moves the open menu (and
                                            // the slider) under the cursor, so apply on release.
                                            if finished { self?.pendingWidth = nil; self?.setWidth(CGFloat(v)) }
                                            else { self?.pendingWidth = CGFloat(v) }
                                        })
        menu.addItem(widthItem)
        menu.addItem(item("输入精确宽度…", #selector(enterWidth)))

        // Font size
        let fontItem = NSMenuItem(title: "字号", action: nil, keyEquivalent: "")
        let fontMenu = NSMenu()
        let systemSize = Int(NSFont.menuBarFont(ofSize: 0).pointSize)
        for size in [0, 12, 13, 14, 15, 16, 17] where size != systemSize {
            let mi = item(size == 0 ? "\(systemSize)（系统默认）" : "\(size)", #selector(setFontSize(_:)))
            mi.tag = size
            mi.state = Int(settings.fontSize) == size ? .on : .off
            fontMenu.addItem(mi)
        }
        fontItem.submenu = fontMenu
        menu.addItem(fontItem)

        // Line transition + speed
        let transItem = NSMenuItem(title: "切换动画", action: nil, keyEquivalent: "")
        let transMenu = NSMenu()
        for e in TransitionEffect.allCases {
            let mi = item(e.title, #selector(setTransition(_:)))
            mi.representedObject = e.rawValue
            mi.state = settings.transition == e ? .on : .off
            transMenu.addItem(mi)
        }
        transMenu.addItem(.separator())
        transMenu.addItem(header("动画速度"))
        for (title, seconds) in Settings.transitionSpeeds {
            let mi = item(title, #selector(setTransitionSpeed(_:)))
            mi.representedObject = seconds
            mi.state = abs(settings.transitionSpeed - seconds) < 0.001 ? .on : .off
            mi.isEnabled = settings.transition != .none
            mi.indentationLevel = 1
            transMenu.addItem(mi)
        }
        transItem.submenu = transMenu
        menu.addItem(transItem)

        // Karaoke style + unit
        let karaItem = NSMenuItem(title: "逐字效果", action: nil, keyEquivalent: "")
        let karaMenu = NSMenu()
        for k in KaraokeStyle.allCases {
            let mi = item(k.title, #selector(setKaraoke(_:)))
            mi.representedObject = k.rawValue
            mi.state = settings.karaoke == k ? .on : .off
            karaMenu.addItem(mi)
        }
        karaMenu.addItem(.separator())
        karaMenu.addItem(header("显示单位"))
        for u in KaraokeUnit.allCases {
            let mi = item(u.title, #selector(setKaraokeUnit(_:)))
            mi.representedObject = u.rawValue
            mi.state = settings.karaokeUnit == u ? .on : .off
            mi.isEnabled = settings.karaoke != .off
            mi.indentationLevel = 1
            karaMenu.addItem(mi)
        }
        karaItem.submenu = karaMenu
        menu.addItem(karaItem)

        let centered = item("歌词居中", #selector(toggleCentered))
        centered.state = settings.centered ? .on : .off
        menu.addItem(centered)
        let trans = item("显示翻译（如有）", #selector(toggleTranslation))
        trans.state = settings.showTranslation ? .on : .off
        menu.addItem(trans)
        let credits = item("显示作词/作曲等信息", #selector(toggleCredits))
        credits.state = settings.showCredits ? .on : .off
        menu.addItem(credits)

        menu.addItem(.separator())
        let login = item("登录时启动", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("退出词幕", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = self
        return mi
    }

    private func header(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    private func setWidth(_ w: CGFloat) {
        settings.width = w
        applyLength()
    }

    // MARK: notch-aware width

    /// Widest the item can be and still fit right of the camera notch (nil = no limit).
    /// macOS hides a status item completely if it would run into the notch.
    private var fitLimit: CGFloat?

    private var effectiveWidth: CGFloat {
        guard let limit = fitLimit else { return settings.width }
        return min(settings.width, limit)
    }

    private func applyLength() {
        if collapsed == false, abs(statusItem.length - effectiveWidth) > 0.5 {
            statusItem.length = effectiveWidth
        }
    }

    @objc private func updateFitLimit() {
        guard let screen = NSScreen.screens.first, let aux = screen.auxiliaryTopRightArea,
              let window = statusItem.button?.window else {
            fitLimit = nil
            applyLength()
            return
        }
        // Lyrics take priority: items to our LEFT may be pushed into the notch (macOS hides
        // them). Only the items to our right, whose positions don't depend on our width,
        // limit how wide we can get. Our window is ~16 pt wider than its length, and macOS
        // hides an item whose left edge comes within ~20 pt of the notch (measured).
        let rightEdge = window.frame.maxX
        if window.isOnActiveSpace, window.occlusionState.contains(.visible) || rightEdge > aux.minX + 60 {
            fitLimit = max(40, (rightEdge - aux.minX - 38).rounded(.down))
        } else {
            fitLimit = 40   // we got hidden: shrink so macOS shows us again, re-measure next tick
        }
        applyLength()
    }

    @objc private func enterWidth() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "设置显示宽度"
        alert.informativeText = "输入菜单栏歌词区域的宽度（单位 pt，40–1200）。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = String(Int(settings.width))
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn, let v = Double(field.stringValue.trimmingCharacters(in: .whitespaces)) {
            setWidth(CGFloat(min(1200, max(40, v.rounded()))))
        }
    }

    @objc private func setFontSize(_ sender: NSMenuItem) {
        settings.fontSize = CGFloat(sender.tag)
        applyFont()
    }

    @objc private func toggleCentered() {
        settings.centered.toggle()
        lyricView.centered = settings.centered
    }

    @objc private func toggleTranslation() { settings.showTranslation.toggle() }

    @objc private func setTransition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let e = TransitionEffect(rawValue: raw) else { return }
        settings.transition = e
        applyEffects()
    }

    @objc private func setTransitionSpeed(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        settings.transitionSpeed = v
        applyEffects()
    }

    @objc private func setKaraoke(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let k = KaraokeStyle(rawValue: raw) else { return }
        settings.karaoke = k
        applyEffects()
    }

    @objc private func setKaraokeUnit(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let u = KaraokeUnit(rawValue: raw) else { return }
        settings.karaokeUnit = u   // render() rebuilds the timeline on the next frame
    }

    @objc private func toggleCredits() {
        settings.showCredits.toggle()
        rebuildLines()
    }

    @objc private func refetch() { loadLyrics(useCache: false) }

    private func shiftOffset(_ delta: Double?) {
        guard let t = track else { return }
        let v = delta.map { ((settings.offset(for: t.key) + $0) * 10).rounded() / 10 } ?? 0
        settings.setOffset(v, for: t.key)
    }
    @objc private func offsetEarlier() { shiftOffset(0.2) }
    @objc private func offsetLater() { shiftOffset(-0.2) }
    @objc private func offsetReset() { shiftOffset(nil) }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "无法更改登录项"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }

    @objc private func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

// MARK: - Entry point

#if !LYRICSBAR_TEST
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
