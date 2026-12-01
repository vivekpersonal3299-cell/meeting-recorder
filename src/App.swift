import AppKit
import AVKit
import CoreText
import SwiftUI

extension Color {
    init(hex: UInt32) { self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
    static let violet = Color(hex: 0x7b61ff), blue2 = Color(hex: 0x4c8dff), lime = Color(hex: 0xc9f45b), ink = Color(hex: 0x080c1c)
    static func dyn(_ l: UInt32, _ d: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in NSColor(Color(hex: a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l)) })
    }
    static let page = dyn(0xffffff, 0x080c1c), side = dyn(0xf5f7ff, 0x10172f), card = dyn(0xf5f7ff, 0x10172f), rule = dyn(0xe3e6f3, 0x1a2344), dim = dyn(0x4a4f63, 0xa3aac4)
}
func display(_ s: CGFloat) -> Font { NSFont(name: "BricolageGrotesque-ExtraBold", size: s) != nil ? .custom("BricolageGrotesque-ExtraBold", size: s) : .system(size: s, weight: .heavy) }
let brandGradient = LinearGradient(colors: [.violet, .blue2], startPoint: .topLeading, endPoint: .bottomTrailing)

struct LimeButton: ButtonStyle {
    @Environment(\.isEnabled) var on
    func makeBody(configuration c: Configuration) -> some View {
        c.label.font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.ink).padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color.lime.opacity(on ? (c.isPressed ? 0.75 : 1) : 0.4), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var controller: Controller?
    func applicationDidFinishLaunching(_ n: Notification) {
        if let u = Bundle.main.url(forResource: "Bricolage", withExtension: "woff2") { CTFontManagerRegisterFontsForURL(u as CFURL, .process, nil) }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        guard let c = controller, MainActor.assumeIsolated({ c.recording }) else { return .terminateNow }
        Task { @MainActor in await c.finish("stopped"); a.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main struct MeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject var lib: Library
    @StateObject var ctl: Controller
    init() { let l = Library(); _lib = StateObject(wrappedValue: l); _ctl = StateObject(wrappedValue: Controller(l)) }
    var body: some Scene {
        Window("Meeting Recorder", id: "main") {
            Root().environmentObject(lib).environmentObject(ctl).frame(minWidth: 1020, minHeight: 620).tint(.violet)
                .onAppear { delegate.controller = ctl }
        }.defaultSize(width: 1240, height: 780).defaultLaunchBehavior(.presented)
        MenuBarExtra { MenuItems().environmentObject(ctl) } label: { Text(ctl.recording ? "🔴 REC" : "⏺") }
    }
}
struct MenuItems: View {
    @EnvironmentObject var ctl: Controller
    @Environment(\.openWindow) var open
    var body: some View {
        Text(ctl.status)
        Button("Open Meeting Recorder") { open(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        if ctl.recording || ctl.busy { Button("Stop recording") { ctl.stop() } }
        Button("Copy recording notice") { ctl.copyNotice() }
        Divider(); Button("Quit") { NSApp.terminate(nil) }
    }
}

enum Place: Hashable { case all, upcoming, unfiled, folder(URL), settings }

struct Root: View {
    @EnvironmentObject var lib: Library
    @EnvironmentObject var ctl: Controller
    @State var place: Place = ProcessInfo.processInfo.environment["MR_PLACE"] == "settings" ? .settings : ProcessInfo.processInfo.environment["MR_PLACE"] == "upcoming" ? .upcoming : ProcessInfo.processInfo.environment["MR_FOLDER"].map { .folder(dirURL(URL(fileURLWithPath: $0))) } ?? .all
    @State var selected: URL?
    @State var search = ProcessInfo.processInfo.environment["MR_SEARCH"] ?? ""
    var body: some View {
        HStack(spacing: 0) {
            Sidebar(place: $place, selected: $selected).frame(width: 232).background(Color.side)
            Rectangle().fill(Color.rule).frame(width: 1)
            switch place {
            case .upcoming: UpcomingView()
            case .settings: SettingsView()
            default:
                ListPane(place: place, selected: $selected, search: $search).frame(width: 300)
                Rectangle().fill(Color.rule).frame(width: 1)
                if let m = lib.meeting(selected) { Detail(m: m, selected: $selected, query: search).id(m.id) }
                else { Empty(icon: "waveform", title: "Choose a meeting", text: "Its video, transcript and notes appear here.") }
            }
        }
        .background(Color.page)
        .onAppear { if selected == nil { selected = lib.meetings.first?.id } }
        .onChange(of: place) { _, p in   // show a meeting from the project just opened
            let here: URL
            switch p { case .folder(let f): here = f; case .unfiled: here = lib.root; default: return }
            if lib.meeting(selected)?.folder != here { selected = lib.meetings.first { $0.folder == here }?.id }
        }
        .onChange(of: ctl.lastSaved) { _, u in if let u { place = .all; selected = u } }
        .alert("Meeting Recorder", isPresented: Binding(get: { ctl.error != nil || lib.error != nil }, set: { if !$0 { ctl.error = nil; lib.error = nil } })) { Button("OK") {} } message: { Text(ctl.error ?? lib.error ?? "") }
    }
}
struct Empty: View {
    let icon, title, text: String
    var body: some View {
        VStack(spacing: 10) { Image(systemName: icon).font(.system(size: 34)).foregroundStyle(brandGradient); Text(title).font(display(20)); Text(text).foregroundStyle(Color.dim).multilineTextAlignment(.center) }
            .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Project menu with inline creation; used everywhere a call can be joined.
struct ProjectPicker: View {
    @EnvironmentObject var lib: Library
    let current: URL
    let pick: (URL) -> Void
    @State var naming = false
    @State var name = ""
    var body: some View {
        if naming {
            HStack {
                TextField("New project name", text: $name).textFieldStyle(.roundedBorder).frame(minWidth: 120).onSubmit(create)
                Button("Create", action: create).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button { naming = false } label: { Image(systemName: "xmark") }.accessibilityLabel("Cancel new project")
            }
        } else {
            Menu {
                Button("Unfiled") { pick(lib.root) }
                ForEach(lib.folders, id: \.self) { f in Button(lib.label(f)) { pick(f) } }
                Divider(); Button("New project…") { name = ""; naming = true }
            } label: { Label(current == lib.root ? "Choose project" : lib.label(current), systemImage: "folder") }
        }
    }
    func create() { if let u = lib.newFolder(name) { pick(u) }; naming = false }
}

// MARK: sidebar
struct Sidebar: View {
    @EnvironmentObject var lib: Library
    @EnvironmentObject var ctl: Controller
    @Binding var place: Place
    @Binding var selected: URL?
    @State var showRecord = false
    @State var naming = false
    @State var renaming: URL?
    @State var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if let i = NSImage(named: "icon") { Image(nsImage: i).resizable().frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 7)) }
                VStack(alignment: .leading, spacing: 0) { Text("appitup").font(display(16)); Text("Meeting Recorder").font(.system(size: 11)).foregroundStyle(Color.dim) }
            }.padding(.horizontal, 14).padding(.vertical, 14)
            Group {
                if ctl.recording { RecCard() }
                else if ctl.busy {
                    VStack(alignment: .leading, spacing: 8) { HStack { ProgressView().controlSize(.small); Text(ctl.status).font(.system(size: 12)) }; Button("Cancel") { ctl.stop() } }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.page, in: RoundedRectangle(cornerRadius: 11))
                } else {
                    Button { showRecord = true } label: { Label("Record a meeting", systemImage: "record.circle.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(LimeButton()).popover(isPresented: $showRecord, arrowEdge: .trailing) { RecordForm(shown: $showRecord, folder: { if case .folder(let u) = place { return u }; return lib.root }()) }
                }
            }.padding(.horizontal, 12).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    row("All meetings", "rectangle.stack", .all, lib.meetings.count)
                    row("Upcoming", "calendar", .upcoming, ctl.upcoming.count)
                    HStack { Text("PROJECTS").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.dim); Spacer()
                        Button { name = ""; naming = true } label: { Image(systemName: "plus") }.buttonStyle(.plain).help("New project").accessibilityLabel("New project") }
                        .padding(.horizontal, 10).padding(.top, 16).padding(.bottom, 4)
                    row("Unfiled", "tray", .unfiled, lib.meetings.filter { $0.folder == lib.root }.count).dropDestination(for: String.self) { s, _ in drop(s, lib.root) }
                    ForEach(lib.folders, id: \.self) { f in
                        row(f.lastPathComponent, "folder", .folder(f), lib.meetings.filter { $0.folder == f }.count)
                            .padding(.leading, CGFloat(f.pathComponents.count - lib.root.pathComponents.count - 1) * 12)
                            .dropDestination(for: String.self) { s, _ in drop(s, f) }
                            .contextMenu { Button("Rename…") { name = f.lastPathComponent; renaming = f }; Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                    }
                }.padding(.horizontal, 8)
            }
            if ctl.perms.contains(false) {
                Button { place = .settings } label: { Label("Finish setup", systemImage: "exclamationmark.triangle.fill").frame(maxWidth: .infinity, alignment: .leading) }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.ink).padding(10).background(Color(hex: 0xffd27a), in: RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 12)
            }
            row("Settings", "gearshape", .settings, 0).padding(8)
        }
        .alert("New project", isPresented: $naming) { TextField("Name", text: $name); Button("Create") { lib.newFolder(name) }; Button("Cancel", role: .cancel) {} }
        .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Rename") { if let r = renaming { lib.renameFolder(r, name); place = .all; selected = nil } }
            Button("Cancel", role: .cancel) {}
        }
    }
    func drop(_ s: [String], _ dir: URL) -> Bool {
        guard let p = s.first, let m = lib.meetings.first(where: { $0.url.path == p }), let u = lib.move(m, to: dir) else { return false }
        if selected == m.id { selected = u }
        return true
    }
    func row(_ t: String, _ icon: String, _ p: Place, _ n: Int) -> some View {
        Button { place = p } label: {
            HStack(spacing: 8) { Image(systemName: icon).frame(width: 18).foregroundStyle(Color.violet); Text(t).lineLimit(1); Spacer(); if n > 0 { Text("\(n)").font(.system(size: 11)).foregroundStyle(Color.dim) } }
                .font(.system(size: 13, weight: place == p ? .semibold : .regular)).padding(.horizontal, 10).padding(.vertical, 7)
                .background(place == p ? Color.violet.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
struct Meter: View {
    let label: String, level: Float
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11)).frame(width: 46, alignment: .leading)
            GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(.white.opacity(0.22)); Capsule().fill(Color.lime).frame(width: g.size.width * CGFloat(min(1, max(0, (20 * log10(max(level, 0.0001)) + 60) / 60)))) } }.frame(height: 5)
        }
    }
}
struct RecCard: View {
    @EnvironmentObject var ctl: Controller
    @State var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Circle().fill(.red).frame(width: 9); TimelineView(.periodic(from: .now, by: 1)) { c in Text(clock(c.date.timeIntervalSince(ctl.startedAt))).monospacedDigit().font(.system(size: 18, weight: .bold)) } }
            ProjectPicker(current: ctl.destination ?? ctl.lib.root) { ctl.choose($0) }.environment(\.colorScheme, .dark)
            Text(ctl.recTitle).font(.system(size: 12, weight: .semibold)).lineLimit(2)
            Meter(label: "You", level: ctl.mute == .muted ? 0 : ctl.levels[1]); Meter(label: "Others", level: ctl.levels[0])
            Text(!ctl.micOn ? "⚠️ Microphone not allowed: your voice is not recorded" : ctl.mute == .muted ? "You are muted in Meet" : ctl.mute == .live ? "Your mic is live" : "Mute state unknown: your mic is recorded").font(.system(size: 11))
            Button(copied ? "Copied. Paste it in the chat" : "Copy recording notice") { ctl.copyNotice(); copied = true }.buttonStyle(.plain).font(.system(size: 11)).underline()
            Button { ctl.stop() } label: { Label("Stop recording", systemImage: "stop.fill").frame(maxWidth: .infinity) }.buttonStyle(LimeButton())
        }.foregroundStyle(.white).padding(12).background(LinearGradient(colors: [Color(hex: 0x4a35b5), Color(hex: 0x1f4fa8)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 12))
    }
}
struct RecordForm: View {
    @EnvironmentObject var lib: Library
    @EnvironmentObject var ctl: Controller
    @Binding var shown: Bool
    @State var folder: URL
    @State var title = ""
    @State var link = ""
    @State var picked = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record a meeting").font(display(18))
            TextField("Meeting name", text: $title).textFieldStyle(.roundedBorder)
            HStack { Text("Project"); ProjectPicker(current: folder) { folder = $0; picked = true } }
            TextField("meet.google.com/…", text: $link).textFieldStyle(.roundedBorder)
            HStack {
                Button("Join & record") { go(Meet.link(in: link)) }.buttonStyle(LimeButton()).disabled(Meet.link(in: link) == nil)
                Button("Record open Meet window") { go(nil) }
            }
            Text("Tell everyone they are being recorded.").font(.system(size: 11)).foregroundStyle(Color.dim)
        }.padding(18).frame(width: 390)
            .onChange(of: link) { _, l in let p = lib.project(Meet.link(in: l)); if !picked && p != lib.root { folder = p } }   // known call: suggest its project
            .onAppear { link = Meet.link(in: NSPasteboard.general.string(forType: .string) ?? "") ?? "" }
    }
    func go(_ l: String?) { shown = false; ctl.start(title: title.isEmpty ? "Google Meet" : title, link: l, join: l != nil, folder: folder) }
}

