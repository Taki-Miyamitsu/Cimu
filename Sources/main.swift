// LyricsBar — shows synced Apple Music lyrics in the macOS menu bar.
// Fixed, user-set width; long lines scroll in step with the singing.

import Cocoa
import CryptoKit
import ServiceManagement

// MARK: - Settings

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    private init() {
        d.register(defaults: [
            "width": 180.0,
            "fontSize": 14.0,         // 0 = system menu bar font size (13)
            "showTranslation": false,
            "showCredits": false,
            "centered": true,
        ])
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
    private let queue = DispatchQueue(label: "lyricsbar.music")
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

struct LyricLine {
    let time: Double
    let text: String
    var translation: String?
}

enum LRC {
    private static let timeTag = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
    private static let wordTag = try! NSRegularExpression(pattern: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#)
    private static let offsetTag = try! NSRegularExpression(pattern: #"^\[offset:\s*([+-]?\d+)\s*\]"#, options: [.caseInsensitive])
    private static let creditPattern = try! NSRegularExpression(
        pattern: #"^\s*[^:：]{1,16}?\s*[:：]"#)
    private static let creditWords = ["作词", "作曲", "编曲", "制作", "词", "曲", "混音", "录音", "和声", "监制", "母带",
                                      "吉他", "贝斯", "鼓", "弦乐", "OP", "SP", "出品", "发行", "企划", "统筹",
                                      "Lyricist", "Composer", "Arranger", "Producer", "Written", "Mixing", "Mastering"]

    static func parse(_ s: String) -> [(time: Double, text: String)] {
        var out: [(time: Double, text: String)] = []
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
                let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let ss = Double(ns.substring(with: m.range(at: 2))) ?? 0
                var frac = 0.0
                if m.range(at: 3).location != NSNotFound {
                    let f = ns.substring(with: m.range(at: 3))
                    frac = (Double(f) ?? 0) / pow(10, Double(f.count))
                }
                times.append(mm * 60 + ss + frac)
                pos = m.range.location + m.range.length
            }
            guard !times.isEmpty else { continue }
            var text = ns.substring(from: pos)
            text = wordTag.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
            text = text.trimmingCharacters(in: .whitespaces)
            for t in times { out.append((max(0, t - globalOffset), text)) }
        }
        // Stable sort by time.
        return out.enumerated().sorted { a, b in
            a.element.time == b.element.time ? a.offset < b.offset : a.element.time < b.element.time
        }.map { $0.element }
    }

    static func isCredit(_ text: String) -> Bool {
        let ns = text as NSString
        guard creditPattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil else { return false }
        if text.contains(" : ") { return true }   // NetEase style "作词 : xxx"
        let head = text.split(whereSeparator: { $0 == ":" || $0 == "：" }).first.map(String.init) ?? ""
        return creditWords.contains { head.localizedCaseInsensitiveContains($0) }
    }

    static func buildLines(lrc: String, tlrc: String?, showCredits: Bool) -> [LyricLine] {
        var main = parse(lrc)
        if !showCredits { main = main.filter { !isCredit($0.text) } }
        var lines = main.map { LyricLine(time: $0.time, text: $0.text, translation: nil) }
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

// MARK: - Lyrics fetching (LRCLIB + NetEase), with disk cache

struct RawLyrics: Codable {
    let source: String
    let lrc: String
    let tlrc: String?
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
            .appendingPathComponent("LyricsBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    private func cacheURL(_ t: TrackInfo) -> URL {
        let h = SHA256.hash(data: Data("\(t.title)|\(t.artist)|\(Int(t.duration.rounded()))".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent(h + ".json")
    }

    func fetch(_ t: TrackInfo, useCache: Bool) async -> RawLyrics? {
        let url = cacheURL(t)
        if useCache, let data = try? Data(contentsOf: url), let r = try? JSONDecoder().decode(RawLyrics.self, from: data) {
            return r
        }
        var result = await search(t)
        if result == nil, let local = await localizedTrack(t) {
            // e.g. Music shows "Thinking of Someone - Pets Tseng" but the lyric sites
            // only know "一個人想著一個人 - 曾沛慈".
            NSLog("LyricsBar: retrying as \(local.title) - \(local.artist)")
            result = await search(local)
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
            req.setValue("LyricsBar/1.0 (macOS menu bar lyrics)", forHTTPHeaderField: "User-Agent")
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
        return RawLyrics(source: "LRCLIB", lrc: s, tlrc: nil)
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
            let cands = arr.compactMap { o -> (diff: Double, lrc: String)? in
                guard let s = o["syncedLyrics"] as? String, !s.isEmpty else { return nil }
                let d = (o["duration"] as? NSNumber)?.doubleValue ?? 0
                let diff = t.duration > 0 ? abs(d - t.duration) : 0
                guard diff <= maxDiff else { return nil }
                let name = Self.norm(Self.cleanTitle(o["trackName"] as? String ?? ""))
                let art = Self.norm(o["artistName"] as? String ?? "")
                let titleOK = !nTitle.isEmpty && (name == nTitle || name.contains(nTitle) || nTitle.contains(name) && !name.isEmpty)
                let artistOK = !nArtist.isEmpty && !art.isEmpty && (art.contains(nArtist) || nArtist.contains(art))
                guard artistOK || (titleOK && diff <= 1.5) else { return nil }
                return (diff, s)
            }.sorted { $0.diff < $1.diff }
            if let best = cands.first(where: { Self.isUsable(RawLyrics(source: "", lrc: $0.lrc, tlrc: nil)) }) {
                return RawLyrics(source: "LRCLIB", lrc: best.lrc, tlrc: nil)
            }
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
                guard artistMatch, dd <= 3 else { continue }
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

final class LyricView: NSView {
    enum Scroll {
        case synced(Double)   // 0…1 progress through the sung part of the line
        case marquee          // constant-speed loop, for titles / unsynced text
    }

    private var text = ""
    private var attr = NSAttributedString()
    private var textSize = NSSize.zero
    private var offset: CGFloat = 0
    private var textSetAt: CFTimeInterval = 0
    private var dimmed = false

    private var prev: (attr: NSAttributedString, size: NSSize, x: CGFloat)?
    private var transitionStart: CFTimeInterval = 0
    private let transitionDuration: CFTimeInterval = 0.22

    private let fadeMask = CAGradientLayer()
    private let pad: CGFloat = 4
    private let fade: CGFloat = 10

    var font: NSFont = NSFont.menuBarFont(ofSize: 0) { didSet { rebuildAttr(); needsDisplay = true } }
    var centered = false { didSet { needsDisplay = true } }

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

    private var innerWidth: CGFloat { max(1, bounds.width - pad * 2) }

    private func rebuildAttr() {
        attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        textSize = attr.size()
    }

    /// Called every frame by the controller.
    func update(text newText: String, scroll: Scroll, dimmed newDimmed: Bool, now: CFTimeInterval) {
        var dirty = false
        if newText != text {
            if !text.isEmpty {
                prev = (attr, textSize, textX())
                transitionStart = now
            }
            text = newText
            rebuildAttr()
            offset = 0
            textSetAt = now
            dirty = true
        }
        if newDimmed != dimmed { dimmed = newDimmed; dirty = true }

        let overflow = max(0, textSize.width - innerWidth)
        var newOffset: CGFloat = 0
        if overflow > 0 {
            switch scroll {
            case .synced(let p):
                // Keep the currently-sung point ~40% from the left edge.
                let sungX = CGFloat(p) * textSize.width
                newOffset = min(max(0, sungX - innerWidth * 0.4), overflow)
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
        if prev != nil {
            if now - transitionStart >= transitionDuration { prev = nil }
            dirty = true
        }
        if dirty {
            updateMask(force: false)
            needsDisplay = true
        }
    }

    private func textX() -> CGFloat {
        let overflow = textSize.width - innerWidth
        if overflow > 0 { return pad - offset }
        return centered ? (bounds.width - textSize.width) / 2 : pad
    }

    private var lastMaskState: (Bool, Bool, CGFloat)?
    private func updateMask(force: Bool) {
        let overflow = max(0, textSize.width - innerWidth)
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
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let baseAlpha: CGFloat = dimmed ? 0.5 : 1
        let now = CACurrentMediaTime()
        var e: CGFloat = 1
        if prev != nil {
            let t = min(1, (now - transitionStart) / transitionDuration)
            e = CGFloat(1 - pow(1 - t, 3))   // ease-out
        }
        let shift: CGFloat = 5

        // Fresh attributed strings so labelColor resolves for the current appearance.
        func draw(_ a: NSAttributedString, size: NSSize, x: CGFloat, dy: CGFloat, alpha: CGFloat) {
            let s = NSMutableAttributedString(attributedString: a)
            s.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: s.length))
            ctx.saveGState()
            ctx.setAlpha(alpha)
            let y = (bounds.height - size.height) / 2 + dy
            s.draw(at: NSPoint(x: x, y: y.rounded()))
            ctx.restoreGState()
        }

        if let p = prev {
            draw(p.attr, size: p.size, x: p.x, dy: e * shift, alpha: baseAlpha * (1 - e))
        }
        draw(attr, size: textSize, x: textX(), dy: -(1 - e) * shift, alpha: baseAlpha * e)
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
    private var fetchToken = 0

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
            if !denied { NSLog("LyricsBar: not allowed to control Music") }
            denied = true
            track = nil
            playing = false
        case let .active(newTrack, isPlaying, pos, sampledAt):
            denied = false
            if newTrack.key == track?.key, newTrack != track, lines.isEmpty == false {
                track = newTrack   // same song, metadata filled in later (e.g. streaming duration)
            }
            if newTrack.key != track?.key {
                NSLog("LyricsBar: track \(newTrack.title) - \(newTrack.artist) [\(Int(newTrack.duration))s] at \(String(format: "%.1f", pos))s playing=\(isPlaying)")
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
                NSLog("LyricsBar: lyrics \(r?.source ?? "not found") (\(self.lines.count) lines)")
            }
        }
    }

    private func rebuildLines() {
        guard let r = raw else { lines = []; return }
        lines = LRC.buildLines(lrc: r.lrc, tlrc: r.tlrc, showCredits: settings.showCredits)
    }

    // MARK: rendering

    private func setCollapsed(_ c: Bool) {
        guard c != collapsed else { return }
        collapsed = c
        guard let button = statusItem.button else { return }
        if c {
            statusItem.length = NSStatusItem.squareLength
            let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "LyricsBar")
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
            lyricView.update(text: titleLine, scroll: .marquee, dimmed: !playing, now: now)
            return
        }

        let pos = position(now: now) + settings.offset(for: t.key)
        // Binary search for the last line whose time <= pos.
        var lo = 0, hi = lines.count - 1, idx = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= pos { idx = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard idx >= 0 else {
            lyricView.update(text: titleLine, scroll: .marquee, dimmed: !playing, now: now)
            return
        }

        let line = lines[idx]
        var text = line.text.isEmpty ? "♪" : line.text
        if settings.showTranslation, let tr = line.translation, !tr.isEmpty { text += "  \(tr)" }

        let start = line.time
        let end = idx + 1 < lines.count ? lines[idx + 1].time : max(start + 6, t.duration)
        let gap = max(0.5, end - start)
        // The singing usually stops a bit before the next line starts; across long
        // instrumental gaps, cap by an estimate of how long the words take to sing.
        let singDuration: Double
        if gap <= 8 {
            singDuration = gap * 0.92
        } else {
            singDuration = min(gap * 0.92, max(4, Self.estimatedSingTime(text) * 1.3))
        }
        let p = min(1, max(0, (pos - start) / singDuration))
        if idx != lastLoggedLine && UserDefaults.standard.bool(forKey: "debug") {
            lastLoggedLine = idx
            NSLog("LyricsBar: [%.2f] line %d @%.2f: %@", pos, idx, start, text)
        }
        lyricView.update(text: text, scroll: .synced(p), dimmed: !playing, now: now)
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

    // MARK: menu

    private var pendingWidth: CGFloat?

    func menuDidClose(_ menu: NSMenu) {
        if let w = pendingWidth { pendingWidth = nil; setWidth(w) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if denied {
            let warn = item("⚠️ 需要允许 LyricsBar 控制「音乐」…", #selector(openAutomationSettings))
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
        menu.addItem(item("退出 LyricsBar", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = self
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
