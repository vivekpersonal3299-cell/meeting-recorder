import AppKit
import AVFoundation
import EventKit
import ScreenCaptureKit
import ServiceManagement

let tool = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/Appitup/Meeting Recorder")
let notice = "Hi, I'm recording this call (video, audio and transcript) for my notes. Please tell me if you'd prefer I didn't."

struct Upcoming: Identifiable { let id: String; let title, link: String; let start, end: Date; let accepted: Bool }
enum MuteState { case unknown, live, muted }

@MainActor final class Controller: ObservableObject {
    let lib: Library
    @Published var status = "Ready"
    @Published var busy = false
    @Published var recording = false
    @Published var recTitle = ""
    @Published var startedAt = Date()
    @Published var levels: [Float] = [0, 0]
    @Published var mute = MuteState.unknown
    @Published var micOn = true
    @Published var upcoming: [Upcoming] = []
    @Published var perms: [Bool] = [false, false, false, false]
    @Published var error: String?
    @Published var lastSaved: URL?
    @Published var destination: URL?   // project chosen for the current recording
    private var recLink: String?
    let store = EKEventStore()
    private var rec: Recorder?, folder: URL?, winID: CGWindowID = 0, winTitle = ""
    private var cancelled = false, seenCall = false, missing = 0, ticking = false, asking = false
    private var handled = Set<String>(), queue: [URL] = [], working: Process?
    private var d: UserDefaults { .standard }

    init(_ l: Library) {
        lib = l; refreshPerms()
        guard !l.testing else { return }
        every(15) { $0.checkCalendar() }
        every(3) { $0.watch(); $0.refreshPerms() }
        every(0.15) { if let r = $0.rec { $0.levels = r.takeLevels() } }
        every(5) { $0.lib.scan() }
        checkCalendar()
    }
    private func every(_ s: Double, _ f: @escaping @MainActor (Controller) -> Void) {
        RunLoop.main.add(Timer(timeInterval: s, repeats: true) { [weak self] _ in MainActor.assumeIsolated { if let self { f(self) } } }, forMode: .common)
    }

