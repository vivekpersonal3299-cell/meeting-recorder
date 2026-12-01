import AppKit
import AVFoundation
import SwiftUI

/// One spelling per folder: URL equality is sensitive to a trailing slash.
func dirURL(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path, isDirectory: true) }

struct Line: Codable, Identifiable, Equatable { var id = UUID(); var start, end: Double; var who, text: String
    enum CodingKeys: String, CodingKey { case start, end, who, text } }

struct Meta: Codable { var title: String?; var names: [String: String]? }

enum MState: Equatable { case ready, recording, transcribing, unfinished, failed }

struct Meeting: Identifiable, Equatable {
    let url: URL; var title: String; var date: Date; var names: [String: String]; var state: MState; var searchText: String
    var id: URL { url }
    var folder: URL { dirURL(url.deletingLastPathComponent()) }
    func file(_ n: String) -> URL { url.appendingPathComponent(n) }
    func has(_ n: String) -> Bool { FileManager.default.fileExists(atPath: file(n).path) }
    var media: URL? { ["video.mp4", "audio.m4a", "recording.mov"].first(where: has).map(file) }
    func name(_ who: String) -> String { names[who] ?? who }
}

func clock(_ t: Double, full: Bool = false) -> String {
    let s = Int(max(0, t)); return s >= 3600 || full ? String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
}

@MainActor final class Library: ObservableObject {
    @Published var meetings: [Meeting] = []
    @Published var folders: [URL] = []
    @Published var durations: [URL: Double] = [:]
    @Published var error: String?
    @Published private(set) var root: URL
    var recordingURL: URL?
    var queued = Set<URL>()
    let fm = FileManager.default
    let testing = ProcessInfo.processInfo.environment["MR_ROOT"] != nil

