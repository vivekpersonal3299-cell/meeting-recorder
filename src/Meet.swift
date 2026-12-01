import AppKit
import ApplicationServices
import ScreenCaptureKit

struct MeetState { var inCall = false, muted: Bool? = nil, pressedJoin = false, readable = false }

enum Meet {
    static let chrome = "com.google.Chrome"
    /// Calendar text is untrusted: only a canonical Meet URL is ever opened.
    static func link(in text: String) -> String? {
        guard let r = text.range(of: #"meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) else { return nil }
        return "https://" + text[r]
    }
    static func open(_ link: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // Own app window without tabs, so the video never shows other tabs.
        p.arguments = ["-na", "Google Chrome", "--args", "--app=\(link)"]
        try p.run()
    }
    static func window(code: String?) async throws -> SCWindow? {
        let c = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let ws = c.windows.filter { w in
            guard w.owningApplication?.bundleIdentifier == chrome, w.frame.width > 400, w.frame.height > 300 else { return false }
            let t = w.title ?? ""
            return t.contains("Meet") || (code.map { t.contains($0) } ?? false)
        }
        if let code, let w = ws.first(where: { ($0.title ?? "").contains(code) }) { return w }
        return ws.first(where: { ($0.title ?? "").hasPrefix("Meet") || ($0.title ?? "").hasPrefix("Google Meet") }) ?? ws.first
    }
    static func exists(_ id: CGWindowID) -> Bool {
        guard let l = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] else { return true }
        return !l.isEmpty
    }

    /// Reads Meet's buttons via Accessibility. English Meet interface only.
    static func inspect(title: String, pressJoin: Bool) -> MeetState {
        var s = MeetState()
        guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: chrome).first else { return s }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 2)
        AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        func get(_ e: AXUIElement, _ k: String) -> AnyObject? {
            var v: AnyObject?; return AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success ? v : nil
        }
        let wins = (get(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        guard let w = wins.first(where: { let t = get($0, kAXTitleAttribute) as? String ?? ""; return !title.isEmpty && (t.contains(title) || (title.contains(t) && !t.isEmpty)) })
                ?? wins.first(where: { (get($0, kAXTitleAttribute) as? String ?? "").contains("Meet") }) else { return s }
        var stack = [w], n = 0, join: AXUIElement?
        while let e = stack.popLast(), n < 6000 {
            n += 1
            if (get(e, kAXRoleAttribute) as? String) == kAXButtonRole {
                let name = ((get(e, kAXTitleAttribute) as? String ?? "") + " " + (get(e, kAXDescriptionAttribute) as? String ?? "")).lowercased()
                if name.contains("leave call") { s.inCall = true; s.readable = true }
                if name.contains("turn on microphone") { s.muted = true; s.readable = true }
                if name.contains("turn off microphone") { s.muted = false; s.readable = true }
                let bare = name.trimmingCharacters(in: .whitespaces)
                if bare.hasPrefix("join now") || bare.hasPrefix("ask to join") { join = e; s.readable = true }
            }
            stack += (get(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        if pressJoin, !s.inCall, let join { s.pressedJoin = AXUIElementPerformAction(join, kAXPressAction as CFString) == .success }
        return s
    }
}