    // MARK: permissions
    static let permInfo: [(String, String, String)] = [
        ("Screen Recording", "Records the Meet window and the call's sound.", "Privacy_ScreenCapture"),
        ("Microphone", "Records your side of the call.", "Privacy_Microphone"),
        ("Accessibility", "Clicks Join and notices when you are muted or leave.", "Privacy_Accessibility"),
        ("Calendar", "Finds your upcoming Meet calls.", "Privacy_Calendars")]
    func refreshPerms() {
        let p = [CGPreflightScreenCaptureAccess(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, AXIsProcessTrusted(), EKEventStore.authorizationStatus(for: .event) == .fullAccess]
        if p != perms { perms = p }
    }
    func request(_ i: Int) {
        Task {
            var settings = true
            switch i {
            case 0: CGRequestScreenCaptureAccess()
            case 1: if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio); settings = false }
            case 2: AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary); settings = false
            default: if EKEventStore.authorizationStatus(for: .event) == .notDetermined { _ = try? await store.requestFullAccessToEvents(); settings = false }
            }
            if settings { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(Controller.permInfo[i].2)")!) }
            refreshPerms(); checkCalendar()
        }
    }
    func relaunch() {
        guard !recording, !busy else { return }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run(); NSApp.terminate(nil)
    }

    // MARK: calendar
    func auto(_ u: Upcoming) -> Bool { (d.dictionary(forKey: "auto")?[u.id] as? Bool) ?? u.accepted }
    func setAuto(_ u: Upcoming, _ v: Bool) { var a = d.dictionary(forKey: "auto") ?? [:]; a[u.id] = v; d.set(a, forKey: "auto"); objectWillChange.send() }
    func checkCalendar() {
        guard perms[3] else { return }
        let now = Date()
        let evs = store.events(matching: store.predicateForEvents(withStart: now.addingTimeInterval(-300), end: now.addingTimeInterval(7 * 86400), calendars: nil))
        var out: [Upcoming] = [], seen = Set<String>()
        for e in evs where !e.isAllDay && e.status != .canceled {
            let me = e.attendees?.first { $0.isCurrentUser }
            if me?.participantStatus == .declined { continue }
            // Calendar text is untrusted: Meet.link returns only a canonical Meet address.
            guard let l = Meet.link(in: [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: "\n")) else { continue }
            let mine = e.organizer?.isCurrentUser == true
            let ok = mine || (me == nil ? !e.hasAttendees : me!.participantStatus == .accepted)
            let id = "\(l)|\(Int(e.startDate.timeIntervalSince1970))"
            if seen.insert(id).inserted { out.append(Upcoming(id: id, title: e.title ?? "Meeting", link: l, start: e.startDate, end: e.endDate, accepted: ok)) }
        }
        upcoming = out.sorted { $0.start < $1.start }
        guard !busy, !recording, !asking, !lib.testing else { return }
        if let u = upcoming.first(where: { $0.start < now.addingTimeInterval(60) && $0.start > now.addingTimeInterval(-300) && auto($0) && !handled.contains($0.id) }) { handled.insert(u.id); ask(u) }
    }
    private func ask(_ u: Upcoming) {
        asking = true; defer { asking = false }
        let a = NSAlert(); a.messageText = "Join and record “\(u.title)”?"
        a.informativeText = "Joins automatically in 45 seconds. Tell everyone they are being recorded."
        a.addButton(withTitle: "Join & record"); a.addButton(withTitle: "Join only"); a.addButton(withTitle: "Skip")
        let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26)), choices = [lib.root] + lib.folders
        for c in choices { pop.menu?.addItem(withTitle: (c == lib.root ? "" : "Project: ") + lib.label(c), action: nil, keyEquivalent: "") }
        pop.selectItem(at: choices.firstIndex(of: lib.project(u.link)) ?? 0); pop.setAccessibilityLabel("Project")
        a.accessoryView = pop
        let t = Timer(timeInterval: 45, repeats: false) { _ in MainActor.assumeIsolated { NSApp.stopModal(withCode: .alertFirstButtonReturn) } }
        RunLoop.main.add(t, forMode: .modalPanel)
        NSApp.activate(ignoringOtherApps: true); a.window.level = .floating
        a.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let r = a.runModal(); t.invalidate(); a.window.orderOut(nil)
        let dir = choices[max(0, pop.indexOfSelectedItem)]
        if r == .alertFirstButtonReturn { start(title: u.title, link: u.link, join: true, folder: dir) }
        else if r == .alertSecondButtonReturn { do { try Meet.open(u.link) } catch { self.error = error.localizedDescription } }
    }

    // MARK: recording
    func start(title: String, link: String?, join: Bool, folder dir: URL) {
        guard !busy, !recording else { return }
        guard CGPreflightScreenCaptureAccess() else { error = "Allow Screen Recording in Settings, then quit and reopen this app."; return }
        lib.setProject(link, dir); destination = dir; recLink = link
        busy = true; cancelled = false; status = "Waiting to enter the call…"
        Task {
            defer { busy = false }
            do {
                if join, let link { try Meet.open(link) }
                let code = link.map { String($0.suffix(12)) }
                var w: SCWindow?, joined = false
                for _ in 0..<300 {   // up to 15 min, including the host admitting you
                    if cancelled { status = "Ready"; return }
                    w = try await Meet.window(code: code)
                    if let w {
                        if !AXIsProcessTrusted() { joined = true; break }
                        let t = w.title ?? ""
                        let s = await Task.detached { Meet.inspect(title: t, pressJoin: join) }.value
                        if s.inCall { joined = true; break }
                        if s.pressedJoin { status = "Asked to join…" }
                    }
                    try await Task.sleep(for: .seconds(3))
                }
                guard joined, let w else { status = "Ready"; error = "Did not enter the call within 15 minutes. If you are in it, use “Record open Meet window”."; return }
                if cancelled { status = "Ready"; return }
                try await begin(title, w, destination ?? dir)
            } catch { status = "Ready"; lib.recordingURL = nil; self.error = error.localizedDescription }
        }
    }
    private func begin(_ title: String, _ w: SCWindow, _ dir: URL) async throws {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let u = dirURL(dir.appendingPathComponent("\(f.string(from: Date())) \(lib.clean(title))"))
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        micOn = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let r = try Recorder(url: u.appendingPathComponent("recording.mov"), useMic: micOn, audioOnly: d.bool(forKey: "audioOnly"))
        r.onStop = { e in Task { @MainActor in if self.rec === r { await self.finish(e?.localizedDescription ?? "ended") } } }
        lib.recordingURL = u
        try await r.start(window: w)
        rec = r; folder = u; winID = w.windowID; winTitle = w.title ?? ""; seenCall = false; missing = 0
        mute = .unknown; startedAt = Date(); recTitle = title; recording = true; status = "Recording"; lib.scan(); watch()
        NSSound(named: "Glass")?.play()
    }
    private func watch() {
        guard let r = rec, !ticking else { return }
        if !Meet.exists(winID) || Date().timeIntervalSince(startedAt) > 4 * 3600 { Task { await finish("ended") }; return }
        ticking = true; let t = winTitle
        Task {
            let s = await Task.detached { Meet.inspect(title: t, pressJoin: false) }.value
            ticking = false
            guard rec === r else { return }
            mute = s.muted == nil ? .unknown : s.muted! ? .muted : .live
            // Only a positive reading mutes; unknown keeps your voice.
            r.setMuted((d.object(forKey: "skipMuted") as? Bool ?? true) && s.muted == true)
            if s.inCall { seenCall = true; missing = 0 } else if seenCall { missing += 1 }
            if missing >= 20 { await finish("ended") }
        }
    }
    func stop() { cancelled = true; Task { await finish("stopped") } }
    func choose(_ u: URL) { destination = u; lib.setProject(recLink, u) }
    func finish(_ why: String) async {
        guard let r = rec, var u = folder else { return }
        rec = nil; folder = nil; recording = false; levels = [0, 0]; status = "Saving…"
        do { try await r.stop(); status = "Saved" } catch { status = "Ready"; self.error = "Saving: \(error.localizedDescription). Anything captured is kept in \(u.path)" }
        lib.recordingURL = nil
        // The file is closed now, so a project picked mid-call can take effect.
        if let dst = destination, dst != dirURL(u.deletingLastPathComponent()) {
            let to = dirURL(dst.appendingPathComponent(u.lastPathComponent))
            do { try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true); try FileManager.default.moveItem(at: u, to: to); u = to }
            catch { self.error = "Saved, but could not move it to \(lib.label(dst)): \(error.localizedDescription)" }
        }
        destination = nil; recLink = nil; lib.scan(); lastSaved = u
        if FileManager.default.fileExists(atPath: u.appendingPathComponent("recording.mov").path) { process(u) }
        lib.scan(); next()
    }

    // MARK: transcription, one at a time and never during a call
    func process(_ u: URL) { guard !lib.queued.contains(u) else { return }; lib.queued.insert(u); queue.append(u); lib.scan(); next() }
    private func next() {
        guard working == nil, !recording, !queue.isEmpty else { return }
        let u = queue.removeFirst()
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.qualityOfService = .utility
        p.arguments = [tool.appendingPathComponent("transcribe.py").path, u.path, d.string(forKey: "language") ?? "auto"]
        let log = u.appendingPathComponent("transcribe.log"); FileManager.default.createFile(atPath: log.path, contents: nil)
        p.standardError = try? FileHandle(forWritingTo: log)
        p.terminationHandler = { p in let c = p.terminationStatus; Task { @MainActor in
            self.working = nil; self.lib.queued.remove(u)
            if c == 0 { try? FileManager.default.removeItem(at: log) } else { self.error = "Transcription failed. The recording is safe; see transcribe.log in \(u.path)" }
            self.lib.scan(); self.next() } }
        do { try p.run(); working = p } catch { lib.queued.remove(u); self.error = error.localizedDescription }
        lib.scan()
    }

    func copyNotice() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(notice, forType: .string) }
    var loginOn: Bool { SMAppService.mainApp.status == .enabled }
    func setLogin(_ v: Bool) { do { if v { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { self.error = error.localizedDescription }; objectWillChange.send() }
}