// MARK: list
struct ListPane: View {
    @EnvironmentObject var lib: Library
    let place: Place
    @Binding var selected: URL?
    @Binding var search: String
    var shown: [Meeting] {
        let q = search.lowercased().trimmingCharacters(in: .whitespaces)
        return lib.meetings.filter { m in
            if !q.isEmpty { return m.searchText.contains(q) }   // search covers every folder
            switch place { case .unfiled: return m.folder == lib.root; case .folder(let f): return m.folder == f; default: return true }
        }
    }
    func day(_ d: Date) -> String { Calendar.current.isDateInToday(d) ? "TODAY" : Calendar.current.isDateInYesterday(d) ? "YESTERDAY" : d.formatted(.dateTime.day().month(.wide).year()).uppercased() }
    var body: some View {
        let ms = shown
        VStack(spacing: 0) {
            if case .folder(let f) = place, search.isEmpty {
                let t = ms.reduce(0) { $0 + (lib.durations[$1.url] ?? 0) }
                VStack(alignment: .leading, spacing: 2) { Text(f.lastPathComponent).font(display(20)); Text("\(ms.count) meeting\(ms.count == 1 ? "" : "s") · \(clock(t)) recorded").font(.system(size: 12)).foregroundStyle(Color.dim) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 16)
            }
            HStack { Image(systemName: "magnifyingglass").foregroundStyle(Color.dim); TextField("Search meetings and transcripts", text: $search).textFieldStyle(.plain)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("Clear search") } }
                .padding(9).background(Color.card, in: RoundedRectangle(cornerRadius: 9)).padding(12)
            if ms.isEmpty { Empty(icon: search.isEmpty ? "tray" : "magnifyingglass", title: search.isEmpty ? "No meetings here" : "No matches", text: search.isEmpty ? "Record one, or drag a meeting onto this project." : "Try another word.") }
            else {
                ScrollView { LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(ms.enumerated()), id: \.element.id) { i, m in
                        if i == 0 || day(ms[i - 1].date) != day(m.date) { Text(day(m.date)).font(.system(size: 10, weight: .bold)).foregroundStyle(Color.dim).padding(.horizontal, 10).padding(.top, 10) }
                        item(m)
                    }
                }.padding(.horizontal, 8).padding(.bottom, 12) }
            }
        }
    }
    func item(_ m: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(m.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            HStack(spacing: 6) {
                Text(m.date.formatted(date: .omitted, time: .shortened))
                if let d = lib.durations[m.url], d > 0 { Text("·"); Text(clock(d)) }
                Spacer(); Badge(state: m.state)
            }.font(.system(size: 11)).foregroundStyle(Color.dim)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(selected == m.id ? Color.violet.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
        .onTapGesture { selected = m.id }.accessibilityAddTraits(.isButton).draggable(m.url.path)
    }
}
struct Badge: View {
    let state: MState
    var body: some View {
        switch state {
        case .ready: EmptyView()
        case .recording: Text("Recording").foregroundStyle(.red)
        case .transcribing: HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Transcribing") }
        case .unfinished: Text("Unfinished").foregroundStyle(.orange)
        case .failed: Text("Needs retry").foregroundStyle(.orange)
        }
    }
}

// MARK: detail
final class PlayerBox: ObservableObject {
    let player = AVPlayer(); @Published var now = 0.0; private var tok: Any?
    func load(_ u: URL) { player.replaceCurrentItem(with: AVPlayerItem(url: u))
        tok = tok ?? player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] t in self?.now = t.seconds } }
    func seek(_ t: Double) { player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); player.play() }
    deinit { if let tok { player.removeTimeObserver(tok) } }
}
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView { let v = AVPlayerView(); v.player = player; v.controlsStyle = .inline; return v }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}
struct Detail: View {
    @EnvironmentObject var lib: Library
    @EnvironmentObject var ctl: Controller
    let m: Meeting
    @Binding var selected: URL?
    let query: String
    @StateObject var box = PlayerBox()
    @State var lines: [Line] = []
    @State var tab = 0
    @State var notes = ""
    @State var loaded = false
    @State var editing: UUID?
    @State var draft = ""
    @State var confirm = false
    @State var renaming = false
    @State var name = ""
    @State var speaker: String?
    @State var flash = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.title).font(display(22)).lineLimit(2)
                    Text([m.date.formatted(date: .abbreviated, time: .shortened), lib.durations[m.url].flatMap { $0 > 0 ? clock($0) : nil }, m.folder == lib.root ? "Unfiled" : m.folder.lastPathComponent].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 12)).foregroundStyle(Color.dim)
                }
                Spacer()
                Menu("Export") { Button("Text (.txt)") { lib.export(m, "txt") }; Button("Word (.docx)") { lib.export(m, "docx") }; Button("PDF") { lib.export(m, "pdf") } }.fixedSize().disabled(lines.isEmpty)
                if m.has("transcript.md") { ShareLink(item: m.file("transcript.md")) { Image(systemName: "square.and.arrow.up") } }
                Menu {
                    Button("Rename…") { name = m.title; renaming = true }
                    Menu("Move to") { Button("Unfiled") { move(lib.root) }; ForEach(lib.folders, id: \.self) { f in Button(f.lastPathComponent) { move(f) } } }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([m.url]) }
                    if m.has("recording.mov") && m.state != .recording && m.state != .transcribing { Button("Transcribe again (replaces edits)") { ctl.process(m.url) } }
                    Divider(); Button("Move to Trash…", role: .destructive) { confirm = true }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More actions")
            }
            if m.state == .unfinished || m.state == .failed {
                HStack { Label(m.state == .failed ? "Processing failed. The raw recording is safe." : "This recording was not finished.", systemImage: "exclamationmark.triangle.fill"); Spacer()
                    if m.has("recording.mov") { Button("Finish processing") { ctl.process(m.url) }.buttonStyle(LimeButton()) } }
                    .font(.system(size: 12)).padding(10).background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 9))
            }
            if m.state == .recording { Text("Recording in progress.").foregroundStyle(Color.dim) }
            else if let u = m.media { PlayerView(player: box.player).frame(height: u.pathExtension == "m4a" ? 60 : 270).clipShape(RoundedRectangle(cornerRadius: 11)) }
            HStack {
                Picker("", selection: $tab) { Text("Transcript").tag(0); Text("Notes").tag(1); Text("Files").tag(2) }.pickerStyle(.segmented).labelsHidden().frame(width: 270)
                Spacer()
                if tab == 0 && !lines.isEmpty {
                    Menu("Speakers") { ForEach(["You", "Others"], id: \.self) { s in Button("Rename “\(m.name(s))”…") { name = m.name(s); speaker = s } } }.fixedSize()
                    Button(flash ? "Copied" : "Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(lib.plain(m, lines), forType: .string); flash = true; Task { try? await Task.sleep(for: .seconds(2)); flash = false } }
                }
            }
            Group { if tab == 0 { transcript } else if tab == 1 { notesView } else { files } }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { reload(); notes = (try? String(contentsOf: m.file("notes.md"), encoding: .utf8)) ?? ""; loaded = true }
        .onChange(of: m.state) { _, _ in reload() }
        .onDisappear { box.player.pause() }
        .confirmationDialog("Move “\(m.title)” to the Trash?", isPresented: $confirm) { Button("Move to Trash", role: .destructive) { box.player.replaceCurrentItem(with: nil); selected = nil; lib.trash(m) } } message: { Text("Its video, audio, transcript and notes go to the Trash together.") }
        .alert("Rename meeting", isPresented: $renaming) { TextField("Name", text: $name); Button("Save") { if !name.isEmpty { lib.saveMeta(m, title: name) } }; Button("Cancel", role: .cancel) {} }
        .alert("Rename speaker", isPresented: Binding(get: { speaker != nil }, set: { if !$0 { speaker = nil } })) {
            TextField("Name", text: $name)
            Button("Save") { if let s = speaker, !name.isEmpty { var n = m.names; n[s] = name; lib.saveMeta(m, names: n) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    func reload() { if let u = m.media, m.state != .recording, box.player.currentItem == nil || m.state == .ready { box.load(u) }; lines = lib.lines(m) }
    func move(_ d: URL) { if let u = lib.move(m, to: d) { selected = u } }
    var transcript: some View {
        Group {
            if lines.isEmpty { Empty(icon: "text.bubble", title: m.state == .transcribing ? "Transcribing…" : m.state == .ready ? "No speech detected" : "No transcript yet", text: m.state == .transcribing ? "This can take a while. You can keep using the app." : "") }
            else {
                ScrollViewReader { p in
                    ScrollView { LazyVStack(alignment: .leading, spacing: 2) { ForEach(lines) { l in lineRow(l).id(l.id) } } }
                        .onAppear { let q = query.lowercased(); if !q.isEmpty, let h = lines.first(where: { $0.text.lowercased().contains(q) }) { p.scrollTo(h.id, anchor: .center) } }
                }
            }
        }
    }
    func lineRow(_ l: Line) -> some View {
        let active = box.now >= l.start && box.now < l.end
        let hit = !query.isEmpty && l.text.localizedCaseInsensitiveContains(query)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button { box.seek(l.start) } label: { Text(clock(l.start)).monospacedDigit().font(.system(size: 11)).foregroundStyle(Color.violet) }.buttonStyle(.plain).frame(width: 54, alignment: .leading).help("Play from here")
            Text(m.name(l.who)).font(.system(size: 12, weight: .bold)).foregroundStyle(l.who == "You" ? Color.violet : Color.blue2).frame(width: 74, alignment: .leading).lineLimit(1)
            if editing == l.id {
                TextField("", text: $draft, axis: .vertical).textFieldStyle(.roundedBorder).onSubmit(commit)
                Button("Save", action: commit); Button("Cancel") { editing = nil }
            } else {
                Text(l.text).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture { box.seek(l.start) }
                Button { draft = l.text; editing = l.id } label: { Image(systemName: "pencil").foregroundStyle(Color.dim) }.buttonStyle(.plain).disabled(m.state != .ready).help("Edit this line").accessibilityLabel("Edit line")
            }
        }.padding(.horizontal, 8).padding(.vertical, 6).background(active ? Color.violet.opacity(0.14) : hit ? Color.lime.opacity(0.28) : .clear, in: RoundedRectangle(cornerRadius: 7))
    }
    func commit() { if let i = lines.firstIndex(where: { $0.id == editing }) { lines[i].text = draft; lib.saveLines(m, lines) }; editing = nil }
    var notesView: some View {
        TextEditor(text: $notes).font(.system(size: 13)).scrollContentBackground(.hidden).padding(10).background(Color.card, in: RoundedRectangle(cornerRadius: 10))
            .onChange(of: notes) { _, n in if loaded { do { try n.write(to: m.file("notes.md"), atomically: true, encoding: .utf8) } catch { lib.error = error.localizedDescription } } }
    }
    var files: some View {
        let fs = ((try? FileManager.default.contentsOfDirectory(at: m.url, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        return ScrollView { VStack(alignment: .leading, spacing: 6) {
            ForEach(fs, id: \.self) { f in
                HStack { Image(systemName: "doc").foregroundStyle(Color.violet); Text(f.lastPathComponent); Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0), countStyle: .file)).foregroundStyle(Color.dim)
                    Button("Open") { NSWorkspace.shared.open(f) } }.font(.system(size: 12)).padding(9).background(Color.card, in: RoundedRectangle(cornerRadius: 8))
            }
        } }
    }
}

// MARK: upcoming and settings
struct UpcomingView: View {
    @EnvironmentObject var ctl: Controller
    @EnvironmentObject var lib: Library   // redraw when a project is chosen
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Upcoming").font(display(26))
            Text("Google Meet calls from your calendar in the next 7 days. Auto-record starts a 45-second countdown before joining.").foregroundStyle(Color.dim)
            if !ctl.perms[3] { Empty(icon: "calendar.badge.exclamationmark", title: "Calendar not allowed", text: "Allow Calendar in Settings to see your calls.") }
            else if ctl.upcoming.isEmpty { Empty(icon: "calendar", title: "No Meet calls found", text: "Add your Google account to the Mac's Calendar app to see its calls here.") }
            else { ScrollView { VStack(spacing: 8) { ForEach(ctl.upcoming) { u in
                HStack {
                    VStack(alignment: .leading, spacing: 3) { Text(u.title).font(.system(size: 14, weight: .semibold)); Text("\(u.start.formatted(date: .abbreviated, time: .shortened)) – \(u.end.formatted(date: .omitted, time: .shortened))\(u.accepted ? "" : " · not accepted")").font(.system(size: 12)).foregroundStyle(Color.dim) }
                    Spacer()
                    ProjectPicker(current: ctl.lib.project(u.link)) { ctl.lib.setProject(u.link, $0) }.frame(maxWidth: 230)
                    Toggle("Auto-record", isOn: Binding(get: { ctl.auto(u) }, set: { ctl.setAuto(u, $0) })).toggleStyle(.switch)
                    Button("Join & record") { ctl.start(title: u.title, link: u.link, join: true, folder: ctl.lib.project(u.link)) }.disabled(ctl.busy || ctl.recording)
                }.padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 11))
            } } } }
        }.padding(26).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