    init() {
        let def = NSHomeDirectory() + "/Documents/Appitup/Meetings"
        root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MR_ROOT"] ?? UserDefaults.standard.string(forKey: "root") ?? def)
        root = dirURL(root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        scan()
    }
    func setRoot(_ u: URL) { root = dirURL(u); if !testing { UserDefaults.standard.set(u.path, forKey: "root") }; scan() }

    func scan() {
        var ms: [Meeting] = [], fs: [URL] = []
        func walk(_ dir: URL, _ depth: Int) {
            let kids = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)) ?? []
            for k in kids {
                let v = try? k.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard v?.isDirectory == true, v?.isSymbolicLink != true else { continue }
                let u = dirURL(dir.appendingPathComponent(k.lastPathComponent))
                if ["recording.mov", "video.mp4", "audio.m4a", "transcript.json", "transcript.srt"].contains(where: { fm.fileExists(atPath: u.appendingPathComponent($0).path) }) { ms.append(load(u)) }
                else if u == recordingURL { ms.append(load(u)) }
                else if depth < 3 { fs.append(u); walk(u, depth + 1) }
            }
        }
        walk(root, 0)
        let sorted = ms.sorted { $0.date > $1.date }
        if sorted != meetings { meetings = sorted }
        let f = fs.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        if f != folders { folders = f }
        for m in sorted where durations[m.url] == nil && m.state != .recording {
            guard let media = m.media else { continue }
            durations[m.url] = 0
            Task { if let d = try? await AVURLAsset(url: media).load(.duration).seconds, d.isFinite { durations[m.url] = d } }
        }
    }
    private static let stamp: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f }()
    private func load(_ u: URL) -> Meeting {
        let n = u.lastPathComponent
        let date = Library.stamp.date(from: String(n.prefix(19)))
        let meta = (try? Data(contentsOf: u.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
        let fallback = date == nil ? n : String(n.dropFirst(20))
        let made = (try? u.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
        func has(_ f: String) -> Bool { fm.fileExists(atPath: u.appendingPathComponent(f).path) }
        let done = has("transcript.json") || has("transcript.srt")
        let state: MState = u == recordingURL ? .recording : isLocked(u) || queued.contains(u) ? .transcribing : done ? .ready : has("transcribe.log") ? .failed : .unfinished
        let t = meta?.title ?? (fallback.isEmpty ? n : fallback)
        var text = t
        if done { text += " " + ((try? String(contentsOf: u.appendingPathComponent(has("transcript.json") ? "transcript.json" : "transcript.srt"), encoding: .utf8)) ?? "") }
        text += " " + ((try? String(contentsOf: u.appendingPathComponent("notes.md"), encoding: .utf8)) ?? "")
        return Meeting(url: u, title: t, date: date ?? made, names: meta?.names ?? [:], state: state, searchText: text.lowercased())
    }
    /// A transcription may outlive the app: the script records its pid.
    private func isLocked(_ u: URL) -> Bool {
        guard let s = try? String(contentsOf: u.appendingPathComponent(".transcribing"), encoding: .utf8), let p = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), p > 1 else { return false }
        return kill(p, 0) == 0
    }
    func meeting(_ id: URL?) -> Meeting? { meetings.first { $0.id == id } }
    func attempt(_ f: () throws -> Void) { do { try f() } catch { self.error = error.localizedDescription }; scan() }

    // MARK: edits
    func clean(_ s: String) -> String {
        let t = String(s.map { "/:\\\n\r".contains($0) ? "-" : $0 }.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return t.isEmpty ? "Untitled" : t
    }
    func saveMeta(_ m: Meeting, title: String? = nil, names: [String: String]? = nil) {
        attempt { try JSONEncoder().encode(Meta(title: title ?? m.title, names: names ?? m.names)).write(to: m.file("meeting.json"), options: .atomic) }
        if names != nil, let now = meeting(m.id), now.state == .ready { saveLines(now, lines(now)) }
    }
    func move(_ m: Meeting, to dir: URL) -> URL? {
        guard m.state != .recording, m.state != .transcribing else { error = "Wait until this meeting has finished processing."; return nil }
        let dst = dirURL(dir.appendingPathComponent(m.url.lastPathComponent))
        guard dst != m.url else { return nil }
        attempt { try fm.moveItem(at: m.url, to: dst) }
        return fm.fileExists(atPath: dst.path) ? dst : nil
    }
    func trash(_ m: Meeting) {
        guard m.state != .recording, m.state != .transcribing else { error = "Wait until this meeting has finished processing."; return }
        attempt { try fm.trashItem(at: m.url, resultingItemURL: nil) }
    }
    @discardableResult func newFolder(_ n: String) -> URL? {
        let u = dirURL(root.appendingPathComponent(clean(n)))
        attempt { try fm.createDirectory(at: u, withIntermediateDirectories: false) }
        return folders.contains(u) ? u : nil
    }
    // MARK: projects (a project is a folder). Remembered per Meet link, so recurring calls file themselves.
    func rel(_ u: URL) -> String { u.path.hasPrefix(root.path + "/") ? String(u.path.dropFirst(root.path.count + 1)) : "" }
    func label(_ u: URL) -> String { u == root ? "Unfiled" : rel(u).replacingOccurrences(of: "/", with: " / ") }
    private var map: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: testing ? "projectsTest" : "projects") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: testing ? "projectsTest" : "projects"); objectWillChange.send() }
    }
    func project(_ link: String?) -> URL {
        guard let l = link, let p = map[l] else { return root }
        let u = dirURL(root.appendingPathComponent(p))
        return folders.contains(u) ? u : root
    }
    func setProject(_ link: String?, _ u: URL) { guard let l = link else { return }; map[l] = u == root ? nil : rel(u) }
    func renameFolder(_ u: URL, _ n: String) {
        if meetings.contains(where: { $0.url.path.hasPrefix(u.path + "/") && ($0.state == .recording || $0.state == .transcribing) }) { error = "A meeting in this folder is still being processed."; return }
        let dst = dirURL(u.deletingLastPathComponent().appendingPathComponent(clean(n))), old = rel(u)
        attempt {
            try fm.moveItem(at: u, to: dst)
            map = map.mapValues { $0 == old ? rel(dst) : $0.hasPrefix(old + "/") ? rel(dst) + $0.dropFirst(old.count) : $0 }
        }
    }

    // MARK: transcript
    func lines(_ m: Meeting) -> [Line] {
        if let d = try? Data(contentsOf: m.file("transcript.json")), let l = try? JSONDecoder().decode([Line].self, from: d) { return l }
        guard let s = try? String(contentsOf: m.file("transcript.srt"), encoding: .utf8) else { return [] }
        func sec(_ x: Substring) -> Double {
            let p = x.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
            return p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : 0
        }
        return s.components(separatedBy: "\n\n").compactMap { b in
            let r = b.split(separator: "\n", omittingEmptySubsequences: true)
            guard r.count >= 3, let a = r[1].range(of: "-->") else { return nil }
            let body = r[2...].joined(separator: " ")
            let who = body.hasPrefix("You: ") ? "You" : "Others"
            return Line(start: sec(r[1][..<a.lowerBound]), end: sec(r[1][a.upperBound...]), who: who, text: body.hasPrefix(who + ": ") ? String(body.dropFirst(who.count + 2)) : body)
        }
    }
    func saveLines(_ m: Meeting, _ l: [Line]) {
        attempt {
            // Keep the machine-made transcript the first time anything is changed.
            for n in ["transcript.srt", "transcript.md"] where m.has(n) && !m.has("original-" + n) { try fm.copyItem(at: m.file(n), to: m.file("original-" + n)) }
            let e = JSONEncoder(); e.outputFormatting = .withoutEscapingSlashes
            try e.encode(l).write(to: m.file("transcript.json"), options: .atomic)
            try markdown(m, l).write(to: m.file("transcript.md"), atomically: true, encoding: .utf8)
            func ts(_ t: Double) -> String { clock(t, full: true) + String(format: ",%03d", Int((t * 1000).rounded(.down)) % 1000) }
            try l.enumerated().map { "\($0 + 1)\n\(ts($1.start)) --> \(ts($1.end))\n\(m.name($1.who)): \($1.text)\n" }.joined(separator: "\n").write(to: m.file("transcript.srt"), atomically: true, encoding: .utf8)
        }
    }
    func markdown(_ m: Meeting, _ l: [Line]) -> String {
        "# \(m.title)\n\n" + (l.isEmpty ? "_No speech detected._" : l.map { "**[\(clock($0.start, full: true))] \(m.name($0.who)):** \($0.text)" }.joined(separator: "\n\n")) + "\n"
    }
    func plain(_ m: Meeting, _ l: [Line]) -> String {
        "\(m.title)\n\(m.date.formatted(date: .long, time: .shortened))\n\n" + l.map { "[\(clock($0.start, full: true))] \(m.name($0.who)): \($0.text)" }.joined(separator: "\n\n") + "\n"
    }
    func rich(_ m: Meeting, _ l: [Line]) -> NSAttributedString {
        let o = NSMutableAttributedString()
        func add(_ s: String, _ f: NSFont, _ c: NSColor = .black) { o.append(NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])) }
        let g = NSColor(white: 0.4, alpha: 1)
        add(m.title + "\n", .boldSystemFont(ofSize: 20)); add(m.date.formatted(date: .long, time: .shortened) + "\n\n", .systemFont(ofSize: 11), g)
        for x in l { add("\(clock(x.start, full: true))  ", .systemFont(ofSize: 10), g); add(m.name(x.who) + ": ", .boldSystemFont(ofSize: 11)); add(x.text + "\n\n", .systemFont(ofSize: 11)) }
        return o
    }
    func exportData(_ m: Meeting, _ kind: String, to u: URL) throws {
        let l = lines(m)
        switch kind {
        case "docx":
            let r = rich(m, l)
            try r.data(from: NSRange(location: 0, length: r.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]).write(to: u, options: .atomic)
        case "pdf":
            let info = NSPrintInfo(); info.paperSize = NSSize(width: 595, height: 842)
            info.topMargin = 50; info.bottomMargin = 50; info.leftMargin = 50; info.rightMargin = 50
            info.isVerticallyCentered = false; info.horizontalPagination = .fit; info.verticalPagination = .automatic
            info.jobDisposition = .save; info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = u
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 495, height: 100)); tv.textStorage?.setAttributedString(rich(m, l)); tv.sizeToFit()
            let op = NSPrintOperation(view: tv, printInfo: info); op.showsPrintPanel = false; op.showsProgressPanel = false
            guard op.run() else { throw CocoaError(.fileWriteUnknown) }
        default: try plain(m, l).write(to: u, atomically: true, encoding: .utf8)
        }
    }
    func export(_ m: Meeting, _ kind: String) {
        let p = NSSavePanel(); p.nameFieldStringValue = clean(m.title) + "." + kind
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try exportData(m, kind, to: u) } catch { self.error = error.localizedDescription }
    }
}