struct SettingsView: View {
    @EnvironmentObject var lib: Library
    @EnvironmentObject var ctl: Controller
    @AppStorage("language") var language = "auto"
    @AppStorage("audioOnly") var audioOnly = false
    @AppStorage("skipMuted") var skipMuted = true
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 22) {
            Text("Settings").font(display(26))
            section("Permissions") {
                ForEach(0..<4, id: \.self) { i in
                    HStack {
                        Image(systemName: ctl.perms[i] ? "checkmark.circle.fill" : "circle").foregroundStyle(ctl.perms[i] ? .green : .orange).font(.system(size: 17)).accessibilityLabel(ctl.perms[i] ? "Allowed" : "Not allowed")
                        VStack(alignment: .leading) { Text(Controller.permInfo[i].0).fontWeight(.semibold); Text(Controller.permInfo[i].1).font(.system(size: 11)).foregroundStyle(Color.dim) }
                        Spacer(); if !ctl.perms[i] { Button("Allow…") { ctl.request(i) }.buttonStyle(LimeButton()) }
                    }
                }
                HStack { Text("After allowing Screen Recording, reopen the app.").font(.system(size: 11)).foregroundStyle(Color.dim); Spacer(); Button("Reopen app") { ctl.relaunch() }.disabled(ctl.recording || ctl.busy) }
            }
            section("Saving") {
                HStack { VStack(alignment: .leading) { Text("Save folder").fontWeight(.semibold); Text(lib.root.path).font(.system(size: 11)).foregroundStyle(Color.dim).textSelection(.enabled) }; Spacer()
                    Button("Open") { NSWorkspace.shared.open(lib.root) }; Button("Change…", action: pick).disabled(ctl.recording || ctl.busy) }
                Text("Changing this does not move existing meetings.").font(.system(size: 11)).foregroundStyle(Color.dim)
                Toggle("Audio only (no video)", isOn: $audioOnly)
                Toggle("Leave out my mic while I'm muted in Meet", isOn: $skipMuted)
                Text("If mute can't be read, your mic is recorded.").font(.system(size: 11)).foregroundStyle(Color.dim)
            }
            section("Transcript") { Picker("Spoken language", selection: $language) { Text("Detect automatically").tag("auto"); Text("English").tag("en"); Text("Hindi").tag("hi"); Text("Gujarati").tag("gu"); Text("Marathi").tag("mr"); Text("Tamil").tag("ta") }.frame(width: 340) }
            section("General") { Toggle("Start at login", isOn: Binding(get: { ctl.loginOn }, set: { ctl.setLogin($0) })) }
        }.padding(26).frame(maxWidth: 720, alignment: .leading) }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    func section<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) { Text(t).font(display(16)); VStack(alignment: .leading, spacing: 12) { c() }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: RoundedRectangle(cornerRadius: 12)) }
    }
    func pick() { let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.directoryURL = lib.root; if p.runModal() == .OK, let u = p.url { lib.setRoot(u) } }
}
